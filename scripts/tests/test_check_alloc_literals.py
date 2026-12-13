from __future__ import annotations

import contextlib
import io
import json
import pathlib
import tempfile
import unittest

from scripts import check_alloc_literals as literals

# A file with three struct literals that leak an earlier field's allocation
# when a later field's `try` fails, on lines 4, 12 and 21: two allocating
# fields, an allocation inside an `if` before a fallible field, and a literal
# with a type name. The other literals free on each failure, allocate only in
# their last fallible field, copy into an arena, or are test code, the
# comment and the string are not code, and a switch's prongs are not fields.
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
        self.assertEqual(literals.leaks(self.root), {"src/a.zig": [4, 12, 21]})

    def test_a_pub_helper_is_production_code(self) -> None:
        self.write("src/a.zig", LEAKY.replace("fn makeTestPair", "pub fn makeTestPair"))
        self.assertEqual(literals.leaks(self.root), {"src/a.zig": [4, 12, 21, 47]})

    def test_counts_that_match_the_baseline_pass(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 3})
        self.assertEqual(literals.check(self.root), [])

    def test_a_new_leaky_literal_fails_and_names_its_file_and_line(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.write("src/core/c.zig", "pub fn f(alloc: Allocator) !P {\n    return .{ .a = try alloc.dupe(u8, \"a\"), .b = try alloc.alloc(u8, 2) };\n}\n")
        self.baseline({"src/a.zig": 3})
        problems = literals.check(self.root)
        self.assertIn("4 struct literals", problems[0])
        self.assertIn("allows 3", problems[0])
        self.assertIn("R3.9", problems[0])
        self.assertEqual(problems[1:], ["src/core/c.zig: 1 literals, 0 allowed, on lines 2"])

    def test_write_refuses_a_new_leaky_literal(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 2})
        self.assertNotEqual(literals.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 2})

    def test_a_fixed_literal_fails_until_the_baseline_drops(self) -> None:
        self.write("src/a.zig", LEAKY)
        self.baseline({"src/a.zig": 4, "src/gone.zig": 1})
        problems = literals.check(self.root)
        self.assertIn("--write", problems[0])
        self.assertEqual(problems[1:], ["src/a.zig: 3 literals, 4 in the file", "src/gone.zig: 0 literals, 1 in the file"])
        self.assertEqual(literals.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 3})
        self.assertEqual(literals.check(self.root), [])

    def test_a_missing_baseline_fails_and_write_makes_it(self) -> None:
        self.write("src/a.zig", LEAKY)
        (self.root / literals.BASELINE).parent.mkdir()
        self.assertIn("is missing", literals.check(self.root)[0])
        self.assertEqual(literals.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 3})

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
        self.baseline({"src/a.zig": 3})
        self.assertEqual((0, ""), run(["check_alloc_literals"]))
        self.assertEqual(2, run(["check_alloc_literals", "--bad"])[0])
        self.baseline({"src/a.zig": 2})
        self.assertEqual(1, run(["check_alloc_literals"])[0])


if __name__ == "__main__":
    unittest.main()
