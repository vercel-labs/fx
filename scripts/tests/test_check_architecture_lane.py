"""Tests for scripts/check_architecture_lane.py, on planted pull requests in
throwaway repositories and on the repository's own move map.

The fixture paths stand only for themselves: src/old/ is the fixture move
map's folder, and src/kept/ is a folder that is on no map."""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

from scripts import check_architecture_lane as lane
from scripts.clean_git import clean_git_environment, git_command

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
FIXTURE_MAP = "# fixture\nsrc/old/\nsrc/one_file.zig\n"


class Repo:
    """A throwaway git repository with a main branch and a pull request
    branch, `pr`, made from it."""

    def __init__(self, root: pathlib.Path) -> None:
        self.root = root
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.com")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *args: str) -> str:
        done = subprocess.run(git_command(self.root, *args), env=clean_git_environment(), check=True, capture_output=True, text=True)
        return done.stdout

    def write(self, path: str, text: str = "const std = @import(\"std\");\n") -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def move(self, old: str, new: str) -> None:
        (self.root / new).parent.mkdir(parents=True, exist_ok=True)
        self.git("mv", old, new)

    def delete(self, path: str) -> None:
        self.git("rm", "-q", path)

    def commit(self) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "fixture")
        return self.git("rev-parse", "HEAD").strip()


class PlantedPullRequestTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Repo(pathlib.Path(folder.name))
        self.repo.write(lane.MOVE_MAP, FIXTURE_MAP)
        self.repo.write("src/old/a.zig", "const a = 1;\n" * 20)
        self.repo.write("src/one_file.zig", "const b = 2;\n" * 20)
        self.repo.write("src/kept/c.zig", "const c = 3;\n" * 20)
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "-c", "pr")

    def problems(self) -> list[str]:
        return lane.problems(self.repo.root, self.base, self.repo.commit())

    def test_planted_new_src_host_file_fails(self) -> None:
        self.repo.write("src/host/x.zig")
        self.assertEqual(["src/host/x.zig: creates src/host/, a new fx-architect v2 folder"], self.problems())

    def test_a_normal_edit_in_an_existing_folder_passes(self) -> None:
        self.repo.write("src/kept/c.zig", "const c = 4;\n")
        self.repo.write("src/old/a.zig", "const a = 5;\n")
        self.assertEqual([], self.problems())

    def test_new_files_in_existing_folders_and_deletions_pass(self) -> None:
        self.repo.write("src/kept/d.zig")
        self.repo.write("src/old/e.zig")
        self.repo.delete("src/one_file.zig")
        self.assertEqual([], self.problems())

    def test_each_new_folder_fails(self) -> None:
        for folder in lane.NEW_FOLDERS:
            self.repo.write(f"{folder}deep/x.zig")
        expected = sorted(f"{folder}deep/x.zig: creates {folder}, a new fx-architect v2 folder" for folder in lane.NEW_FOLDERS)
        self.assertEqual(expected, self.problems())

    def test_one_line_for_each_created_folder(self) -> None:
        self.repo.write("src/libfx/a.zig")
        self.repo.write("src/libfx/agent/b.zig")
        self.assertEqual(["src/libfx/a.zig: creates src/libfx/, a new fx-architect v2 folder"], self.problems())

    def test_a_new_file_in_a_new_folder_that_exists_on_main_passes(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/host.zig")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.write("src/host/more.zig")
        self.assertEqual([], self.problems())

    def test_planted_folder_inside_an_existing_new_folder_fails(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/host.zig")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.write("src/host/tools/read.zig")
        self.assertEqual(["src/host/tools/read.zig: creates src/host/tools/, a new fx-architect v2 folder"], self.problems())

    def test_editing_and_deleting_in_an_existing_new_folder_pass(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/host.zig", "const h = 1;\n")
        self.repo.write("src/host/old.zig", "const o = 1;\n")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.write("src/host/host.zig", "const h = 2;\n")
        self.repo.delete("src/host/old.zig")
        self.assertEqual([], self.problems())

    def test_planted_move_into_a_new_folder_fails(self) -> None:
        self.repo.move("src/kept/c.zig", "src/frontend/tui/c.zig")
        self.assertEqual(
            [
                "src/frontend/tui/c.zig: creates src/frontend/, a new fx-architect v2 folder",
                "src/kept/c.zig -> src/frontend/tui/c.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/",
            ],
            self.problems(),
        )

    def test_planted_move_out_of_or_inside_a_new_folder_fails(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/bindings/a.zig", "const a = 1;\n" * 20)
        self.repo.write("src/bindings/wasm/b.zig", "const b = 1;\n" * 20)
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.move("src/bindings/a.zig", "src/kept/a.zig")
        self.repo.move("src/bindings/wasm/b.zig", "src/bindings/b.zig")
        self.assertEqual(
            [
                "src/bindings/a.zig -> src/kept/a.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/",
                "src/bindings/wasm/b.zig -> src/bindings/b.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/",
            ],
            self.problems(),
        )

    def test_a_rename_that_keeps_its_folder_inside_a_new_folder_passes(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/keep.zig", "const k = 1;\n" * 20)
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.move("src/host/keep.zig", "src/host/kept.zig")
        self.assertEqual([], self.problems())

    def test_planted_move_of_a_map_file_into_a_new_folder_names_both_reasons(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/host.zig")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.move("src/one_file.zig", "src/host/one_file.zig")
        self.assertEqual(
            [
                "src/one_file.zig -> src/host/one_file.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/",
                "src/one_file.zig -> src/host/one_file.zig: moves a file on the move map, scripts/architecture_move_map.txt",
            ],
            self.problems(),
        )

    def test_a_folder_on_the_map_without_its_slash_still_covers_its_files(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write(lane.MOVE_MAP, "src/old\n")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.move("src/old/a.zig", "src/kept/a.zig")
        self.repo.move("src/one_file.zig", "src/old_file.zig")
        self.assertEqual(["src/old/a.zig -> src/kept/a.zig: moves a file on the move map, scripts/architecture_move_map.txt"], self.problems())

    def test_planted_move_of_a_file_on_the_move_map_fails(self) -> None:
        self.repo.move("src/old/a.zig", "src/old/renamed.zig")
        self.repo.move("src/one_file.zig", "src/kept/one_file.zig")
        self.assertEqual(
            [
                "src/old/a.zig -> src/old/renamed.zig: moves a file on the move map, scripts/architecture_move_map.txt",
                "src/one_file.zig -> src/kept/one_file.zig: moves a file on the move map, scripts/architecture_move_map.txt",
            ],
            self.problems(),
        )

    def test_a_moved_and_edited_file_that_git_still_finds_counts_as_moved(self) -> None:
        self.repo.move("src/old/a.zig", "src/kept/a.zig")
        self.repo.write("src/kept/a.zig", "const a = 1;\n" * 19 + "const z = 0;\n")
        self.assertEqual(["src/old/a.zig -> src/kept/a.zig: moves a file on the move map, scripts/architecture_move_map.txt"], self.problems())

    def assert_git_sees_no_rename(self) -> None:
        statuses = self.repo.git("diff", "--name-status", "-M", "--cached", self.base).split()
        self.assertFalse([field for field in statuses if field.startswith("R")], statuses)

    def test_planted_same_name_move_with_edits_into_an_existing_new_folder_fails(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/host.zig")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.delete("src/kept/c.zig")
        self.repo.write("src/host/c.zig", "const c = 4;\n")
        self.repo.git("add", "-A")
        self.assert_git_sees_no_rename()
        self.assertEqual(
            ["src/kept/c.zig -> src/host/c.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/ (deleted, and added with the same name)"],
            self.problems(),
        )

    def test_planted_same_name_move_with_edits_out_of_a_new_folder_fails(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/libfx/agent/x.zig", "const x = 1;\n" * 20)
        self.repo.write("src/libfx/other/keep.zig")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.delete("src/libfx/agent/x.zig")
        self.repo.write("src/libfx/other/x.zig", "const x = 2;\n")
        self.repo.git("add", "-A")
        self.assert_git_sees_no_rename()
        self.assertEqual(
            ["src/libfx/agent/x.zig -> src/libfx/other/x.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/ (deleted, and added with the same name)"],
            self.problems(),
        )

    def test_planted_same_name_move_with_edits_out_to_a_normal_folder_fails(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/frontend/y.zig", "const y = 1;\n" * 20)
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.delete("src/frontend/y.zig")
        self.repo.write("src/kept/y.zig", "const y = 2;\n")
        self.repo.git("add", "-A")
        self.assert_git_sees_no_rename()
        self.assertEqual(
            ["src/frontend/y.zig -> src/kept/y.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/ (deleted, and added with the same name)"],
            self.problems(),
        )

    def test_planted_same_name_move_with_edits_of_a_map_file_out_of_the_map_fails(self) -> None:
        self.repo.delete("src/old/a.zig")
        self.repo.write("src/kept/a.zig", "const a = 2;\n")
        self.repo.git("add", "-A")
        self.assert_git_sees_no_rename()
        self.assertEqual(
            ["src/old/a.zig -> src/kept/a.zig: moves a file on the move map, scripts/architecture_move_map.txt (deleted, and added with the same name)"],
            self.problems(),
        )

    def test_planted_same_name_move_names_every_added_file_with_the_name(self) -> None:
        # A second file with the same name cannot hide the move.
        self.repo.delete("src/one_file.zig")
        self.repo.write("src/kept/one_file.zig", "const b = 3;\n")
        self.repo.write("src/kept/sub/one_file.zig", "const b = 4;\n")
        self.assertEqual(
            [
                "src/one_file.zig -> src/kept/one_file.zig: moves a file on the move map, scripts/architecture_move_map.txt (deleted, and added with the same name)",
                "src/one_file.zig -> src/kept/sub/one_file.zig: moves a file on the move map, scripts/architecture_move_map.txt (deleted, and added with the same name)",
            ],
            self.problems(),
        )

    def test_planted_same_name_move_with_a_renamed_copy_left_behind_fails(self) -> None:
        # git pairs the deleted file with its copy, so the deletion shows as
        # a rename; the new file with its name in src/host/ is still a move.
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/host/host.zig")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.move("src/one_file.zig", "src/kept/sub/one_file.zig")
        self.repo.write("src/host/one_file.zig", "const b = 3;\n")
        self.assertEqual(
            [
                "src/one_file.zig -> src/host/one_file.zig: moves a file into or out of src/host/, src/libfx/, src/frontend/, src/bindings/ (deleted, and added with the same name)",
                "src/one_file.zig -> src/host/one_file.zig: moves a file on the move map, scripts/architecture_move_map.txt (deleted, and added with the same name)",
                "src/one_file.zig -> src/kept/sub/one_file.zig: moves a file on the move map, scripts/architecture_move_map.txt",
            ],
            self.problems(),
        )

    def test_same_name_files_off_the_guarded_areas_make_no_pairs(self) -> None:
        # Pairs are made only where a rule can refuse them, so many files
        # with one name in a normal change cost no square of pairs.
        found = [lane.Change("D", f"src/kept/d{n}/index.zig", f"src/kept/d{n}/index.zig") for n in range(3)]
        found += [lane.Change("A", f"src/kept/a{n}/index.zig", f"src/kept/a{n}/index.zig") for n in range(3)]
        found += [lane.Change("A", "src/host/index.zig", "src/host/index.zig")]
        expected = [(f"src/kept/d{n}/index.zig", "src/host/index.zig") for n in range(3)]
        self.assertEqual(expected, lane.same_name_moves(found, ["src/old/"]))

    def test_a_same_name_move_with_edits_off_the_map_passes(self) -> None:
        self.repo.delete("src/kept/c.zig")
        self.repo.write("src/kept/sub/c.zig", "const c = 4;\n")
        self.assertEqual([], self.problems())

    def test_a_same_name_edit_after_a_deletion_on_the_map_passes(self) -> None:
        # Only an added file can be the new place of a deleted one.
        self.repo.git("switch", "-q", "main")
        self.repo.write("src/kept/a.zig", "const kept = 1;\n")
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.delete("src/old/a.zig")
        self.repo.write("src/kept/a.zig", "const kept = 2;\n")
        self.assertEqual([], self.problems())

    def test_a_move_of_a_file_off_the_map_passes(self) -> None:
        self.repo.move("src/kept/c.zig", "src/kept/sub/c.zig")
        self.assertEqual([], self.problems())

    def test_planted_map_edit_cannot_free_its_own_move(self) -> None:
        self.repo.write(lane.MOVE_MAP, "src/one_file.zig\n")
        self.repo.move("src/old/a.zig", "src/kept/a.zig")
        self.assertEqual(["src/old/a.zig -> src/kept/a.zig: moves a file on the move map, scripts/architecture_move_map.txt"], self.problems())

    def test_planted_deleted_map_fails_closed(self) -> None:
        self.repo.git("switch", "-q", "main")
        self.repo.delete(lane.MOVE_MAP)
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        with self.assertRaisesRegex(lane.LaneError, "architecture_move_map.txt is missing or lists no path"):
            self.problems()

    def test_planted_bad_map_line_fails(self) -> None:
        for line in ("src/old /", "/src/old/", "src/../old/", "src//old/"):
            with self.subTest(line):
                self.repo.write(lane.MOVE_MAP, f"src/one_file.zig\n{line}\n")
                with self.assertRaisesRegex(lane.LaneError, "is not a path from the repository root"):
                    self.problems()

    def test_planted_file_named_like_a_new_folder_fails(self) -> None:
        self.repo.write("src/libfx", "not a folder\n")
        self.assertEqual(["src/libfx: creates src/libfx/, a new fx-architect v2 folder"], self.problems())

    def test_a_large_move_is_still_found(self) -> None:
        # git stops looking for edited renames past diff.renameLimit; exact
        # ones and ones that keep their file name it always finds. `-l0`
        # lifts the limit.
        self.repo.git("switch", "-q", "main")
        for n in range(30):
            self.repo.write(f"src/old/many/f{n}.zig", f"const v{n} = {n};\n" * 20)
        self.base = self.repo.commit()
        self.repo.git("switch", "-q", "pr")
        self.repo.git("merge", "-q", "--no-edit", "main")
        self.repo.git("config", "diff.renameLimit", "1")
        for n in range(30):
            self.repo.move(f"src/old/many/f{n}.zig", f"src/kept/many/g{n}.zig")
            self.repo.write(f"src/kept/many/g{n}.zig", f"const v{n} = {n};\n" * 19 + "const edited = true;\n")
        self.assertEqual(30, len(self.problems()))

    def test_a_revision_cannot_become_a_git_option(self) -> None:
        # As an option, `--output=<file>...HEAD` would make git diff write
        # that file and list no change.
        written = self.repo.root.parent / f"{self.repo.root.name}-written"
        with self.assertRaises(lane.LaneError):
            lane.problems(self.repo.root, f"--output={written}", "HEAD")
        self.assertFalse(pathlib.Path(f"{written}...HEAD").exists())

    def test_the_change_starts_at_the_merge_base(self) -> None:
        # main moved after the branch began; only the branch's own change counts.
        self.repo.write("src/kept/c.zig", "const c = 9;\n")
        head = self.repo.commit()
        self.repo.git("switch", "-q", "main")
        self.repo.move("src/old/a.zig", "src/kept/a.zig")
        main = self.repo.commit()
        self.assertEqual([], lane.problems(self.repo.root, main, head))


class CommandTests(unittest.TestCase):
    def test_the_command_fails_on_a_planted_pull_request_and_passes_on_a_normal_one(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = Repo(pathlib.Path(folder))
            repo.write(lane.MOVE_MAP, FIXTURE_MAP)
            repo.write("src/kept/c.zig")
            base = repo.commit()
            repo.write("src/kept/c.zig", "const c = 1;\n")
            normal = repo.commit()
            repo.write("src/host/x.zig")
            planted = repo.commit()
            script = REPO_ROOT / "scripts" / "check_architecture_lane.py"
            env = {**os.environ, "PYTHONPATH": str(REPO_ROOT)}
            code = (
                "import pathlib, sys\n"
                "from scripts import check_architecture_lane as lane\n"
                "lane.REPO_ROOT = pathlib.Path(sys.argv[1])\n"
                "sys.exit(lane.main(sys.argv[2:]))\n"
            )

            def run(head: str) -> subprocess.CompletedProcess[str]:
                argv = ["python3", "-B", "-c", code, folder, "--base", base, "--head", head]
                return subprocess.run(argv, cwd=REPO_ROOT, env=env, capture_output=True, text=True)

            passed, failed = run(normal), run(planted)
            self.assertTrue(script.is_file())
            self.assertEqual(0, passed.returncode, passed.stderr)
            self.assertIn("no move or new folder", passed.stdout)
            self.assertEqual(1, failed.returncode)
            self.assertIn("src/host/x.zig: creates src/host/, a new fx-architect v2 folder", failed.stderr)
            self.assertIn("`architecture` label", failed.stderr)

    def test_the_wrapper_runs_from_any_folder(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            done = subprocess.run(["bash", str(REPO_ROOT / "scripts" / "check-architecture-lane.sh"), "--help"], cwd=folder, capture_output=True, text=True)
        self.assertEqual(0, done.returncode, done.stderr)
        self.assertIn("--base", done.stdout)


class RepositoryMapTests(unittest.TestCase):
    """The repository's own move map. The v2 moves rewrite its paths with
    scripts/arch-move.py and may empty a folder on it, so these tests check
    only its shape, not that each path is still in the tree."""

    def test_the_map_parses_and_lists_each_path_once(self) -> None:
        text = (REPO_ROOT / lane.MOVE_MAP).read_text(encoding="utf-8")
        entries = lane.parse_move_map(lane.MOVE_MAP, text)
        self.assertTrue(entries)
        self.assertEqual(len(entries), len(set(entries)))


if __name__ == "__main__":
    unittest.main()
