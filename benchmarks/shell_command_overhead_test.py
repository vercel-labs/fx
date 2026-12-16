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
BENCH_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "bench.yml"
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


class NeedStepScriptTests(unittest.TestCase):
    def test_the_script_path_survives_a_checkout_path_with_a_space(self) -> None:
        global REPO_ROOT
        saved = REPO_ROOT
        REPO_ROOT = pathlib.Path("/tmp/a checkout/fx")
        try:
            script = need_step_script()
        finally:
            REPO_ROOT = saved
        self.assertIn("base=\"$('/tmp/a checkout/fx/scripts/ci-diff-base.sh')\"", script)


class ShellBenchmarkFilterTests(unittest.TestCase):
    """Runs the workflow's own filter step on a pull request merge commit."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.script = self.root / "need.sh"
        self.script.write_text(need_step_script(), encoding="utf-8")
        self.home = self.root / "home"
        self.home.mkdir()
        self.base = self.root / "base"
        self.base.mkdir()
        git(self.base, "init", "-q", "-b", "main")
        git(self.base, "config", "core.quotePath", "true")
        for path in ("src/core/execution/run.zig", "docs/guide.md", "build.zig"):
            (self.base / path).parent.mkdir(parents=True, exist_ok=True)
            (self.base / path).write_text("base\n", encoding="utf-8")
        git(self.base, "add", "-A")
        git(self.base, "commit", "-q", "-m", "base")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def decide(self, change, event: str = "pull_request") -> tuple[int, str, str]:
        """Makes `change` on a branch, merges it like GitHub's pull request
        merge commit, and runs the step there."""
        git(self.base, "checkout", "-q", "-B", "change", "main")
        change(self.base)
        git(self.base, "add", "-A")
        git(self.base, "commit", "-q", "--allow-empty", "-m", "change")
        git(self.base, "checkout", "-q", "--detach", "main")
        git(self.base, "merge", "-q", "--no-ff", "--no-edit", "change")
        output = self.root / "output"
        summary = self.root / "summary"
        output.write_text("", encoding="utf-8")
        summary.write_text("", encoding="utf-8")
        runner_temp = self.root / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        env = isolated_env(
            self.home,
            GITHUB_EVENT_NAME=event,
            GITHUB_OUTPUT=str(output),
            GITHUB_STEP_SUMMARY=str(summary),
            RUNNER_TEMP=str(runner_temp),
        )
        result = subprocess.run(
            ["bash", "-eo", "pipefail", str(self.script)],
            cwd=self.base,
            env=env,
            capture_output=True,
            text=True,
        )
        git(self.base, "checkout", "-q", "main")
        return result.returncode, output.read_text(encoding="utf-8"), summary.read_text(encoding="utf-8")

    def assert_decision(self, change, run: bool, event: str = "pull_request") -> None:
        code, output, _ = self.decide(change, event)
        self.assertEqual(0, code)
        self.assertEqual(f"run={'true' if run else 'false'}\n", output)

    @staticmethod
    def write(path: str):
        def change(repo: pathlib.Path) -> None:
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text("change\n", encoding="utf-8")

        return change

    def test_each_watched_path_runs_the_benchmark(self) -> None:
        for path in (
            "src/tools/shell/shell.zig",
            "src/core/execution/run.zig",
            "src/core/shell_command/command_effect.zig",
            "src/core/tooling/tool_runtime.zig",
            "src/core/tool_bridge/wire.zig",
            "src/core/mcp_host/mcp_call_client.zig",
            "benchmarks/shell_command_overhead.py",
            ".github/workflows/bench.yml",
            "scripts/ci-diff-base.sh",
            "build.zig",
            "build.zig.zon",
        ):
            with self.subTest(path):
                self.assert_decision(self.write(path), run=True)

    def test_every_file_the_job_runs_runs_the_benchmark(self) -> None:
        job = workflow_jobs(BENCH_WORKFLOW.read_text(encoding="utf-8"))["shell-command-overhead"]
        runs = files_job_runs(REPO_ROOT, job)
        # ci-diff-base.sh sources clean-git.sh beside it.
        self.assertIn("scripts/clean-git.sh", runs)
        self.assertIn("benchmarks/shell_command_overhead.py", runs)
        for path in sorted(runs):
            with self.subTest(path):
                self.assert_decision(self.write(path), run=True)

    def test_other_paths_skip_the_benchmark_and_say_why(self) -> None:
        for path in (
            "docs/guide.md",
            "src/core/mcp_host/host.zig",
            "src/tools/shell_other/x.zig",
            "docs/build.zig",
            "build.zig.bak",
            ".github/workflows/bench.yml.bak",
        ):
            with self.subTest(path):
                code, output, summary = self.decide(self.write(path))
                self.assertEqual(0, code)
                self.assertEqual("run=false\n", output)
                self.assertIn("runs on main after the merge", summary)

    def test_an_empty_change_skips_the_benchmark(self) -> None:
        self.assert_decision(lambda repo: None, run=False)

    def test_a_file_moved_out_of_watched_code_runs_the_benchmark(self) -> None:
        self.assert_decision(
            lambda repo: git(repo, "mv", "src/core/execution/run.zig", "docs/run.zig"),
            run=True,
        )

    def test_a_deleted_watched_file_runs_the_benchmark(self) -> None:
        self.assert_decision(lambda repo: git(repo, "rm", "-q", "src/core/execution/run.zig"), run=True)

    def test_paths_git_would_quote_still_match(self) -> None:
        for name in ("caf\u00e9-\u65e5\u672c.zig", "a\tb.zig", 'a"b.zig', "a\\b.zig", "a b.zig"):
            with self.subTest(name):
                self.assert_decision(self.write(f"src/tools/shell/{name}"), run=True)

    def test_a_merge_queue_run_without_its_event_fails_the_step(self) -> None:
        # A queue run diffs against the queue's base from the event, which
        # scripts/tests/test_merge_group_base.py checks; without it the step
        # must fail, not decide from the commit's first parent.
        code, output, _ = self.decide(self.write("src/tools/shell/shell.zig"), event="merge_group")
        self.assertNotEqual(0, code)
        self.assertEqual("", output)

    def test_events_other_than_pull_request_always_run(self) -> None:
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event):
                self.assert_decision(self.write("docs/guide.md"), run=True, event=event)

    def test_the_job_fetches_the_base_and_gates_every_later_step(self) -> None:
        self.assertEqual([], shell_job_problems(BENCH_WORKFLOW.read_text(encoding="utf-8")))

    def test_the_job_check_sees_a_commented_out_fetch_depth(self) -> None:
        workflow = BENCH_WORKFLOW.read_text(encoding="utf-8")
        start = workflow.index("  shell-command-overhead:\n")
        depth = workflow.index("fetch-depth: 2", start)
        broken = workflow[:depth] + "# fetch-depth: 2" + workflow[depth + len("fetch-depth: 2") :]
        self.assertIn("the checkout does not set fetch-depth: 2", shell_job_problems(broken))

    def test_the_job_check_accepts_a_comment_after_fetch_depth(self) -> None:
        workflow = BENCH_WORKFLOW.read_text(encoding="utf-8")
        start = workflow.index("  shell-command-overhead:\n")
        depth = workflow.index("fetch-depth: 2", start) + len("fetch-depth: 2")
        commented = workflow[:depth] + "  # the merge commit's first parent" + workflow[depth:]
        self.assertEqual([], shell_job_problems(commented))

    def test_the_depth_line_check_reads_one_line(self) -> None:
        checkout = "uses: actions/checkout@v4\n        with:\n          fetch-depth: {}\n        env:\n          X: y\n"
        self.assertTrue(sets_fetch_depth_2(checkout.format("2")))
        self.assertTrue(sets_fetch_depth_2(checkout.format("2   ")))
        self.assertTrue(sets_fetch_depth_2(checkout.format("2  # the merge commit's parent")))
        self.assertFalse(sets_fetch_depth_2(checkout.format("20")))
        self.assertFalse(sets_fetch_depth_2(checkout.format("1")))
        self.assertFalse(sets_fetch_depth_2(checkout.replace("fetch-depth: {}", "# fetch-depth: 2")))

    def test_the_job_check_sees_a_commented_out_checkout_or_need_step(self) -> None:
        self.assertIn(
            "the first step is not the checkout",
            shell_job_problems(self.edited_job("uses: actions/checkout@v4", "# uses: actions/checkout@v4")),
        )
        self.assertIn(
            "the second step is not the need step",
            shell_job_problems(self.edited_job("id: need", "# id: need")),
        )

    def test_the_step_checks_need_a_space_before_a_comment(self) -> None:
        # YAML reads "#" glued to a value as part of the value, not a comment.
        self.assertIn(
            "the first step is not the checkout",
            shell_job_problems(self.edited_job("uses: actions/checkout@v4", "uses: actions/checkout@v4#nospace")),
        )
        self.assertIn(
            "the second step is not the need step",
            shell_job_problems(self.edited_job("id: need", "id: need#nospace")),
        )
        self.assertEqual(
            [],
            shell_job_problems(self.edited_job("uses: actions/checkout@v4", "uses: actions/checkout@v4  # merge base")),
        )
        self.assertEqual([], shell_job_problems(self.edited_job("id: need", "id: need # decides the run")))

    @staticmethod
    def edited_job(old: str, new: str) -> str:
        """bench.yml with the first `old` in the Shell command overhead job
        replaced by `new`."""
        workflow = BENCH_WORKFLOW.read_text(encoding="utf-8")
        at = workflow.index(old, workflow.index("  shell-command-overhead:\n"))
        return workflow[:at] + new + workflow[at + len(old) :]

    def test_a_git_failure_stops_the_step_without_a_decision(self) -> None:
        clone = self.root / "shallow"
        subprocess.run(
            ["git", "clone", "-q", "--depth", "1", f"file://{self.base}", str(clone)],
            check=True,
            capture_output=True,
            env=isolated_env(self.home),
        )
        output = self.root / "shallow-output"
        output.write_text("", encoding="utf-8")
        runner_temp = self.root / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        env = isolated_env(
            self.home,
            GITHUB_EVENT_NAME="pull_request",
            GITHUB_OUTPUT=str(output),
            GITHUB_STEP_SUMMARY=str(self.root / "shallow-summary"),
            RUNNER_TEMP=str(runner_temp),
        )
        result = subprocess.run(
            ["bash", "-eo", "pipefail", str(self.script)],
            cwd=clone,
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("", output.read_text(encoding="utf-8"))


class ShellBenchmarkFilterIsolationTests(unittest.TestCase):
    """The filter tests run git, so the user's git config and a git hook's
    environment must not reach them."""

    def test_filter_tests_ignore_git_config_and_hook_environment(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            hostile = root / "gitconfig"
            hostile.write_text("[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = false\n", encoding="utf-8")
            outer = root / "outer"
            outer.mkdir()
            home = root / "home"
            home.mkdir()
            subprocess.run(["git", "init", "-q", str(outer)], check=True, capture_output=True, env=isolated_env(home))
            config = outer / ".git" / "config"
            before = config.read_text(encoding="utf-8")
            # tempfile puts temporary folders under TMPDIR, and git reads
            # $HOME/.config/git/ignore even with GIT_CONFIG_GLOBAL set.
            hostile_tmp = root / "tmp"
            (hostile_tmp / ".config" / "git").mkdir(parents=True)
            (hostile_tmp / ".config" / "git" / "ignore").write_text("*.zig\n*.py\n*.yml\n", encoding="utf-8")
            env = {
                **os.environ,
                "TMPDIR": str(hostile_tmp),
                "GIT_CONFIG_GLOBAL": str(hostile),
                "GIT_DIR": str(outer / ".git"),
                "GIT_WORK_TREE": str(outer),
            }
            prefix = "benchmarks.shell_command_overhead_test.ShellBenchmarkFilterTests."
            result = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "unittest",
                    prefix + "test_an_empty_change_skips_the_benchmark",
                    prefix + "test_each_watched_path_runs_the_benchmark",
                    prefix + "test_a_git_failure_stops_the_step_without_a_decision",
                ],
                cwd=REPO_ROOT,
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(0, result.returncode, result.stderr[-2000:])
            self.assertEqual(before, config.read_text(encoding="utf-8"))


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
        # The deep review of #6802: fx runs in its own session, so Ctrl+C
        # reaches only the benchmark, and fx was left running.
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
