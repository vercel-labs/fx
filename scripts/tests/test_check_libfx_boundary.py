"""Tests for scripts/check_libfx_boundary.py on small fixture trees."""

from __future__ import annotations

import io
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr

from scripts import check_libfx_boundary, zig_facts

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def write_tree(root: pathlib.Path, files: dict[str, str], banned: bool = True) -> None:
    """Writes `files` under `root`, with the check's banned folders, which
    `main` needs, unless `banned` is false."""
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")
    if banned:
        for folder in check_libfx_boundary.BANNED:
            (root / folder).mkdir(parents=True, exist_ok=True)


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

    def test_the_intercom_folder_is_banned_too(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const intercom = @import("../core/intercom/intercom.zig");\n',
                "src/core/intercom/intercom.zig": "",
            }
        )
        self.assertEqual([("src/acp/server.zig", "src/core/intercom/intercom.zig")], [(c.source, c.target) for c in found])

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
        # Zig parses this call but rejects it, since its operand is in
        # brackets and not a string literal: the check fails on it, as Zig
        # does, and never finds a path in the comment instead.
        with self.assertRaisesRegex(check_libfx_boundary.CheckError, r"src/acp/server.zig: Zig rejects the @import on line 1: it takes one string literal"):
            self.crossings(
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

    def test_a_carriage_return_alone_does_not_start_a_line_as_zig_reads_it(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const a = 1;\rconst ui = @import("../ui/render.zig");\n',
                "src/ui/render.zig": "",
            }
        )
        self.assertEqual([1], [c.line for c in found])

    def test_a_file_zig_cannot_parse_or_that_cannot_be_read_fails_with_the_reason(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, ROOTS)
            (root / "src/acp").mkdir(parents=True)
            (root / "src/acp/server.zig").write_bytes(b"const a = \xff;\n")
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("libfx boundary check: src/acp/server.zig: Zig cannot parse it: line 1: ", stderr.getvalue())
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(check_libfx_boundary.CheckError, "src/wasm_core_main.zig: cannot be read: FileNotFound"):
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

    def test_an_import_path_with_a_nul_byte_fails_with_its_line(self) -> None:
        # The file system raises ValueError for such a path or, on newer
        # Pythons, finds no such file, so the check must not skip the import.
        status, err = self.run_main({"src/acp/server.zig": 'const std = @import("std");\nconst x = @import("a\\x00b.zig");\n'})
        self.assertEqual(1, status)
        self.assertIn("src/acp/server.zig:2: an import path holds a NUL byte", err)

    def test_an_import_into_a_folder_link_loop_fails_with_its_line(self) -> None:
        # Python 3.12 raised RuntimeError with a traceback, and 3.14 skipped it.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**ROOTS, "src/acp/server.zig": 'const std = @import("std");\nconst x = @import("loopdir/x.zig");\n'})
            try:
                (root / "src" / "acp" / "loopdir").symlink_to("loopdir")
            except OSError:
                self.skipTest("this file system makes no links")
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("src/acp/server.zig:2 imports loopdir/x.zig, which cannot be read", stderr.getvalue())

    def test_a_root_or_an_import_that_is_not_a_regular_file_fails_with_its_name(self) -> None:
        # A named pipe as an entry point must not hang the check, and one as
        # an import, like a folder, must not be skipped.
        cases = {
            "a named pipe as an entry point": ("src/wasm_core_main.zig", os.mkfifo, "libfx boundary check: src/wasm_core_main.zig: is not a regular file"),
            "a named pipe as an import": ("src/acp/server.zig", os.mkfifo, "libfx boundary check: src/wasm_core_main.zig:1 imports acp/server.zig, which is not a regular file"),
            "a folder as an import": ("src/acp/server.zig", os.mkdir, "libfx boundary check: src/wasm_core_main.zig:1 imports acp/server.zig, which is not a regular file"),
        }
        # Built here, so each run below has only its own time limit.
        zig_facts.tool()
        for case, (path, make, message) in cases.items():
            with self.subTest(case), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                write_tree(root, {name: text for name, text in ROOTS.items() if name != path})
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                make(root / path)
                command = [sys.executable, "-B", "-m", "scripts.check_libfx_boundary", "--repo", str(root)]
                result = subprocess.run(command, cwd=REPO_ROOT, capture_output=True, text=True, timeout=60)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertEqual(message + "\n", result.stderr)

    def run_main(self, files: dict[str, str | bytes]) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**ROOTS, **{path: text for path, text in files.items() if isinstance(text, str)}})
            for path, data in files.items():
                if isinstance(data, bytes):
                    (root / path).parent.mkdir(parents=True, exist_ok=True)
                    (root / path).write_bytes(data)
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        return status, stderr.getvalue()

    def assert_printed_safely(self, err: str, *shown: str) -> None:
        for raw in ("\x1b", "\x07", "\x9b", "\udcff"):
            self.assertNotIn(raw, err)
        for text in shown:
            self.assertIn(text, err)

    def test_printed_paths_and_names_cannot_drive_the_terminal(self) -> None:
        # An import path is printed decoded, and a path comes from the
        # repository, so their control bytes and the bytes that are not UTF-8
        # are written as \xNN.
        status, err = self.run_main({"src/wasm_core_main.zig": 'const x = @import("../../\\x1b]52;c;aGk=\\x07.zig");\n'})
        self.assertEqual(1, status)
        self.assert_printed_safely(err, "imports ../../\\x1b]52;c;aGk=\\x07.zig, which is outside the repository")
        status, err = self.run_main({"src/wasm_core_main.zig": 'const x = @import("../../\\xff.zig");\n'})
        self.assertEqual(1, status)
        self.assert_printed_safely(err, "imports ../../\\xff.zig, which is outside the repository")
        status, err = self.run_main({
            "src/wasm_core_main.zig": 'const s = @import("acp/s\\x07.zig");\n',
            "src/acp/s\x07.zig": 'const u = @import("../ui/a\\x1b[2J.zig");\n',
            "src/ui/a\x1b[2J.zig": "",
        })
        self.assertEqual(1, status)
        self.assert_printed_safely(
            err,
            "src/acp/s\\x07.zig:1 imports src/ui/a\\x1b[2J.zig",
            "reached by src/wasm_core_main.zig -> src/acp/s\\x07.zig",
        )
        status, err = self.run_main({
            "src/wasm_core_main.zig": 'const s = @import("acp/s\\x07.zig");\n',
            "src/acp/s\x07.zig": b"\xff\n",
        })
        self.assertEqual(1, status)
        self.assert_printed_safely(err, "src/acp/s\\x07.zig: Zig cannot parse it: line 1: ")
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**ROOTS, "src/acp/server.zig": 'const l = @import("link.zig");\n', "src/ui/a\x1b[2J.zig": ""})
            os.symlink("../ui/a\x1b[2J.zig", root / "src/acp/link.zig")
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assert_printed_safely(stderr.getvalue(), "imports src/acp/link.zig, a link to src/ui/a\\x1b[2J.zig")

    def test_this_repository_keeps_libfx_out_of_the_terminal_app(self) -> None:
        self.assertEqual([], check_libfx_boundary.crossings(REPO_ROOT))

    def test_a_banned_folder_that_is_gone_is_named(self) -> None:
        for gone in check_libfx_boundary.BANNED:
            with self.subTest(gone=gone), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                write_tree(root, {**ROOTS, **{f"{folder}placeholder.zig": "" for folder in check_libfx_boundary.BANNED if folder != gone}}, banned=False)
                self.assertEqual([gone], check_libfx_boundary.missing_banned(root))
                # The script alone fails with the folder gone, too.
                stderr = io.StringIO()
                with redirect_stderr(stderr):
                    status = check_libfx_boundary.main(["--repo", str(root)])
                self.assertEqual(1, status)
                self.assertIn(f"libfx boundary check: {gone} is named in the check but is not a folder in the tree", stderr.getvalue())

    def test_a_banned_path_that_is_not_a_folder_is_named(self) -> None:
        first, *rest = check_libfx_boundary.BANNED
        for kind in ("a file", "a link to nothing", "a link loop"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                write_tree(root, {**ROOTS, **{f"{folder}placeholder.zig": "" for folder in rest}}, banned=False)
                path = root / first.rstrip("/")
                path.parent.mkdir(parents=True, exist_ok=True)
                if kind == "a file":
                    path.write_text("")
                elif kind == "a link to nothing":
                    path.symlink_to(root / "nowhere")
                else:
                    path.symlink_to(path)
                self.assertEqual([first], check_libfx_boundary.missing_banned(root))
                stderr = io.StringIO()
                with redirect_stderr(stderr):
                    status = check_libfx_boundary.main(["--repo", str(root)])
                self.assertEqual(1, status)
                self.assertEqual(f"libfx boundary check: {first} is named in the check but is not a folder in the tree\n", stderr.getvalue())

    def test_every_banned_folder_that_is_gone_is_named_at_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, ROOTS, banned=False)
            self.assertEqual(list(check_libfx_boundary.BANNED), check_libfx_boundary.missing_banned(root))
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
            self.assertEqual(1, status)
            names = " and ".join(check_libfx_boundary.BANNED)
            self.assertEqual(f"libfx boundary check: {names} are named in the check but are not folders in the tree\n", stderr.getvalue())

    def test_this_repository_holds_every_banned_folder(self) -> None:
        # A banned folder that moves leaves the check nothing to guard, so it
        # would pass. CI runs this test after the check.
        self.assertEqual([], check_libfx_boundary.missing_banned(REPO_ROOT))


if __name__ == "__main__":
    unittest.main()
