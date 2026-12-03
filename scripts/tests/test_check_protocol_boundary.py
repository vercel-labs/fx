"""Tests for scripts/check_protocol_boundary.py on small fixture trees."""

from __future__ import annotations

import io
import pathlib
import tempfile
import unittest
from contextlib import redirect_stderr

from scripts import check_protocol_boundary

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


class CheckProtocolBoundaryTests(unittest.TestCase):
    def reaches(self, files: dict[str, str]) -> list[check_protocol_boundary.Reach]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, files)
            return check_protocol_boundary.reaches(root)

    def test_std_builtin_and_each_other_pass(self) -> None:
        found = self.reaches(
            {
                "src/protocol/protocol.zig": 'pub const acp = @import("acp/types.zig");\npub const jsonrpc = @import("jsonrpc.zig");\n',
                "src/protocol/acp/types.zig": 'const std = @import("std");\nconst builtin = @import("builtin");\nconst jsonrpc = @import("../jsonrpc.zig");\n',
                "src/protocol/jsonrpc.zig": 'const std = @import("std");\n',
            }
        )
        self.assertEqual([], found)

    def test_an_fx_file_outside_the_folder_is_named_with_its_line(self) -> None:
        found = self.reaches(
            {
                "src/protocol/acp/types.zig": 'const std = @import("std");\nconst io_mod = @import("../../core/shared/io.zig");\n',
                "src/core/shared/io.zig": "",
            }
        )
        self.assertEqual(
            [check_protocol_boundary.Reach("src/protocol/acp/types.zig", 2, "src/core/shared/io.zig")],
            found,
        )

    def test_a_file_beside_the_folder_counts_even_when_its_name_starts_the_same(self) -> None:
        found = self.reaches(
            {
                "src/protocol/jsonrpc.zig": 'const other = @import("../protocol_extra/other.zig");\n',
                "src/protocol_extra/other.zig": "",
            }
        )
        self.assertEqual([("src/protocol/jsonrpc.zig", "src/protocol_extra/other.zig")], [(r.source, r.target) for r in found])

    def test_an_import_of_a_missing_file_counts_wherever_it_points(self) -> None:
        # A file moved into the folder keeps its old relative paths, which may
        # now point inside the folder at nothing.
        found = self.reaches(
            {
                "src/protocol/acp/types.zig": 'const std = @import("std");\nconst core_types = @import("../core/shared/types.zig");\nconst io_mod = @import("../../../core/io.zig");\n',
            }
        )
        self.assertEqual(
            [
                check_protocol_boundary.Reach("src/protocol/acp/types.zig", 2, "src/protocol/core/shared/types.zig", missing=True),
                check_protocol_boundary.Reach("src/protocol/acp/types.zig", 3, "core/io.zig", missing=True),
            ],
            found,
        )

    def test_main_names_a_missing_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {"src/protocol/jsonrpc.zig": 'const io_mod = @import("../core/shared/io.zig");\n'})
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_protocol_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("src/protocol/jsonrpc.zig:1 imports src/core/shared/io.zig, which does not exist", stderr.getvalue())

    def test_a_build_module_counts(self) -> None:
        found = self.reaches(
            {
                "src/protocol/acp/types.zig": 'const build_options = @import("build_options");\ntest {\n    _ = @import("fuzz_corpus");\n}\n',
            }
        )
        self.assertEqual(
            [
                check_protocol_boundary.Reach("src/protocol/acp/types.zig", 1, "build_options"),
                check_protocol_boundary.Reach("src/protocol/acp/types.zig", 3, "fuzz_corpus"),
            ],
            found,
        )

    def test_a_file_in_a_nested_folder_is_checked_too(self) -> None:
        found = self.reaches(
            {
                "src/protocol/spec/schemas.zig": 'const std = @import("std");\nconst types = @import("../../core/shared/types.zig");\n',
                "src/core/shared/types.zig": "",
            }
        )
        self.assertEqual([("src/protocol/spec/schemas.zig", 2)], [(r.source, r.line) for r in found])

    def test_an_import_zig_fmt_splits_over_lines_counts_at_its_first_line(self) -> None:
        found = self.reaches(
            {
                "src/protocol/jsonrpc.zig": 'const std = @import("std");\nconst io_mod = @import(\n    "../core/shared/io.zig",\n);\n',
                "src/core/shared/io.zig": "",
            }
        )
        self.assertEqual([("src/protocol/jsonrpc.zig", 2, "src/core/shared/io.zig")], [(r.source, r.line, r.target) for r in found])

    def test_an_import_path_with_string_escapes_counts(self) -> None:
        found = self.reaches(
            {
                "src/protocol/jsonrpc.zig": 'const io_mod = @import("../core/shared/\\x69o.zig");\n',
                "src/core/shared/io.zig": "",
            }
        )
        self.assertEqual(["src/core/shared/io.zig"], [r.target for r in found])

    def test_an_import_in_a_comment_or_a_multiline_string_does_not_count(self) -> None:
        found = self.reaches(
            {
                "src/protocol/jsonrpc.zig": (
                    "// const io_mod = @import(\"../core/shared/io.zig\");\n"
                    "const text =\n"
                    "    \\\\@import(\"build_options\")\n"
                    ";\n"
                ),
                "src/core/shared/io.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_files_outside_the_folder_are_not_checked(self) -> None:
        found = self.reaches(
            {
                "src/protocol/jsonrpc.zig": 'const std = @import("std");\n',
                "src/acp/server.zig": 'const io_mod = @import("../core/shared/io.zig");\nconst build_options = @import("build_options");\n',
                "src/core/shared/io.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_main_prints_each_import_that_reaches_out_and_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    "src/protocol/acp/types.zig": 'const std = @import("std");\nconst io_mod = @import("../../core/shared/io.zig");\nconst build_options = @import("build_options");\n',
                    "src/core/shared/io.zig": "",
                },
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_protocol_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("src/protocol/acp/types.zig:2 imports src/core/shared/io.zig", stderr.getvalue())
        self.assertIn("src/protocol/acp/types.zig:3 imports build_options", stderr.getvalue())

    def test_main_passes_a_clean_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {"src/protocol/jsonrpc.zig": 'const std = @import("std");\n'})
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_protocol_boundary.main(["--repo", str(root)])
        self.assertEqual(0, status)
        self.assertEqual("", stderr.getvalue())

    def test_libfx_files_may_import_the_front_door_and_the_protocol(self) -> None:
        found = self.reaches(
            {
                "src/protocol/libfx/prompt_line.zig": (
                    'const std = @import("std");\n'
                    'const builtin = @import("builtin");\n'
                    'const lib = @import("../../libfx/lib.zig");\n'
                    'const jsonrpc = @import("../jsonrpc.zig");\n'
                    'const steering = @import("libfx_steering.zig");\n'
                ),
                "src/protocol/libfx/libfx_steering.zig": 'const acp = @import("../acp/types.zig");\n',
                "src/protocol/acp/types.zig": "",
                "src/protocol/jsonrpc.zig": "",
                "src/libfx/lib.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_libfx_file_that_imports_an_engine_file_directly_is_named(self) -> None:
        found = self.reaches(
            {
                "src/protocol/libfx/fx_messages.zig": 'const lib = @import("../../libfx/lib.zig");\nconst io_mod = @import("../../core/shared/io.zig");\n',
                "src/libfx/lib.zig": "",
                "src/core/shared/io.zig": "",
            }
        )
        self.assertEqual(
            [check_protocol_boundary.Reach("src/protocol/libfx/fx_messages.zig", 2, "src/core/shared/io.zig")],
            found,
        )

    def test_a_libfx_file_that_imports_a_build_module_is_named(self) -> None:
        found = self.reaches(
            {"src/protocol/libfx/prompt_test_controls.zig": 'const build_options = @import("build_options");\n'}
        )
        self.assertEqual(
            [check_protocol_boundary.Reach("src/protocol/libfx/prompt_test_controls.zig", 1, "build_options")],
            found,
        )

    def test_a_libfx_file_that_imports_another_libfx_folder_file_counts(self) -> None:
        found = self.reaches(
            {
                "src/protocol/libfx/connection.zig": 'const engine = @import("../../libfx/engine.zig");\n',
                "src/libfx/lib.zig": "",
                "src/libfx/engine.zig": "",
            }
        )
        self.assertEqual(["src/libfx/engine.zig"], [r.target for r in found])

    def test_the_rest_of_the_protocol_never_imports_its_libfx_folder(self) -> None:
        found = self.reaches(
            {
                "src/protocol/protocol.zig": 'pub const libfx = @import("libfx/prompt_line.zig");\n',
                "src/protocol/acp/types.zig": 'const lib = @import("../../libfx/lib.zig");\n',
                "src/protocol/libfx/prompt_line.zig": "",
                "src/libfx/lib.zig": "",
            }
        )
        self.assertEqual(
            [
                check_protocol_boundary.Reach("src/protocol/acp/types.zig", 1, "src/libfx/lib.zig"),
                check_protocol_boundary.Reach("src/protocol/protocol.zig", 1, "src/protocol/libfx/prompt_line.zig"),
            ],
            found,
        )

    def test_the_front_door_that_imports_the_libfx_folder_is_named_with_its_chain(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    "src/libfx/lib.zig": 'const tools = @import("../core/tooling/tool_dispatch.zig");\n',
                    "src/core/tooling/tool_dispatch.zig": 'const std = @import("std");\nconst acp = @import("../../acp/server.zig");\n',
                    "src/acp/server.zig": 'const prompt_line = @import("../protocol/libfx/prompt_line.zig");\n',
                    "src/protocol/libfx/prompt_line.zig": "",
                },
            )
            found = check_protocol_boundary.front_door_reaches(root)
        self.assertEqual(
            [
                check_protocol_boundary.FrontDoorReach(
                    source="src/acp/server.zig",
                    line=1,
                    target="src/protocol/libfx/prompt_line.zig",
                    chain=("src/libfx/lib.zig", "src/core/tooling/tool_dispatch.zig", "src/acp/server.zig"),
                )
            ],
            found,
        )

    def test_the_front_door_may_reach_the_rest_of_the_protocol(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    "src/libfx/lib.zig": 'const types = @import("../protocol/acp/types.zig");\n',
                    "src/protocol/acp/types.zig": 'const std = @import("std");\n',
                },
            )
            self.assertEqual([], check_protocol_boundary.front_door_reaches(root))

    def test_a_tree_without_the_front_door_has_nothing_to_follow(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {"src/protocol/jsonrpc.zig": 'const std = @import("std");\n'})
            self.assertEqual([], check_protocol_boundary.front_door_reaches(root))

    def test_main_names_each_rule_that_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    "src/protocol/libfx/fx_messages.zig": 'const io_mod = @import("../../core/shared/io.zig");\n',
                    "src/protocol/jsonrpc.zig": 'const steering = @import("libfx/fx_messages.zig");\n',
                    "src/core/shared/io.zig": "",
                    "src/libfx/lib.zig": 'const messages = @import("../protocol/libfx/fx_messages.zig");\n',
                },
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_protocol_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        text = stderr.getvalue()
        self.assertIn("src/protocol/libfx/ imports only src/libfx/lib.zig, src/protocol/, std and builtin:", text)
        self.assertIn("  src/protocol/libfx/fx_messages.zig:1 imports src/core/shared/io.zig", text)
        self.assertIn("  src/protocol/jsonrpc.zig:1 imports src/protocol/libfx/fx_messages.zig", text)
        self.assertIn("src/libfx/lib.zig never reaches src/protocol/libfx/, even through other files:", text)
        self.assertIn("  src/libfx/lib.zig:1 imports src/protocol/libfx/fx_messages.zig", text)

    def test_this_repository_keeps_the_protocol_to_itself(self) -> None:
        self.assertEqual([], check_protocol_boundary.reaches(REPO_ROOT))

    def test_this_repository_keeps_the_front_door_out_of_the_libfx_folder(self) -> None:
        self.assertEqual([], check_protocol_boundary.front_door_reaches(REPO_ROOT))


if __name__ == "__main__":
    unittest.main()
