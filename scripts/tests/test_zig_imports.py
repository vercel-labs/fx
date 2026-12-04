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


def records(output: str) -> list[tuple[str, str, str, str]]:
    """The reader's imports: (file, line, target, shown) for each, from its
    four NUL-ended fields per import."""
    fields = output.split("\0")
    assert fields[-1] == "", f"output does not end with a NUL: {output!r}"
    fields = fields[:-1]
    assert len(fields) % 4 == 0, f"not four fields per import: {fields!r}"
    return [tuple(fields[i : i + 4]) for i in range(0, len(fields), 4)]


COMMAND_START = r"(?:^|[;&|({!`]|\b(?:then|do|else|if|elif|while|until)\b)\s*"
ASSIGNMENTS = r"((?:\w+=(?:'[^']*'|\"[^\"]*\"|[^\s;&|`()]*)\s+)*)"
CD_COMMAND = re.compile(COMMAND_START + ASSIGNMENTS + r"(?:(?:builtin|command)\s+)?(?:cd|pushd)(?=[\s;&|)`]|$)(\s+--(?=\s))?")
CDPATH_ASSIGNMENT = re.compile(r"(?:^|\s)CDPATH=('[^']*'|\"[^\"]*\"|\S*)(?=\s)")
PATH_NAME = re.compile(r"(?<![\w$-])(?:dirname|basename)(?=\s)(?!\s+--\s)")
# source and . take no -- in POSIX sh, so a script sources by an absolute
# folder or a literal path, never by a dirname that can start with -.
# dirname gives - for a script called as -/x.sh, and cd -- - goes to $OLDPWD,
# so a cd into a dirname adds /. to it.
BARE_DIRNAME_CD = re.compile(r"\b(?:cd|pushd)\s+--\s+\"?\$\(dirname\s+--\s+(?:[^()]|\$\([^()]*\))+\)\"?(?=[\s;&|)`<>]|$)")
SOURCE_COMMAND = re.compile(COMMAND_START + r"(?:source|\.)\s+(?:--\s|\"?\$\(dirname\b)")


def shell_path_problems(line: str) -> list[str]:
    """Names each cd or pushd that keeps CDPATH, has no --, or enters a bare
    dirname, each dirname or basename with no --, and each source or . of a
    dirname path or with --."""
    if line.lstrip().startswith("#"):
        return []
    problems = []
    for match in CD_COMMAND.finditer(line):
        # The last assignment wins, so it must be the one that clears CDPATH.
        cdpath = CDPATH_ASSIGNMENT.findall(" " + match.group(1))
        if not cdpath or cdpath[-1] not in ("", "''", '""'):
            problems.append("cd keeps CDPATH")
        if match.group(2) is None:
            problems.append("cd without --")
    if PATH_NAME.search(line):
        problems.append("dirname or basename without --")
    if SOURCE_COMMAND.search(line):
        problems.append("source or . of a relative dirname, or with --")
    if BARE_DIRNAME_CD.search(line):
        problems.append("cd into a bare dirname, which can be -")
    return problems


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
        self.assertEqual([(HOSTILE, "1", "std", f'{HOSTILE}:1:@import("std")')], records(result.stdout))

    def test_names_that_two_argument_open_reads_another_way(self) -> None:
        for name in ("src/-", "src/ <x.zig", "src/>x.zig", "src/x.zig ", "src/|echo hi"):
            with self.subTest(name):
                self.write(name, 'const a = @import("a.zig");\n')
                result = self.imports(name)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual([(name, "1", "a.zig", f'{name}:1:@import("a.zig")')], records(result.stdout))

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
        found = [(line, target) for _, line, target, _ in records(result.stdout)]
        self.assertEqual(
            [
                ("1", "a.zig"),
                ("2", "b.zig"),
                ("3", "c.zig"),
                ("5", "d.zig"),
                ("7", "e.zig"),
                ("10", "f.zig"),
                ("14", "h.zig"),
                ("14", "i.zig"),
                ("15", "j.zig"),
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
        self.assertEqual(
            [("src/hidden.zig", "6", "../ui/escaped.zig", 'src/hidden.zig:6:@import("../ui/escaped.zig")')],
            records(result.stdout),
        )

    def test_a_decoded_quote_backslash_or_line_break_is_whole_in_its_field_and_safe_where_shown(self) -> None:
        self.write("src/odd.zig", r'const a = @import("a\"b\\c\nd\x07.zig");' + "\n")
        result = self.imports("src/odd.zig")
        self.assertEqual(0, result.returncode, result.stderr)
        [(file, line, target, shown)] = records(result.stdout)
        self.assertEqual(("src/odd.zig", "1", 'a"b\\c\nd\x07.zig'), (file, line, target))
        self.assertEqual(r'src/odd.zig:1:@import("a"b\c\x0ad\x07.zig")', shown)

    def test_a_file_name_with_a_colon_a_line_break_or_import_text_is_whole_in_its_field(self) -> None:
        name = 'src/x:1:@import("a\nb.zig'
        self.write(name, 'const a = @import("a.zig");\n')
        result = self.imports(name)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual([(name, "1", "a.zig", 'src/x:1:@import("a\\x0ab.zig:1:@import("a.zig")')], records(result.stdout))

    def test_an_import_path_with_a_nul_byte_fails(self) -> None:
        # No field could hold it whole, and no file has such a name.
        self.write("src/nul.zig", r'const a = @import("a\x00b.zig");' + "\n")
        result = self.imports("src/nul.zig")
        self.assertEqual(2, result.returncode)
        self.assertIn("zig-imports: src/nul.zig:1: an import path holds a NUL byte", result.stderr)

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
        self.assertIn(
            'src/core/agents/sub:x/a.zig:1:@import("../../../helper.zig") leads to src/helper.zig:1:@import("ui/screen.zig")',
            result.stderr,
        )

    def test_the_agents_check_finds_a_crossing_with_cdpath_exported(self) -> None:
        # With CDPATH set, cd on a relative folder prints the folder it enters,
        # which doubled the captured path, so the check skipped the import.
        shutil.copy(ROOT / "scripts" / "check-agents-boundary.sh", self.repo / "scripts" / "check-agents-boundary.sh")
        self.write("src/core/agents/agents.zig", 'const helper = @import("../../helper.zig");\n')
        self.write("src/helper.zig", 'const view = @import("ui/view.zig");\n')
        self.write("src/ui/view.zig", "")
        git(self.repo, "add", "-A")
        elsewhere = pathlib.Path(self.temp.name) / "elsewhere"
        (elsewhere / "src").mkdir(parents=True)
        for cdpath in (None, ".", f".:{elsewhere}"):
            env = {k: v for k, v in os.environ.items() if k != "CDPATH"}
            if cdpath is not None:
                env["CDPATH"] = cdpath
            with self.subTest(cdpath=cdpath):
                result = subprocess.run(
                    ["bash", "scripts/check-agents-boundary.sh"], cwd=self.repo, capture_output=True, text=True, env=env
                )
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn('leads to src/helper.zig:1:@import("ui/view.zig")', result.stderr)

    def test_no_python_check_writes_bytecode(self) -> None:
        # Python writes scripts/__pycache__ unless it runs with -B, and that
        # ignored folder makes a sandbox sync of the worktree refuse.
        for name in ("__init__.py", "check_unused_imports.py", "check_libfx_boundary.py",
                     "check-unused-imports.sh", "check-libfx-boundary.sh"):
            shutil.copy(ROOT / "scripts" / name, self.repo / "scripts" / name)
        self.write("src/wasm_core_main.zig", 'const std = @import("std");\n')
        self.write("src/napi_core_main.zig", "")
        git(self.repo, "add", "-A")
        env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        for check in ("check-unused-imports.sh", "check-libfx-boundary.sh"):
            with self.subTest(check=check):
                result = subprocess.run(["bash", f"scripts/{check}"], cwd=self.repo, env=env, capture_output=True, text=True)
                self.assertIn(result.returncode, (0, 1), result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                self.assertEqual([], [str(p) for p in self.repo.rglob("__pycache__")])

    def test_every_cd_in_a_shell_script_clears_cdpath(self) -> None:
        # With CDPATH set, a cd on a relative folder that does not start with
        # ./ or ../ goes to the first CDPATH folder that has it, and prints the
        # folder. So each cd runs with CDPATH cleared, captured or not, and
        # with -- so that a folder whose name starts with - is not an option.
        names = subprocess.run(["git", "ls-files", "-z", "*.sh"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
        for name in filter(None, names.split("\0")):
            for number, line in enumerate((ROOT / name).read_text(encoding="utf-8", errors="replace").splitlines(), 1):
                for problem in shell_path_problems(line):
                    with self.subTest(file=name, line=number, problem=problem):
                        self.fail(line.strip())

    def test_the_cd_rule_sees_each_way_a_cd_can_start(self) -> None:
        for line in (
            'cd "$(dirname -- "$0")"',
            "CDPATH='' cd \"$x\"",
            'CDPATH=. cd -- "$x"',
            'CDPATH=/tmp cd -- "$x"',
            'X=1 cd -- "$x"',
            'builtin cd -- "$x"',
            "command cd -- \"$x\"",
            'here=$(x; cd -- "$x" && pwd)',
            'here=`cd -- "$x" && pwd`',
            'if true; then cd -- "$x"; fi',
            'pushd "$x"',
            'if cd "$x"; then :; fi',
            'elif cd "$x"; then :',
            'while cd -- "$x"; do :; done',
            'until cd "$x"; do :; done',
            '! cd "$x"',
            '  cd -- "$x" || exit 1',
            'dir=$(dirname "$0")',
            'dir=`dirname $0`',
            "CDPATH='' CDPATH=/tmp cd -- \"$x\"",
            'name=$(basename "$x")',
            'source "$(dirname -- "${BASH_SOURCE[0]}")/zig-imports.sh"',
            '. "$(dirname -- "$0")/tlc.sh"',
            '. -- "$here/../../lib/tlc.sh"',
            "CDPATH='' cd -- \"$(dirname -- \"$0\")\"",
            "here=$(CDPATH='' cd -- \"$(dirname -- \"$2\")\" && pwd)",
            "CDPATH=\"\" pushd -- \"$(dirname -- \"$0\")\"",
            "CDPATH='' cd -- \"$(dirname -- '$0')\"",
            "CDPATH='' cd -- $(dirname -- \"$0\")",
            "CDPATH='' cd --  \"$(dirname  --  \"$0\")\" || exit 1",
            "CDPATH='' cd -- \"$(dirname -- \"$0\")\">/dev/null",
            "CDPATH='' cd -- \"$(dirname -- \"$0\")\"</dev/null",
            "CDPATH='' cd -- \"$(dirname -- \"$(pwd)/x\")\"",
        ):
            with self.subTest(line=line):
                self.assertTrue(shell_path_problems(line))
        for line in (
            "CDPATH='' cd -- \"$x\"",
            'CDPATH= cd -- "$x"',
            'X=1 CDPATH="" builtin cd -- "$x"',
            "here=$(CDPATH='' cd -- \"$(dirname -- \"$0\")/.\" && pwd)",
            "CDPATH='' cd -- \"$(dirname -- \"$0\")/..\"",
            "CDPATH='' cd -- \"$(dirname -- \"$0\")\"/",
            "CDPATH='' cd -- \"$(dirname -- \"$(pwd)\")\"/sub",
            "CDPATH='' cd -- \"$(dirname -- \"$(readlink -- \"$0\")\")/.\"",
            "CDPATH='' pushd -- \"$(dirname -- \"$0\")/.\"",
            "# cd \"$x\"",
            "tr -cd '[:print:]'",
            'echo "$dirname" "$cdpath"',
            "CDPATH=/tmp CDPATH='' cd -- \"$x\"",
            'name=$(basename -- "$x")',
            '. ../lib/tlc.sh',
            'source scripts/zig-imports.sh',
            '. "$here/../../lib/tlc.sh"',
            "source \"$(CDPATH='' cd -- \"$(dirname -- \"${BASH_SOURCE[0]}\")/.\" && pwd)/zig-imports.sh\"",
        ):
            with self.subTest(line=line):
                self.assertEqual([], shell_path_problems(line))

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
        self.assertIn(
            'src/core/agents/a.zig:1:@import("../../x:1:@import(/../helper.zig") leads to src/helper.zig:1:@import("ui/screen.zig")',
            result.stderr,
        )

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


# Each module boundary check that reads the reader's fields: its folder and
# the front door that code outside may import.
BOUNDARY_CHECKS = {
    "agents": ("src/core/agents", "agents.zig"),
    "compactor": ("src/core/compactor", "compactor.zig"),
    "continuation": ("src/core/continuation", "continuation.zig"),
    "hooks": ("src/hooks", "hooks.zig"),
    "indexer": ("src/core/indexer", "indexer.zig"),
    "recovery": ("src/core/recovery", "recovery.zig"),
}
# The files whose listing the indexer check reads too.
INDEXER_FEATURES = (
    "src/core/workspace/file_index.zig",
    "src/core/workspace/tool_files.zig",
    "src/core/workspace/grep_search.zig",
    "src/tools/filesystem/glob_files.zig",
    "src/tools/filesystem/grep_files.zig",
)


class EveryBoundaryCheckReadsFieldsTests(unittest.TestCase):
    """Every module boundary check reads the reader's fields and splits no
    text, so a file name that holds a colon, a line break, or the text of an
    import line, and a target that holds such text, never mislead it
    (FXC-2862, the #3878 deep review)."""

    def run_check(self, name: str, files: dict[str, str]) -> subprocess.CompletedProcess[str]:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        repo = pathlib.Path(temp.name)
        git(repo, "init", "-q")
        (repo / "scripts").mkdir()
        for script in (HELPER, READER, ROOT / "scripts" / f"check-{name}-boundary.sh"):
            shutil.copy(script, repo / "scripts" / script.name)
        everything = {path: "" for path in INDEXER_FEATURES} if name == "indexer" else {}
        if name in BOUNDARY_CHECKS:
            folder, front_door = BOUNDARY_CHECKS[name]
            everything[f"{folder}/{front_door}"] = ""
            everything[f"{folder}/inner.zig"] = ""
        everything.update(files)
        for path, text in everything.items():
            target = repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(text.encode())
        git(repo, "add", "-A")
        return subprocess.run(["bash", f"scripts/check-{name}-boundary.sh"], cwd=repo, capture_output=True, text=True)

    @staticmethod
    def inner(name: str) -> str:
        """The inner file as a file one folder under src/ imports it."""
        folder, _ = BOUNDARY_CHECKS[name]
        return f"../{folder.removeprefix('src/')}/inner.zig"

    def test_a_file_outside_whose_folder_name_holds_an_import_of_an_inner_file_is_no_crossing(self) -> None:
        for name, (folder, _) in BOUNDARY_CHECKS.items():
            with self.subTest(name):
                last = folder.rsplit("/", 1)[1]
                path = f'src/x:1:@import("{last}/inner.zig")/clean.zig'
                result = self.run_check(name, {path: 'const std = @import("std");\n'})
                self.assertEqual(0, result.returncode, result.stderr)

    def test_a_file_inside_whose_name_holds_import_text_may_import_std(self) -> None:
        for name, (folder, _) in BOUNDARY_CHECKS.items():
            with self.subTest(name):
                result = self.run_check(name, {f'{folder}/odd:1:@import("x/a.zig': 'const std = @import("std");\n'})
                self.assertEqual(0, result.returncode, result.stderr)

    def test_a_crossing_from_a_folder_whose_name_has_a_colon_or_import_text_is_found(self) -> None:
        for name in BOUNDARY_CHECKS:
            for source in ("src/sub:x/bad.zig", 'src/odd:1:@import("std")/bad.zig'):
                with self.subTest(name, source=source):
                    result = self.run_check(name, {source: f'const inner = @import("{self.inner(name)}");\n'})
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f'{source}:1:@import("{self.inner(name)}")', result.stderr)

    def test_a_crossing_from_a_file_whose_name_has_a_line_break_is_found(self) -> None:
        for name in BOUNDARY_CHECKS:
            with self.subTest(name):
                result = self.run_check(name, {"src/sub\nx/bad.zig": f'const inner = @import("{self.inner(name)}");\n'})
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'src/sub\\x0ax/bad.zig:1:@import("{self.inner(name)}")', result.stderr)

    def test_the_mod_store_check_reads_each_target_whole(self) -> None:
        store = {"src/core/mods/pins.zig": "", "src/core/mods/manifest.zig": ""}
        result = self.run_check("mods-store", {**store, "src/core/mods/store.zig": 'const p = @import("pins.zig");\n'})
        self.assertEqual(0, result.returncode, result.stderr)
        held = r'const p = @import("std:1:@import(\"pins.zig");' + "\n"
        result = self.run_check("mods-store", {**store, "src/core/mods/store.zig": held})
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn('src/core/mods/store.zig:1:@import("std:1:@import("pins.zig")', result.stderr)

    def test_the_agents_one_step_check_finds_a_target_named_with_a_quote_or_a_backslash(self) -> None:
        # The check looked the target up by the name the reader printed, in
        # which a quote or a backslash was escaped, so it found no file and
        # passed the crossing.
        for target, literal in (('src/util"z".zig', r'../../util\"z\".zig'), ("src/util\\z.zig", r"../../util\\z.zig")):
            with self.subTest(target):
                files = {
                    "src/core/agents/a.zig": f'const util = @import("{literal}");\n',
                    target: 'const screen = @import("ui/screen.zig");\n',
                    "src/ui/screen.zig": "",
                }
                result = self.run_check("agents", files)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'leads to {target}:1:@import("ui/screen.zig")', result.stderr)

    def test_an_acting_line_prints_its_file_name_safely_on_one_line(self) -> None:
        # The acting checks printed the name as git listed it, so an escape
        # drove the terminal and a line break split the finding in two.
        acting = 'const std = @import("std");\nfn f() void {\n    std.debug.print("x", .{});\n}\n'
        for name in ("continuation", "hooks", "recovery"):
            folder, _ = BOUNDARY_CHECKS[name]
            for odd, shown in (("ctl\x1b[2J.zig", "ctl\\x1b[2J.zig"), ("line\nbreak.zig", "line\\x0abreak.zig"), ("c1\u0085.zig", "c1\\x85.zig")):
                with self.subTest(name, file=odd):
                    result = self.run_check(name, {f"{folder}/{odd}": acting})
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f'\n{folder}/{shown}:3:     std.debug.print("x", .{{}});\n', result.stderr)
                    self.assertFalse(any(ord(ch) < 0x20 and ch != "\n" or 0x7F <= ord(ch) < 0xA0 for ch in result.stderr))

    def test_an_acting_check_reports_a_file_with_more_findings_than_an_argument_holds(self) -> None:
        # The findings went to python3 as one argument, so a file with this
        # many stopped the check with exit 126 and no finding.
        acting = "var a: u8 = 0;\n" * 60_000
        for name in ("continuation", "hooks", "recovery"):
            folder, _ = BOUNDARY_CHECKS[name]
            with self.subTest(name):
                result = self.run_check(name, {f"{folder}/big.zig": acting})
                self.assertEqual(1, result.returncode, result.stderr[-2000:])
                self.assertIn(f"\n{folder}/big.zig:60000: var a: u8 = 0;\n", result.stderr)

    # Names an inner file may have that the checks' patterns once left out:
    # a digit, other punctuation, and a byte that is not UTF-8, as the
    # literal writes it, the name of the file, and the name shown.
    ODD_NAMES = (
        ("state2.zig", "state2.zig", "state2.zig"),
        ("odd-name.zig", "odd-name.zig", "odd-name.zig"),
        ("x:y.zig", "x:y.zig", "x:y.zig"),
        ("state\\xff.zig", "state\udcff.zig", "state\\xff.zig"),
    )

    def test_a_crossing_into_an_inner_file_with_any_name_is_found(self) -> None:
        for name, (folder, _) in BOUNDARY_CHECKS.items():
            for literal, file, shown in self.ODD_NAMES:
                with self.subTest(name, file=shown):
                    target = f"../{folder.removeprefix('src/')}/{literal}"
                    try:
                        result = self.run_check(name, {f"{folder}/{file}": "", "src/tools/bad.zig": f'const odd = @import("{target}");\n'})
                    except OSError:
                        self.skipTest("the file system takes no name that is not UTF-8")
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f'src/tools/bad.zig:1:@import("../{folder.removeprefix("src/")}/{shown}")', result.stderr)

    def test_a_file_inside_may_import_a_sibling_with_any_name(self) -> None:
        for name in ("continuation", "hooks", "indexer", "recovery"):
            folder, _ = BOUNDARY_CHECKS[name]
            for literal, file, shown in self.ODD_NAMES:
                with self.subTest(name, file=shown):
                    try:
                        result = self.run_check(name, {f"{folder}/{file}": "", f"{folder}/a.zig": f'const odd = @import("{literal}");\n'})
                    except OSError:
                        self.skipTest("the file system takes no name that is not UTF-8")
                    self.assertEqual(0, result.returncode, result.stderr)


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

    def test_a_control_character_in_a_path_is_shown_as_an_escape(self) -> None:
        self.assertEqual("a\\x07b", zig_imports.display("a\x07b"))
        self.assertEqual("a\\x7fb", zig_imports.display("a\x7fb"))
        self.assertEqual("a\\x85b", zig_imports.display("a\u0085b"))
        self.assertEqual("caf\u00e9.zig", zig_imports.display("caf\u00e9.zig"))

    def test_a_gap_and_a_trailing_comma_still_close_an_import(self) -> None:
        text = 'const a = @import( // a\n    "a.zig" // b\n    ,\n    // c\n);\nconst b = @import("b.zig" , );\n'
        self.assertEqual([(1, "a.zig"), (6, "b.zig")], zig_imports.import_paths(text))


if __name__ == "__main__":
    unittest.main()
