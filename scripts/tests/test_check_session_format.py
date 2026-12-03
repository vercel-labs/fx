"""Tests for scripts/check_session_format.py on small source trees."""

from __future__ import annotations

import io
import os
import pathlib
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

from scripts import check_session_format


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


def run_check(root: pathlib.Path) -> tuple[int, str, str]:
    out, err = io.StringIO(), io.StringIO()
    old = os.getcwd()
    os.chdir(root)
    try:
        with redirect_stdout(out), redirect_stderr(err):
            code = check_session_format.main()
    finally:
        os.chdir(old)
    return code, out.getvalue(), err.getvalue()


class CheckSessionFormatTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_format_files_that_use_only_the_socket_pass(self) -> None:
        write_tree(
            self.root,
            {
                "src/libfx/session_manager/log.zig": 'const storage = @import("storage_socket.zig");\n',
                "src/libfx/session_manager/storage_socket.zig": 'const std = @import("std");\n',
                "src/core/session_storage/storage.zig": 'const sm = @import("session_manager");\n',
                "src/libfx/session/session_adapter.zig": 'const host = @import("../../core/session_storage/storage.zig");\n',
            },
        )
        code, out, err = run_check(self.root)
        self.assertEqual(0, code, err)
        self.assertIn("only through the storage socket", out)

    def test_each_import_of_a_host_storage_file_is_named_with_its_edges(self) -> None:
        write_tree(
            self.root,
            {
                "src/libfx/session_manager/storage.zig": 'const std = @import("std");\n',
                "src/libfx/session_manager/lock_wait.zig": 'const std = @import("std");\n',
                "src/libfx/session_manager/log.zig": (
                    'const storage = @import("storage.zig");\n'
                    '// @import("lock_wait.zig") in a comment does not count\n'
                    'test { _ = @import("storage.zig"); }\n'
                ),
                "src/libfx/session_manager/session.zig": 'const lock_wait = @import("lock_wait.zig");\n',
            },
        )
        code, _, err = run_check(self.root)
        self.assertEqual(1, code)
        self.assertIn("src/libfx/session_manager/log.zig:1: imports host storage src/libfx/session_manager/storage.zig", err)
        self.assertIn("src/libfx/session_manager/log.zig:3: imports host storage src/libfx/session_manager/storage.zig", err)
        self.assertIn("src/libfx/session_manager/session.zig:1: imports host storage src/libfx/session_manager/lock_wait.zig", err)
        self.assertNotIn("log.zig:2", err)
        self.assertIn("3 imports in 2 edges", err)
        self.assertIn("src/libfx/session_manager/storage.zig: a host storage file in the format folder", err)

    def test_a_path_into_the_host_storage_folder_crosses(self) -> None:
        write_tree(
            self.root,
            {
                "src/libfx/session_manager/api.zig": 'const disk = @import("../../core/session_storage/disk.zig");\n',
                "src/core/session_storage/disk.zig": 'const std = @import("std");\n',
            },
        )
        code, _, err = run_check(self.root)
        self.assertEqual(1, code)
        self.assertIn("api.zig:1: imports host storage src/core/session_storage/disk.zig", err)


if __name__ == "__main__":
    unittest.main()
