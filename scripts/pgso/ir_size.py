#!/usr/bin/env python3
"""Size passes for PGSO bitcode, run through the pinned LLVM C library.

    ir_size.py --libllvm <libLLVM.dylib> outline-helpers <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> sparse-constants <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> overlay-constants <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> overlay-pointer-constants <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> zero-fill-globals <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> compact-error-names <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> expand-constant-exprs <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> swap-compares <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> widen-constants <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> check-outlined <in.bc>
    ir_size.py --libllvm <libLLVM.dylib> dropped-outputs <in.bc>
    ir_size.py --libllvm <libLLVM.dylib> minsize-functions <in.bc> <out.json>
    ir_size.py --libllvm <libLLVM.dylib> no-outline <in.bc> <out.bc> --functions <names.txt>
    ir_size.py --libllvm <libLLVM.dylib> opt-size <in.bc> <out.bc> --functions <names.txt>
    ir_size.py --libllvm <libLLVM.dylib> name-functions <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> tail-merge-strings <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> cold-memops [--min-bytes N] [--fixed-helpers] [--max-helper-bytes N] [--min-helper-uses N] <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> compress-cold-rodata [--exclude-functions <names.txt>] [--max-chunk-bytes N] <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> cold-arm64-scheduling [--exclude-functions <names.txt>] <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> cold-frame-pointer [--mode {non-leaf,all}] <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> zeroext-i16 <in.bc> <out.bc>
    ir_size.py --libllvm <libLLVM.dylib> run-passes --pass <name> [--pass <name> ...] <in.bc> <out.bc>

outline-helpers marks small shared std helpers as noinline: the allocator's
slice free, remap, and aligned allocation, the writer's write, writeAll,
writeByte, and allocating writer setup and teardown, the byte list's append,
every list's teardown, slice equality and prefix checks, case-insensitive
ASCII equality, and the Io mutex's lock and unlock.
Zig inlines them at thousands of call sites (free alone at about
11,000 in fx); one out-of-line copy per instantiation keeps the same checks,
poisoning, and calls. Run it on the emitted bitcode, before instrumentation,
so training and profile use see the same inlining.

sparse-constants rewrites copies from mostly undefined internal constants
into stores of their defined scalar leaves. Zig materializes `return error.X`
from a function returning a large `E!T` as a constant `{ T undef, code,
padding undef }` copied into the result. Copying undefined bytes is refined
by leaving the destination bytes unchanged, so only the defined bytes are
stored. A constant with too many defined bytes for that, such as the default
value of a large struct, whose leaves are almost all zero, is copied instead
as a zero fill of the copied bytes followed by stores of its nonzero leaves.
Run `opt -passes=globaldce,verify` afterwards to drop dead constants.

overlay-constants packs the mostly undefined internal constants that are
still referenced, the same `return error.X` results plus `return null` results
`{ T undef, i8 0 }`, into one shared constant. They are `unnamed_addr`, so
only their contents matter, and an undefined byte may hold any value: two
constants can overlap wherever neither defines a byte the other defines
differently. Each keeps its alignment and its full size inside the blob and
becomes an alias of its offset, so every reference stays its own symbol. A
constant that hot code uses, or one small enough for codegen to expand its
copies into stores, never gets another constant's nonzero byte in its
undefined bytes, so those copies still read zeros and compile as before.
Constants that hold relocated pointers, compare or convert their address,
live in a named section, are thread-local, or are listed in llvm.used stay as
they are. Run it after sparse-constants, then `opt -passes=globaldce,verify`.

expand-constant-exprs rebuilds each constant expression an instruction uses
as an operand, such as `getelementptr (i8, ptr @g, i64 16)`, as an
instruction of its own. LLVM's IR outliner does not see constants nested in
a constant expression when it matches regions, so two regions that differ
only in an instruction's constant, one with 16 and one with 8898, can share a
parameter that also replaces the nested 16: the second region then reads
`@g + 8898`. With the expressions rebuilt as instructions, every constant is
an operand the outliner compares. Run it on the outliner's input right
before `opt -passes=iroutliner`, with no pass between that could fold them
back.
PHI nodes, landing pads, call targets, and intrinsic calls keep their
expressions: the outliner never moves an intrinsic call or a PHI's incoming
constant into a region, and a call target must stay a direct callee.

swap-compares rewrites each greater-than comparison, such as `icmp ugt %a,
%b`, as the less-than comparison with its operands swapped, `icmp ult %b,
%a`, keeping its flags and debug location. LLVM's IR outliner matches the two
forms as one region by reversing the operands it compares, but it passes the
reversed region's operands to the outlined function in their original order,
so that region computes `a < b` instead of `a > b`. A PGSO build of the
current source turned a skill file read's bounds check around this way and
panicked on the first chunk. With no greater-than comparison left, the
outliner matches only comparisons written the same way. Run it on the
outliner's input right before `opt -passes=iroutliner`, after
expand-constant-exprs.

widen-constants rebuilds each i1 and i16 integer constant an instruction uses
as an operand, such as the `i1 true` in `call void @f(i1 true)`, as a trunc of
an i8 or i32 constant. When regions differ in a constant, LLVM's IR outliner
passes it as a parameter and replaces every use of the first region's constant
in the outlined function, including the constant each exit returns to tell the
caller where to continue: i1 for two exits, i16 for more. A region that passes
`true` where the first passed `false` then returns `true` from the `false`
exit, and the caller takes the other branch. A PGSO build of the unit tests
took a slash menu test's `orelse` panic this way on a non-null result. With
those constants rebuilt, the outliner only passes them as i8 and i32
parameters, which no exit returns. PHI incoming constants keep their
constants: rebuilding one at the end of its incoming block turns it into a
value the region must hand back, and the outliner then sometimes drops that
store. check-outlined catches a PHI constant that becomes an exit's value.
Intrinsic arguments that must be immediate, assume-like intrinsics, inline
asm, GEP indices, and switch cases also keep their constants. Run it on the
outliner's input right before `opt -passes=iroutliner`, after swap-compares.
The LLVM bug is https://github.com/llvm/llvm-project/issues/239125.

check-outlined fails when an outlined function holds a constant expression
that the outliner rebuilt from a parameter: an instruction LLVM named
`constexpr`, or a constant expression with a non-constant operand. It also
fails when an outlined function returns something other than a constant,
because each exit returns its own constant, and when it has a block other
than its entry that nothing branches to (see dropped-outputs). After
expand-constant-exprs and widen-constants the first two should not exist, so
a hit is a form these guards do not cover.

dropped-outputs prints, as JSON, each outlined function with a block other
than its entry that nothing branches to, and the functions that call it.
When two regions store the same outputs in two different ways, LLVM's IR
outliner needs a switch to pick the stores, but it builds the switch only
when the stored outputs differ, and the release build skips the assertion
that catches the case. The stores are left in blocks nothing branches to, so
each caller reads its output uninitialized. A transformed unit test read a
garbage error code this way. Nothing else the outliner builds is
unreachable. The pipeline marks those callers `nooutline` and outlines
again. The LLVM bug is https://github.com/llvm/llvm-project/issues/239126.

minsize-functions writes the names of the defined functions, and of those
that carry `minsize`, to a JSON file. Profile use marks the functions it
judges cold `minsize`.

name-functions gives each defined private function internal linkage. Zig
emits every function private, and a private function has no symbol in the
object, so a link that orders by symbol cannot place it. Internal linkage
generates the same code and keeps a local symbol, which the final link strips.

no-outline adds `nooutline` to the defined functions listed one per line in
the --functions file. The IR outliner and llc's machine outliner both skip
such functions, so their code stays in place instead of moving into shared
helpers elsewhere in the binary. It fails when no listed function is defined.

opt-size adds `optsize` (never `minsize`) to the defined functions listed one
per line in the --functions file. Linux uses it after profile use on the cold
startup functions whose profile records were removed, so they compile for size
at -Os without minsize codegen or cold-memops rewriting, while keeping the
profile-use input identical to instrumentation. It fails when no listed
function is defined.

cold-arm64-scheduling updates `target-features` on defined `minsize` functions
to set `-use-postra-scheduler` and `+disable-latency-sched-heuristic`. On Linux
arm64 (`generic` CPU), the post-RA scheduler reorders instructions inside cold
blocks before the machine outliner runs, breaking outlineable sequences; hot
`-O2` and exempted `optsize` functions lack `minsize` and stay untouched.

Every command prints a JSON summary on stdout and exits nonzero when the
input cannot be read. outline-helpers also fails when no allocator free helper
matches, because that means std naming changed and the pass went stale.
"""
from __future__ import annotations

import argparse
import bisect
import collections
import ctypes as C
import json
import os
import pathlib
import re
import struct
import sys
import zlib
from collections.abc import Callable

OUT_OF_LINE_HELPERS = (
    r"mem\.Allocator\.free(?:__func_\d+)?",
    r"mem\.Allocator\.(?:remap|allocBytesAligned)__func_\d+",
    r"Io\.Writer\.(?:writeAll|write|writeByte|Allocating\.deinit|Allocating\.initCapacity)",
    r"array_list\.Aligned\(u8,null\)\.appendSlice",
    r"array_list\.Aligned\(.*\)\.deinit",
    r"mem\.eql__func_\d+",
    r"mem\.startsWith(?:__func_\d+)?",
    r"ascii\.eqlIgnoreCase",
    r"Io\.Mutex\.(?:lock|lockUncancelable|unlock)",
)

MIN_CONSTANT_BYTES = 32
MAX_DEFINED_BYTES = 128
MAX_LEAVES = 16
MEMCPY_SITE_BYTES = 16
STORE_BYTES = 8
# sparse-constants: a constant too large for leaf stores alone, such as a
# struct's default value, is copied as a zero fill plus stores of its nonzero
# leaves, at most this many and this many bytes.
ZERO_FILL_COPY_MAX_LEAVES = 128
ZERO_FILL_COPY_MAX_BYTES = 512
MEMSET_SITE_BYTES = 16
# overlay-constants: at most this share of a member's bytes may be defined
# and nonzero, and members below OVERLAY_GUARD_BYTES (the largest copy
# AArch64 expands into stores in size-optimized code) keep zeros in their
# undefined bytes.
OVERLAY_MAX_NONZERO_SHARE = 0.25
OVERLAY_GUARD_BYTES = 64
OVERLAY_MAX_ALIGN = 16
OVERLAY_BLOB = b"pgso.overlaid_constants"
OVERLAY_PTR_BLOB = b"pgso.overlaid_ptr_constants"
OVERLAY_PTR_MIN_BYTES = 16
OVERLAY_PTR_MIN_UNDEF_BYTES = 16
OVERLAY_PTR_MAX_FILL_BYTES = 512
OVERLAY_PTR_MAX_PROBES = 64
OVERLAY_PTR_RESERVED_NAMES = ("__zig_error_name_table",)
INFLATE_ONCE_SYMBOL = b"__pgso_inflate_once"
INFLATE_ONCE_RO_SYMBOL = b"__pgso_inflate_once_ro"
PATCH_PTRS_SYMBOL = b"__pgso_patch_ptrs"
COMPRESS_MIN_SAVINGS_BYTES = 128
# compress-cold-rodata: chunked raw-deflate compression of cold-only strings,
# non-relocated constants, and data-pointer tables into page-aligned zero-fill
# `.bss` pools marked read-only via `mprotect` on first use. 64 KiB max raw
# chunk keeps worst single-chunk inflation under 0.5 ms while retaining ~93% of
# 1-blob savings.
COLD_RODATA_MAX_CHUNK_BYTES = 65536
COLD_RODATA_PTR_CHUNK_HEADROOM = 8192
COLD_RODATA_MIN_CONST_BYTES = 16
COLD_RODATA_MAX_ALIGN = 16
COLD_RODATA_PAGE_ALIGN_DARWIN = 16384
COLD_RODATA_PAGE_ALIGN_ELF = 65536
COLD_RODATA_PAGE_ALIGN_ELF_X86_64 = 4096
COLD_RODATA_SECTION_DARWIN = b"__DATA,__pgso_rodata,zerofill"
COLD_RODATA_SECTION_ELF = b".bss.pgso_rodata"
_I32_MIN = -(1 << 31)
_I32_MAX = (1 << 31) - 1
VOID = 0
# zero-fill-globals: writable globals at least this large whose nonzero
# defined bytes fit in ZERO_FILL_MAX_STORED_BYTES move to zero-fill.
ZERO_FILL_MIN_BYTES = 4096
ZERO_FILL_MAX_STORED_BYTES = 64
ZERO_FILL_MAX_STORES = 8
# cold-memops: inside minsize functions, rewrite non-volatile constant-length
# llvm.memcpy / llvm.memmove / llvm.memset intrinsics strictly longer than this
# many bytes into nobuiltin libc calls so codegen does not unroll them inline.
COLD_MEMOP_MIN_BYTES = 16
COLD_MEMOP_MAX_HELPER_BYTES = 128
COLD_MEMOP_MIN_HELPER_USES = 24
COLD_MEMOP_HELPER_CHUNK_BYTES = 64
COLD_MEMOP_HELPER_PREFIX = "__pgso_cold_"
PRESERVE_ALL_CALL_CONV = 15
COLD_FRAME_POINTER_MODES = ("non-leaf", "all")
COLD_MEMOP_INTRINSICS = {
    "llvm.memcpy.p0.p0.i64": ("memcpy", False),
    "llvm.memmove.p0.p0.i64": ("memmove", False),
    "llvm.memset.p0.i64": ("memset", True),
}

P = C.c_void_p
STRUCT, ARRAY, INTEGER, POINTER = 10, 11, 8, 12
FLOATS = (1, 2, 3)
EXTERNAL_LINKAGE, INTERNAL_LINKAGE, PRIVATE_LINKAGE = 0, 8, 9
FUNCTION_INDEX = 0xFFFFFFFF
GET_ELEMENT_PTR = 29
PTR_TO_INT, INT_TO_PTR = 39, 40
GLOBAL_UNNAMED_ADDR = 2
ATOMIC_ORDERING_ACQUIRE = 4
INT_EQ = 32
INT_ULT = 36
CASTS = {30: "trunc", 39: "ptrtoint", 40: "inttoptr", 41: "bitcast", 60: "addrspacecast", 69: "ptrtoaddr"}
EXTRACT_ELEMENT, INSERT_ELEMENT, SHUFFLE_VECTOR = 50, 51, 52
EXTRACT_VALUE, INSERT_VALUE = 53, 54
ATOMIC_CMP_XCHG, ATOMIC_RMW = 56, 57
ATOMIC_RMW_XCHG = 0
FREEZE = 68
HANDLER_PASSTHROUGH_OPCODES = frozenset(
    (EXTRACT_ELEMENT, INSERT_ELEMENT, SHUFFLE_VECTOR, EXTRACT_VALUE, INSERT_VALUE, FREEZE)
)
OUTLINED_PREFIX = "outlined_ir_func"

# LLVMIntPredicate and LLVMRealPredicate values: each greater-than predicate
# that LLVM's IR similarity analysis reverses, mapped to its swapped form.
SWAPPED_INT_PREDICATES = {34: 36, 35: 37, 38: 40, 39: 41}  # ugt, uge, sgt, sge
SWAPPED_REAL_PREDICATES = {2: 4, 3: 5, 10: 12, 11: 13}  # ogt, oge, ugt, uge
TRUNC = 30
# widen-constants: the IR outliner's exit selectors are i1 or i16, so those
# constants are rebuilt from constants of these widths.
WIDENED_WIDTHS = {1: 8, 16: 32}
# The intrinsics LLVM calls assume-like, which the IR outliner never moves.
ASSUME_LIKE_INTRINSICS = (
    "llvm.assume",
    "llvm.sideeffect",
    "llvm.pseudoprobe",
    "llvm.dbg.",
    "llvm.invariant.",
    "llvm.lifetime.",
    "llvm.experimental.noalias.scope.decl",
    "llvm.objectsize.",
    "llvm.ptr.annotation.",
    "llvm.var.annotation.",
)


class PassError(Exception):
    pass


def _copy_unchanged(source: pathlib.Path, output: pathlib.Path) -> None:
    """Writes the input bitcode to `output` as it is, for a pass that skips.
    A read or write that fails is a PassError that names the file, which
    main reports on one escaped line."""
    try:
        data = source.read_bytes()
    except OSError as error:
        raise PassError(f"could not read input bitcode: {source}: {error.strerror or error}") from error
    try:
        output.write_bytes(data)
    except OSError as error:
        raise PassError(f"could not write output bitcode: {output}: {error.strerror or error}") from error


class _Skip(Exception):
    pass


class Llvm:
    def __init__(self, library: pathlib.Path) -> None:
        self.library = library
        self.lib = C.CDLL(str(library))
        f = self._fn
        self.ContextCreate = f("LLVMContextCreate", P)
        self.CreateMemBuf = f("LLVMCreateMemoryBufferWithContentsOfFile", C.c_int, C.c_char_p, C.POINTER(P), C.POINTER(C.c_char_p))
        self.ParseBC = f("LLVMParseBitcodeInContext2", C.c_int, P, P, C.POINTER(P))
        self.WriteBC = f("LLVMWriteBitcodeToFile", C.c_int, P, C.c_char_p)
        self.GetDL = f("LLVMGetDataLayoutStr", C.c_char_p, P)
        self.CreateTD = f("LLVMCreateTargetData", P, C.c_char_p)
        self.FirstGlobal = f("LLVMGetFirstGlobal", P, P)
        self.NextGlobal = f("LLVMGetNextGlobal", P, P)
        self.FirstFunction = f("LLVMGetFirstFunction", P, P)
        self.NextFunction = f("LLVMGetNextFunction", P, P)
        self.IsDeclaration = f("LLVMIsDeclaration", C.c_int, P)
        self.GetLinkage = f("LLVMGetLinkage", C.c_int, P)
        self.IsGlobalConstant = f("LLVMIsGlobalConstant", C.c_int, P)
        self.GetInitializer = f("LLVMGetInitializer", P, P)
        self.GlobalValueType = f("LLVMGlobalGetValueType", P, P)
        self.ABISize = f("LLVMABISizeOfType", C.c_ulonglong, P, P)
        self.ABIAlign = f("LLVMABIAlignmentOfType", C.c_uint, P, P)
        self.OffsetOfElement = f("LLVMOffsetOfElement", C.c_ulonglong, P, P, C.c_uint)
        self.TypeOf = f("LLVMTypeOf", P, P)
        self.TypeKind = f("LLVMGetTypeKind", C.c_int, P)
        self.CountStructElems = f("LLVMCountStructElementTypes", C.c_uint, P)
        self.ArrayLen = f("LLVMGetArrayLength2", C.c_ulonglong, P)
        self.ElementType = f("LLVMGetElementType", P, P)
        self.AggElem = f("LLVMGetAggregateElement", P, P, C.c_uint)
        self.IsUndef = f("LLVMIsUndef", C.c_int, P)
        self.IsNull = f("LLVMIsNull", C.c_int, P)
        self.IsConstant = f("LLVMIsConstant", C.c_int, P)
        self.IsAConstantInt = f("LLVMIsAConstantInt", P, P)
        self.IsAConstantFP = f("LLVMIsAConstantFP", P, P)
        self.FirstUse = f("LLVMGetFirstUse", P, P)
        self.NextUse = f("LLVMGetNextUse", P, P)
        self.GetUser = f("LLVMGetUser", P, P)
        self.IsACallInst = f("LLVMIsACallInst", P, P)
        self.CalledValue = f("LLVMGetCalledValue", P, P)
        self.GetValueName2 = f("LLVMGetValueName2", C.c_char_p, P, C.POINTER(C.c_size_t))
        self.GetOperand = f("LLVMGetOperand", P, P, C.c_uint)
        self.ConstZExt = f("LLVMConstIntGetZExtValue", C.c_ulonglong, P)
        self.ConstSExt = f("LLVMConstIntGetSExtValue", C.c_longlong, P)
        self.Int8Ty = f("LLVMInt8TypeInContext", P, P)
        self.Int64Ty = f("LLVMInt64TypeInContext", P, P)
        self.ConstInt = f("LLVMConstInt", P, P, C.c_ulonglong, C.c_int)
        self.CreateBuilder = f("LLVMCreateBuilderInContext", P, P)
        self.PositionBefore = f("LLVMPositionBuilderBefore", None, P, P)
        self.BuildGEP2 = f("LLVMBuildInBoundsGEP2", P, P, P, P, C.POINTER(P), C.c_uint, C.c_char_p)
        self.BuildStore = f("LLVMBuildStore", P, P, P, P)
        self.BuildMemSet = f("LLVMBuildMemSet", P, P, P, P, P, C.c_uint)
        self.SetAlignment = f("LLVMSetAlignment", None, P, C.c_uint)
        self.Erase = f("LLVMInstructionEraseFromParent", None, P)
        self.EnumAttrKind = f("LLVMGetEnumAttributeKindForName", C.c_uint, C.c_char_p, C.c_size_t)
        self.CreateEnumAttr = f("LLVMCreateEnumAttribute", P, P, C.c_uint, C.c_ulonglong)
        self.CreateStringAttr = f("LLVMCreateStringAttribute", P, P, C.c_char_p, C.c_uint, C.c_char_p, C.c_uint)
        self.GetStringAttrAt = f("LLVMGetStringAttributeAtIndex", P, P, C.c_uint, C.c_char_p, C.c_uint)
        self.GetStringAttrValue = f("LLVMGetStringAttributeValue", C.c_void_p, P, C.POINTER(C.c_uint))
        self.RemoveStringAttrAt = f("LLVMRemoveStringAttributeAtIndex", None, P, C.c_uint, C.c_char_p, C.c_uint)
        self.AddAttr = f("LLVMAddAttributeAtIndex", None, P, C.c_uint, P)
        self.AddCallSiteAttr = f("LLVMAddCallSiteAttribute", None, P, C.c_uint, P)
        self.GetEnumAttrAt = f("LLVMGetEnumAttributeAtIndex", P, P, C.c_uint, C.c_uint)
        self.CallSiteEnumAttr = f("LLVMGetCallSiteEnumAttribute", P, P, C.c_uint, C.c_uint)
        self.RemoveEnumAttrAt = f("LLVMRemoveEnumAttributeAtIndex", None, P, C.c_uint, C.c_uint)
        self.RemoveCallSiteEnumAttr = f("LLVMRemoveCallSiteEnumAttribute", None, P, C.c_uint, C.c_uint)
        self.EnumAttrValue = f("LLVMGetEnumAttributeValue", C.c_ulonglong, P)
        self.FirstBlock = f("LLVMGetFirstBasicBlock", P, P)
        self.NextBlock = f("LLVMGetNextBasicBlock", P, P)
        self.FirstInstruction = f("LLVMGetFirstInstruction", P, P)
        self.NextInstruction = f("LLVMGetNextInstruction", P, P)
        self.NumOperands = f("LLVMGetNumOperands", C.c_int, P)
        self.SetOperand = f("LLVMSetOperand", None, P, C.c_uint, P)
        self.IsAConstantExpr = f("LLVMIsAConstantExpr", P, P)
        self.ConstOpcode = f("LLVMGetConstOpcode", C.c_int, P)
        self.IsAPHINode = f("LLVMIsAPHINode", P, P)
        self.IsALandingPad = f("LLVMIsALandingPadInst", P, P)
        self.IsAInvoke = f("LLVMIsAInvokeInst", P, P)
        self.IsACallBr = f("LLVMIsACallBrInst", P, P)
        self.IsACatchSwitchInst = f("LLVMIsACatchSwitchInst", P, P)
        self.IsACatchPadInst = f("LLVMIsACatchPadInst", P, P)
        self.IsACleanupPadInst = f("LLVMIsACleanupPadInst", P, P)
        self.IsAIntrinsic = f("LLVMIsAIntrinsicInst", P, P)
        self.GEPSourceType = f("LLVMGetGEPSourceElementType", P, P)
        self.GEPNoWrapFlags = f("LLVMGEPGetNoWrapFlags", C.c_uint, P)
        self.BuildGEPNoWrap = f("LLVMBuildGEPWithNoWrapFlags", P, P, P, P, C.POINTER(P), C.c_uint, C.c_char_p, C.c_uint)
        self.BuildCast = f("LLVMBuildCast", P, P, C.c_int, P, P, C.c_char_p)
        self.BuildFreeze = f("LLVMBuildFreeze", P, P, P, C.c_char_p)
        self.IsAInstruction = f("LLVMIsAInstruction", P, P)
        self.IsAICmpInst = f("LLVMIsAICmpInst", P, P)
        self.IsAFCmpInst = f("LLVMIsAFCmpInst", P, P)
        self.ICmpPredicate = f("LLVMGetICmpPredicate", C.c_int, P)
        self.FCmpPredicate = f("LLVMGetFCmpPredicate", C.c_int, P)
        self.BuildICmp = f("LLVMBuildICmp", P, P, C.c_int, P, P, C.c_char_p)
        self.BuildFCmp = f("LLVMBuildFCmp", P, P, C.c_int, P, P, C.c_char_p)
        self.ICmpSameSign = f("LLVMGetICmpSameSign", C.c_int, P)
        self.SetICmpSameSign = f("LLVMSetICmpSameSign", None, P, C.c_int)
        self.FastMathFlags = f("LLVMGetFastMathFlags", C.c_uint, P)
        self.SetFastMathFlags = f("LLVMSetFastMathFlags", None, P, C.c_uint)
        self.DebugLoc = f("LLVMInstructionGetDebugLoc", P, P)
        self.SetDebugLoc = f("LLVMInstructionSetDebugLoc", None, P, P)
        self.ReplaceAllUses = f("LLVMReplaceAllUsesWith", None, P, P)
        self.SetValueName2 = f("LLVMSetValueName2", None, P, C.c_char_p, C.c_size_t)
        self.GetUnnamedAddress = f("LLVMGetUnnamedAddress", C.c_int, P)
        self.SetUnnamedAddress = f("LLVMSetUnnamedAddress", None, P, C.c_int)
        self.GetSection = f("LLVMGetSection", C.c_char_p, P)
        self.IsThreadLocal = f("LLVMIsThreadLocal", C.c_int, P)
        self.IsExternallyInitialized = f("LLVMIsExternallyInitialized", C.c_int, P)
        self.GetComdat = f("LLVMGetComdat", P, P)
        self.GetAlignment = f("LLVMGetAlignment", C.c_uint, P)
        self.IsAConstantDataSequential = f("LLVMIsAConstantDataSequential", P, P)
        self.GetAsString = f("LLVMGetAsString", C.c_void_p, P, C.POINTER(C.c_size_t))
        self.GetRawDataValues = f("LLVMGetRawDataValues", C.c_void_p, P, C.POINTER(C.c_size_t))
        self.IntWidth = f("LLVMGetIntTypeWidth", C.c_uint, P)
        self.IsAGlobalValue = f("LLVMIsAGlobalValue", P, P)
        self.InstOpcode = f("LLVMGetInstructionOpcode", C.c_int, P)
        self.InstParent = f("LLVMGetInstructionParent", P, P)
        self.BlockParent = f("LLVMGetBasicBlockParent", P, P)
        self.GetNamedGlobal = f("LLVMGetNamedGlobal", P, P, C.c_char_p)
        self.AddGlobal = f("LLVMAddGlobal", P, P, P, C.c_char_p)
        self.AddAlias2 = f("LLVMAddAlias2", P, P, P, C.c_uint, P, C.c_char_p)
        self.SetInitializer = f("LLVMSetInitializer", None, P, P)
        self.SetGlobalConstant = f("LLVMSetGlobalConstant", None, P, C.c_int)
        self.SetLinkage = f("LLVMSetLinkage", None, P, C.c_int)
        self.ArrayType2 = f("LLVMArrayType2", P, P, C.c_ulonglong)
        self.ConstString = f("LLVMConstStringInContext2", P, P, C.c_char_p, C.c_size_t, C.c_int)
        self.ConstGEP2 = f("LLVMConstInBoundsGEP2", P, P, P, C.POINTER(P), C.c_uint)
        self.DeleteGlobal = f("LLVMDeleteGlobal", None, P)
        self.IsALoadInst = f("LLVMIsALoadInst", P, P)
        self.IsAGEPInst = f("LLVMIsAGetElementPtrInst", P, P)
        self.CountIncoming = f("LLVMCountIncoming", C.c_uint, P)
        self.IncomingValue = f("LLVMGetIncomingValue", P, P, C.c_uint)
        self.IncomingBlock = f("LLVMGetIncomingBlock", P, P, C.c_uint)
        self.BuildPhi = f("LLVMBuildPhi", P, P, P, C.c_char_p)
        self.AddIncoming = f("LLVMAddIncoming", None, P, C.POINTER(P), C.POINTER(P), C.c_uint)
        self.BuildCall2 = f("LLVMBuildCall2", P, P, P, P, C.POINTER(P), C.c_uint, C.c_char_p)
        self.BuildExtractValue = f("LLVMBuildExtractValue", P, P, P, C.c_uint, C.c_char_p)
        self.BuildInsertValue = f("LLVMBuildInsertValue", P, P, P, P, C.c_uint, C.c_char_p)
        self.BuildLoad2 = f("LLVMBuildLoad2", P, P, P, P, C.c_char_p)
        self.BuildSub = f("LLVMBuildSub", P, P, P, P, C.c_char_p)
        self.BuildRet = f("LLVMBuildRet", P, P, P)
        self.BuildBr = f("LLVMBuildBr", P, P, P)
        self.BuildCondBr = f("LLVMBuildCondBr", P, P, P, P, P)
        self.SetOrdering = f("LLVMSetOrdering", None, P, C.c_int)
        self.VoidTy = f("LLVMVoidTypeInContext", P, P)
        self.PositionAtEnd = f("LLVMPositionBuilderAtEnd", None, P, P)
        self.AppendBlock = f("LLVMAppendBasicBlockInContext", P, P, P, C.c_char_p)
        self.AddFunction = f("LLVMAddFunction", P, P, C.c_char_p, P)
        self.FunctionType = f("LLVMFunctionType", P, P, C.POINTER(P), C.c_uint, C.c_int)
        self.StructType = f("LLVMStructTypeInContext", P, P, C.POINTER(P), C.c_uint, C.c_int)
        self.ConstStruct = f("LLVMConstStructInContext", P, P, C.POINTER(P), C.c_uint, C.c_int)
        self.PointerType = f("LLVMPointerTypeInContext", P, P, C.c_uint)
        self.Int16Ty = f("LLVMInt16TypeInContext", P, P)
        self.Int32Ty = f("LLVMInt32TypeInContext", P, P)
        self.GetParam = f("LLVMGetParam", P, P, C.c_uint)
        self.CountParams = f("LLVMCountParams", C.c_uint, P)
        self.GetPoison = f("LLVMGetPoison", P, P)
        self.ConstArray2 = f("LLVMConstArray2", P, P, C.POINTER(P), C.c_ulonglong)
        self.BuildAlloca = f("LLVMBuildAlloca", P, P, P, C.c_char_p)
        self.GetNamedFunction = f("LLVMGetNamedFunction", P, P, C.c_char_p)
        self.EntryBlock = f("LLVMGetEntryBasicBlock", P, P)
        self.ConstNull = f("LLVMConstNull", P, P)
        self.IsAAllocaInst = f("LLVMIsAAllocaInst", P, P)
        self.GetNamedAlias = f("LLVMGetNamedGlobalAlias", P, P, C.c_char_p, C.c_size_t)
        self.AliasTarget = f("LLVMAliasGetAliasee", P, P)
        self.IsAGlobalAlias = f("LLVMIsAGlobalAlias", P, P)
        self.PointerAddressSpace = f("LLVMGetPointerAddressSpace", C.c_uint, P)
        self.IsAFunction = f("LLVMIsAFunction", P, P)
        self.IsAInlineAsm = f("LLVMIsAInlineAsm", P, P)
        self.IsATerminator = f("LLVMIsATerminatorInst", P, P)
        self.IsABranch = f("LLVMIsABranchInst", P, P)
        self.IsAReturn = f("LLVMIsAReturnInst", P, P)
        self.NumArgOperands = f("LLVMGetNumArgOperands", C.c_uint, P)
        self.IntTy = f("LLVMIntTypeInContext", P, P, C.c_uint)
        self.BlockTerminator = f("LLVMGetBasicBlockTerminator", P, P)
        self.NumSuccessors = f("LLVMGetNumSuccessors", C.c_uint, P)
        self.Successor = f("LLVMGetSuccessor", P, P, C.c_uint)
        self.BlockName = f("LLVMGetBasicBlockName", C.c_char_p, P)
        self.IsAArgument = f("LLVMIsAArgument", P, P)
        self.IsAStoreInst = f("LLVMIsAStoreInst", P, P)
        self.IsASwitchInst = f("LLVMIsASwitchInst", P, P)
        self.SwitchCaseValue = f("LLVMGetSwitchCaseValue", P, P, C.c_uint)
        self.GetAllocatedType = f("LLVMGetAllocatedType", P, P)
        self.StoreSize = f("LLVMStoreSizeOfType", C.c_ulonglong, P, P)
        self.IsPoison = f("LLVMIsPoison", C.c_int, P)
        self.IsASelectInst = f("LLVMIsASelectInst", P, P)
        self.BuildSelect = f("LLVMBuildSelect", P, P, P, P, P, C.c_char_p)
        self.BuildZExt = f("LLVMBuildZExt", P, P, P, P, C.c_char_p)
        self.FunctionCallConv = f("LLVMGetFunctionCallConv", C.c_uint, P)
        self.GetNamedIFunc = f("LLVMGetNamedGlobalIFunc", P, P, C.c_char_p, C.c_size_t)
        self.DeleteFunction = f("LLVMDeleteFunction", None, P)
        self.GetTarget = f("LLVMGetTarget", C.c_char_p, P)
        self.SetSection = f("LLVMSetSection", None, P, C.c_char_p)
        self.ConstRealGetDouble = f("LLVMConstRealGetDouble", C.c_double, P, C.POINTER(C.c_int))
        self.IsAGlobalVariable = f("LLVMIsAGlobalVariable", P, P)
        self.GetReturnType = f("LLVMGetReturnType", P, P)
        self.ConstPointerNull = f("LLVMConstPointerNull", P, P)
        self.ConstSExt = f("LLVMConstIntGetSExtValue", C.c_int64, P)
        self.StructElemType = f("LLVMStructGetTypeAtIndex", P, P, C.c_uint)
        self.ConstPtrToInt = f("LLVMConstPtrToInt", P, P, P)
        self.ConstSub = f("LLVMConstSub", P, P, P)
        self.ConstTrunc = f("LLVMConstTrunc", P, P, P)
        self.SetFunctionCallConv = f("LLVMSetFunctionCallConv", None, P, C.c_uint)
        self.SetInstructionCallConv = f("LLVMSetInstructionCallConv", None, P, C.c_uint)
        self.BuildRetVoid = f("LLVMBuildRetVoid", P, P)
        self.TailCallKind = f("LLVMGetTailCallKind", C.c_uint, P)
        self.SetTailCallKind = f("LLVMSetTailCallKind", None, P, C.c_uint)
        self.GetMDKindIDInContext = f("LLVMGetMDKindIDInContext", C.c_uint, P, C.c_char_p, C.c_uint)
        self.GetMetadata = f("LLVMGetMetadata", P, P, C.c_uint)
        self.SetMetadata = f("LLVMSetMetadata", None, P, C.c_uint, P)
        self.GetMDNodeNumOperands = f("LLVMGetMDNodeNumOperands", C.c_uint, P)
        self.GetMDNodeOperands = f("LLVMGetMDNodeOperands", None, P, C.POINTER(P))
        self.IsAMDString = f("LLVMIsAMDString", P, P)
        self.GetAtomicRMWBinOp = f("LLVMGetAtomicRMWBinOp", C.c_int, P)

    def bind_zeroext_i16(self) -> None:
        # Missing optional-pass symbols must not prevent earlier passes from running.
        self.NumOperandBundles = self._fn("LLVMGetNumOperandBundles", C.c_uint, P)
        self.CalledFunctionType = self._fn("LLVMGetCalledFunctionType", P, P)
        self.InstructionCallConv = self._fn("LLVMGetInstructionCallConv", C.c_uint, P)

    def bind_debug_trace_split(self) -> None:
        self.bind_zeroext_i16()
        self.RemoveBlock = self._fn("LLVMRemoveBasicBlockFromParent", None, P)
        self.AppendExistingBlock = self._fn("LLVMAppendExistingBasicBlock", None, P, P)
        self.IsVarArg = self._fn("LLVMIsFunctionVarArg", C.c_int, P)
        self.CountParamTypes = self._fn("LLVMCountParamTypes", C.c_uint, P)
        self.GetParamTypes = self._fn("LLVMGetParamTypes", None, P, C.POINTER(P))
        self.SetSubprogram = self._fn("LLVMSetSubprogram", None, P, P)
        self.GetAttrCountAt = self._fn("LLVMGetAttributeCountAtIndex", C.c_uint, P, C.c_uint)
        self.GetAttrsAt = self._fn("LLVMGetAttributesAtIndex", None, P, C.c_uint, C.POINTER(P))

    def _fn(self, name, res, *args):
        # A library that is not libLLVM, or an LLVM without this function,
        # has no such symbol; say so, not with a traceback.
        try:
            fn = getattr(self.lib, name)
        except AttributeError as error:
            raise PassError(f"{self.library} has no {name}; it is not the libLLVM this pass needs") from error
        fn.restype = res
        fn.argtypes = list(args)
        return fn

    def load(self, path: pathlib.Path):
        ctx = self.ContextCreate()
        buf, msg, mod = P(), C.c_char_p(), P()
        if self.CreateMemBuf(os.fsencode(path), C.byref(buf), C.byref(msg)):
            raise PassError(f"cannot read {path}")
        if self.ParseBC(ctx, buf, C.byref(mod)):
            raise PassError(f"cannot parse bitcode {path}")
        return ctx, mod

    def save(self, mod, path: pathlib.Path) -> None:
        if self.WriteBC(mod, os.fsencode(path)):
            raise PassError(f"cannot write bitcode {path}")

    def copy_unchanged(self, source: pathlib.Path, output: pathlib.Path) -> None:
        _copy_unchanged(source, output)

    def name(self, value) -> str:
        n = C.c_size_t()
        s = self.GetValueName2(value, C.byref(n))
        return s.decode("utf-8", "replace") if s else ""

    def kind(self, attribute: str) -> int:
        raw = attribute.encode()
        return self.EnumAttrKind(raw, len(raw))


def outline_helpers(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    patterns = [re.compile(p) for p in OUT_OF_LINE_HELPERS]
    noinline = llvm.kind("noinline")
    always = llvm.kind("alwaysinline")
    per_pattern = [0] * len(patterns)
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            name = llvm.name(fn)
            index = next((i for i, p in enumerate(patterns) if p.fullmatch(name)), None)
            if index is not None:
                if llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, always):
                    raise PassError(f"helper is alwaysinline: {name}")
                llvm.AddAttr(fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, noinline, 0))
                per_pattern[index] += 1
        fn = llvm.NextFunction(fn)
    if per_pattern[0] == 0:
        raise PassError("no out-of-line helper matched; std naming may have changed")
    llvm.save(mod, output)
    return {
        "pass": "outline-helpers",
        "marked_functions": sum(per_pattern),
        "marked_by_pattern": dict(zip(OUT_OF_LINE_HELPERS, per_pattern)),
    }


def _leaves(llvm: Llvm, td, value, base: int, out: list) -> None:
    if llvm.IsUndef(value):
        return
    ty = llvm.TypeOf(value)
    kind = llvm.TypeKind(ty)
    if kind == STRUCT:
        for i in range(llvm.CountStructElems(ty)):
            _leaves(llvm, td, llvm.AggElem(value, i), base + llvm.OffsetOfElement(td, ty, i), out)
        return
    if kind == ARRAY:
        element = llvm.ElementType(ty)
        stride = llvm.ABISize(td, element)
        count = llvm.ArrayLen(ty)
        if count * stride > 4096 and not llvm.IsNull(value):
            raise _Skip("large defined array")
        for i in range(count):
            item = llvm.AggElem(value, i)
            if not item:
                raise _Skip("unreadable array element")
            _leaves(llvm, td, item, base + i * stride, out)
            if len(out) > MAX_LEAVES:
                raise _Skip("too many defined leaves")
        return
    scalar = (
        (kind == INTEGER and llvm.IsAConstantInt(value))
        or (kind == POINTER and llvm.IsConstant(value))
        or (kind in FLOATS and llvm.IsAConstantFP(value))
    )
    if not scalar:
        raise _Skip(f"unsupported leaf kind {kind}")
    out.append((base, value, llvm.ABISize(td, ty), llvm.ABIAlign(td, ty)))
    if len(out) > MAX_LEAVES or sum(leaf[2] for leaf in out) > MAX_DEFINED_BYTES:
        raise _Skip("too many defined bytes")


def _copy_leaves(llvm: Llvm, td, init, *, ctx=None, byteorder: str | None = None) -> tuple[list, bool]:
    """The leaves a rewritten copy of `init` stores, and whether it zero-fills
    the copied bytes first. A constant within the leaf limits stores every
    defined leaf, zeros included; a larger one stores only its nonzero leaves
    after the zero fill."""
    leaves: list = []
    try:
        _leaves(llvm, td, init, 0, leaves)
        return leaves, False
    except _Skip as skip:
        if str(skip) not in ("too many defined bytes", "too many defined leaves", "large defined array"):
            raise
    leaves = []
    _nonzero_leaves(
        llvm,
        td,
        init,
        0,
        leaves,
        ZERO_FILL_COPY_MAX_LEAVES,
        ZERO_FILL_COPY_MAX_BYTES,
        ctx=ctx,
        byteorder=byteorder,
    )
    return leaves, True


def _datalayout_byteorder(llvm: Llvm, mod) -> str | None:
    dl = llvm.GetDL(mod)
    if not dl:
        return None
    if dl.startswith(b"e"):
        return "little"
    if dl.startswith(b"E"):
        return "big"
    return None


def sparse_constants(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    td = llvm.CreateTD(llvm.GetDL(mod))
    byteorder = _datalayout_byteorder(llvm, mod)
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    builder = llvm.CreateBuilder(ctx)
    align_kind = llvm.kind("align")
    summary = {
        "pass": "sparse-constants",
        "rewritten_constants": 0,
        "zero_filled_constants": 0,
        "rewritten_copies": 0,
        "constant_bytes": 0,
    }
    glob = llvm.FirstGlobal(mod)
    while glob:
        following = llvm.NextGlobal(glob)
        try:
            if llvm.GetLinkage(glob) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE) or not llvm.IsGlobalConstant(glob):
                raise _Skip("not an internal constant")
            init = llvm.GetInitializer(glob)
            if not init:
                raise _Skip("no initializer")
            size = llvm.ABISize(td, llvm.GlobalValueType(glob))
            if size < MIN_CONSTANT_BYTES:
                raise _Skip("small")
            copies = []
            use = llvm.FirstUse(glob)
            if not use:
                raise _Skip("unused")
            while use:
                user = llvm.GetUser(use)
                if not llvm.IsACallInst(user):
                    raise _Skip("non-call use")
                callee = llvm.CalledValue(user)
                if (
                    not llvm.IsAIntrinsic(user)
                    or not callee
                    or not llvm.IsAFunction(callee)
                    or not llvm.name(callee).startswith("llvm.memcpy.p0.p0.")
                    or llvm.NumArgOperands(user) != 4
                ):
                    raise _Skip("non-copy call use")
                if llvm.GetOperand(user, 1) != glob or llvm.GetOperand(user, 0) == glob:
                    raise _Skip("constant is not only the copy source")
                length, volatile = llvm.GetOperand(user, 2), llvm.GetOperand(user, 3)
                if not llvm.IsAConstantInt(length) or not 0 < llvm.ConstZExt(length) <= size:
                    raise _Skip("variable or oversized copy")
                if not llvm.IsAConstantInt(volatile) or llvm.ConstZExt(volatile) != 0:
                    raise _Skip("volatile copy")
                copies.append((user, llvm.ConstZExt(length)))
                use = llvm.NextUse(use)
            leaves, zero_fill = _copy_leaves(llvm, td, init, ctx=ctx, byteorder=byteorder)
            extra = 0
            for _, length in copies:
                if any(offset < length < offset + width for offset, _, width, _ in leaves):
                    raise _Skip("copy splits a defined leaf")
                inside = sum(1 for offset, _, width, _ in leaves if offset + width <= length)
                fill = MEMSET_SITE_BYTES if zero_fill else 0
                extra += max(0, fill + STORE_BYTES * inside - MEMCPY_SITE_BYTES)
            if extra >= size:
                raise _Skip("stores would cost more than the constant")
            for call, length in copies:
                destination = llvm.GetOperand(call, 0)
                attribute = llvm.CallSiteEnumAttr(call, 1, align_kind)
                destination_align = llvm.EnumAttrValue(attribute) if attribute else 1
                llvm.PositionBefore(builder, call)
                if zero_fill:
                    llvm.BuildMemSet(
                        builder, destination, llvm.ConstInt(i8, 0, 0), llvm.ConstInt(i64, length, 0), destination_align
                    )
                for offset, value, width, natural in leaves:
                    if offset + width > length:
                        continue
                    pointer = destination
                    if offset:
                        index = (P * 1)(llvm.ConstInt(i64, offset, 0))
                        pointer = llvm.BuildGEP2(builder, i8, destination, index, 1, b"")
                    store = llvm.BuildStore(builder, value, pointer)
                    alignment = natural
                    while alignment > 1 and (offset % alignment or destination_align % alignment):
                        alignment //= 2
                    llvm.SetAlignment(store, max(alignment, 1))
                llvm.Erase(call)
                summary["rewritten_copies"] += 1
            summary["rewritten_constants"] += 1
            summary["constant_bytes"] += size
            if zero_fill:
                summary["zero_filled_constants"] += 1
        except _Skip:
            pass
        glob = following
    llvm.save(mod, output)
    return summary


def _image(llvm: Llvm, td, value, base: int, image: bytearray, defined: bytearray) -> None:
    """Record the defined bytes of a constant; undefined bytes stay unset."""
    if llvm.IsUndef(value):
        return
    ty = llvm.TypeOf(value)
    size = llvm.ABISize(td, ty)
    if llvm.IsNull(value):
        defined[base:base + size] = b"\1" * size
        return
    kind = llvm.TypeKind(ty)
    if kind == STRUCT:
        for i in range(llvm.CountStructElems(ty)):
            _image(llvm, td, llvm.AggElem(value, i), base + llvm.OffsetOfElement(td, ty, i), image, defined)
        return
    if kind == ARRAY:
        element = llvm.ElementType(ty)
        if llvm.IsAConstantDataSequential(value):
            if llvm.TypeKind(element) != INTEGER or llvm.IntWidth(element) != 8:
                raise _Skip("dense numeric array")
            length = C.c_size_t()
            raw = C.string_at(llvm.GetAsString(value, C.byref(length)), length.value)
            image[base:base + len(raw)] = raw
            defined[base:base + len(raw)] = b"\1" * len(raw)
            return
        stride = llvm.ABISize(td, element)
        for i in range(llvm.ArrayLen(ty)):
            item = llvm.AggElem(value, i)
            if not item:
                raise _Skip("unreadable array element")
            _image(llvm, td, item, base + i * stride, image, defined)
        return
    if kind == INTEGER and llvm.IsAConstantInt(value) and llvm.IntWidth(ty) <= 64:
        width = (llvm.IntWidth(ty) + 7) // 8
        image[base:base + width] = llvm.ConstZExt(value).to_bytes(8, "little")[:width]
        defined[base:base + size] = b"\1" * size
        return
    if kind == POINTER and llvm.IsAConstantExpr(value) and llvm.ConstOpcode(value) == INT_TO_PTR:
        inner = llvm.GetOperand(value, 0)
        if llvm.IsAConstantInt(inner):
            image[base:base + 8] = llvm.ConstZExt(inner).to_bytes(8, "little")
            defined[base:base + 8] = b"\1" * 8
            return
    raise _Skip("relocated or unsupported leaf")


def _address_used(llvm: Llvm, value, depth: int = 0) -> bool:
    """True when a use compares the address or converts it to an integer."""
    use = llvm.FirstUse(value)
    while use:
        user = llvm.GetUser(use)
        if llvm.IsAInstruction(user):
            if llvm.IsAICmpInst(user) or llvm.InstOpcode(user) == PTR_TO_INT:
                return True
        elif llvm.IsAConstantExpr(user) and llvm.ConstOpcode(user) == PTR_TO_INT:
            return True
        elif not llvm.IsAGlobalValue(user) and (depth >= 4 or _address_used(llvm, user, depth + 1)):
            return True
        use = llvm.NextUse(use)
    return False


def _used_by_hot_code(llvm: Llvm, value, minsize: int, depth: int = 0) -> bool:
    use = llvm.FirstUse(value)
    while use:
        user = llvm.GetUser(use)
        if llvm.IsAInstruction(user):
            if not llvm.GetEnumAttrAt(llvm.BlockParent(llvm.InstParent(user)), FUNCTION_INDEX, minsize):
                return True
        elif not llvm.IsAGlobalValue(user) and (depth >= 4 or _used_by_hot_code(llvm, user, minsize, depth + 1)):
            return True
        use = llvm.NextUse(use)
    return False


def _listed_as_used(llvm: Llvm, mod) -> set:
    """Globals that llvm.used or llvm.compiler.used keep; an alias cannot
    stand in for them there."""
    listed = set()
    for name in (b"llvm.used", b"llvm.compiler.used"):
        used = llvm.GetNamedGlobal(mod, name)
        init = llvm.GetInitializer(used) if used else None
        if init:
            for i in range(llvm.NumOperands(init)):
                listed.add(llvm.GetOperand(init, i))
    return listed


def _overlay_members(llvm: Llvm, mod, td, minsize: int) -> list:
    members = []
    listed = _listed_as_used(llvm, mod)
    glob = llvm.FirstGlobal(mod)
    while glob:
        try:
            if glob in listed:
                raise _Skip("listed as used")
            if llvm.GetLinkage(glob) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE) or not llvm.IsGlobalConstant(glob):
                raise _Skip("not an internal constant")
            if llvm.GetUnnamedAddress(glob) != GLOBAL_UNNAMED_ADDR:
                raise _Skip("significant address")
            if llvm.GetSection(glob) or llvm.IsThreadLocal(glob) or llvm.GetComdat(glob) or llvm.IsExternallyInitialized(glob):
                raise _Skip("placed constant")
            size = llvm.ABISize(td, llvm.GlobalValueType(glob))
            align = max(llvm.GetAlignment(glob), 1)
            init = llvm.GetInitializer(glob)
            if not init or size < MIN_CONSTANT_BYTES or align > OVERLAY_MAX_ALIGN or not llvm.FirstUse(glob):
                raise _Skip("not a candidate")
            image, defined = bytearray(size), bytearray(size)
            _image(llvm, td, init, 0, image, defined)
            leaves = [(offset, image[offset]) for offset in range(size) if defined[offset]]
            nonzero = sum(1 for _, byte in leaves if byte)
            if nonzero > OVERLAY_MAX_NONZERO_SHARE * size or _address_used(llvm, glob):
                raise _Skip("dense or address used")
            guarded = size < OVERLAY_GUARD_BYTES or _used_by_hot_code(llvm, glob, minsize)
            members.append((nonzero, size, align, guarded, leaves, glob))
        except _Skip:
            pass
        glob = llvm.NextGlobal(glob)
    # The members with the most nonzero bytes are the hardest to place.
    members.sort(key=lambda m: (-m[0], -m[1], -m[2]))
    return members


def _pack(members: list) -> tuple[bytearray, list[int]]:
    """First fit: each member at the lowest aligned offset where its defined
    bytes agree with the blob and no guarded member's undefined byte would
    receive a nonzero byte."""
    blob, defined, guard = bytearray(), bytearray(), bytearray()
    nonzero_at: list[int] = []
    offsets = []
    for _, size, align, guarded, leaves, _ in members:
        own = {offset: byte for offset, byte in leaves if byte}
        base = 0
        while True:
            end = len(blob)
            ok = all(
                base + offset >= end
                or not (defined[base + offset] and blob[base + offset] != byte)
                and not (byte and guard[base + offset] and not defined[base + offset])
                for offset, byte in leaves
            )
            if ok and guarded:
                i = bisect.bisect_left(nonzero_at, base)
                while ok and i < len(nonzero_at) and nonzero_at[i] < base + size:
                    ok = own.get(nonzero_at[i] - base) == blob[nonzero_at[i]]
                    i += 1
            if ok:
                break
            base += align
        grow = base + size - len(blob)
        if grow > 0:
            blob.extend(bytes(grow))
            defined.extend(bytes(grow))
            guard.extend(bytes(grow))
        for offset, byte in leaves:
            if byte and not (defined[base + offset] and blob[base + offset] == byte):
                bisect.insort(nonzero_at, base + offset)
            blob[base + offset] = byte
            defined[base + offset] = 1
        if guarded:
            mine = {offset for offset, _ in leaves}
            for offset in range(size):
                if offset not in mine:
                    guard[base + offset] = 1
        offsets.append(base)
    return blob, offsets


def _resolve_symbol_fn(llvm: Llvm, mod, symbol: bytes):
    """Returns `(fn, alias_or_none)` for `symbol` (directly or through Zig's
    export alias) if defined in `mod`, else `(None, None)`."""
    fn = llvm.GetNamedFunction(mod, symbol)
    if fn and not llvm.IsDeclaration(fn):
        return fn, None
    alias = llvm.GetNamedAlias(mod, symbol, len(symbol))
    if alias:
        target = llvm.AliasTarget(alias)
        if target and llvm.IsAFunction(target) and not llvm.IsDeclaration(target):
            return target, alias
    return None, None


def _resolve_inflate_once(llvm: Llvm, mod):
    """Returns `(fn, alias_or_none)` for `__pgso_inflate_once` (directly or
    through Zig's export alias) if defined in `mod`, else `(None, None)`."""
    return _resolve_symbol_fn(llvm, mod, INFLATE_ONCE_SYMBOL)


def _find_inflate_once(llvm: Llvm, ctx, mod):
    """Returns `(fn, fn_type)` for `__pgso_inflate_once` if defined in `mod`
    with its expected 5-argument C signature, else `None`."""
    fn, _ = _resolve_inflate_once(llvm, mod)
    if not fn or llvm.CountParams(fn) != 5:
        return None
    ptr, i64 = llvm.PointerType(ctx, 0), llvm.Int64Ty(ctx)
    fn_type = llvm.FunctionType(llvm.VoidTy(ctx), (P * 5)(ptr, ptr, i64, ptr, i64), 5, 0)
    return fn, fn_type


def _find_inflate_once_ro(llvm: Llvm, ctx, mod):
    """Returns `(fn, fn_type)` for `__pgso_inflate_once_ro` if defined in `mod`
    with its expected 8-argument C signature, else `None`."""
    fn, _ = _resolve_symbol_fn(llvm, mod, INFLATE_ONCE_RO_SYMBOL)
    if not fn or llvm.CountParams(fn) != 8:
        return None
    ptr, i64 = llvm.PointerType(ctx, 0), llvm.Int64Ty(ctx)
    fn_type = llvm.FunctionType(
        llvm.VoidTy(ctx),
        (P * 8)(ptr, ptr, i64, i64, ptr, i64, ptr, ptr),
        8,
        0,
    )
    return fn, fn_type


def _find_patch_ptrs(llvm: Llvm, mod):
    """Returns `fn` for `__pgso_patch_ptrs` if defined in `mod` with its
    expected 3-argument `PostInflateFn` C signature, else `None`."""
    fn, _ = _resolve_symbol_fn(llvm, mod, PATCH_PTRS_SYMBOL)
    if not fn or llvm.CountParams(fn) != 3:
        return None
    return fn


def _mark_inflate_once_cold(llvm: Llvm, ctx, mod) -> None:
    """Marks `__pgso_inflate_once`, `__pgso_inflate_once_ro`, and
    `__pgso_patch_ptrs` implementations `minsize`/`optsize`/`cold` while
    keeping their external linkage intact so `public-symbols-before` and
    `public-symbols-after` match across the IR pass pipeline."""
    for symbol in (INFLATE_ONCE_SYMBOL, INFLATE_ONCE_RO_SYMBOL, PATCH_PTRS_SYMBOL):
        fn, _ = _resolve_symbol_fn(llvm, mod, symbol)
        if not fn:
            continue
        for attribute in ("minsize", "optsize", "cold"):
            llvm.AddAttr(fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, llvm.kind(attribute), 0))


def _emit_compressed_blob(
    llvm: Llvm,
    ctx,
    mod,
    raw: bytes,
    compressed: bytes,
    buf_name: bytes,
    z_name: bytes,
    state_name: bytes,
    align: int,
    unnamed_buf: bool = False,
):
    """Creates a zero-initialized `.bss` destination buffer, its raw-deflate
    compressed rodata payload, and its 1-byte atomic state flag."""
    i8 = llvm.Int8Ty(ctx)
    buf_ty = llvm.ArrayType2(i8, len(raw))
    buf = llvm.AddGlobal(mod, buf_ty, buf_name)
    llvm.SetInitializer(buf, llvm.ConstNull(buf_ty))
    llvm.SetLinkage(buf, INTERNAL_LINKAGE)
    llvm.SetAlignment(buf, align)
    if unnamed_buf:
        llvm.SetUnnamedAddress(buf, GLOBAL_UNNAMED_ADDR)

    z_glob = llvm.AddGlobal(mod, llvm.ArrayType2(i8, len(compressed)), z_name)
    llvm.SetInitializer(z_glob, llvm.ConstString(ctx, compressed, len(compressed), 1))
    llvm.SetGlobalConstant(z_glob, 1)
    llvm.SetLinkage(z_glob, INTERNAL_LINKAGE)
    llvm.SetUnnamedAddress(z_glob, GLOBAL_UNNAMED_ADDR)
    llvm.SetAlignment(z_glob, 1)

    state = llvm.AddGlobal(mod, i8, state_name)
    llvm.SetInitializer(state, llvm.ConstInt(i8, 0, 0))
    llvm.SetLinkage(state, INTERNAL_LINKAGE)
    llvm.SetAlignment(state, 1)
    return buf, z_glob, state


def _emit_inflate_guard(
    llvm: Llvm,
    ctx,
    builder,
    fn,
    inflate_fn,
    inflate_fn_type,
    state_glob,
    buf_glob,
    raw_len: int,
    z_glob,
    z_len: int,
    ready_block,
) -> None:
    """Emits an acquire-load fast path and cold `__pgso_inflate_once` call
    branching to `ready_block`."""
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    inflate_block = llvm.AppendBlock(ctx, fn, b"inflate")
    state_val = llvm.BuildLoad2(builder, i8, state_glob, b"")
    llvm.SetAlignment(state_val, 1)
    llvm.SetOrdering(state_val, ATOMIC_ORDERING_ACQUIRE)
    ready = llvm.BuildICmp(builder, INT_EQ, state_val, llvm.ConstInt(i8, 2, 0), b"")
    llvm.BuildCondBr(builder, ready, ready_block, inflate_block)

    llvm.PositionAtEnd(builder, inflate_block)
    args = (P * 5)(
        state_glob,
        buf_glob,
        llvm.ConstInt(i64, raw_len, 0),
        z_glob,
        llvm.ConstInt(i64, z_len, 0),
    )
    llvm.BuildCall2(builder, inflate_fn_type, inflate_fn, args, 5, b"")
    llvm.BuildBr(builder, ready_block)


def overlay_constants(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    td = llvm.CreateTD(llvm.GetDL(mod))
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    members = _overlay_members(llvm, mod, td, llvm.kind("minsize"))
    summary = {
        "pass": "overlay-constants",
        "members": len(members),
        "guarded_members": sum(1 for m in members if m[3]),
        "member_bytes": sum(m[1] for m in members),
        "blob_bytes": 0,
    }
    if members:
        packed, offsets = _pack(members)
        summary["blob_bytes"] = len(packed)
        blob = llvm.AddGlobal(mod, llvm.ArrayType2(i8, len(packed)), OVERLAY_BLOB)
        llvm.SetInitializer(blob, llvm.ConstString(ctx, bytes(packed), len(packed), 1))
        llvm.SetGlobalConstant(blob, 1)
        llvm.SetLinkage(blob, INTERNAL_LINKAGE)
        llvm.SetUnnamedAddress(blob, GLOBAL_UNNAMED_ADDR)
        llvm.SetAlignment(blob, max(m[2] for m in members))
        for (_, _, _, _, _, glob), base in zip(members, offsets):
            index = (P * 1)(llvm.ConstInt(i64, base, 0))
            target = llvm.ConstGEP2(i8, blob, index, 1) if base else blob
            # One alias per member keeps each reference its own symbol, so
            # codegen does not share a blob base across a function's offsets.
            name = llvm.name(glob).encode()
            llvm.SetValueName2(glob, b"", 0)
            alias = llvm.AddAlias2(mod, llvm.GlobalValueType(glob), 0, target, name)
            llvm.SetLinkage(alias, INTERNAL_LINKAGE)
            llvm.SetUnnamedAddress(alias, GLOBAL_UNNAMED_ADDR)
            llvm.ReplaceAllUses(glob, alias)
            llvm.DeleteGlobal(glob)
    summary["saved_bytes"] = summary["member_bytes"] - summary["blob_bytes"]
    llvm.save(mod, output)
    return summary


def _pointer_slots(llvm: Llvm, td, value, base: int, slots: list) -> bool:
    """Fill `slots` with each defined byte (0..255) or 8-byte aligned relocated
    pointer tuple `("ptr", value, byte_index)`. Returns True when at least one
    relocated pointer is seen; raises `_Skip` for unsupported leaves."""
    if llvm.IsUndef(value):
        return False
    ty = llvm.TypeOf(value)
    size = llvm.ABISize(td, ty)
    if llvm.IsNull(value):
        for offset in range(size):
            slots[base + offset] = 0
        return False
    kind = llvm.TypeKind(ty)
    if kind == STRUCT:
        has_ptr = False
        for i in range(llvm.CountStructElems(ty)):
            elem = llvm.AggElem(value, i)
            if not elem:
                raise _Skip("unreadable struct element")
            if _pointer_slots(llvm, td, elem, base + llvm.OffsetOfElement(td, ty, i), slots):
                has_ptr = True
        return has_ptr
    if kind == ARRAY:
        element = llvm.ElementType(ty)
        if llvm.IsAConstantDataSequential(value):
            if llvm.TypeKind(element) != INTEGER or llvm.IntWidth(element) not in (8, 16, 32, 64):
                raise _Skip("unsupported data array")
            length = C.c_size_t()
            raw = C.string_at(llvm.GetRawDataValues(value, C.byref(length)), length.value)
            if len(raw) != size:
                raise _Skip("unexpected raw data size")
            for offset, byte in enumerate(raw):
                slots[base + offset] = byte
            return False
        stride = llvm.ABISize(td, element)
        has_ptr = False
        for i in range(llvm.ArrayLen(ty)):
            elem = llvm.AggElem(value, i)
            if not elem:
                raise _Skip("unreadable array element")
            if _pointer_slots(llvm, td, elem, base + i * stride, slots):
                has_ptr = True
        return has_ptr
    if kind == INTEGER and llvm.IsAConstantInt(value) and llvm.IntWidth(ty) <= 64:
        width = (llvm.IntWidth(ty) + 7) // 8
        raw = llvm.ConstZExt(value).to_bytes(8, "little")[:width]
        for offset, byte in enumerate(raw):
            slots[base + offset] = byte
        for offset in range(width, size):
            slots[base + offset] = 0
        return False
    if kind == POINTER:
        if llvm.PointerAddressSpace(ty) != 0 or size != 8:
            raise _Skip("non-default pointer")
        if llvm.IsAConstantExpr(value) and llvm.ConstOpcode(value) == INT_TO_PTR:
            inner = llvm.GetOperand(value, 0)
            if llvm.IsAConstantInt(inner) and llvm.IntWidth(llvm.TypeOf(inner)) <= 64:
                raw = llvm.ConstZExt(inner).to_bytes(8, "little")
                for offset, byte in enumerate(raw):
                    slots[base + offset] = byte
                return False
        if base % 8 != 0 or not llvm.IsConstant(value):
            raise _Skip("unaligned or non-constant pointer")
        for byte_index in range(8):
            slots[base + byte_index] = ("ptr", value, byte_index)
        return True
    raise _Skip("unsupported leaf")


def _used_by_hot_code_transitive(llvm: Llvm, value, minsize: int) -> bool:
    """True when any instruction reachable through constant expressions or
    globals/aliases belongs to a function without `minsize`, or when reachability
    cannot be bounded safely."""
    stack = [(value, 0)]
    seen: set[int] = set()
    while stack:
        current, depth = stack.pop()
        if current in seen:
            continue
        seen.add(current)
        use = llvm.FirstUse(current)
        while use:
            user = llvm.GetUser(use)
            if llvm.IsAInstruction(user):
                fn = llvm.BlockParent(llvm.InstParent(user))
                if not llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize):
                    return True
            else:
                if depth >= 10:
                    return True
                if llvm.IsAGlobalValue(user) and llvm.GetLinkage(user) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE):
                    return True
                stack.append((user, depth + 1))
            use = llvm.NextUse(use)
    return False


def _prepare_pointer_checks(slots: list) -> tuple[list[tuple[int, tuple]], list[tuple[int, int]], int, int]:
    """Split a slot image into 8-byte pointer checks, byte checks (nonzero
    ahead of zeros so conflicts reject early), and the longest contiguous run
    of defined 8-byte qwords `(run_start_q, run_len_q)`."""
    ptr_checks: list[tuple[int, tuple]] = []
    nonzero_bytes: list[tuple[int, int]] = []
    zero_bytes: list[tuple[int, int]] = []
    size = len(slots)
    n_q = (size + 7) // 8
    q_def = bytearray(n_q)
    offset = 0
    while offset < size:
        item = slots[offset]
        if item is None:
            offset += 1
        elif isinstance(item, tuple):
            ptr_checks.append((offset, item))
            q_def[offset >> 3] = 1
            offset += 8
        elif item:
            nonzero_bytes.append((offset, item))
            q_def[offset >> 3] = 1
            offset += 1
        else:
            zero_bytes.append((offset, item))
            q_def[offset >> 3] = 1
            offset += 1
    best_start, best_len = ptr_checks[0][0] >> 3, 1
    cur_start, cur_len = 0, 0
    for q, is_def in enumerate(q_def):
        if is_def:
            if cur_len == 0:
                cur_start = q
            cur_len += 1
            if cur_len > best_len:
                best_start, best_len = cur_start, cur_len
        else:
            cur_len = 0
    return ptr_checks, nonzero_bytes + zero_bytes, best_start, best_len


def _pack_pointer_members(
    sparse_members: list[tuple],
    dense_members: list[tuple],
) -> tuple[list, list[tuple], int, int]:
    """Pack sparse pointer constants using an 8-byte occupancy bytearray and a
    pointer-value index, then fill remaining empty holes with dense constants."""
    blob: list = []
    occ8 = bytearray()
    ptr_index: dict[int, list[int]] = {}
    placed: list[tuple] = []
    max_align = 8

    def fits(base: int, ptr_checks: list, byte_checks: list) -> bool:
        end = len(blob)
        for offset, pval in ptr_checks:
            pos = base + offset
            if pos < end and occ8[pos >> 3] and blob[pos] != pval:
                return False
        for offset, byte in byte_checks:
            pos = base + offset
            if pos < end and blob[pos] is not None and blob[pos] != byte:
                return False
        return True

    def place(base: int, size: int, ptr_checks: list, byte_checks: list) -> None:
        end = base + size
        if end > len(blob):
            blob.extend([None] * (end - len(blob)))
            need_q = (end + 7) // 8
            if need_q > len(occ8):
                occ8.extend(bytes(need_q - len(occ8)))
        for offset, pval in ptr_checks:
            pos = base + offset
            q = pos >> 3
            if blob[pos] != pval:
                ptr_val = pval[1]
                for sub in range(8):
                    blob[pos + sub] = ("ptr", ptr_val, sub)
                occ8[q] = 1
                ptr_index.setdefault(ptr_val, []).append(q)
        for offset, byte in byte_checks:
            pos = base + offset
            blob[pos] = byte
            occ8[pos >> 3] = 1

    def find_aligned_run(needle: bytes, step_q: int, start_q: int, max_base: int) -> int:
        q = start_q
        while True:
            found = occ8.find(needle, q)
            if found == -1 or found * 8 > max_base:
                return -1
            if found % step_q == 0:
                return found
            q = found + 1

    sparse_members.sort(key=lambda m: (-m[0], -m[1], -m[2]))
    sparse_cursor: dict[tuple[int, int, int], int] = {}
    for _, size, align, slots, glob in sparse_members:
        step = max(align, 8)
        step_q = step >> 3
        ptr_checks, byte_checks, run_q, run_len = _prepare_pointer_checks(slots)
        a_off, a_pval = ptr_checks[0]
        a_q = a_off >> 3
        a_val = a_pval[1]
        chosen = -1

        for q in ptr_index.get(a_val, ())[:OVERLAY_PTR_MAX_PROBES]:
            cand = (q - a_q) * 8
            if cand >= 0 and cand % step == 0 and fits(cand, ptr_checks, byte_checks):
                chosen = cand
                break

        if chosen == -1:
            needle = b"\x00" * run_len
            key = (run_q, run_len, step_q)
            q = max(run_q, sparse_cursor.get(key, run_q))
            probes = 0
            first_miss_q = q
            while probes < OVERLAY_PTR_MAX_PROBES:
                found = occ8.find(needle, q)
                if found == -1:
                    break
                cand = (found - run_q) * 8
                if cand % step == 0:
                    probes += 1
                    if fits(cand, ptr_checks, byte_checks):
                        chosen = cand
                        break
                    if probes == 1:
                        first_miss_q = found
                q = found + 1
            if chosen == -1 and probes == 0:
                sparse_cursor[key] = max(run_q, len(occ8) - run_len + 1)
            elif chosen != -1 and probes > 1:
                sparse_cursor[key] = first_miss_q

        if chosen == -1:
            tail_q = max(a_q, len(occ8) - 256)
            q = tail_q
            probes = 0
            while probes < OVERLAY_PTR_MAX_PROBES:
                found = occ8.find(0, q)
                if found == -1:
                    break
                cand = (found - a_q) * 8
                if cand % step == 0:
                    probes += 1
                    if fits(cand, ptr_checks, byte_checks):
                        chosen = cand
                        break
                q = found + 1

        if chosen == -1:
            chosen = ((len(blob) + step - 1) // step) * step

        place(chosen, size, ptr_checks, byte_checks)
        max_align = max(max_align, step)
        placed.append((glob, chosen, size))

    dense_members.sort(key=lambda m: (-m[0], -m[1]))
    hole_filled = 0
    max_free_q = len(occ8)
    hole_start: dict[tuple[int, int], int] = {}
    blob_len = len(blob)
    for size, align, slots, glob in dense_members:
        limit = blob_len - size
        if limit < 0:
            continue
        step = max(align, 8)
        step_q = step >> 3
        ptr_checks, byte_checks, _, _ = _prepare_pointer_checks(slots)
        a_off, a_pval = ptr_checks[0]
        a_q = a_off >> 3
        a_val = a_pval[1]
        chosen = -1

        for q in ptr_index.get(a_val, ())[:16]:
            cand = (q - a_q) * 8
            if 0 <= cand <= limit and cand % step == 0 and fits(cand, ptr_checks, byte_checks):
                chosen = cand
                break

        if chosen == -1:
            n_q = (size + 7) // 8
            if n_q <= max_free_q:
                key = (n_q, step_q)
                start_q = hole_start.get(key, 0)
                run_q = find_aligned_run(b"\x00" * n_q, step_q, start_q, limit)
                if run_q != -1:
                    chosen = run_q * 8
                    hole_start[key] = run_q + n_q
                else:
                    if step_q == 1:
                        max_free_q = min(max_free_q, n_q - 1)
                    hole_start[key] = len(occ8)

        if chosen != -1:
            place(chosen, size, ptr_checks, byte_checks)
            max_align = max(max_align, step)
            placed.append((glob, chosen, size))
            hole_filled += 1

    return blob, placed, hole_filled, max_align


def overlay_pointer_constants(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    """Packs cold read-only `unnamed_addr` constants that hold relocated pointers
    into one shared constant struct by overlaying `undef` holes, then filling
    remaining holes with small dense pointer constants without growing the blob."""
    ctx, mod = llvm.load(source)
    td = llvm.CreateTD(llvm.GetDL(mod))
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    ptr_ty = llvm.PointerType(ctx, 0)
    summary = {
        "pass": "overlay-pointer-constants",
        "members": 0,
        "hole_filled": 0,
        "member_bytes": 0,
        "blob_bytes": 0,
        "saved_bytes": 0,
    }
    if (
        _datalayout_byteorder(llvm, mod) != "little"
        or llvm.ABISize(td, ptr_ty) != 8
        or llvm.GetNamedGlobal(mod, OVERLAY_PTR_BLOB)
    ):
        llvm.save(mod, output)
        return summary

    minsize = llvm.kind("minsize")
    listed = _listed_as_used(llvm, mod)
    sparse_members = []
    dense_members = []
    glob = llvm.FirstGlobal(mod)
    while glob:
        try:
            if glob in listed:
                raise _Skip("listed as used")
            if llvm.GetLinkage(glob) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE) or not llvm.IsGlobalConstant(glob):
                raise _Skip("not an internal constant")
            if llvm.GetUnnamedAddress(glob) != GLOBAL_UNNAMED_ADDR:
                raise _Skip("significant address")
            if llvm.PointerAddressSpace(llvm.TypeOf(glob)) != 0:
                raise _Skip("nonzero address space")
            if llvm.GetSection(glob) or llvm.IsThreadLocal(glob) or llvm.GetComdat(glob) or llvm.IsExternallyInitialized(glob):
                raise _Skip("placed constant")
            name = llvm.name(glob)
            if name.startswith("pgso.") or name in OVERLAY_PTR_RESERVED_NAMES:
                raise _Skip("reserved constant")
            init = llvm.GetInitializer(glob)
            if not init or not llvm.FirstUse(glob):
                raise _Skip("unused")
            val_ty = llvm.GlobalValueType(glob)
            size = llvm.ABISize(td, val_ty)
            align = max(llvm.GetAlignment(glob), llvm.ABIAlign(td, val_ty), 1)
            if size < OVERLAY_PTR_MIN_BYTES or align > OVERLAY_MAX_ALIGN:
                raise _Skip("size or alignment out of range")
            if _has_alias_user(llvm, glob) or _string_address_used(llvm, glob):
                raise _Skip("alias or address used")
            if _used_by_hot_code_transitive(llvm, glob, minsize):
                raise _Skip("hot constant")
            slots: list = [None] * size
            if not _pointer_slots(llvm, td, init, 0, slots):
                raise _Skip("no relocated pointers")
            undef_bytes = sum(1 for item in slots if item is None)
            if undef_bytes >= OVERLAY_PTR_MIN_UNDEF_BYTES:
                sparse_members.append((size - undef_bytes, size, align, slots, glob))
            elif size <= OVERLAY_PTR_MAX_FILL_BYTES:
                dense_members.append((size, align, slots, glob))
        except _Skip:
            pass
        glob = llvm.NextGlobal(glob)

    blob, placed, hole_filled, max_align = _pack_pointer_members(sparse_members, dense_members)

    member_bytes = sum(item[2] for item in placed)
    if len(placed) >= 2 and len(blob) < member_bytes:
        elems = []
        elem_tys = []
        pos = 0
        blob_len = len(blob)
        while pos < blob_len:
            slot = blob[pos]
            if isinstance(slot, tuple) and slot[0] == "ptr":
                elems.append(slot[1])
                elem_tys.append(ptr_ty)
                pos += 8
            else:
                end = pos
                raw = bytearray()
                while end < blob_len and not (isinstance(blob[end], tuple) and blob[end][0] == "ptr"):
                    raw.append(0 if blob[end] is None else blob[end])
                    end += 1
                elems.append(llvm.ConstString(ctx, bytes(raw), len(raw), 1))
                elem_tys.append(llvm.ArrayType2(i8, len(raw)))
                pos = end
        struct_ty = llvm.StructType(ctx, (P * len(elem_tys))(*elem_tys), len(elem_tys), 1)
        struct_val = llvm.ConstStruct(ctx, (P * len(elems))(*elems), len(elems), 1)
        packed_glob = llvm.AddGlobal(mod, struct_ty, OVERLAY_PTR_BLOB)
        llvm.SetInitializer(packed_glob, struct_val)
        llvm.SetGlobalConstant(packed_glob, 1)
        llvm.SetLinkage(packed_glob, INTERNAL_LINKAGE)
        llvm.SetUnnamedAddress(packed_glob, GLOBAL_UNNAMED_ADDR)
        llvm.SetAlignment(packed_glob, max_align)
        for glob, base, _ in placed:
            index = (P * 1)(llvm.ConstInt(i64, base, 0))
            target = llvm.ConstGEP2(i8, packed_glob, index, 1) if base else packed_glob
            name = llvm.name(glob).encode()
            llvm.SetValueName2(glob, b"", 0)
            alias = llvm.AddAlias2(mod, llvm.GlobalValueType(glob), 0, target, name)
            llvm.SetLinkage(alias, INTERNAL_LINKAGE)
            llvm.SetUnnamedAddress(alias, GLOBAL_UNNAMED_ADDR)
            llvm.ReplaceAllUses(glob, alias)
            llvm.DeleteGlobal(glob)
        summary["members"] = len(placed)
        summary["hole_filled"] = hole_filled
        summary["member_bytes"] = member_bytes
        summary["blob_bytes"] = blob_len
        summary["saved_bytes"] = member_bytes - blob_len

    llvm.save(mod, output)
    return summary


def _append_coalesced_bytes(
    llvm: Llvm,
    ctx,
    byteorder: str,
    raw: bytes,
    base: int,
    out: list,
    max_leaves: int,
    max_bytes: int,
) -> None:
    """Splits contiguous nonzero runs in `raw` into unaligned 8-, 4-, 2-, and
    1-byte integer stores in `byteorder`."""
    widths = (
        (8, llvm.Int64Ty(ctx)),
        (4, llvm.Int32Ty(ctx)),
        (2, llvm.Int16Ty(ctx)),
        (1, llvm.Int8Ty(ctx)),
    )
    n = len(raw)
    i = 0
    while i < n:
        if raw[i] == 0:
            i += 1
            continue
        end = i + 1
        while end < n and raw[end] != 0:
            end += 1
        while i < end:
            rem = end - i
            w, width_ty = next((size, ty) for size, ty in widths if rem >= size)
            word = int.from_bytes(raw[i:i + w], byteorder)
            out.append((base + i, llvm.ConstInt(width_ty, word, 0), w, 1))
            if len(out) > max_leaves or sum(leaf[2] for leaf in out) > max_bytes:
                raise _Skip("too many nonzero bytes")
            i += w


def _nonzero_leaves(
    llvm: Llvm,
    td,
    value,
    base: int,
    out: list,
    max_leaves: int = ZERO_FILL_MAX_STORES,
    max_bytes: int = ZERO_FILL_MAX_STORED_BYTES,
    *,
    ctx=None,
    byteorder: str | None = None,
) -> None:
    """Collects (offset, constant, size, alignment) for each defined nonzero
    scalar in `value`; undefined and zero parts hold nothing to restore."""
    if llvm.IsUndef(value) or llvm.IsNull(value):
        return
    ty = llvm.TypeOf(value)
    kind = llvm.TypeKind(ty)
    if kind == STRUCT:
        for i in range(llvm.CountStructElems(ty)):
            elem = llvm.AggElem(value, i)
            off = base + llvm.OffsetOfElement(td, ty, i)
            _nonzero_leaves(llvm, td, elem, off, out, max_leaves, max_bytes, ctx=ctx, byteorder=byteorder)
        return
    if kind == ARRAY:
        element = llvm.ElementType(ty)
        if (
            ctx is not None
            and byteorder is not None
            and llvm.IsAConstantDataSequential(value)
            and llvm.TypeKind(element) == INTEGER
            and llvm.IntWidth(element) == 8
        ):
            length = C.c_size_t()
            raw = C.string_at(llvm.GetAsString(value, C.byref(length)), length.value)
            _append_coalesced_bytes(llvm, ctx, byteorder, raw, base, out, max_leaves, max_bytes)
            return
        stride = llvm.ABISize(td, element)
        for i in range(llvm.ArrayLen(ty)):
            item = llvm.AggElem(value, i)
            if not item:
                raise _Skip("unreadable array element")
            _nonzero_leaves(llvm, td, item, base + i * stride, out, max_leaves, max_bytes, ctx=ctx, byteorder=byteorder)
        return
    scalar = (
        (kind == INTEGER and llvm.IsAConstantInt(value))
        or (kind == POINTER and llvm.IsConstant(value))
        or (kind in FLOATS and llvm.IsAConstantFP(value))
    )
    if not scalar:
        raise _Skip(f"unsupported leaf kind {kind}")
    out.append((base, value, llvm.ABISize(td, ty), llvm.ABIAlign(td, ty)))
    if len(out) > max_leaves or sum(leaf[2] for leaf in out) > max_bytes:
        raise _Skip("too many nonzero bytes")


def _zero_fill_plan(llvm: Llvm, td, glob):
    if llvm.IsDeclaration(glob) or llvm.IsGlobalConstant(glob):
        return None
    if llvm.GetLinkage(glob) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE):
        return None
    if llvm.IsThreadLocal(glob) or llvm.IsExternallyInitialized(glob) or llvm.GetSection(glob) or llvm.GetComdat(glob):
        return None
    ty = llvm.GlobalValueType(glob)
    size = llvm.ABISize(td, ty)
    initializer = llvm.GetInitializer(glob)
    if size < ZERO_FILL_MIN_BYTES or not initializer or llvm.IsNull(initializer) or llvm.IsUndef(initializer):
        return None
    stores: list = []
    try:
        _nonzero_leaves(llvm, td, initializer, 0, stores)
    except _Skip:
        return None
    # Without a nonzero byte, LLVM already puts the global in zero-fill.
    return (glob, ty, size, stores) if stores else None


def _entry_function(llvm: Llvm, mod):
    """`main`, or the function it aliases: Zig defines the program's `main`
    as an alias of an internal function."""
    entry = llvm.GetNamedFunction(mod, b"main")
    if entry:
        return entry
    alias = llvm.GetNamedAlias(mod, b"main", 4)
    return llvm.IsAFunction(llvm.AliasTarget(alias)) if alias else None


def zero_fill_globals(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    """Moves large writable globals that are almost all zero or undefined to
    zero-fill, which takes no space in the file, and stores their few nonzero
    bytes at the start of `main` instead.

    A writable global with even one nonzero byte in its initializer is
    written out whole. `main` runs before anything else in the program reads
    these globals, and no later pipeline stage evaluates stores back into an
    initializer, so every read sees the same value as before."""
    ctx, mod = llvm.load(source)
    td = llvm.CreateTD(llvm.GetDL(mod))
    summary = {"pass": "zero-fill-globals", "zero_filled_globals": 0, "zero_filled_bytes": 0, "stored_bytes": 0}
    entry_fn = _entry_function(llvm, mod)
    if not entry_fn or llvm.IsDeclaration(entry_fn):
        llvm.save(mod, output)
        summary["skipped"] = "no main"
        return summary
    plans = []
    glob = llvm.FirstGlobal(mod)
    while glob:
        plan = _zero_fill_plan(llvm, td, glob)
        if plan:
            plans.append(plan)
        glob = llvm.NextGlobal(glob)
    if plans:
        i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
        builder = llvm.CreateBuilder(ctx)
        first = llvm.FirstInstruction(llvm.EntryBlock(entry_fn))
        while first and llvm.IsAAllocaInst(first):
            first = llvm.NextInstruction(first)
        if not first:
            raise PassError("main has an empty entry block")
        llvm.PositionBefore(builder, first)
        for glob, ty, size, stores in plans:
            glob_align = llvm.GetAlignment(glob) or llvm.ABIAlign(td, ty) or 1
            llvm.SetInitializer(glob, llvm.ConstNull(ty))
            for offset, value, width, leaf_align in stores:
                index = (P * 1)(llvm.ConstInt(i64, offset, 0))
                address = llvm.BuildGEP2(builder, i8, glob, index, 1, b"")
                store = llvm.BuildStore(builder, value, address)
                off_align = offset & -offset if offset else glob_align
                llvm.SetAlignment(store, max(min(leaf_align, glob_align, off_align), 1))
                summary["stored_bytes"] += width
            summary["zero_filled_globals"] += 1
            summary["zero_filled_bytes"] += size
    llvm.save(mod, output)
    return summary


ERROR_NAME_TABLE = b"__zig_error_name_table"
ERROR_NAME_ENTRY_BYTES = 16
ZEXT = 31
TAIL_CALL_NONE = 0
TAIL_CALL_TAIL = 1
MUST_TAIL = 2


def _clear_tail_call(llvm: Llvm, call) -> None:
    if llvm.TailCallKind(call) == TAIL_CALL_TAIL:
        llvm.SetTailCallKind(call, TAIL_CALL_NONE)


def _users(llvm: Llvm, value) -> list:
    out = []
    use = llvm.FirstUse(value)
    while use:
        out.append(llvm.GetUser(use))
        use = llvm.NextUse(use)
    return out


def _error_names(llvm: Llvm, td, table) -> list[bytes]:
    """Each entry's name: Zig fills the table with (pointer, length) pairs
    into NUL-terminated strings, and leaves entry 0 undefined."""
    ty = llvm.GlobalValueType(table)
    initializer = llvm.GetInitializer(table)
    if (
        llvm.IsDeclaration(table)
        or not llvm.IsGlobalConstant(table)
        or llvm.GetLinkage(table) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE)
        or not initializer
        or llvm.TypeKind(ty) != ARRAY
        or llvm.ABISize(td, llvm.ElementType(ty)) != ERROR_NAME_ENTRY_BYTES
    ):
        raise _Skip("unexpected error name table")
    names = []
    for i in range(llvm.ArrayLen(ty)):
        entry = llvm.AggElem(initializer, i)
        if not entry:
            raise _Skip("unreadable error name entry")
        if llvm.IsUndef(entry):
            names.append(b"")
            continue
        pointer, length = llvm.AggElem(entry, 0), llvm.AggElem(entry, 1)
        string = llvm.IsAGlobalValue(pointer) if pointer else None
        if not string or not length or not llvm.IsAConstantInt(length) or not llvm.IsGlobalConstant(string):
            raise _Skip("error name entry is not a string and length")
        data = llvm.GetInitializer(string)
        if not data or not llvm.IsAConstantDataSequential(data):
            raise _Skip("error name is not constant bytes")
        size = C.c_size_t()
        raw = C.string_at(llvm.GetAsString(data, C.byref(size)), size.value)
        count = llvm.ConstZExt(length)
        if count >= len(raw) or raw[count] != 0:
            raise _Skip("error name is not NUL-terminated")
        names.append(raw[:count])
    if not names:
        raise _Skip("unexpected error name table")
    return names


def _select_arm(llvm: Llvm, inst, value) -> tuple | None:
    """When `inst` is a scalar `select` with `value` as exactly one arm,
    returns `(condition, picks_value_on_true)`, else None."""
    if not llvm.IsASelectInst(inst) or llvm.NumOperands(inst) != 3:
        return None
    cond = llvm.GetOperand(inst, 0)
    cond_type = llvm.TypeOf(cond)
    if llvm.TypeKind(cond_type) != INTEGER or llvm.IntWidth(cond_type) != 1:
        return None
    true_arm, false_arm = llvm.GetOperand(inst, 1), llvm.GetOperand(inst, 2)
    if true_arm == false_arm or value not in (true_arm, false_arm):
        return None
    return cond, true_arm == value


def _length_reads(llvm: Llvm, pointer) -> None:
    """Verifies every use of `pointer` is a 64-bit integer load."""
    for user in _users(llvm, pointer):
        ty = llvm.TypeOf(user)
        if not llvm.IsALoadInst(user) or llvm.TypeKind(ty) != INTEGER or llvm.IntWidth(ty) != 64:
            raise _Skip("error name length used other than by a load")


def _passes_to_length_reader(llvm: Llvm, call, field) -> bool:
    """Whether `call` passes `field` only as arguments of a function defined in
    the module that only loads a 64-bit length from them."""
    if llvm.TailCallKind(call) == MUST_TAIL:
        return False
    callee = llvm.IsAFunction(llvm.CalledValue(call))
    if not callee or llvm.IsDeclaration(callee):
        return False
    arguments = llvm.NumOperands(call) - 1
    if arguments != llvm.CountParams(callee):
        return False
    passed = False
    for i in range(arguments):
        if llvm.GetOperand(call, i) == field:
            passed = True
            try:
                _length_reads(llvm, llvm.GetParam(callee, i))
            except _Skip:
                return False
    return passed


def _passes_to_reader(llvm: Llvm, call, entry) -> bool:
    """Whether `call` passes `entry` only as arguments of a function defined in
    the module that only reads them, like the pair copies the IR outliner
    makes. The callee is left unchanged."""
    if llvm.TailCallKind(call) == MUST_TAIL:
        return False
    callee = llvm.IsAFunction(llvm.CalledValue(call))
    if not callee or llvm.IsDeclaration(callee):
        return False
    # The called function is a call's last operand.
    arguments = llvm.NumOperands(call) - 1
    if arguments != llvm.CountParams(callee):
        return False
    passed = False
    for i in range(arguments):
        if llvm.GetOperand(call, i) == entry:
            passed = True
            try:
                _entry_reads(llvm, llvm.GetParam(callee, i), allow_phi=False, allow_calls=False)
            except _Skip:
                return False
    return passed


def _entry_reads(
    llvm: Llvm,
    entry,
    allow_phi: bool,
    allow_calls: bool = True,
    allow_select: bool = False,
) -> tuple[list, list, list, list, list, list, list, list, list]:
    """The loads of an entry's name pointer and length, the length-field
    addresses, the PHIs that merge entries, the calls that pass the entry to a
    function that only reads it, the scalar selects that choose between the
    entry (or its length field) and another pointer before reading, and the
    PHIs and read-only calls on the length field. Anything else stops the pass."""
    (
        name_loads,
        length_loads,
        length_fields,
        phis,
        calls,
        entry_selects,
        length_selects,
        length_phis,
        length_calls,
    ) = [], [], [], [], [], [], [], [], []
    for user in _users(llvm, entry):
        if llvm.IsALoadInst(user) and llvm.TypeKind(llvm.TypeOf(user)) == POINTER:
            name_loads.append(user)
        elif llvm.IsAGEPInst(user) and llvm.NumOperands(user) == 2 and llvm.GetOperand(user, 0) == entry:
            source, offset = llvm.GEPSourceType(user), llvm.GetOperand(user, 1)
            if (
                llvm.TypeKind(source) != INTEGER
                or llvm.IntWidth(source) != 8
                or not llvm.IsAConstantInt(offset)
                or llvm.ConstZExt(offset) != 8
            ):
                raise _Skip("error name entry read at an unexpected offset")
            for load in _users(llvm, user):
                ty = llvm.TypeOf(load)
                if llvm.IsALoadInst(load) and llvm.TypeKind(ty) == INTEGER and llvm.IntWidth(ty) == 64:
                    length_loads.append(load)
                elif allow_phi and llvm.IsAPHINode(load):
                    _length_reads(llvm, load)
                    length_phis.append((load, user))
                elif allow_calls and llvm.IsACallInst(load) and _passes_to_length_reader(llvm, load, user):
                    length_calls.append((load, user))
                elif allow_select and _select_arm(llvm, load, user) is not None:
                    _length_reads(llvm, load)
                    length_selects.append((load, user))
                else:
                    raise _Skip("error name length used other than by a load")
            length_fields.append(user)
        elif allow_phi and llvm.IsAPHINode(user):
            phis.append(user)
        elif allow_calls and llvm.IsACallInst(user) and _passes_to_reader(llvm, user, entry):
            if user not in calls:
                calls.append(user)
        elif allow_select and _select_arm(llvm, user, entry) is not None:
            _entry_reads(llvm, user, allow_phi=False, allow_calls=False, allow_select=False)
            entry_selects.append(user)
        else:
            raise _Skip("error name entry used other than by reading it")
    return (
        name_loads,
        length_loads,
        length_fields,
        phis,
        calls,
        entry_selects,
        length_selects,
        length_phis,
        length_calls,
    )


def _earliest_in_block(
    llvm: Llvm,
    block,
    targets: set,
    block_orders: dict[int, dict[int, int]] | None = None,
):
    if len(targets) == 1:
        return next(iter(targets))
    if not targets:
        raise _Skip("error name entry used other than by reading it")
    order = block_orders.get(block) if block_orders is not None else None
    if order is None:
        order = {}
        pos = 0
        inst = llvm.FirstInstruction(block)
        while inst:
            order[inst] = pos
            pos += 1
            inst = llvm.NextInstruction(inst)
        if block_orders is not None:
            block_orders[block] = order
    try:
        return min(targets, key=order.__getitem__)
    except KeyError as error:
        raise _Skip("error name entry used other than by reading it") from error


def _select_plan(
    llvm: Llvm,
    gep,
    entry_selects: list,
    length_selects: list,
    block_orders: dict[int, dict[int, int]] | None = None,
):
    """For selects reading an error-name entry (and/or its +8 length field),
    verifies they all sit in one block under one (condition, polarity) and
    returns `(earliest_select, condition, picks_table_on_true)`."""
    if not entry_selects and not length_selects:
        return None
    arms = [(_select_arm(llvm, sel, gep), sel) for sel in entry_selects]
    arms.extend((_select_arm(llvm, sel, lf), sel) for sel, lf in length_selects)
    if any(arm is None for arm, _ in arms):
        raise _Skip("error name entry used other than by reading it")
    cond, picks_true = arms[0][0]
    block = llvm.InstParent(arms[0][1])
    select_set = set()
    for (c, pt), sel in arms:
        if c != cond or pt != picks_true or llvm.InstParent(sel) != block:
            raise _Skip("error name entry used other than by reading it")
        select_set.add(sel)
    return _earliest_in_block(llvm, block, select_set, block_orders), cond, picks_true


def _error_name_function(llvm: Llvm, ctx, mod, names: list[bytes]):
    """`pgso.error_name(index)` returns the same (pointer, length) pair as the
    table entry. The names share one blob, each still NUL-terminated, and an
    entry's length is the distance to the next name minus its NUL. When
    `__pgso_inflate_once` is linked in the module and raw deflate shrinks the
    blob enough to pay for the helper, the blob lives compressed in rodata and
    inflates lazily once into zero-filled `.bss` on first cold use."""
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    blob = b"".join(name + b"\x00" for name in names)
    offsets = [0]
    for name in names:
        offsets.append(offsets[-1] + len(name) + 1)
    width = llvm.Int16Ty(ctx) if offsets[-1] < 1 << 16 else llvm.Int32Ty(ctx)
    values = (P * len(offsets))(*[llvm.ConstInt(width, offset, 0) for offset in offsets])
    offset_table = llvm.AddGlobal(mod, llvm.ArrayType2(width, len(offsets)), b"pgso.error_name_offsets")
    llvm.SetInitializer(offset_table, llvm.ConstArray2(width, values, len(offsets)))
    llvm.SetGlobalConstant(offset_table, 1)
    llvm.SetLinkage(offset_table, INTERNAL_LINKAGE)
    llvm.SetUnnamedAddress(offset_table, GLOBAL_UNNAMED_ADDR)

    inflate = _find_inflate_once(llvm, ctx, mod)
    compressed = zlib.compress(blob, level=9, wbits=-15) if inflate is not None else None
    use_compressed = (
        inflate is not None
        and compressed is not None
        and len(compressed) + COMPRESS_MIN_SAVINGS_BYTES <= len(blob)
    )
    if use_compressed:
        blob_global, z_global, state_global = _emit_compressed_blob(
            llvm,
            ctx,
            mod,
            blob,
            compressed,
            b"pgso.error_names",
            b"pgso.error_names.z",
            b"pgso.error_names.state",
            1,
            unnamed_buf=False,
        )
        blob_info = {
            "compressed": True,
            "raw_blob_bytes": len(blob),
            "compressed_blob_bytes": len(compressed),
            "saved_blob_bytes": len(blob) - len(compressed),
        }
    else:
        blob_global = llvm.AddGlobal(mod, llvm.ArrayType2(i8, len(blob)), b"pgso.error_names")
        llvm.SetInitializer(blob_global, llvm.ConstString(ctx, blob, len(blob), 1))
        llvm.SetGlobalConstant(blob_global, 1)
        llvm.SetLinkage(blob_global, INTERNAL_LINKAGE)
        llvm.SetUnnamedAddress(blob_global, GLOBAL_UNNAMED_ADDR)
        z_global = state_global = None
        blob_info = {}

    pointer = llvm.PointerType(ctx, 0)
    pair = llvm.StructType(ctx, (P * 2)(pointer, i64), 2, 0)
    fn_type = llvm.FunctionType(pair, (P * 1)(i64), 1, 0)
    fn = llvm.AddFunction(mod, b"pgso.error_name", fn_type)
    llvm.SetLinkage(fn, INTERNAL_LINKAGE)
    for attribute in ("noinline", "minsize", "optsize", "nounwind", "cold"):
        llvm.AddAttr(fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, llvm.kind(attribute), 0))
    builder = llvm.CreateBuilder(ctx)
    entry_bb = llvm.AppendBlock(ctx, fn, b"entry")
    llvm.PositionAtEnd(builder, entry_bb)
    if use_compressed:
        lookup_bb = llvm.AppendBlock(ctx, fn, b"lookup")
        _emit_inflate_guard(
            llvm,
            ctx,
            builder,
            fn,
            inflate[0],
            inflate[1],
            state_global,
            blob_global,
            len(blob),
            z_global,
            len(compressed),
            lookup_bb,
        )
        llvm.PositionAtEnd(builder, lookup_bb)
    index = llvm.GetParam(fn, 0)
    in_bounds = llvm.BuildICmp(builder, INT_ULT, index, llvm.ConstInt(i64, len(names), 0), b"")
    safe_index = llvm.BuildSelect(builder, in_bounds, index, llvm.ConstInt(i64, 0, 0), b"")
    start_at = llvm.BuildGEP2(builder, width, offset_table, (P * 1)(safe_index), 1, b"")
    end_at = llvm.BuildGEP2(builder, width, start_at, (P * 1)(llvm.ConstInt(i64, 1, 0)), 1, b"")
    start = llvm.BuildCast(builder, ZEXT, llvm.BuildLoad2(builder, width, start_at, b""), i64, b"")
    end = llvm.BuildCast(builder, ZEXT, llvm.BuildLoad2(builder, width, end_at, b""), i64, b"")
    name = llvm.BuildGEP2(builder, i8, blob_global, (P * 1)(start), 1, b"")
    length = llvm.BuildSub(builder, llvm.BuildSub(builder, end, start, b""), llvm.ConstInt(i64, 1, 0), b"")
    result = llvm.BuildInsertValue(builder, llvm.GetPoison(pair), name, 0, b"")
    result = llvm.BuildInsertValue(builder, result, length, 1, b"")
    llvm.BuildRet(builder, result)
    return fn, fn_type, blob_info, blob_global, inflate[0] if use_compressed else None


def _enclosing_function_name(llvm: Llvm, value, depth: int = 0) -> str | None:
    """The first function name reachable from `value` through its users."""
    if llvm.IsAInstruction(value):
        return llvm.name(llvm.BlockParent(llvm.InstParent(value)))
    if depth >= 4:
        return None
    for user in _users(llvm, value):
        found = _enclosing_function_name(llvm, user, depth + 1)
        if found:
            return found
    return None


def _describe_table_user(llvm: Llvm, user) -> tuple[str | None, str]:
    """Describes an unrecognized user of `__zig_error_name_table` as
    `(function_name_or_none, user_kind)` for skip diagnostics."""
    if llvm.IsAInstruction(user):
        fn_name = llvm.name(llvm.BlockParent(llvm.InstParent(user)))
        if llvm.IsACallInst(user) or llvm.IsAInvoke(user) or llvm.IsACallBr(user):
            kind = "call"
        elif llvm.IsAStoreInst(user):
            kind = "store"
        elif llvm.IsALoadInst(user):
            kind = "load"
        elif llvm.IsAGEPInst(user):
            kind = "gep"
        elif llvm.IsAPHINode(user):
            kind = "phi"
        elif llvm.IsASelectInst(user):
            kind = "select"
        elif llvm.IsAICmpInst(user):
            kind = "icmp"
        else:
            kind = f"instruction(opcode={llvm.InstOpcode(user)})"
        return fn_name or None, kind
    if llvm.IsAConstantExpr(user):
        opcode = llvm.ConstOpcode(user)
        op_name = "gep" if opcode == GET_ELEMENT_PTR else CASTS.get(opcode, f"opcode={opcode}")
        return _enclosing_function_name(llvm, user), f"constant_expr({op_name})"
    if llvm.IsAGlobalValue(user):
        name = llvm.name(user)
        return None, f"global({name})" if name else "global"
    if llvm.IsConstant(user):
        return _enclosing_function_name(llvm, user), "constant"
    return None, "value"


def _const_gep_entry_offset(llvm: Llvm, td, ce, table, count: int) -> tuple[int, int] | None:
    """When `ce` is a ConstantExpr GEP into `table` at a valid entry (`rem=0`)
    or length-field (`rem=8`) byte offset, returns `(entry_index, rem)`."""
    if not llvm.IsAConstantExpr(ce) or llvm.ConstOpcode(ce) != GET_ELEMENT_PTR:
        return None
    n = llvm.NumOperands(ce)
    if n < 2 or llvm.GetOperand(ce, 0) != table:
        return None
    if n == 2:
        idx_val = llvm.GetOperand(ce, 1)
        if not llvm.IsAConstantInt(idx_val):
            return None
        byte_offset = llvm.ConstSExt(idx_val) * llvm.ABISize(td, llvm.GEPSourceType(ce))
    elif n in (3, 4):
        idx0, idx1 = llvm.GetOperand(ce, 1), llvm.GetOperand(ce, 2)
        if not llvm.IsAConstantInt(idx0) or not llvm.IsAConstantInt(idx1):
            return None
        if llvm.ConstSExt(idx0) != 0:
            return None
        src_ty = llvm.GEPSourceType(ce)
        if llvm.TypeKind(src_ty) != ARRAY:
            return None
        elem_ty = llvm.ElementType(src_ty)
        if llvm.ABISize(td, elem_ty) != ERROR_NAME_ENTRY_BYTES:
            return None
        byte_offset = llvm.ConstSExt(idx1) * ERROR_NAME_ENTRY_BYTES
        if n == 4:
            idx2 = llvm.GetOperand(ce, 3)
            if not llvm.IsAConstantInt(idx2) or llvm.TypeKind(elem_ty) != STRUCT:
                return None
            field = llvm.ConstSExt(idx2)
            if field not in (0, 1):
                return None
            byte_offset += llvm.OffsetOfElement(td, elem_ty, field)
    else:
        return None
    if byte_offset < 0:
        return None
    entry_index, rem = divmod(byte_offset, ERROR_NAME_ENTRY_BYTES)
    if rem not in (0, 8) or entry_index >= count:
        return None
    return entry_index, rem


def _is_eh_pad(llvm: Llvm, inst) -> bool:
    """Whether `inst` is an exception-handling pad that must remain the first
    non-PHI instruction in its basic block (so nothing may be inserted before it)."""
    return bool(
        llvm.IsACatchSwitchInst(inst)
        or llvm.IsACatchPadInst(inst)
        or llvm.IsACleanupPadInst(inst)
        or llvm.IsALandingPad(inst)
    )


def _call_arg_max_load_align(llvm: Llvm, call, value) -> int:
    callee = llvm.CalledValue(call)
    if not callee or not llvm.IsAFunction(callee) or llvm.IsDeclaration(callee):
        return 0
    best = 0
    for k in range(llvm.NumOperands(call) - 1):
        if llvm.GetOperand(call, k) == value:
            best = max(best, _max_load_align(llvm, llvm.GetParam(callee, k)))
    return best


def _max_load_align(llvm: Llvm, pointer, *, allow_calls: bool = False) -> int:
    best = 0
    for user in _users(llvm, pointer):
        if llvm.IsALoadInst(user):
            best = max(best, llvm.GetAlignment(user))
        elif llvm.IsAGEPInst(user):
            best = max(best, _max_load_align(llvm, user, allow_calls=allow_calls))
        elif allow_calls and llvm.IsACallInst(user):
            best = max(best, _call_arg_max_load_align(llvm, user, pointer))
    return best


def _slot_alignment(llvm: Llvm, table, gep, reads) -> int:
    """Alignment for a spilled `{ ptr, i64 }` stack slot: at least
    `ERROR_NAME_ENTRY_BYTES`, the table's alignment, and the largest alignment
    of any load redirected to it."""
    best = max(ERROR_NAME_ENTRY_BYTES, llvm.GetAlignment(table))
    _, _, _, gep_phis, gep_calls, entry_selects, length_selects, gep_length_phis, gep_length_calls = reads
    for sel in entry_selects:
        best = max(best, _max_load_align(llvm, sel))
    for sel, _ in length_selects:
        best = max(best, _max_load_align(llvm, sel))
    for phi in gep_phis:
        best = max(best, _max_load_align(llvm, phi, allow_calls=True))
    for lphi, _ in gep_length_phis:
        best = max(best, _max_load_align(llvm, lphi))
    for call in gep_calls:
        best = max(best, _call_arg_max_load_align(llvm, call, gep))
    for call, lf in gep_length_calls:
        best = max(best, _call_arg_max_load_align(llvm, call, lf))
    return best


def _materialize_table_const_geps(llvm: Llvm, ctx, td, table, count: int) -> None:
    """Rewrites valid instruction-only ConstantExpr GEPs into `table` (such as
    constant error indices folded by `ipsccp`) into real GEP instructions so
    the standard `compact-error-names` proof and rewrite handle them."""
    builder = llvm.CreateBuilder(ctx)
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    entry_ty = llvm.ArrayType2(i8, ERROR_NAME_ENTRY_BYTES)
    gep_cache: dict[tuple[int, int], int] = {}
    field_cache: dict[tuple[int, int], int] = {}

    def get_gep(before, entry_index: int):
        key = (before, entry_index)
        gep = gep_cache.get(key)
        if gep is not None:
            return gep
        llvm.PositionBefore(builder, before)
        placeholder = llvm.BuildFreeze(builder, table, b"")
        gep = llvm.BuildGEP2(builder, entry_ty, placeholder, (P * 1)(llvm.ConstInt(i64, entry_index, 0)), 1, b"")
        llvm.SetOperand(gep, 0, table)
        llvm.Erase(placeholder)
        gep_cache[key] = gep
        return gep

    def get_value(before, entry_index: int, rem: int):
        gep = get_gep(before, entry_index)
        if rem == 0:
            return gep
        key = (before, entry_index)
        field = field_cache.get(key)
        if field is not None:
            return field
        llvm.PositionBefore(builder, before)
        field = llvm.BuildGEP2(builder, i8, gep, (P * 1)(llvm.ConstInt(i64, 8, 0)), 1, b"")
        field_cache[key] = field
        return field

    for user in _users(llvm, table):
        parsed = _const_gep_entry_offset(llvm, td, user, table, count)
        if parsed is None:
            continue
        ce_users = _users(llvm, user)
        if not ce_users or not all(llvm.IsAInstruction(u) for u in ce_users):
            continue
        # Ensure every insertion point (PHI predecessor terminator or direct
        # user) accepts an instruction before it (never an EH pad such as catchswitch).
        valid = True
        for u in ce_users:
            if llvm.IsAPHINode(u):
                for k in range(llvm.CountIncoming(u)):
                    if llvm.IncomingValue(u, k) == user:
                        pred = llvm.IncomingBlock(u, k)
                        term = llvm.BlockTerminator(pred) if pred else None
                        if not term or _is_eh_pad(llvm, term):
                            valid = False
                            break
            elif _is_eh_pad(llvm, u):
                valid = False
            if not valid:
                break
        if not valid:
            continue
        entry_index, rem = parsed
        for u in ce_users:
            if llvm.IsAPHINode(u):
                for k in range(llvm.CountIncoming(u)):
                    if llvm.IncomingValue(u, k) == user:
                        term = llvm.BlockTerminator(llvm.IncomingBlock(u, k))
                        llvm.SetOperand(u, k, get_value(term, entry_index, rem))
            else:
                for k in range(llvm.NumOperands(u)):
                    if llvm.GetOperand(u, k) == user:
                        llvm.SetOperand(u, k, get_value(u, entry_index, rem))


def _slot_clobbered_before_read(llvm: Llvm, gep, phi, readers: set) -> bool:
    """Whether a CFG path from `phi` can execute `gep` (overwriting its stack
    slot) and then reach any instruction in `readers` before re-entering
    `phi`'s block (where `phi` takes its next iteration's value)."""
    phi_block = llvm.InstParent(phi)
    gep_block = llvm.InstParent(gep)
    seen_gep = False
    inst = llvm.FirstInstruction(phi_block)
    while inst:
        if not llvm.IsAPHINode(inst):
            if inst == gep:
                seen_gep = True
            elif inst in readers and seen_gep:
                return True
        inst = llvm.NextInstruction(inst)
    worklist = []
    visited = set()
    term = llvm.BlockTerminator(phi_block)
    if term:
        for i in range(llvm.NumSuccessors(term)):
            succ = llvm.Successor(term, i)
            if succ != phi_block:
                state = (succ, seen_gep)
                if state not in visited:
                    visited.add(state)
                    worklist.append(state)
    while worklist:
        block, clobbered = worklist.pop()
        if block == gep_block:
            inst = llvm.FirstInstruction(block)
            while inst:
                if inst == gep:
                    clobbered = True
                elif inst in readers and clobbered:
                    return True
                inst = llvm.NextInstruction(inst)
        elif clobbered:
            inst = llvm.FirstInstruction(block)
            while inst:
                if inst in readers:
                    return True
                inst = llvm.NextInstruction(inst)
        term = llvm.BlockTerminator(block)
        if term:
            for i in range(llvm.NumSuccessors(term)):
                succ = llvm.Successor(term, i)
                if succ != phi_block:
                    state = (succ, clobbered)
                    if state not in visited:
                        visited.add(state)
                        worklist.append(state)
    return False


def compact_error_names(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    """Reads error names through one function over a compact table.

    Zig's `__zig_error_name_table` holds a 16-byte (pointer, length) entry
    per error and is read in place at every `@errorName`, so its pointers
    keep it in relocated data. Each read becomes a call to
    `pgso.error_name`, which returns the same pair from 16-bit offsets into
    one blob of the same NUL-terminated names. Where a PHI merges an entry's
    address with another pointer, or a call passes it to a function that only
    reads it, the pair goes to a stack slot laid out like the entry, and the
    PHI or call carries the slot. Any table entry or use the pass does not
    recognize leaves the module unchanged."""
    ctx, mod = llvm.load(source)
    td = llvm.CreateTD(llvm.GetDL(mod))
    summary = {
        "pass": "compact-error-names",
        "rewritten_reads": 0,
        "spilled_reads": 0,
        "skipped_auto_root_reads": 0,
        "names": 0,
    }
    table = llvm.GetNamedGlobal(mod, ERROR_NAME_TABLE)
    try:
        if not table:
            raise _Skip("no error name table")
        names = _error_names(llvm, td, table)
        _materialize_table_const_geps(llvm, ctx, td, table, len(names))
        fn_map: dict[str, object] = {}
        cur_fn = llvm.FirstFunction(mod)
        while cur_fn:
            if not llvm.IsDeclaration(cur_fn):
                fn_map[llvm.name(cur_fn)] = cur_fn
            cur_fn = llvm.NextFunction(cur_fn)
        auto_roots, _ = _detect_cold_rodata_auto_exclusions(llvm, mod, td, fn_map)
        excluded_roots = (
            auto_roots["crash"] | auto_roots["signal"] | auto_roots["fork"] | auto_roots["inflate"]
        )
        plans, phis = [], {}
        block_orders: dict[int, dict[int, int]] = {}
        for user in _users(llvm, table):
            if llvm.IsAConstantExpr(user) and not _users(llvm, user):
                continue
            if llvm.IsAInstruction(user):
                enclosing = llvm.name(llvm.BlockParent(llvm.InstParent(user)))
                if enclosing in excluded_roots:
                    summary["skipped_auto_root_reads"] += 1
                    continue
            if not llvm.IsAGEPInst(user) or llvm.NumOperands(user) != 2 or llvm.GetOperand(user, 0) != table:
                fn_name, user_kind = _describe_table_user(llvm, user)
                if fn_name:
                    summary["function"] = fn_name
                summary["user_kind"] = user_kind
                raise _Skip("error name table used other than by indexing it")
            index = llvm.GetOperand(user, 1)
            index_type = llvm.TypeOf(index)
            if llvm.ABISize(td, llvm.GEPSourceType(user)) != ERROR_NAME_ENTRY_BYTES or llvm.TypeKind(index_type) != INTEGER or llvm.IntWidth(index_type) != 64:
                fn_name, user_kind = _describe_table_user(llvm, user)
                if fn_name:
                    summary["function"] = fn_name
                summary["user_kind"] = user_kind
                raise _Skip("unexpected error name index")
            try:
                reads = _entry_reads(llvm, user, allow_phi=True, allow_select=True)
                sel_plan = _select_plan(llvm, user, reads[5], reads[6], block_orders)
                if sel_plan is not None and any(reads[i] for i in (0, 1, 3, 4, 7, 8)):
                    raise _Skip("error name entry used other than by reading it")
                for lphi, _ in reads[7]:
                    if _slot_clobbered_before_read(llvm, user, lphi, set(_users(llvm, lphi))):
                        raise _Skip("error name length used other than by a load")
            except _Skip as reason:
                summary["function"] = llvm.name(llvm.BlockParent(llvm.InstParent(user)))
                raise reason
            plans.append((user, index, reads, sel_plan))
            for phi in reads[3]:
                phis.setdefault(phi, []).append(user)
        phi_calls: list = []
        for phi, sources in phis.items():
            # The merged pointer must itself be read only as an entry, and no
            # spilled GEP feeding it may overwrite its stack slot before a read.
            try:
                phi_reads = _entry_reads(llvm, phi, allow_phi=False)
                readers = (
                    set(phi_reads[0])
                    | set(phi_reads[1])
                    | set(phi_reads[4])
                    | {call for call, _ in phi_reads[8]}
                )
                for src_gep in sources:
                    if _slot_clobbered_before_read(llvm, src_gep, phi, readers):
                        raise _Skip("error name entry used other than by reading it")
                phi_calls.extend(phi_reads[4])
                phi_calls.extend(call for call, _ in phi_reads[8])
            except _Skip as reason:
                summary["function"] = llvm.name(llvm.BlockParent(llvm.InstParent(phi)))
                raise reason
    except _Skip as reason:
        llvm.copy_unchanged(source, output)
        summary["skipped"] = str(reason)
        return summary

    if not plans and summary["skipped_auto_root_reads"]:
        llvm.copy_unchanged(source, output)
        summary["names"] = len(names)
        return summary

    fn, fn_type, blob_info, blob_global, inflate_fn = _error_name_function(llvm, ctx, mod, names)
    summary.update(blob_info)
    _mark_inflate_once_cold(llvm, ctx, mod)
    builder = llvm.CreateBuilder(ctx)
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    pair = llvm.StructType(ctx, (P * 2)(llvm.PointerType(ctx, 0), i64), 2, 0)

    def new_slot(inst, align: int):
        entry_block = llvm.EntryBlock(llvm.BlockParent(llvm.InstParent(inst)))
        llvm.PositionBefore(builder, llvm.FirstInstruction(entry_block))
        slot = llvm.BuildAlloca(builder, pair, b"")
        llvm.SetAlignment(slot, align)
        return slot

    def store_pair(slot, name, length, align: int):
        llvm.SetAlignment(llvm.BuildStore(builder, name, slot), align)
        length_at = llvm.BuildGEP2(builder, i8, slot, (P * 1)(llvm.ConstInt(i64, 8, 0)), 1, b"")
        llvm.SetAlignment(llvm.BuildStore(builder, length, length_at), 8)
        return length_at

    for gep, index, reads, sel_plan in plans:
        (
            name_loads,
            length_loads,
            length_fields,
            gep_phis,
            gep_calls,
            entry_selects,
            length_selects,
            gep_length_phis,
            gep_length_calls,
        ) = reads
        if sel_plan is not None:
            first_sel, cond, picks_true = sel_plan
            slot_align = _slot_alignment(llvm, table, gep, reads)
            slot = new_slot(first_sel, slot_align)
            llvm.PositionBefore(builder, first_sel)
            zero = llvm.ConstInt(i64, 0, 0)
            # When the select takes the other pointer, `index` may not be read
            # in the original program; index 0 is always in bounds in the offset table.
            safe_index = (
                llvm.BuildSelect(builder, cond, index, zero, b"")
                if picks_true
                else llvm.BuildSelect(builder, cond, zero, index, b"")
            )
            call = llvm.BuildCall2(builder, fn_type, fn, (P * 1)(safe_index), 1, b"")
            name = llvm.BuildExtractValue(builder, call, 0, b"")
            length = llvm.BuildExtractValue(builder, call, 1, b"")
            length_at = store_pair(slot, name, length, slot_align)
            arm = 1 if picks_true else 2
            for sel in entry_selects:
                llvm.SetOperand(sel, arm, slot)
            for sel, _ in length_selects:
                llvm.SetOperand(sel, arm, length_at)
            for field in length_fields:
                llvm.Erase(field)
            summary["spilled_reads"] += 1
            llvm.Erase(gep)
            continue
        needs_slot = bool(gep_phis or gep_calls or gep_length_phis or gep_length_calls)
        slot_align = _slot_alignment(llvm, table, gep, reads) if needs_slot else 0
        spill_slot = new_slot(gep, slot_align) if needs_slot else None
        if not gep_phis and not gep_length_phis:
            blocks: dict[int, tuple[list, list, list, list]] = {}
            for load in name_loads:
                blocks.setdefault(llvm.InstParent(load), ([], [], [], []))[0].append(load)
            for load in length_loads:
                blocks.setdefault(llvm.InstParent(load), ([], [], [], []))[1].append(load)
            for passing in gep_calls:
                blocks.setdefault(llvm.InstParent(passing), ([], [], [], []))[2].append(passing)
            for passing, lf in gep_length_calls:
                blocks.setdefault(llvm.InstParent(passing), ([], [], [], []))[3].append((passing, lf))
            for block, (b_names, b_lengths, b_calls, b_lcalls) in blocks.items():
                targets = set(b_names) | set(b_lengths) | set(b_calls) | {p for p, _ in b_lcalls}
                llvm.PositionBefore(builder, _earliest_in_block(llvm, block, targets, block_orders))
                call = llvm.BuildCall2(builder, fn_type, fn, (P * 1)(index), 1, b"")
                name = llvm.BuildExtractValue(builder, call, 0, b"") if (b_names or b_calls or b_lcalls) else None
                length = llvm.BuildExtractValue(builder, call, 1, b"") if (b_lengths or b_calls or b_lcalls) else None
                if b_calls or b_lcalls:
                    length_at = store_pair(spill_slot, name, length, slot_align)
                    for passing in b_calls:
                        for k in range(llvm.NumOperands(passing) - 1):
                            if llvm.GetOperand(passing, k) == gep:
                                llvm.SetOperand(passing, k, spill_slot)
                        _clear_tail_call(llvm, passing)
                    for passing, lf in b_lcalls:
                        for k in range(llvm.NumOperands(passing) - 1):
                            if llvm.GetOperand(passing, k) == lf:
                                llvm.SetOperand(passing, k, length_at)
                        _clear_tail_call(llvm, passing)
                for load in b_names:
                    llvm.ReplaceAllUses(load, name)
                    llvm.Erase(load)
                for load in b_lengths:
                    llvm.ReplaceAllUses(load, length)
                    llvm.Erase(load)
            if spill_slot is not None:
                summary["spilled_reads"] += 1
        else:
            anchor = gep
            if not name_loads and not length_loads and not gep_calls and not gep_length_calls:
                in_blocks = {
                    llvm.IncomingBlock(phi, k)
                    for phi in gep_phis
                    for k in range(llvm.CountIncoming(phi))
                    if llvm.IncomingValue(phi, k) == gep
                } | {
                    llvm.IncomingBlock(lphi, k)
                    for lphi, lf in gep_length_phis
                    for k in range(llvm.CountIncoming(lphi))
                    if llvm.IncomingValue(lphi, k) == lf
                }
                if len(in_blocks) == 1:
                    (in_block,) = in_blocks
                    if in_block != llvm.InstParent(gep):
                        term = llvm.BlockTerminator(in_block)
                        if term and not _is_eh_pad(llvm, term) and llvm.NumSuccessors(term) == 1:
                            anchor = term
            llvm.PositionBefore(builder, anchor)
            call = llvm.BuildCall2(builder, fn_type, fn, (P * 1)(index), 1, b"")
            name = llvm.BuildExtractValue(builder, call, 0, b"")
            length = llvm.BuildExtractValue(builder, call, 1, b"")
            length_at = store_pair(spill_slot, name, length, slot_align)
            for load in name_loads:
                llvm.ReplaceAllUses(load, name)
                llvm.Erase(load)
            for load in length_loads:
                llvm.ReplaceAllUses(load, length)
                llvm.Erase(load)
            for phi in gep_phis:
                for k in range(llvm.CountIncoming(phi)):
                    if llvm.IncomingValue(phi, k) == gep:
                        llvm.SetOperand(phi, k, spill_slot)
            for lphi, lf in gep_length_phis:
                for k in range(llvm.CountIncoming(lphi)):
                    if llvm.IncomingValue(lphi, k) == lf:
                        llvm.SetOperand(lphi, k, length_at)
            for passing in gep_calls:
                for k in range(llvm.NumOperands(passing) - 1):
                    if llvm.GetOperand(passing, k) == gep:
                        llvm.SetOperand(passing, k, spill_slot)
                _clear_tail_call(llvm, passing)
            for passing, lf in gep_length_calls:
                for k in range(llvm.NumOperands(passing) - 1):
                    if llvm.GetOperand(passing, k) == lf:
                        llvm.SetOperand(passing, k, length_at)
                _clear_tail_call(llvm, passing)
            summary["spilled_reads"] += 1
        for field in length_fields:
            llvm.Erase(field)
        if name_loads or length_loads:
            summary["rewritten_reads"] += 1
        llvm.Erase(gep)
    for passing in phi_calls:
        _clear_tail_call(llvm, passing)
    if blob_info.get("compressed"):
        _strip_inflate_side_effects(llvm, ctx, mod, [fn], [blob_global], ignore_values=(inflate_fn,) if inflate_fn else ())
    summary["names"] = len(names)
    llvm.save(mod, output)
    return summary


def _instructions(llvm: Llvm, fn):
    block = llvm.FirstBlock(fn)
    while block:
        inst = llvm.FirstInstruction(block)
        while inst:
            following = llvm.NextInstruction(inst)
            yield inst
            inst = following
        block = llvm.NextBlock(block)


def _expandable_operands(llvm: Llvm, inst) -> range:
    count = llvm.NumOperands(inst)
    if llvm.IsAPHINode(inst) or _is_eh_pad(llvm, inst) or llvm.IsAIntrinsic(inst):
        return range(0)
    if llvm.IsACallInst(inst) or llvm.IsAInvoke(inst) or llvm.IsACallBr(inst):
        # The last operand is the callee.
        return range(count - 1)
    return range(count)


def _rebuild(llvm: Llvm, builder, expression, before, summary: dict):
    """An instruction before `before` computing `expression`, or None when its
    opcode is not one this pass rebuilds. The builder folds an instruction
    whose operands are all constants back into an expression, so each one is
    built on a frozen placeholder and then given the constant."""
    opcode = llvm.ConstOpcode(expression)
    if opcode != GET_ELEMENT_PTR and opcode not in CASTS:
        summary["kept_expressions"] += 1
        return None
    operands = []
    for i in range(llvm.NumOperands(expression)):
        operand = llvm.GetOperand(expression, i)
        if llvm.IsAConstantExpr(operand):
            operand = _rebuild(llvm, builder, operand, before, summary) or operand
        operands.append(operand)
    llvm.PositionBefore(builder, before)
    placeholder = llvm.BuildFreeze(builder, operands[0], b"")
    if opcode == GET_ELEMENT_PTR:
        indices = (P * (len(operands) - 1))(*operands[1:])
        inst = llvm.BuildGEPNoWrap(
            builder,
            llvm.GEPSourceType(expression),
            placeholder,
            indices,
            len(operands) - 1,
            b"pgso.expr",
            llvm.GEPNoWrapFlags(expression),
        )
    else:
        inst = llvm.BuildCast(builder, opcode, placeholder, llvm.TypeOf(expression), b"pgso.expr")
    if not inst or inst == placeholder:
        raise PassError(f"constant expression with opcode {opcode} did not become an instruction")
    llvm.SetOperand(inst, 0, operands[0])
    llvm.Erase(placeholder)
    summary["rebuilt_instructions"] += 1
    return inst


def expand_constant_exprs(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    builder = llvm.CreateBuilder(ctx)
    summary = {"pass": "expand-constant-exprs", "rewritten_operands": 0, "rebuilt_instructions": 0, "kept_expressions": 0}
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            for inst in _instructions(llvm, fn):
                for index in _expandable_operands(llvm, inst):
                    operand = llvm.GetOperand(inst, index)
                    if not llvm.IsAConstantExpr(operand):
                        continue
                    rebuilt = _rebuild(llvm, builder, operand, inst, summary)
                    if rebuilt:
                        llvm.SetOperand(inst, index, rebuilt)
                        summary["rewritten_operands"] += 1
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return summary


def _swapped_compare(llvm: Llvm, builder, inst):
    """The less-than form of `inst` before it, or None when `inst` is not a
    greater-than comparison."""
    if llvm.IsAICmpInst(inst):
        predicate = SWAPPED_INT_PREDICATES.get(llvm.ICmpPredicate(inst))
        build = llvm.BuildICmp
    elif llvm.IsAFCmpInst(inst):
        predicate = SWAPPED_REAL_PREDICATES.get(llvm.FCmpPredicate(inst))
        build = llvm.BuildFCmp
    else:
        return None
    if predicate is None:
        return None
    llvm.PositionBefore(builder, inst)
    swapped = build(builder, predicate, llvm.GetOperand(inst, 1), llvm.GetOperand(inst, 0), b"")
    if llvm.IsAICmpInst(swapped):
        llvm.SetICmpSameSign(swapped, llvm.ICmpSameSign(inst))
    elif llvm.IsAFCmpInst(swapped):
        llvm.SetFastMathFlags(swapped, llvm.FastMathFlags(inst))
    else:
        # The builder folded two constants into one.
        return swapped
    location = llvm.DebugLoc(inst)
    if location:
        llvm.SetDebugLoc(swapped, location)
    return swapped


def swap_compares(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    builder = llvm.CreateBuilder(ctx)
    summary = {"pass": "swap-compares", "swapped_compares": 0}
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            for inst in _instructions(llvm, fn):
                swapped = _swapped_compare(llvm, builder, inst)
                if swapped is None:
                    continue
                name = llvm.name(inst).encode()
                llvm.ReplaceAllUses(inst, swapped)
                llvm.Erase(inst)
                if name and llvm.IsAInstruction(swapped):
                    llvm.SetValueName2(swapped, name, len(name))
                summary["swapped_compares"] += 1
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return summary


def _widenable_operands(llvm: Llvm, inst) -> range:
    """The operands of `inst` that the IR outliner could turn into parameters
    and that may hold a value other than a constant."""
    if (
        # A trunc for a PHI's incoming constant would sit in the incoming
        # block, and where that block is in a region and the PHI is not, the
        # outliner can drop the region's store of the PHI's value.
        llvm.IsAPHINode(inst)
        or _is_eh_pad(llvm, inst)
        or llvm.IsAAllocaInst(inst)
        # The outliner only matches GEPs with equal indices, and struct
        # indices must stay constant.
        or llvm.IsAGEPInst(inst)
        # Switch cases must stay constant. Other terminators but `br` never
        # join a region.
        or (llvm.IsATerminator(inst) and not llvm.IsABranch(inst))
    ):
        return range(0)
    if not llvm.IsACallInst(inst):
        return range(llvm.NumOperands(inst))
    callee = llvm.CalledValue(inst)
    if llvm.IsAInlineAsm(callee):
        # An inline asm operand may need an immediate.
        return range(0)
    if llvm.IsAIntrinsic(inst) and llvm.name(callee).startswith(ASSUME_LIKE_INTRINSICS):
        return range(0)
    return range(llvm.NumArgOperands(inst))


def _wide_constant(llvm: Llvm, ctx, constant):
    """The wider constant `constant` is rebuilt from, or None when it is not
    an i1 or i16 integer."""
    if not llvm.IsAConstantInt(constant):
        return None
    width = WIDENED_WIDTHS.get(llvm.IntWidth(llvm.TypeOf(constant)))
    if width is None:
        return None
    return llvm.ConstInt(llvm.IntTy(ctx, width), llvm.ConstZExt(constant), 0)


def _truncated(llvm: Llvm, builder, wide, narrow_type, before):
    """`trunc wide to narrow_type` as an instruction before `before`."""
    llvm.PositionBefore(builder, before)
    # The builder folds a cast of a constant, so cast a placeholder.
    placeholder = llvm.BuildFreeze(builder, wide, b"")
    inst = llvm.BuildCast(builder, TRUNC, placeholder, narrow_type, b"pgso.wide")
    llvm.SetOperand(inst, 0, wide)
    llvm.Erase(placeholder)
    return inst


def widen_constants(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    builder = llvm.CreateBuilder(ctx)
    immarg = llvm.kind("immarg")
    summary = {"pass": "widen-constants", "widened_operands": 0}
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            for inst in _instructions(llvm, fn):
                callee = llvm.CalledValue(inst) if llvm.IsAIntrinsic(inst) else None
                for index in _widenable_operands(llvm, inst):
                    if callee is not None and llvm.GetEnumAttrAt(callee, index + 1, immarg):
                        continue
                    constant = llvm.GetOperand(inst, index)
                    wide = _wide_constant(llvm, ctx, constant)
                    if wide is None:
                        continue
                    llvm.SetOperand(inst, index, _truncated(llvm, builder, wide, llvm.TypeOf(constant), inst))
                    summary["widened_operands"] += 1
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return summary


def _holds_parameter(llvm: Llvm, expression) -> bool:
    for i in range(llvm.NumOperands(expression)):
        operand = llvm.GetOperand(expression, i)
        if not llvm.IsConstant(operand):
            return True
        if llvm.IsAConstantExpr(operand) and _holds_parameter(llvm, operand):
            return True
    return False


def _unreachable_blocks(llvm: Llvm, fn) -> list[tuple[str, bool]]:
    """The non-entry blocks of `fn` that no terminator branches to, each with
    whether it stores through one of `fn`'s parameters."""
    blocks, targets = [], set()
    block = llvm.FirstBlock(fn)
    while block:
        blocks.append(block)
        terminator = llvm.BlockTerminator(block)
        if terminator:
            for index in range(llvm.NumSuccessors(terminator)):
                targets.add(llvm.Successor(terminator, index))
        block = llvm.NextBlock(block)
    found = []
    for position, block in enumerate(blocks[1:], start=1):
        if block in targets:
            continue
        stores = False
        inst = llvm.FirstInstruction(block)
        while inst:
            if llvm.IsAStoreInst(inst) and llvm.IsAArgument(llvm.GetOperand(inst, 1)):
                stores = True
            inst = llvm.NextInstruction(inst)
        name = llvm.BlockName(block)
        found.append((name.decode("utf-8", "replace") if name else f"#{position}", stores))
    return found


def _callers(llvm: Llvm, fn) -> list[str]:
    return sorted({
        llvm.name(llvm.BlockParent(llvm.InstParent(user)))
        for user in _users(llvm, fn)
        if llvm.IsAInstruction(user)
    })


_OUTPUT_BLOCK_RE = re.compile(r"^output_block_(\d+)_(\d+)(?:\.\d+)?$")


def _block_stores_to_param(llvm: Llvm, block) -> bool:
    inst = llvm.FirstInstruction(block)
    while inst:
        if llvm.IsAStoreInst(inst) and llvm.IsAArgument(llvm.GetOperand(inst, 1)):
            return True
        inst = llvm.NextInstruction(inst)
    return False


def _inconsistent_output_switches(llvm: Llvm, td, fn) -> tuple[list[str], bool]:
    """Return `(blocks, stores_to_parameter)` for any output-block switch in
    `fn` whose region-to-case mapping is inconsistent across exits, or whose
    reachable output block stores through a null/undef/poison or too-small
    alloca argument at a call site with that selector value."""
    param_indices = {llvm.GetParam(fn, i): i for i in range(llvm.CountParams(fn))}
    region_to_cases: dict[int, dict[int, set[int]]] = collections.defaultdict(lambda: collections.defaultdict(set))
    case_to_regions: dict[int, dict[int, set[int]]] = collections.defaultdict(lambda: collections.defaultdict(set))
    region_blocks: dict[int, dict[int, list[str]]] = collections.defaultdict(lambda: collections.defaultdict(list))
    case_blocks: dict[int, dict[int, list[str]]] = collections.defaultdict(lambda: collections.defaultdict(list))
    block_stores_param: dict[str, bool] = {}
    case_stores: dict[int, dict[int, list[tuple[int, int, str]]]] = collections.defaultdict(
        lambda: collections.defaultdict(list)
    )

    block = llvm.FirstBlock(fn)
    while block:
        term = llvm.BlockTerminator(block)
        if term and llvm.IsASwitchInst(term):
            cond = llvm.GetOperand(term, 0)
            sel_idx = param_indices.get(cond)
            for k in range(1, llvm.NumSuccessors(term)):
                case_val = llvm.SwitchCaseValue(term, k)
                if not case_val or not llvm.IsAConstantInt(case_val):
                    continue
                case_int = int(llvm.ConstSExt(case_val))
                target = llvm.Successor(term, k)
                raw_name = llvm.BlockName(target)
                tname = raw_name.decode("utf-8", "replace") if raw_name else ""
                match = _OUTPUT_BLOCK_RE.match(tname)
                if match is None:
                    continue
                region_id = int(match.group(1))
                region_to_cases[cond][region_id].add(case_int)
                case_to_regions[cond][case_int].add(region_id)
                region_blocks[cond][region_id].append(tname)
                case_blocks[cond][case_int].append(tname)
                if tname not in block_stores_param:
                    block_stores_param[tname] = _block_stores_to_param(llvm, target)
                if sel_idx is not None:
                    inst = llvm.FirstInstruction(target)
                    while inst:
                        if llvm.IsAStoreInst(inst):
                            dst = llvm.GetOperand(inst, 1)
                            dst_idx = param_indices.get(dst)
                            if dst_idx is not None:
                                val = llvm.GetOperand(inst, 0)
                                store_bytes = int(llvm.StoreSize(td, llvm.TypeOf(val))) if td else 0
                                case_stores[sel_idx][case_int].append((dst_idx, store_bytes, tname))
                        inst = llvm.NextInstruction(inst)
        block = llvm.NextBlock(block)

    bad_blocks: set[str] = set()
    for cond, reg_map in region_to_cases.items():
        for region_id, cases in reg_map.items():
            if len(cases) > 1:
                bad_blocks.update(region_blocks[cond][region_id])
    for cond, case_map in case_to_regions.items():
        for case_int, regions in case_map.items():
            if len(regions) > 1:
                bad_blocks.update(case_blocks[cond][case_int])

    if case_stores:
        for user in _users(llvm, fn):
            if not (llvm.IsACallInst(user) or llvm.IsAInvoke(user)):
                continue
            if llvm.CalledValue(user) != fn:
                continue
            n_args = int(llvm.NumArgOperands(user))
            for sel_idx, cases_for_sel in case_stores.items():
                if sel_idx >= n_args:
                    continue
                sel_arg = llvm.GetOperand(user, sel_idx)
                if not llvm.IsAConstantInt(sel_arg):
                    continue
                call_case = int(llvm.ConstSExt(sel_arg))
                for dst_idx, store_bytes, blk_name in cases_for_sel.get(call_case, ()):
                    if dst_idx >= n_args:
                        continue
                    ptr_arg = llvm.GetOperand(user, dst_idx)
                    if llvm.IsNull(ptr_arg) or llvm.IsUndef(ptr_arg) or llvm.IsPoison(ptr_arg):
                        bad_blocks.add(blk_name)
                    elif td and store_bytes and llvm.IsAAllocaInst(ptr_arg):
                        count_val = llvm.GetOperand(ptr_arg, 0)
                        if llvm.IsAConstantInt(count_val):
                            alloc_ty = llvm.GetAllocatedType(ptr_arg)
                            alloc_bytes = int(llvm.ABISize(td, alloc_ty)) * int(llvm.ConstZExt(count_val))
                            if store_bytes > alloc_bytes:
                                bad_blocks.add(blk_name)

    if not bad_blocks:
        return [], False
    ordered = sorted(bad_blocks)
    return ordered, any(block_stores_param.get(b, False) for b in ordered)


def _dropped_outputs(llvm: Llvm, mod) -> tuple[int, list[tuple[dict, str]]]:
    """The number of outlined functions in `mod`, and those with unreachable
    output-store blocks or inconsistent output-block switch cases.

    The IR outliner can leave unreachable output blocks when two regions store
    the same outputs differently without building a switch, or misnumber an
    exit's output-block switch cases when one region has no outputs on that
    exit (restarting case indices from 0). Either causes callers to read
    uninitialized outputs or overwrite undersized/null slots.
    """
    dl = llvm.GetDL(mod)
    td = llvm.CreateTD(dl) if dl else None
    count, instances = 0, []
    fn = llvm.FirstFunction(mod)
    while fn:
        name = llvm.name(fn)
        if not llvm.IsDeclaration(fn) and name.startswith(OUTLINED_PREFIX):
            count += 1
            blocks = _unreachable_blocks(llvm, fn)
            if blocks:
                instances.append((
                    {
                        "function": name,
                        "blocks": [block for block, _ in blocks],
                        "stores_to_parameter": any(stores for _, stores in blocks),
                        "callers": _callers(llvm, fn),
                    },
                    "unreachable",
                ))
            else:
                switch_blocks, stores = _inconsistent_output_switches(llvm, td, fn)
                if switch_blocks:
                    instances.append((
                        {
                            "function": name,
                            "blocks": switch_blocks,
                            "stores_to_parameter": stores,
                            "callers": _callers(llvm, fn),
                        },
                        "switch",
                    ))
        fn = llvm.NextFunction(fn)
    return count, instances


def dropped_outputs(llvm: Llvm, source: pathlib.Path) -> dict:
    _, mod = llvm.load(source)
    count, entries = _dropped_outputs(llvm, mod)
    instances = [instance for instance, _ in entries]
    return {
        "pass": "dropped-outputs",
        "outlined_functions": count,
        "instances": instances,
        "callers": sorted({caller for instance in instances for caller in instance["callers"]}),
    }


def check_outlined(llvm: Llvm, source: pathlib.Path) -> dict:
    _, mod = llvm.load(source)
    summary = {"pass": "check-outlined", "outlined_functions": 0}
    findings = []
    fn = llvm.FirstFunction(mod)
    while fn:
        name = llvm.name(fn)
        if not llvm.IsDeclaration(fn) and name.startswith(OUTLINED_PREFIX):
            summary["outlined_functions"] += 1
            for inst in _instructions(llvm, fn):
                if llvm.name(inst).startswith("constexpr"):
                    findings.append(f"{name}: rebuilt constant expression {llvm.name(inst)}")
                if llvm.IsAReturn(inst) and llvm.NumOperands(inst) and not llvm.IsConstant(llvm.GetOperand(inst, 0)):
                    findings.append(f"{name}: exit selector replaced by a parameter")
                for index in range(llvm.NumOperands(inst)):
                    operand = llvm.GetOperand(inst, index)
                    if llvm.IsAConstantExpr(operand) and _holds_parameter(llvm, operand):
                        findings.append(f"{name}: constant expression with a parameter operand")
        fn = llvm.NextFunction(fn)
    for instance, kind in _dropped_outputs(llvm, mod)[1]:
        detail = (
            "output stores in blocks with no predecessors"
            if kind == "unreachable"
            else "inconsistent output-block switch cases"
        )
        findings.append(
            f"{instance['function']}: {detail} "
            f"({', '.join(instance['blocks'])}), called from {', '.join(instance['callers']) or 'nothing'}"
        )
    if findings:
        raise PassError(
            "IR outliner miscompiled an outlined function: "
            + "; ".join(findings[:8])
            + ". scripts/pgso/README.md describes each case; a caller can be kept out of outlining with no-outline"
        )
    return summary


def minsize_functions(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    """Write the defined functions, and those marked `minsize`, to `output`.

    Profile use marks the functions it judges cold `minsize`. The lists go to
    a file because a whole program's names outgrow captured output.
    """
    _, mod = llvm.load(source)
    minsize = llvm.kind("minsize")
    defined: list[str] = []
    small: list[str] = []
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            name = llvm.name(fn)
            defined.append(name)
            if llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize):
                small.append(name)
        fn = llvm.NextFunction(fn)
    try:
        output.write_text(
            json.dumps({"defined": sorted(defined), "minsize": sorted(small)}, sort_keys=True) + "\n",
            encoding="utf-8",
        )
    except OSError as error:
        raise PassError(f"could not write minsize function list: {output}: {error.strerror or error}") from error
    return {"pass": "minsize-functions", "defined_functions": len(defined), "minsize_functions": len(small)}


def _function_names(functions: pathlib.Path, *, flag: str = "--functions") -> set[str]:
    """The function names listed in `functions`, one to a line. A file that is
    not UTF-8, or that cannot be read, is a PassError that names the list,
    which main reports on one escaped line, not a traceback."""
    try:
        text = functions.read_text(encoding="utf-8")
    except UnicodeDecodeError as error:
        raise PassError(f"{functions} is not UTF-8: {error}") from error
    except OSError as error:
        raise PassError(f"could not read {flag} list: {functions}: {error.strerror or error}") from error
    return {line.strip() for line in text.splitlines() if line.strip()}


def no_outline(llvm: Llvm, source: pathlib.Path, output: pathlib.Path, functions: pathlib.Path) -> dict:
    names = _function_names(functions)
    ctx, mod = llvm.load(source)
    marked = 0
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn) and llvm.name(fn) in names:
            llvm.AddAttr(fn, FUNCTION_INDEX, llvm.CreateStringAttr(ctx, b"nooutline", 9, b"", 0))
            marked += 1
        fn = llvm.NextFunction(fn)
    if marked == 0:
        raise PassError(f"no function listed in {functions} is defined")
    llvm.save(mod, output)
    return {"pass": "no-outline", "listed_functions": len(names), "marked_functions": marked}


def opt_size(llvm: Llvm, source: pathlib.Path, output: pathlib.Path, functions: pathlib.Path) -> dict:
    names = _function_names(functions)
    ctx, mod = llvm.load(source)
    optsize = llvm.kind("optsize")
    marked = 0
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn) and llvm.name(fn) in names:
            llvm.AddAttr(fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, optsize, 0))
            marked += 1
        fn = llvm.NextFunction(fn)
    if marked == 0:
        raise PassError(f"no function listed in {functions} is defined")
    llvm.save(mod, output)
    return {"pass": "opt-size", "listed_functions": len(names), "marked_functions": marked}


def name_functions(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    ctx, mod = llvm.load(source)
    named = 0
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn) and llvm.GetLinkage(fn) == PRIVATE_LINKAGE:
            llvm.SetLinkage(fn, INTERNAL_LINKAGE)
            named += 1
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return {"pass": "name-functions", "named_functions": named}


COLD_ARM64_SCHED_FEATURES = (
    "-use-postra-scheduler",
    "+disable-latency-sched-heuristic",
)


def _update_target_features(existing: str, overrides: tuple[str, ...]) -> str:
    """Apply +/- feature overrides to a comma-separated LLVM target-features string
    without creating conflicting or duplicate entries."""
    tokens = [token for token in existing.split(",") if token]
    for override in overrides:
        feature = override[1:]
        replaced = False
        updated: list[str] = []
        for token in tokens:
            if len(token) > 1 and token[0] in ("+", "-") and token[1:] == feature:
                if not replaced:
                    updated.append(override)
                    replaced = True
            else:
                updated.append(token)
        if not replaced:
            updated.append(override)
        tokens = updated
    return ",".join(tokens)


def cold_arm64_scheduling(
    llvm: Llvm,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    exclude_functions: pathlib.Path | None = None,
    exclude_flag: str = "--exclude-functions",
) -> dict:
    """Disable post-RA and latency-driven scheduling on Linux arm64 `minsize`
    functions so instruction sequences stay canonical for the machine outliner.

    Hot `-O2` and exempted startup `optsize` functions lack `minsize` and keep
    their original `target-features` unchanged. Any `minsize` function listed
    in `exclude_functions` (this build's `startup-order.txt`) is also skipped
    so no instruction on any startup path changes.
    """
    excluded = (
        _function_names(exclude_functions, flag=exclude_flag)
        if exclude_functions is not None
        else set()
    )
    ctx, mod = llvm.load(source)
    minsize_kind = llvm.kind("minsize")
    key = b"target-features"
    minsize_functions = 0
    updated_functions = 0
    unchanged_minsize = 0
    skipped_non_minsize = 0
    skipped_excluded = 0
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            if not llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize_kind):
                skipped_non_minsize += 1
            else:
                minsize_functions += 1
                if excluded and llvm.name(fn) in excluded:
                    skipped_excluded += 1
                else:
                    attr = llvm.GetStringAttrAt(fn, FUNCTION_INDEX, key, len(key))
                    existing = ""
                    if attr:
                        length = C.c_uint(0)
                        ptr = llvm.GetStringAttrValue(attr, C.byref(length))
                        if ptr and length.value:
                            existing = C.string_at(ptr, length.value).decode("utf-8")
                    updated = _update_target_features(existing, COLD_ARM64_SCHED_FEATURES)
                    if updated == existing:
                        unchanged_minsize += 1
                    else:
                        if attr:
                            llvm.RemoveStringAttrAt(fn, FUNCTION_INDEX, key, len(key))
                        raw = updated.encode("utf-8")
                        llvm.AddAttr(
                            fn,
                            FUNCTION_INDEX,
                            llvm.CreateStringAttr(ctx, key, len(key), raw, len(raw)),
                        )
                        updated_functions += 1
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return {
        "pass": "cold-arm64-scheduling",
        "minsize_functions": minsize_functions,
        "updated_functions": updated_functions,
        "unchanged_minsize": unchanged_minsize,
        "skipped_non_minsize": skipped_non_minsize,
        "skipped_excluded": skipped_excluded,
    }


def cold_frame_pointer(
    llvm: Llvm,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    mode: str = "non-leaf",
) -> dict:
    """Set the `frame-pointer` string attribute on every defined `minsize`
    function, replacing any existing value while leaving non-`minsize`
    functions untouched."""
    if mode not in COLD_FRAME_POINTER_MODES:
        raise PassError(f"unsupported frame-pointer mode: {mode}")
    ctx, mod = llvm.load(source)
    minsize_kind = llvm.kind("minsize")
    key = b"frame-pointer"
    val = mode.encode("ascii")
    fp_attr = llvm.CreateStringAttr(ctx, key, len(key), val, len(val))
    updated = 0
    skipped = 0
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            if not llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize_kind):
                skipped += 1
            else:
                if llvm.GetStringAttrAt(fn, FUNCTION_INDEX, key, len(key)):
                    llvm.RemoveStringAttrAt(fn, FUNCTION_INDEX, key, len(key))
                llvm.AddAttr(fn, FUNCTION_INDEX, fp_attr)
                updated += 1
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return {
        "pass": "cold-frame-pointer",
        "mode": mode,
        "updated_functions": updated,
        "skipped_non_minsize": skipped,
    }


FAST_CALL_CONV = 8
RETURN_INDEX = 0


def _speed_optimized(llvm: Llvm, fn, size: tuple[int, ...]) -> bool:
    # As in ir_cold_pre_minsize.inspect: neither size attribute means hot.
    return not any(llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, attr) for attr in size)


def _can_zeroextend_call(
    llvm: Llvm, fn, call, incompatible: tuple[int, ...], size: tuple[int, ...]
) -> bool:
    if not llvm.IsACallInst(call) or llvm.CalledValue(call) != fn:
        return False
    if llvm.InstructionCallConv(call) != FAST_CALL_CONV or llvm.CalledFunctionType(call) != llvm.GlobalValueType(fn):
        return False
    if llvm.TailCallKind(call) == MUST_TAIL or llvm.NumOperandBundles(call):
        return False
    if any(llvm.CallSiteEnumAttr(call, RETURN_INDEX, attr) for attr in incompatible):
        return False
    # A direct call can also pass the same function as a pointer argument.
    if any(llvm.GetOperand(call, i) == fn for i in range(llvm.NumArgOperands(call))):
        return False
    caller = llvm.BlockParent(llvm.InstParent(call))
    return not _speed_optimized(llvm, caller, size)


def _zeroext_calls(
    llvm: Llvm, fn, i16, incompatible: tuple[int, ...], naked: int, size: tuple[int, ...]
) -> list:
    if llvm.IsDeclaration(fn) or llvm.GetLinkage(fn) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE):
        return []
    if llvm.FunctionCallConv(fn) != FAST_CALL_CONV or llvm.GetReturnType(llvm.GlobalValueType(fn)) != i16:
        return []
    if (
        _speed_optimized(llvm, fn, size)
        or llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, naked)
        or any(llvm.GetEnumAttrAt(fn, RETURN_INDEX, attr) for attr in incompatible)
    ):
        return []
    calls = _users(llvm, fn)
    if not calls or not all(_can_zeroextend_call(llvm, fn, call, incompatible, size) for call in calls):
        return []
    # The caller's return ABI must also match a musttail call it makes.
    if any(llvm.IsACallInst(inst) and llvm.TailCallKind(inst) == MUST_TAIL for inst in _instructions(llvm, fn)):
        return []
    return calls


def zeroext_i16(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    """Let arm64 callers branch on the register without first masking off high bits."""
    llvm.bind_zeroext_i16()
    ctx, mod = llvm.load(source)
    i16 = llvm.Int16Ty(ctx)
    incompatible = tuple(llvm.kind(name) for name in ("signext", "noext", "inreg", "zeroext"))
    naked = llvm.kind("naked")
    size = tuple(llvm.kind(name) for name in ("minsize", "optsize"))
    if not all((*incompatible, naked, *size)):
        raise PassError("LLVM does not recognize the i16 return or function size attributes")
    attr = llvm.CreateEnumAttr(ctx, llvm.kind("zeroext"), 0)
    changed_functions = changed_calls = 0
    fn = llvm.FirstFunction(mod)
    while fn:
        calls = _zeroext_calls(llvm, fn, i16, incompatible, naked, size)
        if calls:
            llvm.AddAttr(fn, RETURN_INDEX, attr)
            for call in calls:
                llvm.AddCallSiteAttr(call, RETURN_INDEX, attr)
            changed_functions += 1
            changed_calls += len(calls)
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return {"pass": "zeroext-i16", "functions": changed_functions, "calls": changed_calls}


def cold_memops(
    llvm: Llvm,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    min_bytes: int = COLD_MEMOP_MIN_BYTES,
    fixed_helpers: bool = False,
    max_helper_bytes: int = COLD_MEMOP_MAX_HELPER_BYTES,
    min_helper_uses: int = COLD_MEMOP_MIN_HELPER_USES,
) -> dict:
    """Inside `minsize` functions, rewrite non-volatile constant-length memory
    intrinsics strictly larger than `min_bytes` into `nobuiltin` libc calls.

    With `fixed_helpers`, frequent `memcpy` and constant-byte `memset` sites
    within `(min_bytes, max_helper_bytes]` (at least `min_helper_uses` uses)
    instead call internal `preserve_allcc` leaf helpers built from chunked
    `<= 64 B` `llvm.*.inline` intrinsics (`align 1`, `noinline`, `nounwind`,
    `"nooutline"`), so callers drop length setup without `rep movsb`/`stosb`
    or XMM clobbers. `memmove`, volatile sites, non-`addrspace(0)` pointers,
    and symbol collisions fall back cleanly.
    """
    if min_bytes < 0:
        raise PassError("--min-bytes must be non-negative")
    if max_helper_bytes < 0:
        raise PassError("--max-helper-bytes must be non-negative")
    if min_helper_uses < 1:
        raise PassError("--min-helper-uses must be at least 1")
    ctx, mod = llvm.load(source)
    minsize_kind = llvm.kind("minsize")
    nobuiltin_attr = llvm.CreateEnumAttr(ctx, llvm.kind("nobuiltin"), 0)
    void_ty = llvm.VoidTy(ctx)
    ptr_ty = llvm.PointerType(ctx, 0)
    i1_ty = llvm.IntTy(ctx, 1)
    i8_ty = llvm.Int8Ty(ctx)
    i32_ty = llvm.Int32Ty(ctx)
    i64_ty = llvm.Int64Ty(ctx)
    builder = llvm.CreateBuilder(ctx)
    libc_targets: dict[str, tuple[object, object] | None] = {}

    def symbol_exists(raw_name: bytes) -> bool:
        return bool(
            llvm.GetNamedFunction(mod, raw_name)
            or llvm.GetNamedGlobal(mod, raw_name)
            or llvm.GetNamedAlias(mod, raw_name, len(raw_name))
            or llvm.GetNamedIFunc(mod, raw_name, len(raw_name))
        )

    def get_libc_target(libc_name: str, is_memset: bool):
        if libc_name in libc_targets:
            return libc_targets[libc_name]
        param_tys = (P * 3)(ptr_ty, i32_ty if is_memset else ptr_ty, i64_ty)
        fn_type = llvm.FunctionType(ptr_ty, param_tys, 3, 0)
        raw_name = libc_name.encode()
        existing = llvm.GetNamedFunction(mod, raw_name)
        if existing:
            if (
                not llvm.IsDeclaration(existing)
                or llvm.GetLinkage(existing) != EXTERNAL_LINKAGE
                or llvm.FunctionCallConv(existing) != 0
                or llvm.GlobalValueType(existing) != fn_type
            ):
                libc_targets[libc_name] = None
                return None
            target_fn = existing
        elif symbol_exists(raw_name):
            libc_targets[libc_name] = None
            return None
        else:
            target_fn = llvm.AddFunction(mod, raw_name, fn_type)
            if llvm.name(target_fn) != libc_name:
                llvm.DeleteFunction(target_fn)
                libc_targets[libc_name] = None
                return None
        libc_targets[libc_name] = (target_fn, fn_type)
        return libc_targets[libc_name]

    def helper_key(inst, libc_name: str, is_memset: bool, n: int):
        if not fixed_helpers or libc_name == "memmove" or n > max_helper_bytes:
            return None
        if llvm.FirstUse(inst):
            return None
        dst = llvm.GetOperand(inst, 0)
        if llvm.PointerAddressSpace(llvm.TypeOf(dst)) != 0:
            return None
        if is_memset:
            val = llvm.GetOperand(inst, 1)
            if not llvm.IsAConstantInt(val):
                return None
            return ("memset", n, int(llvm.ConstZExt(val)) & 0xFF)
        src = llvm.GetOperand(inst, 1)
        if llvm.PointerAddressSpace(llvm.TypeOf(src)) != 0:
            return None
        return ("memcpy", n, None)

    summary = {
        "pass": "cold-memops",
        "min_bytes": min_bytes,
        "fixed_helpers": fixed_helpers,
        "minsize_functions": 0,
        "helper_functions": 0,
        "helper_calls": 0,
        "helper_bytes": 0,
        "rewritten_memcpy": 0,
        "rewritten_memmove": 0,
        "rewritten_memset": 0,
        "rewritten_calls": 0,
        "rewritten_bytes": 0,
        "skipped_non_minsize": 0,
        "skipped_volatile": 0,
        "skipped_non_constant": 0,
        "skipped_small": 0,
        "skipped_signature": 0,
        "skipped_helper_collision": 0,
    }

    fixed_targets: dict[tuple[str, int, int | None], tuple[object, object]] = {}
    if fixed_helpers and max_helper_bytes > min_bytes:
        key_counts: dict[tuple[str, int, int | None], int] = {}
        fn = llvm.FirstFunction(mod)
        while fn:
            if not llvm.IsDeclaration(fn):
                fn_name = llvm.name(fn)
                if (
                    fn_name not in ("memcpy", "memmove", "memset")
                    and not fn_name.startswith(COLD_MEMOP_HELPER_PREFIX)
                    and bool(llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize_kind))
                ):
                    for inst in _instructions(llvm, fn):
                        if not llvm.IsACallInst(inst) or not llvm.IsAIntrinsic(inst):
                            continue
                        callee = llvm.CalledValue(inst)
                        if not callee or not llvm.IsAFunction(callee):
                            continue
                        spec = COLD_MEMOP_INTRINSICS.get(llvm.name(callee))
                        if spec is None or llvm.NumArgOperands(inst) != 4:
                            continue
                        vol = llvm.GetOperand(inst, 3)
                        if not llvm.IsAConstantInt(vol) or llvm.ConstZExt(vol) != 0:
                            continue
                        length = llvm.GetOperand(inst, 2)
                        if not llvm.IsAConstantInt(length):
                            continue
                        n = int(llvm.ConstZExt(length))
                        if n <= min_bytes:
                            continue
                        key = helper_key(inst, spec[0], spec[1], n)
                        if key is not None:
                            key_counts[key] = key_counts.get(key, 0) + 1
            fn = llvm.NextFunction(fn)

        inline_intrinsics: dict[bool, tuple[object, object] | None] = {}

        def get_inline_intrinsic(is_memset: bool):
            if is_memset in inline_intrinsics:
                return inline_intrinsics[is_memset]
            iname = "llvm.memset.inline.p0.i64" if is_memset else "llvm.memcpy.inline.p0.p0.i64"
            raw = iname.encode()
            ptys = (P * 4)(ptr_ty, i8_ty if is_memset else ptr_ty, i64_ty, i1_ty)
            fty = llvm.FunctionType(void_ty, ptys, 4, 0)
            existing = llvm.GetNamedFunction(mod, raw)
            if existing:
                if not llvm.IsDeclaration(existing) or llvm.GlobalValueType(existing) != fty:
                    inline_intrinsics[is_memset] = None
                    return None
                ifn = existing
            elif symbol_exists(raw):
                inline_intrinsics[is_memset] = None
                return None
            else:
                ifn = llvm.AddFunction(mod, raw, fty)
                if llvm.name(ifn) != iname:
                    llvm.DeleteFunction(ifn)
                    inline_intrinsics[is_memset] = None
                    return None
            inline_intrinsics[is_memset] = (ifn, fty)
            return inline_intrinsics[is_memset]

        fn_attrs = (
            llvm.CreateEnumAttr(ctx, llvm.kind("noinline"), 0),
            llvm.CreateEnumAttr(ctx, llvm.kind("nounwind"), 0),
            llvm.CreateEnumAttr(ctx, llvm.kind("willreturn"), 0),
            llvm.CreateEnumAttr(ctx, llvm.kind("nofree"), 0),
            llvm.CreateEnumAttr(ctx, llvm.kind("nosync"), 0),
            llvm.CreateStringAttr(ctx, b"nooutline", 9, b"", 0),
        )
        align1_attr = llvm.CreateEnumAttr(ctx, llvm.kind("align"), 1)
        writeonly_attr = llvm.CreateEnumAttr(ctx, llvm.kind("writeonly"), 0)
        readonly_attr = llvm.CreateEnumAttr(ctx, llvm.kind("readonly"), 0)
        false_val = llvm.ConstInt(i1_ty, 0, 0)

        for key in sorted(k for k, c in key_counts.items() if c >= min_helper_uses):
            op, n, fill = key
            is_memset = op == "memset"
            intr = get_inline_intrinsic(is_memset)
            if intr is None:
                continue
            hname = f"{COLD_MEMOP_HELPER_PREFIX}{op}_{n}" + ("" if fill is None else f"_{fill}")
            raw_hname = hname.encode()
            if symbol_exists(raw_hname):
                summary["skipped_helper_collision"] += 1
                continue
            ptys = (P * 1)(ptr_ty) if is_memset else (P * 2)(ptr_ty, ptr_ty)
            hfty = llvm.FunctionType(void_ty, ptys, 1 if is_memset else 2, 0)
            hfn = llvm.AddFunction(mod, raw_hname, hfty)
            if llvm.name(hfn) != hname:
                llvm.DeleteFunction(hfn)
                summary["skipped_helper_collision"] += 1
                continue
            llvm.SetLinkage(hfn, INTERNAL_LINKAGE)
            llvm.SetFunctionCallConv(hfn, PRESERVE_ALL_CALL_CONV)
            for attr in fn_attrs:
                llvm.AddAttr(hfn, FUNCTION_INDEX, attr)
            llvm.AddAttr(hfn, 1, writeonly_attr)
            if not is_memset:
                llvm.AddAttr(hfn, 2, readonly_attr)
            bb = llvm.AppendBlock(ctx, hfn, b"entry")
            llvm.PositionAtEnd(builder, bb)
            p_dst = llvm.GetParam(hfn, 0)
            p_src = None if is_memset else llvm.GetParam(hfn, 1)
            intr_fn, intr_fty = intr
            fill_val = llvm.ConstInt(i8_ty, fill, 0) if is_memset else None
            # Emit <= 64 B inline chunks so x86_64 codegen lowers every size
            # 17..128 to fixed mov sequences with no rep movsb/stosb or XMM use.
            off = 0
            while off < n:
                chunk = min(COLD_MEMOP_HELPER_CHUNK_BYTES, n - off)
                if off == 0:
                    dst_ptr = p_dst
                    src_ptr = p_src
                else:
                    off_idx = (P * 1)(llvm.ConstInt(i64_ty, off, 0))
                    dst_ptr = llvm.BuildGEP2(builder, i8_ty, p_dst, off_idx, 1, b"")
                    src_ptr = None if is_memset else llvm.BuildGEP2(builder, i8_ty, p_src, off_idx, 1, b"")
                chunk_val = llvm.ConstInt(i64_ty, chunk, 0)
                if is_memset:
                    icall = llvm.BuildCall2(
                        builder, intr_fty, intr_fn, (P * 4)(dst_ptr, fill_val, chunk_val, false_val), 4, b""
                    )
                    llvm.AddCallSiteAttr(icall, 1, align1_attr)
                else:
                    icall = llvm.BuildCall2(
                        builder, intr_fty, intr_fn, (P * 4)(dst_ptr, src_ptr, chunk_val, false_val), 4, b""
                    )
                    llvm.AddCallSiteAttr(icall, 1, align1_attr)
                    llvm.AddCallSiteAttr(icall, 2, align1_attr)
                off += chunk
            llvm.BuildRetVoid(builder)
            fixed_targets[key] = (hfn, hfty)
            summary["helper_functions"] += 1

    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            fn_name = llvm.name(fn)
            if fn_name not in ("memcpy", "memmove", "memset") and not fn_name.startswith(COLD_MEMOP_HELPER_PREFIX):
                is_minsize = bool(llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize_kind))
                if is_minsize:
                    summary["minsize_functions"] += 1
                for inst in _instructions(llvm, fn):
                    if not llvm.IsACallInst(inst) or not llvm.IsAIntrinsic(inst):
                        continue
                    callee = llvm.CalledValue(inst)
                    if not callee or not llvm.IsAFunction(callee):
                        continue
                    spec = COLD_MEMOP_INTRINSICS.get(llvm.name(callee))
                    if spec is None:
                        continue
                    if not is_minsize:
                        summary["skipped_non_minsize"] += 1
                        continue
                    if llvm.NumArgOperands(inst) != 4:
                        continue
                    vol = llvm.GetOperand(inst, 3)
                    if not llvm.IsAConstantInt(vol) or llvm.ConstZExt(vol) != 0:
                        summary["skipped_volatile"] += 1
                        continue
                    length = llvm.GetOperand(inst, 2)
                    if not llvm.IsAConstantInt(length):
                        summary["skipped_non_constant"] += 1
                        continue
                    n = int(llvm.ConstZExt(length))
                    if n <= min_bytes:
                        summary["skipped_small"] += 1
                        continue
                    libc_name, is_memset = spec
                    key = helper_key(inst, libc_name, is_memset, n)
                    if key in fixed_targets:
                        hfn, hfty = fixed_targets[key]
                        llvm.PositionBefore(builder, inst)
                        dst = llvm.GetOperand(inst, 0)
                        if is_memset:
                            call = llvm.BuildCall2(builder, hfty, hfn, (P * 1)(dst), 1, b"")
                        else:
                            src = llvm.GetOperand(inst, 1)
                            call = llvm.BuildCall2(builder, hfty, hfn, (P * 2)(dst, src), 2, b"")
                        llvm.SetInstructionCallConv(call, PRESERVE_ALL_CALL_CONV)
                        loc = llvm.DebugLoc(inst)
                        if loc:
                            llvm.SetDebugLoc(call, loc)
                        llvm.Erase(inst)
                        summary["helper_calls"] += 1
                        summary["helper_bytes"] += n
                        summary[f"rewritten_{libc_name}"] += 1
                        summary["rewritten_calls"] += 1
                        summary["rewritten_bytes"] += n
                        continue
                    resolved = get_libc_target(libc_name, is_memset)
                    if resolved is None:
                        summary["skipped_signature"] += 1
                        continue
                    libc_fn, fn_type = resolved
                    llvm.PositionBefore(builder, inst)
                    dst = llvm.GetOperand(inst, 0)
                    src_or_val = llvm.GetOperand(inst, 1)
                    if is_memset:
                        src_or_val = llvm.BuildZExt(builder, src_or_val, i32_ty, b"")
                    call = llvm.BuildCall2(
                        builder, fn_type, libc_fn, (P * 3)(dst, src_or_val, length), 3, b""
                    )
                    llvm.AddCallSiteAttr(call, FUNCTION_INDEX, nobuiltin_attr)
                    loc = llvm.DebugLoc(inst)
                    if loc:
                        llvm.SetDebugLoc(call, loc)
                    llvm.Erase(inst)
                    summary[f"rewritten_{libc_name}"] += 1
                    summary["rewritten_calls"] += 1
                    summary["rewritten_bytes"] += n
        fn = llvm.NextFunction(fn)
    llvm.save(mod, output)
    return summary


def _has_alias_user(llvm: Llvm, value, depth: int = 0) -> bool:
    use = llvm.FirstUse(value)
    while use:
        user = llvm.GetUser(use)
        if llvm.IsAGlobalAlias(user):
            return True
        if not llvm.IsAInstruction(user) and not llvm.IsAGlobalValue(user) and (depth >= 4 or _has_alias_user(llvm, user, depth + 1)):
            return True
        use = llvm.NextUse(use)
    return False


def _string_address_used(llvm: Llvm, value) -> bool:
    """True when `value` (or a GEP, select, PHI, or constant-expr pointer
    derived from it) reaches an `icmp` or `ptrtoint` instruction."""
    stack = [(value, 0)]
    seen: set[int] = set()
    while stack:
        current, depth = stack.pop()
        if current in seen:
            continue
        seen.add(current)
        use = llvm.FirstUse(current)
        while use:
            user = llvm.GetUser(use)
            if llvm.IsAInstruction(user):
                opcode = llvm.InstOpcode(user)
                if llvm.IsAICmpInst(user) or opcode == PTR_TO_INT:
                    return True
                if (
                    llvm.IsAGEPInst(user)
                    or llvm.IsASelectInst(user)
                    or llvm.IsAPHINode(user)
                    or opcode in CASTS
                ):
                    if depth >= 8:
                        return True
                    stack.append((user, depth + 1))
            elif llvm.IsAConstantExpr(user):
                if llvm.ConstOpcode(user) == PTR_TO_INT:
                    return True
                if depth >= 8:
                    return True
                stack.append((user, depth + 1))
            elif not llvm.IsAGlobalValue(user):
                if depth >= 8:
                    return True
                stack.append((user, depth + 1))
            use = llvm.NextUse(use)
    return False


def tail_merge_strings(llvm: Llvm, source: pathlib.Path, output: pathlib.Path) -> dict:
    """Folds internal/private `unnamed_addr` byte-string constants that are
    exact suffixes of longer constants into constant GEPs into the superstring.

    NUL-terminated C-strings (no interior NUL, explicit `align 1`) merge only
    into longer NUL-terminated C-strings so every trailing NUL terminator stays
    intact and Mach-O `__TEXT,__cstring` atoms stay valid. Non-NUL explicit
    `align 1` byte arrays may merge into longer byte arrays or into the non-NUL
    body of a surviving C-string. Globals in non-zero address spaces, without
    `unnamed_addr`, with address comparisons, `ptrtoint`, or `GlobalAlias`
    users, explicit sections, omitted or >1 alignment, or `llvm.used` entries
    are left untouched."""
    ctx, mod = llvm.load(source)
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    listed = _listed_as_used(llvm, mod)

    cstrings: list[tuple[bytes, int, str, object]] = []
    byte_arrays: list[tuple[bytes, int, str, object]] = []
    glob = llvm.FirstGlobal(mod)
    while glob:
        nxt = llvm.NextGlobal(glob)
        if (
            glob not in listed
            and llvm.GetLinkage(glob) in (INTERNAL_LINKAGE, PRIVATE_LINKAGE)
            and llvm.IsGlobalConstant(glob)
            and llvm.GetUnnamedAddress(glob) == GLOBAL_UNNAMED_ADDR
            and llvm.PointerAddressSpace(llvm.TypeOf(glob)) == 0
            and not llvm.GetSection(glob)
            and not llvm.IsThreadLocal(glob)
            and not llvm.GetComdat(glob)
            and not llvm.IsExternallyInitialized(glob)
            and llvm.GetAlignment(glob) == 1
            and llvm.FirstUse(glob)
            and not _string_address_used(llvm, glob)
            and not _has_alias_user(llvm, glob)
        ):
            init = llvm.GetInitializer(glob)
            if init and llvm.IsAConstantDataSequential(init):
                ty = llvm.GlobalValueType(glob)
                if (
                    llvm.TypeKind(ty) == ARRAY
                    and llvm.TypeKind(llvm.ElementType(ty)) == INTEGER
                    and llvm.IntWidth(llvm.ElementType(ty)) == 8
                ):
                    n = C.c_size_t()
                    ptr = llvm.GetAsString(init, C.byref(n))
                    raw = C.string_at(ptr, n.value)
                    if len(raw) >= 2:
                        name = llvm.name(glob)
                        if raw.endswith(b"\x00") and b"\x00" not in raw[:-1]:
                            cstrings.append((raw, len(raw), name, glob))
                        elif not raw.endswith(b"\x00"):
                            byte_arrays.append((raw, len(raw), name, glob))
        glob = nxt

    def replace_suffix(sub_glob, super_glob, offset: int) -> None:
        if offset == 0:
            replacement = super_glob
        else:
            replacement = llvm.ConstGEP2(i8, super_glob, (P * 1)(llvm.ConstInt(i64, offset, 0)), 1)
        llvm.ReplaceAllUses(sub_glob, replacement)
        llvm.DeleteGlobal(sub_glob)

    # Pool 1: NUL-terminated C-strings sorted by reversed bytes; walking
    # backwards resolves every transitive suffix chain directly to its longest
    # surviving superstring.
    cstrings_sorted = sorted(
        [(raw[::-1], length, name, g) for raw, length, name, g in cstrings],
        key=lambda item: (item[0], item[2]),
    )
    surviving_cstrings: list[tuple[bytes, int, str, object]] = []
    merged_cstrings = 0
    saved_cstring_bytes = 0
    super_rev: bytes | None = None
    super_len = 0
    super_glob = None
    for rev, length, name, g in reversed(cstrings_sorted):
        if super_rev is not None and super_rev.startswith(rev):
            replace_suffix(g, super_glob, super_len - length)
            merged_cstrings += 1
            saved_cstring_bytes += length
        else:
            super_rev, super_len, super_glob = rev, length, g
            # Strip trailing NUL so Pool 2 non-NUL arrays can match its suffix.
            surviving_cstrings.append((rev[1:], length - 1, name, g))

    # Pool 2: non-NUL align-1 byte arrays may merge into longer byte arrays or
    # into the non-NUL body of a surviving C-string. C-strings themselves are
    # never merged in this step (kind=1 sorts after kind=0 on exact ties so a
    # surviving C-string wins as the superstring over an equal non-NUL array).
    pool2 = [
        (raw[::-1], length, 0, name, g)
        for raw, length, name, g in byte_arrays
    ] + [
        (body_rev, body_len, 1, name, g)
        for body_rev, body_len, name, g in surviving_cstrings
        if body_len >= 2
    ]
    pool2.sort(key=lambda item: (item[0], item[2], item[3]))
    merged_byte_arrays = 0
    saved_byte_array_bytes = 0
    super_rev = None
    super_len = 0
    super_glob = None
    for rev, length, is_cstr, _name, g in reversed(pool2):
        if not is_cstr and super_rev is not None and super_rev.startswith(rev):
            replace_suffix(g, super_glob, super_len - length)
            merged_byte_arrays += 1
            saved_byte_array_bytes += length
        else:
            super_rev, super_len, super_glob = rev, length, g

    llvm.save(mod, output)
    return {
        "pass": "tail-merge-strings",
        "cstrings": len(cstrings),
        "merged_cstrings": merged_cstrings,
        "saved_cstring_bytes": saved_cstring_bytes,
        "byte_arrays": len(byte_arrays),
        "merged_byte_arrays": merged_byte_arrays,
        "saved_byte_array_bytes": saved_byte_array_bytes,
        "saved_bytes": saved_cstring_bytes + saved_byte_array_bytes,
    }


_CRASH_STARTUP_ONLY = frozenset((
    "core.app.crash_panic.prepare",
    "core.app.crash_panic.computeImageRange",
    "core.app.crash_panic.computeMachoImageRange",
    "core.app.crash_panic.computeElfImageRange",
    "core.app.crash_panic.noteReportSaved",
))

_FORK_CALLEES = frozenset((
    "fork",
    "vfork",
    "_fork",
    "posix_spawn",
    "posix_spawnp",
    "clone",
))


def _is_crash_panic_root(name: str) -> bool:
    if name in _CRASH_STARTUP_ONLY:
        return False
    if name.startswith("core.app.crash_panic."):
        return True
    if name in (
        "debug.defaultPanic",
        "debug.defaultHandleSegfault",
        "debug.writeCurrentStackTrace",
        "debug.lockStderr",
    ):
        return True
    return name.startswith(("debug.handleSegfault", "debug.panic", "debug.dump", "std.debug.panic"))


def _is_sigaction_installer_callee(name: str) -> bool:
    return (
        name in ("sigaction", "signal", "atexit", "__cxa_atexit")
        or name.endswith((".sigaction", ".sigactionLinux", ".sigactionDarwin", ".atexit"))
        or "posix.sigaction" in name
    )


def _is_pthread_atfork_callee(name: str) -> bool:
    return name in ("pthread_atfork", "_pthread_atfork") or name.endswith(".pthread_atfork")


def _is_fork_callee(name: str) -> bool:
    if name in _FORK_CALLEES:
        return True
    if name.endswith((".fork", ".vfork", ".forkLinux", ".forkPosix")):
        return True
    return "Io.Threaded.processSpawn" in name or "Io.Threaded.processReplace" in name


def _is_memcopy_callee(name: str) -> bool:
    return name in ("memcpy", "memmove") or name.startswith(
        ("llvm.memcpy.", "llvm.memmove.", f"{COLD_MEMOP_HELPER_PREFIX}memcpy_")
    )


def _memcopy_const_bytes(llvm: Llvm, inst, callee_name: str) -> int | None:
    prefix = f"{COLD_MEMOP_HELPER_PREFIX}memcpy_"
    if callee_name.startswith(prefix):
        suffix = callee_name[len(prefix) :]
        return int(suffix) if suffix.isdigit() else None
    if llvm.NumArgOperands(inst) >= 3:
        length = llvm.GetOperand(inst, 2)
        if length and llvm.IsAConstantInt(length) and llvm.IntWidth(llvm.TypeOf(length)) <= 64:
            return int(llvm.ConstZExt(length))
    return None


def _is_valid_handler_fn(llvm: Llvm, fn, allowed_params: tuple[int, ...]) -> bool:
    if not fn or not llvm.IsAFunction(fn) or llvm.IsDeclaration(fn):
        return False
    ret_ty = llvm.GetReturnType(llvm.GlobalValueType(fn))
    if llvm.TypeKind(ret_ty) != VOID:
        return False
    return llvm.CountParams(fn) in allowed_params


def _gep_const_byte_offset(llvm: Llvm, td, gep) -> int | None:
    """Constant byte displacement of a single GEP instruction or ConstantExpr,
    or None when any index is dynamic or a stepped type is unsupported."""
    ty = llvm.GEPSourceType(gep)
    n_ops = llvm.NumOperands(gep)
    if n_ops < 2:
        return 0
    off = 0
    for idx_i in range(1, n_ops):
        idx_v = llvm.GetOperand(gep, idx_i)
        if not llvm.IsAConstantInt(idx_v) or llvm.IntWidth(llvm.TypeOf(idx_v)) > 64:
            return None
        idx = int(llvm.ConstSExt(idx_v))
        if idx_i == 1:
            off += idx * int(llvm.ABISize(td, ty))
        else:
            tk = llvm.TypeKind(ty)
            if tk == STRUCT:
                if idx < 0 or idx >= llvm.CountStructElems(ty):
                    return None
                off += int(llvm.OffsetOfElement(td, ty, idx))
                ty = llvm.StructElemType(ty, idx)
            elif tk == ARRAY:
                elem = llvm.ElementType(ty)
                off += idx * int(llvm.ABISize(td, elem))
                ty = elem
            else:
                return None
    return off


def _resolve_ptr_base_and_offset(llvm: Llvm, td, val) -> tuple[object, int | None]:
    """Strips GEPs and pointer casts while accumulating constant byte offsets.
    Returns `(base, None)` when any GEP step along the chain uses a dynamic index."""
    seen: set[int] = set()
    offset: int | None = 0
    while val and val not in seen:
        seen.add(val)
        if llvm.IsAGEPInst(val):
            step = _gep_const_byte_offset(llvm, td, val)
            offset = None if (offset is None or step is None) else offset + step
            val = llvm.GetOperand(val, 0)
        elif llvm.IsAConstantExpr(val) and llvm.NumOperands(val) >= 1:
            op = llvm.ConstOpcode(val)
            if op == GET_ELEMENT_PTR:
                step = _gep_const_byte_offset(llvm, td, val)
                offset = None if (offset is None or step is None) else offset + step
            elif op not in CASTS:
                offset = None
            val = llvm.GetOperand(val, 0)
        elif llvm.IsAInstruction(val) and llvm.InstOpcode(val) in (41, 60):
            val = llvm.GetOperand(val, 0)
        else:
            break
    return val, offset


def _strip_ptr_casts(llvm: Llvm, val):
    seen: set[int] = set()
    while val and val not in seen:
        seen.add(val)
        if llvm.IsAGEPInst(val):
            val = llvm.GetOperand(val, 0)
        elif llvm.IsAConstantExpr(val) and llvm.NumOperands(val) >= 1:
            val = llvm.GetOperand(val, 0)
        else:
            break
    return val


def _collect_fn_ptrs_in_const(
    llvm: Llvm,
    val,
    allowed_params: tuple[int, ...],
    out: set[str],
    seen: set[int],
    depth: int = 0,
) -> None:
    if not val or val in seen or depth > 6:
        return
    seen.add(val)
    if llvm.IsAFunction(val):
        if _is_valid_handler_fn(llvm, val, allowed_params):
            out.add(llvm.name(val))
        return
    if llvm.IsAGlobalVariable(val):
        init = llvm.GetInitializer(val)
        if init:
            _collect_fn_ptrs_in_const(llvm, init, allowed_params, out, seen, depth + 1)
        return
    if llvm.IsConstant(val):
        for i in range(llvm.NumOperands(val)):
            _collect_fn_ptrs_in_const(llvm, llvm.GetOperand(val, i), allowed_params, out, seen, depth + 1)


def _collect_fn_ptrs_in_const_at_offset(
    llvm: Llvm,
    td,
    val,
    target_offset: int | None,
    allowed_params: tuple[int, ...],
    out: set[str],
) -> None:
    """Collects handler function pointers from `val` at `target_offset` bytes,
    avoiding unrelated fields in merged/struct globals. Falls back to the full
    initializer when `target_offset` is None (dynamic index)."""
    if not val:
        return
    if target_offset is None:
        _collect_fn_ptrs_in_const(llvm, val, allowed_params, out, set())
        return
    cur = val
    off = target_offset
    for _ in range(16):
        if not cur or llvm.IsNull(cur) or llvm.IsUndef(cur):
            return
        ty = llvm.TypeOf(cur)
        tk = llvm.TypeKind(ty)
        if tk == STRUCT:
            n = llvm.CountStructElems(ty)
            found = False
            for i in range(n):
                elem_off = int(llvm.OffsetOfElement(td, ty, i))
                elem_ty = llvm.StructElemType(ty, i)
                elem_size = int(llvm.ABISize(td, elem_ty))
                if elem_off <= off < elem_off + elem_size:
                    cur = llvm.AggElem(cur, i)
                    off -= elem_off
                    found = True
                    break
            if not found:
                return
        elif tk == ARRAY:
            elem_ty = llvm.ElementType(ty)
            elem_size = int(llvm.ABISize(td, elem_ty))
            if elem_size <= 0 or off < 0:
                return
            idx = off // elem_size
            if idx >= llvm.ArrayLen(ty):
                return
            cur = llvm.AggElem(cur, idx)
            off -= idx * elem_size
        else:
            if off == 0:
                _collect_fn_ptrs_in_const(llvm, cur, allowed_params, out, set())
            return


def _detect_cold_rodata_auto_exclusions(
    llvm: Llvm, mod, td, fn_map: dict[str, object]
) -> tuple[dict[str, set[str]], set[str]]:
    """Automatically detects crash/panic roots, signal/atexit handlers passed to
    installers, post-fork pre-exec callers, and inflater functions directly from
    the IR, then BFS-expands across all direct callees."""
    crash_roots: set[str] = set()
    signal_handlers: set[str] = set()
    fork_roots: set[str] = set()
    inflate_roots: set[str] = set()

    for name in fn_map:
        if _is_crash_panic_root(name):
            crash_roots.add(name)
        if (
            name in ("__pgso_inflate_once", "__pgso_inflate_once_ro", "__pgso_patch_ptrs")
            or "pgso_inflate." in name
            or "compress.flate." in name
        ):
            inflate_roots.add(name)
        if "Io.Threaded.processSpawn" in name or "Io.Threaded.processReplace" in name:
            fork_roots.add(name)
    for sym in (INFLATE_ONCE_SYMBOL, INFLATE_ONCE_RO_SYMBOL, PATCH_PTRS_SYMBOL):
        target, _ = _resolve_symbol_fn(llvm, mod, sym)
        if target:
            inflate_roots.add(llvm.name(target))

    fn_stores_cache: dict[int, dict[int, list[tuple[int | None, int | None, object]]]] = {}

    def get_stores(fn_obj) -> dict[int, list[tuple[int | None, int | None, object]]]:
        cached = fn_stores_cache.get(fn_obj)
        if cached is not None:
            return cached
        stores: dict[int, list[tuple[int | None, int | None, object]]] = collections.defaultdict(list)
        for inst in _instructions(llvm, fn_obj):
            if llvm.IsAStoreInst(inst):
                dst, dst_off = _resolve_ptr_base_and_offset(llvm, td, llvm.GetOperand(inst, 1))
                if dst:
                    sv = llvm.GetOperand(inst, 0)
                    stores[dst].append((dst_off, int(llvm.ABISize(td, llvm.TypeOf(sv))), sv))
            elif llvm.InstOpcode(inst) == ATOMIC_RMW:
                if llvm.GetAtomicRMWBinOp(inst) == ATOMIC_RMW_XCHG:
                    dst, dst_off = _resolve_ptr_base_and_offset(llvm, td, llvm.GetOperand(inst, 0))
                    if dst:
                        sv = llvm.GetOperand(inst, 1)
                        stores[dst].append((dst_off, int(llvm.ABISize(td, llvm.TypeOf(sv))), sv))
            elif llvm.InstOpcode(inst) == ATOMIC_CMP_XCHG:
                dst, dst_off = _resolve_ptr_base_and_offset(llvm, td, llvm.GetOperand(inst, 0))
                if dst:
                    sv = llvm.GetOperand(inst, 2)
                    stores[dst].append((dst_off, int(llvm.ABISize(td, llvm.TypeOf(sv))), sv))
            elif llvm.IsACallInst(inst) or llvm.IsAInvoke(inst):
                callee = llvm.CalledValue(inst)
                if callee and llvm.IsAFunction(callee) and llvm.NumArgOperands(inst) >= 2:
                    cname = llvm.name(callee)
                    if _is_memcopy_callee(cname):
                        dst, dst_off = _resolve_ptr_base_and_offset(llvm, td, llvm.GetOperand(inst, 0))
                        src = llvm.GetOperand(inst, 1)
                        if dst and src:
                            stores[dst].append((dst_off, _memcopy_const_bytes(llvm, inst, cname), src))
        fn_stores_cache[fn_obj] = stores
        return stores

    def trace_global_atomic_writes(
        base_val,
        target_offset: int | None,
        allowed_params: tuple[int, ...],
        out: set[str],
        seen: set,
        depth: int,
    ) -> None:
        def walk(cur_val, cur_offset: int | None, cur_depth: int) -> None:
            key = ("gaw", cur_val, cur_offset, target_offset, allowed_params)
            if not cur_val or key in seen or cur_depth > 12:
                return
            seen.add(key)
            matches_offset = (
                target_offset is None
                or cur_offset is None
                or cur_offset == target_offset
            )
            for u in _users(llvm, cur_val):
                if llvm.IsAInstruction(u):
                    u_op = llvm.InstOpcode(u)
                    u_fn = llvm.BlockParent(llvm.InstParent(u))
                    if llvm.IsAStoreInst(u):
                        if llvm.GetOperand(u, 1) == cur_val:
                            stored_val = llvm.GetOperand(u, 0)
                            if matches_offset:
                                next_off = None if (target_offset is None or cur_offset is None) else 0
                                trace_handler_ptrs(
                                    stored_val, u_fn, allowed_params, out, seen, cur_depth + 1, next_off
                                )
                            elif (
                                target_offset is not None
                                and cur_offset is not None
                                and cur_offset < target_offset < cur_offset + int(llvm.ABISize(td, llvm.TypeOf(stored_val)))
                            ):
                                rel_offset = target_offset - cur_offset
                                if llvm.IsConstant(stored_val):
                                    _collect_fn_ptrs_in_const_at_offset(
                                        llvm, td, stored_val, rel_offset, allowed_params, out
                                    )
                                else:
                                    trace_handler_ptrs(
                                        stored_val, u_fn, allowed_params, out, seen, cur_depth + 1, rel_offset
                                    )
                    elif u_op == ATOMIC_RMW:
                        if (
                            matches_offset
                            and llvm.GetAtomicRMWBinOp(u) == ATOMIC_RMW_XCHG
                            and llvm.GetOperand(u, 0) == cur_val
                        ):
                            next_off = None if (target_offset is None or cur_offset is None) else 0
                            trace_handler_ptrs(
                                llvm.GetOperand(u, 1), u_fn, allowed_params, out, seen, cur_depth + 1, next_off
                            )
                    elif u_op == ATOMIC_CMP_XCHG:
                        if matches_offset and llvm.GetOperand(u, 0) == cur_val:
                            next_off = None if (target_offset is None or cur_offset is None) else 0
                            trace_handler_ptrs(
                                llvm.GetOperand(u, 2), u_fn, allowed_params, out, seen, cur_depth + 1, next_off
                            )
                    elif llvm.IsACallInst(u) or llvm.IsAInvoke(u):
                        callee = llvm.CalledValue(u)
                        if (
                            callee
                            and llvm.IsAFunction(callee)
                            and llvm.NumArgOperands(u) >= 2
                            and llvm.GetOperand(u, 0) == cur_val
                        ):
                            cname = llvm.name(callee)
                            if _is_memcopy_callee(cname):
                                if matches_offset:
                                    next_off = None if (target_offset is None or cur_offset is None) else 0
                                    trace_handler_ptrs(
                                        llvm.GetOperand(u, 1),
                                        u_fn,
                                        allowed_params,
                                        out,
                                        seen,
                                        cur_depth + 1,
                                        next_off,
                                    )
                                elif target_offset is not None and cur_offset is not None and cur_offset < target_offset:
                                    copy_len = _memcopy_const_bytes(llvm, u, cname)
                                    if copy_len is None or target_offset < cur_offset + copy_len:
                                        trace_handler_ptrs(
                                            llvm.GetOperand(u, 1),
                                            u_fn,
                                            allowed_params,
                                            out,
                                            seen,
                                            cur_depth + 1,
                                            target_offset - cur_offset,
                                        )
                    elif u_op == GET_ELEMENT_PTR and llvm.GetOperand(u, 0) == cur_val:
                        step = _gep_const_byte_offset(llvm, td, u)
                        next_offset = None if (cur_offset is None or step is None) else cur_offset + step
                        walk(u, next_offset, cur_depth + 1)
                    elif u_op in CASTS:
                        walk(u, cur_offset, cur_depth + 1)
                    elif llvm.IsAPHINode(u):
                        walk(u, cur_offset, cur_depth + 1)
                    elif llvm.IsASelectInst(u) and cur_val in (llvm.GetOperand(u, 1), llvm.GetOperand(u, 2)):
                        walk(u, cur_offset, cur_depth + 1)
                elif llvm.IsAConstantExpr(u):
                    u_op = llvm.ConstOpcode(u)
                    if u_op == GET_ELEMENT_PTR and llvm.GetOperand(u, 0) == cur_val:
                        step = _gep_const_byte_offset(llvm, td, u)
                        next_offset = None if (cur_offset is None or step is None) else cur_offset + step
                        walk(u, next_offset, cur_depth + 1)
                    elif u_op in CASTS:
                        walk(u, cur_offset, cur_depth + 1)

        walk(base_val, 0, depth)

    def trace_handler_ptrs(
        val,
        fn_obj,
        allowed_params: tuple[int, ...],
        out: set[str],
        seen: set,
        depth: int = 0,
        pending_offset: int | None = 0,
    ) -> None:
        if not val or (val, fn_obj, allowed_params, pending_offset) in seen or depth > 12:
            return
        seen.add((val, fn_obj, allowed_params, pending_offset))
        val, step_offset = _resolve_ptr_base_and_offset(llvm, td, val)
        total_offset = None if (pending_offset is None or step_offset is None) else pending_offset + step_offset
        if llvm.IsAFunction(val):
            if _is_valid_handler_fn(llvm, val, allowed_params):
                out.add(llvm.name(val))
            return
        if llvm.IsAGlobalVariable(val):
            init = llvm.GetInitializer(val)
            if init:
                _collect_fn_ptrs_in_const_at_offset(llvm, td, init, total_offset, allowed_params, out)
            if not llvm.IsGlobalConstant(val):
                trace_global_atomic_writes(val, total_offset, allowed_params, out, seen, depth + 1)
            return
        if llvm.IsConstant(val):
            if total_offset:
                _collect_fn_ptrs_in_const_at_offset(llvm, td, val, total_offset, allowed_params, out)
            else:
                _collect_fn_ptrs_in_const(llvm, val, allowed_params, out, set())
            return
        if llvm.IsASelectInst(val):
            trace_handler_ptrs(llvm.GetOperand(val, 1), fn_obj, allowed_params, out, seen, depth + 1, total_offset)
            trace_handler_ptrs(llvm.GetOperand(val, 2), fn_obj, allowed_params, out, seen, depth + 1, total_offset)
            return
        if llvm.IsAPHINode(val):
            for i in range(llvm.CountIncoming(val)):
                trace_handler_ptrs(llvm.IncomingValue(val, i), fn_obj, allowed_params, out, seen, depth + 1, total_offset)
            return
        if llvm.IsAInstruction(val):
            if llvm.IsAAllocaInst(val):
                for dst_offset, write_size, sv in get_stores(fn_obj).get(val, ()):
                    if total_offset is None or dst_offset is None:
                        trace_handler_ptrs(sv, fn_obj, allowed_params, out, seen, depth + 1, None)
                    elif dst_offset == total_offset:
                        trace_handler_ptrs(sv, fn_obj, allowed_params, out, seen, depth + 1, 0)
                    elif dst_offset < total_offset:
                        if write_size is None or total_offset < dst_offset + write_size:
                            trace_handler_ptrs(
                                sv, fn_obj, allowed_params, out, seen, depth + 1, total_offset - dst_offset
                            )
                    elif total_offset == 0:
                        trace_handler_ptrs(sv, fn_obj, allowed_params, out, seen, depth + 1, 0)
                return
            if llvm.IsALoadInst(val):
                if llvm.TypeKind(llvm.TypeOf(val)) == POINTER:
                    next_off = None if total_offset != 0 else 0
                else:
                    next_off = total_offset
                trace_handler_ptrs(llvm.GetOperand(val, 0), fn_obj, allowed_params, out, seen, depth + 1, next_off)
                return
            op = llvm.InstOpcode(val)
            if op == ATOMIC_RMW:
                if llvm.GetAtomicRMWBinOp(val) == ATOMIC_RMW_XCHG:
                    next_off = None if total_offset != 0 else 0
                    trace_handler_ptrs(llvm.GetOperand(val, 0), fn_obj, allowed_params, out, seen, depth + 1, next_off)
                    trace_handler_ptrs(llvm.GetOperand(val, 1), fn_obj, allowed_params, out, seen, depth + 1, next_off)
                return
            if op == ATOMIC_CMP_XCHG:
                next_off = None if total_offset != 0 else 0
                trace_handler_ptrs(llvm.GetOperand(val, 0), fn_obj, allowed_params, out, seen, depth + 1, next_off)
                trace_handler_ptrs(llvm.GetOperand(val, 2), fn_obj, allowed_params, out, seen, depth + 1, next_off)
                return
            if op in HANDLER_PASSTHROUGH_OPCODES or op in CASTS:
                next_off = total_offset if op in CASTS else 0
                for i in range(llvm.NumOperands(val)):
                    trace_handler_ptrs(llvm.GetOperand(val, i), fn_obj, allowed_params, out, seen, depth + 1, next_off)
                return
        if llvm.IsAArgument(val):
            n_params = llvm.CountParams(fn_obj)
            for p_idx in range(n_params):
                if llvm.GetParam(fn_obj, p_idx) == val:
                    for u in _users(llvm, fn_obj):
                        if (llvm.IsACallInst(u) or llvm.IsAInvoke(u)) and llvm.CalledValue(u) == fn_obj:
                            if p_idx < llvm.NumArgOperands(u):
                                caller_fn = llvm.BlockParent(llvm.InstParent(u))
                                trace_handler_ptrs(
                                    llvm.GetOperand(u, p_idx),
                                    caller_fn,
                                    allowed_params,
                                    out,
                                    seen,
                                    depth + 1,
                                    total_offset,
                                )
                    return

    for fname, fn in fn_map.items():
        for inst in _instructions(llvm, fn):
            if not (llvm.IsACallInst(inst) or llvm.IsAInvoke(inst)):
                continue
            callee = llvm.CalledValue(inst)
            if not (callee and llvm.IsAFunction(callee)):
                continue
            cname = llvm.name(callee)
            if _is_fork_callee(cname):
                fork_roots.add(fname)
            if _is_sigaction_installer_callee(cname):
                is_atexit = "atexit" in cname
                n_args = llvm.NumArgOperands(inst)
                arg_indices = (0,) if is_atexit else ((1,) if n_args >= 2 else range(n_args))
                allowed_params = (0, 1) if is_atexit else (1, 3)
                for a in arg_indices:
                    if a < n_args:
                        trace_handler_ptrs(llvm.GetOperand(inst, a), fn, allowed_params, signal_handlers, set())
            elif _is_pthread_atfork_callee(cname):
                n_args = llvm.NumArgOperands(inst)
                for a in range(min(3, n_args)):
                    trace_handler_ptrs(llvm.GetOperand(inst, a), fn, (0,), fork_roots, set())

    roots = {
        "crash": crash_roots,
        "signal": signal_handlers,
        "fork": fork_roots,
        "inflate": inflate_roots,
    }
    def collect_any_fn_ptrs(val, out: set[str], seen_vals: set[int], depth: int = 0) -> None:
        if not val or val in seen_vals or depth > 6:
            return
        seen_vals.add(val)
        if llvm.IsAFunction(val):
            if not llvm.IsDeclaration(val):
                out.add(llvm.name(val))
            return
        if llvm.IsAGlobalVariable(val):
            init = llvm.GetInitializer(val)
            if init:
                collect_any_fn_ptrs(init, out, seen_vals, depth + 1)
            return
        if llvm.IsConstant(val):
            for i in range(llvm.NumOperands(val)):
                collect_any_fn_ptrs(llvm.GetOperand(val, i), out, seen_vals, depth + 1)

    all_roots = crash_roots | signal_handlers | fork_roots | inflate_roots
    visited: set[str] = set()
    seen_const_ops: set[int] = set()
    queue = collections.deque(r for r in all_roots if r in fn_map)
    while queue:
        cur = queue.popleft()
        if cur in visited:
            continue
        visited.add(cur)
        for inst in _instructions(llvm, fn_map[cur]):
            if llvm.IsACallInst(inst) or llvm.IsAInvoke(inst):
                callee = llvm.CalledValue(inst)
                if callee and llvm.IsAFunction(callee) and not llvm.IsDeclaration(callee):
                    cn = llvm.name(callee)
                    if cn not in visited and cn in fn_map:
                        queue.append(cn)
            # Also follow function pointers in referenced constants/vtables
            # across all reachable functions (for example `std.Io.Reader.VTable`
            # in `flate.Decompress` or `std.Io.Writer.VTable` in `crash_panic`
            # helpers) so indirect vtable callees can never self-deadlock or fault.
            found_indirect: set[str] = set()
            for op_idx in range(llvm.NumOperands(inst)):
                op = llvm.GetOperand(inst, op_idx)
                if op and op not in seen_const_ops and (llvm.IsConstant(op) or llvm.IsAGlobalVariable(op)):
                    seen_const_ops.add(op)
                    collect_any_fn_ptrs(op, found_indirect, set())
            for cn in found_indirect:
                if cn not in visited and cn in fn_map:
                    queue.append(cn)
    return roots, visited


def _propagate_outlined_protected(llvm: Llvm, fn_map: dict[str, object], protected: set[str]) -> set[str]:
    outlined_callers: dict[str, set[str]] = collections.defaultdict(set)
    for name, fn in fn_map.items():
        if name.startswith((OUTLINED_PREFIX, "pgso.merged.", "_pgso.merged.")):
            for u in _users(llvm, fn):
                if llvm.IsAInstruction(u):
                    outlined_callers[name].add(llvm.name(llvm.BlockParent(llvm.InstParent(u))))
    out = set(protected)
    changed = True
    while changed:
        changed = False
        for callee, callers in outlined_callers.items():
            if callee not in out and any(c in out for c in callers):
                out.add(callee)
                changed = True
    return out


def _is_constant_tbaa(llvm: Llvm, md) -> bool:
    """Whether a `!tbaa` metadata node marks the access as immutable/constant
    memory (`isConstant != 0`)."""
    n = llvm.GetMDNodeNumOperands(md)
    if n < 3:
        return False
    ops = (P * n)()
    llvm.GetMDNodeOperands(md, ops)
    if llvm.IsAMDString(ops[0]):
        flag = ops[2]
    elif n in (4, 5):
        flag = ops[n - 1]
    elif n == 3:
        return False
    else:
        return True
    return bool(flag and llvm.IsAConstantInt(flag) and llvm.ConstZExt(flag) != 0)


_INFLATE_STRIP_CALLSITE_ATTRS = ("memory", "readonly", "readnone", "writeonly", "nosync", "willreturn", "mustprogress", "speculatable")
_INFLATE_STRIP_LOAD_MD = ("invariant.load", "tbaa.struct", "invariant.group", "noalias", "alias.scope")
_INFLATE_STRIP_MEMOP_MD = ("tbaa.struct", "noalias", "alias.scope")
_INFLATE_PTR_CASTS = frozenset(CASTS) - {TRUNC}
_INFLATE_PEEL_OPCODES = frozenset((GET_ELEMENT_PTR, 41, 60, FREEZE, 69))
_INFLATE_PTR_OR_AGG = frozenset((POINTER, STRUCT, ARRAY))
_INFLATE_EXTRACT_OPCODES = frozenset((EXTRACT_ELEMENT, EXTRACT_VALUE))
_INFLATE_MEMCPY = ("llvm.memcpy.", "llvm.memmove.")
_INFLATE_NOESCAPE = ("llvm.memset.", "llvm.dbg.", "llvm.lifetime.", "llvm.assume")
_LOCAL_LINKAGES = (INTERNAL_LINKAGE, PRIVATE_LINKAGE)


def _peel_callable(llvm: Llvm, val):
    seen = set()
    while val and val not in seen:
        seen.add(val)
        if llvm.IsAFunction(val):
            return val
        if llvm.IsAGlobalAlias(val):
            val = llvm.AliasTarget(val)
        elif llvm.IsAConstantExpr(val) and llvm.ConstOpcode(val) in (41, 60):
            val = llvm.GetOperand(val, 0)
        else:
            break
    return None


def _peel_ptr_base(llvm: Llvm, val):
    seen = set()
    while val and val not in seen:
        seen.add(val)
        if llvm.IsAGlobalAlias(val):
            val = llvm.AliasTarget(val)
        elif (llvm.IsAInstruction(val) and llvm.InstOpcode(val) in _INFLATE_PEEL_OPCODES) or (
            llvm.IsAConstantExpr(val) and llvm.ConstOpcode(val) in _INFLATE_PEEL_OPCODES
        ):
            val = llvm.GetOperand(val, 0)
        else:
            break
    return val


def _is_call_or_invoke(llvm: Llvm, inst) -> bool:
    return bool(llvm.IsACallInst(inst) or llvm.IsAInvoke(inst))


def _is_addr_taken(llvm: Llvm, fn) -> bool:
    stack, seen = [fn], {fn}
    while stack:
        cur = stack.pop()
        for user in _users(llvm, cur):
            if llvm.IsAGlobalAlias(user):
                if user not in seen:
                    seen.add(user)
                    stack.append(user)
            elif not (
                _is_call_or_invoke(llvm, user)
                and llvm.CalledValue(user) == cur
                and all(llvm.GetOperand(user, i) != cur for i in range(llvm.NumArgOperands(user)))
            ):
                return True
    return False


def _strip_inst_md(llvm: Llvm, inst, md_kinds: tuple[int, ...], tbaa_kind: int | None) -> None:
    for kind in md_kinds:
        if llvm.GetMetadata(inst, kind):
            llvm.SetMetadata(inst, kind, None)
    if tbaa_kind is not None:
        tbaa = llvm.GetMetadata(inst, tbaa_kind)
        if tbaa and _is_constant_tbaa(llvm, tbaa):
            llvm.SetMetadata(inst, tbaa_kind, None)


def _strip_inflate_side_effects(
    llvm: Llvm, ctx, mod, seeded_fns, inflated_globals, *, skip_fns=(), ignore_values=(), ptr_globals=()
) -> None:
    """Strips stale side-effect attributes, `noalias`, and immutability/aliasing
    metadata after inserting lazy-inflation guards into `seeded_fns`."""
    skip_set = {p for fn in skip_fns if (p := _peel_callable(llvm, fn) or fn)}
    ignore_set = {v for v in ignore_values if v} | {p for v in ignore_values if (p := _peel_callable(llvm, v))}
    seeded_set = {p for fn in seeded_fns if (p := _peel_callable(llvm, fn)) and p not in skip_set}
    ptr_global_set = {g for g in ptr_globals if g}
    if not seeded_set and not inflated_globals:
        return
    cs_kinds = tuple(k for name in _INFLATE_STRIP_CALLSITE_ATTRS if (k := llvm.kind(name)))
    noalias_kind = llvm.kind("noalias")
    def md_id(name: str) -> int:
        return llvm.GetMDKindIDInContext(ctx, name.encode(), len(name))

    load_md_kinds = tuple(md_id(n) for n in _INFLATE_STRIP_LOAD_MD)
    memop_md_kinds = tuple(md_id(n) for n in _INFLATE_STRIP_MEMOP_MD)
    tbaa_kind = md_id("tbaa")

    defined_fns, addr_taken_fns = [], []
    direct_callers: dict = collections.defaultdict(set)
    direct_call_sites: dict = collections.defaultdict(list)
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            defined_fns.append(fn)
            for inst in _instructions(llvm, fn):
                if _is_call_or_invoke(llvm, inst) and (callee := _peel_callable(llvm, llvm.CalledValue(inst))):
                    direct_callers[callee].add(fn)
                    direct_call_sites[callee].append(inst)
            if _is_addr_taken(llvm, fn):
                addr_taken_fns.append(fn)
        fn = llvm.NextFunction(fn)
    addr_taken_set = set(addr_taken_fns)

    mutated_fns, queue = set(seeded_set), collections.deque(seeded_set)
    while queue:
        for caller in direct_callers[queue.popleft()]:
            if caller not in mutated_fns and caller not in skip_set:
                mutated_fns.add(caller)
                queue.append(caller)

    # Depth: 0 = plain tainted bytes, 1 = holds depth-0 ptrs, 2 = holds depth-1+ ptrs.
    tainted, tainted_params, store_seen = {}, set(), {}
    tainted_loads, tainted_memops, inv_starts, inv_ends = set(), set(), set(), set()
    work, heap_escaped = collections.deque(), False
    def is_local(b) -> bool:
        return bool(llvm.IsAAllocaInst(b) or (llvm.IsAGlobalVariable(b) and llvm.GetLinkage(b) in _LOCAL_LINKAGES))

    def is_ptr_or_agg(v) -> bool:
        return llvm.TypeKind(llvm.TypeOf(v)) in _INFLATE_PTR_OR_AGG

    def enqueue(val, depth: int = 0) -> None:
        if val and val not in ignore_set and depth > tainted.get(val, -1):
            tainted[val] = depth
            work.append(val)

    def _taint_store_dest(dest, encl_fn, seen: dict, depth: int) -> None:
        nonlocal heap_escaped
        stack = [(dest, encl_fn)]
        while stack:
            cur_dest, cur_fn = stack.pop()
            base = _peel_ptr_base(llvm, cur_dest)
            if not base or seen.get(base, 0) >= depth:
                continue
            seen[base] = depth
            if is_local(base):
                enqueue(base, depth)
                continue
            if llvm.IsAArgument(base) and cur_fn:
                for pi in range(llvm.CountParams(cur_fn)):
                    if llvm.GetParam(cur_fn, pi) == base:
                        for cs in direct_call_sites[cur_fn]:
                            if pi < llvm.NumArgOperands(cs):
                                stack.append((llvm.GetOperand(cs, pi), llvm.BlockParent(llvm.InstParent(cs))))
                        if cur_fn in addr_taken_set or llvm.GetLinkage(cur_fn) not in _LOCAL_LINKAGES:
                            heap_escaped = True
                        break
                else:
                    heap_escaped = True
                continue
            heap_escaped = True

    for glob in inflated_globals:
        enqueue(glob, 2 if glob in ptr_global_set else 0)
    while work:
        val = work.popleft()
        depth = tainted[val]
        for user in _users(llvm, val):
            if user in ignore_set:
                continue
            if not llvm.IsAInstruction(user):
                if llvm.IsAGlobalVariable(user):
                    enqueue(user, min(depth + 1, 2))
                elif llvm.IsAGlobalAlias(user) or (
                    llvm.IsConstant(user) and not (llvm.IsAConstantExpr(user) and llvm.ConstOpcode(user) == TRUNC)
                ):
                    enqueue(user, depth)
                continue
            enclosing = llvm.BlockParent(llvm.InstParent(user))
            if enclosing in ignore_set:
                continue
            if llvm.IsALoadInst(user) and llvm.GetOperand(user, 0) == val:
                tainted_loads.add(user)
                if is_ptr_or_agg(user):
                    enqueue(user, 2 if depth >= 2 else 0)
            elif llvm.IsAStoreInst(user) and llvm.GetOperand(user, 0) == val:
                _taint_store_dest(llvm.GetOperand(user, 1), enclosing, store_seen, min(depth + 1, 2))
            elif llvm.IsAGEPInst(user) or llvm.IsAPHINode(user) or (
                llvm.IsASelectInst(user) and val in (llvm.GetOperand(user, 1), llvm.GetOperand(user, 2))
            ):
                enqueue(user, depth)
            elif llvm.IsAReturn(user) and llvm.NumOperands(user) > 0 and llvm.GetOperand(user, 0) == val:
                for cs in direct_call_sites[enclosing]:
                    enqueue(cs, depth)
                heap_escaped = heap_escaped or enclosing in addr_taken_set or llvm.GetLinkage(enclosing) not in _LOCAL_LINKAGES
            elif _is_call_or_invoke(llvm, user):
                raw_callee = llvm.CalledValue(user)
                callee = _peel_callable(llvm, raw_callee)
                if callee in ignore_set:
                    continue
                n_args, cname = llvm.NumArgOperands(user), llvm.name(callee) if callee else ""
                if cname.startswith("llvm.invariant.start") and n_args >= 2 and llvm.GetOperand(user, 1) == val:
                    inv_starts.add(user)
                elif cname.startswith("llvm.invariant.end") and (
                    (n_args >= 3 and llvm.GetOperand(user, 2) == val) or (n_args >= 1 and llvm.GetOperand(user, 0) == val)
                ):
                    inv_ends.add(user)
                elif cname.startswith(_INFLATE_MEMCPY):
                    tainted_memops.add(user)
                    if n_args >= 2 and llvm.GetOperand(user, 1) == val:
                        dst = llvm.GetOperand(user, 0)
                        if depth > 0:
                            _taint_store_dest(dst, enclosing, store_seen, depth)
                        elif is_local(base := _peel_ptr_base(llvm, dst)):
                            enqueue(base, 0)
                elif cname.startswith(_INFLATE_NOESCAPE):
                    continue
                elif callee and not llvm.IsDeclaration(callee):
                    for i in range(min(n_args, llvm.CountParams(callee))):
                        if llvm.GetOperand(user, i) == val:
                            enqueue(llvm.GetParam(callee, i), depth)
                            tainted_params.add((callee, i))
                elif callee or not llvm.IsAInlineAsm(raw_callee):
                    tainted_memops.add(user)
                    if is_ptr_or_agg(user):
                        enqueue(user, depth)
                    if not callee:
                        for i in range(n_args):
                            if llvm.GetOperand(user, i) == val:
                                for af in addr_taken_fns:
                                    if af not in ignore_set and i < llvm.CountParams(af) and is_ptr_or_agg(p := llvm.GetParam(af, i)):
                                        enqueue(p, depth)
                                        tainted_params.add((af, i))
            else:
                op = llvm.InstOpcode(user)
                if op in _INFLATE_PTR_CASTS or (op in HANDLER_PASSTHROUGH_OPCODES and (op not in _INFLATE_EXTRACT_OPCODES or is_ptr_or_agg(user))):
                    enqueue(user, depth)

    for mfn in mutated_fns:
        for kind in cs_kinds:
            llvm.RemoveEnumAttrAt(mfn, FUNCTION_INDEX, kind)
        call_sites = [cs for cs in direct_call_sites[mfn] if llvm.BlockParent(llvm.InstParent(cs)) not in skip_set]
        for cs in call_sites:
            for kind in cs_kinds:
                llvm.RemoveCallSiteEnumAttr(cs, FUNCTION_INDEX, kind)
            _strip_inst_md(llvm, cs, memop_md_kinds, tbaa_kind)
        if noalias_kind:
            is_seed = mfn in seeded_set
            for i in range(llvm.CountParams(mfn)):
                if llvm.TypeKind(llvm.TypeOf(llvm.GetParam(mfn, i))) == POINTER and (is_seed or heap_escaped or (mfn, i) in tainted_params):
                    llvm.RemoveEnumAttrAt(mfn, 1 + i, noalias_kind)
                    for cs in call_sites:
                        if i < llvm.NumArgOperands(cs):
                            llvm.RemoveCallSiteEnumAttr(cs, 1 + i, noalias_kind)

    if heap_escaped:
        for dfn in (f for f in defined_fns if f not in ignore_set):
            for inst in _instructions(llvm, dfn):
                if llvm.IsALoadInst(inst) and not llvm.IsAAllocaInst(_peel_ptr_base(llvm, llvm.GetOperand(inst, 0))):
                    tainted_loads.add(inst)
                elif _is_call_or_invoke(llvm, inst):
                    callee = _peel_callable(llvm, llvm.CalledValue(inst))
                    cname, n_args = (llvm.name(callee) if callee else ""), llvm.NumArgOperands(inst)
                    if cname.startswith(_INFLATE_MEMCPY):
                        tainted_memops.add(inst)
                    elif cname.startswith("llvm.invariant.start") and n_args >= 2 and not llvm.IsAAllocaInst(_peel_ptr_base(llvm, llvm.GetOperand(inst, 1))):
                        inv_starts.add(inst)
                    elif cname.startswith("llvm.invariant.end") and n_args >= 3 and not llvm.IsAAllocaInst(_peel_ptr_base(llvm, llvm.GetOperand(inst, 2))):
                        inv_ends.add(inst)

    for ld in tainted_loads:
        _strip_inst_md(llvm, ld, load_md_kinds, tbaa_kind)
    for mc in tainted_memops:
        _strip_inst_md(llvm, mc, memop_md_kinds, tbaa_kind)
    for start in inv_starts:
        for user in _users(llvm, start):
            if _is_call_or_invoke(llvm, user) and (callee := _peel_callable(llvm, llvm.CalledValue(user))) and llvm.name(callee).startswith("llvm.invariant.end"):
                inv_ends.add(user)
    for end in inv_ends:
        llvm.Erase(end)
    for start in inv_starts - inv_ends:
        if llvm.FirstUse(start):
            llvm.ReplaceAllUses(start, llvm.GetPoison(llvm.TypeOf(start)))
        llvm.Erase(start)


def _is_i8_array_global(llvm: Llvm, glob) -> bool:
    ty = llvm.GlobalValueType(glob)
    return (
        llvm.TypeKind(ty) == ARRAY
        and llvm.TypeKind(llvm.ElementType(ty)) == INTEGER
        and llvm.IntWidth(llvm.ElementType(ty)) == 8
    )


def _is_binary_or_compressed_i8(raw: bytes, gname: str, readers: set[str]) -> bool:
    if gname.startswith(("pgso.", "_pgso.")) or any(
        "cold_blob" in r or "core.notifications.sound" in r for r in readers
    ):
        return True
    if raw.startswith(b"caff\x00"):
        return True
    if len(raw) >= 32:
        try:
            text = raw.decode("utf-8")
            if sum(1 for c in text if c.isprintable() or c in "\n\r\t\x00") / len(text) < 0.60:
                return True
        except UnicodeDecodeError:
            if sum(1 for b in raw if 32 <= b < 127 or b in (9, 10, 13, 0)) / len(raw) < 0.55:
                return True
    return False


def _serialize_cold_const(llvm: Llvm, td, value, base: int, image: bytearray) -> None:
    """Serializes any non-relocated LLVM constant (including dense numeric/float
    arrays and structs) into little-endian bytes; raises `_Skip` on relocations."""
    if llvm.IsUndef(value) or llvm.IsNull(value):
        return
    ty = llvm.TypeOf(value)
    kind = llvm.TypeKind(ty)
    if kind == STRUCT:
        for i in range(llvm.CountStructElems(ty)):
            elem = llvm.AggElem(value, i)
            if elem:
                _serialize_cold_const(llvm, td, elem, base + llvm.OffsetOfElement(td, ty, i), image)
        return
    if kind == ARRAY:
        element = llvm.ElementType(ty)
        if llvm.IsAConstantDataSequential(value):
            if llvm.TypeKind(element) == INTEGER and llvm.IntWidth(element) == 8:
                length = C.c_size_t()
                raw = C.string_at(llvm.GetAsString(value, C.byref(length)), length.value)
                image[base:base + len(raw)] = raw
                return
            stride = llvm.ABISize(td, element)
            for i in range(llvm.ArrayLen(ty)):
                elem = llvm.AggElem(value, i)
                if not elem:
                    raise _Skip("unreadable cds element")
                _serialize_cold_const(llvm, td, elem, base + i * stride, image)
            return
        stride = llvm.ABISize(td, element)
        for i in range(llvm.ArrayLen(ty)):
            item = llvm.AggElem(value, i)
            if not item:
                raise _Skip("unreadable array element")
            _serialize_cold_const(llvm, td, item, base + i * stride, image)
        return
    if kind == INTEGER and llvm.IsAConstantInt(value):
        bw = llvm.IntWidth(ty)
        if bw <= 64:
            width = (bw + 7) // 8
            image[base:base + width] = llvm.ConstZExt(value).to_bytes(8, "little")[:width]
            return
        raise _Skip("integer wider than 64 bits")
    if kind in FLOATS and llvm.IsAConstantFP(value):
        loses = C.c_int(0)
        val = llvm.ConstRealGetDouble(value, C.byref(loses))
        if kind == 2:
            image[base:base + 4] = struct.pack("<f", val)
            return
        if kind == 3:
            image[base:base + 8] = struct.pack("<d", val)
            return
    if kind == POINTER and llvm.IsAConstantExpr(value) and llvm.ConstOpcode(value) == INT_TO_PTR:
        inner = llvm.GetOperand(value, 0)
        if llvm.IsAConstantInt(inner) and llvm.IntWidth(llvm.TypeOf(inner)) <= 64:
            image[base:base + 8] = llvm.ConstZExt(inner).to_bytes(8, "little")
            return
    raise _Skip("relocated or unsupported constant")


def _uleb128(value: int) -> bytes:
    if value < 0:
        raise PassError(f"negative uleb128 value: {value}")
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def _sleb128(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if (value == 0 and (byte & 0x40) == 0) or (value == -1 and (byte & 0x40) != 0):
            out.append(byte)
            return bytes(out)
        out.append(byte | 0x80)


def _parse_cold_data_ptr(llvm: Llvm, td, value):
    """Returns `(target_global, addend)` iff `value` is a constant pointer to a
    defined addrspace-0 non-TLS `GlobalVariable` (with optional constant GEP
    byte addend fitting signed `i32`), `("NULL", 0)` for null, or `("INT", n)`
    for constant `inttoptr`. Rejects functions, blockaddresses, aliases,
    declarations, TLS globals, and non-zero address spaces."""
    if llvm.PointerAddressSpace(llvm.TypeOf(value)) != 0:
        return None
    addend = 0
    cur = value
    for _ in range(16):
        if llvm.IsNull(cur):
            return ("NULL", 0) if addend == 0 else ("INT", addend & 0xFFFFFFFFFFFFFFFF)
        if llvm.IsAGlobalVariable(cur):
            if (
                llvm.IsDeclaration(cur)
                or llvm.IsThreadLocal(cur)
                or llvm.PointerAddressSpace(llvm.TypeOf(cur)) != 0
            ):
                return None
            if not (_I32_MIN <= addend <= _I32_MAX):
                return None
            return (cur, addend)
        if llvm.IsAFunction(cur) or llvm.IsAGlobalAlias(cur):
            return None
        if llvm.IsAConstantExpr(cur):
            op = llvm.ConstOpcode(cur)
            if op == GET_ELEMENT_PTR:
                base = llvm.GetOperand(cur, 0)
                ty = llvm.GEPSourceType(cur)
                n_ops = llvm.NumOperands(cur)
                off = 0
                for idx_i in range(1, n_ops):
                    idx_v = llvm.GetOperand(cur, idx_i)
                    if not llvm.IsAConstantInt(idx_v) or llvm.IntWidth(llvm.TypeOf(idx_v)) > 64:
                        return None
                    idx = llvm.ConstSExt(idx_v)
                    if idx_i == 1:
                        off += idx * int(llvm.ABISize(td, ty))
                    else:
                        tk = llvm.TypeKind(ty)
                        if tk == STRUCT:
                            if idx < 0 or idx >= llvm.CountStructElems(ty):
                                return None
                            off += int(llvm.OffsetOfElement(td, ty, idx))
                            ty = llvm.StructElemType(ty, idx)
                        elif tk == ARRAY:
                            elem = llvm.ElementType(ty)
                            off += idx * int(llvm.ABISize(td, elem))
                            ty = elem
                        else:
                            return None
                addend += off
                cur = base
                continue
            if op == 41:  # bitcast
                cur = llvm.GetOperand(cur, 0)
                continue
            if op == INT_TO_PTR:
                inner = llvm.GetOperand(cur, 0)
                if llvm.IsAConstantInt(inner) and llvm.IntWidth(llvm.TypeOf(inner)) <= 64:
                    return ("INT", (int(llvm.ConstZExt(inner)) + addend) & 0xFFFFFFFFFFFFFFFF)
                return None
        return None
    return None


def _serialize_cold_const_with_ptrs(
    llvm: Llvm,
    td,
    value,
    base: int,
    image: bytearray,
    relocs: list[tuple[int, int, int]],
) -> None:
    """Serializes a constant into little-endian bytes, recording 8-byte-aligned
    data-global pointer relocations `(slot_off, target_glob, addend)` in
    `relocs` while leaving their 8-byte slots zeroed in `image`."""
    if llvm.IsUndef(value) or llvm.IsNull(value):
        return
    ty = llvm.TypeOf(value)
    kind = llvm.TypeKind(ty)
    if kind == STRUCT:
        for i in range(llvm.CountStructElems(ty)):
            elem = llvm.AggElem(value, i)
            if elem:
                _serialize_cold_const_with_ptrs(
                    llvm, td, elem, base + int(llvm.OffsetOfElement(td, ty, i)), image, relocs
                )
        return
    if kind == ARRAY:
        element = llvm.ElementType(ty)
        if llvm.IsAConstantDataSequential(value):
            if llvm.TypeKind(element) == INTEGER and llvm.IntWidth(element) == 8:
                length = C.c_size_t()
                raw = C.string_at(llvm.GetAsString(value, C.byref(length)), length.value)
                image[base:base + len(raw)] = raw
                return
            stride = int(llvm.ABISize(td, element))
            for i in range(llvm.ArrayLen(ty)):
                elem = llvm.AggElem(value, i)
                if not elem:
                    raise _Skip("unreadable cds element")
                _serialize_cold_const_with_ptrs(llvm, td, elem, base + i * stride, image, relocs)
            return
        stride = int(llvm.ABISize(td, element))
        for i in range(llvm.ArrayLen(ty)):
            item = llvm.AggElem(value, i)
            if not item:
                raise _Skip("unreadable array element")
            _serialize_cold_const_with_ptrs(llvm, td, item, base + i * stride, image, relocs)
        return
    if kind == INTEGER and llvm.IsAConstantInt(value):
        bw = llvm.IntWidth(ty)
        if bw <= 64:
            width = (bw + 7) // 8
            image[base:base + width] = llvm.ConstZExt(value).to_bytes(8, "little")[:width]
            return
        raise _Skip("integer wider than 64 bits")
    if kind in FLOATS and llvm.IsAConstantFP(value):
        loses = C.c_int(0)
        val = llvm.ConstRealGetDouble(value, C.byref(loses))
        if kind == 2:
            image[base:base + 4] = struct.pack("<f", val)
            return
        if kind == 3:
            image[base:base + 8] = struct.pack("<d", val)
            return
    if kind == POINTER:
        parsed = _parse_cold_data_ptr(llvm, td, value)
        if parsed is None:
            raise _Skip("non-data or unsupported pointer")
        tgt, addend = parsed
        if tgt == "NULL":
            return
        if tgt == "INT":
            image[base:base + 8] = addend.to_bytes(8, "little")
            return
        if base % 8 != 0:
            raise _Skip("unaligned pointer slot")
        relocs.append((base, tgt, addend))
        return
    raise _Skip("unsupported constant")


def _trace_cold_rodata_use_sites(llvm: Llvm, glob):
    """Returns `(fn_to_insts, unwalkable, via_globals)` where `fn_to_insts` maps
    each reading function's name to `(inst, operand_value)` pairs. Rejects any
    global reachable through a non-internal, writable, `llvm.used`, or unwalkable
    root so no unguarded reader can ever see uninflated bytes."""
    fn_insts: dict[str, list[tuple[int, int]]] = collections.defaultdict(list)
    via_globals: set[str] = set()
    unwalkable = False
    stack = [(glob, 0)]
    seen: set[int] = set()
    while stack:
        val, depth = stack.pop()
        if val in seen:
            continue
        seen.add(val)
        if depth > 14:
            unwalkable = True
            continue
        for user in _users(llvm, val):
            if llvm.IsAInstruction(user):
                fn = llvm.BlockParent(llvm.InstParent(user))
                fn_insts[llvm.name(fn)].append((user, val))
            elif llvm.IsAGlobalAlias(user):
                unwalkable = True
            elif llvm.IsAGlobalVariable(user):
                gname = llvm.name(user)
                if (
                    gname in ("llvm.used", "llvm.compiler.used")
                    or llvm.GetLinkage(user) not in (INTERNAL_LINKAGE, PRIVATE_LINKAGE)
                    or not llvm.IsGlobalConstant(user)
                ):
                    unwalkable = True
                    continue
                via_globals.add(gname)
                stack.append((user, depth + 1))
            elif llvm.IsConstant(user):
                stack.append((user, depth + 1))
            else:
                unwalkable = True
    return fn_insts, unwalkable, via_globals


def _compute_idom(llvm: Llvm, fn) -> tuple[dict[int, int], dict[int, int]]:
    """Cooper-Harvey-Kennedy immediate dominator tree for blocks reachable from
    `fn`'s entry block."""
    entry = llvm.EntryBlock(fn)
    succs: dict[int, list[int]] = {}
    preds: dict[int, list[int]] = collections.defaultdict(list)
    visited: set[int] = {entry}
    postorder: list[int] = []
    dfs_stack: list[tuple[int, int]] = [(entry, 0)]
    while dfs_stack:
        bb, idx = dfs_stack[-1]
        if bb not in succs:
            term = llvm.BlockTerminator(bb)
            s_list = []
            if term:
                for i in range(llvm.NumSuccessors(term)):
                    s = llvm.Successor(term, i)
                    s_list.append(s)
                    preds[s].append(bb)
            succs[bb] = s_list
        s_list = succs[bb]
        if idx < len(s_list):
            dfs_stack[-1] = (bb, idx + 1)
            nxt = s_list[idx]
            if nxt not in visited:
                visited.add(nxt)
                dfs_stack.append((nxt, 0))
        else:
            dfs_stack.pop()
            postorder.append(bb)

    rpo = list(reversed(postorder))
    rpo_num = {bb: i for i, bb in enumerate(rpo)}
    idom: dict[int, int] = {entry: entry}

    def intersect(b1: int, b2: int) -> int:
        f1, f2 = b1, b2
        while f1 != f2:
            while rpo_num[f1] > rpo_num[f2]:
                f1 = idom[f1]
            while rpo_num[f2] > rpo_num[f1]:
                f2 = idom[f2]
        return f1

    changed = True
    while changed:
        changed = False
        for bb in rpo[1:]:
            new_idom = None
            for p in preds[bb]:
                if p in idom:
                    new_idom = p if new_idom is None else intersect(p, new_idom)
            if new_idom is not None and idom.get(bb) != new_idom:
                idom[bb] = new_idom
                changed = True
    return idom, rpo_num


def _find_guard_insertion_points(llvm: Llvm, fn, inst_uses: list[tuple[int, int]]) -> list:
    """Finds minimal dominating insertion points for all reachable uses in `fn`
    without hoisting a guard across sibling branches into a block that does not
    itself use the chunk.

    Any using block already strictly dominated by another using block is
    covered by that dominator's guard and dropped; every remaining block in the
    minimal dominating cover receives one guard before its earliest non-PHI use
    (or before its terminator for PHI incoming uses). As a result, untaken
    `if`/`switch` arms never execute a guard or inflate a chunk."""
    entry = llvm.EntryBlock(fn)
    idom, _ = _compute_idom(llvm, fn)
    use_blocks: set[int] = set()
    non_phi_in_bb: dict[int, set[int]] = collections.defaultdict(set)

    for inst, used_val in inst_uses:
        bb = llvm.InstParent(inst)
        if bb not in idom:
            continue
        if llvm.IsAPHINode(inst):
            for i in range(llvm.CountIncoming(inst)):
                if llvm.IncomingValue(inst, i) == used_val:
                    inc_bb = llvm.IncomingBlock(inst, i)
                    if inc_bb in idom:
                        use_blocks.add(inc_bb)
        else:
            use_blocks.add(bb)
            non_phi_in_bb[bb].add(inst)

    if not use_blocks:
        return []

    def has_strict_dom_in_uses(bb: int) -> bool:
        cur = idom[bb]
        while cur != bb:
            if cur in use_blocks:
                return True
            nxt = idom[cur]
            if nxt == cur:
                break
            cur = nxt
        return False

    minimal_blocks = [bb for bb in use_blocks if not has_strict_dom_in_uses(bb)]
    points: list = []
    for bb in minimal_blocks:
        targets = non_phi_in_bb.get(bb, set())
        inst = llvm.FirstInstruction(bb)
        first_safe = None
        chosen = None
        while inst:
            is_sticky = bool(
                llvm.IsAPHINode(inst)
                or llvm.IsALandingPad(inst)
                or llvm.IsACatchPadInst(inst)
                or llvm.IsACleanupPadInst(inst)
                or (bb == entry and llvm.IsAAllocaInst(inst))
            )
            if not is_sticky and first_safe is None:
                first_safe = inst
            if inst in targets:
                chosen = first_safe if is_sticky else inst
                break
            inst = llvm.NextInstruction(inst)
        if chosen is None:
            term = llvm.BlockTerminator(bb)
            chosen = term if term else first_safe
        if chosen is not None:
            points.append(chosen)
    return points


def _cold_rodata_module_key(gname: str, reader_fns: list[str], via_globals: set[str]) -> str:
    # Prefer the reader function's module over `gname` so helper-named literals
    # (such as `core.shared.fmt_rt.compileTemplate.*`) stay in the same chunk as
    # the subsystem that uses them, avoiding extra chunk inflations per command.
    for src in sorted(reader_fns) + sorted(via_globals) + ([gname] if not gname.startswith("__anon_") else []):
        if src and not src.startswith(("__anon_", OUTLINED_PREFIX, "pgso.", "_pgso.")):
            parts = src.split(".")
            if len(parts) >= 3:
                return ".".join(parts[:3])
            if len(parts) == 2:
                return ".".join(parts[:2])
            return parts[0]
    return "zzz_misc"


_DEBUG_TRACE_LOG_SINKS = frozenset(
    f"core.shared.debug_trace.emitPackedLog{s}" for s in ("0", "1", "2", "3", "4", "5", "6", "7", "N")
)
_DEBUG_TRACE_EVENT_SINKS = frozenset(
    f"core.shared.debug_trace.emitPackedEvent{s}" for s in ("0", "1", "2", "3", "4", "5", "6", "N")
)
_DEBUG_TRACE_LOG_TARGET = "core.shared.debug_trace.emitPackedLogWords"
_DEBUG_TRACE_EVENT_TARGET = "core.shared.debug_trace.emitPackedEventWords"


def _debug_trace_sink_targets(
    llvm: Llvm,
    glob,
    fn_insts: dict[str, list[tuple[int, int]]],
    via_globals: set[str],
    fn_map: dict[str, object],
) -> set[str] | None:
    """When every use of `glob` is a direct `tmpl` argument to `debug_trace`'s
    `emitPackedLog*` / `emitPackedEvent*` wrappers (which return immediately
    without dereferencing `tmpl` when `FX_TRACE` is off), returns the set of
    enabled-path sink functions (`emitPackedLogWords` / `emitPackedEventWords`)
    where the guard can live instead of every caller. Returns `None` otherwise."""
    if via_globals:
        return None
    sinks: set[str] = set()
    for ulist in fn_insts.values():
        for inst, used_val in ulist:
            if not (llvm.IsACallInst(inst) or llvm.IsAInvoke(inst)):
                return None
            callee = llvm.CalledValue(inst)
            if not (callee and llvm.IsAFunction(callee)):
                return None
            cname = llvm.name(callee)
            if cname in _DEBUG_TRACE_LOG_SINKS:
                tmpl_idx = 0
                target = _DEBUG_TRACE_LOG_TARGET
            elif cname in _DEBUG_TRACE_EVENT_SINKS:
                tmpl_idx = 1
                target = _DEBUG_TRACE_EVENT_TARGET
            else:
                return None
            if target not in fn_map:
                return None
            n_args = llvm.NumArgOperands(inst)
            if tmpl_idx >= n_args or llvm.GetOperand(inst, tmpl_idx) != used_val:
                return None
            # Reject if also passed in another argument slot (which could be read elsewhere).
            for idx in range(n_args):
                if idx != tmpl_idx and llvm.GetOperand(inst, idx) == used_val:
                    return None
            sinks.add(target)
    return sinks if sinks else None


_DEBUG_TRACE_SINK_WRAPPERS = {
    _DEBUG_TRACE_LOG_TARGET: _DEBUG_TRACE_LOG_SINKS,
    _DEBUG_TRACE_EVENT_TARGET: _DEBUG_TRACE_EVENT_SINKS,
}
_DEBUG_TRACE_FORBIDDEN_PARAM_ATTRS = ("byval", "sret", "inalloca", "preallocated", "swiftself", "swifterror")


def _module_symbol_exists(llvm: Llvm, mod, raw_name: bytes) -> bool:
    return bool(
        llvm.GetNamedFunction(mod, raw_name)
        or llvm.GetNamedGlobal(mod, raw_name)
        or llvm.GetNamedAlias(mod, raw_name, len(raw_name))
        or llvm.GetNamedIFunc(mod, raw_name, len(raw_name))
    )


def _has_forbidden_param_attr(llvm: Llvm, fn, forbidden_kinds: tuple[int, ...]) -> bool:
    n_params = llvm.CountParams(fn)
    for idx in range(1, n_params + 1):
        if any(kind and llvm.GetEnumAttrAt(fn, idx, kind) for kind in forbidden_kinds):
            return True
    return False


def _copy_fn_param_and_target_attrs(llvm: Llvm, ctx, src_fn, dst_fn, n_params: int) -> None:
    for idx in range(1, n_params + 1):
        count = llvm.GetAttrCountAt(src_fn, idx)
        if count:
            buf = (P * count)()
            llvm.GetAttrsAt(src_fn, idx, buf)
            for i in range(count):
                llvm.AddAttr(dst_fn, idx, buf[i])
    for key in (b"target-cpu", b"target-features", b"frame-pointer"):
        sattr = llvm.GetStringAttrAt(src_fn, FUNCTION_INDEX, key, len(key))
        if sattr:
            llvm.AddAttr(dst_fn, FUNCTION_INDEX, sattr)
    nounwind = llvm.kind("nounwind")
    if nounwind and llvm.GetEnumAttrAt(src_fn, FUNCTION_INDEX, nounwind):
        llvm.AddAttr(dst_fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, nounwind, 0))


def _param_types_of(llvm: Llvm, fty) -> list:
    n = llvm.CountParamTypes(fty)
    if n == 0:
        return []
    buf = (P * n)()
    llvm.GetParamTypes(fty, buf)
    return list(buf)


def _iter_block_insts(llvm: Llvm, bb):
    inst = llvm.FirstInstruction(bb)
    while inst:
        nxt = llvm.NextInstruction(inst)
        yield inst
        inst = nxt


def _plan_debug_trace_sink_split(
    llvm: Llvm,
    mod,
    sink_name: str,
    fn_map: dict[str, object],
    all_roots: set[str],
    auto_reachable: set[str],
) -> tuple[dict[str, list], list[str]] | None:
    """When `sink_name` is in `auto_reachable` (not itself a root and not
    address-taken), verify it can be separated so `auto_reachable` callers
    reach an unguarded path while normal callers guard the sink via a
    `.pgso_dispatch` helper. Returns `(tainted_wrappers, untainted_wrappers)`
    or `None` when splitting is not provably safe."""
    sink_fn = fn_map.get(sink_name)
    if not sink_fn or sink_name in all_roots:
        return None
    wrappers = _DEBUG_TRACE_SINK_WRAPPERS.get(sink_name)
    if not wrappers:
        return None
    naked_kind = llvm.kind("naked")
    forbidden_kinds = tuple(llvm.kind(a) for a in _DEBUG_TRACE_FORBIDDEN_PARAM_ATTRS)
    sink_fty = llvm.GlobalValueType(sink_fn)
    if (
        llvm.TypeKind(llvm.GetReturnType(sink_fty)) != VOID
        or llvm.IsVarArg(sink_fty)
        or (naked_kind and llvm.GetEnumAttrAt(sink_fn, FUNCTION_INDEX, naked_kind))
        or _has_forbidden_param_attr(llvm, sink_fn, forbidden_kinds)
        or _module_symbol_exists(llvm, mod, f"{sink_name}.pgso_dispatch".encode())
    ):
        return None
    # Reject address-taken sinks.
    for u in _users(llvm, sink_fn):
        if not ((llvm.IsACallInst(u) or llvm.IsAInvoke(u)) and llvm.CalledValue(u) == sink_fn):
            return None
        if any(llvm.GetOperand(u, i) == sink_fn for i in range(llvm.NumArgOperands(u))):
            return None
    outside_auto = auto_reachable - wrappers - {sink_name}
    tainted_wrappers: dict[str, list] = {}
    untainted_wrappers: list[str] = []
    for wname in sorted(wrappers):
        wfn = fn_map.get(wname)
        if not wfn:
            continue
        if wname in all_roots:
            return None
        wfty = llvm.GlobalValueType(wfn)
        auto_calls: list = []
        for u in _users(llvm, wfn):
            if not (llvm.IsACallInst(u) and llvm.CalledValue(u) == wfn):
                return None
            if any(llvm.GetOperand(u, i) == wfn for i in range(llvm.NumArgOperands(u))):
                return None
            if llvm.CalledFunctionType(u) != wfty or llvm.InstructionCallConv(u) != llvm.FunctionCallConv(wfn):
                return None
            caller_name = llvm.name(llvm.BlockParent(llvm.InstParent(u)))
            if caller_name in wrappers:
                return None
            if caller_name in outside_auto:
                if llvm.TailCallKind(u) == MUST_TAIL:
                    return None
                auto_calls.append(u)
        calls_sink = False
        has_musttail = False
        for inst in _instructions(llvm, wfn):
            if llvm.IsACallInst(inst) and llvm.TailCallKind(inst) == MUST_TAIL:
                has_musttail = True
            if (llvm.IsACallInst(inst) or llvm.IsAInvoke(inst)) and llvm.CalledValue(inst) == sink_fn:
                if (
                    not llvm.IsACallInst(inst)
                    or llvm.TailCallKind(inst) == MUST_TAIL
                    or llvm.NumOperandBundles(inst)
                    or llvm.CalledFunctionType(inst) != sink_fty
                    or llvm.InstructionCallConv(inst) != llvm.FunctionCallConv(sink_fn)
                ):
                    return None
                calls_sink = True
        if not calls_sink:
            continue
        if auto_calls:
            if (
                has_musttail
                or llvm.TypeKind(llvm.GetReturnType(wfty)) != VOID
                or llvm.IsVarArg(wfty)
                or (naked_kind and llvm.GetEnumAttrAt(wfn, FUNCTION_INDEX, naked_kind))
                or _has_forbidden_param_attr(llvm, wfn, forbidden_kinds)
                or _module_symbol_exists(llvm, mod, f"{wname}.pgso_impl".encode())
                or _module_symbol_exists(llvm, mod, f"{wname}.pgso_raw".encode())
            ):
                return None
            tainted_wrappers[wname] = auto_calls
        else:
            untainted_wrappers.append(wname)
    return tainted_wrappers, untainted_wrappers


def _apply_debug_trace_sink_split(
    llvm: Llvm,
    ctx,
    mod,
    builder,
    sink_name: str,
    fn_map: dict[str, object],
    plan: tuple[dict[str, list], list[str]],
    ensure_fns: list,
    ensure_ty,
) -> tuple[int, list, list]:
    """Keep `sink_name` unguarded for `auto_reachable` paths and route normal
    `emitPacked*` wrappers through a `.pgso_dispatch` helper guarded by
    `ensure_fns`. Returns `(emitted_calls, seeded_fns, raw_fns)`."""
    tainted_wrappers, untainted_wrappers = plan
    sink_fn = fn_map[sink_name]
    sink_fty = llvm.GlobalValueType(sink_fn)
    sink_cc = llvm.FunctionCallConv(sink_fn)
    sink_ptys = _param_types_of(llvm, sink_fty)
    i1 = llvm.IntTy(ctx, 1)
    void_ty = llvm.VoidTy(ctx)
    true_val = llvm.ConstInt(i1, 1, 0)
    false_val = llvm.ConstInt(i1, 0, 0)

    disp_ptys = (P * (len(sink_ptys) + 1))(*sink_ptys, i1)
    disp_fty = llvm.FunctionType(void_ty, disp_ptys, len(sink_ptys) + 1, 0)
    disp_fn = llvm.AddFunction(mod, f"{sink_name}.pgso_dispatch".encode(), disp_fty)
    llvm.SetLinkage(disp_fn, INTERNAL_LINKAGE)
    llvm.SetFunctionCallConv(disp_fn, sink_cc)
    for attr_name in ("noinline", "minsize", "optsize"):
        llvm.AddAttr(disp_fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, llvm.kind(attr_name), 0))
    _copy_fn_param_and_target_attrs(llvm, ctx, sink_fn, disp_fn, len(sink_ptys))

    entry_bb = llvm.AppendBlock(ctx, disp_fn, b"entry")
    guarded_bb = llvm.AppendBlock(ctx, disp_fn, b"guarded")
    raw_bb = llvm.AppendBlock(ctx, disp_fn, b"raw")
    llvm.PositionAtEnd(builder, entry_bb)
    guard_param = llvm.GetParam(disp_fn, len(sink_ptys))
    llvm.BuildCondBr(builder, guard_param, guarded_bb, raw_bb)

    llvm.PositionAtEnd(builder, guarded_bb)
    emitted_calls = 0
    for ensure_fn in ensure_fns:
        llvm.BuildCall2(builder, ensure_ty, ensure_fn, None, 0, b"")
        emitted_calls += 1
    llvm.BuildBr(builder, raw_bb)

    llvm.PositionAtEnd(builder, raw_bb)
    fwd_args = (P * len(sink_ptys))(*(llvm.GetParam(disp_fn, i) for i in range(len(sink_ptys)))) if sink_ptys else None
    scall = llvm.BuildCall2(builder, sink_fty, sink_fn, fwd_args, len(sink_ptys), b"")
    llvm.SetInstructionCallConv(scall, sink_cc)
    llvm.BuildRetVoid(builder)

    def rewrite_sink_calls(target_fn, flag_val) -> None:
        for inst in _instructions(llvm, target_fn):
            if llvm.IsACallInst(inst) and llvm.CalledValue(inst) == sink_fn:
                n_args = llvm.NumArgOperands(inst)
                call_args = (P * (n_args + 1))(*(llvm.GetOperand(inst, i) for i in range(n_args)), flag_val)
                llvm.PositionBefore(builder, inst)
                ncall = llvm.BuildCall2(builder, disp_fty, disp_fn, call_args, n_args + 1, b"")
                llvm.SetInstructionCallConv(ncall, sink_cc)
                loc = llvm.DebugLoc(inst)
                if loc:
                    llvm.SetDebugLoc(ncall, loc)
                llvm.Erase(inst)

    for wname in untainted_wrappers:
        rewrite_sink_calls(fn_map[wname], true_val)

    split_seeded = [disp_fn]
    split_raw: list = []
    for wname, auto_calls in tainted_wrappers.items():
        wfn = fn_map[wname]
        wfty = llvm.GlobalValueType(wfn)
        wcc = llvm.FunctionCallConv(wfn)
        w_ptys = _param_types_of(llvm, wfty)
        w_n = len(w_ptys)

        impl_ptys = (P * (w_n + 1))(*w_ptys, i1)
        impl_fty = llvm.FunctionType(void_ty, impl_ptys, w_n + 1, 0)
        impl_fn = llvm.AddFunction(mod, f"{wname}.pgso_impl".encode(), impl_fty)
        llvm.SetLinkage(impl_fn, INTERNAL_LINKAGE)
        llvm.SetFunctionCallConv(impl_fn, wcc)
        for attr_name in ("noinline", "minsize", "optsize"):
            llvm.AddAttr(impl_fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, llvm.kind(attr_name), 0))
        _copy_fn_param_and_target_attrs(llvm, ctx, wfn, impl_fn, w_n)

        for pi in range(w_n):
            llvm.ReplaceAllUses(llvm.GetParam(wfn, pi), llvm.GetParam(impl_fn, pi))

        blocks: list = []
        bb = llvm.FirstBlock(wfn)
        while bb:
            blocks.append(bb)
            bb = llvm.NextBlock(bb)
        llvm.SetSubprogram(wfn, None)
        for bb in blocks:
            for inst in list(_iter_block_insts(llvm, bb)):
                if llvm.IsAIntrinsic(inst):
                    cal = llvm.CalledValue(inst)
                    if cal and llvm.IsAFunction(cal) and llvm.name(cal).startswith("llvm.dbg."):
                        llvm.Erase(inst)
                        continue
                llvm.SetDebugLoc(inst, None)
            llvm.RemoveBlock(bb)
            llvm.AppendExistingBlock(impl_fn, bb)

        rewrite_sink_calls(impl_fn, llvm.GetParam(impl_fn, w_n))

        w_entry = llvm.AppendBlock(ctx, wfn, b"entry")
        llvm.PositionAtEnd(builder, w_entry)
        w_args = (P * (w_n + 1))(*(llvm.GetParam(wfn, i) for i in range(w_n)), true_val)
        w_call = llvm.BuildCall2(builder, impl_fty, impl_fn, w_args, w_n + 1, b"")
        llvm.SetInstructionCallConv(w_call, wcc)
        llvm.BuildRetVoid(builder)

        raw_fn = llvm.AddFunction(mod, f"{wname}.pgso_raw".encode(), wfty)
        llvm.SetLinkage(raw_fn, INTERNAL_LINKAGE)
        llvm.SetFunctionCallConv(raw_fn, wcc)
        for attr_name in ("noinline", "minsize", "optsize"):
            llvm.AddAttr(raw_fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, llvm.kind(attr_name), 0))
        _copy_fn_param_and_target_attrs(llvm, ctx, wfn, raw_fn, w_n)
        r_entry = llvm.AppendBlock(ctx, raw_fn, b"entry")
        llvm.PositionAtEnd(builder, r_entry)
        r_args = (P * (w_n + 1))(*(llvm.GetParam(raw_fn, i) for i in range(w_n)), false_val)
        r_call = llvm.BuildCall2(builder, impl_fty, impl_fn, r_args, w_n + 1, b"")
        llvm.SetInstructionCallConv(r_call, wcc)
        llvm.BuildRetVoid(builder)

        for acall in auto_calls:
            callee_op = llvm.NumOperands(acall) - 1
            if llvm.GetOperand(acall, callee_op) == wfn:
                llvm.SetOperand(acall, callee_op, raw_fn)
        split_seeded.append(impl_fn)
        split_raw.append(raw_fn)

    return emitted_calls, split_seeded, split_raw


def _assign_cold_rodata_chunks(candidates: list[dict], max_chunk_bytes: int) -> list[list[dict]]:
    if not candidates:
        return []
    if max_chunk_bytes <= 0:
        return [candidates]

    by_mod: dict[str, list[dict]] = collections.defaultdict(list)
    for item in candidates:
        by_mod[item["mod_key"]].append(item)

    chunks: list[list[dict]] = []
    small_mods: list[tuple[str, list[dict], int]] = []
    for mkey in sorted(by_mod):
        items = by_mod[mkey]
        total = sum(len(x["raw"]) for x in items)
        if total >= int(max_chunk_bytes * 0.65):
            items.sort(key=lambda x: (x["primary_reader"], x["gname"]))
            cur: list[dict] = []
            cur_sz = 0
            for it in items:
                sz = len(it["raw"])
                if cur and cur_sz + sz > max_chunk_bytes:
                    chunks.append(cur)
                    cur, cur_sz = [], 0
                cur.append(it)
                cur_sz += sz
            if cur:
                chunks.append(cur)
        else:
            small_mods.append((mkey, items, total))

    cur = []
    cur_sz = 0
    for _mkey, items, total in small_mods:
        if cur and cur_sz + total > max_chunk_bytes:
            chunks.append(cur)
            cur, cur_sz = [], 0
        cur.extend(items)
        cur_sz += total
    if cur:
        chunks.append(cur)

    # Fold a tiny trailing chunk (< 25% of cap) into the previous chunk so we do
    # not spend a whole page-aligned buffer and guard helper on a few kilobytes.
    if len(chunks) >= 2:
        tail_sz = sum(len(x["raw"]) for x in chunks[-1])
        if tail_sz < max_chunk_bytes // 4:
            chunks[-2].extend(chunks[-1])
            chunks.pop()
    return chunks


def _emit_inflate_ro_guard(
    llvm: Llvm,
    ctx,
    builder,
    fn,
    inflate_ro_fn,
    inflate_ro_type,
    state_glob,
    buf_glob,
    raw_len: int,
    map_len: int,
    z_glob,
    z_len: int,
    ready_block,
    post_fn=None,
    post_ctx=None,
) -> None:
    """Emits an acquire-load fast path and cold `__pgso_inflate_once_ro` call
    with optional post-inflate hook (e.g. `__pgso_patch_ptrs`) before
    `mprotect(PROT_READ)` and the release store."""
    i8, i64 = llvm.Int8Ty(ctx), llvm.Int64Ty(ctx)
    null_ptr = llvm.ConstPointerNull(llvm.PointerType(ctx, 0))
    inflate_block = llvm.AppendBlock(ctx, fn, b"inflate")
    state_val = llvm.BuildLoad2(builder, i8, state_glob, b"")
    llvm.SetAlignment(state_val, 1)
    llvm.SetOrdering(state_val, ATOMIC_ORDERING_ACQUIRE)
    ready = llvm.BuildICmp(builder, INT_EQ, state_val, llvm.ConstInt(i8, 2, 0), b"")
    llvm.BuildCondBr(builder, ready, ready_block, inflate_block)

    llvm.PositionAtEnd(builder, inflate_block)
    args = (P * 8)(
        state_glob,
        buf_glob,
        llvm.ConstInt(i64, raw_len, 0),
        llvm.ConstInt(i64, map_len, 0),
        z_glob,
        llvm.ConstInt(i64, z_len, 0),
        post_fn if post_fn is not None else null_ptr,
        post_ctx if post_ctx is not None else null_ptr,
    )
    llvm.BuildCall2(builder, inflate_ro_type, inflate_ro_fn, args, 8, b"")
    llvm.BuildBr(builder, ready_block)


def _layout_cold_rodata_chunk(items: list[dict]) -> tuple[list[dict], list[int], bytes]:
    ordered = sorted(items, key=lambda x: (-x["align"], x["mod_key"], x["gname"]))
    buf = bytearray()
    offsets: list[int] = []
    for it in ordered:
        al = it["align"]
        if al > 1 and (len(buf) % al):
            buf.extend(b"\x00" * (al - (len(buf) % al)))
        offsets.append(len(buf))
        buf.extend(it["raw"])
    return ordered, offsets, bytes(buf)


def _encode_chunk_relocs(
    items: list[dict],
    offsets: list[int],
    glob_to_chunk_off: dict[int, tuple[int, int]],
) -> tuple[list[tuple[str, int]], bytes, int] | None:
    """Builds `(bases, reloc_stream, reloc_count)` for one chunk, or returns
    `None` if any resolved addend overflows signed `i32`."""
    resolved: list[tuple[int, tuple[str, int], int]] = []
    for it, item_off in zip(items, offsets):
        for slot_rel, tgt, addend in it["relocs"]:
            slot_off = item_off + slot_rel
            if slot_off % 8 != 0:
                return None
            if tgt in glob_to_chunk_off:
                tcid, toff = glob_to_chunk_off[tgt]
                total_addend = toff + addend
                if not (_I32_MIN <= total_addend <= _I32_MAX):
                    return None
                resolved.append((slot_off, ("chunk", tcid), total_addend))
            else:
                if not (_I32_MIN <= addend <= _I32_MAX):
                    return None
                resolved.append((slot_off, ("ext", tgt), addend))
    if not resolved:
        return [], b"", 0
    resolved.sort(key=lambda x: x[0])
    bases: list[tuple[str, int]] = []
    base_idx_map: dict[tuple[str, int], int] = {}
    for _, bkey, _ in resolved:
        if bkey not in base_idx_map:
            base_idx_map[bkey] = len(bases)
            bases.append(bkey)
    stream = bytearray()
    stream.extend(_uleb128(len(resolved)))
    prev_q = 0
    for slot_off, bkey, addend in resolved:
        q = slot_off >> 3
        stream.extend(_uleb128(q - prev_q))
        prev_q = q
        stream.extend(_uleb128(base_idx_map[bkey]))
        stream.extend(_sleb128(addend))
    return bases, bytes(stream), len(resolved)


LIVE_STARTUP_RODATA_EXCLUDE_PREFIXES: tuple[str, ...] = (
    "crypto.tls.",
    "crypto.25519.",
    "crypto.Certificate.",
    "crypto.ff.",
    "crypto.pcurves.",
    "crypto.chacha20.",
    "crypto.poly1305.",
    "crypto.ml_kem.",
    "crypto.keccak_p.",
    "crypto.sha3.",
    "crypto.aead.",
    "crypto.ecdsa.",
    "crypto.hash.",
    "crypto.hmac.",
    "crypto.kdf.",
    "core.gateway.model_catalog.",
    "core.shared.ascii_case.",
    "core.shared.http_pool.",
    "core.shared.tls_roots.",
    "core.shared.gateway_error_format.",
    "core.output.diff.",
    "gateway.vercel_model_policy.",
    "http.Client.",
    "http.Reader.",
    "http.ChunkParser.",
    "http.ContentEncoding.",
    "fmt.parse_float.",
    "mem.print__func_",
)


def compress_cold_rodata(
    llvm: Llvm,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    exclude_functions: pathlib.Path | None = None,
    exclude_flag: str = "--exclude-functions",
    max_chunk_bytes: int = COLD_RODATA_MAX_CHUNK_BYTES,
) -> dict:
    """Packs cold-only strings, non-relocated constants, and (when
    `__pgso_patch_ptrs` is defined) data-pointer tables into module-grouped
    raw-deflate chunks inflated lazily once into page-aligned zero-fill `.bss`
    pages that are patched and `mprotect`ed read-only before publishing ready
    state.

    Excludes hot/non-`minsize` functions, `--exclude-functions` (same-build
    startup, CLI probe, TUI first-frame, and benchmark profiles),
    `LIVE_STARTUP_RODATA_EXCLUDE_PREFIXES` (live network TLS/model-catalog and
    `fx ask` paths not exercised by offline probes), `naked` functions,
    functions with `catchswitch`, and the IR-derived transitive call graph of
    crash/panic handlers, `sigaction`/`signal`/`atexit` handlers, post-fork
    pre-exec paths, and the inflater/patcher itself."""
    ctx, mod = llvm.load(source)
    inflate_ro = _find_inflate_once_ro(llvm, ctx, mod)
    if inflate_ro is None:
        llvm.save(mod, output)
        return {"pass": "compress-cold-rodata", "skipped": "no __pgso_inflate_once_ro"}

    patch_ptrs_fn = _find_patch_ptrs(llvm, mod)
    td = llvm.CreateTD(llvm.GetDL(mod))
    i8, i32, i64 = llvm.Int8Ty(ctx), llvm.Int32Ty(ctx), llvm.Int64Ty(ctx)
    minsize_kind = llvm.kind("minsize")
    naked_kind = llvm.kind("naked")

    explicit_excluded: set[str] = set()
    if exclude_functions is not None:
        explicit_excluded = _function_names(exclude_functions, flag=exclude_flag)

    fn_map: dict[str, object] = {}
    protected: set[str] = set()
    live_startup_excluded: set[str] = set()
    fn = llvm.FirstFunction(mod)
    while fn:
        if not llvm.IsDeclaration(fn):
            fn_name = llvm.name(fn)
            fn_map[fn_name] = fn
            is_live_startup = fn_name.startswith(LIVE_STARTUP_RODATA_EXCLUDE_PREFIXES)
            if is_live_startup:
                live_startup_excluded.add(fn_name)
            has_catchswitch = any(llvm.IsACatchSwitchInst(inst) for inst in _instructions(llvm, fn))
            if (
                not llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, minsize_kind)
                or llvm.GetEnumAttrAt(fn, FUNCTION_INDEX, naked_kind)
                or has_catchswitch
                or fn_name in explicit_excluded
                or is_live_startup
            ):
                protected.add(fn_name)
        fn = llvm.NextFunction(fn)

    auto_roots, auto_reachable = _detect_cold_rodata_auto_exclusions(llvm, mod, td, fn_map)
    all_auto_roots = auto_roots["crash"] | auto_roots["signal"] | auto_roots["fork"] | auto_roots["inflate"]
    protected |= auto_reachable
    protected = _propagate_outlined_protected(llvm, fn_map, protected)

    # Keep debug-trace sink splitting disabled so auto-reachable trace sinks
    # stay unsplit and templates stay uncompressed when a sink is reachable
    # from crash, signal, fork, or inflate paths.
    sink_split_plans: dict[str, tuple[dict[str, list], list[str]]] = {}

    listed_used = _listed_as_used(llvm, mod)
    candidates: list[dict] = []
    skipped_sink_auto_reachable = 0
    glob = llvm.FirstGlobal(mod)
    while glob:
        nxt = llvm.NextGlobal(glob)
        if (
            glob not in listed_used
            and llvm.GetLinkage(glob) in (INTERNAL_LINKAGE, PRIVATE_LINKAGE)
            and llvm.IsGlobalConstant(glob)
            and llvm.PointerAddressSpace(llvm.TypeOf(glob)) == 0
            and not llvm.GetSection(glob)
            and not llvm.IsThreadLocal(glob)
            and not llvm.GetComdat(glob)
            and not llvm.IsExternallyInitialized(glob)
            and llvm.FirstUse(glob)
            and not _has_alias_user(llvm, glob)
        ):
            init = llvm.GetInitializer(glob)
            gname = llvm.name(glob)
            if init and not gname.startswith(("pgso.", "_pgso.")):
                explicit_align = llvm.GetAlignment(glob)
                gty = llvm.GlobalValueType(glob)
                align = max(explicit_align if explicit_align else int(llvm.ABIAlign(td, gty)), 1)
                size = int(llvm.ABISize(td, gty))
                is_str_arr = _is_i8_array_global(llvm, glob) and bool(llvm.IsAConstantDataSequential(init))
                if size > 0 and align <= COLD_RODATA_MAX_ALIGN and (is_str_arr or size >= COLD_RODATA_MIN_CONST_BYTES):
                    fn_insts, unwalkable, via_g = _trace_cold_rodata_use_sites(llvm, glob)
                    readers = set(fn_insts.keys())
                    if unwalkable or not readers or not all(r in fn_map for r in readers):
                        glob = nxt
                        continue
                    sink_targets = (
                        _debug_trace_sink_targets(llvm, glob, fn_insts, via_g, fn_map)
                        if is_str_arr
                        else None
                    )
                    if sink_targets is not None:
                        # Only require that no caller is in auto_reachable and any
                        # auto_reachable sink was safely split; hot/startup callers
                        # never dereference `tmpl` when `FX_TRACE` is off.
                        if any(r in auto_reachable for r in readers) or any(
                            t in auto_reachable and t not in sink_split_plans for t in sink_targets
                        ):
                            skipped_sink_auto_reachable += 1
                            glob = nxt
                            continue
                        effective_fn_insts: dict[str, list[tuple[int, int]]] = {}
                        effective_sink_entries = sink_targets
                        mod_key = "__debug_trace_sink"
                    else:
                        if any(r in protected for r in readers):
                            glob = nxt
                            continue
                        effective_fn_insts = fn_insts
                        effective_sink_entries = set()
                        mod_key = _cold_rodata_module_key(gname, sorted(readers), via_g)
                    relocs: list[tuple[int, int, int]] = []
                    if is_str_arr:
                        n = C.c_size_t()
                        raw = C.string_at(llvm.GetAsString(init, C.byref(n)), n.value)
                        unnamed = llvm.GetUnnamedAddress(glob) == GLOBAL_UNNAMED_ADDR
                        is_cstr = bool(
                            len(raw) >= 1
                            and raw.endswith(b"\x00")
                            and b"\x00" not in raw[:-1]
                            and unnamed
                            and align == 1
                        )
                        if not is_cstr and _is_binary_or_compressed_i8(raw, gname, readers):
                            glob = nxt
                            continue
                    else:
                        try:
                            img = bytearray(size)
                            if patch_ptrs_fn is not None:
                                _serialize_cold_const_with_ptrs(llvm, td, init, 0, img, relocs)
                            else:
                                _serialize_cold_const(llvm, td, init, 0, img)
                            raw = bytes(img)
                        except _Skip:
                            glob = nxt
                            continue
                        if relocs and align < 8:
                            glob = nxt
                            continue
                        if not relocs and size >= 256 and len(zlib.compress(raw, level=9, wbits=-15)) >= size - 32:
                            glob = nxt
                            continue
                    sorted_readers = sorted(readers)
                    candidates.append({
                        "glob": glob,
                        "gname": gname,
                        "raw": raw,
                        "align": align,
                        "fn_insts": effective_fn_insts,
                        "sink_entries": effective_sink_entries,
                        "primary_reader": sorted_readers[0],
                        "mod_key": mod_key,
                        "is_str": is_str_arr,
                        "relocs": relocs,
                    })
        glob = nxt

    raw_target = llvm.GetTarget(mod)
    target_str = raw_target.decode("utf-8", errors="replace").lower() if raw_target else ""
    is_darwin = ("apple" in target_str) or ("darwin" in target_str) or ("macho" in target_str)
    if is_darwin:
        page_align = COLD_RODATA_PAGE_ALIGN_DARWIN
    elif target_str.startswith("x86_64"):
        page_align = COLD_RODATA_PAGE_ALIGN_ELF_X86_64
    else:
        page_align = COLD_RODATA_PAGE_ALIGN_ELF
    bss_section = COLD_RODATA_SECTION_DARWIN if is_darwin else COLD_RODATA_SECTION_ELF

    has_any_relocs = any(c["relocs"] for c in candidates)
    assign_limit = max_chunk_bytes
    if has_any_relocs and max_chunk_bytes > COLD_RODATA_PTR_CHUNK_HEADROOM * 2:
        assign_limit = max_chunk_bytes - COLD_RODATA_PTR_CHUNK_HEADROOM
    active_chunks = _assign_cold_rodata_chunks(candidates, assign_limit)

    # Fixed-point layout: split any pointer chunk whose data + tail-reloc stream
    # exceeds max_chunk_bytes, and drop unprofitable chunks so cross-chunk
    # pointers never reference a dropped chunk.
    chunk_plans: list[dict] = []
    while active_chunks:
        provisional: list[tuple[list[dict], list[int], bytes]] = [
            _layout_cold_rodata_chunk(items) for items in active_chunks
        ]
        glob_to_chunk_off: dict[int, tuple[int, int]] = {}
        for cid, (ordered, offsets, _) in enumerate(provisional):
            for it, off in zip(ordered, offsets):
                glob_to_chunk_off[it["glob"]] = (cid, off)

        next_chunks: list[list[dict]] = []
        plans: list[dict] = []
        changed = False
        for ordered, offsets, data_bytes in provisional:
            encoded = _encode_chunk_relocs(ordered, offsets, glob_to_chunk_off)
            if encoded is None:
                # An addend overflowed signed i32 after chunk offset resolution; drop pointer items in this chunk.
                trimmed = [it for it in ordered if not it["relocs"]]
                if trimmed:
                    next_chunks.append(trimmed)
                changed = True
                continue
            bases, reloc_stream, reloc_count = encoded
            full_raw = data_bytes + reloc_stream
            if max_chunk_bytes > 0 and reloc_stream and len(full_raw) > max_chunk_bytes:
                if len(ordered) >= 2:
                    mid = len(ordered) // 2
                    next_chunks.append(ordered[:mid])
                    next_chunks.append(ordered[mid:])
                changed = True
                continue
            z_bytes = zlib.compress(full_raw, level=9, wbits=-15)
            base_table_bytes = (8 + 4 * len(bases)) if bases else 0
            if len(z_bytes) + base_table_bytes + COMPRESS_MIN_SAVINGS_BYTES >= len(data_bytes):
                changed = True
                continue
            next_chunks.append(ordered)
            plans.append({
                "items": ordered,
                "offsets": offsets,
                "data_bytes": data_bytes,
                "bases": bases,
                "reloc_stream": reloc_stream,
                "reloc_count": reloc_count,
                "full_raw": full_raw,
                "z_bytes": z_bytes,
                "base_table_bytes": base_table_bytes,
                "map_len": ((len(full_raw) + page_align - 1) // page_align) * page_align,
            })
        if not changed:
            chunk_plans = plans
            break
        active_chunks = next_chunks

    _mark_inflate_once_cold(llvm, ctx, mod)
    builder = llvm.CreateBuilder(ctx)
    ensure_ty = llvm.FunctionType(llvm.VoidTy(ctx), None, 0, 0)

    # Create all chunk `.bss` buffers before emitting PC-relative base tables so
    # cross-chunk pointers can reference every chunk's buffer symbol.
    buf_globs = []
    for cid, plan in enumerate(chunk_plans):
        buf_ty = llvm.ArrayType2(i8, plan["map_len"])
        buf_glob = llvm.AddGlobal(mod, buf_ty, f"pgso.cold_rodata.{cid}".encode())
        llvm.SetInitializer(buf_glob, llvm.ConstNull(buf_ty))
        llvm.SetLinkage(buf_glob, INTERNAL_LINKAGE)
        llvm.SetAlignment(buf_glob, page_align)
        llvm.SetSection(buf_glob, bss_section)
        buf_globs.append(buf_glob)

    emitted_chunks = len(chunk_plans)
    total_items = 0
    total_strings = 0
    total_constants = 0
    total_ptr_tables = 0
    total_relocs = 0
    total_base_table_bytes = 0
    total_raw = 0
    total_z = 0
    total_map = 0
    total_calls = 0
    max_chunk_raw = 0
    guarded_fns: set[str] = set()
    ensure_fns: list = []
    base_table_globs: list = []
    split_seeded, split_raw = [], []
    split_sink_ensures: dict[str, list] = collections.defaultdict(list)

    for cid, plan in enumerate(chunk_plans):
        items = plan["items"]
        buf_glob = buf_globs[cid]
        z_bytes = plan["z_bytes"]
        full_raw = plan["full_raw"]
        map_len = plan["map_len"]

        z_glob = llvm.AddGlobal(mod, llvm.ArrayType2(i8, len(z_bytes)), f"pgso.cold_rodata.{cid}.z".encode())
        llvm.SetInitializer(z_glob, llvm.ConstString(ctx, z_bytes, len(z_bytes), 1))
        llvm.SetGlobalConstant(z_glob, 1)
        llvm.SetLinkage(z_glob, INTERNAL_LINKAGE)
        llvm.SetUnnamedAddress(z_glob, GLOBAL_UNNAMED_ADDR)
        llvm.SetAlignment(z_glob, 1)

        state_glob = llvm.AddGlobal(mod, i8, f"pgso.cold_rodata.{cid}.state".encode())
        llvm.SetInitializer(state_glob, llvm.ConstInt(i8, 0, 0))
        llvm.SetLinkage(state_glob, INTERNAL_LINKAGE)
        llvm.SetAlignment(state_glob, 1)

        post_fn = None
        post_ctx = None
        if plan["bases"]:
            n_bases = len(plan["bases"])
            ctx_ty = llvm.ArrayType2(i32, 2 + n_bases)
            ctx_glob = llvm.AddGlobal(mod, ctx_ty, f"pgso.cold_rodata.{cid}.bases".encode())
            base_table_globs.append(ctx_glob)
            llvm.SetGlobalConstant(ctx_glob, 1)
            llvm.SetLinkage(ctx_glob, INTERNAL_LINKAGE)
            llvm.SetAlignment(ctx_glob, 4)
            elems = (P * (2 + n_bases))()
            elems[0] = llvm.ConstInt(i32, len(plan["data_bytes"]), 0)
            elems[1] = llvm.ConstInt(i32, n_bases, 0)
            for bi, (bkind, bval) in enumerate(plan["bases"]):
                if bkind == "chunk":
                    t_sym = buf_globs[bval]
                else:
                    t_sym = bval
                    if llvm.GetLinkage(t_sym) == PRIVATE_LINKAGE:
                        llvm.SetLinkage(t_sym, INTERNAL_LINKAGE)
                entry_ptr = llvm.ConstGEP2(i32, ctx_glob, (P * 1)(llvm.ConstInt(i64, 2 + bi, 0)), 1)
                diff = llvm.ConstSub(llvm.ConstPtrToInt(t_sym, i64), llvm.ConstPtrToInt(entry_ptr, i64))
                elems[2 + bi] = llvm.ConstTrunc(diff, i32)
            llvm.SetInitializer(ctx_glob, llvm.ConstArray2(i32, elems, 2 + n_bases))
            post_fn = patch_ptrs_fn
            post_ctx = ctx_glob

        ensure_fn = llvm.AddFunction(mod, f"pgso.ensure_cold_rodata.{cid}".encode(), ensure_ty)
        ensure_fns.append(ensure_fn)
        llvm.SetLinkage(ensure_fn, INTERNAL_LINKAGE)
        for attribute in ("noinline", "minsize", "optsize", "nounwind"):
            llvm.AddAttr(ensure_fn, FUNCTION_INDEX, llvm.CreateEnumAttr(ctx, llvm.kind(attribute), 0))
        entry_bb = llvm.AppendBlock(ctx, ensure_fn, b"entry")
        done_bb = llvm.AppendBlock(ctx, ensure_fn, b"done")
        llvm.PositionAtEnd(builder, entry_bb)
        _emit_inflate_ro_guard(
            llvm,
            ctx,
            builder,
            ensure_fn,
            inflate_ro[0],
            inflate_ro[1],
            state_glob,
            buf_glob,
            len(full_raw),
            map_len,
            z_glob,
            len(z_bytes),
            done_bb,
            post_fn=post_fn,
            post_ctx=post_ctx,
        )
        llvm.PositionAtEnd(builder, done_bb)
        llvm.BuildRet(builder, None)

        chunk_fn_uses: dict[str, list[tuple[int, int]]] = collections.defaultdict(list)
        chunk_sink_entries: set[str] = set()
        for it in items:
            for fname, ulist in it["fn_insts"].items():
                chunk_fn_uses[fname].extend(ulist)
            chunk_sink_entries |= it["sink_entries"]

        for fname in sorted(chunk_sink_entries):
            if fname in sink_split_plans:
                split_sink_ensures[fname].append(ensure_fn)
                continue
            entry_bb = llvm.EntryBlock(fn_map[fname])
            ins_pt = llvm.FirstInstruction(entry_bb)
            while ins_pt and llvm.IsAAllocaInst(ins_pt):
                ins_pt = llvm.NextInstruction(ins_pt)
            if ins_pt is not None:
                llvm.PositionBefore(builder, ins_pt)
                llvm.BuildCall2(builder, ensure_ty, ensure_fn, None, 0, b"")
                total_calls += 1
                guarded_fns.add(fname)

        for fname in sorted(chunk_fn_uses):
            if fname in chunk_sink_entries:
                continue
            for ins_pt in _find_guard_insertion_points(llvm, fn_map[fname], chunk_fn_uses[fname]):
                llvm.PositionBefore(builder, ins_pt)
                llvm.BuildCall2(builder, ensure_ty, ensure_fn, None, 0, b"")
                total_calls += 1
                guarded_fns.add(fname)

        total_items += len(items)
        total_strings += sum(1 for it in items if it["is_str"])
        total_constants += sum(1 for it in items if not it["is_str"] and not it["relocs"])
        total_ptr_tables += sum(1 for it in items if it["relocs"])
        total_relocs += plan["reloc_count"]
        total_base_table_bytes += plan["base_table_bytes"]
        total_raw += len(plan["data_bytes"])
        total_z += len(z_bytes)
        total_map += map_len
        if len(full_raw) > max_chunk_raw:
            max_chunk_raw = len(full_raw)

    for sink_name in sorted(split_sink_ensures):
        calls, s_seed, s_raw = _apply_debug_trace_sink_split(
            llvm,
            ctx,
            mod,
            builder,
            sink_name,
            fn_map,
            sink_split_plans[sink_name],
            split_sink_ensures[sink_name],
            ensure_ty,
        )
        total_calls += calls
        split_seeded.extend(s_seed)
        split_raw.extend(s_raw)

    # Replace and delete candidate globals after all chunks and PC-relative base
    # tables have been emitted.
    for cid, plan in enumerate(chunk_plans):
        buf_glob = buf_globs[cid]
        for it, off in zip(plan["items"], plan["offsets"]):
            replacement = (
                llvm.ConstGEP2(i8, buf_glob, (P * 1)(llvm.ConstInt(i64, off, 0)), 1)
                if off
                else buf_glob
            )
            llvm.ReplaceAllUses(it["glob"], replacement)
            llvm.DeleteGlobal(it["glob"])

    seeded = [fn_map[fname] for fname in sorted(guarded_fns)] + split_seeded
    if seeded:
        ignore = [inflate_ro[0], *ensure_fns, *base_table_globs, *([patch_ptrs_fn] if patch_ptrs_fn is not None else ())]
        ptr_globs = [bg for bg, plan in zip(buf_globs, chunk_plans) if plan["reloc_count"]]
        _strip_inflate_side_effects(
            llvm, ctx, mod, seeded, buf_globs, skip_fns=split_raw, ignore_values=ignore, ptr_globals=ptr_globs
        )

    llvm.save(mod, output)
    return {
        "pass": "compress-cold-rodata",
        "chunks": emitted_chunks,
        "items": total_items,
        "strings": total_strings,
        "constants": total_constants,
        "data_pointer_tables": total_ptr_tables,
        "relocations": total_relocs,
        "base_table_bytes": total_base_table_bytes,
        "raw_bytes": total_raw,
        "compressed_bytes": total_z,
        "saved_bytes": total_raw - total_z - total_base_table_bytes,
        "mapped_bss_bytes": total_map,
        "max_chunk_raw_bytes": max_chunk_raw,
        "guard_calls": total_calls,
        "excluded_explicit": len(explicit_excluded),
        "excluded_live_startup": len(live_startup_excluded),
        "excluded_auto_crash": len(auto_roots["crash"]),
        "excluded_auto_signal": len(auto_roots["signal"]),
        "excluded_auto_fork": len(auto_roots["fork"]),
        "excluded_auto_inflate": len(auto_roots["inflate"]),
        "excluded_auto_reachable": len(auto_reachable),
        "skipped_sink_auto_reachable": skipped_sink_auto_reachable,
    }


def _json_line(summary: dict) -> str:
    """`summary` as one JSON line, as `runner.json_result` writes it: every
    "##[" is written as "##\\u005b". The summary holds names from the
    bitcode, such as the functions of dropped-outputs, and the pipeline copies
    this script's stdout to the CI log as it comes, where GitHub Actions reads
    "##[command]" anywhere in a line. "#" appears in JSON only inside a string,
    so the value reads back the same. The rule is written out here, not
    imported, so that a normal run's imports stay as they are."""
    return json.dumps(summary, sort_keys=True).replace("##[", "##\\u005b") + "\n"


def _display_rule() -> Callable[[str], str]:
    """The rule for showing outside text on one line, `runner.display_line`.
    The error names outside text, such as the --libllvm path, and the pipeline
    copies this script's stderr to the terminal as it comes, so a line break
    in it must not start a line of its own. The script runs by its path, so it
    finds the `scripts` package from its own place, and only on the error
    path, which keeps a normal run's imports as they are."""
    root = str(pathlib.Path(__file__).resolve().parents[2])
    if root not in sys.path:
        sys.path.insert(0, root)
    from scripts.pgso.runner import display_line

    return display_line


class _SharedModuleLlvm:
    """Proxy over `Llvm` that reuses one loaded `(ctx, mod)` across fused passes."""

    def __init__(self, llvm: Llvm, ctx, mod) -> None:
        self._llvm = llvm
        self._ctx = ctx
        self._mod = mod

    def __getattr__(self, name: str):
        return getattr(self._llvm, name)

    def load(self, path: pathlib.Path):
        return self._ctx, self._mod

    def save(self, mod, path: pathlib.Path) -> None:
        self._mod = mod

    def copy_unchanged(self, source: pathlib.Path, output: pathlib.Path) -> None:
        pass


FUSABLE_PASSES = (
    "sparse-constants",
    "overlay-constants",
    "overlay-pointer-constants",
    "zero-fill-globals",
    "compact-error-names",
    "expand-constant-exprs",
    "swap-compares",
    "widen-constants",
    "tail-merge-strings",
    "cold-memops",
    "compress-cold-rodata",
    "cold-arm64-scheduling",
)


def _duplicate_passes(passes: list[str] | tuple[str, ...]) -> list[str]:
    seen: set[str] = set()
    duplicates: list[str] = []
    for name in passes:
        if name in seen:
            if name not in duplicates:
                duplicates.append(name)
        else:
            seen.add(name)
    return duplicates


def run_passes(
    llvm: Llvm,
    source: pathlib.Path,
    output: pathlib.Path,
    passes: list[str],
    *,
    min_bytes: int = COLD_MEMOP_MIN_BYTES,
    fixed_helpers: bool = False,
    max_helper_bytes: int = COLD_MEMOP_MAX_HELPER_BYTES,
    min_helper_uses: int = COLD_MEMOP_MIN_HELPER_USES,
    cold_rodata_exclude_functions: pathlib.Path | None = None,
    max_chunk_bytes: int = COLD_RODATA_MAX_CHUNK_BYTES,
    cold_sched_exclude_functions: pathlib.Path | None = None,
) -> dict:
    if not passes:
        raise PassError("run-passes requires at least one --pass")
    unknown = [name for name in passes if name not in FUSABLE_PASSES]
    if unknown:
        raise PassError(f"unsupported pass for run-passes: {', '.join(unknown)}")
    duplicates = _duplicate_passes(passes)
    if duplicates:
        raise PassError(f"duplicate --pass in run-passes: {', '.join(duplicates)}")
    ctx, mod = llvm.load(source)
    session = _SharedModuleLlvm(llvm, ctx, mod)
    simple = {
        "sparse-constants": sparse_constants,
        "overlay-constants": overlay_constants,
        "overlay-pointer-constants": overlay_pointer_constants,
        "zero-fill-globals": zero_fill_globals,
        "compact-error-names": compact_error_names,
        "expand-constant-exprs": expand_constant_exprs,
        "swap-compares": swap_compares,
        "widen-constants": widen_constants,
        "tail-merge-strings": tail_merge_strings,
    }
    summaries: dict[str, dict] = {}
    for name in passes:
        try:
            if name == "cold-memops":
                summaries[name] = cold_memops(
                    session,
                    source,
                    output,
                    min_bytes=min_bytes,
                    fixed_helpers=fixed_helpers,
                    max_helper_bytes=max_helper_bytes,
                    min_helper_uses=min_helper_uses,
                )
            elif name == "compress-cold-rodata":
                summaries[name] = compress_cold_rodata(
                    session,
                    source,
                    output,
                    exclude_functions=cold_rodata_exclude_functions,
                    exclude_flag="--cold-rodata-exclude-functions",
                    max_chunk_bytes=max_chunk_bytes,
                )
            elif name == "cold-arm64-scheduling":
                summaries[name] = cold_arm64_scheduling(
                    session,
                    source,
                    output,
                    exclude_functions=cold_sched_exclude_functions,
                    exclude_flag="--cold-sched-exclude-functions",
                )
            else:
                summaries[name] = simple[name](session, source, output)
        except (OSError, PassError) as error:
            raise PassError(f"{name}: {error}") from error
    llvm.save(session._mod, output)
    return {"pass": "run-passes", "passes": summaries}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--libllvm", required=True, type=pathlib.Path)
    parser.add_argument(
        "command",
        choices=(
            "outline-helpers",
            "sparse-constants",
            "overlay-constants",
            "overlay-pointer-constants",
            "zero-fill-globals",
            "compact-error-names",
            "expand-constant-exprs",
            "swap-compares",
            "widen-constants",
            "check-outlined",
            "dropped-outputs",
            "minsize-functions",
            "no-outline",
            "opt-size",
            "name-functions",
            "tail-merge-strings",
            "cold-memops",
            "compress-cold-rodata",
            "cold-arm64-scheduling",
            "cold-frame-pointer",
            "zeroext-i16",
            "run-passes",
        ),
    )
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path, nargs="?")
    parser.add_argument("--functions", type=pathlib.Path)
    parser.add_argument("--exclude-functions", type=pathlib.Path)
    parser.add_argument("--pass", dest="passes", action="append", choices=FUSABLE_PASSES, metavar="PASS")
    parser.add_argument("--cold-rodata-exclude-functions", type=pathlib.Path)
    parser.add_argument("--cold-sched-exclude-functions", type=pathlib.Path)
    parser.add_argument("--min-bytes", type=int)
    parser.add_argument("--fixed-helpers", action="store_true")
    parser.add_argument("--max-helper-bytes", type=int)
    parser.add_argument("--min-helper-uses", type=int)
    parser.add_argument("--max-chunk-bytes", type=int)
    parser.add_argument("--mode", choices=COLD_FRAME_POINTER_MODES, metavar="MODE")
    args = parser.parse_args(argv)
    if (args.output is None) != (args.command in ("check-outlined", "dropped-outputs")):
        parser.error("check-outlined and dropped-outputs take only an input; the other commands need an output")
    if (args.functions is None) == (args.command in ("no-outline", "opt-size")):
        parser.error("--functions goes with no-outline and opt-size, and only with them")
    if (args.passes is None) == (args.command == "run-passes"):
        parser.error("--pass goes with run-passes, and only with it")
    active_passes = tuple(args.passes or ())
    duplicates = _duplicate_passes(active_passes)
    if duplicates:
        parser.error(f"duplicate --pass in run-passes: {', '.join(duplicates)}")
    if args.exclude_functions is not None and args.command not in (
        "cold-arm64-scheduling",
        "compress-cold-rodata",
    ):
        parser.error("--exclude-functions goes only with cold-arm64-scheduling or compress-cold-rodata")
    if args.cold_rodata_exclude_functions is not None and (
        args.command != "run-passes" or "compress-cold-rodata" not in active_passes
    ):
        parser.error("--cold-rodata-exclude-functions requires run-passes with compress-cold-rodata")
    if args.cold_sched_exclude_functions is not None and (
        args.command != "run-passes" or "cold-arm64-scheduling" not in active_passes
    ):
        parser.error("--cold-sched-exclude-functions requires run-passes with cold-arm64-scheduling")
    has_cold_memops = args.command == "cold-memops" or (
        args.command == "run-passes" and "cold-memops" in active_passes
    )
    has_compress_rodata = args.command == "compress-cold-rodata" or (
        args.command == "run-passes" and "compress-cold-rodata" in active_passes
    )
    if args.min_bytes is not None and not has_cold_memops:
        parser.error("--min-bytes goes only with cold-memops")
    if args.fixed_helpers and not has_cold_memops:
        parser.error("--fixed-helpers goes only with cold-memops")
    if (args.max_helper_bytes is not None or args.min_helper_uses is not None) and (
        not has_cold_memops or not args.fixed_helpers
    ):
        parser.error("--max-helper-bytes and --min-helper-uses require cold-memops --fixed-helpers")
    if args.max_chunk_bytes is not None and not has_compress_rodata:
        parser.error("--max-chunk-bytes goes only with compress-cold-rodata")
    if args.mode is not None and args.command != "cold-frame-pointer":
        parser.error("--mode goes only with cold-frame-pointer")
    try:
        llvm = Llvm(args.libllvm)
        if args.command == "run-passes":
            min_bytes = COLD_MEMOP_MIN_BYTES if args.min_bytes is None else args.min_bytes
            max_helper_bytes = (
                COLD_MEMOP_MAX_HELPER_BYTES if args.max_helper_bytes is None else args.max_helper_bytes
            )
            min_helper_uses = (
                COLD_MEMOP_MIN_HELPER_USES if args.min_helper_uses is None else args.min_helper_uses
            )
            max_chunk = COLD_RODATA_MAX_CHUNK_BYTES if args.max_chunk_bytes is None else args.max_chunk_bytes
            summary = run_passes(
                llvm,
                args.source,
                args.output,
                list(active_passes),
                min_bytes=min_bytes,
                fixed_helpers=args.fixed_helpers,
                max_helper_bytes=max_helper_bytes,
                min_helper_uses=min_helper_uses,
                cold_rodata_exclude_functions=args.cold_rodata_exclude_functions,
                max_chunk_bytes=max_chunk,
                cold_sched_exclude_functions=args.cold_sched_exclude_functions,
            )
        elif args.command == "check-outlined":
            summary = check_outlined(llvm, args.source)
        elif args.command == "dropped-outputs":
            summary = dropped_outputs(llvm, args.source)
        elif args.command == "no-outline":
            summary = no_outline(llvm, args.source, args.output, args.functions)
        elif args.command == "opt-size":
            summary = opt_size(llvm, args.source, args.output, args.functions)
        elif args.command == "cold-memops":
            min_bytes = COLD_MEMOP_MIN_BYTES if args.min_bytes is None else args.min_bytes
            max_helper_bytes = (
                COLD_MEMOP_MAX_HELPER_BYTES if args.max_helper_bytes is None else args.max_helper_bytes
            )
            min_helper_uses = (
                COLD_MEMOP_MIN_HELPER_USES if args.min_helper_uses is None else args.min_helper_uses
            )
            summary = cold_memops(
                llvm,
                args.source,
                args.output,
                min_bytes=min_bytes,
                fixed_helpers=args.fixed_helpers,
                max_helper_bytes=max_helper_bytes,
                min_helper_uses=min_helper_uses,
            )
        elif args.command == "compress-cold-rodata":
            max_chunk = COLD_RODATA_MAX_CHUNK_BYTES if args.max_chunk_bytes is None else args.max_chunk_bytes
            summary = compress_cold_rodata(
                llvm,
                args.source,
                args.output,
                exclude_functions=args.exclude_functions,
                max_chunk_bytes=max_chunk,
            )
        elif args.command == "cold-arm64-scheduling":
            summary = cold_arm64_scheduling(
                llvm,
                args.source,
                args.output,
                exclude_functions=args.exclude_functions,
            )
        elif args.command == "cold-frame-pointer":
            mode = "non-leaf" if args.mode is None else args.mode
            summary = cold_frame_pointer(llvm, args.source, args.output, mode=mode)
        else:
            run = {
                "outline-helpers": outline_helpers,
                "sparse-constants": sparse_constants,
                "overlay-constants": overlay_constants,
                "overlay-pointer-constants": overlay_pointer_constants,
                "zero-fill-globals": zero_fill_globals,
                "compact-error-names": compact_error_names,
                "expand-constant-exprs": expand_constant_exprs,
                "swap-compares": swap_compares,
                "widen-constants": widen_constants,
                "minsize-functions": minsize_functions,
                "name-functions": name_functions,
                "tail-merge-strings": tail_merge_strings,
                "zeroext-i16": zeroext_i16,
            }[args.command]
            summary = run(llvm, args.source, args.output)
    except (OSError, PassError) as error:
        display = _display_rule()
        sys.stderr.write(f"ir_size: {display(str(error))}\n")
        return 1
    sys.stdout.write(_json_line(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
