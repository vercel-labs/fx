"""Checks scripts/zig_imports.py, the one reader of Zig imports that every
repository script uses: it finds exactly the imports Zig compiles, with their
paths decoded, and names the file each path leads to as Zig does. Also checks
two rules for every shell script and Python check in the repository: each cd
clears CDPATH, and no check writes bytecode."""

from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import time
import unittest

from scripts import check_boundaries, zig_imports

ROOT = pathlib.Path(__file__).resolve().parents[2]


def git(cwd: pathlib.Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)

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



class ShellScriptTests(unittest.TestCase):
    """Rules for every shell script and Python check in the repository."""

    def test_no_python_check_writes_bytecode(self) -> None:
        # Python writes scripts/__pycache__ unless it runs with -B, and that
        # ignored folder makes a sandbox sync of the worktree refuse.
        with tempfile.TemporaryDirectory() as temp:
            # A folder whose name ends in a line break, which command
            # substitution in a caller would drop.
            repo = pathlib.Path(temp) / "repo\n"
            repo.mkdir()
            git(repo, "init", "-q")
            (repo / "scripts").mkdir()
            # Every check that only runs a Python module.
            checks = sorted(path.name for path in (ROOT / "scripts").glob("check-*.sh") if "exec python3 -B -m scripts." in path.read_text(encoding="utf-8"))
            self.assertIn("check-agents-boundary.sh", checks)
            for name in ("__init__.py", "zig_imports.py", "check_boundaries.py", "check_unused_imports.py", "check_libfx_boundary.py", *checks):
                shutil.copy(ROOT / "scripts" / name, repo / "scripts" / name)
            (repo / "src").mkdir()
            (repo / "src" / "wasm_core_main.zig").write_text('const std = @import("std");\npub const io = std.Io;\n')
            (repo / "src" / "napi_core_main.zig").write_text("")
            # Every folder and file a boundary rule names, so each check runs
            # its rules to the end.
            for rules in check_boundaries.RULES.values():
                for rule in rules:
                    names = [f"{rule.folder}/{rule.door}"] if hasattr(rule, "door") else []
                    if hasattr(rule, "module"):
                        names.append(rule.module)
                    for sources in (getattr(rule, "sources", None), getattr(rule, "folder", None)):
                        if isinstance(sources, tuple):
                            names += list(sources)
                        elif isinstance(sources, str):
                            names.append(f"{sources}/plain.zig")
                    # A scan's allowed places, a file or a folder.
                    for place in getattr(rule, "allowed", ()):
                        names.append(place if place.endswith(".zig") else f"{place}/plain.zig")
                    for name in names:
                        (repo / name).parent.mkdir(parents=True, exist_ok=True)
                        (repo / name).write_text("")
            git(repo, "add", "-A")
            env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
            for check in checks:
                with self.subTest(check=check):
                    result = subprocess.run(["bash", f"scripts/{check}"], cwd=repo, env=env, capture_output=True, text=True)
                    self.assertNotIn("Traceback", result.stderr)
                    self.assertEqual(0, result.returncode, result.stderr)
                    self.assertEqual([], [str(p) for p in repo.rglob("__pycache__")])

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

    def test_a_source_byte_that_is_not_utf8_stays_that_byte(self) -> None:
        # Source read with surrogateescape holds such a byte as a surrogate;
        # the decoder raised UnicodeEncodeError on it.
        self.assertEqual("a\udcffb", zig_imports.string_value("a\udcffb"))
        self.assertEqual([(1, "a\udcff.zig")], zig_imports.import_paths('const x = @import("a\udcff.zig");\n'))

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


    def test_every_form_zig_accepts_is_found_on_its_line(self) -> None:
        text = "\n".join(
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
        )
        self.assertEqual(
            [(1, "a.zig"), (2, "b.zig"), (3, "c.zig"), (5, "d.zig"), (7, "e.zig"), (10, "f.zig"), (14, "h.zig"), (14, "i.zig"), (15, "j.zig")],
            zig_imports.import_paths(text),
        )
        self.assertEqual([], zig_imports.import_paths(""))

    def test_an_import_in_a_comment_or_a_string_does_not_count_and_an_escaped_path_is_decoded(self) -> None:
        # FXC-2714: a regex over the whole text listed the first three, which
        # a check then failed on, and printed the last as written, so a check
        # that compares paths as text missed it.
        text = "\n".join(
            (
                '// const x = @import("../ui/comment.zig");',
                "const t =",
                r'    \\@import("../ui/multiline.zig")',
                ";",
                r'const s = "@import(\"../ui/string.zig\")";',
                r'const y = @import("..\x2fui/escaped.zig");',
                "",
            )
        )
        self.assertEqual([(6, "../ui/escaped.zig")], zig_imports.import_paths(text))

    def test_a_decoded_quote_backslash_or_line_break_is_whole_and_safe_where_shown(self) -> None:
        [(line, target)] = zig_imports.import_paths(r'const a = @import("a\"b\\c\nd\x07.zig");' + "\n")
        self.assertEqual((1, 'a"b\\c\nd\x07.zig'), (line, target))
        self.assertEqual(r'a"b\c\x0ad\x07.zig', zig_imports.display(target))


class ImportPathTests(unittest.TestCase):
    """The file an import path names, as Zig reads it."""

    def test_a_path_is_read_from_the_folder_of_the_importing_file(self) -> None:
        cases = {
            ("src/core/agents/a.zig", "../dir\n/util.zig"): "src/core/dir\n/util.zig",
            ("src/core/agents/a.zig", "sub/../b.zig"): "src/core/agents/b.zig",
            ("src/a.zig", "my_recovery/foo.zig"): "src/my_recovery/foo.zig",
            ("src/a.zig", "./core/x.zig"): "src/core/x.zig",
            ("src/a.zig", "../../out.zig"): "../out.zig",
            ("main.zig", "src/x.zig"): "src/x.zig",
        }
        for (source, target), path in cases.items():
            with self.subTest(source=source, target=target):
                self.assertEqual(path, zig_imports.import_path(source, target))

    def test_a_module_name_names_no_file(self) -> None:
        for target in ("std", "builtin", "build_options", "config.zon", "x.zig.txt"):
            with self.subTest(target):
                self.assertIsNone(zig_imports.import_path("src/a.zig", target))

    def test_a_target_with_a_nul_byte_is_refused(self) -> None:
        for target in ("a\0b.zig", "st\0d"):
            with self.subTest(target=target):
                with self.assertRaises(zig_imports.ImportPathError):
                    zig_imports.import_path("src/a.zig", target)

    def test_a_link_is_named_as_the_file_it_really_is(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp).resolve()
            (root / "src" / "core" / "agents").mkdir(parents=True)
            (root / "src" / "core" / "agents" / "state.zig").write_text("")
            try:
                (root / "src" / "alias.zig").symlink_to(root / "src" / "core" / "agents" / "state.zig")
            except OSError:
                self.skipTest("this file system makes no links")
            self.assertEqual("src/core/agents/state.zig", zig_imports.real_path(root, "src/alias.zig"))
            self.assertEqual("src/plain.zig", zig_imports.real_path(root, "src/plain.zig"))
            self.assertIsNone(zig_imports.real_path(root, "../outside.zig"))


if __name__ == "__main__":
    unittest.main()
