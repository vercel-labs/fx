"""Verify external dry-run bundles with disposable Ed25519 keys."""

from __future__ import annotations

import contextlib
import dataclasses
import hashlib
import io
import json
import os
import pathlib
import tempfile
import unittest
from unittest import mock

from scripts import check_stable, child_process, release_handoff, zig_text
from scripts.pgso import corpus as pgso_corpus
from scripts.pgso import linux, macos, model, qualify, toolchain
from scripts.pgso.pipeline import GENERATION_FLAGS
from scripts.release_handoff import ReleaseHandoffError

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_CORPUS = REPO_ROOT / "scripts" / "pgso" / "corpus.json"
TEST_COMMIT = "a" * 40
OTHER_COMMIT = "b" * 40
TEST_RUN_ID = 987654321
TEST_RUN_ATTEMPT = 1
TEST_SIGNER = "maintainer@example.com"
PROD_SIGNER = "release-production@example.com"
HANDOFF_FIELDS = {
    "schema_version", "signer", "github_run_id", "github_run_attempt", "commit_sha",
    "target", "mode", "manifest_sha256", "native_tests_sha256", "binary_sha256",
}
RECEIPT_EXTRA_FIELDS = {"signing_eligible", "binary_size_bytes", "corpus_manifest_sha256"}


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _generate_ed25519_keypair(directory: pathlib.Path, name: str = "id_ed25519") -> tuple[pathlib.Path, str]:
    key_path = directory / name
    child_process.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key_path)],
        env={"PATH": os.environ["PATH"]},
        timeout_s=30,
        text=True,
        check=True,
    )
    pub_line = key_path.with_suffix(".pub").read_text(encoding="utf-8").strip()
    return key_path, pub_line


def _sign_handoff(key_path: pathlib.Path, handoff_path: pathlib.Path) -> pathlib.Path:
    child_process.run(
        [
            "ssh-keygen",
            "-q",
            "-Y",
            "sign",
            "-f",
            str(key_path),
            "-n",
            release_handoff.SIGNATURE_NAMESPACE,
            str(handoff_path),
        ],
        env={"PATH": os.environ["PATH"]},
        timeout_s=30,
        text=True,
        check=True,
    )
    return handoff_path.with_name(f"{handoff_path.name}.sig")


def _build_measurement(name: str, samples: int, *, candidate_factor: float = 0.98, max_reg: float | None = None) -> dict[str, object]:
    control = [0.050 + (i % 5) * 0.0001 for i in range(samples)]
    candidate = [value * candidate_factor for value in control]
    regression = qualify.heavy_workload_maximum_regression(name) if max_reg is None else max_reg
    comparison = qualify.compare_samples(
        control,
        candidate,
        minimum_samples=samples,
        maximum_regression=regression,
    )
    return {
        "name": name,
        "argv": [],
        "requested_samples": samples,
        "control_samples": control,
        "candidate_samples": candidate,
        "control_failures": 0,
        "candidate_failures": 0,
        "errors": [],
        "comparison": dataclasses.asdict(comparison),
        "passed": comparison.passed,
        "first_attempt": None,
        "diagnostics": None,
        "first_attempt_diagnostics": None,
    }


def _build_manifest(
    target: str,
    binary_bytes: bytes,
    loaded_corpus: pgso_corpus.Corpus,
    *,
    commit_sha: str = TEST_COMMIT,
    update_channel: str = "stable",
) -> dict[str, object]:
    platform = macos if target == "aarch64-macos" else linux.X86_64
    binary_sha = _sha256_bytes(binary_bytes)
    artifact_size = model.size_gate(len(binary_bytes), platform.SIZE_CEILING_MIB)
    identity = model.BuildIdentity(
        source_sha=commit_sha,
        target=target,
        host_arch=platform.HOST_ARCH,
        zig_version=toolchain.REQUIRED_ZIG_VERSION,
        llvm_version=toolchain.REQUIRED_LLVM_VERSION,
        bitcode_sha256="1" * 64,
        corpus_sha256=loaded_corpus.manifest_sha256,
        update_channel=update_channel,
        generation_flags=GENERATION_FLAGS,
    )
    training_results = [
        {
            "name": scenario.name,
            "status": "passed",
            "elapsed_seconds": 0.25,
            "raw_profiles": scenario.profile_runs,
            "error": None,
        }
        for scenario in loaded_corpus.scenarios
    ]
    behavior_results = [
        {
            "name": scenario.name,
            "status": "passed",
            "elapsed_seconds": 0.50,
            "raw_profiles": 0,
            "error": None,
        }
        for scenario in loaded_corpus.candidate_scenarios
    ]
    merged_profiles = sum(item["raw_profiles"] for item in training_results)
    supplements = {
        plan.selector: {
            "profile_module": plan.profile_module,
            "merged_raw_profiles": 1,
            "mapped_compatible_functions": 1,
            "mapped_counter_total": 10,
            "normalized_counter_total": 10,
            "bitcode_sha256": "3" * 64,
            "benchmark_profile_sha256": "4" * 64,
            "candidate_profile_sha256": "5" * 64,
            "mapped_profile_sha256": "6" * 64,
            "control_sha256": "7" * 64,
            "candidate_sha256": "8" * 64,
            "supplement_sha256": "9" * 64,
            "functions": {f"core.{plan.selector}.run": "speed"},
            "benchmark_functions": {f"core.{plan.selector}.run": "speed"},
        }
        for plan in qualify.BENCHMARK_PLANS
    }
    startup = [
        _build_measurement(f"startup-{name}", qualify.TAIL_SAMPLES)
        for name, _argv in qualify.STARTUP_COMMANDS
    ]
    heavy = [
        _build_measurement(workload.name, plan.minimum_samples)
        for plan in qualify.BENCHMARK_PLANS
        for workload in plan.workloads
    ]
    return {
        "schema_version": 1,
        "command": "distributed",
        "status": "passed",
        "stage": "complete",
        "eligible": True,
        "error": None,
        "evidence": {
            "identity": dataclasses.asdict(identity),
            "runtime": {"host_arch": platform.HOST_ARCH},
            "artifacts": {
                "candidate": {
                    "sha256": binary_sha,
                    "size": dataclasses.asdict(artifact_size),
                    "version": zig_text.read(REPO_ROOT / "src/version.zig").split('pub const version = "')[1].split('"')[0],
                },
                "warnings": 0,
            },
            "profile": {
                "sha256": "2" * 64,
                "size_bytes": 4096,
                "merged_raw_profiles": merged_profiles,
                "supplements": supplements,
            },
            "corpus": {
                "manifest_path": "/Users/example/fx/scripts/pgso/corpus.json",
                "manifest_sha256": loaded_corpus.manifest_sha256,
                "intentional_exclusions": [
                    [name, reason] for name, reason in loaded_corpus.intentional_exclusions
                ],
                "training": {
                    "passed": len(training_results),
                    "skipped": 0,
                    "failed": 0,
                    "merged_raw_profiles": merged_profiles,
                    "results": training_results,
                },
                "candidate": {
                    "passed": len(behavior_results),
                    "skipped": 0,
                    "failed": 0,
                    "merged_raw_profiles": 0,
                    "results": behavior_results,
                },
            },
            "startup": startup,
            "heavy_workloads": heavy,
        },
    }


def _build_native_tests(
    target: str,
    *,
    commit_sha: str = TEST_COMMIT,
    zig_version: str = toolchain.REQUIRED_ZIG_VERSION,
    llvm_version: str = toolchain.REQUIRED_LLVM_VERSION,
) -> dict[str, object]:
    return {
        "schema_version": 1,
        "status": "passed",
        "target": target,
        "source_sha": commit_sha,
        "update_channel": "stable",
        "zig_version": zig_version,
        "llvm_version": llvm_version,
        "driver": "passed",
        "unit_shards": [1, 2, 3, 4, 5] if target == "x86_64-linux" else [],
    }


def _write_bundle(
    bundle_dir: pathlib.Path,
    *,
    target: str,
    key_path: pathlib.Path,
    loaded_corpus: pgso_corpus.Corpus,
    signer: str = TEST_SIGNER,
    run_id: int = TEST_RUN_ID,
    run_attempt: int = TEST_RUN_ATTEMPT,
    commit_sha: str = TEST_COMMIT,
    mode: str = "dry-run",
    binary_bytes: bytes | None = None,
    manifest_override: dict[str, object] | None = None,
    native_tests_override: dict[str, object] | None = None,
    handoff_override: dict[str, object] | None = None,
) -> pathlib.Path:
    bundle_dir.mkdir(parents=True, exist_ok=True)
    cand_dir = bundle_dir / "candidate"
    cand_dir.mkdir(exist_ok=True)
    raw_binary = b"\x7fELF-synthetic-fx-binary" if binary_bytes is None else binary_bytes
    binary_path = cand_dir / "fx"
    binary_path.write_bytes(raw_binary)
    binary_path.chmod(0o755)

    manifest = manifest_override
    if manifest is None:
        manifest = _build_manifest(target, raw_binary, loaded_corpus, commit_sha=commit_sha)
    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
    manifest_path = bundle_dir / "manifest.json"
    manifest_path.write_bytes(manifest_bytes)

    native_tests = native_tests_override
    if native_tests is None:
        native_tests = _build_native_tests(target, commit_sha=commit_sha)
    native_tests_bytes = (json.dumps(native_tests, indent=2, sort_keys=True) + "\n").encode("utf-8")
    native_tests_path = bundle_dir / "native-tests.json"
    native_tests_path.write_bytes(native_tests_bytes)

    handoff = {
        "schema_version": 1,
        "signer": signer,
        "github_run_id": run_id,
        "github_run_attempt": run_attempt,
        "commit_sha": commit_sha,
        "target": target,
        "mode": mode,
        "manifest_sha256": _sha256_bytes(manifest_bytes),
        "native_tests_sha256": _sha256_bytes(native_tests_bytes),
        "binary_sha256": _sha256_bytes(raw_binary),
    }
    if handoff_override is not None:
        handoff = handoff_override
    handoff_path = bundle_dir / "handoff.json"
    handoff_path.write_text(json.dumps(handoff, sort_keys=True, separators=(",", ":")) + "\n", encoding="utf-8")
    _sign_handoff(key_path, handoff_path)
    return bundle_dir


class ReleaseHandoffTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.corpus = pgso_corpus.load_corpus(DEFAULT_CORPUS, repo_root=REPO_ROOT)

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)
        self.key, pub = _generate_ed25519_keypair(self.root)
        self.allowed = self.root / "allowed_signers"
        self.allowed.write_text(f"{TEST_SIGNER} {pub}\n", encoding="utf-8")
        self.output = self.root / "out"
        self.dry_pub = pub
        self.production_key, self.production_pub = _generate_ed25519_keypair(self.root, "id_production")
        self.production = self.root / "production_signers"
        self.production.write_text(f"{PROD_SIGNER} {self.production_pub}\n", encoding="utf-8")

    def bundle(self, target="aarch64-macos", **overrides):
        args = dict(target=target, key_path=self.key, loaded_corpus=self.corpus)
        return _write_bundle(pathlib.Path(tempfile.mkdtemp(dir=self.root)), **(args | overrides))

    def stage(self, bundle, **overrides):
        args = dict(input_dir=bundle, output_dir=self.output, run_id=TEST_RUN_ID,
                    run_attempt=TEST_RUN_ATTEMPT, commit_sha=TEST_COMMIT, target="aarch64-macos",
                    mode="dry-run", allowed_signers=self.allowed, corpus_path=DEFAULT_CORPUS)
        return release_handoff.import_one(**(args | overrides))

    def reject(self, bundle, reason, **overrides):
        with self.assertRaisesRegex(ReleaseHandoffError, reason):
            self.stage(bundle, **overrides)
        self.assertFalse(self.output.exists())

    def stage_release(self, bundle, **overrides):
        args = dict(mode="release", allowed_signers=self.production)
        return self.stage(bundle, **(args | overrides))

    def reject_release(self, bundle, reason, **overrides):
        with self.assertRaisesRegex(ReleaseHandoffError, reason):
            self.stage_release(bundle, **overrides)
        self.assertFalse(self.output.exists())

    def cli_release(self, bundle, json_output=True, output=None):
        argv = ["import-one", "--input-dir", str(bundle), "--output-dir", str(output or self.output),
                "--run-id", str(TEST_RUN_ID), "--run-attempt", str(TEST_RUN_ATTEMPT),
                "--commit", TEST_COMMIT, "--target", "aarch64-macos", "--mode", "release",
                "--allowed-signers", str(self.production), "--corpus", str(DEFAULT_CORPUS)]
        return argv + (["--json"] if json_output else [])

    def cli(self, bundle, mode="dry-run"):
        return ["import-one", "--input-dir", str(bundle), "--output-dir", str(self.output),
                "--run-id", str(TEST_RUN_ID), "--run-attempt", str(TEST_RUN_ATTEMPT),
                "--commit", TEST_COMMIT, "--target", "aarch64-macos", "--mode", mode,
                "--allowed-signers", str(self.allowed), "--corpus", str(DEFAULT_CORPUS), "--json"]

    def test_valid_dry_runs_stage_exact_bytes_without_signing_authority(self):
        for target in ("aarch64-macos", "x86_64-linux"):
            with self.subTest(target=target):
                bundle = self.bundle(target)
                out = self.root / target
                out.mkdir()
                receipt = self.stage(bundle, target=target, output_dir=out)
                self.assertIs(receipt["signing_eligible"], False)
                self.assertEqual(receipt["mode"], "dry-run")
                self.assertEqual(receipt["target"], target)
                self.assertEqual(receipt["corpus_manifest_sha256"], self.corpus.manifest_sha256)
                self.assertEqual(json.loads((out / "verified-handoff.json").read_bytes()), receipt)
                for path in ("manifest.json", "native-tests.json", "candidate/fx", "handoff.json", "handoff.json.sig"):
                    self.assertEqual((out / path).read_bytes(), (bundle / path).read_bytes())

    def test_fixture_production_key_is_not_the_dry_run_key(self):
        self.assertNotEqual(self.production_pub, self.dry_pub)

    def test_release_bundle_stages_only_from_the_production_signers(self):
        bundle = self.bundle(mode="release", key_path=self.production_key, signer=PROD_SIGNER)
        out = self.root / "release"
        receipt = self.stage_release(bundle, output_dir=out)
        self.assertEqual(receipt["mode"], "release")
        self.assertIs(receipt["signing_eligible"], False)
        self.assertEqual(set(receipt), HANDOFF_FIELDS | RECEIPT_EXTRA_FIELDS)
        self.assertEqual(json.loads((out / "verified-handoff.json").read_bytes()), receipt)
        for path in ("manifest.json", "native-tests.json", "candidate/fx", "handoff.json", "handoff.json.sig"):
            self.assertEqual((out / path).read_bytes(), (bundle / path).read_bytes())

    def test_a_release_signed_outside_the_production_list_is_refused(self):
        # The production name with the dry-run key: wrong key.
        self.reject_release(self.bundle(mode="release", signer=PROD_SIGNER), "untrusted handoff signature")
        # The dry-run name and key: not in the production list.
        self.reject_release(self.bundle(mode="release"), "unauthorized handoff signer")

    def test_a_dry_run_bundle_never_passes_as_release(self):
        # Signed by the production key and name, but its signed mode is dry-run.
        bundle = self.bundle(mode="dry-run", key_path=self.production_key, signer=PROD_SIGNER)
        self.reject_release(bundle, "handoff mode mismatch")

    def test_a_release_bundle_never_passes_as_dry_run(self):
        bundle = self.bundle(mode="release", key_path=self.production_key, signer=PROD_SIGNER)
        self.reject(bundle, "handoff mode mismatch", allowed_signers=self.production)

    def test_release_trusts_only_the_policy_file_it_is_given(self):
        bundle = self.bundle(mode="release", key_path=self.production_key, signer=PROD_SIGNER)
        # The dry-run policy file does not authorize the production signer.
        self.reject_release(bundle, "unauthorized handoff signer", allowed_signers=self.allowed)
        # A real production policy file is the trust. No environment value is read.
        self.stage_release(bundle, output_dir=self.root / "accepted")
        with mock.patch.dict(os.environ, {"FX_RELEASE_INBOX_SIGNERS": "/nonexistent/value"}):
            self.stage_release(bundle, output_dir=self.root / "accepted-again")

    def test_release_policy_is_the_file_contents_passed_by_the_workflow(self):
        # The workflow writes the environment contents to a file and passes that file.
        written = self.root / "allowed-signers"
        written.write_text(self.production.read_text(encoding="utf-8"), encoding="utf-8")
        bundle = self.bundle(mode="release", key_path=self.production_key, signer=PROD_SIGNER)
        receipt = self.stage_release(bundle, allowed_signers=written, output_dir=self.root / "workflow")
        self.assertEqual(receipt["mode"], "release")

    def test_cli_release_needs_the_production_environment_and_an_explicit_mode(self):
        bundle = self.bundle(mode="release", key_path=self.production_key, signer=PROD_SIGNER)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(0, release_handoff.main(self.cli_release(bundle)))
        self.assertEqual("release", json.loads(out.getvalue())["mode"])

        text = io.StringIO()
        with contextlib.redirect_stdout(text):
            self.assertEqual(0, release_handoff.main(
                self.cli_release(bundle, json_output=False, output=self.root / "human")))
        self.assertIn("Verified release handoff", text.getvalue())
        self.assertNotIn("dry-run", text.getvalue())

        argv = self.cli_release(bundle, output=self.root / "dry-policy")
        argv[argv.index("--allowed-signers") + 1] = str(self.allowed)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(1, release_handoff.main(argv))
        self.assertFalse((self.root / "dry-policy").exists())

        argv = self.cli_release(bundle)
        index = argv.index("--mode")
        del argv[index:index + 2]
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exited:
            release_handoff.main(argv)
        self.assertEqual(exited.exception.code, 2)

    def test_exact_headroom_and_regression_limits(self):
        binary = b"x" * int((macos.SIZE_CEILING_MIB - model.PREFERRED_HEADROOM_MIB) * model.MIB)
        manifest = _build_manifest("aarch64-macos", binary, self.corpus)
        first = manifest["evidence"]["startup"][0]
        exact = _build_measurement(first["name"], qualify.TAIL_SAMPLES, candidate_factor=1.10)
        self.assertTrue(exact["passed"])
        manifest["evidence"]["startup"][0] = exact
        receipt = self.stage(self.bundle(binary_bytes=binary, manifest_override=manifest))
        self.assertEqual(receipt["binary_size_bytes"], len(binary))

    def test_never_executes_candidate_or_passes_credentials_to_verification(self):
        binary = b"#!/bin/sh\nexit 1\n"
        bundle = self.bundle("x86_64-linux", binary_bytes=binary)
        with mock.patch.dict(os.environ, INBOX_TOKEN="test-only"), mock.patch.object(
            child_process, "run", wraps=child_process.run
        ) as process:
            self.stage(bundle, target="x86_64-linux")
        process.assert_called_once()
        argv = process.call_args.args[0]
        self.assertEqual(pathlib.Path(argv[0]).name, "ssh-keygen")
        self.assertEqual(argv[1:3], ["-Y", "verify"])
        self.assertNotIn("INBOX_TOKEN", process.call_args.kwargs["env"])
        self.assertNotIn("SSH_AUTH_SOCK", process.call_args.kwargs["env"])

    def test_verifier_command_cannot_come_from_the_bundle(self):
        bundle = self.bundle()
        with mock.patch.object(child_process, "run") as process:
            self.reject(bundle, "verification tool", ssh_keygen=str(bundle / "candidate/fx"))
        process.assert_not_called()

    def test_signer_policy_must_not_come_from_downloaded_files(self):
        bundle = self.bundle(binary_bytes=self.allowed.read_bytes())
        self.reject(bundle, "allowed signers", allowed_signers=bundle / "candidate/fx")

    def test_signed_receipt_cannot_supply_additional_authority(self):
        doc = json.loads((self.bundle() / "handoff.json").read_bytes())
        self.reject(self.bundle(handoff_override=doc | {"signing_eligible": True}), "handoff fields")
        self.reject(self.bundle(handoff_override=doc | {"schema_version": True}), "schema_version")

    def test_manifest_must_be_eligible_and_complete(self):
        for change in ({"schema_version": True}, {"status": "failed"}, {"stage": "training"},
                       {"eligible": False}, {"error": "failed"}, {"command": "stale"}):
            with self.subTest(change=change):
                manifest = _build_manifest("aarch64-macos", b"fx", self.corpus) | change
                self.reject(self.bundle(binary_bytes=b"fx", manifest_override=manifest), "manifest")

    def test_wrong_key_tampering_and_invalid_signer_policy(self):
        other, _ = _generate_ed25519_keypair(self.root, "other")
        self.reject(self.bundle(key_path=other), "signature")
        self.reject(self.bundle(signer="other"), "signer")
        bundle = self.bundle()
        handoff = bundle / "handoff.json"
        data = json.loads(handoff.read_bytes())
        data["github_run_id"] += 1
        handoff.write_text(json.dumps(data), encoding="utf-8")
        self.reject(bundle, "signature", run_id=TEST_RUN_ID + 1)
        pub = self.key.with_suffix(".pub").read_text(encoding="utf-8")
        for line in (f"* {pub}", f"{TEST_SIGNER} ssh-rsa AAAA", f"{TEST_SIGNER} cert-authority {pub}"):
            with self.subTest(line=line.split()[0]):
                self.allowed.write_text(line, encoding="utf-8")
                self.reject(self.bundle(), "allowed signers")

    def test_matching_receipt_from_a_rerun_is_not_a_new_dry_run(self):
        self.reject(self.bundle(run_attempt=2), "run_attempt", run_attempt=2)

    def test_wrong_run_attempt_commit_target_or_mode(self):
        bundle = self.bundle()
        for key, value, reason in (
            ("run_id", TEST_RUN_ID + 1, "run_id"), ("run_attempt", TEST_RUN_ATTEMPT + 1, "run_attempt"),
            ("commit_sha", OTHER_COMMIT, "commit_sha"), ("target", "x86_64-linux", "target"),
            ("target", "aarch64-linux", "target"), ("mode", "release", "mode"),
            ("run_attempt", True, "run_attempt"), ("run_id", 0, "run_id"),
        ):
            with self.subTest(key=key, value=value):
                self.reject(bundle, reason, **{key: value})

    def test_changed_binary_manifest_and_native_evidence(self):
        for name in ("candidate/fx", "manifest.json", "native-tests.json"):
            with self.subTest(name=name):
                bundle = self.bundle()
                (bundle / name).write_bytes(b"changed")
                self.reject(bundle, "SHA-256 mismatch")

    def test_incomplete_duplicate_and_bloated_corpus(self):
        for fault in ("missing", "duplicate", "bloated", "changed corpus", "error", "raw total"):
            with self.subTest(fault=fault):
                manifest = _build_manifest("aarch64-macos", b"fx", self.corpus)
                corpus = manifest["evidence"]["corpus"]
                candidate = corpus["candidate"]
                if fault == "missing":
                    candidate["results"].pop()
                    candidate["passed"] -= 1
                elif fault == "duplicate":
                    candidate["results"][1] = candidate["results"][0]
                elif fault == "bloated":
                    corpus["training"]["results"] *= 1000
                elif fault == "changed corpus":
                    corpus["manifest_sha256"] = "0" * 64
                elif fault == "error":
                    candidate["results"][0]["error"] = "incomplete"
                else:
                    corpus["training"]["merged_raw_profiles"] += 1
                self.reject(self.bundle(binary_bytes=b"fx", manifest_override=manifest), "corpus|limit")

    def test_profile_and_identity_requirements(self):
        for field, value in (("bitcode_sha256", "short"), ("generation_flags", []), ("update_channel", "dev"),
                             ("host_arch", "other"), ("source_sha", OTHER_COMMIT), ("corpus_sha256", "0" * 64)):
            with self.subTest(field=field):
                manifest = _build_manifest("aarch64-macos", b"fx", self.corpus)
                manifest["evidence"]["identity"][field] = value
                self.reject(self.bundle(binary_bytes=b"fx", manifest_override=manifest), "identity|bitcode")
        for field, value in (("benchmark_functions", {}), ("functions", {"f": "minsize"}),
                             ("profile_module", "other"), ("mapped_profile_sha256", "short"),
                             ("merged_raw_profiles", False)):
            with self.subTest(field=field):
                manifest = _build_manifest("aarch64-macos", b"fx", self.corpus)
                profile = manifest["evidence"]["profile"]
                profile["supplements"][qualify.BENCHMARK_PLANS[0].selector][field] = value
                self.reject(self.bundle(binary_bytes=b"fx", manifest_override=manifest), "supplement|profile")

    def test_recomputes_measurements_instead_of_trusting_pass_flag(self):
        for phase in ("startup", "heavy_workloads"):
            for fault in ("slow", "forged p95", "missing sample", "wrong name", "failed"):
                with self.subTest(phase=phase, fault=fault):
                    manifest = _build_manifest("aarch64-macos", b"fx", self.corpus)
                    item = manifest["evidence"][phase][0]
                    if fault == "slow":
                        item["candidate_samples"] = [s * 1.25 for s in item["control_samples"]]
                        item["comparison"]["candidate_samples"] = item["candidate_samples"]
                    elif fault == "forged p95":
                        item["comparison"]["candidate_p95"] = 1
                    elif fault == "missing sample":
                        item["control_samples"].pop()
                    elif fault == "wrong name":
                        item["name"] = "unknown"
                    else:
                        item["control_failures"] = 1
                    reason = "regression limit" if fault == "slow" else "startup|heavy"
                    self.reject(self.bundle(binary_bytes=b"fx", manifest_override=manifest), reason)

    def test_headroom_and_experimental_marker_rejections(self):
        tight = b"x" * (int((macos.SIZE_CEILING_MIB - model.PREFERRED_HEADROOM_MIB) * model.MIB) + 1)
        self.reject(self.bundle(binary_bytes=tight), "headroom")
        self.reject(self.bundle("x86_64-linux", binary_bytes=b"ELF" + check_stable.MARKERS[0]),
                    "marker", target="x86_64-linux")

    def test_consistent_but_unpinned_build_is_not_accepted(self):
        for field in ("zig_version", "llvm_version", "version"):
            with self.subTest(field=field):
                self.output = self.root / field
                manifest = _build_manifest("aarch64-macos", b"fx", self.corpus)
                native = _build_native_tests("aarch64-macos")
                if field == "version":
                    manifest["evidence"]["artifacts"]["candidate"][field] = "0.0.0"
                else:
                    manifest["evidence"]["identity"][field] = native[field] = "0.0.0"
                self.reject(self.bundle(binary_bytes=b"fx", manifest_override=manifest, native_tests_override=native), "version")

    def test_native_driver_toolchain_and_exact_unit_shards(self):
        for target, changes in (
            ("aarch64-macos", [{"driver": "failed"}, {"unit_shards": [1]}, {"schema_version": True}]),
            ("x86_64-linux", [{"unit_shards": [1, 2, 3, 4]}, {"unit_shards": [1, 2, 3, 4, 4]},
                              {"unit_shards": [True, 2, 3, 4, 5]}, {"zig_version": "wrong"},
                              {"llvm_version": "wrong"}, {"source_sha": OTHER_COMMIT}]),
        ):
            for change in changes:
                with self.subTest(target=target, change=change):
                    native = _build_native_tests(target) | change
                    self.reject(self.bundle(target, native_tests_override=native), "native|shard", target=target)

    def test_paths_and_exact_layout(self):
        bundle = self.bundle()
        extra = bundle / "extra.txt"
        extra.touch()
        self.reject(bundle, "unexpected")
        extra.unlink()
        binary = bundle / "candidate/fx"
        real = binary.rename(self.root / "outside")
        binary.symlink_to(real)
        self.reject(bundle, "symlink|regular")
        binary.unlink()
        os.mkfifo(binary)
        self.reject(bundle, "regular")
        binary.unlink()
        self.reject(bundle, "candidate")
        self.output.symlink_to(self.root / "unrelated")
        with self.assertRaisesRegex(ReleaseHandoffError, "output"):
            self.stage(self.bundle())
        self.assertFalse((self.root / "unrelated").exists())

    def test_rejects_empty_or_oversized_files(self):
        for name, limit in (
            ("handoff.json", release_handoff.MAX_HANDOFF_BYTES),
            ("handoff.json.sig", release_handoff.MAX_SIG_BYTES),
            ("manifest.json", release_handoff.MAX_MANIFEST_BYTES),
            ("native-tests.json", release_handoff.MAX_NATIVE_TESTS_BYTES),
            ("candidate/fx", int(macos.SIZE_CEILING_MIB * model.MIB)),
        ):
            for size in (0, limit + 1):
                with self.subTest(path=name, size=size):
                    bundle = self.bundle()
                    with (bundle / name).open("wb") as stream:
                        stream.truncate(size)
                    self.reject(bundle, "empty|limit")

    def test_malformed_handoff_json_never_stages_files(self):
        bundle = self.bundle()
        handoff = bundle / "handoff.json"
        for raw in (b'{"k":1,"k":1}', b'{"k":NaN}', b'{"k":1e500}', b'{"k":null', b'\xff', b'[' * 2000):
            with self.subTest(raw=raw[:20]):
                handoff.write_bytes(raw)
                (bundle / "handoff.json.sig").unlink()
                _sign_handoff(self.key, handoff)
                self.reject(bundle, "invalid handoff")

    def test_disk_full_and_verifier_timeout_leave_no_partial_output(self):
        bundle = self.bundle()
        write = pathlib.Path.write_bytes

        def fail_on_candidate(path, data):
            if path.name == "fx":
                raise OSError("No space left on device")
            return write(path, data)

        with mock.patch.object(pathlib.Path, "write_bytes", fail_on_candidate):
            self.reject(bundle, "No space")
        self.assertEqual(list(self.root.glob(".out*")), [])
        slow = self.root / "slow-ssh-keygen"
        slow.write_text("#!/bin/sh\nexec sleep 20\n", encoding="utf-8")
        slow.chmod(0o755)
        with mock.patch.object(release_handoff, "SSH_KEYGEN_TIMEOUT_S", 0.2):
            self.reject(bundle, "did not finish", ssh_keygen=str(slow))

    def test_cli_exit_codes_and_escaped_failure(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exited:
            release_handoff.main(["import-one", "--run-id", "0"])
        self.assertEqual(exited.exception.code, 2)
        with contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(release_handoff.main(self.cli(self.root / "missing\x1b[31m##[error]")), 1)
        self.assertNotIn("\x1b", errors.getvalue())
        self.assertNotIn("##[", errors.getvalue())
        with contextlib.redirect_stderr(io.StringIO()) as errors, contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(release_handoff.main(self.cli(self.bundle())), 0)
        self.assertEqual(errors.getvalue(), "")
        self.assertIs(json.loads(output.getvalue())["signing_eligible"], False)


if __name__ == "__main__":
    unittest.main()
