from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "pgso" / "ir_sret_error.py"

LLVM_BIN = pathlib.Path(os.environ.get("FX_PGSO_LLVM_BIN", "/opt/homebrew/opt/llvm@22/bin"))
LIBLLVM = (LLVM_BIN.parent / "lib" / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")).resolve()
AVAILABLE = (LLVM_BIN / "llvm-as").is_file() and (LLVM_BIN / "opt").is_file() and (LLVM_BIN / "llvm-dis").is_file() and LIBLLVM.is_file()

TARGET_ARM64 = (
    'target datalayout = "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-n32:64-S128-Fn32"\n'
    'target triple = "aarch64-apple-macosx15.0.0-unknown"\n'
)
TARGET_X86_64 = (
    'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
    'target triple = "x86_64-unknown-linux-musl"\n'
)


def _body(ir: str, fn_name: str) -> str:
    marker = f"@{fn_name}("
    lines = ir.splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith("define ") and marker in line)
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == "}")
    return "\n".join(lines[start : end + 1])


def _attr_group(ir: str, group_id: str) -> str:
    prefix = f"attributes #{group_id} = "
    return next(line for line in ir.splitlines() if line.startswith(prefix))


def _md_node(ir: str, md_id: str) -> str:
    prefix = f"!{md_id} = "
    return next(line for line in ir.splitlines() if line.startswith(prefix))


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class SretErrorTagTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-sret-error-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_pass(
        self,
        ir: str,
        *,
        target: str = TARGET_ARM64,
        extra_args: tuple[str, ...] = (),
        as_script: bool = False,
    ) -> tuple[dict, str]:
        src_ll = self.root / "in.ll"
        src_bc = self.root / "in.bc"
        out_bc = self.root / "out.bc"
        src_ll.write_text(target + ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(src_ll), "-o", str(src_bc)], check=True)
        cmd = (
            [sys.executable, str(SCRIPT_PATH)]
            if as_script
            else [sys.executable, "-m", "scripts.pgso.ir_sret_error"]
        )
        cmd.extend(["--libllvm", str(LIBLLVM), *extra_args, str(src_bc), str(out_bc)])
        proc = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True)
        self.assertEqual(0, proc.returncode, f"stderr={proc.stderr!r}\nstdout={proc.stdout!r}")
        self.assertEqual("", proc.stderr)
        subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", "-disable-output", str(out_bc)], check=True)
        summary = json.loads(proc.stdout)
        self.assertEqual(
            {"pass", "functions_rewritten", "calls_rewritten", "loads_replaced"},
            set(summary.keys()),
        )
        self.assertEqual("sret-error-tag", summary["pass"])
        dis = subprocess.check_output([str(LLVM_BIN / "llvm-dis"), str(out_bc), "-o", "-"], text=True)
        return summary, dis

    def run_pass_and_execute(
        self,
        ir: str,
        *,
        extra_args: tuple[str, ...] = (),
    ) -> tuple[dict, str, int]:
        """Run `ir_sret_error`, verify with `opt -passes=verify`, lower with `llc`
        at `-O2`, link with host `clang`/`cc`, and execute the resulting binary."""
        import platform as _plat
        import shutil as _shutil

        if sys.platform == "darwin" and _plat.machine() == "arm64":
            host_header = TARGET_ARM64
        elif sys.platform.startswith("linux") and _plat.machine() in ("x86_64", "amd64"):
            host_header = (
                'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
                'target triple = "x86_64-unknown-linux-gnu"\n'
            )
        elif sys.platform.startswith("linux") and _plat.machine() in ("aarch64", "arm64"):
            host_header = (
                'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32"\n'
                'target triple = "aarch64-unknown-linux-gnu"\n'
            )
        else:
            self.skipTest(f"unsupported host for native execution: {sys.platform}/{_plat.machine()}")

        summary, dis = self.run_pass(ir, target=host_header, extra_args=extra_args)
        out_bc = self.root / "out.bc"
        obj = self.root / "out.o"
        exe = self.root / "out.exe"
        llc = LLVM_BIN / "llc"
        self.assertTrue(llc.is_file(), f"missing llc in {LLVM_BIN}")
        subprocess.run([str(llc), "-filetype=obj", "-O=2", str(out_bc), "-o", str(obj)], check=True)
        cc = str(LLVM_BIN / "clang") if (LLVM_BIN / "clang").is_file() else (_shutil.which("clang") or _shutil.which("cc"))
        self.assertIsNotNone(cc, "missing C linker (clang/cc) for executable check")
        subprocess.run([cc, str(obj), "-o", str(exe)], check=True)
        proc = subprocess.run([str(exe)], capture_output=True, text=True)
        return summary, dis, proc.returncode

    # --- Positive cases ---

    def test_basic_unpacked_struct_forwards_stores_and_replaces_loads(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { [16 x i8], i16, [6 x i8] }

            define private fastcc void @work(ptr noalias sret(%EU) writeonly align 8 %out, i1 %fail) minsize memory(argmem: write) {
            entry:
              br i1 %fail, label %err, label %ok
            ok:
              store i64 42, ptr %out, align 8
              %tp0 = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp0, align 2
              ret void
            err:
              %tp1 = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 653, ptr %tp1, align 2
              ret void
            }

            define i16 @c1(i1 %f) minsize {
              %slot = alloca %EU, align 8
              call fastcc void @work(ptr noalias sret(%EU) writeonly align 8 %slot, i1 %f) memory(argmem: write)
              %p = getelementptr inbounds %EU, ptr %slot, i32 0, i32 1
              %t = load i16, ptr %p, align 2
              ret i16 %t
            }

            define i16 @c2(i1 %f) optsize {
              %slot = alloca %EU, align 8
              call fastcc void @work(ptr noalias sret(%EU) writeonly align 8 %slot, i1 %f)
              %p = getelementptr inbounds i8, ptr %slot, i64 16
              %t = load i16, ptr %p, align 2
              ret i16 %t
            }
        """)
        self.assertEqual(
            {"pass": "sret-error-tag", "functions_rewritten": 1, "calls_rewritten": 2, "loads_replaced": 2},
            summary,
        )
        work = _body(ir, "work")
        self.assertIn("define private fastcc zeroext i16 @work(", work)
        self.assertNotIn("sret(", work)
        # Same-block store forwarding inserted no load, so writeonly and memory stay intact.
        self.assertIn("writeonly", work)
        work_hdr = work.splitlines()[0]
        m_grp = re.search(r"#(\d+)\s*\{$", work_hdr)
        self.assertIsNotNone(m_grp, work_hdr)
        self.assertIn("memory(argmem: write)", _attr_group(ir, m_grp.group(1)))
        self.assertIn("store i16 0", work)
        self.assertIn("store i16 653", work)
        self.assertIn("ret i16 0", work)
        self.assertIn("ret i16 653", work)
        self.assertNotIn("load i16", work)
        c1_body = _body(ir, "c1")
        m_c1_grp = re.search(r"call fastcc zeroext i16 @work\([^)]*\)\s+#(\d+)", c1_body)
        self.assertIsNotNone(m_c1_grp, c1_body)
        self.assertIn("memory(argmem: write)", _attr_group(ir, m_c1_grp.group(1)))
        for caller in ("c1", "c2"):
            body = _body(ir, caller)
            self.assertIn("call fastcc zeroext i16 @work(", body)
            self.assertNotIn("sret(", body)
            self.assertNotIn("load i16", body)

    def test_packed_struct_and_fallback_load_strips_writeonly_and_memory(self) -> None:
        summary, ir = self.run_pass("""
            %Packed = type <{ i8, i16 }>

            define internal fastcc void @packed_fn(ptr sret(%Packed) writeonly align 1 %out, i1 %c) minsize memory(argmem: write) {
            entry:
              %tp = getelementptr inbounds %Packed, ptr %out, i32 0, i32 1
              store i16 9, ptr %tp, align 1
              br i1 %c, label %a, label %b
            a:
              store i8 1, ptr %out, align 1
              br label %done
            b:
              store i8 2, ptr %out, align 1
              br label %done
            done:
              ret void
            }

            define i16 @c1(i1 %c) minsize {
              %s = alloca %Packed, align 1
              call fastcc void @packed_fn(ptr sret(%Packed) writeonly align 1 %s, i1 %c) memory(argmem: write)
              %p = getelementptr inbounds %Packed, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 1
              ret i16 %v
            }

            define i16 @c2(i1 %c) minsize {
              %s = alloca %Packed, align 1
              call fastcc void @packed_fn(ptr sret(%Packed) writeonly align 1 %s, i1 %c)
              %p = getelementptr inbounds i8, ptr %s, i64 1
              %v = load i16, ptr %p, align 1
              ret i16 %v
            }
        """)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["loads_replaced"])
        body = _body(ir, "packed_fn")
        self.assertIn("define internal fastcc zeroext i16 @packed_fn(", body)
        self.assertNotIn("writeonly", body)
        self.assertNotIn("memory(", ir)
        self.assertIn("load i16, ptr %sret.tag.ptr, align 1", body)
        self.assertIn("getelementptr inbounds i8, ptr %out, i64 1", body)
        c1 = _body(ir, "c1")
        self.assertNotIn("writeonly", c1)

    def test_fallback_load_strips_readnone_from_param0_and_callsite(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { i64, i16 }

            define internal fastcc void @rn_fn(ptr sret(%EU) readnone align 8 %out, i1 %c) minsize {
            entry:
              br i1 %c, label %a, label %b
            a:
              br label %done
            b:
              br label %done
            done:
              ret void
            }

            define i16 @c1(i1 %c) minsize {
              %s = alloca %EU, align 8
              call fastcc void @rn_fn(ptr sret(%EU) readnone align 8 %s, i1 %c)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }

            define i16 @c2(i1 %c) minsize {
              %s = alloca %EU, align 8
              call fastcc void @rn_fn(ptr sret(%EU) readnone align 8 %s, i1 %c)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }
        """)
        self.assertEqual(1, summary["functions_rewritten"])
        body = _body(ir, "rn_fn")
        self.assertIn("define internal fastcc zeroext i16 @rn_fn(", body)
        self.assertNotIn("readnone", body)
        self.assertIn("load i16, ptr %sret.tag.ptr, align 2", body)
        self.assertNotIn("readnone", _body(ir, "c1"))
        self.assertNotIn("readnone", _body(ir, "c2"))

    def test_memcpy_in_callee_uses_aligned_fallback_load(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { [8 x i8], i16, [6 x i8] }
            @err_const = internal unnamed_addr constant %EU { [8 x i8] undef, i16 12, [6 x i8] undef }, align 8
            declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)

            define private fastcc void @from_memcpy(ptr sret(%EU) align 8 %out) minsize {
              call void @llvm.memcpy.p0.p0.i64(ptr align 8 %out, ptr align 8 @err_const, i64 16, i1 false)
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @from_memcpy(ptr sret(%EU) align 8 %s)
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }

            define i16 @c2(ptr %forwarded) minsize {
              call fastcc void @from_memcpy(ptr sret(%EU) align 8 %forwarded)
              %p = getelementptr inbounds %EU, ptr %forwarded, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }
        """)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["loads_replaced"])
        body = _body(ir, "from_memcpy")
        self.assertIn("load i16, ptr %sret.tag.ptr, align 2", body)

    def test_empty_payload_offset_zero_needs_no_gep(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { {}, i16 }
            declare void @helper(ptr)

            define private fastcc void @z(ptr sret(%EU) align 2 %out) minsize {
              call void @helper(ptr %out)
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 2
              call fastcc void @z(ptr sret(%EU) align 2 %s)
              %v = load i16, ptr %s, align 2
              ret i16 %v
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 2
              call fastcc void @z(ptr sret(%EU) align 2 %s)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }
        """)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["loads_replaced"])
        body = _body(ir, "z")
        self.assertNotIn("getelementptr", body)
        self.assertIn("load i16, ptr %out, align 2", body)

    def test_disjoint_intervening_writes_and_partial_block_replacement(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { i64, i16, i16 }
            declare void @llvm.assume(i1)
            declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
            declare void @llvm.lifetime.end.p0(ptr)

            define private fastcc void @f(ptr sret(%EU) align 8 %out) minsize {
              %p = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 5, ptr %p, align 2
              ret void
            }

            define i16 @c1(ptr %argp) minsize {
              %s = alloca %EU, align 8
              %other = alloca i64, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              store i64 1, ptr %s, align 8
              %pad = getelementptr inbounds %EU, ptr %s, i32 0, i32 2
              store i16 2, ptr %pad, align 2
              store i64 3, ptr %other, align 8
              store i16 4, ptr %argp, align 2
              call void @llvm.assume(i1 true)
              call void @llvm.memcpy.p0.p0.i64(ptr align 8 %other, ptr align 8 %s, i64 8, i1 false)
              call void @llvm.lifetime.end.p0(ptr %other)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v1 = load i16, ptr %tp, align 2
              store i16 99, ptr %tp, align 2
              %v2 = load i16, ptr %tp, align 2
              %sum = add i16 %v1, %v2
              ret i16 %sum
            }

            define i16 @c2() minsize {
              %buf = alloca [32 x i8], align 8
              %sub = getelementptr inbounds i8, ptr %buf, i64 8
              call fastcc void @f(ptr sret(%EU) align 8 %sub)
              %tp = getelementptr inbounds i8, ptr %buf, i64 16
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }
        """)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["loads_replaced"])
        c1 = _body(ir, "c1")
        # First load replaced, second load (after overwrite) retained.
        self.assertEqual(1, c1.count("load i16"))
        self.assertIn("add i16 %sret.tag, %v2", c1)
        self.assertNotIn("load i16", _body(ir, "c2"))

    def test_mixed_callers_with_min_replaced_1_and_self_recursion(self) -> None:
        summary, ir = self.run_pass(
            """
            %EU = type { i64, i16 }
            declare void @consume(ptr)

            define private fastcc void @rec(ptr sret(%EU) align 8 %out, i1 %stop) minsize {
            entry:
              br i1 %stop, label %base, label %step
            base:
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 3, ptr %tp, align 2
              ret void
            step:
              %tmp = alloca %EU, align 8
              call fastcc void @rec(ptr sret(%EU) align 8 %tmp, i1 true)
              %tp2 = getelementptr inbounds %EU, ptr %tmp, i32 0, i32 1
              %v = load i16, ptr %tp2, align 2
              %op = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 %v, ptr %op, align 2
              ret void
            }

            define void @only_forward() minsize {
              %s = alloca %EU, align 8
              call fastcc void @rec(ptr sret(%EU) align 8 %s, i1 false)
              call void @consume(ptr %s)
              ret void
            }
            """,
            extra_args=("--min-callers", "2", "--min-replaced", "1"),
        )
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["calls_rewritten"])
        self.assertEqual(1, summary["loads_replaced"])
        rec = _body(ir, "rec")
        self.assertIn("define private fastcc zeroext i16 @rec(", rec)
        self.assertIn("ret i16 3", rec)
        self.assertIn("ret i16 %sret.tag", rec)
        self.assertNotIn("load i16", rec)
        self.assertIn("call fastcc zeroext i16 @rec(", _body(ir, "only_forward"))

    def test_preserves_attrs_tail_section_metadata_and_x86_64(self) -> None:
        summary, ir = self.run_pass(
            """
            %EU = type { i64, i16 }

            define private fastcc void @meta_fn(ptr noalias noundef nonnull writable align 8 dereferenceable(16) dead_on_unwind sret(%EU) %out, i64 %x) unnamed_addr minsize align 4 section ".text.cold" !prof !0 {
              store i64 %x, ptr %out, align 8
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 7, ptr %tp, align 2
              ret void
            }

            define i16 @c1(ptr %p) minsize {
              tail call fastcc void @meta_fn(ptr sret(%EU) align 8 %p, i64 1), !prof !1
              %tp = getelementptr inbounds %EU, ptr %p, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @c2(ptr %p) minsize {
              notail call fastcc void @meta_fn(ptr sret(%EU) align 8 %p, i64 2)
              %tp = getelementptr inbounds %EU, ptr %p, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            !0 = !{!"function_entry_count", i64 10}
            !1 = !{!"branch_weights", i32 5}
            """,
            target=TARGET_X86_64,
            as_script=True,
        )
        self.assertEqual(1, summary["functions_rewritten"])
        fn_body = _body(ir, "meta_fn")
        self.assertIn("unnamed_addr", fn_body)
        self.assertIn('section ".text.cold"', fn_body)
        self.assertIn("align 4", fn_body)
        self.assertIn("writable", fn_body)
        self.assertIn("dead_on_unwind", fn_body)
        m_fn_prof = re.search(r"!prof !(\d+)", fn_body.splitlines()[0])
        self.assertIsNotNone(m_fn_prof, fn_body)
        self.assertIn("function_entry_count", _md_node(ir, m_fn_prof.group(1)))
        c1 = _body(ir, "c1")
        self.assertIn("tail call fastcc zeroext i16 @meta_fn(", c1)
        m_c1_prof = re.search(r"tail call fastcc zeroext i16 @meta_fn\([^)]*\).*!prof !(\d+)", c1)
        self.assertIsNotNone(m_c1_prof, c1)
        self.assertIn("branch_weights", _md_node(ir, m_c1_prof.group(1)))
        self.assertIn("notail call fastcc zeroext i16 @meta_fn(", _body(ir, "c2"))

    def test_allow_hot_and_chained_candidates(self) -> None:
        ir_src = """
            %EU = type { i64, i16 }

            define private fastcc void @inner(ptr sret(%EU) align 8 %out) {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 11, ptr %tp, align 2
              ret void
            }

            define private fastcc void @outer(ptr sret(%EU) align 8 %out) {
              call fastcc void @inner(ptr sret(%EU) align 8 %out)
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              %t = load i16, ptr %tp, align 2
              %t2 = add i16 %t, 1
              store i16 %t2, ptr %tp, align 2
              ret void
            }

            define i16 @c1() {
              %s = alloca %EU, align 8
              call fastcc void @inner(ptr sret(%EU) align 8 %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %t = load i16, ptr %tp, align 2
              call fastcc void @outer(ptr sret(%EU) align 8 %s)
              %t2 = load i16, ptr %tp, align 2
              %r = add i16 %t, %t2
              ret i16 %r
            }

            define i16 @c2() {
              %s = alloca %EU, align 8
              call fastcc void @outer(ptr sret(%EU) align 8 %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %t = load i16, ptr %tp, align 2
              ret i16 %t
            }
        """
        skipped, _ = self.run_pass(ir_src)
        self.assertEqual(0, skipped["functions_rewritten"])

        rewritten, out_ir = self.run_pass(ir_src, extra_args=("--allow-hot",))
        self.assertEqual(2, rewritten["functions_rewritten"])
        self.assertEqual(4, rewritten["calls_rewritten"])
        self.assertEqual(4, rewritten["loads_replaced"])
        self.assertNotIn("load i16", _body(out_ir, "c1"))
        self.assertNotIn("load i16", _body(out_ir, "c2"))

    def test_hot_callee_and_hot_caller_checked_independently(self) -> None:
        # Hot callee with two cold callers must stay untouched unless --allow-hot.
        hot_callee_ir = """
            %EU = type { i64, i16 }

            define private fastcc void @hot_fn(ptr sret(%EU) align 8 %out) {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 3, ptr %tp, align 2
              ret void
            }

            define i16 @cold1() minsize {
              %s = alloca %EU, align 8
              call fastcc void @hot_fn(ptr sret(%EU) align 8 %s)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }

            define i16 @cold2() minsize {
              %s = alloca %EU, align 8
              call fastcc void @hot_fn(ptr sret(%EU) align 8 %s)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }
        """
        s_def, _ = self.run_pass(hot_callee_ir)
        self.assertEqual(0, s_def["functions_rewritten"])
        s_hot, _ = self.run_pass(hot_callee_ir, extra_args=("--allow-hot",))
        self.assertEqual(1, s_hot["functions_rewritten"])

        # Cold callee with one cold caller and one hot caller must stay untouched unless --allow-hot.
        one_hot_caller_ir = """
            %EU = type { i64, i16 }

            define private fastcc void @cold_fn(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 5, ptr %tp, align 2
              ret void
            }

            define i16 @cold_caller() minsize {
              %s = alloca %EU, align 8
              call fastcc void @cold_fn(ptr sret(%EU) align 8 %s)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }

            define i16 @hot_caller() {
              %s = alloca %EU, align 8
              call fastcc void @cold_fn(ptr sret(%EU) align 8 %s)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }
        """
        s_def2, _ = self.run_pass(one_hot_caller_ir)
        self.assertEqual(0, s_def2["functions_rewritten"])
        s_hot2, _ = self.run_pass(one_hot_caller_ir, extra_args=("--allow-hot",))
        self.assertEqual(1, s_hot2["functions_rewritten"])

    def test_internal_abi_and_verify_module_reject_planted_mismatches(self) -> None:
        from unittest import mock
        from scripts.pgso import ir_sret_error

        valid_ir = """
            %EU = type { i64, i16 }

            define private fastcc void @w(ptr sret(%EU) align 8 %out, i1 %c) minsize {
            entry:
              br i1 %c, label %a, label %b
            a:
              br label %done
            b:
              br label %done
            done:
              ret void
            }

            define i16 @c1(i1 %c) minsize {
              %s = alloca %EU, align 8
              call fastcc void @w(ptr sret(%EU) align 8 %s, i1 %c)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }

            define i16 @c2(i1 %c) minsize {
              %s = alloca %EU, align 8
              call fastcc void @w(ptr sret(%EU) align 8 %s, i1 %c)
              %p = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %p, align 2
              ret i16 %v
            }
        """
        src_ll = self.root / "planted.ll"
        src = self.root / "planted.bc"
        src_ll.write_text(TARGET_ARM64 + valid_ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(src_ll), "-o", str(src)], check=True)

        # End-to-end planted fastcc mismatch on callee (matches opt-verify blind spot).
        def corrupt_callee_cc(api_cls_init):
            def wrapped(api, lib):
                api_cls_init(api, lib)
                orig = api.SetFunctionCallConv
                api.SetFunctionCallConv = lambda fn, cc: orig(fn, 0)
            return wrapped

        out_cc = self.root / "planted-cc.bc"
        with mock.patch.object(ir_sret_error.LlvmApi, "__init__", corrupt_callee_cc(ir_sret_error.LlvmApi.__init__)):
            with self.assertRaisesRegex(ir_sret_error.PassError, "callconv"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_cc)
        self.assertFalse(out_cc.exists())

        # End-to-end planted fastcc mismatch on caller.
        def corrupt_caller_cc(api_cls_init):
            def wrapped(api, lib):
                api_cls_init(api, lib)
                orig = api.SetInstructionCallConv
                api.SetInstructionCallConv = lambda call, cc: orig(call, 0)
            return wrapped

        out_call_cc = self.root / "planted-call-cc.bc"
        with mock.patch.object(ir_sret_error.LlvmApi, "__init__", corrupt_caller_cc(ir_sret_error.LlvmApi.__init__)):
            with self.assertRaisesRegex(ir_sret_error.PassError, "callconv"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_call_cc)
        self.assertFalse(out_call_cc.exists())

        # End-to-end planted missing zeroext on callee return.
        def drop_zext(api_cls_init):
            def wrapped(api, lib):
                api_cls_init(api, lib)
                orig = api.AddAttrAt
                def filt(fn, idx, attr):
                    if idx == ir_sret_error.ATTR_RETURN_INDEX:
                        return
                    orig(fn, idx, attr)
                api.AddAttrAt = filt
            return wrapped

        out_zext = self.root / "planted-zext.bc"
        with mock.patch.object(ir_sret_error.LlvmApi, "__init__", drop_zext(ir_sret_error.LlvmApi.__init__)):
            with self.assertRaisesRegex(ir_sret_error.PassError, "zeroext"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_zext)
        self.assertFalse(out_zext.exists())

        # End-to-end planted missing zeroext on call site.
        def drop_call_zext(api_cls_init):
            def wrapped(api, lib):
                api_cls_init(api, lib)
                orig = api.AddCallSiteAttr
                def filt(call, idx, attr):
                    if idx == ir_sret_error.ATTR_RETURN_INDEX:
                        return
                    orig(call, idx, attr)
                api.AddCallSiteAttr = filt
            return wrapped

        out_czext = self.root / "planted-czext.bc"
        with mock.patch.object(ir_sret_error.LlvmApi, "__init__", drop_call_zext(ir_sret_error.LlvmApi.__init__)):
            with self.assertRaisesRegex(ir_sret_error.PassError, "zeroext"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_czext)
        self.assertFalse(out_czext.exists())

        # End-to-end planted remaining sret on callee param 0.
        orig_copy = ir_sret_error._copy_fn_attrs
        def keep_sret(llvm, src_fn, dst_fn, index, drop_kinds=frozenset()):
            orig_copy(llvm, src_fn, dst_fn, index, frozenset())

        out_sret = self.root / "planted-sret.bc"
        with mock.patch.object(ir_sret_error, "_copy_fn_attrs", side_effect=keep_sret):
            with self.assertRaisesRegex(ir_sret_error.PassError, "sret"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_sret)
        self.assertFalse(out_sret.exists())

        # End-to-end planted remaining sret on call-site param 0.
        orig_call_copy = ir_sret_error._copy_call_attrs
        def keep_call_sret(llvm, src_call, dst_call, index, drop_kinds=frozenset()):
            orig_call_copy(llvm, src_call, dst_call, index, frozenset())

        out_csret = self.root / "planted-csret.bc"
        with mock.patch.object(ir_sret_error, "_copy_call_attrs", side_effect=keep_call_sret):
            with self.assertRaisesRegex(ir_sret_error.PassError, "sret"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_csret)
        self.assertFalse(out_csret.exists())

        # Planted non-i16 callee return type and planted retained readnone under needs_load=True
        # (checked directly against _verify_rewritten_abi to avoid triggering RAUW type asserts
        # on +Asserts libLLVM builds).
        import ctypes as C

        for label, bad_ir, needs_load, pattern in (
            (
                "non_i16_ret",
                """
                define private fastcc zeroext i8 @bad(ptr %out) minsize {
                  ret i8 0
                }
                define i8 @caller() minsize {
                  %s = alloca [16 x i8], align 8
                  %v = call fastcc zeroext i8 @bad(ptr %s)
                  ret i8 %v
                }
                """,
                False,
                "does not return i16",
            ),
            (
                "retained_readnone",
                """
                define private fastcc zeroext i16 @bad(ptr readnone %out) minsize {
                  ret i16 0
                }
                define i16 @caller() minsize {
                  %s = alloca [16 x i8], align 8
                  %v = call fastcc zeroext i16 @bad(ptr %s)
                  ret i16 %v
                }
                """,
                True,
                "writeonly/readnone",
            ),
        ):
            with self.subTest(case=label):
                ll_p = self.root / f"{label}.ll"
                bc_p = self.root / f"{label}.bc"
                ll_p.write_text(TARGET_ARM64 + bad_ir, encoding="utf-8")
                subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_p), "-o", str(bc_p)], check=True)
                api = ir_sret_error.LlvmApi(LIBLLVM)
                ctx = api.ContextCreate()
                mod = C.c_void_p()
                buf = C.c_void_p()
                msg = C.c_void_p()
                try:
                    self.assertEqual(0, api.CreateMemBuf(str(bc_p).encode(), C.byref(buf), C.byref(msg)))
                    try:
                        self.assertEqual(0, api.ParseBC(ctx, buf, C.byref(mod)))
                    finally:
                        api.DisposeMemBuf(buf)
                    fn = api.FirstFunction(mod)
                    while fn and api.raw_name(fn) != b"bad":
                        fn = api.NextFunction(fn)
                    self.assertTrue(fn)
                    with self.assertRaisesRegex(ir_sret_error.PassError, pattern):
                        ir_sret_error._verify_rewritten_abi(
                            api,
                            [(fn, needs_load)],
                            i16_ty=api.Int16Ty(ctx),
                            sret_kind=api.attr_kind(b"sret"),
                            zeroext_kind=api.attr_kind(b"zeroext"),
                            mem_drop_p0_kinds=frozenset((api.attr_kind(b"writeonly"), api.attr_kind(b"readnone"))),
                        )
                finally:
                    if mod.value:
                        api.DisposeModule(mod)
                    api.ContextDispose(ctx)

        # End-to-end planted remaining use on superseded old function (skip erasing old call).
        def leak_old_call(api_cls_init):
            def wrapped(api, lib):
                api_cls_init(api, lib)
                orig = api.EraseInst
                def filt(inst):
                    if api.IsACallInst(inst):
                        return
                    orig(inst)
                api.EraseInst = filt
            return wrapped

        out_use = self.root / "planted-use.bc"
        with mock.patch.object(ir_sret_error.LlvmApi, "__init__", leak_old_call(ir_sret_error.LlvmApi.__init__)):
            with self.assertRaisesRegex(ir_sret_error.PassError, "remaining uses"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_use)
        self.assertFalse(out_use.exists())

        # End-to-end real LLVMVerifyModule failure (skip erasing old ret void -> duplicate terminator).
        def leak_old_ret(api_cls_init):
            def wrapped(api, lib):
                api_cls_init(api, lib)
                orig = api.EraseInst
                def filt(inst):
                    if api.IsAReturnInst(inst):
                        return
                    orig(inst)
                api.EraseInst = filt
            return wrapped

        out_ver = self.root / "planted-verify.bc"
        with mock.patch.object(ir_sret_error.LlvmApi, "__init__", leak_old_ret(ir_sret_error.LlvmApi.__init__)):
            with self.assertRaisesRegex(ir_sret_error.PassError, "LLVM module verification failed"):
                ir_sret_error.sret_error_tag(LIBLLVM, src, out_ver)
        self.assertFalse(out_ver.exists())

    # --- Negative cases ---

    def test_skips_address_taken_and_passed_to_self(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { i64, i16 }
            @tbl = internal constant ptr @addr_taken

            define private fastcc void @addr_taken(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private fastcc void @self_arg(ptr sret(%EU) align 8 %out, ptr %p) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              call fastcc void @addr_taken(ptr sret(%EU) align 8 %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v1 = load i16, ptr %tp, align 2
              call fastcc void @self_arg(ptr sret(%EU) align 8 %s, ptr @self_arg)
              %v2 = load i16, ptr %tp, align 2
              %r = add i16 %v1, %v2
              ret i16 %r
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 8
              call fastcc void @addr_taken(ptr sret(%EU) align 8 %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v1 = load i16, ptr %tp, align 2
              call fastcc void @self_arg(ptr sret(%EU) align 8 %s, ptr null)
              %v2 = load i16, ptr %tp, align 2
              %r = add i16 %v1, %v2
              ret i16 %r
            }
        """)
        self.assertEqual(0, summary["functions_rewritten"])
        self.assertIn("define private fastcc void @addr_taken(", ir)
        self.assertIn("define private fastcc void @self_arg(", ir)

    def test_skips_external_linkage_and_wrong_cc_and_naked_and_vararg_and_noreturn(self) -> None:
        summary, _ = self.run_pass("""
            %EU = type { i64, i16 }

            define fastcc void @ext(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private void @ccc(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private fastcc void @nkd(ptr sret(%EU) align 8 %out) minsize naked {
              unreachable
            }

            define private fastcc void @noret(ptr sret(%EU) align 8 %out) minsize {
              unreachable
            }

            define private void @va(ptr sret(%EU) align 8 %out, ...) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private fastcc void @hot_caller_callee(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @ext(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call void @ccc(ptr sret(%EU) align 8 %s)
              %b = load i16, ptr %tp, align 2
              call fastcc void @nkd(ptr sret(%EU) align 8 %s)
              %c = load i16, ptr %tp, align 2
              call fastcc void @noret(ptr sret(%EU) align 8 %s)
              %d = load i16, ptr %tp, align 2
              call void (ptr, ...) @va(ptr sret(%EU) align 8 %s, i32 1)
              %e = load i16, ptr %tp, align 2
              call fastcc void @hot_caller_callee(ptr sret(%EU) align 8 %s)
              %f = load i16, ptr %tp, align 2
              ret i16 %f
            }

            define i16 @c2_cold() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @ext(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call void @ccc(ptr sret(%EU) align 8 %s)
              %b = load i16, ptr %tp, align 2
              call fastcc void @nkd(ptr sret(%EU) align 8 %s)
              %c = load i16, ptr %tp, align 2
              call fastcc void @noret(ptr sret(%EU) align 8 %s)
              %d = load i16, ptr %tp, align 2
              call void (ptr, ...) @va(ptr sret(%EU) align 8 %s, i32 2)
              %e = load i16, ptr %tp, align 2
              ret i16 %e
            }

            define i16 @c2_hot() {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @hot_caller_callee(ptr sret(%EU) align 8 %s)
              %f = load i16, ptr %tp, align 2
              ret i16 %f
            }
        """)
        self.assertEqual(0, summary["functions_rewritten"])

    def test_skips_musttail_caller_and_callee_and_operand_bundles(self) -> None:
        summary, _ = self.run_pass("""
            %EU = type { i64, i16 }
            declare fastcc void @leaf(ptr sret(%EU) align 8)

            define private fastcc void @mt_callee(ptr sret(%EU) align 8 %out) minsize {
              musttail call fastcc void @leaf(ptr sret(%EU) align 8 %out)
              ret void
            }

            define private fastcc void @mt_caller_target(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private fastcc void @bundle_target(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define fastcc void @wrap(ptr sret(%EU) align 8 %out) minsize {
              musttail call fastcc void @mt_caller_target(ptr sret(%EU) align 8 %out)
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @mt_callee(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call fastcc void @mt_caller_target(ptr sret(%EU) align 8 %s)
              %b = load i16, ptr %tp, align 2
              call fastcc void @bundle_target(ptr sret(%EU) align 8 %s) [ "deopt"(i32 0) ]
              %c = load i16, ptr %tp, align 2
              ret i16 %c
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @mt_callee(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call fastcc void @mt_caller_target(ptr sret(%EU) align 8 %s)
              %b = load i16, ptr %tp, align 2
              call fastcc void @bundle_target(ptr sret(%EU) align 8 %s)
              %c = load i16, ptr %tp, align 2
              ret i16 %c
            }
        """)
        self.assertEqual(0, summary["functions_rewritten"])

    def test_skips_intervening_aliasing_writes_and_atomics_and_cross_block(self) -> None:
        summary, _ = self.run_pass("""
            %EU = type { i64, i16, [6 x i8] }
            declare void @clobber()
            declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
            declare void @llvm.lifetime.end.p0(ptr)

            define private fastcc void @f(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 1, ptr %tp, align 2
              ret void
            }

            define i16 @w_direct() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              store i16 2, ptr %tp, align 2
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_overlap() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              %p6 = getelementptr inbounds i8, ptr %s, i64 6
              store i32 0, ptr %p6, align 1
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_dyn(i64 %idx) minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              %pd = getelementptr inbounds i8, ptr %s, i64 %idx
              store i8 0, ptr %pd, align 1
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_loaded_ptr(ptr %pp) minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              %q = load ptr, ptr %pp, align 8
              store i16 0, ptr %q, align 2
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_two_args(ptr %a, ptr %b) minsize {
              call fastcc void @f(ptr sret(%EU) align 8 %a)
              store i16 0, ptr %b, align 2
              %tp = getelementptr inbounds %EU, ptr %a, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_call() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              call void @clobber()
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_fence_and_volatile() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              fence acquire
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_vol_store() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              store volatile i8 0, ptr %s, align 1
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_atomicrmw(ptr %p) minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              %old = atomicrmw add ptr %p, i32 1 monotonic, align 4
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_vol_load() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load volatile i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_atomic_load() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load atomic i16, ptr %tp acquire, align 2
              ret i16 %v
            }

            define i16 @w_memset() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              call void @llvm.memset.p0.i64(ptr align 8 %s, i8 0, i64 16, i1 false)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_lifetime() minsize {
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              call void @llvm.lifetime.end.p0(ptr %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @w_other_block() minsize {
            entry:
              %s = alloca %EU, align 8
              call fastcc void @f(ptr sret(%EU) align 8 %s)
              br label %next
            next:
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }
        """)
        self.assertEqual(0, summary["functions_rewritten"])

    def test_skips_one_caller_and_insufficient_loads_and_bad_struct_shapes(self) -> None:
        summary, _ = self.run_pass("""
            %EU = type { i64, i16 }
            %BadI32 = type { i64, i32 }
            %BadI8 = type { i64, i8 }
            %Single = type { i16 }

            define private fastcc void @one_caller(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private fastcc void @one_load(ptr sret(%EU) align 8 %out) minsize {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 0, ptr %tp, align 2
              ret void
            }

            define private fastcc void @bad32(ptr sret(%BadI32) align 8 %out) minsize {
              ret void
            }

            define private fastcc void @bad8(ptr sret(%BadI8) align 8 %out) minsize {
              ret void
            }

            define private fastcc void @single(ptr sret(%Single) align 2 %out) minsize {
              ret void
            }

            define private fastcc void @nonstruct(ptr sret(i16) align 2 %out) minsize {
              ret void
            }

            define private fastcc void @no_sret(ptr %out) minsize {
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @one_caller(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call fastcc void @one_load(ptr sret(%EU) align 8 %s)
              %b = load i16, ptr %tp, align 2
              %s32 = alloca %BadI32, align 8
              call fastcc void @bad32(ptr sret(%BadI32) align 8 %s32)
              %s8 = alloca %BadI8, align 8
              call fastcc void @bad8(ptr sret(%BadI8) align 8 %s8)
              %ss = alloca %Single, align 2
              call fastcc void @single(ptr sret(%Single) align 2 %ss)
              %si = alloca i16, align 2
              call fastcc void @nonstruct(ptr sret(i16) align 2 %si)
              call fastcc void @no_sret(ptr %s)
              ret i16 %b
            }

            define void @c2() minsize {
              %s = alloca %EU, align 8
              call fastcc void @one_load(ptr sret(%EU) align 8 %s)
              %s32 = alloca %BadI32, align 8
              call fastcc void @bad32(ptr sret(%BadI32) align 8 %s32)
              %s8 = alloca %BadI8, align 8
              call fastcc void @bad8(ptr sret(%BadI8) align 8 %s8)
              %ss = alloca %Single, align 2
              call fastcc void @single(ptr sret(%Single) align 2 %ss)
              %si = alloca i16, align 2
              call fastcc void @nonstruct(ptr sret(i16) align 2 %si)
              call fastcc void @no_sret(ptr %s)
              ret void
            }
        """)
        self.assertEqual(0, summary["functions_rewritten"])

    def test_skips_invoke_and_blockaddress_and_mismatched_sret_callsite(self) -> None:
        summary, _ = self.run_pass("""
            %EU = type { i64, i16 }
            %EU2 = type { i64, i16 }
            declare i32 @__gxx_personality_v0(...)
            @ba = internal constant ptr blockaddress(@has_ba, %bb)

            define private fastcc void @inv_target(ptr sret(%EU) align 8 %out) minsize {
              ret void
            }

            define private fastcc void @has_ba(ptr sret(%EU) align 8 %out) minsize {
            entry:
              br label %bb
            bb:
              ret void
            }

            define private fastcc void @mismatch(ptr sret(%EU) align 8 %out) minsize {
              ret void
            }

            define i16 @c1() minsize personality ptr @__gxx_personality_v0 {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              invoke fastcc void @inv_target(ptr sret(%EU) align 8 %s) to label %cont unwind label %lpad
            cont:
              call fastcc void @has_ba(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call fastcc void @mismatch(ptr sret(%EU2) align 8 %s)
              %b = load i16, ptr %tp, align 2
              ret i16 %b
            lpad:
              %lp = landingpad { ptr, i32 } cleanup
              resume { ptr, i32 } %lp
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 8
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              call fastcc void @inv_target(ptr sret(%EU) align 8 %s)
              %a = load i16, ptr %tp, align 2
              call fastcc void @has_ba(ptr sret(%EU) align 8 %s)
              %b = load i16, ptr %tp, align 2
              call fastcc void @mismatch(ptr sret(%EU) align 8 %s)
              %c = load i16, ptr %tp, align 2
              ret i16 %c
            }
        """)
        self.assertEqual(0, summary["functions_rewritten"])

    def test_unaligned_param0_fallback_load_and_multiple_loads_and_comdat(self) -> None:
        summary, ir = self.run_pass(
            """
            %EU = type { i64, i16 }
            $grp = comdat any
            declare void @fill(ptr)

            define private fastcc void @no_align(ptr sret(%EU) %out) minsize {
              call void @fill(ptr %out)
              ret void
            }

            define internal fastcc void @with_comdat(ptr sret(%EU) align 8 %out) minsize comdat($grp) {
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 1, ptr %tp, align 2
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              call fastcc void @no_align(ptr sret(%EU) %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %a = load i16, ptr %tp, align 2
              %b = load i16, ptr %tp, align 2
              call fastcc void @with_comdat(ptr sret(%EU) align 8 %s)
              %c = load i16, ptr %tp, align 2
              %ab = add i16 %a, %b
              %abc = add i16 %ab, %c
              ret i16 %abc
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 8
              call fastcc void @no_align(ptr sret(%EU) %s)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %a = load i16, ptr %tp, align 2
              call fastcc void @with_comdat(ptr sret(%EU) align 8 %s)
              %c = load i16, ptr %tp, align 2
              %r = add i16 %a, %c
              ret i16 %r
            }
            """,
            target=TARGET_X86_64,
        )
        self.assertEqual(
            {"pass": "sret-error-tag", "functions_rewritten": 1, "calls_rewritten": 2, "loads_replaced": 3},
            summary,
        )
        self.assertIn("load i16, ptr %sret.tag.ptr, align 1", _body(ir, "no_align"))
        self.assertIn("define internal fastcc void @with_comdat(", ir)

    def test_preserves_debug_info_subprogram_and_locations(self) -> None:
        summary, ir = self.run_pass("""
            %EU = type { i64, i16 }
            declare void @fill(ptr)

            define private fastcc void @dbg_fn(ptr sret(%EU) align 8 %out) minsize !dbg !5 {
              call void @fill(ptr %out), !dbg !8
              ret void, !dbg !8
            }

            define i16 @c1() minsize !dbg !9 {
              %s = alloca %EU, align 8
              call fastcc void @dbg_fn(ptr sret(%EU) align 8 %s), !dbg !10
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v, !dbg !10
            }

            define i16 @c2() minsize !dbg !11 {
              %s = alloca %EU, align 8
              call fastcc void @dbg_fn(ptr sret(%EU) align 8 %s), !dbg !12
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v, !dbg !12
            }

            !llvm.dbg.cu = !{!0}
            !llvm.module.flags = !{!3, !4}
            !0 = distinct !DICompileUnit(language: DW_LANG_C99, file: !1, isOptimized: true, runtimeVersion: 0, emissionKind: LineTablesOnly)
            !1 = !DIFile(filename: "t.c", directory: "/tmp")
            !3 = !{i32 7, !"Dwarf Version", i32 4}
            !4 = !{i32 2, !"Debug Info Version", i32 3}
            !5 = distinct !DISubprogram(name: "dbg_fn", scope: !1, file: !1, line: 1, type: !6, spFlags: DISPFlagLocalToUnit | DISPFlagDefinition, unit: !0)
            !6 = !DISubroutineType(types: !7)
            !7 = !{null}
            !8 = !DILocation(line: 2, column: 1, scope: !5)
            !9 = distinct !DISubprogram(name: "c1", scope: !1, file: !1, line: 5, type: !6, spFlags: DISPFlagDefinition, unit: !0)
            !10 = !DILocation(line: 6, column: 1, scope: !9)
            !11 = distinct !DISubprogram(name: "c2", scope: !1, file: !1, line: 10, type: !6, spFlags: DISPFlagDefinition, unit: !0)
            !12 = !DILocation(line: 11, column: 1, scope: !11)
        """)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["loads_replaced"])
        self.assertIn("!dbg !", _body(ir, "dbg_fn").splitlines()[0])

    def test_cli_validation_and_missing_input(self) -> None:
        missing = self.root / "does-not-exist.bc"
        out = self.root / "out.bc"
        proc = subprocess.run(
            [sys.executable, "-m", "scripts.pgso.ir_sret_error", "--libllvm", str(LIBLLVM), str(missing), str(out)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(1, proc.returncode)
        self.assertIn("ir_sret_error:", proc.stderr)
        self.assertEqual(1, len(proc.stderr.splitlines()))

        bad_arg = subprocess.run(
            [sys.executable, "-m", "scripts.pgso.ir_sret_error", "--libllvm", str(LIBLLVM), "--min-callers", "0", str(missing), str(out)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(2, bad_arg.returncode)

        bad_rep = subprocess.run(
            [sys.executable, "-m", "scripts.pgso.ir_sret_error", "--libllvm", str(LIBLLVM), "--min-replaced", "-1", str(missing), str(out)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(2, bad_rep.returncode)

    def test_readnone_with_and_without_fallback_load_and_planted_bug_exec(self) -> None:
        from unittest import mock
        from scripts.pgso import ir_sret_error

        # (a) With fallback load: readnone on param 0 and memory/readnone on callee & call sites must be stripped,
        #     and the linked executable must return the exact tag sum (11 + 29 = 40).
        with_load_ir = """
            %EU = type { i64, i16 }

            define private fastcc void @rn_load(ptr sret(%EU) align 8 readnone %out, i16 %tag) minsize readnone {
            entry:
              br label %done
            done:
              call void @fill_eu(ptr %out, i16 %tag)
              ret void
            }

            define void @fill_eu(ptr %p, i16 %tag) noinline {
              store i64 123, ptr %p, align 8
              %tp = getelementptr inbounds %EU, ptr %p, i32 0, i32 1
              store i16 %tag, ptr %tp, align 2
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              call fastcc void @rn_load(ptr sret(%EU) align 8 readnone %s, i16 11) readnone
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 8
              call fastcc void @rn_load(ptr sret(%EU) align 8 readnone %s, i16 29) memory(none)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i32 @main() {
              %a = call i16 @c1()
              %b = call i16 @c2()
              %sum = add i16 %a, %b
              %r = zext i16 %sum to i32
              ret i32 %r
            }
        """
        summary, dis, rc = self.run_pass_and_execute(with_load_ir)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(2, summary["loads_replaced"])
        self.assertEqual(40, rc)
        self.assertIn("load i16, ptr %sret.tag.ptr", _body(dis, "rn_load"))
        self.assertNotIn("readnone", _body(dis, "rn_load"))
        self.assertNotIn("readnone", _body(dis, "c1"))
        self.assertNotIn("readnone", _body(dis, "c2"))
        self.assertNotIn("memory(none)", _body(dis, "c2"))

        # (b) Without fallback load (same-block store forwarding): no load is inserted,
        #     and the linked executable returns the exact tag sum (7 + 13 = 20).
        no_load_ir = """
            %EU = type { i64, i16 }

            define private fastcc void @rn_fwd(ptr sret(%EU) align 8 %out, i16 %tag) minsize {
              store i64 55, ptr %out, align 8
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 %tag, ptr %tp, align 2
              ret void
            }

            define i16 @c1() minsize {
              %s = alloca %EU, align 8
              call fastcc void @rn_fwd(ptr sret(%EU) align 8 %s, i16 7)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @c2() minsize {
              %s = alloca %EU, align 8
              call fastcc void @rn_fwd(ptr sret(%EU) align 8 %s, i16 13)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i32 @main() {
              %a = call i16 @c1()
              %b = call i16 @c2()
              %sum = add i16 %a, %b
              %r = zext i16 %sum to i32
              ret i32 %r
            }
        """
        summary_nl, dis_nl, rc_nl = self.run_pass_and_execute(no_load_ir)
        self.assertEqual(1, summary_nl["functions_rewritten"])
        self.assertEqual(20, rc_nl)
        self.assertNotIn("load i16", _body(dis_nl, "rn_fwd"))

        # (c) Planted bug: if function/call-site memory/readnone drop is broken under needs_load=True,
        #     internal ABI verification must fail closed and write no output file.
        src_ll = self.root / "planted-rn.ll"
        src_bc = self.root / "planted-rn.bc"
        out_bc = self.root / "planted-rn-out.bc"
        src_ll.write_text(TARGET_X86_64 + with_load_ir, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(src_ll), "-o", str(src_bc)], check=True)
        real_rewrite = ir_sret_error._rewrite_function

        def buggy_keep_fn_readnone(*args, **kwargs):
            kwargs["mem_drop_fn_kinds"] = frozenset()
            return real_rewrite(*args, **kwargs)

        with mock.patch.object(ir_sret_error, "_rewrite_function", side_effect=buggy_keep_fn_readnone):
            with self.assertRaisesRegex(ir_sret_error.PassError, "writeonly/readnone/memory"):
                ir_sret_error.sret_error_tag(LIBLLVM, src_bc, out_bc)
        self.assertFalse(out_bc.exists())

    def test_tail_markers_drop_on_alloca_and_byval_keep_on_non_alloca_and_planted_bug_exec(self) -> None:
        from unittest import mock
        from scripts.pgso import ir_sret_error

        ir_src = """
            %EU = type { i64, i16 }

            define private fastcc void @callee(ptr sret(%EU) align 8 %out, i16 %tag) minsize noinline {
              store i64 99, ptr %out, align 8
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 %tag, ptr %tp, align 2
              ret void
            }

            ; Caller passing local alloca with `tail`: pass MUST drop `tail` so sibling-call TCO
            ; cannot pop this frame before @callee writes %slot.
            define i16 @caller_alloca() minsize noinline {
              %slot = alloca %EU, align 8
              tail call fastcc void @callee(ptr sret(%EU) align 8 %slot, i16 17)
              %tp = getelementptr inbounds %EU, ptr %slot, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            ; Caller passing byval stack argument with `tail`: pass MUST drop `tail`.
            define i16 @caller_byval(ptr byval(%EU) align 8 %bv) minsize noinline {
              tail call fastcc void @callee(ptr sret(%EU) align 8 %bv, i16 5)
              %tp = getelementptr inbounds %EU, ptr %bv, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            ; Caller passing non-byval pointer argument with `tail`: pass preserves `tail`.
            define i16 @caller_ptr_tail(ptr %p) minsize noinline {
              tail call fastcc void @callee(ptr sret(%EU) align 8 %p, i16 19)
              %tp = getelementptr inbounds %EU, ptr %p, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            ; Caller with `notail`: pass MUST preserve `notail`.
            define i16 @caller_notail(ptr %p) minsize noinline {
              notail call fastcc void @callee(ptr sret(%EU) align 8 %p, i16 3)
              %tp = getelementptr inbounds %EU, ptr %p, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i32 @main() {
              %a = call i16 @caller_alloca()
              %buf = alloca %EU, align 8
              store %EU zeroinitializer, ptr %buf, align 8
              %b = call i16 @caller_byval(ptr byval(%EU) align 8 %buf)
              %c = call i16 @caller_ptr_tail(ptr %buf)
              %d = call i16 @caller_notail(ptr %buf)
              %s1 = add i16 %a, %b
              %s2 = add i16 %s1, %c
              %s3 = add i16 %s2, %d
              %r = zext i16 %s3 to i32
              ret i32 %r
            }
        """
        summary, dis, rc = self.run_pass_and_execute(ir_src)
        self.assertEqual(1, summary["functions_rewritten"])
        self.assertEqual(4, summary["calls_rewritten"])
        self.assertEqual(4, summary["loads_replaced"])
        self.assertEqual(17 + 5 + 19 + 3, rc)

        alloca_body = _body(dis, "caller_alloca")
        self.assertIn("  %sret.tag = call fastcc zeroext i16 @callee(", alloca_body)
        self.assertNotIn("tail call", alloca_body)

        byval_body = _body(dis, "caller_byval")
        self.assertIn("  %sret.tag = call fastcc zeroext i16 @callee(", byval_body)
        self.assertNotIn("tail call", byval_body)

        ptr_body = _body(dis, "caller_ptr_tail")
        self.assertIn("tail call fastcc zeroext i16 @callee(", ptr_body)

        notail_body = _body(dis, "caller_notail")
        self.assertIn("notail call fastcc zeroext i16 @callee(", notail_body)

        # Planted bug: forcing `tail` to remain on an alloca-backed call must be rejected by _verify_rewritten_abi.
        src_ll = self.root / "planted-tail.ll"
        src_bc = self.root / "planted-tail.bc"
        out_bc = self.root / "planted-tail-out.bc"
        src_ll.write_text(TARGET_X86_64 + ir_src, encoding="utf-8")
        subprocess.run([str(LLVM_BIN / "llvm-as"), str(src_ll), "-o", str(src_bc)], check=True)
        real_can_preserve = ir_sret_error._can_preserve_tail_marker

        def buggy_preserve_on_rewrite(llvm, td, call, *, stack_arg_kinds):
            import inspect
            if any(frame.function == "_rewrite_function" for frame in inspect.stack()):
                return True
            return real_can_preserve(llvm, td, call, stack_arg_kinds=stack_arg_kinds)

        with mock.patch.object(ir_sret_error, "_can_preserve_tail_marker", side_effect=buggy_preserve_on_rewrite):
            with self.assertRaisesRegex(ir_sret_error.PassError, "tail call.*caller stack/unknown"):
                ir_sret_error.sret_error_tag(LIBLLVM, src_bc, out_bc)
        self.assertFalse(out_bc.exists())

    def test_fallback_load_skips_unproven_null_caller_and_executes_without_fault(self) -> None:
        # Callee takes a fallback-load branch (cross-block store) AND has one early-exit path that
        # never dereferences %out when %skip is true. Caller @c_null passes `null` with %skip=true
        # and ignores the sret slot: inserting an unconditional fallback load would SIGSEGV!
        ir_src = """
            %EU = type { i64, i16 }

            define private fastcc void @maybe_write(ptr sret(%EU) align 8 %out, i1 %skip, i16 %tag) minsize noinline {
            entry:
              br i1 %skip, label %early, label %write
            write:
              %tp = getelementptr inbounds %EU, ptr %out, i32 0, i32 1
              store i16 %tag, ptr %tp, align 2
              br label %early
            early:
              ret void
            }

            define i16 @c_load1() minsize noinline {
              %s = alloca %EU, align 8
              call fastcc void @maybe_write(ptr sret(%EU) align 8 %s, i1 false, i16 12)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define i16 @c_load2() minsize noinline {
              %s = alloca %EU, align 8
              call fastcc void @maybe_write(ptr sret(%EU) align 8 %s, i1 false, i16 30)
              %tp = getelementptr inbounds %EU, ptr %s, i32 0, i32 1
              %v = load i16, ptr %tp, align 2
              ret i16 %v
            }

            define void @c_null() minsize noinline {
              call fastcc void @maybe_write(ptr sret(%EU) align 8 null, i1 true, i16 0)
              ret void
            }

            define i32 @main() {
              call void @c_null()
              %a = call i16 @c_load1()
              %b = call i16 @c_load2()
              %sum = add i16 %a, %b
              %r = zext i16 %sum to i32
              ret i32 %r
            }
        """
        summary, dis, rc = self.run_pass_and_execute(ir_src)
        self.assertEqual(0, summary["functions_rewritten"])
        self.assertEqual(42, rc)
        self.assertIn("define private fastcc void @maybe_write(", dis)


if __name__ == "__main__":
    unittest.main()
