"""Checks scripts/shared_module_imports.py, which turns each path import of a
src/core/shared/ file from outside that folder into the shared module's
name."""

from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile
import unittest

from scripts import shared_module_imports as rewrite

ROOT = pathlib.Path(__file__).resolve().parents[2]


def write(root: pathlib.Path, rel: str, text: str) -> None:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def fake_repo(root: pathlib.Path) -> None:
    write(
        root,
        "src/core/shared/shared.zig",
        'pub const types = @import("types.zig");\npub const io = @import("io.zig");\n',
    )
    write(root, "src/core/shared/types.zig", 'const io = @import("io.zig");\npub const Kind = enum { a };\n')
    write(root, "src/core/shared/io.zig", "pub fn read() void {}\n")


class SharedModuleImportsTests(unittest.TestCase):
    def test_each_path_import_of_a_shared_file_takes_the_module_name(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_repo(root)
            write(
                root,
                "src/core/app/app.zig",
                'const types = @import("../shared/types.zig");\n'
                'const Kind = @import("../shared/types.zig").Kind;\n'
                'const other = @import("other.zig");\n'
                '// Reads `@import("../shared/io.zig")` in a comment.\n'
                'const text = "@import(\\"../shared/io.zig\\")";\n',
            )
            write(root, "src/main.zig", 'const io = @import("core/shared/io.zig");\n')
            changed = rewrite.rewrite_tree(root)
            self.assertEqual({"src/core/app/app.zig": 2, "src/main.zig": 1}, changed)
            self.assertEqual(
                'const types = @import("shared").types;\n'
                'const Kind = @import("shared").types.Kind;\n'
                'const other = @import("other.zig");\n'
                '// Reads `@import("../shared/io.zig")` in a comment.\n'
                'const text = "@import(\\"../shared/io.zig\\")";\n',
                (root / "src/core/app/app.zig").read_text(encoding="utf-8"),
            )
            self.assertEqual('const io = @import("shared").io;\n', (root / "src/main.zig").read_text(encoding="utf-8"))
            # The files inside the folder keep their path imports.
            self.assertEqual(
                'const io = @import("io.zig");\npub const Kind = enum { a };\n',
                (root / "src/core/shared/types.zig").read_text(encoding="utf-8"),
            )

    def test_a_second_run_changes_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_repo(root)
            write(root, "src/main.zig", 'const io = @import("core/shared/io.zig");\n')
            rewrite.rewrite_tree(root)
            self.assertEqual({}, rewrite.rewrite_tree(root))

    def test_the_unit_test_list_is_left_to_its_own_writer(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_repo(root)
            listed = 'test {\n    _ = @import("core/shared/io.zig");\n}\n'
            write(root, "src/unit_test_files.zig", listed)
            self.assertEqual({}, rewrite.rewrite_tree(root))
            self.assertEqual(listed, (root / "src/unit_test_files.zig").read_text(encoding="utf-8"))

    def test_a_file_the_root_does_not_name_is_an_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_repo(root)
            write(root, "src/core/shared/extra.zig", "pub fn run() void {}\n")
            write(root, "src/main.zig", 'const extra = @import("core/shared/extra.zig");\n')
            with self.assertRaises(rewrite.RewriteError) as raised:
                rewrite.rewrite_tree(root)
            self.assertIn("extra", str(raised.exception))
            self.assertIn("src/core/shared/shared.zig", str(raised.exception))

    def test_an_import_form_it_cannot_rewrite_is_an_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_repo(root)
            write(root, "src/main.zig", 'const io = @import // split\n    ("core/shared/io.zig");\n')
            with self.assertRaises(rewrite.RewriteError) as raised:
                rewrite.rewrite_tree(root)
            self.assertIn("src/main.zig:1", str(raised.exception))

    def test_check_mode_changes_nothing_and_fails_while_imports_are_left(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_repo(root)
            before = 'const io = @import("core/shared/io.zig");\n'
            write(root, "src/main.zig", before)
            run = subprocess.run(
                [sys.executable, "-m", "scripts.shared_module_imports", "--repo", str(root), "--check"],
                cwd=ROOT,
                capture_output=True,
                text=True,
            )
            self.assertEqual(1, run.returncode, run.stderr)
            self.assertIn("src/main.zig", run.stdout)
            self.assertEqual(before, (root / "src/main.zig").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
