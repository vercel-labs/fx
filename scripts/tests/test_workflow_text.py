from __future__ import annotations

import unittest

from scripts.tests.workflow_text import comment_out, has_line


class HasLineTests(unittest.TestCase):
    def test_a_whole_line_counts_with_or_without_a_comment(self) -> None:
        for text in (
            "    actions: read\n",
            "    actions: read  # the channel's runs\n",
            "    actions: read\t# tab before the comment\n",
            "    actions: read   \n",
            "actions: read",
        ):
            with self.subTest(text=text):
                self.assertTrue(has_line(text, "actions: read"))

    def test_a_weakened_or_commented_line_does_not_count(self) -> None:
        for text in (
            "    # actions: read\n",
            "    actions: read#nospace\n",
            "    actions: write # actions: read\n",
            "    actions: readonly\n",
            "    if: always() || true\n",
            "    x: actions: read\n",
        ):
            with self.subTest(text=text):
                line = "if: always()" if "if:" in text else "actions: read"
                self.assertFalse(has_line(text, line))


class CommentOutTests(unittest.TestCase):
    def test_an_indent_pins_the_line_to_that_depth(self) -> None:
        self.assertTrue(has_line("  queue: max\n", "queue: max", indent="  "))
        self.assertTrue(has_line("  queue: max  # why\n", "queue: max", indent="  "))
        self.assertFalse(has_line("    queue: max\n", "queue: max", indent="  "))
        self.assertFalse(has_line("queue: max\n", "queue: max", indent="  "))

    def test_it_comments_out_the_line_and_keeps_its_comment(self) -> None:
        text = "jobs:\n  publish:\n    permissions:\n      actions: read  # why\n      contents: read\n"
        broken = comment_out(text, "actions: read")
        self.assertEqual("jobs:\n  publish:\n    permissions:\n      # actions: read  # why\n      contents: read\n", broken)
        self.assertFalse(has_line(broken, "actions: read"))
        self.assertTrue(has_line(broken, "contents: read"))

    def test_it_fails_when_the_line_is_not_there(self) -> None:
        with self.assertRaises(AssertionError):
            comment_out("    actions: write\n", "actions: read")


if __name__ == "__main__":
    unittest.main()
