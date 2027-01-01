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
entries, at any depth and beside tracked files too, so the programs see the
same build as in the repository. Each link is made once, in a real folder of
the snapshot, never through a tracked link, even one that leads back inside.
"""

from __future__ import annotations

import contextlib
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from collections.abc import Callable, Iterator, Mapping, Sequence

from scripts import child_process
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso.model import PgsoError, checked_is_dir, checked_is_file, copy_file, path_error, remove_file, resolved
from scripts.pgso.runner import display_text, emit_progress
from scripts.zig_imports import display

GIT_TIMEOUT_S = 600


def placed_parts(relative: str) -> tuple[str, ...]:
    """The parts of a placed path, which must be a plain relative path: not
    empty, not absolute, and with no empty, `.`, or `..` part."""
    parts = tuple(relative.split("/"))
    if not relative or relative.startswith("/") or any(part in ("", ".", "..") for part in parts):
        raise PgsoError(f"a placed file needs a plain relative path inside the snapshot: {relative!r}")
    return parts


def _reason(stderr: bytes) -> str:
    """Git's message, made safe to print: it is outside text, such as a path
    or a value from the repository's config. Its line breaks and tabs stay,
    so a message of several lines, such as the safe.directory advice, stays
    readable (`display_text`)."""
    return display_text(os.fsdecode(stderr).strip())


def _head(repo_root: pathlib.Path) -> str:
    try:
        result = child_process.run(git_command(repo_root, "rev-parse", "--verify", "HEAD^{commit}"), timeout_s=GIT_TIMEOUT_S, cwd=repo_root, env=clean_git_environment())
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not read the repository's HEAD: {error}") from error
    if result.returncode != 0:
        reason = _reason(result.stderr)
        raise PgsoError(f"git rev-parse HEAD failed in {display(str(repo_root))}" + (f": {reason}" if reason else ""))
    return result.stdout.decode("ascii").strip()


def require_committed(repo_root: pathlib.Path) -> None:
    """Refuses a repository whose tracked files differ from HEAD, naming them.
    `--no-optional-locks` keeps git from writing its index."""
    try:
        result = child_process.run(
            git_command(repo_root, "--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=no"),
            timeout_s=GIT_TIMEOUT_S, cwd=repo_root, env=clean_git_environment(),
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"could not read the repository's status: {error}") from error
    if result.returncode != 0:
        reason = _reason(result.stderr)
        raise PgsoError(f"git status failed in {display(str(repo_root))}" + (f": {reason}" if reason else ""))
    changed = []
    entries = iter(result.stdout.split(b"\0"))
    for entry in entries:
        if len(entry) > 3:
            # A tracked name is outside text: a line break or any other
            # control byte in it is escaped too.
            changed.append(display(os.fsdecode(entry[3:])))
            # A rename or a copy is followed by its old name, with no status.
            if entry[:1] in (b"R", b"C") or entry[1:2] in (b"R", b"C"):
                old = next(entries, b"")
                if old:
                    changed.append(display(os.fsdecode(old)))
    if changed:
        shown = ", ".join(changed[:10]) + (f", and {len(changed) - 10} more" if len(changed) > 10 else "")
        raise PgsoError(f"tracked files have changes that are not committed: {shown}; commit or stash them; the pipeline runs on HEAD")


def _extract(repo_root: pathlib.Path, commit: str, folder: pathlib.Path) -> None:
    """Writes the tree of `commit` into `folder`, as `git archive` gives it.
    The child and its pipes end with the read, whatever ends it: an error, the
    time limit, or a signal. A signal stops git, the read meets the end, and
    leaving the block raises the signal again, to the PgsoError of the
    cancellation guard. When git fails, it writes no tree or a cut one, so its
    own error names the cause, before the error of the read."""
    with contextlib.ExitStack() as owned:
        try:
            archive = owned.enter_context(
                child_process.started(git_command(repo_root, "archive", "--format=tar", commit), cwd=repo_root, env=clean_git_environment(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            )
        except OSError as error:
            raise PgsoError(f"could not start git archive: {error}") from error
        # This function reads stdout itself; the child reads stderr meanwhile.
        errors = archive.collect("stderr")
        read_error: OSError | tarfile.TarError | None = None
        try:
            with tarfile.open(fileobj=archive.stream("stdout", GIT_TIMEOUT_S), mode="r|") as tree:
                # `tar` keeps the tracked links and modes as git holds them,
                # and refuses an entry whose own path leaves the folder.
                tree.extractall(folder, filter="tar")
        except (OSError, tarfile.TarError) as error:
            read_error = error
            # A git still writing has nobody to read it now.
            archive.stop()
        if not archive.wait(GIT_TIMEOUT_S):
            raise PgsoError(f"could not write the snapshot of {commit}: git archive did not end in {GIT_TIMEOUT_S} s")
        archive.finish()
        status = archive.process.returncode
        reason = _reason(errors())
        if status != 0 and reason:
            raise PgsoError(f"git archive {commit} failed: {reason}") from read_error
        if read_error is not None:
            raise PgsoError(f"could not write the snapshot of {commit}: {read_error}") from read_error
        if status != 0:
            raise PgsoError(f"git archive {commit} failed with status {status}")


def _snapshot_folder(folder: pathlib.Path, parts: tuple[str, ...], shown: str) -> pathlib.Path:
    """The folder at `parts` in the snapshot `folder`, made where it is
    missing, for `shown`. Each folder on the way must be a real folder of the
    snapshot, never a link, even one that leads back inside, so what is made
    there stays inside the snapshot and holds only what is made for it.
    `shown` and `parts` can come from outside, such as a name in zig-out, so
    each message escapes them (`display`)."""
    shown = display(shown)
    here = folder
    for count, part in enumerate(parts, 1):
        here = here / part
        # One lstat, as in _place: is_symlink() and is_dir() raise a raw
        # PermissionError on 3.12 and 3.13 in a folder that cannot be searched.
        try:
            mode = here.lstat().st_mode
        except FileNotFoundError:
            mode = None
        except OSError as error:
            raise PgsoError(f"could not read the snapshot's {shown}: {path_error(here, error)}") from error
        if mode is not None and not stat.S_ISDIR(mode):
            raise PgsoError(f"{shown} goes through {display('/'.join(parts[:count]))}, which is not a folder of the snapshot")
        try:
            here.mkdir(exist_ok=True)
        except OSError as error:
            raise PgsoError(f"the snapshot cannot hold {shown}: {error}") from error
    return here


def _outermost(names: Sequence[str]) -> list[tuple[str, ...]]:
    """The parts of each folder of `names` that no other one holds, once, so
    each output is linked by one walk."""
    kept: list[tuple[str, ...]] = []
    for parts in sorted({placed_parts(name) for name in names}, key=lambda parts: (len(parts), parts)):
        if not any(parts[: len(outer)] == outer for outer in kept):
            kept.append(parts)
    return kept


def _link_outputs(repo_root: pathlib.Path, folder: pathlib.Path, name: str, placed: set[tuple[str, ...]]) -> None:
    """Makes the snapshot `folder` hold every entry of the repository's
    folder `name`. An entry the snapshot does not have, a file, a link, or a
    folder with no tracked file in it, is linked whole; a folder the snapshot
    also has, or that holds a placed path, is walked into, so an output beside
    a tracked file is kept too. A tracked file stays the tracked one, and a
    placed path is left for its own file. Each folder walked into is a real
    folder of the snapshot (`_snapshot_folder`), so nothing is made outside it
    or through a tracked link. A repository with no folder `name` has nothing
    to link. A folder it cannot list is an error that names it: os.walk
    would skip it, and its outputs would be missing from the snapshot without
    a word."""
    outputs = repo_root / name

    def unlisted(error: OSError) -> None:
        raise PgsoError(f"could not read build outputs under {path_error(outputs, error)}") from error

    try:
        if not checked_is_dir(outputs):
            return
    except OSError as error:
        unlisted(error)
    for here, folders, files in os.walk(outputs, onerror=unlisted):
        source = pathlib.Path(here)
        relative = source.relative_to(repo_root)
        destination = _snapshot_folder(folder, relative.parts, relative.as_posix())
        walked = []
        for entry in sorted(files + folders):
            parts = (relative / entry).parts
            if parts in placed:
                continue
            target = destination / entry
            holds_placed = any(path[: len(parts)] == parts for path in placed)
            # One lstat, as in _place: is_symlink() raises a raw
            # PermissionError on 3.12 and 3.13 in an output folder that can be
            # listed but not searched, and says False there on 3.14.
            real_folder = False
            if entry in folders:
                try:
                    real_folder = not stat.S_ISLNK((source / entry).lstat().st_mode)
                except OSError as error:
                    unlisted(error)
            if holds_placed and not real_folder:
                raise PgsoError(f"{display(str(source / entry))} is not a folder, so the snapshot cannot hold a placed file inside it")
            if real_folder and (holds_placed or os.path.lexists(target)):
                walked.append(entry)
            elif not os.path.lexists(target):
                try:
                    os.symlink(source / entry, target)
                except OSError as error:
                    # The error's filename is the link's source; the link is
                    # what could not be made.
                    raise PgsoError(
                        f"could not link the snapshot's {display((relative / entry).as_posix())}: {display(str(target))}: {error.strerror or error}"
                    ) from error
        folders[:] = walked


def _place(folder: pathlib.Path, parts: tuple[str, ...], source: pathlib.Path) -> None:
    """Writes `source` at `parts` in the snapshot, in a real folder of it
    (`_snapshot_folder`), so the file stays inside."""
    name = "/".join(parts)
    destination = _snapshot_folder(folder, parts[:-1], name) / parts[-1]
    shown = display(name)
    # One lstat in place of is_symlink() and is_file(): on 3.12 and 3.13 they
    # raise a raw PermissionError in a folder that cannot be searched, and
    # on 3.14 they say False there.
    try:
        mode = destination.lstat().st_mode
    except FileNotFoundError:
        mode = None
    except OSError as error:
        raise PgsoError(f"could not read the snapshot's {shown}: {path_error(destination, error)}") from error
    if mode is not None and (stat.S_ISLNK(mode) or stat.S_ISREG(mode)):
        remove_file(destination, f"the snapshot's {shown}")
    elif mode is not None:
        raise PgsoError(f"{shown} is a folder in the snapshot")
    # The file was checked before (`repository_copy`), but one that cannot be
    # read, such as one at mode 000, fails only here (`copy_file`).
    copy_file(source, destination, f"the file to place at {shown}", f"the snapshot's {shown}")


def _restore_owner_access(root: pathlib.Path) -> None:
    """Restore owner read/write/execute bits on `root` and every real folder
    inside it without following symlinks, so `shutil.rmtree` can remove
    read-only directories created during a run."""
    folders = [root]
    while folders:
        current = folders.pop()
        try:
            mode = current.lstat().st_mode
            if not stat.S_ISDIR(mode):
                continue
            if mode & stat.S_IRWXU != stat.S_IRWXU:
                os.chmod(current, stat.S_IMODE(mode) | stat.S_IRWXU)
            folders.extend(current.iterdir())
        except OSError:
            continue


def _chmod_owner_writable(target: pathlib.Path) -> bool:
    try:
        mode = target.lstat().st_mode
    except OSError:
        return False
    if stat.S_ISLNK(mode):
        return False
    needed = stat.S_IRWXU if stat.S_ISDIR(mode) else (stat.S_IRUSR | stat.S_IWUSR)
    if mode & needed == needed:
        return False
    try:
        os.chmod(target, stat.S_IMODE(mode) | needed)
    except OSError:
        return False
    return True


def _remove_snapshot(folder: pathlib.Path) -> None:
    """Remove the temporary snapshot `folder`, relaxing read-only permissions
    only inside `folder` and never through symlinks."""
    _restore_owner_access(folder)
    root = resolved(folder, "repository snapshot")

    def handle_error(func: Callable[[str], object], path: str, exc: BaseException) -> None:
        if not isinstance(exc, PermissionError):
            raise exc
        target = pathlib.Path(path)
        try:
            rel = target.relative_to(folder)
        except ValueError:
            try:
                rel = target.relative_to(root)
            except ValueError:
                raise exc from None
        changed = False
        if rel.parts:
            changed |= _chmod_owner_writable(target.parent)
        changed |= _chmod_owner_writable(target)
        if not changed or func not in (os.unlink, os.remove, os.rmdir):
            raise exc
        func(path)

    if sys.version_info >= (3, 12):
        shutil.rmtree(folder, onexc=handle_error)
    else:
        def handle_legacy(
            func: Callable[[str], object],
            path: str,
            exc_info: tuple[object, BaseException, object],
        ) -> None:
            handle_error(func, path, exc_info[1])

        shutil.rmtree(folder, onerror=handle_legacy)


@contextlib.contextmanager
def repository_copy(
    repo_root: pathlib.Path, label: str, placed: Mapping[str, pathlib.Path], linked: Sequence[str] = (),
) -> Iterator[pathlib.Path]:
    """Yields a new snapshot of the repository's HEAD in which each relative
    path in `placed` holds its own file, and each other entry of a `linked`
    folder, such as `zig-out`, that HEAD does not hold is a link to the
    repository's, at any depth. Removes the snapshot when the block ends."""
    repo_root = resolved(repo_root, "repository root")
    wanted = {}
    for relative, source in placed.items():
        wanted[placed_parts(relative)] = source
        try:
            missing = not checked_is_file(source) or source.stat().st_size == 0
        except OSError as error:
            # A file in a folder without search permission is an error that
            # names it, not a missing one (`checked_is_file`).
            raise PgsoError(f"could not read the file to place at {display(relative)}: {display(str(source))}: {error.strerror or error}") from error
        if missing:
            raise PgsoError(f"the file to place at {display(relative)} is missing or empty: {display(str(source))}")
    require_committed(repo_root)
    commit = _head(repo_root)
    folder = pathlib.Path(tempfile.mkdtemp(prefix=f"fx-pgso-{label}-"))
    try:
        emit_progress(f"{label}: running from a snapshot of {commit} at {display(str(folder))}")
        _extract(repo_root, commit, folder)
        for parts in _outermost(linked):
            name = "/".join(parts)
            # A placed file at the folder's own path takes its place whole.
            if parts not in wanted:
                _link_outputs(repo_root, folder, name, set(wanted))
        for parts, source in wanted.items():
            _place(folder, parts, source)
        yield folder
    finally:
        try:
            _remove_snapshot(folder)
        except (OSError, PgsoError) as error:
            # The snapshot is in a temporary folder of its own, so one left
            # behind changes nothing the repository holds; say so and go on.
            emit_progress(f"could not remove the repository snapshot {display(str(folder))}: {display(str(error))}")
