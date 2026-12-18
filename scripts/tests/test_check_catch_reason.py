from __future__ import annotations

import contextlib
import io
import json
import pathlib
import tempfile
import unittest
from unittest import mock

from scripts import check_catch_reason as catches
from scripts import count_baseline, zig_facts

# A file with four catches that give no reason, on lines 4, 9, 19 and 25 (the
# last below a comment that belongs to another statement), and catches that
# do: on the same line, on the line above, above a statement that spans lines,
# inside the empty braces, and in tests.
COUNTED = """const std = @import("std");

pub fn run(file: std.Io.File, io: std.Io) void {
    file.sync(io) catch {};
    // A file this process just wrote stays readable when the sync fails.
    file.sync(io) catch {};
    file.sync(io) catch {}; // Sync is a hint here: the next write syncs again.
    const text = "// not a comment";
    _ = file.writeStreamingAll(io, text) catch |_| {};
    // The peer may be gone; its reader reports the cut.
    _ = file.writeStreamingAll(
        io,
        text,
    ) catch {};
    file.sync(io) catch {
        // The close below reports a failed write.
    };
    file.close(io);
    defer file.sync(io) catch {};
}

fn later(file: std.Io.File, io: std.Io) void {
    // A comment above another statement is not this catch's reason.
    file.close(io);
    file.sync(io) catch {};
}

test "a test ignores errors freely" {
    std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    const Helper = struct {
        fn drop(file: std.Io.File) void {
            file.sync(std.testing.io) catch {};
        }
    };
    _ = Helper;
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
        self.write(str(catches.BASELINE), json.dumps(counts))

    def saved(self) -> dict[str, int]:
        return json.loads((self.root / catches.BASELINE).read_text(encoding="utf-8"))

    def test_finds_only_catches_outside_tests_with_no_reason(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.write("src/b.zig", "fn f() void {\n    g() catch return;\n}\n")
        self.assertEqual(catches.unexplained(self.root), {"src/a.zig": [4, 9, 19, 25]})

    def test_a_reason_above_a_struct_literal_or_a_switch_prong_counts(self) -> None:
        self.write(
            "src/a.zig",
            "fn f(kind: Kind) void {\n"
            "    // The record is a cache; the next start writes it again.\n"
            "    save(.{\n"
            "        .kind = kind,\n"
            "    }) catch {};\n"
            "    switch (kind) {\n"
            "        // The screen is gone, so nothing is left to restore.\n"
            "        .a => leave() catch {},\n"
            "        .b => leave() catch {},\n"
            "        .c => {},\n"
            "        .d => leave() catch {},\n"
            "    }\n"
            "    a() catch {}; // A sync is a hint: the next write syncs again.\n"
            "    b() catch {};\n"
            "}\n",
        )
        self.assertEqual(catches.unexplained(self.root), {"src/a.zig": [11, 14]})

    def test_a_comment_in_a_string_is_no_reason(self) -> None:
        self.write("src/a.zig", 'fn f(w: anytype) void {\n    w.writeAll("// later") catch {};\n}\n')
        self.assertEqual(catches.unexplained(self.root), {"src/a.zig": [2]})

    def test_counts_that_match_the_baseline_pass(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 4})
        self.assertEqual(catches.check(self.root), [])

    def test_a_new_catch_without_a_reason_fails_and_names_its_file_and_lines(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.write("src/core/c.zig", "fn f() void {\n    g() catch {};\n}\n")
        self.baseline({"src/a.zig": 4})
        problems = catches.check(self.root)
        self.assertIn("R3.1", problems[0])
        self.assertEqual(problems[1:], ["src/core/c.zig: 1 without a reason, 0 allowed, on lines 2"])

    def test_a_new_catch_fails_even_when_another_file_dropped_one(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.write("src/core/c.zig", "fn f() void {\n    g() catch {};\n}\n")
        self.baseline({"src/a.zig": 5})
        self.assertEqual(catches.check(self.root)[1:], ["src/core/c.zig: 1 without a reason, 0 allowed, on lines 2"])

    def test_write_refuses_a_new_catch(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 3})
        self.assertNotEqual(catches.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 3})

    def test_a_fixed_catch_fails_until_the_baseline_drops(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 5, "src/gone.zig": 2})
        problems = catches.check(self.root)
        self.assertIn("--write", problems[0])
        self.assertEqual(problems[1:], ["src/a.zig: 4 without a reason, 5 in the file", "src/gone.zig: 0 without a reason, 2 in the file"])
        self.assertEqual(catches.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 4})
        self.assertEqual(catches.check(self.root), [])

    def test_a_missing_baseline_fails_and_write_makes_it(self) -> None:
        self.write("src/a.zig", COUNTED)
        (self.root / catches.BASELINE).parent.mkdir()
        self.assertIn("is missing", catches.check(self.root)[0])
        self.assertEqual(catches.check(self.root, write=True), [])
        self.assertEqual(self.saved(), {"src/a.zig": 4})

    def test_a_baseline_that_is_not_counts_is_refused(self) -> None:
        self.write("src/a.zig", COUNTED)
        for text in ("{not json", "[4]", '{"src/a.zig": "4"}', '{"src/a.zig": -1}'):
            with self.subTest(text=text):
                self.write(str(catches.BASELINE), text)
                with self.assertRaises(count_baseline.BaselineError):
                    catches.check(self.root)

    def test_main_exits_0_1_or_2_and_shows_an_error_safely(self) -> None:
        self.write("src/a.zig", COUNTED)
        self.baseline({"src/a.zig": 4})

        def run(argv: list[str]) -> tuple[int, str]:
            stderr = io.StringIO()
            with mock.patch.object(catches, "REPO_ROOT", self.root), contextlib.redirect_stderr(stderr):
                return catches.main(argv), stderr.getvalue()

        self.assertEqual((0, ""), run(["check_catch_reason"]))
        self.assertEqual(2, run(["check_catch_reason", "--bad"])[0])
        self.baseline({"src/a.zig": 3})
        self.assertEqual(1, run(["check_catch_reason"])[0])
        with mock.patch.object(catches, "check", side_effect=zig_facts.FactsError("src/\x1b[31ma.zig: cannot read")):
            code, said = run(["check_catch_reason"])
        self.assertEqual((1, "check_catch_reason: src/\\x1b[31ma.zig: cannot read\n"), (code, said))


class RepositoryTests(unittest.TestCase):
    def test_the_repository_matches_its_baseline(self) -> None:
        self.assertEqual(catches.check(catches.REPO_ROOT), [])


if __name__ == "__main__":
    unittest.main()
