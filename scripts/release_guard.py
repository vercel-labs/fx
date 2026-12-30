"""Fail-closed release guard for fx PGSO candidates and packaged release assets.

Enforces that release packaging, macOS signing, and release publishing accept
only qualified PGSO artifacts built for the exact commit, target, version, and
corpus, and rejects plain ReleaseSafe or tampered binaries before tagging or
CDN upload.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import math
import os
import pathlib
import re
import shlex
import struct
import sys
import tarfile
import tempfile
import time
import zlib
from collections.abc import Callable, Mapping, Sequence

from scripts import check_stable, child_process, zig_text
from scripts.pgso import corpus as pgso_corpus
from scripts.pgso import differential as pgso_differential
from scripts.pgso import distributed, model, platforms, qualify, toolchain
from scripts.pgso.runner import entry_text, json_result, show

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
DEFAULT_CORPUS = distributed.DEFAULT_CORPUS
DEFAULT_VERSION_FILE = REPO_ROOT / "src" / "version.zig"
DEFAULT_BINARY_RATCHET = REPO_ROOT / "scripts" / "release-binary-ratchet.json"
DEFAULT_SPLIT_OPT_BASELINE = REPO_ROOT / "scripts" / "split_opt_artifact_baseline.json"
DEFAULT_BINARY_CEILINGS = REPO_ROOT / "scripts" / "binary-size-ceilings.json"

PGSO_TARGETS = ("aarch64-linux", "x86_64-linux", "aarch64-macos")
SPLIT_OPT_TARGETS = ("aarch64-linux", "x86_64-linux", "aarch64-macos")
ALL_RELEASE_TARGETS = (*PGSO_TARGETS, "x86_64-macos")
PGSO_RELEASE_MODES = ("full", "fast")
RELEASE_MODES = ("full", "fast", "split-opt")
FAST_INTERACTIVE_WORKLOADS = qualify.INTERACTIVE_WORKLOADS
FAST_REQUIRED_EVIDENCE = (
    "identity",
    "runtime",
    "artifacts",
    "profile",
    "corpus",
    "differential",
    "startup",
    "heavy_workloads",
    "interactive_workloads",
    "aa_noise",
)
FAST_FIRST_FRAME_RUNS = qualify.INTERACTIVE_FIRST_FRAME_RUNS
FAST_FIRST_FRAME_WARMUP = qualify.INTERACTIVE_FIRST_FRAME_WARMUP
FAST_ASK_ROUNDS = qualify.INTERACTIVE_ASK_ROUNDS
FAST_ASK_WARMUP = qualify.INTERACTIVE_ASK_WARMUP
FAST_STARTUP_AA_SAMPLES = 50
FAST_HEAVY_AA_SAMPLES = 10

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
# to the ad-hoc signed PGSO candidate. Measured delta on v0.0.21 is +144 bytes;
# allow small shrink from page-size normalization and growth for certificate
# chains while remaining well below the ~6-7 MiB gap to plain ReleaseSafe.
MACOS_SIGN_MAX_SHRINK_BYTES = 64 * 1024
MACOS_SIGN_MAX_GROWTH_BYTES = 512 * 1024
# Developer ID signing adds +0 to +16 KiB (measured +144 B on v0.0.21, up to one
# 16 KiB Apple Silicon page); pre-sign ratchet checks reserve this margin so the
# signed binary still stays at or below the ratchet limit.
MACOS_PRE_SIGN_RATCHET_MARGIN_BYTES = 16 * 1024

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


def _is_hex64(value: object) -> bool:
    return isinstance(value, str) and _HEX64.fullmatch(value) is not None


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


def check_pgso_ceiling(size_bytes: int, target: str, label: str, *, require_headroom: bool) -> list[str]:
    ceiling_mib = platforms.for_target(target).SIZE_CEILING_MIB
    try:
        evidence = model.size_gate(size_bytes, ceiling_mib)
    except model.PgsoError as error:
        return [f"{label}: {error}"]
    if require_headroom and not evidence.preferred_headroom_met:
        return [
            f"{label}: size {evidence.size_mib:.6f} MiB leaves only {evidence.headroom_mib:.6f} MiB "
            f"under {ceiling_mib:.3f} MiB ceiling (requires {evidence.preferred_headroom_mib:.3f} MiB headroom)"
        ]
    return []


def _check_manifest_size(reported: object, actual_size: int, target: str, label: str) -> list[str]:
    if not isinstance(reported, dict):
        return [f"{label}: manifest candidate size is missing or invalid"]
    ceiling_mib = platforms.for_target(target).SIZE_CEILING_MIB
    errors = check_pgso_ceiling(actual_size, target, label, require_headroom=True)
    if errors:
        return errors
    expected = model.size_gate(actual_size, ceiling_mib)
    if type(reported.get("size_bytes")) is not int or reported.get("size_bytes") != expected.size_bytes:
        errors.append(
            f"{label}: manifest size_bytes {reported.get('size_bytes')!r} != expected {expected.size_bytes}"
        )
    if reported.get("preferred_headroom_met") is not True:
        errors.append(f"{label}: manifest preferred_headroom_met is not true")
    for field in ("size_mib", "ceiling_mib", "headroom_mib", "preferred_headroom_mib"):
        val = reported.get(field)
        exp = getattr(expected, field)
        if not isinstance(val, (int, float)) or isinstance(val, bool) or not math.isclose(float(val), exp, rel_tol=1e-9, abs_tol=1e-9):
            errors.append(f"{label}: manifest size.{field} {val!r} != expected {exp!r}")
    return errors


def _expected_corpus_scenario_names(
    corpus_path: pathlib.Path | None,
) -> tuple[tuple[str, ...], tuple[str, ...]] | None:
    path = corpus_path if corpus_path is not None else DEFAULT_CORPUS
    if not path.is_file():
        return None
    try:
        loaded = pgso_corpus.load_corpus(path, repo_root=REPO_ROOT)
    except (OSError, ValueError, model.PgsoError):
        return None
    training = tuple(scenario.name for scenario in loaded.scenarios)
    candidate = tuple(scenario.name for scenario in loaded.candidate_scenarios)
    if not training or not candidate:
        return None
    return training, candidate


def _check_scenario_names(
    actual_names: Sequence[str],
    results_len: int,
    expected_names: Sequence[str],
    section_label: str,
    label: str,
) -> list[str]:
    expected_set = set(expected_names)
    seen: set[str] = set()
    duplicates: list[str] = []
    for name in actual_names:
        if name in seen and name not in duplicates:
            duplicates.append(name)
        seen.add(name)
    missing = sorted(expected_set - seen)
    extra = sorted(seen - expected_set)
    if len(actual_names) != results_len or len(actual_names) != len(expected_names) or duplicates or missing or extra:
        details: list[str] = []
        if missing:
            details.append(f"missing={missing[:5]}")
        if extra:
            details.append(f"extra={extra[:5]}")
        if duplicates:
            details.append(f"duplicates={duplicates[:5]}")
        suffix = f" ({'; '.join(details)})" if details else ""
        return [f"{label}: {section_label} scenarios ({len(actual_names)}) != expected {len(expected_names)}{suffix}"]
    return []


def _is_finite_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def _check_scenario_section(
    section: object,
    phase: str,
    label: str,
    *,
    expected_names: Sequence[str] | None = None,
) -> list[str]:
    if not isinstance(section, dict):
        return [f"{label}: corpus.{phase} is missing"]
    errors: list[str] = []
    passed = section.get("passed")
    failed = section.get("failed")
    skipped = section.get("skipped")
    results = section.get("results")
    if type(passed) is not int or passed <= 0:
        errors.append(f"{label}: corpus.{phase}.passed must be a positive integer, got {passed!r}")
    if not _is_exact_int(failed, 0):
        errors.append(f"{label}: corpus.{phase}.failed must be 0, got {failed!r}")
    if not _is_exact_int(skipped, 0):
        errors.append(f"{label}: corpus.{phase}.skipped must be 0, got {skipped!r}")
    if not isinstance(results, list) or type(passed) is not int or len(results) != passed:
        errors.append(f"{label}: corpus.{phase}.results count does not match passed ({passed!r})")
    else:
        bad = [
            item.get("name") if isinstance(item, dict) else repr(item)
            for item in results
            if not isinstance(item, dict) or item.get("status") != "passed"
        ]
        if bad:
            errors.append(f"{label}: corpus.{phase} has non-passing scenarios: {', '.join(str(x) for x in bad[:5])}")
        if expected_names is not None:
            actual_names = [item.get("name") for item in results if isinstance(item, dict) and isinstance(item.get("name"), str)]
            errors.extend(_check_scenario_names(actual_names, len(results), expected_names, f"corpus.{phase}", label))
    return errors


def _workload_limits(phase: str, name: str) -> tuple[int, float]:
    if phase == "startup":
        return qualify.TAIL_SAMPLES, qualify.MAXIMUM_REGRESSION
    if phase == "heavy_workloads":
        for plan in qualify.BENCHMARK_PLANS:
            for workload in plan.workloads:
                if workload.name == name:
                    return qualify.heavy_workload_samples(name), plan.maximum_regression
        return qualify.MINIMUM_SAMPLES, qualify.MAXIMUM_REGRESSION
    if phase == "interactive_workloads":
        if name in ("ff-bare", "ff-pop"):
            return FAST_FIRST_FRAME_RUNS, qualify.MAXIMUM_REGRESSION
        return FAST_ASK_ROUNDS, qualify.MAXIMUM_REGRESSION
    return 1, qualify.MAXIMUM_REGRESSION


def _check_measurements_section(items: object, phase: str, expected_names: Sequence[str], label: str) -> list[str]:
    if not isinstance(items, list):
        return [f"{label}: {phase} measurements missing"]
    errors: list[str] = []
    seen: list[str] = []
    for item in items:
        if not isinstance(item, dict):
            errors.append(f"{label}: invalid {phase} measurement entry")
            continue
        name = item.get("name")
        if isinstance(name, str):
            seen.append(name)
        if item.get("passed") is not True:
            errors.append(f"{label}: {phase} measurement {name!r} did not pass")
            continue
        if not isinstance(name, str):
            errors.append(f"{label}: {phase} measurement missing name")
            continue
        min_samples, max_reg = _workload_limits(phase, name)
        req = item.get("requested_samples")
        if type(req) is not int or req < min_samples:
            errors.append(f"{label}: {phase}.{name}.requested_samples {req!r} < {min_samples}")
        required_samples = max(min_samples, req) if type(req) is int else min_samples
        if not _is_exact_int(item.get("control_failures"), 0):
            errors.append(f"{label}: {phase}.{name}.control_failures must be 0, got {item.get('control_failures')!r}")
        if not _is_exact_int(item.get("candidate_failures"), 0):
            errors.append(f"{label}: {phase}.{name}.candidate_failures must be 0, got {item.get('candidate_failures')!r}")
        item_errors = item.get("errors")
        if not isinstance(item_errors, list) or len(item_errors) != 0:
            errors.append(f"{label}: {phase}.{name}.errors must be empty list, got {item_errors!r}")
        ctrl_s = item.get("control_samples")
        cand_s = item.get("candidate_samples")
        if (
            not isinstance(ctrl_s, list)
            or not isinstance(cand_s, list)
            or len(ctrl_s) < required_samples
            or len(cand_s) < required_samples
            or not all(_is_finite_number(x) and float(x) > 0 for x in ctrl_s)
            or not all(_is_finite_number(x) and float(x) > 0 for x in cand_s)
        ):
            errors.append(
                f"{label}: {phase}.{name} samples missing or below required {required_samples} "
                f"(control={len(ctrl_s) if isinstance(ctrl_s, list) else type(ctrl_s).__name__}, "
                f"candidate={len(cand_s) if isinstance(cand_s, list) else type(cand_s).__name__})"
            )
            continue
        comp_raw = item.get("comparison")
        if not isinstance(comp_raw, dict) or comp_raw.get("passed") is not True:
            errors.append(f"{label}: {phase}.{name}.comparison missing or did not pass")
            continue
        p50_c = comp_raw.get("p50_change")
        p95_c = comp_raw.get("p95_change")
        if not _is_finite_number(p50_c) or not _is_finite_number(p95_c):
            errors.append(f"{label}: {phase}.{name}.comparison has non-finite change metrics")
            continue
        if float(p50_c) > max_reg or float(p95_c) > max_reg:
            errors.append(
                f"{label}: {phase}.{name}.comparison exceeds {max_reg:.0%} limit "
                f"(p50={float(p50_c):+.1%}, p95={float(p95_c):+.1%})"
            )
            continue
        recomputed = qualify.compare_samples(
            [float(x) for x in ctrl_s],
            [float(x) for x in cand_s],
            minimum_samples=min_samples,
            maximum_regression=max_reg,
        )
        if not recomputed.passed:
            errors.append(
                f"{label}: {phase}.{name} recorded samples fail {max_reg:.0%} speed gate "
                f"(p50={recomputed.p50_change:+.1%}, p95={recomputed.p95_change:+.1%})"
            )
    if set(seen) != set(expected_names) or len(seen) != len(expected_names):
        errors.append(
            f"{label}: {phase} measurements {sorted(seen)} != expected {sorted(expected_names)}"
        )
    return errors


def _aa_min_samples(group_key: str, workload_name: str) -> int:
    if group_key == "startup":
        return FAST_STARTUP_AA_SAMPLES
    if group_key == "heavy_workloads":
        return FAST_HEAVY_AA_SAMPLES
    if group_key == "interactive":
        return FAST_FIRST_FRAME_RUNS if workload_name in ("ff-bare", "ff-pop") else FAST_ASK_ROUNDS
    return 1


def _check_aa_noise_section(
    section: object,
    *,
    startup_names: Sequence[str],
    heavy_names: Sequence[str],
    interactive_names: Sequence[str],
    label: str,
) -> list[str]:
    if not isinstance(section, dict):
        return [f"{label}: evidence.aa_noise is missing"]
    errors: list[str] = []
    for group_key, expected in (
        ("startup", startup_names),
        ("heavy_workloads", heavy_names),
        ("interactive", interactive_names),
    ):
        group = section.get(group_key)
        if not isinstance(group, dict):
            errors.append(f"{label}: evidence.aa_noise.{group_key} is missing")
            continue
        if set(group.keys()) != set(expected):
            errors.append(
                f"{label}: evidence.aa_noise.{group_key} keys {sorted(group.keys())} != expected {sorted(expected)}"
            )
            continue
        for wname in expected:
            entry = group.get(wname)
            if not isinstance(entry, dict):
                errors.append(f"{label}: evidence.aa_noise.{group_key}.{wname} must be an object")
                continue
            min_samples = _aa_min_samples(group_key, wname)
            samples = entry.get("samples")
            if type(samples) is not int or samples < min_samples:
                errors.append(
                    f"{label}: evidence.aa_noise.{group_key}.{wname}.samples {samples!r} < minimum {min_samples}"
                )
            if not _is_finite_number(entry.get("p50_change")) or not _is_finite_number(entry.get("p95_change")):
                errors.append(f"{label}: evidence.aa_noise.{group_key}.{wname} missing finite p50_change/p95_change")
    return errors


def _is_passing_differential_item(item: object) -> bool:
    if not isinstance(item, dict) or item.get("status") != "passed":
        return False
    if "mismatches" not in item:
        return False
    mismatches = item["mismatches"]
    valid_mismatches = _is_exact_int(mismatches, 0) or (isinstance(mismatches, list) and len(mismatches) == 0)
    if not valid_mismatches:
        return False
    err = item.get("error")
    if err is not None and err != "":
        return False
    return True


def _check_differential_results(
    diff_sec: Mapping[str, object],
    *,
    expected_names: Sequence[str] | None,
    require_top_mismatches: bool,
    label: str,
) -> list[str]:
    errors: list[str] = []
    passed = diff_sec.get("passed")
    if type(passed) is not int or passed <= 0:
        errors.append(f"{label}: evidence.differential.passed must be a positive int, got {passed!r}")
    if require_top_mismatches and not _is_exact_int(diff_sec.get("mismatches"), 0):
        errors.append(
            f"{label}: evidence.differential.mismatches is {diff_sec.get('mismatches')!r}, expected 0"
        )
    diff_results = diff_sec.get("results")
    if not isinstance(diff_results, list) or type(passed) is not int or len(diff_results) != passed:
        errors.append(
            f"{label}: evidence.differential.results count does not match passed ({passed!r})"
        )
    else:
        bad_diff = [
            item.get("name") if isinstance(item, dict) else repr(item)
            for item in diff_results
            if not _is_passing_differential_item(item)
        ]
        if bad_diff:
            errors.append(
                f"{label}: evidence.differential has non-passing scenarios: {', '.join(str(x) for x in bad_diff[:5])}"
            )
        if expected_names is not None:
            diff_names = [
                item.get("name")
                for item in diff_results
                if isinstance(item, dict) and isinstance(item.get("name"), str)
            ]
            errors.extend(
                _check_scenario_names(
                    diff_names, len(diff_results), expected_names, "evidence.differential", label
                )
            )
    return errors


def _check_optional_guard_sections(evidence: Mapping[str, object], label: str) -> list[str]:
    errors: list[str] = []
    for key in ("differential", "unit_tests"):
        if key not in evidence:
            continue
        section = evidence[key]
        if not isinstance(section, dict):
            errors.append(f"{label}: evidence.{key} must be an object")
            continue
        if section.get("status") != "passed":
            errors.append(f"{label}: evidence.{key}.status is {section.get('status')!r}, expected 'passed'")
        failed = section.get("failed", 0)
        if not _is_exact_int(failed, 0):
            errors.append(f"{label}: evidence.{key}.failed is {failed!r}, expected 0")
        if "mismatches" in section and not _is_exact_int(section.get("mismatches"), 0):
            errors.append(
                f"{label}: evidence.{key}.mismatches is {section.get('mismatches')!r}, expected 0"
            )
    return errors


def load_binary_ratchet(ratchet_path: pathlib.Path = DEFAULT_BINARY_RATCHET) -> tuple[str, dict[str, int]]:
    doc = _load_json(ratchet_path, "release binary ratchet")
    baseline = doc.get("baseline_release")
    if not isinstance(baseline, str) or not baseline.strip():
        raise ReleaseGuardError(f"release binary ratchet missing baseline_release: {ratchet_path}")
    raw_binaries = doc.get("binaries")
    if not isinstance(raw_binaries, dict) or not raw_binaries:
        raise ReleaseGuardError(f"release binary ratchet missing binaries mapping: {ratchet_path}")
    binaries: dict[str, int] = {}
    for target, limit in raw_binaries.items():
        if target not in ALL_RELEASE_TARGETS or type(limit) is not int or limit <= 0:
            raise ReleaseGuardError(
                f"release binary ratchet has invalid entry {target!r}: {limit!r}"
            )
        binaries[target] = limit
    return baseline.strip(), binaries


def check_binary_ratchet_size(
    actual_bytes: int,
    target: str,
    *,
    ratchet_path: pathlib.Path = DEFAULT_BINARY_RATCHET,
    pre_sign: bool = False,
) -> dict[str, object]:
    if target not in ALL_RELEASE_TARGETS:
        raise ReleaseGuardError(f"unsupported release target {target!r}")
    if type(actual_bytes) is not int or actual_bytes < 0:
        raise ReleaseGuardError(f"{target}: invalid binary size {actual_bytes!r}")
    baseline, limits = load_binary_ratchet(ratchet_path)
    margin = MACOS_PRE_SIGN_RATCHET_MARGIN_BYTES if (pre_sign and target in _MACHO_CPUTYPES) else 0
    if target not in limits:
        return {
            "status": "unconstrained",
            "target": target,
            "baseline_release": baseline,
            "size_bytes": actual_bytes,
            "max_bytes": None,
            "max_allowed_bytes": None,
            "headroom_bytes": None,
            "pre_sign": pre_sign,
            "signing_margin_bytes": margin,
        }
    max_bytes = limits[target]
    max_allowed_bytes = max_bytes - margin
    if max_allowed_bytes < 0:
        raise ReleaseGuardError(
            f"{target}: binary ratchet limit {max_bytes:,} B is too small for signing margin {margin:,} B"
        )
    if actual_bytes > max_allowed_bytes:
        over = actual_bytes - max_allowed_bytes
        if margin:
            raise ReleaseGuardError(
                f"{target}: pre-sign binary size {actual_bytes:,} B + {margin:,} B signing margin "
                f"exceeds {baseline} ratchet {max_bytes:,} B "
                f"(max pre-sign {max_allowed_bytes:,} B, +{over:,} B)"
            )
        raise ReleaseGuardError(
            f"{target}: binary size {actual_bytes:,} B exceeds {baseline} "
            f"ratchet {max_bytes:,} B (+{over:,} B)"
        )
    return {
        "status": "passed",
        "target": target,
        "baseline_release": baseline,
        "size_bytes": actual_bytes,
        "max_bytes": max_bytes,
        "max_allowed_bytes": max_allowed_bytes,
        "headroom_bytes": max_allowed_bytes - actual_bytes,
        "pre_sign": pre_sign,
        "signing_margin_bytes": margin,
    }


def check_binary_ratchet(
    binary_path: pathlib.Path,
    target: str,
    *,
    ratchet_path: pathlib.Path = DEFAULT_BINARY_RATCHET,
    pre_sign: bool = False,
) -> dict[str, object]:
    if not model.checked_is_file(binary_path):
        raise ReleaseGuardError(f"{target}: binary does not exist: {binary_path}")
    return check_binary_ratchet_size(
        binary_path.stat().st_size,
        target,
        ratchet_path=ratchet_path,
        pre_sign=pre_sign,
    )


_SUPPLEMENT_SHA_FIELDS = (
    "bitcode_sha256",
    "benchmark_profile_sha256",
    "candidate_profile_sha256",
    "mapped_profile_sha256",
    "control_sha256",
    "candidate_sha256",
    "supplement_sha256",
)
_SUPPLEMENT_POSITIVE_INT_FIELDS = (
    "merged_raw_profiles",
    "mapped_compatible_functions",
    "mapped_counter_total",
    "normalized_counter_total",
)
_SUPPLEMENT_VALID_MODES = frozenset({"speed", "optimized_away"})


def _check_profile_supplements(profile: object, label: str) -> list[str]:
    if not isinstance(profile, dict):
        return [f"{label}: evidence.profile is missing"]
    supplements = profile.get("supplements")
    if not isinstance(supplements, dict):
        return [f"{label}: evidence.profile.supplements is missing"]
    plans_by_selector = {plan.selector: plan for plan in qualify.BENCHMARK_PLANS}
    expected = set(plans_by_selector)
    actual = set(supplements)
    if actual != expected:
        return [
            f"{label}: profile supplements {sorted(actual)} != expected {sorted(expected)}"
        ]
    errors: list[str] = []
    for selector in sorted(expected):
        plan = plans_by_selector[selector]
        entry = supplements.get(selector)
        if not isinstance(entry, dict):
            errors.append(f"{label}: profile supplement {selector!r} must be an object")
            continue
        if entry.get("profile_module") != plan.profile_module:
            errors.append(
                f"{label}: profile supplement {selector!r} profile_module "
                f"{entry.get('profile_module')!r} != {plan.profile_module!r}"
            )
        for sha_field in _SUPPLEMENT_SHA_FIELDS:
            val = entry.get(sha_field)
            if not isinstance(val, str) or _HEX64.fullmatch(val) is None:
                errors.append(f"{label}: profile supplement {selector!r} invalid {sha_field}: {val!r}")
        for int_field in _SUPPLEMENT_POSITIVE_INT_FIELDS:
            val = entry.get(int_field)
            if type(val) is not int or val <= 0:
                errors.append(f"{label}: profile supplement {selector!r} {int_field} must be a positive int, got {val!r}")
        for mode_field in ("functions", "benchmark_functions"):
            modes = entry.get(mode_field)
            if not isinstance(modes, dict) or not modes:
                errors.append(f"{label}: profile supplement {selector!r} {mode_field} must be a non-empty mapping")
            else:
                bad = [
                    f"{k}={v!r}"
                    for k, v in modes.items()
                    if not isinstance(k, str) or not k or v not in _SUPPLEMENT_VALID_MODES
                ]
                if bad:
                    errors.append(
                        f"{label}: profile supplement {selector!r} {mode_field} has invalid entries: {', '.join(bad[:5])}"
                    )
        for list_field in ("supplement_function_names", "supplement_source_function_names"):
            names = entry.get(list_field)
            if not isinstance(names, list) or not names or not all(isinstance(n, str) and n for n in names):
                errors.append(f"{label}: profile supplement {selector!r} {list_field} must be a non-empty list of strings")
    return errors


def _verify_identity_and_artifacts(
    evidence: Mapping[str, object],
    *,
    target: str,
    commit_sha: str,
    version: str,
    corpus_sha256: str | None,
    label: str,
) -> tuple[str | None, int | None, list[str]]:
    errors: list[str] = []
    identity = evidence.get("identity")
    if not isinstance(identity, dict):
        errors.append(f"{label}: evidence.identity is missing")
    else:
        if identity.get("source_sha") != commit_sha:
            errors.append(
                f"{label}: manifest source_sha {identity.get('source_sha')!r} != expected commit {commit_sha!r}"
            )
        if identity.get("target") != target:
            errors.append(
                f"{label}: manifest target {identity.get('target')!r} != expected target {target!r}"
            )
        if identity.get("update_channel") != "stable":
            errors.append(
                f"{label}: manifest update_channel {identity.get('update_channel')!r} != 'stable'"
            )
        if identity.get("zig_version") != toolchain.REQUIRED_ZIG_VERSION:
            errors.append(
                f"{label}: manifest zig_version {identity.get('zig_version')!r} != {toolchain.REQUIRED_ZIG_VERSION!r}"
            )
        if identity.get("llvm_version") != toolchain.REQUIRED_LLVM_VERSION:
            errors.append(
                f"{label}: manifest llvm_version {identity.get('llvm_version')!r} != {toolchain.REQUIRED_LLVM_VERSION!r}"
            )
        if corpus_sha256 is not None and identity.get("corpus_sha256") != corpus_sha256:
            errors.append(
                f"{label}: manifest identity.corpus_sha256 {identity.get('corpus_sha256')!r} != expected {corpus_sha256!r}"
            )

    artifacts = evidence.get("artifacts")
    cand_sha: str | None = None
    cand_size: int | None = None
    if not isinstance(artifacts, dict):
        errors.append(f"{label}: evidence.artifacts is missing")
    else:
        if not _is_exact_int(artifacts.get("warnings"), 0):
            errors.append(f"{label}: evidence.artifacts.warnings is {artifacts.get('warnings')!r}, expected 0")
        candidate = artifacts.get("candidate")
        if not isinstance(candidate, dict):
            errors.append(f"{label}: evidence.artifacts.candidate is missing")
        else:
            raw_ver = candidate.get("version")
            if raw_ver != version:
                errors.append(f"{label}: candidate version {raw_ver!r} != expected {version!r}")
            raw_sha = candidate.get("sha256")
            if not isinstance(raw_sha, str) or _HEX64.fullmatch(raw_sha) is None:
                errors.append(f"{label}: invalid candidate sha256 {raw_sha!r}")
            else:
                cand_sha = raw_sha
            size_obj = candidate.get("size")
            if isinstance(size_obj, dict) and type(size_obj.get("size_bytes")) is int and size_obj["size_bytes"] > 0:
                cand_size = size_obj["size_bytes"]
                errors.extend(_check_manifest_size(size_obj, cand_size, target, label))
            else:
                errors.append(f"{label}: invalid candidate size metadata {size_obj!r}")
    return cand_sha, cand_size, errors


def verify_manifest(
    manifest: Mapping[str, object],
    *,
    target: str,
    commit_sha: str,
    version: str,
    corpus_sha256: str | None,
    label: str,
    mode: str = "full",
    corpus_path: pathlib.Path | None = DEFAULT_CORPUS,
) -> tuple[str | None, int | None, list[str]]:
    """Validate a PGSO manifest and return (candidate_sha256, size_bytes, errors)."""
    if mode not in PGSO_RELEASE_MODES:
        return None, None, [f"{label}: unsupported release mode {mode!r}"]
    errors: list[str] = []
    if target not in PGSO_TARGETS:
        return None, None, [f"{label}: unsupported PGSO target {target!r}"]

    if not _is_exact_int(manifest.get("schema_version"), 1):
        errors.append(f"{label}: unsupported schema_version {manifest.get('schema_version')!r}")
    if manifest.get("status") != "passed":
        errors.append(f"{label}: manifest status is {manifest.get('status')!r}, expected 'passed'")
    if manifest.get("stage") != "complete":
        errors.append(f"{label}: manifest stage is {manifest.get('stage')!r}, expected 'complete'")
    if manifest.get("error") is not None:
        errors.append(f"{label}: manifest records error {manifest.get('error')!r}")

    if mode == "full":
        if manifest.get("command") not in ("distributed", "all"):
            errors.append(f"{label}: unsupported command {manifest.get('command')!r}")
        if manifest.get("fast_release") is True:
            errors.append(f"{label}: full release manifest must not set fast_release=true")
        if manifest.get("eligible") is not True:
            errors.append(f"{label}: manifest eligible is {manifest.get('eligible')!r}, expected true")
    else:
        if manifest.get("command") != "fast-train":
            errors.append(f"{label}: fast release requires command 'fast-train', got {manifest.get('command')!r}")
        if manifest.get("fast_release") is not True:
            errors.append(f"{label}: fast release manifest fast_release is {manifest.get('fast_release')!r}, expected true")
        if manifest.get("eligible") is not False:
            errors.append(f"{label}: fast release manifest eligible must be false, got {manifest.get('eligible')!r}")

    evidence = manifest.get("evidence")
    if not isinstance(evidence, dict):
        errors.append(f"{label}: manifest evidence is missing")
        return None, None, errors

    required_keys = qualify.REQUIRED_EVIDENCE if mode == "full" else FAST_REQUIRED_EVIDENCE
    missing_keys = [key for key in required_keys if key not in evidence]
    if missing_keys:
        errors.append(f"{label}: manifest missing required evidence keys: {', '.join(missing_keys)}")

    cand_sha, cand_size, ia_errors = _verify_identity_and_artifacts(
        evidence,
        target=target,
        commit_sha=commit_sha,
        version=version,
        corpus_sha256=corpus_sha256,
        label=label,
    )
    errors.extend(ia_errors)

    expected_pair = _expected_corpus_scenario_names(corpus_path)
    if expected_pair is None and corpus_path is not DEFAULT_CORPUS:
        expected_pair = _expected_corpus_scenario_names(DEFAULT_CORPUS)
    if expected_pair is None:
        errors.append(f"{label}: could not load expected PGSO corpus scenario names")
        expected_training: tuple[str, ...] | None = None
        expected_candidate: tuple[str, ...] | None = None
    else:
        expected_training, expected_full_candidate = expected_pair
        expected_candidate = expected_full_candidate if mode == "full" else expected_training

    corpus_ev = evidence.get("corpus")
    if not isinstance(corpus_ev, dict):
        errors.append(f"{label}: evidence.corpus is missing")
    else:
        if corpus_sha256 is not None and corpus_ev.get("manifest_sha256") != corpus_sha256:
            errors.append(
                f"{label}: corpus.manifest_sha256 {corpus_ev.get('manifest_sha256')!r} != expected {corpus_sha256!r}"
            )
        errors.extend(_check_scenario_section(corpus_ev.get("training"), "training", label, expected_names=expected_training))
        errors.extend(_check_scenario_section(corpus_ev.get("candidate"), "candidate", label, expected_names=expected_candidate))

    startup_names = tuple(f"startup-{name}" for name, _ in qualify.STARTUP_COMMANDS)
    heavy_names = tuple(w.name for plan in qualify.BENCHMARK_PLANS for w in plan.workloads)
    errors.extend(_check_measurements_section(evidence.get("startup"), "startup", startup_names, label))
    errors.extend(_check_measurements_section(evidence.get("heavy_workloads"), "heavy_workloads", heavy_names, label))
    errors.extend(
        _check_measurements_section(
            evidence.get("interactive_workloads"),
            "interactive_workloads",
            FAST_INTERACTIVE_WORKLOADS,
            label,
        )
    )
    if mode == "full":
        aa_noise = evidence.get("aa_noise")
        if not isinstance(aa_noise, dict) or not isinstance(aa_noise.get("interactive"), dict):
            errors.append(f"{label}: evidence.aa_noise.interactive is missing")
        else:
            errors.extend(
                _check_aa_noise_section(
                    {"startup": {}, "heavy_workloads": {}, "interactive": aa_noise["interactive"]},
                    startup_names=(),
                    heavy_names=(),
                    interactive_names=FAST_INTERACTIVE_WORKLOADS,
                    label=label,
                )
            )
        diff_sec = evidence.get("differential")
        if isinstance(diff_sec, dict) and "results" in diff_sec:
            errors.extend(
                _check_differential_results(
                    diff_sec,
                    expected_names=expected_candidate,
                    require_top_mismatches=False,
                    label=label,
                )
            )
    if mode == "fast":
        artifacts_ev = evidence.get("artifacts")
        control_ev = artifacts_ev.get("control") if isinstance(artifacts_ev, dict) else None
        if not isinstance(control_ev, dict):
            errors.append(f"{label}: artifacts.control is missing")
        else:
            ctrl_sha = control_ev.get("sha256")
            ctrl_size = control_ev.get("size_bytes")
            if not _is_hex64(ctrl_sha):
                errors.append(f"{label}: invalid artifacts.control.sha256 {ctrl_sha!r}")
            if type(ctrl_size) is not int or ctrl_size <= 0:
                errors.append(f"{label}: invalid artifacts.control.size_bytes {ctrl_size!r}")
            if cand_sha is not None and ctrl_sha == cand_sha:
                errors.append(f"{label}: artifacts.control.sha256 must differ from candidate.sha256")
        errors.extend(_check_profile_supplements(evidence.get("profile"), label))
        errors.extend(
            _check_aa_noise_section(
                evidence.get("aa_noise"),
                startup_names=startup_names,
                heavy_names=heavy_names,
                interactive_names=FAST_INTERACTIVE_WORKLOADS,
                label=label,
            )
        )
        diff_sec = evidence.get("differential")
        if not isinstance(diff_sec, dict):
            errors.append(f"{label}: evidence.differential is missing")
        else:
            errors.extend(
                _check_differential_results(
                    diff_sec,
                    expected_names=expected_candidate,
                    require_top_mismatches=True,
                    label=label,
                )
            )

    errors.extend(_check_optional_guard_sections(evidence, label))
    return cand_sha, cand_size, errors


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
    corpus_path: pathlib.Path | None = DEFAULT_CORPUS,
    mode: str = "full",
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
) -> dict[str, object]:
    if mode == "split-opt":
        return check_split_opt_candidate(
            summary_path=manifest_path,
            binary_path=binary_path,
            target=target,
            commit_sha=commit_sha,
            version=version,
            baseline_path=baseline_path,
            check_baseline=check_baseline,
        )
    commit = require_commit_sha(commit_sha)
    semver = normalize_version(version)
    corpus_sha = model.read_sha256(corpus_path, "corpus manifest") if corpus_path is not None else None
    manifest = _load_json(manifest_path, f"{target} manifest")
    if not model.checked_is_file(binary_path):
        raise ReleaseGuardError(f"{target}: candidate binary does not exist: {binary_path}")
    data = binary_path.read_bytes()

    cand_sha, cand_size, errors = verify_manifest(
        manifest,
        target=target,
        commit_sha=commit,
        version=semver,
        corpus_sha256=corpus_sha,
        corpus_path=corpus_path,
        label=target,
        mode=mode,
    )
    actual_sha = _sha256_bytes(data)
    actual_size = len(data)
    if cand_sha is not None and actual_sha != cand_sha:
        errors.append(f"{target}: binary SHA-256 {actual_sha} != qualified manifest {cand_sha}")
    if cand_size is not None and actual_size != cand_size:
        errors.append(f"{target}: binary size {actual_size} B != qualified manifest {cand_size} B")
    errors.extend(check_pgso_ceiling(actual_size, target, target, require_headroom=True))
    errors.extend(check_binary_format(data, target, target))

    if errors:
        raise ReleaseGuardError("; ".join(errors))
    return {
        "status": "passed",
        "mode": mode,
        "target": target,
        "commit_sha": commit,
        "version": semver,
        "sha256": actual_sha,
        "size_bytes": actual_size,
    }


def _sanitized_fast_env(home: pathlib.Path) -> dict[str, str]:
    env = dict(os.environ)
    env.pop("FX_GOOGLE_OAUTH_CLIENT_SECRET", None)
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    env["HOME"] = str(home)
    env["FX_HOME"] = str(home / ".fx")
    env["FX_AUTO_UPGRADE"] = "0"
    env["FX_SOUND"] = "0"
    env["FX_DISABLE_KEYCHAIN"] = "1"
    env["FX_GATEWAY_BASE_URL"] = "http://127.0.0.1:1"
    return env


def _time_command(
    argv: Sequence[str | pathlib.Path],
    *,
    cwd: pathlib.Path,
    env: Mapping[str, str] | None,
    timeout_s: float,
) -> float:
    start = time.perf_counter()
    proc = child_process.run(list(argv), cwd=cwd, env=dict(env) if env is not None else None, text=True, timeout_s=timeout_s)
    elapsed = time.perf_counter() - start
    if proc.returncode != 0:
        raise ReleaseGuardError(f"timed command failed (exit {proc.returncode}): {argv[0]}: {proc.stderr[:300]}")
    return elapsed


def _measure_hyperfine_aa(
    *,
    name: str,
    control_binary: pathlib.Path,
    argv: Sequence[str],
    hyperfine_binary: pathlib.Path,
    output_dir: pathlib.Path,
    samples: int,
    warmup: int,
    timeout_s: float,
    env: Mapping[str, str],
) -> dict[str, object]:
    """Run an explicit interleaved A/A control (control vs byte-identical copy)
    via Hyperfine without clamping the sample count to TAIL_SAMPLES."""
    if type(samples) is not int or samples <= 0:
        raise ReleaseGuardError(f"{name}: A/A samples must be a positive integer, got {samples!r}")
    model.make_folder(output_dir, f"{name} A/A measurement folder")
    bin_a = qualify._fresh_copy(control_binary, output_dir / "control-a")
    bin_b = qualify._fresh_copy(control_binary, output_dir / "control-b")
    half_1 = max(1, samples // 2)
    half_2 = samples - half_1
    rounds = [c for c in (half_1, half_2) if c > 0]
    by_label: dict[str, list[float]] = {"control": [], "candidate": []}
    for round_index, count in enumerate(rounds, start=1):
        order = (
            (("control", bin_a), ("candidate", bin_b))
            if round_index % 2 == 1
            else (("candidate", bin_b), ("control", bin_a))
        )
        export_path = output_dir / f"{name}-aa-round-{round_index}.json"
        cmd: list[str] = [
            str(hyperfine_binary),
            "--shell=none",
            "--style",
            "none",
            "--warmup",
            str(warmup),
            "--runs",
            str(count),
            "--export-json",
            str(export_path),
        ]
        for label, binary in order:
            cmd.extend(("--command-name", label, shlex.join((str(binary), *argv))))
        proc = child_process.run(cmd, cwd=REPO_ROOT, env=dict(env), text=True, timeout_s=timeout_s)
        if proc.returncode != 0:
            raise ReleaseGuardError(f"{name} A/A hyperfine failed (exit {proc.returncode}): {proc.stderr[:300]}")
        round_results, _user, _sys = qualify._read_hyperfine_round(export_path, expected_samples=count)
        for label, measured in round_results.items():
            by_label[label].extend(measured)
    comp = qualify.compare_samples(
        by_label["control"],
        by_label["candidate"],
        minimum_samples=samples,
        maximum_regression=qualify.MAXIMUM_REGRESSION,
    )
    return {
        "samples": samples,
        "p50_change": comp.p50_change,
        "p95_change": comp.p95_change,
        "control_p50": comp.control_p50,
        "aa_p50": comp.candidate_p50,
    }


def _measure_fast_startup_aa(
    *,
    control_binary: pathlib.Path,
    hyperfine_binary: pathlib.Path,
    output_dir: pathlib.Path,
    samples: int = FAST_STARTUP_AA_SAMPLES,
) -> dict[str, dict[str, object]]:
    home = output_dir / "home"
    model.make_folder(home, "startup A/A home")
    env = qualify._measurement_environment(home)
    out: dict[str, dict[str, object]] = {}
    for command_name, command_argv in qualify.STARTUP_COMMANDS:
        wname = f"startup-{command_name}"
        out[wname] = _measure_hyperfine_aa(
            name=wname,
            control_binary=control_binary,
            argv=command_argv,
            hyperfine_binary=hyperfine_binary,
            output_dir=output_dir / wname,
            samples=samples,
            warmup=qualify.STARTUP_WARMUP_RUNS,
            timeout_s=60.0,
            env=env,
        )
    return out


def _measure_fast_heavy_aa(
    *,
    heavy_pairs: Mapping[str, qualify.BenchmarkPair],
    hyperfine_binary: pathlib.Path,
    output_dir: pathlib.Path,
    samples: int = FAST_HEAVY_AA_SAMPLES,
) -> dict[str, dict[str, object]]:
    home = output_dir / "home"
    model.make_folder(home, "heavy A/A home")
    env = qualify._measurement_environment(home)
    out: dict[str, dict[str, object]] = {}
    for plan in qualify.BENCHMARK_PLANS:
        pair = heavy_pairs[plan.selector]
        for workload in plan.workloads:
            out[workload.name] = _measure_hyperfine_aa(
                name=workload.name,
                control_binary=pair.control_binary,
                argv=workload.argv,
                hyperfine_binary=hyperfine_binary,
                output_dir=output_dir / workload.name,
                samples=samples,
                warmup=1,
                timeout_s=120.0,
                env=env,
            )
    return out


def _discover_train_heavy_pairs(
    train_dir: pathlib.Path,
    profile_evidence: object,
    target: str,
) -> dict[str, qualify.BenchmarkPair]:
    if not isinstance(profile_evidence, dict):
        raise ReleaseGuardError(f"{target}: train manifest missing evidence.profile")
    supplements = profile_evidence.get("supplements")
    if not isinstance(supplements, dict):
        raise ReleaseGuardError(f"{target}: train manifest missing evidence.profile.supplements")
    pairs: dict[str, qualify.BenchmarkPair] = {}
    for plan in qualify.BENCHMARK_PLANS:
        entry = supplements.get(plan.selector)
        if not isinstance(entry, dict):
            raise ReleaseGuardError(f"{target}: missing supplement evidence for {plan.selector}")
        root = train_dir / "heavy" / plan.selector
        control_bin = root / "external-control" / plan.profile_module
        candidate_bin = root / "candidate" / plan.profile_module
        for label, path, sha_key in (
            ("control", control_bin, "control_sha256"),
            ("candidate", candidate_bin, "candidate_sha256"),
        ):
            if not model.checked_is_file(path):
                raise ReleaseGuardError(f"{target}: missing trained heavy benchmark {plan.selector} {label}: {path}")
            actual_sha = model.sha256_file(path)
            expected_sha = entry.get(sha_key)
            if actual_sha != expected_sha:
                raise ReleaseGuardError(
                    f"{target}: heavy benchmark {plan.selector} {label} SHA-256 {actual_sha} != manifest {expected_sha!r}"
                )
        pairs[plan.selector] = qualify.BenchmarkPair(
            selector=plan.selector,
            control_binary=control_bin.resolve(),
            candidate_binary=candidate_bin.resolve(),
            bitcode_sha256=str(entry["bitcode_sha256"]),
            merged_raw_profiles=int(entry["merged_raw_profiles"]),
        )
    return pairs


def _measure_first_frame_case(
    *,
    name: str,
    control_binary: pathlib.Path,
    aa_control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    work_dir: pathlib.Path,
    is_bare: bool,
    runs: int = FAST_FIRST_FRAME_RUNS,
    warmup: int = FAST_FIRST_FRAME_WARMUP,
) -> tuple[qualify.MeasurementResult, dict[str, object]]:
    return qualify._measure_first_frame_case(
        repo_root=REPO_ROOT,
        name=name,
        control_binary=control_binary,
        aa_control_binary=aa_control_binary,
        candidate_binary=candidate_binary,
        work_dir=work_dir,
        is_bare=is_bare,
        runs=runs,
        warmup=warmup,
    )


def _measure_fast_interactive(
    *,
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    output_dir: pathlib.Path,
    bun: pathlib.Path | str,
) -> tuple[list[dict[str, object]], dict[str, dict[str, object]]]:
    results, aa_noise = qualify.measure_interactive_workloads(
        repo_root=REPO_ROOT,
        control_binary=control_binary,
        candidate_binary=candidate_binary,
        output_dir=output_dir,
        bun=bun,
    )
    payload = qualify.measurement_payload(results)
    for item in payload:
        item_name = str(item.get("name"))
        if item_name in aa_noise:
            item["aa_noise"] = aa_noise[item_name]
    return payload, aa_noise


def fast_verify(
    *,
    train_dir: pathlib.Path,
    output_dir: pathlib.Path,
    target: str,
    commit_sha: str,
    version: str,
    corpus_path: pathlib.Path = DEFAULT_CORPUS,
    bun: pathlib.Path | str = "bun",
    hyperfine: pathlib.Path | str = "hyperfine",
) -> dict[str, object]:
    """Verify a `scripts.pgso train` candidate for fast release (differential
    corpus parity + interleaved startup/heavy/interactive speed gate with A/A
    control) and stage its immutable evidence directory (`candidate/fx` +
    `manifest.json`)."""
    if target not in PGSO_TARGETS:
        raise ReleaseGuardError(f"unsupported PGSO target {target!r}")
    commit = require_commit_sha(commit_sha)
    semver = normalize_version(version)
    corpus = pgso_corpus.load_corpus(corpus_path, repo_root=REPO_ROOT)

    manifest_path = train_dir / "manifest.json"
    train_manifest = _load_json(manifest_path, f"{target} train manifest")
    candidate_src = train_dir / "candidate" / "fx"
    if not model.checked_is_file(candidate_src):
        raise ReleaseGuardError(f"{target}: trained candidate binary does not exist: {candidate_src}")
    control_src = train_dir / "control" / "bin" / "fx"
    if not model.checked_is_file(control_src):
        raise ReleaseGuardError(f"{target}: trained control binary does not exist: {control_src}")

    errors: list[str] = []
    if not _is_exact_int(train_manifest.get("schema_version"), 1):
        errors.append(f"{target}: unsupported train manifest schema_version {train_manifest.get('schema_version')!r}")
    if train_manifest.get("command") != "train":
        errors.append(f"{target}: expected command 'train', got {train_manifest.get('command')!r}")
    if train_manifest.get("status") != "passed":
        errors.append(f"{target}: train manifest status is {train_manifest.get('status')!r}, expected 'passed'")
    if train_manifest.get("stage") != "train-complete":
        errors.append(f"{target}: train manifest stage is {train_manifest.get('stage')!r}, expected 'train-complete'")
    if train_manifest.get("error") is not None:
        errors.append(f"{target}: train manifest records error {train_manifest.get('error')!r}")

    evidence = train_manifest.get("evidence")
    if not isinstance(evidence, dict):
        raise ReleaseGuardError(f"{target}: train manifest evidence is missing")

    cand_sha, cand_size, ia_errors = _verify_identity_and_artifacts(
        evidence,
        target=target,
        commit_sha=commit,
        version=semver,
        corpus_sha256=corpus.manifest_sha256,
        label=target,
    )
    errors.extend(ia_errors)
    errors.extend(_check_profile_supplements(evidence.get("profile"), target))
    training_corpus = evidence.get("training_corpus")
    errors.extend(_check_scenario_section(training_corpus, "training", target))
    if isinstance(training_corpus, dict) and training_corpus.get("passed") != len(corpus.scenarios):
        errors.append(
            f"{target}: training corpus passed {training_corpus.get('passed')!r} != expected {len(corpus.scenarios)}"
        )

    data = candidate_src.read_bytes()
    actual_sha = _sha256_bytes(data)
    actual_size = len(data)
    if cand_sha is not None and actual_sha != cand_sha:
        errors.append(f"{target}: candidate SHA-256 {actual_sha} != train manifest {cand_sha}")
    if cand_size is not None and actual_size != cand_size:
        errors.append(f"{target}: candidate size {actual_size} B != train manifest {cand_size} B")

    artifacts_ev = evidence.get("artifacts")
    control_ev = artifacts_ev.get("control") if isinstance(artifacts_ev, dict) else None
    if not isinstance(control_ev, dict):
        errors.append(f"{target}: train manifest missing evidence.artifacts.control")
    else:
        expected_ctrl_sha = control_ev.get("sha256")
        expected_ctrl_size = control_ev.get("size_bytes")
        if not _is_hex64(expected_ctrl_sha):
            errors.append(f"{target}: invalid train manifest control sha256 {expected_ctrl_sha!r}")
        if type(expected_ctrl_size) is not int or expected_ctrl_size <= 0:
            errors.append(f"{target}: invalid train manifest control size_bytes {expected_ctrl_size!r}")
        ctrl_data = control_src.read_bytes()
        actual_ctrl_sha = _sha256_bytes(ctrl_data)
        actual_ctrl_size = len(ctrl_data)
        if _is_hex64(expected_ctrl_sha) and actual_ctrl_sha != expected_ctrl_sha:
            errors.append(f"{target}: control SHA-256 {actual_ctrl_sha} != train manifest {expected_ctrl_sha}")
        if type(expected_ctrl_size) is int and actual_ctrl_size != expected_ctrl_size:
            errors.append(f"{target}: control size {actual_ctrl_size} B != train manifest {expected_ctrl_size} B")
        if actual_ctrl_sha == actual_sha:
            errors.append(f"{target}: control binary SHA-256 matches candidate binary SHA-256 ({actual_sha})")

    errors.extend(check_pgso_ceiling(actual_size, target, target, require_headroom=True))
    errors.extend(check_binary_format(data, target, target))
    if errors:
        raise ReleaseGuardError("; ".join(errors))

    heavy_pairs = _discover_train_heavy_pairs(train_dir, evidence.get("profile"), target)
    hyperfine_bin = model.resolve_executable(str(hyperfine), "hyperfine", "hyperfine")

    if model.present(output_dir):
        if not output_dir.is_dir() or any(output_dir.iterdir()):
            raise ReleaseGuardError(f"{target}: fast-verify output directory must be fresh/empty: {output_dir}")
    model.make_folder(output_dir, "fast release evidence folder")

    # Never let FX_GOOGLE_OAUTH_CLIENT_SECRET reach any runtime check or corpus process.
    saved_secret = os.environ.pop("FX_GOOGLE_OAUTH_CLIENT_SECRET", None)
    try:
        with tempfile.TemporaryDirectory(prefix="fx-fast-verify-") as tmp:
            tmp_path = pathlib.Path(tmp)
            home = tmp_path / "home"
            home.mkdir(mode=0o700)
            env = _sanitized_fast_env(home)

            ver_run = child_process.run([candidate_src, "--version"], cwd=home, env=env, text=True, timeout_s=15)
            if ver_run.returncode != 0 or ver_run.stderr:
                raise ReleaseGuardError(f"{target}: --version failed (exit {ver_run.returncode}): {ver_run.stderr}")
            if ver_run.stdout != f"{semver}\n":
                raise ReleaseGuardError(
                    f"{target}: --version reported {ver_run.stdout!r}, expected exact {f'{semver}\\n'!r}"
                )

            help_run = child_process.run([candidate_src, "help"], cwd=home, env=env, text=True, timeout_s=15)
            if help_run.returncode != 0 or help_run.stderr or not help_run.stdout.strip():
                raise ReleaseGuardError(f"{target}: help failed (exit {help_run.returncode}): {help_run.stderr}")

            stable_home = tmp_path / "stable-home"
            stable_home.mkdir(mode=0o700)
            try:
                check_stable.check_commands(candidate_src.resolve(), stable_home)
            except ValueError as error:
                raise ReleaseGuardError(f"{target}: check_stable failed: {error}") from error

            # 1. Differential check (control vs candidate) on the 18 training scenarios.
            fast_timings: dict[str, float] = {}
            t_phase = time.monotonic()
            training_only = dataclasses.replace(corpus, verification_scenarios=())
            diff_res = pgso_differential.run_differential_corpus(
                training_only,
                control_src.resolve(),
                candidate_src.resolve(),
                tmp_path / "differential",
                bun=bun,
                include_verification=False,
            )
            fast_timings["differential"] = round(time.monotonic() - t_phase, 3)
            diff_mismatches = sum(len(r.mismatches) for r in diff_res.results)
            if (
                diff_res.status != "passed"
                or diff_res.passed != len(corpus.scenarios)
                or diff_res.failed != 0
                or diff_mismatches != 0
            ):
                bad = next((r for r in diff_res.results if r.status != "passed"), None)
                detail = f": {bad.error}" if bad and bad.error else ""
                raise ReleaseGuardError(
                    f"{target}: fast differential check failed "
                    f"(passed={diff_res.passed}, failed={diff_res.failed}, "
                    f"mismatches={diff_mismatches}, expected={len(corpus.scenarios)}){detail}"
                )

            # 2. Inline speed gate (full Measure thresholds + 1 retry + A/A noise):
            #    startup (help/version/status/sessions), 3 heavy benchmarks,
            #    first-frame bare/pop, and 2 fx ask workloads.
            t_phase = time.monotonic()
            startup_results = qualify.measure_startup(
                repo_root=REPO_ROOT,
                control_binary=control_src.resolve(),
                candidate_binary=candidate_src.resolve(),
                hyperfine_binary=hyperfine_bin,
                output_dir=tmp_path / "measure-startup",
                samples=qualify.TAIL_SAMPLES,
                timeout_s=60.0,
                retry_speed_failures=True,
            )
            qualify.require_measurements_passed("startup", startup_results)
            fast_timings["startup"] = round(time.monotonic() - t_phase, 3)

            t_phase = time.monotonic()
            startup_aa = _measure_fast_startup_aa(
                control_binary=control_src.resolve(),
                hyperfine_binary=hyperfine_bin,
                output_dir=tmp_path / "measure-startup-aa",
                samples=FAST_STARTUP_AA_SAMPLES,
            )
            fast_timings["startup_aa"] = round(time.monotonic() - t_phase, 3)

            t_phase = time.monotonic()
            heavy_results = qualify.measure_heavy_workloads(
                toolchain=None,
                repo_root=REPO_ROOT,
                output_dir=tmp_path / "measure-heavy",
                samples=qualify.MINIMUM_SAMPLES,
                timeout_s=600.0,
                prebuilt_pairs=heavy_pairs,
                hyperfine_binary=hyperfine_bin,
            )
            qualify.require_measurements_passed("heavy", heavy_results)
            fast_timings["heavy_workloads"] = round(time.monotonic() - t_phase, 3)

            t_phase = time.monotonic()
            heavy_aa = _measure_fast_heavy_aa(
                heavy_pairs=heavy_pairs,
                hyperfine_binary=hyperfine_bin,
                output_dir=tmp_path / "measure-heavy-aa",
                samples=FAST_HEAVY_AA_SAMPLES,
            )
            fast_timings["heavy_aa"] = round(time.monotonic() - t_phase, 3)

            t_phase = time.monotonic()
            interactive_payload, interactive_aa = _measure_fast_interactive(
                control_binary=control_src.resolve(),
                candidate_binary=candidate_src.resolve(),
                output_dir=tmp_path / "measure-interactive",
                bun=bun,
            )
            fast_timings["interactive_workloads"] = round(time.monotonic() - t_phase, 3)
    finally:
        if saved_secret is not None:
            os.environ["FX_GOOGLE_OAUTH_CLIENT_SECRET"] = saved_secret

    fast_evidence = dict(evidence)
    fast_evidence["corpus"] = {
        "manifest_path": str(corpus.manifest_path),
        "manifest_sha256": corpus.manifest_sha256,
        "intentional_exclusions": corpus.intentional_exclusions,
        "training": training_corpus,
        "candidate": {
            "passed": diff_res.passed,
            "failed": diff_res.failed,
            "skipped": 0,
            "results": [
                {"name": r.name, "status": r.status, "elapsed_seconds": r.candidate_elapsed_seconds}
                for r in diff_res.results
            ],
        },
    }
    fast_evidence["differential"] = {
        "status": diff_res.status,
        "passed": diff_res.passed,
        "failed": diff_res.failed,
        "mismatches": diff_mismatches,
        "results": [dataclasses.asdict(r) for r in diff_res.results],
    }
    fast_evidence["startup"] = qualify.measurement_payload(startup_results)
    fast_evidence["heavy_workloads"] = qualify.measurement_payload(heavy_results)
    fast_evidence["interactive_workloads"] = interactive_payload
    aa_noise_payload: dict[str, dict[str, dict[str, object]]] = {
        "startup": startup_aa,
        "heavy_workloads": heavy_aa,
        "interactive": interactive_aa,
    }
    fast_evidence["aa_noise"] = aa_noise_payload
    fast_evidence["fast_verify_timings_seconds"] = fast_timings

    aa_summary = qualify.format_aa_noise_summary(aa_noise_payload)
    if aa_summary:
        show(sys.stderr, entry_text(aa_summary) + "\n")

    failed_interactive = [
        item for item in interactive_payload if not isinstance(item, dict) or item.get("passed") is not True
    ]
    staged_manifest = output_dir / "manifest.json"
    if failed_interactive:
        failed_parts: list[str] = []
        for item in failed_interactive:
            wname = str(item.get("name", "?")) if isinstance(item, dict) else repr(item)
            comp = item.get("comparison") if isinstance(item, dict) else None
            if isinstance(comp, dict):
                p50 = comp.get("p50_change")
                p95 = comp.get("p95_change")
                p50_txt = f"{float(p50):+.1%}" if isinstance(p50, (int, float)) else "?"
                p95_txt = f"{float(p95):+.1%}" if isinstance(p95, (int, float)) else "?"
                aa = interactive_aa.get(wname)
                if isinstance(aa, dict) and isinstance(aa.get("p50_change"), (int, float)):
                    aa_txt = f", aa_noise p50={float(aa['p50_change']):+.1%} p95={float(aa.get('p95_change', 0.0)):+.1%}"
                else:
                    aa_txt = ""
                failed_parts.append(f"{wname} (p50 {p50_txt}, p95 {p95_txt}{aa_txt})")
            else:
                failed_parts.append(wname)
        failure_msg = f"{target}: interactive qualification failed: {', '.join(failed_parts)}"
        failed_manifest = {
            "schema_version": 1,
            "command": "fast-train",
            "status": "failed",
            "stage": "interactive-speed",
            "fast_release": True,
            "eligible": False,
            "error": failure_msg,
            "configuration": train_manifest.get("configuration"),
            "stages": train_manifest.get("stages"),
            "evidence": fast_evidence,
        }
        model.write_text_replacing(
            staged_manifest,
            json.dumps(failed_manifest, indent=2, sort_keys=True) + "\n",
            "failed fast release manifest",
        )
        raise ReleaseGuardError(failure_msg)

    staged_bin = output_dir / "candidate" / "fx"
    model.make_folder(staged_bin.parent, "fast release candidate folder")
    model.copy_executable(candidate_src, staged_bin, "trained candidate", "fast release candidate")
    if model.sha256_file(staged_bin) != actual_sha:
        raise ReleaseGuardError(f"{target}: staged candidate SHA-256 mismatch after copy")

    fast_manifest = {
        "schema_version": 1,
        "command": "fast-train",
        "status": "passed",
        "stage": "complete",
        "fast_release": True,
        "eligible": False,
        "error": None,
        "configuration": train_manifest.get("configuration"),
        "stages": train_manifest.get("stages"),
        "evidence": fast_evidence,
    }
    model.write_text_replacing(
        staged_manifest,
        json.dumps(fast_manifest, indent=2, sort_keys=True) + "\n",
        "fast release manifest",
    )
    return check_candidate(
        manifest_path=staged_manifest,
        binary_path=staged_bin,
        target=target,
        commit_sha=commit,
        version=semver,
        corpus_path=corpus_path,
        mode="fast",
    )


def check_binary_only(
    *,
    binary_path: pathlib.Path,
    target: str,
    expected_sha256: str | None = None,
) -> dict[str, object]:
    if target not in ALL_RELEASE_TARGETS:
        raise ReleaseGuardError(f"unsupported target {target!r}")
    if not model.checked_is_file(binary_path):
        raise ReleaseGuardError(f"{target}: binary does not exist: {binary_path}")
    data = binary_path.read_bytes()
    actual_sha = _sha256_bytes(data)
    errors: list[str] = []
    if expected_sha256 is not None:
        exp = require_sha256(expected_sha256, "expected SHA-256")
        if actual_sha != exp:
            errors.append(f"{target}: binary SHA-256 {actual_sha} != expected {exp}")
    if target in PGSO_TARGETS:
        errors.extend(check_pgso_ceiling(len(data), target, target, require_headroom=False))
    errors.extend(check_binary_format(data, target, target))
    if errors:
        raise ReleaseGuardError("; ".join(errors))
    return {
        "status": "passed",
        "target": target,
        "sha256": actual_sha,
        "size_bytes": len(data),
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
    if not model.checked_is_file(binary_path):
        raise ReleaseGuardError(f"signed binary does not exist: {binary_path}")
    if not model.checked_is_file(archive_path):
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
    output_path.parent.mkdir(parents=True, exist_ok=True)
    model.write_text_replacing(output_path, json.dumps(proof, indent=2, sort_keys=True) + "\n", "release signing proof")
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
    binary_ratchet_path: pathlib.Path | None = DEFAULT_BINARY_RATCHET,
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
        if binary_ratchet_path is not None:
            try:
                check_binary_ratchet_size(actual_fx_size, target, ratchet_path=binary_ratchet_path)
            except ReleaseGuardError as error:
                errors.append(str(error))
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
    corpus_path: pathlib.Path | None = DEFAULT_CORPUS,
    proofs_dir: pathlib.Path | None = None,
    intel_sha256: str | None = None,
    mode: str = "full",
    binary_ratchet_path: pathlib.Path | None = DEFAULT_BINARY_RATCHET,
    baseline_path: pathlib.Path = DEFAULT_SPLIT_OPT_BASELINE,
    check_baseline: bool = True,
) -> dict[str, object]:
    if mode not in RELEASE_MODES:
        raise ReleaseGuardError(f"unsupported release mode {mode!r}")
    if mode == "split-opt":
        return _check_split_opt_release_archives(
            archives_dir=archives_dir,
            manifests_dir=manifests_dir,
            commit_sha=commit_sha,
            version=version,
            proofs_dir=proofs_dir,
            intel_sha256=intel_sha256,
            binary_ratchet_path=binary_ratchet_path,
            baseline_path=baseline_path,
            check_baseline=check_baseline,
        )
    commit = require_commit_sha(commit_sha)
    semver = normalize_version(version)
    corpus_sha = model.read_sha256(corpus_path, "corpus manifest") if corpus_path is not None else None
    expected_intel_sha = require_sha256(intel_sha256, "Intel SHA-256") if intel_sha256 is not None else None
    if expected_intel_sha is not None and proofs_dir is None:
        raise ReleaseGuardError("intel_sha256 requires proofs_dir")

    if not model.checked_is_dir(archives_dir):
        raise ReleaseGuardError(f"archives directory does not exist: {archives_dir}")
    if not model.checked_is_dir(manifests_dir):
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
        if not model.checked_is_file(archive_path):
            continue
        archive_sha, sha_errors = _verify_sha256_file(archive_path, archives_dir / f"{archive_name}.sha256")
        errors.extend(sha_errors)

        fx_bytes, tar_errors = _extract_archive_fx(archive_path)
        errors.extend(tar_errors)
        if fx_bytes is None:
            continue

        actual_fx_sha = _sha256_bytes(fx_bytes)
        actual_fx_size = len(fx_bytes)
        if binary_ratchet_path is not None:
            try:
                check_binary_ratchet_size(actual_fx_size, target, ratchet_path=binary_ratchet_path)
            except ReleaseGuardError as error:
                errors.append(str(error))
        errors.extend(check_binary_format(fx_bytes, target, f"{archive_name} ({target})"))
        if target in _MACHO_CPUTYPES:
            errors.extend(check_macos_developer_id_signature(fx_bytes, target, f"{archive_name} ({target})"))

        if target in PGSO_TARGETS:
            errors.extend(
                check_pgso_ceiling(
                    actual_fx_size,
                    target,
                    f"{archive_name} ({target})",
                    require_headroom=(target != "aarch64-macos"),
                )
            )
            manifest_path = manifests_dir / target / "manifest.json"
            if not model.checked_is_file(manifest_path):
                errors.append(f"{target}: missing qualified PGSO manifest at {manifest_path}")
            else:
                try:
                    manifest = _load_json(manifest_path, f"{target} manifest")
                except ReleaseGuardError as error:
                    errors.append(str(error))
                else:
                    cand_sha, cand_size, m_errors = verify_manifest(
                        manifest,
                        target=target,
                        commit_sha=commit,
                        version=semver,
                        corpus_sha256=corpus_sha,
                        corpus_path=corpus_path,
                        label=target,
                        mode=mode,
                    )
                    errors.extend(m_errors)
                    if target in ("aarch64-linux", "x86_64-linux"):
                        if cand_sha is not None and actual_fx_sha != cand_sha:
                            errors.append(
                                f"{target}: packaged fx SHA-256 {actual_fx_sha} != qualified PGSO manifest {cand_sha}"
                            )
                        if cand_size is not None and actual_fx_size != cand_size:
                            errors.append(
                                f"{target}: packaged fx size {actual_fx_size} B != qualified PGSO manifest {cand_size} B"
                            )
                    elif target == "aarch64-macos":
                        if cand_sha is not None and actual_fx_sha == cand_sha:
                            errors.append(
                                f"{target}: packaged fx SHA-256 equals pre-sign PGSO candidate {cand_sha}; binary was not signed"
                            )
                        if cand_size is not None:
                            min_signed = cand_size - MACOS_SIGN_MAX_SHRINK_BYTES
                            max_signed = cand_size + MACOS_SIGN_MAX_GROWTH_BYTES
                            if not (min_signed <= actual_fx_size <= max_signed):
                                errors.append(
                                    f"{target}: signed fx size {actual_fx_size} B is outside expected signing range "
                                    f"[{min_signed}, {max_signed}] for pre-sign PGSO candidate {cand_size} B"
                                )
                        if proofs_dir is not None:
                            errors.extend(
                                _verify_macos_signing_proof(
                                    proof_path=proofs_dir / TARGET_TO_PROOF[target],
                                    target=target,
                                    expected_pre_sign_sha=cand_sha,
                                    expected_pre_sign_size=cand_size,
                                    actual_fx_sha=actual_fx_sha,
                                    actual_fx_size=actual_fx_size,
                                    actual_archive_sha=archive_sha,
                                )
                            )
        else:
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
        "commit_sha": commit,
        "version": semver,
        "targets": summary,
    }


def _resolve_version(arguments: argparse.Namespace) -> str:
    if arguments.version is not None:
        return normalize_version(arguments.version)
    return read_version_file(arguments.version_file)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.release_guard", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    cand = sub.add_parser("check-candidate", help="verify one PGSO aggregate artifact before packaging or signing")
    cand.add_argument("--manifest", required=True, type=pathlib.Path)
    cand.add_argument("--binary", required=True, type=pathlib.Path)
    cand.add_argument("--target", required=True, choices=PGSO_TARGETS)
    cand.add_argument("--commit", required=True)
    cand.add_argument("--version", default=None)
    cand.add_argument("--version-file", type=pathlib.Path, default=DEFAULT_VERSION_FILE)
    cand.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    cand.add_argument("--mode", choices=RELEASE_MODES, default="full")
    cand.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_SPLIT_OPT_BASELINE)
    cand.add_argument("--no-check-baseline", action="store_true")
    cand.add_argument("--json", action="store_true")

    fast = sub.add_parser("fast-verify", help="verify a scripts.pgso train candidate and stage fast-release evidence")
    fast.add_argument("--train-dir", required=True, type=pathlib.Path)
    fast.add_argument("--output-dir", required=True, type=pathlib.Path)
    fast.add_argument("--target", required=True, choices=PGSO_TARGETS)
    fast.add_argument("--commit", required=True)
    fast.add_argument("--version", default=None)
    fast.add_argument("--version-file", type=pathlib.Path, default=DEFAULT_VERSION_FILE)
    fast.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    fast.add_argument("--bun", default="bun")
    fast.add_argument("--hyperfine", default="hyperfine")
    fast.add_argument("--json", action="store_true")

    ratchet = sub.add_parser("check-binary-ratchet", help="verify a binary does not exceed the release size ratchet")
    ratchet.add_argument("--binary", required=True, type=pathlib.Path)
    ratchet.add_argument("--target", required=True, choices=ALL_RELEASE_TARGETS)
    ratchet.add_argument("--ratchet", type=pathlib.Path, default=DEFAULT_BINARY_RATCHET)
    ratchet.add_argument("--pre-sign", action="store_true")
    ratchet.add_argument("--json", action="store_true")

    binary = sub.add_parser("check-binary", help="verify binary format, markers, and PGSO ceiling without executing it")
    binary.add_argument("--binary", required=True, type=pathlib.Path)
    binary.add_argument("--target", required=True, choices=ALL_RELEASE_TARGETS)
    binary.add_argument("--expected-sha256", default=None)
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

    rel = sub.add_parser("check-release", help="verify all four release archives against qualified PGSO or split-opt manifests")
    rel.add_argument("--archives-dir", required=True, type=pathlib.Path)
    rel.add_argument("--manifests-dir", required=True, type=pathlib.Path)
    rel.add_argument("--proofs-dir", type=pathlib.Path, default=None)
    rel.add_argument("--intel-sha256", default=None)
    rel.add_argument("--commit", required=True)
    rel.add_argument("--version", default=None)
    rel.add_argument("--version-file", type=pathlib.Path, default=DEFAULT_VERSION_FILE)
    rel.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    rel.add_argument("--mode", choices=RELEASE_MODES, default="full")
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
                corpus_path=arguments.corpus,
                mode=arguments.mode,
                baseline_path=arguments.baseline,
                check_baseline=not arguments.no_check_baseline,
            )
            if arguments.json:
                show(sys.stdout, json_result(result, indent=2, sort_keys=True))
            else:
                show(
                    sys.stdout,
                    f"release_guard: {result['target']} candidate verified ({result['mode']}) "
                    f"({result['size_bytes']:,} B, sha256={str(result['sha256'])[:12]})\n",
                )
        elif arguments.command == "fast-verify":
            result = fast_verify(
                train_dir=arguments.train_dir,
                output_dir=arguments.output_dir,
                target=arguments.target,
                commit_sha=arguments.commit,
                version=_resolve_version(arguments),
                corpus_path=arguments.corpus,
                bun=arguments.bun,
                hyperfine=arguments.hyperfine,
            )
            if arguments.json:
                show(sys.stdout, json_result(result, indent=2, sort_keys=True))
            else:
                show(
                    sys.stdout,
                    f"release_guard: {result['target']} fast-release candidate verified "
                    f"({result['size_bytes']:,} B, sha256={str(result['sha256'])[:12]})\n",
                )
        elif arguments.command == "check-binary-ratchet":
            result = check_binary_ratchet(
                arguments.binary,
                arguments.target,
                ratchet_path=arguments.ratchet,
                pre_sign=arguments.pre_sign,
            )
            if arguments.json:
                show(sys.stdout, json_result(result, indent=2, sort_keys=True))
            elif result["max_bytes"] is None:
                show(
                    sys.stdout,
                    f"release_guard: {result['target']} binary unconstrained by {result['baseline_release']} ratchet "
                    f"({result['size_bytes']:,} B)\n",
                )
            else:
                show(
                    sys.stdout,
                    f"release_guard: {result['target']} binary within {result['baseline_release']} ratchet "
                    f"({result['size_bytes']:,} B <= {result['max_allowed_bytes']:,} B, "
                    f"headroom {result['headroom_bytes']:,} B)\n",
                )
        elif arguments.command == "check-binary":
            result = check_binary_only(
                binary_path=arguments.binary,
                target=arguments.target,
                expected_sha256=arguments.expected_sha256,
            )
            if arguments.json:
                show(sys.stdout, json_result(result, indent=2, sort_keys=True))
            else:
                show(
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
            show(sys.stdout, f"release_guard: wrote signing proof for {result['target']}\n")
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
                show(sys.stdout, json_result(result, indent=2, sort_keys=True))
            else:
                show(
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
                corpus_path=arguments.corpus,
                mode=arguments.mode,
                baseline_path=arguments.baseline,
                check_baseline=not arguments.no_check_baseline,
            )
            if arguments.json:
                show(sys.stdout, json_result(result, indent=2, sort_keys=True))
            else:
                show(
                    sys.stdout,
                    f"release_guard: release v{result['version']} ({str(result['commit_sha'])[:12]}) "
                    f"verified across all 4 targets\n",
                )
    except (ReleaseGuardError, model.PgsoError, OSError) as error:
        show(sys.stderr, f"release_guard failed:\n{entry_text(str(error))}\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
