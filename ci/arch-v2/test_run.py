"""The arch-v2 runner's own tests. Each rule has a planted fixture that must
fail, next to a fixture that must pass. Run with `run.py --self-test`."""

from __future__ import annotations

import json
import pathlib
import subprocess
import tempfile
import time
import unittest
from unittest import mock

import check_files
import pr_rules
import run
import size_report

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
GOOD_BODY = "Moves one file.\n\nTicket: FXC-1\nKind: move\nSize: 0 bytes, a pure move\n"


class GitRepo:
    """A throwaway git repository for one fixture."""

    def __init__(self, root: pathlib.Path) -> None:
        self.root = root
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
        self.git("commit", "-q", "--allow-empty", "-m", "fixture")
        return self.git("rev-parse", "HEAD").strip()


class RepoTestCase(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = GitRepo(pathlib.Path(folder.name))


def check_file(state: str, *checks: dict) -> str:
    return json.dumps({"ticket": "FXC-7", "state": state, "checks": list(checks)})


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

    def move_base(self) -> str:
        self.repo.write("src/a.zig", "const std = @import(\"std\");\nconst x = 1;\n" + "pub fn f() void {}\n" * 20)
        self.repo.write("src/main.zig", "const a = @import(\"a.zig\");\n")
        return self.repo.commit()

    def test_pure_move_with_path_rewrites_passes(self) -> None:
        base = self.move_base()
        self.repo.move("src/a.zig", "src/host/a.zig")
        self.repo.write("src/main.zig", "const a = @import(\"host/a.zig\");\n")
        changes = self.changes(base)
        self.assertEqual({"R", "M"}, {c.status for c in changes})
        self.assertEqual([], pr_rules.kind_problems("move", changes))

    def test_planted_move_with_an_edited_line_fails(self) -> None:
        base = self.move_base()
        self.repo.move("src/a.zig", "src/host/a.zig")
        moved = self.repo.root / "src/host/a.zig"
        moved.write_text(moved.read_text().replace("const x = 1;", "const x = 2;"))
        self.assertEqual(
            ["src/host/a.zig: a move PR changes only path lines"],
            pr_rules.kind_problems("move", self.changes(base)),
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
                    pr_rules.kind_problems("move", self.changes(base)),
                )

    def test_build_and_ci_path_rewrites_pass_in_a_move(self) -> None:
        self.repo.write("build.zig", 'const root = b.path("src/main.zig");\n')
        self.repo.write("scripts/detect-ci-need.sh", "  src/acp/*|src/core/hosts/) need=1 ;;\n")
        self.repo.write("scripts/baseline.json", '{\n  "src/ui/x.zig": 3\n}\n')
        base = self.repo.commit()
        self.repo.write("scripts/baseline.json", '{\n  "src/frontend/tui/x.zig": 3\n}\n')
        self.repo.write("build.zig", 'const root = b.path("src/host/main.zig");\n')
        self.repo.write("scripts/detect-ci-need.sh", "  src/host/serve/*|src/host/) need=1 ;;\n")
        self.assertEqual([], pr_rules.kind_problems("move", self.changes(base)))

    def test_planted_move_that_reorders_lines_fails(self) -> None:
        text = "const a = 1;\nconst b = 2;\nconst c = 3;\n"
        self.repo.write("src/main.zig", text)
        base = self.repo.commit()
        self.repo.write("src/main.zig", "const b = 2;\nconst a = 1;\nconst c = 3;\n")
        self.assertEqual(
            ["src/main.zig: a move PR changes only path lines"],
            pr_rules.kind_problems("move", self.changes(base)),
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
            pr_rules.kind_problems("move", self.changes(base)),
        )

    def test_a_pure_binary_rename_passes_in_a_move(self) -> None:
        self.repo.write("src/data.bin", "")
        (self.repo.root / "src/data.bin").write_bytes(b"\x00\x01" * 50)
        base = self.repo.commit()
        self.repo.move("src/data.bin", "src/host/data.bin")
        self.assertEqual([], pr_rules.kind_problems("move", self.changes(base)))

    def test_a_long_word_is_scanned_in_linear_time(self) -> None:
        started = time.monotonic()
        pr_rules.without_paths("a" * 40_000)
        self.assertLess(time.monotonic() - started, 1.0)

    def test_an_empty_pull_request_fails(self) -> None:
        base = self.move_base()
        self.assertEqual(["the PR changes no files"], pr_rules.kind_problems("guard", self.changes(base)))

    def test_move_that_adds_a_file_fails(self) -> None:
        base = self.move_base()
        self.repo.write("src/new.zig", "pub fn g() void {}\n")
        self.assertEqual(["src/new.zig: a move PR adds no file"], pr_rules.kind_problems("move", self.changes(base)))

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


class CheckFileTests(RepoTestCase):
    path = "ci/arch-v2/FXC-7.json"

    def report(self, base: str) -> tuple[list[str], list[str]]:
        self.repo.commit()
        return run.check_file_report(self.repo.root, base)

    def base_with(self, text: str) -> str:
        self.repo.write(self.path, text)
        return self.repo.commit()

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


class SizeTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)

    BASE_SHA = "b" * 40
    MERGE_SHA = "m" * 40

    def report(self, base: int, head: int, delta: int) -> pathlib.Path:
        path = self.folder / "report.json"
        body = {
            "target": "x86_64-linux",
            "base": {"size_bytes": base, "source_sha": self.BASE_SHA},
            "head": {"size_bytes": head, "source_sha": self.MERGE_SHA},
            "delta": {"size_bytes": delta},
        }
        path.write_text(json.dumps(body), encoding="utf-8")
        return path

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
        workflow = (REPO_ROOT / ".github" / "workflows" / "binary-size.yml").read_text(encoding="utf-8")
        action = (REPO_ROOT / ".github" / "actions" / "binary-size-report" / "action.yml").read_text(encoding="utf-8")
        self.assertIn("EVIDENCE_NAME: ${{ matrix.os }}-${{ matrix.arch }}-${{ github.event.pull_request.number || github.sha }}", workflow)
        self.assertIn("name: binary-size-evidence-${{ env.EVIDENCE_NAME }}", action)
        self.assertIn("fx-binary-size-evidence/report.json", action)
        self.assertEqual("binary-size-evidence-linux-aarch64-42", size_report.artifact_name("aarch64-linux", 42))


class WiringTests(unittest.TestCase):
    def test_the_template_has_the_three_lines(self) -> None:
        template = (REPO_ROOT / ".github" / "pull_request_template.md").read_text(encoding="utf-8")
        for line in ("Ticket: FXC-", "Kind:", "Size:"):
            self.assertIn(f"\n{line}", template)

    def test_the_workflow_runs_the_runner_on_every_open_pull_request(self) -> None:
        workflow = (REPO_ROOT / ".github" / "workflows" / "arch-v2.yml").read_text(encoding="utf-8")
        self.assertIn("    name: arch-v2\n", workflow)
        self.assertIn("types: [opened, synchronize, reopened, edited, labeled, unlabeled]", workflow)
        self.assertIn("    if: github.event.pull_request.state == 'open'\n", workflow)
        self.assertIn("python3 ci/arch-v2/run.py ci", workflow)
        self.assertNotIn("zig build", workflow)


if __name__ == "__main__":
    unittest.main()
