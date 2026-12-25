from __future__ import annotations

import dataclasses
import pathlib
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

from scripts.pgso import macos, unit_tests
from scripts.pgso.model import PgsoError
from scripts.pgso.pipeline import PipelinePaths
from scripts.pgso.toolchain import Toolchain

_LOAD_COMMANDS = """{path}:
Load command 0
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform 1
    minos {minos}
      sdk {sdk}
Load command 1
       cmd LC_MAIN
   cmdsize 24
  entryoff 1736
 stacksize {stacksize}
Load command 2
          cmd LC_LOAD_DYLIB
      cmdsize 56
         name /usr/lib/libSystem.B.dylib (offset 24)
   time stamp 2 Thu Jan  1 00:00:02 1970
      current version 1359.0.0
compatibility version 1.0.0
"""

_HAS_MACOS_ARM64_TOOLS = (
    sys.platform == "darwin"
    and platform.machine() == "arm64"
    and all(shutil.which(tool) is not None for tool in ("clang", "xcrun", "strip", "codesign", "otool"))
)


def _format_load_commands(
    path: pathlib.Path,
    *,
    minos: str = "15.0",
    sdk: str = "27.0",
    stacksize: int = 16 * 1024 * 1024,
) -> str:
    return _LOAD_COMMANDS.format(path=path, minos=minos, sdk=sdk, stacksize=stacksize)


class MacosLinkerTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="fx-pgso-macos-")
        self.root = pathlib.Path(self.temporary_directory.name)
        self.paths = PipelinePaths.create(self.root / "run")

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def _write_executable(self, name: str, body: str) -> pathlib.Path:
        tool = self.root / "bin" / name
        tool.parent.mkdir(parents=True, exist_ok=True)
        tool.write_text(f"#!{sys.executable}\n{body}\n", encoding="utf-8")
        tool.chmod(0o755)
        return tool

    def _make_toolchain(self, **overrides: object) -> Toolchain:
        tool_root = self.root / "fake-tools"
        tools = macos.Tools(
            apple_ld=tool_root / "ld",
            apple_ld_version="1167.5",
            strip=tool_root / "strip",
            codesign=tool_root / "codesign",
            otool=tool_root / "otool",
            xcrun=tool_root / "xcrun",
            sdk=self.root / "MacOSX.sdk",
            sdk_version="15.5",
            zig_darwin_sdk=self.root / "ZigDarwin.sdk",
            zig_sdk_version="27.0",
        )
        tool_fields = {field.name for field in dataclasses.fields(macos.Tools)}
        tool_changes = {k: v for k, v in overrides.items() if k in tool_fields}
        shared_changes = {k: v for k, v in overrides.items() if k not in tool_fields}
        defaults: dict[str, object] = {
            "zig": tool_root / "zig",
            "llvm_bin": tool_root,
            "opt": tool_root / "opt",
            "llc": tool_root / "llc",
            "llvm_mc": tool_root / "llvm-mc",
            "llvm_profdata": tool_root / "llvm-profdata",
            "llvm_ar": tool_root / "llvm-ar",
            "llvm_nm": tool_root / "llvm-nm",
            "llvm_link": tool_root / "llvm-link",
            "llvm_split": tool_root / "llvm-split",
            "clang": tool_root / "clang",
            "libllvm": self.root / "libLLVM.dylib",
            "ir_size": tool_root / "ir_size.py",
            "platform": macos,
            "tools": dataclasses.replace(tools, **tool_changes),
            "profile_runtime": self.root / "libclang_rt.profile_osx.a",
            "zig_version": "0.17.1",
            "llvm_version": "22.1.8",
            "target": macos.TARGET,
            "host_arch": macos.HOST_ARCH,
        }
        defaults.update(shared_changes)
        return Toolchain(**defaults)

    def _unit_test_fixture(
        self,
        *,
        case: str = "ok",
        probe_platform: str = "15.0.0 27.0",
        linked_minos: str = "15.0",
        linked_stacksize: int = 16 * 1024 * 1024,
        ld_stdout: str = "",
        mutate_target: str | None = None,
    ) -> tuple[Toolchain, PipelinePaths, pathlib.Path]:
        tag = mutate_target or case
        paths = PipelinePaths.create(self.root / f"unit-{tag}", selector=unit_tests.SELECTOR)
        paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
        paths.control_binary.write_bytes(b"control")
        paths.profile_use_object.parent.mkdir(parents=True, exist_ok=True)
        paths.profile_use_object.write_bytes(b"unit-obj")
        runtime = self.root / f"rt-{tag}" / "libcompiler_rt.a"
        runtime.parent.mkdir(parents=True, exist_ok=True)
        runtime.write_bytes(b"runtime-archive")
        zig_sdk = self.root / f"ZigDarwin-{tag}.sdk"
        zig_sdk.mkdir(parents=True, exist_ok=True)
        system_stub = zig_sdk / "libSystem.tbd"
        system_stub.write_text("targets: [ arm64-macos, arm64e.x1-macos ]\n", encoding="utf-8")
        linked_stub = paths.candidate_binary.parent / "system-stub" / "libSystem.tbd"
        runtime_object = paths.candidate_binary.parent / "compiler-runtime" / "compiler_rt_zcu.o"
        seen_ld_argv = self.root / f"ld-argv-{tag}.txt"

        zig = self._write_executable(
            f"zig-{tag}",
            f"import pathlib, sys\n"
            f"if '-c' in sys.argv:\n"
            f"    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'stub')\n"
            f"else:\n"
            f"    print('zig ld -platform_version macos {probe_platform} {runtime}', file=sys.stderr)\n",
        )
        ar = self._write_executable(
            f"ar-{tag}",
            "import pathlib, sys\n"
            "if sys.argv[1] == 't':\n"
            "    print('compiler_rt_zcu.o')\n"
            "elif sys.argv[1] == 'x':\n"
            "    pathlib.Path('compiler_rt_zcu.o').write_bytes(b'rt-obj')\n"
            "else:\n"
            "    sys.exit(2)\n",
        )
        control_cmds = _format_load_commands(paths.control_binary)
        linked_cmds = _format_load_commands(
            paths.candidate_binary, minos=linked_minos, stacksize=linked_stacksize,
        )
        otool = self._write_executable(
            f"otool-{tag}",
            f"import sys\n"
            f"target = sys.argv[-1]\n"
            f"if target == {str(paths.control_binary)!r}:\n"
            f"    print({control_cmds!r}, end='')\n"
            f"elif target == {str(paths.candidate_binary)!r}:\n"
            f"    print({linked_cmds!r}, end='')\n"
            f"else:\n"
            f"    sys.exit(2)\n",
        )
        mutate_paths = {
            "archive": runtime,
            "runtime_object": runtime_object,
            "system_stub": system_stub,
            "linked_stub": linked_stub,
        }
        mutate_code = ""
        if mutate_target is not None:
            mutate_code = f"pathlib.Path({str(mutate_paths[mutate_target])!r}).write_bytes(b'tampered')\n"
        apple_ld = self._write_executable(
            f"ld-{tag}",
            f"import pathlib, sys\n"
            f"pathlib.Path({str(seen_ld_argv)!r}).write_text('\\n'.join(sys.argv[1:]), encoding='utf-8')\n"
            f"pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'linked-unit')\n"
            f"{mutate_code}"
            f"if {ld_stdout!r}:\n"
            f"    sys.stdout.write({ld_stdout!r})\n",
        )
        toolchain = self._make_toolchain(
            zig=zig,
            llvm_ar=ar,
            otool=otool,
            apple_ld=apple_ld,
            zig_darwin_sdk=zig_sdk,
            zig_sdk_version="27.0",
        )
        return toolchain, paths, seen_ld_argv

    def test_apple_ld_candidate_and_unit_test_links_skip_adhoc_codesign_and_keep_relro(self) -> None:
        toolchain = self._make_toolchain()
        runtime = self.root / "compiler_rt_zcu.o"
        stub = self.root / "libSystem.tbd"
        contract = macos.MacosLinkContract(1, "15.0", "27.0", 16 * 1024 * 1024, ())

        for deduplicate in (True, False):
            argv = macos.temporal_candidate_link_argv(
                toolchain, self.paths, runtime, contract, stub, deduplicate=deduplicate,
            )
            self.assertIn("-no_adhoc_codesign", argv)
            self.assertNotIn("-no_data_const", argv)

        unit_argv = macos.unit_tests_link_argv(toolchain, self.paths, runtime, contract, stub)
        self.assertIn("-no_adhoc_codesign", unit_argv)
        self.assertIn("-no_compact_unwind", unit_argv)
        self.assertIn("-no_function_starts", unit_argv)
        self.assertNotIn("-no_data_const", unit_argv)

        # Instrumented binaries are verified without re-signing, so they keep ld's ad-hoc signature.
        instr_argv = macos.instrumented_link_argv(toolchain, self.paths, runtime, "15.0")
        self.assertNotIn("-no_adhoc_codesign", instr_argv)
        self.assertNotIn("-Wl,-no_adhoc_codesign", instr_argv)

        shard0 = self.paths.instrumented / "split" / "fx.0.o"
        shard1 = self.paths.instrumented / "split" / "fx.1.o"
        split_argv = macos.instrumented_link_argv(
            toolchain,
            self.paths,
            runtime,
            "15.0",
            objects=(shard0, shard1),
        )
        self.assertIn(str(shard0), split_argv)
        self.assertIn(str(shard1), split_argv)
        self.assertIn("-Wl,-u,___llvm_prf_nm", split_argv)
        self.assertNotIn("-Wl,-u,___llvm_prf_nm", instr_argv)
        self.assertNotIn(str(self.paths.instrumented_object), split_argv)
        self.assertEqual(split_argv.index(str(shard0)) + 1, split_argv.index(str(shard1)))

    def test_candidate_link_and_runtime_probe_disable_unwind_tables(self) -> None:
        toolchain = self._make_toolchain()
        link_argv = macos.candidate_link_argv(toolchain, self.paths)
        self.assertIn("-fno-unwind-tables", link_argv)
        self.assertEqual(link_argv.index("-O2") + 1, link_argv.index("-fno-unwind-tables"))
        self.assertEqual(("-Wl,-dead_strip",), macos.ZIG_CC_LINK_FLAGS)

        probe_argv = macos.candidate_runtime_probe_argv(toolchain, self.paths)
        self.assertIn("-fno-unwind-tables", probe_argv)
        self.assertEqual(1, probe_argv.count("-###"))
        self.assertNotIn(str(self.paths.profile_use_object), probe_argv)
        expected_base = macos.candidate_link_argv(
            toolchain,
            dataclasses.replace(self.paths, profile_use_object=self.paths.candidate / "runtime-probe.o"),
        )
        self.assertEqual(expected_base, tuple(arg for arg in probe_argv if arg != "-###"))

    def test_link_unit_tests_verifies_contract_and_cleans_up_runtime_object(self) -> None:
        toolchain, paths, seen_ld_argv = self._unit_test_fixture()
        macos._link_unit_tests_apple_ld(toolchain, paths)

        ld_args = seen_ld_argv.read_text(encoding="utf-8").splitlines()
        self.assertIn("-no_adhoc_codesign", ld_args)
        self.assertTrue((paths.logs / "linked-unit-tests-macos-contract.json").is_file())
        self.assertFalse((paths.candidate / "runtime-probe.c").exists())
        self.assertFalse((paths.candidate / "runtime-probe.o").exists())
        self.assertFalse((paths.candidate_binary.parent / "compiler-runtime" / "compiler_rt_zcu.o").exists())
        linked_stub = (paths.candidate_binary.parent / "system-stub" / "libSystem.tbd").read_text(encoding="utf-8")
        self.assertNotIn("arm64e.x1", linked_stub)

    def test_link_unit_tests_rejects_probe_platform_mismatch_and_stdout(self) -> None:
        toolchain, paths, _ = self._unit_test_fixture(case="probe-mismatch", probe_platform="14.0.0 27.0")
        with self.assertRaisesRegex(PgsoError, "does not match the control platform and SDK"):
            macos._link_unit_tests_apple_ld(toolchain, paths)

        toolchain_out, paths_out, _ = self._unit_test_fixture(case="ld-stdout", ld_stdout="unexpected\n")
        with self.assertRaisesRegex(PgsoError, "unexpected unit test linker stdout"):
            macos._link_unit_tests_apple_ld(toolchain_out, paths_out)
        self.assertFalse((paths_out.candidate_binary.parent / "compiler-runtime" / "compiler_rt_zcu.o").exists())

    def test_link_unit_tests_rejects_post_link_contract_or_input_drift(self) -> None:
        toolchain, paths, _ = self._unit_test_fixture(linked_stacksize=8 * 1024 * 1024)
        with self.assertRaisesRegex(PgsoError, "main stack size mismatch"):
            macos._link_unit_tests_apple_ld(toolchain, paths)
        self.assertFalse((paths.candidate_binary.parent / "compiler-runtime" / "compiler_rt_zcu.o").exists())

        for target, pattern in (
            ("archive", "compiler runtime archive changed"),
            ("runtime_object", "unit test runtime object or system stub changed during link"),
            ("system_stub", "unit test runtime object or system stub changed during link"),
            ("linked_stub", "unit test runtime object or system stub changed during link"),
        ):
            with self.subTest(target=target):
                tc, p, _ = self._unit_test_fixture(mutate_target=target)
                with self.assertRaisesRegex(PgsoError, pattern):
                    macos._link_unit_tests_apple_ld(tc, p)
                self.assertFalse((p.candidate_binary.parent / "compiler-runtime" / "compiler_rt_zcu.o").exists())

    @unittest.skipUnless(_HAS_MACOS_ARM64_TOOLS, "requires arm64 macOS toolchain")
    def test_no_adhoc_codesign_then_strip_and_16k_codesign_succeeds_without_stale_bytes(self) -> None:
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
        apple_ld = subprocess.check_output(["xcrun", "--find", "ld"], text=True).strip()
        source = self.root / "main.c"
        obj = self.root / "main.o"
        binary = self.root / "main"
        source.write_text("int main(void) { return 0; }\n", encoding="utf-8")
        subprocess.run(
            ["clang", "-arch", "arm64", "-mmacosx-version-min=15.0", "-c", str(source), "-o", str(obj)],
            check=True,
        )
        subprocess.run(
            [
                apple_ld,
                "-arch", "arm64",
                "-platform_version", "macos", "15.0", "15.0",
                "-syslibroot", sdk,
                "-e", "_main",
                "-no_adhoc_codesign",
                str(obj),
                "-lSystem",
                "-o", str(binary),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        before = subprocess.check_output(["otool", "-l", str(binary)], text=True)
        self.assertNotIn("LC_CODE_SIGNATURE", before)

        subprocess.run(["strip", "-S", "-x", str(binary)], check=True)
        subprocess.run(
            [
                "codesign", "--force", "--sign", "-",
                "--options", "linker-signed",
                "--pagesize", str(macos.CANDIDATE_SIGNING_PAGE_SIZE),
                str(binary),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        subprocess.run(["codesign", "--verify", "--strict", str(binary)], check=True)
        subprocess.run([str(binary)], check=True)

        after = subprocess.check_output(["otool", "-l", str(binary)], text=True)
        match = re.search(r"LC_CODE_SIGNATURE\s+cmdsize \d+\s+dataoff (\d+)\s+datasize (\d+)", after)
        self.assertIsNotNone(match)
        dataoff, datasize = int(match.group(1)), int(match.group(2))
        raw = binary.read_bytes()
        magic, superblob_len, _ = struct.unpack_from(">III", raw, dataoff)
        self.assertEqual(0xFADE0CC0, magic)
        trailing = raw[dataoff + superblob_len:dataoff + datasize]
        self.assertTrue(all(byte == 0 for byte in trailing), "trailing signature slack must not hold stale bytes")


if __name__ == "__main__":
    unittest.main()
