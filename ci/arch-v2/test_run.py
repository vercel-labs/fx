"""The arch-v2 runner's own tests. Each rule has a planted fixture that must
fail, next to a fixture that must pass. Run with `run.py --self-test`."""

from __future__ import annotations

import dataclasses
import io
import json
import os
import pathlib
import resource
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import check_files
import pr_rules
import run
import size_report
from scripts import check_architecture_lane as lane
from scripts import check_architecture_ratchet as ratchet

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
GOOD_BODY = "Moves one file.\n\nTicket: FXC-1\nKind: move\nSize: 0 bytes, a pure move\n"
UNIT_TEST_WEIGHTS = '{\n  "run_seconds": {\n    "acp/history_pages": 8.4,\n    "core/flight_recorder": 5.1,\n    "main": 12.0\n  }\n}\n'
# A file name with a color escape, a right-to-left override, a line break,
# and a byte that is not UTF-8 (read with surrogateescape), and how the
# runner must show it: every one escaped, on one line.
HOSTILE_NAME = "a\x1b[31m\u202e\nb\udcff"
HOSTILE_SHOWN = "a\\x1b[31m\\u202e\\x0ab\\xff"


class GitRepo:
    """A throwaway git repository for one fixture, in a `repo` folder inside
    the private temporary folder it is given, so a file a test keeps beside
    the repository (`root.parent`) stays in that private folder."""

    def __init__(self, folder: pathlib.Path) -> None:
        self.root = folder / "repo"
        self.root.mkdir()
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.com")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout

    def write(self, path: str, text: str) -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def move(self, old: str, new: str) -> None:
        (self.root / new).parent.mkdir(parents=True, exist_ok=True)
        self.git("mv", old, new)

    def commit(self) -> str:
        self.git("add", "-A")
        return self.commit_index()

    def stage(self, path: str, text: str) -> None:
        """Adds `path` to the index only, so its name may hold bytes that a
        file system refuses, such as a name that is not UTF-8."""
        blob = subprocess.run(["git", "hash-object", "-w", "--stdin"], cwd=self.root, check=True, capture_output=True, input=text.encode()).stdout
        self.git("update-index", "--add", "--cacheinfo", f"100644,{blob.decode().strip()},{path}")

    def commit_index(self) -> str:
        self.git("commit", "-q", "--allow-empty", "-m", "fixture")
        return self.git("rev-parse", "HEAD").strip()


class RepoTestCase(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = GitRepo(pathlib.Path(folder.name))


class GitRepoTests(unittest.TestCase):
    def test_a_file_beside_the_repository_stays_in_its_private_folder(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(pathlib.Path(folder), GitRepo(pathlib.Path(folder)).root.parent)


def check_file(state: str, *checks: dict) -> str:
    return json.dumps({"ticket": "FXC-7", "state": state, "checks": list(checks)})


# Both targets measured, and neither grew: the size rule passes them.
UNCHANGED_SIZES = [size_report.TargetSize(target, 0, 5, 5, "") for target in size_report.TARGETS]
PASSING = {"name": "true", "argv": ["true"], "passes": True}
FAILING = {"name": "false", "argv": ["false"], "passes": False}


class PrTextTests(unittest.TestCase):
    def test_full_text_passes(self) -> None:
        self.assertEqual(("move", []), pr_rules.text_problems(GOOD_BODY))

    def test_text_with_crlf_line_ends_passes(self) -> None:
        # GitHub keeps a PR text edited in the browser with CRLF line ends.
        self.assertEqual(("move", []), pr_rules.text_problems(GOOD_BODY.replace("\n", "\r\n")))

    def test_planted_text_with_no_ticket_line_fails(self) -> None:
        _, problems = pr_rules.text_problems(GOOD_BODY.replace("Ticket: FXC-1\n", ""))
        self.assertEqual(["the PR text needs exactly one filled `Ticket:` line, found 0"], problems)

    def test_two_kind_lines_fail(self) -> None:
        _, problems = pr_rules.text_problems(GOOD_BODY + "Kind: guard\n")
        self.assertEqual(["the PR text needs exactly one filled `Kind:` line, found 2"], problems)

    def test_a_long_line_is_read_in_linear_time(self) -> None:
        started = time.monotonic()
        pr_rules.text_problems("Kind: x" + " " * 40_000 + "y\n")
        self.assertLess(time.monotonic() - started, 1.0)

    def test_unfilled_template_lines_fail(self) -> None:
        template = (REPO_ROOT / ".github" / "pull_request_template.md").read_text(encoding="utf-8")
        _, problems = pr_rules.text_problems(template)
        self.assertEqual(3, len(problems), problems)

    def test_unknown_kind_and_missing_size_fail(self) -> None:
        kind, problems = pr_rules.text_problems("Ticket: FXC-1\nKind: refactor\n")
        self.assertIsNone(kind)
        self.assertEqual(2, len(problems), problems)


class KindTests(RepoTestCase):
    def changes(self, base: str) -> list[pr_rules.FileChange]:
        return pr_rules.diff_changes(self.repo.root, base, self.repo.commit())

    def move_problems(self, base: str) -> list[str]:
        head = self.repo.commit()
        changes = pr_rules.diff_changes(self.repo.root, base, head)
        return pr_rules.kind_problems("move", changes, pr_rules.read_base_tree(self.repo.root, base, head, changes))

    def move_base(self) -> str:
        self.repo.write("src/a.zig", "const std = @import(\"std\");\nconst x = 1;\n" + "pub fn f() void {}\n" * 20)
        self.repo.write("src/main.zig", "const a = @import(\"a.zig\");\n")
        return self.repo.commit()

    def test_a_large_edited_move_is_still_a_move(self) -> None:
        # git stops looking for edited renames past diff.renameLimit; `-l0`
        # lifts the limit, as in scripts/check_architecture_lane.py.
        for n in range(30):
            self.repo.write(f"src/old/f{n}.zig", f"const v{n} = {n};\n" * 20)
        base = self.repo.commit()
        self.repo.git("config", "diff.renameLimit", "1")
        for n in range(30):
            self.repo.move(f"src/old/f{n}.zig", f"src/host/g{n}.zig")
            self.repo.write(f"src/host/g{n}.zig", f"const v{n} = {n};\n" * 19 + "const edited = true;\n")
        self.assertEqual(["R"] * 30, [c.status for c in self.changes(base)])

    def test_a_revision_cannot_become_a_git_option(self) -> None:
        # As an option, `--output=<file>...HEAD` would make git diff write
        # that file and list no change.
        base = self.move_base()
        written = self.repo.root.parent / f"{self.repo.root.name}-written"
        with self.assertRaises(subprocess.CalledProcessError):
            pr_rules.diff_changes(self.repo.root, f"--output={written}", base)
        self.assertFalse(pathlib.Path(f"{written}...{base}").exists())

    def test_pure_move_with_path_rewrites_passes(self) -> None:
        base = self.move_base()
        self.repo.move("src/a.zig", "src/host/a.zig")
        self.repo.write("src/main.zig", "const a = @import(\"host/a.zig\");\n")
        self.assertEqual([], self.move_problems(base))
        self.assertEqual({"R", "M"}, {c.status for c in self.changes(base)})

    def test_planted_move_with_an_edited_line_fails(self) -> None:
        base = self.move_base()
        self.repo.move("src/a.zig", "src/host/a.zig")
        moved = self.repo.root / "src/host/a.zig"
        moved.write_text(moved.read_text().replace("const x = 1;", "const x = 2;"))
        self.assertEqual(
            ["src/host/a.zig: a move PR changes only path lines"],
            self.move_problems(base),
        )

    def test_planted_move_that_changes_a_number_or_prose_fails(self) -> None:
        text = 'const a = @import("a.zig");\nconst half = total/2;\nconst s = "in a/b order";\nconst n = "alpha";\n'
        self.repo.write("src/main.zig", text)
        base = self.repo.commit()
        for old, new in (("total/2", "total/3"), ("a/b order", "b/a order"), ('"alpha"', '"beta"')):
            with self.subTest(new):
                self.repo.write("src/main.zig", text.replace(old, new))
                self.assertEqual(
                    ["src/main.zig: a move PR changes only path lines"],
                    self.move_problems(base),
                )

    def test_build_and_ci_path_rewrites_pass_in_a_move(self) -> None:
        moves = {
            "src/main.zig": "src/host/main.zig",
            "src/acp/x.zig": "src/host/serve/x.zig",
            "src/core/hosts/h.zig": "src/host/h.zig",
            "src/ui/x.zig": "src/frontend/tui/x.zig",
        }
        for n, old in enumerate(moves):
            self.repo.write(old, f"const id = {n};\n" * 5)
        self.repo.write("build.zig", 'const root = b.path("src/main.zig");\n')
        self.repo.write("scripts/detect-ci-need.sh", "  src/acp/*|src/core/hosts/) need=1 ;;\n")
        self.repo.write("scripts/baseline.json", '{\n  "src/ui/x.zig": 3\n}\n')
        base = self.repo.commit()
        for old, new in moves.items():
            self.repo.move(old, new)
        self.repo.write("scripts/baseline.json", '{\n  "src/frontend/tui/x.zig": 3\n}\n')
        self.repo.write("build.zig", 'const root = b.path("src/host/main.zig");\n')
        self.repo.write("scripts/detect-ci-need.sh", "  src/host/serve/*|src/host/) need=1 ;;\n")
        self.assertEqual([], self.move_problems(base))

    def test_planted_move_that_reorders_lines_fails(self) -> None:
        text = "const a = 1;\nconst b = 2;\nconst c = 3;\n"
        self.repo.write("src/main.zig", text)
        base = self.repo.commit()
        self.repo.write("src/main.zig", "const b = 2;\nconst a = 1;\nconst c = 3;\n")
        self.assertEqual(
            ["src/main.zig: a move PR changes only path lines"],
            self.move_problems(base),
        )

    def test_planted_move_with_a_binary_or_mode_change_fails(self) -> None:
        self.repo.write("src/data.bin", "")
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x01" * 50)
        self.repo.write("src/run.sh", "exit 0\n")
        base = self.repo.commit()
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x02" * 50)
        (self.repo.root / "src/run.sh").chmod(0o755)
        self.assertEqual(
            ["src/data.bin: a move PR changes only path lines", "src/run.sh: a move PR changes only path lines"],
            self.move_problems(base),
        )

    def test_a_pure_binary_rename_passes_in_a_move(self) -> None:
        self.repo.write("src/data.bin", "")
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x01" * 50)
        base = self.repo.commit()
        self.repo.move("src/data.bin", "src/host/data.bin")
        self.assertEqual([], self.move_problems(base))

    def test_a_long_word_is_scanned_in_linear_time(self) -> None:
        started = time.monotonic()
        pr_rules.without_paths("a" * 40_000)
        self.assertLess(time.monotonic() - started, 1.0)

    def test_a_long_line_of_folder_paths_is_judged_in_linear_time(self) -> None:
        # Each folder path may stay or take its new path, which here starts
        # with the old one, so both ways stay open up to the next part.
        parts = [("src/a", "src/a/v1"), " "] * 3000
        started = time.monotonic()
        self.assertTrue(pr_rules.line_allows(parts, "src/a src/a/v1 " * 1500))
        self.assertFalse(pr_rules.line_allows(parts, "src/a src/a/v2 " * 1500))
        self.assertLess(time.monotonic() - started, 1.0)

    def test_an_empty_pull_request_fails(self) -> None:
        base = self.move_base()
        self.assertEqual(["the PR changes no files"], pr_rules.kind_problems("guard", self.changes(base)))

    def test_move_that_adds_a_file_fails(self) -> None:
        base = self.move_base()
        self.repo.write("src/new.zig", "pub fn g() void {}\n")
        self.assertEqual(["src/new.zig: a move PR adds no file"], self.move_problems(base))

    def test_guard_that_changes_product_code_fails(self) -> None:
        base = self.move_base()
        self.repo.write("scripts/check.sh", "exit 0\n")
        self.assertEqual([], pr_rules.kind_problems("guard", self.changes(base)))
        self.repo.write("src/main.zig", "const a = @import(\"a.zig\");\nconst b = 2;\n")
        self.assertEqual(
            ["src/main.zig: a guard PR changes no product code"],
            pr_rules.kind_problems("guard", self.changes(base)),
        )

    def test_new_code_that_edits_an_existing_line_fails(self) -> None:
        base = self.move_base()
        self.repo.write("src/host/host.zig", "pub fn build() void {}\n")
        self.repo.write("src/main.zig", "const a = @import(\"a.zig\");\nconst host = @import(\"host/host.zig\");\n")
        self.assertEqual([], pr_rules.kind_problems("new code", self.changes(base)))
        self.repo.write("src/main.zig", "const a = @import(\"b.zig\");\n")
        self.assertEqual(
            ["src/main.zig: a new code PR only adds lines to existing files"],
            pr_rules.kind_problems("new code", self.changes(base)),
        )

    def test_delete_that_adds_as_much_as_it_removes_fails(self) -> None:
        base = self.move_base()
        self.repo.git("rm", "-q", "src/a.zig")
        self.assertEqual([], pr_rules.kind_problems("delete", self.changes(base)))
        self.repo.write("src/b.zig", "".join(f"const b{i} = {i};\n" for i in range(30)))
        problems = pr_rules.kind_problems("delete", self.changes(base))
        self.assertIn("src/b.zig: a delete PR adds no file", problems)

    def binary_base(self) -> str:
        self.repo.write("src/data.bin", "")
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x01" * 50)
        self.repo.write("src/empty.txt", "")
        self.repo.write("src/tool.sh", "exit 0\n")
        return self.repo.commit()

    def test_a_type_change_counts_as_an_edit_with_no_lines(self) -> None:
        # git lists a file that became a symlink once by name, but writes it
        # as two patches: the file deleted and the link added.
        self.repo.write("src/bar.txt", "bar\n")
        self.repo.write("src/foo.txt", "foo\n")
        base = self.repo.commit()
        (self.repo.root / "src/foo.txt").unlink()
        (self.repo.root / "src/foo.txt").symlink_to("bar.txt")
        changes = self.changes(base)
        self.assertEqual([("M", "src/foo.txt", True)], [(c.status, c.new_path, c.opaque) for c in changes])
        self.assertEqual(("foo",), changes[0].removed)
        self.assertEqual(("bar.txt",), changes[0].added)
        self.assertEqual(
            ["src/foo.txt: a new code PR only adds lines to existing files"],
            pr_rules.kind_problems("new code", changes),
        )

    def test_a_type_change_beside_other_files_keeps_each_file_its_lines(self) -> None:
        self.repo.write("src/a.txt", "a\n")
        self.repo.write("src/foo.txt", "foo\n")
        self.repo.write("src/z.txt", "z\n")
        base = self.repo.commit()
        self.repo.write("src/a.txt", "a\nb\n")
        (self.repo.root / "src/foo.txt").unlink()
        (self.repo.root / "src/foo.txt").symlink_to("a.txt")
        self.repo.write("src/z.txt", "z\ny\n")
        changes = self.changes(base)
        self.assertEqual(
            [("src/a.txt", ("b",), False), ("src/foo.txt", ("a.txt",), True), ("src/z.txt", ("y",), False)],
            [(c.new_path, c.added, c.opaque) for c in changes],
        )

    def test_planted_new_code_that_rewrites_a_binary_or_changes_a_mode_fails(self) -> None:
        base = self.binary_base()
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x02" * 50)
        (self.repo.root / "src/tool.sh").chmod(0o755)
        self.assertEqual(
            [
                "src/data.bin: a new code PR only adds lines to existing files",
                "src/tool.sh: a new code PR only adds lines to existing files",
            ],
            pr_rules.kind_problems("new code", self.changes(base)),
        )

    def test_delete_of_binary_and_empty_files_passes(self) -> None:
        base = self.binary_base()
        self.repo.git("rm", "-q", "src/data.bin", "src/empty.txt")
        self.assertEqual([], pr_rules.kind_problems("delete", self.changes(base)))

    def test_planted_delete_that_rewrites_a_binary_fails(self) -> None:
        base = self.binary_base()
        self.repo.git("rm", "-q", "src/empty.txt")
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x02" * 50)
        self.assertEqual(
            ["src/data.bin: a delete PR changes no binary content or file mode"],
            pr_rules.kind_problems("delete", self.changes(base)),
        )

    def test_docs_that_changes_code_fails(self) -> None:
        base = self.move_base()
        self.repo.write("docs/architecture.md", "# Layout\n")
        self.assertEqual([], pr_rules.kind_problems("docs", self.changes(base)))
        self.repo.write("src/main.zig", "")
        self.assertEqual(
            ["src/main.zig: a docs PR changes only Markdown files"],
            pr_rules.kind_problems("docs", self.changes(base)),
        )

    def test_planted_docs_that_renames_code_to_markdown_fails(self) -> None:
        base = self.move_base()
        self.repo.move("src/a.zig", "docs/a.md")
        self.assertEqual(
            ["docs/a.md: a docs PR changes only Markdown files"],
            pr_rules.kind_problems("docs", self.changes(base)),
        )

    def test_frozen_names_with_a_space_or_quote_are_found(self) -> None:
        names = ["tests/e2e/two words.test.ts", 'tests/e2e/a"quote.test.ts', "tests/tla/x/Ünï.tla"]
        for name in names:
            self.repo.write(name, "x\n")
        base = self.repo.commit()
        for name in names:
            self.repo.write(name, "y\n")
        self.assertEqual(
            sorted(f"{name}: an existing E2E test or TLA+ model was changed" for name in names),
            sorted(pr_rules.frozen_problems(self.changes(base))),
        )

    def test_editing_an_existing_e2e_test_or_model_fails(self) -> None:
        self.repo.write("tests/e2e/cli.test.ts", "test('a', () => {})\n")
        self.repo.write("tests/tla/x/X.tla", "---- MODULE X ----\n====\n")
        base = self.repo.commit()
        self.repo.write("tests/e2e/new.test.ts", "test('b', () => {})\n")
        self.assertEqual([], pr_rules.frozen_problems(self.changes(base)))
        self.repo.write("tests/e2e/cli.test.ts", "test.skip('a', () => {})\n")
        self.repo.git("rm", "-q", "tests/tla/x/X.tla")
        self.assertEqual(
            [
                "tests/e2e/cli.test.ts: an existing E2E test or TLA+ model was changed",
                "tests/tla/x/X.tla: an existing E2E test or TLA+ model was changed",
            ],
            pr_rules.frozen_problems(self.changes(base)),
        )


ARMS = 'case "$path" in\n  src/acp/*)\n    acp=true ;;\n  src/core/session/* | \\\n    build.zig)\n    s=true ;;\n  src/*)\n    src=true ;;\nesac\nout=$(cat src/a.txt)\n'


def arm_with(*patterns: str) -> pr_rules.CaseArm:
    return pr_rules.CaseArm(0, 1, patterns)


class ArchMoveLineTests(RepoTestCase):
    """The two kinds of lines that scripts/arch-move.py writes besides path
    rewrites, which a move PR keeps (FXC-4702), and every other change to
    such a line, which it refuses."""

    def base_with(self, files: dict[str, str], moved: tuple[str, ...]) -> str:
        # Each moved file has a named test, so its unit test group follows it.
        for n, path in enumerate(moved):
            self.repo.write(path, f"const id = {n};\n" * 5 + f'test "t{n}" {{}}\n')
        for path, text in files.items():
            self.repo.write(path, text)
        return self.repo.commit()

    def move_and_check(self, base: str, moves: dict[str, str], writes: dict[str, str]) -> list[str]:
        for old, new in moves.items():
            self.repo.move(old, new)
        for path, text in writes.items():
            self.repo.write(path, text)
        head = self.repo.commit()
        changes = pr_rules.diff_changes(self.repo.root, base, head)
        self.assertEqual(set(moves.items()), {(c.old_path, c.new_path) for c in changes if c.status == "R"})
        return pr_rules.kind_problems("move", changes, pr_rules.read_base_tree(self.repo.root, base, head, changes))

    def test_a_moved_file_added_to_a_case_arm_passes(self) -> None:
        # scripts/arch-move.py adds a moved file to the case arm whose glob
        # took it, so CI starts the same jobs for it, in each detector.
        moved = ("src/acp/x.zig", "src/acp/y.zig", "src/core/session/s.zig")
        for detector in pr_rules.ARM_FILES:
            with self.subTest(detector), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                base = self.base_with({detector: ARMS}, moved)
                text = ARMS.replace("src/acp/*)", "src/acp/* | src/host/x.zig | src/host/y.zig)").replace("build.zig)", "build.zig | src/journal/s.zig)")
                moves = {"src/acp/x.zig": "src/host/x.zig", "src/acp/y.zig": "src/host/y.zig", "src/core/session/s.zig": "src/journal/s.zig"}
                self.assertEqual([], self.move_and_check(base, moves, {detector: text}))

    def test_planted_case_arm_change_that_arch_move_does_not_write_fails(self) -> None:
        detector = "scripts/detect-ci-need.sh"
        for old, new in (
            ("src/acp/*)", "src/acp/* | other)"),
            ("src/acp/*)", "src/acp/* | src/b/*)"),
            ("src/acp/*)", "src/acp/* | src/acp/x.zig)"),
            # An edited file is no moved file, though the PR changes it.
            ("src/acp/*)", f"src/acp/* | {detector})"),
            ("src/acp/*)", "src/host/x.zig | src/acp/*)"),
            ("src/acp/*)", "src/acp/* | src/host/x.zig) x=1"),
            ("src/acp/*)", "src/acp/* | src/host/x.zig | other)"),
            ("src/acp/*)", "src/acp/* | src/host/x.zig | src/host/x.zig)"),
            # The move script adds a new path only to the first arm that took
            # the old one in its `case` block.
            ("build.zig)", "build.zig | src/host/x.zig)"),
            ("src/*)", "src/* | src/host/x.zig)"),
            ("src/acp/*)", "src/acp/*|src/host/x.zig)"),
            # The added path is right, but the arm's own pattern changed.
            ("src/acp/*)", "src/b/* | src/host/x.zig)"),
            ("src/a.txt)", "src/a.txt | src/host/x.zig)"),
        ):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                base = self.base_with({detector: ARMS}, ("src/acp/x.zig",))
                self.assertEqual(
                    [f"{detector}: a move PR changes only path lines"],
                    self.move_and_check(base, {"src/acp/x.zig": "src/host/x.zig"}, {detector: ARMS.replace(old, new)}),
                )

    def test_planted_case_arm_path_that_the_arm_takes_already_fails(self) -> None:
        # The move script adds a new path only when the arm misses it: the
        # glob takes src/acp/sub/x.zig, and the rewritten literal takes
        # src/b/y.zig.
        detector = "scripts/detect-ci-need.sh"
        text = ARMS.replace("src/acp/*)", "src/acp/* | src/a/y.zig)")
        for moves, new in (
            ({"src/acp/x.zig": "src/acp/sub/x.zig"}, text.replace("src/acp/* | src/a/y.zig)", "src/acp/* | src/a/y.zig | src/acp/sub/x.zig)")),
            ({"src/a/y.zig": "src/b/y.zig"}, text.replace("src/acp/* | src/a/y.zig)", "src/acp/* | src/b/y.zig | src/b/y.zig)")),
        ):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                base = self.base_with({detector: text}, tuple(moves))
                self.assertEqual([f"{detector}: a move PR changes only path lines"], self.move_and_check(base, moves, {detector: new}))

    def test_planted_case_arm_path_with_shell_or_glob_syntax_fails(self) -> None:
        # scripts/arch-move.py refuses to move a file to such a path, so it
        # never adds one to a case arm (SAFE_SEGMENT). In a case arm, `|`
        # starts another pattern, a backtick runs a command, a space breaks
        # the line, and a glob takes other paths.
        detector = "scripts/detect-ci-need.sh"
        for new_path in (
            "src/host/x.zig|*",
            "src/host/`id`.zig",
            "src/host/a b.zig",
            "src/host/*.zig",
            "src/host/x?.zig",
            "src/host/[x].zig",
            "src/host/-x.zig",
        ):
            with self.subTest(new_path), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                base = self.base_with({detector: ARMS}, ("src/acp/x.zig",))
                self.assertEqual(
                    [f"{detector}: a move PR changes only path lines"],
                    self.move_and_check(base, {"src/acp/x.zig": new_path}, {detector: ARMS.replace("src/acp/*)", f"src/acp/* | {new_path})")}),
                )

    def test_many_added_alternatives_are_judged_in_linear_time(self) -> None:
        paths = [f"src/host/f{n}.zig" for n in range(3000)]
        arm = arm_with("src/acp/*", *paths)
        addition = pr_rules.ArmAddition(frozenset(paths), arm)
        started = time.monotonic()
        self.assertTrue(pr_rules.same_but_arm_paths("  src/acp/*)", "  src/acp/* | " + " | ".join(paths) + ")", addition, "  src/acp/*)".__eq__))
        self.assertLess(time.monotonic() - started, 1.0)

    def test_planted_case_arm_that_gets_an_edited_file_fails(self) -> None:
        # src/acp/main.zig changes only its import path, and the arm takes
        # it, but it does not move, so the move script never adds it.
        detector = "scripts/detect-ci-need.sh"
        base = self.base_with({detector: ARMS, "src/acp/main.zig": 'const x = @import("x.zig");\n'}, ("src/acp/x.zig",))
        writes = {"src/acp/main.zig": 'const x = @import("../host/x.zig");\n', detector: ARMS.replace("src/acp/*)", "src/acp/* | src/acp/main.zig)")}
        self.assertEqual(
            [f"{detector}: a move PR changes only path lines"],
            self.move_and_check(base, {"src/acp/x.zig": "src/host/x.zig"}, writes),
        )

    def test_planted_case_arm_that_loses_a_pattern_fails(self) -> None:
        detector = "scripts/detect-macos-need.sh"
        text = ARMS.replace("src/acp/*)", "src/acp/* | src/ui/*)")
        base = self.base_with({detector: text}, ("src/acp/x.zig",))
        self.assertEqual(
            [f"{detector}: a move PR changes only path lines"],
            self.move_and_check(base, {"src/acp/x.zig": "src/host/x.zig"}, {detector: ARMS}),
        )

    def test_planted_case_arm_added_outside_the_detectors_fails(self) -> None:
        base = self.base_with({"scripts/check-x.sh": ARMS}, ("src/acp/x.zig",))
        self.assertEqual(
            ["scripts/check-x.sh: a move PR changes only path lines"],
            self.move_and_check(base, {"src/acp/x.zig": "src/host/x.zig"}, {"scripts/check-x.sh": ARMS.replace("src/acp/*)", "src/acp/* | src/host/x.zig)")}),
        )

    def test_a_moved_group_renamed_in_its_weights_passes(self) -> None:
        # scripts/arch-move.py renames a group whose tested files all move to
        # one new group. A group is a path from src/ with no file extension,
        # two parts deep, or three under core/ for a deeper file.
        moved = ("src/acp/history_pages.zig", "src/main.zig", "src/core/flight_recorder/b.zig")
        base = self.base_with({"scripts/unit_test_weights.json": UNIT_TEST_WEIGHTS}, moved)
        renamed = (
            UNIT_TEST_WEIGHTS.replace('"acp/history_pages"', '"protocol/acp"')
            .replace('"main"', '"host/main"')
            .replace('"core/flight_recorder"', '"core/recorder"')
        )
        moves = {
            "src/acp/history_pages.zig": "src/protocol/acp/history_pages.zig",
            "src/main.zig": "src/host/main.zig",
            "src/core/flight_recorder/b.zig": "src/core/recorder/b.zig",
        }
        self.assertEqual([], self.move_and_check(base, moves, {"scripts/unit_test_weights.json": renamed}))

    def test_planted_weights_change_that_arch_move_does_not_write_fails(self) -> None:
        moves = {"src/acp/history_pages.zig": "src/protocol/acp/history_pages.zig"}
        for path, old, new in (
            ("scripts/unit_test_weights.json", '"acp/history_pages"', '"protocol/other"'),
            ("scripts/unit_test_weights.json", '"core/flight_recorder"', '"protocol/acp"'),
            ("scripts/unit_test_weights.json", '"acp/history_pages": 8.4', '"protocol/acp": 8.5'),
            ("scripts/unit_test_weights.json", '    "acp/history_pages"', '  "protocol/acp"'),
            ("scripts/unit_test_weights.json", '"acp/history_pages"', '"protocol/acp x"'),
            ("scripts/unit_test_weights.json", '"run_seconds"', '"run_time"'),
            ("scripts/other.json", '"acp/history_pages"', '"protocol/acp"'),
        ):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                base = self.base_with({path: UNIT_TEST_WEIGHTS}, tuple(moves))
                self.assertEqual(
                    [f"{path}: a move PR changes only path lines"],
                    self.move_and_check(base, moves, {path: UNIT_TEST_WEIGHTS.replace(old, new)}),
                )

    def test_planted_group_rename_with_no_moved_file_fails(self) -> None:
        base = self.base_with({"scripts/unit_test_weights.json": UNIT_TEST_WEIGHTS}, ("src/a/x.zig",))
        self.assertEqual(
            ["scripts/unit_test_weights.json: a move PR changes only path lines"],
            self.move_and_check(
                base,
                {"src/a/x.zig": "src/b/x.zig"},
                {"scripts/unit_test_weights.json": UNIT_TEST_WEIGHTS.replace('"acp/history_pages"', '"protocol/acp"')},
            ),
        )


class MovePathRuleTests(RepoTestCase):
    """A move PR changes a path only to what scripts/arch-move.py writes for
    its renames (FXC-5016): a renamed file's new path, a wholly moved
    folder's new path, a Zig import written from the file's new place, and a
    unit test group renamed only as the move script renames it. Each fixture
    goes through the runner, as CI runs it."""

    def check(self, files: dict[str, str], moves: dict[str, str], writes: dict[str, str]) -> list[str]:
        for path, text in files.items():
            self.repo.write(path, text)
        base = self.repo.commit()
        for old, new in moves.items():
            self.repo.move(old, new)
        for path, text in writes.items():
            self.repo.write(path, text)
        head = self.repo.commit()
        _, _, failures = run.architecture_report(self.repo.root, base, head, GOOD_BODY)
        return failures

    def zig(self, n: int, *lines: str) -> str:
        """A Zig file unlike any other, so git pairs each rename right."""
        return "".join(f"{line}\n" for line in lines) + f"const id = {n};\n" * 5

    def acp(self) -> dict[str, str]:
        return {"src/acp/x.zig": self.zig(0), "src/acp/y.zig": self.zig(1)}

    def test_planted_glob_replaced_by_a_moved_files_path_fails(self) -> None:
        # CI would no longer start the arm's jobs for the rest of src/acp/.
        detector = "scripts/detect-ci-need.sh"
        moves = {"src/acp/x.zig": "src/protocol/x.zig"}
        for path, text, new in (
            (detector, ARMS, ARMS.replace("src/acp/*)", "src/protocol/x.zig)")),
            ("docs/notes.md", "Files: src/acp/*\n", "Files: src/protocol/x.zig\n"),
        ):
            with self.subTest(path), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.assertEqual([f"{path}: a move PR changes only path lines"], self.check({**self.acp(), path: text}, moves, {path: new}))

    def test_planted_path_replaced_by_a_path_no_move_makes_fails(self) -> None:
        notes = "See `src/acp/x.zig` and `src/acp/y.zig` in `src/acp/`.\n"
        build = 'const root = b.path("src/main.zig");\n'
        moves = {"src/acp/x.zig": "src/protocol/x.zig"}
        for path, new in (
            # y.zig does not move.
            ("docs/notes.md", notes.replace("src/acp/y.zig", "src/protocol/y.zig")),
            ("docs/notes.md", notes.replace("src/acp/x.zig", "src/host/x.zig")),
            ("docs/notes.md", notes.replace("src/acp/x.zig", "src/protocol/x.zig").replace("src/acp/y.zig", "src/b.zig")),
            # src/acp/ keeps y.zig, so it is no moved folder.
            ("docs/notes.md", notes.replace("src/acp/x.zig", "src/protocol/x.zig").replace("`src/acp/`", "`src/protocol/`")),
            ("docs/notes.md", notes.replace("src/acp/x.zig", "src/protocol/x.zig").replace(".\n", ". More.\n")),
            # The rule before took a line with spaces added at its end.
            ("docs/notes.md", notes.replace("src/acp/x.zig", "src/protocol/x.zig").replace(".\n", ".  \n")),
            ("build.zig", build.replace("src/main.zig", "src/other.zig")),
        ):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                files = {**self.acp(), "src/main.zig": self.zig(2), "docs/notes.md": notes, "build.zig": build}
                self.assertEqual([f"{path}: a move PR changes only path lines"], self.check(files, moves, {path: new}))
        with tempfile.TemporaryDirectory() as folder:
            self.repo = GitRepo(pathlib.Path(folder))
            files = {**self.acp(), "docs/notes.md": notes}
            self.assertEqual([], self.check(files, moves, {"docs/notes.md": notes.replace("src/acp/x.zig", "src/protocol/x.zig")}))

    def test_a_wholly_moved_folders_path_may_stay_or_take_the_new_folder(self) -> None:
        # The map may name the folder, `src/acp/ -> src/protocol/acp/`, or
        # each file in it; a renamed file's own path always changes.
        notes = "See `src/acp/` and `src/acp/x.zig`.\n"
        moves = {"src/acp/x.zig": "src/protocol/acp/x.zig", "src/acp/y.zig": "src/protocol/acp/y.zig"}
        for new, problems in (
            ("See `src/protocol/acp/` and `src/protocol/acp/x.zig`.\n", []),
            ("See `src/acp/` and `src/protocol/acp/x.zig`.\n", []),
            ("See `src/protocol/acp/` and `src/acp/x.zig`.\n", ["docs/notes.md: a move PR changes only path lines"]),
            ("See `src/protocol/` and `src/protocol/acp/x.zig`.\n", ["docs/notes.md: a move PR changes only path lines"]),
        ):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.assertEqual(problems, self.check({**self.acp(), "docs/notes.md": notes}, moves, {"docs/notes.md": new}))
        # A folder whose files move to two folders is no map entry.
        split = {"src/acp/x.zig": "src/protocol/acp/x.zig", "src/acp/y.zig": "src/host/acp/y.zig"}
        for new in ("See `src/protocol/acp/` and `src/protocol/acp/x.zig`.\n", "See `src/host/acp/` and `src/protocol/acp/x.zig`.\n"):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.assertEqual(
                    ["docs/notes.md: a move PR changes only path lines"],
                    self.check({**self.acp(), "docs/notes.md": notes}, split, {"docs/notes.md": new}),
                )

    def test_planted_zig_import_that_the_move_script_does_not_write_fails(self) -> None:
        # The move script writes each import again from the file's new place,
        # in one spelling, naming the same file.
        moves = {"src/acp/x.zig": "src/protocol/x.zig"}
        main = 'const x = @import("acp/x.zig");\n'
        for new in ('@import("./protocol/x.zig")', '@import("acp/y.zig")', '@import("protocol/../protocol/x.zig")', '@import("host/x.zig")'):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                files = {**self.acp(), "src/main.zig": self.zig(2, main.strip())}
                writes = {"src/main.zig": self.zig(2, main.strip().replace('@import("acp/x.zig")', new))}
                self.assertEqual(["src/main.zig: a move PR changes only path lines"], self.check(files, moves, writes))
        # The moved file's own import is written from its new place too.
        files = {"src/acp/x.zig": self.zig(0, 'const y = @import("y.zig");'), "src/acp/y.zig": self.zig(1), "src/main.zig": self.zig(2, main.strip())}
        writes = {
            "src/main.zig": self.zig(2, 'const x = @import("protocol/x.zig");'),
            "src/protocol/x.zig": self.zig(0, 'const y = @import("../acp/y.zig");'),
        }
        with tempfile.TemporaryDirectory() as folder:
            self.repo = GitRepo(pathlib.Path(folder))
            self.assertEqual([], self.check(files, moves, writes))

    def test_planted_group_rename_while_the_old_group_keeps_a_tested_file_fails(self) -> None:
        # rewrite_weights keeps a group's name while a file with named tests
        # stays in it; a file with no named test does not keep it.
        weights = '{\n  "run_seconds": {\n    "acp/sub": 3.0\n  }\n}\n'
        moves = {"src/acp/sub/a.zig": "src/protocol/sub/a.zig"}
        renamed = weights.replace('"acp/sub"', '"protocol/sub"')
        for stays, problems in (
            (self.zig(1, 'test "b" {}'), ["scripts/unit_test_weights.json: a move PR changes only path lines"]),
            (self.zig(1), []),
        ):
            with self.subTest(problems=problems), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                files = {"src/acp/sub/a.zig": self.zig(0, 'test "a" {}'), "src/acp/sub/b.zig": stays, "scripts/unit_test_weights.json": weights}
                self.assertEqual(problems, self.check(files, moves, {"scripts/unit_test_weights.json": renamed}))

    def test_planted_group_rename_in_a_moved_weights_file_fails(self) -> None:
        # The rule before took a group rename only in the weights file at its
        # own path, and a check only becomes stricter.
        groups = "".join(f'    "g{n}/x": {n}.0,\n' for n in range(20))
        weights = '{\n  "run_seconds": {\n' + groups + '    "acp/sub": 3.0\n  }\n}\n'
        moves = {"src/acp/sub/a.zig": "src/protocol/sub/a.zig", "scripts/unit_test_weights.json": "scripts/timing/unit_test_weights.json"}
        files = {"src/acp/sub/a.zig": self.zig(0, 'test "a" {}'), "scripts/unit_test_weights.json": weights}
        writes = {"scripts/timing/unit_test_weights.json": weights.replace('"acp/sub"', '"protocol/sub"')}
        self.assertEqual(["scripts/timing/unit_test_weights.json: a move PR changes only path lines"], self.check(files, moves, writes))

    def test_planted_change_to_a_file_the_move_script_keeps_fails(self) -> None:
        moves = {"src/acp/x.zig": "src/protocol/x.zig"}
        self.assertEqual(
            ["CHANGELOG.md: a move PR changes only path lines"],
            self.check({**self.acp(), "CHANGELOG.md": "- Fixed src/acp/x.zig\n"}, moves, {"CHANGELOG.md": "- Fixed src/protocol/x.zig\n"}),
        )
        # The move script leaves a symlink's target as it is.
        with tempfile.TemporaryDirectory() as folder:
            self.repo = GitRepo(pathlib.Path(folder))
            for path, text in self.acp().items():
                self.repo.write(path, text)
            (self.repo.root / "docs").mkdir()
            (self.repo.root / "docs/link").symlink_to("../src/acp/x.zig")
            base = self.repo.commit()
            self.repo.move("src/acp/x.zig", "src/protocol/x.zig")
            (self.repo.root / "docs/link").unlink()
            (self.repo.root / "docs/link").symlink_to("../src/protocol/x.zig")
            _, _, failures = run.architecture_report(self.repo.root, base, self.repo.commit(), GOOD_BODY)
            self.assertEqual(["docs/link: a move PR changes only path lines"], failures)

    def test_planted_path_rewrite_in_a_frozen_file_fails_twice(self) -> None:
        # The move script keeps today's E2E tests as they are, so the change
        # is both a frozen file changed and a line it does not write.
        path = "tests/e2e/x.test.ts"
        failures = self.check({**self.acp(), path: 'const source = "src/acp/x.zig";\n'}, {"src/acp/x.zig": "src/protocol/x.zig"}, {path: 'const source = "src/protocol/x.zig";\n'})
        self.assertEqual([f"{path}: an existing E2E test or TLA+ model was changed", f"{path}: a move PR changes only path lines"], failures)

    def test_a_patch_that_disagrees_with_the_merge_base_fails(self) -> None:
        # The patch's removed line must be the merge base's line; else the
        # rule would judge a line the PR never had.
        tree = pr_rules.BaseTree({"src/old.zig": "100644", "docs/a.md": "100644"})
        rule = pr_rules.MoveRule(tree, {"src/old.zig": "src/new.zig"})
        hunk = (("src/gone.zig",), ("src/new.zig",))
        change = pr_rules.FileChange("M", "docs/a.md", "docs/a.md", hunk[1], hunk[0], hunks=(hunk,), hunk_starts=(1,), old_text="src/old.zig\n")
        self.assertFalse(rule.only_paths_changed(change))
        agreeing = (("src/old.zig",), ("src/new.zig",))
        self.assertTrue(rule.only_paths_changed(dataclasses.replace(change, hunks=(agreeing,), added=agreeing[1], removed=agreeing[0])))

    def test_planted_path_of_a_rename_the_move_script_refuses_fails(self) -> None:
        # The move script moves no file to a path with a part that starts
        # with `-`, and no file that the move check runs, so it never writes
        # either new path.
        for old, new in (("src/acp/x.zig", "src/b/-x.zig"), ("scripts/clean-git.sh", "scripts/git.sh")):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                files = {**self.acp(), "scripts/clean-git.sh": "clean_git() {\n  git \"$@\"\n}\n", "docs/notes.md": f"{old}\n"}
                self.assertEqual(["docs/notes.md: a move PR changes only path lines"], self.check(files, {old: new}, {"docs/notes.md": f"{new}\n"}))

    def test_a_line_that_the_rule_before_refused_stays_refused(self) -> None:
        # The move script also rewrites a bare top-level file name, which the
        # rule before took for no path; a check only becomes stricter.
        files = {"NOTES.md": "".join(f"note {n}\n" for n in range(9)), "docs/a.md": "See NOTES.md first.\n"}
        self.assertEqual(
            ["docs/a.md: a move PR changes only path lines"],
            self.check(files, {"NOTES.md": "docs/NOTES.md"}, {"docs/a.md": "See docs/NOTES.md first.\n"}),
        )
        # It renames a group with a `-` in its name, which the rule before
        # took for no group.
        weights = '{\n  "run_seconds": {\n    "acp-old/sub": 3.0\n  }\n}\n'
        with tempfile.TemporaryDirectory() as folder:
            self.repo = GitRepo(pathlib.Path(folder))
            files = {"src/acp-old/sub/a.zig": self.zig(0, 'test "a" {}'), "scripts/unit_test_weights.json": weights}
            self.assertEqual(
                ["scripts/unit_test_weights.json: a move PR changes only path lines"],
                self.check(files, {"src/acp-old/sub/a.zig": "src/protocol/sub/a.zig"}, {"scripts/unit_test_weights.json": weights.replace("acp-old/sub", "protocol/sub")}),
            )

    def test_a_move_is_never_judged_without_its_merge_base(self) -> None:
        self.repo.write("src/a.zig", self.zig(0))
        base = self.repo.commit()
        self.repo.move("src/a.zig", "src/b.zig")
        changes = pr_rules.diff_changes(self.repo.root, base, self.repo.commit())
        with self.assertRaises(ValueError):
            pr_rules.kind_problems("move", changes)


class ModuleMoveRuleTests(RepoTestCase):
    """A move into a folder that is a Zig module of its own
    (scripts/named_modules.py) changes lines only as scripts/arch-move.py
    writes them (FXC-5181): an outside import of the moved file becomes
    `@import("protocol").<name>`, the front door gets its `pub const` and its
    test line, and src/unit_test_files.zig drops it. Each fixture goes
    through the runner, as CI runs it."""

    DOOR = '//! The front door.\n\npub const schema = 1;\n\ntest {\n    _ = @import("spec.zig");\n}\n'
    LIST = 'test {\n    _ = @import("acp/codec.zig");\n    _ = @import("acp/transport.zig");\n}\n'
    MOVES = {"src/acp/codec.zig": "src/protocol/codec.zig"}

    def zig(self, n: int, *lines: str) -> str:
        return "".join(f"{line}\n" for line in lines) + f"const id = {n};\n" * 5

    def files(self) -> dict[str, str]:
        return {
            "src/protocol/protocol.zig": self.DOOR,
            "src/protocol/spec.zig": self.zig(20),
            "src/acp/codec.zig": self.zig(21, 'const std = @import("std");'),
            "src/acp/transport.zig": self.zig(22, 'const codec = @import("codec.zig");'),
            "src/acp/other.zig": self.zig(23, "const x = 1;"),
            "src/unit_test_files.zig": self.LIST,
        }

    def written(self) -> dict[str, str]:
        """What scripts/arch-move.py writes for MOVES."""
        return {
            "src/acp/transport.zig": self.zig(22, 'const codec = @import("protocol").codec;'),
            "src/protocol/protocol.zig": self.DOOR.replace("= 1;\n", '= 1;\npub const codec = @import("codec.zig");\n').replace(
                'spec.zig");\n', 'spec.zig");\n    _ = @import("codec.zig");\n'
            ),
            "src/unit_test_files.zig": self.LIST.replace('    _ = @import("acp/codec.zig");\n', ""),
        }

    def check(self, files: dict[str, str], moves: dict[str, str], writes: dict[str, str]) -> list[str]:
        for path, text in files.items():
            self.repo.write(path, text)
        base = self.repo.commit()
        for old, new in moves.items():
            self.repo.move(old, new)
        for path, text in writes.items():
            self.repo.write(path, text)
        head = self.repo.commit()
        _, _, failures = run.architecture_report(self.repo.root, base, head, GOOD_BODY)
        return failures

    def test_the_lines_the_move_script_writes_pass(self) -> None:
        self.assertEqual([], self.check(self.files(), self.MOVES, self.written()))
        # The move script makes the same lines: each file it changes here.
        with tempfile.TemporaryDirectory() as folder:
            self.repo = GitRepo(pathlib.Path(folder))
            for path, text in self.files().items():
                self.repo.write(path, text)
            self.repo.commit()
            (self.repo.root.parent / "map.txt").write_text("src/acp/codec.zig -> src/protocol/codec.zig\n", encoding="utf-8")
            done = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts" / "arch-move.py"), str(self.repo.root.parent / "map.txt"), "--no-zig", "--repo", str(self.repo.root)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(0, done.returncode, done.stderr)
            for path, text in self.written().items():
                self.assertEqual(text, (self.repo.root / path).read_text(encoding="utf-8"), path)

    def test_planted_lines_the_move_script_does_not_write_fail(self) -> None:
        written = self.written()
        door, transport, listed = written["src/protocol/protocol.zig"], written["src/acp/transport.zig"], written["src/unit_test_files.zig"]
        planted = (
            ("src/acp/transport.zig", transport.replace(").codec;", ").other;")),
            # The path the move script wrote before FXC-5181, which src/protocol/ refuses.
            ("src/acp/transport.zig", transport.replace('@import("protocol").codec;', '@import("../protocol/codec.zig");')),
            ("src/acp/transport.zig", transport.replace(").codec;", ").codec; // note")),
            ("src/acp/other.zig", self.zig(23, 'const x = @import("protocol").codec;')),
            ("src/protocol/protocol.zig", door.replace("pub const codec", "pub const wire")),
            ("src/protocol/protocol.zig", door.replace('    _ = @import("codec.zig");\n', "")),
            ("src/protocol/protocol.zig", door.replace("pub const codec", "pub const extra = 2;\npub const codec")),
            ("src/protocol/protocol.zig", door.replace('pub const codec = @import("codec.zig");\n', "") + 'pub const codec = @import("codec.zig");\n'),
            ("src/protocol/protocol.zig", door + "pub const extra = 2;\n"),
            ("src/protocol/protocol.zig", door + "\n"),
            ("src/unit_test_files.zig", listed.replace('    _ = @import("acp/transport.zig");\n', "")),
            ("src/unit_test_files.zig", listed + "// extra\n"),
            ("src/unit_test_files.zig", self.LIST.replace("acp/codec.zig", "protocol/codec.zig")),
        )
        for path, text in planted:
            with self.subTest(path=path, text=text), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.assertEqual([f"{path}: a move PR changes only path lines"], self.check(self.files(), self.MOVES, {**written, path: text}))

    def test_a_door_line_for_a_file_that_moves_elsewhere_fails(self) -> None:
        moves = {"src/acp/codec.zig": "src/host/codec.zig"}
        writes = {"src/acp/transport.zig": self.zig(22, 'const codec = @import("../host/codec.zig");'), "src/protocol/protocol.zig": self.written()["src/protocol/protocol.zig"]}
        self.assertEqual(["src/protocol/protocol.zig: a move PR changes only path lines"], self.check(self.files(), moves, writes))

    def test_without_its_door_the_folder_keeps_the_path_rule(self) -> None:
        files = {path: text for path, text in self.files().items() if path != "src/protocol/protocol.zig"}
        by_path = {"src/acp/transport.zig": self.zig(22, 'const codec = @import("../protocol/codec.zig");'), "src/unit_test_files.zig": self.LIST.replace("acp/codec.zig", "protocol/codec.zig")}
        self.assertEqual([], self.check(files, self.MOVES, by_path))
        with tempfile.TemporaryDirectory() as folder:
            self.repo = GitRepo(pathlib.Path(folder))
            self.assertEqual(["src/acp/transport.zig: a move PR changes only path lines"], self.check(files, self.MOVES, {"src/acp/transport.zig": self.written()["src/acp/transport.zig"]}))


class MoveRuleEdgeTests(RepoTestCase):
    """Edge cases of the move rule from the deep review of FXC-5016
    (FXC-5147): a text file with a NUL byte after git's binary scan, an edited
    submodule, a case arm with spaces after its `)`, and a rename that the
    move script refuses. Each fixture goes through the runner, as CI runs
    it."""

    def report(self, base: str, head: str, body: str = GOOD_BODY) -> list[str]:
        _, _, failures = run.architecture_report(self.repo.root, base, head, body)
        return failures

    def zig(self, n: int, *lines: str) -> str:
        return "".join(f"{line}\n" for line in lines) + f"const id = {n};\n" * 5

    def test_planted_path_rewrite_in_a_file_with_a_late_nul_byte_fails(self) -> None:
        # git reads only the first 8000 bytes for a NUL, so it shows the file
        # as text; scripts/arch-move.py reads it as binary and leaves it as it
        # is. The rule must neither crash on the NUL nor read `\0<n>\0` as one
        # of its own marks.
        padding = "line\n" * 1700
        for old, new in (
            ("src/a.zig\nhello\x00world\n", "src/b.zig\nhello\x00world\n"),
            ('"\x000\x00.txt"\n', '"src/b.zig.txt"\n'),
        ):
            with self.subTest(old), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.repo.write("src/a.zig", self.zig(0))
                self.repo.write("docs/big.txt", padding + old)
                base = self.repo.commit()
                self.repo.move("src/a.zig", "src/b.zig")
                self.repo.write("docs/big.txt", padding + new)
                self.assertEqual(["docs/big.txt: a move PR changes only path lines"], self.report(base, self.repo.commit()))

    def set_submodule(self, commit: str) -> None:
        self.repo.git("update-index", "--add", "--cacheinfo", f"160000,{commit},vendor/sub")

    def test_an_edited_submodule_is_judged_without_reading_it_as_a_file(self) -> None:
        # A submodule's patch has a hunk, but the merge base holds a commit
        # for it, not a file to read.
        for kind, problems in (("in-place change", []), ("move", ["vendor/sub: a move PR changes only path lines"])):
            with self.subTest(kind), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.repo.write("src/a.zig", self.zig(0))
                self.repo.git("add", "-A")
                self.set_submodule("1" * 40)
                base = self.repo.commit_index()
                if kind == "move":
                    self.repo.move("src/a.zig", "src/b.zig")
                self.set_submodule("2" * 40)
                head = self.repo.commit_index()
                self.assertEqual(problems, self.report(base, head, GOOD_BODY.replace("Kind: move", f"Kind: {kind}")))

    def arms_check(self, old_line: str, new_line: str) -> list[str]:
        detector = "scripts/detect-ci-need.sh"
        self.repo.write("src/acp/x.zig", self.zig(0))
        self.repo.write(detector, ARMS.replace("  src/acp/*)\n", f"{old_line}\n"))
        base = self.repo.commit()
        self.repo.move("src/acp/x.zig", "src/host/x.zig")
        self.repo.write(detector, ARMS.replace("  src/acp/*)\n", f"{new_line}\n"))
        return self.report(base, self.repo.commit())

    def test_a_case_arm_keeps_the_spaces_after_its_parenthesis(self) -> None:
        # scripts/arch_move_ci.py adds ` | <path>` before the `)` and keeps
        # what follows it, so the arm's line ends as it did.
        refused = ["scripts/detect-ci-need.sh: a move PR changes only path lines"]
        for old, new, problems in (
            ("  src/acp/*)  ", "  src/acp/* | src/host/x.zig)  ", []),
            ("  src/acp/*)\t", "  src/acp/* | src/host/x.zig)\t", []),
            ("  src/acp/*)", "  src/acp/* | src/host/x.zig)   ", refused),
            ("  src/acp/*)  ", "  src/acp/* | src/host/x.zig)", refused),
            ("  src/acp/*)  ", "  src/acp/* | src/host/x.zig) ", refused),
        ):
            with self.subTest(new=new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.assertEqual(problems, self.arms_check(old, new))

    def test_planted_import_rewritten_for_a_refused_rename_fails(self) -> None:
        # The move script refuses a map with a part that starts with `-` and
        # writes nothing, so a refused rename may change no line, even while
        # the PR makes another rename: neither an import written from the
        # refused new place nor one written from the old place.
        imports = 'const y = @import("y.zig");\nconst c = @import("../c.zig");'
        for new in (
            imports.replace('"y.zig"', '"../../acp/y.zig"').replace('"../c.zig"', '"../../d.zig"'),
            imports.replace('"y.zig"', '"../../acp/y.zig"'),
            imports.replace('"../c.zig"', '"../d.zig"'),
        ):
            with self.subTest(new), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                # Long enough that git still pairs the rename with both imports changed.
                pad = tuple(f"const pad_{n} = {n};" for n in range(20))
                files = {"src/acp/x.zig": self.zig(0, imports, *pad), "src/acp/y.zig": self.zig(1), "src/c.zig": self.zig(2)}
                for path, text in files.items():
                    self.repo.write(path, text)
                base = self.repo.commit()
                self.repo.move("src/acp/x.zig", "src/b/c/-x.zig")
                self.repo.move("src/c.zig", "src/d.zig")
                self.repo.write("src/b/c/-x.zig", self.zig(0, new, *pad))
                self.assertEqual(["src/b/c/-x.zig: a move PR changes only path lines"], self.report(base, self.repo.commit()))

    def test_planted_case_arm_in_a_detector_the_move_script_keeps_fails(self) -> None:
        # From the deep review of FXC-5147 (FXC-5164). scripts/arch-move.py
        # adds a path to a case arm only in a detector that it reads as text
        # at the detector's own path. It leaves a detector with a NUL byte
        # after git's binary scan as it is, writes nothing for a rename that
        # it refuses, and adds no arm to a file renamed to a detector's path,
        # so none of these may change a line, not even a case arm.
        detector = "scripts/detect-ci-need.sh"
        arm = ("  src/acp/*)\n", "  src/acp/* | src/host/x.zig)\n")
        late_nul = ARMS + "# pad\n" * 1700 + "# \x00\n"
        for old_path, new_path, text in (
            (detector, detector, late_nul),
            # The move script moves no file that the move check runs.
            (detector, "scripts/detect-macos-need.sh", ARMS),
            # Nor a file with a part that starts with `-`.
            ("scripts/-x.sh", detector, ARMS),
            ("scripts/x.sh", detector, ARMS),
        ):
            with self.subTest(old=old_path, new=new_path), tempfile.TemporaryDirectory() as folder:
                self.repo = GitRepo(pathlib.Path(folder))
                self.repo.write("src/acp/x.zig", self.zig(0))
                self.repo.write(old_path, text)
                base = self.repo.commit()
                self.repo.move("src/acp/x.zig", "src/host/x.zig")
                if old_path != new_path:
                    self.repo.move(old_path, new_path)
                self.repo.write(new_path, text.replace(*arm))
                self.assertEqual([f"{new_path}: a move PR changes only path lines"], self.report(base, self.repo.commit()))

    def test_an_edited_submodule_is_judged_the_same_under_any_diff_submodule_setting(self) -> None:
        # From the deep review of FXC-5147 (FXC-5164). The runner finds an
        # edited submodule by the patch header that `git diff
        # --submodule=short` writes, so a `diff.submodule` setting in a git
        # config must not change what it reads.
        for kind, problems in (
            ("in-place change", []),
            ("move", ["vendor/sub: a move PR changes only path lines"]),
            ("new code", ["vendor/sub: a new code PR only adds lines to existing files"]),
            ("delete", ["vendor/sub: a delete PR changes no binary content or file mode", "a delete PR removes more lines than it adds (1 added, 1 removed)"]),
        ):
            for setting in ("short", "log", "diff"):
                with self.subTest(kind=kind, setting=setting), tempfile.TemporaryDirectory() as folder:
                    self.repo = GitRepo(pathlib.Path(folder))
                    self.repo.git("config", "diff.submodule", setting)
                    self.repo.write("src/a.zig", self.zig(0))
                    self.repo.git("add", "-A")
                    self.set_submodule("1" * 40)
                    base = self.repo.commit_index()
                    if kind == "move":
                        self.repo.move("src/a.zig", "src/b.zig")
                    self.set_submodule("2" * 40)
                    head = self.repo.commit_index()
                    self.assertEqual(problems, self.report(base, head, GOOD_BODY.replace("Kind: move", f"Kind: {kind}")))


class CheckFileTests(RepoTestCase):
    path = "ci/arch-v2/FXC-7.json"

    def report(self, base: str) -> tuple[list[str], list[str]]:
        self.repo.commit()
        return run.check_file_report(self.repo.root, base)

    def base_with(self, text: str) -> str:
        self.repo.write(self.path, text)
        return self.repo.commit()

    def test_planted_base_that_is_no_commit_is_one_escaped_line(self) -> None:
        self.repo.write(self.path, check_file("enforced", PASSING))
        self.repo.commit()
        lines, failures = self.report("dedede\u202e")
        self.assertEqual([], lines)
        self.assertEqual(1, len(failures))
        self.assertTrue(failures[0].startswith("check files: cannot read the base commit: "), failures)
        self.assertNotIn("\u202e", failures[0])
        self.assertNotIn("\n", failures[0])

    def test_a_base_cannot_become_a_git_option(self) -> None:
        self.base_with(check_file("enforced", PASSING))
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            check_files.base_files(self.repo.root, "--abbrev=4")
        self.assertIn(b"Not a valid object name --abbrev=4", raised.exception.stderr)

    def test_planted_check_file_weaker_than_main_fails(self) -> None:
        base = self.base_with(check_file("enforced", PASSING))
        self.repo.write(self.path, check_file("pending", PASSING))
        _, failures = self.report(base)
        self.assertEqual(["ci/arch-v2/FXC-7.json: went from enforced to pending"], failures)

    def test_every_weaker_edit_fails(self) -> None:
        base = self.base_with(check_file("pending", PASSING, FAILING))
        weaker = {
            "removed": check_file("pending", FAILING),
            "changed its command": check_file("pending", {**PASSING, "argv": ["echo"]}, FAILING),
            "went from passes true to false": check_file("pending", {**PASSING, "passes": False}, FAILING),
        }
        for what, text in weaker.items():
            with self.subTest(what):
                self.repo.write(self.path, text)
                _, failures = self.report(base)
                self.assertEqual(1, len(failures), failures)
                self.assertIn(what, failures[0])
        (self.repo.root / self.path).unlink()
        _, failures = self.report(base)
        self.assertEqual(["ci/arch-v2/FXC-7.json: deleted; a check file can only become stricter"], failures)

    def test_stricter_edits_pass(self) -> None:
        not_marked = {"name": "later", "argv": ["true"], "passes": False}
        base = self.base_with(check_file("pending", PASSING, not_marked))
        lines, failures = self.report(base)
        self.assertEqual([], failures)
        self.assertIn('    it passes now: set "passes": true so it cannot go back', lines)
        self.repo.write(self.path, check_file("pending", PASSING, {**not_marked, "passes": True}, FAILING))
        self.assertEqual([], self.report(base)[1])
        self.repo.write(self.path, check_file("enforced", PASSING, not_marked))
        self.assertEqual([], self.report(base)[1])

    def test_pending_fails_only_when_progress_goes_back(self) -> None:
        base = self.repo.commit()
        self.repo.write(self.path, check_file("pending", PASSING, FAILING))
        lines, failures = self.report(base)
        self.assertEqual([], failures)
        self.assertIn("FXC-7 (pending): 1/2 checks pass", lines)
        self.repo.write(self.path, check_file("pending", {**PASSING, "argv": ["false"]}, FAILING))
        self.assertEqual(1, len(self.report(base)[1]))

    def test_enforced_fails_on_any_failing_check(self) -> None:
        base = self.repo.commit()
        self.repo.write(self.path, check_file("enforced", PASSING, FAILING))
        _, failures = self.report(base)
        self.assertEqual(1, len(failures))
        self.assertIn("check 'false' failed", failures[0])

    def test_a_check_that_cannot_start_fails_with_a_clear_line(self) -> None:
        base = self.repo.commit()
        self.repo.write("ci/arch-v2/not-executable.sh", "exit 0\n")
        self.repo.write(self.path, check_file("enforced", {"name": "x", "argv": ["ci/arch-v2/not-executable.sh"]}))
        _, failures = self.report(base)
        self.assertEqual(1, len(failures))
        self.assertIn("cannot start:", failures[0])

    def test_planted_check_file_that_is_not_utf8_fails_with_a_clear_line(self) -> None:
        base = self.repo.commit()
        (self.repo.root / "ci/arch-v2").mkdir(parents=True)
        (self.repo.root / self.path).write_bytes(b"\xff" + check_file("enforced", PASSING).encode())
        self.assertEqual(([], ["ci/arch-v2/FXC-7.json: not UTF-8 text"]), self.report(base))
        base = self.repo.commit()
        self.assertEqual(([], ["ci/arch-v2/FXC-7.json: not UTF-8 text"]), self.report(base))

    def test_check_output_that_is_not_utf8_is_shown(self) -> None:
        base = self.repo.commit()
        script = "import sys; sys.stdout.buffer.write(b'bad \\xff byte'); sys.exit(1)"
        self.repo.write(self.path, check_file("enforced", {"name": "bytes", "argv": ["python3", "-c", script]}))
        _, failures = self.report(base)
        self.assertEqual(["ci/arch-v2/FXC-7.json: check 'bytes' failed:\nbad \ufffd byte"], failures)

    def test_shapes_it_does_not_know_fail(self) -> None:
        bad = {
            "unknown key": json.dumps({"ticket": "FXC-7", "state": "enforced", "checks": [PASSING], "skip": True}),
            "wrong ticket": check_file("enforced", PASSING).replace("FXC-7", "FXC-8"),
            "unknown state": check_file("off", PASSING),
            "no checks": check_file("enforced"),
            "string argv": check_file("enforced", {"name": "a", "argv": "true"}),
            "same name twice": check_file("enforced", PASSING, PASSING),
        }
        for what, text in bad.items():
            with self.subTest(what), self.assertRaises(check_files.CheckFileError):
                check_files.parse(self.path, text)

    def test_the_repository_check_files_parse(self) -> None:
        files = check_files.tree_files(REPO_ROOT)
        self.assertIn("ci/arch-v2/FXC-4083.json", files)


# Runs run.check_file_report in a child process and prints its result as JSON.
CHILD_REPORT = "import json, pathlib, sys, run; print(json.dumps(run.check_file_report(pathlib.Path(sys.argv[1]), sys.argv[2])))"
CHILD_MEMORY_BYTES = 1 << 30
CHILD_SECONDS = 60


# Only Linux holds a process to its address space limit.
MEMORY_LIMIT_HOLDS = sys.platform.startswith("linux")


def limit_child_memory() -> None:
    if MEMORY_LIMIT_HOLDS:
        resource.setrlimit(resource.RLIMIT_AS, (CHILD_MEMORY_BYTES, CHILD_MEMORY_BYTES))


class CheckFileReadTests(RepoTestCase):
    """A check file in the tree is read only when it is a regular file, and
    at most CHECK_FILE_MAX_BYTES of it: a planted symlink, FIFO or folder, or
    a file that is too large, fails with one escaped line."""

    path = CheckFileTests.path

    def setUp(self) -> None:
        super().setUp()
        self.base = self.repo.commit()
        (self.repo.root / "ci/arch-v2").mkdir(parents=True)

    def report_in_child(self) -> tuple[list[str], list[str]]:
        """The report from a child process with CHILD_MEMORY_BYTES of address
        space and CHILD_SECONDS, so a runner that reads without a limit, or
        blocks on a FIFO, fails this test instead of filling the memory."""
        try:
            done = subprocess.run(
                [sys.executable, "-c", CHILD_REPORT, str(self.repo.root), self.base],
                cwd=HERE,
                capture_output=True,
                text=True,
                timeout=CHILD_SECONDS,
                preexec_fn=limit_child_memory,
            )
        except subprocess.TimeoutExpired:
            self.fail(f"the runner did not finish reading the check files in {CHILD_SECONDS} seconds")
        self.assertEqual(0, done.returncode, done.stderr[-2000:])
        lines, failures = json.loads(done.stdout)
        return lines, failures

    def test_planted_check_file_that_links_to_dev_zero_fails_with_one_line(self) -> None:
        if not MEMORY_LIMIT_HOLDS:
            self.skipTest("without a memory limit, a runner that reads /dev/zero fills the memory; CI runs this on Linux")
        (self.repo.root / self.path).symlink_to("/dev/zero")
        expected = ["ci/arch-v2/FXC-7.json: is a symlink; a check file must be a regular file"]
        self.assertEqual(([], expected), self.report_in_child())

    def test_planted_check_file_that_is_a_fifo_fails_with_one_line(self) -> None:
        os.mkfifo(self.repo.root / self.path)
        self.assertEqual(([], ["ci/arch-v2/FXC-7.json: is not a regular file"]), self.report_in_child())

    def test_planted_symlink_to_a_good_check_file_fails(self) -> None:
        self.repo.write("ci/arch-v2/good.json", check_file("enforced", PASSING))
        (self.repo.root / self.path).symlink_to("good.json")
        expected = ["ci/arch-v2/FXC-7.json: is a symlink; a check file must be a regular file"]
        self.assertEqual(([], expected), run.check_file_report(self.repo.root, self.base))

    def test_a_symlink_swapped_in_after_the_symlink_check_is_not_followed(self) -> None:
        # The symlink check sees a regular file; a symlink to a good check
        # file takes its place before the open, which must not follow it.
        self.repo.write("ci/arch-v2/good.json", check_file("enforced", PASSING))
        (self.repo.root / self.path).symlink_to("good.json")
        with mock.patch.object(pathlib.Path, "is_symlink", return_value=False):
            lines, failures = run.check_file_report(self.repo.root, self.base)
        self.assertEqual([], lines)
        self.assertEqual(1, len(failures), failures)
        self.assertTrue(failures[0].startswith("ci/arch-v2/FXC-7.json: cannot be read: "), failures)
        self.assertNotIn("\n", failures[0])

    def test_planted_folder_named_like_a_check_file_fails_with_one_line(self) -> None:
        (self.repo.root / self.path).mkdir()
        expected = ["ci/arch-v2/FXC-7.json: is not a regular file"]
        self.assertEqual(([], expected), run.check_file_report(self.repo.root, self.base))

    def test_planted_check_file_larger_than_the_limit_fails_with_one_line(self) -> None:
        limit = check_files.CHECK_FILE_MAX_BYTES
        self.repo.write(self.path, check_file("enforced", PASSING).ljust(limit + 1))
        expected = [f"ci/arch-v2/FXC-7.json: is larger than {limit:,} bytes, the most a check file may hold"]
        self.assertEqual(([], expected), self.report_in_child())

    def test_a_huge_check_file_is_not_read_whole(self) -> None:
        if not MEMORY_LIMIT_HOLDS:
            self.skipTest("without a memory limit, a runner that reads the whole file fills the memory; CI runs this on Linux")
        with open(self.repo.root / self.path, "wb") as file:
            file.truncate(4 * CHILD_MEMORY_BYTES)
        limit = check_files.CHECK_FILE_MAX_BYTES
        expected = [f"ci/arch-v2/FXC-7.json: is larger than {limit:,} bytes, the most a check file may hold"]
        self.assertEqual(([], expected), self.report_in_child())

    def test_a_check_file_at_the_limit_is_read(self) -> None:
        self.repo.write(self.path, check_file("enforced", PASSING).ljust(check_files.CHECK_FILE_MAX_BYTES))
        self.assertEqual((["FXC-7 (enforced): 1/1 checks pass", "  pass: true"], []), run.check_file_report(self.repo.root, self.base))

    def test_a_check_file_error_is_one_escaped_line(self) -> None:
        self.repo.write(self.path, check_file("enforced", {"name": HOSTILE_NAME, "argv": "true"}))
        expected = [f"ci/arch-v2/FXC-7.json: {HOSTILE_SHOWN}: argv must be a non-empty list of non-empty strings"]
        self.assertEqual(([], expected), run.check_file_report(self.repo.root, self.base))


class BaseTests(RepoTestCase):
    """The workflow's base is the first parent of the merge commit it checks
    out, as scripts/ci-diff-base.sh names it, not the base the pull request
    recorded when it was opened: main moves after that."""

    def test_the_merge_commits_first_parent_is_the_base(self) -> None:
        repo = self.repo
        repo.write("tests/e2e/cli.test.ts", "test('a', () => {})\n")
        stale = repo.commit()
        repo.git("switch", "-q", "-c", "pr")
        repo.write("docs/note.md", "note\n")
        repo.commit()
        repo.git("switch", "-q", "main")
        repo.write(CheckFileTests.path, check_file("enforced", PASSING))
        repo.write("tests/e2e/cli.test.ts", "test('b', () => {})\n")
        main = repo.commit()
        repo.git("switch", "-q", "pr")
        repo.git("merge", "-q", "--no-edit", "main")
        repo.write(CheckFileTests.path, check_file("pending", PASSING))
        head = repo.commit()
        repo.git("switch", "-q", "--detach", "main")
        repo.git("merge", "-q", "--no-ff", "--no-edit", head)

        script = REPO_ROOT / "scripts" / "ci-diff-base.sh"
        env = {**os.environ, "GITHUB_EVENT_NAME": "pull_request"}
        base = subprocess.run(["bash", str(script)], cwd=repo.root, env=env, check=True, capture_output=True, text=True)
        self.assertEqual(main, base.stdout.strip())
        self.assertNotEqual(stale, main)

        _, failures = run.check_file_report(repo.root, main)
        self.assertEqual(["ci/arch-v2/FXC-7.json: went from enforced to pending"], failures)
        self.assertEqual([], pr_rules.frozen_problems(pr_rules.diff_changes(repo.root, main, head)))


class SizeTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)

    BASE_SHA = "b" * 40
    MERGE_SHA = "e" * 40

    def report(self, base: object, head: object, delta: object, head_sha: str = MERGE_SHA) -> pathlib.Path:
        path = self.folder / "report.json"
        body = {
            "target": "x86_64-linux",
            "base": {"size_bytes": base, "source_sha": self.BASE_SHA},
            "head": {"size_bytes": head, "source_sha": head_sha},
            "delta": {"size_bytes": delta},
        }
        path.write_text(json.dumps(body), encoding="utf-8")
        return path

    def test_planted_report_with_true_or_false_sizes_is_unknown(self) -> None:
        size = size_report.read_report("x86_64-linux", self.report(False, True, True), self.main_did_not_move)
        self.assertIsNone(size.delta_bytes)
        self.assertIn("not a number of bytes", size.line())

    def test_planted_report_with_float_string_or_infinite_sizes_is_unknown(self) -> None:
        for sizes in ((100.5, 90.5, -10.0), (100.0, 90.0, -10.0), ("100", "90", "-10"), (float("inf"), 90, -10)):
            with self.subTest(sizes):
                size = size_report.read_report("x86_64-linux", self.report(*sizes), self.main_did_not_move)
                self.assertIsNone(size.delta_bytes)
                self.assertIn("not a number of bytes", size.line())

    def test_a_gh_reply_that_is_not_utf8_is_read(self) -> None:
        bin_dir = self.folder / "bin"
        bin_dir.mkdir()
        reply = self.folder / "reply.json"
        reply.write_bytes(b'{"workflow_runs": [{"run_number": 1, "status": "completed", "id": 5, "name": "bad \xff"}]}')
        (bin_dir / "gh").write_text(f"#!/bin/sh\nexec cat '{reply}'\n", encoding="utf-8")
        (bin_dir / "gh").chmod(0o755)
        with mock.patch.dict(os.environ, {"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}):
            self.assertEqual((5, ""), size_report.find_run("o/r", "0" * 40, 0))

    def test_planted_report_with_a_bad_commit_is_unknown_and_never_asked_for(self) -> None:
        def never(sha: str) -> str:
            raise AssertionError(f"asked GitHub for {sha!r}")

        for sha in ("m" * 40, "../../user", "E" * 40, "e" * 39):
            with self.subTest(sha):
                size = size_report.read_report("x86_64-linux", self.report(100, 90, -10, head_sha=sha), never)
                self.assertIsNone(size.delta_bytes)
                self.assertIn("not a commit", size.line())

    def test_a_hanging_gh_stops_at_the_wait(self) -> None:
        bin_dir = self.folder / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text("#!/bin/sh\nexec sleep 30\n", encoding="utf-8")
        (bin_dir / "gh").chmod(0o755)
        started = time.monotonic()
        with mock.patch.dict(os.environ, {"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}):
            sizes = size_report.fetch("o/r", "0" * 40, 1, self.folder, 1)
        self.assertLess(time.monotonic() - started, 10)
        self.assertEqual([None, None], [size.delta_bytes for size in sizes])
        self.assertIn("TimeoutExpired", sizes[0].line())

    def test_a_transient_gh_error_is_tried_again_until_the_deadline(self) -> None:
        error = subprocess.CalledProcessError(1, ["gh"], "", "HTTP 502 Bad Gateway")
        runs = {"workflow_runs": [{"run_number": 1, "status": "completed", "id": 5}]}
        with mock.patch.object(size_report, "gh_json", side_effect=[error, runs]) as gh, mock.patch.object(
            size_report.time, "sleep"
        ):
            self.assertEqual((5, ""), size_report.find_run("o/r", "0" * 40, 60))
        self.assertEqual(2, gh.call_count)

    def test_a_download_that_cannot_start_is_unknown(self) -> None:
        for error in (OSError("spawn failed"), subprocess.TimeoutExpired(["gh"], 1)):
            run_found = mock.patch.object(size_report, "find_run", return_value=(5, ""))
            download = mock.patch.object(size_report.subprocess, "run", side_effect=error)
            with self.subTest(error), run_found, download:
                sizes = size_report.fetch("o/r", "0" * 40, 1, self.folder, 0)
                self.assertEqual([None, None], [size.delta_bytes for size in sizes])
                self.assertIn("cannot be downloaded", sizes[0].line())

    def test_a_failed_download_says_why(self) -> None:
        failed = subprocess.CompletedProcess(["gh"], 1, "", "no artifact matches any of the names\n")
        run_found = mock.patch.object(size_report, "find_run", return_value=(5, ""))
        with run_found, mock.patch.object(size_report.subprocess, "run", return_value=failed):
            sizes = size_report.fetch("o/r", "0" * 40, 1, self.folder, 0)
        self.assertEqual(
            "x86_64-linux: unknown (no binary-size-evidence-linux-x86_64-1 in run 5: no artifact matches any of the names)",
            sizes[0].line(),
        )

    def test_a_report_gives_the_delta(self) -> None:
        size = size_report.read_report("x86_64-linux", self.report(100, 90, -10), self.main_did_not_move)
        self.assertEqual(-10, size.delta_bytes)
        self.assertEqual("x86_64-linux: -10 bytes (base 100, head 90)", size.line())

    def main_did_not_move(self, sha: str) -> str:
        return self.BASE_SHA if sha == self.MERGE_SHA else "x" * 40

    def test_planted_report_after_main_moved_is_unknown(self) -> None:
        # binary-size.yml compares the merge commit with the PR's recorded
        # base; once main moves, its delta holds main's own changes too.
        size = size_report.read_report("x86_64-linux", self.report(100, 90, -10), lambda sha: "c" * 40)
        self.assertIsNone(size.delta_bytes)
        self.assertIn("-10 bytes", size.line())
        self.assertIn("include main's own changes", size.line())
        unreadable = size_report.read_report("x86_64-linux", self.report(100, 90, -10), lambda sha: None)
        self.assertIsNone(unreadable.delta_bytes)

    def test_a_missing_base_is_unknown_never_zero(self) -> None:
        size = size_report.read_report("x86_64-linux", self.folder / "report.json", self.main_did_not_move)
        self.assertIsNone(size.delta_bytes)
        self.assertTrue(size.line().startswith("x86_64-linux: unknown"))

    def test_a_report_that_does_not_add_up_is_unknown(self) -> None:
        self.assertIsNone(size_report.read_report("x86_64-linux", self.report(100, 90, 0), self.main_did_not_move).delta_bytes)
        self.assertIsNone(size_report.read_report("aarch64-linux", self.report(100, 90, -10), self.main_did_not_move).delta_bytes)

    def test_a_gh_error_is_unknown_never_zero(self) -> None:
        error = subprocess.CalledProcessError(1, ["gh"], "", "HTTP 500")
        with mock.patch.object(size_report, "gh_json", side_effect=error):
            sizes = size_report.fetch("o/r", "0" * 40, 1, self.folder, 0)
        self.assertEqual([None, None], [size.delta_bytes for size in sizes])
        self.assertIn("cannot be read", sizes[0].line())

    def test_a_gh_reply_that_is_not_an_object_is_unknown(self) -> None:
        for reply in ([], None, "text"):
            with self.subTest(reply), mock.patch.object(size_report, "gh_json", return_value=reply):
                sizes = size_report.fetch("o/r", "0" * 40, 1, self.folder, 0)
                self.assertEqual([None, None], [size.delta_bytes for size in sizes])

    def test_artifact_names_match_binary_size_yml(self) -> None:
        workflow = (REPO_ROOT / ".github" / "workflows" / "pr.yml").read_text(encoding="utf-8")
        action = (REPO_ROOT / ".github" / "actions" / "binary-size-report" / "action.yml").read_text(encoding="utf-8")
        self.assertIn("EVIDENCE_NAME: linux-${{ matrix.arch }}-${{ github.event.pull_request.number || github.sha }}", workflow)
        self.assertIn("name: binary-size-evidence-${{ env.EVIDENCE_NAME }}", action)
        self.assertIn("fx-binary-size-evidence/report.json", action)
        self.assertEqual("binary-size-evidence-linux-aarch64-42", size_report.artifact_name("aarch64-linux", 42))


class CiCase(RepoTestCase):
    """A fixture repository with one change, for running run.py ci on it. It
    has no tests of its own, so other test files can build on it."""

    def setUp(self) -> None:
        super().setUp()
        self.summary = self.repo.root.parent / f"{self.repo.root.name}-summary.md"
        self.addCleanup(self.summary.unlink, missing_ok=True)
        # The fixture has none of the folders the ratchet counts in;
        # BaseRunnerTests runs the ratchet on trees that have them.
        patches = (
            mock.patch.object(run, "REPO_ROOT", self.repo.root),
            mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(self.summary)}),
            mock.patch.object(run, "ratchet_report", return_value=(["ratchet: passes"], [])),
        )
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        self.ratchet = run.ratchet_report
        self.repo.write("docs/a.md", "a\n")
        self.repo.write(CheckFileTests.path, check_file("enforced", PASSING))
        self.repo.write(lane.MOVE_MAP, "src/old/\n")
        self.base = self.repo.commit()
        self.repo.write("docs/a.md", "a\nb\n")
        self.head = self.repo.commit()

    def ci(self, labels: list[str], body: str) -> int:
        event = self.repo.root.parent / f"{self.repo.root.name}-event.json"
        self.addCleanup(event.unlink, missing_ok=True)
        pull = {"number": 7, "body": body, "labels": [{"name": name} for name in labels]}
        event.write_text(json.dumps({"pull_request": pull}), encoding="utf-8")
        args = ["ci", "--base", self.base, "--head", self.head, "--event", str(event), "--repo", "o/r"]
        stdout = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
        with mock.patch("sys.stdout", stdout):
            code = run.main(args)
            stdout.flush()
        self.stdout = stdout.buffer.getvalue().decode("utf-8")
        return code

    def assert_shown_safely(self, expected_line: str) -> None:
        """`expected_line` is a whole line of the job log and of the step
        summary, and neither holds a character that drives a terminal or
        changes the layout around it."""
        for shown in (self.stdout, self.summary.read_text(encoding="utf-8")):
            self.assertIn(f"\n{expected_line}\n", shown)
            self.assertFalse(any(char in shown for char in "\x1b\u202e\r"), shown)


class CiTests(CiCase):
    """run.py ci, end to end: the event file, the label, and the step summary."""

    def test_an_unlabeled_pull_request_runs_the_check_files_and_the_lane_check(self) -> None:
        with mock.patch.object(size_report, "fetch") as fetch:
            self.assertEqual(0, self.ci([], "no lines"))
        fetch.assert_not_called()
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("## arch-v2\n", summary)
        self.assertIn("FXC-7 (enforced): 1/1 checks pass", summary)
        self.assertIn("lane check: passes", summary)
        self.assertIn("ratchet: passes", summary)
        self.assertIn("no `architecture` label: the check files and the lane check ran", summary)
        self.ratchet.assert_called_once_with(self.repo.root, self.base, None)

    def test_the_ratchet_gets_the_kind_of_an_architecture_pull_request(self) -> None:
        body = "Ticket: FXC-7\nKind: docs\nSize: 0 bytes\n"
        with mock.patch.object(size_report, "fetch", return_value=UNCHANGED_SIZES):
            self.assertEqual(0, self.ci(["architecture"], body))
        self.ratchet.assert_called_once_with(self.repo.root, self.base, "docs")

    def test_planted_ratchet_failure_fails_the_pull_request_before_its_size(self) -> None:
        self.ratchet.return_value = (["ratchet: fails"], ["ratchet: src/ui/a.zig: 1 imports"])
        body = "Ticket: FXC-7\nKind: docs\nSize: 0 bytes\n"
        with mock.patch.object(size_report, "fetch") as fetch:
            self.assertEqual(1, self.ci(["architecture"], body))
        fetch.assert_not_called()
        self.assertIn("- ratchet: src/ui/a.zig: 1 imports", self.summary.read_text(encoding="utf-8"))

    def test_the_tree_option_names_the_checkout_to_check(self) -> None:
        # The runner's own folder holds no check file of the fixture: the
        # check files and the lane check read the tree that --tree names.
        with mock.patch.object(run, "REPO_ROOT", REPO_ROOT / "no-such-folder"):
            self.repo.write("src/host/x.zig", "const x = 1;\n")
            self.head = self.repo.commit()
            event = self.repo.root.parent / f"{self.repo.root.name}-event.json"
            self.addCleanup(event.unlink, missing_ok=True)
            event.write_text(json.dumps({"pull_request": {"number": 7, "body": "", "labels": []}}), encoding="utf-8")
            args = ["ci", "--tree", str(self.repo.root), "--base", self.base, "--head", self.head, "--event", str(event), "--repo", "o/r"]
            with mock.patch("sys.stdout"):
                self.assertEqual(1, run.main(args))
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("FXC-7 (enforced): 1/1 checks pass", summary)
        self.assertIn("- lane check: src/host/x.zig: creates src/host/", summary)

    def test_planted_unlabeled_pull_request_that_creates_src_host_fails_the_lane_check(self) -> None:
        self.repo.write("src/host/x.zig", "const x = 1;\n")
        self.head = self.repo.commit()
        with mock.patch.object(size_report, "fetch") as fetch:
            self.assertEqual(1, self.ci([], "no lines"))
        fetch.assert_not_called()
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("lane check: 1 problems", summary)
        self.assertIn("- lane check: src/host/x.zig: creates src/host/, a new fx-architect v2 folder; keep the files", summary)

    def test_planted_unlabeled_pull_request_with_a_hostile_name_shows_it_escaped(self) -> None:
        # The lane check reads git's paths with surrogateescape, and a path
        # is outside text (RULES.md R3.1, R4.6).
        self.repo.stage(f"src/host/{HOSTILE_NAME}.zig", "const x = 1;\n")
        self.head = self.repo.commit_index()
        self.assertEqual(1, self.ci([], "no lines"))
        self.assert_shown_safely(f"- lane check: src/host/{HOSTILE_SHOWN}.zig: creates src/host/, a new fx-architect v2 folder; {lane.HOW_TO_FIX}")

    def test_planted_lane_error_is_one_escaped_line(self) -> None:
        # git's error names the revision, with a right-to-left override that
        # git writes as it is, and spans lines; the lane CLI's show_error
        # shows it the same way.
        lines, failures = run.lane_report(self.repo.root, "nope\u202e", self.head)
        self.assertEqual(["lane check: cannot run"], lines)
        self.assertEqual(1, len(failures))
        self.assertTrue(failures[0].startswith("lane check: git diff failed: "), failures)
        self.assertIn("nope\\u202e", failures[0])
        self.assertIn("\\x0a", failures[0])
        self.assertFalse(any(char in failures[0] for char in "\u202e\n"), failures)

    def test_planted_architecture_pull_request_on_a_base_that_is_no_commit_is_one_escaped_line(self) -> None:
        body = "Ticket: FXC-7\nKind: docs\nSize: 0 bytes\n"
        kind, lines, failures = run.architecture_report(self.repo.root, "dedede\u202e", self.head, body)
        self.assertEqual("docs", kind)
        self.assertEqual(["kind: docs, diff cannot be read"], lines)
        self.assertEqual(1, len(failures))
        self.assertTrue(failures[0].startswith("diff: cannot read the change: "), failures)
        self.assertNotIn("\u202e", failures[0])
        self.assertNotIn("\n", failures[0])

    def test_planted_architecture_pull_request_with_a_hostile_name_shows_it_escaped(self) -> None:
        self.repo.stage(f"docs/{HOSTILE_NAME}.txt", "x\n")
        self.head = self.repo.commit_index()
        body = "Ticket: FXC-7\nKind: docs\nSize: 0 bytes\n"
        with mock.patch.object(size_report, "fetch") as fetch:
            self.assertEqual(1, self.ci(["architecture"], body))
        fetch.assert_not_called()
        self.assert_shown_safely(f"- docs/{HOSTILE_SHOWN}.txt: a docs PR changes only Markdown files")

    def test_planted_check_output_with_escapes_keeps_its_lines_and_shows_the_escapes(self) -> None:
        stdout = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
        with mock.patch("sys.stdout", stdout):
            run.show(["ok"], ["ci/arch-v2/FXC-7.json: check 'c' failed:\n\x1b[31mred\x1b[0m\r\u202eend"])
            stdout.flush()
        self.stdout = stdout.buffer.getvalue().decode("utf-8")
        self.assert_shown_safely("- ci/arch-v2/FXC-7.json: check 'c' failed:")
        self.assert_shown_safely("\\x1b[31mred\\x1b[0m\\x0d\\u202eend")

    def test_the_same_change_with_the_architecture_label_skips_the_lane_check(self) -> None:
        self.repo.write("src/host/x.zig", "const x = 1;\n")
        self.head = self.repo.commit()
        body = "Ticket: FXC-7\nKind: new code\nSize: 0 bytes\n"
        with mock.patch.object(size_report, "fetch", return_value=UNCHANGED_SIZES):
            self.assertEqual(0, self.ci(["architecture"], body))
        self.assertNotIn("lane check", self.summary.read_text(encoding="utf-8"))

    def test_planted_unlabeled_pull_request_on_a_base_with_no_move_map_fails(self) -> None:
        self.repo.git("rm", "-q", lane.MOVE_MAP)
        self.head = self.repo.commit()
        self.base = self.head
        self.assertEqual(1, self.ci([], "no lines"))
        self.assertIn("- lane check: scripts/architecture_move_map.txt is missing", self.summary.read_text(encoding="utf-8"))

    def test_an_architecture_pull_request_shows_its_size(self) -> None:
        body = "Ticket: FXC-7\nKind: docs\nSize: 0 bytes\n"
        with mock.patch.object(size_report, "fetch", return_value=UNCHANGED_SIZES) as fetch:
            self.assertEqual(0, self.ci(["architecture"], body))
        self.assertEqual(("o/r", self.head, 7), fetch.call_args.args[:3])
        self.assertEqual(run.DEFAULT_SIZE_WAIT_SECONDS, fetch.call_args.args[4])
        self.assertEqual(60 * 60, run.DEFAULT_SIZE_WAIT_SECONDS)
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("kind: docs, 1 files changed", summary)
        self.assertIn("  x86_64-linux: +0 bytes (base 5, head 5)", summary)

    def test_planted_architecture_pull_request_that_fails_does_not_wait_for_its_size(self) -> None:
        body = "Ticket: FXC-7\nKind: move\nSize: 0 bytes\n"
        with mock.patch.object(size_report, "fetch") as fetch:
            self.assertEqual(1, self.ci(["architecture"], body))
        fetch.assert_not_called()
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("docs/a.md: a move PR changes only path lines", summary)
        self.assertIn("not read: the failures below come first", summary)

    def test_planted_backticks_cannot_close_the_summary_fence(self) -> None:
        with mock.patch("sys.stdout"):
            run.show(["ok"], ["`Ticket: ```` x` is not `FXC-<n>`\n# injected"])
        lines = self.summary.read_text(encoding="utf-8").split("\n")
        fence = lines[2]
        self.assertEqual("`" * 5, fence)
        self.assertEqual(2, lines.count(fence))
        self.assertEqual(fence, lines[-2])

    def test_planted_failure_with_a_name_that_is_not_utf8_is_shown(self) -> None:
        # pr_rules reads git's paths with surrogateescape, so a name that is
        # not UTF-8 reaches show() as lone surrogates. The PR text is JSON,
        # whose `\ud800` escape is a lone surrogate too, but not a byte.
        stdout = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
        with mock.patch("sys.stdout", stdout):
            run.show(["ok"], ["docs/bad\udcff.txt: a docs PR changes only Markdown files", "text \ud800 end"])
            stdout.flush()
        self.stdout = stdout.buffer.getvalue().decode("utf-8")
        self.assert_shown_safely("- docs/bad\\xff.txt: a docs PR changes only Markdown files")
        self.assert_shown_safely("- text \ufffd end")

    def test_planted_huge_check_output_is_cut_in_the_summary(self) -> None:
        with mock.patch("sys.stdout"):
            run.show(["ok"], ["x" * (2 * run.SUMMARY_MAX_BYTES)])
        summary = self.summary.read_bytes()
        self.assertLess(len(summary), run.SUMMARY_MAX_BYTES + 200)
        self.assertLess(run.SUMMARY_MAX_BYTES, 1024 * 1024)
        self.assertIn(b"the rest is in the job log", summary)
        self.assertTrue(summary.endswith(b"\n```\n"))


WORKFLOW = REPO_ROOT / ".github" / "workflows" / "pr.yml"
RATCHET_FOLDERS = tuple(dict.fromkeys(folder for rule in ratchet.RULES for folder in rule.sources + rule.targets))
AGENT_IMPORT = 'const agent = @import("../core/agent/agent_loop.zig");\n'
ALWAYS_PASSES = "import sys\n\nsys.exit(0)\n"


def workflow_step_script(name: str) -> str:
    """The `run: |` block of the arch-v2 workflow's step called `name`."""
    lines = WORKFLOW.read_text(encoding="utf-8").split("\n")
    start = lines.index(f"      - name: {name}")
    block = next(index for index in range(start + 1, len(lines)) if lines[index] == "        run: |")
    script = []
    for line in lines[block + 1 :]:
        if line and not line.startswith(" " * 10):
            break
        script.append(line[10:])
    return "\n".join(script)


class BaseRunnerTests(RepoTestCase):
    """The workflow runs the base commit's runner, lane check and ratchet on
    the pull request's tree, so a pull request that edits them to pass still
    fails (FXC-4677)."""

    def write_ratchet_tree(self, files: dict[str, str], baseline: dict[str, int]) -> None:
        for folder in RATCHET_FOLDERS:
            self.repo.write(f"{folder}.keep", "")
        for path, text in files.items():
            self.repo.write(path, text)
        self.repo.write(ratchet.BASELINE.as_posix(), json.dumps(baseline) + "\n")

    def test_planted_pull_request_that_edits_the_runner_lane_and_ratchet_to_pass_still_fails(self) -> None:
        repo = self.repo
        # The base holds this checkout's runner and the scripts it imports.
        shutil.copytree(REPO_ROOT / "scripts", repo.root / "scripts", ignore=shutil.ignore_patterns("tests", "pgso", "themes", "__pycache__"))
        for file in HERE.glob("*.py"):
            repo.write(f"ci/arch-v2/{file.name}", file.read_text(encoding="utf-8"))
        repo.write(CheckFileTests.path, check_file("enforced", PASSING))
        for folder in RATCHET_FOLDERS:
            repo.write(f"{folder}.keep", "")
        repo.write("src/core/agent/agent_loop.zig", "pub const loop = 1;\n")
        base = repo.commit()
        baseline = json.loads((repo.root / ratchet.BASELINE).read_text(encoding="utf-8"))
        allowed = ratchet.totals(baseline)["tui-to-engine"]

        # The probe of PR #6477's ship gate: the runner always passes. The
        # lane check and the ratchet find nothing, and the baseline allows
        # the new import.
        repo.git("switch", "-q", "-c", "pr")
        repo.write("ci/arch-v2/run.py", ALWAYS_PASSES)
        repo.write("scripts/check_architecture_lane.py", "def problems(*args):\n    return []\n")
        repo.write("scripts/check_architecture_ratchet.py", ALWAYS_PASSES)
        repo.write(ratchet.BASELINE.as_posix(), json.dumps({**baseline, "src/ui/footer.zig": 1}) + "\n")
        repo.write("src/host/x.zig", "const x = 1;\n")
        repo.write("src/ui/footer.zig", AGENT_IMPORT)
        head = repo.commit()
        repo.git("switch", "-q", "--detach", base)
        repo.git("merge", "-q", "--no-ff", "--no-edit", head)

        event = repo.root.parent / f"{repo.root.name}-event.json"
        self.addCleanup(event.unlink, missing_ok=True)
        event.write_text(json.dumps({"pull_request": {"number": 7, "body": "", "labels": []}}), encoding="utf-8")
        own = subprocess.run(
            ["python3", "ci/arch-v2/run.py", "ci", "--base", base, "--head", head, "--event", str(event), "--repo", "o/r"],
            cwd=repo.root,
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, own.returncode, "the pull request's own runner passes it")

        with tempfile.TemporaryDirectory() as runner_temp:
            env = {
                **os.environ,
                "GITHUB_EVENT_NAME": "pull_request",
                "GITHUB_EVENT_PATH": str(event),
                "GITHUB_REPOSITORY": "o/r",
                "GITHUB_WORKSPACE": str(repo.root),
                "HEAD_SHA": head,
                "RUNNER_TEMP": runner_temp,
            }
            env.pop("GITHUB_STEP_SUMMARY", None)
            script = workflow_step_script("Run the arch-v2 checks")
            done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script], cwd=repo.root, env=env, capture_output=True, text=True)
        self.assertEqual(1, done.returncode, done.stdout + done.stderr)
        self.assertNotIn("::notice::", done.stdout)
        self.assertIn("FXC-7 (enforced): 1/1 checks pass", done.stdout)
        self.assertIn("- lane check: src/host/x.zig: creates src/host/", done.stdout)
        self.assertIn(
            f"- ratchet: {ratchet.BASELINE} allows {allowed + 1} tui-to-engine imports, {allowed} on the base commit; it may only go down",
            done.stdout,
        )

    def test_planted_ratchet_edit_with_a_new_wrong_import_fails(self) -> None:
        self.write_ratchet_tree({"src/core/agent/agent_loop.zig": "pub const loop = 1;\n", "scripts/__init__.py": ""}, {})
        base = self.repo.commit()
        self.repo.write("scripts/check_architecture_ratchet.py", ALWAYS_PASSES)
        self.repo.write("src/ui/footer.zig", AGENT_IMPORT)
        self.repo.commit()
        own = subprocess.run(["python3", "-m", "scripts.check_architecture_ratchet"], cwd=self.repo.root, capture_output=True)
        self.assertEqual(0, own.returncode, "the pull request's own ratchet passes it")
        lines, failures = run.ratchet_report(self.repo.root, base, None)
        self.assertEqual(["ratchet: fails"], lines)
        self.assertEqual(1, len(failures))
        self.assertTrue(failures[0].startswith("ratchet: src/ui/footer.zig: 1 imports of src/core/agent/"), failures)
        self.assertIn("\n  src/ui/footer.zig:1 imports src/core/agent/agent_loop.zig", failures[0])

    def test_planted_baseline_that_allows_more_imports_fails(self) -> None:
        self.write_ratchet_tree({"src/core/agent/agent_loop.zig": "pub const loop = 1;\n"}, {})
        base = self.repo.commit()
        self.write_ratchet_tree({"src/ui/footer.zig": AGENT_IMPORT}, {"src/ui/footer.zig": 1})
        self.repo.commit()
        self.assertEqual([], ratchet.check(self.repo.root).problems)
        lines, failures = run.ratchet_report(self.repo.root, base, None)
        self.assertEqual(["ratchet: fails"], lines)
        self.assertEqual([f"ratchet: {ratchet.BASELINE} allows 1 tui-to-engine imports, 0 on the base commit; it may only go down"], failures)

    def test_a_count_moved_to_another_file_or_lowered_passes(self) -> None:
        files = {"src/core/agent/agent_loop.zig": "pub const loop = 1;\n", "src/ui/a.zig": AGENT_IMPORT, "src/ui/b.zig": "pub const b = 1;\n"}
        self.write_ratchet_tree(files, {"src/ui/a.zig": 1})
        base = self.repo.commit()
        self.write_ratchet_tree({"src/ui/a.zig": "pub const a = 1;\n", "src/ui/b.zig": AGENT_IMPORT}, {"src/ui/b.zig": 1})
        self.repo.commit()
        self.assertEqual((["ratchet: passes"], []), run.ratchet_report(self.repo.root, base, None))
        self.write_ratchet_tree({"src/ui/b.zig": "pub const b = 1;\n"}, {})
        self.repo.commit()
        self.assertEqual((["ratchet: passes"], []), run.ratchet_report(self.repo.root, base, None))

    def test_a_base_baseline_that_cannot_be_read_fails(self) -> None:
        self.write_ratchet_tree({}, {})
        self.repo.write(ratchet.BASELINE.as_posix(), "[1]\n")
        base = self.repo.commit()
        self.write_ratchet_tree({}, {})
        self.repo.commit()
        _, failures = run.ratchet_report(self.repo.root, base, None)
        self.assertEqual([f"ratchet: {ratchet.BASELINE} must hold an object with a count of 0 or more for each file"], failures)
        _, failures = run.ratchet_report(self.repo.root, "nope\u202e", None)
        self.assertEqual(1, len(failures))
        self.assertTrue(failures[0].startswith(f"ratchet: cannot read {ratchet.BASELINE} on the base commit: "), failures)
        self.assertNotIn("\u202e", failures[0])

    def test_a_move_pull_request_leaves_the_ratchet_out(self) -> None:
        with mock.patch.object(ratchet, "check") as check:
            self.assertEqual((["ratchet: not run on a move PR, which changes only path lines"], []), run.ratchet_report(self.repo.root, "HEAD", "move"))
        check.assert_not_called()


class WiringTests(unittest.TestCase):
    def test_the_template_has_the_three_lines(self) -> None:
        template = (REPO_ROOT / ".github" / "pull_request_template.md").read_text(encoding="utf-8")
        for line in ("Ticket: FXC-", "Kind:", "Size:"):
            self.assertIn(f"\n{line}", template)

    def test_the_workflow_runs_the_runner_on_every_open_pull_request(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        arch_text = (REPO_ROOT / ".github" / "workflows" / "arch-v2-text.yml").read_text(encoding="utf-8")
        pr_label = (REPO_ROOT / ".github" / "workflows" / "pr-label.yml").read_text(encoding="utf-8")
        job = workflow.split("\n  arch-v2:\n", 1)[1].split("\n  macos-compile:\n", 1)[0]
        self.assertIn("    name: arch-v2\n", job)
        self.assertIn("types: [opened, synchronize, reopened]", workflow)
        self.assertIn("types: [edited]", arch_text)
        self.assertIn('python3 "$runner/ci/arch-v2/run.py" ci', arch_text)
        self.assertIn("types: [labeled, unlabeled]", pr_label)
        self.assertIn("uses: ./.github/workflows/pr.yml", pr_label)
        self.assertIn("if: github.event_name == 'pull_request' && github.event.pull_request.state == 'open'\n", job)
        self.assertIn('python3 "$runner/ci/arch-v2/run.py" ci', job)
        self.assertIn('--tree "$GITHUB_WORKSPACE"', job)
        self.assertNotIn("zig build", job)

    def test_the_workflow_takes_the_runner_from_the_base_commit(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        job = workflow.split("\n  arch-v2:\n", 1)[1].split("\n  macos-compile:\n", 1)[0]
        self.assertIn('git archive --format=tar "$base" ci/arch-v2 scripts | tar -x -C "$runner"', job)
        self.assertNotIn("python3 ci/arch-v2/run.py", job)
        # Only the runner from before --tree runs the pull request's own
        # runner, never this one.
        old = job.split('ci/arch-v2/run.py")" = ')[1].split(" ")[0]
        current = subprocess.run(["git", "hash-object", str(HERE / "run.py")], check=True, capture_output=True, text=True).stdout.strip()
        self.assertRegex(old, r"\A[0-9a-f]{40}\Z")
        self.assertNotEqual(current, old)

    def test_the_workflow_fetches_only_the_merge_commits_history(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        job = workflow.split("\n  arch-v2:\n", 1)[1].split("\n  macos-compile:\n", 1)[0]
        self.assertNotIn("fetch-depth", job)
        self.assertIn('git fetch --quiet --no-tags --unshallow origin "$GITHUB_SHA"', job)

    def test_the_workflow_takes_its_base_from_the_shared_script(self) -> None:
        # The base the pull request recorded lags behind main once main moves
        # (BaseTests); every CI detector takes main from this script.
        workflow = WORKFLOW.read_text(encoding="utf-8")
        job = workflow.split("\n  arch-v2:\n", 1)[1].split("\n  macos-compile:\n", 1)[0]
        self.assertIn('          base="$(scripts/ci-diff-base.sh)"\n', job)
        self.assertIn('--base "$base"', job)
        self.assertNotIn("pull_request.base.sha", job)


if __name__ == "__main__":
    unittest.main()
