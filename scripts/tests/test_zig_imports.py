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

from scripts import check_boundaries, zig_facts, zig_imports, zig_text
from scripts.tests.git_env import PlainGitModule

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
            for name in ("__init__.py", "child_process.py", "zig_imports.py", "zig_text.py", "zig_facts.py", "zig_facts.zig", "check_boundaries.py", "tmux_commands.json", "check_unused_imports.py", "check_libfx_boundary.py", *checks):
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
                    # A call scan's files whose named functions may hold its calls.
                    names += [path for path, _ in getattr(rule, "allowed_in", ())]
                    # The files whose functions a start-door rule names.
                    names += [path for path, _function, _reason in getattr(rule, "exceptions", ())]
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
        self.assertEqual(['"x // y"', "", "\\\\tmux ls", "", "", ""], [line.strip() for line in facts.strings.split("\n")])
        # The code view is its other side: no string, char, or comment.
        self.assertEqual(["const a =         ;", "const b =", "", ";", "const c =    ;", ""], [line.rstrip() for line in facts.code.split("\n")])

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
        for o in (0x061C, 0x200E, 0x200F, 0x202A, 0x202E, 0x2066, 0x2069, 0x2028, 0x2029):
            with self.subTest(hex(o)):
                self.assertEqual(f"a\\u{o:04x}b", zig_imports.display(f"a{chr(o)}b"))
        # Text that only looks alike stays: right-to-left letters, a joiner in
        # an emoji sequence, CJK.
        for text in ("\u05e9\u05dc\u05d5\u05dd", "\U0001f469\u200d\U0001f4bb", "\u6f22\u5b57"):
            with self.subTest(text):
                self.assertEqual(text, zig_imports.display(text))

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
    return called.attr == "text" and bool(node.args)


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


def open_mode(call: ast.Call, at: int) -> str | None:
    """The mode a call to an open function gives, from its argument at `at`
    or its `mode=` keyword, when it is written as a string."""
    written = call.args[at] if len(call.args) > at else next((keyword.value for keyword in call.keywords if keyword.arg == "mode"), None)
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
    module_texts = names_bound_in(module_nodes, set(), is_zig_text)
    bodies = [top] + [scope_body(node) for node in ast.walk(tree) if isinstance(node, SCOPES)]
    found = set()
    for body in bodies:
        nodes = scope_nodes(body)
        zig_names = names_bound_in(nodes, module_paths, names_zig)
        text_names = names_bound_in(nodes, module_texts, is_zig_text)
        for node in nodes:
            if not isinstance(node, ast.Call):
                continue
            call = node.func
            name = call.attr if isinstance(call, ast.Attribute) else call.id if isinstance(call, ast.Name) else None
            on_path = isinstance(call, ast.Attribute) and names_zig(call.value, zig_names)
            if name == "read_text" and on_path:
                found.add((node.lineno, "read_text"))
            elif name == "open" and (on_path or (node.args and names_zig(node.args[0], zig_names))):
                mode = open_mode(node, 0 if on_path else 1)
                if mode is None or not set(mode) & set("bwax"):
                    found.add((node.lineno, "open"))
            elif isinstance(call, ast.Attribute) and is_zig_text(call.value, text_names):
                written = [arg.value for arg in node.args if isinstance(arg, ast.Constant)]
                if name == "splitlines" or (name == "split" and written == ["\n"]):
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
            for name in ("__init__.py", "child_process.py", "zig_imports.py", "zig_text.py", "zig_facts.py", "zig_facts.zig"):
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
                with self.assertRaisesRegex(zig_facts.FactsError, "^zig_facts.zig did not finish in 1 s$"):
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


if __name__ == "__main__":
    unittest.main()
