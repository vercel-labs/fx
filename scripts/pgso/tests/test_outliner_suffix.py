from __future__ import annotations

import json
import os
import pathlib
import platform
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

from scripts.pgso import outliner_suffix
from scripts.pgso.model import PgsoError
from scripts.pgso.pipeline import (
    PipelineCancelled,
    PipelinePaths,
    emit_candidate_object,
    link_candidate,
    run_with_outliner_suffix_fallback,
)
from scripts.pgso.toolchain import Toolchain


def _find_llvm_bin() -> pathlib.Path | None:
    """Locate LLVM 22 `llvm-mc` only in `FX_PGSO_TEST_LLVM_BIN`, Homebrew, or `PATH`.

    Never searches shared temp folders such as `/tmp`.
    """
    candidates: list[pathlib.Path] = []
    if env := os.environ.get("FX_PGSO_TEST_LLVM_BIN"):
        candidates.append(pathlib.Path(env))
    candidates.extend((
        pathlib.Path("/opt/homebrew/opt/llvm@22/bin"),
        pathlib.Path("/usr/local/opt/llvm@22/bin"),
    ))
    if found := shutil.which("llvm-mc"):
        candidates.append(pathlib.Path(found).parent)
    for root in candidates:
        if (root / "llvm-mc").is_file():
            return root
    return None


LLVM_BIN = _find_llvm_bin()


class OutlinerSuffixUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_rejects_interior_label_cond_branch_literal_load_unknown_op_cfi_prolog_and_loh(self) -> None:
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_11
\tbl _OUTLINED_FUNCTION_21
\tbl _OUTLINED_FUNCTION_31
\tbl _OUTLINED_FUNCTION_41
\tbl _OUTLINED_FUNCTION_51
\tbl _OUTLINED_FUNCTION_61
\tbl _OUTLINED_FUNCTION_71
\tbl _OUTLINED_FUNCTION_81
\tbl _OUTLINED_FUNCTION_91
\tbl _OUTLINED_FUNCTION_PROLOG_x19x20
\tadrp x8, _OUTLINED_FUNCTION_81@PAGE
\tret
_OUTLINED_FUNCTION_10:
\tmov x0, #1
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_11:
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_20:
\tmov x0, #9
LBB0_1:
\tadd x3, x3, #4
\tmov w4, #5
\tret
_OUTLINED_FUNCTION_21:
\tadd x3, x3, #4
\tmov w4, #5
\tret
_OUTLINED_FUNCTION_30:
\tcbz x0, LBB1_1
\tadd x5, x5, #6
\tmov w6, #7
\tret
LBB1_1:
\tret
_OUTLINED_FUNCTION_31:
\tadd x5, x5, #6
\tmov w6, #7
\tret
_OUTLINED_FUNCTION_40:
\tmov x0, #11
\tldr x7, LCPI0_0
\tret
_OUTLINED_FUNCTION_41:
\tldr x7, LCPI0_0
\tret
_OUTLINED_FUNCTION_50:
\tmov x0, #12
\tunknown_fake_op x1, x2
\tmov w2, #9
\tret
_OUTLINED_FUNCTION_51:
\tunknown_fake_op x1, x2
\tmov w2, #9
\tret
_OUTLINED_FUNCTION_60:
\t.cfi_startproc
\tstp x29, x30, [sp, #-16]!
\t.cfi_def_cfa_offset 16
\tadd x8, x8, #8
\tmov w9, #10
\tret
\t.cfi_endproc
_OUTLINED_FUNCTION_61:
\tadd x8, x8, #8
\tmov w9, #10
\tret
_OUTLINED_FUNCTION_70:
\tmov x0, #13
Lloh0:
\tadrp x10, _g_sym@PAGE
Lloh1:
\tadd x10, x10, _g_sym@PAGEOFF
\tret
_OUTLINED_FUNCTION_71:
\tadrp x10, _g_sym@PAGE
\tadd x10, x10, _g_sym@PAGEOFF
\tret
_OUTLINED_FUNCTION_81:
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_91:
\tadd x1, x1, #2
\tmov w2, #3
\tret
_OUTLINED_FUNCTION_PROLOG_x19x20:
\tadd x1, x1, #2
\tmov w2, #3
\tret
\t.loh AdrpAdd Lloh0, Lloh1
.subsections_via_symbols
"""
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(
            in_asm,
            out_asm,
            is_macos=True,
            order_symbols={"_OUTLINED_FUNCTION_91"},
        )
        rewritten = out_asm.read_text(encoding="utf-8")
        self.assertEqual(1, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_10+4\n", rewritten)
        for blocked in (
            "_OUTLINED_FUNCTION_21",
            "_OUTLINED_FUNCTION_31",
            "_OUTLINED_FUNCTION_41",
            "_OUTLINED_FUNCTION_51",
            "_OUTLINED_FUNCTION_61",
            "_OUTLINED_FUNCTION_71",
            "_OUTLINED_FUNCTION_81",
            "_OUTLINED_FUNCTION_91",
            "_OUTLINED_FUNCTION_PROLOG_x19x20",
        ):
            self.assertIn(f"\tbl {blocked}\n", rewritten, f"{blocked} must not be redirected")

    def test_chained_suffixes_resolve_to_one_hop_and_forbid_cycles(self) -> None:
        asm = """\
\t.section .text.caller,"ax",@progbits
caller:
\tbl OUTLINED_FUNCTION_1
\tbl OUTLINED_FUNCTION_2
\tbl OUTLINED_FUNCTION_3
\tret
\t.section .text.OUTLINED_FUNCTION_3,"ax",@progbits
OUTLINED_FUNCTION_3:
\tmov x0, #1
\tmov x1, #2
\tmov x2, #3
\tret
.Lfunc_end_3:
\t.size OUTLINED_FUNCTION_3, .Lfunc_end_3-OUTLINED_FUNCTION_3
\t.section .text.OUTLINED_FUNCTION_2,"ax",@progbits
OUTLINED_FUNCTION_2:
\tmov x1, #2
\tmov x2, #3
\tret
.Lfunc_end_2:
\t.size OUTLINED_FUNCTION_2, .Lfunc_end_2-OUTLINED_FUNCTION_2
\t.section .text.OUTLINED_FUNCTION_1,"ax",@progbits
OUTLINED_FUNCTION_1:
\tmov x2, #3
\tret
.Lfunc_end_1:
\t.size OUTLINED_FUNCTION_1, .Lfunc_end_1-OUTLINED_FUNCTION_1
"""
        in_asm = self.root / "chain.s"
        out_asm = self.root / "chain_out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=False)
        out_text = out_asm.read_text(encoding="utf-8")
        self.assertEqual(2, summary["rewritten_helpers"])
        self.assertIn("\tbl OUTLINED_FUNCTION_3+8\n", out_text)
        self.assertIn("\tbl OUTLINED_FUNCTION_3+4\n", out_text)
        self.assertNotIn("OUTLINED_FUNCTION_2+", out_text)

    @unittest.skipUnless(LLVM_BIN is not None, "llvm-mc not installed")
    def test_macos_cold_func_with_quoted_hex_escaped_name_gets_n_desc_0x400(self) -> None:
        ir = """\
target triple = "aarch64-apple-macosx15.0.0-unknown"
define private void @"mod.Tag.@\\22union\\22.slash\\5Cend"() #0 {
  ret void
}
define internal void @cold_internal() #0 {
  ret void
}
define void @warm_fn() #1 {
  ret void
}
attributes #0 = { cold minsize "target-cpu"="apple-m1" }
attributes #1 = { "target-cpu"="apple-m1" }
"""
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
"l_mod.Tag.@\\"union\\".slash\\\\end":
\tret
_cold_internal:
\tret
_warm_fn:
\tret
\t.globl _cold_alias
_cold_alias = _cold_internal
.subsections_via_symbols
"""
        ir_path = self.root / "mod.ll"
        in_asm = self.root / "mod.s"
        out_asm = self.root / "mod_out.s"
        out_obj = self.root / "mod_out.o"
        ir_path.write_text(ir, encoding="utf-8")
        in_asm.write_text(asm, encoding="utf-8")

        summary = outliner_suffix.rewrite_assembly(
            in_asm,
            out_asm,
            is_macos=True,
            ir_path=ir_path,
        )
        self.assertEqual(2, summary["cold_func_descs"])
        expected_cold = set(summary["expected_cold_symbols"])
        self.assertEqual(
            {'l_mod.Tag.@"union".slash\\end', "_cold_internal", "_cold_alias"},
            expected_cold,
        )
        subprocess.run(
            [
                str(LLVM_BIN / "llvm-mc"),
                "-triple=aarch64-apple-macosx15.0.0-unknown",
                "-mcpu=apple-m1",
                "-filetype=obj",
                str(out_asm),
                "-o",
                str(out_obj),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        cold_syms = outliner_suffix.read_macho_cold_symbols(out_obj)
        self.assertEqual(expected_cold, cold_syms)
        outliner_suffix.verify_macho_cold_symbols(out_obj, expected=expected_cold)
        with self.assertRaises(outliner_suffix.OutlinerSuffixError):
            outliner_suffix.verify_macho_cold_symbols(out_obj, expected={"_cold_internal"})

    def test_unmappable_cold_ir_function_triggers_local_fallback_in_link_candidate(self) -> None:
        paths = PipelinePaths.create(self.root / "local-fb")
        paths.profile_use_bitcode.write_bytes(b"bc")
        ir_text = (
            'target triple = "aarch64-apple-macosx15.0.0-unknown"\n'
            'define internal void @missing_cold() #0 {\n  ret void\n}\n'
            'attributes #0 = { cold "target-cpu"="apple-m1" }\n'
        )
        asm_text = "\t.section __TEXT,__text,regular,pure_instructions\n_other:\n\tret\n.subsections_via_symbols\n"
        actions: list[str] = []

        def write_tool(name: str, body: str) -> pathlib.Path:
            p = self.root / name
            p.write_text(f"#!/usr/bin/env python3\n{body}\n", encoding="utf-8")
            p.chmod(0o755)
            return p

        opt = write_tool(
            "opt",
            f"import pathlib, sys\npathlib.Path(sys.argv[sys.argv.index('-o')+1]).write_text({ir_text!r})",
        )
        llc = write_tool(
            "llc",
            f"import pathlib, sys\n"
            f"out = pathlib.Path(sys.argv[sys.argv.index('-o')+1])\n"
            f"if '-filetype=asm' in sys.argv:\n"
            f"    out.write_text({asm_text!r})\n"
            f"else:\n"
            f"    out.write_bytes(b'FALLBACK_OBJ')\n",
        )
        mc = write_tool("llvm-mc", "import sys; sys.exit(99)")
        platform = types.SimpleNamespace(
            prepare_candidate_bitcode=lambda _t, _p: None,
            candidate_object_flags=lambda _p: (),
            candidate_link_accepts_branch_addends=lambda _p: True,
            link_candidate_binary=lambda _t, p: actions.append(p.profile_use_object.read_bytes().decode()),
        )
        tc = Toolchain(
            zig=opt, llvm_bin=self.root, opt=opt, llc=llc, llvm_mc=mc,
            llvm_profdata=opt, llvm_ar=opt, llvm_nm=opt, llvm_link=opt,
            llvm_split=opt, clang=opt, libllvm=opt, ir_size=opt,
            platform=platform, tools=None, profile_runtime=opt,
            zig_version="0.17.1", llvm_version="22.1.8",
            target="aarch64-macos", host_arch="arm64",
        )
        link_candidate(tc, paths, require_release_safe_evidence=False)
        self.assertEqual(["FALLBACK_OBJ"], actions)
        rec = json.loads((paths.logs / "outliner-suffix.json").read_text(encoding="utf-8"))
        self.assertTrue(rec["fallback"])
        self.assertFalse(rec["applied"])
        self.assertIn("missing_cold", rec["fallback_reason"])

    def test_downstream_fallback_rebuilds_once_and_propagates_cancellation(self) -> None:
        paths = PipelinePaths.create(self.root / "fb")
        calls: list[bool] = []

        def flaky(enable: bool) -> str:
            calls.append(enable)
            if enable:
                _applied_record(paths.logs)
                raise PgsoError("apple ld rejected addend")
            return "recovered"

        self.assertEqual("recovered", run_with_outliner_suffix_fallback(paths, flaky))
        self.assertEqual([True, False], calls)
        rec = json.loads((paths.logs / "outliner-suffix.json").read_text(encoding="utf-8"))
        self.assertTrue(rec["fallback"])
        self.assertFalse(rec["applied"])
        self.assertIn("apple ld rejected addend", rec["fallback_reason"])

        cancel_calls: list[bool] = []

        def cancelled(enable: bool) -> str:
            cancel_calls.append(enable)
            _applied_record(paths.logs)
            raise PipelineCancelled("stopped")

        with self.assertRaises(PipelineCancelled):
            run_with_outliner_suffix_fallback(paths, cancelled)
        self.assertEqual([True], cancel_calls)

        # _record_outliner_suffix_fallback must propagate PipelineCancelled even when write_text fails.
        from scripts.pgso import pipeline as pgso_pipeline

        with (
            mock.patch.object(pgso_pipeline, "write_text", side_effect=PipelineCancelled("cancelled")),
            self.assertRaises(PipelineCancelled),
        ):
            pgso_pipeline._record_outliner_suffix_fallback(paths, "test reason")

    def test_macos_runtime_probe_never_passes_candidate_object(self) -> None:
        from scripts.pgso import macos, platforms

        paths = PipelinePaths.create(self.root / "mac-probe")
        paths.profile_use_object.write_bytes(b"candidate-obj")
        paths.profile_use_ir.write_text("", encoding="utf-8")
        paths.merged_profile.write_bytes(b"profile")
        paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
        paths.control_binary.write_bytes(b"control")
        runtime = self.root / "libcompiler_rt.a"
        runtime.write_bytes(b"archive")
        sdk_dir = self.root / "darwin-sdk"
        sdk_dir.mkdir()
        (sdk_dir / "libSystem.tbd").write_text("targets: [ arm64-macos ]\n", encoding="utf-8")

        def write_tool(name: str, body: str) -> pathlib.Path:
            tool = self.root / name
            tool.write_text(f"#!/usr/bin/env python3\n{body}\n", encoding="utf-8")
            tool.chmod(0o755)
            return tool

        stub_seen_path = self.root / "stub_argv.json"
        probe_seen_path = self.root / "probe_argv.json"
        ld_seen_path = self.root / "ld_argv.json"
        zig = write_tool(
            "zig-mock",
            f"import json, pathlib, sys\n"
            f"if '-c' in sys.argv:\n"
            f"    pathlib.Path({str(stub_seen_path)!r}).write_text(json.dumps(sys.argv[1:]))\n"
            f"    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'stub-obj')\n"
            f"    sys.exit(0)\n"
            f"pathlib.Path({str(probe_seen_path)!r}).write_text(json.dumps(sys.argv[1:]))\n"
            f"if {str(paths.profile_use_object)!r} in sys.argv:\n"
            f"    sys.stderr.write('error: ARM64_RELOC_ADDEND followed by ARM64_RELOC_BRANCH26\\n')\n"
            f"    sys.exit(1)\n"
            f"print('zig ld -platform_version macos 15.0.0 27.0 {runtime}')\n",
        )
        otool = write_tool(
            "otool-mock",
            "print('Load command 0\\n  cmd LC_BUILD_VERSION\\n  platform 1\\n  minos 15.0\\n  sdk 27.0\\n"
            "Load command 1\\n  cmd LC_MAIN\\n  stacksize 1000000\\n')",
        )
        ar = write_tool(
            "ar-mock",
            "import pathlib, sys\n"
            "if sys.argv[1] == 't': print('compiler_rt_zcu.o')\n"
            "elif sys.argv[1] == 'x': pathlib.Path('compiler_rt_zcu.o').write_bytes(b'rt')\n",
        )
        profdata = write_tool(
            "profdata-mock",
            "import pathlib, sys\npathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text('# Ordered 1 functions\\n# fx\\nmain\\n')",
        )
        nm = write_tool("nm-mock", "print('_main T 0 0')")
        link_map = f"# Object files:\n[ 1] {paths.profile_use_object}\n# Sections:\n0x1000 0x8 __TEXT __text\n# Symbols:\n0x1000 0x8 [ 1] _main\n"
        apple_ld = write_tool(
            "ld-mock",
            f"import json, pathlib, sys\n"
            f"pathlib.Path({str(ld_seen_path)!r}).write_text(json.dumps(sys.argv[1:]))\n"
            f"pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'linked')\n"
            f"pathlib.Path(sys.argv[sys.argv.index('-map') + 1]).write_text({link_map!r})\n",
        )
        noop = write_tool("noop-mock", "pass")
        tools = types.SimpleNamespace(
            apple_ld=apple_ld, apple_ld_version="ld64-test", otool=otool, strip=noop, codesign=noop,
            sdk=sdk_dir, sdk_version="15.5", zig_darwin_sdk=sdk_dir, zig_sdk_version="27.0",
        )
        tc = Toolchain(
            zig=zig, llvm_bin=self.root, opt=noop, llc=noop, llvm_mc=noop,
            llvm_profdata=profdata, llvm_ar=ar, llvm_nm=nm, llvm_link=noop,
            llvm_split=noop, clang=noop, libllvm=noop, ir_size=noop,
            platform=platforms.for_target("aarch64-macos"), tools=tools, profile_runtime=noop,
            zig_version="0.17.1", llvm_version="22.1.8",
            target="aarch64-macos", host_arch="arm64",
        )
        self.assertNotIn(str(paths.profile_use_object), macos.candidate_runtime_probe_argv(tc, paths))
        macos._link_temporal_candidate(tc, paths)
        stub_argv = json.loads(stub_seen_path.read_text(encoding="utf-8"))
        probe_argv = json.loads(probe_seen_path.read_text(encoding="utf-8"))
        ld_argv = json.loads(ld_seen_path.read_text(encoding="utf-8"))
        self.assertIn("-c", stub_argv)
        self.assertIn(str(paths.candidate / "runtime-probe.c"), stub_argv)
        self.assertIn(str(paths.candidate / "runtime-probe.o"), stub_argv)
        self.assertNotIn(str(paths.profile_use_object), probe_argv)
        self.assertIn(str(paths.profile_use_object), ld_argv)
        self.assertFalse((paths.candidate / "runtime-probe.c").exists())
        self.assertFalse((paths.candidate / "runtime-probe.o").exists())

    def test_macos_link_path_accepts_addend_branch26_object_without_fallback(self) -> None:
        from scripts.pgso import macos, platforms

        llvm_bin = _find_llvm_bin()
        zig_bin = shutil.which("zig")
        if llvm_bin is None or zig_bin is None:
            self.skipTest("real LLVM 22 llvm-mc and zig are required for ARM64_RELOC_ADDEND probe test")

        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
\t.globl _main
_main:
\tstp x29, x30, [sp, #-16]!
\tbl _OUTLINED_FUNCTION_1
\tmov w0, #0
\tldp x29, x30, [sp], #16
\tret
_OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tret
\t; -- End function
_OUTLINED_FUNCTION_1:
\tmov x1, #5
\tret
\t; -- End function
.subsections_via_symbols
"""
        paths = PipelinePaths.create(self.root / "mac-addend")
        raw_s = self.root / "addend_raw.s"
        rew_s = self.root / "addend_rew.s"
        raw_s.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(raw_s, rew_s, is_macos=True)
        self.assertEqual(1, summary["rewritten_helpers"])
        subprocess.run(
            [
                str(llvm_bin / "llvm-mc"),
                "-triple=aarch64-apple-macosx15.0.0",
                "-mcpu=apple-m1",
                "-filetype=obj",
                str(rew_s),
                "-o",
                str(paths.profile_use_object),
            ],
            check=True,
            capture_output=True,
        )

        # Directly probing the rewritten object with real `zig cc -###` reproduces the zld error.
        direct = subprocess.run(
            [
                zig_bin, "cc", "-###", "-target", "aarch64-macos", "-O2",
                "-Wl,-dead_strip", "-s", str(paths.profile_use_object),
                "-o", str(paths.candidate_binary), "-lc",
            ],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(0, direct.returncode)
        self.assertIn("ARM64_RELOC_ADDEND", direct.stderr)

        # Read the real zig platform/SDK version so our stub contract matches the host zig.
        zig_probe_stub = self.root / "check_ver.c"
        zig_probe_stub.write_text("int main(void) { return 0; }\n", encoding="utf-8")
        zig_probe_obj = self.root / "check_ver.o"
        subprocess.run([zig_bin, "cc", "-c", "-target", "aarch64-macos", "-O2", str(zig_probe_stub), "-o", str(zig_probe_obj)], check=True)
        ver_out = subprocess.run(
            [zig_bin, "cc", "-###", "-target", "aarch64-macos", "-O2", "-Wl,-dead_strip", "-s", str(zig_probe_obj), "-o", str(self.root / "v"), "-lc"],
            check=True, capture_output=True, text=True,
        )
        import re as _re
        m_pv = _re.search(r"-platform_version macos (\d+(?:\.\d+)+) (\d+(?:\.\d+)+)", ver_out.stdout + "\n" + ver_out.stderr)
        self.assertIsNotNone(m_pv)
        minos, sdk_ver = m_pv.group(1), m_pv.group(2)

        paths.merged_profile.write_bytes(b"profile")
        paths.profile_use_ir.write_text("", encoding="utf-8")
        paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
        paths.control_binary.write_bytes(b"control")
        sdk_dir = self.root / "darwin-sdk2"
        sdk_dir.mkdir()
        (sdk_dir / "libSystem.tbd").write_text("targets: [ arm64-macos ]\n", encoding="utf-8")

        def write_tool(name: str, body: str) -> pathlib.Path:
            tool = self.root / name
            tool.write_text(f"#!/usr/bin/env python3\n{body}\n", encoding="utf-8")
            tool.chmod(0o755)
            return tool

        otool = write_tool(
            "otool-real",
            f"print('Load command 0\\n  cmd LC_BUILD_VERSION\\n  platform 1\\n  minos {minos}\\n  sdk {sdk_ver}\\n"
            f"Load command 1\\n  cmd LC_MAIN\\n  stacksize 1000000\\n')",
        )
        profdata = write_tool(
            "profdata-real",
            "import pathlib, sys\npathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text('# Ordered 1 functions\\n# fx\\nmain\\n')",
        )
        link_map = f"# Object files:\n[ 1] {paths.profile_use_object}\n# Sections:\n0x1000 0x10 __TEXT __text\n# Symbols:\n0x1000 0x10 [ 1] _main\n"
        apple_ld = write_tool(
            "ld-real",
            f"import pathlib, sys\n"
            f"assert {str(paths.profile_use_object)!r} in sys.argv\n"
            f"pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'linked')\n"
            f"pathlib.Path(sys.argv[sys.argv.index('-map') + 1]).write_text({link_map!r})\n",
        )
        noop = write_tool("noop-real", "pass")
        tools = types.SimpleNamespace(
            apple_ld=apple_ld, apple_ld_version="ld64-test", otool=otool, strip=noop, codesign=noop,
            sdk=sdk_dir, sdk_version="15.5", zig_darwin_sdk=sdk_dir, zig_sdk_version=sdk_ver,
        )
        tc = Toolchain(
            zig=pathlib.Path(zig_bin), llvm_bin=llvm_bin, opt=noop, llc=noop, llvm_mc=llvm_bin / "llvm-mc",
            llvm_profdata=profdata, llvm_ar=llvm_bin / "llvm-ar", llvm_nm=llvm_bin / "llvm-nm",
            llvm_link=noop, llvm_split=noop, clang=noop, libllvm=noop, ir_size=noop,
            platform=platforms.for_target("aarch64-macos"), tools=tools, profile_runtime=noop,
            zig_version="0.17.1", llvm_version="22.1.8",
            target="aarch64-macos", host_arch="arm64",
        )
        # Must succeed through real `zig cc -###` without raising or falling back.
        macos._link_temporal_candidate(tc, paths)
        self.assertTrue(paths.candidate_binary.is_file())
        self.assertFalse((paths.candidate / "runtime-probe.c").exists())
        self.assertFalse((paths.candidate / "runtime-probe.o").exists())

    def test_discovery_never_uses_shared_temp_folder(self) -> None:
        shared = {pathlib.Path("/tmp"), pathlib.Path("/var/tmp"), pathlib.Path(tempfile.gettempdir())}
        with (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(pathlib.Path, "is_file", return_value=True),
            mock.patch.object(shutil, "which", return_value=None),
        ):
            found = _find_llvm_bin()
        if found is not None:
            self.assertFalse(set(found.parents) & shared, f"discovery picked {found} inside shared temp folder")
        with (
            mock.patch.dict(os.environ, {"FX_PGSO_TEST_LLVM_BIN": "/opt/example-llvm/bin"}, clear=True),
            mock.patch.object(pathlib.Path, "is_file", return_value=True),
            mock.patch.object(shutil, "which", return_value=None),
        ):
            self.assertEqual(pathlib.Path("/opt/example-llvm/bin"), _find_llvm_bin())

    def test_rejects_interior_alignment_and_elf_semicolon_separators(self) -> None:
        asm = """\
\t.section .text.caller,"ax",@progbits
caller:
\tbl OUTLINED_FUNCTION_11
\tbl OUTLINED_FUNCTION_21
\tbl OUTLINED_FUNCTION_31
\tmov x9, #0 ; adrp x0, OUTLINED_FUNCTION_31
\tret
\t.section .text.OUTLINED_FUNCTION_10,"ax",@progbits
OUTLINED_FUNCTION_10:
\tadd x0, x0, #1
\t.p2align 4
\tadd x0, x0, #999
\tmov x1, #5
\tret
\t.size OUTLINED_FUNCTION_10, .-OUTLINED_FUNCTION_10
\t.section .text.OUTLINED_FUNCTION_11,"ax",@progbits
OUTLINED_FUNCTION_11:
\tmov x1, #5
\tret
\t.size OUTLINED_FUNCTION_11, .-OUTLINED_FUNCTION_11
\t.section .text.OUTLINED_FUNCTION_20,"ax",@progbits
OUTLINED_FUNCTION_20:
\tadd x0, x0, #1 ; add x0, x0, #777
\tmov x2, #6
\tret
\t.size OUTLINED_FUNCTION_20, .-OUTLINED_FUNCTION_20
\t.section .text.OUTLINED_FUNCTION_21,"ax",@progbits
OUTLINED_FUNCTION_21:
\tmov x2, #6
\tret
\t.size OUTLINED_FUNCTION_21, .-OUTLINED_FUNCTION_21
\t.section .text.OUTLINED_FUNCTION_30,"ax",@progbits
OUTLINED_FUNCTION_30:
\tmov x3, #1
\tmov x4, #7
\tret
\t.size OUTLINED_FUNCTION_30, .-OUTLINED_FUNCTION_30
\t.section .text.OUTLINED_FUNCTION_31,"ax",@progbits
OUTLINED_FUNCTION_31:
\tmov x4, #7
\tret
\t.size OUTLINED_FUNCTION_31, .-OUTLINED_FUNCTION_31
"""
        in_asm = self.root / "elf_edge.s"
        out_asm = self.root / "elf_edge_out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=False)
        self.assertEqual(0, summary["rewritten_helpers"])
        out_text = out_asm.read_text(encoding="utf-8")
        for blocked in ("OUTLINED_FUNCTION_11", "OUTLINED_FUNCTION_21", "OUTLINED_FUNCTION_31"):
            self.assertIn(f"\tbl {blocked}\n", out_text)

    def test_skips_available_externally_cold_ir_definitions(self) -> None:
        ir_path = self.root / "avail.ll"
        ir_path.write_text(
            'define available_externally void @avail_cold() #0 {\n  ret void\n}\n'
            'define internal void @real_cold() #0 {\n  ret void\n}\n'
            'attributes #0 = { cold }\n',
            encoding="utf-8",
        )
        self.assertEqual({"_real_cold"}, outliner_suffix.parse_ir_cold_symbols(ir_path))

    def test_byte_safe_io_preserves_non_utf8_bytes_verbatim(self) -> None:
        raw_lines = [
            b'\t.section .text.caller,"ax",@progbits\n',
            b'caller:\n',
            b'\tbl OUTLINED_FUNCTION_1\n',
            b'\tret\n',
            b'\t.section .text.OUTLINED_FUNCTION_0,"ax",@progbits\n',
            b'OUTLINED_FUNCTION_0:\n',
            b'\tadd x0, x0, #1\n',
            b'\tmov x1, #5\n',
            b'\tret\n',
            b'\t.size OUTLINED_FUNCTION_0, .-OUTLINED_FUNCTION_0\n',
            b'\t.section .text.OUTLINED_FUNCTION_1,"ax",@progbits\n',
            b'OUTLINED_FUNCTION_1:\n',
            b'\tmov x1, #5\n',
            b'\tret\n',
            b'\t.size OUTLINED_FUNCTION_1, .-OUTLINED_FUNCTION_1\n',
            b'\t.section .rodata.raw,"a",@progbits\n',
            b'"sym_\xee_raw":\n',
            b'\t.asciz "raw_\xee\xaa\xff_bytes"\r\n',
            b'\t.asciz "nel_\x85\tbl OUTLINED_FUNCTION_2\x85.subsections_via_symbols\x0b\x0c\x1c\x1d\x1e"\n',
            b'\t.byte\t238                             // \xee\n',
            b'\t.byte\t170                             // \xaa\n',
        ]
        in_asm = self.root / "non_utf8.s"
        out_asm = self.root / "non_utf8_out.s"
        in_asm.write_bytes(b"".join(raw_lines))
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=False)
        self.assertEqual(1, summary["rewritten_helpers"])
        self.assertEqual(1, summary["rewritten_call_sites"])
        expected_lines = list(raw_lines)
        expected_lines[2] = b"\tbl OUTLINED_FUNCTION_0+4\n"
        self.assertEqual(b"".join(expected_lines), out_asm.read_bytes())

        # Mentioning an outlined name inside a 0x85-containing .asciz refuses it instead of corrupting the string.
        refuse_in = self.root / "nel_refuse.s"
        refuse_out = self.root / "nel_refuse_out.s"
        refuse_bytes = b"".join(raw_lines).replace(b"OUTLINED_FUNCTION_2", b"OUTLINED_FUNCTION_1")
        refuse_in.write_bytes(refuse_bytes)
        refuse_summary = outliner_suffix.rewrite_assembly(refuse_in, refuse_out, is_macos=False)
        self.assertEqual(0, refuse_summary["rewritten_helpers"])
        self.assertEqual(refuse_bytes, refuse_out.read_bytes())

        # Byte 0x85 inside UTF-8 (Å = \C3\85, ★ = \E2\98\85) or raw symbols must not split lines.
        ir_path = self.root / "nel_cold.ll"
        ir_path.write_bytes(
            b'define internal void @"\\C3\\85ngstr\\C3\\B6m_cold"() #0 {\n  ret void\n}\n'
            b'define internal void @"\\E2\\98\\85_cold"() #0 {\n  ret void\n}\n'
            b'define internal void @"raw_\\85_cold"() #0 {\n  ret void\n}\n'
            b'attributes #0 = { cold }\n'
        )
        mac_in = self.root / "nel_mac.s"
        mac_out = self.root / "nel_mac_out.s"
        mac_in.write_bytes(
            b'\t.section __TEXT,__text,regular,pure_instructions\n'
            b'"_\xc3\x85ngstr\xc3\xb6m_cold":\n\tret\n'
            b'"_\xe2\x98\x85_cold":\n\tret\n'
            b'"_raw_\x85_cold":\n\tret\n'
            b'\t.asciz "a\x85.subsections_via_symbols\x85b"\n'
            b'.subsections_via_symbols\n'
        )
        mac_summary = outliner_suffix.rewrite_assembly(
            mac_in, mac_out, is_macos=True, ir_path=ir_path, apply_rewrites=False,
        )
        self.assertEqual(3, mac_summary["cold_func_descs"])
        mac_bytes = mac_out.read_bytes()
        self.assertIn(b'\t.asciz "a\x85.subsections_via_symbols\x85b"\n', mac_bytes)
        self.assertTrue(mac_bytes.endswith(b".subsections_via_symbols\n"))

    def test_local_fallback_catches_non_pgso_exceptions_and_propagates_cancel(self) -> None:
        for exc_name, exc in (
            ("UnicodeDecodeError", UnicodeDecodeError("utf-8", b"\xee", 0, 1, "invalid continuation byte")),
            ("ValueError", ValueError("corrupt assembly line")),
            ("OSError", OSError("transient read error")),
        ):
            with self.subTest(exc=exc_name):
                paths = PipelinePaths.create(self.root / f"fb_{exc_name}", selector="file_index")
                paths.profile_use_ir.write_text(
                    'target triple = "aarch64-unknown-linux-musl"\n',
                    encoding="utf-8",
                )
                tc = types.SimpleNamespace(
                    target="aarch64-linux",
                    llc=pathlib.Path("/usr/bin/llc"),
                    llvm_mc=pathlib.Path("/usr/bin/llvm-mc"),
                    platform=types.SimpleNamespace(
                        candidate_object_flags=lambda _p: (),
                        candidate_link_accepts_branch_addends=lambda _p: True,
                    ),
                )
                seen_argv: list[tuple[str, ...]] = []

                def fake_run(argv: tuple[str, ...], **kwargs: object) -> None:
                    seen_argv.append(tuple(argv))
                    out_path = pathlib.Path(argv[-1])
                    out_path.parent.mkdir(parents=True, exist_ok=True)
                    out_path.write_bytes(b"\x7fELF" if "-filetype=obj" in argv else b"stub:\n\tret\n")

                with (
                    mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_run),
                    mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=exc),
                ):
                    emit_candidate_object(tc, paths, production_flags=True)

                self.assertTrue(paths.profile_use_object.is_file())
                self.assertEqual(2, len(seen_argv))
                self.assertIn("-filetype=asm", seen_argv[0])
                self.assertIn("-filetype=obj", seen_argv[1])
                rec = json.loads((paths.logs / "outliner-suffix.json").read_text(encoding="utf-8"))
                self.assertFalse(rec["applied"])
                self.assertTrue(rec["fallback"])
                self.assertIn(exc_name, rec["fallback_reason"])
                self.assertIn(str(exc), rec["fallback_reason"])

        # PipelineCancelled and KeyboardInterrupt must still propagate.
        for fatal in (PipelineCancelled("stop"), KeyboardInterrupt("ctrl-c")):
            with self.subTest(fatal=type(fatal).__name__):
                paths = PipelinePaths.create(self.root / f"fatal_{type(fatal).__name__}", selector="file_index")
                paths.profile_use_ir.write_text(
                    'target triple = "aarch64-unknown-linux-musl"\n',
                    encoding="utf-8",
                )
                tc = types.SimpleNamespace(
                    target="aarch64-linux",
                    llc=pathlib.Path("/usr/bin/llc"),
                    llvm_mc=pathlib.Path("/usr/bin/llvm-mc"),
                    platform=types.SimpleNamespace(
                        candidate_object_flags=lambda _p: (),
                        candidate_link_accepts_branch_addends=lambda _p: True,
                    ),
                )

                def fake_asm(argv: tuple[str, ...], **kwargs: object) -> None:
                    pathlib.Path(argv[-1]).write_bytes(b"stub:\n\tret\n")

                with (
                    mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_asm),
                    mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=fatal),
                    self.assertRaises(type(fatal)),
                ):
                    emit_candidate_object(tc, paths, production_flags=True)


def _macho_object(symbols: list[tuple[str, int, int]]) -> bytes:
    """A 64-bit arm64 `MH_OBJECT` with one `LC_SYMTAB` that lists
    `(name, n_type, n_desc)` for each symbol."""
    strtab = b"\x00"
    entries = b""
    for name, n_type, n_desc in symbols:
        entries += struct.pack("<IBBHQ", len(strtab), n_type, 1, n_desc, 0)
        strtab += name.encode("latin-1") + b"\x00"
    header_size, symtab_size = 32, 24
    symoff = header_size + symtab_size
    stroff = symoff + len(entries)
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 1, 1, symtab_size, 0, 0)
    symtab = struct.pack("<IIIIII", 2, symtab_size, symoff, len(symbols), stroff, len(strtab))
    return header + symtab + entries + strtab


def _write_tool(root: pathlib.Path, name: str, body: str) -> pathlib.Path:
    path = root / name
    path.write_text(f"#!/usr/bin/env python3\n{body}\n", encoding="utf-8")
    path.chmod(0o755)
    return path


def _applied_record(logs: pathlib.Path) -> None:
    (logs / "outliner-suffix.json").write_text(
        json.dumps({"applied": True, "fallback": False, "rewritten_helpers": 1}) + "\n",
        encoding="utf-8",
    )


class OutlinerSuffixParserFollowUpTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-parse-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def rewrite(self, asm: str, *, is_macos: bool, **kwargs: object) -> tuple[dict[str, object], str]:
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=is_macos, **kwargs)
        return summary, out_asm.read_text(encoding="utf-8")

    def test_cold_ir_names_follow_the_parameter_list_not_the_last_paren(self) -> None:
        ir_path = self.root / "cold.ll"
        ir_path.write_text(
            'define internal %"core.Wrap(@import(\\22std\\22))" @actual_target() #0 {\n'
            "define internal void @cold_comdat() #0 comdat($foo) {\n"
            "define internal void @cold_mem() cold memory(none) {\n"
            'define internal void @"weird(name"(ptr byval(%T) align 8 %0, ptr "x)y" %1) #0 section "a)b" {\n'
            "define internal void @warm_mem() #1 memory(none) {\n"
            'define internal void @warm_section() #1 section "cold" {\n'
            "attributes #0 = { cold }\n"
            "attributes #1 = { nounwind }\n",
            encoding="utf-8",
        )
        self.assertEqual(
            {"_actual_target", "_cold_comdat", "_cold_mem", "_weird(name"},
            outliner_suffix.parse_ir_cold_symbols(ir_path),
        )

    def test_an_unparseable_ir_define_fails_closed(self) -> None:
        for line in (
            "define internal void garbage\n",
            "define internal void @open_params(i32 %0 #0 {\n",
            'define internal void @"unterminated() #0 {\n',
        ):
            with self.subTest(line=line):
                ir_path = self.root / "bad.ll"
                ir_path.write_text(line + "attributes #0 = { cold }\n", encoding="utf-8")
                with self.assertRaises(outliner_suffix.OutlinerSuffixError):
                    outliner_suffix.parse_ir_cold_symbols(ir_path)

    def test_macho_cold_symbols_skip_debugging_stab_entries(self) -> None:
        obj = self.root / "stab.o"
        n_sect_ext, n_fun_stab = 0x0F, 0x24
        obj.write_bytes(_macho_object([
            ("_cold", n_sect_ext, 0x0400),
            ("_stab_with_cold_bit", n_fun_stab, 0x0400),
            ("_warm", n_sect_ext, 0),
        ]))
        self.assertEqual({"_cold"}, outliner_suffix.read_macho_cold_symbols(obj))

        bad_strx = bytearray(_macho_object([("_cold", n_sect_ext, 0x0400), ("_stab", n_fun_stab, 0x0400)]))
        struct.pack_into("<I", bad_strx, 32 + 24 + 16, 0xFFFF)
        obj.write_bytes(bytes(bad_strx))
        self.assertEqual({"_cold"}, outliner_suffix.read_macho_cold_symbols(obj))

    def test_malformed_macho_objects_fail_closed(self) -> None:
        good = _macho_object([("_cold", 0x0F, 0x0400)])

        def patched(offset: int, fmt: str, value: int) -> bytes:
            data = bytearray(good)
            struct.pack_into(fmt, data, offset, value)
            return bytes(data)

        cases = {
            "empty": b"",
            "short header": good[:31],
            "wrong magic": patched(0, "<I", 0xFEEDFACE),
            "big-endian magic": patched(0, "<I", 0xCFFAEDFE),
            "load command size under 8": patched(36, "<I", 4),
            "load command past the end": patched(36, "<I", 4096),
            "short LC_SYMTAB": patched(36, "<I", 16),
            "symbols past the end": patched(44, "<I", 1000),
            "strings past the end": patched(52, "<I", 4096),
            "string offset past the table": patched(56, "<I", 4096),
            "unterminated string": good[:-1] + b"X",
            "no LC_SYMTAB": patched(32, "<I", 0x19),
        }
        for label, data in cases.items():
            with self.subTest(label=label):
                obj = self.root / "bad.o"
                obj.write_bytes(data)
                with self.assertRaises(outliner_suffix.OutlinerSuffixError):
                    outliner_suffix.read_macho_cold_symbols(obj)

    def test_mutated_macho_objects_only_ever_fail_closed(self) -> None:
        good = _macho_object([("_cold", 0x0F, 0x0400), ("_warm", 0x0F, 0), ("_stab", 0x24, 0x0400)])
        generator = random.Random(6401)
        obj = self.root / "mutated.o"
        for _ in range(2000):
            data = bytearray(good)
            for _ in range(generator.randint(1, 4)):
                data[generator.randrange(len(data))] = generator.randrange(256)
            obj.write_bytes(bytes(data[: generator.randint(0, len(data))]))
            try:
                outliner_suffix.read_macho_cold_symbols(obj)
            except outliner_suffix.OutlinerSuffixError:
                pass

    def test_macos_assembler_local_labels_stay_inside_the_helper(self) -> None:
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tret
_OUTLINED_FUNCTION_0:
\tmov x0, #1
\tadd x1, x1, #2
\tret
LBB0_1:
\t.p2align 4
\tunknown_bad_op
\t; -- End function
_OUTLINED_FUNCTION_1:
\tadd x1, x1, #2
\tret
\t; -- End function
_OUTLINED_FUNCTION_2:
Lloh0:
\tadrp x10, _g@PAGE
Lloh1:
\tadd x10, x10, _g@PAGEOFF
\tmov x2, #3
\tret
\t; -- End function
_OUTLINED_FUNCTION_3:
\tmov x2, #3
\tret
\t; -- End function
\t.loh AdrpAdd Lloh0, Lloh1
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(2, summary["eligible_helpers"])
        self.assertEqual(0, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_1\n", rewritten)
        self.assertIn("\tbl _OUTLINED_FUNCTION_3\n", rewritten)

    def test_macos_local_labels_end_no_helper_but_lfunc_end_stays_allowed(self) -> None:
        asm = """\
_caller:
\tbl _OUTLINED_FUNCTION_1
\tret
_OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tret
Lfunc_end0:
\t; -- End function
_OUTLINED_FUNCTION_1:
\tmov x1, #5
\tret
\t; -- End function
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(1, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_0+4\n", rewritten)

    def test_numeric_local_labels_and_branches_never_share_a_suffix(self) -> None:
        asm = """\
\t.section .text.caller,"ax",@progbits
caller:
\tbl OUTLINED_FUNCTION_1
\tbl OUTLINED_FUNCTION_3
\tret
\t.section .text.OUTLINED_FUNCTION_0,"ax",@progbits
OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tb 1f
\t.size OUTLINED_FUNCTION_0, .-OUTLINED_FUNCTION_0
\t.section .text.OUTLINED_FUNCTION_1,"ax",@progbits
OUTLINED_FUNCTION_1:
\tmov x1, #5
\tb 1f
\t.size OUTLINED_FUNCTION_1, .-OUTLINED_FUNCTION_1
\t.section .text.OUTLINED_FUNCTION_2,"ax",@progbits
OUTLINED_FUNCTION_2:
\tmov x0, #1
\tret
1:
\tunknown_bad_op
\tadd x3, x3, #4
\tret
\t.size OUTLINED_FUNCTION_2, .-OUTLINED_FUNCTION_2
\t.section .text.OUTLINED_FUNCTION_3,"ax",@progbits
OUTLINED_FUNCTION_3:
\tadd x3, x3, #4
\tret
\t.size OUTLINED_FUNCTION_3, .-OUTLINED_FUNCTION_3
"""
        summary, rewritten = self.rewrite(asm, is_macos=False)
        self.assertEqual(0, summary["rewritten_helpers"])
        self.assertIn("\tbl OUTLINED_FUNCTION_1\n", rewritten)
        self.assertIn("\tbl OUTLINED_FUNCTION_3\n", rewritten)

    def test_set_aliases_with_commas_inside_quoted_names_stay_cold(self) -> None:
        ir_path = self.root / "alias.ll"
        ir_path.write_text(
            'define private void @"mod.Pair(u8,u32)"() #0 {\n  ret void\n}\nattributes #0 = { cold }\n',
            encoding="utf-8",
        )
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
"l_mod.Pair(u8,u32)":
\tret
.set "l_mod.Alias(u8,u32)", "l_mod.Pair(u8,u32)"
"_eq = alias" = "l_mod.Pair(u8,u32)"
.subsections_via_symbols
"""
        summary, _ = self.rewrite(asm, is_macos=True, ir_path=ir_path, apply_rewrites=False)
        self.assertEqual(
            ["_eq = alias", "l_mod.Alias(u8,u32)", "l_mod.Pair(u8,u32)"],
            summary["expected_cold_symbols"],
        )


class OutlinerSuffixPipelineFollowUpTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-pipe-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def emit(self, *, target: str, selector: str, ir: str, **kwargs: object) -> tuple[PipelinePaths, list[tuple[str, ...]]]:
        """Run `emit_candidate_object` with fake `llc` and `llvm-mc` and a
        rewrite that shares one helper; return every command it ran."""
        from scripts.pgso import linux, macos

        paths = PipelinePaths.create(self.root / f"{target}-{selector}", selector=selector)
        paths.profile_use_ir.write_text(ir, encoding="utf-8")
        tc = types.SimpleNamespace(
            target=target,
            llc=pathlib.Path("/usr/bin/llc"),
            llvm_mc=pathlib.Path("/usr/bin/llvm-mc"),
            platform=macos if target == "aarch64-macos" else linux.ARM64,
        )
        seen: list[tuple[str, ...]] = []

        def fake_run(argv: tuple[str, ...], **_kwargs: object) -> None:
            seen.append(tuple(argv))
            pathlib.Path(argv[-1]).write_bytes(b"object" if "-filetype=obj" in argv else b"asm\n")

        def fake_rewrite(_in: pathlib.Path, out: pathlib.Path, **_kw: object) -> dict[str, object]:
            out.write_text("rewritten\n", encoding="utf-8")
            return {"applied": True, "fallback": False, "rewritten_helpers": 1, "expected_cold_symbols": []}

        with (
            mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_run),
            mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=fake_rewrite),
            mock.patch("scripts.pgso.outliner_suffix.verify_macho_cold_symbols"),
        ):
            emit_candidate_object(tc, paths, **kwargs)
        return paths, seen

    def test_llvm_mc_gets_the_target_cpu_on_linux_too(self) -> None:
        ir = 'target triple = "aarch64-unknown-linux-musl"\nattributes #0 = { "target-cpu"="neoverse-n1" }\n'
        _, seen = self.emit(target="aarch64-linux", selector="fx", ir=ir)
        mc = [argv for argv in seen if argv[0].endswith("llvm-mc")]
        self.assertEqual(1, len(mc), seen)
        self.assertIn("-mcpu=neoverse-n1", mc[0])

        ir_without_cpu = 'target triple = "aarch64-unknown-linux-musl"\n'
        _, seen = self.emit(target="aarch64-linux", selector="file_index", ir=ir_without_cpu, production_flags=True)
        mc = [argv for argv in seen if argv[0].endswith("llvm-mc")]
        self.assertFalse(any(arg.startswith("-mcpu") for arg in mc[0]), mc)

    def test_macos_zig_linked_benchmarks_skip_suffix_sharing(self) -> None:
        ir = 'target triple = "aarch64-apple-macosx15.0.0"\n'
        paths, seen = self.emit(target="aarch64-macos", selector="file_index", ir=ir, production_flags=True)
        self.assertEqual(1, len(seen), seen)
        self.assertIn("-filetype=obj", seen[0])
        self.assertFalse((paths.logs / "outliner-suffix.json").exists())

        paths, seen = self.emit(target="aarch64-macos", selector="fx", ir=ir)
        self.assertIn("-filetype=asm", seen[0])
        self.assertTrue(json.loads((paths.logs / "outliner-suffix.json").read_text())["applied"])

    def test_emit_without_suffix_sharing_clears_a_stale_record(self) -> None:
        paths = PipelinePaths.create(self.root / "stale-emit", selector="fx")
        _applied_record(paths.logs)
        tc = types.SimpleNamespace(
            target="aarch64-linux",
            llc=pathlib.Path("/usr/bin/llc"),
            platform=types.SimpleNamespace(candidate_object_flags=lambda _p: ()),
        )
        with mock.patch(
            "scripts.pgso.pipeline.run_checked",
            side_effect=lambda argv, **_k: pathlib.Path(argv[-1]).write_bytes(b"object"),
        ):
            emit_candidate_object(tc, paths, enable_outliner_suffix=False)
        self.assertFalse((paths.logs / "outliner-suffix.json").exists())

    def test_a_stale_applied_record_never_triggers_a_fallback(self) -> None:
        paths = PipelinePaths.create(self.root / "stale-wrap")
        _applied_record(paths.logs)
        calls: list[bool] = []

        def fails_before_code_generation(enable: bool) -> str:
            calls.append(enable)
            raise PgsoError("opt -S failed")

        with self.assertRaisesRegex(PgsoError, "opt -S failed"):
            run_with_outliner_suffix_fallback(paths, fails_before_code_generation)
        self.assertEqual([True], calls)

    def test_summary_readers_propagate_cancellation(self) -> None:
        from scripts.pgso import pipeline as pgso_pipeline

        paths = PipelinePaths.create(self.root / "cancel-read")
        _applied_record(paths.logs)
        (paths.logs / "cold-pre-minsize.json").write_text('{"applied": true}\n', encoding="utf-8")
        for reader in (pgso_pipeline._outliner_suffix_applied, pgso_pipeline._cold_pre_minsize_applied):
            with (
                self.subTest(reader=reader.__name__),
                mock.patch.object(pgso_pipeline, "read_text", side_effect=PipelineCancelled("stop")),
                self.assertRaises(PipelineCancelled),
            ):
                reader(paths.logs)

    def test_a_suffix_link_failure_falls_back_inside_the_zeroext_stage(self) -> None:
        from scripts.pgso import pipeline as pgso_pipeline

        paths = PipelinePaths.create(self.root / "nested", selector="file_index")
        paths.profile_use_bitcode.write_bytes(b"BC\xc0\xdeoriginal")
        calls: list[tuple[str, bool]] = []

        def stage(_toolchain: object, _paths: PipelinePaths, staged: pathlib.Path) -> dict:
            staged.write_bytes(b"BC\xc0\xdestaged")
            return {"pass": "zeroext-i16", "functions": 1, "calls": 1}

        def link(_toolchain: object, candidate: PipelinePaths, *_args: object, enable_outliner_suffix: bool = True) -> pathlib.Path:
            staged = candidate.profile_use_bitcode != paths.profile_use_bitcode
            calls.append(("staged" if staged else "original", enable_outliner_suffix))
            if enable_outliner_suffix:
                _applied_record(candidate.logs)
                raise PgsoError("ld: ARM64_RELOC_ADDEND followed by ARM64_RELOC_BRANCH26")
            return candidate.candidate_binary

        tc = types.SimpleNamespace(
            target="aarch64-linux",
            platform=types.SimpleNamespace(prepare_candidate_bitcode=lambda *_: None),
        )
        with (
            mock.patch.object(pgso_pipeline, "_stage_zeroext_i16", side_effect=stage),
            mock.patch.object(pgso_pipeline, "_link_prepared_candidate", side_effect=link),
        ):
            link_candidate(tc, paths, require_release_safe_evidence=False, production_flags=True)
            self.assertEqual([("staged", True), ("staged", False)], calls)
            zeroext = json.loads((paths.logs / "zeroext-i16.json").read_text())
            self.assertTrue(zeroext["applied"])
            self.assertFalse(zeroext["fallback"])
            suffix = json.loads((paths.logs / "outliner-suffix.json").read_text())
            self.assertTrue(suffix["fallback"])
            self.assertIn("ARM64_RELOC_ADDEND", suffix["fallback_reason"])

            calls.clear()
            link_candidate(
                tc, paths, require_release_safe_evidence=False, production_flags=True, enable_outliner_suffix=False,
            )
            self.assertEqual([("staged", False)], calls)


class OutlinerSuffixQuotedSymbolTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-quote-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def rewrite(self, asm: str, *, is_macos: bool, **kwargs: object) -> tuple[dict[str, object], str]:
        in_asm = self.root / "in.s"
        out_asm = self.root / "out.s"
        in_asm.write_text(asm, encoding="utf-8")
        summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=is_macos, **kwargs)
        return summary, out_asm.read_text(encoding="utf-8")

    def test_quoted_symbols_with_slashes_semicolons_or_spaces_never_collide(self) -> None:
        for is_macos in (True, False):
            prefix = "_" if is_macos else ""
            page = "@PAGE" if is_macos else ""
            pageoff = "@PAGEOFF" if is_macos else ":lo12:"
            end_marker = "\t; -- End function" if is_macos else "\t// -- End function"
            section = (
                "\t.section __TEXT,__text,regular,pure_instructions"
                if is_macos
                else '\t.section .text,"ax",@progbits'
            )
            asm = f"""\
{section}
{prefix}caller:
\tbl {prefix}OUTLINED_FUNCTION_1
\tbl {prefix}OUTLINED_FUNCTION_3
\tbl {prefix}OUTLINED_FUNCTION_5
\tret
{prefix}OUTLINED_FUNCTION_0:
\tadd x1, x1, #1
\tadrp x0, "l_mod.LazyBlob(//themes.state)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(//themes.state)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_1:
\tadrp x0, "l_mod.LazyBlob(//themes.storage)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(//themes.storage)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_2:
\tadd x1, x1, #2
\tadrp x0, "l_mod.LazyBlob(review;state)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(review;state)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_3:
\tadrp x0, "l_mod.LazyBlob(review;storage)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(review;storage)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_4:
\tadd x1, x1, #3
\tadrp x0, "l_mod.LazyBlob(a  b)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(a  b)"
\tret
{end_marker}
{prefix}OUTLINED_FUNCTION_5:
\tadrp x0, "l_mod.LazyBlob(a b)"{page}
\tadd x0, x0, {pageoff}"l_mod.LazyBlob(a b)"
\tret
{end_marker}
"""
            with self.subTest(is_macos=is_macos):
                summary, rewritten = self.rewrite(asm, is_macos=is_macos)
                self.assertEqual(0, summary["rewritten_helpers"])
                for idx in (1, 3, 5):
                    self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_{idx}\n", rewritten)

    def test_identical_quoted_symbols_with_comment_chars_and_escapes_still_share(self) -> None:
        for is_macos in (True, False):
            prefix = "_" if is_macos else ""
            comment_char = ";" if is_macos else "//"
            asm = f"""\
{prefix}caller:
\tbl {prefix}OUTLINED_FUNCTION_1
\tbl {prefix}OUTLINED_FUNCTION_3
\tbl {prefix}OUTLINED_FUNCTION_5
\tret
{prefix}OUTLINED_FUNCTION_0:
\tadd x1, x1, #1
\tadrp x0, "l_mod.LazyBlob(//a;b)"@PAGE {comment_char} host comment
\tadd x0, x0, "l_mod.LazyBlob(//a;b)"@PAGEOFF // another comment
\tret
{prefix}OUTLINED_FUNCTION_1:
\tadrp x0, "l_mod.LazyBlob(//a;b)"@PAGE {comment_char} small comment
\tadd x0, x0, "l_mod.LazyBlob(//a;b)"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_2:
\tadd x1, x1, #2
\tadrp x0, "l_mod.\\\\"@PAGE // ends after escaped backslash
\tadd x0, x0, "l_mod.\\\\"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_3:
\tadrp x0, "l_mod.\\\\"@PAGE
\tadd x0, x0, "l_mod.\\\\"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_4:
\tadd x1, x1, #3
\tadrp x0, "l_mod.\\"//\\".state"@PAGE
\tadd x0, x0, "l_mod.\\"//\\".state"@PAGEOFF
\tret
{prefix}OUTLINED_FUNCTION_5:
\tadrp x0, "l_mod.\\"//\\".storage"@PAGE
\tadd x0, x0, "l_mod.\\"//\\".storage"@PAGEOFF
\tret
"""
            with self.subTest(is_macos=is_macos):
                summary, rewritten = self.rewrite(asm, is_macos=is_macos)
                self.assertEqual(2, summary["rewritten_helpers"])
                self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_0+4\n", rewritten)
                self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_2+4\n", rewritten)
                self.assertIn(f"\tbl {prefix}OUTLINED_FUNCTION_5\n", rewritten)

    def test_quoted_aliases_and_references_with_comment_chars_are_not_truncated(self) -> None:
        ir_path = self.root / "alias_comment.ll"
        ir_path.write_text(
            'define private void @"mod.Target(//c;d)"() #0 {\n  ret void\n}\nattributes #0 = { cold }\n',
            encoding="utf-8",
        )
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
"l_mod.Target(//c;d)":
\tret
.set "l_mod.Alias(//a;b)", "l_mod.Target(//c;d)" ; trailing comment
"l_mod.Eq(//a;b)" = "l_mod.Target(//c;d)" // trailing comment
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tret
_OUTLINED_FUNCTION_0:
\tadd x0, x0, #1
\tmov x1, #5
\tret
_OUTLINED_FUNCTION_1:
\tmov x1, #5
\tret
_OUTLINED_FUNCTION_2:
\tadd x0, x0, #2
\tmov x1, #6
\tret
_OUTLINED_FUNCTION_3:
\tmov x1, #6
\tret
.set "l_mod.Ref(//x)", _OUTLINED_FUNCTION_1
.set "l_mod.Ref(x;y)", _OUTLINED_FUNCTION_3
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True, ir_path=ir_path)
        self.assertEqual(
            ["l_mod.Alias(//a;b)", "l_mod.Eq(//a;b)", "l_mod.Target(//c;d)"],
            summary["expected_cold_symbols"],
        )
        self.assertEqual(0, summary["rewritten_helpers"])
        self.assertIn("\tbl _OUTLINED_FUNCTION_1\n", rewritten)
        self.assertIn("\tbl _OUTLINED_FUNCTION_3\n", rewritten)

    def test_quoted_end_marker_literal_bracket_and_unclosed_quote_fail_closed(self) -> None:
        asm = """\
\t.section __TEXT,__text,regular,pure_instructions
_caller:
\tbl _OUTLINED_FUNCTION_1
\tbl _OUTLINED_FUNCTION_3
\tbl _OUTLINED_FUNCTION_5
\tret
_OUTLINED_FUNCTION_0:
\tadrp x0, "l_mod.Tag(-- End function)"@PAGE
\tmov x1, #7
\tret
\tunknown_bad_op
\t; -- End function
_OUTLINED_FUNCTION_1:
\tmov x1, #7
\tret
\t; -- End function
_OUTLINED_FUNCTION_2:
\tadd x1, x1, #1
\tldr x0, "l_mod.Literal[0]"
\tret
\t; -- End function
_OUTLINED_FUNCTION_3:
\tldr x0, "l_mod.Literal[0]"
\tret
\t; -- End function
_OUTLINED_FUNCTION_4:
\tadd x1, x1, #2
\tmov x2, #9
\tret
\t; -- End function
_OUTLINED_FUNCTION_5:
\tmov x2, #9
\tret
\t; -- End function
\t.quad "unclosed _OUTLINED_FUNCTION_5
.subsections_via_symbols
"""
        summary, rewritten = self.rewrite(asm, is_macos=True)
        self.assertEqual(0, summary["rewritten_helpers"])
        for idx in (1, 3, 5):
            self.assertIn(f"\tbl _OUTLINED_FUNCTION_{idx}\n", rewritten)

    @unittest.skipUnless(
        LLVM_BIN is not None and sys.platform == "darwin" and platform.machine() == "arm64",
        "arm64 macOS with LLVM 22 llvm-mc is required",
    )
    def test_macos_quoted_slash_and_semicolon_symbols_execute_correct_target(self) -> None:
        cc = shutil.which("cc")
        if cc is None:
            self.skipTest("cc linker not installed")
        for label, bad_sym, good_sym in (
            ("slash", "l_mod.LazyBlob(//themes.state)", "l_mod.LazyBlob(//themes.storage)"),
            ("semicolon", "l_mod.LazyBlob(review;state)", "l_mod.LazyBlob(review;storage)"),
        ):
            with self.subTest(label=label):
                ir = (
                    'target triple = "aarch64-apple-macosx15.0.0-unknown"\n'
                    'define internal void @cold_helper() #0 {\n  ret void\n}\n'
                    'attributes #0 = { cold minsize "target-cpu"="apple-m1" }\n'
                )
                asm = f"""\
\t.section __TEXT,__text,regular,pure_instructions
\t.globl _main
_main:
\tstp x29, x30, [sp, #-16]!
\tbl _OUTLINED_FUNCTION_1
\tldp x29, x30, [sp], #16
\tret
_cold_helper:
\tret
_OUTLINED_FUNCTION_0:
\tadd x1, x1, #1
\tadrp x0, "{bad_sym}"@PAGE
\tadd x0, x0, "{bad_sym}"@PAGEOFF
\tldr w0, [x0]
\tret
\t; -- End function
_OUTLINED_FUNCTION_1:
\tadrp x0, "{good_sym}"@PAGE
\tadd x0, x0, "{good_sym}"@PAGEOFF
\tldr w0, [x0]
\tret
\t; -- End function
\t.section __DATA,__data
\t.p2align 2
"{bad_sym}":
\t.long 99
"{good_sym}":
\t.long 11
.subsections_via_symbols
"""
                ir_path = self.root / f"{label}.ll"
                in_asm = self.root / f"{label}_in.s"
                out_asm = self.root / f"{label}_out.s"
                out_obj = self.root / f"{label}.o"
                out_bin = self.root / f"{label}_bin"
                ir_path.write_text(ir, encoding="utf-8")
                in_asm.write_text(asm, encoding="utf-8")

                summary = outliner_suffix.rewrite_assembly(in_asm, out_asm, is_macos=True, ir_path=ir_path)
                subprocess.run(
                    [
                        str(LLVM_BIN / "llvm-mc"),
                        "-triple=aarch64-apple-macosx15.0.0",
                        "-mcpu=apple-m1",
                        "-filetype=obj",
                        str(out_asm),
                        "-o",
                        str(out_obj),
                    ],
                    check=True,
                    capture_output=True,
                )
                outliner_suffix.verify_macho_cold_symbols(out_obj, expected=set(summary["expected_cold_symbols"]))
                subprocess.run([cc, "-arch", "arm64", str(out_obj), "-o", str(out_bin)], check=True, capture_output=True)
                result = subprocess.run([str(out_bin)], capture_output=True)
                self.assertEqual(11, result.returncode)
                self.assertEqual(0, summary["rewritten_helpers"])

    def test_quote_free_fast_paths_match_quoted_scanner_edge_cases(self) -> None:
        self.assertEqual(
            outliner_suffix._split_comment("  add x0, x0, #1 // c1 ; c2", is_macos=True),
            ("add x0, x0, #1", "// c1 ; c2", False),
        )
        self.assertEqual(
            outliner_suffix._split_comment("  add x0, x0, #1 ; c1 // c2", is_macos=True),
            ("add x0, x0, #1", "; c1 // c2", False),
        )
        self.assertEqual(
            outliner_suffix._split_comment("  add x0, x0, #1 ; ret // c", is_macos=False),
            ("add x0, x0, #1 ; ret", "// c", False),
        )
        self.assertEqual(
            outliner_suffix._split_comment("  mov x0, #0\n", is_macos=True),
            ("mov x0, #0", "", False),
        )
        self.assertTrue(outliner_suffix._contains_outside_quotes("ldr x0, [x1]", "["))
        self.assertFalse(outliner_suffix._contains_outside_quotes("add x0, x1, #1", "["))
        self.assertEqual(outliner_suffix._split_outside_quotes("  a , b  ", ","), ("a", "b"))
        self.assertIsNone(outliner_suffix._split_outside_quotes("no separator", ","))
        self.assertEqual(outliner_suffix._normalize_ws_outside_quotes("x0,\t  x1,   #4"), "x0, x1, #4")
        self.assertIsNone(outliner_suffix._parse_alias("\tadd\tx0, x0, #1\n"))
        self.assertEqual(outliner_suffix._parse_alias("\t.set\t_a, _b ; comment\n"), ("_a", "_b"))
        self.assertEqual(outliner_suffix._parse_alias("_a = _b // comment\n"), ("_a", "_b"))


if __name__ == "__main__":
    unittest.main()
