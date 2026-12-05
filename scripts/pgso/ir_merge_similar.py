#!/usr/bin/env python3
"""Merge structurally identical cold (minsize) functions via parameterized thunks.

    ir_merge_similar.py --libllvm <libLLVM> [--max-k 8] [--min-insts 4] <in.bc> <out.bc>

Merges cold (`minsize`), strictly non-address-taken, local (`internal`/`private`,
non-comdat) functions that share the exact same CFG, SSA dataflow, opcodes,
types, flags, calling convention, and ABI attributes, differing only in up to
`max_k` scalar integer constants, global pointers, or direct callees of matching
signature. Address-taken functions, hot (non-`minsize`) functions, varargs,
EH personalities, `musttail` callers, and inline-asm functions are untouched.
"""

from __future__ import annotations

import argparse
import collections
import ctypes as C
import hashlib
import json
import pathlib
import sys
from typing import Any

# LLVM 22 C-API enum constants (verified against llvm-c/Core.h)
OP_RET = 1
OP_BR = 2
OP_SWITCH = 3
OP_INDIRECTBR = 4
OP_INVOKE = 5
OP_CALLBR = 67
OP_ADD, OP_SUB, OP_MUL, OP_SHL = 8, 10, 12, 20
OP_UDIV, OP_SDIV, OP_LSHR, OP_ASHR = 14, 15, 21, 22
OP_ALLOCA, OP_LOAD, OP_STORE, OP_GEP = 26, 27, 28, 29
OP_ICMP, OP_FCMP, OP_PHI, OP_CALL = 42, 43, 44, 45
OP_SHUFFLEVECTOR, OP_EXTRACTVALUE, OP_INSERTVALUE = 52, 53, 54
OP_FENCE, OP_LANDINGPAD = 55, 59

VK_FUNCTION = 5
VK_GLOBAL_ALIAS = 6
VK_GLOBAL_VAR = 8
VK_CONST_EXPR = 10
VK_CONST_INT = 18

TK_VOID = 0
TK_FUNCTION = 9
TK_STRUCT = 10

LINK_INTERNAL = 8
LINK_PRIVATE = 9
TCK_MUSTTAIL = 2
ATTR_FN_INDEX = 0xFFFFFFFF

ABI_ENUM_ATTRS = (b"inreg", b"swiftself", b"swifterror", b"zeroext", b"signext", b"nest")
ABI_TYPE_ATTRS = (b"sret", b"byval", b"inalloca", b"preallocated")
SAFE_FN_ENUM_ATTRS = (
    b"minsize",
    b"nounwind",
    b"optsize",
    b"uwtable",
    b"cold",
    b"noreturn",
    b"willreturn",
    b"nofree",
    b"nosync",
)
SAFE_FN_STR_ATTRS = (
    b"target-cpu",
    b"target-features",
    b"frame-pointer",
    b"stack-protector-buffer-size",
    b"tune-cpu",
)
STRIP_METADATA_NAMES = (
    b"dbg",
    b"prof",
    b"noalias",
    b"alias.scope",
    b"tbaa",
    b"range",
    b"nonnull",
    b"dereferenceable",
    b"align",
    b"noundef",
)


class _LlvmApi:
    def __init__(self, libllvm_path: pathlib.Path) -> None:
        lib = C.CDLL(str(libllvm_path))
        P = C.c_void_p
        U = C.c_uint
        I = C.c_int
        B = C.c_int
        SZ = C.c_size_t
        STR = C.c_char_p

        def bind(name: str, restype: Any, *argtypes: Any) -> Any:
            fn = getattr(lib, name)
            fn.restype = restype
            fn.argtypes = list(argtypes)
            return fn

        self.ContextCreate = bind("LLVMContextCreate", P)
        self.ContextDispose = bind("LLVMContextDispose", None, P)
        self.CreateMemoryBufferWithContentsOfFile = bind(
            "LLVMCreateMemoryBufferWithContentsOfFile", B, STR, C.POINTER(P), C.POINTER(STR)
        )
        self.ParseBitcodeInContext2 = bind("LLVMParseBitcodeInContext2", B, P, P, C.POINTER(P))
        self.WriteBitcodeToFile = bind("LLVMWriteBitcodeToFile", I, P, STR)
        self.DisposeMemoryBuffer = bind("LLVMDisposeMemoryBuffer", None, P)
        self.DisposeModule = bind("LLVMDisposeModule", None, P)
        self.DisposeMessage = bind("LLVMDisposeMessage", None, P)

        self.GetFirstFunction = bind("LLVMGetFirstFunction", P, P)
        self.GetNextFunction = bind("LLVMGetNextFunction", P, P)
        self.GetNamedFunction = bind("LLVMGetNamedFunction", P, P, STR)
        self.GetNamedGlobal = bind("LLVMGetNamedGlobal", P, P, STR)
        self.GetNamedGlobalAlias = (
            bind("LLVMGetNamedGlobalAlias", P, P, STR, SZ)
            if hasattr(lib, "LLVMGetNamedGlobalAlias")
            else None
        )
        self.IsDeclaration = bind("LLVMIsDeclaration", B, P)
        self.GetValueName2 = bind("LLVMGetValueName2", STR, P, C.POINTER(SZ))
        self.GetLinkage = bind("LLVMGetLinkage", U, P)
        self.SetLinkage = bind("LLVMSetLinkage", None, P, U)
        self.GetComdat = bind("LLVMGetComdat", P, P)
        self.GetFunctionCallConv = bind("LLVMGetFunctionCallConv", U, P)
        self.SetFunctionCallConv = bind("LLVMSetFunctionCallConv", None, P, U)
        self.GlobalGetValueType = bind("LLVMGlobalGetValueType", P, P)
        self.FunctionType = bind("LLVMFunctionType", P, P, C.POINTER(P), U, B)
        self.GetReturnType = bind("LLVMGetReturnType", P, P)
        self.GetParamTypes = bind("LLVMGetParamTypes", None, P, C.POINTER(P))
        self.IsFunctionVarArg = bind("LLVMIsFunctionVarArg", B, P)
        self.HasPersonalityFn = bind("LLVMHasPersonalityFn", B, P)
        self.CountParams = bind("LLVMCountParams", U, P)
        self.GetParam = bind("LLVMGetParam", P, P, U)
        self.AddFunction = bind("LLVMAddFunction", P, P, STR, P)
        self.DeleteFunction = bind("LLVMDeleteFunction", None, P)
        self.ReplaceAllUsesWith = bind("LLVMReplaceAllUsesWith", None, P, P)
        self.SetSubprogram = bind("LLVMSetSubprogram", None, P, P)

        self.GetEnumAttributeKindForName = bind("LLVMGetEnumAttributeKindForName", U, STR, SZ)
        self.GetEnumAttributeAtIndex = bind("LLVMGetEnumAttributeAtIndex", P, P, U, U)
        self.CreateEnumAttribute = bind("LLVMCreateEnumAttribute", P, P, U, C.c_ulonglong)
        self.CreateTypeAttribute = bind("LLVMCreateTypeAttribute", P, P, U, P)
        self.CreateStringAttribute = bind("LLVMCreateStringAttribute", P, P, STR, U, STR, U)
        self.GetAttributeCountAtIndex = bind("LLVMGetAttributeCountAtIndex", U, P, U)
        self.GetAttributesAtIndex = bind("LLVMGetAttributesAtIndex", None, P, U, C.POINTER(P))
        self.AddAttributeAtIndex = bind("LLVMAddAttributeAtIndex", None, P, U, P)
        self.IsEnumAttribute = bind("LLVMIsEnumAttribute", B, P)
        self.IsTypeAttribute = bind("LLVMIsTypeAttribute", B, P)
        self.IsStringAttribute = bind("LLVMIsStringAttribute", B, P)
        self.GetEnumAttributeKind = bind("LLVMGetEnumAttributeKind", U, P)
        self.GetEnumAttributeValue = bind("LLVMGetEnumAttributeValue", C.c_ulonglong, P)
        self.GetTypeAttributeValue = bind("LLVMGetTypeAttributeValue", P, P)
        self.GetStringAttributeKind = bind("LLVMGetStringAttributeKind", STR, P, C.POINTER(U))
        self.GetStringAttributeValue = bind("LLVMGetStringAttributeValue", STR, P, C.POINTER(U))

        self.GetFirstUse = bind("LLVMGetFirstUse", P, P)
        self.GetNextUse = bind("LLVMGetNextUse", P, P)
        self.GetUser = bind("LLVMGetUser", P, P)

        self.GetFirstBasicBlock = bind("LLVMGetFirstBasicBlock", P, P)
        self.GetNextBasicBlock = bind("LLVMGetNextBasicBlock", P, P)
        self.GetBasicBlockParent = bind("LLVMGetBasicBlockParent", P, P)
        self.GetInstructionParent = bind("LLVMGetInstructionParent", P, P)
        self.AppendBasicBlockInContext = bind("LLVMAppendBasicBlockInContext", P, P, P, STR)
        self.RemoveBasicBlockFromParent = bind("LLVMRemoveBasicBlockFromParent", None, P)
        self.AppendExistingBasicBlock = bind("LLVMAppendExistingBasicBlock", None, P, P)
        self.DeleteBasicBlock = bind("LLVMDeleteBasicBlock", None, P)

        self.GetFirstInstruction = bind("LLVMGetFirstInstruction", P, P)
        self.GetNextInstruction = bind("LLVMGetNextInstruction", P, P)
        self.GetLastInstruction = bind("LLVMGetLastInstruction", P, P)
        self.GetPreviousInstruction = bind("LLVMGetPreviousInstruction", P, P)
        self.InstructionEraseFromParent = bind("LLVMInstructionEraseFromParent", None, P)
        self.GetInstructionOpcode = bind("LLVMGetInstructionOpcode", U, P)
        self.GetNumOperands = bind("LLVMGetNumOperands", I, P)
        self.GetOperand = bind("LLVMGetOperand", P, P, U)
        self.SetOperand = bind("LLVMSetOperand", None, P, U, P)
        self.GetValueKind = bind("LLVMGetValueKind", U, P)
        self.TypeOf = bind("LLVMTypeOf", P, P)
        self.GetTypeKind = bind("LLVMGetTypeKind", U, P)
        self.GetIntTypeWidth = bind("LLVMGetIntTypeWidth", U, P)
        self.GetICmpPredicate = bind("LLVMGetICmpPredicate", U, P)
        self.GetFCmpPredicate = bind("LLVMGetFCmpPredicate", U, P)
        self.GetAlignment = bind("LLVMGetAlignment", U, P)
        self.GetVolatile = bind("LLVMGetVolatile", B, P)
        self.GetOrdering = bind("LLVMGetOrdering", U, P)
        self.IsInBounds = bind("LLVMIsInBounds", B, P)
        self.GetGEPSourceElementType = bind("LLVMGetGEPSourceElementType", P, P)
        self.GetAllocatedType = bind("LLVMGetAllocatedType", P, P)
        self.GetNumIndices = bind("LLVMGetNumIndices", U, P)
        self.GetIndices = bind("LLVMGetIndices", C.POINTER(U), P)
        self.GetCalledValue = bind("LLVMGetCalledValue", P, P)
        self.GetCalledFunctionType = bind("LLVMGetCalledFunctionType", P, P)
        self.GetInstructionCallConv = bind("LLVMGetInstructionCallConv", U, P)
        self.SetInstructionCallConv = bind("LLVMSetInstructionCallConv", None, P, U)
        self.SetTailCall = bind("LLVMSetTailCall", None, P, B)
        self.GetTailCallKind = bind("LLVMGetTailCallKind", U, P)
        self.IsAInstruction = bind("LLVMIsAInstruction", P, P)
        self.IsAInlineAsm = bind("LLVMIsAInlineAsm", P, P)
        self.IsAIntrinsicInst = bind("LLVMIsAIntrinsicInst", P, P)
        self.CountIncoming = bind("LLVMCountIncoming", U, P)
        self.GetIncomingBlock = bind("LLVMGetIncomingBlock", P, P, U)
        self.GetIncomingValue = bind("LLVMGetIncomingValue", P, P, U)
        self.PrintTypeToString = bind("LLVMPrintTypeToString", P, P)
        self.GetNUW = bind("LLVMGetNUW", B, P)
        self.GetNSW = bind("LLVMGetNSW", B, P)
        self.GetExact = bind("LLVMGetExact", B, P)
        self.GetNumMaskElements = bind("LLVMGetNumMaskElements", U, P)
        self.GetMaskValue = bind("LLVMGetMaskValue", I, P, U)
        self.GetMDKindIDInContext = bind("LLVMGetMDKindIDInContext", U, P, STR, U)
        self.SetMetadata = bind("LLVMSetMetadata", None, P, U, P)
        self.InstructionSetDebugLoc = bind("LLVMInstructionSetDebugLoc", None, P, P)
        self.GetUndef = bind("LLVMGetUndef", P, P)
        self.CreateBuilderInContext = bind("LLVMCreateBuilderInContext", P, P)
        self.DisposeBuilder = bind("LLVMDisposeBuilder", None, P)
        self.PositionBuilderAtEnd = bind("LLVMPositionBuilderAtEnd", None, P, P)
        self.BuildCall2 = bind("LLVMBuildCall2", P, P, P, P, C.POINTER(P), U, STR)
        self.BuildRet = bind("LLVMBuildRet", P, P, P)
        self.BuildRetVoid = bind("LLVMBuildRetVoid", P, P)
        self.AddCallSiteAttribute = bind("LLVMAddCallSiteAttribute", None, P, U, P)
        self.GetCallSiteAttributeCount = bind("LLVMGetCallSiteAttributeCount", U, P, U)
        self.GetCallSiteAttributes = bind("LLVMGetCallSiteAttributes", None, P, U, C.POINTER(P))
        self.GetNumOperandBundles = (
            bind("LLVMGetNumOperandBundles", U, P)
            if hasattr(lib, "LLVMGetNumOperandBundles")
            else None
        )


def merge_similar_cold(
    libllvm_path: pathlib.Path,
    input_bc: pathlib.Path,
    output_bc: pathlib.Path,
    *,
    max_k: int = 8,
    min_insts: int = 4,
) -> dict[str, int | str]:
    api = _LlvmApi(libllvm_path)
    ctx = api.ContextCreate()
    mod = C.c_void_p()
    builder = None
    try:
        buf = C.c_void_p()
        err = C.c_char_p()
        if api.CreateMemoryBufferWithContentsOfFile(str(input_bc).encode(), C.byref(buf), C.byref(err)) != 0:
            msg = err.value.decode("utf-8", "replace") if err.value else "failed to read bitcode"
            if err.value:
                api.DisposeMessage(err)
            raise RuntimeError(f"cannot read {input_bc}: {msg}")
        rc = api.ParseBitcodeInContext2(ctx, buf, C.byref(mod))
        api.DisposeMemoryBuffer(buf)
        if rc != 0:
            raise RuntimeError(f"cannot parse bitcode: {input_bc}")

        minsize_kind = api.GetEnumAttributeKindForName(b"minsize", 7)
        immarg_kind = api.GetEnumAttributeKindForName(b"immarg", 6)
        noreturn_kind = api.GetEnumAttributeKindForName(b"noreturn", 8)
        align_kind = api.GetEnumAttributeKindForName(b"align", 5)

        abi_enum_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in ABI_ENUM_ATTRS}
        abi_type_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in ABI_TYPE_ATTRS}
        safe_fn_enum_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in SAFE_FN_ENUM_ATTRS}
        strip_md_kinds = [api.GetMDKindIDInContext(ctx, m, len(m)) for m in STRIP_METADATA_NAMES]

        type_str_cache: dict[int, str] = {}
        intr_immarg_cache: dict[int, set[int]] = {}

        def type_str(ty: Any) -> str:
            key = int(ty)
            cached = type_str_cache.get(key)
            if cached is not None:
                return cached
            ptr = api.PrintTypeToString(ty)
            text = C.cast(ptr, C.c_char_p).value.decode("utf-8", "replace")
            api.DisposeMessage(ptr)
            type_str_cache[key] = text
            return text

        def value_name(val: Any) -> str:
            ln = C.c_size_t()
            raw = api.GetValueName2(val, C.byref(ln))
            return raw[: ln.value].decode("utf-8", "replace") if raw else ""

        def abi_attrs_at(fn: Any, idx: int) -> tuple[tuple[str, int, int], ...]:
            cnt = api.GetAttributeCountAtIndex(fn, idx)
            if cnt == 0:
                return ()
            arr = (C.c_void_p * cnt)()
            api.GetAttributesAtIndex(fn, idx, arr)
            out: list[tuple[str, int, int]] = []
            has_sret_or_byval = False
            align_val: int | None = None
            for attr in arr:
                if api.IsEnumAttribute(attr):
                    k = int(api.GetEnumAttributeKind(attr))
                    if k in abi_enum_kinds:
                        out.append(("e", k, int(api.GetEnumAttributeValue(attr))))
                    elif k == align_kind:
                        align_val = int(api.GetEnumAttributeValue(attr))
                elif api.IsTypeAttribute(attr):
                    k = int(api.GetEnumAttributeKind(attr))
                    if k in abi_type_kinds:
                        has_sret_or_byval = True
                        out.append(("t", k, int(api.GetTypeAttributeValue(attr))))
            if has_sret_or_byval and align_val is not None:
                out.append(("e", int(align_kind), align_val))
            out.sort()
            return tuple(out)

        def callsite_abi_attrs(call_inst: Any, n_args: int) -> tuple[tuple[int, tuple[tuple[str, int, int], ...]], ...]:
            out: list[tuple[int, tuple[tuple[str, int, int], ...]]] = []
            for idx in (0, ATTR_FN_INDEX, *range(1, n_args + 1)):
                cnt = api.GetCallSiteAttributeCount(call_inst, idx)
                if cnt == 0:
                    continue
                arr = (C.c_void_p * cnt)()
                api.GetCallSiteAttributes(call_inst, idx, arr)
                sub: list[tuple[str, int, int]] = []
                for attr in arr:
                    if api.IsEnumAttribute(attr):
                        k = int(api.GetEnumAttributeKind(attr))
                        if k in abi_enum_kinds or k == noreturn_kind:
                            sub.append(("e", k, int(api.GetEnumAttributeValue(attr))))
                    elif api.IsTypeAttribute(attr):
                        k = int(api.GetEnumAttributeKind(attr))
                        if k in abi_type_kinds:
                            sub.append(("t", k, int(api.GetTypeAttributeValue(attr))))
                if sub:
                    sub.sort()
                    out.append((idx, tuple(sub)))
            return tuple(out)

        def safe_fn_attrs(fn: Any) -> set[tuple[Any, ...]]:
            cnt = api.GetAttributeCountAtIndex(fn, ATTR_FN_INDEX)
            if cnt == 0:
                return set()
            arr = (C.c_void_p * cnt)()
            api.GetAttributesAtIndex(fn, ATTR_FN_INDEX, arr)
            out: set[tuple[Any, ...]] = set()
            for attr in arr:
                if api.IsEnumAttribute(attr):
                    k = int(api.GetEnumAttributeKind(attr))
                    if k in safe_fn_enum_kinds:
                        out.add(("e", k, int(api.GetEnumAttributeValue(attr))))
                elif api.IsStringAttribute(attr):
                    kl = C.c_uint()
                    vl = C.c_uint()
                    kp = api.GetStringAttributeKind(attr, C.byref(kl))
                    vp = api.GetStringAttributeValue(attr, C.byref(vl))
                    ks = kp[: kl.value] if kp else b""
                    vs = vp[: vl.value] if vp else b""
                    if ks in SAFE_FN_STR_ATTRS:
                        out.add(("s", ks, vs))
            return out

        def is_immarg(callee_fn: Any, arg_idx: int) -> bool:
            key = int(callee_fn)
            cached = intr_immarg_cache.get(key)
            if cached is None:
                imm: set[int] = set()
                for pi in range(api.CountParams(callee_fn)):
                    if api.GetEnumAttributeAtIndex(callee_fn, pi + 1, immarg_kind):
                        imm.add(pi)
                intr_immarg_cache[key] = imm
                cached = imm
            return arg_idx in cached

        def symbol_exists(name_bytes: bytes) -> bool:
            if api.GetNamedFunction(mod, name_bytes) or api.GetNamedGlobal(mod, name_bytes):
                return True
            if api.GetNamedGlobalAlias is not None and api.GetNamedGlobalAlias(mod, name_bytes, len(name_bytes)):
                return True
            return False

        # Collect cold (minsize), local (internal/private, non-comdat), strictly non-address-taken functions.
        candidates: list[tuple[str, Any, bool]] = []
        skipped_addr_taken = 0
        skipped_linkage_or_comdat = 0
        fn = api.GetFirstFunction(mod)
        while fn:
            if not api.IsDeclaration(fn) and api.GetEnumAttributeAtIndex(fn, ATTR_FN_INDEX, minsize_kind):
                linkage = api.GetLinkage(fn)
                has_comdat = bool(api.GetComdat(fn))
                if linkage not in (LINK_INTERNAL, LINK_PRIVATE) or has_comdat:
                    skipped_linkage_or_comdat += 1
                else:
                    addr_taken = False
                    called_by_hot = False
                    use = api.GetFirstUse(fn)
                    while use:
                        user = api.GetUser(use)
                        if not api.IsAInstruction(user):
                            addr_taken = True
                            break
                        op = api.GetInstructionOpcode(user)
                        if op != OP_CALL or api.GetCalledValue(user) != fn:
                            addr_taken = True
                            break
                        nops = api.GetNumOperands(user)
                        if sum(1 for oi in range(nops) if api.GetOperand(user, oi) == fn) != 1:
                            addr_taken = True
                            break
                        caller_bb = api.GetInstructionParent(user)
                        caller_fn = api.GetBasicBlockParent(caller_bb)
                        if not api.GetEnumAttributeAtIndex(caller_fn, ATTR_FN_INDEX, minsize_kind):
                            called_by_hot = True
                        use = api.GetNextUse(use)
                    if addr_taken:
                        skipped_addr_taken += 1
                    else:
                        candidates.append((value_name(fn), fn, called_by_hot))
            fn = api.GetNextFunction(fn)

        # Sort deterministically by function name so grouping and output IR are bit-reproducible.
        candidates.sort(key=lambda item: item[0])

        def canonicalize(target_fn: Any) -> tuple[bytes, list[tuple[str, Any, Any, Any, int]], int, bool, int] | None:
            fty = api.GlobalGetValueType(target_fn)
            if api.IsFunctionVarArg(fty) or api.HasPersonalityFn(target_fn):
                return None
            n_params = int(api.CountParams(target_fn))
            ret_ty = api.GetReturnType(fty)
            ptys = (C.c_void_p * n_params)() if n_params else None
            if n_params:
                api.GetParamTypes(fty, ptys)
            cc = int(api.GetFunctionCallConv(target_fn))
            sig = [f"cc={cc}", f"ret={type_str(ret_ty)}{abi_attrs_at(target_fn, 0)}"]
            val_ids: dict[int, str] = {}
            for pi in range(n_params):
                val_ids[int(api.GetParam(target_fn, pi))] = f"P{pi}"
                sig.append(f"p{pi}={type_str(ptys[pi])}{abi_attrs_at(target_fn, pi + 1)}")

            bb_ids: dict[int, str] = {}
            bbs: list[Any] = []
            bb = api.GetFirstBasicBlock(target_fn)
            while bb:
                bb_ids[int(bb)] = f"B{len(bbs)}"
                bbs.append(bb)
                bb = api.GetNextBasicBlock(bb)
            if not bbs:
                return None

            # Pre-pass: assign deterministic IDs to all value-producing instructions across all blocks.
            vid = 0
            inst_count = 0
            for bb in bbs:
                inst = api.GetFirstInstruction(bb)
                while inst:
                    inst_count += 1
                    if api.GetTypeKind(api.TypeOf(inst)) != TK_VOID:
                        val_ids[int(inst)] = f"V{vid}"
                        vid += 1
                    inst = api.GetNextInstruction(inst)
            if inst_count < min_insts:
                return None

            skel: list[str] = ["|".join(sig)]
            slots: list[tuple[str, Any, Any, Any, int]] = []
            has_returnaddress = False

            for bi, bb in enumerate(bbs):
                skel.append(f"B{bi}:")
                inst = api.GetFirstInstruction(bb)
                while inst:
                    op = int(api.GetInstructionOpcode(inst))
                    if op in (OP_INDIRECTBR, OP_CALLBR, OP_LANDINGPAD, OP_INVOKE):
                        return None
                    ity = api.TypeOf(inst)
                    toks = [f"{op}:{type_str(ity)}"]
                    if op == OP_ICMP:
                        toks.append(f"p{api.GetICmpPredicate(inst)}")
                    elif op == OP_FCMP:
                        toks.append(f"p{api.GetFCmpPredicate(inst)}")
                    elif op in (OP_LOAD, OP_STORE):
                        toks.append(f"a{api.GetAlignment(inst)}")
                        if api.GetVolatile(inst):
                            toks.append("v")
                        ordv = api.GetOrdering(inst)
                        if ordv:
                            toks.append(f"o{ordv}")
                    elif op == OP_ALLOCA:
                        toks.append(type_str(api.GetAllocatedType(inst)))
                        toks.append(f"a{api.GetAlignment(inst)}")
                    elif op == OP_GEP:
                        toks.append(f"g{type_str(api.GetGEPSourceElementType(inst))}")
                        if api.IsInBounds(inst):
                            toks.append("ib")
                    elif op in (OP_EXTRACTVALUE, OP_INSERTVALUE):
                        ni = int(api.GetNumIndices(inst))
                        idxs = api.GetIndices(inst)
                        toks.append("i" + ",".join(str(idxs[k]) for k in range(ni)))
                    elif op == OP_SHUFFLEVECTOR:
                        nm = int(api.GetNumMaskElements(inst))
                        toks.append("m" + ",".join(str(api.GetMaskValue(inst, k)) for k in range(nm)))
                    elif op in (OP_ADD, OP_SUB, OP_MUL, OP_SHL):
                        toks.append(f"f{api.GetNUW(inst)}{api.GetNSW(inst)}")
                    elif op in (OP_UDIV, OP_SDIV, OP_LSHR, OP_ASHR):
                        if api.GetExact(inst):
                            toks.append("ex")

                    callee_oi = -1
                    is_intr = False
                    callee_fn = None
                    if op == OP_CALL:
                        if api.GetTailCallKind(inst) == TCK_MUSTTAIL:
                            return None
                        cv = api.GetCalledValue(inst)
                        if api.IsAInlineAsm(cv):
                            return None
                        if api.GetNumOperandBundles is not None and api.GetNumOperandBundles(inst) > 0:
                            if not (api.IsAIntrinsicInst(inst) and value_name(cv) == "llvm.assume"):
                                return None
                        cfty = api.GetCalledFunctionType(inst)
                        n_cargs = int(api.GetNumOperands(inst)) - 1
                        toks.append(f"cc{api.GetInstructionCallConv(inst)}")
                        toks.append(type_str(cfty))
                        toks.append(f"ca{callsite_abi_attrs(inst, n_cargs)}")
                        if api.IsAIntrinsicInst(inst):
                            is_intr = True
                            callee_fn = cv
                            iname = value_name(cv)
                            if iname == "llvm.returnaddress":
                                has_returnaddress = True
                            toks.append("intr:" + iname)
                        else:
                            nops = int(api.GetNumOperands(inst))
                            for oi in range(nops - 1, -1, -1):
                                if api.GetOperand(inst, oi) == cv:
                                    callee_oi = oi
                                    break

                    if op == OP_PHI:
                        ninc = int(api.CountIncoming(inst))
                        pks: list[str] = []
                        for k in range(ninc):
                            ib = api.GetIncomingBlock(inst, k)
                            iv = api.GetIncomingValue(inst, k)
                            ib_id = bb_ids[int(ib)]
                            iv_id = val_ids.get(int(iv))
                            if iv_id is not None:
                                pks.append(f"{ib_id}:{iv_id}")
                            else:
                                vk = int(api.GetValueKind(iv))
                                vty = api.TypeOf(iv)
                                if vk == VK_CONST_INT and api.GetIntTypeWidth(vty) <= 64:
                                    slots.append(("int", vty, iv, inst, k))
                                    pks.append(f"{ib_id}:$I({type_str(vty)})")
                                elif vk in (VK_GLOBAL_VAR, VK_GLOBAL_ALIAS, VK_CONST_EXPR, VK_FUNCTION):
                                    slots.append(("global", vty, iv, inst, k))
                                    pks.append(f"{ib_id}:$G")
                                else:
                                    pks.append(f"{ib_id}:K({vk},{int(iv)})")
                        toks.append("phi(" + ",".join(pks) + ")")
                    else:
                        nops = int(api.GetNumOperands(inst))
                        oks: list[str] = []
                        for oi in range(nops):
                            ov = api.GetOperand(inst, oi)
                            if oi == callee_oi:
                                vk = int(api.GetValueKind(ov))
                                if vk == VK_FUNCTION:
                                    slots.append(("callee", api.TypeOf(ov), ov, inst, oi))
                                    oks.append("$CAL")
                                elif int(ov) in val_ids:
                                    oks.append(val_ids[int(ov)])
                                else:
                                    oks.append(f"C({int(ov)})")
                                continue
                            ov_id = val_ids.get(int(ov))
                            if ov_id is not None:
                                oks.append(ov_id)
                                continue
                            ob_id = bb_ids.get(int(ov))
                            if ob_id is not None:
                                oks.append(ob_id)
                                continue
                            vk = int(api.GetValueKind(ov))
                            vty = api.TypeOf(ov)
                            imm_locked = (
                                (
                                    is_intr
                                    and (
                                        oi >= nops - 1
                                        or is_immarg(callee_fn, oi)
                                        or value_name(callee_fn).startswith("llvm.assume")
                                    )
                                )
                                or op in (OP_SWITCH, OP_ALLOCA, OP_EXTRACTVALUE, OP_INSERTVALUE, OP_SHUFFLEVECTOR, OP_FENCE)
                                or (op == OP_GEP and oi > 0 and api.GetTypeKind(api.GetGEPSourceElementType(inst)) == TK_STRUCT)
                            )
                            if not imm_locked and vk == VK_CONST_INT and api.GetIntTypeWidth(vty) <= 64:
                                slots.append(("int", vty, ov, inst, oi))
                                oks.append(f"$I({type_str(vty)})")
                            elif not imm_locked and vk in (VK_GLOBAL_VAR, VK_GLOBAL_ALIAS, VK_CONST_EXPR, VK_FUNCTION):
                                slots.append(("global", vty, ov, inst, oi))
                                oks.append("$G")
                            else:
                                oks.append(f"K({vk},{int(ov)})")
                        toks.append("o(" + ",".join(oks) + ")")
                    skel.append(" ".join(toks))
                    inst = api.GetNextInstruction(inst)

            digest = hashlib.blake2b("\n".join(skel).encode(), digest_size=16).digest()
            return digest, slots, inst_count, has_returnaddress, n_params

        groups_map: dict[bytes, list[tuple[str, Any, bool, list[tuple[str, Any, Any, Any, int]], int, bool, int]]] = (
            collections.defaultdict(list)
        )
        for name, target_fn, called_by_hot in candidates:
            res = canonicalize(target_fn)
            if res is not None:
                digest, slots, inst_count, has_ra, n_params = res
                groups_map[digest].append((name, target_fn, called_by_hot, slots, inst_count, has_ra, n_params))

        ordered_groups = sorted(
            (members for members in groups_map.values() if len(members) >= 2),
            key=lambda members: members[0][0],
        )

        builder = api.CreateBuilderInContext(ctx)

        def clear_function_body(target_fn: Any) -> None:
            bbs: list[Any] = []
            bb = api.GetFirstBasicBlock(target_fn)
            while bb:
                bbs.append(bb)
                inst = api.GetFirstInstruction(bb)
                while inst:
                    ity = api.TypeOf(inst)
                    if api.GetTypeKind(ity) != TK_VOID:
                        api.ReplaceAllUsesWith(inst, api.GetUndef(ity))
                    inst = api.GetNextInstruction(inst)
                bb = api.GetNextBasicBlock(bb)
            for bb in bbs:
                inst = api.GetLastInstruction(bb)
                while inst:
                    prev = api.GetPreviousInstruction(inst)
                    api.InstructionEraseFromParent(inst)
                    inst = prev
            for bb in bbs:
                api.DeleteBasicBlock(bb)

        def copy_abi_attrs_to_fn(src_fn: Any, dst_fn: Any, n_orig: int) -> None:
            for idx in (0, *range(1, n_orig + 1)):
                for kind_tag, k, val in abi_attrs_at(src_fn, idx):
                    if kind_tag == "e":
                        api.AddAttributeAtIndex(dst_fn, idx, api.CreateEnumAttribute(ctx, k, val))
                    else:
                        api.AddAttributeAtIndex(dst_fn, idx, api.CreateTypeAttribute(ctx, k, C.c_void_p(val)))

        def copy_abi_attrs_to_call(src_fn: Any, call_inst: Any, n_orig: int) -> None:
            for idx in (0, *range(1, n_orig + 1)):
                for kind_tag, k, val in abi_attrs_at(src_fn, idx):
                    if kind_tag == "e":
                        api.AddCallSiteAttribute(call_inst, idx, api.CreateEnumAttribute(ctx, k, val))
                    else:
                        api.AddCallSiteAttribute(call_inst, idx, api.CreateTypeAttribute(ctx, k, C.c_void_p(val)))

        def apply_fn_attrs(dst_fn: Any, attrs: set[tuple[Any, ...]]) -> None:
            for item in sorted(attrs):
                if item[0] == "e":
                    api.AddAttributeAtIndex(dst_fn, ATTR_FN_INDEX, api.CreateEnumAttribute(ctx, item[1], item[2]))
                else:
                    api.AddAttributeAtIndex(
                        dst_fn,
                        ATTR_FN_INDEX,
                        api.CreateStringAttribute(ctx, item[1], len(item[1]), item[2], len(item[2])),
                    )

        merged_groups = 0
        merged_fns = 0
        k0_rauw_fns = 0
        skipped_unprofitable = 0
        skipped_k_cap = 0
        skipped_returnaddress = 0
        group_id = 0
        rauw_map: dict[int, Any] = {}
        deferred_delete: list[Any] = []

        def resolve_val(val: Any) -> Any:
            seen: set[int] = set()
            cur = val
            while int(cur) in rauw_map and int(cur) not in seen:
                seen.add(int(cur))
                cur = rauw_map[int(cur)]
            return cur

        for members in ordered_groups:
            if any(int(m[1]) in rauw_map for m in members):
                continue
            _, rep_fn, _, rep_slots, inst_count, has_returnaddress, n_orig = members[0]
            n_slots = len(rep_slots)

            diff_map: dict[tuple[int, tuple[int, ...]], int] = {}
            diff_params: list[tuple[Any, tuple[Any, ...], list[int]]] = []
            for si in range(n_slots):
                resolved = tuple(resolve_val(m[3][si][2]) for m in members)
                val_ids_tuple = tuple(int(v) for v in resolved)
                if len(set(val_ids_tuple)) > 1:
                    vty = rep_slots[si][1]
                    key = (int(vty), val_ids_tuple)
                    if key not in diff_map:
                        diff_map[key] = len(diff_params)
                        diff_params.append((vty, resolved, [si]))
                    else:
                        diff_params[diff_map[key]][2].append(si)

            k = len(diff_params)
            if k > max_k:
                skipped_k_cap += 1
                continue
            if has_returnaddress and n_orig + k > 8:
                skipped_returnaddress += 1
                continue

            # For k == 0, never RAUW a cold function directly called by a hot (non-minsize) function,
            # so hot functions remain bit-for-bit unchanged in IR and machine code.
            if k == 0 and any(m[2] for m in members):
                cold_only_members = [m for m in members if not m[2]]
                if len(cold_only_members) < 2:
                    continue
                members = cold_only_members
                _, rep_fn, _, rep_slots, inst_count, has_returnaddress, n_orig = members[0]

            n_mem = len(members)
            if k > 0 and (n_mem - 1) * inst_count <= n_mem * (3 + 2 * k):
                skipped_unprofitable += 1
                continue

            fty = api.GlobalGetValueType(rep_fn)
            ret_ty = api.GetReturnType(fty)
            orig_ptys = (C.c_void_p * n_orig)() if n_orig else []
            if n_orig:
                api.GetParamTypes(fty, orig_ptys)
            all_ptys = [orig_ptys[i] for i in range(n_orig)] + [dp[0] for dp in diff_params]
            pty_arr = (C.c_void_p * len(all_ptys))(*all_ptys) if all_ptys else None
            new_fty = api.FunctionType(ret_ty, pty_arr, len(all_ptys), 0)

            while True:
                mname = f"_pgso.merged.{group_id}".encode()
                group_id += 1
                if not symbol_exists(mname):
                    break

            cc = int(api.GetFunctionCallConv(rep_fn))
            merged_fn = api.AddFunction(mod, mname, new_fty)
            api.SetLinkage(merged_fn, LINK_INTERNAL)
            api.SetFunctionCallConv(merged_fn, cc)

            common_attrs = safe_fn_attrs(members[0][1])
            for m in members[1:]:
                common_attrs &= safe_fn_attrs(m[1])
            common_attrs.add(("e", int(minsize_kind), 0))
            apply_fn_attrs(merged_fn, common_attrs)
            copy_abi_attrs_to_fn(rep_fn, merged_fn, n_orig)

            for pi in range(n_orig):
                api.ReplaceAllUsesWith(api.GetParam(rep_fn, pi), api.GetParam(merged_fn, pi))

            for p_off, (_, _, slot_indices) in enumerate(diff_params):
                new_param = api.GetParam(merged_fn, n_orig + p_off)
                for si in slot_indices:
                    _, _, _, inst_ptr, op_idx = rep_slots[si]
                    api.SetOperand(inst_ptr, op_idx, new_param)

            rep_bbs: list[Any] = []
            bb = api.GetFirstBasicBlock(rep_fn)
            while bb:
                rep_bbs.append(bb)
                inst = api.GetFirstInstruction(bb)
                while inst:
                    api.InstructionSetDebugLoc(inst, None)
                    for mdk in strip_md_kinds:
                        api.SetMetadata(inst, mdk, None)
                    inst = api.GetNextInstruction(inst)
                bb = api.GetNextBasicBlock(bb)

            for bb in rep_bbs:
                api.RemoveBasicBlockFromParent(bb)
                api.AppendExistingBasicBlock(merged_fn, bb)

            for mi, (_, mf, _, _, _, _, _) in enumerate(members):
                if mi > 0:
                    clear_function_body(mf)
                api.SetSubprogram(mf, None)
                if k == 0:
                    api.ReplaceAllUsesWith(mf, merged_fn)
                    rauw_map[int(mf)] = merged_fn
                    deferred_delete.append(mf)
                    k0_rauw_fns += 1
                else:
                    entry = api.AppendBasicBlockInContext(ctx, mf, b"entry")
                    api.PositionBuilderAtEnd(builder, entry)
                    call_args = [api.GetParam(mf, pi) for pi in range(n_orig)] + [
                        resolve_val(dp[1][mi]) for dp in diff_params
                    ]
                    carg_arr = (C.c_void_p * len(call_args))(*call_args) if call_args else None
                    call_inst = api.BuildCall2(builder, new_fty, merged_fn, carg_arr, len(call_args), b"")
                    api.SetInstructionCallConv(call_inst, cc)
                    api.SetTailCall(call_inst, 1)
                    copy_abi_attrs_to_call(mf, call_inst, n_orig)
                    if api.GetTypeKind(ret_ty) == TK_VOID:
                        api.BuildRetVoid(builder)
                    else:
                        api.BuildRet(builder, call_inst)

            merged_groups += 1
            merged_fns += n_mem

        for mf in deferred_delete:
            api.DeleteFunction(mf)

        if api.WriteBitcodeToFile(mod, str(output_bc).encode()) != 0:
            raise RuntimeError(f"failed to write bitcode: {output_bc}")

        return {
            "pass": "merge-similar-cold",
            "max_k": max_k,
            "merged_groups": merged_groups,
            "merged_fns": merged_fns,
            "k0_rauw_fns": k0_rauw_fns,
            "skipped_addr_taken": skipped_addr_taken,
            "skipped_linkage_or_comdat": skipped_linkage_or_comdat,
            "skipped_unprofitable": skipped_unprofitable,
            "skipped_k_cap": skipped_k_cap,
            "skipped_returnaddress": skipped_returnaddress,
        }
    finally:
        if builder is not None:
            api.DisposeBuilder(builder)
        if mod:
            api.DisposeModule(mod)
        api.ContextDispose(ctx)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Merge structurally identical cold LLVM IR functions.")
    parser.add_argument("--libllvm", required=True, type=pathlib.Path)
    parser.add_argument("--max-k", type=int, default=8)
    parser.add_argument("--min-insts", type=int, default=4)
    parser.add_argument("input_bc", type=pathlib.Path)
    parser.add_argument("output_bc", type=pathlib.Path)
    args = parser.parse_args(argv)
    summary = merge_similar_cold(
        args.libllvm,
        args.input_bc,
        args.output_bc,
        max_k=args.max_k,
        min_insts=args.min_insts,
    )
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
