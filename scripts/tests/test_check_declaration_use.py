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

    def test_a_hook_the_standard_library_looks_up_keeps_its_pub(self) -> None:
        sources = {
            "src/core/row.zig": "id: u32,\npub fn format(self: @This(), w: anytype) !void {\n    _ = self;\n    _ = w;\n}\n",
            "src/core/sub/root.zig": "pub fn main() void {}\npub const std_options = .{};\npub fn local() void {}\ntest {\n    local();\n}\n",
        }
        _, needless = check(sources, STD | {"main", "std_options"})
        self.assertEqual(["src/core/sub/root.zig:3:local"], needless)

    def test_a_file_directly_in_src_is_checked_like_any_other(self) -> None:
        _, needless = check({"src/fetch_state.zig": "pub const Step = enum { read };\ntest {\n    _ = Step.read;\n}\n"})
        self.assertEqual(["src/fetch_state.zig:1:Step"], needless)

    def test_a_file_that_compiles_its_declarations_keeps_its_pub(self) -> None:
        source = "pub fn local() void {}\ntest {\n    local();\n    @import(\"std\").testing.refAllDecls(@This());\n}\n"
        _, needless = check({"src/core/a.zig": source})
        self.assertEqual([], needless)

    def test_a_file_another_file_compiles_keeps_its_pub(self) -> None:
        _, needless = check({
            "src/core/a.zig": 'test {\n    @import("std").testing.refAllDecls(@import("b.zig"));\n}\n',
            "src/core/b.zig": "pub fn local() void {}\ntest {\n    local();\n}\n",
        })
        self.assertEqual([], needless)


class ReflectionTests(unittest.TestCase):
    def test_declarations_another_file_lists_are_used_and_keep_their_pub(self) -> None:
        dead, needless = check({
            "src/core/cmds.zig": "pub fn cmdAlpha() void {}\npub fn cmdBeta() void {}\nfn neverCalled() void {}\n",
            "src/core/run.zig": 'const cmds = @import("cmds.zig");\ntest {\n    inline for (@typeInfo(cmds).@"struct".decls) |d| @field(cmds, d.name)();\n}\n',
        })
        self.assertEqual(["src/core/cmds.zig:3:neverCalled"], dead)
        self.assertEqual([], needless)

    def test_a_listing_reaches_the_pub_declarations_of_a_file_that_imports_it(self) -> None:
        dead, needless = check({
            "src/core/registry.zig": 'const std = @import("std");\npub fn runAll(comptime T: type) void {\n    inline for (comptime std.meta.declarations(T)) |d| @field(T, d.name)();\n}\n',
            "src/core/hooks.zig": 'const registry = @import("registry.zig");\npub fn onStart() void {}\ntest {\n    registry.runAll(@This());\n}\n',
        })
        self.assertEqual([], dead)
        self.assertEqual([], needless)

    def test_a_listing_through_an_alias_or_across_lines_is_seen(self) -> None:
        listers = {
            "alias": 'const m = @import("std").meta;\ntest {\n    inline for (comptime m.declarations(cmds)) |d| @field(cmds, d.name)();\n}\n',
            "next line": 'const std = @import("std");\ntest {\n    inline for (comptime std.meta\n        .declarations(cmds)) |d| @field(cmds, d.name)();\n}\n',
        }
        for form, lister in listers.items():
            with self.subTest(form=form):
                dead, needless = check({
                    "src/core/cmds.zig": "pub fn cmdAlpha() void {}\n",
                    "src/core/run.zig": 'const cmds = @import("cmds.zig");\n' + lister,
                })
                self.assertEqual([], dead)
                self.assertEqual([], needless)

    def test_name_parts_from_the_middle_a_const_or_a_format_string_are_used(self) -> None:
        lookups = {
            "middle": 'fn has(comptime a: []const u8, comptime b: []const u8) bool {\n    return @hasDecl(hooks, a ++ "Mid" ++ b);\n}\ntest {\n    _ = has("want", "Up");\n}\n',
            "const": 'fn has(comptime ev: []const u8) bool {\n    const name = "want" ++ ev;\n    return @hasDecl(hooks, name);\n}\ntest {\n    _ = has("MidUp");\n}\n',
            "format": 'const std = @import("std");\nfn has(comptime ev: []const u8) bool {\n    return @hasDecl(hooks, std.fmt.comptimePrint("{s}Up", .{ev}));\n}\ntest {\n    _ = has("wantMid");\n}\n',
        }
        for form, lookup in lookups.items():
            with self.subTest(form=form):
                dead, needless = check({
                    "src/core/hooks.zig": "pub fn wantMidUp() void {}\n",
                    "src/core/fire.zig": 'const hooks = @import("hooks.zig");\n' + lookup,
                })
                self.assertEqual([], dead)
                self.assertEqual([], needless)

    def test_a_const_literal_or_a_multiline_literal_joined_in_the_call_is_a_name_part(self) -> None:
        lookups = {
            "const before": 'const prefix = "onZzq";\nfn has(comptime ev: []const u8) bool {\n    return @hasDecl(hooks, prefix ++ ev);\n}\ntest {\n    _ = has("Save");\n}\n',
            "const after": 'const tail = "ZzqSave";\nfn has(comptime ev: []const u8) bool {\n    return @hasDecl(hooks, ev ++ tail);\n}\ntest {\n    _ = has("on");\n}\n',
            "multiline const": 'const prefix =\n    \\\\onZzq\n;\nfn has(comptime ev: []const u8) bool {\n    return @hasDecl(hooks, prefix ++ ev);\n}\ntest {\n    _ = has("Save");\n}\n',
            "multiline in call": 'fn has(comptime ev: []const u8) bool {\n    return @hasDecl(hooks,\n        \\\\onZzq\n    ++ ev);\n}\ntest {\n    _ = has("Save");\n}\n',
        }
        for form, lookup in lookups.items():
            with self.subTest(form=form):
                dead, needless = check({
                    "src/core/hooks.zig": "pub fn onZzqSave() void {}\n",
                    "src/core/fire.zig": 'const hooks = @import("hooks.zig");\n' + lookup,
                })
                self.assertEqual([], dead)
                self.assertEqual([], needless)

    def test_a_sentence_joined_with_plus_plus_gives_no_name_part(self) -> None:
        dead, _ = check({
            "src/core/a.zig": 'fn settingNeverRead() void {}\nfn has(comptime name: []const u8) bool {\n    if (!@hasField(struct { x: u8 }, name)) @compileError("no setting " ++ name ++ " here");\n    return true;\n}\ntest {\n    _ = has("x");\n}\n',
        })
        self.assertEqual(["src/core/a.zig:1:settingNeverRead"], dead)

    def test_a_name_built_with_plus_plus_is_used_and_keeps_its_pub(self) -> None:
        dead, needless = check({
            "src/core/hooks.zig": "pub fn onOpen() void {}\npub fn getCircle() u32 {\n    return 1;\n}\nfn unrelated() void {}\n",
            "src/core/fire.zig": 'const hooks = @import("hooks.zig");\nfn fire(comptime ev: []const u8) void {\n    if (@hasDecl(hooks, "on" ++ ev)) @field(hooks, "on" ++ ev)();\n}\nfn get(comptime name: []const u8) u32 {\n    return @field(hooks, "get" ++ name)();\n}\ntest {\n    fire("Open");\n    _ = get("Circle");\n}\n',
        })
        self.assertEqual(["src/core/hooks.zig:5:unrelated"], dead)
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
