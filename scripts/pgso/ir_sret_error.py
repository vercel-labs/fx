#!/usr/bin/env python3
"""Return Zig-style `sret` error-union `i16` tags in the return register.

    python3 -m scripts.pgso.ir_sret_error --libllvm <libLLVM> \
        [--min-callers 2] [--min-replaced 2] [--allow-hot] <in.bc> <out.bc>

For `internal`/`private` `fastcc` `void`-returning defined functions whose
parameter 0 carries `sret(S)` for a sized struct `S = { Payload, i16, ... }`
(Zig's error-union layout, packed or unpacked, with tag at field index 1), this
pass rewrites the function and every direct call site to return `zeroext i16`
and strips `sret(S)` (since LLVM allows `sret` only on `void` functions).

Callee writes into the `sret` slot are left untouched so callers that forward
or copy `S` in memory remain valid. At each `ret void`, the pass forwards a
provably dominating same-block non-volatile non-atomic `i16` store to
`param0 + tag_off` when available, and otherwise emits `load i16` from
`param0 + tag_off` right before `ret` (stripping `writeonly`/`memory`/`readnone`
on the callee, param 0, and rewritten call sites when any fallback load is
inserted). At each call site, subsequent non-volatile non-atomic `load i16`
instructions from the same `sret` base at `tag_off` in the same basic block
with no intervening aliasing write are replaced with the returned `i16`.

By default, only non-speed-optimized functions (`minsize` or `optsize` on the
callee and on every caller, matching `zeroext-i16` in `ir_size.py`) are
rewritten; pass `--allow-hot` to include hot functions as well.
"""

from __future__ import annotations

import argparse
import ctypes as C
import json
import os
import pathlib
import sys
from collections.abc import Callable, Sequence
from typing import Any

P = C.c_void_p

# LLVM 22 C-API enum constants (verified against llvm-c/Core.h).
TK_VOID = 0
TK_INTEGER = 8
TK_STRUCT = 10
TK_ARRAY = 11
TK_POINTER = 12
TK_SCALABLE_VECTOR = 17

LINK_INTERNAL = 8
LINK_PRIVATE = 9

FAST_CALL_CONV = 8

TCK_NONE = 0
TCK_TAIL = 1
TCK_MUSTTAIL = 2
TCK_NOTAIL = 3

ATTR_RETURN_INDEX = 0
ATTR_FIRST_ARG_INDEX = 1
ATTR_FUNCTION_INDEX = 0xFFFFFFFF

OP_ADD = 8
OP_FREM = 19
OP_SHL = 20
OP_XOR = 25
OP_ALLOCA = 26
OP_LOAD = 27
OP_STORE = 28
OP_GEP = 29
OP_TRUNC = 30
OP_FPEXT = 38
OP_PTRTOINT = 39
OP_INTTOPTR = 40
OP_BITCAST = 41
OP_ICMP = 42
OP_FCMP = 43
OP_PHI = 44
OP_CALL = 45
OP_SELECT = 46
OP_EXTRACT_ELEMENT = 50
OP_INSERT_ELEMENT = 51
OP_SHUFFLE_VECTOR = 52
OP_EXTRACT_VALUE = 53
OP_INSERT_VALUE = 54
OP_ADDRSPACECAST = 60
OP_FNEG = 66
OP_FREEZE = 68
OP_PTRTOADDR = 69

# Instructions that never write memory or act as synchronization fences.
PURE_NON_MEM_OPCODES = frozenset(
    {
        *range(OP_ADD, OP_FREM + 1),
        *range(OP_SHL, OP_XOR + 1),
        OP_ALLOCA,
        OP_GEP,
        *range(OP_TRUNC, OP_FPEXT + 1),
        OP_PTRTOINT,
        OP_INTTOPTR,
        OP_BITCAST,
        OP_ICMP,
        OP_FCMP,
        OP_PHI,
        OP_SELECT,
        OP_EXTRACT_ELEMENT,
        OP_INSERT_ELEMENT,
        OP_SHUFFLE_VECTOR,
        OP_EXTRACT_VALUE,
        OP_INSERT_VALUE,
        OP_ADDRSPACECAST,
        OP_FNEG,
        OP_FREEZE,
        OP_PTRTOADDR,
    }
)

NO_WRITE_INTRINSICS_EXACT = frozenset(
    {
        "llvm.assume",
        "llvm.pseudoprobe",
        "llvm.experimental.noalias.scope.decl",
    }
)
NO_WRITE_INTRINSICS_PREFIX = (
    "llvm.dbg.",
    "llvm.objectsize.",
    "llvm.ptr.annotation.",
    "llvm.var.annotation.",
    "llvm.annotation.",
)
MEM_WRITE_INTRINSICS_PREFIX = (
    "llvm.memcpy.p0.p0.",
    "llvm.memcpy.inline.p0.p0.",
    "llvm.memmove.p0.p0.",
    "llvm.memset.p0.",
    "llvm.memset.inline.p0.",
)
LIFETIME_INTRINSICS_PREFIX = (
    "llvm.lifetime.start",
    "llvm.lifetime.end",
)

TAG_FIELD_INDEX = 1
TAG_BITS = 16
TAG_BYTES = 2
LLVM_RETURN_STATUS_ACTION = 2


class PassError(Exception):
    pass


class LlvmApi:
    """Minimal ctypes wrapper over the pinned libLLVM C API."""

    def __init__(self, library: pathlib.Path) -> None:
        self.library = library
        try:
            self.lib = C.CDLL(str(library))
        except OSError as error:
            raise PassError(f"cannot load libLLVM {library}: {error.strerror or error}") from error
        f = self._fn
        # Context / bitcode / messages
        self.ContextCreate = f("LLVMContextCreate", P)
        self.ContextDispose = f("LLVMContextDispose", None, P)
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
        self.VerifyModule = f("LLVMVerifyModule", C.c_int, P, C.c_int, C.POINTER(P))
        self.DisposeModule = f("LLVMDisposeModule", None, P)
        # Target data
        self.GetDL = f("LLVMGetDataLayoutStr", C.c_char_p, P)
        self.CreateTD = f("LLVMCreateTargetData", P, C.c_char_p)
        self.DisposeTD = f("LLVMDisposeTargetData", None, P)
        self.ABISize = f("LLVMABISizeOfType", C.c_ulonglong, P, P)
        self.StoreSize = f("LLVMStoreSizeOfType", C.c_ulonglong, P, P)
        self.OffsetOfElement = f("LLVMOffsetOfElement", C.c_ulonglong, P, P, C.c_uint)
        # Types
        self.Int8Ty = f("LLVMInt8TypeInContext", P, P)
        self.Int16Ty = f("LLVMInt16TypeInContext", P, P)
        self.Int64Ty = f("LLVMInt64TypeInContext", P, P)
        self.TypeOf = f("LLVMTypeOf", P, P)
        self.TypeKind = f("LLVMGetTypeKind", C.c_int, P)
        self.IntWidth = f("LLVMGetIntTypeWidth", C.c_uint, P)
        self.PointerAddressSpace = f("LLVMGetPointerAddressSpace", C.c_uint, P)
        self.IsOpaqueStruct = f("LLVMIsOpaqueStruct", C.c_int, P)
        self.CountStructElems = f("LLVMCountStructElementTypes", C.c_uint, P)
        self.StructElemType = f("LLVMStructGetTypeAtIndex", P, P, C.c_uint)
        self.ElementType = f("LLVMGetElementType", P, P)
        self.FunctionType = f("LLVMFunctionType", P, P, C.POINTER(P), C.c_uint, C.c_int)
        self.IsFunctionVarArg = f("LLVMIsFunctionVarArg", C.c_int, P)
        self.GetReturnType = f("LLVMGetReturnType", P, P)
        self.CountParamTypes = f("LLVMCountParamTypes", C.c_uint, P)
        self.GetParamTypes = f("LLVMGetParamTypes", None, P, C.POINTER(P))
        # Values / uses / globals / functions
        self.GetValueName2 = f("LLVMGetValueName2", P, P, C.POINTER(C.c_size_t))
        self.SetValueName2 = f("LLVMSetValueName2", None, P, C.c_char_p, C.c_size_t)
        self.ReplaceAllUses = f("LLVMReplaceAllUsesWith", None, P, P)
        self.FirstUse = f("LLVMGetFirstUse", P, P)
        self.NextUse = f("LLVMGetNextUse", P, P)
        self.GetUser = f("LLVMGetUser", P, P)
        self.GetOperand = f("LLVMGetOperand", P, P, C.c_uint)
        self.NumOperands = f("LLVMGetNumOperands", C.c_int, P)
        self.ConstInt = f("LLVMConstInt", P, P, C.c_ulonglong, C.c_int)
        self.ConstZExt = f("LLVMConstIntGetZExtValue", C.c_ulonglong, P)
        self.ConstSExt = f("LLVMConstIntGetSExtValue", C.c_int64, P)
        self.IsAConstantInt = f("LLVMIsAConstantInt", P, P)
        self.IsAConstantExpr = f("LLVMIsAConstantExpr", P, P)
        self.ConstOpcode = f("LLVMGetConstOpcode", C.c_int, P)
        self.IsAGlobalValue = f("LLVMIsAGlobalValue", P, P)
        self.IsAFunction = f("LLVMIsAFunction", P, P)
        self.IsAArgument = f("LLVMIsAArgument", P, P)
        self.IsAAllocaInst = f("LLVMIsAAllocaInst", P, P)
        self.IsAInstruction = f("LLVMIsAInstruction", P, P)
        self.IsACallInst = f("LLVMIsACallInst", P, P)
        self.IsAIntrinsic = f("LLVMIsAIntrinsicInst", P, P)
        self.IsALoadInst = f("LLVMIsALoadInst", P, P)
        self.IsAStoreInst = f("LLVMIsAStoreInst", P, P)
        self.IsAGEPInst = f("LLVMIsAGetElementPtrInst", P, P)
        self.IsAReturnInst = f("LLVMIsAReturnInst", P, P)
        self.FirstFunction = f("LLVMGetFirstFunction", P, P)
        self.NextFunction = f("LLVMGetNextFunction", P, P)
        self.AddFunction = f("LLVMAddFunction", P, P, C.c_char_p, P)
        self.DeleteFunction = f("LLVMDeleteFunction", None, P)
        self.IsDeclaration = f("LLVMIsDeclaration", C.c_int, P)
        self.GetIntrinsicID = f("LLVMGetIntrinsicID", C.c_uint, P)
        self.GlobalValueType = f("LLVMGlobalGetValueType", P, P)
        self.GetLinkage = f("LLVMGetLinkage", C.c_int, P)
        self.SetLinkage = f("LLVMSetLinkage", None, P, C.c_int)
        self.GetVisibility = f("LLVMGetVisibility", C.c_int, P)
        self.SetVisibility = f("LLVMSetVisibility", None, P, C.c_int)
        self.GetDLLStorageClass = f("LLVMGetDLLStorageClass", C.c_int, P)
        self.SetDLLStorageClass = f("LLVMSetDLLStorageClass", None, P, C.c_int)
        self.GetUnnamedAddress = f("LLVMGetUnnamedAddress", C.c_int, P)
        self.SetUnnamedAddress = f("LLVMSetUnnamedAddress", None, P, C.c_int)
        self.GetAlignment = f("LLVMGetAlignment", C.c_uint, P)
        self.SetAlignment = f("LLVMSetAlignment", None, P, C.c_uint)
        self.GetSection = f("LLVMGetSection", C.c_char_p, P)
        self.SetSection = f("LLVMSetSection", None, P, C.c_char_p)
        self.GetComdat = f("LLVMGetComdat", P, P)
        self.GetGC = f("LLVMGetGC", C.c_char_p, P)
        self.SetGC = f("LLVMSetGC", None, P, C.c_char_p)
        self.HasPersonalityFn = f("LLVMHasPersonalityFn", C.c_int, P)
        self.GetPersonalityFn = f("LLVMGetPersonalityFn", P, P)
        self.SetPersonalityFn = f("LLVMSetPersonalityFn", None, P, P)
        self.HasPrefixData = f("LLVMHasPrefixData", C.c_int, P)
        self.HasPrologueData = f("LLVMHasPrologueData", C.c_int, P)
        self.FunctionCallConv = f("LLVMGetFunctionCallConv", C.c_uint, P)
        self.SetFunctionCallConv = f("LLVMSetFunctionCallConv", None, P, C.c_uint)
        self.CountParams = f("LLVMCountParams", C.c_uint, P)
        self.GetParam = f("LLVMGetParam", P, P, C.c_uint)
        self.GetParamParent = f("LLVMGetParamParent", P, P)
        self.GetAllocatedType = f("LLVMGetAllocatedType", P, P)
        # Attributes
        self.EnumAttrKindForName = f("LLVMGetEnumAttributeKindForName", C.c_uint, C.c_char_p, C.c_size_t)
        self.CreateEnumAttr = f("LLVMCreateEnumAttribute", P, P, C.c_uint, C.c_ulonglong)
        self.GetEnumAttrKind = f("LLVMGetEnumAttributeKind", C.c_uint, P)
        self.GetEnumAttrValue = f("LLVMGetEnumAttributeValue", C.c_ulonglong, P)
        self.GetTypeAttrValue = f("LLVMGetTypeAttributeValue", P, P)
        self.IsEnumAttr = f("LLVMIsEnumAttribute", C.c_int, P)
        self.IsTypeAttr = f("LLVMIsTypeAttribute", C.c_int, P)
        self.GetAttrCountAt = f("LLVMGetAttributeCountAtIndex", C.c_uint, P, C.c_uint)
        self.GetAttrsAt = f("LLVMGetAttributesAtIndex", None, P, C.c_uint, C.POINTER(P))
        self.GetEnumAttrAt = f("LLVMGetEnumAttributeAtIndex", P, P, C.c_uint, C.c_uint)
        self.AddAttrAt = f("LLVMAddAttributeAtIndex", None, P, C.c_uint, P)
        self.GetCallSiteAttrCount = f("LLVMGetCallSiteAttributeCount", C.c_uint, P, C.c_uint)
        self.GetCallSiteAttrs = f("LLVMGetCallSiteAttributes", None, P, C.c_uint, C.POINTER(P))
        self.GetCallSiteEnumAttr = f("LLVMGetCallSiteEnumAttribute", P, P, C.c_uint, C.c_uint)
        self.AddCallSiteAttr = f("LLVMAddCallSiteAttribute", None, P, C.c_uint, P)
        # Metadata
        self.GlobalCopyAllMetadata = f("LLVMGlobalCopyAllMetadata", P, P, C.POINTER(C.c_size_t))
        self.GlobalAddMetadata = f("LLVMGlobalAddMetadata", None, P, C.c_uint, P)
        self.GlobalClearMetadata = f("LLVMGlobalClearMetadata", None, P)
        self.InstGetAllMetadataOtherThanDebugLoc = f(
            "LLVMInstructionGetAllMetadataOtherThanDebugLoc",
            P,
            P,
            C.POINTER(C.c_size_t),
        )
        self.DisposeValueMetadataEntries = f("LLVMDisposeValueMetadataEntries", None, P)
        self.MDEntryKind = f("LLVMValueMetadataEntriesGetKind", C.c_uint, P, C.c_uint)
        self.MDEntryMetadata = f("LLVMValueMetadataEntriesGetMetadata", P, P, C.c_uint)
        self.MetadataAsValue = f("LLVMMetadataAsValue", P, P, P)
        self.SetMetadata = f("LLVMSetMetadata", None, P, C.c_uint, P)
        self.GetDebugLoc = f("LLVMInstructionGetDebugLoc", P, P)
        self.SetDebugLoc = f("LLVMInstructionSetDebugLoc", None, P, P)
        # Blocks / instructions / calls / builder
        self.FirstBlock = f("LLVMGetFirstBasicBlock", P, P)
        self.NextBlock = f("LLVMGetNextBasicBlock", P, P)
        self.BlockParent = f("LLVMGetBasicBlockParent", P, P)
        self.BlockAsValue = f("LLVMBasicBlockAsValue", P, P)
        self.RemoveBlockFromParent = f("LLVMRemoveBasicBlockFromParent", None, P)
        self.AppendExistingBlock = f("LLVMAppendExistingBasicBlock", None, P, P)
        self.FirstInst = f("LLVMGetFirstInstruction", P, P)
        self.NextInst = f("LLVMGetNextInstruction", P, P)
        self.PrevInst = f("LLVMGetPreviousInstruction", P, P)
        self.InstParent = f("LLVMGetInstructionParent", P, P)
        self.InstOpcode = f("LLVMGetInstructionOpcode", C.c_int, P)
        self.EraseInst = f("LLVMInstructionEraseFromParent", None, P)
        self.GEPSourceType = f("LLVMGetGEPSourceElementType", P, P)
        self.GetVolatile = f("LLVMGetVolatile", C.c_int, P)
        self.GetOrdering = f("LLVMGetOrdering", C.c_int, P)
        self.CalledValue = f("LLVMGetCalledValue", P, P)
        self.CalledFunctionType = f("LLVMGetCalledFunctionType", P, P)
        self.InstructionCallConv = f("LLVMGetInstructionCallConv", C.c_uint, P)
        self.SetInstructionCallConv = f("LLVMSetInstructionCallConv", None, P, C.c_uint)
        self.NumArgOperands = f("LLVMGetNumArgOperands", C.c_uint, P)
        self.NumOperandBundles = f("LLVMGetNumOperandBundles", C.c_uint, P)
        self.TailCallKind = f("LLVMGetTailCallKind", C.c_uint, P)
        self.SetTailCallKind = f("LLVMSetTailCallKind", None, P, C.c_uint)
        self.CreateBuilder = f("LLVMCreateBuilderInContext", P, P)
        self.DisposeBuilder = f("LLVMDisposeBuilder", None, P)
        self.PositionBefore = f("LLVMPositionBuilderBefore", None, P, P)
        self.BuildInBoundsGEP2 = f(
            "LLVMBuildInBoundsGEP2",
            P,
            P,
            P,
            P,
            C.POINTER(P),
            C.c_uint,
            C.c_char_p,
        )
        self.BuildLoad2 = f("LLVMBuildLoad2", P, P, P, P, C.c_char_p)
        self.BuildCall2 = f(
            "LLVMBuildCall2",
            P,
            P,
            P,
            P,
            C.POINTER(P),
            C.c_uint,
            C.c_char_p,
        )
        self.BuildRet = f("LLVMBuildRet", P, P, P)

    def _fn(self, name: str, res: Any, *args: Any) -> Any:
        try:
            fn = getattr(self.lib, name)
        except AttributeError as error:
            raise PassError(f"{self.library} has no {name}; incompatible libLLVM") from error
        fn.restype = res
        fn.argtypes = list(args)
        return fn

    def attr_kind(self, name: bytes) -> int:
        return int(self.EnumAttrKindForName(name, len(name)))

    def raw_name(self, value: Any) -> bytes:
        length = C.c_size_t()
        ptr = self.GetValueName2(value, C.byref(length))
        return C.string_at(ptr, length.value) if ptr and length.value else b""

    def name(self, value: Any) -> str:
        return self.raw_name(value).decode("utf-8", "replace")


def _users(llvm: LlvmApi, value: Any) -> list[Any]:
    out: list[Any] = []
    use = llvm.FirstUse(value)
    while use:
        out.append(llvm.GetUser(use))
        use = llvm.NextUse(use)
    return out


def _blocks(llvm: LlvmApi, fn: Any) -> list[Any]:
    out: list[Any] = []
    bb = llvm.FirstBlock(fn)
    while bb:
        out.append(bb)
        bb = llvm.NextBlock(bb)
    return out


def _gep_const_byte_offset(llvm: LlvmApi, td: Any, gep: Any) -> int | None:
    if llvm.TypeKind(llvm.TypeOf(gep)) != TK_POINTER:
        return None
    n_ops = llvm.NumOperands(gep)
    if n_ops < 2:
        return 0
    ty = llvm.GEPSourceType(gep)
    offset = 0
    for idx_i in range(1, n_ops):
        idx_v = llvm.GetOperand(gep, idx_i)
        if not llvm.IsAConstantInt(idx_v):
            return None
        if llvm.IntWidth(llvm.TypeOf(idx_v)) > 64:
            return None
        idx = int(llvm.ConstSExt(idx_v))
        if idx_i == 1:
            tk = llvm.TypeKind(ty)
            if tk in (TK_VOID, TK_SCALABLE_VECTOR):
                return None
            if tk == TK_STRUCT and llvm.IsOpaqueStruct(ty):
                return None
            offset += idx * int(llvm.ABISize(td, ty))
            continue
        tk = llvm.TypeKind(ty)
        if tk == TK_STRUCT:
            if llvm.IsOpaqueStruct(ty) or idx < 0 or idx >= llvm.CountStructElems(ty):
                return None
            offset += int(llvm.OffsetOfElement(td, ty, idx))
            ty = llvm.StructElemType(ty, idx)
        elif tk == TK_ARRAY:
            elem = llvm.ElementType(ty)
            elem_tk = llvm.TypeKind(elem)
            if elem_tk == TK_SCALABLE_VECTOR:
                return None
            if elem_tk == TK_STRUCT and llvm.IsOpaqueStruct(elem):
                return None
            offset += idx * int(llvm.ABISize(td, elem))
            ty = elem
        else:
            return None
    return offset


def _resolve_ptr(llvm: LlvmApi, td: Any, ptr: Any) -> tuple[Any, int | None]:
    """Strip constant-offset GEPs and bitcasts, returning `(base, byte_offset)`.

    Returns `(None, None)` when any step uses a dynamic/unsupported index or
    a cycle is encountered. Never crosses `addrspacecast`.
    """
    seen: set[int] = set()
    offset = 0
    cur = ptr
    while cur:
        if cur in seen:
            return None, None
        seen.add(cur)
        if llvm.IsAGEPInst(cur):
            step = _gep_const_byte_offset(llvm, td, cur)
            if step is None:
                return None, None
            offset += step
            cur = llvm.GetOperand(cur, 0)
        elif llvm.IsAInstruction(cur) and llvm.InstOpcode(cur) == OP_BITCAST:
            cur = llvm.GetOperand(cur, 0)
        elif llvm.IsAConstantExpr(cur) and llvm.NumOperands(cur) >= 1:
            op = llvm.ConstOpcode(cur)
            if op == OP_GEP:
                step = _gep_const_byte_offset(llvm, td, cur)
                if step is None:
                    return None, None
                offset += step
                cur = llvm.GetOperand(cur, 0)
            elif op == OP_BITCAST:
                cur = llvm.GetOperand(cur, 0)
            else:
                break
        else:
            break
    return cur, offset


def _ranges_disjoint(
    llvm: LlvmApi,
    base_a: Any,
    off_a: int | None,
    len_a: int,
    base_b: Any,
    off_b: int,
    len_b: int,
) -> bool:
    """True when `[base_a + off_a, +len_a)` is provably disjoint from
    `[base_b + off_b, +len_b)` within the same function activation."""
    if base_a is None or base_b is None:
        return False
    if len_a == 0 or len_b == 0:
        return True
    if base_a == base_b:
        if off_a is None:
            return False
        return off_a + len_a <= off_b or off_b + len_b <= off_a
    a_alloca = bool(llvm.IsAAllocaInst(base_a))
    b_alloca = bool(llvm.IsAAllocaInst(base_b))
    if a_alloca and b_alloca:
        return True
    if a_alloca and (llvm.IsAArgument(base_b) or llvm.IsAGlobalValue(base_b)):
        return True
    if b_alloca and (llvm.IsAArgument(base_a) or llvm.IsAGlobalValue(base_a)):
        return True
    return False


def _inst_preserves_tag_slot(llvm: LlvmApi, td: Any, inst: Any, target_base: Any, target_off: int) -> bool:
    """Deny-by-default check that `inst` neither overwrites `[target_base + target_off, +2)`
    nor executes an atomic/volatile ordering operation."""
    op = llvm.InstOpcode(inst)
    if op in PURE_NON_MEM_OPCODES:
        return True
    if op == OP_LOAD:
        return llvm.GetVolatile(inst) == 0 and llvm.GetOrdering(inst) == 0
    if op == OP_STORE:
        if llvm.GetVolatile(inst) != 0 or llvm.GetOrdering(inst) != 0:
            return False
        val_ty = llvm.TypeOf(llvm.GetOperand(inst, 0))
        if llvm.TypeKind(val_ty) == TK_SCALABLE_VECTOR:
            return False
        store_len = int(llvm.StoreSize(td, val_ty))
        s_base, s_off = _resolve_ptr(llvm, td, llvm.GetOperand(inst, 1))
        return _ranges_disjoint(llvm, s_base, s_off, store_len, target_base, target_off, TAG_BYTES)
    if op == OP_CALL and llvm.IsAIntrinsic(inst):
        callee = llvm.CalledValue(inst)
        if not callee or not llvm.IsAFunction(callee):
            return False
        cname = llvm.name(callee)
        if cname in NO_WRITE_INTRINSICS_EXACT or cname.startswith(NO_WRITE_INTRINSICS_PREFIX):
            return True
        if cname.startswith(LIFETIME_INTRINSICS_PREFIX):
            n_args = llvm.NumArgOperands(inst)
            if n_args < 1:
                return False
            # Pointer operand is the last argument in both 1-arg (LLVM 22) and 2-arg forms.
            p_base, _ = _resolve_ptr(llvm, td, llvm.GetOperand(inst, n_args - 1))
            return bool(p_base and llvm.IsAAllocaInst(p_base) and p_base != target_base)
        if cname.startswith(MEM_WRITE_INTRINSICS_PREFIX) and llvm.NumArgOperands(inst) == 4:
            length_v = llvm.GetOperand(inst, 2)
            vol_v = llvm.GetOperand(inst, 3)
            if (
                llvm.IsAConstantInt(length_v)
                and llvm.IntWidth(llvm.TypeOf(length_v)) <= 64
                and llvm.IsAConstantInt(vol_v)
                and llvm.ConstZExt(vol_v) == 0
            ):
                m_len = int(llvm.ConstZExt(length_v))
                d_base, d_off = _resolve_ptr(llvm, td, llvm.GetOperand(inst, 0))
                return _ranges_disjoint(llvm, d_base, d_off, m_len, target_base, target_off, TAG_BYTES)
        return False
    return False


def _find_caller_tag_loads(
    llvm: LlvmApi,
    td: Any,
    i16_ty: Any,
    call: Any,
    sret_base: Any,
    sret_off: int,
    tag_offset: int,
) -> list[Any]:
    """Collect subsequent non-volatile non-atomic `load i16` instructions in the
    same basic block reading `[sret_base + sret_off + tag_offset, +2)` before any
    potentially aliasing write or synchronization."""
    target_off = sret_off + tag_offset
    loads: list[Any] = []
    inst = llvm.NextInst(call)
    while inst:
        if (
            llvm.IsALoadInst(inst)
            and llvm.TypeOf(inst) == i16_ty
            and llvm.GetVolatile(inst) == 0
            and llvm.GetOrdering(inst) == 0
        ):
            l_base, l_off = _resolve_ptr(llvm, td, llvm.GetOperand(inst, 0))
            if l_base == sret_base and l_off == target_off:
                loads.append(inst)
                inst = llvm.NextInst(inst)
                continue
        if not _inst_preserves_tag_slot(llvm, td, inst, sret_base, target_off):
            break
        inst = llvm.NextInst(inst)
    return loads


def _find_callee_tag_store(
    llvm: LlvmApi,
    td: Any,
    i16_ty: Any,
    ret_inst: Any,
    param0: Any,
    tag_offset: int,
) -> Any | None:
    """Walk backwards in `ret_inst`'s basic block to find a dominating
    non-volatile non-atomic `store i16 %v, ptr (param0 + tag_offset)` with no
    intervening aliasing write. Returns the `StoreInst` or `None`."""
    inst = llvm.PrevInst(ret_inst)
    while inst:
        if (
            llvm.IsAStoreInst(inst)
            and llvm.GetVolatile(inst) == 0
            and llvm.GetOrdering(inst) == 0
            and llvm.TypeOf(llvm.GetOperand(inst, 0)) == i16_ty
        ):
            s_base, s_off = _resolve_ptr(llvm, td, llvm.GetOperand(inst, 1))
            if s_base == param0 and s_off == tag_offset:
                return inst
        if not _inst_preserves_tag_slot(llvm, td, inst, param0, tag_offset):
            return None
        inst = llvm.PrevInst(inst)
    return None


def _get_sret_struct_type(llvm: LlvmApi, holder: Any, *, is_call: bool, sret_kind: int) -> Any | None:
    attr = (
        llvm.GetCallSiteEnumAttr(holder, ATTR_FIRST_ARG_INDEX, sret_kind)
        if is_call
        else llvm.GetEnumAttrAt(holder, ATTR_FIRST_ARG_INDEX, sret_kind)
    )
    if not attr or not llvm.IsTypeAttr(attr):
        return None
    return llvm.GetTypeAttrValue(attr)


def _attr_matches_kind(llvm: LlvmApi, attr: Any, drop_kinds: frozenset[int]) -> bool:
    if not drop_kinds:
        return False
    if llvm.IsEnumAttr(attr) or llvm.IsTypeAttr(attr):
        return int(llvm.GetEnumAttrKind(attr)) in drop_kinds
    return False


def _fn_has_attr_kind(llvm: LlvmApi, fn: Any, index: int, kinds: frozenset[int]) -> bool:
    count = int(llvm.GetAttrCountAt(fn, index))
    if count == 0:
        return False
    buf = (P * count)()
    llvm.GetAttrsAt(fn, index, buf)
    return any(_attr_matches_kind(llvm, buf[i], kinds) for i in range(count))


def _call_has_attr_kind(llvm: LlvmApi, call: Any, index: int, kinds: frozenset[int]) -> bool:
    count = int(llvm.GetCallSiteAttrCount(call, index))
    if count == 0:
        return False
    buf = (P * count)()
    llvm.GetCallSiteAttrs(call, index, buf)
    return any(_attr_matches_kind(llvm, buf[i], kinds) for i in range(count))


def _copy_fn_attrs(
    llvm: LlvmApi,
    src_fn: Any,
    dst_fn: Any,
    index: int,
    drop_kinds: frozenset[int] = frozenset(),
) -> None:
    count = int(llvm.GetAttrCountAt(src_fn, index))
    if count == 0:
        return
    buf = (P * count)()
    llvm.GetAttrsAt(src_fn, index, buf)
    for i in range(count):
        attr = buf[i]
        if not _attr_matches_kind(llvm, attr, drop_kinds):
            llvm.AddAttrAt(dst_fn, index, attr)


def _copy_call_attrs(
    llvm: LlvmApi,
    src_call: Any,
    dst_call: Any,
    index: int,
    drop_kinds: frozenset[int] = frozenset(),
) -> None:
    count = int(llvm.GetCallSiteAttrCount(src_call, index))
    if count == 0:
        return
    buf = (P * count)()
    llvm.GetCallSiteAttrs(src_call, index, buf)
    for i in range(count):
        attr = buf[i]
        if not _attr_matches_kind(llvm, attr, drop_kinds):
            llvm.AddCallSiteAttr(dst_call, index, attr)


def _is_speed_optimized(llvm: LlvmApi, fn: Any, size_kinds: tuple[int, int]) -> bool:
    return not any(llvm.GetEnumAttrAt(fn, ATTR_FUNCTION_INDEX, k) for k in size_kinds)


def _param_index(llvm: LlvmApi, arg: Any) -> tuple[Any, int] | None:
    parent = llvm.GetParamParent(arg)
    if not parent:
        return None
    n_params = int(llvm.CountParams(parent))
    for i in range(n_params):
        if llvm.GetParam(parent, i) == arg:
            return parent, i
    return None


def _can_preserve_tail_marker(
    llvm: LlvmApi,
    td: Any,
    call: Any,
    *,
    stack_arg_kinds: frozenset[int],
) -> bool:
    """True only when arg 0 is provably not a caller stack slot (`alloca` or
    `byval`/`inalloca` parameter), so preserving LLVM's `tail` call marker
    cannot cause tail-call elimination to access a popped caller frame."""
    s_base, _ = _resolve_ptr(llvm, td, llvm.GetOperand(call, 0))
    if s_base is None:
        return False
    if llvm.IsAGlobalValue(s_base):
        return True
    if llvm.IsAArgument(s_base):
        located = _param_index(llvm, s_base)
        if located is None:
            return False
        parent_fn, idx = located
        return not _fn_has_attr_kind(llvm, parent_fn, ATTR_FIRST_ARG_INDEX + idx, stack_arg_kinds)
    return False


def _sret_tag_provably_dereferenceable(
    llvm: LlvmApi,
    td: Any,
    fn: Any,
    call: Any,
    loads: Sequence[Any],
    s_base: Any,
    s_off: int | None,
    *,
    tag_offset: int,
    deref_kind: int,
) -> bool:
    """True when `[param0 + tag_offset, +2)` is guaranteed dereferenceable at
    `call`, so inserting a fallback `load i16` before `ret` cannot introduce a
    new faulting dereference."""
    if loads:
        return True
    needed = tag_offset + TAG_BYTES
    fn_deref = llvm.GetEnumAttrAt(fn, ATTR_FIRST_ARG_INDEX, deref_kind)
    if fn_deref and int(llvm.GetEnumAttrValue(fn_deref)) >= needed:
        return True
    call_deref = llvm.GetCallSiteEnumAttr(call, ATTR_FIRST_ARG_INDEX, deref_kind)
    if call_deref and int(llvm.GetEnumAttrValue(call_deref)) >= needed:
        return True
    if s_base is not None and s_off is not None and s_off >= 0 and llvm.IsAAllocaInst(s_base):
        arr_size = llvm.GetOperand(s_base, 0)
        if arr_size and llvm.IsAConstantInt(arr_size) and int(llvm.IntWidth(llvm.TypeOf(arr_size))) <= 64:
            alloc_ty = llvm.GetAllocatedType(s_base)
            if alloc_ty and int(llvm.TypeKind(alloc_ty)) != TK_SCALABLE_VECTOR:
                total_bytes = int(llvm.ABISize(td, alloc_ty)) * int(llvm.ConstZExt(arr_size))
                if s_off + needed <= total_bytes:
                    return True
    return False


def _analyze_candidate(
    llvm: LlvmApi,
    td: Any,
    fn: Any,
    *,
    i16_ty: Any,
    sret_kind: int,
    naked_kind: int,
    deref_kind: int,
    size_kinds: tuple[int, int],
    min_callers: int,
    min_replaced: int,
    allow_hot: bool,
) -> tuple[int, list[tuple[Any, list[Any]]], list[tuple[Any, Any | None]]] | None:
    """Validate `fn` and all its uses; return `(tag_offset, call_plans, ret_plans)`
    or `None` if `fn` does not satisfy every soundness and profitability check."""
    if llvm.IsDeclaration(fn) or llvm.GetIntrinsicID(fn) != 0:
        return None
    if llvm.GetLinkage(fn) not in (LINK_INTERNAL, LINK_PRIVATE):
        return None
    if llvm.FunctionCallConv(fn) != FAST_CALL_CONV:
        return None
    if llvm.GetComdat(fn) or llvm.HasPrefixData(fn) or llvm.HasPrologueData(fn):
        return None
    if llvm.GetEnumAttrAt(fn, ATTR_FUNCTION_INDEX, naked_kind):
        return None
    if not allow_hot and _is_speed_optimized(llvm, fn, size_kinds):
        return None

    fn_ty = llvm.GlobalValueType(fn)
    if llvm.IsFunctionVarArg(fn_ty):
        return None
    if llvm.TypeKind(llvm.GetReturnType(fn_ty)) != TK_VOID:
        return None
    n_params = int(llvm.CountParamTypes(fn_ty))
    if n_params < 1:
        return None
    param_tys = (P * n_params)()
    llvm.GetParamTypes(fn_ty, param_tys)
    if llvm.TypeKind(param_tys[0]) != TK_POINTER or llvm.PointerAddressSpace(param_tys[0]) != 0:
        return None

    sret_ty = _get_sret_struct_type(llvm, fn, is_call=False, sret_kind=sret_kind)
    if not sret_ty or llvm.TypeKind(sret_ty) != TK_STRUCT or llvm.IsOpaqueStruct(sret_ty):
        return None
    if int(llvm.CountStructElems(sret_ty)) <= TAG_FIELD_INDEX:
        return None
    elem1 = llvm.StructElemType(sret_ty, TAG_FIELD_INDEX)
    if llvm.TypeKind(elem1) != TK_INTEGER or int(llvm.IntWidth(elem1)) != TAG_BITS:
        return None
    struct_size = int(llvm.ABISize(td, sret_ty))
    tag_offset = int(llvm.OffsetOfElement(td, sret_ty, TAG_FIELD_INDEX))
    if tag_offset + TAG_BYTES > struct_size:
        return None

    # Validate every user of `fn` is a matching direct fastcc call without musttail/bundles.
    users = _users(llvm, fn)
    if len(users) < min_callers:
        return None
    calls: list[Any] = []
    seen_calls: set[int] = set()
    for user in users:
        if not llvm.IsACallInst(user) or llvm.CalledValue(user) != fn:
            return None
        if int(llvm.InstructionCallConv(user)) != FAST_CALL_CONV:
            return None
        if llvm.CalledFunctionType(user) != fn_ty:
            return None
        if int(llvm.TailCallKind(user)) == TCK_MUSTTAIL:
            return None
        if int(llvm.NumOperandBundles(user)) != 0:
            return None
        n_args = int(llvm.NumArgOperands(user))
        if n_args != n_params:
            return None
        if any(llvm.GetOperand(user, i) == fn for i in range(n_args)):
            return None
        call_sret_ty = _get_sret_struct_type(llvm, user, is_call=True, sret_kind=sret_kind)
        if call_sret_ty != sret_ty:
            return None
        caller_fn = llvm.BlockParent(llvm.InstParent(user))
        if not allow_hot and _is_speed_optimized(llvm, caller_fn, size_kinds):
            return None
        if user not in seen_calls:
            seen_calls.add(user)
            calls.append(user)

    if len(calls) < min_callers:
        return None

    # Inspect callee body: reject blockaddress-taken blocks and any musttail call,
    # and locate all `ret void` instructions.
    rets: list[Any] = []
    for bb in _blocks(llvm, fn):
        if any(not llvm.IsAInstruction(u) for u in _users(llvm, llvm.BlockAsValue(bb))):
            return None
        inst = llvm.FirstInst(bb)
        while inst:
            if llvm.IsACallInst(inst) and int(llvm.TailCallKind(inst)) == TCK_MUSTTAIL:
                return None
            if llvm.IsAReturnInst(inst):
                if llvm.NumOperands(inst) != 0:
                    return None
                rets.append(inst)
            inst = llvm.NextInst(inst)
    if not rets:
        return None

    # Gather replaceable caller tag loads and check profitability.
    call_plans: list[tuple[Any, list[Any]]] = []
    call_bases: list[tuple[Any, list[Any], Any, int | None]] = []
    total_loads = 0
    for call in calls:
        sret_arg = llvm.GetOperand(call, 0)
        s_base, s_off = _resolve_ptr(llvm, td, sret_arg)
        if s_base is None or s_off is None:
            loads: list[Any] = []
        else:
            loads = _find_caller_tag_loads(llvm, td, i16_ty, call, s_base, s_off, tag_offset)
        total_loads += len(loads)
        call_plans.append((call, loads))
        call_bases.append((call, loads, s_base, s_off))

    if total_loads < min_replaced:
        return None

    # Plan tag value source at each `ret void` (same-block store forwarding or fallback load).
    param0 = llvm.GetParam(fn, 0)
    ret_plans: list[tuple[Any, Any | None]] = []
    for ret_inst in rets:
        store_inst = _find_callee_tag_store(llvm, td, i16_ty, ret_inst, param0, tag_offset)
        ret_plans.append((ret_inst, store_inst))

    if any(store_inst is None for _, store_inst in ret_plans):
        for call, loads, s_base, s_off in call_bases:
            if not _sret_tag_provably_dereferenceable(
                llvm,
                td,
                fn,
                call,
                loads,
                s_base,
                s_off,
                tag_offset=tag_offset,
                deref_kind=deref_kind,
            ):
                return None

    return tag_offset, call_plans, ret_plans


def _rewrite_function(
    llvm: LlvmApi,
    td: Any,
    ctx: Any,
    mod: Any,
    builder: Any,
    fn: Any,
    *,
    tag_offset: int,
    call_plans: list[tuple[Any, list[Any]]],
    ret_plans: list[tuple[Any, Any | None]],
    i8_ty: Any,
    i16_ty: Any,
    i64_ty: Any,
    sret_kind: int,
    align_kind: int,
    zext_attr: Any,
    mem_drop_fn_kinds: frozenset[int],
    mem_drop_p0_kinds: frozenset[int],
    stack_arg_kinds: frozenset[int],
) -> tuple[Any, bool, int, int]:
    fn_ty = llvm.GlobalValueType(fn)
    n_params = int(llvm.CountParamTypes(fn_ty))
    param_tys = (P * n_params)()
    llvm.GetParamTypes(fn_ty, param_tys)
    new_fn_ty = llvm.FunctionType(i16_ty, param_tys, n_params, 0)

    needs_load = any(store_inst is None for _, store_inst in ret_plans)
    fn_drop = mem_drop_fn_kinds if needs_load else frozenset()
    p0_drop = frozenset({sret_kind}) | (mem_drop_p0_kinds if needs_load else frozenset())

    p0_align_attr = llvm.GetEnumAttrAt(fn, ATTR_FIRST_ARG_INDEX, align_kind)
    p0_align = int(llvm.GetEnumAttrValue(p0_align_attr)) if p0_align_attr else 0
    load_align = 2 if (p0_align >= 2 and p0_align % 2 == 0 and tag_offset % 2 == 0) else 1

    # Transfer exact symbol name to the replacement function.
    raw_name = llvm.raw_name(fn)
    llvm.SetValueName2(fn, b"", 0)
    if b"\x00" in raw_name:
        new_fn = llvm.AddFunction(mod, b"", new_fn_ty)
        llvm.SetValueName2(new_fn, raw_name, len(raw_name))
    else:
        new_fn = llvm.AddFunction(mod, raw_name, new_fn_ty)

    # Copy function-level properties.
    llvm.SetLinkage(new_fn, llvm.GetLinkage(fn))
    llvm.SetVisibility(new_fn, llvm.GetVisibility(fn))
    llvm.SetDLLStorageClass(new_fn, llvm.GetDLLStorageClass(fn))
    llvm.SetUnnamedAddress(new_fn, llvm.GetUnnamedAddress(fn))
    llvm.SetFunctionCallConv(new_fn, FAST_CALL_CONV)
    fn_align = int(llvm.GetAlignment(fn))
    if fn_align:
        llvm.SetAlignment(new_fn, fn_align)
    section = llvm.GetSection(fn)
    if section:
        llvm.SetSection(new_fn, section)
    gc = llvm.GetGC(fn)
    if gc:
        llvm.SetGC(new_fn, gc)
    if llvm.HasPersonalityFn(fn):
        llvm.SetPersonalityFn(new_fn, llvm.GetPersonalityFn(fn))

    # Copy attributes and attach `zeroext` on the new `i16` return.
    _copy_fn_attrs(llvm, fn, new_fn, ATTR_FUNCTION_INDEX, fn_drop)
    llvm.AddAttrAt(new_fn, ATTR_RETURN_INDEX, zext_attr)
    _copy_fn_attrs(llvm, fn, new_fn, ATTR_FIRST_ARG_INDEX, p0_drop)
    for i in range(1, n_params):
        _copy_fn_attrs(llvm, fn, new_fn, ATTR_FIRST_ARG_INDEX + i)

    # Copy function metadata (including `!dbg` and `!prof`).
    md_count = C.c_size_t()
    md_entries = llvm.GlobalCopyAllMetadata(fn, C.byref(md_count))
    if md_entries:
        try:
            for i in range(md_count.value):
                kind = llvm.MDEntryKind(md_entries, i)
                md = llvm.MDEntryMetadata(md_entries, i)
                llvm.GlobalAddMetadata(new_fn, kind, md)
        finally:
            llvm.DisposeValueMetadataEntries(md_entries)

    # Move basic blocks and remap parameters.
    for bb in _blocks(llvm, fn):
        llvm.RemoveBlockFromParent(bb)
        llvm.AppendExistingBlock(new_fn, bb)

    for i in range(n_params):
        old_p = llvm.GetParam(fn, i)
        new_p = llvm.GetParam(new_fn, i)
        p_raw = llvm.raw_name(old_p)
        if p_raw:
            llvm.SetValueName2(new_p, p_raw, len(p_raw))
        llvm.ReplaceAllUses(old_p, new_p)

    # Rewrite all direct calls (including any self-recursive calls) and replace tag loads.
    calls_rewritten = 0
    loads_replaced = 0
    for call, loads in call_plans:
        args = (P * n_params)(*(llvm.GetOperand(call, i) for i in range(n_params)))
        llvm.PositionBefore(builder, call)
        new_call = llvm.BuildCall2(
            builder,
            new_fn_ty,
            new_fn,
            args,
            n_params,
            b"sret.tag" if loads else b"",
        )
        llvm.SetInstructionCallConv(new_call, FAST_CALL_CONV)
        orig_tck = int(llvm.TailCallKind(call))
        if orig_tck == TCK_NOTAIL:
            new_tck = TCK_NOTAIL
        elif orig_tck == TCK_TAIL and _can_preserve_tail_marker(
            llvm, td, call, stack_arg_kinds=stack_arg_kinds
        ):
            new_tck = TCK_TAIL
        else:
            new_tck = TCK_NONE
        llvm.SetTailCallKind(new_call, new_tck)
        _copy_call_attrs(llvm, call, new_call, ATTR_FUNCTION_INDEX, fn_drop)
        llvm.AddCallSiteAttr(new_call, ATTR_RETURN_INDEX, zext_attr)
        _copy_call_attrs(llvm, call, new_call, ATTR_FIRST_ARG_INDEX, p0_drop)
        for i in range(1, n_params):
            _copy_call_attrs(llvm, call, new_call, ATTR_FIRST_ARG_INDEX + i)
        dl = llvm.GetDebugLoc(call)
        if dl:
            llvm.SetDebugLoc(new_call, dl)
        imd_count = C.c_size_t()
        imd_entries = llvm.InstGetAllMetadataOtherThanDebugLoc(call, C.byref(imd_count))
        if imd_entries:
            try:
                for i in range(imd_count.value):
                    kind = llvm.MDEntryKind(imd_entries, i)
                    md = llvm.MDEntryMetadata(imd_entries, i)
                    llvm.SetMetadata(new_call, kind, llvm.MetadataAsValue(ctx, md))
            finally:
                llvm.DisposeValueMetadataEntries(imd_entries)
        for load_inst in loads:
            llvm.ReplaceAllUses(load_inst, new_call)
            llvm.EraseInst(load_inst)
            loads_replaced += 1
        llvm.EraseInst(call)
        calls_rewritten += 1

    # Rewrite every `ret void` inside `new_fn` to `ret i16`.
    new_p0 = llvm.GetParam(new_fn, 0)
    for ret_inst, store_inst in ret_plans:
        llvm.PositionBefore(builder, ret_inst)
        dl = llvm.GetDebugLoc(ret_inst)
        if store_inst is not None:
            tag_val = llvm.GetOperand(store_inst, 0)
        else:
            if tag_offset == 0:
                tag_ptr = new_p0
            else:
                idx_arr = (P * 1)(llvm.ConstInt(i64_ty, tag_offset, 0))
                tag_ptr = llvm.BuildInBoundsGEP2(builder, i8_ty, new_p0, idx_arr, 1, b"sret.tag.ptr")
                if dl:
                    llvm.SetDebugLoc(tag_ptr, dl)
            tag_val = llvm.BuildLoad2(builder, i16_ty, tag_ptr, b"sret.tag")
            llvm.SetAlignment(tag_val, load_align)
            if dl:
                llvm.SetDebugLoc(tag_val, dl)
        new_ret = llvm.BuildRet(builder, tag_val)
        if dl:
            llvm.SetDebugLoc(new_ret, dl)
        llvm.EraseInst(ret_inst)

    if llvm.FirstUse(fn):
        raise PassError(f"old sret function still has remaining uses: {raw_name!r}")
    llvm.GlobalClearMetadata(fn)
    llvm.DeleteFunction(fn)
    return new_fn, needs_load, calls_rewritten, loads_replaced


def _verify_rewritten_abi(
    llvm: LlvmApi,
    rewritten: Sequence[tuple[Any, bool]],
    *,
    i16_ty: Any,
    sret_kind: int,
    zeroext_kind: int,
    mem_drop_fn_kinds: frozenset[int] = frozenset(),
    mem_drop_p0_kinds: frozenset[int] = frozenset(),
    td: Any = None,
    stack_arg_kinds: frozenset[int] = frozenset(),
    old_fns: Sequence[Any] = (),
) -> None:
    """Verify every rewritten callee and all of its live call sites agree on
    `fastcc`, `zeroext i16` return, no `sret` parameter attribute, no forbidden
    function/param-0 memory attribute when a fallback load was inserted, safe
    tail call markers, and zero uses left on any superseded function."""
    sret_kinds = frozenset({sret_kind})
    for old_fn in old_fns:
        if llvm.FirstUse(old_fn):
            raise PassError(f"ABI check failed: old function still has uses: {llvm.raw_name(old_fn)!r}")
    for new_fn, needs_load in rewritten:
        name = llvm.raw_name(new_fn)
        fn_ty = llvm.GlobalValueType(new_fn)
        if llvm.GetReturnType(fn_ty) != i16_ty:
            raise PassError(f"ABI check failed: rewritten callee {name!r} does not return i16")
        callee_cc = int(llvm.FunctionCallConv(new_fn))
        if callee_cc != FAST_CALL_CONV:
            raise PassError(f"ABI check failed: rewritten callee {name!r} has callconv {callee_cc}, expected {FAST_CALL_CONV}")
        if not llvm.GetEnumAttrAt(new_fn, ATTR_RETURN_INDEX, zeroext_kind):
            raise PassError(f"ABI check failed: rewritten callee {name!r} is missing zeroext return attribute")
        n_params = int(llvm.CountParams(new_fn))
        if n_params < 1:
            raise PassError(f"ABI check failed: rewritten callee {name!r} has no parameters")
        for i in range(n_params):
            if _fn_has_attr_kind(llvm, new_fn, ATTR_FIRST_ARG_INDEX + i, sret_kinds):
                raise PassError(f"ABI check failed: rewritten callee {name!r} still has sret on param {i}")
        if needs_load and mem_drop_fn_kinds and _fn_has_attr_kind(llvm, new_fn, ATTR_FUNCTION_INDEX, mem_drop_fn_kinds):
            raise PassError(f"ABI check failed: rewritten callee {name!r} still has writeonly/readnone/memory on function")
        if needs_load and mem_drop_p0_kinds and _fn_has_attr_kind(llvm, new_fn, ATTR_FIRST_ARG_INDEX, mem_drop_p0_kinds):
            raise PassError(f"ABI check failed: rewritten callee {name!r} still has writeonly/readnone on param 0")

        use_count = 0
        use = llvm.FirstUse(new_fn)
        while use:
            user = llvm.GetUser(use)
            use = llvm.NextUse(use)
            use_count += 1
            if not user or not llvm.IsACallInst(user):
                raise PassError(f"ABI check failed: rewritten callee {name!r} has non-call use")
            if llvm.CalledValue(user) != new_fn:
                raise PassError(f"ABI check failed: rewritten callee {name!r} is not the direct call target")
            n_args = int(llvm.NumArgOperands(user))
            for i in range(n_args):
                if llvm.GetOperand(user, i) == new_fn:
                    raise PassError(f"ABI check failed: rewritten callee {name!r} is passed as call argument {i}")
            called_ty = llvm.CalledFunctionType(user)
            if llvm.GetReturnType(called_ty) != i16_ty or llvm.TypeOf(user) != i16_ty:
                raise PassError(f"ABI check failed: call to {name!r} does not return i16")
            caller_cc = int(llvm.InstructionCallConv(user))
            if caller_cc != callee_cc:
                raise PassError(
                    f"ABI check failed: call to {name!r} has callconv {caller_cc}, callee has {callee_cc}"
                )
            tck = int(llvm.TailCallKind(user))
            if tck == TCK_MUSTTAIL:
                raise PassError(f"ABI check failed: call to {name!r} has musttail marker")
            if tck == TCK_TAIL and td is not None and not _can_preserve_tail_marker(
                llvm, td, user, stack_arg_kinds=stack_arg_kinds
            ):
                raise PassError(f"ABI check failed: tail call to {name!r} passes caller stack/unknown arg 0")
            if not llvm.GetCallSiteEnumAttr(user, ATTR_RETURN_INDEX, zeroext_kind):
                raise PassError(f"ABI check failed: call to {name!r} is missing zeroext return attribute")
            for i in range(n_args):
                if _call_has_attr_kind(llvm, user, ATTR_FIRST_ARG_INDEX + i, sret_kinds):
                    raise PassError(f"ABI check failed: call to {name!r} still has sret on param {i}")
            if needs_load and mem_drop_fn_kinds and _call_has_attr_kind(llvm, user, ATTR_FUNCTION_INDEX, mem_drop_fn_kinds):
                raise PassError(f"ABI check failed: call to {name!r} still has writeonly/readnone/memory on call site")
            if needs_load and mem_drop_p0_kinds and _call_has_attr_kind(llvm, user, ATTR_FIRST_ARG_INDEX, mem_drop_p0_kinds):
                raise PassError(f"ABI check failed: call to {name!r} still has writeonly/readnone on param 0")
        if use_count == 0:
            raise PassError(f"ABI check failed: rewritten callee {name!r} has no remaining callers")


def _verify_module(llvm: LlvmApi, mod: Any) -> None:
    msg = P()
    failed = int(llvm.VerifyModule(mod, LLVM_RETURN_STATUS_ACTION, C.byref(msg)))
    detail = ""
    if msg.value:
        detail = C.string_at(msg.value).decode("utf-8", "replace").strip()
        llvm.DisposeMessage(msg)
    if failed:
        raise PassError(f"LLVM module verification failed: {detail}" if detail else "LLVM module verification failed")


def sret_error_tag(
    libllvm: pathlib.Path,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    min_callers: int = 2,
    min_replaced: int = 2,
    allow_hot: bool = False,
) -> dict[str, Any]:
    if min_callers < 1:
        raise PassError("--min-callers must be at least 1")
    if min_replaced < 0:
        raise PassError("--min-replaced must be non-negative")

    llvm = LlvmApi(libllvm)
    ctx = llvm.ContextCreate()
    mod = P()
    td = None
    builder = None
    try:
        buf = P()
        msg = P()
        if llvm.CreateMemBuf(os.fsencode(source), C.byref(buf), C.byref(msg)):
            detail = ""
            if msg.value:
                detail = f": {C.string_at(msg.value).decode('utf-8', 'replace')}"
                llvm.DisposeMessage(msg)
            raise PassError(f"cannot read input bitcode {source}{detail}")
        try:
            if llvm.ParseBC(ctx, buf, C.byref(mod)):
                raise PassError(f"cannot parse bitcode {source}")
        finally:
            llvm.DisposeMemBuf(buf)

        dl_str = llvm.GetDL(mod)
        td = llvm.CreateTD(dl_str if dl_str else b"")
        builder = llvm.CreateBuilder(ctx)

        i8_ty = llvm.Int8Ty(ctx)
        i16_ty = llvm.Int16Ty(ctx)
        i64_ty = llvm.Int64Ty(ctx)

        sret_kind = llvm.attr_kind(b"sret")
        zeroext_kind = llvm.attr_kind(b"zeroext")
        naked_kind = llvm.attr_kind(b"naked")
        minsize_kind = llvm.attr_kind(b"minsize")
        optsize_kind = llvm.attr_kind(b"optsize")
        align_kind = llvm.attr_kind(b"align")
        deref_kind = llvm.attr_kind(b"dereferenceable")
        byval_kind = llvm.attr_kind(b"byval")
        inalloca_kind = llvm.attr_kind(b"inalloca")
        writeonly_kind = llvm.attr_kind(b"writeonly")
        memory_kind = llvm.attr_kind(b"memory")
        readnone_kind = llvm.attr_kind(b"readnone")
        if not all((sret_kind, zeroext_kind, naked_kind, minsize_kind, optsize_kind, align_kind, deref_kind, byval_kind, inalloca_kind, writeonly_kind, readnone_kind, memory_kind)):
            raise PassError("libLLVM does not recognize required LLVM attribute kinds")

        zext_attr = llvm.CreateEnumAttr(ctx, zeroext_kind, 0)
        size_kinds = (minsize_kind, optsize_kind)
        mem_drop_p0_kinds = frozenset((writeonly_kind, readnone_kind))
        mem_drop_fn_kinds = frozenset((writeonly_kind, memory_kind, readnone_kind))
        stack_arg_kinds = frozenset((byval_kind, inalloca_kind))

        # Snapshot initial functions so rewriting never revisits newly created ones.
        initial_fns: list[Any] = []
        fn = llvm.FirstFunction(mod)
        while fn:
            initial_fns.append(fn)
            fn = llvm.NextFunction(fn)

        functions_rewritten = 0
        calls_rewritten = 0
        loads_replaced = 0
        rewritten: list[tuple[Any, bool]] = []

        for fn in initial_fns:
            plan = _analyze_candidate(
                llvm,
                td,
                fn,
                i16_ty=i16_ty,
                sret_kind=sret_kind,
                naked_kind=naked_kind,
                deref_kind=deref_kind,
                size_kinds=size_kinds,
                min_callers=min_callers,
                min_replaced=min_replaced,
                allow_hot=allow_hot,
            )
            if plan is None:
                continue
            tag_offset, call_plans, ret_plans = plan
            new_fn, needs_load, c_rew, l_rep = _rewrite_function(
                llvm,
                td,
                ctx,
                mod,
                builder,
                fn,
                tag_offset=tag_offset,
                call_plans=call_plans,
                ret_plans=ret_plans,
                i8_ty=i8_ty,
                i16_ty=i16_ty,
                i64_ty=i64_ty,
                sret_kind=sret_kind,
                align_kind=align_kind,
                zext_attr=zext_attr,
                mem_drop_fn_kinds=mem_drop_fn_kinds,
                mem_drop_p0_kinds=mem_drop_p0_kinds,
                stack_arg_kinds=stack_arg_kinds,
            )
            rewritten.append((new_fn, needs_load))
            functions_rewritten += 1
            calls_rewritten += c_rew
            loads_replaced += l_rep

        if rewritten:
            _verify_rewritten_abi(
                llvm,
                rewritten,
                i16_ty=i16_ty,
                sret_kind=sret_kind,
                zeroext_kind=zeroext_kind,
                mem_drop_fn_kinds=mem_drop_fn_kinds,
                mem_drop_p0_kinds=mem_drop_p0_kinds,
                td=td,
                stack_arg_kinds=stack_arg_kinds,
            )
        _verify_module(llvm, mod)

        if llvm.WriteBC(mod, os.fsencode(output)):
            raise PassError(f"cannot write output bitcode {output}")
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
        "pass": "sret-error-tag",
        "functions_rewritten": functions_rewritten,
        "calls_rewritten": calls_rewritten,
        "loads_replaced": loads_replaced,
    }


def _json_line(summary: dict[str, Any]) -> str:
    return json.dumps(summary, sort_keys=True).replace("##[", "##\\u005b") + "\n"


def _display_rule() -> Callable[[str], str]:
    root = str(pathlib.Path(__file__).resolve().parents[2])
    if root not in sys.path:
        sys.path.insert(0, root)
    from scripts.pgso.runner import display_line

    return display_line


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Return Zig-style sret error-union i16 tags as zeroext i16.",
    )
    parser.add_argument("--libllvm", required=True, type=pathlib.Path)
    parser.add_argument("--min-callers", type=int, default=2)
    parser.add_argument("--min-replaced", type=int, default=2)
    parser.add_argument("--allow-hot", action="store_true")
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args(argv)
    if args.min_callers < 1:
        parser.error("--min-callers must be at least 1")
    if args.min_replaced < 0:
        parser.error("--min-replaced must be non-negative")
    try:
        summary = sret_error_tag(
            args.libllvm,
            args.source,
            args.output,
            min_callers=args.min_callers,
            min_replaced=args.min_replaced,
            allow_hot=args.allow_hot,
        )
    except (OSError, PassError) as error:
        display = _display_rule()
        sys.stderr.write(f"ir_sret_error: {display(str(error))}\n")
        return 1
    sys.stdout.write(_json_line(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
