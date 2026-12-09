from __future__ import annotations

import io
import json
import pathlib
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

from scripts import check_cli_shape


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]

COMMANDS = """\
pub const top_level_flags = [_]TopLevelFlag{
    .{
        .usage = "--model <id>",
        .description = "Override the model",
    },
    .{
        .usage = "--fast, --no-fast",
        .description = "Turn Fast mode on or off",
    },
};

const specs = .{
    .{
        .kind = .ask,
        .token = "ask",
        .options = &.{
            .{ .flag = "--model <id>", .description = "Override the model" },
            json_option,
        },
    },
    .{
        .kind = .acp,
        .token = "acp",
    },
};
"""

CLI_SURFACE = """\
fn parseGlobalLaunchArgs(args: []const []const u8) void {
    var parser: cli_flags.Parser = .initPrefix(&builtin_commands.launch_options, args);
    _ = &parser;
}
"""

CLI_ASK = """\
fn parseAskOptions(args: []const []const u8) void {
    var parser: cli_flags.Parser = .init(&builtin_commands.ask_options, args);
    _ = &parser;
}

fn wantsJson(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) return true;
    }
    return false;
}

test "tests may use odd arguments" {
    _ = "--Weird_Flag";
    _ = "FX_ONLY_IN_TESTS";
    _ = std.mem.eql(u8, arg, "--only-in-tests");
    _ = .{ .text = "}" };
}
"""

SETTINGS_KEYS = """\
pub const keys = [_]Key{
    .{ .name = "max_agent_steps", .where = .project_safe },
    .{ .name = "model", .where = .profile },
};
"""

CONFIG_RUNTIME = """\
fn parseProfileOnlyFields(root: std.json.Value) void {
    if (root.object.get("model")) |value| {
        _ = value;
    }
}

fn parseProjectSafeFields(root: std.json.Value) void {
    if (root.object.get("max_agent_steps")) |value| {
        _ = value;
    }
}
"""

ACP_SESSIONS = r"""fn writeModelOption(w: *std.Io.Writer) !void {
    try w.writeAll("{\"id\":\"model\",\"name\":\"Model\",\"type\":\"select\"}");
}
"""

VERSION_FILE = 'pub const version = "0.0.14";\n'
COMMAND_SPECS = 'pub const old_spelling_removal = "0.0.17";\n'

ACP_SERVER = """\
fn handleSetConfigOption() void {
    if (std.mem.eql(u8, config_id, "model")) {}
}
"""

LIBFX_TYPES = """\
export interface FxModelOptions {
  /** Model ID. */
  id: string;
}
"""

ENV = """\
const model = io_mod.getenv("FX_MODEL");
const home = io_mod.getenv("HOME");
"""

DOCTOR_AREAS = """\
pub const Area = enum {
    install,
    sessions,

    pub inline fn command(comptime area: Area) []const u8 {
        return "fx doctor " ++ @tagName(area);
    }
};
"""

ENV_SETTINGS = """\
pub fn collect(arena: Allocator) ![]Override {
    if (env.modelOverride()) |value| try list.append(arena, .{ .variable = "FX_MODEL", .key = "model", .value = value });
    return list.toOwnedSlice(arena);
}
"""


def registry() -> dict:
    return {
        "env": {"FX_MODEL": {"job": "setting-override", "stability": "stable", "reader": "src/env.zig"}},
        "not_env": {},
        "external_env": ["HOME"],
        "hand_parsed_flags": {"--json": "picks the error format"},
        "run_options": {
            "model": {"flag": "--model", "setting": "model", "env": "FX_MODEL", "acp": "model", "libfx": "model.id"},
        },
        "exceptions": {"flag_names": {}, "setting_keys": {}},
    }


class CheckCliShapeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.files = {
            check_cli_shape.COMMANDS: COMMANDS,
            check_cli_shape.CLI_SURFACE: CLI_SURFACE,
            check_cli_shape.CLI_ASK: CLI_ASK,
            check_cli_shape.CONFIG_RUNTIME: CONFIG_RUNTIME,
            check_cli_shape.ENV_SETTINGS: ENV_SETTINGS,
            check_cli_shape.SETTINGS_KEYS: SETTINGS_KEYS,
            check_cli_shape.ACP_SESSIONS: ACP_SESSIONS,
            check_cli_shape.ACP_SERVER: ACP_SERVER,
            check_cli_shape.VERSION_FILE: VERSION_FILE,
            check_cli_shape.COMMAND_SPECS: COMMAND_SPECS,
            check_cli_shape.LIBFX_TYPES: LIBFX_TYPES,
            check_cli_shape.DOCTOR_AREAS: DOCTOR_AREAS,
            "src/env.zig": ENV,
        }
        self.registry = registry()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_check(self) -> list[check_cli_shape.Problem]:
        for path, text in self.files.items():
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        registry_path = self.root / check_cli_shape.REGISTRY
        registry_path.parent.mkdir(parents=True, exist_ok=True)
        registry_path.write_text(json.dumps(self.registry))
        return check_cli_shape.Checker(self.root).run()

    def edit(self, path: str, old: str, new: str) -> None:
        self.assertIn(old, self.files[path])
        self.files[path] = self.files[path].replace(old, new, 1)

    def assertOnly(self, problems: list[check_cli_shape.Problem], check: str, fragment: str) -> None:
        self.assertEqual(1, len(problems), [problem.render() for problem in problems])
        self.assertEqual(check, problems[0].check)
        self.assertIn(fragment, problems[0].message)

    def test_only_the_white_space_zig_reads_separates_tokens(self) -> None:
        # Python's \s also takes a form feed, a vertical tab, and a no-break
        # space, which Zig rejects (scripts/zig_imports.py WHITESPACE).
        # Each pattern that reads white space: the flag first or second, the
        # flag through a named constant either way, and the constant itself.
        def found(space: str) -> list[object]:
            return [
                check_cli_shape.compared_flags(f'std.mem.eql(u8,{space}"--x", arg)', {}),
                check_cli_shape.compared_flags(f'std.mem.eql(u8, arg,{space}"--x")', {}),
                check_cli_shape.compared_flags(f'std.mem.eql(u8,{space}x_flag{space}, arg)', {"x_flag": "--x"}),
                check_cli_shape.compared_flags(f'std.mem.eql(u8, arg,{space}x_flag)', {"x_flag": "--x"}),
                [m.group(1, 2) for m in check_cli_shape.FLAG_CONSTANT.finditer(f'const{space}x_flag{space}={space}"--x";')],
            ]

        for space in ("\t", "\r\n    ", " "):
            with self.subTest(space=repr(space)):
                self.assertEqual([["--x"], ["--x"], ["--x"], ["--x"], [("x_flag", "--x")]], found(space))
                self.assertIsNotNone(check_cli_shape.TEST_START.match(f'{space.strip(" ")}test "x" {{'))
        for space in ("\x0c", "\x0b", "\u00a0"):
            with self.subTest(space=repr(space)):
                self.assertEqual([[], [], [], [], []], found(space))
                self.assertIsNone(check_cli_shape.TEST_START.match(f'{space}test "x" {{'))
        # The function header that `function_body` looks for, with the space
        # in each place it can be.
        headers = ("{s}pub fn collect() void {{", "pub{s}fn collect() void {{", "pub fn{s}collect() void {{", "pub fn collect{s}() void {{")
        for space in ("\t", " "):
            for header in headers:
                with self.subTest(space=repr(space), header=header):
                    lines = check_cli_shape.non_test_lines("a.zig", header.format(s=space) + "\n}\n")
                    self.assertEqual(2, len(check_cli_shape.function_body(lines, "collect")))
        for space in ("\x0c", "\x0b", "\u00a0"):
            for header in headers:
                with self.subTest(space=repr(space), header=header):
                    lines = check_cli_shape.non_test_lines("a.zig", header.format(s=space) + "\n}\n")
                    with self.assertRaises(check_cli_shape.ShapeSourceError):
                        check_cli_shape.function_body(lines, "collect")

    def test_code_only_is_linear_on_unclosed_quotes(self) -> None:
        # One line of 20,000 unclosed quote pairs. A closed-only pattern
        # retries from every quote, which is quadratic: seconds here.
        cases = {
            "double": '"\\' * 20_000,
            "single then double": "'\"\\" * 20_000,
            # A closed-only char pattern backtracks over each way to pair these.
            "backslashes in a char": "'" + "\\" * 40,
            "backslashes in a string": '"' + "\\" * 40,
        }
        for label, line in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                check_cli_shape.code_only(line)
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 1.0, f"{label} took {elapsed:.2f} s")

    def test_code_only_drops_strings_chars_and_comments_and_keeps_code(self) -> None:
        self.assertEqual('f("", \' \') {', check_cli_shape.code_only('f("{", \'}\') {'))
        self.assertEqual('x = ""; {', check_cli_shape.code_only('x = "a\\\\"; {'))
        self.assertEqual("x = 1; ", check_cli_shape.code_only('x = 1; // "{'))
        self.assertEqual('x = ""', check_cli_shape.code_only('x = "a { b'))
        self.assertEqual("x = ' '", check_cli_shape.code_only("x = 'a { b"))
        self.assertEqual("if (c == ' ') {", check_cli_shape.code_only("if (c == '\"') {"))
        self.assertEqual('x = ""; {', check_cli_shape.code_only('x = "\'"; {'))

    def test_code_only_reads_a_quote_inside_a_char_before_a_string(self) -> None:
        self.assertEqual("if (c == ' ') f(\"\"); {", check_cli_shape.code_only("if (c == '\"') f(\"}\"); {"))

    def test_code_only_ends_an_unclosed_literal_after_a_backslash(self) -> None:
        self.assertEqual('x = ""', check_cli_shape.code_only('x = "a\\'))
        self.assertEqual("x = ' '", check_cli_shape.code_only("x = 'a\\"))
        self.assertEqual("    ", check_cli_shape.code_only("    \\\\ {"))

    def test_code_only_drops_a_multiline_string_line_only_to_its_end(self) -> None:
        self.assertEqual("\ny = {", check_cli_shape.code_only("\\\\ x\ny = {"))
        self.assertEqual("const s = ", check_cli_shape.code_only("const s = \\\\ab {"))
        self.assertEqual('x = ""', check_cli_shape.code_only('x = "\\\\ {"'))

    def test_code_only_never_crosses_a_line(self) -> None:
        self.assertEqual('x = ""\ny = {', check_cli_shape.code_only('x = "a\ny = {'))
        self.assertEqual("x = ' '\ny = {", check_cli_shape.code_only("x = 'a\ny = {"))

    def test_clean_tree_passes_and_test_blocks_are_ignored(self) -> None:
        self.assertEqual([], self.run_check())

    def test_unregistered_env_var_fails(self) -> None:
        self.files["src/env.zig"] += 'const extra = io_mod.getenv("FX_FAST_DIFF");\n'
        problems = self.run_check()
        self.assertOnly(problems, "env", "FX_FAST_DIFF is not in")
        self.assertEqual(("src/env.zig", 3), (problems[0].path, problems[0].number))

    def test_a_problem_is_on_its_line_as_zig_counts_lines(self) -> None:
        # The deep review of #4221: str.splitlines() also broke at U+2028 and
        # the others below, and read_text() made a lone carriage return a line
        # feed, so every problem after one was reported a line too late.
        env = self.files["src/env.zig"] + 'const extra = io_mod.getenv("FX_FAST_DIFF");\n'
        for odd in ("\u2028", "\u2029", "\u0085", "\x1c", "\x1d", "\x1e", "\x0b", "\x0c", "\r"):
            with self.subTest(odd=repr(odd)):
                self.files["src/env.zig"] = f"// a note{odd}that Zig reads as one line\n" + env
                problems = self.run_check()
                self.assertOnly(problems, "env", "FX_FAST_DIFF is not in")
                self.assertEqual(("src/env.zig", 4), (problems[0].path, problems[0].number))

    def test_env_name_read_through_a_constant_still_counts(self) -> None:
        self.files["src/env.zig"] += 'const name = "FX_HIDDEN";\nconst value = io_mod.getenv(name);\n'
        self.assertOnly(self.run_check(), "env", "FX_HIDDEN is not in")

    def test_not_env_literal_is_accepted_and_stale_entries_fail(self) -> None:
        self.files["src/env.zig"] += 'const service = "FX_KEYCHAIN_SERVICE";\n'
        self.registry["not_env"] = {"FX_KEYCHAIN_SERVICE": "keychain service name"}
        self.assertEqual([], self.run_check())
        self.registry["not_env"]["FX_GONE"] = "no longer used"
        self.assertOnly(self.run_check(), "env", "not_env lists FX_GONE")

    def test_stale_and_malformed_env_entries_fail(self) -> None:
        self.registry["env"]["FX_TEST_GONE"] = {"job": "test", "stability": "internal"}
        self.assertOnly(self.run_check(), "env", "FX_TEST_GONE is registered but no longer appears")
        del self.registry["env"]["FX_TEST_GONE"]
        self.registry["env"]["FX_MODEL"]["job"] = "setting"
        self.assertOnly(self.run_check(), "env", "FX_MODEL has job 'setting'")

    def test_test_hooks_and_only_test_hooks_use_the_test_prefix(self) -> None:
        self.files["src/env.zig"] += 'const hook = io_mod.getenv("FX_E2E_GATEWAY_CHAT_URL");\n'
        self.registry["env"]["FX_E2E_GATEWAY_CHAT_URL"] = {"job": "test", "stability": "internal"}
        self.assertOnly(self.run_check(), "env", "FX_E2E_GATEWAY_CHAT_URL has job 'test'")
        self.files["src/env.zig"] = self.files["src/env.zig"].replace("FX_E2E_", "FX_TEST_")
        self.registry["env"]["FX_TEST_GATEWAY_CHAT_URL"] = self.registry["env"].pop("FX_E2E_GATEWAY_CHAT_URL")
        self.assertEqual([], self.run_check())
        self.registry["env"]["FX_TEST_GATEWAY_CHAT_URL"]["job"] = "integration"
        self.assertOnly(self.run_check(), "env", "FX_TEST_GATEWAY_CHAT_URL has job 'integration'")

    def test_a_setting_override_is_read_by_name_only_in_its_reader(self) -> None:
        # Each form of a read counts, in any file but the reader.
        for read in ('io_mod.getenv("FX_MODEL")', 'io_mod.envOverrideText("FX_MODEL")', 'envBoolOverride("FX_MODEL")'):
            with self.subTest(read=read):
                self.files["src/ui/theme.zig"] = f"const raw = {read};\n"
                problems = self.run_check()
                self.assertOnly(problems, "env", "FX_MODEL is read here and in its reader src/env.zig")
                self.assertEqual(("src/ui/theme.zig", 1), (problems[0].path, problems[0].number))
        # A comment and a test name the variable without reading it.
        self.files["src/ui/theme.zig"] = '// was io_mod.getenv("FX_MODEL")\ntest "x" {\n    _ = io_mod.getenv("FX_MODEL");\n}\n'
        self.assertEqual([], self.run_check())
        # A string that holds // before the read is not a comment.
        self.files["src/ui/theme.zig"] = 'const url = "http://x"; const raw = io_mod.getenv("FX_MODEL");\n'
        self.assertOnly(self.run_check(), "env", "FX_MODEL is read here")

    def test_a_reader_reads_its_setting_override_once(self) -> None:
        self.files["src/env.zig"] += 'const again = io_mod.getenv("FX_MODEL");\n'
        problems = self.run_check()
        self.assertOnly(problems, "env", "src/env.zig reads FX_MODEL more than once")
        self.assertEqual(("src/env.zig", 3), (problems[0].path, problems[0].number))

    def test_a_setting_override_names_a_reader_that_reads_it(self) -> None:
        del self.registry["env"]["FX_MODEL"]["reader"]
        self.assertOnly(self.run_check(), "env", "FX_MODEL is a setting override; name the file")
        self.registry["env"]["FX_MODEL"]["reader"] = "src/ui/theme.zig"
        self.files["src/ui/theme.zig"] = "const nothing = 0;\n"
        problems = self.run_check()
        self.assertEqual(
            ["FX_MODEL is read here and in its reader src/ui/theme.zig; call the reader, so one rule reads it",
             "FX_MODEL's reader src/ui/theme.zig does not read it by name"],
            [problem.message for problem in problems],
        )

    def test_only_a_setting_override_names_a_reader(self) -> None:
        self.files["src/env.zig"] += 'const hook = io_mod.getenv("FX_TEST_HOOK");\n'
        self.registry["env"]["FX_TEST_HOOK"] = {"job": "test", "stability": "internal", "reader": "src/env.zig"}
        self.assertOnly(self.run_check(), "env", "FX_TEST_HOOK names a reader, but only a setting override has one")

    def test_overrides_fx_config_list_reports_are_stable(self) -> None:
        self.registry["env"]["FX_MODEL"]["stability"] = "internal"
        problems = self.run_check()
        self.assertOnly(problems, "env", "FX_MODEL is an override fx config list reports")
        self.assertEqual((check_cli_shape.ENV_SETTINGS, 2), (problems[0].path, problems[0].number))
        self.registry["env"]["FX_MODEL"]["stability"] = "stable"
        self.assertEqual([], self.run_check())

    def test_unprefixed_env_var_fails_unless_listed(self) -> None:
        self.files["src/env.zig"] += 'const legacy = io_mod.getenv("FLASH_SYNC_UPDATES");\n'
        self.assertOnly(self.run_check(), "env", "FLASH_SYNC_UPDATES is read but is neither")
        self.registry["external_env"].append("FLASH_SYNC_UPDATES")
        self.assertEqual([], self.run_check())
        self.registry["external_env"].append("NOT_READ")
        self.assertOnly(self.run_check(), "env", "external_env lists NOT_READ")

    def test_flag_names_must_be_kebab_case(self) -> None:
        self.edit(check_cli_shape.COMMANDS, '"--model <id>", .description', '"--noColor", .description')
        self.assertOnly(self.run_check(), "flags", '"--noColor" must be kebab-case')

    def test_value_inside_flag_name_fails_until_excepted_and_exception_goes_stale(self) -> None:
        self.edit(
            check_cli_shape.COMMANDS,
            '.usage = "--fast, --no-fast"',
            '.usage = "--fast, --no-fast, --resume-<id>"',
        )
        self.assertOnly(self.run_check(), "flags", '"--resume-<id>" must be kebab-case')
        self.registry["exceptions"]["flag_names"]["--resume-<id>"] = "being removed"
        self.assertEqual([], self.run_check())
        self.edit(check_cli_shape.COMMANDS, ", --resume-<id>", "")
        self.assertOnly(self.run_check(), "registry", 'flag_names "--resume-<id>" no longer matches')

    def test_hand_parsed_flag_fails_until_listed(self) -> None:
        self.edit(
            check_cli_shape.CLI_SURFACE,
            "    _ = &parser;\n",
            '    _ = &parser;\n    if (std.mem.startsWith(u8, args[0], "--verbose=")) {}\n',
        )
        problems = self.run_check()
        self.assertOnly(problems, "parsing", "--verbose= is compared with an argument by hand")
        self.assertEqual((check_cli_shape.CLI_SURFACE, 4), (problems[0].path, problems[0].number))
        self.registry["hand_parsed_flags"]["--verbose="] = "a listed reason"
        self.assertEqual([], self.run_check())

    def test_hand_compare_is_found_in_either_order_and_through_constants(self) -> None:
        self.edit(
            check_cli_shape.CLI_SURFACE,
            "    _ = &parser;\n",
            '    _ = &parser;\n    if (std.mem.eql(u8, "--verbose", args[0])) {}\n',
        )
        self.assertOnly(self.run_check(), "parsing", "--verbose is compared with an argument by hand")
        self.edit(
            check_cli_shape.CLI_SURFACE,
            '    if (std.mem.eql(u8, "--verbose", args[0])) {}\n',
            '    const quiet_flag = "--quiet";\n    if (std.mem.eql(u8, args[0], quiet_flag)) {}\n',
        )
        self.assertOnly(self.run_check(), "parsing", "--quiet is compared with an argument by hand")

    def test_hand_compare_outside_the_cli_folder_fails_until_its_file_is_listed(self) -> None:
        path = "src/core/other/parse.zig"
        (self.root / "src/core/other").mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text('fn parse(arg: []const u8) bool {\n    return std.mem.eql(u8, arg, "--dry-run");\n}\n')
        self.assertOnly(self.run_check(), "parsing", "--dry-run is compared with an argument by hand")
        self.registry.setdefault("hand_parsed_files", {})[path] = "reads another program's flags"
        self.assertEqual([], self.run_check())

    def test_stale_hand_parsed_file_fails(self) -> None:
        self.registry.setdefault("hand_parsed_files", {})["src/core/gone.zig"] = "no longer compares"
        self.assertOnly(self.run_check(), "registry", 'hand_parsed_files lists "src/core/gone.zig"')

    def test_stale_hand_parsed_entry_fails(self) -> None:
        self.registry["hand_parsed_flags"]["--gone"] = "no longer compared"
        self.assertOnly(self.run_check(), "registry", 'hand_parsed_flags lists "--gone"')

    def test_settings_keys_must_be_snake_case(self) -> None:
        self.edit(
            check_cli_shape.SETTINGS_KEYS,
            '.{ .name = "model", .where = .profile },\n',
            '.{ .name = "model", .where = .profile },\n    .{ .name = "statusLine", .where = .profile },\n',
        )
        self.edit(
            check_cli_shape.CONFIG_RUNTIME,
            'fn parseProfileOnlyFields(root: std.json.Value) void {\n',
            'fn parseProfileOnlyFields(root: std.json.Value) void {\n    _ = root.object.get("statusLine");\n',
        )
        self.assertOnly(self.run_check(), "settings", '"statusLine" must be snake_case')
        self.registry["exceptions"]["setting_keys"]["statusLine"] = "being renamed"
        self.assertEqual([], self.run_check())

    def test_profile_only_key_without_project_warning_fails(self) -> None:
        self.edit(
            check_cli_shape.CONFIG_RUNTIME,
            'fn parseProfileOnlyFields(root: std.json.Value) void {\n',
            'fn parseProfileOnlyFields(root: std.json.Value) void {\n    _ = root.object.get("auto_compact_percent");\n',
        )
        problems = self.run_check()
        self.assertOnly(problems, "warnings", '"auto_compact_percent" is profile-only')
        self.assertEqual((check_cli_shape.CONFIG_RUNTIME, 2), (problems[0].path, problems[0].number))

    def test_project_safe_keys_need_no_profile_warning(self) -> None:
        self.edit(check_cli_shape.CONFIG_RUNTIME, '"max_agent_steps"', '"max_tool_result_bytes"')
        self.edit(check_cli_shape.SETTINGS_KEYS, '"max_agent_steps"', '"max_tool_result_bytes"')
        self.assertEqual([], self.run_check())

    def test_project_safe_read_missing_from_the_list_fails(self) -> None:
        self.edit(
            check_cli_shape.CONFIG_RUNTIME,
            'fn parseProjectSafeFields(root: std.json.Value) void {\n',
            'fn parseProjectSafeFields(root: std.json.Value) void {\n    _ = root.object.get("provider_strict");\n',
        )
        self.assertOnly(self.run_check(), "settings", 'may set "provider_strict"')

    def test_project_safe_entry_the_parser_does_not_read_fails(self) -> None:
        self.edit(
            check_cli_shape.SETTINGS_KEYS,
            '.{ .name = "model", .where = .profile },\n',
            '.{ .name = "model", .where = .profile },\n    .{ .name = "provider_order", .where = .project_safe },\n',
        )
        problems = self.run_check()
        self.assertOnly(problems, "settings", 'marks "provider_order" project-safe')
        self.assertEqual(check_cli_shape.SETTINGS_KEYS, problems[0].path)

    def test_missing_settings_list_is_a_source_error(self) -> None:
        self.files[check_cli_shape.SETTINGS_KEYS] = "pub const keys = [_]Key{};\n"
        with self.assertRaises(check_cli_shape.ShapeSourceError):
            self.run_check()

    def test_missing_parser_is_a_source_error(self) -> None:
        self.edit(check_cli_shape.CONFIG_RUNTIME, "fn parseProfileOnlyFields(", "fn parseProfileRenamed(")
        self.run_check_files_only()
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = check_cli_shape.main(["--root", str(self.root)])
        self.assertEqual(2, code)
        self.assertIn("cannot find fn parseProfileOnlyFields", stderr.getvalue())

    def test_a_source_error_never_writes_a_control_byte(self) -> None:
        # The deep review of #4360: main printed a caught error as it was,
        # and its text can hold a path or a name from the repository.
        stderr = io.StringIO()
        with (
            mock.patch.object(check_cli_shape, "Checker", **{"return_value.run.side_effect": check_cli_shape.ShapeSourceError("src/\x1b[31ma.zig: cannot find fn x")}),
            redirect_stderr(stderr),
        ):
            code = check_cli_shape.main(["--root", str(self.root)])
        self.assertEqual((2, "check_cli_shape: src/\\x1b[31ma.zig: cannot find fn x\n"), (code, stderr.getvalue()))

    def run_check_files_only(self) -> None:
        try:
            self.run_check()
        except check_cli_shape.ShapeSourceError:
            pass

    def test_a_text_that_sends_the_person_to_doctor_names_an_area(self) -> None:
        self.files["src/env.zig"] += "\n".join([
            "// A comment may say fx doctor.",
            'const title = "fx doctor";',
            'const prefix = "fx doctor: ";',
            'const named = "run `fx doctor sessions` for recovery guidance";',
            'const fix = "fx doctor sessions --fix";',
            'const bare = "run `fx doctor` for recovery guidance";',
            'const again = "run fx doctor again";',
            'const flag = "fx doctor --deep";',
            'const unknown = "run fx doctor mcp again";',
            'test "tests pin any text" {',
            '    _ = "run fx doctor again";',
            "}",
            "",
        ])
        problems = self.run_check()
        self.assertEqual([("doctor", line) for line in (8, 9, 10, 11)], [(p.check, p.number) for p in problems], [p.render() for p in problems])

    def test_doctor_area_names_are_the_enum_fields_only(self) -> None:
        source = "\n".join([
            "pub const Area = enum {",
            "    /// This fx, and any other fx on PATH.",
            "    install,",
            "    sessions, // the saved sessions",
            "",
            "    pub fn heading(area: Area) []const u8 {",
            "        return switch (area) {",
            '            .install => "Install",',
            '            .sessions => "Sessions",',
            "        };",
            "    }",
            "};",
            "",
        ])
        self.assertEqual(["install", "sessions"], check_cli_shape.doctor_area_names(source))
        real = check_cli_shape.zig_text.read(REPO_ROOT / check_cli_shape.DOCTOR_AREAS)
        self.assertEqual(
            ["install", "config", "auth", "mcp", "sessions", "git", "skills", "themes"],
            check_cli_shape.doctor_area_names(real),
        )

    def test_doctor_areas_with_an_empty_enum_is_a_source_error(self) -> None:
        with self.assertRaises(check_cli_shape.ShapeSourceError):
            check_cli_shape.doctor_area_names("pub const Area = enum {\n    pub fn heading() void {}\n};\n")

    def test_doctor_areas_without_their_enum_is_a_source_error(self) -> None:
        self.files[check_cli_shape.DOCTOR_AREAS] = "pub const Area = u8;\n"
        with self.assertRaises(check_cli_shape.ShapeSourceError):
            self.run_check()

    def test_real_tree_passes(self) -> None:
        problems = check_cli_shape.Checker(REPO_ROOT).run()
        self.assertEqual([], [problem.render() for problem in problems])

    def test_acp_config_option_needs_a_run_options_row(self) -> None:
        self.edit(
            check_cli_shape.ACP_SESSIONS,
            "}\n",
            '}\n\nfn writeFastOption(w: *std.Io.Writer) !void {\n    try w.writeAll("{\\\"id\\\":\\\"fast\\\",\\\"name\\\":\\\"Fast\\\"}");\n}\n',
        )
        self.assertOnly(self.run_check(), "names", 'ACP config option "fast" needs a run_options row')

    def test_old_spellings_must_go_once_fx_reaches_their_removal(self) -> None:
        self.edit(check_cli_shape.VERSION_FILE, '"0.0.14"', '"0.0.17"')
        self.assertOnly(self.run_check(), "removal", "fx 0.0.17 drops the old spellings")

    def test_removal_check_passes_when_no_spelling_is_scheduled(self) -> None:
        self.edit(check_cli_shape.COMMAND_SPECS, 'pub const old_spelling_removal = "0.0.17";\n', "")
        self.assertEqual([], self.run_check())
        self.edit(check_cli_shape.VERSION_FILE, '"0.0.14"', '"0.0.18"')
        self.assertEqual([], self.run_check())

    def test_a_scheduled_removal_still_fails_at_its_version(self) -> None:
        self.edit(check_cli_shape.COMMAND_SPECS, '"0.0.17"', '"0.0.18"')
        self.edit(check_cli_shape.VERSION_FILE, '"0.0.14"', '"0.0.18"')
        self.assertOnly(self.run_check(), "removal", "fx 0.0.18 drops the old spellings")

    def test_the_versions_are_read_from_the_bytes_of_their_files(self) -> None:
        # The deep review of #4337: check_removal read main.zig and
        # command_specs.zig with read_text(), which fails on a byte that is not
        # UTF-8, where the check reads every other Zig file as its bytes.
        self.edit(check_cli_shape.VERSION_FILE, '"0.0.14"', '"0.0.17"')
        self.run_check()
        for path in (check_cli_shape.VERSION_FILE, check_cli_shape.COMMAND_SPECS):
            target = self.root / path
            target.write_bytes(b"// \xff\n" + target.read_bytes())
        self.assertOnly(check_cli_shape.Checker(self.root).run(), "removal", "fx 0.0.17 drops the old spellings")

    def test_a_problem_prints_the_names_it_quotes_safely(self) -> None:
        # A message quotes names from the source: a control byte or a byte
        # that is not UTF-8 there is printed as \xNN.
        problem = check_cli_shape.Problem("src/a.zig", 3, "names", 'key "a\x1b[2J\udcff" is not snake_case')
        self.assertEqual('src/a.zig:3: [names] key "a\\x1b[2J\\xff" is not snake_case', problem.render())

    def test_acp_set_config_option_id_needs_a_run_options_row(self) -> None:
        self.edit(check_cli_shape.ACP_SERVER, '"model")) {}\n', '"model")) {}\n    if (std.mem.eql(u8, config_id, "fast")) {}\n')
        self.assertOnly(self.run_check(), "names", 'ACP set_config_option takes "fast"')

    def test_libfx_options_are_read_from_their_own_interface(self) -> None:
        text = "export interface FxEvent {\n  provider?: string;\n}\ninterface FxGatewayProvider<T> {\n  apiKey?: string;\n}\n"
        self.assertEqual({"apiKey"}, check_cli_shape.interface_fields(text, "FxGatewayProvider"))
        self.assertEqual({"provider"}, check_cli_shape.interface_fields(text, "FxEvent"))
        self.assertIsNone(check_cli_shape.interface_fields(text, "FxCustomProvider"))

    def test_libfx_model_option_needs_a_run_options_row(self) -> None:
        self.edit(check_cli_shape.LIBFX_TYPES, "  id: string;\n", "  id: string;\n  fast?: boolean;\n")
        self.assertOnly(self.run_check(), "names", 'libfx model option "fast" needs a run_options row')

    def test_run_options_row_must_name_a_listed_flag(self) -> None:
        self.registry["run_options"]["model"]["flag"] = "--modle"
        self.assertOnly(self.run_check(), "names", "names flag --modle")

    def test_run_options_row_must_name_a_setting_override_variable(self) -> None:
        self.registry["env"]["FX_MODEL"] = {"job": "internal", "stability": "stable"}
        self.assertOnly(self.run_check(), "names", "names FX_MODEL, which the registry doesn't list as a setting-override")


if __name__ == "__main__":
    unittest.main()
