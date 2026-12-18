"""Checks for FXC-3924: src/protocol/acp/ has a type for each ACP v1 message.

`problems` lists what keeps src/protocol/acp/ from holding one Zig type for
each message of SCHEMA (each `$defs` entry with `x-method`), walked by one
table-driven codec:

* TYPES and SAMPLES are what scripts/gen_acp_types.py makes of SCHEMA;
* TYPES declares each message as a struct and lists it in `messages` with the
  schema's method and side, read from SCHEMA here, not from the generator;
* src/protocol/protocol.zig exports and tests acp/acp.zig, and acp.zig holds
  the two tests the second check of FXC-3924.json runs: every message has a
  type, and every sample encodes and decodes the same;
* no file in src/protocol/acp/ uses `anytype`, a comptime type parameter,
  `inline for`, `inline while` or `inline else`, type reflection, or a
  std.json parse or stringify of a type other than std.json.Value
  (fx-architect v2 rules, section 3: one table and one walker, no copy of the
  code for each type).

The code view comes from Zig's own parser (scripts/zig_facts.py), with
comments and strings blank. The tests run it on this checkout, which must
pass, and on planted trees, which must each fail.
"""

from __future__ import annotations

import json
import pathlib
import re
import shutil
import tempfile
import unittest

from scripts import gen_acp_types, zig_facts

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
SCHEMA = gen_acp_types.SCHEMA
TYPES = gen_acp_types.TYPES
SAMPLES = gen_acp_types.SAMPLES
ACP_DIR = "src/protocol/acp"
DOOR = "src/protocol/protocol.zig"
FRONT = "src/protocol/acp/acp.zig"
TESTS = (
    "every message in the ACP v1 schema has a type with the schema's method and side",
    "every ACP v1 message sample decodes and encodes back to the same bytes",
)

BANNED = (
    (re.compile(r"\banytype\b"), "anytype: use one concrete type"),
    (re.compile(r"\bcomptime\s+[A-Za-z_]\w*\s*:\s*type\b"), "a comptime type parameter: use one concrete type"),
    (re.compile(r"\binline\s+(for|while|else)\b"), "inline for, while or else: one copy of the code for each item"),
    (re.compile(r"@typeInfo\b|\bstd\.meta\.|@field\s*\("), "type reflection: describe the type in its table"),
    (
        re.compile(r"\b(parseFrom\w*|innerParse\w*)\s*\(\s*(?!std\.json\.Value\b)"),
        "a std.json parse of a type: parse std.json.Value and decode it with the table",
    ),
    (
        re.compile(r"\bStringify\.(?!value\(value, \.\{\}, w\))\w+"),
        "a std.json stringify of a type: encode with the table",
    ),
)


def schema_messages(root: pathlib.Path) -> list[tuple[str, str, str]]:
    defs = json.loads((root / SCHEMA).read_text())["$defs"]
    return [(name, body["x-method"], body["x-side"]) for name, body in defs.items() if "x-method" in body]


def line_of(code: str, offset: int) -> int:
    return code.count("\n", 0, offset) + 1


def problems(root: pathlib.Path) -> list[str]:
    root = root.resolve()
    found: list[str] = []
    try:
        generated = gen_acp_types.generate(root)
    except (gen_acp_types.SchemaError, OSError, ValueError, KeyError) as error:
        return [f"scripts/gen_acp_types.py cannot read {SCHEMA}: {error}"]
    for path, text in generated.items():
        target = root / path
        if not target.is_file() or target.read_text() != text:
            found.append(f"{path}: differs from what scripts/gen_acp_types.py makes of {SCHEMA}")
    zig_paths = sorted(str(path.relative_to(root)) for path in (root / ACP_DIR).glob("*.zig"))
    facts = zig_facts.read(root, zig_paths + [DOOR], code=True)
    unread = [f"{path}: cannot be read: {fact.error}" for path, fact in facts.items() if fact.error is not None]
    if unread or TYPES not in facts:
        return found + (unread or [f"{TYPES}: missing"])
    types_text = (root / TYPES).read_text()
    types_code = facts[TYPES].code or ""
    for name, method, side in schema_messages(root):
        if not re.search(rf"^pub const {re.escape(name)} = struct \{{", types_code, re.MULTILINE):
            found.append(f"{TYPES}: declare pub const {name} = struct, the type of schema message {name}")
        row = f'.{{ .name = "{name}", .method = "{method}", .side = .{side},'
        if row not in types_text:
            found.append(f"{TYPES}: messages has no row {row}")
    door = (root / DOOR).read_text()
    exported = re.search(r'^pub const acp = @import\("acp/acp\.zig"\);$', door, re.MULTILINE)
    tested = re.search(r'^    _ = @import\("acp/acp\.zig"\);$', door, re.MULTILINE)
    if "acp/acp.zig" not in {target for _, target in facts[DOOR].imports} or not exported or not tested:
        found.append(f'{DOOR}: export and test @import("acp/acp.zig")')
    front = (root / FRONT).read_text() if (root / FRONT).is_file() else ""
    for name in TESTS:
        if f'test "{name}"' not in front:
            found.append(f'{FRONT}: keep the test "{name}"')
    for path in zig_paths:
        code = facts[path].code or ""
        for pattern, why in BANNED:
            for match in pattern.finditer(code):
                found.append(f"{path}:{line_of(code, match.start())}: {why}")
    return found


class ThisCheckoutTests(unittest.TestCase):
    def test_each_acp_v1_message_has_a_type_walked_by_one_codec(self) -> None:
        self.assertEqual([], problems(REPO_ROOT))


class PlantedTreeTests(unittest.TestCase):
    """Each test plants one mistake in a copy of src/protocol/ and expects it found."""

    @classmethod
    def setUpClass(cls) -> None:
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.clean = pathlib.Path(folder.name) / "clean"
        shutil.copytree(REPO_ROOT / "src/protocol", cls.clean / "src/protocol")

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        shutil.copytree(self.clean / "src/protocol", self.root / "src/protocol")

    def edit(self, path: str, old: str, new: str) -> None:
        target = self.root / path
        text = target.read_text()
        self.assertIn(old, text)
        target.write_text(text.replace(old, new, 1))

    def assert_found(self, *needles: str) -> None:
        found = problems(self.root)
        for needle in needles:
            self.assertTrue(any(needle in problem for problem in found), (needle, found))

    def test_the_clean_copy_passes(self) -> None:
        self.assertEqual([], problems(self.root))

    def test_a_missing_message_type_fails(self) -> None:
        self.edit(TYPES, "pub const AuthenticateResponse = struct {", "pub const AuthenticateReply = struct {")
        self.assert_found(f"{TYPES}: differs", "declare pub const AuthenticateResponse = struct")

    def test_a_missing_messages_row_fails(self) -> None:
        text = (self.root / TYPES).read_text()
        row = next(line for line in text.splitlines() if '.name = "LogoutRequest"' in line)
        self.edit(TYPES, row + "\n", "")
        self.assert_found(f"{TYPES}: differs", 'messages has no row .{ .name = "LogoutRequest"')

    def test_a_member_named_unlike_the_schema_fails(self) -> None:
        self.edit(TYPES, '.name = "sessionId"', '.name = "sessionID"')
        self.assert_found(f"{TYPES}: differs")

    def test_an_edited_sample_fails(self) -> None:
        self.edit(SAMPLES, '"stopReason":"end_turn"', '"stopReason":"refusal"')
        self.assert_found(f"{SAMPLES}: differs")

    def test_a_schema_message_without_a_type_fails(self) -> None:
        self.edit(SCHEMA, '"x-method": "logout"', '"x-method": "logout/now"')
        self.assert_found(f"{TYPES}: differs")

    def test_a_schema_shape_the_generator_does_not_know_fails(self) -> None:
        self.edit(SCHEMA, '"format": "uint16"', '"format": "int8"')
        self.assert_found("scripts/gen_acp_types.py cannot read")

    def test_a_door_without_acp_fails(self) -> None:
        export = 'pub const acp = @import("acp/acp.zig");\n'
        test_line = '    _ = @import("acp/acp.zig");\n'
        for dropped in ((export,), (test_line,), (export, test_line)):
            with self.subTest(dropped=dropped):
                self.setUp()
                for line in dropped:
                    self.edit(DOOR, line, "const kept = 0;\n" if line == export else "")
                self.assert_found(f'{DOOR}: export and test @import("acp/acp.zig")')

    def test_a_dropped_round_trip_test_fails(self) -> None:
        for name in TESTS:
            with self.subTest(name=name):
                self.setUp()
                self.edit(FRONT, f'test "{name}"', 'test "renamed"')
                self.assert_found(f'keep the test "{name}"')

    def test_each_banned_construct_fails(self) -> None:
        plants = {
            "fn f(x: anytype) void { _ = x; }": "anytype",
            "fn f(comptime T: type) void { _ = T; }": "comptime type parameter",
            "fn f() void { inline for (.{ 1, 2 }) |x| _ = x; }": "inline for",
            "fn f() void { _ = @typeInfo(u8); }": "type reflection",
            "fn f(a: std.mem.Allocator) void { _ = std.json.parseFromSliceLeaky(types.PromptRequest, a, \"{}\", .{}); }": "std.json parse",
            "fn f(w: *std.Io.Writer) void { std.json.Stringify.value(types.PromptRequest.zero, .{}, w) catch {}; }": "std.json stringify",
        }
        for plant, needle in plants.items():
            with self.subTest(plant=plant):
                self.setUp()
                path = self.root / ACP_DIR / "codec.zig"
                path.write_text(path.read_text() + "\n" + plant + "\n")
                self.assert_found(f"{ACP_DIR}/codec.zig:", needle)

    def test_a_banned_word_in_a_comment_or_string_passes(self) -> None:
        path = self.root / ACP_DIR / "codec.zig"
        path.write_text(path.read_text() + '\n// anytype, inline for, @typeInfo\nconst note = "comptime T: type";\n')
        self.assertEqual([], problems(self.root))


if __name__ == "__main__":
    unittest.main()
