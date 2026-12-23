"""Tests for scripts/ci_unit_bundle.py and the cross-compiled macOS unit test bundle."""

from __future__ import annotations

import json
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest

from scripts import ci_unit_bundle, zig_text

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD_ZIG = REPO_ROOT / "build.zig"
PR_YML = REPO_ROOT / ".github" / "workflows" / "pr.yml"


def make_fake_runner(path: pathlib.Path, *, all_tests: list[str], extra_exit: int = 0, report_matched: int | None = None) -> None:
    """Create an executable script mimicking ci_test_runner.zig."""
    script = textwrap.dedent(
        f"""\
        #!{sys.executable}
        import os, sys

        ALL_TESTS = {all_tests!r}
        EXTRA_EXIT = {extra_exit!r}
        REPORT_MATCHED = {report_matched!r}

        args = sys.argv[1:]
        list_only = False
        filter_file = None
        inline_filters = []
        allow_tmux = False
        skip_unnamed = False
        i = 0
        while i < len(args):
            a = args[i]
            if a == "--list-tests":
                list_only = True
            elif a == "--allow-tmux":
                allow_tmux = True
            elif a == "--skip-unnamed":
                skip_unnamed = True
            elif a == "--filter-file":
                i += 1
                filter_file = args[i]
            elif a.startswith("--filter-file="):
                filter_file = a.split("=", 1)[1]
            elif a == "--test-filter":
                i += 1
                inline_filters.append(args[i])
            elif a.startswith("--test-filter="):
                inline_filters.append(a.split("=", 1)[1])
            elif a in ("--test-timeout", "--results-file", "--seed"):
                i += 1
            elif a.startswith(("--test-timeout=", "--results-file=", "--seed=")):
                pass
            else:
                sys.stderr.write(f"unknown arg: {{a}}\\n")
                sys.exit(2)
            i += 1

        if not allow_tmux and not list_only:
            if "TMUX" in os.environ or "TMUX_PANE" in os.environ or os.environ.get("TMUX_TMPDIR") != ".zig-cache":
                sys.stderr.write("ci_test_runner: unsafe tmux env\\n")
                sys.exit(2)

        filters = list(inline_filters)
        if filter_file is not None:
            with open(filter_file, encoding="utf-8") as fh:
                filters.extend(line.strip() for line in fh if line.strip())

        candidates = [t for t in ALL_TESTS if not (skip_unnamed and ".test_" in t)]
        if filters:
            matched = [t for t in candidates if any(f in t for f in filters)]
        else:
            matched = list(candidates)

        if list_only:
            if filters and not matched:
                sys.exit(2)
            for t in matched:
                print(t)
            sys.exit(EXTRA_EXIT)

        shown = len(matched) if REPORT_MATCHED is None else REPORT_MATCHED
        sys.stderr.write(f"ci_test_runner: matched={{shown}} passed={{shown}} skipped=0 failed=0 leaks=0 log_errors=0\\n")
        sys.exit(EXTRA_EXIT)
        """
    )
    path.write_text(script, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class VerifyShardsTests(unittest.TestCase):
    def test_valid_disjoint_partition_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = root / "fx-test"
            all_tests = ["a.test.one", "a.test.two", "b.test.three", "c.test.four"]
            make_fake_runner(runner, all_tests=all_tests)
            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("b.test.\nc.test.\n", encoding="utf-8")
            proof = ci_unit_bundle.verify_shards(runner, [f0, f1], expected_named_count=4)
            self.assertEqual(len(proof.all_tests), 4)
            self.assertEqual(proof.shard_sets[0], {"a.test.one", "a.test.two"})
            self.assertEqual(proof.shard_sets[1], {"b.test.three", "c.test.four"})

    def test_overlapping_shards_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = root / "fx-test"
            make_fake_runner(runner, all_tests=["a.test.one", "a.test.two", "b.test.three"])
            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("a.test.two\nb.test.\n", encoding="utf-8")
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "overlap"):
                ci_unit_bundle.verify_shards(runner, [f0, f1], expected_named_count=3)

    def test_dropped_test_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = root / "fx-test"
            make_fake_runner(runner, all_tests=["a.test.one", "b.test.two", "c.test.three"])
            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("b.test.\n", encoding="utf-8")
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "missing"):
                ci_unit_bundle.verify_shards(runner, [f0, f1], expected_named_count=3)

    def test_below_expected_named_count_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = root / "fx-test"
            make_fake_runner(runner, all_tests=["a.test.one", "b.test.two"])
            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("b.test.\n", encoding="utf-8")
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "named tests"):
                ci_unit_bundle.verify_shards(runner, [f0, f1], expected_named_count=5)

    def test_duplicate_test_name_in_binary_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = root / "fx-test"
            make_fake_runner(runner, all_tests=["a.test.dup", "a.test.dup", "b.test.two"])
            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("b.test.\n", encoding="utf-8")
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "duplicate"):
                ci_unit_bundle.verify_shards(runner, [f0, f1], expected_named_count=2)

    def test_nonzero_list_exit_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = root / "fx-test"
            make_fake_runner(runner, all_tests=["a.test.one"], extra_exit=1)
            f0 = root / "s0.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "list-tests"):
                ci_unit_bundle.verify_shards(runner, [f0], expected_named_count=1)


class SummaryAndRunShardTests(unittest.TestCase):
    def test_parse_summary_accepts_clean_output_and_rejects_failures(self) -> None:
        s = ci_unit_bundle.parse_summary("noise\nci_test_runner: matched=12 passed=10 skipped=2 failed=0 leaks=0 log_errors=0\n")
        self.assertEqual((s.matched, s.passed, s.skipped, s.failed, s.leaks, s.log_errors), (12, 10, 2, 0, 0, 0))
        with self.assertRaises(ci_unit_bundle.BundleError):
            ci_unit_bundle.parse_summary("no summary line here\n")

    def test_run_shard_enforces_tmux_env_and_runs_other_binaries_on_shard_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            bundle = root / "test-bundle"
            other_dir = bundle / "other"
            other_dir.mkdir(parents=True)
            marker = root / "other-ran.txt"
            make_fake_runner(bundle / "fx-test", all_tests=["a.test.one", "b.test.two"])
            other_bin = other_dir / "session-manager"
            other_bin.write_text(
                f"#!{sys.executable}\nimport os, pathlib, sys\n"
                f"assert 'TMUX' not in os.environ and 'TMUX_PANE' not in os.environ\n"
                f"assert os.environ.get('TMUX_TMPDIR') == '.zig-cache'\n"
                f"pathlib.Path({str(marker)!r}).write_text('ok', encoding='utf-8')\n"
                f"sys.stderr.write('ci_test_runner: matched=1 passed=1 skipped=0 failed=0 leaks=0 log_errors=0\\n')\n",
                encoding="utf-8",
            )
            other_bin.chmod(other_bin.stat().st_mode | stat.S_IXUSR)
            (bundle / "manifest.json").write_text(json.dumps({"other": ["session-manager"]}), encoding="utf-8")

            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("b.test.\n", encoding="utf-8")

            old_tmux = os.environ.get("TMUX")
            os.environ["TMUX"] = "/tmp/dev-tmux,1,0"
            try:
                ci_unit_bundle.run_bundle_shard(
                    bundle_dir=bundle,
                    shard_index=0,
                    filter_files=[f0, f1],
                    expected_named_count=2,
                    timeout_seconds=60,
                    cwd=root,
                )
            finally:
                if old_tmux is None:
                    os.environ.pop("TMUX", None)
                else:
                    os.environ["TMUX"] = old_tmux
            self.assertEqual(marker.read_text(encoding="utf-8"), "ok")

    def test_run_shard_fails_closed_when_matched_count_disagrees_with_list(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            bundle = root / "test-bundle"
            (bundle / "other").mkdir(parents=True)
            make_fake_runner(bundle / "fx-test", all_tests=["a.test.one", "b.test.two"], report_matched=99)
            (bundle / "manifest.json").write_text(json.dumps({"other": []}), encoding="utf-8")
            f0 = root / "s0.txt"
            f1 = root / "s1.txt"
            f0.write_text("a.test.\n", encoding="utf-8")
            f1.write_text("b.test.\n", encoding="utf-8")
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "matched"):
                ci_unit_bundle.run_bundle_shard(
                    bundle_dir=bundle,
                    shard_index=1,
                    filter_files=[f0, f1],
                    expected_named_count=2,
                    timeout_seconds=60,
                    cwd=root,
                )


class ShardedBinaryProofTests(unittest.TestCase):
    def test_verify_shard_binaries_valid_and_planted_failures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            b0 = root / "fx-test-0"
            b1 = root / "fx-test-1"
            make_fake_runner(b0, all_tests=["a.test.one", "a.test.two", "main.test_0"])
            make_fake_runner(b1, all_tests=["b.test.three", "c.test.four"])
            expected = frozenset({"a.test.one", "a.test.two", "b.test.three", "c.test.four"})
            proof = ci_unit_bundle.verify_shard_binaries([b0, b1], expected_named=expected)
            self.assertEqual(len(proof.all_tests), 5)

            # Overlap fails closed
            b_dup = root / "fx-test-dup"
            make_fake_runner(b_dup, all_tests=["a.test.two", "b.test.three", "c.test.four"])
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "overlaps"):
                ci_unit_bundle.verify_shard_binaries([b0, b_dup], expected_named=expected)

            # Missing named test fails closed
            b_miss = root / "fx-test-miss"
            make_fake_runner(b_miss, all_tests=["b.test.three"])
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "missing"):
                ci_unit_bundle.verify_shard_binaries([b0, b_miss], expected_named=expected)

            # Struct-nested Zig test names (<namespace>.<Struct>.test.<desc>) match cleanly
            b_nested = root / "fx-test-nested"
            make_fake_runner(b_nested, all_tests=["b.Grid.test.three", "c.Inner.Deep.test.four"])
            nested_proof = ci_unit_bundle.verify_shard_binaries([b0, b_nested], expected_named=expected)
            self.assertEqual(len(nested_proof.all_tests), 5)

            # Dropping a nested test still fails closed
            b_nested_miss = root / "fx-test-nested-miss"
            make_fake_runner(b_nested_miss, all_tests=["b.Grid.test.three"])
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "missing"):
                ci_unit_bundle.verify_shard_binaries([b0, b_nested_miss], expected_named=expected)

            # Wrong module prefix for a nested test fails closed as unexpected
            b_nested_wrong = root / "fx-test-nested-wrong"
            make_fake_runner(b_nested_wrong, all_tests=["b.Grid.test.three", "other.Inner.test.four"])
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "missing|unexpected"):
                ci_unit_bundle.verify_shard_binaries([b0, b_nested_wrong], expected_named=expected)

            # Unexpected named test fails closed
            b_extra = root / "fx-test-extra"
            make_fake_runner(b_extra, all_tests=["b.test.three", "c.test.four", "z.test.extra"])
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "unexpected"):
                ci_unit_bundle.verify_shard_binaries([b0, b_extra], expected_named=expected)

    def test_run_binary_provides_open_idle_stdin_pipe(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            probe = root / "probe"
            probe.write_text(
                "#!/usr/bin/env python3\n"
                "import select, sys\n"
                "ready, _, _ = select.select([0], [], [], 0.0)\n"
                "if ready:\n"
                "    sys.stderr.write('stdin was immediately readable/EOF\\n')\n"
                "    sys.exit(1)\n"
                "sys.stderr.write('ci_test_runner: matched=1 passed=1 skipped=0 failed=0 leaks=0 log_errors=0\\n')\n",
                encoding="utf-8",
            )
            probe.chmod(0o755)
            summary = ci_unit_bundle._run_binary([str(probe)], env=ci_unit_bundle.clean_tmux_env(), cwd=root)
            self.assertEqual(summary.passed, 1)

    def test_build_filters_and_pack_run_shards_cover_every_build_shard(self) -> None:
        all_flags: list[str] = []
        for idx in range(8):
            flts = ci_unit_bundle.build_shard_filters(idx, 8)
            self.assertGreater(len(flts), 0)
            all_flags.extend(flts)
        self.assertEqual(len(all_flags), len(set(all_flags)))
        packed = ci_unit_bundle.pack_run_shards(8, 2)
        self.assertEqual(len(packed), 2)
        flat = [i for bucket in packed for i in bucket]
        self.assertEqual(sorted(flat), list(range(8)))


class WiringTests(unittest.TestCase):
    def test_portable_test_paths_defaults_false_and_bundle_step_exists(self) -> None:
        text = zig_text.read(BUILD_ZIG)
        self.assertIn('"portable-test-paths"', text)
        self.assertIn(") orelse false;", text)
        self.assertIn("addInstallTestBundleStep(", text)
        self.assertIn('"install-test-bundle"', text)
        self.assertIn('"install-test-bundle-fx"', text)
        self.assertIn("src/ci_test_runner.zig", text)

    def test_pr_workflow_cross_compiles_on_linux_and_runs_two_macos_shards(self) -> None:
        pr = PR_YML.read_text(encoding="utf-8")
        self.assertIn("macos-unit-build:", pr)
        self.assertIn("install-test-bundle", pr)
        self.assertIn("install-test-bundle-fx", pr)
        self.assertIn("-Dportable-test-paths=true", pr)
        self.assertIn("python3 -m scripts.ci_unit_bundle build-filters", pr)
        self.assertIn("python3 -m scripts.ci_unit_bundle run-sharded", pr)


if __name__ == "__main__":
    unittest.main()
