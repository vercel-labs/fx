#!/usr/bin/env python3
"""Additive profile-free Hot -O3 / Cold -Oz (or -Os) ReleaseSafe build driver.

Emits unoptimized ReleaseSafe LLVM bitcode via `zig build pgso-ir` (or reuses
an existing `.bc` with `--reuse-bc`), annotates defined functions in-place via
LLVM's C API (`nooutline` for hot and std-neutral functions without `cold`,
`minsize` + `cold` or `optsize` for cold functions including non-hot
non-std-neutral `noinline` functions, preserving `noinline` and attaching
`noinline` to cold functions exceeding the mega-frame guard limits unless
`--no-cold-frame-guard`, while leaving skipped/already-cold functions safe),
optimizes with `opt -passes=default<O3>,mergefunc,constmerge`, cools surviving
strictly cold-only `std_neutral` functions via `cool_cold_only_std_neutral`
(unless `--no-cool-cold-std`), runs the profile-free post-`opt` `ir_size` /
`ir_merge_similar` data-size passes (unless `--no-data-size-passes`), compiles
with `llc -filetype=obj -O=3` (defaulting to the AArch64 cold machine outliner,
`-aarch64-min-jump-table-entries=10`, and `--outliner-suffix` on `aarch64`; when
`--outliner-suffix` is enabled, emits textual IR via `llvm-dis` and assembly via
`llc -filetype=asm`, runs `scripts.split_opt.outliner_suffix`, and assembles via
`llvm-mc -filetype=obj`), and links/strips/signs the output.
"""

from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Iterable, Mapping, Sequence
import ctypes as C
import dataclasses
import hashlib
import json
import os
import pathlib
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any, TypeVar

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if __package__ in (None, "") and str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from scripts import check_split_opt_artifact, child_process, zig_text, zig_verbose
from scripts.clean_git import clean_git_environment, git_command
from scripts.zig_imports import show_error
from scripts.split_opt import outliner_suffix as split_opt_outliner_suffix
from scripts.split_opt.ir_helpers import (
    ATTR_INDEX_FUNCTION,
    PgsoError,
    ZIG_CC_LINK_FLAGS,
    _load_libllvm,
    _load_module,
    _value_name,
    parse_compiler_runtime,
    unoptimized_bitcode_argv,
)

OPTIMIZE_MODE = "ReleaseSafe"
ARTIFACTS: tuple[str, ...] = (
    "fx",
    "file_index",
    "grep",
    "ui_activity",
    "approval_review",
)
ARTIFACT_BINARIES: dict[str, str] = {
    "fx": "fx",
    "file_index": "file-index-bench",
    "grep": "grep-bench",
    "ui_activity": "ui-activity-progress-bench",
    "approval_review": "approval-review-bench",
}
UPDATE_CHANNELS: tuple[str, ...] = ("stable", "dev")
COLD_MODES: tuple[str, ...] = ("oz", "os")
OPT_PASSES = "default<O3>,mergefunc,constmerge"
OPT_CLEANUP_PASSES = "constmerge,globaldce,mergefunc"
COLD_RODATA_MAX_CHUNK_BYTES = 65536
# Leaves hot -O3/-O2 functions at 10 while raising minsize from 4 to 10 so small
# cold switches emit compare/branch chains instead of 4-9 entry jump tables.
AARCH64_CODEGEN_FLAGS: tuple[str, ...] = (
    "-aarch64-min-jump-table-entries=10",
)
AARCH64_OUTLINER_FLAGS: tuple[str, ...] = (
    "-enable-machine-outliner",
    "-machine-outliner-reruns=1",
    "-homogeneous-prolog-epilog",
)
X86_64_CODEGEN_FLAGS: tuple[str, ...] = ("-min-jump-table-entries=10",)
# Without profile counts, conservative-pgo outlines Attribute::Cold functions
# (oz mode; skipped under --cold-mode os) while leaving unmarked helpers alone.
X86_64_OUTLINER_FLAGS: tuple[str, ...] = (
    "-enable-machine-outliner=conservative-pgo",
    "-machine-outliner-reruns=1",
)
_LINUX_ICF_PROBE_STEM = "_split_opt_icf_probe"
DEFAULT_TARGET = "aarch64-macos"
DEFAULT_MIN_MACOS = "15.0.0"
MACOS_STACK_SIZE_HEX = "1000000"  # 16 MiB, matching Zig's LC_MAIN stacksize
MACOS_SIGN_PAGE_SIZE_ARM64 = "16384"
MACOS_SIGN_PAGE_SIZE_X86_64 = "4096"
MACOS_SIGN_PAGE_SIZE = MACOS_SIGN_PAGE_SIZE_ARM64
PINNED_LLVM_VERSION = "22.1.8"
BUILD_SECRET_ENV_VARS: tuple[str, ...] = ("FX_GOOGLE_OAUTH_CLIENT_SECRET",)
HOMEBREW_LLVM_BIN = pathlib.Path("/opt/homebrew/opt/llvm@22/bin")
DEFAULT_HOT_PREFIXES = SCRIPT_DIR / "split_opt_hot_prefixes.txt"
DEFAULT_STD_NEUTRAL = SCRIPT_DIR / "split_opt_std_neutral.txt"
DEFAULT_RODATA_EXCLUDE_PREFIXES = SCRIPT_DIR / "split_opt_rodata_exclude_prefixes.txt"
BITCODE_MAGIC = b"BC\xc0\xde"

CLASS_SKIP = "skip"
CLASS_HOT = "hot"
CLASS_STD_NEUTRAL = "std_neutral"
CLASS_ALREADY_COLD = "already_cold"
CLASS_COLD = "cold"

DEFAULT_COLD_FRAME_MAX_ALLOCA = 2048
DEFAULT_COLD_FRAME_MAX_INSNS = 400
LLVM_OPCODE_ALLOCA = 26
LLVM_LINKAGE_INTERNAL = 8
LLVM_LINKAGE_PRIVATE = 9
NOOUTLINE_ATTR = b"nooutline"

_NodeT = TypeVar("_NodeT")


class SplitOptError(RuntimeError):
    """Raised when a split-opt build step or configuration check fails."""


@dataclasses.dataclass(frozen=True)
class RuleSet:
    """Compiled prefix/exact include and exclude rules.

    Precedence (highest first): !exact: > exact: > !<prefix> > <prefix>.
    """

    exact_includes: frozenset[str] = frozenset()
    prefix_includes: tuple[str, ...] = ()
    exact_excludes: frozenset[str] = frozenset()
    prefix_excludes: tuple[str, ...] = ()
    include_rules: tuple[str, ...] = ()


def parse_rules(lines: Iterable[str], *, source: str = "<rules>") -> RuleSet:
    """Parse prefix/exact rules, ignoring blank lines and `#` comments."""
    exact_inc: set[str] = set()
    prefix_inc: list[str] = []
    prefix_inc_seen: set[str] = set()
    exact_exc: set[str] = set()
    prefix_exc: list[str] = []
    prefix_exc_seen: set[str] = set()
    include_rules: list[str] = []
    include_rules_seen: set[str] = set()

    for lineno, raw in enumerate(lines, start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        negated = line.startswith("!")
        body = line[1:] if negated else line
        if not body:
            raise ValueError(f"{source}:{lineno}: empty negation rule {line!r}")
        if body.startswith("exact:"):
            target = body[6:]
            if not target:
                raise ValueError(f"{source}:{lineno}: empty exact rule {line!r}")
            if negated:
                exact_exc.add(target)
            else:
                exact_inc.add(target)
                canonical = f"exact:{target}"
                if canonical not in include_rules_seen:
                    include_rules_seen.add(canonical)
                    include_rules.append(canonical)
        else:
            if negated:
                if body not in prefix_exc_seen:
                    prefix_exc_seen.add(body)
                    prefix_exc.append(body)
            else:
                if body not in prefix_inc_seen:
                    prefix_inc_seen.add(body)
                    prefix_inc.append(body)
                if body not in include_rules_seen:
                    include_rules_seen.add(body)
                    include_rules.append(body)

    return RuleSet(
        exact_includes=frozenset(exact_inc),
        prefix_includes=tuple(prefix_inc),
        exact_excludes=frozenset(exact_exc),
        prefix_excludes=tuple(prefix_exc),
        include_rules=tuple(include_rules),
    )


def load_rules(path: pathlib.Path | str) -> RuleSet:
    """Load a rule file (`hot_prefixes` or `std_neutral`) from disk."""
    rule_path = pathlib.Path(path)
    text = rule_path.read_text(encoding="utf-8")
    return parse_rules(text.splitlines(), source=str(rule_path))


def match_rules(name: str, rules: RuleSet) -> str | None:
    """Return the matched include rule for `name`, or None if excluded/unmatched.

    Precedence:
    1. `!exact:<name>` excludes (even if `exact:<name>` is also present).
    2. `exact:<name>` includes (overriding wildcard `!<prefix>`).
    3. `!<prefix>` excludes (overriding wildcard `<prefix>`).
    4. `<prefix>` includes.
    """
    if name in rules.exact_excludes:
        return None
    if name in rules.exact_includes:
        return f"exact:{name}"
    for prefix in rules.prefix_excludes:
        if name == prefix or name.startswith(prefix):
            return None
    for prefix in rules.prefix_includes:
        if name == prefix or name.startswith(prefix):
            return prefix
    return None


def classify_function(
    name: str,
    hot_rules: RuleSet,
    std_rules: RuleSet,
    *,
    is_declaration: bool = False,
    has_cold: bool = False,
    has_alwaysinline: bool = False,
    has_optnone: bool = False,
    has_naked: bool = False,
    has_noinline: bool = False,
) -> str:
    """Classify one LLVM function into skip/already_cold/hot/std_neutral/cold.

    `noinline` functions without `cold` follow normal hot / std-neutral / cold
    matching while preserving `noinline` (hot and std-neutral receive
    `nooutline`; non-hot, non-std-neutral receive `minsize` + `cold` or
    `optsize`). `noinline` functions that already carry `cold`, as well as
    declarations, `llvm.*` intrinsics, `alwaysinline`, `optnone`, and `naked`
    functions, return `CLASS_SKIP`.
    """
    if (
        is_declaration
        or name.startswith("llvm.")
        or has_alwaysinline
        or has_optnone
        or has_naked
    ):
        return CLASS_SKIP
    if has_noinline:
        if has_cold:
            return CLASS_SKIP
        if match_rules(name, hot_rules) is not None:
            return CLASS_HOT
        if match_rules(name, std_rules) is not None:
            return CLASS_STD_NEUTRAL
        return CLASS_COLD
    if has_cold:
        return CLASS_ALREADY_COLD
    if match_rules(name, hot_rules) is not None:
        return CLASS_HOT
    if match_rules(name, std_rules) is not None:
        return CLASS_STD_NEUTRAL
    return CLASS_COLD


def is_aarch64_target(target: str) -> bool:
    return target.split("-", 1)[0] == "aarch64"


def is_x86_64_target(target: str) -> bool:
    return target.split("-", 1)[0] == "x86_64"


def is_macos_target(target: str) -> bool:
    parts = target.split("-")
    return len(parts) >= 2 and parts[1] == "macos"


def is_linux_target(target: str) -> bool:
    parts = target.split("-")
    return len(parts) >= 2 and parts[1] == "linux"


def resolve_triple_and_cpu(target: str, module_triple: str = "") -> tuple[str, str]:
    """Return `(mtriple, mcpu)` for `llc`, preferring the bitcode's own triple."""
    arch = target.split("-", 1)[0]
    if is_macos_target(target):
        cpu = "apple-m1" if arch == "aarch64" else "core2"
        if module_triple and ("apple-macosx" in module_triple or "apple-darwin" in module_triple):
            triple = module_triple[:-8] if module_triple.endswith("-unknown") else module_triple
        else:
            triple = f"{arch}-apple-macosx{DEFAULT_MIN_MACOS}"
        return triple, cpu
    if is_linux_target(target):
        cpu = "generic" if arch == "aarch64" else "x86-64"
        if module_triple and "linux" in module_triple:
            triple = module_triple
        else:
            abi = "gnu" if target.endswith("-gnu") else "musl"
            triple = f"{arch}-unknown-linux-{abi}"
        return triple, cpu
    raise SplitOptError(f"unsupported target: {target}")


def macos_sign_page_size(target: str) -> str:
    return (
        MACOS_SIGN_PAGE_SIZE_ARM64 if is_aarch64_target(target) else MACOS_SIGN_PAGE_SIZE_X86_64
    )


def min_macos_from_triple(triple: str) -> str:
    match = re.search(r"macosx(\d+\.\d+(?:\.\d+)?)", triple)
    return match.group(1) if match is not None else DEFAULT_MIN_MACOS


def build_pgso_ir_argv(
    zig: str | pathlib.Path,
    *,
    artifact: str,
    target: str,
    update_channel: str,
    ir_prefix: pathlib.Path,
    ir_cache: pathlib.Path,
    global_cache_dir: pathlib.Path | None = None,
) -> list[str]:
    argv = [
        str(zig),
        "build",
        "pgso-ir",
        f"-Dpgso-artifact={artifact}",
        f"-Dtarget={target}",
        f"-Doptimize={OPTIMIZE_MODE}",
        f"-Dupdate-channel={update_channel}",
        "--prefix",
        str(ir_prefix),
        "--cache-dir",
        str(ir_cache),
        "--verbose",
    ]
    if global_cache_dir is not None:
        argv.extend(("--global-cache-dir", str(global_cache_dir)))
    return argv


def build_opt_argv(
    opt: str | pathlib.Path,
    in_bc: pathlib.Path,
    out_bc: pathlib.Path,
    *,
    passes: str = OPT_PASSES,
) -> list[str]:
    return [str(opt), f"-passes={passes}", str(in_bc), "-o", str(out_bc)]


def build_ir_size_argv(
    command: str,
    in_bc: pathlib.Path,
    out_bc: pathlib.Path,
    *,
    libllvm_path: pathlib.Path | str,
    options: Sequence[str] = (),
    python: str = sys.executable,
) -> list[str]:
    """Build argv for `scripts.split_opt.ir_size` via `-m`."""
    return [
        python,
        "-m",
        "scripts.split_opt.ir_size",
        "--libllvm",
        str(libllvm_path),
        *options,
        command,
        str(in_bc),
        str(out_bc),
    ]


def build_ir_merge_similar_argv(
    in_bc: pathlib.Path,
    out_bc: pathlib.Path,
    *,
    libllvm_path: pathlib.Path | str,
    python: str = sys.executable,
) -> list[str]:
    """Build argv for `scripts.split_opt.ir_merge_similar` via `-m`."""
    return [
        python,
        "-m",
        "scripts.split_opt.ir_merge_similar",
        "--libllvm",
        str(libllvm_path),
        str(in_bc),
        str(out_bc),
    ]


def _compress_cold_rodata_options(exclude_functions: pathlib.Path | None) -> tuple[str, ...]:
    opts = ("--max-chunk-bytes", str(COLD_RODATA_MAX_CHUNK_BYTES))
    return ("--exclude-functions", str(exclude_functions), *opts) if exclude_functions is not None else opts


def plan_data_size_passes(
    in_bc: pathlib.Path,
    work_dir: pathlib.Path,
    *,
    artifact: str,
    opt_path: str | pathlib.Path,
    libllvm_path: pathlib.Path | str,
    cold_machine_outliner: bool,
    target: str | None = None,
    compact_error_names: bool = True,
    compress_cold_rodata: bool = True,
    rodata_exclude_functions: pathlib.Path | None = None,
    python: str = sys.executable,
) -> list[tuple[str, list[str], pathlib.Path]]:
    """Plan the ordered post-`opt` profile-free `ir_size` pipeline steps.

    Runs `sparse-constants` through `opt -passes=<OPT_CLEANUP_PASSES>`,
    followed by `zeroext-i16`. Every intermediate `.bc` file lives directly
    inside `work_dir`.
    """
    steps: list[tuple[str, list[str], pathlib.Path]] = []
    current = in_bc

    def add_ir_size(name: str, options: Sequence[str] = ()) -> None:
        nonlocal current
        nxt = work_dir / f"{artifact}.{name}.bc"
        steps.append(
            (
                name,
                build_ir_size_argv(
                    name,
                    current,
                    nxt,
                    libllvm_path=libllvm_path,
                    options=options,
                    python=python,
                ),
                nxt,
            )
        )
        current = nxt

    add_ir_size("sparse-constants")
    add_ir_size("overlay-constants")
    add_ir_size("zero-fill-globals")
    if artifact == "fx" and compact_error_names:
        add_ir_size("compact-error-names")
    add_ir_size("tail-merge-strings")
    add_ir_size(
        "cold-memops",
        options=("--fixed-helpers",)
        if (target is not None and is_x86_64_target(target) and artifact == "fx")
        else (),
    )

    merged_bc = work_dir / f"{artifact}.merge-similar-cold.bc"
    steps.append(
        (
            "merge-similar-cold",
            build_ir_merge_similar_argv(
                current,
                merged_bc,
                libllvm_path=libllvm_path,
                python=python,
            ),
            merged_bc,
        )
    )
    current = merged_bc

    if artifact == "fx" and compress_cold_rodata:
        add_ir_size("compress-cold-rodata", options=_compress_cold_rodata_options(rodata_exclude_functions))

    add_ir_size("overlay-pointer-constants")
    if target is not None and is_aarch64_target(target) and is_linux_target(target) and artifact == "fx":
        add_ir_size("cold-arm64-scheduling")
    if cold_machine_outliner:
        add_ir_size("cold-frame-pointer", options=("--mode", "non-leaf"))

    clean_bc = work_dir / f"{artifact}.globaldce.bc"
    steps.append(
        (
            "opt-globaldce",
            build_opt_argv(opt_path, current, clean_bc, passes=OPT_CLEANUP_PASSES),
            clean_bc,
        )
    )
    current = clean_bc

    add_ir_size("zeroext-i16")
    return steps


def build_llvm_dis_argv(
    llvm_dis: str | pathlib.Path,
    in_bc: pathlib.Path,
    out_ll: pathlib.Path,
) -> list[str]:
    return [str(llvm_dis), str(in_bc), "-o", str(out_ll)]


def build_llc_argv(
    llc: str | pathlib.Path,
    opt_bc: pathlib.Path,
    obj_path: pathlib.Path,
    *,
    triple: str,
    cpu: str,
    target: str,
    cold_machine_outliner: bool = False,
    filetype: str = "obj",
) -> list[str]:
    if filetype not in ("obj", "asm"):
        raise SplitOptError(f"unsupported llc filetype: {filetype!r}")
    argv = [
        str(llc),
        f"-filetype={filetype}",
        "-O=3",
        f"-mtriple={triple}",
        f"-mcpu={cpu}",
    ]
    if is_aarch64_target(target):
        argv.extend(AARCH64_CODEGEN_FLAGS)
    elif is_x86_64_target(target):
        argv.extend(X86_64_CODEGEN_FLAGS)
    if cold_machine_outliner:
        if is_aarch64_target(target):
            argv.extend(AARCH64_OUTLINER_FLAGS)
        elif is_x86_64_target(target):
            argv.extend(X86_64_OUTLINER_FLAGS)
        else:
            raise SplitOptError(
                f"--cold-machine-outliner is only supported on aarch64 and x86_64 targets (got {target})"
            )
    if is_linux_target(target):
        argv.extend(("-function-sections", "-data-sections", "--addrsig"))
    argv.extend((str(opt_bc), "-o", str(obj_path)))
    return argv


def build_llvm_mc_argv(
    llvm_mc: str | pathlib.Path,
    in_asm: pathlib.Path,
    obj_path: pathlib.Path,
    *,
    triple: str,
    cpu: str | None = None,
) -> list[str]:
    argv = [str(llvm_mc), f"-triple={triple}"]
    if cpu:
        argv.append(f"-mcpu={cpu}")
    argv.extend(("-filetype=obj", str(in_asm), "-o", str(obj_path)))
    return argv


_EXTENDED_LLVM_SIGS: tuple[tuple[str, list[Any], Any], ...] = (
    ("LLVMCreateStringAttribute", [C.c_void_p, C.c_char_p, C.c_uint, C.c_char_p, C.c_uint], C.c_void_p),
    ("LLVMRemoveStringAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_char_p, C.c_uint], None),
    ("LLVMGetTarget", [C.c_void_p], C.c_char_p),
    ("LLVMGetModuleDataLayout", [C.c_void_p], C.c_void_p),
    ("LLVMGetInstructionOpcode", [C.c_void_p], C.c_int),
    ("LLVMGetAllocatedType", [C.c_void_p], C.c_void_p),
    ("LLVMTypeIsSized", [C.c_void_p], C.c_int),
    ("LLVMABISizeOfType", [C.c_void_p, C.c_void_p], C.c_ulonglong),
    ("LLVMIsAConstantInt", [C.c_void_p], C.c_void_p),
    ("LLVMTypeOf", [C.c_void_p], C.c_void_p),
    ("LLVMGetIntTypeWidth", [C.c_void_p], C.c_uint),
    ("LLVMConstIntGetZExtValue", [C.c_void_p], C.c_ulonglong),
    ("LLVMGetLinkage", [C.c_void_p], C.c_int),
    ("LLVMGetFirstUse", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextUse", [C.c_void_p], C.c_void_p),
    ("LLVMGetUser", [C.c_void_p], C.c_void_p),
    ("LLVMIsACallInst", [C.c_void_p], C.c_void_p),
    ("LLVMIsAInvokeInst", [C.c_void_p], C.c_void_p),
    ("LLVMIsACallBrInst", [C.c_void_p], C.c_void_p),
    ("LLVMGetCalledValue", [C.c_void_p], C.c_void_p),
    ("LLVMGetInstructionParent", [C.c_void_p], C.c_void_p),
    ("LLVMGetBasicBlockParent", [C.c_void_p], C.c_void_p),
)


def _load_extended_libllvm(libllvm_path: pathlib.Path | str) -> C.CDLL:
    lib = _load_libllvm(str(libllvm_path))
    for name, argtypes, restype in _EXTENDED_LLVM_SIGS:
        sym = getattr(lib, name)
        sym.argtypes = argtypes
        sym.restype = restype
    return lib


def _resolve_enum_attr_kinds(lib: Any) -> dict[str, int]:
    names = (b"minsize", b"optsize", b"cold", b"noinline", b"alwaysinline", b"optnone", b"naked")
    kinds = {
        raw.decode("ascii"): int(lib.LLVMGetEnumAttributeKindForName(raw, len(raw)))
        for raw in names
    }
    if not all(kinds.values()):
        raise SplitOptError("libLLVM failed to resolve a required enum attribute kind")
    return kinds


def _make_cold_frame_checker(
    lib: Any,
    data_layout: Any,
    *,
    max_alloca: int,
    max_insns: int,
):
    first_bb = lib.LLVMGetFirstBasicBlock
    next_bb = lib.LLVMGetNextBasicBlock
    first_inst = lib.LLVMGetFirstInstruction
    next_inst = lib.LLVMGetNextInstruction
    get_opcode = lib.LLVMGetInstructionOpcode
    get_alloc_ty = lib.LLVMGetAllocatedType
    type_is_sized = lib.LLVMTypeIsSized
    abi_size = lib.LLVMABISizeOfType
    get_num_ops = lib.LLVMGetNumOperands
    get_op = lib.LLVMGetOperand
    is_const_int = lib.LLVMIsAConstantInt
    type_of = lib.LLVMTypeOf
    int_width = lib.LLVMGetIntTypeWidth
    const_zext = lib.LLVMConstIntGetZExtValue

    def exceeds(fn: Any) -> bool:
        insns = 0
        alloca_bytes = 0
        bb = first_bb(fn)
        while bb:
            inst = first_inst(bb)
            while inst:
                insns += 1
                if insns >= max_insns:
                    return True
                if data_layout and get_opcode(inst) == LLVM_OPCODE_ALLOCA:
                    alloc_ty = get_alloc_ty(inst)
                    if alloc_ty and type_is_sized(alloc_ty):
                        elem_bytes = int(abi_size(data_layout, alloc_ty))
                        if elem_bytes > 0:
                            count = 1
                            if get_num_ops(inst) >= 1:
                                arr_size = get_op(inst, 0)
                                if arr_size and is_const_int(arr_size):
                                    if int_width(type_of(arr_size)) > 64:
                                        return True
                                    count = int(const_zext(arr_size))
                            alloca_bytes += elem_bytes * count
                            if alloca_bytes >= max_alloca:
                                return True
                inst = next_inst(inst)
            bb = next_bb(bb)
        return False

    return exceeds


def annotate_bitcode(
    in_bc: pathlib.Path,
    out_bc: pathlib.Path | None,
    hot_rules: RuleSet,
    std_rules: RuleSet,
    *,
    libllvm_path: pathlib.Path | str,
    cold_mode: str = "oz",
    cold_frame_guard: bool = True,
    cold_frame_max_alloca: int = DEFAULT_COLD_FRAME_MAX_ALLOCA,
    cold_frame_max_insns: int = DEFAULT_COLD_FRAME_MAX_INSNS,
) -> dict[str, Any]:
    """Classify and optionally annotate every defined function in `in_bc`.

    Existing `noinline`, `cold`, `alwaysinline`, `optnone`, and `naked`
    attributes are preserved. Hot and `std_neutral` functions (without `cold`)
    receive the `"nooutline"` string attribute while leaving `minsize`/`cold`
    unset. Functions that already bear `cold` never receive `nooutline`; when
    not hot-matched (and not `noinline`) they receive `minsize` (`oz`) or
    `optsize` (`os`) alongside their existing `cold` attribute. Non-hot,
    non-`std_neutral` `noinline` functions (without `cold`) receive
    `minsize` + `cold` (`oz`) or `optsize` (`os`) while preserving `noinline`.
    When `cold_frame_guard` is enabled, non-`noinline` cold and non-hot
    `already_cold` functions reaching `cold_frame_max_alloca` static alloca
    bytes or `cold_frame_max_insns` instructions also receive `noinline` so
    `opt`'s single-caller inlining bonus cannot glue mega-frames together.
    """
    if cold_mode not in COLD_MODES:
        raise SplitOptError(f"unsupported cold mode: {cold_mode}")
    if cold_frame_max_alloca < 1:
        raise SplitOptError(f"cold_frame_max_alloca must be >= 1 (got {cold_frame_max_alloca})")
    if cold_frame_max_insns < 1:
        raise SplitOptError(f"cold_frame_max_insns must be >= 1 (got {cold_frame_max_insns})")
    lib = _load_extended_libllvm(libllvm_path)
    ctx, mod = _load_module(lib, in_bc)
    try:
        raw_triple = lib.LLVMGetTarget(mod)
        module_triple = raw_triple.decode("utf-8", "replace") if raw_triple else ""

        kinds = _resolve_enum_attr_kinds(lib)
        k_min = kinds["minsize"]
        k_opt = kinds["optsize"]
        k_cold = kinds["cold"]
        k_noinline = kinds["noinline"]
        k_alwaysinline = kinds["alwaysinline"]
        k_optnone = kinds["optnone"]
        k_naked = kinds["naked"]

        write = out_bc is not None
        a_min = lib.LLVMCreateEnumAttribute(ctx, k_min, 0) if write else None
        a_opt = lib.LLVMCreateEnumAttribute(ctx, k_opt, 0) if write else None
        a_cold = lib.LLVMCreateEnumAttribute(ctx, k_cold, 0) if write else None
        a_noinline = lib.LLVMCreateEnumAttribute(ctx, k_noinline, 0) if write else None
        a_noout = (
            lib.LLVMCreateStringAttribute(ctx, NOOUTLINE_ATTR, len(NOOUTLINE_ATTR), b"", 0)
            if write
            else None
        )
        frame_checker = (
            _make_cold_frame_checker(
                lib,
                lib.LLVMGetModuleDataLayout(mod),
                max_alloca=cold_frame_max_alloca,
                max_insns=cold_frame_max_insns,
            )
            if cold_frame_guard
            else None
        )

        counts: Counter[str] = Counter()
        hot_hits: Counter[str] = Counter()
        std_hits: Counter[str] = Counter()

        fn = lib.LLVMGetFirstFunction(mod)
        while fn:
            if not lib.LLVMIsDeclaration(fn):
                counts["total_defined"] += 1
                name = _value_name(lib, fn)
                has_cold = bool(lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_cold))
                has_noinline = bool(
                    lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_noinline)
                )
                has_alwaysinline = bool(
                    lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_alwaysinline)
                )
                has_optnone = bool(
                    lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_optnone)
                )
                has_naked = bool(lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_naked))

                bucket = classify_function(
                    name,
                    hot_rules,
                    std_rules,
                    has_cold=has_cold,
                    has_alwaysinline=has_alwaysinline,
                    has_optnone=has_optnone,
                    has_naked=has_naked,
                    has_noinline=has_noinline,
                )
                if bucket == CLASS_SKIP:
                    counts["skipped"] += 1
                    counts["untouched"] += 1
                    if has_noinline:
                        counts["skipped_noinline"] += 1
                    else:
                        counts["skipped_special"] += 1
                elif bucket == CLASS_ALREADY_COLD:
                    counts["already_cold"] += 1
                    if match_rules(name, hot_rules) is not None:
                        counts["hot_already_cold"] += 1
                        counts["untouched"] += 1
                    else:
                        if cold_mode == "oz":
                            if write:
                                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_min)
                            counts["tagged_minsize_already_cold"] += 1
                        else:
                            if write:
                                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_opt)
                            counts["tagged_optsize_already_cold"] += 1
                        if frame_checker is not None and not has_noinline and frame_checker(fn):
                            if write:
                                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_noinline)
                            counts["cold_frame_guarded"] += 1
                elif bucket == CLASS_HOT:
                    counts["hot"] += 1
                    if has_noinline:
                        counts["hot_noinline"] += 1
                    matched = match_rules(name, hot_rules)
                    if matched is not None:
                        hot_hits[matched] += 1
                    if write:
                        lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_noout)
                    counts["tagged_nooutline"] += 1
                elif bucket == CLASS_STD_NEUTRAL:
                    counts["std_neutral"] += 1
                    if has_noinline:
                        counts["std_neutral_noinline"] += 1
                    matched = match_rules(name, std_rules)
                    if matched is not None:
                        std_hits[matched] += 1
                    if write:
                        lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_noout)
                    counts["tagged_nooutline"] += 1
                else:
                    counts["cold"] += 1
                    if has_noinline:
                        counts["cold_noinline"] += 1
                    if cold_mode == "oz":
                        if write:
                            lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_min)
                            lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_cold)
                        counts["tagged_minsize_cold"] += 1
                    else:
                        if write:
                            lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_opt)
                        counts["tagged_optsize"] += 1
                    if frame_checker is not None and not has_noinline and frame_checker(fn):
                        if write:
                            lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, a_noinline)
                        counts["cold_frame_guarded"] += 1
            fn = lib.LLVMGetNextFunction(fn)

        if out_bc is not None:
            out_bc.parent.mkdir(parents=True, exist_ok=True)
            rc = lib.LLVMWriteBitcodeToFile(mod, str(out_bc).encode("utf-8"))
            if rc != 0:
                raise SplitOptError(f"LLVMWriteBitcodeToFile failed for {out_bc}")
    finally:
        lib.LLVMDisposeModule(mod)
        lib.LLVMContextDispose(ctx)

    total = counts["total_defined"]
    pct = (lambda n: round(100.0 * n / total, 2)) if total else (lambda _n: 0.0)
    return {
        "module_triple": module_triple,
        "total_defined": total,
        "hot": counts["hot"],
        "hot_pct": pct(counts["hot"]),
        "std_neutral": counts["std_neutral"],
        "std_neutral_pct": pct(counts["std_neutral"]),
        "cold": counts["cold"],
        "cold_pct": pct(counts["cold"]),
        "already_cold": counts["already_cold"],
        "hot_already_cold": counts["hot_already_cold"],
        "hot_noinline": counts["hot_noinline"],
        "std_neutral_noinline": counts["std_neutral_noinline"],
        "cold_noinline": counts["cold_noinline"],
        "cold_frame_guarded": counts["cold_frame_guarded"],
        "skipped": counts["skipped"],
        "skipped_noinline": counts["skipped_noinline"],
        "skipped_special": counts["skipped_special"],
        "tagged_nooutline": counts["tagged_nooutline"],
        "tagged_minsize_cold": counts["tagged_minsize_cold"],
        "tagged_minsize_already_cold": counts["tagged_minsize_already_cold"],
        "tagged_optsize": counts["tagged_optsize"],
        "tagged_optsize_already_cold": counts["tagged_optsize_already_cold"],
        "untouched": counts["untouched"],
        "hot_prefix_hits": {rule: hot_hits.get(rule, 0) for rule in hot_rules.include_rules},
        "std_prefix_hits": {rule: std_hits.get(rule, 0) for rule in std_rules.include_rules},
    }


def resolve_pinned_std_neutral(
    candidates: Iterable[_NodeT],
    initially_pinned: Iterable[_NodeT],
    callees_by_caller: Mapping[_NodeT, Iterable[_NodeT]],
) -> set[_NodeT]:
    """Propagate pinning from callers to candidate `std_neutral` callees."""
    candidate_set = set(candidates)
    pinned = set(initially_pinned) & candidate_set
    worklist = list(pinned)
    while worklist:
        caller = worklist.pop()
        for callee in callees_by_caller.get(caller, ()):
            if callee in candidate_set and callee not in pinned:
                pinned.add(callee)
                worklist.append(callee)
    return pinned


def cool_cold_only_std_neutral(
    in_bc: pathlib.Path,
    out_bc: pathlib.Path | None,
    hot_rules: RuleSet,
    std_rules: RuleSet,
    *,
    libllvm_path: pathlib.Path | str,
    cold_mode: str = "oz",
) -> dict[str, int]:
    """Cool surviving post-`opt` `std_neutral` functions reachable only from cold code.

    Inspects every defined `std_neutral` function that is not hot-matched, not
    already size-tagged (`minsize` in `oz`, `minsize`/`optsize` in `os`), and
    not `alwaysinline`/`optnone`/`naked`. A candidate is pinned if it has
    non-internal/non-private linkage, any use other than as the sole direct
    callee of a `call`/`invoke`/`callbr` instruction, any direct caller that is
    neither a cold-sized function nor a candidate, or (via fixed point) any
    pinned candidate caller. Every remaining unpinned candidate has
    `"nooutline"` removed and receives `minsize` (`oz`) or `optsize` (`os`)
    plus `cold`.
    """
    if cold_mode not in COLD_MODES:
        raise SplitOptError(f"unsupported cold mode: {cold_mode}")
    lib = _load_extended_libllvm(libllvm_path)
    ctx, mod = _load_module(lib, in_bc)
    try:
        kinds = _resolve_enum_attr_kinds(lib)
        k_min = kinds["minsize"]
        k_opt = kinds["optsize"]
        k_cold = kinds["cold"]
        k_alwaysinline = kinds["alwaysinline"]
        k_optnone = kinds["optnone"]
        k_naked = kinds["naked"]

        get_attr = lib.LLVMGetEnumAttributeAtIndex
        is_decl = lib.LLVMIsDeclaration
        get_linkage = lib.LLVMGetLinkage
        local_linkages = (LLVM_LINKAGE_INTERNAL, LLVM_LINKAGE_PRIVATE)

        cold_caller_fns: set[Any] = set()
        candidates: list[Any] = []
        initially_pinned: set[Any] = set()

        fn = lib.LLVMGetFirstFunction(mod)
        while fn:
            if not is_decl(fn):
                has_min = bool(get_attr(fn, ATTR_INDEX_FUNCTION, k_min))
                has_opt = bool(get_attr(fn, ATTR_INDEX_FUNCTION, k_opt))
                is_already_sized = has_min or (cold_mode == "os" and has_opt)
                if is_already_sized:
                    cold_caller_fns.add(fn)
                else:
                    name = _value_name(lib, fn)
                    if (
                        not name.startswith("llvm.")
                        and not get_attr(fn, ATTR_INDEX_FUNCTION, k_alwaysinline)
                        and not get_attr(fn, ATTR_INDEX_FUNCTION, k_optnone)
                        and not get_attr(fn, ATTR_INDEX_FUNCTION, k_naked)
                        and match_rules(name, hot_rules) is None
                        and match_rules(name, std_rules) is not None
                    ):
                        candidates.append(fn)
                        if get_linkage(fn) not in local_linkages:
                            initially_pinned.add(fn)
            fn = lib.LLVMGetNextFunction(fn)

        candidate_set = set(candidates)
        callees_by_caller: dict[Any, list[Any]] = {}
        first_use = lib.LLVMGetFirstUse
        next_use = lib.LLVMGetNextUse
        get_user = lib.LLVMGetUser
        is_call = lib.LLVMIsACallInst
        is_invoke = lib.LLVMIsAInvokeInst
        is_callbr = lib.LLVMIsACallBrInst
        get_called_value = lib.LLVMGetCalledValue
        get_inst_parent = lib.LLVMGetInstructionParent
        get_bb_parent = lib.LLVMGetBasicBlockParent

        for cand in candidates:
            if cand in initially_pinned:
                continue
            seen_call_users: set[Any] = set()
            use = first_use(cand)
            while use:
                user = get_user(use)
                if (
                    not user
                    or user in seen_call_users
                    or not (is_call(user) or is_invoke(user) or is_callbr(user))
                    or get_called_value(user) != cand
                ):
                    initially_pinned.add(cand)
                    break
                seen_call_users.add(user)
                bb = get_inst_parent(user)
                caller = get_bb_parent(bb) if bb else None
                if not caller:
                    initially_pinned.add(cand)
                    break
                if caller in candidate_set:
                    callees_by_caller.setdefault(caller, []).append(cand)
                elif caller not in cold_caller_fns:
                    initially_pinned.add(cand)
                    break
                use = next_use(use)

        pinned = resolve_pinned_std_neutral(candidates, initially_pinned, callees_by_caller)
        to_cool = [cand for cand in candidates if cand not in pinned]

        if out_bc is not None:
            if to_cool:
                a_size = lib.LLVMCreateEnumAttribute(
                    ctx, k_min if cold_mode == "oz" else k_opt, 0
                )
                a_cold = lib.LLVMCreateEnumAttribute(ctx, k_cold, 0)
                remove_str_attr = lib.LLVMRemoveStringAttributeAtIndex
                add_attr = lib.LLVMAddAttributeAtIndex
                noout_len = len(NOOUTLINE_ATTR)
                for cand in to_cool:
                    remove_str_attr(cand, ATTR_INDEX_FUNCTION, NOOUTLINE_ATTR, noout_len)
                    add_attr(cand, ATTR_INDEX_FUNCTION, a_size)
                    add_attr(cand, ATTR_INDEX_FUNCTION, a_cold)
            out_bc.parent.mkdir(parents=True, exist_ok=True)
            rc = lib.LLVMWriteBitcodeToFile(mod, str(out_bc).encode("utf-8"))
            if rc != 0:
                raise SplitOptError(f"LLVMWriteBitcodeToFile failed for {out_bc}")
    finally:
        lib.LLVMDisposeModule(mod)
        lib.LLVMContextDispose(ctx)

    return {
        "candidates": len(candidates),
        "cooled_std_neutral": len(to_cool),
        "pinned_std_neutral": len(pinned),
    }


PROGRAM = "split_opt_build"
STEP_TIMEOUT_SECONDS = 1800.0
DATA_SIZE_PASS_TIMEOUT_SECONDS = 600.0
QUERY_TIMEOUT_SECONDS = 60.0


def build_scratch_env(
    work_dir: pathlib.Path,
    base: Mapping[str, str] | None = None,
) -> dict[str, str]:
    """Return a child environment whose temp dirs all point at `work_dir/scratch`."""
    scratch_dir = work_dir / "scratch"
    scratch_dir.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ if base is None else base)
    scratch_str = str(scratch_dir)
    env["TMPDIR"] = scratch_str
    env["TEMP"] = scratch_str
    env["TMP"] = scratch_str
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    return env


def strip_build_secrets(env: Mapping[str, str]) -> dict[str, str]:
    """Return a copy of `env` with build-only secret variables removed."""
    return {key: value for key, value in env.items() if key not in BUILD_SECRET_ENV_VARS}


def _run_timed(
    label: str,
    cmd: Sequence[str],
    *,
    cwd: pathlib.Path,
    env: dict[str, str] | None = None,
    timeout_s: float = STEP_TIMEOUT_SECONDS,
) -> tuple[subprocess.CompletedProcess[str], float]:
    cmd_list = [str(part) for part in cmd]
    print(f"[{label}] {' '.join(shlex.quote(c) for c in cmd_list)}", flush=True)
    t0 = time.perf_counter()
    try:
        res = child_process.run(
            cmd_list,
            timeout_s=timeout_s,
            cwd=cwd,
            env=env,
            text=True,
            errors="replace",
        )
    except subprocess.TimeoutExpired as error:
        raise SplitOptError(f"{label}: timed out after {timeout_s:g}s") from error
    except OSError as error:
        raise SplitOptError(f"{label}: failed to execute {cmd_list[0]}: {error}") from error
    dt = round(time.perf_counter() - t0, 4)
    print(f"[{label}] rc={res.returncode} wall={dt:.3f}s", flush=True)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()[:2000]
        raise SplitOptError(f"{label} failed with exit code {res.returncode}:\n{detail}")
    return res, dt


def expand_rodata_exclude_prefixes(lib: Any, mod: Any, rules: RuleSet) -> set[str]:
    """Return defined function names in `mod` matching `rules`."""
    matched: set[str] = set()
    fn = lib.LLVMGetFirstFunction(mod)
    while fn:
        if not lib.LLVMIsDeclaration(fn):
            name = _value_name(lib, fn)
            if match_rules(name, rules) is not None:
                matched.add(name)
        fn = lib.LLVMGetNextFunction(fn)
    return matched


def _read_exact_function_names(path: pathlib.Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    return {line.strip() for line in text.splitlines() if line.strip()}


def write_rodata_exclude_functions(
    in_bc: pathlib.Path,
    out_path: pathlib.Path,
    *,
    libllvm_path: pathlib.Path | str,
    prefix_rules_path: pathlib.Path | None = None,
    explicit_functions_path: pathlib.Path | None = None,
) -> tuple[pathlib.Path | None, int]:
    """Expand `prefix_rules_path` against `in_bc`, merge explicit names, and write `out_path`.

    Writes sorted exact function names (one per line, no comments) matching
    `scripts.split_opt.ir_size._function_names`. Returns `(out_path, count)` when at
    least one name is written, or `(None, 0)` when the merged set is empty.
    """
    names: set[str] = set()
    if prefix_rules_path is not None:
        rules = load_rules(prefix_rules_path)
        if rules.exact_includes or rules.prefix_includes:
            lib = _load_extended_libllvm(libllvm_path)
            ctx, mod = _load_module(lib, in_bc)
            try:
                names.update(expand_rodata_exclude_prefixes(lib, mod, rules))
            finally:
                lib.LLVMDisposeModule(mod)
                lib.LLVMContextDispose(ctx)
    if explicit_functions_path is not None:
        names.update(_read_exact_function_names(explicit_functions_path))
    sorted_names = sorted(names)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("".join(f"{name}\n" for name in sorted_names), encoding="utf-8")
    return (out_path if sorted_names else None), len(sorted_names)


def run_data_size_passes(
    in_bc: pathlib.Path,
    work_dir: pathlib.Path,
    *,
    artifact: str,
    opt_path: str | pathlib.Path,
    libllvm_path: pathlib.Path | str,
    cold_machine_outliner: bool,
    target: str | None = None,
    compact_error_names: bool = True,
    compress_cold_rodata: bool = True,
    rodata_exclude_functions: pathlib.Path | None = None,
    rodata_exclude_prefixes: pathlib.Path | None = None,
    repo_root: pathlib.Path = REPO_ROOT,
    env: Mapping[str, str] | None = None,
) -> tuple[pathlib.Path, list[dict[str, Any]], dict[str, list[str]]]:
    """Run the planned post-`opt` data-size passes inside `work_dir`.

    When `rodata_exclude_prefixes` is provided and `compress-cold-rodata` runs,
    the prefix rules are expanded against the bitcode module immediately before
    `compress-cold-rodata`, merged with any `rodata_exclude_functions` file, and
    written to `work_dir / "rodata_exclude_functions.txt"`.

    Returns `(final_bc, pass_records, commands)`. Every intermediate `.bc`
    between passes is removed once the next pass succeeds; `in_bc` and the
    returned `final_bc` are kept.
    """
    steps = plan_data_size_passes(
        in_bc,
        work_dir,
        artifact=artifact,
        opt_path=opt_path,
        libllvm_path=libllvm_path,
        cold_machine_outliner=cold_machine_outliner,
        target=target,
        compact_error_names=compact_error_names,
        compress_cold_rodata=compress_cold_rodata,
        rodata_exclude_functions=rodata_exclude_functions,
    )
    child_env = build_scratch_env(work_dir, base=env)
    records: list[dict[str, Any]] = []
    commands: dict[str, list[str]] = {}
    current = in_bc

    for name, argv, out_bc in steps:
        ccr_exclude_count: int | None = None
        if name == "compress-cold-rodata":
            if rodata_exclude_prefixes is not None:
                merged_path, ccr_exclude_count = write_rodata_exclude_functions(
                    current,
                    work_dir / "rodata_exclude_functions.txt",
                    libllvm_path=libllvm_path,
                    prefix_rules_path=rodata_exclude_prefixes,
                    explicit_functions_path=rodata_exclude_functions,
                )
                argv = build_ir_size_argv(
                    "compress-cold-rodata",
                    current,
                    out_bc,
                    libllvm_path=libllvm_path,
                    options=_compress_cold_rodata_options(merged_path),
                )
            elif rodata_exclude_functions is not None:
                ccr_exclude_count = len(_read_exact_function_names(rodata_exclude_functions))
            else:
                ccr_exclude_count = 0

        res, wall_s = _run_timed(
            name,
            argv,
            cwd=repo_root,
            env=child_env,
            timeout_s=DATA_SIZE_PASS_TIMEOUT_SECONDS,
        )
        if not out_bc.is_file() or out_bc.stat().st_size == 0:
            raise SplitOptError(f"{name}: output bitcode is missing or empty: {out_bc}")
        bc_size = out_bc.stat().st_size
        pass_summary: Any = None
        stdout_text = (res.stdout or "").strip()
        if stdout_text:
            try:
                pass_summary = json.loads(stdout_text)
            except json.JSONDecodeError:
                pass_summary = None
        record: dict[str, Any] = {
            "name": name,
            "wall_s": wall_s,
            "bc_size_bytes": bc_size,
            "output_bc": str(out_bc),
            "summary": pass_summary,
        }
        if ccr_exclude_count is not None:
            record["rodata_exclude_count"] = ccr_exclude_count
        records.append(record)
        commands[f"data_size.{name}"] = argv
        if current != in_bc:
            try:
                current.unlink()
            except FileNotFoundError:
                pass
        current = out_bc

    return current, records, commands


def _capture_stdout(
    label: str,
    cmd: Sequence[str],
    *,
    env: dict[str, str] | None = None,
) -> str:
    try:
        res = child_process.run(
            [str(c) for c in cmd],
            timeout_s=QUERY_TIMEOUT_SECONDS,
            env=env,
            text=True,
            errors="replace",
        )
    except subprocess.TimeoutExpired as error:
        raise SplitOptError(
            f"could not query {label}: timed out after {QUERY_TIMEOUT_SECONDS:g}s"
        ) from error
    except OSError as error:
        raise SplitOptError(f"could not query {label}: {error}") from error
    if res.returncode != 0:
        detail = (res.stderr or "").strip()
        raise SplitOptError(
            f"could not query {label}: exit code {res.returncode}"
            + (f": {detail}" if detail else "")
        )
    return (res.stdout or "").strip()


def resolve_llvm_bin(llvm_bin: str | None) -> pathlib.Path:
    if llvm_bin is not None:
        root = pathlib.Path(llvm_bin).expanduser().resolve()
        if not root.is_dir():
            raise SplitOptError(f"LLVM bin directory does not exist: {root}")
        return root
    if HOMEBREW_LLVM_BIN.is_dir():
        return HOMEBREW_LLVM_BIN
    found = shutil.which("opt")
    if found is None:
        raise SplitOptError("could not locate 'opt' on PATH; pass --llvm-bin")
    return pathlib.Path(found).parent


def resolve_llvm_tool(llvm_bin: pathlib.Path, name: str) -> pathlib.Path:
    candidate = llvm_bin / name
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return candidate
    raise SplitOptError(f"missing executable {name} under {llvm_bin}")


def resolve_libllvm(
    llvm_bin: pathlib.Path,
    opt_path: pathlib.Path,
    *,
    env: dict[str, str] | None = None,
) -> pathlib.Path:
    names = ("libLLVM.dylib",) if sys.platform == "darwin" else ("libLLVM.so", "libLLVM-22.so")
    lib_dirs: list[pathlib.Path] = []
    for candidate_dir in (llvm_bin.parent / "lib", opt_path.resolve().parent.parent / "lib"):
        if candidate_dir not in lib_dirs:
            lib_dirs.append(candidate_dir)
    llvm_config = llvm_bin / "llvm-config"
    if llvm_config.is_file() and os.access(llvm_config, os.X_OK):
        try:
            configured = pathlib.Path(
                _capture_stdout("llvm-config --libdir", (llvm_config, "--libdir"), env=env)
            )
            if configured not in lib_dirs:
                lib_dirs.append(configured)
        except SplitOptError:
            pass
    for lib_dir in lib_dirs:
        for name in names:
            candidate = lib_dir / name
            if candidate.is_file() and candidate.stat().st_size > 0:
                return candidate
    raise SplitOptError(
        f"could not find any of {', '.join(names)} under {', '.join(str(d) for d in lib_dirs)}"
    )


def _resolve_tool(name: str) -> pathlib.Path:
    found = shutil.which(name)
    if found is None:
        raise SplitOptError(f"missing executable on PATH: {name}")
    return pathlib.Path(found)


_MINIMUM_ZIG_VERSION_RE = re.compile(r'\.minimum_zig_version\s*=\s*"([^"]+)"')
_LLVM_VERSION_RE = re.compile(r"version\s+([0-9]+\.[0-9]+\.[0-9]+[^\s]*)")
_VERSION_ZIG_RE = re.compile(r'^pub const version = "([^"]+)";', re.MULTILINE)


def _strip_zon_line_comment(line: str) -> str:
    in_string = False
    escaped = False
    for idx, ch in enumerate(line):
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch == "/" and idx + 1 < len(line) and line[idx + 1] == "/":
            return line[:idx]
    return line


def read_minimum_zig_version(repo_root: pathlib.Path) -> str:
    """Read `.minimum_zig_version` from `repo_root/build.zig.zon`."""
    zon_path = repo_root / "build.zig.zon"
    try:
        text = zig_text.read(zon_path)
    except OSError as error:
        raise SplitOptError(f"could not read {zon_path}: {error}") from error
    for raw_line in zig_text.lines(text):
        match = _MINIMUM_ZIG_VERSION_RE.search(_strip_zon_line_comment(raw_line))
        if match is not None:
            return match.group(1)
    raise SplitOptError(f"could not parse .minimum_zig_version from {zon_path}")


def _extract_llvm_version(text: str) -> str:
    match = _LLVM_VERSION_RE.search(text)
    if match is not None:
        return match.group(1)
    for line in text.splitlines():
        stripped = line.strip()
        if stripped:
            return stripped
    return "unknown"


def query_and_verify_toolchain(
    zig_path: pathlib.Path,
    opt_path: pathlib.Path,
    *,
    needs_zig: bool,
    repo_root: pathlib.Path,
    allow_unpinned: bool,
    env: dict[str, str] | None = None,
) -> tuple[str | None, str]:
    """Query `(zig_version, llvm_version)` and verify pinned versions unless `allow_unpinned`."""
    try:
        opt_out = _capture_stdout("opt --version", (opt_path, "--version"), env=env)
    except SplitOptError:
        if not allow_unpinned:
            raise
        opt_out = ""
    llvm_version = _extract_llvm_version(opt_out)
    if not allow_unpinned and PINNED_LLVM_VERSION not in opt_out:
        raise SplitOptError(
            f"expected pinned LLVM {PINNED_LLVM_VERSION} from {opt_path} --version, "
            f"got {llvm_version!r}"
        )

    zig_version: str | None = None
    if needs_zig:
        try:
            zig_out = _capture_stdout("zig version", (zig_path, "version"), env=env)
        except SplitOptError:
            if not allow_unpinned:
                raise
            zig_out = ""
        zig_lines = [line.strip() for line in zig_out.splitlines() if line.strip()]
        zig_version = zig_lines[0] if zig_lines else "unknown"
        if not allow_unpinned:
            expected_zig = read_minimum_zig_version(repo_root)
            if zig_version != expected_zig:
                raise SplitOptError(
                    f"expected pinned Zig {expected_zig} from build.zig.zon "
                    f"({zig_path} version returned {zig_version!r})"
                )

    return zig_version, llvm_version


def _read_app_version(repo_root: pathlib.Path) -> str | None:
    version_path = repo_root / "src" / "version.zig"
    if not version_path.is_file():
        return None
    try:
        text = zig_text.read(version_path)
    except OSError:
        return None
    match = _VERSION_ZIG_RE.search(text)
    return match.group(1) if match is not None else None


def _run_git_query(
    args: Sequence[str],
    *,
    repo_root: pathlib.Path,
    env: dict[str, str] | None,
) -> str | None:
    try:
        res = child_process.run(
            git_command(repo_root, *args),
            cwd=repo_root,
            env=clean_git_environment(os.environ if env is None else env),
            timeout_s=QUERY_TIMEOUT_SECONDS,
            text=True,
            errors="replace",
        )
    except (subprocess.TimeoutExpired, OSError):
        return None
    if res.returncode != 0:
        return None
    return (res.stdout or "").strip()


def _read_git_identity(
    repo_root: pathlib.Path,
    *,
    env: dict[str, str] | None,
) -> tuple[str | None, int]:
    """Return `(source_sha, build_number)` matching `build.zig:readBuildNumber`."""
    head = _run_git_query(("rev-parse", "HEAD"), repo_root=repo_root, env=env)
    source_sha = head if head else None
    if source_sha is None:
        return None, 0
    shallow = _run_git_query(
        ("rev-parse", "--is-shallow-repository"), repo_root=repo_root, env=env
    )
    if shallow != "false":
        return source_sha, 0
    count_raw = _run_git_query(
        ("rev-list", "--count", "--first-parent", "HEAD"), repo_root=repo_root, env=env
    )
    if count_raw is None:
        return source_sha, 0
    try:
        count = int(count_raw, 10)
    except ValueError:
        return source_sha, 0
    return source_sha, count if count >= 0 else 0


def _sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _emit_unoptimized_bitcode(
    zig: pathlib.Path,
    *,
    artifact: str,
    target: str,
    update_channel: str,
    work_dir: pathlib.Path,
    out_bc: pathlib.Path,
    repo_root: pathlib.Path,
    global_cache_dir: pathlib.Path | None = None,
    env: Mapping[str, str] | None = None,
) -> tuple[dict[str, float], dict[str, list[str]]]:
    ir_prefix = work_dir / "ir-prefix"
    ir_cache = work_dir / "ir-cache"
    child_env = zig_verbose.without_color(os.environ if env is None else env)

    pgso_ir_cmd = build_pgso_ir_argv(
        zig,
        artifact=artifact,
        target=target,
        update_channel=update_channel,
        ir_prefix=ir_prefix,
        ir_cache=ir_cache,
        global_cache_dir=global_cache_dir,
    )
    build_res, pgso_ir_s = _run_timed("pgso-ir", pgso_ir_cmd, cwd=repo_root, env=child_env)
    try:
        emit_cmd = list(
            unoptimized_bitcode_argv(build_res.stdout + "\n" + build_res.stderr, out_bc)
        )
    except PgsoError as error:
        raise SplitOptError(str(error)) from error

    if out_bc.exists():
        out_bc.unlink()
    _, emit_bc_s = _run_timed("emit-bc", emit_cmd, cwd=repo_root, env=child_env)
    if not out_bc.is_file() or out_bc.stat().st_size == 0:
        raise SplitOptError(f"emitted bitcode is missing or empty: {out_bc}")
    with out_bc.open("rb") as handle:
        magic = handle.read(4)
    if magic != BITCODE_MAGIC:
        raise SplitOptError(f"unexpected bitcode magic {magic!r} in {out_bc}")

    return (
        {"pgso_ir": pgso_ir_s, "emit_bc": emit_bc_s},
        {"pgso_ir": pgso_ir_cmd, "emit_bc": emit_cmd},
    )


def _discover_compiler_rt(
    zig: pathlib.Path,
    target: str,
    work_dir: pathlib.Path,
    *,
    env: dict[str, str] | None = None,
) -> tuple[pathlib.Path, float]:
    t0 = time.perf_counter()
    probe_c = work_dir / "runtime-probe.c"
    probe_o = work_dir / "runtime-probe.o"
    probe_bin = work_dir / "runtime-probe"
    try:
        probe_c.write_text("int main(void) { return 0; }\n", encoding="utf-8")
        _run_timed(
            "probe-rt-compile",
            (
                str(zig),
                "cc",
                "-c",
                "-target",
                target,
                "-O2",
                "-fno-unwind-tables",
                str(probe_c),
                "-o",
                str(probe_o),
            ),
            cwd=work_dir,
            env=env,
        )
        link_tail = (
            "-target",
            target,
            "-O2",
            "-fno-unwind-tables",
            "-Wl,-dead_strip",
            "-s",
            str(probe_o),
            "-o",
            str(probe_bin),
            "-lc",
        )
        probe_res, _ = _run_timed(
            "probe-rt-link",
            (str(zig), "cc", "-###", *link_tail),
            cwd=work_dir,
            env=env,
        )
        try:
            runtime = parse_compiler_runtime(
                probe_res.stdout + "\n" + probe_res.stderr,
                cwd=work_dir,
            )
        except PgsoError as error:
            raise SplitOptError(str(error)) from error
        if not runtime.is_file() or runtime.stat().st_size == 0:
            _run_timed("probe-rt-build", (str(zig), "cc", *link_tail), cwd=work_dir, env=env)
        if not runtime.is_file() or runtime.stat().st_size == 0:
            raise SplitOptError(f"compiler runtime archive is missing or empty: {runtime}")
        return runtime, round(time.perf_counter() - t0, 4)
    finally:
        for path in (probe_c, probe_o, probe_bin):
            try:
                path.unlink()
            except FileNotFoundError:
                pass


def build_macos_ld_argv(
    apple_ld: str | pathlib.Path,
    *,
    arch: str,
    min_macos: str,
    sdk_ver: str,
    sdk: str | pathlib.Path,
    map_path: pathlib.Path,
    obj_path: pathlib.Path,
    compiler_rt: pathlib.Path,
    output_path: pathlib.Path,
) -> list[str]:
    """Build Apple `ld` argv with `-lSystem` before `compiler_rt`.

    Passing `-lSystem` before `libcompiler_rt.a` ensures `_memcpy`, `_memmove`,
    and `_memset` resolve to `libSystem`'s SIMD `_platform_*` implementations
    rather than Zig's generic `compiler_rt` archive definitions.
    """
    return [
        str(apple_ld),
        "-arch",
        arch,
        "-platform_version",
        "macos",
        min_macos,
        sdk_ver,
        "-stack_size",
        MACOS_STACK_SIZE_HEX,
        "-syslibroot",
        str(sdk),
        "-dead_strip",
        "-e",
        "_main",
        "-deduplicate",
        # Rosetta 2's AOT translator (oahd) relies on LC_FUNCTION_STARTS to map
        # entry points for x86_64 binaries; stripping it drops indirect targets
        # and outlined stubs back to per-launch JIT (~6x slower `fx ask`).
        *(("-no_function_starts",) if arch != "x86_64" else ()),
        "-no_compact_unwind",
        "-no_adhoc_codesign",
        "-map",
        str(map_path),
        str(obj_path),
        "-lSystem",
        str(compiler_rt),
        "-o",
        str(output_path),
    ]


def _link_macos(
    zig: pathlib.Path,
    *,
    artifact: str,
    target: str,
    triple: str,
    obj_path: pathlib.Path,
    output_path: pathlib.Path,
    work_dir: pathlib.Path,
    env: dict[str, str] | None = None,
    keep_pre_strip: pathlib.Path | None = None,
) -> tuple[dict[str, float], dict[str, list[str]], dict[str, int], pathlib.Path]:
    if sys.platform != "darwin":
        raise SplitOptError(
            f"linking {target} requires a macOS host (pass --skip-link to stop after llc)"
        )
    xcrun = _resolve_tool("xcrun")
    strip = _resolve_tool("strip")
    codesign = _resolve_tool("codesign")
    apple_ld = _capture_stdout("Apple linker path", (xcrun, "--find", "ld"), env=env)
    sdk = _capture_stdout("macOS SDK path", (xcrun, "--sdk", "macosx", "--show-sdk-path"), env=env)
    sdk_ver = _capture_stdout(
        "macOS SDK version", (xcrun, "--sdk", "macosx", "--show-sdk-version"), env=env
    )
    min_macos = min_macos_from_triple(triple)
    arch = "arm64" if is_aarch64_target(target) else target.split("-", 1)[0]

    compiler_rt, probe_s = _discover_compiler_rt(zig, target, work_dir, env=env)
    map_path = work_dir / f"{artifact}.link.map"
    output_path.parent.mkdir(parents=True, exist_ok=True)

    ld_cmd = build_macos_ld_argv(
        apple_ld,
        arch=arch,
        min_macos=min_macos,
        sdk_ver=sdk_ver,
        sdk=sdk,
        map_path=map_path,
        obj_path=obj_path,
        compiler_rt=compiler_rt,
        output_path=output_path,
    )
    _, ld_s = _run_timed("ld", ld_cmd, cwd=work_dir, env=env)
    pre_strip_size = output_path.stat().st_size
    if keep_pre_strip is not None:
        keep_pre_strip.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(output_path, keep_pre_strip)

    strip_cmd = [str(strip), "-S", "-x", str(output_path)]
    _, strip_s = _run_timed("strip", strip_cmd, cwd=work_dir, env=env)

    codesign_cmd = [
        str(codesign),
        "--force",
        "--sign",
        "-",
        "--options",
        "linker-signed",
        "--pagesize",
        macos_sign_page_size(target),
        str(output_path),
    ]
    _, codesign_s = _run_timed("codesign", codesign_cmd, cwd=work_dir, env=env)

    return (
        {
            "probe_compiler_rt": probe_s,
            "ld": ld_s,
            "strip": strip_s,
            "codesign": codesign_s,
        },
        {"ld": ld_cmd, "strip": strip_cmd, "codesign": codesign_cmd},
        {"pre_strip_binary": pre_strip_size},
        map_path,
    )


def build_linux_zig_cc_argv(
    zig: str | pathlib.Path,
    *,
    target: str,
    obj_path: pathlib.Path,
    output_path: pathlib.Path,
    link_flags: Sequence[str],
    strip: bool = True,
) -> list[str]:
    """Build Linux `zig cc` link argv with optional `-s`."""
    argv = [
        str(zig),
        "cc",
        "-target",
        target,
        "-O2",
        "-fno-unwind-tables",
        "-Wl,--no-eh-frame-hdr",
        *link_flags,
    ]
    if strip:
        argv.append("-s")
    argv.extend([str(obj_path), "-o", str(output_path), "-lc"])
    return argv


def rewrite_linux_lld_argv(
    probe_output: str,
    *,
    probe_obj: str,
    probe_out: str,
    obj_path: str,
    output_path: str,
    strip: bool,
) -> list[str]:
    """Extract the final `ld.lld` command from `zig cc -###` and add `--icf=safe`."""
    if probe_obj == probe_out:
        raise SplitOptError("linux linker probe object and output paths must differ")
    tokens: list[str] | None = None
    for raw_line in reversed(probe_output.splitlines()):
        line = raw_line.strip()
        if "ld.lld" not in line or line.startswith("ld.lld:"):
            continue
        try:
            parsed = shlex.split(line)
        except ValueError:
            continue
        if parsed and os.path.basename(parsed[0]) == "ld.lld":
            tokens = parsed
            break
    if tokens is None:
        raise SplitOptError("zig cc -### did not emit an ld.lld link command")
    args = tokens[1:]
    if "-r" in args or "--relocatable" in args:
        raise SplitOptError("zig cc -### final ld.lld command is relocatable (-r)")
    obj_indices = [i for i, tok in enumerate(args) if tok == probe_obj]
    out_indices = [i for i, tok in enumerate(args) if tok == probe_out]
    if len(obj_indices) != 1 or (obj_indices[0] > 0 and args[obj_indices[0] - 1] in ("-o", "--output")):
        raise SplitOptError(f"expected probe object {probe_obj!r} exactly once in ld.lld args")
    if len(out_indices) != 1 or out_indices[0] == 0 or args[out_indices[0] - 1] not in ("-o", "--output"):
        raise SplitOptError(f"expected -o {probe_out!r} exactly once in ld.lld args")
    obj_idx, out_idx = obj_indices[0], out_indices[0]
    out_args: list[str] = []
    for i, tok in enumerate(args):
        if i == obj_idx:
            out_args.append(obj_path)
        elif i == out_idx:
            out_args.append(output_path)
        elif tok in ("--eh-frame-hdr", "--icf=all", "--icf=none") or (
            not strip and tok in ("-s", "--strip-all")
        ):
            continue
        else:
            out_args.append(tok)
    for flag in ("--gc-sections", "--no-eh-frame-hdr", "--icf=safe"):
        if flag not in out_args:
            out_args.append(flag)
    return out_args


def _resolve_linux_strip_tool(llvm_bin: pathlib.Path | None = None) -> pathlib.Path:
    if llvm_bin is not None:
        candidate = llvm_bin / "llvm-strip"
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    for candidate_name in ("llvm-strip", "strip"):
        found = shutil.which(candidate_name)
        if found is not None:
            return pathlib.Path(found)
    raise SplitOptError("missing executable under --llvm-bin or on PATH: llvm-strip or strip")


def _link_linux(
    zig: pathlib.Path,
    *,
    target: str,
    obj_path: pathlib.Path,
    output_path: pathlib.Path,
    work_dir: pathlib.Path,
    llvm_bin: pathlib.Path | None = None,
    env: dict[str, str] | None = None,
    keep_pre_strip: pathlib.Path | None = None,
) -> tuple[dict[str, float], dict[str, list[str]], dict[str, int]]:
    if not sys.platform.startswith("linux"):
        raise SplitOptError(
            f"linking {target} requires a Linux host (pass --skip-link to stop after llc)"
        )

    output_path.parent.mkdir(parents=True, exist_ok=True)
    if keep_pre_strip is not None:
        if output_path.resolve() == keep_pre_strip.resolve():
            raise SplitOptError(f"--output must not collide with pre-strip path: {keep_pre_strip}")
        keep_pre_strip.parent.mkdir(parents=True, exist_ok=True)
        link_out = keep_pre_strip
    else:
        link_out = output_path
    strip_in_link = keep_pre_strip is None

    # Zig 0.17.1 `zig cc` rejects `--icf=safe`, and `zig cc -###` still runs the
    # link, so probe on a tiny stub object and invoke `zig ld.lld` directly.
    probe_c = work_dir / f"{_LINUX_ICF_PROBE_STEM}.c"
    probe_o = work_dir / f"{_LINUX_ICF_PROBE_STEM}.o"
    probe_out = work_dir / f"{_LINUX_ICF_PROBE_STEM}.out"
    try:
        probe_t0 = time.perf_counter()
        probe_c.write_text("int main(void) { return 0; }\n", encoding="utf-8")
        _run_timed(
            "probe-linux-ld-compile",
            (str(zig), "cc", "-c", "-target", target, "-O2", "-fno-unwind-tables", str(probe_c), "-o", str(probe_o)),
            cwd=work_dir,
            env=env,
        )
        probe_cc_cmd = build_linux_zig_cc_argv(
            zig,
            target=target,
            obj_path=probe_o,
            output_path=probe_out,
            link_flags=ZIG_CC_LINK_FLAGS,
            strip=strip_in_link,
        )
        probe_res, _ = _run_timed(
            "probe-linux-ld",
            (probe_cc_cmd[0], probe_cc_cmd[1], "-###", *probe_cc_cmd[2:]),
            cwd=work_dir,
            env=env,
            timeout_s=900.0,
        )
        probe_s = round(time.perf_counter() - probe_t0, 4)
        lld_args = rewrite_linux_lld_argv(
            f"{probe_res.stdout or ''}\n{probe_res.stderr or ''}",
            probe_obj=str(probe_o),
            probe_out=str(probe_out),
            obj_path=str(obj_path),
            output_path=str(link_out),
            strip=strip_in_link,
        )
        link_cmd = [str(zig), "ld.lld", *lld_args]
        _, link_s = _run_timed("link", link_cmd, cwd=work_dir, env=env, timeout_s=900.0)
    finally:
        for path in (probe_c, probe_o, probe_out):
            path.unlink(missing_ok=True)

    if keep_pre_strip is not None:
        pre_strip_size = _require_nonempty_file(keep_pre_strip, "pre-strip executable")
        output_path.unlink(missing_ok=True)
        shutil.copy2(keep_pre_strip, output_path)
        strip_tool = _resolve_linux_strip_tool(llvm_bin)
        strip_cmd = [str(strip_tool), "--strip-all", str(output_path)]
        _, strip_s = _run_timed("strip", strip_cmd, cwd=work_dir, env=env)
        _require_nonempty_file(output_path, "stripped executable")
        return (
            {"probe_linux_ld": probe_s, "link": link_s, "strip": strip_s},
            {"link": link_cmd, "strip": strip_cmd},
            {"pre_strip_binary": pre_strip_size},
        )

    _require_nonempty_file(output_path, "stripped executable")
    return ({"probe_linux_ld": probe_s, "link": link_s}, {"link": link_cmd}, {})


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="split_opt_build.py",
        description="Build an fx artifact with profile-free Hot -O3 / Cold -Oz (or -Os) ReleaseSafe optimization.",
    )
    parser.add_argument(
        "--artifact",
        choices=ARTIFACTS,
        default="fx",
        help="Artifact to build (default: fx).",
    )
    parser.add_argument(
        "--target",
        default=DEFAULT_TARGET,
        help=f"Zig target triple (default: {DEFAULT_TARGET}).",
    )
    parser.add_argument(
        "--update-channel",
        choices=UPDATE_CHANNELS,
        default="stable",
        help="Update channel passed to zig build pgso-ir (default: stable).",
    )
    parser.add_argument(
        "--output",
        type=pathlib.Path,
        default=None,
        help="Output binary path (default: <work-dir>/<artifact-binary>).",
    )
    parser.add_argument(
        "--work-dir",
        type=pathlib.Path,
        default=None,
        help="Working directory for intermediate files and summary.json.",
    )
    parser.add_argument(
        "--cold-mode",
        choices=COLD_MODES,
        default="oz",
        help="Cold function attribute mode: oz (minsize+cold) or os (optsize).",
    )
    parser.add_argument(
        "--cold-machine-outliner",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="Enable LLVM machine outliner flags (plus homogeneous prolog/epilog on aarch64; "
        "conservative-pgo on x86_64; default: enabled on aarch64 and x86_64).",
    )
    parser.add_argument(
        "--outliner-suffix",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="Run AArch64 outliner suffix sharing, cold jump-table outlining, and "
        "prologue frame fusion on assembly via llvm-dis/llc -filetype=asm/llvm-mc "
        "(default: enabled on aarch64, disabled on non-aarch64; aarch64 targets only).",
    )
    parser.add_argument(
        "--cold-frame-guard",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Attach noinline pre-opt to cold functions exceeding --cold-frame-max-alloca "
        "or --cold-frame-max-insns (default: enabled).",
    )
    parser.add_argument(
        "--cold-frame-max-alloca",
        type=int,
        default=DEFAULT_COLD_FRAME_MAX_ALLOCA,
        help="Static alloca byte threshold for --cold-frame-guard "
        f"(default: {DEFAULT_COLD_FRAME_MAX_ALLOCA}).",
    )
    parser.add_argument(
        "--cold-frame-max-insns",
        type=int,
        default=DEFAULT_COLD_FRAME_MAX_INSNS,
        help="Instruction count threshold for --cold-frame-guard "
        f"(default: {DEFAULT_COLD_FRAME_MAX_INSNS}).",
    )
    parser.add_argument(
        "--cool-cold-std",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Post-opt, remove nooutline and tag surviving strictly cold-only std_neutral "
        "functions for size + cold (default: enabled).",
    )
    parser.add_argument(
        "--data-size-passes",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Run post-opt profile-free ir_size and ir_merge_similar passes (default: enabled).",
    )
    parser.add_argument(
        "--no-compact-error-names",
        action="store_true",
        help="Skip the compact-error-names pass for faster builds (~49s savings on fx).",
    )
    parser.add_argument(
        "--compress-cold-rodata",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="Enable compress-cold-rodata on fx artifacts (default: enabled).",
    )
    parser.add_argument(
        "--rodata-exclude-functions",
        type=pathlib.Path,
        default=None,
        help="Function exclude list passed via --exclude-functions to compress-cold-rodata.",
    )
    parser.add_argument(
        "--rodata-exclude-prefixes",
        type=pathlib.Path,
        default=DEFAULT_RODATA_EXCLUDE_PREFIXES,
        help="Prefix/exact rule file expanded into --exclude-functions for compress-cold-rodata "
        f"(default: {DEFAULT_RODATA_EXCLUDE_PREFIXES}).",
    )
    parser.add_argument(
        "--hot-prefixes",
        type=pathlib.Path,
        default=DEFAULT_HOT_PREFIXES,
        help=f"Hot prefix/exact rule file (default: {DEFAULT_HOT_PREFIXES}).",
    )
    parser.add_argument(
        "--std-neutral",
        type=pathlib.Path,
        default=DEFAULT_STD_NEUTRAL,
        help=f"Std-neutral prefix rule file (default: {DEFAULT_STD_NEUTRAL}).",
    )
    parser.add_argument(
        "--reuse-bc",
        type=pathlib.Path,
        default=None,
        help="Reuse an existing unoptimized ReleaseSafe LLVM bitcode file instead of running zig build pgso-ir.",
    )
    parser.add_argument(
        "--skip-link",
        action="store_true",
        help="Stop after compiling the object file with llc.",
    )
    parser.add_argument(
        "--keep-obj",
        type=pathlib.Path,
        default=None,
        help="Copy the compiled object file to this path (e.g. for check_forbidden_symbols.py).",
    )
    parser.add_argument(
        "--keep-pre-strip",
        action="store_true",
        help="Keep the unstripped linked binary at <work-dir>/<artifact>.pre-strip "
        "(e.g. for --check-startup-inflate, gdb, or check_split_opt_artifact --init --write).",
    )
    parser.add_argument(
        "--llvm-bin",
        default=None,
        help=f"Directory containing LLVM tools (default: {HOMEBREW_LLVM_BIN} if present, else PATH).",
    )
    parser.add_argument(
        "--enforce-artifact",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="Run check_split_opt_artifact after linking when --artifact=fx, --skip-link is "
        "unset, and --target is in scripts/split_opt_artifact_baseline.json (default: auto).",
    )
    parser.add_argument(
        "--zig",
        default="zig",
        help="Path or name of the zig executable (default: zig).",
    )
    parser.add_argument(
        "--global-cache-dir",
        type=pathlib.Path,
        default=None,
        help="Global Zig cache directory (passed to zig build pgso-ir and exported as ZIG_GLOBAL_CACHE_DIR).",
    )
    parser.add_argument(
        "--require-oauth-secret",
        action="store_true",
        default=False,
        help="Fail immediately unless FX_GOOGLE_OAUTH_CLIENT_SECRET is set and non-empty.",
    )
    parser.add_argument(
        "--allow-unpinned-toolchain",
        action="store_true",
        default=False,
        help="Skip Zig/LLVM pinned version verification (for unit tests only).",
    )
    return parser


def _default_enforce_artifact(artifact: str, skip_link: bool, target: str) -> bool:
    return (
        artifact == "fx"
        and not skip_link
        and check_split_opt_artifact.target_in_baseline(target)
    )


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not (is_macos_target(args.target) or is_linux_target(args.target)):
        parser.error(f"unsupported target {args.target!r}: expected <arch>-macos or <arch>-linux")
    supports_outliner = is_aarch64_target(args.target) or is_x86_64_target(args.target)
    if args.cold_machine_outliner is None:
        args.cold_machine_outliner = supports_outliner
    elif args.cold_machine_outliner and not supports_outliner:
        parser.error(
            f"--cold-machine-outliner is only supported on aarch64 and x86_64 targets (got {args.target})"
        )
    if args.outliner_suffix is None:
        args.outliner_suffix = is_aarch64_target(args.target)
    elif args.outliner_suffix and not is_aarch64_target(args.target):
        parser.error(
            f"--outliner-suffix is only supported on aarch64 targets (got {args.target})"
        )
    if args.cold_frame_max_alloca < 1:
        parser.error("--cold-frame-max-alloca must be >= 1")
    if args.cold_frame_max_insns < 1:
        parser.error("--cold-frame-max-insns must be >= 1")
    if args.enforce_artifact is None:
        args.enforce_artifact = _default_enforce_artifact(
            args.artifact, args.skip_link, args.target
        )
    elif args.enforce_artifact and args.skip_link:
        parser.error("--enforce-artifact cannot be used with --skip-link")
    if args.keep_pre_strip and args.skip_link:
        parser.error("--keep-pre-strip cannot be used with --skip-link")
    return args


def _require_nonempty_file(path: pathlib.Path, label: str) -> int:
    if not path.is_file():
        raise SplitOptError(f"{label} is missing: {path}")
    size = path.stat().st_size
    if size == 0:
        raise SplitOptError(f"{label} is empty: {path}")
    return size


def _compile_object_with_outliner_suffix(
    codegen_bc: pathlib.Path,
    obj_path: pathlib.Path,
    work_dir: pathlib.Path,
    *,
    artifact: str,
    target: str,
    triple: str,
    cpu: str,
    cold_machine_outliner: bool,
    llvm_dis_path: pathlib.Path,
    llc_path: pathlib.Path,
    llvm_mc_path: pathlib.Path,
    env: dict[str, str],
) -> tuple[
    dict[str, float],
    dict[str, list[str]],
    dict[str, int],
    dict[str, Any],
    pathlib.Path,
    pathlib.Path,
    pathlib.Path,
]:
    """Emit `obj_path` via `llvm-dis`, `llc -filetype=asm`, `outliner_suffix`, and `llvm-mc`.

    Calls `scripts.split_opt.outliner_suffix.rewrite_assembly` and (on macOS)
    `verify_macho_cold_symbols` directly in-process (`outliner_suffix.py` has
    no CLI). Passes the same resolved `(triple, cpu)` used for `llc -filetype=asm`
    to `llvm-mc -filetype=obj`.
    """
    is_macos = is_macos_target(target)
    ir_path = work_dir / f"{artifact}.ll"
    asm_path = work_dir / f"{artifact}.s"
    opt_asm_path = work_dir / f"{artifact}.opt.s"

    dis_cmd = build_llvm_dis_argv(llvm_dis_path, codegen_bc, ir_path)
    _, dis_s = _run_timed("llvm-dis", dis_cmd, cwd=work_dir, env=env)
    ir_size = _require_nonempty_file(ir_path, "disassembled LLVM IR")

    llc_asm_cmd = build_llc_argv(
        llc_path,
        codegen_bc,
        asm_path,
        triple=triple,
        cpu=cpu,
        target=target,
        cold_machine_outliner=cold_machine_outliner,
        filetype="asm",
    )
    _, llc_asm_s = _run_timed("llc-asm", llc_asm_cmd, cwd=work_dir, env=env)
    asm_size = _require_nonempty_file(asm_path, "assembly output")

    osfx_t0 = time.perf_counter()
    try:
        raw_summary = split_opt_outliner_suffix.rewrite_assembly(
            asm_path,
            opt_asm_path,
            is_macos=is_macos,
            ir_path=ir_path,
        )
    except (split_opt_outliner_suffix.OutlinerSuffixError, PgsoError) as error:
        raise SplitOptError(f"outliner-suffix failed: {error}") from error
    osfx_s = round(time.perf_counter() - osfx_t0, 4)
    osfx_summary: dict[str, Any] = dict(raw_summary)
    if "expected_cold_symbols" not in osfx_summary:
        raise SplitOptError("outliner-suffix summary missing expected_cold_symbols")
    expected_cold = {str(sym) for sym in osfx_summary.pop("expected_cold_symbols")}
    opt_asm_size = _require_nonempty_file(opt_asm_path, "rewritten assembly output")
    print(
        f"[outliner-suffix] applied={osfx_summary.get('applied')} "
        f"rewritten_helpers={osfx_summary.get('rewritten_helpers', 0)} "
        f"jt_helpers={osfx_summary.get('jt_helpers', 0)} "
        f"prolog_helpers={osfx_summary.get('prolog_helpers', 0)} "
        f"saved_bytes_est={osfx_summary.get('saved_text_bytes_estimate', 0)} "
        f"wall={osfx_s:.3f}s",
        flush=True,
    )

    mc_cmd = build_llvm_mc_argv(
        llvm_mc_path,
        opt_asm_path,
        obj_path,
        triple=triple,
        cpu=cpu,
    )
    _, mc_s = _run_timed("llvm-mc", mc_cmd, cwd=work_dir, env=env)
    _require_nonempty_file(obj_path, "assembled object file")

    if is_macos:
        try:
            split_opt_outliner_suffix.verify_macho_cold_symbols(obj_path, expected=expected_cold)
        except (split_opt_outliner_suffix.OutlinerSuffixError, PgsoError) as error:
            obj_path.unlink(missing_ok=True)
            raise SplitOptError(
                f"outliner-suffix Mach-O cold symbol verification failed: {error}"
            ) from error

    return (
        {
            "llvm_dis": dis_s,
            "llc_asm": llc_asm_s,
            "outliner_suffix": osfx_s,
            "llvm_mc": mc_s,
        },
        {
            "llvm_dis": dis_cmd,
            "llc_asm": llc_asm_cmd,
            "llvm_mc": mc_cmd,
        },
        {
            "codegen_ll": ir_size,
            "asm": asm_size,
            "opt_asm": opt_asm_size,
        },
        osfx_summary,
        ir_path,
        asm_path,
        opt_asm_path,
    )


def run_build(args: argparse.Namespace, *, repo_root: pathlib.Path = REPO_ROOT) -> dict[str, Any]:
    total_t0 = time.perf_counter()
    if getattr(args, "require_oauth_secret", False) and not (
        os.environ.get("FX_GOOGLE_OAUTH_CLIENT_SECRET") or ""
    ).strip():
        raise SplitOptError(
            "--require-oauth-secret requires a non-empty FX_GOOGLE_OAUTH_CLIENT_SECRET environment variable"
        )
    if args.outliner_suffix and not is_aarch64_target(args.target):
        raise SplitOptError(
            f"--outliner-suffix is only supported on aarch64 targets (got {args.target})"
        )
    work_dir = (
        args.work_dir.expanduser().resolve()
        if args.work_dir is not None
        else pathlib.Path(tempfile.mkdtemp(prefix=f"fx-split-opt-{args.artifact}-")).resolve()
    )
    work_dir.mkdir(parents=True, exist_ok=True)
    raw_global_cache = getattr(args, "global_cache_dir", None)
    global_cache_dir = (
        raw_global_cache.expanduser().resolve() if raw_global_cache is not None else None
    )
    base_scratch_env = build_scratch_env(work_dir)
    scratch_env = strip_build_secrets(base_scratch_env)
    emit_env = dict(base_scratch_env) if args.artifact == "fx" else dict(scratch_env)
    if global_cache_dir is not None:
        global_cache_str = str(global_cache_dir)
        emit_env["ZIG_GLOBAL_CACHE_DIR"] = global_cache_str
        scratch_env["ZIG_GLOBAL_CACHE_DIR"] = global_cache_str

    rodata_exclude = (
        args.rodata_exclude_functions.expanduser().resolve()
        if args.rodata_exclude_functions is not None
        else None
    )
    rodata_exclude_prefixes = (
        args.rodata_exclude_prefixes.expanduser().resolve()
        if args.rodata_exclude_prefixes is not None
        else None
    )

    output_path: pathlib.Path | None = None
    if not args.skip_link:
        output_path = (
            args.output.expanduser().resolve()
            if args.output is not None
            else work_dir / ARTIFACT_BINARIES[args.artifact]
        )

    hot_rules = load_rules(args.hot_prefixes)
    std_rules = load_rules(args.std_neutral)

    llvm_bin = resolve_llvm_bin(args.llvm_bin)
    opt_path = resolve_llvm_tool(llvm_bin, "opt")
    llc_path = resolve_llvm_tool(llvm_bin, "llc")
    llvm_dis_path = resolve_llvm_tool(llvm_bin, "llvm-dis") if args.outliner_suffix else None
    llvm_mc_path = resolve_llvm_tool(llvm_bin, "llvm-mc") if args.outliner_suffix else None
    libllvm_path = resolve_libllvm(llvm_bin, opt_path, env=scratch_env)

    needs_zig = args.reuse_bc is None or not args.skip_link
    zig_path = _resolve_tool(args.zig) if needs_zig else pathlib.Path(args.zig)
    zig_version, llvm_version = query_and_verify_toolchain(
        zig_path,
        opt_path,
        needs_zig=needs_zig,
        repo_root=repo_root,
        allow_unpinned=bool(getattr(args, "allow_unpinned_toolchain", False)),
        env=scratch_env,
    )

    timings: dict[str, float] = {}
    commands: dict[str, list[str]] = {}
    sizes: dict[str, int] = {}

    if args.reuse_bc is not None:
        in_bc = args.reuse_bc.expanduser().resolve()
        if not in_bc.is_file() or in_bc.stat().st_size == 0:
            raise SplitOptError(f"--reuse-bc file is missing or empty: {in_bc}")
    else:
        in_bc = work_dir / f"{args.artifact}.unopt.bc"
        emit_timings, emit_commands = _emit_unoptimized_bitcode(
            zig_path,
            artifact=args.artifact,
            target=args.target,
            update_channel=args.update_channel,
            work_dir=work_dir,
            out_bc=in_bc,
            repo_root=repo_root,
            global_cache_dir=global_cache_dir,
            env=emit_env,
        )
        timings.update(emit_timings)
        commands.update(emit_commands)
    sizes["input_bc"] = in_bc.stat().st_size

    annotated_bc = work_dir / f"{args.artifact}.annotated.bc"
    ann_t0 = time.perf_counter()
    annotation = annotate_bitcode(
        in_bc,
        annotated_bc,
        hot_rules,
        std_rules,
        libllvm_path=libllvm_path,
        cold_mode=args.cold_mode,
        cold_frame_guard=args.cold_frame_guard,
        cold_frame_max_alloca=args.cold_frame_max_alloca,
        cold_frame_max_insns=args.cold_frame_max_insns,
    )
    timings["annotate"] = round(time.perf_counter() - ann_t0, 4)
    sizes["annotated_bc"] = annotated_bc.stat().st_size
    cold_frame_guarded = int(annotation.get("cold_frame_guarded", 0))
    print(
        f"[annotate] total={annotation['total_defined']} hot={annotation['hot']} "
        f"std_neutral={annotation['std_neutral']} cold={annotation['cold']} "
        f"cold_noinline={annotation['cold_noinline']} "
        f"cold_frame_guarded={cold_frame_guarded} "
        f"already_cold={annotation['already_cold']} skipped={annotation['skipped']} "
        f"wall={timings['annotate']:.3f}s",
        flush=True,
    )

    triple, cpu = resolve_triple_and_cpu(args.target, str(annotation.get("module_triple", "")))

    opt_bc = work_dir / f"{args.artifact}.opt.bc"
    opt_cmd = build_opt_argv(opt_path, annotated_bc, opt_bc)
    _, timings["opt"] = _run_timed("opt", opt_cmd, cwd=work_dir, env=scratch_env)
    commands["opt"] = opt_cmd
    sizes["opt_bc"] = opt_bc.stat().st_size

    post_opt_bc = opt_bc
    cooled_bc: pathlib.Path | None = None
    cool_stats: dict[str, int] = {
        "candidates": 0,
        "cooled_std_neutral": 0,
        "pinned_std_neutral": 0,
    }
    if args.cool_cold_std:
        cooled_bc = work_dir / f"{args.artifact}.cooled.bc"
        cool_t0 = time.perf_counter()
        cool_stats = cool_cold_only_std_neutral(
            opt_bc,
            cooled_bc,
            hot_rules,
            std_rules,
            libllvm_path=libllvm_path,
            cold_mode=args.cold_mode,
        )
        timings["cool_cold_std"] = round(time.perf_counter() - cool_t0, 4)
        sizes["cooled_bc"] = cooled_bc.stat().st_size
        print(
            f"[cool-cold-std] candidates={cool_stats['candidates']} "
            f"cooled={cool_stats['cooled_std_neutral']} "
            f"pinned={cool_stats['pinned_std_neutral']} "
            f"wall={timings['cool_cold_std']:.3f}s",
            flush=True,
        )
        post_opt_bc = cooled_bc

    codegen_bc = post_opt_bc
    data_size_passes: list[dict[str, Any]] = []
    rodata_exclude_count = 0
    if args.data_size_passes:
        codegen_bc, data_size_passes, pass_cmds = run_data_size_passes(
            post_opt_bc,
            work_dir,
            artifact=args.artifact,
            opt_path=opt_path,
            libllvm_path=libllvm_path,
            cold_machine_outliner=args.cold_machine_outliner,
            target=args.target,
            compact_error_names=not args.no_compact_error_names,
            compress_cold_rodata=args.compress_cold_rodata,
            rodata_exclude_functions=rodata_exclude,
            rodata_exclude_prefixes=rodata_exclude_prefixes,
            repo_root=repo_root,
            env=scratch_env,
        )
        commands.update(pass_cmds)
        data_size_total = 0.0
        for record in data_size_passes:
            timings[f"data_size.{record['name']}"] = record["wall_s"]
            sizes[f"data_size.{record['name']}_bc"] = record["bc_size_bytes"]
            data_size_total += record["wall_s"]
            if "rodata_exclude_count" in record:
                rodata_exclude_count = int(record["rodata_exclude_count"])
        timings["data_size_total"] = round(data_size_total, 4)
    if is_linux_target(args.target):
        # Promote Zig `private` functions to `internal` linkage on ELF right before
        # codegen so `.symtab` records `STT_FUNC` entries instead of unnamed `.L*` sections.
        named_bc = work_dir / f"{args.artifact}.name-functions.bc"
        name_cmd = build_ir_size_argv(
            "name-functions",
            codegen_bc,
            named_bc,
            libllvm_path=libllvm_path,
        )
        try:
            name_res, name_wall_s = _run_timed(
                "name-functions",
                name_cmd,
                cwd=repo_root,
                env=scratch_env,
                timeout_s=DATA_SIZE_PASS_TIMEOUT_SECONDS,
            )
            named_size = _require_nonempty_file(named_bc, "name-functions output bitcode")
        except BaseException:
            named_bc.unlink(missing_ok=True)
            raise
        name_summary: Any = None
        name_stdout = (name_res.stdout or "").strip()
        if name_stdout:
            try:
                name_summary = json.loads(name_stdout)
            except json.JSONDecodeError:
                name_summary = None
        data_size_passes.append(
            {
                "name": "name-functions",
                "wall_s": name_wall_s,
                "bc_size_bytes": named_size,
                "output_bc": str(named_bc),
                "summary": name_summary,
            }
        )
        commands["data_size.name-functions"] = name_cmd
        timings["data_size.name-functions"] = name_wall_s
        sizes["data_size.name-functions_bc"] = named_size
        codegen_bc = named_bc
    sizes["codegen_bc"] = codegen_bc.stat().st_size

    ir_path: pathlib.Path | None = None
    asm_path: pathlib.Path | None = None
    opt_asm_path: pathlib.Path | None = None
    outliner_suffix_summary: dict[str, Any] | None = None
    obj_path = work_dir / f"{args.artifact}.o"
    if args.outliner_suffix:
        if llvm_dis_path is None or llvm_mc_path is None:
            raise SplitOptError(
                "llvm-dis and llvm-mc must be resolved when --outliner-suffix is enabled"
            )
        (
            osfx_timings,
            osfx_commands,
            osfx_sizes,
            outliner_suffix_summary,
            ir_path,
            asm_path,
            opt_asm_path,
        ) = _compile_object_with_outliner_suffix(
            codegen_bc,
            obj_path,
            work_dir,
            artifact=args.artifact,
            target=args.target,
            triple=triple,
            cpu=cpu,
            cold_machine_outliner=args.cold_machine_outliner,
            llvm_dis_path=llvm_dis_path,
            llc_path=llc_path,
            llvm_mc_path=llvm_mc_path,
            env=scratch_env,
        )
        timings.update(osfx_timings)
        commands.update(osfx_commands)
        sizes.update(osfx_sizes)
    else:
        llc_cmd = build_llc_argv(
            llc_path,
            codegen_bc,
            obj_path,
            triple=triple,
            cpu=cpu,
            target=args.target,
            cold_machine_outliner=args.cold_machine_outliner,
        )
        _, timings["llc"] = _run_timed("llc", llc_cmd, cwd=work_dir, env=scratch_env)
        commands["llc"] = llc_cmd
    sizes["object"] = obj_path.stat().st_size

    kept_obj: pathlib.Path | None = None
    if args.keep_obj is not None:
        kept_obj = args.keep_obj.expanduser().resolve()
        kept_obj.parent.mkdir(parents=True, exist_ok=True)
        if kept_obj != obj_path.resolve():
            shutil.copy2(obj_path, kept_obj)

    enforce_artifact = getattr(args, "enforce_artifact", None)
    if enforce_artifact is None:
        enforce_artifact = _default_enforce_artifact(args.artifact, args.skip_link, args.target)
    keep_pre_strip = bool(getattr(args, "keep_pre_strip", False))
    pre_strip_path = (
        work_dir / f"{args.artifact}.pre-strip"
        if ((enforce_artifact or keep_pre_strip) and output_path is not None)
        else None
    )
    if (
        pre_strip_path is not None
        and output_path is not None
        and output_path.resolve() == pre_strip_path.resolve()
    ):
        raise SplitOptError(f"--output must not collide with pre-strip path: {pre_strip_path}")

    link_map: pathlib.Path | None = None
    try:
        if output_path is not None:
            if is_macos_target(args.target):
                link_kwargs: dict[str, Any] = {}
                if pre_strip_path is not None:
                    link_kwargs["keep_pre_strip"] = pre_strip_path
                link_timings, link_cmds, link_sizes, link_map = _link_macos(
                    zig_path,
                    artifact=args.artifact,
                    target=args.target,
                    triple=triple,
                    obj_path=obj_path,
                    output_path=output_path,
                    work_dir=work_dir,
                    env=scratch_env,
                    **link_kwargs,
                )
                timings.update(link_timings)
                commands.update(link_cmds)
                sizes.update(link_sizes)
            else:
                linux_link_timings, linux_link_cmds, linux_link_sizes = _link_linux(
                    zig_path,
                    target=args.target,
                    obj_path=obj_path,
                    output_path=output_path,
                    work_dir=work_dir,
                    llvm_bin=llvm_bin,
                    env=scratch_env,
                    keep_pre_strip=pre_strip_path,
                )
                timings.update(linux_link_timings)
                commands.update(linux_link_cmds)
                sizes.update(linux_link_sizes)
            sizes["output_binary"] = output_path.stat().st_size

        timings["total"] = round(time.perf_counter() - total_t0, 4)
        source_sha, build_number = _read_git_identity(repo_root, env=scratch_env)
        output_sha256 = _sha256_file(output_path) if output_path is not None else None

        summary: dict[str, Any] = {
            "artifact": args.artifact,
            "target": args.target,
            "triple": triple,
            "cpu": cpu,
            "update_channel": args.update_channel,
            "optimize": OPTIMIZE_MODE,
            "app_version": _read_app_version(repo_root),
            "source_sha": source_sha,
            "git_commit": source_sha,
            "build_number": build_number,
            "zig_version": zig_version,
            "llvm_version": llvm_version,
            "host_arch": platform.machine(),
            "output_sha256": output_sha256,
            "cold_mode": args.cold_mode,
            "cold_machine_outliner": args.cold_machine_outliner,
            "outliner_suffix": bool(args.outliner_suffix),
            "cold_frame_guard": args.cold_frame_guard,
            "cold_frame_max_alloca": args.cold_frame_max_alloca,
            "cold_frame_max_insns": args.cold_frame_max_insns,
            "cold_frame_guarded": cold_frame_guarded,
            "cool_cold_std": args.cool_cold_std,
            "cooled_std_neutral": int(cool_stats.get("cooled_std_neutral", 0)),
            "pinned_std_neutral": int(cool_stats.get("pinned_std_neutral", 0)),
            "data_size_passes_enabled": args.data_size_passes,
            "compact_error_names": bool(
                args.data_size_passes and args.artifact == "fx" and not args.no_compact_error_names
            ),
            "compress_cold_rodata": bool(
                args.data_size_passes and args.artifact == "fx" and args.compress_cold_rodata
            ),
            "rodata_exclude_count": rodata_exclude_count,
            "skip_link": args.skip_link,
            "work_dir": str(work_dir),
            "inputs": {
                "hot_prefixes": str(args.hot_prefixes),
                "std_neutral": str(args.std_neutral),
                "reuse_bc": str(args.reuse_bc) if args.reuse_bc is not None else None,
                "input_bc": str(in_bc),
                "rodata_exclude_functions": (
                    str(rodata_exclude) if rodata_exclude is not None else None
                ),
                "rodata_exclude_prefixes": (
                    str(rodata_exclude_prefixes) if rodata_exclude_prefixes is not None else None
                ),
            },
            "outputs": {
                "annotated_bc": str(annotated_bc),
                "opt_bc": str(opt_bc),
                "cooled_bc": str(cooled_bc) if cooled_bc is not None else None,
                "codegen_bc": str(codegen_bc),
                "codegen_ll": str(ir_path) if ir_path is not None else None,
                "asm": str(asm_path) if asm_path is not None else None,
                "opt_asm": str(opt_asm_path) if opt_asm_path is not None else None,
                "object": str(obj_path),
                "kept_object": str(kept_obj) if kept_obj is not None else None,
                "binary": str(output_path) if output_path is not None else None,
                "pre_strip_binary": (
                    str(pre_strip_path)
                    if (pre_strip_path is not None and keep_pre_strip and pre_strip_path.is_file())
                    else None
                ),
                "link_map": str(link_map) if link_map is not None else None,
            },
            "sizes_bytes": sizes,
            "timings_s": timings,
            "data_size_passes": data_size_passes,
            "outliner_suffix_summary": outliner_suffix_summary,
            "annotation": annotation,
            "commands": commands,
        }
        summary_path = work_dir / "summary.json"
        summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

        if enforce_artifact and output_path is not None:
            enforce_t0 = time.perf_counter()
            unstripped = (
                pre_strip_path
                if (pre_strip_path is not None and pre_strip_path.is_file())
                else None
            )
            check_object = (
                None if (is_linux_target(args.target) and unstripped is not None) else obj_path
            )
            saved_secrets = {
                key: os.environ.pop(key) for key in BUILD_SECRET_ENV_VARS if key in os.environ
            }
            try:
                try:
                    report = check_split_opt_artifact.check(
                        target=args.target,
                        binary=output_path,
                        object_path=check_object,
                        summary_path=summary_path,
                        link_map=link_map,
                        unstripped_binary=unstripped,
                        mode="split-opt",
                        llvm_bin=llvm_bin,
                    )
                except check_split_opt_artifact.ArtifactError as error:
                    raise SplitOptError(f"artifact enforcement failed: {error}") from error
            finally:
                for key, value in saved_secrets.items():
                    os.environ[key] = value
            enforce_s = round(time.perf_counter() - enforce_t0, 4)
            if not report.ok:
                raise SplitOptError(
                    "artifact enforcement failed:\n"
                    + check_split_opt_artifact.format_violations(report.violations)
                )
            print(f"[enforce-artifact] ok wall={enforce_s:.3f}s", flush=True)
    finally:
        if pre_strip_path is not None and not keep_pre_strip:
            try:
                pre_strip_path.unlink()
            except FileNotFoundError:
                pass
    return summary


def main(argv: Sequence[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        summary = run_build(args)
    except (SplitOptError, OSError, ValueError) as error:
        show_error(PROGRAM, error)
        return 1
    out_size = summary["sizes_bytes"].get("output_binary")
    size_note = f" output={out_size:,} B" if out_size is not None else " (skip-link)"
    print(
        f"done: artifact={summary['artifact']} target={summary['target']}{size_note} "
        f"total={summary['timings_s']['total']:.3f}s summary={summary['work_dir']}/summary.json",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
