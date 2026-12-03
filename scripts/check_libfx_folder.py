"""Fail CI when a file under src/libfx/ imports a host file that is not in the baseline.

Plan row L17 moves libfx's engine under src/libfx/, and the module that L18
turns on imports nothing outside itself except named modules. Until then a
file under src/libfx/ may import, by path:

- another file under src/libfx/;
- a file under an engine folder that has not moved yet, as
  scripts/libfx-folder-pending.txt lists them, less its ! lines, the files
  the host keeps inside those folders;
- a host file named by a line of scripts/libfx-folder-baseline.txt.

Imports that are not paths, such as std or build_options, are named modules
and do not count. The check reads imports as scripts/check_libfx_boundary.py
does. It fails on a host import with no baseline line, on a baseline line
that no longer matches an import, and on an allow-list line that names no
file, so both lists only shrink: scripts/move_engine_folder.py drops a folder
from the allow-list when it moves it. Write the baseline again after a change
that removes host imports with --write-baseline.

Run from the repository root: python3 -m scripts.check_libfx_folder
"""

from __future__ import annotations

import argparse
import pathlib
import sys
from dataclasses import dataclass

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from scripts.check_libfx_boundary import imports_of  # noqa: E402

LIBFX = "src/libfx/"
PENDING = "scripts/libfx-folder-pending.txt"
BASELINE = "scripts/libfx-folder-baseline.txt"
BASELINE_HEADER = (
    "# Host files that a file under src/libfx/ still imports (plan row L17), one\n"
    "# `source -> target` line each. The list only shrinks: each cut goes through\n"
    "# a socket. Write it again with python3 -m scripts.check_libfx_folder --write-baseline.\n"
)


@dataclass(frozen=True)
class HostImport:
    """One import of a host file from a file under src/libfx/."""

    source: str
    line: int
    target: str


@dataclass(frozen=True)
class Pending:
    """The allow-list: engine folders not moved yet, and the files the host keeps inside them."""

    folders: tuple[str, ...]
    kept: tuple[str, ...]

    def allows(self, target: str) -> bool:
        return target.startswith(self.folders) and not target.startswith(self.kept)


@dataclass(frozen=True)
class Report:
    new: list[HostImport]
    stale_baseline: list[str]
    stale_pending: list[str]


def read_lines(repo: pathlib.Path, path: str) -> list[str]:
    file = repo / path
    if not file.is_file():
        return []
    return [
        line.strip()
        for line in file.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def read_pending(repo: pathlib.Path) -> Pending:
    lines = read_lines(repo, PENDING)
    return Pending(
        tuple(line for line in lines if not line.startswith("!")),
        tuple(line[1:].strip() for line in lines if line.startswith("!")),
    )


def src_files(repo: pathlib.Path) -> list[str]:
    base = repo / "src"
    if not base.is_dir():
        return []
    return sorted(path.relative_to(repo).as_posix() for path in base.rglob("*") if path.is_file())


def host_imports(repo: pathlib.Path, pending: Pending) -> list[HostImport]:
    """Each import from a file under src/libfx/ of a file outside it that the allow-list does not cover."""
    found = []
    for source in src_files(repo):
        if not source.startswith(LIBFX) or not source.endswith(".zig"):
            continue
        for line, target in imports_of(repo, source):
            if not target.startswith(LIBFX) and not pending.allows(target):
                found.append(HostImport(source, line, target))
    return found


def stale_pending(repo: pathlib.Path, pending: Pending) -> list[str]:
    """Each allow-list line that names no file, and each ! line outside the allow-list."""
    files = src_files(repo)
    stale = [folder for folder in pending.folders if not any(path.startswith(folder) for path in files)]
    for kept in pending.kept:
        if not kept.startswith(pending.folders) or not any(path.startswith(kept) for path in files):
            stale.append(f"!{kept}")
    return stale


def report(repo: pathlib.Path) -> Report:
    pending = read_pending(repo)
    imports = host_imports(repo, pending)
    allowed = set(read_lines(repo, BASELINE))
    pairs = {f"{found.source} -> {found.target}" for found in imports}
    new = [found for found in imports if f"{found.source} -> {found.target}" not in allowed]
    return Report(new, sorted(allowed - pairs), stale_pending(repo, pending))


def write_baseline(repo: pathlib.Path) -> int:
    """Writes the baseline from today's host imports; returns how many lines it has."""
    pairs = sorted({f"{found.source} -> {found.target}" for found in host_imports(repo, read_pending(repo))})
    (repo / BASELINE).write_text(BASELINE_HEADER + "".join(f"{pair}\n" for pair in pairs), encoding="utf-8")
    return len(pairs)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=pathlib.Path, default=pathlib.Path("."), help="repository root (default: .)")
    parser.add_argument("--write-baseline", action="store_true", help=f"write {BASELINE} from today's host imports")
    args = parser.parse_args(argv)
    if args.write_baseline:
        count = write_baseline(args.repo)
        print(f"wrote {count} lines to {BASELINE}", file=sys.stderr)
        return 0
    found = report(args.repo)
    if not found.new and not found.stale_baseline and not found.stale_pending:
        return 0
    if found.new:
        print(
            f"Files under {LIBFX} import only {LIBFX}, named modules, the engine folders in {PENDING},"
            f" and the host files in {BASELINE}:",
            file=sys.stderr,
        )
        for item in found.new:
            print(f"  {item.source}:{item.line} imports {item.target}", file=sys.stderr)
    if found.stale_baseline:
        print(f"{BASELINE} names imports that no longer exist; remove them, or run --write-baseline:", file=sys.stderr)
        for pair in found.stale_baseline:
            print(f"  {pair}", file=sys.stderr)
    if found.stale_pending:
        print(f"{PENDING} names what no longer exists or is not in an engine folder; remove these lines:", file=sys.stderr)
        for line in found.stale_pending:
            print(f"  {line}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
