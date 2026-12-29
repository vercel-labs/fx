from __future__ import annotations

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

LLVM_BIN = pathlib.Path(os.environ.get("FX_PGSO_LLVM_BIN", "/opt/homebrew/opt/llvm@22/bin"))
LIBLLVM = (LLVM_BIN.parent / "lib" / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")).resolve()
AVAILABLE = (
    (LLVM_BIN / "llvm-as").is_file()
    and (LLVM_BIN / "llvm-dis").is_file()
    and (LLVM_BIN / "opt").is_file()
    and (LLVM_BIN / "lli").is_file()
    and LIBLLVM.is_file()
)


def _assemble(ir_text: str, out_bc: pathlib.Path) -> pathlib.Path:
    ll_path = out_bc.with_suffix(".ll")
    ll_path.write_text(ir_text, encoding="utf-8")
    subprocess.run([str(LLVM_BIN / "llvm-as"), str(ll_path), "-o", str(out_bc)], check=True)
    return out_bc


def _disassemble(bc_path: pathlib.Path) -> str:
    return subprocess.run(
        [str(LLVM_BIN / "llvm-dis"), str(bc_path), "-o", "-"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout


@unittest.skipUnless(AVAILABLE, "pinned LLVM 22 with libLLVM is not installed")
class MergeSimilarColdTests(unittest.TestCase):
    def _run_pass(
        self,
        ir_text: str,
        *,
        max_k: int = 8,
        min_insts: int = 4,
    ) -> tuple[dict[str, object], str, bytes]:
        from scripts.split_opt import ir_merge_similar

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir_text, root / "in.bc")
            out_bc = root / "out.bc"
            summary = ir_merge_similar.merge_similar_cold(
                LIBLLVM,
                in_bc,
                out_bc,
                max_k=max_k,
                min_insts=min_insts,
            )
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            out_ir = _disassemble(out_bc)
            return summary, out_ir, out_bc.read_bytes()

    def _run_lli(self, ir_text: str, *, max_k: int = 8, min_insts: int = 4) -> tuple[dict[str, object], str, int]:
        from scripts.split_opt import ir_merge_similar

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir_text, root / "in.bc")
            out_bc = root / "out.bc"
            summary = ir_merge_similar.merge_similar_cold(
                LIBLLVM,
                in_bc,
                out_bc,
                max_k=max_k,
                min_insts=min_insts,
            )
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            out_ir = _disassemble(out_bc)
            result = subprocess.run(
                [str(LLVM_BIN / "lli"), str(out_bc)],
                capture_output=True,
                text=True,
                check=False,
            )
            return summary, out_ir, result.returncode

    def test_merges_scalar_global_and_callee_groups_and_executes_correctly(self) -> None:
        ir = """
@g1 = private unnamed_addr constant [4 x i8] c"\\01\\02\\03\\04"
@g2 = private unnamed_addr constant [4 x i8] c"\\0a\\0b\\0c\\0d"

define internal i32 @helper_a(i32 %x) #0 {
  %r = add i32 %x, 3
  ret i32 %r
}

define internal i32 @helper_b(i32 %x) #0 {
  %r = add i32 %x, 9
  ret i32 %r
}

define internal i32 @cold_f1(i32 %x) #0 {
  %p = getelementptr inbounds i8, ptr @g1, i64 1
  %b = load i8, ptr %p, align 1
  %bz = zext i8 %b to i32
  %s = add i32 %x, 10
  %t = add i32 %s, 10
  %u0 = add i32 %t, %bz
  %u1 = xor i32 %u0, 0
  %u2 = add i32 %u1, 0
  %u3 = or i32 %u2, 0
  %u4 = xor i32 %u3, 0
  %u5 = add i32 %u4, 0
  %u6 = or i32 %u5, 0
  %u7 = xor i32 %u6, 0
  %u8 = add i32 %u7, 0
  %u9 = or i32 %u8, 0
  %u10 = xor i32 %u9, 0
  %u11 = add i32 %u10, 0
  %u12 = or i32 %u11, 0
  %r = call i32 @helper_a(i32 %u12)
  ret i32 %r
}

define internal i32 @cold_f2(i32 %x) #0 {
  %p = getelementptr inbounds i8, ptr @g2, i64 1
  %b = load i8, ptr %p, align 1
  %bz = zext i8 %b to i32
  %s = add i32 %x, 20
  %t = add i32 %s, 20
  %u0 = add i32 %t, %bz
  %u1 = xor i32 %u0, 0
  %u2 = add i32 %u1, 0
  %u3 = or i32 %u2, 0
  %u4 = xor i32 %u3, 0
  %u5 = add i32 %u4, 0
  %u6 = or i32 %u5, 0
  %u7 = xor i32 %u6, 0
  %u8 = add i32 %u7, 0
  %u9 = or i32 %u8, 0
  %u10 = xor i32 %u9, 0
  %u11 = add i32 %u10, 0
  %u12 = or i32 %u11, 0
  %r = call i32 @helper_b(i32 %u12)
  ret i32 %r
}

define i32 @main() #0 {
  %a = call i32 @cold_f1(i32 5)
  %b = call i32 @cold_f2(i32 5)
  ; cold_f1(5) = (5+10+10+2)+3 = 30; cold_f2(5) = (5+20+20+11)+9 = 65; sum = 95
  %sum = add i32 %a, %b
  ret i32 %sum
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(95, rc)
        self.assertEqual(1, summary["merged_groups"])
        self.assertEqual(2, summary["merged_fns"])
        self.assertIn("@_pgso.merged.0(", out_ir)
        # Correlated constant (10/20 used twice) deduplicates to 1 int param + 1 global + 1 callee = 3 extra params
        self.assertIn("define internal i32 @_pgso.merged.0(i32 %0, ptr %1, i32 %2, ptr %3)", out_ir)

    def test_merges_address_taken_functions_via_distinct_thunks_and_preserves_identity(self) -> None:
        ir = """
@tbl = internal constant [2 x ptr] [ptr @at_table_1, ptr @at_table_2]
@raw_addr = internal constant i64 ptrtoint (ptr @at_ptr_1 to i64)

define internal i32 @at_table_1(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 11
  ret i32 %f
}

define internal i32 @at_table_2(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 11
  ret i32 %f
}

define internal i32 @at_cmp_1(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 11
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 11
  ret i32 %f
}

define internal i32 @at_cmp_2(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 11
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 11
  ret i32 %f
}

define internal i32 @at_ptr_1(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 21
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 11
  ret i32 %f
}

define internal i32 @take_cb(ptr %fn, i32 %x) #0 {
  %r = call i32 %fn(i32 %x)
  ret i32 %r
}

define i32 @main() #0 {
  %p1 = load ptr, ptr @tbl, align 8
  %p2_ptr = getelementptr inbounds ptr, ptr @tbl, i64 1
  %p2 = load ptr, ptr %p2_ptr, align 8
  %r1 = call i32 %p1(i32 1)
  %r2 = call i32 %p2(i32 1)
  %r3 = call i32 @take_cb(ptr @at_cmp_1, i32 1)
  %r4 = call i32 @take_cb(ptr @at_cmp_2, i32 1)
  %r5 = call i32 @take_cb(ptr @at_ptr_1, i32 1)
  %addr = load volatile i64, ptr @raw_addr, align 8
  %nonzero = icmp ne i64 %addr, 0
  %eq = icmp eq ptr @at_cmp_1, @at_cmp_2
  ; Expected values:
  ; x=1, c=1 -> (2*3^5)+7+9 = 19, 19^11 = 24
  ; x=1, c=2 -> (3*3^5)+7+9 = 28, 28^11 = 23
  ; x=1, c=11 -> (12*3^5)+7+9 = 49, 49^11 = 58
  ; x=1, c=21 -> (22*3^5)+7+9 = 87, 87^11 = 92
  %ok1 = icmp eq i32 %r1, 24
  %ok2 = icmp eq i32 %r2, 23
  %ok3 = icmp eq i32 %r3, 58
  %ok4 = icmp eq i32 %r4, 58
  %ok5 = icmp eq i32 %r5, 92
  %neq = xor i1 %eq, true
  %a1 = and i1 %ok1, %ok2
  %a2 = and i1 %ok3, %ok4
  %a3 = and i1 %ok5, %neq
  %a4 = and i1 %a1, %a2
  %a5 = and i1 %a3, %nonzero
  %all_ok = and i1 %a4, %a5
  %rc = select i1 %all_ok, i32 0, i32 1
  ret i32 %rc
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, rc = self._run_lli(ir, max_k=32, min_insts=3)
        self.assertEqual(0, rc)
        self.assertEqual(1, summary["merged_groups"])
        self.assertEqual(5, summary["merged_fns"])
        self.assertEqual(5, summary["merged_addr_taken_fns"])
        # Helper gets unnamed_addr; every address-taken member stays as a distinct thunk.
        merged_line = next(ln for ln in out_ir.splitlines() if ln.startswith("define internal i32 @_pgso.merged.0("))
        self.assertIn("unnamed_addr", merged_line)
        for fn_name in ("at_table_1", "at_table_2", "at_cmp_1", "at_cmp_2", "at_ptr_1"):
            hdr = next(ln for ln in out_ir.splitlines() if f"@{fn_name}(" in ln and ln.startswith("define "))
            # Compared (icmp), converted (ptrtoint), and duplicate-arg (at_cmp_1/at_cmp_2) thunks must NOT have unnamed_addr.
            if fn_name in ("at_cmp_1", "at_cmp_2", "at_ptr_1"):
                self.assertNotIn("unnamed_addr", hdr, hdr)

    def test_immarg_operands_not_parameterized_while_umul_overflow_is(self) -> None:
        ir = """
declare void @llvm.memcpy.p0.p0.i64(ptr noalias writeonly captures(none), ptr noalias readonly captures(none), i64, i1 immarg)
declare { i64, i1 } @llvm.umul.with.overflow.i64(i64, i64)

define internal void @copy_nonvol(ptr %d, ptr %s) #0 {
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 false)
  ret void
}

define internal void @copy_vol(ptr %d, ptr %s) #0 {
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 true)
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 true)
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 true)
  ret void
}

define internal i64 @scale_40(i64 %n) #0 {
  %m = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %n, i64 40)
  %v = extractvalue { i64, i1 } %m, 0
  %o = extractvalue { i64, i1 } %m, 1
  %s = select i1 %o, i64 0, i64 %v
  %a = add i64 %s, 1
  %b = add i64 %a, 40
  %c = xor i64 %b, 0
  %d = or i64 %c, 0
  %e = add i64 %d, 0
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  ret i64 %g
}

define internal i64 @scale_80(i64 %n) #0 {
  %m = call { i64, i1 } @llvm.umul.with.overflow.i64(i64 %n, i64 80)
  %v = extractvalue { i64, i1 } %m, 0
  %o = extractvalue { i64, i1 } %m, 1
  %s = select i1 %o, i64 0, i64 %v
  %a = add i64 %s, 1
  %b = add i64 %a, 80
  %c = xor i64 %b, 0
  %d = or i64 %c, 0
  %e = add i64 %d, 0
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  ret i64 %g
}

define i32 @main() #0 {
  %buf = alloca [16 x i8], align 8
  %p2 = getelementptr inbounds i8, ptr %buf, i64 8
  call void @copy_nonvol(ptr %buf, ptr %p2)
  call void @copy_vol(ptr %buf, ptr %p2)
  %x = call i64 @scale_40(i64 2)
  %y = call i64 @scale_80(i64 1)
  ; scale_40(2) = 80+1+40 = 121; scale_80(1) = 80+1+80 = 161; diff = 40
  %diff = sub i64 %y, %x
  %r = trunc i64 %diff to i32
  ret i32 %r
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(40, rc)
        # copy_nonvol vs copy_vol MUST NOT merge (immarg differs), while scale_40/scale_80 MUST merge!
        self.assertEqual(1, summary["merged_groups"])
        self.assertIn("call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 false)", out_ir)
        self.assertIn("call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 8, i1 true)", out_ir)

    def test_abi_attributes_and_calling_conventions(self) -> None:
        ir = """
%pair = type { i32, i32 }

define internal fastcc void @sret_fast_1(ptr sret(%pair) align 4 %out, i16 zeroext %v) #0 {
  %z = zext i16 %v to i32
  %a = add i32 %z, 3
  %b = mul i32 %a, 2
  %b1 = xor i32 %b, 0
  %b2 = or i32 %b1, 0
  %b3 = add i32 %b2, 0
  %b4 = xor i32 %b3, 0
  %b5 = or i32 %b4, 0
  %p0 = insertvalue %pair poison, i32 %a, 0
  %p1 = insertvalue %pair %p0, i32 %b5, 1
  store %pair %p1, ptr %out, align 4
  ret void
}

define internal fastcc void @sret_fast_2(ptr sret(%pair) align 4 %out, i16 zeroext %v) #0 {
  %z = zext i16 %v to i32
  %a = add i32 %z, 7
  %b = mul i32 %a, 2
  %b1 = xor i32 %b, 0
  %b2 = or i32 %b1, 0
  %b3 = add i32 %b2, 0
  %b4 = xor i32 %b3, 0
  %b5 = or i32 %b4, 0
  %p0 = insertvalue %pair poison, i32 %a, 0
  %p1 = insertvalue %pair %p0, i32 %b5, 1
  store %pair %p1, ptr %out, align 4
  ret void
}

define internal void @sret_ccc_diff(ptr sret(%pair) align 4 %out, i16 zeroext %v) #0 {
  %z = zext i16 %v to i32
  %a = add i32 %z, 11
  %b = mul i32 %a, 2
  %b1 = xor i32 %b, 0
  %b2 = or i32 %b1, 0
  %b3 = add i32 %b2, 0
  %b4 = xor i32 %b3, 0
  %b5 = or i32 %b4, 0
  %p0 = insertvalue %pair poison, i32 %a, 0
  %p1 = insertvalue %pair %p0, i32 %b5, 1
  store %pair %p1, ptr %out, align 4
  ret void
}

define internal fastcc void @sret_sext_diff(ptr sret(%pair) align 4 %out, i16 signext %v) #0 {
  %z = zext i16 %v to i32
  %a = add i32 %z, 13
  %b = mul i32 %a, 2
  %b1 = xor i32 %b, 0
  %b2 = or i32 %b1, 0
  %b3 = add i32 %b2, 0
  %b4 = xor i32 %b3, 0
  %b5 = or i32 %b4, 0
  %p0 = insertvalue %pair poison, i32 %a, 0
  %p1 = insertvalue %pair %p0, i32 %b5, 1
  store %pair %p1, ptr %out, align 4
  ret void
}

define i32 @main() #0 {
  %o1 = alloca %pair, align 4
  %o2 = alloca %pair, align 4
  %o3 = alloca %pair, align 4
  %o4 = alloca %pair, align 4
  call fastcc void @sret_fast_1(ptr sret(%pair) align 4 %o1, i16 zeroext 5)
  call fastcc void @sret_fast_2(ptr sret(%pair) align 4 %o2, i16 zeroext 5)
  call void @sret_ccc_diff(ptr sret(%pair) align 4 %o3, i16 zeroext 5)
  call fastcc void @sret_sext_diff(ptr sret(%pair) align 4 %o4, i16 signext 5)
  %v1 = load %pair, ptr %o1, align 4
  %v2 = load %pair, ptr %o2, align 4
  %v3 = load %pair, ptr %o3, align 4
  %v4 = load %pair, ptr %o4, align 4
  %s1 = extractvalue %pair %v1, 1
  %s2 = extractvalue %pair %v2, 1
  %s3 = extractvalue %pair %v3, 0
  %s4 = extractvalue %pair %v4, 0
  ; s1=(5+3)*2=16, s2=(5+7)*2=24, s3=16, s4=18 => total=74
  %t1 = add i32 %s1, %s2
  %t2 = add i32 %s3, %s4
  %tot = add i32 %t1, %t2
  ret i32 %tot
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(74, rc)
        self.assertEqual(1, summary["merged_groups"])
        self.assertEqual(2, summary["merged_fns"])
        self.assertIn("define internal fastcc void @_pgso.merged.0(ptr sret(%pair)", out_ir)
        self.assertIn("i16 zeroext", out_ir)

    def test_personality_skipped_and_nounwind_intersected(self) -> None:
        ir = """
declare i32 @__gxx_personality_v0(...)

define internal i32 @eh_1(i32 %x) #0 personality ptr @__gxx_personality_v0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = add i32 %b, 5
  %d = xor i32 %c, 7
  ret i32 %d
}

define internal i32 @eh_2(i32 %x) #0 personality ptr @__gxx_personality_v0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = add i32 %b, 5
  %d = xor i32 %c, 7
  ret i32 %d
}

define internal i32 @nw_yes(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = add i32 %b, 5
  %d = xor i32 %c, 7
  %e = add i32 %d, 11
  %f = add i32 %e, 13
  %g = xor i32 %f, 0
  %h = or i32 %g, 0
  %i = add i32 %h, 0
  %j = xor i32 %i, 0
  %k = or i32 %j, 0
  ret i32 %k
}

define internal i32 @nw_no(i32 %x) #1 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = add i32 %b, 5
  %d = xor i32 %c, 7
  %e = add i32 %d, 11
  %f = add i32 %e, 13
  %g = xor i32 %f, 0
  %h = or i32 %g, 0
  %i = add i32 %h, 0
  %j = xor i32 %i, 0
  %k = or i32 %j, 0
  ret i32 %k
}

define i32 @main() #0 {
  %r1 = call i32 @eh_1(i32 1)
  %r2 = call i32 @eh_2(i32 1)
  %r3 = call i32 @nw_yes(i32 1)
  %r4 = call i32 @nw_no(i32 1)
  %s = add i32 %r1, %r2
  %t = add i32 %r3, %r4
  %u = add i32 %s, %t
  ret i32 %u
}

attributes #0 = { minsize nounwind }
attributes #1 = { minsize }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        # eh_1/eh_2 skipped (personality); nw_yes/nw_no merged WITHOUT nounwind because nw_no lacks it
        self.assertEqual(1, summary["merged_groups"])
        self.assertIn("define internal i32 @_pgso.merged.0(", out_ir)
        # Verify @_pgso.merged.0's attribute group does NOT contain nounwind
        merged_line = next(ln for ln in out_ir.splitlines() if "define internal i32 @_pgso.merged.0(" in ln)
        attr_ref = merged_line.rsplit("#", 1)[-1].split()[0]
        attr_line = next(ln for ln in out_ir.splitlines() if ln.startswith(f"attributes #{attr_ref} ="))
        self.assertIn("minsize", attr_line)
        self.assertNotIn("nounwind", attr_line)

    def test_skips_varargs_musttail_and_inline_asm(self) -> None:
        ir = """
define internal i32 @va_1(i32 %x, ...) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @va_2(i32 %x, ...) #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @mt_target(i32 %x) #0 {
  ret i32 %x
}

define internal i32 @mt_1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %r = musttail call i32 @mt_target(i32 %c)
  ret i32 %r
}

define internal i32 @mt_2(i32 %x) #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %r = musttail call i32 @mt_target(i32 %c)
  ret i32 %r
}

define internal i32 @asm_1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = call i32 asm "", "=r,0"(i32 %b)
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @asm_2(i32 %x) #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = call i32 asm "", "=r,0"(i32 %b)
  %d = add i32 %c, 7
  ret i32 %d
}

define i32 @main() #0 {
  %a = call i32 (i32, ...) @va_1(i32 1)
  %b = call i32 (i32, ...) @va_2(i32 1)
  %c = call i32 @mt_1(i32 1)
  %d = call i32 @mt_2(i32 1)
  %e = call i32 @asm_1(i32 1)
  %f = call i32 @asm_2(i32 1)
  ret i32 0
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"])
        self.assertNotIn("@_pgso.merged.", out_ir)

    def test_skips_external_weak_linkonce_and_comdat(self) -> None:
        ir = """
$c1 = comdat any
$c2 = comdat any

define i32 @ext_1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define i32 @ext_2(i32 %x) #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define weak_odr i32 @weak_1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define linkonce_odr i32 @link_1(i32 %x) #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @comdat_1(i32 %x) #0 comdat($c1) {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @comdat_2(i32 %x) #0 comdat($c2) {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define i32 @main() #0 {
  %a = call i32 @ext_1(i32 1)
  %b = call i32 @ext_2(i32 1)
  %c = call i32 @weak_1(i32 1)
  %d = call i32 @link_1(i32 1)
  %e = call i32 @comdat_1(i32 1)
  %f = call i32 @comdat_2(i32 1)
  ret i32 0
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"])
        self.assertNotIn("@_pgso.merged.", out_ir)

    def test_distinct_panic_callees_and_messages_stay_distinct(self) -> None:
        ir = """
@msg_oob = private unnamed_addr constant [4 x i8] c"oob\\00"
@msg_ovf = private unnamed_addr constant [4 x i8] c"ovf\\00"

define internal i32 @panic_oob(ptr %msg) #0 {
  %c = load i8, ptr %msg, align 1
  %z = zext i8 %c to i32
  %r = add i32 %z, 1
  ret i32 %r
}

define internal i32 @panic_ovf(ptr %msg) #0 {
  %c = load i8, ptr %msg, align 1
  %z = zext i8 %c to i32
  %r = add i32 %z, 2
  ret i32 %r
}

define internal i32 @check_a(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 2
  %b1 = xor i32 %b, 0
  %b2 = or i32 %b1, 0
  %b3 = add i32 %b2, 0
  %b4 = xor i32 %b3, 0
  %b5 = or i32 %b4, 0
  %b6 = add i32 %b5, 0
  %b7 = xor i32 %b6, 0
  %b8 = or i32 %b7, 0
  %cond = icmp ugt i32 %b8, 10
  br i1 %cond, label %bad, label %ok
bad:
  %p = call i32 @panic_oob(ptr @msg_oob)
  ret i32 %p
ok:
  %r = add i32 %b8, 1
  ret i32 %r
}

define internal i32 @check_b(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 2
  %b1 = xor i32 %b, 0
  %b2 = or i32 %b1, 0
  %b3 = add i32 %b2, 0
  %b4 = xor i32 %b3, 0
  %b5 = or i32 %b4, 0
  %b6 = add i32 %b5, 0
  %b7 = xor i32 %b6, 0
  %b8 = or i32 %b7, 0
  %cond = icmp ugt i32 %b8, 10
  br i1 %cond, label %bad, label %ok
bad:
  %p = call i32 @panic_ovf(ptr @msg_ovf)
  ret i32 %p
ok:
  %r = add i32 %b8, 1
  ret i32 %r
}

define i32 @main() #0 {
  %r1 = call i32 @check_a(i32 20)
  %r2 = call i32 @check_b(i32 20)
  ; panic_oob('o'=111)+1 = 112; panic_ovf('o'=111)+2 = 113; diff = 1, and ok path check_a(1) = 5
  %ok = call i32 @check_a(i32 1)
  %d = sub i32 %r2, %r1
  %out = add i32 %ok, %d
  ret i32 %out
}

attributes #0 = { minsize nounwind }
"""
        summary, _, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(6, rc)
        self.assertGreaterEqual(summary["merged_groups"], 1)

    def test_returnaddress_respects_register_budget(self) -> None:
        ir = """
declare ptr @llvm.returnaddress(i32 immarg)

define internal i64 @ra_ok_1(i64 %x) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %a = add i64 %x, 40
  %b = mul i64 %a, 40
  %c = xor i64 %b, %i
  %d = add i64 %c, 1
  %e = add i64 %d, 2
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  %h = add i64 %g, 0
  %j = xor i64 %h, 0
  ret i64 %j
}

define internal i64 @ra_ok_2(i64 %x) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %a = add i64 %x, 80
  %b = mul i64 %a, 80
  %c = xor i64 %b, %i
  %d = add i64 %c, 1
  %e = add i64 %d, 2
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  %h = add i64 %g, 0
  %j = xor i64 %h, 0
  ret i64 %j
}

define internal i64 @ra_spill_1(i64 %p0, i64 %p1, i64 %p2, i64 %p3, i64 %p4, i64 %p5, i64 %p6, i64 %p7) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %p0, %p1
  %s1 = add i64 %p2, %p3
  %s2 = add i64 %p4, %p5
  %s3 = add i64 %p6, %p7
  %t0 = add i64 %s0, %s1
  %t1 = add i64 %s2, %s3
  %t2 = add i64 %t0, %t1
  %t3 = add i64 %t2, 40
  %t4 = xor i64 %t3, %i
  ret i64 %t4
}

define internal i64 @ra_spill_2(i64 %p0, i64 %p1, i64 %p2, i64 %p3, i64 %p4, i64 %p5, i64 %p6, i64 %p7) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %p0, %p1
  %s1 = add i64 %p2, %p3
  %s2 = add i64 %p4, %p5
  %s3 = add i64 %p6, %p7
  %t0 = add i64 %s0, %s1
  %t1 = add i64 %s2, %s3
  %t2 = add i64 %t0, %t1
  %t3 = add i64 %t2, 80
  %t4 = xor i64 %t3, %i
  ret i64 %t4
}

define i32 @main() #0 {
  %a = call i64 @ra_ok_1(i64 1)
  %b = call i64 @ra_ok_2(i64 1)
  %c = call i64 @ra_spill_1(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6, i64 7, i64 8)
  %d = call i64 @ra_spill_2(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6, i64 7, i64 8)
  ret i32 0
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(1, summary["merged_groups"])
        self.assertEqual(1, summary["skipped_returnaddress"])
        # ra_ok_1/ra_ok_2 became tail-call thunks; ra_spill_1/ra_spill_2 stayed untouched
        self.assertIn("tail call i64 @_pgso.merged.0(i64 %x, i64 40)", out_ir)
        self.assertIn("tail call i64 @_pgso.merged.0(i64 %x, i64 80)", out_ir)

    def test_hot_functions_untouched_and_hot_called_k0_preserves_hot_ir(self) -> None:
        ir = """
define internal i32 @hot_a(i32 %x) #1 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @hot_b(i32 %x) #1 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @cold_k0_a(i32 %x) #0 {
  %a = add i32 %x, 9
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @cold_k0_b(i32 %x) #0 {
  %a = add i32 %x, 9
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define i32 @hot_caller(i32 %x) #1 {
  %a = call i32 @hot_a(i32 %x)
  %b = call i32 @hot_b(i32 %x)
  %c = call i32 @cold_k0_a(i32 %x)
  %s = add i32 %a, %b
  %t = add i32 %s, %c
  ret i32 %t
}

define i32 @cold_caller(i32 %x) #0 {
  %c = call i32 @cold_k0_b(i32 %x)
  ret i32 %c
}

attributes #0 = { minsize nounwind }
attributes #1 = { nounwind }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        # hot_a and hot_b are untouched; hot_caller still calls @cold_k0_a directly (not RAUW'd)
        self.assertIn("call i32 @hot_a(i32 %x)", out_ir)
        self.assertIn("call i32 @hot_b(i32 %x)", out_ir)
        self.assertIn("call i32 @cold_k0_a(i32 %x)", out_ir)
        self.assertEqual(0, summary["k0_rauw_fns"])

    def test_deterministic_output_and_chained_k0_rauw(self) -> None:
        ir = """
define internal i32 @leaf_a(i32 %x) #0 {
  %a = add i32 %x, 5
  %b = mul i32 %a, 3
  %c = xor i32 %b, 7
  %d = add i32 %c, 11
  ret i32 %d
}

define internal i32 @leaf_b(i32 %x) #0 {
  %a = add i32 %x, 5
  %b = mul i32 %a, 3
  %c = xor i32 %b, 7
  %d = add i32 %c, 11
  ret i32 %d
}

define internal i32 @leaf_other(i32 %x) #0 {
  %a = add i32 %x, 99
  ret i32 %a
}

define internal i32 @wrap_1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 2
  %c = add i32 %b, 3
  %d = add i32 %c, 4
  %e = add i32 %d, 5
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  %r = call i32 @leaf_a(i32 %j)
  ret i32 %r
}

define internal i32 @wrap_2(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 2
  %c = add i32 %b, 3
  %d = add i32 %c, 4
  %e = add i32 %d, 5
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  %r = call i32 @leaf_other(i32 %j)
  ret i32 %r
}

define i32 @main() #0 {
  %a = call i32 @leaf_a(i32 1)
  %b = call i32 @leaf_b(i32 1)
  %c = call i32 @wrap_1(i32 2)
  %d = call i32 @wrap_2(i32 2)
  %s1 = add i32 %a, %b
  %s2 = add i32 %c, %d
  %tot = add i32 %s1, %s2
  ret i32 %tot
}

attributes #0 = { minsize nounwind }
"""
        from scripts.split_opt import ir_merge_similar

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir, root / "in.bc")
            out1 = root / "out1.bc"
            out2 = root / "out2.bc"
            s1 = ir_merge_similar.merge_similar_cold(LIBLLVM, in_bc, out1, min_insts=4)
            s2 = ir_merge_similar.merge_similar_cold(LIBLLVM, in_bc, out2, min_insts=4)
            for out_bc in (out1, out2):
                subprocess.run(
                    [str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"],
                    check=True,
                    capture_output=True,
                    text=True,
                )
            self.assertEqual(s1, s2)
            self.assertEqual(
                hashlib.sha256(out1.read_bytes()).hexdigest(),
                hashlib.sha256(out2.read_bytes()).hexdigest(),
            )
            self.assertEqual(2, s1["merged_groups"])
            self.assertEqual(2, s1["k0_rauw_fns"])

    def test_byval_inreg_and_conflicting_non_abi_attrs(self) -> None:
        ir = """
%box = type { i32, i32 }

define internal i32 @byval_1(ptr byval(%box) align 4 %p, i32 inreg %k) #0 {
  %a = load i32, ptr %p, align 4
  %b = add i32 %a, %k
  %c = add i32 %b, 5
  %d = mul i32 %c, 2
  %e = add i32 %d, 1
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @byval_2(ptr byval(%box) align 4 %p, i32 inreg %k) #0 {
  %a = load i32, ptr %p, align 4
  %b = add i32 %a, %k
  %c = add i32 %b, 9
  %d = mul i32 %c, 2
  %e = add i32 %d, 1
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @byval_no_inreg(ptr byval(%box) align 4 %p, i32 %k) #0 {
  %a = load i32, ptr %p, align 4
  %b = add i32 %a, %k
  %c = add i32 %b, 13
  %d = mul i32 %c, 2
  %e = add i32 %d, 1
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @range_a(i32 range(i32 0, 10) %x) #0 {
  %a = add i32 %x, 3
  %b = mul i32 %a, 2
  %c = xor i32 %b, 1
  %d = add i32 %c, 4
  %e = add i32 %d, 5
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @range_b(i32 %x) #0 {
  %a = add i32 %x, 7
  %b = mul i32 %a, 2
  %c = xor i32 %b, 1
  %d = add i32 %c, 4
  %e = add i32 %d, 5
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define i32 @main() #0 {
  %b = alloca %box, align 4
  store %box { i32 4, i32 0 }, ptr %b, align 4
  %r1 = call i32 @byval_1(ptr byval(%box) align 4 %b, i32 inreg 2)
  %r2 = call i32 @byval_2(ptr byval(%box) align 4 %b, i32 inreg 2)
  %r3 = call i32 @byval_no_inreg(ptr byval(%box) align 4 %b, i32 2)
  %r4 = call i32 @range_a(i32 5)
  %r5 = call i32 @range_b(i32 50)
  ; byval_1: ((4+2+5)*2)+1=23; byval_2: ((4+2+9)*2)+1=31; range_a(5): ((8*2)^1)+9=26; range_b(50): ((57*2)^1)+9=124
  %t1 = add i32 %r1, %r2
  %t2 = add i32 %r4, %r5
  %sum = sub i32 %t2, %t1
  ; 150 - 54 = 96
  ret i32 %sum
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(96, rc)
        self.assertEqual(2, summary["merged_groups"])
        # byval_no_inreg must NOT merge with byval_1/byval_2; range(...) must NOT leak onto merged fn!
        merged_defs = [ln for ln in out_ir.splitlines() if ln.startswith("define internal i32 @_pgso.merged.")]
        self.assertEqual(2, len(merged_defs))
        self.assertTrue(any("byval(%box)" in ln and "inreg" in ln for ln in merged_defs))
        self.assertFalse(any("range(" in ln for ln in merged_defs))

    def test_cli_entry_point_outputs_json_summary(self) -> None:
        from scripts.split_opt import ir_merge_similar

        ir = """
define internal i32 @f1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @f2(i32 %x) #0 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define i32 @main() #0 {
  %a = call i32 @f1(i32 1)
  %b = call i32 @f2(i32 1)
  %s = add i32 %a, %b
  ret i32 %s
}

attributes #0 = { minsize nounwind }
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir, root / "in.bc")
            out_bc = root / "out.bc"
            proc = subprocess.run(
                [
                    sys.executable,
                    str(pathlib.Path(ir_merge_similar.__file__).resolve()),
                    "--libllvm",
                    str(LIBLLVM),
                    str(in_bc),
                    str(out_bc),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertEqual("", proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertEqual("merge-similar-cold", payload["pass"])
            self.assertEqual(1, payload["merged_groups"])
            self.assertEqual(2, payload["merged_fns"])

    def test_switch_distinct_case_constants_never_merge_while_identical_cases_do(self) -> None:
        ir = """
define internal i32 @sw_a(i16 %v) #0 {
  switch i16 %v, label %bad [
    i16 0, label %zero
    i16 135, label %ok
  ]
zero:
  %z = call i32 @sink(i32 10)
  %z1 = add i32 %z, 1
  %z2 = xor i32 %z1, 0
  %z3 = or i32 %z2, 0
  %z4 = add i32 %z3, 0
  %z5 = xor i32 %z4, 0
  %z6 = or i32 %z5, 0
  %z7 = add i32 %z6, 0
  %z8 = xor i32 %z7, 0
  %z9 = or i32 %z8, 0
  ret i32 %z9
ok:
  ret i32 0
bad:
  %b = call i32 @sink(i32 11)
  ret i32 %b
}

define internal i32 @sw_b(i16 %v) #0 {
  switch i16 %v, label %bad [
    i16 0, label %zero
    i16 134, label %ok
  ]
zero:
  %z = call i32 @sink(i32 20)
  %z1 = add i32 %z, 1
  %z2 = xor i32 %z1, 0
  %z3 = or i32 %z2, 0
  %z4 = add i32 %z3, 0
  %z5 = xor i32 %z4, 0
  %z6 = or i32 %z5, 0
  %z7 = add i32 %z6, 0
  %z8 = xor i32 %z7, 0
  %z9 = or i32 %z8, 0
  ret i32 %z9
ok:
  ret i32 0
bad:
  %b = call i32 @sink(i32 21)
  ret i32 %b
}

define internal i32 @sw_c(i16 %v) #0 {
  switch i16 %v, label %bad [
    i16 0, label %zero
    i16 135, label %ok
  ]
zero:
  %z = call i32 @sink(i32 30)
  %z1 = add i32 %z, 1
  %z2 = xor i32 %z1, 0
  %z3 = or i32 %z2, 0
  %z4 = add i32 %z3, 0
  %z5 = xor i32 %z4, 0
  %z6 = or i32 %z5, 0
  %z7 = add i32 %z6, 0
  %z8 = xor i32 %z7, 0
  %z9 = or i32 %z8, 0
  ret i32 %z9
ok:
  ret i32 0
bad:
  %b = call i32 @sink(i32 31)
  ret i32 %b
}

define i32 @sink(i32 %x) #0 {
  ret i32 %x
}

define i32 @main() #0 {
  %a1 = call i32 @sw_a(i16 135)
  %a2 = call i32 @sw_a(i16 134)
  %b1 = call i32 @sw_b(i16 134)
  %b2 = call i32 @sw_b(i16 135)
  %c1 = call i32 @sw_c(i16 135)
  %s1 = add i32 %a1, %a2
  %s2 = add i32 %b1, %b2
  %s3 = add i32 %s1, %s2
  %tot = add i32 %s3, %c1
  ret i32 %tot
}

attributes #0 = { minsize nounwind }
"""
        summary, after_ll, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(32, rc)
        self.assertEqual(1, summary["merged_groups"])
        self.assertEqual(2, summary["merged_fns"])

    def test_strips_non_abi_callsite_attrs_and_tail_in_spliced_body(self) -> None:
        ir = """
define internal i64 @c1(ptr %p) #0 {
  %a = tail call i64 @callee(ptr nonnull align 8 %p, i64 range(i64 0, 100) 16)
  %b = add i64 %a, 1
  %c = xor i64 %b, 0
  %d = or i64 %c, 0
  %e = add i64 %d, 0
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  %h = add i64 %g, 0
  %i = xor i64 %h, 0
  %j = or i64 %i, 0
  ret i64 %j
}

define internal i64 @c2(ptr %p) #0 {
  %a = call i64 @callee(ptr nonnull align 1 %p, i64 200)
  %b = add i64 %a, 1
  %c = xor i64 %b, 0
  %d = or i64 %c, 0
  %e = add i64 %d, 0
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  %h = add i64 %g, 0
  %i = xor i64 %h, 0
  %j = or i64 %i, 0
  ret i64 %j
}

define i64 @callee(ptr %p, i64 %n) #0 {
  ret i64 %n
}

define i32 @main() #0 {
  %buf = alloca [16 x i8], align 1
  %p1 = getelementptr i8, ptr %buf, i64 1
  %r1 = call i64 @c1(ptr %buf)
  %r2 = call i64 @c2(ptr %p1)
  %s = add i64 %r1, %r2
  %t = trunc i64 %s to i32
  ret i32 %t
}

attributes #0 = { minsize nounwind }
"""
        summary, after_ll, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(1, summary["merged_groups"])
        m_idx = after_ll.index("define internal i64 @_pgso.merged.0(")
        m_end = after_ll.index("\n}\n", m_idx)
        merged_body = after_ll[m_idx:m_end]
        self.assertNotIn("align 8", merged_body)
        self.assertNotIn("range(", merged_body)
        self.assertNotIn("tail call", merged_body)

    def test_poison_flags_and_atomics_prevent_unsound_merge(self) -> None:
        ir = """
define internal i64 @or_disjoint(i64 %a, i64 %b) #0 {
  %x = or disjoint i64 %a, %b
  %x1 = add i64 %x, 1
  %x2 = add i64 %x1, 2
  %x3 = add i64 %x2, 3
  %x4 = add i64 %x3, 4
  %x5 = add i64 %x4, 5
  %x6 = add i64 %x5, 6
  %x7 = add i64 %x6, 7
  %x8 = add i64 %x7, 8
  %x9 = add i64 %x8, 9
  %x10 = add i64 %x9, 10
  ret i64 %x10
}

define internal i64 @or_plain(i64 %a, i64 %b) #0 {
  %x = or i64 %a, %b
  %x1 = add i64 %x, 1
  %x2 = add i64 %x1, 2
  %x3 = add i64 %x2, 3
  %x4 = add i64 %x3, 4
  %x5 = add i64 %x4, 5
  %x6 = add i64 %x5, 6
  %x7 = add i64 %x6, 7
  %x8 = add i64 %x7, 8
  %x9 = add i64 %x8, 9
  %x10 = add i64 %x9, 10
  ret i64 %x10
}

define internal i64 @zext_nneg(i32 %a) #0 {
  %x = zext nneg i32 %a to i64
  %x1 = add i64 %x, 1
  %x2 = add i64 %x1, 2
  %x3 = add i64 %x2, 3
  %x4 = add i64 %x3, 4
  %x5 = add i64 %x4, 5
  %x6 = add i64 %x5, 6
  %x7 = add i64 %x6, 7
  %x8 = add i64 %x7, 8
  %x9 = add i64 %x8, 9
  %x10 = add i64 %x9, 10
  ret i64 %x10
}

define internal i64 @zext_plain(i32 %a) #0 {
  %x = zext i32 %a to i64
  %x1 = add i64 %x, 1
  %x2 = add i64 %x1, 2
  %x3 = add i64 %x2, 3
  %x4 = add i64 %x3, 4
  %x5 = add i64 %x4, 5
  %x6 = add i64 %x5, 6
  %x7 = add i64 %x6, 7
  %x8 = add i64 %x7, 8
  %x9 = add i64 %x8, 9
  %x10 = add i64 %x9, 10
  ret i64 %x10
}

define internal i64 @atomic_add(ptr %p) #0 {
  %x = atomicrmw add ptr %p, i64 1 monotonic, align 8
  %x1 = add i64 %x, 1
  %x2 = add i64 %x1, 2
  %x3 = add i64 %x2, 3
  %x4 = add i64 %x3, 4
  %x5 = add i64 %x4, 5
  %x6 = add i64 %x5, 6
  %x7 = add i64 %x6, 7
  %x8 = add i64 %x7, 8
  %x9 = add i64 %x8, 9
  %x10 = add i64 %x9, 10
  ret i64 %x10
}

define internal i64 @atomic_sub(ptr %p) #0 {
  %x = atomicrmw sub ptr %p, i64 1 monotonic, align 8
  %x1 = add i64 %x, 1
  %x2 = add i64 %x1, 2
  %x3 = add i64 %x2, 3
  %x4 = add i64 %x3, 4
  %x5 = add i64 %x4, 5
  %x6 = add i64 %x5, 6
  %x7 = add i64 %x6, 7
  %x8 = add i64 %x7, 8
  %x9 = add i64 %x8, 9
  %x10 = add i64 %x9, 10
  ret i64 %x10
}

define i32 @main() #0 {
  %slot = alloca i64, align 8
  store i64 5, ptr %slot, align 8
  %r1 = call i64 @or_disjoint(i64 1, i64 2)
  %r2 = call i64 @or_plain(i64 3, i64 3)
  %r3 = call i64 @zext_nneg(i32 4)
  %r4 = call i64 @zext_plain(i32 -1)
  %r5 = call i64 @atomic_add(ptr %slot)
  %r6 = call i64 @atomic_sub(ptr %slot)
  %s1 = add i64 %r1, %r2
  %s2 = add i64 %r3, %r4
  %s3 = add i64 %r5, %r6
  %tot = add i64 %s1, %s2
  %tot2 = add i64 %tot, %s3
  %out = trunc i64 %tot2 to i32
  ret i32 %out
}

attributes #0 = { minsize nounwind }
"""
        summary, _, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"])
        self.assertEqual(0, summary["merged_fns"])

    def test_returnaddress_and_frameaddress_respect_x86_64_and_multi_reg_abi(self) -> None:
        ir = """
target triple = "x86_64-unknown-linux-gnu"

declare ptr @llvm.returnaddress(i32 immarg)
declare ptr @llvm.frameaddress.p0(i32 immarg)

define internal i64 @x86_ra_1(i64 %a, i64 %b, i64 %c, i64 %d, i64 %e, i64 %f) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %a, %b
  %s1 = add i64 %s0, %c
  %s2 = add i64 %s1, %d
  %s3 = add i64 %s2, %e
  %s4 = add i64 %s3, %f
  %s5 = add i64 %s4, 11
  %s6 = xor i64 %s5, %i
  %s7 = add i64 %s6, 1
  %s8 = xor i64 %s7, 0
  %s9 = or i64 %s8, 0
  %s10 = add i64 %s9, 0
  ret i64 %s10
}

define internal i64 @x86_ra_2(i64 %a, i64 %b, i64 %c, i64 %d, i64 %e, i64 %f) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %a, %b
  %s1 = add i64 %s0, %c
  %s2 = add i64 %s1, %d
  %s3 = add i64 %s2, %e
  %s4 = add i64 %s3, %f
  %s5 = add i64 %s4, 22
  %s6 = xor i64 %s5, %i
  %s7 = add i64 %s6, 1
  %s8 = xor i64 %s7, 0
  %s9 = or i64 %s8, 0
  %s10 = add i64 %s9, 0
  ret i64 %s10
}

define internal i64 @slice_ra_1({ ptr, i64 } %s1, { ptr, i64 } %s2, { ptr, i64 } %s3) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %l1 = extractvalue { ptr, i64 } %s1, 1
  %l2 = extractvalue { ptr, i64 } %s2, 1
  %l3 = extractvalue { ptr, i64 } %s3, 1
  %a = add i64 %l1, %l2
  %b = add i64 %a, %l3
  %c = add i64 %b, 17
  %d = xor i64 %c, %i
  %e = add i64 %d, 1
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  ret i64 %g
}

define internal i64 @slice_ra_2({ ptr, i64 } %s1, { ptr, i64 } %s2, { ptr, i64 } %s3) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %l1 = extractvalue { ptr, i64 } %s1, 1
  %l2 = extractvalue { ptr, i64 } %s2, 1
  %l3 = extractvalue { ptr, i64 } %s3, 1
  %a = add i64 %l1, %l2
  %b = add i64 %a, %l3
  %c = add i64 %b, 29
  %d = xor i64 %c, %i
  %e = add i64 %d, 1
  %f = xor i64 %e, 0
  %g = or i64 %f, 0
  ret i64 %g
}

define internal i64 @x86_fa_1(i64 %a, i64 %b, i64 %c, i64 %d, i64 %e, i64 %f) #0 {
  %fa = call ptr @llvm.frameaddress.p0(i32 0)
  %i = ptrtoint ptr %fa to i64
  %s0 = add i64 %a, %b
  %s1 = add i64 %s0, %c
  %s2 = add i64 %s1, %d
  %s3 = add i64 %s2, %e
  %s4 = add i64 %s3, %f
  %s5 = add i64 %s4, 33
  %s6 = xor i64 %s5, %i
  %s7 = add i64 %s6, 1
  %s8 = xor i64 %s7, 0
  %s9 = or i64 %s8, 0
  %s10 = add i64 %s9, 0
  ret i64 %s10
}

define internal i64 @x86_fa_2(i64 %a, i64 %b, i64 %c, i64 %d, i64 %e, i64 %f) #0 {
  %fa = call ptr @llvm.frameaddress.p0(i32 0)
  %i = ptrtoint ptr %fa to i64
  %s0 = add i64 %a, %b
  %s1 = add i64 %s0, %c
  %s2 = add i64 %s1, %d
  %s3 = add i64 %s2, %e
  %s4 = add i64 %s3, %f
  %s5 = add i64 %s4, 44
  %s6 = xor i64 %s5, %i
  %s7 = add i64 %s6, 1
  %s8 = xor i64 %s7, 0
  %s9 = or i64 %s8, 0
  %s10 = add i64 %s9, 0
  ret i64 %s10
}

define i32 @main() #0 {
  %r1 = call i64 @x86_ra_1(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6)
  %r2 = call i64 @x86_ra_2(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6)
  %r3 = call i64 @slice_ra_1({ ptr, i64 } zeroinitializer, { ptr, i64 } zeroinitializer, { ptr, i64 } zeroinitializer)
  %r4 = call i64 @slice_ra_2({ ptr, i64 } zeroinitializer, { ptr, i64 } zeroinitializer, { ptr, i64 } zeroinitializer)
  %r5 = call i64 @x86_fa_1(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6)
  %r6 = call i64 @x86_fa_2(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6)
  %s = add i64 %r1, %r2
  %s2 = add i64 %s, %r3
  %s3 = add i64 %s2, %r4
  %s4 = add i64 %s3, %r5
  %s5 = add i64 %s4, %r6
  %out = trunc i64 %s5 to i32
  ret i32 %out
}

attributes #0 = { minsize nounwind }
"""
        summary, _, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"])
        self.assertEqual(3, summary["skipped_returnaddress"])

    def test_returnaddress_skips_large_return_and_coldcc(self) -> None:
        ir = """
target triple = "x86_64-unknown-linux-gnu"

declare ptr @llvm.returnaddress(i32 immarg)

define internal { i64, i64, i64, i64 } @big_ret_ra_1(i64 %a) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %a, 11
  %s1 = xor i64 %s0, %i
  %s2 = add i64 %s1, 1
  %s3 = xor i64 %s2, 0
  %s4 = or i64 %s3, 0
  %s5 = add i64 %s4, 0
  %s6 = xor i64 %s5, 0
  %s7 = or i64 %s6, 0
  %r0 = insertvalue { i64, i64, i64, i64 } poison, i64 %s7, 0
  %r1 = insertvalue { i64, i64, i64, i64 } %r0, i64 %a, 1
  %r2 = insertvalue { i64, i64, i64, i64 } %r1, i64 1, 2
  %r3 = insertvalue { i64, i64, i64, i64 } %r2, i64 2, 3
  ret { i64, i64, i64, i64 } %r3
}

define internal { i64, i64, i64, i64 } @big_ret_ra_2(i64 %a) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %a, 22
  %s1 = xor i64 %s0, %i
  %s2 = add i64 %s1, 1
  %s3 = xor i64 %s2, 0
  %s4 = or i64 %s3, 0
  %s5 = add i64 %s4, 0
  %s6 = xor i64 %s5, 0
  %s7 = or i64 %s6, 0
  %r0 = insertvalue { i64, i64, i64, i64 } poison, i64 %s7, 0
  %r1 = insertvalue { i64, i64, i64, i64 } %r0, i64 %a, 1
  %r2 = insertvalue { i64, i64, i64, i64 } %r1, i64 1, 2
  %r3 = insertvalue { i64, i64, i64, i64 } %r2, i64 2, 3
  ret { i64, i64, i64, i64 } %r3
}

define internal coldcc i64 @coldcc_ra_1(i64 %a, i64 %b, i64 %c, i64 %d, i64 %e) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %a, %b
  %s1 = add i64 %s0, %c
  %s2 = add i64 %s1, %d
  %s3 = add i64 %s2, %e
  %s4 = add i64 %s3, 101
  %s5 = xor i64 %s4, %i
  %s6 = add i64 %s5, 1
  %s7 = xor i64 %s6, 0
  %s8 = or i64 %s7, 0
  %s9 = add i64 %s8, 0
  ret i64 %s9
}

define internal coldcc i64 @coldcc_ra_2(i64 %a, i64 %b, i64 %c, i64 %d, i64 %e) #0 {
  %ra = call ptr @llvm.returnaddress(i32 0)
  %i = ptrtoint ptr %ra to i64
  %s0 = add i64 %a, %b
  %s1 = add i64 %s0, %c
  %s2 = add i64 %s1, %d
  %s3 = add i64 %s2, %e
  %s4 = add i64 %s3, 202
  %s5 = xor i64 %s4, %i
  %s6 = add i64 %s5, 1
  %s7 = xor i64 %s6, 0
  %s8 = or i64 %s7, 0
  %s9 = add i64 %s8, 0
  ret i64 %s9
}

define i32 @main() #0 {
  %b1 = call { i64, i64, i64, i64 } @big_ret_ra_1(i64 1)
  %b2 = call { i64, i64, i64, i64 } @big_ret_ra_2(i64 2)
  %c1 = call coldcc i64 @coldcc_ra_1(i64 1, i64 2, i64 3, i64 4, i64 5)
  %c2 = call coldcc i64 @coldcc_ra_2(i64 1, i64 2, i64 3, i64 4, i64 5)
  %e1 = extractvalue { i64, i64, i64, i64 } %b1, 0
  %e2 = extractvalue { i64, i64, i64, i64 } %b2, 0
  %s0 = add i64 %e1, %e2
  %s1 = add i64 %s0, %c1
  %s2 = add i64 %s1, %c2
  %out = trunc i64 %s2 to i32
  ret i32 %out
}

attributes #0 = { minsize nounwind }
"""
        summary, _, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"])
        self.assertEqual(2, summary["skipped_returnaddress"])

    def test_deny_by_default_text_check_blocks_switch_even_without_field_fix_and_header_diffs(self) -> None:
        from scripts.split_opt import ir_merge_similar

        ir_switch = """
define internal i32 @sw_x(i16 %v) #0 {
  switch i16 %v, label %bad [
    i16 0, label %zero
    i16 135, label %ok
  ]
zero:
  %z = call i32 @sink(i32 10)
  %z1 = add i32 %z, 1
  %z2 = xor i32 %z1, 0
  %z3 = or i32 %z2, 0
  %z4 = add i32 %z3, 0
  %z5 = xor i32 %z4, 0
  %z6 = or i32 %z5, 0
  %z7 = add i32 %z6, 0
  %z8 = xor i32 %z7, 0
  %z9 = or i32 %z8, 0
  ret i32 %z9
ok:
  ret i32 0
bad:
  %b = call i32 @sink(i32 11)
  ret i32 %b
}

define internal i32 @sw_y(i16 %v) #0 {
  switch i16 %v, label %bad [
    i16 0, label %zero
    i16 134, label %ok
  ]
zero:
  %z = call i32 @sink(i32 20)
  %z1 = add i32 %z, 1
  %z2 = xor i32 %z1, 0
  %z3 = or i32 %z2, 0
  %z4 = add i32 %z3, 0
  %z5 = xor i32 %z4, 0
  %z6 = or i32 %z5, 0
  %z7 = add i32 %z6, 0
  %z8 = xor i32 %z7, 0
  %z9 = or i32 %z8, 0
  ret i32 %z9
ok:
  ret i32 0
bad:
  %b = call i32 @sink(i32 21)
  ret i32 %b
}

define i32 @sink(i32 %x) #0 {
  ret i32 %x
}

define i32 @main() #0 {
  %a = call i32 @sw_x(i16 135)
  %b = call i32 @sw_y(i16 134)
  %s = add i32 %a, %b
  ret i32 %s
}

attributes #0 = { minsize nounwind }
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir_switch, root / "in.bc")
            out_bc = root / "out.bc"
            # Disable the field-level switch-case hash check: the deny-by-default text verifier alone must block it.
            summary = ir_merge_similar.merge_similar_cold(
                LIBLLVM,
                in_bc,
                out_bc,
                min_insts=4,
                _include_switch_cases_in_hash=False,
            )
            self.assertEqual(0, summary["merged_groups"])
            self.assertGreaterEqual(summary["skipped_text_mismatch"], 1)

        ir_headers = """
define internal i32 @sec_a(i32 %x) #0 section ".text.custom_a" {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @sec_b(i32 %x) #0 section ".text.custom_b" {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @pref_a(i32 %x) #0 prefix i32 42 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @pref_b(i32 %x) #0 prefix i32 99 {
  %a = add i32 %x, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  %j = or i32 %i, 0
  ret i32 %j
}

define internal i32 @md_a(ptr %p) #0 {
  %v = load i32, ptr %p, align 4, !nontemporal !0
  %a = add i32 %v, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  ret i32 %i
}

define internal i32 @md_b(ptr %p) #0 {
  %v = load i32, ptr %p, align 4
  %a = add i32 %v, 2
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 9
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  %i = xor i32 %h, 0
  ret i32 %i
}

define i32 @main() #0 {
  %slot = alloca i32, align 4
  store i32 5, ptr %slot, align 4
  %r1 = call i32 @sec_a(i32 1)
  %r2 = call i32 @sec_b(i32 2)
  %r3 = call i32 @md_a(ptr %slot)
  %r4 = call i32 @md_b(ptr %slot)
  %r5 = call i32 @pref_a(i32 3)
  %r6 = call i32 @pref_b(i32 4)
  %s1 = add i32 %r1, %r2
  %s2 = add i32 %r3, %r4
  %s3 = add i32 %r5, %r6
  %tot = add i32 %s1, %s2
  %tot2 = add i32 %tot, %s3
  ret i32 %tot2
}

attributes #0 = { minsize nounwind }
!0 = !{i32 1}
"""
        summary2, _, _ = self._run_pass(ir_headers, min_insts=4)
        self.assertEqual(0, summary2["merged_groups"])
        self.assertGreaterEqual(summary2["skipped_text_mismatch"], 2)

    def test_backslash_and_high_byte_symbol_names_merge_cleanly(self) -> None:
        # Zig comptime slice parameters can produce symbol names with literal backslashes (\5C),
        # quotes (\22), and high bytes (\C3\A9, \FF). Both indexing and canonical text check must
        # handle them cleanly without choking or mis-merging.
        ir = """
@"g\\5C\\22\\C3\\A9_1" = internal constant [4 x i8] c"abcd"
@"g\\5C\\22\\FF_2" = internal constant [4 x i8] c"efgh"

define internal i32 @"zig.fn(\\5Cpath\\22\\C3\\A9\\FF)_a"(i32 %x) #0 {
"lbl\\5C\\FF_entry":
  %p = getelementptr inbounds i8, ptr @"g\\5C\\22\\C3\\A9_1", i64 1
  %b = load i8, ptr %p, align 1
  %bz = zext i8 %b to i32
  %s = add i32 %x, 10
  %u1 = add i32 %s, %bz
  %u2 = xor i32 %u1, 0
  %u3 = or i32 %u2, 0
  %u4 = add i32 %u3, 0
  %u5 = xor i32 %u4, 0
  %u6 = or i32 %u5, 0
  %u7 = add i32 %u6, 0
  %u8 = xor i32 %u7, 0
  %u9 = or i32 %u8, 0
  %u10 = add i32 %u9, 0
  ret i32 %u10
}

define internal i32 @"zig.fn(\\5Cpath\\22\\C3\\A9\\FF)_b"(i32 %x) #0 {
"lbl\\5C\\FF_other":
  %p = getelementptr inbounds i8, ptr @"g\\5C\\22\\FF_2", i64 1
  %b = load i8, ptr %p, align 1
  %bz = zext i8 %b to i32
  %s = add i32 %x, 20
  %u1 = add i32 %s, %bz
  %u2 = xor i32 %u1, 0
  %u3 = or i32 %u2, 0
  %u4 = add i32 %u3, 0
  %u5 = xor i32 %u4, 0
  %u6 = or i32 %u5, 0
  %u7 = add i32 %u6, 0
  %u8 = xor i32 %u7, 0
  %u9 = or i32 %u8, 0
  %u10 = add i32 %u9, 0
  ret i32 %u10
}

define i32 @main() #0 {
  %a = call i32 @"zig.fn(\\5Cpath\\22\\C3\\A9\\FF)_a"(i32 1)
  %b = call i32 @"zig.fn(\\5Cpath\\22\\C3\\A9\\FF)_b"(i32 2)
  %s = add i32 %a, %b
  %r = sub i32 %s, 200
  ret i32 %r
}

attributes #0 = { minsize nounwind }
"""
        summary, _, rc = self._run_lli(ir, min_insts=4)
        # a = 1 + 10 + 'b'(98) = 109; b = 2 + 20 + 'f'(102) = 124; 109 + 124 - 200 = 33
        self.assertEqual(33, rc)
        self.assertEqual(1, summary["merged_groups"])
        self.assertEqual(2, summary["merged_fns"])
        self.assertEqual(0, summary["skipped_text_mismatch"])

    def test_exclude_functions_skips_named_functions_via_api_and_cli(self) -> None:
        from scripts.split_opt import ir_merge_similar

        ir = """
define internal i32 @bench_hot_cold(i32 %x) #0 {
  %a = add i32 %x, 10
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = mul i32 %e, 13
  %g = xor i32 %f, 17
  %h = add i32 %g, 19
  %i = add i32 %h, 23
  %j = add i32 %i, 29
  %k = add i32 %j, 31
  %l = add i32 %k, 37
  ret i32 %l
}

define internal i32 @cold_a(i32 %x) #0 {
  %a = add i32 %x, 20
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = mul i32 %e, 13
  %g = xor i32 %f, 17
  %h = add i32 %g, 19
  %i = add i32 %h, 23
  %j = add i32 %i, 29
  %k = add i32 %j, 31
  %l = add i32 %k, 37
  ret i32 %l
}

define internal i32 @cold_b(i32 %x) #0 {
  %a = add i32 %x, 30
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = mul i32 %e, 13
  %g = xor i32 %f, 17
  %h = add i32 %g, 19
  %i = add i32 %h, 23
  %j = add i32 %i, 29
  %k = add i32 %j, 31
  %l = add i32 %k, 37
  ret i32 %l
}

define i32 @main() #0 {
  %r0 = call i32 @bench_hot_cold(i32 1)
  %r1 = call i32 @cold_a(i32 2)
  %r2 = call i32 @cold_b(i32 3)
  %s1 = add i32 %r0, %r1
  %s2 = add i32 %s1, %r2
  %m = urem i32 %s2, 251
  ret i32 %m
}

attributes #0 = { minsize nounwind }
"""
        with tempfile.TemporaryDirectory() as tmp:
            td = pathlib.Path(tmp)
            in_bc = _assemble(ir, td / "in.bc")
            base_rc = subprocess.run([str(LLVM_BIN / "lli"), str(in_bc)], check=False).returncode
            exclude_file = td / "exclude.txt"
            exclude_file.write_text("\nbench_hot_cold\n\n", encoding="utf-8")

            # CLI path: --exclude-functions
            out_cli = td / "out-cli.bc"
            proc = subprocess.run(
                [
                    sys.executable,
                    str(pathlib.Path(ir_merge_similar.__file__).resolve()),
                    "--libllvm",
                    str(LIBLLVM),
                    "--exclude-functions",
                    str(exclude_file),
                    "--min-insts",
                    "4",
                    str(in_bc),
                    str(out_cli),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            summary = json.loads(proc.stdout)
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(out_cli), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            out_rc = subprocess.run([str(LLVM_BIN / "lli"), str(out_cli)], check=False).returncode
            self.assertEqual(base_rc, out_rc)
            self.assertEqual(1, summary["skipped_excluded"])
            self.assertEqual(1, summary["merged_groups"])
            self.assertEqual(2, summary["merged_fns"])

            out_ir = _disassemble(out_cli)
            # @bench_hot_cold must retain its original body and NOT call @_pgso.merged.*
            m = re.search(r"define internal i32 @bench_hot_cold\b.*?^\}", out_ir, re.M | re.S)
            self.assertIsNotNone(m)
            assert m is not None
            self.assertNotIn("_pgso.merged.", m.group(0))
            self.assertIn("add i32 %x, 10", m.group(0))

    def test_exclude_functions_matches_raw_high_byte_symbol_names(self) -> None:
        from scripts.split_opt import ir_merge_similar

        ir = """
define internal i32 @"hi\\FFexcl"(i32 %x) #0 {
  %a = add i32 %x, 10
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = mul i32 %e, 13
  %g = xor i32 %f, 17
  %h = add i32 %g, 19
  %i = add i32 %h, 23
  %j = add i32 %i, 29
  %k = add i32 %j, 31
  %l = add i32 %k, 37
  ret i32 %l
}

define internal i32 @"hi\\FFkeep_a"(i32 %x) #0 {
  %a = add i32 %x, 20
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = mul i32 %e, 13
  %g = xor i32 %f, 17
  %h = add i32 %g, 19
  %i = add i32 %h, 23
  %j = add i32 %i, 29
  %k = add i32 %j, 31
  %l = add i32 %k, 37
  ret i32 %l
}

define internal i32 @"hi\\FFkeep_b"(i32 %x) #0 {
  %a = add i32 %x, 30
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = mul i32 %e, 13
  %g = xor i32 %f, 17
  %h = add i32 %g, 19
  %i = add i32 %h, 23
  %j = add i32 %i, 29
  %k = add i32 %j, 31
  %l = add i32 %k, 37
  ret i32 %l
}

define i32 @main() #0 {
  %r0 = call i32 @"hi\\FFexcl"(i32 1)
  %r1 = call i32 @"hi\\FFkeep_a"(i32 2)
  %r2 = call i32 @"hi\\FFkeep_b"(i32 3)
  %s1 = add i32 %r0, %r1
  %s2 = add i32 %s1, %r2
  %m = urem i32 %s2, 251
  ret i32 %m
}

attributes #0 = { minsize nounwind }
"""
        with tempfile.TemporaryDirectory() as tmp:
            td = pathlib.Path(tmp)
            in_bc = _assemble(ir, td / "in.bc")
            base_rc = subprocess.run([str(LLVM_BIN / "lli"), str(in_bc)], check=False).returncode
            exclude_file = td / "exclude.txt"
            exclude_file.write_bytes(b"hi\xffexcl\n")
            out_bc = td / "out.bc"
            proc = subprocess.run(
                [
                    sys.executable,
                    str(pathlib.Path(ir_merge_similar.__file__).resolve()),
                    "--libllvm",
                    str(LIBLLVM),
                    "--exclude-functions",
                    str(exclude_file),
                    "--min-insts",
                    "4",
                    str(in_bc),
                    str(out_bc),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            summary = json.loads(proc.stdout)
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            out_rc = subprocess.run([str(LLVM_BIN / "lli"), str(out_bc)], check=False).returncode
            self.assertEqual(base_rc, out_rc)
            self.assertEqual(1, summary["skipped_excluded"])
            self.assertEqual(1, summary["merged_groups"])
            self.assertEqual(2, summary["merged_fns"])
            out_ir = _disassemble(out_bc)
            m = re.search(r'define internal i32 @"hi\\FFexcl"\(.*?^\}', out_ir, re.M | re.S)
            self.assertIsNotNone(m)
            assert m is not None
            self.assertNotIn("_pgso.merged.", m.group(0))

    def test_returnaddress_slice_return_lowers_to_tail_branch_on_all_targets(self) -> None:
        from scripts.split_opt import ir_merge_similar

        llc = LLVM_BIN / "llc"
        if not llc.is_file():
            self.skipTest("llc not installed")

        targets = [
            # (triple, k_ok_extra, k_over_extra, tail_mnemonic, forbidden_tokens)
            ("aarch64-unknown-linux-musl", 4, 5, "b", ("bl\t", "bl ", "blr", "x30", "lr", "sp,")),
            ("aarch64-apple-darwin", 4, 5, "b", ("bl\t", "bl ", "blr", "x30", "lr", "sp,")),
            ("x86_64-unknown-linux-musl", 2, 3, "jmp", ("callq", "call\t", "call ", "pushq\t%", "pushq %", "%rsp")),
        ]
        for triple, k_ok, k_over, tail_op, forbidden in targets:
            with self.subTest(triple=triple):
                def _make_slice_body(consts: list[int]) -> str:
                    lines = [
                        "  %ra = call ptr @llvm.returnaddress(i32 0)",
                        "  %ri = ptrtoint ptr %ra to i64",
                        "  %s0 = add i64 %p2, %p3",
                        "  %acc0 = xor i64 %s0, %ri",
                    ]
                    prev = "%acc0"
                    for ci, cv in enumerate(consts):
                        nxt = f"%c{ci}"
                        lines.append(f"  {nxt} = add i64 {prev}, {cv}")
                        prev = nxt
                    for pad in range(20):
                        nxt = f"%pad{pad}"
                        lines.append(f"  {nxt} = xor i64 {prev}, 0")
                        prev = nxt
                    lines.append("  %r0 = insertvalue { ptr, i64 } poison, ptr %p0, 0")
                    lines.append(f"  %r1 = insertvalue {{ ptr, i64 }} %r0, i64 {prev}, 1")
                    lines.append("  ret { ptr, i64 } %r1")
                    return "\n".join(lines)

                ok_consts_1 = [100 + i for i in range(k_ok)]
                ok_consts_2 = [200 + i for i in range(k_ok)]
                over_consts_1 = [300 + i for i in range(k_over)]
                over_consts_2 = [400 + i for i in range(k_over)]

                ir = f"""
target triple = "{triple}"

declare ptr @llvm.returnaddress(i32 immarg)

define internal fastcc {{ ptr, i64 }} @slice_ok_1(ptr %p0, ptr %p1, i64 %p2, i64 %p3) #0 {{
{_make_slice_body(ok_consts_1)}
}}

define internal fastcc {{ ptr, i64 }} @slice_ok_2(ptr %p0, ptr %p1, i64 %p2, i64 %p3) #0 {{
{_make_slice_body(ok_consts_2)}
}}

define internal fastcc {{ ptr, i64 }} @slice_over_1(ptr %p0, ptr %p1, i64 %p2, i64 %p3) #0 {{
{_make_slice_body(over_consts_1)}
}}

define internal fastcc {{ ptr, i64 }} @slice_over_2(ptr %p0, ptr %p1, i64 %p2, i64 %p3) #0 {{
{_make_slice_body(over_consts_2)}
}}

define internal fastcc {{ ptr, i64, i64 }} @tri_ret_1(ptr %p0, i64 %p1) #0 {{
  %ra = call ptr @llvm.returnaddress(i32 0)
  %ri = ptrtoint ptr %ra to i64
  %a = add i64 %p1, 11
  %b = xor i64 %a, %ri
  %c = add i64 %b, 1
  %d = xor i64 %c, 0
  %e = or i64 %d, 0
  %f = add i64 %e, 0
  %g = xor i64 %f, 0
  %r0 = insertvalue {{ ptr, i64, i64 }} poison, ptr %p0, 0
  %r1 = insertvalue {{ ptr, i64, i64 }} %r0, i64 %g, 1
  %r2 = insertvalue {{ ptr, i64, i64 }} %r1, i64 %p1, 2
  ret {{ ptr, i64, i64 }} %r2
}}

define internal fastcc {{ ptr, i64, i64 }} @tri_ret_2(ptr %p0, i64 %p1) #0 {{
  %ra = call ptr @llvm.returnaddress(i32 0)
  %ri = ptrtoint ptr %ra to i64
  %a = add i64 %p1, 22
  %b = xor i64 %a, %ri
  %c = add i64 %b, 1
  %d = xor i64 %c, 0
  %e = or i64 %d, 0
  %f = add i64 %e, 0
  %g = xor i64 %f, 0
  %r0 = insertvalue {{ ptr, i64, i64 }} poison, ptr %p0, 0
  %r1 = insertvalue {{ ptr, i64, i64 }} %r0, i64 %g, 1
  %r2 = insertvalue {{ ptr, i64, i64 }} %r1, i64 %p1, 2
  ret {{ ptr, i64, i64 }} %r2
}}

define internal fastcc <{{ ptr, i64 }}> @packed_ret_1(ptr %p0, i64 %p1) #0 {{
  %ra = call ptr @llvm.returnaddress(i32 0)
  %ri = ptrtoint ptr %ra to i64
  %a = add i64 %p1, 31
  %b = xor i64 %a, %ri
  %c = add i64 %b, 1
  %d = xor i64 %c, 0
  %e = or i64 %d, 0
  %f = add i64 %e, 0
  %g = xor i64 %f, 0
  %r0 = insertvalue <{{ ptr, i64 }}> poison, ptr %p0, 0
  %r1 = insertvalue <{{ ptr, i64 }}> %r0, i64 %g, 1
  ret <{{ ptr, i64 }}> %r1
}}

define internal fastcc <{{ ptr, i64 }}> @packed_ret_2(ptr %p0, i64 %p1) #0 {{
  %ra = call ptr @llvm.returnaddress(i32 0)
  %ri = ptrtoint ptr %ra to i64
  %a = add i64 %p1, 41
  %b = xor i64 %a, %ri
  %c = add i64 %b, 1
  %d = xor i64 %c, 0
  %e = or i64 %d, 0
  %f = add i64 %e, 0
  %g = xor i64 %f, 0
  %r0 = insertvalue <{{ ptr, i64 }}> poison, ptr %p0, 0
  %r1 = insertvalue <{{ ptr, i64 }}> %r0, i64 %g, 1
  ret <{{ ptr, i64 }}> %r1
}}

define i32 @main(ptr %p) #0 {{
  %s1 = call fastcc {{ ptr, i64 }} @slice_ok_1(ptr %p, ptr %p, i64 1, i64 2)
  %s2 = call fastcc {{ ptr, i64 }} @slice_ok_2(ptr %p, ptr %p, i64 1, i64 2)
  %s3 = call fastcc {{ ptr, i64 }} @slice_over_1(ptr %p, ptr %p, i64 1, i64 2)
  %s4 = call fastcc {{ ptr, i64 }} @slice_over_2(ptr %p, ptr %p, i64 1, i64 2)
  %t1 = call fastcc {{ ptr, i64, i64 }} @tri_ret_1(ptr %p, i64 1)
  %t2 = call fastcc {{ ptr, i64, i64 }} @tri_ret_2(ptr %p, i64 2)
  %pk1 = call fastcc <{{ ptr, i64 }}> @packed_ret_1(ptr %p, i64 1)
  %pk2 = call fastcc <{{ ptr, i64 }}> @packed_ret_2(ptr %p, i64 2)
  %e1 = extractvalue {{ ptr, i64 }} %s1, 1
  %e2 = extractvalue {{ ptr, i64 }} %s2, 1
  %e3 = extractvalue {{ ptr, i64 }} %s3, 1
  %e4 = extractvalue {{ ptr, i64 }} %s4, 1
  %e5 = extractvalue {{ ptr, i64, i64 }} %t1, 1
  %e6 = extractvalue {{ ptr, i64, i64 }} %t2, 1
  %e7 = extractvalue <{{ ptr, i64 }}> %pk1, 1
  %e8 = extractvalue <{{ ptr, i64 }}> %pk2, 1
  %u0 = add i64 %e1, %e2
  %u1 = add i64 %e3, %e4
  %u2 = add i64 %e5, %e6
  %u3 = add i64 %e7, %e8
  %u4 = add i64 %u0, %u1
  %u5 = add i64 %u2, %u3
  %u6 = add i64 %u4, %u5
  %rc = trunc i64 %u6 to i32
  ret i32 %rc
}}

attributes #0 = {{ minsize nounwind }}
"""
                with tempfile.TemporaryDirectory() as tmp:
                    root = pathlib.Path(tmp)
                    in_bc = _assemble(ir, root / "in.bc")
                    out_bc = root / "out.bc"
                    summary = ir_merge_similar.merge_similar_cold(LIBLLVM, in_bc, out_bc)
                    self.assertEqual(1, summary["merged_groups"], summary)
                    self.assertEqual(2, summary["merged_fns"], summary)
                    self.assertEqual(3, summary["skipped_returnaddress"], summary)
                    subprocess.run(
                        [str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"],
                        check=True,
                    )
                    asm = subprocess.run(
                        [str(llc), "-filetype=asm", "-O=2", f"-mtriple={triple}", str(out_bc), "-o", "-"],
                        check=True,
                        capture_output=True,
                        text=True,
                    ).stdout
                    for fn_sym in ("slice_ok_1", "slice_ok_2"):
                        m = re.search(
                            rf"(?m)^_?{fn_sym}:.*?(?=^\s*\.(?:size|cfi_endproc|p2align|globl|section|subsections_via_symbols)|\n_?[A-Za-z_][A-Za-z0-9_.]*:|\Z)",
                            asm,
                            re.S,
                        )
                        self.assertIsNotNone(m, f"missing {fn_sym} in asm for {triple}")
                        assert m is not None
                        insns = [
                            ln.strip()
                            for ln in m.group(0).splitlines()[1:]
                            if ln.strip()
                            and not ln.strip().startswith((".", ";", "//", "#"))
                            and not ln.strip().endswith(":")
                        ]
                        self.assertTrue(insns, f"empty asm for {fn_sym} on {triple}")
                        last = insns[-1]
                        self.assertTrue(
                            last.startswith(tail_op + "\t") or last.startswith(tail_op + " "),
                            f"{triple} {fn_sym} last insn is not {tail_op}: {insns}",
                        )
                        for insn in insns:
                            for bad in forbidden:
                                self.assertNotIn(bad, insn, f"{triple} {fn_sym} touches {bad}: {insns}")

    def test_v3b_higher_k_cap_min_insts_profitability_and_k0_addr_taken_retaddr(self) -> None:
        from scripts.split_opt import ir_merge_similar

        def _k10_body(base: int) -> str:
            lines = ["  %a0 = add i64 %x, " + str(base)]
            for i in range(1, 10):
                lines.append(f"  %a{i} = add i64 %a{i - 1}, {base + i}")
            prev = "%a9"
            for p in range(30):
                lines.append(f"  %p{p} = xor i64 {prev}, 0")
                prev = f"%p{p}"
            lines.append(f"  ret i64 {prev}")
            return "\n".join(lines)

        small_fns = []
        small_calls = []
        for idx in range(10):
            small_fns.append(
                f"define internal i32 @small_{idx}(i32 %x) #0 {{\n"
                f"  %a = add i32 %x, {idx + 1}\n"
                f"  %b = mul i32 %a, 3\n"
                f"  %c = xor i32 %b, 5\n"
                f"  ret i32 %c\n"
                f"}}"
            )
            small_calls.append(f"  %sc{idx} = call i32 @small_{idx}(i32 7)")

        ir = f"""
target triple = "aarch64-unknown-linux-musl"

declare ptr @llvm.returnaddress(i32 immarg)

@ra_at_tbl = internal constant [2 x ptr] [ptr @ra_at_k0_1, ptr @ra_at_k0_2]

define internal i64 @k10_a(i64 %x) #0 {{
{_k10_body(10)}
}}

define internal i64 @k10_b(i64 %x) #0 {{
{_k10_body(100)}
}}

{chr(10).join(small_fns)}

define internal i32 @tiny3_a(i32 %x) #0 {{
  %a = add i32 %x, 9
  %b = xor i32 %a, 3
  ret i32 %b
}}

define internal i32 @tiny3_b(i32 %x) #0 {{
  %a = add i32 %x, 9
  %b = xor i32 %a, 3
  ret i32 %b
}}

define internal i64 @ra_at_k0_1(i64 %p0, i64 %p1, i64 %p2, i64 %p3, i64 %p4, i64 %p5, i64 %p6, i64 %p7, i64 %p8) #0 {{
  %ra = call ptr @llvm.returnaddress(i32 0)
  %ri = ptrtoint ptr %ra to i64
  %s0 = add i64 %p0, %p1
  %s1 = add i64 %s0, %p8
  %s2 = xor i64 %s1, %ri
  ret i64 %s2
}}

define internal i64 @ra_at_k0_2(i64 %p0, i64 %p1, i64 %p2, i64 %p3, i64 %p4, i64 %p5, i64 %p6, i64 %p7, i64 %p8) #0 {{
  %ra = call ptr @llvm.returnaddress(i32 0)
  %ri = ptrtoint ptr %ra to i64
  %s0 = add i64 %p0, %p1
  %s1 = add i64 %s0, %p8
  %s2 = xor i64 %s1, %ri
  ret i64 %s2
}}

define i32 @main() #0 {{
  %k1 = call i64 @k10_a(i64 1)
  %k2 = call i64 @k10_b(i64 1)
{chr(10).join(small_calls)}
  %t1 = call i32 @tiny3_a(i32 2)
  %t2 = call i32 @tiny3_b(i32 2)
  %fp = load ptr, ptr @ra_at_tbl, align 8
  %rv = call i64 %fp(i64 1, i64 2, i64 3, i64 4, i64 5, i64 6, i64 7, i64 8, i64 9)
  %sum = add i64 %k1, %k2
  %sum2 = add i64 %sum, %rv
  %s32 = trunc i64 %sum2 to i32
  %out = add i32 %s32, %t1
  %out2 = add i32 %out, %t2
  %out3 = add i32 %out2, %sc0
  ret i32 %out3
}}

attributes #0 = {{ minsize nounwind }}
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir, root / "in.bc")
            out_bc = root / "out.bc"
            summary = ir_merge_similar.merge_similar_cold(LIBLLVM, in_bc, out_bc)
            self.assertEqual(32, summary["max_k"])
            self.assertEqual(3, summary["merged_groups"], summary)
            self.assertEqual(14, summary["merged_fns"], summary)
            self.assertEqual(1, summary["skipped_returnaddress"], summary)
            subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"], check=True)

    def test_runtime_vtable_callback_and_pointer_identity_under_icf_safe(self) -> None:
        from scripts.split_opt import ir_merge_similar

        llc = LLVM_BIN / "llc"
        clang = LLVM_BIN / "clang"
        if not (llc.is_file() and clang.is_file()):
            self.skipTest("llc or clang not installed")

        ir = """
@vtable = internal global [4 x ptr] [ptr @vtab_a, ptr @vtab_b, ptr @cb_k0_a, ptr @cb_k0_b]

define internal i32 @vtab_a(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 10
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = xor i32 %e, 2
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  ret i32 %h
}

define internal i32 @vtab_b(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 20
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = add i32 %d, 11
  %f = xor i32 %e, 2
  %g = or i32 %f, 0
  %h = add i32 %g, 0
  ret i32 %h
}

define internal i32 @cb_k0_a(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 5
  %b = mul i32 %a, 7
  %c = sub i32 %b, 3
  %d = add i32 %c, 13
  %e = add i32 %d, 17
  %f = xor i32 %e, 1
  ret i32 %f
}

define internal i32 @cb_k0_b(i32 %x) unnamed_addr #0 {
  %a = add i32 %x, 5
  %b = mul i32 %a, 7
  %c = sub i32 %b, 3
  %d = add i32 %c, 13
  %e = add i32 %d, 17
  %f = xor i32 %e, 1
  ret i32 %f
}

define i32 @main() #0 {
  %p0 = load volatile ptr, ptr @vtable, align 8
  %g1 = getelementptr inbounds ptr, ptr @vtable, i64 1
  %p1 = load volatile ptr, ptr %g1, align 8
  %g2 = getelementptr inbounds ptr, ptr @vtable, i64 2
  %p2 = load volatile ptr, ptr %g2, align 8
  %g3 = getelementptr inbounds ptr, ptr @vtable, i64 3
  %p3 = load volatile ptr, ptr %g3, align 8

  %r0 = call i32 %p0(i32 4)
  %r1 = call i32 %p1(i32 4)
  %r2 = call i32 %p2(i32 4)
  %r3 = call i32 %p3(i32 4)

  ; vtab_a(4): ((14*3)^5)+7+11 = 65, 65^2 = 67
  ; vtab_b(4): ((24*3)^5)+7+11 = 95, 95^2 = 93
  ; cb_k0(4):  ((9*7)^3)+13+17 = 90, 90^1 = 91
  %ok_r0 = icmp eq i32 %r0, 67
  %ok_r1 = icmp eq i32 %r1, 93
  %ok_r2 = icmp eq i32 %r2, 91
  %ok_r3 = icmp eq i32 %r3, 91
  %neq_v = icmp ne ptr %p0, %p1
  %neq_c = icmp ne ptr %p2, %p3

  %m0 = and i1 %ok_r0, %ok_r1
  %m1 = and i1 %ok_r2, %ok_r3
  %m2 = and i1 %neq_v, %neq_c
  %m3 = and i1 %m0, %m1
  %all_ok = and i1 %m3, %m2
  %rc = select i1 %all_ok, i32 0, i32 1
  ret i32 %rc
}

attributes #0 = { minsize nounwind }
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir, root / "in.bc")
            out_bc = root / "out.bc"
            summary = ir_merge_similar.merge_similar_cold(LIBLLVM, in_bc, out_bc)
            self.assertEqual(2, summary["merged_groups"], summary)
            self.assertEqual(4, summary["merged_fns"], summary)
            self.assertEqual(4, summary["merged_addr_taken_fns"], summary)
            subprocess.run([str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"], check=True)

            obj = root / "prog.o"
            llc_cmd = [str(llc), "-filetype=obj", "-O=2", str(out_bc), "-o", str(obj)]
            if sys.platform != "darwin":
                llc_cmd.extend(["-function-sections", "-data-sections", "--addrsig"])
            subprocess.run(llc_cmd, check=True)

            exe = root / "prog"
            link_cmd = [str(clang), str(obj), "-o", str(exe)]
            if sys.platform == "darwin":
                link_cmd.append("-Wl,-deduplicate")
            else:
                link_cmd.extend(["-fuse-ld=lld", "-Wl,--icf=safe"])
            subprocess.run(link_cmd, check=True)

            run = subprocess.run([str(exe)], check=False)
            self.assertEqual(0, run.returncode)

    def test_preserves_matched_nobuiltin_and_non_ignorable_callsite_attrs(self) -> None:
        # `cold-memops` marks lowered memcpy/memset/memmove calls `nobuiltin`.
        # Matched non-ignorable callsite function-level attributes must stay on
        # spliced calls while differing ignorable hints/assumptions are stripped.
        ir = """
declare ptr @memcpy(ptr, ptr, i64)

define internal void @g1(ptr %d, ptr %s) #0 {
  %a = call ptr @memcpy(ptr %d, ptr %s, i64 64) #1
  %b = call ptr @memcpy(ptr %a, ptr %s, i64 128) #1
  %c = call ptr @memcpy(ptr %b, ptr %s, i64 64) #1
  %e = call ptr @memcpy(ptr %c, ptr %s, i64 64) #1
  %f = call ptr @memcpy(ptr %e, ptr %s, i64 64) #1
  %h = call ptr @memcpy(ptr %f, ptr %s, i64 64) #1
  %i = call ptr @memcpy(ptr %h, ptr %s, i64 64) #1
  ret void
}

define internal void @g2(ptr %d, ptr %s) #0 {
  %a = call ptr @memcpy(ptr %d, ptr %s, i64 64) #2
  %b = call ptr @memcpy(ptr %a, ptr %s, i64 256) #2
  %c = call ptr @memcpy(ptr %b, ptr %s, i64 64) #2
  %e = call ptr @memcpy(ptr %c, ptr %s, i64 64) #2
  %f = call ptr @memcpy(ptr %e, ptr %s, i64 64) #2
  %h = call ptr @memcpy(ptr %f, ptr %s, i64 64) #2
  %i = call ptr @memcpy(ptr %h, ptr %s, i64 64) #2
  ret void
}

define internal void @g3_no_nobuiltin(ptr %d, ptr %s) #0 {
  %a = call ptr @memcpy(ptr %d, ptr %s, i64 64) #3
  %b = call ptr @memcpy(ptr %a, ptr %s, i64 512) #3
  %c = call ptr @memcpy(ptr %b, ptr %s, i64 64) #3
  %e = call ptr @memcpy(ptr %c, ptr %s, i64 64) #3
  %f = call ptr @memcpy(ptr %e, ptr %s, i64 64) #3
  %h = call ptr @memcpy(ptr %f, ptr %s, i64 64) #3
  %i = call ptr @memcpy(ptr %h, ptr %s, i64 64) #3
  ret void
}

attributes #0 = { minsize nounwind }
attributes #1 = { nobuiltin convergent nounwind cold memory(argmem: readwrite) "no-builtin-memcpy" }
attributes #2 = { nobuiltin convergent "no-builtin-memcpy" }
attributes #3 = { convergent "no-builtin-memcpy" }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=3)
        self.assertEqual(1, summary["merged_groups"], summary)
        self.assertEqual(2, summary["merged_fns"], summary)

        attr_groups = {
            m.group(1): m.group(2).strip()
            for m in re.finditer(r"^attributes #(\d+) = \{([^}]*)\}", out_ir, re.M)
        }
        m_merged = re.search(r"define internal void @_pgso\.merged\.0\(.*?^\}", out_ir, re.M | re.S)
        self.assertIsNotNone(m_merged)
        assert m_merged is not None
        memcpy_calls = re.findall(r"call ptr @memcpy\([^)]*\)[^\n]*", m_merged.group(0))
        self.assertEqual(7, len(memcpy_calls))
        for call_line in memcpy_calls:
            m_attr = re.search(r"#(\d+)\s*$", call_line)
            self.assertIsNotNone(m_attr, call_line)
            assert m_attr is not None
            group_text = attr_groups[m_attr.group(1)]
            self.assertIn("nobuiltin", group_text)
            self.assertIn("convergent", group_text)
            self.assertIn('"no-builtin-memcpy"', group_text)
            self.assertNotIn("nounwind", group_text)
            self.assertNotIn("cold", group_text)
            self.assertNotIn("memory(", group_text)

        m_g3 = re.search(r"define internal void @g3_no_nobuiltin\(.*?^\}", out_ir, re.M | re.S)
        self.assertIsNotNone(m_g3)
        assert m_g3 is not None
        self.assertNotIn("_pgso.merged.", m_g3.group(0))

    def test_mask_operand_value_handles_keyword_globals_opcodes_and_const_exprs(self) -> None:
        from scripts.split_opt import ir_merge_similar

        cases = [
            ('ptr @"foo.add"', "ptr $M0"),
            ('ptr @"bar.add"', "ptr $M0"),
            ("ptr @foo.or", "ptr $M0"),
            ('ptr @"core.foo(u8)"', "ptr $M0"),
            ("add nsw i32 5", "add nsw i32 $M0"),
            ("add nuw i32 7", "add nuw i32 $M0"),
            ("add nsw i64 ptrtoint (ptr @g to i64)", "add nsw i64 $M0"),
            ("add nsw i64 add (i64 ptrtoint (ptr @g to i64), i64 1)", "add nsw i64 $M0"),
            ('ptr getelementptr inbounds nuw (i8, ptr @"core.add(u8)", i64 8)', "ptr $M0"),
            ("ptr getelementptr inbounds inrange(-4, 16) (i8, ptr @g, i64 4)", "ptr $M0"),
            ("ptr addrspace(1) @g", "ptr addrspace(1) $M0"),
            ("5", "$M0"),
            ("i32 %12", None),
            ("ptr addrspace(1)", None),
        ]
        for op_text, expected in cases:
            with self.subTest(op_text=op_text):
                self.assertEqual(expected, ir_merge_similar._mask_operand_value(op_text, "$M0"))

        ir = """
@"foo.add" = private constant [4 x i8] c"\\03\\00\\00\\00"
@"bar.add" = private constant [4 x i8] c"\\07\\00\\00\\00"
@"x.or(u8)" = private constant [4 x i8] c"\\02\\00\\00\\00"
@"y.or(u8)" = private constant [4 x i8] c"\\05\\00\\00\\00"

define internal i32 @k_a(i32 %x) #0 {
  %a = load i8, ptr @"foo.add", align 1
  %b = load i8, ptr @"x.or(u8)", align 1
  %az = zext i8 %a to i32
  %bz = zext i8 %b to i32
  %s = add nsw i32 10, %x
  %t1 = add i32 %s, %az
  %t2 = add i32 %t1, %bz
  %t3 = xor i32 %t2, 0
  %t4 = or i32 %t3, 0
  %t5 = add i32 %t4, 0
  %t6 = xor i32 %t5, 0
  %t7 = or i32 %t6, 0
  %t8 = add i32 %t7, 0
  ret i32 %t8
}

define internal i32 @k_b(i32 %x) #0 {
  %a = load i8, ptr @"bar.add", align 1
  %b = load i8, ptr @"y.or(u8)", align 1
  %az = zext i8 %a to i32
  %bz = zext i8 %b to i32
  %s = add nsw i32 20, %x
  %t1 = add i32 %s, %az
  %t2 = add i32 %t1, %bz
  %t3 = xor i32 %t2, 0
  %t4 = or i32 %t3, 0
  %t5 = add i32 %t4, 0
  %t6 = xor i32 %t5, 0
  %t7 = or i32 %t6, 0
  %t8 = add i32 %t7, 0
  ret i32 %t8
}

define i32 @main() #0 {
  %r1 = call i32 @k_a(i32 1)
  %r2 = call i32 @k_b(i32 2)
  %sum = add i32 %r1, %r2
  ; k_a: 10+1+3+2 = 16; k_b: 20+2+7+5 = 34; sum = 50
  ret i32 %sum
}

attributes #0 = { minsize nounwind }
"""
        summary, _, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(50, rc)
        self.assertEqual(1, summary["merged_groups"], summary)
        self.assertEqual(2, summary["merged_fns"], summary)
        self.assertEqual(0, summary["skipped_text_mismatch"], summary)

    def test_merges_internal_and_private_local_functions(self) -> None:
        from scripts.split_opt import ir_merge_similar

        h_int = ir_merge_similar._normalize_fn_header("define internal i32 @a(i32 %x) #0 {")
        h_priv = ir_merge_similar._normalize_fn_header("define private i32 @b(i32 %y) #0 {")
        h_weak = ir_merge_similar._normalize_fn_header("define weak i32 @c(i32 %z) #0 {")
        self.assertIsNotNone(h_int)
        self.assertIsNotNone(h_priv)
        self.assertIsNotNone(h_weak)
        assert h_int is not None and h_priv is not None and h_weak is not None
        self.assertEqual(h_int[0], h_priv[0])
        self.assertNotEqual(h_int[0], h_weak[0])

        ir = """
define internal i32 @k0_int(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define private i32 @k0_priv(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  ret i32 %d
}

define internal i32 @k1_int(i32 %x) #0 {
  %a = add i32 %x, 10
  %b = mul i32 %a, 2
  %c = xor i32 %b, 0
  %d = or i32 %c, 0
  %e = add i32 %d, 0
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  ret i32 %g
}

define private i32 @k1_priv(i32 %x) #0 {
  %a = add i32 %x, 14
  %b = mul i32 %a, 2
  %c = xor i32 %b, 0
  %d = or i32 %c, 0
  %e = add i32 %d, 0
  %f = xor i32 %e, 0
  %g = or i32 %f, 0
  ret i32 %g
}

define i32 @main() #0 {
  %r1 = call i32 @k0_int(i32 2)
  %r2 = call i32 @k0_priv(i32 2)
  %r3 = call i32 @k1_int(i32 1)
  %r4 = call i32 @k1_priv(i32 1)
  %s1 = add i32 %r1, %r2
  %s2 = add i32 %r3, %r4
  %tot = add i32 %s1, %s2
  ; k0: ((2+1)*3^5)+7 = (9^5)+7 = 12+7 = 19 (x2 = 38); k1: 22 + 30 = 52; tot = 90
  ret i32 %tot
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, rc = self._run_lli(ir, min_insts=4)
        self.assertEqual(90, rc)
        self.assertEqual(2, summary["merged_groups"], summary)
        self.assertEqual(4, summary["merged_fns"], summary)
        self.assertEqual(2, summary["k0_rauw_fns"], summary)
        self.assertEqual(0, summary["skipped_text_mismatch"], summary)
        self.assertIn("define internal i32 @k1_int(", out_ir)
        self.assertIn("define private i32 @k1_priv(", out_ir)

    def test_escaped_quote_skip_in_header_and_call_normalization(self) -> None:
        from scripts.split_opt import ir_merge_similar

        h1 = ir_merge_similar._normalize_fn_header(r'define internal void @a(ptr sret(%"x\")y") %p) #0 {')
        h2 = ir_merge_similar._normalize_fn_header(r'define internal void @b(ptr sret(%"x\")y") %q) #0 {')
        self.assertIsNotNone(h1)
        self.assertEqual(h1[0], h2[0])

        c1 = ir_merge_similar._normalize_inst_text(
            r'call void @"f\"("(ptr %p, i32 7)',
            ir_merge_similar.OP_CALL,
            None,
            {"%p": "$P0"},
            {1: "$M0"},
            2,
            "",
        )
        self.assertEqual(r'call void @"f\"("(ptr $P0, i32 $M0)', c1)

    def test_global_slot_skeleton_distinguishes_constant_types(self) -> None:
        ir = """
@g_as0 = internal constant i32 1
@g_as1 = internal addrspace(1) constant i32 2

define internal i32 @load_as0() #0 {
  %a = load i32, ptr @g_as0, align 4
  %b = add i32 %a, 1
  %c = xor i32 %b, 0
  %d = or i32 %c, 0
  ret i32 %d
}

define internal i32 @load_as1() #0 {
  %a = load i32, ptr addrspace(1) @g_as1, align 4
  %b = add i32 %a, 1
  %c = xor i32 %b, 0
  %d = or i32 %c, 0
  ret i32 %d
}

attributes #0 = { minsize nounwind }
"""
        summary, _, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"], summary)
        self.assertEqual(0, summary["skipped_text_mismatch"], summary)

    def test_k0_rauw_preserves_excluded_function(self) -> None:
        from scripts.split_opt import ir_merge_similar

        ir = """
define internal i32 @excl_k0(i32 %x) #0 {
  %a = add i32 %x, 4
  %b = mul i32 %a, 3
  %c = xor i32 %b, 2
  %d = add i32 %c, 1
  ret i32 %d
}

define internal i32 @cold_k0_1(i32 %x) #0 {
  %a = add i32 %x, 4
  %b = mul i32 %a, 3
  %c = xor i32 %b, 2
  %d = add i32 %c, 1
  ret i32 %d
}

define internal i32 @cold_k0_2(i32 %x) #0 {
  %a = add i32 %x, 4
  %b = mul i32 %a, 3
  %c = xor i32 %b, 2
  %d = add i32 %c, 1
  ret i32 %d
}

define i32 @main() #0 {
  %r0 = call i32 @excl_k0(i32 1)
  %r1 = call i32 @cold_k0_1(i32 1)
  %r2 = call i32 @cold_k0_2(i32 1)
  %s1 = add i32 %r0, %r1
  %s2 = add i32 %s1, %r2
  ; ((1+4)*3^2)+1 = (15^2)+1 = 13+1 = 14 (x3 = 42)
  ret i32 %s2
}

attributes #0 = { minsize nounwind }
"""
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir, root / "in.bc")
            out_bc = root / "out.bc"
            summary = ir_merge_similar.merge_similar_cold(
                LIBLLVM,
                in_bc,
                out_bc,
                min_insts=4,
                exclude_functions={"excl_k0"},
            )
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(out_bc), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            out_ir = _disassemble(out_bc)
            rc = subprocess.run([str(LLVM_BIN / "lli"), str(out_bc)], check=False).returncode
        self.assertEqual(42, rc)
        self.assertEqual(1, summary["skipped_excluded"], summary)
        self.assertEqual(1, summary["merged_groups"], summary)
        self.assertEqual(2, summary["merged_fns"], summary)
        self.assertEqual(2, summary["k0_rauw_fns"], summary)
        self.assertIn("define internal i32 @excl_k0(", out_ir)
        self.assertIn("call i32 @excl_k0(i32 1)", out_ir)

    def test_cal_copies_matching_callee_decl_abi_attrs_to_indirect_call(self) -> None:
        ir = """
%S = type { i64, i64 }

declare zeroext i8 @cal_a(i8 zeroext, i8 signext, i32 inreg)
declare zeroext i8 @cal_b(i8 zeroext, i8 signext, i32 inreg)
declare void @agg_a(ptr sret(%S) align 8, ptr byval(%S) align 8)
declare void @agg_b(ptr sret(%S) align 8, ptr byval(%S) align 8)
declare void @keep_align_a(ptr byval(%S) align 8)
declare void @keep_align_b(ptr byval(%S) align 8)

define internal i8 @f1(i8 %v, i8 %s, i32 %r) #0 {
  %a = add i8 %v, 1
  %b = xor i8 %a, 2
  %c = or i8 %b, 4
  %d = add i8 %c, 8
  %e = xor i8 %d, 16
  %f = add i8 %e, 32
  %g = call i8 @cal_a(i8 %f, i8 %s, i32 %r)
  ret i8 %g
}

define internal i8 @f2(i8 %v, i8 %s, i32 %r) #0 {
  %a = add i8 %v, 1
  %b = xor i8 %a, 2
  %c = or i8 %b, 4
  %d = add i8 %c, 8
  %e = xor i8 %d, 16
  %f = add i8 %e, 32
  %g = call i8 @cal_b(i8 %f, i8 %s, i32 %r)
  ret i8 %g
}

define internal void @g1(ptr %dst, ptr %src) #0 {
  %p1 = getelementptr i8, ptr %dst, i64 0
  %p2 = getelementptr i8, ptr %src, i64 0
  %v0 = load i64, ptr %p2, align 8
  %v1 = add i64 %v0, 1
  %v2 = xor i64 %v1, 2
  %v3 = add i64 %v2, 3
  store i64 %v3, ptr %p1, align 8
  call void @agg_a(ptr align 16 %p1, ptr %p2)
  ret void
}

define internal void @g2(ptr %dst, ptr %src) #0 {
  %p1 = getelementptr i8, ptr %dst, i64 0
  %p2 = getelementptr i8, ptr %src, i64 0
  %v0 = load i64, ptr %p2, align 8
  %v1 = add i64 %v0, 1
  %v2 = xor i64 %v1, 2
  %v3 = add i64 %v2, 3
  store i64 %v3, ptr %p1, align 8
  call void @agg_b(ptr %p1, ptr %p2)
  ret void
}

define internal void @h1(ptr %src) #0 {
  %p = getelementptr i8, ptr %src, i64 0
  %v0 = load i64, ptr %p, align 8
  %v1 = add i64 %v0, 1
  %v2 = xor i64 %v1, 2
  %v3 = add i64 %v2, 3
  store i64 %v3, ptr %p, align 8
  call void @keep_align_a(ptr byval(%S) align 16 %p)
  ret void
}

define internal void @h2(ptr %src) #0 {
  %p = getelementptr i8, ptr %src, i64 0
  %v0 = load i64, ptr %p, align 8
  %v1 = add i64 %v0, 1
  %v2 = xor i64 %v1, 2
  %v3 = add i64 %v2, 3
  store i64 %v3, ptr %p, align 8
  call void @keep_align_b(ptr byval(%S) align 16 %p)
  ret void
}

define i8 @entry(i8 %v, i8 %s, i32 %r, ptr %dst, ptr %src) {
  %r1 = call i8 @f1(i8 %v, i8 %s, i32 %r)
  %r2 = call i8 @f2(i8 %v, i8 %s, i32 %r)
  call void @g1(ptr %dst, ptr %src)
  call void @g2(ptr %dst, ptr %src)
  call void @h1(ptr %src)
  call void @h2(ptr %src)
  %sum = add i8 %r1, %r2
  ret i8 %sum
}

attributes #0 = { minsize nounwind }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(3, summary["merged_groups"], summary)

        def merged_body(fn_ret: str, idx: int) -> str:
            marker = f"define internal {fn_ret} @_pgso.merged.{idx}("
            start = out_ir.index(marker)
            end = out_ir.index("\n}\n", start)
            return out_ir[start:end]

        f_body = merged_body("i8", 0)
        self.assertRegex(
            f_body,
            r"call zeroext i8 %[0-9A-Za-z_.]+\(i8 zeroext %[0-9A-Za-z_.]+, i8 signext %[0-9A-Za-z_.]+, i32 inreg %[0-9A-Za-z_.]+\)",
            f_body,
        )

        g_body = merged_body("void", 1)
        self.assertRegex(
            g_body,
            r"call void %[0-9A-Za-z_.]+\(ptr sret\(%S\) align 8 %[0-9A-Za-z_.]+, ptr byval\(%S\) align 8 %[0-9A-Za-z_.]+\)",
            g_body,
        )
        self.assertNotIn("align 16", g_body)

        h_body = merged_body("void", 2)
        self.assertRegex(
            h_body,
            r"call void %[0-9A-Za-z_.]+\(ptr byval\(%S\) align 16 %[0-9A-Za-z_.]+\)",
            h_body,
        )

    def test_cal_copies_matching_callee_decl_semantic_fn_attrs(self) -> None:
        ir = """
declare void @nr_a(i32) #1
declare void @nr_b(i32) #1
declare i32 @rt_a(ptr) #2
declare i32 @rt_b(ptr) #2
declare void @conv_a(i32) #3
declare void @conv_b(i32) #3
declare void @sfp_a(i32) #4
declare void @sfp_b(i32) #4

define internal void @nr1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = xor i32 %a, 2
  %c = or i32 %b, 4
  %d = add i32 %c, 8
  %e = xor i32 %d, 16
  %f = add i32 %e, 32
  call void @nr_a(i32 %f)
  unreachable
}

define internal void @nr2(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = xor i32 %a, 2
  %c = or i32 %b, 4
  %d = add i32 %c, 8
  %e = xor i32 %d, 16
  %f = add i32 %e, 32
  call void @nr_b(i32 %f)
  unreachable
}

define internal i32 @rt1(ptr %p) #0 {
  %a = ptrtoint ptr %p to i64
  %b = add i64 %a, 1
  %c = xor i64 %b, 2
  %d = add i64 %c, 3
  %e = inttoptr i64 %d to ptr
  %r = call i32 @rt_a(ptr %e)
  ret i32 %r
}

define internal i32 @rt2(ptr %p) #0 {
  %a = ptrtoint ptr %p to i64
  %b = add i64 %a, 1
  %c = xor i64 %b, 2
  %d = add i64 %c, 3
  %e = inttoptr i64 %d to ptr
  %r = call i32 @rt_b(ptr %e)
  ret i32 %r
}

define internal void @conv1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = xor i32 %a, 2
  %c = or i32 %b, 4
  %d = add i32 %c, 8
  %e = xor i32 %d, 16
  %f = add i32 %e, 32
  call void @conv_a(i32 %f)
  ret void
}

define internal void @conv2(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = xor i32 %a, 2
  %c = or i32 %b, 4
  %d = add i32 %c, 8
  %e = xor i32 %d, 16
  %f = add i32 %e, 32
  call void @conv_b(i32 %f)
  ret void
}

define internal void @sfp1(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = xor i32 %a, 2
  %c = or i32 %b, 4
  %d = add i32 %c, 8
  %e = xor i32 %d, 16
  %f = add i32 %e, 32
  call void @sfp_a(i32 %f)
  ret void
}

define internal void @sfp2(i32 %x) #0 {
  %a = add i32 %x, 1
  %b = xor i32 %a, 2
  %c = or i32 %b, 4
  %d = add i32 %c, 8
  %e = xor i32 %d, 16
  %f = add i32 %e, 32
  call void @sfp_b(i32 %f)
  ret void
}

define i32 @entry(i32 %x, ptr %p) {
  call void @conv1(i32 %x)
  call void @conv2(i32 %x)
  call void @sfp1(i32 %x)
  call void @sfp2(i32 %x)
  %r1 = call i32 @rt1(ptr %p)
  %r2 = call i32 @rt2(ptr %p)
  %c = icmp eq i32 %x, 0
  br i1 %c, label %trap, label %done
trap:
  call void @nr1(i32 %x)
  call void @nr2(i32 %x)
  unreachable
done:
  %sum = add i32 %r1, %r2
  ret i32 %sum
}

attributes #0 = { minsize nounwind }
attributes #1 = { noreturn }
attributes #2 = { returns_twice }
attributes #3 = { convergent "no-builtin-memcpy" }
attributes #4 = { strictfp }
"""
        summary, out_ir, _ = self._run_pass(ir, min_insts=4)
        # conv, nr, and rt merge with their semantic attrs copied; strictfp stays direct
        # because LLVM strips strictfp from indirect calls inside non-strictfp functions.
        self.assertEqual(3, summary["merged_groups"], summary)

        attr_groups = dict(re.findall(r"attributes (#\d+) = \{([^}]*)\}", out_ir))
        # Ordered alphabetically by first member name: conv1, nr1, rt1.
        expected = [
            ("void", 0, ("convergent", '"no-builtin-memcpy"')),
            ("void", 1, ("noreturn",)),
            ("i32", 2, ("returns_twice",)),
        ]
        for ret_ty, idx, attrs in expected:
            marker = f"define internal {ret_ty} @_pgso.merged.{idx}("
            start = out_ir.index(marker)
            end = out_ir.index("\n}\n", start)
            body = out_ir[start:end]
            m = re.search(r"call\s+\S+\s+%[0-9A-Za-z_.]+\([^)]*\)\s*(#\d+)", body)
            self.assertIsNotNone(m, f"missing attr group on indirect call in merged.{idx}:\n{body}")
            grp = attr_groups[m.group(1)]
            for attr in attrs:
                self.assertIn(attr, grp, f"missing {attr} in {grp!r} for merged.{idx}")
        self.assertIn("call void @sfp_a(i32 %f)", out_ir)
        self.assertIn("call void @sfp_b(i32 %f)", out_ir)

    def test_cal_rejects_mismatched_callee_decl_abi_and_semantic_attrs(self) -> None:
        cases = [
            (
                "param_zeroext_vs_plain",
                "declare void @ca(i8 zeroext)\ndeclare void @cb(i8)",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f)",
            ),
            (
                "param_zeroext_vs_signext",
                "declare void @ca(i8 zeroext)\ndeclare void @cb(i8 signext)",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f)",
            ),
            (
                "param_inreg_vs_plain",
                "declare void @ca(i8 inreg)\ndeclare void @cb(i8)",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f)",
            ),
            (
                "ret_zeroext_vs_plain",
                "declare zeroext i8 @ca(i8)\ndeclare i8 @cb(i8)",
                "i8 %v",
                "%r = call i8 @ca(i8 %f)",
                "%r = call i8 @cb(i8 %f)",
            ),
            (
                "fn_noreturn_vs_plain",
                "declare void @ca(i8) #1\ndeclare void @cb(i8)\nattributes #1 = { noreturn }",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f)",
            ),
            (
                "fn_returns_twice_vs_plain",
                "declare void @ca(i8) #1\ndeclare void @cb(i8)\nattributes #1 = { returns_twice }",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f)",
            ),
            (
                "fn_convergent_vs_plain",
                "declare void @ca(i8) #1\ndeclare void @cb(i8)\nattributes #1 = { convergent }",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f)",
            ),
            (
                "fn_strictfp_vs_plain",
                "declare void @ca(i8) #1\ndeclare void @cb(i8)\nattributes #1 = { strictfp }\nattributes #2 = { nobuiltin }",
                "i8 %v",
                "call void @ca(i8 %f)",
                "call void @cb(i8 %f) #2",
            ),
        ]
        for label, decls, param, call_a, call_b in cases:
            with self.subTest(label=label):
                ir = f"""
{decls}

define internal void @m1({param}) #0 {{
  %a = add i8 %v, 1
  %b = xor i8 %a, 2
  %c = or i8 %b, 4
  %d = add i8 %c, 8
  %e = xor i8 %d, 16
  %f = add i8 %e, 32
  {call_a}
  ret void
}}

define internal void @m2({param}) #0 {{
  %a = add i8 %v, 1
  %b = xor i8 %a, 2
  %c = or i8 %b, 4
  %d = add i8 %c, 8
  %e = xor i8 %d, 16
  %f = add i8 %e, 32
  {call_b}
  ret void
}}

define void @entry(i8 %v) {{
  call void @m1(i8 %v)
  call void @m2(i8 %v)
  ret void
}}

attributes #0 = {{ minsize nounwind }}
"""
                summary, _, _ = self._run_pass(ir, min_insts=4)
                self.assertEqual(0, summary["merged_groups"], f"{label}: {summary}")

    def test_cal_rejects_mismatched_sret_byval_and_type_mismatched_direct_call(self) -> None:
        ir = """
%S = type { i64, i64 }

declare void @byval_8(ptr byval(%S) align 8)
declare void @byval_16(ptr byval(%S) align 16)
declare void @sret_a(ptr sret(%S) align 8)
declare void @sret_plain(ptr)
declare void @tm_a(i8 zeroext)
declare void @tm_b(i8 zeroext)

define internal void @b1(ptr %p) #0 {
  %q = getelementptr i8, ptr %p, i64 0
  %v0 = load i64, ptr %q, align 8
  %v1 = add i64 %v0, 1
  %v2 = xor i64 %v1, 2
  %v3 = add i64 %v2, 3
  store i64 %v3, ptr %q, align 8
  call void @byval_8(ptr %q)
  ret void
}

define internal void @b2(ptr %p) #0 {
  %q = getelementptr i8, ptr %p, i64 0
  %v0 = load i64, ptr %q, align 8
  %v1 = add i64 %v0, 1
  %v2 = xor i64 %v1, 2
  %v3 = add i64 %v2, 3
  store i64 %v3, ptr %q, align 8
  call void @byval_16(ptr %q)
  ret void
}

define internal void @s1(ptr %p) #0 {
  %q = getelementptr i8, ptr %p, i64 0
  %v0 = load i64, ptr %q, align 8
  %v1 = add i64 %v0, 2
  %v2 = xor i64 %v1, 3
  %v3 = add i64 %v2, 4
  store i64 %v3, ptr %q, align 8
  call void @sret_a(ptr %q)
  ret void
}

define internal void @s2(ptr %p) #0 {
  %q = getelementptr i8, ptr %p, i64 0
  %v0 = load i64, ptr %q, align 8
  %v1 = add i64 %v0, 2
  %v2 = xor i64 %v1, 3
  %v3 = add i64 %v2, 4
  store i64 %v3, ptr %q, align 8
  call void @sret_plain(ptr %q)
  ret void
}

define internal void @t1(ptr %p) #0 {
  %q = getelementptr i8, ptr %p, i64 0
  %v0 = load i64, ptr %q, align 8
  %v1 = add i64 %v0, 5
  %v2 = xor i64 %v1, 6
  %v3 = add i64 %v2, 7
  store i64 %v3, ptr %q, align 8
  call void @tm_a(ptr %q)
  ret void
}

define internal void @t2(ptr %p) #0 {
  %q = getelementptr i8, ptr %p, i64 0
  %v0 = load i64, ptr %q, align 8
  %v1 = add i64 %v0, 5
  %v2 = xor i64 %v1, 6
  %v3 = add i64 %v2, 7
  store i64 %v3, ptr %q, align 8
  call void @tm_b(ptr %q)
  ret void
}

define void @entry(ptr %p) {
  call void @b1(ptr %p)
  call void @b2(ptr %p)
  call void @s1(ptr %p)
  call void @s2(ptr %p)
  call void @t1(ptr %p)
  call void @t2(ptr %p)
  ret void
}

attributes #0 = { minsize nounwind }
"""
        summary, _, _ = self._run_pass(ir, min_insts=4)
        self.assertEqual(0, summary["merged_groups"], summary)

    def test_cal_rejects_mismatched_calling_convention(self) -> None:
        cases = [
            (
                "fastcc_vs_ccc_callees",
                "declare fastcc void @cc_a(i8)\ndeclare void @cc_b(i8)",
            ),
            (
                "both_fastcc_called_as_ccc",
                "declare fastcc void @cc_a(i8)\ndeclare fastcc void @cc_b(i8)",
            ),
        ]
        for label, decls in cases:
            with self.subTest(label=label):
                ir = f"""
{decls}

define internal void @m1(i8 %v) #0 {{
  %a = add i8 %v, 1
  %b = xor i8 %a, 2
  %c = or i8 %b, 4
  %d = add i8 %c, 8
  %e = xor i8 %d, 16
  %f = add i8 %e, 32
  call void @cc_a(i8 %f)
  ret void
}}

define internal void @m2(i8 %v) #0 {{
  %a = add i8 %v, 1
  %b = xor i8 %a, 2
  %c = or i8 %b, 4
  %d = add i8 %c, 8
  %e = xor i8 %d, 16
  %f = add i8 %e, 32
  call void @cc_b(i8 %f)
  ret void
}}

define void @entry(i8 %v) {{
  call void @m1(i8 %v)
  call void @m2(i8 %v)
  ret void
}}

attributes #0 = {{ minsize nounwind }}
"""
                summary, _, _ = self._run_pass(ir, min_insts=4)
                self.assertEqual(0, summary["merged_groups"], f"{label}: {summary}")

    def _run_merge_then_compress_cold_rodata(
        self,
        ir_text: str,
        *,
        max_k: int = 8,
        min_insts: int = 4,
    ) -> tuple[dict[str, object], dict[str, object], str, str]:
        from scripts.split_opt import ir_merge_similar, ir_size

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            in_bc = _assemble(ir_text, root / "in.bc")
            merged_bc = root / "merged.bc"
            rodata_bc = root / "rodata.bc"
            merge_summary = ir_merge_similar.merge_similar_cold(
                LIBLLVM,
                in_bc,
                merged_bc,
                max_k=max_k,
                min_insts=min_insts,
            )
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(merged_bc), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            merged_ir = _disassemble(merged_bc)
            llvm = ir_size.Llvm(LIBLLVM)
            rodata_summary = ir_size.compress_cold_rodata(llvm, merged_bc, rodata_bc)
            subprocess.run(
                [str(LLVM_BIN / "opt"), "-passes=verify", str(rodata_bc), "-disable-output"],
                check=True,
                capture_output=True,
                text=True,
            )
            rodata_ir = _disassemble(rodata_bc)
            return merge_summary, rodata_summary, merged_ir, rodata_ir

    def test_preserves_crash_root_and_auto_exclusion_across_compress_cold_rodata(self) -> None:
        crash_bytes = "CRASH_PANIC_MESSAGE_" * 32
        normal_bytes = "NORMAL_COLD_MESSAGE_" * 32
        ir = f"""
@crash_msg = internal constant [{len(crash_bytes)} x i8] c"{crash_bytes}", align 1
@normal_msg = internal constant [{len(normal_bytes)} x i8] c"{normal_bytes}", align 1
@sink = global i8 0, align 1

define void @__pgso_inflate_once_ro(ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {{
  ret void
}}

define internal void @debug.defaultPanic(i64 %i) #0 {{
  %p = getelementptr inbounds [{len(crash_bytes)} x i8], ptr @crash_msg, i64 0, i64 %i
  %v = load i8, ptr %p, align 1
  %w = add i8 %v, 1
  %z = xor i8 %w, 3
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @cold_panic_twin(i64 %i) #0 {{
  %p = getelementptr inbounds [{len(crash_bytes)} x i8], ptr @crash_msg, i64 0, i64 %i
  %v = load i8, ptr %p, align 1
  %w = add i8 %v, 1
  %z = xor i8 %w, 3
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @normal_cold_a(i64 %i) #0 {{
  %p = getelementptr inbounds [{len(normal_bytes)} x i8], ptr @normal_msg, i64 0, i64 %i
  %v = load i8, ptr %p, align 1
  %w = sub i8 %v, 5
  %x = add i8 %w, 2
  %z = xor i8 %x, 7
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @normal_cold_b(i64 %i) #0 {{
  %p = getelementptr inbounds [{len(normal_bytes)} x i8], ptr @normal_msg, i64 0, i64 %i
  %v = load i8, ptr %p, align 1
  %w = sub i8 %v, 5
  %x = add i8 %w, 2
  %z = xor i8 %x, 7
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @cold_driver(i64 %i) #0 {{
  call void @debug.defaultPanic(i64 %i)
  call void @cold_panic_twin(i64 %i)
  call void @normal_cold_a(i64 %i)
  call void @normal_cold_b(i64 %i)
  ret void
}}

define i32 @main() #0 {{
  call void @cold_driver(i64 0)
  ret i32 0
}}

attributes #0 = {{ minsize nounwind }}
"""
        merge_summary, rodata_summary, merged_ir, rodata_ir = self._run_merge_then_compress_cold_rodata(ir)
        self.assertIn("define internal void @debug.defaultPanic(", merged_ir)
        self.assertGreaterEqual(rodata_summary["excluded_auto_crash"], 1, rodata_summary)
        self.assertGreaterEqual(merge_summary["merged_groups"], 1, merge_summary)
        self.assertGreaterEqual(rodata_summary["chunks"], 1, rodata_summary)
        panic_body = rodata_ir.split("define internal void @debug.defaultPanic(", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata.", panic_body)
        self.assertNotIn("pgso.cold_rodata.", panic_body)

    def test_preserves_signal_atexit_fork_inflate_roots_and_installer_callers(self) -> None:
        msg = "HANDLER_RODATA_BYTES" * 32
        n = len(msg)
        ir = f"""
%struct.sigaction = type {{ ptr, i64, i32 }}

@sig_msg = internal constant [{n} x i8] c"{msg}", align 1
@atexit_msg = internal constant [{n} x i8] c"{msg}", align 1
@fork_msg = internal constant [{n} x i8] c"{msg}", align 1
@atfork_msg = internal constant [{n} x i8] c"{msg}", align 1
@inflate_msg = internal constant [{n} x i8] c"{msg}", align 1
@sink = global i8 0, align 1

declare i32 @sigaction(i32, ptr, ptr)
declare i32 @atexit(ptr)
declare i32 @fork()
declare i32 @pthread_atfork(ptr, ptr, ptr)

define void @__pgso_inflate_once_ro(ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {{
  ret void
}}

define internal void @my_sig_handler(i32 %sig) #0 {{
  %idx = zext i32 %sig to i64
  %p = getelementptr inbounds [{n} x i8], ptr @sig_msg, i64 0, i64 %idx
  %v = load i8, ptr %p, align 1
  %w = add i8 %v, 1
  store volatile i8 %w, ptr @sink, align 1
  ret void
}}

define internal void @twin_sig_handler(i32 %sig) #0 {{
  %idx = zext i32 %sig to i64
  %p = getelementptr inbounds [{n} x i8], ptr @sig_msg, i64 0, i64 %idx
  %v = load i8, ptr %p, align 1
  %w = add i8 %v, 1
  store volatile i8 %w, ptr @sink, align 1
  ret void
}}

define internal void @my_atexit_handler() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @atexit_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  %w = add i8 %v, 2
  %z = xor i8 %w, 1
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @twin_atexit_handler() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @atexit_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  %w = add i8 %v, 2
  %z = xor i8 %w, 1
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @my_atfork_cb() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @atfork_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  %w = sub i8 %v, 4
  %z = xor i8 %w, 2
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @twin_atfork_cb() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @atfork_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  %w = sub i8 %v, 4
  %z = xor i8 %w, 2
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal i32 @my_fork_path(i32 %x) #0 {{
  %pid = call i32 @fork()
  %p = getelementptr inbounds [{n} x i8], ptr @fork_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  %r = add i32 %pid, %x
  ret i32 %r
}}

define internal i32 @twin_fork_path(i32 %x) #0 {{
  %pid = call i32 @fork()
  %p = getelementptr inbounds [{n} x i8], ptr @fork_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  %r = add i32 %pid, %x
  ret i32 %r
}}

define internal void @pgso_inflate.helper() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @inflate_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  %w = or i8 %v, 9
  %z = xor i8 %w, 5
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal void @twin_inflate_helper() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @inflate_msg, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  %w = or i8 %v, 9
  %z = xor i8 %w, 5
  store volatile i8 %z, ptr @sink, align 1
  ret void
}}

define internal i32 @install_sig_a(i32 %x) #0 {{
  %sa = alloca %struct.sigaction, align 8
  store ptr @my_sig_handler, ptr %sa, align 8
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %r = call i32 @sigaction(i32 2, ptr %sa, ptr null)
  %s = add i32 %r, %d
  ret i32 %s
}}

define internal i32 @install_sig_b(i32 %x) #0 {{
  %sa = alloca %struct.sigaction, align 8
  store ptr @my_sig_handler, ptr %sa, align 8
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %r = call i32 @sigaction(i32 15, ptr %sa, ptr null)
  %s = add i32 %r, %d
  ret i32 %s
}}

define internal i32 @install_atexit_a() #0 {{
  %r = call i32 @atexit(ptr @my_atexit_handler)
  %a = add i32 %r, 1
  %b = xor i32 %a, 2
  ret i32 %b
}}

define internal i32 @install_atexit_b() #0 {{
  %r = call i32 @atexit(ptr @my_atexit_handler)
  %a = add i32 %r, 1
  %b = xor i32 %a, 2
  ret i32 %b
}}

define internal i32 @install_atfork_a() #0 {{
  %r = call i32 @pthread_atfork(ptr @my_atfork_cb, ptr null, ptr null)
  %a = add i32 %r, 1
  %b = xor i32 %a, 3
  ret i32 %b
}}

define internal i32 @install_atfork_b() #0 {{
  %r = call i32 @pthread_atfork(ptr @my_atfork_cb, ptr null, ptr null)
  %a = add i32 %r, 1
  %b = xor i32 %a, 3
  ret i32 %b
}}

define i32 @main() #0 {{
  %a = call i32 @install_sig_a(i32 1)
  %b = call i32 @install_sig_b(i32 2)
  %c = call i32 @install_atexit_a()
  %d = call i32 @install_atexit_b()
  %e = call i32 @install_atfork_a()
  %f = call i32 @install_atfork_b()
  %g = call i32 @my_fork_path(i32 1)
  %h = call i32 @twin_fork_path(i32 2)
  call void @twin_sig_handler(i32 0)
  call void @twin_atexit_handler()
  call void @twin_atfork_cb()
  call void @pgso_inflate.helper()
  call void @twin_inflate_helper()
  %s1 = add i32 %a, %b
  %s2 = add i32 %c, %d
  %s3 = add i32 %e, %f
  %s4 = add i32 %g, %h
  %t1 = add i32 %s1, %s2
  %t2 = add i32 %s3, %s4
  %res = add i32 %t1, %t2
  ret i32 %res
}}

attributes #0 = {{ minsize nounwind }}
"""
        merge_summary, rodata_summary, merged_ir, rodata_ir = self._run_merge_then_compress_cold_rodata(ir)
        self.assertEqual(0, merge_summary["merged_groups"], merge_summary)
        for fn_name in (
            "my_sig_handler",
            "my_atexit_handler",
            "my_atfork_cb",
            "my_fork_path",
            "pgso_inflate.helper",
            "install_sig_a",
            "install_sig_b",
            "install_atexit_a",
            "install_atexit_b",
            "install_atfork_a",
            "install_atfork_b",
        ):
            self.assertIn(f"@{fn_name}(", merged_ir)
            self.assertNotIn("@_pgso.merged.", merged_ir)
        self.assertGreaterEqual(rodata_summary["excluded_auto_signal"], 2, rodata_summary)
        self.assertGreaterEqual(rodata_summary["excluded_auto_fork"], 3, rodata_summary)
        self.assertGreaterEqual(rodata_summary["excluded_auto_inflate"], 2, rodata_summary)
        for fn_name in ("my_sig_handler", "my_atexit_handler", "my_atfork_cb", "my_fork_path", "pgso_inflate.helper"):
            body = rodata_ir.split(f"@{fn_name}(", 1)[1].split("\n}\n", 1)[0]
            self.assertNotIn("pgso.ensure_cold_rodata.", body, fn_name)
            self.assertNotIn("pgso.cold_rodata.", body, fn_name)

    def test_forbids_cal_parameterization_on_sigaction_fork_atexit_and_atfork(self) -> None:
        msg = "CAL_PROTECTED_BYTES_" * 32
        n = len(msg)
        ir = f"""
%struct.sigaction = type {{ ptr, i64, i32 }}

@msg_fork = internal constant [{n} x i8] c"{msg}", align 1
@msg_sig = internal constant [{n} x i8] c"{msg}", align 1
@msg_atexit = internal constant [{n} x i8] c"{msg}", align 1
@msg_atfork = internal constant [{n} x i8] c"{msg}", align 1
@msg_wrap = internal constant [{n} x i8] c"{msg}", align 1
@sink = global i8 0, align 1

declare i32 @fork()
declare i32 @getpid()
declare i32 @sigaction(i32, ptr, ptr)
declare i32 @other_sa(i32, ptr, ptr)
declare i32 @atexit(ptr)
declare i32 @other_reg(ptr)
declare i32 @pthread_atfork(ptr, ptr, ptr)
declare i32 @other_af(ptr, ptr, ptr)

define void @__pgso_inflate_once_ro(ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {{
  ret void
}}

define internal void @h_sig(i32 %sig) #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @msg_sig, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  ret void
}}

define internal void @h_atexit() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @msg_atexit, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  ret void
}}

define internal void @h_atfork() #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @msg_atfork, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  ret void
}}

define internal void @h_wrap(i32 %sig) #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @msg_wrap, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  ret void
}}

define internal i32 @wrap_fork(i32 %x) #0 {{
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %f = add i32 %e, 11
  %pid = call i32 @fork()
  %p = getelementptr inbounds [{n} x i8], ptr @msg_fork, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  %r = add i32 %pid, %f
  ret i32 %r
}}

define internal i32 @wrap_getpid(i32 %x) #0 {{
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %f = add i32 %e, 11
  %pid = call i32 @getpid()
  %p = getelementptr inbounds [{n} x i8], ptr @msg_fork, i64 0, i64 0
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  %r = add i32 %pid, %f
  ret i32 %r
}}

define internal i32 @wrap_sigaction(i32 %x) #0 {{
  %sa = alloca %struct.sigaction, align 8
  store ptr @h_sig, ptr %sa, align 8
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %r = call i32 @sigaction(i32 2, ptr %sa, ptr null)
  %s = add i32 %r, %e
  ret i32 %s
}}

define internal i32 @wrap_other_sa(i32 %x) #0 {{
  %sa = alloca %struct.sigaction, align 8
  store ptr @h_sig, ptr %sa, align 8
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %r = call i32 @other_sa(i32 2, ptr %sa, ptr null)
  %s = add i32 %r, %e
  ret i32 %s
}}

define internal i32 @wrap_atexit(i32 %x) #0 {{
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %f = add i32 %e, 11
  %r = call i32 @atexit(ptr @h_atexit)
  %s = add i32 %r, %f
  ret i32 %s
}}

define internal i32 @wrap_other_atexit(i32 %x) #0 {{
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %f = add i32 %e, 11
  %r = call i32 @other_reg(ptr @h_atexit)
  %s = add i32 %r, %f
  ret i32 %s
}}

define internal i32 @wrap_atfork(i32 %x) #0 {{
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %f = add i32 %e, 11
  %r = call i32 @pthread_atfork(ptr @h_atfork, ptr null, ptr null)
  %s = add i32 %r, %f
  ret i32 %s
}}

define internal i32 @wrap_other_atfork(i32 %x) #0 {{
  %a = add i32 %x, 1
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = xor i32 %d, 9
  %f = add i32 %e, 11
  %r = call i32 @other_af(ptr @h_atfork, ptr null, ptr null)
  %s = add i32 %r, %f
  ret i32 %s
}}

define internal i32 @helper_install(ptr %handler) #0 {{
  %sa = alloca %struct.sigaction, align 8
  store ptr %handler, ptr %sa, align 8
  %r = call i32 @sigaction(i32 10, ptr %sa, ptr null)
  ret i32 %r
}}

define internal i32 @other_helper_install(ptr %handler) #0 {{
  %sa = alloca %struct.sigaction, align 8
  store ptr %handler, ptr %sa, align 8
  %r = call i32 @other_sa(i32 10, ptr %sa, ptr null)
  ret i32 %r
}}

define internal i32 @reg_via_helper(i32 %x) #0 {{
  %a = sub i32 %x, 2
  %b = mul i32 %a, 5
  %c = xor i32 %b, 7
  %d = add i32 %c, 9
  %e = xor i32 %d, 11
  %f = add i32 %e, 13
  %r = call i32 @helper_install(ptr @h_wrap)
  %s = add i32 %r, %f
  ret i32 %s
}}

define internal i32 @reg_via_other(i32 %x) #0 {{
  %a = sub i32 %x, 2
  %b = mul i32 %a, 5
  %c = xor i32 %b, 7
  %d = add i32 %c, 9
  %e = xor i32 %d, 11
  %f = add i32 %e, 13
  %r = call i32 @other_helper_install(ptr @h_wrap)
  %s = add i32 %r, %f
  ret i32 %s
}}

define i32 @main() #0 {{
  %r1 = call i32 @wrap_fork(i32 1)
  %r2 = call i32 @wrap_getpid(i32 1)
  %r3 = call i32 @wrap_sigaction(i32 1)
  %r4 = call i32 @wrap_other_sa(i32 1)
  %r5 = call i32 @wrap_atexit(i32 1)
  %r6 = call i32 @wrap_other_atexit(i32 1)
  %r7 = call i32 @wrap_atfork(i32 1)
  %r8 = call i32 @wrap_other_atfork(i32 1)
  %r9 = call i32 @reg_via_helper(i32 1)
  %r10 = call i32 @reg_via_other(i32 1)
  %s1 = add i32 %r1, %r2
  %s2 = add i32 %r3, %r4
  %s3 = add i32 %r5, %r6
  %s4 = add i32 %r7, %r8
  %s5 = add i32 %r9, %r10
  %t1 = add i32 %s1, %s2
  %t2 = add i32 %s3, %s4
  %t3 = add i32 %t1, %t2
  %res = add i32 %t3, %s5
  ret i32 %res
}}

attributes #0 = {{ minsize nounwind }}
"""
        merge_summary, rodata_summary, merged_ir, _ = self._run_merge_then_compress_cold_rodata(ir)
        self.assertEqual(0, merge_summary["merged_groups"], merge_summary)
        self.assertIn("call i32 @fork()", merged_ir)
        self.assertIn("call i32 @sigaction(", merged_ir)
        self.assertIn("call i32 @atexit(", merged_ir)
        self.assertIn("call i32 @pthread_atfork(", merged_ir)
        self.assertIn("call i32 @helper_install(", merged_ir)
        self.assertGreaterEqual(rodata_summary["excluded_auto_signal"], 3, rodata_summary)
        self.assertGreaterEqual(rodata_summary["excluded_auto_fork"], 2, rodata_summary)

    def test_auto_reachable_transitive_callee_not_hidden_by_cal(self) -> None:
        msg = "TRANSITIVE_CRASH_MSG" * 32
        n = len(msg)
        ir = f"""
@leaf_crash_msg = internal constant [{n} x i8] c"{msg}", align 1
@leaf_normal_msg = internal constant [{n} x i8] c"{msg}", align 1
@sink = global i8 0, align 1

define void @__pgso_inflate_once_ro(ptr %s, ptr %d, i64 %dl, i64 %ml, ptr %src, i64 %sl, ptr %pf, ptr %pc) {{
  ret void
}}

define internal void @crash_leaf(i64 %i) #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @leaf_crash_msg, i64 0, i64 %i
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  ret void
}}

define internal void @normal_leaf(i64 %i) #0 {{
  %p = getelementptr inbounds [{n} x i8], ptr @leaf_normal_msg, i64 0, i64 %i
  %v = load i8, ptr %p, align 1
  store volatile i8 %v, ptr @sink, align 1
  ret void
}}

define internal void @crash_mid(i64 %i) #0 {{
  %a = add i64 %i, 1
  %b = mul i64 %a, 3
  %c = xor i64 %b, 5
  %d = add i64 %c, 7
  %e = xor i64 %d, 9
  %f = and i64 %e, 7
  call void @crash_leaf(i64 %f)
  ret void
}}

define internal void @normal_mid(i64 %i) #0 {{
  %a = add i64 %i, 1
  %b = mul i64 %a, 3
  %c = xor i64 %b, 5
  %d = add i64 %c, 7
  %e = xor i64 %d, 9
  %f = and i64 %e, 7
  call void @normal_leaf(i64 %f)
  ret void
}}

define internal void @debug.defaultPanic(i64 %i) #0 {{
  call void @crash_mid(i64 %i)
  ret void
}}

define i32 @main() #0 {{
  call void @debug.defaultPanic(i64 0)
  call void @normal_mid(i64 0)
  ret i32 0
}}

attributes #0 = {{ minsize nounwind }}
"""
        _, rodata_summary, _, rodata_ir = self._run_merge_then_compress_cold_rodata(ir)
        self.assertGreaterEqual(rodata_summary["excluded_auto_crash"], 1, rodata_summary)
        self.assertGreaterEqual(rodata_summary["chunks"], 1, rodata_summary)
        leaf_body = rodata_ir.split("define internal void @crash_leaf(", 1)[1].split("\n}\n", 1)[0]
        self.assertNotIn("pgso.ensure_cold_rodata.", leaf_body)
        self.assertNotIn("pgso.cold_rodata.", leaf_body)

    def test_target_and_unwind_fn_attrs_require_exact_match(self) -> None:
        def _pair_ir(attr_a: str, attr_b: str) -> str:
            return f"""
define internal i32 @fn_a(i32 %x) #0 {{
  %a = add i32 %x, 11
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = sub i32 %d, 2
  %f = xor i32 %e, 9
  %g = add i32 %f, 13
  %h = mul i32 %g, 17
  ret i32 %h
}}

define internal i32 @fn_b(i32 %x) #1 {{
  %a = add i32 %x, 22
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = sub i32 %d, 2
  %f = xor i32 %e, 9
  %g = add i32 %f, 13
  %h = mul i32 %g, 17
  ret i32 %h
}}

define i32 @main() #2 {{
  %r0 = call i32 @fn_a(i32 1)
  %r1 = call i32 @fn_b(i32 1)
  %s = add i32 %r0, %r1
  ret i32 %s
}}

attributes #0 = {{ {attr_a} }}
attributes #1 = {{ {attr_b} }}
attributes #2 = {{ minsize nounwind }}
"""

        mismatch_cases = [
            (
                "target-features-subset",
                'minsize nounwind "target-features"="+aes,+neon"',
                'minsize nounwind "target-features"="+neon"',
            ),
            (
                "target-features-present-vs-absent",
                'minsize nounwind "target-features"="+neon"',
                "minsize nounwind",
            ),
            (
                "target-cpu-mismatch",
                'minsize nounwind "target-cpu"="apple-m1"',
                'minsize nounwind "target-cpu"="generic"',
            ),
            (
                "target-cpu-present-vs-absent",
                'minsize nounwind "target-cpu"="generic"',
                "minsize nounwind",
            ),
            (
                "frame-pointer-mismatch",
                'minsize nounwind "frame-pointer"="all"',
                'minsize nounwind "frame-pointer"="non-leaf"',
            ),
            (
                "frame-pointer-present-vs-absent",
                'minsize nounwind "frame-pointer"="non-leaf"',
                "minsize nounwind",
            ),
            (
                "uwtable-async-vs-sync",
                "minsize nounwind uwtable(async)",
                "minsize nounwind uwtable(sync)",
            ),
            (
                "uwtable-present-vs-absent",
                "minsize nounwind uwtable(async)",
                "minsize nounwind",
            ),
        ]

        for label, attr_a, attr_b in mismatch_cases:
            with self.subTest(case=label):
                summary, out_ir, _ = self._run_pass(_pair_ir(attr_a, attr_b), min_insts=4)
                self.assertEqual(0, summary["merged_groups"], f"{label}: {summary}\n{out_ir}")
                self.assertNotIn("@_pgso.merged.", out_ir, label)

        matching_cases = [
            (
                "exact-match-uwtable-sync",
                'minsize nounwind uwtable(sync) "target-cpu"="generic" "target-features"="+aes,+neon" "frame-pointer"="non-leaf"',
                (
                    "uwtable(sync)",
                    '"target-cpu"="generic"',
                    '"target-features"="+aes,+neon"',
                    '"frame-pointer"="non-leaf"',
                ),
            ),
            (
                "exact-match-uwtable-async",
                'minsize nounwind uwtable(async) "target-cpu"="generic" "target-features"="+neon" "frame-pointer"="all"',
                (
                    "uwtable",
                    '"target-cpu"="generic"',
                    '"target-features"="+neon"',
                    '"frame-pointer"="all"',
                ),
            ),
        ]

        for label, attrs, expected_tokens in matching_cases:
            with self.subTest(case=label):
                summary, out_ir, _ = self._run_pass(_pair_ir(attrs, attrs), min_insts=4)
                self.assertEqual(1, summary["merged_groups"], f"{label}: {summary}")
                self.assertEqual(2, summary["merged_fns"], f"{label}: {summary}")
                merged_line = next(
                    ln for ln in out_ir.splitlines() if "define internal i32 @_pgso.merged.0(" in ln
                )
                attr_ref = merged_line.rsplit("#", 1)[-1].split()[0]
                attr_line = next(
                    ln for ln in out_ir.splitlines() if ln.startswith(f"attributes #{attr_ref} =")
                )
                for token in expected_tokens:
                    self.assertIn(token, attr_line, f"{label}: missing {token} in {attr_line}")

        partition_ir = """
define internal i32 @tf_a1(i32 %x) #0 {
  %a = add i32 %x, 11
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = sub i32 %d, 2
  %f = xor i32 %e, 9
  %g = add i32 %f, 13
  %h = mul i32 %g, 17
  ret i32 %h
}

define internal i32 @tf_a2(i32 %x) #0 {
  %a = add i32 %x, 22
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = sub i32 %d, 2
  %f = xor i32 %e, 9
  %g = add i32 %f, 13
  %h = mul i32 %g, 17
  ret i32 %h
}

define internal i32 @tf_b(i32 %x) #1 {
  %a = add i32 %x, 33
  %b = mul i32 %a, 3
  %c = xor i32 %b, 5
  %d = add i32 %c, 7
  %e = sub i32 %d, 2
  %f = xor i32 %e, 9
  %g = add i32 %f, 13
  %h = mul i32 %g, 17
  ret i32 %h
}

define i32 @main() #2 {
  %r0 = call i32 @tf_a1(i32 1)
  %r1 = call i32 @tf_a2(i32 1)
  %r2 = call i32 @tf_b(i32 1)
  %s0 = add i32 %r0, %r1
  %s1 = add i32 %s0, %r2
  %rc = and i32 %s1, 127
  ret i32 %rc
}

attributes #0 = { minsize nounwind "target-features"="+aes,+neon" }
attributes #1 = { minsize nounwind "target-features"="+neon" }
attributes #2 = { minsize nounwind }
"""
        summary, out_ir, _ = self._run_pass(partition_ir, min_insts=4)
        self.assertEqual(1, summary["merged_groups"], summary)
        self.assertEqual(2, summary["merged_fns"], summary)
        self.assertEqual(0, summary["skipped_text_mismatch"], summary)
        merged_line = next(
            ln for ln in out_ir.splitlines() if "define internal i32 @_pgso.merged.0(" in ln
        )
        attr_ref = merged_line.rsplit("#", 1)[-1].split()[0]
        attr_line = next(
            ln for ln in out_ir.splitlines() if ln.startswith(f"attributes #{attr_ref} =")
        )
        self.assertIn('"target-features"="+aes,+neon"', attr_line)
        m_tf_b = re.search(r"define internal i32 @tf_b\(.*?^\}", out_ir, re.M | re.S)
        assert m_tf_b is not None
        self.assertNotIn("_pgso.merged.", m_tf_b.group(0))


class IrMergeSimilarErrorTests(unittest.TestCase):
    def test_an_error_names_the_library_path_escaped_with_no_traceback(self) -> None:
        # The pipeline copies this script's stderr to the terminal, so a
        # missing --libllvm must not end in a traceback that prints the path raw.
        script = pathlib.Path(__file__).resolve().parents[1] / "ir_merge_similar.py"
        with tempfile.TemporaryDirectory() as tmp:
            library = pathlib.Path(tmp) / "lib\x1b]0;t\x07\u202e.so"
            result = subprocess.run(
                [sys.executable, str(script), "--libllvm", str(library), str(pathlib.Path(tmp) / "in.bc"), str(pathlib.Path(tmp) / "out.bc")],
                capture_output=True,
                text=True,
                errors="surrogateescape",
            )
        self.assertEqual(1, result.returncode)
        self.assertTrue(result.stderr.startswith("ir_merge_similar: "), result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("lib\\x1b]0;t\\x07\\u202e.so", result.stderr)
        for raw in ("\x1b", "\x07", "\u202e"):
            self.assertNotIn(raw, result.stderr)

    def test_the_path_cannot_start_a_legacy_workflow_command(self) -> None:
        # GitHub Actions reads "##[command]"
        # anywhere in a line.
        script = pathlib.Path(__file__).resolve().parents[1] / "ir_merge_similar.py"
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [sys.executable, str(script), "--libllvm", f"{tmp}/x ##[error title=forged]lib.so", f"{tmp}/in.bc", f"{tmp}/out.bc"],
                capture_output=True,
                text=True,
            )
        self.assertEqual(1, result.returncode)
        self.assertNotIn("##[", result.stderr)
        self.assertIn("x ##\\x5berror title=forged]lib.so", result.stderr)

    def test_a_line_break_in_the_path_cannot_start_a_line_of_its_own(self) -> None:
        # display_text keeps line breaks, so a path must not print a second
        # line that looks like the pipeline's own.
        script = pathlib.Path(__file__).resolve().parents[1] / "ir_merge_similar.py"
        with tempfile.TemporaryDirectory() as tmp:
            library = f"{tmp}/a\n[pgso] fake line"
            result = subprocess.run(
                [sys.executable, str(script), "--libllvm", library, f"{tmp}/in.bc", f"{tmp}/out.bc"],
                capture_output=True,
                text=True,
            )
        self.assertEqual(1, result.returncode)
        self.assertEqual(1, len(result.stderr.splitlines()), result.stderr)
        self.assertIn("a\\x0a[pgso] fake line", result.stderr)

    def test_a_path_that_is_not_utf_8_reaches_llvm_as_its_bytes(self) -> None:
        # str(path).encode() raises UnicodeEncodeError, a traceback, for a
        # path that is not UTF-8.
        from unittest import mock

        from scripts.split_opt import ir_merge_similar

        seen: list[bytes] = []

        class FakeApi:
            def __init__(self, _path: object) -> None:
                pass

            def ContextCreate(self) -> object:
                return object()

            def CreateMemoryBufferWithContentsOfFile(self, path: bytes, _buf: object, _err: object) -> int:
                seen.append(path)
                return 1

            def ContextDispose(self, _ctx: object) -> None:
                pass

        source = pathlib.Path("/tmp/in\udcff.bc")
        with mock.patch.object(ir_merge_similar, "_LlvmApi", FakeApi):
            with self.assertRaises(RuntimeError) as raised:
                ir_merge_similar.merge_similar_cold(pathlib.Path("/lib.so"), source, pathlib.Path("/tmp/out.bc"))
        self.assertEqual([b"/tmp/in\xff.bc"], seen)
        self.assertIn("cannot read", str(raised.exception))


class IrMergeSimilarJsonOutputTests(unittest.TestCase):
    def test_a_name_in_the_summary_cannot_start_a_legacy_workflow_command(self) -> None:
        # As for ir_size.py, the pipeline copies this
        # script's stdout to the CI log, and the summary can hold function
        # names from the bitcode.
        import contextlib
        import io
        from unittest import mock

        from scripts.split_opt import ir_merge_similar

        summary = {"merged": ["f ##[add-mask]secret", "g\n::error::forged ##[error]x"], "count": 2}
        stdout = io.StringIO()
        with mock.patch.object(ir_merge_similar, "merge_similar_cold", lambda *args, **kwargs: summary):
            with contextlib.redirect_stdout(stdout):
                self.assertEqual(0, ir_merge_similar.main(["--libllvm", "lib.so", "in.bc", "out.bc"]))
        shown = stdout.getvalue()
        self.assertNotIn("##[", shown)
        self.assertEqual(1, len(shown.splitlines()), shown)
        self.assertEqual(summary, json.loads(shown))


if __name__ == "__main__":
    unittest.main()
