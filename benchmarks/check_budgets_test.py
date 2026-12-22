#!/usr/bin/env python3

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
MODULE_PATH = pathlib.Path(__file__).with_name("check_budgets.py")
SPEC = importlib.util.spec_from_file_location("check_budgets", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
check_budgets = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_budgets)


def make_result(command: str, mean: float, median: float | None = None, min_s: float | None = None) -> dict:
    return {
        "command": command,
        "mean": mean,
        "stddev": 0.0001,
        "median": mean if median is None else median,
        "min": mean if min_s is None else min_s,
        "max": mean + 0.0002,
    }


FAKE_HYPERFINE = r'''#!/usr/bin/env python3
import json
import os
import pathlib
import sys

args = sys.argv[1:]
log_path = pathlib.Path(os.environ["FAKE_HYPERFINE_LOG"])
with log_path.open("a", encoding="utf-8") as log:
    log.write(json.dumps({
        "args": args,
        "HOME": os.environ.get("HOME"),
        "FX_BENCH": os.environ.get("FX_BENCH"),
    }) + "\n")

export_path = pathlib.Path(args[args.index("--export-json") + 1])
cmd_name = args[args.index("--command-name") + 1]

if os.environ.get("FAKE_HYPERFINE_FAIL") == "1":
    # Match real hyperfine 1.19.0, which truncates --export-json on failure.
    export_path.write_text("", encoding="utf-8")
    sys.stderr.write("hyperfine failed\n")
    raise SystemExit(1)

raw_override = os.environ.get("FAKE_HYPERFINE_RAW")
if raw_override is not None:
    export_path.write_text(raw_override, encoding="utf-8")
    raise SystemExit(0)

second_means = json.loads(os.environ["FAKE_HYPERFINE_MEANS"])
mean = second_means[cmd_name]
export_path.write_text(json.dumps({
    "results": [{
        "command": cmd_name,
        "mean": mean,
        "stddev": 0.0001,
        "median": mean,
        "min": mean - 0.0001,
        "max": mean + 0.0001,
    }],
}), encoding="utf-8")
'''


class BudgetContractTests(unittest.TestCase):
    def run_checker(self, results, extra_args=(), env_updates=None):
        with tempfile.TemporaryDirectory() as tmp:
            result_dir = pathlib.Path(tmp)
            for index, result in enumerate(results):
                (result_dir / f"{index}.json").write_text(json.dumps({"results": [result]}), encoding="utf-8")
            env = os.environ.copy()
            env["FX_BENCH_RESULTS_GLOB"] = str(result_dir / "*.json")
            if env_updates:
                env.update(env_updates)
            return subprocess.run(
                [sys.executable, str(MODULE_PATH), *extra_args],
                cwd=REPO_ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )

    def test_linux_keeps_two_millisecond_raw_budget(self) -> None:
        self.assertEqual(
            check_budgets.command_budget("Linux", "fx sessions --json"),
            0.002,
        )

    def test_darwin_has_no_local_product_budget(self) -> None:
        self.assertIsNone(
            check_budgets.command_budget("Darwin", "fx sessions --json"),
        )

    def test_budget_check_uses_raw_mean(self) -> None:
        self.assertFalse(check_budgets.within_budget(0.0021, 0.002))
        self.assertTrue(check_budgets.within_budget(0.002, 0.002))

    def test_missing_results_fail(self) -> None:
        result = self.run_checker([])
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("No benchmark result files found after excluding summary.json", result.stdout)

    def test_under_budget_does_not_remeasure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            files = []
            for idx, entry in enumerate((
                make_result("fx help", 0.0012),
                make_result("fx sessions --json", 0.0020),
            )):
                path = root / f"{idx}.json"
                path.write_text(json.dumps({"results": [entry]}), encoding="utf-8")
                files.append(str(path))
            called = []

            def remeasure(name, _path):
                called.append(name)
                return make_result(name, 0.0010)

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = check_budgets.check_results(files, "Linux", remeasure=remeasure)
            self.assertTrue(ok)
            self.assertEqual(called, [])
            self.assertNotIn("re-measuring", out.getvalue())

    def test_over_then_under_passes_with_note_and_remeasures_only_offending_command(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            help_file = root / "0-help.json"
            sessions_file = root / "1-sessions.json"
            help_file.write_text(json.dumps({"results": [make_result("fx help", 0.0011)]}), encoding="utf-8")
            sessions_file.write_text(json.dumps({"results": [make_result("fx sessions --json", 0.0021)]}), encoding="utf-8")
            called = []

            def remeasure(name, _path):
                called.append(name)
                return make_result(name, 0.0019)

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = check_budgets.check_results([str(help_file), str(sessions_file)], "Linux", remeasure=remeasure)
            text = out.getvalue()
            self.assertTrue(ok, text)
            self.assertEqual(called, ["fx sessions --json"])
            self.assertIn("re-measuring once", text)
            self.assertIn("mean= 2.100ms", text)
            self.assertIn("mean= 1.900ms", text)
            self.assertIn("passed on 2nd measurement, 1st was 2.100ms", text)

            # A follow-up check_results without a remeasurer (as in pr.yml's
            # second step) reads the updated JSON and still passes with the note.
            out2 = io.StringIO()
            with contextlib.redirect_stdout(out2):
                ok2 = check_budgets.check_results([str(help_file), str(sessions_file)], "Linux")
            self.assertTrue(ok2, out2.getvalue())
            self.assertIn("passed on 2nd measurement, 1st was 2.100ms", out2.getvalue())

    def test_over_then_over_fails_after_one_remeasurement_and_preserves_followup_note(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            sessions_file = root / "sessions.json"
            sessions_file.write_text(json.dumps({"results": [make_result("fx sessions --json", 0.0021)]}), encoding="utf-8")
            called = []

            def remeasure(name, _path):
                called.append(name)
                return make_result(name, 0.0023)

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = check_budgets.check_results([str(sessions_file)], "Linux", remeasure=remeasure)
            text = out.getvalue()
            self.assertFalse(ok, text)
            self.assertEqual(called, ["fx sessions --json"])
            self.assertIn("mean= 2.100ms", text)
            self.assertIn("mean= 2.300ms", text)
            self.assertIn("failed both measurements, 1st was 2.100ms", text)

            # A follow-up check_results without a remeasurer still reports that
            # both measurements failed along with the first mean.
            out2 = io.StringIO()
            with contextlib.redirect_stdout(out2):
                ok2 = check_budgets.check_results([str(sessions_file)], "Linux")
            self.assertFalse(ok2, out2.getvalue())
            self.assertIn("failed both measurements, 1st was 2.100ms", out2.getvalue())

    def test_near_limit_over_budget_displays_sub_tenth_millisecond_precision(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            sessions_file = root / "sessions.json"
            sessions_file.write_text(json.dumps({"results": [make_result("fx sessions --json", 0.002001)]}), encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = check_budgets.check_results([str(sessions_file)], "Linux")
            text = out.getvalue()
            self.assertFalse(ok, text)
            self.assertIn("mean= 2.001ms", text)
            self.assertNotIn("mean=  2.0ms", text)

    def test_darwin_never_remeasures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            sessions_file = root / "sessions.json"
            sessions_file.write_text(json.dumps({"results": [make_result("fx sessions --json", 0.0050)]}), encoding="utf-8")
            called = []
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = check_budgets.check_results([str(sessions_file)], "Darwin", remeasure=lambda n, _p: called.append(n))
            self.assertTrue(ok)
            self.assertEqual(called, [])

    def test_hyperfine_remeasurer_uses_temp_export_and_preserves_first_file_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hyperfine"
            fake_bin.write_text(FAKE_HYPERFINE, encoding="utf-8")
            fake_bin.chmod(0o755)
            log_path = root / "hyperfine.jsonl"
            sessions_file = root / "sessions.json"
            initial_text = json.dumps({"results": [make_result("fx sessions --json", 0.0022)]})
            sessions_file.write_text(initial_text, encoding="utf-8")
            manifest = {
                "hyperfine": str(fake_bin),
                "runs": 100,
                "warmup": 10,
                "commands": {
                    "fx sessions --json": {
                        "cmd": "/fake/fx sessions --json",
                        "env": {"HOME": "/Users/example/session-home"},
                    },
                },
            }
            remeasure = check_budgets.make_hyperfine_remeasurer(manifest)
            keys = ("FAKE_HYPERFINE_LOG", "FAKE_HYPERFINE_MEANS", "FAKE_HYPERFINE_FAIL", "FAKE_HYPERFINE_RAW")
            old_env = {k: os.environ.get(k) for k in keys}
            try:
                os.environ["FAKE_HYPERFINE_LOG"] = str(log_path)
                os.environ["FAKE_HYPERFINE_MEANS"] = json.dumps({"fx sessions --json": 0.0018})
                os.environ.pop("FAKE_HYPERFINE_FAIL", None)
                os.environ.pop("FAKE_HYPERFINE_RAW", None)
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    ok = check_budgets.check_results([str(sessions_file)], "Linux", remeasure=remeasure)
                self.assertTrue(ok, out.getvalue())
                calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
                self.assertEqual(len(calls), 1)
                args = calls[0]["args"]
                export_idx = args.index("--export-json")
                export_arg = args[export_idx + 1]
                # hyperfine writes to an isolated temp path, not sessions_file directly.
                self.assertNotEqual(export_arg, str(sessions_file))
                self.assertEqual(
                    args[:export_idx] + args[export_idx + 2:],
                    [
                        "-N",
                        "--runs",
                        "100",
                        "--warmup",
                        "10",
                        "--command-name",
                        "fx sessions --json",
                        "/fake/fx sessions --json",
                    ],
                )
                self.assertEqual(calls[0]["HOME"], "/Users/example/session-home")
                # On success, sessions_file is atomically updated with both measurements.
                saved = json.loads(sessions_file.read_text(encoding="utf-8"))
                self.assertAlmostEqual(saved["results"][0]["mean"], 0.0018)
                self.assertAlmostEqual(saved["first_measurement"]["mean"], 0.0022)

                # A failing hyperfine that truncates --export-json leaves the
                # original result file completely intact and valid JSON.
                sessions_file.write_text(initial_text, encoding="utf-8")
                os.environ["FAKE_HYPERFINE_FAIL"] = "1"
                out_fail = io.StringIO()
                with contextlib.redirect_stdout(out_fail):
                    ok_fail = check_budgets.check_results([str(sessions_file)], "Linux", remeasure=remeasure)
                self.assertFalse(ok_fail, out_fail.getvalue())
                self.assertIn("re-measurement failed", out_fail.getvalue())
                self.assertEqual(sessions_file.read_text(encoding="utf-8"), initial_text)

                # Follow-up read of sessions_file still parses cleanly without JSONDecodeError.
                out_after = io.StringIO()
                with contextlib.redirect_stdout(out_after):
                    ok_after = check_budgets.check_results([str(sessions_file)], "Linux")
                self.assertFalse(ok_after, out_after.getvalue())
                self.assertIn("mean= 2.200ms", out_after.getvalue())
            finally:
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

    def test_malformed_initial_and_remeasured_json_fail_without_aborting_other_commands(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            empty_results = root / "0-empty.json"
            non_dict = root / "1-list.json"
            bad_mean = root / "2-bad-mean.json"
            good_help = root / "3-help.json"
            empty_results.write_text(json.dumps({"results": []}), encoding="utf-8")
            non_dict.write_text(json.dumps([1, 2, 3]), encoding="utf-8")
            bad_mean.write_text(
                json.dumps({"results": [{"command": "fx status --json", "mean": "bad", "median": 0.001, "min": 0.001}]}),
                encoding="utf-8",
            )
            good_help.write_text(json.dumps({"results": [make_result("fx help", 0.0009)]}), encoding="utf-8")

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ok = check_budgets.check_results(
                    [str(empty_results), str(non_dict), str(bad_mean), str(good_help)],
                    "Linux",
                )
            text = out.getvalue()
            self.assertFalse(ok, text)
            self.assertIn("0-empty.json", text)
            self.assertIn("1-list.json", text)
            self.assertIn("2-bad-mean.json", text)
            # Subsequent valid command is still checked and printed.
            self.assertIn("PASS  fx help", text)

        # Malformed JSON from hyperfine during re-measurement is caught cleanly,
        # preserves the first file, and does not abort later commands.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hyperfine"
            fake_bin.write_text(FAKE_HYPERFINE, encoding="utf-8")
            fake_bin.chmod(0o755)
            log_path = root / "hyperfine.jsonl"
            sessions_file = root / "0-sessions.json"
            help_file = root / "1-help.json"
            initial_text = json.dumps({"results": [make_result("fx sessions --json", 0.0022)]})
            sessions_file.write_text(initial_text, encoding="utf-8")
            help_file.write_text(json.dumps({"results": [make_result("fx help", 0.0010)]}), encoding="utf-8")
            manifest = {
                "hyperfine": str(fake_bin),
                "runs": 100,
                "warmup": 10,
                "commands": {
                    "fx sessions --json": {
                        "cmd": "/fake/fx sessions --json",
                        "env": {"HOME": "/Users/example/session-home"},
                    },
                },
            }
            remeasure = check_budgets.make_hyperfine_remeasurer(manifest)
            keys = ("FAKE_HYPERFINE_LOG", "FAKE_HYPERFINE_MEANS", "FAKE_HYPERFINE_FAIL", "FAKE_HYPERFINE_RAW")
            old_env = {k: os.environ.get(k) for k in keys}
            try:
                os.environ["FAKE_HYPERFINE_LOG"] = str(log_path)
                os.environ.pop("FAKE_HYPERFINE_FAIL", None)
                for bad_payload in (
                    json.dumps({"results": []}),
                    json.dumps({"results": [{"command": "fx sessions --json", "mean": True, "median": 0.001, "min": 0.001}]}),
                    json.dumps([]),
                ):
                    sessions_file.write_text(initial_text, encoding="utf-8")
                    os.environ["FAKE_HYPERFINE_RAW"] = bad_payload
                    out = io.StringIO()
                    with contextlib.redirect_stdout(out):
                        ok = check_budgets.check_results([str(sessions_file), str(help_file)], "Linux", remeasure=remeasure)
                    text = out.getvalue()
                    self.assertFalse(ok, text)
                    self.assertIn("re-measurement failed", text)
                    self.assertIn("PASS  fx help", text)
                    self.assertEqual(sessions_file.read_text(encoding="utf-8"), initial_text)
            finally:
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

    def test_direct_startup_flags_build_manifest_without_temp_file(self) -> None:
        args = check_budgets.parse_args([
            "--runs", "100",
            "--warmup", "10",
            "--fx-bin", "/Users/example/fx",
            "--general-home", "/Users/example/general",
            "--session-home", "/Users/example/session",
        ])
        manifest = check_budgets.build_startup_manifest(
            args.runs, args.warmup, args.fx_bin, args.general_home, args.session_home,
        )
        self.assertEqual(manifest["runs"], 100)
        self.assertEqual(manifest["warmup"], 10)
        self.assertEqual(manifest["commands"]["fx (startup)"]["env"], {"HOME": "/Users/example/general", "FX_BENCH": "1"})
        self.assertEqual(manifest["commands"]["fx sessions --json"]["env"], {"HOME": "/Users/example/session"})
        self.assertEqual(manifest["commands"]["fx sessions --json"]["cmd"], "/Users/example/fx sessions --json")


if __name__ == "__main__":
    unittest.main()
