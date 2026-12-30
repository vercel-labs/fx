from __future__ import annotations

import gc
import json
import os
import pathlib
import shlex
import shutil
import signal
import stat
import struct
import subprocess
import sys
import contextlib
import io
import tempfile
import textwrap
import types
import time
import unittest
import warnings
from unittest import mock

from scripts import child_process
from scripts.pgso import addon, qualify
from scripts.pgso import repository_copy as repository_copy_module
from scripts.pgso.model import PgsoError
from scripts.pgso.repository_copy import repository_copy
from scripts.pgso.toolchain import require_llvm_version
from scripts.tests.git_env import PlainGitModule
from scripts.tests.process_state import running

# RepositoryCopyTests and the commit helpers run git in repositories of their
# own; a GIT_DIR, GIT_INDEX_FILE or other repository variable from the
# developer's shell or a git hook would point git elsewhere.
_PLAIN_GIT = PlainGitModule()


def setUpModule() -> None:
    _PLAIN_GIT.start()


def tearDownModule() -> None:
    _PLAIN_GIT.stop()


SCRIPTS = pathlib.Path(__file__).resolve().parents[2]

COMPILE = (
    "/opt/zig/zig build-lib -fstrip -fno-omit-frame-pointer -fno-unwind-tables -Osafe -target aarch64-macos -mcpu baseline "
    "--dep build_options --dep session_manager -Mroot=src/napi_core_main.zig -Mbuild_options=/c/o/1/options.zig "
    "-Osafe -target aarch64-macos -mcpu baseline -Msession_manager=src/core/session_manager/api.zig "
    "-lc -fallow-shlib-undefined --cache-dir /c --name libfx -dynamic -install_name @rpath/liblibfx.dylib --listen=-"
)
BUILD_OUTPUT = (
    "info(verbose): /opt/zig/zig translate-c -lc /usr/include/node/node_api.h --listen=-\n"
    f"info(verbose): {COMPILE}\n"
    "info(verbose): install -C /c/o/2/liblibfx.dylib /p/lib/libfx.node\n"
)
# `llvm-objdump --section-headers`, trimmed.
ELF_SECTIONS = """
/tmp/control/libfx.node:\tfile format elf64-x86-64

Sections:
Idx Name           Size     VMA              Type
  0                00000000 0000000000000000
  1 .dynsym        00000c00 0000000000000238 DATA
 12 .text          004a024e 000000000001c000 TEXT
 20 __llvm_prf_cnts 00000040 0000000000600000 DATA
"""
MACHO_SECTIONS = """
/tmp/control/libfx.node:\tfile format mach-o arm64

Sections:
Idx Name            Size     VMA              Type
  0 __text          003e61dc 0000000000001698 TEXT
  3 __const         000386d0 00000000003e85e0 DATA
  7 __const         000147f0 0000000000444470 DATA
"""


def elf_x86_64(body: bytes) -> bytes:
    header = bytearray(64)
    header[:4] = b"\x7fELF"
    struct.pack_into("<H", header, 0x12, 0x3E)
    return bytes(header) + body


def macho_arm64(words: list[int]) -> bytes:
    return struct.pack("<II", 0xFEEDFACF, 0x0100000C) + bytes(24) + b"".join(struct.pack("<I", w) for w in words)


def described(**changes: object) -> dict[str, object]:
    row: dict[str, object] = {
        "exports": ["napi_register_module_v1"],
        "frame_records": 3600,
        "profile_sections": [],
        "unwind_sections": [],
    }
    row.update(changes)
    return row


class CompileAndLinkTests(unittest.TestCase):
    def test_finds_the_one_addon_compile_without_its_build_runner_pipe(self) -> None:
        argv = addon.addon_compile_argv(BUILD_OUTPUT)
        self.assertEqual("build-lib", argv[1])
        self.assertIn("-Mroot=src/napi_core_main.zig", argv)
        self.assertNotIn("--listen=-", argv)

    def test_a_build_that_printed_no_compile_or_two_fails(self) -> None:
        for output in ("info(verbose): install -C a b\n", BUILD_OUTPUT + f"info(verbose): {COMPILE}\n"):
            with self.subTest(output=output[:30]), self.assertRaises(PgsoError):
                addon.addon_compile_argv(output)

    def test_finds_the_addon_compile_on_a_colored_line(self) -> None:
        # Under CLICOLOR_FORCE=1, Zig 0.17.1 colors `info` and `(verbose): `
        # even into a pipe.
        colored = BUILD_OUTPUT.replace("info(verbose): ", "\x1b[32m\x1b[1minfo\x1b[0m\x1b[2m\x1b[1m(verbose): \x1b[0m")
        self.assertEqual(addon.addon_compile_argv(BUILD_OUTPUT), addon.addon_compile_argv(colored))

    def test_the_control_build_runs_without_color(self) -> None:
        # NO_COLOR wins over CLICOLOR_FORCE, so the compile that
        # `addon_compile_argv` reads comes without color.
        class Stop(Exception):
            pass

        seen: dict[str, str] = {}

        def run_checked(*_args: object, env: dict[str, str], **_kwargs: object) -> None:
            seen.update(env)
            raise Stop

        paths = addon.AddonPaths(pathlib.Path("/tmp/pgso-addon-test"))
        with mock.patch.dict(os.environ, {"CLICOLOR_FORCE": "1"}), mock.patch.object(addon, "run_checked", run_checked), self.assertRaises(Stop):
            addon.build_control(mock.Mock(), paths, (), "stable")
        self.assertEqual(("1", "1"), (seen.get("NO_COLOR"), seen.get("CLICOLOR_FORCE")))

    def test_an_addon_compile_that_is_not_release_safe_fails(self) -> None:
        with self.assertRaises(PgsoError):
            addon.addon_compile_argv(BUILD_OUTPUT.replace("-Mroot", "-OReleaseSmall -Mroot"))

    def test_the_bitcode_compile_stops_before_llvm_passes(self) -> None:
        argv = addon.bitcode_argv(["zig", "build-lib"], pathlib.Path("/o/addon.bc"))
        self.assertEqual(["zig", "build-lib", "-fno-emit-bin", "--verbose-llvm-bc=/o/addon.bc"], argv)

    def test_the_link_keeps_every_option_and_links_the_object_in_place_of_the_modules(self) -> None:
        compile_argv = addon.addon_compile_argv(BUILD_OUTPUT)
        argv = addon.link_argv(
            compile_argv,
            pathlib.Path("/o/candidate.o"),
            pathlib.Path("/o/candidate/libfx.node"),
            inputs=(pathlib.Path("/llvm/libclang_rt.profile_osx.a"),),
            flags=("--force_undefined", "__llvm_profile_runtime"),
        )
        self.assertFalse([item for item in argv if item.startswith("-M") or item.startswith("--dep")])
        self.assertNotIn("build_options", argv)
        for kept in ("-fstrip", "-fno-omit-frame-pointer", "-fno-unwind-tables", "-Osafe", "-dynamic", "@rpath/liblibfx.dylib", "-fallow-shlib-undefined"):
            self.assertIn(kept, argv)
        self.assertEqual(
            ["--force_undefined", "__llvm_profile_runtime", "/o/candidate.o", "/llvm/libclang_rt.profile_osx.a", "-femit-bin=/o/candidate/libfx.node"],
            argv[-5:],
        )

    def test_reads_the_minimum_macos_and_compiler_runtime_of_the_zig_link(self) -> None:
        output = (
            "       zig ld -dynamic -dylib -install_name @rpath/liblibfx.dylib -platform_version macos 15.0.0 27.0 "
            "-dead_strip -o /c/o/3/liblibfx.dylib -undefined dynamic_lookup /o/instrumented.o -lSystem /g/o/4/libcompiler_rt.a\n"
        )
        self.assertEqual(("15.0.0", pathlib.Path("/g/o/4/libcompiler_rt.a")), addon.darwin_link_facts(output))
        for broken in ("", output + output, output.replace("-platform_version macos 15.0.0 27.0 ", ""), output.replace(" /g/o/4/libcompiler_rt.a", "")):
            with self.subTest(broken=broken[:40]), self.assertRaises(PgsoError):
                addon.darwin_link_facts(broken)

    def test_the_profile_runtime_is_the_one_fx_pgso_links_on_the_host(self) -> None:
        tools = addon.Tools(zig="zig", llvm_bin=pathlib.Path("/llvm/bin"), libllvm=pathlib.Path("/llvm/lib/libLLVM.so"))
        hosts = (
            ("darwin", "arm64", "darwin/libclang_rt.profile_osx.a"),
            ("linux", "x86_64", "x86_64-unknown-linux-gnu/libclang_rt.profile.a"),
            ("linux", "aarch64", "aarch64-unknown-linux-gnu/libclang_rt.profile.a"),
        )
        for system, machine, relative in hosts:
            with self.subTest(machine=machine), mock.patch.object(addon.sys, "platform", system), \
                    mock.patch.object(addon.platform, "machine", return_value=machine), \
                    mock.patch.object(addon, "llvm_profile_runtime", return_value=pathlib.Path("/found")) as lookup:
                self.assertEqual(pathlib.Path("/found"), addon.profile_runtime(tools))
                lookup.assert_called_once_with(pathlib.Path("/llvm/bin/clang"), relative)
        with mock.patch.object(addon.sys, "platform", "linux"), mock.patch.object(addon.platform, "machine", return_value="riscv64"), \
                self.assertRaises(PgsoError):
            addon.profile_runtime(tools)

    def test_target_flags_take_only_target_and_cpu(self) -> None:
        self.assertEqual(["-Dtarget=x86_64-linux-gnu.2.34", "-Dcpu=baseline"], addon.parse_target_flags("-Dtarget=x86_64-linux-gnu.2.34 -Dcpu=baseline"))
        self.assertEqual([], addon.parse_target_flags(""))
        with self.assertRaises(PgsoError):
            addon.parse_target_flags("-Doptimize=ReleaseSmall")


class AddonInspectionTests(unittest.TestCase):
    def test_reads_section_sizes_of_both_formats(self) -> None:
        elf = addon.section_sizes(ELF_SECTIONS)
        self.assertEqual(0x4A024E, addon.text_section_size(elf))
        self.assertIn("__llvm_prf_cnts", elf)
        self.assertNotIn("00000000", elf)
        macho = addon.section_sizes(MACHO_SECTIONS)
        self.assertEqual(0x3E61DC, addon.text_section_size(macho))
        self.assertEqual(0x386D0 + 0x147F0, macho["__const"])

    def test_counts_frame_record_setups_on_each_architecture(self) -> None:
        setup = addon.X86_64_FRAME_RECORD_SETUP
        self.assertEqual(2, addon.frame_record_setups(elf_x86_64(setup + b"\x90" + setup)))
        add_x29_sp_16 = 0x910043FD
        mov_x0_x1 = 0xAA0103E0
        self.assertEqual(1, addon.frame_record_setups(macho_arm64([add_x29_sp_16, mov_x0_x1])))

    def test_reads_exports(self) -> None:
        self.assertEqual(["___dso_handle", "_napi_register_module_v1"], addon.exported_symbols("_napi_register_module_v1\n___dso_handle\n"))

    def test_a_candidate_like_the_control_has_no_problems(self) -> None:
        self.assertEqual([], addon.candidate_problems(described(), described(frame_records=3800)))
        # ICF, merging, and outlining can legitimately lower the count below the
        # control while staying at or above the package-size floor.
        self.assertEqual([], addon.candidate_problems(described(), described(frame_records=2500)))
        self.assertEqual([], addon.candidate_problems(described(), described(frame_records=addon.MIN_FRAME_RECORDS)))

    def test_each_difference_the_host_can_see_is_a_problem(self) -> None:
        for change in (
            {"exports": ["napi_register_module_v1", "__llvm_profile_runtime"]},
            {"profile_sections": ["__llvm_prf_cnts"]},
            {"unwind_sections": [".eh_frame"]},
            {"frame_records": addon.MIN_FRAME_RECORDS - 1},
            {"frame_records": 0},
            {"frame_records": -1},
            {"frame_records": True},
        ):
            with self.subTest(change=change):
                self.assertEqual(1, len(addon.candidate_problems(described(), described(**change))))

    def test_reads_the_functions_whose_profile_no_longer_matches(self) -> None:
        stderr = (
            "opt: warning: x.bc: function control flow change detected (hash mismatch) debug.defaultPanic Hash = 1\n"
            "opt: warning: x.bc: function control flow change detected (hash mismatch) Io.Threaded.netLookup Hash = 2\n"
        )
        self.assertEqual(["debug.defaultPanic", "Io.Threaded.netLookup"], addon.hash_mismatches(stderr))


class TrainingTests(unittest.TestCase):
    def test_every_training_scenario_runs_a_file_in_the_repository(self) -> None:
        names = [scenario.name for scenario in addon.TRAINING]
        self.assertEqual(len(names), len(set(names)))
        for scenario in addon.TRAINING:
            script = next(item for item in scenario.argv[1:] if item.endswith(".mjs"))
            self.assertTrue((addon.REPO_ROOT / script).is_file(), script)

    def test_a_training_run_gets_no_credentials_and_its_own_profile_path(self) -> None:
        paths = addon.AddonPaths(pathlib.Path("/o"))
        scenario = addon.Scenario("steering", ("node", "x.mjs"), (("LIBFX_TEST_HOOKS", "1"),))
        with mock.patch.dict("os.environ", {"AI_GATEWAY_API_KEY": "secret", "LLVM_PROFILE_FILE": "/elsewhere"}):
            environment = addon.scenario_environment(paths, scenario, pathlib.Path("/o/raw/steering/%p.profraw"))
        self.assertNotIn("AI_GATEWAY_API_KEY", environment)
        self.assertEqual("/o/raw/steering/%p.profraw", environment["LLVM_PROFILE_FILE"])
        self.assertEqual("/o/home", environment["HOME"])
        self.assertEqual("1", environment["LIBFX_TEST_HOOKS"])

    def run_training(self, root: pathlib.Path) -> list[tuple[str, ...]]:
        """addon.train with each scenario's run faked to write one raw
        profile into its folder. Returns the profiles each merge got."""
        import contextlib

        paths = addon.AddonPaths(root)
        merges: list[tuple[str, ...]] = []

        def run_scenario(argv, **kwargs):
            folder = pathlib.Path(kwargs["env"]["LLVM_PROFILE_FILE"]).parent
            (folder / "1.profraw").write_bytes(b"profile")
            return mock.Mock(elapsed_seconds=0.1)

        def run_llvm(_tools, argv, _paths, name, **_kwargs):
            if name == "merge-profiles":
                merges.append(tuple(argv[5:]))
            return mock.Mock(stdout="Total functions: 3\nMaximum function count: 9\n")

        tools = addon.Tools("zig", pathlib.Path("/llvm/bin"), pathlib.Path("/llvm/lib/libLLVM.so"))
        with contextlib.ExitStack() as patches:
            patches.enter_context(mock.patch.object(addon, "repository_copy", lambda *_args, **_kwargs: contextlib.nullcontext(root)))
            patches.enter_context(mock.patch.object(addon, "run_checked", run_scenario))
            patches.enter_context(mock.patch.object(addon, "_run", run_llvm))
            patches.enter_context(mock.patch.object(addon, "read_sha256", return_value="s" * 64))
            addon.train(tools, paths)
        return merges

    def test_a_training_profile_folder_that_cannot_be_listed_is_named(self) -> None:
        # A folder that cannot be listed is named, not skipped: Path.glob would
        # say the scenario wrote no profile, and rglob would leave it out.
        def unlistable_folder(folder: pathlib.Path) -> contextlib.AbstractContextManager:
            real_scandir = os.scandir

            def fake(path=".", *args, **kwargs):
                if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == folder:
                    raise PermissionError(13, "Permission denied", os.fspath(path))
                return real_scandir(path, *args, **kwargs)

            return mock.patch.object(os, "scandir", fake)

        def mode_holds(attempt) -> bool:
            try:
                attempt()
            except PermissionError:
                return True
            return False

        with tempfile.TemporaryDirectory(prefix="fx-pgso-addon-train-") as temporary:
            root = pathlib.Path(temporary).resolve()
            raw = root / "raw-profiles"
            first = raw / addon.TRAINING[0].name
            nested = raw / "children" / ".hidden"
            nested.mkdir(parents=True)
            (nested / "child.profraw").write_bytes(b"profile")
            (raw / "children" / "linked").symlink_to(root, target_is_directory=True)
            with self.subTest(case="a scenario folder"):
                with unlistable_folder(first), self.assertRaises(PgsoError) as raised:
                    self.run_training(root)
                self.assertEqual(f"could not read raw profile folder: {first}: Permission denied", str(raised.exception))
            message = f"could not read raw profile folder: {raw}: {nested}: Permission denied"
            with self.subTest(case="a folder under the raw profiles"):
                with unlistable_folder(nested), self.assertRaises(PgsoError) as raised:
                    self.run_training(root)
                self.assertEqual(message, str(raised.exception))
            nested.chmod(0)
            try:
                if mode_holds(lambda: os.listdir(nested)):
                    with self.subTest(case="a real mode 000 folder under the raw profiles"):
                        with self.assertRaises(PgsoError) as raised:
                            self.run_training(root)
                        self.assertEqual(message, str(raised.exception))
            finally:
                nested.chmod(0o755)
            with self.subTest(case="the profiles rglob found"):
                (merged,) = self.run_training(root)
                self.assertEqual(tuple(sorted(raw.rglob("*.profraw"))), merged)
                self.assertEqual(len(addon.TRAINING) + 1, len(merged))

    def test_reads_the_profile_summary(self) -> None:
        show = "Instrumentation level: IR  entry_first = 0\nTotal functions: 4776\nMaximum function count: 109485379\nMaximum internal block count: 123740570\n"
        self.assertEqual({"functions": 4776, "maximum_count": 109485379}, addon.profile_summary(show))
        with self.assertRaises(PgsoError):
            addon.profile_summary("Instrumentation level: IR\n")

    def test_only_arm64_keeps_the_std_helpers_out_of_line(self) -> None:
        elf_aarch64 = bytearray(elf_x86_64(b""))
        struct.pack_into("<H", elf_aarch64, 0x12, 0xB7)
        macho_x86_64 = struct.pack("<II", 0xFEEDFACF, 0x01000007) + bytes(24)
        self.assertTrue(addon.outlines_helpers(bytes(elf_aarch64)))
        self.assertTrue(addon.outlines_helpers(macho_arm64([])))
        self.assertFalse(addon.outlines_helpers(elf_x86_64(b"")))
        self.assertFalse(addon.outlines_helpers(macho_x86_64))

    def test_no_outliner_moves_the_addon_code(self) -> None:
        self.assertIn("-enable-machine-outliner=never", addon.CODEGEN_FLAGS)
        self.assertFalse([flag for flag in addon.USE_FLAGS if "outliner" in flag])

    def test_the_size_passes_are_ones_ir_size_has(self) -> None:
        source = (addon.REPO_ROOT / "scripts" / "split_opt" / "ir_size.py").read_text(encoding="utf-8")
        for step in addon.SIZE_PASSES:
            self.assertIn(f'"{step}"', source)


class SpeedGateTests(unittest.TestCase):
    def test_reads_every_sample_of_a_runtime_report(self) -> None:
        report = {
            "warm_samples": [{"prompt_at": 1.0, "first_text_at": 2.5, "completed_at": 3.0}],
            "streams": [{"chunks": 16, "bytes": 65536, "rows": [{"completion_ms": 20.0}, {"completion_ms": 21.0}]}],
        }
        self.assertEqual(
            {"warm_first_text_ms": [1.5], "warm_completion_ms": [2.0], "stream_16x65536_completion_ms": [20.0, 21.0]},
            addon.runtime_samples(report),
        )

    def test_a_candidate_up_to_the_limit_passes(self) -> None:
        control = [{"warm_first_text_ms": [1.0] * 20}] * 5
        candidate = [{"warm_first_text_ms": [1.1] * 20}] * 5
        ratios = addon.median_round_ratios(control, candidate)
        self.assertEqual({"warm_first_text_ms": {"p50": 1.1, "p95": 1.1}}, ratios)
        self.assertEqual([], addon.speed_regressions(ratios))

    # The metrics bench-runtime.mjs gives the gate. Twenty samples a round, the
    # lower twelve one value and the upper eight another, so p50 reads the
    # lower value and p95 the upper.
    RUNTIME_METRICS = ("warm_first_text_ms", "warm_completion_ms", "stream_1x1_completion_ms", "stream_1000x1_completion_ms", "stream_16x65536_completion_ms")

    def gate(self, metric: str, control: list[float], candidate: list[float]) -> list[str]:
        rounds = 5
        return addon.speed_regressions(addon.median_round_ratios([{metric: control}] * rounds, [{metric: candidate}] * rounds))

    def test_a_runtime_metric_more_than_10_percent_slower_at_p50_alone_fails(self) -> None:
        for metric in self.RUNTIME_METRICS:
            with self.subTest(metric=metric):
                self.assertEqual(
                    [f"{metric} p50: the median round is 1.11000 x the control"],
                    self.gate(metric, [1.0] * 12 + [2.0] * 8, [1.11] * 12 + [2.0] * 8),
                )

    def test_a_runtime_metric_more_than_10_percent_slower_at_p95_alone_fails(self) -> None:
        for metric in self.RUNTIME_METRICS:
            with self.subTest(metric=metric):
                self.assertEqual(
                    [f"{metric} p95: the median round is 1.11000 x the control"],
                    self.gate(metric, [1.0] * 12 + [2.0] * 8, [1.0] * 12 + [2.22] * 8),
                )

    def test_a_runtime_metric_10_percent_slower_at_p50_and_p95_passes(self) -> None:
        for metric in self.RUNTIME_METRICS:
            with self.subTest(metric=metric):
                self.assertEqual([], self.gate(metric, [1.0] * 12 + [2.0] * 8, [1.1] * 12 + [2.2] * 8))

    def test_a_capacity_run_more_than_10_percent_slower_fails(self) -> None:
        # bench-capacity.mjs gives one run time a round, so its p50 and p95 are that time.
        self.assertEqual(
            ["capacity_run_ms p50: the median round is 1.11000 x the control", "capacity_run_ms p95: the median round is 1.11000 x the control"],
            self.gate("capacity_run_ms", [1000.0], [1110.0]),
        )
        self.assertEqual([], self.gate("capacity_run_ms", [1000.0], [1100.0]))

    def test_the_limit_holds_each_percentile_of_every_metric_apart(self) -> None:
        for metric in (*self.RUNTIME_METRICS, "capacity_run_ms"):
            for slow in ("p50", "p95"):
                with self.subTest(metric=metric, slow=slow):
                    ratios = {metric: {"p50": 1.0, "p95": 1.0, slow: 1.11}}
                    self.assertEqual([f"{metric} {slow}: the median round is 1.11000 x the control"], addon.speed_regressions(ratios))
            with self.subTest(metric=metric, slow="neither"):
                self.assertEqual([], addon.speed_regressions({metric: {"p50": 1.1, "p95": 1.1}}))

    def test_a_ratio_just_above_the_limit_fails_though_it_rounds_to_it(self) -> None:
        self.assertEqual(
            ["capacity_run_ms p50: the median round is 1.10004 x the control", "capacity_run_ms p95: the median round is 1.10004 x the control"],
            self.gate("capacity_run_ms", [1000.0], [1100.04]),
        )
        self.assertEqual(
            ["warm_first_text_ms p95: the median round is 1.10004 x the control"],
            addon.speed_regressions({"warm_first_text_ms": {"p50": 1.0, "p95": 1.10004}}),
        )

    def test_a_sample_that_is_not_a_finite_time_fails(self) -> None:
        for bad in (float("nan"), float("inf"), -1.0):
            for side in ("control", "candidate"):
                with self.subTest(bad=bad, side=side), self.assertRaisesRegex(PgsoError, "finite nonnegative"):
                    rounds = {"control": [{"warm_first_text_ms": [1.0, 1.0]}], "candidate": [{"warm_first_text_ms": [1.0, 1.0]}]}
                    rounds[side][0]["warm_first_text_ms"][1] = bad
                    addon.median_round_ratios(rounds["control"], rounds["candidate"])

    def test_a_control_time_of_zero_fails(self) -> None:
        with self.assertRaisesRegex(PgsoError, "the control's capacity_run_ms p50 is 0 in round 2"):
            addon.median_round_ratios([{"capacity_run_ms": [1.0]}, {"capacity_run_ms": [0.0]}], [{"capacity_run_ms": [1.0]}] * 2)

    def test_a_round_without_every_metric_fails(self) -> None:
        both = {"warm_first_text_ms": [1.0], "capacity_run_ms": [1.0]}
        with self.assertRaisesRegex(PgsoError, "round 2 of the candidate measured \\['warm_first_text_ms'\\]"):
            addon.median_round_ratios([both, both], [both, {"warm_first_text_ms": [1.0]}])
        with self.assertRaisesRegex(PgsoError, "round 2 of the control measured \\['capacity_run_ms', 'stream_1x1_completion_ms'"):
            addon.median_round_ratios([both, {**both, "stream_1x1_completion_ms": [1.0]}], [both, both])

    def test_five_samples_of_each_round_lie_above_its_p95(self) -> None:
        for samples in (addon.WARM_SAMPLES, addon.STREAM_SAMPLES):
            with self.subTest(samples=samples):
                ordered = [float(index) for index in range(samples)]
                above = [value for value in ordered if value > addon.percentile(ordered, 0.95)]
                self.assertGreaterEqual(len(above), 5)

    def test_a_tail_slower_in_every_round_fails(self) -> None:
        control = [{"warm_first_text_ms": [1.0] * 20}] * 5
        candidate = [{"warm_first_text_ms": [1.0] * 18 + [2.0] * 2}] * 5
        regressions = addon.speed_regressions(addon.median_round_ratios(control, candidate))
        self.assertEqual(1, len(regressions))
        self.assertIn("warm_first_text_ms p95", regressions[0])

    def test_a_slow_moment_in_one_round_passes(self) -> None:
        control = [{"warm_first_text_ms": [1.0] * 20}] * 5
        candidate = [{"warm_first_text_ms": [9.0] * 20}] + [{"warm_first_text_ms": [1.0] * 20}] * 4
        self.assertEqual([], addon.speed_regressions(addon.median_round_ratios(control, candidate)))

    def test_rounds_must_pair(self) -> None:
        with self.assertRaises(PgsoError):
            addon.median_round_ratios([{"m": [1.0]}] * 2, [{"m": [1.0]}])

    def test_the_summary_pools_every_round(self) -> None:
        rounds = [{"capacity_run_ms": [900.0]}, {"capacity_run_ms": [1000.0]}, {"capacity_run_ms": [1100.0]}]
        self.assertEqual({"capacity_run_ms": {"samples": 3, "p50": 1000.0, "p95": 1100.0}}, addon.summarize(rounds))

    def test_each_percentile_is_a_time_one_run_took_as_in_the_fx_gate(self) -> None:
        self.assertIs(qualify.percentile, addon.percentile)
        self.assertEqual(2.0, addon.percentile([4.0, 1.0, 3.0, 2.0], 0.5))
        self.assertEqual(4.0, addon.percentile([4.0, 1.0, 3.0, 2.0], 0.95))


class MeasurementTests(unittest.TestCase):
    """One measurement decides; a later one never overrules it (scripts/pgso/README.md)."""

    SLOW = {"control": [{"warm_first_text_ms": [1.0]}] * 3, "candidate": [{"warm_first_text_ms": [1.2]}] * 3}
    FINE = {"control": [{"warm_first_text_ms": [1.0]}] * 3, "candidate": [{"warm_first_text_ms": [1.0]}] * 3}

    def run_gate(self, *measurements: dict) -> tuple[int, dict, mock.MagicMock]:
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.object(addon, "measure_once", side_effect=list(measurements)) as measure_once:
            output = pathlib.Path(folder) / "speed"
            code = addon.main(["measure", "--control", "control.node", "--candidate", "candidate.node", "--output-dir", str(output), "--rounds", "3"])
            manifest = json.loads((output / "manifest.json").read_text(encoding="utf-8"))
        return code, manifest, measure_once

    def test_a_candidate_slow_in_the_one_measurement_fails_without_another(self) -> None:
        code, manifest, measure_once = self.run_gate(self.SLOW, self.FINE)
        self.assertEqual(1, code)
        self.assertEqual(1, measure_once.call_count)
        self.assertFalse(manifest["passed"])
        self.assertEqual(
            ["warm_first_text_ms p50: the median round is 1.20000 x the control", "warm_first_text_ms p95: the median round is 1.20000 x the control"],
            manifest["regressions"],
        )

    def test_a_candidate_within_the_limit_passes(self) -> None:
        code, manifest, measure_once = self.run_gate(self.FINE)
        self.assertEqual(0, code)
        self.assertEqual(1, measure_once.call_count)
        self.assertTrue(manifest["passed"])
        self.assertEqual({"warm_first_text_ms": {"p50": 1.0, "p95": 1.0}}, manifest["median_round_ratios"])


def git_repository(root: pathlib.Path, files: dict[str, bytes]) -> None:
    """A repository at `root` whose index holds `files`."""
    for relative, content in files.items():
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    subprocess.run(("git", "init", "-q", str(root)), check=True)
    subprocess.run(("git", "-C", str(root), "add", "--", *files), check=True)
    commit(root)


def commit(root: pathlib.Path) -> None:
    subprocess.run(("git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.test", "commit", "-q", "--no-verify", "-m", "tree"), check=True)


class RepositoryCopyTests(unittest.TestCase):
    """A candidate runs from a snapshot of the repository's HEAD; the
    repository's own installed addon is never touched (scripts/pgso/README.md)."""

    def test_a_changed_tracked_name_is_shown_escaped(self) -> None:
        # A tracked file name is outside text, so the error escapes it, a
        # control sequence or a line break too.
        status = b" M evil\x1b[2J.txt\0R  new\xff.txt\0old\nname.txt\0"
        done = subprocess.CompletedProcess(["git"], 0, status, b"")
        with mock.patch.object(repository_copy_module.child_process, "run", return_value=done):
            with self.assertRaises(PgsoError) as raised:
                repository_copy_module.require_committed(pathlib.Path("/repo"))
        self.assertEqual(
            "tracked files have changes that are not committed: evil\\x1b[2J.txt, new\\xff.txt, old\\x0aname.txt; "
            "commit or stash them; the pipeline runs on HEAD",
            str(raised.exception),
        )

    def test_the_snapshot_folder_and_a_removal_error_are_shown_escaped(self) -> None:
        # The folder comes from TMPDIR and the error from the system, so the
        # progress line escapes both.
        folder = self.root / "fx-pgso-x\x1b[2J\u202e"
        folder.mkdir()
        shown: list[str] = []
        with (
            mock.patch.object(repository_copy_module, "require_committed"),
            mock.patch.object(repository_copy_module, "_head", return_value="abc123"),
            mock.patch.object(repository_copy_module, "_extract"),
            mock.patch.object(repository_copy_module.tempfile, "mkdtemp", return_value=str(folder)),
            mock.patch.object(repository_copy_module.shutil, "rmtree", side_effect=OSError("busy \x1b]0;t\x07")),
            mock.patch.object(repository_copy_module, "emit_progress", side_effect=shown.append),
        ):
            with repository_copy(self.root, "control", {}):
                pass
        escaped = str(folder).replace("\x1b", "\\x1b").replace("\u202e", "\\u202e")
        self.assertEqual(
            [
                f"control: running from a snapshot of abc123 at {escaped}",
                f"could not remove the repository snapshot {escaped}: busy \\x1b]0;t\\x07",
            ],
            shown,
        )

    def test_a_git_archive_failure_shows_git_s_message_escaped(self) -> None:
        folder = self.root / "snapshot"
        folder.mkdir()
        tools = self.root / "tools"
        tools.mkdir()
        git = tools / "git"
        git.write_text(f"#!{sys.executable}\nimport sys\nsys.stderr.buffer.write(b'fatal: \\x1b[2J bad \\xff\\n')\nsys.exit(128)\n")
        git.chmod(0o755)
        with mock.patch.dict(os.environ, {"PATH": str(tools)}), self.assertRaises(PgsoError) as raised:
            repository_copy_module._extract(self.root, "abc123", folder)
        message = str(raised.exception)
        self.assertEqual("git archive abc123 failed: fatal: \\x1b[2J bad \\xff", message)
        message.encode("utf-8")

    def test_a_git_failure_gives_its_reason_escaped_and_no_colon_without_one(self) -> None:
        root = pathlib.Path("/repo")
        for name, call, what in (
            ("rev-parse", repository_copy_module._head, "git rev-parse HEAD failed in /repo"),
            ("status", repository_copy_module.require_committed, "git status failed in /repo"),
        ):
            for stderr, message in (
                (b"", what),
                (b"fatal: x\n", what + ": fatal: x"),
                # Git's message is outside text, such as a
                # path from its config, so it is escaped before it is shown.
                (b"fatal: \x1b]52;c;aGk=\x07 \xff\n", what + ": fatal: \\x1b]52;c;aGk=\\x07 \\xff"),
                # Line breaks and tabs stay, so git's
                # advice of several lines can still be read and copied; a
                # carriage return is escaped.
                (
                    b"fatal: detected dubious ownership\nTo add an exception, call:\n\n\tgit config --global --add safe.directory /r\rX\n",
                    what + ": fatal: detected dubious ownership\nTo add an exception, call:\n\n\tgit config --global --add safe.directory /r\\x0dX",
                ),
            ):
                with self.subTest(name, stderr=stderr):
                    done = subprocess.CompletedProcess(["git"], 128, b"", stderr)
                    with mock.patch.object(repository_copy_module.child_process, "run", return_value=done):
                        with self.assertRaises(PgsoError) as raised:
                            call(root)
                    self.assertEqual(message, str(raised.exception))

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        self.repo = self.root / "repo"
        git_repository(self.repo, {"sdk/tests/a.mjs": b"tracked\n", "benchmarks/libfx/b.mjs": b"bench\n"})
        os.symlink("sdk", self.repo / "linked")
        subprocess.run(("git", "-C", str(self.repo), "add", "linked"), check=True)
        commit(self.repo)
        (self.repo / "untracked.txt").write_bytes(b"not copied\n")
        self.installed = self.repo / "zig-out" / "lib" / "libfx.node"
        self.installed.parent.mkdir(parents=True)
        self.installed.write_bytes(b"INSTALLED")
        self.candidate = self.root / "candidate.node"
        self.candidate.write_bytes(b"CANDIDATE")
        # Every snapshot is made in this folder, so a test sees each one.
        self.temp = self.root / "tmp"
        self.temp.mkdir()
        patcher = mock.patch.object(tempfile, "tempdir", str(self.temp))
        patcher.start()
        self.addCleanup(patcher.stop)

    def installed_state(self) -> tuple[bytes, int]:
        return self.installed.read_bytes(), self.installed.stat().st_ino

    def snapshot(self, placed: dict[str, pathlib.Path] | None = None, linked: tuple[str, ...] = addon.LINKED_OUTPUTS, repo: pathlib.Path | None = None):
        return repository_copy(repo or self.repo, "test", {addon.ADDON_IN_REPOSITORY: self.candidate} if placed is None else placed, linked)

    def test_a_snapshot_holds_the_committed_files_and_the_addon_and_leaves_the_repository_as_it_was(self) -> None:
        before = self.installed_state()
        with self.snapshot(linked=()) as copy:
            self.assertEqual(self.temp, copy.parent)
            self.assertEqual(b"CANDIDATE", (copy / addon.ADDON_IN_REPOSITORY).read_bytes())
            self.assertEqual(b"tracked\n", (copy / "sdk/tests/a.mjs").read_bytes())
            self.assertEqual(b"bench\n", (copy / "benchmarks/libfx/b.mjs").read_bytes())
            self.assertEqual("sdk", os.readlink(copy / "linked"))
            self.assertFalse((copy / "untracked.txt").exists())
            self.assertEqual(before, self.installed_state())
        self.assertEqual([], list(self.temp.iterdir()))
        self.assertEqual(before, self.installed_state())

    def test_a_tracked_file_changed_but_not_committed_is_refused_by_name(self) -> None:
        # A snapshot of HEAD would measure the commit and not the files on
        # disk, so a run with such a change is refused before anything is made.
        (self.repo / "sdk/tests/a.mjs").write_bytes(b"changed, not committed\n")
        with self.assertRaisesRegex(PgsoError, r"not committed: sdk/tests/a\.mjs; commit or stash them; the pipeline runs on HEAD"):
            with self.snapshot():
                self.fail("the block ran")
        self.assertEqual([], list(self.temp.iterdir()))

    def test_a_staged_rename_is_refused_by_both_names(self) -> None:
        subprocess.run(("git", "-C", str(self.repo), "mv", "sdk/tests/a.mjs", "sdk/tests/renamed.mjs"), check=True)
        with self.assertRaisesRegex(PgsoError, r"not committed: sdk/tests/renamed\.mjs, sdk/tests/a\.mjs; commit"):
            with self.snapshot():
                self.fail("the block ran")

    def test_a_placed_file_at_a_linked_folder_s_own_path_takes_its_place(self) -> None:
        with self.snapshot({"zig-out": self.candidate}) as copy:
            self.assertEqual(b"CANDIDATE", (copy / "zig-out").read_bytes())

    def test_the_other_build_outputs_are_links_to_the_repository_s_and_the_addon_its_own_file(self) -> None:
        core = self.repo / "zig-out" / "bin" / "fx-core.wasm"
        core.parent.mkdir(parents=True)
        core.write_bytes(b"CORE")
        with self.snapshot() as copy:
            self.assertEqual(b"CORE", (copy / "zig-out/bin/fx-core.wasm").read_bytes())
            placed = copy / addon.ADDON_IN_REPOSITORY
            self.assertFalse(placed.is_symlink())
            self.assertEqual(b"CANDIDATE", placed.read_bytes())
        self.assertEqual(b"INSTALLED", self.installed.read_bytes())
        self.assertEqual(b"CORE", core.read_bytes())

    def test_a_relative_repository_root_gives_links_that_lead_to_the_files(self) -> None:
        core = self.repo / "zig-out" / "bin" / "fx-core.wasm"
        core.parent.mkdir(parents=True)
        core.write_bytes(b"CORE")
        cwd = os.getcwd()
        os.chdir(self.root)
        self.addCleanup(os.chdir, cwd)
        with self.snapshot(repo=pathlib.Path("repo")) as copy:
            self.assertEqual(b"CORE", (copy / "zig-out/bin/fx-core.wasm").read_bytes())

    def test_a_linked_folder_and_a_tracked_file_under_the_outputs_are_kept(self) -> None:
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / "x.js").write_bytes(b"X")
        os.symlink(elsewhere, self.repo / "zig-out" / "linkdir")
        (self.repo / "zig-out" / "tracked.txt").write_bytes(b"TRACKED")
        subprocess.run(("git", "-C", str(self.repo), "add", "-f", "zig-out/tracked.txt"), check=True)
        commit(self.repo)
        with self.snapshot() as copy:
            self.assertEqual(b"X", (copy / "zig-out/linkdir/x.js").read_bytes())
            self.assertEqual(b"TRACKED", (copy / "zig-out/tracked.txt").read_bytes())

    def test_the_snapshot_is_removed_when_it_contains_read_only_directories(self) -> None:
        outside_ro = self.root / "outside-ro"
        outside_ro.mkdir()
        (outside_ro / "keep.txt").write_bytes(b"KEEP")
        outside_ro.chmod(0o500)
        self.addCleanup(lambda: outside_ro.chmod(0o700) if outside_ro.exists() else None)
        os.symlink(outside_ro, self.repo / "zig-out" / "ro-link")
        with self.snapshot() as copy:
            locked = copy / "locked"
            nested = locked / "nested"
            nested.mkdir(parents=True)
            (nested / "secret.txt").write_bytes(b"data")
            (nested / "secret.txt").chmod(0o400)
            nested.chmod(0o000)
            locked.chmod(0o500)
        self.assertEqual([], list(self.temp.iterdir()))
        # Symlink target outside the snapshot must never be chmodded or deleted.
        self.assertEqual(0o500, stat.S_IMODE(outside_ro.stat().st_mode))
        outside_ro.chmod(0o700)
        self.assertEqual(b"KEEP", (outside_ro / "keep.txt").read_bytes())

    def test_the_snapshot_removal_handler_chmods_and_retries_on_permission_error(self) -> None:
        # Exercise the rmtree error callback directly even when the upfront walk is bypassed.
        folder = self.temp / "direct-retry"
        locked = folder / "locked"
        locked.mkdir(parents=True)
        victim = locked / "file"
        victim.write_bytes(b"x")
        locked.chmod(0o500)
        self.addCleanup(lambda: (locked.exists() and locked.chmod(0o700), folder.exists() and shutil.rmtree(folder)))
        with mock.patch.object(repository_copy_module, "_restore_owner_access"):
            repository_copy_module._remove_snapshot(folder)
        self.assertFalse(folder.exists())

    def test_the_snapshot_is_removed_when_its_run_fails(self) -> None:
        with self.assertRaises(RuntimeError):
            with self.snapshot():
                raise RuntimeError("the run failed")
        self.assertEqual([], list(self.temp.iterdir()))
        self.assertEqual(b"INSTALLED", self.installed.read_bytes())

    def test_a_missing_or_empty_addon_fails_before_anything_is_made(self) -> None:
        empty = self.root / "empty.node"
        empty.write_bytes(b"")
        for source in (self.root / "missing.node", empty, self.root):
            with self.subTest(source=source.name):
                with self.assertRaisesRegex(PgsoError, "missing or empty"):
                    with self.snapshot({addon.ADDON_IN_REPOSITORY: source}):
                        self.fail("the block ran")
                self.assertEqual([], list(self.temp.iterdir()))
                self.assertEqual(b"INSTALLED", self.installed.read_bytes())

    def test_the_installed_addon_itself_can_be_the_addon_under_test(self) -> None:
        before = self.installed_state()
        with self.snapshot({addon.ADDON_IN_REPOSITORY: self.installed}) as copy:
            self.assertEqual(b"INSTALLED", (copy / addon.ADDON_IN_REPOSITORY).read_bytes())
        self.assertEqual(before, self.installed_state())

    def test_a_placed_path_that_is_not_plain_and_inside_the_snapshot_is_refused(self) -> None:
        # "" and "." are refused too, with no IsADirectoryError.
        for relative in ("", ".", "/etc/libfx.node", "../libfx.node", "zig-out/../../libfx.node", "zig-out//lib/libfx.node", "./libfx.node"):
            with self.subTest(relative=relative):
                with self.assertRaisesRegex(PgsoError, "plain relative path"):
                    with self.snapshot({relative: self.candidate}):
                        self.fail("the block ran")

    def test_a_placed_path_through_a_tracked_link_is_refused_and_writes_nothing_outside(self) -> None:
        outside = self.root / "outside"
        outside.mkdir()
        os.symlink(outside, self.repo / "escape")
        subprocess.run(("git", "-C", str(self.repo), "add", "escape"), check=True)
        commit(self.repo)
        with self.assertRaisesRegex(PgsoError, "not a folder of the snapshot"):
            with self.snapshot({"escape/pwned.node": self.candidate}, linked=()):
                self.fail("the block ran")
        self.assertEqual([], list(outside.iterdir()))
        self.assertEqual([], list(self.temp.iterdir()))

    def test_the_archive_s_pipes_are_closed_after_each_snapshot(self) -> None:
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always", ResourceWarning)
            with self.snapshot():
                pass
            gc.collect()
        self.assertEqual([], [str(warning.message) for warning in caught if issubclass(warning.category, ResourceWarning)])

    def test_a_linked_folder_that_is_a_tracked_link_out_of_the_snapshot_is_refused_and_writes_nothing_outside(self) -> None:
        # A tracked `out -> ../outside` leads to a folder beside the snapshot.
        outputs = self.root / "outside"
        outputs.mkdir()
        (outputs / "a.wasm").write_bytes(b"A")
        os.symlink("../outside", self.repo / "out")
        subprocess.run(("git", "-C", str(self.repo), "add", "out"), check=True)
        commit(self.repo)
        # From the snapshot, ../outside is this folder beside it.
        beside = self.temp / "outside"
        for there in (True, False):
            with self.subTest(beside_the_snapshot=there):
                if there:
                    beside.mkdir()
                with self.assertRaisesRegex(PgsoError, r"^out goes through out, which is not a folder of the snapshot$"):
                    with self.snapshot(linked=("out",)):
                        self.fail("the block ran")
                if there:
                    self.assertEqual([], list(beside.iterdir()))
                    beside.rmdir()
                self.assertEqual([], list(self.temp.iterdir()))

    def test_a_linked_folder_that_is_a_tracked_link_back_inside_the_snapshot_is_refused(self) -> None:
        # `out -> .` leads inside the snapshot; a walk through it would link
        # .git and the untracked files of the repository's root into the
        # snapshot's root.
        os.symlink(".", self.repo / "out")
        subprocess.run(("git", "-C", str(self.repo), "add", "out"), check=True)
        commit(self.repo)
        # A placed file in a tracked folder, so nothing else stops the run.
        with self.assertRaisesRegex(PgsoError, r"^out goes through out, which is not a folder of the snapshot$"):
            with self.snapshot({"sdk/candidate.node": self.candidate}, linked=("out",)) as copy:
                self.fail(f"the block ran, and the snapshot holds .git: {os.path.lexists(copy / '.git')}")
        self.assertEqual([], list(self.temp.iterdir()))

    def test_each_output_is_linked_once_when_linked_folders_repeat_or_nest(self) -> None:
        # A second walk does not go into the link the first one made.
        core = self.repo / "zig-out" / "bin" / "fx-core.wasm"
        core.parent.mkdir(parents=True)
        core.write_bytes(b"CORE")
        for linked in (("zig-out", "zig-out"), ("zig-out", "zig-out/bin"), ("zig-out/bin", "zig-out")):
            with self.subTest(linked=linked):
                with self.snapshot(linked=linked) as copy:
                    self.assertEqual(b"CORE", (copy / "zig-out/bin/fx-core.wasm").read_bytes())
                    self.assertEqual(core.parent.resolve(), (copy / "zig-out/bin").readlink())
                    self.assertEqual(b"CANDIDATE", (copy / addon.ADDON_IN_REPOSITORY).read_bytes())
                self.assertEqual([], list(self.temp.iterdir()))

    def test_git_s_own_error_is_shown_when_it_writes_no_tree(self) -> None:
        # The empty stream does not fail the read first, so the error is git's
        # own, not `empty file`.
        missing = "0" * 40
        with mock.patch("scripts.pgso.repository_copy._head", return_value=missing):
            with self.assertRaises(PgsoError) as raised:
                with self.snapshot():
                    self.fail("the block ran")
        self.assertRegex(str(raised.exception), rf"^git archive {missing} failed: fatal: ")
        self.assertNotIn("empty file", str(raised.exception))
        self.assertEqual([], list(self.temp.iterdir()))

    def test_an_untracked_output_beside_a_tracked_file_is_linked(self) -> None:
        # A tracked zig-out/bin/.gitkeep makes the snapshot hold zig-out/bin;
        # the untracked files there are still linked.
        outputs = self.repo / "zig-out" / "bin"
        (outputs / "sub").mkdir(parents=True)
        (outputs / ".gitkeep").write_bytes(b"")
        subprocess.run(("git", "-C", str(self.repo), "add", "-f", "zig-out/bin/.gitkeep"), check=True)
        commit(self.repo)
        (outputs / "fx-core.wasm").write_bytes(b"CORE")
        (outputs / "sub" / "deep.wasm").write_bytes(b"DEEP")
        with self.snapshot() as copy:
            self.assertEqual(b"CORE", (copy / "zig-out/bin/fx-core.wasm").read_bytes())
            self.assertEqual(b"DEEP", (copy / "zig-out/bin/sub/deep.wasm").read_bytes())
            self.assertFalse((copy / "zig-out/bin/.gitkeep").is_symlink())
            self.assertEqual(b"CANDIDATE", (copy / addon.ADDON_IN_REPOSITORY).read_bytes())
        self.assertEqual(b"INSTALLED", self.installed.read_bytes())


FAKE_NODE = """#!{python}
# Stands in for node: notes which addon a benchmark found, relative to the
# folder it runs in, as the libfx benchmarks do, and prints a report.
import json, os, pathlib, signal, sys
script = next(argument for argument in sys.argv[1:] if argument.endswith(".mjs"))
installed = pathlib.Path.cwd() / "zig-out" / "lib" / "libfx.node"
found = installed.read_bytes().decode() if installed.is_file() else "MISSING"
with open({log!r}, "a") as log:
    log.write(f"{{pathlib.Path(script).name}} {{found}}\\n")
if os.path.exists({block!r}):
    pathlib.Path({pid!r}).write_text(str(os.getpid()))
    with open({started!r}, "w") as started:
        started.write("started")
    signal.pause()
if script.endswith("bench-runtime.mjs"):
    print(json.dumps({{
        "warm_samples": [{{"prompt_at": 0, "first_text_at": 1, "completed_at": 2}}],
        "streams": [{{"chunks": 1, "bytes": 1, "rows": [{{"completion_ms": 1}}]}}],
    }}))
else:
    print(json.dumps({{"failures": []}}))
"""


class AddonRunTests(unittest.TestCase):
    """Each case is a run of `python3 -m
    scripts.pgso.addon measure` in a repository of its own, so the test never
    touches this checkout's addon."""

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        self.repo = self.root / "repo"
        shutil.copytree(SCRIPTS, self.repo / "scripts", ignore=shutil.ignore_patterns("__pycache__"))
        git_repository(self.repo, {"benchmarks/libfx/bench-runtime.mjs": b"", "benchmarks/libfx/bench-capacity.mjs": b""})
        self.installed = self.repo / "zig-out" / "lib" / "libfx.node"
        self.installed.parent.mkdir(parents=True)
        self.installed.write_bytes(b"INSTALLED")
        self.control = self.root / "control.node"
        self.control.write_bytes(b"CONTROL")
        self.candidate = self.root / "candidate.node"
        self.candidate.write_bytes(b"CANDIDATE")
        self.output = self.root / "speed"
        self.log = self.root / "node.log"
        self.block = self.root / "block"
        self.pid = self.root / "node.pid"
        self.started = self.root / "started"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        node = bin_dir / "node"
        node.write_text(FAKE_NODE.format(python=sys.executable, log=str(self.log), block=str(self.block), pid=str(self.pid), started=str(self.started)))
        node.chmod(node.stat().st_mode | stat.S_IXUSR)
        # The run makes its snapshots here, so a test sees each one.
        self.temp = self.root / "tmp"
        self.temp.mkdir()
        self.environment = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "PYTHONDONTWRITEBYTECODE": "1", "TMPDIR": str(self.temp)}

    def start(self, control: pathlib.Path, candidate: pathlib.Path) -> subprocess.Popen[bytes]:
        argv = (sys.executable, "-m", "scripts.pgso.addon", "measure", "--control", str(control), "--candidate", str(candidate),
                "--output-dir", str(self.output), "--rounds", "1")
        return subprocess.Popen(argv, cwd=self.repo, env=self.environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def run_measure(self, control: pathlib.Path, candidate: pathlib.Path) -> tuple[int, str]:
        """The exit code and what the run printed; its progress goes to stdout."""
        code, stdout, stderr = self.run_streams(control, candidate)
        return code, stdout + stderr

    def run_streams(self, control: pathlib.Path, candidate: pathlib.Path) -> tuple[int, str, str]:
        """The exit code, then what the run wrote to stdout and to stderr."""
        process = self.start(control, candidate)
        stdout, stderr = process.communicate(timeout=120)
        return process.returncode, stdout.decode(), stderr.decode()

    def assert_error_on_stderr(self, stdout: str, stderr: str, text: str) -> None:
        """The run's error, which names `text`, is a diagnostic, so it is on
        stderr and not on stdout (RULES.md H2)."""
        self.assertIn("[pgso] error: ", stderr, stdout + stderr)
        self.assertIn(text, stderr)
        self.assertNotIn("[pgso] error: ", stdout)

    def assert_measured(self, code: int, output: str) -> None:
        """The run measured both addons; the gate's verdict on the fake
        benchmarks' timings does not matter here."""
        self.assertNotIn("Traceback", output)
        self.assertIn(code, (0, 1), output)
        self.assertIn("measure: round 1 of 1", output)

    def assert_left_alone(self, expected: bytes | None) -> None:
        if expected is None:
            self.assertFalse(self.installed.exists())
        else:
            self.assertEqual(expected, self.installed.read_bytes())
        self.assertEqual([], sorted(self.installed.parent.glob("*.pgso-saved")))
        self.assertEqual([], sorted(self.temp.glob("fx-pgso-*")))

    def test_each_benchmark_loads_the_addon_under_test_and_the_installed_one_stays(self) -> None:
        self.assert_measured(*self.run_measure(self.control, self.candidate))
        self.assertEqual(
            sorted(["bench-runtime.mjs CONTROL", "bench-capacity.mjs CONTROL", "bench-runtime.mjs CANDIDATE", "bench-capacity.mjs CANDIDATE"]),
            sorted(self.log.read_text().splitlines()),
        )
        self.assert_left_alone(b"INSTALLED")

    def test_an_output_folder_under_zig_out_is_measured_and_names_each_snapshot(self) -> None:
        # The copies do not sit in the output folder, so one under zig-out does
        # not make the links reach into themselves without end.
        core = self.repo / "zig-out" / "bin" / "fx-core.wasm"
        core.parent.mkdir(parents=True)
        core.write_bytes(b"CORE")
        self.output = self.repo / "zig-out" / "speed"
        code, output = self.run_measure(self.control, self.candidate)
        self.assert_measured(code, output)
        self.assertIn(": running from a snapshot of ", output)
        self.assert_left_alone(b"INSTALLED")

    def test_the_installed_addon_as_the_control_is_measured_and_left_in_place(self) -> None:
        self.assert_measured(*self.run_measure(self.installed, self.candidate))
        self.assertIn("bench-runtime.mjs INSTALLED", self.log.read_text().splitlines())
        self.assert_left_alone(b"INSTALLED")

    def test_a_missing_candidate_fails_cleanly_and_leaves_the_installed_addon(self) -> None:
        code, stdout, stderr = self.run_streams(self.control, self.root / "missing.node")
        self.assertEqual(1, code, stdout + stderr)
        self.assert_error_on_stderr(stdout, stderr, "missing or empty")
        self.assertNotIn("Traceback", stdout + stderr)
        self.assert_left_alone(b"INSTALLED")

    def test_a_stale_backup_from_another_run_is_never_put_in_place(self) -> None:
        self.installed.unlink()
        stale = self.installed.with_name("libfx.node.pgso-saved")
        stale.write_bytes(b"STALE")
        self.assert_measured(*self.run_measure(self.control, self.candidate))
        self.assertFalse(self.installed.exists())
        # The backup is not this run's, so it stays where it was.
        self.assertEqual(b"STALE", stale.read_bytes())

    def test_sigterm_mid_run_ends_it_as_an_error_and_leaves_the_installed_addon(self) -> None:
        self.block.write_text("block")
        os.mkfifo(self.started)
        process = self.start(self.control, self.candidate)
        benchmark = None
        try:
            # Opening the FIFO waits for the benchmark to open it, mid-run.
            with open(self.started) as started:
                self.assertEqual("started", started.read())
            benchmark = int(self.pid.read_text())
            stopped = time.monotonic()
            process.send_signal(signal.SIGTERM)
            stdout, stderr = process.communicate(timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            # The benchmark runs in its own session, so a run that leaves it
            # behind leaves it running; it is stopped here, so a failing run
            # of this test leaves no process behind either.
            outlived = benchmark is not None and running(benchmark)
            if outlived:
                os.kill(benchmark, signal.SIGKILL)
        # The benchmark the run started is gone with it.
        self.assertFalse(outlived, f"the benchmark {benchmark} outlived the run")
        # The stop does not wait for the SIGKILL after the grace to end a
        # benchmark that ignores SIGTERM, and the run still ends as cancelled.
        self.assertLess(time.monotonic() - stopped, child_process.STOP_GRACE_SECONDS, "the stop waited for its grace")
        output = (stdout + stderr).decode()
        self.assertEqual(1, process.returncode, output)
        self.assert_error_on_stderr(stdout.decode(), stderr.decode(), "cancelled by SIGTERM")
        self.assert_left_alone(b"INSTALLED")

    def test_sigterm_while_the_snapshot_is_written_stops_git_archive_too(self) -> None:
        archive_pid = self.root / "archive.pid"
        os.mkfifo(self.started)
        # A git that, asked for an archive, notes its pid, says so, and writes
        # nothing, so the run waits on it; any other command is the real git's.
        git = pathlib.Path(self.environment["PATH"].split(os.pathsep)[0]) / "git"
        git.write_text(
            "#!/bin/sh\n"
            'for argument in "$@"; do\n'
            '  if [ "$argument" = archive ]; then\n'
            f"    echo $$ > {shlex.quote(str(archive_pid))}\n"
            f"    printf started > {shlex.quote(str(self.started))}\n"
            "    exec sleep 600\n"
            "  fi\n"
            "done\n"
            f'exec {shlex.quote(shutil.which("git") or "git")} "$@"\n'
        )
        git.chmod(0o755)
        process = self.start(self.control, self.candidate)
        archive = None
        try:
            # Opened without waiting, so a run that never gets there fails here.
            reader = os.open(self.started, os.O_RDONLY | os.O_NONBLOCK)
            said = b""
            deadline = time.monotonic() + 60
            while said != b"started" and time.monotonic() < deadline and process.poll() is None:
                try:
                    said += os.read(reader, 16)
                except BlockingIOError:
                    pass
                time.sleep(0.05)
            os.close(reader)
            self.assertEqual(b"started", said)
            archive = int(archive_pid.read_text())
            stopped = time.monotonic()
            process.send_signal(signal.SIGTERM)
            stdout, stderr = process.communicate(timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            outlived = archive is not None and running(archive)
            if outlived:
                os.kill(archive, signal.SIGKILL)
        self.assertFalse(outlived, f"git archive {archive} outlived the run")
        self.assertLess(time.monotonic() - stopped, child_process.STOP_GRACE_SECONDS, "the stop waited for its grace")
        output = (stdout + stderr).decode()
        self.assertEqual(1, process.returncode, output)
        self.assert_error_on_stderr(stdout.decode(), stderr.decode(), "cancelled by SIGTERM")
        self.assert_left_alone(b"INSTALLED")


class AddonInputTests(unittest.TestCase):
    def test_target_flags_that_are_not_shell_words_fail_as_a_pipeline_error(self) -> None:
        with self.assertRaisesRegex(PgsoError, "--target-flags is not a list of shell words"):
            addon.parse_target_flags("-Dcpu='baseline")

    def test_one_target_flag_is_given_with_an_equals_sign(self) -> None:
        arguments = addon._parser().parse_args(["build", "--llvm-bin", "/llvm", "--output-dir", "/out", "--target-flags=-Dcpu=baseline"])
        self.assertEqual(["-Dcpu=baseline"], addon.parse_target_flags(arguments.target_flags))

    def test_the_llvm_version_must_match_exactly(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            for printed, accepted in (("22.1.8", True), ("22.1.80", False), ("122.1.8", False), ("22.1.9", False)):
                with self.subTest(printed=printed):
                    tool = pathlib.Path(folder) / "opt"
                    tool.write_text(f"#!/bin/sh\necho 'LLVM version {printed}'\n")
                    tool.chmod(0o755)
                    if accepted:
                        self.assertEqual(printed, require_llvm_version(tool, "opt"))
                    else:
                        with self.assertRaisesRegex(PgsoError, "requires LLVM 22.1.8"):
                            require_llvm_version(tool, "opt")

    def test_apply_profile_uses_large_cap_and_fails_closed_on_truncation(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            paths = addon.AddonPaths(root)
            paths.logs.mkdir(parents=True)
            paths.bitcode.write_bytes(b"BC\xc0\xde")
            profile = root / "merged.profdata"
            profile.write_bytes(b"prof")
            warnings_file = root / "addon-warnings.txt"
            warnings_file.write_text(
                "warning: /tmp/addon.bc: function control flow change detected (hash mismatch) func_one\n"
                "warning: /tmp/addon.bc: function control flow change detected (hash mismatch) func_two\n",
                encoding="utf-8",
            )
            fake_opt = root / "opt"
            fake_opt.write_text(
                "#!/usr/bin/env python3\n"
                "import pathlib, sys\n"
                f"sys.stderr.write(pathlib.Path({str(warnings_file)!r}).read_text(encoding='utf-8'))\n"
                "out = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])\n"
                "out.parent.mkdir(parents=True, exist_ok=True)\n"
                "out.write_bytes(b'BC\\xc0\\xde')\n",
                encoding="utf-8",
            )
            fake_opt.chmod(0o755)
            tools = types.SimpleNamespace(llvm=lambda name: fake_opt)
            with (
                mock.patch.object(addon, "LARGE_OUTPUT_CHARS", 128),
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
                self.assertRaisesRegex(
                    PgsoError, "addon profile use stderr exceeded the 128 character capture limit"
                ),
            ):
                addon.apply_profile(tools, paths, profile)

            # Verify >1 MiB hash-mismatch stderr is captured in full when under LARGE_OUTPUT_CHARS.
            line = "warning: /tmp/addon.bc: function control flow change detected (hash mismatch) core.addon.func_{:05d}\n"
            warnings_file.write_text("".join(line.format(i) for i in range(12_000)), encoding="utf-8")
            with (
                mock.patch.object(addon, "SIZE_PASSES", ()),
                mock.patch.object(addon, "_run", side_effect=lambda _t, argv, _p, _l: pathlib.Path(argv[-1]).write_bytes(b"BC\xc0\xde")),
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                _final, mismatched = addon.apply_profile(tools, paths, profile)
            self.assertEqual(12_000, len(mismatched))


if __name__ == "__main__":
    unittest.main()
