"""Fail-closed release guard for fx split-opt candidates and packaged release assets.

Enforces that release packaging, macOS signing, and release publishing accept
only verified split-opt artifacts built for the exact commit, target, and
version, and rejects unverified or tampered binaries before tagging or CDN
upload.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import struct
import sys
import tarfile
import uuid
import zlib
from collections.abc import Mapping, Sequence
from typing import Any, TextIO

from scripts import check_stable, zig_text
from scripts.split_opt.ir_helpers import LEGACY_COMMAND_MARKER, display_line, path_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_VERSION_FILE = REPO_ROOT / "src" / "version.zig"
DEFAULT_SPLIT_OPT_BASELINE = REPO_ROOT / "scripts" / "split_opt_artifact_baseline.json"
DEFAULT_BINARY_CEILINGS = REPO_ROOT / "scripts" / "binary-size-ceilings.json"

SPLIT_OPT_TARGETS = ("aarch64-linux", "x86_64-linux", "aarch64-macos")
ALL_RELEASE_TARGETS = (*SPLIT_OPT_TARGETS, "x86_64-macos")
RELEASE_MODES = ("split-opt",)

_CONTINUATION_GUTTER = " " * 5 + "| "

ARCHIVE_TO_TARGET = {
    "fx-linux-aarch64.tar.gz": "aarch64-linux",
    "fx-linux-x86_64.tar.gz": "x86_64-linux",
    "fx-macos-aarch64.tar.gz": "aarch64-macos",
    "fx-macos-x86_64.tar.gz": "x86_64-macos",
}
TARGET_TO_ARCHIVE = {target: archive for archive, target in ARCHIVE_TO_TARGET.items()}
TARGET_TO_PROOF = {
    "aarch64-macos": "fx-macos-aarch64.release-proof.json",
    "x86_64-macos": "fx-macos-x86_64.release-proof.json",
}
EXPECTED_ARCHIVE_MEMBERS = frozenset({"fx", "LICENSE", "THIRD_PARTY_NOTICES.md"})

# Bounded Mach-O size change from Developer ID + notarization signing relative
# to the ad-hoc signed split-opt candidate. Measured delta on v0.0.21 is +144 bytes;
# allow small shrink from page-size normalization and growth for certificate
# chains while remaining well below the ~6-7 MiB gap to plain ReleaseSafe.
MACOS_SIGN_MAX_SHRINK_BYTES = 64 * 1024
MACOS_SIGN_MAX_GROWTH_BYTES = 512 * 1024

_HEX64 = re.compile(r"^[0-9a-f]{64}$")
_HEX40 = re.compile(r"^[0-9a-f]{40}$")
_HEX_LOWER = re.compile(r"^[0-9a-f]+$")
_SEMVER = re.compile(r"^v?((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))$")
_VERSION_ZIG = re.compile(r'^pub const version = "((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))";', re.MULTILINE)
_SHA256_LINE = re.compile(r"^([0-9a-fA-F]{64}) [ *](.+)$")

_ELF_MAGIC = b"\x7fELF"
_ELF_CLASS_64 = 2
_ELF_DATA_LSB = 1
_ELF_MACHINES = {
    "aarch64-linux": 183,  # EM_AARCH64
    "x86_64-linux": 62,    # EM_X86_64
}
_MACHO_MAGIC_64_LE = 0xFEEDFACF
_MACHO_EXECUTE = 2
_MACHO_LC_SEGMENT_64 = 0x19
_MACHO_LC_CODE_SIGNATURE = 0x1D
_MACHO_CPUTYPES = {
    "aarch64-macos": 0x0100000C,  # CPU_TYPE_ARM64
    "x86_64-macos": 0x01000007,   # CPU_TYPE_X86_64
}
_CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
_CSMAGIC_CODEDIRECTORY = 0xFADE0C02
_CSMAGIC_BLOBWRAPPER = 0xFADE0B01
_CSSLOT_CODEDIRECTORY = 0x00000000
_CSSLOT_ALTERNATE_CODEDIRECTORIES_START = 0x00001000
_CSSLOT_ALTERNATE_CODEDIRECTORIES_END = 0x00001005
_CSSLOT_SIGNATURESLOT = 0x00010000
_CS_ADHOC = 0x00000002
_CS_RUNTIME = 0x00010000
_PROFILE_SECTION_PREFIXES = ("__llvm_prf_", ".llvm_prf_")
_PROFILE_SECTION_PREFIXES_BYTES = tuple(prefix.encode("ascii") for prefix in _PROFILE_SECTION_PREFIXES)


def _is_exact_int(value: object, expected: int) -> bool:
    return type(value) is int and value == expected


class ReleaseGuardError(RuntimeError):
    pass


def normalize_version(raw: str) -> str:
    match = _SEMVER.fullmatch(raw.strip())
    if match is None:
        raise ReleaseGuardError(f"version is not strict SemVer: {raw!r}")
    return match.group(1)


def read_version_file(path: pathlib.Path = DEFAULT_VERSION_FILE) -> str:
    try:
        text = zig_text.read(path)
    except OSError as error:
        raise ReleaseGuardError(f"could not read version file {path}: {error}") from error
    match = _VERSION_ZIG.search(text)
    if match is None:
        raise ReleaseGuardError(f"version file {path} has no strict SemVer pub const version")
    return match.group(1)


def require_commit_sha(raw: str) -> str:
    value = raw.strip()
    if _HEX40.fullmatch(value) is None:
        raise ReleaseGuardError(f"commit SHA must be 40 lowercase hex chars, got {raw!r}")
    return value


def require_sha256(raw: str, label: str) -> str:
    value = raw.strip()
    if _HEX64.fullmatch(value) is None:
        raise ReleaseGuardError(f"{label} must be 64 lowercase hex chars, got {raw!r}")
    return value


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _path_present(path: pathlib.Path) -> bool:
    try:
        path.stat()
    except (FileNotFoundError, NotADirectoryError, ValueError):
        return False
    return True


def _path_is_file(path: pathlib.Path) -> bool:
    return _path_present(path) and path.is_file()


def _path_is_dir(path: pathlib.Path) -> bool:
    return _path_present(path) and path.is_dir()


def _sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _write_text_replacing(path: pathlib.Path, text: str, what: str) -> None:
    """Write `text` to a sibling temporary file and atomically replace `path`."""
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        raise ReleaseGuardError(
            f"could not create folder for {what}: {path_error(path.parent, error)}"
        ) from error
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    made = False
    try:
        try:
            with temporary.open("x", encoding="utf-8") as writer:
                made = True
                writer.write(text)
        except OSError as error:
            raise ReleaseGuardError(f"could not write {what}: {path_error(temporary, error)}") from error
        try:
            os.replace(temporary, path)
        except OSError as error:
            raise ReleaseGuardError(f"could not write {what}: {path_error(path, error)}") from error
    except BaseException as error:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            if made or os.path.lexists(temporary):
                error.add_note(f"the temporary {what} {display_line(str(temporary))} could not be removed")
        raise


def entry_text(text: str) -> str:
    """Escape `text` for stderr and CI logs, keeping each later line behind a gutter."""
    escaped = "\n".join(
        "\t".join(display_line(part) for part in line.split("\t"))
        for line in text.split("\n")
    )
    return escaped.replace("\n", "\n" + _CONTINUATION_GUTTER)


def _json_result(value: object, **dumps_options: Any) -> str:
    return json.dumps(value, **dumps_options).replace(LEGACY_COMMAND_MARKER, "##\\u005b") + "\n"


def _show(sink: TextIO, text: str) -> None:
    sink.write(text)
    sink.flush()


def _load_json(path: pathlib.Path, label: str) -> dict[str, object]:
    if not _path_is_file(path):
        raise ReleaseGuardError(f"{label} does not exist: {path}")
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ReleaseGuardError(f"could not read {label} {path}: {error}") from error
    if not isinstance(payload, dict):
        raise ReleaseGuardError(f"{label} must be a JSON object: {path}")
    return payload


def check_binary_format(
    data: bytes,
    target: str,
    label: str,
    *,
    check_markers: bool = True,
) -> list[str]:
    """Check executable header, CPU architecture, profile sections, and stable markers."""
    errors: list[str] = []
    if not data:
        return [f"{label}: executable is empty"]

    if target in _ELF_MACHINES:
        errors.extend(_check_elf64(data, _ELF_MACHINES[target], target, label))
    elif target in _MACHO_CPUTYPES:
        errors.extend(_check_macho64(data, _MACHO_CPUTYPES[target], target, label))
    else:
        errors.append(f"{label}: unsupported target {target!r}")

    if check_markers:
        markers = [marker.decode("ascii", errors="replace") for marker in check_stable.MARKERS if marker in data]
        if markers:
            errors.append(f"{label}: contains experimental markers: {', '.join(markers)}")
    return errors


def _check_elf64(data: bytes, expected_machine: int, target: str, label: str) -> list[str]:
    if len(data) < 64 or data[:4] != _ELF_MAGIC:
        return [f"{label}: expected 64-bit ELF executable for {target}"]
    ei_class, ei_data = data[4], data[5]
    if ei_class != _ELF_CLASS_64 or ei_data != _ELF_DATA_LSB:
        return [f"{label}: expected little-endian 64-bit ELF for {target}"]
    _e_type, e_machine = struct.unpack_from("<HH", data, 16)
    if e_machine != expected_machine:
        return [f"{label}: ELF machine {e_machine} does not match {target} ({expected_machine})"]

    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
    if e_shnum == 0 or e_shoff == 0:
        found = [
            prefix.decode("ascii")
            for prefix in _PROFILE_SECTION_PREFIXES_BYTES
            if prefix in data
        ]
        if found:
            return [f"{label}: sectionless ELF contains LLVM profile markers: {', '.join(found)}"]
        return []
    if e_shentsize < 64 or e_shstrndx >= e_shnum:
        return [f"{label}: invalid ELF section header table"]
    table_end = e_shoff + e_shentsize * e_shnum
    if table_end > len(data):
        return [f"{label}: truncated ELF section header table"]

    shstr_hdr = e_shoff + e_shentsize * e_shstrndx
    str_off, str_size = struct.unpack_from("<QQ", data, shstr_hdr + 24)
    if str_off + str_size > len(data):
        return [f"{label}: truncated ELF section string table"]
    strtab = data[str_off : str_off + str_size]

    profile_sections: list[str] = []
    for idx in range(e_shnum):
        sh_name = struct.unpack_from("<I", data, e_shoff + idx * e_shentsize)[0]
        if sh_name >= len(strtab):
            continue
        end = strtab.find(b"\x00", sh_name)
        name = strtab[sh_name : len(strtab) if end == -1 else end].decode("utf-8", errors="replace")
        if name.startswith(_PROFILE_SECTION_PREFIXES):
            profile_sections.append(name)
    if profile_sections:
        return [f"{label}: contains LLVM profile sections: {', '.join(profile_sections)}"]
    return []


def _check_macho64(data: bytes, expected_cputype: int, target: str, label: str) -> list[str]:
    if len(data) < 32:
        return [f"{label}: expected 64-bit Mach-O executable for {target}"]
    magic, cputype, _cpusubtype, filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != _MACHO_MAGIC_64_LE:
        return [f"{label}: expected thin 64-bit Mach-O executable for {target} (magic=0x{magic:08x})"]
    if cputype != expected_cputype:
        return [f"{label}: Mach-O cputype 0x{cputype:08x} does not match {target} (0x{expected_cputype:08x})"]
    if filetype != _MACHO_EXECUTE:
        return [f"{label}: Mach-O filetype {filetype} is not MH_EXECUTE"]
    if 32 + sizeofcmds > len(data):
        return [f"{label}: truncated Mach-O load commands"]

    offset = 32
    end = 32 + sizeofcmds
    profile_sections: list[str] = []
    for _ in range(ncmds):
        if offset + 8 > end:
            return [f"{label}: truncated Mach-O load command header"]
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > end:
            return [f"{label}: invalid Mach-O load command size {cmdsize}"]
        if cmd == _MACHO_LC_SEGMENT_64 and cmdsize >= 72:
            nsects = struct.unpack_from("<I", data, offset + 64)[0]
            sect_offset = offset + 72
            if sect_offset + nsects * 80 > offset + cmdsize:
                return [f"{label}: truncated Mach-O segment sections"]
            for s_idx in range(nsects):
                raw_name = data[sect_offset + s_idx * 80 : sect_offset + s_idx * 80 + 16]
                sectname = raw_name.split(b"\x00", 1)[0].decode("utf-8", errors="replace")
                if sectname.startswith(_PROFILE_SECTION_PREFIXES):
                    profile_sections.append(sectname)
        offset += cmdsize
    if profile_sections:
        return [f"{label}: contains LLVM profile sections: {', '.join(profile_sections)}"]
    return []


def check_macos_developer_id_signature(data: bytes, target: str, label: str) -> list[str]:
    """Require an embedded Developer ID + hardened runtime Mach-O code signature."""
    if target not in _MACHO_CPUTYPES:
        return [f"{label}: unsupported macOS target {target!r}"]
    if len(data) < 32:
        return [f"{label}: expected 64-bit Mach-O executable for {target}"]
    magic, cputype, _cpusubtype, filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != _MACHO_MAGIC_64_LE:
        return [f"{label}: expected thin 64-bit Mach-O executable for {target} (magic=0x{magic:08x})"]
    if cputype != _MACHO_CPUTYPES[target]:
        return [f"{label}: Mach-O cputype 0x{cputype:08x} does not match {target} (0x{_MACHO_CPUTYPES[target]:08x})"]
    if filetype != _MACHO_EXECUTE:
        return [f"{label}: Mach-O filetype {filetype} is not MH_EXECUTE"]
    if 32 + sizeofcmds > len(data):
        return [f"{label}: truncated Mach-O load commands"]

    offset = 32
    end = 32 + sizeofcmds
    code_sig_cmds: list[tuple[int, int]] = []
    for _ in range(ncmds):
        if offset + 8 > end:
            return [f"{label}: truncated Mach-O load command header"]
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > end:
            return [f"{label}: invalid Mach-O load command size {cmdsize}"]
        if cmd == _MACHO_LC_CODE_SIGNATURE:
            if cmdsize < 16:
                return [f"{label}: invalid LC_CODE_SIGNATURE load command size {cmdsize}"]
            dataoff, datasize = struct.unpack_from("<II", data, offset + 8)
            code_sig_cmds.append((dataoff, datasize))
        offset += cmdsize

    if not code_sig_cmds:
        return [f"{label}: missing LC_CODE_SIGNATURE load command (macOS binary is unsigned)"]
    if len(code_sig_cmds) != 1:
        return [f"{label}: expected one LC_CODE_SIGNATURE load command, found {len(code_sig_cmds)}"]

    dataoff, datasize = code_sig_cmds[0]
    if dataoff < 32 or datasize < 12 or dataoff + datasize > len(data):
        return [
            f"{label}: LC_CODE_SIGNATURE data range [{dataoff}, {dataoff + datasize}) "
            f"is out of bounds for {len(data)} B binary"
        ]

    sb_magic, sb_len, sb_count = struct.unpack_from(">III", data, dataoff)
    if sb_magic != _CSMAGIC_EMBEDDED_SIGNATURE:
        return [
            f"{label}: invalid Mach-O code signature SuperBlob magic 0x{sb_magic:08x} "
            f"(expected 0x{_CSMAGIC_EMBEDDED_SIGNATURE:08x})"
        ]
    if sb_len < 12 or sb_len > datasize:
        return [
            f"{label}: Mach-O code signature SuperBlob length {sb_len} "
            f"is out of bounds for datasize {datasize}"
        ]
    index_end = 12 + sb_count * 8
    if index_end > sb_len:
        return [
            f"{label}: Mach-O code signature SuperBlob index table ({sb_count} entries) "
            f"exceeds SuperBlob length {sb_len}"
        ]

    found_primary_cd = False
    found_cms = False
    errors: list[str] = []
    for idx in range(sb_count):
        slot_type, slot_offset = struct.unpack_from(">II", data, dataoff + 12 + idx * 8)
        if slot_offset < index_end or slot_offset + 8 > sb_len:
            errors.append(
                f"{label}: code signature slot 0x{slot_type:x} offset {slot_offset} "
                f"is out of bounds for SuperBlob length {sb_len}"
            )
            continue
        blob_magic, blob_len = struct.unpack_from(">II", data, dataoff + slot_offset)
        if blob_len < 8 or slot_offset + blob_len > sb_len:
            errors.append(
                f"{label}: code signature slot 0x{slot_type:x} length {blob_len} "
                f"is out of bounds for SuperBlob length {sb_len}"
            )
            continue

        if (
            slot_type == _CSSLOT_CODEDIRECTORY
            or _CSSLOT_ALTERNATE_CODEDIRECTORIES_START <= slot_type < _CSSLOT_ALTERNATE_CODEDIRECTORIES_END
        ):
            if slot_type == _CSSLOT_CODEDIRECTORY:
                if found_primary_cd:
                    errors.append(f"{label}: duplicate primary CodeDirectory slot")
                found_primary_cd = True
            if blob_magic != _CSMAGIC_CODEDIRECTORY:
                errors.append(
                    f"{label}: CodeDirectory slot 0x{slot_type:x} has magic 0x{blob_magic:08x}, "
                    f"expected 0x{_CSMAGIC_CODEDIRECTORY:08x}"
                )
                continue
            if blob_len < 16:
                errors.append(f"{label}: CodeDirectory slot 0x{slot_type:x} is truncated ({blob_len} B)")
                continue
            _cd_version, cd_flags = struct.unpack_from(">II", data, dataoff + slot_offset + 8)
            if cd_flags & _CS_ADHOC:
                errors.append(
                    f"{label}: macOS binary is ad-hoc signed "
                    f"(CodeDirectory flags=0x{cd_flags:x}, CS_ADHOC set)"
                )
            if (cd_flags & _CS_RUNTIME) == 0:
                errors.append(
                    f"{label}: macOS binary lacks hardened runtime "
                    f"(CodeDirectory flags=0x{cd_flags:x}, CS_RUNTIME clear)"
                )
        elif slot_type == _CSSLOT_SIGNATURESLOT:
            if found_cms:
                errors.append(f"{label}: duplicate CMS signature slot")
            found_cms = True
            if blob_magic != _CSMAGIC_BLOBWRAPPER:
                errors.append(
                    f"{label}: CMS signature slot has magic 0x{blob_magic:08x}, "
                    f"expected 0x{_CSMAGIC_BLOBWRAPPER:08x}"
                )
            elif blob_len <= 8:
                errors.append(
                    f"{label}: macOS binary has empty CMS signature slot "
                    f"({blob_len} B; expected Developer ID CMS > 8 B)"
                )

    if not found_primary_cd:
        errors.append(f"{label}: Mach-O code signature is missing CodeDirectory slot (0x0)")
    if not found_cms:
        errors.append(f"{label}: Mach-O code signature is missing CMS signature slot (0x10000)")
    return errors


def _load_split_opt_baseline_limit(
    baseline_path: pathlib.Path,
    target: str,
) -> tuple[int | None, list[str]]:
    try:
        doc = _load_json(baseline_path, "split-opt artifact baseline")
    except ReleaseGuardError as error:
        return None, [str(error)]
    entry = doc.get(target)
    if not isinstance(entry, dict):
        return None, [f"{target}: missing from split-opt artifact baseline {baseline_path}"]
    limit = entry.get("max_binary_bytes")
    if type(limit) is not int or limit <= 0:
        return None, [
            f"{target}: split-opt artifact baseline max_binary_bytes must be a positive integer, got {limit!r}"
        ]
    return limit, []


def _load_binary_ceiling(
    ceilings_path: pathlib.Path,
    target: str,
) -> tuple[int | None, list[str]]:
    if not _path_is_file(ceilings_path):
        return None, []
    try:
        doc = _load_json(ceilings_path, "binary size ceilings")
    except ReleaseGuardError as error:
        return None, [str(error)]
    if target not in doc:
        return None, []
    entry = doc[target]
    limit = entry.get("bytes") if isinstance(entry, dict) else None
    if type(limit) is not int or limit <= 0:
        return None, [f"{target}: binary size ceiling bytes must be a positive integer, got {limit!r}"]
    return limit, []


def _verify_split_opt_summary(
    summary: Mapping[str, object],
    *,
    target: str,
    commit_sha: str | None,
    version: str | None,
    label: str,
) -> tuple[str | None, int | None, str | None, str | None, list[str]]:
    """Validate an enriched split-opt summary.json object."""
    errors: list[str] = []
    if summary.get("artifact") != "fx":
        errors.append(f"{label}: summary artifact is {summary.get('artifact')!r}, expected 'fx'")
    if summary.get("target") != target:
        errors.append(f"{label}: summary target is {summary.get('target')!r}, expected {target!r}")
    if summary.get("optimize") != "ReleaseSafe":
        errors.append(f"{label}: summary optimize is {summary.get('optimize')!r}, expected 'ReleaseSafe'")
    if summary.get("skip_link") is not False:
        errors.append(f"{label}: summary skip_link is {summary.get('skip_link')!r}, expected false")

    source_sha = summary.get("source_sha")
    if not isinstance(source_sha, str) or _HEX40.fullmatch(source_sha) is None:
        errors.append(f"{label}: summary source_sha must be 40 lowercase hex chars, got {source_sha!r}")
    elif commit_sha is not None and source_sha != commit_sha:
        errors.append(f"{label}: summary source_sha {source_sha!r} != expected commit {commit_sha!r}")

    app_version = summary.get("app_version")
    if not isinstance(app_version, str) or not app_version:
        errors.append(f"{label}: summary app_version must be a non-empty string, got {app_version!r}")
    elif version is not None and app_version != version:
        errors.append(f"{label}: summary app_version {app_version!r} != expected {version!r}")

    if "git_commit" in summary and summary["git_commit"] is not None:
        git_commit = summary["git_commit"]
        valid_hex = (
            isinstance(git_commit, str)
            and _HEX_LOWER.fullmatch(git_commit) is not None
            and 7 <= len(git_commit) <= 40
        )
        matches_commit = commit_sha is None or (valid_hex and commit_sha.startswith(git_commit))
        if not valid_hex or not matches_commit:
            expected_desc = commit_sha if commit_sha is not None else "expected commit"
            errors.append(
                f"{label}: summary git_commit {git_commit!r} must be a lowercase hex commit "
                f"(length >= 7) matching {expected_desc!r}"
            )

    raw_zig = summary.get("zig_version")
    zig_version: str | None = None
    if not isinstance(raw_zig, str) or not raw_zig.strip():
        errors.append(f"{label}: summary zig_version must be a non-empty string, got {raw_zig!r}")
    else:
        zig_version = raw_zig

    raw_llvm = summary.get("llvm_version")
    llvm_version: str | None = None
    if not isinstance(raw_llvm, str) or not raw_llvm.strip():
        errors.append(f"{label}: summary llvm_version must be a non-empty string, got {raw_llvm!r}")
    else:
        llvm_version = raw_llvm

    raw_sha = summary.get("output_sha256")
    output_sha: str | None = None
    if not isinstance(raw_sha, str) or _HEX64.fullmatch(raw_sha) is None:
        errors.append(f"{label}: summary output_sha256 must be 64 lowercase hex chars, got {raw_sha!r}")
    else:
        output_sha = raw_sha

    sizes = summary.get("sizes_bytes")
    output_size: int | None = None
    if not isinstance(sizes, dict):
        errors.append(f"{label}: summary sizes_bytes must be a JSON object")
    else:
        raw_size = sizes.get("output_binary")
        if type(raw_size) is not int or raw_size <= 0:
            errors.append(f"{label}: summary sizes_bytes.output_binary must be a positive integer, got {raw_size!r}")
        else:
            output_size = raw_size

    return output_sha, output_size, zig_version, llvm_version, errors


def _resolve_split_opt_summary_path(
    manifests_dir: pathlib.Path,
    target: str,
) -> tuple[pathlib.Path | None, list[str]]:
    candidates = (
        manifests_dir / target / "summary.json",
        manifests_dir / f"{target}.summary.json",
        manifests_dir / f"fx-{target}.summary.json",
    )
    found = [path for path in candidates if _path_is_file(path)]
    if len(found) == 1:
        return found[0], []
    if len(found) > 1:
        names = ", ".join(str(path) for path in found)
        return None, [f"{target}: ambiguous split-opt summary files: {names}"]
    return None, [f"{target}: missing split-opt summary at {candidates[0]}"]


def _verify_signed_macos_split_opt(
    *,
    data: bytes,
    target: str,
    label: str,
    reported_sha: str | None,
    reported_size: int | None,
    actual_sha: str,
    actual_size: int,
    proofs_dir: pathlib.Path | None,
    actual_archive_sha: str | None,
) -> list[str]:
    errors = check_macos_developer_id_signature(data, target, label)
    if reported_sha is not None and actual_sha == reported_sha:
        errors.append(
            f"{target}: fx SHA-256 equals pre-sign split-opt candidate {reported_sha}; binary was not signed"
        )
    if reported_size is not None:
        min_signed = reported_size - MACOS_SIGN_MAX_SHRINK_BYTES
        max_signed = reported_size + MACOS_SIGN_MAX_GROWTH_BYTES
        if not (min_signed <= actual_size <= max_signed):
            errors.append(
                f"{target}: signed fx size {actual_size} B is outside expected signing range "
                f"[{min_signed}, {max_signed}] for pre-sign split-opt candidate {reported_size} B"
            )
    if proofs_dir is not None:
        errors.extend(
            _verify_macos_signing_proof(
                proof_path=proofs_dir / TARGET_TO_PROOF[target],
                target=target,
                expected_pre_sign_sha=reported_sha,
                expected_pre_sign_size=reported_size,
                actual_fx_sha=actual_sha,
                actual_fx_size=actual_size,
                actual_archive_sha=actual_archive_sha,
            )
        )
    return errors


def check_split_opt_candidate(
    summary_path: pathlib.Path,
    binary_path: pathlib.Path,
    target: str,
    commit_sha: str,
    version: str,
    *,
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
    expected_sha256: str | None = None,
    check_markers: bool = True,
) -> dict[str, object]:
    """Verify one split-opt candidate binary against its enriched summary.json."""
    errors: list[str] = []
    commit: str | None = None
    try:
        commit = require_commit_sha(commit_sha)
    except ReleaseGuardError as error:
        errors.append(str(error))

    semver: str | None = None
    try:
        semver = normalize_version(version)
    except ReleaseGuardError as error:
        errors.append(str(error))

    exp_sha: str | None = None
    if expected_sha256 is not None:
        try:
            exp_sha = require_sha256(expected_sha256, "expected SHA-256")
        except ReleaseGuardError as error:
            errors.append(str(error))

    valid_target = target in SPLIT_OPT_TARGETS
    if not valid_target:
        errors.append(f"unsupported split-opt target {target!r}")

    reported_sha: str | None = None
    reported_size: int | None = None
    zig_version: str | None = None
    llvm_version: str | None = None
    try:
        summary = _load_json(summary_path, f"{target} split-opt summary")
    except ReleaseGuardError as error:
        errors.append(str(error))
    else:
        reported_sha, reported_size, zig_version, llvm_version, summary_errors = _verify_split_opt_summary(
            summary,
            target=target,
            commit_sha=commit,
            version=semver,
            label=target,
        )
        errors.extend(summary_errors)

    actual_sha: str | None = None
    actual_size: int | None = None
    if not _path_is_file(binary_path):
        if _path_present(binary_path):
            errors.append(f"{target}: binary is not a regular file: {binary_path}")
        else:
            errors.append(f"{target}: binary does not exist: {binary_path}")
    else:
        try:
            data = binary_path.read_bytes()
        except OSError as error:
            errors.append(f"{target}: could not read binary {binary_path}: {error}")
        else:
            actual_size = len(data)
            if actual_size == 0:
                errors.append(f"{target}: binary is empty: {binary_path}")
            else:
                actual_sha = _sha256_bytes(data)
                if reported_sha is not None and actual_sha != reported_sha:
                    errors.append(f"{target}: binary SHA-256 {actual_sha} != summary output_sha256 {reported_sha}")
                if exp_sha is not None and actual_sha != exp_sha:
                    errors.append(f"{target}: binary SHA-256 {actual_sha} != expected {exp_sha}")
                if reported_size is not None and actual_size != reported_size:
                    errors.append(
                        f"{target}: binary size {actual_size} B != summary sizes_bytes.output_binary {reported_size} B"
                    )
                if valid_target:
                    errors.extend(check_binary_format(data, target, target, check_markers=check_markers))

    max_binary_bytes: int | None = None
    if check_baseline and valid_target:
        max_binary_bytes, baseline_errors = _load_split_opt_baseline_limit(baseline_path, target)
        errors.extend(baseline_errors)
        if max_binary_bytes is not None and actual_size is not None and actual_size > max_binary_bytes:
            over = actual_size - max_binary_bytes
            errors.append(
                f"{target}: binary size {actual_size} B exceeds split-opt baseline "
                f"max_binary_bytes {max_binary_bytes} B (+{over} B)"
            )

    if errors:
        raise ReleaseGuardError("; ".join(errors))

    result: dict[str, object] = {
        "status": "passed",
        "mode": "split-opt",
        "target": target,
        "commit_sha": commit,
        "version": semver,
        "size_bytes": actual_size,
        "sha256": actual_sha,
        "zig_version": zig_version,
        "llvm_version": llvm_version,
    }
    if check_baseline and max_binary_bytes is not None and actual_size is not None:
        result["max_binary_bytes"] = max_binary_bytes
        result["headroom_bytes"] = max_binary_bytes - actual_size
    return result


def check_split_opt_release(
    artifacts_dir: pathlib.Path,
    commit_sha: str,
    version: str,
    *,
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
    unsigned_macos: bool = False,
    proofs_dir: pathlib.Path | None = None,
    ceilings_path: pathlib.Path | None = DEFAULT_BINARY_CEILINGS,
    check_markers: bool = True,
) -> dict[str, object]:
    """Verify raw split-opt release artifacts across all four release targets."""
    commit = require_commit_sha(commit_sha)
    semver = normalize_version(version)
    if not _path_is_dir(artifacts_dir):
        raise ReleaseGuardError(f"artifacts directory does not exist: {artifacts_dir}")

    errors: list[str] = []
    targets_summary: dict[str, dict[str, object]] = {}

    for target in SPLIT_OPT_TARGETS:
        target_dir = artifacts_dir / target
        binary_path = target_dir / "fx"
        summary_path = target_dir / "summary.json"
        sha_path = target_dir / "fx.sha256"

        sidecar_sha: str | None = None
        if _path_is_file(binary_path):
            sidecar_sha, sha_errors = _verify_sha256_file(
                binary_path, sha_path, kind="binary", label=f"{target}/fx"
            )
            errors.extend(sha_errors)
        elif not _path_is_file(sha_path):
            errors.append(f"{target}/fx: missing checksum file {sha_path.name}")

        if target != "aarch64-macos" or unsigned_macos:
            try:
                cand_result = check_split_opt_candidate(
                    summary_path=summary_path,
                    binary_path=binary_path,
                    target=target,
                    commit_sha=commit,
                    version=semver,
                    baseline_path=baseline_path,
                    check_baseline=check_baseline,
                    expected_sha256=sidecar_sha,
                    check_markers=check_markers,
                )
            except ReleaseGuardError as error:
                errors.append(str(error))
            else:
                targets_summary[target] = cand_result
            continue

        # Signed aarch64-macos verification.
        reported_sha: str | None = None
        reported_size: int | None = None
        zig_version: str | None = None
        llvm_version: str | None = None
        target_errors: list[str] = []
        try:
            summary = _load_json(summary_path, f"{target} split-opt summary")
        except ReleaseGuardError as error:
            target_errors.append(str(error))
        else:
            reported_sha, reported_size, zig_version, llvm_version, summary_errors = _verify_split_opt_summary(
                summary,
                target=target,
                commit_sha=commit,
                version=semver,
                label=target,
            )
            target_errors.extend(summary_errors)

        actual_sha: str | None = None
        actual_size: int | None = None
        if not _path_is_file(binary_path):
            if _path_present(binary_path):
                target_errors.append(f"{target}: binary is not a regular file: {binary_path}")
            else:
                target_errors.append(f"{target}: binary does not exist: {binary_path}")
        else:
            try:
                data = binary_path.read_bytes()
            except OSError as error:
                target_errors.append(f"{target}: could not read binary {binary_path}: {error}")
            else:
                actual_size = len(data)
                if actual_size == 0:
                    target_errors.append(f"{target}: binary is empty: {binary_path}")
                else:
                    actual_sha = _sha256_bytes(data)
                    if sidecar_sha is not None and actual_sha != sidecar_sha:
                        target_errors.append(f"{target}: binary SHA-256 {actual_sha} != sidecar {sidecar_sha}")
                    target_errors.extend(check_binary_format(data, target, target, check_markers=check_markers))
                    target_errors.extend(
                        _verify_signed_macos_split_opt(
                            data=data,
                            target=target,
                            label=target,
                            reported_sha=reported_sha,
                            reported_size=reported_size,
                            actual_sha=actual_sha,
                            actual_size=actual_size,
                            proofs_dir=proofs_dir,
                            actual_archive_sha=None,
                        )
                    )

        max_binary_bytes: int | None = None
        if check_baseline:
            max_binary_bytes, baseline_errors = _load_split_opt_baseline_limit(baseline_path, target)
            target_errors.extend(baseline_errors)
            if max_binary_bytes is not None and reported_size is not None and reported_size > max_binary_bytes:
                over = reported_size - max_binary_bytes
                target_errors.append(
                    f"{target}: pre-sign binary size {reported_size} B exceeds split-opt baseline "
                    f"max_binary_bytes {max_binary_bytes} B (+{over} B)"
                )

        if target_errors:
            errors.extend(target_errors)
        else:
            mac_entry: dict[str, object] = {
                "status": "passed",
                "mode": "split-opt",
                "target": target,
                "commit_sha": commit,
                "version": semver,
                "size_bytes": actual_size,
                "sha256": actual_sha,
                "pre_sign_size_bytes": reported_size,
                "pre_sign_sha256": reported_sha,
                "zig_version": zig_version,
                "llvm_version": llvm_version,
            }
            if check_baseline and max_binary_bytes is not None and reported_size is not None:
                mac_entry["max_binary_bytes"] = max_binary_bytes
                mac_entry["headroom_bytes"] = max_binary_bytes - reported_size
            targets_summary[target] = mac_entry

    # Plain x86_64-macos artifact verification.
    intel_target = "x86_64-macos"
    intel_dir = artifacts_dir / intel_target
    intel_bin = intel_dir / "fx"
    intel_sha_path = intel_dir / "fx.sha256"
    intel_errors: list[str] = []
    intel_sidecar_sha: str | None = None
    if not _path_is_file(intel_bin):
        if _path_present(intel_bin):
            intel_errors.append(f"{intel_target}: binary is not a regular file: {intel_bin}")
        else:
            intel_errors.append(f"{intel_target}: binary does not exist: {intel_bin}")
        if not _path_is_file(intel_sha_path):
            intel_errors.append(f"{intel_target}/fx: missing checksum file {intel_sha_path.name}")
    else:
        intel_sidecar_sha, sha_errors = _verify_sha256_file(
            intel_bin, intel_sha_path, kind="binary", label=f"{intel_target}/fx"
        )
        intel_errors.extend(sha_errors)
        try:
            intel_data = intel_bin.read_bytes()
        except OSError as error:
            intel_errors.append(f"{intel_target}: could not read binary {intel_bin}: {error}")
        else:
            intel_size = len(intel_data)
            if intel_size == 0:
                intel_errors.append(f"{intel_target}: binary is empty: {intel_bin}")
            else:
                intel_sha = _sha256_bytes(intel_data)
                if intel_sidecar_sha is not None and intel_sha != intel_sidecar_sha:
                    intel_errors.append(f"{intel_target}: binary SHA-256 {intel_sha} != sidecar {intel_sidecar_sha}")
                intel_errors.extend(
                    check_binary_format(intel_data, intel_target, intel_target, check_markers=check_markers)
                )
                if not unsigned_macos:
                    intel_errors.extend(check_macos_developer_id_signature(intel_data, intel_target, intel_target))
                    if proofs_dir is not None:
                        intel_errors.extend(
                            _verify_macos_signing_proof(
                                proof_path=proofs_dir / TARGET_TO_PROOF[intel_target],
                                target=intel_target,
                                expected_pre_sign_sha=None,
                                expected_pre_sign_size=None,
                                actual_fx_sha=intel_sha,
                                actual_fx_size=intel_size,
                                actual_archive_sha=None,
                            )
                        )
                ceiling_bytes: int | None = None
                if ceilings_path is not None:
                    ceiling_bytes, ceil_errors = _load_binary_ceiling(ceilings_path, intel_target)
                    intel_errors.extend(ceil_errors)
                    if ceiling_bytes is not None and intel_size > ceiling_bytes:
                        over = intel_size - ceiling_bytes
                        intel_errors.append(
                            f"{intel_target}: binary size {intel_size} B exceeds ceiling {ceiling_bytes} B (+{over} B)"
                        )
                if not intel_errors:
                    intel_entry: dict[str, object] = {
                        "status": "passed",
                        "target": intel_target,
                        "size_bytes": intel_size,
                        "sha256": intel_sha,
                    }
                    if ceiling_bytes is not None:
                        intel_entry["ceiling_bytes"] = ceiling_bytes
                        intel_entry["headroom_bytes"] = ceiling_bytes - intel_size
                    targets_summary[intel_target] = intel_entry

    errors.extend(intel_errors)

    if errors:
        raise ReleaseGuardError("\n".join(f"- {err}" for err in errors))

    return {
        "status": "passed",
        "mode": "split-opt",
        "commit_sha": commit,
        "version": semver,
        "targets": targets_summary,
    }


def check_candidate(
    *,
    manifest_path: pathlib.Path,
    binary_path: pathlib.Path,
    target: str,
    commit_sha: str,
    version: str,
    mode: str = "split-opt",
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
) -> dict[str, object]:
    if mode != "split-opt":
        raise ReleaseGuardError(f"unsupported release mode {mode!r}")
    return check_split_opt_candidate(
        summary_path=manifest_path,
        binary_path=binary_path,
        target=target,
        commit_sha=commit_sha,
        version=version,
        baseline_path=baseline_path,
        check_baseline=check_baseline,
    )


def check_binary_only(
    *,
    binary_path: pathlib.Path,
    target: str,
    expected_sha256: str | None = None,
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    ceilings_path: pathlib.Path | None = DEFAULT_BINARY_CEILINGS,
    check_baseline: bool = True,
) -> dict[str, object]:
    if target not in ALL_RELEASE_TARGETS:
        raise ReleaseGuardError(f"unsupported target {target!r}")
    if not _path_is_file(binary_path):
        raise ReleaseGuardError(f"{target}: binary does not exist: {binary_path}")
    data = binary_path.read_bytes()
    actual_sha = _sha256_bytes(data)
    actual_size = len(data)
    errors: list[str] = []
    if expected_sha256 is not None:
        exp = require_sha256(expected_sha256, "expected SHA-256")
        if actual_sha != exp:
            errors.append(f"{target}: binary SHA-256 {actual_sha} != expected {exp}")
    if check_baseline:
        if target in SPLIT_OPT_TARGETS:
            max_binary_bytes, baseline_errors = _load_split_opt_baseline_limit(baseline_path, target)
            errors.extend(baseline_errors)
            if max_binary_bytes is not None and actual_size > max_binary_bytes:
                over = actual_size - max_binary_bytes
                errors.append(
                    f"{target}: binary size {actual_size} B exceeds split-opt baseline "
                    f"max_binary_bytes {max_binary_bytes} B (+{over} B)"
                )
        elif ceilings_path is not None:
            ceiling_bytes, ceil_errors = _load_binary_ceiling(ceilings_path, target)
            errors.extend(ceil_errors)
            if ceiling_bytes is not None and actual_size > ceiling_bytes:
                over = actual_size - ceiling_bytes
                errors.append(
                    f"{target}: binary size {actual_size} B exceeds ceiling {ceiling_bytes} B (+{over} B)"
                )
    errors.extend(check_binary_format(data, target, target))
    if errors:
        raise ReleaseGuardError("; ".join(errors))
    return {
        "status": "passed",
        "target": target,
        "sha256": actual_sha,
        "size_bytes": actual_size,
    }


def write_signing_proof(
    *,
    target: str,
    pre_sign_sha256: str,
    pre_sign_size: int,
    binary_path: pathlib.Path,
    archive_path: pathlib.Path,
    output_path: pathlib.Path,
) -> dict[str, object]:
    if target not in TARGET_TO_PROOF:
        raise ReleaseGuardError(f"signing proof is only for macOS targets, not {target!r}")
    pre_sha = require_sha256(pre_sign_sha256, "pre-sign SHA-256")
    if type(pre_sign_size) is not int or pre_sign_size <= 0:
        raise ReleaseGuardError(f"pre-sign size must be a positive integer, got {pre_sign_size!r}")
    if not _path_is_file(binary_path):
        raise ReleaseGuardError(f"signed binary does not exist: {binary_path}")
    if not _path_is_file(archive_path):
        raise ReleaseGuardError(f"archive does not exist: {archive_path}")

    binary_data = binary_path.read_bytes()
    archive_data = archive_path.read_bytes()
    post_sha = _sha256_bytes(binary_data)

    errors: list[str] = []
    errors.extend(check_binary_format(binary_data, target, f"{target} signed binary"))
    errors.extend(check_macos_developer_id_signature(binary_data, target, f"{target} signed binary"))
    if post_sha == pre_sha:
        errors.append(f"{target}: post_sign_sha256 equals pre_sign_sha256 ({post_sha}); binary was not signed")
    if errors:
        raise ReleaseGuardError("; ".join(errors))

    proof = {
        "schema_version": 1,
        "target": target,
        "archive": TARGET_TO_ARCHIVE[target],
        "pre_sign_sha256": pre_sha,
        "pre_sign_size_bytes": pre_sign_size,
        "post_sign_sha256": post_sha,
        "post_sign_size_bytes": len(binary_data),
        "archive_sha256": _sha256_bytes(archive_data),
    }
    _write_text_replacing(output_path, json.dumps(proof, indent=2, sort_keys=True) + "\n", "release signing proof")
    return proof


def _verify_sha256_file(
    archive_path: pathlib.Path,
    sha_path: pathlib.Path,
    *,
    kind: str = "archive",
    label: str | None = None,
) -> tuple[str | None, list[str]]:
    display_name = archive_path.name if label is None else label
    if not _path_is_file(sha_path):
        return None, [f"{display_name}: missing checksum file {sha_path.name}"]
    try:
        lines = [line for line in sha_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    except (OSError, UnicodeDecodeError) as error:
        return None, [f"{display_name}: could not read {sha_path.name}: {error}"]
    if len(lines) != 1:
        return None, [f"{display_name}: {sha_path.name} must contain exactly one checksum line"]
    match = _SHA256_LINE.fullmatch(lines[0])
    if match is None:
        return None, [f"{display_name}: invalid checksum line in {sha_path.name}: {lines[0]!r}"]
    recorded_hash = match.group(1).lower()
    recorded_name = match.group(2).strip()
    if recorded_name != archive_path.name:
        return None, [f"{display_name}: {sha_path.name} names {recorded_name!r}, expected {archive_path.name!r}"]
    try:
        actual_hash = _sha256_file(archive_path)
    except OSError as error:
        return None, [f"{display_name}: could not read {kind}: {error}"]
    if actual_hash != recorded_hash:
        return None, [f"{display_name}: {kind} SHA-256 {actual_hash} != {sha_path.name} {recorded_hash}"]
    return actual_hash, []


def _extract_archive_fx(archive_path: pathlib.Path) -> tuple[bytes | None, list[str]]:
    errors: list[str] = []
    fx_bytes: bytes | None = None
    seen: list[str] = []
    try:
        with tarfile.open(archive_path, "r:gz") as tf:
            for member in tf.getmembers():
                raw_name = member.name
                if raw_name.startswith("/") or ".." in pathlib.PurePosixPath(raw_name).parts:
                    errors.append(f"{archive_path.name}: unsafe tar member path {raw_name!r}")
                    continue
                normalized = raw_name[2:] if raw_name.startswith("./") else raw_name
                if not member.isfile():
                    errors.append(f"{archive_path.name}: tar member {normalized!r} is not a regular file")
                    continue
                seen.append(normalized)
                if normalized == "fx":
                    if (member.mode & 0o111) == 0:
                        errors.append(f"{archive_path.name}: fx binary is not executable (mode {oct(member.mode)})")
                    stream = tf.extractfile(member)
                    if stream is None:
                        errors.append(f"{archive_path.name}: could not extract fx binary")
                    else:
                        fx_bytes = stream.read()
    except (EOFError, OSError, tarfile.TarError, zlib.error) as error:
        return None, [f"{archive_path.name}: could not read archive: {error}"]

    if set(seen) != EXPECTED_ARCHIVE_MEMBERS or len(seen) != len(EXPECTED_ARCHIVE_MEMBERS):
        errors.append(
            f"{archive_path.name}: tar members {sorted(seen)} != expected {sorted(EXPECTED_ARCHIVE_MEMBERS)}"
        )
    return fx_bytes, errors


def _verify_macos_signing_proof(
    *,
    proof_path: pathlib.Path,
    target: str,
    expected_pre_sign_sha: str | None,
    expected_pre_sign_size: int | None,
    actual_fx_sha: str,
    actual_fx_size: int,
    actual_archive_sha: str | None,
) -> list[str]:
    if not _path_is_file(proof_path):
        return [f"{target}: missing signing proof {proof_path.name}"]
    try:
        proof = _load_json(proof_path, f"{target} signing proof")
    except ReleaseGuardError as error:
        return [str(error)]
    errors: list[str] = []
    if not _is_exact_int(proof.get("schema_version"), 1):
        errors.append(f"{target}: unsupported signing proof schema_version {proof.get('schema_version')!r}")
    if proof.get("target") != target:
        errors.append(f"{target}: signing proof target {proof.get('target')!r} != {target!r}")
    if proof.get("archive") != TARGET_TO_ARCHIVE[target]:
        errors.append(f"{target}: signing proof archive {proof.get('archive')!r} != {TARGET_TO_ARCHIVE[target]!r}")
    raw_pre_sha = proof.get("pre_sign_sha256")
    if not isinstance(raw_pre_sha, str) or _HEX64.fullmatch(raw_pre_sha) is None:
        errors.append(f"{target}: signing proof pre_sign_sha256 is invalid: {raw_pre_sha!r}")
    else:
        if expected_pre_sign_sha is not None and raw_pre_sha != expected_pre_sign_sha:
            errors.append(
                f"{target}: signing proof pre_sign_sha256 {raw_pre_sha!r} != expected {expected_pre_sign_sha!r}"
            )
        if raw_pre_sha == actual_fx_sha:
            errors.append(
                f"{target}: signing proof post_sign_sha256 equals pre_sign_sha256 ({raw_pre_sha}); binary was not signed"
            )
    raw_pre_size = proof.get("pre_sign_size_bytes")
    if type(raw_pre_size) is not int or raw_pre_size <= 0:
        errors.append(f"{target}: signing proof pre_sign_size_bytes must be a positive integer, got {raw_pre_size!r}")
    elif expected_pre_sign_size is not None and raw_pre_size != expected_pre_sign_size:
        errors.append(
            f"{target}: signing proof pre_sign_size_bytes {raw_pre_size!r} != expected {expected_pre_sign_size!r}"
        )
    if proof.get("post_sign_sha256") != actual_fx_sha:
        errors.append(
            f"{target}: unpacked fx SHA-256 {actual_fx_sha} != signing proof post_sign_sha256 {proof.get('post_sign_sha256')!r}"
        )
    if not _is_exact_int(proof.get("post_sign_size_bytes"), actual_fx_size):
        errors.append(
            f"{target}: unpacked fx size {actual_fx_size} B != signing proof post_sign_size_bytes {proof.get('post_sign_size_bytes')!r}"
        )
    if actual_archive_sha is not None and proof.get("archive_sha256") != actual_archive_sha:
        errors.append(
            f"{target}: archive SHA-256 {actual_archive_sha} != signing proof archive_sha256 {proof.get('archive_sha256')!r}"
        )
    return errors


def _check_split_opt_release_archives(
    *,
    archives_dir: pathlib.Path,
    manifests_dir: pathlib.Path,
    commit_sha: str,
    version: str,
    proofs_dir: pathlib.Path | None = None,
    intel_sha256: str | None = None,
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
) -> dict[str, object]:
    commit = require_commit_sha(commit_sha)
    semver = normalize_version(version)
    expected_intel_sha = require_sha256(intel_sha256, "Intel SHA-256") if intel_sha256 is not None else None
    if expected_intel_sha is not None and proofs_dir is None:
        raise ReleaseGuardError("intel_sha256 requires proofs_dir")

    if not _path_is_dir(archives_dir):
        raise ReleaseGuardError(f"archives directory does not exist: {archives_dir}")
    if not _path_is_dir(manifests_dir):
        raise ReleaseGuardError(f"manifests directory does not exist: {manifests_dir}")

    errors: list[str] = []
    present_archives = sorted(p.name for p in archives_dir.glob("fx-*.tar.gz"))
    expected_archives = sorted(ARCHIVE_TO_TARGET)
    missing_archives = sorted(set(expected_archives) - set(present_archives))
    extra_archives = sorted(set(present_archives) - set(expected_archives))
    if missing_archives:
        errors.append(f"missing release archives: {', '.join(missing_archives)}")
    if extra_archives:
        errors.append(f"unexpected release archives: {', '.join(extra_archives)}")

    present_sha256s = sorted(p.name for p in archives_dir.glob("fx-*.tar.gz.sha256"))
    expected_sha256s = [f"{name}.sha256" for name in expected_archives]
    extra_sha256s = sorted(set(present_sha256s) - set(expected_sha256s))
    if extra_sha256s:
        errors.append(f"unexpected release checksum files: {', '.join(extra_sha256s)}")

    summary: dict[str, dict[str, object]] = {}

    for archive_name in expected_archives:
        target = ARCHIVE_TO_TARGET[archive_name]
        archive_path = archives_dir / archive_name
        if not _path_is_file(archive_path):
            continue
        archive_sha, sha_errors = _verify_sha256_file(archive_path, archives_dir / f"{archive_name}.sha256")
        errors.extend(sha_errors)

        fx_bytes, tar_errors = _extract_archive_fx(archive_path)
        errors.extend(tar_errors)
        if fx_bytes is None:
            continue

        actual_fx_sha = _sha256_bytes(fx_bytes)
        actual_fx_size = len(fx_bytes)
        errors.extend(check_binary_format(fx_bytes, target, f"{archive_name} ({target})"))

        if target in SPLIT_OPT_TARGETS:
            max_binary_bytes: int | None = None
            if check_baseline:
                max_binary_bytes, baseline_errors = _load_split_opt_baseline_limit(baseline_path, target)
                errors.extend(baseline_errors)
            if target in ("aarch64-linux", "x86_64-linux") and max_binary_bytes is not None and actual_fx_size > max_binary_bytes:
                over = actual_fx_size - max_binary_bytes
                errors.append(
                    f"{target}: packaged fx size {actual_fx_size} B exceeds split-opt baseline "
                    f"max_binary_bytes {max_binary_bytes} B (+{over} B)"
                )
            summary_path, path_errors = _resolve_split_opt_summary_path(manifests_dir, target)
            errors.extend(path_errors)
            if summary_path is not None:
                try:
                    summary_doc = _load_json(summary_path, f"{target} split-opt summary")
                except ReleaseGuardError as error:
                    errors.append(str(error))
                else:
                    cand_sha, cand_size, _zig_ver, _llvm_ver, s_errors = _verify_split_opt_summary(
                        summary_doc,
                        target=target,
                        commit_sha=commit,
                        version=semver,
                        label=target,
                    )
                    errors.extend(s_errors)
                    if target in ("aarch64-linux", "x86_64-linux"):
                        if cand_sha is not None and actual_fx_sha != cand_sha:
                            errors.append(
                                f"{target}: packaged fx SHA-256 {actual_fx_sha} != split-opt summary {cand_sha}"
                            )
                        if cand_size is not None and actual_fx_size != cand_size:
                            errors.append(
                                f"{target}: packaged fx size {actual_fx_size} B != split-opt summary {cand_size} B"
                            )
                    elif target == "aarch64-macos":
                        errors.extend(
                            _verify_signed_macos_split_opt(
                                data=fx_bytes,
                                target=target,
                                label=f"{archive_name} ({target})",
                                reported_sha=cand_sha,
                                reported_size=cand_size,
                                actual_sha=actual_fx_sha,
                                actual_size=actual_fx_size,
                                proofs_dir=proofs_dir,
                                actual_archive_sha=archive_sha,
                            )
                        )
                        if max_binary_bytes is not None and cand_size is not None and cand_size > max_binary_bytes:
                            over = cand_size - max_binary_bytes
                            errors.append(
                                f"{target}: pre-sign binary size {cand_size} B exceeds split-opt baseline "
                                f"max_binary_bytes {max_binary_bytes} B (+{over} B)"
                            )
            elif target == "aarch64-macos":
                errors.extend(check_macos_developer_id_signature(fx_bytes, target, f"{archive_name} ({target})"))
        else:
            errors.extend(check_macos_developer_id_signature(fx_bytes, target, f"{archive_name} ({target})"))
            if expected_intel_sha is not None and actual_fx_sha == expected_intel_sha:
                errors.append(
                    f"{target}: packaged fx SHA-256 equals pre-sign Intel binary {expected_intel_sha}; binary was not signed"
                )
            if proofs_dir is not None:
                errors.extend(
                    _verify_macos_signing_proof(
                        proof_path=proofs_dir / TARGET_TO_PROOF[target],
                        target=target,
                        expected_pre_sign_sha=expected_intel_sha,
                        expected_pre_sign_size=None,
                        actual_fx_sha=actual_fx_sha,
                        actual_fx_size=actual_fx_size,
                        actual_archive_sha=archive_sha,
                    )
                )

        summary[target] = {
            "archive": archive_name,
            "archive_sha256": archive_sha,
            "fx_sha256": actual_fx_sha,
            "fx_size_bytes": actual_fx_size,
        }

    if errors:
        raise ReleaseGuardError("\n".join(f"- {err}" for err in errors))

    return {
        "status": "passed",
        "mode": "split-opt",
        "commit_sha": commit,
        "version": semver,
        "targets": summary,
    }


def check_release(
    *,
    archives_dir: pathlib.Path,
    manifests_dir: pathlib.Path,
    commit_sha: str,
    version: str,
    proofs_dir: pathlib.Path | None = None,
    intel_sha256: str | None = None,
    mode: str = "split-opt",
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
) -> dict[str, object]:
    if mode != "split-opt":
        raise ReleaseGuardError(f"unsupported release mode {mode!r}")
    return _check_split_opt_release_archives(
        archives_dir=archives_dir,
        manifests_dir=manifests_dir,
        commit_sha=commit_sha,
        version=version,
        proofs_dir=proofs_dir,
        intel_sha256=intel_sha256,
        baseline_path=baseline_path,
        check_baseline=check_baseline,
    )


def _resolve_version(arguments: argparse.Namespace) -> str:
    if arguments.version is not None:
        return normalize_version(arguments.version)
    return read_version_file(arguments.version_file)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.release_guard", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    cand = sub.add_parser("check-candidate", help="verify one split-opt candidate artifact before packaging or signing")
    cand.add_argument("--manifest", required=True, type=pathlib.Path)
    cand.add_argument("--binary", required=True, type=pathlib.Path)
    cand.add_argument("--target", required=True, choices=SPLIT_OPT_TARGETS)
    cand.add_argument("--commit", required=True)
    cand.add_argument("--version", default=None)
    cand.add_argument("--version-file", type=pathlib.Path, default=DEFAULT_VERSION_FILE)
    cand.add_argument("--mode", choices=RELEASE_MODES, default="split-opt")
    cand.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_SPLIT_OPT_BASELINE)
    cand.add_argument("--no-check-baseline", action="store_true")
    cand.add_argument("--json", action="store_true")

    binary = sub.add_parser("check-binary", help="verify binary format, markers, and size limit without executing it")
    binary.add_argument("--binary", required=True, type=pathlib.Path)
    binary.add_argument("--target", required=True, choices=ALL_RELEASE_TARGETS)
    binary.add_argument("--expected-sha256", default=None)
    binary.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_SPLIT_OPT_BASELINE)
    binary.add_argument("--ceilings", type=pathlib.Path, default=DEFAULT_BINARY_CEILINGS)
    binary.add_argument("--no-check-baseline", action="store_true")
    binary.add_argument("--json", action="store_true")

    proof = sub.add_parser("write-proof", help="record pre-sign and post-sign hashes for a signed macOS release archive")
    proof.add_argument("--target", required=True, choices=tuple(TARGET_TO_PROOF))
    proof.add_argument("--pre-sign-sha256", required=True)
    proof.add_argument("--pre-sign-size", required=True, type=int)
    proof.add_argument("--binary", required=True, type=pathlib.Path)
    proof.add_argument("--archive", required=True, type=pathlib.Path)
    proof.add_argument("--output", required=True, type=pathlib.Path)

    split_rel = sub.add_parser(
        "check-split-opt-release",
        help="verify raw split-opt release artifacts across all four release targets",
    )
    split_rel.add_argument("--artifacts-dir", required=True, type=pathlib.Path)
    split_rel.add_argument("--commit", required=True)
    split_rel.add_argument("--version", default=None)
    split_rel.add_argument("--version-file", type=pathlib.Path, default=DEFAULT_VERSION_FILE)
    split_rel.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_SPLIT_OPT_BASELINE)
    split_rel.add_argument("--no-check-baseline", action="store_true")
    split_rel.add_argument("--unsigned-macos", action="store_true")
    split_rel.add_argument("--proofs-dir", type=pathlib.Path, default=None)
    split_rel.add_argument("--ceilings", type=pathlib.Path, default=DEFAULT_BINARY_CEILINGS)
    split_rel.add_argument("--json", action="store_true")

    rel = sub.add_parser("check-release", help="verify all four release archives against split-opt summaries")
    rel.add_argument("--archives-dir", required=True, type=pathlib.Path)
    rel.add_argument("--manifests-dir", required=True, type=pathlib.Path)
    rel.add_argument("--proofs-dir", type=pathlib.Path, default=None)
    rel.add_argument("--intel-sha256", default=None)
    rel.add_argument("--commit", required=True)
    rel.add_argument("--version", default=None)
    rel.add_argument("--version-file", type=pathlib.Path, default=DEFAULT_VERSION_FILE)
    rel.add_argument("--mode", choices=RELEASE_MODES, default="split-opt")
    rel.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_SPLIT_OPT_BASELINE)
    rel.add_argument("--no-check-baseline", action="store_true")
    rel.add_argument("--json", action="store_true")

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    try:
        if arguments.command == "check-candidate":
            result = check_candidate(
                manifest_path=arguments.manifest,
                binary_path=arguments.binary,
                target=arguments.target,
                commit_sha=arguments.commit,
                version=_resolve_version(arguments),
                mode=arguments.mode,
                baseline_path=arguments.baseline,
                check_baseline=not arguments.no_check_baseline,
            )
            if arguments.json:
                _show(sys.stdout, _json_result(result, indent=2, sort_keys=True))
            else:
                _show(
                    sys.stdout,
                    f"release_guard: {result['target']} candidate verified ({result['mode']}) "
                    f"({result['size_bytes']:,} B, sha256={str(result['sha256'])[:12]})\n",
                )
        elif arguments.command == "check-binary":
            result = check_binary_only(
                binary_path=arguments.binary,
                target=arguments.target,
                expected_sha256=arguments.expected_sha256,
                baseline_path=arguments.baseline,
                ceilings_path=arguments.ceilings,
                check_baseline=not arguments.no_check_baseline,
            )
            if arguments.json:
                _show(sys.stdout, _json_result(result, indent=2, sort_keys=True))
            else:
                _show(
                    sys.stdout,
                    f"release_guard: {result['target']} binary verified "
                    f"({result['size_bytes']:,} B, sha256={str(result['sha256'])[:12]})\n",
                )
        elif arguments.command == "write-proof":
            result = write_signing_proof(
                target=arguments.target,
                pre_sign_sha256=arguments.pre_sign_sha256,
                pre_sign_size=arguments.pre_sign_size,
                binary_path=arguments.binary,
                archive_path=arguments.archive,
                output_path=arguments.output,
            )
            _show(sys.stdout, f"release_guard: wrote signing proof for {result['target']}\n")
        elif arguments.command == "check-split-opt-release":
            result = check_split_opt_release(
                artifacts_dir=arguments.artifacts_dir,
                commit_sha=arguments.commit,
                version=_resolve_version(arguments),
                baseline_path=arguments.baseline,
                check_baseline=not arguments.no_check_baseline,
                unsigned_macos=arguments.unsigned_macos,
                proofs_dir=arguments.proofs_dir,
                ceilings_path=arguments.ceilings,
            )
            if arguments.json:
                _show(sys.stdout, _json_result(result, indent=2, sort_keys=True))
            else:
                _show(
                    sys.stdout,
                    f"release_guard: split-opt release v{result['version']} ({str(result['commit_sha'])[:12]}) "
                    f"verified across all 4 targets\n",
                )
        elif arguments.command == "check-release":
            result = check_release(
                archives_dir=arguments.archives_dir,
                manifests_dir=arguments.manifests_dir,
                proofs_dir=arguments.proofs_dir,
                intel_sha256=arguments.intel_sha256,
                commit_sha=arguments.commit,
                version=_resolve_version(arguments),
                mode=arguments.mode,
                baseline_path=arguments.baseline,
                check_baseline=not arguments.no_check_baseline,
            )
            if arguments.json:
                _show(sys.stdout, _json_result(result, indent=2, sort_keys=True))
            else:
                _show(
                    sys.stdout,
                    f"release_guard: release v{result['version']} ({str(result['commit_sha'])[:12]}) "
                    f"verified across all 4 targets\n",
                )
    except (ReleaseGuardError, OSError) as error:
        _show(sys.stderr, f"release_guard failed:\n{entry_text(str(error))}\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
