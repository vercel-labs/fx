"""Tests for scripts/select_checks.py. The `PlantedPullRequests` cases are the
selector's planted test pull requests: each is a change with the checks it
must run, so a selector that misses one fails here first."""

from __future__ import annotations

import json
import pathlib
import random
import re
import tempfile
import unittest

from scripts import select_checks, zig_text

OWN = {
    "e2e:resume.test.ts": {"tests/e2e/resume.test.ts", "tests/e2e/tmux-helpers.ts"},
    "e2e:doctor.test.ts": {"tests/e2e/doctor.test.ts", "tests/e2e/tmux-helpers.ts", "tests/e2e/usage-fakes.ts"},
    "e2e:cli.test.ts": {"tests/e2e/cli.test.ts"},
}
MAP = {
    "e2e:resume.test.ts": {"src/main.zig", "src/core/session/session.zig", "src/core/shared/io.zig"},
    "e2e:doctor.test.ts": {"src/main.zig", "src/core/cli/doctor_runtime.zig", "src/core/shared/io.zig"},
    "e2e:cli.test.ts": {"src/main.zig", "src/core/cli/cli_surface.zig"},
}
IMPORTERS = {
    "src/core/session/new_part.zig": {"src/core/session/session.zig", "src/main.zig"},
    "src/core/unreached.zig": set(),
}


def importers_of(path: str) -> set[str]:
    return IMPORTERS.get(path, set())


def chosen(changed: list[str], coverage: dict[str, set[str]] | None = MAP, own: dict[str, set[str]] = OWN) -> tuple[bool, list[str]]:
    selection = select_checks.select(changed, own, coverage, importers_of)
    return selection.all, sorted(selection.reasons)


class PlantedPullRequests(unittest.TestCase):
    def test_a_change_to_one_area_runs_only_the_checks_that_ran_it(self) -> None:
        self.assertEqual(chosen(["src/core/session/session.zig"]), (False, ["e2e:resume.test.ts"]))

    def test_a_shared_file_runs_every_check_that_ran_it(self) -> None:
        self.assertEqual(chosen(["src/core/shared/io.zig"]), (False, ["e2e:doctor.test.ts", "e2e:resume.test.ts"]))

    def test_a_new_file_runs_the_checks_that_ran_its_importers(self) -> None:
        self.assertEqual(chosen(["src/core/session/new_part.zig"]), (False, ["e2e:cli.test.ts", "e2e:doctor.test.ts", "e2e:resume.test.ts"]))

    def test_a_file_no_mapped_file_imports_runs_everything(self) -> None:
        self.assertEqual(chosen(["src/core/unreached.zig"])[0], True)

    def test_a_shared_test_helper_runs_every_check_that_imports_it(self) -> None:
        self.assertEqual(chosen(["tests/e2e/tmux-helpers.ts"]), (False, ["e2e:doctor.test.ts", "e2e:resume.test.ts"]))

    def test_a_check_file_runs_itself(self) -> None:
        self.assertEqual(chosen(["tests/e2e/cli.test.ts"]), (False, ["e2e:cli.test.ts"]))

    def test_the_build_runs_everything(self) -> None:
        for path in ("build.zig", ".github/workflows/ci.yml", "scripts/select_checks.py", "tests/e2e/bun.lock"):
            self.assertTrue(chosen([path])[0], path)

    def test_docs_run_nothing(self) -> None:
        self.assertEqual(chosen(["docs/reference.md", "README.md", ".fx/skills/zig/SKILL.md", "RULES.md"]), (False, []))

    def test_a_fixture_no_check_imports_runs_everything(self) -> None:
        self.assertTrue(chosen(["tests/e2e/fixtures/mcp-modern-stdio.mjs"])[0])

    def test_a_non_zig_file_under_src_runs_everything(self) -> None:
        self.assertTrue(chosen(["src/core/themes/dark.json"])[0])

    def test_a_guide_under_src_or_tests_runs_nothing(self) -> None:
        self.assertEqual(chosen(["tests/e2e/AGENTS.md", "src/AGENTS.md", "src/core/recovery/LAWS.md", "tests/tla/README.md"]), (False, []))

    def test_other_markdown_under_tests_runs_everything(self) -> None:
        self.assertTrue(chosen(["tests/e2e/real-path-corpus/cases/notes.md"])[0])

    def test_files_with_checks_of_their_own_run_no_end_to_end_check(self) -> None:
        self.assertEqual(chosen(["sdk/engine.js", "benchmarks/startup.sh", "scripts/rule_ids.py"]), (False, []))

    def test_without_a_map_a_zig_change_runs_everything(self) -> None:
        self.assertTrue(chosen(["src/core/session/session.zig"], coverage=None)[0])

    def test_a_check_the_map_does_not_know_runs_for_any_zig_change(self) -> None:
        own = {**OWN, "e2e:new.test.ts": {"tests/e2e/new.test.ts"}}
        self.assertEqual(chosen(["src/core/session/session.zig"], own=own), (False, ["e2e:new.test.ts", "e2e:resume.test.ts"]))

    def test_zig_source_audits_run_for_any_zig_change_even_with_empty_or_partial_coverage(self) -> None:
        own = {
            **OWN,
            "e2e:tui-direct-write-audit.test.ts": {"tests/e2e/tui-direct-write-audit.test.ts"},
            "e2e:tmux-helpers.test.ts": {"tests/e2e/tmux-helpers.test.ts"},
        }
        coverage = {
            **MAP,
            "e2e:tui-direct-write-audit.test.ts": set(),
            "e2e:tmux-helpers.test.ts": {"src/main.zig"},
        }
        selection = select_checks.select(["src/core/session/session.zig"], own, coverage, importers_of)
        self.assertFalse(selection.all)
        self.assertEqual(
            sorted(selection.reasons),
            ["e2e:resume.test.ts", "e2e:tmux-helpers.test.ts", "e2e:tui-direct-write-audit.test.ts"],
        )
        for audit in select_checks.ZIG_SOURCE_AUDITS:
            self.assertIn("it statically audits Zig source files, and src/core/session/session.zig changed", selection.reasons[audit])
        # Docs-only changes still do not trigger static Zig source audits.
        self.assertEqual(chosen(["docs/reference.md", "README.md"], coverage=coverage, own=own), (False, []))

    def test_every_zig_source_audit_exists_and_has_a_shard_weight(self) -> None:
        checks = select_checks.checks_in(select_checks.REPO_ROOT)
        manifest = json.loads((select_checks.REPO_ROOT / select_checks.WEIGHTS).read_text(encoding="utf-8"))
        weighted = {entry["file"] for entry in manifest}
        self.assertTrue(select_checks.ZIG_SOURCE_AUDITS)
        for audit in select_checks.ZIG_SOURCE_AUDITS:
            self.assertIn(audit, checks)
            self.assertIn(audit.removeprefix("e2e:"), weighted)

    def test_every_test_source_audit_exists_and_has_a_shard_weight(self) -> None:
        checks = select_checks.checks_in(select_checks.REPO_ROOT)
        manifest = json.loads((select_checks.REPO_ROOT / select_checks.WEIGHTS).read_text(encoding="utf-8"))
        weighted = {entry["file"] for entry in manifest}
        self.assertTrue(select_checks.TEST_SOURCE_AUDITS)
        for audit, prefixes, suffixes in select_checks.TEST_SOURCE_AUDITS:
            self.assertIn(audit, checks)
            self.assertIn(audit.removeprefix("e2e:"), weighted)
            self.assertTrue(prefixes)
            self.assertTrue(suffixes)

    def test_non_e2e_test_suites_avoid_all_e2e_while_keeping_static_audits(self) -> None:
        own = {
            **OWN,
            "e2e:cli.test.ts": {"tests/e2e/cli.test.ts", "tests/evals/eval-helpers.ts"},
            "e2e:tmux-helpers.test.ts": {"tests/e2e/tmux-helpers.test.ts", "tests/evals/live-vercel-runner.ts"},
            "e2e:ci-shards.test.ts": {"tests/e2e/ci-shards.test.ts"},
        }
        # Non-script files in standalone suites run no E2E checks (even without a map).
        for path in (
            "tests/tla/mcp/Client.tla",
            "tests/tla/unowned_model/Spec.cfg",
            "tests/tla/session_manager/system-design.md",
            "tests/sim/image/Dockerfile",
            "tests/fuzz/targets.json",
            "tests/fuzz/corpus/acp_decode/seed",
            "tests/evals/prompt-suite/case.json",
        ):
            with self.subTest(non_script=path):
                self.assertEqual(chosen([path], own=own), (False, []))
                self.assertEqual(chosen([path], coverage=None, own=own), (False, []))

        # TLA+ scripts/TS files run only the two static-audit E2E checks.
        for path in (
            "tests/tla/drivers/mcp/driver.ts",
            "tests/tla/drivers/graph.mjs",
            "tests/tla/lib/tlc.sh",
        ):
            with self.subTest(tla_script=path):
                self.assertEqual(
                    chosen([path], coverage=None, own=own),
                    (False, ["e2e:ci-shards.test.ts", "e2e:tmux-helpers.test.ts"]),
                )

        # Other standalone-suite scripts/TS files run only tmux-helpers.test.ts.
        for path in (
            "tests/sim/stories/x.ts",
            "tests/sim/report.sh",
            "tests/evals/agent-quality-ab.test.ts",
            "tests/evals/helper.mjs",
            "tests/evals/helper.cjs",
            "tests/evals/helper.mts",
            "tests/evals/helper.cts",
            "tests/evals/helper.tsx",
            "tests/evals/helper.js",
            "tests/tla/drivers/helper.cjs",
        ):
            with self.subTest(other_script=path):
                self.assertEqual(chosen([path], coverage=None, own=own), (False, ["e2e:tmux-helpers.test.ts"]))

        # E2E-imported files under tests/evals/ still trigger their importing checks.
        self.assertEqual(chosen(["tests/evals/eval-helpers.ts"], own=own), (False, ["e2e:cli.test.ts"]))
        self.assertEqual(chosen(["tests/evals/live-vercel-runner.ts"], own=own), (False, ["e2e:tmux-helpers.test.ts"]))

        # src/, tests/e2e/, tests/fixtures/, and unknown tests/<dir>/ still stay guarded.
        for path in (
            "src/core/themes/dark.json",
            "src/core/unreached.zig",
            "tests/e2e/new-helper.ts",
            "tests/e2e/fixtures/mcp-modern-stdio.mjs",
            "tests/e2e/real-path-corpus/run.ts",
            "tests/fixtures/v1-sessions/manifest.json",
            "tests/new-suite/foo.ts",
        ):
            with self.subTest(guarded=path):
                self.assertTrue(chosen([path], own=own)[0])
        mapped = {**MAP, "e2e:tmux-helpers.test.ts": set(), "e2e:ci-shards.test.ts": set()}
        self.assertEqual(
            chosen(["src/core/session/session.zig"], coverage=mapped, own=own),
            (False, ["e2e:resume.test.ts", "e2e:tmux-helpers.test.ts"]),
        )

    def test_real_repo_non_e2e_selection_and_group_triggers(self) -> None:
        checks = select_checks.checks_in(select_checks.REPO_ROOT)
        e2e_own = select_checks.own_files_of(select_checks.REPO_ROOT, checks)
        groups = select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)

        # TLA+ and fuzz files skip E2E all=True while still selecting their own groups.
        tla_sel = select_checks.select(["tests/tla/mcp/Client.tla"], e2e_own, {}, lambda _: set())
        self.assertEqual((tla_sel.all, sorted(tla_sel.reasons)), (False, []))
        self.assertIn("tla-mcp", select_checks.select_groups(["tests/tla/mcp/Client.tla"], groups, {}))

        fuzz_sel = select_checks.select(["tests/fuzz/corpus/acp_decode/seed"], e2e_own, {}, lambda _: set())
        self.assertEqual((fuzz_sel.all, sorted(fuzz_sel.reasons)), (False, []))
        fuzz_groups = select_checks.select_groups(["tests/fuzz/corpus/acp_decode/seed"], groups, {})
        self.assertIn("fuzz", fuzz_groups)
        self.assertIn("fuzz:acp_decode", fuzz_groups)

        # Real E2E-imported eval helpers still select importing E2E checks.
        eval_sel = select_checks.select(["tests/evals/eval-helpers.ts"], e2e_own, {}, lambda _: set())
        self.assertFalse(eval_sel.all)
        self.assertGreater(len(eval_sel.reasons), 100)
        self.assertIn("e2e:tmux-helpers.test.ts", eval_sel.reasons)

        live_sel = select_checks.select(["tests/evals/live-vercel-runner.ts"], e2e_own, {}, lambda _: set())
        self.assertEqual((live_sel.all, sorted(live_sel.reasons)), (False, ["e2e:tmux-helpers.test.ts"]))

    def test_fuzz_non_e2e_test_suite_selection(self) -> None:
        rng = random.Random(0x20261230)
        own = {
            **OWN,
            "e2e:cli.test.ts": {"tests/e2e/cli.test.ts", "tests/evals/eval-helpers.ts"},
            "e2e:tmux-helpers.test.ts": {"tests/e2e/tmux-helpers.test.ts"},
            "e2e:ci-shards.test.ts": {"tests/e2e/ci-shards.test.ts"},
        }
        non_e2e_pool = [
            "tests/tla/a/Spec.tla",
            "tests/tla/a/Spec.cfg",
            "tests/tla/a/DESIGN.md",
            "tests/tla/a/README.md",
            "tests/tla/drivers/a/driver.ts",
            "tests/tla/drivers/a/run.sh",
            "tests/tla/drivers/a/graph.mjs",
            "tests/sim/stories/a.ts",
            "tests/sim/image/Dockerfile",
            "tests/evals/a.test.ts",
            "tests/evals/prompt-suite/a.json",
            "tests/fuzz/targets.json",
            "tests/fuzz/corpus/x/0001",
            "tests/fuzz/AGENTS.md",
        ]
        guarded_pool = [
            "tests/e2e/new-helper.ts",
            "tests/e2e/fixtures/mcp-modern-stdio.mjs",
            "tests/fixtures/v1-sessions/manifest.json",
            "tests/unknown/a.ts",
            "src/core/themes/dark.json",
        ]
        for case_idx in range(300):
            changed = rng.sample(non_e2e_pool, rng.randint(1, 5))
            if case_idx % 4 == 0:
                changed.append("tests/evals/eval-helpers.ts")
            if case_idx % 5 == 0:
                changed.append(rng.choice(guarded_pool))
            cov = None if case_idx % 2 == 0 else MAP
            selection = select_checks.select(changed, own, cov, importers_of)
            expect_all = any(p in guarded_pool for p in changed)
            self.assertEqual(selection.all, expect_all, f"case={case_idx} changed={changed}")
            if not expect_all:
                want_tmux = any(
                    p.endswith((".ts", ".mts", ".cts", ".js", ".mjs", ".cjs", ".tsx", ".sh")) and p != "tests/evals/eval-helpers.ts"
                    for p in changed
                )
                want_shards = any(p.startswith("tests/tla/") and p.endswith((".ts", ".mjs", ".sh")) for p in changed)
                want_cli = "tests/evals/eval-helpers.ts" in changed
                self.assertEqual("e2e:tmux-helpers.test.ts" in selection.reasons, want_tmux, changed)
                self.assertEqual("e2e:ci-shards.test.ts" in selection.reasons, want_shards, changed)
                self.assertEqual("e2e:cli.test.ts" in selection.reasons, want_cli, changed)

    def test_fuzz_zig_source_audits_selection(self) -> None:
        rng = random.Random(0x20261229)
        audits = ("e2e:tmux-helpers.test.ts", "e2e:tui-direct-write-audit.test.ts")
        own = {
            **OWN,
            "e2e:tmux-helpers.test.ts": {"tests/e2e/tmux-helpers.test.ts"},
            "e2e:tui-direct-write-audit.test.ts": {"tests/e2e/tui-direct-write-audit.test.ts"},
        }
        owners: dict[str, set[str]] = {}
        for check, files in own.items():
            for path in files:
                owners.setdefault(path, set()).add(check)

        mapped_zig = [
            "src/core/session/session.zig",
            "src/core/shared/io.zig",
            "src/core/cli/doctor_runtime.zig",
            "src/core/cli/cli_surface.zig",
            "src/main.zig",
            "src/core/session/new_part.zig",
        ]
        zig_paths = [*mapped_zig, "src/core/unreached.zig"]
        src_non_zig = [
            "src/core/themes/dark.json",
            "src/AGENTS.md",
            "src/core/recovery/LAWS.md",
            "src/core/ODD.ZIG",
        ]
        docs_and_ignored = [
            "docs/reference.md",
            "README.md",
            ".fx/skills/zig/SKILL.md",
            "RULES.md",
            "sdk/engine.js",
            "benchmarks/startup.sh",
            "scripts/rule_ids.py",
        ]
        test_paths = [
            "tests/e2e/cli.test.ts",
            "tests/e2e/resume.test.ts",
            "tests/e2e/tmux-helpers.ts",
            "tests/e2e/tmux-helpers.test.ts",
            "tests/e2e/tui-direct-write-audit.test.ts",
            "tests/e2e/fixtures/mcp-modern-stdio.mjs",
            "tests/e2e/AGENTS.md",
            "tests/e2e/real-path-corpus/cases/notes.md",
        ]
        build_paths = [
            "build.zig",
            ".github/workflows/pr.yml",
            "scripts/select_checks.py",
            "tests/e2e/bun.lock",
        ]
        all_paths = zig_paths + src_non_zig + docs_and_ignored + test_paths + build_paths

        saw_zig_partial = 0
        saw_no_zig_non_all = 0
        saw_everything = 0
        saw_guarded = 0
        saw_odd_case_zig = 0

        for case_idx in range(600):
            # Bias half the cases away from EVERYTHING/guarded-all triggers so
            # both partial-selection and full-selection paths get deep coverage.
            if case_idx % 2 == 0:
                pool = mapped_zig + docs_and_ignored + [
                    "src/AGENTS.md",
                    "src/core/recovery/LAWS.md",
                    "tests/e2e/cli.test.ts",
                    "tests/e2e/resume.test.ts",
                    "tests/e2e/tmux-helpers.ts",
                    "tests/e2e/AGENTS.md",
                ]
            else:
                pool = all_paths
            changed = rng.sample(pool, rng.randint(1, 5))

            cov_kind = rng.choice(("empty", "partial", "full", "none"))
            if cov_kind == "none":
                coverage: dict[str, set[str]] | None = None
            elif cov_kind == "empty":
                coverage = {**MAP, audits[0]: set(), audits[1]: set()}
            elif cov_kind == "partial":
                coverage = {
                    **MAP,
                    audits[0]: set(rng.sample(mapped_zig, rng.randint(0, 2))),
                    audits[1]: set(rng.sample(mapped_zig, rng.randint(0, 2))),
                }
            else:
                full_set = set(mapped_zig)
                coverage = {**MAP, audits[0]: set(full_set), audits[1]: set(full_set)}

            ran_by: dict[str, set[str]] = {}
            for check, files in (coverage or {}).items():
                for path in files:
                    ran_by.setdefault(path, set()).add(check)

            expected_all = False
            has_src_zig = False
            for path in set(changed):
                if select_checks.starts_with(path, select_checks.EVERYTHING):
                    expected_all = True
                    saw_everything += 1
                    continue
                if path in owners:
                    continue
                if path.startswith("src/") and path.endswith(".zig"):
                    has_src_zig = True
                    if coverage is None:
                        expected_all = True
                        continue
                    if path not in ran_by:
                        reached = {c for imp in importers_of(path) for c in ran_by.get(imp, ())}
                        if not reached:
                            expected_all = True
                    continue
                if (
                    select_checks.starts_with(path, select_checks.NOTHING)
                    or pathlib.PurePosixPath(path).name in select_checks.GUIDE_NAMES
                    or (path.endswith(".md") and not select_checks.starts_with(path, select_checks.GUARDED))
                ):
                    continue
                if select_checks.starts_with(path, select_checks.GUARDED):
                    expected_all = True
                    saw_guarded += 1
                    if path == "src/core/ODD.ZIG":
                        saw_odd_case_zig += 1

            selection = select_checks.select(changed, own, coverage, importers_of)
            self.assertEqual(selection.all, expected_all, f"case={case_idx} changed={changed} cov={cov_kind}")
            if not expected_all:
                if has_src_zig:
                    saw_zig_partial += 1
                else:
                    saw_no_zig_non_all += 1
                for audit in audits:
                    owned_changed = any(p in own[audit] for p in changed)
                    want_selected = has_src_zig or owned_changed
                    self.assertEqual(
                        audit in selection.reasons,
                        want_selected,
                        f"case={case_idx} audit={audit} changed={changed} cov={cov_kind}",
                    )
                    if has_src_zig:
                        self.assertTrue(
                            any("it statically audits Zig source files" in r for r in selection.reasons[audit]),
                            f"case={case_idx} audit={audit} reasons={selection.reasons.get(audit)}",
                        )

        self.assertGreater(saw_zig_partial, 100)
        self.assertGreater(saw_no_zig_non_all, 30)
        self.assertGreater(saw_everything, 30)
        self.assertGreater(saw_guarded, 30)
        self.assertGreater(saw_odd_case_zig, 5)


class OutputTests(unittest.TestCase):
    def test_every_check_runs_with_its_reason(self) -> None:
        selection = select_checks.select(["build.zig"], OWN, MAP, importers_of)
        output = selection.as_json(OWN)
        self.assertEqual(output["checks"], sorted(OWN))
        self.assertEqual(output["reasons"]["e2e:cli.test.ts"], ["every check runs"])

    def test_a_chosen_check_says_why(self) -> None:
        selection = select_checks.select(["src/core/cli/cli_surface.zig"], OWN, MAP, importers_of)
        self.assertEqual(selection.as_json(OWN)["reasons"], {"e2e:cli.test.ts": ["it ran src/core/cli/cli_surface.zig"]})


class ShardTests(unittest.TestCase):
    MANIFEST = [
        {"file": "a.test.ts", "weight": 400},
        {"file": "b.test.ts", "weight": 100},
        {"file": "c.test.ts", "weight": 90, "parts": 3},
        {"file": "d.test.ts", "weight": 50},
    ]

    def test_a_split_file_runs_as_its_parts(self) -> None:
        self.assertEqual(
            select_checks.units_of(self.MANIFEST, ["c.test.ts", "d.test.ts"]),
            [("c.test.ts#1/3", 30), ("c.test.ts#2/3", 30), ("c.test.ts#3/3", 30), ("d.test.ts", 50)],
        )

    def test_a_file_with_no_run_time_is_an_error(self) -> None:
        with self.assertRaises(select_checks.SelectError):
            select_checks.units_of(self.MANIFEST, ["new.test.ts"])

    def test_jobs_take_about_the_target_time(self) -> None:
        units = select_checks.units_of(self.MANIFEST, ["a.test.ts", "b.test.ts", "c.test.ts", "d.test.ts"])
        jobs = select_checks.pack(units, 300)
        self.assertEqual(jobs, [["a.test.ts"], ["b.test.ts", "c.test.ts#3/3"], ["c.test.ts#1/3", "c.test.ts#2/3", "d.test.ts"]])
        self.assertEqual(sorted(unit for job in jobs for unit in job), sorted(name for name, _ in units))

    def test_no_units_no_jobs_and_a_cap_on_jobs(self) -> None:
        self.assertEqual(select_checks.pack([], 300), [])
        units = [(f"{index}.test.ts", 1000) for index in range(10)]
        self.assertEqual(len(select_checks.pack(units, 300, most=4)), 4)


class ImportTests(unittest.TestCase):
    def tree(self, files: dict[str, str]) -> pathlib.Path:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)
        return root

    def test_own_files_follow_relative_imports(self) -> None:
        root = self.tree(
            {
                "tests/e2e/a.test.ts": 'import { x } from "./helper";\nimport { y } from "../evals/eval-helpers";\nimport { z } from "node:fs";\n',
                "tests/e2e/helper.ts": 'export { w } from "./deep";\n',
                "tests/e2e/deep.ts": "export const w = 1;\n",
                "tests/evals/eval-helpers.ts": "export const y = 1;\n",
            }
        )
        checks = select_checks.checks_in(root)
        self.assertEqual(checks, {"e2e:a.test.ts": "tests/e2e/a.test.ts"})
        self.assertEqual(
            select_checks.own_files_of(root, checks),
            {"e2e:a.test.ts": {"tests/e2e/a.test.ts", "tests/e2e/helper.ts", "tests/e2e/deep.ts", "tests/evals/eval-helpers.ts"}},
        )

    def test_a_map_names_only_known_checks(self) -> None:
        root = self.tree({"map.json": '{"version": 1, "checks": {"e2e:a.test.ts": ["src/a.zig"], "e2e:gone.test.ts": []}}'})
        self.assertEqual(select_checks.read_map(root / "map.json", ["e2e:a.test.ts"]), {"e2e:a.test.ts": {"src/a.zig"}})
        self.assertIsNone(select_checks.read_map(root / "missing.json", ["e2e:a.test.ts"]))

    def test_a_map_of_another_version_is_refused(self) -> None:
        root = self.tree({"map.json": '{"version": 2, "checks": {}}'})
        with self.assertRaises(select_checks.SelectError):
            select_checks.read_map(root / "map.json", [])


class GroupTests(unittest.TestCase):
    GROUPS = [
        select_checks.Group(
            name="tla-mcp",
            covers=("src/mcp/", "src/core/mcp_host/"),
            own=("tests/tla/mcp/", "tests/tla/drivers/mcp/driver.ts"),
            labels=("ci:tla-mcp",),
            jobs=("tla-mcp",),
            measure=select_checks.Measure("commands", ("bun test ./tests/tla/drivers/mcp_host/",)),
            seconds=577,
        ),
        select_checks.Group(
            name="tla-hooks",
            covers=("src/hooks/",),
            own=("tests/tla/hooks/",),
            jobs=("tla-hooks",),
        ),
        select_checks.Group(
            name="sdk",
            covers=("src/acp/",),
            own=("sdk/",),
            labels=("ci:sdk",),
            jobs=("sdk-wasm", "sdk-napi"),
            measure=select_checks.Measure("libfx", ()),
        ),
        select_checks.Group(
            name="macos",
            covers=("src/core/hosts/native_keychain.zig",),
            own=(),
            labels=("macos", "ci:macos"),
            jobs=("macos",),
            measure=select_checks.Measure("e2e", "tests/e2e/macos-platform-tests.json"),
        ),
        select_checks.Group(
            name="fuzz",
            covers=(),
            own=("tests/fuzz/targets.json",),
            labels=("ci:fuzz",),
            jobs=("fuzz-plan", "fuzz-search"),
        ),
        select_checks.Group(
            name="fuzz:acp_decode",
            covers=("src/acp/acp_decode_fuzz.zig",),
            own=("tests/fuzz/corpus/acp_decode/",),
            jobs=(),
            measure=select_checks.Measure("zig-test", "acp_decode"),
        ),
    ]
    OWN_FILES = {
        "tla-mcp": {
            "tests/tla/mcp/Client.tla",
            "tests/tla/drivers/mcp/driver.ts",
            "tests/e2e/tmux-helpers.ts",
            "tests/e2e/fx-spawn.ts",
        },
        "tla-hooks": {"tests/tla/hooks/Hooks.tla"},
        "sdk": {"sdk/engine.js", "sdk/README.md"},
        "macos": set(),
        "fuzz": {"tests/fuzz/targets.json"},
        "fuzz:acp_decode": set(),
    }
    GROUP_MAP = {
        "group:tla-mcp": {"src/mcp/client.zig", "src/core/shared/net_connect.zig"},
        "group:macos": {"src/ui/shell_runtime.zig", "src/core/shared/io.zig"},
        "group:sdk": {"src/acp/server.zig", "src/core/session_manager/log.zig"},
        "group:fuzz:acp_decode": {"src/acp/acp_decode_fuzz.zig", "src/core/shared/utf8.zig"},
    }

    def chosen(
        self,
        changed: list[str],
        labels: list[str] = [],
        coverage: dict[str, set[str]] | None = GROUP_MAP,
    ) -> dict[str, list[str]]:
        return select_checks.select_groups(changed, self.GROUPS, self.OWN_FILES, coverage, labels)

    def tree(self, files: dict[str, str]) -> pathlib.Path:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text, encoding="utf-8")
        return root

    def test_a_covered_folder_change_runs_the_group(self) -> None:
        result = self.chosen(["src/mcp/client.zig"])
        self.assertEqual(list(result), ["tla-mcp"])
        self.assertEqual(result["tla-mcp"], ["it covers src/mcp/client.zig"])

    def test_a_file_in_the_measured_group_map_runs_the_group(self) -> None:
        result = self.chosen(["src/core/shared/net_connect.zig"])
        self.assertEqual(list(result), ["tla-mcp"])
        self.assertEqual(result["tla-mcp"], ["it ran src/core/shared/net_connect.zig"])

    def test_groups_do_not_follow_zig_imports(self) -> None:
        # Even if a file is imported by a covered module, it does not trigger
        # a group unless it is in covers or in the group's measured map entry.
        self.assertEqual(self.chosen(["src/core/config/experiments.zig"]), {})

    def test_a_pure_model_without_measure_uses_covers_only(self) -> None:
        # Without a coverage map, pure models (no `measure`) still ignore
        # unrelated src/ changes, while measured groups run as "not measured yet".
        result = self.chosen(["src/core/unrelated.zig"], coverage=None)
        self.assertNotIn("tla-hooks", result)
        self.assertEqual(result["tla-mcp"], ["not measured yet"])
        self.assertEqual(result["macos"], ["not measured yet"])
        self.assertEqual(result["sdk"], ["not measured yet"])
        self.assertEqual(result["fuzz:acp_decode"], ["not measured yet"])
        self.assertIn("fuzz", result)

    def test_a_measured_group_missing_from_map_runs_on_any_src_change_with_reason(self) -> None:
        partial_map = {k: v for k, v in self.GROUP_MAP.items() if k != "group:sdk"}
        result = self.chosen(["src/core/unrelated.zig"], coverage=partial_map)
        self.assertEqual(result, {"sdk": ["not measured yet"]})
        # Docs and guides under src/ do not trigger unmeasured groups.
        self.assertEqual(self.chosen(["docs/a.md", "src/core/AGENTS.md", "src/core/README.md"], coverage=partial_map), {})

    def test_choosing_a_fuzz_target_also_chooses_the_fuzz_meta_group(self) -> None:
        result = self.chosen(["src/core/shared/utf8.zig"])
        self.assertEqual(sorted(result), ["fuzz", "fuzz:acp_decode"])
        self.assertEqual(result["fuzz:acp_decode"], ["it ran src/core/shared/utf8.zig"])
        self.assertEqual(result["fuzz"], ["a fuzz target group was chosen"])

    def test_an_own_file_change_runs_the_group(self) -> None:
        result = self.chosen(["tests/tla/mcp/Client.tla"])
        self.assertEqual(list(result), ["tla-mcp"])
        self.assertEqual(result["tla-mcp"], ["its own file tests/tla/mcp/Client.tla changed"])

    def test_a_ts_import_of_an_own_file_runs_the_group(self) -> None:
        root = self.tree(
            {
                "tests/tla/drivers/mcp/driver.ts": 'import { start } from "../../../e2e/tmux-helpers";\n',
                "tests/e2e/tmux-helpers.ts": 'import { spawn } from "./fx-spawn";\n',
                "tests/e2e/fx-spawn.ts": "export const spawn = 1;\n",
                "tests/tla/mcp/Client.tla": "---- MODULE Client ----\n",
            }
        )
        tracked = [
            "tests/tla/drivers/mcp/driver.ts",
            "tests/e2e/tmux-helpers.ts",
            "tests/e2e/fx-spawn.ts",
            "tests/tla/mcp/Client.tla",
        ]
        own = select_checks.group_own_files(root, self.GROUPS, tracked)
        self.assertIn("tests/e2e/fx-spawn.ts", own["tla-mcp"])
        result = select_checks.select_groups(["tests/e2e/fx-spawn.ts"], self.GROUPS, own, self.GROUP_MAP)
        self.assertEqual(list(result), ["tla-mcp"])
        self.assertEqual(result["tla-mcp"], ["its own file tests/e2e/fx-spawn.ts changed"])

    def test_a_label_runs_the_group(self) -> None:
        result = self.chosen(["docs/reference.md"], labels=["macos"])
        self.assertEqual(list(result), ["macos"])
        self.assertEqual(result["macos"], ["the pull request has the label macos"])

    def test_everything_runs_every_group(self) -> None:
        for path in ("build.zig", ".github/workflows/pr.yml", "scripts/select_checks.py", "scripts/ci_gate.py", "scripts/ci_checks/tla.json"):
            with self.subTest(path=path):
                result = self.chosen([path])
                self.assertEqual(sorted(result), ["fuzz", "fuzz:acp_decode", "macos", "sdk", "tla-hooks", "tla-mcp"])

    def test_docs_and_guides_run_no_group(self) -> None:
        self.assertEqual(
            self.chosen(["docs/reference.md", "README.md", "RULES.md", "src/mcp/AGENTS.md", "src/mcp/LAWS.md", "src/mcp/README.md", "sdk/AGENTS.md"]),
            {},
        )

    def test_sdk_readme_inside_own_folder_still_runs_sdk(self) -> None:
        # sdk/tests/test-durable-core.mjs reads sdk/README.md directly.
        self.assertEqual(list(self.chosen(["sdk/README.md"])), ["sdk"])

    def test_read_groups_dir_reads_sorted_files_and_validates_uniqueness(self) -> None:
        root = self.tree(
            {
                "ci_checks/b.json": '{"version": 1, "groups": {"sdk": {"own": ["sdk/"], "jobs": ["sdk-wasm"], "measure": {"libfx": ["npm run --prefix sdk test:node-napi"]}, "seconds": 60}}}',
                "ci_checks/a.json": '{"version": 1, "groups": {"e2e": {"jobs": ["e2e"]}, "mcp": {"covers": ["src/mcp/"], "jobs": ["tla-mcp"], "measure": {"commands": ["bun test ./x"]}, "seconds": 45, "why": "MCP model"}}}',
            }
        )
        groups = select_checks.read_groups_dir(root / "ci_checks")
        self.assertEqual([group.name for group in groups], ["e2e", "mcp", "sdk"])
        self.assertEqual(groups[1].jobs, ("tla-mcp",))
        self.assertEqual(groups[1].measure, select_checks.Measure("commands", ("bun test ./x",)))
        self.assertEqual(groups[1].seconds, 45)
        self.assertEqual(groups[2].measure, select_checks.Measure("libfx", ("npm run --prefix sdk test:node-napi",)))
        self.assertEqual(groups[2].seconds, 60)

    def test_duplicate_group_across_files_is_an_error(self) -> None:
        root = self.tree(
            {
                "ci_checks/a.json": '{"version": 1, "groups": {"mcp": {"covers": ["src/mcp/"], "jobs": ["a"]}}}',
                "ci_checks/b.json": '{"version": 1, "groups": {"mcp": {"covers": ["src/acp/"], "jobs": ["b"]}}}',
            }
        )
        with self.assertRaisesRegex(select_checks.SelectError, "duplicate group mcp"):
            select_checks.read_groups_dir(root / "ci_checks")

    def test_duplicate_job_across_files_or_groups_is_an_error(self) -> None:
        root = self.tree(
            {
                "ci_checks/a.json": '{"version": 1, "groups": {"g1": {"covers": ["src/mcp/"], "jobs": ["shared-job"]}}}',
                "ci_checks/b.json": '{"version": 1, "groups": {"g2": {"covers": ["src/acp/"], "jobs": ["shared-job"]}}}',
            }
        )
        with self.assertRaisesRegex(select_checks.SelectError, "job shared-job is in both g1 and g2"):
            select_checks.read_groups_dir(root / "ci_checks")

        with self.assertRaisesRegex(select_checks.SelectError, "lists job dup more than once"):
            select_checks.read_groups({"version": 1, "groups": {"g1": {"covers": ["src/mcp/"], "jobs": ["dup", "dup"]}}})

        with self.assertRaisesRegex(select_checks.SelectError, "job dup is in both g1 and g2"):
            select_checks.read_groups(
                {
                    "version": 1,
                    "groups": {
                        "g1": {"covers": ["src/mcp/"], "jobs": ["dup"]},
                        "g2": {"covers": ["src/acp/"], "jobs": ["dup"]},
                    },
                }
            )

    def test_invalid_group_entries_are_refused(self) -> None:
        bad = [
            {"version": 2, "groups": {}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "extra": []}}},
            {"version": 1, "groups": {"g": {"jobs": ["j"]}}},
            {"version": 1, "groups": {"g": {"covers": ["sdk/"]}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "jobs": "not-a-list"}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"unknown": []}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"e2e": ["cli.test.ts"], "commands": ["echo hi"]}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"e2e": []}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"e2e": ["../bad.test.ts"]}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"e2e": "/abs/list.json"}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"commands": []}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"libfx": []}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"libfx": ["   "]}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"zig-test": ""}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "measure": {"zig-test": ["a"]}}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "seconds": 0}}},
            {"version": 1, "groups": {"g": {"covers": ["src/a/"], "seconds": True}}},
        ]
        for data in bad:
            with self.subTest(data=data), self.assertRaises(select_checks.SelectError):
                select_checks.read_groups(data)

    def test_resolve_e2e_measure_reads_json_file_at_runtime(self) -> None:
        root = self.tree({"tests/e2e/list.json": '["cli.test.ts", "runner.test.ts"]\n'})
        self.assertEqual(select_checks.resolve_e2e_measure(root, "tests/e2e/list.json"), ["cli.test.ts", "runner.test.ts"])
        self.assertEqual(select_checks.resolve_e2e_measure(root, ("cli.test.ts",)), ["cli.test.ts"])
        with self.assertRaises(select_checks.SelectError):
            select_checks.resolve_e2e_measure(root, "tests/e2e/missing.json")

    def test_the_real_groups_folder_loads_with_e2e_and_measures(self) -> None:
        groups = select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        by_name = {group.name: group for group in groups}
        self.assertIn("e2e", by_name)
        self.assertEqual(by_name["e2e"].jobs, ("e2e",))
        self.assertIsNone(by_name["macos"].measure)
        self.assertIsNone(by_name["macos-sdk-native"].measure)
        self.assertIn("src/core/hosts/native_keychain.zig", by_name["macos"].covers)
        self.assertIn("src/core/shared/process_group.zig", by_name["macos"].covers)
        self.assertEqual(by_name["mcp-conformance"].measure.kind, "commands")
        for libfx_group in ("sdk", "sdk-model"):
            self.assertEqual(by_name[libfx_group].measure.kind, "libfx")
            self.assertGreater(len(by_name[libfx_group].measure.value), 0)
        self.assertEqual(by_name["fuzz:acp_decode"].measure, select_checks.Measure("zig-test", "acp_decode"))
        self.assertIsNone(by_name["tla-hooks"].measure)
        self.assertIn("sdk", by_name)
        self.assertIn("sdk-model", by_name)
        self.assertIn("examples", by_name)
        # sdk-wasm and sdk-napi are always-on so every PR catches WASM and
        # N-API compile breaks, so neither belongs to any group.
        all_group_jobs = {job for group in groups for job in group.jobs}
        self.assertNotIn("sdk-wasm", all_group_jobs)
        self.assertNotIn("sdk-napi", all_group_jobs)

    def test_shell_command_driver_files_do_not_fan_out_to_lib_groups(self) -> None:
        groups = select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        tracked = [line for line in select_checks.git("ls-files", "-z").split("\0") if line]
        own = select_checks.group_own_files(select_checks.REPO_ROOT, groups, tracked)
        for path in (
            "tests/tla/drivers/shell_command/bridge.ts",
            "tests/tla/drivers/shell_command/scenarios.ts",
        ):
            with self.subTest(path=path):
                owners = sorted(name for name, files in own.items() if path in files)
                self.assertEqual(owners, [])
        self.assertEqual(
            select_checks.ts_imports(select_checks.REPO_ROOT, "tests/tla/drivers/lib/context.test.ts"),
            ["tests/tla/drivers/lib/context.ts"],
        )


class CliAllTests(unittest.TestCase):
    def test_all_flag_chooses_every_check_and_every_group(self) -> None:
        import io
        import json
        from contextlib import redirect_stdout

        buf = io.StringIO()
        with redirect_stdout(buf):
            code = select_checks.main(["select_checks", "--all"])
        self.assertEqual(code, 0)
        plan = json.loads(buf.getvalue())
        self.assertTrue(plan["all"])
        self.assertGreater(len(plan["checks"]), 0)
        self.assertGreater(len(plan["shards"]), 0)
        self.assertIn("e2e", plan["groups"])
        self.assertIn("macos", plan["groups"])
        self.assertIn("macos-e2e", plan["groups"])
        self.assertIn("macos-sdk-native", plan["groups"])

    def test_all_with_exclude_group_macos_e2e_keeps_other_macos_groups(self) -> None:
        import io
        import json
        from contextlib import redirect_stderr, redirect_stdout

        buf = io.StringIO()
        with redirect_stdout(buf):
            code = select_checks.main(["select_checks", "--all", "--exclude-group", "macos-e2e"])
        self.assertEqual(code, 0)
        plan = json.loads(buf.getvalue())
        self.assertNotIn("macos-e2e", plan["groups"])
        self.assertIn("macos", plan["groups"])
        self.assertIn("macos-sdk-native", plan["groups"])
        self.assertIn("e2e", plan["groups"])

        err = io.StringIO()
        with redirect_stderr(err):
            bad_unknown = select_checks.main(["select_checks", "--all", "--exclude-group", "nonexistent"])
        self.assertEqual(bad_unknown, 1)
        self.assertIn("unknown excluded group", err.getvalue())

        err2 = io.StringIO()
        with redirect_stderr(err2):
            bad_without_all = select_checks.main(["select_checks", "HEAD~1", "HEAD", "--exclude-group", "macos-e2e"])
        self.assertEqual(bad_without_all, 1)
        self.assertIn("--exclude-group requires --all", err2.getvalue())

    def test_pr_macos_selection_always_includes_macos_e2e(self) -> None:
        groups = select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        chosen_by_path = select_checks.select_groups(["src/core/hosts/native_keychain.zig"], groups, own_files={})
        self.assertIn("macos", chosen_by_path)
        self.assertIn("macos-e2e", chosen_by_path)

        chosen_by_label = select_checks.select_groups(["docs/reference.md"], groups, own_files={}, labels=["ci:macos"])
        self.assertIn("macos", chosen_by_label)
        self.assertIn("macos-e2e", chosen_by_label)

        unchosen = select_checks.select_groups(["docs/reference.md"], groups, own_files={})
        self.assertNotIn("macos", unchosen)
        self.assertNotIn("macos-e2e", unchosen)


def _strip_zig_comments_and_strings(text: str) -> str:
    """Return Zig source with line comments, string literals, and multiline
    string lines replaced by empty quotes so code-marker scans ignore prose."""
    lines: list[str] = []
    for line in zig_text.lines(text):
        if line.lstrip().startswith("\\\\"):
            lines.append("")
            continue
        out: list[str] = []
        i = 0
        while i < len(line):
            ch = line[i]
            if line.startswith("//", i):
                break
            if ch in "\"'":
                end = i + 1
                while end < len(line) and line[end] != ch:
                    end += 2 if line[end] == "\\" else 1
                out.append(ch + ch)
                i = end + 1
                continue
            out.append(ch)
            i += 1
        lines.append("".join(out))
    return "\n".join(lines)


class MacosCoverageSelfCheckTests(unittest.TestCase):
    """Self-checking guard for `scripts/ci_checks/platform.json`: every `src/`
    file with Darwin-specific or macOS-divergent POSIX markers must appear in
    `macos` or `macos-sdk-native` covers/own unless explicitly allowlisted."""

    CODE_MARKERS: dict[str, re.Pattern[str]] = {
        "os_tag": re.compile(
            r"\b(?:isDarwin|isBSD|isApple)\b"
            r"|os\.tag\s*[!=]=\s*\.(?:macos|linux|ios)\b"
            r"|switch\s*\([^)]*os\.tag\)"
        ),
        "socket_flags_unsupported": re.compile(r"\bsocket_flags_unsupported\b"),
        "ofmt_macho": re.compile(r"\bofmt\s*[!=]=\s*\.macho\b|\b_dyld_get_image_header\b|\bstd\.macho\b"),
        "darwin_c_calls": re.compile(
            r"\bstd\.c\.darwin\b|\bproc_pidinfo\b|\bposix_spawn\b|\bF_FULLFSYNC\b|\bclonefile\b|\bfcopyfile\b"
        ),
        "aarch64_asm": re.compile(r"cpu\.arch\s*==\s*\.aarch64\b"),
        "termios": re.compile(r"\btermios\b|\btcsetattr\b|\btcgetattr\b"),
        "sigaction": re.compile(r"\bsigaction\b|\bsigprocmask\b"),
        "kill_pgid": re.compile(r"\b(?:posix|c)\.kill\s*\(\s*-|\bkillpg\b"),
        "waitpid_wait4": re.compile(r"\bwaitpid\b|\bwait4\b"),
        "flock": re.compile(r"\bflock\b"),
        "mmap": re.compile(r"\bstd\.(?:posix|c)\.mmap\b"),
        "poll": re.compile(r"\bstd\.(?:posix|c)\.poll\b"),
    }
    TEXT_MARKERS: dict[str, re.Pattern[str]] = {
        "case_insensitive_fs": re.compile(
            r"case[- ]insensitive.{0,40}(?:disk|fs|filesystem|file system|apfs|hfs)",
            re.IGNORECASE,
        ),
    }

    # Explicit false positives: each file matches a marker above without
    # carrying macOS-divergent production behavior. Kept exact so stale entries
    # fail and new files cannot slip past macOS coverage silently.
    ALLOWLIST: dict[str, str] = {
        "src/acp/server.zig": "Test-only std.posix.poll on a local wakeup pipe.",
        "src/core/agent/runtime/tests/authority_lifetime.zig": "Test-only anonymous mmap behind a poisoning allocator (same on macOS and Linux).",
        "src/core/app/app_callbacks.zig": "Linux-only glibc mallinfo2 test (skipped on macOS).",
        "src/core/app/app_render_runtime.zig": "Test-only std.posix.poll on a local wakeup pipe.",
        "src/core/app/app_upgrade_runtime.zig": "Test-only std.posix.poll on a local wakeup pipe.",
        "src/core/mcp_host/runtime.zig": "Test-only std.posix.poll on a local wakeup pipe.",
        "src/core/permissions/control_file_targets.zig": "Pure path/case-folding table for APFS/HFS+ (deterministic on Linux and macOS).",
        "src/core/permissions/permissions.zig": "Pure path/case-folding policy referencing APFS/HFS+ (deterministic on Linux and macOS).",
        "src/core/session/session_adapter.zig": "Test-only SIGXFSZ ignore around RLIMIT_FSIZE; storage/flock/fsync live in covered session_manager/storage.zig and session_layout.zig.",
        "src/core/shared/name_fold.zig": "Pure Unicode/APFS case-folding table (deterministic on Linux and macOS).",
        "src/core/subagent/tool_host.zig": "Test-only std.posix.poll on a local wakeup pipe.",
        "src/core/tooling/tool_admission.zig": "Test-only os.tag skip for captured non-TTY shell session test (POSIX macOS/Linux only).",
        "src/core/workspace/turn_capture.zig": "Only switches os.tag against .wasi/.freestanding (macOS and Linux share else).",
        "src/coverage_runtime.zig": "Linux-only LLVM coverage runtime (skipped on macOS).",
        "src/main.zig": "Only switches os.tag against .windows/.wasi/.freestanding (macOS and Linux share else).",
        "src/tsan_mremap.zig": "Linux-only ThreadSanitizer mremap helper (covered by tsan).",
    }

    def scan_src_markers(self) -> dict[str, list[str]]:
        src_root = select_checks.REPO_ROOT / "src"
        hits: dict[str, list[str]] = {}
        for path in sorted(src_root.rglob("*.zig")):
            rel = path.relative_to(select_checks.REPO_ROOT).as_posix()
            text = zig_text.read(path)
            code = _strip_zig_comments_and_strings(text)
            matched = [name for name, pat in self.CODE_MARKERS.items() if pat.search(code)]
            matched.extend(name for name, pat in self.TEXT_MARKERS.items() if pat.search(text))
            if matched:
                hits[rel] = matched
        return hits

    def test_every_src_file_with_darwin_or_posix_markers_is_covered_or_allowlisted(self) -> None:
        groups = {
            group.name: group
            for group in select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        }
        covered_prefixes = (
            groups["macos"].covers
            + groups["macos"].own
            + groups["macos-sdk-native"].covers
            + groups["macos-sdk-native"].own
        )
        hits = self.scan_src_markers()

        uncovered = {
            path: markers
            for path, markers in hits.items()
            if not select_checks.starts_with(path, covered_prefixes) and path not in self.ALLOWLIST
        }
        self.assertEqual(
            uncovered,
            {},
            "src/ files with Darwin/POSIX markers missing from macos covers/own "
            f"(add to scripts/ci_checks/platform.json or document in ALLOWLIST): {uncovered}",
        )

        # Keep the allowlist exact: every entry must still match a marker and
        # not duplicate an already-covered file.
        stale = sorted(path for path in self.ALLOWLIST if path not in hits)
        self.assertEqual(stale, [], f"stale entries in ALLOWLIST no longer match markers: {stale}")
        redundant = sorted(path for path in self.ALLOWLIST if select_checks.starts_with(path, covered_prefixes))
        self.assertEqual(redundant, [], f"entries in ALLOWLIST are already covered: {redundant}")

    def test_every_macos_platform_e2e_file_is_in_macos_own(self) -> None:
        groups = {
            group.name: group
            for group in select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        }
        own = set(groups["macos"].own)
        platform_tests = json.loads(
            (select_checks.REPO_ROOT / "tests" / "e2e" / "macos-platform-tests.json").read_text(encoding="utf-8")
        )
        missing = sorted(f"tests/e2e/{name}" for name in platform_tests if f"tests/e2e/{name}" not in own)
        self.assertEqual(missing, [], f"macos-platform-tests.json entries missing from macos.own: {missing}")

    def test_macos_sdk_native_own_covers_package_cjs_and_spawned_tests(self) -> None:
        groups = select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        tracked = select_checks.git("ls-files").splitlines()
        own = select_checks.group_own_files(select_checks.REPO_ROOT, groups, tracked)["macos-sdk-native"]
        self.assertIn("sdk/package.json", own)
        self.assertIn("sdk/node.cjs", own)
        self.assertIn("sdk/node.js", own)
        spawned_tests = [p for p in tracked if p.startswith("sdk/tests/test-") and p.endswith(".mjs")]
        self.assertGreater(len(spawned_tests), 20)
        for path in spawned_tests:
            self.assertIn(path, own)


if __name__ == "__main__":
    unittest.main()
