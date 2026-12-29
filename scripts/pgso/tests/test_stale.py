from __future__ import annotations

import contextlib
import dataclasses
import datetime
import hashlib
import inspect
import io
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

from scripts.pgso import pipeline, runner, stale
from scripts.pgso.model import PgsoError
from scripts.tests.imported_helpers import covered, imported_helpers, scripts_run_by
from scripts.tests.workflow_text import has_line, key_value, permissions_entries, trigger_blocks, workflow_jobs

PGSO = pathlib.Path(__file__).resolve().parents[1]


def mismatch(name: str, kind: str = "control flow", which: str = "hash") -> str:
    return f"warning: /tmp/fx.bc: function {kind} change detected ({which} mismatch) {name} Hash = 1234"


LINUX_JOB = "Stale-profile PGSO candidate (Linux arm64)"
RETURN_PATH = "warning: /tmp/fx.bc: Profile in core.loop partially ignored, possibly due to the lack of a return path."


def missing(name: str) -> str:
    return f"warning: /tmp/fx.bc: no profile data available for function {name} Hash = 742261418966908927 up to 0 count discarded"


def records(mismatched=(), missing_names=(), exempt=()) -> stale.StaleRecords:
    return stale.StaleRecords(frozenset(mismatched), frozenset(missing_names), frozenset(exempt))


INSTRUMENTED_IR = (
    'source_filename = "fx"\n'
    '@"__profc_fx_Store(.{ .a = 1 }).load" = private global [3 x i64] zeroinitializer, section "__llvm_prf_cnts", comdat, align 8\n'
    '@"__profd_fx_Store(.{ .a = 1 }).load" = private global { i64, i64, i64, i64, ptr, ptr, i32, [3 x i16], i32 } '
    '{ i64 6074018186061122157, i64 382993475055910911, i64 sub (i64 ptrtoint (ptr @"__profc_fx_Store(.{ .a = 1 }).load" to i64)\n'
    '@__profc_fx_norec = private global [2 x i64] zeroinitializer, section "__llvm_prf_cnts", comdat, align 8\n'
    '@__profd_fx_norec = private global { i64, i64, i64, i64, ptr, ptr, i32, [3 x i16], i32 } '
    '{ i64 -545198268052717695, i64 742261418966908927, i64 sub (i64 ptrtoint (ptr @__profc_fx_norec to i64)\n'
    '@__profc_main = private global [2 x i64] zeroinitializer, section "__llvm_prf_cnts", comdat, align 8\n'
    '@__profd_main = private global { i64, i64, i64, i64, ptr, ptr, i32, [3 x i16], i32 } '
    '{ i64 -2624081020897602054, i64 742261418966908927, i64 sub (i64 ptrtoint (ptr @__profc_main to i64)\n'
)


class StaleWarningTests(unittest.TestCase):
    def test_both_lines_llvm_writes_are_read_by_name(self) -> None:
        # The lines LLVM 22 writes, the second only with -pgo-warn-missing-function.
        stderr = "\n".join([
            "warning: /home/runner/work/_temp/fx-pgso-stale/candidate/fx.opt-size.bc: function control flow change detected"
            " (hash mismatch) core.shared.text_utils.SecretSpans.nextBefore Hash = 925191747010082791 up to 19387263 count discarded",
            missing("mem.Allocator.free__func_16513"),
            mismatch("core.a", "basic block count", "counter"),
            RETURN_PATH,
        ])
        mismatched, missing_names, rest = stale.split_stale_warnings(stderr)
        self.assertEqual({"core.shared.text_utils.SecretSpans.nextBefore", "core.a"}, mismatched)
        self.assertEqual({"mem.Allocator.free__func_16513"}, missing_names)
        self.assertEqual(RETURN_PATH, rest)

    def test_a_name_with_spaces_is_read_whole(self) -> None:
        # Lines LLVM 22 wrote on the Dec 11 night's own commit.
        spaced = (
            "core.app.crash_panic.SimplePanic((function 'handle')).inactiveUnionField__func_2175",
            "core.auth.subscription_session.Store(.{ .auth_file_name = &.{ ... }[0..(...)], .mutation_lock_file_name ="
            " &.{ ... }[0..(...)], .trace_label = &.{ ... }[0..(...)] },error.InvalidChatGptAuthSession,"
            "error.ChatGptOAuthUnavailable).load",
        )
        stderr = "\n".join(
            [f"warning: /home/runner/work/_temp/fx-pgso-stale/ir/pgso/fx.bc: no profile data available for function {name}"
             " Hash = 381145081723147342 up to 0 count discarded" for name in spaced]
            + [mismatch("Store(.{ .a = 1 }).load")]
        )
        mismatched, missing_names, rest = stale.split_stale_warnings(stderr)
        self.assertEqual(set(spaced), missing_names)
        self.assertEqual({"Store(.{ .a = 1 }).load"}, mismatched)
        self.assertEqual("", rest)

    def test_a_warning_with_other_text_after_it_is_strict_stderr(self) -> None:
        for line in (mismatch("core.a") + " up to 12 count discarded and more", missing("core.b") + " extra"):
            with self.assertRaisesRegex(PgsoError, "unexpected stderr"):
                stale.stale_profile_use_stderr(line)

    def test_the_real_run_strips_only_record_warnings_then_applies_the_strict_rule(self) -> None:
        stale.stale_profile_use_stderr("\n".join([mismatch("core.a"), missing("core.b"), RETURN_PATH, ""]))
        with self.assertRaisesRegex(PgsoError, "profile use wrote unexpected stderr: error: something broke"):
            stale.stale_profile_use_stderr(mismatch("core.a") + "\nerror: something broke")
        many_return_paths = "\n".join(RETURN_PATH.replace("core.loop", f"core.loop{index}") for index in range(pipeline.MAX_RETURN_PATH_WARNINGS + 1))
        with self.assertRaisesRegex(PgsoError, "lost part of their profile"):
            stale.stale_profile_use_stderr(many_return_paths)

    def test_the_probe_applies_the_strict_rule_too(self) -> None:
        with self.assertRaisesRegex(PgsoError, "unexpected stderr"):
            stale.StaleRecords.from_probe(missing("core.b") + "\nerror: something broke")


class TreatmentTests(unittest.TestCase):
    def test_every_function_without_a_usable_record_is_treated_but_the_exempt(self) -> None:
        # The nightly removes the startup-exempt functions' records on purpose,
        # so they stay unprofiled, not cold.
        found = stale.StaleRecords.from_probe(
            "\n".join([mismatch("core.changed"), missing("core.renamed__func_7"), missing("core.startup_cold")]),
            frozenset({"core.startup_cold"}),
        )
        self.assertEqual(("core.changed", "core.renamed__func_7"), found.unusable)

    def test_a_renumbered_zig_generic_is_any_name_with_a_func_number(self) -> None:
        for name in ("mem.Allocator.free__func_16513", "core.app.crash_panic.SimplePanic((function 'handle')).inactiveUnionField__func_2175",
                     "Io.concurrent__func_402.TypeErased.start"):
            self.assertTrue(stale.is_renumbered_generic(name), name)
        for name in ("heap.ArenaAllocator.deinit", "core.func_table.lookup", "c.errno__func", "a__funcs_1"):
            self.assertFalse(stale.is_renumbered_generic(name), name)

    def test_the_share_counts_drift_and_leaves_renumbered_generics_apart(self) -> None:
        found = records(
            mismatched=("core.changed", "mem.free__func_9"),
            missing_names=("core.new", "mem.free__func_12", "Io.print__func_27", "core.startup_cold"),
            exempt=("core.startup_cold",),
        )
        # A mismatched generic changed its code, so it counts; a generic with
        # no record only moved its number.
        self.assertEqual(("Io.print__func_27", "mem.free__func_12"), found.renumbered)
        self.assertEqual(("core.changed", "core.new", "mem.free__func_9"), found.drifted)
        # Every one of them still gets a zero-count record.
        self.assertEqual(("Io.print__func_27", "core.changed", "core.new", "mem.free__func_12", "mem.free__func_9"), found.unusable)
        self.assertEqual(3 / 30, found.check_share(30))
        many_renumbered = records(missing_names=[f"g__func_{index}" for index in range(50)])
        self.assertEqual(0.0, many_renumbered.check_share(100))

    def test_the_share_counts_records_that_do_not_fit_and_functions_with_none(self) -> None:
        share = records(mismatched=("a",), missing_names=("b", "c"), exempt=("c",)).check_share(20)
        self.assertEqual(2 / 20, share)
        limit = int(100 * stale.MAX_STALE_MISMATCH_SHARE)
        records(missing_names=[f"f{index}" for index in range(limit)]).check_share(100)
        with self.assertRaisesRegex(PgsoError, f"{limit + 1} of 100 profiled functions drifted"):
            records(mismatched=["m"], missing_names=[f"f{index}" for index in range(limit)]).check_share(100)
        with self.assertRaisesRegex(PgsoError, "no functions"):
            records().check_share(0)

    def fake_runs(self, stdout: str = "", stderr: str = ""):
        calls = []

        def run(argv, **options):
            argv = list(map(str, argv))
            calls.append((argv, options))
            if "-o" in argv:
                pathlib.Path(argv[argv.index("-o") + 1]).write_bytes(b"BC\xc0\xde")
            return types.SimpleNamespace(stdout=stdout, stderr=stderr)

        return run, calls

    def paths(self) -> pipeline.PipelinePaths:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        paths = pipeline.PipelinePaths.create(pathlib.Path(temp.name) / "out")
        paths.bitcode.parent.mkdir(parents=True, exist_ok=True)
        paths.bitcode.write_bytes(b"BC\xc0\xde unmarked")
        return paths

    def toolchain(self):
        return types.SimpleNamespace(
            opt=pathlib.Path("/llvm/bin/opt"), llvm_bin=pathlib.Path("/llvm/bin"), llvm_profdata=pathlib.Path("/llvm/bin/llvm-profdata"),
            libllvm=pathlib.Path("/llvm/lib/libLLVM.so"), target="aarch64-linux",
        )

    def test_the_instrumented_module_gives_each_function_its_record_shape(self) -> None:
        # Lines llvm-dis 22 printed for a module instrumented with the
        # nightly's GENERATION_FLAGS.
        instrumented = stale.InstrumentedFunctions.from_ir(INSTRUMENTED_IR.splitlines(keepends=True))
        self.assertEqual("fx", instrumented.source_filename)
        self.assertEqual(("fx;norec", 742261418966908927, 1), instrumented.record_name("norec"))
        self.assertEqual(("fx;Store(.{ .a = 1 }).load", 382993475055910911, 2), instrumented.record_name("Store(.{ .a = 1 }).load"))
        self.assertEqual(("main", 742261418966908927, 1), instrumented.record_name("main"))
        self.assertIsNone(instrumented.record_name("gone"))

    def test_each_treated_function_gets_a_record_of_zero_counts(self) -> None:
        instrumented = stale.InstrumentedFunctions.from_ir(INSTRUMENTED_IR.splitlines(keepends=True))
        text, unknown = stale.zero_records(("Store(.{ .a = 1 }).load", "gone", "norec"), instrumented)
        self.assertEqual(["gone"], unknown)
        self.assertEqual(
            "# IR level Instrumentation Flag\n:ir\n\n"
            "fx;Store(.{ .a = 1 }).load\n# Func Hash:\n382993475055910911\n# Num Counters:\n2\n# Counter Values:\n0\n0\n\n"
            "fx;norec\n# Func Hash:\n742261418966908927\n# Num Counters:\n1\n# Counter Values:\n0\n\n",
            text,
        )

    NIGHT_TEXT = (
        # The head of the text llvm-profdata 22 wrote for the Dec 12 night's merged profile.
        "# IR level Instrumentation Flag\n:ir\n:temporal_prof_traces\n# Num Temporal Profile Traces:\n1\n"
        "# Temporal Profile Trace Stream Size:\n2\n# Weight:\n1\nfx;c.string.strchrnul,fx;mem.Allocator.free__func_871\n"
        "fx;mem.Allocator.free__func_871\n# Func Hash:\n582517997505570919\n# Num Counters:\n2\n# Counter Values:\n2526\n2492\n\n"
        "main\n# Func Hash:\n742261418966908927\n# Num Counters:\n1\n# Counter Values:\n1\n\n"
    )

    def test_the_nights_text_profile_is_read_record_by_record(self) -> None:
        self.assertEqual(
            {
                "fx;mem.Allocator.free__func_871": stale.NightRecord(582517997505570919, (2526, 2492)),
                "main": stale.NightRecord(742261418966908927, (1,)),
            },
            stale.night_records(self.NIGHT_TEXT.splitlines()),
        )

    def test_crlf_text_reads_the_same(self) -> None:
        self.assertEqual(stale.night_records(self.NIGHT_TEXT.splitlines()), stale.night_records(self.NIGHT_TEXT.replace("\n", "\r\n").split("\n")))

    def test_text_that_cannot_be_read_whole_is_refused(self) -> None:
        record = "fx;f__func_1\n# Func Hash:\n77\n# Num Counters:\n3\n# Counter Values:\n"
        cases = {
            "no function record": "",
            "no function record ": "# IR level Instrumentation Flag\n:ir\n:temporal_prof_traces\n# Num Temporal Profile Traces:\n0\n",
            "no function record  ": "hello\nworld\n\x00\xff garbage\n",
            "1 of its 3 counter values": record + "5\n",
            "cut short": record[: record.index("# Num Counters:")],
            "cut short ": "main\n# Func Hash:\n1\n# Counter Values:\n1\n2\n3\n\n",
            "counter value that is not a number": record + "5\n6\nmain\n# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n1\n",
            "more than its 3 counter values": record + "5\n6\n7\n8\n",
            "hash that is not a number": "main\n# Func Hash:\nabc\n# Num Counters:\n1\n# Counter Values:\n1\n",
            "counter count that is not a number": "main\n# Func Hash:\n1\n# Num Counters:\n-\n# Counter Values:\n1\n",
        }
        for message, text in cases.items():
            with self.subTest(message), self.assertRaisesRegex(PgsoError, message.strip()):
                stale.night_records(text.splitlines())

    def generics(self, *records: tuple[str, int, tuple[int, ...]]) -> dict[str, list]:
        grouped: dict[str, list] = {}
        for name, function_hash, counts in records:
            grouped.setdefault(stale.generic_base(name), []).append(stale.NightRecord(function_hash, counts))
        return grouped

    def test_a_renumbered_generic_takes_the_counts_of_the_one_matching_record(self) -> None:
        night = self.generics(("fx;mem.free__func_9", 77, (5, 3)), ("fx;mem.alloc__func_9", 77, (8, 8)))
        self.assertEqual(((5, 3), stale.UNIQUE), stale.generic_counts("fx;mem.free__func_12", 77, 2, night))

    def test_several_matching_records_give_their_element_wise_maximum(self) -> None:
        night = self.generics(("fx;mem.free__func_9", 77, (5, 0, 1)), ("fx;mem.free__func_10", 77, (2, 7, 1)), ("fx;mem.free__func_11", 77, (0, 0, 4)))
        self.assertEqual(((5, 7, 4), stale.AMBIGUOUS), stale.generic_counts("fx;mem.free__func_12", 77, 3, night))

    def test_no_matching_record_gives_zero_counts(self) -> None:
        night = self.generics(("fx;mem.alloc__func_9", 77, (5, 3)))
        self.assertEqual(((0, 0), stale.UNMATCHED), stale.generic_counts("fx;mem.free__func_12", 77, 2, night))
        self.assertEqual(((0, 0), stale.UNMATCHED), stale.generic_counts("fx;mem.free__func_12", 77, 2, {}))

    def test_a_record_with_another_hash_or_counter_count_is_never_copied(self) -> None:
        night = self.generics(("fx;mem.free__func_9", 78, (5, 3)), ("fx;mem.free__func_10", 77, (9, 9, 9)))
        self.assertEqual(((0, 0), stale.UNMATCHED), stale.generic_counts("fx;mem.free__func_12", 77, 2, night))
        # With one fitting record among them, only that one counts.
        night = self.generics(("fx;mem.free__func_9", 78, (50, 30)), ("fx;mem.free__func_10", 77, (90, 90, 90)), ("fx;mem.free__func_11", 77, (1, 2)))
        self.assertEqual(((1, 2), stale.UNIQUE), stale.generic_counts("fx;mem.free__func_12", 77, 2, night))

    def test_only_renumbered_generics_take_counts_and_the_rest_get_zeros(self) -> None:
        instrumented = stale.InstrumentedFunctions("fx", {
            stale.name_hash("fx;mem.free__func_12"): (77, 2),
            stale.name_hash("fx;mem.alloc__func_13"): (77, 2),
            stale.name_hash("fx;core.changed"): (5, 1),
            stale.name_hash("fx;mem.calloc__func_14"): (77, 2),
        })
        night = {"fx;mem.free__func_9": stale.NightRecord(77, (5, 3)), "fx;mem.alloc__func_9": stale.NightRecord(77, (6, 6)), "fx;core.changed": stale.NightRecord(4, (9,))}
        # free__func_12 is a renumbered generic; alloc__func_13 has a record
        # that no longer fits, so its code changed and it stays at zero.
        # calloc__func_14 has no night record of its base name, and
        # gone__func_1 no instrumentation data.
        renumbered = frozenset({"mem.free__func_12", "mem.calloc__func_14", "gone__func_1"})
        text, unknown, found_by = stale.stale_records(
            ("core.changed", "gone__func_1", "mem.alloc__func_13", "mem.calloc__func_14", "mem.free__func_12"), instrumented, renumbered=renumbered, night=night
        )
        self.assertEqual(["gone__func_1"], unknown)
        self.assertEqual({"unique": 1, "ambiguous": 0, "unmatched": 1, "no_instrumentation": 1}, found_by)
        # Every renumbered generic is counted once.
        self.assertEqual(len(renumbered), sum(found_by.values()))
        self.assertIn("fx;mem.calloc__func_14\n# Func Hash:\n77\n# Num Counters:\n2\n# Counter Values:\n0\n0\n\n", text)
        self.assertIn("fx;mem.free__func_12\n# Func Hash:\n77\n# Num Counters:\n2\n# Counter Values:\n5\n3\n\n", text)
        self.assertIn("fx;mem.alloc__func_13\n# Func Hash:\n77\n# Num Counters:\n2\n# Counter Values:\n0\n0\n\n", text)
        self.assertIn("fx;core.changed\n# Func Hash:\n5\n# Num Counters:\n1\n# Counter Values:\n0\n\n", text)

    def test_a_renumbered_generic_reads_the_nights_profile_as_text_and_leaves_no_copy(self) -> None:
        paths = self.paths()
        paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        paths.merged_profile.write_bytes(b"night")
        run, calls = self.fake_runs()
        ir = INSTRUMENTED_IR + (
            '@"__profc_fx_mem.Allocator.free__func_12" = private global [3 x i64] zeroinitializer, section "__llvm_prf_cnts", comdat, align 8\n'
            f'@"__profd_fx_mem.Allocator.free__func_12" = private global {{ i64, i64 }} {{ i64 {stale.name_hash("fx;mem.Allocator.free__func_12")}, i64 582517997505570919,\n'
        )

        def run_with_files(argv, **options):
            argv = list(map(str, argv))
            result = run(argv, **options)
            if argv[0].endswith("llvm-dis"):
                pathlib.Path(argv[-1]).write_text(ir)
            elif "--text" in argv:
                pathlib.Path(argv[-1]).write_text(self.NIGHT_TEXT)
            elif "merge" in argv:
                pathlib.Path(argv[-1]).write_bytes(b"merged")
            return result

        with mock.patch.object(stale, "run_checked", run_with_files), mock.patch.object(stale, "instrumentation_argv", lambda toolchain, paths: ("/llvm/bin/opt", str(paths.bitcode), "-o", str(paths.instrumented_bitcode))), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            paths.instrumented_bitcode.parent.mkdir(parents=True, exist_ok=True)
            found = records(missing_names=("mem.Allocator.free__func_12", "Io.Writer.print__func_27"))
            added, unknown, generics = stale.add_zero_records(self.toolchain(), paths, found)
        self.assertEqual((1, ["Io.Writer.print__func_27"], {"unique": 1, "ambiguous": 0, "unmatched": 0, "no_instrumentation": 1}), (added, unknown, generics))
        self.assertEqual(len(found.renumbered), sum(generics.values()))
        text_call, text_options = next((argv, options) for argv, options in calls if "--text" in argv)
        self.assertEqual(
            [
                "/llvm/bin/llvm-profdata",
                "merge",
                "--text",
                pipeline.TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
                str(paths.merged_profile),
            ],
            text_call[:5],
        )
        self.assertIs(True, text_options.get("require_empty_stderr"))
        self.assertFalse((paths.logs / "stale-night-profile.proftext").exists())
        self.assertIn("fx;mem.Allocator.free__func_12\n# Func Hash:\n582517997505570919\n# Num Counters:\n2\n# Counter Values:\n2526\n2492\n", (paths.logs / "stale-zero-records.proftext").read_text())

    def test_the_records_are_merged_into_the_nights_profile_and_the_bitcode_is_untouched(self) -> None:
        paths = self.paths()
        paths.merged_profile.parent.mkdir(parents=True, exist_ok=True)
        paths.merged_profile.write_bytes(b"night")
        run, calls = self.fake_runs()

        def run_with_listing(argv, **options):
            result = run(argv, **options)
            if str(argv[0]).endswith("llvm-dis"):
                pathlib.Path(list(map(str, argv))[-1]).write_text(INSTRUMENTED_IR)
            if "merge" in list(map(str, argv)):
                pathlib.Path(list(map(str, argv))[-1]).write_bytes(b"merged")
            return result

        with mock.patch.object(stale, "run_checked", run_with_listing), mock.patch.object(stale, "instrumentation_argv", lambda toolchain, paths: ("/llvm/bin/opt", "-pgo-kind=pgo-instr-gen-pipeline", str(paths.bitcode), "-o", str(paths.instrumented_bitcode))):
            paths.instrumented_bitcode.parent.mkdir(parents=True, exist_ok=True)
            added, unknown, generics = stale.add_zero_records(self.toolchain(), paths, records(mismatched=("norec",), missing_names=("gone",)))
        self.assertEqual((1, ["gone"], {"unique": 0, "ambiguous": 0, "unmatched": 0, "no_instrumentation": 0}), (added, unknown, generics))
        # No renumbered generic, so the night's profile is not read as text.
        self.assertFalse(any("--text" in argv for argv, _ in calls))
        merge = next(argv for argv, _ in calls if "merge" in argv)
        self.assertEqual(
            ["/llvm/bin/llvm-profdata", "merge", pipeline.TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG],
            merge[:3],
        )
        self.assertIn("fx;norec\n", (paths.logs / "stale-zero-records.proftext").read_text())
        self.assertEqual(b"merged", paths.merged_profile.read_bytes())
        self.assertEqual(b"BC\xc0\xde unmarked", paths.bitcode.read_bytes())
        self.assertFalse(paths.instrumented_bitcode.exists())
        self.assertFalse(paths.instrumented_bitcode.with_suffix(".ll").exists())

    def test_nothing_is_added_when_every_record_fits(self) -> None:
        paths = self.paths()
        run, calls = self.fake_runs()
        with mock.patch.object(stale, "run_checked", run):
            self.assertEqual((0, [], {"unique": 0, "ambiguous": 0, "unmatched": 0, "no_instrumentation": 0}), stale.add_zero_records(self.toolchain(), paths, records(missing_names=("x",), exempt=("x",))))
        self.assertEqual([], calls)

    def test_the_probe_runs_profile_use_naming_missing_records_and_keeps_no_bitcode(self) -> None:
        paths = self.paths()
        run, calls = self.fake_runs(stderr="\n".join([mismatch("core.b"), missing("core.a")]))
        with mock.patch.object(stale, "run_checked", run), mock.patch.object(stale, "profile_use_argv", lambda toolchain, paths, output=None: ("/llvm/bin/opt", "--disable-vp", "-profile-file=p", "in.bc", "-o", str(output))):
            found = stale.probe_profile_use(self.toolchain(), paths, frozenset())
        argv = calls[0][0]
        self.assertEqual(["/llvm/bin/opt", "-pgo-warn-missing-function", "--disable-vp"], argv[:3])
        self.assertFalse(pathlib.Path(argv[argv.index("-o") + 1]).exists())
        self.assertEqual(("core.a", "core.b"), found.unusable)

    def _write_fake_opt(self, directory: pathlib.Path, warnings_file: pathlib.Path) -> pathlib.Path:
        script = directory / "fake-opt.py"
        script.write_text(
            f"""#!{sys.executable}
import pathlib, sys
warnings = pathlib.Path({str(warnings_file)!r}).read_text(encoding="utf-8")
sys.stderr.write(warnings)
if "-o" in sys.argv:
    pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"BC\\xc0\\xde")
""",
            encoding="utf-8",
        )
        script.chmod(0o755)
        return script

    def _over_one_mib_warnings(self) -> tuple[str, int, str, str]:
        first = "core.first_missing_before_one_mib"
        last = "core.last_mismatched_after_one_mib"
        lines = [missing(first)]
        padding_count = 0
        total_chars = len(lines[0]) + 1
        while total_chars <= runner.MAX_CAPTURED_OUTPUT_CHARS + 65536:
            line = missing(f"core.padded.generic_name_{padding_count:05d}__func_{padding_count}")
            lines.append(line)
            total_chars += len(line) + 1
            padding_count += 1
        lines.append(mismatch(last))
        return "\n".join(lines) + "\n", padding_count + 2, first, last

    def test_probe_reads_full_stderr_over_one_mib_and_counts_every_warning(self) -> None:
        paths = self.paths()
        warnings_text, expected_total, first, last = self._over_one_mib_warnings()
        self.assertGreater(len(warnings_text), runner.MAX_CAPTURED_OUTPUT_CHARS)
        warnings_file = paths.root / "probe-warnings.txt"
        warnings_file.write_text(warnings_text, encoding="utf-8")
        fake_opt = self._write_fake_opt(paths.root, warnings_file)
        with (
            mock.patch.object(
                stale,
                "profile_use_argv",
                lambda toolchain, paths, output=None: (str(fake_opt), "--disable-vp", "-o", str(output)),
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            found = stale.probe_profile_use(self.toolchain(), paths, frozenset())
        self.assertEqual(expected_total, len(found.unusable))
        self.assertIn(first, found.missing)
        self.assertIn(last, found.mismatched)
        self.assertEqual((first, last), found.drifted)

    def test_probe_still_rejects_unexpected_stderr_before_and_after_one_mib(self) -> None:
        warnings_text, _, _, _ = self._over_one_mib_warnings()
        bad_after = "warning: /tmp/fx.bc: unexpected profile error after one MiB"
        bad_before = "warning: /tmp/fx.bc: unexpected profile error before one MiB"
        for label, payload, expected in (
            ("after_one_mib", warnings_text + bad_after + "\n", bad_after),
            ("before_one_mib", bad_before + "\n" + warnings_text, bad_before),
        ):
            with self.subTest(label=label):
                paths = self.paths()
                warnings_file = paths.root / f"bad-{label}.txt"
                warnings_file.write_text(payload, encoding="utf-8")
                fake_opt = self._write_fake_opt(paths.root, warnings_file)
                with (
                    mock.patch.object(
                        stale,
                        "profile_use_argv",
                        lambda toolchain, paths, output=None: (str(fake_opt), "--disable-vp", "-o", str(output)),
                    ),
                    contextlib.redirect_stdout(io.StringIO()),
                    contextlib.redirect_stderr(io.StringIO()),
                    self.assertRaisesRegex(PgsoError, re.escape(f"profile use wrote unexpected stderr: {expected}")),
                ):
                    stale.probe_profile_use(self.toolchain(), paths, frozenset())

    def test_probe_fails_closed_with_clear_error_when_stderr_exceeds_capture_limit(self) -> None:
        paths = self.paths()
        warnings_file = paths.root / "huge.txt"
        warnings_file.write_text(missing("core.one") + "\n" + missing("core.two") + "\n", encoding="utf-8")
        fake_opt = self._write_fake_opt(paths.root, warnings_file)
        with (
            mock.patch.object(stale, "LARGE_OUTPUT_CHARS", 128),
            mock.patch.object(
                stale,
                "profile_use_argv",
                lambda toolchain, paths, output=None: (str(fake_opt), "--disable-vp", "-o", str(output)),
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaisesRegex(PgsoError, "stale profile probe stderr exceeded the 128 character capture limit"),
        ):
            stale.probe_profile_use(self.toolchain(), paths, frozenset())

    def test_apply_profile_stale_stderr_reads_over_one_mib_and_rejects_bad_after(self) -> None:
        warnings_text, _, _, _ = self._over_one_mib_warnings()
        bad_after = "warning: /tmp/fx.bc: unexpected profile error in apply_profile"
        for label, payload, should_fail in (
            ("valid_over_one_mib", warnings_text, False),
            ("bad_after_one_mib", warnings_text + bad_after + "\n", True),
        ):
            with self.subTest(label=label):
                paths = self.paths()
                paths.bitcode.write_bytes(b"BC\xc0\xde")
                paths.merged_profile.write_bytes(b"prof")
                warnings_file = paths.root / f"apply-{label}.txt"
                warnings_file.write_text(payload, encoding="utf-8")
                fake_opt = self._write_fake_opt(paths.root, warnings_file)
                bitcode_sha = hashlib.sha256(paths.bitcode.read_bytes()).hexdigest()
                with (
                    mock.patch.object(pipeline, "_ensure_profile_prep_bitcode", return_value=paths.bitcode),
                    mock.patch.object(
                        pipeline,
                        "profile_use_argv",
                        lambda toolchain, paths, profile, **_kw: (
                            str(fake_opt),
                            "-o",
                            str(paths.profile_use_base_bitcode),
                        ),
                    ),
                    mock.patch.object(pipeline, "_inspect_hot_functions", return_value=()),
                    mock.patch.object(
                        pipeline,
                        "_outline_without_folded_constants",
                        side_effect=lambda _tc, _p, src, dst, _label: dst.write_bytes(src.read_bytes()),
                    ),
                    mock.patch.object(
                        pipeline,
                        "cleanup_outlined_ir_argv",
                        lambda _tc, _p: (
                            sys.executable,
                            "-c",
                            "import pathlib, sys; pathlib.Path(sys.argv[1]).write_bytes(b'BC\\xc0\\xde')",
                            str(paths.profile_use_bitcode),
                        ),
                    ),
                    mock.patch.object(pipeline, "rewrite_sparse_constants"),
                    mock.patch.object(pipeline, "_defined_external_symbols", return_value=()),
                    contextlib.redirect_stdout(io.StringIO()),
                    contextlib.redirect_stderr(io.StringIO()),
                ):
                    if should_fail:
                        with self.assertRaisesRegex(PgsoError, re.escape(f"profile use wrote unexpected stderr: {bad_after}")):
                            pipeline.apply_profile(
                                self.toolchain(),
                                paths,
                                bitcode_sha,
                                stderr_check=stale.stale_profile_use_stderr,
                                enable_cold_pre_minsize=False,
                            )
                    else:
                        pipeline.apply_profile(
                            self.toolchain(),
                            paths,
                            bitcode_sha,
                            stderr_check=stale.stale_profile_use_stderr,
                            enable_cold_pre_minsize=False,
                        )

    def test_apply_profile_fails_closed_when_stderr_exceeds_capture_limit(self) -> None:
        paths = self.paths()
        paths.bitcode.write_bytes(b"BC\xc0\xde")
        paths.merged_profile.write_bytes(b"prof")
        warnings_file = paths.root / "apply-huge.txt"
        warnings_file.write_text(missing("core.one") + "\n" + missing("core.two") + "\n", encoding="utf-8")
        fake_opt = self._write_fake_opt(paths.root, warnings_file)
        bitcode_sha = hashlib.sha256(paths.bitcode.read_bytes()).hexdigest()
        with (
            mock.patch.object(pipeline, "LARGE_OUTPUT_CHARS", 128),
            mock.patch.object(pipeline, "_ensure_profile_prep_bitcode", return_value=paths.bitcode),
            mock.patch.object(
                pipeline,
                "profile_use_argv",
                lambda toolchain, paths, profile, **_kw: (
                    str(fake_opt),
                    "-o",
                    str(paths.profile_use_base_bitcode),
                ),
            ),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaisesRegex(PgsoError, "profile use stderr exceeded the 128 character capture limit"),
        ):
            pipeline.apply_profile(
                self.toolchain(),
                paths,
                bitcode_sha,
                stderr_check=stale.stale_profile_use_stderr,
                enable_cold_pre_minsize=False,
            )

    def test_cold_pre_minsize_round_uses_large_cap_and_fails_closed_on_truncation(self) -> None:
        paths = self.paths()
        stage_dir = paths.root / "cold-pre"
        stage_dir.mkdir()
        after_prep = stage_dir / "after-prep.bc"
        after_prep.write_bytes(b"BC\xc0\xde")
        orig_proftext = stage_dir / "orig.proftext"
        orig_proftext.write_text("# text\n", encoding="utf-8")
        candidate_bc = stage_dir / "candidate.bc"
        ctx = types.SimpleNamespace(
            after_prep=after_prep,
            orig_proftext=orig_proftext,
            orig_summary="summary-ok",
        )
        warnings_text, _, _, _ = self._over_one_mib_warnings()
        warnings_file = stage_dir / "cold-warnings.txt"
        warnings_file.write_text(warnings_text, encoding="utf-8")
        fake_opt = self._write_fake_opt(stage_dir, warnings_file)
        tc = types.SimpleNamespace(opt=fake_opt, llvm_profdata=pathlib.Path("/bin/true"))

        real_run_checked = pipeline.run_checked

        def dispatch_run(argv, **kwargs):
            if str(argv[0]) == str(fake_opt):
                return real_run_checked(argv, **kwargs)
            if "-o" in argv:
                out = pathlib.Path(argv[argv.index("-o") + 1])
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b"BC\xc0\xde")
            elif len(argv) >= 2 and str(argv[-1]).endswith(".bc"):
                pathlib.Path(argv[-1]).write_bytes(b"BC\xc0\xde")
            return runner.CommandResult(tuple(argv), 0, "", "", 0.01)

        with (
            mock.patch.object(pipeline, "cold_pre_minsize_argv", side_effect=lambda _tc, *a, **_kw: ("fake-cpm", *a)),
            mock.patch.object(pipeline, "_profile_summary_text", return_value="summary-ok"),
            mock.patch.object(pipeline, "run_checked", side_effect=dispatch_run),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            renamed_profdata, marked_input = pipeline._prepare_cold_pre_minsize_round_inputs(
                tc, paths, stage_dir, ctx, set(), 1
            )
            probe_captured = pipeline._run_cold_pre_minsize_warning_probe(
                tc, paths, renamed_profdata, marked_input, 1
            )
            full_captured = pipeline._run_cold_pre_minsize_full_use(
                tc, paths, renamed_profdata, marked_input, 1, candidate_bc
            )
        self.assertGreater(len(probe_captured), runner.MAX_CAPTURED_OUTPUT_CHARS)
        self.assertNotIn("[pgso truncated", probe_captured)
        self.assertGreater(len(full_captured), runner.MAX_CAPTURED_OUTPUT_CHARS)
        self.assertNotIn("[pgso truncated", full_captured)

        with (
            mock.patch.object(pipeline, "LARGE_OUTPUT_CHARS", 128),
            mock.patch.object(pipeline, "run_checked", side_effect=dispatch_run),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaisesRegex(
                PgsoError, "cold pre-minsize warning probe stderr exceeded the 128 character capture limit"
            ),
        ):
            pipeline._run_cold_pre_minsize_warning_probe(tc, paths, renamed_profdata, marked_input, 2)

        with (
            mock.patch.object(pipeline, "LARGE_OUTPUT_CHARS", 128),
            mock.patch.object(pipeline, "run_checked", side_effect=dispatch_run),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaisesRegex(
                PgsoError, "cold pre-minsize profile use stderr exceeded the 128 character capture limit"
            ),
        ):
            pipeline._run_cold_pre_minsize_full_use(tc, paths, renamed_profdata, marked_input, 2, candidate_bc)

    def test_startup_exempt_profile_uses_large_cap_and_fails_closed_on_truncation(self) -> None:
        paths = self.paths()
        paths.bitcode.write_bytes(b"BC\xc0\xde")
        paths.merged_profile.write_bytes(b"prof")
        paths.startup_profiles.mkdir(parents=True, exist_ok=True)
        (paths.startup_profiles / "direct-help.profdata").write_bytes(b"prof")
        bitcode_sha = hashlib.sha256(paths.bitcode.read_bytes()).hexdigest()
        warnings_file = paths.root / "startup-huge.txt"
        warnings_file.write_text(missing("core.one") + "\n" + missing("core.two") + "\n", encoding="utf-8")
        fake_opt = self._write_fake_opt(paths.root, warnings_file)
        tc = types.SimpleNamespace(opt=fake_opt, llvm_profdata=pathlib.Path("/bin/true"))

        real_run_checked = pipeline.run_checked

        def dispatch_run(argv, **kwargs):
            if str(argv[0]) == str(fake_opt):
                return real_run_checked(argv, **kwargs)
            if "-o" in argv:
                pathlib.Path(argv[argv.index("-o") + 1]).write_text("  foo:\n    Maximum function count: 1\n", encoding="utf-8")
            return runner.CommandResult(tuple(argv), 0, "", "", 0.01)

        with (
            mock.patch.object(pipeline, "LARGE_OUTPUT_CHARS", 128),
            mock.patch.object(pipeline, "_merge_profiles"),
            mock.patch.object(pipeline, "_ensure_profile_prep_bitcode", return_value=paths.bitcode),
            mock.patch.object(
                pipeline,
                "profile_use_argv",
                lambda _tc, _p, _prof, output=None, **_kw: (str(fake_opt), "-o", str(output)),
            ),
            mock.patch.object(pipeline, "run_checked", side_effect=dispatch_run),
            mock.patch.object(pipeline, "executed_functions", return_value={"foo"}),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaisesRegex(
                PgsoError, "startup probe profile use stderr exceeded the 128 character capture limit"
            ),
        ):
            pipeline.exempt_cold_startup_functions(tc, paths, bitcode_sha, ("direct-help",))

    def test_large_output_cap_is_64_mib_and_capture_clears_chunks(self) -> None:
        self.assertEqual(64 * 1024 * 1024, runner.LARGE_OUTPUT_CHARS)
        capture = runner._BoundedCapture(1024)
        capture.append("hello ")
        capture.append("world")
        self.assertEqual("hello world", capture.take_text())
        self.assertEqual(0, len(capture.chunks))

    def test_real_llvm_probe_handles_over_one_mib_of_missing_function_warnings(self) -> None:
        llvm_candidates = [
            pathlib.Path(env)
            for env in (os.environ.get("FX_PGSO_TEST_LLVM_BIN"), os.environ.get("FX_PGSO_LLVM_BIN"))
            if env
        ] + [
            pathlib.Path("/opt/homebrew/opt/llvm@22/bin"),
            pathlib.Path("/usr/local/opt/llvm@22/bin"),
        ]
        if opt_in_path := shutil.which("opt"):
            llvm_candidates.append(pathlib.Path(opt_in_path).parent)
        llvm_bin = next(
            (root for root in llvm_candidates if (root / "opt").is_file() and (root / "llvm-profdata").is_file()),
            None,
        )
        if llvm_bin is None:
            self.skipTest("real LLVM opt and llvm-profdata are required")
        version = subprocess.run([str(llvm_bin / "opt"), "--version"], capture_output=True, text=True, check=True)
        if "version 22." not in version.stdout:
            self.skipTest("LLVM 22 opt is required")

        paths = self.paths()
        # Generate real LLVM IR whose missing-function warnings exceed 1 MiB.
        missing_count = 7000
        ir_lines = [
            'define i32 @present_in_profile() { ret i32 0 }',
            *(
                f'define void @"core.stale.long_function_name_padding_for_over_one_mib_{index:05d}__func_{index}"() {{ ret void }}'
                for index in range(missing_count)
            ),
        ]
        ir_path = paths.root / "many.ll"
        ir_path.write_text("\n".join(ir_lines) + "\n", encoding="utf-8")
        subprocess.run([str(llvm_bin / "opt"), str(ir_path), "-o", str(paths.bitcode)], check=True, capture_output=True)

        proftext = paths.root / "night.proftext"
        proftext.write_text(
            "# IR level Instrumentation Flag\n:ir\n\n"
            "present_in_profile\n# Func Hash:\n0\n# Num Counters:\n1\n# Counter Values:\n10\n",
            encoding="utf-8",
        )
        subprocess.run(
            [str(llvm_bin / "llvm-profdata"), "merge", "--binary", str(proftext), "-o", str(paths.merged_profile)],
            check=True,
            capture_output=True,
        )
        tc = types.SimpleNamespace(
            opt=llvm_bin / "opt",
            llvm_bin=llvm_bin,
            llvm_profdata=llvm_bin / "llvm-profdata",
            target="aarch64-macos",
        )
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            found = stale.probe_profile_use(tc, paths, frozenset())
        probe_log = json.loads((paths.logs / "stale-profile-probe.json").read_text(encoding="utf-8"))
        self.assertGreater(probe_log["stderr_total_chars"], runner.MAX_CAPTURED_OUTPUT_CHARS)
        self.assertFalse(probe_log["stderr_truncated"])
        self.assertEqual(missing_count, len(found.missing))
        self.assertIn("core.stale.long_function_name_padding_for_over_one_mib_00000__func_0", found.missing)
        self.assertIn(
            f"core.stale.long_function_name_padding_for_over_one_mib_{missing_count - 1:05d}__func_{missing_count - 1}",
            found.missing,
        )


class FidelityTests(unittest.TestCase):
    def manifests(
        self,
        *,
        stale_size: float,
        night_size: float,
        stale_sha: str = "a" * 40,
        night_sha: str = "a" * 40,
        night_source: str | None = None,
        stale_profile: str = "c" * 64,
        night_profile: str = "c" * 64,
    ):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = pathlib.Path(temp.name)
        (root / "night").mkdir()
        built = {
            "evidence": {
                "source_sha": stale_sha,
                "night": {"source_sha": night_sha, "profile_sha256": stale_profile},
                "candidate": {"size": {"size_mib": stale_size}},
                "profile_use": {"share": 0.001},
            }
        }
        night = {
            "evidence": {
                "identity": {"source_sha": night_source or night_sha},
                "profile": {"sha256": night_profile},
                "artifacts": {"candidate": {"size": {"size_mib": night_size}}},
            }
        }
        (root / "stale.json").write_text(json.dumps(built))
        (root / "night" / "manifest.json").write_text(json.dumps(night))
        return root / "stale.json", root / "night"

    def test_a_candidate_within_the_gap_passes_and_one_past_it_fails(self) -> None:
        self.assertIn("+0.040 MiB", stale.check_fidelity(*self.manifests(stale_size=7.83, night_size=7.79)))
        with self.assertRaisesRegex(PgsoError, "past the 0.050 MiB"):
            stale.check_fidelity(*self.manifests(stale_size=8.571, night_size=7.79))
        # A smaller candidate past the gap fails too.
        self.assertIn("-0.040 MiB", stale.check_fidelity(*self.manifests(stale_size=7.75, night_size=7.79)))
        with self.assertRaisesRegex(PgsoError, r"\(-0\.090 MiB\).*past the 0.050 MiB"):
            stale.check_fidelity(*self.manifests(stale_size=7.70, night_size=7.79))

    def test_only_the_nights_own_commit_compares_and_says_so_apart_from_size(self) -> None:
        with self.assertRaisesRegex(PgsoError, "^wrong commit: the stale candidate was built from b{40}, not the night's source commit a{40}; .*sizes were not compared$"):
            stale.check_fidelity(*self.manifests(stale_size=8.571, night_size=7.79, stale_sha="b" * 40))
        with self.assertRaisesRegex(PgsoError, "^wrong night: "):
            stale.check_fidelity(*self.manifests(stale_size=7.79, night_size=7.79, stale_sha="b" * 40, night_sha="b" * 40, night_source="a" * 40))

    def test_a_night_of_the_same_commit_with_another_profile_is_the_wrong_night(self) -> None:
        # Two nights can build one commit: the profile tells them apart.
        with self.assertRaisesRegex(
            PgsoError, f"^wrong night: the stale candidate used the profile {'d' * 64}, but the night given has the profile {'c' * 64}; sizes not compared$"
        ):
            stale.check_fidelity(*self.manifests(stale_size=7.79, night_size=7.79, stale_profile="d" * 64))


@dataclasses.dataclass(frozen=True)
class FakeSize:
    size_mib: float
    preferred_headroom_met: bool = True


class RunCandidateTests(unittest.TestCase):
    def run_candidate(
        self,
        found: stale.StaleRecords,
        profiled_functions: int,
        target: str = "aarch64-linux",
        generics: dict | None = None,
        link_candidate: mock.Mock | None = None,
        verify_candidate: mock.Mock | None = None,
        with_startup_lists: bool = True,
    ):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = pathlib.Path(temp.name)
        list_names = stale.night_lists(target) if with_startup_lists else stale.NIGHT_LISTS
        night = types.SimpleNamespace(
            profile=root / "merged.profdata",
            lists={name: root / name for name in list_names},
            source_sha="a" * 40,
            update_channel="dev",
            profile_sha256="c" * 64,
        )
        toolchain = types.SimpleNamespace(platform=types.SimpleNamespace(read_control_identity=lambda *_: "control"))
        candidate = types.SimpleNamespace(sha256="e" * 64, artifact=FakeSize(7.79), version_output="fx 0.0.0")
        apply_profile = mock.Mock()
        self.read_text = mock.Mock(return_value="core.startup_cold\n")
        self.probe = mock.Mock(return_value=found)
        with contextlib.ExitStack() as stack:
            for name, value in {
                "load_night_profile": mock.Mock(return_value=night),
                "build_control_and_bitcode": mock.Mock(return_value=(root / "fx", "b" * 64)),
                "copy_file": mock.Mock(),
                "profiled_function_count": mock.Mock(return_value=profiled_functions),
                "read_text": self.read_text,
                "probe_profile_use": self.probe,
                "add_zero_records": mock.Mock(return_value=(len(found.unusable), [], generics or {"unique": 0, "ambiguous": 0, "unmatched": 0, "no_instrumentation": 0})),
                "apply_profile": apply_profile,
                "link_candidate": link_candidate or mock.Mock(),
                "verify_candidate": verify_candidate or mock.Mock(return_value=candidate),
                "checkout_sha": mock.Mock(return_value="a" * 40),
            }.items():
                stack.enter_context(mock.patch.object(stale, name, value))
            stack.enter_context(mock.patch.object(stale.Toolchain, "discover", return_value=toolchain))
            arguments = types.SimpleNamespace(
                output_dir=root / "out", profile_dir=root / "night", target=target, zig="zig", llvm_bin=root / "llvm"
            )
            try:
                return stale.run_candidate(arguments), apply_profile
            except PgsoError:
                self.assertFalse(apply_profile.called, "a share past the limit must stop the run before profile use")
                raise

    def test_a_share_past_the_limit_fails_the_run(self) -> None:
        drifted = records(missing_names=[f"f{index}" for index in range(11)])
        with self.assertRaisesRegex(PgsoError, "11 of 100 profiled functions drifted"):
            self.run_candidate(drifted, 100)

    def test_only_a_target_with_startup_scenarios_uses_the_startup_lists(self) -> None:
        # Both macOS and Linux apply startup lists when the night wrote them;
        # a pre-rollout macOS night without startup lists applies none.
        _, apply_profile = self.run_candidate(
            records(missing_names=["f0"]), 100, target="aarch64-macos", with_startup_lists=False,
        )
        self.assertFalse(self.read_text.called)
        self.assertEqual(frozenset(), self.probe.call_args.args[2])
        self.assertIsNone(apply_profile.call_args.kwargs["opt_size_functions"])
        self.assertIsNone(apply_profile.call_args.kwargs["no_outline_functions"])
        for target in ("aarch64-macos", "aarch64-linux"):
            _, apply_profile = self.run_candidate(records(missing_names=["f0"]), 100, target=target)
            self.assertEqual(frozenset({"core.startup_cold"}), self.probe.call_args.args[2])
            self.assertIsNotNone(apply_profile.call_args.kwargs["opt_size_functions"])
            self.assertIsNotNone(apply_profile.call_args.kwargs["no_outline_functions"])

    def test_the_manifest_counts_zero_records_apart_from_copied_generic_counts(self) -> None:
        found = records(missing_names=["f0", "g__func_1", "g__func_2", "g__func_3", "g__func_4"])
        generics = {"unique": 2, "ambiguous": 1, "unmatched": 1, "no_instrumentation": 0}
        manifest, _ = self.run_candidate(found, 100, generics=generics)
        profile_use = json.loads(manifest.read_text())["evidence"]["profile_use"]
        self.assertEqual(generics, profile_use["renumbered_generic_records"])
        # f0 and the unmatched generic get zero counts.
        self.assertEqual(2, profile_use["zero_records"])

    def test_a_check_that_fails_after_suffix_sharing_rebuilds_without_it(self) -> None:
        candidate = types.SimpleNamespace(sha256="e" * 64, artifact=FakeSize(7.79), version_output="fx 0.0.0")
        linked: list[bool] = []

        def link(_toolchain, paths, *, enable_outliner_suffix: bool = True) -> None:
            linked.append(enable_outliner_suffix)
            if enable_outliner_suffix:
                (paths.logs / "outliner-suffix.json").write_text('{"applied": true, "fallback": false}\n')

        verify = mock.Mock(side_effect=[PgsoError("candidate does not run"), candidate])
        manifest, _ = self.run_candidate(
            records(missing_names=["f0"]), 100, link_candidate=mock.Mock(side_effect=link), verify_candidate=verify,
        )
        self.assertEqual([True, False], linked)
        self.assertEqual(2, verify.call_count)
        self.assertEqual("passed", json.loads(manifest.read_text())["status"])
        suffix = json.loads((manifest.parent / "logs" / "outliner-suffix.json").read_text())
        self.assertTrue(suffix["fallback"])
        self.assertIn("candidate does not run", suffix["fallback_reason"])

    def test_the_manifest_is_never_eligible(self) -> None:
        manifest, apply_profile = self.run_candidate(records(missing_names=["f0"]), 100)
        self.assertTrue(apply_profile.called)
        payload = json.loads(manifest.read_text())
        self.assertIs(False, payload["eligible"])
        self.assertEqual(0.01, payload["evidence"]["profile_use"]["share"])
        self.assertEqual("c" * 64, payload["evidence"]["night"]["profile_sha256"])


class NightlyPathTests(unittest.TestCase):
    def test_apply_profile_keeps_the_strict_rule_by_default(self) -> None:
        # None means the strict rule, looked up when profile use ends.
        self.assertIsNone(inspect.signature(pipeline.apply_profile).parameters["stderr_check"].default)
        self.assertIn("(stderr_check or check_profile_use_stderr)(profile_use.stderr)", inspect.getsource(pipeline.apply_profile))

    def test_only_the_stale_mode_passes_another_stderr_rule(self) -> None:
        scripts = PGSO.parent
        passing = sorted(
            str(path.relative_to(scripts))
            for path in scripts.glob("**/*.py")
            if "stderr_check=" in path.read_text(encoding="utf-8") and path.name != "test_stale.py"
        )
        self.assertEqual(["pgso/stale.py"], passing)


def night_artifact(root: pathlib.Path, *, target: str = "aarch64-linux", status: str = "passed", profile_sha256: str | None = None) -> pathlib.Path:
    (root / "profiles").mkdir(parents=True)
    (root / "logs").mkdir()
    profile = b"profile bytes"
    (root / "profiles" / "merged.profdata").write_bytes(profile)
    for name in stale.night_lists(target):
        (root / "logs" / name).write_text("core.main\n", encoding="utf-8")
    manifest = {
        "status": status,
        "stage": "candidate-complete",
        "evidence": {
            "identity": {"target": target, "source_sha": "a" * 40, "update_channel": "stable"},
            "profile": {"sha256": profile_sha256 or hashlib.sha256(profile).hexdigest()},
        },
    }
    (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    return root


class LoadNightProfileTests(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name) / "night"

    def test_a_passed_artifact_for_the_target_loads(self) -> None:
        night = stale.load_night_profile(night_artifact(self.root), "aarch64-linux")
        self.assertEqual("a" * 40, night.source_sha)
        self.assertEqual("stable", night.update_channel)
        self.assertEqual({"startup-exempt.txt", "startup-order.txt", "no-merge-functions.txt", "cold-rodata-exclude.txt"}, set(night.lists))

    def test_a_macos_night_uses_startup_lists_and_accepts_pre_rollout_artifacts(self) -> None:
        night = stale.load_night_profile(night_artifact(self.root, target="aarch64-macos"), "aarch64-macos")
        self.assertEqual({"startup-exempt.txt", "startup-order.txt", "no-merge-functions.txt", "cold-rodata-exclude.txt"}, set(night.lists))
        self.assertTrue(stale.has_startup_lists("aarch64-macos"))
        self.assertTrue(stale.has_startup_lists("aarch64-linux"))

        # A macOS nightly built before startup exemption rolled out has neither
        # startup list and no startup_exemption manifest record; stale builds
        # still load it cleanly during transition.
        legacy = self.root.parent / "legacy-mac"
        night_artifact(legacy, target="aarch64-macos")
        (legacy / "logs" / "startup-exempt.txt").unlink()
        (legacy / "logs" / "startup-order.txt").unlink()
        legacy_night = stale.load_night_profile(legacy, "aarch64-macos")
        self.assertEqual({"no-merge-functions.txt", "cold-rodata-exclude.txt"}, set(legacy_night.lists))

        # Once a macOS manifest records startup_exemption, a missing list fails.
        manifest_path = legacy / "manifest.json"
        doc = json.loads(manifest_path.read_text(encoding="utf-8"))
        doc["evidence"]["profile"]["startup_exemption"] = {"exempt_functions": 1}
        manifest_path.write_text(json.dumps(doc), encoding="utf-8")
        with self.assertRaises(PgsoError):
            stale.load_night_profile(legacy, "aarch64-macos")

        # A directory, dangling symlink, or empty startup-order.txt must fail closed.
        for kind in ("dir", "symlink"):
            bad = self.root.parent / f"bad-mac-{kind}"
            night_artifact(bad, target="aarch64-macos")
            (bad / "logs" / "startup-exempt.txt").unlink()
            (bad / "logs" / "startup-order.txt").unlink()
            target_path = bad / "logs" / "startup-exempt.txt"
            if kind == "dir":
                target_path.mkdir()
            else:
                target_path.symlink_to(bad / "logs" / "missing-target.txt")
            with self.subTest(kind=kind), self.assertRaises(PgsoError):
                stale.load_night_profile(bad, "aarch64-macos")

        for content in ("", "  \n\t\n"):
            empty_order = self.root.parent / f"empty-order-{len(content)}"
            night_artifact(empty_order, target="aarch64-macos")
            (empty_order / "logs" / "startup-order.txt").write_text(content, encoding="utf-8")
            with self.subTest(empty_order=content), self.assertRaisesRegex(PgsoError, "startup-order.txt is empty"):
                stale.load_night_profile(empty_order, "aarch64-macos")

    def test_another_target_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "for 'x86_64-linux', not 'aarch64-linux'"):
            stale.load_night_profile(night_artifact(self.root, target="x86_64-linux"), "aarch64-linux")

    def test_a_failed_night_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "did not pass"):
            stale.load_night_profile(night_artifact(self.root, status="failed"), "aarch64-linux")

    def test_a_profile_that_does_not_match_its_manifest_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "does not match its manifest"):
            stale.load_night_profile(night_artifact(self.root, profile_sha256="0" * 64), "aarch64-linux")

    def test_a_missing_list_is_refused(self) -> None:
        night_artifact(self.root)
        (self.root / "logs" / "startup-order.txt").unlink()
        with self.assertRaises(PgsoError):
            stale.load_night_profile(self.root, "aarch64-linux")


def _trusted_run(
    run_id: int,
    *,
    workflow: str,
    repo: str = "o/r",
    event: str = "schedule",
    head_branch: str = "main",
    head_sha: str | None = None,
    **extra: object,
) -> dict[str, object]:
    item: dict[str, object] = {
        "id": run_id,
        "path": f".github/workflows/{workflow}",
        "event": event,
        "head_branch": head_branch,
        "head_repository": {"full_name": repo},
    }
    if head_sha is not None:
        item["head_sha"] = head_sha
    item.update(extra)
    return item


class FindNightProfileTests(unittest.TestCase):
    def api(self, aggregate: dict[int, str], artifacts: dict[int, list[dict]]):
        def answer(path: str, key: str | None = None) -> object:
            if "/workflows/" in path:
                # The run list is bounded by per_page, so one page is read.
                self.assertIsNone(key)
                return {
                    "workflow_runs": [
                        _trusted_run(run, workflow=stale.NIGHTLY_WORKFLOW, head_sha=f"{run}" * 4)
                        for run in aggregate
                    ]
                }
            run = int(path.split("/runs/")[1].split("/")[0])
            # A release dry run's jobs and artifacts are read page by page.
            self.assertEqual("jobs" if "/jobs" in path else "artifacts", key)
            if "/jobs" in path:
                return {"jobs": [
                    {"name": "build-linux-aarch64 / Aggregate release eligibility", "conclusion": aggregate[run]},
                    {"name": "build-macos-arm64 / Aggregate release eligibility", "conclusion": "success"},
                ]}
            return {"artifacts": artifacts.get(run, [])}

        return answer

    def test_the_newest_run_whose_linux_qualification_passed_is_chosen(self) -> None:
        api = self.api(
            {3: "failure", 2: "success", 1: "success"},
            {2: [
                {"name": "pgso-linux-arm64-candidate-abc-attempt-1", "expired": False, "created_at": "2026-12-10T09:00:00Z"},
                {"name": "pgso-linux-arm64-candidate-abc-attempt-2", "expired": False, "created_at": "2026-12-10T11:00:00Z"},
                {"name": "pgso-linux-arm64-candidate-abc-attempt-3", "expired": True, "created_at": "2026-12-10T12:00:00Z"},
                {"name": "pgso-linux-arm64-seed-abc-attempt-2", "expired": False, "created_at": "2026-12-10T13:00:00Z"},
            ]},
        )
        self.assertEqual(
            {"run_id": 2, "head_sha": "2222", "artifact": "pgso-linux-arm64-candidate-abc-attempt-2"},
            stale.find_night_profile("o/r", "aarch64-linux", api),
        )

    def nights(self, conclusions: dict[int, dict[str, str]]):
        def answer(path: str, key: str | None = None) -> object:
            if "/workflows/" in path:
                return {
                    "workflow_runs": [
                        _trusted_run(run, workflow=stale.NIGHTLY_WORKFLOW, head_sha=f"{run}" * 4)
                        for run in conclusions
                    ]
                }
            run = int(path.split("/runs/")[1].split("/")[0])
            if "/jobs" in path:
                return {"jobs": [{"name": stale.TARGETS[target].aggregate_job, "conclusion": conclusion}
                                 for target, conclusion in conclusions[run].items()]}
            # Every night left candidate artifacts for both targets, as a
            # night whose qualification failed or was skipped late can.
            return {"artifacts": [
                {"name": f"{check.artifact_prefix}{run}-attempt-1", "expired": False, "created_at": "2026-12-11T09:00:00Z"}
                for check in stale.TARGETS.values()
            ]}

        return answer

    def test_a_night_counts_only_for_a_target_whose_own_aggregate_passed(self) -> None:
        # A night where Linux passed and the macOS aggregate was skipped.
        api = self.nights({2: {"aarch64-linux": "success", "aarch64-macos": "skipped"}, 1: {"aarch64-linux": "success", "aarch64-macos": "success"}})
        self.assertEqual(2, stale.find_night_profile("o/r", "aarch64-linux", api)["run_id"])
        self.assertEqual({"run_id": 1, "head_sha": "1111", "artifact": "pgso-candidate-1-attempt-1"}, stale.find_night_profile("o/r", "aarch64-macos", api))
        # And the other way round.
        api = self.nights({2: {"aarch64-linux": "failure", "aarch64-macos": "success"}, 1: {"aarch64-linux": "success", "aarch64-macos": "success"}})
        self.assertEqual(1, stale.find_night_profile("o/r", "aarch64-linux", api)["run_id"])
        self.assertEqual(2, stale.find_night_profile("o/r", "aarch64-macos", api)["run_id"])

    def test_no_qualified_night_is_an_error(self) -> None:
        with self.assertRaisesRegex(PgsoError, "no qualified nightly profile"):
            stale.find_night_profile("o/r", "aarch64-linux", self.api({1: "failure"}, {}))
        with self.assertRaisesRegex(PgsoError, "no nightly qualification for target"):
            stale.find_night_profile("o/r", "riscv64-linux", self.api({}, {}))


class AlreadyCheckedTests(unittest.TestCase):
    WORKFLOW = PGSO.parents[1] / ".github" / "workflows" / "nightly.yml"

    def api(self, runs: dict[int, dict[str, str]]):
        def answer(path: str, key: str | None = None) -> object:
            if "/workflows/" in path:
                self.assertIn("event=schedule&head_sha=abc&status=completed", path)
                return {
                    "workflow_runs": [
                        _trusted_run(run, workflow="nightly.yml")
                        for run in runs
                    ]
                }
            self.assertEqual("jobs", key)
            run = int(path.split("/runs/")[1].split("/")[0])
            return {"jobs": [{"name": name, "conclusion": conclusion} for name, conclusion in runs[run].items()]}

        return answer

    def checked(self, runs: dict[int, dict[str, str]], run_id: int = 99, target: str = "aarch64-linux") -> bool:
        return stale.already_checked("o/r", "abc", run_id, target, api=self.api(runs))

    def test_a_run_that_built_and_reported_counts(self) -> None:
        for result in ("success", "failure"):
            self.assertTrue(self.checked({1: {stale.TARGETS["aarch64-linux"].candidate_job: result, stale.STALE_REPORT_JOB: "success"}}))

    def test_a_run_that_ended_before_it_built_and_reported_does_not_count(self) -> None:
        # The decision failed, so nothing ran; the candidate was cancelled or
        # skipped; or the report failed, so no issue names the result.
        for jobs in (
            {"Decide whether this commit needs a check": "failure", stale.TARGETS["aarch64-linux"].candidate_job: "skipped", stale.STALE_REPORT_JOB: "skipped"},
            {stale.TARGETS["aarch64-linux"].candidate_job: "cancelled", stale.STALE_REPORT_JOB: "success"},
            {stale.TARGETS["aarch64-linux"].candidate_job: "failure", stale.STALE_REPORT_JOB: "failure"},
            {},
        ):
            self.assertFalse(self.checked({1: jobs}), jobs)

    def test_each_target_reads_its_own_workflow_and_job(self) -> None:
        macos = stale.TARGETS["aarch64-macos"]
        paths = []

        def answer(path: str, key: str | None = None) -> object:
            paths.append(path)
            if "/workflows/" in path:
                return {"workflow_runs": [_trusted_run(1, workflow=macos.workflow)]}
            return {"jobs": [{"name": macos.candidate_job, "conclusion": "success"}, {"name": macos.report_job, "conclusion": "success"}]}

        self.assertTrue(stale.already_checked("o/r", "abc", 99, "aarch64-macos", api=answer))
        self.assertIn("/workflows/nightly.yml/", paths[0])
        # A Linux check of the same commit does not count for macOS.
        self.assertFalse(self.checked({1: {LINUX_JOB: "success", stale.TARGETS["aarch64-linux"].report_job: "success"}}, target="aarch64-macos"))

    def test_the_current_run_does_not_count_itself(self) -> None:
        self.assertFalse(self.checked({99: {stale.TARGETS["aarch64-linux"].candidate_job: "success", stale.TARGETS["aarch64-linux"].report_job: "success"}}))

    def test_an_answer_that_cannot_be_read_means_check_again(self) -> None:
        def failing(path: str, key: str | None = None) -> object:
            raise PgsoError("gh api failed with status 502")

        self.assertFalse(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=failing))
        self.assertFalse(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=lambda path, key=None: {"unexpected": []}))

    def test_the_command_prints_only_the_answer(self) -> None:
        original = stale._gh_api
        stdout = io.StringIO()

        def failing(path: str, key: str | None = None) -> object:
            raise PgsoError("gh api failed")

        stale.already_checked.__defaults__ = (failing,)
        try:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(0, stale.main(["already-checked", "--repo", "o/r", "--sha", "abc", "--run-id", "99"]))
        finally:
            stale.already_checked.__defaults__ = (original,)
        self.assertEqual("false\n", stdout.getvalue())

    def test_the_workflow_decides_with_it_and_runs_when_it_fails(self) -> None:
        text = self.WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('python3 -m scripts.pgso.stale already-checked --repo "$GITHUB_REPOSITORY" --sha "$GITHUB_SHA" --run-id "$GITHUB_RUN_ID" --target aarch64-linux) || checked=false', text)
        self.assertEqual(stale.TARGETS["aarch64-linux"].candidate_job, job_name(text, "pgso-stale-linux-arm64"))
        self.assertEqual(stale.TARGETS["aarch64-linux"].report_job, job_name(text, "pgso-stale-linux-arm64-report"))

    def test_each_target_has_its_workflow_with_the_names_it_reads(self) -> None:
        job_ids = {
            "aarch64-linux": ("pgso-stale-linux-arm64", "pgso-stale-linux-arm64-refresh", "pgso-stale-linux-arm64-report"),
            "aarch64-macos": ("pgso-stale-macos-arm64", "pgso-stale-macos-arm64-refresh", "pgso-stale-macos-arm64-report"),
        }
        for target, check in stale.TARGETS.items():
            text = (self.WORKFLOW.parent / check.workflow).read_text(encoding="utf-8")
            cand_id, ref_id, rep_id = job_ids[target]
            self.assertEqual(check.candidate_job, job_name(text, cand_id), target)
            self.assertEqual(check.refresh_job, job_name(text, ref_id), target)
            self.assertEqual(check.report_job, job_name(text, rep_id), target)
            calls = {}
            for call in text.split("python3 -m scripts.pgso.stale ")[1:]:
                command, rest = re.split(r"\s", call, maxsplit=1)
                snippet = rest.split("\n      - ")[0]
                if f"--target {target}" in snippet:
                    calls[command] = snippet
            self.assertEqual({"already-checked", "find-profile", "candidate", "refresh", "report"}, set(calls), target)



WORKFLOWS = PGSO.parents[1] / ".github" / "workflows"


def triggers(text: str) -> dict[str, list[str]]:
    """The events under `on:`, read from whole trigger header lines, each with
    its `paths:` entries."""
    return {
        event: [path.strip('"') for path in re.findall(r"(?m)^      - (.+)$", block)]
        for event, block in trigger_blocks(text).items()
    }


def permissions(text: str) -> dict[str, dict[str, str]]:
    """Each `permissions:` block, under the workflow (`""`) or its job id. Jobs
    are read with workflow_jobs, so a job header or `jobs:` with a comment
    after it is read as one."""
    found: dict[str, dict[str, str]] = {}
    workflow_level = permissions_entries(text, "")
    if workflow_level is not None:
        found[""] = workflow_level
    for job, body in workflow_jobs(text).items():
        entries = permissions_entries(body, "    ")
        if entries is not None:
            found[job] = entries
    return found


class StaleWorkflowRulesTests(unittest.TestCase):
    def test_macos_runs_on_a_schedule_or_a_dispatch_never_a_pull_request(self) -> None:
        # macOS runners are scarce, and the Linux check already covers pull requests.
        text = (WORKFLOWS / "nightly.yml").read_text(encoding="utf-8")
        self.assertEqual({"schedule", "workflow_dispatch"}, set(triggers(text)))
        pr_jobs = workflow_jobs((WORKFLOWS / "pr.yml").read_text(encoding="utf-8"))
        self.assertNotIn("pgso-stale-macos-arm64", pr_jobs)
        self.assertIn("pgso-stale-linux-arm64", pr_jobs)

    def test_linux_runs_on_pull_requests_for_every_helper_and_script(self) -> None:
        from scripts import select_checks
        groups = select_checks.read_groups_dir(PGSO.parents[1] / "scripts" / "ci_checks")
        helpers = {helper for helper in imported_helpers("scripts/pgso/stale.py") if not helper.startswith("scripts/pgso/")}
        self.assertIn("scripts/zig_verbose.py", helpers)
        needed = helpers | {"scripts/pgso/stale.py", "scripts/smoke-binary.sh", "build.zig"}
        for path in sorted(needed):
            with self.subTest(path=path):
                chosen = select_checks.select_groups([path], groups, own_files={}, labels=set(), coverage=None)
                self.assertIn("pgso-stale", chosen)

    def test_only_the_report_jobs_may_write_issues(self) -> None:
        text = (WORKFLOWS / "nightly.yml").read_text(encoding="utf-8")
        perms = permissions(text)
        for job_id in (
            "pgso-stale-linux-arm64-decide",
            "pgso-stale-linux-arm64",
            "pgso-stale-linux-arm64-refresh",
            "pgso-stale-macos-arm64-decide",
            "pgso-stale-macos-arm64",
            "pgso-stale-macos-arm64-refresh",
        ):
            self.assertEqual({"actions": "read", "contents": "read"}, perms[job_id])
        for job_id in ("pgso-stale-linux-arm64-report", "pgso-stale-macos-arm64-report"):
            self.assertEqual({"contents": "read", "issues": "write"}, perms[job_id])

    def test_the_permissions_reader_reads_only_whole_lines(self) -> None:
        with self.assertRaisesRegex(AssertionError, "not a whole permissions: header"):
            permissions("permissions:#note\n")
        sample = "permissions:\n  actions: read\n  contents: read\njobs:\n  report:\n    runs-on: ubuntu-24.04\n    permissions:\n      contents: read\n      issues: write\n"
        commented = sample.replace("\njobs:\n", "\njobs: # every job\n", 1).replace("\n  report:\n", "\n  report: # opens the issue\n", 1)
        self.assertEqual(permissions(sample), permissions(commented))
        self.assertEqual({"contents": "read", "issues": "write"}, permissions(commented)["report"])
        self.assertEqual({"": {"": "write-all"}}, permissions("permissions: write-all\t# wide\njobs:\n  a:\n    runs-on: x\n"))
        for bad in ("permissions:\n  contents:read\n", "permissions:\n  contents: read#x more\n", "permissions:\n   contents: read\n"):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                permissions(bad + "jobs:\n  a:\n    runs-on: x\n")
        for bad, message in (
            ("permissions:\n  contents: #note\n", "not one key: value"),
            ("permissions:\n  contents: #\n", "not one key: value"),
            ("permissions:\n  contents: write\n  contents: read\n", "appears twice"),
            ("jobs:\n  a:\n    permissions:\n      issues: write\n      issues: read\n", "appears twice"),
        ):
            with self.subTest(bad=bad), self.assertRaisesRegex(AssertionError, message):
                permissions(bad if bad.startswith("jobs:") else bad + "jobs:\n  a:\n    runs-on: x\n")

    def test_the_trigger_reader_reads_only_whole_header_lines(self) -> None:
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            triggers("on:\n  pull_request:#note\n  schedule:\njobs:\n")
        self.assertEqual({"schedule": [], "workflow_dispatch": []}, triggers("on: # rare\n  schedule: # nightly\n    - cron: '0 1 * * *'\n  workflow_dispatch:\njobs:\n"))

    def test_the_rule_readers_see_a_planted_fault(self) -> None:
        text = "on:\n  schedule:\n    - cron: '0 1 * * *'\npermissions:\n  actions: read\n  contents: read\njobs:\n  stale-candidate:\n    runs-on: macos-15\n"
        planted = text.replace("on:\n  schedule:\n", "on:\n  pull_request:\n  schedule:\n", 1)
        self.assertIn("pull_request", triggers(planted))
        planted = text.replace("permissions:\n  actions: read\n  contents: read\n", "permissions:\n  actions: read\n  contents: write\n", 1)
        self.assertEqual("write", permissions(planted)[""]["contents"])
        planted = text.replace("    runs-on: macos-15\n", "    runs-on: macos-15\n    permissions: write-all\n", 1)
        self.assertEqual({"": "write-all"}, permissions(planted)["stale-candidate"])


def caller_job(nightly: str, workflow: str) -> str | None:
    """The id of the job in `nightly`'s jobs: block whose own `uses:` line calls
    `workflow`, or None. A deeper copy of the line, such as one in a run
    script, is no call."""
    for job, body in workflow_jobs(nightly).items():
        if has_line(body, f"uses: ./.github/workflows/{workflow}", "    "):
            return job
    return None


def job_name(workflow: str, job: str) -> str:
    """The `name:` of job `job` in `workflow`'s jobs: block, read from the
    job's own lines with key_value. A comment after whitespace is not part of
    the name, and `name: # shown` or `name: `, which YAML reads as no name,
    raises."""
    jobs = workflow_jobs(workflow)
    if job not in jobs:
        raise AssertionError(f"the workflow has no {job} job")
    name = key_value(jobs[job], "    ", "name")
    if not name:
        raise AssertionError(f"the {job} job has no name")
    return name


class NightlyNameTests(unittest.TestCase):
    # The job that calls each target's PGSO workflow in the release dry run.
    PGSO_WORKFLOWS = {"aarch64-linux": "pgso-linux-arm64.yml", "aarch64-macos": "pgso-macos-arm64.yml"}

    def test_each_target_reads_the_aggregate_job_and_artifact_its_nightly_writes(self) -> None:
        self.assertEqual(set(self.PGSO_WORKFLOWS), set(stale.TARGETS))
        nightly = (WORKFLOWS / stale.NIGHTLY_WORKFLOW).read_text(encoding="utf-8")
        for target, workflow in self.PGSO_WORKFLOWS.items():
            text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
            caller = caller_job(nightly, workflow)
            self.assertIsNotNone(caller, f"{stale.NIGHTLY_WORKFLOW} does not call {workflow}")
            self.assertEqual(f"{caller} / {job_name(text, 'aggregate')}", stale.TARGETS[target].aggregate_job, target)
            self.assertIn(f"name: {stale.TARGETS[target].artifact_prefix}${{{{ github.sha }}}}-attempt-", text, target)

    def test_the_job_readers_read_only_whole_job_lines(self) -> None:
        # These read only whole job header lines. A comment after a job header
        # must not hide the job, or its call reads under the job above it, and
        # a copy of the call line in another job's run script is not that
        # job's call.
        call = "    uses: ./.github/workflows/pgso-macos-arm64.yml\n"
        doc = "  docs:\n    runs-on: x\n    steps:\n      - run: |\n          uses: ./.github/workflows/pgso-macos-arm64.yml\n"
        self.assertEqual("build-macos-arm64", caller_job(f"jobs:\n{doc}  build-macos-arm64: # macOS\n{call}", "pgso-macos-arm64.yml"))
        self.assertIsNone(caller_job(f"jobs:\n{doc}  build-macos-arm64:\n    needs: docs\n", "pgso-macos-arm64.yml"))
        with self.assertRaisesRegex(AssertionError, "no job header"):
            caller_job(f"jobs:\n  select:\n    runs-on: x\n  build-macos-arm64:#macOS\n{call}", "pgso-macos-arm64.yml")
        self.assertEqual("Aggregate", job_name("jobs:\n  aggregate: # last\n    needs: [a]\n    name: Aggregate # shown\n", "aggregate"))
        with self.assertRaisesRegex(AssertionError, "no job header"):
            job_name("jobs:\n  a:\n    runs-on: x\n  aggregate:#last\n    name: Aggregate\n", "aggregate")
        with self.assertRaisesRegex(AssertionError, "no aggregate job"):
            job_name("env:\n  aggregate:\n    name: Aggregate\njobs:\n  a:\n    runs-on: x\n", "aggregate")
        # YAML reads `name: # shown` as an empty name, not `# shown`. After
        # `name: ` with a space, the next line is not the name.
        for empty in ("    name: # shown\n", "    name:\t#\n", "    name:\n", "    name: \n", "    name:   \n"):
            with self.subTest(empty=empty), self.assertRaisesRegex(AssertionError, "the aggregate job has no name"):
                job_name(f"jobs:\n  aggregate:\n{empty}    needs: [a]\n", "aggregate")
        with self.assertRaisesRegex(AssertionError, "the aggregate job has no name"):
            job_name("jobs:\n  aggregate:\n    name:   \n", "aggregate")
        self.assertEqual("Aggregate", job_name("jobs:\n  aggregate:\n    name:   Aggregate\n", "aggregate"))

    def test_the_job_name_reader_reads_only_the_jobs_own_lines(self) -> None:
        # The stale-candidate and report names are not read with
        # `<job>:\n    name: (.+)\n` anywhere in the file: a comment after the
        # job header or a key before `name:` would fail a good workflow, and a
        # copy outside jobs: or a longer job id would read as the job.
        self.assertEqual("Report", job_name("jobs:\n  report: # issue\n    needs: [a]\n    name: Report # shown\n", "report"))
        decoys = "env:\n  report:\n    name: Wrong\njobs:\n  stale-report:\n    name: Wrong too\n"
        self.assertEqual("Report", job_name(f"{decoys}  report:\n    name: Report\n", "report"))
        with self.assertRaisesRegex(AssertionError, "the workflow has no report job"):
            job_name(decoys, "report")
        with self.assertRaisesRegex(AssertionError, "no job header"):
            job_name("jobs:\n  a:\n    runs-on: x\n  report:#issue\n    name: Report\n", "report")
        with self.assertRaisesRegex(AssertionError, "the report job has no name"):
            job_name("jobs:\n  report:\n    name: # shown\n", "report")

    def test_the_issue_titles_are_the_ones_people_watch(self) -> None:
        self.assertEqual("Stale-profile PGSO check failed", stale.TARGETS["aarch64-linux"].issue_title)
        self.assertEqual("Stale-profile PGSO check failed on macOS arm64", stale.TARGETS["aarch64-macos"].issue_title)


class CommandTargetTests(unittest.TestCase):
    def run_main(self, argv: list[str], name: str, answer: object):
        with mock.patch.object(stale, name, return_value=answer) as called, contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(0, stale.main(argv))
        return called, out.getvalue()

    def test_already_checked_asks_about_the_target_it_is_given(self) -> None:
        argv = ["already-checked", "--repo", "o/r", "--sha", "a" * 40, "--run-id", "5"]
        called, out = self.run_main(argv + ["--target", "aarch64-macos"], "already_checked", True)
        called.assert_called_once_with("o/r", "a" * 40, 5, "aarch64-macos")
        self.assertEqual("true\n", out)
        called, _ = self.run_main(argv, "already_checked", False)
        called.assert_called_once_with("o/r", "a" * 40, 5, "aarch64-linux")

    def test_report_reports_on_the_target_it_is_given(self) -> None:
        argv = ["report", "--repo", "o/r", "--result", "failure", "--run-url", "u", "--commit", "c"]
        called, _ = self.run_main(argv + ["--target", "aarch64-macos"], "report", "opened an issue")
        called.assert_called_once_with("failure", repo="o/r", run_url="u", commit="c", target="aarch64-macos")
        called, _ = self.run_main(argv, "report", "opened an issue")
        called.assert_called_once_with("failure", repo="o/r", run_url="u", commit="c", target="aarch64-linux")

class GhApiTests(unittest.TestCase):
    def test_every_page_of_a_listing_is_joined(self) -> None:
        pages = json.dumps([{"total_count": 3, "jobs": [{"id": 1}, {"id": 2}]}, {"total_count": 3, "jobs": [{"id": 3}]}])
        calls = []

        def run_gh(args, stdin):
            calls.append(list(args))
            return pages

        original = stale.release_dry_run.run_gh
        stale.release_dry_run.run_gh = run_gh
        try:
            self.assertEqual({"jobs": [{"id": 1}, {"id": 2}, {"id": 3}]}, stale._gh_api("repos/o/r/actions/runs/1/jobs", key="jobs"))
        finally:
            stale.release_dry_run.run_gh = original
        self.assertEqual([["api", "--paginate", "--slurp", "repos/o/r/actions/runs/1/jobs"]], calls)


TITLE = stale.TARGETS["aarch64-linux"].issue_title


class ReportTests(unittest.TestCase):
    def test_each_target_reports_on_its_own_issue(self) -> None:
        titles = [check.issue_title for check in stale.TARGETS.values()]
        self.assertEqual(len(titles), len(set(titles)))
        calls = []

        def gh(args, stdin):
            calls.append(list(args))
            if args[:2] == ["issue", "list"]:
                return json.dumps([{"number": 7, "title": TITLE}])
            return ""

        # A macOS pass leaves the Linux issue open.
        self.assertEqual("nothing to report", stale.report("success", repo="o/r", run_url="u", commit="c", target="aarch64-macos", gh=gh))
        self.assertNotIn(["issue", "close", "7", "--repo", "o/r"], calls)
        stale.report("failure", repo="o/r", run_url="u", commit="c", target="aarch64-macos", gh=gh)
        self.assertIn(["issue", "create", "--repo", "o/r", "--title", stale.TARGETS["aarch64-macos"].issue_title, "--body-file", "-"], calls)

    def gh(self, open_issues: list[int]):
        calls: list[list[str]] = []

        def run(args, stdin):
            calls.append(list(args))
            if args[:2] == ["issue", "list"]:
                return json.dumps([{"number": number, "title": TITLE} for number in open_issues]
                                  + [{"number": 99, "title": TITLE + " (old)"}])
            return ""

        return run, calls

    def test_a_failure_opens_the_issue_or_comments_on_it(self) -> None:
        gh, calls = self.gh([])
        self.assertEqual("opened an issue", stale.report("failure", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))
        self.assertIn(["issue", "create", "--repo", "o/r", "--title", TITLE, "--body-file", "-"], calls)
        gh, calls = self.gh([7])
        self.assertEqual("commented on #7", stale.report("failure", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))

    def test_a_pass_closes_the_open_issue(self) -> None:
        gh, calls = self.gh([7])
        self.assertEqual("closed #7", stale.report("success", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))
        self.assertIn(["issue", "close", "7", "--repo", "o/r"], calls)
        gh, _ = self.gh([])
        self.assertEqual("nothing to report", stale.report("success", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))


class ProfileStaleRefreshDesignTests(unittest.TestCase):
    def test_drift_past_limit_writes_profile_stale_manifest_and_exits_75(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            out_dir = root / "out"
            night = stale.NightProfile(
                root / "night.profdata",
                {name: root / name for name in stale.night_lists("aarch64-linux")},
                "a" * 40,
                "stable",
                "c" * 64,
            )
            drifted = records(missing_names=[f"f{i}" for i in range(11)])
            tc = types.SimpleNamespace(
                platform=types.SimpleNamespace(read_control_identity=mock.Mock(return_value={})),
                target="aarch64-linux",
            )
            stderr = io.StringIO()
            with contextlib.ExitStack() as stack:
                stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                stack.enter_context(contextlib.redirect_stderr(stderr))
                for name, value in {
                    "load_night_profile": mock.Mock(return_value=night),
                    "build_control_and_bitcode": mock.Mock(return_value=(root / "fx", "b" * 64)),
                    "copy_file": mock.Mock(),
                    "profiled_function_count": mock.Mock(return_value=100),
                    "read_text": mock.Mock(return_value=""),
                    "probe_profile_use": mock.Mock(return_value=drifted),
                    "checkout_sha": mock.Mock(return_value="d" * 40),
                }.items():
                    stack.enter_context(mock.patch.object(stale, name, value))
                stack.enter_context(mock.patch.object(stale.Toolchain, "discover", return_value=tc))
                rc = stale.main([
                    "candidate",
                    "--profile-dir", str(root / "night"),
                    "--output-dir", str(out_dir),
                    "--llvm-bin", str(root / "llvm"),
                    "--target", "aarch64-linux",
                ])
            self.assertEqual(stale.EXIT_PROFILE_STALE, rc)
            self.assertEqual(75, rc)
            self.assertIn(stale.DRIFT_MESSAGE, stderr.getvalue())
            manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual("profile_stale", manifest["status"])
            self.assertIs(False, manifest["eligible"])
            self.assertEqual(11, manifest["evidence"]["profile_use"]["drifted_functions"])
            self.assertEqual(100, manifest["evidence"]["profile_use"]["profiled_functions"])
            self.assertEqual("a" * 40, manifest["evidence"]["night"]["source_sha"])

    def test_usage_error_exits_2_not_75_and_writes_no_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = pathlib.Path(tmp) / "out"
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as caught:
                stale.main(["candidate", "--output-dir", str(out_dir), "--unknown-flag"])
            self.assertEqual(2, caught.exception.code)
            self.assertNotEqual(stale.EXIT_PROFILE_STALE, caught.exception.code)
            self.assertFalse((out_dir / "manifest.json").exists())

    def test_real_pgso_error_exits_1_not_75(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            with (
                mock.patch.object(stale, "load_night_profile", side_effect=PgsoError("broken artifact")),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                rc = stale.main([
                    "candidate",
                    "--profile-dir", str(root / "night"),
                    "--output-dir", str(root / "out"),
                    "--llvm-bin", str(root / "llvm"),
                ])
            self.assertEqual(1, rc)

    def test_find_stale_profile_picks_newer_of_nightly_and_refresh_and_dedups_active_refresh(self) -> None:
        now = datetime.datetime(2026, 12, 22, 18, 0, 0, tzinfo=datetime.timezone.utc)
        target = stale.TARGETS["aarch64-linux"]

        def make_api(
            *,
            nightly_runs: list[dict],
            refresh_artifacts: list[dict],
            active_runs: list[dict],
            jobs_by_run: dict[int, list[dict]],
            artifacts_by_run: dict[int, list[dict]],
            runs_by_id: dict[int, dict] | None = None,
        ):
            calls: list[str] = []
            run_meta = runs_by_id or {}

            def api(path: str, key: str | None = None) -> object:
                calls.append(path)
                if f"/workflows/{stale.NIGHTLY_WORKFLOW}/runs" in path:
                    return {"workflow_runs": nightly_runs}
                if f"/workflows/{target.workflow}/runs" in path:
                    if "status=completed" in path:
                        raise AssertionError(f"must not scan completed {target.workflow} runs: {path}")
                    if "status=in_progress" in path:
                        return {"workflow_runs": [r for r in active_runs if r.get("status") == "in_progress"]}
                    if "status=queued" in path:
                        return {"workflow_runs": [r for r in active_runs if r.get("status") == "queued"]}
                    return {"workflow_runs": []}
                if f"/actions/artifacts?name={target.refresh_artifact_name}" in path:
                    return {"artifacts": refresh_artifacts}
                run_id = int(path.split("/runs/")[1].split("/")[0])
                if "/jobs" in path:
                    return {"jobs": jobs_by_run.get(run_id, [])}
                if "/artifacts" in path:
                    return {"artifacts": artifacts_by_run.get(run_id, [])}
                if path.endswith(f"/actions/runs/{run_id}"):
                    return run_meta[run_id]
                raise AssertionError(f"unexpected path: {path}")

            api.calls = calls  # type: ignore[attr-defined]
            return api

        # Case 1: nightly passed 38h ago (> 36h), newer nightly failed, no refresh yet -> needs_refresh=True.
        api_old = make_api(
            nightly_runs=[
                _trusted_run(20, workflow=stale.NIGHTLY_WORKFLOW, head_sha="f" * 40, html_url="https://github.com/o/r/actions/runs/20"),
                _trusted_run(10, workflow=stale.NIGHTLY_WORKFLOW, head_sha="1" * 40, html_url="https://github.com/o/r/actions/runs/10"),
            ],
            refresh_artifacts=[],
            active_runs=[],
            jobs_by_run={
                20: [{"name": target.aggregate_job, "conclusion": "failure"}],
                10: [{"name": target.aggregate_job, "conclusion": "success"}],
            },
            artifacts_by_run={
                10: [{"name": f"{target.artifact_prefix}1-attempt-1", "expired": False, "created_at": "2026-12-21T04:00:00Z"}],
            },
        )
        found = stale.find_stale_profile("o/r", "aarch64-linux", api_old, now=now, current_run_id=999)
        self.assertEqual("ok", found["status"])
        self.assertEqual("nightly", found["source"])
        self.assertEqual(10, found["run_id"])
        self.assertTrue(found["needs_refresh"])
        self.assertFalse(found["refresh_in_progress"])
        self.assertEqual("https://github.com/o/r/actions/runs/20", found["failing_nightly_url"])

        # Case 2: same 38h-old nightly, but another run (500) already has refresh_job in_progress -> dedup skips second refresh.
        api_active = make_api(
            nightly_runs=[_trusted_run(10, workflow=stale.NIGHTLY_WORKFLOW, head_sha="1" * 40, html_url="https://github.com/o/r/actions/runs/10")],
            refresh_artifacts=[],
            active_runs=[
                _trusted_run(500, workflow=target.workflow, status="in_progress"),
                _trusted_run(999, workflow=target.workflow, status="in_progress"),
            ],
            jobs_by_run={
                10: [{"name": target.aggregate_job, "conclusion": "success"}],
                500: [{"name": target.refresh_job, "status": "in_progress", "conclusion": None}],
                999: [{"name": target.refresh_job, "status": "in_progress", "conclusion": None}],
            },
            artifacts_by_run={
                10: [{"name": f"{target.artifact_prefix}1-attempt-1", "expired": False, "created_at": "2026-12-21T04:00:00Z"}],
            },
        )
        found_active = stale.find_stale_profile("o/r", "aarch64-linux", api_active, now=now, current_run_id=999)
        self.assertFalse(found_active["needs_refresh"])
        self.assertTrue(found_active["refresh_in_progress"])

        # Case 3: refreshed artifact created 30h ago (well past 20 nightly.yml ticks, still < 36h)
        # beats 38h-old nightly via direct artifact listing with no per-run fan-out; ignores expired,
        # non-main, and failed-refresh artifacts.
        api_refreshed = make_api(
            nightly_runs=[_trusted_run(10, workflow=stale.NIGHTLY_WORKFLOW, head_sha="1" * 40, html_url="https://github.com/o/r/actions/runs/10")],
            refresh_artifacts=[
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T16:00:00Z",
                    "workflow_run": {"id": 33, "head_branch": "feature/branch", "head_sha": "b" * 40, "repository_id": 1, "head_repository_id": 1},
                },
                {
                    "name": target.refresh_artifact_name,
                    "expired": True,
                    "created_at": "2026-12-22T15:00:00Z",
                    "workflow_run": {"id": 32, "head_branch": "main", "head_sha": "c" * 40, "repository_id": 1, "head_repository_id": 1},
                },
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T14:00:00Z",
                    "workflow_run": {"id": 31, "head_branch": "main", "head_sha": "d" * 40, "repository_id": 1, "head_repository_id": 1},
                },
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-21T12:00:00Z",
                    "workflow_run": {"id": 30, "head_branch": "main", "head_sha": "3" * 40, "repository_id": 1, "head_repository_id": 1},
                },
            ],
            active_runs=[],
            runs_by_id={
                31: {"id": 31, "path": ".github/workflows/nightly.yml", "event": "schedule", "head_branch": "main", "head_sha": "d" * 40, "head_repository": {"full_name": "o/r"}},
                30: {"id": 30, "path": ".github/workflows/nightly.yml", "event": "schedule", "head_branch": "main", "head_sha": "3" * 40, "head_repository": {"full_name": "o/r"}},
            },
            jobs_by_run={
                10: [{"name": target.aggregate_job, "conclusion": "success"}],
                31: [{"name": target.refresh_job, "conclusion": "failure"}],
                30: [{"name": target.refresh_job, "conclusion": "success"}],
            },
            artifacts_by_run={
                10: [{"name": f"{target.artifact_prefix}1-attempt-1", "expired": False, "created_at": "2026-12-21T04:00:00Z"}],
            },
        )
        found_ref = stale.find_stale_profile("o/r", "aarch64-linux", api_refreshed, now=now, current_run_id=999)
        self.assertEqual("refresh", found_ref["source"])
        self.assertEqual(30, found_ref["run_id"])
        self.assertEqual("3" * 40, found_ref["head_sha"])
        self.assertEqual(target.refresh_artifact_name, found_ref["artifact"])
        self.assertEqual(30.0, found_ref["age_hours"])
        self.assertFalse(found_ref["needs_refresh"])
        # No fan-out over completed nightly.yml runs.
        self.assertLessEqual(len(api_refreshed.calls), 10)

        # Case 4: newer nightly (1h ago) automatically supersedes earlier refresh (4h ago).
        api_recovered = make_api(
            nightly_runs=[_trusted_run(40, workflow=stale.NIGHTLY_WORKFLOW, head_sha="4" * 40, html_url="https://github.com/o/r/actions/runs/40")],
            refresh_artifacts=[
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T14:00:00Z",
                    "workflow_run": {"id": 30, "head_branch": "main", "head_sha": "3" * 40, "repository_id": 1, "head_repository_id": 1},
                }
            ],
            active_runs=[],
            runs_by_id={
                30: {"id": 30, "path": ".github/workflows/nightly.yml", "event": "workflow_dispatch", "head_branch": "main", "head_sha": "3" * 40, "head_repository": {"full_name": "o/r"}},
            },
            jobs_by_run={
                40: [{"name": target.aggregate_job, "conclusion": "success"}],
                30: [{"name": target.refresh_job, "conclusion": "success"}],
            },
            artifacts_by_run={
                40: [{"name": f"{target.artifact_prefix}4-attempt-1", "expired": False, "created_at": "2026-12-22T17:00:00Z"}],
            },
        )
        found_rec = stale.find_stale_profile("o/r", "aarch64-linux", api_recovered, now=now, current_run_id=999)
        self.assertEqual("nightly", found_rec["source"])
        self.assertEqual(40, found_rec["run_id"])
        self.assertFalse(found_rec["needs_refresh"])

        # Case 5: no profile anywhere -> CLI exits 75 with JSON status=profile_stale and needs_refresh=True.
        api_none = make_api(
            nightly_runs=[_trusted_run(20, workflow=stale.NIGHTLY_WORKFLOW, head_sha="f" * 40, html_url="https://github.com/o/r/actions/runs/20")],
            refresh_artifacts=[],
            active_runs=[],
            jobs_by_run={20: [{"name": target.aggregate_job, "conclusion": "failure"}]},
            artifacts_by_run={},
        )
        stdout = io.StringIO()
        with (
            mock.patch.object(stale, "_gh_api", api_none),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            rc = stale.main(["find-profile", "--repo", "o/r", "--target", "aarch64-linux"])
        self.assertEqual(stale.EXIT_PROFILE_STALE, rc)
        payload = json.loads(stdout.getvalue())
        self.assertEqual("profile_stale", payload["status"])
        self.assertTrue(payload["needs_refresh"])
        self.assertEqual("https://github.com/o/r/actions/runs/20", payload["failing_nightly_url"])

    def test_refresh_artifact_lookup_rejects_fork_main_pull_request_and_other_workflows(self) -> None:
        target = stale.TARGETS["aarch64-linux"]

        def run_lookup(artifacts: list[dict], runs_by_id: dict[int, dict], jobs_by_run: dict[int, list[dict]]) -> dict | None:
            def api(path: str, key: str | None = None) -> object:
                if f"/actions/artifacts?name={target.refresh_artifact_name}" in path:
                    return {"artifacts": artifacts}
                run_id = int(path.split("/runs/")[1].split("/")[0])
                if "/jobs" in path:
                    return {"jobs": jobs_by_run.get(run_id, [])}
                if path.endswith(f"/actions/runs/{run_id}"):
                    return runs_by_id[run_id]
                raise AssertionError(f"unexpected path: {path}")

            return stale._newest_refresh_artifact("o/r", target, api)

        legit_artifact = {
            "name": target.refresh_artifact_name,
            "expired": False,
            "created_at": "2026-12-22T10:00:00Z",
            "workflow_run": {
                "id": 100,
                "head_branch": "main",
                "head_sha": "a" * 40,
                "repository_id": 1,
                "head_repository_id": 1,
            },
        }
        legit_run = {
            "id": 100,
            "path": ".github/workflows/nightly.yml",
            "event": "workflow_dispatch",
            "head_branch": "main",
            "head_sha": "a" * 40,
            "head_repository": {"full_name": "o/r"},
        }
        legit_jobs = [{"name": target.refresh_job, "conclusion": "success"}]

        # Every forged artifact is newer than legit_artifact (12:00 > 10:00) and has a job
        # matching check.refresh_job=success, yet must be rejected in favor of run 100.
        forged_cases = (
            (
                "fork PR from fork branch named main (mismatched head_repository_id)",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {
                        "id": 201,
                        "head_branch": "main",
                        "head_sha": "f" * 40,
                        "repository_id": 1,
                        "head_repository_id": 999,
                    },
                },
                {
                    "id": 201,
                    "path": ".github/workflows/pr.yml",
                    "event": "pull_request",
                    "head_branch": "main",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "attacker/r"},
                },
            ),
            (
                "missing repository_id / head_repository_id",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {"id": 202, "head_branch": "main", "head_sha": "f" * 40},
                },
                {
                    "id": 202,
                    "path": ".github/workflows/nightly.yml",
                    "event": "schedule",
                    "head_branch": "main",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "o/r"},
                },
            ),
            (
                "mismatched head_repository.full_name on run metadata",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {
                        "id": 203,
                        "head_branch": "main",
                        "head_sha": "f" * 40,
                        "repository_id": 1,
                        "head_repository_id": 1,
                    },
                },
                {
                    "id": 203,
                    "path": ".github/workflows/nightly.yml",
                    "event": "schedule",
                    "head_branch": "main",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "attacker/r"},
                },
            ),
            (
                "pull_request event",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {
                        "id": 204,
                        "head_branch": "main",
                        "head_sha": "f" * 40,
                        "repository_id": 1,
                        "head_repository_id": 1,
                    },
                },
                {
                    "id": 204,
                    "path": ".github/workflows/nightly.yml",
                    "event": "pull_request",
                    "head_branch": "main",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "o/r"},
                },
            ),
            (
                "push event",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {
                        "id": 205,
                        "head_branch": "main",
                        "head_sha": "f" * 40,
                        "repository_id": 1,
                        "head_repository_id": 1,
                    },
                },
                {
                    "id": 205,
                    "path": ".github/workflows/nightly.yml",
                    "event": "push",
                    "head_branch": "main",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "o/r"},
                },
            ),
            (
                "another workflow path",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {
                        "id": 206,
                        "head_branch": "main",
                        "head_sha": "f" * 40,
                        "repository_id": 1,
                        "head_repository_id": 1,
                    },
                },
                {
                    "id": 206,
                    "path": ".github/workflows/pr.yml",
                    "event": "workflow_dispatch",
                    "head_branch": "main",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "o/r"},
                },
            ),
            (
                "non-main head_branch in run metadata",
                {
                    "name": target.refresh_artifact_name,
                    "expired": False,
                    "created_at": "2026-12-22T12:00:00Z",
                    "workflow_run": {
                        "id": 207,
                        "head_branch": "main",
                        "head_sha": "f" * 40,
                        "repository_id": 1,
                        "head_repository_id": 1,
                    },
                },
                {
                    "id": 207,
                    "path": ".github/workflows/nightly.yml",
                    "event": "workflow_dispatch",
                    "head_branch": "feature/evil",
                    "head_sha": "f" * 40,
                    "head_repository": {"full_name": "o/r"},
                },
            ),
        )

        for label, forged_artifact, forged_run in forged_cases:
            with self.subTest(case=label):
                forged_id = forged_run["id"]
                found = run_lookup(
                    [forged_artifact, legit_artifact],
                    {forged_id: forged_run, 100: legit_run},
                    {forged_id: legit_jobs, 100: legit_jobs},
                )
                self.assertIsNotNone(found)
                self.assertEqual(100, found["run_id"])
                self.assertEqual("a" * 40, found["head_sha"])
                # Without the legitimate artifact, the forged one alone returns None.
                only_forged = run_lookup(
                    [forged_artifact],
                    {forged_id: forged_run},
                    {forged_id: legit_jobs},
                )
                self.assertIsNone(only_forged)

    def test_active_refresh_exists_rejects_fork_main_pull_request_push_and_wrong_workflow(self) -> None:
        target = stale.TARGETS["aarch64-linux"]
        untrusted_runs = (
            ("fork main PR", {"id": 301, "path": ".github/workflows/nightly.yml", "event": "pull_request", "head_branch": "main", "head_repository": {"full_name": "attacker/r"}}),
            ("fork main workflow_dispatch", {"id": 302, "path": ".github/workflows/nightly.yml", "event": "workflow_dispatch", "head_branch": "main", "head_repository": {"full_name": "attacker/r"}}),
            ("same-repo pull_request", {"id": 303, "path": ".github/workflows/nightly.yml", "event": "pull_request", "head_branch": "main", "head_repository": {"full_name": "o/r"}}),
            ("same-repo push", {"id": 304, "path": ".github/workflows/nightly.yml", "event": "push", "head_branch": "main", "head_repository": {"full_name": "o/r"}}),
            ("wrong workflow path", {"id": 305, "path": ".github/workflows/pr.yml", "event": "workflow_dispatch", "head_branch": "main", "head_repository": {"full_name": "o/r"}}),
            ("non-main head_branch", {"id": 306, "path": ".github/workflows/nightly.yml", "event": "workflow_dispatch", "head_branch": "feature/evil", "head_repository": {"full_name": "o/r"}}),
            ("missing head_repository", {"id": 307, "path": ".github/workflows/nightly.yml", "event": "schedule", "head_branch": "main"}),
        )
        for label, bad_run in untrusted_runs:
            with self.subTest(case=label):
                job_fetches: list[str] = []

                def api(path: str, key: str | None = None, run=bad_run, fetched=job_fetches) -> object:
                    if "/workflows/" in path:
                        return {"workflow_runs": [run] if "status=in_progress" in path else []}
                    fetched.append(path)
                    return {"jobs": [{"name": target.refresh_job, "status": "in_progress"}]}

                self.assertFalse(stale._active_refresh_exists("o/r", target, api, current_run_id=999))
                self.assertEqual([], job_fetches)

        # Trusted schedule and workflow_dispatch runs on main from the same repo ARE recognized.
        for event in ("schedule", "workflow_dispatch"):
            with self.subTest(trusted_event=event):
                good_run = _trusted_run(400, workflow=target.workflow, event=event)

                def ok_api(path: str, key: str | None = None, run=good_run) -> object:
                    if "/workflows/" in path:
                        return {"workflow_runs": [run] if "status=queued" in path else []}
                    return {"jobs": [{"name": target.refresh_job, "status": "queued"}]}

                self.assertTrue(stale._active_refresh_exists("o/r", target, ok_api, current_run_id=999))

    def test_find_night_profile_and_already_checked_reject_untrusted_runs(self) -> None:
        target = stale.TARGETS["aarch64-linux"]

        # Fork PR editing release-dry-run.yml from a branch named main must not supersede trusted nightly runs.
        forged_dry_run = {
            "id": 501,
            "head_sha": "f" * 40,
            "path": f".github/workflows/{stale.NIGHTLY_WORKFLOW}",
            "event": "pull_request",
            "head_branch": "main",
            "head_repository": {"full_name": "attacker/r"},
        }
        trusted_dry_run = _trusted_run(500, workflow=stale.NIGHTLY_WORKFLOW, head_sha="a" * 40)

        def dry_api(path: str, key: str | None = None) -> object:
            if "/workflows/" in path:
                return {"workflow_runs": [forged_dry_run, trusted_dry_run]}
            run_id = int(path.split("/runs/")[1].split("/")[0])
            if run_id == 501:
                raise AssertionError("must not inspect jobs/artifacts of an untrusted fork dry run")
            if "/jobs" in path:
                return {"jobs": [{"name": target.aggregate_job, "conclusion": "success"}]}
            return {"artifacts": [{"name": f"{target.artifact_prefix}a-attempt-1", "expired": False, "created_at": "2026-12-22T04:00:00Z"}]}

        found = stale.find_night_profile("o/r", "aarch64-linux", dry_api)
        self.assertEqual(500, found["run_id"])

        # Untrusted run in already_checked (wrong repo / pull_request / wrong workflow) must not suppress main checks.
        for bad_run in (
            {"id": 601, "path": ".github/workflows/nightly.yml", "event": "schedule", "head_branch": "main", "head_repository": {"full_name": "attacker/r"}},
            {"id": 602, "path": ".github/workflows/pr.yml", "event": "schedule", "head_branch": "main", "head_repository": {"full_name": "o/r"}},
            {"id": 603, "path": ".github/workflows/nightly.yml", "event": "pull_request", "head_branch": "main", "head_repository": {"full_name": "o/r"}},
        ):
            def checked_api(path: str, key: str | None = None, run=bad_run) -> object:
                if "/workflows/" in path:
                    return {"workflow_runs": [run]}
                raise AssertionError("must not inspect jobs of an untrusted run in already_checked")

            self.assertFalse(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=checked_api))

    def test_refresh_builds_workloads_only_profile_lists_and_ineligible_manifest(self) -> None:
        for target in ("aarch64-linux", "aarch64-macos"):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                out_dir = root / "refresh-out"
                fake_bun = root / "bun"
                fake_bun.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                fake_bun.chmod(0o755)
                startup_scenarios = ("direct-help",) if target == "aarch64-linux" else ()
                startup_exclude = ("direct-help", "direct-version", "direct-status", "direct-sessions")
                tc = types.SimpleNamespace(
                    target=target,
                    platform=types.SimpleNamespace(
                        read_control_identity=mock.Mock(return_value={}),
                        STARTUP_SCENARIOS=startup_scenarios,
                        STARTUP_EXCLUDE_SCENARIOS=startup_exclude,
                    ),
                )

                def fake_merge(_tc, _inputs, output, _log):
                    output.parent.mkdir(parents=True, exist_ok=True)
                    output.write_bytes(b"merged-profdata")
                    return 1

                def fake_exempt(_tc, paths, _sha, _scenarios, *, benchmark_profiles=()):
                    self.assertEqual((), tuple(benchmark_profiles))
                    paths.startup_exempt.write_text("core.start\n", encoding="utf-8")
                    paths.startup_order.write_text("core.start\n", encoding="utf-8")
                    return {"exempt_functions": 1}

                def fake_no_merge(_tc, paths, *, benchmark_profiles=(), startup_scenarios=()):
                    self.assertEqual((), tuple(benchmark_profiles))
                    self.assertEqual(startup_exclude, tuple(startup_scenarios))
                    paths.no_merge_functions.write_text("core.cli\n", encoding="utf-8")
                    return paths.no_merge_functions

                def fake_rodata(_tc, paths, **_kwargs):
                    out = paths.logs / "cold-rodata-exclude.txt"
                    out.write_text("core.cli\n", encoding="utf-8")
                    return out

                training_result = types.SimpleNamespace(
                    scenarios=13,
                    merged_raw_profiles=13,
                )
                with contextlib.ExitStack() as stack:
                    stack.enter_context(mock.patch.object(stale.Toolchain, "discover", return_value=tc))
                    resolve_mock = stack.enter_context(
                        mock.patch.object(stale, "resolve_executable", autospec=True, wraps=stale.resolve_executable)
                    )
                    stack.enter_context(mock.patch.object(stale, "load_corpus", return_value=object()))
                    stack.enter_context(mock.patch.object(stale, "build_control_and_bitcode", return_value=(root / "fx", "b" * 64)))
                    stack.enter_context(mock.patch.object(stale, "build_instrumented", return_value=[root / "smoke.profraw"]))
                    stack.enter_context(mock.patch.object(stale, "merge_profile_batch", side_effect=fake_merge))
                    run_corpus_mock = stack.enter_context(mock.patch.object(stale, "run_corpus", return_value=training_result))
                    exempt_mock = stack.enter_context(mock.patch.object(stale, "exempt_cold_startup_functions", side_effect=fake_exempt))
                    stack.enter_context(mock.patch.object(stale, "collect_no_merge_functions", side_effect=fake_no_merge))
                    stack.enter_context(mock.patch.object(stale, "collect_cold_rodata_exclude_functions", side_effect=fake_rodata))
                    stack.enter_context(mock.patch.object(stale, "checkout_sha", return_value="e" * 40))
                    args = types.SimpleNamespace(
                        output_dir=out_dir,
                        llvm_bin=str(root / "llvm"),
                        target=target,
                        zig="zig",
                        bun=str(fake_bun),
                        corpus=stale.DEFAULT_CORPUS,
                    )
                    manifest_path = stale.run_refresh(args)

                resolve_mock.assert_called_once_with(str(fake_bun), "runtime executable", "Bun")
                self.assertEqual(fake_bun.resolve(), run_corpus_mock.call_args.kwargs["bun"])
                self.assertTrue(run_corpus_mock.called)
                self.assertEqual(target == "aarch64-linux", exempt_mock.called)
                payload = json.loads(manifest_path.read_text(encoding="utf-8"))
                self.assertEqual("passed", payload["status"])
                self.assertEqual(stale.STALE_PROFILE_STAGE, payload["stage"])
                self.assertIs(False, payload["eligible"])
                self.assertEqual("stale-refresh", payload["profile_source"])
                if startup_scenarios:
                    self.assertEqual(
                        {"exempt_functions": 1},
                        payload["evidence"]["profile"]["startup_exemption"],
                    )
                else:
                    self.assertNotIn("startup_exemption", payload["evidence"]["profile"])
                loaded = stale.load_night_profile(out_dir, target)
                self.assertEqual("refresh", loaded.source)
                self.assertEqual("e" * 40, loaded.source_sha)

    def test_report_profile_stale_posts_once_per_night_sha_and_never_blames_main(self) -> None:
        check = stale.TARGETS["aarch64-macos"]
        open_issues: dict[int, dict[str, object]] = {}
        next_num = 50
        calls: list[tuple[list[str], str | None]] = []

        def gh(args, stdin):
            nonlocal next_num
            calls.append((list(args), stdin))
            if args[:2] == ["issue", "list"]:
                return json.dumps([
                    {"number": num, "title": info["title"]}
                    for num, info in open_issues.items()
                ])
            if args[:2] == ["issue", "view"]:
                num = int(args[2])
                info = open_issues[num]
                return json.dumps({"body": info["body"], "comments": [{"body": c} for c in info["comments"]]})
            if args[:2] == ["issue", "create"]:
                title = args[args.index("--title") + 1]
                num = next_num
                next_num += 1
                open_issues[num] = {"title": title, "body": stdin or "", "comments": []}
                return f"https://github.com/o/r/issues/{num}\n"
            if args[:2] == ["issue", "comment"]:
                num = int(args[2])
                open_issues[num]["comments"].append(stdin or "")
                return ""
            if args[:2] == ["issue", "close"]:
                num = int(args[2])
                open_issues.pop(num, None)
                return ""
            return ""

        # First profile_stale note for night SHA aaaa opens dedicated issue, never blames main.
        action1 = stale.report(
            "profile_stale",
            repo="o/r",
            run_url="https://github.com/o/r/actions/runs/101",
            commit="cccc",
            target="aarch64-macos",
            night_sha="aaaa",
            failing_nightly_url="https://github.com/o/r/actions/runs/88",
            drift_summary="6000 of 50000 profiled functions drifted (12.0%, limit 10%)",
            gh=gh,
        )
        self.assertEqual("opened a profile-stale issue", action1)
        self.assertEqual(check.stale_issue_title, open_issues[50]["title"])
        self.assertIn("<!-- pgso-stale-night:aaaa -->", open_issues[50]["body"])
        self.assertIn("https://github.com/o/r/actions/runs/88", open_issues[50]["body"])
        self.assertNotIn("would likely fail the same way", open_issues[50]["body"])

        # Next cron tick with the SAME night SHA aaaa posts nothing (deduped).
        action2 = stale.report(
            "profile_stale",
            repo="o/r",
            run_url="https://github.com/o/r/actions/runs/102",
            commit="dddd",
            target="aarch64-macos",
            night_sha="aaaa",
            failing_nightly_url="https://github.com/o/r/actions/runs/88",
            gh=gh,
        )
        self.assertEqual("already noted night aaaa on #50", action2)
        self.assertEqual([], open_issues[50]["comments"])

        # New night SHA bbbb posts one comment.
        action3 = stale.report(
            "profile_stale",
            repo="o/r",
            run_url="https://github.com/o/r/actions/runs/103",
            commit="eeee",
            target="aarch64-macos",
            night_sha="bbbb",
            failing_nightly_url="https://github.com/o/r/actions/runs/89",
            gh=gh,
        )
        self.assertEqual("commented on #50", action3)
        self.assertEqual(1, len(open_issues[50]["comments"]))
        self.assertIn("<!-- pgso-stale-night:bbbb -->", open_issues[50]["comments"][0])

        # A passing run closes both any failure issue and the profile-too-old issue.
        open_issues[51] = {"title": check.issue_title, "body": "old fail", "comments": []}
        action4 = stale.report(
            "success",
            repo="o/r",
            run_url="https://github.com/o/r/actions/runs/104",
            commit="ffff",
            target="aarch64-macos",
            gh=gh,
        )
        self.assertEqual("closed #50, #51", action4)
        self.assertEqual({}, open_issues)

    def test_already_checked_does_not_count_runs_where_refresh_ran(self) -> None:
        check = stale.TARGETS["aarch64-linux"]
        for refresh_conclusion in ("success", "failure", "cancelled", "timed_out"):
            with self.subTest(refresh_conclusion=refresh_conclusion):
                def api(path: str, key: str | None = None, conclusion: str = refresh_conclusion) -> object:
                    if "/workflows/" in path:
                        return {"workflow_runs": [_trusted_run(77, workflow=check.workflow)]}
                    return {
                        "jobs": [
                            {"name": check.candidate_job, "conclusion": "success"},
                            {"name": check.refresh_job, "conclusion": conclusion},
                            {"name": check.report_job, "conclusion": "success"},
                        ]
                    }

                self.assertFalse(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=api))

        # A run where refresh was skipped (or absent) and candidate + report succeeded still counts.
        for jobs in (
            [
                {"name": check.candidate_job, "conclusion": "success"},
                {"name": check.refresh_job, "conclusion": "skipped"},
                {"name": check.report_job, "conclusion": "success"},
            ],
            [
                {"name": check.candidate_job, "conclusion": "success"},
                {"name": check.report_job, "conclusion": "success"},
            ],
        ):
            def ok_api(path: str, key: str | None = None, items=jobs) -> object:
                if "/workflows/" in path:
                    return {"workflow_runs": [_trusted_run(77, workflow=check.workflow)]}
                return {"jobs": items}

            self.assertTrue(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=ok_api))

    def test_workflows_require_exit_75_plus_profile_stale_status_and_isolate_releases(self) -> None:
        pr_text = (WORKFLOWS / "pr.yml").read_text(encoding="utf-8")
        pr_stale = workflow_jobs(pr_text)["pgso-stale-linux-arm64"]
        self.assertIn('-eq 75', pr_stale)
        self.assertIn('profile_stale', pr_stale)
        self.assertNotIn('-eq 2', pr_stale)

        nightly_text = (WORKFLOWS / "nightly.yml").read_text(encoding="utf-8")
        nightly_jobs = workflow_jobs(nightly_text)
        for slug in ("linux-arm64", "macos-arm64"):
            decide = nightly_jobs[f"pgso-stale-{slug}-decide"]
            cand = nightly_jobs[f"pgso-stale-{slug}"]
            ref = nightly_jobs[f"pgso-stale-{slug}-refresh"]
            rep = nightly_jobs[f"pgso-stale-{slug}-report"]

            # Finding 3: decide exports refresh-in-progress; candidate and refresh gate on it;
            # refresh has per-target concurrency (cancel-in-progress: false) and pre-build re-check.
            self.assertIn("refresh-in-progress:", decide)
            self.assertIn(f"needs.pgso-stale-{slug}-decide.outputs.refresh-in-progress != 'true'", cand)
            self.assertIn(f"needs.pgso-stale-{slug}-decide.outputs.refresh-in-progress != 'true'", ref)
            self.assertIn(f"group: pgso-stale-refresh-{slug}", ref)
            self.assertIn("cancel-in-progress: false", ref)
            self.assertIn("scripts.pgso.stale find-profile", ref)

            # Finding 2: refresh jobs install bun, E2E deps, pass --bun, and Linux sets up zsh.
            self.assertIn('bun: "true"', ref)
            self.assertIn('--bun "${{ steps.setup.outputs.bun-bin }}"', ref)
            self.assertIn("bun install --frozen-lockfile", ref)
            if slug == "linux-arm64":
                self.assertIn("skip_global_compinit=1", ref)

            # Finding 5 & 9: report checks refresh result and serializes per target.
            self.assertIn(f"REFRESH_RESULT: ${{{{ needs.pgso-stale-{slug}-refresh.result }}}}", rep)
            self.assertIn(f"REFRESH_IN_PROGRESS: ${{{{ needs.pgso-stale-{slug}-decide.outputs.refresh-in-progress }}}}", rep)
            self.assertIn('"$REFRESH_RESULT" = failure', rep)
            self.assertIn('"$REFRESH_RESULT" = cancelled', rep)
            self.assertIn(f"group: pgso-stale-report-{slug}", rep)
            self.assertIn("cancel-in-progress: false", rep)

            # Exact artifact name (Finding 7) and exit-75 + profile_stale contract.
            self.assertIn('-eq 75', cand)
            self.assertIn('profile_stale', cand)
            self.assertIn(f"name: pgso-stale-profile-{slug}\n", ref)

        # Finding 8: bisect find-profile steps in both release-draft and pgso-bisect.yml handle exit 75 under set +e.
        for path in (
            PGSO.parents[1] / ".github" / "release-draft" / "release.yml",
            WORKFLOWS / "pgso-bisect.yml",
        ):
            bisect_text = path.read_text(encoding="utf-8")
            marker = "- name: Find the newest qualified night's profile"
            self.assertIn(marker, bisect_text, str(path))
            step = bisect_text.split(marker, 1)[1].split("\n      - name:", 1)[0]
            self.assertIn("set +e", step, str(path))
            self.assertIn('-eq 75', step, str(path))
            self.assertIn('printf \'%s\\n\' "$night"', step, str(path))

        # Finding 9: scripts/pgso/README.md documents exit 75, stale refresh, and the profile-too-old issue.
        readme = (PGSO / "README.md").read_text(encoding="utf-8")
        self.assertIn("75", readme)
        self.assertIn("scripts.pgso.stale refresh", readme)
        self.assertIn("profile too old", readme)

        for rel_name in ("release.yml", "release-dry-run.yml"):
            rel_text = (WORKFLOWS / rel_name).read_text(encoding="utf-8")
            self.assertNotIn("scripts.pgso.stale", rel_text)
            self.assertNotIn("pgso-stale-profile-", rel_text)

    def test_nightly_report_and_recheck_and_bisect_shell_scripts(self) -> None:
        import os
        import subprocess

        nightly_jobs = workflow_jobs((WORKFLOWS / "nightly.yml").read_text(encoding="utf-8"))

        def extract_run(job_body: str, step_name: str) -> str:
            part = job_body.split(f"- name: {step_name}\n", 1)[1]
            part = part.split("\n      - ", 1)[0]
            script = part.split("run: |\n", 1)[1]
            return "\n".join(line[10:] if line.startswith(" " * 10) else line for line in script.splitlines()) + "\n"

        # 1. Execute the report result-mapping snippet against a stubbed python3.
        report_script = extract_run(
            nightly_jobs["pgso-stale-linux-arm64-report"],
            "Open, update, or close the stale-profile issue",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            stub_bin = root / "bin"
            stub_bin.mkdir()
            (stub_bin / "python3").write_text(
                "#!/bin/sh\nprintf '%s\\n' \"$*\"\n",
                encoding="utf-8",
            )
            (stub_bin / "python3").chmod(0o755)
            base_env = {
                "PATH": f"{stub_bin}:{os.environ.get('PATH', '')}",
                "GITHUB_REPOSITORY": "o/r",
                "GITHUB_SHA": "abcd",
                "RUN_URL": "https://example/run/1",
                "NIGHT_SHA": "1111",
                "FAILING_NIGHTLY_URL": "",
                "DRIFT_SUMMARY": "",
            }
            report_cases = (
                ({"CANDIDATE_RESULT": "success", "CANDIDATE_OUTCOME": "profile_stale", "REFRESH_RESULT": "failure", "REFRESH_IN_PROGRESS": "false", "NEEDS_REFRESH": "false", "PROFILE_STATUS": "ok"}, "--result failure"),
                ({"CANDIDATE_RESULT": "skipped", "CANDIDATE_OUTCOME": "", "REFRESH_RESULT": "cancelled", "REFRESH_IN_PROGRESS": "false", "NEEDS_REFRESH": "true", "PROFILE_STATUS": "ok"}, "--result failure"),
                ({"CANDIDATE_RESULT": "skipped", "CANDIDATE_OUTCOME": "", "REFRESH_RESULT": "skipped", "REFRESH_IN_PROGRESS": "true", "NEEDS_REFRESH": "false", "PROFILE_STATUS": "ok"}, "--result profile_stale"),
                ({"CANDIDATE_RESULT": "success", "CANDIDATE_OUTCOME": "profile_stale", "REFRESH_RESULT": "success", "REFRESH_IN_PROGRESS": "false", "NEEDS_REFRESH": "false", "PROFILE_STATUS": "ok"}, "--result profile_stale"),
                ({"CANDIDATE_RESULT": "success", "CANDIDATE_OUTCOME": "success", "REFRESH_RESULT": "skipped", "REFRESH_IN_PROGRESS": "false", "NEEDS_REFRESH": "false", "PROFILE_STATUS": "ok"}, "--result success"),
            )
            for overrides, expected_flag in report_cases:
                res = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", report_script],
                    env={**base_env, **overrides},
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn(expected_flag, res.stdout, overrides)

            # 2. Execute the refresh pre-build recheck snippet.
            recheck_script = extract_run(
                nightly_jobs["pgso-stale-linux-arm64-refresh"],
                "Re-check whether a newer profile landed or another refresh is active",
            )
            recheck_cases = (
                # Newer fresh profile landed (run_id 500 != old 10) -> skip=true.
                (0, '{"status":"ok","needs_refresh":false,"refresh_in_progress":false,"run_id":500}', "10", 0, "skip=true"),
                # Same drifted profile still newest (run_id 10 == old 10) -> skip=false.
                (0, '{"status":"ok","needs_refresh":false,"refresh_in_progress":false,"run_id":10}', "10", 0, "skip=false"),
                # Active refresh detected -> skip=true.
                (75, '{"status":"profile_stale","refresh_in_progress":true}', "", 0, "skip=true"),
                # Missing profile and no active refresh -> skip=false.
                (75, '{"status":"profile_stale","refresh_in_progress":false}', "", 0, "skip=false"),
                # Exit 75 without status=profile_stale -> fail closed (exit 75).
                (75, '{"status":"error"}', "", 75, None),
            )
            for py_rc, payload, old_id, expected_rc, expected_out in recheck_cases:
                (stub_bin / "python3").write_text(
                    f"#!/bin/sh\nprintf '%s\\n' '{payload}'\nexit {py_rc}\n",
                    encoding="utf-8",
                )
                (stub_bin / "python3").chmod(0o755)
                gh_out = root / "gh_out"
                gh_out.write_text("", encoding="utf-8")
                res = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", recheck_script],
                    env={
                        "PATH": f"{stub_bin}:{os.environ.get('PATH', '')}",
                        "GITHUB_REPOSITORY": "o/r",
                        "GITHUB_RUN_ID": "999",
                        "GITHUB_OUTPUT": str(gh_out),
                        "OLD_RUN_ID": old_id,
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(expected_rc, res.returncode, (py_rc, payload, res.stdout, res.stderr))
                if expected_out is not None:
                    self.assertIn(expected_out, gh_out.read_text(encoding="utf-8"))

            # 3. Execute the release-draft bisect find-profile snippet on exit 75: prints $night and exits 75.
            draft_text = (PGSO.parents[1] / ".github" / "release-draft" / "release.yml").read_text(encoding="utf-8")
            bisect_step = draft_text.split("- name: Find the newest qualified night's profile\n", 1)[1].split("\n      - name:", 1)[0]
            bisect_script = "\n".join(
                line[10:] if line.startswith(" " * 10) else line
                for line in bisect_step.split("run: |\n", 1)[1].splitlines()
            ) + "\n"
            (stub_bin / "python3").write_text(
                '#!/bin/sh\nprintf \'{"status":"profile_stale","failing_nightly_url":"https://example/fail"}\\n\'\nexit 75\n',
                encoding="utf-8",
            )
            (stub_bin / "python3").chmod(0o755)
            gh_out = root / "bisect_out"
            gh_out.write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", bisect_script],
                env={
                    "PATH": f"{stub_bin}:{os.environ.get('PATH', '')}",
                    "GITHUB_REPOSITORY": "o/r",
                    "TARGET": "aarch64-linux",
                    "GITHUB_OUTPUT": str(gh_out),
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(75, res.returncode)
            self.assertIn('"status":"profile_stale"', res.stdout)
            self.assertIn("No fresh PGSO stale profile is available", res.stdout)

    def test_stale_run_candidate_keeps_cold_pre_minsize_off_for_fx(self) -> None:
        class _Stop(Exception):
            pass

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prof_dir = root / "prof"
            prof_dir.mkdir()
            prof = prof_dir / "merged.profdata"
            prof.write_bytes(b"prof")
            no_merge = prof_dir / "no-merge-functions.txt"
            no_merge.write_text("fn_a\n", encoding="utf-8")
            exclude = prof_dir / "cold-rodata-exclude.txt"
            exclude.write_text("fn_b\n", encoding="utf-8")
            night = stale.NightProfile(
                profile=prof,
                profile_sha256="p" * 64,
                source_sha="a" * 40,
                update_channel="stable",
                lists={
                    "no-merge-functions.txt": no_merge,
                    "cold-rodata-exclude.txt": exclude,
                },
                source="nightly",
            )
            fake_tc = mock.Mock(
                platform=mock.Mock(read_control_identity=mock.Mock(return_value={"arch": "x86_64"}))
            )
            fake_records = mock.Mock(check_share=mock.Mock(return_value=0.0))
            seen: list[tuple[str, bool]] = []

            def fake_apply(_tc, paths, _sha, **kwargs):
                explicit = kwargs.get("enable_cold_pre_minsize")
                effective = (
                    pipeline.cold_pre_minsize_enabled(paths.selector)
                    if explicit is None
                    else explicit
                )
                seen.append((paths.selector, bool(effective)))
                raise _Stop()

            args = types.SimpleNamespace(
                output_dir=root / "out",
                profile_dir=prof_dir,
                target="x86_64-linux",
                zig="zig",
                llvm_bin="/tmp/llvm/bin",
            )
            with (
                mock.patch.object(stale, "load_night_profile", return_value=night),
                mock.patch.object(stale.Toolchain, "discover", return_value=fake_tc),
                mock.patch.object(stale, "build_control_and_bitcode", return_value=(root / "ctrl", "b" * 64)),
                mock.patch.object(stale, "profiled_function_count", return_value=10),
                mock.patch.object(stale, "probe_profile_use", return_value=fake_records),
                mock.patch.object(stale, "add_zero_records", return_value=(0, 0, 0)),
                mock.patch.object(stale, "apply_profile", side_effect=fake_apply),
                self.assertRaises(_Stop),
            ):
                stale.run_candidate(args)
            self.assertEqual([("fx", False)], seen)


if __name__ == "__main__":
    unittest.main()
