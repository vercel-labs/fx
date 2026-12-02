"""Tests for scripts/check_unused_imports.py on small Zig sources."""

from __future__ import annotations

import pathlib
import tempfile
import unittest

from scripts import check_unused_imports


def unused(source: str) -> list[str]:
    return [item.name for item in check_unused_imports.unused_in("src/a.zig", source)]


class CheckUnusedImportsTests(unittest.TestCase):
    def test_an_import_named_in_code_is_used(self) -> None:
        self.assertEqual(unused('const std = @import("std");\nconst x = std.mem;\n'), [])

    def test_an_import_named_only_by_its_own_line_is_unused(self) -> None:
        self.assertEqual(unused('const std = @import("std");\nconst io = @import("io.zig");\npub fn f() void {\n    _ = std;\n}\n'), ["io"])

    def test_a_name_in_a_comment_or_a_string_is_no_use(self) -> None:
        source = (
            'const io = @import("io.zig");\n'
            "// io.read() here\n"
            'const text = "io.read()";\n'
            "const lines =\n"
            "    \\\\io.read()\n"
            ";\n"
            "const c = 'i';\n"
        )
        self.assertEqual(unused(source), ["io"])

    def test_a_field_a_label_and_a_member_are_no_use(self) -> None:
        source = (
            'const host = @import("host.zig");\n'
            "const State = struct {\n"
            "    host: ?*u8 = null,\n"
            "    fn get(self: *State) ?*u8 {\n"
            "        return self.host;\n"
            "    }\n"
            "};\n"
            "const e = .host;\n"
            "fn f() void {\n"
            "    host: {\n"
            "        break :host;\n"
            "    }\n"
            "}\n"
        )
        self.assertEqual(unused(source), ["host"])

    def test_continue_names_a_label_too(self) -> None:
        source = (
            'const outer = @import("outer.zig");\n'
            "fn f() void {\n"
            "    outer: while (true) {\n"
            "        continue :outer;\n"
            "    }\n"
            "}\n"
        )
        self.assertEqual(unused(source), ["outer"])

    def test_a_length_with_a_sentinel_is_a_use(self) -> None:
        self.assertEqual(unused('const max_len = @import("limits.zig").max_len;\nvar buf: [max_len:0]u8 = undefined;\n'), [])

    def test_an_escaped_quote_does_not_end_a_string(self) -> None:
        source = 'const io = @import("io.zig");\nconst text = "say \\" io.read() \\"";\n'
        self.assertEqual(unused(source), ["io"])

    def test_an_import_whose_value_goes_on_is_not_checked(self) -> None:
        self.assertEqual(unused('const v = @import("a.zig").f();\n'), [])

    def test_a_quoted_name_and_a_range_end_are_uses(self) -> None:
        self.assertEqual(unused('const n = @import("n.zig");\nconst x = @"n".value;\n'), [])
        self.assertEqual(unused('const n = @import("n.zig");\nfn f() void {\n    for (0..n) |_| {}\n}\n'), [])

    def test_an_import_of_a_field_is_checked_too(self) -> None:
        self.assertEqual(unused('const Host = @import("host.zig").Host;\n'), ["Host"])
        self.assertEqual(unused('const T = @import("a.zig").b.T;\nconst v: T = undefined;\n'), [])

    def test_a_pub_import_is_not_checked(self) -> None:
        self.assertEqual(unused('pub const io = @import("io.zig");\n'), [])

    def test_an_import_inside_a_function_or_test_is_not_checked(self) -> None:
        self.assertEqual(unused('test "a" {\n    const io = @import("io.zig");\n    _ = io;\n}\n'), [])
        self.assertEqual(unused('fn f() void {\n    const io = @import("io.zig");\n}\n'), [])

    def test_a_chosen_import_is_not_checked(self) -> None:
        self.assertEqual(unused('const m = if (true) struct {} else @import("m.zig");\n'), [])

    def test_a_brace_in_a_string_or_a_char_does_not_hide_a_top_level_import(self) -> None:
        source = 'const a = "{";\nconst b = \'{\';\nconst io = @import("io.zig");\n'
        self.assertEqual(unused(source), ["io"])

    def test_the_line_names_the_import(self) -> None:
        found = check_unused_imports.unused_in("src/a.zig", '//! A file.\n\nconst std = @import("std");\n')
        self.assertEqual(found, [check_unused_imports.UnusedImport("src/a.zig", 3, "std")])

    def test_files_are_read_from_the_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "a.zig").write_text('const io = @import("io.zig");\n', encoding="utf-8")
            (root / "src" / "b.zig").write_text('const io = @import("io.zig");\nconst r = io.read;\n', encoding="utf-8")
            found = check_unused_imports.unused_imports(root, ["src/a.zig", "src/b.zig"])
        self.assertEqual([(item.path, item.name) for item in found], [("src/a.zig", "io")])


if __name__ == "__main__":
    unittest.main()
