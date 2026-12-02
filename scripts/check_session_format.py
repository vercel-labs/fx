"""Fail CI when the session manager's format half imports a host storage file.

Plan row L17 moves the session manager's format half, the files that read
and write session logs, the index and blobs, under src/libfx/. It reaches
storage only through its storage socket, which the host fills
(tests/tla/session_manager/StorageSocket.tla states the socket's rules).
So no file in the format folder imports, by path, the host's storage files:
storage.zig, storage_fault.zig and lock_wait.zig, wherever they are, or any
file of the host's storage folder; and none of those files lives in the
format folder. The check reads imports as scripts/check_libfx_boundary.py
does, so an import in a comment or a multiline string does not count.

Run from the repository root: python3 -m scripts.check_session_format
"""

from __future__ import annotations

import pathlib
import posixpath
import sys
from dataclasses import dataclass

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from scripts.check_libfx_boundary import imports_of  # noqa: E402

FORMAT = "src/libfx/session_manager/"
HOST = "src/core/session_storage/"
HOST_FILES = ("storage.zig", "storage_fault.zig", "lock_wait.zig")


@dataclass(frozen=True)
class Crossing:
    """One import of a host storage file from the format folder."""

    source: str
    line: int
    target: str


def is_host(path: str) -> bool:
    return path.startswith(HOST) or posixpath.basename(path) in HOST_FILES


def format_files(repo: pathlib.Path) -> list[str]:
    folder = repo / FORMAT
    if not folder.is_dir():
        return []
    return sorted(path.relative_to(repo).as_posix() for path in folder.rglob("*.zig") if path.is_file())


def crossings(repo: pathlib.Path) -> list[Crossing]:
    found = []
    for source in format_files(repo):
        # A host file in the format folder is reported as misplaced; its own
        # imports are the host's.
        if is_host(source):
            continue
        for line, target in imports_of(repo, source):
            if is_host(target):
                found.append(Crossing(source, line, target))
    return found


def misplaced(repo: pathlib.Path) -> list[str]:
    return [path for path in format_files(repo) if posixpath.basename(path) in HOST_FILES]


def main() -> int:
    repo = pathlib.Path.cwd()
    found = crossings(repo)
    wrong_place = misplaced(repo)
    if not found and not wrong_place:
        print(f"ok: the files under {FORMAT} reach storage only through the storage socket")
        return 0
    for path in wrong_place:
        print(f"{path}: a host storage file in the format folder; it belongs under {HOST}", file=sys.stderr)
    for item in found:
        print(f"{item.source}:{item.line}: imports host storage {item.target}", file=sys.stderr)
    edges = {(item.source, item.target) for item in found}
    print(
        f"{len(found)} imports in {len(edges)} edges cross from the session format into host storage; "
        "use the storage socket (tests/tla/session_manager/StorageSocket.tla)",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    sys.exit(main())
