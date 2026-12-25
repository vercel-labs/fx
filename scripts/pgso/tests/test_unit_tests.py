from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

from scripts.pgso import linux, macos, unit_tests
from scripts.pgso.model import PgsoError
from scripts.pgso.pipeline import (
    FX_AARCH64_CODEGEN_FLAGS,
    FX_CODEGEN_FLAGS,
    PROFILE_PREPARATION_PASSES,
    ArtifactSpec,
    PipelinePaths,
    unoptimized_bitcode_argv,
    zig_build_argv,
)


class TransformedUnitTestsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="fx-pgso-unit-tests-")
        self.root = pathlib.Path(self.temporary_directory.name)
        self.paths = PipelinePaths.create(self.root / "run", selector=unit_tests.SELECTOR)

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def toolchain(self) -> types.SimpleNamespace:
        return types.SimpleNamespace(
            opt=self.root / "opt",
            llc=self.root / "llc",
            tools=linux.Tools(ld_lld=self.root / "ld.lld", readelf=self.root / "llvm-readelf"),
            platform=linux.ARM64,
            target=linux.ARM64.TARGET,
        )

    def write_executable(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text(f"#!{sys.executable}\n{body}\n")
        path.chmod(0o755)
        return path

    def run_tests_capturing_stdout(self, binary: pathlib.Path) -> tuple[dict[str, object], str]:
        """A retry that passes prints a workflow command. On the job's own stdout the
        runner would turn it into a real annotation, so the tests that retry read it here."""
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            summary = unit_tests.run_tests(binary, self.root, self.paths.logs / "unit-tests.json")
        return summary, stdout.getvalue()

    def test_the_unit_test_artifact_has_its_own_layout(self) -> None:
        self.assertEqual("fx-test", self.paths.control_binary.name)
        self.assertEqual("unit-tests.bc", self.paths.bitcode.name)
        self.assertEqual(("aarch64-linux", "x86_64-linux", "aarch64-macos"), unit_tests.TARGETS)

    def test_every_function_is_marked_minsize_and_cold_before_the_profile_use_passes(self) -> None:
        argv = unit_tests.optimize_argv(self.toolchain(), self.paths)

        self.assertEqual(
            (
                str(self.root / "opt"),
                "-force-attribute=minsize",
                "-force-attribute=cold",
                f"-passes=forceattrs,{PROFILE_PREPARATION_PASSES},default<O2>,mergefunc",
                str(self.paths.bitcode),
                "-o",
                str(self.paths.profile_use_base_bitcode),
            ),
            argv,
        )
        self.assertFalse(any("profile" in item for item in argv[1:4]))

    def test_x86_64_unit_test_flags_actually_run_machine_outliner_under_conservative_pgo(self) -> None:
        llvm_bin = pathlib.Path(os.environ.get("FX_PGSO_LLVM_BIN", "/opt/homebrew/opt/llvm@22/bin"))
        llvm_as = llvm_bin / "llvm-as"
        opt = llvm_bin / "opt"
        llc = llvm_bin / "llc"
        if not (llvm_as.is_file() and opt.is_file() and llc.is_file()):
            self.skipTest("pinned LLVM 22 tools are not installed")

        ir = (
            'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
            'target triple = "x86_64-unknown-linux-musl"\n'
            "declare void @sink(i64, i64, i64, i64) noinline\n"
            + "".join(
                f"define i64 @f{i}(i64 %a, i64 %b) noinline {{\n"
                "  %x = add i64 %a, 11\n"
                "  %y = mul i64 %x, 3\n"
                "  %z = xor i64 %y, %b\n"
                "  %w = sub i64 %z, 7\n"
                "  call void @sink(i64 %x, i64 %y, i64 %z, i64 %w)\n"
                f"  %r = add i64 %w, {i}\n"
                "  ret i64 %r\n"
                "}\n"
                for i in range(1, 5)
            )
        )
        ll_path = self.root / "x86_outliner.ll"
        ll_path.write_text(ir, encoding="utf-8")
        self.paths.bitcode.parent.mkdir(parents=True, exist_ok=True)
        self.paths.profile_use_base_bitcode.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([str(llvm_as), str(ll_path), "-o", str(self.paths.bitcode)], check=True)

        x86_toolchain = types.SimpleNamespace(
            opt=opt,
            llc=llc,
            tools=linux.Tools(ld_lld=self.root / "ld.lld", readelf=self.root / "llvm-readelf"),
            platform=linux.X86_64,
            target=linux.X86_64.TARGET,
        )
        subprocess.run(unit_tests.optimize_argv(x86_toolchain, self.paths), check=True)

        # Point object_argv at the optimized bitcode and emit text assembly so we can
        # verify MachineOutliner actually outlines under -enable-machine-outliner=conservative-pgo.
        self.paths.profile_use_bitcode.write_bytes(self.paths.profile_use_base_bitcode.read_bytes())
        asm_path = self.root / "x86_outliner.s"
        obj_argv = list(unit_tests.object_argv(x86_toolchain, self.paths))
        obj_argv[obj_argv.index("-filetype=obj")] = "-filetype=asm"
        obj_argv[-1] = str(asm_path)
        subprocess.run(obj_argv, check=True)

        asm = asm_path.read_text(encoding="utf-8")
        self.assertIn("OUTLINED_FUNCTION_", asm)
        self.assertIn("callq\tOUTLINED_FUNCTION_", asm)

    def test_the_object_uses_the_fx_candidate_code_generation(self) -> None:
        argv = unit_tests.object_argv(self.toolchain(), self.paths)

        self.assertEqual(
            (
                str(self.root / "llc"),
                "-filetype=obj",
                "-O=2",
                *FX_CODEGEN_FLAGS,
                *FX_AARCH64_CODEGEN_FLAGS,
                *linux.candidate_object_flags(PipelinePaths.create(self.root / "fx")),
                "-relocation-model=pic",
                str(self.paths.profile_use_bitcode),
                "-o",
                str(self.paths.profile_use_object),
            ),
            argv,
        )

    def test_the_link_reruns_the_recorded_control_link_with_the_transformed_object(self) -> None:
        crt = self.root / "rcrt1.o"
        crt.write_bytes(b"crt")
        record = {
            "argv": ["ld.lld", "-static", "-pie", str(crt), "/cache/test_zcu.o", "-o", "/cache/test"],
            "zig_object": "/cache/test_zcu.o",
            "inputs": {str(crt): linux.sha256_file(crt)},
        }
        (self.paths.logs / "control-link.json").write_text(json.dumps(record), encoding="utf-8")

        argv = unit_tests.link_argv(self.toolchain(), self.paths)

        self.assertEqual(
            [
                str(self.root / "ld.lld"), "-static", "-pie", str(crt), str(self.paths.profile_use_object),
                "--icf=safe", "-o", str(self.paths.candidate_binary),
            ],
            argv,
        )

    def test_unit_test_link_stderr_allows_only_rcrt1_addrsig_warning(self) -> None:
        unit_tests.check_link_stderr("")
        unit_tests.check_link_stderr(
            "ld.lld: warning: /tmp/ut/cache/global/o/abc/rcrt1.o: "
            "--icf=safe conservatively ignores SHT_LLVM_ADDRSIG [index 8] with sh_link=0 "
            "(likely created using objcopy or ld -r)\n"
        )
        with self.assertRaisesRegex(PgsoError, "unexpected unit test linker stderr"):
            unit_tests.check_link_stderr(
                "ld.lld: warning: /tmp/ut/cache/global/o/abc/crt1.o: "
                "--icf=safe conservatively ignores SHT_LLVM_ADDRSIG [index 7] with sh_link=0 "
                "(likely created using objcopy or ld -r)\n"
            )
        with self.assertRaisesRegex(PgsoError, "unexpected unit test linker stderr"):
            unit_tests.check_link_stderr("ld.lld: warning: other.o: something else\n")

    def test_summary_reads_the_runner_last_line(self) -> None:
        self.assertEqual(
            {"passed": 12, "skipped": 0, "failed": 0},
            unit_tests.parse_test_summary("1/12 a...OK\nAll 12 tests passed.\n"),
        )
        self.assertEqual(
            {"passed": 9, "skipped": 2, "failed": 1},
            unit_tests.parse_test_summary("All 3 tests passed.\n9 passed; 2 skipped; 1 failed.\n49 fuzz tests found.\n"),
        )
        with self.assertRaisesRegex(PgsoError, "no summary"):
            unit_tests.parse_test_summary("1/2 a...OK\n2/2 b...thread 1 panic: reached unreachable code\n")

    def test_a_size_pass_that_skips_the_tests_fails_the_step(self) -> None:
        def write(name: str, summary: dict[str, object]) -> None:
            log = {"stdout": json.dumps(summary) + "\n"}
            (self.paths.logs / f"{name}.json").write_text(json.dumps(log), encoding="utf-8")

        write("zero-fill-globals", {"pass": "zero-fill-globals", "zero_filled_globals": 3})
        write("compact-error-names", {"pass": "compact-error-names", "skipped": "no error name table"})

        self.assertEqual(3, unit_tests.require_pass_applied(self.paths, "zero-fill-globals")["zero_filled_globals"])
        with self.assertRaisesRegex(PgsoError, "compact-error-names skipped the unit tests: no error name table"):
            unit_tests.require_pass_applied(self.paths, "compact-error-names")

    def test_a_size_pass_log_that_cannot_be_read_fails_the_step(self) -> None:
        logs = {
            "not-json-stdout": json.dumps({"stdout": "not json"}),
            "not-json-log": "{broken",
            "no-stdout": json.dumps({"stderr": ""}),
            "list-summary": json.dumps({"stdout": "[1, 2]"}),
        }
        for name, text in logs.items():
            (self.paths.logs / f"{name}.json").write_text(text, encoding="utf-8")
        for name in (*logs, "missing"):
            with self.subTest(name), self.assertRaisesRegex(PgsoError, f"^{name} (left no summary|printed a summary)"):
                unit_tests.require_pass_applied(self.paths, name)

    def test_tests_run_from_the_repository_root_with_an_open_stdin(self) -> None:
        repo = self.root / "repo"
        repo.mkdir()
        binary = self.write_executable(
            "fx-test",
            "import os, select, stat, sys\n"
            f"assert os.getcwd() == {str(repo.resolve())!r}\n"
            "assert stat.S_ISFIFO(os.fstat(0).st_mode)\n"
            "assert not select.select([0], [], [], 0)[0], 'stdin is at end of file'\n"
            "sys.stderr.write('1/2 a...OK\\n2/2 b...SKIP\\n1 passed; 1 skipped; 0 failed.\\n')",
        )

        summary = unit_tests.run_tests(binary, repo, self.paths.logs / "unit-tests.json")

        self.assertEqual({"passed": 1, "skipped": 1, "failed": 0, "retried": False}, summary)
        self.assertEqual("passed", json.loads((self.paths.logs / "unit-tests.json").read_text())["status"])

    def test_failed_tests_names_each_failure_and_the_test_that_never_finished(self) -> None:
        output = (
            "1/5 a...OK\n"
            "2/5 b...FAIL (TestExpectedEqual)\n"
            "3/5 c...some output\nFAIL (TestUnexpectedResult)\n"
            "4/5 d...more output\nOK\n"
            "5/5 e...thread 1 panic: attempt to use null value\n"
        )

        self.assertEqual(["b", "c", "e"], unit_tests.failed_tests(output))
        self.assertEqual([], unit_tests.failed_tests("1/1 a...OK\nAll 1 tests passed.\n"))

    def test_a_run_that_passes_only_on_retry_keeps_the_first_failure(self) -> None:
        marker = self.root / "first-run-done"
        binary = self.write_executable(
            "fx-test",
            "import os, pathlib, sys\n"
            f"marker = pathlib.Path({str(marker)!r})\n"
            "if not marker.exists():\n"
            "    marker.touch()\n"
            "    sys.stderr.write('1/2 a...OK\\n2/2 b...thread 1 panic: reached unreachable code\\n')\n"
            "    os.abort()\n"
            "sys.stderr.write('1/2 a...OK\\n2/2 b...OK\\nAll 2 tests passed.\\n')",
        )

        summary, stdout = self.run_tests_capturing_stdout(binary)

        self.assertIn("::warning title=Unit tests passed only on retry::b", stdout.splitlines())
        self.assertEqual(2, summary["passed"])
        self.assertTrue(summary["retried"])
        self.assertEqual(["b"], summary["first_attempt"]["failed_tests"])
        self.assertIn("exit code -6", summary["first_attempt"]["error"])
        first = json.loads((self.paths.logs / "unit-tests.json").read_text())
        retry = json.loads((self.paths.logs / "unit-tests-retry.json").read_text())
        self.assertEqual(("failed", "passed"), (first["status"], retry["status"]))
        self.assertIn("reached unreachable code", first["stderr"])

    def test_the_retry_warning_shows_a_test_name_escaped_on_one_line(self) -> None:
        # The names come from the run's stderr, so the annotation escapes them.
        marker = self.root / "first-run-done"
        binary = self.write_executable(
            "fx-test",
            "import os, pathlib, sys\n"
            f"marker = pathlib.Path({str(marker)!r})\n"
            "if not marker.exists():\n"
            "    marker.touch()\n"
            "    sys.stderr.write('1/2 a...OK\\n2/2 b\\x1b[2J\\u202ec...FAIL (TestExpectedEqual)\\n1 passed; 0 skipped; 1 failed.\\n')\n"
            "    sys.exit(1)\n"
            "sys.stderr.write('1/2 a...OK\\n2/2 b...OK\\nAll 2 tests passed.\\n')",
        )

        summary, stdout = self.run_tests_capturing_stdout(binary)

        self.assertTrue(summary["retried"])
        self.assertIn("::warning title=Unit tests passed only on retry::b\\x1b[2J\\u202ec", stdout.splitlines())
        self.assertNotIn("\x1b", stdout)
        self.assertNotIn("\u202e", stdout)

    def test_the_retry_warning_shows_the_first_error_escaped_when_no_test_name_was_read(self) -> None:
        # With no failed test names, the warning shows the first run's error,
        # which names outside text, such as a path.
        from unittest import mock

        runs = [PgsoError("fx-test\x1b[2J ended\nearly \u202epath ##[add-mask]x"), {"passed": 2, "skipped": 0, "failed": 0}]

        def run_once(*_args: object) -> dict[str, int]:
            outcome = runs.pop(0)
            if isinstance(outcome, PgsoError):
                raise outcome
            return outcome

        stdout = io.StringIO()
        with mock.patch.object(unit_tests, "_run_once", run_once), contextlib.redirect_stdout(stdout):
            summary = unit_tests.run_tests(self.root / "fx-test", self.root, self.paths.logs / "unit-tests.json")

        self.assertTrue(summary["retried"])
        self.assertEqual([], summary["first_attempt"]["failed_tests"])
        warnings = [line for line in stdout.getvalue().splitlines() if line.startswith("::warning")]
        self.assertEqual(["::warning title=Unit tests passed only on retry::fx-test\\x1b[2J ended\\x0aearly \\u202epath ##\\x5badd-mask]x"], warnings)
        for raw in ("\x1b", "\u202e"):
            self.assertNotIn(raw, stdout.getvalue())

    def test_a_test_run_that_fails_twice_keeps_both_runs_notes(self) -> None:
        # The error made from both runs' text keeps their notes.
        from unittest import mock

        runs = []
        for message, note in (("first run ended", "first note"), ("retry ended", "retry note")):
            error = PgsoError(message)
            error.add_note(note)
            runs.append(error)

        def run_once(*_args: object) -> dict[str, int]:
            raise runs.pop(0)

        with mock.patch.object(unit_tests, "_run_once", run_once), self.assertRaises(PgsoError) as raised:
            unit_tests.run_tests(self.root / "fx-test", self.root, self.paths.logs / "unit-tests.json")
        self.assertIn("unit tests failed twice: first run ended, failed", str(raised.exception))
        # The notes go with the error once, not also in its message.
        self.assertNotIn("first note", str(raised.exception))
        self.assertEqual(["first note", "retry note"], raised.exception.__notes__)

    def test_a_run_that_passes_on_retry_keeps_the_first_errors_notes(self) -> None:
        # The summary and the warning keep the first run's notes, not only
        # str(error).
        from unittest import mock

        first = PgsoError("first run ended")
        first.add_note("the first run's log /tmp/u.json could not be removed")
        runs = [first, {"passed": 2, "skipped": 0, "failed": 0}]

        def run_once(*_args: object) -> dict[str, int]:
            outcome = runs.pop(0)
            if isinstance(outcome, PgsoError):
                raise outcome
            return outcome

        stdout = io.StringIO()
        with mock.patch.object(unit_tests, "_run_once", run_once), contextlib.redirect_stdout(stdout):
            summary = unit_tests.run_tests(self.root / "fx-test", self.root, self.paths.logs / "unit-tests.json")
        self.assertEqual("first run ended\nthe first run's log /tmp/u.json could not be removed", summary["first_attempt"]["error"])
        warnings = [line for line in stdout.getvalue().splitlines() if line.startswith("::warning")]
        self.assertEqual(["::warning title=Unit tests passed only on retry::first run ended\\x0athe first run's log /tmp/u.json could not be removed"], warnings)

    def test_a_retry_warning_with_test_names_keeps_the_first_errors_notes(self) -> None:
        # When the first run names its failed tests, the warning shows the
        # names and the first error's notes.
        from unittest import mock

        first = PgsoError("first run ended")
        first.add_note("the first run's log /tmp/u.json could not be removed")
        runs = [first, {"passed": 2, "skipped": 0, "failed": 0}]

        def run_once(*_args: object) -> dict[str, int]:
            outcome = runs.pop(0)
            if isinstance(outcome, PgsoError):
                raise outcome
            return outcome

        stdout = io.StringIO()
        with (
            mock.patch.object(unit_tests, "_run_once", run_once),
            mock.patch.object(unit_tests, "failed_tests", return_value=["b", "c"]),
            contextlib.redirect_stdout(stdout),
        ):
            summary = unit_tests.run_tests(self.root / "fx-test", self.root, self.paths.logs / "unit-tests.json")
        self.assertEqual(["b", "c"], summary["first_attempt"]["failed_tests"])
        warnings = [line for line in stdout.getvalue().splitlines() if line.startswith("::warning")]
        self.assertEqual(["::warning title=Unit tests passed only on retry::b, c\\x0athe first run's log /tmp/u.json could not be removed"], warnings)

    def test_cancelled_unit_test_run_is_never_retried_into_a_pass(self) -> None:
        from unittest import mock

        from scripts.pgso.runner import PipelineCancelled

        calls = 0

        def run_once(*_args: object) -> dict[str, int]:
            nonlocal calls
            calls += 1
            if calls == 1:
                raise PipelineCancelled("pipeline cancelled by SIGTERM")
            return {"passed": 2, "skipped": 0, "failed": 0}

        with mock.patch.object(unit_tests, "_run_once", run_once), self.assertRaises(PipelineCancelled):
            unit_tests.run_tests(self.root / "fx-test", self.root, self.paths.logs / "unit-tests.json")
        self.assertEqual(1, calls)

    def test_the_first_run_log_keeps_every_test_of_a_long_run(self) -> None:
        marker = self.root / "first-run-done"
        binary = self.write_executable(
            "fx-test",
            "import pathlib, sys\n"
            f"marker = pathlib.Path({str(marker)!r})\n"
            "lines = [f'{i}/16000 test number {i} with a long enough name to fill the log...OK' for i in range(1, 16001)]\n"
            "if not marker.exists():\n"
            "    marker.touch()\n"
            "    lines[1] = '2/16000 an early test...FAIL (TestExpectedEqual)'\n"
            "    sys.stderr.write('\\n'.join(lines) + '\\n15999 passed; 0 skipped; 1 failed.\\n')\n"
            "    sys.exit(1)\n"
            "sys.stderr.write('\\n'.join(lines) + '\\nAll 16000 tests passed.\\n')",
        )

        summary, stdout = self.run_tests_capturing_stdout(binary)

        self.assertIn("::warning title=Unit tests passed only on retry::an early test", stdout.splitlines())
        first = json.loads((self.paths.logs / "unit-tests.json").read_text())
        self.assertGreater(first["stderr_total_chars"], 1024 * 1024)
        self.assertFalse(first["stderr_truncated"])
        self.assertEqual(["an early test"], summary["first_attempt"]["failed_tests"])

    def test_a_failed_or_crashed_test_run_fails_the_step(self) -> None:
        failed = self.write_executable("failed", "import sys\nsys.stderr.write('0 passed; 0 skipped; 1 failed.\\n')")
        with self.assertRaisesRegex(PgsoError, "did not all pass"):
            unit_tests.run_tests(failed, self.root, self.paths.logs / "failed.json")
        crashed = self.write_executable("crashed", "import os\nos.abort()")
        with self.assertRaisesRegex(PgsoError, "failed twice: command failed with exit code -6") as raised:
            unit_tests.run_tests(crashed, self.root, self.paths.logs / "crashed.json")
        self.assertTrue((self.paths.logs / "crashed-retry.json").is_file())
        self.assertIn(f"logs: {self.paths.logs / 'crashed.json'} and {self.paths.logs / 'crashed-retry.json'}", str(raised.exception))

    def test_the_step_refuses_an_unsupported_target(self) -> None:
        toolchain = types.SimpleNamespace(target="x86_64-macos", platform=macos)
        with self.assertRaisesRegex(PgsoError, "do not support target"):
            unit_tests.transformed_unit_tests(toolchain, self.root, self.root / "output")
        self.assertFalse((self.root / "output").exists())

    def test_differential_unit_tests_pass_on_parity_and_fail_on_divergence(self) -> None:
        ctrl = self.write_executable(
            "ctrl-pass",
            "import sys\nsys.stderr.write('1/2 alpha...OK\\n2/2 beta...OK\\nAll 2 tests passed.\\n')",
        )
        cand_ok = self.write_executable(
            "cand-pass",
            "import sys\nsys.stderr.write('1/2 alpha...OK\\n2/2 beta...OK\\nAll 2 tests passed.\\n')",
        )
        res = unit_tests.run_differential_tests(ctrl, cand_ok, self.root, self.paths.logs, target="aarch64-linux", shard=(1, 3))
        self.assertEqual(2, res["passed"])
        self.assertEqual(0, res["mismatches"])

        cand_fail = self.write_executable(
            "cand-fail",
            "import sys\nsys.stderr.write('1/2 alpha...OK\\n2/2 beta...FAIL (WrongValue)\\n1 passed; 0 skipped; 1 failed.\\n')\nsys.exit(1)",
        )
        with self.assertRaisesRegex(PgsoError, "diverged from ReleaseSafe control"):
            unit_tests.run_differential_tests(ctrl, cand_fail, self.root, self.paths.logs, target="aarch64-linux", shard=(1, 3))
        diff_doc = json.loads((self.paths.logs / "unit-tests-diff.json").read_text(encoding="utf-8"))
        self.assertEqual("failed", diff_doc["status"])
        self.assertTrue(any(m["test_name"] == "beta" and m["control"] == "OK" and m["candidate"] == "FAIL" for m in diff_doc["mismatches"]))

        cand_skip = self.write_executable(
            "cand-skip",
            "import sys\nsys.stderr.write('1/2 alpha...OK\\n2/2 beta...SKIP\\n1 passed; 1 skipped; 0 failed.\\n')",
        )
        with self.assertRaisesRegex(PgsoError, "diverged from ReleaseSafe control"):
            unit_tests.run_differential_tests(ctrl, cand_skip, self.root, self.paths.logs, target="aarch64-macos", shard=(2, 3))

    def test_the_outliner_runs_on_four_parts_and_never_on_the_whole_test_module(self) -> None:
        crt = self.root / "rcrt1.o"
        crt.write_bytes(b"crt")
        record = {
            "argv": ["ld.lld", "-static", "-pie", str(crt), "/cache/test_zcu.o", "-o", "/cache/test"],
            "zig_object": "/cache/test_zcu.o",
            "inputs": {str(crt): linux.sha256_file(crt)},
        }
        (self.paths.logs / "control-link.json").write_text(json.dumps(record), encoding="utf-8")

        actions = self.root / "actions"
        opt = self.write_executable(
            "opt",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("opt " + " ".join(sys.argv[1:]) + "\\n")
if "-disable-output" in sys.argv:
    assert "-passes=verify" in sys.argv
    sys.exit(0)
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"BC\\xc0\\xdeopt")""",
        )
        llvm_split = self.write_executable(
            "llvm-split",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("llvm-split " + " ".join(sys.argv[1:]) + "\\n")
count = int(sys.argv[sys.argv.index("-j") + 1])
prefix = sys.argv[sys.argv.index("-o") + 1]
for index in range(count):
    pathlib.Path(f"{{prefix}}{{index}}").write_bytes(f"BC\\xc0\\xdepart{{index}}".encode())""",
        )
        llvm_link = self.write_executable(
            "llvm-link",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("llvm-link " + " ".join(sys.argv[1:]) + "\\n")
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"BC\\xc0\\xdelinked")""",
        )
        llvm_nm = self.write_executable(
            "llvm-nm",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("llvm-nm\\n")
sys.stdout.write("main T 0 10\\n")""",
        )
        ir_size = self.write_executable(
            "ir_size.py",
            f"""import json, pathlib, sys
args = sys.argv[3:]
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("ir_size " + " ".join(args) + "\\n")
i = 0
while i < len(args) and args[i].startswith("--"):
    i += 2 if args[i] in ("--codec", "--mode", "--functions", "--exclude-functions", "--min-bytes", "--max-helper-bytes", "--min-helper-uses", "--max-chunk-bytes") else 1
cmd = args[i] if i < len(args) else ""
if cmd == "dropped-outputs":
    print(json.dumps({{"callers": [], "instances": [], "outlined_functions": 3}}))
elif cmd == "check-outlined":
    print("{{}}")
else:
    pathlib.Path(args[-1]).write_bytes(b"BC\\xc0\\xdeir")
    summary = {{"pass": cmd}}
    if cmd == "zeroext-i16":
        summary.update(functions=1, calls=2)
    print(json.dumps(summary))""",
        )
        llc = self.write_executable(
            "llc",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("llc " + " ".join(sys.argv[1:]) + "\\n")
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"obj")""",
        )
        ld_lld = self.write_executable(
            "ld.lld",
            f"""import pathlib, sys
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("ld.lld " + " ".join(sys.argv[1:]) + "\\n")
sys.stderr.write(
    "ld.lld: warning: /cache/rcrt1.o: --icf=safe conservatively ignores "
    "SHT_LLVM_ADDRSIG [index 8] with sh_link=0 (likely created using objcopy or ld -r)\\n"
)
pathlib.Path(sys.argv[sys.argv.index("-o") + 1]).write_bytes(b"exe")""",
        )
        ir_merge_similar = self.write_executable(
            "ir_merge_similar.py",
            f"""import json, pathlib, sys
args = sys.argv[3:]
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("merge-similar-cold " + " ".join(args) + "\\n")
pathlib.Path(args[-1]).write_bytes(b"BC\\xc0\\xdemerged")
print(json.dumps({{"pass": "merge-similar-cold"}}))""",
        )
        ir_sret_error = self.write_executable(
            "ir_sret_error.py",
            f"""import json, pathlib, sys
args = sys.argv[3:]
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("sret-error-tag " + " ".join(args) + "\\n")
pathlib.Path(args[-1]).write_bytes(b"BC\\xc0\\xdesret")
print(json.dumps({{"pass": "sret-error-tag"}}))""",
        )
        ir_lifetime = self.write_executable(
            "ir_lifetime.py",
            f"""import json, pathlib, sys
args = sys.argv[3:]
with pathlib.Path({str(actions)!r}).open("a") as stream:
    stream.write("insert-lifetime " + " ".join(args) + "\\n")
pathlib.Path(args[-1]).write_bytes(b"BC\\xc0\\xdelifetime")
print(json.dumps({{"pass": "insert-lifetime"}}))""",
        )
        libllvm = self.root / "libLLVM.so"
        libllvm.write_bytes(b"libllvm")
        toolchain = types.SimpleNamespace(
            opt=opt,
            llc=llc,
            llvm_split=llvm_split,
            llvm_link=llvm_link,
            llvm_nm=llvm_nm,
            ir_size=ir_size,
            ir_merge_similar=ir_merge_similar,
            ir_sret_error=ir_sret_error,
            ir_lifetime=ir_lifetime,
            libllvm=libllvm,
            tools=linux.Tools(ld_lld=ld_lld, readelf=self.root / "llvm-readelf"),
            platform=linux.ARM64,
            target=linux.ARM64.TARGET,
        )
        self.paths.bitcode.write_bytes(b"BC\xc0\xdeunit-tests")

        passes = unit_tests.build_transformed(toolchain, self.paths)

        self.assertEqual({"pass": "sparse-constants"}, passes["sparse-constants"])
        self.assertEqual({"pass": "overlay-constants"}, passes["overlay-constants"])
        self.assertEqual({"pass": "zero-fill-globals"}, passes["zero-fill-globals"])
        self.assertEqual({"pass": "compact-error-names"}, passes["compact-error-names"])
        self.assertEqual({"pass": "tail-merge-strings"}, passes["tail-merge-strings"])
        self.assertEqual({"pass": "cold-memops"}, passes["cold-memops"])
        self.assertEqual({"pass": "merge-similar-cold"}, passes["merge-similar-cold"])
        self.assertEqual({"pass": "compress-cold-rodata"}, passes["compress-cold-rodata"])
        self.assertEqual({"pass": "overlay-pointer-constants"}, passes["overlay-pointer-constants"])
        self.assertEqual({"pass": "sret-error-tag"}, passes["sret-error-tag"])
        self.assertEqual({"pass": "insert-lifetime"}, passes["insert-lifetime"])
        self.assertEqual({"pass": "cold-frame-pointer"}, passes["cold-frame-pointer"])
        self.assertEqual({"pass": "cold-arm64-scheduling"}, passes["cold-arm64-scheduling"])
        self.assertIn("cold-frame-pointer", unit_tests.REQUIRED_PASSES)
        self.assertTrue(passes["zeroext-i16"]["applied"])
        lines = actions.read_text().splitlines()
        staged = next(line.split()[-1] for line in lines if line.startswith("ir_size zeroext-i16 "))
        self.assertIn(f"opt -passes=verify -disable-output {staged}", lines)
        self.assertIn(staged, next(line for line in lines if line.startswith("llc ")))
        self.assertTrue(any(line.startswith("ir_size tail-merge-strings ") for line in lines), lines)
        self.assertTrue(any(line.startswith("ir_size cold-memops ") for line in lines), lines)
        self.assertTrue(any(line.startswith("merge-similar-cold ") for line in lines), lines)
        self.assertTrue(any(line.startswith("ir_size --codec auto compress-cold-rodata ") for line in lines), lines)
        self.assertTrue(any(line.startswith("sret-error-tag ") for line in lines), lines)
        self.assertTrue(
            any(line.startswith("insert-lifetime ") and "--min-bytes 32" in line for line in lines),
            lines,
        )
        self.assertTrue(
            any(line.startswith("ld.lld ") and "--icf=safe" in line for line in lines),
            lines,
        )
        outlines = [line for line in lines if line.startswith("opt -passes=iroutliner ")]
        self.assertEqual(4, len(outlines), lines)
        base = self.paths.profile_use_base_bitcode
        widened = base.with_name(base.name + ".widened.bc")
        self.assertFalse(any(f"-passes=iroutliner {widened} " in line for line in outlines), outlines)
        split_parts = [base.with_name(f"{self.paths.binary_name}.split.{i}") for i in range(4)]
        outlined_parts = [base.with_name(f"{self.paths.binary_name}.outlined.{i}.bc") for i in range(4)]
        self.assertEqual(
            [f"opt -passes=iroutliner {part} -o {out}" for part, out in zip(split_parts, outlined_parts)],
            outlines,
        )
        splits = [line for line in lines if line.startswith("llvm-split ")]
        split_prefix = base.with_name(f"{self.paths.binary_name}.split.")
        self.assertEqual([f"llvm-split -j 4 -o {split_prefix} {widened}"], splits)
        checks = [line for line in lines if line.startswith("ir_size check-outlined ")]
        self.assertEqual([f"ir_size check-outlined {part}" for part in outlined_parts], checks)
        links = [line for line in lines if line.startswith("llvm-link ")]
        expected_link = "llvm-link " + " ".join(str(part) for part in outlined_parts) + f" -o {self.paths.outlined_bitcode}"
        self.assertEqual([expected_link], links)
        self.assertEqual(
            [True, True, True, True],
            [(self.paths.logs / f"outline-rounds-unit-tests-part-{i}.json").is_file() for i in range(4)],
        )

    def test_the_suffix_summary_names_the_unit_tests_and_keeps_the_fx_object_flags(self) -> None:
        self.paths.profile_use_bitcode.write_bytes(b"BC\xc0\xdeunit-tests")
        toolchain = types.SimpleNamespace(**vars(self.toolchain()), llvm_mc=self.root / "llvm-mc")
        llc_runs: list[tuple[str, ...]] = []

        def code_generation(argv: tuple[str, ...], **_kwargs: object) -> None:
            if argv[0] == str(toolchain.llc):
                llc_runs.append(tuple(argv))
            pathlib.Path(argv[-1]).write_bytes(b"object" if "-filetype=obj" in argv else b"asm\n")

        def local_step(argv: tuple[str, ...], **_kwargs: object) -> types.SimpleNamespace:
            if argv[0] == str(toolchain.opt):
                pathlib.Path(argv[-1]).write_text('target triple = "aarch64-unknown-linux-musl"\n')
            else:
                self.paths.candidate_binary.write_bytes(b"executable")
            return types.SimpleNamespace(stderr="", stderr_truncated=False)

        def rewrite(_in: pathlib.Path, out: pathlib.Path, **_kwargs: object) -> dict[str, object]:
            out.write_text("rewritten\n")
            return {"applied": True, "fallback": False, "rewritten_helpers": 1, "expected_cold_symbols": []}

        with (
            mock.patch("scripts.pgso.pipeline.run_checked", side_effect=code_generation),
            mock.patch.object(unit_tests, "run_checked", side_effect=local_step),
            mock.patch.object(unit_tests, "link_argv", return_value=["ld.lld"]),
            mock.patch("scripts.pgso.outliner_suffix.rewrite_assembly", side_effect=rewrite),
        ):
            unit_tests._link_transformed(toolchain, self.paths)

        summary = json.loads((self.paths.logs / "outliner-suffix.json").read_text())
        self.assertEqual(unit_tests.SELECTOR, summary["selector"])
        self.assertTrue(summary["applied"])
        self.assertEqual(1, len(llc_runs), llc_runs)
        for flag in ("-filetype=asm", "-relocation-model=pic", "-function-sections", *FX_CODEGEN_FLAGS):
            self.assertIn(flag, llc_runs[0])

    def test_parse_shard_accepts_one_based_specs_and_rejects_bad_values(self) -> None:
        self.assertEqual((1, 3), unit_tests.parse_shard("1/3"))
        self.assertEqual((3, 3), unit_tests.parse_shard("3/3"))
        self.assertEqual((1, 1), unit_tests.parse_shard("1/1"))
        for bad in (
            "",
            "0/3",
            "4/3",
            "1/0",
            "-1/3",
            "1",
            "a/3",
            "1/b",
            "1/2/3",
            "²/³",
            "①/③",
            "١/٣",
            "１/３",
            "1/10000",
            "1/" + "9" * 4300,
            "1/" + "9" * 5000,
            "9" * 5000 + "/1",
        ):
            with self.subTest(bad=bad if len(bad) < 40 else f"len={len(bad)}"), self.assertRaises(PgsoError):
                unit_tests.parse_shard(bad)

    def test_shard_filters_reject_stale_imports_and_partition_tests(self) -> None:
        repo = self.root / "repo"
        (repo / "src" / "alpha").mkdir(parents=True)
        (repo / "src" / "beta").mkdir(parents=True)
        (repo / "src" / "alpha" / "a.zig").write_text('test "a1" {}\n')
        (repo / "src" / "beta" / "b.zig").write_text('test "b1" {}\n')

        with self.assertRaisesRegex(PgsoError, "unit_test_files.zig"):
            unit_tests.shard_filters(repo, (1, 2))

        from scripts import unit_test_shards

        files = unit_test_shards.test_files(repo / "src")
        # The shards refuse a list with the answer `unit_test_shards check`
        # gives CI, the one rule both read.
        (repo / "src" / unit_test_shards.IMPORTS_FILE).write_text(unit_test_shards.imports_text({"alpha/a": 1}))
        answer = unit_test_shards.imports_problems(repo / "src")
        self.assertEqual(1, len(answer), answer)
        self.assertIn("leaves out 1 file(s)", answer[0])
        with self.assertRaises(PgsoError) as refused:
            unit_tests.shard_filters(repo, (1, 2))
        self.assertIn(answer[0], str(refused.exception))

        # Zig reads the imports in any order, so a complete list in another
        # order shards as the one `imports` writes does.
        generated = unit_test_shards.imports_text(files)
        reordered = generated.replace(
            '    _ = @import("alpha/a.zig");\n    _ = @import("beta/b.zig");\n',
            '    _ = @import("beta/b.zig");\n    _ = @import("alpha/a.zig");\n',
        )
        self.assertNotEqual(generated, reordered)
        (repo / "src" / unit_test_shards.IMPORTS_FILE).write_text(reordered)
        self.assertEqual([], unit_test_shards.imports_problems(repo / "src"))
        in_other_order = unit_tests.shard_filters(repo, (1, 2))

        (repo / "src" / unit_test_shards.IMPORTS_FILE).write_text(generated)
        self.assertEqual(in_other_order, unit_tests.shard_filters(repo, (1, 2)))

        first = unit_tests.shard_filters(repo, (1, 2))
        second = unit_tests.shard_filters(repo, (2, 2))
        self.assertEqual({"alpha.a.", "beta.b."}, set(first) | set(second))
        self.assertEqual(set(), set(first) & set(second))

    def test_shard_filters_weight_shards_from_unit_test_weights_and_cover_five_shards(self) -> None:
        from scripts import unit_test_shards

        repo = self.root / "weighted-repo"
        counts = {"heavy/a": 1, "heavy/b": 1, "light/c": 20, "light/d": 20, "light/e": 20, "light/f": 20}
        for namespace, count in counts.items():
            path = repo / "src" / f"{namespace}.zig"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("".join(f'test "case {i}" {{}}\n' for i in range(count)))
        files = unit_test_shards.test_files(repo / "src")
        (repo / "src" / unit_test_shards.IMPORTS_FILE).write_text(unit_test_shards.imports_text(files))
        (repo / "scripts").mkdir()
        weights_file = repo / "scripts" / unit_test_shards.WEIGHTS.name
        weights_file.write_text(json.dumps({"run_seconds": {"heavy/a": 200.0, "heavy/b": 150.0}}))

        shards = [unit_tests.shard_filters(repo, (index, 5)) for index in range(1, 6)]
        self.assertTrue(all(shards), shards)
        combined = [item for shard in shards for item in shard]
        self.assertEqual(6, len(combined))
        self.assertEqual({"heavy.a.", "heavy.b.", "light.c.", "light.d.", "light.e.", "light.f."}, set(combined))
        heavy_a_shard = next(shard for shard in shards if "heavy.a." in shard)
        self.assertNotIn("heavy.b.", heavy_a_shard)

        weights_file.write_text(json.dumps({"run_seconds": {"heavy/a": 200.0, "gone/mod": 10.0}}))
        with self.assertRaisesRegex(PgsoError, "unit test sharding check failed"):
            unit_tests.shard_filters(repo, (1, 5))

    def test_real_repo_five_shards_use_weights_without_omitted_or_empty_shards(self) -> None:
        from scripts import unit_test_shards

        repo_root = pathlib.Path(__file__).resolve().parents[3]
        names = unit_test_shards.test_names(repo_root / "src")
        files = {namespace: len(found) for namespace, found in names.items()}
        run_seconds = unit_test_shards.read_weights(repo_root / "scripts" / unit_test_shards.WEIGHTS.name)
        self.assertEqual([], unit_test_shards.weights_problems(files, run_seconds))
        self.assertEqual([], unit_test_shards.problems(files, 5, names, run_seconds))

        # Only run shard_filters on the real tree when src/unit_test_files.zig is current
        # (CI writes `imports` right before unit-tests; local checkouts match when clean).
        if not unit_test_shards.imports_problems(repo_root / "src", files):
            shards = [unit_tests.shard_filters(repo_root, (index, 5)) for index in range(1, 6)]
            self.assertTrue(all(shards))
            expected = [tuple(unit_test_shards.filters(files, index - 1, 5, run_seconds)) for index in range(1, 6)]
            self.assertEqual(expected, shards)

    def test_zig_build_argv_forwards_test_filters_to_install_test_and_pgso_ir(self) -> None:
        spec = ArtifactSpec(
            repo_root=self.root,
            target=linux.ARM64.TARGET,
            selector=unit_tests.SELECTOR,
            test_filters=("core.app.", "ui."),
        )
        tc = types.SimpleNamespace(zig=self.root / "zig")
        for emit_ir in (False, True):
            with self.subTest(emit_ir=emit_ir):
                argv = zig_build_argv(tc, spec, self.paths, emit_ir=emit_ir)
                self.assertIn("-Dtest-filter=core.app.", argv)
                self.assertIn("-Dtest-filter=ui.", argv)

        with self.assertRaisesRegex(PgsoError, "unit_tests"):
            ArtifactSpec(
                repo_root=self.root,
                target=linux.ARM64.TARGET,
                selector="fx",
                test_filters=("core.app.",),
            )
        for bad_filter in ("", "   "):
            with self.subTest(bad_filter=bad_filter), self.assertRaisesRegex(PgsoError, "empty"):
                ArtifactSpec(
                    repo_root=self.root,
                    target=linux.ARM64.TARGET,
                    selector=unit_tests.SELECTOR,
                    test_filters=(bad_filter,),
                )

        verbose = (
            "info(verbose): /opt/zig/zig test -Osafe --test-filter core.app. "
            "--test-filter ui. -femit-llvm-bc --listen=-\n"
        )
        rerun = unoptimized_bitcode_argv(verbose, self.paths.bitcode)
        self.assertIn("--test-filter", rerun)
        self.assertIn("core.app.", rerun)
        self.assertIn("ui.", rerun)
        self.assertIn("--test-no-exec", rerun)

    def test_transformed_unit_tests_forwards_shard_filters_to_both_builds_and_reports_shard(self) -> None:
        from unittest import mock
        from scripts import unit_test_shards

        repo = self.root / "repo"
        for folder in ("alpha", "beta", "gamma"):
            (repo / "src" / folder).mkdir(parents=True)
            (repo / "src" / folder / "mod.zig").write_text(f'test "{folder} works" {{}}\n')
        files = unit_test_shards.test_files(repo / "src")
        (repo / "src" / unit_test_shards.IMPORTS_FILE).write_text(unit_test_shards.imports_text(files))

        expected_filters = unit_tests.shard_filters(repo, (1, 3))
        self.assertEqual(1, len(expected_filters))

        toolchain = types.SimpleNamespace(
            zig=self.root / "zig",
            target=linux.ARM64.TARGET,
        )
        seen_build_argvs: list[tuple[str, ...]] = []

        def fake_build_control(tc: object, spec: ArtifactSpec, paths: PipelinePaths) -> None:
            seen_build_argvs.append(zig_build_argv(tc, spec, paths, emit_ir=False))

        def fake_emit_bitcode(tc: object, spec: ArtifactSpec, paths: PipelinePaths) -> None:
            seen_build_argvs.append(zig_build_argv(tc, spec, paths, emit_ir=True))

        with (
            mock.patch.object(unit_tests, "build_control", side_effect=fake_build_control),
            mock.patch.object(unit_tests, "emit_bitcode", side_effect=fake_emit_bitcode),
            mock.patch.object(unit_tests, "build_transformed", return_value={"zero-fill-globals": {}, "compact-error-names": {}}),
            mock.patch.object(
                unit_tests,
                "run_differential_tests",
                return_value={"passed": 1, "skipped": 0, "failed": 0, "retried": False, "differential_status": "passed", "mismatches": 0},
            ),
        ):
            summary = unit_tests.transformed_unit_tests(
                toolchain,
                repo,
                self.root / "sharded-out",
                shard=(1, 3),
            )

        self.assertEqual("1/3", summary["shard"])
        summary_file = self.root / "sharded-out" / "unit-summary.json"
        self.assertEqual(summary, json.loads(summary_file.read_text()))
        manifest_file = self.root / "sharded-out" / "manifest.json"
        manifest = json.loads(manifest_file.read_text())
        self.assertEqual("unit_tests", manifest["phase"])
        self.assertEqual("passed", manifest["status"])
        self.assertEqual("1/3", manifest["shard"])
        self.assertEqual(0, manifest["mismatches"])
        self.assertEqual("aarch64-linux", manifest["identity"]["target"])
        self.assertEqual("stable", manifest["identity"]["update_channel"])
        self.assertEqual(2, len(seen_build_argvs))
        for argv in seen_build_argvs:
            for item in expected_filters:
                self.assertIn(f"-Dtest-filter={item}", argv)
        self.assertIn("install-test", seen_build_argvs[0])
        self.assertIn("pgso-ir", seen_build_argvs[1])

    def test_stage_control_product_exe_copies_ir_fx_into_control_bin(self) -> None:
        paths = PipelinePaths.create(self.root / "stage-out", selector=unit_tests.SELECTOR)
        paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
        ir_fx = paths.ir_prefix / "bin" / "fx"
        ir_fx.parent.mkdir(parents=True, exist_ok=True)
        ir_fx.write_bytes(b"#!/bin/sh\necho fx\n")
        ir_fx.chmod(0o755)
        control_fx = paths.control_binary.parent / "fx"
        self.assertFalse(control_fx.exists())
        unit_tests._stage_control_product_exe(paths)
        self.assertTrue(control_fx.is_file())
        self.assertEqual(ir_fx.read_bytes(), control_fx.read_bytes())

    def test_transformed_unit_tests_runs_control_and_bitcode_in_parallel_when_workers_two(self) -> None:
        import threading
        from unittest import mock

        toolchain = types.SimpleNamespace(
            target=linux.ARM64.TARGET,
            zig=self.root / "zig",
            zig_version="0.17.1",
            llvm_version="22.1.8",
        )
        barrier = threading.Barrier(2, timeout=5)

        def fake_control(_tc: object, _spec: object, paths: PipelinePaths) -> pathlib.Path:
            barrier.wait()
            paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
            paths.control_binary.write_bytes(b"ctrl")
            return paths.control_binary

        def fake_bitcode(_tc: object, _spec: object, paths: PipelinePaths) -> str:
            barrier.wait()
            paths.bitcode.parent.mkdir(parents=True, exist_ok=True)
            paths.bitcode.write_bytes(b"BC\xc0\xde")
            return "0" * 64

        with (
            mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "2"}),
            mock.patch.object(unit_tests, "build_control", side_effect=fake_control),
            mock.patch.object(unit_tests, "emit_bitcode", side_effect=fake_bitcode),
            mock.patch.object(unit_tests, "build_transformed", return_value={"zero-fill-globals": {}}),
            mock.patch.object(
                unit_tests,
                "run_differential_tests",
                return_value={"passed": 5, "skipped": 0, "failed": 0, "retried": False, "differential_status": "passed", "mismatches": 0},
            ),
        ):
            summary = unit_tests.transformed_unit_tests(toolchain, self.root, self.root / "parallel-unit")
        self.assertEqual(5, summary["tests"]["passed"])

    def test_outline_in_parts_respects_build_workers_and_preserves_link_order(self) -> None:
        import threading
        from unittest import mock

        source = self.root / "in.bc"
        source.write_bytes(b"BC\xc0\xdein")
        output = self.root / "out.bc"
        toolchain = types.SimpleNamespace(
            llvm_split=self.root / "llvm-split",
            llvm_link=self.root / "llvm-link",
        )
        barrier = threading.Barrier(2, timeout=5)
        linked_parts: list[pathlib.Path] = []
        active = 0
        peak = 0
        lock = threading.Lock()

        def fake_run_checked(argv: tuple[str, ...], **_kwargs: object) -> object:
            cmd = pathlib.Path(argv[0]).name
            if cmd == "llvm-split":
                prefix = pathlib.Path(argv[argv.index("-o") + 1])
                for index in range(unit_tests.OUTLINE_PARTS):
                    prefix.with_name(f"{prefix.name}{index}").write_bytes(f"BC\xc0\xdepart{index}".encode())
            elif cmd == "llvm-link":
                out_path = pathlib.Path(argv[argv.index("-o") + 1])
                linked_parts.extend(pathlib.Path(item) for item in argv[1 : argv.index("-o")])
                out_path.write_bytes(b"BC\xc0\xdelinked")
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        def fake_outline(_tc: object, _paths: PipelinePaths, part: pathlib.Path, out_part: pathlib.Path, _name: str) -> None:
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            try:
                if part.name.endswith((".0", ".1")):
                    barrier.wait()
                out_part.write_bytes(part.read_bytes())
            finally:
                with lock:
                    active -= 1

        with (
            mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "2"}),
            mock.patch.object(unit_tests, "_rewrite_outliner_input", return_value=source),
            mock.patch.object(unit_tests, "run_checked", side_effect=fake_run_checked),
            mock.patch.object(unit_tests, "_outline_and_check", side_effect=fake_outline),
        ):
            unit_tests.outline_in_parts(toolchain, self.paths, source, output, "unit-tests")

        self.assertEqual(2, peak)
        self.assertEqual(
            [f"fx-test.outlined.{index}.bc" for index in range(unit_tests.OUTLINE_PARTS)],
            [part.name for part in linked_parts],
        )

    def test_real_repo_six_and_seven_shard_unions_match_every_named_test_exactly_once(self) -> None:
        from scripts import unit_test_shards

        repo_root = pathlib.Path(__file__).resolve().parents[3]
        names = unit_test_shards.test_names(repo_root / "src")
        files = {namespace: len(found) for namespace, found in names.items()}
        run_seconds = unit_test_shards.read_weights(repo_root / "scripts" / unit_test_shards.WEIGHTS.name)
        all_full_names = {
            unit_test_shards.test_name_prefix(namespace) + description
            for namespace, found in names.items()
            for description in found
        }
        self.assertGreater(len(all_full_names), 20_000)
        for shard_count in (6, 7):
            with self.subTest(shard_count=shard_count):
                self.assertEqual([], unit_test_shards.problems(files, shard_count, names, run_seconds))
                filter_sets = [
                    tuple(unit_test_shards.filters(files, index, shard_count, run_seconds))
                    for index in range(shard_count)
                ]
                seen: set[str] = set()
                for filters in filter_sets:
                    self.assertTrue(filters)
                    matched = {full for full in all_full_names if any(flt in full for flt in filters)}
                    self.assertTrue(matched)
                    self.assertEqual(set(), seen & matched)
                    seen |= matched
                self.assertEqual(all_full_names, seen)

    def test_required_passes_include_newly_added_and_target_specific_passes(self) -> None:
        for pass_name in (
            "sparse-constants",
            "overlay-constants",
            "overlay-pointer-constants",
            "sret-error-tag",
        ):
            self.assertIn(pass_name, unit_tests.REQUIRED_PASSES)
        self.assertIn("cold-arm64-scheduling", unit_tests.required_passes(linux.ARM64.TARGET))
        self.assertNotIn("cold-arm64-scheduling", unit_tests.required_passes(linux.X86_64.TARGET))
        self.assertNotIn("cold-arm64-scheduling", unit_tests.required_passes(macos.TARGET))

    def test_build_transformed_rejects_zeroext_i16_and_outliner_suffix_fallbacks(self) -> None:
        self.paths.bitcode.write_bytes(b"BC\xc0\xdeunit-tests")

        def run_stub(argv: tuple[str, ...], **_kwargs: object) -> types.SimpleNamespace:
            if "-o" in argv:
                pathlib.Path(argv[argv.index("-o") + 1]).write_bytes(b"BC\xc0\xdestub")
            return types.SimpleNamespace(stdout="", stderr="", stderr_truncated=False)

        def write_required_logs() -> None:
            for name in unit_tests.required_passes(linux.ARM64.TARGET):
                (self.paths.logs / f"{name}.json").write_text(
                    json.dumps({"stdout": json.dumps({"pass": name}) + "\n"}),
                    encoding="utf-8",
                )

        def fake_outline(_tc: object, _paths: PipelinePaths, _src: pathlib.Path, out: pathlib.Path, _name: str) -> None:
            out.write_bytes(b"BC\xc0\xdeoutlined")

        toolchain = types.SimpleNamespace(**vars(self.toolchain()), llvm_mc=self.root / "llvm-mc")
        base_patches = (
            mock.patch.object(unit_tests, "run_checked", side_effect=run_stub),
            mock.patch.object(unit_tests, "outline_in_parts", side_effect=fake_outline),
            mock.patch.object(
                unit_tests,
                "cleanup_outlined_ir_argv",
                return_value=(str(toolchain.opt), "-o", str(self.paths.profile_use_bitcode)),
            ),
            mock.patch.object(unit_tests, "rewrite_sparse_constants", side_effect=lambda *_a, **_k: write_required_logs()),
            mock.patch.object(unit_tests, "run_with_zeroext_i16", side_effect=lambda _tc, p, fn: fn(p)),
            mock.patch.object(unit_tests, "run_with_outliner_suffix_fallback", side_effect=lambda _p, fn: fn(True)),
            mock.patch.object(unit_tests, "_link_transformed"),
        )

        # zeroext-i16 fallback raises instead of passing silently.
        with contextlib.ExitStack() as stack:
            for patcher in base_patches:
                stack.enter_context(patcher)
            stack.enter_context(
                mock.patch.object(
                    unit_tests,
                    "zeroext_i16_evidence",
                    return_value={"fx": {"applied": False, "fallback": True, "fallback_reason": "verify failed"}},
                )
            )
            with self.assertRaisesRegex(PgsoError, "zeroext-i16 fell back on transformed unit tests: verify failed"):
                unit_tests.build_transformed(toolchain, self.paths)

        # outliner-suffix fallback raises instead of passing silently.
        (self.paths.logs / "outliner-suffix.json").write_text(
            json.dumps({"applied": False, "fallback": True, "fallback_reason": "llvm-mc failed"}),
            encoding="utf-8",
        )
        with contextlib.ExitStack() as stack:
            for patcher in base_patches:
                stack.enter_context(patcher)
            stack.enter_context(
                mock.patch.object(
                    unit_tests,
                    "zeroext_i16_evidence",
                    return_value={"fx": {"applied": True, "fallback": False}},
                )
            )
            with self.assertRaisesRegex(PgsoError, "outliner-suffix fell back on transformed unit tests: llvm-mc failed"):
                unit_tests.build_transformed(toolchain, self.paths)

        # When both apply, both summaries are returned.
        (self.paths.logs / "outliner-suffix.json").write_text(
            json.dumps({"applied": True, "fallback": False, "rewritten_helpers": 2}),
            encoding="utf-8",
        )
        with contextlib.ExitStack() as stack:
            for patcher in base_patches:
                stack.enter_context(patcher)
            stack.enter_context(
                mock.patch.object(
                    unit_tests,
                    "zeroext_i16_evidence",
                    return_value={"fx": {"applied": True, "fallback": False, "functions": 1}},
                )
            )
            passes = unit_tests.build_transformed(toolchain, self.paths)
        self.assertTrue(passes["outliner-suffix"]["applied"])
        self.assertEqual(2, passes["outliner-suffix"]["rewritten_helpers"])

    def test_readme_lists_every_required_pass(self) -> None:
        readme = (pathlib.Path(__file__).resolve().parents[1] / "README.md").read_text(encoding="utf-8")
        line = next(
            (entry for entry in readme.splitlines() if "skips the module, so none of those passes" in entry),
            "",
        )
        self.assertTrue(line, "expected REQUIRED_PASSES sentence in scripts/pgso/README.md")
        for pass_name in unit_tests.REQUIRED_PASSES:
            with self.subTest(pass_name=pass_name):
                self.assertIn(f"`{pass_name}`", line)

    def test_required_passes_include_insert_lifetime(self) -> None:
        self.assertIn("insert-lifetime", unit_tests.REQUIRED_PASSES)


if __name__ == "__main__":
    unittest.main()
