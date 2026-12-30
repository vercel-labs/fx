from __future__ import annotations

import dataclasses
import fnmatch
import hashlib
import os
import pathlib
import re
import shutil
import stat
import uuid
from collections.abc import Iterator

from scripts.split_opt.ir_helpers import PgsoError
from scripts.zig_imports import display


SCENARIO_NAME = re.compile(r"[a-z0-9][a-z0-9-]*")
# A Zig generic's instance name, which Zig numbers anew as other code changes.
_RENUMBERED_GENERIC = re.compile(r"__func_\d+")


def is_renumbered_generic(function: str) -> bool:
    return _RENUMBERED_GENERIC.search(function) is not None


def generic_base(name: str) -> str:
    """A Zig generic's name without the numbers Zig gives its instances."""
    return _RENUMBERED_GENERIC.sub("__func_", name)


def is_scenario_name(name: object) -> bool:
    """Whether `name` is a scenario name: lower-case letters, digits and
    hyphens, not starting with a hyphen. Such a name is one plain folder
    name, so it cannot be `..`, a path, or hold a NUL. Training and shard
    names follow the same rule."""
    return isinstance(name, str) and SCENARIO_NAME.fullmatch(name) is not None


MIB = 1_048_576
# A candidate under its ceiling but with less room than this left is not
# adopted (size_gate, preferred_headroom_met).
PREFERRED_HEADROOM_MIB = 0.250


def copy_notes(source: BaseException, target: BaseException) -> BaseException:
    """Adds each note on `source` (BaseException.add_note) to `target`, and
    returns `target`. An error made from `str(source)` keeps only its
    message, and runner.error_with_notes reads only an error's own notes."""
    for note in getattr(source, "__notes__", ()):
        target.add_note(note)
    return target


# A function name in textual LLVM IR, from its `@` to the `(` that opens its
# parameters. LLVM's AsmWriter prints quoted identifiers via printEscapedString:
# `\\` for a literal backslash and `\XX` for `"` (`\22`) and non-printable or
# non-ASCII bytes. Other names are plain identifiers.
LLVM_FUNCTION_NAME = re.compile(
    r'@("(?:[^"\\]|\\\\|\\[0-9a-fA-F]{2})*"|[-A-Za-z$._][-A-Za-z$._0-9]*)\('
)


def skip_llvm_string(line: str, index: int) -> int:
    """The index just past the quoted LLVM string that opens at `line[index]`."""
    index += 1
    while index < len(line) and line[index] != '"':
        index += 2 if line[index] == "\\" else 1
    if index >= len(line):
        raise PgsoError("invalid LLVM function definition")
    return index + 1


def find_llvm_function_at(line: str) -> int:
    """The index of the first `@` outside a quoted string, such as a Zig
    return type `%"core.Wrap(@import(\\22std\\22))"`."""
    index = 0
    while index < len(line):
        if line[index] == '"':
            index = skip_llvm_string(line, index)
        elif line[index] == "@":
            return index
        else:
            index += 1
    raise PgsoError("invalid LLVM function definition")


def decode_llvm_identifier(value: str, *, encoding: str = "utf-8") -> str:
    """`value` without its quotes and escapes. `encoding` is the one the IR
    text was read with: each escape is one byte in that encoding."""
    if not value.startswith('"'):
        return value
    raw = value[1:-1]
    decoded = bytearray()
    index = 0
    while index < len(raw):
        if raw[index] == "\\":
            if index + 1 < len(raw) and raw[index + 1] == "\\":
                decoded.append(0x5C)
                index += 2
            elif index + 2 < len(raw):
                try:
                    decoded.append(int(raw[index + 1 : index + 3], 16))
                except ValueError as error:
                    raise PgsoError("invalid escape in LLVM function name") from error
                index += 3
            else:
                raise PgsoError("invalid escape in LLVM function name")
        else:
            decoded.extend(raw[index].encode(encoding))
            index += 1
    try:
        return decoded.decode(encoding)
    except UnicodeDecodeError as error:
        raise PgsoError(f"invalid {encoding} in LLVM function name") from error


@dataclasses.dataclass(frozen=True)
class BuildIdentity:
    source_sha: str
    target: str
    host_arch: str
    zig_version: str
    llvm_version: str
    bitcode_sha256: str
    corpus_sha256: str
    update_channel: str
    generation_flags: tuple[str, ...]


@dataclasses.dataclass(frozen=True)
class ArtifactEvidence:
    size_bytes: int
    size_mib: float
    ceiling_mib: float
    headroom_mib: float
    preferred_headroom_mib: float
    preferred_headroom_met: bool


def present(path: pathlib.Path) -> bool:
    """Whether something is at `path`, following links. Only a path that is
    not there, or has a missing folder or a file on its way, is not present.
    Any other OSError raises, such as PermissionError for a path in a folder
    without search permission: Path.is_file(), is_dir() and exists() raise
    it before Python 3.14, but on 3.14 they return False, as if nothing were
    there. A NUL byte in the path is not there, as is_file() says too."""
    try:
        path.stat()
    except (FileNotFoundError, NotADirectoryError, ValueError):
        return False
    return True


def entry_present(path: pathlib.Path) -> bool:
    """Like `present`, without following a final symlink, so a dangling
    symlink is still reported as present instead of absent."""
    try:
        path.lstat()
    except (FileNotFoundError, NotADirectoryError, ValueError):
        return False
    return True


def checked_is_file(path: pathlib.Path) -> bool:
    """Path.is_file(), except that a path that is there and cannot be checked
    raises its OSError on every Python (`present`)."""
    return present(path) and path.is_file()


def checked_is_dir(path: pathlib.Path) -> bool:
    """Path.is_dir(), except that a path that is there and cannot be checked
    raises its OSError on every Python (`present`)."""
    return present(path) and path.is_dir()


def missing_or_empty(path: pathlib.Path, what: str) -> bool:
    """Whether `path` is not a file or is empty, for the caller's own
    "missing" error. A path that is there and cannot be checked is not
    missing: it raises PgsoError `could not read <what>: <path>: ...`."""
    try:
        return not checked_is_file(path) or path.stat().st_size == 0
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def read_sha256(path: pathlib.Path, what: str) -> str:
    """sha256_file(path); a read that fails is PgsoError `could not read
    <what>: <path>: ...`."""
    try:
        return sha256_file(path)
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def read_size(path: pathlib.Path, what: str) -> int:
    """The size of `path` in bytes; a stat that fails is PgsoError `could not
    read <what>: <path>: ...`."""
    try:
        return path.stat().st_size
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def hash_and_size(path: pathlib.Path, what: str) -> dict[str, object]:
    """The `sha256` and `size_bytes` of `path` for a manifest (`read_sha256`,
    `read_size`)."""
    return {"sha256": read_sha256(path, what), "size_bytes": read_size(path, what)}


def read_text(path: pathlib.Path, what: str, *, errors: str = "strict") -> str:
    """The UTF-8 text of `path`; a read that fails is PgsoError `could not
    read <what>: <path>: ...`."""
    try:
        return path.read_text(encoding="utf-8", errors=errors)
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def read_bytes(path: pathlib.Path, what: str) -> bytes:
    """The bytes of `path`; a read that fails is PgsoError `could not read
    <what>: <path>: ...`."""
    try:
        return path.read_bytes()
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def write_text(path: pathlib.Path, text: str, what: str, *, errors: str = "strict") -> None:
    """Writes `text` to `path` as UTF-8; a write that fails is PgsoError
    `could not write <what>: <path>: ...`."""
    try:
        path.write_text(text, encoding="utf-8", errors=errors)
    except OSError as error:
        raise PgsoError(f"could not write {what}: {path_error(path, error)}") from error


def write_text_replacing(path: pathlib.Path, text: str, what: str) -> None:
    """Writes `text` to a temporary file beside `path` and moves it over
    `path`, so a reader sees the old text or the new, never a part. The
    folder is made first. A step that fails is a PgsoError that names
    `what`, and a temporary file that stays gets a note."""
    make_folder(path.parent, f"folder for {what}")
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    # The removal always runs: a stop can come after the open made the file
    # and before `made` is set (remove_left_file then notes a file that is
    # still to be seen). A file never made gets no note: in a folder that
    # cannot be searched the open fails, and so does its removal.
    made = False
    try:
        try:
            with temporary.open("x", encoding="utf-8") as writer:
                made = True
                writer.write(text)
        except OSError as error:
            raise PgsoError(f"could not write {what}: {path_error(temporary, error)}") from error
        try:
            os.replace(temporary, path)
        except OSError as error:
            raise PgsoError(f"could not write {what}: {path_error(path, error)}") from error
    except BaseException as error:
        # Also on Ctrl+C or SystemExit: no temporary file is left behind.
        remove_left_file(temporary, what, error, made=made)
        raise


def remove_file(path: pathlib.Path, what: str, *, missing_ok: bool = False) -> None:
    """Removes the file `path`; a removal that fails is PgsoError `could not
    remove <what>: <path>: ...`. With `missing_ok`, a file that is not there
    is not an error."""
    try:
        path.unlink(missing_ok=missing_ok)
    except OSError as error:
        raise PgsoError(f"could not remove {what}: {path_error(path, error)}") from error


def remove_left_file(path: pathlib.Path, what: str, error: BaseException, *, made: bool = False) -> None:
    """After `error`, removes the temporary file `path` that the failed step
    may have made, also on Ctrl+C. The removal always runs. A file that
    stays gets a note on `error` when the caller knows it was `made`, such
    as after the step that writes it ended, or when it is still to be seen.
    A file that was never made gets none: in a folder that cannot be
    searched, its removal fails too. lexists cannot see a file in such a
    folder, so only `made` tells that one."""
    try:
        path.unlink(missing_ok=True)
    except OSError:
        if made or os.path.lexists(path):
            error.add_note(f"the temporary {what} {display(str(path))} could not be removed")


def move_file(source: pathlib.Path, destination: pathlib.Path, what: str) -> None:
    """`os.replace(source, destination)`; a move that fails is PgsoError
    `could not write <what>: <destination>: ...`, as the write side of
    copy_file names it."""
    try:
        os.replace(source, destination)
    except OSError as error:
        raise PgsoError(f"could not write {what}: {path_error(destination, error)}") from error


def read_start(path: pathlib.Path, count: int, what: str) -> bytes:
    """The first `count` bytes of `path`, such as a file's magic number; a
    read that fails is PgsoError `could not read <what>: <path>: ...`."""
    try:
        with path.open("rb") as stream:
            return stream.read(count)
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def text_lines(path: pathlib.Path, what: str, *, errors: str = "strict") -> Iterator[str]:
    """The UTF-8 lines of `path`, read as they are used, for a file too large
    to read at once, such as an IR text; a read that fails is PgsoError
    `could not read <what>: <path>: ...`. A caller that stops early closes
    the file when it lets go of the lines."""
    try:
        with path.open("r", encoding="utf-8", errors=errors) as stream:
            yield from stream
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def make_folder(path: pathlib.Path, what: str, *, parents: bool = True, exist_ok: bool = True) -> None:
    """`path.mkdir(parents=parents, exist_ok=exist_ok)`; a folder that
    cannot be made, or one that is there already without `exist_ok`, is
    PgsoError `could not create <what>: <path>: ...`, which names the folder
    on its way that failed."""
    try:
        path.mkdir(parents=parents, exist_ok=exist_ok)
    except OSError as error:
        raise PgsoError(f"could not create {what}: {path_error(path, error)}") from error


def resolved(path: pathlib.Path, what: str) -> pathlib.Path:
    """`path.resolve()`. Python 3.12 raises RuntimeError for a symlink loop
    (3.13 and later return the path, and the next check raises ELOOP): that
    is PgsoError `could not read <what>: <path>: symlink loop`."""
    try:
        return path.resolve()
    except RuntimeError as error:
        raise PgsoError(f"could not read {what}: {display(str(path))}: symlink loop") from error
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def matching_names(folder: pathlib.Path, pattern: str) -> set[str]:
    """The names of the entries directly in `folder` that match `pattern`, as
    `folder.glob(pattern)` gives them: case and all, hidden names too, and
    any kind of entry, a link or a folder. Path.glob gives no names for a
    folder it cannot list; this raises that folder's OSError. A folder that
    is not there has no entries, as before."""
    try:
        with os.scandir(folder) as entries:
            return {entry.name for entry in entries if fnmatch.fnmatchcase(entry.name, pattern)}
    except (FileNotFoundError, NotADirectoryError):
        return set()


def raw_profiles(folder: pathlib.Path, what: str = "raw profile folder") -> set[pathlib.Path]:
    """The `*.profraw` entries in `folder` (`matching_names`). A folder that
    cannot be listed is PgsoError `could not read <what>: ...`: Path.glob
    gave nothing for it, which read as a run that wrote no profile."""
    try:
        return {folder / name for name in matching_names(folder, "*.profraw")}
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(folder, error)}") from error


def raw_profiles_under(root: pathlib.Path, what: str) -> set[pathlib.Path]:
    """The `*.profraw` entries in `root` and every folder under it, as
    `root.rglob("*.profraw")` gives them: hidden folders count, a link counts
    by its name, and a linked folder is not entered. Path.rglob skips a
    folder that it cannot list; this walk is PgsoError `could not read
    <what>: ...` for it. A root that is not there has none."""

    def stop(error: OSError) -> None:
        raise error

    try:
        if not present(root):
            return set()
        found = set()
        for folder, folders, files in os.walk(root, onerror=stop):
            found |= {pathlib.Path(folder) / name for name in (*folders, *files) if fnmatch.fnmatchcase(name, "*.profraw")}
        return found
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(root, error)}") from error


def path_error(path: pathlib.Path, error: OSError) -> str:
    """`path` and why `error` failed, escaped, for "could not read <what>: ".
    When the error names another file or folder, such as a locked folder
    inside `path`, that one is named after `path`."""
    failed = error.filename
    inside = ""
    if failed is not None and pathlib.Path(os.fsdecode(failed)) != path:
        inside = f"{display(os.fsdecode(failed))}: "
    return f"{display(str(path))}: {inside}{error.strerror or error}"


def resolve_executable(command: str, kind: str, label: str) -> pathlib.Path:
    """The executable file that shutil.which finds for `command`, with links
    resolved. Errors name `kind` and `label`: `missing <kind>: <label>`,
    `could not read <kind>: <label>: <path>: ...` and `<kind> is not usable:
    <label>: <path>`. which() gives None also for a path it cannot check,
    such as one in a folder without search permission, so a `command` with a
    folder part that is there and cannot be checked is not missing."""
    found = shutil.which(command)
    if found is None:
        if os.path.dirname(command):
            given = pathlib.Path(command)
            try:
                present(given)
            except OSError as error:
                raise PgsoError(f"could not read {kind}: {label}: {path_error(given, error)}") from error
        raise PgsoError(f"missing {kind}: {label}")
    executable = resolved(pathlib.Path(found), f"{kind}: {label}")
    try:
        usable = checked_is_file(executable) and os.access(executable, os.X_OK)
    except OSError as error:
        raise PgsoError(f"could not read {kind}: {label}: {path_error(executable, error)}") from error
    if not usable:
        raise PgsoError(f"{kind} is not usable: {label}: {executable}")
    return executable


COPY_CHUNK_BYTES = 1 << 20


def copy_file(
    source: pathlib.Path,
    destination: pathlib.Path,
    read_what: str,
    write_what: str,
    *,
    keep_mode: bool = False,
) -> None:
    """Copies the bytes of `source` to `destination`, with each read and write
    in its own step, so a failure names its own side: `could not read
    <read_what>: <source>: ...` or `could not write <write_what>:
    <destination>: ...`. shutil's copies cannot say this: their fast paths
    give one error with both file names, also for a full disk. A
    `destination` that is `source` itself, by another name or a link, is an
    error, since opening it for writing would empty it. With `keep_mode`, the
    copy gets the mode of the source it read, from the open source, so it is
    the mode of the bytes copied even when the source is gone by then. A
    partial copy, or a copy whose mode could not be set, is removed, and when
    it cannot be, the error says so."""

    def read_failed(error: OSError) -> PgsoError:
        return PgsoError(f"could not read {read_what}: {path_error(source, error)}")

    def write_failed(error: OSError) -> PgsoError:
        return PgsoError(f"could not write {write_what}: {path_error(destination, error)}")

    try:
        reader = open(source, "rb")
    except OSError as error:
        raise read_failed(error) from error
    try:
        # The open source, not its path: a source removed after it was
        # opened is still the bytes copied, and its own mode.
        source_stat = _open_file_stat(reader, read_failed)
        mode = stat.S_IMODE(source_stat.st_mode) if keep_mode else None
        if _is_file_of(source_stat, destination, write_failed):
            raise PgsoError(f"{write_what} is the same file as {read_what}: {display(str(destination))}")
        try:
            writer = open(destination, "wb")
        except OSError as error:
            raise write_failed(error) from error
        try:
            _copy_chunks(reader, writer, read_failed, write_failed)
            if mode is not None:
                try:
                    os.chmod(destination, mode)
                except OSError as error:
                    raise write_failed(error) from error
        except BaseException as error:
            # An interrupt stays as it is; only a copy error gets the note.
            if _remove_partial_copy(writer, destination) or not isinstance(error, PgsoError):
                raise
            raise copy_notes(error, PgsoError(
                f"{error}; the partial copy {display(str(destination))} could not be removed"
            )) from error.__cause__
    finally:
        _close_quietly(reader)


def copy_executable(source: pathlib.Path, destination: pathlib.Path, read_what: str, write_what: str) -> None:
    """copy_file with the source's mode on the copy, so a program stays one."""
    copy_file(source, destination, read_what, write_what, keep_mode=True)


def _open_file_stat(reader, read_failed) -> os.stat_result:
    """os.fstat of the file `reader` has open."""
    try:
        return os.fstat(reader.fileno())
    except OSError as error:
        raise read_failed(error) from error


def _is_file_of(source_stat: os.stat_result, destination: pathlib.Path, write_failed) -> bool:
    """Whether `destination`, following links, is the file of `source_stat`.
    A destination that is not there is not, as `present` says; any other
    error checking it raises write_failed."""
    try:
        destination_stat = destination.stat()
    except (FileNotFoundError, NotADirectoryError, ValueError):
        return False
    except OSError as error:
        raise write_failed(error) from error
    return os.path.samestat(source_stat, destination_stat)


def _copy_chunks(reader, writer, read_failed, write_failed) -> None:
    """Writes every chunk `reader` gives to `writer`, then closes `reader`
    and `writer`. Each failed step raises the PgsoError of its side."""
    while True:
        try:
            chunk = reader.read(COPY_CHUNK_BYTES)
        except OSError as error:
            raise read_failed(error) from error
        if not chunk:
            break
        try:
            writer.write(chunk)
        except OSError as error:
            raise write_failed(error) from error
    try:
        reader.close()
    except OSError as error:
        raise read_failed(error) from error
    try:
        writer.close()
    except OSError as error:
        raise write_failed(error) from error


def _close_quietly(reader) -> None:
    """Closes `reader` once the copy is over. On success _copy_chunks closed
    it already and checked that close; after a failure the error in flight
    says what failed, so a close that fails too adds nothing."""
    try:
        reader.close()
    except OSError:
        pass


def _remove_partial_copy(writer, destination: pathlib.Path) -> bool:
    """Closes `writer` and removes `destination`. False when the copy is left."""
    try:
        writer.close()
    except OSError:
        # The copy is removed next; a close that fails changes nothing there.
        pass
    try:
        destination.unlink(missing_ok=True)
    except OSError:
        return False
    return True


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def profile_evidence(
    path: pathlib.Path,
    *,
    merged_raw_profiles: int,
) -> dict[str, object]:
    try:
        # A profile in a folder without search permission, or one that cannot
        # be read for its hash, is an error that names it.
        size = path.stat().st_size if checked_is_file(path) else 0
        digest = sha256_file(path) if size else ""
    except OSError as error:
        raise PgsoError(f"could not read profile: {display(str(path))}: {error.strerror or error}") from error
    if size == 0:
        raise PgsoError(f"profile is missing or empty: {path}")
    if merged_raw_profiles <= 0:
        raise PgsoError("merged raw profile count must be positive")
    return {
        "sha256": digest,
        "size_bytes": size,
        "merged_raw_profiles": merged_raw_profiles,
    }


def verify_identity(expected: BuildIdentity, actual: BuildIdentity) -> None:
    for field in dataclasses.fields(BuildIdentity):
        expected_value = getattr(expected, field.name)
        actual_value = getattr(actual, field.name)
        if expected_value != actual_value:
            raise PgsoError(
                f"identity mismatch: {field.name}: "
                f"expected {expected_value!r}, got {actual_value!r}"
            )


def bytes_to_mib(byte_count: int) -> float:
    return byte_count / MIB


def size_gate(
    byte_count: int,
    ceiling_mib: float,
    preferred_headroom_mib: float = PREFERRED_HEADROOM_MIB,
) -> ArtifactEvidence:
    if byte_count <= 0:
        raise PgsoError("artifact is empty or has an invalid negative size")

    size_mib = bytes_to_mib(byte_count)
    if size_mib > ceiling_mib:
        raise PgsoError(
            f"artifact size {size_mib:.6f} MiB exceeds "
            f"{ceiling_mib:.3f} MiB ceiling"
        )

    headroom_mib = ceiling_mib - size_mib
    return ArtifactEvidence(
        size_bytes=byte_count,
        size_mib=size_mib,
        ceiling_mib=ceiling_mib,
        headroom_mib=headroom_mib,
        preferred_headroom_mib=preferred_headroom_mib,
        preferred_headroom_met=headroom_mib >= preferred_headroom_mib,
    )


def require_empty_stderr(stage: str, stderr: str) -> None:
    if stderr:
        raise PgsoError(f"{stage} wrote unexpected stderr: {stderr}")
