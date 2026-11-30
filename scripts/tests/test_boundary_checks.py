"""The scripts/check-*-boundary.sh scripts on small trees, and the import list
that they read from scripts/zig_imports.py."""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
LIST_SCRIPT = REPO_ROOT / "scripts" / "zig_imports.py"

# Each module: its check, its folder name under src/core, its front door, and
# the first line of the message its check prints when the module imports what
# it may not.
MODULES = {
    "agents": ("check-agents-boundary.sh", "agents.zig", "An agent holds no screen or terminal state"),
    "compactor": ("check-compactor-boundary.sh", "compactor.zig", "The compactor may import only shared basics"),
    "indexer": ("check-indexer-boundary.sh", "indexer.zig", "The indexer may import only std, its own files"),
    "recovery": ("check-recovery-boundary.sh", "recovery.zig", "The recovery module may import only std and its own files"),
    "workspace_trust": ("check-workspace-trust-boundary.sh", "workspace_trust.zig", "The workspace trust module may import only std"),
}
# The files that list files through the indexer, which its check reads.
LISTING_FEATURES = (
    "src/core/workspace/file_index.zig",
    "src/core/workspace/tool_files.zig",
    "src/core/workspace/grep_search.zig",
    "src/tools/filesystem/glob_files.zig",
    "src/tools/filesystem/grep_files.zig",
)
# What each module imports from outside when it imports what it may not: the
# screen for agents, an app file for the others.
FORBIDDEN = {name: "../../ui/render.zig" if name == "agents" else "../app/app.zig" for name in MODULES}
FORBIDDEN_ESCAPED = {
    name: "../../\\x75i/render.zig" if name == "agents" else "\\x2e\\x2e/app/app.zig" for name in MODULES
}

GIT_ENV = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}


def over_lines(path: str) -> str:
    return f'const planted = @import(\n    // the planted import\n    "{path}",\n);\n'


class Tree:
    """A git repository with each module's front door, an app file that imports
    every door, and the files the indexer's check reads."""

    def __init__(self, root: pathlib.Path) -> None:
        self.root = root
        self.env = {"PATH": os.environ["PATH"], "HOME": str(root), **GIT_ENV}
        self.git("init", "-q")
        doors = "".join(f'const {name} = @import("../{name}/{door}");\n' for name, (_, door, _) in MODULES.items())
        self.write("src/core/app/app.zig", doors)
        self.write("src/ui/render.zig", "")
        for name, (_, door, _) in MODULES.items():
            self.write(f"src/core/{name}/{door}", 'const std = @import("std");\n')
        for path in LISTING_FEATURES:
            self.write(path, "")

    def git(self, *args: str) -> None:
        subprocess.run(["git", *args], cwd=self.root, env=self.env, check=True, capture_output=True)

    def write(self, path: str, text: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def check(self, module: str) -> subprocess.CompletedProcess[str]:
        return self.run(MODULES[module][0])

    def run(self, script: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(REPO_ROOT / "scripts" / script)],
            cwd=self.root, env=self.env, capture_output=True, text=True, timeout=60, check=False,
        )


class BoundaryCheckTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fx-boundary-")
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def tree(self, case: str) -> Tree:
        root = self.root / case
        root.mkdir()
        return Tree(root)

    def assert_refused(self, result: subprocess.CompletedProcess[str], *lines: str) -> None:
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        for line in lines:
            self.assertIn(line, result.stderr)

    def test_each_check_passes_a_tree_inside_its_boundary(self) -> None:
        tree = self.tree("clean")
        for module in MODULES:
            with self.subTest(module=module):
                result = tree.check(module)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual("", result.stderr)

    def test_an_import_in_a_comment_is_not_an_import(self) -> None:
        for module in MODULES:
            with self.subTest(module=module):
                tree = self.tree(f"comment-{module}")
                tree.write("src/core/app/plant.zig", f'// const inner = @import("../{module}/inner.zig");\n')
                tree.write(f"src/core/{module}/plant.zig", f'/// const app = @import("{FORBIDDEN[module]}");\n')
                result = tree.check(module)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_an_import_text_inside_a_string_is_not_an_import(self) -> None:
        for module in MODULES:
            with self.subTest(module=module):
                tree = self.tree(f"string-{module}")
                tree.write(f"src/core/{module}/plant.zig", 'const std = @import("std");\nconst same = std.mem.eql(u8, "@import(", ")");\n')
                result = tree.check(module)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_an_import_past_the_door_over_several_lines_is_refused(self) -> None:
        for module, (_, door, _) in MODULES.items():
            with self.subTest(module=module):
                tree = self.tree(f"in-lines-{module}")
                tree.write("src/core/app/plant.zig", over_lines(f"../{module}/inner.zig"))
                self.assert_refused(
                    tree.check(module),
                    f"Only src/core/{module}/{door} may be imported from outside",
                    f'src/core/app/plant.zig:1:@import("../{module}/inner.zig")',
                )

    def test_an_import_past_the_door_with_an_escaped_path_is_refused(self) -> None:
        for module, (_, door, _) in MODULES.items():
            with self.subTest(module=module):
                tree = self.tree(f"in-escaped-{module}")
                tree.write("src/core/app/plant.zig", f'const inner = @import("../{module}/\\x69nner.zig");\n')
                self.assert_refused(
                    tree.check(module),
                    f"Only src/core/{module}/{door} may be imported from outside",
                    f'src/core/app/plant.zig:1:@import("../{module}/inner.zig")',
                )

    def test_a_forbidden_import_over_several_lines_is_refused(self) -> None:
        for module, (_, _, message) in MODULES.items():
            with self.subTest(module=module):
                tree = self.tree(f"out-lines-{module}")
                tree.write(f"src/core/{module}/plant.zig", over_lines(FORBIDDEN[module]))
                self.assert_refused(
                    tree.check(module), message, f'src/core/{module}/plant.zig:1:@import("{FORBIDDEN[module]}")'
                )

    def test_a_forbidden_import_with_an_escaped_path_is_refused(self) -> None:
        for module, (_, _, message) in MODULES.items():
            with self.subTest(module=module):
                tree = self.tree(f"out-escaped-{module}")
                tree.write(f"src/core/{module}/plant.zig", f'const out = @import("{FORBIDDEN_ESCAPED[module]}");\n')
                decoded = FORBIDDEN_ESCAPED[module].replace("\\x75", "u").replace("\\x2e", ".")
                self.assert_refused(tree.check(module), message, f'src/core/{module}/plant.zig:1:@import("{decoded}")')

    def test_an_agent_import_of_a_file_outside_src_is_read_on_its_own(self) -> None:
        cases = {
            "screen": ('const render = @import("../src/ui/render.zig");\n', 1),
            "std": ('const std = @import("std");\n', 0),
        }
        for name, (holder, code) in cases.items():
            with self.subTest(holder=name):
                tree = self.tree(f"outside-src-{name}")
                tree.write("tools/holder.zig", holder)
                tree.write("src/core/agents/plant.zig", 'const holder = @import("../../../tools/holder.zig");\n')
                result = tree.check("agents")
                self.assertEqual(code, result.returncode, result.stderr)
                if code:
                    self.assertIn(
                        "src/core/agents/plant.zig imports tools/holder.zig, which imports src/ui or main.zig", result.stderr
                    )

    def test_an_agent_import_of_a_file_outside_the_repository_stops_the_check(self) -> None:
        tree = self.tree("outside-repository")
        (self.root / "outside.zig").write_text('const std = @import("std");\n', encoding="utf-8")
        tree.write("src/core/agents/plant.zig", 'const outside = @import("../../../../outside.zig");\n')
        result = tree.check("agents")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertIn("outside.zig: names a file or folder outside the tree", result.stderr)

    def test_the_agents_check_reads_the_import_list_once(self) -> None:
        tree = self.tree("once")
        names = ("one", "two", "three")
        for name in names:
            tree.write(f"src/core/{name}.zig", 'const std = @import("std");\n')
        tree.write("src/core/agents/plant.zig", "".join(f'const {name} = @import("../{name}.zig");\n' for name in names))
        shim = self.root / "shim"
        shim.mkdir()
        runs = self.root / "runs.log"
        (shim / "python3").write_text(
            f'#!/bin/sh\ncase "$*" in *zig_imports.py*) echo run >> "{runs}" ;; esac\nexec "{sys.executable}" "$@"\n'
        )
        (shim / "python3").chmod(0o755)
        tree.env["PATH"] = f"{shim}:{tree.env['PATH']}"
        result = tree.check("agents")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["run"], runs.read_text().split())

    def test_each_check_stops_with_exit_2_when_the_import_list_fails(self) -> None:
        tree = self.tree("symlink")
        os.symlink(tree.root / "src/ui/render.zig", tree.root / "src/core/app/link.zig")
        for module in MODULES:
            with self.subTest(module=module):
                result = tree.check(module)
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertIn("not a regular file or folder (a symlink, pipe, or device): src/core/app/link.zig", result.stderr)

    def test_an_agent_import_of_a_file_that_imports_the_screen_over_several_lines_is_refused(self) -> None:
        tree = self.tree("one-step")
        tree.write("src/core/screen_holder.zig", over_lines("../ui/render.zig"))
        tree.write("src/core/agents/plant.zig", 'const holder = @import("\\x2e\\x2e/screen_holder.zig");\n')
        self.assert_refused(
            tree.check("agents"),
            "An agent reaches no screen through the files it imports",
            "src/core/agents/plant.zig imports src/core/screen_holder.zig, which imports src/ui or main.zig",
        )


SESSION_MANAGER_CHECK = "check-session-manager-boundary.sh"
ADAPTER = "src/core/session/session_adapter.zig"


class SessionManagerBoundaryTests(unittest.TestCase):
    """Only the session adapter imports the session manager module."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fx-session-manager-")
        self.tree = Tree(pathlib.Path(self._tmp.name))
        self.tree.write("src/core/session_manager/api.zig", 'const storage = @import("storage.zig");\n')
        self.tree.write("src/core/session_manager/storage.zig", 'const std = @import("std");\n')
        self.tree.write(ADAPTER, 'const sm = @import("session_manager");\n')

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_only_the_adapter_imports_the_session_manager(self) -> None:
        result = self.tree.run(SESSION_MANAGER_CHECK)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)

    def test_an_import_of_the_session_manager_from_another_file_is_refused(self) -> None:
        cases = {
            "over several lines": over_lines("session_manager"),
            "with an escaped name": 'const sm = @import("session\\x5fmanager");\n',
            "by a path to its root file": 'const sm = @import("../session_manager/api.zig");\n',
            "by a path to another of its files": 'const storage = @import("../session_manager/storage.zig");\n',
        }
        for case, text in cases.items():
            with self.subTest(case):
                self.tree.write("src/core/app/plant.zig", text)
                result = self.tree.run(SESSION_MANAGER_CHECK)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f"Only {ADAPTER} may import the session manager", result.stderr)
                self.assertIn("src/core/app/plant.zig:1:", result.stderr)

    def test_an_import_text_in_a_comment_or_a_string_is_not_an_import(self) -> None:
        cases = {
            "a comment": '// const sm = @import("session_manager");\n',
            "a multiline string": 'const help =\n    \\\\@import("session_manager")\n;\n',
            "a string": 'const text = "@import(\\"session_manager\\")";\n',
        }
        for case, text in cases.items():
            with self.subTest(case):
                self.tree.write("src/core/app/plant.zig", text)
                result = self.tree.run(SESSION_MANAGER_CHECK)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_the_check_stops_with_exit_2_when_it_sees_no_import_by_the_adapter(self) -> None:
        # Without the adapter's own import, the check would pass on any tree
        # whose imports of the module it no longer sees.
        self.tree.write(ADAPTER, 'const std = @import("std");\n')
        result = self.tree.run(SESSION_MANAGER_CHECK)
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertIn(f"{ADAPTER} does not import the session manager", result.stderr)

    def test_a_folder_name_that_fakes_the_adapter_line_stops_the_check(self) -> None:
        # A colon in a path would let a file outside the adapter show as the
        # adapter in the import list, and pass or fake the floor.
        fake = "src/core/session/session_adapter.zig:1:1:src/core/session_manager"
        self.tree.write(f"{fake}/evil.zig", 'const sm = @import("session_manager");\n')
        self.tree.write("src/core/session/leak.zig", 'const evil = @import("session_adapter.zig:1:1:src/core/session_manager/evil.zig");\n')
        result = self.tree.run(SESSION_MANAGER_CHECK)
        self.assertEqual(2, result.returncode, result.stdout + result.stderr)
        self.assertIn("a file path that a line cannot show", result.stderr)

    def test_the_check_stops_with_exit_2_when_the_import_list_fails(self) -> None:
        os.symlink(self.tree.root / "src/ui/render.zig", self.tree.root / "src/core/app/link.zig")
        result = self.tree.run(SESSION_MANAGER_CHECK)
        self.assertEqual(2, result.returncode, result.stdout + result.stderr)
        self.assertIn("not a regular file or folder (a symlink, pipe, or device): src/core/app/link.zig", result.stderr)


def list_imports(cwd: pathlib.Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(LIST_SCRIPT), *args], cwd=cwd, capture_output=True, text=True, timeout=30, check=False
    )


class ZigImportsTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fx-zig-imports-")
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def write(self, path: str, text: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def test_an_edge_target_with_a_colon_stops_the_edges_list_with_exit_2(self) -> None:
        # The target is the last field of an edge line, so a colon in it
        # would let the line read as more fields than it has.
        for case, target in {"a path": "a:b.zig", "a module name": "a:b"}.items():
            with self.subTest(case):
                self.write("src/c.zig", f'const x = @import("{target}");\n')
                result = list_imports(self.root, "--edges", "src")
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertEqual("", result.stdout)
                self.assertIn("a file path that a line cannot show", result.stderr)

    def test_a_file_path_that_a_line_cannot_show_stops_it_with_exit_2(self) -> None:
        # The file is the first field of each line, so a colon or a new line
        # in its path could fake the fields after it.
        for case, folder in {"a colon": "src/a:1:b", "a new line": "src/a\nsrc/b"}.items():
            with self.subTest(case):
                self.write(f"{folder}/c.zig", 'const std = @import("std");\n')
                for args in (("src",), ("--edges", "src")):
                    result = list_imports(self.root, *args)
                    self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                    self.assertEqual("", result.stdout)
                    self.assertIn("a file path that a line cannot show", result.stderr)
                shutil.rmtree(self.root / folder.split("/")[0] / folder.split("/")[1])

    def test_lists_every_call_with_its_first_line_and_decoded_path(self) -> None:
        self.write(
            "src/core/a.zig",
            'const std = @import("std");\n'
            "// const b = @import(\"b.zig\");\n"
            "const c = @import(\n    // the path\n    \"c.zig\",\n);\n"
            'const d = @import("\\x64.zig"); const e = @import("../e.zig");\n'
            '    \\\\@import("f.zig")\n',
        )
        self.write("src/core/sub/g.zig", 'const sm = @import("session_manager");\n')
        self.write("src/core/notes.txt", '@import("h.zig")\n')
        result = list_imports(self.root, "src/core")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(
            [
                'src/core/a.zig:1:@import("std")',
                'src/core/a.zig:3:@import("c.zig")',
                'src/core/a.zig:7:@import("d.zig")',
                'src/core/a.zig:7:@import("../e.zig")',
                'src/core/sub/g.zig:1:@import("session_manager")',
            ],
            result.stdout.splitlines(),
        )

    def test_edges_name_the_lines_of_each_call_and_the_file_it_imports(self) -> None:
        self.write("src/core/a.zig", 'const std = @import("std");\nconst b = @import(\n    "../b.zig",\n);\n')
        self.write("src/core/c.zig", 'const sm = @import("session_manager");\n')
        result = list_imports(self.root, "--edges", "src/core/a.zig", "src/core/c.zig")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(
            [
                "src/core/a.zig:1:1:std",
                "src/core/a.zig:2:4:src/b.zig",
                "src/core/c.zig:1:1:src/core/session_manager/api.zig",
            ],
            result.stdout.splitlines(),
        )

    def test_refuses_a_path_that_is_empty_missing_symlinked_or_outside_the_tree(self) -> None:
        self.write("outside/sub/secret.zig", 'const secret = @import("secret.zig");\n')
        self.write("work/src/a.zig", 'const std = @import("std");\n')
        os.symlink(self.root / "outside", self.root / "work/linked")
        work = self.root / "work"
        outside_file = str(self.root / "outside/sub/secret.zig")
        cases = {
            "": "an empty path names no file or folder",
            "missing/..": "missing/..: no such file or folder",
            "linked/sub": "not a regular file or folder (a symlink, pipe, or device): linked",
            "linked/sub/secret.zig": "not a regular file or folder (a symlink, pipe, or device): linked",
            "../outside/sub": "../outside/sub: names a file or folder outside the tree",
            "../outside/sub/secret.zig": "../outside/sub/secret.zig: names a file or folder outside the tree",
            outside_file: f"{outside_file}: names a file or folder outside the tree",
            "src/a.zig/..": "src/a.zig/..: src/a.zig is not a folder",
            "src/a.zig/": "src/a.zig/: src/a.zig is not a folder",
            "src/a.zig/.": "src/a.zig/.: src/a.zig is not a folder",
            ".": ".: names no file or folder in the tree",
        }
        for path, message in cases.items():
            with self.subTest(path=path):
                result = list_imports(work, path)
                self.assertEqual(2, result.returncode, result.stdout)
                self.assertEqual("", result.stdout)
                self.assertIn(message, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
        for path in ("src", "./src/", "src/../src/a.zig"):
            with self.subTest(path=path):
                result = list_imports(work, path)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual('src/a.zig:1:@import("std")\n', result.stdout)

    def test_a_folder_it_cannot_read_stops_it_with_exit_2(self) -> None:
        self.write("src/a.zig", 'const std = @import("std");\n')
        self.write("src/noaccess/hidden.zig", 'const x = @import("x.zig");\n')
        noaccess = self.root / "src/noaccess"
        noaccess.chmod(0)
        try:
            self.assert_unreadable_folder_stops_both(noaccess)
        finally:
            noaccess.chmod(0o755)

    def assert_unreadable_folder_stops_both(self, noaccess: pathlib.Path) -> None:
        try:
            os.listdir(noaccess)
            self.skipTest("this process reads a folder of mode 000 (root, or CAP_DAC_OVERRIDE)")
        except PermissionError:
            pass
        self.assert_both_stop("src/noaccess: Permission denied")

    def assert_both_stop(self, message: str) -> None:
        """The import list and the import graph reader each exit 2, print
        nothing, and name what they could not read, with no traceback."""
        listed = list_imports(self.root, "src")
        graph = subprocess.run(
            [sys.executable, str(REPO_ROOT / "scripts" / "import_graph.py"), str(self.root)],
            capture_output=True, text=True, timeout=30, check=False,
        )
        for result in (listed, graph):
            self.assertEqual(2, result.returncode, result.stderr[-400:])
            self.assertEqual("", result.stdout)
            self.assertIn(message, result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_a_folder_it_can_list_but_not_search_stops_it_with_exit_2(self) -> None:
        # Mode 444: the walk lists the folder's names but cannot look any of
        # them up, so it cannot tell a file from a symlinked folder.
        self.write("src/a.zig", 'const std = @import("std");\n')
        self.write("outside/x.zig", 'const std = @import("std");\n')
        cases = {
            "nox_file": lambda folder: (folder / "hidden.zig").write_text('const x = @import("x.zig");\n'),
            "nox_link": lambda folder: os.symlink(self.root / "outside", folder / "link"),
        }
        for name, fill in cases.items():
            with self.subTest(name):
                folder = self.root / "src" / name
                folder.mkdir()
                fill(folder)
                folder.chmod(0o444)
                try:
                    try:
                        # A string path: pathlib drops the "." of folder / ".".
                        os.lstat(os.path.join(folder, "."))
                        self.skipTest("this process searches a folder of mode 444 (root, or CAP_DAC_OVERRIDE)")
                    except PermissionError:
                        pass
                    self.assert_both_stop(f"src/{name}: Permission denied")
                finally:
                    folder.chmod(0o755)

    def test_a_zig_file_it_cannot_read_stops_it_with_exit_2(self) -> None:
        self.write("src/a.zig", 'const std = @import("std");\n')
        self.write("src/hidden.zig", 'const x = @import("x.zig");\n')
        hidden = self.root / "src/hidden.zig"
        hidden.chmod(0)
        try:
            try:
                hidden.read_bytes()
                self.skipTest("this process reads a file of mode 000 (root, or CAP_DAC_OVERRIDE)")
            except PermissionError:
                pass
            self.assert_both_stop("src/hidden.zig: Permission denied")
        finally:
            hidden.chmod(0o644)

    def test_refuses_what_it_cannot_read_or_show(self) -> None:
        self.write("src/outside/real.zig", "")
        self.write("src/quote.zig", 'const q = @import("a\\x22b.zig");\n')
        self.write("src/control.zig", 'const t = @import("a\\tb.zig");\n')
        os.symlink(self.root / "src/outside/real.zig", self.root / "src/link.zig")
        os.symlink(self.root / "src/outside", self.root / "linked")
        cases = {
            ("src/missing",): "src/missing: no such file or folder",
            ("src/link.zig",): "not a regular file or folder (a symlink, pipe, or device): src/link.zig",
            ("linked",): "not a regular file or folder (a symlink, pipe, or device): linked",
            ("src/quote.zig",): 'src/quote.zig:1: an import path that a line cannot show: "a\\"b.zig"',
            ("src/control.zig",): 'src/control.zig:1: an import path that a line cannot show: "a\\tb.zig"',
            (): "Usage:",
            ("--bad", "src"): "Usage:",
        }
        for args, message in cases.items():
            with self.subTest(args=args):
                result = list_imports(self.root, *args)
                self.assertEqual(2, result.returncode, result.stdout)
                self.assertEqual("", result.stdout)
                self.assertIn(message, result.stderr)
                self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
