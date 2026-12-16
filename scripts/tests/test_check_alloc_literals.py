from __future__ import annotations

import contextlib
import io
import json
import pathlib
import tempfile
import unittest
from unittest import mock

from scripts import check_alloc_literals as literals

# A file with three struct literals that leak an earlier field's allocation
# when a later field's `try` fails, on lines 4, 12 and 21: two allocating
# fields, an allocation inside an `if` before a fallible field, and a literal
# with a type name. The other literals free on each failure, allocate only in
# their last fallible field, copy into an arena, or are test code, the
# comment and the string are not code, and a switch's prongs are not fields.
# After them, two literals marked with a reason do not count, and one marked
# with no reason does, on line 85. A marker inside a string is not a comment,
# so the literal on line 96 counts. A local name is never read as an arena,
# so the literals on lines 68, 91 and 117, whose allocators a local binding
# takes from an arena, count until marked, and so do lines 104 and 112, whose
# allocators are general ones.
LEAKY = """const std = @import("std");

pub fn copyPair(alloc: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    return .{
        .first = try alloc.dupe(u8, a),
        .second = try alloc.dupe(u8, b),
    };
}

pub fn copyChunk(alloc: std.mem.Allocator, chunk: Chunk) !Chunk {
    const id: ?[]u8 = null;
    return .{
        .id = if (chunk.id) |value| try alloc.dupe(u8, value) else id,
        .count = chunk.count,
        .text = try alloc.dupe(u8, chunk.text),
    };
}

pub fn copyTyped(alloc: std.mem.Allocator, a: []const u8) !Pair {
    const extra = 1;
    return Pair{
        .first = try alloc.dupe(u8, a),
        .second = try lookUp(alloc, extra),
    };
}

pub fn copySafe(alloc: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    const first = try alloc.dupe(u8, a);
    errdefer alloc.free(first);
    return .{ .first = first, .second = try alloc.dupe(u8, b) };
}

pub fn copyLast(alloc: std.mem.Allocator, a: []const u8, n: usize) !Pair {
    return .{ .count = n, .first = try check(n), .second = try alloc.dupe(u8, a) };
}

pub fn copyArena(arena: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    return .{ .first = try arena.dupe(u8, a), .second = try arena.dupe(u8, b) };
}

pub fn describe() []const u8 {
    // .{ .first = try alloc.dupe(u8, a), .second = try alloc.dupe(u8, b) }
    return ".{ .first = try alloc.dupe(u8, a), .second = try alloc.dupe(u8, b) }";
}

fn makeTestPair(alloc: std.mem.Allocator) !Pair {
    return .{ .first = try alloc.dupe(u8, "a"), .second = try alloc.dupe(u8, "b") };
}

test "pairs" {
    const alloc = std.testing.allocator;
    const pair = try makeTestPair(alloc);
    _ = pair;
    const other: Pair = .{ .first = try alloc.dupe(u8, "a"), .second = try alloc.dupe(u8, "b") };
    _ = other;
}

pub fn label(alloc: std.mem.Allocator, kind: Kind) ![]u8 {
    return switch (kind) {
        .first => try alloc.dupe(u8, "first"),
        .second => try alloc.dupe(u8, "second"),
        .third => if (kind == .third) try alloc.dupe(u8, "x") else try alloc.dupe(u8, "y"),
    };
}

pub fn copyOwned(state: *State, a: []const u8, b: []const u8) !Pair {
    const owned = state.arena.allocator();
    return .{ .first = try owned.dupe(u8, a), .second = try owned.dupe(u8, b) };
}

pub fn copyKept(kept: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    // check_alloc_literals: `kept` is the caller's arena.
    return .{ .first = try kept.dupe(u8, a), .second = try kept.dupe(u8, b) };
}

pub fn copyKeptInline(kept: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    return .{ // check_alloc_literals: `kept` is the caller's arena.
        .first = try kept.dupe(u8, a),
        .second = try kept.dupe(u8, b),
    };
}

pub fn copyNamedLikeArena(owned: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    // check_alloc_literals:
    return .{ .first = try owned.dupe(u8, a), .second = try owned.dupe(u8, b) };
}

pub fn copyKeptState(alloc: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    var kept_state: std.heap.ArenaAllocator = .init(alloc);
    const kept = kept_state.allocator();
    return .{ .first = try kept.dupe(u8, a), .second = try kept.dupe(u8, b) };
}

pub fn copyQuoted(alloc: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    std.debug.print("// check_alloc_literals: a string is not a comment", .{});
    return .{ .first = try alloc.dupe(u8, a), .second = try alloc.dupe(u8, b) };
}

pub fn copyBesideScratch(gpa: std.mem.Allocator, a: []const u8, b: []const u8) !Pair {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    warm(@as([]const u8, a), scratch);
    return .{ .first = try gpa.dupe(u8, a), .second = try gpa.dupe(u8, b) };
}

pub fn cloneParsed(gpa: std.mem.Allocator, raw: []const u8, b: []const u8) !Pair {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const item = try parseItem(scratch, raw);
    return .{ .first = try item.clone(gpa), .second = try gpa.dupe(u8, b) };
}

pub fn buildOwned(state: *State, a: []const u8, b: []const u8) error{OutOfMemory}!Pair {
    const owned = state.arena.allocator();
    return .{ .first = try owned.dupe(u8, a), .second = try owned.dupe(u8, b) };
}
"""


class TreeTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)

    def write(self, path: str, text: str) -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def baseline(self, counts: dict[str, int]) -> None:
        self.write(str(literals.BASELINE), json.dumps(counts))

    def saved(self) -> dict[str, int]:
        return json.loads((self.root / literals.BASELINE).read_text(encoding="utf-8"))

    def test_finds_only_production_literals_that_leak_an_earlier_allocation(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.assertEqual(literals.leaks(self.root), {"src/a.zig": [4, 12, 21, 68, 85, 91, 96, 104, 112, 117]})

    def test_a_file_whose_only_leak_sits_under_a_quoted_marker_counts(self) -> None:
        self.write(
            "src/b.zig",
            'pub fn f(alloc: Allocator) !P {\n    std.debug.print("// check_alloc_literals: quoted", .{});\n'
            '    return .{ .a = try alloc.dupe(u8, "a"), .b = try alloc.dupe(u8, "b") };\n}\n',
        )
        self.assertEqual(literals.leaks(self.root), {"src/b.zig": [3]})

    def test_a_local_name_never_makes_a_literal_an_arena_copy(self) -> None:
        # From #6328's deep review, items 1 and 2: a binding in a closed
        # block, in a nested function, or of a struct with an arena field hid
        # a general allocator's literal.
        shapes = {
            "src/sibling.zig": (
                "pub fn f(state: *State, gpa: Allocator, a: []const u8, b: []const u8) !Pair {\n"
                "    {\n        const out = state.arena.allocator();\n        _ = out;\n    }\n"
                "    {\n        const out = gpa;\n"
                "        return .{ .first = try out.dupe(u8, a), .second = try out.dupe(u8, b) };\n    }\n}\n"
            ),
            "src/nested.zig": (
                "pub fn outer(state: *State, gpa: Allocator, a: []const u8, b: []const u8) !Pair {\n"
                "    const Helper = struct {\n        fn inner(s: *State) Allocator {\n"
                "            const alloc = s.arena.allocator();\n            return alloc;\n        }\n    };\n"
                "    _ = Helper.inner(state);\n    const alloc = gpa;\n"
                "    return .{ .first = try alloc.dupe(u8, a), .second = try alloc.dupe(u8, b) };\n}\n"
            ),
            "src/mixed.zig": (
                "pub fn f(backing: Allocator, a: []const u8, b: []const u8) !Pair {\n"
                "    var ctx = .{ .scratch = std.heap.ArenaAllocator.init(backing), .main = std.heap.GeneralPurposeAllocator(.{}){} };\n"
                "    const main = ctx.main.allocator();\n"
                "    return .{ .first = try main.dupe(u8, a), .second = try main.dupe(u8, b) };\n}\n"
            ),
        }
        for path, text in shapes.items():
            self.write(path, text)
        self.assertEqual(literals.leaks(self.root), {"src/mixed.zig": [4], "src/nested.zig": [10], "src/sibling.zig": [8]})

    def test_a_result_does_not_depend_on_names_or_line_breaks(self) -> None:
        # From #6328's deep review, items 3 and 4: a non-ASCII quoted name
        # shifted the parser's byte offsets, and `zig fmt` line breaks hid an
        # allocator path, so the same code gave different results.
        def body(name: str, owner: str) -> str:
            return (
                f"const @\"{name}\" = 1;\n"
                "pub fn f(state: *State, a: []const u8, b: []const u8) !Pair {\n"
                f"    const owned = {owner};\n"
                "    return .{ .first = try owned.dupe(u8, a), .second = try owned.dupe(u8, b) };\n}\n"
            )

        forms = {
            "src/plain.zig": body("cafe", "state.arena.allocator()"),
            "src/accent.zig": body("caf\u00e9", "state.arena.allocator()"),
            "src/wrapped.zig": body("cafe", "state\n        .arena\n        .allocator()"),
        }
        for path, text in forms.items():
            self.write(path, text)
        found = literals.leaks(self.root)
        self.assertEqual(found.get("src/plain.zig", []), [4])
        self.assertEqual(found.get("src/accent.zig", []), [4])
        self.assertEqual(found.get("src/wrapped.zig", []), [6])

    def test_a_wrapped_call_still_allocates(self) -> None:
        self.write(
            "src/w.zig",
            "pub fn f(gpa: Allocator, a: []const u8, b: []const u8) !Pair {\n"
            "    return .{\n        .first = try gpa\n            .dupe(u8, a),\n"
            "        .second = try gpa.dupe(u8, b),\n    };\n}\n",
        )
        self.assertEqual(literals.leaks(self.root), {"src/w.zig": [2]})

    def test_only_the_object_or_first_argument_up_to_a_paren_or_comma_says_arena(self) -> None:
        def literal(call: str) -> str:
            return f"    return .{{ .first = try {call.format('a')}, .second = try {call.format('b')} }};\n"

        self.write(
            "src/calls.zig",
            "pub fn f(self: *S, gpa: Allocator, a: []const u8, b: []const u8) !Pair {\n"
            + literal("dupeAll(self.arena.allocator(), {})")
            + literal("MY_ARENA.dupe(u8, {})")
            + literal("dupeAll(get(arena), {})")
            + literal("dupeAll(gpa, arena, {})")
            + "}\n",
        )
        self.assertEqual(literals.leaks(self.root), {"src/calls.zig": [4, 5]})

    def test_each_file_is_parsed_once(self) -> None:
        self.write("src/plain.zig", "pub fn f() void {}\n")
        self.write("src/marked.zig", "// check_alloc_literals: not a literal\npub fn g() void {}\n")
        calls = []
        real_read = literals.zig_facts.read

        def read(root: pathlib.Path, paths: list[str], **views: bool) -> dict:
            calls.append((sorted(paths), views.get("strings", False)))
            return real_read(root, paths, **views)

        with mock.patch.object(literals.zig_facts, "read", read):
            self.assertEqual(literals.leaks(self.root), {})
        parsed = [path for paths, _ in calls for path in paths]
        self.assertEqual(sorted(parsed), ["src/marked.zig", "src/plain.zig"])
        self.assertIn((["src/marked.zig"], True), calls)

    def test_a_pub_helper_is_production_code(self) -> None:
        self.write("src/a.zig", LEAKY.replace("fn makeTestPair", "pub fn makeTestPair"))
        self.assertEqual(literals.leaks(self.root), {"src/a.zig": [4, 12, 21, 47, 68, 85, 91, 96, 104, 112, 117]})

    def test_counts_that_match_the_baseline_pass(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 10})
        self.assertEqual(literals.check(self.root), ([], []))

    def test_a_new_leaky_literal_fails_and_names_its_file_and_line(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.write("src/core/c.zig", "pub fn f(alloc: Allocator) !P {\n    return .{ .a = try alloc.dupe(u8, \"a\"), .b = try alloc.alloc(u8, 2) };\n}\n")
        self.baseline({"src/a.zig": 10})
        problems, notes = literals.check(self.root)
        self.assertIn("more struct literals", problems[0])
        self.assertIn("R3.9", problems[0])
        self.assertIn("check_alloc_literals:", problems[0])
        self.assertEqual(problems[1:], ["src/core/c.zig: 1 literals, 0 allowed, on lines 2"])
        self.assertEqual(notes, [])

    def test_a_file_that_grows_fails_even_when_another_drops(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 3, "src/gone.zig": 5})
        problems, _ = literals.check(self.root)
        self.assertEqual(problems[1:], ["src/a.zig: 10 literals, 3 allowed, on lines 4, 12, 21, 68, 85, 91, 96, 104, 112, 117"])

    def test_a_file_that_drops_passes_with_a_note_until_write_lowers_it(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 11, "src/gone.zig": 1})
        problems, notes = literals.check(self.root)
        self.assertEqual(problems, [])
        self.assertIn("--write", notes[0])
        self.assertEqual(notes[1:], ["src/a.zig: 10 literals, 11 in the file", "src/gone.zig: 0 literals, 1 in the file"])
        self.assertEqual(literals.check(self.root, write=True), ([], []))
        self.assertEqual(self.saved(), {"src/a.zig": 10})
        self.assertEqual(literals.check(self.root), ([], []))

    def test_write_lets_a_literal_move_but_refuses_growth(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/old.zig": 10})
        self.assertNotEqual(literals.check(self.root)[0], [])
        self.assertEqual(literals.check(self.root, write=True), ([], []))
        self.assertEqual(self.saved(), {"src/a.zig": 10})
        self.baseline({"src/a.zig": 9})
        self.assertNotEqual(literals.check(self.root, write=True)[0], [])
        self.assertEqual(self.saved(), {"src/a.zig": 9})

    def test_a_missing_baseline_fails_and_write_makes_it(self) -> None:
        self.write("src/a.zig", LEAKY)
        (self.root / literals.BASELINE).parent.mkdir()
        self.assertIn("is missing", literals.check(self.root)[0][0])
        self.assertEqual(literals.check(self.root, write=True), ([], []))
        self.assertEqual(self.saved(), {"src/a.zig": 10})

    def test_a_baseline_that_is_not_counts_is_refused(self) -> None:
        self.write("src/a.zig", LEAKY)
        for text in ("[1]", '{"src/a.zig": -1}', '{"src/a.zig": true}', "{"):
            with self.subTest(text=text):
                self.write(str(literals.BASELINE), text)
                with self.assertRaises(literals.BaselineError):
                    literals.check(self.root)

    def test_main_exits_0_1_or_2(self) -> None:
        def run(argv: list[str]) -> tuple[int, str]:
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                return literals.main(argv, self.root), stderr.getvalue()

        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 10})
        self.assertEqual((0, ""), run(["check_alloc_literals"]))
        self.assertEqual(2, run(["check_alloc_literals", "--bad"])[0])
        self.baseline({"src/a.zig": 9})
        self.assertEqual(1, run(["check_alloc_literals"])[0])


if __name__ == "__main__":
    unittest.main()
