"""Checks how every repository script reads Zig imports: Zig's own parser
(scripts/zig_facts.py) finds exactly the imports Zig compiles, with their
paths decoded, scripts/zig_imports.py names the file each path leads to as
Zig does, and scripts/zig_text.py reads Zig source as its bytes, with its
lines as Zig counts them. Also checks
two rules for every shell script and Python check in the repository: each cd
clears CDPATH, and no check writes bytecode."""

from __future__ import annotations

import ast
import hashlib
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from collections.abc import Callable
from unittest import mock

from scripts import check_architecture_lane, check_architecture_ratchet, check_boundaries, zig_facts, zig_imports, zig_text
from scripts.tests.git_env import PlainGitModule, run_git
from scripts.tests.sigterm import default_sigterm

ROOT = pathlib.Path(__file__).resolve().parents[2]


# Each test runs git in a repository of its own; a GIT_DIR, GIT_INDEX_FILE or
# other repository variable from the developer's shell or a git hook would
# point git elsewhere (the review and the gate of #4560).
_PLAIN_GIT = PlainGitModule()


def setUpModule() -> None:
    _PLAIN_GIT.start()


def tearDownModule() -> None:
    _PLAIN_GIT.stop()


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
            for name in ("__init__.py", "child_process.py", "clean_git.py", "zig_imports.py", "zig_text.py", "zig_facts.py", "zig_facts.zig", "check_boundaries.py", "tmux_commands.json", "check_unused_imports.py", "check_libfx_boundary.py", "count_baseline.py", "check_architecture_ratchet.py", "check_architecture_lane.py", *checks):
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
                            # A scan's sources, each a file or a folder.
                            names += [source if source.endswith(".zig") else f"{source}/plain.zig" for source in sources]
                        elif isinstance(sources, str):
                            names.append(f"{sources}/plain.zig")
                    # A scan's allowed places, a file or a folder.
                    for place in getattr(rule, "allowed", ()):
                        names.append(place if place.endswith(".zig") else f"{place}/plain.zig")
                    # A scan's files whose named functions may hold its calls.
                    names += [path for path, _ in getattr(rule, "allowed_in", ())]
                    # A target pick scan's files whose named function may pick the target.
                    names += [path for path, _ in getattr(rule, "picks_allowed_in", ())]
                    # A door scan's files whose named declarations may hold its calls.
                    names += [path for path, _ in getattr(rule, "allowed_decls", ())]
                    # The files whose functions a start-door rule names.
                    names += [path for path, _function, _reason in getattr(rule, "exceptions", ())]
                    # The files an own-imports rule allows besides its own.
                    names += list(getattr(rule, "paths", ()))
                    # A reach rule's banned and step-banned files and folders.
                    for place in (*getattr(rule, "banned", ()), *getattr(rule, "step_banned", ())):
                        names.append(place if place.endswith(".zig") else f"{place}/plain.zig")
                    for name in names:
                        (repo / name).parent.mkdir(parents=True, exist_ok=True)
                        (repo / name).write_text("")
            # A front-door module declares the constant its rule names.
            for rules in check_boundaries.RULES.values():
                for rule in rules:
                    if hasattr(rule, "constant"):
                        (repo / rule.module).write_text(f'pub const {rule.constant} = "{rule.value}";\n')
            # Every folder the architecture ratchet counts in, and its baseline.
            for rule in check_architecture_ratchet.RULES:
                for folder in rule.sources + rule.targets:
                    (repo / folder).mkdir(parents=True, exist_ok=True)
            (repo / check_architecture_ratchet.BASELINE).write_text("{}\n")
            # The lane check reads the change from origin/main to HEAD, and
            # the move map from both.
            (repo / check_architecture_lane.MOVE_MAP).write_text("src/old/\n")
            git(repo, "add", "-A")
            git(repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "fixture")
            git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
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


def zig_accepts(source: bytes) -> bool:
    """Whether Zig itself, `zig ast-check`, accepts the file `source`."""
    with tempfile.TemporaryDirectory() as folder:
        path = pathlib.Path(folder) / "source.zig"
        path.write_bytes(source)
        return subprocess.run(["zig", "ast-check", str(path)], capture_output=True).returncode == 0


class ReaderTests(unittest.TestCase):
    """The imports Zig's own parser finds (scripts/zig_facts.py), on Zig
    source text. Each case also asks Zig itself, with `zig ast-check`: an
    error the reader reports is one Zig reports too. Zig also rejects files
    the reader reads, such as one that names an unknown builtin."""

    def read(self, source: str | bytes) -> list[tuple[int, str]] | str:
        """The file's imports, or its error, which Zig must report too."""
        data = source if isinstance(source, bytes) else source.encode("utf-8", "surrogateescape")
        facts = zig_facts.read_text(data)
        if facts.error is not None:
            self.assertFalse(zig_accepts(data), f"Zig accepts a file the reader rejects: {facts.error}")
            return facts.error
        return list(facts.imports)

    def test_the_strings_view_keeps_only_strings_and_each_in_its_place(self) -> None:
        source = 'const a = "x // y"; // "not a string"\nconst b =\n    \\\\tmux ls\n;\nconst c = \'"\';\n'
        self.assertTrue(zig_accepts(source.encode()))
        facts = zig_facts.read_text(source, code=True, strings=True)
        self.assertEqual(len(source), len(facts.strings))
        self.assertTrue(all(shown in (byte, " ") if byte != "\n" else shown == "\n" for byte, shown in zip(source, facts.strings)))
        self.assertEqual(['"x // y"', "", "\\\\tmux ls", "", "", ""], [line.strip() for line in zig_text.lines(facts.strings)])
        # The code view is its other side: no string, char, or comment.
        self.assertEqual(["const a =         ;", "const b =", "", ";", "const c =    ;", ""], [line.rstrip() for line in zig_text.lines(facts.code)])

    def test_hex_escapes_are_bytes_as_zig_reads_them(self) -> None:
        self.assertEqual([(1, "\u00e9.zig")], self.read('const e = @import("\\xc3\\xa9.zig");\n'))

    def test_an_escape_zig_rejects_in_an_import_path_is_an_error(self) -> None:
        # The regex reader read these as written, as a path Zig never reads.
        for literal in ('"\\xZZ.zig"', '"a\\x"', '"\\u{D800}.zig"', '"\\u{DFFF}.zig"', '"\\u{110000}.zig"', '"\\u{FFFFFFFFFF}"'):
            with self.subTest(literal):
                self.assertEqual("Zig rejects the @import on line 1: its path has an escape that is not valid", self.read("const a = @import(" + literal + ");\n"))
        # A backslash before a byte that is not UTF-8 is an escape Zig rejects.
        self.assertEqual("Zig rejects the @import on line 1: its path has an escape that is not valid", self.read(b'const a = @import("\\\xff.zig");\n'))

    def test_an_import_takes_one_string_literal(self) -> None:
        for call in ('@import("a.zig", "b")', "@import(\\\\a.zig\n)", "@import(name)"):
            with self.subTest(call):
                self.assertEqual("Zig rejects the @import on line 1: it takes one string literal", self.read(f"const a = {call};\n"))

    def test_a_source_byte_that_is_not_utf8_stays_that_byte(self) -> None:
        # The deep review of #4220: this crashed the regex reader with a
        # UnicodeEncodeError traceback.
        self.assertEqual([(1, "a\udcff.zig")], self.read(b'const x = @import("a\xff.zig");\n'))

    def test_a_hex_escape_that_is_not_utf8_keeps_its_byte(self) -> None:
        [(line, path)] = self.read('const a = @import("\\xff.zig");\n')
        self.assertEqual((1, b"\xff.zig"), (line, os.fsencode(path)))

    def test_a_file_zig_cannot_parse_is_an_error_naming_its_line(self) -> None:
        for opener in ('"abc\\', '"abc', "'\\", '@"abc'):
            with self.subTest(opener=opener):
                error = self.read("const s = " + opener + '\nconst b = @import("b.zig");\n')
                self.assertIsInstance(error, str)
                self.assertTrue(error.startswith("Zig cannot parse it: line 1: "), error)

    def test_reading_is_linear_on_hostile_text(self) -> None:
        # Long runs that made a regex reader retry from every quote, or split
        # one gap in every way. One generous bound catches a quadratic reader
        # without flaking on a busy CI runner.
        cases = {
            "unclosed double quotes": '"\\' * 50_000 + "\n",
            "a single quote before each double quote": "'\"\\" * 50_000 + "\n",
            "quoted names": '@"' * 50_000 + "\n",
            "spaces after an import path": 'const a = @import("a.zig"' + " " * 40_000 + "x\n",
            "line comments after an import path": 'const a = @import("a.zig"' + "//\n" * 20_000 + "x\n",
            "many imports": 'const a = @import("a.zig");\n' * 20_000,
        }
        for label, text in cases.items():
            with self.subTest(label):
                start = time.perf_counter()
                zig_facts.read_text(text)
                elapsed = time.perf_counter() - start
                self.assertLess(elapsed, 2.0, f"{label} took {elapsed:.2f} s")

    def test_only_the_white_space_zig_accepts_sits_between_the_tokens(self) -> None:
        for gap in ("\f", "\v", "\u00a0"):
            with self.subTest(gap=repr(gap)):
                self.assertEqual("Zig cannot parse it: line 1: expected parameter list, found 'invalid token'", self.read("const a = @import" + gap + '("a.zig");\n'))
        self.assertEqual([(1, "a.zig")], self.read('const a = @import\r\n\t ("a.zig" ,\r\n);\n'))
        self.assertEqual([(1, "a.zig")], self.read('const a = @import\r("a.zig"\r);\n'))

    def test_a_control_character_in_a_path_is_shown_as_an_escape(self) -> None:
        self.assertEqual("a\\x07b", zig_imports.display("a\x07b"))
        self.assertEqual("a\\x7fb", zig_imports.display("a\x7fb"))
        self.assertEqual("a\\x85b", zig_imports.display("a\u0085b"))
        self.assertEqual("caf\u00e9.zig", zig_imports.display("caf\u00e9.zig"))

    def test_a_character_that_changes_the_layout_is_shown_as_an_escape(self) -> None:
        # The gate of #4620: a right-to-left override can make a name read as
        # another, and a line separator breaks a line in some terminals.
        self.assertEqual("a\\u202egiz.b", zig_imports.display("a\u202egiz.b"))
        # Each of the 14, by name, not by the set the code uses.
        for o in (0x061C, 0x200E, 0x200F, *range(0x202A, 0x202F), *range(0x2066, 0x206A), 0x2028, 0x2029):
            with self.subTest(hex(o)):
                self.assertEqual(f"a\\u{o:04x}b", zig_imports.display(f"a{chr(o)}b"))
        # Text that only looks alike stays: right-to-left letters, a joiner in
        # an emoji sequence, CJK.
        for text in ("\u05e9\u05dc\u05d5\u05dd", "\U0001f469\u200d\U0001f4bb", "\u6f22\u5b57", ""):
            with self.subTest(text):
                self.assertEqual(text, zig_imports.display(text))
        # The neighbours of each range stay (the deep review of #4629).
        for o in (0x061B, 0x061D, 0x200D, 0x2010, 0x2027, 0x202F, 0x2065, 0x206A):
            with self.subTest(hex(o)):
                self.assertEqual(f"a{chr(o)}b", zig_imports.display(f"a{chr(o)}b"))

    def test_the_rule_is_the_same_as_the_zig_skill_s(self) -> None:
        # scripts/zig_imports.py display names the zig skill's zig_source.py
        # display as its rule; the deep review of #4629 asked to pin that.
        import importlib.util

        spec = importlib.util.spec_from_file_location("zig_source", ROOT / ".fx" / "skills" / "zig" / "scripts" / "zig_source.py")
        assert spec is not None and spec.loader is not None
        zig_source = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(zig_source)
        self.assertEqual(zig_source.INVISIBLE_LAYOUT, zig_imports.INVISIBLE_LAYOUT)
        sample = "".join(chr(o) for o in range(0x3000) if not 0xD800 <= o < 0xE000) + "\udc80\udcff\U0001f469\U000e0001"
        self.assertEqual(zig_source.display(sample), zig_imports.display(sample))

    def test_a_gap_and_a_trailing_comma_still_close_an_import(self) -> None:
        text = 'const a = @import( // a\n    "a.zig" // b\n    ,\n    // c\n);\nconst b = @import("b.zig" , );\n'
        self.assertEqual([(1, "a.zig"), (6, "b.zig")], self.read(text))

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
                'const j = @import("j.zig"); // at the end',
                'test "k" { _ = @import("k.zig"); }',
                'fn l() void { if (false) _ = @import("l.zig"); }',
                "",
            )
        )
        self.assertEqual(
            [(1, "a.zig"), (2, "b.zig"), (3, "c.zig"), (5, "d.zig"), (7, "e.zig"), (10, "f.zig"), (14, "h.zig"), (14, "i.zig"), (15, "j.zig"), (16, "k.zig"), (17, "l.zig")],
            self.read(text),
        )
        self.assertEqual([], self.read(""))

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
        self.assertEqual([(6, "../ui/escaped.zig")], self.read(text))

    def test_a_decoded_quote_backslash_or_line_break_is_whole_and_safe_where_shown(self) -> None:
        [(line, target)] = self.read(r'const a = @import("a\"b\\c\nd\x07.zig");' + "\n")
        self.assertEqual((1, 'a"b\\c\nd\x07.zig'), (line, target))
        self.assertEqual(r'a"b\c\x0ad\x07.zig', zig_imports.display(target))


SCOPES = (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef)


def names_zig(node: ast.AST, zig_names: set[str]) -> bool:
    """Whether `node` names a Zig file: it holds a string that ends in .zig,
    such as a path or a glob, or a name bound to one."""
    return any(
        (isinstance(part, ast.Constant) and isinstance(part.value, str) and part.value.endswith(".zig"))
        or (isinstance(part, ast.Name) and part.id in zig_names)
        for part in ast.walk(node)
    )


def is_zig_text(node: ast.AST, text_names: set[str]) -> bool:
    """Whether `node` is Zig source as text: what `zig_text.read` or
    `zig_text.decode` gives, a `.text(...)` call such as check_boundaries'
    `Tree.text`, or a name bound to one."""
    if isinstance(node, ast.Name):
        return node.id in text_names
    if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Attribute):
        return False
    called = node.func
    if isinstance(called.value, ast.Name) and called.value.id == "zig_text":
        return called.attr in ("read", "decode")
    # `.text(path)`, with its path given by position, as `path=`, or in a
    # `**` that can carry it; a dict written in place counts by its keys.
    return called.attr == "text" and bool(node.args or any(name in ("path", None) for name, _ in keyword_items(node)))


def scope_body(scope: ast.AST) -> list[ast.AST]:
    """The code of a function, a class, or a lambda."""
    return [scope.body] if isinstance(scope, ast.Lambda) else scope.body


def scope_nodes(body: list[ast.AST]) -> list[ast.AST]:
    """Every node of `body`, without the functions, classes, and lambdas in it."""
    found, stack = [], [node for node in body if not isinstance(node, SCOPES)]
    while stack:
        node = stack.pop()
        found.append(node)
        stack += [child for child in ast.iter_child_nodes(node) if not isinstance(child, SCOPES)]
    return found


def bound_names(target: ast.AST) -> set[str]:
    """The names an assignment or a loop binds to `target`, one name or each
    name of a tuple or a list, such as `for number, path in enumerate(...)`.
    An attribute or an item, such as `self.path`, binds no name."""
    if isinstance(target, ast.Name):
        return {target.id}
    if isinstance(target, ast.Starred):
        return bound_names(target.value)
    if isinstance(target, (ast.Tuple, ast.List)):
        return set().union(*(bound_names(element) for element in target.elts))
    return set()


def names_bound_in(nodes: list[ast.AST], names: set[str], binds: Callable[[ast.AST, set[str]], bool]) -> set[str]:
    """`names` with each name that `nodes` bind to a value `binds` accepts, by
    a for loop or an assignment, through other such names too."""
    while True:
        more = set(names)
        for node in nodes:
            if isinstance(node, (ast.For, ast.comprehension)) and binds(node.iter, more):
                more |= bound_names(node.target)
            elif isinstance(node, ast.Assign) and binds(node.value, more):
                more |= set().union(*(bound_names(target) for target in node.targets))
            elif isinstance(node, (ast.AnnAssign, ast.NamedExpr)) and node.value is not None and binds(node.value, more):
                more |= bound_names(node.target)
        if more == names:
            return names
        names = more


def annotated_facts(scope: ast.AST | None) -> set[str]:
    """Each parameter of function `scope` that is annotated as a
    `zig_facts.Facts`."""
    if not isinstance(scope, (ast.FunctionDef, ast.AsyncFunctionDef)):
        return set()
    arguments = scope.args
    parameters = arguments.posonlyargs + arguments.args + arguments.kwonlyargs
    return {parameter.arg for parameter in parameters if parameter.annotation is not None and ast.unparse(parameter.annotation) in ("zig_facts.Facts", "Facts")}


def reads_facts(node: ast.AST, map_names: set[str]) -> bool:
    """Whether `node` is what `zig_facts.read` gives, each path's Facts, or a
    name bound to it. check_libfx_boundary's `facts_of` gives the same."""
    if isinstance(node, ast.Name):
        return node.id in map_names
    return isinstance(node, ast.Call) and ast.unparse(node.func) in ("zig_facts.read", "facts_of")


def is_facts(node: ast.AST, facts_names: set[str], map_names: set[str]) -> bool:
    """Whether `node` is a `zig_facts.Facts`, or holds them for a loop: a
    name bound to one, a call of `zig_facts.read_text` or of a `.facts_of`
    such as check_boundaries' `Tree.facts_of`, an item or a `.get` of what
    `zig_facts.read` gives, or its `.values()` or `.items()`."""
    if isinstance(node, ast.Name):
        return node.id in facts_names
    if isinstance(node, ast.Call) and ast.unparse(node.func) == "zig_facts.read_text":
        return True
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "facts_of":
        return True
    if isinstance(node, ast.Subscript):
        return reads_facts(node.value, map_names)
    return isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in ("get", "values", "items") and reads_facts(node.func.value, map_names)


def text_names_in(nodes: list[ast.AST], texts: set[str], facts: set[str], maps: set[str]) -> tuple[set[str], set[str], set[str]]:
    """The names that `nodes` bind to Zig text, to Facts, and to what
    `zig_facts.read` gives, from the names already known to hold each. The
    `.code` and `.strings` of a Facts are Zig text."""
    maps = names_bound_in(nodes, maps, reads_facts)
    facts = names_bound_in(nodes, facts, lambda node, names: is_facts(node, names, maps))
    texts = names_bound_in(nodes, texts, lambda node, names: zig_code(node, names, facts, maps))
    return texts, facts, maps


def zig_code(node: ast.AST, text_names: set[str], facts_names: set[str], map_names: set[str]) -> bool:
    """Whether `node` is Zig source as text (`is_zig_text`), or the `.code`
    or `.strings` of a `zig_facts.Facts`."""
    if isinstance(node, ast.Attribute) and node.attr in ("code", "strings"):
        return is_facts(node.value, facts_names, map_names)
    return is_zig_text(node, text_names)


def keyword_items(call: ast.Call) -> list[tuple[str | None, ast.AST]]:
    """Each keyword of `call` as its name and value. A dict written in place
    after `**` gives each of its entries, by its key when the key is a
    written string; any other `**` gives its value with no name, since it
    can hold any keyword."""
    items: list[tuple[str | None, ast.AST]] = []
    for keyword in call.keywords:
        if keyword.arg is None and isinstance(keyword.value, ast.Dict):
            for key, value in zip(keyword.value.keys, keyword.value.values):
                items.append(((key.value if isinstance(key, ast.Constant) and isinstance(key.value, str) else None), value))
        else:
            items.append((keyword.arg, keyword.value))
    return items


UNKNOWN = object()


def last_keyword(call: ast.Call, name: str) -> object:
    """The value the keyword `name` takes in `call`. Python keeps the last
    entry, so in `**{"mode": "rb", "mode": "r"}` it is the second. An entry
    with no written name after it, such as `**options`, can replace it, and
    then the value is UNKNOWN; so is a call with no entry of that name but
    one with no written name. None when no entry can give it."""
    value: object = None
    for item_name, item in keyword_items(call):
        if item_name == name:
            value = item
        elif item_name is None:
            value = UNKNOWN
    return value


def split_separator(call: ast.Call) -> object:
    """The separator a `.split(...)` call gives, its first argument or its
    `sep=` keyword, also in a dict written after `**`, when it is written as
    a constant; UNKNOWN when a `**` can set it; else None."""
    written = call.args[0] if call.args else last_keyword(call, "sep")
    if written is UNKNOWN:
        return UNKNOWN
    return written.value if isinstance(written, ast.Constant) else None


def open_mode(call: ast.Call, at: int) -> str | None:
    """The mode a call to an open function gives, from its argument at `at`
    or its `mode=` keyword, when it is written as a string. None when it is
    not written, or when a `**` can set it, which the caller counts as text."""
    written = call.args[at] if len(call.args) > at else last_keyword(call, "mode")
    return written.value if isinstance(written, ast.Constant) and isinstance(written.value, str) else None


def zig_text_reads(source: bytes, shown: str) -> list[str]:
    """Each place in `source` that reads a Zig file as text, or cuts Zig text
    into lines, without scripts/zig_text.py, as `shown:line: call`:
    `path.read_text()`, `path.open()`, or `open(path)` through any module,
    such as `io.open` or `codecs.open`, on a path that names a Zig file,
    unless its mode is binary or writes; and `.split("\\n")` or
    `.splitlines()` of Zig text. A name bound in a function, a class, or a
    lambda holds only there; one bound at the top of the file holds in every
    one of them."""
    tree = ast.parse(source, filename=shown)
    top = [node for node in tree.body if not isinstance(node, SCOPES)]
    module_nodes = scope_nodes(top)
    module_paths = names_bound_in(module_nodes, set(), names_zig)
    module_texts, module_facts, module_maps = text_names_in(module_nodes, set(), set(), set())
    scopes = [(None, top)] + [(node, scope_body(node)) for node in ast.walk(tree) if isinstance(node, SCOPES)]
    found = set()
    for scope, body in scopes:
        nodes = scope_nodes(body)
        zig_names = names_bound_in(nodes, module_paths, names_zig)
        text_names, facts_names, map_names = text_names_in(nodes, module_texts, module_facts | annotated_facts(scope), module_maps)
        for node in nodes:
            if not isinstance(node, ast.Call):
                continue
            call = node.func
            name = call.attr if isinstance(call, ast.Attribute) else call.id if isinstance(call, ast.Name) else None
            on_path = isinstance(call, ast.Attribute) and names_zig(call.value, zig_names)
            if name == "read_text" and on_path:
                found.add((node.lineno, "read_text"))
            elif name == "open" and (on_path or (node.args and names_zig(node.args[0], zig_names)) or any(name in ("file", "filename", None) and names_zig(value, zig_names) for name, value in keyword_items(node))):
                mode = open_mode(node, 0 if on_path else 1)
                if mode is None or not set(mode) & set("bwax"):
                    found.add((node.lineno, "open"))
            elif isinstance(call, ast.Attribute) and zig_code(call.value, text_names, facts_names, map_names):
                if name == "splitlines" or (name == "split" and split_separator(node) in ("\n", UNKNOWN)):
                    found.add((node.lineno, name))
    return [f"{shown}:{line}: {call}" for line, call in sorted(found)]


class ZigTextTests(unittest.TestCase):
    """scripts/zig_text.py, the one reader of Zig source as text."""

    def test_every_script_reads_zig_source_through_zig_text(self) -> None:
        # The gate of #4360 found scripts/themes/audit.py reading theme.zig
        # with read_text(); on main before #4360 this finds it and 11 more.
        found = []
        for path in sorted((ROOT / "scripts").rglob("*.py")):
            if path != ROOT / "scripts" / "zig_text.py":
                found += zig_text_reads(path.read_bytes(), str(path.relative_to(ROOT)))
        self.assertEqual([], found, "read Zig source with scripts/zig_text.py")

    def test_the_check_reads_the_separator_of_a_split(self) -> None:
        # The deep review of #4525 (follow-up 3): only constant arguments
        # counted, as a list, so `sep=` and a split with a limit were missed,
        # and a line feed in the limit's place was taken for the separator.
        source = textwrap.dedent(
            """
            def f(path, var):
                text = zig_text.read(path)
                text.split("\\n", 1)
                text.split(sep="\\n")
                text.split(var, "\\n")
                text.split(maxsplit=2, sep="\\n")
                text.split(" ")
            """
        ).encode()
        self.assertEqual(["s.py:4: split", "s.py:5: split", "s.py:7: split"], zig_text_reads(source, "s.py"))

    def test_the_check_finds_a_split_of_the_code_of_zig_facts(self) -> None:
        # The deep review of #4525 (follow-up 1): check_test_sleeps cut
        # `facts.code`, Zig source as text, at line feeds itself.
        # The #4586 gate (M4): only an annotated parameter counted, so the
        # Facts a loop over zig_facts.read gives, as check_test_sleeps'
        # `sleeps` has them, were missed.
        source = textwrap.dedent(
            """
            def f(facts: zig_facts.Facts, other):
                facts.code.split("\\n")
                code = facts.code
                code.splitlines()
                other.code.split("\\n")
            def g(root, paths):
                for path, facts in zig_facts.read(root, paths, code=True).items():
                    facts.code.split("\\n")
                    path.split("\\n")
                read = zig_facts.read(root, paths, code=True)
                read["a.zig"].code.splitlines()
                one = read.get("a.zig")
                one.code.split("\\n")
                for each in read.values():
                    each.code.splitlines()
                for key in read:
                    key.code.split("\\n")
                zig_facts.read(root, paths)["b.zig"].code.split(sep="\\n")
            def h(data):
                facts = zig_facts.read_text(data, code=True, strings=True)
                facts.strings.split("\\n")
                zig_facts.read_text(data, code=True).code.splitlines()
            def k(tree, source, repo, sources):
                facts = tree.facts_of(source, code=True, strings=True)
                facts.strings.split("\\n")
                tree.facts_of(source, code=True).code.splitlines()
                for path, each in facts_of(repo, sources).items():
                    each.code.split("\\n")
            """
        ).encode()
        self.assertEqual(
            ["s.py:3: split", "s.py:5: splitlines", "s.py:9: split", "s.py:12: splitlines", "s.py:14: split", "s.py:16: splitlines", "s.py:19: split", "s.py:22: split", "s.py:23: splitlines", "s.py:26: split", "s.py:27: splitlines", "s.py:29: split"],
            zig_text_reads(source, "s.py"),
        )

    def test_the_check_finds_a_zig_file_read_as_text(self) -> None:
        source = textwrap.dedent(
            """
            THEME_ZIG = ROOT / "src" / "theme.zig"
            def a():
                return THEME_ZIG.read_text()
            def b(src):
                for path in src.rglob("*.zig"):
                    text = open(path).read()
                    data = open(path, "rb").read()
                    raw = path.read_bytes()
                    with path.open(encoding="utf-8") as file:
                        pass
                    with path.open("w") as file:
                        pass
                    io.open(path, mode="r")
                    codecs.open(path, encoding="utf-8")
                name = src / "x.zig"
            def c(name):
                open("src/lib.zig", "w")
                open("src/lib.zig")
                return name.read_text()
            """
        ).encode()
        self.assertEqual(
            ["x.py:4: read_text", "x.py:7: open", "x.py:10: open", "x.py:14: open", "x.py:15: open", "x.py:19: open"],
            zig_text_reads(source, "x.py"),
        )

    def test_the_check_finds_a_zig_file_opened_by_keyword(self) -> None:
        # The deep review of #4790: only `open(path)` was looked at, so
        # `open(file=path)` read a Zig file as text unseen.
        source = textwrap.dedent(
            """
            def a(src):
                for path in src.rglob("*.zig"):
                    open(file=path).read()
                    io.open(file=path, encoding="utf-8")
                    open(file=path, mode="rb").read()
                    open(mode="w", file=path)
                    codecs.open(filename=path, encoding="utf-8")
                    tokenize.open(filename=path)
                    codecs.open(filename=path, mode="wb")
            """
        ).encode()
        # `codecs.open` and `tokenize.open` name it `filename` (the #4831 gate).
        self.assertEqual(["k.py:4: open", "k.py:5: open", "k.py:8: open", "k.py:9: open"], zig_text_reads(source, "k.py"))

    def test_the_check_reads_open_and_split_keywords_in_a_double_star(self) -> None:
        # The deep review of #4880: `open(**{"file": path})` and
        # `.split(**{"sep": "\\n"})` were missed, because only named
        # keywords were read.
        source = textwrap.dedent(
            """
            def f(src):
                for path in src.rglob("*.zig"):
                    open(**{"file": path}).read()
                    open(**{"file": path, "mode": "rb"}).read()
                zig_text.read(src).split(**{"sep": "\\n"})
                zig_text.read(src).split(**{"sep": " "})
            """
        ).encode()
        self.assertEqual(["s.py:4: open", "s.py:6: split"], zig_text_reads(source, "s.py"))

    def test_a_later_double_star_entry_decides_the_mode_or_separator(self) -> None:
        # The #4915 gate: the check took the first `mode` or `sep` in a dict
        # written after `**`, but Python keeps the last one, and a later
        # `**other` can replace it, so these opened text or cut lines unseen.
        source = textwrap.dedent(
            """
            def f(src, other, o):
                for path in src.rglob("*.zig"):
                    open(path, **{"mode": "rb", **other}).read()
                    open(path, **{"mode": "rb", "mode": "r"}).read()
                    path.open(**{"mode": "rb", **o})
                    open(file=path, **{"mode": "wb", **o})
                    open(path, **{"mode": "r", "mode": "rb"}).read()
                    open(path, **{**o, "mode": "rb"}).read()
                    open(path, **o, mode="rb").read()
                zig_text.read(src).split(**{"sep": " ", "sep": "\\n"})
                zig_text.read(src).split(**{**{"sep": "\\n"}})
                zig_text.read(src).split(**{"sep": "\\n", "sep": " "})
                zig_text.read(src).split(**{**o, "sep": " "})
            """
        ).encode()
        self.assertEqual(
            ["d.py:4: open", "d.py:5: open", "d.py:6: open", "d.py:7: open", "d.py:11: split", "d.py:12: split"],
            zig_text_reads(source, "d.py"),
        )

    def test_the_check_finds_zig_text_read_with_its_path_by_keyword(self) -> None:
        # The deep review of #4831: `.text(path)` counted as Zig text only
        # with its path given by position, so `tree.text(path=...)` cut into
        # lines was missed.
        source = textwrap.dedent(
            """
            def f(tree, source):
                tree.text(path=source).splitlines()
                tree.text(source).splitlines()
                tree.text().splitlines()
                tree.text(encoding="utf-8").splitlines()
                tree.text(**options).splitlines()
                tree.text(**{"encoding": "utf-8"}).splitlines()
                tree.text(**{"path": source}).splitlines()
                tree.text(**{}).splitlines()
                tree.text(**{key: source}).splitlines()
            """
        ).encode()
        # Only a path counts, not another keyword, but a `**` can carry the
        # path (the #4880 gate). A dict written in place counts by its keys,
        # and a key that is not a written string can be `path` (the deep
        # review of #4915).
        self.assertEqual(
            ["t.py:3: splitlines", "t.py:4: splitlines", "t.py:7: splitlines", "t.py:9: splitlines", "t.py:11: splitlines"],
            zig_text_reads(source, "t.py"),
        )

    def test_the_check_looks_in_every_scope_and_every_binding(self) -> None:
        # The deep review of #4418: reads in a class body or a lambda, and
        # names bound by an annotated assignment or a tuple loop target, were
        # never looked at, and a shown path with a colon crashed the sort.
        source = textwrap.dedent(
            """
            class Theme:
                text = pathlib.Path("src/theme.zig").read_text()
            read = lambda: open("src/lib.zig").read()
            def a(src):
                path: pathlib.Path = src / "a.zig"
                path.read_text()
                for number, name in enumerate(src.glob("*.zig")):
                    name.read_text()
            def b(self):
                self.path = "b.zig"
                return self.root.read_text()
            """
        ).encode()
        self.assertEqual(["a:b.py:3: read_text", "a:b.py:4: open", "a:b.py:7: read_text", "a:b.py:9: read_text"], zig_text_reads(source, "a:b.py"))

    def test_the_check_finds_zig_text_cut_into_lines_another_way(self) -> None:
        source = textwrap.dedent(
            """
            def a(tree, source):
                text = tree.text(source)
                lines = text.split("\\n")
                more = tree.text(source).splitlines()
                good = zig_text.lines(tree.text(source))
                words = text.split(" ")
            def b(path):
                return zig_text.read(path).split("\\n")
            def c(result):
                return result.stdout.splitlines()
            """
        ).encode()
        self.assertEqual(["x.py:4: split", "x.py:5: splitlines", "x.py:9: split"], zig_text_reads(source, "x.py"))

    def test_a_line_ends_only_at_a_line_feed(self) -> None:
        # str.splitlines() would also break at each of these.
        self.assertEqual(["a\u2028b\u2029c\x85d\x0ce\x0bf\x1cg\rh", "i\r", ""], zig_text.lines("a\u2028b\u2029c\x85d\x0ce\x0bf\x1cg\rh\ni\r\n"))

    def test_a_file_reads_as_its_bytes(self) -> None:
        # A byte that is not UTF-8 stays that byte, and a lone carriage
        # return stays one, where read_text() would fail or make it a line feed.
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "a.zig"
            path.write_bytes(b"a\xffb\rc\r\n")
            text = zig_text.read(path)
        self.assertEqual("a\udcffb\rc\r\n", text)
        self.assertEqual(b"a\xffb\rc\r\n", text.encode("utf-8", "surrogateescape"))


# The functions under scripts/ that write text to stderr that is not all
# made with display(), each with those writes as written (`ast.unparse`) and
# why their text is safe to show (R4.6). Every other write to stderr shows
# outside text through zig_imports.show_error or display(). The writes
# themselves, not only the function, so a new raw write in an allowed
# function fails, and so does one put in place of another. The list holds
# each write's text, not where its names get their values: a change that
# keeps a write's text but gives a name other values, such as
# `for problem in problems + argv` before `print(problem, file=sys.stderr)`,
# still passes, so a review reads such a change in the diff.
RAW_STDERR = {
    ("scripts/check_libfx_boundary.py", "main"): (
        (
            "print(f\"libfx ({', '.join(ROOTS)}) may not import {' or '.join(BANNED)}, even through other files:\", file=sys.stderr)",
            "print(f'  {display(crossing.source)}:{crossing.line} imports {display(crossing.target)}{link}', file=sys.stderr)",
            "print(f\"    reached by {' -> '.join((display(step) for step in crossing.chain))}\", file=sys.stderr)",
        ),
        "adds the script's own constant lists and line numbers to parts made with display()",
    ),
    ("scripts/check_alloc_literals.py", "main"): (("print(problem, file=sys.stderr)",), "prints the problems that check() made with display()"),
    ("scripts/check_architecture_ratchet.py", "main"): (("print(problem, file=sys.stderr)",), "prints the problems that check() made with display()"),
    ("scripts/check_test_sleeps.py", "main"): (("print(problem, file=sys.stderr)",), "prints the problems that check() made with display()"),
    ("scripts/check_unused_imports.py", "main"): (
        ("print(f'  {display(item.path)}:{item.line}: {display(item.name)}', file=sys.stderr)",),
        "adds only line numbers to parts made with display()",
    ),
    ("scripts/pgso/runner.py", "run_checked"): (
        ("_Shown(sys.stderr, stderr_capture, signalled)",),
        "shows a command's own output as it comes, as a terminal shows it",
    ),
}


def is_stderr(node: ast.AST) -> bool:
    return isinstance(node, ast.Attribute) and node.attr == "stderr" and isinstance(node.value, ast.Name) and node.value.id == "sys"


def is_status(node: ast.AST) -> bool:
    """Whether `node` is a call of a script's `main`, which gives its exit
    status, not text."""
    return isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "main"


def stderr_texts(call: ast.Call) -> list[ast.AST] | None:
    """The texts that `call` writes to stderr: `print(..., file=sys.stderr)`,
    `sys.stderr.write(...)`, a call that takes `sys.stderr` as its sink,
    by position or by keyword, such as pgso's `show`, or the message of
    `SystemExit(...)` or `sys.exit(...)`, which Python writes there; else
    None. `print` writes its `sep` and `end` too. `scripts/pgso/runner.py`
    emit_progress writes no raw text: it shows its message through
    entry_text itself, whatever its sink."""
    function = call.func
    keywords = keyword_items(call)
    # `file=sys.stderr`, also in a dict written after `**`, by its key or by
    # a key that is not a written string, which can be `file`.
    if isinstance(function, ast.Name) and function.id == "print" and any(name in ("file", None) and is_stderr(value) for name, value in keywords):
        # `**options` can hold `sep` or `end`, so it counts as text too; a
        # dict written in place counts by its `sep` and `end` entries.
        return list(call.args) + [value for name, value in keywords if name in ("sep", "end", None) and not is_stderr(value)]
    if isinstance(function, ast.Attribute) and function.attr == "write" and is_stderr(function.value):
        return list(call.args)
    sink_keyword = any(is_stderr(value) for _, value in keywords)
    if sink_keyword or any(is_stderr(argument) for argument in call.args):
        # By its name or through its module, as `runner.emit_progress`; a
        # method of another object with the same name is not trusted.
        if (isinstance(function, ast.Name) and function.id == "emit_progress") or (isinstance(function, ast.Attribute) and function.attr == "emit_progress" and isinstance(function.value, ast.Name) and function.value.id == "runner"):
            return []
        texts = [argument for argument in call.args if not is_stderr(argument)]
        # A keyword's value is text too, but for `show`'s own `give_up`,
        # which is a callable, not text, whether `show` is called by its name
        # or through its module, as `runner.show`; another function's
        # `give_up` counts, also a method of another object named `show`.
        is_show = (isinstance(function, ast.Name) and function.id == "show") or (isinstance(function, ast.Attribute) and function.attr == "show" and isinstance(function.value, ast.Name) and function.value.id == "runner")
        # A dict written after `**` counts by its entries, as for `print`.
        return texts + [value for name, value in keywords if not is_stderr(value) and not (is_show and name == "give_up")]
    if (isinstance(function, ast.Name) and function.id == "SystemExit") or ast.unparse(function) == "sys.exit":
        return [argument for argument in call.args if not is_status(argument)]
    return None


# The helpers that escape outside text for showing: `scripts/zig_imports.py`
# display(), and `scripts/pgso/runner.py` display_line(), display_text() and
# entry_text(); and the modules they live in.
SHOWING_HELPERS = ("display", "display_line", "display_text", "entry_text")
SHOWING_MODULES = ("zig_imports", "runner")


def shown_safely(text: ast.AST, safe_names: set[str]) -> bool:
    """Whether `text` holds no outside text that display() did not show: a
    written string or number, a name that holds only such text
    (`safe_names`), the module's doc, a display() call or a call of
    `scripts/pgso/runner.py` display_line(), which is display() of one line,
    display_text(), which is display() with the line
    breaks and tabs kept, or of its entry_text(), which is display_text()
    with each later line behind a gutter, or an f-string, a
    sum, or a conditional made of those, where a part that formats a whole
    number, such as `{status:d}`, counts too."""
    if isinstance(text, ast.Constant):
        return True
    if isinstance(text, ast.Name) and text.id in safe_names:
        return True
    if isinstance(text, ast.Call) and isinstance(text.func, ast.Name) and text.func.id in SHOWING_HELPERS:
        return True
    # The same helpers called through their own modules, as
    # `zig_imports.display(raw)` or `runner.entry_text(raw)`; a method of
    # another object with the same name is not trusted.
    if isinstance(text, ast.Call) and isinstance(text.func, ast.Attribute) and text.func.attr in SHOWING_HELPERS and isinstance(text.func.value, ast.Name) and text.func.value.id in SHOWING_MODULES:
        return True
    if isinstance(text, ast.JoinedStr):
        return all(isinstance(part, ast.Constant) or (isinstance(part, ast.FormattedValue) and (shown_safely(part.value, safe_names) or writes_digits(part))) for part in text.values)
    if isinstance(text, ast.BinOp) and isinstance(text.op, ast.Add):
        return shown_safely(text.left, safe_names) and shown_safely(text.right, safe_names)
    # `a if c else b` writes one of its two texts.
    if isinstance(text, ast.IfExp):
        return shown_safely(text.body, safe_names) and shown_safely(text.orelse, safe_names)
    # `__doc__`, or a part of it, such as `__doc__.split("Usage:")[1]`.
    while isinstance(text, (ast.Attribute, ast.Subscript, ast.Call)):
        text = text.func if isinstance(text, ast.Call) else text.value
    return isinstance(text, ast.Name) and text.id == "__doc__"


def writes_digits(part: ast.FormattedValue) -> bool:
    """Whether an f-string part formats its value as a whole number, such
    as `{status:d}`, which writes only digits or raises."""
    spec = part.format_spec
    return part.conversion == -1 and isinstance(spec, ast.JoinedStr) and len(spec.values) == 1 and isinstance(spec.values[0], ast.Constant) and str(spec.values[0].value)[-1:] in ("d", "x", "X", "o", "b")


def bindings(nodes: list[ast.AST], scope: ast.AST | None) -> dict[str, list[ast.AST | None]]:
    """Each name that `nodes` or the parameters of `scope` bind, with each
    value it is bound to, or None for a value the check cannot read, such as
    a parameter's, a loop's, or an exception's."""
    found: dict[str, list[ast.AST | None]] = {}

    def bind(target: ast.AST, value: ast.AST | None) -> None:
        for name in bound_names(target):
            found.setdefault(name, []).append(value if isinstance(target, ast.Name) else None)

    if isinstance(scope, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda)):
        arguments = scope.args
        for parameter in arguments.posonlyargs + arguments.args + arguments.kwonlyargs + [arguments.vararg, arguments.kwarg]:
            if parameter is not None:
                found.setdefault(parameter.arg, []).append(None)
    for node in nodes:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                bind(target, node.value)
        elif isinstance(node, (ast.AnnAssign, ast.NamedExpr)):
            bind(node.target, node.value)
        elif isinstance(node, ast.AugAssign):
            bind(node.target, ast.BinOp(node.target, node.op, node.value) if isinstance(node.op, ast.Add) else None)
        elif isinstance(node, (ast.For, ast.AsyncFor, ast.comprehension)):
            bind(node.target, None)
        elif isinstance(node, ast.withitem) and node.optional_vars is not None:
            bind(node.optional_vars, None)
        elif isinstance(node, ast.ExceptHandler) and node.name:
            found.setdefault(node.name, []).append(None)
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            for alias in node.names:
                found.setdefault((alias.asname or alias.name).split(".")[0], []).append(None)
    return found


def safe_names_in(nodes: list[ast.AST], scope: ast.AST | None, known: set[str]) -> set[str]:
    """The names that hold only text display() showed or the script wrote:
    each binding in `nodes` is such text. A name `nodes` do not bind keeps
    what `known` says of it. Each bound name starts as safe and is dropped
    once one of its values is not, so `text += display(name)` keeps `text`
    safe when its other values are."""
    bound = bindings(nodes, scope)
    safe = {name for name in known if name not in bound} | set(bound)
    while True:
        fewer = {name for name in safe if name not in bound or all(value is not None and shown_safely(value, safe) for value in bound[name])}
        if fewer == safe:
            return safe
        safe = fewer


def raw_stderr_writes(source: bytes, shown: str) -> list[str]:
    """Each place in `source` that writes to stderr text that display() may
    not have shown, as `shown:line: function`."""
    return [f"{shown}:{line}: {function}" for line, function, _ in raw_stderr_calls(source, shown)]


def raw_stderr_calls(source: bytes, shown: str) -> list[tuple[int, str, str]]:
    """Each place in `source` that writes to stderr text that display() may
    not have shown, as its line, its function, and the call as written.
    `zig_imports.show_error` is the helper that shows an error, so its own
    write counts as shown."""
    tree = ast.parse(source, filename=shown)
    top = [node for node in tree.body if not isinstance(node, SCOPES)]
    module_safe = safe_names_in(scope_nodes(top), None, set())
    scopes = [("<module>", None, top)] + [(node.name, node, node.body) for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))]
    found = []
    for name, scope, body in scopes:
        if name == "show_error":
            continue
        nodes = scope_nodes(body)
        safe = safe_names_in(nodes, scope, module_safe)
        for node in nodes:
            if isinstance(node, ast.Call) and (texts := stderr_texts(node)) is not None and not all(shown_safely(text, safe) for text in texts):
                found.append((node.lineno, name, ast.unparse(node)))
    return sorted(found)


def stderr_problems(found: list[tuple[str, int, str, str]], allowed: dict[tuple[str, str], tuple[tuple[str, ...], str]]) -> list[str]:
    """What is wrong with `found`, each raw write as its path, line,
    function, and call as written: each one in a function that `allowed`
    does not list, and each listed function whose raw writes are not the
    ones listed."""
    by_function: dict[tuple[str, str], list[tuple[int, str]]] = {}
    for path, line, function, written in found:
        by_function.setdefault((path, function), []).append((line, written))
    problems = []
    for (path, function), writes in sorted(by_function.items()):
        if (path, function) not in allowed:
            problems += [f"{path}:{line}: {function}" for line, _ in writes]
        elif sorted(written for _, written in writes) != sorted(allowed[path, function][0]):
            problems.append(f"{path}: {function} writes raw text to stderr that RAW_STDERR does not list as written: {[written for _, written in writes]}")
    for (path, function), (writes, _) in sorted(allowed.items()):
        if (path, function) not in by_function:
            problems.append(f"{path}: {function} no longer writes raw text to stderr; RAW_STDERR lists {len(writes)}")
    return problems


class StderrTests(unittest.TestCase):
    """Outside text that a script writes to stderr goes through display()
    (R4.6)."""

    def test_every_script_shows_outside_text_on_stderr_through_display(self) -> None:
        # The deep review of #4525 (follow-up 2) found raw errors and names
        # on stderr in fuzz_nightly and pgso's entry points.
        found = []
        for path in sorted((ROOT / "scripts").rglob("*.py")):
            relative = path.relative_to(ROOT)
            if "tests" in relative.parts or path.name.startswith("test_"):
                continue
            found += [(relative.as_posix(), *call) for call in raw_stderr_calls(path.read_bytes(), relative.as_posix())]
        self.assertEqual([], stderr_problems(found, RAW_STDERR), "show outside text on stderr through zig_imports.show_error or display()")

    def test_a_sink_given_by_keyword_is_a_stderr_write_too(self) -> None:
        # The deep review of #4730: a call such as `show(sink=sys.stderr,
        # text=raw)` passed the check, which looked for sys.stderr only among
        # the positional arguments.
        raw = {
            "show(sink=sys.stderr, text=raw)": 'import sys\ndef f(raw):\n    show(sink=sys.stderr, text=raw)\n',
            "show(raw, sink=sys.stderr)": 'import sys\ndef f(raw):\n    show(raw, sink=sys.stderr)\n',
            "show(text=f'{raw}', sink=sys.stderr, give_up=stop)": 'import sys\ndef f(raw, stop):\n    show(text=f"{raw}", sink=sys.stderr, give_up=stop)\n',
            # The deep review of #4790: a positional sink with keyword text,
            # and a `give_up` of a function that is not `show`.
            "show(sys.stderr, text=raw)": 'import sys\ndef f(raw):\n    show(sys.stderr, text=raw)\n',
            "other(sys.stderr, give_up=raw)": 'import sys\ndef f(raw):\n    other(sys.stderr, give_up=raw)\n',
            "print('ok', sep=raw, file=sys.stderr)": 'import sys\ndef f(raw):\n    print("ok", sep=raw, file=sys.stderr)\n',
            "print('ok', end=raw, file=sys.stderr)": 'import sys\ndef f(raw):\n    print("ok", end=raw, file=sys.stderr)\n',
            # The deep review of #4831: `**options` can supply `sep` or `end`.
            "print('ok', file=sys.stderr, **options)": 'import sys\ndef f(options):\n    print("ok", file=sys.stderr, **options)\n',
            "print('ok', file=sys.stderr, **{'sep': raw})": 'import sys\ndef f(raw):\n    print("ok", file=sys.stderr, **{"sep": raw})\n',
            # The deep review of #4880: a written dict counts by its entries
            # for any sink, and only the escaping modules are trusted.
            "show(sink=sys.stderr, **{'text': raw})": 'import sys\ndef f(raw):\n    show(sink=sys.stderr, **{"text": raw})\n',
            "print(other.display(raw), file=sys.stderr)": 'import sys\ndef f(other, raw):\n    print(other.display(raw), file=sys.stderr)\n',
            # The deep review of #5113: a `show` method of another object
            # gets no `give_up` exemption.
            "other.show(sink=sys.stderr, text='plain', give_up=raw)": 'import sys\ndef f(other, raw):\n    other.show(sink=sys.stderr, text="plain", give_up=raw)\n',
            "pgso.show(sys.stderr, 'plain', give_up=raw)": 'import sys\ndef f(raw):\n    pgso.show(sys.stderr, "plain", give_up=raw)\n',
            "other.show(sys.stderr, 'plain', **{'give_up': raw})": 'import sys\ndef f(other, raw):\n    other.show(sys.stderr, "plain", **{"give_up": raw})\n',
            # The deep review of #4915: the stderr sink in a written dict, an
            # emit_progress of another object, display_line of another
            # object, and dict entries with no written key.
            "print(raw, **{'file': sys.stderr})": 'import sys\ndef f(raw):\n    print(raw, **{"file": sys.stderr})\n',
            "print('ok', **{'file': sys.stderr, 'sep': raw})": 'import sys\ndef f(raw):\n    print("ok", **{"file": sys.stderr, "sep": raw})\n',
            "print(raw, **{key: sys.stderr})": 'import sys\ndef f(raw, key):\n    print(raw, **{key: sys.stderr})\n',
            "show(**{'sink': sys.stderr, 'text': raw})": 'import sys\ndef f(raw):\n    show(**{"sink": sys.stderr, "text": raw})\n',
            "other.emit_progress(raw, sink=sys.stderr)": 'import sys\ndef f(other, raw):\n    other.emit_progress(raw, sink=sys.stderr)\n',
            "print(other.display_line(raw), file=sys.stderr)": 'import sys\ndef f(other, raw):\n    print(other.display_line(raw), file=sys.stderr)\n',
            "print('ok', file=sys.stderr, **{key: raw})": 'import sys\ndef f(key, raw):\n    print("ok", file=sys.stderr, **{key: raw})\n',
            "print('ok', file=sys.stderr, **{**other})": 'import sys\ndef f(other):\n    print("ok", file=sys.stderr, **{**other})\n',
            "show(sink=sys.stderr, **{key: raw})": 'import sys\ndef f(key, raw):\n    show(sink=sys.stderr, **{key: raw})\n',
            "show(sink=sys.stderr, **{**other})": 'import sys\ndef f(other):\n    show(sink=sys.stderr, **{**other})\n',
        }
        for name, source in raw.items():
            with self.subTest(raw=name):
                self.assertEqual(1, len(raw_stderr_calls(source.encode(), "a.py")))
        safe = {
            "show(sink=sys.stderr, text='plain')": 'import sys\ndef f():\n    show(sink=sys.stderr, text="plain")\n',
            "show(sink=sys.stderr, text=display(raw), give_up=stop)": 'import sys\ndef f(raw, stop):\n    show(sink=sys.stderr, text=display(raw), give_up=stop)\n',
            "emit_progress(f'{raw}', sink=sys.stderr)": 'import sys\ndef f(raw):\n    emit_progress(f"{raw}", sink=sys.stderr)\n',
            "emit_progress(raw, None, sys.stderr)": 'import sys\ndef f(raw):\n    emit_progress(raw, None, sys.stderr)\n',
            "print('ok', end='', file=sys.stderr, flush=True)": 'import sys\ndef f():\n    print("ok", end="", file=sys.stderr, flush=True)\n',
            # The #4831 gate: `show` called through its module keeps its
            # `give_up` exemption; only `runner` is its module (the deep
            # review of #5113).
            "runner.show(sink=sys.stderr, text='plain', give_up=stop)": 'import sys\ndef f(stop):\n    runner.show(sink=sys.stderr, text="plain", give_up=stop)\n',
            "runner.show(sys.stderr, 'plain', give_up=stop)": 'import sys\ndef f(stop):\n    runner.show(sys.stderr, "plain", give_up=stop)\n',
            # The deep review of #4831: emit_progress called through its module.
            "runner.emit_progress(f'{raw}', sink=sys.stderr)": 'import sys\ndef f(raw):\n    runner.emit_progress(f"{raw}", sink=sys.stderr)\n',
            "runner.emit_progress(raw, None, sys.stderr)": 'import sys\ndef f(raw):\n    runner.emit_progress(raw, None, sys.stderr)\n',
            # The #4880 gate: a dict written in place counts by its values.
            "print('ok', file=sys.stderr, **{'sep': ' '})": 'import sys\ndef f():\n    print("ok", file=sys.stderr, **{"sep": " "})\n',
            # The deep review of #4880: the escaping helpers called through
            # their modules, and written dicts read by their entries.
            "print(zig_imports.display(raw), file=sys.stderr)": 'import sys\ndef f(raw):\n    print(zig_imports.display(raw), file=sys.stderr)\n',
            "show(sys.stderr, runner.entry_text(raw))": 'import sys\ndef f(raw):\n    show(sys.stderr, runner.entry_text(raw))\n',
            "runner.show(sys.stderr, runner.display_text(raw))": 'import sys\ndef f(raw):\n    runner.show(sys.stderr, runner.display_text(raw))\n',
            "show(sink=sys.stderr, **{'text': 'plain'})": 'import sys\ndef f():\n    show(sink=sys.stderr, **{"text": "plain"})\n',
            "show(sys.stderr, **{'give_up': stop, 'text': 'plain'})": 'import sys\ndef f(stop):\n    show(sys.stderr, **{"give_up": stop, "text": "plain"})\n',
            "print('ok', file=sys.stderr, **{'flush': flag})": 'import sys\ndef f(flag):\n    print("ok", file=sys.stderr, **{"flush": flag})\n',
            # The deep review of #4915: display_line, by its name and through
            # its module, an empty written dict, and the sink in one.
            "print(display_line(raw), file=sys.stderr)": 'import sys\ndef f(raw):\n    print(display_line(raw), file=sys.stderr)\n',
            "print(runner.display_line(raw), file=sys.stderr)": 'import sys\ndef f(raw):\n    print(runner.display_line(raw), file=sys.stderr)\n',
            "print('ok', file=sys.stderr, **{})": 'import sys\ndef f():\n    print("ok", file=sys.stderr, **{})\n',
            "show(sink=sys.stderr, text='plain', **{})": 'import sys\ndef f():\n    show(sink=sys.stderr, text="plain", **{})\n',
            "print('ok', **{'file': sys.stderr})": 'import sys\ndef f():\n    print("ok", **{"file": sys.stderr})\n',
            "show(**{'sink': sys.stderr, 'text': display_line(raw)})": 'import sys\ndef f(raw):\n    show(**{"sink": sys.stderr, "text": display_line(raw)})\n',
        }
        for name, source in safe.items():
            with self.subTest(safe=name):
                self.assertEqual([], raw_stderr_calls(source.encode(), "a.py"))

    def test_an_allowed_function_keeps_its_raw_writes_as_listed(self) -> None:
        # The #4586 gate: the list allowed a function, so one more raw write
        # in it passed (M3, run 1), and then a count, so one raw write put in
        # place of another passed (M3, run 2).
        allowed = {("a.py", "main"): (("print(problem, file=sys.stderr)",), "why")}
        listed = ("a.py", 3, "main", "print(problem, file=sys.stderr)")
        other = ("a.py", 9, "main", "print(secret, file=sys.stderr)")
        self.assertEqual([], stderr_problems([listed], allowed))
        self.assertEqual(1, len(stderr_problems([listed, other], allowed)), "one more raw write")
        self.assertEqual(1, len(stderr_problems([other], allowed)), "one raw write in place of another")
        # The #4586 gate (N1): a compare of sets would pass this.
        self.assertEqual(1, len(stderr_problems([listed, listed], allowed)), "a second copy of a listed write")
        self.assertEqual(["a.py: main no longer writes raw text to stderr; RAW_STDERR lists 1"], stderr_problems([], allowed))
        self.assertEqual(["b.py:4: f"], stderr_problems([listed, ("b.py", 4, "f", "print(x, file=sys.stderr)")], allowed))

    def test_the_check_finds_a_raw_write_to_stderr(self) -> None:
        source = textwrap.dedent(
            '''
            """Usage: x"""
            import sys
            def f(error, name, problem):
                print(f"failed: {error}", file=sys.stderr)
                print(f"failed: {display(str(error))}", file=sys.stderr)
                sys.stderr.write(name + "\\n")
                sys.stderr.write("plain\\n")
                show(sys.stderr, f"{name}\\n")
                show(sys.stderr, f"{display(name)}\\n")
                print(__doc__.split("Usage:")[1], file=sys.stderr)
                print(problem)
            def show_error(program, error):
                print(f"{program}: {display(str(error))}", file=sys.stderr)
            '''
        ).encode()
        self.assertEqual(["x.py:5: f", "x.py:7: f", "x.py:9: f"], raw_stderr_writes(source, "x.py"))

    def test_the_check_reads_an_exit_message_and_the_names_it_shows(self) -> None:
        # The #4586 gate (M2): SystemExit(str(error)) wrote a raw path to
        # stderr, and the check did not see a message given to SystemExit.
        source = textwrap.dedent(
            '''
            import sys
            LIMIT = 60
            def f(error, given):
                raise SystemExit(str(error))
                raise SystemExit(display(str(error)))
                raise SystemExit(f"did not finish in {LIMIT} s")
                raise SystemExit(1)
                sys.exit(str(error))
                reason = display(str(error))
                sys.exit(f"failed: {reason}")
                mixed = display(str(error))
                mixed = str(error)
                sys.exit(mixed)
                sys.exit(given)
                text = "a"
                text += display(given)
                print(text, file=sys.stderr)
                for item in given:
                    print(item, file=sys.stderr)
                raise SystemExit(f"status {error.returncode:d}: {reason}")
                raise SystemExit(f"status {error.returncode}")
                raise SystemExit(f"status {error.returncode:d}" + (f": {reason}" if reason else ""))
                raise SystemExit(f"status {error.returncode:d}" + (f": {given}" if given else ""))
                raise SystemExit(f"status {error.returncode:d}" + ("" if given else f": {given}"))
            if __name__ == "__main__":
                sys.exit(main())
                raise SystemExit(main())
            '''
        ).encode()
        # The last raw case has the outside text in the `else` side (the
        # merge check of #4586, N5), so a rule that reads only the `if` side
        # misses it.
        self.assertEqual(["x.py:5: f", "x.py:9: f", "x.py:14: f", "x.py:15: f", "x.py:20: f", "x.py:22: f", "x.py:24: f", "x.py:25: f"], raw_stderr_writes(source, "x.py"))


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


class ToolTests(unittest.TestCase):
    """How scripts/zig_facts.py builds and runs its tool."""

    def test_a_relative_cache_folder_is_read_from_where_the_check_runs_and_the_build_writes_nothing_in_the_repository(self) -> None:
        # The deep review of #4260: with ZIG_GLOBAL_CACHE_DIR=rel-cache, the
        # build ran in the repository, so Zig wrote its cache there, and the
        # tool's path stayed relative to the folder the check ran from.
        with tempfile.TemporaryDirectory() as folder:
            top = pathlib.Path(folder).resolve()
            repository = top / "repository"
            (repository / "scripts").mkdir(parents=True)
            for name in ("__init__.py", "child_process.py", "clean_git.py", "zig_imports.py", "zig_text.py", "zig_facts.py", "zig_facts.zig"):
                shutil.copy(ROOT / "scripts" / name, repository / "scripts" / name)
            run = top / "run"
            run.mkdir()
            # A zig that asks the real one for its settings, and for a build
            # notes where it runs and what it is told, then writes a stand-in
            # tool: a real build from nothing would take most of a minute.
            tools = top / "bin"
            tools.mkdir()
            build_log = top / "build.log"
            (tools / "zig").write_text(
                "#!/bin/sh\n"
                'if [ "$1" = env ]; then PATH="$REAL_PATH" exec "$REAL_ZIG" env; fi\n'
                'printf \'%s\\n\' "$PWD" "$@" > "$BUILD_LOG"\n'
                'for argument in "$@"; do case "$argument" in -femit-bin=*) out="${argument#-femit-bin=}";; esac; done\n'
                "printf '#!/bin/sh\\n' > \"$out\" && chmod +x \"$out\"\n"
            )
            (tools / "zig").chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
                "REAL_ZIG": str(shutil.which("zig")),
                # The real zig runs with the PATH it came from: a zig that is a
                # wrapper finds the real one on PATH, and would find this one.
                "REAL_PATH": os.environ["PATH"],
                "BUILD_LOG": str(build_log),
                "ZIG_GLOBAL_CACHE_DIR": "rel-cache",
                "PYTHONPATH": str(repository),
                "PYTHONDONTWRITEBYTECODE": "1",
            }
            program = "from scripts import zig_facts\nprint(zig_facts.tool())\n"
            result = subprocess.run([sys.executable, "-B", "-c", program], cwd=run, env=env, capture_output=True, timeout=120)
            self.assertEqual(0, result.returncode, result.stderr)
            tool = pathlib.Path(result.stdout.decode().strip())
            cache = run / "rel-cache"
            self.assertTrue(tool.is_absolute(), tool)
            self.assertTrue(tool.resolve().is_relative_to(cache), tool)
            self.assertTrue(tool.is_file(), tool)
            folder, *arguments = build_log.read_text().splitlines()
            # The build runs in its own scratch folder beside the tool, and is
            # told the cache folder, so no folder it runs in can change it.
            self.assertTrue(pathlib.Path(folder).resolve().is_relative_to(tool.resolve().parent), folder)
            told = [str(pathlib.Path(arguments[i + 1]).resolve()) for i, argument in enumerate(arguments[:-1]) if argument == "--global-cache-dir"]
            self.assertEqual([str(cache)], told)
            self.assertEqual(["scripts"], sorted(path.name for path in repository.iterdir()))
            self.assertEqual(["rel-cache"], sorted(path.name for path in run.iterdir()))

    def test_a_path_that_is_not_a_regular_file_is_an_error_and_is_never_read(self) -> None:
        # The deep review of #4260: the tool read a named pipe, and waited on
        # it forever.
        zig_facts.tool()
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            os.mkfifo(root / "pipe.zig")
            (root / "folder.zig").mkdir()
            (root / "file.zig").write_text('const a = @import("a.zig");\n')
            program = (
                "import sys\nfrom pathlib import Path\nfrom scripts import zig_facts\n"
                "found = zig_facts.read(Path(sys.argv[1]), ['pipe.zig', 'folder.zig', 'file.zig'])\n"
                "print(found['pipe.zig'].error)\nprint(found['folder.zig'].error)\nprint(found['file.zig'].imports)\n"
            )
            result = subprocess.run([sys.executable, "-B", "-c", program, str(root)], cwd=ROOT, capture_output=True, timeout=60)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["is not a regular file", "is not a regular file", "((1, 'a.zig'),)"], result.stdout.decode().splitlines())

    def test_a_run_of_the_tool_that_does_not_end_fails_with_the_reason(self) -> None:
        # The deep review of #4260: the run had no time limit, unlike the
        # runs of Zig.
        with tempfile.TemporaryDirectory() as folder:
            sleeper = pathlib.Path(folder) / "zig_facts"
            sleeper.write_text("#!/bin/sh\nexec sleep 5\n")
            sleeper.chmod(0o755)
            with mock.patch.object(zig_facts, "_tool", sleeper), mock.patch.object(zig_facts, "READ_SECONDS", 1):
                start = time.perf_counter()
                # A sleeper that ignored SIGTERM, as one from a run under
                # `trap '' TERM` does, slept out its 5 s (FXC-4267).
                with self.assertRaisesRegex(zig_facts.FactsError, "^zig_facts.zig did not finish in 1 s$"), default_sigterm():
                    zig_facts.read_text("const a = 1;\n")
                self.assertLess(time.perf_counter() - start, 4.0)


class ToolBuildTests(unittest.TestCase):
    """How scripts/zig_facts.py builds its tool and which build it runs.

    CI saves Zig's global cache and restores it on other runners, so the
    tool in it must run on any CPU of its architecture, and a build made with
    other options must never be run.
    """

    VERSION = "0.17.1"

    def setUp(self) -> None:
        zig_facts._tool = None
        self.addCleanup(setattr, zig_facts, "_tool", None)
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.cache = pathlib.Path(scratch.name) / "zig-cache"
        self.commands: list[list[str]] = []

    def fake_zig(self, command: list[str], seconds: int, **options: object) -> subprocess.CompletedProcess[bytes]:
        self.commands.append(command)
        if command[1] == "env":
            output = f'.{{\n    .global_cache_dir = "{self.cache}",\n    .version = "{self.VERSION}",\n}}\n'
            return subprocess.CompletedProcess(command, 0, output.encode("utf-8"), b"")
        emit = next(arg for arg in command if arg.startswith("-femit-bin="))
        pathlib.Path(emit.removeprefix("-femit-bin=")).write_bytes(b"built")
        return subprocess.CompletedProcess(command, 0, b"", b"")

    def tool(self) -> pathlib.Path:
        with mock.patch.object(zig_facts.shutil, "which", return_value="/z/zig"), mock.patch.object(zig_facts, "zig_run", self.fake_zig):
            return zig_facts.tool()

    def builds(self) -> list[list[str]]:
        return [command for command in self.commands if command[1] == "build-exe"]

    def test_the_tool_is_built_for_the_baseline_cpu(self) -> None:
        # CI's Checks and models job restored a tool built on a runner with
        # newer CPU features, and the compactor check died with status -4.
        self.tool()
        [build] = self.builds()
        self.assertIn("-mcpu=baseline", build)
        self.assertEqual(["-O", "ReleaseSafe"], build[2:4])

    def test_a_tool_built_with_other_options_is_not_run(self) -> None:
        # The key of a build for the building machine's CPU, as main made it
        # before #4490: the source and the Zig version only.
        old_key = hashlib.sha256(zig_facts.SOURCE.read_bytes() + b"\0" + self.VERSION.encode("utf-8")).hexdigest()[:16]
        old = self.cache / "fx-zig-facts" / old_key / "zig_facts"
        old.parent.mkdir(parents=True)
        old.write_bytes(b"native")
        tool = self.tool()
        self.assertNotEqual(old, tool)
        self.assertEqual(1, len(self.builds()))
        self.assertEqual(b"built", tool.read_bytes())

    def test_a_built_tool_is_run_again_without_a_build(self) -> None:
        first = self.tool()
        zig_facts._tool = None
        self.assertEqual(first, self.tool())
        self.assertEqual(1, len(self.builds()))

    def test_a_zig_that_cannot_start_fails_with_the_reason(self) -> None:
        # The deep review of #4512: a zig on PATH whose interpreter is missing
        # ended the check with an OSError traceback and exit 1.
        zig = self.cache.parent / "zig"
        zig.write_text("#!/no/such/interpreter/for/zig\n")
        zig.chmod(0o755)
        with mock.patch.object(zig_facts.shutil, "which", return_value=str(zig)):
            with self.assertRaises(zig_facts.FactsError) as raised:
                zig_facts.tool()
        self.assertIn(f"cannot run {zig} env: ", str(raised.exception))

    def test_a_zig_failure_with_no_message_gives_its_status_alone(self) -> None:
        # The deep review of #4577: an empty stderr left ": " at the end.
        def failing(command: list[str], seconds: int, **options: object) -> subprocess.CompletedProcess[bytes]:
            if command[1] == "env":
                return self.fake_zig(command, seconds, **options)
            return subprocess.CompletedProcess(command, 1, b"", b" \n")

        with mock.patch.object(zig_facts.shutil, "which", return_value="/z/zig"), mock.patch.object(zig_facts, "zig_run", failing):
            with self.assertRaises(zig_facts.FactsError) as raised:
                zig_facts.tool()
        self.assertEqual(f"zig build-exe {zig_facts.SOURCE.name} failed with status 1", str(raised.exception))
        env = subprocess.CompletedProcess(["zig", "env"], 3, b"", b"")
        with mock.patch.object(zig_facts.shutil, "which", return_value="/z/zig"), mock.patch.object(zig_facts, "zig_run", return_value=env):
            with self.assertRaises(zig_facts.FactsError) as raised:
                zig_facts.tool()
        self.assertEqual("zig env failed with status 3", str(raised.exception))
        self.assertEqual("x failed with status 2: why", zig_facts.failed("x", 2, b"why\n"))

    def test_a_tool_that_cannot_start_fails_with_the_reason(self) -> None:
        # The gate of #4490: a file at the key without its exec bit ended the
        # check with a PermissionError traceback and exit 1.
        tool = self.cache / "zig_facts"
        tool.parent.mkdir(parents=True)
        tool.write_bytes(b"#!/bin/sh\n")
        tool.chmod(0o644)
        zig_facts._tool = tool
        with self.assertRaises(zig_facts.FactsError) as raised:
            zig_facts.read(ROOT, ["build.zig"])
        self.assertIn(f"cannot run zig_facts.zig from {tool}: ", str(raised.exception))


class PythonAssertTests(unittest.TestCase):
    """`python3 -O` runs no assert statement, so a check in a script or a
    test helper that holds a test valid raises on its own (#6241's review).
    An assert that only narrows a type may stay: under -O the next line
    fails on the value anyway."""

    def test_no_tracked_python_file_checks_with_assert(self) -> None:
        # Every tracked Python file, not a list of folders, so a copy of a
        # helper in a new folder is read too (#6301's review: benchmarks/).
        names = [name for name in run_git(ROOT, "ls-files", "-z", "--", "*.py").split("\0") if name]
        self.assertIn("benchmarks/first_frame_test.py", names)
        found = []
        for name in names:
            for node in ast.walk(ast.parse((ROOT / name).read_text(encoding="utf-8"))):
                if isinstance(node, ast.Assert) and not narrows_a_type(node.test):
                    found.append(f"{name}:{node.lineno}: assert {ast.unparse(node.test)}")
        self.assertEqual([], found)

    def test_only_a_test_that_narrows_a_type_narrows_one(self) -> None:
        narrowing = (
            "isinstance(x, int)",
            "callable(f)",
            "x is not None",
            "a.b is not None",
            "a[0] is not None",
            "x is not None and isinstance(y, str) and callable(z)",
            "isinstance(a.b, int)",
            "isinstance(a[0], (int, str))",
            "isinstance(x, mod.Type)",
            "callable(a.f)",
            "a.b[0].c is not None",
        )
        checking = (
            "x == 1",
            "x",
            "not x",
            "len(x)",
            "obj.isinstance(x, int)",
            "x is None",
            "x is not False",
            "x is not None or y is not None",
            "x is not None and y == 1",
            "a is not None is not None",
            "0 < x < 3",
            # A call's value is not kept, so no next line fails on it.
            "f() is not None",
            "f().attr is not None",
            "f()[0] is not None",
            "a[f()] is not None",
            "a[(y := 1)] is not None",
            "(x == 1).real is not None",
            "isinstance(f(), int)",
            "isinstance(x := f(), int)",
            "isinstance()",
            "isinstance(x, int, y)",
            "isinstance(obj=x, classinfo=int)",
            "callable(f())",
            "callable()",
            # The types are read too, so no type check runs a call that -O drops.
            "isinstance(x, *t)",
            "isinstance(x, f())",
            "isinstance(x, (y := int))",
            "isinstance(x, (int, f()))",
            "isinstance(x, (int, *t))",
        )
        for text in narrowing:
            with self.subTest(text):
                self.assertTrue(narrows_a_type(ast.parse(text, mode="eval").body))
        for text in checking:
            with self.subTest(text):
                self.assertFalse(narrows_a_type(ast.parse(text, mode="eval").body))


def narrows_a_type(test: ast.expr) -> bool:
    """Whether an assert's test is only `isinstance(place, types)`,
    `callable(place)`, or `place is not None` for a kept place
    (`kept_place`) and plain types (`plain_types`), or such tests joined by
    `and`."""
    if isinstance(test, ast.BoolOp) and isinstance(test.op, ast.And):
        return all(narrows_a_type(value) for value in test.values)
    if isinstance(test, ast.Call) and isinstance(test.func, ast.Name) and not test.keywords:
        if test.func.id == "isinstance":
            return len(test.args) == 2 and kept_place(test.args[0]) and plain_types(test.args[1])
        if test.func.id == "callable":
            return len(test.args) == 1 and kept_place(test.args[0])
        return False
    if not (isinstance(test, ast.Compare) and len(test.ops) == 1 and isinstance(test.ops[0], ast.IsNot)):
        return False
    none = test.comparators[0]
    return isinstance(none, ast.Constant) and none.value is None and kept_place(test.left)


def kept_place(node: ast.expr) -> bool:
    """Whether `node` names a value that a later line reads again: a name,
    or an attribute or an item of one, by an index that runs nothing. A
    call's value, or a value built in the test, is not kept, so no later
    line fails on it under -O."""
    if isinstance(node, ast.Name):
        return True
    if isinstance(node, ast.Attribute):
        return kept_place(node.value)
    if isinstance(node, ast.Subscript):
        return kept_place(node.value) and runs_nothing(node.slice)
    return False


def plain_types(node: ast.expr) -> bool:
    """Whether `node`, isinstance's types, is one value as written: no
    unpacking, which could make more or fewer arguments, and nothing that
    runs, which -O would skip."""
    return runs_nothing(node) and not any(isinstance(inner, ast.Starred) for inner in ast.walk(node))


def runs_nothing(node: ast.expr) -> bool:
    """Whether reading `node` runs no call, `:=`, `await`, or `yield`."""
    runs = (ast.Call, ast.NamedExpr, ast.Await, ast.Yield, ast.YieldFrom)
    return not any(isinstance(inner, runs) for inner in ast.walk(node))


if __name__ == "__main__":
    unittest.main()
