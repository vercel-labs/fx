"""Tests for scripts/rule_ids.py: the old rule names and their rewrite."""

from __future__ import annotations

import pathlib
import subprocess
import tempfile
import unittest

from scripts import clean_git, rule_ids

TABLE = {"R1.1": "A3", "R1.7": "A3", "R2.1": "H3", "R2.4": "D6", "R4.1": "S1", "R4.9": "W9", "R6.4": "dropped", "R8.4": "REL1"}


class ReadTableTests(unittest.TestCase):
    def test_reads_the_real_table(self) -> None:
        text = (rule_ids.REPO_ROOT / rule_ids.HISTORY).read_text(encoding="utf-8")
        table = rule_ids.read_table(text)
        self.assertEqual(table["R2.1"], "H3")
        self.assertEqual(table["R8.4"], "REL1")
        self.assertEqual(table["R6.4"], "dropped")
        self.assertTrue(all(new == "dropped" or new[0].isupper() for new in table.values()))

    def test_a_row_with_no_new_name_is_an_error(self) -> None:
        with self.assertRaisesRegex(rule_ids.TableError, "R2.1 has no new name"):
            rule_ids.read_table("| R2.1 | input comes first | **gap** |\n")

    def test_a_row_twice_is_an_error(self) -> None:
        with self.assertRaisesRegex(rule_ids.TableError, "twice"):
            rule_ids.read_table("| R2.1 | a | H3 |\n| R2.1 | b | H3 |\n")

    def test_no_rows_is_an_error(self) -> None:
        with self.assertRaisesRegex(rule_ids.TableError, "no rows"):
            rule_ids.read_table("# Old rule names\n")


class RewriteTests(unittest.TestCase):
    def rewrite(self, text: str) -> str:
        return rule_ids.rewrite_text(text, TABLE)

    def test_a_bare_name_gets_rules_in_front(self) -> None:
        self.assertEqual(self.rewrite("// input loop waits (R2.1).\n"), "// input loop waits (RULES H3).\n")

    def test_a_name_after_rules_md_keeps_rules_md(self) -> None:
        self.assertEqual(self.rewrite("(RULES.md R2.4)\n"), "(RULES.md D6)\n")
        self.assertEqual(self.rewrite("(`RULES.md` R2.4)\n"), "(`RULES.md` D6)\n")

    def test_two_old_names_with_one_new_name_become_one(self) -> None:
        self.assertEqual(self.rewrite("(R1.1, R1.7)\n"), "(RULES A3)\n")
        self.assertEqual(self.rewrite("(RULES.md R1.1 and R1.7)\n"), "(RULES.md A3)\n")

    def test_a_dropped_name_goes_with_its_comma(self) -> None:
        self.assertEqual(self.rewrite("# (R4.9, R6.4). The patterns\n"), "# (RULES W9). The patterns\n")
        self.assertEqual(self.rewrite("(R6.4)\n"), "\n")

    def test_dropping_a_name_at_line_end_keeps_the_newline(self) -> None:
        self.assertEqual(self.rewrite("see R6.4,\nnext line\n"), "see \nnext line\n")
        self.assertEqual(self.rewrite("see (R6.4)\nnext line\n"), "see\nnext line\n")

    def test_unrelated_repeated_short_names_stay_on_a_rewritten_line(self) -> None:
        self.assertEqual(
            self.rewrite("seeds A3, A3 and (R2.1)\n"),
            "seeds A3, A3 and (RULES H3)\n",
        )
        self.assertEqual(
            self.rewrite("Old R1.1 here; see RULES A3 and RULES A3\n"),
            "Old RULES A3 here; see RULES A3 and RULES A3\n",
        )

    def test_two_old_names_with_one_new_name_before_other_name(self) -> None:
        self.assertEqual(self.rewrite("(R1.1, R1.7, D108)\n"), "(RULES A3; D108)\n")

    def test_split_line_after_rules_md_does_not_repeat_rules(self) -> None:
        self.assertEqual(
            self.rewrite("// one writer (RULES.md\n// R2.4) stays.\n"),
            "// one writer (RULES.md\n// D6) stays.\n",
        )
        self.assertEqual(
            self.rewrite("/// kept (`RULES.md`\n/// R2.4).\n"),
            "/// kept (`RULES.md`\n/// D6).\n",
        )

    def test_many_old_names_on_one_line_rewrite_cleanly(self) -> None:
        count = 4000
        line = " ".join(["R2.1"] * count) + "\n"
        expected = " ".join(["RULES H3"] * count) + "\n"
        self.assertEqual(self.rewrite(line), expected)

    def test_cited_before_checks_only_immediate_prefix(self) -> None:
        self.assertTrue(rule_ids.cited_before("RULES.md R2.4", 9))
        self.assertTrue(rule_ids.cited_before("`RULES.md` R2.4", 11))
        self.assertTrue(rule_ids.cited_before("RULES R2.4", 6))
        self.assertFalse(rule_ids.cited_before("RULESR2.4", 5))
        self.assertFalse(rule_ids.cited_before("see R2.4", 4))

    def test_a_longer_name_is_not_a_shorter_one(self) -> None:
        self.assertEqual(self.rewrite("R4.10 and R4.1\n"), "R4.10 and RULES S1\n")

    def test_a_version_or_a_path_is_not_a_name(self) -> None:
        text = "v1.R2.1 and xR2.1 and 0.R2.1\n"
        self.assertEqual(self.rewrite(text), text)

    def test_only_lines_with_an_old_name_change(self) -> None:
        text = "seed A3, A3\n(R2.1)\n"
        self.assertEqual(self.rewrite(text), "seed A3, A3\n(RULES H3)\n")

    def test_another_name_after_a_rule_gets_a_semicolon(self) -> None:
        self.assertEqual(self.rewrite("(R2.4, D108)\n"), "(RULES D6; D108)\n")
        self.assertEqual(self.rewrite("(D104, R2.4)\n"), "(D104, RULES D6)\n")
        self.assertEqual(self.rewrite("(R2.1, R2.4, D108)\n"), "(RULES H3, RULES D6; D108)\n")

    def test_a_note_after_the_new_name_is_not_copied(self) -> None:
        self.assertEqual(self.rewrite("revert it (R8.4)\n"), "revert it (RULES REL1)\n")


class RepositoryTests(unittest.TestCase):
    def repository(self, files: dict[str, bytes]) -> pathlib.Path:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name, data in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        env = clean_git.clean_git_environment()
        subprocess.run(clean_git.git_command(root, "init", "-q"), env=env, check=True)
        subprocess.run(clean_git.git_command(root, "add", "-A"), env=env, check=True)
        return root

    def test_check_names_each_old_name_with_its_new_one(self) -> None:
        root = self.repository({"src/a.md": b"// fine\n// waits (R2.1)\n", "docs/b.md": b"R4.10\n"})
        problems = rule_ids.check(root, TABLE)
        self.assertEqual(
            problems,
            [
                "docs/b.md:1: old rule name R4.10: add R4.10 to docs/rules-history.md",
                "src/a.md:2: old rule name R2.1: use H3",
            ],
        )

    def test_check_leaves_out_the_table_and_binary_files(self) -> None:
        root = self.repository({"docs/rules-history.md": b"| R2.1 | a | H3 |\n", "x.bin": b"R2.1\0\0"})
        self.assertEqual(rule_ids.check(root, TABLE), [])

    def test_rewrite_then_check_finds_nothing(self) -> None:
        root = self.repository({"src/a.md": b"// waits (R2.1)\n", "untouched.md": b"none here\n"})
        self.assertEqual(rule_ids.rewrite(root, TABLE), ["src/a.md"])
        self.assertEqual((root / "src/a.md").read_text(), "// waits (RULES H3)\n")
        self.assertEqual(rule_ids.check(root, TABLE), [])

    def test_non_utf8_files_agree_between_rewrite_and_check(self) -> None:
        raw = b"\xff raw R2.1\n"
        root = self.repository({"fixtures/raw.bin": raw})
        self.assertEqual(rule_ids.rewrite(root, TABLE), [])
        self.assertEqual((root / "fixtures/raw.bin").read_bytes(), raw)
        self.assertEqual(rule_ids.check(root, TABLE), [])


if __name__ == "__main__":
    unittest.main()
