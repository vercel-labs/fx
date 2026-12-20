"""Tests for scripts/select_checks.py. The `PlantedPullRequests` cases are the
selector's planted test pull requests: each is a change with the checks it
must run, so a selector that misses one fails here first."""

from __future__ import annotations

import pathlib
import tempfile
import unittest

from scripts import select_checks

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
        root = self.tree({"map.json": '{"version": 1, "checks": {"e2e:a.test.ts": ["src/main.zig"], "e2e:gone.test.ts": []}}'})
        self.assertEqual(select_checks.read_map(root / "map.json", ["e2e:a.test.ts"]), {"e2e:a.test.ts": {"src/main.zig"}})
        self.assertIsNone(select_checks.read_map(root / "missing.json", ["e2e:a.test.ts"]))

    def test_a_map_of_another_version_is_refused(self) -> None:
        root = self.tree({"map.json": '{"version": 2, "checks": {}}'})
        with self.assertRaises(select_checks.SelectError):
            select_checks.read_map(root / "map.json", [])


if __name__ == "__main__":
    unittest.main()
