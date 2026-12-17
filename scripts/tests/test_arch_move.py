"""Tests scripts/arch-move.py: each place it rewrites, each check that stops
a move before the tree changes, and one real move in a clone of this
repository."""

from __future__ import annotations

import contextlib
import fnmatch
import importlib.util
import io
import pathlib
import posixpath
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

from scripts import arch_move_ci, named_modules, zig_text
from scripts.clean_git import clean_git_environment, git_command

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "arch-move.py"
AUTHOR = {
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}
REAL_FILES = ("scripts/detect-ci-need.sh", "scripts/detect-session-compat-need.sh", "scripts/detect-macos-need.sh", "scripts/clean-git.sh")
# Small detectors in the shape of the real ones: first-match case arms in
# two blocks, an arm whose patterns span two lines, and clean-git.sh sourced
# from beside them. The tests use these, not the real files, so a later
# change to the real detectors never fails the FXC-3911 check.
FIXTURE_DETECTORS = {
    "scripts/clean-git.sh": 'clean_git() {\n  local root=$1\n  shift\n  git -C "$root" "$@"\n}\n',
    "scripts/detect-ci-need.sh": """#!/usr/bin/env bash
set -euo pipefail
clean_git_script="${BASH_SOURCE[0]}"
[[ "$clean_git_script" == /* ]] || clean_git_script="$PWD/$clean_git_script"
source "${clean_git_script%/*}/clean-git.sh"
lib=false
acp=false
session=false
while IFS= read -r -d '' path; do
  case "$path" in
    sdk/*)
      lib=true ;;
    # A comment between arms.
    src/acp/*)
      lib=true
      acp=true ;;
    src/core/session/* | \\
      src/core/journal_old.zig)
      session=true ;;
  esac
  case "$path" in
    tests/helpers.ts)
      acp=true ;;
  esac
done < <(clean_git . diff --name-only --no-renames -z "$1" "$2")
printf 'lib=%s\\nacp=%s\\nsession=%s\\n' "$lib" "$acp" "$session" >>"$GITHUB_OUTPUT"
""",
    "scripts/detect-session-compat-need.sh": """#!/usr/bin/env bash
set -euo pipefail
clean_git_script="${BASH_SOURCE[0]}"
[[ "$clean_git_script" == /* ]] || clean_git_script="$PWD/$clean_git_script"
source "${clean_git_script%/*}/clean-git.sh"
needed=false
while IFS= read -r path; do
  case "$path" in
    src/core/session/* | \\
      build.zig)
      needed=true
      ;;
  esac
done < <(clean_git . diff --name-only "$1" "$2")
printf 'needed=%s\\n' "$needed" >>"$GITHUB_OUTPUT"
""",
    # The script reads its case arms only: the real one needs files and
    # tools that a scratch folder does not have.
    "scripts/detect-macos-need.sh": """#!/usr/bin/env bash
set -euo pipefail
zig_paths=()
while IFS= read -r -d '' path; do
  case "$path" in
    src/napi_*.zig | sdk/node.js)
      require_sdk_native "$path" ;;
    *.zig)
      zig_paths+=("$path") ;;
  esac
done < "$tmp"
""",
}
# Where the real move takes its file: a new folder, one level deeper than
# src/, so the file's relative imports change.
PROBE_FOLDER = "src/arch_move_probe/inner/"
# A linear scan of 10,000 bytes takes milliseconds; an exponential one never ends.
LINEAR_SCAN_SECONDS = 30


def load_script(name: str, path: pathlib.Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    # dataclasses looks the module up by name.
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


arch_move = load_script("arch_move", SCRIPT)
# The arch-v2 rules that a move PR must pass; their folder is no package.
pr_rules = load_script("arch_v2_pr_rules", REPO_ROOT / "ci" / "arch-v2" / "pr_rules.py")


def git(repo: pathlib.Path, *args: str) -> str:
    done = subprocess.run(git_command(repo, *args), env=clean_git_environment(**AUTHOR), capture_output=True, text=True)
    if done.returncode != 0:
        raise AssertionError(f"git {' '.join(args)} failed: {done.stderr}")
    return done.stdout


def make_repo(folder: pathlib.Path, files: dict[str, str]) -> pathlib.Path:
    """A committed repository with the fixture detectors and `files`."""
    repo = folder / "repo"
    repo.mkdir()
    texts = FIXTURE_DETECTORS | files
    for path, text in texts.items():
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text(text, encoding="utf-8")
    git(repo, "init", "--quiet")
    git(repo, "add", "-A")
    git(repo, "commit", "--quiet", "-m", "base")
    return repo


def move(repo: pathlib.Path, map_text: str) -> tuple[int, str, str]:
    """Runs the script on `repo` without zig: its exit status, stdout and stderr."""
    map_file = repo.parent / "map.txt"
    map_file.write_text(map_text, encoding="utf-8")
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        status = arch_move.main([str(map_file), "--no-zig", "--repo", str(repo)])
    return status, out.getvalue(), err.getvalue()


def read(repo: pathlib.Path, path: str) -> str:
    return (repo / path).read_text(encoding="utf-8")


def move_rule_problems(repo: pathlib.Path, head: str) -> list[str]:
    """What the arch-v2 rules find wrong with the staged move as a `Kind:
    move` PR on `head`. The commit is made with plumbing: `git commit` can
    start git's maintenance in the background, which writes into the clone
    while the folder is removed."""
    moved = git(repo, "commit-tree", git(repo, "write-tree").strip(), "-p", head, "-m", "move").strip()
    changes = pr_rules.diff_changes(repo, head, moved)
    return pr_rules.kind_problems("move", changes, pr_rules.read_base_tree(repo, head, moved, changes))


def detector_jobs(detector: str, script: str, helper: str, path: str) -> frozenset[str]:
    with tempfile.TemporaryDirectory() as folder:
        return arch_move_ci.DetectorRunner(pathlib.Path(folder)).jobs(detector, script, helper, path)


class ZigPathsTest(unittest.TestCase):
    def test_imports_and_embeds_follow_the_moved_file_and_its_importers(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {
                    "src/a/x.zig": 'const y = @import("../b/y.zig");\nconst z = @import("z.zig");\nconst std = @import("std");\nconst data = @embedFile("data.txt");\n',
                    "src/a/z.zig": "",
                    "src/a/data.txt": "data\n",
                    "src/b/y.zig": "",
                    "src/b/user.zig": 'const x = @import("../a/x.zig");\nconst same = @import("./y.zig");\n',
                    "src/c/wrapped.zig": 'const x = @import(\n    "../a/x.zig",\n);\n',
                    "build.zig": 'const v = @import("src/a/x.zig");\nconst root = b.path("src/a/x.zig");\n',
                },
            )
            status, out, err = move(repo, "src/a/x.zig -> src/d/e/x.zig\n")
            self.assertEqual(status, 0, err)
            self.assertIn("moved 1 file (1 with new paths in it), rewrote 3 other files\n", out)
            self.assertEqual(
                read(repo, "src/d/e/x.zig"),
                'const y = @import("../../b/y.zig");\nconst z = @import("../../a/z.zig");\nconst std = @import("std");\nconst data = @embedFile("../../a/data.txt");\n',
            )
            self.assertEqual(read(repo, "src/b/user.zig"), 'const x = @import("../d/e/x.zig");\nconst same = @import("./y.zig");\n')
            self.assertEqual(read(repo, "src/c/wrapped.zig"), 'const x = @import(\n    "../d/e/x.zig",\n);\n')
            self.assertEqual(read(repo, "build.zig"), 'const v = @import("src/d/e/x.zig");\nconst root = b.path("src/d/e/x.zig");\n')
            self.assertFalse((repo / "src/a/x.zig").exists())
            # The file is too small for git to call it a rename once its imports change.
            self.assertEqual(git(repo, "status", "--short", "--", "src/a/x.zig", "src/d/e/x.zig"), "D  src/a/x.zig\nA  src/d/e/x.zig\n")

    def test_an_import_in_a_comment_or_a_string_stays_and_is_listed(self) -> None:
        # The shape of src/core/session/session_sink.zig: a test whose
        # multiline string holds Zig source that pretends to sit elsewhere.
        sink = (
            "/// for its writer alone (`@import(\"../../acp/rpc.zig\").write`).\n"
            "const url = \"http://example.com\"; const quote = '\"';\n"
            "const rpc = @import(\"../../acp/rpc.zig\");\n"
            "// const old = @import(\"../../acp/rpc.zig\");\n"
            "test \"x\" {\n"
            "    try check(\n"
            "        \\\\const rpc = @import(\"../../acp/rpc.zig\");\n"
            "        \\\\// const rpc = @import(\"../../acp/rpc.zig\");\n"
            "    );\n"
            "}\n"
        )
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/acp/rpc.zig": "", "src/core/session/sink.zig": sink})
            status, out, err = move(repo, "src/acp/ -> src/host/serve/\n")
            self.assertEqual(status, 0, err)
            # Only the import on line 3 is code.
            code = 'const rpc = @import("../../acp/rpc.zig");\n// const old'
            self.assertEqual(read(repo, "src/core/session/sink.zig"), sink.replace(code, code.replace("acp/", "host/serve/")))
            listed = "".join(f"  src/core/session/sink.zig:{line}\n" for line in (1, 4, 7, 8))
            self.assertIn(f"names a moved file in a Zig import outside Zig code; check it by hand:\n{listed}", out)

    def test_a_quote_that_never_closes_is_scanned_in_linear_time(self) -> None:
        # A repeat inside a repeat, as in `"(?:[^"]+|\\.)*"`, tries every way
        # to split the line when no quote closes it (RULES.md R3.1). The scan
        # runs in a child, so a scan that never ends fails at the deadline.
        text = 'const s = "' + "a" * 5000 + "\nconst c = '" + "b" * 5000 + '\nconst x = @import("x.zig");\n'
        child = (
            "import importlib.util, sys\n"
            f"spec = importlib.util.spec_from_file_location('arch_move', {str(SCRIPT)!r})\n"
            "module = importlib.util.module_from_spec(spec)\n"
            "sys.modules['arch_move'] = module\n"
            "spec.loader.exec_module(module)\n"
            "code, other = module.zig_path_builtins(sys.stdin.read())\n"
            "print(len(code), len(other))\n"
        )
        done = subprocess.run([sys.executable, "-c", child], input=text, capture_output=True, text=True, timeout=LINEAR_SCAN_SECONDS, cwd=REPO_ROOT)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "1 0\n")

    def test_a_module_name_or_a_path_to_no_file_stays(self) -> None:
        tracked = {"src/a/x.zig"}
        files = {"src/a/x.zig": "src/b/x.zig"}
        for builtin, arg in (("import", "std"), ("import", "build_options"), ("embedFile", "{}.deflate"), ("import", "../gone.zig")):
            with self.subTest(arg=arg):
                self.assertEqual(arch_move.new_zig_path(builtin, arg, "src/a/x.zig", "src/b/x.zig", files, tracked), arg)


class RootPathsTest(unittest.TestCase):
    def test_paths_from_the_root_are_rewritten_and_other_folders_kept(self) -> None:
        rewriter = arch_move.PathRewriter({"src/a/x.zig": "src/b/x.zig", "src/old": "src/new"})
        cases = {
            'build: b.path("src/a/x.zig")': 'build: b.path("src/b/x.zig")',
            "see src/a/x.zig.": "see src/b/x.zig.",
            "src/a/x.zig.bak src/a/x.zigs": "src/a/x.zig.bak src/a/x.zigs",
            "tests/fixtures/src/a/x.zig": "tests/fixtures/src/a/x.zig",
            "https://github.com/o/r/blob/main/src/a/x.zig": "https://github.com/o/r/blob/main/src/a/x.zig",
            '"$root/src/a/x.zig" ${ROOT}/src/a/x.zig ../../src/a/x.zig $(pwd)/src/a/x.zig': '"$root/src/b/x.zig" ${ROOT}/src/b/x.zig ../../src/b/x.zig $(pwd)/src/b/x.zig',
            "src/old/* | src/old/y.zig | src/old | src/older/z.zig | src/old.zig": "src/new/* | src/new/y.zig | src/new | src/older/z.zig | src/old.zig",
        }
        for text, expected in cases.items():
            with self.subTest(text=text):
                self.assertEqual(rewriter.rewrite(text), expected)

    def test_a_top_folder_name_is_a_path_only_with_its_slash(self) -> None:
        rewriter = arch_move.PathRewriter({"benchmarks": "perf"}, folders=frozenset({"benchmarks"}))
        self.assertEqual(
            rewriter.rewrite("The benchmarks folder holds `benchmarks/check_budgets.py` and benchmarks/*."),
            "The benchmarks folder holds `perf/check_budgets.py` and perf/*.",
        )

    def test_a_top_file_name_is_a_path_without_a_slash(self) -> None:
        rewriter = arch_move.PathRewriter({"RULES.md": "docs/RULES.md"}, folders=frozenset())
        self.assertEqual(rewriter.rewrite("Read `RULES.md` first; see RULES.md."), "Read `docs/RULES.md` first; see docs/RULES.md.")

    def test_a_zig_import_in_other_text_is_listed(self) -> None:
        # A test fixture's Zig source pretends to sit somewhere, so its
        # relative imports cannot be rewritten from where the fixture is.
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {
                    "src/core/regex/regex.zig": "",
                    "scripts/tests/test_x.py": 'SOURCE = \'const regex = @import("../core/regex/regex.zig");\'\nOTHER = \'@import("../core/other.zig")\'\n',
                },
            )
            status, out, err = move(repo, "src/core/regex/ -> src/core/pattern/\n")
            self.assertEqual(status, 0, err)
            self.assertIn("names a moved file in a Zig import outside Zig code; check it by hand:\n  scripts/tests/test_x.py:1\n", out)
            self.assertNotIn("test_x.py:2", out)

    def test_baselines_checks_and_docs_are_rewritten_and_frozen_files_listed(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {
                    "src/a/x.zig": "",
                    "scripts/test_sleep_baseline.json": '{\n  "src/a/x.zig": 2,\n  "src/z.zig": 1\n}\n',
                    "scripts/check-x-boundary.sh": "front_door=src/a/x.zig\n",
                    "docs/notes.md": "The parser is in `src/a/x.zig`.\n",
                    "ci/arch-v2/pr_rules.py": 'FROZEN_PATHS = ("tests/e2e/*.test.ts", "tests/tla/*.tla")\n',
                    "tests/e2e/x.test.ts": 'const source = "src/a/x.zig";\n',
                    "tests/tla/x/X.tla": "\\* src/a/x.zig\n",
                    "CHANGELOG.md": "- Fixed src/a/x.zig\n",
                    "sdk/tests/symbols.mjs": 'const left_out = ["a.x.parse"];\n',
                },
            )
            status, out, err = move(repo, "src/a/x.zig -> src/b/x.zig\n")
            self.assertEqual(status, 0, err)
            self.assertEqual(read(repo, "scripts/test_sleep_baseline.json"), '{\n  "src/b/x.zig": 2,\n  "src/z.zig": 1\n}\n')
            self.assertEqual(read(repo, "scripts/check-x-boundary.sh"), "front_door=src/b/x.zig\n")
            self.assertEqual(read(repo, "docs/notes.md"), "The parser is in `src/b/x.zig`.\n")
            self.assertEqual(read(repo, "tests/e2e/x.test.ts"), 'const source = "src/a/x.zig";\n')
            self.assertEqual(read(repo, "tests/tla/x/X.tla"), "\\* src/a/x.zig\n")
            self.assertEqual(read(repo, "CHANGELOG.md"), "- Fixed src/a/x.zig\n")
            for where in ("CHANGELOG.md:1", "tests/e2e/x.test.ts:1", "tests/tla/x/X.tla:1"):
                self.assertIn(f"  {where}\n", out)
            self.assertIn("check it by hand:\n  sdk/tests/symbols.mjs:1", out)

    def test_these_tests_keep_their_fixtures_through_any_move(self) -> None:
        # Their fixture paths, such as src/acp/, stand only for themselves:
        # a later real move that rewrote them would fail the enforced check,
        # and a move PR cannot fix a test (RULES 1.5, 1a.3).
        own = "scripts/tests/test_arch_move.py"
        text = 'FIXTURE = "src/acp/x.zig"\nGROUP = "core/app"\n'
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/acp/x.zig": "", own: text})
            status, out, err = move(repo, "src/acp/ -> src/protocol/acp/\n")
            self.assertEqual(status, 0, err)
            self.assertEqual(read(repo, own), text)
            self.assertIn(f"  {own}:1\n", out)

    def test_unit_test_weights_follow_a_group_that_moves_whole(self) -> None:
        tracked = {"src/acp/x.zig", "src/acp/x/inner.zig", "src/core/app/a.zig", "src/core/app/b.zig"}
        text = '{\n  "run_seconds": {\n    "acp/x": 3.0,\n    "core/app": 9.0\n  }\n}\n'
        moved = arch_move.rewrite_weights(text, {"src/acp/x.zig": "src/protocol/x.zig", "src/acp/x/inner.zig": "src/protocol/x/inner.zig"}, tracked)
        self.assertEqual(moved, text.replace('"acp/x"', '"protocol/x"'))
        # A group that keeps a file keeps its name.
        self.assertEqual(arch_move.rewrite_weights(text, {"src/core/app/a.zig": "src/host/a.zig"}, tracked), text)
        with self.assertRaisesRegex(arch_move.MoveError, "core/app, whose files move to host/a, ui/b"):
            arch_move.rewrite_weights(text, {"src/core/app/a.zig": "src/host/a.zig", "src/core/app/b.zig": "src/ui/b.zig"}, tracked)

    def test_two_groups_that_move_into_one_new_group_are_refused(self) -> None:
        # Two keys of one name in the JSON would drop one group's seconds.
        tested = {"src/acp/x.zig", "src/builtins/mcp.zig"}
        text = '{\n  "run_seconds": {\n    "acp/x": 8.4,\n    "builtins/mcp": 12.2\n  }\n}\n'
        files = {"src/acp/x.zig": "src/shared/merged/x.zig", "src/builtins/mcp.zig": "src/shared/merged/mcp.zig"}
        with self.assertRaisesRegex(arch_move.MoveError, "acp/x and builtins/mcp, whose files all move to shared/merged"):
            arch_move.rewrite_weights(text, files, tested)

    def test_a_group_follows_its_unit_test_files_only(self) -> None:
        # A group's seconds are its unit tests' (scripts/unit_test_shards.py):
        # a file with no named test, or one fx's test binary does not build
        # (OUTSIDE_FX_TESTS), stays behind without keeping the group's name.
        weights = '{\n  "run_seconds": {\n    "core/flight_recorder": 5.0\n  }\n}\n'
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {
                    "src/core/flight_recorder/a.zig": 'test "a" {}\n',
                    "src/core/flight_recorder/b.zig": "test b {}\n",
                    "src/core/flight_recorder/lab.zig": 'test "lab" {}\n',
                    "src/core/flight_recorder/test_support.zig": "pub const x = 1;\n",
                    "scripts/unit_test_weights.json": weights,
                },
            )
            head = git(repo, "rev-parse", "HEAD").strip()
            status, _, err = move(repo, "src/core/flight_recorder/a.zig -> src/core/rec_new/a.zig\nsrc/core/flight_recorder/b.zig -> src/core/rec_new/b.zig\n")
            self.assertEqual(status, 0, err)
            self.assertEqual(read(repo, "scripts/unit_test_weights.json"), weights.replace("core/flight_recorder", "core/rec_new"))
            # The arch-v2 rules take the renamed group as a `Kind: move` PR.
            self.assertEqual(move_rule_problems(repo, head), [])

    def test_a_weights_file_that_is_not_json_is_refused_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a/x.zig": 'test "x" {}\n', "scripts/unit_test_weights.json": '{"run_seconds": {'})
            status, _, err = move(repo, "src/a/x.zig -> src/b/x.zig\n")
            self.assertEqual(status, 1)
            self.assertIn("scripts/unit_test_weights.json is not JSON", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")


class DetectorTest(unittest.TestCase):
    def test_a_file_that_leaves_a_glob_folder_gets_its_own_pattern_in_the_arm(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/acp/x.zig": ""})
            status, out, err = move(repo, "src/acp/x.zig -> src/protocol/x.zig\n")
            self.assertEqual(status, 0, err)
            self.assertIn("    src/acp/* | src/protocol/x.zig)\n", read(repo, "scripts/detect-ci-need.sh"))
            self.assertIn("; 1 case arm got a new path", out)
            new = read(repo, "scripts/detect-ci-need.sh")
            jobs = detector_jobs("scripts/detect-ci-need.sh", new, read(repo, "scripts/clean-git.sh"), "src/protocol/x.zig")
            self.assertEqual(jobs, {"lib", "acp"})

    def test_a_multi_line_arm_and_two_detectors_keep_their_jobs(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/core/session/s.zig": ""})
            status, out, err = move(repo, "src/core/session/s.zig -> src/core/journal/s.zig\n")
            self.assertEqual(status, 0, err)
            self.assertIn("; 2 case arms got a new path", out)
            helper = read(repo, "scripts/clean-git.sh")
            compat = read(repo, "scripts/detect-session-compat-need.sh")
            self.assertIn("      build.zig | src/core/journal/s.zig)\n", compat)
            self.assertEqual(detector_jobs("scripts/detect-session-compat-need.sh", compat, helper, "src/core/journal/s.zig"), {"needed"})
            need = read(repo, "scripts/detect-ci-need.sh")
            self.assertIn("      src/core/journal_old.zig | src/core/journal/s.zig)\n", need)
            self.assertEqual(detector_jobs("scripts/detect-ci-need.sh", need, helper, "src/core/journal/s.zig"), {"session"})

    def test_a_folder_move_rewrites_the_glob_and_adds_no_pattern(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {"src/acp/a.zig": 'const b = @import("b.zig");\n', "src/acp/b.zig": "", "src/main.zig": 'const a = @import("acp/a.zig");\n'},
            )
            status, out, err = move(repo, "src/acp/ -> src/host/serve/\n")
            self.assertEqual(status, 0, err)
            self.assertIn("moved 2 files", out)
            self.assertIn("; 0 case arms got a new path", out)
            self.assertIn("    src/host/serve/*)\n", read(repo, "scripts/detect-ci-need.sh"))
            self.assertEqual(read(repo, "src/host/serve/a.zig"), 'const b = @import("b.zig");\n')
            self.assertEqual(read(repo, "src/main.zig"), 'const a = @import("host/serve/a.zig");\n')
            self.assertFalse((repo / "src/acp").exists())

    def test_a_move_that_no_arm_can_fix_stops_before_the_tree_changes(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/acp/x.zig": ""})
            # The sdk/* arm comes first and starts libfx only.
            status, _, err = move(repo, "src/acp/x.zig -> sdk/x.zig\n")
            self.assertEqual(status, 1)
            self.assertIn("starts ['acp', 'lib'] for src/acp/x.zig but ['lib'] for sdk/x.zig", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")
            self.assertTrue((repo / "src/acp/x.zig").exists())

    def test_the_macos_detector_takes_the_new_path_in_the_same_arm(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/napi_core_main.zig": ""})
            status, out, err = move(repo, "src/napi_core_main.zig -> src/sdk/napi_core_main.zig\n")
            self.assertEqual(status, 0, err)
            self.assertIn("    src/napi_*.zig | sdk/node.js | src/sdk/napi_core_main.zig)\n", read(repo, "scripts/detect-macos-need.sh"))
            self.assertIn("; 1 case arm got a new path", out)

    def test_a_move_into_an_earlier_macos_arm_stops_before_the_tree_changes(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/x.zig": ""})
            status, _, err = move(repo, "src/x.zig -> src/napi_x.zig\n")
            self.assertEqual(status, 1)
            self.assertIn("scripts/detect-macos-need.sh takes src/x.zig in", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_case_arms_reads_each_block(self) -> None:
        arms = arch_move_ci.case_arms(FIXTURE_DETECTORS["scripts/detect-ci-need.sh"])
        self.assertEqual(
            [(arm.block, arm.patterns) for arm in arms],
            [(0, ("sdk/*",)), (0, ("src/acp/*",)), (0, ("src/core/session/*", "src/core/journal_old.zig")), (1, ("tests/helpers.ts",))],
        )
        compat = arch_move_ci.case_arms(FIXTURE_DETECTORS["scripts/detect-session-compat-need.sh"])
        self.assertEqual([arm.patterns for arm in compat], [("src/core/session/*", "build.zig")])

    def test_the_real_detectors_stay_readable(self) -> None:
        # Only that the script can read them: their arms change with CI.
        for detector in (*arch_move_ci.DETECTORS, *arch_move_ci.ARM_DETECTORS):
            with self.subTest(detector=detector):
                self.assertTrue(arch_move_ci.case_arms(read(REPO_ROOT, detector)))


class WorkflowFilterTest(unittest.TestCase):
    def test_github_globs(self) -> None:
        cases = [
            (("src/**",), "src/a/b.zig", True),
            (("src/*",), "src/a/b.zig", False),
            (("**/b.zig",), "b.zig", True),
            (("src/**", "!src/a/**"), "src/a/b.zig", False),
            (("'src/a.zig'",), "src/a.zig", False),
        ]
        for patterns, path, expected in cases:
            with self.subTest(patterns=patterns, path=path):
                self.assertEqual(arch_move_ci.filter_matches(patterns, path), expected)

    def test_a_filter_that_would_miss_the_moved_file_stops_the_move(self) -> None:
        workflow = "on:\n  pull_request:\n    paths:\n      - 'src/a/**'\n      - src/c.zig # the root\n  push:\n    paths: [src/c.zig]\n"
        self.assertEqual(
            arch_move_ci.workflow_filters(workflow),
            [(2, "paths", ("src/a/**", "src/c.zig")), (6, "paths", ("src/c.zig",))],
        )
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a/x.zig": "", "src/c.zig": "", ".github/workflows/w.yml": workflow})
            status, _, err = move(repo, "src/a/x.zig -> src/b/x.zig\n")
            self.assertEqual(status, 1)
            self.assertIn(".github/workflows/w.yml line 3: its paths filter takes src/a/x.zig but not src/b/x.zig", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")
            # A filter that names the file is rewritten with it.
            status, _, err = move(repo, "src/c.zig -> src/d.zig\n")
            self.assertEqual(status, 0, err)
            self.assertEqual(read(repo, ".github/workflows/w.yml"), workflow.replace("src/c.zig", "src/d.zig"))

    def test_a_list_at_its_keys_indent_and_a_list_with_a_comment_are_read(self) -> None:
        # YAML lets a block list start at its key's own indent.
        workflow = "on:\n  pull_request:\n    paths:\n    - 'src/a/**'\n    - src/c.zig\n    branches: [main]\n  push:\n    paths: [src/c.zig, 'src/a/**'] # the root\n"
        self.assertEqual(
            arch_move_ci.workflow_filters(workflow),
            [(2, "paths", ("src/a/**", "src/c.zig")), (7, "paths", ("src/c.zig", "src/a/**"))],
        )
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a/x.zig": "", ".github/workflows/w.yml": workflow})
            status, _, err = move(repo, "src/a/x.zig -> src/b/x.zig\n")
            self.assertEqual(status, 1)
            self.assertIn(".github/workflows/w.yml line 3: its paths filter takes src/a/x.zig but not src/b/x.zig", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")

    def assert_the_move_stops_at_line_3(self, workflow: str) -> None:
        with self.subTest(workflow=workflow), tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": "", ".github/workflows/w.yml": workflow})
            status, _, err = move(repo, "src/a.zig -> src/b.zig\n")
            self.assertEqual(status, 1)
            self.assertIn(".github/workflows/w.yml line 3: cannot read this paths filter", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_a_filter_it_cannot_read_stops_the_move(self) -> None:
        for workflow in ("on:\n  push:\n    paths: [\n      src/a.zig ]\n", "on:\n  push:\n    paths: src/a.zig\n"):
            self.assert_the_move_stops_at_line_3(workflow)

    def test_a_filter_whose_value_starts_on_a_later_line_it_cannot_read_stops_the_move(self) -> None:
        # Each is YAML that GitHub reads as a filter on src/a.zig, or as no
        # filter, so a filter read as empty or cut short would let the move
        # through while GitHub's filter misses the new path.
        for value in (
            "      [src/a.zig]\n",
            "      src/a.zig\n",
            "      -\n        src/a.zig\n",
            "    -\n      src/a.zig\n",
            "      - src/c.zig\n      -\n        src/a.zig\n",
            "      - # the root\n        src/a.zig\n",
            "      - src/c.zig\n        src/a.zig\n",
            "      - src/c.zig\n    - src/a.zig\n",
            "  pull_request:\n",
            "",
        ):
            self.assert_the_move_stops_at_line_3("on:\n  push:\n    paths:\n" + value)


class MapTest(unittest.TestCase):
    def test_bad_maps_are_refused(self) -> None:
        for text, message in (
            ("", "lists no moves"),
            ("src/a.zig src/b.zig\n", "line 1: write `old -> new`"),
            ("/src/a.zig -> src/b.zig\n", "must be a plain path"),
            ("src/../a.zig -> src/b.zig\n", "must be a plain path"),
            ("src/a/ -> src/b\n", "a folder ends with / on both sides"),
            ("src/a.zig -> src/a.zig\n", "moves to itself"),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(arch_move.MoveError, message):
                arch_move.parse_map(text)
        self.assertEqual(arch_move.parse_map("# moves\n\n src/a.zig  ->  src/b.zig \n"), [("src/a.zig", "src/b.zig")])

    def test_a_path_that_shell_or_glob_syntax_could_read_is_refused(self) -> None:
        # The new path goes into the detectors' case arms, which bash runs
        # while the script plans the move, and into zig's command line.
        for path in ("src/$(touch${IFS}pwned).zig", "src/`id`.zig", "src/a;b.zig", "src/a|b.zig", "src/a)b.zig", "src/*.zig", "src/a?.zig", "src/[ab].zig", "src/-x.zig", "src/a'b.zig", 'src/a"b.zig', "src/a\\b.zig", "src/a&b.zig"):
            with self.subTest(path=path):
                with self.assertRaisesRegex(arch_move.MoveError, "letters, digits"):
                    arch_move.parse_map(f"src/a.zig -> {path}\n")
                with self.assertRaisesRegex(arch_move.MoveError, "letters, digits"):
                    arch_move.parse_map(f"{path} -> src/a.zig\n")

    def test_a_refused_path_runs_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/acp/x.zig": ""})
            marker = pathlib.Path(folder) / "pwned"
            status, _, err = move(repo, f"src/acp/x.zig -> src/$(touch${{IFS}}{marker}).zig\n")
            self.assertEqual(status, 1)
            self.assertIn("letters, digits", err)
            self.assertFalse(marker.exists())
            self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_moves_that_cannot_happen_are_refused(self) -> None:
        tracked = {"src/a/x.zig", "src/a/y.zig", "src/b.zig"}
        for pairs, message in (
            ([("src/gone.zig", "src/c.zig")], "src/gone.zig is not a tracked file"),
            ([("src/c/", "src/d/")], "src/c/ holds no tracked file"),
            ([("src/a/", "src/c/"), ("src/a/x.zig", "src/d.zig")], "src/a/x.zig moves twice"),
            ([("src/a/x.zig", "src/c.zig"), ("src/a/y.zig", "src/c.zig")], "two files move to src/c.zig"),
            ([("src/a/x.zig", "src/b.zig")], "src/b.zig is a tracked file already"),
        ):
            with self.subTest(pairs=pairs), self.assertRaisesRegex(arch_move.MoveError, message):
                arch_move.expand(pairs, tracked)
        # A folder's own file names go into the case arms too.
        for name in ("src/w/$(id).zig", "src/w/a b.zig", "src/w/-x.zig"):
            with self.subTest(name=name), self.assertRaisesRegex(arch_move.MoveError, "may hold only letters"):
                arch_move.expand([("src/w/", "src/v/")], {name})

    def test_the_detectors_and_their_helper_stay_where_they_are(self) -> None:
        # Each detector sources clean-git.sh from its own folder, and the
        # move check runs them from a scratch folder, so it cannot see a
        # move of either break them.
        tracked = set(REAL_FILES) | {"scripts/other.py"}
        for pairs in ([("scripts/clean-git.sh", "scripts/ci/clean-git.sh")], [("scripts/detect-ci-need.sh", "ci/detect-ci-need.sh")], [("scripts/detect-macos-need.sh", "ci/detect-macos-need.sh")], [("scripts/", "tools/")]):
            with self.subTest(pairs=pairs), self.assertRaisesRegex(arch_move.MoveError, "move it by hand"):
                arch_move.expand(pairs, tracked)

    def test_a_target_inside_a_file_stops_the_move_before_the_tree_changes(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": "", "src/b.zig": "", "src/c.zig": ""})
            for map_text, folder_file in (
                ("src/a.zig -> lib/a.zig\nsrc/b.zig -> src/b.zig/x.zig\n", "src/b.zig"),
                ("src/a.zig -> src/c.zig/a.zig\n", "src/c.zig"),
                ("src/a.zig -> lib/a.zig\nsrc/b.zig -> lib/a.zig/b.zig\n", "lib/a.zig"),
            ):
                with self.subTest(map_text=map_text):
                    status, _, err = move(repo, map_text)
                    self.assertEqual(status, 1)
                    self.assertIn(f"its folder {folder_file} is a file", err)
                    self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_an_untracked_symlink_in_the_way_stops_the_move_before_the_tree_changes(self) -> None:
        # A broken symlink does not exist to Path.exists(), but git mv still
        # refuses to write over it, which would leave the first move done.
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": "", "src/b.zig": ""})
            (repo / "src/d.zig").symlink_to("missing.zig")
            (repo / "lib").symlink_to("missing")
            (repo / "out").symlink_to("src")
            for map_text, message in (
                ("src/a.zig -> src/c.zig\nsrc/b.zig -> src/d.zig\n", "src/d.zig exists already"),
                ("src/a.zig -> src/c.zig\nsrc/b.zig -> lib/b.zig\n", "lib/b.zig: its folder lib is a symlink"),
                ("src/a.zig -> src/c.zig\nsrc/b.zig -> out/b.zig\n", "out/b.zig: its folder out is a symlink"),
            ):
                with self.subTest(map_text=map_text):
                    status, _, err = move(repo, map_text)
                    self.assertEqual(status, 1)
                    self.assertIn(message, err)
                    self.assertEqual(git(repo, "status", "--porcelain", "--untracked-files=no"), "")
                    self.assertTrue((repo / "src/a.zig").exists())

    def test_input_that_cannot_be_read_fails_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": ""})
            map_file = pathlib.Path(folder) / "map.txt"
            map_file.write_bytes(b"\xff\xfe -> src/c.zig\n")
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                status = arch_move.main([str(map_file), "--no-zig", "--repo", str(repo)])
            self.assertEqual(status, 1)
            self.assertIn(f"arch-move: {map_file} is not UTF-8", err.getvalue())
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": "", "ci/arch-v2/pr_rules.py": "FROZEN_PATHS = (\n"})
            status, _, err = move(repo, "src/a.zig -> src/b.zig\n")
            self.assertEqual(status, 1)
            self.assertIn("ci/arch-v2/pr_rules.py cannot be read: ", err)
            self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_a_zig_that_is_not_there_stops_the_move_before_the_tree_changes(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": ""})
            (repo.parent / "map.txt").write_text("src/a.zig -> src/b.zig\n", encoding="utf-8")
            missing = str(pathlib.Path(folder) / "no-zig")
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                status = arch_move.main([str(repo.parent / "map.txt"), "--zig", missing, "--repo", str(repo)])
            self.assertEqual(status, 1)
            self.assertIn(f"cannot run {missing}", err.getvalue())
            self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_a_relative_zig_is_the_one_named_from_where_the_script_starts(self) -> None:
        # The script runs zig in the repository, so `./zig` from elsewhere
        # would name no file there, or another one, after the tree changed.
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": ""})
            tools = pathlib.Path(folder) / "tools"
            tools.mkdir()
            log = pathlib.Path(folder) / "zig.log"
            (tools / "my-zig").write_text(f'#!/bin/sh\nprintf "%s|%s\\n" "$(pwd -P)" "$*" >> "{log}"\n', encoding="utf-8")
            (tools / "my-zig").chmod(0o755)
            (repo.parent / "map.txt").write_text("src/a.zig -> src/b.zig\n", encoding="utf-8")
            err = io.StringIO()
            with contextlib.chdir(tools), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
                status = arch_move.main([str(repo.parent / "map.txt"), "--zig", "./my-zig", "--repo", str(repo)])
            self.assertEqual(status, 0, err.getvalue())
            self.assertEqual(log.read_text(encoding="utf-8").splitlines(), [f"{repo.resolve()}|build"])

    def test_zig_formats_the_changed_zig_files_and_builds(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {"src/a/x.zig": 'const y = @import("../y.zig");\n', "src/y.zig": "", "src/user.zig": 'const x = @import("a/x.zig");\n', "src/z.zig": ""},
            )
            log = pathlib.Path(folder) / "zig.log"
            fake = pathlib.Path(folder) / "zig"
            fake.write_text(f'#!/bin/sh\nprintf "%s|%s\\n" "$(pwd -P)" "$*" >> "{log}"\n', encoding="utf-8")
            fake.chmod(0o755)
            (repo.parent / "map.txt").write_text("src/a/x.zig -> src/b/c/x.zig\n", encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()):
                status = arch_move.main([str(repo.parent / "map.txt"), "--zig", str(fake), "--repo", str(repo)])
            self.assertEqual(status, 0)
            real = repo.resolve()
            self.assertEqual(log.read_text(encoding="utf-8").splitlines(), [f"{real}|fmt src/b/c/x.zig src/user.zig", f"{real}|build"])

    def test_the_report_makes_names_from_the_tree_terminal_safe(self) -> None:
        # A tracked file's name is outside text (RULES.md R4.6).
        plan = arch_move.Plan(files={}, texts={}, kept=["docs/evil\x1b[31mred.md:1"], symbols=["a\udcff.md:2"], imports=["b\u202e.md:3"], arms_added=0)
        shown = arch_move.report(plan)
        self.assertIn("  docs/evil\\x1b[31mred.md:1\n", shown)
        self.assertIn("  a\\xff.md:2", shown)
        self.assertIn("  b\\u202e.md:3\n", shown)
        self.assertNotIn("\x1b", shown)
        shown.encode("utf-8")

    def test_a_second_run_in_the_same_tree_waits_for_none(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": ""})
            with arch_move.move_lock(repo):
                status, _, err = move(repo, "src/a.zig -> src/b.zig\n")
            self.assertEqual(status, 1)
            self.assertIn("another arch-move run holds", err)
            self.assertTrue((repo / "src/a.zig").exists())
            # The lock goes with the run that held it.
            status, _, err = move(repo, "src/a.zig -> src/b.zig\n")
            self.assertEqual(status, 0, err)

    def test_a_tree_with_changes_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": ""})
            (repo / "src/a.zig").write_text("changed\n", encoding="utf-8")
            status, _, err = move(repo, "src/a.zig -> src/b.zig\n")
            self.assertEqual(status, 1)
            self.assertIn("the tree has changes", err)


def padded(n: int, *lines: str) -> str:
    """Zig source unlike any other fixture's, and long enough that git still
    takes it for a rename once its imports change."""
    return "".join(f"{line}\n" for line in lines) + "".join(f"const pad_{n}_{i} = {i};\n" for i in range(20))


class MoveRuleTakesRealMovesTest(unittest.TestCase):
    """The arch-v2 move rule (ci/arch-v2/pr_rules.py) takes exactly what this
    script writes (FXC-5016): for a folder named in the map, for each file of
    that folder named instead, and for files whose unit test group follows
    them or stays."""

    FILES = {
        "src/acp/server.zig": padded(0, 'const rpc = @import("rpc.zig");', 'const s = @import("../core/session/s.zig");', 'test "server" {}'),
        "src/acp/rpc.zig": padded(1, 'const std = @import("std");', 'test "rpc" {}'),
        "src/core/session/s.zig": padded(2, 'const server = @import("../../acp/server.zig");', 'test "s" {}'),
        "src/core/session/t.zig": padded(3, 'test "t" {}'),
        "src/main.zig": padded(4, 'const acp = @import("acp/server.zig");', 'const s = @import("core/session/s.zig");'),
        "build.zig": 'const root = b.path("src/main.zig");\nconst acp = b.path("src/acp/server.zig");\n',
        "docs/notes.md": "The server is in `src/acp/`, see `src/acp/server.zig` and `src/core/session/s.zig`.\n",
        "scripts/unit_test_weights.json": '{\n  "run_seconds": {\n    "acp/server": 2.0,\n    "core/session": 3.0\n  }\n}\n',
    }

    def move_and_judge(self, map_text: str, extra: dict[str, str] | None = None) -> tuple[set[str], list[str]]:
        """The files the move changed or renamed, and the rule's problems.
        `extra` adds or replaces fixture files."""
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), self.FILES | (extra or {}))
            head = git(repo, "rev-parse", "HEAD").strip()
            status, _, err = move(repo, map_text)
            self.assertEqual(status, 0, err)
            changed = set(git(repo, "diff", "--cached", "--name-only", "--no-renames").split())
            self.written = {path: read(repo, path) for path in changed if (repo / path).is_file()}
            return changed, move_rule_problems(repo, head)

    def test_an_arm_line_with_trailing_spaces_passes(self) -> None:
        # The script adds the new paths before the arm's `)` and keeps the
        # spaces after it (FXC-5147).
        for after in ("  ", "\t"):
            with self.subTest(after=after):
                detector = FIXTURE_DETECTORS["scripts/detect-ci-need.sh"].replace("    src/acp/*)\n", f"    src/acp/*){after}\n")
                changed, problems = self.move_and_judge(
                    "src/acp/server.zig -> src/protocol/acp/server.zig\nsrc/acp/rpc.zig -> src/protocol/acp/rpc.zig\n",
                    {"scripts/detect-ci-need.sh": detector},
                )
                self.assertEqual(problems, [])
                self.assertIn("scripts/detect-ci-need.sh", changed)
                arm = next(line for line in self.written["scripts/detect-ci-need.sh"].split("\n") if line.startswith("    src/acp/* | "))
                self.assertTrue(arm.endswith(f"){after}"), arm)

    def test_a_folder_named_in_the_map_passes(self) -> None:
        changed, problems = self.move_and_judge("src/acp/ -> src/protocol/acp/\n")
        self.assertEqual(problems, [])
        self.assertLessEqual({"docs/notes.md", "build.zig", "src/main.zig", "scripts/unit_test_weights.json"}, changed)

    def test_each_file_of_a_folder_named_in_the_map_passes(self) -> None:
        changed, problems = self.move_and_judge("src/acp/server.zig -> src/protocol/acp/server.zig\nsrc/acp/rpc.zig -> src/protocol/acp/rpc.zig\n")
        self.assertEqual(problems, [])
        self.assertLessEqual({"docs/notes.md", "scripts/detect-ci-need.sh", "scripts/unit_test_weights.json"}, changed)

    def test_a_file_whose_group_keeps_a_tested_file_passes(self) -> None:
        changed, problems = self.move_and_judge("src/core/session/s.zig -> src/journal/s.zig\n")
        self.assertEqual(problems, [])
        self.assertIn("scripts/detect-ci-need.sh", changed)
        self.assertNotIn("scripts/unit_test_weights.json", changed)

    def test_files_whose_group_follows_them_pass(self) -> None:
        changed, problems = self.move_and_judge("src/core/session/s.zig -> src/core/journal/s.zig\nsrc/core/session/t.zig -> src/core/journal/t.zig\n")
        self.assertEqual(problems, [])
        self.assertIn("scripts/unit_test_weights.json", changed)


MODULE_DOOR = '//! The front door.\n\npub const schema = @embedFile("spec/schema.json");\n\ntest {\n    _ = @import("spec/schemas.zig");\n}\n'


class NamedModuleMoveTest(unittest.TestCase):
    """A file moved into a folder that build.zig makes a module of its own
    (scripts/named_modules.py) is reached from outside by the module's name
    (FXC-5181): its importers write `@import("protocol").<name>`, the front
    door exports it and runs its tests, and src/unit_test_files.zig drops it.
    The arch-v2 move rule takes exactly those lines."""

    FILES = {
        "src/protocol/protocol.zig": MODULE_DOOR,
        "src/protocol/spec/schemas.zig": padded(10, 'const std = @import("std");', 'test "schemas" {}'),
        "src/protocol/spec/schema.json": "{}\n",
        "src/acp/codec.zig": padded(11, 'const std = @import("std");', 'test "codec" {}'),
        "src/acp/lone.zig": padded(12, 'const std = @import("std");', 'test "lone" {}'),
        "src/acp/transport.zig": padded(13, 'const protocol = @import("protocol");', 'const codec = @import("codec.zig");', 'test "transport" {}'),
        "src/main.zig": padded(14, 'const transport = @import("acp/transport.zig");'),
        "src/unit_test_files.zig": (
            "//! Written by `python3 -m scripts.unit_test_shards imports`; do not edit.\n\ntest {\n"
            '    _ = @import("acp/codec.zig");\n    _ = @import("acp/lone.zig");\n    _ = @import("acp/transport.zig");\n}\n'
        ),
    }

    def move_and_judge(self, map_text: str, extra: dict[str, str | None] | None = None) -> list[str]:
        """Moves with the fixture, `extra` adding, replacing or (None)
        leaving out files; keeps what the move wrote in self.written and
        returns the move rule's problems."""
        files = {path: text for path, text in (self.FILES | (extra or {})).items() if text is not None}
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), files)
            head = git(repo, "rev-parse", "HEAD").strip()
            status, _, err = move(repo, map_text)
            self.assertEqual(status, 0, err)
            changed = git(repo, "diff", "--cached", "--name-only", "--no-renames").split()
            self.written = {path: read(repo, path) for path in changed if (repo / path).is_file()}
            return move_rule_problems(repo, head)

    def test_a_file_moved_into_a_named_module_is_imported_by_its_name_from_outside(self) -> None:
        problems = self.move_and_judge("src/acp/codec.zig -> src/protocol/codec.zig\n")
        self.assertEqual(problems, [])
        self.assertEqual(self.written["src/protocol/codec.zig"], self.FILES["src/acp/codec.zig"])
        self.assertEqual(
            self.written["src/acp/transport.zig"],
            self.FILES["src/acp/transport.zig"].replace('@import("codec.zig");', '@import("protocol").codec;'),
        )
        self.assertEqual(
            self.written["src/protocol/protocol.zig"],
            '//! The front door.\n\npub const schema = @embedFile("spec/schema.json");\npub const codec = @import("codec.zig");\n\n'
            'test {\n    _ = @import("spec/schemas.zig");\n    _ = @import("codec.zig");\n}\n',
        )
        self.assertEqual(self.written["src/unit_test_files.zig"], self.FILES["src/unit_test_files.zig"].replace('    _ = @import("acp/codec.zig");\n', ""))
        self.assertNotIn("src/main.zig", self.written)

    def test_files_moved_in_together_import_each_other_by_path(self) -> None:
        problems = self.move_and_judge(
            "src/acp/codec.zig -> src/protocol/codec.zig\nsrc/acp/lone.zig -> src/protocol/lone.zig\n",
            {"src/acp/codec.zig": padded(11, 'const lone = @import("lone.zig");', 'test "codec" {}')},
        )
        self.assertEqual(problems, [])
        self.assertIn('const lone = @import("lone.zig");\n', self.written["src/protocol/codec.zig"])
        door = self.written["src/protocol/protocol.zig"]
        self.assertIn('pub const codec = @import("codec.zig");\npub const lone = @import("lone.zig");\n\ntest {\n', door)
        self.assertTrue(door.endswith('    _ = @import("codec.zig");\n    _ = @import("lone.zig");\n}\n'), door)

    def test_a_door_that_has_the_lines_already_gets_none_again(self) -> None:
        door = '//! The front door.\n\npub const codec = @import("codec.zig");\n\ntest {\n    _ = @import("codec.zig");\n}\n'
        problems = self.move_and_judge("src/acp/codec.zig -> src/protocol/codec.zig\n", {"src/protocol/protocol.zig": door})
        self.assertEqual(problems, [])
        self.assertNotIn("src/protocol/protocol.zig", self.written)
        self.assertIn('@import("protocol").codec;', self.written["src/acp/transport.zig"])

    def test_a_file_moved_into_a_subfolder_gets_only_its_test_line(self) -> None:
        problems = self.move_and_judge("src/acp/lone.zig -> src/protocol/wire/lone.zig\n")
        self.assertEqual(problems, [])
        self.assertEqual(self.written["src/protocol/protocol.zig"], MODULE_DOOR.replace('schemas.zig");\n', 'schemas.zig");\n    _ = @import("wire/lone.zig");\n'))
        self.assertNotIn("acp/lone.zig", self.written["src/unit_test_files.zig"])

    def test_without_its_door_a_folder_is_no_module(self) -> None:
        problems = self.move_and_judge("src/acp/codec.zig -> src/protocol/codec.zig\n", {"src/protocol/protocol.zig": None})
        self.assertEqual(problems, [])
        self.assertIn('const codec = @import("../protocol/codec.zig");\n', self.written["src/acp/transport.zig"])
        self.assertIn('    _ = @import("protocol/codec.zig");\n', self.written["src/unit_test_files.zig"])

    def test_a_move_that_cannot_go_through_the_door_stops_before_the_tree_changes(self) -> None:
        transport = self.FILES["src/acp/transport.zig"]
        cases = (
            ("src/acp/codec.zig -> src/protocol/wire/codec.zig\n", {}, "add it to src/protocol/protocol.zig by hand first"),
            ("src/acp/table.txt -> src/protocol/table.txt\n", {"src/acp/table.txt": "t\n", "src/acp/transport.zig": transport + 'const t = @embedFile("table.txt");\n'}, "move the embed first"),
            ("src/acp/codec.zig -> src/protocol/codec.zig\n", {"src/acp/transport.zig": transport.replace('@import("codec.zig")', '@import(\n    "codec.zig",\n)')}, "write the import on one line first"),
            ("src/acp/codec.zig -> src/protocol/codec.zig\n", {"src/protocol/protocol.zig": MODULE_DOOR.replace("pub const schema", "pub const codec")}, "declares codec already"),
            ("src/acp/codec.zig -> src/protocol/codec.zig\n", {"src/acp/codec.zig": padded(11, 'const io = @import("../core/io.zig");'), "src/core/io.zig": ""}, "cut that import first"),
            ("src/acp/codec.zig -> src/protocol/codec.zig\n", {"src/protocol/protocol.zig": "pub const schema = 1;\n"}, "needs one top-level `test {` block"),
            ("src/protocol/protocol.zig -> src/protocol/door.zig\n", {}, "is a module's front door"),
            ("src/acp/type.zig -> src/protocol/type.zig\n", {"src/acp/type.zig": padded(15), "src/acp/transport.zig": transport + 'const t = @import("type.zig");\n'}, "type is no plain Zig name"),
        )
        for map_text, extra, message in cases:
            with self.subTest(message), tempfile.TemporaryDirectory() as folder:
                repo = make_repo(pathlib.Path(folder), self.FILES | extra)
                status, out, err = move(repo, map_text)
                self.assertEqual((status, out), (1, ""), err)
                self.assertIn(message, err)
                self.assertEqual(git(repo, "status", "--porcelain"), "")

    def test_each_named_module_is_a_module_in_build_zig(self) -> None:
        build = " ".join(read(REPO_ROOT, "build.zig").split())
        tracked = set(git(REPO_ROOT, "ls-files", "-z").split("\0"))
        for module in named_modules.NAMED_MODULES:
            with self.subTest(module.name):
                self.assertIn(module.door, tracked)
                self.assertTrue(module.holds(module.door))
                self.assertIn(f'.root_source_file = b.path("{module.door}")', build)
                self.assertIn(f'addImport("{module.name}", ', build)


def ignore_folder(repo: pathlib.Path, folder: str) -> None:
    """Ignores `folder` in the checkout only, as a shared info/exclude can
    ignore .fx/ while git tracks .fx/skills/. A fresh clone has no such rule."""
    exclude = repo / ".git" / "info" / "exclude"
    exclude.parent.mkdir(parents=True, exist_ok=True)
    with exclude.open("a", encoding="utf-8") as file:
        file.write(f"{folder}\n")


class IgnoreRulesTest(unittest.TestCase):
    def test_a_tracked_file_under_an_ignored_folder_is_rewritten_and_staged(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(
                pathlib.Path(folder),
                {"src/a.zig": "", ".fx/skills/s/ref.md": "See src/a.zig.\n", "kept/x.zig": "// See src/a.zig.\n", "docs/x.md": "See kept/x.zig.\n"},
            )
            # A file that stays and a file that moves in, both rewritten.
            ignore_folder(repo, ".fx/")
            ignore_folder(repo, "moved/")
            status, _, err = move(repo, "src/a.zig -> src/b.zig\nkept/x.zig -> moved/x.zig\n")
            self.assertEqual(status, 0, err)
            self.assertEqual(read(repo, ".fx/skills/s/ref.md"), "See src/b.zig.\n")
            self.assertEqual(read(repo, "moved/x.zig"), "// See src/b.zig.\n")
            self.assertEqual(read(repo, "docs/x.md"), "See moved/x.zig.\n")
            staged = git(repo, "diff", "--cached", "--name-status", "-z").split("\0")
            self.assertIn(".fx/skills/s/ref.md", staged)
            self.assertIn("moved/x.zig", staged)
            self.assertEqual(git(repo, "diff", "--name-only"), "", "every change is staged")

    def test_a_failed_stage_says_what_it_left(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = make_repo(pathlib.Path(folder), {"src/a.zig": "", "docs/x.md": "See src/a.zig.\n"})
            real_git_text = arch_move.git_text

            def git_text_with_locked_index(where: pathlib.Path, *args: str) -> str:
                if args[0] == "add":
                    (where / ".git" / "index.lock").touch()
                return real_git_text(where, *args)

            with unittest.mock.patch.object(arch_move, "git_text", git_text_with_locked_index):
                status, _, err = move(repo, "src/a.zig -> src/b.zig\n")
            (repo / ".git" / "index.lock").unlink()
            self.assertEqual(status, 1)
            self.assertIn("git add failed", err)
            self.assertIn("the moves stay staged and the rewritten files stay unstaged", err)
            self.assertEqual(git(repo, "diff", "--cached", "--name-status"), "R100\tsrc/a.zig\tsrc/b.zig\n")
            self.assertEqual(git(repo, "diff", "--name-only"), "docs/x.md\n")
            self.assertEqual(read(repo, "docs/x.md"), "See src/b.zig.\n")


def zig_paths(repo: pathlib.Path) -> set[tuple[str, str]]:
    """Each (file, target) for a relative `@import` or `@embedFile` in the
    repository's Zig files whose target is a tracked file."""
    tracked = set(git(repo, "ls-files", "-z").split("\0"))
    found = set()
    for path in sorted(p for p in tracked if p.endswith(".zig")):
        text = zig_text.read(repo / path)
        code, _ = arch_move.zig_path_builtins(text)
        for match in code:
            target = posixpath.normpath(posixpath.join(posixpath.dirname(path), match.group(3)))
            if target in tracked:
                found.add((path, target))
    return found


# A file this small or larger stays a rename in git when its imports change.
REAL_MOVE_MIN_BYTES = 2000


def pick_real_move(repo: pathlib.Path, paths: set[tuple[str, str]]) -> tuple[str, str]:
    """The smallest file in src/ that another file imports, that imports
    from a parent folder, and that the script can plan to move, and its place
    in PROBE_FOLDER. The test picks it when it runs, so no later change to the
    tree leaves it stale."""
    imported = {target for source, target in paths if source != target}
    found = []
    for path in sorted(imported):
        if path.startswith("src/") and path.endswith(".zig") and not path.startswith(PROBE_FOLDER):
            text = zig_text.read(repo / path)
            if len(text) >= REAL_MOVE_MIN_BYTES and '@import("../' in text:
                found.append((len(text), path))
    refused = []
    for _, old in sorted(found):
        new = PROBE_FOLDER + posixpath.basename(old)
        try:
            arch_move.make_plan(repo, [(old, new)])
        except arch_move.MoveError as error:
            refused.append(f"{old}: {error}")
            continue
        return old, new
    raise AssertionError("no file in src/ that imports from a parent folder can move: " + "; ".join(refused[:3]))


class RealMoveTest(unittest.TestCase):
    def test_one_small_file_moves_in_a_clone_of_this_repository(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = pathlib.Path(folder) / "repo"
            head = git(REPO_ROOT, "rev-parse", "HEAD").strip()
            git(REPO_ROOT, "clone", "--quiet", "--shared", "--no-checkout", str(REPO_ROOT), str(repo))
            git(repo, "checkout", "--quiet", "--detach", head)
            before = zig_paths(repo)
            old, new = pick_real_move(repo, before)
            old_detectors = {detector: read(repo, detector) for detector in arch_move_ci.DETECTORS}
            status, out, err = move(repo, f"{old} -> {new}\n")
            self.assertEqual(status, 0, err)
            self.assertIn("moved 1 file", out)
            self.assertEqual(git(repo, "diff", "--cached", "-M", "--name-status", "--diff-filter=R").split()[1:], [old, new])
            # Every import and embed still names the same file, from wherever it is now.
            moved = {old: new}
            expected = {(moved.get(f, f), moved.get(t, t)) for f, t in before}
            self.assertEqual(zig_paths(repo), expected)
            # CI starts the same jobs for the moved file.
            helper = read(repo, "scripts/clean-git.sh")
            for detector, old_text in old_detectors.items():
                with self.subTest(detector=detector):
                    self.assertEqual(
                        detector_jobs(detector, read(repo, detector), helper, new),
                        detector_jobs(detector, old_text, helper, old),
                    )
            # No file but the ones kept as written names the old path.
            rewriter = arch_move.PathRewriter({old: new})
            kept = arch_move.frozen_patterns(repo)
            left = []
            for path in git(repo, "ls-files", "-z").split("\0"):
                if not path or path in arch_move.KEEP_AS_WRITTEN or any(fnmatch.fnmatchcase(path, pattern) for pattern in kept):
                    continue
                text = arch_move.read_text(repo / path) if (repo / path).is_file() else None
                if text is not None and rewriter.mention_lines(text):
                    left.append(path)
            self.assertEqual(left, [])
            # The arch-v2 rules take the result as a `Kind: move` PR.
            self.assertEqual(move_rule_problems(repo, head), [])


if __name__ == "__main__":
    unittest.main()
