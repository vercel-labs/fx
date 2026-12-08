from __future__ import annotations

import dataclasses
import hashlib
import os
import pathlib

from scripts.zig_imports import display


MIB = 1_048_576


class PgsoError(RuntimeError):
    pass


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


def checked_is_file(path: pathlib.Path) -> bool:
    """Path.is_file(), except that a path that is there and cannot be checked
    raises its OSError on every Python (`present`)."""
    return present(path) and path.is_file()


def checked_is_dir(path: pathlib.Path) -> bool:
    """Path.is_dir(), except that a path that is there and cannot be checked
    raises its OSError on every Python (`present`)."""
    return present(path) and path.is_dir()


def path_error(path: pathlib.Path, error: OSError) -> str:
    """`path` and why `error` failed, escaped, for "could not read <what>: ".
    When the error names another file or folder, such as a locked folder
    inside `path`, that one is named after `path`."""
    failed = error.filename
    inside = ""
    if failed is not None and pathlib.Path(os.fsdecode(failed)) != path:
        inside = f"{display(os.fsdecode(failed))}: "
    return f"{display(str(path))}: {inside}{error.strerror or error}"


COPY_CHUNK_BYTES = 1 << 20


def copy_file(source: pathlib.Path, destination: pathlib.Path, read_what: str, write_what: str) -> None:
    """Copies the bytes of `source` to `destination`, with each read and write
    in its own step, so a failure names its own side: `could not read
    <read_what>: <source>: ...` or `could not write <write_what>:
    <destination>: ...`. shutil's copies cannot say this: their fast paths
    give one error with both file names, also for a full disk. A partial
    copy is removed."""

    def read_failed(error: OSError) -> PgsoError:
        return PgsoError(f"could not read {read_what}: {path_error(source, error)}")

    def write_failed(error: OSError) -> PgsoError:
        return PgsoError(f"could not write {write_what}: {path_error(destination, error)}")

    try:
        reader = open(source, "rb")
    except OSError as error:
        raise read_failed(error) from error
    with reader:
        try:
            writer = open(destination, "wb")
        except OSError as error:
            raise write_failed(error) from error
        try:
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
                writer.close()
            except OSError as error:
                raise write_failed(error) from error
        except BaseException:
            try:
                writer.close()
            except OSError:
                pass
            try:
                destination.unlink(missing_ok=True)
            except OSError:
                pass
            raise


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
    preferred_headroom_mib: float = 0.250,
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
