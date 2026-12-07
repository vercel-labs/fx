"""zig_source.display, the rule that scripts/zig_imports.py display follows."""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import zig_source  # noqa: E402


class DisplayTests(unittest.TestCase):
    def test_control_bytes_and_undecoded_bytes_are_escapes(self):
        self.assertEqual("a\\x07b\\x9bc\\xff", zig_source.display("a\x07b\x9bc\udcff"))

    def test_a_character_that_changes_the_layout_is_an_escape(self):
        # A right-to-left override can make a file name read as another.
        self.assertEqual("a\\u202egiz.b", zig_source.display("a\u202egiz.b"))
        for o in (0x061C, 0x200E, 0x200F, *range(0x202A, 0x202F), *range(0x2066, 0x206A), 0x2028, 0x2029):
            with self.subTest(hex(o)):
                self.assertEqual(f"a\\u{o:04x}b", zig_source.display(f"a{chr(o)}b"))

    def test_plain_text_stays(self):
        for text in ("caf\u00e9.zig", "\u05e9\u05dc\u05d5\u05dd", "\U0001f469\u200d\U0001f4bb", "\u6f22\u5b57", ""):
            with self.subTest(text):
                self.assertEqual(text, zig_source.display(text))
        # The neighbours of each range stay.
        for o in (0x061B, 0x061D, 0x200D, 0x2010, 0x2027, 0x202F, 0x2065, 0x206A):
            with self.subTest(hex(o)):
                self.assertEqual(f"a{chr(o)}b", zig_source.display(f"a{chr(o)}b"))


if __name__ == "__main__":
    unittest.main()
