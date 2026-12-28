from __future__ import annotations

import contextlib
import os
import pathlib
import re
import shutil
import tempfile
import unittest
from unittest import mock

from scripts.pgso import profile_supplement
from scripts.pgso.model import PgsoError
from scripts.pgso.pipeline import TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG
from scripts.pgso.profile_supplement import (
    PROFILE_SUMMARY_CUTOFF_COLD,
    SUPPLEMENT_COLD_THRESHOLD_MULTIPLIER,
    extract_compatible_profile,
    map_production_profile,
    speed_shaped_functions,
    verify_supplement_functions,
)


def profile_text(*records: tuple[str, int, tuple[int, ...]]) -> str:
    blocks = []
    for name, function_hash, counters in records:
        values = "\n".join(str(value) for value in counters)
        blocks.append(
            f"{name}\n"
            "# Func Hash:\n"
            f"{function_hash}\n"
            "# Num Counters:\n"
            f"{len(counters)}\n"
            "# Counter Values:\n"
            f"{values}"
        )
    return "# IR level Instrumentation Flag\n:ir\n" + "\n\n".join(blocks) + "\n"


class ProfileSupplementTests(unittest.TestCase):
    def test_temporal_metadata_does_not_change_counter_projection(self) -> None:
        production = profile_text(("fx;hot", 7, (10, 20)), ("fx;cold", 8, (1,)))
        benchmark = profile_text(("bench;hot", 7, (4, 5)))
        header = "# IR level Instrumentation Flag\n:ir\n"
        temporal = header + (
            ":temporal_prof_traces\n"
            "# Num Temporal Profile Traces:\n1\n"
            "# Temporal Profile Trace Stream Size:\n1\n"
            "# Weight:\n1\n# Num Functions:\n2\nfx;hot\nfx;cold\n\n"
        ) + production[len(header):]
        expected = map_production_profile(
            production, benchmark, source_module="fx", destination_module="bench",
        )
        actual = map_production_profile(
            temporal, benchmark, source_module="fx", destination_module="bench",
        )
        self.assertEqual(expected, actual)
        self.assertEqual(31, actual.total_counter_value)
        self.assertNotIn(":temporal_prof_traces", actual.text)

    def test_temporal_metadata_does_not_hide_invalid_function_records(self) -> None:
        header = "# IR level Instrumentation Flag\n:ir\n"
        metadata = ":temporal_prof_traces\n# Num Temporal Profile Traces:\n0\n\n"
        for suffix in ("", "broken function record"):
            with self.subTest(suffix=suffix), self.assertRaises(PgsoError):
                map_production_profile(
                    header + metadata + suffix,
                    profile_text(("bench;hot", 7, (1,))),
                    source_module="fx", destination_module="bench",
                )

    def test_supplements_follow_the_production_cold_cutoff(self) -> None:
        self.assertEqual(600_000, PROFILE_SUMMARY_CUTOFF_COLD)
        self.assertEqual(1.5, SUPPLEMENT_COLD_THRESHOLD_MULTIPLIER)

    def test_reads_speed_shaped_functions_from_profile_use_ir(self) -> None:
        ir = """
define internal void @core.output.diff.hot() #3 {
  ret void
}
define internal void @core.output.diff.cold() #4 {
  ret void
}
define internal void @mem.helper() #3 {
  ret void
}
attributes #3 = { nounwind }
attributes #4 = { cold minsize nounwind }
"""

        self.assertEqual(
            ("core.output.diff.hot",),
            speed_shaped_functions(ir, ("core.output.diff.",)),
        )

    def test_speed_shaped_functions_decodes_escaped_llvm_function_names(self) -> None:
        expected = r'core.output.Blob("a","\x8d' + "\u0347" + '")'
        ir = (
            'define internal void @"core.output.Blob(\\22a\\22,\\22\\\\x8d\\CD\\87\\22)"() #3 {\n'
            "  ret void\n"
            "}\n"
            'attributes #3 = { nounwind }\n'
        )
        self.assertEqual((expected,), speed_shaped_functions(ir, ("core.output.",)))

        bad_ir = 'define internal void @"core.output.bad\\ZZ"() #3 {\n  ret void\n}\nattributes #3 = { nounwind }\n'
        with self.assertRaises(PgsoError):
            speed_shaped_functions(bad_ir, ("core.output.",))

    def test_includes_hot_inlined_benchmark_functions_and_still_rejects_hash_mismatch(
        self,
    ) -> None:
        ir = """
define internal void @ui.render_engine.surviving_speed() #3 {
  ret void
}
define internal void @ui.render_engine.surviving_cold() #4 {
  ret void
}
attributes #3 = { nounwind }
attributes #4 = { cold minsize nounwind }
"""
        benchmark = profile_text(
            ("ui-activity-progress-bench;ui.render_engine.surviving_speed", 11, (100_000,)),
            ("ui-activity-progress-bench;ui.render_engine.surviving_cold", 12, (10_000,)),
            ("ui-activity-progress-bench;ui.render_engine.inlined_hot", 101, (10_000,)),
            ("ui-activity-progress-bench;ui.render_engine.inlined_hot_hash_mismatch", 202, (10_000,)),
            ("ui-activity-progress-bench;ui.render_engine.inlined_cold_below_cutoff", 302, (500,)),
            ("ui-activity-progress-bench;ui.render_engine.dead_cold", 303, (1,)),
            ("ui-activity-progress-bench;other.family.inlined_hot", 404, (10_000,)),
        )
        production = profile_text(
            ("fx;ui.render_engine.surviving_speed", 11, (1,)),
            ("fx;ui.render_engine.surviving_cold", 12, (1,)),
            ("fx;ui.render_engine.inlined_hot", 101, (1,)),
            ("fx;ui.render_engine.inlined_hot_hash_mismatch", 999, (1,)),
            ("fx;ui.render_engine.inlined_cold_below_cutoff", 302, (1,)),
            ("fx;ui.render_engine.dead_cold", 303, (1,)),
            ("fx;other.family.inlined_hot", 404, (1,)),
        )

        selected = speed_shaped_functions(
            ir,
            ("ui.render_engine.",),
            benchmark_text=benchmark,
            source_module="ui-activity-progress-bench",
        )
        self.assertEqual(
            (
                "ui.render_engine.surviving_speed",
                "ui.render_engine.inlined_hot",
                "ui.render_engine.inlined_hot_hash_mismatch",
            ),
            selected,
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="ui-activity-progress-bench",
            destination_module="fx",
            allowed_prefixes=("ui.render_engine.",),
            speed_functions=selected,
        )
        self.assertEqual(
            (
                "fx;ui.render_engine.surviving_speed",
                "fx;ui.render_engine.inlined_hot",
            ),
            supplement.function_names,
        )
        self.assertNotIn("inlined_hot_hash_mismatch", supplement.text)
        self.assertNotIn("inlined_cold_below_cutoff", supplement.text)
        self.assertNotIn("dead_cold", supplement.text)
        self.assertNotIn("surviving_cold", supplement.text)
        self.assertNotIn("other.family.inlined_hot", supplement.text)

    def test_verifies_production_functions_are_speed_shaped_or_optimized_away(self) -> None:
        ir = """
define internal void @core.output.diff.hot() #3 {
  ret void
}
attributes #3 = { nounwind }
"""

        self.assertEqual(
            {
                "core.output.diff.hot": "speed",
                "core.output.diff.inlined": "optimized_away",
            },
            verify_supplement_functions(
                ir,
                (
                    "fx;core.output.diff.hot",
                    "fx;core.output.diff.inlined",
                ),
                production_module="fx",
            ),
        )

    def test_rejects_a_supplement_function_left_size_shaped(self) -> None:
        ir = """
define internal void @core.output.diff.cold() #4 {
  ret void
}
attributes #4 = { cold minsize nounwind }
"""

        with self.assertRaisesRegex(PgsoError, "remained size-shaped"):
            verify_supplement_functions(
                ir,
                ("fx;core.output.diff.cold",),
                production_module="fx",
            )

    def test_extracts_only_compatible_functions_in_the_workload_family(self) -> None:
        production = profile_text(
            ("fx;core.workspace.file_index.scoreAsciiRange", 41, (1, 0)),
            ("fx;core.workspace.file_index.findWorstSlot", 42, (1,)),
            ("fx;mem.Allocator.alloc", 43, (1,)),
        )
        benchmark = profile_text(
            (
                "file-index-bench;core.workspace.file_index.scoreAsciiRange",
                41,
                (80, 20),
            ),
            (
                "file-index-bench;core.workspace.file_index.findWorstSlot",
                999,
                (100,),
            ),
            ("file-index-bench;mem.Allocator.alloc", 43, (500,)),
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="file-index-bench",
            destination_module="fx",
            allowed_prefixes=("core.workspace.file_index.",),
            speed_functions=("core.workspace.file_index.scoreAsciiRange",),
        )

        self.assertEqual(
            ("fx;core.workspace.file_index.scoreAsciiRange",),
            supplement.function_names,
        )
        # cold_threshold = 1, target_peak = 2; scoreAsciiRange already has (1, 0)
        # so deficit is 1 -> normalized (1, 1) (merging to (2, 1)), no pad at cutoff 1.
        self.assertEqual(2, supplement.total_counter_value)
        self.assertIn(
            "fx;core.workspace.file_index.scoreAsciiRange",
            supplement.text,
        )
        self.assertNotIn("findWorstSlot", supplement.text)
        self.assertNotIn("mem.Allocator", supplement.text)

    def test_rejects_a_family_without_a_compatible_nonzero_profile(self) -> None:
        production = profile_text(
            ("fx;core.output.diff.compute", 7, (1,)),
        )
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 8, (10,)),
        )

        with self.assertRaisesRegex(PgsoError, "no compatible nonzero functions"):
            extract_compatible_profile(
                production,
                benchmark,
                source_module="approval-review-bench",
                destination_module="fx",
                allowed_prefixes=("core.output.diff.",),
                speed_functions=("core.output.diff.compute",),
            )

        zero_benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 7, (0,)),
        )
        with self.assertRaisesRegex(PgsoError, "no compatible nonzero functions"):
            extract_compatible_profile(
                production,
                zero_benchmark,
                source_module="approval-review-bench",
                destination_module="fx",
                allowed_prefixes=("core.output.diff.",),
                speed_functions=("core.output.diff.compute",),
            )

    def test_rejects_a_stale_prefix_that_matches_no_production_functions(self) -> None:
        production = profile_text(
            ("fx;core.output.diff.compute", 7, (1,)),
        )
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 7, (10,)),
        )

        with self.assertRaisesRegex(
            PgsoError,
            r"profile supplement prefix matched no production functions: core\.terminal\.vt_emulator\.",
        ):
            extract_compatible_profile(
                production,
                benchmark,
                source_module="approval-review-bench",
                destination_module="fx",
                allowed_prefixes=(
                    "core.output.diff.",
                    "core.terminal.vt_emulator.",
                ),
                speed_functions=("core.output.diff.compute",),
            )

    def test_normalizes_workload_counts_relative_to_production_cold_cutoff(self) -> None:
        # Keep the hot background separate from the cold target (previously the
        # single record was already at 2x cutoff and was still blindly doubled).
        production = profile_text(
            ("fx;core.sessions.hot", 9, (100, 50, 25, 25)),
            ("fx;core.output.diff.compute", 7, (0, 0, 0, 0)),
        )
        benchmark = profile_text(
            (
                "approval-review-bench;core.output.diff.compute",
                7,
                (1_000_000, 500_000, 0, 250_000),
            ),
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="approval-review-bench",
            destination_module="fx",
            allowed_prefixes=("core.output.diff.",),
            speed_functions=("core.output.diff.compute",),
        )

        # cold_threshold = 50, target_peak = ceil(50 * 3 / 2) = 75 -> (75, 37, 0, 18).
        # delta_above = 75 <= 0.6 * 130 = 78, so no balancing pad is emitted.
        self.assertIn("\n75\n37\n0\n18\n", supplement.text)
        self.assertNotIn("__fx_profile_summary.supplement_pad.", supplement.text)
        self.assertEqual(130, supplement.total_counter_value)

    def test_raises_a_low_workload_count_above_the_production_cold_cutoff(self) -> None:
        production = profile_text(
            ("fx;core.sessions.hot", 9, (100, 50, 25, 25)),
            ("fx;core.output.diff.compute", 7, (0, 0, 0, 0)),
        )
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 7, (10, 5, 0, 1)),
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="approval-review-bench",
            destination_module="fx",
            allowed_prefixes=("core.output.diff.",),
            speed_functions=("core.output.diff.compute",),
        )

        # cold_threshold = 50, target_peak = 75 -> (75, 37, 0, 7), sum = 119.
        # delta_above = 75 > 0.6 * 119 = 71.4 -> pad_mass = ceil(3.6 / 0.6) = 6.
        self.assertIn("\n75\n37\n0\n7\n", supplement.text)
        self.assertIn(
            "fx;__fx_profile_summary.supplement_pad.approval-review-bench\n"
            "# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n6\n",
            supplement.text,
        )
        self.assertEqual(
            ("fx;core.output.diff.compute",),
            supplement.function_names,
        )
        self.assertEqual(125, supplement.total_counter_value)

    def _merge_profile_texts(self, *texts: str) -> tuple[profile_supplement.ProfileRecord, ...]:
        merged: dict[str, tuple[int, list[int]]] = {}
        for text in texts:
            for record in profile_supplement._parse_profile(text):
                if record.name in merged:
                    existing_hash, existing_counts = merged[record.name]
                    self.assertEqual(existing_hash, record.function_hash)
                    self.assertEqual(len(existing_counts), len(record.counters))
                    merged[record.name] = (
                        existing_hash,
                        [a + b for a, b in zip(existing_counts, record.counters, strict=True)],
                    )
                else:
                    merged[record.name] = (record.function_hash, list(record.counters))
        return tuple(
            profile_supplement.ProfileRecord(
                name=name,
                function_hash=function_hash,
                counters=tuple(counters),
                lines=(),
            )
            for name, (function_hash, counters) in merged.items()
        )

    def test_already_hot_function_is_not_inflated_while_cold_peer_is_lifted(self) -> None:
        production = profile_text(
            ("fx;core.output.diff.already_hot", 11, (200, 10, 5)),
            ("fx;core.output.diff.cold_peer", 12, (0, 0, 0)),
            ("fx;core.sessions.bg", 13, (100, 50, 50, 50, 50)),
        )
        # total = 515, 0.6 * 515 = 309: 200 + 100 = 300 < 309, +50 = 350 -> cutoff = 50, target = 75.
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.already_hot", 11, (5, 500, 5)),
            ("approval-review-bench;core.output.diff.cold_peer", 12, (100, 50, 0)),
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="approval-review-bench",
            destination_module="fx",
            allowed_prefixes=("core.output.diff.",),
            speed_functions=(
                "core.output.diff.already_hot",
                "core.output.diff.cold_peer",
            ),
        )

        self.assertEqual(
            (
                "fx;core.output.diff.already_hot",
                "fx;core.output.diff.cold_peer",
            ),
            supplement.function_names,
        )
        parsed = {r.name: r.counters for r in profile_supplement._parse_profile(supplement.text)}
        # already_hot (200 >= 75) gets all-zero counts so its branch ratios stay intact.
        self.assertEqual((0, 0, 0), parsed["fx;core.output.diff.already_hot"])
        self.assertEqual((75, 37, 0), parsed["fx;core.output.diff.cold_peer"])

    def test_all_already_hot_supplement_stays_nonzero_without_inflating_cutoff(self) -> None:
        production = profile_text(
            ("fx;core.output.diff.compute", 7, (100, 50, 25, 25)),
        )
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 7, (1_000, 500, 0, 250)),
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="approval-review-bench",
            destination_module="fx",
            allowed_prefixes=("core.output.diff.",),
            speed_functions=("core.output.diff.compute",),
        )

        self.assertEqual(("fx;core.output.diff.compute",), supplement.function_names)
        self.assertGreater(supplement.total_counter_value, 0)
        parsed = {r.name: r.counters for r in profile_supplement._parse_profile(supplement.text)}
        self.assertEqual((1, 0, 0, 0), parsed["fx;core.output.diff.compute"])
        merged = self._merge_profile_texts(production, supplement.text)
        self.assertLessEqual(profile_supplement._cold_counter_threshold(merged), 50)

    def test_peak_aligned_deficit_handles_mismatched_peak_blocks(self) -> None:
        production = profile_text(
            ("fx;core.sessions.hot", 9, (100, 50, 25, 25)),
            ("fx;core.output.diff.compute", 7, (0, 60)),
        )
        # total = 260, target = 156: 100 + 60 = 160 -> cutoff = 60, target_peak = 90.
        # Production peaks at index 1 (60), benchmark peaks at index 0 (1000).
        # Naive `90 - 60 = 30` would add `(30, 1)` -> merged `(30, 61)` (< 90!).
        # Peak-aligned deficit `90 - 0 = 90` guarantees merged peak `>= 90`.
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 7, (1_000, 1)),
        )

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="approval-review-bench",
            destination_module="fx",
            allowed_prefixes=("core.output.diff.",),
            speed_functions=("core.output.diff.compute",),
        )

        merged = {
            r.name: r.counters
            for r in self._merge_profile_texts(production, supplement.text)
        }
        self.assertGreaterEqual(max(merged["fx;core.output.diff.compute"]), 90)

    def test_parallel_supplements_do_not_inflate_production_cold_cutoff(self) -> None:
        # Three independent benchmark families computed concurrently against the
        # same unmerged production profile, each full of single-counter cold
        # functions (worst case for 60% cutoff inflation).
        prod_records: list[tuple[str, int, tuple[int, ...]]] = [
            ("fx;core.prod.hot_a", 1, (10_000,)),
            ("fx;core.prod.hot_b", 2, (8_000,)),
            ("fx;core.prod.borderline_warm", 3, (1_100,)),
            ("fx;core.prod.tail", 4, (1_000,) * 12 + (100,) * 20),
        ]
        for fam_idx, family in enumerate(("core.a.", "core.b.", "core.c."), start=1):
            for fn_idx in range(20):
                prod_records.append((f"fx;{family}fn_{fn_idx}", fam_idx * 100 + fn_idx, (0,)))
        production = profile_text(*prod_records)
        pre_cutoff = profile_supplement._cold_counter_threshold(
            profile_supplement._parse_profile(production)
        )
        self.assertEqual(1_000, pre_cutoff)
        expected_target = profile_supplement._supplement_target_peak(pre_cutoff)

        supplements = []
        for fam_idx, (mod, family) in enumerate(
            (("bench-a", "core.a."), ("bench-b", "core.b."), ("bench-c", "core.c.")),
            start=1,
        ):
            bench_records = [
                (f"{mod};{family}fn_{fn_idx}", fam_idx * 100 + fn_idx, (500,))
                for fn_idx in range(20)
            ]
            supplements.append(
                extract_compatible_profile(
                    production,
                    profile_text(*bench_records),
                    source_module=mod,
                    destination_module="fx",
                    allowed_prefixes=(family,),
                    speed_functions=tuple(f"{family}fn_{fn_idx}" for fn_idx in range(20)),
                )
            )

        merged_records = self._merge_profile_texts(
            production, *(supp.text for supp in supplements)
        )
        post_cutoff = profile_supplement._cold_counter_threshold(merged_records)
        self.assertLessEqual(post_cutoff, pre_cutoff)
        merged_by_name = {r.name: r.counters for r in merged_records}
        # Pre-existing warm function above pre_cutoff stays strictly above post_cutoff.
        self.assertGreater(max(merged_by_name["fx;core.prod.borderline_warm"]), post_cutoff)
        # Every supplemented function reaches target_peak > post_cutoff.
        for supp in supplements:
            for name in supp.function_names:
                self.assertGreaterEqual(max(merged_by_name[name]), expected_target)
                self.assertGreater(max(merged_by_name[name]), post_cutoff)

    def test_pad_record_name_avoids_colliding_with_existing_record(self) -> None:
        production = profile_text(
            ("fx;core.sessions.hot", 9, (100, 50, 25, 25)),
            ("fx;core.output.diff.compute", 7, (0,)),
            ("fx;__fx_profile_summary.supplement_pad.bench", 1, (1,)),
        )
        benchmark = profile_text(("bench;core.output.diff.compute", 7, (10,)))

        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="bench",
            destination_module="fx",
            allowed_prefixes=("core.output.diff.",),
            speed_functions=("core.output.diff.compute",),
        )

        self.assertIn("fx;__fx_profile_summary.supplement_pad.bench.2\n", supplement.text)

    def test_all_profdata_merge_calls_preserve_temporal_trace_reservoir_size(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prod = root / "prod.profdata"
            bench = root / "bench.profdata"
            supp = root / "supp.proftext"
            prod.write_bytes(b"prod")
            bench.write_bytes(b"bench")
            supp.write_text("# IR level Instrumentation Flag\n:ir\n", encoding="utf-8")
            tc = mock.Mock(llvm_profdata=root / "llvm-profdata")
            merge_calls: list[tuple[str, ...]] = []

            def fake_run(argv, **_kwargs):
                merge_calls.append(tuple(str(part) for part in argv))
                pathlib.Path(argv[argv.index("-o") + 1]).write_bytes(b"out")
                return mock.Mock(stdout="")

            with mock.patch.object(profile_supplement, "run_checked", side_effect=fake_run):
                profile_supplement._dump_profile_text(
                    tc,
                    prod,
                    root / "dump.txt",
                    label="production",
                    log_dir=root / "logs",
                    progress=profile_supplement._TemporaryProgress(),
                )
                with mock.patch.object(
                    profile_supplement,
                    "map_production_profile",
                    return_value=mock.Mock(text="mapped"),
                ):
                    profile_supplement.create_mapped_benchmark_profile(
                        tc,
                        production_profile=prod,
                        benchmark_profile=bench,
                        output_text=root / "mapped.txt",
                        output_profile=root / "mapped.profdata",
                        source_module="fx",
                        destination_module="bench",
                        log_dir=root / "logs",
                    )
                profile_supplement.merge_profile_supplement(
                    tc,
                    production_profile=prod,
                    supplement_text=supp,
                    log_path=root / "logs" / "merge.json",
                )

            self.assertEqual(5, len(merge_calls))
            for argv in merge_calls:
                self.assertEqual("merge", argv[1])
                self.assertIn(TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG, argv)

    def test_rejects_malformed_counter_count(self) -> None:
        production = profile_text(("fx;core.output.diff.compute", 7, (1,)))
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.compute", 7, (10,))
        ).replace("# Num Counters:\n1", "# Num Counters:\n2")

        with self.assertRaisesRegex(PgsoError, "counter count"):
            extract_compatible_profile(
                production,
                benchmark,
                source_module="approval-review-bench",
                destination_module="fx",
                allowed_prefixes=("core.output.diff.",),
                speed_functions=("core.output.diff.compute",),
            )

    def test_maps_the_complete_production_summary_to_a_benchmark_safely(self) -> None:
        production = profile_text(
            ("fx;core.output.diff.same", 7, (100, 50)),
            ("fx;core.output.diff.changed", 8, (25,)),
            ("fx;core.sessions.unused", 9, (10,)),
        )
        benchmark = profile_text(
            ("approval-review-bench;core.output.diff.same", 7, (1, 1)),
            ("approval-review-bench;core.output.diff.changed", 80, (1,)),
            ("approval-review-bench;benchmark.main", 10, (1,)),
        )

        mapped = map_production_profile(
            production,
            benchmark,
            source_module="fx",
            destination_module="approval-review-bench",
        )

        self.assertEqual(
            ("core.output.diff.same",),
            mapped.compatible_function_names,
        )
        self.assertIn(
            "approval-review-bench;core.output.diff.same",
            mapped.text,
        )
        self.assertNotIn(
            "approval-review-bench;core.output.diff.changed\n",
            mapped.text,
        )
        self.assertEqual(185, mapped.total_counter_value)


class ProfileSupplementPathTests(unittest.TestCase):
    # A bare is_file() and stat() as a "missing" check raise a raw
    # PermissionError on Python 3.12 and 3.13, and on 3.14 call a profile
    # that cannot be read missing.

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix="fx-pgso-supplement-")
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name).resolve()
        self.toolchain = mock.Mock(llvm_profdata=pathlib.Path("/llvm/bin/llvm-profdata"))
        self.unwritten: set[pathlib.Path] = set()

    def profdata(self, argv, **_kwargs):
        """llvm-profdata: writes its `-o` file, unless it is in `unwritten`."""
        output = pathlib.Path(argv[argv.index("-o") + 1])
        if output not in self.unwritten:
            output.write_text("profile", encoding="utf-8")
        return mock.Mock(stderr="")

    @staticmethod
    def unreadable(path: pathlib.Path):
        from scripts.pgso.tests.test_unreadable_paths import denied, unsearchable_on_3_14

        return (
            ("is_file", lambda: denied("is_file", path)),
            ("stat", lambda: denied("stat", path)),
            ("3.14", lambda: unsearchable_on_3_14(path)),
        )

    def assert_messages(self, run, path: pathlib.Path, could_not_read: str, missing: str) -> None:
        """`run` says `could_not_read` for each way `path` cannot be read,
        and `missing` when nothing is written there."""
        with mock.patch.object(profile_supplement, "run_checked", self.profdata):
            for name, patch in self.unreadable(path):
                with self.subTest(case=name):
                    with patch(), self.assertRaises(PgsoError) as raised:
                        run()
                    self.assertEqual(could_not_read, str(raised.exception))
            path.unlink(missing_ok=True)
            self.unwritten.add(path)
            with self.subTest(case="missing"):
                with self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual(missing, str(raised.exception))

    def test_an_input_profile_that_cannot_be_checked_is_not_called_missing(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        production = self.root / "locked" / "production.profdata"
        production.parent.mkdir()
        benchmark = self.root / "benchmark.profdata"
        benchmark_ir = self.root / "benchmark.ll"
        for path in (production, benchmark, benchmark_ir):
            path.write_text("x", encoding="utf-8")
        output = self.root / "out"
        runs = {
            "supplement": lambda: profile_supplement.create_profile_supplement(
                self.toolchain,
                production_profile=production,
                benchmark_profile=benchmark,
                benchmark_ir=benchmark_ir,
                output_text=output / "supplement.txt",
                source_module="fx",
                destination_module="bench",
                allowed_prefixes=("core.",),
                log_dir=output / "logs",
            ),
            "mapped": lambda: profile_supplement.create_mapped_benchmark_profile(
                self.toolchain,
                production_profile=production,
                benchmark_profile=benchmark,
                output_text=output / "mapped.txt",
                output_profile=output / "mapped.profdata",
                source_module="fx",
                destination_module="bench",
                log_dir=output / "logs",
            ),
        }
        message = f"could not read production profile: {production}: Permission denied"

        def refused_run(*_args, **_kwargs):
            self.fail("llvm-profdata must not run")

        with mock.patch.object(profile_supplement, "run_checked", refused_run):
            for function, run in runs.items():
                for name, patch in self.unreadable(production):
                    with self.subTest(function=function, case=name):
                        with patch(), self.assertRaises(PgsoError) as raised:
                            run()
                        self.assertEqual(message, str(raised.exception))
                production.parent.chmod(0)
                try:
                    if mode_holds(lambda: os.stat(production)):
                        with self.subTest(function=function, case="a real mode 000 folder"):
                            with self.assertRaises(PgsoError) as raised:
                                run()
                            self.assertEqual(message, str(raised.exception))
                finally:
                    production.parent.chmod(0o755)
            for content in ("", None):
                if content is None:
                    production.unlink()
                else:
                    production.write_text(content, encoding="utf-8")
                for function, run in runs.items():
                    with self.subTest(function=function, case="missing" if content is None else "empty"):
                        with self.assertRaises(PgsoError) as raised:
                            run()
                        self.assertEqual(f"production profile is missing or empty: {production}", str(raised.exception))

    def test_a_text_profile_that_cannot_be_checked_is_not_called_missing(self) -> None:
        profile = self.root / "production.profdata"
        profile.write_text("x", encoding="utf-8")
        destination = self.root / "production.txt"
        self.assert_messages(
            lambda: profile_supplement._dump_profile_text(self.toolchain, profile, destination, label="production", log_dir=self.root, progress=profile_supplement._TemporaryProgress()),
            destination,
            f"could not read production text profile: {destination}: Permission denied",
            f"production text profile is missing: {destination}",
        )

    def test_a_mapped_profile_that_cannot_be_checked_is_not_called_missing(self) -> None:
        production = self.root / "production.profdata"
        benchmark = self.root / "benchmark.profdata"
        for path in (production, benchmark):
            path.write_text("x", encoding="utf-8")
        output_profile = self.root / "out" / "mapped.profdata"
        temporary = output_profile.with_name(".mapped.profdata.fixed.tmp")

        def run():
            profile_supplement.create_mapped_benchmark_profile(
                self.toolchain,
                production_profile=production,
                benchmark_profile=benchmark,
                output_text=self.root / "out" / "mapped.txt",
                output_profile=output_profile,
                source_module="fx",
                destination_module="bench",
                log_dir=self.root / "logs",
            )

        with mock.patch.object(profile_supplement, "map_production_profile", return_value=mock.Mock(text="mapped")), mock.patch.object(
            profile_supplement.uuid, "uuid4", return_value=mock.Mock(hex="fixed")
        ):
            self.assert_messages(
                run,
                temporary,
                f"could not read mapped benchmark profile: {temporary}: Permission denied",
                f"mapped benchmark profile is missing: {temporary}",
            )
        self.assertFalse(output_profile.exists())

    def test_a_merged_profile_that_cannot_be_checked_is_not_called_missing(self) -> None:
        production = self.root / "production.profdata"
        production.write_text("production", encoding="utf-8")
        temporary = production.with_name(".production.profdata.fixed.tmp")

        def run():
            profile_supplement.merge_profile_supplement(
                self.toolchain,
                production_profile=production,
                supplement_text=self.root / "supplement.txt",
                log_path=self.root / "merge.json",
            )

        with mock.patch.object(profile_supplement.uuid, "uuid4", return_value=mock.Mock(hex="fixed")):
            self.assert_messages(
                run,
                temporary,
                f"could not read merged production profile: {temporary}: Permission denied",
                f"merged production profile is missing: {temporary}",
            )
        self.assertEqual("production", production.read_text(encoding="utf-8"))

    # The `finally` removals must not raise a raw PermissionError in place
    # of the error in flight, such as the mapped profile that cannot be
    # read in an output folder that lost its search permission.

    def mapped_run(self, profiles: pathlib.Path):
        production = self.root / "production.profdata"
        benchmark = self.root / "benchmark.profdata"
        for path in (production, benchmark):
            path.write_text("x", encoding="utf-8")
        output_text = self.root / "text" / "mapped.txt"

        def run():
            return profile_supplement.create_mapped_benchmark_profile(
                self.toolchain,
                production_profile=production,
                benchmark_profile=benchmark,
                output_text=output_text,
                output_profile=profiles / "mapped.profdata",
                source_module="fx",
                destination_module="bench",
                log_dir=self.root / "logs",
            )

        return run, output_text.with_suffix(".production.txt"), output_text.with_suffix(".benchmark.txt")

    def test_a_mapped_profile_temporary_that_cannot_be_removed_keeps_the_first_error(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import denied, mode_holds

        profiles = self.root / "profiles"
        temporary = profiles / ".mapped.profdata.fixed.tmp"
        run, production_text, benchmark_text = self.mapped_run(profiles)
        could_not_read = f"could not read mapped benchmark profile: {temporary}: Permission denied"
        left = f"the temporary mapped benchmark profile {temporary} could not be removed"
        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(profile_supplement, "map_production_profile", return_value=mock.Mock(text="mapped")))
        patches.enter_context(mock.patch.object(profile_supplement.uuid, "uuid4", return_value=mock.Mock(hex="fixed")))
        patches.enter_context(mock.patch.object(profile_supplement, "run_checked", self.profdata))
        with patches:
            with self.subTest(case="a check and a removal that are refused"):
                with denied("stat", temporary), denied("unlink", temporary), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual(could_not_read, str(raised.exception))
                self.assertEqual([left], raised.exception.__notes__)
                self.assertTrue(temporary.exists())
                self.assertFalse(production_text.exists() or benchmark_text.exists())
            temporary.unlink()
            probe = self.root / "probe"
            (probe / "file").parent.mkdir()
            (probe / "file").write_text("x", encoding="utf-8")
            probe.chmod(0)
            holds = mode_holds(lambda: os.stat(probe / "file"))
            probe.chmod(0o755)
            if holds:

                def locking_profdata(argv, **kwargs):
                    result = self.profdata(argv, **kwargs)
                    if str(temporary) in argv:
                        profiles.chmod(0)
                    return result

                with self.subTest(case="a real output folder that loses its search permission"):
                    try:
                        with mock.patch.object(profile_supplement, "run_checked", locking_profdata), self.assertRaises(PgsoError) as raised:
                            run()
                    finally:
                        profiles.chmod(0o755)
                    self.assertEqual(could_not_read, str(raised.exception))
                    self.assertEqual([left], raised.exception.__notes__)
                    self.assertTrue(temporary.exists())
                temporary.unlink(missing_ok=True)
            with self.subTest(case="a removal refused after a run that passed"):
                with denied("unlink", production_text), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual(f"could not remove temporary production text profile: {production_text}: Permission denied", str(raised.exception))
                self.assertTrue((profiles / "mapped.profdata").exists())
                self.assertFalse(benchmark_text.exists())
            production_text.unlink()
            with self.subTest(case="a failed map with nothing left"):
                with mock.patch.object(profile_supplement, "map_production_profile", side_effect=PgsoError("bad map")), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual("bad map", str(raised.exception))
                self.assertFalse(hasattr(raised.exception, "__notes__"))
                self.assertFalse(production_text.exists() or benchmark_text.exists())

    def test_a_supplement_text_that_cannot_be_removed_keeps_the_first_error(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import denied

        paths = {name: self.root / name for name in ("production.profdata", "benchmark.profdata", "benchmark.ll")}
        for path in paths.values():
            path.write_text("x", encoding="utf-8")
        output_text = self.root / "out" / "supplement.txt"
        production_text = output_text.with_suffix(".production.txt")
        benchmark_text = output_text.with_suffix(".benchmark.txt")

        def run():
            return profile_supplement.create_profile_supplement(
                self.toolchain,
                production_profile=paths["production.profdata"],
                benchmark_profile=paths["benchmark.profdata"],
                benchmark_ir=paths["benchmark.ll"],
                output_text=output_text,
                source_module="fx",
                destination_module="bench",
                allowed_prefixes=("core.",),
                log_dir=self.root / "logs",
            )

        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(profile_supplement, "run_checked", self.profdata))
        patches.enter_context(mock.patch.object(profile_supplement, "speed_shaped_functions", return_value=()))
        with patches:
            with self.subTest(case="a failed extract and a refused removal"):
                failed = mock.patch.object(profile_supplement, "extract_compatible_profile", side_effect=PgsoError("no compatible functions"))
                with failed, denied("unlink", production_text), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual("no compatible functions", str(raised.exception))
                self.assertEqual([f"the temporary production text profile {production_text} could not be removed"], raised.exception.__notes__)
                self.assertFalse(benchmark_text.exists())
            production_text.unlink()
            with self.subTest(case="a text whose folder loses its search permission after the dump"):
                # llvm-profdata writes the production text, and then its
                # folder goes to 000. The text is left, and its note is kept.
                from scripts.pgso.tests.test_unreadable_paths import mode_holds

                folder = output_text.parent
                folder.chmod(0)
                holds = mode_holds(lambda: folder.joinpath("probe").write_text(""))
                folder.chmod(0o755)
                folder.joinpath("probe").unlink(missing_ok=True)
                if holds:
                    def locking_profdata(argv, **kwargs):
                        result = self.profdata(argv, **kwargs)
                        if str(production_text) in argv:
                            folder.chmod(0)
                        return result

                    try:
                        with mock.patch.object(profile_supplement, "run_checked", locking_profdata), self.assertRaises(PgsoError) as raised:
                            run()
                    finally:
                        folder.chmod(0o755)
                    self.assertEqual(f"could not read production text profile: {production_text}: Permission denied", str(raised.exception))
                    self.assertEqual([f"the temporary production text profile {production_text} could not be removed"], raised.exception.__notes__)
                    production_text.unlink()
            with self.subTest(case="a temporary that the failed step never made"):
                # In a folder that cannot be searched, the removal of a file
                # that was never made fails too, and no note says that the
                # file was left.
                failed = mock.patch.object(profile_supplement, "run_checked", side_effect=PgsoError("llvm-profdata failed: Permission denied"))
                real_unlink = pathlib.Path.unlink

                def refused(path, *args, **kwargs):
                    if path.parent == output_text.parent:
                        raise PermissionError(13, "Permission denied", str(path))
                    return real_unlink(path, *args, **kwargs)

                with failed, mock.patch.object(pathlib.Path, "unlink", refused), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual("llvm-profdata failed: Permission denied", str(raised.exception))
                self.assertIsNone(getattr(raised.exception, "__notes__", None))
                self.assertFalse(production_text.exists() or benchmark_text.exists())
            with self.subTest(case="a removal refused after a run that passed"):
                passed = mock.patch.object(profile_supplement, "extract_compatible_profile", return_value=mock.Mock(text="supplement"))
                with passed, denied("unlink", benchmark_text), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual(f"could not remove temporary benchmark text profile: {benchmark_text}: Permission denied", str(raised.exception))
                self.assertEqual("supplement", output_text.read_text(encoding="utf-8"))
                self.assertFalse(production_text.exists())

    def temporary_steps(self):
        """Each step that makes a temporary, as (name, run, temporary, the
        patches it needs): create_profile_supplement's first text dump,
        create_mapped_benchmark_profile's mapped profile and
        merge_profile_supplement's merged profile."""
        paths = {name: self.root / name for name in ("production.profdata", "benchmark.profdata", "benchmark.ll", "supplement.txt")}
        for path in paths.values():
            path.write_text("x", encoding="utf-8")
        output_text = self.root / "out" / "supplement.txt"
        profiles = self.root / "profiles"
        mapped_run, _, _ = self.mapped_run(profiles)

        def supplement():
            return profile_supplement.create_profile_supplement(
                self.toolchain,
                production_profile=paths["production.profdata"],
                benchmark_profile=paths["benchmark.profdata"],
                benchmark_ir=paths["benchmark.ll"],
                output_text=output_text,
                source_module="fx",
                destination_module="bench",
                allowed_prefixes=("core.",),
                log_dir=self.root / "logs",
            )

        def merge():
            profile_supplement.merge_profile_supplement(
                self.toolchain,
                production_profile=paths["production.profdata"],
                supplement_text=paths["supplement.txt"],
                log_path=self.root / "logs" / "merge.json",
            )

        fixed = mock.patch.object(profile_supplement.uuid, "uuid4", return_value=mock.Mock(hex="fixed"))
        return (
            ("create_profile_supplement", supplement, output_text.with_suffix(".production.txt"),
             (mock.patch.object(profile_supplement, "speed_shaped_functions", return_value=()),)),
            ("create_mapped_benchmark_profile", mapped_run, profiles / ".mapped.profdata.fixed.tmp",
             (fixed, mock.patch.object(profile_supplement, "map_production_profile", return_value=mock.Mock(text="mapped")))),
            ("merge_profile_supplement", merge, self.root / ".production.profdata.fixed.tmp", (fixed,)),
        )

    def test_a_started_temporary_that_a_failed_step_wrote_in_part_is_noted(self) -> None:
        # The started-and-still-visible branch of _note_temporaries_left. The
        # step starts its temporary, writes part of it and fails, and its
        # removal is refused.
        from scripts.pgso.tests.test_unreadable_paths import denied

        (self.root / "logs").mkdir(exist_ok=True)
        for name, run, temporary, needs in self.temporary_steps():

            def part_then_fail(argv, **kwargs):
                output = pathlib.Path(argv[argv.index("-o") + 1])
                if output == temporary:
                    output.parent.mkdir(parents=True, exist_ok=True)
                    output.write_text("part", encoding="utf-8")
                    raise PgsoError("llvm-profdata failed")
                return self.profdata(argv, **kwargs)

            with self.subTest(step=name), contextlib.ExitStack() as patches:
                for patch in needs:
                    patches.enter_context(patch)
                patches.enter_context(mock.patch.object(profile_supplement, "run_checked", part_then_fail))
                patches.enter_context(denied("unlink", temporary))
                with self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual("llvm-profdata failed", str(raised.exception))
                notes = raised.exception.__notes__
                self.assertEqual(1, len(notes), notes)
                self.assertRegex(notes[0], rf"^the temporary [a-z ]+ profile {re.escape(str(temporary))} could not be removed$")
                self.assertEqual("part", temporary.read_text(encoding="utf-8"))
            temporary.unlink()

    def test_a_temporary_that_a_failed_step_never_made_gets_no_note_in_each_step(self) -> None:
        # In a folder that cannot be searched, the removal of a file never
        # made fails too; that is no file left.
        (self.root / "logs").mkdir(exist_ok=True)
        real_unlink = pathlib.Path.unlink
        for name, run, temporary, needs in self.temporary_steps():

            def fail_before_writing(argv, **kwargs):
                if pathlib.Path(argv[argv.index("-o") + 1]) == temporary:
                    raise PgsoError("llvm-profdata failed: Permission denied")
                return self.profdata(argv, **kwargs)

            def refused(path, *args, **kwargs):
                if path == temporary:
                    raise PermissionError(13, "Permission denied", str(path))
                return real_unlink(path, *args, **kwargs)

            with self.subTest(step=name), contextlib.ExitStack() as patches:
                for patch in needs:
                    patches.enter_context(patch)
                patches.enter_context(mock.patch.object(profile_supplement, "run_checked", fail_before_writing))
                patches.enter_context(mock.patch.object(pathlib.Path, "unlink", refused))
                with self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual("llvm-profdata failed: Permission denied", str(raised.exception))
                self.assertIsNone(getattr(raised.exception, "__notes__", None))
                self.assertFalse(os.path.lexists(temporary))

    # A failed dump notes the first text profile it leaves, and a failed
    # move of the mapped profile or a text profile that cannot be read is
    # not a raw error.

    def supplement_runs(self):
        """Both functions that dump the two text profiles, each with its
        output text, and the patches that stand in for their parsers."""
        for name in ("production.profdata", "benchmark.profdata", "benchmark.ll"):
            (self.root / name).write_text("x", encoding="utf-8")
        supplement_text = self.root / "out" / "supplement.txt"
        mapped_text = self.root / "out" / "mapped.txt"
        runs = {
            "supplement": (
                supplement_text,
                lambda: profile_supplement.create_profile_supplement(
                    self.toolchain,
                    production_profile=self.root / "production.profdata",
                    benchmark_profile=self.root / "benchmark.profdata",
                    benchmark_ir=self.root / "benchmark.ll",
                    output_text=supplement_text,
                    source_module="fx",
                    destination_module="bench",
                    allowed_prefixes=("core.",),
                    log_dir=self.root / "logs",
                ),
            ),
            "mapped": (
                mapped_text,
                lambda: profile_supplement.create_mapped_benchmark_profile(
                    self.toolchain,
                    production_profile=self.root / "production.profdata",
                    benchmark_profile=self.root / "benchmark.profdata",
                    output_text=mapped_text,
                    output_profile=self.root / "profiles" / "mapped.profdata",
                    source_module="fx",
                    destination_module="bench",
                    log_dir=self.root / "logs",
                ),
            ),
        }
        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(profile_supplement, "speed_shaped_functions", return_value=()))
        patches.enter_context(mock.patch.object(profile_supplement, "extract_compatible_profile", return_value=mock.Mock(text="supplement")))
        patches.enter_context(mock.patch.object(profile_supplement, "map_production_profile", return_value=mock.Mock(text="mapped")))
        return runs, patches

    def test_a_failed_dump_removes_the_text_profile_before_it(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import denied

        runs, patches = self.supplement_runs()
        with patches:
            for function, (output_text, run) in runs.items():
                production_text = output_text.with_suffix(".production.txt")
                benchmark_text = output_text.with_suffix(".benchmark.txt")

                def failing_profdata(argv, **kwargs):
                    if str(benchmark_text) in argv:
                        raise PgsoError("llvm-profdata failed")
                    return self.profdata(argv, **kwargs)

                with mock.patch.object(profile_supplement, "run_checked", failing_profdata):
                    with self.subTest(function=function, case="a failed dump"):
                        with self.assertRaises(PgsoError) as raised:
                            run()
                        self.assertEqual("llvm-profdata failed", str(raised.exception))
                        self.assertFalse(hasattr(raised.exception, "__notes__"))
                        self.assertFalse(production_text.exists())
                    with self.subTest(function=function, case="a failed dump and a refused removal"):
                        with denied("unlink", production_text), self.assertRaises(PgsoError) as raised:
                            run()
                        self.assertEqual("llvm-profdata failed", str(raised.exception))
                        self.assertEqual([f"the temporary production text profile {production_text} could not be removed"], raised.exception.__notes__)
                production_text.unlink(missing_ok=True)

    def test_a_text_profile_that_cannot_be_read_is_named(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import denied, mode_holds

        probe = self.root / "probe"
        probe.write_text("x", encoding="utf-8")
        probe.chmod(0)
        holds = mode_holds(lambda: probe.read_text(encoding="utf-8"))
        runs, patches = self.supplement_runs()
        with patches:
            for function, (output_text, run) in runs.items():
                for kind in ("production", "benchmark"):
                    text = output_text.with_suffix(f".{kind}.txt")
                    message = f"could not read {kind} text profile: {text}: Permission denied"
                    with self.subTest(function=function, kind=kind, case="a refused read"):
                        with mock.patch.object(profile_supplement, "run_checked", self.profdata), denied("read_text", text):
                            with self.assertRaises(PgsoError) as raised:
                                run()
                        self.assertEqual(message, str(raised.exception))
                        self.assertFalse(text.exists())
                    if not holds:
                        continue

                    def locking_profdata(argv, **kwargs):
                        result = self.profdata(argv, **kwargs)
                        if str(text) in argv:
                            text.chmod(0)
                        return result

                    with self.subTest(function=function, kind=kind, case="a real mode 000 text profile"):
                        with mock.patch.object(profile_supplement, "run_checked", locking_profdata), self.assertRaises(PgsoError) as raised:
                            run()
                        self.assertEqual(message, str(raised.exception))
                        self.assertFalse(text.exists())

    def test_a_profile_that_cannot_be_moved_into_place_is_named(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        runs, patches = self.supplement_runs()
        mapped = self.root / "profiles" / "mapped.profdata"
        production = self.root / "production.profdata"
        merged_temporary = production.with_name(".production.profdata.fixed.tmp")
        mapped_temporary = mapped.with_name(".mapped.profdata.fixed.tmp")

        def merge():
            profile_supplement.merge_profile_supplement(
                self.toolchain,
                production_profile=production,
                supplement_text=self.root / "supplement.txt",
                log_path=self.root / "merge.json",
            )

        patches.enter_context(mock.patch.object(profile_supplement.uuid, "uuid4", return_value=mock.Mock(hex="fixed")))
        patches.enter_context(mock.patch.object(profile_supplement, "run_checked", self.profdata))
        with patches:
            mapped.mkdir(parents=True)
            (mapped / "kept").write_text("x", encoding="utf-8")
            with self.subTest(case="a mapped profile over a folder"):
                with self.assertRaises(PgsoError) as raised:
                    runs["mapped"][1]()
                self.assertEqual(f"could not write mapped benchmark profile: {mapped}: Is a directory", str(raised.exception))
                self.assertFalse(mapped_temporary.exists())
            production.unlink()
            production.mkdir()
            (production / "kept").write_text("x", encoding="utf-8")
            with self.subTest(case="a merged profile over a folder"):
                with self.assertRaises(PgsoError) as raised:
                    merge()
                self.assertEqual(f"could not write merged production profile: {production}: Is a directory", str(raised.exception))
                self.assertFalse(hasattr(raised.exception, "__notes__"))
                self.assertFalse(merged_temporary.exists())
            with self.subTest(case="a merged profile that is missing"):
                merged_temporary.unlink(missing_ok=True)
                self.unwritten.add(merged_temporary)
                with self.assertRaises(PgsoError) as raised:
                    merge()
                self.assertEqual(f"merged production profile is missing: {merged_temporary}", str(raised.exception))
            shutil.rmtree(production)
            production.write_text("x", encoding="utf-8")
            shutil.rmtree(mapped)
            probe = self.root / "probe"
            probe.mkdir()
            probe.chmod(0o555)
            holds = mode_holds(lambda: (probe / "file").write_text("x", encoding="utf-8"))
            probe.chmod(0o755)
            if holds:

                def locking_profdata(argv, **kwargs):
                    result = self.profdata(argv, **kwargs)
                    if str(mapped_temporary) in argv:
                        mapped.parent.chmod(0o555)
                    return result

                with self.subTest(case="a real output folder that cannot be written"):
                    try:
                        with mock.patch.object(profile_supplement, "run_checked", locking_profdata), self.assertRaises(PgsoError) as raised:
                            runs["mapped"][1]()
                    finally:
                        mapped.parent.chmod(0o755)
                    self.assertEqual(f"could not write mapped benchmark profile: {mapped}: Permission denied", str(raised.exception))
                    self.assertEqual([f"the temporary mapped benchmark profile {mapped_temporary} could not be removed"], raised.exception.__notes__)
                    self.assertTrue(mapped_temporary.exists())

    # An output folder or output text that cannot be made is named, not a raw OSError.

    def test_an_output_folder_that_cannot_be_made_is_named(self) -> None:
        runs, patches = self.supplement_runs()
        with patches, mock.patch.object(profile_supplement, "run_checked", self.profdata):
            for function, folder, what in (
                ("supplement", self.root / "out", "profile supplement folder"),
                ("mapped", self.root / "out", "mapped profile text folder"),
                ("mapped", self.root / "profiles", "mapped profile folder"),
                ("supplement", self.root / "logs", "profile supplement log folder"),
                ("mapped", self.root / "logs", "profile supplement log folder"),
            ):
                with self.subTest(function=function, folder=folder.name):
                    for path in (self.root / "out", self.root / "profiles", self.root / "logs"):
                        shutil.rmtree(path, ignore_errors=True)
                    folder.write_text("a file in the way", encoding="utf-8")
                    try:
                        with self.assertRaises(PgsoError) as raised:
                            runs[function][1]()
                        self.assertEqual(f"could not create {what}: {folder}: File exists", str(raised.exception))
                    finally:
                        folder.unlink()

    def test_an_output_text_that_cannot_be_written_is_named(self) -> None:
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        probe = self.root / "probe"
        probe.mkdir()
        probe.chmod(0o555)
        holds = mode_holds(lambda: (probe / "file").write_text("x", encoding="utf-8"))
        probe.chmod(0o755)
        runs, patches = self.supplement_runs()
        names = {"supplement": "profile supplement", "mapped": "mapped benchmark text profile"}
        with patches:
            for function, (output_text, run) in runs.items():
                texts = [output_text.with_suffix(f".{kind}.txt") for kind in ("production", "benchmark")]
                with self.subTest(function=function, case="a folder in its place"):
                    output_text.mkdir(parents=True)
                    try:
                        with mock.patch.object(profile_supplement, "run_checked", self.profdata), self.assertRaises(PgsoError) as raised:
                            run()
                        self.assertEqual(f"could not write {names[function]}: {output_text}: Is a directory", str(raised.exception))
                        self.assertFalse(any(text.exists() for text in texts))
                    finally:
                        output_text.rmdir()
                if not holds:
                    continue

                def locking_profdata(argv, **kwargs):
                    result = self.profdata(argv, **kwargs)
                    if str(texts[1]) in argv:
                        output_text.parent.chmod(0o555)
                    return result

                with self.subTest(function=function, case="a real folder that cannot be written"):
                    try:
                        with mock.patch.object(profile_supplement, "run_checked", locking_profdata), self.assertRaises(PgsoError) as raised:
                            run()
                    finally:
                        output_text.parent.chmod(0o755)
                    self.assertEqual(f"could not write {names[function]}: {output_text}: Permission denied", str(raised.exception))
                    self.assertEqual(
                        [f"the temporary {kind} text profile {text} could not be removed" for kind, text in zip(("production", "benchmark"), texts)],
                        raised.exception.__notes__,
                    )
                for text in texts:
                    text.unlink(missing_ok=True)

    def test_both_functions_dump_their_text_profiles_through_one_helper(self) -> None:
        # The two functions share one dump loop, and create_profile_supplement
        # stays under 60 lines.
        import ast
        import inspect

        tree = ast.parse(inspect.getsource(profile_supplement))
        functions = {node.name: node for node in tree.body if isinstance(node, ast.FunctionDef)}
        supplement = functions["create_profile_supplement"]
        self.assertLess(supplement.end_lineno - supplement.lineno + 1, 60)
        for name in ("create_profile_supplement", "create_mapped_benchmark_profile"):
            with self.subTest(function=name):
                calls = [node.func.id for node in ast.walk(functions[name]) if isinstance(node, ast.Call) and isinstance(node.func, ast.Name)]
                self.assertEqual(1, calls.count("_dump_profile_texts"))
                self.assertNotIn("_dump_profile_text", calls)


class RenumberedGenericMatchingTests(unittest.TestCase):
    def test_extract_compatible_profile_matches_renumbered_generic_and_rejects_mismatches(self) -> None:
        production = profile_text(
            ("fx;core.workspace.file_index.scoreAsciiMatchWith", 11, (100, 50)),
            ("fx;core.workspace.file_index.isSubsequence__func_7155", 22, (1, 1, 1)),
            ("fx;core.workspace.file_index.alignBest__func_7154", 33, (1, 1)),
            ("fx;core.workspace.file_index.shortCount__func_7153", 44, (1, 1, 1)),
            ("fx;core.workspace.file_index.ambig__func_100", 55, (1, 1)),
            ("fx;core.workspace.file_index.ambig__func_200", 55, (1, 1)),
            ("fx;core.workspace.file_index.swapped__func_1", 77, (1, 1)),
            ("fx;core.workspace.file_index.swapped__func_2", 66, (1, 1)),
            ("fx;core.workspace.file_index.nonGenericB", 88, (1, 1)),
        )
        benchmark = profile_text(
            ("file-index-bench;core.workspace.file_index.scoreAsciiMatchWith", 11, (5_000, 2_500)),
            ("file-index-bench;core.workspace.file_index.isSubsequence__func_765", 22, (9_000, 4_000, 1_000)),
            ("file-index-bench;core.workspace.file_index.alignBest__func_764", 999, (8_000, 3_000)),
            ("file-index-bench;core.workspace.file_index.shortCount__func_763", 44, (7_000, 2_000)),
            ("file-index-bench;core.workspace.file_index.ambig__func_1", 55, (6_000, 1_000)),
            ("file-index-bench;core.workspace.file_index.swapped__func_1", 66, (5_000, 1_000)),
            ("file-index-bench;core.workspace.file_index.swapped__func_2", 77, (4_000, 1_000)),
            ("file-index-bench;core.workspace.file_index.nonGenericA", 88, (3_000, 1_000)),
        )
        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="file-index-bench",
            destination_module="fx",
            allowed_prefixes=("core.workspace.file_index.",),
            speed_functions=(
                "core.workspace.file_index.scoreAsciiMatchWith",
                "core.workspace.file_index.isSubsequence__func_765",
                "core.workspace.file_index.alignBest__func_764",
                "core.workspace.file_index.shortCount__func_763",
                "core.workspace.file_index.ambig__func_1",
                "core.workspace.file_index.swapped__func_1",
                "core.workspace.file_index.swapped__func_2",
                "core.workspace.file_index.nonGenericA",
            ),
        )
        self.assertEqual(
            (
                "fx;core.workspace.file_index.scoreAsciiMatchWith",
                "fx;core.workspace.file_index.isSubsequence__func_7155",
                "fx;core.workspace.file_index.swapped__func_2",
                "fx;core.workspace.file_index.swapped__func_1",
            ),
            supplement.function_names,
        )
        self.assertEqual(
            (
                "file-index-bench;core.workspace.file_index.scoreAsciiMatchWith",
                "file-index-bench;core.workspace.file_index.isSubsequence__func_765",
                "file-index-bench;core.workspace.file_index.swapped__func_1",
                "file-index-bench;core.workspace.file_index.swapped__func_2",
            ),
            supplement.source_function_names,
        )
        self.assertNotIn("alignBest", supplement.text)
        self.assertNotIn("shortCount", supplement.text)
        self.assertNotIn("ambig", supplement.text)
        self.assertNotIn("nonGeneric", supplement.text)

    def test_map_production_profile_matches_renumbered_generic_and_preserves_totals(self) -> None:
        production = profile_text(
            ("fx;core.workspace.file_index.scoreAsciiMatchWith", 11, (500, 200)),
            ("fx;core.workspace.file_index.isSubsequence__func_7155", 22, (900, 400, 100)),
            ("fx;mem.eql__func_6", 33, (800, 300)),
            ("fx;core.workspace.file_index.alignBest__func_7154", 44, (700, 200)),
            ("fx;core.workspace.file_index.swapped__func_1", 77, (600, 100)),
            ("fx;core.workspace.file_index.swapped__func_2", 66, (500, 50)),
            ("fx;core.workspace.file_index.ambig__func_10", 55, (400, 40)),
        )
        benchmark = profile_text(
            ("file-index-bench;core.workspace.file_index.scoreAsciiMatchWith", 11, (1, 1)),
            ("file-index-bench;core.workspace.file_index.isSubsequence__func_765", 22, (1, 1, 1)),
            ("file-index-bench;mem.eql__func_119", 33, (1, 1)),
            ("file-index-bench;core.workspace.file_index.alignBest__func_764", 999, (1, 1)),
            ("file-index-bench;core.workspace.file_index.swapped__func_1", 66, (1, 1)),
            ("file-index-bench;core.workspace.file_index.swapped__func_2", 77, (1, 1)),
            ("file-index-bench;core.workspace.file_index.ambig__func_1", 55, (1, 1)),
            ("file-index-bench;core.workspace.file_index.ambig__func_2", 55, (1, 1)),
        )
        mapped = map_production_profile(
            production,
            benchmark,
            source_module="fx",
            destination_module="file-index-bench",
            allowed_fallback_prefixes=("core.workspace.file_index.",),
        )
        self.assertEqual(
            (
                "core.workspace.file_index.scoreAsciiMatchWith",
                "core.workspace.file_index.isSubsequence__func_765",
                "core.workspace.file_index.swapped__func_2",
                "core.workspace.file_index.swapped__func_1",
            ),
            mapped.compatible_function_names,
        )
        self.assertEqual(5_790, mapped.total_counter_value)
        self.assertIn("file-index-bench;core.workspace.file_index.isSubsequence__func_765\n", mapped.text)
        # Stdlib generic outside allowed_fallback_prefixes must NOT be fallback-matched.
        self.assertNotIn("file-index-bench;mem.eql__func_119\n", mapped.text)
        self.assertIn("file-index-bench;__fx_profile_summary.2.33\n", mapped.text)
        self.assertIn("file-index-bench;__fx_profile_summary.3.44\n", mapped.text)
        self.assertIn("file-index-bench;__fx_profile_summary.6.55\n", mapped.text)
        # Parsed text must have no duplicate names.
        parsed = profile_supplement._parse_profile(mapped.text)
        self.assertEqual(7, len(parsed))

    def test_map_production_profile_disables_generic_fallback_without_allowed_prefixes(self) -> None:
        production = profile_text(
            ("fx;core.workspace.file_index.scoreAsciiMatchWith", 11, (500, 200)),
            ("fx;core.workspace.file_index.isSubsequence__func_7155", 22, (900, 400, 100)),
            ("fx;Io.Writer.printValue__func_13699", 844982800017510662, (50, 10, 10, 10, 10)),
        )
        benchmark = profile_text(
            ("file-index-bench;core.workspace.file_index.scoreAsciiMatchWith", 11, (1, 1)),
            ("file-index-bench;core.workspace.file_index.isSubsequence__func_765", 22, (1, 1, 1)),
            ("file-index-bench;Io.Writer.printValue__func_728", 844982800017510662, (1, 1, 1, 1, 1)),
        )
        mapped = map_production_profile(
            production,
            benchmark,
            source_module="fx",
            destination_module="file-index-bench",
        )
        self.assertEqual(
            ("core.workspace.file_index.scoreAsciiMatchWith",),
            mapped.compatible_function_names,
        )
        self.assertNotIn("file-index-bench;Io.Writer.printValue__func_728\n", mapped.text)
        self.assertNotIn("file-index-bench;core.workspace.file_index.isSubsequence__func_765\n", mapped.text)

    def test_normalized_ir_signature_rejects_real_collision_shapes_and_accepts_same_instantiation(self) -> None:
        # Four real collision shapes observed on fx vs file-index-bench IR,
        # plus two genuine same-instantiation matches (including renumbered
        # __struct_<N> and differing panic handlers).
        production = profile_text(
            ("fx;Io.Writer.printValue__func_13699", 844982800017510662, (100, 10, 10, 10, 10)),
            ("fx;fmt.parseIntWithGenericCharacter__func_385", 764657763440208608, (200,) * 17),
            ("fx;mem.reverse__func_7465", 236859847272336150, (300,) * 20),
            ("fx;mem.eql__func_256", 238984481941143025, (400, 10, 10)),
            ("fx;core.workspace.file_index.alignBest__func_7180", 9001, (500, 50)),
            ("fx;core.workspace.file_index.isSubsequence__func_7193", 9002, (600, 60)),
        )
        benchmark = profile_text(
            ("file-index-bench;Io.Writer.printValue__func_728", 844982800017510662, (1, 1, 1, 1, 1)),
            ("file-index-bench;fmt.parseIntWithGenericCharacter__func_351", 764657763440208608, (1,) * 17),
            ("file-index-bench;mem.reverse__func_820", 236859847272336150, (1,) * 20),
            ("file-index-bench;mem.eql__func_984", 238984481941143025, (1, 1, 1)),
            ("file-index-bench;core.workspace.file_index.alignBest__func_747", 9001, (1, 1)),
            ("file-index-bench;core.workspace.file_index.isSubsequence__func_765", 9002, (1, 1)),
        )
        production_ir = """
define private fastcc i16 @Io.Writer.printValue__func_13699(ptr nonnull align 8 %0, ptr noundef nonnull readonly align 8 %1, ptr noundef nonnull readonly align 8 %2, i64 %3) unnamed_addr #0 {
  %4 = alloca %core.auth.credentials.FxLoginRefreshMode, align 8
  ret i16 0
}
define private fastcc void @fmt.parseIntWithGenericCharacter__func_385(ptr noalias writeonly sret({ i16, i16 }) align 2 %0, ptr nonnull readonly align 1 %1, i64 %2) unnamed_addr #0 {
  ret void
}
define private fastcc void @mem.reverse__func_7465(ptr nonnull align 8 %0, i64 %1) unnamed_addr #0 {
  %2 = alloca [8 x i8], align 8
  %3 = load { i64, ptr, { ptr, i64 } }, ptr %0, align 8
  ret void
}
define private fastcc i1 @mem.eql__func_256(ptr nonnull readonly %0, i64 %1, ptr nonnull readonly %2, i64 %3) unnamed_addr #0 {
  ret i1 true
}
define private fastcc void @core.workspace.file_index.alignBest__func_7180(ptr dead_on_unwind noalias writeonly sret({ %core.workspace.file_index.Alignment, i8 }) align 8 %0, ptr nonnull readonly align 4 %1, i64 %2) unnamed_addr #0 {
  %3 = alloca %core.workspace.file_index.consecutiveBonus__struct_7182, align 4
  call fastcc void @"core.app.crash_panic.SimplePanic((function 'handle')).outOfBounds"()
  ret void
}
define private fastcc i1 @core.workspace.file_index.isSubsequence__func_7193(ptr nonnull readonly align 1 %0, i64 %1, ptr nonnull readonly align 1 %2, i64 %3) unnamed_addr #0 {
  ret i1 true
}
"""
        benchmark_ir = """
define internal fastcc i16 @Io.Writer.printValue__func_728(ptr nonnull align 8 %0, ptr noundef nonnull readonly align 8 %1, i2 %2, i64 %3) unnamed_addr #0 {
  %4 = alloca i8, align 1
  ret i16 0
}
define internal fastcc void @fmt.parseIntWithGenericCharacter__func_351(ptr noalias writeonly sret({ i32, i16, [2 x i8] }) align 4 %0, ptr nonnull readonly align 1 %1, i64 %2) unnamed_addr #0 {
  ret void
}
define internal fastcc void @mem.reverse__func_820(ptr nonnull align 8 %0, i64 %1) unnamed_addr #0 {
  %2 = alloca [8 x i8], align 8
  %3 = load { i64, { ptr, i64 } }, ptr %0, align 8
  ret void
}
define internal fastcc i1 @mem.eql__func_984(ptr nonnull readonly align 4 %0, i64 %1, ptr nonnull readonly align 4 %2, i64 %3) unnamed_addr #0 {
  ret i1 true
}
define internal fastcc void @core.workspace.file_index.alignBest__func_747(ptr dead_on_unwind noalias writeonly sret({ %core.workspace.file_index.Alignment, i8 }) align 8 %0, ptr nonnull readonly align 4 %1, i64 %2) unnamed_addr #0 {
  %3 = alloca %core.workspace.file_index.consecutiveBonus__struct_750, align 4
  call fastcc void @"debug.FullPanic((function 'defaultPanic')).outOfBounds"()
  ret void
}
define internal fastcc i1 @core.workspace.file_index.isSubsequence__func_765(ptr nonnull readonly align 1 %0, i64 %1, ptr nonnull readonly align 1 %2, i64 %3) unnamed_addr #0 {
  ret i1 true
}
"""
        # Even if all prefixes are allowed, normalized IR signatures must reject
        # all 4 cross-instantiation collisions and accept only the 2 genuine matches.
        all_prefixes = ("Io.Writer.", "fmt.", "mem.", "core.workspace.file_index.")
        mapped = map_production_profile(
            production,
            benchmark,
            source_module="fx",
            destination_module="file-index-bench",
            allowed_fallback_prefixes=all_prefixes,
            source_ir_text=production_ir,
            destination_ir_text=benchmark_ir,
        )
        self.assertEqual(
            (
                "core.workspace.file_index.alignBest__func_747",
                "core.workspace.file_index.isSubsequence__func_765",
            ),
            mapped.compatible_function_names,
        )
        # Same check in the reverse direction (extract_compatible_profile).
        supplement = extract_compatible_profile(
            production,
            benchmark,
            source_module="file-index-bench",
            destination_module="fx",
            allowed_prefixes=all_prefixes,
            speed_functions=(
                "Io.Writer.printValue__func_728",
                "fmt.parseIntWithGenericCharacter__func_351",
                "mem.reverse__func_820",
                "mem.eql__func_984",
                "core.workspace.file_index.alignBest__func_747",
                "core.workspace.file_index.isSubsequence__func_765",
            ),
            source_ir_text=benchmark_ir,
            destination_ir_text=production_ir,
        )
        self.assertEqual(
            (
                "fx;core.workspace.file_index.alignBest__func_7180",
                "fx;core.workspace.file_index.isSubsequence__func_7193",
            ),
            supplement.function_names,
        )
        self.assertEqual(
            (
                "file-index-bench;core.workspace.file_index.alignBest__func_747",
                "file-index-bench;core.workspace.file_index.isSubsequence__func_765",
            ),
            supplement.source_function_names,
        )

    def test_align_one_matches_omitted_align_while_preserving_higher_alignments(self) -> None:
        from scripts.pgso.profile_supplement import extract_normalized_ir_signatures

        bench_ir = """
define internal fastcc i1 @core.workspace.file_index.isSubsequence__func_839(ptr nonnull readonly align 1 %0, i64 %1, ptr nonnull readonly align 1 %2, i64 %3) unnamed_addr #0 {
  %4 = load i8, ptr %0, align 1
  ret i1 true
}
define internal fastcc i1 @mem.eql__func_132(ptr nonnull readonly align 4 %0, i64 %1, ptr nonnull readonly align 4 %2, i64 %3) unnamed_addr #0 {
  ret i1 true
}
define internal fastcc void @simd.wide__func_1(ptr nonnull readonly align 16 %0) unnamed_addr #0 {
  ret void
}
"""
        fx_ir = """
define internal fastcc i1 @core.workspace.file_index.isSubsequence__func_7193(ptr nonnull readonly %0, i64 %1, ptr nonnull readonly %2, i64 %3) unnamed_addr #0 {
  %4 = load i8, ptr %0
  ret i1 true
}
define internal fastcc i1 @mem.eql__func_25(ptr nonnull readonly %0, i64 %1, ptr nonnull readonly %2, i64 %3) unnamed_addr #0 {
  ret i1 true
}
define internal fastcc void @simd.wide__func_2(ptr nonnull readonly align 1 %0) unnamed_addr #0 {
  ret void
}
"""
        b_sigs = extract_normalized_ir_signatures(
            bench_ir,
            (
                "core.workspace.file_index.isSubsequence__func_839",
                "mem.eql__func_132",
                "simd.wide__func_1",
            ),
        )
        f_sigs = extract_normalized_ir_signatures(
            fx_ir,
            (
                "core.workspace.file_index.isSubsequence__func_7193",
                "mem.eql__func_25",
                "simd.wide__func_2",
            ),
        )
        # align 1 on ptr / load is default alignment and matches omitted align.
        self.assertEqual(
            b_sigs["core.workspace.file_index.isSubsequence__func_839"],
            f_sigs["core.workspace.file_index.isSubsequence__func_7193"],
        )
        self.assertNotIn(" ,", f_sigs["core.workspace.file_index.isSubsequence__func_7193"])
        # align 4 vs omitted and align 16 vs align 1 must remain distinct.
        self.assertNotEqual(b_sigs["mem.eql__func_132"], f_sigs["mem.eql__func_25"])
        self.assertNotEqual(b_sigs["simd.wide__func_1"], f_sigs["simd.wide__func_2"])

    def test_quoted_function_name_with_parentheses_parses_real_parameter_list(self) -> None:
        from scripts.pgso.profile_supplement import extract_normalized_ir_signatures

        name = "array_hash_map.Custom([]const u8,void,array_hash_map.StringContext,true).getOrPutAssumeCapacityAdapted__func_459"
        ir_a = f"""
define internal fastcc i1 @"{name}"(ptr align 8 %0, i64 %1) unnamed_addr #0 {{
  ret i1 true
}}
"""
        ir_b = f"""
define internal fastcc i1 @"{name}"(ptr align 8 %0, ptr %1, i32 %2) unnamed_addr #0 {{
  ret i1 true
}}
"""
        sig_a = extract_normalized_ir_signatures(ir_a, (name,))[name]
        sig_b = extract_normalized_ir_signatures(ir_b, (name,))[name]
        self.assertNotEqual(sig_a, sig_b)
        self.assertIn("i64", sig_a)
        self.assertIn("i32", sig_b)

    def test_alloca_struct_type_with_commas_preserves_fields_and_alignment(self) -> None:
        from scripts.pgso.profile_supplement import extract_normalized_ir_signatures

        ir = """
define internal fastcc void @core.workspace.file_index.alignBest__func_1(ptr %0) unnamed_addr #0 {
  %1 = alloca { %core.workspace.file_index.Alignment, i8, [3 x i8] }, align 4
  %2 = alloca { ptr, i64 }, align 8
  ret void
}
define internal fastcc void @core.workspace.file_index.alignBest__func_2(ptr %0) unnamed_addr #0 {
  %1 = alloca { %core.workspace.file_index.Alignment, i64 }, align 4
  %2 = alloca { ptr, i64 }, align 4
  ret void
}
"""
        sigs = extract_normalized_ir_signatures(
            ir,
            (
                "core.workspace.file_index.alignBest__func_1",
                "core.workspace.file_index.alignBest__func_2",
            ),
        )
        sig1 = sigs["core.workspace.file_index.alignBest__func_1"]
        sig2 = sigs["core.workspace.file_index.alignBest__func_2"]
        self.assertNotEqual(sig1, sig2)
        self.assertIn("{ %core.workspace.file_index.Alignment, i8, [3 x i8] }:align 4", sig1)
        self.assertIn("{ ptr, i64 }:align 8", sig1)
        self.assertIn("{ %core.workspace.file_index.Alignment, i64 }:align 4", sig2)
        self.assertIn("{ ptr, i64 }:align 4", sig2)

    def test_one_sided_or_missing_bitcode_fails_closed_with_pgso_error(self) -> None:
        from scripts.pgso.profile_supplement import _bitcode_signature_pair

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            present = root / "fx.bc"
            present.write_bytes(b"BC\xc0\xde")
            missing = root / "missing.bc"
            log_dir = root / "logs"
            profile = profile_text(("fx;core.workspace.file_index.alignBest__func_7180", 777, (5, 3)))
            with self.assertRaisesRegex(PgsoError, "both source and destination bitcode"):
                _bitcode_signature_pair(
                    object(),
                    source_text=profile,
                    destination_text=profile,
                    source_module="fx",
                    destination_module="fx",
                    allowed_prefixes=("core.workspace.file_index.",),
                    allowed_source_functions=None,
                    source_bitcode=present,
                    destination_bitcode=None,
                    log_dir=log_dir,
                )
            with self.assertRaisesRegex(PgsoError, "both source and destination bitcode"):
                _bitcode_signature_pair(
                    object(),
                    source_text=profile,
                    destination_text=profile,
                    source_module="fx",
                    destination_module="fx",
                    allowed_prefixes=("core.workspace.file_index.",),
                    allowed_source_functions=None,
                    source_bitcode=None,
                    destination_bitcode=present,
                    log_dir=log_dir,
                )
            with self.assertRaisesRegex(PgsoError, "missing or empty"):
                _bitcode_signature_pair(
                    object(),
                    source_text=profile,
                    destination_text=profile,
                    source_module="fx",
                    destination_module="fx",
                    allowed_prefixes=("core.workspace.file_index.",),
                    allowed_source_functions=None,
                    source_bitcode=present,
                    destination_bitcode=missing,
                    log_dir=log_dir,
                )

    def test_main_cli_reports_errors_via_display_and_returns_nonzero(self) -> None:
        import io
        from unittest import mock
        from scripts.pgso.profile_supplement import main as ps_main

        with tempfile.TemporaryDirectory() as tmp:
            missing_names = pathlib.Path(tmp) / "missing\x1b[31m.txt"
            err_buf = io.StringIO()
            with mock.patch("sys.stderr", err_buf):
                rc = ps_main(
                    [
                        "--libllvm",
                        "/nonexistent/libLLVM.so",
                        "--bitcode",
                        "/nonexistent/fx.bc",
                        "--names-file",
                        str(missing_names),
                    ]
                )
            self.assertEqual(1, rc)
            self.assertIn("profile_supplement:", err_buf.getvalue())
            self.assertNotIn("\x1b", err_buf.getvalue())

    def test_verified_renames_maps_only_preverified_pairs_with_matching_hash(self) -> None:
        production = profile_text(
            ("fx;core.workspace.file_index.alignBest__func_7180", 777, (50, 25)),
            ("fx;mem.eql__func_25", 888, (50, 25)),
        )
        benchmark = profile_text(
            ("file-index-bench;core.workspace.file_index.alignBest__func_747", 777, (10, 5)),
            ("file-index-bench;mem.eql__func_132", 888, (10, 5)),
        )
        mapped = map_production_profile(
            production,
            benchmark,
            source_module="fx",
            destination_module="file-index-bench",
            allowed_fallback_prefixes=("core.workspace.file_index.",),
            allowed_fallback_functions=("core.workspace.file_index.alignBest__func_7180",),
            verified_renames={
                "core.workspace.file_index.alignBest__func_7180": "core.workspace.file_index.alignBest__func_747",
                "mem.eql__func_25": "mem.eql__func_132",
            },
        )
        self.assertEqual(
            ("core.workspace.file_index.alignBest__func_747",),
            mapped.compatible_function_names,
        )

    def test_load_and_store_capture_alignment_distinguishing_align_2_vs_align_8(self) -> None:
        from scripts.pgso.profile_supplement import extract_normalized_ir_signatures

        ir = """
define internal fastcc void @mem.copy__func_1(ptr %0) unnamed_addr #0 {
  %1 = load i8, ptr %0, align 2
  store i8 %1, ptr %0, align 2
  %2 = load { ptr, i64 }, ptr %0, align 4
  store { ptr, i64 } %2, ptr %0, align 4
  ret void
}
define internal fastcc void @mem.copy__func_2(ptr %0) unnamed_addr #0 {
  %1 = load i8, ptr %0, align 8
  store i8 %1, ptr %0, align 8
  %2 = load { ptr, i64 }, ptr %0, align 8
  store { ptr, i64 } %2, ptr %0, align 8
  ret void
}
define internal fastcc void @mem.copy__func_3(ptr %0) unnamed_addr #0 {
  %1 = load i8, ptr %0, align 1
  store i8 %1, ptr %0, align 1
  ret void
}
define internal fastcc void @mem.copy__func_4(ptr %0) unnamed_addr #0 {
  %1 = load i8, ptr %0
  store i8 %1, ptr %0
  ret void
}
"""
        sigs = extract_normalized_ir_signatures(
            ir,
            ("mem.copy__func_1", "mem.copy__func_2", "mem.copy__func_3", "mem.copy__func_4"),
        )
        self.assertNotEqual(sigs["mem.copy__func_1"], sigs["mem.copy__func_2"])
        self.assertIn("load:i8:align 2", sigs["mem.copy__func_1"])
        self.assertIn("store:i8:align 2", sigs["mem.copy__func_1"])
        self.assertIn("load:{ ptr, i64 }:align 4", sigs["mem.copy__func_1"])
        self.assertIn("store:{ ptr, i64 }:align 4", sigs["mem.copy__func_1"])
        self.assertIn("load:i8:align 8", sigs["mem.copy__func_2"])
        self.assertIn("store:i8:align 8", sigs["mem.copy__func_2"])
        self.assertIn("load:{ ptr, i64 }:align 8", sigs["mem.copy__func_2"])
        self.assertIn("store:{ ptr, i64 }:align 8", sigs["mem.copy__func_2"])
        # Default align 1 on load/store still matches omitted align.
        self.assertEqual(sigs["mem.copy__func_3"], sigs["mem.copy__func_4"])

    def test_verified_renames_rejects_duplicate_targets_exact_collisions_and_non_generic_or_cross_base(self) -> None:
        # 1. Duplicate destination target across two production records.
        prod_dup = profile_text(
            ("fx;core.workspace.file_index.alignBest__func_1", 777, (50, 25)),
            ("fx;core.workspace.file_index.alignBest__func_2", 777, (40, 20)),
        )
        bench_dup = profile_text(
            ("file-index-bench;core.workspace.file_index.alignBest__func_9", 777, (10, 5)),
        )
        with self.assertRaisesRegex(PgsoError, "verified rename collides"):
            map_production_profile(
                prod_dup,
                bench_dup,
                source_module="fx",
                destination_module="file-index-bench",
                allowed_fallback_prefixes=("core.workspace.file_index.",),
                verified_renames={
                    "core.workspace.file_index.alignBest__func_1": "core.workspace.file_index.alignBest__func_9",
                    "core.workspace.file_index.alignBest__func_2": "core.workspace.file_index.alignBest__func_9",
                },
            )

        # 2. Collision with an exact-matched function (even when exact match appears later).
        prod_exact = profile_text(
            ("fx;core.workspace.file_index.alignBest__func_1", 777, (50, 25)),
            ("fx;core.workspace.file_index.alignBest__func_9", 777, (40, 20)),
        )
        with self.assertRaisesRegex(PgsoError, "verified rename collides"):
            map_production_profile(
                prod_exact,
                bench_dup,
                source_module="fx",
                destination_module="file-index-bench",
                allowed_fallback_prefixes=("core.workspace.file_index.",),
                verified_renames={
                    "core.workspace.file_index.alignBest__func_1": "core.workspace.file_index.alignBest__func_9",
                },
            )

        # 3. Non-generic rename must be rejected.
        prod_nongeneric = profile_text(
            ("fx;core.workspace.file_index.lowerPathAt", 777, (50, 25)),
        )
        bench_nongeneric = profile_text(
            ("file-index-bench;core.workspace.file_index.pathAt", 777, (10, 5)),
        )
        with self.assertRaisesRegex(PgsoError, "invalid verified rename"):
            map_production_profile(
                prod_nongeneric,
                bench_nongeneric,
                source_module="fx",
                destination_module="file-index-bench",
                allowed_fallback_prefixes=("core.workspace.file_index.",),
                verified_renames={
                    "core.workspace.file_index.lowerPathAt": "core.workspace.file_index.pathAt",
                },
            )

        # 4. Cross-base generic rename must be rejected.
        prod_cross = profile_text(
            ("fx;core.workspace.file_index.alignBest__func_1", 777, (50, 25)),
        )
        bench_cross = profile_text(
            ("file-index-bench;core.workspace.file_index.exactFit__func_2", 777, (10, 5)),
        )
        with self.assertRaisesRegex(PgsoError, "invalid verified rename"):
            map_production_profile(
                prod_cross,
                bench_cross,
                source_module="fx",
                destination_module="file-index-bench",
                allowed_fallback_prefixes=("core.workspace.file_index.",),
                verified_renames={
                    "core.workspace.file_index.alignBest__func_1": "core.workspace.file_index.exactFit__func_2",
                },
            )

    def test_create_helpers_parse_each_profile_text_only_once(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prod_prof = root / "prod.profdata"
            bench_prof = root / "bench.profdata"
            prod_bc = root / "fx.bc"
            bench_bc = root / "bench.bc"
            bench_ir = root / "bench.ll"
            prod_prof.write_bytes(b"prod")
            bench_prof.write_bytes(b"bench")
            prod_bc.write_bytes(b"BC\xc0\xde")
            bench_bc.write_bytes(b"BC\xc0\xde")
            bench_ir.write_text(
                "define internal void @core.workspace.file_index.hot() #0 {\n  ret void\n}\nattributes #0 = { nounwind }\n",
                encoding="utf-8",
            )
            prod_txt = profile_text(("fx;core.workspace.file_index.hot", 101, (5, 0)))
            bench_txt = profile_text(("file-index-bench;core.workspace.file_index.hot", 101, (500, 10)))

            def fake_dump(_tc, *, production_text, benchmark_text, **_kw):
                production_text.write_text(prod_txt, encoding="utf-8")
                benchmark_text.write_text(bench_txt, encoding="utf-8")

            def fake_run_checked(argv, **_kw):
                out_idx = argv.index("-o") + 1
                pathlib.Path(argv[out_idx]).write_bytes(b"merged")
                return mock.Mock(stdout="")

            tc = mock.Mock(llvm_profdata=root / "llvm-profdata")
            real_parse = profile_supplement._parse_profile
            with (
                mock.patch.object(profile_supplement, "_dump_profile_texts", side_effect=fake_dump),
                mock.patch.object(profile_supplement, "run_checked", side_effect=fake_run_checked),
                mock.patch.object(profile_supplement, "_parse_profile", wraps=real_parse) as parse_spy,
            ):
                profile_supplement.create_profile_supplement(
                    tc,
                    production_profile=prod_prof,
                    benchmark_profile=bench_prof,
                    benchmark_ir=bench_ir,
                    output_text=root / "supp.proftext",
                    source_module="file-index-bench",
                    destination_module="fx",
                    allowed_prefixes=("core.workspace.file_index.",),
                    log_dir=root / "logs-supp",
                    production_bitcode=prod_bc,
                    benchmark_bitcode=bench_bc,
                )
                self.assertEqual(2, parse_spy.call_count)
                parse_spy.reset_mock()
                profile_supplement.create_mapped_benchmark_profile(
                    tc,
                    production_profile=prod_prof,
                    benchmark_profile=bench_prof,
                    output_text=root / "mapped.proftext",
                    output_profile=root / "mapped.profdata",
                    source_module="fx",
                    destination_module="file-index-bench",
                    log_dir=root / "logs-map",
                    allowed_fallback_prefixes=("core.workspace.file_index.",),
                    production_bitcode=prod_bc,
                    benchmark_bitcode=bench_bc,
                )
                self.assertEqual(2, parse_spy.call_count)
