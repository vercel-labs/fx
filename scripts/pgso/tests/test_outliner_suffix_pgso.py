from __future__ import annotations

import json
import pathlib
import platform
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
from scripts.split_opt.tests.test_outliner_suffix import _find_llvm_bin


class OutlinerSuffixUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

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


def _applied_record(logs: pathlib.Path) -> None:
    (logs / "outliner-suffix.json").write_text(
        json.dumps({"applied": True, "fallback": False, "rewritten_helpers": 1}) + "\n",
        encoding="utf-8",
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


class OutlinerSuffixAArch64WinTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-osfx-a64-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_emit_candidate_object_passes_ir_path_on_aarch64_linux_for_guarded_symbols(self) -> None:
        from scripts.pgso import linux

        paths = PipelinePaths.create(self.root / "linux-guarded", selector="fx")
        paths.profile_use_ir.write_text(
            'target triple = "aarch64-unknown-linux-musl"\n'
            'define internal void @guarded_nooutline_fn() cold nooutline { ret void }\n'
            'define internal void @guarded_naked_fn() cold naked { ret void }\n'
            'define internal void @normal_cold_fn() cold { ret void }\n',
            encoding="utf-8",
        )
        asm_text = (
            '\t.section\t.text.unlikely.guarded_nooutline_fn,"ax",@progbits\n'
            'guarded_nooutline_fn:\n'
            '\tldrb\tw10, [x9, x0]\n'
            '\tadd\tx11, x11, x10, lsl #2\n'
            '\tbr\tx11\n'
            '\t.size\tguarded_nooutline_fn, .-guarded_nooutline_fn\n'
            '\t.section\t.text.unlikely.guarded_naked_fn,"ax",@progbits\n'
            'guarded_naked_fn:\n'
            '\tldrb\tw10, [x9, x0]\n'
            '\tadd\tx11, x11, x10, lsl #2\n'
            '\tbr\tx11\n'
            '\t.size\tguarded_naked_fn, .-guarded_naked_fn\n'
            '\t.section\t.text.unlikely.normal_cold_fn,"ax",@progbits\n'
            'normal_cold_fn:\n'
            '\tldrb\tw10, [x9, x0]\n'
            '\tadd\tx11, x11, x10, lsl #2\n'
            '\tbr\tx11\n'
            '\t.size\tnormal_cold_fn, .-normal_cold_fn\n'
            '\t.section\t.text.OUTLINED_FUNCTION_0,"ax",@progbits\n'
            'OUTLINED_FUNCTION_0:\n'
            '\tadd\tx0, x0, #1\n'
            '\tadd\tx0, x0, #2\n'
            '\tret\n'
            '\t.size\tOUTLINED_FUNCTION_0, .-OUTLINED_FUNCTION_0\n'
            '\t.section\t.text.OUTLINED_FUNCTION_1,"ax",@progbits\n'
            'OUTLINED_FUNCTION_1:\n'
            '\tadd\tx0, x0, #2\n'
            '\tret\n'
            '\t.size\tOUTLINED_FUNCTION_1, .-OUTLINED_FUNCTION_1\n'
            '\t.section\t.text.caller,"ax",@progbits\n'
            'caller:\n'
            '\tbl\tOUTLINED_FUNCTION_1\n'
            '\tret\n'
            '\t.size\tcaller, .-caller\n'
        )
        tc = types.SimpleNamespace(
            target="aarch64-linux",
            llc=pathlib.Path("/usr/bin/llc"),
            llvm_mc=pathlib.Path("/usr/bin/llvm-mc"),
            platform=linux.ARM64,
        )
        seen_ir_paths: list[pathlib.Path | None] = []
        real_rewrite = outliner_suffix.rewrite_assembly

        def spy_rewrite(*args, **kwargs):
            seen_ir_paths.append(kwargs.get("ir_path"))
            return real_rewrite(*args, **kwargs)

        def fake_run(argv: tuple[str, ...], **_kwargs: object) -> None:
            out_path = pathlib.Path(argv[-1])
            if "-filetype=asm" in argv:
                out_path.write_text(asm_text, encoding="utf-8")
            else:
                out_path.write_bytes(b"object")

        with (
            mock.patch("scripts.pgso.pipeline.run_checked", side_effect=fake_run),
            mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=spy_rewrite),
        ):
            emit_candidate_object(tc, paths)

        self.assertEqual([paths.profile_use_ir], seen_ir_paths)
        summary = json.loads((paths.logs / "outliner-suffix.json").read_text(encoding="utf-8"))
        self.assertEqual(0, summary["jt_helpers"], summary)
        self.assertEqual(0, summary["jt_rewritten_sites"], summary)


if __name__ == "__main__":
    unittest.main()
