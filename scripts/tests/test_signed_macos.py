import json
import os
import pathlib
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts.compare_signed_macos import compare_payloads, main, measurement_record, run, signature_layout
from scripts.pgso.qualify import MeasurementResult, compare_samples


def fixture(signature_size: int) -> bytes:
    payload = b"the same payload"
    header = struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 2, 88, 0, 0)
    segment = struct.pack(
        "<II16sQQQQiiII", 0x19, 72, b"__LINKEDIT", 0, 4096,
        120, len(payload) + signature_size, 1, 1, 0, 0,
    )
    signature = struct.pack("<4I", 0x1D, 16, 120 + len(payload), signature_size)
    return header + segment + signature + payload + bytes(signature_size)


class SignedMacosComparisonTests(unittest.TestCase):
    def test_status_calibration_compares_identical_control_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            control, candidate, output = root / "control", root / "candidate", root / "output"
            control.write_bytes(fixture(32))
            candidate.write_bytes(fixture(16))
            details = "Identifier=com.vercel.fx TeamIdentifier=JW6Y669B67 flags=0x10000(runtime) Timestamp=fixture Page size=4096 Page size=16384"
            with mock.patch("sys.argv", ["compare_signed_macos", "--control", str(control), "--candidate", str(candidate), "--output", str(output), "--source-sha", "0" * 40]), \
                 mock.patch("scripts.compare_signed_macos.child_process.run", return_value=mock.Mock(stdout="fixture\n", stderr=details)), \
                 mock.patch("scripts.compare_signed_macos.platform.platform", return_value="fixture"), \
                 mock.patch("scripts.compare_signed_macos.measure_startup", return_value=()) as measure:
                main()
            self.assertEqual(3, measure.call_count)
            for index, call in enumerate(measure.call_args_list):
                args = call.kwargs
                self.assertEqual(5000, args["samples"])
                self.assertIs(False, args["retry_speed_failures"])
                self.assertEqual(("status",) if index == 2 else None, args["command_names"])
                self.assertEqual(control.read_bytes(), args["control_binary"].read_bytes())
                expected = control if index == 2 else candidate
                self.assertEqual(expected.read_bytes(), args["candidate_binary"].read_bytes())
                self.assertEqual(len(str(args["control_binary"])), len(str(args["candidate_binary"])))
            manifest = json.loads((output / "manifest.json").read_text())
            self.assertEqual(2, manifest["calibration"]["cohort"])
            self.assertFalse((output / "control").exists())
            self.assertFalse((output / "candidate").exists())

    def test_measurement_does_not_inherit_pgso_regression_allowance(self):
        control = (1.0,) * 100
        candidate = (1.07,) * 100
        comparison = compare_samples(control, candidate, minimum_samples=100)
        self.assertTrue(comparison.passed)
        result = MeasurementResult(
            name="startup-help", argv=("help",), requested_samples=100,
            control_samples=control, candidate_samples=candidate,
            control_failures=0, candidate_failures=0, errors=(),
            comparison=comparison, passed=True,
        )
        record = measurement_record(result)
        self.assertNotIn("passed", record)
        self.assertNotIn("passed", record["comparison"])
        self.assertEqual(control, record["control_samples"])
        self.assertEqual(candidate, record["candidate_samples"])
        self.assertAlmostEqual(0.07, record["comparison"]["p95_change"])

    def test_accepts_signature_only_size_changes(self):
        result = compare_payloads(fixture(32), fixture(16))
        self.assertEqual(16, result["saving_bytes"])
        self.assertEqual([120, 136], result["payload_range"])

    def test_rejects_changed_application_payload(self):
        changed = bytearray(fixture(16))
        changed[120] ^= 1
        with self.assertRaisesRegex(ValueError, "payload changed"):
            compare_payloads(fixture(32), changed)

    def test_rejects_changed_non_signing_header(self):
        changed = bytearray(fixture(16))
        changed[24] ^= 1
        with self.assertRaisesRegex(ValueError, "header or payload changed"):
            compare_payloads(fixture(32), changed)

    def test_rejects_truncated_header_commands_and_signature(self):
        valid = fixture(32)
        for length in (0, 31, 40, 119, len(valid) - 1):
            with self.subTest(length=length):
                with self.assertRaises(ValueError):
                    signature_layout(valid[:length])

    def test_rejects_other_architectures(self):
        changed = bytearray(fixture(16))
        struct.pack_into("<I", changed, 4, 0x01000007)
        with self.assertRaisesRegex(ValueError, "thin arm64"):
            signature_layout(changed)

    def test_rejects_added_trailing_content(self):
        with self.assertRaisesRegex(ValueError, "trailing data"):
            compare_payloads(fixture(32), fixture(16) + b"extra")


class ToolFailureTests(unittest.TestCase):
    """A tool that fails or cannot start is a ValueError with its reason, and
    the script prints it without a traceback (the review of #4540)."""

    def test_a_reason_that_comes_as_bytes_is_kept(self) -> None:
        # The review of #4567: a call without text=True lost its reason.
        with self.assertRaisesRegex(ValueError, r"^sh failed with status 7: bytes-reason$"):
            run(["sh", "-c", "echo bytes-reason >&2; exit 7"], 5)
        failed = subprocess.CalledProcessError(1, ["codesign"], output=b"", stderr=b"bad \xff reason\n")
        with mock.patch("scripts.compare_signed_macos.child_process.run", side_effect=failed):
            with self.assertRaises(ValueError) as raised:
                run(["codesign", "--display"], 30)
        self.assertEqual("codesign failed with status 1: bad \udcff reason", str(raised.exception))


    def test_a_tool_that_exits_with_an_error_gives_its_status_and_reason(self) -> None:
        failed = subprocess.CalledProcessError(1, ["codesign"], output="", stderr="code object is not signed at all\n")
        with mock.patch("scripts.compare_signed_macos.child_process.run", side_effect=failed):
            with self.assertRaisesRegex(ValueError, r"^codesign failed with status 1: code object is not signed at all$"):
                run(["codesign", "--display"], 30, text=True)

    def test_a_tool_that_cannot_start_gives_the_reason(self) -> None:
        with mock.patch("scripts.compare_signed_macos.child_process.run", side_effect=FileNotFoundError(2, "No such file or directory")):
            with self.assertRaisesRegex(ValueError, r"^cannot run codesign: No such file or directory$"):
                run(["codesign", "--verify"], 60)

    def test_a_tool_that_runs_past_its_limit_gives_the_limit(self) -> None:
        late = subprocess.TimeoutExpired(["hyperfine", "--version"], 30)
        with mock.patch("scripts.compare_signed_macos.child_process.run", side_effect=late):
            with self.assertRaisesRegex(ValueError, r"^hyperfine did not finish in 30 s$"):
                run(["hyperfine", "--version"], 30, text=True)

    def test_the_script_prints_a_failure_without_a_traceback(self) -> None:
        repo = pathlib.Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            for name in ("control", "candidate"):
                (folder / name).write_bytes(b"x")
            # PATH holds no codesign, so the first check cannot start.
            result = subprocess.run(
                [sys.executable, "-B", "-m", "scripts.compare_signed_macos", "--control", str(folder / "control"),
                 "--candidate", str(folder / "candidate"), "--output", str(folder / "out"), "--source-sha", "0" * 40],
                cwd=repo, capture_output=True, text=True, env={**os.environ, "PATH": tmp}, timeout=60,
            )
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("compare_signed_macos: cannot run codesign: ", result.stderr)


# Fake tools first on PATH: a codesign that accepts both binaries, and a git,
# sysctl, and hyperfine that answer the manifest's queries.
FAKE_TOOLS = {
    "codesign": (
        'if [ "$1" = --display ]; then\n'
        "  echo 'Identifier=com.vercel.fx TeamIdentifier=JW6Y669B67 flags=0x10000(runtime) Timestamp=fixture Page size=4096 Page size=16384' >&2\n"
        "fi"
    ),
    "git": f"echo {'0' * 40}",
    "sysctl": "echo fixture-cpu",
    "hyperfine": "echo 'hyperfine 1.0.0'",
}


class EntryPointTests(unittest.TestCase):
    """The script's own run, with signed binaries a fake codesign accepts:
    each way it stops prints its reason, never a traceback (the gate of
    #4567)."""

    def run_script(self, folder: pathlib.Path, output: pathlib.Path) -> subprocess.CompletedProcess:
        tools = folder / "bin"
        tools.mkdir()
        for name, body in FAKE_TOOLS.items():
            (tools / name).write_text(f"#!/bin/sh\n{body}\n")
            (tools / name).chmod(0o755)
        # Mode 0644, as written: the startup measurement cannot run them.
        (folder / "control").write_bytes(fixture(32))
        (folder / "candidate").write_bytes(fixture(16))
        repo = pathlib.Path(__file__).resolve().parents[2]
        return subprocess.run(
            [sys.executable, "-B", "-m", "scripts.compare_signed_macos", "--control", str(folder / "control"),
             "--candidate", str(folder / "candidate"), "--output", str(output), "--source-sha", "0" * 40],
            cwd=repo, capture_output=True, text=True, timeout=60,
            env={**os.environ, "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}"},
        )

    def test_a_binary_the_measurement_cannot_start_gives_the_reason(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result = self.run_script(pathlib.Path(tmp), pathlib.Path(tmp) / "out")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertRegex(result.stderr, r"(?m)^compare_signed_macos: could not start command: .*Permission denied")

    def test_an_output_folder_that_exists_is_kept_and_named(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            output = pathlib.Path(tmp) / "out"
            output.mkdir()
            (output / "manifest.json").write_text("earlier run\n")
            result = self.run_script(pathlib.Path(tmp), output)
            kept = (output / "manifest.json").read_text()
            left = sorted(path.name for path in output.iterdir())
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(
            f"compare_signed_macos: {output} already exists; remove it or choose another --output\n", result.stderr
        )
        self.assertEqual(("earlier run\n", ["manifest.json"]), (kept, left))


if __name__ == "__main__":
    unittest.main()
