"""Tests for scripts/check_declaration_use.py on small Zig sources read by Zig's own parser."""

from __future__ import annotations

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

from scripts import check_declaration_use, zig_facts

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
STD = {"format", "jsonParse"}


def check(sources: dict[str, str], std: set[str] = STD) -> tuple[list[str], list[str]]:
    facts = {path: zig_facts.read_text(text, code=True, strings=True, names=True) for path, text in sources.items()}
    dead, needless = check_declaration_use.find(facts, sources, std)
    return [f"{item.path}:{item.line}:{item.name}" for item in dead], [f"{item.path}:{item.line}:{item.name}" for item in needless]


class UnusedDeclarationTests(unittest.TestCase):
    def test_an_unused_function_is_found_and_a_used_one_is_not(self) -> None:
        dead, _ = check({"src/core/a.zig": "fn used() void {}\nfn unused() void {}\ntest {\n    used();\n}\n"})
        self.assertEqual(["src/core/a.zig:2:unused"], dead)

    def test_an_unused_method_is_found(self) -> None:
        source = "const Box = struct {\n    fn open(self: *Box) void {\n        _ = self;\n    }\n};\ntest {\n    _ = Box;\n}\n"
        dead, _ = check({"src/core/a.zig": source})
        self.assertEqual(["src/core/a.zig:2:open"], dead)

    def test_a_name_only_in_a_comment_is_unused(self) -> None:
        dead, _ = check({
            "src/core/a.zig": "pub fn stale() void {}\n",
            "src/core/b.zig": "// stale() used to be called here.\nconst x = 1;\ntest {\n    _ = x;\n}\n",
        })
        self.assertEqual(["src/core/a.zig:1:stale"], dead)

    def test_a_name_in_a_string_literal_counts_as_a_use(self) -> None:
        dead, needless = check({
            "src/core/a.zig": "pub fn hook() void {}\n",
            "src/core/b.zig": 'const name = "hook";\ntest {\n    _ = name;\n}\n',
        })
        self.assertEqual([], dead)
        self.assertEqual([], needless)

    def test_a_name_the_standard_library_uses_is_kept(self) -> None:
        source = "const Row = struct {\n    pub fn format(self: Row, w: anytype) !void {\n        _ = self;\n        _ = w;\n    }\n};\ntest {\n    _ = Row;\n}\n"
        dead, _ = check({"src/core/a.zig": source})
        self.assertEqual([], dead)

    def test_export_and_extern_declarations_are_kept(self) -> None:
        source = 'export fn fx_start() void {}\nextern "c" fn write(fd: c_int) isize;\npub export fn fx_stop() void {}\n'
        dead, needless = check({"src/core/a.zig": source})
        self.assertEqual([], dead)
        self.assertEqual([], needless)

    def test_a_name_declared_twice_is_used_once_it_occurs_again(self) -> None:
        two = "const A = struct {\n    fn close() void {}\n};\nconst B = struct {\n    fn close() void {}\n};\ntest {\n    _ = A;\n    _ = B;\n"
        dead, _ = check({"src/core/a.zig": two + "    B.close();\n}\n"})
        self.assertEqual([], dead)
        dead, _ = check({"src/core/a.zig": two + "}\n"})
        self.assertEqual(["src/core/a.zig:2:close", "src/core/a.zig:5:close"], dead)

    def test_declarations_in_tests_and_outside_src_are_not_checked(self) -> None:
        dead, needless = check({
            "src/core/a.zig": "test {\n    const Local = struct {\n        fn helper() void {}\n    };\n    _ = Local;\n}\n",
            "tests/b.zig": "pub fn unusedOutsideSrc() void {}\n",
        })
        self.assertEqual([], dead)
        self.assertEqual([], needless)


class NeedlessPubTests(unittest.TestCase):
    def test_a_pub_only_its_own_file_uses_is_found(self) -> None:
        _, needless = check({"src/core/a.zig": "pub fn local() void {}\ntest {\n    local();\n}\n"})
        self.assertEqual(["src/core/a.zig:1:local"], needless)

    def test_a_pub_another_file_uses_is_kept(self) -> None:
        _, needless = check({
            "src/core/a.zig": "pub fn shared() void {}\npub const limit: usize = 4;\n",
            "src/core/b.zig": 'const a = @import("a.zig");\ntest {\n    a.shared();\n    _ = @import("a.zig").limit;\n}\n',
        })
        self.assertEqual([], needless)

    def test_a_build_root_keeps_its_pub_declarations(self) -> None:
        sources = {
            "src/main.zig": "pub fn local() void {}\ntest {\n    local();\n}\n",
            "src/core/entry.zig": "pub fn local2() void {}\ntest {\n    local2();\n}\n",
            "build.zig": 'const std = @import("std");\npub fn build(b: *std.Build) void {\n    _ = b.path("src/core/entry.zig");\n}\n',
        }
        _, needless = check(sources)
        self.assertEqual([], needless)

    def test_a_file_that_lists_its_declarations_keeps_its_pub(self) -> None:
        source = "pub fn local() void {}\ntest {\n    local();\n    @import(\"std\").testing.refAllDecls(@This());\n}\n"
        _, needless = check({"src/core/a.zig": source})
        self.assertEqual([], needless)


class StdNamesTests(unittest.TestCase):
    def test_the_standard_library_names_include_the_panic_handlers_and_format(self) -> None:
        names = check_declaration_use.std_names()
        for name in ("sentinelMismatch", "format", "jsonParse", "std_options"):
            self.assertIn(name, names)


class MainTests(unittest.TestCase):
    def run_check(self, files: dict[str, str]) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "PYTHONPATH": str(REPO_ROOT)}
            subprocess.run(["git", "init", "-q"], cwd=root, env=env, check=True)
            for path, text in files.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text)
            subprocess.run(["git", "add", "-A"], cwd=root, env=env, check=True)
            return subprocess.run([sys.executable, "-B", "-m", "scripts.check_declaration_use"], cwd=root, env=env, capture_output=True, text=True)

    def test_a_tree_with_findings_fails_and_names_each_one(self) -> None:
        result = self.run_check({"src/core/a.zig": "fn neverCalledHelper() void {}\npub fn onlyHereHelper() void {}\ntest {\n    onlyHereHelper();\n}\n"})
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn("Declarations nothing uses; delete each one:\n  src/core/a.zig:1: neverCalledHelper", result.stderr)
        self.assertIn("pub declarations that only their own file uses; drop pub from each one:\n  src/core/a.zig:2: onlyHereHelper", result.stderr)

    def test_a_clean_tree_passes(self) -> None:
        result = self.run_check({"src/core/a.zig": "fn used() void {}\ntest {\n    used();\n}\n"})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stderr)


if __name__ == "__main__":
    unittest.main()
