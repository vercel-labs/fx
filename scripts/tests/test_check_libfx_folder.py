"""Tests for scripts/check_libfx_folder.py on small fixture trees."""

from __future__ import annotations

import io
import pathlib
import tempfile
import unittest
from contextlib import redirect_stderr

from scripts import check_libfx_folder

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]

PENDING = "# engine folders not moved yet\nsrc/core/agent/\n!src/core/agent/screen/\nsrc/core/shared/\n"
BASE = {
    "src/libfx/lib.zig": (
        'const std = @import("std");\n'
        'const options = @import("build_options");\n'
        'const socket = @import("socket.zig");\n'
        'const recovery = @import("recovery/recovery.zig");\n'
        'const agent = @import("../core/agent/agent_runtime.zig");\n'
        'const io = @import("../core/shared/io.zig");\n'
        '// const config = @import("../core/config/config.zig");\n'
    ),
    "src/libfx/socket.zig": "",
    "src/libfx/recovery/recovery.zig": 'const own = @import("own.zig");\n',
    "src/libfx/recovery/own.zig": "",
    "src/core/agent/agent_runtime.zig": "",
    "src/core/agent/screen/card.zig": "",
    "src/core/shared/io.zig": "",
    "src/core/config/config.zig": "",
    "scripts/libfx-folder-pending.txt": PENDING,
    "scripts/libfx-folder-baseline.txt": "",
}


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


class CheckLibfxFolderTests(unittest.TestCase):
    def run_check(
        self, files: dict[str, str], *args: str, still_allowed: dict[str, str] | None = None
    ) -> tuple[int, str, pathlib.Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = pathlib.Path(tmp.name)
        write_tree(root, {**BASE, **files})
        err = io.StringIO()
        with redirect_stderr(err):
            code = check_libfx_folder.main(["--repo", str(root), *args], still_allowed=still_allowed or {})
        return code, err.getvalue(), root

    def test_imports_of_libfx_and_of_engine_folders_not_moved_yet_pass(self) -> None:
        code, err, _ = self.run_check({})
        self.assertEqual(0, code, err)

    def test_a_planted_import_of_a_host_file_fails(self) -> None:
        code, err, _ = self.run_check({"src/libfx/socket.zig": 'const config = @import("../core/config/config.zig");\n'})
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:1 imports src/core/config/config.zig", err)

    def test_a_baseline_line_allows_a_host_import(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/libfx/socket.zig": 'const config = @import("../core/config/config.zig");\n',
                "scripts/libfx-folder-baseline.txt": "# edges\nsrc/libfx/socket.zig -> src/core/config/config.zig\n",
            }
        )
        self.assertEqual(0, code, err)

    def test_a_planted_baseline_line_with_no_import_fails(self) -> None:
        code, err, _ = self.run_check({"scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/core/config/config.zig\n"})
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig -> src/core/config/config.zig", err)
        self.assertIn("--write-baseline", err)

    def test_a_planted_allow_list_line_for_a_folder_that_is_gone_fails(self) -> None:
        code, err, _ = self.run_check({"scripts/libfx-folder-pending.txt": PENDING + "src/core/recovery/\n"})
        self.assertEqual(1, code)
        self.assertIn("src/core/recovery/", err)

    def test_a_planted_kept_line_outside_the_allow_list_fails(self) -> None:
        code, err, _ = self.run_check({"scripts/libfx-folder-pending.txt": PENDING + "!src/core/config/config.zig\n"})
        self.assertEqual(1, code)
        self.assertIn("!src/core/config/config.zig", err)

    def test_a_file_the_host_keeps_inside_an_engine_folder_is_a_host_import(self) -> None:
        code, err, _ = self.run_check(
            {"src/libfx/socket.zig": 'const highlight = @import("../core/agent/screen/card.zig");\n'}
        )
        self.assertEqual(1, code)
        self.assertIn("src/core/agent/screen/card.zig", err)

    def test_write_baseline_records_each_host_import_once(self) -> None:
        files = {
            "src/libfx/socket.zig": (
                'const config = @import("../core/config/config.zig");\n'
                'const again = @import("../core/config/config.zig");\n'
            )
        }
        code, err, root = self.run_check(files, "--write-baseline")
        self.assertEqual(0, code, err)
        lines = [
            line
            for line in (root / "scripts/libfx-folder-baseline.txt").read_text(encoding="utf-8").splitlines()
            if line and not line.startswith("#")
        ]
        self.assertEqual(["src/libfx/socket.zig -> src/core/config/config.zig"], lines)
        err_buffer = io.StringIO()
        with redirect_stderr(err_buffer):
            self.assertEqual(0, check_libfx_folder.main(["--repo", str(root)], still_allowed={}))

    def test_a_planted_product_import_of_fx_s_pack_fails_even_with_a_baseline_line(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/builtins/tools.zig": "",
                "src/libfx/socket.zig": 'const pack = @import("../builtins/tools.zig");\n',
                "scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/builtins/tools.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:1 imports src/builtins/tools.zig", err)
        self.assertIn("src/builtins/", err)

    def test_a_planted_import_of_the_workspace_folder_fails_even_with_a_baseline_line(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/core/workspace/pathing.zig": "",
                "src/libfx/socket.zig": 'const pathing = @import("../core/workspace/pathing.zig");\n',
                "scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/core/workspace/pathing.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:1 imports src/core/workspace/pathing.zig", err)
        self.assertIn("workspace socket", err)

    def test_test_code_may_not_import_the_workspace_folder_either(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/core/workspace/pathing.zig": "",
                "src/libfx/socket.zig": 'test "a path" {\n    _ = @import("../core/workspace/pathing.zig");\n}\n',
                "scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/core/workspace/pathing.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:2 imports src/core/workspace/pathing.zig", err)

    def test_a_still_allowed_pair_of_the_workspace_folder_passes(self) -> None:
        pair = "src/libfx/socket.zig -> src/core/workspace/pathing.zig"
        code, err, _ = self.run_check(
            {
                "src/core/workspace/pathing.zig": "",
                "src/libfx/socket.zig": 'const pathing = @import("../core/workspace/pathing.zig");\n',
                "scripts/libfx-folder-baseline.txt": f"{pair}\n",
            },
            still_allowed={pair: "L18c-2"},
        )
        self.assertEqual(0, code, err)

    def test_a_still_allowed_pair_whose_import_is_gone_fails(self) -> None:
        pair = "src/libfx/socket.zig -> src/core/workspace/pathing.zig"
        code, err, _ = self.run_check({"src/core/workspace/pathing.zig": ""}, still_allowed={pair: "L18c-2"})
        self.assertEqual(1, code)
        self.assertIn("CLOSED_STILL_ALLOWED", err)
        self.assertIn(pair, err)

    def test_the_workspace_folder_s_allow_list_only_shrinks(self) -> None:
        # L18d removed the last pair: no libfx file imports the workspace
        # folder, and adding a pair changes this test.
        workspace = [pair for pair in check_libfx_folder.CLOSED_STILL_ALLOWED if " -> src/core/workspace/" in pair]
        self.assertLessEqual(len(workspace), 0)

    def test_no_pair_stays_on_the_profile_folders_allow_list(self) -> None:
        # L18e: the engine reads agent profiles only through the profiles
        # socket, so no libfx file imports a profile folder.
        profile_folders = tuple(folder for folder in check_libfx_folder.CLOSED if "/profiles/" in folder)
        profiles = [pair for pair in check_libfx_folder.CLOSED_STILL_ALLOWED if pair.split(" -> ")[1].startswith(profile_folders)]
        self.assertEqual([], profiles)

    def test_no_pair_stays_on_the_mcp_engine_folder_s_allow_list(self) -> None:
        # L18f: the MCP core gets its trace writer from its owner and its
        # elicitation URL rule from libfx, so no libfx file imports src/mcp/.
        engine = [pair for pair in check_libfx_folder.CLOSED_STILL_ALLOWED if pair.split(" -> ")[1].startswith("src/mcp/")]
        self.assertEqual([], engine)

    def test_an_import_of_the_host_profile_loader_fails(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/host/profiles/profile_loader.zig": "",
                "src/libfx/subagent/authority.zig": 'const loader = @import("../../host/profiles/profile_loader.zig");\n',
                "scripts/libfx-folder-baseline.txt": "src/libfx/subagent/authority.zig -> src/host/profiles/profile_loader.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/subagent/authority.zig:1 imports src/host/profiles/profile_loader.zig", err)
        self.assertIn("profiles socket", err)

    def test_a_product_import_of_fx_s_pack_after_a_test_block_fails(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/builtins/tools.zig": "",
                "src/libfx/socket.zig": (
                    'test "a brace in a string } does not end the block" {\n'
                    '    _ = "{";\n'
                    "}\n"
                    'fn fuzzRegistry() void {\n'
                    '    const pack = @import("../builtins/tools.zig");\n'
                    "    _ = pack;\n"
                    "}\n"
                ),
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:5 imports src/builtins/tools.zig", err)

    def test_test_code_may_import_fx_s_pack_with_no_baseline_line(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/builtins/tools.zig": "",
                "src/builtins/gateway.zig": "",
                "src/libfx/socket.zig": (
                    "const builtin = @import(\"builtin\");\n"
                    "const test_builtin_tools = if (builtin.is_test)\n"
                    '    @import("../builtins/tools.zig")\n'
                    "else\n"
                    "    struct {};\n"
                    'const test_gateway = if (@import("builtin").is_test) @import("../builtins/gateway.zig").provider else {};\n'
                    'test "the pack fills the registry" {\n'
                    "    if (true) {\n"
                    '        const registry = @import("../builtins/tools.zig").registry;\n'
                    "        _ = registry;\n"
                    "    }\n"
                    "}\n"
                ),
                "src/libfx/agent/tests/flow.zig": 'const pack = @import("../../../builtins/tools.zig");\n',
                "src/libfx/agent/flow_tests.zig": 'const pack = @import("../../builtins/tools.zig");\n',
            }
        )
        self.assertEqual(0, code, err)

    def test_an_import_in_the_else_branch_of_is_test_is_product_code(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/builtins/tools.zig": "",
                "src/libfx/socket.zig": (
                    "const builtin = @import(\"builtin\");\n"
                    'const pack = if (builtin.is_test) struct {} else @import("../builtins/tools.zig");\n'
                ),
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:2 imports src/builtins/tools.zig", err)

    def test_write_baseline_records_no_import_of_fx_s_pack(self) -> None:
        files = {
            "src/builtins/tools.zig": "",
            "src/libfx/socket.zig": (
                'const config = @import("../core/config/config.zig");\n'
                'test "pack" {\n'
                '    _ = @import("../builtins/tools.zig");\n'
                "}\n"
            ),
        }
        code, err, root = self.run_check(files, "--write-baseline")
        self.assertEqual(0, code, err)
        lines = [
            line
            for line in (root / "scripts/libfx-folder-baseline.txt").read_text(encoding="utf-8").splitlines()
            if line and not line.startswith("#")
        ]
        self.assertEqual(["src/libfx/socket.zig -> src/core/config/config.zig"], lines)

    def test_a_planted_path_import_of_the_hooks_engine_fails_even_with_a_baseline_line(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/libfx/socket.zig": 'const hooks = @import("../hooks/hooks.zig");\n',
                "src/hooks/hooks.zig": "",
                "scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/hooks/hooks.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:1 imports src/hooks/hooks.zig", err)

    def test_a_planted_test_import_of_the_host_output_folder_fails_even_with_a_baseline_line(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/libfx/socket.zig": 'test "x" {\n    _ = @import("../core/output/full_transcript_metadata.zig");\n}\n',
                "src/core/output/full_transcript_metadata.zig": "",
                "scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/core/output/full_transcript_metadata.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:2 imports src/core/output/full_transcript_metadata.zig", err)

    def test_a_planted_test_import_of_the_host_image_folder_fails_even_with_a_baseline_line(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/libfx/socket.zig": 'test "x" {\n    _ = @import("../core/images/image_attachments.zig");\n}\n',
                "src/core/images/image_attachments.zig": "",
                "scripts/libfx-folder-baseline.txt": "src/libfx/socket.zig -> src/core/images/image_attachments.zig\n",
            }
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:2 imports src/core/images/image_attachments.zig", err)

    def test_a_planted_embed_of_a_host_file_fails(self) -> None:
        code, err, _ = self.run_check(
            {"src/libfx/socket.zig": 'test "x" {\n    _ = @embedFile("../core/config/config.zig");\n}\n'}
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:2 embeds src/core/config/config.zig", err)

    def test_an_embed_inside_libfx_passes(self) -> None:
        code, err, _ = self.run_check({"src/libfx/socket.zig": 'const own = @embedFile("recovery/own.zig");\n'})
        self.assertEqual(0, code, err)

    def test_a_planted_use_of_the_shared_theme_fails(self) -> None:
        code, err, _ = self.run_check({"src/libfx/socket.zig": 'const std = @import("std");\nconst theme = @import("shared").theme;\n'})
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:2 uses shared.theme", err)

    def test_a_use_of_the_shared_theme_through_the_module_s_const_fails_in_test_code_too(self) -> None:
        code, err, _ = self.run_check(
            {"src/libfx/socket.zig": 'const shared = @import("shared");\ntest "x" {\n    _ = shared.theme_retint;\n}\n'}
        )
        self.assertEqual(1, code)
        self.assertIn("src/libfx/socket.zig:3 uses shared.theme_retint", err)

    def test_other_names_of_shared_and_a_commented_theme_pass(self) -> None:
        code, err, _ = self.run_check(
            {
                "src/libfx/socket.zig": (
                    'const shared = @import("shared");\n'
                    'const text_utils = @import("shared").text_utils;\n'
                    'const themes = shared.themes_list;\n'
                    '// const theme = @import("shared").theme;\n'
                )
            }
        )
        self.assertEqual(0, code, err)

    def test_the_repository_passes(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            code = check_libfx_folder.main(["--repo", str(REPO_ROOT)])
        self.assertEqual(0, code, err.getvalue())


if __name__ == "__main__":
    unittest.main()
