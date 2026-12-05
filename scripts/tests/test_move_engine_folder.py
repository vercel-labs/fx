"""Tests for scripts/move_engine_folder.py on small git repositories."""

from __future__ import annotations

import io
import pathlib
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

from scripts import move_engine_folder

GIT_IDENTITY = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]

RECOVERY = {
    "src/main.zig": 'const recovery = @import("core/recovery/recovery.zig");\n',
    "src/core/recovery/recovery.zig": (
        'const io = @import("../shared/io.zig");\n'
        'const own = @import("own.zig");\n'
        '// A comment that names @import("../agent/x.zig") is not an import.\n'
        'test "steps" {}\n'
    ),
    "src/core/recovery/own.zig": 'const std = @import("std");\n',
    "src/core/shared/io.zig": 'const std = @import("std");\n',
    "src/core/agent/x.zig": 'const recovery = @import(\n    "../recovery/recovery.zig",\n);\n',
}
MOVE = ["src/core/recovery=src/libfx/recovery"]

# A named module rooted at src/core/store/api.zig, beside fx's own module,
# which is rooted at src/main.zig.
NAMED_MODULE = {
    "build.zig": (
        "// The store's module; see src/core/store/api.zig.\n"
        'const exe_root = b.path("src/main.zig");\n'
        'const store = b.createModule(.{ .root_source_file = b.path("src/core/store/api.zig") });\n'
    ),
    "src/main.zig": 'const store = @import("store");\n',
    "src/core/store/api.zig": 'const schema = @import("format/schema.zig");\nconst disk = @import("disk.zig");\n',
    "src/core/store/disk.zig": 'const std = @import("std");\n',
    "src/core/store/format/schema.zig": 'const std = @import("std");\n',
}

# A folder with no front door of its own (skills) and one with its own door
# (compactor), beside libfx, whose module has a door. scripts/import_graph.py
# gives each file to the innermost folder in DOORS that holds it.
DOORS_TABLE = (
    "DOORS = {\n"
    '    "src/core/compactor": "src/core/compactor/compactor.zig",\n'
    '    "src/libfx": "src/libfx/lib.zig",\n'
    "}\n"
)
MODULES = {
    "scripts/import_graph.py": DOORS_TABLE,
    "src/main.zig": 'const libfx = @import("libfx/lib.zig");\nconst menu = @import("ui/menu.zig");\n',
    "src/libfx/lib.zig": 'const std = @import("std");\n',
    "src/ui/menu.zig": 'const skills = @import("../core/skills/skill_runtime.zig");\n',
    "src/core/skills/skill_runtime.zig": 'const contract = @import("skill_contract.zig");\n',
    "src/core/skills/skill_contract.zig": 'const std = @import("std");\n',
    "src/core/compactor/compactor.zig": 'const std = @import("std");\n',
    "src/core/agent/loop.zig": 'const compactor = @import("../compactor/compactor.zig");\n',
}


def git(repo: pathlib.Path, *args: str) -> str:
    return subprocess.run(["git", *GIT_IDENTITY, *args], cwd=repo, check=True, capture_output=True, text=True).stdout


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


def make_repo(root: pathlib.Path, files: dict[str, str]) -> pathlib.Path:
    write_tree(root, files)
    git(root, "init", "-q")
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "base")
    return root


def run_tool(repo: pathlib.Path, *args: str) -> tuple[int, str, str]:
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = move_engine_folder.main(["--repo", str(repo), "--no-fmt", *args])
    return code, out.getvalue(), err.getvalue()


def tree(repo: pathlib.Path) -> dict[str, str]:
    files = git(repo, "ls-files", "--cached", "--others", "--exclude-standard").split()
    return {path: (repo / path).read_text(encoding="utf-8") for path in sorted(files) if (repo / path).is_file()}


class MoveEngineFolderTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_a_move_rewrites_imports_into_out_of_and_inside_the_folder(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        code, _, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertFalse((repo / "src/core/recovery").exists())
        moved = (repo / "src/libfx/recovery/recovery.zig").read_text(encoding="utf-8")
        self.assertIn('@import("../../core/shared/io.zig")', moved)
        self.assertIn('@import("own.zig")', moved)
        self.assertIn('names @import("../agent/x.zig") is not', moved)
        self.assertIn('@import("libfx/recovery/recovery.zig")', (repo / "src/main.zig").read_text(encoding="utf-8"))
        self.assertEqual(
            'const recovery = @import(\n    "../../libfx/recovery/recovery.zig",\n);\n',
            (repo / "src/core/agent/x.zig").read_text(encoding="utf-8"),
        )

    def test_a_move_rewrites_embed_file_paths_into_and_out_of_the_folder(self) -> None:
        # A test that reads a moved file's source, and a moved file that reads
        # a file it does not move, name those files by path as an import does.
        files = {
            **RECOVERY,
            "src/core/recovery/recovery.zig": RECOVERY["src/core/recovery/recovery.zig"]
            + 'const notes = @embedFile("../shared/notes.txt");\n',
            "src/core/shared/notes.txt": "notes\n",
            "src/core/agent/reads.zig": 'test "reads" {\n    _ = @embedFile("../recovery/own.zig");\n}\n',
        }
        repo = make_repo(self.root, files)
        code, _, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertIn('@embedFile("../../libfx/recovery/own.zig")', (repo / "src/core/agent/reads.zig").read_text(encoding="utf-8"))
        self.assertIn('@embedFile("../../core/shared/notes.txt")', (repo / "src/libfx/recovery/recovery.zig").read_text(encoding="utf-8"))

    def test_an_import_the_move_does_not_touch_keeps_its_text(self) -> None:
        # A path longer than it needs to be still names the same file; a move
        # that moves neither end leaves it as it is.
        files = {**RECOVERY, "src/core/config/startup.zig": 'const provider = @import("../config/provider.zig");\n', "src/core/config/provider.zig": ""}
        repo = make_repo(self.root, files)
        code, out, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertEqual('const provider = @import("../config/provider.zig");\n', (repo / "src/core/config/startup.zig").read_text(encoding="utf-8"))
        self.assertIn("moved 2 files from src/core/recovery/", out)
        self.assertIn("rewrote imports in 3 files", out)

    def test_git_log_follow_finds_a_moved_file_from_before_the_move(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        self.assertEqual(0, run_tool(repo, *MOVE)[0])
        git(repo, "commit", "-q", "-am", "move")
        history = git(repo, "log", "--follow", "--format=%s", "--", "src/libfx/recovery/own.zig").split("\n")
        self.assertIn("base", history)

    def test_a_second_run_changes_nothing(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        self.assertEqual(0, run_tool(repo, *MOVE)[0])
        after_first = tree(repo)
        status_first = git(repo, "status", "--porcelain")
        code, out, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertEqual(after_first, tree(repo))
        self.assertEqual(status_first, git(repo, "status", "--porcelain"))
        self.assertIn("nothing to move", out)

    def test_a_rerun_moves_and_rewrites_what_a_merge_brought_back(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        self.assertEqual(0, run_tool(repo, *MOVE)[0])
        git(repo, "commit", "-q", "-am", "move")
        write_tree(
            repo,
            {
                "src/core/agent/y.zig": 'const recovery = @import("../recovery/recovery.zig");\n',
                "src/core/recovery/late.zig": 'const own = @import("own.zig");\n',
            },
        )
        git(repo, "add", "-A")
        code, _, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertIn('@import("../../libfx/recovery/recovery.zig")', (repo / "src/core/agent/y.zig").read_text(encoding="utf-8"))
        self.assertFalse((repo / "src/core/recovery").exists())
        self.assertIn('@import("own.zig")', (repo / "src/libfx/recovery/late.zig").read_text(encoding="utf-8"))

    def test_path_text_changes_in_the_fixed_list_and_other_hits_are_reported(self) -> None:
        files = {
            **RECOVERY,
            "AGENTS.md": "* `src/core/recovery/` decides. Not `src/core/recoveryx/` or `src/core/recovery_tests/`.\n",
            "RULES.md": "- like `src/core/recovery/`.\n",
            "scripts/check-recovery-boundary.sh": 'folder="src/core/recovery"\n',
            "scripts/import_graph.py": 'DOORS = {\n    "src/core/recovery": "src/core/recovery/recovery.zig",\n}\n',
            "tests/tla/drivers/recovery/driver.ts": 'const module = join(REPO_ROOT, "src", "core", "recovery", "recovery.zig");\n',
            "tests/e2e/helpers.ts": "// From src/core/recovery/recovery.zig.\n",
            "src/core/agent/notes.zig": "// See `src/core/recovery/recovery.zig` step.\n",
        }
        repo = make_repo(self.root, files)
        code, out, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertEqual(
            "* `src/libfx/recovery/` decides. Not `src/core/recoveryx/` or `src/core/recovery_tests/`.\n",
            (repo / "AGENTS.md").read_text(encoding="utf-8"),
        )
        self.assertEqual('folder="src/libfx/recovery"\n', (repo / "scripts/check-recovery-boundary.sh").read_text(encoding="utf-8"))
        self.assertEqual(
            'DOORS = {\n    "src/libfx/recovery": "src/libfx/recovery/recovery.zig",\n}\n',
            (repo / "scripts/import_graph.py").read_text(encoding="utf-8"),
        )
        self.assertEqual(
            'const module = join(REPO_ROOT, "src", "libfx", "recovery", "recovery.zig");\n',
            (repo / "tests/tla/drivers/recovery/driver.ts").read_text(encoding="utf-8"),
        )
        self.assertEqual("// See `src/libfx/recovery/recovery.zig` step.\n", (repo / "src/core/agent/notes.zig").read_text(encoding="utf-8"))
        # RULES.md changes only with its owner's approval, so the tool reports it.
        self.assertEqual("- like `src/core/recovery/`.\n", (repo / "RULES.md").read_text(encoding="utf-8"))
        self.assertIn("RULES.md:1:", out)
        self.assertIn("tests/e2e/helpers.ts:1:", out)

    def test_the_unit_test_list_names_the_moved_files_and_nothing_new(self) -> None:
        # CI writes the list again before each shard, so the copy in git may
        # miss newer test files; the move renames its entries and adds none.
        files = {
            **RECOVERY,
            "src/core/agent/newer.zig": 'test "newer" {}\n',
            "src/unit_test_files.zig": 'test {\n    _ = @import("core/recovery/recovery.zig");\n}\n',
        }
        repo = make_repo(self.root, files)
        self.assertEqual(0, run_tool(repo, *MOVE)[0])
        listed = (repo / "src/unit_test_files.zig").read_text(encoding="utf-8")
        self.assertIn('@import("libfx/recovery/recovery.zig")', listed)
        self.assertNotIn("core/recovery", listed)
        self.assertNotIn("newer.zig", listed)

    def test_a_string_that_names_a_moved_folder_from_src_stops_the_move(self) -> None:
        # A test that walks src/ compares paths relative to it, as the session
        # adapter's boundary test did; the tool cannot know which name a
        # string means, so it stops and changes nothing.
        files = {
            **RECOVERY,
            "src/core/agent/walk.zig": (
                '// "core/recovery/recovery.zig" in a comment is not a string.\n'
                'const skip = "core/recovery/recovery.zig";\n'
                'const folder = "core/recovery/";\n'
                'const other = "core/recovery_notes.zig";\n'
            ),
        }
        repo = make_repo(self.root, files)
        before = tree(repo)
        code, out, err = run_tool(repo, *MOVE)
        self.assertEqual(1, code, out + err)
        self.assertIn("src/core/agent/walk.zig:2", err)
        self.assertIn("src/core/agent/walk.zig:3", err)
        self.assertNotIn("walk.zig:1", err)
        self.assertNotIn("walk.zig:4", err)
        self.assertIn("--allow-src-relative-strings", err)
        self.assertEqual(before, tree(repo))

    def test_a_string_that_names_a_moved_folder_from_src_is_listed_when_allowed(self) -> None:
        files = {**RECOVERY, "src/core/agent/walk.zig": 'const skip = "core/recovery/recovery.zig";\n'}
        repo = make_repo(self.root, files)
        code, out, err = run_tool(repo, "--allow-src-relative-strings", *MOVE)
        self.assertEqual(0, code, err)
        self.assertFalse((repo / "src/core/recovery").exists())
        self.assertIn("src/core/agent/walk.zig:1", out)
        self.assertEqual('const skip = "core/recovery/recovery.zig";\n', (repo / "src/core/agent/walk.zig").read_text(encoding="utf-8"))

    def test_the_fuzz_root_names_the_moved_files(self) -> None:
        # The import graph does not read src/fuzz_targets.zig (X147), but the
        # fuzz binary builds from it, so a move still rewrites its imports.
        files = {**RECOVERY, "src/fuzz_targets.zig": 'test {\n    _ = @import("core/recovery/recovery.zig");\n}\n'}
        repo = make_repo(self.root, files)
        code, _, err = run_tool(repo, *MOVE)
        self.assertEqual(0, code, err)
        self.assertIn('@import("libfx/recovery/recovery.zig")', (repo / "src/fuzz_targets.zig").read_text(encoding="utf-8"))

    def test_a_planted_wrong_rewrite_fails_the_graph_check(self) -> None:
        repo = make_repo(self.root, RECOVERY)

        def wrong(source: str, target: str) -> str:
            # Planted bug: one ../ too few for a file outside the moved folder.
            right = move_engine_folder.posixpath.relpath(target, move_engine_folder.posixpath.dirname(source))
            return right.removeprefix("../") if source == "src/libfx/recovery/recovery.zig" else right

        with mock.patch.object(move_engine_folder, "relative_import", wrong):
            code, _, err = run_tool(repo, *MOVE)
        self.assertEqual(1, code)
        self.assertIn("src/libfx/recovery/recovery.zig -> src/core/shared/io.zig", err)

    def test_a_planted_skipped_rewrite_fails_the_graph_check(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        real = move_engine_folder.rewrite_imports

        def skipping(text: str, source_old: str, source_new: str, mapping: move_engine_folder.Mapping) -> str:
            return text if source_old == "src/core/agent/x.zig" else real(text, source_old, source_new, mapping)

        with mock.patch.object(move_engine_folder, "rewrite_imports", skipping):
            code, _, err = run_tool(repo, *MOVE)
        self.assertEqual(1, code)
        self.assertIn("src/core/agent/x.zig -> src/libfx/recovery/recovery.zig", err)

    def test_the_graph_check_against_a_base_commit(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        base = git(repo, "rev-parse", "HEAD").strip()
        self.assertEqual(0, run_tool(repo, *MOVE)[0])
        code, out, err = run_tool(repo, "--verify-graph", base, *MOVE)
        self.assertEqual(0, code, err)
        self.assertIn("same graph", out)
        write_tree(repo, {"src/main.zig": 'const recovery = @import("libfx/recovery/recovery.zig");\nconst io = @import("core/shared/io.zig");\n'})
        code, _, err = run_tool(repo, "--verify-graph", base, *MOVE)
        self.assertEqual(1, code)
        self.assertIn("added: src/main.zig -> src/core/shared/io.zig", err)

    def test_kept_files_stay_on_the_host_and_the_allow_list_shrinks(self) -> None:
        files = {
            "src/main.zig": 'const runtime = @import("core/tooling/tool_runtime.zig");\nconst dispatch = @import("core/tooling/tool_dispatch.zig");\n',
            "src/core/tooling/tool_dispatch.zig": 'const std = @import("std");\n',
            "src/core/tooling/tool_runtime.zig": 'const dispatch = @import("tool_dispatch.zig");\n',
            "scripts/libfx-folder-pending.txt": (
                "# pending\nsrc/core/agent/\nsrc/core/tooling/\n!src/core/tooling/tool_runtime.zig\nsrc/core/recovery/\n"
            ),
            "src/core/agent/a.zig": "",
            "src/core/recovery/r.zig": "",
        }
        repo = make_repo(self.root, files)
        code, out, err = run_tool(repo, "src/core/tooling=src/libfx/tools")
        self.assertEqual(0, code, err)
        self.assertTrue((repo / "src/core/tooling/tool_runtime.zig").is_file())
        self.assertTrue((repo / "src/libfx/tools/tool_dispatch.zig").is_file())
        self.assertIn('@import("../../libfx/tools/tool_dispatch.zig")', (repo / "src/core/tooling/tool_runtime.zig").read_text(encoding="utf-8"))
        self.assertIn("kept on the host: src/core/tooling/tool_runtime.zig", out)
        self.assertEqual(
            "# pending\nsrc/core/agent/\nsrc/core/recovery/\n",
            (repo / "scripts/libfx-folder-pending.txt").read_text(encoding="utf-8"),
        )

    def test_a_move_that_names_a_kept_file_moves_it_in_one_run(self) -> None:
        # The ! line keeps the file on the host while its folder moves; a move
        # that names the file itself takes it to the host folder at once.
        files = {
            "src/main.zig": 'const runtime = @import("core/tooling/tool_runtime.zig");\n',
            "src/core/tooling/tool_dispatch.zig": 'const std = @import("std");\n',
            "src/core/tooling/tool_runtime.zig": 'const dispatch = @import("tool_dispatch.zig");\n',
            "scripts/libfx-folder-pending.txt": "src/core/tooling/\n!src/core/tooling/tool_runtime.zig\n",
        }
        repo = make_repo(self.root, files)
        code, out, err = run_tool(repo, "src/core/tooling/tool_runtime.zig=src/host/tools/tool_runtime.zig")
        self.assertEqual(0, code, err)
        self.assertFalse((repo / "src/core/tooling/tool_runtime.zig").exists())
        self.assertIn('@import("../../core/tooling/tool_dispatch.zig")', (repo / "src/host/tools/tool_runtime.zig").read_text(encoding="utf-8"))
        self.assertIn('@import("host/tools/tool_runtime.zig")', (repo / "src/main.zig").read_text(encoding="utf-8"))
        self.assertEqual("src/core/tooling/\n", (repo / "scripts/libfx-folder-pending.txt").read_text(encoding="utf-8"))
        self.assertIn("moved 1 file", out)

    def test_a_prefix_line_drops_once_no_file_it_keeps_is_left(self) -> None:
        # !src/core/permissions/auto_classifier keeps every file whose path
        # starts with it. It goes once the moves leave none of them in place,
        # and stays while one is left.
        files = {
            "src/main.zig": 'const a = @import("core/permissions/auto_classifier.zig");\n',
            "src/core/permissions/permissions.zig": 'const std = @import("std");\n',
            "src/core/permissions/auto_classifier.zig": 'const context = @import("auto_classifier_context.zig");\n',
            "src/core/permissions/auto_classifier_context.zig": 'const std = @import("std");\n',
            "scripts/libfx-folder-pending.txt": (
                "src/core/permissions/\n# The auto reviewer is host policy.\n!src/core/permissions/auto_classifier\n"
            ),
        }
        both = [
            "src/core/permissions/auto_classifier.zig=src/host/permissions/auto_classifier.zig",
            "src/core/permissions/auto_classifier_context.zig=src/host/permissions/auto_classifier_context.zig",
        ]
        repo = make_repo(self.root / "both", files)
        code, _, err = run_tool(repo, *both)
        self.assertEqual(0, code, err)
        self.assertTrue((repo / "src/host/permissions/auto_classifier_context.zig").is_file())
        self.assertEqual(
            "src/core/permissions/\n# The auto reviewer is host policy.\n",
            (repo / "scripts/libfx-folder-pending.txt").read_text(encoding="utf-8"),
        )
        repo = make_repo(self.root / "one", files)
        code, _, err = run_tool(repo, both[1])
        self.assertEqual(0, code, err)
        self.assertEqual(files["scripts/libfx-folder-pending.txt"], (repo / "scripts/libfx-folder-pending.txt").read_text(encoding="utf-8"))

    def test_a_move_out_of_src_or_into_itself_is_a_usage_error(self) -> None:
        repo = make_repo(self.root, RECOVERY)
        for move in ("docs/x=src/libfx/x", "src/core/recovery=src/core/recovery/inner", "src/core/recovery"):
            code, _, err = run_tool(repo, move)
            self.assertEqual(2, code, move)
            self.assertIn("usage", err.lower())
        self.assertTrue((repo / "src/core/recovery/recovery.zig").is_file())

    def test_a_move_that_takes_part_of_a_modules_root_folder_is_refused(self) -> None:
        repo = make_repo(self.root, NAMED_MODULE)
        before = tree(repo)
        code, _, err = run_tool(repo, "src/core/store/format=src/libfx/format")
        self.assertEqual(1, code)
        self.assertIn("src/core/store/ is the root folder of the module build.zig roots at src/core/store/api.zig", err)
        self.assertEqual(before, tree(repo))

    def test_a_move_that_keeps_files_in_a_modules_root_folder_is_refused(self) -> None:
        files = {
            **NAMED_MODULE,
            "scripts/libfx-folder-pending.txt": "src/core/store/\n!src/core/store/disk.zig\n",
        }
        repo = make_repo(self.root, files)
        before = tree(repo)
        code, _, err = run_tool(repo, "src/core/store=src/libfx/store")
        self.assertEqual(1, code)
        self.assertIn("src/core/store/ is the root folder of the module build.zig roots at src/core/store/api.zig", err)
        self.assertEqual(before, tree(repo))

    def test_a_move_of_a_modules_whole_root_folder_moves_its_root_in_build_zig(self) -> None:
        repo = make_repo(self.root, NAMED_MODULE)
        code, _, err = run_tool(repo, "src/core/store=src/libfx/store")
        self.assertEqual(0, code, err)
        build = (repo / "build.zig").read_text(encoding="utf-8")
        self.assertIn('b.path("src/libfx/store/api.zig")', build)
        self.assertIn('b.path("src/main.zig")', build)
        self.assertTrue((repo / "src/libfx/store/format/schema.zig").is_file())

    def test_a_move_of_a_folder_with_no_door_under_a_module_with_a_door_is_refused(self) -> None:
        # The edges stay the same, but libfx's module would own the skills'
        # files, so each import of them from outside would pass libfx's door.
        repo = make_repo(self.root, MODULES)
        before = tree(repo)
        code, _, err = run_tool(repo, "src/core/skills=src/libfx/skills")
        self.assertEqual(1, code)
        self.assertIn("src/libfx/skills/skill_runtime.zig: no module with a front door before the move, src/libfx after it", err)
        self.assertIn("src/libfx/skills/skill_contract.zig:", err)
        self.assertEqual(before, tree(repo))

    def test_a_folder_with_its_own_door_moves_under_a_module_with_a_door(self) -> None:
        repo = make_repo(self.root, MODULES)
        base = git(repo, "rev-parse", "HEAD").strip()
        code, _, err = run_tool(repo, "src/core/compactor=src/libfx/compactor")
        self.assertEqual(0, code, err)
        self.assertIn('"src/libfx/compactor": "src/libfx/compactor/compactor.zig"', (repo / "scripts/import_graph.py").read_text(encoding="utf-8"))
        code, out, err = run_tool(repo, "--verify-graph", base, "src/core/compactor=src/libfx/compactor")
        self.assertEqual(0, code, err)
        self.assertIn("same graph", out)

    def test_the_graph_check_against_a_base_commit_fails_when_a_file_changes_module(self) -> None:
        # A move by hand keeps every edge but gives the skills' files to libfx.
        repo = make_repo(self.root, MODULES)
        base = git(repo, "rev-parse", "HEAD").strip()
        (repo / "src/libfx/skills").mkdir(parents=True)
        git(repo, "mv", "src/core/skills/skill_runtime.zig", "src/libfx/skills/skill_runtime.zig")
        git(repo, "mv", "src/core/skills/skill_contract.zig", "src/libfx/skills/skill_contract.zig")
        write_tree(repo, {"src/ui/menu.zig": 'const skills = @import("../libfx/skills/skill_runtime.zig");\n'})
        code, _, err = run_tool(repo, "--verify-graph", base, "src/core/skills=src/libfx/skills")
        self.assertEqual(1, code)
        self.assertIn("src/libfx/skills/skill_runtime.zig: no module with a front door before the move, src/libfx after it", err)

    def test_a_doors_table_the_tool_cannot_read_stops_the_move(self) -> None:
        repo = make_repo(self.root, {**MODULES, "scripts/import_graph.py": "DOORS = {\n"})
        before = tree(repo)
        code, _, err = run_tool(repo, "src/core/compactor=src/libfx/compactor")
        self.assertEqual(1, code)
        self.assertIn("scripts/import_graph.py", err)
        self.assertEqual(before, tree(repo))


if __name__ == "__main__":
    unittest.main()
