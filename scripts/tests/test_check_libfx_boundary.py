"""Tests for scripts/check_libfx_boundary.py on small fixture trees."""

from __future__ import annotations

import io
import os
import pathlib
import tempfile
import time
import unittest
from contextlib import redirect_stderr

from scripts import check_libfx_boundary

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


ROOTS = {
    "src/wasm_core_main.zig": 'const acp = @import("acp/server.zig");\n',
    "src/napi_core_main.zig": 'const acp = @import("acp/server.zig");\n',
}


class CheckLibfxBoundaryTests(unittest.TestCase):
    def crossings(self, files: dict[str, str]) -> list[check_libfx_boundary.Crossing]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**ROOTS, **files})
            return check_libfx_boundary.crossings(root)

    def test_a_closure_without_ui_or_app_passes(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const config = @import("../core/config/config.zig");\n',
                "src/core/config/config.zig": 'const std = @import("std");\n',
            }
        )
        self.assertEqual([], found)

    def test_an_import_two_steps_down_names_the_file_line_and_chain(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const config = @import("../core/config/config.zig");\n',
                "src/core/config/config.zig": 'const std = @import("std");\nconst ui = @import("../../ui/render.zig");\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual(
            [
                check_libfx_boundary.Crossing(
                    source="src/core/config/config.zig",
                    line=2,
                    target="src/ui/render.zig",
                    chain=("src/wasm_core_main.zig", "src/acp/server.zig", "src/core/config/config.zig"),
                )
            ],
            found,
        )

    def test_the_app_folder_is_banned_too(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const lifecycle = @import("../core/app/app_lifecycle.zig");\n',
                "src/core/app/app_lifecycle.zig": "",
            }
        )
        self.assertEqual([("src/acp/server.zig", "src/core/app/app_lifecycle.zig")], [(c.source, c.target) for c in found])

    def test_an_import_in_a_test_block_counts(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'test "pty" {\n    const shell = @import("../ui/shell_runtime.zig");\n    _ = shell;\n}\n',
                "src/ui/shell_runtime.zig": "",
            }
        )
        self.assertEqual([("src/acp/server.zig", 2)], [(c.source, c.line) for c in found])

    def test_an_import_zig_fmt_splits_over_lines_counts_at_its_first_line(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const std = @import("std");\nconst lifecycle = @import(\n    "../core/app/app_lifecycle.zig",\n);\n',
                "src/core/app/app_lifecycle.zig": "",
            }
        )
        self.assertEqual([("src/acp/server.zig", 2, "src/core/app/app_lifecycle.zig")], [(c.source, c.line, c.target) for c in found])

    def test_an_import_path_with_string_escapes_counts(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const ui = @import("..\\x2fui/render.zig");\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual(["src/ui/render.zig"], [c.target for c in found])

    def test_an_import_in_a_comment_or_a_multiline_string_does_not_count(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": (
                    '// const ui = @import("../ui/render.zig");\n'
                    'const url = "https://example.com"; // @import("../ui/render.zig")\n'
                    "const text =\n"
                    '    \\\\@import("../ui/render.zig")\n'
                    ";\n"
                ),
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_an_import_with_a_comment_or_line_break_before_its_bracket_counts(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": (
                    'const ui = @import // zig fmt keeps this comment\n    ("../ui/render.zig");\n'
                    "const app = @import(\n"
                    "    // the app's entry\n"
                    '    "../core/app/app.zig", // a trailing comma too\n'
                    ");\n"
                ),
                "src/ui/render.zig": "",
                "src/core/app/app.zig": "",
            }
        )
        self.assertEqual(
            [(1, "src/ui/render.zig"), (3, "src/core/app/app.zig")],
            [(c.line, c.target) for c in found],
        )

    def test_an_import_inside_a_comment_inside_an_import_call_does_not_count(self) -> None:
        # Zig parses this call but reads no path from it, since its operand is
        # in brackets: the check must not find one in the comment instead.
        found = self.crossings(
            {
                "src/acp/server.zig": (
                    "const config = @import(\n"
                    '    // not @import("../ui/render.zig")\n'
                    '    ("../core/config/config.zig"),\n'
                    ");\n"
                ),
                "src/core/config/config.zig": "",
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_multiline_string_after_code_on_its_line_does_not_count(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const text = \\\\@import("../ui/render.zig")\n;\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_an_import_in_a_string_does_not_count(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const text = "@import(\\"../ui/render.zig\\")";\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_string_or_char_that_holds_a_comment_or_quote_hides_no_later_import(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": (
                    'const url = "https://example.com"; const ui = @import("../ui/render.zig");\n'
                    'const quote = \'"\'; const app = @import("../core/app/app.zig");\n'
                ),
                "src/ui/render.zig": "",
                "src/core/app/app.zig": "",
            }
        )
        self.assertEqual([(1, "src/ui/render.zig"), (2, "src/core/app/app.zig")], [(c.line, c.target) for c in found])

    def test_an_import_path_with_a_unicode_escape_counts(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const ui = @import("..\\u{2f}ui/render.zig");\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual(["src/ui/render.zig"], [c.target for c in found])

    def test_an_import_that_leaves_the_repository_fails_with_its_line(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp) / "repo"
            write_tree(root, {**ROOTS, "src/acp/server.zig": 'const std = @import("std");\nconst x = @import("../../../outside.zig");\n'})
            (pathlib.Path(tmp) / "outside.zig").write_text("", encoding="utf-8")
            with self.assertRaises(check_libfx_boundary.CheckError):
                check_libfx_boundary.crossings(root)
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("src/acp/server.zig:2 imports ../../../outside.zig, which is outside the repository", stderr.getvalue())

    def test_a_link_s_imports_are_read_from_the_link_s_folder_as_zig_reads_them(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    **ROOTS,
                    "src/acp/server.zig": 'const link = @import("link.zig");\n',
                    "src/core/config/real.zig": 'pub const ui = @import("../ui/render.zig");\n',
                    "src/ui/render.zig": "",
                },
            )
            os.symlink("../core/config/real.zig", root / "src/acp/link.zig")
            found = check_libfx_boundary.crossings(root)
        self.assertEqual([("src/acp/link.zig", 1, "src/ui/render.zig")], [(c.source, c.line, c.target) for c in found])

    def test_a_link_to_a_banned_file_counts_as_that_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**ROOTS, "src/acp/server.zig": 'const shown = @import("shown.zig");\n', "src/ui/render.zig": ""})
            os.symlink("../ui/render.zig", root / "src/acp/shown.zig")
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("src/acp/server.zig:1 imports src/acp/shown.zig, a link to src/ui/render.zig", stderr.getvalue())

    def test_an_escape_out_of_unicode_range_reads_as_written_and_raises_nothing(self) -> None:
        text = 'const a = @import("\\u{110000}.zig");\nconst n = @import("\\u{FFFFFFFFFF}");\nconst b = @import("b.zig");\n'
        self.assertEqual(
            [(1, "\\u{110000}.zig"), (2, "\\u{FFFFFFFFFF}"), (3, "b.zig")],
            check_libfx_boundary.import_paths(text),
        )

    def test_hex_escapes_are_bytes_as_zig_reads_them(self) -> None:
        self.assertEqual([(1, "\u00e9.zig")], check_libfx_boundary.import_paths('const e = @import("\\xc3\\xa9.zig");\n'))

    def test_escapes_zig_rejects_read_as_written(self) -> None:
        cases = {
            '"\\xZZ.zig"': "\\xZZ.zig",
            '"a\\x"': "a\\x",
            '"\\u{D800}.zig"': "\\u{D800}.zig",
            '"\\u{DFFF}.zig"': "\\u{DFFF}.zig",
        }
        for literal, path in cases.items():
            with self.subTest(literal):
                self.assertEqual([(1, path)], check_libfx_boundary.import_paths("const a = @import(" + literal + ");\n"))

    def test_a_hex_escape_that_is_not_utf8_keeps_its_byte(self) -> None:
        [(line, path)] = check_libfx_boundary.import_paths('const a = @import("\\xff.zig");\n')
        self.assertEqual((1, b"\xff.zig"), (line, os.fsencode(path)))

    def test_an_unclosed_string_hides_no_import_on_a_later_line(self) -> None:
        for opener in ('"abc\\', '"abc', "'\\", "@\"abc"):
            with self.subTest(opener=opener):
                text = "const s = " + opener + '\nconst b = @import("b.zig");\n'
                self.assertEqual([(2, "b.zig")], check_libfx_boundary.import_paths(text))

    def test_reading_is_linear_on_unclosed_quotes(self) -> None:
        # One line of 50,000 unclosed quote pairs. A pattern that retries from
        # every quote in the line takes many seconds, so one generous bound
        # catches that without flaking on a busy CI runner.
        cases = {
            "unclosed double quotes": '"\\' * 50_000 + "\n",
            "a single quote before each double quote": "'\"\\" * 50_000 + "\n",
            "quoted names": '@"' * 50_000 + "\n",
        }
        for label, text in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                check_libfx_boundary.import_paths(text)
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 2.0, f"{label} took {elapsed:.2f} s")

    def test_reading_is_linear_on_a_long_gap_after_an_import_path(self) -> None:
        # An import call that never closes, with a long gap after its path.
        # Two gaps side by side, one before and one after an optional comma,
        # can split that gap in every way, which is quadratic: many seconds at
        # these sizes, and far under the bound when read in one pass.
        cases = {
            "spaces": '@import("a.zig"' + " " * 40_000 + "x\n",
            "line comments": '@import("a.zig"' + "//\n" * 20_000 + "x\n",
            "spaces after a comma": '@import("a.zig",' + " " * 20_000 + "x\n",
        }
        for label, text in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                self.assertEqual([], check_libfx_boundary.import_paths(text))
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 2.0, f"{label} took {elapsed:.2f} s")

    def test_a_gap_and_a_trailing_comma_still_close_an_import(self) -> None:
        text = 'const a = @import( // a\n    "a.zig" // b\n    ,\n    // c\n);\nconst b = @import("b.zig" , );\n'
        self.assertEqual([(1, "a.zig"), (6, "b.zig")], check_libfx_boundary.import_paths(text))

    def test_a_carriage_return_alone_does_not_start_a_line_as_zig_reads_it(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const a = 1;\rconst ui = @import("../ui/render.zig");\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual([1], [c.line for c in found])

    def test_a_file_that_is_not_utf8_or_cannot_be_read_fails_with_the_reason(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, ROOTS)
            (root / "src/acp").mkdir(parents=True)
            (root / "src/acp/server.zig").write_bytes(b"const a = \xff;\n")
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("libfx boundary check: src/acp/server.zig is not UTF-8", stderr.getvalue())
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(check_libfx_boundary.CheckError, "src/wasm_core_main.zig cannot be read"):
                check_libfx_boundary.crossings(pathlib.Path(tmp))

    def test_a_banned_file_is_not_followed_further(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const app = @import("../core/app/app.zig");\n',
                "src/core/app/app.zig": 'const ui = @import("../../ui/render.zig");\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual(["src/core/app/app.zig"], [c.target for c in found])

    def test_an_import_cycle_ends(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const a = @import("a.zig");\n',
                "src/acp/a.zig": 'const server = @import("server.zig");\n',
            }
        )
        self.assertEqual([], found)

    def test_main_prints_each_crossing_and_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    **ROOTS,
                    "src/acp/server.zig": 'const app = @import("../core/app/app.zig");\n',
                    "src/core/app/app.zig": "",
                },
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("src/acp/server.zig:1 imports src/core/app/app.zig", stderr.getvalue())
        self.assertIn("reached by src/wasm_core_main.zig -> src/acp/server.zig", stderr.getvalue())

    def test_this_repository_keeps_libfx_out_of_the_terminal_app(self) -> None:
        self.assertEqual([], check_libfx_boundary.crossings(REPO_ROOT))


if __name__ == "__main__":
    unittest.main()
