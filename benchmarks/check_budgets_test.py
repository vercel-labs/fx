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

if os.environ.get("FAKE_HYPERFINE_FAIL") == "1":
    sys.stderr.write("hyperfine failed\n")
    raise SystemExit(1)

export_path = pathlib.Path(args[args.index("--export-json") + 1])
cmd_name = args[args.index("--command-name") + 1]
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
            self.assertIn("mean=  2.1ms", text)
            self.assertIn("mean=  1.9ms", text)
            self.assertIn("passed on 2nd measurement, 1st was 2.1ms", text)

            # A follow-up check_results without a remeasurer (as in pr.yml's
            # second step) reads the updated JSON and still passes with the note.
            out2 = io.StringIO()
            with contextlib.redirect_stdout(out2):
                ok2 = check_budgets.check_results([str(help_file), str(sessions_file)], "Linux")
            self.assertTrue(ok2, out2.getvalue())
            self.assertIn("passed on 2nd measurement, 1st was 2.1ms", out2.getvalue())

    def test_over_then_over_fails_after_one_remeasurement(self) -> None:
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
            self.assertIn("mean=  2.1ms", text)
            self.assertIn("mean=  2.3ms", text)
            self.assertIn("failed both measurements, 1st was 2.1ms", text)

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

    def test_hyperfine_remeasurer_uses_manifest_runs_warmup_and_env(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hyperfine"
            fake_bin.write_text(FAKE_HYPERFINE, encoding="utf-8")
            fake_bin.chmod(0o755)
            log_path = root / "hyperfine.jsonl"
            sessions_file = root / "sessions.json"
            sessions_file.write_text(json.dumps({"results": [make_result("fx sessions --json", 0.0022)]}), encoding="utf-8")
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
            old_env = {k: os.environ.get(k) for k in ("FAKE_HYPERFINE_LOG", "FAKE_HYPERFINE_MEANS", "FAKE_HYPERFINE_FAIL")}
            try:
                os.environ["FAKE_HYPERFINE_LOG"] = str(log_path)
                os.environ["FAKE_HYPERFINE_MEANS"] = json.dumps({"fx sessions --json": 0.0018})
                os.environ.pop("FAKE_HYPERFINE_FAIL", None)
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    ok = check_budgets.check_results([str(sessions_file)], "Linux", remeasure=remeasure)
                self.assertTrue(ok, out.getvalue())
                calls = [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines()]
                self.assertEqual(len(calls), 1)
                self.assertEqual(
                    calls[0]["args"],
                    [
                        "-N",
                        "--runs",
                        "100",
                        "--warmup",
                        "10",
                        "--export-json",
                        str(sessions_file),
                        "--command-name",
                        "fx sessions --json",
                        "/fake/fx sessions --json",
                    ],
                )
                self.assertEqual(calls[0]["HOME"], "/Users/example/session-home")

                # A failing hyperfine invocation fails the check cleanly.
                sessions_file.write_text(json.dumps({"results": [make_result("fx sessions --json", 0.0022)]}), encoding="utf-8")
                os.environ["FAKE_HYPERFINE_FAIL"] = "1"
                out_fail = io.StringIO()
                with contextlib.redirect_stdout(out_fail):
                    ok_fail = check_budgets.check_results([str(sessions_file)], "Linux", remeasure=remeasure)
                self.assertFalse(ok_fail, out_fail.getvalue())
                self.assertIn("re-measurement failed", out_fail.getvalue())
            finally:
                for k, v in old_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v


if __name__ == "__main__":
    unittest.main()
