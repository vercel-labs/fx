from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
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

    Never searches shared temp folders such as `/tmp` (vercel-labs/fx/194).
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
        (paths.logs / "outliner-suffix.json").write_text(
            json.dumps({"applied": True, "fallback": False, "rewritten_helpers": 10}) + "\n",
            encoding="utf-8",
        )
        calls: list[bool] = []

        def flaky(enable: bool) -> str:
            calls.append(enable)
            if enable:
                raise PgsoError("apple ld rejected addend")
            return "recovered"

        self.assertEqual("recovered", run_with_outliner_suffix_fallback(paths, flaky))
        self.assertEqual([True, False], calls)
        rec = json.loads((paths.logs / "outliner-suffix.json").read_text(encoding="utf-8"))
        self.assertTrue(rec["fallback"])
        self.assertFalse(rec["applied"])
        self.assertIn("apple ld rejected addend", rec["fallback_reason"])

        (paths.logs / "outliner-suffix.json").write_text(
            json.dumps({"applied": True, "fallback": False, "rewritten_helpers": 10}) + "\n",
            encoding="utf-8",
        )
        cancel_calls: list[bool] = []

        def cancelled(enable: bool) -> str:
            cancel_calls.append(enable)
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
                    platform=types.SimpleNamespace(candidate_object_flags=lambda _p: ()),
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
                    platform=types.SimpleNamespace(candidate_object_flags=lambda _p: ()),
                )

                def fake_asm(argv: tuple[str, ...], **kwargs: object) -> None:
                    pathlib.Path(argv[-1]).write_bytes(b"stub:\n\tret\n")

                with (
                    mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_asm),
                    mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=fatal),
                    self.assertRaises(type(fatal)),
                ):
                    emit_candidate_object(tc, paths, production_flags=True)


if __name__ == "__main__":
    unittest.main()
