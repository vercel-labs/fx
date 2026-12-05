"""Rewrites each path import of a src/core/shared/ file from outside that
folder into the shared module's name.

build.zig makes src/core/shared/ the named module `shared`, whose root file
src/core/shared/shared.zig names each file of the folder. Zig puts a file in
one module only ("file exists in modules"), so code outside the folder writes
`@import("shared").types` where it wrote `@import("../shared/types.zig")`.
Files inside the folder keep their path imports. src/unit_test_files.zig is
left to scripts/unit_test_shards.py, which writes it.

Usage:
  python3 -m scripts.shared_module_imports [--repo REPO] [--check]

It prints each file it changes with its number of imports. With --check it
changes nothing and exits 1 while an import is left. A second run after a
rewrite changes nothing. It stops with nothing changed when an import names a
file that the root file does not name, or when it cannot rewrite an import's
form, such as one split over two lines.
"""

from __future__ import annotations

import argparse
import pathlib
import posixpath
import re
import sys

# Run as a script, this file still imports its neighbours as scripts.*.
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from scripts.check_libfx_boundary import code_of  # noqa: E402

FOLDER = "src/core/shared"
ROOT_FILE = f"{FOLDER}/shared.zig"
MODULE = "shared"
# Written by scripts/unit_test_shards.py, which leaves the folder's files out.
SKIPPED = ("src/unit_test_files.zig",)

# The one form the rewrite reads: `@import("path.zig")` on one line.
_PATH_IMPORT = re.compile(r'@import\("([^"\\\n]+\.zig)"\)')
# Every form Zig accepts, read from text with its comments removed.
_ANY_IMPORT = re.compile(r'@import(?![A-Za-z0-9_])\s*\(\s*"([^"\\\n]+\.zig)"\s*,?\s*\)')
_ROOT_NAME = re.compile(r'^pub const ([a-z_][a-z0-9_]*) = @import\("([a-z_][a-z0-9_]*)\.zig"\);$', re.MULTILINE)


class RewriteError(Exception):
    pass


def root_names(repo: pathlib.Path) -> dict[str, str]:
    """Maps each file of the folder that the root file names, by its stem, to
    its name in the module."""
    text = (repo / ROOT_FILE).read_text(encoding="utf-8")
    return {stem: name for name, stem in _ROOT_NAME.findall(text)}


def shared_stem(file_rel: str, target: str) -> str | None:
    """The stem of the folder's file that `file_rel` imports as `target`, or
    None when it imports something else."""
    resolved = posixpath.normpath(posixpath.join(posixpath.dirname(file_rel), target))
    folder, _, name = resolved.rpartition("/")
    if folder != FOLDER or not name.endswith(".zig"):
        return None
    return name[: -len(".zig")]


def left_imports(text: str, file_rel: str) -> list[int]:
    """The line of each import of the folder's files that `text` still makes
    by path, in any form."""
    code = "\n".join(code_of(line) for line in text.split("\n"))
    return [
        code[: match.start()].count("\n") + 1
        for match in _ANY_IMPORT.finditer(code)
        if shared_stem(file_rel, match.group(1)) is not None
    ]


def rewrite_text(text: str, file_rel: str, names: dict[str, str]) -> tuple[str, int]:
    """`text` with each path import of the folder's files rewritten, and how
    many it rewrote."""
    count = 0
    lines = text.split("\n")
    for index, line in enumerate(lines):
        code = code_of(line)

        def module_name(match: re.Match[str]) -> str:
            nonlocal count
            stem = shared_stem(file_rel, match.group(1))
            if stem is None:
                return match.group(0)
            if stem not in names:
                raise RewriteError(f"{file_rel}:{index + 1}: {FOLDER}/{stem}.zig has no name in {ROOT_FILE}")
            count += 1
            return f'@import("{MODULE}").{names[stem]}'

        lines[index] = _PATH_IMPORT.sub(module_name, code) + line[len(code) :]
    rewritten = "\n".join(lines)
    left = left_imports(rewritten, file_rel)
    if left:
        raise RewriteError(f"{file_rel}:{left[0]}: cannot rewrite this form of import; write it on one line")
    return rewritten, count


def zig_files(repo: pathlib.Path) -> list[str]:
    found = []
    for path in sorted((repo / "src").rglob("*.zig")):
        rel = path.relative_to(repo).as_posix()
        if rel.startswith(FOLDER + "/") or rel in SKIPPED:
            continue
        found.append(rel)
    return found


def rewrite_tree(repo: pathlib.Path, write: bool = True) -> dict[str, int]:
    """Rewrites every file under src/ outside the folder, and returns each
    changed file with its number of rewritten imports. It writes nothing when
    any file fails, or when `write` is false."""
    names = root_names(repo)
    changed: dict[str, int] = {}
    pending: list[tuple[pathlib.Path, str]] = []
    for rel in zig_files(repo):
        path = repo / rel
        rewritten, count = rewrite_text(path.read_text(encoding="utf-8"), rel, names)
        if count:
            changed[rel] = count
            pending.append((path, rewritten))
    if write:
        for path, rewritten in pending:
            path.write_text(rewritten, encoding="utf-8")
    return changed


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", default=".", help="repository root (default: .)")
    parser.add_argument("--check", action="store_true", help="change nothing; exit 1 while an import is left")
    args = parser.parse_args(argv)
    try:
        changed = rewrite_tree(pathlib.Path(args.repo), write=not args.check)
    except RewriteError as error:
        print(error, file=sys.stderr)
        return 2
    for rel, count in changed.items():
        print(f"{rel}: {count}")
    verb = "would rewrite" if args.check else "rewrote"
    print(f"{verb} {sum(changed.values())} imports in {len(changed)} files")
    return 1 if args.check and changed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
