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
        self.assertEqual(by_name["macos"].measure, select_checks.Measure("e2e", "tests/e2e/macos-platform-tests.json"))
        macos_files = select_checks.resolve_e2e_measure(select_checks.REPO_ROOT, by_name["macos"].measure.value)
        self.assertIn("cli.test.ts", macos_files)
        self.assertEqual(by_name["mcp-conformance"].measure.kind, "commands")
        for libfx_group in ("sdk", "sdk-model", "macos-sdk-native"):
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


class MacosAllowlistSkipTests(unittest.TestCase):
    """Tests for the explicit macOS skip allow list in scripts/select_checks.py."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.groups = select_checks.read_groups_dir(select_checks.REPO_ROOT / select_checks.GROUPS)
        tracked = [line for line in select_checks.git("ls-files", "-z").split("\0") if line]
        cls.own_files = select_checks.group_own_files(select_checks.REPO_ROOT, cls.groups, tracked)
        cls.group_map = {
            "group:macos": {"src/main.zig", "src/core/shared/io.zig"},
            "group:macos-sdk-native": {"src/napi_core_main.zig", "src/acp/server.zig"},
        }

    def chosen(
        self,
        changed: list[str],
        *,
        labels: list[str] = (),
        event: str = "pull_request",
        coverage: dict[str, set[str]] | None = None,
    ) -> dict[str, list[str]]:
        return select_checks.select_groups(
            changed,
            self.groups,
            self.own_files,
            self.group_map if coverage is None else coverage,
            labels,
            event=event,
        )

    def test_only_allowed_files_skip_macos(self) -> None:
        cases = (
            ["scripts/pgso/ir_size.py", "scripts/pgso/tests/test_ir_size.py"],
            ["scripts/pgso/unit_tests.py", "scripts/pgso/stale.py", "scripts/pgso/parallel_native.py"],
            ["scripts/pgso/README.md", "scripts/pgso/workloads/lib/harness.ts", "scripts/tests/test_child_process.py"],
            [".github/workflows/maintenance.yml", ".github/workflows/release-dry-run.yml", "scripts/release_guard.py"],
            ["docs/architecture.md", "README.md", "CONTRIBUTING.md", "src/core/AGENTS.md", "src/core/recovery/LAWS.md"],
            ["benchmarks/check_budgets.py", "benchmarks/check_budgets_test.py", "benchmarks/agent-capacity.md"],
            ["scripts/check-public-surface.sh", "ci/arch-v2/run.py", "tests/tla/README.md"],
        )
        for changed in cases:
            with self.subTest(changed=changed):
                self.assertTrue(select_checks.macos_skip_allowed(changed))
                result = self.chosen(changed)
                self.assertNotIn("macos", result)
                self.assertNotIn("macos-sdk-native", result)

    def test_one_non_allowed_file_runs_macos(self) -> None:
        cases = (
            (["scripts/pgso/ir_size.py", "src/main.zig"], "macos"),
            (["scripts/pgso/ir_size.py", "src/napi_core_main.zig"], "macos-sdk-native"),
            (["docs/architecture.md", "build.zig"], "macos"),
            (["docs/architecture.md", "build.zig.zon"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/smoke-binary.sh"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/tests/test_macos_signing.py"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/tests/test_signed_macos.py"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/compare_signed_macos.py"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/pgso/qualify.py"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/pgso/outliner_suffix.py"], "macos"),
            (["scripts/pgso/ir_size.py", "scripts/sign-and-notarize-macos.sh"], "macos"),
            (["benchmarks/check_budgets.py", "benchmarks/activity_progress.zig"], "macos"),
            (["benchmarks/check_budgets.py", "benchmarks/session_list_fixture.py"], "macos"),
            (["docs/architecture.md", "sdk/node.js"], "macos-sdk-native"),
            (["docs/architecture.md", "tests/e2e/cli.test.ts"], "macos"),
            (["docs/architecture.md", "tests/e2e/tmux-helpers.test.ts"], "macos"),
            (["docs/architecture.md", "scripts/tmux_commands.json"], "macos"),
            (["docs/architecture.md", "scripts/tmux_scan_cases.json"], "macos"),
            (["docs/architecture.md", ".github/workflows/release.yml"], "macos"),
            (["docs/architecture.md", ".github/workflows/sign-macos-arm64-from-run.yml"], "macos"),
            (["docs/architecture.md", ".github/workflows/publish-libfx.yml"], "macos"),
            (["docs/architecture.md", ".github/actions/setup-pgso/action.yml"], "macos"),
            (["docs/architecture.md", ".github/actions/setup-llvm/action.yml"], "macos"),
        )
        for changed, expected_group in cases:
            with self.subTest(changed=changed):
                self.assertFalse(select_checks.macos_skip_allowed(changed))
                result = self.chosen(changed)
                self.assertIn(expected_group, result)

    def test_unknown_path_not_on_allowlist_is_rejected_by_allowlist(self) -> None:
        for path in (
            "unlisted-top-level.txt",
            "scripts/new_unknown_helper.py",
            "benchmarks/new_unknown_helper.py",
            "benchmarks/session_list_fixture.py",
            "sdk/README.md",
            "src/builtins/system_prompt.md",
            ".github/release-draft/release.yml",
            ".github/workflows/new-workflow.yml",
        ):
            with self.subTest(path=path):
                self.assertFalse(select_checks.is_macos_skip_allowed(path))
                self.assertFalse(select_checks.macos_skip_allowed([path]))

    def test_rename_from_allowed_to_non_allowed_runs_macos(self) -> None:
        from unittest import mock
        from scripts.tests.git_env import run_git

        identity = {
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            run_git(root, "init", "-q")
            (root / "scripts/pgso/tests").mkdir(parents=True)
            (root / "scripts/pgso/tests/note.py").write_text("x = 1\n", encoding="utf-8")
            run_git(root, "add", "-A")
            run_git(root, "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base", **identity)
            base = run_git(root, "rev-parse", "HEAD").strip()

            (root / "src").mkdir()
            run_git(root, "mv", "scripts/pgso/tests/note.py", "src/main.zig")
            run_git(root, "-c", "commit.gpgsign=false", "commit", "-q", "-m", "rename", **identity)
            head = run_git(root, "rev-parse", "HEAD").strip()

            with mock.patch.object(select_checks, "REPO_ROOT", root):
                changed = select_checks.changed_files(base, head)
            self.assertEqual(changed, ["scripts/pgso/tests/note.py", "src/main.zig"])
            self.assertFalse(select_checks.macos_skip_allowed(changed))
            self.assertIn("macos", self.chosen(changed))

    def test_deleted_non_allowed_file_runs_macos(self) -> None:
        changed = ["scripts/smoke-binary.sh"]
        self.assertFalse(select_checks.macos_skip_allowed(changed))
        self.assertIn("macos", self.chosen(changed))

    def test_empty_diff_does_not_skip_macos(self) -> None:
        self.assertFalse(select_checks.macos_skip_allowed([]))
        result = self.chosen([])
        self.assertIn("macos", result)
        self.assertIn("macos-sdk-native", result)

    def test_workflow_and_action_changes_run_macos(self) -> None:
        for path in (
            ".github/workflows/pr.yml",
            ".github/actions/setup-zig/action.yml",
            ".github/actions/save-zig-cache/action.yml",
            ".github/actions/binary-size-report/action.yml",
            "scripts/select_checks.py",
            "scripts/ci_gate.py",
            "scripts/ci_checks/platform.json",
        ):
            with self.subTest(path=path):
                self.assertFalse(select_checks.is_macos_skip_allowed(path))
                result = self.chosen([path])
                self.assertIn("macos", result)
                self.assertIn("macos-sdk-native", result)

    def test_non_pull_request_events_always_run_macos(self) -> None:
        for event in ("push", "merge_group", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assertFalse(select_checks.event_allows_macos_skip(event))
                result = self.chosen(["scripts/pgso/ir_size.py"], event=event)
                self.assertIn("macos", result)
                self.assertIn("macos-sdk-native", result)

    def test_label_overrides_allowlist_skip(self) -> None:
        result = self.chosen(["scripts/pgso/ir_size.py"], labels=["ci:macos"])
        self.assertIn("macos", result)
        self.assertIn("macos-sdk-native", result)

    def test_no_file_read_by_any_pr_yml_macos_job_is_on_the_allowlist(self) -> None:
        """Evidence guard: every file run, imported, or indirectly read by any
        macos-15 job in pr.yml — including tests/e2e/macos-platform-tests.json
        files, sdk/tests/test-node-napi.mjs child scripts, their indirect file
        references, and workflows read by macOS Python tests — must be rejected
        by is_macos_skip_allowed."""
        import json
        import posixpath
        import re
        from scripts.tests.job_files import files_and_what_they_load, files_git_would_track, files_job_runs
        from scripts.tests.workflow_text import workflow_jobs

        root = select_checks.REPO_ROOT
        tracked = files_git_would_track(root)
        pr_yml = (root / ".github/workflows/pr.yml").read_text(encoding="utf-8")
        jobs = workflow_jobs(pr_yml)
        macos_jobs = [name for name, body in jobs.items() if "runs-on: macos-" in body]
        self.assertEqual(
            sorted(macos_jobs),
            ["macos-build", "macos-e2e", "macos-sdk-native", "macos-store-lock", "macos-unit"],
        )

        job_inputs: set[str] = {
            ".github/workflows/pr.yml",
            ".github/actions/setup-zig/action.yml",
            ".github/actions/binary-size-report/action.yml",
            "build.zig",
            "build.zig.zon",
            "build_cold_blobs.zig",
            "build_test_env.zig",
            "scripts/sign-and-notarize-macos.sh",
            "tests/fuzz/targets.json",
        }
        for job_name in macos_jobs:
            job_inputs |= files_job_runs(root, jobs[job_name])
        for group in self.groups:
            if group.name in select_checks.MACOS_GROUPS:
                job_inputs |= set(group.covers)
                job_inputs |= set(group.own)
                job_inputs |= self.own_files.get(group.name, set())

        # Expand indirect TS/JS test inputs: macos-platform-tests.json tests,
        # store-lock driver, and test-node-napi.mjs child scripts.
        mac_e2e_list = json.loads((root / "tests/e2e/macos-platform-tests.json").read_text(encoding="utf-8"))
        e2e_files = set().union(
            *select_checks.own_files_of(root, {f"tests/e2e/{name}": f"tests/e2e/{name}" for name in mac_e2e_list}).values()
        )
        store_lock_files = files_and_what_they_load(root, {"tests/tla/drivers/mcp_host/store-lock-budget.test.ts"})
        napi_text = (root / "sdk/tests/test-node-napi.mjs").read_text(encoding="utf-8")
        napi_children = [f"sdk/tests/{name}" for name in re.findall(r'"(test-[^"]+\.mjs)"', napi_text)]
        self.assertGreater(len(napi_children), 20)
        napi_files = set().union(
            *select_checks.own_files_of(root, {p: p for p in ["sdk/tests/test-node-napi.mjs", "sdk/node.js", *napi_children]}).values()
        )
        ts_js_inputs = e2e_files | store_lock_files | napi_files
        job_inputs |= ts_js_inputs
        job_inputs |= {p for p in tracked if p.startswith("tests/e2e/fixtures/")}

        # Scan TS/JS test files for indirect repo file references (join/resolve,
        # new URL(..., import.meta.url), and direct repo path literals).
        join_repo = re.compile(r"""(?:join|resolve)\(\s*(?:REPO_ROOT|repoRoot|ROOT)\s*,([^)]+)\)""")
        join_dir = re.compile(r"""(?:join|resolve)\(\s*(?:import\.meta\.dir|__dirname|FIXTURES_DIR)\s*,([^)]+)\)""")
        new_url = re.compile(r"""new\s+URL\(\s*["'](\.\.?/[^"']+)["']\s*,\s*import\.meta\.url\s*\)""")
        quoted = re.compile(r"""["']([^"'\n]+)["']""")
        repo_lit = re.compile(r"""["']((?:benchmarks|scripts|sdk|src|tests|docs|\.github|\.fx)/[\w./-]+)["']""")
        for rel_file in sorted(ts_js_inputs):
            text = (root / rel_file).read_text(encoding="utf-8", errors="replace")
            code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("//"))
            parent = posixpath.dirname(rel_file)
            for match in join_repo.finditer(code):
                parts = quoted.findall(match.group(1))
                if parts:
                    candidate = posixpath.normpath(posixpath.join(*parts))
                    if candidate in tracked:
                        job_inputs.add(candidate)
            for match in join_dir.finditer(code):
                parts = quoted.findall(match.group(1))
                if parts:
                    candidate = posixpath.normpath(posixpath.join(parent, *parts))
                    if candidate in tracked:
                        job_inputs.add(candidate)
            for match in new_url.finditer(code):
                candidate = posixpath.normpath(posixpath.join(parent, match.group(1)))
                if candidate in tracked:
                    job_inputs.add(candidate)
            for match in repo_lit.finditer(code):
                if match.group(1) in tracked:
                    job_inputs.add(match.group(1))

        # Scan Python files loaded by macOS jobs for `REPO_ROOT / ...` file reads
        # and follow local `uses: ./` references from any workflows they read.
        py_repo_path = re.compile(r"""REPO_ROOT((?:\s*/\s*["'][^"']+["'])+)""")
        workflows_pending: list[str] = []
        for rel_file in sorted(p for p in job_inputs if p.endswith(".py") and (root / p).is_file()):
            text = (root / rel_file).read_text(encoding="utf-8", errors="replace")
            for match in py_repo_path.finditer(text):
                parts = quoted.findall(match.group(1))
                if parts:
                    candidate = posixpath.normpath(posixpath.join(*parts))
                    if candidate in tracked:
                        job_inputs.add(candidate)
                        if candidate.endswith((".yml", ".yaml")):
                            workflows_pending.append(candidate)
        seen_workflows: set[str] = set()
        while workflows_pending:
            wf = workflows_pending.pop()
            if wf in seen_workflows or wf not in tracked:
                continue
            seen_workflows.add(wf)
            for line in (root / wf).read_text(encoding="utf-8", errors="replace").splitlines():
                local = re.search(r"uses:\s+\./(\S+)", line)
                if local:
                    target = local.group(1)
                    if not target.endswith((".yml", ".yaml")):
                        target = posixpath.join(target, "action.yml")
                    if target in tracked:
                        job_inputs.add(target)
                        workflows_pending.append(target)

        # Sanity-check that our indirect scanner actually found the known tricky inputs.
        for must_find in (
            "benchmarks/session_list_fixture.py",
            "scripts/tmux_commands.json",
            "scripts/tmux_scan_cases.json",
            "scripts/pgso/qualify.py",
            ".github/workflows/release.yml",
            ".github/workflows/sign-macos-arm64-from-run.yml",
            ".github/workflows/publish-libfx.yml",
            ".github/actions/setup-pgso/action.yml",
            ".github/actions/setup-llvm/action.yml",
        ):
            self.assertIn(must_find, job_inputs)

        leaked = sorted(path for path in job_inputs if select_checks.is_macos_skip_allowed(path))
        self.assertEqual(leaked, [], f"macOS job inputs matched MACOS_SKIP_ALLOWLIST: {leaked}")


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
        self.assertFalse(plan["macos_skip"])
        self.assertGreater(len(plan["checks"]), 0)
        self.assertGreater(len(plan["shards"]), 0)
        self.assertIn("e2e", plan["groups"])
        self.assertIn("macos", plan["groups"])
        self.assertIn("macos-sdk-native", plan["groups"])


if __name__ == "__main__":
    unittest.main()
