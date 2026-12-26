from __future__ import annotations

import json
import os
import pathlib
import platform
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

from scripts.pgso.pipeline import _require_bitcode_header
from scripts.pgso.toolchain import IR_SIZE_SCRIPT

LLVM_BIN = pathlib.Path(os.environ.get("FX_PGSO_LLVM_BIN", "/opt/homebrew/opt/llvm@22/bin"))
LIBLLVM = (LLVM_BIN.parent / "lib" / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")).resolve()
AVAILABLE = (LLVM_BIN / "llvm-as").is_file() and LIBLLVM.is_file()

# The production module layout; alignment decisions depend on it.
TARGET = (
    'target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"\n'
    'target triple = "aarch64-apple-macosx15.0.0-unknown"\n'
)
MEMCPY = "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n"
ERROR_UNION = (
    "%Payload = type { [64 x i8] }\n"
    "@error_return = internal unnamed_addr constant { %Payload, i16, [6 x i8] } "
    "{ %Payload undef, i16 653, [6 x i8] undef }, align 8\n"
)


class LlvmCase(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="fx-pgso-ir-size-")
        self.root = pathlib.Path(self.temporary_directory.name)

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def assemble(self, name: str, ir: str) -> pathlib.Path:
        source = self.root / f"{name}.ll"
        source.write_text(TARGET + ir)
        output = self.root / f"{name}.bc"
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(source), "-o", str(output)], check=True)
        return output

    def run_pass(
        self,
        command: str,
        source: pathlib.Path,
        extra_args: tuple[str, ...] | list[str] = (),
    ) -> tuple[subprocess.CompletedProcess, pathlib.Path]:
        output = self.root / f"{source.stem}.{command}.bc"
        result = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), *extra_args, command, str(source), str(output)],
            capture_output=True,
            text=True,
        )
        return result, output

    def cleaned_ir(self, bitcode: pathlib.Path) -> str:
        cleaned = self.root / f"{bitcode.stem}.clean.bc"
        subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(bitcode), "-o", str(cleaned)],
            check=True,
        )
        return subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(cleaned), "-o", "-"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class ZeroextI16Tests(LlvmCase):
    def transform(self, ir: str) -> tuple[pathlib.Path, str]:
        source = self.root / "input.bc"
        subprocess.run([LLVM_BIN / "llvm-as", "-o", source], input=ir, text=True, check=True)
        result, output = self.run_pass("zeroext-i16", source)
        self.assertEqual(0, result.returncode, result.stderr)
        subprocess.run([LLVM_BIN / "opt", "-passes=verify", "-disable-output", output], check=True)
        text = subprocess.check_output([LLVM_BIN / "llvm-dis", output, "-o", "-"], text=True)
        return output, "\n".join(line for line in text.splitlines() if not line.startswith(";"))

    def test_changes_the_definition_and_every_call_together(self) -> None:
        _, ir = self.transform("""
            define private fastcc i16 @small() minsize { ret i16 7 }
            define internal fastcc i16 @second() optsize {
              %a = tail call fastcc i16 @small()
              ret i16 %a
            }
            define i16 @use() minsize {
              %a = call fastcc i16 @small()
              %b = call fastcc i16 @second()
              %c = add i16 %b, %a
              ret i16 %c
            }
        """)
        self.assertIn("define private fastcc zeroext i16 @small", ir)
        self.assertIn("define internal fastcc zeroext i16 @second", ir)
        self.assertEqual(2, ir.count("call fastcc zeroext i16 @small"))
        self.assertEqual(1, ir.count("call fastcc zeroext i16 @second"))

    def test_leaves_hot_functions_and_their_direct_callees_unchanged(self) -> None:
        _, ir = self.transform("""
            define private fastcc i16 @leaf() minsize { ret i16 1 }
            define internal fastcc i16 @direct() minsize {
              %a = call fastcc i16 @leaf()
              ret i16 %a
            }
            define internal fastcc i16 @hot() {
              %a = call fastcc i16 @direct()
              ret i16 %a
            }
            define i16 @other() minsize {
              %a = call fastcc i16 @direct()
              %b = call fastcc i16 @hot()
              ret i16 %b
            }
        """)
        self.assertEqual(2, ir.count("zeroext"))
        self.assertIn("call fastcc zeroext i16 @leaf", ir)
        self.assertIn("define private fastcc zeroext i16 @leaf", ir)

    def test_rejects_escaped_addresses_aliases_indirect_calls_and_musttail_on_either_side(self) -> None:
        _, ir = self.transform("""
            @slot = global ptr @escaped
            @alias = alias i16 (), ptr @aliased
            declare void @register(ptr)
            define private fastcc i16 @escaped() minsize { ret i16 1 }
            define private fastcc i16 @passed() minsize { ret i16 2 }
            define internal fastcc i16 @aliased() minsize { ret i16 3 }
            define internal fastcc i16 @callee() minsize { ret i16 4 }
            define internal fastcc i16 @trampoline() minsize {
              %v = musttail call fastcc i16 @callee()
              ret i16 %v
            }
            define i16 @use() minsize {
              call void @register(ptr @passed)
              %fp = load ptr, ptr @slot
              %indirect = call fastcc i16 %fp()
              %a = call fastcc i16 @aliased()
              %b = call fastcc i16 @escaped()
              %c = call fastcc i16 @passed()
              %d = call fastcc i16 @trampoline()
              %e = call fastcc i16 @callee()
              ret i16 %indirect
            }
        """)
        self.assertNotIn("zeroext", ir)

    def test_rejects_other_abis_and_conflicting_return_attributes(self) -> None:
        _, ir = self.transform("""
            declare fastcc i16 @declared()
            define fastcc i16 @exported() minsize { ret i16 2 }
            define private i16 @ccc() minsize { ret i16 3 }
            define private fastcc i8 @byte() minsize { ret i8 4 }
            define private fastcc signext i16 @signed() minsize { ret i16 -1 }
            define private fastcc i16 @mixed() minsize { ret i16 5 }
            define private fastcc i16 @other_cc() minsize { ret i16 6 }
            define private fastcc i16 @other_type() minsize { ret i16 7 }
            define i16 @use() minsize {
              %a = call fastcc i16 @declared()
              %b = call fastcc i16 @exported()
              %c = call i16 @ccc()
              %d = call fastcc i8 @byte()
              %e = call fastcc i16 @signed()
              %f = call fastcc i16 @mixed()
              %g = call fastcc noext i16 @mixed()
              %h = call i16 @other_cc()
              %i = call fastcc i16 @other_type(i16 42)
              ret i16 %a
            }
        """)
        self.assertNotIn("zeroext", ir)

    def test_rejects_naked_functions(self) -> None:
        # A naked function has no compiler-generated epilogue to zero-extend w0.
        _, ir = self.transform("""
            define internal fastcc i16 @naked_fn() minsize naked {
              call void asm sideeffect "ret", ""()
              unreachable
            }
            define i16 @use() minsize {
              %a = call fastcc i16 @naked_fn()
              ret i16 %a
            }
        """)
        self.assertNotIn("zeroext", ir)

    def test_preserves_all_65536_values_with_dirty_high_bits(self) -> None:
        output, ir = self.transform("""
            define internal fastcc i16 @narrow(i32 %value) noinline minsize {
              %v = trunc i32 %value to i16
              ret i16 %v
            }
            define i32 @main() minsize {
            entry:
              br label %loop
            loop:
              %i = phi i32 [ 0, %entry ], [ %next, %ok ]
              %wide = or i32 %i, -65536
              %v = call fastcc i16 @narrow(i32 %wide)
              %actual = zext i16 %v to i32
              %same = icmp eq i32 %actual, %i
              br i1 %same, label %ok, label %bad
            ok:
              %next = add i32 %i, 1
              %done = icmp eq i32 %next, 65536
              br i1 %done, label %end, label %loop
            bad:
              ret i32 1
            end:
              ret i32 0
            }
        """)
        self.assertIn("call fastcc zeroext i16 @narrow", ir)
        subprocess.run([LLVM_BIN / "lli", output], timeout=30, check=True)

    def test_arm64_branches_directly_on_the_result(self) -> None:
        output, _ = self.transform("""
            declare void @failed()
            define internal fastcc i16 @narrow(i32 %value) minsize noinline {
              %v = trunc i32 %value to i16
              ret i16 %v
            }
            define void @check(i32 %value) minsize {
              %v = call fastcc i16 @narrow(i32 %value)
              %ok = icmp eq i16 %v, 0
              br i1 %ok, label %end, label %bad
            bad:
              call void @failed()
              br label %end
            end:
              ret void
            }
        """)
        for target in ("aarch64-linux", "aarch64-macos"):
            with self.subTest(target=target):
                asm = subprocess.check_output(
                    [LLVM_BIN / "llc", f"-mtriple={target}", "-O=2", output, "-o", "-"], text=True
                )
                self.assertRegex(asm, r"\bcbn?z\s+w0,")
                self.assertNotRegex(asm, r"\btst\s+w0,")


class FakeZeroextLlvm:
    """Three cold private fastcc i16 functions, each called once from one cold caller."""

    def __init__(self, kinds: dict[str, int]) -> None:
        from scripts.pgso import ir_size

        self.ir_size = ir_size
        self.kinds = kinds
        self.looked_up: list[str] = []
        self.functions = ["cold0", "cold1", "cold2", "caller"]

    def bind_zeroext_i16(self) -> None:
        pass

    def load(self, source):
        return "ctx", "mod"

    def save(self, mod, output) -> None:
        pass

    def kind(self, name: str) -> int:
        self.looked_up.append(name)
        return self.kinds[name]

    def Int16Ty(self, ctx):
        return "i16"

    def CreateEnumAttr(self, ctx, kind, value):
        return "zeroext"

    def FirstFunction(self, mod):
        return self.functions[0]

    def NextFunction(self, fn):
        index = self.functions.index(fn) + 1
        return self.functions[index] if index < len(self.functions) else None

    def IsDeclaration(self, fn) -> bool:
        return False

    def GetLinkage(self, fn) -> int:
        return self.ir_size.PRIVATE_LINKAGE

    def FunctionCallConv(self, fn) -> int:
        return self.ir_size.FAST_CALL_CONV

    def InstructionCallConv(self, call) -> int:
        return self.ir_size.FAST_CALL_CONV

    def GlobalValueType(self, fn):
        return ("type", fn)

    def CalledFunctionType(self, call):
        return ("type", call[1])

    def GetReturnType(self, ty):
        return "void" if ty[1] == "caller" else "i16"

    def GetEnumAttrAt(self, fn, index, kind) -> bool:
        return index == self.ir_size.FUNCTION_INDEX and kind != 0 and kind == self.kinds["minsize"]

    def CallSiteEnumAttr(self, call, index, kind) -> bool:
        return False

    def FirstUse(self, fn):
        return None if fn == "caller" else ("use", fn)

    def NextUse(self, use):
        return None

    def GetUser(self, use):
        return ("call", use[1])

    def IsACallInst(self, value) -> bool:
        return value[0] == "call"

    def CalledValue(self, call):
        return call[1]

    def TailCallKind(self, call) -> int:
        return 0

    def NumOperandBundles(self, call) -> int:
        return 0

    def NumArgOperands(self, call) -> int:
        return 0

    def InstParent(self, call):
        return "block"

    def BlockParent(self, block):
        return "caller"

    def FirstBlock(self, fn):
        return None

    def AddAttr(self, fn, index, attr) -> None:
        pass

    def AddCallSiteAttr(self, call, index, attr) -> None:
        pass


ZEROEXT_KINDS = {"signext": 1, "noext": 2, "inreg": 3, "zeroext": 4, "naked": 5, "minsize": 6, "optsize": 7}


class ZeroextI16AttributeKindTests(unittest.TestCase):
    def run_pass(self, kinds: dict[str, int]) -> tuple[FakeZeroextLlvm, dict]:
        from scripts.pgso import ir_size

        llvm = FakeZeroextLlvm(kinds)
        summary = ir_size.zeroext_i16(llvm, pathlib.Path("in.bc"), pathlib.Path("out.bc"))
        return llvm, summary

    def test_looks_up_each_size_attribute_once_for_the_whole_module(self) -> None:
        llvm, summary = self.run_pass(ZEROEXT_KINDS)
        self.assertEqual({"pass": "zeroext-i16", "functions": 3, "calls": 3}, summary)
        self.assertEqual(1, llvm.looked_up.count("minsize"))
        self.assertEqual(1, llvm.looked_up.count("optsize"))

    def test_refuses_an_llvm_that_does_not_recognize_a_size_attribute(self) -> None:
        from scripts.pgso import ir_size

        for name in ("minsize", "optsize"):
            with self.subTest(attribute=name):
                with self.assertRaisesRegex(ir_size.PassError, "does not recognize"):
                    self.run_pass({**ZEROEXT_KINDS, name: 0})


class LlvmLibraryErrorTests(unittest.TestCase):
    def test_a_library_that_is_not_libllvm_is_one_error_line_not_a_traceback(self) -> None:
        # A missing symbol raises AttributeError, which must not end the run
        # in a traceback.
        import ctypes.util

        libc = ctypes.util.find_library("c")
        if libc is None:
            self.skipTest("no C library to load")
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", libc, "sparse-constants", f"{tmp}/in.bc", f"{tmp}/out.bc"],
                capture_output=True,
                text=True,
            )
        self.assertEqual(1, result.returncode)
        self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(1, len(result.stderr.splitlines()), result.stderr)
        self.assertIn("has no LLVMContextCreate", result.stderr)

    def test_a_path_that_is_not_utf_8_reaches_llvm_as_its_bytes(self) -> None:
        # str(path).encode() raises UnicodeEncodeError for a path that is not
        # UTF-8.
        from scripts.pgso import ir_size

        seen: list[bytes] = []
        llvm = object.__new__(ir_size.Llvm)
        llvm.ContextCreate = lambda: object()
        llvm.CreateMemBuf = lambda path, _buf, _msg: seen.append(path) or 1
        llvm.WriteBC = lambda _mod, path: seen.append(path) or 1
        with self.assertRaises(ir_size.PassError):
            llvm.load(pathlib.Path("/tmp/in\udcff.bc"))
        with self.assertRaises(ir_size.PassError):
            llvm.save(object(), pathlib.Path("/tmp/out\udcff.bc"))
        self.assertEqual([b"/tmp/in\xff.bc", b"/tmp/out\xff.bc"], seen)

    def test_a_functions_list_that_is_not_utf_8_is_a_pass_error(self) -> None:
        # no-outline and opt-size read the list as UTF-8, and a
        # UnicodeDecodeError must not end the run in a traceback.
        from scripts.pgso import ir_size

        with tempfile.TemporaryDirectory() as tmp:
            functions = pathlib.Path(tmp) / "functions.txt"
            functions.write_bytes(b"main\n\xff\n")
            for name, run in (("no-outline", ir_size.no_outline), ("opt-size", ir_size.opt_size)):
                with self.subTest(name), self.assertRaises(ir_size.PassError) as raised:
                    run(object(), pathlib.Path(tmp) / "in.bc", pathlib.Path(tmp) / "out.bc", functions)
                self.assertIn("is not UTF-8", str(raised.exception))


@unittest.skipUnless(AVAILABLE, "pinned LLVM 21 with libLLVM is not installed")
class IrSizeTests(LlvmCase):
    def test_error_union_return_copy_becomes_one_code_store(self) -> None:
        source = self.assemble(
            "error_union",
            ERROR_UNION + MEMCPY + "define void @fail(ptr align 8 %out) {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @error_return, i64 72, i1 false)\n"
            "  ret void\n}\n",
        )
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        self.assertIn('"rewritten_copies": 1', result.stdout)
        ir = self.cleaned_ir(output)
        self.assertNotIn("llvm.memcpy.p0.p0.i64(ptr", ir.split("declare")[0])
        self.assertNotIn("@error_return", ir)
        self.assertIn("getelementptr inbounds i8, ptr %out, i64 64", ir)
        self.assertIn("store i16 653, ptr", ir)
        self.assertTrue(ir.split("store i16 653")[1].splitlines()[0].endswith("align 2"))

    def test_defined_zero_bytes_are_still_stored(self) -> None:
        source = self.assemble(
            "zeros",
            "@state = internal unnamed_addr constant { i64, [56 x i8] } { i64 0, [56 x i8] undef }\n"
            + MEMCPY
            + "define void @init(ptr align 8 %out) {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @state, i64 64, i1 false)\n"
            "  ret void\n}\n",
        )
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("store i64 0, ptr %out, align 8", self.cleaned_ir(output))

    def test_constants_with_other_uses_or_unsafe_copies_are_untouched(self) -> None:
        cases = {
            "loaded": "  %v = load i16, ptr getelementptr inbounds (i8, ptr @error_return, i64 64)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @error_return, i64 72, i1 false)\n",
            "volatile": "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @error_return, i64 72, i1 true)\n",
            "split_leaf": "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @error_return, i64 65, i1 false)\n",
            "variable": "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @error_return, i64 %n, i1 false)\n",
        }
        for name, body in cases.items():
            with self.subTest(case=name):
                source = self.assemble(
                    name,
                    ERROR_UNION + MEMCPY + f"define void @f(ptr align 8 %out, i64 %n) {{\n{body}  ret void\n}}\n",
                )
                result, output = self.run_pass("sparse-constants", source)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn('"rewritten_copies": 0', result.stdout)
                self.assertIn("@error_return", self.cleaned_ir(output))

    def test_sparse_constants_ignores_indirect_call_named_like_memcpy(self) -> None:
        source = self.assemble(
            "indirect_memcpy",
            ERROR_UNION
            + "define void @f(ptr %llvm.memcpy.p0.p0.i64, ptr align 8 %out) {\n"
            "  call void %llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @error_return, i64 72, i1 false)\n"
            "  ret void\n}\n",
        )
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_constants"])
        self.assertEqual(0, summary["rewritten_copies"])
        cleaned = self.cleaned_ir(output)
        self.assertIn("@error_return", cleaned)
        self.assertIn("call void %llvm.memcpy.p0.p0.i64(", cleaned)

    def test_shared_std_helpers_become_noinline(self) -> None:
        cases = (
            ("mem.Allocator.free__func_12", True),
            ("mem.Allocator.free", True),
            ("mem.Allocator.remap__func_7", True),
            ("Io.Writer.writeAll", True),
            ("Io.Writer.writeByte", True),
            ('"array_list.Aligned(u8,null).deinit"', True),
            ('"array_list.Aligned(u16,null).deinit"', True),
            ('"array_list.Aligned(u8,null).append"', False),
            ("mem.eql__func_4", True),
            ("mem.eqlBytes", False),
            ("mem.startsWith__func_9", True),
            ("mem.startsWith", True),
            ("ascii.eqlIgnoreCase", True),
            ("ascii.startsWithIgnoreCase", False),
            ("Io.Mutex.lockUncancelable", True),
            ("Io.Mutex.unlock", True),
            ("Io.Mutex.tryLock", False),
            ("mem.Allocator.dupe", False),
        )
        body = "".join(f"define internal void @{name}(ptr %p) {{\n  ret void\n}}\n" for name, _ in cases)
        calls = "".join(f"  call void @{name}(ptr %p)\n" for name, _ in cases)
        source = self.assemble("helpers", body + f"define void @use(ptr %p) {{\n{calls}  ret void\n}}\n")
        result, output = self.run_pass("outline-helpers", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(f'"marked_functions": {sum(marked for _, marked in cases)}', result.stdout)
        # The pipeline validates this output before it records the identity.
        _require_bitcode_header(output)
        ir = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(output), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout
        attributes = {
            line.split("=", 1)[0].strip(): line for line in ir.splitlines() if line.startswith("attributes #")
        }
        for name, expected in cases:
            definition = next(line for line in ir.splitlines() if line.startswith("define") and f"@{name}(" in line)
            group = definition.rsplit("#", 1)[1].split()[0] if "#" in definition else None
            marked = group is not None and "noinline" in attributes.get(f"attributes #{group}", "")
            self.assertEqual(expected, marked, definition)

    def test_helper_pass_fails_closed_without_the_allocator_free_helper(self) -> None:
        source = self.assemble(
            "no_free",
            "define internal void @Io.Writer.writeAll(ptr %p) {\n  ret void\n}\n"
            "define void @main(ptr %p) {\n  call void @Io.Writer.writeAll(ptr %p)\n  ret void\n}\n",
        )
        result, output = self.run_pass("outline-helpers", source)

        self.assertEqual(1, result.returncode)
        self.assertIn("no out-of-line helper matched", result.stderr)
        self.assertFalse(output.exists())


# A struct's default value, 1,064 bytes: 1,024 zero bytes, then an i32, a
# pointer, padding, and an i64. Its defined bytes are far past sparse-constants' leaf limits.
DEFAULT_VALUE = (
    "%Default = type { [128 x i64], i32, ptr, [3 x i32], i64 }\n"
    "@target = internal global i32 7\n"
    "@default = internal unnamed_addr constant %Default "
    "{ [128 x i64] zeroinitializer, i32 7, ptr @target, [3 x i32] zeroinitializer, i64 -1 }, align 8\n"
    + MEMCPY
    + "declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)\n"
)
# Fill a buffer with 0xAB, copy the default value over it, and exit 0 only
# when every zero word, the i32, the pointer, and the i64 read back.
DEFAULT_VALUE_MAIN = (
    "define i32 @main() {\n"
    "entry:\n"
    "  %out = alloca %Default, align 8\n"
    "  call void @llvm.memset.p0.i64(ptr align 8 %out, i8 171, i64 1064, i1 false)\n"
    "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @default, i64 1064, i1 false)\n"
    "  br label %loop\n"
    "loop:\n"
    "  %i = phi i64 [ 0, %entry ], [ %next, %zero ]\n"
    "  %slot = getelementptr inbounds [128 x i64], ptr %out, i64 0, i64 %i\n"
    "  %word = load i64, ptr %slot\n"
    "  %is_zero = icmp eq i64 %word, 0\n"
    "  br i1 %is_zero, label %zero, label %bad\n"
    "zero:\n"
    "  %next = add i64 %i, 1\n"
    "  %more = icmp ult i64 %next, 128\n"
    "  br i1 %more, label %loop, label %fields\n"
    "fields:\n"
    "  %code_slot = getelementptr inbounds %Default, ptr %out, i32 0, i32 1\n"
    "  %code = load i32, ptr %code_slot\n"
    "  %pointer_slot = getelementptr inbounds %Default, ptr %out, i32 0, i32 2\n"
    "  %pointer = load ptr, ptr %pointer_slot\n"
    "  %pad_slot = getelementptr inbounds %Default, ptr %out, i32 0, i32 3, i64 2\n"
    "  %pad = load i32, ptr %pad_slot\n"
    "  %tail_slot = getelementptr inbounds %Default, ptr %out, i32 0, i32 4\n"
    "  %tail = load i64, ptr %tail_slot\n"
    "  %code_ok = icmp eq i32 %code, 7\n"
    "  %pointer_ok = icmp eq ptr %pointer, @target\n"
    "  %pad_ok = icmp eq i32 %pad, 0\n"
    "  %tail_ok = icmp eq i64 %tail, -1\n"
    "  %a = and i1 %code_ok, %pointer_ok\n"
    "  %b = and i1 %pad_ok, %tail_ok\n"
    "  %ok = and i1 %a, %b\n"
    "  %status = select i1 %ok, i32 0, i32 2\n"
    "  ret i32 %status\n"
    "bad:\n"
    "  ret i32 1\n"
    "}\n"
)
# Copy only the first 1,048 bytes of the default value, which end inside its
# zero [3 x i32] and leave out its i64, over a buffer filled with 0xAB. Copy
# the same bytes of @reference, an external constant the pass leaves alone,
# over a second such buffer, and exit 0 only when the two buffers match byte
# for byte. The four padding bytes after the i32 (1,028 to 1,031) are
# undefined in both constants, and the interpreter leaves whatever memory held
# there, so the comparison skips them.
PARTIAL_COPY_MAIN = (
    "@reference = constant %Default "
    "{ [128 x i64] zeroinitializer, i32 7, ptr @target, [3 x i32] zeroinitializer, i64 -1 }, align 8\n"
    "define i32 @main() {\n"
    "entry:\n"
    "  %out = alloca %Default, align 8\n"
    "  %expected = alloca %Default, align 8\n"
    "  call void @llvm.memset.p0.i64(ptr align 8 %out, i8 171, i64 1064, i1 false)\n"
    "  call void @llvm.memset.p0.i64(ptr align 8 %expected, i8 171, i64 1064, i1 false)\n"
    "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @default, i64 1048, i1 false)\n"
    "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %expected, ptr align 8 @reference, i64 1048, i1 false)\n"
    "  br label %loop\n"
    "loop:\n"
    "  %i = phi i64 [ 0, %entry ], [ %next, %same ]\n"
    "  %out_byte = getelementptr inbounds i8, ptr %out, i64 %i\n"
    "  %expected_byte = getelementptr inbounds i8, ptr %expected, i64 %i\n"
    "  %got = load i8, ptr %out_byte\n"
    "  %want = load i8, ptr %expected_byte\n"
    "  %equal = icmp eq i8 %got, %want\n"
    "  %after_code = icmp uge i64 %i, 1028\n"
    "  %before_pointer = icmp ult i64 %i, 1032\n"
    "  %padding = and i1 %after_code, %before_pointer\n"
    "  %matches = or i1 %equal, %padding\n"
    "  br i1 %matches, label %same, label %bad\n"
    "same:\n"
    "  %next = add i64 %i, 1\n"
    "  %more = icmp ult i64 %next, 1064\n"
    "  br i1 %more, label %loop, label %ok\n"
    "ok:\n"
    "  ret i32 0\n"
    "bad:\n"
    "  ret i32 1\n"
    "}\n"
)


@unittest.skipUnless(AVAILABLE and (LLVM_BIN / "lli").is_file(), "pinned LLVM with libLLVM and lli is not installed")
class ZeroFilledCopyTests(LlvmCase):
    def exit_code(self, bitcode: pathlib.Path) -> int:
        # LLVM's interpreter runs the module the same way on any host.
        result = subprocess.run(
            [str(LLVM_BIN / "lli"), "--force-interpreter", str(bitcode)], capture_output=True, text=True
        )
        self.assertEqual("", result.stderr)
        return result.returncode

    def test_mostly_zero_default_value_copy_becomes_a_zero_fill_and_its_nonzero_stores(self) -> None:
        source = self.assemble(
            "default_value",
            DEFAULT_VALUE + "define void @init(ptr align 8 %out) {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @default, i64 1064, i1 false)\n"
            "  ret void\n}\n",
        )
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["zero_filled_constants"])
        self.assertEqual(1, summary["rewritten_copies"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("@default", ir)
        body = ir.split("define void @init", 1)[1].split("\n}", 1)[0]
        self.assertNotIn("llvm.memcpy", body)
        self.assertIn("call void @llvm.memset.p0.i64(ptr align 8 %out, i8 0, i64 1064, i1 false)", body)
        stores = [line.strip() for line in body.splitlines() if line.strip().startswith("store ")]
        self.assertEqual(3, len(stores), stores)
        self.assertTrue(any(store.startswith("store i32 7, ptr") for store in stores), stores)
        self.assertTrue(any(store.startswith("store ptr @target, ptr") for store in stores), stores)
        self.assertTrue(any(store.startswith("store i64 -1, ptr") for store in stores), stores)

    def test_zero_filled_copy_reads_back_the_constant(self) -> None:
        source = self.assemble("default_main", DEFAULT_VALUE + DEFAULT_VALUE_MAIN)
        self.assertEqual(0, self.exit_code(source))
        result, output = self.run_pass("sparse-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, json.loads(result.stdout)["zero_filled_constants"])
        self.assertEqual(0, self.exit_code(output))

    def test_partial_zero_filled_copy_leaves_the_bytes_past_its_length(self) -> None:
        source = self.assemble("partial_copy", DEFAULT_VALUE + PARTIAL_COPY_MAIN)
        self.assertEqual(0, self.exit_code(source))
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, json.loads(result.stdout)["zero_filled_constants"])
        ir = self.cleaned_ir(output)
        self.assertIn("call void @llvm.memset.p0.i64(ptr align 8 %out, i8 0, i64 1048, i1 false)", ir)
        self.assertNotIn("store i64 -1", ir)
        self.assertEqual(0, self.exit_code(output))

    def test_dense_constant_keeps_its_copy(self) -> None:
        values = ", ".join(f"i64 {n + 1}" for n in range(65))
        source = self.assemble(
            "dense",
            "@dense = internal unnamed_addr constant { [65 x i64], [128 x i64] } "
            f"{{ [65 x i64] [{values}], [128 x i64] zeroinitializer }}, align 8\n"
            + MEMCPY
            + "define void @init(ptr align 8 %out) {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @dense, i64 1544, i1 false)\n"
            "  ret void\n}\n",
        )
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(0, json.loads(result.stdout)["rewritten_copies"])
        self.assertIn("@dense", self.cleaned_ir(output))

    def test_constants_within_the_leaf_limits_keep_leaf_stores_without_a_zero_fill(self) -> None:
        source = self.assemble(
            "small_default",
            "@small = internal unnamed_addr constant { i64, i64, [48 x i8] } { i64 0, i64 5, [48 x i8] undef }\n"
            + MEMCPY
            + "define void @init(ptr align 8 %out) {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @small, i64 64, i1 false)\n"
            "  ret void\n}\n",
        )
        result, output = self.run_pass("sparse-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(0, json.loads(result.stdout)["zero_filled_constants"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("llvm.memset", ir)
        self.assertIn("store i64 0, ptr %out, align 8", ir)

    def test_zero_filled_copy_coalesces_nonzero_byte_array_runs(self) -> None:
        url = b"https://ai-gateway.vercel.sh/v4/ai/language-model"
        self.assertEqual(49, len(url))
        padded = url + b"\x00" * (512 - len(url))
        ir_bytes = "".join(f"\\{b:02X}" if b < 32 or b >= 127 or b in (34, 92) else chr(b) for b in padded)
        source = self.assemble(
            "url_default",
            f'@default = internal unnamed_addr constant {{ [4096 x i8], i64, [512 x i8] }} '
            f'{{ [4096 x i8] zeroinitializer, i64 49, [512 x i8] c"{ir_bytes}" }}, align 8\n'
            + MEMCPY
            + "define i32 @main() {\n"
            "  %dst = alloca [4616 x i8], align 8\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %dst, ptr align 8 @default, i64 4616, i1 false)\n"
            "  %len_p = getelementptr inbounds i8, ptr %dst, i64 4096\n"
            "  %len = load i64, ptr %len_p, align 8\n"
            "  %ok_len = icmp eq i64 %len, 49\n"
            "  %first_p = getelementptr inbounds i8, ptr %dst, i64 4104\n"
            "  %first = load i8, ptr %first_p, align 1\n"
            "  %ok_first = icmp eq i8 %first, 104\n"
            "  %last_p = getelementptr inbounds i8, ptr %dst, i64 4152\n"
            "  %last = load i8, ptr %last_p, align 1\n"
            "  %ok_last = icmp eq i8 %last, 108\n"
            "  %zero_p = getelementptr inbounds i8, ptr %dst, i64 4153\n"
            "  %zero = load i8, ptr %zero_p, align 1\n"
            "  %ok_zero = icmp eq i8 %zero, 0\n"
            "  %a = and i1 %ok_len, %ok_first\n"
            "  %b = and i1 %ok_last, %ok_zero\n"
            "  %all = and i1 %a, %b\n"
            "  %rc = select i1 %all, i32 0, i32 1\n"
            "  ret i32 %rc\n}\n",
        )
        self.assertEqual(0, self.exit_code(source))
        result, output = self.run_pass("sparse-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, json.loads(result.stdout)["zero_filled_constants"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("@default", ir)
        body = ir.split("define i32 @main", 1)[1].split("\n}", 1)[0]
        stores = [line.strip() for line in body.splitlines() if line.strip().startswith("store ")]
        # 1 i64 for len + 6 i64 + 1 i8 for the 49-byte URL = 8 stores (not 50).
        self.assertEqual(8, len(stores), stores)
        self.assertEqual(0, self.exit_code(output))

    def test_large_mostly_zero_struct_with_over_64_small_leaves_is_zero_filled(self) -> None:
        # 70 nonzero i32 leaves = 280 bytes (<= 512) inside a 40 KiB constant.
        values = ", ".join(f"i32 {n + 1}" for n in range(70))
        source = self.assemble(
            "many_leaves",
            f"@large = internal unnamed_addr constant {{ [70 x i32], [40960 x i8] }} "
            f"{{ [70 x i32] [{values}], [40960 x i8] zeroinitializer }}, align 8\n"
            + MEMCPY
            + "define i32 @main() {\n"
            "  %dst = alloca [41240 x i8], align 8\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %dst, ptr align 8 @large, i64 41240, i1 false)\n"
            "  %p0 = load i32, ptr %dst, align 4\n"
            "  %p69_ptr = getelementptr inbounds i8, ptr %dst, i64 276\n"
            "  %p69 = load i32, ptr %p69_ptr, align 4\n"
            "  %tail_ptr = getelementptr inbounds i8, ptr %dst, i64 41239\n"
            "  %tail = load i8, ptr %tail_ptr, align 1\n"
            "  %ok0 = icmp eq i32 %p0, 1\n"
            "  %ok69 = icmp eq i32 %p69, 70\n"
            "  %okt = icmp eq i8 %tail, 0\n"
            "  %all = and i1 %ok0, %ok69\n"
            "  %all2 = and i1 %all, %okt\n"
            "  %rc = select i1 %all2, i32 0, i32 1\n"
            "  ret i32 %rc\n}\n",
        )
        self.assertEqual(0, self.exit_code(source))
        result, output = self.run_pass("sparse-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, json.loads(result.stdout)["zero_filled_constants"])
        self.assertNotIn("@large", self.cleaned_ir(output))
        self.assertEqual(0, self.exit_code(output))

    @staticmethod
    def _ir_bytes(raw: bytes) -> str:
        return "".join(f"\\{b:02X}" if b < 32 or b >= 127 or b in (34, 92) else chr(b) for b in raw)

    def test_coalesced_byte_runs_cover_all_widths_high_bits_and_every_byte(self) -> None:
        # Build a 4096-byte buffer with multiple zero-separated runs exercising
        # i64, i32, i16, and i8 widths, unaligned offsets, high-bit bytes
        # (0x80..0xff), a single-zero gap, and a run at the end of the array.
        buf = bytearray(4096)
        runs = [
            (3, bytes(range(0x80, 0x8F))),  # 15 bytes -> i64 + i32 + i16 + i8
            (19, b"\xFF\xFE\xFD\xFC\xFB\xFA\xF9"),  # 7 bytes after single zero -> i32 + i16 + i8
            (41, b"\x91\x92\x93\x94\x95\x96"),  # 6 bytes -> i32 + i16
            (60, b"\xA1\xA2\xA3"),  # 3 bytes -> i16 + i8
            (4092, b"\xD1\xD2\xD3\xD4"),  # 4 bytes at tail -> i32
        ]
        for off, data in runs:
            buf[off:off + len(data)] = data
        lit = self._ir_bytes(bytes(buf))
        source = self.assemble(
            "coalesce_all_widths",
            f'@src = internal unnamed_addr constant [4096 x i8] c"{lit}", align 8\n'
            f'@expect = private constant [4096 x i8] c"{lit}", align 8\n'
            + MEMCPY
            + "declare void @llvm.memset.p0.i64(ptr nocapture writeonly, i8, i64, i1 immarg)\n"
            + "define i32 @main() {\n"
            "entry:\n"
            "  %dst = alloca [4096 x i8], align 8\n"
            "  call void @llvm.memset.p0.i64(ptr align 8 %dst, i8 -86, i64 4096, i1 false)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %dst, ptr align 8 @src, i64 4096, i1 false)\n"
            "  br label %loop\n"
            "loop:\n"
            "  %i = phi i64 [ 0, %entry ], [ %next, %cont ]\n"
            "  %dp = getelementptr inbounds i8, ptr %dst, i64 %i\n"
            "  %ep = getelementptr inbounds i8, ptr @expect, i64 %i\n"
            "  %dv = load i8, ptr %dp, align 1\n"
            "  %ev = load i8, ptr %ep, align 1\n"
            "  %eq = icmp eq i8 %dv, %ev\n"
            "  br i1 %eq, label %cont, label %fail\n"
            "cont:\n"
            "  %next = add nuw i64 %i, 1\n"
            "  %done = icmp eq i64 %next, 4096\n"
            "  br i1 %done, label %ok, label %loop\n"
            "ok:\n"
            "  ret i32 0\n"
            "fail:\n"
            "  ret i32 1\n}\n",
        )
        self.assertEqual(0, self.exit_code(source))
        result, output = self.run_pass("sparse-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(1, json.loads(result.stdout)["zero_filled_constants"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("@src =", ir)
        self.assertIn("store i64 ", ir)
        self.assertIn("store i32 ", ir)
        self.assertIn("store i16 ", ir)
        self.assertIn("store i8 ", ir)
        self.assertEqual(0, self.exit_code(output))

    def test_coalesced_byte_runs_respect_big_endian_and_missing_datalayout_fallback(self) -> None:
        buf = bytearray(4096)
        sample = bytes([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x8F])
        buf[0:len(sample)] = sample
        lit = self._ir_bytes(bytes(buf))
        body = (
            f'@src = internal unnamed_addr constant [4096 x i8] c"{lit}", align 8\n'
            + MEMCPY
            + "define i32 @main() {\n"
            "  %dst = alloca [4096 x i8], align 8\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %dst, ptr align 8 @src, i64 4096, i1 false)\n"
            "  %p14 = getelementptr inbounds i8, ptr %dst, i64 14\n"
            "  %v14 = load i8, ptr %p14, align 1\n"
            "  %ok = icmp eq i8 %v14, -113\n"
            "  %rc = select i1 %ok, i32 0, i32 1\n"
            "  ret i32 %rc\n}\n"
        )
        # Big-endian module datalayout: check exact big-endian integer words.
        be_ll = self.root / "coalesce_be.ll"
        be_bc = self.root / "coalesce_be.bc"
        be_ll.write_text('target datalayout = "E-m:e-p:64:64-i64:64-n32:64-S128"\n' + body, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(be_ll), "-o", str(be_bc)], check=True)
        res_be, out_be = self.run_pass("sparse-constants", be_bc)
        self.assertEqual(0, res_be.returncode, res_be.stderr)
        self.assertEqual(1, json.loads(res_be.stdout)["zero_filled_constants"])
        ir_be = self.cleaned_ir(out_be)
        self.assertIn(f"store i64 {int.from_bytes(sample[0:8], 'big')},", ir_be)
        self.assertIn(f"store i32 {int.from_bytes(sample[8:12], 'big')},", ir_be)
        self.assertIn(f"store i16 {int.from_bytes(sample[12:14], 'big')},", ir_be)
        self.assertIn("store i8 -113,", ir_be)

        # Missing datalayout: falls back safely to 15 single-byte i8 stores.
        nodl_ll = self.root / "coalesce_nodl.ll"
        nodl_bc = self.root / "coalesce_nodl.bc"
        nodl_ll.write_text(body, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(nodl_ll), "-o", str(nodl_bc)], check=True)
        res_nodl, out_nodl = self.run_pass("sparse-constants", nodl_bc)
        self.assertEqual(0, res_nodl.returncode, res_nodl.stderr)
        self.assertEqual(1, json.loads(res_nodl.stdout)["zero_filled_constants"])
        ir_nodl = self.cleaned_ir(out_nodl)
        self.assertNotIn("store i64 ", ir_nodl)
        self.assertEqual(15, ir_nodl.count("store i8 "), ir_nodl)
        self.assertEqual(0, self.exit_code(out_nodl))

    def test_partial_copy_splitting_coalesced_store_skips_safely(self) -> None:
        buf = bytearray(4096)
        buf[0:12] = bytes(range(1, 13))  # i64 at 0..8, i32 at 8..12
        lit = self._ir_bytes(bytes(buf))
        # Partial copy of 5 bytes cuts across the coalesced i64 store at 0..8.
        source = self.assemble(
            "partial_split",
            f'@src = internal unnamed_addr constant [4096 x i8] c"{lit}", align 8\n'
            + MEMCPY
            + "declare void @llvm.memset.p0.i64(ptr nocapture writeonly, i8, i64, i1 immarg)\n"
            + "define i32 @main() {\n"
            "  %dst = alloca [16 x i8], align 8\n"
            "  call void @llvm.memset.p0.i64(ptr align 8 %dst, i8 -86, i64 16, i1 false)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %dst, ptr align 8 @src, i64 5, i1 false)\n"
            "  %p4 = getelementptr inbounds i8, ptr %dst, i64 4\n"
            "  %v4 = load i8, ptr %p4, align 1\n"
            "  %p5 = getelementptr inbounds i8, ptr %dst, i64 5\n"
            "  %v5 = load i8, ptr %p5, align 1\n"
            "  %ok4 = icmp eq i8 %v4, 5\n"
            "  %ok5 = icmp eq i8 %v5, -86\n"
            "  %ok = and i1 %ok4, %ok5\n"
            "  %rc = select i1 %ok, i32 0, i32 1\n"
            "  ret i32 %rc\n}\n",
        )
        self.assertEqual(0, self.exit_code(source))
        result, output = self.run_pass("sparse-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(0, json.loads(result.stdout)["zero_filled_constants"])
        self.assertIn("@src =", self.cleaned_ir(output))
        self.assertEqual(0, self.exit_code(output))

    def test_zero_filled_copy_enforces_128_vs_129_leaf_boundary(self) -> None:
        for count, expected_zero_filled in ((128, 1), (129, 0)):
            with self.subTest(leaves=count):
                # Alternating nonzero/zero bytes prevent coalescing, so each nonzero byte is 1 leaf.
                buf = bytearray(4096)
                for idx in range(count):
                    buf[idx * 2] = (idx % 250) + 1
                lit = self._ir_bytes(bytes(buf))
                source = self.assemble(
                    f"leaf_cap_{count}",
                    f'@src = internal unnamed_addr constant [4096 x i8] c"{lit}", align 8\n'
                    f'@expect = private constant [4096 x i8] c"{lit}", align 8\n'
                    + MEMCPY
                    + "define i32 @main() {\n"
                    "entry:\n"
                    "  %dst = alloca [4096 x i8], align 8\n"
                    "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %dst, ptr align 8 @src, i64 4096, i1 false)\n"
                    "  br label %loop\n"
                    "loop:\n"
                    "  %i = phi i64 [ 0, %entry ], [ %next, %cont ]\n"
                    "  %dp = getelementptr inbounds i8, ptr %dst, i64 %i\n"
                    "  %ep = getelementptr inbounds i8, ptr @expect, i64 %i\n"
                    "  %dv = load i8, ptr %dp, align 1\n"
                    "  %ev = load i8, ptr %ep, align 1\n"
                    "  %eq = icmp eq i8 %dv, %ev\n"
                    "  br i1 %eq, label %cont, label %fail\n"
                    "cont:\n"
                    "  %next = add nuw i64 %i, 1\n"
                    "  %done = icmp eq i64 %next, 4096\n"
                    "  br i1 %done, label %ok, label %loop\n"
                    "ok:\n"
                    "  ret i32 0\n"
                    "fail:\n"
                    "  ret i32 1\n}\n",
                )
                self.assertEqual(0, self.exit_code(source))
                result, output = self.run_pass("sparse-constants", source)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(expected_zero_filled, json.loads(result.stdout)["zero_filled_constants"])
                if expected_zero_filled:
                    self.assertNotIn("@src =", self.cleaned_ir(output))
                else:
                    self.assertIn("@src =", self.cleaned_ir(output))
                self.assertEqual(0, self.exit_code(output))


def _blob_layout(ir: str) -> tuple[bytes, dict[str, int]]:
    """The overlaid blob's bytes and each alias's offset into it."""
    line = next(l for l in ir.splitlines() if l.startswith("@pgso.overlaid_constants = "))
    literal = line.split(' c"', 1)[1].rsplit('"', 1)[0]
    raw, i = bytearray(), 0
    while i < len(literal):
        if literal[i] == "\\":
            raw.append(int(literal[i + 1:i + 3], 16))
            i += 3
        else:
            raw.append(ord(literal[i]))
            i += 1
    offsets = {}
    for l in ir.splitlines():
        if " alias " in l and "@pgso.overlaid_constants" in l:
            name = l.split(" =", 1)[0].lstrip("@")
            offsets[name] = int(l.rsplit("i64 ", 1)[1].rstrip(")")) if "getelementptr" in l else 0
    return bytes(raw), offsets


# Cold (minsize) copies of three error-union results and one null optional.
OVERLAY = (
    "%Big = type { [120 x i8] }\n"
    "%Small = type { [40 x i8] }\n"
    "@big_a = internal unnamed_addr constant { %Big, i16, [6 x i8] } { %Big undef, i16 653, [6 x i8] undef }, align 8\n"
    "@big_b = internal unnamed_addr constant { %Big, i16, [6 x i8] } { %Big undef, i16 17, [6 x i8] undef }, align 8\n"
    "@small = internal unnamed_addr constant { %Small, i16, [6 x i8] } { %Small undef, i16 9, [6 x i8] undef }, align 8\n"
    "@none = internal unnamed_addr constant { %Big, i8, [7 x i8] } { %Big undef, i8 0, [7 x i8] undef }, align 8\n"
    + MEMCPY
    + "define void @cold(ptr %out, i2 %which) minsize {\n"
    "  switch i2 %which, label %d [ i2 0, label %a i2 1, label %b i2 -2, label %s ]\n"
    "a:\n  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @big_a, i64 %n.a, i1 false)\n  ret void\n"
    "b:\n  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @big_b, i64 %n.a, i1 false)\n  ret void\n"
    "s:\n  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @small, i64 %n.a, i1 false)\n  ret void\n"
    "d:\n  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @none, i64 %n.a, i1 false)\n  ret void\n"
    "}\n"
).replace("%n.a", "128")


@unittest.skipUnless(AVAILABLE, "pinned LLVM with libLLVM is not installed")
class OverlayConstantTests(LlvmCase):
    def text(self, bitcode: pathlib.Path) -> str:
        return subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(bitcode), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout

    def test_mostly_undefined_constants_share_one_blob_and_keep_their_bytes(self) -> None:
        source = self.assemble(
            "overlay",
            OVERLAY
            + "define i16 @code_a() minsize {\n  %v = load i16, ptr getelementptr inbounds (i8, ptr @big_a, i64 120), align 8\n  ret i16 %v\n}\n"
            "define i16 @code_b() minsize {\n  %v = load i16, ptr getelementptr inbounds (i8, ptr @big_b, i64 120), align 8\n  ret i16 %v\n}\n"
            "define i8 @tag() minsize {\n  %v = load i8, ptr getelementptr inbounds (i8, ptr @none, i64 120), align 8\n  ret i8 %v\n}\n",
        )
        result, output = self.run_pass("overlay-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        self.assertIn('"members": 4', result.stdout)
        ir = self.cleaned_ir(output)
        blob, offsets = _blob_layout(ir)
        self.assertEqual({"big_a", "big_b", "small", "none"}, set(offsets))
        self.assertLess(len(blob), 3 * 128 + 48)
        for name, offset in offsets.items():
            self.assertEqual(0, offset % 8, name)
            self.assertLessEqual(offset + (48 if name == "small" else 128), len(blob), name)
        self.assertEqual(653, int.from_bytes(blob[offsets["big_a"] + 120:][:2], "little"))
        self.assertEqual(17, int.from_bytes(blob[offsets["big_b"] + 120:][:2], "little"))
        self.assertEqual(9, int.from_bytes(blob[offsets["small"] + 40:][:2], "little"))
        self.assertEqual(0, blob[offsets["none"] + 120])
        # Loads through the aliases still fold to the original defined bytes.
        folded = self.root / "folded.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=instsimplify", str(output), "-o", str(folded)], check=True)
        folded_ir = self.text(folded)
        self.assertIn("ret i16 653", folded_ir)
        self.assertIn("ret i16 17", folded_ir)
        self.assertIn("ret i8 0", folded_ir)

    def test_small_and_hot_members_read_zeros_in_their_undefined_bytes(self) -> None:
        source = self.assemble(
            "guarded",
            OVERLAY
            + "define i16 @hot() {\n  %v = load i16, ptr getelementptr inbounds (i8, ptr @big_b, i64 120), align 8\n  ret i16 %v\n}\n",
        )
        result, output = self.run_pass("overlay-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"guarded_members": 2', result.stdout)
        blob, offsets = _blob_layout(self.cleaned_ir(output))
        for name, size, code_at in (("small", 48, 40), ("big_b", 128, 120)):
            extent = bytearray(blob[offsets[name]:offsets[name] + size])
            extent[code_at:code_at + 2] = b"\0\0"
            self.assertEqual(bytes(size), bytes(extent), name)

    def test_pointer_address_and_placed_constants_are_untouched(self) -> None:
        source = self.assemble(
            "kept",
            "@target = global i64 0\n"
            "@relocated = internal unnamed_addr constant { ptr, [120 x i8] } { ptr @target, [120 x i8] undef }, align 8\n"
            "@compared = internal unnamed_addr constant { [120 x i8], i16, [6 x i8] } { [120 x i8] undef, i16 3, [6 x i8] undef }, align 8\n"
            "@named = internal unnamed_addr constant { [120 x i8], i16, [6 x i8] } { [120 x i8] undef, i16 4, [6 x i8] undef }, section \"__TEXT,__fx\", align 8\n"
            "@significant = internal constant { [120 x i8], i16, [6 x i8] } { [120 x i8] undef, i16 5, [6 x i8] undef }, align 8\n"
            "declare void @use(ptr)\n"
            "define i1 @f(ptr %p) minsize {\n"
            "  call void @use(ptr @relocated)\n  call void @use(ptr @named)\n  call void @use(ptr @significant)\n"
            "  %c = icmp eq ptr %p, @compared\n  ret i1 %c\n}\n",
        )
        result, output = self.run_pass("overlay-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"members": 0', result.stdout)
        ir = self.cleaned_ir(output)
        self.assertNotIn("@pgso.overlaid_constants", ir)
        for name in ("relocated", "compared", "named", "significant"):
            self.assertIn(f"@{name} = internal", ir)

    def test_constants_listed_as_used_stay_globals(self) -> None:
        source = self.assemble(
            "used",
            OVERLAY + '@llvm.used = appending global [1 x ptr] [ptr @big_a], section "llvm.metadata"\n',
        )
        result, output = self.run_pass("overlay-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"members": 3', result.stdout)
        ir = self.cleaned_ir(output)
        self.assertIn("@big_a = internal unnamed_addr constant", ir)
        self.assertIn("[ptr @big_a]", ir)
        self.assertEqual({"big_b", "small", "none"}, set(_blob_layout(ir)[1]))



class IrSizeErrorTests(unittest.TestCase):
    def test_an_error_names_the_library_path_escaped(self) -> None:
        # The pipeline copies this script's stderr to the terminal, so the
        # error must not print the --libllvm path raw.
        with tempfile.TemporaryDirectory() as tmp:
            library = pathlib.Path(tmp) / "lib\x1b]0;t\x07\u202e.so"
            result = subprocess.run(
                [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(library), "sparse-constants", str(pathlib.Path(tmp) / "in.bc"), str(pathlib.Path(tmp) / "out.bc")],
                capture_output=True,
                text=True,
                errors="surrogateescape",
            )
        self.assertEqual(1, result.returncode)
        self.assertTrue(result.stderr.startswith("ir_size: "), result.stderr)
        self.assertIn("lib\\x1b]0;t\\x07\\u202e.so", result.stderr)
        for raw in ("\x1b", "\x07", "\u202e"):
            self.assertNotIn(raw, result.stderr)

    def test_a_line_break_in_the_path_cannot_start_a_line_of_its_own(self) -> None:
        # display_text keeps line breaks, so a path must not print a second
        # line that looks like the pipeline's own.
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", f"{tmp}/a\n[pgso] fake line", "sparse-constants", f"{tmp}/in.bc", f"{tmp}/out.bc"],
                capture_output=True,
                text=True,
            )
        self.assertEqual(1, result.returncode)
        self.assertEqual(1, len(result.stderr.splitlines()), result.stderr)
        self.assertIn("a\\x0a[pgso] fake line", result.stderr)

    def test_the_path_cannot_start_a_legacy_workflow_command(self) -> None:
        # GitHub Actions reads "##[command]"
        # anywhere in a line.
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", f"{tmp}/x ##[add-mask]lib.so", "sparse-constants", f"{tmp}/in.bc", f"{tmp}/out.bc"],
                capture_output=True,
                text=True,
            )
        self.assertEqual(1, result.returncode)
        self.assertNotIn("##[", result.stderr)
        self.assertIn("x ##\\x5badd-mask]lib.so", result.stderr)


if __name__ == "__main__":
    unittest.main()


# Two regions that differ only in an instruction's constant, 16 or 8898, next
# to a constant expression that nests the constant 16.
NESTED_CONSTANT = """@real_io = internal global { ptr, ptr, i8 } zeroinitializer, align 8
@sink = global i64 0
""" + "".join(
    f"""define i64 @{name}(ptr %app) {{
  %flag = load i8, ptr getelementptr inbounds (i8, ptr @real_io, i64 16), align 8
  %field = getelementptr inbounds i8, ptr %app, i64 {offset}
  %v = load i64, ptr %field, align 8
  %f = zext i8 %flag to i64
  %s = add i64 %v, %f
  store i64 %s, ptr @sink, align 8
  ret i64 %s
}}
"""
    for name, offset in (("first", 16), ("second", 8898))
)

# `low` is in bounds when x < 4; `high` is out of bounds when end > len.
REVERSED_COMPARE = "@sink = global i64 0\n" + "".join(
    f"""define i64 @{name}(ptr %app, {parameters}) {{
  %v = load i64, ptr %app, align 8
  %c = {compare}
  %z = zext i1 %c to i64
  %s = add i64 %v, %z
  store i64 %s, ptr @sink, align 8
  ret i64 %s
}}
"""
    for name, parameters, compare in (
        ("low", "i64 %x", "icmp ult i64 %x, 4"),
        ("high", "i64 %end, i64 %len", "icmp ugt i64 %end, %len"),
    )
)

# Pairs of regions that differ only in one i1 or i16 constant, where the
# first region's constant equals the value one of its exits returns to tell
# the caller where to continue. `slash_menu` is the shape of the slash menu
# test: an optional result, an `orelse` panic, and a bool argument.
EXIT_SELECTORS = {
    "slash_menu": """declare void @layout(ptr)
declare void @widths(ptr, i1)
declare void @panic()
""" + "".join(
        f"""define i32 @{name}(ptr %p) {{
  call void @layout(ptr %p)
  %flag = load i8, ptr %p, align 1
  %set = trunc i8 %flag to i1
  br i1 %set, label %some, label %none
some:
  call void @widths(ptr %p, i1 {value})
  br label %cont
cont:
  ret i32 0
none:
  call void @panic()
  unreachable
}}
"""
        for name, value in (("first", "false"), ("second", "true"))
    ),
    "three_exits": """declare void @work(ptr)
declare void @e1()
declare void @e2()
declare void @e3()
""" + "".join(
        f"""define void @{name}(ptr %p, i1 %c1, i1 %c2) {{
  call void @work(ptr %p)
  br i1 %c1, label %x, label %out1
x:
  store i16 {value}, ptr %p, align 2
  br i1 %c2, label %out2, label %out3
out1:
  call void @e1()
  ret void
out2:
  call void @e2()
  ret void
out3:
  call void @e3()
  ret void
}}
"""
        for name, value in (("first", 1), ("second", 2))
    ),
    "phi": """declare void @work(ptr)
declare void @use(i1)
declare void @panic()
""" + "".join(
        f"""define void @{name}(ptr %p, i1 %c, i1 %d) {{
  call void @work(ptr %p)
  br i1 %c, label %a, label %b
a:
  call void @work(ptr %p)
  br label %m
b:
  call void @work(ptr %p)
  br label %m
m:
  %v = phi i1 [ {value}, %a ], [ %d, %b ]
  call void @use(i1 %v)
  br i1 %d, label %ok, label %bad
ok:
  ret void
bad:
  call void @panic()
  unreachable
}}
"""
        for name, value in (("first", "false"), ("second", "true"))
    ),
}

# llvm-reduce's reduction of six fx footer functions. The outliner gives the
# two regions one outlined function with two copies of the exit PHI and two
# output blocks, and nothing branches to either block, so neither call site's
# result is ever stored.
DROPPED_OUTPUT = """declare void @llvm.memcpy.p0.p0.i64(ptr noalias writeonly captures(none), ptr noalias readonly captures(none), i64, i1 immarg) #0
define fastcc i16 @row() {
  br label %a
a:
  br i1 false, label %exit, label %b
b:
  br i1 false, label %exit, label %exit
1:
  br label %exit
2:
  br i1 false, label %exit, label %exit
e:
  br i1 false, label %exit, label %second
first:
  %3 = call fastcc i16 @append(ptr null, i64 0)
  %ok1 = icmp eq i16 0, 0
  br i1 false, label %5, label %4
4:
  store i32 0, ptr null, align 4
  br label %exit
5:
  call void @llvm.memcpy.p0.p0.i64(ptr null, ptr null, i64 0, i1 false)
  br label %exit
second:
  %6 = call fastcc i16 @append(ptr null, i64 0)
  %ok2 = icmp eq i16 0, 0
  br i1 false, label %8, label %7
7:
  store i32 0, ptr null, align 4
  br label %exit
8:
  call void @llvm.memcpy.p0.p0.i64(ptr null, ptr null, i64 0, i1 false)
  br label %exit
exit:
  %r = phi i16 [ 0, %2 ], [ 0, %2 ], [ 0, %b ], [ 0, %b ], [ 0, %1 ], [ 0, %5 ], [ 0, %4 ], [ 0, %a ], [ 0, %8 ], [ 0, %7 ], [ 0, %e ]
  ret i16 0
}
declare fastcc i16 @append(ptr, i64)
attributes #0 = { nocallback nofree nounwind willreturn memory(argmem: readwrite) }
"""

# Three identical multi-exit regions where region 0/1 have outputs only on exits
# 0 and 2 while region 2 also has an output on exit 1. LLVM's IROutliner emits
# `i32 0 -> output_block_2_1` on exit 1 instead of `i32 1`, dropping region 2's
# output store and overflowing region 0/1's output slot.
MISMATCHED_OUTPUT_SWITCH = """
target triple = "x86_64-unknown-linux-musl"

declare i32 @callee(ptr, i32, i32, i32)
declare i32 @check(i32, ptr)

define i64 @caller_pair(ptr %p0, ptr %p1, ptr %p2, i32 %sel) minsize cold {
entry:
  switch i32 %sel, label %regB [
    i32 0, label %regA0
    i32 1, label %regA1
  ]

regA0:
  %a1 = call i32 @callee(ptr %p0, i32 1, i32 2, i32 3)
  %a2 = call i32 @check(i32 %a1, ptr %p0)
  %a3 = icmp eq i32 %a2, 0
  br i1 %a3, label %regA0_ok, label %regA0_err

regA0_err:
  %a_e = add i32 %a2, 1
  br label %err

regA0_ok:
  %a0 = getelementptr inbounds i8, ptr %p0, i64 24
  %a4 = load i8, ptr %a0, align 1
  %a5 = icmp eq i8 %a4, 1
  br i1 %a5, label %regA0_done, label %regA0_bad

regA0_bad:
  %a6 = zext i8 %a4 to i64
  br label %bad

regA0_done:
  ret i64 10

regA1:
  %c1 = call i32 @callee(ptr %p1, i32 1, i32 2, i32 3)
  %c2 = call i32 @check(i32 %c1, ptr %p1)
  %c3 = icmp eq i32 %c2, 0
  br i1 %c3, label %regA1_ok, label %regA1_err

regA1_err:
  %c_e = add i32 %c2, 1
  br label %err

regA1_ok:
  %c0 = getelementptr inbounds i8, ptr %p1, i64 24
  %c4 = load i8, ptr %c0, align 1
  %c5 = icmp eq i8 %c4, 1
  br i1 %c5, label %regA1_done, label %regA1_bad

regA1_bad:
  %c6 = zext i8 %c4 to i64
  br label %bad

regA1_done:
  ret i64 20

regB:
  %b1 = call i32 @callee(ptr %p2, i32 1, i32 2, i32 3)
  %b2 = call i32 @check(i32 %b1, ptr %p2)
  %b3 = icmp eq i32 %b2, 0
  br i1 %b3, label %regB_ok, label %regB_err

regB_err:
  %b_e = add i32 %b2, 1
  br label %err

regB_ok:
  %b0 = getelementptr inbounds i8, ptr %p2, i64 24
  %b4 = load i8, ptr %b0, align 1
  %b5 = icmp eq i8 %b4, 1
  br i1 %b5, label %regB_done, label %regB_bad

regB_bad:
  %b6 = zext i8 %b4 to i64
  br label %bad

regB_done:
  %b7 = ptrtoint ptr %b0 to i64
  ret i64 %b7

err:
  %e = phi i32 [ %a_e, %regA0_err ], [ %c_e, %regA1_err ], [ %b_e, %regB_err ]
  %e64 = zext i32 %e to i64
  ret i64 %e64

bad:
  %v = phi i64 [ %a6, %regA0_bad ], [ %c6, %regA1_bad ], [ %b6, %regB_bad ]
  ret i64 %v
}
"""


@unittest.skipUnless(AVAILABLE, "pinned LLVM with libLLVM is not installed")
class OutlinedConstantTests(LlvmCase):
    def outline(self, source: pathlib.Path) -> pathlib.Path:
        output = self.root / f"{source.stem}.outlined.bc"
        subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=iroutliner", "-ir-outlining-no-cost", str(source), "-o", str(output)],
            check=True,
        )
        return output

    def check(self, bitcode: pathlib.Path) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "check-outlined", str(bitcode)],
            capture_output=True,
            text=True,
        )

    def text(self, bitcode: pathlib.Path) -> str:
        return subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(bitcode), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout

    def dropped(self, bitcode: pathlib.Path) -> dict:
        result = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "dropped-outputs", str(bitcode)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        return json.loads(result.stdout)

    def test_dropped_outputs_names_the_outlined_function_and_its_callers(self) -> None:
        outlined = self.outline(self.assemble("dropped", DROPPED_OUTPUT))
        self.assertIn("; No predecessors!", self.text(outlined).split("define internal")[1])

        summary = self.dropped(outlined)

        self.assertEqual(1, summary["outlined_functions"])
        self.assertEqual(["row"], summary["callers"])
        [instance] = summary["instances"]
        self.assertEqual("outlined_ir_func_0", instance["function"])
        self.assertEqual(["output_block_0_0", "output_block_1_0"], instance["blocks"])
        self.assertTrue(instance["stores_to_parameter"])
        self.assertEqual(["row"], instance["callers"])

    def test_check_rejects_output_stores_that_nothing_reaches(self) -> None:
        result = self.check(self.outline(self.assemble("dropped", DROPPED_OUTPUT)))

        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn(
            "outlined_ir_func_0: output stores in blocks with no predecessors "
            "(output_block_0_0, output_block_1_0), called from row",
            result.stderr,
        )

    def test_dropped_outputs_finds_nothing_in_a_correct_outline(self) -> None:
        _, widened = self.run_pass("widen-constants", self.assemble("slash_menu", EXIT_SELECTORS["slash_menu"]))

        summary = self.dropped(self.outline(widened))

        self.assertEqual({"callers": [], "instances": [], "outlined_functions": 1, "pass": "dropped-outputs"}, summary)

    def test_dropped_outputs_flags_inconsistent_output_switch_cases(self) -> None:
        source = self.assemble("mismatched_switch", MISMATCHED_OUTPUT_SWITCH)
        outlined = self.outline(source)
        ir = self.text(outlined)
        self.assertIn("i32 0, label %output_block_2_1", ir)
        self.assertIn("i32 1, label %output_block_2_0", ir)

        summary = self.dropped(outlined)
        self.assertEqual(1, summary["outlined_functions"])
        self.assertEqual(["caller_pair"], summary["callers"])
        [instance] = summary["instances"]
        self.assertEqual("outlined_ir_func_0", instance["function"])
        self.assertIn("output_block_2_1", instance["blocks"])
        self.assertTrue(instance["stores_to_parameter"])
        self.assertEqual(["caller_pair"], instance["callers"])

        check = self.check(outlined)
        self.assertEqual(1, check.returncode, check.stdout)
        self.assertIn("outlined_ir_func_0", check.stderr)
        self.assertIn("caller_pair", check.stderr)

        # Marking the flagged caller `nooutline` and re-outlining clears it.
        excl = self.root / "excl.txt"
        excl.write_text("caller_pair\n", encoding="utf-8")
        no_out = self.root / "mismatched_switch.noout.bc"
        res = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--functions",
                str(excl),
                "no-outline",
                str(source),
                str(no_out),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, res.returncode, res.stderr)
        reoutlined = self.outline(no_out)
        self.assertEqual([], self.dropped(reoutlined)["instances"])
        self.assertEqual(0, self.check(reoutlined).returncode)

    def test_dropped_outputs_flags_null_and_small_alloca_output_slots(self) -> None:
        base_fn = (
            'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
            'target triple = "x86_64-unknown-linux-musl"\n'
            "define internal void @outlined_ir_func_0(ptr %in, ptr %out, i32 %sel) {\n"
            "entry:\n"
            "  switch i32 %sel, label %final_block_0 [\n"
            "    i32 0, label %output_block_0_0\n"
            "  ]\n"
            "output_block_0_0:\n"
            "  store ptr %in, ptr %out, align 8\n"
            "  br label %final_block_0\n"
            "final_block_0:\n"
            "  ret void\n"
            "}\n"
        )
        # Safe caller: valid 8-byte alloca for case 0, null only on default (-1).
        safe_ir = base_fn + (
            "define void @safe_caller(ptr %p) {\n"
            "entry:\n"
            "  %slot = alloca ptr, align 8\n"
            "  call void @outlined_ir_func_0(ptr %p, ptr %slot, i32 0)\n"
            "  call void @outlined_ir_func_0(ptr %p, ptr null, i32 -1)\n"
            "  ret void\n"
            "}\n"
        )
        safe_bc = self.assemble("switch_slot_safe", safe_ir)
        self.assertEqual([], self.dropped(safe_bc)["instances"])
        self.assertEqual(0, self.check(safe_bc).returncode)

        for label, bad_caller in (
            (
                "null_output_slot",
                "define void @bad_caller(ptr %p) {\n"
                "entry:\n"
                "  call void @outlined_ir_func_0(ptr %p, ptr null, i32 0)\n"
                "  ret void\n"
                "}\n",
            ),
            (
                "small_alloca_slot",
                "define void @bad_caller(ptr %p) {\n"
                "entry:\n"
                "  %slot = alloca i16, align 2\n"
                "  call void @outlined_ir_func_0(ptr %p, ptr %slot, i32 0)\n"
                "  ret void\n"
                "}\n",
            ),
        ):
            with self.subTest(case=label):
                bad_bc = self.assemble(f"switch_slot_{label}", base_fn + bad_caller)
                summary = self.dropped(bad_bc)
                self.assertEqual(["bad_caller"], summary["callers"], summary)
                self.assertEqual(1, len(summary["instances"]), summary)
                self.assertEqual("outlined_ir_func_0", summary["instances"][0]["function"])
                self.assertIn("output_block_0_0", summary["instances"][0]["blocks"])
                check = self.check(bad_bc)
                self.assertEqual(1, check.returncode, check.stdout)
                self.assertIn("outlined_ir_func_0", check.stderr)
                self.assertIn("bad_caller", check.stderr)

    def test_check_rejects_a_nested_constant_the_outliner_folded_into_a_parameter(self) -> None:
        outlined = self.outline(self.assemble("nested", NESTED_CONSTANT))

        result = self.check(outlined)

        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("IR outliner miscompiled an outlined function", result.stderr)
        self.assertIn("constant expression", result.stderr)

    def test_expanded_expressions_keep_each_region_constant(self) -> None:
        result, expanded = self.run_pass("expand-constant-exprs", self.assemble("nested", NESTED_CONSTANT))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_operands": 2', result.stdout)
        outlined = self.outline(expanded)

        check = self.check(outlined)

        self.assertEqual(0, check.returncode, check.stderr)
        self.assertIn('"outlined_functions": 1', check.stdout)
        ir = self.text(outlined)
        self.assertEqual(2, ir.count("getelementptr inbounds i8, ptr @real_io, i64 16"))
        self.assertIn("i64 8898", ir)
        self.assertNotIn("@real_io, i64 %", ir)

    def test_outliner_passes_a_greater_than_region_its_operands_unreversed(self) -> None:
        ir = self.text(self.outline(self.assemble("reversed", REVERSED_COMPARE)))

        self.assertIn("icmp ult i64 %1, %2", ir)
        self.assertIn("call void @outlined_ir_func_0(ptr %app, i64 %end, i64 %len,", ir)

    def test_swapped_compares_keep_each_region_comparison(self) -> None:
        result, swapped = self.run_pass("swap-compares", self.assemble("reversed", REVERSED_COMPARE))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"swapped_compares": 1', result.stdout)

        ir = self.text(self.outline(swapped))

        self.assertIn("icmp ult i64 %1, %2", ir)
        self.assertIn("call void @outlined_ir_func_0(ptr %app, i64 %x, i64 4,", ir)
        self.assertIn("call void @outlined_ir_func_0(ptr %app, i64 %len, i64 %end,", ir)

    def test_swap_compares_rewrites_every_greater_than_predicate_and_keeps_flags(self) -> None:
        compares = (
            ("icmp ugt i64 %a, %b", "icmp ult i64 %b, %a"),
            ("icmp samesign uge i64 %a, %b", "icmp samesign ule i64 %b, %a"),
            ("icmp sgt i64 %a, 7", "icmp slt i64 7, %a"),
            ("icmp sge i64 %a, %b", "icmp sle i64 %b, %a"),
            ("fcmp nnan ogt double %x, %y", "fcmp nnan olt double %y, %x"),
            ("fcmp oge double %x, %y", "fcmp ole double %y, %x"),
            ("fcmp ugt double %x, %y", "fcmp ult double %y, %x"),
            ("fcmp uge double %x, %y", "fcmp ule double %y, %x"),
        )
        kept = ("icmp ult i64 %a, %b", "icmp eq i64 %a, %b", "fcmp olt double %x, %y")
        body = "".join(f"  %c{i} = {compare}\n  store volatile i1 %c{i}, ptr %out\n" for i, compare in enumerate(
            [compare for compare, _ in compares] + list(kept)
        ))
        source = self.assemble(
            "compares",
            f"define void @f(i64 %a, i64 %b, double %x, double %y, ptr %out) {{\n{body}  ret void\n}}\n",
        )

        result, output = self.run_pass("swap-compares", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(f'"swapped_compares": {len(compares)}', result.stdout)
        ir = self.cleaned_ir(output)
        for i, (_, swapped) in enumerate(compares):
            self.assertIn(f"%c{i} = {swapped}", ir)
        for i, compare in enumerate(kept, start=len(compares)):
            self.assertIn(f"%c{i} = {compare}", ir)
        for predicate in ("ugt", "uge", "sgt", "sge", "ogt", "oge"):
            self.assertNotIn(f" {predicate} ", ir)

    def test_check_rejects_an_exit_that_returns_a_parameter(self) -> None:
        for name, ir in EXIT_SELECTORS.items():
            with self.subTest(name):
                outlined = self.outline(self.assemble(name, ir))
                self.assertRegex(self.text(outlined), r"ret i(1|16) %")

                result = self.check(outlined)

                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn("exit selector replaced by a parameter", result.stderr)

    def test_widened_constants_keep_each_exit_selector(self) -> None:
        for name in ("slash_menu", "three_exits"):
            with self.subTest(name):
                ir = EXIT_SELECTORS[name]
                result, widened = self.run_pass("widen-constants", self.assemble(name, ir))
                self.assertEqual(0, result.returncode, result.stderr)
                outlined = self.outline(widened)

                check = self.check(outlined)

                self.assertEqual(0, check.returncode, check.stderr)
                self.assertIn('"outlined_functions": 1', check.stdout)
                text = self.text(outlined)
                self.assertNotRegex(text, r"ret i(1|16) %")
                selectors = ("i16 0", "i16 1", "i16 2") if name == "three_exits" else ("i1 true", "i1 false")
                for selector in selectors:
                    self.assertIn(f"ret {selector}\n", text)
                wide = "i32" if name == "three_exits" else "i8"
                self.assertRegex(text, rf"%pgso\.wide = trunc {wide} %\d+ to i(1|16)")

    def test_check_still_rejects_a_phi_constant_that_becomes_an_exit_selector(self) -> None:
        result, widened = self.run_pass("widen-constants", self.assemble("phi", EXIT_SELECTORS["phi"]))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"widened_operands": 0', result.stdout)

        check = self.check(self.outline(widened))

        self.assertEqual(1, check.returncode, check.stdout)
        self.assertIn("exit selector replaced by a parameter", check.stderr)

    def test_widen_constants_keeps_immediates_and_other_types(self) -> None:
        source = self.assemble(
            "widen",
            MEMCPY
            + "declare { i16, i1 } @llvm.uadd.with.overflow.i16(i16, i16)\n"
            "declare void @llvm.assume(i1)\n"
            "declare void @use(i1, i16, i32)\n"
            "define i16 @f(ptr %out, i16 %x, i8 %k, i1 %c) {\n"
            "entry:\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %out, i64 8, i1 false)\n"
            "  call void @llvm.assume(i1 true)\n"
            "  call void asm sideeffect \"\", \"n\"(i16 7)\n"
            "  %sum = call { i16, i1 } @llvm.uadd.with.overflow.i16(i16 %x, i16 1)\n"
            "  call void @use(i1 true, i16 653, i32 5)\n"
            "  %e = getelementptr inbounds [4 x i8], ptr %out, i16 0, i16 3\n"
            "  store i16 2, ptr %e, align 2\n"
            "  switch i8 %k, label %a [ i8 1, label %b ]\n"
            "a:\n  br i1 %c, label %b, label %b\n"
            "b:\n"
            "  %p = phi i16 [ 4, %a ], [ 4, %a ], [ 0, %entry ]\n"
            "  %q = phi i1 [ true, %a ], [ true, %a ], [ %c, %entry ]\n"
            "  ret i16 9\n}\n",
        )

        result, output = self.run_pass("widen-constants", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(4, json.loads(result.stdout)["widened_operands"])
        ir = self.cleaned_ir(output)
        self.assertIn("i64 8, i1 false)", ir)
        self.assertIn("call void @llvm.assume(i1 true)", ir)
        self.assertIn('"n"(i16 7)', ir)
        self.assertIn("i16 %x, i16 %pgso.wide)", ir)
        self.assertRegex(ir, r"call void @use\(i1 %pgso\.wide\d*, i16 %pgso\.wide\d*, i32 5\)")
        self.assertIn("ptr %out, i16 0, i16 3", ir)
        self.assertRegex(ir, r"store i16 %pgso\.wide\d*, ptr %e")
        self.assertIn("i8 1, label %b", ir)
        self.assertIn("%p = phi i16 [ 4, %a ], [ 4, %a ], [ 0, %entry ]", ir)
        self.assertIn("%q = phi i1 [ true, %a ], [ true, %a ], [ %c, %entry ]", ir)
        self.assertIn("ret i16 9", ir)
        self.assertEqual(4, ir.count("= trunc "))

    def test_phi_and_intrinsic_expressions_stay_constant_and_call_arguments_expand(self) -> None:
        source = self.assemble(
            "kept",
            "@g = global [4 x i64] zeroinitializer\n"
            + MEMCPY
            + "declare void @use(ptr)\n"
            "define ptr @f(i1 %c, ptr %out) {\n"
            "entry:\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr getelementptr inbounds (i8, ptr @g, i64 8), i64 8, i1 false)\n"
            "  call void @use(ptr getelementptr inbounds (i8, ptr @g, i64 16))\n"
            "  br i1 %c, label %a, label %b\n"
            "a:\n  br label %b\n"
            "b:\n"
            "  %p = phi ptr [ getelementptr inbounds (i8, ptr @g, i64 24), %a ], [ %out, %entry ]\n"
            "  ret ptr %p\n}\n",
        )

        result, output = self.run_pass("expand-constant-exprs", source)

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_operands": 1', result.stdout)
        ir = self.cleaned_ir(output)
        self.assertIn("ptr getelementptr inbounds (i8, ptr @g, i64 8)", ir)
        self.assertIn("[ getelementptr inbounds (i8, ptr @g, i64 24), %a ]", ir)
        self.assertIn("%pgso.expr = getelementptr inbounds i8, ptr @g, i64 16", ir)
        self.assertIn("call void @use(ptr %pgso.expr)", ir)

    def test_expand_constant_exprs_leaves_catchpad_and_cleanuppad_operands_alone(self) -> None:
        source = self.assemble(
            "expand_eh_pads",
            "@g = global [4 x i64] zeroinitializer\n"
            "declare void @may_throw()\n"
            "declare i32 @__CxxFrameHandler3(...)\n"
            "define void @f() personality ptr @__CxxFrameHandler3 {\n"
            "entry:\n"
            "  invoke void @may_throw() to label %ok unwind label %cs\n"
            "ok:\n"
            "  ret void\n"
            "cs:\n"
            "  %switch = catchswitch within none [label %handler] unwind label %clean\n"
            "handler:\n"
            "  %cp = catchpad within %switch [ptr getelementptr inbounds (i8, ptr @g, i64 8), i32 0, ptr null]\n"
            "  catchret from %cp to label %ok\n"
            "clean:\n"
            "  %cl = cleanuppad within none [ptr getelementptr inbounds (i8, ptr @g, i64 16)]\n"
            "  cleanupret from %cl unwind to caller\n"
            "}\n",
        )
        result, output = self.run_pass("expand-constant-exprs", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(0, json.loads(result.stdout)["rewritten_operands"])
        ir = self.cleaned_ir(output)
        self.assertIn("catchpad within %switch [ptr getelementptr inbounds (i8, ptr @g, i64 8)", ir)
        self.assertIn("cleanuppad within none [ptr getelementptr inbounds (i8, ptr @g, i64 16)]", ir)

    def test_widen_constants_leaves_catchpad_and_cleanuppad_operands_alone(self) -> None:
        source = self.assemble(
            "widen_eh_pads",
            "declare void @may_throw()\n"
            "declare i32 @__CxxFrameHandler3(...)\n"
            "define void @f() personality ptr @__CxxFrameHandler3 {\n"
            "entry:\n"
            "  invoke void @may_throw() to label %ok unwind label %cs\n"
            "ok:\n"
            "  ret void\n"
            "cs:\n"
            "  %switch = catchswitch within none [label %handler] unwind label %clean\n"
            "handler:\n"
            "  %cp = catchpad within %switch [i16 1]\n"
            "  catchret from %cp to label %ok\n"
            "clean:\n"
            "  %cl = cleanuppad within none [i16 2]\n"
            "  cleanupret from %cl unwind to caller\n"
            "}\n",
        )
        result, output = self.run_pass("widen-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(0, json.loads(result.stdout)["widened_operands"])
        ir = self.cleaned_ir(output)
        self.assertIn("catchpad within %switch [i16 1]", ir)
        self.assertIn("cleanuppad within none [i16 2]", ir)


@unittest.skipUnless(AVAILABLE, "pinned LLVM with libLLVM is not installed")
class MinsizeFunctionTests(LlvmCase):
    def test_lists_the_defined_functions_and_those_marked_minsize(self) -> None:
        source = self.assemble(
            "attributes",
            "define void @cold() minsize optsize { ret void }\n"
            "define void @hot() { ret void }\n"
            "declare void @external()\n",
        )
        output = self.root / "attributes.json"

        result = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "minsize-functions", str(source), str(output)],
            capture_output=True,
            text=True,
        )

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual({"defined": ["cold", "hot"], "minsize": ["cold"]}, json.loads(output.read_text()))
        self.assertEqual(
            {"pass": "minsize-functions", "defined_functions": 2, "minsize_functions": 1},
            json.loads(result.stdout),
        )


@unittest.skipUnless(AVAILABLE, "pinned LLVM with libLLVM is not installed")
class NameFunctionsTests(LlvmCase):
    IR = (
        "define private void @cold() { ret void }\n"
        "define internal void @kept() { ret void }\n"
        "define void @exported() {\n"
        "  call void @cold()\n"
        "  call void @kept()\n"
        "  call void @external()\n"
        "  ret void\n"
        "}\n"
        "declare void @external()\n"
    )

    def test_only_private_definitions_become_internal(self) -> None:
        result, output = self.run_pass("name-functions", self.assemble("functions", self.IR))

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual({"pass": "name-functions", "named_functions": 1}, json.loads(result.stdout))
        text = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(output), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout
        self.assertIn("define internal void @cold()", text)
        self.assertIn("define internal void @kept()", text)
        self.assertIn("define void @exported()", text)
        self.assertIn("declare void @external()", text)
        self.assertNotIn("private", text)


@unittest.skipUnless(AVAILABLE, "pinned LLVM with libLLVM is not installed")
class NoOutlineTests(LlvmCase):
    IR = (
        "define void @startup() { ret void }\n"
        "define void @other() { ret void }\n"
        "declare void @external()\n"
    )

    def no_outline(self, source: pathlib.Path, names: str) -> tuple[subprocess.CompletedProcess, pathlib.Path]:
        functions = self.root / "functions.txt"
        functions.write_text(names)
        output = self.root / "marked.bc"
        result = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "--functions", str(functions),
             "no-outline", str(source), str(output)],
            capture_output=True,
            text=True,
        )
        return result, output

    def test_marks_only_the_listed_defined_functions(self) -> None:
        result, output = self.no_outline(self.assemble("functions", self.IR), "startup\nexternal\nmissing\n")

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(
            {"pass": "no-outline", "listed_functions": 3, "marked_functions": 1},
            json.loads(result.stdout),
        )
        text = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(output), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout
        startup = next(line for line in text.splitlines() if line.startswith("define void @startup"))
        other = next(line for line in text.splitlines() if line.startswith("define void @other"))
        group = startup.split("#")[1].split()[0]
        self.assertIn('"nooutline"', next(line for line in text.splitlines() if line.startswith(f"attributes #{group} ")))
        self.assertNotIn("#", other)

    def test_fails_when_no_listed_function_is_defined(self) -> None:
        result, output = self.no_outline(self.assemble("functions", self.IR), "external\nmissing\n")

        self.assertEqual(1, result.returncode)
        self.assertIn("is defined", result.stderr)
        self.assertFalse(output.exists())


@unittest.skipUnless(AVAILABLE, "pinned LLVM with libLLVM is not installed")
class OptSizeTests(LlvmCase):
    IR = (
        "define void @startup_cold() { ret void }\n"
        "define void @startup_shared() { ret void }\n"
        "define void @other() { ret void }\n"
        "declare void @external()\n"
    )

    def opt_size(self, source: pathlib.Path, names: str) -> tuple[subprocess.CompletedProcess, pathlib.Path]:
        functions = self.root / "opt_size_functions.txt"
        functions.write_text(names)
        output = self.root / "optsized.bc"
        result = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "--functions", str(functions),
             "opt-size", str(source), str(output)],
            capture_output=True,
            text=True,
        )
        return result, output

    def test_marks_only_listed_defined_functions_with_optsize_and_not_minsize(self) -> None:
        result, output = self.opt_size(self.assemble("functions", self.IR), "startup_cold\nexternal\nmissing\n")

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(
            {"pass": "opt-size", "listed_functions": 3, "marked_functions": 1},
            json.loads(result.stdout),
        )
        text = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(output), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout
        startup = next(line for line in text.splitlines() if line.startswith("define void @startup_cold"))
        shared = next(line for line in text.splitlines() if line.startswith("define void @startup_shared"))
        other = next(line for line in text.splitlines() if line.startswith("define void @other"))
        group = startup.split("#")[1].split()[0]
        attrs = next(line for line in text.splitlines() if line.startswith(f"attributes #{group} "))
        self.assertIn("optsize", attrs)
        self.assertNotIn("minsize", attrs)
        self.assertNotIn("#", shared)
        self.assertNotIn("#", other)

    def test_optsize_and_nooutline_compose_without_minsize(self) -> None:
        result, optsized = self.opt_size(self.assemble("functions", self.IR), "startup_cold\n")
        self.assertEqual(0, result.returncode, result.stderr)
        no_out_list = self.root / "no_outline_functions.txt"
        no_out_list.write_text("startup_cold\nstartup_shared\n")
        output = self.root / "both.bc"
        result2 = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "--functions", str(no_out_list),
             "no-outline", str(optsized), str(output)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, result2.returncode, result2.stderr)
        text = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(output), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout
        startup = next(line for line in text.splitlines() if line.startswith("define void @startup_cold"))
        shared = next(line for line in text.splitlines() if line.startswith("define void @startup_shared"))
        group_s = startup.split("#")[1].split()[0]
        attrs_s = next(line for line in text.splitlines() if line.startswith(f"attributes #{group_s} "))
        self.assertIn("optsize", attrs_s)
        self.assertIn('"nooutline"', attrs_s)
        self.assertNotIn("minsize", attrs_s)
        group_b = shared.split("#")[1].split()[0]
        attrs_b = next(line for line in text.splitlines() if line.startswith(f"attributes #{group_b} "))
        self.assertIn('"nooutline"', attrs_b)
        self.assertNotIn("optsize", attrs_b)
        self.assertNotIn("minsize", attrs_b)

    def test_fails_when_no_listed_function_is_defined(self) -> None:
        result, output = self.opt_size(self.assemble("functions", self.IR), "external\nmissing\n")

        self.assertEqual(1, result.returncode)
        self.assertIn("is defined", result.stderr)
        self.assertFalse(output.exists())

ZERO_FILL_STATE = (
    "@target = internal global i32 7, align 4\n"
    "@state = internal unnamed_addr global { [8192 x i8], i32, ptr, i64 } "
    "{ [8192 x i8] undef, i32 255, ptr @target, i64 0 }, align 8\n"
)
# Returns 255 + 7 when both restored fields read back.
ZERO_FILL_MAIN = (
    "define i32 @main() {\n"
    "entry:\n"
    "  %slot = alloca i32, align 4\n"
    "  %count_at = getelementptr inbounds i8, ptr @state, i64 8192\n"
    "  %count = load i32, ptr %count_at, align 8\n"
    "  %pointer_at = getelementptr inbounds i8, ptr @state, i64 8200\n"
    "  %pointer = load ptr, ptr %pointer_at, align 8\n"
    "  %value = load i32, ptr %pointer, align 4\n"
    "  %sum = add i32 %count, %value\n"
    "  store i32 %sum, ptr %slot, align 4\n"
    "  %result = load i32, ptr %slot, align 4\n"
    "  ret i32 %result\n"
    "}\n"
)


@unittest.skipUnless(AVAILABLE and (LLVM_BIN / "lli").is_file(), "pinned LLVM 21 with libLLVM and lli is not installed")
class ZeroFillGlobalTests(LlvmCase):
    def text(self, bitcode: pathlib.Path) -> str:
        return subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(bitcode), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout

    def exit_code(self, bitcode: pathlib.Path) -> int:
        # LLVM's interpreter runs the module the same way on any host; JIT
        # compiling its macOS target fails on Linux.
        result = subprocess.run(
            [str(LLVM_BIN / "lli"), "--force-interpreter", str(bitcode)], capture_output=True, text=True
        )
        self.assertEqual("", result.stderr)
        return result.returncode

    def test_mostly_undefined_global_moves_to_zero_fill_and_main_restores_its_bytes(self) -> None:
        source = self.assemble("state", ZERO_FILL_STATE + ZERO_FILL_MAIN)
        result, output = self.run_pass("zero-fill-globals", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"zero_filled_globals": 1', result.stdout)
        self.assertIn('"stored_bytes": 12', result.stdout)

        ir = self.text(output)
        self.assertIn("@state = internal unnamed_addr global { [8192 x i8], i32, ptr, i64 } zeroinitializer", ir)
        self.assertIn("@target = internal global i32 7", ir)
        body = ir[ir.index("define i32 @main()") :]
        # The stores come after the entry allocas and before the first read.
        self.assertLess(body.index("alloca i32"), body.index("store i32 255"))
        self.assertLess(body.index("store i32 255"), body.index("%count = load"))
        self.assertLess(body.index("store ptr @target"), body.index("%count = load"))
        self.assertEqual(262 % 256, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_main_defined_as_an_alias_like_zig_is_followed(self) -> None:
        aliased = ZERO_FILL_MAIN.replace("define i32 @main()", "define internal i32 @main.main()")
        source = self.assemble("aliased", ZERO_FILL_STATE + "@main = alias i32 (), ptr @main.main\n" + aliased)
        result, output = self.run_pass("zero-fill-globals", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"zero_filled_globals": 1', result.stdout)
        body = self.text(output)
        body = body[body.index("define internal i32 @main.main()") :]
        # LLVM's interpreter cannot start at an alias, so the plain-`main`
        # test above is the one that runs both modules.
        self.assertLess(body.index("store i32 255"), body.index("%count = load"))
        self.assertLess(body.index("store ptr @target"), body.index("%count = load"))

    def test_globals_that_must_keep_their_initializer_are_untouched(self) -> None:
        kept = (
            # Too many nonzero bytes to restore.
            "@dense = internal global [1024 x i64] [" + ", ".join(["i64 1"] * 1024) + "], align 8\n"
            # Too small to save a page.
            "@small = internal global { [1024 x i8], i32 } { [1024 x i8] undef, i32 1 }, align 4\n"
            "@constant = internal unnamed_addr constant { [8192 x i8], i32 } { [8192 x i8] undef, i32 1 }, align 4\n"
            "@external = global { [8192 x i8], i32 } { [8192 x i8] undef, i32 1 }, align 4\n"
            "@local = internal thread_local global { [8192 x i8], i32 } { [8192 x i8] undef, i32 1 }, align 4\n"
            '@placed = internal global { [8192 x i8], i32 } { [8192 x i8] undef, i32 1 }, section "__DATA,__fx", align 4\n'
        )
        uses = "".join(
            f"  %{name} = load i32, ptr @{name}, align 4\n"
            for name in ("dense", "small", "constant", "external", "local", "placed")
        )
        main = "define i32 @main() {\nentry:\n" + uses + "  ret i32 0\n}\n"
        result, output = self.run_pass("zero-fill-globals", self.assemble("kept", kept + main))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"zero_filled_globals": 0', result.stdout)
        self.assertNotIn("zeroinitializer", self.text(output))

    def test_a_module_without_main_is_unchanged(self) -> None:
        library = ZERO_FILL_STATE + "define i32 @read() {\n  %v = load i32, ptr @state, align 8\n  ret i32 %v\n}\n"
        result, output = self.run_pass("zero-fill-globals", self.assemble("library", library))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"skipped": "no main"', result.stdout)
        self.assertIn("i32 255", self.text(output))

    def test_store_alignment_respects_global_alignment_and_packed_offsets(self) -> None:
        ir = (
            "@g_packed = internal global <{ i8, i64, [4096 x i8] }> "
            "<{ i8 1, i64 42, [4096 x i8] zeroinitializer }>, align 1\n"
            "@g_packed_a8 = internal global <{ i8, i16, i8, i64, i16, i64, [4096 x i8] }> "
            "<{ i8 3, i16 5, i8 0, i64 11, i16 0, i64 13, [4096 x i8] zeroinitializer }>, align 8\n"
            "@g_underaligned = internal global { [4096 x i8], i64 } "
            "{ [4096 x i8] zeroinitializer, i64 55 }, align 2\n"
            "@g_packed_default = internal global <{ i64, [4096 x i8] }> "
            "<{ i64 17, [4096 x i8] zeroinitializer }>\n"
            "@g_aligned = internal global { [4096 x i8], i64 } "
            "{ [4096 x i8] zeroinitializer, i64 23 }, align 8\n"
            "define i32 @main() {\n"
            "entry:\n"
            "  %a0 = load i8, ptr @g_packed, align 1\n"
            "  %a0_64 = zext i8 %a0 to i64\n"
            "  %a1_p = getelementptr inbounds i8, ptr @g_packed, i64 1\n"
            "  %a1 = load i64, ptr %a1_p, align 1\n"
            "  %b0 = load i8, ptr @g_packed_a8, align 8\n"
            "  %b0_64 = zext i8 %b0 to i64\n"
            "  %b1_p = getelementptr inbounds i8, ptr @g_packed_a8, i64 1\n"
            "  %b1 = load i16, ptr %b1_p, align 1\n"
            "  %b1_64 = zext i16 %b1 to i64\n"
            "  %b2_p = getelementptr inbounds i8, ptr @g_packed_a8, i64 4\n"
            "  %b2 = load i64, ptr %b2_p, align 4\n"
            "  %b3_p = getelementptr inbounds i8, ptr @g_packed_a8, i64 14\n"
            "  %b3 = load i64, ptr %b3_p, align 2\n"
            "  %c_p = getelementptr inbounds i8, ptr @g_underaligned, i64 4096\n"
            "  %c = load i64, ptr %c_p, align 2\n"
            "  %d = load i64, ptr @g_packed_default, align 1\n"
            "  %e_p = getelementptr inbounds i8, ptr @g_aligned, i64 4096\n"
            "  %e = load i64, ptr %e_p, align 8\n"
            "  %s1 = add i64 %a0_64, %a1\n"
            "  %s2 = add i64 %s1, %b0_64\n"
            "  %s3 = add i64 %s2, %b1_64\n"
            "  %s4 = add i64 %s3, %b2\n"
            "  %s5 = add i64 %s4, %b3\n"
            "  %s6 = add i64 %s5, %c\n"
            "  %s7 = add i64 %s6, %d\n"
            "  %s8 = add i64 %s7, %e\n"
            "  %ret = trunc i64 %s8 to i32\n"
            "  ret i32 %ret\n"
            "}\n"
        )
        source = self.assemble("packed_align", ir)
        result, output = self.run_pass("zero-fill-globals", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(5, json.loads(result.stdout)["zero_filled_globals"])
        subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(output)],
            check=True,
        )

        dis = self.text(output)
        body = dis[dis.index("define i32 @main()") :]
        emitted: list[tuple[str, str, int]] = []
        for match in re.finditer(
            r"store\s+(i\d+\s+\d+),\s+ptr\s+([^,]+(?:,\s*[^,]+)*?),\s*align\s+(\d+)",
            body,
        ):
            target = re.search(r"@(\w+)", match.group(2))
            self.assertIsNotNone(target, match.group(0))
            emitted.append((target.group(1), match.group(1), int(match.group(3))))

        self.assertEqual(
            [
                ("g_packed", "i8 1", 1),
                ("g_packed", "i64 42", 1),
                ("g_packed_a8", "i8 3", 1),
                ("g_packed_a8", "i16 5", 1),
                ("g_packed_a8", "i64 11", 4),
                ("g_packed_a8", "i64 13", 2),
                ("g_underaligned", "i64 55", 2),
                ("g_packed_default", "i64 17", 1),
                ("g_aligned", "i64 23", 8),
            ],
            emitted,
        )
        self.assertEqual(170, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))


ERROR_NAMES = (
    '@n1 = internal unnamed_addr constant [4 x i8] c"Foo\\00", align 1\n'
    '@n2 = internal unnamed_addr constant [7 x i8] c"BarBaz\\00", align 1\n'
    '@n3 = internal unnamed_addr constant [2 x i8] c"Q\\00", align 1\n'
    "@__zig_error_name_table = internal unnamed_addr constant [4 x { ptr, i64 }] [{ ptr, i64 } undef, "
    "{ ptr, i64 } { ptr @n1, i64 3 }, { ptr, i64 } { ptr @n2, i64 6 }, { ptr, i64 } { ptr @n3, i64 1 }], align 8\n"
)
# Reads a name the way Zig's `@errorName` does: 16 times its length plus its
# first byte, plus 1000 times the byte after it, which must be the NUL.
ERROR_NAME_SCORE = (
    "define internal i64 @score(i64 %e) {\n"
    "start:\n"
    "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
    "  %name = load ptr, ptr %entry, align 8\n"
    "  %length_at = getelementptr inbounds nuw i8, ptr %entry, i64 8\n"
    "  %length = load i64, ptr %length_at, align 8\n"
    "  %first = load i8, ptr %name, align 1\n"
    "  %end = getelementptr inbounds i8, ptr %name, i64 %length\n"
    "  %sentinel = load i8, ptr %end, align 1\n"
    "  %first64 = zext i8 %first to i64\n"
    "  %sentinel64 = zext i8 %sentinel to i64\n"
    "  %scaled = mul i64 %length, 16\n"
    "  %partial = add i64 %scaled, %first64\n"
    "  %penalty = mul i64 %sentinel64, 1000\n"
    "  %score = add i64 %partial, %penalty\n"
    "  ret i64 %score\n"
    "}\n"
)
# A PHI that merges a table entry with a local slice, as in
# `core.indexer.bounded_read.readWith`.
ERROR_NAME_MERGED = (
    "define internal i64 @merged(i1 %from_table, i64 %e) {\n"
    "start:\n"
    "  %local = alloca { ptr, i64 }, align 8\n"
    "  store ptr @n1, ptr %local, align 8\n"
    "  %local_length = getelementptr inbounds i8, ptr %local, i64 8\n"
    "  store i64 2, ptr %local_length, align 8\n"
    "  br i1 %from_table, label %table, label %join\n"
    "table:\n"
    "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
    "  br label %join\n"
    "join:\n"
    "  %slice = phi ptr [ %entry, %table ], [ %local, %start ]\n"
    "  %name = load ptr, ptr %slice, align 8\n"
    "  %length_at = getelementptr inbounds nuw i8, ptr %slice, i64 8\n"
    "  %length = load i64, ptr %length_at, align 8\n"
    "  %first = load i8, ptr %name, align 1\n"
    "  %first64 = zext i8 %first to i64\n"
    "  %sum = add i64 %length, %first64\n"
    "  ret i64 %sum\n"
    "}\n"
)
# (3*16 + 'F') + (6*16 + 'B') + (1*16 + 'Q') + (6 + 'B') + (2 + 'F') = 521.
ERROR_NAME_MAIN = (
    "define i32 @main() {\n"
    "start:\n"
    "  %a = call i64 @score(i64 1)\n"
    "  %b = call i64 @score(i64 2)\n"
    "  %c = call i64 @score(i64 3)\n"
    "  %d = call i64 @merged(i1 true, i64 2)\n"
    "  %e = call i64 @merged(i1 false, i64 0)\n"
    "  %ab = add i64 %a, %b\n"
    "  %abc = add i64 %ab, %c\n"
    "  %abcd = add i64 %abc, %d\n"
    "  %all = add i64 %abcd, %e\n"
    "  %result = trunc i64 %all to i32\n"
    "  ret i32 %result\n"
    "}\n"
)


# The IR outliner can move a name copy into a function that other callers
# share, as `outlined_ir_func_140` does for `core.indexer.bounded_read.readWith`.
# `@copied` scores a name as `@score` does; `@copied_local` passes a local pair.
ERROR_NAME_COPIED = (
    "define internal void @copy_pair(ptr %from, ptr %to) {\n"
    "start:\n"
    "  %name = load ptr, ptr %from, align 8\n"
    "  %length_at = getelementptr inbounds nuw i8, ptr %from, i64 8\n"
    "  %length = load i64, ptr %length_at, align 8\n"
    "  store ptr %name, ptr %to, align 8\n"
    "  %to_length = getelementptr inbounds nuw i8, ptr %to, i64 8\n"
    "  store i64 %length, ptr %to_length, align 8\n"
    "  ret void\n"
    "}\n"
    "define internal i64 @copied(i64 %e) {\n"
    "start:\n"
    "  %out = alloca { ptr, i64 }, align 8\n"
    "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
    "  call void @copy_pair(ptr %entry, ptr %out)\n"
    "  %name = load ptr, ptr %out, align 8\n"
    "  %length_at = getelementptr inbounds nuw i8, ptr %out, i64 8\n"
    "  %length = load i64, ptr %length_at, align 8\n"
    "  %first = load i8, ptr %name, align 1\n"
    "  %end = getelementptr inbounds i8, ptr %name, i64 %length\n"
    "  %sentinel = load i8, ptr %end, align 1\n"
    "  %first64 = zext i8 %first to i64\n"
    "  %sentinel64 = zext i8 %sentinel to i64\n"
    "  %scaled = mul i64 %length, 16\n"
    "  %partial = add i64 %scaled, %first64\n"
    "  %penalty = mul i64 %sentinel64, 1000\n"
    "  %score = add i64 %partial, %penalty\n"
    "  ret i64 %score\n"
    "}\n"
    "define internal i64 @copied_local() {\n"
    "start:\n"
    "  %local = alloca { ptr, i64 }, align 8\n"
    "  %out = alloca { ptr, i64 }, align 8\n"
    "  store ptr @n2, ptr %local, align 8\n"
    "  %local_length = getelementptr inbounds i8, ptr %local, i64 8\n"
    "  store i64 4, ptr %local_length, align 8\n"
    "  call void @copy_pair(ptr %local, ptr %out)\n"
    "  %length_at = getelementptr inbounds nuw i8, ptr %out, i64 8\n"
    "  %length = load i64, ptr %length_at, align 8\n"
    "  ret i64 %length\n"
    "}\n"
    # (3*16 + 'F') + (1*16 + 'Q') + 4 = 219.
    "define i32 @main() {\n"
    "start:\n"
    "  %a = call i64 @copied(i64 1)\n"
    "  %b = call i64 @copied(i64 3)\n"
    "  %c = call i64 @copied_local()\n"
    "  %ab = add i64 %a, %b\n"
    "  %all = add i64 %ab, %c\n"
    "  %result = trunc i64 %all to i32\n"
    "  ret i32 %result\n"
    "}\n"
)

@unittest.skipUnless(AVAILABLE and (LLVM_BIN / "lli").is_file(), "pinned LLVM 21 with libLLVM and lli is not installed")
class CompactErrorNameTests(LlvmCase):
    def text(self, bitcode: pathlib.Path) -> str:
        return subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(bitcode), "-o", "-"], check=True, capture_output=True, text=True
        ).stdout

    def exit_code(self, bitcode: pathlib.Path) -> int:
        result = subprocess.run(
            [str(LLVM_BIN / "lli"), "--force-interpreter", str(bitcode)], capture_output=True, text=True
        )
        self.assertEqual("", result.stderr)
        return result.returncode

    def test_error_names_read_through_one_function_give_the_same_results(self) -> None:
        source = self.assemble("names", ERROR_NAMES + ERROR_NAME_SCORE + ERROR_NAME_MERGED + ERROR_NAME_MAIN)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_reads": 1', result.stdout)
        self.assertIn('"spilled_reads": 1', result.stdout)
        self.assertIn('"names": 4', result.stdout)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertNotIn("@n2", ir)
        self.assertIn('@pgso.error_names = internal unnamed_addr constant [14 x i8] c"\\00Foo\\00BarBaz\\00Q\\00"', ir)
        self.assertIn("@pgso.error_name_offsets = internal unnamed_addr constant [5 x i16] [i16 0, i16 1, i16 5, i16 12, i16 14]", ir)
        self.assertEqual(2, ir.count("call { ptr, i64 } @pgso.error_name("))
        self.assertEqual(521 % 256, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_an_entry_passed_to_a_function_that_only_reads_it_goes_through_a_slot(self) -> None:
        source = self.assemble("copied", ERROR_NAMES + ERROR_NAME_COPIED)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_reads": 0', result.stdout)
        self.assertIn('"spilled_reads": 1', result.stdout)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertEqual(1, ir.count("call { ptr, i64 } @pgso.error_name("))
        # The shared copy is unchanged, so its other callers are too.
        self.assertIn("%name = load ptr, ptr %from, align 8", ir)
        self.assertEqual(2, ir.count("call void @copy_pair("))
        self.assertEqual(219, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_an_entry_chosen_by_select_goes_through_a_slot_with_guarded_index(self) -> None:
        selected = (
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            "@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 8\n"
            "define internal i64 @choose(i1 %use_alt, i64 %e) {\n"
            "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %entry, i64 8\n"
            "  %alt_len_at = getelementptr inbounds nuw i8, ptr @alt_pair, i64 8\n"
            "  %ptr_src = select i1 %use_alt, ptr @alt_pair, ptr %entry\n"
            "  %len_src = select i1 %use_alt, ptr %alt_len_at, ptr %len_at\n"
            "  %len = load i64, ptr %len_src, align 8\n"
            "  %ptr = load ptr, ptr %ptr_src, align 8\n"
            "  %first = load i8, ptr %ptr, align 1\n"
            "  %ch = zext i8 %first to i64\n"
            "  %sum = add i64 %len, %ch\n"
            "  ret i64 %sum\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i64 @choose(i1 false, i64 2)\n"
            "  ; When %use_alt is true the table entry is not read, even for an out-of-bounds index.\n"
            "  %b = call i64 @choose(i1 true, i64 99999)\n"
            "  %sum = add i64 %a, %b\n"
            "  %res = trunc i64 %sum to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("selected", ERROR_NAMES + selected)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_reads": 0', result.stdout)
        self.assertIn('"spilled_reads": 1', result.stdout)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertEqual(1, ir.count("call { ptr, i64 } @pgso.error_name("))
        self.assertIn("select i1 %use_alt, i64 0, i64 %e", ir)
        # "BarBaz" (len 6, 'B' 66 = 72) + "Alt!" (len 4, 'A' 65 = 69) = 141
        self.assertEqual(141, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_a_length_field_merged_through_a_phi_goes_through_a_slot(self) -> None:
        merged_len = (
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            "@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 8\n"
            "define internal i64 @choose(i32 %which, i64 %e1, i64 %e2) {\n"
            "entry:\n"
            "  switch i32 %which, label %alt [ i32 0, label %arm1 i32 1, label %arm2 ]\n"
            "arm1:\n"
            "  %p1 = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e1\n"
            "  %l1 = getelementptr inbounds nuw i8, ptr %p1, i64 8\n"
            "  br label %join\n"
            "arm2:\n"
            "  %p2 = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e2\n"
            "  %l2 = getelementptr inbounds nuw i8, ptr %p2, i64 8\n"
            "  br label %join\n"
            "alt:\n"
            "  %la = getelementptr inbounds nuw i8, ptr @alt_pair, i64 8\n"
            "  br label %join\n"
            "join:\n"
            "  %ptr_src = phi ptr [ %p1, %arm1 ], [ %p2, %arm2 ], [ @alt_pair, %alt ]\n"
            "  %len_src = phi ptr [ %l1, %arm1 ], [ %l2, %arm2 ], [ %la, %alt ]\n"
            "  %ptr = load ptr, ptr %ptr_src, align 8\n"
            "  %len = load i64, ptr %len_src, align 8\n"
            "  %first = load i8, ptr %ptr, align 1\n"
            "  %ch = zext i8 %first to i64\n"
            "  %sum = add i64 %len, %ch\n"
            "  ret i64 %sum\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i64 @choose(i32 0, i64 1, i64 3)\n"
            "  %b = call i64 @choose(i32 1, i64 1, i64 2)\n"
            "  %c = call i64 @choose(i32 2, i64 1, i64 2)\n"
            "  %ab = add i64 %a, %b\n"
            "  %all = add i64 %ab, %c\n"
            "  %res = trunc i64 %all to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("length_phi", ERROR_NAMES + merged_len)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_reads": 0', result.stdout)
        self.assertIn('"spilled_reads": 2', result.stdout)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertEqual(2, ir.count("call { ptr, i64 } @pgso.error_name("))
        # "Foo" (3 + 70 = 73) + "BarBaz" (6 + 66 = 72) + "Alt!" (4 + 65 = 69) = 214
        self.assertEqual(214, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_a_length_field_passed_to_a_read_only_callee_goes_through_a_slot(self) -> None:
        len_call = (
            "define internal i64 @read_split(ptr %name_slot, ptr %len_slot) {\n"
            "  %ptr = load ptr, ptr %name_slot, align 8\n"
            "  %len = load i64, ptr %len_slot, align 8\n"
            "  %first = load i8, ptr %ptr, align 1\n"
            "  %ch = zext i8 %first to i64\n"
            "  %sum = add i64 %len, %ch\n"
            "  ret i64 %sum\n"
            "}\n"
            "define internal i64 @read_len_only(ptr %len_slot) {\n"
            "  %len = load i64, ptr %len_slot, align 8\n"
            "  ret i64 %len\n"
            "}\n"
            "define i32 @main() {\n"
            "  %e1 = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 2\n"
            "  %l1 = getelementptr inbounds nuw i8, ptr %e1, i64 8\n"
            "  %a = call i64 @read_split(ptr %e1, ptr %l1)\n"
            "  %e2 = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 1\n"
            "  %l2 = getelementptr inbounds nuw i8, ptr %e2, i64 8\n"
            "  %b = call i64 @read_len_only(ptr %l2)\n"
            "  %sum = add i64 %a, %b\n"
            "  %res = trunc i64 %sum to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("length_call", ERROR_NAMES + len_call)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"rewritten_reads": 0', result.stdout)
        self.assertIn('"spilled_reads": 2', result.stdout)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertEqual(2, ir.count("call { ptr, i64 } @pgso.error_name("))
        # "BarBaz" (6 + 66 = 72) + len("Foo") (3) = 75
        self.assertEqual(75, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_constant_gep_phi_from_ipsccp_is_compacted(self) -> None:
        source = self.assemble(
            "const_gep_phi",
            ERROR_NAMES
            + """
            define i32 @pick(i1 %is_const, i64 %e) {
            entry:
              br i1 %is_const, label %const_arm, label %dyn_arm
            const_arm:
              br label %join
            dyn_arm:
              %dyn = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e
              %dyn_len_at = getelementptr inbounds nuw i8, ptr %dyn, i64 8
              br label %join
            join:
              %name_at = phi ptr [ getelementptr inbounds nuw (i8, ptr @__zig_error_name_table, i64 32), %const_arm ], [ %dyn, %dyn_arm ]
              %len_at = phi ptr [ getelementptr inbounds nuw (i8, ptr @__zig_error_name_table, i64 40), %const_arm ], [ %dyn_len_at, %dyn_arm ]
              %name = load ptr, ptr %name_at, align 8
              %len = load i64, ptr %len_at, align 8
              %ch = load i8, ptr %name, align 1
              %ch32 = zext i8 %ch to i32
              %len32 = trunc i64 %len to i32
              %sum = add i32 %ch32, %len32
              ret i32 %sum
            }

            define i32 @main() {
              %a = call i32 @pick(i1 true, i64 0)
              %b = call i32 @pick(i1 false, i64 1)
              %sum = add i32 %a, %b
              ret i32 %sum
            }
            """,
        )
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(2, summary["spilled_reads"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        # const arm index 2 -> "BarBaz" ('B'=66 + len 6 = 72); dyn arm index 1 -> "Foo" ('F'=70 + len 3 = 73) => 145
        self.assertEqual(145, self.exit_code(source))
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_unrecognized_uses_leave_the_table_in_place(self) -> None:
        cases = {
            "escaping": (
                "declare void @keep(ptr)\n"
                "define void @use(i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  call void @keep(ptr %entry)\n"
                "  ret void\n}\n",
                "error name entry used other than by reading it",
            ),
            "length_phi_escaping": (
                "declare void @keep(ptr)\n"
                "define void @use(i1 %c, ptr %other, i64 %e) {\n"
                "entry:\n"
                "  br i1 %c, label %t, label %f\n"
                "t:\n"
                "  %gep = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %gep, i64 8\n"
                "  br label %join\n"
                "f:\n"
                "  br label %join\n"
                "join:\n"
                "  %p = phi ptr [ %len_at, %t ], [ %other, %f ]\n"
                "  call void @keep(ptr %p)\n"
                "  ret void\n}\n",
                "error name length used other than by a load",
            ),
            "length_call_escaping": (
                "@kept = internal global ptr null\n"
                "define internal void @remember(ptr %p) {\n"
                "  store ptr %p, ptr @kept, align 8\n"
                "  ret void\n}\n"
                "define void @use(i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %entry, i64 8\n"
                "  call void @remember(ptr %len_at)\n"
                "  ret void\n}\n",
                "error name length used other than by a load",
            ),
            "length_phi_wrong_width": (
                "define i32 @use(i1 %c, ptr %other, i64 %e) {\n"
                "entry:\n"
                "  br i1 %c, label %t, label %f\n"
                "t:\n"
                "  %gep = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %gep, i64 8\n"
                "  br label %join\n"
                "f:\n"
                "  br label %join\n"
                "join:\n"
                "  %p = phi ptr [ %len_at, %t ], [ %other, %f ]\n"
                "  %v = load i32, ptr %p, align 4\n"
                "  ret i32 %v\n}\n",
                "error name length used other than by a load",
            ),
            "loop_carried_entry_phi": (
                "@fb_name = private constant [2 x i8] c\"X\\00\"\n"
                "@fb_entry = private constant { ptr, i64 } { ptr @fb_name, i64 1 }\n"
                "define i64 @use() {\n"
                "entry:\n"
                "  br label %loop\n"
                "loop:\n"
                "  %i = phi i64 [ 0, %entry ], [ %next, %loop ]\n"
                "  %saved = phi ptr [ @fb_entry, %entry ], [ %gep, %loop ]\n"
                "  %gep = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %i\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %saved, i64 8\n"
                "  %len = load i64, ptr %len_at, align 8\n"
                "  %next = add i64 %i, 1\n"
                "  %done = icmp eq i64 %next, 3\n"
                "  br i1 %done, label %exit, label %loop\n"
                "exit:\n"
                "  ret i64 %len\n}\n",
                "error name entry used other than by reading it",
            ),
            "loop_carried_length_phi": (
                "@fb_len = private constant i64 1\n"
                "define i64 @use() {\n"
                "entry:\n"
                "  br label %loop\n"
                "loop:\n"
                "  %i = phi i64 [ 0, %entry ], [ %next, %loop ]\n"
                "  %saved = phi ptr [ @fb_len, %entry ], [ %len_at, %loop ]\n"
                "  %gep = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %i\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %gep, i64 8\n"
                "  %len = load i64, ptr %saved, align 8\n"
                "  %next = add i64 %i, 1\n"
                "  %done = icmp eq i64 %next, 3\n"
                "  br i1 %done, label %exit, label %loop\n"
                "exit:\n"
                "  ret i64 %len\n}\n",
                "error name length used other than by a load",
            ),
            "select_escaping": (
                "declare void @keep(ptr)\n"
                "define void @use(i1 %c, ptr %other, i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %sel = select i1 %c, ptr %other, ptr %entry\n"
                "  call void @keep(ptr %sel)\n"
                "  ret void\n}\n",
                "error name entry used other than by reading it",
            ),
            "select_mismatched_cond": (
                "define i64 @use(i1 %c1, i1 %c2, ptr %other, ptr %other_len, i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %entry, i64 8\n"
                "  %p = select i1 %c1, ptr %other, ptr %entry\n"
                "  %l = select i1 %c2, ptr %other_len, ptr %len_at\n"
                "  %v1 = load ptr, ptr %p, align 8\n"
                "  %v2 = load i64, ptr %l, align 8\n"
                "  ret i64 %v2\n}\n",
                "error name entry used other than by reading it",
            ),
            "kept": (
                "@kept = internal global ptr null\n"
                "define internal void @remember(ptr %p) {\n"
                "  store ptr %p, ptr @kept, align 8\n"
                "  ret void\n}\n"
                "define void @use(i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  call void @remember(ptr %entry)\n"
                "  ret void\n}\n",
                "error name entry used other than by reading it",
            ),
            "offset": (
                "define i32 @use(i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %half = getelementptr inbounds nuw i8, ptr %entry, i64 4\n"
                "  %v = load i32, ptr %half, align 4\n"
                "  ret i32 %v\n}\n",
                "error name entry read at an unexpected offset",
            ),
            "stored": (
                "define void @use(ptr %slot) {\n"
                "  store ptr @__zig_error_name_table, ptr %slot, align 8\n"
                "  ret void\n}\n",
                "error name table used other than by indexing it",
            ),
            "const_gep": (
                "define ptr @use() {\n"
                "  %name = load ptr, ptr getelementptr inbounds (i8, ptr @__zig_error_name_table, i64 4), align 8\n"
                "  ret ptr %name\n}\n",
                "error name table used other than by indexing it",
            ),
            "const_gep_global": (
                "@escaped = internal constant ptr getelementptr inbounds (i8, ptr @__zig_error_name_table, i64 16)\n"
                "define ptr @use() {\n"
                "  %p = load ptr, ptr @escaped, align 8\n"
                "  ret ptr %p\n}\n",
                "error name table used other than by indexing it",
            ),
            "narrow": (
                "define ptr @use(i32 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i32 %e\n"
                "  %name = load ptr, ptr %entry, align 8\n"
                "  ret ptr %name\n}\n",
                "unexpected error name index",
            ),
        }
        for name, (use, reason) in cases.items():
            with self.subTest(name):
                result, output = self.run_pass("compact-error-names", self.assemble(name, ERROR_NAMES + use))
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertEqual(reason, summary.get("skipped"))
                if name == "stored":
                    self.assertEqual("use", summary.get("function"))
                    self.assertEqual("store", summary.get("user_kind"))
                elif name == "const_gep":
                    self.assertEqual("use", summary.get("function"))
                    self.assertEqual("constant_expr(gep)", summary.get("user_kind"))
                elif name == "const_gep_global":
                    self.assertEqual("constant_expr(gep)", summary.get("user_kind"))
                ir = self.text(output)
                self.assertIn("@__zig_error_name_table = internal", ir)
                self.assertNotIn("pgso.error_name", ir)

    def test_spilled_slot_preserves_align_16_for_x86_64_select_and_phi(self) -> None:
        source_ll = (
            'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
            'target triple = "x86_64-unknown-linux-gnu"\n'
            '@n1 = private unnamed_addr constant [4 x i8] c"Foo\\00", align 1\n'
            '@n2 = private unnamed_addr constant [7 x i8] c"BarBaz\\00", align 1\n'
            '@__zig_error_name_table = internal constant [3 x { ptr, i64 }] [\n'
            '  { ptr, i64 } undef,\n'
            '  { ptr, i64 } { ptr @n1, i64 3 },\n'
            '  { ptr, i64 } { ptr @n2, i64 6 }\n'
            '], align 16\n'
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            '@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 16\n'
            'define void @use_buf(ptr %p) noinline {\n'
            '  store volatile i64 1, ptr %p, align 8\n'
            '  ret void\n'
            '}\n'
            'define void @choose_select(i1 %c, i64 %e, ptr align 16 %out) noinline {\n'
            '  %pad = alloca i64, align 8\n'
            '  call void @use_buf(ptr %pad)\n'
            '  %ent = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n'
            '  %sel = select i1 %c, ptr @alt_pair, ptr %ent\n'
            '  %p = load ptr, ptr %sel, align 16\n'
            '  %la = getelementptr inbounds nuw i8, ptr %sel, i64 8\n'
            '  %l = load i64, ptr %la, align 8\n'
            '  store ptr %p, ptr %out, align 16\n'
            '  %out8 = getelementptr inbounds nuw i8, ptr %out, i64 8\n'
            '  store i64 %l, ptr %out8, align 8\n'
            '  ret void\n'
            '}\n'
            'define void @choose_phi(i1 %c, i64 %e, ptr align 16 %out) noinline {\n'
            'entry:\n'
            '  %pad = alloca i64, align 8\n'
            '  call void @use_buf(ptr %pad)\n'
            '  br i1 %c, label %t, label %f\n'
            't:\n'
            '  br label %join\n'
            'f:\n'
            '  %ent = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n'
            '  br label %join\n'
            'join:\n'
            '  %sel = phi ptr [ @alt_pair, %t ], [ %ent, %f ]\n'
            '  %p = load ptr, ptr %sel, align 16\n'
            '  %la = getelementptr inbounds nuw i8, ptr %sel, i64 8\n'
            '  %l = load i64, ptr %la, align 8\n'
            '  store ptr %p, ptr %out, align 16\n'
            '  %out8 = getelementptr inbounds nuw i8, ptr %out, i64 8\n'
            '  store i64 %l, ptr %out8, align 8\n'
            '  ret void\n'
            '}\n'
            'define i32 @main() {\n'
            '  %out1 = alloca { ptr, i64 }, align 16\n'
            '  %out2 = alloca { ptr, i64 }, align 16\n'
            '  call void @choose_select(i1 false, i64 1, ptr align 16 %out1)\n'
            '  call void @choose_phi(i1 false, i64 2, ptr align 16 %out2)\n'
            '  %l1p = getelementptr inbounds nuw i8, ptr %out1, i64 8\n'
            '  %l2p = getelementptr inbounds nuw i8, ptr %out2, i64 8\n'
            '  %l1 = load i64, ptr %l1p, align 8\n'
            '  %l2 = load i64, ptr %l2p, align 8\n'
            '  %sum = add i64 %l1, %l2\n'
            '  %ok = icmp eq i64 %sum, 9\n'
            '  %rc = select i1 %ok, i32 0, i32 1\n'
            '  ret i32 %rc\n'
            '}\n'
        )
        ll_path = self.root / "align16_x64.ll"
        bc_path = self.root / "align16_x64.bc"
        ll_path.write_text(source_ll, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(bc_path)], check=True)
        result, output = self.run_pass("compact-error-names", bc_path)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(2, summary["spilled_reads"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertEqual(4, ir.count("alloca { ptr, i64 }, align 16"), ir)
        self.assertNotIn("alloca { ptr, i64 }, align 8", ir)
        self.assertEqual(0, self.exit_code(bc_path))
        self.assertEqual(0, self.exit_code(output))
        asm_path = self.root / "align16_x64.s"
        subprocess.run(
            [str(LLVM_BIN / "llc"), "-O=2", "-filetype=asm", str(output), "-o", str(asm_path)],
            check=True,
        )
        asm = asm_path.read_text(encoding="utf-8")
        # Both spill slots must be 16-byte aligned in x86_64 codegen, never placed at 8(%rsp).
        self.assertNotIn("leaq\t8(%rsp),", asm)

    def test_catchswitch_phi_predecessor_skips_safely_and_verifies(self) -> None:
        source = self.assemble(
            "catchswitch_phi",
            ERROR_NAMES
            + """
            declare void @may_throw()
            declare i32 @__CxxFrameHandler3(...)
            define ptr @f() personality ptr @__CxxFrameHandler3 {
            entry:
              invoke void @may_throw() to label %ok unwind label %cs
            ok:
              ret ptr null
            cs:
              %switch = catchswitch within none [label %handler] unwind to caller
            handler:
              %p = phi ptr [ getelementptr inbounds (i8, ptr @__zig_error_name_table, i64 16), %cs ]
              %cp = catchpad within %switch [ptr null, i32 0, ptr null]
              %name = load ptr, ptr %p, align 8
              catchret from %cp to label %done
            done:
              ret ptr %name
            }
            """,
        )
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual("error name table used other than by indexing it", summary.get("skipped"))
        self.assertEqual("f", summary.get("function"))
        self.assertEqual("constant_expr(gep)", summary.get("user_kind"))
        cleaned = self.cleaned_ir(output)
        self.assertIn("@__zig_error_name_table = internal", cleaned)
        self.assertNotIn("pgso.error_name", cleaned)

    def test_spilled_slot_preserves_align_32_through_phi_and_gep_calls(self) -> None:
        source_ll = (
            'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
            'target triple = "x86_64-unknown-linux-gnu"\n'
            '@n1 = private unnamed_addr constant [4 x i8] c"Foo\\00", align 1\n'
            '@n2 = private unnamed_addr constant [7 x i8] c"BarBaz\\00", align 1\n'
            '@__zig_error_name_table = internal constant [3 x { ptr, i64 }] [\n'
            '  { ptr, i64 } undef,\n'
            '  { ptr, i64 } { ptr @n1, i64 3 },\n'
            '  { ptr, i64 } { ptr @n2, i64 6 }\n'
            '], align 16\n'
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            '@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 32\n'
            'define internal i64 @read_align32(ptr %p) noinline {\n'
            '  %ptr = load ptr, ptr %p, align 32\n'
            '  %lp = getelementptr inbounds nuw i8, ptr %p, i64 8\n'
            '  %len = load i64, ptr %lp, align 8\n'
            '  %first = load i8, ptr %ptr, align 1\n'
            '  %f64 = zext i8 %first to i64\n'
            '  %sum = add i64 %len, %f64\n'
            '  ret i64 %sum\n'
            '}\n'
            'define i64 @via_phi_call(i1 %c, i64 %e) noinline {\n'
            'entry:\n'
            '  br i1 %c, label %t, label %f\n'
            't:\n'
            '  br label %join\n'
            'f:\n'
            '  %ent = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n'
            '  br label %join\n'
            'join:\n'
            '  %p = phi ptr [ @alt_pair, %t ], [ %ent, %f ]\n'
            '  %r = call i64 @read_align32(ptr %p)\n'
            '  ret i64 %r\n'
            '}\n'
            'define i64 @via_gep_call(i64 %e) noinline {\n'
            '  %ent = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n'
            '  %r = call i64 @read_align32(ptr %ent)\n'
            '  ret i64 %r\n'
            '}\n'
            'define i32 @main() {\n'
            '  %a = call i64 @via_phi_call(i1 false, i64 1)\n'
            '  %b = call i64 @via_gep_call(i64 2)\n'
            '  %sum = add i64 %a, %b\n'
            '  %ok = icmp eq i64 %sum, 145\n'
            '  %rc = select i1 %ok, i32 0, i32 1\n'
            '  ret i32 %rc\n'
            '}\n'
        )
        ll_path = self.root / "align32_calls.ll"
        bc_path = self.root / "align32_calls.bc"
        ll_path.write_text(source_ll, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(bc_path)], check=True)
        result, output = self.run_pass("compact-error-names", bc_path)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(2, json.loads(result.stdout)["spilled_reads"])
        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertEqual(2, ir.count("alloca { ptr, i64 }, align 32"), ir)
        self.assertEqual(2, sum(1 for line in ir.splitlines() if "store ptr " in line and ", align 32" in line), ir)
        self.assertEqual(0, self.exit_code(bc_path))
        self.assertEqual(0, self.exit_code(output))

    def test_direct_catchpad_and_cleanuppad_constant_geps_skip_safely_and_verify(self) -> None:
        cases = {
            "direct_catchpad": (
                "declare void @may_throw()\n"
                "declare i32 @__CxxFrameHandler3(...)\n"
                "define void @f() personality ptr @__CxxFrameHandler3 {\n"
                "entry:\n"
                "  invoke void @may_throw() to label %ok unwind label %cs\n"
                "ok:\n"
                "  ret void\n"
                "cs:\n"
                "  %switch = catchswitch within none [label %handler] unwind to caller\n"
                "handler:\n"
                "  %cp = catchpad within %switch [ptr getelementptr inbounds (i8, ptr @__zig_error_name_table, i64 16), i32 0, ptr null]\n"
                "  catchret from %cp to label %ok\n"
                "}\n"
            ),
            "direct_cleanuppad": (
                "declare void @may_throw()\n"
                "declare i32 @__CxxFrameHandler3(...)\n"
                "define void @f() personality ptr @__CxxFrameHandler3 {\n"
                "entry:\n"
                "  invoke void @may_throw() to label %ok unwind label %clean\n"
                "ok:\n"
                "  ret void\n"
                "clean:\n"
                "  %cp = cleanuppad within none [ptr getelementptr inbounds (i8, ptr @__zig_error_name_table, i64 16)]\n"
                "  cleanupret from %cp unwind to caller\n"
                "}\n"
            ),
        }
        for name, body in cases.items():
            with self.subTest(name):
                source = self.assemble(name, ERROR_NAMES + body)
                result, output = self.run_pass("compact-error-names", source)
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertEqual("error name table used other than by indexing it", summary.get("skipped"))
                self.assertEqual("f", summary.get("function"))
                self.assertEqual("constant_expr(gep)", summary.get("user_kind"))
                cleaned = self.cleaned_ir(output)
                self.assertIn("@__zig_error_name_table = internal", cleaned)
                self.assertNotIn("pgso.error_name", cleaned)

    def test_a_module_without_an_error_table_is_unchanged(self) -> None:
        result, output = self.run_pass("compact-error-names", self.assemble("plain", "define i32 @main() {\n  ret i32 0\n}\n"))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn('"skipped": "no error name table"', result.stdout)
        self.assertNotIn("pgso.error_name", self.text(output))

    def test_spilled_tail_calls_clear_tail_and_preserve_notail(self) -> None:
        body = (
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            "@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 8\n"
            "define internal i64 @read_entry(ptr %p) noinline {\n"
            "  %name = load ptr, ptr %p, align 8\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %p, i64 8\n"
            "  %len = load i64, ptr %len_at, align 8\n"
            "  %first = load i8, ptr %name, align 1\n"
            "  %ch = zext i8 %first to i64\n"
            "  %sum = add i64 %len, %ch\n"
            "  ret i64 %sum\n"
            "}\n"
            "define internal i64 @read_len(ptr %p) noinline {\n"
            "  %len = load i64, ptr %p, align 8\n"
            "  ret i64 %len\n"
            "}\n"
            "define i64 @direct_entry_tail(i64 %e) noinline {\n"
            "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %r = tail call i64 @read_entry(ptr %entry)\n"
            "  ret i64 %r\n"
            "}\n"
            "define i64 @direct_len_tail(i64 %e) noinline {\n"
            "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %entry, i64 8\n"
            "  %r = tail call i64 @read_len(ptr %len_at)\n"
            "  ret i64 %r\n"
            "}\n"
            "define i64 @phi_entry_tail(i1 %use_alt, i64 %e) noinline {\n"
            "entry:\n"
            "  br i1 %use_alt, label %alt, label %err\n"
            "err:\n"
            "  %p = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  br label %join\n"
            "alt:\n"
            "  br label %join\n"
            "join:\n"
            "  %merged = phi ptr [ %p, %err ], [ @alt_pair, %alt ]\n"
            "  %r = tail call i64 @read_entry(ptr %merged)\n"
            "  ret i64 %r\n"
            "}\n"
            "define i64 @phi_len_tail(i1 %use_alt, i64 %e) noinline {\n"
            "entry:\n"
            "  br i1 %use_alt, label %alt, label %err\n"
            "err:\n"
            "  %p = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  br label %join\n"
            "alt:\n"
            "  br label %join\n"
            "join:\n"
            "  %merged = phi ptr [ %p, %err ], [ @alt_pair, %alt ]\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %merged, i64 8\n"
            "  %r = tail call i64 @read_len(ptr %len_at)\n"
            "  ret i64 %r\n"
            "}\n"
            "define i64 @direct_entry_notail(i64 %e) noinline {\n"
            "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %r = notail call i64 @read_entry(ptr %entry)\n"
            "  ret i64 %r\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i64 @direct_entry_tail(i64 1)\n"
            "  %b = call i64 @direct_len_tail(i64 2)\n"
            "  %c = call i64 @phi_entry_tail(i1 false, i64 2)\n"
            "  %d = call i64 @phi_len_tail(i1 false, i64 1)\n"
            "  %f = call i64 @direct_entry_notail(i64 3)\n"
            "  %s1 = add i64 %a, %b\n"
            "  %s2 = add i64 %s1, %c\n"
            "  %s3 = add i64 %s2, %d\n"
            "  %s4 = add i64 %s3, %f\n"
            "  %res = trunc i64 %s4 to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("tail_calls", ERROR_NAMES + body)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        self.assertNotRegex(ir, r"(?<!no)tail call i64 @read_(?:entry|len)\(")
        self.assertIn("notail call i64 @read_entry(", ir)
        self.assertEqual(self.exit_code(source), self.exit_code(output))

        for triple, jump_pattern, call_pattern in (
            ("aarch64-unknown-linux-gnu", r"\bb\s+read_(?:entry|len)\b", r"\bbl\s+read_(?:entry|len)\b"),
            ("x86_64-unknown-linux-gnu", r"\bjmp\s+read_(?:entry|len)\b", r"\bcallq\s+read_(?:entry|len)\b"),
        ):
            with self.subTest(triple):
                asm = subprocess.check_output(
                    [str(LLVM_BIN / "llc"), f"-mtriple={triple}", "-O=2", str(output), "-o", "-"],
                    text=True,
                )
                self.assertNotRegex(asm, jump_pattern)
                self.assertRegex(asm, call_pattern)

    def test_musttail_calls_taking_error_name_entry_skip_compaction(self) -> None:
        helpers = (
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            "@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 8\n"
            "define internal i64 @read_entry(ptr %p, i64 %e) noinline {\n"
            "  %name = load ptr, ptr %p, align 8\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %p, i64 8\n"
            "  %len = load i64, ptr %len_at, align 8\n"
            "  %first = load i8, ptr %name, align 1\n"
            "  %ch = zext i8 %first to i64\n"
            "  %sum = add i64 %len, %ch\n"
            "  ret i64 %sum\n"
            "}\n"
            "define internal i64 @read_len(ptr %p, i64 %e) noinline {\n"
            "  %len = load i64, ptr %p, align 8\n"
            "  ret i64 %len\n"
            "}\n"
        )
        cases = {
            "direct_entry": (
                "define internal i64 @use(ptr %unused, i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %r = musttail call i64 @read_entry(ptr %entry, i64 %e)\n"
                "  ret i64 %r\n"
                "}\n"
            ),
            "direct_length": (
                "define internal i64 @use(ptr %unused, i64 %e) {\n"
                "  %entry = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %entry, i64 8\n"
                "  %r = musttail call i64 @read_len(ptr %len_at, i64 %e)\n"
                "  ret i64 %r\n"
                "}\n"
            ),
            "phi_entry": (
                "define internal i64 @use(ptr %unused, i64 %e) {\n"
                "entry:\n"
                "  %use_alt = icmp eq i64 %e, 0\n"
                "  br i1 %use_alt, label %alt, label %err\n"
                "err:\n"
                "  %p = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  br label %join\n"
                "alt:\n"
                "  br label %join\n"
                "join:\n"
                "  %merged = phi ptr [ %p, %err ], [ @alt_pair, %alt ]\n"
                "  %r = musttail call i64 @read_entry(ptr %merged, i64 %e)\n"
                "  ret i64 %r\n"
                "}\n"
            ),
            "phi_length": (
                "define internal i64 @use(ptr %unused, i64 %e) {\n"
                "entry:\n"
                "  %use_alt = icmp eq i64 %e, 0\n"
                "  br i1 %use_alt, label %alt, label %err\n"
                "err:\n"
                "  %p = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                "  br label %join\n"
                "alt:\n"
                "  br label %join\n"
                "join:\n"
                "  %merged = phi ptr [ %p, %err ], [ @alt_pair, %alt ]\n"
                "  %len_at = getelementptr inbounds nuw i8, ptr %merged, i64 8\n"
                "  %r = musttail call i64 @read_len(ptr %len_at, i64 %e)\n"
                "  ret i64 %r\n"
                "}\n"
            ),
        }
        for name, body in cases.items():
            with self.subTest(name):
                source = self.assemble(f"musttail_{name}", ERROR_NAMES + helpers + body)
                subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(source)], check=True)
                result, output = self.run_pass("compact-error-names", source)
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertIn("skipped", summary)
                ir = self.text(output)
                self.assertIn("@__zig_error_name_table = internal", ir)
                self.assertNotIn("pgso.error_name", ir)

    def test_hoisted_gep_before_guard_branch_places_call_at_load_and_does_not_speculate(self) -> None:
        decls = []
        entries = ["{ ptr, i64 } undef"]
        for i in range(1, 25):
            text = f"SessionStoreUnavailableError_{i:02d}"
            decls.append(f'@e{i} = internal unnamed_addr constant [{len(text) + 1} x i8] c"{text}\\00", align 1\n')
            entries.append(f"{{ ptr, i64 }} {{ ptr @e{i}, i64 {len(text)} }}")
        hoisted = (
            "@inflate_calls = internal global i64 0, align 8\n"
            "@alt_text = private unnamed_addr constant [5 x i8] c\"Alt!\\00\", align 1\n"
            "@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 8\n"
            "define void @__pgso_inflate_once(ptr %state, ptr %dst, i64 %dst_len, ptr %src, i64 %src_len) {\n"
            "  %n = load i64, ptr @inflate_calls, align 8\n"
            "  %n1 = add i64 %n, 1\n"
            "  store i64 %n1, ptr @inflate_calls, align 8\n"
            "  store atomic i8 2, ptr %state release, align 1\n"
            "  ret void\n"
            "}\n"
            + "".join(decls)
            + f"@__zig_error_name_table = internal unnamed_addr constant [25 x {{ ptr, i64 }}] [{', '.join(entries)}], align 8\n"
            + "define internal i64 @read_entry(ptr %p) {\n"
            "  %lp = getelementptr inbounds nuw i8, ptr %p, i64 8\n"
            "  %len = load i64, ptr %lp, align 8\n"
            "  ret i64 %len\n"
            "}\n"
            "define internal i64 @guarded_load(i1 %is_err, i64 %e) {\n"
            "entry:\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            "  br i1 %is_err, label %err, label %ok\n"
            "err:\n"
            "  %name = load ptr, ptr %slot, align 8\n"
            "  %len = load i64, ptr %len_at, align 8\n"
            "  %ok_ptr = icmp ne ptr %name, null\n"
            "  %bump = zext i1 %ok_ptr to i64\n"
            "  %sum = add i64 %len, %bump\n"
            "  ret i64 %sum\n"
            "ok:\n"
            "  ret i64 11\n"
            "}\n"
            "define internal i64 @guarded_call(i1 %is_err, i64 %e) {\n"
            "entry:\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  br i1 %is_err, label %err, label %ok\n"
            "err:\n"
            "  %name = load ptr, ptr %slot, align 8\n"
            "  %ok_ptr = icmp ne ptr %name, null\n"
            "  %bump = zext i1 %ok_ptr to i64\n"
            "  %len = call i64 @read_entry(ptr %slot)\n"
            "  %sum = add i64 %len, %bump\n"
            "  ret i64 %sum\n"
            "ok:\n"
            "  ret i64 13\n"
            "}\n"
            "define internal i64 @guarded_phi(i1 %is_err, i64 %e) {\n"
            "entry:\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  br i1 %is_err, label %err, label %ok\n"
            "err:\n"
            "  br label %join\n"
            "ok:\n"
            "  br label %join\n"
            "join:\n"
            "  %merged = phi ptr [ %slot, %err ], [ @alt_pair, %ok ]\n"
            "  %lp = getelementptr inbounds nuw i8, ptr %merged, i64 8\n"
            "  %len = load i64, ptr %lp, align 8\n"
            "  ret i64 %len\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i64 @guarded_load(i1 false, i64 1000000000)\n"
            "  %b = call i64 @guarded_call(i1 false, i64 -1)\n"
            "  %c = call i64 @guarded_phi(i1 false, i64 1000000000)\n"
            "  %inflated = load i64, ptr @inflate_calls, align 8\n"
            "  %d = call i64 @guarded_load(i1 true, i64 2)\n"
            "  %e = call i64 @guarded_call(i1 true, i64 1)\n"
            "  %f = call i64 @guarded_phi(i1 true, i64 3)\n"
            "  %s1 = add i64 %a, %b\n"
            "  %s2 = add i64 %s1, %c\n"
            "  %s3 = add i64 %s2, %d\n"
            "  %s4 = add i64 %s3, %e\n"
            "  %s5 = add i64 %s4, %f\n"
            "  %penalty = mul i64 %inflated, 100\n"
            "  %total = add i64 %s5, %penalty\n"
            "  %res = trunc i64 %total to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("hoisted_guard", hoisted)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)

        ir = self.cleaned_ir(output)
        self.assertNotIn("@__zig_error_name_table", ir)
        for fn_name in ("guarded_load", "guarded_call", "guarded_phi"):
            body = ir.split(f"define internal i64 @{fn_name}(", 1)[1].split("\n}\n", 1)[0]
            entry_part = body.split("br i1 %is_err", 1)[0]
            self.assertNotIn(
                "@pgso.error_name(",
                entry_part,
                f"{fn_name} entry block must not speculatively call @pgso.error_name before guard branch:\n{body}",
            )
            err_part = body.split("\nerr:", 1)[1].split("\nok:", 1)[0]
            self.assertIn("@pgso.error_name(", err_part)
        # 11 + 13 + 4 + (31 + 1) + (31 + 1) + 31 = 123, with 0 premature inflate calls.
        self.assertEqual(123, self.exit_code(source))
        self.assertEqual(123, self.exit_code(output))

    def test_error_name_helper_clamps_out_of_bounds_indices(self) -> None:
        # A hoisted GEP whose PHI arrives from a conditional predecessor keeps
        # the call before the branch; @pgso.error_name must clamp OOB indices
        # to entry 0 rather than reading pgso.error_name_offsets OOB.
        cond_phi = (
            '@alt_text = private unnamed_addr constant [5 x i8] c"Alt!\\00", align 1\n'
            "@alt_pair = internal constant { ptr, i64 } { ptr @alt_text, i64 4 }, align 8\n"
            "define internal i64 @cond_edge(i1 %take_err, i64 %e) {\n"
            "entry:\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  br i1 %take_err, label %join, label %alt\n"
            "alt:\n"
            "  br label %join\n"
            "join:\n"
            "  %merged = phi ptr [ %slot, %entry ], [ @alt_pair, %alt ]\n"
            "  %lp = getelementptr inbounds nuw i8, ptr %merged, i64 8\n"
            "  %len = load i64, ptr %lp, align 8\n"
            "  ret i64 %len\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i64 @cond_edge(i1 false, i64 4)\n"
            "  %b = call i64 @cond_edge(i1 false, i64 1000000000)\n"
            "  %c = call i64 @cond_edge(i1 false, i64 -1)\n"
            "  %d = call i64 @cond_edge(i1 true, i64 2)\n"
            "  %s1 = add i64 %a, %b\n"
            "  %s2 = add i64 %s1, %c\n"
            "  %s3 = add i64 %s2, %d\n"
            "  %res = trunc i64 %s3 to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("clamp_oob", ERROR_NAMES + cond_phi)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)

        ir = self.cleaned_ir(output)
        helper = ir.split("define internal { ptr, i64 } @pgso.error_name(", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("icmp ult i64 %0, 4", helper)
        self.assertIn("select i1", helper)
        # 4 + 4 + 4 + 6 = 18.
        self.assertEqual(18, self.exit_code(source))
        self.assertEqual(18, self.exit_code(output))

    def test_hoisted_gep_with_loads_in_separate_blocks_and_dead_gep(self) -> None:
        split_loads = (
            "define internal i64 @split(i1 %want_name, i1 %is_err, i64 %e) {\n"
            "entry:\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %len_at = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            "  %dead = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 999999999\n"
            "  br i1 %is_err, label %pick, label %ok\n"
            "pick:\n"
            "  br i1 %want_name, label %read_name, label %read_len\n"
            "read_name:\n"
            "  %ptr = load ptr, ptr %slot, align 8\n"
            "  %ch = load i8, ptr %ptr, align 1\n"
            "  %v = zext i8 %ch to i64\n"
            "  ret i64 %v\n"
            "read_len:\n"
            "  %len = load i64, ptr %len_at, align 8\n"
            "  ret i64 %len\n"
            "ok:\n"
            "  ret i64 5\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i64 @split(i1 true, i1 false, i64 1000000000)\n"
            "  %b = call i64 @split(i1 true, i1 true, i64 1)\n"
            "  %c = call i64 @split(i1 false, i1 true, i64 2)\n"
            "  %s1 = add i64 %a, %b\n"
            "  %s2 = add i64 %s1, %c\n"
            "  %res = trunc i64 %s2 to i32\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("split_loads", ERROR_NAMES + split_loads)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)

        ir = self.cleaned_ir(output)
        body = ir.split("define internal i64 @split(", 1)[1].split("\n}\n", 1)[0]
        entry_part = body.split("br i1 %is_err", 1)[0]
        self.assertNotIn("@pgso.error_name(", entry_part)
        self.assertEqual(2, body.count("call { ptr, i64 } @pgso.error_name("))
        # 5 + 'F' (70) + len("BarBaz") (6) = 81.
        self.assertEqual(81, self.exit_code(source))
        self.assertEqual(81, self.exit_code(output))

    def test_many_reads_in_one_block_stays_linear(self) -> None:
        count = 5000
        lines = [
            "define internal i64 @many(i64 %e) {\n",
            "entry:\n",
        ]
        prev = "0"
        for i in range(count):
            lines.append(
                f"  %g{i} = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                f"  %p{i} = load ptr, ptr %g{i}, align 8\n"
                f"  %la{i} = getelementptr inbounds nuw i8, ptr %g{i}, i64 8\n"
                f"  %l{i} = load i64, ptr %la{i}, align 8\n"
                f"  %nz{i} = icmp ne ptr %p{i}, null\n"
                f"  %z{i} = zext i1 %nz{i} to i64\n"
                f"  %s{i} = add i64 %l{i}, %z{i}\n"
                f"  %acc{i} = add i64 {prev}, %s{i}\n"
            )
            prev = f"%acc{i}"
        lines.append(f"  ret i64 {prev}\n}}\n")
        source = self.assemble("many_one_block", ERROR_NAMES + "".join(lines))
        started = time.monotonic()
        result, output = self.run_pass("compact-error-names", source)
        elapsed = time.monotonic() - started
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(count, summary["rewritten_reads"])
        self.assertLess(
            elapsed,
            5.0,
            f"compact-error-names took {elapsed:.3f}s for {count} reads in one block (expected linear <5s)",
        )
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(output)], check=True)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class ColdMemopsTests(LlvmCase):
    MEMOPS_DECLS = (
        "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n"
        "declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)\n"
        "declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)\n"
        "declare void @llvm.memcpy.inline.p0.p0.i64(ptr, ptr, i64, i1)\n"
    )

    def run_cold_memops(
        self, source: pathlib.Path, *extra: str
    ) -> tuple[subprocess.CompletedProcess, pathlib.Path]:
        output = self.root / f"{source.stem}.cold-memops.bc"
        result = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "cold-memops",
                *extra,
                str(source),
                str(output),
            ],
            capture_output=True,
            text=True,
        )
        return result, output

    def test_rewrites_cold_memops_above_threshold_and_keeps_hot_untouched(self) -> None:
        ir = (
            self.MEMOPS_DECLS
            + "define void @cold_fn(ptr align 16 %dst, ptr align 16 %src, i8 %val) minsize optsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 16 %dst, ptr align 16 %src, i64 48, i1 false)\n"
            "  call void @llvm.memmove.p0.p0.i64(ptr align 8 %dst, ptr align 8 %src, i64 64, i1 false)\n"
            "  call void @llvm.memset.p0.i64(ptr align 8 %dst, i8 255, i64 40, i1 false)\n"
            "  call void @llvm.memset.p0.i64(ptr align 1 %dst, i8 %val, i64 33, i1 false)\n"
            "  ret void\n}\n"
            "define void @hot_fn(ptr align 16 %dst, ptr align 16 %src) {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr align 16 %dst, ptr align 16 %src, i64 48, i1 false)\n"
            "  ret void\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("cold_and_hot", ir), "--min-bytes", "32")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual("cold-memops", summary["pass"])
        self.assertEqual(32, summary["min_bytes"])
        self.assertEqual(1, summary["minsize_functions"])
        self.assertEqual(1, summary["rewritten_memcpy"])
        self.assertEqual(1, summary["rewritten_memmove"])
        self.assertEqual(2, summary["rewritten_memset"])
        self.assertEqual(4, summary["rewritten_calls"])
        self.assertEqual(48 + 64 + 40 + 33, summary["rewritten_bytes"])
        self.assertEqual(1, summary["skipped_non_minsize"])

        cleaned = self.cleaned_ir(output)
        cold_body = cleaned.split("define void @cold_fn")[1].split("}")[0]
        hot_body = cleaned.split("define void @hot_fn")[1].split("}")[0]
        self.assertNotIn("llvm.mem", cold_body)
        self.assertIn("call ptr @memcpy(ptr %dst, ptr %src, i64 48)", cold_body)
        self.assertIn("call ptr @memmove(ptr %dst, ptr %src, i64 64)", cold_body)
        self.assertIn("call ptr @memset(ptr %dst, i32 255, i64 40)", cold_body)
        self.assertIn("zext i8 %val to i32", cold_body)
        self.assertIn("nobuiltin", cleaned)
        self.assertIn("llvm.memcpy.p0.p0.i64", hot_body)
        self.assertNotIn("@memcpy(", hot_body)

        # Verify llc emits real calls for cold_fn and keeps hot_fn inline.
        asm = subprocess.check_output(
            [str(LLVM_BIN / "llc"), "-filetype=asm", "-O=2", str(output), "-o", "-"],
            text=True,
        )
        cold_asm = asm.split("_cold_fn:")[1].split("_hot_fn:")[0]
        hot_asm = asm.split("_hot_fn:")[1]
        self.assertIn("bl\t_memcpy", cold_asm)
        self.assertIn("bl\t_memmove", cold_asm)
        self.assertIn("bl\t_memset", cold_asm)
        self.assertNotIn("bl\t_memcpy", hot_asm)

    def test_skips_volatile_small_boundary_variable_inline_and_libc_self(self) -> None:
        ir = (
            self.MEMOPS_DECLS
            + "define void @cold_edges(ptr %dst, ptr %src, i64 %n) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 true)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 %n, i1 false)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 false)\n"
            "  call void @llvm.memset.p0.i64(ptr %dst, i8 0, i64 16, i1 false)\n"
            "  call void @llvm.memcpy.inline.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  ret void\n}\n"
            "define ptr @memcpy(ptr %dst, ptr %src, i64 %n) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  ret ptr %dst\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("edges", ir), "--min-bytes", "32")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_calls"])
        self.assertEqual(1, summary["skipped_volatile"])
        self.assertEqual(1, summary["skipped_non_constant"])
        self.assertEqual(2, summary["skipped_small"])
        self.assertEqual(1, summary["minsize_functions"])
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("nobuiltin", cleaned)

    def test_reuses_matching_declaration_and_skips_mismatched_signature(self) -> None:
        ir = (
            self.MEMOPS_DECLS
            + "declare ptr @memcpy(ptr, ptr, i64)\n"
            "declare void @memset(ptr, i8, i64)\n"
            "define void @cold_decl(ptr %dst, ptr %src) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  call void @llvm.memset.p0.i64(ptr %dst, i8 0, i64 64, i1 false)\n"
            "  ret void\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("decls", ir), "--min-bytes", "32")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["rewritten_memcpy"])
        self.assertEqual(0, summary["rewritten_memset"])
        self.assertEqual(1, summary["skipped_signature"])
        cleaned = self.cleaned_ir(output)
        self.assertIn("call ptr @memcpy(ptr %dst, ptr %src, i64 64)", cleaned)
        self.assertIn("llvm.memset.p0.i64", cleaned)

    def test_rejects_negative_threshold(self) -> None:
        source = self.assemble("neg", "define void @f() minsize {\n  ret void\n}\n")
        result, _ = self.run_cold_memops(source, "--min-bytes", "-1")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("--min-bytes must be non-negative", result.stderr)

    def test_skips_non_c_calling_convention(self) -> None:
        ir = (
            self.MEMOPS_DECLS
            + "define internal fastcc ptr @memcpy(ptr %dst, ptr %src, i64 %n) {\n"
            "  ret ptr %dst\n}\n"
            "define void @cold_fastcc(ptr %dst, ptr %src) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  ret void\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("fastcc", ir), "--min-bytes", "16")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_calls"])
        self.assertEqual(1, summary["skipped_signature"])
        instcombined = subprocess.check_output(
            [str(LLVM_BIN / "opt"), "-S", "-passes=instcombine,verify", str(output), "-o", "-"],
            text=True,
        )
        cold_body = instcombined.split("define void @cold_fastcc")[1].split("}")[0]
        self.assertIn("llvm.memcpy.p0.p0.i64", cold_body)
        self.assertNotIn("poison", cold_body)
        self.assertNotIn("call ptr @memcpy", cold_body)

    def test_skips_global_alias_and_global_variable_collisions(self) -> None:
        ir = (
            self.MEMOPS_DECLS
            + "define ptr @__memcpy_impl(ptr %dst, ptr %src, i64 %n) {\n"
            "  ret ptr %dst\n}\n"
            "@memcpy = weak alias ptr (ptr, ptr, i64), ptr @__memcpy_impl\n"
            "@memset = global i32 0\n"
            "define void @cold_collision(ptr %dst, ptr %src) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  call void @llvm.memset.p0.i64(ptr %dst, i8 7, i64 64, i1 false)\n"
            "  ret void\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("collision", ir), "--min-bytes", "16")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_calls"])
        self.assertEqual(2, summary["skipped_signature"])
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@memcpy.1", cleaned)
        self.assertNotIn("@memset.1", cleaned)
        self.assertIn("llvm.memcpy.p0.p0.i64", cleaned)
        self.assertIn("llvm.memset.p0.i64", cleaned)

    def test_ignores_indirect_call_named_like_intrinsic(self) -> None:
        ir = (
            "define void @indirect_memop(ptr %llvm.memcpy.p0.p0.i64, ptr %a, ptr %b) minsize {\n"
            "  call void %llvm.memcpy.p0.p0.i64(ptr %a, ptr %b, i64 64, i1 false)\n"
            "  ret void\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("indirect", ir), "--min-bytes", "16")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_calls"])
        self.assertEqual(0, summary["skipped_signature"])
        cleaned = self.cleaned_ir(output)
        self.assertIn("call void %llvm.memcpy.p0.p0.i64(ptr %a, ptr %b, i64 64, i1 false)", cleaned)
        self.assertNotIn("@memcpy", cleaned)

    def test_rejects_min_bytes_on_other_subcommands(self) -> None:
        source = self.assemble("other_subcmd", "define void @f() {\n  ret void\n}\n")
        output = self.root / "other_subcmd.out.bc"
        result = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "name-functions",
                "--min-bytes",
                "16",
                str(source),
                str(output),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(2, result.returncode)
        self.assertIn("--min-bytes goes only with cold-memops", result.stderr)

    def test_skips_ifunc_collision(self) -> None:
        ir = (
            'target triple = "x86_64-unknown-linux-gnu"\n'
            + self.MEMOPS_DECLS
            + "define ptr @__memcpy_impl(ptr %dst, ptr %src, i64 %n) {\n"
            "  ret ptr %dst\n}\n"
            "define ptr @resolve_memcpy() {\n"
            "  ret ptr @__memcpy_impl\n}\n"
            "@memcpy = ifunc ptr (ptr, ptr, i64), ptr @resolve_memcpy\n"
            "define void @cold_ifunc(ptr %dst, ptr %src) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  ret void\n}\n"
        )
        ll_path = self.root / "ifunc.ll"
        bc_path = self.root / "ifunc.bc"
        ll_path.write_text(ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(bc_path)], check=True)
        result, output = self.run_cold_memops(bc_path, "--min-bytes", "16")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_calls"])
        self.assertEqual(1, summary["skipped_signature"])
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@memcpy.1", cleaned)
        self.assertIn("llvm.memcpy.p0.p0.i64", cleaned)

    def test_fixed_helpers_rewrite_frequent_cold_memops_with_no_rep_xmm_call_or_jmp(self) -> None:
        sizes_cpy = (17, 20, 24, 33, 64, 65, 128)
        sizes_set = ((19, 0), (48, 0), (64, 170), (128, 255))
        lines = [
            'target triple = "x86_64-unknown-linux-musl"',
            self.MEMOPS_DECLS,
            "declare void @llvm.memcpy.p1.p1.i64(ptr addrspace(1) noalias writeonly, ptr addrspace(1) noalias readonly, i64, i1 immarg)",
            "define void @cold_many(ptr %dst, ptr %src, i8 %dyn, ptr addrspace(1) %ad, ptr addrspace(1) %as) minsize {",
        ]
        # Two sites per key, tested with --min-helper-uses 2.
        for n in sizes_cpy:
            lines.append(f"  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 {n}, i1 false)")
            lines.append(f"  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 {n}, i1 false)")
        for n, fill in sizes_set:
            lines.append(f"  call void @llvm.memset.p0.i64(ptr %dst, i8 {fill}, i64 {n}, i1 false)")
            lines.append(f"  call void @llvm.memset.p0.i64(ptr %dst, i8 {fill}, i64 {n}, i1 false)")
        # Edge cases that must NOT use fixed helpers:
        lines.extend([
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 28, i1 false)",
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 160, i1 false)",
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 160, i1 false)",
            "  call void @llvm.memmove.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 false)",
            "  call void @llvm.memmove.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 false)",
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 true)",
            "  call void @llvm.memset.p0.i64(ptr %dst, i8 %dyn, i64 32, i1 false)",
            "  call void @llvm.memset.p0.i64(ptr %dst, i8 %dyn, i64 32, i1 false)",
            "  call void @llvm.memcpy.p1.p1.i64(ptr addrspace(1) %ad, ptr addrspace(1) %as, i64 32, i1 false)",
            "  ret void",
            "}",
            "define void @hot_fn(ptr %dst, ptr %src) {",
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 33, i1 false)",
            "  ret void",
            "}",
        ])
        ll_path = self.root / "fixed_helpers.ll"
        bc_path = self.root / "fixed_helpers.bc"
        ll_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(bc_path)], check=True)

        result, output = self.run_cold_memops(
            bc_path, "--fixed-helpers", "--min-bytes", "16", "--max-helper-bytes", "128", "--min-helper-uses", "2"
        )
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        self.assertTrue(summary["fixed_helpers"])
        self.assertEqual(len(sizes_cpy) + len(sizes_set), summary["helper_functions"])
        self.assertEqual(2 * (len(sizes_cpy) + len(sizes_set)), summary["helper_calls"])
        self.assertEqual(0, summary["skipped_helper_collision"])

        cleaned = self.cleaned_ir(output)
        self.assertIn("define internal preserve_allcc void @__pgso_cold_memcpy_17(", cleaned)
        self.assertIn("define internal preserve_allcc void @__pgso_cold_memcpy_128(", cleaned)
        self.assertIn("define internal preserve_allcc void @__pgso_cold_memset_64_170(", cleaned)
        self.assertIn("call preserve_allcc void @__pgso_cold_memcpy_33(ptr %dst, ptr %src)", cleaned)
        self.assertIn("call preserve_allcc void @__pgso_cold_memset_128_255(ptr %dst)", cleaned)
        self.assertIn("call ptr @memcpy(ptr %dst, ptr %src, i64 28)", cleaned)
        self.assertIn("call ptr @memcpy(ptr %dst, ptr %src, i64 160)", cleaned)
        self.assertIn("call ptr @memmove(ptr %dst, ptr %src, i64 32)", cleaned)
        self.assertIn("llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 true)", cleaned)
        self.assertIn("call ptr @memset(ptr %dst, i32 %", cleaned)
        self.assertIn("llvm.memcpy.p1.p1.i64(", cleaned)
        hot_body = cleaned.split("define void @hot_fn")[1].split("}")[0]
        self.assertIn("llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 33, i1 false)", hot_body)

        # Compile for x86_64 and disassemble EVERY generated helper: no rep, no xmm, no call/jmp.
        obj_path = self.root / "fixed_helpers.o"
        subprocess.run(
            [str(LLVM_BIN / "llc"), "-mtriple=x86_64-unknown-linux-musl", "-filetype=obj", "-O=2", "-function-sections", str(output), "-o", str(obj_path)],
            check=True,
        )
        helper_syms = [f"__pgso_cold_memcpy_{n}" for n in sizes_cpy] + [
            f"__pgso_cold_memset_{n}_{fill}" for n, fill in sizes_set
        ]
        dis = subprocess.check_output(
            [str(LLVM_BIN / "llvm-objdump"), "-d", "--disassemble-symbols=" + ",".join(helper_syms), str(obj_path)],
            text=True,
        )
        for sym in helper_syms:
            self.assertIn(f"<{sym}>:", dis)
        insns = [line for line in dis.splitlines() if re.match(r"^\s+[0-9a-f]+:", line)]
        self.assertGreater(len(insns), 0)
        for line in insns:
            self.assertIsNone(re.search(r"\brep\b|\brepe\b|\brepne\b|\bmovsb\b|\bstosb\b|\bmovsq\b|\bstosq\b", line), line)
            self.assertNotIn("xmm", line.lower(), line)
            self.assertNotIn("ymm", line.lower(), line)
            self.assertIsNone(re.search(r"\t(?:call|jmp)", line), line)

    @unittest.skipUnless(platform.system() == "Linux" and platform.machine() == "x86_64", "runs native x86_64 Linux executable")
    def test_fixed_helpers_runtime_exact_odd_tails_unaligned_and_xmm_preservation(self) -> None:
        sizes_cpy = (17, 19, 24, 33, 64, 65, 97, 128)
        sizes_set = ((17, 0), (33, 170), (64, 0), (65, 255), (128, 170))
        ir_lines = [
            'target triple = "x86_64-unknown-linux-gnu"',
            self.MEMOPS_DECLS,
        ]
        for n in sizes_cpy:
            ir_lines.extend([
                f"define void @do_cpy_{n}(ptr %dst, ptr %src) minsize {{",
                f"  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 {n}, i1 false)",
                "  ret void",
                "}",
            ])
        for n, fill in sizes_set:
            ir_lines.extend([
                f"define void @do_set_{n}_{fill}(ptr %dst) minsize {{",
                f"  call void @llvm.memset.p0.i64(ptr %dst, i8 {fill}, i64 {n}, i1 false)",
                "  ret void",
                "}",
            ])
        # The doubles arrive in xmm0 and xmm1 and stay there across both helper
        # calls, because preserve_allcc lets this minsize caller skip a spill.
        ir_lines.extend([
            "define double @keep_xmm_97(ptr %dst, ptr %src, ptr %fill, double %a, double %b) minsize {",
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 97, i1 false)",
            "  call void @llvm.memset.p0.i64(ptr %fill, i8 255, i64 65, i1 false)",
            "  %sum = fadd double %a, %b",
            "  ret double %sum",
            "}",
        ])
        ll_path = self.root / "rt_helpers.ll"
        bc_path = self.root / "rt_helpers.bc"
        ll_path.write_text("\n".join(ir_lines) + "\n", encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(bc_path)], check=True)
        result, output = self.run_cold_memops(
            bc_path, "--fixed-helpers", "--min-bytes", "16", "--max-helper-bytes", "128", "--min-helper-uses", "1"
        )
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(len(sizes_cpy) + len(sizes_set), summary["helper_functions"])

        obj_path = self.root / "rt_helpers.o"
        subprocess.run([str(LLVM_BIN / "llc"), "-filetype=obj", "-O=2", "-relocation-model=pic", str(output), "-o", str(obj_path)], check=True)
        keep_dis = subprocess.check_output(
            [str(LLVM_BIN / "llvm-objdump"), "-d", "--no-show-raw-insn", "--disassemble-symbols=keep_xmm_97", str(obj_path)],
            text=True,
        )
        self.assertIn("<__pgso_cold_memcpy_97>", keep_dis)
        self.assertIn("<__pgso_cold_memset_65_255>", keep_dis)
        keep_insns = [line for line in keep_dis.splitlines() if re.match(r"^\s+[0-9a-f]+:", line)]
        self.assertGreater(len(keep_insns), 0)
        for line in keep_insns:
            self.assertFalse("xmm" in line and "rsp" in line, f"caller spills XMM around the helpers: {line}")
        c_decls = "\n".join(
            [f"extern void do_cpy_{n}(unsigned char*, const unsigned char*);" for n in sizes_cpy]
            + [f"extern void do_set_{n}_{fill}(unsigned char*);" for n, fill in sizes_set]
            + ["extern double keep_xmm_97(unsigned char*, const unsigned char*, unsigned char*, double, double);"]
        )
        c_checks_cpy = "\n".join(f"  check_cpy({n}, do_cpy_{n});" for n in sizes_cpy)
        c_checks_set = "\n".join(f"  check_set({n}, {fill}, do_set_{n}_{fill});" for n, fill in sizes_set)
        c_src = self.root / "driver.c"
        c_src.write_text(
            "#include <stdint.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n"
            + c_decls
            + "\nstatic void check_cpy(size_t n, void (*fn)(unsigned char*, const unsigned char*)) {\n"
            "  unsigned char src_buf[256], dst_buf[256];\n"
            "  for (size_t off = 1; off <= 7; off += 2) {\n"
            "    for (size_t i = 0; i < 256; ++i) { src_buf[i] = (unsigned char)((i * 37 + off) & 0xFF); dst_buf[i] = 0x5A; }\n"
            "    fn(dst_buf + off, src_buf + (8 - off));\n"
            "    for (size_t i = 0; i < off; ++i) if (dst_buf[i] != 0x5A) { fprintf(stderr, \"pre-guard %zu\\n\", n); exit(2); }\n"
            "    for (size_t i = 0; i < n; ++i) if (dst_buf[off + i] != src_buf[8 - off + i]) { fprintf(stderr, \"body %zu at %zu\\n\", n, i); exit(3); }\n"
            "    for (size_t i = off + n; i < 256; ++i) if (dst_buf[i] != 0x5A) { fprintf(stderr, \"post-guard %zu\\n\", n); exit(4); }\n"
            "  }\n}\n"
            "static void check_set(size_t n, unsigned char fill, void (*fn)(unsigned char*)) {\n"
            "  unsigned char dst_buf[256];\n"
            "  for (size_t off = 1; off <= 7; off += 2) {\n"
            "    memset(dst_buf, 0x5A, sizeof(dst_buf));\n"
            "    fn(dst_buf + off);\n"
            "    for (size_t i = 0; i < off; ++i) if (dst_buf[i] != 0x5A) { fprintf(stderr, \"set pre %zu\\n\", n); exit(5); }\n"
            "    for (size_t i = 0; i < n; ++i) if (dst_buf[off + i] != fill) { fprintf(stderr, \"set body %zu at %zu\\n\", n, i); exit(6); }\n"
            "    for (size_t i = off + n; i < 256; ++i) if (dst_buf[i] != 0x5A) { fprintf(stderr, \"set post %zu\\n\", n); exit(7); }\n"
            "  }\n}\n"
            "static void check_live_xmm(void) {\n"
            "  _Alignas(16) unsigned char src_buf[128], dst_buf[128], fill_buf[128];\n"
            "  for (size_t i = 0; i < 128; ++i) { src_buf[i] = (unsigned char)((i * 37 + 11) & 0xFF); dst_buf[i] = 0x5A; fill_buf[i] = 0x5A; }\n"
            "  double sum = keep_xmm_97(dst_buf, src_buf, fill_buf, 1234.5, 0.25);\n"
            "  if (sum != 1234.75) { fprintf(stderr, \"xmm clobber in minsize caller: %f\\n\", sum); exit(8); }\n"
            "  for (size_t i = 0; i < 128; ++i) if (dst_buf[i] != (i < 97 ? src_buf[i] : 0x5A)) { fprintf(stderr, \"keep copy at %zu\\n\", i); exit(9); }\n"
            "  for (size_t i = 0; i < 128; ++i) if (fill_buf[i] != (i < 65 ? 0xFF : 0x5A)) { fprintf(stderr, \"keep fill at %zu\\n\", i); exit(10); }\n"
            "}\n"
            "int main(void) {\n  check_live_xmm();\n" + c_checks_cpy + "\n" + c_checks_set + "\n  return 0;\n}\n",
            encoding="utf-8",
        )
        exe = self.root / "rt_driver"
        subprocess.run(["zig", "cc", "-O2", str(c_src), str(obj_path), "-o", str(exe)], check=True)
        run = subprocess.run([str(exe)], capture_output=True, text=True)
        self.assertEqual(0, run.returncode, run.stderr)

    def test_fixed_helpers_collision_falls_back_to_libc_and_validates_flags(self) -> None:
        ir = (
            'target triple = "x86_64-unknown-linux-musl"\n'
            + self.MEMOPS_DECLS
            + "@__pgso_cold_memcpy_32 = global i32 0\n"
            "define void @cold_collide(ptr %dst, ptr %src) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 false)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 32, i1 false)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 24, i1 false)\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 24, i1 false)\n"
            "  ret void\n}\n"
        )
        ll_path = self.root / "helper_collide.ll"
        bc_path = self.root / "helper_collide.bc"
        ll_path.write_text(ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(bc_path)], check=True)
        result, output = self.run_cold_memops(bc_path, "--fixed-helpers", "--min-helper-uses", "2")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["helper_functions"])
        self.assertEqual(2, summary["helper_calls"])
        self.assertEqual(1, summary["skipped_helper_collision"])
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("__pgso_cold_memcpy_32.1", cleaned)
        self.assertIn("call ptr @memcpy(ptr %dst, ptr %src, i64 32)", cleaned)
        self.assertIn("call preserve_allcc void @__pgso_cold_memcpy_24(ptr %dst, ptr %src)", cleaned)

        bad = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "name-functions", "--fixed-helpers", str(bc_path), str(self.root / "bad.bc")],
            capture_output=True,
            text=True,
        )
        self.assertEqual(2, bad.returncode)
        self.assertIn("--fixed-helpers goes only with cold-memops", bad.stderr)

    def test_skips_private_internal_and_external_definitions(self) -> None:
        cases = (
            ("private", "define private ptr @memcpy(ptr %dst, ptr %src, i64 %n) {\n  ret ptr null\n}\n"),
            ("internal", "define internal ptr @memcpy(ptr %dst, ptr %src, i64 %n) {\n  ret ptr null\n}\n"),
            ("external", "define ptr @memcpy(ptr %dst, ptr %src, i64 %n) {\n  ret ptr null\n}\n"),
        )
        for name, definition in cases:
            with self.subTest(linkage=name):
                ir = (
                    self.MEMOPS_DECLS
                    + definition
                    + "define void @cold_def(ptr %dst, ptr %src) minsize {\n"
                    "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
                    "  ret void\n}\n"
                )
                result, output = self.run_cold_memops(self.assemble(f"def_{name}", ir), "--min-bytes", "16")
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertEqual(0, summary["rewritten_calls"])
                self.assertEqual(1, summary["skipped_signature"])
                cleaned = self.cleaned_ir(output)
                self.assertNotIn("@memcpy.1", cleaned)
                cold_body = cleaned.split("define void @cold_def")[1].split("}")[0]
                self.assertIn("llvm.memcpy.p0.p0.i64", cold_body)
                self.assertNotIn("call ptr @memcpy(", cold_body)

    def test_skips_extern_weak_declaration(self) -> None:
        ir = (
            self.MEMOPS_DECLS
            + "declare extern_weak ptr @memcpy(ptr, ptr, i64)\n"
            "define void @cold_weak(ptr %dst, ptr %src) minsize {\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %src, i64 64, i1 false)\n"
            "  ret void\n}\n"
        )
        result, output = self.run_cold_memops(self.assemble("extern_weak", ir), "--min-bytes", "16")
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["rewritten_calls"])
        self.assertEqual(1, summary["skipped_signature"])
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@memcpy.1", cleaned)
        cold_body = cleaned.split("define void @cold_weak")[1].split("}")[0]
        self.assertIn("llvm.memcpy.p0.p0.i64", cold_body)
        self.assertNotIn("call ptr @memcpy(", cold_body)


class IrSizeHelpTests(unittest.TestCase):
    # The usage block lists zero-fill-globals and compact-error-names too,
    # which main() accepts.
    def test_usage_block_lists_every_command(self) -> None:
        result = subprocess.run([sys.executable, str(IR_SIZE_SCRIPT), "--help"], capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        choices = re.search(r"\{([a-z0-9,-]+)\}", result.stdout)
        self.assertIsNotNone(choices, result.stdout)
        commands = choices.group(1).split(",")
        self.assertGreater(len(commands), 1, result.stdout)
        documented = re.findall(r"^\s+ir_size\.py --libllvm <libLLVM\.dylib> ([a-z0-9-]+)\s", result.stdout, re.MULTILINE)
        self.assertEqual(sorted(commands), sorted(documented))


class ColdMemopsDocsTests(unittest.TestCase):
    # --help and the README describe cold-memops with --fixed-helpers.
    def test_help_lists_every_cold_memops_flag(self) -> None:
        result = subprocess.run([sys.executable, str(IR_SIZE_SCRIPT), "--help"], capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        usage = [line for line in result.stdout.splitlines() if "> cold-memops " in line]
        self.assertEqual(1, len(usage), result.stdout)
        for flag in ("[--min-bytes N]", "[--fixed-helpers]", "[--max-helper-bytes N]", "[--min-helper-uses N]"):
            self.assertIn(flag, usage[0])

    def test_readme_names_fixed_helpers_with_cold_memops(self) -> None:
        readme = (IR_SIZE_SCRIPT.parent / "README.md").read_text(encoding="utf-8")
        paragraphs = [p for p in readme.split("\n\n") if "`cold-memops`" in p]
        self.assertGreater(len(paragraphs), 0)
        self.assertTrue(any("`--fixed-helpers`" in p and "`x86_64-linux`" in p for p in paragraphs), paragraphs)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class CompressPgsoBlobsTests(LlvmCase):
    INFLATE_DEF = (
        "define void @__pgso_inflate_once(ptr %s, ptr %d, i64 %dl, ptr %src, i64 %sl) {\n"
        "  store atomic i8 2, ptr %s release, align 1\n"
        "  ret void\n"
        "}\n"
    )

    def test_compact_error_names_compresses_blob_when_inflate_helper_exists(self) -> None:
        # 24 long repeated error names (~700 B raw -> ~70 B raw-deflate-9).
        decls = []
        entries = ["{ ptr, i64 } undef"]
        for i in range(1, 25):
            text = f"SessionStoreUnavailableError_{i:02d}"
            decls.append(f'@e{i} = internal unnamed_addr constant [{len(text) + 1} x i8] c"{text}\\00", align 1\n')
            entries.append(f"{{ ptr, i64 }} {{ ptr @e{i}, i64 {len(text)} }}")
        ir = (
            self.INFLATE_DEF
            + "".join(decls)
            + f"@__zig_error_name_table = internal unnamed_addr constant [25 x {{ ptr, i64 }}] [{', '.join(entries)}], align 8\n"
            + "define i64 @read_name(i64 %idx) minsize {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %idx\n"
            + "  %len_ptr = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            + "  %len = load i64, ptr %len_ptr, align 8\n"
            + "  ret i64 %len\n"
            + "}\n"
        )
        source = self.assemble("err_compress", ir)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertTrue(summary.get("compressed"), summary)
        self.assertGreater(summary["raw_blob_bytes"], summary["compressed_blob_bytes"])
        self.assertEqual(
            summary["raw_blob_bytes"] - summary["compressed_blob_bytes"],
            summary["saved_blob_bytes"],
        )

        cleaned = self.cleaned_ir(output)
        self.assertIn("@pgso.error_names.z = internal unnamed_addr constant", cleaned)
        self.assertIn("@pgso.error_names = internal global", cleaned)
        self.assertIn("zeroinitializer", cleaned)
        self.assertIn("@pgso.error_names.state = internal global i8 0", cleaned)
        self.assertIn("load atomic i8, ptr @pgso.error_names.state acquire, align 1", cleaned)
        self.assertIn("call void @__pgso_inflate_once(", cleaned)
        self.assertIn("define void @__pgso_inflate_once(", cleaned)

    def test_zig_export_alias_for_inflate_once_is_resolved_and_internalized(self) -> None:
        alias_def = (
            "@__pgso_inflate_once = alias void (ptr, ptr, i64, ptr, i64), ptr @core.shared.pgso_inflate.__pgso_inflate_once\n"
            "define private void @core.shared.pgso_inflate.__pgso_inflate_once(ptr %s, ptr %d, i64 %dl, ptr %src, i64 %sl) {\n"
            "  store atomic i8 2, ptr %s release, align 1\n"
            "  ret void\n"
            "}\n"
        )
        decls = []
        entries = ["{ ptr, i64 } undef"]
        for i in range(1, 25):
            text = f"SessionStoreUnavailableError_{i:02d}"
            decls.append(f'@e{i} = internal unnamed_addr constant [{len(text) + 1} x i8] c"{text}\\00", align 1\n')
            entries.append(f"{{ ptr, i64 }} {{ ptr @e{i}, i64 {len(text)} }}")
        ir = (
            alias_def
            + "".join(decls)
            + f"@__zig_error_name_table = internal unnamed_addr constant [25 x {{ ptr, i64 }}] [{', '.join(entries)}], align 8\n"
            + "define i64 @read_name(i64 %idx) minsize {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %idx\n"
            + "  %len_ptr = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            + "  %len = load i64, ptr %len_ptr, align 8\n"
            + "  ret i64 %len\n"
            + "}\n"
        )
        source = self.assemble("err_alias_compress", ir)
        result, output = self.run_pass("compact-error-names", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertTrue(summary.get("compressed"), summary)
        cleaned = self.cleaned_ir(output)
        self.assertIn("call void @core.shared.pgso_inflate.__pgso_inflate_once(", cleaned)
        # Keep the export alias intact so public-symbols-before == public-symbols-after.
        self.assertIn("@__pgso_inflate_once = alias", cleaned)

    def test_end_to_end_native_inflate_of_error_names(self) -> None:
        zig = shutil.which("zig")
        llvm_link = LLVM_BIN / "llvm-link"
        llc = LLVM_BIN / "llc"
        if not zig or not llvm_link.is_file() or not llc.is_file():
            self.skipTest("zig, llvm-link, or llc is not installed")
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        inflate_zig = repo_root / "src" / "core" / "shared" / "pgso_inflate.zig"

        inflate_bc = self.root / "pgso_inflate.bc"
        subprocess.run(
            [
                zig,
                "build-obj",
                str(inflate_zig),
                "-OReleaseSafe",
                "-fno-emit-bin",
                f"-femit-llvm-bc={inflate_bc}",
            ],
            check=True,
            cwd=self.root,
        )

        # Build a driver IR module with a compressible 25-entry error name table.
        decls = []
        entries = ["{ ptr, i64 } undef"]
        for i in range(1, 25):
            text = f"SessionStoreUnavailableError_{i:02d}"
            decls.append(f'@e{i} = internal unnamed_addr constant [{len(text) + 1} x i8] c"{text}\\00", align 1\n')
            entries.append(f"{{ ptr, i64 }} {{ ptr @e{i}, i64 {len(text)} }}")
        driver_ir = (
            "".join(decls)
            + f"@__zig_error_name_table = internal unnamed_addr constant [25 x {{ ptr, i64 }}] [{', '.join(entries)}], align 8\n"
            + "define internal i32 @cold_check(i64 %idx) noinline minsize {\n"
            + "entry:\n"
            + "  %ep = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %idx\n"
            + "  %name_ptr = load ptr, ptr %ep, align 8\n"
            + "  %len_at = getelementptr inbounds nuw i8, ptr %ep, i64 8\n"
            + "  %len = load i64, ptr %len_at, align 8\n"
            + "  %first = load i8, ptr %name_ptr, align 1\n"
            + "  %nul_at = getelementptr inbounds i8, ptr %name_ptr, i64 %len\n"
            + "  %nul = load i8, ptr %nul_at, align 1\n"
            + "  %s2 = zext i8 %first to i32\n"
            + "  %s3 = trunc i64 %len to i32\n"
            + "  %s4 = zext i8 %nul to i32\n"
            + "  %t1 = add i32 %s2, %s3\n"
            + "  %t2 = add i32 %t1, %s4\n"
            + "  ret i32 %t2\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "entry:\n"
            + "  %c1 = call i32 @cold_check(i64 1)\n"
            + "  %c2 = call i32 @cold_check(i64 24)\n"
            + "  ; 'S'(83) + 31 + 0 = 114 (same for 1 and 24)\n"
            + "  %ok_1 = icmp eq i32 %c1, 114\n"
            + "  %ok_2 = icmp eq i32 %c2, 114\n"
            + "  %ok = and i1 %ok_1, %ok_2\n"
            + "  %rc = select i1 %ok, i32 0, i32 1\n"
            + "  ret i32 %rc\n"
            + "}\n"
        )
        # Match pgso_inflate.bc's data layout & triple for llvm-link.
        inflate_ll = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(inflate_bc), "-o", "-"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        header = "\n".join(
            line for line in inflate_ll.splitlines()
            if line.startswith(("target datalayout =", "target triple ="))
        )
        driver_ll = self.root / "e2e_driver.ll"
        driver_bc = self.root / "e2e_driver.bc"
        driver_ll.write_text(f"{header}\n{driver_ir}", encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(driver_ll), "-o", str(driver_bc)], check=True)

        linked_bc = self.root / "e2e_linked.bc"
        subprocess.run([str(llvm_link), str(driver_bc), str(inflate_bc), "-o", str(linked_bc)], check=True)

        r2, err_bc = self.run_pass("compact-error-names", linked_bc)
        self.assertEqual(0, r2.returncode, r2.stderr)
        s2 = json.loads(r2.stdout)
        self.assertTrue(s2.get("compressed"), s2)

        final_bc = self.root / "e2e_final.bc"
        subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(err_bc), "-o", str(final_bc)],
            check=True,
        )
        obj = self.root / "e2e_final.o"
        exe = self.root / "e2e_final"
        llc_argv = [str(llc), "-O2", "-filetype=obj"]
        if "aarch64" in header or "arm64" in header:
            llc_argv.extend(["-machine-outliner-reruns=1", "-homogeneous-prolog-epilog"])
        llc_argv.extend([str(final_bc), "-o", str(obj)])
        subprocess.run(llc_argv, check=True)
        subprocess.run([zig, "cc", str(obj), "-o", str(exe)], check=True)
        run = subprocess.run([str(exe)], capture_output=True, text=True)
        self.assertEqual(0, run.returncode, f"stdout={run.stdout!r} stderr={run.stderr!r}")


@unittest.skipUnless(AVAILABLE and (LLVM_BIN / "lli").is_file(), "pinned LLVM 22 with libLLVM and lli is not installed")
class TailMergeStringsTests(LlvmCase):
    def exit_code(self, bitcode: pathlib.Path) -> int:
        result = subprocess.run(
            [str(LLVM_BIN / "lli"), "--force-interpreter", str(bitcode)],
            capture_output=True,
            text=True,
        )
        self.assertEqual("", result.stderr)
        return result.returncode

    def test_merges_exact_cstring_suffixes_and_transitive_chains_preserving_nul(self) -> None:
        ir = (
            '@s_long = private unnamed_addr constant [12 x i8] c"hello_world\\00", align 1\n'
            '@s_mid = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_short = private unnamed_addr constant [2 x i8] c"d\\00", align 1\n'
            '@s_dup1 = private unnamed_addr constant [6 x i8] c"other\\00", align 1\n'
            '@s_dup2 = private unnamed_addr constant [6 x i8] c"other\\00", align 1\n'
            "define internal i32 @cstr_sum(ptr %p) {\n"
            "entry:\n"
            "  br label %loop\n"
            "loop:\n"
            "  %i = phi i64 [ 0, %entry ], [ %next, %body ]\n"
            "  %acc = phi i32 [ 0, %entry ], [ %acc2, %body ]\n"
            "  %at = getelementptr inbounds i8, ptr %p, i64 %i\n"
            "  %b = load i8, ptr %at, align 1\n"
            "  %done = icmp eq i8 %b, 0\n"
            "  br i1 %done, label %exit, label %body\n"
            "body:\n"
            "  %bz = zext i8 %b to i32\n"
            "  %acc2 = add i32 %acc, %bz\n"
            "  %next = add i64 %i, 1\n"
            "  br label %loop\n"
            "exit:\n"
            "  %len = trunc i64 %i to i32\n"
            "  %out = add i32 %acc, %len\n"
            "  ret i32 %out\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i32 @cstr_sum(ptr @s_long)\n"
            "  %b = call i32 @cstr_sum(ptr @s_mid)\n"
            "  %c = call i32 @cstr_sum(ptr @s_short)\n"
            "  %d = call i32 @cstr_sum(ptr @s_dup1)\n"
            "  %e = call i32 @cstr_sum(ptr @s_dup2)\n"
            "  %t1 = add i32 %a, %b\n"
            "  %t2 = add i32 %t1, %c\n"
            "  %t3 = add i32 %t2, %d\n"
            "  %t4 = add i32 %t3, %e\n"
            "  %res = and i32 %t4, 255\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("tail_chain", ir)
        result, output = self.run_pass("tail-merge-strings", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual("tail-merge-strings", summary["pass"])
        self.assertEqual(3, summary["merged_cstrings"], summary)
        self.assertEqual(14, summary["saved_cstring_bytes"], summary)

        cleaned = self.cleaned_ir(output)
        self.assertIn("@s_long =", cleaned)
        self.assertNotIn("@s_mid =", cleaned)
        self.assertNotIn("@s_short =", cleaned)
        self.assertIn("getelementptr inbounds (i8, ptr @s_long, i64 6)", cleaned)
        self.assertIn("getelementptr inbounds (i8, ptr @s_long, i64 10)", cleaned)
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_preserves_pointer_identity_alignment_sections_aliases_and_nul_terminators(self) -> None:
        ir = (
            '@s_super = private unnamed_addr constant [12 x i8] c"hello_world\\00", align 1\n'
            '@s_non_nul_super = private unnamed_addr constant [11 x i8] c"hello_world", align 1\n'
            '@s_sig = internal constant [6 x i8] c"world\\00", align 1\n'
            '@s_local = internal local_unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_cmp = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_p2i = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_used = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_sec = private unnamed_addr constant [6 x i8] c"world\\00", section "__TEXT,__custom", align 1\n'
            '@s_align = private unnamed_addr constant [6 x i8] c"world\\00", align 4\n'
            '@s_aliased = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@alias_to_str = internal alias [6 x i8], ptr @s_aliased\n'
            '@s_nul_only = private unnamed_addr constant [4 x i8] c"xyz\\00", align 1\n'
            '@s_non_nul_xyz = private unnamed_addr constant [6 x i8] c"abcxyz", align 1\n'
            '@llvm.used = appending global [1 x ptr] [ptr @s_used], section "llvm.metadata"\n'
            "define i32 @main() {\n"
            "  %a = load i8, ptr @s_super, align 1\n"
            "  %b = load i8, ptr @s_non_nul_super, align 1\n"
            "  %c = load i8, ptr @s_sig, align 1\n"
            "  %d = load i8, ptr @s_local, align 1\n"
            "  %eq = icmp eq ptr @s_cmp, @s_sig\n"
            "  %iv = ptrtoint ptr @s_p2i to i64\n"
            "  %e = load i8, ptr @s_used, align 1\n"
            "  %f = load i8, ptr @s_sec, align 1\n"
            "  %g = load i8, ptr @s_align, align 4\n"
            "  %h = load i8, ptr @alias_to_str, align 1\n"
            "  %j = load i8, ptr @s_nul_only, align 1\n"
            "  %k = load i8, ptr @s_non_nul_xyz, align 1\n"
            "  %z0 = zext i1 %eq to i32\n"
            "  %z1 = trunc i64 %iv to i32\n"
            "  %s0 = add i8 %a, %b\n"
            "  %s1 = add i8 %c, %d\n"
            "  %s2 = add i8 %e, %f\n"
            "  %s3 = add i8 %g, %h\n"
            "  %s4 = add i8 %j, %k\n"
            "  %t0 = add i8 %s0, %s1\n"
            "  %t1 = add i8 %s2, %s3\n"
            "  %t2 = add i8 %t0, %t1\n"
            "  %t3 = add i8 %t2, %s4\n"
            "  %t4 = zext i8 %t3 to i32\n"
            "  %r0 = add i32 %t4, %z0\n"
            "  %r1 = add i32 %r0, %z1\n"
            "  ret i32 %r1\n"
            "}\n"
        )
        source = self.assemble("tail_guards", ir)
        result, output = self.run_pass("tail-merge-strings", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["merged_cstrings"], summary)
        cleaned = self.cleaned_ir(output)
        for kept in (
            "@s_sig =",
            "@s_local =",
            "@s_cmp =",
            "@s_p2i =",
            "@s_used =",
            "@s_sec =",
            "@s_align =",
            "@s_aliased =",
            "@s_nul_only =",
        ):
            self.assertIn(kept, cleaned)

    def test_merges_non_nul_byte_arrays_and_rewrites_table_initializers(self) -> None:
        ir = (
            '@s_cstr = private unnamed_addr constant [12 x i8] c"hello_world\\00", align 1\n'
            '@s_slice = private unnamed_addr constant [5 x i8] c"world", align 1\n'
            '@s_bytes_long = private unnamed_addr constant [6 x i8] c"abcxyz", align 1\n'
            '@s_bytes_short = private unnamed_addr constant [3 x i8] c"xyz", align 1\n'
            "@tbl = internal constant [2 x { ptr, i64 }] [{ ptr, i64 } { ptr @s_slice, i64 5 }, { ptr, i64 } { ptr @s_bytes_short, i64 3 }], align 8\n"
            "define internal i32 @slice_sum(ptr %p, i64 %len) {\n"
            "entry:\n"
            "  br label %loop\n"
            "loop:\n"
            "  %i = phi i64 [ 0, %entry ], [ %next, %body ]\n"
            "  %acc = phi i32 [ 0, %entry ], [ %acc2, %body ]\n"
            "  %done = icmp eq i64 %i, %len\n"
            "  br i1 %done, label %exit, label %body\n"
            "body:\n"
            "  %at = getelementptr inbounds i8, ptr %p, i64 %i\n"
            "  %b = load i8, ptr %at, align 1\n"
            "  %bz = zext i8 %b to i32\n"
            "  %acc2 = add i32 %acc, %bz\n"
            "  %next = add i64 %i, 1\n"
            "  br label %loop\n"
            "exit:\n"
            "  ret i32 %acc\n"
            "}\n"
            "define i32 @main() {\n"
            "  %a = call i32 @slice_sum(ptr @s_cstr, i64 11)\n"
            "  %b = call i32 @slice_sum(ptr @s_bytes_long, i64 6)\n"
            "  %p0 = load ptr, ptr @tbl, align 8\n"
            "  %c = call i32 @slice_sum(ptr %p0, i64 5)\n"
            "  %e1 = getelementptr inbounds { ptr, i64 }, ptr @tbl, i64 1\n"
            "  %p1 = load ptr, ptr %e1, align 8\n"
            "  %d = call i32 @slice_sum(ptr %p1, i64 3)\n"
            "  %t1 = add i32 %a, %b\n"
            "  %t2 = add i32 %t1, %c\n"
            "  %t3 = add i32 %t2, %d\n"
            "  %res = and i32 %t3, 255\n"
            "  ret i32 %res\n"
            "}\n"
        )
        source = self.assemble("tail_non_nul", ir)
        result, output = self.run_pass("tail-merge-strings", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(2, summary["merged_byte_arrays"], summary)
        self.assertEqual(8, summary["saved_byte_array_bytes"], summary)
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@s_slice =", cleaned)
        self.assertNotIn("@s_bytes_short =", cleaned)
        self.assertEqual(self.exit_code(source), self.exit_code(output))

    def test_skips_nonzero_addrspace_omitted_align_and_transitive_address_uses(self) -> None:
        ir = (
            '@s_super = private unnamed_addr constant [12 x i8] c"hello_world\\00", align 1\n'
            '@s_as1 = private unnamed_addr addrspace(1) constant [6 x i8] c"world\\00", align 1\n'
            '@s_noalign = private unnamed_addr constant [6 x i8] c"world\\00"\n'
            '@s_gep_cmp = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_gep_p2i = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_sel_cmp = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            '@s_phi_cmp = private unnamed_addr constant [6 x i8] c"world\\00", align 1\n'
            "declare void @use_as1(ptr addrspace(1))\n"
            "define i32 @check(i1 %cond) {\n"
            "entry:\n"
            "  call void @use_as1(ptr addrspace(1) @s_as1)\n"
            "  %a = load i8, ptr @s_super, align 1\n"
            "  %b = load i8, ptr @s_noalign, align 1\n"
            "  %g1 = getelementptr inbounds i8, ptr @s_gep_cmp, i64 1\n"
            "  %c1 = icmp eq ptr %g1, @s_super\n"
            "  %g2 = getelementptr inbounds i8, ptr @s_gep_p2i, i64 2\n"
            "  %i2 = ptrtoint ptr %g2 to i64\n"
            "  %sel = select i1 %cond, ptr @s_sel_cmp, ptr @s_super\n"
            "  %c2 = icmp eq ptr %sel, @s_super\n"
            "  br i1 %cond, label %left, label %right\n"
            "left:\n"
            "  br label %merge\n"
            "right:\n"
            "  br label %merge\n"
            "merge:\n"
            "  %p = phi ptr [ @s_phi_cmp, %left ], [ @s_super, %right ]\n"
            "  %c3 = icmp eq ptr %p, @s_super\n"
            "  %z0 = zext i8 %a to i32\n"
            "  %z1 = zext i8 %b to i32\n"
            "  %z2 = zext i1 %c1 to i32\n"
            "  %z3 = trunc i64 %i2 to i32\n"
            "  %z4 = zext i1 %c2 to i32\n"
            "  %z5 = zext i1 %c3 to i32\n"
            "  %t1 = add i32 %z0, %z1\n"
            "  %t2 = add i32 %t1, %z2\n"
            "  %t3 = add i32 %t2, %z3\n"
            "  %t4 = add i32 %t3, %z4\n"
            "  %t5 = add i32 %t4, %z5\n"
            "  ret i32 %t5\n"
            "}\n"
        )
        source = self.assemble("tail_extra_guards", ir)
        result, output = self.run_pass("tail-merge-strings", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["merged_cstrings"], summary)
        self.assertEqual(0, summary["merged_byte_arrays"], summary)
        cleaned = self.cleaned_ir(output)
        for kept in ("@s_as1 =", "@s_noalign =", "@s_gep_cmp =", "@s_gep_p2i =", "@s_sel_cmp =", "@s_phi_cmp ="):
            self.assertIn(kept, cleaned)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class OverlayPointerConstantsTests(LlvmCase):
    def text(self, bitcode: pathlib.Path) -> str:
        return subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(bitcode), "-o", "-"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout

    def test_overlaid_pointer_constants_and_hole_filled_entries_read_back_identical(self) -> None:
        ir = (
            '@str_a = private unnamed_addr constant [6 x i8] c"alpha\\00", align 1\n'
            '@str_b = private unnamed_addr constant [5 x i8] c"beta\\00", align 1\n'
            '@str_c = private unnamed_addr constant [6 x i8] c"gamma\\00", align 1\n'
            '@str_d = private unnamed_addr constant [6 x i8] c"delta\\00", align 1\n'
            # Sparse structs with large undef holes plus relocated pointers.
            '@msg_a = internal unnamed_addr constant { ptr, i64, [96 x i8], i64 } '
            '{ ptr @str_a, i64 5, [96 x i8] undef, i64 11 }, align 8\n'
            '@msg_b = internal unnamed_addr constant { [16 x i8], ptr, i64, [80 x i8], i64 } '
            '{ [16 x i8] undef, ptr @str_b, i64 4, [80 x i8] undef, i64 22 }, align 8\n'
            # Dense small pointer struct (0 undef) that fits inside the undef hole.
            '@dense_pair = internal unnamed_addr constant { ptr, i64, ptr, i64 } '
            '{ ptr @str_c, i64 5, ptr @str_d, i64 5 }, align 8\n'
            # Sparse struct pointing to another overlaid constant.
            '@outer = internal unnamed_addr constant { ptr, [88 x i8], i64 } '
            '{ ptr @msg_a, [88 x i8] undef, i64 33 }, align 8\n'
            "define internal i32 @check_all() minsize {\n"
            "  %pa = load ptr, ptr @msg_a, align 8\n"
            "  %la = load i64, ptr getelementptr inbounds (i8, ptr @msg_a, i64 8), align 8\n"
            "  %ta = load i64, ptr getelementptr inbounds (i8, ptr @msg_a, i64 112), align 8\n"
            "  %ca = load i8, ptr %pa, align 1\n"
            "  %pb = load ptr, ptr getelementptr inbounds (i8, ptr @msg_b, i64 16), align 8\n"
            "  %lb = load i64, ptr getelementptr inbounds (i8, ptr @msg_b, i64 24), align 8\n"
            "  %tb = load i64, ptr getelementptr inbounds (i8, ptr @msg_b, i64 112), align 8\n"
            "  %cb = load i8, ptr %pb, align 1\n"
            "  %pc = load ptr, ptr @dense_pair, align 8\n"
            "  %pd = load ptr, ptr getelementptr inbounds (i8, ptr @dense_pair, i64 16), align 8\n"
            "  %cc = load i8, ptr %pc, align 1\n"
            "  %cd = load i8, ptr %pd, align 1\n"
            "  %po = load ptr, ptr @outer, align 8\n"
            "  %po_str = load ptr, ptr %po, align 8\n"
            "  %co = load i8, ptr %po_str, align 1\n"
            "  %to = load i64, ptr getelementptr inbounds (i8, ptr @outer, i64 96), align 8\n"
            "  %ok1 = icmp eq i8 %ca, 97\n"
            "  %ok2 = icmp eq i8 %cb, 98\n"
            "  %ok3 = icmp eq i8 %cc, 103\n"
            "  %ok4 = icmp eq i8 %cd, 100\n"
            "  %ok5 = icmp eq i8 %co, 97\n"
            "  %s1 = add i64 %la, %lb\n"
            "  %s2 = add i64 %ta, %tb\n"
            "  %s3 = add i64 %s1, %s2\n"
            "  %s4 = add i64 %s3, %to\n"
            "  %ok6 = icmp eq i64 %s4, 75\n"
            "  %a1 = and i1 %ok1, %ok2\n"
            "  %a2 = and i1 %ok3, %ok4\n"
            "  %a3 = and i1 %ok5, %ok6\n"
            "  %a4 = and i1 %a1, %a2\n"
            "  %ok = and i1 %a4, %a3\n"
            "  %res = select i1 %ok, i32 0, i32 1\n"
            "  ret i32 %res\n"
            "}\n"
            "define i32 @main() minsize {\n"
            "  %r = call i32 @check_all()\n"
            "  ret i32 %r\n"
            "}\n"
        )
        source = self.assemble("ptr_overlay_ok", ir)
        result, output = self.run_pass("overlay-pointer-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual("overlay-pointer-constants", summary["pass"])
        self.assertEqual(4, summary["members"], summary)
        self.assertEqual(1, summary["hole_filled"], summary)
        self.assertGreater(summary["saved_bytes"], 100, summary)
        self.assertLess(summary["blob_bytes"], summary["member_bytes"], summary)

        cleaned = self.cleaned_ir(output)
        self.assertIn("@pgso.overlaid_ptr_constants = internal unnamed_addr constant <{", cleaned)
        for name in ("@msg_a = internal unnamed_addr alias", "@msg_b = internal unnamed_addr alias",
                     "@dense_pair = internal unnamed_addr alias", "@outer = internal unnamed_addr alias"):
            self.assertIn(name, cleaned)
        folded = self.root / "ptr_overlay_folded.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=instsimplify", str(output), "-o", str(folded)], check=True)
        self.assertIn("ret i32 0", self.text(folded))

        # Compile and execute natively when llc and zig are available so real
        # relocations are resolved and checked on the host.
        zig = shutil.which("zig")
        llc = LLVM_BIN / "llc"
        if zig and llc.is_file():
            native_src = self.root / "ptr_overlay_native.ll"
            native_src.write_text(ir)
            native_bc = self.root / "ptr_overlay_native.bc"
            subprocess.run([str(LLVM_BIN / "llvm-as"), str(native_src), "-o", str(native_bc)], check=True)
            nr, native_out = self.run_pass("overlay-pointer-constants", native_bc)
            self.assertEqual(0, nr.returncode, nr.stderr)
            native_clean = self.root / "ptr_overlay_native.clean.bc"
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(native_out), "-o", str(native_clean)],
                check=True,
            )
            obj = self.root / "ptr_overlay_native.o"
            exe = self.root / "ptr_overlay_native"
            subprocess.run([str(llc), "-O2", "-filetype=obj", str(native_clean), "-o", str(obj)], check=True)
            subprocess.run([zig, "cc", str(obj), "-o", str(exe)], check=True)
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(0, run.returncode, f"stdout={run.stdout!r} stderr={run.stderr!r}")

    def test_hot_address_used_placed_unaligned_and_writable_relocated_data_are_never_moved(self) -> None:
        ir = (
            '@sym = private unnamed_addr constant [4 x i8] c"xyz\\00", align 1\n'
            '@hot_direct = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 1 }, align 8\n'
            '@hot_indirect = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 2 }, align 8\n'
            '@hot_holder = internal constant { ptr } { ptr @hot_indirect }, align 8\n'
            '@writable_reloc = internal unnamed_addr global { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 3 }, align 8\n'
            '@compared = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 4 }, align 8\n'
            '@p2i = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 5 }, align 8\n'
            '@significant = internal constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 6 }, align 8\n'
            '@placed = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 7 }, section "__DATA_CONST,__fx", align 8\n'
            '@used_one = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 8 }, align 8\n'
            '@aliased = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 9 }, align 8\n'
            '@alias_of_aliased = internal alias { ptr, [96 x i8], i64 }, ptr @aliased\n'
            '@unaligned_ptr = internal unnamed_addr constant <{ i32, ptr, [96 x i8] }> <{ i32 1, ptr @sym, [96 x i8] undef }>, align 8\n'
            '@as1_ptr = internal unnamed_addr addrspace(1) constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 10 }, align 8\n'
            '@__zig_error_name_table = internal unnamed_addr constant { ptr, [96 x i8], i64 } { ptr @sym, [96 x i8] undef, i64 11 }, align 8\n'
            '@float_leaf = internal unnamed_addr constant { ptr, double, [96 x i8] } { ptr @sym, double 1.5, [96 x i8] undef }, align 8\n'
            '@llvm.used = appending global [1 x ptr] [ptr @used_one], section "llvm.metadata"\n'
            "declare void @sink(ptr)\n"
            "declare void @sink_as1(ptr addrspace(1))\n"
            "define void @hot_fn() {\n"
            "  call void @sink(ptr @hot_direct)\n"
            "  call void @sink(ptr @hot_holder)\n"
            "  ret void\n"
            "}\n"
            "define i64 @cold_fn(ptr %p) minsize {\n"
            "  call void @sink(ptr @writable_reloc)\n"
            "  call void @sink(ptr @significant)\n"
            "  call void @sink(ptr @placed)\n"
            "  call void @sink(ptr @used_one)\n"
            "  call void @sink(ptr @alias_of_aliased)\n"
            "  call void @sink(ptr @unaligned_ptr)\n"
            "  call void @sink_as1(ptr addrspace(1) @as1_ptr)\n"
            "  call void @sink(ptr @__zig_error_name_table)\n"
            "  call void @sink(ptr @float_leaf)\n"
            "  %cmp = icmp eq ptr %p, @compared\n"
            "  %iv = ptrtoint ptr @p2i to i64\n"
            "  %z = zext i1 %cmp to i64\n"
            "  %sum = add i64 %iv, %z\n"
            "  ret i64 %sum\n"
            "}\n"
        )
        source = self.assemble("ptr_overlay_skip", ir)
        result, output = self.run_pass("overlay-pointer-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["members"], summary)
        self.assertEqual(0, summary["saved_bytes"], summary)
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@pgso.overlaid_ptr_constants", cleaned)
        for kept in (
            "@hot_direct = internal",
            "@hot_indirect = internal",
            "@writable_reloc = internal",
            "@compared = internal",
            "@p2i = internal",
            "@significant = internal",
            "@placed = internal",
            "@used_one = internal",
            "@aliased = internal",
            "@unaligned_ptr = internal",
            "@as1_ptr = internal",
            "@__zig_error_name_table = internal",
            "@float_leaf = internal",
        ):
            self.assertIn(kept, cleaned)

    def test_single_sparse_constant_without_savings_is_untouched(self) -> None:
        ir = (
            '@sym = private unnamed_addr constant [4 x i8] c"abc\\00", align 1\n'
            '@only_one = internal unnamed_addr constant { ptr, [64 x i8] } { ptr @sym, [64 x i8] undef }\n'
            "declare void @sink(ptr)\n"
            "define void @cold_fn() minsize {\n"
            "  call void @sink(ptr @only_one)\n"
            "  ret void\n"
            "}\n"
        )
        source = self.assemble("ptr_overlay_single", ir)
        result, output = self.run_pass("overlay-pointer-constants", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(0, summary["members"], summary)
        self.assertEqual(0, summary["saved_bytes"], summary)
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@pgso.overlaid_ptr_constants", cleaned)
        self.assertIn("@only_one = internal unnamed_addr constant", cleaned)

    def test_large_pointer_constant_module_packs_quickly_without_quadratic_blowup(self) -> None:
        import time

        n_sparse = 800
        n_dense = 1600
        parts = ["declare void @sink(ptr)\n"]
        for i in range(n_sparse):
            parts.append(f'@t_{i} = private unnamed_addr constant [4 x i8] c"a{i % 10}b\\00", align 1\n')
            parts.append(
                f'@sp_{i} = internal unnamed_addr constant {{ ptr, i64, [112 x i8], [256 x i8], i64 }} '
                f'{{ ptr @t_{i}, i64 {i + 1}, [112 x i8] zeroinitializer, [256 x i8] undef, i64 {i + 1000} }}, align 8\n'
            )
        for j in range(n_dense):
            parts.append(
                f'@dn_{j} = internal unnamed_addr constant {{ ptr, i64, ptr, i64 }} '
                f'{{ ptr @t_{j % n_sparse}, i64 {j + 1}, ptr @t_{(j + 1) % n_sparse}, i64 {j + 2} }}, align 8\n'
            )
        parts.append("define void @cold_all() minsize {\n")
        for i in range(n_sparse):
            parts.append(f"  call void @sink(ptr @sp_{i})\n")
        for j in range(n_dense):
            parts.append(f"  call void @sink(ptr @dn_{j})\n")
        parts.append("  ret void\n}\n")
        source = self.assemble("ptr_overlay_scale", "".join(parts))

        t0 = time.monotonic()
        result, output = self.run_pass("overlay-pointer-constants", source)
        elapsed = time.monotonic() - t0

        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        self.assertGreaterEqual(summary["members"], n_sparse + n_dense // 2, summary)
        self.assertGreaterEqual(summary["hole_filled"], n_dense // 2, summary)
        self.assertGreater(summary["saved_bytes"], 100_000, summary)
        self.assertLess(elapsed, 3.0, f"overlay-pointer-constants took {elapsed:.2f}s (expected <3.0s)")
        subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(output), "-o", str(self.root / "scale_clean.bc")],
            check=True,
        )

    def test_compress_cold_rodata_then_overlay_pointer_constants_preserves_string_compression_disjoint_sets_and_exclusions(
        self,
    ) -> None:
        msg_a = ("cold pointer-table diagnostic message alpha " * 12) + "\x00"
        msg_b = ("cold pointer-table diagnostic message beta  " * 12) + "\x00"
        crash_msg = ("fatal crash diagnostic string must remain plain " * 10) + "\x00"
        sig_msg = ("signal handler message must remain plain " * 10) + "\x00"

        def ir_str(s: str) -> str:
            return s.replace("\x00", "\\00")

        ir = (
            "define void @__pgso_inflate_once_ro("
            "ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {\n"
            "  ret void\n"
            "}\n"
            "declare void @sink(ptr)\n"
            "declare i32 @sigaction(i32, ptr, ptr)\n"
            f'@cold_via_ptr_a = private unnamed_addr constant [{len(msg_a)} x i8] c"{ir_str(msg_a)}", align 1\n'
            f'@cold_via_ptr_b = private unnamed_addr constant [{len(msg_b)} x i8] c"{ir_str(msg_b)}", align 1\n'
            f'@crash_str = private unnamed_addr constant [{len(crash_msg)} x i8] c"{ir_str(crash_msg)}", align 1\n'
            f'@sig_str = private unnamed_addr constant [{len(sig_msg)} x i8] c"{ir_str(sig_msg)}", align 1\n'
            '@ptr_table_a = internal unnamed_addr constant { ptr, i64, [96 x i8] } '
            '{ ptr @cold_via_ptr_a, i64 11, [96 x i8] undef }, align 8\n'
            '@ptr_table_b = internal unnamed_addr constant { [64 x i8], ptr, i64 } '
            '{ [64 x i8] undef, ptr @cold_via_ptr_b, i64 22 }, align 8\n'
            '@sig_action_cfg = internal unnamed_addr constant { ptr, i64 } '
            '{ ptr @my_signal_handler, i64 0 }, align 8\n'
            "define void @cold_reader() minsize {\n"
            "  call void @sink(ptr @ptr_table_a)\n"
            "  call void @sink(ptr @ptr_table_b)\n"
            "  ret void\n"
            "}\n"
            "define void @core.app.crash_panic.saveReport() minsize {\n"
            "  call void @sink(ptr @crash_str)\n"
            "  ret void\n"
            "}\n"
            "define void @my_signal_handler(i32 %sig) minsize {\n"
            "  call void @sink(ptr @sig_str)\n"
            "  ret void\n"
            "}\n"
            "define void @install_signal() {\n"
            "  %r = call i32 @sigaction(i32 2, ptr @sig_action_cfg, ptr null)\n"
            "  ret void\n"
            "}\n"
        )
        source = self.assemble("ptr_and_compress_order", ir)

        # Pipeline order: compress-cold-rodata FIRST, then overlay-pointer-constants.
        r_comp, comp_bc = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, r_comp.returncode, r_comp.stderr)
        comp_sum = json.loads(r_comp.stdout)
        self.assertEqual(2, comp_sum["items"], comp_sum)
        self.assertEqual(2, comp_sum["strings"], comp_sum)
        self.assertGreater(comp_sum["saved_bytes"], 500, comp_sum)

        r_ov, final_bc = self.run_pass("overlay-pointer-constants", comp_bc)
        self.assertEqual(0, r_ov.returncode, r_ov.stderr)
        ov_sum = json.loads(r_ov.stdout)
        self.assertEqual(2, ov_sum["members"], ov_sum)
        self.assertGreater(ov_sum["saved_bytes"], 0, ov_sum)

        cleaned = self.root / "order_clean.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(final_bc), "-o", str(cleaned)], check=True)
        ir_text = self.text(cleaned)
        # (a) Disjoint sets: cold_via_ptr_a/b were compressed (removed), ptr_table_a/b are overlaid aliases.
        self.assertNotIn("@cold_via_ptr_a = ", ir_text)
        self.assertNotIn("@cold_via_ptr_b = ", ir_text)
        self.assertIn("@ptr_table_a = internal unnamed_addr alias", ir_text)
        self.assertIn("@ptr_table_b = internal unnamed_addr alias", ir_text)
        self.assertIn("@pgso.overlaid_ptr_constants = internal unnamed_addr constant", ir_text)
        self.assertIn("@pgso.cold_rodata.0 = internal global", ir_text)
        # (c) Crash and signal handler strings stay plain and unguarded.
        self.assertIn("@crash_str = private unnamed_addr constant", ir_text)
        self.assertIn("@sig_str = private unnamed_addr constant", ir_text)
        crash_body = ir_text.split("define void @core.app.crash_panic.saveReport()")[1].split("}")[0]
        sig_body = ir_text.split("define void @my_signal_handler(")[1].split("}")[0]
        self.assertNotIn("pgso.ensure_cold_rodata", crash_body)
        self.assertNotIn("pgso.ensure_cold_rodata", sig_body)

        # Old wrong order: overlay-pointer-constants BEFORE compress-cold-rodata blocks
        # compression of cold_via_ptr_a/b (via GlobalAlias), while still never compressing
        # pgso.overlaid_ptr_constants itself.
        r_ov_old, ov_old_bc = self.run_pass("overlay-pointer-constants", source)
        self.assertEqual(0, r_ov_old.returncode, r_ov_old.stderr)
        r_comp_old, comp_old_bc = self.run_pass("compress-cold-rodata", ov_old_bc)
        self.assertEqual(0, r_comp_old.returncode, r_comp_old.stderr)
        comp_old_sum = json.loads(r_comp_old.stdout)
        self.assertEqual(0, comp_old_sum["items"], comp_old_sum)
        old_ir = self.text(comp_old_bc)
        self.assertIn("@pgso.overlaid_ptr_constants = internal unnamed_addr constant", old_ir)


class IrSizeJsonOutputTests(unittest.TestCase):
    def test_a_name_in_the_summary_cannot_start_a_legacy_workflow_command(self) -> None:
        # The pipeline copies this script's stdout
        # to the CI log, and dropped-outputs puts bitcode function names in
        # its JSON summary, which json.dumps leaves with "##[" in it.
        import contextlib
        import io
        from unittest import mock

        from scripts.pgso import ir_size

        summary = {"instances": ["f ##[add-mask]secret", "g\n::error::forged ##[error]x"], "count": 2}
        stdout = io.StringIO()
        with mock.patch.object(ir_size, "Llvm", lambda path: object()), mock.patch.object(ir_size, "dropped_outputs", lambda llvm, source: summary):
            with contextlib.redirect_stdout(stdout):
                self.assertEqual(0, ir_size.main(["--libllvm", "lib.so", "dropped-outputs", "in.bc"]))
        shown = stdout.getvalue()
        self.assertNotIn("##[", shown)
        self.assertEqual(1, len(shown.splitlines()), shown)
        self.assertEqual(summary, json.loads(shown))


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class CompressColdRodataTests(LlvmCase):
    INFLATE_RO_STUB = (
        "define void @__pgso_inflate_once_ro("
        "ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {\n"
        "  ret void\n"
        "}\n"
    )

    def _compressible_str(self, name: str, tag: str, repeats: int = 16) -> tuple[str, int]:
        body = (f"{tag}_repeated_cold_message_payload_0123456789_" * repeats)
        decl = f'@{name} = internal unnamed_addr constant [{len(body) + 1} x i8] c"{body}\\00", align 1\n'
        return decl, len(body) + 1

    def test_table_referenced_string_read_by_unguarded_or_hot_function_is_excluded(self) -> None:
        s_hot, _ = self._compressible_str("s_tbl_hot", "hot_table")
        s_excl, _ = self._compressible_str("s_tbl_excl", "excl_table")
        s_cold, _ = self._compressible_str("s_tbl_cold", "cold_table")
        s_writ, _ = self._compressible_str("s_tbl_writ", "writ_table")
        ir = (
            self.INFLATE_RO_STUB
            + s_hot
            + s_excl
            + s_cold
            + s_writ
            + "@tbl_hot = internal constant [1 x ptr] [ptr @s_tbl_hot], align 8\n"
            + "@tbl_excl = internal constant [1 x ptr] [ptr @s_tbl_excl], align 8\n"
            + "@tbl_cold = internal constant [1 x ptr] [ptr @s_tbl_cold], align 8\n"
            + "@tbl_writ = internal global [1 x ptr] [ptr @s_tbl_writ], align 8\n"
            + "define ptr @hot_reader() {\n"
            + "  %p = load ptr, ptr @tbl_hot, align 8\n"
            + "  ret ptr %p\n"
            + "}\n"
            + "define internal ptr @cold_also_hot() minsize {\n"
            + "  %p = load ptr, ptr @tbl_hot, align 8\n"
            + "  ret ptr %p\n"
            + "}\n"
            + "define internal ptr @excluded_reader() minsize {\n"
            + "  %p = load ptr, ptr @tbl_excl, align 8\n"
            + "  ret ptr %p\n"
            + "}\n"
            + "define internal ptr @cold_only_reader() minsize {\n"
            + "  %p = load ptr, ptr @tbl_cold, align 8\n"
            + "  ret ptr %p\n"
            + "}\n"
            + "define internal ptr @cold_writable_reader() minsize {\n"
            + "  %p = load ptr, ptr @tbl_writ, align 8\n"
            + "  ret ptr %p\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  %a = call ptr @hot_reader()\n"
            + "  %b = call ptr @cold_also_hot()\n"
            + "  %c = call ptr @excluded_reader()\n"
            + "  %d = call ptr @cold_only_reader()\n"
            + "  %e = call ptr @cold_writable_reader()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        excl = self.root / "exclude.txt"
        excl.write_text("excluded_reader\n", encoding="utf-8")
        source = self.assemble("table_exclusion", ir)
        result, output = self.run_pass(
            "compress-cold-rodata",
            source,
            extra_args=["--exclude-functions", str(excl)],
        )
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["chunks"], summary)
        self.assertEqual(1, summary["items"], summary)
        cleaned = self.cleaned_ir(output)
        self.assertIn("@s_tbl_hot =", cleaned)
        self.assertIn("@s_tbl_excl =", cleaned)
        self.assertIn("@s_tbl_writ =", cleaned)
        self.assertNotIn("@s_tbl_cold =", cleaned)
        self.assertIn("call void @pgso.ensure_cold_rodata.0()", cleaned)

    def test_newly_added_sigaction_handler_crash_panic_and_post_fork_stay_plain(self) -> None:
        s_sig, _ = self._compressible_str("s_sig", "new_sig_handler")
        s_crash, _ = self._compressible_str("s_crash", "crash_handler")
        s_crash_cal, _ = self._compressible_str("s_crash_cal", "crash_callee")
        s_panic, _ = self._compressible_str("s_panic", "default_panic")
        s_fork, _ = self._compressible_str("s_fork", "post_fork_fn")
        s_fork_cal, _ = self._compressible_str("s_fork_cal", "post_fork_callee")
        s_cold, _ = self._compressible_str("s_cold", "normal_cold_fn")
        ir = (
            self.INFLATE_RO_STUB
            + s_sig
            + s_crash
            + s_crash_cal
            + s_panic
            + s_fork
            + s_fork_cal
            + s_cold
            + "declare i32 @posix.sigaction(i32, ptr, ptr)\n"
            + "declare i32 @fork()\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @brand_new_custom_sig_handler(i32 %sig) minsize {\n"
            + "  call void @sink(ptr @s_sig)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_new_sig() minsize {\n"
            + "  %act = alloca { ptr, i64 }, align 8\n"
            + "  store ptr @brand_new_custom_sig_handler, ptr %act, align 8\n"
            + "  %r = call i32 @posix.sigaction(i32 28, ptr %act, ptr null)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @crash_helper_callee() minsize {\n"
            + "  call void @sink(ptr @s_crash_cal)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @core.app.crash_panic.saveCrash() minsize {\n"
            + "  call void @sink(ptr @s_crash)\n"
            + "  call void @crash_helper_callee()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @debug.defaultPanic() minsize {\n"
            + "  call void @sink(ptr @s_panic)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @post_fork_callee() minsize {\n"
            + "  call void @sink(ptr @s_fork_cal)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @spawn_child_wrapper() minsize {\n"
            + "  %pid = call i32 @fork()\n"
            + "  call void @sink(ptr @s_fork)\n"
            + "  call void @post_fork_callee()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @normal_cold_fn() minsize {\n"
            + "  call void @sink(ptr @s_cold)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @install_new_sig()\n"
            + "  call void @core.app.crash_panic.saveCrash()\n"
            + "  call void @debug.defaultPanic()\n"
            + "  call void @spawn_child_wrapper()\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("auto_exclusions", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["items"], summary)
        self.assertGreaterEqual(summary["excluded_auto_signal"], 1, summary)
        self.assertGreaterEqual(summary["excluded_auto_fork"], 1, summary)
        cleaned = self.cleaned_ir(output)
        for kept in ("@s_sig =", "@s_crash =", "@s_crash_cal =", "@s_panic =", "@s_fork =", "@s_fork_cal ="):
            self.assertIn(kept, cleaned)
        self.assertNotIn("@s_cold =", cleaned)

    def test_inflater_indirect_vtable_callee_stays_plain(self) -> None:
        s_vt, _ = self._compressible_str("s_vtable_callee", "vtable_decompress_lut")
        s_cold, _ = self._compressible_str("s_normal_cold", "normal_cold_message")
        ir = (
            s_vt
            + s_cold
            + "@decomp_vtable = internal constant { ptr } { ptr @vtable_stream_fn }, align 8\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @vtable_stream_fn() minsize {\n"
            + "  call void @sink(ptr @s_vtable_callee)\n"
            + "  ret void\n"
            + "}\n"
            + "define void @__pgso_inflate_once_ro("
            + "ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {\n"
            + "  %fp = load ptr, ptr @decomp_vtable, align 8\n"
            + "  call void %fp()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @normal_cold_fn() minsize {\n"
            + "  call void @sink(ptr @s_normal_cold)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("vtable_inflate_exclusion", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["items"], summary)
        cleaned = self.cleaned_ir(output)
        self.assertIn("@s_vtable_callee =", cleaned)
        self.assertNotIn("@s_normal_cold =", cleaned)
        vtable_body = cleaned.split("define internal void @vtable_stream_fn", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata", vtable_body)

    def test_debug_trace_packed_templates_guard_sink_instead_of_callers(self) -> None:
        s_trace, _ = self._compressible_str("s_trace_tmpl", "debug_trace_packed_template")
        ir = (
            self.INFLATE_RO_STUB
            + s_trace
            + "declare void @sink(ptr)\n"
            + "define internal void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr %w) minsize {\n"
            + "  call void @sink(ptr %t)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @core.shared.debug_trace.emitPackedLog0(ptr %t) minsize {\n"
            + "  call void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr null)\n"
            + "  ret void\n"
            + "}\n"
            + "define void @hot_caller() {\n"
            + "  call void @core.shared.debug_trace.emitPackedLog0(ptr @s_trace_tmpl)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @hot_caller()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("debug_trace_sink", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["items"], summary)
        self.assertEqual(1, summary["guard_calls"], summary)
        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@s_trace_tmpl =", cleaned)
        hot_body = cleaned.split("define void @hot_caller()", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata", hot_body)
        sink_body = cleaned.split("define internal void @core.shared.debug_trace.emitPackedLogWords", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("call void @pgso.ensure_cold_rodata.0()", sink_body)

    def test_ncd_guard_placed_inside_conditional_branch_and_dominates_phi_uses(self) -> None:
        s_br, _ = self._compressible_str("s_br", "branch_only")
        s_pa, _ = self._compressible_str("s_pa", "phi_left_arm")
        s_pb, _ = self._compressible_str("s_pb", "phi_right_arm")
        ir = (
            self.INFLATE_RO_STUB
            + s_br
            + s_pa
            + s_pb
            + "declare void @sink(ptr)\n"
            + "define internal i32 @branchy_cold(i1 %enabled) minsize {\n"
            + "entry:\n"
            + "  br i1 %enabled, label %then, label %else\n"
            + "then:\n"
            + "  call void @sink(ptr @s_br)\n"
            + "  ret i32 1\n"
            + "else:\n"
            + "  ret i32 0\n"
            + "}\n"
            + "define internal ptr @phi_cold(i1 %cond) minsize {\n"
            + "entry:\n"
            + "  br i1 %cond, label %left, label %right\n"
            + "left:\n"
            + "  br label %merge\n"
            + "right:\n"
            + "  br label %merge\n"
            + "merge:\n"
            + "  %p = phi ptr [ @s_pa, %left ], [ @s_pb, %right ]\n"
            + "  ret ptr %p\n"
            + "}\n"
            + "define i32 @main(i1 %a) {\n"
            + "  %r = call i32 @branchy_cold(i1 %a)\n"
            + "  %p = call ptr @phi_cold(i1 %a)\n"
            + "  ret i32 %r\n"
            + "}\n"
        )
        source = self.assemble("ncd_placement", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        cleaned = self.cleaned_ir(output)
        # In branchy_cold, ensure call must appear after `then:` and NOT in `entry:`.
        branchy_body = cleaned.split("define internal i32 @branchy_cold", 1)[1].split("\n}\n", 1)[0]
        entry_part, after_then = branchy_body.split("then:", 1)
        self.assertNotIn("pgso.ensure_cold_rodata", entry_part)
        self.assertIn("call void @pgso.ensure_cold_rodata.0()", after_then)
        # In phi_cold, guards must appear inside `left:` and `right:` (each
        # dominating its PHI incoming edge without hoisting to `entry:`).
        phi_body = cleaned.split("define internal ptr @phi_cold", 1)[1].split("\n}\n", 1)[0]
        phi_entry, phi_rest = phi_body.split("left:", 1)
        phi_left, phi_right = phi_rest.split("right:", 1)
        phi_right_only = phi_right.split("merge:", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata", phi_entry)
        self.assertIn("call void @pgso.ensure_cold_rodata.0()", phi_left)
        self.assertIn("call void @pgso.ensure_cold_rodata.0()", phi_right_only)

    def test_chunking_splits_modules_and_sets_target_zerofill_section(self) -> None:
        sa, _ = self._compressible_str("s_mod_a", "module_alpha", repeats=14)
        sb, _ = self._compressible_str("s_mod_b", "module_beta_", repeats=14)
        body = (
            self.INFLATE_RO_STUB
            + sa
            + sb
            + "declare void @sink(ptr)\n"
            + "define internal void @alpha.sub.fn() minsize {\n"
            + "  call void @sink(ptr @s_mod_a)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @beta.sub.fn() minsize {\n"
            + "  call void @sink(ptr @s_mod_b)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @alpha.sub.fn()\n"
            + "  call void @beta.sub.fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        for tag, triple, expected_sec, expected_align in (
            ("darwin", "arm64-apple-macosx15.0.0", '__DATA,__pgso_rodata,zerofill', "align 16384"),
            ("linux", "aarch64-unknown-linux-gnu", ".bss.pgso_rodata", "align 65536"),
        ):
            with self.subTest(target=tag):
                ll = self.root / f"chunks_{tag}.ll"
                source = self.root / f"chunks_{tag}.bc"
                ll.write_text(f'target triple = "{triple}"\n{body}', encoding="utf-8")
                subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll), "-o", str(source)], check=True)
                result, output = self.run_pass(
                    "compress-cold-rodata",
                    source,
                    extra_args=["--max-chunk-bytes", "512"],
                )
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertEqual(2, summary["chunks"], summary)
                cleaned = self.cleaned_ir(output)
                self.assertIn("@pgso.cold_rodata.0 =", cleaned)
                self.assertIn("@pgso.cold_rodata.1 =", cleaned)
                self.assertIn(f'section "{expected_sec}"', cleaned)
                self.assertIn(expected_align, cleaned)

    def test_cold_rodata_page_align_uses_4096_on_elf_x86_64(self) -> None:
        from scripts.pgso import ir_size

        self.assertEqual(16384, ir_size.COLD_RODATA_PAGE_ALIGN_DARWIN)
        self.assertEqual(65536, ir_size.COLD_RODATA_PAGE_ALIGN_ELF)
        self.assertEqual(4096, ir_size.COLD_RODATA_PAGE_ALIGN_ELF_X86_64)
        msg, _ = self._compressible_str("s_msg", "cold_page_align_payload", repeats=14)
        body = (
            self.INFLATE_RO_STUB
            + msg
            + "declare void @sink(ptr)\n"
            + "define void @cold_reader() minsize {\n"
            + "  call void @sink(ptr @s_msg)\n"
            + "  ret void\n}\n"
        )
        for triple, expected_align in (
            ("x86_64-unknown-linux-musl", 4096),
            ("aarch64-unknown-linux-musl", 65536),
            ("x86_64-apple-macosx15.0.0", 16384),
        ):
            with self.subTest(triple=triple):
                ll = self.root / f"ro_align_{triple}.ll"
                source = self.root / f"ro_align_{triple}.bc"
                ll.write_text(f'target triple = "{triple}"\n{body}', encoding="utf-8")
                subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll), "-o", str(source)], check=True)
                result, output = self.run_pass("compress-cold-rodata", source)
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertEqual(expected_align, summary["mapped_bss_bytes"], summary)
                cleaned = self.cleaned_ir(output)
                buf_line = next(line for line in cleaned.splitlines() if line.startswith("@pgso.cold_rodata.0 ="))
                self.assertIn(f"align {expected_align}", buf_line)

    def test_end_to_end_native_inflate_ro_mprotect_and_untaken_branch(self) -> None:
        zig = shutil.which("zig")
        llvm_link = LLVM_BIN / "llvm-link"
        llc = LLVM_BIN / "llc"
        if not zig or not llvm_link.is_file() or not llc.is_file():
            self.skipTest("zig, llvm-link, or llc is not installed")
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        inflate_zig = repo_root / "src" / "core" / "shared" / "pgso_inflate.zig"

        inflate_bc = self.root / "pgso_inflate_ro.bc"
        subprocess.run(
            [
                zig,
                "build-obj",
                str(inflate_zig),
                "-OReleaseSafe",
                "-fno-emit-bin",
                f"-femit-llvm-bc={inflate_bc}",
            ],
            check=True,
            cwd=self.root,
        )
        inflate_ll = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(inflate_bc), "-o", "-"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        header = "\n".join(
            line for line in inflate_ll.splitlines()
            if line.startswith(("target datalayout =", "target triple ="))
        )

        # Build a driver with both a cold string AND a cold non-string [64 x i32] constant,
        # plus a conditional branch proving untaken branches never inflate, and a forked
        # child write probe proving the inflated page is mprotect'd read-only!
        s_decl, _ = self._compressible_str("s_cold_hello", "cold_rodata_hello", repeats=12)
        nums = ", ".join(f"i32 {i * 3 + 7}" for i in range(64))
        driver_ir = (
            f"{header}\n"
            + s_decl
            + f"@c_nums = internal unnamed_addr constant [64 x i32] [{nums}], align 4\n"
            + "declare i32 @fork()\n"
            + "declare i32 @waitpid(i32, ptr, i32)\n"
            + "declare void @_exit(i32)\n"
            + "define internal i32 @cold_branchy(i1 %do_read, ptr %out_ptr) noinline minsize {\n"
            + "entry:\n"
            + "  br i1 %do_read, label %read_it, label %skip_it\n"
            + "read_it:\n"
            + "  store ptr @s_cold_hello, ptr %out_ptr, align 8\n"
            + "  %b0 = load i8, ptr @s_cold_hello, align 1\n"
            + "  %n5 = load i32, ptr getelementptr inbounds ([64 x i32], ptr @c_nums, i64 0, i64 5), align 4\n"
            + "  %z0 = zext i8 %b0 to i32\n"
            + "  %sum = add i32 %z0, %n5\n"
            + "  ret i32 %sum\n"
            + "skip_it:\n"
            + "  ret i32 42\n"
            + "}\n"
            + "define internal i32 @probe_ro_fault(ptr %p) noinline {\n"
            + "entry:\n"
            + "  %status = alloca i32, align 4\n"
            + "  %pid = call i32 @fork()\n"
            + "  %is_child = icmp eq i32 %pid, 0\n"
            + "  br i1 %is_child, label %child, label %parent\n"
            + "child:\n"
            + "  store volatile i8 65, ptr %p, align 1\n"
            + "  call void @_exit(i32 0)\n"
            + "  unreachable\n"
            + "parent:\n"
            + "  %w = call i32 @waitpid(i32 %pid, ptr %status, i32 0)\n"
            + "  %st = load i32, ptr %status, align 4\n"
            + "  %sig = and i32 %st, 127\n"
            + "  %faulted = icmp ne i32 %sig, 0\n"
            + "  %rc = select i1 %faulted, i32 0, i32 2\n"
            + "  ret i32 %rc\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "entry:\n"
            + "  %slot = alloca ptr, align 8\n"
            + "  ; 1. Untaken branch returns 42 without inflating.\n"
            + "  %r0 = call i32 @cold_branchy(i1 false, ptr %slot)\n"
            + "  %ok0 = icmp eq i32 %r0, 42\n"
            + "  br i1 %ok0, label %step2, label %fail\n"
            + "step2:\n"
            + "  ; 2. Taken branch inflates once; 'c'(99) + (5*3+7=22) = 121.\n"
            + "  %r1 = call i32 @cold_branchy(i1 true, ptr %slot)\n"
            + "  %ok1 = icmp eq i32 %r1, 121\n"
            + "  br i1 %ok1, label %step3, label %fail\n"
            + "step3:\n"
            + "  ; 3. Verify writing to the inflated page faults (mprotect PROT_READ).\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  %rc = call i32 @probe_ro_fault(ptr %p)\n"
            + "  ret i32 %rc\n"
            + "fail:\n"
            + "  ret i32 1\n"
            + "}\n"
        )
        driver_ll = self.root / "ro_e2e_driver.ll"
        driver_bc = self.root / "ro_e2e_driver.bc"
        driver_ll.write_text(driver_ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(driver_ll), "-o", str(driver_bc)], check=True)

        linked_bc = self.root / "ro_e2e_linked.bc"
        subprocess.run([str(llvm_link), str(driver_bc), str(inflate_bc), "-o", str(linked_bc)], check=True)

        r_pass, out_bc = self.run_pass("compress-cold-rodata", linked_bc)
        self.assertEqual(0, r_pass.returncode, r_pass.stderr)
        summary = json.loads(r_pass.stdout)
        self.assertEqual(1, summary["chunks"], summary)
        self.assertEqual(1, summary["strings"], summary)
        self.assertEqual(1, summary["constants"], summary)

        final_bc = self.root / "ro_e2e_final.bc"
        subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(out_bc), "-o", str(final_bc)],
            check=True,
        )
        obj = self.root / "ro_e2e.o"
        subprocess.run([str(llc), "-filetype=obj", "-O=2", str(final_bc), "-o", str(obj)], check=True)
        exe = self.root / "ro_e2e"
        subprocess.run([zig, "cc", str(obj), "-o", str(exe)], check=True)
        run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=15)
        self.assertEqual(0, run.returncode, f"native rodata test failed: rc={run.returncode} stderr={run.stderr}")

    PATCH_PTRS_STUB = (
        "define void @__pgso_patch_ptrs(ptr %d, i64 %dl, ptr %ctx) {\n"
        "  ret void\n"
        "}\n"
    )

    def test_rejects_function_blockaddress_alias_extern_tls_addrspace_and_i32_overflow_targets(self) -> None:
        s_ok, _ = self._compressible_str("s_target_ok", "valid_data_ptr_target_", repeats=12)
        pad_ty = "[256 x i8]"
        pad_val = "[256 x i8] zeroinitializer"
        ir = (
            self.INFLATE_RO_STUB
            + self.PATCH_PTRS_STUB
            + s_ok
            + "declare void @sink(ptr)\n"
            + "@ext_undef = external global i8\n"
            + "@tls_g = internal thread_local global i64 7, align 8\n"
            + "@as1_g = internal addrspace(1) constant i64 9, align 8\n"
            + "@real_data = internal unnamed_addr constant [32 x i8] zeroinitializer, align 8\n"
            + "@data_alias = internal alias [32 x i8], ptr @real_data\n"
            + "define internal void @helper_fn() { ret void }\n"
            + "define internal void @ba_owner(i1 %c) {\n"
            + "entry:\n"
            + "  br i1 %c, label %lbl, label %done\n"
            + "lbl:\n"
            + "  ret void\n"
            + "done:\n"
            + "  ret void\n"
            + "}\n"
            # 1 eligible cold data-pointer table (valid data target + valid i32 GEP offset)
            + f"@ok_tbl = internal unnamed_addr constant {{ ptr, i64, {pad_ty} }} "
            + f"{{ ptr getelementptr (i8, ptr @s_target_ok, i64 5), i64 11, {pad_val} }}, align 8\n"
            # 9 ineligible pointer tables:
            + f"@bad_fn = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr @helper_fn, {pad_val} }}, align 8\n"
            + f"@bad_fn_gep = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr getelementptr (i8, ptr @helper_fn, i64 4), {pad_val} }}, align 8\n"
            + f"@bad_ba = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr blockaddress(@ba_owner, %lbl), {pad_val} }}, align 8\n"
            + f"@bad_alias = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr @data_alias, {pad_val} }}, align 8\n"
            + f"@bad_extern = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr @ext_undef, {pad_val} }}, align 8\n"
            + f"@bad_tls = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr @tls_g, {pad_val} }}, align 8\n"
            + f"@bad_as1 = internal unnamed_addr constant {{ ptr addrspace(1), {pad_ty} }} {{ ptr addrspace(1) @as1_g, {pad_val} }}, align 8\n"
            + f"@bad_i32_hi = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr getelementptr (i8, ptr @real_data, i64 2147483648), {pad_val} }}, align 8\n"
            + f"@bad_i32_lo = internal unnamed_addr constant {{ ptr, {pad_ty} }} {{ ptr getelementptr (i8, ptr @real_data, i64 -2147483649), {pad_val} }}, align 8\n"
            + "define void @cold_user() minsize {\n"
            + "  call void @sink(ptr @ok_tbl)\n"
            + "  call void @sink(ptr @bad_fn)\n"
            + "  call void @sink(ptr @bad_fn_gep)\n"
            + "  call void @sink(ptr @bad_ba)\n"
            + "  call void @sink(ptr @bad_alias)\n"
            + "  call void @sink(ptr @bad_extern)\n"
            + "  call void @sink(ptr @bad_tls)\n"
            + "  call void @sink(ptr @bad_as1)\n"
            + "  call void @sink(ptr @bad_i32_hi)\n"
            + "  call void @sink(ptr @bad_i32_lo)\n"
            + "  ret void\n"
            + "}\n"
        )
        source = self.assemble("cold_rodata_ptr_exclusions", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["data_pointer_tables"], summary)
        self.assertEqual(1, summary["relocations"], summary)

        cleaned = self.cleaned_ir(output)
        self.assertNotIn("@ok_tbl =", cleaned)
        self.assertIn("@pgso.cold_rodata.0.bases =", cleaned)
        for kept in ("@bad_fn =", "@bad_fn_gep =", "@bad_ba =", "@bad_alias =", "@bad_extern =", "@bad_tls =", "@bad_as1 =", "@bad_i32_hi =", "@bad_i32_lo ="):
            self.assertIn(kept, cleaned)
        bases_line = next(line for line in cleaned.splitlines() if line.startswith("@pgso.cold_rodata.0.bases ="))
        self.assertNotIn("@helper_fn", bases_line)

    def test_patch_ptrs_is_excluded_as_inflate_root_and_marked_cold(self) -> None:
        s_patch, _ = self._compressible_str("s_in_patch", "patch_internal_diagnostic_", repeats=12)
        s_other, _ = self._compressible_str("s_cold_ok", "other_cold_message_", repeats=12)
        ir = (
            self.INFLATE_RO_STUB
            + s_patch
            + s_other
            + "declare void @sink(ptr)\n"
            + "define void @__pgso_patch_ptrs(ptr %d, i64 %dl, ptr %ctx) minsize {\n"
            + "  call void @sink(ptr @s_in_patch)\n"
            + "  ret void\n"
            + "}\n"
            + "define void @cold_other() minsize {\n"
            + "  call void @sink(ptr @s_cold_ok)\n"
            + "  ret void\n"
            + "}\n"
        )
        source = self.assemble("cold_rodata_patch_root", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["items"], summary)
        self.assertGreaterEqual(summary["excluded_auto_inflate"], 2, summary)
        cleaned = self.cleaned_ir(output)
        self.assertIn("@s_in_patch =", cleaned)
        self.assertNotIn("@s_cold_ok =", cleaned)
        patch_def = next(line for line in cleaned.splitlines() if "@__pgso_patch_ptrs(" in line and line.startswith("define"))
        attr_ref = patch_def.split("#")[-1].split()[0]
        attr_line = next(line for line in cleaned.splitlines() if line.startswith(f"attributes #{attr_ref} ="))
        self.assertIn("cold", attr_line)
        self.assertIn("minsize", attr_line)
        patch_body = cleaned.split("@__pgso_patch_ptrs(")[1].split("}")[0]
        self.assertNotIn("pgso.ensure_cold_rodata", patch_body)

    def test_chained_and_cyclic_data_pointer_tables_across_chunks_guard_every_chunk_and_run_natively(self) -> None:
        zig = shutil.which("zig")
        llvm_link = LLVM_BIN / "llvm-link"
        llc = LLVM_BIN / "llc"
        if not zig or not llvm_link.is_file() or not llc.is_file():
            self.skipTest("zig, llvm-link, or llc is not installed")
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        inflate_zig = repo_root / "src" / "core" / "shared" / "pgso_inflate.zig"

        inflate_bc = self.root / "pgso_inflate_ptrs.bc"
        subprocess.run(
            [
                zig,
                "build-obj",
                str(inflate_zig),
                "-OReleaseSafe",
                "-fno-emit-bin",
                f"-femit-llvm-bc={inflate_bc}",
            ],
            check=True,
            cwd=self.root,
        )
        inflate_ll = subprocess.run(
            [str(LLVM_BIN / "llvm-dis"), str(inflate_bc), "-o", "-"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        header = "\n".join(
            line for line in inflate_ll.splitlines()
            if line.startswith(("target datalayout =", "target triple ="))
        )

        # Distinct module prefixes (`mod_a.*`, `mod_b.*`, `mod_c.*`) + small `--max-chunk-bytes`
        # force T1, T2, S and cyclic C1 <-> C2 across separate chunks.
        s_decl, _ = self._compressible_str("mod_c.str_leaf", "chained_leaf_payload_", repeats=22)
        pad_ty = "[384 x i8]"
        pad_val = "[384 x i8] zeroinitializer"
        driver_ir = (
            f"{header}\n"
            + s_decl
            + f"@mod_b.tbl_mid = internal unnamed_addr constant {{ ptr, i64, {pad_ty} }} "
            + f"{{ ptr getelementptr (i8, ptr @mod_c.str_leaf, i64 8), i64 99, {pad_val} }}, align 8\n"
            + f"@mod_a.tbl_top = internal unnamed_addr constant {{ ptr, i64, {pad_ty} }} "
            + f"{{ ptr @mod_b.tbl_mid, i64 77, {pad_val} }}, align 8\n"
            + f"@mod_d.cyc_a = internal unnamed_addr constant {{ ptr, i64, {pad_ty} }} "
            + f"{{ ptr @mod_e.cyc_b, i64 111, {pad_val} }}, align 8\n"
            + f"@mod_e.cyc_b = internal unnamed_addr constant {{ ptr, i64, {pad_ty} }} "
            + f"{{ ptr @mod_d.cyc_a, i64 222, {pad_val} }}, align 8\n"
            + "declare i32 @fork()\n"
            + "declare i32 @waitpid(i32, ptr, i32)\n"
            + "declare void @_exit(i32)\n"
            + "define internal i32 @mod_a.read_chain(ptr %out_top) noinline minsize {\n"
            + "  store ptr @mod_a.tbl_top, ptr %out_top, align 8\n"
            + "  %mid = load ptr, ptr @mod_a.tbl_top, align 8\n"
            + "  %leaf = load ptr, ptr %mid, align 8\n"
            + "  %ch = load i8, ptr %leaf, align 1\n"
            + "  %val = zext i8 %ch to i32\n"
            + "  ret i32 %val\n"
            + "}\n"
            + "define internal i32 @mod_b.touch_mid() noinline minsize {\n"
            + "  %v = load i64, ptr getelementptr inbounds ({ ptr, i64, [384 x i8] }, ptr @mod_b.tbl_mid, i64 0, i32 1), align 8\n"
            + "  %t = trunc i64 %v to i32\n"
            + "  ret i32 %t\n"
            + "}\n"
            + "define internal i32 @mod_c.touch_leaf() noinline minsize {\n"
            + "  %c = load i8, ptr @mod_c.str_leaf, align 1\n"
            + "  %z = zext i8 %c to i32\n"
            + "  ret i32 %z\n"
            + "}\n"
            + "define internal i32 @mod_d.read_cycle(ptr %out_cyc) noinline minsize {\n"
            + "  store ptr @mod_d.cyc_a, ptr %out_cyc, align 8\n"
            + "  %b = load ptr, ptr @mod_d.cyc_a, align 8\n"
            + "  %a_back = load ptr, ptr %b, align 8\n"
            + "  %same = icmp eq ptr %a_back, @mod_d.cyc_a\n"
            + "  %r = select i1 %same, i32 0, i32 3\n"
            + "  ret i32 %r\n"
            + "}\n"
            + "define internal i32 @mod_e.touch_cyc_b() noinline minsize {\n"
            + "  %v = load i64, ptr getelementptr inbounds ({ ptr, i64, [384 x i8] }, ptr @mod_e.cyc_b, i64 0, i32 1), align 8\n"
            + "  %t = trunc i64 %v to i32\n"
            + "  ret i32 %t\n"
            + "}\n"
            + "define internal i32 @probe_ro_fault(ptr %p) noinline {\n"
            + "entry:\n"
            + "  %status = alloca i32, align 4\n"
            + "  %pid = call i32 @fork()\n"
            + "  %is_child = icmp eq i32 %pid, 0\n"
            + "  br i1 %is_child, label %child, label %parent\n"
            + "child:\n"
            + "  store volatile i8 65, ptr %p, align 1\n"
            + "  call void @_exit(i32 0)\n"
            + "  unreachable\n"
            + "parent:\n"
            + "  %w = call i32 @waitpid(i32 %pid, ptr %status, i32 0)\n"
            + "  %st = load i32, ptr %status, align 4\n"
            + "  %sig = and i32 %st, 127\n"
            + "  %faulted = icmp ne i32 %sig, 0\n"
            + "  %rc = select i1 %faulted, i32 0, i32 4\n"
            + "  ret i32 %rc\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "entry:\n"
            + "  %top_slot = alloca ptr, align 8\n"
            + "  %cyc_slot = alloca ptr, align 8\n"
            + "  ; byte 8 of 'chained_leaf_payload_' is 'l' (108)\n"
            + "  %ch = call i32 @mod_a.read_chain(ptr %top_slot)\n"
            + "  %ok1 = icmp eq i32 %ch, 108\n"
            + "  br i1 %ok1, label %s2, label %fail\n"
            + "s2:\n"
            + "  %cr = call i32 @mod_d.read_cycle(ptr %cyc_slot)\n"
            + "  %ok2 = icmp eq i32 %cr, 0\n"
            + "  br i1 %ok2, label %s3, label %fail\n"
            + "s3:\n"
            + "  %p1 = load ptr, ptr %top_slot, align 8\n"
            + "  %f1 = call i32 @probe_ro_fault(ptr %p1)\n"
            + "  %ok3 = icmp eq i32 %f1, 0\n"
            + "  br i1 %ok3, label %s4, label %fail\n"
            + "s4:\n"
            + "  %p2 = load ptr, ptr %cyc_slot, align 8\n"
            + "  %f2 = call i32 @probe_ro_fault(ptr %p2)\n"
            + "  ret i32 %f2\n"
            + "fail:\n"
            + "  ret i32 1\n"
            + "}\n"
        )
        driver_ll = self.root / "ptr_chain_driver.ll"
        driver_bc = self.root / "ptr_chain_driver.bc"
        driver_ll.write_text(driver_ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(driver_ll), "-o", str(driver_bc)], check=True)

        linked_bc = self.root / "ptr_chain_linked.bc"
        subprocess.run([str(llvm_link), str(driver_bc), str(inflate_bc), "-o", str(linked_bc)], check=True)

        r_pass, out_bc = self.run_pass("compress-cold-rodata", linked_bc, extra_args=["--max-chunk-bytes", "640"])
        self.assertEqual(0, r_pass.returncode, r_pass.stderr)
        summary = json.loads(r_pass.stdout)
        self.assertGreaterEqual(summary["chunks"], 3, summary)
        self.assertEqual(4, summary["data_pointer_tables"], summary)
        self.assertEqual(1, summary["strings"], summary)

        cleaned = self.cleaned_ir(out_bc)
        import re

        # Verify reader of T1 guards every chunk reachable via T1 -> T2 -> S (>= 2 distinct chunks).
        chain_body = cleaned.split("define internal i32 @mod_a.read_chain(")[1].split("}")[0]
        chain_guards = set(re.findall(r"@pgso\.ensure_cold_rodata\.(\d+)", chain_body))
        self.assertGreaterEqual(len(chain_guards), 2, chain_body)
        # Verify reader of cyclic C1 guards both C1 and C2 chunks when split across chunks.
        cyc_body = cleaned.split("define internal i32 @mod_d.read_cycle(")[1].split("}")[0]
        cyc_guards = set(re.findall(r"@pgso\.ensure_cold_rodata\.(\d+)", cyc_body))
        self.assertGreaterEqual(len(cyc_guards), 1, cyc_body)

        final_bc = self.root / "ptr_chain_final.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(out_bc), "-o", str(final_bc)], check=True)
        obj = self.root / "ptr_chain.o"
        subprocess.run([str(llc), "-filetype=obj", "-O=2", str(final_bc), "-o", str(obj)], check=True)
        exe = self.root / "ptr_chain"
        subprocess.run([zig, "cc", str(obj), "-o", str(exe)], check=True)
        run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=15)
        self.assertEqual(0, run.returncode, f"native ptr-chain test failed: rc={run.returncode} stderr={run.stderr}")

    def test_traces_insertvalue_extractvalue_handlers_and_pthread_atfork_callbacks(self) -> None:
        s_ins, _ = self._compressible_str("s_insert_sig", "insertvalue_sigaction_handler")
        s_ext, _ = self._compressible_str("s_extract_sig", "extractvalue_signal_handler")
        s_prep, _ = self._compressible_str("s_atfork_prep", "pthread_atfork_prepare_cb")
        s_par, _ = self._compressible_str("s_atfork_parent", "pthread_atfork_parent_cb")
        s_ch, _ = self._compressible_str("s_atfork_child", "pthread_atfork_child_cb")
        s_cold, _ = self._compressible_str("s_normal_cold", "normal_compressible_cold")
        ir = (
            self.INFLATE_RO_STUB
            + s_ins
            + s_ext
            + s_prep
            + s_par
            + s_ch
            + s_cold
            + "@handler_pair = internal constant { ptr, i64 } { ptr @sig_extract_handler, i64 0 }, align 8\n"
            + "declare i32 @sigaction(i32, ptr, ptr)\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare i32 @pthread_atfork(ptr, ptr, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_insert_handler(i32 %sig) minsize {\n"
            + "  call void @sink(ptr @s_insert_sig)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @sig_extract_handler(i32 %sig) minsize {\n"
            + "  call void @sink(ptr @s_extract_sig)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @atfork_prepare() minsize {\n"
            + "  call void @sink(ptr @s_atfork_prep)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @atfork_parent() minsize {\n"
            + "  call void @sink(ptr @s_atfork_parent)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @atfork_child() minsize {\n"
            + "  call void @sink(ptr @s_atfork_child)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_handlers() minsize {\n"
            + "  %act = alloca { ptr, i64 }, align 8\n"
            + "  %s0 = insertvalue { ptr, i64 } poison, ptr @sig_insert_handler, 0\n"
            + "  %s1 = insertvalue { ptr, i64 } %s0, i64 0, 1\n"
            + "  store { ptr, i64 } %s1, ptr %act, align 8\n"
            + "  %r1 = call i32 @sigaction(i32 15, ptr %act, ptr null)\n"
            + "  %loaded = load { ptr, i64 }, ptr @handler_pair, align 8\n"
            + "  %fn_ptr = extractvalue { ptr, i64 } %loaded, 0\n"
            + "  %r2 = call ptr @signal(i32 2, ptr %fn_ptr)\n"
            + "  %r3 = call i32 @pthread_atfork(ptr @atfork_prepare, ptr @atfork_parent, ptr @atfork_child)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @normal_cold_fn() minsize {\n"
            + "  call void @sink(ptr @s_normal_cold)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @install_handlers()\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("opcode_and_atfork", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["items"], summary)
        self.assertGreaterEqual(summary["excluded_auto_signal"], 2, summary)
        self.assertGreaterEqual(summary["excluded_auto_fork"], 3, summary)
        cleaned = self.cleaned_ir(output)
        for kept in (
            "@s_insert_sig =",
            "@s_extract_sig =",
            "@s_atfork_prep =",
            "@s_atfork_parent =",
            "@s_atfork_child =",
        ):
            self.assertIn(kept, cleaned)
        self.assertNotIn("@s_normal_cold =", cleaned)

    def test_traces_atomicrmw_xchg_and_cmpxchg_handlers_and_ignores_atomicrmw_add(self) -> None:
        s_xchg_old, _ = self._compressible_str("s_xchg_old", "atomicrmw_xchg_old_sig_handler")
        s_xchg_new, _ = self._compressible_str("s_xchg_new", "atomicrmw_xchg_new_sig_handler")
        s_xchg_act, _ = self._compressible_str("s_xchg_act", "atomicrmw_xchg_sigaction_handler")
        s_xchg_global, _ = self._compressible_str("s_xchg_global", "atomicrmw_xchg_global_slot_handler")
        s_cmpxchg_old, _ = self._compressible_str("s_cmpxchg_old", "cmpxchg_old_sig_handler")
        s_cmpxchg_new, _ = self._compressible_str("s_cmpxchg_new", "cmpxchg_new_sig_handler")
        s_cmpxchg_act, _ = self._compressible_str("s_cmpxchg_act", "cmpxchg_sigaction_handler")
        s_cmpxchg_global, _ = self._compressible_str("s_cmpxchg_global", "cmpxchg_global_slot_handler")
        s_atfork_xchg_old, _ = self._compressible_str("s_atfork_xchg_old", "atfork_xchg_old_cb")
        s_atfork_xchg_new, _ = self._compressible_str("s_atfork_xchg_new", "atfork_xchg_new_cb")
        s_atfork_cx_old, _ = self._compressible_str("s_atfork_cx_old", "atfork_cmpxchg_old_cb")
        s_atfork_cx_new, _ = self._compressible_str("s_atfork_cx_new", "atfork_cmpxchg_new_cb")
        s_add_cold, _ = self._compressible_str("s_add_cold", "atomicrmw_add_non_handler_cold")
        s_normal_cold, _ = self._compressible_str("s_normal_cold", "normal_cold_after_atomics")
        ir = (
            self.INFLATE_RO_STUB
            + s_xchg_old
            + s_xchg_new
            + s_xchg_act
            + s_xchg_global
            + s_cmpxchg_old
            + s_cmpxchg_new
            + s_cmpxchg_act
            + s_cmpxchg_global
            + s_atfork_xchg_old
            + s_atfork_xchg_new
            + s_atfork_cx_old
            + s_atfork_cx_new
            + s_add_cold
            + s_normal_cold
            + "@slot_xchg = internal global ptr @sig_xchg_old, align 8\n"
            + "@slot_cmpxchg = internal global ptr @sig_cmpxchg_old, align 8\n"
            + "@slot_global_dyn = internal global ptr null, align 8\n"
            + "@slot_atfork_xchg = internal global ptr @atfork_xchg_old, align 8\n"
            + "@slot_atfork_cmpxchg = internal global ptr @atfork_cx_old, align 8\n"
            + "@counter = internal global i64 0, align 8\n"
            + "declare i32 @sigaction(i32, ptr, ptr)\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare i32 @pthread_atfork(ptr, ptr, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_xchg_old(i32 %sig) minsize {\n  call void @sink(ptr @s_xchg_old)\n  ret void\n}\n"
            + "define internal void @sig_xchg_new(i32 %sig) minsize {\n  call void @sink(ptr @s_xchg_new)\n  ret void\n}\n"
            + "define internal void @sig_xchg_act(i32 %sig) minsize {\n  call void @sink(ptr @s_xchg_act)\n  ret void\n}\n"
            + "define internal void @sig_xchg_global(i32 %sig) minsize {\n  call void @sink(ptr @s_xchg_global)\n  ret void\n}\n"
            + "define internal void @sig_cmpxchg_old(i32 %sig) minsize {\n  call void @sink(ptr @s_cmpxchg_old)\n  ret void\n}\n"
            + "define internal void @sig_cmpxchg_new(i32 %sig) minsize {\n  call void @sink(ptr @s_cmpxchg_new)\n  ret void\n}\n"
            + "define internal void @sig_cmpxchg_act(i32 %sig) minsize {\n  call void @sink(ptr @s_cmpxchg_act)\n  ret void\n}\n"
            + "define internal void @sig_cmpxchg_global(i32 %sig) minsize {\n  call void @sink(ptr @s_cmpxchg_global)\n  ret void\n}\n"
            + "define internal void @atfork_xchg_old() minsize {\n  call void @sink(ptr @s_atfork_xchg_old)\n  ret void\n}\n"
            + "define internal void @atfork_xchg_new() minsize {\n  call void @sink(ptr @s_atfork_xchg_new)\n  ret void\n}\n"
            + "define internal void @atfork_cx_old() minsize {\n  call void @sink(ptr @s_atfork_cx_old)\n  ret void\n}\n"
            + "define internal void @atfork_cx_new() minsize {\n  call void @sink(ptr @s_atfork_cx_new)\n  ret void\n}\n"
            + "define internal void @rmw_add_not_handler(i32 %sig) minsize {\n  call void @sink(ptr @s_add_cold)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_normal_cold)\n  ret void\n}\n"
            + "define internal void @publish_global_handlers() minsize {\n"
            + "  %d1 = atomicrmw xchg ptr @slot_global_dyn, ptr @sig_xchg_global seq_cst\n"
            + "  %d2 = cmpxchg ptr @slot_global_dyn, ptr null, ptr @sig_cmpxchg_global seq_cst seq_cst\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_atomic_handlers() minsize {\n"
            + "  %old_x = atomicrmw xchg ptr @slot_xchg, ptr @sig_xchg_new seq_cst\n"
            + "  %r1 = call ptr @signal(i32 2, ptr %old_x)\n"
            + "  %act_x = alloca { ptr, i64 }, align 8\n"
            + "  %d3 = atomicrmw xchg ptr %act_x, ptr @sig_xchg_act seq_cst\n"
            + "  %r2 = call i32 @sigaction(i32 15, ptr %act_x, ptr null)\n"
            + "  %pair_c = cmpxchg ptr @slot_cmpxchg, ptr null, ptr @sig_cmpxchg_new seq_cst seq_cst\n"
            + "  %old_c = extractvalue { ptr, i1 } %pair_c, 0\n"
            + "  %r3 = call ptr @signal(i32 3, ptr %old_c)\n"
            + "  %act_c = alloca { ptr, i64 }, align 8\n"
            + "  %d4 = cmpxchg ptr %act_c, ptr null, ptr @sig_cmpxchg_act seq_cst seq_cst\n"
            + "  %r4 = call i32 @sigaction(i32 1, ptr %act_c, ptr null)\n"
            + "  %dyn = load ptr, ptr @slot_global_dyn, align 8\n"
            + "  %r5 = call ptr @signal(i32 10, ptr %dyn)\n"
            + "  %af_x = atomicrmw xchg ptr @slot_atfork_xchg, ptr @atfork_xchg_new seq_cst\n"
            + "  %af_pair = cmpxchg ptr @slot_atfork_cmpxchg, ptr null, ptr @atfork_cx_new seq_cst seq_cst\n"
            + "  %af_c = extractvalue { ptr, i1 } %af_pair, 0\n"
            + "  %r6 = call i32 @pthread_atfork(ptr %af_x, ptr %af_c, ptr null)\n"
            + "  %cnt = atomicrmw add ptr @counter, i64 1 seq_cst\n"
            + "  %add_int = atomicrmw add ptr @counter, i64 ptrtoint (ptr @rmw_add_not_handler to i64) seq_cst\n"
            + "  %add_ptr = inttoptr i64 %add_int to ptr\n"
            + "  %r7 = call ptr @signal(i32 12, ptr %add_ptr)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @publish_global_handlers()\n"
            + "  call void @install_atomic_handlers()\n"
            + "  call void @rmw_add_not_handler(i32 0)\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("atomic_handler_trace", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(2, summary["items"], summary)
        self.assertEqual(8, summary["excluded_auto_signal"], summary)
        self.assertEqual(4, summary["excluded_auto_fork"], summary)
        cleaned = self.cleaned_ir(output)
        for kept in (
            "@s_xchg_old =",
            "@s_xchg_new =",
            "@s_xchg_act =",
            "@s_xchg_global =",
            "@s_cmpxchg_old =",
            "@s_cmpxchg_new =",
            "@s_cmpxchg_act =",
            "@s_cmpxchg_global =",
            "@s_atfork_xchg_old =",
            "@s_atfork_xchg_new =",
            "@s_atfork_cx_old =",
            "@s_atfork_cx_new =",
        ):
            self.assertIn(kept, cleaned)
        self.assertNotIn("@s_add_cold =", cleaned)
        self.assertNotIn("@s_normal_cold =", cleaned)

    def test_traces_gep_global_atomic_writes_by_offset_and_skips_unrelated_fields(self) -> None:
        s_ce_xchg, _ = self._compressible_str("s_ce_xchg", "gep_ce_xchg_signal_handler_payload")
        s_inst_xchg, _ = self._compressible_str("s_inst_xchg", "gep_inst_xchg_signal_handler_payload")
        s_ce_cx, _ = self._compressible_str("s_ce_cx", "gep_ce_cmpxchg_signal_handler_payload")
        s_dyn_gep, _ = self._compressible_str("s_dyn_gep", "gep_dynamic_index_signal_handler_payload")
        s_init_nested, _ = self._compressible_str("s_init_nested", "gep_init_nested_signal_handler_payload")
        s_unrelated_atomic, _ = self._compressible_str("s_unrelated_atomic", "unrelated_sibling_atomic_field_payload")
        s_unrelated_init, _ = self._compressible_str("s_unrelated_init", "unrelated_sibling_init_field_payload")
        s_normal_cold, _ = self._compressible_str("s_normal_cold", "normal_cold_after_gep_atomics_payload")
        ir = (
            self.INFLATE_RO_STUB
            + s_ce_xchg
            + s_inst_xchg
            + s_ce_cx
            + s_dyn_gep
            + s_init_nested
            + s_unrelated_atomic
            + s_unrelated_init
            + s_normal_cold
            + "@merged_state = internal global { i64, ptr, ptr, ptr, ptr } zeroinitializer, align 8\n"
            + "@dyn_table = internal global [2 x ptr] zeroinitializer, align 8\n"
            + "@init_merged = internal global { i64, ptr, ptr } { i64 0, ptr @unrelated_init_cb, ptr @sig_init_nested }, align 8\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_ce_xchg(i32 %sig) minsize {\n  call void @sink(ptr @s_ce_xchg)\n  ret void\n}\n"
            + "define internal void @sig_inst_xchg(i32 %sig) minsize {\n  call void @sink(ptr @s_inst_xchg)\n  ret void\n}\n"
            + "define internal void @sig_ce_cmpxchg(i32 %sig) minsize {\n  call void @sink(ptr @s_ce_cx)\n  ret void\n}\n"
            + "define internal void @sig_dyn_gep(i32 %sig) minsize {\n  call void @sink(ptr @s_dyn_gep)\n  ret void\n}\n"
            + "define internal void @sig_init_nested(i32 %sig) minsize {\n  call void @sink(ptr @s_init_nested)\n  ret void\n}\n"
            + "define internal void @unrelated_atomic_cb(i32 %sig) minsize {\n  call void @sink(ptr @s_unrelated_atomic)\n  ret void\n}\n"
            + "define internal void @unrelated_init_cb(i32 %sig) minsize {\n  call void @sink(ptr @s_unrelated_init)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_normal_cold)\n  ret void\n}\n"
            + "define internal void @publish_gep_handlers() minsize {\n"
            + "  %d1 = atomicrmw xchg ptr getelementptr inbounds nuw (i8, ptr @merged_state, i64 8), ptr @sig_ce_xchg seq_cst, align 8\n"
            + "  %p2 = getelementptr inbounds { i64, ptr, ptr, ptr, ptr }, ptr @merged_state, i32 0, i32 2\n"
            + "  %d2 = atomicrmw xchg ptr %p2, ptr @sig_inst_xchg seq_cst, align 8\n"
            + "  %d3 = cmpxchg ptr getelementptr inbounds nuw (i8, ptr @merged_state, i64 24), ptr null, ptr @sig_ce_cmpxchg seq_cst seq_cst, align 8\n"
            + "  %d4 = atomicrmw xchg ptr getelementptr inbounds nuw (i8, ptr @merged_state, i64 32), ptr @unrelated_atomic_cb seq_cst, align 8\n"
            + "  %d5 = atomicrmw xchg ptr getelementptr inbounds nuw (i8, ptr @dyn_table, i64 8), ptr @sig_dyn_gep seq_cst, align 8\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_gep_handlers(i64 %dyn_idx) minsize {\n"
            + "  %h1 = load atomic ptr, ptr getelementptr inbounds nuw (i8, ptr @merged_state, i64 8) seq_cst, align 8\n"
            + "  %r1 = call ptr @signal(i32 15, ptr %h1)\n"
            + "  %p2 = getelementptr inbounds { i64, ptr, ptr, ptr, ptr }, ptr @merged_state, i32 0, i32 2\n"
            + "  %h2 = load atomic ptr, ptr %p2 seq_cst, align 8\n"
            + "  %r2 = call ptr @signal(i32 2, ptr %h2)\n"
            + "  %h3 = load atomic ptr, ptr getelementptr inbounds nuw (i8, ptr @merged_state, i64 24) seq_cst, align 8\n"
            + "  %r3 = call ptr @signal(i32 3, ptr %h3)\n"
            + "  %pdyn = getelementptr inbounds ptr, ptr @dyn_table, i64 %dyn_idx\n"
            + "  %h4 = load atomic ptr, ptr %pdyn seq_cst, align 8\n"
            + "  %r4 = call ptr @signal(i32 10, ptr %h4)\n"
            + "  %pinit1 = getelementptr inbounds i8, ptr @init_merged, i64 8\n"
            + "  %pinit2 = getelementptr inbounds i8, ptr %pinit1, i64 8\n"
            + "  %h5 = load ptr, ptr %pinit2, align 8\n"
            + "  %r5 = call ptr @signal(i32 12, ptr %h5)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main(i64 %idx) {\n"
            + "  call void @publish_gep_handlers()\n"
            + "  call void @install_gep_handlers(i64 %idx)\n"
            + "  call void @unrelated_atomic_cb(i32 0)\n"
            + "  call void @unrelated_init_cb(i32 0)\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("gep_atomic_handler_trace", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(3, summary["items"], summary)
        self.assertEqual(5, summary["excluded_auto_signal"], summary)
        cleaned = self.cleaned_ir(output)
        for kept in ("@s_ce_xchg =", "@s_inst_xchg =", "@s_ce_cx =", "@s_dyn_gep =", "@s_init_nested ="):
            self.assertIn(kept, cleaned)
        for compressed in ("@s_unrelated_atomic =", "@s_unrelated_init =", "@s_normal_cold ="):
            self.assertNotIn(compressed, cleaned)
        for handler_name in ("@sig_ce_xchg", "@sig_inst_xchg", "@sig_ce_cmpxchg", "@sig_dyn_gep", "@sig_init_nested"):
            body = cleaned.split(f"define internal void {handler_name}(", 1)[1].split("\n}\n", 1)[0]
            self.assertNotIn("pgso.ensure_cold_rodata", body, handler_name)

    def test_zig_struct_atomic_signal_handler_not_guarded_and_sibling_stays_compressible(self) -> None:
        zig = shutil.which("zig")
        if not zig:
            self.skipTest("zig is not installed")
        zig_src = self.root / "struct_atomic_handler.zig"
        zig_src.write_text(
            'const std = @import("std");\n'
            'const Handler = *const fn (c_int) callconv(.c) void;\n'
            'extern fn signal(sig: c_int, handler: ?Handler) ?Handler;\n'
            'extern fn sink(ptr: [*]const u8, len: usize) void;\n'
            'export fn __pgso_inflate_once_ro(\n'
            '    s: *anyopaque, d: *anyopaque, dl: usize, ml: usize,\n'
            '    src: *const anyopaque, sl: usize, pf: *anyopaque, pc: usize,\n'
            ') void {\n'
            '    _ = .{ s, d, dl, ml, src, sl, pf, pc };\n'
            '}\n'
            'var state: struct {\n'
            '    pad: u64 = 0,\n'
            '    handler: std.atomic.Value(?Handler) = .init(null),\n'
            '    sibling_cb: std.atomic.Value(?Handler) = .init(null),\n'
            '} = .{};\n'
            'const handler_msg = '
            '"zig_struct_atomic_signal_handler_payload_zig_struct_atomic_signal_handler_payload_"'
            ' ++ "zig_struct_atomic_signal_handler_payload_zig_struct_atomic_signal_handler_payload_"'
            ' ++ "zig_struct_atomic_signal_handler_payload_zig_struct_atomic_signal_handler_payload_"'
            ' ++ "zig_struct_atomic_signal_handler_payload_zig_struct_atomic_signal_handler_payload_";\n'
            'const sibling_msg = '
            '"zig_struct_atomic_sibling_non_handler_payload_zig_struct_atomic_sibling_non_handler_payload_"'
            ' ++ "zig_struct_atomic_sibling_non_handler_payload_zig_struct_atomic_sibling_non_handler_payload_"'
            ' ++ "zig_struct_atomic_sibling_non_handler_payload_zig_struct_atomic_sibling_non_handler_payload_"'
            ' ++ "zig_struct_atomic_sibling_non_handler_payload_zig_struct_atomic_sibling_non_handler_payload_";\n'
            'export fn myHandler(sig: c_int) callconv(.c) void {\n'
            '    _ = sig;\n'
            '    sink(handler_msg.ptr, handler_msg.len);\n'
            '}\n'
            'export fn siblingCb(sig: c_int) callconv(.c) void {\n'
            '    _ = sig;\n'
            '    sink(sibling_msg.ptr, sibling_msg.len);\n'
            '}\n'
            'export fn publish() void {\n'
            '    _ = state.handler.swap(&myHandler, .seq_cst);\n'
            '    _ = state.sibling_cb.swap(&siblingCb, .seq_cst);\n'
            '}\n'
            'export fn install() void {\n'
            '    _ = signal(15, state.handler.load(.seq_cst));\n'
            '}\n'
            'export fn runSibling() void {\n'
            '    if (state.sibling_cb.load(.seq_cst)) |cb| cb(0);\n'
            '}\n',
            encoding="utf-8",
        )
        for target in ("x86_64-linux", "aarch64-linux"):
            with self.subTest(target=target):
                bc_raw = self.root / f"zig_struct_{target}.raw.bc"
                bc_opt = self.root / f"zig_struct_{target}.opt.bc"
                subprocess.run(
                    [
                        zig,
                        "build-obj",
                        "-OReleaseSmall",
                        "-fllvm",
                        "-target",
                        target,
                        "-fno-emit-bin",
                        f"--verbose-llvm-bc={bc_raw}",
                        str(zig_src),
                    ],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                subprocess.run(
                    [str(LLVM_BIN / "opt"), "-O2", str(bc_raw), "-o", str(bc_opt)],
                    check=True,
                )
                opt_ir = subprocess.run(
                    [str(LLVM_BIN / "llvm-dis"), str(bc_opt), "-o", "-"],
                    check=True,
                    capture_output=True,
                    text=True,
                ).stdout
                self.assertIn("atomicrmw xchg", opt_ir)
                self.assertIn("getelementptr", opt_ir)
                # Ensure both functions carry minsize so compress-cold-rodata considers both.
                result, output = self.run_pass("compress-cold-rodata", bc_opt)
                self.assertEqual(0, result.returncode, result.stderr)
                summary = json.loads(result.stdout)
                self.assertGreaterEqual(summary["excluded_auto_signal"], 1, summary)
                self.assertGreaterEqual(summary["items"], 1, summary)
                cleaned = self.cleaned_ir(output)
                self.assertIn("zig_struct_atomic_signal_handler_payload_", cleaned)
                self.assertNotIn("zig_struct_atomic_sibling_non_handler_payload_", cleaned)
                handler_match = re.search(r"define [^\n]*myHandler\([^\n]*\n(.*?)\n\}\n", cleaned, re.DOTALL)
                self.assertIsNotNone(handler_match, cleaned)
                self.assertNotIn("pgso.ensure_cold_rodata", handler_match.group(1))
                sibling_match = re.search(r"define [^\n]*siblingCb\([^\n]*\n(.*?)\n\}\n", cleaned, re.DOTALL)
                self.assertIsNotNone(sibling_match, cleaned)
                self.assertIn("pgso.ensure_cold_rodata", sibling_match.group(1))

    def test_traces_sigaction_handlers_after_cold_memops_and_memmove(self) -> None:
        s_sig_memcpy, _ = self._compressible_str("s_sig_memcpy", "sigaction_152b_after_cold_memops")
        s_sig_memmove, _ = self._compressible_str("s_sig_memmove", "sigaction_152b_memmove_handler")
        s_sig_helper, _ = self._compressible_str("s_sig_helper", "sigaction_32b_fixed_helper_handler")
        s_normal_cold, _ = self._compressible_str("s_normal_cold", "normal_cold_after_sigaction_copies")
        ir = (
            self.INFLATE_RO_STUB
            + s_sig_memcpy
            + s_sig_memmove
            + s_sig_helper
            + s_normal_cold
            + "@const_act_152 = internal constant { ptr, i64, [17 x i64] } { ptr @my_sig_handler, i64 0, [17 x i64] zeroinitializer }, align 8\n"
            + "@const_act_mm = internal constant { ptr, i64, [17 x i64] } { ptr @my_memmove_handler, i64 0, [17 x i64] zeroinitializer }, align 8\n"
            + "@const_act_32 = internal constant { ptr, i64, [2 x i64] } { ptr @my_helper_handler, i64 0, [2 x i64] zeroinitializer }, align 8\n"
            + "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n"
            + "declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)\n"
            + "declare i32 @sigaction(i32, ptr, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @my_sig_handler(i32 %sig) minsize {\n"
            + "  call void @sink(ptr @s_sig_memcpy)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @my_memmove_handler(i32 %sig) minsize {\n"
            + "  call void @sink(ptr @s_sig_memmove)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @my_helper_handler(i32 %sig) minsize {\n"
            + "  call void @sink(ptr @s_sig_helper)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_sigactions() minsize {\n"
            + "  %act1 = alloca [152 x i8], align 8\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %act1, ptr align 8 @const_act_152, i64 152, i1 false)\n"
            + "  %r1 = call i32 @sigaction(i32 15, ptr %act1, ptr null)\n"
            + "  %act2 = alloca [152 x i8], align 8\n"
            + "  call void @llvm.memmove.p0.p0.i64(ptr align 8 %act2, ptr align 8 @const_act_mm, i64 152, i1 false)\n"
            + "  %r2 = call i32 @sigaction(i32 2, ptr %act2, ptr null)\n"
            + "  %act3 = alloca [32 x i8], align 8\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %act3, ptr align 8 @const_act_32, i64 32, i1 false)\n"
            + "  %r3 = call i32 @sigaction(i32 3, ptr %act3, ptr null)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @normal_cold_fn() minsize {\n"
            + "  call void @sink(ptr @s_normal_cold)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @install_sigactions()\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("sigaction_memops_and_memmove", ir)

        # Before cold-memops, llvm.memmove.* must also be traced alongside llvm.memcpy.*.
        with self.subTest(phase="before_cold_memops"):
            raw_res, raw_out = self.run_pass("compress-cold-rodata", source)
            self.assertEqual(0, raw_res.returncode, raw_res.stderr)
            raw_summary = json.loads(raw_res.stdout)
            self.assertEqual(3, raw_summary["excluded_auto_signal"], raw_summary)
            self.assertEqual(1, raw_summary["items"], raw_summary)
            raw_cleaned = self.cleaned_ir(raw_out)
            for handler_name in ("@my_sig_handler", "@my_memmove_handler", "@my_helper_handler"):
                body = raw_cleaned.split(f"define internal void {handler_name}(", 1)[1].split("\n}\n", 1)[0]
                self.assertNotIn("pgso.ensure_cold_rodata", body, handler_name)

        # After cold-memops (--fixed-helpers --min-helper-uses 1):
        # 152-byte memcpy -> @memcpy nobuiltin, 152-byte memmove -> @memmove nobuiltin,
        # 32-byte memcpy -> @__pgso_cold_memcpy_32.
        with self.subTest(phase="after_cold_memops"):
            memops_res, memops_bc = self.run_pass(
                "cold-memops",
                source,
                extra_args=("--fixed-helpers", "--min-helper-uses", "1"),
            )
            self.assertEqual(0, memops_res.returncode, memops_res.stderr)
            memops_ir = self.cleaned_ir(memops_bc)
            self.assertIn("call ptr @memcpy(ptr %act1, ptr @const_act_152, i64 152)", memops_ir)
            self.assertIn("call ptr @memmove(ptr %act2, ptr @const_act_mm, i64 152)", memops_ir)
            self.assertIn("call preserve_allcc void @__pgso_cold_memcpy_32(ptr %act3, ptr @const_act_32)", memops_ir)

            after_res, after_out = self.run_pass("compress-cold-rodata", memops_bc)
            self.assertEqual(0, after_res.returncode, after_res.stderr)
            after_summary = json.loads(after_res.stdout)
            self.assertEqual(3, after_summary["excluded_auto_signal"], after_summary)
            self.assertEqual(1, after_summary["items"], after_summary)
            after_cleaned = self.cleaned_ir(after_out)
            for kept in ("@s_sig_memcpy =", "@s_sig_memmove =", "@s_sig_helper ="):
                self.assertIn(kept, after_cleaned)
            self.assertNotIn("@s_normal_cold =", after_cleaned)
            for handler_name in ("@my_sig_handler", "@my_memmove_handler", "@my_helper_handler"):
                body = after_cleaned.split(f"define internal void {handler_name}(", 1)[1].split("\n}\n", 1)[0]
                self.assertNotIn("pgso.ensure_cold_rodata", body, handler_name)

    def test_traces_plain_and_atomic_store_to_writable_global_handlers(self) -> None:
        s_plain, _ = self._compressible_str("s_plain", "writable_global_plain_store_handler")
        s_atomic, _ = self._compressible_str("s_atomic", "writable_global_atomic_store_handler")
        s_field, _ = self._compressible_str("s_field", "writable_global_gep_store_handler")
        s_gmemcpy, _ = self._compressible_str("s_gmemcpy", "writable_global_memcpy_sigaction_handler")
        s_sibling, _ = self._compressible_str("s_sibling", "writable_global_unrelated_sibling_cb")
        s_cold, _ = self._compressible_str("s_cold", "normal_cold_after_writable_global_stores")
        ir = (
            self.INFLATE_RO_STUB
            + s_plain
            + s_atomic
            + s_field
            + s_gmemcpy
            + s_sibling
            + s_cold
            + "@slot_plain = internal global ptr null, align 8\n"
            + "@slot_atomic = internal global ptr null, align 8\n"
            + "@merged_plain = internal global { i64, ptr, ptr } zeroinitializer, align 8\n"
            + "@global_act = internal global { ptr, i64, [17 x i64] } zeroinitializer, align 8\n"
            + "@const_global_act = internal constant { ptr, i64, [17 x i64] } { ptr @sig_global_memcpy, i64 0, [17 x i64] zeroinitializer }, align 8\n"
            + "declare ptr @memcpy(ptr, ptr, i64)\n"
            + "declare i32 @sigaction(i32, ptr, ptr)\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_plain_store(i32 %sig) minsize {\n  call void @sink(ptr @s_plain)\n  ret void\n}\n"
            + "define internal void @sig_atomic_store(i32 %sig) minsize {\n  call void @sink(ptr @s_atomic)\n  ret void\n}\n"
            + "define internal void @sig_field_store(i32 %sig) minsize {\n  call void @sink(ptr @s_field)\n  ret void\n}\n"
            + "define internal void @sig_global_memcpy(i32 %sig) minsize {\n  call void @sink(ptr @s_gmemcpy)\n  ret void\n}\n"
            + "define internal void @unrelated_sibling_store(i32 %sig) minsize {\n  call void @sink(ptr @s_sibling)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_cold)\n  ret void\n}\n"
            + "define internal void @publish_plain_handlers() minsize {\n"
            + "  store ptr @sig_plain_store, ptr @slot_plain, align 8\n"
            + "  store atomic ptr @sig_atomic_store, ptr @slot_atomic release, align 8\n"
            + "  %p1 = getelementptr inbounds { i64, ptr, ptr }, ptr @merged_plain, i32 0, i32 1\n"
            + "  store ptr @sig_field_store, ptr %p1, align 8\n"
            + "  %p2 = getelementptr inbounds { i64, ptr, ptr }, ptr @merged_plain, i32 0, i32 2\n"
            + "  store ptr @unrelated_sibling_store, ptr %p2, align 8\n"
            + "  %mc = call ptr @memcpy(ptr @global_act, ptr @const_global_act, i64 152) nobuiltin\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_plain_handlers() minsize {\n"
            + "  %h1 = load ptr, ptr @slot_plain, align 8\n"
            + "  %r1 = call ptr @signal(i32 15, ptr %h1)\n"
            + "  %h2 = load atomic ptr, ptr @slot_atomic acquire, align 8\n"
            + "  %r2 = call ptr @signal(i32 2, ptr %h2)\n"
            + "  %p1 = getelementptr inbounds { i64, ptr, ptr }, ptr @merged_plain, i32 0, i32 1\n"
            + "  %h3 = load ptr, ptr %p1, align 8\n"
            + "  %r3 = call ptr @signal(i32 3, ptr %h3)\n"
            + "  %r4 = call i32 @sigaction(i32 1, ptr @global_act, ptr null)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @publish_plain_handlers()\n"
            + "  call void @install_plain_handlers()\n"
            + "  call void @unrelated_sibling_store(i32 0)\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("writable_global_plain_stores", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(4, summary["excluded_auto_signal"], summary)
        self.assertEqual(2, summary["items"], summary)
        cleaned = self.cleaned_ir(output)
        for kept in ("@s_plain =", "@s_atomic =", "@s_field =", "@s_gmemcpy ="):
            self.assertIn(kept, cleaned)
        for compressed in ("@s_sibling =", "@s_cold ="):
            self.assertNotIn(compressed, cleaned)
        for handler_name in ("@sig_plain_store", "@sig_atomic_store", "@sig_field_store", "@sig_global_memcpy"):
            body = cleaned.split(f"define internal void {handler_name}(", 1)[1].split("\n}\n", 1)[0]
            self.assertNotIn("pgso.ensure_cold_rodata", body, handler_name)

    def test_traces_indirect_fn_ptr_callees_past_depth_one_roots(self) -> None:
        s_sig_d2, _ = self._compressible_str("s_sig_d2", "signal_helper_depth2_vtable_callee")
        s_sig_d3, _ = self._compressible_str("s_sig_d3", "signal_helper_depth3_vtable_callee")
        s_crash_d2, _ = self._compressible_str("s_crash_d2", "crash_helper_depth2_vtable_writer")
        s_cold, _ = self._compressible_str("s_cold", "normal_cold_unrelated_to_depth_vtables")
        ir = (
            self.INFLATE_RO_STUB
            + s_sig_d2
            + s_sig_d3
            + s_crash_d2
            + s_cold
            + "@sig_depth1_vtable = internal constant { ptr } { ptr @sig_depth2_callee }, align 8\n"
            + "@sig_depth2_vtable = internal constant { ptr } { ptr @sig_depth3_callee }, align 8\n"
            + "@crash_depth1_vtable = internal constant { ptr } { ptr @crash_depth2_writer }, align 8\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_depth3_callee() minsize {\n"
            + "  call void @sink(ptr @s_sig_d3)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @sig_depth2_callee() minsize {\n"
            + "  call void @sink(ptr @s_sig_d2)\n"
            + "  %fp = load ptr, ptr @sig_depth2_vtable, align 8\n"
            + "  call void %fp()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @sig_depth1_helper() minsize {\n"
            + "  %fp = load ptr, ptr @sig_depth1_vtable, align 8\n"
            + "  call void %fp()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @sig_root_handler(i32 %sig) minsize {\n"
            + "  call void @sig_depth1_helper()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @crash_depth2_writer() minsize {\n"
            + "  call void @sink(ptr @s_crash_d2)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @crash_depth1_helper() minsize {\n"
            + "  %fp = load ptr, ptr @crash_depth1_vtable, align 8\n"
            + "  call void %fp()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @core.app.crash_panic.dump() minsize {\n"
            + "  call void @crash_depth1_helper()\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @normal_cold_fn() minsize {\n"
            + "  call void @sink(ptr @s_cold)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  %r = call ptr @signal(i32 15, ptr @sig_root_handler)\n"
            + "  call void @core.app.crash_panic.dump()\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("indirect_fn_ptrs_past_depth_one", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(1, summary["items"], summary)
        cleaned = self.cleaned_ir(output)
        for kept in ("@s_sig_d2 =", "@s_sig_d3 =", "@s_crash_d2 ="):
            self.assertIn(kept, cleaned)
        self.assertNotIn("@s_cold =", cleaned)
        for fn_name in ("@sig_depth2_callee", "@sig_depth3_callee", "@crash_depth2_writer"):
            body = cleaned.split(f"define internal void {fn_name}(", 1)[1].split("\n}\n", 1)[0]
            self.assertNotIn("pgso.ensure_cold_rodata", body, fn_name)

    def test_traces_alloca_memcopy_nonzero_field_offset(self) -> None:
        s_mc, _ = self._compressible_str("s_alloca_mc_off8", "alloca_memcpy_offset8_sig_handler")
        s_mm, _ = self._compressible_str("s_alloca_mm_off8", "alloca_memmove_offset8_sig_handler")
        s_sib, _ = self._compressible_str("s_alloca_sib", "alloca_offset16_unrelated_sibling")
        s_cold, _ = self._compressible_str("s_alloca_cold", "normal_cold_after_alloca_offsets")
        ir = (
            self.INFLATE_RO_STUB
            + s_mc
            + s_mm
            + s_sib
            + s_cold
            + "@const_alloca_mc = internal constant { i64, ptr, ptr } { i64 0, ptr @sig_alloca_mc_off8, ptr @unrelated_alloca_sibling }, align 8\n"
            + "@const_alloca_mm = internal constant { i64, ptr, ptr } { i64 0, ptr @sig_alloca_mm_off8, ptr null }, align 8\n"
            + "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n"
            + "declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_alloca_mc_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_alloca_mc_off8)\n  ret void\n}\n"
            + "define internal void @sig_alloca_mm_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_alloca_mm_off8)\n  ret void\n}\n"
            + "define internal void @unrelated_alloca_sibling(i32 %sig) minsize {\n  call void @sink(ptr @s_alloca_sib)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_alloca_cold)\n  ret void\n}\n"
            + "define internal void @install_from_alloca_offsets() minsize {\n"
            + "  %slot1 = alloca { i64, ptr, ptr }, align 8\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %slot1, ptr align 8 @const_alloca_mc, i64 24, i1 false)\n"
            + "  %p1 = getelementptr inbounds { i64, ptr, ptr }, ptr %slot1, i32 0, i32 1\n"
            + "  %h1 = load ptr, ptr %p1, align 8\n"
            + "  %r1 = call ptr @signal(i32 15, ptr %h1)\n"
            + "  %slot2 = alloca { i64, ptr, ptr }, align 8\n"
            + "  call void @llvm.memmove.p0.p0.i64(ptr align 8 %slot2, ptr align 8 @const_alloca_mm, i64 24, i1 false)\n"
            + "  %p2 = getelementptr inbounds { i64, ptr, ptr }, ptr %slot2, i32 0, i32 1\n"
            + "  %h2 = load ptr, ptr %p2, align 8\n"
            + "  %r2 = call ptr @signal(i32 2, ptr %h2)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @install_from_alloca_offsets()\n"
            + "  call void @unrelated_alloca_sibling(i32 0)\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("alloca_memcopy_nonzero_offset", ir)
        memops_res, memops_bc = self.run_pass(
            "cold-memops",
            source,
            extra_args=("--fixed-helpers", "--min-helper-uses", "1"),
        )
        self.assertEqual(0, memops_res.returncode, memops_res.stderr)
        memops_ir = self.cleaned_ir(memops_bc)
        self.assertIn("call preserve_allcc void @__pgso_cold_memcpy_24(ptr %slot1, ptr @const_alloca_mc)", memops_ir)
        self.assertIn("call ptr @memmove(ptr %slot2, ptr @const_alloca_mm, i64 24)", memops_ir)

        for label, bc in (("raw", source), ("after_cold_memops", memops_bc)):
            with self.subTest(phase=label):
                res, out = self.run_pass("compress-cold-rodata", bc)
                self.assertEqual(0, res.returncode, res.stderr)
                summary = json.loads(res.stdout)
                self.assertEqual(2, summary["excluded_auto_signal"], summary)
                self.assertEqual(2, summary["items"], summary)
                cleaned = self.cleaned_ir(out)
                self.assertIn("@s_alloca_mc_off8 =", cleaned)
                self.assertIn("@s_alloca_mm_off8 =", cleaned)
                self.assertNotIn("@s_alloca_sib =", cleaned)
                self.assertNotIn("@s_alloca_cold =", cleaned)
                for fn_name in ("@sig_alloca_mc_off8", "@sig_alloca_mm_off8"):
                    body = cleaned.split(f"define internal void {fn_name}(", 1)[1].split("\n}\n", 1)[0]
                    self.assertNotIn("pgso.ensure_cold_rodata", body, fn_name)

    def test_traces_nonconstant_aggregate_store_to_writable_global_offset(self) -> None:
        s_h, _ = self._compressible_str("s_agg_off8", "nonconst_agg_store_offset8_sig_handler")
        s_sib, _ = self._compressible_str("s_agg_sib", "nonconst_agg_store_offset16_sibling")
        s_cold, _ = self._compressible_str("s_agg_cold", "normal_cold_after_nonconst_agg_store")
        ir = (
            self.INFLATE_RO_STUB
            + s_h
            + s_sib
            + s_cold
            + "@const_agg_src = internal constant { i64, ptr, ptr } { i64 0, ptr @sig_nonconst_agg_off8, ptr @unrelated_agg_sibling }, align 8\n"
            + "@writable_agg_global = internal global { i64, ptr, ptr } zeroinitializer, align 8\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_nonconst_agg_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_agg_off8)\n  ret void\n}\n"
            + "define internal void @unrelated_agg_sibling(i32 %sig) minsize {\n  call void @sink(ptr @s_agg_sib)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_agg_cold)\n  ret void\n}\n"
            + "define internal void @publish_nonconst_agg() minsize {\n"
            + "  %agg = load { i64, ptr, ptr }, ptr @const_agg_src, align 8\n"
            + "  store { i64, ptr, ptr } %agg, ptr @writable_agg_global, align 8\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_from_agg_global() minsize {\n"
            + "  %p = getelementptr inbounds { i64, ptr, ptr }, ptr @writable_agg_global, i32 0, i32 1\n"
            + "  %h = load ptr, ptr %p, align 8\n"
            + "  %r = call ptr @signal(i32 15, ptr %h)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @publish_nonconst_agg()\n"
            + "  call void @install_from_agg_global()\n"
            + "  call void @unrelated_agg_sibling(i32 0)\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("nonconst_agg_store_global_offset", ir)
        res, out = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(1, summary["excluded_auto_signal"], summary)
        self.assertEqual(2, summary["items"], summary)
        cleaned = self.cleaned_ir(out)
        self.assertIn("@s_agg_off8 =", cleaned)
        self.assertNotIn("@s_agg_sib =", cleaned)
        self.assertNotIn("@s_agg_cold =", cleaned)
        body = cleaned.split("define internal void @sig_nonconst_agg_off8(", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata", body)

    def test_traces_memcopy_to_writable_global_nonzero_field_offset(self) -> None:
        s_mc, _ = self._compressible_str("s_g_mc_off8", "global_memcpy_const_len_offset8_handler")
        s_hlp, _ = self._compressible_str("s_g_hlp_off8", "global_fixed_helper_offset8_handler")
        s_dyn, _ = self._compressible_str("s_g_dyn_off8", "global_memmove_dyn_len_offset8_handler")
        s_sib, _ = self._compressible_str("s_g_sib", "global_memcpy_offset16_unrelated_sibling")
        s_short, _ = self._compressible_str("s_g_short", "global_short_memcpy_not_covering_offset8")
        s_cold, _ = self._compressible_str("s_g_cold", "normal_cold_after_global_memcopy_offsets")
        ir = (
            self.INFLATE_RO_STUB
            + s_mc
            + s_hlp
            + s_dyn
            + s_sib
            + s_short
            + s_cold
            + "@const_g_mc = internal constant { i64, ptr, ptr } { i64 0, ptr @sig_g_mc_off8, ptr @unrelated_g_sibling }, align 8\n"
            + "@const_g_hlp = internal constant { i64, ptr, ptr } { i64 0, ptr @sig_g_hlp_off8, ptr null }, align 8\n"
            + "@const_g_dyn = internal constant { i64, ptr } { i64 0, ptr @sig_g_dyn_off8 }, align 8\n"
            + "@const_g_short = internal constant { ptr, ptr } { ptr @unrelated_g_short, ptr @unrelated_g_short }, align 8\n"
            + "@g_mc = internal global { i64, ptr, ptr } zeroinitializer, align 8\n"
            + "@g_hlp = internal global { i64, ptr, ptr } zeroinitializer, align 8\n"
            + "@g_dyn = internal global { i64, ptr } zeroinitializer, align 8\n"
            + "@g_short = internal global { ptr, ptr } zeroinitializer, align 8\n"
            + "declare ptr @memcpy(ptr, ptr, i64)\n"
            + "declare ptr @memmove(ptr, ptr, i64)\n"
            + "declare void @llvm.memcpy.inline.p0.p0.i64(ptr, ptr, i64, i1)\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal preserve_allcc void @__pgso_cold_memcpy_24(ptr %dst, ptr %src) noinline nounwind {\n"
            + "  call void @llvm.memcpy.inline.p0.p0.i64(ptr align 1 %dst, ptr align 1 %src, i64 24, i1 false)\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @sig_g_mc_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_g_mc_off8)\n  ret void\n}\n"
            + "define internal void @sig_g_hlp_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_g_hlp_off8)\n  ret void\n}\n"
            + "define internal void @sig_g_dyn_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_g_dyn_off8)\n  ret void\n}\n"
            + "define internal void @unrelated_g_sibling(i32 %sig) minsize {\n  call void @sink(ptr @s_g_sib)\n  ret void\n}\n"
            + "define internal void @unrelated_g_short(i32 %sig) minsize {\n  call void @sink(ptr @s_g_short)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_g_cold)\n  ret void\n}\n"
            + "define internal void @publish_global_memcopies(i64 %dyn_len) minsize {\n"
            + "  %c1 = call ptr @memcpy(ptr @g_mc, ptr @const_g_mc, i64 24) nobuiltin\n"
            + "  call preserve_allcc void @__pgso_cold_memcpy_24(ptr @g_hlp, ptr @const_g_hlp)\n"
            + "  %c3 = call ptr @memmove(ptr @g_dyn, ptr @const_g_dyn, i64 %dyn_len) nobuiltin\n"
            + "  %c4 = call ptr @memcpy(ptr @g_short, ptr @const_g_short, i64 8) nobuiltin\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_global_memcopy_offsets() minsize {\n"
            + "  %p1 = getelementptr inbounds { i64, ptr, ptr }, ptr @g_mc, i32 0, i32 1\n"
            + "  %h1 = load ptr, ptr %p1, align 8\n"
            + "  %r1 = call ptr @signal(i32 15, ptr %h1)\n"
            + "  %p2 = getelementptr inbounds { i64, ptr, ptr }, ptr @g_hlp, i32 0, i32 1\n"
            + "  %h2 = load ptr, ptr %p2, align 8\n"
            + "  %r2 = call ptr @signal(i32 2, ptr %h2)\n"
            + "  %p3 = getelementptr inbounds { i64, ptr }, ptr @g_dyn, i32 0, i32 1\n"
            + "  %h3 = load ptr, ptr %p3, align 8\n"
            + "  %r3 = call ptr @signal(i32 3, ptr %h3)\n"
            + "  %p4 = getelementptr inbounds { ptr, ptr }, ptr @g_short, i32 0, i32 1\n"
            + "  %h4 = load ptr, ptr %p4, align 8\n"
            + "  %r4 = call ptr @signal(i32 1, ptr %h4)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main(i64 %dyn_len) {\n"
            + "  call void @publish_global_memcopies(i64 %dyn_len)\n"
            + "  call void @install_global_memcopy_offsets()\n"
            + "  call void @unrelated_g_sibling(i32 0)\n"
            + "  call void @unrelated_g_short(i32 0)\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("global_memcopy_nonzero_offset", ir)
        res, out = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(3, summary["excluded_auto_signal"], summary)
        self.assertEqual(3, summary["items"], summary)
        cleaned = self.cleaned_ir(out)
        for kept in ("@s_g_mc_off8 =", "@s_g_hlp_off8 =", "@s_g_dyn_off8 ="):
            self.assertIn(kept, cleaned)
        for compressed in ("@s_g_sib =", "@s_g_short =", "@s_g_cold ="):
            self.assertNotIn(compressed, cleaned)
        for fn_name in ("@sig_g_mc_off8", "@sig_g_hlp_off8", "@sig_g_dyn_off8"):
            body = cleaned.split(f"define internal void {fn_name}(", 1)[1].split("\n}\n", 1)[0]
            self.assertNotIn("pgso.ensure_cold_rodata", body, fn_name)

    def test_traces_pointer_typed_load_nonzero_offset_indirection(self) -> None:
        s_alloca_ptr, _ = self._compressible_str("s_ptr_alloca_off8", "ptr_load_from_alloca_gep8_sig_handler")
        s_glob_ptr, _ = self._compressible_str("s_ptr_glob_off8", "ptr_load_from_global_gep8_sig_handler")
        s_cold, _ = self._compressible_str("s_ptr_cold", "normal_cold_after_ptr_load_indirection")
        ir = (
            self.INFLATE_RO_STUB
            + s_alloca_ptr
            + s_glob_ptr
            + s_cold
            + "@wg_alloca = internal global { i64, ptr } zeroinitializer, align 8\n"
            + "@wg_glob = internal global { i64, ptr } zeroinitializer, align 8\n"
            + "@ptr_to_wg = internal global ptr null, align 8\n"
            + "declare ptr @signal(i32, ptr)\n"
            + "declare void @sink(ptr)\n"
            + "define internal void @sig_ptr_alloca_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_ptr_alloca_off8)\n  ret void\n}\n"
            + "define internal void @sig_ptr_glob_off8(i32 %sig) minsize {\n  call void @sink(ptr @s_ptr_glob_off8)\n  ret void\n}\n"
            + "define internal void @normal_cold_fn() minsize {\n  call void @sink(ptr @s_ptr_cold)\n  ret void\n}\n"
            + "define internal void @publish_indirected_handlers() minsize {\n"
            + "  %p1 = getelementptr inbounds { i64, ptr }, ptr @wg_alloca, i32 0, i32 1\n"
            + "  store ptr @sig_ptr_alloca_off8, ptr %p1, align 8\n"
            + "  %p2 = getelementptr inbounds { i64, ptr }, ptr @wg_glob, i32 0, i32 1\n"
            + "  store ptr @sig_ptr_glob_off8, ptr %p2, align 8\n"
            + "  %old = atomicrmw xchg ptr @ptr_to_wg, ptr @wg_glob seq_cst, align 8\n"
            + "  ret void\n"
            + "}\n"
            + "define internal void @install_indirected_handlers() minsize {\n"
            + "  %slot = alloca ptr, align 8\n"
            + "  store ptr @wg_alloca, ptr %slot, align 8\n"
            + "  %p1 = load ptr, ptr %slot, align 8\n"
            + "  %f1 = getelementptr inbounds { i64, ptr }, ptr %p1, i32 0, i32 1\n"
            + "  %h1 = load ptr, ptr %f1, align 8\n"
            + "  %r1 = call ptr @signal(i32 15, ptr %h1)\n"
            + "  %p2 = load atomic ptr, ptr @ptr_to_wg acquire, align 8\n"
            + "  %f2 = getelementptr inbounds { i64, ptr }, ptr %p2, i32 0, i32 1\n"
            + "  %h2 = load ptr, ptr %f2, align 8\n"
            + "  %r2 = call ptr @signal(i32 2, ptr %h2)\n"
            + "  ret void\n"
            + "}\n"
            + "define i32 @main() {\n"
            + "  call void @publish_indirected_handlers()\n"
            + "  call void @install_indirected_handlers()\n"
            + "  call void @normal_cold_fn()\n"
            + "  ret i32 0\n"
            + "}\n"
        )
        source = self.assemble("ptr_load_nonzero_offset_indirection", ir)
        res, out = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(2, summary["excluded_auto_signal"], summary)
        self.assertEqual(1, summary["items"], summary)
        cleaned = self.cleaned_ir(out)
        self.assertIn("@s_ptr_alloca_off8 =", cleaned)
        self.assertIn("@s_ptr_glob_off8 =", cleaned)
        self.assertNotIn("@s_ptr_cold =", cleaned)
        for fn_name in ("@sig_ptr_alloca_off8", "@sig_ptr_glob_off8"):
            body = cleaned.split(f"define internal void {fn_name}(", 1)[1].split("\n}\n", 1)[0]
            self.assertNotIn("pgso.ensure_cold_rodata", body, fn_name)

    def test_strips_invariant_load_and_constant_tbaa_so_machine_licm_cannot_hoist_above_ensure(self) -> None:
        s_inv, _ = self._compressible_str("s_loop_inv", "invariant_load_loop_payload")
        s_tbaa, _ = self._compressible_str("s_loop_tbaa", "const_tbaa_loop_payload")
        s_mut, _ = self._compressible_str("s_loop_mut", "mut_tbaa_loop_payload")
        ir = (
            self.INFLATE_RO_STUB
            + s_inv
            + s_tbaa
            + s_mut
            + "declare void @sink_i8(i8) noinline nounwind\n"
            + "define i32 @read_inv_in_loop(i32 %n) minsize {\n"
            + "entry:\n"
            + "  br label %loop\n"
            + "loop:\n"
            + "  %i = phi i32 [ 0, %entry ], [ %next, %loop ]\n"
            + "  %v = load i8, ptr @s_loop_inv, align 1, !invariant.load !0\n"
            + "  call void @sink_i8(i8 %v)\n"
            + "  %next = add i32 %i, 1\n"
            + "  %done = icmp eq i32 %next, %n\n"
            + "  br i1 %done, label %exit, label %loop\n"
            + "exit:\n"
            + "  ret i32 0\n"
            + "}\n"
            + "define i32 @read_const_tbaa_in_loop(i32 %n) minsize {\n"
            + "entry:\n"
            + "  br label %loop\n"
            + "loop:\n"
            + "  %i = phi i32 [ 0, %entry ], [ %next, %loop ]\n"
            + "  %v = load i8, ptr @s_loop_tbaa, align 1, !tbaa !1\n"
            + "  call void @sink_i8(i8 %v)\n"
            + "  %next = add i32 %i, 1\n"
            + "  %done = icmp eq i32 %next, %n\n"
            + "  br i1 %done, label %exit, label %loop\n"
            + "exit:\n"
            + "  ret i32 0\n"
            + "}\n"
            + "define i32 @read_mut_tbaa_in_loop(i32 %n) minsize {\n"
            + "entry:\n"
            + "  br label %loop\n"
            + "loop:\n"
            + "  %i = phi i32 [ 0, %entry ], [ %next, %loop ]\n"
            + "  %v = load i8, ptr @s_loop_mut, align 1, !tbaa !2\n"
            + "  call void @sink_i8(i8 %v)\n"
            + "  %next = add i32 %i, 1\n"
            + "  %done = icmp eq i32 %next, %n\n"
            + "  br i1 %done, label %exit, label %loop\n"
            + "exit:\n"
            + "  ret i32 0\n"
            + "}\n"
            + "!0 = !{}\n"
            + "!1 = !{!3, !3, i64 0, i64 1}\n"
            + "!2 = !{!3, !3, i64 0, i64 0}\n"
            + '!3 = !{!"omnipotent char", !4, i64 0}\n'
            + '!4 = !{!"Simple C/C++ TBAA"}\n'
        )
        source = self.assemble("licm_invariant_tbaa", ir)
        result, output = self.run_pass("compress-cold-rodata", source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(3, summary["items"], summary)

        cleaned = self.cleaned_ir(output)
        self.assertNotIn("!invariant.load", cleaned)
        for fn_name, expect_tbaa in (
            ("read_inv_in_loop", False),
            ("read_const_tbaa_in_loop", False),
            ("read_mut_tbaa_in_loop", True),
        ):
            match = re.search(rf"define i32 @{fn_name}\(.*?\n\}}", cleaned, re.DOTALL)
            self.assertIsNotNone(match, cleaned)
            body = match.group(0)
            if expect_tbaa:
                self.assertIn("!tbaa", body)
            else:
                self.assertNotIn("!tbaa", body)

        asm = subprocess.check_output(
            [str(LLVM_BIN / "llc"), "-mtriple=aarch64-unknown-linux-gnu", "-O=2", str(output), "-o", "-"],
            text=True,
        )
        for fn_name in ("read_inv_in_loop", "read_const_tbaa_in_loop", "read_mut_tbaa_in_loop"):
            with self.subTest(fn_name):
                fn_match = re.search(rf"^{fn_name}:(.*?)^\.Lfunc_end\d+:", asm, re.MULTILINE | re.DOTALL)
                self.assertIsNotNone(fn_match, asm)
                fn_asm = fn_match.group(1)
                ensure_match = re.search(r"\bbl\s+pgso\.ensure_cold_rodata\.\d+", fn_asm)
                load_match = re.search(r"\bldrb?\s+\w+,\s*\[[^\]]*pgso\.cold_rodata\.\d+", fn_asm)
                self.assertIsNotNone(ensure_match, fn_asm)
                self.assertIsNotNone(load_match, fn_asm)
                self.assertLess(ensure_match.start(), load_match.start(), fn_asm)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 tools and libLLVM are required")
class ColdArm64SchedulingTests(LlvmCase):
    LINUX_ARM64_TARGET = (
        'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32"\n'
        'target triple = "aarch64-unknown-linux5.10.0-musl"\n'
    )

    def assemble_linux_arm64(self, name: str, ir: str) -> pathlib.Path:
        source = self.root / f"{name}.ll"
        source.write_text(self.LINUX_ARM64_TARGET + ir, encoding="utf-8")
        output = self.root / f"{name}.bc"
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(source), "-o", str(output)], check=True)
        return output

    def test_updates_only_minsize_functions_and_preserves_hot_and_optsize(self) -> None:
        ir = (
            'declare void @ext_decl(i64)\n'
            'define i64 @cold_generic(i64 %a, i64 %b) #0 {\n'
            '  %s = add i64 %a, %b\n'
            '  ret i64 %s\n'
            '}\n'
            'define i64 @cold_no_features(i64 %a) #1 {\n'
            '  %s = add i64 %a, 1\n'
            '  ret i64 %s\n'
            '}\n'
            'define i64 @cold_already_tuned(i64 %a) #2 {\n'
            '  %s = add i64 %a, 2\n'
            '  ret i64 %s\n'
            '}\n'
            'define i64 @hot_o2(i64 %a, i64 %b) #3 {\n'
            '  %s = add i64 %a, %b\n'
            '  ret i64 %s\n'
            '}\n'
            'define i64 @startup_optsize(i64 %a, i64 %b) #4 {\n'
            '  %s = add i64 %a, %b\n'
            '  ret i64 %s\n'
            '}\n'
            'attributes #0 = { cold minsize nounwind "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
            'attributes #1 = { minsize nounwind }\n'
            'attributes #2 = { minsize nounwind "target-cpu"="generic" "target-features"="+neon,-use-postra-scheduler,+disable-latency-sched-heuristic" }\n'
            'attributes #3 = { nounwind "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
            'attributes #4 = { nounwind optsize "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
        )
        source = self.assemble_linux_arm64("cold_sched_attrs", ir)
        result, output = self.run_pass("cold-arm64-scheduling", source)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(
            {
                "pass": "cold-arm64-scheduling",
                "minsize_functions": 3,
                "updated_functions": 2,
                "unchanged_minsize": 1,
                "skipped_non_minsize": 2,
                "skipped_excluded": 0,
            },
            summary,
        )

        # Idempotent on a second run.
        second, second_out = self.run_pass("cold-arm64-scheduling", output)
        self.assertEqual(0, second.returncode, second.stderr)
        self.assertEqual(
            {
                "pass": "cold-arm64-scheduling",
                "minsize_functions": 3,
                "updated_functions": 0,
                "unchanged_minsize": 3,
                "skipped_non_minsize": 2,
                "skipped_excluded": 0,
            },
            json.loads(second.stdout),
        )

        # Verify IR via opt -passes=verify and check exact target-features per function.
        dis = self.cleaned_ir(second_out)
        attrs = {}
        for line in dis.splitlines():
            if line.startswith("attributes #"):
                head, body = line.split(" = {", 1)
                attrs[head.split()[1]] = body
        fn_attrs = {}
        for line in dis.splitlines():
            if line.startswith("define "):
                name = line.split("@", 1)[1].split("(", 1)[0]
                tail = line.rsplit(")", 1)[1].rsplit("{", 1)[0]
                for tok in tail.split():
                    if tok.startswith("#"):
                        fn_attrs[name] = attrs[tok]
                        break

        self.assertIn("-use-postra-scheduler", fn_attrs["cold_generic"])
        self.assertNotIn("+use-postra-scheduler", fn_attrs["cold_generic"])
        self.assertIn("+disable-latency-sched-heuristic", fn_attrs["cold_generic"])
        self.assertNotIn("-disable-latency-sched-heuristic", fn_attrs["cold_generic"])
        self.assertIn("+enable-select-opt,+neon", fn_attrs["cold_generic"])

        self.assertIn('"target-features"="-use-postra-scheduler,+disable-latency-sched-heuristic"', fn_attrs["cold_no_features"])
        self.assertIn("-use-postra-scheduler", fn_attrs["cold_already_tuned"])
        self.assertIn("+disable-latency-sched-heuristic", fn_attrs["cold_already_tuned"])
        self.assertEqual(1, fn_attrs["cold_already_tuned"].count("use-postra-scheduler"))

        for untouched in ("hot_o2", "startup_optsize"):
            self.assertIn("+use-postra-scheduler", fn_attrs[untouched])
            self.assertIn("-disable-latency-sched-heuristic", fn_attrs[untouched])

    def test_hot_and_optsize_machine_code_is_byte_identical_and_cold_outlines_more(self) -> None:
        # Three cold minsize functions share an identical multi-load/store sequence
        # interleaved with independent arithmetic that generic post-RA scheduling
        # reorders differently per caller. Hot and optsize functions must compile
        # to byte-identical machine code.
        ir = (
            'define i64 @hot_o2(ptr %p, i64 %a, i64 %b) #1 {\n'
            '  %x = load i64, ptr %p, align 8\n'
            '  %q = getelementptr inbounds i64, ptr %p, i64 1\n'
            '  %y = load i64, ptr %q, align 8\n'
            '  %m1 = mul i64 %x, %a\n'
            '  %m2 = mul i64 %y, %b\n'
            '  %r = add i64 %m1, %m2\n'
            '  store i64 %r, ptr %p, align 8\n'
            '  ret i64 %r\n'
            '}\n'
            'define i64 @startup_optsize(ptr %p, i64 %a, i64 %b) #2 {\n'
            '  %x = load i64, ptr %p, align 8\n'
            '  %q = getelementptr inbounds i64, ptr %p, i64 1\n'
            '  %y = load i64, ptr %q, align 8\n'
            '  %m1 = mul i64 %x, %a\n'
            '  %m2 = mul i64 %y, %b\n'
            '  %r = add i64 %m1, %m2\n'
            '  store i64 %r, ptr %p, align 8\n'
            '  ret i64 %r\n'
            '}\n'
            'declare void @sink(i64, i64, i64, i64)\n'
            'define void @cold_a(ptr %p, i64 %k) #0 {\n'
            '  %v0 = load i64, ptr %p, align 8\n'
            '  %p1 = getelementptr inbounds i64, ptr %p, i64 1\n'
            '  %v1 = load i64, ptr %p1, align 8\n'
            '  %p2 = getelementptr inbounds i64, ptr %p, i64 2\n'
            '  %v2 = load i64, ptr %p2, align 8\n'
            '  %p3 = getelementptr inbounds i64, ptr %p, i64 3\n'
            '  %v3 = load i64, ptr %p3, align 8\n'
            '  %a0 = add i64 %v0, 11\n'
            '  %a1 = add i64 %v1, 22\n'
            '  %a2 = add i64 %v2, 33\n'
            '  %a3 = add i64 %v3, 44\n'
            '  %t = add i64 %a0, %k\n'
            '  call void @sink(i64 %t, i64 %a1, i64 %a2, i64 %a3)\n'
            '  ret void\n'
            '}\n'
            'define void @cold_b(ptr %p, i64 %k) #0 {\n'
            '  %v0 = load i64, ptr %p, align 8\n'
            '  %p1 = getelementptr inbounds i64, ptr %p, i64 1\n'
            '  %v1 = load i64, ptr %p1, align 8\n'
            '  %p2 = getelementptr inbounds i64, ptr %p, i64 2\n'
            '  %v2 = load i64, ptr %p2, align 8\n'
            '  %p3 = getelementptr inbounds i64, ptr %p, i64 3\n'
            '  %v3 = load i64, ptr %p3, align 8\n'
            '  %a0 = add i64 %v0, 11\n'
            '  %a1 = add i64 %v1, 22\n'
            '  %a2 = add i64 %v2, 33\n'
            '  %a3 = add i64 %v3, 44\n'
            '  %t = sub i64 %a0, %k\n'
            '  call void @sink(i64 %t, i64 %a1, i64 %a2, i64 %a3)\n'
            '  ret void\n'
            '}\n'
            'attributes #0 = { cold minsize nounwind "frame-pointer"="none" "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
            'attributes #1 = { nounwind "frame-pointer"="none" "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
            'attributes #2 = { nounwind optsize "frame-pointer"="none" "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
        )
        source = self.assemble_linux_arm64("cold_sched_mc", ir)
        result, output = self.run_pass("cold-arm64-scheduling", source)
        self.assertEqual(0, result.returncode, result.stderr)

        def compile_sections(bc: pathlib.Path, stem: str) -> dict[str, bytes]:
            obj = self.root / f"{stem}.o"
            subprocess.run(
                [
                    str(LLVM_BIN / "llc"),
                    "-filetype=obj",
                    "-O=2",
                    "-machine-outliner-reruns=1",
                    "-homogeneous-prolog-epilog",
                    "-function-sections",
                    "-data-sections",
                    "--addrsig",
                    str(bc),
                    "-o",
                    str(obj),
                ],
                check=True,
            )
            raw = obj.read_bytes()
            sec_out = subprocess.check_output([str(LLVM_BIN / "llvm-readelf"), "-S", "-W", str(obj)], text=True)
            sections: dict[str, bytes] = {}
            for line in sec_out.splitlines():
                fields = line.split()
                if len(fields) >= 7 and fields[0].startswith("[") and "PROGBITS" in fields:
                    pb = fields.index("PROGBITS")
                    name = fields[pb - 1]
                    off = int(fields[pb + 2], 16)
                    sz = int(fields[pb + 3], 16)
                    if name.startswith(".text."):
                        sections[name] = raw[off : off + sz]
            return sections

        before = compile_sections(source, "before")
        after = compile_sections(output, "after")
        self.assertEqual(before[".text.hot_o2"], after[".text.hot_o2"])
        self.assertEqual(before[".text.startup_optsize"], after[".text.startup_optsize"])

    def test_skips_excluded_startup_minsize_functions_and_keeps_machine_code_identical(self) -> None:
        ir = (
            'define i64 @cold_startup_shared(ptr %p, i64 %a, i64 %b) #0 {\n'
            '  %x = load i64, ptr %p, align 8\n'
            '  %q = getelementptr inbounds i64, ptr %p, i64 1\n'
            '  %y = load i64, ptr %q, align 8\n'
            '  %m1 = mul i64 %x, %a\n'
            '  %m2 = mul i64 %y, %b\n'
            '  %r = add i64 %m1, %m2\n'
            '  store i64 %r, ptr %p, align 8\n'
            '  ret i64 %r\n'
            '}\n'
            'define i64 @cold_other(i64 %a, i64 %b) #0 {\n'
            '  %s = add i64 %a, %b\n'
            '  ret i64 %s\n'
            '}\n'
            'define i64 @hot_startup(i64 %a, i64 %b) #1 {\n'
            '  %s = add i64 %a, %b\n'
            '  ret i64 %s\n'
            '}\n'
            'define i64 @startup_optsize(i64 %a, i64 %b) #2 {\n'
            '  %s = add i64 %a, %b\n'
            '  ret i64 %s\n'
            '}\n'
            'attributes #0 = { cold minsize nounwind "frame-pointer"="none" "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
            'attributes #1 = { nounwind "frame-pointer"="none" "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
            'attributes #2 = { nounwind optsize "frame-pointer"="none" "target-cpu"="generic" "target-features"="+enable-select-opt,+neon,+use-postra-scheduler,-disable-latency-sched-heuristic" }\n'
        )
        source = self.assemble_linux_arm64("cold_sched_exclude", ir)
        exclude = self.root / "startup-order.txt"
        exclude.write_text("cold_startup_shared\nhot_startup\nstartup_optsize\nnot_defined\n", encoding="utf-8")
        output = self.root / "cold_sched_exclude.out.bc"
        res = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--exclude-functions",
                str(exclude),
                "cold-arm64-scheduling",
                str(source),
                str(output),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, res.returncode, res.stderr)
        self.assertEqual("", res.stderr)
        self.assertEqual(
            {
                "pass": "cold-arm64-scheduling",
                "minsize_functions": 2,
                "updated_functions": 1,
                "unchanged_minsize": 0,
                "skipped_non_minsize": 2,
                "skipped_excluded": 1,
            },
            json.loads(res.stdout),
        )

        # Verify IR attributes and idempotency.
        second_out = self.root / "cold_sched_exclude.out2.bc"
        second = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--exclude-functions",
                str(exclude),
                "cold-arm64-scheduling",
                str(output),
                str(second_out),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, second.returncode, second.stderr)
        self.assertEqual(
            {
                "pass": "cold-arm64-scheduling",
                "minsize_functions": 2,
                "updated_functions": 0,
                "unchanged_minsize": 1,
                "skipped_non_minsize": 2,
                "skipped_excluded": 1,
            },
            json.loads(second.stdout),
        )

        dis = self.cleaned_ir(output)
        attrs = {}
        for line in dis.splitlines():
            if line.startswith("attributes #"):
                head, body = line.split(" = {", 1)
                attrs[head.split()[1]] = body
        fn_attrs = {}
        for line in dis.splitlines():
            if line.startswith("define "):
                name = line.split("@", 1)[1].split("(", 1)[0]
                tail = line.rsplit(")", 1)[1].rsplit("{", 1)[0]
                for tok in tail.split():
                    if tok.startswith("#"):
                        fn_attrs[name] = attrs[tok]
                        break
        self.assertIn("+use-postra-scheduler", fn_attrs["cold_startup_shared"])
        self.assertIn("-disable-latency-sched-heuristic", fn_attrs["cold_startup_shared"])
        self.assertIn("-use-postra-scheduler", fn_attrs["cold_other"])
        self.assertIn("+disable-latency-sched-heuristic", fn_attrs["cold_other"])

        def compile_text(bc: pathlib.Path, stem: str) -> tuple[str, bytes]:
            obj = self.root / f"{stem}.o"
            subprocess.run(
                [
                    str(LLVM_BIN / "llc"),
                    "-filetype=obj",
                    "-O=2",
                    "-machine-outliner-reruns=1",
                    "-homogeneous-prolog-epilog",
                    "-function-sections",
                    "-data-sections",
                    "--addrsig",
                    str(bc),
                    "-o",
                    str(obj),
                ],
                check=True,
            )
            raw = obj.read_bytes()
            sec_out = subprocess.check_output([str(LLVM_BIN / "llvm-readelf"), "-S", "-W", str(obj)], text=True)
            for line in sec_out.splitlines():
                fields = line.split()
                if len(fields) >= 7 and fields[0].startswith("[") and "PROGBITS" in fields:
                    pb = fields.index("PROGBITS")
                    name = fields[pb - 1]
                    if name in (".text.cold_startup_shared", ".text.unlikely.cold_startup_shared"):
                        off = int(fields[pb + 2], 16)
                        sz = int(fields[pb + 3], 16)
                        return name, raw[off : off + sz]
            raise AssertionError("missing .text.*cold_startup_shared section")

        self.assertEqual(compile_text(source, "excl_before"), compile_text(output, "excl_after"))

    def test_rejects_unrelated_options(self) -> None:
        source = self.assemble_linux_arm64("cold_sched_err", "define void @f() minsize { ret void }\n")
        output = self.root / "out.bc"
        res = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "cold-arm64-scheduling", "--min-bytes", "16", str(source), str(output)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(0, res.returncode)
        self.assertIn("--min-bytes goes only with cold-memops", res.stderr)

        exclude = self.root / "exclude.txt"
        exclude.write_text("f\n", encoding="utf-8")
        bad_cmd = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "cold-memops", "--exclude-functions", str(exclude), str(source), str(output)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(0, bad_cmd.returncode)
        self.assertIn("--exclude-functions goes only with cold-arm64-scheduling", bad_cmd.stderr)

        missing = self.root / "missing-exclude.txt"
        missing_res = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "cold-arm64-scheduling", "--exclude-functions", str(missing), str(source), str(output)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(1, missing_res.returncode)
        self.assertIn("could not read --exclude-functions list:", missing_res.stderr)

        bad_utf8 = self.root / "bad-utf8-exclude.txt"
        bad_utf8.write_bytes(b"\xff\xfe\n")
        utf8_res = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "cold-arm64-scheduling", "--exclude-functions", str(bad_utf8), str(source), str(output)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(1, utf8_res.returncode)
        self.assertIn("is not UTF-8:", utf8_res.stderr)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class ColdRodataAndErrorNameHardeningTests(LlvmCase):
    INFLATE_RO_STUB = (
        "define void @__pgso_inflate_once_ro(ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {\n"
        "  ret void\n}\n"
    )
    PATCH_PTRS_STUB = (
        "define void @__pgso_patch_ptrs(ptr %d, i64 %dl, ptr %ctx) {\n"
        "  ret void\n}\n"
    )

    def _dis_verified(self, bc: pathlib.Path) -> str:
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(bc)], check=True)
        return subprocess.check_output([str(LLVM_BIN / "llvm-dis"), str(bc), "-o", "-"], text=True)

    @staticmethod
    def _fn_attrs_map(dis: str) -> dict[str, str]:
        groups: dict[str, str] = {}
        for line in dis.splitlines():
            if line.startswith("attributes #"):
                head, body = line.split(" = {", 1)
                groups[head.split()[1]] = body
        out: dict[str, str] = {}
        for line in dis.splitlines():
            if line.startswith("define "):
                name = line.split("@", 1)[1].split("(", 1)[0].strip('"')
                tail = line.rsplit(")", 1)[1].rsplit("{", 1)[0]
                out[name] = ""
                for tok in tail.split():
                    if tok.startswith("#") and tok in groups:
                        out[name] = groups[tok]
                        break
        return out

    def _compressible_cstr(self, name: str, token: str, repeats: int = 16) -> str:
        payload = (token + "_") * repeats
        return f'@{name} = internal unnamed_addr constant [{len(payload) + 1} x i8] c"{payload}\\00", align 1\n'

    def test_debug_trace_sink_split_isolates_auto_reachable_callers(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._compressible_cstr("s_normal_4", "normal_packed_log_four")
            + self._compressible_cstr("s_normal_0", "normal_packed_log_zero")
            + self._compressible_cstr("s_sig_4", "signal_packed_log_four")
            + self._compressible_cstr("s_shared", "shared_packed_log_both")
            + "declare void @sink(ptr)\n"
            + "declare i32 @signal(i32, ptr)\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr %w) minsize {\n"
            + "  call void @sink(ptr %t)\n"
            + "  ret void\n}\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLog0(ptr %t) minsize {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr null)\n"
            + "  ret void\n}\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLog4(ptr %t, i64 %a, i64 %b, i64 %c, i64 %d) minsize {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr null)\n"
            + "  ret void\n}\n"
            + "define internal void @on_sig(i32 %sig) {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_sig_4, i64 1, i64 2, i64 3, i64 4)\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_shared, i64 1, i64 2, i64 3, i64 4)\n"
            + "  ret void\n}\n"
            + "define void @normal_caller() {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_normal_4, i64 1, i64 2, i64 3, i64 4)\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog0(ptr @s_normal_0)\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog0(ptr @s_shared)\n"
            + "  ret void\n}\n"
            + "define i32 @main() {\n"
            + "  %r = call i32 @signal(i32 2, ptr @on_sig)\n"
            + "  call void @normal_caller()\n"
            + "  ret i32 %r\n}\n"
        )
        src = self.assemble("trace_split", ir)
        res, out = self.run_pass("compress-cold-rodata", src)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(0, summary["items"], summary)
        self.assertEqual(0, summary["guard_calls"], summary)
        self.assertEqual(4, summary["skipped_sink_auto_reachable"], summary)

        cleaned = self.cleaned_ir(out)
        self.assertIn("@s_normal_4 =", cleaned)
        self.assertIn("@s_normal_0 =", cleaned)
        self.assertIn("@s_sig_4 =", cleaned)
        self.assertIn("@s_shared =", cleaned)

        orig_sink = cleaned.split("define internal fastcc void @core.shared.debug_trace.emitPackedLogWords(", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata", orig_sink)
        self.assertNotIn("pgso_dispatch", cleaned)
        self.assertNotIn("pgso_raw", cleaned)
        self.assertNotIn("pgso_impl", cleaned)

    def test_debug_trace_sink_split_refuses_address_taken_sink(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._compressible_cstr("s_normal", "normal_addr_taken_sink_tmpl")
            + "declare void @sink(ptr)\n"
            + "declare i32 @signal(i32, ptr)\n"
            + "@sink_slot = global ptr @core.shared.debug_trace.emitPackedLogWords\n"
            + "define internal void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr %w) minsize {\n"
            + "  call void @sink(ptr %t)\n"
            + "  ret void\n}\n"
            + "define internal void @core.shared.debug_trace.emitPackedLog0(ptr %t) minsize {\n"
            + "  call void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr null)\n"
            + "  ret void\n}\n"
            + "define internal void @on_sig(i32 %sig) {\n"
            + "  call void @core.shared.debug_trace.emitPackedLogWords(ptr null, ptr null)\n"
            + "  ret void\n}\n"
            + "define i32 @main() {\n"
            + "  %r = call i32 @signal(i32 2, ptr @on_sig)\n"
            + "  call void @core.shared.debug_trace.emitPackedLog0(ptr @s_normal)\n"
            + "  ret i32 %r\n}\n"
        )
        src = self.assemble("trace_split_addr_taken", ir)
        res, out = self.run_pass("compress-cold-rodata", src)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(0, summary["items"], summary)
        self.assertEqual(1, summary["skipped_sink_auto_reachable"], summary)
        cleaned = self.cleaned_ir(out)
        self.assertIn("@s_normal =", cleaned)
        self.assertNotIn("pgso_dispatch", cleaned)

    def test_auto_reachable_debug_trace_sink_does_not_leave_outlined_wrapper_unguarded(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._compressible_cstr("s_outlined", "outlined_wrapper_packed_log_tmpl")
            + self._compressible_cstr("s_sig_4", "signal_wrapper_packed_log_tmpl")
            + "declare void @sink(ptr)\n"
            + "declare i32 @signal(i32, ptr)\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr %w) minsize {\n"
            + "  call void @sink(ptr %t)\n"
            + "  ret void\n}\n"
            + "define internal fastcc void @outlined_trace_helper(ptr %t) minsize {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr null)\n"
            + "  ret void\n}\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLog0(ptr %t) minsize {\n"
            + "  call fastcc void @outlined_trace_helper(ptr %t)\n"
            + "  ret void\n}\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLog4(ptr %t, i8 zeroext %flag, i64 %a, i64 %b, i64 %c) minsize {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr null)\n"
            + "  ret void\n}\n"
            + "define internal void @on_sig(i32 %sig) {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_sig_4, i8 zeroext 1, i64 1, i64 2, i64 3)\n"
            + "  ret void\n}\n"
            + "define void @normal_caller() {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog0(ptr @s_outlined)\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_outlined, i8 zeroext 1, i64 4, i64 5, i64 6)\n"
            + "  ret void\n}\n"
            + "define i32 @main() {\n"
            + "  %r = call i32 @signal(i32 2, ptr @on_sig)\n"
            + "  call void @normal_caller()\n"
            + "  ret i32 %r\n}\n"
        )
        src = self.assemble("trace_split_v04_08_09", ir)
        res, out = self.run_pass("compress-cold-rodata", src)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        cleaned = self.cleaned_ir(out)
        # V04-08: an auto-reachable sink must never compress templates read through
        # a wrapper that reaches the sink via an outlined helper without an ensure guard.
        self.assertEqual(0, summary["items"], summary)
        self.assertIn("@s_outlined =", cleaned)
        self.assertNotIn("pgso_dispatch", cleaned)
        self.assertNotIn("pgso_impl", cleaned)
        # V04-09: call-site ABI attributes (zeroext) on debug-trace wrappers must stay intact.
        self.assertNotIn("pgso_raw", cleaned)
        self.assertIn(
            "call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_outlined, i8 zeroext 1,",
            cleaned,
        )

    def test_cold_rodata_alignment_and_const_ptr_addend_soundness(self) -> None:
        import ctypes as C
        import struct
        import zlib
        from scripts.pgso import ir_size

        pad = ", ".join(["i64 0"] * 32)
        ir = (
            self.INFLATE_RO_STUB
            + self.PATCH_PTRS_STUB
            + '@target_def = internal constant [8 x i8] c"ABCDEFGH", align 1\n'
            + f'@omitted_align = internal constant {{ ptr, [32 x i64] }} {{ ptr @target_def, [32 x i64] [{pad}] }}\n'
            + f'@under_aligned = internal constant <{{ ptr, [32 x i64] }}> <{{ ptr @target_def, [32 x i64] [{pad}] }}>, align 1\n'
            + f'@addend_tbl = internal constant {{ ptr, ptr, [32 x i64] }} {{ ptr getelementptr (i8, ptr null, i64 24), ptr getelementptr (i8, ptr inttoptr (i64 4096 to ptr), i64 16), [32 x i64] [{pad}] }}, align 8\n'
            + self._compressible_cstr("s_odd", "odd_align_pad_string_for_rodata")
            + "declare void @sink(ptr)\n"
            + "define void @cold_u() minsize {\n"
            + "  call void @sink(ptr @omitted_align)\n"
            + "  call void @sink(ptr @under_aligned)\n"
            + "  call void @sink(ptr @addend_tbl)\n"
            + "  call void @sink(ptr @s_odd)\n"
            + "  ret void\n}\n"
        )
        src = self.assemble("ro_soundness", ir)
        res, out = self.run_pass("compress-cold-rodata", src)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(1, summary["data_pointer_tables"], summary)
        self.assertEqual(1, summary["relocations"], summary)
        cleaned = self.cleaned_ir(out)
        self.assertNotIn("@omitted_align =", cleaned)
        self.assertIn("@under_aligned =", cleaned)
        self.assertNotIn("@addend_tbl =", cleaned)

        # Decompress chunk 0 and confirm GEP(null, 24) and GEP(inttoptr(4096), 16) kept their addends.
        llvm = ir_size.Llvm(LIBLLVM)
        _, mod = llvm.load(out)
        z_glob = llvm.GetNamedGlobal(mod, b"pgso.cold_rodata.0.z")
        n = C.c_size_t()
        z_raw = C.string_at(llvm.GetAsString(llvm.GetInitializer(z_glob), C.byref(n)), n.value)
        plain = zlib.decompress(z_raw, -15)
        qwords = {struct.unpack_from("<Q", plain, off)[0] for off in range(0, len(plain) - 7, 8)}
        self.assertIn(24, qwords)
        self.assertIn(4112, qwords)

        missing = self.root / "missing-rodata-exclude.txt"
        err_res, _ = self.run_pass("compress-cold-rodata", src, extra_args=["--exclude-functions", str(missing)])
        self.assertEqual(1, err_res.returncode)
        self.assertIn("could not read --exclude-functions list:", err_res.stderr)

    def test_compact_error_names_skips_auto_roots_and_marks_helper_cold(self) -> None:
        base = (
            '@n1 = private unnamed_addr constant [4 x i8] c"Foo\\00", align 1\n'
            '@__zig_error_name_table = internal constant [2 x { ptr, i64 }] [{ ptr, i64 } undef, { ptr, i64 } { ptr @n1, i64 3 }], align 8\n'
            "define internal i64 @debug.defaultPanic(i64 %e) {\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %lp = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            "  %len = load i64, ptr %lp, align 8\n"
            "  ret i64 %len\n}\n"
            "define internal i64 @normal_err(i64 %e) {\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %lp = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            "  %len = load i64, ptr %lp, align 8\n"
            "  ret i64 %len\n}\n"
            "define i64 @main(i64 %e) {\n"
            "  %a = call i64 @debug.defaultPanic(i64 %e)\n"
            "  %b = call i64 @normal_err(i64 %e)\n"
            "  %s = add i64 %a, %b\n"
            "  ret i64 %s\n}\n"
        )
        src = self.assemble("err_roots", base)
        res, out = self.run_pass("compact-error-names", src)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(1, summary["rewritten_reads"], summary)
        self.assertEqual(1, summary["skipped_auto_root_reads"], summary)
        cleaned = self.cleaned_ir(out)
        self.assertIn("@__zig_error_name_table =", cleaned)
        panic_body = cleaned.split("define internal i64 @debug.defaultPanic(", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("@__zig_error_name_table", panic_body)
        self.assertNotIn("pgso.error_name", panic_body)
        norm_body = cleaned.split("define internal i64 @normal_err(", 1)[1].split("\n}\n", 1)[0]
        self.assertIn("call { ptr, i64 } @pgso.error_name(", norm_body)
        attrs = self._fn_attrs_map(cleaned)
        self.assertIn("cold", attrs["pgso.error_name"])

        only_root = (
            '@n1 = private unnamed_addr constant [4 x i8] c"Foo\\00", align 1\n'
            '@__zig_error_name_table = internal constant [2 x { ptr, i64 }] [{ ptr, i64 } undef, { ptr, i64 } { ptr @n1, i64 3 }], align 8\n'
            "define internal i64 @debug.defaultPanic(i64 %e) {\n"
            "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            "  %lp = getelementptr inbounds nuw i8, ptr %slot, i64 8\n"
            "  %len = load i64, ptr %lp, align 8\n"
            "  ret i64 %len\n}\n"
        )
        src_only = self.assemble("err_only_root", only_root)
        res_only, out_only = self.run_pass("compact-error-names", src_only)
        self.assertEqual(0, res_only.returncode, res_only.stderr)
        s_only = json.loads(res_only.stdout)
        self.assertEqual(0, s_only["rewritten_reads"], s_only)
        self.assertEqual(1, s_only["skipped_auto_root_reads"], s_only)
        self.assertNotIn("skipped", s_only)
        self.assertNotIn("pgso.error_name", self._dis_verified(out_only))

    def test_run_passes_matches_sequential_invocations(self) -> None:
        ir = (
            '@g = internal constant [32 x i8] zeroinitializer, align 8\n'
            'define i1 @f(i32 %a, i32 %b) {\n'
            '  %p = getelementptr i8, ptr getelementptr inbounds (i8, ptr @g, i64 8), i64 4\n'
            '  %v = load i8, ptr %p, align 1\n'
            '  %ext = zext i8 %v to i32\n'
            '  %sum = add i32 %a, %ext\n'
            '  %cmp = icmp ugt i32 %sum, %b\n'
            '  %sel = select i1 %cmp, i16 7, i16 9\n'
            '  %ok = icmp ne i16 %sel, 0\n'
            '  ret i1 %ok\n'
            '}\n'
        )
        source = self.assemble("fuse_prep", ir)
        _, s1 = self.run_pass("expand-constant-exprs", source)
        _, s2 = self.run_pass("swap-compares", s1)
        _, seq_out = self.run_pass("widen-constants", s2)

        res, fused_out = self.run_pass(
            "run-passes",
            source,
            extra_args=[
                "--pass",
                "expand-constant-exprs",
                "--pass",
                "swap-compares",
                "--pass",
                "widen-constants",
            ],
        )
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual("run-passes", summary["pass"])
        self.assertEqual(
            ["expand-constant-exprs", "swap-compares", "widen-constants"],
            list(summary["passes"].keys()),
        )
        def strip_header(text: str) -> str:
            return "\n".join(line for line in text.splitlines() if not line.startswith("; ModuleID = "))

        self.assertEqual(strip_header(self._dis_verified(seq_out)), strip_header(self._dis_verified(fused_out)))
        self.assertEqual(seq_out.read_bytes(), fused_out.read_bytes())

    def test_run_passes_skip_does_not_overwrite_output_when_later_pass_fails(self) -> None:
        source = self.assemble(
            "fuse_skip_fail",
            'define i32 @f() {\n  ret i32 1\n}\n',
        )
        missing_out = self.root / "never_created.bc"
        res_new = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--pass",
                "sparse-constants",
                "--pass",
                "compact-error-names",
                "--pass",
                "cold-memops",
                "--min-bytes",
                "-1",
                "run-passes",
                str(source),
                str(missing_out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(0, res_new.returncode)
        self.assertFalse(missing_out.exists(), "mid-fusion skip must not create output before later pass fails")

        existing_out = self.root / "earlier_good.bc"
        existing_out.write_bytes(b"EARLIER-GOOD-OUTPUT")
        res_existing = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--pass",
                "sparse-constants",
                "--pass",
                "compact-error-names",
                "--pass",
                "cold-memops",
                "--min-bytes",
                "-1",
                "run-passes",
                str(source),
                str(existing_out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(0, res_existing.returncode)
        self.assertEqual(
            b"EARLIER-GOOD-OUTPUT",
            existing_out.read_bytes(),
            "mid-fusion skip must keep earlier good output when a later pass fails",
        )

    def test_run_passes_errors_name_failing_pass_and_flag(self) -> None:
        source = self.assemble(
            "fuse_err_name",
            'define void @__pgso_inflate_once_ro(ptr %a, ptr %b, i64 %c, i64 %d, ptr %e, i64 %f, ptr %g, ptr %h) {\n'
            '  ret void\n'
            '}\n'
            'define i32 @f() {\n  ret i32 1\n}\n',
        )
        out = self.root / "err_name.bc"
        res_memops = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--pass",
                "sparse-constants",
                "--pass",
                "cold-memops",
                "--min-bytes",
                "-1",
                "run-passes",
                str(source),
                str(out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(0, res_memops.returncode)
        self.assertIn("cold-memops", res_memops.stderr)

        missing_list = self.root / "does-not-exist-exclude.txt"
        res_rodata = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--pass",
                "compress-cold-rodata",
                "--pass",
                "overlay-pointer-constants",
                "--cold-rodata-exclude-functions",
                str(missing_list),
                "run-passes",
                str(source),
                str(out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(0, res_rodata.returncode)
        self.assertIn("compress-cold-rodata", res_rodata.stderr)
        self.assertIn("--cold-rodata-exclude-functions", res_rodata.stderr)

    def test_run_passes_rejects_duplicate_pass(self) -> None:
        source = self.assemble(
            "fuse_dup_pass",
            'define i32 @f() {\n  ret i32 1\n}\n',
        )
        out = self.root / "dup_pass.bc"
        res = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--pass",
                "sparse-constants",
                "--pass",
                "sparse-constants",
                "run-passes",
                str(source),
                str(out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(0, res.returncode)
        self.assertIn("duplicate", res.stderr.lower())
        self.assertIn("sparse-constants", res.stderr)


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class ColdFramePointerTests(LlvmCase):
    def _dis_verified(self, bc: pathlib.Path) -> str:
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(bc)], check=True)
        return subprocess.check_output([str(LLVM_BIN / "llvm-dis"), str(bc), "-o", "-"], text=True)

    @staticmethod
    def _fn_attrs_map(dis: str) -> dict[str, str]:
        groups: dict[str, str] = {}
        for line in dis.splitlines():
            if line.startswith("attributes #"):
                head, body = line.split(" = {", 1)
                groups[head.split()[1]] = body
        out: dict[str, str] = {}
        for line in dis.splitlines():
            if line.startswith("define "):
                name = line.split("@", 1)[1].split("(", 1)[0].strip('"')
                tail = line.rsplit(")", 1)[1].rsplit("{", 1)[0]
                out[name] = ""
                for tok in tail.split():
                    if tok.startswith("#") and tok in groups:
                        out[name] = groups[tok]
                        break
        return out

    def test_cold_frame_pointer_default_and_all_and_cli_checks(self) -> None:
        source = self.assemble(
            "cold_fp",
            'declare void @ext_decl()\n'
            'define internal void @cold_replace() minsize "frame-pointer"="all" { ret void }\n'
            'define internal void @cold_add() minsize { ret void }\n'
            'define internal void @hot_keep() "frame-pointer"="all" { ret void }\n'
            'define internal void @optsize_keep() optsize { ret void }\n',
        )
        out_default = self.root / "cold_fp_def.bc"
        res_def = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "cold-frame-pointer", str(source), str(out_default)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, res_def.returncode, res_def.stderr)
        self.assertEqual(
            {"pass": "cold-frame-pointer", "mode": "non-leaf", "updated_functions": 2, "skipped_non_minsize": 2},
            json.loads(res_def.stdout),
        )
        attrs_def = self._fn_attrs_map(self._dis_verified(out_default))
        self.assertIn('"frame-pointer"="non-leaf"', attrs_def["cold_replace"])
        self.assertNotIn('"frame-pointer"="all"', attrs_def["cold_replace"])
        self.assertIn('"frame-pointer"="non-leaf"', attrs_def["cold_add"])
        self.assertIn('"frame-pointer"="all"', attrs_def["hot_keep"])
        self.assertNotIn("frame-pointer", attrs_def["optsize_keep"])

        out_all = self.root / "cold_fp_all.bc"
        res_all = subprocess.run(
            [
                sys.executable,
                str(IR_SIZE_SCRIPT),
                "--libllvm",
                str(LIBLLVM),
                "--mode",
                "all",
                "cold-frame-pointer",
                str(out_default),
                str(out_all),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, res_all.returncode, res_all.stderr)
        self.assertEqual(
            {"pass": "cold-frame-pointer", "mode": "all", "updated_functions": 2, "skipped_non_minsize": 2},
            json.loads(res_all.stdout),
        )
        attrs_all = self._fn_attrs_map(self._dis_verified(out_all))
        self.assertIn('"frame-pointer"="all"', attrs_all["cold_replace"])
        self.assertIn('"frame-pointer"="all"', attrs_all["cold_add"])

        bad = subprocess.run(
            [sys.executable, str(IR_SIZE_SCRIPT), "--libllvm", str(LIBLLVM), "name-functions", "--mode", "all", str(source), str(out_all)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(0, bad.returncode)
        self.assertIn("--mode goes only with cold-frame-pointer", bad.stderr)


@unittest.skipUnless(
    AVAILABLE
    and (LLVM_BIN / "llvm-dis").is_file()
    and (LLVM_BIN / "opt").is_file()
    and (LLVM_BIN / "llc").is_file(),
    "pinned LLVM 22 tools (llvm-as, llvm-dis, opt, llc) and libLLVM are required",
)
class LazyInflateAttrAndMetadataCliTests(LlvmCase):
    INFLATE_RO_STUB = (
        "declare void @ext_inflate_ro(ptr, ptr, i64, i64, ptr, i64, ptr, ptr)\n"
        "define void @__pgso_inflate_once_ro("
        "ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) noinline {\n"
        "  call void @ext_inflate_ro(ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc)\n"
        "  ret void\n}\n"
    )
    INFLATE_ERR_STUB = (
        "declare void @ext_inflate_err(ptr, ptr, i64, ptr, i64)\n"
        "define void @__pgso_inflate_once(ptr %s, ptr %d, i64 %dl, ptr %z, i64 %zl) noinline {\n"
        "  call void @ext_inflate_err(ptr %s, ptr %d, i64 %dl, ptr %z, i64 %zl)\n"
        "  ret void\n}\n"
    )
    META_DECLS = (
        "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)\n"
        "declare ptr @llvm.invariant.start.p0(i64 immarg, ptr)\n"
        "declare void @llvm.invariant.end.p0(ptr, i64 immarg, ptr)\n"
    )
    META_DEFS = (
        "!0 = !{}\n"
        "!1 = !{!3, !3, i64 0, i64 1}\n"
        "!2 = !{!3, !3, i64 0, i64 0}\n"
        '!3 = !{!"omnipotent char", !4, i64 0}\n'
        '!4 = !{!"Simple C/C++ TBAA"}\n'
        "!5 = !{!9}\n"
        "!6 = !{!10}\n"
        "!7 = !{i64 0, i64 4, !1}\n"
        '!8 = distinct !{!8, !"alias_domain"}\n'
        '!9 = distinct !{!9, !8, !"scope_a"}\n'
        '!10 = distinct !{!10, !8, !"scope_b"}\n'
    )
    FORBIDDEN_ATTRS = (
        ("memory(...)", re.compile(r"\bmemory\(")),
        ("nosync", re.compile(r"\bnosync\b")),
        ("speculatable", re.compile(r"\bspeculatable\b")),
        ("willreturn", re.compile(r"\bwillreturn\b")),
        ("mustprogress", re.compile(r"\bmustprogress\b")),
    )
    PURE_ATTRS = ("memory(read)", "nosync", "willreturn", "mustprogress")
    MEMORY_VARIANTS = (
        "memory(none)",
        "memory(read)",
        "memory(argmem: readwrite)",
        "memory(inaccessiblemem: readwrite)",
    )

    @staticmethod
    def _cold_cstr(name: str, token: str, repeats: int = 16) -> str:
        payload = f"{token}_cold_payload_0123456789_" * repeats
        return f'@{name} = internal unnamed_addr constant [{len(payload) + 1} x i8] c"{payload}\\00", align 1\n'

    @staticmethod
    def _error_names_table(count: int = 40) -> str:
        decls = []
        entries = ["{ ptr, i64 } undef"]
        for idx in range(count):
            text = f"ErrRepeatedLongDiagnosticName_{idx:02d}_Payload"
            decls.append(f'@err_name_{idx} = private unnamed_addr constant [{len(text) + 1} x i8] c"{text}\\00", align 1')
            entries.append(f"{{ ptr, i64 }} {{ ptr @err_name_{idx}, i64 {len(text)} }}")
        return (
            "\n".join(decls)
            + f"\n@__zig_error_name_table = internal constant [{len(entries)} x {{ ptr, i64 }}] [{', '.join(entries)}], align 8\n"
        )

    def _verify(self, bitcode: pathlib.Path) -> None:
        result = subprocess.run(
            [str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(bitcode)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, result.returncode, result.stderr)

    def _dis_verified(self, bitcode: pathlib.Path) -> str:
        self._verify(bitcode)
        return subprocess.check_output([str(LLVM_BIN / "llvm-dis"), str(bitcode), "-o", "-"], text=True)

    def _opt_dis(self, bitcode: pathlib.Path, passes: str, tag: str) -> str:
        opt_bc = self.root / f"{bitcode.stem}.{tag}.bc"
        subprocess.run([str(LLVM_BIN / "opt"), f"-passes={passes}", str(bitcode), "-o", str(opt_bc)], check=True)
        return self._dis_verified(opt_bc)

    def _llc_arm64(self, bitcode: pathlib.Path, tag: str) -> str:
        clean_bc = self.root / f"{bitcode.stem}.{tag}.clean.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=globaldce,verify", str(bitcode), "-o", str(clean_bc)], check=True)
        return subprocess.check_output(
            [str(LLVM_BIN / "llc"), "-O=2", "-mtriple=arm64-apple-darwin", str(clean_bc), "-o", "-"],
            text=True,
        )

    def _run_checked(self, name: str, command: str, ir: str) -> tuple[pathlib.Path, dict, str]:
        source = self.assemble(name, ir)
        self._verify(source)
        result, output = self.run_pass(command, source)
        self.assertEqual(0, result.returncode, result.stderr)
        summary = json.loads(result.stdout)
        return output, summary, self._dis_verified(output)

    @staticmethod
    def _split_top_level(text: str) -> list[str]:
        parts: list[str] = []
        depth = 0
        start = 0
        for idx, ch in enumerate(text):
            if ch in "([{<":
                depth += 1
            elif ch in ")]}>":
                depth -= 1
            elif ch == "," and depth == 0:
                parts.append(text[start:idx].strip())
                start = idx + 1
        tail = text[start:].strip()
        if tail:
            parts.append(tail)
        return parts

    @staticmethod
    def _find_matching_paren(text: str, open_idx: int) -> int:
        depth = 0
        for idx in range(open_idx, len(text)):
            if text[idx] == "(":
                depth += 1
            elif text[idx] == ")":
                depth -= 1
                if depth == 0:
                    return idx
        raise AssertionError(f"unmatched '(' in: {text}")

    @staticmethod
    def _parse_attr_groups(dis: str) -> dict[str, str]:
        groups: dict[str, str] = {}
        for line in dis.splitlines():
            match = re.match(r"^attributes (#\d+) = \{(.*)\}$", line)
            if match:
                groups[match.group(1)] = match.group(2)
        return groups

    @classmethod
    def _expand_attrs(cls, text: str, groups: dict[str, str]) -> str:
        expanded = [text]
        for ref in re.findall(r"#\d+", text):
            if ref in groups:
                expanded.append(groups[ref])
        return " ".join(expanded)

    @classmethod
    def _parse_functions(cls, dis: str) -> dict[str, tuple[list[str], str, str]]:
        groups = cls._parse_attr_groups(dis)
        lines = dis.splitlines()
        out: dict[str, tuple[list[str], str, str]] = {}
        idx = 0
        while idx < len(lines):
            line = lines[idx]
            if line.startswith("define "):
                at_idx = line.index("@")
                open_idx = line.index("(", at_idx)
                close_idx = cls._find_matching_paren(line, open_idx)
                name = line[at_idx + 1 : open_idx].strip('"')
                params = cls._split_top_level(line[open_idx + 1 : close_idx])
                tail = line[close_idx + 1 :].rsplit("{", 1)[0]
                tail = re.split(
                    r"\s+(?:section|comdat|align|gc|prefix|prologue|personality)\b",
                    tail,
                    maxsplit=1,
                )[0]
                attrs = cls._expand_attrs(tail, groups)
                body_lines = []
                idx += 1
                while idx < len(lines) and lines[idx] != "}":
                    body_lines.append(lines[idx])
                    idx += 1
                out[name] = (params, attrs, "\n".join(body_lines))
            idx += 1
        return out

    @classmethod
    def _callsite_attrs(cls, dis: str, body: str, callee: str) -> list[str]:
        groups = cls._parse_attr_groups(dis)
        pattern = re.compile(rf"\b(?:call|invoke)\b[^@\n]*@(?:{re.escape(callee)}|\"{re.escape(callee)}\")\(")
        found: list[str] = []
        for line in body.splitlines():
            match = pattern.search(line)
            if not match:
                continue
            close_idx = cls._find_matching_paren(line, match.end() - 1)
            suffix = line[close_idx + 1 :].split(", !", 1)[0]
            found.append(cls._expand_attrs(suffix, groups))
        return found

    @classmethod
    def _parse_md_nodes(cls, dis: str) -> dict[str, str]:
        nodes: dict[str, str] = {}
        for line in dis.splitlines():
            match = re.match(r"^(!\d+) = (?:distinct )?!\{(.*)\}$", line)
            if match:
                nodes[match.group(1)] = match.group(2)
        return nodes

    @classmethod
    def _is_constant_tbaa_node(cls, md_id: str, nodes: dict[str, str]) -> bool:
        inner = nodes.get(md_id)
        if inner is None:
            return False
        ops = cls._split_top_level(inner)
        if len(ops) < 3:
            return False
        if ops[0].startswith('!"'):
            flag = ops[2]
        elif len(ops) in (4, 5):
            flag = ops[-1]
        elif len(ops) == 3:
            return False
        else:
            return True
        match = re.match(r"^i\d+\s+(-?\d+)$", flag.strip())
        return bool(match and int(match.group(1)) != 0)

    @classmethod
    def _forbidden_attrs_in(cls, attrs: str) -> list[str]:
        return [label for label, pat in cls.FORBIDDEN_ATTRS if pat.search(attrs)]

    @classmethod
    def _forbidden_metadata_in_body(cls, dis: str, body: str) -> list[str]:
        found: set[str] = set()
        for tag, pat in (
            ("!invariant.load", r"!invariant\.load\b"),
            ("!tbaa.struct", r"!tbaa\.struct\b"),
            ("!invariant.group", r"!invariant\.group\b"),
            ("!noalias", r"!noalias\b"),
            ("!alias.scope", r"!alias\.scope\b"),
            ("llvm.invariant.start", r"\b(?:call|invoke)\b[^\n]*@llvm\.invariant\.start\b"),
            ("llvm.invariant.end", r"\b(?:call|invoke)\b[^\n]*@llvm\.invariant\.end\b"),
        ):
            if re.search(pat, body):
                found.add(tag)
        nodes = cls._parse_md_nodes(dis)
        for md_id in re.findall(r"!tbaa(?!\.struct)\s+(!\d+)", body):
            if cls._is_constant_tbaa_node(md_id, nodes):
                found.add(f"constant !tbaa ({md_id})")
        return sorted(found)

    def _assert_no_forbidden_fn_attrs(self, fns: dict[str, tuple[list[str], str, str]], name: str) -> None:
        self.assertIn(name, fns)
        _, attrs, _ = fns[name]
        bad = self._forbidden_attrs_in(attrs)
        self.assertEqual([], bad, f"@{name} kept forbidden attributes {bad} in: {attrs}")

    def _assert_no_forbidden_callsite_attrs(
        self,
        dis: str,
        fns: dict[str, tuple[list[str], str, str]],
        caller: str,
        callee: str,
    ) -> None:
        self.assertIn(caller, fns)
        sites = self._callsite_attrs(dis, fns[caller][2], callee)
        self.assertTrue(sites, f"expected call/invoke to @{callee} inside @{caller}")
        for attrs in sites:
            bad = self._forbidden_attrs_in(attrs)
            self.assertEqual([], bad, f"call site @{caller} -> @{callee} kept forbidden attributes {bad} in: {attrs}")

    def _assert_no_constant_zero_fold(self, opt_dis: str, entry: str, inflate_sym: str) -> None:
        fns = self._parse_functions(opt_dis)
        self.assertIn(entry, fns, opt_dis)
        body = fns[entry][2]
        self.assertNotIn("ret i8 0", body, f"@{entry} folded guarded read to zero:\n{body}")
        call_match = re.search(r"\b(?:tail\s+|musttail\s+)?call\b", body)
        load_match = re.search(r"\bload i8\b", body)
        self.assertIsNotNone(call_match, f"@{entry} dropped guarded call:\n{body}")
        self.assertIsNotNone(load_match, f"@{entry} dropped guarded load:\n{body}")
        self.assertLess(call_match.start(), load_match.start(), f"@{entry} loaded before guard call:\n{body}")
        self.assertRegex(opt_dis, rf"\bcall void @{re.escape(inflate_sym)}\(", opt_dis)

    def _assert_branch_before_call_arm64(self, asm: str, sym: str, callee: str) -> None:
        marker = f"_{sym}:"
        self.assertIn(marker, asm)
        fn_asm = asm.split(marker, 1)[1].split(".cfi_endproc", 1)[0]
        call_match = re.search(rf"\bbl\s+_{re.escape(callee)}\b", fn_asm)
        self.assertIsNotNone(call_match, fn_asm)
        branch_match = re.search(r"\b(?:tbz|tbnz|cbz|cbnz|b\.(?:eq|ne))\b", fn_asm[: call_match.start()])
        self.assertIsNotNone(branch_match, f"@{callee} was hoisted above branch in @{sym}:\n{fn_asm}")

    def _split_sink_ir(self, with_metadata: bool = False) -> str:
        if with_metadata:
            sink_body = (
                "  %tok = call ptr @llvm.invariant.start.p0(i64 4, ptr %t)\n"
                "  %v = load i8, ptr %t, align 1, !invariant.load !0, !tbaa !1, !invariant.group !0, !alias.scope !5, !noalias !6\n"
                "  call void @llvm.memcpy.p0.p0.i64(ptr %w, ptr %t, i64 4, i1 false), !tbaa.struct !7\n"
                "  call void @llvm.invariant.end.p0(ptr %tok, i64 4, ptr %t)\n"
                "  call void @sink(i8 %v)\n"
            )
            decls = self.META_DECLS
            defs = self.META_DEFS
        else:
            sink_body = "  %v = load i8, ptr %t, align 1\n  call void @sink(i8 %v)\n"
            decls = ""
            defs = ""
        return (
            self.INFLATE_RO_STUB
            + decls
            + self._cold_cstr("s_normal_4", "normal_packed_log_four")
            + self._cold_cstr("s_normal_0", "normal_packed_log_zero")
            + self._cold_cstr("s_sig_4", "signal_packed_log_four")
            + "@scratch = internal global [8 x i8] zeroinitializer, align 1\n"
            + "declare void @sink(i8)\n"
            + "declare i32 @signal(i32, ptr)\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr noalias %t, ptr noalias %w) minsize {\n"
            + sink_body
            + "  ret void\n}\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLog0(ptr noalias %t) "
            + "minsize memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr @scratch)\n"
            + "  ret void\n}\n"
            + "define internal fastcc void @core.shared.debug_trace.emitPackedLog4("
            + "ptr noalias %t, i64 %a, i64 %b, i64 %c, i64 %d) "
            + "minsize memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLogWords(ptr %t, ptr @scratch)\n"
            + "  ret void\n}\n"
            + "define internal void @on_sig(i32 %sig) {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_sig_4, i64 1, i64 2, i64 3, i64 4)\n"
            + "  ret void\n}\n"
            + "define void @normal_caller() {\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_normal_4, i64 1, i64 2, i64 3, i64 4)\n"
            + "  call fastcc void @core.shared.debug_trace.emitPackedLog0(ptr @s_normal_0)\n"
            + "  ret void\n}\n"
            + "define i32 @main() {\n"
            + "  %r = call i32 @signal(i32 2, ptr @on_sig)\n"
            + "  call void @normal_caller()\n"
            + "  ret i32 %r\n}\n"
            + defs
        )

    def test_compress_cold_rodata_strips_guarded_attrs_and_prevents_o2_fold(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._cold_cstr("s_guarded", "guarded_attr_payload")
            + "define internal ptr @get_cold() cold minsize noinline "
            + "memory(read) nosync speculatable nounwind willreturn mustprogress {\n"
            + "  ret ptr @s_guarded\n}\n"
            + "define i8 @read_entry() noinline {\n"
            + "  %p = call ptr @get_cold()\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
        )
        output, summary, dis = self._run_checked("ro_guarded_attrs", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self._parse_functions(dis)
        self._assert_no_forbidden_fn_attrs(fns, "get_cold")

        opt_dis = self._opt_dis(output, "default<O2>", "o2")
        self._assert_no_constant_zero_fold(opt_dis, "read_entry", "__pgso_inflate_once_ro")

    def test_compress_cold_rodata_strips_all_memory_attribute_variants(self) -> None:
        parts = [self.INFLATE_RO_STUB]
        for idx, mem_attr in enumerate(self.MEMORY_VARIANTS):
            parts.append(self._cold_cstr(f"s_mem_{idx}", f"mem_variant_{idx}"))
            parts.append(
                f"define internal ptr @get_mem_{idx}(i64 %k) cold minsize noinline {mem_attr} {{\n"
                f"  ret ptr @s_mem_{idx}\n}}\n"
            )
            parts.append(
                f"define i64 @loop_mem_{idx}() noinline {{\n"
                f"entry:\n  br label %loop\n"
                f"loop:\n"
                f"  %i = phi i64 [ 0, %entry ], [ %next, %loop ]\n"
                f"  %acc = phi i64 [ 0, %entry ], [ %acc2, %loop ]\n"
                f"  %p = call ptr @get_mem_{idx}(i64 %i)\n"
                f"  %v = load i8, ptr %p, align 1\n"
                f"  %vz = zext i8 %v to i64\n"
                f"  %acc2 = add i64 %acc, %vz\n"
                f"  %next = add i64 %i, 1\n"
                f"  %done = icmp eq i64 %next, 3\n"
                f"  br i1 %done, label %exit, label %loop\n"
                f"exit:\n  ret i64 %acc2\n}}\n"
            )
        output, summary, dis = self._run_checked("ro_mem_variants", "compress-cold-rodata", "".join(parts))
        self.assertEqual(len(self.MEMORY_VARIANTS), summary["items"], summary)
        fns = self._parse_functions(dis)
        for idx in range(len(self.MEMORY_VARIANTS)):
            self._assert_no_forbidden_fn_attrs(fns, f"get_mem_{idx}")

        opt_dis = self._opt_dis(output, "default<O2>", "o2")
        opt_fns = self._parse_functions(opt_dis)
        for idx in range(len(self.MEMORY_VARIANTS)):
            body = opt_fns[f"loop_mem_{idx}"][2]
            self.assertNotIn("ret i64 0", body, body)
            call_match = re.search(r"\b(?:tail\s+)?call\b", body)
            load_match = re.search(r"\bload i8\b", body)
            self.assertIsNotNone(call_match, body)
            self.assertIsNotNone(load_match, body)
            self.assertLess(call_match.start(), load_match.start(), body)

    def test_compress_cold_rodata_strips_opt_inferred_attrs_and_prevents_lto_fold(self) -> None:
        llvm_link = LLVM_BIN / "llvm-link"
        tu1 = (
            self.INFLATE_RO_STUB
            + self._cold_cstr("s_inferred", "opt_inferred_attr_payload")
            + "define dso_local ptr @get_inferred() cold minsize noinline {\n"
            + "  ret ptr @s_inferred\n}\n"
        )
        tu2 = (
            "declare dso_local ptr @get_inferred()\n"
            "define dso_local i8 @read_inferred() noinline {\n"
            "  %p = call ptr @get_inferred()\n"
            "  %v = load i8, ptr %p, align 1\n"
            "  ret i8 %v\n}\n"
        )
        tu1_bc = self.assemble("ro_inferred_tu1", tu1)
        tu1_pre = self.root / "ro_inferred_tu1.pre.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=default<O2>", str(tu1_bc), "-o", str(tu1_pre)], check=True)
        pre_fns = self._parse_functions(self._dis_verified(tu1_pre))
        self.assertTrue(self._forbidden_attrs_in(pre_fns["get_inferred"][1]), pre_fns["get_inferred"][1])

        res, tu1_cmp = self.run_pass("compress-cold-rodata", tu1_pre)
        self.assertEqual(0, res.returncode, res.stderr)
        summary = json.loads(res.stdout)
        self.assertEqual(1, summary["chunks"], summary)
        cmp_fns = self._parse_functions(self._dis_verified(tu1_cmp))
        self._assert_no_forbidden_fn_attrs(cmp_fns, "get_inferred")

        if not llvm_link.is_file():
            self.skipTest("llvm-link is not installed")
        tu2_bc = self.assemble("ro_inferred_tu2", tu2)
        linked = self.root / "ro_inferred_linked.bc"
        subprocess.run([str(llvm_link), str(tu1_cmp), str(tu2_bc), "-o", str(linked)], check=True)
        opt_dis = self._opt_dis(linked, "default<O2>", "lto_o2")
        self._assert_no_constant_zero_fold(opt_dis, "read_inferred", "__pgso_inflate_once_ro")

    def test_compress_cold_rodata_strips_speculatable_and_prevents_llc_hoist(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._cold_cstr("s_spec_only", "spec_only_payload")
            + self._cold_cstr("s_spec_full", "spec_full_payload")
            + "define i8 @read_spec_only() cold minsize noinline speculatable {\n"
            + "  %v = load i8, ptr @s_spec_only, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @read_spec_full() cold minsize noinline speculatable memory(none) nosync nounwind willreturn {\n"
            + "  %v = load i8, ptr @s_spec_full, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i64 @branch_only(i1 %c) noinline {\n"
            + "entry:\n  br i1 %c, label %t, label %f\n"
            + "t:\n  %v = call i8 @read_spec_only()\n  %z = zext i8 %v to i64\n  ret i64 %z\n"
            + "f:\n  ret i64 99\n}\n"
            + "define i64 @branch_full(i1 %c) noinline {\n"
            + "entry:\n  br i1 %c, label %t, label %f\n"
            + "t:\n  %v = call i8 @read_spec_full()\n  %z = zext i8 %v to i64\n  ret i64 %z\n"
            + "f:\n  ret i64 99\n}\n"
        )
        output, summary, dis = self._run_checked("ro_spec", "compress-cold-rodata", ir)
        self.assertEqual(2, summary["items"], summary)
        fns = self._parse_functions(dis)
        self._assert_no_forbidden_fn_attrs(fns, "read_spec_only")
        self._assert_no_forbidden_fn_attrs(fns, "read_spec_full")

        asm = self._llc_arm64(output, "spec")
        self._assert_branch_before_call_arm64(asm, "branch_only", "read_spec_only")
        self._assert_branch_before_call_arm64(asm, "branch_full", "read_spec_full")

    def test_compress_cold_rodata_strips_transitive_invoke_alias_and_callsite_attrs(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._cold_cstr("s_chain", "transitive_chain_payload")
            + "declare i32 @__gxx_personality_v0(...)\n"
            + "define internal i8 @guarded_leaf() cold minsize noinline "
            + "memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = load i8, ptr @s_chain, align 1\n"
            + "  ret i8 %v\n}\n"
            + "@alias_leaf = dso_local alias i8 (), ptr @guarded_leaf\n"
            + "@alias_leaf_chain = dso_local alias i8 (), ptr @alias_leaf\n"
            + "define internal i8 @mid_call() noinline memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = call i8 @guarded_leaf() memory(read) nosync willreturn mustprogress\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @grandparent_call() noinline memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = call i8 @mid_call() memory(read) nosync willreturn mustprogress\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @caller_invoke() noinline memory(read) nosync speculatable willreturn mustprogress "
            + "personality ptr @__gxx_personality_v0 {\n"
            + "entry:\n"
            + "  %v = invoke i8 @alias_leaf_chain() memory(read) nosync willreturn mustprogress\n"
            + "    to label %ok unwind label %lpad\n"
            + "ok:\n  ret i8 %v\n"
            + "lpad:\n  %lp = landingpad { ptr, i32 } cleanup\n  ret i8 0\n}\n"
            + "define i8 @caller_alias() noinline memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = call i8 @alias_leaf() memory(read) nosync willreturn mustprogress\n"
            + "  ret i8 %v\n}\n"
        )
        _, summary, dis = self._run_checked("ro_transitive", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self._parse_functions(dis)
        for name in ("guarded_leaf", "mid_call", "grandparent_call", "caller_invoke", "caller_alias"):
            self._assert_no_forbidden_fn_attrs(fns, name)
        for caller, callee in (
            ("mid_call", "guarded_leaf"),
            ("grandparent_call", "mid_call"),
            ("caller_invoke", "alias_leaf_chain"),
            ("caller_alias", "alias_leaf"),
        ):
            self._assert_no_forbidden_callsite_attrs(dis, fns, caller, callee)

    def test_compress_cold_rodata_strips_noalias_on_guarded_and_split_wrappers(self) -> None:
        guarded_ir = (
            self.INFLATE_RO_STUB
            + self._cold_cstr("s_na", "noalias_guarded_payload")
            + "define internal i8 @guarded_na(ptr noalias %p) cold minsize noinline {\n"
            + "  %a = load i8, ptr %p, align 1\n"
            + "  %b = load i8, ptr @s_na, align 1\n"
            + "  %r = add i8 %a, %b\n"
            + "  ret i8 %r\n}\n"
            + "define i8 @seed_na() cold minsize noinline {\n"
            + "  %r = call i8 @guarded_na(ptr @s_na)\n"
            + "  ret i8 %r\n}\n"
            + "define ptr @get_na() cold minsize noinline {\n"
            + "  ret ptr @s_na\n}\n"
            + "define i8 @guarded_ext_na(ptr noalias %p) cold minsize noinline {\n"
            + "  %a = load i8, ptr %p, align 1\n"
            + "  %b = load i8, ptr @s_na, align 1\n"
            + "  %r = add i8 %a, %b\n"
            + "  ret i8 %r\n}\n"
        )
        _, summary, dis = self._run_checked("ro_noalias", "compress-cold-rodata", guarded_ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self._parse_functions(dis)
        for name in ("guarded_na", "guarded_ext_na"):
            self.assertNotRegex(fns[name][0][0], r"\bnoalias\b", f"@{name} kept noalias on param 0: {fns[name][0]}")

        _, split_summary, split_dis = self._run_checked(
            "ro_split_noalias", "compress-cold-rodata", self._split_sink_ir(with_metadata=True)
        )
        self.assertEqual(0, split_summary["items"], split_summary)
        self.assertEqual(0, split_summary["guard_calls"], split_summary)
        self.assertEqual(3, split_summary["skipped_sink_auto_reachable"], split_summary)
        for suffix in (".pgso_dispatch", ".pgso_raw", ".pgso_impl"):
            self.assertNotIn(suffix, split_dis)

        non_sig_ir = self._split_sink_ir(with_metadata=True).replace(
            "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_sig_4, i64 1, i64 2, i64 3, i64 4)\n",
            "",
        )
        _, non_sig_summary, non_sig_dis = self._run_checked(
            "ro_guarded_trace_noalias", "compress-cold-rodata", non_sig_ir
        )
        self.assertEqual(2, non_sig_summary["items"], non_sig_summary)
        self.assertEqual(1, non_sig_summary["guard_calls"], non_sig_summary)
        self.assertEqual(0, non_sig_summary["skipped_sink_auto_reachable"], non_sig_summary)
        for suffix in (".pgso_dispatch", ".pgso_raw", ".pgso_impl"):
            self.assertNotIn(suffix, non_sig_dis)
        non_sig_fns = self._parse_functions(non_sig_dis)
        for name in (
            "core.shared.debug_trace.emitPackedLogWords",
            "core.shared.debug_trace.emitPackedLog4",
            "core.shared.debug_trace.emitPackedLog0",
        ):
            self.assertIn(name, non_sig_fns)
            self.assertNotRegex(
                non_sig_fns[name][0][0], r"\bnoalias\b", f"@{name} kept noalias on param 0: {non_sig_fns[name][0]}"
            )
            self._assert_no_forbidden_fn_attrs(non_sig_fns, name)
        self.assertEqual(
            [],
            self._forbidden_metadata_in_body(
                non_sig_dis, non_sig_fns["core.shared.debug_trace.emitPackedLogWords"][2]
            ),
        )

    def test_compress_cold_rodata_strips_load_and_alias_metadata_across_functions(self) -> None:
        meta_ops = (
            "  %tok = call ptr @llvm.invariant.start.p0(i64 4, ptr {ptr})\n"
            "  %v = load i8, ptr {ptr}, align 1, !invariant.load !0, !tbaa !1, "
            "!invariant.group !0, !alias.scope !5, !noalias !6\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr {ptr}, i64 4, i1 false), !tbaa.struct !7\n"
            "  call void @llvm.invariant.end.p0(ptr %tok, i64 4, ptr {ptr})\n"
        )
        ir = (
            self.INFLATE_RO_STUB
            + self.META_DECLS
            + self._cold_cstr("s_meta", "cross_fn_metadata_payload")
            + "define internal i8 @callee_meta(ptr %p, ptr %dst) noinline {\n"
            + meta_ops.format(ptr="%p")
            + "  ret i8 %v\n}\n"
            + "define internal i8 @callee_alwaysinline(ptr %p) alwaysinline {\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @guarded_meta(ptr %dst) cold minsize noinline {\n"
            + meta_ops.format(ptr="@s_meta")
            + "  %c1 = call i8 @callee_meta(ptr @s_meta, ptr %dst)\n"
            + "  %c2 = call i8 @callee_alwaysinline(ptr @s_meta)\n"
            + "  %r1 = add i8 %v, %c1\n"
            + "  %r2 = add i8 %r1, %c2\n"
            + "  ret i8 %r2\n}\n"
            + "define internal ptr @get_meta_ptr() cold minsize noinline {\n"
            + "  ret ptr @s_meta\n}\n"
            + "define i8 @hot_caller_meta(ptr %dst) noinline {\n"
            + "  %p = call ptr @get_meta_ptr()\n"
            + meta_ops.format(ptr="%p")
            + "  ret i8 %v\n}\n"
            + "define i64 @hot_loop_caller(i64 %n) noinline {\n"
            + "entry:\n  br label %loop\n"
            + "loop:\n"
            + "  %i = phi i64 [ 0, %entry ], [ %next, %loop ]\n"
            + "  %acc = phi i64 [ 0, %entry ], [ %acc2, %loop ]\n"
            + "  %p = call ptr @get_meta_ptr()\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0\n"
            + "  %vz = zext i8 %v to i64\n"
            + "  %acc2 = add i64 %acc, %vz\n"
            + "  %next = add i64 %i, 1\n"
            + "  %done = icmp eq i64 %next, %n\n"
            + "  br i1 %done, label %exit, label %loop\n"
            + "exit:\n  ret i64 %acc2\n}\n"
            + self.META_DEFS
        )
        output, summary, dis = self._run_checked("ro_meta_cross", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self._parse_functions(dis)
        for name in ("guarded_meta", "callee_meta", "callee_alwaysinline", "hot_caller_meta", "hot_loop_caller"):
            self.assertIn(name, fns)
            bad = self._forbidden_metadata_in_body(dis, fns[name][2])
            self.assertEqual([], bad, f"@{name} kept forbidden metadata/intrinsics: {bad}")

        ipsccp_bc = self.root / "ro_meta_cross.ipsccp.bc"
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=ipsccp,verify", str(output), "-o", str(ipsccp_bc)], check=True)
        asm = subprocess.check_output(
            [str(LLVM_BIN / "llc"), "-O=2", "-mtriple=arm64-apple-darwin", str(ipsccp_bc), "-o", "-"],
            text=True,
        )
        fn_asm = asm.split("_hot_loop_caller:", 1)[1].split(".cfi_endproc", 1)[0]
        call_match = re.search(r"\bbl\s+_get_meta_ptr\b", fn_asm)
        load_match = re.search(r"\bldrb\s+", fn_asm)
        self.assertIsNotNone(call_match, fn_asm)
        self.assertIsNotNone(load_match, fn_asm)
        self.assertLess(call_match.start(), load_match.start(), fn_asm)

    def test_compact_error_names_strips_attrs_and_prevents_o2_fold(self) -> None:
        ir = (
            self.INFLATE_ERR_STUB
            + self._error_names_table()
            + "declare i32 @__gxx_personality_v0(...)\n"
            + "define internal ptr @err_ptr(i64 %e) noinline "
            + "memory(read) nosync speculatable nounwind willreturn mustprogress {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  ret ptr %p\n}\n"
            + "@alias_err_ptr = dso_local alias ptr (i64), ptr @err_ptr\n"
            + "define internal ptr @err_mid(i64 %e) noinline "
            + "memory(read) nosync speculatable nounwind willreturn mustprogress {\n"
            + "  %p = call ptr @err_ptr(i64 %e) memory(read) nosync willreturn mustprogress\n"
            + "  ret ptr %p\n}\n"
            + "define i8 @err_entry() noinline {\n"
            + "  %p = call ptr @err_mid(i64 1) memory(read) nosync willreturn mustprogress\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @err_alias_caller(i64 %e) noinline memory(none) nosync speculatable willreturn mustprogress {\n"
            + "  %p = call ptr @alias_err_ptr(i64 %e) memory(read) nosync willreturn mustprogress\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @err_invoke_caller(i64 %e) noinline "
            + "memory(argmem: readwrite) nosync speculatable willreturn mustprogress "
            + "personality ptr @__gxx_personality_v0 {\n"
            + "entry:\n"
            + "  %p = invoke ptr @alias_err_ptr(i64 %e) memory(inaccessiblemem: readwrite) nosync willreturn mustprogress\n"
            + "    to label %ok unwind label %lpad\n"
            + "ok:\n  %v = load i8, ptr %p, align 1\n  ret i8 %v\n"
            + "lpad:\n  %lp = landingpad { ptr, i32 } cleanup\n  ret i8 0\n}\n"
        )
        output, summary, dis = self._run_checked("err_attrs", "compact-error-names", ir)
        self.assertTrue(summary["compressed"], summary)
        self.assertGreaterEqual(summary["saved_blob_bytes"], 128, summary)
        fns = self._parse_functions(dis)
        for name in ("err_ptr", "err_mid", "err_alias_caller", "err_invoke_caller"):
            self._assert_no_forbidden_fn_attrs(fns, name)
        for caller, callee in (
            ("err_mid", "err_ptr"),
            ("err_entry", "err_mid"),
            ("err_alias_caller", "alias_err_ptr"),
            ("err_invoke_caller", "alias_err_ptr"),
        ):
            self._assert_no_forbidden_callsite_attrs(dis, fns, caller, callee)

        opt_dis = self._opt_dis(output, "default<O2>", "o2")
        self._assert_no_constant_zero_fold(opt_dis, "err_entry", "__pgso_inflate_once")

    def test_compact_error_names_strips_speculatable_and_prevents_llc_hoist(self) -> None:
        ir = (
            self.INFLATE_ERR_STUB
            + self._error_names_table()
            + "define i8 @err_spec() noinline speculatable {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 1\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i64 @err_branch(i1 %c) noinline {\n"
            + "entry:\n  br i1 %c, label %t, label %f\n"
            + "t:\n  %v = call i8 @err_spec()\n  %z = zext i8 %v to i64\n  ret i64 %z\n"
            + "f:\n  ret i64 99\n}\n"
        )
        output, summary, dis = self._run_checked("err_spec", "compact-error-names", ir)
        self.assertTrue(summary["compressed"], summary)
        fns = self._parse_functions(dis)
        self._assert_no_forbidden_fn_attrs(fns, "err_spec")

        asm = self._llc_arm64(output, "spec")
        self._assert_branch_before_call_arm64(asm, "err_branch", "err_spec")

    def test_compact_error_names_strips_load_and_alias_metadata(self) -> None:
        meta_ops = (
            "  %tok = call ptr @llvm.invariant.start.p0(i64 4, ptr {ptr})\n"
            "  %v = load i8, ptr {ptr}, align 1, !invariant.load !0, !tbaa !1, "
            "!invariant.group !0, !alias.scope !5, !noalias !6\n"
            "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr {ptr}, i64 4, i1 false), !tbaa.struct !7\n"
            "  call void @llvm.invariant.end.p0(ptr %tok, i64 4, ptr {ptr})\n"
        )
        ir = (
            self.INFLATE_ERR_STUB
            + self.META_DECLS
            + self._error_names_table()
            + "define internal i8 @err_callee_meta(ptr %p, ptr %dst) noinline {\n"
            + meta_ops.format(ptr="%p")
            + "  ret i8 %v\n}\n"
            + "define i8 @err_direct_meta(i64 %e, ptr %dst) noinline {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + meta_ops.format(ptr="%p")
            + "  %c = call i8 @err_callee_meta(ptr %p, ptr %dst)\n"
            + "  %r = add i8 %v, %c\n"
            + "  ret i8 %r\n}\n"
            + "define internal ptr @err_get_ptr(i64 %e) noinline {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  ret ptr %p\n}\n"
            + "define i8 @err_caller_meta(i64 %e, ptr %dst) noinline {\n"
            + "  %p = call ptr @err_get_ptr(i64 %e)\n"
            + meta_ops.format(ptr="%p")
            + "  ret i8 %v\n}\n"
            + self.META_DEFS
        )
        _, summary, dis = self._run_checked("err_meta", "compact-error-names", ir)
        self.assertTrue(summary["compressed"], summary)
        fns = self._parse_functions(dis)
        for name in ("err_direct_meta", "err_callee_meta", "err_caller_meta"):
            self.assertIn(name, fns)
            bad = self._forbidden_metadata_in_body(dis, fns[name][2])
            self.assertEqual([], bad, f"@{name} kept forbidden metadata/intrinsics: {bad}")

    def test_compress_cold_rodata_preserves_unrelated_pure_and_unguarded_cold_attrs(self) -> None:
        ir = (
            self.INFLATE_RO_STUB
            + self._cold_cstr("s_comp", "compressed_control_payload")
            + self._cold_cstr("s_cold_only", "unguarded_cold_only_payload")
            + "define internal i8 @guarded_reader() minsize noinline {\n"
            + "  %v = load i8, ptr @s_comp, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @unguarded_cold() cold noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr @s_cold_only, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @pure_unrelated(ptr %p) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
        )
        _, summary, dis = self._run_checked("ro_ctrl", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["items"], summary)
        self.assertIn("@s_cold_only =", dis)
        fns = self._parse_functions(dis)
        for name in ("unguarded_cold", "pure_unrelated"):
            for attr in self.PURE_ATTRS:
                self.assertIn(attr, fns[name][1], f"@{name} lost {attr}: {fns[name][1]}")
            self.assertNotIn("pgso.ensure_cold_rodata", fns[name][2])

    def test_compress_cold_rodata_preserves_split_raw_noalias(self) -> None:
        _, summary, dis = self._run_checked("ro_split_ctrl", "compress-cold-rodata", self._split_sink_ir())
        self.assertEqual(0, summary["items"], summary)
        self.assertEqual(0, summary["guard_calls"], summary)
        self.assertEqual(3, summary["skipped_sink_auto_reachable"], summary)
        for suffix in (".pgso_dispatch", ".pgso_raw", ".pgso_impl"):
            self.assertNotIn(suffix, dis)
        fns = self._parse_functions(dis)
        for name in (
            "core.shared.debug_trace.emitPackedLogWords",
            "core.shared.debug_trace.emitPackedLog4",
            "core.shared.debug_trace.emitPackedLog0",
        ):
            self.assertIn(name, fns)
            self.assertRegex(fns[name][0][0], r"\bnoalias\b", fns[name][0])

    def test_compact_error_names_preserves_unrelated_pure_and_uncompressed_attrs(self) -> None:
        body = (
            self._error_names_table()
            + "define i8 @err_reader(i64 %e) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @pure_unrelated(ptr %p) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
        )
        _, comp_summary, comp_dis = self._run_checked(
            "err_ctrl_comp", "compact-error-names", self.INFLATE_ERR_STUB + body
        )
        self.assertTrue(comp_summary["compressed"], comp_summary)
        comp_fns = self._parse_functions(comp_dis)
        for attr in self.PURE_ATTRS:
            self.assertIn(attr, comp_fns["pure_unrelated"][1])

        _, plain_summary, plain_dis = self._run_checked("err_ctrl_plain", "compact-error-names", body)
        self.assertFalse(plain_summary.get("compressed", False), plain_summary)
        self.assertIn("@pgso.error_names = internal unnamed_addr constant", plain_dis)
        self.assertNotIn("__pgso_inflate_once", plain_dis)
        plain_fns = self._parse_functions(plain_dis)
        for name in ("err_reader", "pure_unrelated"):
            for attr in self.PURE_ATTRS:
                self.assertIn(attr, plain_fns[name][1], f"@{name} lost {attr}: {plain_fns[name][1]}")

    def test_randomized_lazy_inflate_modules_strip_forbidden_attrs_and_metadata(self) -> None:
        rng = random.Random(0x5EED6501)
        seen_passes: set[str] = set()
        failures: list[str] = []

        def pick_attrs(allow_spec: bool) -> list[str]:
            attrs: list[str] = []
            if rng.random() < 0.75:
                attrs.append(rng.choice(self.MEMORY_VARIANTS))
            for attr in ("nosync", "willreturn", "mustprogress"):
                if rng.random() < 0.6:
                    attrs.append(attr)
            if allow_spec and rng.random() < 0.5:
                attrs.append("speculatable")
            return attrs

        def format_meta_ops(ptr_expr: str, load_tags: list[str], use_struct: bool, use_range: bool) -> str:
            suffix = "".join(f", {tag}" for tag in load_tags)
            lines = []
            if use_range:
                lines.append(f"  %tok = call ptr @llvm.invariant.start.p0(i64 4, ptr {ptr_expr})")
            lines.append(f"  %mv = load i8, ptr {ptr_expr}, align 1{suffix}")
            if use_struct:
                lines.append(
                    f"  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr {ptr_expr}, i64 4, i1 false), !tbaa.struct !7"
                )
            if use_range:
                lines.append(f"  call void @llvm.invariant.end.p0(ptr %tok, i64 4, ptr {ptr_expr})")
            return "\n".join(lines) + "\n"

        for case_idx in range(20):
            command = rng.choice(("compress-cold-rodata", "compact-error-names"))
            seen_passes.add(command)
            depth = rng.randint(0, 2)
            leaf_attrs = pick_attrs(allow_spec=True)
            has_noalias = rng.random() < 0.5
            hops = []
            for hop_idx in range(depth):
                hops.append(
                    (
                        f"hop_{hop_idx}",
                        rng.choice(("call", "invoke", "alias_call", "alias_invoke")),
                        pick_attrs(allow_spec=True),
                        pick_attrs(allow_spec=False),
                    )
                )
            load_tags = [
                tag
                for tag in ("!invariant.load !0", "!tbaa !1", "!invariant.group !0", "!alias.scope !5", "!noalias !6")
                if rng.random() < 0.55
            ]
            use_struct = rng.random() < 0.5
            use_range = rng.random() < 0.5
            meta_place = rng.choice(("leaf", "callee", "caller"))
            if not (
                leaf_attrs
                or has_noalias
                or load_tags
                or use_struct
                or use_range
                or any(ha or ca for _, _, ha, ca in hops)
            ):
                leaf_attrs = ["memory(read)", "nosync"]

            uses_invoke = any(kind in ("invoke", "alias_invoke") for _, kind, _, _ in hops)
            parts = [self.META_DECLS]
            if uses_invoke:
                parts.append("declare i32 @__gxx_personality_v0(...)\n")
            noalias_tok = "noalias " if has_noalias else ""
            meta_block = format_meta_ops("%mp", load_tags, use_struct, use_range)
            affected_fns = ["leaf"]
            call_edges: list[tuple[str, str]] = []

            if command == "compress-cold-rodata":
                parts.append(self.INFLATE_RO_STUB)
                parts.append(self._cold_cstr("s_fuzz", f"fuzz_case_{case_idx}"))
                if meta_place == "callee":
                    parts.append(f"define internal i8 @callee_meta(ptr %mp, ptr %dst) noinline {{\n{meta_block}  ret i8 %mv\n}}\n")
                    meta_fn = "callee_meta"
                    leaf_meta = "  %mv = call i8 @callee_meta(ptr @s_fuzz, ptr %dst)\n"
                elif meta_place == "caller":
                    parts.append("define internal ptr @get_fuzz() cold minsize noinline {\n  ret ptr @s_fuzz\n}\n")
                    parts.append(
                        "define i8 @caller_meta(ptr %dst) noinline {\n"
                        "  %mp = call ptr @get_fuzz()\n"
                        f"{meta_block}  ret i8 %mv\n}}\n"
                    )
                    meta_fn = "caller_meta"
                    leaf_meta = "  %mv = load i8, ptr @s_fuzz, align 1\n"
                else:
                    meta_fn = "leaf"
                    leaf_meta = "  %mp = getelementptr i8, ptr @s_fuzz, i64 0\n" + meta_block
                parts.append(
                    f"define i8 @leaf(ptr {noalias_tok}%p, ptr %dst) cold minsize noinline {' '.join(leaf_attrs)} {{\n"
                    "  %pv = load i8, ptr %p, align 1\n"
                    f"{leaf_meta}"
                    "  %r = add i8 %pv, %mv\n"
                    "  ret i8 %r\n}\n"
                )
                if has_noalias:
                    parts.append(
                        "define i8 @seed_alias(ptr %dst) cold minsize noinline {\n"
                        "  %r = call i8 @leaf(ptr @s_fuzz, ptr %dst)\n"
                        "  ret i8 %r\n}\n"
                    )
                sig_types = "ptr, ptr"
                sig_params = "ptr %p, ptr %dst"
                sig_args = "ptr %p, ptr %dst"
                noalias_idx = 0
            else:
                parts.append(self.INFLATE_ERR_STUB)
                parts.append(self._error_names_table())
                if meta_place == "callee":
                    parts.append(f"define internal i8 @callee_meta(ptr %mp, ptr %dst) noinline {{\n{meta_block}  ret i8 %mv\n}}\n")
                    meta_fn = "callee_meta"
                    leaf_meta = "  %mv = call i8 @callee_meta(ptr %ep, ptr %dst)\n"
                elif meta_place == "caller":
                    parts.append(
                        "define internal ptr @get_fuzz(i64 %e) noinline {\n"
                        "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                        "  %ep = load ptr, ptr %slot, align 8\n"
                        "  ret ptr %ep\n}\n"
                        "define i8 @caller_meta(ptr %dst) noinline {\n"
                        "  %mp = call ptr @get_fuzz(i64 1)\n"
                        f"{meta_block}  ret i8 %mv\n}}\n"
                    )
                    meta_fn = "caller_meta"
                    leaf_meta = "  %mv = load i8, ptr %ep, align 1\n"
                else:
                    meta_fn = "leaf"
                    leaf_meta = "  %mp = getelementptr i8, ptr %ep, i64 0\n" + meta_block
                parts.append(
                    f"define i8 @leaf(i64 %e, ptr {noalias_tok}%p, ptr %dst) noinline {' '.join(leaf_attrs)} {{\n"
                    "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
                    "  %ep = load ptr, ptr %slot, align 8\n"
                    "  %pv = load i8, ptr %p, align 1\n"
                    f"{leaf_meta}"
                    "  %r = add i8 %pv, %mv\n"
                    "  ret i8 %r\n}\n"
                )
                if has_noalias:
                    parts.append(
                        "define i8 @seed_alias(ptr %dst) noinline {\n"
                        "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 1\n"
                        "  %ep = load ptr, ptr %slot, align 8\n"
                        "  %r = call i8 @leaf(i64 1, ptr %ep, ptr %dst)\n"
                        "  ret i8 %r\n}\n"
                    )
                sig_types = "i64, ptr, ptr"
                sig_params = "i64 %e, ptr %p, ptr %dst"
                sig_args = "i64 %e, ptr %p, ptr %dst"
                noalias_idx = 1

            prev_sym = "leaf"
            for hop_name, kind, hop_attrs, cs_attrs in hops:
                affected_fns.append(hop_name)
                target = prev_sym
                if kind in ("alias_call", "alias_invoke"):
                    target = f"alias_{hop_name}"
                    parts.append(f"@{target} = dso_local alias i8 ({sig_types}), ptr @{prev_sym}\n")
                call_edges.append((hop_name, target))
                cs_str = (" " + " ".join(cs_attrs)) if cs_attrs else ""
                if kind in ("invoke", "alias_invoke"):
                    parts.append(
                        f"define i8 @{hop_name}({sig_params}) noinline {' '.join(hop_attrs)} "
                        "personality ptr @__gxx_personality_v0 {\n"
                        "entry:\n"
                        f"  %v = invoke i8 @{target}({sig_args}){cs_str}\n"
                        "    to label %ok unwind label %lpad\n"
                        "ok:\n  ret i8 %v\n"
                        "lpad:\n  %lp = landingpad { ptr, i32 } cleanup\n  ret i8 0\n}\n"
                    )
                else:
                    parts.append(
                        f"define i8 @{hop_name}({sig_params}) noinline {' '.join(hop_attrs)} {{\n"
                        f"  %v = call i8 @{target}({sig_args}){cs_str}\n"
                        "  ret i8 %v\n}\n"
                    )
                prev_sym = hop_name

            parts.append(
                "define i8 @pure_unrelated(ptr %p) noinline memory(read) nosync willreturn mustprogress {\n"
                "  %v = load i8, ptr %p, align 1\n"
                "  ret i8 %v\n}\n"
            )
            parts.append(self.META_DEFS)

            _, summary, dis = self._run_checked(f"fuzz_{case_idx:02d}", command, "".join(parts))
            if command == "compress-cold-rodata":
                self.assertGreaterEqual(summary["chunks"], 1, (case_idx, summary))
            else:
                self.assertTrue(summary["compressed"], (case_idx, summary))
            fns = self._parse_functions(dis)
            for attr in self.PURE_ATTRS:
                self.assertIn(attr, fns["pure_unrelated"][1], (case_idx, fns["pure_unrelated"][1]))

            case_issues: list[str] = []
            for fn_name in affected_fns:
                bad = self._forbidden_attrs_in(fns[fn_name][1])
                if bad:
                    case_issues.append(f"@{fn_name} attrs={bad}")
            for caller, callee in call_edges:
                sites = self._callsite_attrs(dis, fns[caller][2], callee)
                self.assertTrue(sites, f"case {case_idx:02d}: expected call/invoke @{caller} -> @{callee}")
                for attrs in sites:
                    bad = self._forbidden_attrs_in(attrs)
                    if bad:
                        case_issues.append(f"@{caller}->@{callee} cs_attrs={bad}")
            if has_noalias and re.search(r"\bnoalias\b", fns["leaf"][0][noalias_idx]):
                case_issues.append("@leaf param kept noalias")
            bad_meta = self._forbidden_metadata_in_body(dis, fns[meta_fn][2])
            if bad_meta:
                case_issues.append(f"@{meta_fn} meta={bad_meta}")
            if case_issues:
                failures.append(f"case {case_idx:02d} ({command}, depth={depth}): " + "; ".join(case_issues))

        self.assertEqual({"compress-cold-rodata", "compact-error-names"}, seen_passes)
        self.assertEqual([], failures, "\n".join(failures))


@unittest.skipUnless(
    AVAILABLE
    and (LLVM_BIN / "llvm-dis").is_file()
    and (LLVM_BIN / "opt").is_file()
    and (LLVM_BIN / "llc").is_file(),
    "pinned LLVM 22 tools (llvm-as, llvm-dis, opt, llc) and libLLVM are required",
)
class LazyInflateSideEffectStrippingTests(LlvmCase):
    CLI = LazyInflateAttrAndMetadataCliTests

    def _run_checked(self, name: str, command: str, ir: str) -> tuple[pathlib.Path, dict, str]:
        return self.CLI._run_checked(self, name, command, ir)

    def _dis_verified(self, bitcode: pathlib.Path) -> str:
        return self.CLI._dis_verified(self, bitcode)

    def _verify(self, bitcode: pathlib.Path) -> None:
        self.CLI._verify(self, bitcode)

    def _opt_dis(self, bitcode: pathlib.Path, passes: str, tag: str) -> str:
        return self.CLI._opt_dis(self, bitcode, passes, tag)

    def test_compress_cold_rodata_strips_attrs_keeps_untainted_noalias_and_musttail(self) -> None:
        ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI._cold_cstr("s_attr", "attr_strip_payload")
            + "declare i32 @__gxx_personality_v0(...)\n"
            + "define internal i8 @read_cold(ptr noalias %p) cold minsize noinline nounwind "
            + "memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %a = load i8, ptr %p, align 1\n"
            + "  %b = load i8, ptr @s_attr, align 1\n"
            + "  %r = add i8 %a, %b\n"
            + "  ret i8 %r\n}\n"
            + "define internal i8 @read_argmem(ptr noalias %p) cold minsize noinline nounwind "
            + "memory(argmem: read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = load i8, ptr @s_attr, align 1\n"
            + "  %w = load i8, ptr %p, align 1\n"
            + "  %r = add i8 %v, %w\n"
            + "  ret i8 %r\n}\n"
            + "define internal i8 @read_inacc() cold minsize noinline nounwind "
            + "memory(inaccessiblemem: read) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr @s_attr, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define internal i8 @read_mixed() cold minsize noinline nounwind "
            + "memory(read, argmem: readwrite) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr @s_attr, align 1\n"
            + "  ret i8 %v\n}\n"
            + "@alias_h1 = internal alias i8 (ptr), ptr @read_cold\n"
            + "@alias_h2 = internal alias i8 (ptr), ptr @alias_h1\n"
            + "define i8 @mid_untainted_noalias(ptr noalias %u) noinline nounwind "
            + "memory(none) nosync speculatable willreturn mustprogress {\n"
            + "  %v = call i8 @alias_h2(ptr %u) memory(read) nosync willreturn mustprogress\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @invoke_caller(ptr %p) noinline memory(read) nosync speculatable willreturn mustprogress "
            + "personality ptr @__gxx_personality_v0 {\n"
            + "entry:\n"
            + "  %v = invoke i8 @alias_h2(ptr noalias %p) memory(read) nosync willreturn mustprogress\n"
            + "    to label %ok unwind label %lpad\n"
            + "ok:\n  ret i8 %v\n"
            + "lpad:\n  %lp = landingpad { ptr, i32 } cleanup\n  ret i8 0\n}\n"
            + "define i8 @tail_caller(ptr %p) noinline memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = musttail call i8 @read_cold(ptr %p)\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @unrelated_pure(ptr noalias %p) noinline nounwind "
            + "memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @entry(ptr %p) noinline {\n"
            + "  %a = call i8 @read_argmem(ptr %p)\n"
            + "  %b = call i8 @read_inacc()\n"
            + "  %c = call i8 @read_mixed()\n"
            + "  %d = add i8 %a, %b\n"
            + "  %e = add i8 %d, %c\n"
            + "  ret i8 %e\n}\n"
        )
        output, summary, dis = self._run_checked("inside_attrs", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self.CLI._parse_functions(dis)
        for name in (
            "read_cold",
            "read_argmem",
            "read_inacc",
            "read_mixed",
            "mid_untainted_noalias",
            "invoke_caller",
            "tail_caller",
        ):
            self.assertEqual([], self.CLI._forbidden_attrs_in(fns[name][1]), (name, fns[name][1]))
        self.assertIn("nounwind", fns["read_cold"][1])
        self.assertIn("minsize", fns["read_cold"][1])
        self.assertNotRegex(fns["read_cold"][0][0], r"\bnoalias\b")
        self.assertRegex(fns["mid_untainted_noalias"][0][0], r"\bnoalias\b")
        for caller, callee in (("mid_untainted_noalias", "alias_h2"), ("invoke_caller", "alias_h2")):
            sites = self.CLI._callsite_attrs(dis, fns[caller][2], callee)
            self.assertTrue(sites, (caller, callee))
            for attrs in sites:
                self.assertEqual([], self.CLI._forbidden_attrs_in(attrs), (caller, callee, attrs))
        self.assertNotRegex(fns["invoke_caller"][2], r"@alias_h2\(ptr[^)]*\bnoalias\b")
        self.assertIn("musttail call", fns["tail_caller"][2])
        for attr in (*self.CLI.PURE_ATTRS, "speculatable"):
            self.assertIn(attr, fns["unrelated_pure"][1])
        self.assertRegex(fns["unrelated_pure"][0][0], r"\bnoalias\b")

        opt_dis = self._opt_dis(output, "default<O2>,ipsccp,always-inline,attributor,verify", "opt")
        opt_fns = self.CLI._parse_functions(opt_dis)
        body = opt_fns["read_inacc"][2]
        self.assertLess(body.index("pgso.ensure_cold_rodata.0"), body.index("load i8"))
        asm = subprocess.check_output(
            [str(LLVM_BIN / "llc"), "-O=2", "-mtriple=arm64-apple-darwin", str(output), "-o", "-"],
            text=True,
        )
        self.assertIn("_read_cold:", asm)

    def test_compress_cold_rodata_metadata_escapes_and_multihop_out_param(self) -> None:
        base_ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI.META_DECLS
            + self.CLI._cold_cstr("s_esc", "escape_taint_payload")
            + "@ptr_table = internal global ptr null, align 8\n"
            + "define internal void @leaf_out(ptr %out) cold minsize noinline {\n"
            + "  store ptr @s_esc, ptr %out, align 8\n"
            + "  ret void\n}\n"
            + "define internal void @mid_out(ptr %out2) noinline {\n"
            + "  call void @leaf_out(ptr %out2)\n"
            + "  ret void\n}\n"
            + "define i8 @top_out() noinline {\n"
            + "  %slot = alloca ptr, align 8\n"
            + "  call void @mid_out(ptr %slot)\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @expr_paths(i1 %c, ptr %other, ptr %dst) cold minsize noinline {\n"
            + "entry:\n"
            + "  %g = getelementptr i8, ptr @s_esc, i64 2\n"
            + "  %sel = select i1 %c, ptr %g, ptr %other\n"
            + "  br i1 %c, label %t, label %f\n"
            + "t:\n  br label %join\n"
            + "f:\n  br label %join\n"
            + "join:\n"
            + "  %ph = phi ptr [ %sel, %t ], [ %other, %f ]\n"
            + "  %iv = ptrtoint ptr %ph to i64\n"
            + "  %ip = inttoptr i64 %iv to ptr\n"
            + "  %agg = insertvalue { ptr, i64 } poison, ptr %ip, 0\n"
            + "  %ex = extractvalue { ptr, i64 } %agg, 0\n"
            + "  %sp = alloca ptr, align 8\n"
            + "  store ptr %ex, ptr %sp, align 8\n"
            + "  %re = load ptr, ptr %sp, align 8\n"
            + "  store ptr %re, ptr @ptr_table, align 8\n"
            + "  %gv = load ptr, ptr @ptr_table, align 8\n"
            + "  %orphan = call ptr @llvm.invariant.start.p0(i64 4, ptr %gv)\n"
            + "  %tok = call ptr @llvm.invariant.start.p0(i64 4, ptr %ex)\n"
            + "  %v1 = load i8, ptr %gv, align 1, !invariant.load !0, !tbaa !1\n"
            + "  %v2 = load i8, ptr %ex, align 1, !tbaa !2\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %gv, i64 4, i1 false), !tbaa.struct !7, !noalias !6, !alias.scope !5\n"
            + "  call void @llvm.invariant.end.p0(ptr %tok, i64 4, ptr %ex)\n"
            + "  %r = add i8 %v1, %v2\n"
            + "  ret i8 %r\n}\n"
            + "define i8 @unrelated_load(ptr %u) noinline {\n"
            + "  %v = load i8, ptr %u, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + self.CLI.META_DEFS
        )
        _, summary, dis = self._run_checked("inside_meta_multihop", "compress-cold-rodata", base_ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self.CLI._parse_functions(dis)
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(dis, fns["top_out"][2]))
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(dis, fns["expr_paths"][2]))
        self.assertIn("!tbaa !", fns["expr_paths"][2])
        self.assertIn("!invariant.load", fns["unrelated_load"][2])

        for tag, extra in (
            (
                "reloaded_out",
                "define internal void @leaf_r(ptr %o) cold minsize noinline {\n"
                "  store ptr @s_h, ptr %o, align 8\n  ret void\n}\n"
                "define void @caller_r(ptr %pp) noinline {\n"
                "  %o = load ptr, ptr %pp, align 8\n"
                "  call void @leaf_r(ptr %o)\n  ret void\n}\n",
            ),
            (
                "addr_taken_ret",
                "@g_fp = global ptr @get_h, align 8\n"
                "define internal ptr @get_h() cold minsize noinline {\n  ret ptr @s_h\n}\n",
            ),
            (
                "heap_store",
                "define void @store_h(ptr %heap) cold minsize noinline {\n"
                "  store ptr @s_h, ptr %heap, align 8\n  ret void\n}\n",
            ),
        ):
            with self.subTest(tag):
                esc_ir = (
                    self.CLI.INFLATE_RO_STUB
                    + self.CLI._cold_cstr("s_h", f"heap_{tag}_payload")
                    + extra
                    + "define i8 @other_reader(ptr %p) noinline {\n"
                    + "  %v1 = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
                    + "  %v2 = load i8, ptr %p, align 1, !tbaa !2\n"
                    + "  %r = add i8 %v1, %v2\n  ret i8 %r\n}\n"
                    + self.CLI.META_DEFS
                )
                _, esc_summary, esc_dis = self._run_checked(f"inside_{tag}", "compress-cold-rodata", esc_ir)
                self.assertEqual(1, esc_summary["chunks"], esc_summary)
                esc_fns = self.CLI._parse_functions(esc_dis)
                self.assertEqual([], self.CLI._forbidden_metadata_in_body(esc_dis, esc_fns["other_reader"][2]))
                self.assertIn("!tbaa !", esc_fns["other_reader"][2])

        ind_ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI._cold_cstr("s_ind", "indirect_call_payload")
            + "@cb_slot = global ptr @cb, align 8\n"
            + "define internal i8 @cb(ptr %p) noinline {\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @dispatch_ind(ptr %fp) cold minsize noinline {\n"
            + "  %v = call i8 %fp(ptr @s_ind)\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @keep_meta(ptr %u) noinline {\n"
            + "  %v = load i8, ptr %u, align 1, !invariant.load !0\n"
            + "  ret i8 %v\n}\n"
            + self.CLI.META_DEFS
        )
        _, _, ind_dis = self._run_checked("inside_ind", "compress-cold-rodata", ind_ir)
        ind_fns = self.CLI._parse_functions(ind_dis)
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(ind_dis, ind_fns["cb"][2]))
        self.assertIn("!invariant.load", ind_fns["keep_meta"][2])

    def test_compact_error_names_compressed_vs_uncompressed_spill_and_select(self) -> None:
        body = (
            self.CLI.META_DECLS
            + self.CLI._error_names_table(24)
            + "define internal i8 @read_entry(ptr %entry) noinline {\n"
            + "  %p = load ptr, ptr %entry, align 8\n"
            + "  %tok = call ptr @llvm.invariant.start.p0(i64 4, ptr %p)\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1, !invariant.group !0, !alias.scope !5, !noalias !6\n"
            + "  call void @llvm.invariant.end.p0(ptr %tok, i64 4, ptr %p)\n"
            + "  ret i8 %v\n}\n"
            + "define internal i8 @use_spill(i64 %e) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            + "  %v = call i8 @read_entry(ptr %slot)\n"
            + "  ret i8 %v\n}\n"
            + "@alias_spill = dso_local alias i8 (i64), ptr @use_spill\n"
            + "define i8 @call_alias(i64 %e) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %v = call i8 @alias_spill(i64 %e)\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @use_select(i1 %c, i64 %e, ptr %fallback) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %slot = getelementptr inbounds nuw [16 x i8], ptr @__zig_error_name_table, i64 %e\n"
            + "  %pick = select i1 %c, ptr %slot, ptr %fallback\n"
            + "  %p = load ptr, ptr %pick, align 8\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @unrelated_pure(ptr %p) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0\n"
            + "  ret i8 %v\n}\n"
            + self.CLI.META_DEFS
        )
        comp_bc, comp_sum, comp_dis = self._run_checked(
            "inside_err_comp", "compact-error-names", self.CLI.INFLATE_ERR_STUB + body
        )
        self.assertTrue(comp_sum.get("compressed"), comp_sum)
        comp_fns = self.CLI._parse_functions(comp_dis)
        for name in ("use_spill", "call_alias", "use_select"):
            self.assertEqual([], self.CLI._forbidden_attrs_in(comp_fns[name][1]), name)
        for name in ("read_entry", "use_select"):
            self.assertEqual([], self.CLI._forbidden_metadata_in_body(comp_dis, comp_fns[name][2]), name)
        for attr in self.CLI.PURE_ATTRS:
            self.assertIn(attr, comp_fns["unrelated_pure"][1])
        self.assertIn("!invariant.load", comp_fns["unrelated_pure"][2])
        self._opt_dis(comp_bc, "default<O2>,verify", "o2")

        _, plain_sum, plain_dis = self._run_checked("inside_err_plain", "compact-error-names", body)
        self.assertFalse(plain_sum.get("compressed", False), plain_sum)
        plain_fns = self.CLI._parse_functions(plain_dis)
        for name in ("use_spill", "call_alias", "use_select"):
            for attr in self.CLI.PURE_ATTRS:
                self.assertIn(attr, plain_fns[name][1], name)
        self.assertIn("!invariant.load", plain_fns["read_entry"][2])

    def test_debug_trace_sink_split_strips_caller_attrs_and_preserves_readonly_and_raw(self) -> None:
        ir = self.CLI._split_sink_ir(self.CLI, with_metadata=True)
        ir = ir.replace("ptr noalias %t", "ptr noalias readonly %t")
        ir = ir.replace(
            "define internal void @on_sig(i32 %sig) {",
            "define internal void @on_sig(i32 %sig) memory(read) nosync willreturn mustprogress {",
        )
        ir = ir.replace(
            "define void @normal_caller() {",
            "define void @normal_caller() memory(read) nosync speculatable willreturn mustprogress {",
        )
        _, auto_summary, auto_dis = self._run_checked("inside_sink_auto", "compress-cold-rodata", ir)
        self.assertEqual(0, auto_summary["items"], auto_summary)
        self.assertEqual(0, auto_summary["guard_calls"], auto_summary)
        self.assertEqual(3, auto_summary["skipped_sink_auto_reachable"], auto_summary)
        for suffix in (".pgso_dispatch", ".pgso_raw", ".pgso_impl"):
            self.assertNotIn(suffix, auto_dis)
        auto_fns = self.CLI._parse_functions(auto_dis)
        self.assertRegex(auto_fns["core.shared.debug_trace.emitPackedLog4"][0][0], r"\bnoalias\b")
        self.assertRegex(auto_fns["core.shared.debug_trace.emitPackedLog4"][0][0], r"\breadonly\b")
        for attr in self.CLI.PURE_ATTRS:
            self.assertIn(attr, auto_fns["on_sig"][1])

        guarded_ir = ir.replace(
            "  call fastcc void @core.shared.debug_trace.emitPackedLog4(ptr @s_sig_4, i64 1, i64 2, i64 3, i64 4)\n",
            "",
        )
        output, summary, dis = self._run_checked("inside_sink_guarded", "compress-cold-rodata", guarded_ir)
        self.assertEqual(2, summary["items"], summary)
        self.assertEqual(1, summary["guard_calls"], summary)
        self.assertEqual(0, summary["skipped_sink_auto_reachable"], summary)
        for suffix in (".pgso_dispatch", ".pgso_raw", ".pgso_impl"):
            self.assertNotIn(suffix, dis)
        fns = self.CLI._parse_functions(dis)
        for name in (
            "core.shared.debug_trace.emitPackedLogWords",
            "core.shared.debug_trace.emitPackedLog4",
            "core.shared.debug_trace.emitPackedLog0",
            "normal_caller",
        ):
            self.assertEqual([], self.CLI._forbidden_attrs_in(fns[name][1]), (name, fns[name][1]))
        for name in (
            "core.shared.debug_trace.emitPackedLogWords",
            "core.shared.debug_trace.emitPackedLog4",
            "core.shared.debug_trace.emitPackedLog0",
        ):
            self.assertNotRegex(fns[name][0][0], r"\bnoalias\b", name)
            self.assertRegex(fns[name][0][0], r"\breadonly\b", name)
        for attr in self.CLI.PURE_ATTRS:
            self.assertIn(attr, fns["on_sig"][1])
        self.assertEqual(
            [],
            self.CLI._forbidden_metadata_in_body(dis, fns["core.shared.debug_trace.emitPackedLogWords"][2]),
        )
        self._opt_dis(output, "default<O2>,verify", "o2")

    def test_strip_inflate_side_effects_direct_helper(self) -> None:
        from scripts.pgso import ir_size

        ir = (
            self.CLI.META_DEFS
            + "@buf = internal global [8 x i8] zeroinitializer, align 1\n"
            + "declare i32 @__gxx_personality_v0(...)\n"
            + "define void @seeded_ext(ptr noalias %p) noinline memory(read) nosync speculatable willreturn mustprogress {\n"
            + "  %v = load i8, ptr %p, align 1\n  ret void\n}\n"
            + "define void @caller_inv(ptr %p) noinline memory(read) nosync speculatable willreturn mustprogress "
            + "personality ptr @__gxx_personality_v0 {\n"
            + "entry:\n"
            + "  invoke void @seeded_ext(ptr noalias %p) memory(read) nosync willreturn mustprogress\n"
            + "    to label %ok unwind label %lpad\n"
            + "ok:\n  ret void\n"
            + "lpad:\n  %lp = landingpad { ptr, i32 } cleanup\n  ret void\n}\n"
            + "define void @skipped_raw(ptr noalias %p) noinline memory(read) nosync willreturn mustprogress {\n"
            + "  call void @seeded_ext(ptr noalias %p) memory(read) nosync willreturn mustprogress\n"
            + "  ret void\n}\n"
            + "define i8 @ignored_helper() noinline {\n"
            + "  %v = load i8, ptr @buf, align 1, !invariant.load !0\n"
            + "  ret i8 %v\n}\n"
        )
        src = self.assemble("inside_direct", ir)
        out = self.root / "inside_direct.out.bc"
        ll = ir_size.Llvm(LIBLLVM)
        ctx, mod = ll.load(src)
        seeded = ll.GetNamedFunction(mod, b"seeded_ext")
        skipped = ll.GetNamedFunction(mod, b"skipped_raw")
        ignored = ll.GetNamedFunction(mod, b"ignored_helper")
        buf = ll.GetNamedGlobal(mod, b"buf")
        ir_size._strip_inflate_side_effects(
            ll, ctx, mod, [seeded], [buf], skip_fns=[skipped], ignore_values=[ignored]
        )
        ll.save(mod, out)
        dis = self._dis_verified(out)
        fns = self.CLI._parse_functions(dis)
        self.assertEqual([], self.CLI._forbidden_attrs_in(fns["seeded_ext"][1]))
        self.assertNotRegex(fns["seeded_ext"][0][0], r"\bnoalias\b")
        self.assertEqual([], self.CLI._forbidden_attrs_in(fns["caller_inv"][1]))
        sites = self.CLI._callsite_attrs(dis, fns["caller_inv"][2], "seeded_ext")
        self.assertTrue(sites)
        self.assertEqual([], self.CLI._forbidden_attrs_in(sites[0]))
        self.assertNotRegex(fns["caller_inv"][2], r"@seeded_ext\(ptr[^)]*\bnoalias\b")
        for attr in self.CLI.PURE_ATTRS:
            self.assertIn(attr, fns["skipped_raw"][1])
        self.assertRegex(fns["skipped_raw"][0][0], r"\bnoalias\b")
        self.assertIn("!invariant.load", fns["ignored_helper"][2])

    def test_compress_cold_rodata_strips_callsite_speculatable(self) -> None:
        ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI._cold_cstr("s_spec", "callsite_spec_payload")
            + "declare i32 @__gxx_personality_v0(...)\n"
            + "define internal i8 @read_spec() cold minsize noinline speculatable "
            + "memory(read) nosync willreturn mustprogress {\n"
            + "  %v = load i8, ptr @s_spec, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @call_spec() noinline speculatable memory(read) nosync willreturn mustprogress {\n"
            + "  %v = call i8 @read_spec() speculatable memory(read) nosync willreturn mustprogress\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @invoke_spec() noinline speculatable memory(read) nosync willreturn mustprogress "
            + "personality ptr @__gxx_personality_v0 {\n"
            + "entry:\n"
            + "  %v = invoke i8 @read_spec() speculatable memory(read) nosync willreturn mustprogress\n"
            + "    to label %ok unwind label %lpad\n"
            + "ok:\n  ret i8 %v\n"
            + "lpad:\n  %lp = landingpad { ptr, i32 } cleanup\n  ret i8 0\n}\n"
        )
        _, summary, dis = self._run_checked("inside_cs_spec", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self.CLI._parse_functions(dis)
        for name in ("read_spec", "call_spec", "invoke_spec"):
            self.assertEqual([], self.CLI._forbidden_attrs_in(fns[name][1]), (name, fns[name][1]))
        for caller in ("call_spec", "invoke_spec"):
            sites = self.CLI._callsite_attrs(dis, fns[caller][2], "read_spec")
            self.assertTrue(sites, caller)
            for attrs in sites:
                self.assertEqual([], self.CLI._forbidden_attrs_in(attrs), (caller, attrs))

    def test_compress_cold_rodata_strips_callsite_alias_metadata(self) -> None:
        ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI._cold_cstr("s_alias", "callsite_alias_payload")
            + "define internal i8 @touch_cold() cold minsize noinline {\n"
            + "  %v = load i8, ptr @s_alias, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define internal i8 @helper(ptr %p) noinline memory(read) willreturn nounwind {\n"
            + "  %v = load i8, ptr %p, align 1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @caller(ptr %p) noinline {\n"
            + "  %a = call i8 @helper(ptr %p), !alias.scope !5, !noalias !6\n"
            + "  %t = call i8 @touch_cold(), !noalias !5, !alias.scope !6, !tbaa !1, !tbaa.struct !7\n"
            + "  %b = call i8 @helper(ptr %p), !alias.scope !5, !noalias !6\n"
            + "  %r = add i8 %a, %b\n"
            + "  ret i8 %r\n}\n"
            + self.CLI.META_DEFS
        )
        output, summary, dis = self._run_checked("inside_cs_alias", "compress-cold-rodata", ir)
        self.assertEqual(1, summary["chunks"], summary)
        caller_body = self.CLI._parse_functions(dis)["caller"][2]
        touch_lines = [line for line in caller_body.splitlines() if "@touch_cold(" in line]
        self.assertEqual(1, len(touch_lines), caller_body)
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(dis, touch_lines[0]), touch_lines[0])
        opt_dis = self._opt_dis(output, "default<O2>", "o2")
        opt_caller = self.CLI._parse_functions(opt_dis)["caller"][2]
        self.assertEqual(2, len(re.findall(r"\bcall\b[^\n]*@helper\(", opt_caller)), opt_caller)

    def test_compress_cold_rodata_memcpy_ptr_bearing_and_tbaa(self) -> None:
        sret_ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI.META_DECLS
            + self.CLI._cold_cstr("s_mc", "memcpy_sret_payload")
            + "define internal void @make_slice(ptr sret({ ptr, i64 }) align 8 %out) cold minsize noinline {\n"
            + "  %tmp = alloca { ptr, i64 }, align 8\n"
            + "  store ptr @s_mc, ptr %tmp, align 8\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 %tmp, i64 16, i1 false), !tbaa !1\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 %tmp, i64 16, i1 false), !tbaa !2\n"
            + "  ret void\n}\n"
            + "define i8 @read_sret() noinline {\n"
            + "  %slot = alloca { ptr, i64 }, align 8\n"
            + "  call void @make_slice(ptr sret({ ptr, i64 }) align 8 %slot)\n"
            + "  %p = load ptr, ptr %slot, align 8\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + "define i8 @unrelated_load(ptr %u) noinline {\n"
            + "  %v = load i8, ptr %u, align 1, !invariant.load !0\n"
            + "  ret i8 %v\n}\n"
            + self.CLI.META_DEFS
        )
        _, summary, dis = self._run_checked("inside_mc_sret", "compress-cold-rodata", sret_ir)
        self.assertEqual(1, summary["chunks"], summary)
        fns = self.CLI._parse_functions(dis)
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(dis, fns["make_slice"][2]))
        self.assertIn("!tbaa !", fns["make_slice"][2])
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(dis, fns["read_sret"][2]))
        self.assertIn("!invariant.load", fns["unrelated_load"][2])

        heap_ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI.META_DECLS
            + self.CLI._cold_cstr("s_mc", "memcpy_heap_payload")
            + "define void @copy_to_heap(ptr %heap) cold minsize noinline {\n"
            + "  %tmp = alloca ptr, align 8\n"
            + "  store ptr @s_mc, ptr %tmp, align 8\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %heap, ptr align 8 %tmp, i64 8, i1 false), !tbaa !1\n"
            + "  ret void\n}\n"
            + "define i8 @other_reader(ptr %p) noinline {\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + self.CLI.META_DEFS
        )
        _, heap_sum, heap_dis = self._run_checked("inside_mc_heap", "compress-cold-rodata", heap_ir)
        self.assertEqual(1, heap_sum["chunks"], heap_sum)
        heap_fns = self.CLI._parse_functions(heap_dis)
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(heap_dis, heap_fns["copy_to_heap"][2]))
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(heap_dis, heap_fns["other_reader"][2]))

        tbl_ir = (
            self.CLI.INFLATE_RO_STUB
            + self.CLI.META_DECLS
            + self.CLI._cold_cstr("s_mc", "memcpy_tbl_payload")
            + "@tbl = internal constant { ptr, i64 } { ptr @s_mc, i64 16 }, align 8\n"
            + "define void @copy_tbl(ptr %heap) cold minsize noinline {\n"
            + "  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %heap, ptr align 8 @tbl, i64 16, i1 false), !tbaa !1\n"
            + "  ret void\n}\n"
            + "define i8 @other_reader(ptr %p) noinline {\n"
            + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
            + "  ret i8 %v\n}\n"
            + self.CLI.META_DEFS
        )
        _, tbl_sum, tbl_dis = self._run_checked("inside_mc_tbl", "compress-cold-rodata", tbl_ir)
        self.assertEqual(1, tbl_sum["chunks"], tbl_sum)
        tbl_fns = self.CLI._parse_functions(tbl_dis)
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(tbl_dis, tbl_fns["copy_tbl"][2]))
        self.assertEqual([], self.CLI._forbidden_metadata_in_body(tbl_dis, tbl_fns["other_reader"][2]))

    def test_compress_cold_rodata_external_return_escapes(self) -> None:
        for linkage, expect_escape in (("", True), ("internal ", False)):
            with self.subTest(linkage=linkage or "external"):
                ir = (
                    self.CLI.INFLATE_RO_STUB
                    + self.CLI._cold_cstr("s_ret", f"ret_{linkage.strip() or 'ext'}_payload")
                    + f"define {linkage}ptr @get_ptr() cold minsize noinline {{\n"
                    + "  ret ptr @s_ret\n}\n"
                    + "define i8 @keep_live() noinline {\n"
                    + "  %p = call ptr @get_ptr()\n"
                    + "  %v = load i8, ptr %p, align 1\n"
                    + "  ret i8 %v\n}\n"
                    + "define i8 @other_reader(ptr %p) noinline {\n"
                    + "  %v = load i8, ptr %p, align 1, !invariant.load !0, !tbaa !1\n"
                    + "  ret i8 %v\n}\n"
                    + self.CLI.META_DEFS
                )
                _, summary, dis = self._run_checked(
                    f"inside_ret_{linkage.strip() or 'ext'}", "compress-cold-rodata", ir
                )
                self.assertEqual(1, summary["chunks"], summary)
                body = self.CLI._parse_functions(dis)["other_reader"][2]
                if expect_escape:
                    self.assertEqual([], self.CLI._forbidden_metadata_in_body(dis, body))
                else:
                    self.assertIn("!invariant.load", body)

    def test_compress_cold_rodata_excludes_live_startup_network_prefixes(self) -> None:
        live_fns = (
            ("s_tls", "crypto.tls.Client.init", "tls_handshake_payload_"),
            ("s_25519", "crypto.25519.curve25519.Curve25519.clampedMul", "curve25519_payload_"),
            ("s_cat", "core.gateway.model_catalog.modelTierRank", "model_catalog_payload_"),
            ("s_gwerr", "core.shared.gateway_error_format.formatFallbackBounded", "gateway_err_payload_"),
            ("s_diff", "core.output.diff.reviewElisionText", "diff_elision_payload_"),
            ("s_http", "http.Client.connect", "http_client_payload_"),
            ("s_float", "fmt.parse_float.parseFloat__func_1", "parse_float_payload_"),
            ("s_print", "mem.print__func_1", "mem_print_payload_"),
        )
        globals_ir = "".join(
            self.CLI._cold_cstr(sym, text * 16) for sym, _, text in live_fns
        ) + self.CLI._cold_cstr("s_cold", "unrelated_cold_payload_" * 16)
        fns_ir = "".join(
            f'define internal ptr @"{fn_name}"() cold minsize noinline {{\n  ret ptr @{sym}\n}}\n'
            for sym, fn_name, _ in live_fns
        ) + 'define internal ptr @"cold.unrelated.helper"() cold minsize noinline {\n  ret ptr @s_cold\n}\n'
        ir = self.CLI.INFLATE_RO_STUB + globals_ir + fns_ir
        _, summary, dis = self._run_checked(
            "live_startup_rodata_exclude", "compress-cold-rodata", ir
        )
        self.assertEqual(1, summary["chunks"], summary)
        self.assertEqual(1, summary["items"], summary)
        self.assertEqual(1, summary["guard_calls"], summary)
        self.assertEqual(len(live_fns), summary.get("excluded_live_startup"), summary)
        parsed = self.CLI._parse_functions(dis)
        for _, fn_name, _ in live_fns:
            self.assertNotIn("pgso.ensure_cold_rodata", parsed[fn_name][2], fn_name)
        self.assertIn("pgso.ensure_cold_rodata", parsed["cold.unrelated.helper"][2])


class _FakeStripLlvm:
    """Minimal in-memory LLVM-C double using integer handles for unconditional fuzzing."""

    def __init__(self, attr_kinds: dict[str, int]) -> None:
        self._next = 1
        self.attr_kinds = dict(attr_kinds)
        self.md_kinds: dict[str, int] = {}
        self.mdnodes: dict[int, list[int | None]] = {}
        self.mdstrings: set[int] = set()
        self.const_ints: dict[int, int] = {}
        self.types: dict[int, int] = {}
        self.val_type: dict[int, int] = {}
        self.names: dict[int, str] = {}
        self.tag: dict[int, str] = {}
        self.linkage: dict[int, int] = {}
        self.is_decl: set[int] = set()
        self.functions: list[int] = []
        self.params: dict[int, list[int]] = {}
        self.blocks: dict[int, list[int]] = {}
        self.block_parent: dict[int, int] = {}
        self.insts: dict[int, list[int]] = {}
        self.inst_parent: dict[int, int] = {}
        self.opcode: dict[int, int] = {}
        self.operands: dict[int, list[int]] = {}
        self.called: dict[int, int] = {}
        self.num_args: dict[int, int] = {}
        self.alias_target: dict[int, int] = {}
        self.users: dict[int, list[int]] = {}
        self.md: dict[int, dict[int, int]] = {}
        self.fn_attrs: dict[int, set[tuple[int, int]]] = {}
        self.cs_attrs: dict[int, set[tuple[int, int]]] = {}
        self.removed_fn: list[tuple[int, int, int]] = []
        self.removed_cs: list[tuple[int, int, int]] = []
        self.erased: list[int] = []
        self.erased_set: set[int] = set()
        self.rauw_log: list[tuple[int, int]] = []

    def _id(self) -> int:
        vid = self._next
        self._next += 1
        return vid

    def mk_type(self, kind: int) -> int:
        tid = self._id()
        self.types[tid] = kind
        return tid

    def mk_const_int(self, val: int, ty: int) -> int:
        vid = self._id()
        self.tag[vid] = "cint"
        self.val_type[vid] = ty
        self.const_ints[vid] = val
        self.users[vid] = []
        return vid

    def mk_mdstring(self) -> int:
        mid = self._id()
        self.mdstrings.add(mid)
        return mid

    def mk_mdnode(self, ops: list[int | None]) -> int:
        mid = self._id()
        self.mdnodes[mid] = list(ops)
        return mid

    def add_use(self, val: int, user: int) -> None:
        self.users.setdefault(val, []).append(user)

    def mk_global(self, name: str, ty: int, linkage: int) -> int:
        gid = self._id()
        self.tag[gid] = "global"
        self.names[gid] = name
        self.val_type[gid] = ty
        self.linkage[gid] = linkage
        self.users[gid] = []
        return gid

    def mk_alias(self, name: str, target: int, ty: int) -> int:
        aid = self._id()
        self.tag[aid] = "alias"
        self.names[aid] = name
        self.alias_target[aid] = target
        self.val_type[aid] = ty
        self.users[aid] = []
        if target:
            self.add_use(target, aid)
        return aid

    def mk_cexpr(self, op: int, ops: list[int], ty: int) -> int:
        cid = self._id()
        self.tag[cid] = "cexpr"
        self.opcode[cid] = op
        self.operands[cid] = list(ops)
        self.val_type[cid] = ty
        self.users[cid] = []
        for o in ops:
            self.add_use(o, cid)
        return cid

    def mk_fn(self, name: str, param_tys: list[int], fn_ty: int, decl: bool = False) -> int:
        fid = self._id()
        self.tag[fid] = "fn"
        self.names[fid] = name
        self.val_type[fid] = fn_ty
        self.functions.append(fid)
        self.users[fid] = []
        self.fn_attrs[fid] = set()
        if decl:
            self.is_decl.add(fid)
        self.params[fid] = []
        for pty in param_tys:
            pid = self._id()
            self.tag[pid] = "arg"
            self.val_type[pid] = pty
            self.users[pid] = []
            self.params[fid].append(pid)
        self.blocks[fid] = []
        return fid

    def mk_block(self, fn: int) -> int:
        bid = self._id()
        self.blocks[fn].append(bid)
        self.block_parent[bid] = fn
        self.insts[bid] = []
        return bid

    def mk_inst(self, bb: int, itag: str, ty: int, ops: list[int], *, op: int = 0, callee: int = 0, n_args: int | None = None) -> int:
        iid = self._id()
        self.tag[iid] = itag
        self.val_type[iid] = ty
        self.opcode[iid] = op
        self.operands[iid] = list(ops)
        self.inst_parent[iid] = bb
        self.insts[bb].append(iid)
        self.users[iid] = []
        self.md[iid] = {}
        self.cs_attrs[iid] = set()
        if callee:
            self.called[iid] = callee
            self.num_args[iid] = len(ops) if n_args is None else n_args
            self.add_use(callee, iid)
        for o in ops:
            if o:
                self.add_use(o, iid)
        return iid

    def kind(self, name: str) -> int:
        return self.attr_kinds.get(name, 0)

    def name(self, val: int) -> str:
        return self.names.get(val, "")

    def GetMDKindIDInContext(self, ctx, raw: bytes, length: int) -> int:
        key = raw[:length].decode()
        if key not in self.md_kinds:
            self.md_kinds[key] = len(self.md_kinds) + 1
        return self.md_kinds[key]

    def GetMetadata(self, inst: int, kind: int):
        return self.md.get(inst, {}).get(kind)

    def SetMetadata(self, inst: int, kind: int, val) -> None:
        if val is None:
            self.md.setdefault(inst, {}).pop(kind, None)
        else:
            self.md.setdefault(inst, {})[kind] = val

    def GetMDNodeNumOperands(self, md: int) -> int:
        return len(self.mdnodes[md])

    def GetMDNodeOperands(self, md: int, out) -> None:
        for i, op in enumerate(self.mdnodes[md]):
            out[i] = op

    def IsAMDString(self, val) -> bool:
        return val in self.mdstrings

    def IsAConstantInt(self, val) -> bool:
        return val in self.const_ints

    def ConstZExt(self, val: int) -> int:
        return self.const_ints[val]

    def FirstFunction(self, mod):
        return self.functions[0] if self.functions else None

    def NextFunction(self, fn: int):
        idx = self.functions.index(fn) + 1
        return self.functions[idx] if idx < len(self.functions) else None

    def IsDeclaration(self, fn: int) -> bool:
        return fn in self.is_decl

    def GetLinkage(self, val: int) -> int:
        return self.linkage.get(val, 0)

    def FirstBlock(self, fn: int):
        bs = self.blocks.get(fn, ())
        return bs[0] if bs else None

    def NextBlock(self, bb: int):
        bs = self.blocks[self.block_parent[bb]]
        idx = bs.index(bb) + 1
        return bs[idx] if idx < len(bs) else None

    def FirstInstruction(self, bb: int):
        ins = self.insts[bb]
        return ins[0] if ins else None

    def NextInstruction(self, inst: int):
        ins = self.insts[self.inst_parent[inst]]
        idx = ins.index(inst) + 1
        return ins[idx] if idx < len(ins) else None

    def InstParent(self, inst: int) -> int:
        return self.inst_parent[inst]

    def BlockParent(self, bb: int) -> int:
        return self.block_parent[bb]

    def _active_users(self, val: int) -> list[int]:
        return [u for u in self.users.get(val, ()) if u not in self.erased_set]

    def FirstUse(self, val: int):
        us = self._active_users(val)
        return (us, 0) if us else None

    def NextUse(self, use):
        us, idx = use
        return (us, idx + 1) if idx + 1 < len(us) else None

    def GetUser(self, use) -> int:
        return use[0][use[1]]

    def IsAFunction(self, v) -> bool:
        return self.tag.get(v) == "fn"

    def IsAGlobalVariable(self, v) -> bool:
        return self.tag.get(v) == "global"

    def IsAGlobalAlias(self, v) -> bool:
        return self.tag.get(v) == "alias"

    def AliasTarget(self, v: int) -> int:
        return self.alias_target[v]

    def IsAConstantExpr(self, v) -> bool:
        return self.tag.get(v) == "cexpr"

    def IsConstant(self, v) -> bool:
        return self.tag.get(v) in ("global", "alias", "cexpr", "cint", "fn")

    def ConstOpcode(self, v: int) -> int:
        return self.opcode.get(v, 0)

    def IsAInstruction(self, v) -> bool:
        return v in self.inst_parent

    def IsALoadInst(self, v) -> bool:
        return self.tag.get(v) == "load"

    def IsAStoreInst(self, v) -> bool:
        return self.tag.get(v) == "store"

    def IsAGEPInst(self, v) -> bool:
        return self.tag.get(v) == "gep"

    def IsAPHINode(self, v) -> bool:
        return self.tag.get(v) == "phi"

    def IsASelectInst(self, v) -> bool:
        return self.tag.get(v) == "select"

    def IsAReturn(self, v) -> bool:
        return self.tag.get(v) == "ret"

    def IsACallInst(self, v) -> bool:
        return self.tag.get(v) == "call"

    def IsAInvoke(self, v) -> bool:
        return self.tag.get(v) == "invoke"

    def IsAAllocaInst(self, v) -> bool:
        return self.tag.get(v) == "alloca"

    def IsAArgument(self, v) -> bool:
        return self.tag.get(v) == "arg"

    def IsAInlineAsm(self, v) -> bool:
        return self.tag.get(v) == "asm"

    def InstOpcode(self, v: int) -> int:
        return self.opcode.get(v, 0)

    def GetOperand(self, v: int, i: int) -> int:
        return self.operands[v][i]

    def NumOperands(self, v: int) -> int:
        return len(self.operands[v])

    def NumArgOperands(self, v: int) -> int:
        return self.num_args[v]

    def CalledValue(self, v: int) -> int:
        return self.called[v]

    def CountParams(self, fn: int) -> int:
        return len(self.params[fn])

    def GetParam(self, fn: int, i: int) -> int:
        return self.params[fn][i]

    def TypeOf(self, v: int) -> int:
        return self.val_type[v]

    def TypeKind(self, ty: int) -> int:
        return self.types[ty]

    def GetPoison(self, ty: int) -> int:
        pid = self._id()
        self.tag[pid] = "poison"
        self.val_type[pid] = ty
        self.users[pid] = []
        return pid

    def ReplaceAllUses(self, old: int, new: int) -> None:
        if old in self.erased_set:
            raise AssertionError(f"RAUW on erased {old}")
        self.rauw_log.append((old, new))
        for u in self._active_users(old):
            self.operands[u] = [new if o == old else o for o in self.operands.get(u, ())]
            self.add_use(new, u)
        self.users[old] = []

    def Erase(self, inst: int) -> None:
        if inst in self.erased_set:
            raise AssertionError(f"double erase {inst}")
        if self._active_users(inst):
            raise AssertionError(f"erase {inst} with live users {self._active_users(inst)}")
        self.erased.append(inst)
        self.erased_set.add(inst)
        self.insts[self.inst_parent[inst]].remove(inst)

    def RemoveEnumAttrAt(self, fn: int, index: int, kind: int) -> None:
        if kind == 0:
            raise AssertionError("RemoveEnumAttrAt called with kind 0")
        self.removed_fn.append((fn, index, kind))
        self.fn_attrs[fn].discard((index, kind))

    def RemoveCallSiteEnumAttr(self, cs: int, index: int, kind: int) -> None:
        if kind == 0:
            raise AssertionError("RemoveCallSiteEnumAttr called with kind 0")
        self.removed_cs.append((cs, index, kind))
        self.cs_attrs[cs].discard((index, kind))


class StripInflateSideEffectsFuzzTests(unittest.TestCase):
    def test_randomized_strip_graphs_without_llvm(self) -> None:
        from scripts.pgso import ir_size

        rng = random.Random(0x5EED6502)
        base_kinds = {
            "memory": 95,
            "readonly": 53,
            "readnone": 52,
            "writeonly": 81,
            "nosync": 41,
            "willreturn": 79,
            "mustprogress": 20,
            "speculatable": 70,
            "noalias": 23,
        }
        for trial in range(150):
            kinds = {k: (v if rng.random() > 0.1 else 0) for k, v in base_kinds.items()}
            kinds["noalias"] = 23
            kinds["speculatable"] = 70
            ll = _FakeStripLlvm(kinds)
            ty_ptr = ll.mk_type(ir_size.POINTER)
            ty_i64 = ll.mk_type(ir_size.INTEGER)
            ty_void = ll.mk_type(ir_size.VOID)
            md_empty = ll.mk_mdnode([])
            md_root = ll.mk_mdnode([ll.mk_mdstring()])
            c0 = ll.mk_const_int(0, ty_i64)
            c1 = ll.mk_const_int(1, ty_i64)
            md_tbaa_const = ll.mk_mdnode([md_root, md_root, c0, c1])
            md_tbaa_mut = ll.mk_mdnode([md_root, md_root, c0, c0])
            md_inv = ll.GetMDKindIDInContext(0, b"invariant.load", 14)
            md_tbaa = ll.GetMDKindIDInContext(0, b"tbaa", 4)
            md_noalias = ll.GetMDKindIDInContext(0, b"noalias", 7)

            inv_start_decl = ll.mk_fn("llvm.invariant.start.p0", [ty_i64, ty_ptr], ty_ptr, decl=True)
            inv_end_decl = ll.mk_fn("llvm.invariant.end.p0", [ty_ptr, ty_i64, ty_ptr], ty_void, decl=True)
            buf = ll.mk_global("pgso.buf", ty_ptr, ir_size.INTERNAL_LINKAGE)
            other_glob = ll.mk_global("other.glob", ty_ptr, ir_size.INTERNAL_LINKAGE)

            n_fns = rng.randint(4, 9)
            fns: list[int] = []
            bbs: dict[int, int] = {}
            for i in range(n_fns):
                ptys = [rng.choice((ty_ptr, ty_i64)) for _ in range(rng.randint(1, 3))]
                fn = ll.mk_fn(f"f{i}", ptys, ty_ptr)
                fns.append(fn)
                bbs[fn] = ll.mk_block(fn)
                for k in kinds.values():
                    if k and k != 23:
                        ll.fn_attrs[fn].add((ir_size.FUNCTION_INDEX, k))
                for pi in range(len(ptys)):
                    ll.fn_attrs[fn].add((1 + pi, 23))

            # Optional alias chain and alias cycle.
            aliases: list[tuple[int, int]] = []
            for _ in range(rng.randint(0, 3)):
                tgt = rng.choice(fns)
                a1 = ll.mk_alias("a1", tgt, ty_ptr)
                a2 = ll.mk_alias("a2", a1, ty_ptr)
                aliases.append((a2, tgt))
            cyc1 = ll.mk_alias("cyc1", 0, ty_ptr)
            cyc2 = ll.mk_alias("cyc2", cyc1, ty_ptr)
            ll.alias_target[cyc1] = cyc2

            # Random direct/alias/bitcast/invoke edges + extra invoke sentinel operands.
            sentinel = ll.mk_const_int(999, ty_i64)
            call_edges: list[tuple[int, int, int]] = []
            for caller in fns:
                for _ in range(rng.randint(1, 2)):
                    if aliases and rng.random() < 0.35:
                        callee_ref, callee_fn = rng.choice(aliases)
                    elif rng.random() < 0.2:
                        callee_fn = rng.choice(fns)
                        callee_ref = ll.mk_cexpr(41, [callee_fn], ty_ptr)
                    else:
                        callee_fn = rng.choice(fns)
                        callee_ref = callee_fn
                    is_inv = rng.random() < 0.4
                    args = [other_glob if ll.TypeKind(ll.TypeOf(p)) == ir_size.POINTER else c0 for p in ll.params[callee_fn]]
                    ops = args + ([sentinel, sentinel, callee_ref] if is_inv else [])
                    cs = ll.mk_inst(
                        bbs[caller],
                        "invoke" if is_inv else "call",
                        ty_ptr,
                        ops,
                        callee=callee_ref,
                        n_args=len(args),
                    )
                    for k in kinds.values():
                        if k and k != 23:
                            ll.cs_attrs[cs].add((ir_size.FUNCTION_INDEX, k))
                    for pi in range(len(args)):
                        ll.cs_attrs[cs].add((1 + pi, 23))
                    call_edges.append((caller, callee_fn, cs))
                if rng.random() < 0.25:
                    ll.mk_inst(bbs[caller], "call", ty_void, [], callee=cyc1, n_args=0)

            # Seeded / skipped / ignored partitions.
            skip_fns = set(rng.sample(fns, rng.randint(0, 1)))
            seeded = {f for f in rng.sample(fns, rng.randint(1, 2)) if f not in skip_fns}
            ignore_fns = set(rng.sample([f for f in fns if f not in seeded], rng.randint(0, 1)))
            trunc_ce = ll.mk_cexpr(ir_size.TRUNC, [buf], ty_i64)
            ll.mk_inst(bbs[fns[0]], "ret", ty_i64, [trunc_ce])

            # Multi-hop out-param chain (top -> mid -> leaf) on dedicated functions.
            f_top = ll.mk_fn("top", [], ty_void)
            f_mid = ll.mk_fn("mid", [ty_ptr], ty_void)
            f_leaf = ll.mk_fn("leaf", [ty_ptr], ty_void)
            ll.linkage[f_mid] = ll.linkage[f_leaf] = ir_size.INTERNAL_LINKAGE
            b_top, b_mid, b_leaf = ll.mk_block(f_top), ll.mk_block(f_mid), ll.mk_block(f_leaf)
            alloca = ll.mk_inst(b_top, "alloca", ty_ptr, [])
            ll.mk_inst(b_top, "call", ty_void, [alloca], callee=f_mid, n_args=1)
            ll.mk_inst(b_mid, "call", ty_void, [ll.params[f_mid][0]], callee=f_leaf, n_args=1)
            ll.mk_inst(b_leaf, "store", ty_void, [buf, ll.params[f_leaf][0]])
            reloaded = ll.mk_inst(b_top, "load", ty_ptr, [alloca])
            top_ld = ll.mk_inst(b_top, "load", ty_i64, [reloaded])
            ll.md[top_ld] = {md_inv: md_empty, md_tbaa: md_tbaa_const, md_noalias: md_empty}
            top_mut = ll.mk_inst(b_top, "load", ty_i64, [reloaded])
            ll.md[top_mut] = {md_tbaa: md_tbaa_mut}

            # Paired invariant.start/end plus an orphan start with a lingering user.
            s_pair = ll.mk_inst(b_top, "call", ty_ptr, [c1, reloaded], callee=inv_start_decl, n_args=2)
            e_pair = ll.mk_inst(b_top, "call", ty_void, [s_pair, c1, reloaded], callee=inv_end_decl, n_args=3)
            s_orphan = ll.mk_inst(b_top, "call", ty_ptr, [c1, reloaded], callee=inv_start_decl, n_args=2)
            ll.mk_inst(b_top, "gep", ty_ptr, [s_orphan, c0], op=ir_size.GET_ELEMENT_PTR)

            # Optional recursive out-param cycle + escape via reloaded ptr or addr-taken ret.
            expect_escape = False
            mode = rng.choice(("none", "cycle", "load_escape", "addr_ret", "ext_ret", "ext_out"))
            if mode == "cycle":
                ll.mk_inst(b_mid, "call", ty_void, [ll.params[f_mid][0]], callee=f_mid, n_args=1)
            elif mode == "ext_out":
                ll.linkage[f_mid] = ir_size.EXTERNAL_LINKAGE
                expect_escape = True
            elif mode == "load_escape":
                p_src = ll.mk_global("ext.ptr", ty_ptr, ir_size.EXTERNAL_LINKAGE)
                p_ld = ll.mk_inst(b_top, "load", ty_ptr, [p_src])
                ll.mk_inst(b_top, "call", ty_void, [p_ld], callee=f_mid, n_args=1)
                expect_escape = True
            elif mode == "addr_ret":
                f_ret = ll.mk_fn("ret_buf", [], ty_ptr)
                ll.linkage[f_ret] = ir_size.INTERNAL_LINKAGE
                b_ret = ll.mk_block(f_ret)
                ll.mk_inst(b_ret, "ret", ty_ptr, [buf])
                holder = ll.mk_global("fp.holder", ty_ptr, ir_size.EXTERNAL_LINKAGE)
                ll.add_use(f_ret, holder)
                expect_escape = True
            elif mode == "ext_ret":
                f_ret = ll.mk_fn("ret_buf_ext", [], ty_ptr)
                ll.linkage[f_ret] = ir_size.EXTERNAL_LINKAGE
                b_ret = ll.mk_block(f_ret)
                ll.mk_inst(b_ret, "ret", ty_ptr, [buf])
                expect_escape = True

            # Unrelated non-alloca load (stripped only on escape).
            f_unrel = ll.mk_fn("unrel", [ty_ptr], ty_void)
            b_unrel = ll.mk_block(f_unrel)
            unrel_ld = ll.mk_inst(b_unrel, "load", ty_i64, [ll.params[f_unrel][0]])
            ll.md[unrel_ld] = {md_inv: md_empty, md_tbaa: md_tbaa_const}

            # Optional tainted pointer argument passed into one random fn.
            tainted_arg_fn = rng.choice(fns)
            ptr_idxs = [pi for pi, p in enumerate(ll.params[tainted_arg_fn]) if ll.TypeKind(ll.TypeOf(p)) == ir_size.POINTER]
            tainted_pair: tuple[int, int] | None = None
            if ptr_idxs:
                tpi = rng.choice(ptr_idxs)
                args = [buf if pi == tpi else (other_glob if ll.TypeKind(ll.TypeOf(p)) == ir_size.POINTER else c0) for pi, p in enumerate(ll.params[tainted_arg_fn])]
                ll.mk_inst(b_top, "call", ty_ptr, args, callee=tainted_arg_fn, n_args=len(args))
                tainted_pair = (tainted_arg_fn, tpi)

            skip_before = {f: set(ll.fn_attrs[f]) for f in skip_fns}
            skip_cs_before = {cs: set(ll.cs_attrs[cs]) for c, _, cs in call_edges if c in skip_fns}

            ir_size._strip_inflate_side_effects(
                ll, 0, 0, list(seeded), [buf], skip_fns=list(skip_fns), ignore_values=list(ignore_fns)
            )

            # Reference fixed-point reverse reachability.
            expected_mut = set(seeded)
            changed = True
            while changed:
                changed = False
                for caller, callee, _ in call_edges:
                    if callee in expected_mut and caller not in expected_mut and caller not in skip_fns:
                        expected_mut.add(caller)
                        changed = True

            expected_fn_strip = {k for k in kinds.values() if k and k != 23}
            for caller, callee, cs in call_edges:
                if caller in skip_fns:
                    continue
                cs_rem = {k for idx, k in ll.cs_attrs[cs] if idx == ir_size.FUNCTION_INDEX}
                self.assertEqual(
                    set() if callee in expected_mut else expected_fn_strip,
                    cs_rem,
                    (trial, caller, callee, cs),
                )
            for fn in fns:
                fn_rem = {k for idx, k in ll.fn_attrs[fn] if idx == ir_size.FUNCTION_INDEX}
                if fn in expected_mut:
                    self.assertEqual(set(), fn_rem, (trial, fn))
                else:
                    self.assertEqual(expected_fn_strip, fn_rem, (trial, fn))
                for pi, p in enumerate(ll.params[fn]):
                    has_na = (1 + pi, 23) in ll.fn_attrs[fn]
                    if ll.TypeKind(ll.TypeOf(p)) == ir_size.INTEGER or fn not in expected_mut:
                        self.assertTrue(has_na, (trial, fn, pi))
                    elif fn in seeded or expect_escape or (tainted_pair == (fn, pi) and fn not in ignore_fns):
                        self.assertFalse(has_na, (trial, fn, pi))
                    else:
                        self.assertTrue(has_na, (trial, fn, pi))
            for fn, before in skip_before.items():
                self.assertEqual(before, ll.fn_attrs[fn], (trial, fn))
            for cs, before in skip_cs_before.items():
                self.assertEqual(before, ll.cs_attrs[cs], (trial, cs))

            self.assertEqual({}, ll.md[top_ld], trial)
            self.assertEqual({md_tbaa: md_tbaa_mut}, ll.md[top_mut], trial)
            self.assertEqual({}, ll.md[unrel_ld]) if expect_escape else self.assertIn(md_inv, ll.md[unrel_ld], trial)
            self.assertIn(e_pair, ll.erased)
            self.assertIn(s_pair, ll.erased)
            self.assertIn(s_orphan, ll.erased)
            self.assertLess(ll.erased.index(e_pair), ll.erased.index(s_pair), trial)
            self.assertTrue(any(old == s_orphan for old, _ in ll.rauw_log), trial)

    def test_deep_out_param_chain_without_recursion_error(self) -> None:
        from scripts.pgso import ir_size

        ll = _FakeStripLlvm({})
        ty_ptr = ll.mk_type(ir_size.POINTER)
        ty_i64 = ll.mk_type(ir_size.INTEGER)
        ty_void = ll.mk_type(ir_size.VOID)
        md_empty = ll.mk_mdnode([])
        md_inv = ll.GetMDKindIDInContext(0, b"invariant.load", 14)
        buf = ll.mk_global("pgso.buf", ty_ptr, ir_size.INTERNAL_LINKAGE)

        hops = 1100
        chain: list[int] = []
        blocks: list[int] = []
        for idx in range(hops):
            fn = ll.mk_fn(f"h{idx}", [ty_ptr], ty_void)
            ll.linkage[fn] = ir_size.INTERNAL_LINKAGE
            chain.append(fn)
            blocks.append(ll.mk_block(fn))
        for idx in range(hops - 1):
            ll.mk_inst(blocks[idx], "call", ty_void, [ll.params[chain[idx]][0]], callee=chain[idx + 1], n_args=1)
        ll.mk_inst(blocks[-1], "store", ty_void, [buf, ll.params[chain[-1]][0]])

        f_top = ll.mk_fn("top", [], ty_void)
        b_top = ll.mk_block(f_top)
        slot = ll.mk_inst(b_top, "alloca", ty_ptr, [])
        ll.mk_inst(b_top, "call", ty_void, [slot], callee=chain[0], n_args=1)
        reloaded = ll.mk_inst(b_top, "load", ty_ptr, [slot])
        top_ld = ll.mk_inst(b_top, "load", ty_i64, [reloaded])
        ll.md[top_ld] = {md_inv: md_empty}

        f_unrel = ll.mk_fn("unrel", [ty_ptr], ty_void)
        b_unrel = ll.mk_block(f_unrel)
        unrel_ld = ll.mk_inst(b_unrel, "load", ty_i64, [ll.params[f_unrel][0]])
        ll.md[unrel_ld] = {md_inv: md_empty}

        ir_size._strip_inflate_side_effects(ll, 0, 0, [], [buf])
        self.assertEqual({}, ll.md[top_ld])
        self.assertIn(md_inv, ll.md[unrel_ld])
