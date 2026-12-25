from __future__ import annotations

import contextlib
import dataclasses
import io
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

from scripts.pgso.__main__ import (
    _runtime_versions,
    ensure_fresh_output,
    load_read_only_manifest,
    parse_args,
    run_command,
)
from scripts.pgso import macos, runner
from scripts.pgso.model import PgsoError
from scripts.pgso.pipeline import PipelinePaths
from scripts.pgso.runner import CommandResult


class PgsoCliTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(
            prefix="fx-pgso-cli-"
        )
        self.root = pathlib.Path(self.temporary_directory.name)

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def required_arguments(self, command: str = "all") -> list[str]:
        return [
            command,
            "--llvm-bin",
            "/opt/llvm/bin",
            "--output-dir",
            str(self.root / "output"),
        ]

    def test_all_command_exposes_the_production_defaults(self) -> None:
        arguments = parse_args(self.required_arguments())

        self.assertEqual("all", arguments.command)
        self.assertEqual("aarch64-macos", arguments.target)
        self.assertEqual("stable", arguments.update_channel)
        self.assertEqual(50, arguments.samples)
        self.assertGreater(arguments.timeout_seconds, 0)
        self.assertTrue(str(arguments.corpus).endswith("scripts/pgso/corpus.json"))
        self.assertEqual("bun", arguments.bun)
        self.assertEqual("hyperfine", arguments.hyperfine)

    def test_the_time_limit_is_some_seconds(self) -> None:
        # NaN and infinity are refused too.
        for limit in ("0", "-1", "nan", "inf"):
            with self.subTest(limit=limit), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parse_args([*self.required_arguments(), "--timeout-seconds", limit])

    def test_every_mutating_command_requires_toolchain_and_output(self) -> None:
        for command in ("build", "train", "all"):
            with self.subTest(command=command):
                with self.assertRaises(SystemExit):
                    parse_args([command])

    def test_unit_tests_command_takes_a_linux_target(self) -> None:
        arguments = parse_args([*self.required_arguments("unit-tests"), "--target", "x86_64-linux"])

        self.assertEqual("unit-tests", arguments.command)
        self.assertEqual("x86_64-linux", arguments.target)
        self.assertEqual("stable", arguments.update_channel)
        self.assertEqual("zig", arguments.zig)
        self.assertIsNone(arguments.shard)
        sharded = parse_args(
            [*self.required_arguments("unit-tests"), "--target", "aarch64-linux", "--shard", "2/3"]
        )
        self.assertEqual((2, 3), sharded.shard)
        for bad in ("0/3", "4/3", "bad"):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                parse_args(
                    [*self.required_arguments("unit-tests"), "--target", "aarch64-linux", "--shard", bad]
                )
        for huge_shard in ("1/" + "9" * 5000, "1/" + "9" * 4300, "1/" + "9" * 4300 + "a"):
            cli = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "scripts.pgso",
                    *self.required_arguments("unit-tests"),
                    "--target",
                    "aarch64-linux",
                    "--shard",
                    huge_shard,
                ],
                cwd=pathlib.Path(__file__).resolve().parents[3],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(2, cli.returncode, cli.stdout + cli.stderr)
            self.assertNotIn("Traceback", cli.stderr)
            self.assertIn("invalid --shard", cli.stderr)
            self.assertLess(len(cli.stderr), 512)
        for target in (None, "x86_64-macos"):
            with self.subTest(target=target), self.assertRaises(SystemExit):
                parse_args([*self.required_arguments("unit-tests"), *(("--target", target) if target else ())])

    def test_qualification_rejects_fewer_than_fifty_samples(self) -> None:
        for command in ("all",):
            with self.subTest(command=command):
                with self.assertRaises(SystemExit):
                    parse_args([*self.required_arguments(command), "--samples", "49"])

    def test_redundant_qualify_alias_is_not_exposed(self) -> None:
        with self.assertRaises(SystemExit):
            parse_args(self.required_arguments("qualify"))

    def test_fresh_output_rejects_nonempty_state(self) -> None:
        output = self.root / "output"
        output.mkdir()
        (output / "stale.profdata").write_bytes(b"stale")

        with self.assertRaisesRegex(PgsoError, "not empty"):
            ensure_fresh_output(output)

    def test_read_only_reporting_requires_an_existing_complete_manifest(self) -> None:
        output = self.root / "output"
        output.mkdir()
        manifest = output / "manifest.json"
        manifest.write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "status": "passed",
                    "stage": "complete",
                    "eligible": True,
                    "evidence": {
                        "identity": {},
                        "runtime": {},
                        "artifacts": {},
                        "profile": {},
                        "corpus": {},
                        "startup": [],
                        "heavy_workloads": [],
                        "interactive_workloads": [],
                    },
                }
            )
        )

        payload = load_read_only_manifest(output)

        self.assertTrue(payload["eligible"])
        self.assertEqual("passed", payload["status"])

    def test_read_only_reporting_refuses_a_manifest_that_is_not_utf_8(self) -> None:
        # UnicodeDecodeError is caught too, so `report` gives no traceback.
        output = self.root / "output"
        output.mkdir()
        (output / "manifest.json").write_bytes(b"\xff{}")

        with self.assertRaisesRegex(PgsoError, "could not read PGSO manifest: "):
            load_read_only_manifest(output)

    def test_read_only_reporting_rejects_failed_or_incomplete_evidence(self) -> None:
        output = self.root / "output"
        output.mkdir()
        (output / "manifest.json").write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "status": "failed",
                    "stage": "profile-use",
                    "eligible": False,
                }
            )
        )

        with self.assertRaisesRegex(PgsoError, "not eligible"):
            load_read_only_manifest(output)

    def test_driver_records_validation_failure_before_returning(self) -> None:
        arguments = parse_args(self.required_arguments())
        with mock.patch(
            "scripts.pgso.__main__.Toolchain.discover",
            side_effect=PgsoError("wrong LLVM version"),
        ):
            with self.assertRaisesRegex(PgsoError, "wrong LLVM version"):
                run_command(arguments)

        payload = json.loads(
            (arguments.output_dir / "manifest.json").read_text()
        )
        self.assertEqual("failed", payload["status"])
        self.assertEqual("validate", payload["stage"])
        self.assertFalse(payload["eligible"])
        self.assertEqual("wrong LLVM version", payload["error"])

    def test_driver_marks_the_manifest_failed_when_interrupted(self) -> None:
        arguments = parse_args(self.required_arguments())
        with mock.patch(
            "scripts.pgso.__main__.Toolchain.discover",
            side_effect=KeyboardInterrupt(),
        ):
            with self.assertRaises(KeyboardInterrupt):
                run_command(arguments)

        payload = json.loads(
            (arguments.output_dir / "manifest.json").read_text()
        )
        self.assertEqual("failed", payload["status"])
        self.assertEqual("validate", payload["stage"])
        self.assertFalse(payload["eligible"])

    def test_a_failure_the_manifest_cannot_record_stays_the_one_raised(self) -> None:
        # When recorder.fail cannot write the evidence manifest, the real
        # error, a KeyboardInterrupt or a SystemExit too, is raised with the
        # failed write as a note.
        import os
        import re

        from scripts.pgso import qualify
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        real_write = qualify.write_text_replacing

        def refused_failed_record(path, text, what):
            if '"status": "failed"' in text:
                raise PgsoError(f"could not write {what}: {path}: Permission denied")
            real_write(path, text, what)

        for name, error in (("PgsoError", PgsoError("wrong LLVM version")), ("KeyboardInterrupt", KeyboardInterrupt()), ("SystemExit", SystemExit(3))):
            with self.subTest(case=name):
                output = self.root / f"output-{name}"
                arguments = parse_args(self.required_arguments()[:-1] + [str(output)])
                discover = mock.patch("scripts.pgso.__main__.Toolchain.discover", side_effect=error)
                with mock.patch.object(qualify, "write_text_replacing", refused_failed_record), discover:
                    with self.assertRaises(type(error)) as raised:
                        run_command(arguments)
                self.assertIs(error, raised.exception)
                self.assertEqual(
                    [f"the evidence manifest could not record this failure: could not write evidence manifest: {output.resolve() / 'manifest.json'}: Permission denied"],
                    raised.exception.__notes__,
                )
                if name == "SystemExit":
                    self.assertEqual(3, raised.exception.code)
        output = self.root / "output-locked"
        arguments = parse_args(self.required_arguments()[:-1] + [str(output)])

        def lock_then_fail(*_args):
            os.chmod(output, 0o555)
            raise PgsoError("wrong LLVM version")

        try:
            with mock.patch("scripts.pgso.__main__.Toolchain.discover", side_effect=lock_then_fail), self.assertRaises(PgsoError) as raised:
                run_command(arguments)
            locked = mode_holds(lambda: (output / "probe").write_text(""))
        finally:
            os.chmod(output, 0o755)
        # Only this part needs a real folder at 555,
        # so only it is left out when this user can write there (root), and
        # the cases above stay reported as run.
        if locked:
            with self.subTest(case="a folder at 555"):
                self.assertEqual("wrong LLVM version", str(raised.exception))
                [note] = raised.exception.__notes__
                self.assertRegex(
                    note,
                    rf"^the evidence manifest could not record this failure: could not write evidence manifest: {re.escape(str(output.resolve()))}/\.manifest\.json\.[0-9a-f]+\.tmp: Permission denied$",
                )
                # The manifest still says what it said before the failure.
                self.assertEqual("running", json.loads((output / "manifest.json").read_text())["status"])

    def run_all_command(self, around=contextlib.nullcontext):
        """Runs the `all` command with every build step faked, inside
        `around()`. Returns the arguments, the manifest, the arguments the
        heavy measurement got, and the hyperfine it was given."""

        @dataclasses.dataclass(frozen=True)
        class ToolchainInfo:
            host_arch: str = "arm64"
            target: str = "aarch64-macos"
            zig_version: str = "0.17.0"
            llvm_version: str = "22.1.8"
            platform: object = macos

        @dataclasses.dataclass(frozen=True)
        class CorpusInfo:
            manifest_path: pathlib.Path
            manifest_sha256: str
            intentional_exclusions: tuple[str, ...] = ()

        @dataclasses.dataclass(frozen=True)
        class CorpusResult:
            merged_raw_profiles: int = 0

        @dataclasses.dataclass(frozen=True)
        class ArtifactInfo:
            preferred_headroom_met: bool = True

        @dataclasses.dataclass(frozen=True)
        class MetadataInfo:
            architecture: str = "arm64"
            min_macos: str = "15.0"
            signature_valid: bool = True

        @dataclasses.dataclass(frozen=True)
        class CandidateInfo:
            sha256: str
            artifact: ArtifactInfo
            metadata: MetadataInfo
            version_output: str = "0.0.9"

        arguments = parse_args(self.required_arguments())
        control = self.root / "control"
        control.write_bytes(b"control")
        hyperfine = self.root / "hyperfine"
        heavy_kwargs: list[dict[str, object]] = []

        def merge_profile(_toolchain, _profiles, output, _log):
            output.write_bytes(b"profile")
            return 0

        def write_profile_use_ir(
            _toolchain,
            paths,
            _sha,
            *,
            opt_size_functions,
            no_outline_functions,
            no_merge_functions=None,
            cold_rodata_exclude_functions=None,
        ):
            # macOS runs CLI startup exemption, passing startup_exempt and startup_order.
            self.assertEqual(paths.startup_exempt, opt_size_functions)
            self.assertEqual(paths.startup_order, no_outline_functions)
            self.assertIsNone(no_merge_functions)
            self.assertIsNone(cold_rodata_exclude_functions)
            paths.profile_use_ir.write_text("ir\n", encoding="utf-8")

        def link_candidate(_toolchain, paths):
            (paths.logs / "candidate-layout.json").write_text(
                json.dumps({"linker": "test"}),
                encoding="utf-8",
            )

        def capture_heavy(**kwargs):
            heavy_kwargs.append(kwargs)
            return ()

        def fake_run_corpus(*_args, **kwargs):
            startup_dir = kwargs.get("startup_profile_dir")
            for scenario in kwargs.get("startup_scenarios", ()):
                startup_dir.mkdir(parents=True, exist_ok=True)
                (startup_dir / f"{scenario}.profdata").write_bytes(b"prof")
            return CorpusResult()

        toolchain = ToolchainInfo()
        corpus = CorpusInfo(self.root / "corpus.json", "c" * 64)
        linked: dict[str, object] = {}
        candidate = CandidateInfo("d" * 64, ArtifactInfo(), MetadataInfo())
        with mock.patch.multiple(
            "scripts.pgso.__main__",
            Toolchain=mock.DEFAULT,
            _runtime_versions=mock.Mock(
                return_value=(self.root / "bun", hyperfine, {"runtime": "ok"})
            ),
            load_corpus=mock.Mock(return_value=corpus),
            _git_output=mock.Mock(side_effect=["a" * 40, ""]),
            build_control=mock.Mock(return_value=control),
            read_sha256=mock.Mock(return_value="s" * 64),
            emit_bitcode=mock.Mock(return_value="b" * 64),
            build_instrumented=mock.Mock(return_value=()),
            merge_profile_batch=mock.Mock(side_effect=merge_profile),
            profile_evidence=mock.Mock(return_value={}),
            run_corpus=mock.Mock(side_effect=fake_run_corpus),
            exempt_cold_startup_functions=mock.Mock(return_value={}),
            collect_no_merge_functions=mock.Mock(return_value=None),
            collect_cold_rodata_exclude_functions=mock.Mock(return_value=None),
            _profile_summary=mock.Mock(return_value={}),
            build_profile_linked_benchmarks=mock.Mock(return_value=linked),
            apply_profile=mock.Mock(side_effect=write_profile_use_ir),
            link_candidate=mock.Mock(side_effect=link_candidate),
            relink_profile_linked_benchmarks=mock.Mock(return_value=linked),
            verify_candidate=mock.Mock(return_value=candidate),
            profile_linked_benchmark_evidence=mock.Mock(return_value={}),
            run_behavior_corpus=mock.Mock(return_value=CorpusResult()),
            run_differential_corpus=mock.Mock(
                return_value=mock.Mock(status="passed", passed=1, failed=0, results=())
            ),
            measure_startup=mock.Mock(return_value=()),
            measure_heavy_workloads=mock.Mock(side_effect=capture_heavy),
            measure_interactive_workloads=mock.Mock(return_value=((), {})),
        ) as mocks, mock.patch.object(
            macos,
            "read_control_identity",
            return_value={"minimum_macos": "15.0"},
        ):
            mocks["Toolchain"].discover.return_value = toolchain
            with around():
                manifest_path = run_command(arguments)
        return arguments, manifest_path, heavy_kwargs, hyperfine

    def test_the_all_command_names_a_record_it_cannot_read(self) -> None:
        # The control binary and merged profile records, the profile-use IR,
        # and the candidate layout each give a named error, not a raw OSError.
        from scripts.pgso.tests.test_unreadable_paths import denied

        layout = PipelinePaths.create(self.root / "layout")
        output = (self.root / "output").resolve()

        def under_output(path: pathlib.Path) -> pathlib.Path:
            return output / path.relative_to(layout.root)

        control = self.root / "control"
        merged = under_output(layout.merged_profile)
        ir = under_output(layout.profile_use_ir)
        linker = under_output(layout.logs / "candidate-layout.json")
        for what, method, path in (
            ("control binary", "stat", control),
            ("merged profile", "stat", merged),
            ("production profile-use IR", "read_text", ir),
            ("candidate layout", "read_text", linker),
        ):
            with self.subTest(what=what):
                shutil.rmtree(output, ignore_errors=True)
                with self.assertRaises(PgsoError) as raised:
                    self.run_all_command(lambda: denied(method, path))
                self.assertEqual(f"could not read {what}: {path}: Permission denied", str(raised.exception))
                payload = json.loads((output / "manifest.json").read_text())
                self.assertEqual("failed", payload["status"])

    def test_all_command_supplies_hyperfine_to_heavy_measurement(self) -> None:
        arguments, manifest_path, heavy_kwargs, hyperfine = self.run_all_command()
        self.assertEqual(
            (arguments.output_dir / "manifest.json").resolve(),
            manifest_path.resolve(),
        )
        self.assertEqual(1, len(heavy_kwargs))
        self.assertIs(hyperfine, heavy_kwargs[0].get("hyperfine_binary"))
        payload = json.loads(manifest_path.read_text())
        self.assertEqual("passed", payload["status"])
        self.assertTrue(payload["eligible"])

    def test_runtime_validation_rejects_the_wrong_bun_version(self) -> None:
        arguments = parse_args(self.required_arguments())
        paths = PipelinePaths.create(self.root / "runtime-output")
        executable = self.root / "bun"
        executable.write_bytes(b"fake")
        executable.chmod(0o755)
        result = CommandResult(
            argv=(str(executable), "--version"),
            returncode=0,
            stdout="1.3.12\n",
            stderr="",
            elapsed_seconds=0.01,
        )

        with mock.patch(
            "scripts.pgso.__main__._resolve_runtime_executable",
            return_value=executable,
        ), mock.patch(
            "scripts.pgso.__main__.run_checked",
            return_value=result,
        ):
            with self.assertRaisesRegex(PgsoError, "requires Bun 1.3.14"):
                _runtime_versions(arguments, paths)

    def test_runtime_validation_rejects_the_wrong_hyperfine_version(self) -> None:
        arguments = parse_args(self.required_arguments())
        paths = PipelinePaths.create(self.root / "runtime-output")
        executables = {
            name: self.root / name for name in ("bun", "hyperfine", "tmux")
        }
        for executable in executables.values():
            executable.write_bytes(b"fake")
            executable.chmod(0o755)

        def resolve(_command, label):
            return executables[label.lower()]

        def fake_run(argv, **_kwargs):
            command = tuple(str(argument) for argument in argv)
            if command[0] == str(executables["bun"]):
                stdout = "1.3.14\n"
            elif command[0] == str(executables["hyperfine"]):
                stdout = "hyperfine 1.19.0\n"
            else:
                stdout = "tmux 3.6a\n"
            return CommandResult(command, 0, stdout, "", 0.01)

        with mock.patch(
            "scripts.pgso.__main__._resolve_runtime_executable",
            side_effect=resolve,
        ), mock.patch(
            "scripts.pgso.__main__.run_checked",
            side_effect=fake_run,
        ):
            with self.assertRaisesRegex(PgsoError, "requires Hyperfine 1.20.0"):
                _runtime_versions(arguments, paths)

    def run_seed(self, output, build_control, emit_bitcode) -> None:
        @dataclasses.dataclass(frozen=True)
        class ToolchainInfo:
            host_arch: str = "arm64"
            target: str = "aarch64-macos"
            zig_version: str = "0.17.1"
            llvm_version: str = "22.1.8"
            platform: object = macos

        @dataclasses.dataclass(frozen=True)
        class CorpusInfo:
            manifest_path: pathlib.Path
            manifest_sha256: str
            intentional_exclusions: tuple[str, ...] = ()

        arguments = parse_args([*self.required_arguments("build")[:-1], str(output)])
        with (
            mock.patch.multiple(
                "scripts.pgso.__main__",
                Toolchain=mock.DEFAULT,
                _runtime_versions=mock.Mock(return_value=(self.root / "bun", self.root / "hyperfine", {"runtime": "ok"})),
                load_corpus=mock.Mock(return_value=CorpusInfo(self.root / "corpus.json", "c" * 64)),
                _git_output=mock.Mock(side_effect=["a" * 40, ""]),
                build_control=mock.Mock(side_effect=build_control),
                emit_bitcode=mock.Mock(side_effect=emit_bitcode),
                build_instrumented=mock.Mock(return_value=()),
                merge_profile_batch=mock.Mock(side_effect=lambda _tc, _p, out, _log: out.write_bytes(b"prof") and 0),
                read_sha256=mock.Mock(return_value="s" * 64),
                profile_evidence=mock.Mock(return_value={}),
            ) as mocks,
            mock.patch.object(macos, "read_control_identity", return_value={"minimum_macos": "15.0"}),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            mocks["Toolchain"].discover.return_value = ToolchainInfo()
            run_command(arguments)

    def test_build_command_runs_control_and_bitcode_concurrently_when_opted_in(self) -> None:
        control = self.root / "control"
        control.write_bytes(b"control")
        for workers in (1, 2):
            with self.subTest(workers=workers), mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": str(workers)}):
                output = self.root / f"build-{workers}"
                barrier = threading.Barrier(workers, timeout=5)
                events: list[str] = []

                def build(*args):
                    events.append("control:start")
                    barrier.wait()
                    events.append("control:done")
                    return control

                def emit(*args):
                    events.append("bitcode:start")
                    barrier.wait()
                    events.append("bitcode:done")
                    return "b" * 64

                self.run_seed(output, build, emit)
                payload = json.loads((output / "manifest.json").read_text())
                self.assertEqual("passed", payload["status"])
                self.assertEqual("build-complete", payload["stage"])
                self.assertEqual(
                    ["validate", "validate", "control", "control", "bitcode", "bitcode", "instrumented", "instrumented", "build-complete"],
                    [entry["name"] for entry in payload["stages"]],
                )
                if workers == 1:
                    self.assertEqual(["control:start", "control:done", "bitcode:start", "bitcode:done"], events)
                else:
                    self.assertEqual({"control:start", "bitcode:start"}, set(events[:2]))

    def test_build_command_records_the_stage_of_the_reported_error(self) -> None:
        for failing in ("bitcode", "control", "both"):
            with self.subTest(failing=failing), mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "2"}):
                output = self.root / f"fail-{failing}"
                started = threading.Barrier(2, timeout=5)
                cancelled = threading.Event()

                def attempt(stage, *args):
                    started.wait()
                    if failing == stage or (failing == "both" and stage == "bitcode"):
                        raise PgsoError(f"{stage} failed")
                    self.assertTrue(runner._worker_cancel_event().wait(5))
                    if failing == "both":
                        raise PgsoError("control failed")
                    cancelled.set()
                    raise runner.PipelineCancelled("cancelled")

                with self.assertRaises(PgsoError) as raised:
                    self.run_seed(output, lambda *a: attempt("control"), lambda *a: attempt("bitcode"))
                payload = json.loads((output / "manifest.json").read_text())
                self.assertEqual("failed", payload["status"])
                self.assertEqual(f"{payload['stage']} failed", str(raised.exception))
                if failing != "both":
                    self.assertTrue(cancelled.is_set())
                    self.assertEqual(failing, payload["stage"])
                self.assertFalse(payload["eligible"])

    def test_help_documents_pgso_build_workers_and_invalid_value_fails_validation(self) -> None:
        from scripts.pgso.__main__ import _parser

        self.assertIn("PGSO_BUILD_WORKERS", _parser().format_help())
        arguments = parse_args(self.required_arguments("build"))
        with mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "0"}), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(PgsoError, "PGSO_BUILD_WORKERS"):
                run_command(arguments)
        payload = json.loads((arguments.output_dir / "manifest.json").read_text())
        self.assertEqual("failed", payload["status"])
        self.assertEqual("validate", payload["stage"])
        self.assertFalse(payload["eligible"])


if __name__ == "__main__":
    unittest.main()
