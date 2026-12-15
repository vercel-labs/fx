"""Tests for scripts/check_architecture_ratchet.py, on small fixture trees and
on a copy of the repository's own folders."""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import check_architecture_ratchet as ratchet
from scripts import zig_facts
from scripts.zig_imports import import_path

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
FOLDERS = tuple(dict.fromkeys(folder for rule in ratchet.RULES for folder in rule.sources + rule.targets))


def write_tree(root: pathlib.Path, files: dict[str, str], baseline: dict[str, int] | None = None) -> None:
    """Writes `files` under `root`, every folder the rules name, and the
    baseline, unless it is None."""
    for folder in FOLDERS:
        (root / folder).mkdir(parents=True, exist_ok=True)
    (root / ratchet.BASELINE).parent.mkdir(exist_ok=True)
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")
    if baseline is not None:
        write_baseline(root, baseline)


def write_baseline(root: pathlib.Path, counts: dict[str, int]) -> None:
    (root / ratchet.BASELINE).write_text(json.dumps(counts), encoding="utf-8")


def read_baseline(root: pathlib.Path) -> dict[str, int]:
    return json.loads((root / ratchet.BASELINE).read_text(encoding="utf-8"))


AGENT_IMPORT = 'const agent = @import("../core/agent/agent_loop.zig");\n'


class FixtureTreeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def check(self, files: dict[str, str], baseline: dict[str, int] | None, write: bool = False) -> ratchet.Result:
        write_tree(self.root, files, baseline)
        return ratchet.check(self.root, write=write)

    def test_a_new_ui_import_of_core_agent_fails_and_names_its_line(self) -> None:
        result = self.check({"src/ui/footer.zig": 'const std = @import("std");\n' + AGENT_IMPORT}, {})
        self.assertEqual(
            [
                "src/ui/footer.zig: 1 imports of src/core/agent/, src/core/session/, src/core/tooling/, src/core/permissions/, "
                "src/core/app/, 0 allowed (tui-to-engine; the fx-architect v2 work removes these imports, so add none):",
                "  src/ui/footer.zig:2 imports src/core/agent/agent_loop.zig",
            ],
            result.problems,
        )

    def test_a_count_at_the_baseline_passes(self) -> None:
        result = self.check({"src/ui/footer.zig": AGENT_IMPORT}, {"src/ui/footer.zig": 1})
        self.assertEqual([], result.problems)
        self.assertIn(f"tui-to-engine: 1 imports, 1 in {ratchet.BASELINE}", result.notes)

    def test_one_more_import_in_a_counted_file_fails(self) -> None:
        text = AGENT_IMPORT + 'const session = @import("../core/session/session.zig");\n'
        result = self.check({"src/ui/footer.zig": text}, {"src/ui/footer.zig": 1})
        self.assertEqual(3, len(result.problems))
        self.assertIn("1 allowed", result.problems[0])

    def test_removing_an_import_lowers_the_count_and_passes_with_a_note(self) -> None:
        result = self.check({"src/ui/footer.zig": AGENT_IMPORT}, {"src/ui/footer.zig": 2})
        self.assertEqual([], result.problems)
        self.assertIn(f"1 files have fewer imports than {ratchet.BASELINE} allows. Lower it with: {ratchet.WRITE_COMMAND}", result.notes)
        self.assertIn("  src/ui/footer.zig: 1 imports, 2 allowed", result.notes)

    def test_a_deleted_file_lowers_the_count_and_passes(self) -> None:
        result = self.check({}, {"src/ui/gone.zig": 3})
        self.assertEqual([], result.problems)
        self.assertIn("  src/ui/gone.zig: 0 imports, 3 allowed", result.notes)

    def test_each_target_folder_counts_and_others_do_not(self) -> None:
        text = "".join(
            f'const m{i} = @import("{path}");\n'
            for i, path in enumerate(
                (
                    "../core/agent/a.zig",
                    "../core/session/b.zig",
                    "../core/tooling/c.zig",
                    "../core/permissions/d.zig",
                    "../core/app/e.zig",
                    "../core/config/f.zig",
                    "../core/skills/g.zig",
                    "../core/agents/h.zig",
                    "std",
                    "build_options",
                )
            )
        )
        found = ratchet.counts_of(self.found({"src/ui/deep/x.zig": text.replace("../core", "../../core")}))
        self.assertEqual({"src/ui/deep/x.zig": 5}, found)

    def test_engine_imports_of_ui_and_core_app_count(self) -> None:
        files = {
            folder + "x.zig": 'const ui = @import("../../ui/render.zig");\nconst app = @import("../app/app.zig");\n'
            for folder in ratchet.ENGINE
        }
        files["src/core/agent/y.zig"] = 'const config = @import("../config/config.zig");\nconst session = @import("../session/s.zig");\n'
        found = ratchet.counts_of(self.found(files))
        self.assertEqual({folder + "x.zig": 2 for folder in ratchet.ENGINE}, found)

    def test_files_outside_the_rules_are_not_read(self) -> None:
        files = {
            "src/core/app/app.zig": 'const ui = @import("../../ui/render.zig");\n',
            "src/core/config/c.zig": 'const ui = @import("../../ui/render.zig");\n',
            "src/main.zig": 'const ui = @import("ui/render.zig");\n',
        }
        self.assertEqual([], self.found(files))

    def test_an_import_in_a_comment_or_string_does_not_count_and_one_in_a_test_does(self) -> None:
        text = (
            '// const agent = @import("../core/agent/a.zig");\n'
            'const s = "@import(\\"../core/agent/b.zig\\")";\n'
            'test "x" {\n    _ = @import("../core/session/c.zig");\n}\n'
        )
        found = self.found({"src/ui/x.zig": text})
        self.assertEqual([ratchet.Crossing("src/ui/x.zig", 4, "src/core/session/c.zig")], found)

    def test_a_second_import_of_one_file_counts_once(self) -> None:
        text = AGENT_IMPORT + 'test "x" {\n    _ = @import("../core/agent/agent_loop.zig");\n}\n'
        self.assertEqual({"src/ui/x.zig": 1}, ratchet.counts_of(self.found({"src/ui/x.zig": text})))

    def test_a_path_that_leaves_and_comes_back_counts(self) -> None:
        text = 'const a = @import("../ui/../core/./agent/a.zig");\n'
        self.assertEqual([ratchet.Crossing("src/ui/x.zig", 1, "src/core/agent/a.zig")], self.found({"src/ui/x.zig": text}))

    def test_an_import_through_a_link_into_a_target_folder_counts(self) -> None:
        write_tree(self.root, {"src/core/agent/a.zig": "", "src/ui/x.zig": 'const a = @import("alias.zig");\n'})
        os.symlink("../core/agent/a.zig", self.root / "src/ui/alias.zig")
        found = ratchet.crossings(self.root)
        self.assertEqual([ratchet.Crossing("src/ui/x.zig", 1, "src/ui/alias.zig")], found)

    def test_a_link_and_a_direct_import_of_one_file_count_once(self) -> None:
        # The deep review of #6593: the second import was counted by its path
        # as written, so one file counted twice.
        text = 'const a = @import("alias.zig");\nconst b = @import("../core/agent/a.zig");\nconst c = @import("other.zig");\n'
        write_tree(self.root, {"src/core/agent/a.zig": "", "src/ui/x.zig": text})
        os.symlink("../core/agent/a.zig", self.root / "src/ui/alias.zig")
        os.symlink("alias.zig", self.root / "src/ui/other.zig")
        found = ratchet.crossings(self.root)
        self.assertEqual([ratchet.Crossing("src/ui/x.zig", 1, "src/ui/alias.zig")], found)

    def test_a_baseline_error_is_made_safe_to_print(self) -> None:
        # The deep review of #6593: the error went to stderr as it was.
        write_tree(self.root, {})
        error = ratchet.count_baseline.BaselineError("cannot read \x1b[2J\u202e")
        with mock.patch.object(ratchet.count_baseline, "read", side_effect=error):
            result = ratchet.check(self.root)
        self.assertEqual(["cannot read \\x1b[2J\\u202e"], result.problems)

    def test_a_file_zig_cannot_parse_fails_the_check(self) -> None:
        write_tree(self.root, {"src/ui/x.zig": "const = ;\n"})
        with self.assertRaisesRegex(ratchet.CheckError, "^src/ui/x.zig: "):
            ratchet.check(self.root)

    def test_a_named_folder_that_is_gone_fails(self) -> None:
        write_tree(self.root, {}, {})
        shutil.rmtree(self.root / "src/core/permissions")
        result = ratchet.check(self.root)
        self.assertEqual(["src/core/permissions/ is named in the check but is not a folder in the tree"], result.problems)

    def test_a_missing_baseline_fails_and_write_makes_it(self) -> None:
        result = self.check({"src/ui/x.zig": AGENT_IMPORT}, None)
        self.assertEqual([f"{ratchet.BASELINE} is missing. Write it with: {ratchet.WRITE_COMMAND}"], result.problems)
        result = ratchet.check(self.root, write=True)
        self.assertEqual([], result.problems)
        self.assertEqual({"src/ui/x.zig": 1}, read_baseline(self.root))

    def test_a_baseline_that_is_not_counts_fails(self) -> None:
        write_tree(self.root, {})
        (self.root / ratchet.BASELINE).write_text('{"src/ui/x.zig": -1}', encoding="utf-8")
        result = ratchet.check(self.root)
        self.assertEqual(1, len(result.problems))
        self.assertIn("count of 0 or more", result.problems[0])

    def test_write_lowers_the_baseline_and_drops_files_at_zero(self) -> None:
        result = self.check({"src/ui/x.zig": AGENT_IMPORT}, {"src/ui/x.zig": 2, "src/ui/gone.zig": 1}, write=True)
        self.assertEqual([], result.problems)
        self.assertEqual({"src/ui/x.zig": 1}, read_baseline(self.root))

    def test_write_takes_an_import_that_moved_to_another_file(self) -> None:
        files = {"src/ui/a.zig": "", "src/ui/b.zig": AGENT_IMPORT}
        result = self.check(files, {"src/ui/a.zig": 1}, write=True)
        self.assertEqual([], result.problems)
        self.assertEqual({"src/ui/b.zig": 1}, read_baseline(self.root))

    def test_write_refuses_a_rule_whose_total_grew(self) -> None:
        files = {"src/ui/a.zig": AGENT_IMPORT, "src/core/agent/x.zig": 'const ui = @import("../../ui/a.zig");\n'}
        baseline = {"src/ui/a.zig": 1, "src/ui/b.zig": 1}
        result = self.check(files, baseline, write=True)
        self.assertEqual("not written: engine-to-tui has more imports than the baseline allows", result.problems[0])
        self.assertEqual(baseline, read_baseline(self.root))

    def found(self, files: dict[str, str]) -> list[ratchet.Crossing]:
        write_tree(self.root, files)
        return ratchet.crossings(self.root)


def without_import(root: pathlib.Path, crossing: ratchet.Crossing) -> str:
    """The text of `crossing.source` with every import of `crossing.target`
    turned into an import of std, so the file still parses."""
    text = (root / crossing.source).read_text(encoding="utf-8")
    facts = zig_facts.read(root, [crossing.source])[crossing.source]
    lines = text.splitlines(keepends=True)
    for line, name in facts.imports:
        if import_path(crossing.source, name) == crossing.target:
            quoted = f'"{name}"'
            if quoted not in lines[line - 1]:
                raise ValueError(f"{crossing.source}:{line} does not hold {quoted}")
            lines[line - 1] = lines[line - 1].replace(quoted, '"std"')
    return "".join(lines)


class RepositoryTests(unittest.TestCase):
    """The check on a copy of the repository's own folders and baseline."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        cls.root = pathlib.Path(cls.tmp.name)
        for folder in FOLDERS:
            shutil.copytree(REPO_ROOT / folder, cls.root / folder, symlinks=True)
        (cls.root / ratchet.BASELINE).parent.mkdir(parents=True)
        shutil.copyfile(REPO_ROOT / ratchet.BASELINE, cls.root / ratchet.BASELINE)
        cls.found = ratchet.crossings(cls.root)

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def setUp(self) -> None:
        self.saved: dict[pathlib.Path, bytes] = {}

    def tearDown(self) -> None:
        self.restore()

    def restore(self) -> None:
        for path, data in self.saved.items():
            path.write_bytes(data)
        self.saved = {}

    def edit(self, path: str, text: str) -> None:
        file = self.root / path
        self.saved.setdefault(file, file.read_bytes())
        file.write_text(text, encoding="utf-8")

    def test_the_repository_matches_its_baseline(self) -> None:
        result = ratchet.check(self.root)
        self.assertEqual([], result.problems)
        self.assertEqual(ratchet.counts_of(self.found), read_baseline(self.root))

    def test_both_rules_have_imports_to_hold(self) -> None:
        self.assertTrue(all(total > 0 for total in ratchet.totals(read_baseline(self.root)).values()))

    def test_a_planted_ui_import_of_core_agent_fails(self) -> None:
        counted = {c.source for c in self.found}
        source = next(path for path in ratchet.source_files(self.root) if path.startswith("src/ui/") and path not in counted)
        agent = next(path for path in ratchet.source_files(self.root) if path.startswith("src/core/agent/"))
        target = os.path.relpath(agent, os.path.dirname(source))
        text = (self.root / source).read_text(encoding="utf-8")
        self.edit(source, text + f'const planted = @import("{target}");\n')
        result = ratchet.check(self.root)
        self.assertTrue(result.problems[0].startswith(f"{source}: 1 imports of "), result.problems)
        self.assertTrue(result.problems[1].endswith(f" imports {agent}"), result.problems)

    def test_removing_an_existing_import_lowers_the_count_and_passes(self) -> None:
        for rule in ratchet.RULES:
            with self.subTest(rule=rule.name):
                crossing = next(c for c in self.found if ratchet.rule_of(c.source) is rule)
                self.edit(crossing.source, without_import(self.root, crossing))
                result = ratchet.check(self.root)
                self.assertEqual([], result.problems)
                before = ratchet.totals(read_baseline(self.root))[rule.name]
                self.assertIn(f"{rule.name}: {before - 1} imports, {before} in {ratchet.BASELINE}", result.notes)
                self.restore()

    def test_the_shell_entry_point_runs_the_check(self) -> None:
        result = subprocess.run(["bash", str(REPO_ROOT / "scripts/check-architecture-ratchet.sh"), "--bad"], capture_output=True, text=True)
        self.assertEqual(2, result.returncode)
        self.assertIn("python3 -m scripts.check_architecture_ratchet --write", result.stderr)


if __name__ == "__main__":
    unittest.main()
