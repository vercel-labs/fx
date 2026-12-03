"""Checks scripts/zig_imports.py, the one reader of Zig imports that every
repository script uses, and scripts/zig-imports.sh, which runs it for the
module boundary checks: it finds exactly the imports Zig compiles, with their
paths decoded, reads each file name only as data, and fails when it cannot
read a file."""

from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import time
import unittest

from scripts import zig_imports

ROOT = pathlib.Path(__file__).resolve().parents[2]
HELPER = ROOT / "scripts" / "zig-imports.sh"
READER = ROOT / "scripts" / "zig_imports.py"
COMPACTOR_CHECK = ROOT / "scripts" / "check-compactor-boundary.sh"
RECOVERY_CHECK = ROOT / "scripts" / "check-recovery-boundary.sh"
RAW_CONTROL = (b"\x1b", b"\x07", b"\x9b", b"\xff")
HOSTILE = "src/;touch pwned_marker|"


def git(cwd: pathlib.Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)


class ZigImportsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.repo = pathlib.Path(self.temp.name)
        git(self.repo, "init", "-q")
        (self.repo / "scripts").mkdir()
        shutil.copy(HELPER, self.repo / "scripts" / "zig-imports.sh")
        shutil.copy(READER, self.repo / "scripts" / "zig_imports.py")
        (self.repo / "src").mkdir()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write(self, path: str, text: str) -> None:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(text.encode())

    def imports(self, *arguments: str, function: str = "zig_imports_in") -> subprocess.CompletedProcess[str]:
        # The file names reach bash as arguments, never as script text.
        script = f'set -euo pipefail; source scripts/zig-imports.sh; {function} "$@"'
        return subprocess.run(["bash", "-c", script, "bash", *arguments], cwd=self.repo, capture_output=True, text=True)

    def test_a_file_name_never_runs_as_a_command(self) -> None:
        # Perl's two-argument open, which -n and <> use, runs a name that
        # ends in | through the shell.
        self.write(HOSTILE, 'const std = @import("std");\n')
        result = self.imports("--untracked", "--", "src", function="zig_imports")
        self.assertFalse((self.repo / "pwned_marker").exists(), result.stderr)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f'{HOSTILE}:1:@import("std")\n', result.stdout)

    def test_names_that_two_argument_open_reads_another_way(self) -> None:
        for name in ("src/-", "src/ <x.zig", "src/>x.zig", "src/x.zig ", "src/|echo hi"):
            with self.subTest(name):
                self.write(name, 'const a = @import("a.zig");\n')
                result = self.imports(name)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(f'{name}:1:@import("a.zig")\n', result.stdout)

    def test_a_file_it_cannot_read_fails(self) -> None:
        result = self.imports("src/missing.zig")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("src/missing.zig", result.stderr)

    def test_every_form_zig_accepts_is_found_on_its_line(self) -> None:
        self.write(
            "src/forms.zig",
            "\n".join(
                (
                    'const a = @import("a.zig");',
                    'const b = @import ("b.zig");',
                    "const c = @import",
                    '    ("c.zig");',
                    "const d = @import // note",
                    '    ("d.zig");',
                    "const e = @import(",
                    '    "e.zig",',
                    ");",
                    'const f = @import("f.zig");\r',
                    'const g = @import_other("g.zig");',
                    "// see @import",
                    '// ("not_an_import.zig")',
                    'const h = @import("h.zig"); const i = @import("i.zig");',
                    'const j = @import("j.zig") // at the end',
                )
            ),
        )
        self.write("src/empty.zig", "")
        result = self.imports("src/forms.zig", "src/empty.zig")
        self.assertEqual(0, result.returncode, result.stderr)
        found = [line.split(":", 2)[1:] for line in result.stdout.splitlines()]
        self.assertEqual(
            [
                ["1", '@import("a.zig")'],
                ["2", '@import("b.zig")'],
                ["3", '@import("c.zig")'],
                ["5", '@import("d.zig")'],
                ["7", '@import("e.zig")'],
                ["10", '@import("f.zig")'],
                ["14", '@import("h.zig")'],
                ["14", '@import("i.zig")'],
                ["15", '@import("j.zig")'],
            ],
            found,
        )

    def test_an_import_in_a_comment_or_a_string_does_not_count_and_an_escaped_path_is_decoded(self) -> None:
        # FXC-2714: a regex over the whole text listed the first three, which
        # a check then failed on, and printed the last as written, so a check
        # that compares paths as text missed it.
        self.write(
            "src/hidden.zig",
            "\n".join(
                (
                    '// const x = @import("../ui/comment.zig");',
                    "const t =",
                    r'    \\@import("../ui/multiline.zig")',
                    ";",
                    r'const s = "@import(\"../ui/string.zig\")";',
                    r'const y = @import("..\x2fui/escaped.zig");',
                    "",
                )
            ),
        )
        result = self.imports("src/hidden.zig")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual('src/hidden.zig:6:@import("../ui/escaped.zig")' + "\n", result.stdout)

    def test_a_decoded_quote_backslash_or_line_break_stays_on_its_line(self) -> None:
        self.write("src/odd.zig", r'const a = @import("a\"b\\c\nd.zig");' + "\n")
        result = self.imports("src/odd.zig")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(r'src/odd.zig:1:@import("a\x22b\x5cc\x0ad.zig")' + "\n", result.stdout)

    def test_a_file_name_it_cannot_read_is_printed_safely(self) -> None:
        result = self.imports("src/a\x07\x1b[2J.zig")
        self.assertEqual(2, result.returncode)
        self.assertNotIn("\x07", result.stderr)
        self.assertNotIn("\x1b", result.stderr)
        self.assertIn("zig-imports: cannot read src/a\\x07\\x1b[2J.zig", result.stderr)

    def test_a_file_that_is_not_utf8_is_named_safely(self) -> None:
        (self.repo / "src" / "b\x07\x1b[2J.zig").write_bytes(b"const a = \xff;\n")
        result = self.imports("src/b\x07\x1b[2J.zig")
        self.assertEqual(2, result.returncode)
        self.assertNotIn("\x07", result.stderr)
        self.assertNotIn("\x1b", result.stderr)
        self.assertIn("zig-imports: cannot read src/b\\x07\\x1b[2J.zig: it is not UTF-8", result.stderr)

    def test_a_file_that_is_not_utf8_fails(self) -> None:
        (self.repo / "src" / "bytes.zig").write_bytes(b"const a = \xff;" + b"\n")
        result = self.imports("src/bytes.zig")
        self.assertEqual(2, result.returncode)
        self.assertIn("zig-imports: cannot read src/bytes.zig: it is not UTF-8", result.stderr)

    def test_a_boundary_check_finds_a_split_import_and_runs_no_file_name(self) -> None:
        shutil.copy(COMPACTOR_CHECK, self.repo / "scripts" / "check-compactor-boundary.sh")
        self.write("src/core/compactor/compactor.zig", "pub fn run() void {}\n")
        self.write("src/core/compactor/checkpoint.zig", "pub fn save() void {}\n")
        self.write(HOSTILE, 'const std = @import("std");\n')
        self.write("src/app.zig", 'const inner = @import // note\n    ("core/compactor/checkpoint.zig");\n')
        git(self.repo, "add", "-A")
        result = subprocess.run(
            ["bash", "scripts/check-compactor-boundary.sh"], cwd=self.repo, capture_output=True, text=True
        )
        self.assertFalse((self.repo / "pwned_marker").exists(), result.stderr)
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn('src/app.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)


    def run_bytes(self, *argv: str, stdin: bytes = b"") -> subprocess.CompletedProcess[bytes]:
        return subprocess.run(list(argv), cwd=self.repo, input=stdin, capture_output=True)

    def assert_no_raw_control(self, stderr: bytes) -> None:
        for raw in RAW_CONTROL:
            self.assertNotIn(raw, stderr)

    def test_report_writes_control_and_undecoded_bytes_as_escapes(self) -> None:
        script = "set -euo pipefail; source scripts/zig-imports.sh; report"
        result = self.run_bytes("bash", "-c", script, stdin=b"a\x1b]52;c;aGk=\x07\nb\xc2\x9b\xff\x7f\nplain\n")
        self.assertEqual(0, result.returncode)
        self.assertEqual(b"", result.stdout)
        self.assertEqual(b"a\\x1b]52;c;aGk=\\x07\nb\\x9b\\xff\\x7f\nplain\n", result.stderr)

    def test_a_boundary_check_reports_paths_and_imports_safely(self) -> None:
        shutil.copy(COMPACTOR_CHECK, self.repo / "scripts" / "check-compactor-boundary.sh")
        self.write("src/core/compactor/compactor.zig", "pub fn run() void {}\n")
        self.write("src/core/compactor/checkpoint.zig", "pub fn save() void {}\n")
        (self.repo / "src" / "app\x1b]0;x\x07.zig").write_bytes(b'const inner = @import("core/compactor/checkpoint.zig");\n')
        git(self.repo, "add", "-A")
        result = self.run_bytes("bash", "scripts/check-compactor-boundary.sh")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_no_raw_control(result.stderr)
        self.assertIn(b'src/app\\x1b]0;x\\x07.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)

    def test_a_boundary_check_reports_source_lines_safely(self) -> None:
        shutil.copy(RECOVERY_CHECK, self.repo / "scripts" / "check-recovery-boundary.sh")
        self.write("src/core/recovery/recovery.zig", "pub fn step() void {}\n")
        (self.repo / "src" / "core" / "recovery" / "plan.zig").write_bytes(
            b"const t = std.time.timestamp(); // \x1b]0;x\x07 \x9b\xff\n"
        )
        git(self.repo, "add", "-A")
        result = self.run_bytes("bash", "scripts/check-recovery-boundary.sh")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_no_raw_control(result.stderr)
        self.assertIn(b"std.time.timestamp(); // \\x1b]0;x\\x07 \\x9b\\xff", result.stderr)

    def test_a_violation_with_bytes_that_are_not_utf8_is_found(self) -> None:
        # The checks read their input as bytes, so grep matches such a line.
        shutil.copy(COMPACTOR_CHECK, self.repo / "scripts" / "check-compactor-boundary.sh")
        self.write("src/core/compactor/compactor.zig", "pub fn run() void {}\n")
        self.write("src/core/compactor/reach.zig", 'const x = @import("../\\x9b\\xff.zig");\n')
        git(self.repo, "add", "-A")
        result = self.run_bytes("bash", "scripts/check-compactor-boundary.sh")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_no_raw_control(result.stderr)
        self.assertIn(b'src/core/compactor/reach.zig:1:@import("../\\x9b\\xff.zig")', result.stderr)

    def test_a_source_path_that_is_not_utf8_is_found(self) -> None:
        shutil.copy(COMPACTOR_CHECK, self.repo / "scripts" / "check-compactor-boundary.sh")
        self.write("src/core/compactor/compactor.zig", "pub fn run() void {}\n")
        self.write("src/core/compactor/checkpoint.zig", "pub fn save() void {}\n")
        try:
            (self.repo / "src" / "app\udc9b\udcff.zig").write_bytes(b'const c = @import("core/compactor/checkpoint.zig");\n')
        except (OSError, UnicodeEncodeError):
            self.skipTest("this file system refuses file names that are not UTF-8")
        git(self.repo, "add", "-A")
        result = self.run_bytes("bash", "scripts/check-compactor-boundary.sh")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_no_raw_control(result.stderr)
        self.assertIn(b'src/app\\x9b\\xff.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)

    def test_git_grep_errors_are_reported_safely(self) -> None:
        script = 'set -euo pipefail; source scripts/zig-imports.sh; zig_imports -- "$1"'
        result = self.run_bytes("bash", "-c", script, "bash", ":(\x07\x1b[2J)src")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assert_no_raw_control(result.stderr)
        self.assertIn(b"zig-imports: git grep failed", result.stderr)

    def test_every_boundary_check_reads_bytes_from_the_start(self) -> None:
        helper = HELPER.read_text(encoding="utf-8")
        self.assertRegex(helper, r"(?m)^export LC_ALL=C$")
        for check in sorted((ROOT / "scripts").glob("check-*-boundary.sh")):
            with self.subTest(check=check.name):
                code = [line for line in check.read_text(encoding="utf-8").splitlines() if line and not line.startswith("#")]
                reads = [n for n, line in enumerate(code) if re.search(r"\b(grep|awk|sed|sort)\b", line)]
                if not reads:
                    continue  # such as check-libfx-boundary.sh, which only runs its Python check
                sourced = next((n for n, line in enumerate(code) if line.startswith("source scripts/zig-imports.sh")), None)
                self.assertIsNotNone(sourced)
                self.assertTrue(all(n > sourced for n in reads), check.name)

    def test_a_boundary_check_works_with_cdpath_exported(self) -> None:
        # With CDPATH set, bash's cd prints the folder it enters, which must
        # not become part of the helper's own folder.
        self.add_compactor_check()
        elsewhere = pathlib.Path(self.temp.name) / "elsewhere"
        (elsewhere / "scripts").mkdir(parents=True)
        result = self.compactor_check(env={**os.environ, "CDPATH": f".:{elsewhere}"})
        self.assertEqual(0, result.returncode, result.stderr)

    def test_every_boundary_check_reports_through_report(self) -> None:
        for check in sorted((ROOT / "scripts").glob("check-*-boundary.sh")):
            for number, line in enumerate(check.read_text(encoding="utf-8").splitlines(), 1):
                with self.subTest(check=check.name, line=number):
                    self.assertNotIn(">&2", line.split("#", 1)[0])

    def add_compactor_check(self) -> None:
        shutil.copy(COMPACTOR_CHECK, self.repo / "scripts" / "check-compactor-boundary.sh")
        self.write("src/core/compactor/compactor.zig", "pub fn run() void {}\n")
        self.write("src/app.zig", 'const compactor = @import("core/compactor/compactor.zig");\n')
        git(self.repo, "add", "-A")

    def compactor_check(self, env: dict | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "scripts/check-compactor-boundary.sh"], cwd=self.repo, capture_output=True, text=True, env=env
        )

    def test_the_agents_check_follows_an_import_from_a_folder_whose_name_has_a_colon(self) -> None:
        # The one-step check took a file's name up to its first colon, so it
        # followed this import from the wrong folder and missed the crossing.
        shutil.copy(ROOT / "scripts" / "check-agents-boundary.sh", self.repo / "scripts" / "check-agents-boundary.sh")
        self.write("src/core/agents/agents.zig", "pub const Agent = struct {};\n")
        self.write("src/core/agents/sub:x/a.zig", 'const helper = @import("../../../helper.zig");\n')
        self.write("src/helper.zig", 'const screen = @import("ui/screen.zig");\n')
        self.write("src/ui/screen.zig", "")
        git(self.repo, "add", "-A")
        result = subprocess.run(["bash", "scripts/check-agents-boundary.sh"], cwd=self.repo, capture_output=True, text=True)
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn("src/core/agents/sub:x/a.zig imports src/helper.zig, which imports src/ui or main.zig", result.stderr)

    def test_the_agents_check_reads_a_target_that_holds_the_text_an_import_line_has(self) -> None:
        # The target holds ":1:@import(", which the line's own split is made
        # of; only the line's own has a quote after it, so the file name and
        # the target stay whole.
        shutil.copy(ROOT / "scripts" / "check-agents-boundary.sh", self.repo / "scripts" / "check-agents-boundary.sh")
        self.write("src/core/agents/agents.zig", "pub const Agent = struct {};\n")
        self.write("src/core/agents/a.zig", 'const helper = @import("../../x:1:@import(/../helper.zig");\n')
        self.write("src/x:1:@import(/keep.zig", "")
        self.write("src/helper.zig", 'const screen = @import("ui/screen.zig");\n')
        self.write("src/ui/screen.zig", "")
        git(self.repo, "add", "-A")
        result = subprocess.run(["bash", "scripts/check-agents-boundary.sh"], cwd=self.repo, capture_output=True, text=True)
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn("src/core/agents/a.zig imports src/helper.zig, which imports src/ui or main.zig", result.stderr)

    def test_a_boundary_check_fails_when_git_grep_cannot_read_a_file(self) -> None:
        self.write("src/locked.zig", 'const a = @import("a.zig");\n')
        self.add_compactor_check()
        (self.repo / "src" / "locked.zig").chmod(0)
        try:
            (self.repo / "src" / "locked.zig").read_bytes()
        except PermissionError:
            pass
        else:
            (self.repo / "src" / "locked.zig").chmod(0o644)
            self.skipTest("this user reads a file whatever its mode, as root does")
        try:
            result = self.compactor_check()
        finally:
            (self.repo / "src" / "locked.zig").chmod(0o644)
        self.assertNotEqual(0, result.returncode, result.stdout)
        self.assertIn("git grep failed", result.stderr)

    def test_a_boundary_check_fails_when_the_reader_fails(self) -> None:
        # A python3 that fails stands for a file that cannot be read once git
        # grep has listed it.
        shims = self.repo / "shims"
        shims.mkdir()
        (shims / "python3").write_text("#!/bin/sh\necho 'zig-imports: cannot read src/app.zig' >&2\nexit 2\n")
        (shims / "python3").chmod(0o755)
        self.add_compactor_check()
        result = self.compactor_check({**os.environ, "PATH": f"{shims}{os.pathsep}{os.environ['PATH']}"})
        self.assertNotEqual(0, result.returncode, result.stdout)
        self.assertIn("cannot read", result.stderr)


class ReaderTests(unittest.TestCase):
    """The reader itself, on Zig source text."""

    def test_an_escape_out_of_unicode_range_reads_as_written_and_raises_nothing(self) -> None:
        text = 'const a = @import("\\u{110000}.zig");\nconst n = @import("\\u{FFFFFFFFFF}");\nconst b = @import("b.zig");\n'
        self.assertEqual(
            [(1, "\\u{110000}.zig"), (2, "\\u{FFFFFFFFFF}"), (3, "b.zig")],
            zig_imports.import_paths(text),
        )

    def test_hex_escapes_are_bytes_as_zig_reads_them(self) -> None:
        self.assertEqual([(1, "\u00e9.zig")], zig_imports.import_paths('const e = @import("\\xc3\\xa9.zig");\n'))

    def test_escapes_zig_rejects_read_as_written(self) -> None:
        cases = {
            '"\\xZZ.zig"': "\\xZZ.zig",
            '"a\\x"': "a\\x",
            '"\\u{D800}.zig"': "\\u{D800}.zig",
            '"\\u{DFFF}.zig"': "\\u{DFFF}.zig",
        }
        for literal, path in cases.items():
            with self.subTest(literal):
                self.assertEqual([(1, path)], zig_imports.import_paths("const a = @import(" + literal + ");\n"))

    def test_a_hex_escape_that_is_not_utf8_keeps_its_byte(self) -> None:
        [(line, path)] = zig_imports.import_paths('const a = @import("\\xff.zig");\n')
        self.assertEqual((1, b"\xff.zig"), (line, os.fsencode(path)))

    def test_an_unclosed_string_hides_no_import_on_a_later_line(self) -> None:
        for opener in ('"abc\\', '"abc', "'\\", "@\"abc"):
            with self.subTest(opener=opener):
                text = "const s = " + opener + '\nconst b = @import("b.zig");\n'
                self.assertEqual([(2, "b.zig")], zig_imports.import_paths(text))

    def test_reading_is_linear_on_unclosed_quotes(self) -> None:
        # One line of 50,000 unclosed quote pairs. A pattern that retries from
        # every quote in the line takes many seconds, so one generous bound
        # catches that without flaking on a busy CI runner.
        cases = {
            "unclosed double quotes": '"\\' * 50_000 + "\n",
            "a single quote before each double quote": "'\"\\" * 50_000 + "\n",
            "quoted names": '@"' * 50_000 + "\n",
        }
        for label, text in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                zig_imports.import_paths(text)
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 2.0, f"{label} took {elapsed:.2f} s")

    def test_reading_is_linear_on_a_long_gap_after_an_import_path(self) -> None:
        # An import call that never closes, with a long gap after its path.
        # Two gaps side by side, one before and one after an optional comma,
        # can split that gap in every way, which is quadratic: many seconds at
        # these sizes, and far under the bound when read in one pass.
        cases = {
            "spaces": '@import("a.zig"' + " " * 40_000 + "x\n",
            "line comments": '@import("a.zig"' + "//\n" * 20_000 + "x\n",
            "spaces after a comma": '@import("a.zig",' + " " * 20_000 + "x\n",
        }
        for label, text in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                self.assertEqual([], zig_imports.import_paths(text))
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 2.0, f"{label} took {elapsed:.2f} s")

    def test_only_the_white_space_zig_accepts_sits_between_the_tokens(self) -> None:
        for gap in ("\f", "\v", "\u00a0"):
            with self.subTest(gap=repr(gap)):
                self.assertEqual([], zig_imports.import_paths("@import" + gap + '("a.zig");\n'))
        # Zig's tokenizer reads a carriage return as white space, alone too.
        self.assertEqual([(1, "a.zig")], zig_imports.import_paths('@import\r\n\t ("a.zig" ,\r\n);\n'))
        self.assertEqual([(1, "a.zig")], zig_imports.import_paths('@import\r("a.zig"\r);\n'))

    def test_a_control_character_in_a_path_is_listed_as_its_zig_escape(self) -> None:
        self.assertEqual("a\\x07b", zig_imports.listed("a\x07b"))
        self.assertEqual("a\\x7fb", zig_imports.listed("a\x7fb"))
        self.assertEqual("a\\u{85}b", zig_imports.listed("a\u0085b"))
        self.assertEqual("caf\u00e9.zig", zig_imports.listed("caf\u00e9.zig"))

    def test_a_gap_and_a_trailing_comma_still_close_an_import(self) -> None:
        text = 'const a = @import( // a\n    "a.zig" // b\n    ,\n    // c\n);\nconst b = @import("b.zig" , );\n'
        self.assertEqual([(1, "a.zig"), (6, "b.zig")], zig_imports.import_paths(text))


if __name__ == "__main__":
    unittest.main()
