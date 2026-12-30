"""Enforce binary-size, safety, and startup-inflate invariants on fx artifacts.

    python3 -m scripts.check_split_opt_artifact \\
        --target aarch64-macos \\
        --summary summary.json \\
        --binary fx \\
        --object fx.o \\
        --link-map fx.link.map
"""

from __future__ import annotations

import argparse
from collections.abc import Iterable, Iterator, Mapping, Sequence
import dataclasses
import json
import math
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import time
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if __package__ in (None, "") and str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from scripts import check_forbidden_symbols as cfs
from scripts import child_process
from scripts.check_forbidden_symbols import strip_symbol_prefix
from scripts.zig_imports import display, show_error


PROGRAM = "check_split_opt_artifact"
DEFAULT_BASELINE = SCRIPT_DIR / "split_opt_artifact_baseline.json"
DEFAULT_MODE = "split-opt"
MODES: tuple[str, ...] = ("split-opt", "plain")

NM_TIMEOUT_S = 30.0
OBJDUMP_TIMEOUT_S = 60.0
CODESIGN_TIMEOUT_S = 30.0
FIXTURE_TIMEOUT_S = 60.0
LLDB_TIMEOUT_S = 60.0

DEFAULT_BINARY_HEADROOM_BYTES = 65_536
DEFAULT_HOT_PCT_HEADROOM = 0.5
DEFAULT_MAX_WRITABLE_DATA_BYTES = 8_192
DEFAULT_ZERO_BLOB_MIN_BYTES = 4_096
DEFAULT_ZERO_BLOB_MIN_RATIO = 0.85
DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES = 32_768
DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES = 65_536
MAX_PROLOGUE_INSNS = 24
INFLATE_FIXTURE_SESSIONS = 8
INFLATE_FIXTURE_LOG_BYTES = 256 * 1024

MONOMORPH_CONTAINER_KINDS: tuple[str, ...] = (
    "array_list",
    "hash_map",
    "array_hash_map",
)
MONOMORPH_KINDS: tuple[str, ...] = (
    "array_list",
    "hash_map",
    "array_hash_map",
    "json.Stringify.write",
    "Thread.spawn",
)

# Surviving 10 of 11 pinned `noinline` symbols from the deduplication pass.
# The 11th, `session.Page.deinit`, is folded by `mergefunc` and pinned in
# source by `check_binary_size_hygiene.py`.
PINNED_NOINLINE_SYMBOLS: tuple[str, ...] = (
    "core.shared.text_utils.TerminalSafe.format",
    "core.agent.runtime.cache_warmer.OwnedBody.deinit",
    "core.skills.skill_runtime.SkillPromptEntry.deinit",
    "core.auth.credentials.Credential.deinit",
    "core.shared.io.VerifiedDir.close",
    "core.shared.io.awakeMilliTimestamp",
    "core.subagent.child_state.Registry.deinit",
    "core.shared.types.freeImageAttachmentSlice",
    "core.gateway.model_catalog.freeModelCatalog",
    "core.shared.profile_paths.fxHomeParent",
)

# Reuse the canonical 27 safety-panic literals from `check_forbidden_symbols`.
SIMPLE_PANIC_MESSAGES: tuple[bytes, ...] = cfs.SIMPLE_PANIC_MESSAGES

FORBIDDEN_WORK_PREFIXES: tuple[Path, ...] = tuple(
    dict.fromkeys(
        p
        for raw in ("/tmp", "/private/tmp", "/var/tmp", "/var/folders")
        for p in (Path(raw), Path(raw).resolve())
    )
)

GET_TASK_ALLOW_PLIST = (
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
    '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    '<plist version="1.0">\n'
    "<dict>\n"
    "  <key>com.apple.security.get-task-allow</key>\n"
    "  <true/>\n"
    "</dict>\n"
    "</plist>\n"
)

STARTUP_INFLATE_COMMANDS: tuple[tuple[str, tuple[str, ...], Mapping[str, str]], ...] = (
    ("FX_BENCH=1", (), {"FX_BENCH": "1"}),
    ("--version", ("--version",), {}),
    ("--help", ("--help",), {}),
    ("sessions --json", ("sessions", "--json"), {}),
    ("status", ("status",), {}),
)

# Binary format constants.
MACHO_MAGIC_64 = 0xFEEDFACF
MACHO_LC_SYMTAB = 0x02
MACHO_LC_SEGMENT_64 = 0x19
MACHO_S_TYPE_MASK = 0xFF
MACHO_ZEROFILL_TYPES = frozenset({0x01, 0x0C, 0x12})
MACHO_N_STAB = 0xE0
MACHO_N_TYPE_MASK = 0x0E
MACHO_N_SECT = 0x0E
MACHO_HEADER_SIZE = 32
MACHO_SECTION_64_SIZE = 80
MACHO_NLIST_64_SIZE = 16

ELF_MAGIC = b"\x7fELF"
ELF_CLASS_64 = 2
ELF_DATA_LSB = 1
ELF_ET_REL = 1
ELF_HEADER_SIZE = 64
ELF_SHDR_SIZE = 64
ELF_SYM_SIZE = 24
ELF_SHT_SYMTAB = 2
ELF_SHT_STRTAB = 3
ELF_SHT_RELA = 4
ELF_SHT_NOBITS = 8
ELF_SHT_REL = 9
ELF_SHT_SYMTAB_SHNDX = 18
ELF_SHN_UNDEF = 0
ELF_SHN_LORESERVE = 0xFF00
ELF_SHN_XINDEX = 0xFFFF
ELF_STT_FUNC = 2
ELF_STT_OBJECT = 1
ELF_STT_NOTYPE = 0

_ELF_TEXT_SECTION_PREFIXES: tuple[str, ...] = (
    ".text.unlikely.",
    ".text.hot.",
    ".text.",
)
_ELF_OVERLAID_SECTION_NAMES: dict[str, str] = {
    ".rodata.pgso.overlaid_constants": "pgso.overlaid_constants",
    ".rodata.pgso.overlaid_ptr_constants": "pgso.overlaid_ptr_constants",
}
_ELF_OVERLAID_SECTION_PREFIX = ".rodata.pgso.overlaid_"
_ELF_OVERLAID_SYMBOL_NAMES = frozenset(_ELF_OVERLAID_SECTION_NAMES.values())

_FUNC_SUFFIX_RE = re.compile(r"__func_\d+(?=\.|$)")
_ANON_ONLY_RE = re.compile(r"^__anon_\d+$")
_LINK_MAP_OBJ_RE = re.compile(r"^\[\s*(\d+)\]\s+(.*)$")
_LINK_MAP_SYM_REST_RE = re.compile(r"^\[\s*(\d+)\]\s+(.*)$")
_NM_SIZE_RE = re.compile(r"^([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+([A-Za-z])\s+(.*\S)\s*$")
_CONTAINER_HEAD_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*\(")
_JSON_WRITE_RE = re.compile(r"^(?:std\.)?json\.Stringify\.write(?:__func_\d+|__anon_\d+)?$")
_THREAD_SPAWN_RE = re.compile(r"^(?:std\.)?Thread\.spawn(?:__func_\d+)?$")
_COLD_SPLIT_RE = re.compile(r"\.cold(?:\.\d+)?$")
_ENSURE_COLD_RODATA_RE = re.compile(r"^pgso\.ensure_cold_rodata\.(\d+)$")

_ARM64_SUB_IMM_RE = re.compile(
    r"^sub\s+sp,\s*sp,\s*#(0x[0-9a-fA-F]+|\d+)(?:,\s*lsl\s*#(0x[0-9a-fA-F]+|\d+))?$"
)
_ARM64_PRE_IDX_RE = re.compile(
    r"^(?:stp|stgp|str)\s+.*\[sp,\s*#-(0x[0-9a-fA-F]+|\d+)\]!$"
)
_ARM64_MOV_RE = re.compile(
    r"^(mov|movz|movn|movk)\s+([xw]\d+),\s*#(0x[0-9a-fA-F]+|\d+)"
    r"(?:,\s*lsl\s*#(0x[0-9a-fA-F]+|\d+))?$"
)
_ARM64_SUB_REG_RE = re.compile(
    r"^sub\s+sp,\s*sp,\s*([xw]\d+)"
    r"(?:,\s*(?:[us]xt[bhwx]|lsl)(?:\s*#(0x[0-9a-fA-F]+|\d+))?)?$"
)
_ARM64_DST_REG_RE = re.compile(r"^[a-z][a-z0-9.]*\s+([xw]\d+)\s*,")
_ARM64_STOP_OPS = frozenset(
    {"b", "br", "blr", "ret", "retaa", "retab", "cbz", "cbnz", "tbz", "tbnz"}
)
_ARM64_STORE_OPS = frozenset({"str", "stp", "stgp", "stur", "strb", "strh", "stnp", "stlr", "stxr"})

_LLDB_EXIT_RE = re.compile(r"Process\s+\d+\s+exited\s+with\s+status\s*=\s*(-?\d+)")
_LLDB_BP_RE = re.compile(
    r"^\s*(\d+):\s+name\s*=\s*'([^']+)',\s+locations\s*=\s*(\d+)"
    r"(?:\s*\(pending\))?(?:,\s+resolved\s*=\s*(\d+))?,\s+hit count\s*=\s*(\d+)"
)


class ArtifactError(RuntimeError):
    """Invalid invocation, unreadable artifact, bad baseline, or tool failure."""

    def __init__(self, message: str, *, measured: MeasuredArtifact | None = None) -> None:
        super().__init__(message)
        self.measured = measured


@dataclasses.dataclass(frozen=True, order=True)
class Violation:
    check: str
    message: str


@dataclasses.dataclass(frozen=True)
class SectionInfo:
    segment: str
    section: str
    addr: int
    size: int
    fileoff: int
    is_zerofill: bool
    has_relocations: bool = False

    @property
    def label(self) -> str:
        return f"{self.segment},{self.section}" if self.segment else self.section


@dataclasses.dataclass(frozen=True)
class LinkMapData:
    object_files: dict[int, str]
    sections: tuple[SectionInfo, ...]
    symbols: tuple[tuple[int, int, int, str], ...]


@dataclasses.dataclass(frozen=True)
class MeasuredArtifact:
    target: str
    mode: str
    binary_bytes: int
    hot_pct: float | None
    zero_hot_rules: tuple[str, ...] | None
    has_compress_cold_rodata: bool | None
    ccr_skipped_sink_auto_reachable: int | None
    ccr_excluded_explicit: int | None
    ccr_chunks: int | None
    simple_panic_count: int
    simple_panic_missing: tuple[str, ...]
    libcompiler_rt_entries: tuple[str, ...]
    writable_data_bytes: int
    zero_blobs: dict[str, tuple[int, float, str]]
    large_functions: dict[str, int]
    large_stack_frames: dict[str, int]
    missing_pinned_noinline: tuple[str, ...]
    monomorphization: dict[str, int] | None
    forbidden_violations: tuple[str, ...]
    object_has_defined_symbols: bool | None
    summary_output_binary_bytes: int | None
    startup_inflate: dict[str, dict[str, Any]] | None
    timings_s: dict[str, float]


@dataclasses.dataclass(frozen=True)
class CheckReport:
    target: str
    mode: str
    violations: tuple[Violation, ...]
    measured: MeasuredArtifact

    @property
    def ok(self) -> bool:
        return len(self.violations) == 0


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_number(value: object) -> bool:
    if isinstance(value, bool):
        return False
    if isinstance(value, int):
        return True
    return isinstance(value, float) and math.isfinite(value)


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"non-standard JSON constant {token!r}")


def _parse_finite_float(token: str) -> float:
    value = float(token)
    if not math.isfinite(value):
        raise ValueError(f"non-finite JSON float {token!r}")
    return value


def _require_file(path: Path, label: str) -> Path:
    if not path.exists():
        raise ArtifactError(f"{label} not found: {path}")
    if not path.is_file():
        raise ArtifactError(f"{label} is not a regular file: {path}")
    return path


def _homebrew_llvm_bin() -> Path:
    # Read from cfs.HOMEBREW_LLVM_NM dynamically so tests patching it affect all LLVM lookups.
    return cfs.HOMEBREW_LLVM_NM.parent


def find_nm_tool(*, llvm_bin: Path | None = None) -> str:
    if llvm_bin is not None:
        candidate = llvm_bin / "llvm-nm"
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    try:
        return cfs.find_nm_tool()
    except cfs.UsageError as error:
        raise ArtifactError(str(error)) from None


def _find_llvm_or_path_tool(
    names: Sequence[str],
    *,
    check_homebrew: bool = True,
    llvm_bin: Path | None = None,
) -> str:
    if llvm_bin is not None:
        for name in names:
            candidate = llvm_bin / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    if check_homebrew:
        brew_bin = _homebrew_llvm_bin()
        for name in names:
            candidate = brew_bin / name
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    for name in names:
        resolved = shutil.which(name)
        if resolved:
            return resolved
    raise ArtifactError(f"none of {', '.join(names)} was found")


def find_objdump_tool(*, llvm_bin: Path | None = None) -> str:
    return _find_llvm_or_path_tool(("llvm-objdump", "objdump"), llvm_bin=llvm_bin)


def find_readelf_tool(*, llvm_bin: Path | None = None) -> str:
    return _find_llvm_or_path_tool(("llvm-readelf", "readelf"), llvm_bin=llvm_bin)


def find_otool() -> str:
    return _find_llvm_or_path_tool(("otool",), check_homebrew=False)


def find_lldb() -> str:
    return _find_llvm_or_path_tool(("lldb",), check_homebrew=False)


def find_codesign() -> str:
    return _find_llvm_or_path_tool(("codesign",), check_homebrew=False)


def _run_cmd(
    argv: Sequence[str],
    *,
    timeout_s: float,
    cwd: Path | None = None,
    env: Mapping[str, str] | None = None,
    label: str,
) -> subprocess.CompletedProcess[str]:
    try:
        return child_process.run(
            [str(part) for part in argv],
            timeout_s=timeout_s,
            cwd=cwd,
            env=dict(env) if env is not None else None,
            text=True,
            errors="replace",
        )
    except subprocess.TimeoutExpired:
        raise ArtifactError(f"{label} timed out after {timeout_s:g} s") from None
    except OSError as error:
        raise ArtifactError(f"failed to run {label}: {error}") from None


def _run_nm(nm_tool: str, path: Path, *, extra_args: Sequence[str] = ()) -> str:
    if not extra_args:
        try:
            return cfs.run_nm(nm_tool, path)
        except cfs.UsageError as error:
            raise ArtifactError(str(error)) from None
    try:
        resolved = path.resolve(strict=True)
    except OSError as error:
        raise ArtifactError(f"failed to resolve {path}: {error}") from None
    result = _run_cmd(
        [nm_tool, *extra_args, str(resolved)],
        timeout_s=NM_TIMEOUT_S,
        label=nm_tool,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        suffix = f": {detail}" if detail else ""
        raise ArtifactError(f"{nm_tool} failed on {path} (exit {result.returncode}){suffix}")
    return result.stdout or ""


def is_static_musl_target(target: str) -> bool:
    """Return True for static-musl Linux targets (`x86_64-linux`, `aarch64-linux`, `*-linux-musl`)."""
    return target in ("x86_64-linux", "aarch64-linux") or target.endswith("-linux-musl")


def normalize_function_name(raw_name: str) -> str:
    """Strip ELF section/local or Mach-O `l_`/`_` prefixes and unstable Zig `__func_N` tags."""
    stripped = raw_name
    for prefix in _ELF_TEXT_SECTION_PREFIXES:
        if stripped.startswith(prefix):
            stripped = stripped[len(prefix) :]
            break
    if stripped.startswith(".L"):
        stripped = stripped[2:]
    else:
        stripped = strip_symbol_prefix(stripped)
    return _FUNC_SUFFIX_RE.sub("", stripped)


def _strip_data_symbol_prefix(raw_name: str) -> str:
    """Strip ELF `.L` or Mach-O `l_`/`_` prefix while preserving leading `__anon`."""
    if raw_name.startswith(".L"):
        return raw_name[2:]
    if raw_name.startswith("__anon"):
        return raw_name
    return strip_symbol_prefix(raw_name)


def normalize_data_symbol_name(raw_name: str, section_label: str) -> str:
    """Strip platform prefix, preserve `__anon`, and collapse `__anon_N` labels deterministically."""
    stripped = _strip_data_symbol_prefix(raw_name)
    if _ANON_ONLY_RE.match(stripped):
        return f"{section_label}:__anon"
    return stripped


def validate_work_dir(path: Path, *, caller_dir: Path | None = None) -> Path:
    """Validate `--work-dir` is strictly under repo/caller dir and never under system temp."""
    if not str(path).strip():
        raise ArtifactError("--work-dir must not be empty")
    raw_expanded = path.expanduser()
    resolved = raw_expanded.resolve()
    for forbidden in FORBIDDEN_WORK_PREFIXES:
        if resolved == forbidden or resolved.is_relative_to(forbidden):
            raise ArtifactError(
                f"--work-dir must not live under {forbidden}: {resolved}"
            )
    repo_resolved = REPO_ROOT.resolve()
    caller_resolved = (Path.cwd() if caller_dir is None else caller_dir).resolve()
    in_repo = resolved == repo_resolved or resolved.is_relative_to(repo_resolved)
    in_caller = resolved == caller_resolved or resolved.is_relative_to(caller_resolved)
    if not (in_repo or in_caller):
        raise ArtifactError(
            f"--work-dir must live under repository ({repo_resolved}) or caller directory "
            f"({caller_resolved}): {resolved}"
        )
    return resolved


def _scratch_env(work_dir: Path, base: Mapping[str, str] | None = None) -> dict[str, str]:
    scratch = work_dir / "scratch"
    scratch.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ if base is None else base)
    scratch_str = str(scratch)
    env["TMPDIR"] = scratch_str
    env["TEMP"] = scratch_str
    env["TMP"] = scratch_str
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    return env


def detect_binary_format(data: bytes, source: Path) -> str:
    if len(data) >= 4 and data[:4] == ELF_MAGIC:
        return "elf"
    if len(data) >= 4 and struct.unpack_from("<I", data, 0)[0] == MACHO_MAGIC_64:
        return "macho"
    raise ArtifactError(f"unsupported binary format (expected 64-bit LE Mach-O or ELF): {source}")


def parse_macho_sections(data: bytes, source: Path) -> list[SectionInfo]:
    if len(data) < MACHO_HEADER_SIZE:
        raise ArtifactError(f"truncated Mach-O header: {source}")
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != MACHO_MAGIC_64:
        raise ArtifactError(f"not a 64-bit little-endian Mach-O file: {source}")
    if MACHO_HEADER_SIZE + sizeofcmds > len(data):
        raise ArtifactError(f"truncated Mach-O load commands: {source}")
    sections: list[SectionInfo] = []
    offset = MACHO_HEADER_SIZE
    for _ in range(ncmds):
        if offset + 8 > len(data):
            raise ArtifactError(f"truncated Mach-O load command header: {source}")
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > len(data):
            raise ArtifactError(f"invalid Mach-O load command size: {source}")
        if cmd == MACHO_LC_SEGMENT_64:
            if cmdsize < 72:
                raise ArtifactError(f"truncated LC_SEGMENT_64: {source}")
            nsects = struct.unpack_from("<I", data, offset + 64)[0]
            sect_off = offset + 72
            if sect_off + nsects * MACHO_SECTION_64_SIZE > offset + cmdsize:
                raise ArtifactError(f"truncated Mach-O section table: {source}")
            for _ in range(nsects):
                raw_sec, raw_seg, addr, size, fileoff, _align, _reloff, _nreloc, flags = (
                    struct.unpack_from("<16s16sQQIIIII", data, sect_off)
                )
                sec_name = raw_sec.split(b"\x00", 1)[0].decode("latin1")
                seg_name = raw_seg.split(b"\x00", 1)[0].decode("latin1")
                is_zf = (flags & MACHO_S_TYPE_MASK) in MACHO_ZEROFILL_TYPES
                sections.append(SectionInfo(seg_name, sec_name, addr, size, fileoff, is_zf))
                sect_off += MACHO_SECTION_64_SIZE
        offset += cmdsize
    return sections


def parse_macho_symtab_symbols(
    data: bytes, sections: Sequence[SectionInfo], source: Path
) -> list[tuple[SectionInfo, int, int, str]]:
    """Read defined `N_SECT` symbols from `LC_SYMTAB`, deriving sizes from next symbol."""
    if len(data) < MACHO_HEADER_SIZE:
        return []
    _, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if MACHO_HEADER_SIZE + sizeofcmds > len(data):
        return []
    offset = MACHO_HEADER_SIZE
    symoff = nsyms = stroff = strsize = 0
    found = False
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmd == MACHO_LC_SYMTAB and cmdsize >= 24:
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, offset + 8)
            found = True
            break
        offset += cmdsize
    if not found or nsyms == 0:
        return []
    if symoff + nsyms * MACHO_NLIST_64_SIZE > len(data) or stroff + strsize > len(data):
        raise ArtifactError(f"truncated Mach-O symtab/strtab: {source}")
    by_sect: dict[int, list[tuple[int, str]]] = {}
    str_end = stroff + strsize
    for idx in range(nsyms):
        n_strx, n_type, n_sect, _n_desc, n_value = struct.unpack_from(
            "<IBBHQ", data, symoff + idx * MACHO_NLIST_64_SIZE
        )
        if n_type & MACHO_N_STAB:
            continue
        if (n_type & MACHO_N_TYPE_MASK) != MACHO_N_SECT:
            continue
        if n_sect == 0 or n_sect > len(sections):
            continue
        if n_strx >= strsize:
            continue
        nul = data.find(b"\x00", stroff + n_strx, str_end)
        if nul == -1:
            continue
        name = data[stroff + n_strx : nul].decode("utf-8", "surrogateescape")
        if name:
            by_sect.setdefault(n_sect, []).append((n_value, name))
    result: list[tuple[SectionInfo, int, int, str]] = []
    for n_sect, entries in by_sect.items():
        sec = sections[n_sect - 1]
        entries.sort(key=lambda item: (item[0], item[1]))
        sec_end = sec.addr + sec.size
        for i, (addr, name) in enumerate(entries):
            if addr < sec.addr or addr >= sec_end:
                continue
            next_addr = sec_end
            for j in range(i + 1, len(entries)):
                if entries[j][0] > addr:
                    next_addr = entries[j][0]
                    break
            size = max(0, min(sec_end, next_addr) - addr)
            if size > 0:
                result.append((sec, addr, size, name))
    return result


def parse_macho_link_map(path: Path) -> LinkMapData:
    """Parse an Apple `ld -map` file (preserving non-UTF-8 bytes safely)."""
    try:
        raw_bytes = path.read_bytes()
    except OSError as error:
        raise ArtifactError(f"failed to read link map {path}: {error}") from None
    object_files: dict[int, str] = {}
    sections: list[SectionInfo] = []
    symbols: list[tuple[int, int, int, str]] = []
    mode: str | None = None
    saw_objects = False
    for raw_line in raw_bytes.splitlines():
        line = raw_line.decode("utf-8", "surrogateescape")
        if line.startswith("# Object files:"):
            mode = "objs"
            saw_objects = True
            continue
        if line.startswith("# Sections:"):
            mode = "secs"
            continue
        if line.startswith("# Symbols:"):
            mode = "syms"
            continue
        if line.startswith("# Dead Stripped Symbols:"):
            mode = "dead"
            continue
        if not line or line.startswith("#"):
            continue
        if mode == "objs":
            match = _LINK_MAP_OBJ_RE.match(line)
            if match is not None:
                object_files[int(match.group(1))] = match.group(2).strip()
        elif mode == "secs":
            parts = line.split("\t")
            if len(parts) >= 4:
                try:
                    addr = int(parts[0].strip(), 16)
                    size = int(parts[1].strip(), 16)
                except ValueError:
                    continue
                sections.append(
                    SectionInfo(parts[2].strip(), parts[3].strip(), addr, size, 0, False)
                )
        elif mode == "syms":
            parts = line.split("\t", 2)
            if len(parts) == 3:
                match = _LINK_MAP_SYM_REST_RE.match(parts[2])
                if match is None:
                    continue
                try:
                    addr = int(parts[0].strip(), 16)
                    size = int(parts[1].strip(), 16)
                except ValueError:
                    continue
                symbols.append((addr, size, int(match.group(1)), match.group(2)))
    if not saw_objects:
        raise ArtifactError(f"missing '# Object files:' section in link map {path}")
    return LinkMapData(object_files, tuple(sections), tuple(symbols))


def find_libcompiler_rt_archives(link_map: LinkMapData, source: str = "<link-map>") -> list[str]:
    """Return any `libcompiler_rt.a` entries flagged by `check_forbidden_symbols.check_link_map`."""
    return sorted(
        violation.match
        for violation in cfs.check_link_map(link_map.object_files.values(), source)
    )


def _read_c_string(buf: bytes, start: int, end: int) -> str:
    if start < 0 or start >= end or end > len(buf):
        return ""
    nul = buf.find(b"\x00", start, end)
    if nul == -1:
        return ""
    return buf[start:nul].decode("utf-8", "surrogateescape")


def parse_elf64(
    data: bytes, source: Path
) -> tuple[int, list[SectionInfo], list[tuple[int, int, int, int, str]]]:
    """Parse 64-bit LE ELF section headers and optional `.symtab`.

    Returns `(e_type, sections, symbols)` where each symbol is
    `(shndx, st_type, st_value, st_size, name)`.
    """
    if len(data) < ELF_HEADER_SIZE or data[:4] != ELF_MAGIC:
        raise ArtifactError(f"not an ELF file: {source}")
    if data[4] != ELF_CLASS_64 or data[5] != ELF_DATA_LSB:
        raise ArtifactError(f"expected 64-bit little-endian ELF: {source}")
    e_type = struct.unpack_from("<H", data, 16)[0]
    e_shoff, _, _, _, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<QIIHHHH", data, 40)
    if e_shoff == 0 or e_shentsize < ELF_SHDR_SIZE:
        return e_type, [], []
    if e_shoff + ELF_SHDR_SIZE > len(data):
        raise ArtifactError(f"ELF section header table truncated: {source}")
    # Handle extended section numbering (ELF64 >= 0xff00 sections).
    sh0 = struct.unpack_from("<IIQQQQIIQQ", data, e_shoff)
    if e_shnum == 0 and sh0[5] != 0:
        e_shnum = sh0[5]
    if e_shstrndx == ELF_SHN_XINDEX and sh0[6] != 0:
        e_shstrndx = sh0[6]
    if e_shoff + e_shnum * e_shentsize > len(data):
        raise ArtifactError(f"ELF section header table truncated: {source}")
    raw_shdrs = [
        struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize)
        for i in range(e_shnum)
    ]
    shstr_off = shstr_end = 0
    if 0 < e_shstrndx < len(raw_shdrs):
        shstr = raw_shdrs[e_shstrndx]
        shstr_off = shstr[4]
        shstr_end = shstr_off + shstr[5]
        if shstr_end > len(data):
            raise ArtifactError(f"ELF .shstrtab truncated: {source}")
    relocated_indices: set[int] = {
        sh[7]
        for sh in raw_shdrs
        if sh[1] in (ELF_SHT_RELA, ELF_SHT_REL) and 0 < sh[7] < len(raw_shdrs)
    }
    sections: list[SectionInfo] = []
    symtab_idx: int | None = None
    shndx_tables: dict[int, tuple[int, int]] = {}
    for idx, sh in enumerate(raw_shdrs):
        sh_name, sh_type, _flags, sh_addr, sh_off, sh_size, sh_link, _info, _align, _ent = sh
        name = _read_c_string(data, shstr_off + sh_name, shstr_end) if shstr_end else ""
        sections.append(
            SectionInfo(
                "",
                name,
                sh_addr,
                sh_size,
                sh_off,
                sh_type == ELF_SHT_NOBITS,
                idx in relocated_indices,
            )
        )
        if sh_type == ELF_SHT_SYMTAB and symtab_idx is None:
            symtab_idx = idx
        elif sh_type == ELF_SHT_SYMTAB_SHNDX:
            shndx_tables[sh_link] = (sh_off, sh_size)
    if symtab_idx is None:
        return e_type, sections, []
    sym_sh = raw_shdrs[symtab_idx]
    sym_off, sym_size, str_link, sym_ent = sym_sh[4], sym_sh[5], sym_sh[6], sym_sh[9]
    if sym_ent < ELF_SYM_SIZE or sym_off + sym_size > len(data) or sym_size % sym_ent != 0:
        raise ArtifactError(f"malformed ELF .symtab: {source}")
    if str_link >= len(raw_shdrs) or raw_shdrs[str_link][1] != ELF_SHT_STRTAB:
        raise ArtifactError(f"invalid ELF .symtab string table link: {source}")
    str_off = raw_shdrs[str_link][4]
    str_end = str_off + raw_shdrs[str_link][5]
    if str_end > len(data):
        raise ArtifactError(f"ELF .strtab truncated: {source}")
    xindex_info = shndx_tables.get(symtab_idx)
    symbols: list[tuple[int, int, int, int, str]] = []
    count = sym_size // sym_ent
    for i in range(count):
        st_name, st_info, _other, st_shndx, st_value, st_size = struct.unpack_from(
            "<IBBHQQ", data, sym_off + i * sym_ent
        )
        if st_shndx == ELF_SHN_XINDEX and xindex_info is not None:
            x_off, x_size = xindex_info
            if i * 4 + 4 <= x_size and x_off + i * 4 + 4 <= len(data):
                st_shndx = struct.unpack_from("<I", data, x_off + i * 4)[0]
            else:
                continue
        elif st_shndx == ELF_SHN_UNDEF or st_shndx >= ELF_SHN_LORESERVE:
            continue
        name = _read_c_string(data, str_off + st_name, str_end)
        if not name:
            continue
        symbols.append((st_shndx, st_info & 0x0F, st_value, st_size, name))
    return e_type, sections, symbols


def _is_elf_rodata_or_data(name: str) -> bool:
    return (
        name == ".rodata"
        or name.startswith(".rodata.")
        or name == ".data"
        or name.startswith(".data.")
    )


def _is_elf_writable_data(name: str) -> bool:
    return name == ".data" or (
        name.startswith(".data.") and not name.startswith(".data.rel.ro")
    )


def _record_zero_blob(
    blobs: dict[str, tuple[int, float, str]],
    raw_name: str,
    section_label: str,
    payload: bytes,
    *,
    min_bytes: int,
    min_ratio: float,
) -> None:
    size = len(payload)
    if size < min_bytes:
        return
    stripped = _strip_data_symbol_prefix(raw_name)
    if stripped.startswith("pgso.cold_rodata"):
        return
    ratio = payload.count(0) / size
    if ratio < min_ratio:
        return
    key = normalize_data_symbol_name(raw_name, section_label)
    prev = blobs.get(key)
    if prev is None or size > prev[0]:
        blobs[key] = (size, round(ratio, 4), section_label)


def _find_section_for_addr(sections: Sequence[SectionInfo], addr: int) -> SectionInfo | None:
    for sec in sections:
        if sec.addr <= addr < sec.addr + sec.size:
            return sec
    return None


def inspect_data_sections_macho(
    binary_data: bytes,
    binary_path: Path,
    *,
    link_map: LinkMapData | None,
    sym_data: bytes | None,
    sym_path: Path | None,
    min_bytes: int,
    min_ratio: float,
) -> tuple[int, dict[str, tuple[int, float, str]]]:
    bin_sections = parse_macho_sections(binary_data, binary_path)
    writable_total = sum(
        sec.size
        for sec in bin_sections
        if sec.segment == "__DATA" and sec.section == "__data" and not sec.is_zerofill
    )
    blobs: dict[str, tuple[int, float, str]] = {}
    if link_map is not None:
        data_sections = [
            sec
            for sec in bin_sections
            if not sec.is_zerofill and sec.section in ("__const", "__data")
        ]
        # Prefer sym_data (unstripped binary) when its section layout matches the link map.
        img_data = binary_data
        img_sections = data_sections
        if sym_data is not None and sym_path is not None:
            sym_sections = [
                sec
                for sec in parse_macho_sections(sym_data, sym_path)
                if not sec.is_zerofill and sec.section in ("__const", "__data")
            ]
            if [(s.segment, s.section, s.addr, s.size) for s in sym_sections] == [
                (s.segment, s.section, s.addr, s.size) for s in data_sections
            ]:
                img_data = sym_data
                img_sections = sym_sections
        for addr, size, _fidx, name in link_map.symbols:
            if size < min_bytes:
                continue
            sec = _find_section_for_addr(img_sections, addr)
            if sec is None:
                continue
            start = sec.fileoff + (addr - sec.addr)
            end = start + size
            if 0 <= start and end <= len(img_data):
                _record_zero_blob(
                    blobs,
                    name,
                    sec.label,
                    img_data[start:end],
                    min_bytes=min_bytes,
                    min_ratio=min_ratio,
                )
        return writable_total, blobs

    if sym_data is not None and sym_path is not None:
        sym_sections = parse_macho_sections(sym_data, sym_path)
        for sec, addr, size, name in parse_macho_symtab_symbols(sym_data, sym_sections, sym_path):
            if sec.is_zerofill or sec.section not in ("__const", "__data") or size < min_bytes:
                continue
            start = sec.fileoff + (addr - sec.addr)
            end = start + size
            if 0 <= start and end <= len(sym_data):
                _record_zero_blob(
                    blobs,
                    name,
                    sec.label,
                    sym_data[start:end],
                    min_bytes=min_bytes,
                    min_ratio=min_ratio,
                )
    return writable_total, blobs


def inspect_data_sections_elf(
    binary_data: bytes,
    binary_path: Path,
    *,
    unstripped_data: bytes | None,
    unstripped_path: Path | None,
    object_data: bytes | None,
    object_path: Path | None,
    min_bytes: int,
    min_ratio: float,
) -> tuple[int, dict[str, tuple[int, float, str]]]:
    b_type, b_secs, b_syms = parse_elf64(binary_data, binary_path)
    sec_source = b_secs
    candidates: list[tuple[bytes, int, list[SectionInfo], list[tuple[int, int, int, int, str]]]] = [
        (binary_data, b_type, b_secs, b_syms)
    ]
    if unstripped_data is not None and unstripped_path is not None:
        u_type, u_secs, u_syms = parse_elf64(unstripped_data, unstripped_path)
        if not sec_source:
            sec_source = u_secs
        candidates.insert(0, (unstripped_data, u_type, u_secs, u_syms))
    if object_data is not None and object_path is not None:
        o_type, o_secs, o_syms = parse_elf64(object_data, object_path)
        if not sec_source:
            sec_source = o_secs
        candidates.append((object_data, o_type, o_secs, o_syms))

    writable_total = sum(
        sec.size
        for sec in sec_source
        if not sec.is_zerofill and _is_elf_writable_data(sec.section)
    )
    blobs: dict[str, tuple[int, float, str]] = {}
    chosen = next((item for item in candidates if item[3]), None)
    if chosen is None:
        return writable_total, blobs
    img_data, e_type, secs, syms = chosen
    is_rel = e_type == ELF_ET_REL

    # Emit `.rodata.pgso.overlaid_constants` / `.rodata.pgso.overlaid_ptr_constants`
    # at most once by canonical name rather than once per LLVM `GlobalAlias` label.
    overlaid_section_indices: set[int] = set()
    emitted_overlaid: set[str] = set()
    for sec_idx, sec in enumerate(secs):
        if sec_idx == 0 or sec.is_zerofill:
            continue
        if not sec.section.startswith(_ELF_OVERLAID_SECTION_PREFIX):
            continue
        canonical = _ELF_OVERLAID_SECTION_NAMES.get(sec.section)
        if canonical is None:
            continue
        overlaid_section_indices.add(sec_idx)
        if is_rel and sec.has_relocations:
            continue
        if canonical in emitted_overlaid:
            continue
        start = sec.fileoff
        end = start + sec.size
        if sec.size >= min_bytes and 0 <= start and end <= len(img_data):
            _record_zero_blob(
                blobs,
                canonical,
                sec.label,
                img_data[start:end],
                min_bytes=min_bytes,
                min_ratio=min_ratio,
            )
            emitted_overlaid.add(canonical)

    # In linked `ET_EXEC`/`ET_DYN` images, overlaid sections merge into `.rodata`
    # (or `.data.rel.ro`); record canonical overlaid globals first and record
    # their byte ranges so interior `GlobalAlias` labels are skipped.
    overlaid_ranges: list[tuple[int, int, int]] = []
    for shndx, st_type, st_value, st_size, name in syms:
        if st_size <= 0 or st_type not in (ELF_STT_OBJECT, ELF_STT_NOTYPE):
            continue
        if shndx <= 0 or shndx >= len(secs) or shndx in overlaid_section_indices:
            continue
        sec = secs[shndx]
        if (
            sec.is_zerofill
            or (is_rel and sec.has_relocations)
            or not _is_elf_rodata_or_data(sec.section)
        ):
            continue
        stripped = _strip_data_symbol_prefix(name)
        if stripped not in _ELF_OVERLAID_SYMBOL_NAMES:
            continue
        rel_off = st_value if is_rel else (st_value - sec.addr)
        if rel_off < 0 or rel_off + st_size > sec.size:
            continue
        overlaid_ranges.append((shndx, st_value, st_value + st_size))
        if stripped in emitted_overlaid or st_size < min_bytes:
            continue
        start = sec.fileoff + rel_off
        end = start + st_size
        if end <= len(img_data):
            _record_zero_blob(
                blobs,
                stripped,
                sec.label,
                img_data[start:end],
                min_bytes=min_bytes,
                min_ratio=min_ratio,
            )
            emitted_overlaid.add(stripped)

    seen: set[tuple[int, int, int]] = set()
    for shndx, st_type, st_value, st_size, name in syms:
        if st_size == 0 or st_size < min_bytes or st_type not in (ELF_STT_OBJECT, ELF_STT_NOTYPE):
            continue
        if shndx <= 0 or shndx >= len(secs) or shndx in overlaid_section_indices:
            continue
        sec = secs[shndx]
        if (
            sec.is_zerofill
            or (is_rel and sec.has_relocations)
            or not _is_elf_rodata_or_data(sec.section)
        ):
            continue
        if any(r_sh == shndx and r_lo <= st_value < r_hi for r_sh, r_lo, r_hi in overlaid_ranges):
            continue
        key = (shndx, st_value, st_size)
        if key in seen:
            continue
        seen.add(key)
        rel_off = st_value if is_rel else (st_value - sec.addr)
        if rel_off < 0 or rel_off + st_size > sec.size:
            continue
        start = sec.fileoff + rel_off
        end = start + st_size
        if end <= len(img_data):
            _record_zero_blob(
                blobs,
                name,
                sec.label,
                img_data[start:end],
                min_bytes=min_bytes,
                min_ratio=min_ratio,
            )
    return writable_total, blobs


def parse_nm_size_functions(text: str) -> dict[str, int]:
    """Parse `nm --print-size --defined-only` output into normalized function sizes."""
    totals: dict[str, int] = {}
    seen_addr_size: set[tuple[int, int]] = set()
    for raw_line in text.splitlines():
        match = _NM_SIZE_RE.match(raw_line.strip())
        if match is None or match.group(3) not in ("T", "t", "W", "w"):
            continue
        addr = int(match.group(1), 16)
        size = int(match.group(2), 16)
        if size <= 0 or (addr, size) in seen_addr_size:
            continue
        seen_addr_size.add((addr, size))
        key = normalize_function_name(match.group(4).strip())
        prev = totals.get(key)
        if prev is None or size > prev:
            totals[key] = size
    return totals


def inspect_function_sizes(
    fmt: str,
    *,
    link_map: LinkMapData | None,
    binary_data: bytes,
    binary_path: Path,
    unstripped_data: bytes | None,
    unstripped_path: Path | None,
    object_data: bytes | None,
    object_path: Path | None,
    nm_tool: str | None,
    threshold_bytes: int,
) -> tuple[dict[str, int], set[str] | None]:
    """Return `(large_functions, live_stripped_text_names_or_none)`."""
    if fmt == "macho":
        if link_map is not None:
            text_ranges = [
                (sec.addr, sec.addr + sec.size)
                for sec in link_map.sections
                if sec.segment == "__TEXT" and sec.section == "__text"
            ]
            live_names: set[str] = set()
            large: dict[str, int] = {}
            seen: set[tuple[int, int]] = set()
            for addr, size, _fidx, name in link_map.symbols:
                if not any(lo <= addr < hi for lo, hi in text_ranges):
                    continue
                stripped = strip_symbol_prefix(name)
                live_names.add(stripped)
                if size <= threshold_bytes or (addr, size) in seen:
                    continue
                seen.add((addr, size))
                key = normalize_function_name(name)
                prev = large.get(key)
                if prev is None or size > prev:
                    large[key] = size
            return large, live_names
        sym_pair = (
            (unstripped_data, unstripped_path)
            if unstripped_data is not None and unstripped_path is not None
            else (object_data, object_path)
        )
        if sym_pair[0] is not None and sym_pair[1] is not None:
            secs = parse_macho_sections(sym_pair[0], sym_pair[1])
            large = {}
            seen = set()
            for sec, addr, size, name in parse_macho_symtab_symbols(sym_pair[0], secs, sym_pair[1]):
                if sec.segment != "__TEXT" or sec.section != "__text":
                    continue
                if size <= threshold_bytes or (addr, size) in seen:
                    continue
                seen.add((addr, size))
                key = normalize_function_name(name)
                prev = large.get(key)
                if prev is None or size > prev:
                    large[key] = size
            return large, None
        return {}, None

    # ELF: use `nm --print-size --defined-only` (prefer unstripped binary, else binary if unsym-stripped, else object).
    target_path: Path | None = None
    if unstripped_path is not None and unstripped_data is not None and parse_elf64(unstripped_data, unstripped_path)[2]:
        target_path = unstripped_path
    elif parse_elf64(binary_data, binary_path)[2]:
        target_path = binary_path
    elif object_path is not None:
        target_path = object_path
    if target_path is None or nm_tool is None:
        return {}, None
    text = _run_nm(nm_tool, target_path, extra_args=("--print-size", "--defined-only"))
    sizes = parse_nm_size_functions(text)
    return {k: v for k, v in sizes.items() if v > threshold_bytes}, None


def _parse_arm64_imm(token: str) -> int:
    return int(token, 16) if token.startswith(("0x", "0X")) else int(token, 10)


def _strip_asm_comment(text: str) -> str:
    semi = text.find(";")
    if semi != -1:
        text = text[:semi]
    slashes = text.find("//")
    if slashes != -1:
        text = text[:slashes]
    return text.strip()


def parse_arm64_objdump_frames(
    lines: Iterable[str],
    *,
    live_stripped_names: set[str] | None = None,
) -> dict[str, int]:
    """Stream `llvm-objdump -d --no-show-raw-insn` lines and measure AArch64 prologue frames."""
    frames: dict[str, int] = {}
    cur_raw: str | None = None
    count = 0
    done = True
    total = 0
    regs: dict[str, int] = {}
    used_prolog_bl = False

    def flush() -> None:
        if cur_raw is not None and total > 0:
            key = normalize_function_name(cur_raw)
            prev = frames.get(key)
            if prev is None or total > prev:
                frames[key] = total

    for line in lines:
        if line.endswith(">:\n") or line.endswith(">:"):
            flush()
            lt = line.find("<")
            end = -3 if line.endswith(">:\n") else -2
            raw_name = line[lt + 1 : end] if lt != -1 else None
            stripped = strip_symbol_prefix(raw_name) if raw_name else None
            if raw_name and stripped and (
                live_stripped_names is None or stripped in live_stripped_names
            ):
                cur_raw = raw_name
                done = False
            else:
                cur_raw = None
                done = True
            count = 0
            total = 0
            regs = {}
            used_prolog_bl = False
            continue
        if done or count >= MAX_PROLOGUE_INSNS:
            continue
        tab = line.find("\t")
        if tab == -1:
            continue
        raw_body = line[tab + 1 :].strip()
        if not raw_body:
            continue
        body = _strip_asm_comment(raw_body)
        if not body:
            continue
        count += 1

        match = _ARM64_SUB_IMM_RE.match(body)
        if match is not None:
            imm = _parse_arm64_imm(match.group(1))
            if match.group(2) is not None:
                imm <<= _parse_arm64_imm(match.group(2))
            total += imm
            continue

        match = _ARM64_PRE_IDX_RE.match(body)
        if match is not None:
            total += _parse_arm64_imm(match.group(1))
            continue

        match = _ARM64_MOV_RE.match(body)
        if match is not None:
            op, reg, val_s, sh_s = match.groups()
            rnum = reg[1:]
            val = _parse_arm64_imm(val_s)
            sh = _parse_arm64_imm(sh_s) if sh_s is not None else 0
            if op in ("mov", "movz"):
                regs[rnum] = val << sh
            elif op == "movk" and rnum in regs:
                regs[rnum] = (regs[rnum] & ~(0xFFFF << sh)) | (val << sh)
            elif op == "movn":
                mask = (1 << 64) - 1 if reg[0] == "x" else (1 << 32) - 1
                regs[rnum] = (~(val << sh)) & mask
            continue

        match = _ARM64_SUB_REG_RE.match(body)
        if match is not None:
            rnum = match.group(1)[1:]
            if rnum in regs:
                sh = _parse_arm64_imm(match.group(2)) if match.group(2) is not None else 0
                total += regs[rnum] << sh
            continue

        op = body.split(None, 1)[0]
        if op == "bl":
            # `-homogeneous-prolog-epilog` emits `bl OUTLINED_FUNCTION_PROLOG_*` before `sub sp`.
            if (
                "OUTLINED_FUNCTION_PROLOG" in raw_body
                or "chkstk" in raw_body
                or (count <= 4 and not used_prolog_bl)
            ):
                used_prolog_bl = True
                continue
            done = True
            continue
        if op in _ARM64_STOP_OPS or op.startswith("b."):
            done = True
            continue

        if op not in _ARM64_STORE_OPS:
            dst = _ARM64_DST_REG_RE.match(body)
            if dst is not None:
                regs.pop(dst.group(1)[1:], None)

    flush()
    return frames


def _decode_arm64_prologue_bytes(buf: bytes, fo_start: int, n_insns: int) -> int:
    """Decode up to `n_insns` little-endian AArch64 prologue instructions for stack bytes."""
    total = 0
    regs: dict[int, int] = {}
    used_prolog_bl = False
    for i in range(n_insns):
        off = fo_start + i * 4
        if off + 4 > len(buf):
            break
        insn = struct.unpack_from("<I", buf, off)[0]
        # SUB (immediate) 64-bit: sp, sp, #imm[, lsl #12]
        if (insn & 0xFF800000) == 0xD1000000:
            if ((insn >> 5) & 0x1F) == 31 and (insn & 0x1F) == 31:
                sh = (insn >> 22) & 1
                imm12 = (insn >> 10) & 0xFFF
                total += imm12 << (12 if sh else 0)
                continue
        # STP pre-index (integer)
        if (insn & 0x3FC00000) == 0x29800000:
            if ((insn >> 5) & 0x1F) == 31:
                imm7 = (insn >> 15) & 0x7F
                if imm7 & 0x40:
                    imm7 -= 0x80
                scale = 2 + ((insn >> 31) & 1)
                if imm7 < 0:
                    total += -(imm7 << scale)
                continue
        # STP pre-index (SIMD/FP)
        if (insn & 0x3FC00000) == 0x2D800000:
            if ((insn >> 5) & 0x1F) == 31:
                imm7 = (insn >> 15) & 0x7F
                if imm7 & 0x40:
                    imm7 -= 0x80
                scale = 2 + ((insn >> 30) & 3)
                if imm7 < 0:
                    total += -(imm7 << scale)
                continue
        # STR pre-index (integer or SIMD/FP)
        if (insn & 0x3BE00C00) == 0x38000C00:
            if ((insn >> 5) & 0x1F) == 31:
                imm9 = (insn >> 12) & 0x1FF
                if imm9 & 0x100:
                    imm9 -= 0x200
                if imm9 < 0:
                    total += -imm9
                continue
        # MOVZ / MOVK / MOVN
        if (insn & 0x7F800000) == 0x52800000:
            regs[insn & 0x1F] = ((insn >> 5) & 0xFFFF) << (((insn >> 21) & 3) * 16)
            continue
        if (insn & 0x7F800000) == 0x72800000:
            rd = insn & 0x1F
            if rd in regs:
                sh = ((insn >> 21) & 3) * 16
                regs[rd] = (regs[rd] & ~(0xFFFF << sh)) | (((insn >> 5) & 0xFFFF) << sh)
            continue
        if (insn & 0x7F800000) == 0x12800000:
            rd = insn & 0x1F
            mask = (1 << 64) - 1 if (insn >> 31) & 1 else (1 << 32) - 1
            regs[rd] = (~(((insn >> 5) & 0xFFFF) << (((insn >> 21) & 3) * 16))) & mask
            continue
        # SUB (extended register) 64-bit: sp, sp, xM[, ext #imm3]
        if (insn & 0xFFE00000) == 0xCB200000:
            if ((insn >> 5) & 0x1F) == 31 and (insn & 0x1F) == 31:
                rm = (insn >> 16) & 0x1F
                if rm in regs:
                    total += regs[rm] << ((insn >> 10) & 7)
                continue
        op26 = (insn >> 26) & 0x3F
        if op26 == 0x25:  # BL
            if i < 4 and not used_prolog_bl:
                used_prolog_bl = True
                continue
            break
        if op26 in (0x05, 0x15, 0x35, 0x14, 0x34, 0x16, 0x36, 0x17, 0x37):
            break
        if (insn & 0xFF000010) == 0x54000000:  # B.cond
            break
        if (insn & 0xFE000000) == 0xD6000000:  # BR / BLR / RET
            break
    return total


def decode_arm64_macho_frames(
    data: bytes,
    source: Path,
    link_map: LinkMapData,
) -> dict[str, int]:
    """Measure AArch64 prologue stack frames directly from a linked Mach-O + link map."""
    text_secs = [
        sec
        for sec in parse_macho_sections(data, source)
        if sec.segment == "__TEXT" and sec.section == "__text" and not sec.is_zerofill
    ]
    frames: dict[str, int] = {}
    for addr, size, _fidx, name in link_map.symbols:
        if size < 4:
            continue
        sec = _find_section_for_addr(text_secs, addr)
        if sec is None:
            continue
        fo = sec.fileoff + (addr - sec.addr)
        n_insns = min(MAX_PROLOGUE_INSNS, size // 4)
        fb = _decode_arm64_prologue_bytes(data, fo, n_insns)
        if fb > 0:
            key = normalize_function_name(name)
            prev = frames.get(key)
            if prev is None or fb > prev:
                frames[key] = fb
    return frames


def _stream_objdump_lines(stream: Any) -> Iterator[str]:
    for raw in stream:
        yield raw.decode("utf-8", "replace")


def run_objdump_arm64_frames(
    objdump_tool: str,
    path: Path,
    *,
    live_stripped_names: set[str] | None = None,
) -> dict[str, int]:
    """Run `llvm-objdump -d --no-show-raw-insn` via `child_process.started` and stream lines."""
    try:
        resolved = path.resolve(strict=True)
    except OSError as error:
        raise ArtifactError(f"failed to resolve {path}: {error}") from None
    argv = [objdump_tool, "-d", "--no-show-raw-insn", str(resolved)]
    deadline = time.monotonic() + OBJDUMP_TIMEOUT_S
    try:
        with child_process.started(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ) as child:
            get_stderr = child.collect("stderr")
            stdout_stream = child.stream("stdout", OBJDUMP_TIMEOUT_S)
            frames = parse_arm64_objdump_frames(
                _stream_objdump_lines(stdout_stream),
                live_stripped_names=live_stripped_names,
            )
            remaining = max(0.1, deadline - time.monotonic())
            if not child.wait(remaining):
                raise ArtifactError(
                    f"{objdump_tool} timed out after {OBJDUMP_TIMEOUT_S:g} s on {path}"
                )
            child.finish()
            err_bytes = get_stderr()
            proc = child.process
            rc = proc.returncode if proc is not None else 1
    except TimeoutError:
        raise ArtifactError(
            f"{objdump_tool} timed out after {OBJDUMP_TIMEOUT_S:g} s on {path}"
        ) from None
    except OSError as error:
        raise ArtifactError(f"failed to run {objdump_tool}: {error}") from None
    if rc != 0:
        detail = (
            err_bytes.decode("utf-8", "replace").strip()
            if isinstance(err_bytes, (bytes, bytearray))
            else str(err_bytes).strip()
        )
        suffix = f": {detail}" if detail else ""
        raise ArtifactError(f"{objdump_tool} failed on {path} (exit {rc}){suffix}")
    return frames


def inspect_arm64_stack_frames(
    fmt: str,
    *,
    binary_data: bytes,
    binary_path: Path,
    unstripped_data: bytes | None,
    unstripped_path: Path | None,
    object_path: Path | None,
    link_map: LinkMapData | None,
    live_stripped_names: set[str] | None,
    threshold_bytes: int,
    llvm_bin: Path | None = None,
) -> dict[str, int]:
    if fmt == "macho":
        # Apple `ld` strips linker-private `l_` labels from linked Mach-O `nlist_64`
        # even before `strip`, so prefer `--object` (filtered to live link-map symbols)
        # when using `llvm-objdump`, or decode directly from the linked binary + link map.
        if object_path is not None:
            objdump_tool = find_objdump_tool(llvm_bin=llvm_bin)
            frames = run_objdump_arm64_frames(
                objdump_tool,
                object_path,
                live_stripped_names=live_stripped_names,
            )
            return {k: v for k, v in frames.items() if v > threshold_bytes}
        if link_map is not None:
            img_data = unstripped_data if unstripped_data is not None else binary_data
            img_path = unstripped_path if unstripped_path is not None else binary_path
            frames = decode_arm64_macho_frames(img_data, img_path, link_map)
            return {k: v for k, v in frames.items() if v > threshold_bytes}
        if unstripped_path is not None:
            objdump_tool = find_objdump_tool(llvm_bin=llvm_bin)
            frames = run_objdump_arm64_frames(objdump_tool, unstripped_path)
            return {k: v for k, v in frames.items() if v > threshold_bytes}
        return {}

    # ELF: prefer unstripped binary when it holds `.symtab`, else object.
    dis_path: Path | None = None
    if unstripped_path is not None and unstripped_data is not None and parse_elf64(unstripped_data, unstripped_path)[2]:
        dis_path = unstripped_path
    elif object_path is not None:
        dis_path = object_path
    elif unstripped_path is not None:
        dis_path = unstripped_path
    if dis_path is None:
        return {}
    objdump_tool = find_objdump_tool(llvm_bin=llvm_bin)
    frames = run_objdump_arm64_frames(objdump_tool, dis_path)
    return {k: v for k, v in frames.items() if v > threshold_bytes}


def _extract_balanced_generic_stem(name: str, kind: str) -> str | None:
    """Extract `<kind>.<Ctor>(...)` using balanced parentheses, ignoring nested occurrences."""
    stripped = name[4:] if name.startswith("std.") else name
    prefix = f"{kind}."
    if not stripped.startswith(prefix):
        return None
    rest = stripped[len(prefix) :]
    if _CONTAINER_HEAD_RE.match(rest) is None:
        return None
    open_idx = rest.find("(")
    depth = 0
    for i in range(open_idx, len(rest)):
        ch = rest[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return f"{prefix}{rest[: i + 1]}"
    return None


def count_monomorphizations(defined_stripped_names: Iterable[str]) -> dict[str, int]:
    """Count distinct generic type instantiations for tracked stdlib families."""
    sets: dict[str, set[str]] = {kind: set() for kind in MONOMORPH_KINDS}
    for name in defined_stripped_names:
        base = _COLD_SPLIT_RE.sub("", name)
        for kind in MONOMORPH_CONTAINER_KINDS:
            stem = _extract_balanced_generic_stem(base, kind)
            if stem is not None:
                sets[kind].add(stem)
                break
        else:
            if _JSON_WRITE_RE.match(base) is not None:
                sets["json.Stringify.write"].add(base)
            elif _THREAD_SPAWN_RE.match(base) is not None:
                sets["Thread.spawn"].add(base)
    return {kind: len(sets[kind]) for kind in sorted(sets)}


def count_simple_panic_messages(binary_data: bytes) -> tuple[int, list[str]]:
    present = 0
    missing: list[str] = []
    for msg in SIMPLE_PANIC_MESSAGES:
        if msg in binary_data:
            present += 1
        else:
            missing.append(msg.decode("ascii"))
    return present, missing


def _has_get_task_allow(binary_path: Path, env: Mapping[str, str]) -> bool:
    codesign = shutil.which("codesign")
    if not codesign:
        return False
    res = _run_cmd(
        [codesign, "-d", "--entitlements", "-", str(binary_path)],
        timeout_s=CODESIGN_TIMEOUT_S,
        env=env,
        label="codesign",
    )
    combined = f"{res.stdout or ''}\n{res.stderr or ''}"
    return "com.apple.security.get-task-allow" in combined


def _prepare_debug_binary(
    unstripped_binary: Path,
    debug_dir: Path,
    env: Mapping[str, str],
) -> Path:
    if _has_get_task_allow(unstripped_binary, env):
        return unstripped_binary
    codesign = find_codesign()
    debug_dir.mkdir(parents=True, exist_ok=True)
    copy_path = debug_dir / "fx-debug"
    if copy_path.exists():
        copy_path.unlink()
    shutil.copy2(unstripped_binary, copy_path)
    copy_path.chmod(copy_path.stat().st_mode | stat.S_IXUSR)
    plist_path = debug_dir / "get-task-allow.plist"
    plist_path.write_text(GET_TASK_ALLOW_PLIST, encoding="utf-8")
    res = _run_cmd(
        [
            codesign,
            "--force",
            "--sign",
            "-",
            "--entitlements",
            str(plist_path),
            str(copy_path),
        ],
        timeout_s=CODESIGN_TIMEOUT_S,
        env=env,
        label="codesign",
    )
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()
        raise ArtifactError(f"codesign failed on {copy_path} (exit {res.returncode}): {detail}")
    return copy_path


def _rmtree_writable(path: Path) -> None:
    if not path.exists():
        return
    for root, dirs, files in os.walk(path, topdown=False):
        root_path = Path(root)
        for name in files:
            target = root_path / name
            try:
                target.chmod(0o600)
            except OSError:
                pass
        for name in dirs:
            target = root_path / name
            try:
                target.chmod(0o700)
            except OSError:
                pass
    shutil.rmtree(path)


def parse_lldb_inflate_output(
    output: str,
    expected_symbols: Sequence[str],
) -> tuple[int | None, dict[str, int], list[str]]:
    """Parse `lldb -b` stdout/stderr for process exit status and breakpoint resolution/hits."""
    exit_matches = _LLDB_EXIT_RE.findall(output)
    exit_status = int(exit_matches[-1]) if exit_matches else None
    marker = "(lldb) breakpoint list"
    idx = output.rfind(marker)
    bp_section = output[idx:] if idx != -1 else output
    hits: dict[str, int] = {}
    resolved_map: dict[str, int] = {}
    for line in bp_section.splitlines():
        match = _LLDB_BP_RE.match(line)
        if match is None:
            continue
        name = match.group(2)
        locations = int(match.group(3))
        resolved = int(match.group(4)) if match.group(4) is not None else 0
        hit_count = int(match.group(5))
        resolved_map[name] = resolved if locations > 0 else 0
        hits[name] = hit_count
    unresolved = [sym for sym in expected_symbols if resolved_map.get(sym, 0) < 1]
    return exit_status, hits, unresolved


def run_startup_inflate_check(
    unstripped_binary: Path,
    work_dir: Path,
    *,
    chunks: int | None,
    nm_tool: str | None,
    require_ccr: bool,
    llvm_bin: Path | None = None,
) -> tuple[dict[str, dict[str, Any]], list[Violation]]:
    if sys.platform != "darwin":
        raise ArtifactError("--check-startup-inflate is only supported on macOS (lldb)")
    lldb_tool = find_lldb()
    env = _scratch_env(work_dir)
    if chunks is None:
        tool = nm_tool or find_nm_tool(llvm_bin=llvm_bin)
        entries = cfs.parse_nm_output(_run_nm(tool, unstripped_binary))
        indices = sorted(
            int(match.group(1))
            for entry in entries
            if entry.symbol_type in cfs.DEFINED_SYMBOL_TYPES
            and (match := _ENSURE_COLD_RODATA_RE.match(strip_symbol_prefix(entry.name))) is not None
        )
        chunks = (indices[-1] + 1) if indices else 0
    if require_ccr and chunks < 1:
        raise ArtifactError(
            "no pgso.ensure_cold_rodata.* symbols or chunk count found for --check-startup-inflate"
        )
    symbols = [
        "__pgso_inflate_once",
        "__pgso_inflate_once_ro",
        *(f"pgso.ensure_cold_rodata.{i}" for i in range(chunks)),
    ]

    debug_dir = work_dir / "inflate-debug"
    debug_bin = _prepare_debug_binary(unstripped_binary, debug_dir, env)

    fixture_dir = work_dir / "inflate-fixture"
    _rmtree_writable(fixture_dir)
    home_dir = fixture_dir / "home"
    ws_dir = fixture_dir / "ws"
    home_dir.mkdir(parents=True, exist_ok=True)
    ws_dir.mkdir(parents=True, exist_ok=True)
    fixture_script = REPO_ROOT / "benchmarks" / "session_list_fixture.py"
    _require_file(fixture_script, "session_list_fixture.py")
    fix_res = _run_cmd(
        [
            sys.executable,
            "-B",
            str(fixture_script),
            "--home",
            str(home_dir),
            "--workspace",
            str(ws_dir),
            "--sessions",
            str(INFLATE_FIXTURE_SESSIONS),
            "--log-size",
            str(INFLATE_FIXTURE_LOG_BYTES),
        ],
        timeout_s=FIXTURE_TIMEOUT_S,
        env=env,
        label="session_list_fixture.py",
    )
    if fix_res.returncode != 0:
        detail = (fix_res.stderr or fix_res.stdout or "").strip()
        raise ArtifactError(
            f"session_list_fixture.py failed (exit {fix_res.returncode}): {detail}"
        )

    debug_dir.mkdir(parents=True, exist_ok=True)
    cmds_lines: list[str] = []
    for idx, sym in enumerate(symbols, start=1):
        cmds_lines.append(f"breakpoint set -n {sym}")
        cmds_lines.append(f"breakpoint command add {idx}")
        cmds_lines.append("bt 6")
        cmds_lines.append("continue")
        cmds_lines.append("DONE")
    cmds_path = debug_dir / "lldb_cmds.txt"
    cmds_path.write_text("\n".join(cmds_lines) + "\n", encoding="utf-8")

    # Create a dedicated existing FX_HOME directory for `status` so `openFromHome`
    # and `native_secret_store` paths (which only run when `~/.fx` exists) are exercised.
    inflate_home_dir = work_dir / "inflate-home"
    _rmtree_writable(inflate_home_dir)
    inflate_fx_home = inflate_home_dir / ".fx"
    inflate_fx_home.mkdir(parents=True, mode=0o700, exist_ok=True)
    inflate_fx_home.chmod(0o700)

    results: dict[str, dict[str, Any]] = {}
    violations: list[Violation] = []
    for label, cmd_args, extra_env in STARTUP_INFLATE_COMMANDS:
        cmd_env = dict(extra_env)
        if label == "status":
            cmd_env["FX_HOME"] = str(inflate_fx_home)
        run_env = dict(env)
        run_env["HOME"] = str(home_dir)
        run_env.pop("FX_HOME", None)
        run_env.pop("FX_BENCH", None)
        run_env.update(cmd_env)
        lldb_argv = [lldb_tool, "-b", "--no-lldbinit", "-s", str(cmds_path)]
        for k, v in cmd_env.items():
            lldb_argv.extend(["-o", f"settings set target.env-vars {k}={v}"])
        run_line = "run" if not cmd_args else "run " + " ".join(cmd_args)
        lldb_argv.extend(["-o", run_line, "-o", "breakpoint list", str(debug_bin)])
        res = _run_cmd(
            lldb_argv,
            timeout_s=LLDB_TIMEOUT_S,
            cwd=ws_dir,
            env=run_env,
            label=f"lldb ({label})",
        )
        combined = f"{res.stdout or ''}\n{res.stderr or ''}"
        exit_status, hits, unresolved = parse_lldb_inflate_output(combined, symbols)
        nonzero_hits = {sym: cnt for sym, cnt in sorted(hits.items()) if cnt > 0}
        results[label] = {
            "lldb_returncode": res.returncode,
            "exit_status": exit_status,
            "bp_count": len(symbols),
            "unresolved": unresolved,
            "hits": nonzero_hits,
        }
        if res.returncode != 0:
            violations.append(
                Violation("startup_inflate", f"{label}: lldb exited with code {res.returncode}")
            )
        if exit_status != 0:
            violations.append(
                Violation(
                    "startup_inflate",
                    f"{label}: process exited with status {exit_status!r} (expected 0)",
                )
            )
        if unresolved:
            violations.append(
                Violation(
                    "startup_inflate",
                    f"{label}: unresolved breakpoints ({len(unresolved)}): {', '.join(unresolved)}",
                )
            )
        if nonzero_hits:
            detail = ", ".join(f"{sym}={cnt}" for sym, cnt in nonzero_hits.items())
            violations.append(
                Violation("startup_inflate", f"{label}: startup cold-rodata inflate hits: {detail}")
            )
    return results, violations


def _resolve_unstripped_binary(
    unstripped_binary: Path | None,
    work_dir: Path | None,
) -> Path | None:
    if unstripped_binary is not None:
        return _require_file(unstripped_binary, "unstripped binary")
    if work_dir is not None:
        candidate = work_dir / "fx.pre-strip"
        if candidate.is_file():
            return candidate
    return None


def read_baseline(path: Path) -> dict[str, dict[str, Any]]:
    try:
        raw = json.loads(
            path.read_text(encoding="utf-8"),
            parse_constant=_reject_json_constant,
            parse_float=_parse_finite_float,
        )
    except (OSError, ValueError, RecursionError) as error:
        raise ArtifactError(f"cannot read baseline {path}: {error}") from None
    if not isinstance(raw, dict):
        raise ArtifactError(f"baseline {path} must be a JSON object keyed by target")
    out: dict[str, dict[str, Any]] = {}
    for target, entry in raw.items():
        if not isinstance(target, str) or not isinstance(entry, dict):
            raise ArtifactError(f"baseline {path} entry for {target!r} must be an object")
        out[target] = entry
    return out


def target_in_baseline(target: str, baseline_path: Path = DEFAULT_BASELINE) -> bool:
    if not baseline_path.is_file():
        return False
    try:
        data = read_baseline(baseline_path)
    except ArtifactError:
        return False
    return target in data


def write_baseline(path: Path, data: Mapping[str, Mapping[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


_CEILING_SCALAR_KEYS: tuple[str, ...] = (
    "max_binary_bytes",
    "max_hot_pct",
    "max_rodata_excluded_explicit",
    "max_writable_data_bytes",
    "zero_blob_min_bytes",
    "zero_blob_min_ratio",
    "large_function_threshold_bytes",
    "large_stack_frame_threshold_bytes",
)
_OPTIONAL_CEILING_SCALAR_KEYS: tuple[str, ...] = ("plain_max_binary_bytes",)
_FLOOR_SCALAR_KEYS: tuple[str, ...] = ("min_simple_panic",)
_OPTIONAL_FLOOR_SCALAR_KEYS: tuple[str, ...] = ("plain_min_simple_panic",)
_SHRINKING_MAP_KEYS: tuple[str, ...] = (
    "allowed_zero_blobs",
    "large_functions",
    "large_stack_frames",
)
_REQUIRED_MAP_KEYS: tuple[str, ...] = ("monomorphization_max",)


def compare_baselines(
    old_data: Mapping[str, Mapping[str, Any]],
    new_data: Mapping[str, Mapping[str, Any]],
) -> list[str]:
    """Return violations if `new_data` loosens any limit/allowlist or drops a target."""
    problems: list[str] = []
    for target in sorted(old_data):
        if target not in new_data:
            problems.append(f"target removed from baseline: {target}")
            continue
        old_entry = old_data[target]
        new_entry = new_data[target]
        problems.extend(compare_baseline_entries(target, old_entry, new_entry))
    return problems


def compare_baseline_entries(
    target: str,
    old_entry: Mapping[str, Any],
    new_entry: Mapping[str, Any],
) -> list[str]:
    problems: list[str] = []
    for key in _CEILING_SCALAR_KEYS + _OPTIONAL_CEILING_SCALAR_KEYS:
        if key not in old_entry:
            continue
        if key not in new_entry:
            problems.append(f"{target}.{key}: removed (was {old_entry[key]})")
            continue
        ov, nv = old_entry[key], new_entry[key]
        if not (_is_number(ov) and _is_number(nv)):
            problems.append(f"{target}.{key}: expected numeric cap (old={ov!r}, new={nv!r})")
        elif nv > ov:
            problems.append(f"{target}.{key}: increased from {ov} to {nv}")

    for key in _FLOOR_SCALAR_KEYS + _OPTIONAL_FLOOR_SCALAR_KEYS:
        if key not in old_entry:
            continue
        if key not in new_entry:
            problems.append(f"{target}.{key}: removed (was {old_entry[key]})")
            continue
        ov, nv = old_entry[key], new_entry[key]
        if not (_is_number(ov) and _is_number(nv)):
            problems.append(f"{target}.{key}: expected numeric floor (old={ov!r}, new={nv!r})")
        elif nv < ov:
            problems.append(f"{target}.{key}: decreased from {ov} to {nv}")

    if "require_compress_cold_rodata" in old_entry:
        ov = old_entry["require_compress_cold_rodata"]
        if "require_compress_cold_rodata" not in new_entry:
            problems.append(f"{target}.require_compress_cold_rodata: removed (was {ov!r})")
        elif ov is True and new_entry["require_compress_cold_rodata"] is not True:
            problems.append(
                f"{target}.require_compress_cold_rodata: weakened from True to "
                f"{new_entry['require_compress_cold_rodata']!r}"
            )

    if "allowed_zero_hot_rules" in old_entry:
        ov = old_entry["allowed_zero_hot_rules"]
        if "allowed_zero_hot_rules" not in new_entry:
            problems.append(f"{target}.allowed_zero_hot_rules: removed")
        else:
            nv = new_entry["allowed_zero_hot_rules"]
            if not (isinstance(ov, list) and isinstance(nv, list)):
                problems.append(f"{target}.allowed_zero_hot_rules: expected list")
            else:
                added = sorted(set(nv) - set(ov))
                if added:
                    problems.append(
                        f"{target}.allowed_zero_hot_rules: added entries {added}"
                    )

    for key in _SHRINKING_MAP_KEYS:
        if key not in old_entry:
            continue
        if key not in new_entry:
            problems.append(f"{target}.{key}: removed")
            continue
        om, nm = old_entry[key], new_entry[key]
        if not (isinstance(om, Mapping) and isinstance(nm, Mapping)):
            problems.append(f"{target}.{key}: expected mapping")
            continue
        for name in sorted(nm):
            nv = nm[name]
            if not _is_number(nv):
                problems.append(f"{target}.{key}[{name!r}]: non-numeric value {nv!r}")
                continue
            if name not in om:
                problems.append(f"{target}.{key}: added entry {name!r} ({nv})")
            elif not _is_number(om[name]) or nv > om[name]:
                problems.append(
                    f"{target}.{key}[{name!r}]: increased from {om[name]} to {nv}"
                )

    for key in _REQUIRED_MAP_KEYS:
        if key not in old_entry:
            continue
        if key not in new_entry:
            problems.append(f"{target}.{key}: removed")
            continue
        om, nm = old_entry[key], new_entry[key]
        if not (isinstance(om, Mapping) and isinstance(nm, Mapping)):
            problems.append(f"{target}.{key}: expected mapping")
            continue
        for name in sorted(om):
            if name not in nm:
                problems.append(f"{target}.{key}: removed key {name!r} (was {om[name]})")
        for name in sorted(nm):
            nv = nm[name]
            if not _is_number(nv):
                problems.append(f"{target}.{key}[{name!r}]: non-numeric value {nv!r}")
            elif name in om and (not _is_number(om[name]) or nv > om[name]):
                problems.append(
                    f"{target}.{key}[{name!r}]: increased from {om[name]} to {nv}"
                )

    return problems


def _extract_summary_fields(summary: Mapping[str, Any]) -> tuple[
    float | None,
    tuple[str, ...] | None,
    bool,
    int | None,
    int | None,
    int | None,
    int | None,
]:
    ann = summary.get("annotation")
    hot_pct: float | None = None
    zero_hot: tuple[str, ...] | None = None
    if isinstance(ann, Mapping):
        raw_pct = ann.get("hot_pct")
        if _is_number(raw_pct):
            try:
                hot_pct = float(raw_pct)
            except OverflowError:
                raise ArtifactError("summary annotation.hot_pct overflows float") from None
        hits = ann.get("hot_prefix_hits")
        if isinstance(hits, Mapping):
            zero_hot = tuple(sorted(str(r) for r, c in hits.items() if c == 0))

    has_ccr = False
    ccr_skipped: int | None = None
    ccr_excluded: int | None = None
    ccr_chunks: int | None = None
    passes = summary.get("data_size_passes")
    if isinstance(passes, list):
        for rec in passes:
            if isinstance(rec, Mapping) and rec.get("name") == "compress-cold-rodata":
                has_ccr = True
                ps = rec.get("summary")
                if isinstance(ps, Mapping):
                    if _is_int(ps.get("skipped_sink_auto_reachable")):
                        ccr_skipped = int(ps["skipped_sink_auto_reachable"])
                    if _is_int(ps.get("excluded_explicit")):
                        ccr_excluded = int(ps["excluded_explicit"])
                    if _is_int(ps.get("chunks")):
                        ccr_chunks = int(ps["chunks"])
                break

    sizes = summary.get("sizes_bytes")
    out_bin: int | None = None
    if isinstance(sizes, Mapping) and _is_int(sizes.get("output_binary")):
        out_bin = int(sizes["output_binary"])

    return hot_pct, zero_hot, has_ccr, ccr_skipped, ccr_excluded, ccr_chunks, out_bin


def measure(
    *,
    target: str,
    binary: Path,
    object_path: Path | None = None,
    summary_path: Path | None = None,
    link_map_path: Path | None = None,
    unstripped_binary: Path | None = None,
    mode: str = DEFAULT_MODE,
    zero_blob_min_bytes: int = DEFAULT_ZERO_BLOB_MIN_BYTES,
    zero_blob_min_ratio: float = DEFAULT_ZERO_BLOB_MIN_RATIO,
    large_function_threshold_bytes: int = DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES,
    large_stack_frame_threshold_bytes: int = DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES,
    check_startup_inflate: bool = False,
    work_dir: Path | None = None,
    require_ccr: bool = True,
    llvm_bin: Path | None = None,
) -> tuple[MeasuredArtifact, list[Violation]]:
    if mode not in MODES:
        raise ArtifactError(f"unsupported --mode {mode!r} (expected {', '.join(MODES)})")
    if check_startup_inflate:
        if mode == "plain":
            raise ArtifactError("--check-startup-inflate is only valid with --mode split-opt")
        if work_dir is None:
            raise ArtifactError("--work-dir is required when --check-startup-inflate is set")
    validated_work = validate_work_dir(work_dir) if work_dir is not None else None

    timings: dict[str, float] = {}
    t_total = time.perf_counter()

    bin_path = _require_file(binary, "binary")
    try:
        binary_data = bin_path.read_bytes()
    except OSError as error:
        raise ArtifactError(f"failed to read binary {bin_path}: {error}") from None
    binary_bytes = len(binary_data)
    fmt = detect_binary_format(binary_data, bin_path)

    obj_path = _require_file(object_path, "object") if object_path is not None else None
    object_data: bytes | None = None
    if obj_path is not None:
        try:
            object_data = obj_path.read_bytes()
        except OSError as error:
            raise ArtifactError(f"failed to read object {obj_path}: {error}") from None

    unstripped_path = _resolve_unstripped_binary(unstripped_binary, validated_work)
    unstripped_data: bytes | None = None
    if unstripped_path is not None:
        try:
            unstripped_data = unstripped_path.read_bytes()
        except OSError as error:
            raise ArtifactError(
                f"failed to read unstripped binary {unstripped_path}: {error}"
            ) from None

    if check_startup_inflate and unstripped_path is None:
        raise ArtifactError(
            "--check-startup-inflate requires --unstripped-binary (or <work-dir>/fx.pre-strip)"
        )

    link_map: LinkMapData | None = None
    if link_map_path is not None:
        lm_file = _require_file(link_map_path, "link map")
        t0 = time.perf_counter()
        link_map = parse_macho_link_map(lm_file)
        timings["link_map"] = round(time.perf_counter() - t0, 4)

    hot_pct: float | None = None
    zero_hot: tuple[str, ...] | None = None
    has_ccr: bool | None = None
    ccr_skipped: int | None = None
    ccr_excluded: int | None = None
    ccr_chunks: int | None = None
    summary_out_bin: int | None = None
    if summary_path is not None:
        sum_file = _require_file(summary_path, "summary")
        try:
            summary_obj = json.loads(
                sum_file.read_text(encoding="utf-8"),
                parse_constant=_reject_json_constant,
                parse_float=_parse_finite_float,
            )
        except (OSError, ValueError, RecursionError) as error:
            raise ArtifactError(f"cannot read summary {sum_file}: {error}") from None
        if not isinstance(summary_obj, Mapping):
            raise ArtifactError(f"summary {sum_file} must be a JSON object")
        (
            hot_pct,
            zero_hot,
            has_ccr,
            ccr_skipped,
            ccr_excluded,
            ccr_chunks,
            summary_out_bin,
        ) = _extract_summary_fields(summary_obj)

    # Check 1: Forbidden symbols & markers via scripts.check_forbidden_symbols.
    t0 = time.perf_counter()
    allow_musl_malloc_smp = is_static_musl_target(target)
    use_elf_unstripped = fmt == "elf" and unstripped_path is not None
    needs_nm = obj_path is not None or fmt in ("elf", "macho") or unstripped_path is not None
    nm_tool = find_nm_tool(llvm_bin=llvm_bin) if needs_nm else None
    forbidden_found: set[cfs.Violation] = set()
    forbidden_found.update(cfs.check_binary_markers(binary_data, str(bin_path)))

    defined_stripped: set[str] | None = None
    obj_has_defined: bool | None = None
    if use_elf_unstripped and unstripped_path is not None and nm_tool is not None:
        # On ELF, prefer the post-`--gc-sections`, relocation-resolved unstripped
        # linked binary over raw `ET_REL` `--object` (Zig 0.17.1 `lib/c/math.zig`
        # emits dead `f128` `U` aliases on `aarch64-linux` that `--gc-sections`
        # removes, and `ET_REL` has unapplied relocations).
        unstripped_entries = cfs.parse_nm_output(_run_nm(nm_tool, unstripped_path))
        forbidden_found.update(
            cfs.check_symbols(
                unstripped_entries,
                str(unstripped_path),
                allow_musl_malloc_smp=allow_musl_malloc_smp,
                require_symbols=True,
            )
        )
        defined_stripped = {
            strip_symbol_prefix(entry.name)
            for entry in unstripped_entries
            if entry.symbol_type in cfs.DEFINED_SYMBOL_TYPES
        }
        obj_has_defined = len(defined_stripped) > 0
    else:
        if obj_path is not None and nm_tool is not None:
            obj_entries = cfs.parse_nm_output(_run_nm(nm_tool, obj_path))
            forbidden_found.update(
                cfs.check_symbols(
                    obj_entries,
                    str(obj_path),
                    allow_musl_malloc_smp=allow_musl_malloc_smp,
                    require_symbols=True,
                )
            )
            defined_stripped = {
                strip_symbol_prefix(entry.name)
                for entry in obj_entries
                if entry.symbol_type in cfs.DEFINED_SYMBOL_TYPES
            }
            obj_has_defined = len(defined_stripped) > 0

        if unstripped_path is not None and nm_tool is not None:
            unstripped_entries = cfs.parse_nm_output(_run_nm(nm_tool, unstripped_path))
            forbidden_found.update(
                cfs.check_symbols(
                    unstripped_entries,
                    str(unstripped_path),
                    allow_musl_malloc_smp=allow_musl_malloc_smp,
                    require_symbols=True,
                )
            )
        elif nm_tool is not None:
            # When `--object` was already inspected with `require_symbols=True`, still scan
            # the stripped binary's remaining symbol table (e.g. undefined f128 imports)
            # without rejecting it for having been stripped. Without `--object` or
            # `--unstripped-binary`, require unstripped local symbols on `--binary`.
            bin_entries = cfs.parse_nm_output(_run_nm(nm_tool, bin_path))
            forbidden_found.update(
                cfs.check_symbols(
                    bin_entries,
                    str(bin_path),
                    allow_musl_malloc_smp=allow_musl_malloc_smp,
                    require_symbols=(obj_path is None),
                )
            )

    forbidden_msgs = tuple(
        f"{v.category}: pattern={v.pattern!r} match={v.match!r} "
        f"type={v.symbol_type or '-'} source={v.source}"
        for v in sorted(forbidden_found)
    )
    libcompiler_rt_entries = (
        tuple(find_libcompiler_rt_archives(link_map, str(link_map_path)))
        if link_map is not None
        else ()
    )
    panic_count, panic_missing = count_simple_panic_messages(binary_data)
    timings["forbidden"] = round(time.perf_counter() - t0, 4)

    eff_obj_data = None if use_elf_unstripped else object_data
    eff_obj_path = None if use_elf_unstripped else obj_path

    # Check 3: Zero-filled rodata/data blobs & writable data total.
    t0 = time.perf_counter()
    if fmt == "macho":
        sym_data = unstripped_data if unstripped_data is not None else object_data
        sym_path = unstripped_path if unstripped_path is not None else obj_path
        writable_data_bytes, zero_blobs = inspect_data_sections_macho(
            binary_data,
            bin_path,
            link_map=link_map,
            sym_data=sym_data,
            sym_path=sym_path,
            min_bytes=zero_blob_min_bytes,
            min_ratio=zero_blob_min_ratio,
        )
    else:
        writable_data_bytes, zero_blobs = inspect_data_sections_elf(
            binary_data,
            bin_path,
            unstripped_data=unstripped_data,
            unstripped_path=unstripped_path,
            object_data=eff_obj_data,
            object_path=eff_obj_path,
            min_bytes=zero_blob_min_bytes,
            min_ratio=zero_blob_min_ratio,
        )
    timings["zero_blobs"] = round(time.perf_counter() - t0, 4)

    # Check 4: Per-function code-size ceiling.
    t0 = time.perf_counter()
    large_functions, live_stripped_names = inspect_function_sizes(
        fmt,
        link_map=link_map,
        binary_data=binary_data,
        binary_path=bin_path,
        unstripped_data=unstripped_data,
        unstripped_path=unstripped_path,
        object_data=eff_obj_data,
        object_path=eff_obj_path,
        nm_tool=nm_tool,
        threshold_bytes=large_function_threshold_bytes,
    )
    timings["function_sizes"] = round(time.perf_counter() - t0, 4)

    # Check 5: ARM64 stack-frame ceiling.
    t0 = time.perf_counter()
    large_stack_frames: dict[str, int] = {}
    if target.startswith("aarch64-"):
        large_stack_frames = inspect_arm64_stack_frames(
            fmt,
            binary_data=binary_data,
            binary_path=bin_path,
            unstripped_data=unstripped_data,
            unstripped_path=unstripped_path,
            object_path=eff_obj_path,
            link_map=link_map,
            live_stripped_names=live_stripped_names,
            threshold_bytes=large_stack_frame_threshold_bytes,
            llvm_bin=llvm_bin,
        )
    timings["stack_frames"] = round(time.perf_counter() - t0, 4)

    # Check 6 & 7: Pinned noinline & monomorphization (from --object).
    t0 = time.perf_counter()
    missing_pinned: tuple[str, ...] = ()
    monomorph: dict[str, int] | None = None
    if defined_stripped is not None:
        missing_pinned = tuple(
            sym for sym in PINNED_NOINLINE_SYMBOLS if sym not in defined_stripped
        )
        monomorph = count_monomorphizations(defined_stripped)
    timings["object_symbols"] = round(time.perf_counter() - t0, 4)

    # Check 8: Optional startup inflate check via lldb.
    inflate_results: dict[str, dict[str, Any]] | None = None
    inflate_violations: list[Violation] = []
    if check_startup_inflate and unstripped_path is not None and validated_work is not None:
        t0 = time.perf_counter()
        inflate_results, inflate_violations = run_startup_inflate_check(
            unstripped_path,
            validated_work,
            chunks=ccr_chunks,
            nm_tool=nm_tool,
            require_ccr=require_ccr,
            llvm_bin=llvm_bin,
        )
        timings["startup_inflate"] = round(time.perf_counter() - t0, 4)

    timings["total"] = round(time.perf_counter() - t_total, 4)
    return (
        MeasuredArtifact(
            target=target,
            mode=mode,
            binary_bytes=binary_bytes,
            hot_pct=hot_pct,
            zero_hot_rules=zero_hot,
            has_compress_cold_rodata=has_ccr,
            ccr_skipped_sink_auto_reachable=ccr_skipped,
            ccr_excluded_explicit=ccr_excluded,
            ccr_chunks=ccr_chunks,
            simple_panic_count=panic_count,
            simple_panic_missing=tuple(panic_missing),
            libcompiler_rt_entries=libcompiler_rt_entries,
            writable_data_bytes=writable_data_bytes,
            zero_blobs=dict(sorted(zero_blobs.items())),
            large_functions=dict(sorted(large_functions.items())),
            large_stack_frames=dict(sorted(large_stack_frames.items())),
            missing_pinned_noinline=missing_pinned,
            monomorphization=monomorph,
            forbidden_violations=forbidden_msgs,
            object_has_defined_symbols=obj_has_defined,
            summary_output_binary_bytes=summary_out_bin,
            startup_inflate=inflate_results,
            timings_s=timings,
        ),
        inflate_violations,
    )


def evaluate(
    measured: MeasuredArtifact,
    entry: Mapping[str, Any],
    *,
    has_summary: bool,
    extra_violations: Sequence[Violation] = (),
) -> list[Violation]:
    violations: list[Violation] = list(extra_violations)
    is_split = measured.mode == "split-opt"

    # 1. Forbidden symbols, required symbols, libcompiler_rt.a, simple_panic.
    for msg in measured.forbidden_violations:
        violations.append(Violation("forbidden_symbols", msg))
    for archive in measured.libcompiler_rt_entries:
        violations.append(
            Violation(
                "forbidden_symbols",
                f"link map references static libcompiler_rt.a archive: {archive}",
            )
        )
    min_panic_key = (
        "plain_min_simple_panic"
        if (not is_split and "plain_min_simple_panic" in entry)
        else "min_simple_panic"
    )
    if min_panic_key in entry:
        min_panic = entry[min_panic_key]
        if not _is_int(min_panic) or not (0 <= min_panic <= len(SIMPLE_PANIC_MESSAGES)):
            raise ArtifactError(
                f"baseline {min_panic_key} must be an integer in 0..{len(SIMPLE_PANIC_MESSAGES)}"
            )
        if measured.simple_panic_count < min_panic:
            violations.append(
                Violation(
                    "simple_panic",
                    f"simple_panic strings {measured.simple_panic_count}/"
                    f"{len(SIMPLE_PANIC_MESSAGES)} < required {min_panic} "
                    f"(missing: {', '.join(measured.simple_panic_missing)})",
                )
            )

    # 2. Binary size & summary invariants.
    max_bin_key = "max_binary_bytes" if is_split else "plain_max_binary_bytes"
    if max_bin_key in entry:
        max_bin = entry[max_bin_key]
        if not _is_int(max_bin):
            raise ArtifactError(f"baseline {max_bin_key} must be an integer")
        if measured.binary_bytes > max_bin:
            violations.append(
                Violation(
                    "binary_size",
                    f"binary size {measured.binary_bytes} B > max {max_bin} B "
                    f"(+{measured.binary_bytes - max_bin} B)",
                )
            )

    if has_summary:
        if measured.summary_output_binary_bytes is not None:
            if measured.summary_output_binary_bytes != measured.binary_bytes:
                violations.append(
                    Violation(
                        "summary",
                        f"binary size mismatch: file is {measured.binary_bytes} B "
                        f"but summary.sizes_bytes.output_binary is "
                        f"{measured.summary_output_binary_bytes} B",
                    )
                )
            if is_split and "max_binary_bytes" in entry:
                max_bin = entry["max_binary_bytes"]
                if measured.summary_output_binary_bytes > max_bin:
                    violations.append(
                        Violation(
                            "summary",
                            f"summary.sizes_bytes.output_binary "
                            f"{measured.summary_output_binary_bytes} B > max {max_bin} B",
                        )
                    )
        elif is_split:
            violations.append(
                Violation("summary", "summary.sizes_bytes.output_binary is missing")
            )

        if is_split:
            if "max_hot_pct" in entry:
                max_hot = entry["max_hot_pct"]
                if measured.hot_pct is None:
                    violations.append(Violation("summary", "summary.annotation.hot_pct is missing"))
                elif measured.hot_pct > max_hot:
                    violations.append(
                        Violation(
                            "summary",
                            f"annotation.hot_pct {measured.hot_pct} > max {max_hot}",
                        )
                    )
            if "allowed_zero_hot_rules" in entry:
                allowed_zero = set(entry["allowed_zero_hot_rules"])
                if measured.zero_hot_rules is None:
                    violations.append(
                        Violation("summary", "summary.annotation.hot_prefix_hits is missing")
                    )
                else:
                    unexpected = sorted(set(measured.zero_hot_rules) - allowed_zero)
                    if unexpected:
                        violations.append(
                            Violation(
                                "summary",
                                f"unexpected zero-hit hot rules: {', '.join(unexpected)}",
                            )
                        )
            require_ccr = bool(entry.get("require_compress_cold_rodata", False))
            if require_ccr:
                if not measured.has_compress_cold_rodata:
                    violations.append(
                        Violation(
                            "summary",
                            "compress-cold-rodata entry missing from summary.data_size_passes",
                        )
                    )
                else:
                    if measured.ccr_skipped_sink_auto_reachable != 0:
                        violations.append(
                            Violation(
                                "summary",
                                "compress-cold-rodata.skipped_sink_auto_reachable is "
                                f"{measured.ccr_skipped_sink_auto_reachable!r} (expected 0)",
                            )
                        )
                    if "max_rodata_excluded_explicit" in entry:
                        max_exc = entry["max_rodata_excluded_explicit"]
                        if measured.ccr_excluded_explicit is None:
                            violations.append(
                                Violation(
                                    "summary",
                                    "compress-cold-rodata.excluded_explicit is missing",
                                )
                            )
                        elif measured.ccr_excluded_explicit > max_exc:
                            violations.append(
                                Violation(
                                    "summary",
                                    f"compress-cold-rodata.excluded_explicit "
                                    f"{measured.ccr_excluded_explicit} > max {max_exc}",
                                )
                            )

    # 3. Zero-filled rodata/data blobs & writable data total.
    allowed_blobs = entry.get("allowed_zero_blobs", {})
    for name, (size, ratio, sec_label) in sorted(measured.zero_blobs.items()):
        if name not in allowed_blobs:
            violations.append(
                Violation(
                    "zero_blobs",
                    f"disallowed zero-filled blob {name} in {sec_label}: "
                    f"{size} B (zero_ratio={ratio:.4f})",
                )
            )
        elif size > allowed_blobs[name]:
            violations.append(
                Violation(
                    "zero_blobs",
                    f"zero-filled blob {name} in {sec_label} grew: "
                    f"{size} B > cap {allowed_blobs[name]} B (zero_ratio={ratio:.4f})",
                )
            )
    if "max_writable_data_bytes" in entry:
        max_wd = entry["max_writable_data_bytes"]
        if measured.writable_data_bytes > max_wd:
            violations.append(
                Violation(
                    "writable_data",
                    f"writable data section {measured.writable_data_bytes} B > max {max_wd} B",
                )
            )

    # 4. Large functions.
    fn_threshold = entry.get("large_function_threshold_bytes", DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES)
    allowed_fns = entry.get("large_functions", {})
    for name, size in sorted(measured.large_functions.items()):
        if name not in allowed_fns:
            violations.append(
                Violation(
                    "large_functions",
                    f"function {name} is {size} B (> {fn_threshold} B) and not in large_functions",
                )
            )
        elif size > allowed_fns[name]:
            violations.append(
                Violation(
                    "large_functions",
                    f"function {name} grew: {size} B > cap {allowed_fns[name]} B",
                )
            )

    # 5. Large ARM64 stack frames.
    if measured.target.startswith("aarch64-"):
        sf_threshold = entry.get(
            "large_stack_frame_threshold_bytes", DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES
        )
        allowed_sf = entry.get("large_stack_frames", {})
        for name, frame_bytes in sorted(measured.large_stack_frames.items()):
            if name not in allowed_sf:
                violations.append(
                    Violation(
                        "large_stack_frames",
                        f"function {name} stack frame is {frame_bytes} B "
                        f"(> {sf_threshold} B) and not in large_stack_frames",
                    )
                )
            elif frame_bytes > allowed_sf[name]:
                violations.append(
                    Violation(
                        "large_stack_frames",
                        f"function {name} stack frame grew: "
                        f"{frame_bytes} B > cap {allowed_sf[name]} B",
                    )
                )

    # 6. Pinned noinline symbols.
    for sym in measured.missing_pinned_noinline:
        violations.append(
            Violation("pinned_noinline", f"missing pinned noinline symbol: {sym}")
        )

    # 7. Monomorphization ratchet.
    if measured.monomorphization is not None and "monomorphization_max" in entry:
        mono_max = entry["monomorphization_max"]
        for kind in MONOMORPH_KINDS:
            if kind not in mono_max:
                violations.append(
                    Violation("monomorphization", f"baseline monomorphization_max missing {kind!r}")
                )
                continue
            count = measured.monomorphization.get(kind, 0)
            limit = mono_max[kind]
            if count > limit:
                violations.append(
                    Violation(
                        "monomorphization",
                        f"{kind} instantiations {count} > max {limit} (+{count - limit})",
                    )
                )

    return sorted(violations)


def _initial_rodata_excluded_cap(observed: int) -> int:
    # Rounds up to the next 10 with >= 10 entries of headroom (e.g. 133 -> 150).
    return ((observed + 19) // 10) * 10


def _initial_writable_data_cap(observed: int) -> int:
    if observed <= DEFAULT_MAX_WRITABLE_DATA_BYTES:
        return DEFAULT_MAX_WRITABLE_DATA_BYTES
    return ((observed + 4095) // 4096) * 4096


def build_baseline_entry(
    measured: MeasuredArtifact,
    *,
    existing: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    if measured.monomorphization is None:
        raise ArtifactError(
            "--write/--init requires --object (or ELF --unstripped-binary) to measure "
            "monomorphization counts"
        )
    if measured.hot_pct is None or measured.zero_hot_rules is None:
        raise ArtifactError("--write/--init requires --summary with annotation metrics")
    if measured.has_compress_cold_rodata and measured.ccr_excluded_explicit is None:
        raise ArtifactError("--write/--init requires compress-cold-rodata.excluded_explicit in summary")

    cand_max_bin = measured.binary_bytes + DEFAULT_BINARY_HEADROOM_BYTES
    cand_max_hot = round(measured.hot_pct + DEFAULT_HOT_PCT_HEADROOM, 2)
    cand_max_wd = _initial_writable_data_cap(measured.writable_data_bytes)
    require_ccr = bool(measured.has_compress_cold_rodata)
    cand_max_exc = (
        _initial_rodata_excluded_cap(measured.ccr_excluded_explicit)
        if measured.ccr_excluded_explicit is not None
        else 0
    )

    if existing is not None:
        # Tightening update: keep budgeted headroom caps from increasing when
        # observed values are still within cap, and fail via compare_baseline_entries
        # if any observed value exceeded its existing cap or floor.
        max_bin = (
            min(int(existing["max_binary_bytes"]), cand_max_bin)
            if measured.binary_bytes <= int(existing["max_binary_bytes"])
            else measured.binary_bytes
        )
        max_hot = (
            min(float(existing["max_hot_pct"]), cand_max_hot)
            if measured.hot_pct <= float(existing["max_hot_pct"])
            else measured.hot_pct
        )
        max_wd = (
            min(int(existing["max_writable_data_bytes"]), cand_max_wd)
            if measured.writable_data_bytes <= int(existing["max_writable_data_bytes"])
            else measured.writable_data_bytes
        )
        old_exc = int(existing.get("max_rodata_excluded_explicit", cand_max_exc))
        obs_exc = measured.ccr_excluded_explicit or 0
        max_exc = min(old_exc, cand_max_exc) if obs_exc <= old_exc else obs_exc
        zb_min_bytes = int(existing.get("zero_blob_min_bytes", DEFAULT_ZERO_BLOB_MIN_BYTES))
        zb_min_ratio = float(existing.get("zero_blob_min_ratio", DEFAULT_ZERO_BLOB_MIN_RATIO))
        lf_thresh = int(
            existing.get("large_function_threshold_bytes", DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES)
        )
        lsf_thresh = int(
            existing.get(
                "large_stack_frame_threshold_bytes", DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES
            )
        )
    else:
        max_bin = cand_max_bin
        max_hot = cand_max_hot
        max_wd = cand_max_wd
        max_exc = cand_max_exc
        zb_min_bytes = DEFAULT_ZERO_BLOB_MIN_BYTES
        zb_min_ratio = DEFAULT_ZERO_BLOB_MIN_RATIO
        lf_thresh = DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES
        lsf_thresh = DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES

    return {
        "max_binary_bytes": max_bin,
        "max_hot_pct": max_hot,
        "allowed_zero_hot_rules": sorted(measured.zero_hot_rules),
        "require_compress_cold_rodata": require_ccr,
        "max_rodata_excluded_explicit": max_exc,
        "min_simple_panic": measured.simple_panic_count,
        "zero_blob_min_bytes": zb_min_bytes,
        "zero_blob_min_ratio": zb_min_ratio,
        "allowed_zero_blobs": {
            name: size for name, (size, _ratio, _sec) in sorted(measured.zero_blobs.items())
        },
        "max_writable_data_bytes": max_wd,
        "large_function_threshold_bytes": lf_thresh,
        "large_functions": dict(sorted(measured.large_functions.items())),
        "large_stack_frame_threshold_bytes": lsf_thresh,
        "large_stack_frames": dict(sorted(measured.large_stack_frames.items())),
        "monomorphization_max": dict(sorted(measured.monomorphization.items())),
    }


def check(
    *,
    target: str,
    binary: Path,
    object_path: Path | None = None,
    summary_path: Path | None = None,
    link_map: Path | None = None,
    unstripped_binary: Path | None = None,
    baseline_path: Path = DEFAULT_BASELINE,
    mode: str = DEFAULT_MODE,
    check_startup_inflate: bool = False,
    work_dir: Path | None = None,
    llvm_bin: Path | None = None,
) -> CheckReport:
    baseline = read_baseline(baseline_path)
    if target not in baseline:
        raise ArtifactError(f"target {target!r} not found in baseline {baseline_path}")
    entry = baseline[target]
    zb_min_bytes = int(entry.get("zero_blob_min_bytes", DEFAULT_ZERO_BLOB_MIN_BYTES))
    zb_min_ratio = float(entry.get("zero_blob_min_ratio", DEFAULT_ZERO_BLOB_MIN_RATIO))
    lf_thresh = int(
        entry.get("large_function_threshold_bytes", DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES)
    )
    lsf_thresh = int(
        entry.get("large_stack_frame_threshold_bytes", DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES)
    )
    require_ccr = bool(entry.get("require_compress_cold_rodata", False))
    measured, extra = measure(
        target=target,
        binary=binary,
        object_path=object_path,
        summary_path=summary_path,
        link_map_path=link_map,
        unstripped_binary=unstripped_binary,
        mode=mode,
        zero_blob_min_bytes=zb_min_bytes,
        zero_blob_min_ratio=zb_min_ratio,
        large_function_threshold_bytes=lf_thresh,
        large_stack_frame_threshold_bytes=lsf_thresh,
        check_startup_inflate=check_startup_inflate,
        work_dir=work_dir,
        require_ccr=require_ccr,
        llvm_bin=llvm_bin,
    )
    violations = evaluate(
        measured,
        entry,
        has_summary=summary_path is not None,
        extra_violations=extra,
    )
    return CheckReport(target=target, mode=mode, violations=tuple(violations), measured=measured)


def format_violations(violations: Sequence[Violation]) -> str:
    return "\n".join(f"[{display(v.check)}] {display(v.message)}" for v in violations)


def _print_violations_stderr(violations: Sequence[Violation]) -> None:
    for violation in violations:
        print(f"[{display(violation.check)}] {display(violation.message)}", file=sys.stderr)


def build_json_measured(m: MeasuredArtifact) -> dict[str, Any]:
    return {
        "binary_bytes": m.binary_bytes,
        "hot_pct": m.hot_pct,
        "zero_hot_rules": list(m.zero_hot_rules) if m.zero_hot_rules is not None else None,
        "has_compress_cold_rodata": m.has_compress_cold_rodata,
        "ccr_skipped_sink_auto_reachable": m.ccr_skipped_sink_auto_reachable,
        "ccr_excluded_explicit": m.ccr_excluded_explicit,
        "ccr_chunks": m.ccr_chunks,
        "simple_panic_count": m.simple_panic_count,
        "simple_panic_total": len(SIMPLE_PANIC_MESSAGES),
        "libcompiler_rt_entries": list(m.libcompiler_rt_entries),
        "writable_data_bytes": m.writable_data_bytes,
        "zero_blobs": {
            k: {"bytes": sz, "zero_ratio": zr, "section": sec}
            for k, (sz, zr, sec) in m.zero_blobs.items()
        },
        "large_functions_count": len(m.large_functions),
        "large_stack_frames_count": len(m.large_stack_frames),
        "missing_pinned_noinline": list(m.missing_pinned_noinline),
        "monomorphization": m.monomorphization,
        "startup_inflate": m.startup_inflate,
        "timings_s": m.timings_s,
    }


def build_json_report(report: CheckReport) -> dict[str, Any]:
    return {
        "ok": report.ok,
        "target": report.target,
        "mode": report.mode,
        "violation_count": len(report.violations),
        "violations": [{"check": v.check, "message": v.message} for v in report.violations],
        "measured": build_json_measured(report.measured),
    }


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog=PROGRAM,
        description=(__doc__ or "").splitlines()[0],
    )
    parser.add_argument(
        "--baseline",
        type=Path,
        default=DEFAULT_BASELINE,
        help=f"Baseline JSON keyed by target (default: {DEFAULT_BASELINE}).",
    )
    parser.add_argument("--target", help="Target key in baseline (e.g. aarch64-macos).")
    parser.add_argument("--summary", type=Path, default=None, help="Path to split_opt summary.json.")
    parser.add_argument("--binary", type=Path, default=None, help="Path to linked binary.")
    parser.add_argument("--object", type=Path, default=None, dest="object_path", help="Path to compiled object.")
    parser.add_argument("--link-map", type=Path, default=None, help="Path to Apple ld -map file (optional on ELF).")
    parser.add_argument(
        "--unstripped-binary",
        type=Path,
        default=None,
        help="Optional unstripped linked binary (used for startup-inflate and section inspection).",
    )
    parser.add_argument("--mode", choices=MODES, default=DEFAULT_MODE, help="Artifact mode (default: split-opt).")
    parser.add_argument(
        "--check-startup-inflate",
        action="store_true",
        help="Run macOS lldb breakpoints confirming zero cold-rodata inflate on 5 startup commands.",
    )
    parser.add_argument(
        "--work-dir",
        type=Path,
        default=None,
        help="Scratch dir for --check-startup-inflate (strictly under repo/caller dir, never system temp).",
    )
    parser.add_argument(
        "--llvm-bin",
        type=Path,
        default=None,
        help="Directory containing LLVM tools (llvm-nm, llvm-objdump, llvm-readelf), preferred over Homebrew and PATH.",
    )
    parser.add_argument(
        "--write",
        action="store_true",
        help="Update target entry in baseline JSON only if no limit/cap loosens.",
    )
    parser.add_argument(
        "--init",
        action="store_true",
        help="With --write, allow creating a brand-new target entry (or baseline file).",
    )
    parser.add_argument(
        "--check-baseline-against",
        type=Path,
        default=None,
        metavar="OLD_JSON",
        help="Hard-fail if --baseline loosened any cap/allowlist or removed any target vs OLD_JSON.",
    )
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON report.")
    return parser


def _run(argv: Sequence[str] | None, *, json_state: dict[str, bool] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    if json_state is not None:
        json_state["enabled"] = bool(args.as_json)

    if args.check_baseline_against is not None:
        old_data = read_baseline(args.check_baseline_against)
        new_data = read_baseline(args.baseline)
        problems = compare_baselines(old_data, new_data)
        if args.as_json:
            print(
                json.dumps(
                    {
                        "ok": not problems,
                        "problems": problems,
                        "violation_count": len(problems),
                        "violations": [{"check": "baseline", "message": p} for p in problems],
                    },
                    indent=2,
                )
            )
        elif problems:
            for problem in problems:
                print(display(f"[baseline] {problem}"), file=sys.stderr)
            print(
                display(
                    f"{PROGRAM}: baseline ratchet failed with {len(problems)} violation(s)"
                ),
                file=sys.stderr,
            )
        else:
            print(
                f"baseline ratchet check passed ({len(new_data)} target(s), "
                f"{display(str(args.baseline))} vs {display(str(args.check_baseline_against))})"
            )
        return 1 if problems else 0

    if args.init and not args.write:
        raise ArtifactError("--init requires --write")
    if not args.target:
        raise ArtifactError("--target is required")
    if args.binary is None:
        raise ArtifactError("--binary is required")

    if args.write:
        if args.mode != "split-opt":
            raise ArtifactError("--write is only supported with --mode split-opt")
        if args.baseline.exists():
            baseline = read_baseline(args.baseline)
        elif args.init:
            baseline = {}
        else:
            raise ArtifactError(
                f"baseline not found: {args.baseline} (pass --init with --write to create it)"
            )
        existing = baseline.get(args.target)
        if existing is None and not args.init:
            raise ArtifactError(
                f"target {args.target!r} not in baseline {args.baseline} "
                "(pass --init with --write to add a new target)"
            )
        zb_min_bytes = (
            int(existing.get("zero_blob_min_bytes", DEFAULT_ZERO_BLOB_MIN_BYTES))
            if existing is not None
            else DEFAULT_ZERO_BLOB_MIN_BYTES
        )
        zb_min_ratio = (
            float(existing.get("zero_blob_min_ratio", DEFAULT_ZERO_BLOB_MIN_RATIO))
            if existing is not None
            else DEFAULT_ZERO_BLOB_MIN_RATIO
        )
        lf_thresh = (
            int(existing.get("large_function_threshold_bytes", DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES))
            if existing is not None
            else DEFAULT_LARGE_FUNCTION_THRESHOLD_BYTES
        )
        lsf_thresh = (
            int(
                existing.get(
                    "large_stack_frame_threshold_bytes", DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES
                )
            )
            if existing is not None
            else DEFAULT_LARGE_STACK_FRAME_THRESHOLD_BYTES
        )
        measured, extra = measure(
            target=args.target,
            binary=args.binary,
            object_path=args.object_path,
            summary_path=args.summary,
            link_map_path=args.link_map,
            unstripped_binary=args.unstripped_binary,
            mode=args.mode,
            zero_blob_min_bytes=zb_min_bytes,
            zero_blob_min_ratio=zb_min_ratio,
            large_function_threshold_bytes=lf_thresh,
            large_stack_frame_threshold_bytes=lsf_thresh,
            check_startup_inflate=args.check_startup_inflate,
            work_dir=args.work_dir,
            require_ccr=True,
            llvm_bin=args.llvm_bin,
        )
        if extra:
            if args.as_json:
                print(
                    json.dumps(
                        build_json_report(
                            CheckReport(args.target, args.mode, tuple(sorted(extra)), measured)
                        ),
                        indent=2,
                    )
                )
            else:
                _print_violations_stderr(extra)
            return 1
        try:
            new_entry = build_baseline_entry(measured, existing=existing)
        except ArtifactError as error:
            raise ArtifactError(str(error), measured=measured) from None
        # Verify the newly measured artifact passes non-budget safety invariants too.
        safety_violations = evaluate(
            measured,
            new_entry,
            has_summary=args.summary is not None,
        )
        if safety_violations:
            if args.as_json:
                print(
                    json.dumps(
                        build_json_report(
                            CheckReport(
                                args.target, args.mode, tuple(sorted(safety_violations)), measured
                            )
                        ),
                        indent=2,
                    )
                )
            else:
                _print_violations_stderr(safety_violations)
            return 1
        if existing is not None:
            regressions = compare_baseline_entries(args.target, existing, new_entry)
            if regressions:
                if args.as_json:
                    reg_violations = tuple(Violation("baseline", p) for p in regressions)
                    print(
                        json.dumps(
                            {
                                **build_json_report(
                                    CheckReport(args.target, args.mode, reg_violations, measured)
                                ),
                                "problems": regressions,
                            },
                            indent=2,
                        )
                    )
                else:
                    for problem in regressions:
                        print(display(f"[baseline] {problem}"), file=sys.stderr)
                    print(
                        display(
                            f"{PROGRAM}: refusing to update {args.baseline}: "
                            f"{len(regressions)} regression(s)"
                        ),
                        file=sys.stderr,
                    )
                return 1
        baseline[args.target] = new_entry
        write_baseline(args.baseline, baseline)
        if args.as_json:
            print(
                json.dumps(
                    {
                        **build_json_report(CheckReport(args.target, args.mode, (), measured)),
                        "wrote": str(args.baseline),
                    },
                    indent=2,
                )
            )
        else:
            print(
                f"wrote baseline target={display(args.target)} to {display(str(args.baseline))} "
                f"(binary={measured.binary_bytes} B, max={new_entry['max_binary_bytes']} B, "
                f"large_fns={len(new_entry['large_functions'])}, "
                f"large_frames={len(new_entry['large_stack_frames'])}, "
                f"zero_blobs={len(new_entry['allowed_zero_blobs'])}, "
                f"wall={measured.timings_s['total']:.3f}s)"
            )
        return 0

    report = check(
        target=args.target,
        binary=args.binary,
        object_path=args.object_path,
        summary_path=args.summary,
        link_map=args.link_map,
        unstripped_binary=args.unstripped_binary,
        baseline_path=args.baseline,
        mode=args.mode,
        check_startup_inflate=args.check_startup_inflate,
        work_dir=args.work_dir,
        llvm_bin=args.llvm_bin,
    )
    if args.as_json:
        print(json.dumps(build_json_report(report), indent=2))
    elif not report.ok:
        _print_violations_stderr(report.violations)
        print(
            display(
                f"{PROGRAM}: FAILED ({len(report.violations)} violation(s)) "
                f"for {report.target} ({report.mode})"
            ),
            file=sys.stderr,
        )
    else:
        m = report.measured
        print(
            f"artifact check passed: target={display(report.target)} mode={report.mode} "
            f"binary={m.binary_bytes} B simple_panic={m.simple_panic_count}/{len(SIMPLE_PANIC_MESSAGES)} "
            f"writable_data={m.writable_data_bytes} B zero_blobs={len(m.zero_blobs)} "
            f"large_fns={len(m.large_functions)} large_frames={len(m.large_stack_frames)} "
            f"wall={m.timings_s['total']:.3f}s"
        )
    return 0 if report.ok else 1


def main(argv: Sequence[str] | None = None) -> int:
    json_state = {"enabled": False}
    try:
        return _run(argv, json_state=json_state)
    except ArtifactError as error:
        if json_state["enabled"]:
            payload: dict[str, Any] = {
                "ok": False,
                "error": str(error),
                "violation_count": 1,
                "violations": [{"check": "error", "message": str(error)}],
                "measured": (
                    build_json_measured(error.measured)
                    if error.measured is not None
                    else None
                ),
            }
            print(json.dumps(payload, indent=2))
        else:
            show_error(PROGRAM, error)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

