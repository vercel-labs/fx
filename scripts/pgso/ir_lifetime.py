#!/usr/bin/env python3
"""Insert `@llvm.lifetime.start.p0` / `@llvm.lifetime.end.p0` around proven-local allocas.

    python3 -m scripts.pgso.ir_lifetime --libllvm <libLLVM> [--min-bytes 64] [--all-functions] <in.bc> <out.bc>

Zig 0.17.1 does not emit `@llvm.lifetime.start` or `@llvm.lifetime.end`, which
prevents `StackSlotColoring` from reusing stack slots across disjoint scopes in
large functions. This pass annotates static `addrspace(0)` entry-block allocas
whose ABI size is at least `--min-bytes` (default 64) when every transitive use
is proven non-escaping and contained in a single basic block `B`:

- Pure pointer-offset/cast chains (`getelementptr`, `bitcast`, `addrspacecast`)
  are traversed transitively (scalar pointer results only).
- Any other use outside the strict leaf-use allowlist (`load`, `store` pointer
  operand, standard 4-argument `llvm.memcpy`/`llvm.memmove`/`llvm.memset`, or
  `call` arguments carrying `captures(none)` / `nocapture`) rejects the alloca.
  In particular, `phi`, `select`, `ptrtoint`, `ptrtoaddr`, `store` value,
  `cmpxchg`, `atomicrmw`, `icmp`, `freeze`, `ret`, `insertvalue`,
  `insertelement`, `invoke`, `callbr`, `landingpad`, `resume`, `inlineasm`,
  operand bundles, and calls lacking `captures(none)` are rejected.
- Allocas with any existing `llvm.lifetime.*` or `llvm.invariant.*` user,
  `inalloca`/`swifterror` allocas, non-constant or zero array counts, unsized
  types, and functions that are `naked` or invoke `returns_twice` are skipped.
- Every leaf use must reside in one reachable basic block `B` (not a PHI, EH
  pad, or terminator), and every derived pointer must reside in `B` or strictly
  dominate `B`. When `B` is the entry block, the first leaf use must follow all
  entry-block `alloca` instructions so every static alloca stays ahead of
  `lifetime.start`.
- When `B` can reach itself in the CFG (including self-loops), the first leaf
  use in `B` must be an unconditional, non-volatile, padding-free full write to
  the entire alloca starting at byte offset 0 (and not reading the alloca).
- Targets LLVM 22's 1-argument `llvm.lifetime.start.p0(ptr)` /
  `llvm.lifetime.end.p0(ptr)` intrinsics and fails cleanly if the loaded
  `libLLVM` provides a different signature.
"""

from __future__ import annotations

import argparse
import collections
import ctypes as C
import json
import os
import pathlib
import sys
from collections.abc import Callable

DEFAULT_MIN_BYTES = 64

P = C.c_void_p

# LLVM C-API enum constants (verified against LLVM 22.1.8 llvm-c/Core.h).
FUNCTION_INDEX = 0xFFFFFFFF

TK_VOID = 0
TK_INTEGER = 8
TK_ARRAY = 11
TK_POINTER = 12

OP_LOAD = 27
OP_STORE = 28
OP_GEP = 29
OP_BITCAST = 41
OP_CALL = 45
OP_ADDRSPACECAST = 60

# Interposable linkages (LLVM 22 llvm-c/Core.h LLVMLinkage) where a callee may
# be replaced at link time: 2=LinkOnceAny, 5=WeakAny, 12=ExternalWeak,
# 14=Common, 16=LinkerPrivateWeak.
INTERPOSABLE_LINKAGES = frozenset((2, 5, 12, 14, 16))
MUST_TAIL = 2

# Standard 4-arg p0 memory intrinsics: name -> (is_memset, has_src).
MEMOP_INTRINSICS: dict[str, tuple[bool, bool]] = {
    "llvm.memcpy.p0.p0.i64": (False, True),
    "llvm.memcpy.p0.p0.i32": (False, True),
    "llvm.memcpy.inline.p0.p0.i64": (False, True),
    "llvm.memcpy.inline.p0.p0.i32": (False, True),
    "llvm.memmove.p0.p0.i64": (False, True),
    "llvm.memmove.p0.p0.i32": (False, True),
    "llvm.memset.p0.i64": (True, False),
    "llvm.memset.p0.i32": (True, False),
    "llvm.memset.inline.p0.i64": (True, False),
    "llvm.memset.inline.p0.i32": (True, False),
}

DISALLOWED_INTRINSIC_PREFIXES = (
    "llvm.lifetime.",
    "llvm.invariant.",
    "llvm.coro.",
    "llvm.dbg.",
)


class PassError(Exception):
    pass


def _copy_unchanged(source: pathlib.Path, output: pathlib.Path) -> None:
    try:
        data = source.read_bytes()
    except OSError as error:
        raise PassError(f"could not read input bitcode: {source}: {error.strerror or error}") from error
    try:
        output.write_bytes(data)
    except OSError as error:
        raise PassError(f"could not write output bitcode: {output}: {error.strerror or error}") from error


class Llvm:
    def __init__(self, library: pathlib.Path) -> None:
        self.library = library
        try:
            self.lib = C.CDLL(str(library))
        except OSError as error:
            raise PassError(f"could not load libLLVM: {library}: {error}") from error
        f = self._fn
        self.ContextCreate = f("LLVMContextCreate", P)
        self.ContextDispose = f("LLVMContextDispose", None, P)
        self.ContextSetDiagHandler = f("LLVMContextSetDiagnosticHandler", None, P, P, P)
        self.GetDiagInfoDescription = f("LLVMGetDiagInfoDescription", P, P)
        self.CreateMemBuf = f(
            "LLVMCreateMemoryBufferWithContentsOfFile",
            C.c_int,
            C.c_char_p,
            C.POINTER(P),
            C.POINTER(P),
        )
        self.DisposeMemBuf = f("LLVMDisposeMemoryBuffer", None, P)
        self.DisposeMessage = f("LLVMDisposeMessage", None, P)
        self.ParseBC = f("LLVMParseBitcodeInContext2", C.c_int, P, P, C.POINTER(P))
        self.WriteBC = f("LLVMWriteBitcodeToFile", C.c_int, P, C.c_char_p)
        self.DisposeModule = f("LLVMDisposeModule", None, P)
        self.GetDL = f("LLVMGetDataLayoutStr", C.c_char_p, P)
        self.CreateTD = f("LLVMCreateTargetData", P, C.c_char_p)
        self.DisposeTD = f("LLVMDisposeTargetData", None, P)

        self.FirstFunction = f("LLVMGetFirstFunction", P, P)
        self.NextFunction = f("LLVMGetNextFunction", P, P)
        self.IsDeclaration = f("LLVMIsDeclaration", C.c_int, P)
        self.GetLinkage = f("LLVMGetLinkage", C.c_int, P)
        self.CountParams = f("LLVMCountParams", C.c_uint, P)
        self.GetParam = f("LLVMGetParam", P, P, C.c_uint)
        self.GlobalValueType = f("LLVMGlobalGetValueType", P, P)
        self.GetReturnType = f("LLVMGetReturnType", P, P)

        self.EntryBlock = f("LLVMGetEntryBasicBlock", P, P)
        self.FirstBlock = f("LLVMGetFirstBasicBlock", P, P)
        self.NextBlock = f("LLVMGetNextBasicBlock", P, P)
        self.FirstInstruction = f("LLVMGetFirstInstruction", P, P)
        self.NextInstruction = f("LLVMGetNextInstruction", P, P)
        self.InstParent = f("LLVMGetInstructionParent", P, P)
        self.InstOpcode = f("LLVMGetInstructionOpcode", C.c_int, P)
        self.BlockTerminator = f("LLVMGetBasicBlockTerminator", P, P)
        self.NumSuccessors = f("LLVMGetNumSuccessors", C.c_uint, P)
        self.Successor = f("LLVMGetSuccessor", P, P, C.c_uint)

        self.IsAInstruction = f("LLVMIsAInstruction", P, P)
        self.IsAAllocaInst = f("LLVMIsAAllocaInst", P, P)
        self.IsAPHINode = f("LLVMIsAPHINode", P, P)
        self.IsALandingPad = f("LLVMIsALandingPadInst", P, P)
        self.IsACatchPad = f("LLVMIsACatchPadInst", P, P)
        self.IsACleanupPad = f("LLVMIsACleanupPadInst", P, P)
        self.IsACatchSwitch = f("LLVMIsACatchSwitchInst", P, P)
        self.IsATerminator = f("LLVMIsATerminatorInst", P, P)
        self.IsACallInst = f("LLVMIsACallInst", P, P)
        self.IsAInvokeInst = f("LLVMIsAInvokeInst", P, P)
        self.IsACallBrInst = f("LLVMIsACallBrInst", P, P)
        self.IsAIntrinsic = f("LLVMIsAIntrinsicInst", P, P)
        self.IsAFunction = f("LLVMIsAFunction", P, P)
        self.IsAInlineAsm = f("LLVMIsAInlineAsm", P, P)
        self.IsAConstantInt = f("LLVMIsAConstantInt", P, P)

        self.GetAllocatedType = f("LLVMGetAllocatedType", P, P)
        self.TypeIsSized = f("LLVMTypeIsSized", C.c_int, P)
        self.TypeOf = f("LLVMTypeOf", P, P)
        self.TypeKind = f("LLVMGetTypeKind", C.c_int, P)
        self.IntWidth = f("LLVMGetIntTypeWidth", C.c_uint, P)
        self.ArrayLen = f("LLVMGetArrayLength2", C.c_ulonglong, P)
        self.ElementType = f("LLVMGetElementType", P, P)
        self.PointerAddressSpace = f("LLVMGetPointerAddressSpace", C.c_uint, P)
        self.PointerType = f("LLVMPointerTypeInContext", P, P, C.c_uint)
        self.VoidTy = f("LLVMVoidTypeInContext", P, P)
        self.ABISize = f("LLVMABISizeOfType", C.c_ulonglong, P, P)

        self.NumOperands = f("LLVMGetNumOperands", C.c_int, P)
        self.GetOperand = f("LLVMGetOperand", P, P, C.c_uint)
        self.ConstZExt = f("LLVMConstIntGetZExtValue", C.c_ulonglong, P)
        self.FirstUse = f("LLVMGetFirstUse", P, P)
        self.NextUse = f("LLVMGetNextUse", P, P)
        self.GetUser = f("LLVMGetUser", P, P)
        self.GetVolatile = f("LLVMGetVolatile", C.c_int, P)
        self.GetOrdering = f("LLVMGetOrdering", C.c_int, P)
        self.GetValueName2 = f("LLVMGetValueName2", C.c_char_p, P, C.POINTER(C.c_size_t))
        self.PrintValueToString = f("LLVMPrintValueToString", P, P)

        self.CalledValue = f("LLVMGetCalledValue", P, P)
        self.NumArgOperands = f("LLVMGetNumArgOperands", C.c_uint, P)
        self.TailCallKind = f("LLVMGetTailCallKind", C.c_uint, P)

        self.EnumAttrKind = f("LLVMGetEnumAttributeKindForName", C.c_uint, C.c_char_p, C.c_size_t)
        self.GetEnumAttrAt = f("LLVMGetEnumAttributeAtIndex", P, P, C.c_uint, C.c_uint)
        self.CallSiteEnumAttr = f("LLVMGetCallSiteEnumAttribute", P, P, C.c_uint, C.c_uint)
        self.EnumAttrValue = f("LLVMGetEnumAttributeValue", C.c_ulonglong, P)

        self.LookupIntrinsicID = f("LLVMLookupIntrinsicID", C.c_uint, C.c_char_p, C.c_size_t)
        self.IntrinsicIsOverloaded = f("LLVMIntrinsicIsOverloaded", C.c_int, C.c_uint)
        self.GetIntrinsicDeclaration = f(
            "LLVMGetIntrinsicDeclaration",
            P,
            P,
            C.c_uint,
            C.POINTER(P),
            C.c_size_t,
        )

        self.CreateBuilder = f("LLVMCreateBuilderInContext", P, P)
        self.DisposeBuilder = f("LLVMDisposeBuilder", None, P)
        self.PositionBefore = f("LLVMPositionBuilderBefore", None, P, P)
        self.BuildCall2 = f("LLVMBuildCall2", P, P, P, P, C.POINTER(P), C.c_uint, C.c_char_p)

    def _fn(self, name: str, res, *args):
        try:
            fn = getattr(self.lib, name)
        except AttributeError as error:
            raise PassError(f"{self.library} has no {name}; it is not the libLLVM this pass needs") from error
        fn.restype = res
        fn.argtypes = list(args)
        return fn

    def kind(self, attribute: str) -> int:
        raw = attribute.encode()
        return int(self.EnumAttrKind(raw, len(raw)))

    def name(self, value) -> str:
        length = C.c_size_t(0)
        ptr = self.GetValueName2(value, C.byref(length))
        if not ptr or length.value == 0:
            return ""
        return ptr[: length.value].decode("utf-8", "replace")

    def print_value(self, value) -> str:
        ptr = self.PrintValueToString(value)
        if not ptr:
            return ""
        try:
            return C.string_at(ptr).decode("utf-8", "replace")
        finally:
            self.DisposeMessage(ptr)

    def load(self, path: pathlib.Path):
        ctx = self.ContextCreate()
        if not ctx:
            raise PassError("LLVMContextCreate returned null")
        diagnostics: list[str] = []

        @C.CFUNCTYPE(None, P, P)
        def _on_diag(info, _opaque) -> None:
            desc_ptr = self.GetDiagInfoDescription(info)
            if desc_ptr:
                try:
                    diagnostics.append(C.string_at(desc_ptr).decode("utf-8", "replace"))
                finally:
                    self.DisposeMessage(desc_ptr)

        # Install a handler so LLVMParseBitcodeInContext2 reports errors instead
        # of calling exit(1) via LLVMContext's default diagnostic handler.
        self.ContextSetDiagHandler(ctx, C.cast(_on_diag, P), None)
        buf, msg, mod = P(), P(), P()
        if self.CreateMemBuf(os.fsencode(path), C.byref(buf), C.byref(msg)):
            detail = ""
            if msg.value:
                detail = C.string_at(msg.value).decode("utf-8", "replace")
                self.DisposeMessage(msg.value)
            self.ContextDispose(ctx)
            raise PassError(f"could not read bitcode: {path}: {detail or 'unknown error'}")
        failed = self.ParseBC(ctx, buf, C.byref(mod))
        self.DisposeMemBuf(buf)
        self.ContextSetDiagHandler(ctx, None, None)
        if failed:
            self.ContextDispose(ctx)
            detail = "; ".join(diagnostics) or "invalid bitcode"
            raise PassError(f"could not parse bitcode: {path}: {detail}")
        return ctx, mod

    def save(self, mod, path: pathlib.Path) -> None:
        if self.WriteBC(mod, os.fsencode(path)):
            raise PassError(f"could not write bitcode: {path}")


def _is_eh_pad(llvm: Llvm, inst) -> bool:
    return bool(
        llvm.IsALandingPad(inst)
        or llvm.IsACatchPad(inst)
        or llvm.IsACleanupPad(inst)
        or llvm.IsACatchSwitch(inst)
    )


def _const_u64(llvm: Llvm, value) -> int | None:
    if not llvm.IsAConstantInt(value):
        return None
    ty = llvm.TypeOf(value)
    if llvm.TypeKind(ty) != TK_INTEGER or llvm.IntWidth(ty) > 64:
        return None
    return int(llvm.ConstZExt(value))


def _is_padding_free_type(llvm: Llvm, td, ty, expected_bytes: int) -> bool:
    """Whether `ty` is a byte-exact integer, pointer, or array thereof with no
    padding bits or bytes, occupying exactly `expected_bytes`."""
    if expected_bytes <= 0 or not llvm.TypeIsSized(ty):
        return False
    if int(llvm.ABISize(td, ty)) != expected_bytes:
        return False
    tk = llvm.TypeKind(ty)
    if tk == TK_INTEGER:
        return int(llvm.IntWidth(ty)) == expected_bytes * 8
    if tk == TK_POINTER:
        return True
    if tk == TK_ARRAY:
        count = int(llvm.ArrayLen(ty))
        if count <= 0:
            return False
        elem = llvm.ElementType(ty)
        elem_bytes = int(llvm.ABISize(td, elem))
        if elem_bytes * count != expected_bytes:
            return False
        return _is_padding_free_type(llvm, td, elem, elem_bytes)
    return False


def _is_non_capturing_arg(llvm: Llvm, call, arg_index: int, k_captures: int, k_nocapture: int) -> bool:
    """True when argument `arg_index` (0-based) of `call` is proven non-capturing
    via `captures(none)` (LLVM 21+, enum value 0) or legacy `nocapture`."""
    attr_idx = arg_index + 1
    if k_captures:
        cs_attr = llvm.CallSiteEnumAttr(call, attr_idx, k_captures)
        if cs_attr and llvm.EnumAttrValue(cs_attr) == 0:
            return True
    if k_nocapture and llvm.CallSiteEnumAttr(call, attr_idx, k_nocapture):
        return True
    callee = llvm.IsAFunction(llvm.CalledValue(call))
    if not callee or arg_index >= llvm.CountParams(callee):
        return False
    if llvm.GetLinkage(callee) in INTERPOSABLE_LINKAGES:
        return False
    if k_captures:
        fn_attr = llvm.GetEnumAttrAt(callee, attr_idx, k_captures)
        if fn_attr and llvm.EnumAttrValue(fn_attr) == 0:
            return True
    if k_nocapture and llvm.GetEnumAttrAt(callee, attr_idx, k_nocapture):
        return True
    return False


def _has_returns_twice_call(llvm: Llvm, fn, k_returns_twice: int) -> bool:
    if not k_returns_twice:
        return False
    block = llvm.FirstBlock(fn)
    while block:
        inst = llvm.FirstInstruction(block)
        while inst:
            if llvm.IsACallInst(inst) or llvm.IsAInvokeInst(inst) or llvm.IsACallBrInst(inst):
                if llvm.CallSiteEnumAttr(inst, FUNCTION_INDEX, k_returns_twice):
                    return True
                callee = llvm.IsAFunction(llvm.CalledValue(inst))
                if callee and llvm.GetEnumAttrAt(callee, FUNCTION_INDEX, k_returns_twice):
                    return True
            inst = llvm.NextInstruction(inst)
        block = llvm.NextBlock(block)
    return False


def _compute_cfg(llvm: Llvm, entry):
    """Iterative RPO reachability and Cooper-Harvey-Kennedy immediate dominators."""
    rpo_rev: list[int] = []
    succs_map: dict[int, list[int]] = {}
    visited: set[int] = {entry}
    # Explicit stack of (block, next_successor_index)
    stack: list[tuple[int, int]] = [(entry, 0)]
    while stack:
        blk, si = stack[-1]
        if blk not in succs_map:
            term = llvm.BlockTerminator(blk)
            succs: list[int] = []
            if term:
                seen_succ: set[int] = set()
                n_succ = llvm.NumSuccessors(term)
                for i in range(n_succ):
                    s = llvm.Successor(term, i)
                    if s and s not in seen_succ:
                        seen_succ.add(s)
                        succs.append(s)
            succs_map[blk] = succs
        succs = succs_map[blk]
        if si < len(succs):
            stack[-1] = (blk, si + 1)
            nxt = succs[si]
            if nxt not in visited:
                visited.add(nxt)
                stack.append((nxt, 0))
        else:
            stack.pop()
            rpo_rev.append(blk)
    rpo = list(reversed(rpo_rev))
    idx = {blk: i for i, blk in enumerate(rpo)}
    n = len(rpo)
    preds: list[list[int]] = [[] for _ in range(n)]
    for i, blk in enumerate(rpo):
        for s in succs_map[blk]:
            preds[idx[s]].append(i)
    idom = [-1] * n
    idom[0] = 0
    changed = True
    while changed:
        changed = False
        for i in range(1, n):
            new_idom = -1
            for p in preds[i]:
                if idom[p] != -1:
                    if new_idom == -1:
                        new_idom = p
                    else:
                        b1, b2 = p, new_idom
                        while b1 != b2:
                            while b1 > b2:
                                b1 = idom[b1]
                            while b2 > b1:
                                b2 = idom[b2]
                        new_idom = b1
            if new_idom != -1 and idom[i] != new_idom:
                idom[i] = new_idom
                changed = True
    return idx, idom, succs_map


def _dominates(idom: list[int], d_idx: int, t_idx: int) -> bool:
    cur = t_idx
    while cur > d_idx:
        cur = idom[cur]
    return cur == d_idx


def _can_reach_self(block: int, succs_map: dict[int, list[int]], cache: dict[int, bool]) -> bool:
    cached = cache.get(block)
    if cached is not None:
        return cached
    seen: set[int] = set()
    queue = collections.deque(succs_map.get(block, ()))
    while queue:
        cur = queue.popleft()
        if cur == block:
            cache[block] = True
            return True
        if cur in seen:
            continue
        seen.add(cur)
        for s in succs_map.get(cur, ()):
            if s == block:
                cache[block] = True
                return True
            if s not in seen:
                queue.append(s)
    cache[block] = False
    return False


def _is_full_write(
    llvm: Llvm,
    td,
    inst,
    total_bytes: int,
    derived_all: set[int],
    derived_zero: set[int],
) -> bool:
    """True when `inst` unconditionally overwrites every byte in
    `[0, total_bytes)` of the alloca without reading from `derived_all`."""
    op = llvm.InstOpcode(inst)
    if op == OP_STORE:
        if llvm.GetVolatile(inst) or llvm.GetOrdering(inst) != 0:
            return False
        ptr = llvm.GetOperand(inst, 1)
        if ptr not in derived_zero:
            return False
        val = llvm.GetOperand(inst, 0)
        if val in derived_all:
            return False
        return _is_padding_free_type(llvm, td, llvm.TypeOf(val), total_bytes)
    if op == OP_CALL and llvm.IsAIntrinsic(inst) and llvm.NumArgOperands(inst) == 4:
        callee = llvm.IsAFunction(llvm.CalledValue(inst))
        if not callee:
            return False
        spec = MEMOP_INTRINSICS.get(llvm.name(callee))
        if spec is None:
            return False
        _is_memset, has_src = spec
        dst = llvm.GetOperand(inst, 0)
        if dst not in derived_zero:
            return False
        if has_src and llvm.GetOperand(inst, 1) in derived_all:
            return False
        length = _const_u64(llvm, llvm.GetOperand(inst, 2))
        if length != total_bytes:
            return False
        vol = _const_u64(llvm, llvm.GetOperand(inst, 3))
        return vol == 0
    return False


def _is_special_alloca(llvm: Llvm, alloca) -> bool:
    """Reject `inalloca` and `swifterror` allocas."""
    text = llvm.print_value(alloca)
    marker = "= alloca "
    pos = text.find(marker)
    if pos < 0:
        return True
    rest = text[pos + len(marker) :]
    return rest.startswith(("inalloca ", "swifterror "))


def _get_lifetime_intrinsics(llvm: Llvm, ctx, mod):
    """Return `(start_fn, end_fn, fn_type)` for LLVM 22's 1-argument
    `@llvm.lifetime.start.p0(ptr)` / `@llvm.lifetime.end.p0(ptr)` intrinsics."""
    ptr_ty = llvm.PointerType(ctx, 0)
    void_ty = llvm.VoidTy(ctx)
    decls = []
    for raw_name in (b"llvm.lifetime.start", b"llvm.lifetime.end"):
        iid = int(llvm.LookupIntrinsicID(raw_name, len(raw_name)))
        if iid == 0:
            raise PassError(f"libLLVM has no intrinsic {raw_name.decode()}")
        if not llvm.IntrinsicIsOverloaded(iid):
            raise PassError(f"{raw_name.decode()} is not overloaded; expected LLVM 22 1-arg signature")
        fn = llvm.GetIntrinsicDeclaration(mod, iid, (P * 1)(ptr_ty), 1)
        if not fn or not llvm.IsAFunction(fn):
            raise PassError(f"could not declare {raw_name.decode()}.p0")
        fn_ty = llvm.GlobalValueType(fn)
        if (
            llvm.CountParams(fn) != 1
            or llvm.GetReturnType(fn_ty) != void_ty
            or llvm.TypeOf(llvm.GetParam(fn, 0)) != ptr_ty
        ):
            raise PassError(
                f"unexpected signature for {raw_name.decode()}.p0: "
                f"expected void (ptr), got {llvm.CountParams(fn)} parameters"
            )
        decls.append((fn, fn_ty))
    return decls[0][0], decls[1][0], decls[0][1]


def _analyze_alloca(
    llvm: Llvm,
    alloca,
    k_captures: int,
    k_nocapture: int,
) -> tuple[list[int], set[int], set[int], set[int]] | None:
    """Walk all transitive uses of `alloca` under the strict allowlist.

    Returns `(derived_insts, derived_all, derived_zero, leaf_uses)` or `None`
    if any use may escape, is unsupported, or already carries a lifetime marker.
    """
    derived_insts: list[int] = []
    derived_all: set[int] = {alloca}
    derived_zero: set[int] = {alloca}
    leaf_uses: set[int] = set()
    worklist = collections.deque([(alloca, True)])

    while worklist:
        val, is_zero = worklist.popleft()
        use = llvm.FirstUse(val)
        while use:
            user = llvm.GetUser(use)
            use = llvm.NextUse(use)
            if not user or not llvm.IsAInstruction(user):
                return None
            op = llvm.InstOpcode(user)

            if op in (OP_GEP, OP_BITCAST, OP_ADDRSPACECAST):
                # Reject vector GEPs / casts and any non-base operand use.
                if llvm.TypeKind(llvm.TypeOf(user)) != TK_POINTER:
                    return None
                n_ops = llvm.NumOperands(user)
                if n_ops < 1 or llvm.GetOperand(user, 0) != val:
                    return None
                for k in range(1, n_ops):
                    if llvm.GetOperand(user, k) == val:
                        return None
                if user not in derived_all:
                    if op == OP_GEP:
                        child_zero = is_zero and all(_const_u64(llvm, llvm.GetOperand(user, k)) == 0 for k in range(1, n_ops))
                    else:
                        child_zero = is_zero
                    derived_all.add(user)
                    if child_zero:
                        derived_zero.add(user)
                    derived_insts.append(user)
                    worklist.append((user, child_zero))
                continue

            if op == OP_LOAD:
                if llvm.GetOperand(user, 0) != val:
                    return None
                leaf_uses.add(user)
                continue

            if op == OP_STORE:
                # Operand 0 is the stored value (escapes); operand 1 is the destination pointer.
                if llvm.GetOperand(user, 0) == val:
                    return None
                if llvm.GetOperand(user, 1) != val:
                    return None
                leaf_uses.add(user)
                continue

            if op == OP_CALL:
                if llvm.TailCallKind(user) == MUST_TAIL:
                    return None
                called = llvm.CalledValue(user)
                if not called or llvm.IsAInlineAsm(called):
                    return None
                n_args = int(llvm.NumArgOperands(user))
                n_ops = llvm.NumOperands(user)
                # Reject if `val` appears in operand bundles or as the callee.
                for k in range(n_args, n_ops):
                    if llvm.GetOperand(user, k) == val:
                        return None
                callee = llvm.IsAFunction(called)
                memop_spec = None
                if llvm.IsAIntrinsic(user):
                    if not callee:
                        return None
                    cname = llvm.name(callee)
                    if cname.startswith(DISALLOWED_INTRINSIC_PREFIXES):
                        return None
                    if n_args == 4:
                        memop_spec = MEMOP_INTRINSICS.get(cname)
                matched_arg = False
                for k in range(n_args):
                    if llvm.GetOperand(user, k) != val:
                        continue
                    matched_arg = True
                    if memop_spec is not None:
                        is_memset, _has_src = memop_spec
                        if (is_memset and k == 0) or (not is_memset and k in (0, 1)):
                            continue
                        return None
                    if not _is_non_capturing_arg(llvm, user, k, k_captures, k_nocapture):
                        return None
                if not matched_arg:
                    return None
                leaf_uses.add(user)
                continue

            # Everything else (phi, select, ptrtoint, ptrtoaddr, cmpxchg,
            # atomicrmw, icmp, freeze, ret, insertvalue, insertelement, invoke,
            # callbr, landingpad, resume, etc.) is rejected.
            return None

    if not leaf_uses:
        return None

    # Double-check no leaf `store` reads one derived pointer while writing another.
    for inst in leaf_uses:
        if llvm.InstOpcode(inst) == OP_STORE and llvm.GetOperand(inst, 0) in derived_all:
            return None

    return derived_insts, derived_all, derived_zero, leaf_uses


def _plan_function(
    llvm: Llvm,
    td,
    fn,
    min_bytes: int,
    k_captures: int,
    k_nocapture: int,
    k_returns_twice: int,
) -> list[tuple[int, int, int, int, int]]:
    """Return `(alloca, first_leaf, last_leaf, after_last, total_bytes)` plans
    for all safe static entry-block allocas in `fn`."""
    entry = llvm.EntryBlock(fn)
    if not entry:
        return []

    entry_allocas: list[tuple[int, int]] = []
    entry_order: dict[int, int] = {}
    last_alloca_idx = -1
    inst = llvm.FirstInstruction(entry)
    pos = 0
    while inst:
        entry_order[inst] = pos
        if llvm.IsAAllocaInst(inst):
            last_alloca_idx = pos
            if llvm.PointerAddressSpace(llvm.TypeOf(inst)) == 0 and llvm.NumOperands(inst) == 1:
                alloc_ty = llvm.GetAllocatedType(inst)
                count = _const_u64(llvm, llvm.GetOperand(inst, 0))
                if count and count > 0 and alloc_ty and llvm.TypeIsSized(alloc_ty):
                    total_bytes = int(llvm.ABISize(td, alloc_ty)) * count
                    if total_bytes > 0 and total_bytes >= min_bytes:
                        entry_allocas.append((inst, total_bytes))
        inst = llvm.NextInstruction(inst)
        pos += 1

    if not entry_allocas:
        return []

    if _has_returns_twice_call(llvm, fn, k_returns_twice):
        return []

    cfg_cache = None
    cycle_cache: dict[int, bool] = {}
    block_orders: dict[int, dict[int, int]] = {entry: entry_order}

    def get_block_order(block: int) -> dict[int, int]:
        order = block_orders.get(block)
        if order is not None:
            return order
        order = {}
        cur = llvm.FirstInstruction(block)
        i = 0
        while cur:
            order[cur] = i
            cur = llvm.NextInstruction(cur)
            i += 1
        block_orders[block] = order
        return order

    def get_cfg():
        nonlocal cfg_cache
        if cfg_cache is None:
            cfg_cache = _compute_cfg(llvm, entry)
        return cfg_cache

    plans: list[tuple[int, int, int, int, int]] = []
    for alloca, total_bytes in entry_allocas:
        analyzed = _analyze_alloca(llvm, alloca, k_captures, k_nocapture)
        if analyzed is None:
            continue
        derived_insts, derived_all, derived_zero, leaf_uses = analyzed

        blocks = {llvm.InstParent(u) for u in leaf_uses}
        if len(blocks) != 1:
            continue
        target_block = next(iter(blocks))
        if not target_block:
            continue

        if target_block == entry:
            # In valid LLVM IR the entry block is always reachable, has no
            # predecessors, and cannot be dominated by any other block.
            if any(llvm.InstParent(d) != entry for d in derived_insts):
                continue
            succs_map = None
        else:
            idx_map, idom, succs_map = get_cfg()
            target_idx = idx_map.get(target_block)
            if target_idx is None:
                continue

            # Every derived pointer must lie in `target_block` or strictly dominate it.
            dom_ok = True
            for d in derived_insts:
                d_blk = llvm.InstParent(d)
                if d_blk == target_block:
                    continue
                d_idx = idx_map.get(d_blk)
                if d_idx is None or not _dominates(idom, d_idx, target_idx):
                    dom_ok = False
                    break
            if not dom_ok:
                continue

        order = get_block_order(target_block)
        first_leaf = min(leaf_uses, key=order.__getitem__)
        last_leaf = max(leaf_uses, key=order.__getitem__)

        if llvm.IsAPHINode(first_leaf) or _is_eh_pad(llvm, first_leaf):
            continue
        if target_block == entry and order[first_leaf] <= last_alloca_idx:
            continue
        if llvm.IsATerminator(last_leaf):
            continue
        after_last = llvm.NextInstruction(last_leaf)
        if not after_last:
            continue

        if succs_map is not None and _can_reach_self(target_block, succs_map, cycle_cache):
            if not _is_full_write(llvm, td, first_leaf, total_bytes, derived_all, derived_zero):
                continue

        if _is_special_alloca(llvm, alloca):
            continue

        plans.append((alloca, first_leaf, last_leaf, after_last, total_bytes))

    return plans


def insert_lifetime(
    libllvm: pathlib.Path,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    min_bytes: int = DEFAULT_MIN_BYTES,
    all_functions: bool = False,
) -> dict:
    if min_bytes < 0:
        raise PassError("--min-bytes must be non-negative")
    llvm = Llvm(libllvm)
    ctx = mod = td = builder = None
    try:
        ctx, mod = llvm.load(source)
        td = llvm.CreateTD(llvm.GetDL(mod))
        minsize_kind = llvm.kind("minsize")
        naked_kind = llvm.kind("naked")
        presplitcoroutine_kind = llvm.kind("presplitcoroutine")
        k_captures = llvm.kind("captures")
        k_nocapture = llvm.kind("nocapture")
        k_returns_twice = llvm.kind("returns_twice")
        if not all_functions and minsize_kind == 0:
            raise PassError("libLLVM does not recognize the minsize attribute")

        start_fn = end_fn = intr_ty = None
        functions_updated = 0
        allocas_annotated = 0
        bytes_annotated = 0

        fn = llvm.FirstFunction(mod)
        while fn:
            if not llvm.IsDeclaration(fn) and llvm.FirstBlock(fn):
                is_naked = bool(naked_kind and llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, naked_kind))
                is_coro = bool(
                    presplitcoroutine_kind and llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, presplitcoroutine_kind)
                )
                eligible = all_functions or bool(llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize_kind))
                if eligible and not is_naked and not is_coro:
                    plans = _plan_function(
                        llvm, td, fn, min_bytes, k_captures, k_nocapture, k_returns_twice
                    )
                    if plans:
                        if start_fn is None:
                            start_fn, end_fn, intr_ty = _get_lifetime_intrinsics(llvm, ctx, mod)
                            builder = llvm.CreateBuilder(ctx)
                        # Insert all `lifetime.end` calls before all `lifetime.start`
                        # calls so adjacent disjoint allocas in the same block always
                        # serialize as `end(%a)` followed by `start(%b)`.
                        for alloca, _first, _last, after_last, _total in plans:
                            llvm.PositionBefore(builder, after_last)
                            llvm.BuildCall2(builder, intr_ty, end_fn, (P * 1)(alloca), 1, b"")
                        for alloca, first_leaf, _last, _after, total_bytes in plans:
                            llvm.PositionBefore(builder, first_leaf)
                            llvm.BuildCall2(builder, intr_ty, start_fn, (P * 1)(alloca), 1, b"")
                            allocas_annotated += 1
                            bytes_annotated += total_bytes
                        functions_updated += 1
            fn = llvm.NextFunction(fn)

        if allocas_annotated == 0:
            _copy_unchanged(source, output)
        else:
            llvm.save(mod, output)
    finally:
        if builder:
            llvm.DisposeBuilder(builder)
        if td:
            llvm.DisposeTD(td)
        if mod:
            llvm.DisposeModule(mod)
        if ctx:
            llvm.ContextDispose(ctx)

    return {
        "pass": "insert-lifetime",
        "functions_updated": functions_updated,
        "allocas_annotated": allocas_annotated,
        "bytes_annotated": bytes_annotated,
    }


def _json_line(summary: dict) -> str:
    return json.dumps(summary, sort_keys=True).replace("##[", "##\\u005b") + "\n"


def _display_rule() -> Callable[[str], str]:
    root = str(pathlib.Path(__file__).resolve().parents[2])
    if root not in sys.path:
        sys.path.insert(0, root)
    from scripts.pgso.runner import display_line

    return display_line


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--libllvm", required=True, type=pathlib.Path)
    parser.add_argument("--min-bytes", type=int, default=DEFAULT_MIN_BYTES)
    parser.add_argument("--all-functions", action="store_true")
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args(argv)
    try:
        summary = insert_lifetime(
            args.libllvm,
            args.source,
            args.output,
            min_bytes=args.min_bytes,
            all_functions=args.all_functions,
        )
    except (OSError, PassError) as error:
        display = _display_rule()
        sys.stderr.write(f"ir_lifetime: {display(str(error))}\n")
        return 1
    sys.stdout.write(_json_line(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
