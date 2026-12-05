from __future__ import annotations

import json
import pathlib
import tempfile
import unittest

from scripts import check_test_sleeps as sleeps

# A file with four sleep calls in its test code, on lines 13, 21, 27 and 31:
# in a fixture and a helper that only tests use, and in two tests. The sleeps
# in `wait`, which production code uses too, and in `unused`, which nothing
# uses, are not test code, and the other names and text are not sleep calls.
COUNTED = """const std = @import("std");

pub fn run(io: std.Io) void {
    wait(io);
}

fn wait(io: std.Io) void {
    io.sleep(.fromMilliseconds(5), .awake) catch {};
}

const Fixture = struct {
    fn pause(io: std.Io) void {
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
};

test "one" {
    // io.sleep(.fromMilliseconds(5), .awake) in a comment
    const text = "std.Io.sleep(io, 5)";
    _ = text;
    try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    wait(std.testing.io);
    Fixture.pause(std.testing.io);
}

fn sleepBlocking(ms: u64) void {
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = @intCast(ms) }, null);
}

test "two" {
    sleepBlocking(1);
    _ = sleeperArgv();
    _ = sleeping();
}

fn sleeperArgv() u8 {
    return 0;
}

fn sleeping() u8 {
    return 0;
}

fn unused(io: std.Io) void {
    io.sleep(.fromMilliseconds(5), .awake) catch {};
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
        self.write(str(sleeps.BASELINE), json.dumps(counts))

    def saved(self) -> dict[str, int]:
        return json.loads((self.root / sleeps.BASELINE).read_text(encoding="utf-8"))

    def test_counts_only_sleep_calls_in_test_code(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.write("src/b.zig", 'const std = @import("std");\nfn f(io: std.Io) void {\n    io.sleep(.fromMilliseconds(5), .awake) catch {};\n}\n')
        self.assertEqual(sleeps.sleeps(self.root), {"src/a.zig": [13, 21, 27, 31]})

    def test_a_pub_helper_is_not_test_code(self) -> None:
        # Code in another file can use a pub declaration, so its sleep counts
        # as production code even when only this file's tests use it here.
        self.write("src/a.zig", 'const std = @import("std");\n\npub fn pause(io: std.Io) void {\n    io.sleep(.fromMilliseconds(5), .awake) catch {};\n}\n\ntest "t" {\n    pause(std.testing.io);\n}\n')
        self.assertEqual(sleeps.sleeps(self.root), {})

    def test_a_field_of_the_same_name_is_not_a_use(self) -> None:
        # Production code calls a method named `wait`; the top-level `wait`
        # that only a test uses is still test code.
        self.write(
            "src/a.zig",
            'const std = @import("std");\n\npub fn run(child: *std.process.Child, io: std.Io) void {\n    _ = child.wait(io) catch {};\n}\n\n'
            'fn wait(io: std.Io) void {\n    io.sleep(.fromMilliseconds(5), .awake) catch {};\n}\n\ntest "t" {\n    wait(std.testing.io);\n}\n',
        )
        self.assertEqual(sleeps.sleeps(self.root), {"src/a.zig": [8]})

    def test_a_field_method_or_enum_value_of_the_same_name_is_not_a_use(self) -> None:
        # Production code declares a field, a method and an enum value named
        # `wait`; the top-level `wait` that only a test uses is still test code.
        helper = 'fn wait(io: std.Io) void {\n    io.sleep(.fromMilliseconds(5), .awake) catch {};\n}\n\ntest "t" {\n    wait(std.testing.io);\n}\n'
        production = {
            "field": "pub const Gate = struct {\n    wait: bool = false,\n};\n",
            "method": "pub const Gate = struct {\n    pub fn wait(self: *Gate) void {\n        _ = self;\n    }\n};\n",
            "enum": "pub const State = enum { idle, wait };\n",
        }
        for kind, text in production.items():
            with self.subTest(kind=kind):
                source = 'const std = @import("std");\n\n' + text + "\n" + helper
                self.write("src/a.zig", source)
                line = source.split("\n").index("    io.sleep(.fromMilliseconds(5), .awake) catch {};") + 1
                self.assertEqual(sleeps.sleeps(self.root), {"src/a.zig": [line]})

    def test_counts_that_match_the_baseline_pass(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 4})
        self.assertEqual(sleeps.check(self.root), [])

    def test_a_new_sleep_fails_and_names_its_file_and_lines(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.write("src/core/c.zig", 'test "t" {\n    try @import("std").testing.io.sleep(.fromMilliseconds(5), .awake);\n}\n')
        self.baseline({"src/a.zig": 4})
        problems = sleeps.check(self.root)
        self.assertIn("sleep 5 times", problems[0])
        self.assertIn("allows 4", problems[0])
        self.assertIn("R7.3", problems[0])
        self.assertEqual(problems[1:], ["src/core/c.zig: 1 sleeps, 0 allowed, on lines 2"])

    def test_write_refuses_a_new_sleep(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 3})
        self.assertNotEqual(sleeps.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 3})

    def test_a_removed_sleep_fails_until_the_baseline_drops(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 5, "src/gone.zig": 2})
        problems = sleeps.check(self.root)
        self.assertIn("--write", problems[0])
        self.assertEqual(problems[1:], ["src/a.zig: 4 sleeps, 5 in the file", "src/gone.zig: 0 sleeps, 2 in the file"])
        self.assertEqual(sleeps.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 4})
        self.assertEqual(sleeps.check(self.root), [])

    def test_a_moved_sleep_needs_only_write(self) -> None:
        self.write("src/moved.zig", COUNTED)
        self.baseline({"src/a.zig": 4})
        problems = sleeps.check(self.root)
        self.assertIn("--write", problems[0])
        self.assertEqual(sleeps.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/moved.zig": 4})

    def test_a_missing_baseline_fails_and_write_makes_it(self) -> None:
        self.write("src/a.zig", COUNTED)
        (self.root / sleeps.BASELINE).parent.mkdir()
        self.assertIn("is missing", sleeps.check(self.root)[0])
        self.assertEqual(sleeps.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 4})


class RepositoryTests(unittest.TestCase):
    def test_the_repository_matches_its_baseline(self) -> None:
        self.assertEqual(sleeps.check(sleeps.REPO_ROOT), [])


if __name__ == "__main__":
    unittest.main()
