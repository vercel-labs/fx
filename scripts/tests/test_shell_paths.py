"""Pins how shell scripts take a path that starts with -.

A script called by a relative path, or given a file, whose name starts with -
must still read it as a path: each command that takes such a path passes --.
For the shared TLC scripts under tests/tla/, a fake java stands in for TLC
and records how it was called.
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import threading
import time
import unittest

from scripts.tests.sigterm import default_sigterm_in_child

ROOT = pathlib.Path(__file__).resolve().parents[2]
TLA = ROOT / "tests" / "tla"

FAKE_JAVA = """#!/bin/sh
[ "$1" = -version ] && exit 0
pwd > "$FAKE_JAVA_LOG"
ls >> "$FAKE_JAVA_LOG"
printf '%s\\n' "$@" >> "$FAKE_JAVA_LOG"
echo "$FAKE_JAVA_SAYS"
"""


def wait_for_content(path: pathlib.Path, deadline: float) -> str:
    """Returns the file's text once it holds any, or "" at the deadline.

    A shell writer such as `echo 0 > file` creates the file empty and then
    writes it, so a reader waits for content, not for the file, as
    provider-fixture.sh does with [ -s ].
    """
    while time.monotonic() < deadline:
        if path.exists() and path.stat().st_size > 0:
            return path.read_text()
        time.sleep(0.02)
    return ""


class ShellPathTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        java_home = self.root / "jdk"
        (java_home / "bin").mkdir(parents=True)
        java = java_home / "bin" / "java"
        java.write_text(FAKE_JAVA)
        java.chmod(0o755)
        jar = self.root / "tla2tools.jar"
        jar.write_text("")
        self.log = self.root / "java.log"
        self.env = {
            **os.environ,
            "JAVA_HOME": str(java_home),
            "TLA2TOOLS_JAR": str(jar),
            "FAKE_JAVA_LOG": str(self.log),
            "FAKE_JAVA_SAYS": "",
            "TMPDIR": str(self.root),
        }

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_a_file_created_empty_is_read_once_it_holds_text(self) -> None:
        path = self.root / "status"

        def write_late() -> None:
            path.write_text("")
            time.sleep(0.3)
            path.write_text("0\n")

        writer = threading.Thread(target=write_late, daemon=True)
        writer.start()
        try:
            deadline = time.monotonic() + 10
            while not path.exists() and time.monotonic() < deadline:
                time.sleep(0.005)
            self.assertTrue(path.exists(), "the writer never created the file")
            self.assertEqual("0\n", wait_for_content(path, time.monotonic() + 10))
        finally:
            writer.join(timeout=10)

    def write(self, path: str, text: str = "") -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def test_run_tlc_reads_a_script_spec_and_config_whose_names_start_with_a_dash(self) -> None:
        for name in ("run-tlc.sh", "tlc.sh"):
            self.write(f"-tlc/lib/{name}", (TLA / "lib" / name).read_text())
        self.write("-model/Spec.tla", "---- MODULE Spec ----\n====\n")
        self.write("-model/Other.tla", "---- MODULE Other ----\n====\n")
        self.write("-model/-Spec.cfg", "INIT Init\n")
        result = subprocess.run(
            ["sh", "--", "-tlc/lib/run-tlc.sh", "-model/Spec.tla", "-model/-Spec.cfg"],
            cwd=self.root, env=self.env, capture_output=True, text=True,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        lines = self.log.read_text().splitlines()
        self.assertTrue(lines[0].endswith("/model"), lines)
        self.assertEqual(["-Spec.cfg", "Other.tla", "Spec.tla"], sorted(lines[1:4]))
        self.assertIn("-config\n-Spec.cfg\n", self.log.read_text())
        self.assertEqual("Spec.tla", lines[-1])

    def test_the_trace_check_reads_a_trace_whose_name_starts_with_a_dash(self) -> None:
        trace = TLA / "session_manager" / "trace"
        self.write("tla/lib/tlc.sh", (TLA / "lib" / "tlc.sh").read_text())
        for name in ("validate.sh", "to_tla.py"):
            self.write(f"tla/sm/trace/{name}", (trace / name).read_text())
        self.write("tla/sm/Spec.tla")
        self.write("tla/sm/trace/SpecTrace.tla")
        self.write("tla/sm/trace/SpecTrace.cfg")
        self.write("-trace.ndjson", '{"step": 1}\n')
        env = {**self.env, "FAKE_JAVA_SAYS": "Error: Invariant TraceIncomplete is violated."}
        result = subprocess.run(
            ["sh", "tla/sm/trace/validate.sh", "Spec", "-trace.ndjson"],
            cwd=self.root, env=env, capture_output=True, text=True,
        )
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("ACCEPTED: all 1 steps are a behavior of Spec", result.stdout)
        self.assertIn("TraceData.tla", self.log.read_text())

    def test_run_tlc_in_a_folder_named_dash_finds_its_own_folder(self) -> None:
        # dirname gives -, and cd -- - goes to $OLDPWD instead.
        for name in ("run-tlc.sh", "tlc.sh"):
            self.write(f"-/{name}", (TLA / "lib" / name).read_text())
        self.write("model/Spec.tla", "---- MODULE Spec ----\n====\n")
        self.write("model/Spec.cfg", "INIT Init\n")
        (self.root / "elsewhere").mkdir()
        result = subprocess.run(
            ["sh", "--", "-/run-tlc.sh", "model/Spec.tla", "model/Spec.cfg"],
            cwd=self.root, env={**self.env, "OLDPWD": str(self.root / "elsewhere")}, capture_output=True, text=True,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("Spec.tla", self.log.read_text().splitlines()[-1])

    def test_the_trace_check_reads_a_trace_in_a_folder_named_dash(self) -> None:
        trace = TLA / "session_manager" / "trace"
        self.write("tla/lib/tlc.sh", (TLA / "lib" / "tlc.sh").read_text())
        for name in ("validate.sh", "to_tla.py"):
            self.write(f"tla/sm/trace/{name}", (trace / name).read_text())
        self.write("tla/sm/Spec.tla")
        self.write("tla/sm/trace/SpecTrace.tla")
        self.write("tla/sm/trace/SpecTrace.cfg")
        self.write("-/trace.ndjson", '{"step": 1}\n')
        (self.root / "elsewhere").mkdir()
        env = {**self.env, "FAKE_JAVA_SAYS": "Error: Invariant TraceIncomplete is violated.", "OLDPWD": str(self.root / "elsewhere")}
        result = subprocess.run(
            ["sh", "tla/sm/trace/validate.sh", "Spec", "-/trace.ndjson"],
            cwd=self.root, env=env, capture_output=True, text=True,
        )
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("ACCEPTED: all 1 steps are a behavior of Spec", result.stdout)

    def test_the_sandbox_daemon_runs_a_job_in_a_folder_named_dash(self) -> None:
        # cd -- - goes to $OLDPWD, so the daemon must enter ./- for a job
        # whose cwd is -.
        spool = self.root / "spool"
        spool.mkdir()
        (self.root / "-").mkdir()
        (self.root / "elsewhere").mkdir()
        (spool / "job-1.cwd").write_text("-\n")
        (spool / "job-1.cmd").write_text("pwd > ../spool/job-1.out\n")
        errors = self.root / "daemon.err"
        with errors.open("w") as stderr:
            # The daemon stops on SIGTERM. Under an inherited `trap '' TERM`
            # it would ignore the signal, the wait below would time out, and
            # the daemon would run on.
            daemon = subprocess.Popen(
                ["sh", str(TLA / "drivers" / "sandbox" / "sandbox-daemon.sh"), str(spool)],
                cwd=self.root, env={**self.env, "OLDPWD": str(self.root / "elsewhere")},
                stdout=subprocess.DEVNULL, stderr=stderr, preexec_fn=default_sigterm_in_child,
            )
        try:
            status = wait_for_content(spool / "job-1.status", time.monotonic() + 20)
        finally:
            daemon.terminate()
            try:
                daemon.wait(timeout=10)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait(timeout=10)
                self.fail("sandbox-daemon.sh still ran 10 s after its SIGTERM")
        self.assertEqual("0", status.strip(), errors.read_text())
        self.assertEqual(os.path.realpath(self.root / "-"), os.path.realpath((spool / "job-1.out").read_text().strip()))

    def test_crash_reports_are_copied_into_a_folder_whose_name_starts_with_a_dash(self) -> None:
        reports = self.root / "home" / "Library" / "Logs" / "DiagnosticReports"
        reports.mkdir(parents=True)
        (reports / "fx-1.ips").write_text("report\n")
        (reports / "fx-2.crash").write_text("report\n")
        result = subprocess.run(
            ["sh", str(ROOT / "scripts" / "pgso" / "collect-crash-reports.sh"), "-reports"],
            cwd=self.root, env={**self.env, "HOME": str(self.root / "home")}, capture_output=True, text=True,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["fx-1.ips", "fx-2.crash"], sorted(p.name for p in (self.root / "-reports").iterdir()))


if __name__ == "__main__":
    unittest.main()
