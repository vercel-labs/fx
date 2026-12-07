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

    def test_a_planted_reach_of_the_review_recorder_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    **ROOTS,
                    "src/acp/server.zig": 'const reviewer = @import("../host/permissions/auto_classifier.zig");\n',
                    "src/host/permissions/auto_classifier.zig": 'const record = @import("review_record.zig");\n',
                    "src/host/permissions/review_record.zig": "",
                },
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root)])
        self.assertEqual(1, status)
        self.assertIn("may not reach fx's host-only files", stderr.getvalue())
        self.assertIn("src/host/permissions/auto_classifier.zig:1 imports src/host/permissions/review_record.zig", stderr.getvalue())
        self.assertIn(
            "reached by src/wasm_core_main.zig -> src/acp/server.zig -> src/host/permissions/auto_classifier.zig",
            stderr.getvalue(),
        )

    def test_the_reviewer_without_the_recorder_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    **ROOTS,
                    "src/acp/server.zig": 'const reviewer = @import("../host/permissions/auto_classifier.zig");\n',
                    "src/host/permissions/auto_classifier.zig": 'const std = @import("std");\n',
                    "src/host/permissions/review_record.zig": 'const reviewer = @import("auto_classifier.zig");\n',
                },
            )
            self.assertEqual(0, check_libfx_boundary.main(["--repo", str(root)]))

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

    def test_a_root_may_import_fx_s_pack_directly(self) -> None:
        found = self.direct(
            {
                "src/wasm_core_main.zig": (
                    'const builtin_modes = @import("builtins/modes.zig");\n'
                    'const builtin_gateway = @import("builtins/gateway.zig");\n'
                ),
                "src/builtins/modes.zig": "",
                "src/builtins/gateway.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_root_may_import_the_wasm_panic_handler_directly(self) -> None:
        found = self.direct(
            {
                "src/wasm_core_main.zig": 'pub const panic = @import("core/hosts/wasm_panic.zig").panic;\n',
                "src/core/hosts/wasm_panic.zig": "",
            }
        )
        self.assertEqual([], found)

    def test_a_root_may_not_import_the_rest_of_the_hosts_folder_directly(self) -> None:
        found = self.direct(
            {
                "src/wasm_core_main.zig": 'const native = @import("core/hosts/native.zig");\n',
                "src/core/hosts/native.zig": "",
            }
        )
        self.assertEqual(1, len(found), found)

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


class HostThroughLibTests(unittest.TestCase):
    """The host (src/main.zig, src/core/app/, src/core/cli/) reaches libfx's engine only through lib.zig."""

    def report(self, files: dict[str, str], baseline: str = "", closed: tuple[str, ...] = ()) -> check_libfx_boundary.HostReport:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(root, {**files, check_libfx_boundary.HOST_BASELINE: baseline})
            return check_libfx_boundary.host_report(root, closed)

    def test_a_host_file_that_reaches_the_engine_through_lib_passes(self) -> None:
        found = self.report(
            {
                "src/core/app/a.zig": 'const libfx = @import("../../libfx/lib.zig");\n',
                "src/libfx/lib.zig": 'pub const agent_runtime = @import("agent/agent_runtime.zig");\n',
                "src/libfx/agent/agent_runtime.zig": "",
            }
        )
        self.assertEqual(([], [], []), (found.new, found.stale, found.closed))

    def test_a_new_direct_engine_import_from_the_host_fails(self) -> None:
        found = self.report(
            {
                "src/core/app/a.zig": 'const std = @import("std");\nconst worker = @import("../../libfx/agent/worker_runtime.zig");\n',
                "src/libfx/agent/worker_runtime.zig": "",
            }
        )
        self.assertEqual(
            [("src/core/app/a.zig", 2, "src/libfx/agent/worker_runtime.zig", "agent and worker")],
            [(e.source, e.line, e.target, e.area) for e in found.new],
        )

    def test_a_direct_import_in_the_baseline_passes(self) -> None:
        found = self.report(
            {"src/core/cli/b.zig": 'const s = @import("../../libfx/session/session.zig");\n', "src/libfx/session/session.zig": ""},
            baseline="src/core/cli/b.zig -> src/libfx/session/session.zig\n",
        )
        self.assertEqual(([], [], []), (found.new, found.stale, found.closed))

    def test_a_stale_baseline_line_fails(self) -> None:
        found = self.report(
            {"src/core/cli/b.zig": 'const std = @import("std");\n'},
            baseline="# The host's direct engine imports.\nsrc/core/cli/b.zig -> src/libfx/session/session.zig\n",
        )
        self.assertEqual([("src/core/cli/b.zig", "src/libfx/session/session.zig")], found.stale)
        self.assertEqual([], found.new)

    def test_a_second_import_of_a_baselined_pair_fails(self) -> None:
        found = self.report(
            {
                "src/main.zig": 'const a = @import("libfx/skills/skill_runtime.zig");\ntest "x" {\n    _ = @import("libfx/skills/skill_runtime.zig");\n}\n',
                "src/libfx/skills/skill_runtime.zig": "",
            },
            baseline="src/main.zig -> src/libfx/skills/skill_runtime.zig\n",
        )
        self.assertEqual([("src/main.zig", 3)], [(e.source, e.line) for e in found.new])

    def test_an_import_into_a_closed_area_fails_even_in_the_baseline(self) -> None:
        found = self.report(
            {"src/core/app/c.zig": 'const compactor = @import("../../libfx/compactor/compactor.zig");\n', "src/libfx/compactor/compactor.zig": ""},
            baseline="src/core/app/c.zig -> src/libfx/compactor/compactor.zig\n",
            closed=("compactor",),
        )
        self.assertEqual([("src/core/app/c.zig", "compactor")], [(e.source, e.area) for e in found.closed])
        self.assertEqual([], found.new)

    def test_each_area_the_plan_sends_to_libfx_counts(self) -> None:
        targets = {
            "src/libfx/agent/worker_runtime.zig": "agent and worker",
            "src/libfx/session/session.zig": "session",
            "src/libfx/compactor/compactor.zig": "compactor",
            "src/libfx/subagent/authority.zig": "subagent",
            "src/libfx/skills/skill_runtime.zig": "skills",
            "src/libfx/mcp/mcp_contract.zig": "MCP core",
            "src/libfx/tools/tool_dispatch.zig": "tool runner",
            "src/libfx/permissions/permissions.zig": "permissions",
        }
        files = {path: "" for path in targets}
        files["src/main.zig"] = "".join(f'const x{i} = @import("{path[4:]}");\n' for i, path in enumerate(targets))
        found = self.report(files)
        self.assertEqual(sorted(targets.items()), sorted((e.target, e.area) for e in found.new))

    def test_the_tui_bound_files_the_host_kept_files_and_other_folders_do_not_count(self) -> None:
        found = self.report(
            {
                "src/core/app/d.zig": (
                    'const a = @import("../../host/agent/assistant_presentation.zig");\n'
                    'const b = @import("../../ui/agent/code_highlight.zig");\n'
                    'const c = @import("../../ui/permissions/approval_prompt.zig");\n'
                    'const d = @import("../../host/tools/tool_admission.zig");\n'
                    'const e = @import("../../host/tools/file_mutation_contract.zig");\n'
                    'const f = @import("../../host/permissions/auto_classifier.zig");\n'
                    'const g = @import("../config/config.zig");\n'
                ),
                "src/host/agent/assistant_presentation.zig": "",
                "src/ui/agent/code_highlight.zig": "",
                "src/ui/permissions/approval_prompt.zig": "",
                "src/host/tools/tool_admission.zig": "",
                "src/host/tools/file_mutation_contract.zig": "",
                "src/host/permissions/auto_classifier.zig": "",
                "src/core/config/config.zig": "",
                "src/ui/render.zig": 'const w = @import("../core/agent/worker_runtime.zig");\n',
                "src/libfx/agent/worker_runtime.zig": "",
            }
        )
        self.assertEqual(([], [], []), (found.new, found.stale, found.closed))

    def test_main_reports_a_new_import_a_stale_line_and_a_closed_area_and_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    **ROOTS,
                    "src/acp/server.zig": "",
                    "src/core/app/a.zig": 'const w = @import("../../libfx/agent/worker_runtime.zig");\nconst c = @import("../../libfx/compactor/compactor.zig");\n',
                    "src/libfx/agent/worker_runtime.zig": "",
                    "src/libfx/compactor/compactor.zig": "",
                    check_libfx_boundary.HOST_BASELINE: "src/core/app/a.zig -> src/libfx/compactor/compactor.zig\nsrc/main.zig -> src/libfx/session/session.zig\n",
                },
            )
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                status = check_libfx_boundary.main(["--repo", str(root), "--closed", "compactor"])
        self.assertEqual(1, status)
        text = stderr.getvalue()
        self.assertIn("src/core/app/a.zig:1 imports src/libfx/agent/worker_runtime.zig directly (agent and worker); reach it through src/libfx/lib.zig", text)
        self.assertIn("src/main.zig -> src/libfx/session/session.zig is in the baseline but no longer imported; remove the line", text)
        self.assertIn("src/core/app/a.zig:2 imports src/libfx/compactor/compactor.zig, in a closed area (compactor)", text)

    def test_write_baseline_lists_each_open_direct_import_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_tree(
                root,
                {
                    "src/main.zig": 'const a = @import("libfx/skills/skill_runtime.zig");\nconst b = @import("libfx/compactor/compactor.zig");\n',
                    "src/libfx/skills/skill_runtime.zig": "",
                    "src/libfx/compactor/compactor.zig": "",
                },
            )
            check_libfx_boundary.write_host_baseline(root, ("compactor",))
            text = (root / check_libfx_boundary.HOST_BASELINE).read_text(encoding="utf-8")
        self.assertEqual(["src/main.zig -> src/libfx/skills/skill_runtime.zig"], [line for line in text.splitlines() if line and not line.startswith("#")])

    def test_this_repository_matches_its_host_baseline(self) -> None:
        found = check_libfx_boundary.host_report(REPO_ROOT)
        self.assertEqual(([], [], []), (found.new, found.stale, found.closed))


if __name__ == "__main__":
    unittest.main()
