"""Verify a signed external PGSO handoff without running or signing its candidate.

Two modes exist. A dry run (`--mode dry-run`) is the rehearsal. A release
(`--mode release`) is the production handoff, which the production workflow
verifies with the signers file it writes from the production environment. The
signed payload names its mode, so a handoff of one mode never verifies as the
other. Both modes stage files only; the receipt is never eligible for signing
here.
"""

from __future__ import annotations

import argparse
import base64
import dataclasses
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
from collections.abc import Sequence

from scripts import check_stable, child_process, zig_text
from scripts.pgso import corpus as pgso_corpus
from scripts.pgso import distributed, model, platforms, qualify, toolchain
from scripts.pgso.runner import entry_text, json_result, show

DEFAULT_CORPUS = distributed.DEFAULT_CORPUS
SIGNATURE_NAMESPACE = "fx-release-handoff"
EXTERNAL_TARGETS = ("aarch64-macos", "x86_64-linux")
ALLOWED_MODES = ("dry-run", "release")
EXPECTED_LINUX_UNIT_SHARDS = (1, 2, 3, 4, 5)
MAX_HANDOFF_BYTES = 64 * 1024
MAX_SIG_BYTES = 64 * 1024
MAX_NATIVE_TESTS_BYTES = 256 * 1024
MAX_MANIFEST_BYTES = 16 * 1024 * 1024
MAX_ALLOWED_SIGNERS_BYTES = 64 * 1024
SSH_KEYGEN_TIMEOUT_S = 30.0

_HANDOFF_KEYS = {
    "schema_version", "signer", "github_run_id", "github_run_attempt", "commit_sha",
    "target", "mode", "manifest_sha256", "native_tests_sha256", "binary_sha256",
}
_NATIVE_KEYS = {
    "status", "target", "source_sha", "update_channel", "zig_version", "llvm_version",
    "driver", "unit_shards",
}
_FILES = {"handoff.json", "handoff.json.sig", "manifest.json", "native-tests.json", "candidate"}


class ReleaseHandoffError(RuntimeError):
    pass


def _require(condition: object, message: str) -> None:
    if not condition:
        raise ReleaseHandoffError(message)


def _mapping(value: object, label: str) -> dict:
    if not isinstance(value, dict):
        raise ReleaseHandoffError(f"{label} must be an object")
    return value


def _digest(value: object, label: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[a-f0-9]{64}", value):
        raise ReleaseHandoffError(f"invalid {label} SHA-256")
    return value


def _integer(value: object, label: str, minimum: int = 0) -> int:
    if type(value) is not int or value < minimum:
        raise ReleaseHandoffError(f"{label} must be an integer >= {minimum}")
    return value


def _number(value: object) -> bool:
    return type(value) in (float, int) and -sys.float_info.max <= value <= sys.float_info.max


def _unique_object(pairs: list[tuple[str, object]]) -> dict:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON key")
    return result


def _finite_float(text: str) -> float:
    value = float(text)
    if not math.isfinite(value):
        raise ValueError("non-finite JSON number")
    return value


def _document(data: bytes, label: str) -> dict:
    try:
        value = json.loads(data.decode("utf-8"), object_pairs_hook=_unique_object,
                           parse_constant=_finite_float, parse_float=_finite_float)
    except (ValueError, RecursionError) as error:
        raise ReleaseHandoffError(f"invalid {label} JSON: {error}") from error
    return _mapping(value, label)


def _read(path: Path, limit: int) -> bytes:
    label = path.name
    info = path.lstat()
    _require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"{label} must be a regular file without links")
    _require(0 < info.st_size <= limit, f"{label} is empty or exceeds the {limit} byte limit")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        opened = os.fstat(stream.fileno())
        _require(os.path.samestat(info, opened) and stat.S_ISREG(opened.st_mode), f"{label} changed during open")
        data = stream.read(limit + 1)
    _require(len(data) == info.st_size, f"{label} changed during read")
    return data


def _check_layout(directory: Path, expected: set[str]) -> None:
    _require(stat.S_ISDIR(directory.lstat().st_mode), f"{directory.name} must be a non-symlink directory")
    missing = expected.copy()
    with os.scandir(directory) as entries:
        for entry in entries:
            _require(entry.name in missing, f"unexpected entry in {directory.name}")
            missing.remove(entry.name)
    _require(not missing, f"{directory.name} is missing {', '.join(sorted(missing))}")


def _allowed_principals(data: bytes) -> set[str]:
    principals = set()
    for index, line in enumerate(data.decode("utf-8").splitlines(), start=1):
        fields = line.split()
        if not fields or fields[0].startswith("#"):
            continue
        message = f"invalid allowed signers line {index}: expected an exact principal and Ed25519 key"
        _require(re.fullmatch(r"[a-zA-Z0-9._@-]+", fields[0]), message)
        _require(len(fields) >= 3 and "cert-authority" not in fields[1].lower(), message)
        key_index = 1 if fields[1] == "ssh-ed25519" else 2
        _require(len(fields) > key_index + 1 and fields[key_index] == "ssh-ed25519", message)
        try:
            key = base64.b64decode(fields[key_index + 1], validate=True)
        except ValueError as error:
            raise ReleaseHandoffError(message) from error
        header = b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20"
        _require(key.startswith(header) and len(key) == len(header) + 32, message)
        principals.add(fields[0])
    _require(principals, "empty allowed signers list")
    return principals


def _verify_signature(payload: bytes, signature: bytes, signer: str, policy: bytes, tool: Path) -> None:
    _require(signer in _allowed_principals(policy), "unauthorized handoff signer")
    armor = signature.strip()
    _require(armor.isascii() and armor.startswith(b"-----BEGIN SSH SIGNATURE-----")
             and armor.endswith(b"-----END SSH SIGNATURE-----"), "invalid SSH signature armor")
    # ssh-keygen must read the same bytes we checked, not reopened paths in the download directory.
    with tempfile.TemporaryDirectory() as tmp:
        allowed, sig = Path(tmp) / "allowed", Path(tmp) / "signature"
        allowed.write_bytes(policy)
        sig.write_bytes(signature)
        try:
            result = child_process.run(
                [str(tool), "-Y", "verify", "-f", str(allowed), "-I", signer, "-n", SIGNATURE_NAMESPACE, "-s", str(sig)],
                input=payload, env={"LANG": "C", "LC_ALL": "C"}, timeout_s=SSH_KEYGEN_TIMEOUT_S, check=False,
            )
        except child_process.subprocess.TimeoutExpired:
            raise ReleaseHandoffError(f"ssh-keygen did not finish in {SSH_KEYGEN_TIMEOUT_S} s") from None
    prefix = f'Good "{SIGNATURE_NAMESPACE}" signature for {signer} with ED25519 key '.encode()
    _require(result.returncode == 0 and not result.stderr.strip() and result.stdout.startswith(prefix),
             "untrusted handoff signature")


def _verify_native(native: dict, identity: model.BuildIdentity) -> None:
    _require(set(native) in (_NATIVE_KEYS, _NATIVE_KEYS | {"schema_version"}), "unexpected native test fields")
    _require(_integer(native.get("schema_version", 1), "native schema") == 1, "unsupported native test schema")
    _require(native["status"] == native["driver"] == "passed", "native driver tests did not pass")
    for key in ("target", "source_sha", "update_channel", "zig_version", "llvm_version"):
        _require(native[key] == getattr(identity, key), f"native test {key} mismatch")
    shards = native["unit_shards"]
    expected = EXPECTED_LINUX_UNIT_SHARDS if identity.target == "x86_64-linux" else ()
    _require(isinstance(shards, list) and len(shards) == len(expected) and all(type(i) is int for i in shards)
             and tuple(sorted(shards)) == expected, "native unit shards do not match the target")


def _verify_scenarios(section: dict, phase: str, scenarios: Sequence[pgso_corpus.Scenario]) -> int:
    label = f"corpus {phase}"
    for field, count in (("passed", len(scenarios)), ("failed", 0), ("skipped", 0)):
        _require(_integer(section.get(field), label) == count, f"{label} {field} count mismatch")
    results = section.get("results")
    _require(isinstance(results, list) and len(results) == len(scenarios), f"{label} coverage mismatch")
    total = 0
    for scenario, raw in zip(scenarios, results, strict=True):
        item = _mapping(raw, label)
        _require(item.get("name") == scenario.name, f"{label} expected {scenario.name}")
        _require(item.get("status") == "passed" and item.get("error") is None, f"{label} failed: {scenario.name}")
        elapsed = item.get("elapsed_seconds")
        _require(_number(elapsed) and elapsed >= 0, f"invalid {label} duration")
        total += _integer(item.get("raw_profiles"), label, scenario.profile_runs if phase == "training" else 0)
    _require(_integer(section.get("merged_raw_profiles"), label) == total, f"{label} profile total mismatch")
    return total


def _verify_profiles(profile: dict, training_profiles: int) -> None:
    _digest(profile.get("sha256"), "profile")
    _integer(profile.get("size_bytes"), "profile size", 1)
    # The production merge also includes the seed's smoke profiles.
    _integer(profile.get("merged_raw_profiles"), "profile count", training_profiles)
    supplements = _mapping(profile.get("supplements"), "profile supplements")
    _require(set(supplements) == {plan.selector for plan in qualify.BENCHMARK_PLANS}, "profile supplements mismatch")
    for plan in qualify.BENCHMARK_PLANS:
        label = f"{plan.selector} profile supplement"
        item = _mapping(supplements[plan.selector], label)
        _require(item.get("profile_module") == plan.profile_module, f"{label} module mismatch")
        for key in ("bitcode", "benchmark_profile", "candidate_profile", "mapped_profile", "control", "candidate", "supplement"):
            _digest(item.get(key + "_sha256"), f"{label} {key}")
        for key in ("merged_raw_profiles", "mapped_compatible_functions", "mapped_counter_total", "normalized_counter_total"):
            _integer(item.get(key), f"{label} {key}", 1)
        functions = _mapping(item.get("functions"), label)
        benchmarks = _mapping(item.get("benchmark_functions"), label)
        _require(functions and functions.keys() == benchmarks.keys(), f"{label} functions mismatch")
        for modes in (functions, benchmarks):
            _require(all(name and mode in ("speed", "optimized_away") for name, mode in modes.items()),
                     f"{label} has invalid function modes")


def _verify_measurements(raw: object, phase: str, workloads: Sequence[tuple[str, int, float]]) -> None:
    _require(isinstance(raw, list) and len(raw) == len(workloads), f"{phase} measurement count mismatch")
    for data, (name, count, limit) in zip(raw, workloads, strict=True):
        label = f"{phase} measurement {name}"
        item = _mapping(data, label)
        _require(item.get("name") == name and item.get("passed") is True, f"missing or failed {label}")
        _require(_integer(item.get("requested_samples"), label) == count, f"{label} sample count mismatch")
        _require(_integer(item.get("control_failures"), label) == _integer(item.get("candidate_failures"), label) == 0
                 and item.get("errors") == [], f"{label} contains failures")
        recorded = _mapping(item.get("comparison"), label)
        for field in ("control_samples", "candidate_samples"):
            samples = item.get(field)
            _require(isinstance(samples, list) and len(samples) == count and all(_number(x) and x > 0 for x in samples),
                     f"{label} invalid {field}")
            _require(recorded.get(field) == samples, f"{label} comparison {field} mismatch")
        comparison = qualify.compare_samples(item["control_samples"], item["candidate_samples"],
                                             minimum_samples=count, maximum_regression=limit)
        _require(comparison.passed and recorded.get("passed") is True, f"{label} exceeds regression limit")
        for field in ("control_p50", "control_p95", "candidate_p50", "candidate_p95", "p50_change", "p95_change"):
            _require(_number(recorded.get(field)) and recorded[field] == getattr(comparison, field),
                     f"{label} comparison {field} mismatch")


def _verify_manifest(manifest: dict, target: str, commit_sha: str, binary: bytes, corpus: pgso_corpus.Corpus) -> model.BuildIdentity:
    _require(_integer(manifest.get("schema_version"), "manifest schema") == 1
             and manifest.get("command") == "distributed", "unsupported PGSO manifest")
    _require(manifest.get("status") == "passed" and manifest.get("stage") == "complete"
             and manifest.get("eligible") is True and manifest.get("error") is None, "PGSO manifest is not eligible")
    evidence = _mapping(manifest.get("evidence"), "PGSO evidence")
    _require(set(qualify.REQUIRED_EVIDENCE) <= evidence.keys(), "missing required PGSO evidence")
    identity = distributed.identity_from_mapping(evidence["identity"])
    distributed.validate_seed_identity(identity)
    _require(identity.zig_version == toolchain.REQUIRED_ZIG_VERSION, "unexpected Zig version")
    _require(identity.llvm_version == toolchain.REQUIRED_LLVM_VERSION, "unexpected LLVM version")
    _digest(identity.bitcode_sha256, "identity bitcode")
    _require(identity.source_sha == commit_sha and identity.target == target, "PGSO identity mismatch")
    _require(identity.corpus_sha256 == corpus.manifest_sha256, "PGSO identity corpus mismatch")
    _mapping(evidence["runtime"], "PGSO runtime")
    artifacts = _mapping(evidence["artifacts"], "PGSO artifacts")
    _require(_integer(artifacts.get("warnings"), "warnings") == 0, "PGSO artifacts contain warnings")
    candidate = _mapping(artifacts.get("candidate"), "PGSO candidate")
    version_file = zig_text.read(distributed.REPO_ROOT / "src/version.zig")
    version = re.search(r'^pub const version = "([0-9]+\.[0-9]+\.[0-9]+)";', version_file, re.MULTILINE)
    _require(version and candidate.get("version") == version.group(1), "candidate version mismatch")
    _require(candidate.get("sha256") == hashlib.sha256(binary).hexdigest(), "PGSO candidate SHA-256 mismatch")
    size = model.size_gate(len(binary), platforms.for_target(target).SIZE_CEILING_MIB)
    _require(size.preferred_headroom_met, "candidate lacks preferred adoption headroom")
    reported = _mapping(candidate.get("size"), "candidate size")
    _require(reported == dataclasses.asdict(size) and reported["preferred_headroom_met"] is True
             and type(reported["size_bytes"]) is int, "PGSO candidate size mismatch")

    coverage = _mapping(evidence["corpus"], "PGSO corpus")
    _require(coverage.get("manifest_sha256") == corpus.manifest_sha256, "PGSO corpus manifest mismatch")
    _require(coverage.get("intentional_exclusions") == [list(pair) for pair in corpus.intentional_exclusions],
             "PGSO corpus exclusions mismatch")
    training = _verify_scenarios(_mapping(coverage.get("training"), "corpus training"), "training", corpus.scenarios)
    behavior = _verify_scenarios(_mapping(coverage.get("candidate"), "corpus candidate"), "candidate", corpus.candidate_scenarios)
    _require(behavior == 0, "candidate corpus must not generate training profiles")
    _verify_profiles(_mapping(evidence["profile"], "PGSO profile"), training)
    _verify_measurements(evidence["startup"], "startup", [
        (f"startup-{name}", qualify.TAIL_SAMPLES, qualify.MAXIMUM_REGRESSION) for name, _ in qualify.STARTUP_COMMANDS
    ])
    _verify_measurements(evidence["heavy_workloads"], "heavy", [
        (workload.name, plan.minimum_samples, plan.maximum_regression)
        for plan in qualify.BENCHMARK_PLANS for workload in plan.workloads
    ])
    return identity


@dataclasses.dataclass(frozen=True)
class VerifiedTarget:
    receipt: dict[str, object]
    files: dict[str, bytes]


def verify_target_bundle(
    *, input_dir: Path, run_id: int, run_attempt: int, commit_sha: str, target: str, mode: str,
    allowed_signers: Path, corpus_path: Path = DEFAULT_CORPUS, ssh_keygen: str = "ssh-keygen",
) -> VerifiedTarget:
    _require(mode in ALLOWED_MODES, f"unsupported mode: {mode}")
    _require(run_attempt == 1, "run_attempt must be 1; dispatch a new run")
    _require(target in EXTERNAL_TARGETS, "unsupported external target")
    _require(isinstance(commit_sha, str) and re.fullmatch(r"[0-9a-f]{40}", commit_sha), "invalid commit_sha")
    expected = {
        "schema_version": 1,
        "github_run_id": _integer(run_id, "run_id", 1),
        "github_run_attempt": _integer(run_attempt, "run_attempt", 1),
        "commit_sha": commit_sha,
        "target": target,
        "mode": mode,
    }
    try:
        _check_layout(input_dir, _FILES)
        _check_layout(input_dir / "candidate", {"fx"})
        payload = _read(input_dir / "handoff.json", MAX_HANDOFF_BYTES)
        signature = _read(input_dir / "handoff.json.sig", MAX_SIG_BYTES)
        handoff = _document(payload, "handoff")
        _require(handoff.keys() == _HANDOFF_KEYS, "invalid handoff fields")
        for key, value in expected.items():
            _require(type(handoff[key]) is type(value) and handoff[key] == value, f"handoff {key} mismatch")
        signer = handoff["signer"]
        _require(isinstance(signer, str), "invalid handoff signer")
        source = input_dir.resolve()
        tool = model.resolve_executable(ssh_keygen, "SSH verification tool", "ssh-keygen")
        _require(not tool.is_relative_to(source), "verification tool cannot come from input directory")
        _require(not allowed_signers.resolve().is_relative_to(source), "allowed signers cannot come from input directory")
        policy = _read(allowed_signers, MAX_ALLOWED_SIGNERS_BYTES)
        _verify_signature(payload, signature, signer, policy, tool)

        files = {"handoff.json": payload, "handoff.json.sig": signature}
        for name, field, limit in (
            ("manifest.json", "manifest_sha256", MAX_MANIFEST_BYTES),
            ("native-tests.json", "native_tests_sha256", MAX_NATIVE_TESTS_BYTES),
            ("candidate/fx", "binary_sha256", int(platforms.for_target(target).SIZE_CEILING_MIB * model.MIB)),
        ):
            files[name] = _read(input_dir / name, limit)
            _require(hashlib.sha256(files[name]).hexdigest() == _digest(handoff[field], field), f"{name} SHA-256 mismatch")
        binary = files["candidate/fx"]
        _require(not any(marker in binary for marker in check_stable.MARKERS), "candidate has an experimental marker")
        _require(corpus_path.resolve() == DEFAULT_CORPUS.resolve(), "expected the checked-out PGSO corpus")
        corpus = pgso_corpus.load_corpus(corpus_path, repo_root=distributed.REPO_ROOT)
        manifest = _document(files["manifest.json"], "PGSO manifest")
        identity = _verify_manifest(manifest, target, commit_sha, binary, corpus)
        _verify_native(_document(files["native-tests.json"], "native tests"), identity)
    except (model.PgsoError, OSError, UnicodeError) as error:
        raise ReleaseHandoffError(str(error)) from error
    receipt = dict(handoff, signing_eligible=False, binary_size_bytes=len(binary), corpus_manifest_sha256=corpus.manifest_sha256)
    return VerifiedTarget(receipt, files)


def import_one(
    *, input_dir: Path, output_dir: Path, run_id: int, run_attempt: int, commit_sha: str, target: str,
    mode: str, allowed_signers: Path, corpus_path: Path = DEFAULT_CORPUS, ssh_keygen: str = "ssh-keygen",
) -> dict[str, object]:
    verified = verify_target_bundle(
        input_dir=input_dir, run_id=run_id, run_attempt=run_attempt, commit_sha=commit_sha,
        target=target, mode=mode, allowed_signers=allowed_signers, corpus_path=corpus_path, ssh_keygen=ssh_keygen,
    )
    try:
        _require(not output_dir.is_symlink(), "output directory must not be a symlink")
        source, output = input_dir.resolve(), output_dir.resolve()
        _require(not source.is_relative_to(output) and not output.is_relative_to(source), "output overlaps input")
        if output.exists():
            _require(output.is_dir() and not any(output.iterdir()), "output must be an empty directory")
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=f".{output.name}.", dir=output.parent) as tmp:
            staging = Path(tmp)
            (staging / "candidate").mkdir()
            for name, data in verified.files.items():
                path = staging / name
                path.write_bytes(data)
                _require(model.sha256_file(path) == hashlib.sha256(data).hexdigest(), f"staged {name} changed during write")
            (staging / "verified-handoff.json").write_text(
                json.dumps(verified.receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8"
            )
            os.replace(staging, output)
    except (model.PgsoError, OSError) as error:
        raise ReleaseHandoffError(f"could not stage {mode} handoff: {error}") from error
    return verified.receipt


def _positive_int(text: str) -> int:
    if not re.fullmatch(r"[1-9][0-9]*", text):
        raise argparse.ArgumentTypeError("expected a positive integer")
    return int(text)


def _commit_sha_arg(text: str) -> str:
    if not re.fullmatch(r"[0-9a-f]{40}", text):
        raise argparse.ArgumentTypeError("expected a full lowercase commit SHA")
    return text


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.release_handoff", description=__doc__)
    one = parser.add_subparsers(required=True).add_parser("import-one", help="verify and stage one external handoff: a dry run or a release")
    one.add_argument("--input-dir", required=True, type=Path)
    one.add_argument("--output-dir", required=True, type=Path)
    one.add_argument("--run-id", required=True, type=_positive_int)
    one.add_argument("--run-attempt", required=True, type=_positive_int)
    one.add_argument("--commit", required=True, type=_commit_sha_arg, dest="commit_sha")
    one.add_argument("--target", required=True, choices=EXTERNAL_TARGETS)
    one.add_argument("--mode", required=True, choices=ALLOWED_MODES)
    one.add_argument("--allowed-signers", required=True, type=Path,
                     help="signer policy file; release mode trusts only the file the production workflow wrote")
    one.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS, dest="corpus_path")
    one.add_argument("--ssh-keygen", default="ssh-keygen")
    one.add_argument("--json", action="store_true")
    args = vars(parser.parse_args(argv))
    as_json = args.pop("json")
    try:
        receipt = import_one(**args)
    except ReleaseHandoffError as error:
        show(sys.stderr, f"release_handoff failed: {entry_text(str(error))}\n")
        return 1
    if as_json:
        show(sys.stdout, json_result(receipt, indent=2, sort_keys=True))
    else:
        label = "release" if receipt["mode"] == "release" else "dry-run"
        show(sys.stdout, f"Verified {label} handoff for {receipt['target']}. Not eligible for signing.\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
