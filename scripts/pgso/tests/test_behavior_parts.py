from __future__ import annotations

import argparse
import contextlib
import dataclasses
import hashlib
import io
import json
import os
import pathlib
import tempfile
import unittest
import unittest.mock
from collections.abc import Sequence

from scripts.pgso import behavior_parts, distributed
from scripts.pgso.corpus import (
    CONTROL_FAILED,
    ControlCheck,
    Corpus,
    CorpusResult,
    CorpusRunError,
    Scenario,
    ScenarioResult,
    load_corpus,
    run_behavior_corpus,
)
from scripts.pgso.model import BuildIdentity, PgsoError
from scripts.pgso.pipeline import GENERATION_FLAGS
from scripts.pgso.runner import CommandResult

SCENARIO = "verify-tui-resume"
SPLIT_FILE = "tui-resume.test.ts"
SHARD = "behavior-04"
CANDIDATE = "d" * 64
IMPORTS_PART = 'import { describe, expect, test } from "./e2e-part";\n'
IMPORTS_BUN = 'import { test } from "bun:test";\n'
IDENTITY = BuildIdentity(
    source_sha="a" * 40,
    target="aarch64-macos",
    host_arch="arm64",
    zig_version="0.17.1",
    llvm_version="22.1.8",
    bitcode_sha256="b" * 64,
    corpus_sha256="c" * 64,
    update_channel="stable",
    generation_flags=GENERATION_FLAGS,
)


def scenario(
    name: str,
    test_file: str | None = None,
    *,
    env_set: tuple[tuple[str, str], ...] = (),
    cwd: str = "tests/e2e",
    timeout: float = 1800.0,
) -> Scenario:
    argv = (
        ("bun", "test", "--max-concurrency", "1", f"./{test_file}")
        if test_file is not None
        else ("{binary}", "help")
    )
    return Scenario(
        name=name,
        argv=argv,
        cwd=cwd,
        env_set=env_set,
        env_unset=(),
        timeout_seconds=timeout,
        requires_tmux=False,
        allow_keychain=False,
        test_file=test_file,
    )


def corpus_at(
    root: pathlib.Path,
    *,
    scenarios: Sequence[Scenario] = (),
    verification: Sequence[Scenario] = (),
) -> Corpus:
    return Corpus(
        repo_root=root,
        manifest_path=root / "corpus.json",
        manifest_sha256="c" * 64,
        scenarios=tuple(scenarios),
        intentional_exclusions=(),
        verification_scenarios=tuple(verification),
    )


def write_repo(root: pathlib.Path, weights: object, sources: dict[str, str]) -> None:
    folder = root / "tests" / "e2e"
    folder.mkdir(parents=True)
    (folder / "ci-shard-weights.json").write_text(
        weights if isinstance(weights, str) else json.dumps(weights),
        encoding="utf-8",
    )
    for name, text in sources.items():
        (folder / name).write_text(text, encoding="utf-8")


def part_document(index: int, count: int = 2, **changes: object) -> dict[str, object]:
    document: dict[str, object] = {
        "schema_version": 1,
        "status": "passed",
        "phase": behavior_parts.PART_PHASE,
        "shard_id": SHARD,
        "identity": dataclasses.asdict(IDENTITY),
        "artifact_sha256": CANDIDATE,
        "assigned_scenarios": [SCENARIO],
        "part": {
            "index": index,
            "count": count,
            "selector": f"{index}/{count}",
            "scenario": SCENARIO,
            "test_file": SPLIT_FILE,
        },
        "result": {
            "passed": 1,
            "skipped": 0,
            "failed": 0,
            "merged_raw_profiles": 0,
            "results": [
                {
                    "name": SCENARIO,
                    "status": "passed",
                    "elapsed_seconds": 10.0 * index,
                    "raw_profiles": 0,
                    "error": None,
                }
            ],
        },
    }
    document.update(changes)
    return document


def write_parts(root: pathlib.Path, documents: Sequence[object]) -> list[pathlib.Path]:
    batch = pathlib.Path(tempfile.mkdtemp(dir=root))
    folders: list[pathlib.Path] = []
    for position, document in enumerate(documents):
        folder = batch / f"part-{position}"
        folder.mkdir()
        path = folder / "manifest.json"
        if isinstance(document, bytes):
            path.write_bytes(document)
        else:
            path.write_text(document if isinstance(document, str) else json.dumps(document), encoding="utf-8")
        folders.append(folder)
    return folders


def combine_arguments(**changes: object) -> dict[str, object]:
    values: dict[str, object] = {
        "shard_id": SHARD,
        "scenario": SCENARIO,
        "count": 2,
        "source_sha": "a" * 40,
        "target": "aarch64-macos",
        "candidate_sha256": CANDIDATE,
    }
    values.update(changes)
    return values


class PartParsingTests(unittest.TestCase):
    def test_parse_accepts_a_one_based_part(self) -> None:
        part = behavior_parts.parse_part("2/3")

        self.assertEqual(behavior_parts.Part(index=2, count=3), part)
        self.assertEqual("2/3", part.selector)

    def test_parse_rejects_malformed_and_out_of_range_parts(self) -> None:
        for raw in (
            "",
            "2",
            "0/2",
            "3/2",
            "1/0",
            "01/2",
            "1/02",
            " 1/2",
            "1/2/3",
            "a/2",
            "1/9007199254740992",
            "9007199254740992/9007199254740993",
        ):
            with self.subTest(raw=raw), self.assertRaisesRegex(PgsoError, "must be <part>/<parts>"):
                behavior_parts.parse_part(raw)

    def test_huge_integers_are_refused_without_a_value_error(self) -> None:
        for raw in ("9" * 5000 + "/1", "1/" + "9" * 5000, "1/" + "9" * 17):
            with self.subTest(length=len(raw)), self.assertRaisesRegex(PgsoError, "must be <part>/<parts>"):
                behavior_parts.parse_part(raw)


class SplitCountsTests(unittest.TestCase):
    def test_a_single_part_is_not_a_split(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            write_repo(
                root,
                [{"file": "verify.test.ts", "weight": 5, "parts": 1}],
                {"verify.test.ts": IMPORTS_PART},
            )
            corpus = corpus_at(root, verification=(scenario("verify-split", "verify.test.ts"),))

            self.assertEqual({}, behavior_parts.split_counts(root, corpus))

    def test_malformed_weights_are_pgso_errors(self) -> None:
        cases = {
            "invalid utf-8": b"\xff\xfe[",
            "invalid json": b"[{",
            "huge integer": ('[{"file":"verify.test.ts","weight":5,"parts":' + "9" * 5000 + "}]").encode(),
            "scalar": b"5",
            "entry not an object": b'["verify.test.ts"]',
            "entry without a file": b'[{"weight":5,"parts":2}]',
            "nan parts": b'[{"file":"verify.test.ts","weight":5,"parts":NaN}]',
            "infinite parts": b'[{"file":"verify.test.ts","weight":5,"parts":Infinity}]',
        }
        for label, data in cases.items():
            with self.subTest(case=label), tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                folder = root / "tests" / "e2e"
                folder.mkdir(parents=True)
                (folder / "ci-shard-weights.json").write_bytes(data)
                (folder / "verify.test.ts").write_text(IMPORTS_PART, encoding="utf-8")
                corpus = corpus_at(root, verification=(scenario("verify-split", "verify.test.ts"),))

                with self.assertRaises(PgsoError):
                    behavior_parts.split_counts(root, corpus)

    def test_the_real_manifest_splits_exactly_the_two_long_files(self) -> None:
        corpus = load_corpus(distributed.DEFAULT_CORPUS, repo_root=distributed.REPO_ROOT)

        self.assertEqual(
            {"verify-tui-auth-source-selection": 2, "verify-tui-resume": 3},
            behavior_parts.split_counts(distributed.REPO_ROOT, corpus),
        )

    def test_only_split_verification_scenarios_are_selected(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            write_repo(
                root,
                [
                    {"file": "train.test.ts", "weight": 5, "parts": 2},
                    {"file": "verify.test.ts", "weight": 5, "parts": 2},
                    {"file": "plain.test.ts", "weight": 5},
                ],
                {
                    "train.test.ts": IMPORTS_PART,
                    "verify.test.ts": IMPORTS_PART,
                    "plain.test.ts": IMPORTS_BUN,
                },
            )
            corpus = corpus_at(
                root,
                scenarios=(scenario("train-a", "train.test.ts"),),
                verification=(
                    scenario("verify-split", "verify.test.ts"),
                    scenario("verify-plain", "plain.test.ts"),
                ),
            )

            self.assertEqual({"verify-split": 2}, behavior_parts.split_counts(root, corpus))

    def test_a_split_file_must_import_the_part_helper(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            write_repo(
                root,
                [{"file": "verify.test.ts", "weight": 5, "parts": 2}],
                {"verify.test.ts": IMPORTS_BUN},
            )
            corpus = corpus_at(root, verification=(scenario("verify-split", "verify.test.ts"),))

            with self.assertRaisesRegex(PgsoError, "does not import"):
                behavior_parts.split_counts(root, corpus)

    def test_weight_parts_must_be_positive_integers(self) -> None:
        for parts in (0, "2", True, 2.5):
            with self.subTest(parts=parts), tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                write_repo(
                    root,
                    [{"file": "verify.test.ts", "weight": 5, "parts": parts}],
                    {"verify.test.ts": IMPORTS_PART},
                )
                corpus = corpus_at(root, verification=(scenario("verify-split", "verify.test.ts"),))

                with self.assertRaisesRegex(PgsoError, "positive integer"):
                    behavior_parts.split_counts(root, corpus)

    def test_weights_file_must_exist_and_be_a_list(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            corpus = corpus_at(root, verification=(scenario("verify-split", "verify.test.ts"),))

            with self.assertRaisesRegex(PgsoError, "do not exist"):
                behavior_parts.split_counts(root, corpus)
            write_repo(root, {"file": "verify.test.ts"}, {})
            with self.assertRaisesRegex(PgsoError, "must be a list"):
                behavior_parts.split_counts(root, corpus)

    def test_a_duplicate_weight_entry_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            write_repo(
                root,
                [
                    {"file": "verify.test.ts", "weight": 5, "parts": 2},
                    {"file": "verify.test.ts", "weight": 5, "parts": 2},
                ],
                {"verify.test.ts": IMPORTS_PART},
            )
            corpus = corpus_at(root, verification=(scenario("verify-split", "verify.test.ts"),))

            with self.assertRaisesRegex(PgsoError, "duplicate CI shard weight"):
                behavior_parts.split_counts(root, corpus)


class SelectPartTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.corpus = load_corpus(distributed.DEFAULT_CORPUS, repo_root=distributed.REPO_ROOT)

    def selected(self, *names: str) -> Corpus:
        return distributed.select_corpus(self.corpus, "behavior", names)

    def test_selects_one_split_scenario_and_binds_its_part_to_its_environment(self) -> None:
        original = next(item for item in self.corpus.weekly_backstop_scenarios if item.name == SCENARIO)

        run = behavior_parts.select_part(self.corpus, self.selected(SCENARIO), (SCENARIO,), "2/3")

        bound = run.corpus.scenarios[0]
        self.assertEqual(SCENARIO, run.scenario)
        self.assertEqual(SPLIT_FILE, run.test_file)
        self.assertEqual(behavior_parts.Part(index=2, count=3), run.part)
        self.assertEqual((SCENARIO,), tuple(item.name for item in run.corpus.scenarios))
        self.assertEqual((), run.corpus.verification_scenarios)
        env = dict(bound.env_set)
        self.assertEqual("2/3", env["FX_E2E_PART"])
        self.assertNotIn("FX_E2E_PART_LIST", env)
        # Only env_set changes: the test argv, filter, cwd and timeout stay.
        self.assertEqual(original, dataclasses.replace(bound, env_set=original.env_set))
        self.assertNotIn("FX_E2E_PART", dict(original.env_set))

    def test_refuses_anything_but_one_split_verification_scenario(self) -> None:
        training = self.corpus.scenarios[0].name
        cases = (
            ((training,), "2/2", "not a verification-only scenario"),
            (("verify-sessions",), "2/2", "not split into parts"),
            ((SCENARIO,), "2/2", "has 3 parts"),
            (("verify-tui-auth-source-selection",), "1/3", "has 2 parts"),
            ((SCENARIO, "verify-sessions"), "2/3", "exactly one scenario"),
        )
        for names, raw, message in cases:
            with self.subTest(names=names, part=raw), self.assertRaisesRegex(PgsoError, message):
                behavior_parts.select_part(self.corpus, self.selected(*names), names, raw)
        with self.assertRaisesRegex(PgsoError, "exactly one scenario"):
            behavior_parts.select_part(self.corpus, self.selected(SCENARIO), (), "2/3")

    def test_a_scenario_that_already_sets_a_part_variable_is_refused(self) -> None:
        for key in ("FX_E2E_PART", "FX_E2E_PART_LIST"):
            with self.subTest(key=key), tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                write_repo(
                    root,
                    [{"file": "verify.test.ts", "weight": 5, "parts": 2}],
                    {"verify.test.ts": IMPORTS_PART},
                )
                corpus = corpus_at(
                    root,
                    verification=(scenario("verify-split", "verify.test.ts", env_set=((key, "1/2"),)),),
                )
                selected = distributed.select_corpus(corpus, "behavior", ("verify-split",))

                with self.assertRaisesRegex(PgsoError, "already sets"):
                    behavior_parts.select_part(corpus, selected, ("verify-split",), "1/2")


class PartRunTests(unittest.TestCase):
    """`behavior-shard --part` on the real corpus, with the candidate run faked."""

    def run_shard(self, part: str | None, failure: BaseException | None = None):
        seen: list[Corpus] = []
        controls: list[pathlib.Path] = []

        def fake(limited, binary, output_dir, *, bun, control_binary):
            seen.append(limited)
            controls.append(control_binary)
            if failure is not None:
                raise failure
            return CorpusResult(
                passed=1,
                skipped=0,
                failed=0,
                merged_raw_profiles=0,
                results=(ScenarioResult(name=SCENARIO, status="passed", elapsed_seconds=3.0, raw_profiles=0, error=None),),
            )

        with tempfile.TemporaryDirectory() as temporary, contextlib.redirect_stderr(io.StringIO()), \
                unittest.mock.patch.dict(os.environ):
            os.environ.pop("GITHUB_STEP_SUMMARY", None)
            root = pathlib.Path(temporary)
            output = root / "out"
            paths = unittest.mock.Mock(candidate_binary=root / "candidate" / "fx", control_binary=root / "control" / "fx")
            arguments = argparse.Namespace(
                output_dir=output,
                corpus=distributed.DEFAULT_CORPUS,
                weights=distributed.DEFAULT_WEIGHTS,
                candidate_dir=root / "candidate",
                bun="bun",
                scenarios=SCENARIO,
                shard_id=SHARD,
                part=part,
            )
            with unittest.mock.patch.object(distributed, "_load_candidate", return_value=(paths, {}, IDENTITY, CANDIDATE)), \
                    unittest.mock.patch.object(distributed, "_require_version", return_value=pathlib.Path("/bun")), \
                    unittest.mock.patch.object(distributed, "run_behavior_corpus", side_effect=fake):
                error: BaseException | None = None
                try:
                    distributed.run_behavior_shard(arguments)
                except (CorpusRunError, PgsoError) as caught:
                    error = caught
            manifest_path = output / "manifest.json"
            manifest = json.loads(manifest_path.read_text()) if manifest_path.exists() else None
        return manifest, seen, controls, paths, error

    def test_a_part_writes_a_part_manifest_with_its_identity_assignment_and_result(self) -> None:
        manifest, seen, _controls, _paths, error = self.run_shard("2/3")

        self.assertIsNone(error)
        self.assertEqual("passed", manifest["status"])
        self.assertEqual(behavior_parts.PART_PHASE, manifest["phase"])
        self.assertEqual(SHARD, manifest["shard_id"])
        self.assertEqual(IDENTITY, distributed.identity_from_mapping(manifest["identity"]))
        self.assertEqual(CANDIDATE, manifest["artifact_sha256"])
        self.assertEqual([SCENARIO], manifest["assigned_scenarios"])
        self.assertEqual(
            {"index": 2, "count": 3, "selector": "2/3", "scenario": SCENARIO, "test_file": SPLIT_FILE},
            manifest["part"],
        )
        self.assertEqual(1, manifest["result"]["passed"])
        self.assertEqual("2/3", dict(seen[0].candidate_scenarios[0].env_set)["FX_E2E_PART"])

    def test_a_part_keeps_the_whole_runs_filter_timeout_control_and_environment(self) -> None:
        whole, whole_seen, whole_controls, paths, _error = self.run_shard(None)
        _part, part_seen, part_controls, _paths, _error = self.run_shard("1/3")

        self.assertNotIn("part", whole)
        self.assertEqual("behavior", whole["phase"])
        whole_scenario = whole_seen[0].candidate_scenarios[0]
        part_scenario = part_seen[0].candidate_scenarios[0]
        self.assertNotIn("FX_E2E_PART", dict(whole_scenario.env_set))
        self.assertEqual(whole_scenario.argv, part_scenario.argv)
        self.assertEqual(whole_scenario.timeout_seconds, part_scenario.timeout_seconds)
        self.assertEqual(
            {**dict(whole_scenario.env_set), "FX_E2E_PART": "1/3"},
            dict(part_scenario.env_set),
        )
        # The control run gets the same control binary, for a part and a whole run.
        self.assertEqual(["control"], [item.parent.name for item in whole_controls])
        self.assertEqual(["control"], [item.parent.name for item in part_controls])
        self.assertEqual("control", paths.control_binary.parent.name)

    def test_a_failed_part_writes_a_failed_part_manifest_with_its_control_check(self) -> None:
        failure = CorpusRunError(
            f"behavior corpus scenario failed: {SCENARIO}: boom",
            CorpusResult(
                passed=0,
                skipped=0,
                failed=1,
                merged_raw_profiles=0,
                results=(ScenarioResult(name=SCENARIO, status="failed", elapsed_seconds=2.0, raw_profiles=0, error="boom"),),
            ),
        )
        failure.control_check = ControlCheck(SCENARIO, "failed", CONTROL_FAILED, 1.0, "boom")

        manifest, _seen, _controls, _paths, error = self.run_shard("3/3", failure=failure)

        self.assertIsInstance(error, CorpusRunError)
        self.assertEqual("failed", manifest["status"])
        self.assertEqual(behavior_parts.PART_PHASE, manifest["phase"])
        self.assertEqual(3, manifest["part"]["index"])
        self.assertEqual(
            {"scenario": SCENARIO, "status": "failed", "verdict": CONTROL_FAILED, "elapsed_seconds": 1.0, "error": "boom"},
            manifest["control_check"],
        )

    def test_an_invalid_part_fails_before_any_scenario_runs(self) -> None:
        for raw in ("3/2", "2/2", "1/2/3"):
            with self.subTest(part=raw):
                manifest, seen, _controls, _paths, error = self.run_shard(raw)

                self.assertIsInstance(error, PgsoError)
                self.assertIsNone(manifest)
                self.assertEqual([], seen)

    def test_the_part_flag_is_optional_on_behavior_shard(self) -> None:
        base = ["behavior-shard", "--candidate-dir", "c", "--output-dir", "o", "--shard-id", "s", "--scenarios", SCENARIO]

        self.assertEqual("2/3", distributed._parser().parse_args([*base, "--part", "2/3"]).part)
        self.assertIsNone(distributed._parser().parse_args(base).part)


class CallerEnvironmentTests(unittest.TestCase):
    def test_a_part_process_gets_its_own_part_and_never_the_callers_part_variables(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary).resolve()
            (root / "tests" / "e2e").mkdir(parents=True)
            candidate = root / "candidate-fx"
            candidate.write_bytes(b"candidate")
            control = root / "control-fx"
            control.write_bytes(b"control")
            control.chmod(0o755)
            bound = behavior_parts.bind_part_environment(
                scenario("verify-split", SPLIT_FILE),
                behavior_parts.Part(index=2, count=3),
            )
            whole = scenario("verify-whole", SPLIT_FILE)
            environments: list[dict[str, str]] = []

            def command_runner(argv, **kwargs):
                environments.append(dict(kwargs["env"]))
                return CommandResult(argv=tuple(argv), returncode=0, stdout="", stderr="", elapsed_seconds=1.0)

            caller = {"FX_E2E_PART": "9/9", "FX_E2E_PART_LIST": str(root / "list.txt")}
            with unittest.mock.patch.dict(os.environ, caller), contextlib.redirect_stderr(io.StringIO()):
                run_behavior_corpus(
                    corpus_at(root, verification=(bound,)),
                    candidate,
                    root / "out-part",
                    bun="bun",
                    command_runner=command_runner,
                )
                run_behavior_corpus(
                    corpus_at(root, verification=(whole,)),
                    candidate,
                    root / "out-whole",
                    bun="bun",
                    command_runner=command_runner,
                )

            part_env, whole_env = environments
            self.assertEqual("2/3", part_env["FX_E2E_PART"])
            self.assertNotIn("FX_E2E_PART_LIST", part_env)
            self.assertNotIn("FX_E2E_PART", whole_env)
            self.assertNotIn("FX_E2E_PART_LIST", whole_env)


class CombineTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temporary.name)

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def assert_refused(self, folders: Sequence[pathlib.Path], message: str, **changes: object) -> None:
        destination = self.root / "merged"

        with self.assertRaisesRegex(PgsoError, message):
            distributed.combine_behavior_parts(folders, destination, **combine_arguments(**changes))
        self.assertFalse(destination.exists())

    def test_combines_every_part_into_one_standard_behavior_manifest(self) -> None:
        folders = write_parts(self.root, [part_document(2), part_document(1)])
        destination = self.root / "merged"

        distributed.combine_behavior_parts(folders, destination, **combine_arguments())

        merged = json.loads((destination / "manifest.json").read_text())
        self.assertEqual("passed", merged["status"])
        self.assertEqual("behavior", merged["phase"])
        self.assertEqual(SHARD, merged["shard_id"])
        self.assertEqual(CANDIDATE, merged["artifact_sha256"])
        self.assertEqual([SCENARIO], merged["assigned_scenarios"])
        self.assertEqual(IDENTITY, distributed.identity_from_mapping(merged["identity"]))
        self.assertEqual(1, merged["result"]["passed"])
        self.assertEqual(30.0, merged["result"]["results"][0]["elapsed_seconds"])
        evidence = merged["combined_parts"]["evidence"]
        self.assertEqual(["1/2", "2/2"], [item["selector"] for item in evidence])
        self.assertEqual(
            [hashlib.sha256((folder / "manifest.json").read_bytes()).hexdigest() for folder in (folders[1], folders[0])],
            [item["manifest_sha256"] for item in evidence],
        )
        distributed.aggregate_scenario_shards(
            [merged],
            phase="behavior",
            expected_names=(SCENARIO,),
            expected_identity=IDENTITY,
            expected_artifact_sha256=CANDIDATE,
        )
        self.assertEqual(
            [merged],
            list(distributed._load_documents(destination)),
        )

    def test_every_part_must_be_present_exactly_once(self) -> None:
        self.assert_refused(write_parts(self.root, [part_document(1)]), "expected 2 part folders")
        self.assert_refused(write_parts(self.root, [part_document(1), part_document(1)]), "duplicate behavior part 1/2")
        self.assert_refused(write_parts(self.root, [part_document(1), part_document(3, 2)]), "unexpected behavior part")
        self.assert_refused(
            write_parts(self.root, [part_document(1, 3), part_document(2, 3)]),
            "expected 3 part folders",
            count=3,
        )

    def test_a_failed_or_corrupted_part_is_refused(self) -> None:
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2, status="failed")]),
            "did not pass",
        )
        self.assert_refused(write_parts(self.root, [part_document(1), "{"]), "could not read")

    def test_a_whole_behavior_manifest_is_not_a_part(self) -> None:
        bare = part_document(2, phase="behavior")

        self.assert_refused(write_parts(self.root, [part_document(1), bare]), "is not a behavior part")

    def test_a_stale_or_wrong_candidate_digest_is_refused(self) -> None:
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2, artifact_sha256="e" * 64)]),
            "candidate digest",
        )
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2)]),
            "candidate digest",
            candidate_sha256="f" * 64,
        )
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2)]),
            "SHA-256",
            candidate_sha256="not-a-digest",
        )

    def test_a_part_from_another_shard_or_build_is_refused(self) -> None:
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2, shard_id="behavior-09")]),
            "another shard",
        )
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2)]),
            "source SHA",
            source_sha="f" * 40,
        )
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2)]),
            "target does not match",
            target="x86_64-linux",
        )

    def test_every_part_must_match_the_full_identity(self) -> None:
        other = dataclasses.replace(IDENTITY, corpus_sha256="e" * 64)

        self.assert_refused(
            write_parts(
                self.root,
                [part_document(1), part_document(2, identity=dataclasses.asdict(other))],
            ),
            "identity mismatch: corpus_sha256",
        )

    def test_a_part_must_claim_exactly_its_own_assignment(self) -> None:
        wrong_metadata = part_document(2)
        wrong_metadata["part"] = {**wrong_metadata["part"], "scenario": "verify-sessions"}
        self.assert_refused(write_parts(self.root, [part_document(1), wrong_metadata]), "metadata")

        wrong_count = part_document(2)
        wrong_count["part"] = {**wrong_count["part"], "count": 3}
        self.assert_refused(write_parts(self.root, [part_document(1), wrong_count]), "metadata")

        wrong_assignment = part_document(2, assigned_scenarios=["verify-sessions"])
        self.assert_refused(
            write_parts(self.root, [part_document(1), wrong_assignment]),
            "does not match assignment",
        )

    def test_the_destination_must_be_a_fresh_folder(self) -> None:
        folders = write_parts(self.root, [part_document(1), part_document(2)])
        destination = self.root / "merged"
        destination.mkdir()
        (destination / "keep.txt").write_text("keep", encoding="utf-8")

        with self.assertRaisesRegex(PgsoError, "not empty"):
            distributed.combine_behavior_parts(folders, destination, **combine_arguments())
        self.assertEqual("keep", (destination / "keep.txt").read_text(encoding="utf-8"))
        self.assertEqual(["keep.txt"], sorted(item.name for item in destination.iterdir()))

    def test_a_bare_part_is_refused_by_normal_aggregation(self) -> None:
        with self.assertRaisesRegex(PgsoError, "is a part, not a whole scenario"):
            distributed.aggregate_scenario_shards(
                [part_document(1)],
                phase="behavior",
                expected_names=(SCENARIO,),
                expected_identity=IDENTITY,
                expected_artifact_sha256=CANDIDATE,
            )

    def test_malformed_or_non_finite_part_proofs_are_pgso_errors(self) -> None:
        huge = json.dumps(part_document(2)).replace('"raw_profiles": 0', '"raw_profiles": ' + "9" * 5000)
        self.assert_refused(write_parts(self.root, [part_document(1), huge]), "could not read")
        self.assert_refused(write_parts(self.root, [part_document(1), b"\xff\xfe"]), "could not read")
        self.assert_refused(write_parts(self.root, [part_document(1), b"[]"]), "must be an object")
        nan_elapsed = part_document(2)
        nan_elapsed["result"]["results"][0]["elapsed_seconds"] = float("nan")
        self.assert_refused(write_parts(self.root, [part_document(1), nan_elapsed]), "elapsed time is invalid")

    def test_every_part_must_be_on_the_stable_update_channel(self) -> None:
        dev = dataclasses.asdict(dataclasses.replace(IDENTITY, update_channel="dev"))

        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2, identity=dev)]),
            "update channel is not stable",
        )

    def test_counts_and_indexes_must_be_whole_numbers(self) -> None:
        self.assert_refused(write_parts(self.root, [part_document(1), part_document(2)]), "positive integer", count=2.0)
        self.assert_refused(
            write_parts(self.root, [part_document(1), part_document(2)]),
            "positive integer",
            count=float("nan"),
        )
        floated = part_document(2)
        floated["part"] = {**floated["part"], "index": 2.0}
        self.assert_refused(write_parts(self.root, [part_document(1), floated]), "metadata")

    def test_a_fractional_type_cannot_identify_the_required_part_count(self) -> None:
        floated = part_document(2)
        floated["part"] = {**floated["part"], "count": 2.0}
        self.assert_refused(write_parts(self.root, [part_document(1), floated]), "metadata")

    def test_a_non_positive_count_is_refused(self) -> None:
        for count in (0, -1, True):
            with self.subTest(count=count), self.assertRaisesRegex(PgsoError, "positive integer"):
                distributed.combine_behavior_parts([], self.root / "merged", **combine_arguments(count=count))


if __name__ == "__main__":
    unittest.main()
