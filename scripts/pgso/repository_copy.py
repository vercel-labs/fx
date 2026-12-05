"""A snapshot of the repository that a candidate runs from.

The programs the addon pipeline trains and measures find the addon by a path
relative to their own file, such as the SDK tests' `../../zig-out/lib/libfx.node`.
Run from a snapshot of the repository with the candidate at that path in the
snapshot, they load the candidate, and the repository's own file is never
touched: whatever ends the run, an error, SIGTERM, or SIGKILL, it stays as it
was (scripts/pgso/README.md).

The snapshot is the tree of the commit HEAD names, as `git archive` writes it,
in a new temporary folder outside the repository and every output folder, so
nothing a run writes can reach into it or out of it. Changes that are not
committed are not in it, so a repository whose tracked files have such
changes is refused: the run would measure HEAD and not the files on disk. The build outputs the programs also read, such as
`zig-out/bin/fx-core.wasm`, are links in the snapshot to the repository's own
entries, so the programs see the same build as in the repository.
"""

from __future__ import annotations

import contextlib
import os
import pathlib
import shutil
import subprocess
import tarfile
import tempfile
from collections.abc import Iterator, Mapping, Sequence

from scripts.pgso.model import PgsoError
from scripts.pgso.runner import emit_progress

GIT_TIMEOUT_S = 600


def placed_parts(relative: str) -> tuple[str, ...]:
    """The parts of a placed path, which must be a plain relative path: not
    empty, not absolute, and with no empty, `.`, or `..` part."""
    parts = tuple(relative.split("/"))
    if not relative or relative.startswith("/") or any(part in ("", ".", "..") for part in parts):
        raise PgsoError(f"a placed file needs a plain relative path inside the snapshot: {relative!r}")
    return parts


def _head(repo_root: pathlib.Path) -> str:
    try:
        result = subprocess.run(("git", "rev-parse", "--verify", "HEAD^{commit}"), cwd=repo_root, capture_output=True, timeout=GIT_TIMEOUT_S, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not read the repository's HEAD: {error}") from error
    if result.returncode != 0:
        raise PgsoError(f"git rev-parse HEAD failed in {repo_root}: {os.fsdecode(result.stderr).strip()}")
    return result.stdout.decode("ascii").strip()


def require_committed(repo_root: pathlib.Path) -> None:
    """Refuses a repository whose tracked files differ from HEAD, naming them.
    `--no-optional-locks` keeps git from writing its index."""
    try:
        result = subprocess.run(
            ("git", "--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=no"),
            cwd=repo_root, capture_output=True, timeout=GIT_TIMEOUT_S, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not read the repository's status: {error}") from error
    if result.returncode != 0:
        raise PgsoError(f"git status failed in {repo_root}: {os.fsdecode(result.stderr).strip()}")
    changed = []
    entries = iter(result.stdout.split(b"\0"))
    for entry in entries:
        if len(entry) > 3:
            changed.append(os.fsdecode(entry[3:]))
            # A rename or a copy is followed by its old name, with no status.
            if entry[:1] in (b"R", b"C") or entry[1:2] in (b"R", b"C"):
                old = next(entries, b"")
                if old:
                    changed.append(os.fsdecode(old))
    if changed:
        shown = ", ".join(changed[:10]) + (f", and {len(changed) - 10} more" if len(changed) > 10 else "")
        raise PgsoError(f"tracked files have changes that are not committed: {shown}; commit or stash them; the pipeline runs on HEAD")


def _extract(repo_root: pathlib.Path, commit: str, folder: pathlib.Path) -> None:
    """Writes the tree of `commit` into `folder`, as `git archive` gives it."""
    try:
        archive = subprocess.Popen(("git", "archive", "--format=tar", commit), cwd=repo_root, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as error:
        raise PgsoError(f"could not start git archive: {error}") from error
    try:
        with tarfile.open(fileobj=archive.stdout, mode="r|") as tree:
            # `tar` keeps the tracked links and modes as git holds them, and
            # refuses an entry whose own path leaves the folder.
            tree.extractall(folder, filter="tar")
        status = archive.wait(timeout=GIT_TIMEOUT_S)
    except (OSError, tarfile.TarError, subprocess.TimeoutExpired) as error:
        archive.kill()
        archive.wait()
        raise PgsoError(f"could not write the snapshot of {commit}: {error}") from error
    if status != 0:
        reason = os.fsdecode(archive.stderr.read()).strip() if archive.stderr else ""
        raise PgsoError(f"git archive {commit} failed: {reason}")


def _link_outputs(source: pathlib.Path, destination: pathlib.Path, placed: set[tuple[str, ...]]) -> None:
    """Links each entry of the repository's folder `source` from `destination`,
    the same folder in the snapshot: files, folders, and links alike. Only a
    folder on the way to a placed file is made in the snapshot and read one
    level down, so the walk never leaves the placed files' own paths."""
    destination.mkdir(parents=True, exist_ok=True)
    for entry in sorted(os.scandir(source), key=lambda item: item.name):
        below = {parts[1:] for parts in placed if parts[0] == entry.name}
        target = destination / entry.name
        if () in below:
            continue
        if below:
            if entry.is_symlink() or not entry.is_dir():
                raise PgsoError(f"{entry.path} is not a folder, so the snapshot cannot hold a placed file inside it")
            _link_outputs(pathlib.Path(entry.path), target, below)
        elif not os.path.lexists(target):
            # A tracked file at the same path stays the tracked one.
            os.symlink(entry.path, target)


def _place(folder: pathlib.Path, parts: tuple[str, ...], source: pathlib.Path) -> None:
    """Writes `source` at `parts` in the snapshot. Each folder on the way must
    be a real folder of the snapshot, never a link, so the file stays inside."""
    here = folder
    for part in parts[:-1]:
        here = here / part
        if here.is_symlink() or (os.path.lexists(here) and not here.is_dir()):
            raise PgsoError(f"{'/'.join(parts)} goes through {here.relative_to(folder)}, which is not a folder of the snapshot")
        here.mkdir(exist_ok=True)
    destination = here / parts[-1]
    if destination.is_symlink() or destination.is_file():
        destination.unlink()
    elif os.path.lexists(destination):
        raise PgsoError(f"{'/'.join(parts)} is a folder in the snapshot")
    shutil.copyfile(source, destination)


@contextlib.contextmanager
def repository_copy(
    repo_root: pathlib.Path, label: str, placed: Mapping[str, pathlib.Path], linked: Sequence[str] = (),
) -> Iterator[pathlib.Path]:
    """Yields a new snapshot of the repository's HEAD in which each relative
    path in `placed` holds its own file, and each other entry of a `linked`
    folder, such as `zig-out`, is a link to the repository's. Removes the
    snapshot when the block ends."""
    repo_root = repo_root.resolve()
    wanted = {}
    for relative, source in placed.items():
        wanted[placed_parts(relative)] = source
        if not source.is_file() or source.stat().st_size == 0:
            raise PgsoError(f"the file to place at {relative} is missing or empty: {source}")
    require_committed(repo_root)
    commit = _head(repo_root)
    folder = pathlib.Path(tempfile.mkdtemp(prefix=f"fx-pgso-{label}-"))
    try:
        emit_progress(f"{label}: running from a snapshot of {commit} at {folder}")
        _extract(repo_root, commit, folder)
        for name in linked:
            parts = placed_parts(name)
            inside = {key[len(parts):] for key in wanted if key[: len(parts)] == parts}
            # A placed file at the folder's own path takes its place whole.
            if (repo_root / name).is_dir() and () not in inside:
                _link_outputs(repo_root / name, folder / name, inside)
        for parts, source in wanted.items():
            _place(folder, parts, source)
        yield folder
    finally:
        try:
            shutil.rmtree(folder)
        except OSError as error:
            # The snapshot is in a temporary folder of its own, so one left
            # behind changes nothing the repository holds; say so and go on.
            emit_progress(f"could not remove the repository snapshot {folder}: {error}")
