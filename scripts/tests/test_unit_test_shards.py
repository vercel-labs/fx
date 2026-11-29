from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

from scripts import unit_test_shards as shards

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def fake_src(root: pathlib.Path, files: dict[str, int]) -> pathlib.Path:
    """Writes `files`, each a path from src/ without `.zig` and its number of
    named tests, under root/src."""
    src = root / "src"
    for namespace, count in files.items():
        path = src / f"{namespace}.zig"
        path.parent.mkdir(parents=True, exist_ok=True)
        tests = "".join(f'test "case {i}" {{}}\n' for i in range(count))
        path.write_text("const std = @import(\"std\");\ntest {}\n" + tests, encoding="utf-8")
    return src


def selecting_shards(filters_by_shard: list[list[str]], namespace: str) -> list[int]:
    name = shards.test_name_prefix(namespace) + "a description"
    return [i for i, filters in enumerate(filters_by_shard) if any(f in name for f in filters)]


class UnitTestShardTests(unittest.TestCase):
    def test_the_real_tree_puts_every_test_file_in_one_shard(self) -> None:
        files = shards.test_files()
        self.assertGreater(len(files), 100)
        for count in (2, 3, 4):
            with self.subTest(count=count):
                self.assertEqual([], shards.problems(files, count))

    def test_the_real_shards_are_balanced(self) -> None:
        files = shards.test_files()
        sizes: dict[str, int] = {}
        for namespace, count in files.items():
            group = shards.group_of(namespace)
            sizes[group] = sizes.get(group, 0) + count
        totals = [sum(sizes[g] for g in shard) for shard in shards.plan(files, 3)]
        self.assertLess(max(totals) - min(totals), sum(totals) // 10)

    def test_named_tests_are_counted_and_unnamed_ones_are_not(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            src.mkdir()
            (src / "a.zig").write_text('test {}\ntest "x" {}\n    test "y" {}\ntest decl_name {}\n', encoding="utf-8")
            (src / "b.zig").write_text("test {}\nconst t = \"test\";\n", encoding="utf-8")
            self.assertEqual({"a": 3}, shards.test_files(src))

    def test_overlapping_filters_share_a_shard(self) -> None:
        # "core.runner." is a substring of "core.runner.vercel.stream.test.",
        # and "main." of "core.runner.runner_main.test.", so they must share
        # a shard.
        files = {
            "core/runner/journal": 50,
            "core/runner/vercel/stream": 50,
            "main": 40,
            "core/runner/runner_main": 40,
            "ui/footer/composer": 45,
            "core/app/app": 45,
        }
        with tempfile.TemporaryDirectory() as tmp:
            found = shards.test_files(fake_src(pathlib.Path(tmp), files))
        plan = shards.plan(found, 3)
        shard_of = {group: i for i, shard in enumerate(plan) for group in shard}

        def shard(namespace: str) -> int:
            return shard_of[shards.group_of(namespace)]

        self.assertEqual(shard("core/runner/journal"), shard("core/runner/vercel/stream"))
        self.assertEqual(shard("main"), shard("core/runner/runner_main"))
        filters_by_shard = [[shards.filter_of(g) for g in shard] for shard in plan]
        for namespace in files:
            with self.subTest(namespace):
                self.assertEqual(1, len(selecting_shards(filters_by_shard, namespace)))

    def test_a_new_folder_lands_in_one_shard_without_a_list_entry(self) -> None:
        files = {f"core/area{i}/file": 10 + i for i in range(9)} | {"tools/new_tool/run": 7}
        with tempfile.TemporaryDirectory() as tmp:
            found = shards.test_files(fake_src(pathlib.Path(tmp), files))
        self.assertEqual([], shards.problems(found, 3))
        filters_by_shard = [shards.filters(found, i, 3) for i in range(3)]
        self.assertEqual(1, len(selecting_shards(filters_by_shard, "tools/new_tool/run")))

    def test_the_plan_is_the_same_every_time(self) -> None:
        files = shards.test_files()
        self.assertEqual(shards.plan(files, 3), shards.plan(dict(reversed(list(files.items()))), 3))

    def test_a_shard_with_no_tests_is_a_problem(self) -> None:
        self.assertIn("shard 1 has no tests", shards.problems({"core/one/file": 5}, 2))

    def test_bad_counts_and_indexes_are_refused(self) -> None:
        files = {"core/one/file": 5, "core/two/file": 5}
        with self.assertRaises(ValueError):
            shards.plan(files, 0)
        with self.assertRaises(ValueError):
            shards.filters(files, 2, 2)
        with self.assertRaises(ValueError):
            shards.filters(files, -1, 2)

    def test_the_command_prints_build_options_and_checks_the_tree(self) -> None:
        printed = subprocess.run(
            [sys.executable, "-m", "scripts.unit_test_shards", "filters", "0", "3"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.splitlines()
        self.assertTrue(printed)
        for line in printed:
            self.assertRegex(line, r"^-Dtest-filter=[A-Za-z0-9_.]+\.$")
        check = subprocess.run(
            [sys.executable, "-m", "scripts.unit_test_shards", "check", "3"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, check.returncode, check.stderr)

    def test_ci_runs_each_shard_and_the_check(self) -> None:
        ci = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("scripts.tests.test_unit_test_shards", ci)
        self.assertIn("python3 -m scripts.unit_test_shards check", ci)
        count = re.search(r"UNIT_SHARD_COUNT: (\d+)", ci)
        self.assertIsNotNone(count)
        indexes = re.findall(r"^          - shard: (\d+)$", ci, re.MULTILINE)
        self.assertEqual([str(i) for i in range(int(count.group(1)))], indexes)


if __name__ == "__main__":
    unittest.main()
