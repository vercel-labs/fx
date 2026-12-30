"""Tests for scripts/ci_unit_bundle.py and the cross-compiled macOS unit test bundle."""

from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

from scripts import ci_unit_bundle, zig_text
from scripts.tests.sigterm import default_sigterm, default_sigterm_in_child

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD_ZIG = REPO_ROOT / "build.zig"
PR_YML = REPO_ROOT / ".github" / "workflows" / "pr.yml"
CI_RUNNER_ZIG = REPO_ROOT / "src" / "ci_test_runner.zig"


def make_fake_runner(
    path: pathlib.Path,
    *,
    all_tests: list[str],
    extra_exit: int = 0,
    report_matched: int | None = None,
    fail_on: list[str] | None = None,
) -> None:
    """Create an executable script mimicking ci_test_runner.zig."""
    script = textwrap.dedent(
        f"""\
        #!{sys.executable}
        import os, sys

        ALL_TESTS = {all_tests!r}
        EXTRA_EXIT = {extra_exit!r}
        REPORT_MATCHED = {report_matched!r}
        FAIL_ON = set({list(fail_on or [])!r})

        args = sys.argv[1:]
        list_only = False
        filter_file = None
        exclude_file = None
        inline_filters = []
        allow_tmux = False
        i = 0
        while i < len(args):
            a = args[i]
            if a == "--list-tests":
                list_only = True
            elif a == "--allow-tmux":
                allow_tmux = True
            elif a == "--filter-file":
                i += 1
                filter_file = args[i]
            elif a.startswith("--filter-file="):
                filter_file = a.split("=", 1)[1]
            elif a == "--exclude-file":
                i += 1
                exclude_file = args[i]
            elif a.startswith("--exclude-file="):
                exclude_file = a.split("=", 1)[1]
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

        excludes = set()
        if exclude_file is not None:
            with open(exclude_file, encoding="utf-8") as fh:
                excludes.update(line.strip() for line in fh if line.strip())

        candidates = [t for t in ALL_TESTS if t not in excludes]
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

        failed_tests = [t for t in matched if t in FAIL_ON]
        shown = len(matched) if REPORT_MATCHED is None else REPORT_MATCHED
        passed = max(0, shown - len(failed_tests))
        for t in failed_tests:
            sys.stderr.write(f"FAIL (TestExpectedEqual): {{t}}\\n")
        sys.stderr.write(f"ci_test_runner: matched={{shown}} passed={{passed}} skipped=0 failed={{len(failed_tests)}} leaks=0 log_errors=0\\n")
        sys.exit(1 if failed_tests else EXTRA_EXIT)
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

    def test_unnamed_tests_owned_by_lowest_shard_and_full_union_preserved(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            b0 = root / "fx-test-0"
            b1 = root / "fx-test-1"
            make_fake_runner(b0, all_tests=["a.test.one", "main.test_0", "shared.test_0"])
            make_fake_runner(
                b1,
                all_tests=[
                    "b.test.two",
                    "shared.test_0",
                    "core.intercom.intercom.test_0",
                    "core.rex_rule.rex_rule.test_0",
                ],
            )
            expected = frozenset({"a.test.one", "b.test.two"})
            proof = ci_unit_bundle.verify_shard_binaries([b0, b1], expected_named=expected)
            self.assertEqual(
                proof.all_tests,
                frozenset({
                    "a.test.one",
                    "b.test.two",
                    "main.test_0",
                    "shared.test_0",
                    "core.intercom.intercom.test_0",
                    "core.rex_rule.rex_rule.test_0",
                }),
            )
            self.assertEqual(proof.shard_sets[0], frozenset({"a.test.one", "main.test_0", "shared.test_0"}))
            self.assertEqual(
                proof.shard_sets[1],
                frozenset({"b.test.two", "core.intercom.intercom.test_0", "core.rex_rule.rex_rule.test_0"}),
            )
            self.assertEqual(proof.shard_excludes[0], frozenset())
            self.assertEqual(proof.shard_excludes[1], frozenset({"shared.test_0"}))

    def test_planted_failing_unnamed_test_in_shard_1_fails_run(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            bundle = root / "test-bundle"
            (bundle / "other").mkdir(parents=True)
            (bundle / "manifest.json").write_text(json.dumps({"other": []}), encoding="utf-8")
            b0 = root / "fx-test-0"
            b1 = root / "fx-test-1"
            make_fake_runner(b0, all_tests=["a.test.one", "shared.test_0"])
            make_fake_runner(
                b1,
                all_tests=["b.test.two", "shared.test_0", "planted.test_0"],
                fail_on=["planted.test_0"],
            )
            expected = frozenset({"a.test.one", "b.test.two"})
            # Shard 0 passes because planted.test_0 is only in shard 1.
            ci_unit_bundle.run_sharded_binaries_shard(
                bundle_dir=bundle,
                shard_index=0,
                shard_binaries=[b0, b1],
                expected_named=expected,
                timeout_seconds=60,
                cwd=root,
            )
            # Shard 1 MUST execute planted.test_0 and fail closed.
            with self.assertRaisesRegex(ci_unit_bundle.BundleError, "exited with status 1"):
                ci_unit_bundle.run_sharded_binaries_shard(
                    bundle_dir=bundle,
                    shard_index=1,
                    shard_binaries=[b0, b1],
                    expected_named=expected,
                    timeout_seconds=60,
                    cwd=root,
                )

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

    def test_run_binary_preserves_and_escapes_stderr_on_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            probe = root / "hang"
            probe.write_text(
                "#!/bin/sh\n"
                "printf 'failing.test.alpha \\033[31mred\\npartial-before-timeout' >&2\n"
                "exec sleep 30\n",
                encoding="utf-8",
            )
            probe.chmod(0o755)
            buf = io.StringIO()
            with default_sigterm(), contextlib.redirect_stderr(buf):
                with self.assertRaisesRegex(ci_unit_bundle.BundleError, "timed out"):
                    ci_unit_bundle._run_binary(
                        [str(probe)],
                        env=ci_unit_bundle.clean_tmux_env(),
                        cwd=root,
                        timeout_s=1.0,
                    )
            shown = buf.getvalue()
            self.assertIn("failing.test.alpha \\x1b[31mred", shown)
            self.assertNotIn("\x1b", shown)
            self.assertIn("partial-before-timeout", shown)

    def test_run_binary_streams_stderr_live_and_preserves_on_sigterm(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            probe = root / "hang"
            probe.write_text(
                f"#!{sys.executable}\n"
                "import os, time\n"
                "os.write(2, b'live-line-1\\npartial-before-term')\n"
                "time.sleep(30)\n",
                encoding="utf-8",
            )
            probe.chmod(0o755)
            code = (
                "import pathlib; from scripts import ci_unit_bundle; "
                f"ci_unit_bundle._run_binary([{str(probe)!r}], env=ci_unit_bundle.clean_tmux_env(), cwd=pathlib.Path({str(root)!r}))"
            )
            with subprocess.Popen(
                [sys.executable, "-B", "-c", code],
                cwd=REPO_ROOT,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                bufsize=0,
                preexec_fn=default_sigterm_in_child,
            ) as proc:
                try:
                    assert proc.stderr is not None
                    live = b""
                    deadline = time.monotonic() + 5.0
                    while b"live-line-1\n" not in live:
                        left = deadline - time.monotonic()
                        if left <= 0:
                            break
                        rlist, _, _ = select.select([proc.stderr], [], [], left)
                        if not rlist:
                            break
                        chunk = proc.stderr.read1(4096) if hasattr(proc.stderr, "read1") else os.read(proc.stderr.fileno(), 4096)
                        if not chunk:
                            break
                        live += chunk
                    proc.send_signal(signal.SIGTERM)
                    rest = proc.stderr.read()
                    proc.wait(timeout=5.0)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=5.0)
                rc = proc.returncode
            self.assertIn(b"live-line-1\n", live, "stderr was not streamed before SIGTERM")
            self.assertEqual(rc, -signal.SIGTERM)
            self.assertIn(b"partial-before-term", live + rest)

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
        self.assertIn(
            "codesign --verify zig-out/bin/fx zig-out/test-bundle/other/* zig-out/test-bundle/shards/*",
            pr,
        )
        build_start = pr.index("  macos-unit-build:\n")
        unit_start = pr.index("  macos-unit:\n", build_start)
        self.assertIn("    timeout-minutes: 45\n", pr[build_start:unit_start])

    def test_runner_supports_exclude_file_and_monotonic_watchdog_generation(self) -> None:
        runner = zig_text.read(CI_RUNNER_ZIG)
        self.assertIn("--exclude-file", runner)
        self.assertIn("generation: std.atomic.Value(u64)", runner)
        self.assertNotIn("--skip-unnamed", runner)


class FatalSignalReportingTests(unittest.TestCase):
    def test_fatal_signals_print_running_test_name_and_index(self) -> None:
        if sys.platform == "win32":
            self.skipTest("POSIX fatal signal handler test")
        zig = shutil.which("zig")
        if zig is None:
            self.skipTest("zig not in PATH")

        probe_src = textwrap.dedent(
            """\
            const builtin = @import("builtin");
            const std = @import("std");

            test "passing test before crash" {}

            test "intentional segfault prints this name" {
                const p: *volatile u8 = @ptrFromInt(0x10);
                p.* = 1;
            }

            test "intentional abort prints this name" {
                std.process.abort();
            }

            test "intentional sigbus prints this name" {
                if (comptime builtin.target.os.tag == .linux) {
                    _ = std.os.linux.tkill(std.os.linux.gettid(), std.posix.SIG.BUS);
                } else {
                    _ = std.c.raise(std.posix.SIG.BUS);
                }
            }

            test "intentional sigill prints this name" {
                if (comptime builtin.target.os.tag == .linux) {
                    _ = std.os.linux.tkill(std.os.linux.gettid(), std.posix.SIG.ILL);
                } else {
                    _ = std.c.raise(std.posix.SIG.ILL);
                }
            }

            test "forked child fault does not emit runner fatal line" {
                if (comptime builtin.target.os.tag == .linux) {
                    const pid_rc = std.os.linux.fork();
                    try std.testing.expect(std.os.linux.errno(pid_rc) == .SUCCESS);
                    const pid: i32 = @intCast(pid_rc);
                    if (pid == 0) {
                        const p: *volatile u8 = @ptrFromInt(0x10);
                        p.* = 1;
                        std.os.linux.exit(0);
                    }
                    var status: i32 = 0;
                    _ = std.os.linux.waitpid(pid, &status, 0);
                    try std.testing.expect((status & 0x7f) != 0 and (status & 0x7f) != 0x7f);
                } else if (comptime builtin.target.os.tag == .macos) {
                    const pid = std.c.fork();
                    try std.testing.expect(pid >= 0);
                    if (pid == 0) {
                        const p: *volatile u8 = @ptrFromInt(0x10);
                        p.* = 1;
                        std.c._exit(0);
                    }
                    var status: c_int = 0;
                    _ = std.c.waitpid(pid, &status, 0);
                    try std.testing.expect((status & 0x7f) != 0 and (status & 0x7f) != 0x7f);
                }
            }

            test "two threads crash at once without splitting fatal line" {
                const Barrier = struct {
                    ready: std.atomic.Value(u32) = .init(0),
                    fn crash(b: *@This()) void {
                        _ = b.ready.fetchAdd(1, .acq_rel);
                        while (b.ready.load(.acquire) < 2) std.atomic.spinLoopHint();
                        const p: *volatile u8 = @ptrFromInt(0x10);
                        p.* = 1;
                    }
                };
                var barrier: Barrier = .{};
                const t = try std.Thread.spawn(.{}, Barrier.crash, .{&barrier});
                defer t.join();
                Barrier.crash(&barrier);
            }

            test "utf8 truncation __UTF8_LONG__" {
                const p: *volatile u8 = @ptrFromInt(0x10);
                p.* = 1;
            }
            """
        ).replace("__UTF8_LONG__", "é" * 550)

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            src = root / "crash_probe.zig"
            bin_path = root / "crash-probe"
            src.write_text(probe_src, encoding="utf-8")
            build = subprocess.run(
                [
                    zig,
                    "test",
                    "--test-runner",
                    str(CI_RUNNER_ZIG),
                    "-OReleaseSafe",
                    "--test-no-exec",
                    f"-femit-bin={bin_path}",
                    str(src),
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(build.returncode, 0, build.stderr)

            env = ci_unit_bundle.clean_tmux_env()

            # 1. Unfiltered run passes test 1, then segfaults on test 2/8:
            #    must name test [2/8] and terminate by signal.
            segv = subprocess.run([str(bin_path)], env=env, capture_output=True, text=True, check=False)
            self.assertLess(segv.returncode, 0, segv.stderr)
            self.assertIn(
                "ci_test_runner: fatal signal SIGSEGV (11) during test [2/8]: crash_probe.test.intentional segfault prints this name",
                segv.stderr,
            )
            self.assertEqual(segv.stderr.count("ci_test_runner: fatal signal "), 1, segv.stderr)

            # 2. Filtered SIGABRT, SIGBUS, and SIGILL cases: each prints [1/1] and dies by signal.
            for filt, sig_name in (
                ("intentional abort prints this name", "SIGABRT"),
                ("intentional sigbus prints this name", "SIGBUS"),
                ("intentional sigill prints this name", "SIGILL"),
            ):
                res = subprocess.run(
                    [str(bin_path), f"--test-filter={filt}"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertLess(res.returncode, 0, res.stderr)
                self.assertIn(f"ci_test_runner: fatal signal {sig_name} (", res.stderr)
                self.assertIn(f"during test [1/1]: crash_probe.test.{filt}", res.stderr)
                self.assertEqual(res.stderr.count("ci_test_runner: fatal signal "), 1, res.stderr)

            # 3. Forked child fault (as in pgso_inflate): parent passes and
            #    no spurious `ci_test_runner: fatal signal` line is emitted.
            forked = subprocess.run(
                [str(bin_path), "--test-filter=forked child fault"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(forked.returncode, 0, forked.stderr)
            self.assertNotIn("ci_test_runner: fatal signal ", forked.stderr)

            # 4. Concurrent two-thread crash: single intact fatal line in 30/30 runs.
            expected_line = (
                "ci_test_runner: fatal signal SIGSEGV (11) during test [1/1]: "
                "crash_probe.test.two threads crash at once without splitting fatal line"
            )
            for run_idx in range(30):
                both = subprocess.run(
                    [str(bin_path), "--test-filter=two threads crash at once"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertLess(both.returncode, 0, f"run {run_idx}: {both.stderr}")
                lines = both.stderr.splitlines()
                self.assertIn(expected_line, lines, f"run {run_idx} split line:\n{both.stderr}")
                self.assertEqual(both.stderr.count("ci_test_runner: fatal signal "), 1, both.stderr)

            # 5. Long multi-byte UTF-8 test name truncates cleanly on a codepoint boundary.
            utf8_res = subprocess.run(
                [str(bin_path), "--test-filter=utf8 truncation"],
                env=env,
                capture_output=True,
                check=False,
            )
            self.assertLess(utf8_res.returncode, 0)
            decoded = utf8_res.stderr.decode("utf-8")
            fatal_lines = [l for l in decoded.splitlines() if l.startswith("ci_test_runner: fatal signal ")]
            self.assertEqual(len(fatal_lines), 1, decoded)
            self.assertTrue(fatal_lines[0].endswith("é"), fatal_lines[0])


if __name__ == "__main__":
    unittest.main()
