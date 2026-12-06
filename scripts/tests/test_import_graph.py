from __future__ import annotations

import json
import pathlib
import posixpath
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts import import_graph
from scripts.check_libfx_boundary import BANNED, ROOTS, imports_of
from scripts.import_graph import CLI_DIRECTORIES, LIBFX_ROOTS, graph, import_targets, is_cli, module_of


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]

# Every module with a front door today, and its door. FrontDoorOnly in
# tests/tla/import_rules/ImportRules.tla sees only the modules the reader
# reports, so a change to the reader's list must change this one too.
FRONT_DOORS = {
    "src/libfx/agent": "agent.zig",
    "src/core/agents": "agents.zig",
    "src/libfx/session": "session.zig",
    "src/libfx/host": "host.zig",
    "src/libfx/workspace": "workspace.zig",
    "src/libfx/profiles": "profiles.zig",
    "src/libfx/hooks": "hooks.zig",
    "src/libfx/permissions": "permissions.zig",
    "src/libfx/compactor": "compactor.zig",
    "src/libfx/continuation": "continuation.zig",
    "src/core/indexer": "indexer.zig",
    "src/core/image_data": "images.zig",
    "src/core/activity": "activity.zig",
    "src/libfx/subagent": "subagent.zig",
    "src/libfx/modes": "modes.zig",
    "src/libfx/tools": "tools.zig",
    "src/libfx/mcp": "mcp.zig",
    "src/libfx/mcp/core": "core.zig",
    "src/libfx/mcp/protocol": "protocol.zig",
    "src/libfx/quiesce": "quiesce.zig",
    "src/libfx/recovery": "recovery.zig",
    "src/libfx/model": "model.zig",
    "src/libfx/session_manager": "api.zig",
    "src/libfx/skills": "skills.zig",
    "src/libfx": "lib.zig",
}


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)


def imports(*targets: str) -> str:
    return "".join(f'const _ = @import("{target}");\n' for target in targets)


class ImportGraphTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fx-import-graph-")
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_relative_paths_resolve(self) -> None:
        write_tree(
            self.root,
            {
                "src/napi_core_main.zig": imports("core/agent/a.zig"),
                "src/core/agent/a.zig": imports("../shared/b.zig", "./c.zig", "missing.zig"),
                "src/core/shared/b.zig": "",
                "src/core/agent/c.zig": "",
            },
        )
        self.assertEqual(
            [
                ["src/core/agent/a.zig", "src/core/agent/c.zig"],
                ["src/core/agent/a.zig", "src/core/shared/b.zig"],
                ["src/napi_core_main.zig", "src/core/agent/a.zig"],
            ],
            graph(self.root)["edges"],
        )

    def test_comments_and_multiline_strings_are_not_imports(self) -> None:
        text = (
            'const a = @import("a.zig");\n'
            '// const b = @import("b.zig");\n'
            '    /// @import("c.zig")\n'
            '    \\\\@import("d.zig")\n'
            'const e = 1; // @import("e.zig")\n'
            'const f = "//"; const g = @import("g.zig");\n'
            'const std = @import("std");\n'
        )
        self.assertEqual(["a.zig", "g.zig"], list(import_targets(text)))

    def test_an_import_split_over_lines_is_read(self) -> None:
        # zig fmt keeps an @import( whose string is on the next line.
        text = (
            "const a = @import(\n"
            '    "a.zig",\n'
            ");\n"
            'const b = @import( "b.zig" );\n'
            'const c = @import("\\x63.zig");\n'
            "// const d = @import(\n"
            '//     "d.zig",\n'
            "// );\n"
        )
        self.assertEqual(["a.zig", "b.zig", "c.zig"], list(import_targets(text)))

    def test_it_reads_imports_as_the_boundary_guard_does(self) -> None:
        text = 'const a = @import(\n    "a.zig",\n);\nconst std = @import("std");\n'
        with tempfile.TemporaryDirectory() as folder:
            repo = pathlib.Path(folder)
            (repo / "src").mkdir()
            (repo / "src" / "a.zig").write_text("", encoding="utf-8")
            (repo / "src" / "root.zig").write_text(text, encoding="utf-8")
            guard = [target for _, target in imports_of(repo, "src/root.zig")]
        self.assertEqual(guard, [f"src/{target}" for target in import_targets(text)])

    def test_cli_side_and_roots_are_the_boundary_guards(self) -> None:
        # scripts/check-libfx-boundary.sh fails on what this reader calls a crossing.
        self.assertEqual(BANNED, CLI_DIRECTORIES)
        self.assertEqual(sorted(ROOTS), list(LIBFX_ROOTS))

    def test_cli_side_and_modules(self) -> None:
        for path in (
            "src/ui/render.zig",
            "src/core/app/app_lifecycle.zig",
            "src/core/cli/cli_ask.zig",
        ):
            self.assertTrue(is_cli(path), path)
        for path in ("src/napi_core_main.zig", "src/acp/server.zig", "src/core/application.zig", "src/uikit.zig", "src/core/client.zig"):
            self.assertFalse(is_cli(path), path)
        self.assertEqual("src/core/agents", module_of("src/core/agents/agent.zig"))
        self.assertEqual("src/libfx/session_manager", module_of("src/libfx/session_manager/log/reader.zig"))
        self.assertIsNone(module_of("src/core/agents_menu.zig"))
        self.assertEqual("src/libfx/agent", module_of("src/libfx/agent/worker_runtime.zig"))
        self.assertIsNone(module_of("src/core/agent_menu.zig"))

    def test_a_module_inside_another_module_owns_its_files(self) -> None:
        # L17 moves modules with their own doors under src/libfx/, whose door is lib.zig.
        nested = {"src/libfx": "src/libfx/lib.zig", "src/libfx/recovery": "src/libfx/recovery/recovery.zig"}
        with mock.patch.dict(import_graph.DOORS, nested, clear=True):
            self.assertEqual("src/libfx/recovery", module_of("src/libfx/recovery/recovery.zig"))
            self.assertEqual("src/libfx/recovery", module_of("src/libfx/recovery/inner/step.zig"))
            self.assertEqual("src/libfx", module_of("src/libfx/socket.zig"))
            self.assertEqual("src/libfx", module_of("src/libfx/recovery_notes.zig"))

    def test_first_crossings_only(self) -> None:
        write_tree(
            self.root,
            {
                # A direct crossing, and a chain that crosses two hops away.
                "src/napi_core_main.zig": imports("acp/server.zig", "core/agent/a.zig"),
                "src/wasm_core_main.zig": imports("core/agent/a.zig"),
                "src/acp/server.zig": imports("../core/app/app_lifecycle.zig"),
                "src/core/agent/a.zig": imports("b.zig"),
                "src/core/agent/b.zig": imports("../../ui/render_request.zig"),
                # Engine code reached only through the CLI side is not walked.
                "src/core/app/app_lifecycle.zig": imports("../images/image_commands.zig"),
                "src/core/images/image_commands.zig": imports("../../ui/render_request.zig"),
                "src/ui/render_request.zig": "",
                # Engine code libfx never reaches is not walked.
                "src/core/session/unused.zig": imports("../cli/cli_ask.zig"),
                "src/core/cli/cli_ask.zig": "",
            },
        )
        data = graph(self.root)
        self.assertEqual(
            [
                ["src/acp/server.zig", "src/core/app/app_lifecycle.zig"],
                ["src/core/agent/b.zig", "src/ui/render_request.zig"],
            ],
            data["crossings"],
        )
        self.assertEqual(["src/napi_core_main.zig", "src/wasm_core_main.zig"], data["roots"])
        self.assertEqual(
            ["src/core/app/app_lifecycle.zig", "src/core/cli/cli_ask.zig", "src/ui/render_request.zig"],
            data["cli_side"],
        )

    def test_the_unit_test_list_is_not_read(self) -> None:
        write_tree(
            self.root,
            {
                "src/main.zig": imports("unit_test_files.zig"),
                "src/unit_test_files.zig": imports("core/agents/agent.zig"),
                "src/core/agents/agents.zig": imports("agent.zig"),
                "src/core/agents/agent.zig": "",
            },
        )
        data = graph(self.root)
        self.assertNotIn("src/unit_test_files.zig", data["files"])
        self.assertEqual([], data["doors"]["src/core/agents"]["violations"])

    def test_the_fuzz_root_is_not_read(self) -> None:
        # src/fuzz_targets.zig lists test roots for the fuzz binary, as the
        # unit test list does, so it may import a fuzz target's own file (X147).
        write_tree(
            self.root,
            {
                "src/fuzz_targets.zig": imports("core/agents/agent.zig"),
                "src/core/agents/agents.zig": imports("agent.zig"),
                "src/core/agents/agent.zig": "",
            },
        )
        data = graph(self.root)
        self.assertNotIn("src/fuzz_targets.zig", data["files"])
        self.assertEqual([], data["doors"]["src/core/agents"]["violations"])

    def test_door_violations_are_listed(self) -> None:
        write_tree(
            self.root,
            {
                "src/core/agents/agents.zig": imports("agent.zig"),
                "src/core/agents/agent.zig": imports("../shared/x.zig"),
                "src/core/shared/x.zig": "",
                "src/core/app/app.zig": imports("../agents/agents.zig", "../agents/agent.zig"),
            },
        )
        doors = graph(self.root)["doors"]
        self.assertEqual(
            {
                "door": "src/core/agents/agents.zig",
                "files": ["src/core/agents/agent.zig", "src/core/agents/agents.zig"],
                "violations": [["src/core/app/app.zig", "src/core/agents/agent.zig"]],
            },
            doors["src/core/agents"],
        )
        self.assertEqual([], doors["src/libfx/recovery"]["violations"])
        self.assertEqual([], doors["src/libfx/recovery"]["files"])

    def test_every_module_is_reached_only_through_its_door(self) -> None:
        outside = "src/core/app/app.zig"
        files = {outside: ""}
        for folder, door in FRONT_DOORS.items():
            files[f"{folder}/{door}"] = imports("inside.zig", "nested/deep.zig")
            files[f"{folder}/inside.zig"] = ""
            files[f"{folder}/nested/deep.zig"] = ""
            files[outside] += imports(
                *(posixpath.relpath(f"{folder}/{name}", "src/core/app") for name in (door, "inside.zig", "nested/deep.zig"))
            )
        write_tree(self.root, files)
        doors = graph(self.root)["doors"]
        self.assertEqual(set(FRONT_DOORS), set(doors))
        for folder, door in FRONT_DOORS.items():
            with self.subTest(module=folder):
                inner = [f"{folder}/inside.zig", f"{folder}/nested/deep.zig"]
                self.assertEqual(f"{folder}/{door}", doors[folder]["door"])
                self.assertEqual(sorted([f"{folder}/{door}", *inner]), doors[folder]["files"])
                self.assertEqual([[outside, path] for path in inner], doors[folder]["violations"])

    def test_prints_one_json_document_with_six_keys(self) -> None:
        write_tree(self.root, {"src/napi_core_main.zig": imports("ui/x.zig"), "src/ui/x.zig": ""})
        result = subprocess.run(
            [sys.executable, "scripts/import_graph.py", str(self.root)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual({"files", "edges", "roots", "cli_side", "doors", "crossings"}, set(data))
        self.assertEqual(["src/napi_core_main.zig", "src/ui/x.zig"], data["files"])
        self.assertEqual([["src/napi_core_main.zig", "src/ui/x.zig"]], data["crossings"])
        self.assertEqual(len(FRONT_DOORS), len(data["doors"]))


if __name__ == "__main__":
    unittest.main()
