"""Tests for scripts/check_unused_imports.py on small Zig sources."""

from __future__ import annotations

import io
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr
from unittest import mock

from scripts import check_unused_imports
from scripts.tests.git_env import plain_git


def unused(source: str) -> list[str]:
    return [item.name for item in check_unused_imports.unused_in("src/a.zig", source)]


class CheckUnusedImportsTests(unittest.TestCase):
    def test_only_the_white_space_zig_reads_separates_tokens(self) -> None:
        # The white space the import reader reads, and no other: Zig rejects
        # a form feed, a vertical tab, or a no-break space between tokens, so
        # each is a token of its own and never joins the names around it.
        for gap in ("\f", "\v", "\u00a0"):
            with self.subTest(gap=repr(gap)):
                kinds = [token.kind for token in check_unused_imports.tokens(f"a{gap}b")]
                self.assertEqual(["ident", "punct", "ident"], kinds)
        kinds = [token.kind for token in check_unused_imports.tokens("a \t\r\nb")]
        self.assertEqual(["ident", "ident"], kinds)

    def test_an_import_named_in_code_is_used(self) -> None:
        self.assertEqual(unused('const std = @import("std");\nconst x = std.mem;\n'), [])

    def test_an_import_named_only_by_its_own_line_is_unused(self) -> None:
        self.assertEqual(unused('const std = @import("std");\nconst io = @import("io.zig");\npub fn f() void {\n    _ = std;\n}\n'), ["io"])

    def test_a_name_in_a_comment_or_a_string_is_no_use(self) -> None:
        source = (
            'const io = @import("io.zig");\n'
            "// io.read() here\n"
            'const text = "io.read()";\n'
            "const lines =\n"
            "    \\\\io.read()\n"
            ";\n"
            "const c = 'i';\n"
        )
        self.assertEqual(unused(source), ["io"])

    def test_a_field_a_label_and_a_member_are_no_use(self) -> None:
        source = (
            'const host = @import("host.zig");\n'
            "const State = struct {\n"
            "    host: ?*u8 = null,\n"
            "    fn get(self: *State) ?*u8 {\n"
            "        return self.host;\n"
            "    }\n"
            "};\n"
            "const e = .host;\n"
            "fn f() void {\n"
            "    host: {\n"
            "        break :host;\n"
            "    }\n"
            "}\n"
        )
        self.assertEqual(unused(source), ["host"])

    def test_continue_names_a_label_too(self) -> None:
        source = (
            'const outer = @import("outer.zig");\n'
            "fn f() void {\n"
            "    outer: while (true) {\n"
            "        continue :outer;\n"
            "    }\n"
            "}\n"
        )
        self.assertEqual(unused(source), ["outer"])

    def test_a_length_with_a_sentinel_is_a_use(self) -> None:
        self.assertEqual(unused('const max_len = @import("limits.zig").max_len;\nvar buf: [max_len:0]u8 = undefined;\n'), [])

    def test_an_escaped_quote_does_not_end_a_string(self) -> None:
        source = 'const io = @import("io.zig");\nconst text = "say \\" io.read() \\"";\n'
        self.assertEqual(unused(source), ["io"])

    def test_an_import_whose_value_goes_on_is_not_checked(self) -> None:
        self.assertEqual(unused('const v = @import("a.zig").f();\n'), [])

    def test_a_quoted_name_and_a_range_end_are_uses(self) -> None:
        self.assertEqual(unused('const n = @import("n.zig");\nconst x = @"n".value;\n'), [])
        self.assertEqual(unused('const n = @import("n.zig");\nfn f() void {\n    for (0..n) |_| {}\n}\n'), [])

    def test_an_import_of_a_field_is_checked_too(self) -> None:
        self.assertEqual(unused('const Host = @import("host.zig").Host;\n'), ["Host"])
        self.assertEqual(unused('const T = @import("a.zig").b.T;\nconst v: T = undefined;\n'), [])

    def test_a_pub_import_is_not_checked(self) -> None:
        self.assertEqual(unused('pub const io = @import("io.zig");\n'), [])

    def test_an_import_inside_a_function_or_test_is_not_checked(self) -> None:
        self.assertEqual(unused('test "a" {\n    const io = @import("io.zig");\n    _ = io;\n}\n'), [])
        self.assertEqual(unused('fn f() void {\n    const io = @import("io.zig");\n}\n'), [])

    def test_a_chosen_import_is_not_checked(self) -> None:
        self.assertEqual(unused('const m = if (true) struct {} else @import("m.zig");\n'), [])

    def test_a_brace_in_a_string_or_a_char_does_not_hide_a_top_level_import(self) -> None:
        source = 'const a = "{";\nconst b = \'{\';\nconst io = @import("io.zig");\n'
        self.assertEqual(unused(source), ["io"])

    def test_the_line_names_the_import(self) -> None:
        found = check_unused_imports.unused_in("src/a.zig", '//! A file.\n\nconst std = @import("std");\n')
        self.assertEqual(found, [check_unused_imports.UnusedImport("src/a.zig", 3, "std")])

    def test_a_git_that_cannot_start_fails_with_the_reason(self) -> None:
        # The deep review of #4526: with no git that can start on PATH, such
        # as one whose interpreter is missing, the check ended with a
        # FileNotFoundError traceback. Python tries each PATH folder in turn,
        # so PATH holds only the broken git.
        with tempfile.TemporaryDirectory() as tmp:
            git = pathlib.Path(tmp) / "git"
            git.write_text("#!/no/such/interpreter/for/git\n")
            git.chmod(0o755)
            path = os.environ["PATH"]
            os.environ["PATH"] = tmp
            try:
                with self.assertRaises(SystemExit) as raised:
                    check_unused_imports.tracked_zig_files(pathlib.Path(tmp))
            finally:
                os.environ["PATH"] = path
        self.assertTrue(str(raised.exception.code).startswith("cannot run git ls-files: "), raised.exception.code)

    def test_a_git_listing_that_fails_gives_its_status_and_reason(self) -> None:
        # The gate of #4536: outside a repository, git ls-files exits 128 and
        # the check ended with a CalledProcessError traceback.
        with tempfile.TemporaryDirectory() as tmp, plain_git():
            with self.assertRaises(SystemExit) as raised:
                check_unused_imports.tracked_zig_files(pathlib.Path(tmp))
        message = str(raised.exception.code)
        self.assertTrue(message.startswith("git ls-files failed with status 128: "), message)
        self.assertIn("not a git repository", message)

    def test_a_git_that_cannot_start_is_named_safely(self) -> None:
        # The review of #4560: the OSError text was the one message in the
        # check that did not go through display.
        failure = OSError(13, "Permission denied\x1b]52;c;aGk=\x07")
        with mock.patch.object(check_unused_imports.child_process, "run", side_effect=failure):
            with self.assertRaises(SystemExit) as raised:
                check_unused_imports.tracked_zig_files(pathlib.Path("."))
        self.assertEqual("cannot run git ls-files: Permission denied\\x1b]52;c;aGk=\\x07", raised.exception.code)

    def test_git_s_message_cannot_drive_the_terminal(self) -> None:
        # The deep review of #4540: git's message, such as a value from its
        # config or a path in .git, was printed raw, so its control bytes and
        # its bytes that are not UTF-8 reached the terminal.
        cases = {
            "an OSC 52 sequence": (b"\x1b]52;c;aGk=\x07boom\n", "\\x1b]52;c;aGk=\\x07boom", ("\x1b", "\x07")),
            "a C1 control": ("fatal: bad value '\u009b2J'\n".encode("utf-8"), "fatal: bad value '\\x9b2J'", ("\x9b",)),
            "bytes that are not UTF-8": (b"gitdir: /tmp/\xff\xfe\n", "gitdir: /tmp/\\xff\\xfe", ("\udcff", "\udcfe")),
            "no message": (b"", "", ()),
        }
        for case, (stderr, shown, raw) in cases.items():
            with self.subTest(case), tempfile.TemporaryDirectory() as tmp:
                git = pathlib.Path(tmp) / "git"
                git.write_text(f"#!{sys.executable}\nimport sys\nsys.stderr.buffer.write({stderr!r})\nsys.exit(128)\n")
                git.chmod(0o755)
                with plain_git(PATH=tmp), self.assertRaises(SystemExit) as raised:
                    check_unused_imports.tracked_zig_files(pathlib.Path(tmp))
                message = str(raised.exception.code)
                # The deep review of #4577: an empty message left ": " at
                # the end.
                self.assertEqual("git ls-files failed with status 128" + (f": {shown}" if shown else ""), message)
                for char in raw:
                    self.assertNotIn(char, message)
                message.encode("utf-8")

    def test_files_are_read_from_the_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "a.zig").write_text('const io = @import("io.zig");\n', encoding="utf-8")
            (root / "src" / "b.zig").write_text('const io = @import("io.zig");\nconst r = io.read;\n', encoding="utf-8")
            found, unreadable = check_unused_imports.unused_imports(root, ["src/a.zig", "src/b.zig"])
        self.assertEqual([(item.path, item.name) for item in found], [("src/a.zig", "io")])
        self.assertEqual(unreadable, [])

    def test_a_name_inside_a_sentinel_length_or_slice_end_is_a_use(self) -> None:
        self.assertEqual(unused('const max_len = @import("l.zig").max_len;\nvar buf: [1 + max_len:0]u8 = @splat(0);\n'), [])
        self.assertEqual(unused('const max_len = @import("l.zig").max_len;\nfn f(arr: [:0]const u8) void {\n    _ = arr[0 .. 1 + max_len : 0];\n}\n'), [])

    def test_a_comptime_value_before_a_colon_is_a_use(self) -> None:
        source = 'const max_len = @import("l.zig").max_len;\nfn f(arr: [:0]const u8) void {\n    _ = arr[0..comptime max_len :0];\n}\n'
        self.assertEqual(unused(source), [])

    def test_an_asm_template_name_is_a_use(self) -> None:
        self.assertEqual(unused('const tpl = @import("t.zig").tpl;\nfn f() void {\n    asm volatile (tpl ::: .{ .memory = true });\n}\n'), [])

    def test_a_zig_fmt_multiline_import_with_a_trailing_comma_is_checked(self) -> None:
        self.assertEqual(unused('const store = @import(\n    "store.zig",\n);\n'), ["store"])
        self.assertEqual(unused('const store = @import(\n    "store.zig",\n);\nconst s = store.open;\n'), [])

    def test_every_label_form_is_no_use(self) -> None:
        for head in ("while (true)", "for (0..1) |_|", "inline for (.{1}) |_|", "switch (1)"):
            body = "{ else => break :step, }" if head.startswith("switch") else "{ break :step; }"
            source = 'const step = @import("step.zig");\nfn f() void {\n    step: ' + head + " " + body + "\n}\n"
            self.assertEqual(unused(source), ["step"], head)

    def test_every_label_form_after_an_expression_start_is_no_use(self) -> None:
        # After `return`, only the label rule can tell the name is not a use.
        for labeled in (
            "step: { break :step 1; }",
            "step: while (true) { break :step 1; }",
            "step: for (0..1) |_| { break :step 1; } else 0",
            "step: inline for (.{1}) |_| { break :step 1; } else 0",
            "step: switch (1) { else => break :step 1, }",
        ):
            source = 'const step = @import("step.zig");\nfn f() u8 {\n    return ' + labeled + ";\n}\n"
            self.assertEqual(unused(source), ["step"], labeled)

    def test_a_field_after_a_comma_is_no_use(self) -> None:
        self.assertEqual(unused('const name = @import("name.zig");\nconst S = struct { a: u8, name: u8 };\n'), ["name"])
        self.assertEqual(unused('const name = @import("name.zig");\nconst S = struct { a: u8, comptime name: u8 = 1 };\n'), ["name"])

    def test_another_builtin_call_is_not_an_import(self) -> None:
        self.assertEqual(unused('const data = @embedFile("a.txt");\n'), [])

    def test_every_field_form_is_no_use(self) -> None:
        source = (
            'const name = @import("name.zig");\n'
            "const S = struct {\n"
            "    const other = 1;\n"
            "    name: u8 = 0,\n"
            "};\n"
            "const U = struct {\n"
            "    comptime name: u8 = 2,\n"
            "};\n"
            "const T = struct {\n"
            "    fn g() void {}\n"
            "    name: u8,\n"
            "    comptime name: u8 = 1,\n"
            "};\n"
        )
        self.assertEqual(unused(source), ["name"])

    def test_a_tag_that_shares_the_name_counts_as_a_use(self) -> None:
        # Never a false positive: a tag of the same name hides an unused import.
        self.assertEqual(unused('const limits = @import("limits.zig");\nconst E = enum { limits, other };\n'), [])

    def test_reading_is_linear_on_unclosed_quotes(self) -> None:
        # One line of 20,000 unclosed quote pairs. A closed-only string or char
        # pattern retries from every quote, which is quadratic: seconds here.
        cases = {
            "double": '"\\' * 20_000,
            "single then double": "'\"\\" * 20_000,
            "quoted names": '@"\\' * 20_000,
            # A closed-only char pattern backtracks over each way to pair these.
            "backslashes in a char": "'" + "\\" * 40,
            "backslashes in a string": '"' + "\\" * 40,
        }
        for label, line in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                check_unused_imports.tokens(line + "\n")
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 1.0, f"{label} took {elapsed:.2f} s")

    def test_checking_is_linear_in_the_number_of_imports(self) -> None:
        # Each import used once, and one unused. A scan of every token for each
        # import is quadratic: many seconds at this size.
        lines = [f'const m{i} = @import("m{i}.zig");' for i in range(20_000)]
        lines += [f"const u{i} = m{i}.x;" for i in range(1, 20_000)]
        start = time.perf_counter()
        found = check_unused_imports.unused_in("a.zig", "\n".join(lines) + "\n")
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")
        self.assertEqual([("a.zig", 1, "m0")], [(item.path, item.line, item.name) for item in found])

    def test_an_unclosed_string_ends_at_its_line(self) -> None:
        source = 'const a = @import("a.zig");\nconst s = "x\\\nconst b = a.f;\n'
        self.assertEqual(unused(source), [])
        self.assertEqual(unused('const a = @import("a.zig");\nconst s = "a.f\nconst t = 1;\n'), ["a"])
        # A char literal ends at its line too.
        self.assertEqual(unused('const a = @import("a.zig");\nconst c = \'x\nconst t = a.f;\n'), [])
        self.assertEqual(unused('const a = @import("a.zig");\nconst c = \'a.f\nconst t = 1;\n'), ["a"])
        # An unclosed quoted name names nothing, so it hides no unused import.
        self.assertEqual(unused('const ab = @import("x.zig");\nconst s = @"abc\n'), ["ab"])

    def test_an_unclosed_quoted_name_or_import_path_names_nothing(self) -> None:
        # An escaped quote at the line's end does not close the name or path.
        for text in ('@"abc\\"', '@"\\"', '@"\\\\\\"'):
            with self.subTest(text):
                self.assertEqual([], [(t.kind, t.text) for t in check_unused_imports.tokens(text + "\n")])
        self.assertEqual(unused('const @"foo\\"\n= @import("x.zig");\n'), [])
        self.assertEqual(unused('const a = @import("x.zig\n);\n'), [])
        self.assertEqual(unused('const a = @import("x.zig\\"\n);\n'), [])

    def test_a_quoted_name_is_read_with_its_escapes_decoded(self) -> None:
        # Zig compares names after decoding, so these all name one import.
        self.assertEqual(unused('const @"a b" = @import("std");\nconst t = @"a\\x20b".mem;\n'), [])
        self.assertEqual(unused('const ab = @import("x.zig");\nconst t = @"a\\x62".f;\n'), [])
        self.assertEqual(unused('const @"a\\u{62}" = @import("x.zig");\nconst t = ab.f;\n'), [])
        self.assertEqual(unused('const @"a\\x20b" = @import("x.zig");\n'), ["a b"])
        # Simple escapes decode as Zig reads them.
        self.assertEqual(unused('const @"a\\"b" = @import("x.zig");\nconst t = @"a\\x22b".f;\n'), [])
        self.assertEqual(unused('const @"a\\\\b" = @import("x.zig");\nconst t = @"a\\x5cb".f;\n'), [])
        self.assertEqual(unused('const @"a\\nb" = @import("x.zig");\nconst t = @"a\\x0ab".f;\n'), [])
        self.assertEqual(unused('const @"a\\tb" = @import("x.zig");\nconst t = @"a\\x09b".f;\n'), [])
        self.assertEqual(unused('const @"a\\\'b" = @import("x.zig");\nconst t = @"a\\x27b".f;\n'), [])

    def test_a_quoted_name_spelled_like_the_import_builtin_is_not_an_import(self) -> None:
        # Only the builtin @import starts an import; a function named @"@import" does not.
        for call in ('@"@import"', '@"\\x40import"'):
            with self.subTest(call=call):
                source = 'fn @"@import"(p: []const u8) u8 {\n    _ = p;\n    return 0;\n}\nconst x = ' + call + '("a.zig");\n'
                self.assertEqual(unused(source), [])

    def test_a_quoted_name_is_never_a_keyword_or_punctuation(self) -> None:
        # @"break", @"while" and @"." are names, however they are spelled, so
        # they do not make the name next to them a label or a member.
        cases = {
            "field named break": ('const S = struct {\n    {q}: N.mem.Allocator,\n};\n', ('@"break"', '@"\\x62reak"')),
            "sentinel named while": ('const {q0} = 0;\nconst T = [N:{q}]u8;\n', ('@"while"', '@"\\x77hile"')),
            "label named dot": ('fn f() u8 {\n    return {q}: {\n        break :{q} N.v;\n    };\n}\n', ('@"."', '@"\\x2e"')),
        }
        for label, (body, spellings) in cases.items():
            for quoted in spellings:
                with self.subTest(case=label, spelling=quoted):
                    source = 'const N = @import("x.zig");\n' + body.replace("{q0}", spellings[0]).replace("{q}", quoted)
                    self.assertEqual(unused(source), [])

    def test_an_import_with_a_quoted_field_is_an_import(self) -> None:
        for field in ('@"f"', '@"\\x66"', '@"a b"'):
            with self.subTest(field=field):
                self.assertEqual(unused('const a = @import("a.zig").' + field + ';\n'), ["a"])
                self.assertEqual(unused('const a = @import("a.zig").' + field + '.g;\nconst t = a.h;\n'), [])

    def test_a_closed_quoted_name_is_a_name(self) -> None:
        self.assertEqual(unused('const @"a b" = @import("x.zig");\nconst t = @"a b".f;\n'), [])
        self.assertEqual(unused('const @"a b" = @import("x.zig");\n'), ["a b"])

    def test_an_unclosed_literal_ends_at_a_crlf_line_end(self) -> None:
        self.assertEqual(unused('const a = @import("a.zig");\r\nconst s = "x\\\r\nconst b = a.f;\r\n'), [])
        self.assertEqual(unused("const a = @import(\"a.zig\");\r\nconst c = 'x\\\r\nconst b = a.f;\r\n"), [])

    def test_an_empty_file_has_no_imports(self) -> None:
        self.assertEqual(unused(""), [])
        self.assertEqual(unused("const"), [])


class MainTests(unittest.TestCase):
    def run_main(self, files: dict[str, bytes], delete: tuple[str, ...] = ()) -> tuple[int, str]:
        # A GIT_DIR from the developer's shell would point git at another
        # repository (the review of #4560).
        with tempfile.TemporaryDirectory() as tmp, plain_git():
            root = pathlib.Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            for path, data in files.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_bytes(data)
            subprocess.run(["git", "add", "-A"], cwd=root, check=True)
            for path in delete:
                (root / path).unlink()
            stderr = io.StringIO()
            cwd = os.getcwd()
            os.chdir(root)
            try:
                with redirect_stderr(stderr):
                    code = check_unused_imports.main([])
            finally:
                os.chdir(cwd)
            return code, stderr.getvalue()

    def test_a_git_index_file_from_the_shell_is_never_written(self) -> None:
        # The gate of #4560: git sets GIT_INDEX_FILE in a hook, and run_main's
        # `git add` wrote the developer's index through it.
        with tempfile.TemporaryDirectory() as outside:
            index = pathlib.Path(outside) / "index"
            with mock.patch.dict(os.environ, {"GIT_INDEX_FILE": str(index)}):
                code, _err = self.run_main({"src/a.zig": b"const x = 1;\n"})
            self.assertEqual(code, 0)
            self.assertFalse(index.exists())

    def test_a_clean_tree_passes_quietly(self) -> None:
        self.assertEqual(self.run_main({"src/a.zig": b'const io = @import("io.zig");\nconst r = io.read;\n'}), (0, ""))

    def test_an_unused_import_fails_and_names_its_line(self) -> None:
        code, err = self.run_main({"src/a.zig": b'const io = @import("io.zig");\n'})
        self.assertEqual(code, 1)
        self.assertIn("src/a.zig:1: io", err)

    def test_printed_names_and_paths_cannot_drive_the_terminal(self) -> None:
        # A quoted name is printed decoded, so its control bytes and the bytes
        # that are not UTF-8 are written as \xNN, as are those in a path.
        source = (
            b'const @"\\x1b[31mhi\\x1b[0m" = @import("std");\n'
            b'const @"\\x1b]52;c;aGk=\\x07" = @import("std");\n'
            b'const @"\\u{9b}2J" = @import("std");\n'
            b'const @"\\xff" = @import("std");\n'
            b'const @"a\\x7fb" = @import("std");\n'
            b'const @"a\\x01b" = @import("std");\n'
        )
        code, err = self.run_main({"src/a.zig": source, "src/b\x1b[2J.zig": b'const io = @import("io.zig");\n'})
        self.assertEqual(code, 1)
        for raw in ("\x1b", "\x07", "\x9b", "\udcff", "\x7f", "\x01"):
            self.assertNotIn(raw, err)
        for shown in (
            "src/a.zig:1: \\x1b[31mhi\\x1b[0m",
            "src/a.zig:2: \\x1b]52;c;aGk=\\x07",
            "src/a.zig:3: \\x9b2J",
            "src/a.zig:4: \\xff",
            "src/a.zig:5: a\\x7fb",
            "src/a.zig:6: a\\x01b",
            "src/b\\x1b[2J.zig:1: io",
        ):
            self.assertIn(shown, err)

    def test_a_path_that_is_not_utf8_is_checked_and_printed_safely(self) -> None:
        # Git lists the path's bytes; the bytes that are not UTF-8 print as \\xNN.
        path = "src/b\udc9b\udcff.zig"
        with tempfile.TemporaryDirectory() as tmp:
            try:
                (pathlib.Path(tmp) / "b\udc9b\udcff.zig").write_bytes(b"")
            except (OSError, UnicodeEncodeError):
                self.skipTest("this file system refuses file names that are not UTF-8")
        code, err = self.run_main({path: b'const io = @import("io.zig");\n'})
        self.assertEqual(code, 1)
        self.assertEqual(err, "Unused imports; delete each line:\n  src/b\\x9b\\xff.zig:1: io\n")

    def test_an_unreadable_path_is_printed_safely(self) -> None:
        code, err = self.run_main({"src/a\x07.zig": b"\xff\n"})
        self.assertEqual(code, 1)
        self.assertNotIn("\x07", err)
        self.assertIn("src/a\\x07.zig: not UTF-8", err)

    def test_a_file_that_cannot_be_read_fails_with_its_path_and_reason(self) -> None:
        code, err = self.run_main({"src/bad.zig": b"\xff\xfe", "src/gone.zig": b"const x = 1;\n"}, delete=("src/gone.zig",))
        self.assertEqual(code, 1)
        self.assertIn("src/bad.zig: not UTF-8", err)
        self.assertIn("src/gone.zig: cannot read", err)
        self.assertNotIn("Traceback", err)


if __name__ == "__main__":
    unittest.main()
