from __future__ import annotations

import json
import pathlib
import struct
import tempfile
import unittest
from unittest import mock

from scripts.pgso import addon, qualify
from scripts.pgso.model import PgsoError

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

    def test_each_difference_the_host_can_see_is_a_problem(self) -> None:
        for change in (
            {"exports": ["napi_register_module_v1", "__llvm_profile_runtime"]},
            {"profile_sections": ["__llvm_prf_cnts"]},
            {"unwind_sections": [".eh_frame"]},
            {"frame_records": 3599},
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
        source = (addon.REPO_ROOT / "scripts" / "pgso" / "ir_size.py").read_text(encoding="utf-8")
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


if __name__ == "__main__":
    unittest.main()
