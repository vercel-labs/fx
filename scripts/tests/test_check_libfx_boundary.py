"""Tests for scripts/check_libfx_boundary.py on small fixture trees."""

from __future__ import annotations

import io
import pathlib
import tempfile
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

    def direct(self, files: dict[str, str]) -> list[check_libfx_boundary.DirectImport]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**ROOTS, **files})
            return check_libfx_boundary.direct_imports(root)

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

    def test_the_cli_folder_is_banned_too(self) -> None:
        found = self.crossings(
            {
                "src/acp/server.zig": 'const acp_runner = @import("../core/cli/acp_runner.zig");\n',
                "src/core/cli/acp_runner.zig": "",
            }
        )
        self.assertEqual([("src/acp/server.zig", "src/core/cli/acp_runner.zig")], [(c.source, c.target) for c in found])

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

    def test_a_root_that_imports_an_engine_file_directly_fails(self) -> None:
        found = self.direct(
            {
                "src/wasm_core_main.zig": 'const provider_set = @import("core/gateway/provider_set.zig");\n',
                "src/core/gateway/provider_set.zig": "",
            }
        )
        self.assertEqual(
            [("src/wasm_core_main.zig", 1, "src/core/gateway/provider_set.zig")],
            [(breach.root, breach.line, breach.target) for breach in found],
        )

    def test_a_root_that_reaches_engine_files_through_lib_and_its_transports_passes(self) -> None:
        found = self.direct(
            {
                "src/wasm_core_main.zig": (
                    'const libfx = @import("libfx/lib.zig");\n'
                    'const acp = @import("acp/server.zig");\n'
                    'const stream = @import("gateway/host_stream_provider.zig");\n'
                    'const attachments = @import("core/hosts/js_host_attachments.zig");\n'
                ),
                "src/libfx/lib.zig": "",
                "src/acp/server.zig": "",
                "src/gateway/host_stream_provider.zig": "",
                "src/core/hosts/js_host_attachments.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_root_may_import_the_protocol_libfx_folder_directly(self) -> None:
        found = self.direct(
            {
                "src/napi_core_main.zig": 'const frame_writer = @import("protocol/libfx/writer.zig");\n',
                "src/protocol/libfx/writer.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_root_may_not_import_the_rest_of_the_protocol_directly(self) -> None:
        found = self.direct(
            {
                "src/napi_core_main.zig": 'const types = @import("protocol/acp/types.zig");\n',
                "src/protocol/acp/types.zig": "",
            }
        )
        self.assertEqual([("src/napi_core_main.zig", "src/protocol/acp/types.zig")], [(d.root, d.target) for d in found])

    def test_non_path_imports_and_the_napi_fetch_state_file_pass(self) -> None:
        found = self.direct(
            {
                "src/napi_core_main.zig": (
                    'const std = @import("std");\n'
                    'const build_options = @import("build_options");\n'
                    'const c = @import("node_api");\n'
                    'const session_manager = @import("session_manager");\n'
                    'const fetch_state = @import("napi_fetch_state.zig");\n'
                ),
                "src/napi_fetch_state.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_main_reports_a_direct_engine_import_and_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    **ROOTS,
                    "src/wasm_core_main.zig": 'const provider_set = @import("core/gateway/provider_set.zig");\n',
                    "src/core/gateway/provider_set.zig": "",
                },
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn(
            "src/wasm_core_main.zig:1 imports src/core/gateway/provider_set.zig directly; reach it through src/libfx/lib.zig",
            stderr.getvalue(),
        )

    def test_this_repository_keeps_libfx_out_of_the_terminal_app_and_the_cli(self) -> None:
        self.assertEqual([], check_libfx_boundary.crossings(REPO_ROOT))


if __name__ == "__main__":
    unittest.main()
