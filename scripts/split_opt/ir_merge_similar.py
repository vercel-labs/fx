#!/usr/bin/env python3
"""Merge structurally identical cold (minsize) functions via parameterized thunks.

    ir_merge_similar.py --libllvm <libLLVM> [--max-k 32] [--min-insts 3] <in.bc> <out.bc>

Merges cold (`minsize`), local (`internal`/`private`, non-comdat) functions that
share the exact same CFG, SSA dataflow, opcodes, types, flags, calling convention,
ABI attributes, and deny-by-default canonical IR text, differing only in up to
`max_k` scalar integer constants, global pointers, or direct callees of matching
signature. Address-taken members always keep their own symbol as a distinct thunk
to preserve pointer identity, and thunks whose address is compared (`icmp`),
converted (`ptrtoint`), or shared by identical thunk arguments stay without
`unnamed_addr` so linker ICF never folds them. Hot (non-`minsize`) functions,
excluded benchmark/startup functions, varargs, EH personalities/pads, `musttail`
callers, atomics, and inline-asm functions are untouched.
"""

from __future__ import annotations

import argparse
import collections
import ctypes as C
import hashlib
import json
import os
import pathlib
import re
import sys
from collections.abc import Callable
from typing import Any

if __package__ in (None, ""):
    _REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
    if str(_REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(_REPO_ROOT))

# LLVM 22 C-API enum constants (verified against llvm-c/Core.h)
OP_RET = 1
OP_BR = 2
OP_SWITCH = 3
OP_INDIRECTBR = 4
OP_INVOKE = 5
OP_ADD, OP_FADD, OP_SUB, OP_FSUB, OP_MUL, OP_FMUL = 8, 9, 10, 11, 12, 13
OP_UDIV, OP_SDIV, OP_FDIV, OP_FREM = 14, 15, 16, 19
OP_SHL, OP_LSHR, OP_ASHR, OP_OR = 20, 21, 22, 24
OP_ALLOCA, OP_LOAD, OP_STORE, OP_GEP = 26, 27, 28, 29
OP_TRUNC, OP_ZEXT = 30, 31
OP_PTRTOINT = 39
OP_ICMP, OP_FCMP, OP_PHI, OP_CALL, OP_SELECT = 42, 43, 44, 45, 46
OP_VAARG = 49
OP_SHUFFLEVECTOR, OP_EXTRACTVALUE, OP_INSERTVALUE = 52, 53, 54
OP_FENCE, OP_ATOMIC_CMPXCHG, OP_ATOMICRMW = 55, 56, 57
OP_RESUME, OP_LANDINGPAD = 58, 59
OP_CLEANUPRET, OP_CATCHRET, OP_CATCHPAD, OP_CLEANUPPAD, OP_CATCHSWITCH = 61, 62, 63, 64, 65
OP_FNEG, OP_CALLBR = 66, 67

UNSUPPORTED_OPCODES = frozenset(
    {
        OP_INDIRECTBR,
        OP_INVOKE,
        OP_RESUME,
        OP_LANDINGPAD,
        OP_VAARG,
        OP_ATOMIC_CMPXCHG,
        OP_ATOMICRMW,
        OP_CATCHRET,
        OP_CLEANUPRET,
        OP_CATCHPAD,
        OP_CLEANUPPAD,
        OP_CALLBR,
        OP_CATCHSWITCH,
    }
)

VK_FUNCTION = 5
VK_GLOBAL_ALIAS = 6
VK_GLOBAL_VAR = 8
VK_CONST_EXPR = 10
VK_CONST_INT = 18

TK_VOID = 0
TK_INTEGER = 8
TK_FUNCTION = 9
TK_STRUCT = 10
TK_POINTER = 12

LINK_INTERNAL = 8
LINK_PRIVATE = 9
UNNAMED_ADDR_NONE = 0
UNNAMED_ADDR_GLOBAL = 2
TCK_NONE = 0
TCK_MUSTTAIL = 2
ATTR_FN_INDEX = 0xFFFFFFFF

ABI_ENUM_ATTRS = (b"inreg", b"swiftself", b"swifterror", b"swiftasync", b"zeroext", b"signext", b"nest", b"returned")
ABI_TYPE_ATTRS = (b"sret", b"byval", b"byref", b"inalloca", b"preallocated", b"elementtype")
STACK_PASS_ATTRS = (b"byval", b"inalloca", b"preallocated")

# Function-level attributes that control target codegen, frame layout, or unwind tables
# and must match exactly across all merged members (never dropped on intersection).
EXACT_FN_ENUM_ATTRS = (b"uwtable",)
EXACT_FN_STR_ATTRS = (
    b"target-cpu",
    b"target-features",
    b"frame-pointer",
)
SAFE_FN_ENUM_ATTRS = (
    b"minsize",
    b"nounwind",
    b"optsize",
    *EXACT_FN_ENUM_ATTRS,
    b"noinline",
    b"cold",
)
SAFE_FN_STR_ATTRS = (
    *EXACT_FN_STR_ATTRS,
    b"tune-cpu",
    b"stack-protector-buffer-size",
)
# Function-level attributes allowed on merge candidates; EXACT_FN_* must match identically
# across merged members, while the remaining SAFE_FN_* are intersected and other hints dropped.
IGNORABLE_FN_ENUM_ATTRS = frozenset(
    {
        *SAFE_FN_ENUM_ATTRS,
        b"willreturn",
        b"nosync",
        b"nofree",
        b"mustprogress",
        b"nocallback",
        b"norecurse",
        b"noreturn",
        b"memory",
        b"readonly",
        b"readnone",
        b"writeonly",
        b"argmemonly",
        b"inaccessiblememonly",
        b"inaccessiblemem_or_argmemonly",
        b"speculatable",
        b"inlinehint",
        b"alwaysinline",
        b"optnone",
    }
)
IGNORABLE_FN_STR_ATTRS = frozenset(
    {
        *SAFE_FN_STR_ATTRS,
        b"no-trapping-math",
    }
)
# Callsite function-level attributes that are safely stripped on spliced calls.
IGNORABLE_CALLSITE_FN_ENUM_ATTRS = frozenset(
    {
        b"nounwind",
        b"willreturn",
        b"nosync",
        b"nofree",
        b"mustprogress",
        b"nocallback",
        b"norecurse",
        b"memory",
        b"readonly",
        b"readnone",
        b"writeonly",
        b"argmemonly",
        b"inaccessiblememonly",
        b"cold",
        b"minsize",
        b"optsize",
        b"noinline",
        b"inlinehint",
        b"alwaysinline",
    }
)
CALLEE_DECL_FN_ENUM_ATTRS = (
    b"noreturn",
    b"returns_twice",
    b"convergent",
    b"noduplicate",
    b"nobuiltin",
    b"nocf_check",
    b"nomerge",
)
CALLEE_DECL_FN_STR_ATTRS = frozenset(
    {
        b"no-builtins",
        b"no_caller_saved_registers",
        b"cmse_nonsecure_call",
    }
)
CALLEE_DECL_FN_STR_PREFIXES = (
    b"no-builtin-",
    b"aarch64_pstate_",
    b"aarch64_new_",
    b"aarch64_in_",
    b"aarch64_out_",
    b"aarch64_inout_",
    b"aarch64_preserves_",
)

STRIP_METADATA_NAMES = (
    b"noalias",
    b"alias.scope",
    b"tbaa",
    b"range",
    b"nonnull",
    b"prof",
    b"unpredictable",
    b"invariant.load",
    b"noundef",
    b"align",
    b"dereferenceable",
    b"dereferenceable_or_null",
)
STRIP_METADATA_TEXT = frozenset({"dbg", *(m.decode() for m in STRIP_METADATA_NAMES)})

NON_ABI_PARAM_ATTRS_SIMPLE = frozenset(
    {
        "noundef",
        "nonnull",
        "readonly",
        "writeonly",
        "noalias",
        "nocapture",
        "dead_on_unwind",
        "dead_on_return",
        "nofree",
        "readnone",
        "writable",
        "immarg",
    }
)
NON_ABI_PARAM_ATTRS_PAREN = (
    "captures",
    "range",
    "dereferenceable",
    "dereferenceable_or_null",
    "initializes",
    "nofpclass",
    "alignstack",
)

FRAME_SENSITIVE_INTRINSIC_PREFIXES = (
    "llvm.returnaddress",
    "llvm.frameaddress",
    "llvm.addressofreturnaddress",
)

_SWITCH_CASE_RE = re.compile(r"(i\d+)\s+(-?\d+)\s*,\s*label\s+")
_LABEL_LINE_RE = re.compile(r'^("[^"]+"|[A-Za-z0-9_$.-]+):(?:\s*;.*)?$')
_LHS_DEF_RE = re.compile(r'^(%("[^"]+"|[A-Za-z0-9_$.-]+))\s*=\s*(.*)$')
_TRAILING_MD_RE = re.compile(r",\s*!([A-Za-z0-9_.]+)\s+![0-9]+\s*$")
_TRAILING_ATTR_GROUP_RE = re.compile(r"\s+#[0-9]+\s*$")
_SSA_TOKEN_RE = re.compile(r'%("(?:\\.|[^"\\])+"|[A-Za-z0-9_$.-]+)')
_GLOBAL_OR_INT_TOKEN_RE = re.compile(
    r'(?<![A-Za-z0-9_$.%])(@(?:"(?:\\.|[^"\\])+"|[A-Za-z0-9_$.-]+)|-?\d+|true|false|null|undef|poison)\s*$'
)
_CONST_EXPR_HEAD_RE = re.compile(
    r"(?:^|\s)((?:getelementptr|bitcast|inttoptr|ptrtoint|addrspacecast|"
    r"trunc|zext|sext|add|sub|mul|shl|lshr|ashr|xor|or|and|"
    r"select|extractelement|insertelement|shufflevector)"
    r"(?:\s+(?:inbounds|nuw|nsw|nusw|exact|disjoint|nneg|inrange\(-?\d+,\s*-?\d+\)))*)\s*$"
)


class _LlvmApi:
    """Thin ctypes wrapper for LLVM 22 C-API calls used by merge_similar_cold."""

    def __init__(self, libllvm_path: pathlib.Path) -> None:
        lib = C.CDLL(str(libllvm_path))
        P = C.c_void_p
        U = C.c_uint
        U64 = C.c_uint64
        B = C.c_int
        SZ = C.c_size_t
        STR = C.c_char_p

        def bind(name: str, restype: Any, *argtypes: Any, required: bool = True) -> Any:
            fn = getattr(lib, name, None)
            if fn is None:
                if required:
                    raise RuntimeError(f"missing LLVM C-API symbol {name} in {libllvm_path}")
                return None
            fn.restype = restype
            fn.argtypes = list(argtypes)
            return fn

        self.ContextCreate = bind("LLVMContextCreate", P)
        self.ContextDispose = bind("LLVMContextDispose", None, P)
        self.CreateMemoryBufferWithContentsOfFile = bind(
            "LLVMCreateMemoryBufferWithContentsOfFile", B, STR, C.POINTER(P), C.POINTER(STR)
        )
        self.DisposeMemoryBuffer = bind("LLVMDisposeMemoryBuffer", None, P)
        self.DisposeMessage = bind("LLVMDisposeMessage", None, P)
        self.ParseBitcodeInContext2 = bind("LLVMParseBitcodeInContext2", B, P, P, C.POINTER(P))
        self.WriteBitcodeToFile = bind("LLVMWriteBitcodeToFile", B, P, STR)
        self.DisposeModule = bind("LLVMDisposeModule", None, P)
        self.DisposeTargetData = bind("LLVMDisposeTargetData", None, P)
        self.GetTarget = bind("LLVMGetTarget", STR, P)

        self.GetFirstFunction = bind("LLVMGetFirstFunction", P, P)
        self.GetNextFunction = bind("LLVMGetNextFunction", P, P)
        self.GetNamedFunction = bind("LLVMGetNamedFunction", P, P, STR)
        self.GetNamedGlobal = bind("LLVMGetNamedGlobal", P, P, STR)
        self.GetNamedGlobalAlias = bind("LLVMGetNamedGlobalAlias", P, P, STR, SZ, required=False)
        self.AddFunction = bind("LLVMAddFunction", P, P, STR, P)
        self.DeleteFunction = bind("LLVMDeleteFunction", None, P)
        self.IsDeclaration = bind("LLVMIsDeclaration", B, P)
        self.GetLinkage = bind("LLVMGetLinkage", U, P)
        self.SetLinkage = bind("LLVMSetLinkage", None, P, U)
        self.SetUnnamedAddress = bind("LLVMSetUnnamedAddress", None, P, U)
        self.GetComdat = bind("LLVMGetComdat", P, P)
        self.GetSection = bind("LLVMGetSection", STR, P)
        self.GetGC = bind("LLVMGetGC", STR, P)
        self.GetFunctionCallConv = bind("LLVMGetFunctionCallConv", U, P)
        self.SetFunctionCallConv = bind("LLVMSetFunctionCallConv", None, P, U)
        self.HasPersonalityFn = bind("LLVMHasPersonalityFn", B, P)
        self.GlobalGetValueType = bind("LLVMGlobalGetValueType", P, P)
        self.IsFunctionVarArg = bind("LLVMIsFunctionVarArg", B, P)
        self.GetReturnType = bind("LLVMGetReturnType", P, P)
        self.CountParams = bind("LLVMCountParams", U, P)
        self.GetParamTypes = bind("LLVMGetParamTypes", None, P, C.POINTER(P))
        self.GetParam = bind("LLVMGetParam", P, P, U)
        self.FunctionType = bind("LLVMFunctionType", P, P, C.POINTER(P), U, B)

        self.GetValueName2 = bind("LLVMGetValueName2", STR, P, C.POINTER(SZ))
        self.TypeOf = bind("LLVMTypeOf", P, P)
        self.GetTypeKind = bind("LLVMGetTypeKind", U, P)
        self.GetIntTypeWidth = bind("LLVMGetIntTypeWidth", U, P)
        self.CountStructElementTypes = bind("LLVMCountStructElementTypes", U, P)
        self.GetStructElementTypes = bind("LLVMGetStructElementTypes", None, P, C.POINTER(P))
        self.IsPackedStruct = bind("LLVMIsPackedStruct", B, P)
        self.PrintTypeToString = bind("LLVMPrintTypeToString", P, P)
        self.PrintValueToString = bind("LLVMPrintValueToString", P, P)
        self.PrintModuleToString = bind("LLVMPrintModuleToString", P, P)
        self.GetValueKind = bind("LLVMGetValueKind", U, P)
        self.GetUndef = bind("LLVMGetUndef", P, P)

        self.GetFirstUse = bind("LLVMGetFirstUse", P, P)
        self.GetNextUse = bind("LLVMGetNextUse", P, P)
        self.GetUser = bind("LLVMGetUser", P, P)
        self.IsAInstruction = bind("LLVMIsAInstruction", P, P)
        self.IsAConstant = bind("LLVMIsAConstant", P, P)
        self.IsAConstantExpr = bind("LLVMIsAConstantExpr", P, P)
        self.IsAGlobalVariable = bind("LLVMIsAGlobalVariable", P, P)
        self.GetConstOpcode = bind("LLVMGetConstOpcode", U, P)
        self.IsAIntrinsicInst = bind("LLVMIsAIntrinsicInst", P, P)
        self.IsAInlineAsm = bind("LLVMIsAInlineAsm", P, P)

        self.GetFirstBasicBlock = bind("LLVMGetFirstBasicBlock", P, P)
        self.GetNextBasicBlock = bind("LLVMGetNextBasicBlock", P, P)
        self.GetBasicBlockParent = bind("LLVMGetBasicBlockParent", P, P)
        self.GetFirstInstruction = bind("LLVMGetFirstInstruction", P, P)
        self.GetNextInstruction = bind("LLVMGetNextInstruction", P, P)
        self.GetInstructionParent = bind("LLVMGetInstructionParent", P, P)
        self.GetInstructionOpcode = bind("LLVMGetInstructionOpcode", U, P)
        self.GetNumOperands = bind("LLVMGetNumOperands", B, P)
        self.GetOperand = bind("LLVMGetOperand", P, P, U)
        self.SetOperand = bind("LLVMSetOperand", None, P, U, P)
        self.GetICmpPredicate = bind("LLVMGetICmpPredicate", U, P)
        self.GetICmpSameSign = bind("LLVMGetICmpSameSign", B, P)
        self.GetFCmpPredicate = bind("LLVMGetFCmpPredicate", U, P)
        self.GetAlignment = bind("LLVMGetAlignment", U, P)
        self.SetAlignment = bind("LLVMSetAlignment", None, P, U)
        self.GetVolatile = bind("LLVMGetVolatile", B, P)
        self.GetOrdering = bind("LLVMGetOrdering", U, P)
        self.GetAllocatedType = bind("LLVMGetAllocatedType", P, P)
        self.GetGEPSourceElementType = bind("LLVMGetGEPSourceElementType", P, P)
        self.GEPGetNoWrapFlags = bind("LLVMGEPGetNoWrapFlags", U, P)
        self.GetNumIndices = bind("LLVMGetNumIndices", U, P)
        self.GetIndices = bind("LLVMGetIndices", C.POINTER(U), P)
        self.GetNumMaskElements = bind("LLVMGetNumMaskElements", U, P)
        self.GetMaskValue = bind("LLVMGetMaskValue", B, P, U)
        self.GetNUW = bind("LLVMGetNUW", B, P)
        self.GetNSW = bind("LLVMGetNSW", B, P)
        self.GetExact = bind("LLVMGetExact", B, P)
        self.GetIsDisjoint = bind("LLVMGetIsDisjoint", B, P)
        self.GetNNeg = bind("LLVMGetNNeg", B, P)
        self.GetFastMathFlags = bind("LLVMGetFastMathFlags", U, P)

        self.GetCalledValue = bind("LLVMGetCalledValue", P, P)
        self.GetCalledFunctionType = bind("LLVMGetCalledFunctionType", P, P)
        self.GetInstructionCallConv = bind("LLVMGetInstructionCallConv", U, P)
        self.SetInstructionCallConv = bind("LLVMSetInstructionCallConv", None, P, U)
        self.GetTailCallKind = bind("LLVMGetTailCallKind", U, P)
        self.SetTailCall = bind("LLVMSetTailCall", None, P, B)
        self.GetNumOperandBundles = bind("LLVMGetNumOperandBundles", U, P, required=False)
        self.CountIncoming = bind("LLVMCountIncoming", U, P)
        self.GetIncomingBlock = bind("LLVMGetIncomingBlock", P, P, U)
        self.GetIncomingValue = bind("LLVMGetIncomingValue", P, P, U)

        self.GetEnumAttributeKindForName = bind("LLVMGetEnumAttributeKindForName", U, STR, SZ)
        self.GetEnumAttributeAtIndex = bind("LLVMGetEnumAttributeAtIndex", P, P, U, U)
        self.GetAttributeCountAtIndex = bind("LLVMGetAttributeCountAtIndex", U, P, U)
        self.GetAttributesAtIndex = bind("LLVMGetAttributesAtIndex", None, P, U, C.POINTER(P))
        self.AddAttributeAtIndex = bind("LLVMAddAttributeAtIndex", None, P, U, P)
        self.GetCallSiteAttributeCount = bind("LLVMGetCallSiteAttributeCount", U, P, U)
        self.GetCallSiteAttributes = bind("LLVMGetCallSiteAttributes", None, P, U, C.POINTER(P))
        self.AddCallSiteAttribute = bind("LLVMAddCallSiteAttribute", None, P, U, P)
        self.RemoveCallSiteEnumAttribute = bind("LLVMRemoveCallSiteEnumAttribute", None, P, U, U)
        self.RemoveCallSiteStringAttribute = bind("LLVMRemoveCallSiteStringAttribute", None, P, U, STR, U)
        self.IsEnumAttribute = bind("LLVMIsEnumAttribute", B, P)
        self.IsTypeAttribute = bind("LLVMIsTypeAttribute", B, P)
        self.IsStringAttribute = bind("LLVMIsStringAttribute", B, P)
        self.GetEnumAttributeKind = bind("LLVMGetEnumAttributeKind", U, P)
        self.GetEnumAttributeValue = bind("LLVMGetEnumAttributeValue", U64, P)
        self.GetTypeAttributeValue = bind("LLVMGetTypeAttributeValue", P, P)
        self.GetStringAttributeKind = bind("LLVMGetStringAttributeKind", STR, P, C.POINTER(U))
        self.GetStringAttributeValue = bind("LLVMGetStringAttributeValue", STR, P, C.POINTER(U))
        self.CreateEnumAttribute = bind("LLVMCreateEnumAttribute", P, P, U, U64)
        self.CreateTypeAttribute = bind("LLVMCreateTypeAttribute", P, P, U, P)
        self.CreateStringAttribute = bind("LLVMCreateStringAttribute", P, P, STR, U, STR, U)

        self.SetSubprogram = bind("LLVMSetSubprogram", None, P, P)
        self.InstructionSetDebugLoc = bind("LLVMInstructionSetDebugLoc", None, P, P)
        self.GetMDKindIDInContext = bind("LLVMGetMDKindIDInContext", U, P, STR, U)
        self.SetMetadata = bind("LLVMSetMetadata", None, P, U, P)

        self.CreateBuilderInContext = bind("LLVMCreateBuilderInContext", P, P)
        self.DisposeBuilder = bind("LLVMDisposeBuilder", None, P)
        self.PositionBuilderAtEnd = bind("LLVMPositionBuilderAtEnd", None, P, P)
        self.AppendBasicBlockInContext = bind("LLVMAppendBasicBlockInContext", P, P, P, STR)
        self.RemoveBasicBlockFromParent = bind("LLVMRemoveBasicBlockFromParent", None, P)
        self.AppendExistingBasicBlock = bind("LLVMAppendExistingBasicBlock", None, P, P)
        self.DeleteBasicBlock = bind("LLVMDeleteBasicBlock", None, P)
        self.InstructionEraseFromParent = bind("LLVMInstructionEraseFromParent", None, P)
        self.ReplaceAllUsesWith = bind("LLVMReplaceAllUsesWith", None, P, P)
        self.BuildCall2 = bind("LLVMBuildCall2", P, P, P, P, C.POINTER(P), U, STR)
        self.BuildRet = bind("LLVMBuildRet", P, P, P)
        self.BuildRetVoid = bind("LLVMBuildRetVoid", P, P)


def _split_top_level(text: str, sep: str = ",") -> list[str]:
    """Split text on `sep` outside (), [], {}, <>, and double-quoted strings."""
    parts: list[str] = []
    depth = 0
    in_quote = False
    start = 0
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_quote:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_quote = False
        else:
            if ch == '"':
                in_quote = True
            elif ch in "([{<":
                depth += 1
            elif ch in ")]}>":
                depth -= 1
            elif ch == sep and depth == 0:
                parts.append(text[start:i])
                start = i + 1
        i += 1
    parts.append(text[start:])
    return parts


def _strip_paren_attr(text: str, name: str) -> str:
    """Remove `name(...)` occurrences cleanly even with nested parens."""
    out: list[str] = []
    i = 0
    n = len(text)
    needle = name + "("
    ln = len(needle)
    while i < n:
        if text.startswith(needle, i) and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] in "_.-")):
            j = i + ln
            depth = 1
            while j < n and depth > 0:
                if text[j] == "(":
                    depth += 1
                elif text[j] == ")":
                    depth -= 1
                j += 1
            while j < n and text[j] == " ":
                j += 1
            i = j
            continue
        out.append(text[i])
        i += 1
    return "".join(out)


def _strip_non_abi_param_attrs(segment: str, *, keep_align_for_sret_byval: bool = True) -> str:
    """Strip non-ABI optimization/assumption attrs from a single param/ret/arg segment."""
    has_sret_byval = keep_align_for_sret_byval and (
        "sret(" in segment or "byval(" in segment or "byref(" in segment or "inalloca(" in segment
    )
    cleaned = segment
    for pattr in NON_ABI_PARAM_ATTRS_PAREN:
        cleaned = _strip_paren_attr(cleaned, pattr)
    if not has_sret_byval:
        cleaned = re.sub(r"(?<![A-Za-z0-9_.-])align\s+\d+\b", "", cleaned)
    tokens = cleaned.split()
    kept = [tok for tok in tokens if tok not in NON_ABI_PARAM_ATTRS_SIMPLE]
    return " ".join(kept)


def _strip_allowed_metadata(line: str) -> str:
    """Strip only metadata kinds that the pass explicitly strips when splicing."""
    cur = line.rstrip()
    while True:
        m = _TRAILING_MD_RE.search(cur)
        if not m or m.group(1) not in STRIP_METADATA_TEXT:
            break
        cur = cur[: m.start()].rstrip()
    return cur


def _parse_switch_case_constants(switch_text: str) -> list[str] | None:
    """Extract ordered `type=value` tokens for every case in a printed LLVM switch."""
    lb = switch_text.find("[")
    rb = switch_text.rfind("]")
    if lb < 0 or rb <= lb:
        return None
    inner = switch_text[lb + 1 : rb]
    return [f"{m.group(1)}={m.group(2)}" for m in _SWITCH_CASE_RE.finditer(inner)]


def _normalize_fn_header(header_line: str) -> tuple[str, list[str]] | None:
    """Normalize a printed `define ... {` line for deny-by-default header comparison.

    Normalizes local `internal`/`private` linkage (preserving non-local linkage),
    and preserves calling convention, ABI return/param attrs, return/param types,
    section, comdat, align, gc, prefix, prologue, personality, and addrspace.
    Strips only function name, param value names, unnamed_addr, `#attr_group`,
    trailing `!dbg`/`!prof`, and non-ABI param/ret assumption attrs.
    """
    line = header_line.strip()
    if not line.startswith("define ") or not line.endswith("{"):
        return None
    line = line[:-1].rstrip()
    line = re.sub(r"\s+!(?:dbg|prof)\s+![0-9]+", "", line)
    line = _TRAILING_ATTR_GROUP_RE.sub("", line).rstrip()

    # Locate `@fn_name(` outside quotes.
    at_pos = -1
    in_q = False
    idx = 0
    while idx < len(line):
        ch = line[idx]
        if in_q:
            if ch == "\\" and idx + 1 < len(line):
                idx += 2
                continue
            if ch == '"':
                in_q = False
        elif ch == '"':
            in_q = True
        elif ch == "@":
            at_pos = idx
            break
        idx += 1
    if at_pos < 0:
        return None

    # Find the matching `(` after `@fn_name`.
    p_open = at_pos + 1
    if p_open < len(line) and line[p_open] == '"':
        p_open += 1
        while p_open < len(line):
            if line[p_open] == "\\" and p_open + 1 < len(line):
                p_open += 2
                continue
            if line[p_open] == '"':
                p_open += 1
                break
            p_open += 1
    else:
        while p_open < len(line) and line[p_open] != "(":
            p_open += 1
    if p_open >= len(line) or line[p_open] != "(":
        return None

    # Find matching `)` for parameter list.
    depth = 0
    in_q = False
    p_close = -1
    idx = p_open
    while idx < len(line):
        ch = line[idx]
        if in_q:
            if ch == "\\" and idx + 1 < len(line):
                idx += 2
                continue
            if ch == '"':
                in_q = False
        else:
            if ch == '"':
                in_q = True
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    p_close = idx
                    break
        idx += 1
    if p_close < 0:
        return None

    prefix = _strip_non_abi_param_attrs(line[:at_pos].strip(), keep_align_for_sret_byval=False)
    prefix = re.sub(r"^define\s+(?:internal|private)\b", "define $LOCAL", prefix)
    params_raw = line[p_open + 1 : p_close].strip()
    suffix = line[p_close + 1 :].strip()
    suffix = re.sub(r"\b(?:local_unnamed_addr|unnamed_addr)\b", "", suffix)
    suffix = " ".join(suffix.split())

    param_names: list[str] = []
    norm_params: list[str] = []
    if params_raw:
        for pi, seg in enumerate(_split_top_level(params_raw, ",")):
            s = seg.strip()
            m = re.search(r'(?:^|\s)(%("[^"]+"|[A-Za-z0-9_$.-]+))\s*$', s)
            if m:
                param_names.append(m.group(1))
                s = s[: m.start(1)].strip()
            else:
                param_names.append(f"%{pi}")
            norm_params.append(_strip_non_abi_param_attrs(s))
    norm_header = f"{prefix} @$FN({', '.join(norm_params)}) {suffix}".strip()
    return norm_header, param_names


def _unescape_ir_ident(raw: str) -> str:
    """Decode an LLVM IR identifier token (quoted or bare) back to its raw function name."""
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        inner = raw[1:-1]
        out = bytearray()
        i = 0
        n = len(inner)
        while i < n:
            if inner[i] == "\\" and i + 2 < n:
                hx = inner[i + 1 : i + 3]
                if all(c in "0123456789abcdefABCDEF" for c in hx):
                    out.append(int(hx, 16))
                    i += 3
                    continue
            out.extend(inner[i].encode("utf-8"))
            i += 1
        return out.decode("utf-8", "surrogateescape")
    return raw


_MOD_FN_DEF_RE = re.compile(
    r'^(define [^\n]*@("[^"]+"|[A-Za-z0-9_$.-]+)\([^\n]*\n(?:[^\n]*\n)*?^\})',
    re.M,
)


def _index_module_fn_texts(module_text: str) -> dict[str, str]:
    """Extract every `define ... { ... }` block from LLVMPrintModuleToString indexed by function name."""
    out: dict[str, str] = {}
    for m in _MOD_FN_DEF_RE.finditer(module_text):
        out[_unescape_ir_ident(m.group(2))] = m.group(1)
    return out


def _extract_logical_body(raw_fn: str) -> tuple[str, list[tuple[str | None, list[str]]]] | None:
    """Split LLVMPrintValueToString(fn) into (header_line, [(block_label, [logical_inst_lines])])."""
    lines = raw_fn.splitlines()
    header = None
    body_start = 0
    for idx, ln in enumerate(lines):
        if ln.startswith("define "):
            header = ln
            body_start = idx + 1
            break
    if header is None:
        return None

    blocks: list[tuple[str | None, list[str]]] = []
    cur_label: str | None = None
    cur_insts: list[str] = []
    in_block = False
    i = body_start
    n = len(lines)
    while i < n:
        ln = lines[i]
        s = ln.strip()
        if s == "}":
            break
        if not s or s.startswith(";") or s.startswith("#dbg_"):
            i += 1
            continue
        if not ln.startswith(" "):
            m = _LABEL_LINE_RE.match(s)
            if m:
                if in_block:
                    blocks.append((cur_label, cur_insts))
                cur_label = "%" + m.group(1)
                cur_insts = []
                in_block = True
                i += 1
                continue
        if not in_block:
            in_block = True
            cur_label = None
            cur_insts = []
        # Join multi-line switch instructions `[ ... ]` into one logical instruction line.
        inst_text = s
        if inst_text.startswith("switch ") and inst_text.endswith("["):
            parts = [inst_text]
            i += 1
            while i < n:
                sub = lines[i].strip()
                parts.append(sub)
                if sub == "]" or sub.startswith("],"):
                    break
                i += 1
            inst_text = " ".join(parts)
        cur_insts.append(inst_text)
        i += 1
    if in_block:
        blocks.append((cur_label, cur_insts))
    return header, blocks


def _find_trailing_const_expr_start(text: str) -> int:
    """Return start index of a trailing LLVM constant expression `op (...)`, or -1."""
    if not text.endswith(")"):
        return -1
    n = len(text)
    stack: list[int] = []
    in_q = False
    open_idx = -1
    idx = 0
    while idx < n:
        ch = text[idx]
        if in_q:
            if ch == "\\" and idx + 1 < n:
                idx += 2
                continue
            if ch == '"':
                in_q = False
        elif ch == '"':
            in_q = True
        elif ch == "(":
            stack.append(idx)
        elif ch == ")":
            if not stack:
                return -1
            popped = stack.pop()
            if idx == n - 1:
                open_idx = popped
        idx += 1
    if in_q or open_idx < 0:
        return -1
    m_ce = _CONST_EXPR_HEAD_RE.search(text[:open_idx])
    return m_ce.start(1) if m_ce else -1


def _mask_operand_value(op_text: str, mask_tag: str) -> str | None:
    """Replace the trailing value (constant/global/expr) of an operand segment with `mask_tag`."""
    s = op_text.strip()
    if s.endswith(")"):
        ce_start = _find_trailing_const_expr_start(s)
        if ce_start >= 0:
            prefix = s[:ce_start].rstrip()
            return f"{prefix} {mask_tag}" if prefix else mask_tag
        return None
    m = _GLOBAL_OR_INT_TOKEN_RE.search(s)
    if not m:
        return None
    prefix = s[: m.start(1)].rstrip()
    return f"{prefix} {mask_tag}" if prefix else mask_tag


def _normalize_inst_text(
    inst_text: str,
    opcode: int,
    lhs_id: str | None,
    ssa_map: dict[str, str],
    masked_ops: dict[int, str],
    callee_oi: int,
    callsite_fn_sig: str,
) -> str | None:
    """Produce deny-by-default canonical text for one instruction.

    Only value names, block labels, explicitly stripped metadata/callsite attrs,
    and operand positions in `masked_ops` are normalized; every opcode, type,
    flag (`disjoint`, `nneg`, `samesign`, `nuw`, `nsw`, `exact`, fast-math, etc.),
    switch case constant, unknown metadata, and ABI attribute stays verbatim.
    """
    text = _strip_allowed_metadata(inst_text)

    # Normalize LHS definition name if instruction produces a value.
    m_lhs = _LHS_DEF_RE.match(text)
    if m_lhs:
        rhs = m_lhs.group(3).strip()
        lhs_prefix = f"{lhs_id} = " if lhs_id is not None else "$V? = "
    else:
        rhs = text
        lhs_prefix = ""

    if opcode == OP_CALL:
        # Strip `tail ` prefix because spliced calls normalize tail-call markers.
        if rhs.startswith("tail "):
            rhs = rhs[5:].lstrip()
        # Separate trailing operand bundles `[ ... ]` and `#attr_group`.
        rhs = _TRAILING_ATTR_GROUP_RE.sub("", rhs).rstrip()
        # Split call header (`call [fmf] [cc] [ret_attrs] <ret_ty> <callee>`) and `(<args>)` + suffix.
        # Find the parameter list `(...)` belonging to the call itself (last top-level `(...)` before any `[`).
        bundle_idx = -1
        depth = 0
        in_q = False
        parens: list[tuple[int, int]] = []
        stack: list[int] = []
        idx = 0
        while idx < len(rhs):
            ch = rhs[idx]
            if in_q:
                if ch == "\\" and idx + 1 < len(rhs):
                    idx += 2
                    continue
                if ch == '"':
                    in_q = False
            else:
                if ch == '"':
                    in_q = True
                elif ch == "(":
                    if depth == 0:
                        stack.append(idx)
                    depth += 1
                elif ch == ")":
                    depth -= 1
                    if depth == 0 and stack:
                        parens.append((stack.pop(), idx))
                elif ch == "[" and depth == 0 and parens:
                    bundle_idx = idx
                    break
            idx += 1
        if not parens:
            return None
        arg_open, arg_close = parens[-1]
        before_args = rhs[:arg_open].rstrip()
        args_str = rhs[arg_open + 1 : arg_close].strip()
        after_args = rhs[arg_close + 1 :].strip() if bundle_idx < 0 else rhs[bundle_idx:].strip()

        # Extract callee token at end of `before_args`.
        m_cal = re.search(
            r'(?:^|\s)(@(?:"(?:\\.|[^"\\])+"|[A-Za-z0-9_$.-]+)|%(?:"(?:\\.|[^"\\])+"|[A-Za-z0-9_$.-]+))\s*$',
            before_args,
        )
        if not m_cal:
            return None
        cal_tok = m_cal.group(1)
        call_head = _strip_non_abi_param_attrs(before_args[: m_cal.start(1)].strip(), keep_align_for_sret_byval=False)
        if callee_oi in masked_ops:
            cal_tok = masked_ops[callee_oi]

        norm_args: list[str] = []
        if args_str:
            for ai, aseg in enumerate(_split_top_level(args_str, ",")):
                cleaned_arg = _strip_non_abi_param_attrs(aseg.strip())
                if ai in masked_ops:
                    masked = _mask_operand_value(cleaned_arg, masked_ops[ai])
                    if masked is None:
                        return None
                    cleaned_arg = masked
                norm_args.append(cleaned_arg)
        rhs = f"{call_head} {cal_tok}({', '.join(norm_args)}) {after_args} {callsite_fn_sig}".strip()
    elif opcode == OP_PHI and masked_ops:
        # Format: `phi <ty> [ <val0>, <%bb0> ], [ <val1>, <%bb1> ], ...`
        first_lb = rhs.find("[")
        if first_lb < 0:
            return None
        phi_head = rhs[:first_lb].strip()
        entries = _split_top_level(rhs[first_lb:].strip(), ",")
        norm_entries: list[str] = []
        for ki, ent in enumerate(entries):
            e = ent.strip()
            if not (e.startswith("[") and e.endswith("]")):
                return None
            inner = _split_top_level(e[1:-1], ",")
            if len(inner) != 2:
                return None
            val_part, bb_part = inner[0].strip(), inner[1].strip()
            if ki in masked_ops:
                val_part = masked_ops[ki]
            norm_entries.append(f"[ {val_part}, {bb_part} ]")
        rhs = f"{phi_head} {', '.join(norm_entries)}"
    elif masked_ops:
        # General instruction with one or more parameterized operand slots.
        # Split operand list after the instruction's leading opcode/flags/type prefix.
        parts = _split_top_level(rhs, ",")
        if opcode in (OP_ADD, OP_SUB, OP_MUL, OP_SHL, OP_UDIV, OP_SDIV, OP_LSHR, OP_ASHR, OP_OR, OP_ICMP, OP_FCMP):
            # Format: `<op> [flags] <ty> <op0>, <op1>`
            if len(parts) != 2:
                return None
            p0, p1 = parts[0], parts[1]
            if 0 in masked_ops:
                m0 = _mask_operand_value(p0, masked_ops[0])
                if m0 is None:
                    return None
                p0 = m0
            if 1 in masked_ops:
                m1 = _mask_operand_value(p1, masked_ops[1])
                if m1 is None:
                    return None
                p1 = m1
            rhs = f"{p0}, {p1}"
        elif opcode == OP_STORE:
            # Format: `store [volatile] <ty> <val>, ptr <ptr>[, align N]`
            if len(parts) < 2:
                return None
            if 0 in masked_ops:
                m0 = _mask_operand_value(parts[0], masked_ops[0])
                if m0 is None:
                    return None
                parts[0] = m0
            if 1 in masked_ops:
                m1 = _mask_operand_value(parts[1], masked_ops[1])
                if m1 is None:
                    return None
                parts[1] = m1
            rhs = ",".join(parts)
        elif opcode == OP_LOAD:
            # Format: `load [volatile] <ty>, ptr <ptr>[, align N]`
            if len(parts) < 2:
                return None
            if 0 in masked_ops:
                m0 = _mask_operand_value(parts[1], masked_ops[0])
                if m0 is None:
                    return None
                parts[1] = m0
            rhs = ",".join(parts)
        elif opcode == OP_GEP:
            # Format: `getelementptr [flags] <src_ty>, ptr <base>, <idx1>, ...`
            if len(parts) < 2:
                return None
            for oi, mtag in masked_ops.items():
                pi = oi + 1
                if pi >= len(parts):
                    return None
                mp = _mask_operand_value(parts[pi], mtag)
                if mp is None:
                    return None
                parts[pi] = mp
            rhs = ",".join(parts)
        elif opcode == OP_SELECT:
            # Format: `select [fmf] <c_ty> <cond>, <ty> <tval>, <ty> <fval>`
            if len(parts) != 3:
                return None
            for oi, mtag in masked_ops.items():
                if oi >= 3:
                    return None
                mp = _mask_operand_value(parts[oi], mtag)
                if mp is None:
                    return None
                parts[oi] = mp
            rhs = ",".join(parts)
        elif opcode == OP_RET:
            # Format: `ret <ty> <val>`
            if 0 in masked_ops:
                m0 = _mask_operand_value(rhs, masked_ops[0])
                if m0 is None:
                    return None
                rhs = m0
        elif opcode in (OP_INSERTVALUE, OP_EXTRACTVALUE):
            # Format: `insertvalue <agg_ty> <agg>, <elt_ty> <val>, idx...`
            for oi, mtag in masked_ops.items():
                if oi >= len(parts):
                    return None
                mp = _mask_operand_value(parts[oi], mtag)
                if mp is None:
                    return None
                parts[oi] = mp
            rhs = ",".join(parts)
        else:
            # Binary / cast / misc instruction (`<op> [flags] <ty> <op0> [to <ty2>]` or `<op> <ty> <op0>, <op1>`).
            if len(parts) >= 2:
                for oi, mtag in masked_ops.items():
                    if oi >= len(parts):
                        return None
                    mp = _mask_operand_value(parts[oi], mtag)
                    if mp is None:
                        return None
                    parts[oi] = mp
                rhs = ",".join(parts)
            elif 0 in masked_ops and " to " in rhs:
                left, right = rhs.rsplit(" to ", 1)
                ml = _mask_operand_value(left, masked_ops[0])
                if ml is None:
                    return None
                rhs = f"{ml} to {right}"
            elif 0 in masked_ops:
                m0 = _mask_operand_value(rhs, masked_ops[0])
                if m0 is None:
                    return None
                rhs = m0
            else:
                return None

    # Replace every SSA value and basic-block label token with its canonical ID.
    def repl_ssa(match: re.Match[str]) -> str:
        tok = match.group(0)
        return ssa_map.get(tok, tok)

    # Only substitute %tokens outside double-quoted strings (quoted SSA names `%"..."` are matched by _SSA_TOKEN_RE).
    out: list[str] = []
    i = 0
    n = len(rhs)
    while i < n:
        ch = rhs[i]
        if ch == '"':
            j = i + 1
            while j < n:
                if rhs[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if rhs[j] == '"':
                    j += 1
                    break
                j += 1
            out.append(rhs[i:j])
            i = j
            continue
        if ch == "%":
            m = _SSA_TOKEN_RE.match(rhs, i)
            if m:
                out.append(repl_ssa(m))
                i = m.end()
                continue
        out.append(ch)
        i += 1
    return lhs_prefix + "".join(out)


def _ir_size_module() -> Any:
    root = str(pathlib.Path(__file__).resolve().parents[2])
    if root not in sys.path:
        sys.path.insert(0, root)
    from scripts.split_opt import ir_size

    return ir_size


def _is_handler_installer_or_fork_callee(ir_size: Any, name: str) -> bool:
    return bool(
        ir_size._is_sigaction_installer_callee(name)
        or ir_size._is_pthread_atfork_callee(name)
        or ir_size._is_fork_callee(name)
    )


def _detect_auto_excluded_functions(
    api: _LlvmApi, libllvm_path: pathlib.Path, mod: Any
) -> tuple[Any, frozenset[str]]:
    # Reuse ir_size's detector so merge-similar-cold never erases or hides
    # crash/signal/fork/inflate roots, their reachable callees, or their
    # installer callers before compress-cold-rodata runs.
    ir_size = _ir_size_module()
    try:
        size_llvm = ir_size.Llvm(libllvm_path)
    except ir_size.PassError as error:
        raise RuntimeError(str(error)) from error
    td = size_llvm.CreateTD(size_llvm.GetDL(mod))
    try:
        fn_map: dict[str, object] = {}
        cur = size_llvm.FirstFunction(mod)
        while cur:
            if not size_llvm.IsDeclaration(cur):
                fn_map[size_llvm.name(cur)] = cur
            cur = size_llvm.NextFunction(cur)
        auto_roots, auto_reachable = ir_size._detect_cold_rodata_auto_exclusions(
            size_llvm, mod, td, fn_map
        )
        excluded_names: set[str] = set(auto_reachable)
        for root_set in auto_roots.values():
            excluded_names.update(root_set)
        for fname, fn_obj in fn_map.items():
            for inst in ir_size._instructions(size_llvm, fn_obj):
                if not (size_llvm.IsACallInst(inst) or size_llvm.IsAInvoke(inst)):
                    continue
                callee = size_llvm.CalledValue(inst)
                if callee and size_llvm.IsAFunction(callee) and _is_handler_installer_or_fork_callee(
                    ir_size, size_llvm.name(callee)
                ):
                    excluded_names.add(fname)
                    break
        return ir_size, frozenset(excluded_names)
    finally:
        if td:
            api.DisposeTargetData(td)


def merge_similar_cold(
    libllvm_path: pathlib.Path,
    input_bc: pathlib.Path,
    output_bc: pathlib.Path,
    *,
    max_k: int = 32,
    min_insts: int = 3,
    exclude_functions: frozenset[str] | set[str] | tuple[str, ...] = (),
    _include_switch_cases_in_hash: bool = True,
) -> dict[str, int | str]:
    """Merge cold local functions with identical structure and <= max_k operand diffs."""
    api = _LlvmApi(libllvm_path)
    ctx = api.ContextCreate()
    mod = C.c_void_p()
    try:
        buf = C.c_void_p()
        err = C.c_char_p()
        if api.CreateMemoryBufferWithContentsOfFile(os.fsencode(input_bc), C.byref(buf), C.byref(err)) != 0:
            msg = err.value.decode("utf-8", "replace") if err.value else "failed to read bitcode"
            if err.value:
                api.DisposeMessage(err)
            raise RuntimeError(f"cannot read {input_bc}: {msg}")
        rc = api.ParseBitcodeInContext2(ctx, buf, C.byref(mod))
        api.DisposeMemoryBuffer(buf)
        if rc != 0:
            raise RuntimeError(f"cannot parse bitcode: {input_bc}")

        triple_raw = api.GetTarget(mod)
        triple = triple_raw.decode("utf-8", "replace").lower() if triple_raw else ""
        is_arm64 = triple.startswith(("aarch64", "arm64"))
        max_ra_gprs = 8 if is_arm64 else 6
        sret_uses_gpr = not is_arm64

        minsize_kind = api.GetEnumAttributeKindForName(b"minsize", 7)
        immarg_kind = api.GetEnumAttributeKindForName(b"immarg", 6)
        noreturn_kind = api.GetEnumAttributeKindForName(b"noreturn", 8)
        strictfp_kind = api.GetEnumAttributeKindForName(b"strictfp", 8)
        align_kind = api.GetEnumAttributeKindForName(b"align", 5)
        sret_kind = api.GetEnumAttributeKindForName(b"sret", 4)

        abi_enum_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in ABI_ENUM_ATTRS}
        abi_type_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in ABI_TYPE_ATTRS}
        stack_pass_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in STACK_PASS_ATTRS}
        exact_fn_enum_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in EXACT_FN_ENUM_ATTRS}
        safe_fn_enum_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in SAFE_FN_ENUM_ATTRS}
        ignorable_fn_enum_kinds = {api.GetEnumAttributeKindForName(a, len(a)) for a in IGNORABLE_FN_ENUM_ATTRS}
        ignorable_cs_fn_enum_kinds = {
            api.GetEnumAttributeKindForName(a, len(a)) for a in IGNORABLE_CALLSITE_FN_ENUM_ATTRS
        }
        callee_decl_fn_enum_kinds = {
            k for a in CALLEE_DECL_FN_ENUM_ATTRS if (k := api.GetEnumAttributeKindForName(a, len(a)))
        }
        strip_md_kinds = [api.GetMDKindIDInContext(ctx, m, len(m)) for m in STRIP_METADATA_NAMES]

        type_str_cache: dict[int, str] = {}
        intr_immarg_cache: dict[int, set[int]] = {}
        callee_decl_attrs_cache: dict[tuple[int, int], tuple[tuple[int, tuple[tuple[Any, ...], ...]], ...]] = {}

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

        def print_val(val: Any) -> str:
            ptr = api.PrintValueToString(val)
            text = C.cast(ptr, C.c_char_p).value.decode("utf-8", "replace")
            api.DisposeMessage(ptr)
            return text

        def print_module() -> str:
            ptr = api.PrintModuleToString(mod)
            text = C.cast(ptr, C.c_char_p).value.decode("utf-8", "replace")
            api.DisposeMessage(ptr)
            return text

        def value_name(val: Any) -> str:
            ln = C.c_size_t()
            raw = api.GetValueName2(val, C.byref(ln))
            return raw[: ln.value].decode("utf-8", "surrogateescape") if raw else ""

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

        def non_ignorable_fn_attrs(fn: Any) -> tuple[tuple[Any, ...], ...]:
            """Return every function-level attribute not in the explicit safe/ignorable allow-list."""
            cnt = api.GetAttributeCountAtIndex(fn, ATTR_FN_INDEX)
            if cnt == 0:
                return ()
            arr = (C.c_void_p * cnt)()
            api.GetAttributesAtIndex(fn, ATTR_FN_INDEX, arr)
            out: list[tuple[Any, ...]] = []
            for attr in arr:
                if api.IsStringAttribute(attr):
                    kl = C.c_uint()
                    vl = C.c_uint()
                    kp = api.GetStringAttributeKind(attr, C.byref(kl))
                    vp = api.GetStringAttributeValue(attr, C.byref(vl))
                    ks = kp[: kl.value] if kp else b""
                    vs = vp[: vl.value] if vp else b""
                    if ks not in IGNORABLE_FN_STR_ATTRS:
                        out.append(("s", ks, vs))
                elif api.IsTypeAttribute(attr):
                    k = int(api.GetEnumAttributeKind(attr))
                    out.append(("t", k, type_str(api.GetTypeAttributeValue(attr))))
                else:
                    k = int(api.GetEnumAttributeKind(attr))
                    if k not in ignorable_fn_enum_kinds:
                        v = int(api.GetEnumAttributeValue(attr)) if api.IsEnumAttribute(attr) else -1
                        out.append(("e", k, v))
            out.sort()
            return tuple(out)

        def callsite_fn_attrs_sig(call_inst: Any) -> str:
            """Return canonical signature of non-ignorable callsite function-level attributes."""
            cnt = api.GetCallSiteAttributeCount(call_inst, ATTR_FN_INDEX)
            if cnt == 0:
                return ""
            arr = (C.c_void_p * cnt)()
            api.GetCallSiteAttributes(call_inst, ATTR_FN_INDEX, arr)
            out: list[str] = []
            for attr in arr:
                if api.IsStringAttribute(attr):
                    kl = C.c_uint()
                    vl = C.c_uint()
                    kp = api.GetStringAttributeKind(attr, C.byref(kl))
                    vp = api.GetStringAttributeValue(attr, C.byref(vl))
                    ks = (kp[: kl.value] if kp else b"").decode("utf-8", "replace")
                    vs = (vp[: vl.value] if vp else b"").decode("utf-8", "replace")
                    out.append(f"s:{ks}={vs}")
                elif api.IsTypeAttribute(attr):
                    k = int(api.GetEnumAttributeKind(attr))
                    out.append(f"t:{k}:{type_str(api.GetTypeAttributeValue(attr))}")
                else:
                    k = int(api.GetEnumAttributeKind(attr))
                    if k not in ignorable_cs_fn_enum_kinds:
                        v = int(api.GetEnumAttributeValue(attr)) if api.IsEnumAttribute(attr) else -1
                        out.append(f"e:{k}:{v}")
            if not out:
                return ""
            out.sort()
            return "CSATTR(" + ",".join(out) + ")"

        def callsite_abi_attrs(call_inst: Any, n_args: int) -> tuple[tuple[int, tuple[tuple[str, int, int], ...]], ...]:
            out: list[tuple[int, tuple[tuple[str, int, int], ...]]] = []
            for idx in (0, ATTR_FN_INDEX, *range(1, n_args + 1)):
                cnt = api.GetCallSiteAttributeCount(call_inst, idx)
                if cnt == 0:
                    continue
                arr = (C.c_void_p * cnt)()
                api.GetCallSiteAttributes(call_inst, idx, arr)
                sub: list[tuple[str, int, int]] = []
                has_sret_byval = False
                align_val: int | None = None
                for attr in arr:
                    if api.IsEnumAttribute(attr):
                        k = int(api.GetEnumAttributeKind(attr))
                        if k in abi_enum_kinds or k == noreturn_kind:
                            sub.append(("e", k, int(api.GetEnumAttributeValue(attr))))
                        elif k == align_kind:
                            align_val = int(api.GetEnumAttributeValue(attr))
                    elif api.IsTypeAttribute(attr):
                        k = int(api.GetEnumAttributeKind(attr))
                        if k in abi_type_kinds:
                            has_sret_byval = True
                            sub.append(("t", k, int(api.GetTypeAttributeValue(attr))))
                if idx >= 1 and has_sret_byval and align_val is not None:
                    sub.append(("e", int(align_kind), align_val))
                if sub:
                    sub.sort()
                    out.append((idx, tuple(sub)))
            return tuple(out)

        def callee_decl_attrs(
            callee_fn: Any,
            n_cargs: int,
        ) -> tuple[tuple[int, tuple[tuple[Any, ...], ...]], ...]:
            key = (int(callee_fn), n_cargs)
            cached = callee_decl_attrs_cache.get(key)
            if cached is not None:
                return cached
            out: list[tuple[int, tuple[tuple[Any, ...], ...]]] = []
            n_fixed = min(n_cargs, int(api.CountParams(callee_fn)))
            for idx in (0, *range(1, n_fixed + 1)):
                sub = abi_attrs_at(callee_fn, idx)
                if sub:
                    out.append((idx, sub))
            cnt = api.GetAttributeCountAtIndex(callee_fn, ATTR_FN_INDEX)
            if cnt:
                arr = (C.c_void_p * cnt)()
                api.GetAttributesAtIndex(callee_fn, ATTR_FN_INDEX, arr)
                fn_sub: list[tuple[Any, ...]] = []
                for attr in arr:
                    if api.IsEnumAttribute(attr):
                        k = int(api.GetEnumAttributeKind(attr))
                        if k in callee_decl_fn_enum_kinds:
                            fn_sub.append(("e", k, int(api.GetEnumAttributeValue(attr))))
                    elif api.IsStringAttribute(attr):
                        kl = C.c_uint()
                        vl = C.c_uint()
                        kp = api.GetStringAttributeKind(attr, C.byref(kl))
                        vp = api.GetStringAttributeValue(attr, C.byref(vl))
                        ks = kp[: kl.value] if kp else b""
                        if ks in CALLEE_DECL_FN_STR_ATTRS or ks.startswith(CALLEE_DECL_FN_STR_PREFIXES):
                            vs = vp[: vl.value] if vp else b""
                            fn_sub.append(("s", ks, vs))
                if fn_sub:
                    fn_sub.sort()
                    out.append((ATTR_FN_INDEX, tuple(fn_sub)))
            res = tuple(out)
            callee_decl_attrs_cache[key] = res
            return res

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

        def exact_fn_attrs(fn: Any) -> tuple[tuple[Any, ...], ...]:
            return tuple(
                sorted(
                    item
                    for item in safe_fn_attrs(fn)
                    if (item[0] == "e" and item[1] in exact_fn_enum_kinds)
                    or (item[0] == "s" and item[1] in EXACT_FN_STR_ATTRS)
                )
            )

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

        def is_single_gpr_type(ty: Any) -> bool:
            tk = int(api.GetTypeKind(ty))
            if tk == TK_POINTER:
                return True
            if tk == TK_INTEGER and int(api.GetIntTypeWidth(ty)) <= 64:
                return True
            return False

        def is_reg_return_type(ty: Any) -> bool:
            tk = int(api.GetTypeKind(ty))
            if tk == TK_VOID or is_single_gpr_type(ty):
                return True
            if tk == TK_STRUCT and not api.IsPackedStruct(ty):
                nel = int(api.CountStructElementTypes(ty))
                if 1 <= nel <= 2:
                    el_tys = (C.c_void_p * nel)()
                    api.GetStructElementTypes(ty, el_tys)
                    return all(is_single_gpr_type(el_tys[i]) for i in range(nel))
            return False

        def fn_has_stack_pass_param(target_fn: Any, n_params: int) -> bool:
            for pi in range(n_params):
                for kind in stack_pass_kinds:
                    if api.GetEnumAttributeAtIndex(target_fn, pi + 1, kind):
                        return True
            return False

        def frame_sensitive_budget_ok(target_fn: Any, orig_ptys: Any, n_orig: int, diff_params: list[Any]) -> bool:
            """Return True only when every parameter and return fits in target GPRs without spilling."""
            if int(api.GetFunctionCallConv(target_fn)) not in (0, 8):
                return False
            ret_ty = api.GetReturnType(api.GlobalGetValueType(target_fn))
            if not is_reg_return_type(ret_ty):
                return False
            gprs = 0
            for pi in range(n_orig):
                for kind in stack_pass_kinds:
                    if api.GetEnumAttributeAtIndex(target_fn, pi + 1, kind):
                        return False
                if not is_single_gpr_type(orig_ptys[pi]):
                    return False
                is_sret = bool(api.GetEnumAttributeAtIndex(target_fn, pi + 1, sret_kind))
                if not is_sret or sret_uses_gpr:
                    gprs += 1
            for dp in diff_params:
                if not is_single_gpr_type(dp[0]):
                    return False
                gprs += 1
            return gprs <= max_ra_gprs

        def use_compares_or_converts_addr(user: Any, depth: int = 0, visited: set[int] | None = None) -> bool:
            if depth > 16:
                return True
            uid = int(user)
            if visited is None:
                visited = set()
            if uid in visited:
                return False
            visited.add(uid)
            if api.IsAInstruction(user):
                return int(api.GetInstructionOpcode(user)) in (OP_ICMP, OP_PTRTOINT)
            if api.IsAConstantExpr(user):
                if int(api.GetConstOpcode(user)) in (OP_ICMP, OP_PTRTOINT):
                    return True
                u = api.GetFirstUse(user)
                while u:
                    if use_compares_or_converts_addr(api.GetUser(u), depth + 1, visited):
                        return True
                    u = api.GetNextUse(u)
                return False
            if api.IsAConstant(user) and not api.IsAGlobalVariable(user):
                u = api.GetFirstUse(user)
                while u:
                    if use_compares_or_converts_addr(api.GetUser(u), depth + 1, visited):
                        return True
                    u = api.GetNextUse(u)
            return False

        # Collect cold (minsize), local (internal/private, non-comdat) functions.
        ir_size, auto_excluded = _detect_auto_excluded_functions(api, libllvm_path, mod)
        excluded = frozenset(exclude_functions) | auto_excluded
        candidates: list[tuple[str, Any, bool]] = []
        fn_addr_info: dict[int, tuple[bool, bool]] = {}
        skipped_addr_taken = 0
        skipped_linkage_or_comdat = 0
        skipped_excluded = 0
        fn = api.GetFirstFunction(mod)
        while fn:
            if not api.IsDeclaration(fn) and api.GetEnumAttributeAtIndex(fn, ATTR_FN_INDEX, minsize_kind):
                fn_name = value_name(fn)
                if fn_name in excluded:
                    skipped_excluded += 1
                    fn = api.GetNextFunction(fn)
                    continue
                linkage = api.GetLinkage(fn)
                has_comdat = bool(api.GetComdat(fn))
                if linkage not in (LINK_INTERNAL, LINK_PRIVATE) or has_comdat:
                    skipped_linkage_or_comdat += 1
                else:
                    addr_taken = False
                    addr_compared = False
                    called_by_hot = False
                    use = api.GetFirstUse(fn)
                    while use:
                        user = api.GetUser(use)
                        is_direct_call = (
                            bool(api.IsAInstruction(user))
                            and int(api.GetInstructionOpcode(user)) == OP_CALL
                            and api.GetCalledValue(user) == fn
                            and sum(1 for oi in range(api.GetNumOperands(user)) if api.GetOperand(user, oi) == fn) == 1
                        )
                        if not is_direct_call:
                            addr_taken = True
                            if not addr_compared and use_compares_or_converts_addr(user):
                                addr_compared = True
                        else:
                            caller_bb = api.GetInstructionParent(user)
                            caller_fn = api.GetBasicBlockParent(caller_bb)
                            if not api.GetEnumAttributeAtIndex(caller_fn, ATTR_FN_INDEX, minsize_kind):
                                called_by_hot = True
                        use = api.GetNextUse(use)
                    fn_addr_info[int(fn)] = (addr_taken, addr_compared)
                    candidates.append((fn_name, fn, called_by_hot))
            fn = api.GetNextFunction(fn)

        candidates.sort(key=lambda item: item[0])

        # Lazily print the full module IR once (one ModuleSlotTracker pass, < 1s) when switch cases or
        # canonical text verification need printed IR, avoiding O(N_fns * N_module) PrintValueToString calls.
        module_fn_texts_cache: dict[str, str] | None = None

        def get_fn_text(fn_name: str, target_fn: Any) -> str | None:
            nonlocal module_fn_texts_cache
            if module_fn_texts_cache is None:
                module_fn_texts_cache = _index_module_fn_texts(print_module())
            text = module_fn_texts_cache.get(fn_name)
            if text is None:
                text = print_val(target_fn)
            return text

        def canonicalize(
            fn_name: str,
            target_fn: Any,
        ) -> tuple[bytes, list[tuple[str, Any, Any, Any, int]], int, bool, int, list[tuple[Any, int, int, str | None]]] | None:
            fty = api.GlobalGetValueType(target_fn)
            if api.IsFunctionVarArg(fty) or api.HasPersonalityFn(target_fn):
                return None
            sec = api.GetSection(target_fn)
            if sec:
                return None
            gc = api.GetGC(target_fn)
            if gc:
                return None
            if non_ignorable_fn_attrs(target_fn):
                return None
            n_params = int(api.CountParams(target_fn))
            ret_ty = api.GetReturnType(fty)
            ptys = (C.c_void_p * n_params)() if n_params else None
            if n_params:
                api.GetParamTypes(fty, ptys)
            cc = int(api.GetFunctionCallConv(target_fn))
            sig = [
                f"cc={cc}",
                f"al={api.GetAlignment(target_fn)}",
                f"fn={exact_fn_attrs(target_fn)}",
                f"ret={type_str(ret_ty)}{abi_attrs_at(target_fn, 0)}",
            ]
            val_ids: dict[int, str] = {}
            for pi in range(n_params):
                val_ids[int(api.GetParam(target_fn, pi))] = f"$P{pi}"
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

            vid = 0
            inst_count = 0
            for bb in bbs:
                inst = api.GetFirstInstruction(bb)
                while inst:
                    inst_count += 1
                    if api.GetTypeKind(api.TypeOf(inst)) != TK_VOID:
                        val_ids[int(inst)] = f"$V{vid}"
                        vid += 1
                    inst = api.GetNextInstruction(inst)
            if inst_count < min_insts:
                return None

            skel: list[str] = ["|".join(sig)]
            slots: list[tuple[str, Any, Any, Any, int]] = []
            inst_meta: list[tuple[Any, int, int, str | None]] = []
            has_frame_sensitive = False
            switch_texts_iter: Any = None

            for bi, bb in enumerate(bbs):
                skel.append(f"B{bi}:")
                inst = api.GetFirstInstruction(bb)
                while inst:
                    op = int(api.GetInstructionOpcode(inst))
                    if op in UNSUPPORTED_OPCODES:
                        return None
                    ity = api.TypeOf(inst)
                    toks = [f"{op}:{type_str(ity)}"]
                    if op == OP_ICMP:
                        toks.append(f"p{api.GetICmpPredicate(inst)}")
                        if api.GetICmpSameSign(inst):
                            toks.append("ss")
                    elif op == OP_FCMP:
                        toks.append(f"p{api.GetFCmpPredicate(inst)}")
                        toks.append(f"fmf{api.GetFastMathFlags(inst)}")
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
                        toks.append(f"nw{api.GEPGetNoWrapFlags(inst)}")
                    elif op in (OP_EXTRACTVALUE, OP_INSERTVALUE):
                        ni = int(api.GetNumIndices(inst))
                        idxs = api.GetIndices(inst)
                        toks.append("i" + ",".join(str(idxs[k]) for k in range(ni)))
                    elif op == OP_SHUFFLEVECTOR:
                        nm = int(api.GetNumMaskElements(inst))
                        toks.append("m" + ",".join(str(api.GetMaskValue(inst, k)) for k in range(nm)))
                    elif op in (OP_ADD, OP_SUB, OP_MUL, OP_SHL, OP_TRUNC):
                        toks.append(f"f{api.GetNUW(inst)}{api.GetNSW(inst)}")
                    elif op in (OP_UDIV, OP_SDIV, OP_LSHR, OP_ASHR):
                        if api.GetExact(inst):
                            toks.append("ex")
                    elif op == OP_OR:
                        if api.GetIsDisjoint(inst):
                            toks.append("dj")
                    elif op == OP_ZEXT:
                        if api.GetNNeg(inst):
                            toks.append("nn")
                    elif op in (OP_FADD, OP_FSUB, OP_FMUL, OP_FDIV, OP_FREM, OP_SELECT, OP_FNEG):
                        fmf = api.GetFastMathFlags(inst)
                        if fmf:
                            toks.append(f"fmf{fmf}")
                    elif op == OP_SWITCH and _include_switch_cases_in_hash:
                        if switch_texts_iter is None:
                            fn_txt = get_fn_text(fn_name, target_fn)
                            parsed_fn = _extract_logical_body(fn_txt) if fn_txt else None
                            if parsed_fn is None:
                                return None
                            sw_lines = [
                                ln
                                for _, blines in parsed_fn[1]
                                for ln in blines
                                if ln.startswith("switch ")
                            ]
                            switch_texts_iter = iter(sw_lines)
                        sw_line = next(switch_texts_iter, None)
                        if sw_line is None:
                            return None
                        sw_cases = _parse_switch_case_constants(sw_line)
                        if sw_cases is None or len(sw_cases) != int(api.GetNumOperands(inst)) - 2:
                            return None
                        toks.append("sw(" + ",".join(sw_cases) + ")")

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
                        cs_fn_sig = callsite_fn_attrs_sig(inst)
                        if cs_fn_sig:
                            toks.append(cs_fn_sig)
                        fmf = api.GetFastMathFlags(inst)
                        if fmf:
                            toks.append(f"fmf{fmf}")
                        if api.IsAIntrinsicInst(inst):
                            is_intr = True
                            callee_fn = cv
                            iname = value_name(cv)
                            if iname in FRAME_SENSITIVE_INTRINSIC_PREFIXES or iname.startswith(
                                tuple(p + "." for p in FRAME_SENSITIVE_INTRINSIC_PREFIXES)
                            ):
                                has_frame_sensitive = True
                            toks.append("intr:" + iname)
                        else:
                            nops = int(api.GetNumOperands(inst))
                            for oi in range(nops - 1, -1, -1):
                                if api.GetOperand(inst, oi) == cv:
                                    callee_oi = oi
                                    break

                    inst_meta.append((inst, op, callee_oi, val_ids.get(int(inst))))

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
                                    pks.append(f"{ib_id}:$G({type_str(vty)})")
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
                                    callee_name = value_name(ov)
                                    # LLVM drops `strictfp` on indirect call sites inside non-`strictfp` functions on bitcode roundtrip.
                                    if (
                                        callee_name in auto_excluded
                                        or _is_handler_installer_or_fork_callee(ir_size, callee_name)
                                        or int(api.GlobalGetValueType(ov)) != int(cfty)
                                        or int(api.GetFunctionCallConv(ov)) != int(api.GetInstructionCallConv(inst))
                                        or bool(
                                            strictfp_kind
                                            and api.GetEnumAttributeAtIndex(ov, ATTR_FN_INDEX, strictfp_kind)
                                        )
                                    ):
                                        oks.append(f"C({int(ov)})")
                                    else:
                                        slots.append(("callee", api.TypeOf(ov), ov, inst, oi))
                                        cd_attrs = callee_decl_attrs(ov, n_cargs)
                                        oks.append(f"$CAL({cd_attrs})" if cd_attrs else "$CAL")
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
                                or (
                                    op == OP_GEP
                                    and oi > 0
                                    and (oi >= 2 or api.GetTypeKind(api.GetGEPSourceElementType(inst)) == TK_STRUCT)
                                )
                            )
                            if not imm_locked and vk == VK_CONST_INT and api.GetIntTypeWidth(vty) <= 64:
                                slots.append(("int", vty, ov, inst, oi))
                                oks.append(f"$I({type_str(vty)})")
                            elif not imm_locked and vk in (VK_GLOBAL_VAR, VK_GLOBAL_ALIAS, VK_CONST_EXPR, VK_FUNCTION):
                                slots.append(("global", vty, ov, inst, oi))
                                oks.append(f"$G({type_str(vty)})")
                            else:
                                oks.append(f"K({vk},{int(ov)})")
                        toks.append("o(" + ",".join(oks) + ")")
                    skel.append(" ".join(toks))
                    inst = api.GetNextInstruction(inst)

            digest = hashlib.blake2b("\n".join(skel).encode(), digest_size=16).digest()
            return digest, slots, inst_count, has_frame_sensitive, n_params, inst_meta

        def canonical_text_fingerprint(
            member: tuple[str, Any, bool, list[tuple[str, Any, Any, Any, int]], int, bool, int, list[tuple[Any, int, int, str | None]]],
            slot_mask_by_si: dict[int, str],
        ) -> tuple[str, tuple[str, ...]] | None:
            """Deny-by-default canonical text fingerprint of header + every instruction."""
            fn_name, target_fn, _, slots, inst_count, _, _, inst_meta = member
            raw_fn = get_fn_text(fn_name, target_fn)
            if raw_fn is None:
                return None
            parsed = _extract_logical_body(raw_fn)
            if parsed is None:
                return None
            header_line, blocks = parsed
            hdr = _normalize_fn_header(header_line)
            if hdr is None:
                return None
            norm_header, param_names = hdr

            # Build per-instruction masked-operand lookup: inst_ptr -> {op_idx: "$M<id>"}
            inst_masks: dict[int, dict[int, str]] = collections.defaultdict(dict)
            for si, mtag in slot_mask_by_si.items():
                _, _, _, inst_ptr, op_idx = slots[si]
                inst_masks[int(inst_ptr)][op_idx] = mtag

            # Flatten logical instruction lines and build exact SSA/label renumbering map.
            ssa_map: dict[str, str] = {}
            unnamed_param_count = 0
            for pi, pname in enumerate(param_names):
                ssa_map[pname] = f"$P{pi}"
                if pname.startswith("%") and pname[1:].isdigit():
                    unnamed_param_count += 1
            flat_insts: list[tuple[int, str]] = []
            # When the entry block is unnamed, LLVM numbers it `%<unnamed_param_count>`.
            for bi, (lbl, blines) in enumerate(blocks):
                if lbl is not None:
                    ssa_map[lbl] = f"$B{bi}"
                elif bi == 0:
                    ssa_map[f"%{unnamed_param_count}"] = "$B0"
                for ln in blines:
                    flat_insts.append((bi, ln))
            if len(flat_insts) != inst_count:
                return None

            for idx, (_, ln) in enumerate(flat_insts):
                _, _, _, lhs_id = inst_meta[idx]
                m_lhs = _LHS_DEF_RE.match(ln)
                if m_lhs and lhs_id is not None:
                    ssa_map[m_lhs.group(1)] = lhs_id

            norm_lines: list[str] = []
            prev_bi = -1
            for idx, (bi, ln) in enumerate(flat_insts):
                if bi != prev_bi:
                    norm_lines.append(f"$B{bi}:")
                    prev_bi = bi
                inst_ptr, op, callee_oi, lhs_id = inst_meta[idx]
                cs_fn_sig = callsite_fn_attrs_sig(inst_ptr) if op == OP_CALL else ""
                norm_ln = _normalize_inst_text(
                    ln,
                    op,
                    lhs_id,
                    ssa_map,
                    inst_masks.get(int(inst_ptr), {}),
                    callee_oi,
                    cs_fn_sig,
                )
                if norm_ln is None:
                    return None
                norm_lines.append(norm_ln)
            return norm_header, tuple(norm_lines)

        groups_map: dict[
            bytes,
            list[
                tuple[
                    str,
                    Any,
                    bool,
                    list[tuple[str, Any, Any, Any, int]],
                    int,
                    bool,
                    int,
                    list[tuple[Any, int, int, str | None]],
                ]
            ],
        ] = collections.defaultdict(list)
        for name, target_fn, called_by_hot in candidates:
            res = canonicalize(name, target_fn)
            if res is not None:
                digest, slots, inst_count, has_fs, n_params, inst_meta = res
                groups_map[digest].append((name, target_fn, called_by_hot, slots, inst_count, has_fs, n_params, inst_meta))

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
                inst = api.GetFirstInstruction(bb)
                while inst:
                    nxt = api.GetNextInstruction(inst)
                    api.InstructionEraseFromParent(inst)
                    inst = nxt
            for bb in bbs:
                api.DeleteBasicBlock(bb)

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

        def copy_abi_attrs_to_fn(src_fn: Any, dst_fn: Any, n_orig: int) -> None:
            for idx in (0, *range(1, n_orig + 1)):
                for item in abi_attrs_at(src_fn, idx):
                    if item[0] == "e":
                        api.AddAttributeAtIndex(dst_fn, idx, api.CreateEnumAttribute(ctx, item[1], item[2]))
                    else:
                        api.AddAttributeAtIndex(dst_fn, idx, api.CreateTypeAttribute(ctx, item[1], item[2]))

        def copy_abi_attrs_to_call(src_fn: Any, call_inst: Any, n_orig: int) -> None:
            for idx in (0, *range(1, n_orig + 1)):
                for item in abi_attrs_at(src_fn, idx):
                    if item[0] == "e":
                        api.AddCallSiteAttribute(call_inst, idx, api.CreateEnumAttribute(ctx, item[1], item[2]))
                    else:
                        api.AddCallSiteAttribute(call_inst, idx, api.CreateTypeAttribute(ctx, item[1], item[2]))

        def copy_callee_decl_attrs_to_call(callee_fn: Any, call_inst: Any) -> None:
            n_cargs = int(api.GetNumOperands(call_inst)) - 1
            for idx, sub in callee_decl_attrs(callee_fn, n_cargs):
                existing_align = 0
                if 1 <= idx <= n_cargs:
                    cnt = api.GetCallSiteAttributeCount(call_inst, idx)
                    if cnt:
                        arr = (C.c_void_p * cnt)()
                        api.GetCallSiteAttributes(call_inst, idx, arr)
                        for attr in arr:
                            if api.IsEnumAttribute(attr) and int(api.GetEnumAttributeKind(attr)) == align_kind:
                                existing_align = int(api.GetEnumAttributeValue(attr))
                                break
                for item in sub:
                    if item[0] == "e":
                        if item[1] == align_kind and existing_align >= item[2]:
                            continue
                        api.AddCallSiteAttribute(call_inst, idx, api.CreateEnumAttribute(ctx, item[1], item[2]))
                    elif item[0] == "t":
                        api.AddCallSiteAttribute(call_inst, idx, api.CreateTypeAttribute(ctx, item[1], item[2]))
                    else:
                        api.AddCallSiteAttribute(
                            call_inst, idx, api.CreateStringAttribute(ctx, item[1], len(item[1]), item[2], len(item[2]))
                        )

        def sanitize_spliced_call(call_inst: Any, keep_tail: bool) -> None:
            """Strip non-ABI return/param attrs, ignorable callsite fn attrs, and unsafe tail markers."""
            if not keep_tail:
                api.SetTailCall(call_inst, TCK_NONE)
            n_cargs = int(api.GetNumOperands(call_inst)) - 1
            for idx in (0, ATTR_FN_INDEX, *range(1, n_cargs + 1)):
                cnt = api.GetCallSiteAttributeCount(call_inst, idx)
                if cnt == 0:
                    continue
                arr = (C.c_void_p * cnt)()
                api.GetCallSiteAttributes(call_inst, idx, arr)
                if idx == ATTR_FN_INDEX:
                    # `callsite_fn_attrs_sig` already requires every non-ignorable
                    # function-level callsite attribute (e.g. `nobuiltin`, `noreturn`,
                    # `convergent`, `strictfp`, and string/type attrs) to match across
                    # all merged members; only strip ignorable hints/assumptions.
                    for attr in arr:
                        if not api.IsStringAttribute(attr) and not api.IsTypeAttribute(attr):
                            k = int(api.GetEnumAttributeKind(attr))
                            if k in ignorable_cs_fn_enum_kinds:
                                api.RemoveCallSiteEnumAttribute(call_inst, idx, k)
                    continue
                has_sret_byval = False
                if idx >= 1:
                    for attr in arr:
                        if api.IsTypeAttribute(attr) and int(api.GetEnumAttributeKind(attr)) in abi_type_kinds:
                            has_sret_byval = True
                            break
                for attr in arr:
                    if api.IsStringAttribute(attr):
                        kl = C.c_uint()
                        kp = api.GetStringAttributeKind(attr, C.byref(kl))
                        if kp and kl.value:
                            api.RemoveCallSiteStringAttribute(call_inst, idx, kp, kl.value)
                    elif api.IsTypeAttribute(attr):
                        k = int(api.GetEnumAttributeKind(attr))
                        if k not in abi_type_kinds:
                            api.RemoveCallSiteEnumAttribute(call_inst, idx, k)
                    else:
                        k = int(api.GetEnumAttributeKind(attr))
                        keep = k in abi_enum_kinds or (idx >= 1 and has_sret_byval and k == align_kind)
                        if not keep:
                            api.RemoveCallSiteEnumAttribute(call_inst, idx, k)

        rauw_map: dict[int, Any] = {}
        deferred_delete: list[Any] = []
        merged_groups = 0
        merged_fns = 0
        merged_addr_taken_fns = 0
        k0_rauw_fns = 0
        k0_addr_taken_thunk_fns = 0
        skipped_unprofitable = 0
        skipped_k_cap = 0
        skipped_returnaddress = 0
        skipped_text_mismatch = 0
        group_id = 0

        def resolve_val(val: Any) -> Any:
            cur = val
            while int(cur) in rauw_map:
                cur = rauw_map[int(cur)]
            return cur

        def compute_diff_params(members: list[Any]) -> list[tuple[Any, tuple[Any, ...], list[int]]]:
            rep_slots = members[0][3]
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
            return diff_params

        for raw_members in ordered_groups:
            if any(int(m[1]) in rauw_map for m in raw_members):
                continue

            # Deny-by-default canonical text verification before any merge.
            # Mask only slots that actually differ across the bucket, then partition by exact canonical text.
            initial_diffs = compute_diff_params(raw_members)
            slot_mask_by_si: dict[int, str] = {}
            for p_off, (_, _, slot_indices) in enumerate(initial_diffs):
                for si in slot_indices:
                    slot_mask_by_si[si] = f"$M{p_off}"

            text_subgroups: dict[tuple[str, tuple[str, ...]], list[Any]] = collections.defaultdict(list)
            unparsed = 0
            for m in raw_members:
                fp = canonical_text_fingerprint(m, slot_mask_by_si)
                if fp is None:
                    unparsed += 1
                else:
                    text_subgroups[fp].append(m)

            if unparsed > 0 or len(text_subgroups) > 1:
                skipped_text_mismatch += 1

            for members in sorted(
                (sg for sg in text_subgroups.values() if len(sg) >= 2),
                key=lambda sg: sg[0][0],
            ):
                if any(int(m[1]) in rauw_map for m in members):
                    continue
                _, rep_fn, _, rep_slots, inst_count, has_frame_sensitive, n_orig, _ = members[0]
                diff_params = compute_diff_params(members)

                k = len(diff_params)
                if k > max_k:
                    skipped_k_cap += 1
                    continue

                fty = api.GlobalGetValueType(rep_fn)
                ret_ty = api.GetReturnType(fty)
                orig_ptys = (C.c_void_p * n_orig)() if n_orig else []
                if n_orig:
                    api.GetParamTypes(fty, orig_ptys)

                any_addr_taken = any(fn_addr_info.get(int(m[1]), (False, False))[0] for m in members)

                # For k == 0 non-address-taken groups, never RAUW a cold function directly called by a hot
                # (non-minsize) function, so hot functions remain bit-for-bit unchanged in IR and machine code.
                if k == 0 and not any_addr_taken and any(m[2] for m in members):
                    cold_only_members = [m for m in members if not m[2]]
                    if len(cold_only_members) < 2:
                        continue
                    members = cold_only_members
                    _, rep_fn, _, rep_slots, inst_count, has_frame_sensitive, n_orig, _ = members[0]
                    fty = api.GlobalGetValueType(rep_fn)
                    ret_ty = api.GetReturnType(fty)
                    orig_ptys = (C.c_void_p * n_orig)() if n_orig else []
                    if n_orig:
                        api.GetParamTypes(fty, orig_ptys)

                member_uses_rauw = [
                    k == 0 and (not fn_addr_info.get(int(m[1]), (False, False))[0]) and (not m[2])
                    for m in members
                ]
                n_thunks = sum(1 for use_rauw in member_uses_rauw if not use_rauw)

                if has_frame_sensitive and n_thunks > 0 and not frame_sensitive_budget_ok(rep_fn, orig_ptys, n_orig, diff_params):
                    skipped_returnaddress += 1
                    continue

                n_mem = len(members)
                if k > 0 and (n_mem - 1) * inst_count <= n_mem * (2 + k):
                    skipped_unprofitable += 1
                    continue
                if k == 0 and n_thunks > 0 and (n_mem - 1) * inst_count <= n_thunks * 2:
                    skipped_unprofitable += 1
                    continue

                # Determine per-call instruction whether every member had identical `tail` kind.
                all_tail_by_idx: dict[int, bool] = {}
                for idx, (inst_ptr, op, _, _) in enumerate(members[0][7]):
                    if op == OP_CALL:
                        rep_tck = int(api.GetTailCallKind(inst_ptr))
                        all_same_tail = rep_tck != TCK_NONE and all(
                            int(api.GetTailCallKind(m[7][idx][0])) == rep_tck for m in members[1:]
                        )
                        all_tail_by_idx[int(inst_ptr)] = all_same_tail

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
                api.SetUnnamedAddress(merged_fn, UNNAMED_ADDR_GLOBAL)
                api.SetFunctionCallConv(merged_fn, cc)
                rep_align = int(api.GetAlignment(rep_fn))
                if rep_align:
                    api.SetAlignment(merged_fn, rep_align)

                common_attrs = safe_fn_attrs(members[0][1])
                for m in members[1:]:
                    common_attrs &= safe_fn_attrs(m[1])
                common_attrs.add(("e", int(minsize_kind), 0))
                apply_fn_attrs(merged_fn, common_attrs)
                copy_abi_attrs_to_fn(rep_fn, merged_fn, n_orig)

                for pi in range(n_orig):
                    api.ReplaceAllUsesWith(api.GetParam(rep_fn, pi), api.GetParam(merged_fn, pi))

                callee_decl_copies: list[tuple[Any, Any]] = []
                for p_off, (_, _, slot_indices) in enumerate(diff_params):
                    new_param = api.GetParam(merged_fn, n_orig + p_off)
                    for si in slot_indices:
                        slot_kind, _, orig_val, inst_ptr, op_idx = rep_slots[si]
                        if slot_kind == "callee":
                            callee_decl_copies.append((orig_val, inst_ptr))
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
                        if int(api.GetInstructionOpcode(inst)) == OP_CALL:
                            sanitize_spliced_call(inst, keep_tail=all_tail_by_idx.get(int(inst), False))
                        inst = api.GetNextInstruction(inst)
                    bb = api.GetNextBasicBlock(bb)

                for orig_callee, inst_ptr in callee_decl_copies:
                    copy_callee_decl_attrs_to_call(orig_callee, inst_ptr)

                for bb in rep_bbs:
                    api.RemoveBasicBlockFromParent(bb)
                    api.AppendExistingBasicBlock(merged_fn, bb)

                thunk_arg_keys = [
                    tuple(int(resolve_val(dp[1][mi])) for dp in diff_params)
                    for mi in range(n_mem)
                ]
                thunk_arg_counts = collections.Counter(
                    thunk_arg_keys[mi] for mi in range(n_mem) if not member_uses_rauw[mi]
                )

                thunk_can_tail = not fn_has_stack_pass_param(rep_fn, n_orig)
                for mi, (_, mf, _, _, _, _, _, _) in enumerate(members):
                    m_addr_taken, m_addr_compared = fn_addr_info.get(int(mf), (False, False))
                    if mi > 0:
                        clear_function_body(mf)
                    api.SetSubprogram(mf, None)
                    if member_uses_rauw[mi]:
                        api.ReplaceAllUsesWith(mf, merged_fn)
                        rauw_map[int(mf)] = merged_fn
                        deferred_delete.append(mf)
                        k0_rauw_fns += 1
                    else:
                        if m_addr_taken:
                            merged_addr_taken_fns += 1
                            if k == 0:
                                k0_addr_taken_thunk_fns += 1
                        if m_addr_compared or (m_addr_taken and thunk_arg_counts[thunk_arg_keys[mi]] > 1):
                            api.SetUnnamedAddress(mf, UNNAMED_ADDR_NONE)
                        entry = api.AppendBasicBlockInContext(ctx, mf, b"entry")
                        api.PositionBuilderAtEnd(builder, entry)
                        call_args = [api.GetParam(mf, pi) for pi in range(n_orig)] + [
                            resolve_val(dp[1][mi]) for dp in diff_params
                        ]
                        carg_arr = (C.c_void_p * len(call_args))(*call_args) if call_args else None
                        call_inst = api.BuildCall2(builder, new_fty, merged_fn, carg_arr, len(call_args), b"")
                        api.SetInstructionCallConv(call_inst, cc)
                        if thunk_can_tail:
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
        api.DisposeBuilder(builder)

        if api.WriteBitcodeToFile(mod, os.fsencode(output_bc)) != 0:
            raise RuntimeError(f"failed to write bitcode: {output_bc}")

        return {
            "pass": "merge-similar-cold",
            "max_k": max_k,
            "merged_groups": merged_groups,
            "merged_fns": merged_fns,
            "merged_addr_taken_fns": merged_addr_taken_fns,
            "k0_rauw_fns": k0_rauw_fns,
            "k0_addr_taken_thunk_fns": k0_addr_taken_thunk_fns,
            "skipped_addr_taken": skipped_addr_taken,
            "skipped_linkage_or_comdat": skipped_linkage_or_comdat,
            "skipped_excluded": skipped_excluded,
            "skipped_unprofitable": skipped_unprofitable,
            "skipped_k_cap": skipped_k_cap,
            "skipped_returnaddress": skipped_returnaddress,
            "skipped_text_mismatch": skipped_text_mismatch,
        }
    finally:
        if mod:
            api.DisposeModule(mod)
        api.ContextDispose(ctx)


def _read_exclude_functions(path: pathlib.Path | None) -> frozenset[str]:
    """A list that cannot be read is an error that names it, which main
    reports on one escaped line."""
    if path is None:
        return frozenset()
    try:
        lines = path.read_text(encoding="utf-8", errors="surrogateescape").splitlines()
    except OSError as error:
        raise RuntimeError(f"could not read --exclude-functions list: {path}: {error.strerror or error}") from error
    return frozenset(line for line in lines if line.strip())


def _json_line(summary: dict) -> str:
    """`summary` as one JSON line, as in ir_size.py and as
    `runner.json_result` writes it: every "##[" is written as "##\\u005b",
    because the summary holds function names from the bitcode and the
    pipeline copies this script's stdout to the CI log as it comes."""
    return json.dumps(summary, sort_keys=True).replace("##[", "##\\u005b") + "\n"


def _display_rule() -> Callable[[str], str]:
    """The rule for showing outside text on one line, `ir_helpers.display_line`, as
    in ir_size.py. The error names outside text, such as the --libllvm path,
    and the pipeline copies this script's stderr to the terminal as it comes,
    so a line break in it must not start a line of its own. The script runs by
    its path, so it finds the `scripts` package from its own place, and only
    on the error path, which keeps a normal run's imports as they are."""
    root = str(pathlib.Path(__file__).resolve().parents[2])
    if root not in sys.path:
        sys.path.insert(0, root)
    from scripts.split_opt.ir_helpers import display_line

    return display_line


def _pipeline_cancelled() -> type[BaseException]:
    root = str(pathlib.Path(__file__).resolve().parents[2])
    if root not in sys.path:
        sys.path.insert(0, root)
    from scripts.split_opt.ir_helpers import PipelineCancelled

    return PipelineCancelled


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Merge structurally identical cold functions in LLVM bitcode.")
    parser.add_argument("--libllvm", required=True, type=pathlib.Path)
    parser.add_argument("--max-k", type=int, default=32)
    parser.add_argument("--min-insts", type=int, default=3)
    parser.add_argument("--exclude-functions", type=pathlib.Path, default=None)
    parser.add_argument("input_bc", type=pathlib.Path)
    parser.add_argument("output_bc", type=pathlib.Path)
    args = parser.parse_args(argv)
    try:
        summary = merge_similar_cold(
            args.libllvm,
            args.input_bc,
            args.output_bc,
            max_k=args.max_k,
            min_insts=args.min_insts,
            exclude_functions=_read_exclude_functions(args.exclude_functions),
        )
    except (OSError, RuntimeError, _pipeline_cancelled()) as error:
        display = _display_rule()
        sys.stderr.write(f"ir_merge_similar: {display(str(error))}\n")
        return 1
    sys.stdout.write(_json_line(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
