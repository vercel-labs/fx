#!/usr/bin/env python3

import importlib.util
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tempfile
import unittest

from scripts.tests.job_files import files_job_runs
from scripts.tests.workflow_text import workflow_jobs


MODULE_PATH = pathlib.Path(__file__).with_name("shell_command_overhead.py")
REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BENCH_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "pr.yml"
SPEC = importlib.util.spec_from_file_location("shell_command_overhead", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
shell_command_overhead = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(shell_command_overhead)


class ShellCommandOverheadTests(unittest.TestCase):
    def test_write_home_omits_mcp_config_by_default(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp) / "home"
            shell_command_overhead.write_home(home, "marker-1", 0.0)
            self.assertFalse((home / ".fx/mcp.json").exists())

    def test_write_home_with_mcp_writes_stdio_server_config(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp) / "home"
            shell_command_overhead.write_home(home, "marker-1", 0.0, with_mcp=True)
            mcp_path = home / ".fx/mcp.json"
            self.assertTrue(mcp_path.is_file())
            config = json.loads(mcp_path.read_text())
            self.assertIn("mcpServers", config)
            self.assertEqual(len(config["mcpServers"]), 1)
            server = next(iter(config["mcpServers"].values()))
            self.assertEqual(server["command"], "/bin/true")

    def test_count_bridge_coverage_counts_registrations_and_real_owner_starts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            trace_path = pathlib.Path(tmp) / "trace.log"
            trace_path.write_text(
                "\n".join(
                    [
                        "100 [mcp-call] bridge listening socket=/tmp/fx-mcp-1/s",
                        "101 [mcp-call] bridge closed",
                        "102 [mcp-call] bridge listening socket=/tmp/fx-mcp-2/s",
                        "103 [mcp-call] bridge closed",
                        "104 [mcp-owner] owner started pid=4321",
                        "105 [mcp-owner] owner started without a pid",
                    ]
                )
                + "\n"
            )
            counts = shell_command_overhead.count_bridge_coverage(trace_path)
            self.assertEqual(counts["bridge_registrations"], 2)
            self.assertEqual(counts["mcp_owner_starts"], 1)
            self.assertNotIn("mcp_server_starts", counts)

    def test_count_bridge_coverage_handles_invalid_utf8_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            trace_path = pathlib.Path(tmp) / "trace.log"
            trace_path.write_bytes(
                b"100 [mcp-call] bridge listening socket=/tmp/fx-mcp-1/s\n"
                b"101 [mcp] bad bytes \xff\xfe here\n"
                b"102 [mcp-owner] owner started pid=99\n"
            )
            counts = shell_command_overhead.count_bridge_coverage(trace_path)
            self.assertEqual(counts["bridge_registrations"], 1)
            self.assertEqual(counts["mcp_owner_starts"], 1)

    def test_count_bridge_coverage_missing_file_returns_zeroes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            counts = shell_command_overhead.count_bridge_coverage(pathlib.Path(tmp) / "missing.log")
            self.assertEqual(counts["bridge_registrations"], 0)
            self.assertEqual(counts["mcp_owner_starts"], 0)

    def test_check_bridge_coverage_requires_every_shell_call(self) -> None:
        ok, err = shell_command_overhead.check_bridge_coverage(
            {"bridge_registrations": 101, "mcp_owner_starts": 0},
            100,
        )
        self.assertTrue(ok)
        self.assertIsNone(err)

        ok, err = shell_command_overhead.check_bridge_coverage(
            {"bridge_registrations": 0, "mcp_owner_starts": 0},
            100,
        )
        self.assertFalse(ok)
        self.assertIn("bridge_registrations", err)
        self.assertIn("101", err)
        self.assertIn("0", err)


def need_step_script() -> str:
    """Returns the run script of the Shell command overhead job's `need` step."""
    lines = BENCH_WORKFLOW.read_text(encoding="utf-8").splitlines()
    start = lines.index("        id: need")
    if lines[start + 1] != "        run: |":
        raise AssertionError("the need step's run block moved")
    script = []
    for line in lines[start + 2 :]:
        if line and not line.startswith(" " * 10):
            break
        script.append(line[10:])
    # The tests run the step in a throwaway repository, so it gets the
    # script that names the diff base by its path in this checkout.
    text = "\n".join(script) + "\n"
    if "scripts/ci-diff-base.sh" not in text:
        raise AssertionError("the need step no longer calls scripts/ci-diff-base.sh")
    return text.replace("scripts/ci-diff-base.sh", shlex.quote(str(REPO_ROOT / "scripts" / "ci-diff-base.sh")))


def sets_fetch_depth_2(checkout: str) -> bool:
    """Whether the checkout step's text sets fetch-depth: 2 on a line of its
    own, maybe with a comment after it."""
    return re.search(r"^          fetch-depth: 2(?:[ \t]+(?:#.*)?)?$", checkout, re.MULTILINE) is not None

def shell_job_problems(workflow: str) -> list[str]:
    """Lists what is wrong with the Shell command overhead job's checkout
    depth and step gates; an empty list means the job is right."""
    start = workflow.index("  shell-command-overhead:\n")
    end = workflow.index("\n  libfx-ttft:\n", start)
    steps = workflow[start:end].split("\n      - ")[1:]
    problems = []
    checkout = steps[0]
    # The step diffs the merge commit against its first parent, which a
    # depth-1 checkout leaves out.
    if not re.match(r"uses: actions/checkout@v4(?:[ \t]+(?:#.*)?)?$", checkout.splitlines()[0]):
        problems.append("the first step is not the checkout")
    if not sets_fetch_depth_2(checkout):
        problems.append("the checkout does not set fetch-depth: 2")
    if not re.search(r"^        id: need(?:[ \t]+(?:#.*)?)?$", steps[1], re.MULTILINE):
        problems.append("the second step is not the need step")
    later = steps[2:]
    if len(later) <= 5:
        problems.append("the job lost its benchmark steps")
    for step in later:
        name = step.splitlines()[0]
        gate = re.search(r"^        if: (.+)$", step, re.MULTILINE)
        if gate is None or "steps.need.outputs.run == 'true'" not in gate.group(1):
            problems.append(f"{name} does not wait for the need step")
    return problems


def isolated_env(home: pathlib.Path, **extra: str) -> dict[str, str]:
    """An environment for git that keeps out the user's and the system's git
    config and every GIT_* variable, such as a hook's GIT_DIR, as the other
    git-based tests in this repository do. `home` must be an empty folder the
    test owns: git still reads $HOME/.config/git/ignore."""
    return {
        "PATH": os.environ["PATH"],
        "HOME": str(home),
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        **extra,
    }


def git(repo: pathlib.Path, *args: str) -> None:
    """Runs git in `repo` with the empty home its test made next to it."""
    home = repo.parent / "home"
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, env=isolated_env(home))


class ShellBenchmarkWorkflowTests(unittest.TestCase):
    """pr.yml runs bench-shell-overhead on every pull request and push to main."""

    def test_pr_runs_both_shell_overhead_benchmarks_and_enforces_budgets(self) -> None:
        job = workflow_jobs(BENCH_WORKFLOW.read_text(encoding="utf-8"))["bench-shell-overhead"]
        self.assertIn("needs: build", job)
        self.assertIn("benchmarks/shell_command_overhead.py --binary ./zig-out/bin/fx", job)
        self.assertIn("--with-mcp", job)
        self.assertIn("Enforce shell command overhead budget", job)
        self.assertIn("Enforce shell command overhead budget (with MCP)", job)
        self.assertIn("shell-command-overhead-${{ github.sha }}", job)
        self.assertIn("shell-command-overhead-with-mcp-${{ github.sha }}", job)


SCRIPT_TIMEOUT_S = 60

# Exits before its first request, the way a crashed fx does.
FX_THAT_EXITS = "import sys\nsys.exit(3)\n"

# Keeps running until it is killed.
FX_THAT_WAITS = "import time\ntime.sleep(600)\n"


def fake_fx(folder: pathlib.Path, source: str) -> pathlib.Path:
    binary = folder / "fake-fx"
    binary.write_text(f"#!{sys.executable}\n{source}")
    binary.chmod(0o755)
    return binary


def open_fd_count() -> int:
    return len(os.listdir("/dev/fd"))


def run_script(*flags: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(MODULE_PATH), *flags], capture_output=True, text=True, timeout=SCRIPT_TIMEOUT_S)


def run_main(*flags: str) -> int:
    from unittest import mock

    with mock.patch.object(sys, "argv", [str(MODULE_PATH), *flags]), mock.patch("builtins.print"):
        return shell_command_overhead.main()


class ShellCommandOverheadUsageTests(unittest.TestCase):
    def test_an_existing_output_folder_is_a_usage_error(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            result = run_script("--binary", str(binary), "--output", folder)
            self.assertEqual(result.returncode, 2)
            self.assertIn(f"error: --output {folder} already exists", result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_flags_out_of_range_are_usage_errors(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            for flag, value in (("--calls", "0"), ("--rc-delay", "-1"), ("--rc-delay", "nan"), ("--rc-delay", "inf"), ("--timeout", "0")):
                with self.subTest(flag=flag, value=value):
                    result = run_script("--binary", str(binary), "--output", f"{folder}/out", flag, value)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(f"error: {flag} must", result.stderr)
                    self.assertFalse((pathlib.Path(folder) / "out").exists())


class ShellCommandOverheadCleanupTests(unittest.TestCase):
    def test_a_failed_run_closes_the_fixture_server_and_stops_its_thread(self) -> None:
        import http.server
        import threading
        from unittest import mock

        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            before, threads = open_fd_count(), set(threading.enumerate())
            real_close = http.server.ThreadingHTTPServer.server_close
            with mock.patch.object(http.server.ThreadingHTTPServer, "server_close", autospec=True, side_effect=real_close) as server_close:
                self.assertEqual(run_main("--binary", str(binary), "--output", f"{folder}/out", "--calls", "1", "--rc-delay", "0"), 1)
            self.assertEqual(server_close.call_count, 1)
            self.assertEqual(open_fd_count(), before)
            self.assertEqual(set(threading.enumerate()) - threads, set())
            self.assertEqual(json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text())["code"], 3)

    def test_a_binary_that_cannot_run_stops_the_fixture(self) -> None:
        import threading

        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            binary.chmod(0o644)
            before, threads = open_fd_count(), set(threading.enumerate())
            with self.assertRaises(PermissionError):
                run_main("--binary", str(binary), "--output", f"{folder}/out", "--calls", "1", "--rc-delay", "0")
            self.assertEqual(set(threading.enumerate()) - threads, set())
            self.assertEqual(open_fd_count(), before)

    def test_an_interrupt_kills_and_reaps_fx_and_stops_the_fixture(self) -> None:
        # fx runs in its own session, so Ctrl+C reaches only the benchmark,
        # which must kill fx itself.
        import signal
        import threading
        from unittest import mock

        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_WAITS)
            spawned: list[subprocess.Popen] = []
            before, threads = open_fd_count(), set(threading.enumerate())
            real_wait = subprocess.Popen.wait

            def interrupt_the_first_timed_wait(proc, timeout=None):
                if timeout is None:
                    return real_wait(proc)
                spawned.append(proc)
                raise KeyboardInterrupt()

            try:
                with mock.patch.object(subprocess.Popen, "wait", interrupt_the_first_timed_wait):
                    with self.assertRaises(KeyboardInterrupt):
                        run_main("--binary", str(binary), "--output", f"{folder}/out", "--calls", "1", "--rc-delay", "0")
                self.assertEqual(len(spawned), 1)
                self.assertEqual(spawned[0].returncode, -signal.SIGKILL)
                self.assertEqual(set(threading.enumerate()) - threads, set())
                self.assertEqual(open_fd_count(), before)
            finally:
                for proc in spawned:
                    if proc.returncode is None:
                        proc.kill()
                        real_wait(proc)

    def test_a_timeout_survives_an_fx_group_that_is_already_gone(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_WAITS)
            with mock.patch.object(os, "killpg", side_effect=ProcessLookupError):
                code = run_main("--binary", str(binary), "--output", f"{folder}/out", "--calls", "1", "--rc-delay", "0", "--timeout", "1")
            self.assertEqual(code, 1)
            report = json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text())
            self.assertEqual((report["code"], report["timed_out"]), (-9, True))


if __name__ == "__main__":
    unittest.main()
