"""A copy of the repository that a candidate runs from.

The programs the addon pipeline trains and measures find the addon by a path
relative to their own file, such as the SDK tests' `../../zig-out/lib/libfx.node`.
Run from a copy of the repository's tracked files with the candidate at that
path in the copy, they load the candidate, and the repository's own file is
never touched: whatever ends the run, an error, SIGTERM, or SIGKILL, it stays
as it was (scripts/pgso/README.md). The build outputs the programs also read,
such as `zig-out/bin/fx-core.wasm`, are links in the copy to the repository's
own files, so the programs see the same build as in the repository.
"""

from __future__ import annotations

import contextlib
import os
import pathlib
import shutil
import subprocess
from collections.abc import Iterator, Mapping, Sequence

from scripts.pgso.model import PgsoError
from scripts.pgso.runner import emit_progress

GIT_TIMEOUT_S = 60


def tracked_files(repo_root: pathlib.Path) -> list[bytes]:
    """The repository's tracked paths, as git's own bytes."""
    try:
        result = subprocess.run(
            ("git", "ls-files", "-z"), cwd=repo_root, capture_output=True, timeout=GIT_TIMEOUT_S, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not list the repository's files: {error}") from error
    if result.returncode != 0:
        raise PgsoError(f"git ls-files failed in {repo_root}: {os.fsdecode(result.stderr).strip()}")
    return [entry for entry in result.stdout.split(b"\0") if entry]


def _copy_entry(source: pathlib.Path, destination: pathlib.Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if source.is_symlink():
        os.symlink(os.readlink(source), destination)
    elif source.is_file():
        shutil.copy2(source, destination)
    # A tracked path missing from the working tree has nothing to copy.


def _link_outputs(repo_root: pathlib.Path, folder: pathlib.Path, linked: str, placed: Mapping[str, pathlib.Path]) -> None:
    """Links each file under the repository's `linked` folder from the copy,
    except the placed ones."""
    top = repo_root / linked
    if not top.is_dir():
        return
    for directory, _subdirectories, files in os.walk(top):
        for name in files:
            source = pathlib.Path(directory) / name
            relative = source.relative_to(repo_root)
            if relative.as_posix() in placed:
                continue
            destination = folder / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            os.symlink(source, destination)


@contextlib.contextmanager
def repository_copy(
    repo_root: pathlib.Path, folder: pathlib.Path, placed: Mapping[str, pathlib.Path], linked: Sequence[str] = (),
) -> Iterator[pathlib.Path]:
    """Yields `folder`, a new copy of the repository's tracked files in which
    each relative path in `placed` holds its own file, and each other file
    under a `linked` folder, such as `zig-out`, is a link to the repository's.
    Removes the copy when the block ends. `folder` must not exist yet."""
    for relative, source in placed.items():
        if pathlib.PurePosixPath(relative).is_absolute() or ".." in pathlib.PurePosixPath(relative).parts:
            raise PgsoError(f"a placed file must be inside the copy: {relative}")
        if not source.is_file() or source.stat().st_size == 0:
            raise PgsoError(f"the file to place at {relative} is missing or empty: {source}")
    if os.path.lexists(folder):
        raise PgsoError(f"the repository copy's folder already exists: {folder}")
    entries = tracked_files(repo_root)
    folder.mkdir(parents=True)
    try:
        for entry in entries:
            relative = os.fsdecode(entry)
            _copy_entry(repo_root / relative, folder / relative)
        for name in linked:
            _link_outputs(repo_root, folder, name, placed)
        for relative, source in placed.items():
            destination = folder / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            if os.path.lexists(destination):
                destination.unlink()
            shutil.copyfile(source, destination)
        yield folder
    finally:
        try:
            shutil.rmtree(folder)
        except OSError as error:
            # The copy is inside the run's own output folder, so a copy left
            # behind changes nothing the repository holds; say so and go on.
            emit_progress(f"could not remove the repository copy {folder}: {error}")
