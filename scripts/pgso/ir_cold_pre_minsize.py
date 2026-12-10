#!/usr/bin/env python3
"""Single-module cold pre-minsize IR and profile helpers for PGSO.

    ir_cold_pre_minsize.py --libllvm <libLLVM> inspect <in.bc>
    ir_cold_pre_minsize.py --libllvm <libLLVM> mark-cold --functions <list> <in.bc> <out.bc>
    ir_cold_pre_minsize.py rename-profile --drop-functions <list> <in.proftext> <out.proftext>

Marks known-cold functions `minsize` + `cold` on the post-preparation module
before `PreInliner` and `pgo-instr-use` run in the same single closed-world
module (no module split, no linkage changes, no symbol promotion). Dropped cold
profile records are renamed to synthetic `__pgso_cold_pad_<idx>` entries so the
`ProfileSummary` histogram and cold cutoff stay bit-for-bit identical while
`pgo-instr-use` skips matching cold functions with zero hash warnings.
"""

from __future__ import annotations

import argparse
import ctypes as C
import json
import pathlib
import re
import sys
from collections.abc import Iterable, Mapping

if __package__ in (None, ""):
    # Allow running directly as a subprocess script (`python3 .../ir_cold_pre_minsize.py ...`)
    _REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
    if str(_REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(_REPO_ROOT))

from scripts.pgso.model import PgsoError, read_text, write_text
from scripts.zig_imports import show_error

MAX_SMALL_CALLEE_INSNS = 150
ATTR_INDEX_FUNCTION = 0xFFFFFFFF

_HASH_MISMATCH_RE = re.compile(
    r"hash mismatch\)\s+(.+?)(?:\s+Hash\s*=|$)"
)
_RETURN_PATH_RE = re.compile(
    r"Profile in (\S+) partially ignored, possibly due to the lack of a return path\."
)


def extract_hash_mismatch_functions(stderr: str) -> set[str]:
    """Return function names mentioned in LLVM PGO hash-mismatch warnings."""
    found: set[str] = set()
    for line in stderr.splitlines():
        match = _HASH_MISMATCH_RE.search(line)
        if match is not None:
            name = match.group(1).strip()
            if name:
                found.add(name)
    return found


def extract_return_path_warning_functions(stderr: str) -> set[str]:
    """Return function names mentioned in LLVM PGO lack-of-return-path warnings."""
    found: set[str] = set()
    for line in stderr.splitlines():
        match = _RETURN_PATH_RE.search(line)
        if match is not None:
            name = match.group(1).strip()
            if name:
                found.add(name)
    return found


def require_zero_hash_warnings(stderr: str) -> None:
    """Fail closed if LLVM profile-use emitted any hash or CFG mismatch warning."""
    mismatched = sorted(extract_hash_mismatch_functions(stderr))
    if mismatched:
        preview = ", ".join(mismatched[:10])
        suffix = f" (+{len(mismatched) - 10} more)" if len(mismatched) > 10 else ""
        raise PgsoError(
            f"cold pre-minsize profile-use reported {len(mismatched)} hash mismatch warning(s): "
            f"{preview}{suffix}"
        )
    for line in stderr.splitlines():
        lowered = line.lower()
        if "hash mismatch" in lowered or "control flow change detected" in lowered:
            raise PgsoError(f"cold pre-minsize profile-use reported mismatch warning: {line.strip()}")


def check_profile_summary_equal(original_summary: str, renamed_summary: str) -> None:
    """Fail closed if any field of `llvm-profdata show --detailed-summary` differs."""
    orig_lines = [line.strip() for line in original_summary.splitlines() if line.strip()]
    new_lines = [line.strip() for line in renamed_summary.splitlines() if line.strip()]
    if not orig_lines:
        raise PgsoError("original ProfileSummary output was empty")
    if orig_lines == new_lines:
        return
    diffs: list[str] = []
    limit = max(len(orig_lines), len(new_lines))
    for idx in range(limit):
        a = orig_lines[idx] if idx < len(orig_lines) else "<missing>"
        b = new_lines[idx] if idx < len(new_lines) else "<missing>"
        if a != b:
            diffs.append(f"line {idx + 1}: original={a!r}, renamed={b!r}")
            if len(diffs) >= 5:
                break
    raise PgsoError("renamed profile changed ProfileSummary: " + "; ".join(diffs))


def rename_profile_text(proftext: str, drop_functions: Iterable[str]) -> tuple[str, dict[str, int]]:
    """Rename dropped cold function records to `__pgso_cold_pad_<idx>`.

    Every counter value and function hash is preserved verbatim so LLVM builds
    the exact same `ProfileSummary` histogram and cold cutoff threshold while
    ignoring the renamed records during `pgo-instr-use`.
    """
    dropped = set(drop_functions)
    lines = proftext.splitlines()
    out_lines: list[str] = []
    kept = 0
    renamed = 0
    idx = 0
    total = len(lines)
    while idx < total:
        stripped = lines[idx].strip()
        if (
            stripped
            and not stripped.startswith("#")
            and idx + 1 < total
            and lines[idx + 1].startswith("# Func Hash:")
        ):
            fn_name = stripped.split(";", 1)[-1] if ";" in stripped else stripped
            end = idx + 1
            while end < total and lines[end].strip() != "":
                end += 1
            if fn_name in dropped:
                renamed += 1
                out_lines.append(f"__pgso_cold_pad_{renamed}")
                out_lines.extend(lines[idx + 1 : end])
                out_lines.append("")
            else:
                kept += 1
                out_lines.extend(lines[idx:end])
                out_lines.append("")
            idx = end + 1
        else:
            out_lines.append(lines[idx])
            idx += 1
    result = "\n".join(out_lines) + ("\n" if out_lines else "")
    return result, {"kept": kept, "renamed": renamed}


def profiled_function_names(proftext: str) -> set[str]:
    """Return the set of function names present in an LLVM text profile."""
    names: set[str] = set()
    lines = proftext.splitlines()
    total = len(lines)
    idx = 0
    while idx < total:
        stripped = lines[idx].strip()
        if (
            stripped
            and not stripped.startswith("#")
            and idx + 1 < total
            and lines[idx + 1].startswith("# Func Hash:")
        ):
            fn_name = stripped.split(";", 1)[-1] if ";" in stripped else stripped
            if ":" in fn_name:
                fn_name = fn_name.split(":", 1)[-1]
            names.add(fn_name)
            idx += 2
        else:
            idx += 1
    return names


def compute_keep_cone(
    k_roots: Iterable[str],
    callees: Mapping[str, Iterable[str]],
    insns: Mapping[str, int],
    *,
    max_small_insns: int = MAX_SMALL_CALLEE_INSNS,
) -> set[str]:
    """Transitive closure of small (`<= max_small_insns`) callees reachable from `k_roots`."""
    cone = set(k_roots)
    frontier = set(k_roots)
    while frontier:
        nxt: set[str] = set()
        for fn in frontier:
            for callee in callees.get(fn, ()):
                if callee not in cone and insns.get(callee, max_small_insns + 1) <= max_small_insns:
                    nxt.add(callee)
        cone |= nxt
        frontier = nxt
    return cone


def expand_hash_warning_cone(
    fn: str,
    callees: Mapping[str, Iterable[str]],
    insns: Mapping[str, int],
    *,
    hops: int,
    max_small_insns: int = MAX_SMALL_CALLEE_INSNS,
) -> set[str]:
    """Expand `hops` call-graph hops from `fn` plus small transitive callees."""
    reached = {fn}
    frontier = {fn}
    for _ in range(max(1, hops)):
        nxt: set[str] = set()
        for cur in frontier:
            for callee in callees.get(cur, ()):
                if callee not in reached:
                    nxt.add(callee)
        reached |= nxt
        frontier = nxt
    return compute_keep_cone(reached, callees, insns, max_small_insns=max_small_insns)


def compute_cold_reachable(
    base_minsize: Iterable[str],
    callees: Mapping[str, Iterable[str]],
) -> set[str]:
    """Return every function reachable from `base_minsize` along `callees`."""
    seen = set(base_minsize)
    stack = list(seen)
    while stack:
        cur = stack.pop()
        for callee in callees.get(cur, ()):
            if callee not in seen:
                seen.add(callee)
                stack.append(callee)
    return seen


def nearest_cold_callers(
    fn: str,
    callers: Mapping[str, Iterable[str]],
    cold_mark: set[str],
    *,
    max_hops: int = 6,
) -> set[str]:
    """Return the shallowest callers of `fn` (within `max_hops`) present in `cold_mark`."""
    seen = {fn}
    frontier = {fn}
    for _ in range(max_hops):
        nxt: set[str] = set()
        for cur in frontier:
            for caller in callers.get(cur, ()):
                if caller not in seen:
                    nxt.add(caller)
        if not nxt:
            break
        hits = nxt & cold_mark
        if hits:
            return hits
        seen |= nxt
        frontier = nxt
    return set()


def _load_libllvm(path: str) -> C.CDLL:
    lib = C.CDLL(path)
    lib.LLVMContextCreate.restype = C.c_void_p
    lib.LLVMContextDispose.argtypes = [C.c_void_p]
    lib.LLVMCreateMemoryBufferWithContentsOfFile.argtypes = [
        C.c_char_p,
        C.POINTER(C.c_void_p),
        C.POINTER(C.c_char_p),
    ]
    lib.LLVMCreateMemoryBufferWithContentsOfFile.restype = C.c_int
    lib.LLVMParseBitcodeInContext2.argtypes = [
        C.c_void_p,
        C.c_void_p,
        C.POINTER(C.c_void_p),
    ]
    lib.LLVMParseBitcodeInContext2.restype = C.c_int
    lib.LLVMDisposeMemoryBuffer.argtypes = [C.c_void_p]
    lib.LLVMDisposeModule.argtypes = [C.c_void_p]
    lib.LLVMDisposeMessage.argtypes = [C.c_void_p]
    lib.LLVMWriteBitcodeToFile.argtypes = [C.c_void_p, C.c_char_p]
    lib.LLVMWriteBitcodeToFile.restype = C.c_int
    lib.LLVMGetFirstFunction.argtypes = [C.c_void_p]
    lib.LLVMGetFirstFunction.restype = C.c_void_p
    lib.LLVMGetNextFunction.argtypes = [C.c_void_p]
    lib.LLVMGetNextFunction.restype = C.c_void_p
    lib.LLVMIsDeclaration.argtypes = [C.c_void_p]
    lib.LLVMIsDeclaration.restype = C.c_int
    lib.LLVMGetValueName2.argtypes = [C.c_void_p, C.POINTER(C.c_size_t)]
    lib.LLVMGetValueName2.restype = C.c_char_p
    lib.LLVMGetEnumAttributeKindForName.argtypes = [C.c_char_p, C.c_size_t]
    lib.LLVMGetEnumAttributeKindForName.restype = C.c_uint
    lib.LLVMGetEnumAttributeAtIndex.argtypes = [C.c_void_p, C.c_uint, C.c_uint]
    lib.LLVMGetEnumAttributeAtIndex.restype = C.c_void_p
    lib.LLVMCreateEnumAttribute.argtypes = [C.c_void_p, C.c_uint, C.c_uint64]
    lib.LLVMCreateEnumAttribute.restype = C.c_void_p
    lib.LLVMAddAttributeAtIndex.argtypes = [C.c_void_p, C.c_uint, C.c_void_p]
    lib.LLVMRemoveEnumAttributeAtIndex.argtypes = [C.c_void_p, C.c_uint, C.c_uint]
    lib.LLVMGetFirstBasicBlock.argtypes = [C.c_void_p]
    lib.LLVMGetFirstBasicBlock.restype = C.c_void_p
    lib.LLVMGetNextBasicBlock.argtypes = [C.c_void_p]
    lib.LLVMGetNextBasicBlock.restype = C.c_void_p
    lib.LLVMGetFirstInstruction.argtypes = [C.c_void_p]
    lib.LLVMGetFirstInstruction.restype = C.c_void_p
    lib.LLVMGetNextInstruction.argtypes = [C.c_void_p]
    lib.LLVMGetNextInstruction.restype = C.c_void_p
    lib.LLVMGetNumOperands.argtypes = [C.c_void_p]
    lib.LLVMGetNumOperands.restype = C.c_int
    lib.LLVMGetOperand.argtypes = [C.c_void_p, C.c_uint]
    lib.LLVMGetOperand.restype = C.c_void_p
    lib.LLVMIsAFunction.argtypes = [C.c_void_p]
    lib.LLVMIsAFunction.restype = C.c_void_p
    return lib


def _value_name(lib: C.CDLL, val: C.c_void_p) -> str:
    size = C.c_size_t(0)
    raw = lib.LLVMGetValueName2(val, C.byref(size))
    if not raw:
        return ""
    return raw[: size.value].decode("utf-8", "surrogateescape")


def _load_module(lib: C.CDLL, bc_path: pathlib.Path) -> tuple[C.c_void_p, C.c_void_p]:
    ctx = lib.LLVMContextCreate()
    buf = C.c_void_p()
    err = C.c_char_p()
    if lib.LLVMCreateMemoryBufferWithContentsOfFile(str(bc_path).encode("utf-8"), C.byref(buf), C.byref(err)) != 0:
        msg = err.value.decode("utf-8", "replace") if err.value else "unknown error"
        if err.value:
            lib.LLVMDisposeMessage(err)
        lib.LLVMContextDispose(ctx)
        raise RuntimeError(f"could not read bitcode {bc_path}: {msg}")
    mod = C.c_void_p()
    rc = lib.LLVMParseBitcodeInContext2(ctx, buf, C.byref(mod))
    lib.LLVMDisposeMemoryBuffer(buf)
    if rc != 0:
        lib.LLVMContextDispose(ctx)
        raise RuntimeError(f"could not parse bitcode {bc_path}")
    return ctx, mod


def _read_function_list(path: pathlib.Path) -> set[str]:
    return {
        line.strip()
        for line in read_text(path, "function list").splitlines()
        if line.strip()
    }


def _cmd_inspect(libllvm_path: str, bc_path: pathlib.Path) -> dict[str, object]:
    lib = _load_libllvm(libllvm_path)
    ctx, mod = _load_module(lib, bc_path)
    try:
        k_min = lib.LLVMGetEnumAttributeKindForName(b"minsize", 7)
        k_opt = lib.LLVMGetEnumAttributeKindForName(b"optsize", 7)
        k_cold = lib.LLVMGetEnumAttributeKindForName(b"cold", 4)
        hot: list[str] = []
        optsize: list[str] = []
        minsize: list[str] = []
        cold: list[str] = []
        all_defined: list[str] = []
        callees: dict[str, list[str]] = {}
        insns: dict[str, int] = {}

        fn = lib.LLVMGetFirstFunction(mod)
        while fn:
            if not lib.LLVMIsDeclaration(fn):
                name = _value_name(lib, fn)
                all_defined.append(name)
                if lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_min):
                    minsize.append(name)
                elif lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_opt):
                    optsize.append(name)
                else:
                    hot.append(name)
                if lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_cold):
                    cold.append(name)

                refs: set[str] = set()
                count = 0
                bb = lib.LLVMGetFirstBasicBlock(fn)
                while bb:
                    inst = lib.LLVMGetFirstInstruction(bb)
                    while inst:
                        count += 1
                        num_ops = lib.LLVMGetNumOperands(inst)
                        for idx in range(num_ops):
                            op = lib.LLVMGetOperand(inst, idx)
                            if op and lib.LLVMIsAFunction(op):
                                target = _value_name(lib, op)
                                if target and not target.startswith("llvm."):
                                    refs.add(target)
                        inst = lib.LLVMGetNextInstruction(inst)
                    bb = lib.LLVMGetNextBasicBlock(bb)
                callees[name] = sorted(refs)
                insns[name] = count
            fn = lib.LLVMGetNextFunction(fn)

        return {
            "hot": sorted(hot),
            "optsize": sorted(optsize),
            "minsize": sorted(minsize),
            "cold": sorted(cold),
            "all_defined": sorted(all_defined),
            "callees": callees,
            "insns": insns,
        }
    finally:
        lib.LLVMDisposeModule(mod)
        lib.LLVMContextDispose(ctx)


def _cmd_mark_cold(
    libllvm_path: str,
    functions_path: pathlib.Path,
    in_bc: pathlib.Path,
    out_bc: pathlib.Path,
) -> dict[str, int]:
    targets = _read_function_list(functions_path)
    lib = _load_libllvm(libllvm_path)
    ctx, mod = _load_module(lib, in_bc)
    try:
        k_min = lib.LLVMGetEnumAttributeKindForName(b"minsize", 7)
        k_opt = lib.LLVMGetEnumAttributeKindForName(b"optsize", 7)
        k_cold = lib.LLVMGetEnumAttributeKindForName(b"cold", 4)
        attr_min = lib.LLVMCreateEnumAttribute(ctx, k_min, 0)
        attr_cold = lib.LLVMCreateEnumAttribute(ctx, k_cold, 0)
        marked = 0
        fn = lib.LLVMGetFirstFunction(mod)
        while fn:
            if not lib.LLVMIsDeclaration(fn) and _value_name(lib, fn) in targets:
                lib.LLVMRemoveEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_opt)
                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, attr_min)
                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, attr_cold)
                marked += 1
            fn = lib.LLVMGetNextFunction(fn)
        if lib.LLVMWriteBitcodeToFile(mod, str(out_bc).encode("utf-8")) != 0:
            raise RuntimeError(f"could not write bitcode {out_bc}")
        return {"marked": marked}
    finally:
        lib.LLVMDisposeModule(mod)
        lib.LLVMContextDispose(ctx)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Single-module cold pre-minsize helpers")
    parser.add_argument("--libllvm", default=None, help="Path to libLLVM shared library")
    sub = parser.add_subparsers(dest="command", required=True)

    p_ins = sub.add_parser("inspect")
    p_ins.add_argument("--output", default=None, type=pathlib.Path)
    p_ins.add_argument("input", type=pathlib.Path)

    p_mark = sub.add_parser("mark-cold")
    p_mark.add_argument("--functions", required=True, type=pathlib.Path)
    p_mark.add_argument("input", type=pathlib.Path)
    p_mark.add_argument("output", type=pathlib.Path)

    p_ren = sub.add_parser("rename-profile")
    p_ren.add_argument("--drop-functions", required=True, type=pathlib.Path)
    p_ren.add_argument("input", type=pathlib.Path)
    p_ren.add_argument("output", type=pathlib.Path)

    args = parser.parse_args(argv)
    try:
        if args.command == "inspect":
            if not args.libllvm:
                raise RuntimeError("--libllvm is required for inspect")
            full = _cmd_inspect(args.libllvm, args.input)
            if args.output is not None:
                write_text(args.output, json.dumps(full, sort_keys=True), "inspection output")
                result = {
                    "defined": len(full["all_defined"]),
                    "hot": len(full["hot"]),
                    "optsize": len(full["optsize"]),
                    "minsize": len(full["minsize"]),
                }
            else:
                result = full
        elif args.command == "mark-cold":
            if not args.libllvm:
                raise RuntimeError("--libllvm is required for mark-cold")
            result = _cmd_mark_cold(args.libllvm, args.functions, args.input, args.output)
        elif args.command == "rename-profile":
            dropped = _read_function_list(args.drop_functions)
            renamed_text, result = rename_profile_text(
                read_text(args.input, "profile text"),
                dropped,
            )
            write_text(args.output, renamed_text, "renamed profile text")
        else:
            raise RuntimeError(f"unsupported command: {args.command}")
    except Exception as error:
        show_error("ir_cold_pre_minsize", error)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
