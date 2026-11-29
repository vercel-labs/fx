from __future__ import annotations

import json
import os
import pathlib
import posixpath
import random
import re
import subprocess
import sys
import tempfile
import time
import unittest
from collections import Counter
from unittest import mock

from scripts import import_graph as reader
from scripts.import_graph import graph, import_edges, import_targets, is_cli, module_of


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]

# Every module with a front door today, and its door. FrontDoorOnly in
# tests/tla/import_rules/ImportRules.tla sees only the modules the reader
# reports, so a change to the reader's list must change this one too.
FRONT_DOORS = {
    "src/core/agents": "agents.zig",
    "src/core/compactor": "compactor.zig",
    "src/core/indexer": "indexer.zig",
    "src/core/recovery": "recovery.zig",
    "src/core/session_manager": "api.zig",
    "src/core/workspace_trust": "workspace_trust.zig",
}


def write_tree(root: pathlib.Path, files: dict[str, str]) -> None:
    for path, text in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)


def imports(*targets: str) -> str:
    return "".join(f'const _ = @import("{target}");\n' for target in targets)


def build_zig_roots(build: str) -> dict[str, list[str | None]]:
    """For each name that build.zig gives a module with addImport, the root
    file of the module at each of those calls: a b.createModule with a
    b.path root, also one that a build function returns. None when the
    module has no such root or this reading cannot follow it."""
    functions = dict(re.findall(r"^(?:pub )?fn (\w+)\((.*?)^\}", build, re.M | re.S))

    def root(function: str, variable: str) -> str | None:
        body = functions[function]
        created = re.search(rf'const {variable} = b\.createModule\(\.\{{\s*\.root_source_file = b\.path\("([^"]+)"\)', body)
        if created:
            return created.group(1)
        called = re.search(rf"const {variable} = (\w+)\(", body)
        returned = called and called.group(1) in functions and re.search(r"return (\w+);", functions[called.group(1)])
        return root(called.group(1), returned.group(1)) if returned else None

    roots: dict[str, list[str | None]] = {}
    for function, body in functions.items():
        for name, module in re.findall(r'\.addImport\(\s*"(\w+)",\s*(\w+(?:\.\w+\(\))?),?\s*\)', body):
            roots.setdefault(name, []).append(root(function, module) if module.isidentifier() else None)
    return roots


def run_reader(*args: str, timeout: float = 30) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "scripts/import_graph.py", *args],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=timeout,
    )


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

    def test_imports_over_several_lines_with_spaces_and_trailing_commas(self) -> None:
        text = (
            'const a = @import(\n    "a.zig",\n);\n'
            'const b = @import( "b.zig" );\n'
            'const c = @import("c.zig",);\n'
            'const d = @import (\n    // the path\n    "d.zig"\n);\n'
            'const e = @import("e.zig");\n'
            '// const f = @import(\n//     "f.zig",\n// );\n'
        )
        self.assertEqual(["a.zig", "b.zig", "c.zig", "d.zig", "e.zig"], list(import_targets(text)))

    def test_an_import_text_inside_a_string_literal_is_not_a_call(self) -> None:
        text = (
            'const a = std.mem.eql(u8, "@import(", ")"); const b = @import("b.zig");\n'
            'const c = "x @import(\\"no.zig\\")"; const d = \'"\'; const e = @import(\n    "e.zig",\n);\n'
        )
        self.assertEqual([(1, 1, "b.zig"), (2, 4, "e.zig")], [tuple(call) for call in reader.import_calls(text)])

    def test_char_literals_before_an_import(self) -> None:
        text = "\n".join(
            [
                r"""const a = '\\'; const b = @import("b.zig");""",
                r"""const c = '\''; const d = @import("d.zig");""",
                r"""const e = '"'; const f = @import("f.zig");""",
                r"""const g = '"'; // @import("g.zig")""",
                r"""const h = "a \" // b"; const i = @import("i.zig");""",
            ]
        )
        self.assertEqual(["b.zig", "d.zig", "f.zig", "i.zig"], list(import_targets(text)))

    def test_a_long_open_call_or_a_line_of_many_calls_reads_fast(self) -> None:
        # A linear read takes well under 0.1 s for each; reading the call again
        # for each new line took 35 s for the 100,000 blank lines.
        cases = {
            "an open call and 100,000 blank lines": ("const a = @import(\n" + "\n" * 100_000, []),
            "an open call and 100,000 comment lines": ("const a = @import(\n" + "    // a comment\n" * 100_000, []),
            "a call closed after 100,000 blank lines": ("const a = @import(\n" + "\n" * 100_000 + '"a.zig")\n', ["a.zig"]),
            "an open string and 100,000 blank lines": ('const a = @import("' + "a" * 10_000 + "\n" * 100_000, []),
            "1,000 calls on one line": ('const a = @import("a.zig");' * 1_000 + "\n", ["a.zig"] * 1_000),
            "1,000 open calls on one line": ("@import(" * 1_000 + "\n", []),
        }
        for name, (text, targets) in cases.items():
            with self.subTest(name):
                start = time.perf_counter()
                self.assertEqual(targets, list(import_targets(text)))
                self.assertLess(time.perf_counter() - start, 0.5)

    def test_string_escapes_in_an_import_path_are_decoded(self) -> None:
        text = "\n".join(
            [
                r'const a = @import("\x61.zig");',
                r'const b = @import("\x2e\x2e/../ui/render.zig");',
                r'const c = @import("\u{63}.zig");',
                r'const d = @import(',
                r'    "d\x2Ezig",',
                r');',
                r'const e = @import("\x73ession_manager");',
                r'const f = @import("f\\g.zig");',
                r'const h = @import("h\".zig");',
                r'const i = @import("\xc3\xa9.zig");',
                r'const j = @import("\q.zig");',
                r'const k = @import("\x6.zig");',
                r'const l = @import("\u{d800}.zig");',
            ]
        )
        self.assertEqual(
            ["a.zig", "../../ui/render.zig", "c.zig", "d.zig", "session_manager", "f\\g.zig", 'h".zig', "\u00e9.zig"],
            list(import_targets(text)),
        )

    def test_seeded_random_calls_are_read_as_zig_reads_them(self) -> None:
        rng = random.Random(2809)
        gaps = ["", " ", "\n", "\n    ", "  // a comment\n    ", "\n\n", '\n    // @import("no.zig")\n    ']
        no_imports = ['// const n = @import("no.zig");', '    \\\\@import("no.zig")', 'const s = "@import(\\"no.zig\\")";', "const t = '\"';", ""]

        def escaped(char: str) -> str:
            return rng.choice([char, char, f"\\x{ord(char):02x}", f"\\u{{{ord(char):x}}}"])

        for case in range(300):
            expected, lines = [], []
            for _ in range(rng.randint(1, 6)):
                target = rng.choice(["a", "b/c", "../d", "e_f"]) + ".zig"
                path = "".join(escaped(char) for char in target)
                gap = [rng.choice(gaps) for _ in range(5)]
                comma = rng.choice(["", ","])
                lines.append(f'const m = @import{gap[0]}({gap[1]}"{path}"{gap[2]}{comma}{gap[3]});{gap[4]}')
                lines.append(rng.choice(no_imports))
                expected.append(target)
            with self.subTest(case=case):
                self.assertEqual(expected, list(import_targets("\n".join(lines))))

    def test_an_import_path_written_with_escapes_is_a_crossing(self) -> None:
        write_tree(
            self.root,
            {
                "src/napi_core_main.zig": imports("core/agent/worker_runtime.zig"),
                "src/core/agent/worker_runtime.zig": r'const render = @import("\x2e\x2e/../ui/render.zig");' + "\n",
                "src/ui/render.zig": "",
            },
        )
        self.assertEqual([["src/core/agent/worker_runtime.zig", "src/ui/render.zig"]], graph(self.root)["crossings"])

    def test_the_real_imports_over_several_lines_are_edges(self) -> None:
        target = "src/core/execution/process_provider.zig"
        importers = ["src/core/terminal/client.zig", "src/core/terminal/native_session.zig", "src/core/terminal/store.zig"]
        edges = import_edges(REPO_ROOT, [*importers, target])
        for path in importers:
            self.assertIn((path, target), edges)

    def test_named_build_modules_resolve_to_their_root_files(self) -> None:
        write_tree(
            self.root,
            {
                "src/core/session/session_adapter.zig": imports("session_manager", "fuzz_seed", "build_options", "std"),
                "src/core/session_manager/api.zig": "",
                "src/fuzz_seed.zig": "",
            },
        )
        self.assertEqual(
            [
                ["src/core/session/session_adapter.zig", "src/core/session_manager/api.zig"],
                ["src/core/session/session_adapter.zig", "src/fuzz_seed.zig"],
            ],
            graph(self.root)["edges"],
        )

    def test_named_build_modules_match_build_zig(self) -> None:
        build = (REPO_ROOT / "build.zig").read_text(encoding="utf-8")
        roots = build_zig_roots(build)
        every_call = Counter(re.findall(r'addImport\(\s*"([A-Za-z0-9_]+)"', build))
        self.assertEqual(every_call, Counter({name: len(found) for name, found in roots.items()}))
        self.assertEqual(set(roots), set(reader.BUILD_MODULES) | set(reader.GENERATED_MODULES))
        self.assertFalse(set(reader.BUILD_MODULES) & set(reader.GENERATED_MODULES))
        for name, root in reader.BUILD_MODULES.items():
            with self.subTest(module=name):
                self.assertEqual({root}, set(roots[name]))
        for name in reader.GENERATED_MODULES:
            with self.subTest(module=name):
                self.assertEqual([], [found for found in roots[name] if found and found.startswith("src/")])

    def test_cli_side_and_modules(self) -> None:
        for path in (
            "src/main.zig",
            "src/wasm_term_main.zig",
            "src/ui/render.zig",
            "src/core/app/app_lifecycle.zig",
            "src/core/cli/cli_ask.zig",
            "src/cli/lifecycle.zig",
        ):
            self.assertTrue(is_cli(path), path)
        for path in ("src/napi_core_main.zig", "src/acp/server.zig", "src/core/application.zig", "src/uikit.zig"):
            self.assertFalse(is_cli(path), path)
        self.assertEqual("src/core/agents", module_of("src/core/agents/agent.zig"))
        self.assertEqual("src/core/session_manager", module_of("src/core/session_manager/log/reader.zig"))
        self.assertIsNone(module_of("src/core/agents_menu.zig"))
        self.assertIsNone(module_of("src/core/agent/worker_runtime.zig"))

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
        self.assertEqual([], doors["src/core/recovery"]["violations"])
        self.assertEqual([], doors["src/core/recovery"]["files"])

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
        self.assertEqual(6, len(data["doors"]))

    def test_usage_errors_exit_2(self) -> None:
        write_tree(self.root, {"src/a.zig": ""})
        for args in (["--bad"], [str(self.root), str(self.root)], [str(self.root / "src")]):
            with self.subTest(args=args):
                result = run_reader(*args)
                self.assertEqual(2, result.returncode)
                self.assertEqual("", result.stdout)
                self.assertNotIn("Traceback", result.stderr)

    def test_invalid_utf8_still_reads_its_imports(self) -> None:
        write_tree(self.root, {"src/ui/x.zig": ""})
        (self.root / "src/napi_core_main.zig").write_bytes(b"\xff\xfe const x = 1;\n" + imports("ui/x.zig").encode())
        self.assertEqual([["src/napi_core_main.zig", "src/ui/x.zig"]], graph(self.root)["crossings"])

    def test_an_import_above_src_is_not_an_edge(self) -> None:
        write_tree(self.root, {"src/napi_core_main.zig": imports("../outside.zig", "../../outside.zig"), "outside.zig": ""})
        data = graph(self.root)
        self.assertEqual(["src/napi_core_main.zig"], data["files"])
        self.assertEqual([], data["edges"])

    def assert_refused(self, path: str) -> None:
        result = run_reader(str(self.root), timeout=10)
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertEqual("", result.stdout)
        self.assertIn(path, result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_a_broken_symlink_is_refused(self) -> None:
        write_tree(self.root, {"src/napi_core_main.zig": ""})
        os.symlink(self.root / "missing.zig", self.root / "src/broken.zig")
        self.assert_refused("src/broken.zig")

    def test_a_symlink_to_a_file_outside_the_tree_is_refused(self) -> None:
        write_tree(self.root, {"outside/secret.txt": imports("../ui/x.zig"), "src/ui/x.zig": ""})
        os.symlink(self.root / "outside/secret.txt", self.root / "src/napi_core_main.zig")
        self.assert_refused("src/napi_core_main.zig")

    def test_a_symlinked_src_is_refused_before_any_walk(self) -> None:
        outside = self.root / "outside"
        write_tree(outside, {"leaked.zig": "", "deeper/also.zig": ""})
        os.symlink(self.root / "nowhere.zig", outside / "broken.zig")
        repo = self.root / "repo"
        repo.mkdir()
        os.symlink(outside, repo / "src")
        walked = []
        real_walk = os.walk

        def counting_walk(top, *args, **kwargs):
            walked.append(top)
            return real_walk(top, *args, **kwargs)

        with mock.patch.object(reader.os, "walk", counting_walk), self.assertRaises(reader.TreeError) as refused:
            reader.zig_files(repo)
        self.assertEqual([], walked)
        self.assertEqual("not a regular file or folder (a symlink, pipe, or device): src", str(refused.exception))
        result = run_reader(str(repo), timeout=10)
        self.assertEqual(2, result.returncode)
        self.assertEqual("", result.stdout)
        self.assertTrue(result.stderr.endswith(": not a regular file or folder (a symlink, pipe, or device): src\n"), result.stderr)
        for name in ("leaked", "deeper", "also", "broken"):
            self.assertNotIn(name, result.stderr)

    def test_a_folder_under_a_symlinked_folder_is_refused_before_any_walk(self) -> None:
        write_tree(self.root, {"outside/sub/secret.zig": "", "repo/src/a.zig": ""})
        os.symlink(self.root / "outside", self.root / "repo/linked")
        repo = self.root / "repo"
        walked = []
        real_walk = os.walk

        def counting_walk(top, *args, **kwargs):
            walked.append(top)
            return real_walk(top, *args, **kwargs)

        cases = {
            "linked/sub": "not a regular file or folder (a symlink, pipe, or device): linked",
            "src/../linked/sub": "not a regular file or folder (a symlink, pipe, or device): linked",
            "../outside/sub": "../outside/sub: names a file or folder outside the tree",
            "src/..": "src/..: names no file or folder in the tree",
        }
        for top, message in cases.items():
            with self.subTest(top=top), mock.patch.object(reader.os, "walk", counting_walk):
                with self.assertRaises(reader.TreeError) as refused:
                    reader.zig_files(repo, top)
                self.assertEqual(message, str(refused.exception))
        self.assertEqual([], walked)

    def test_a_symlinked_folder_is_refused(self) -> None:
        write_tree(self.root, {"outside/render.zig": "", "src/napi_core_main.zig": imports("linked/render.zig")})
        os.symlink(self.root / "outside", self.root / "src/linked")
        self.assert_refused("src/linked")

    @unittest.skipUnless(hasattr(os, "mkfifo"), "needs mkfifo")
    def test_a_file_that_is_not_regular_is_refused(self) -> None:
        write_tree(self.root, {"src/napi_core_main.zig": ""})
        os.mkfifo(self.root / "src/pipe.zig")
        self.assert_refused("src/pipe.zig")


if __name__ == "__main__":
    unittest.main()
