"""Decide which changed Zig files hold changed macOS, BSD, or Linux code.

`scripts/detect-macos-need.sh` runs this with the change's two revisions and
the changed `.zig` paths, NUL-separated, on stdin. For each path whose change
can behave differently on macOS it prints the path and the reason, each ended
by a NUL.
It exits non-zero when it cannot read a revision or a diff, so the detector
fails instead of skipping macOS.

A change counts when, on either side of the diff:

- the file is macOS-only by name, such as `darwin_pidinfo.zig`;
- a changed line, outside comments and strings, reads the build's OS
  (`builtin.os`, `builtin.target.os`, `builtin.target.isDarwin()`, or a name
  the file sets from one of them), calls `isDarwin` or `isBSD`, uses
  `std.os.linux`, or imports a darwin or macOS file;
- a changed line sits in, or next to, a unit that does one of those: a `fn`
  or `test` body, or else the declaration around the line. A unit that only
  compares the OS with Windows-family tags does not count, since macOS and
  Linux share its other path;
- a changed line sits in a unit that such a unit names, such as the function
  a `switch (builtin.os.tag)` picks, or in a unit that calls such a unit;
- a changed line sits anywhere inside such a unit, or inside a unit it names,
  such as a method of the struct `if (builtin.os.tag == .macos) struct {...}`
  is, or of the struct `MacOnly` that `if (...) MacOnly else Other` picks.

A `.macos` value passed as data, a string such as "Darwin", a comment, and an
unchanged darwin import do not count. When the file is not UTF-8 or cannot
be split into units, such as when its brackets do not balance, every change
in it counts.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from dataclasses import dataclass, field

from scripts import child_process
from scripts.clean_git import clean_git_environment, git_command
from scripts.zig_imports import show_error

# A git read of one file or one diff takes milliseconds; a minute means it hung.
GIT_SECONDS = 60

# Tags whose branch runs on neither macOS nor Linux; a unit that compares the
# OS only with these leaves both on the same path.
OTHER_OS_TAGS = frozenset({"windows", "wasi", "freestanding", "emscripten", "uefi", "other"})
OS_TAG = re.compile(r"(?<![\w.])\.(?P<tag>[a-z][a-z0-9]*)(?![\w])")
DIRECT_OS_CODE = re.compile(r"\b(?:isDarwin|isBSD|isApple)\b|\bstd\.os\.linux\b|\bstd\.c\.darwin\b")
# A name that says macOS or darwin, such as `.macos_keychain`, `MacOSStart`,
# or a `darwin` import's name, marks a path only macOS takes. The bare
# `.macos` tag does not: alone it is data, such as a test's argument.
NAMED_TOKEN = re.compile(r"\.?[A-Za-z_]\w*")
MAC_WORD = re.compile(r"macos|darwin", re.IGNORECASE)
OS_ONLY_FILE = re.compile(r"(?:^|[_.-])(?:darwin|macos)(?:[_.-]|$)", re.IGNORECASE)
OS_ONLY_IMPORT = re.compile(r"(?:darwin|macos)", re.IGNORECASE)
NAME_DECL = re.compile(r"^\s*(?:pub\s+)?(?:const|var)\s+(\w+)\b")
FN_HEADER = re.compile(r"^(\s*)(?:pub\s+)?(?:export\s+|extern\s+|inline\s+|noinline\s+)*fn\s+(\w+)\s*\(")
TEST_HEADER = re.compile(r'^(\s*)test\b')
DECL_HEADER = re.compile(r"^(\s*)(?:pub\s+)?(?:const|var|comptime|usingnamespace)\b")
IDENT = re.compile(r"\b[A-Za-z_]\w*\b")
HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


class CannotDecide(Exception):
    pass


class NotText(Exception):
    """A side of the file is not UTF-8, so it cannot be read as Zig."""


@dataclass
class Line:
    code: str
    imports: list[str]


def strip_line(text: str) -> Line:
    """The line without comments and string contents. `@import("builtin")`
    becomes `builtin`, and every import path is kept aside."""
    stripped = text.lstrip()
    if stripped.startswith("\\\\"):
        return Line("", [])
    out: list[str] = []
    imports: list[str] = []
    index = 0
    while index < len(text):
        char = text[index]
        if text.startswith("//", index):
            break
        if char in "\"'":
            end = index + 1
            while end < len(text) and text[end] != char:
                end += 2 if text[end] == "\\" else 1
            literal = text[index + 1 : end]
            before = "".join(out)
            if char == '"' and before.rstrip().endswith("@import("):
                imports.append(literal)
                if literal == "builtin" and text[end + 1 : end + 2] == ")":
                    out = list(before.rstrip()[: -len("@import(")] + "builtin")
                    index = end + 2
                    continue
            out.append(char + char)
            index = end + 1
            continue
        out.append(char)
        index += 1
    return Line("".join(out), imports)


@dataclass(eq=False)
class Unit:
    start: int
    end: int
    name: str | None
    # The unit's lines that no unit inside it holds.
    own: list[str] = field(default_factory=list)


OPENERS = "({["
CLOSERS = ")}]"


def block_end(lines: list[str], start: int, body: bool) -> int:
    """The last line of the unit that starts on `start`. With comments and
    strings gone, brackets balance: a body (`fn`, `test`, `comptime`) ends
    when its braces close, and a declaration at the `;` that ends it."""
    depth = 0
    opened = False
    for index in range(start, len(lines)):
        line = lines[index]
        for char in line:
            if char in OPENERS:
                depth += 1
                opened = opened or char == "{"
            elif char in CLOSERS:
                depth -= 1
                if depth < 0:
                    raise CannotDecide(f"line {index + 1} closes more than it opens")
        if depth == 0:
            if body and opened:
                return index
            if line.rstrip().endswith(";"):
                return index
    raise CannotDecide(f"the unit from line {start + 1} has no end")


def split_units(code: list[str]) -> tuple[list[Unit], list[Unit | None]]:
    """Each `fn` and `test` body, at any depth, and each declaration outside
    them, by the lines zig fmt gives it; and the innermost unit of each line."""
    units: list[Unit] = []
    body_end = -1
    for index, line in enumerate(code):
        fn = FN_HEADER.match(line)
        test = TEST_HEADER.match(line)
        if fn or test:
            end = block_end(code, index, body=True)
            units.append(Unit(index, end, fn.group(2) if fn else None))
            body_end = max(body_end, end)
            continue
        if index <= body_end:
            continue
        decl = DECL_HEADER.match(line)
        if decl:
            name = NAME_DECL.match(line)
            end = block_end(code, index, body=line.lstrip().startswith("comptime"))
            units.append(Unit(index, end, name.group(1) if name else None))
    owner: list[Unit | None] = [None] * len(code)
    # Wider units first, so a nested unit takes its lines from the one around it.
    for unit in sorted(units, key=lambda unit: unit.start - unit.end):
        for index in range(unit.start, unit.end + 1):
            owner[index] = unit
    for index, unit in enumerate(owner):
        if unit is not None:
            unit.own.append(code[index])
    return units, owner


MAC_OR_LINUX_TAGS = frozenset({"macos", "ios", "linux", "freebsd", "netbsd", "openbsd", "dragonfly"})
OS_PREDICATE_OR_VERSION = re.compile(r"\.is[A-Z]\w*\s*\(|\bversion_range\b|\.version\b")


@dataclass
class OsNames:
    """How this file reads the build's OS: `builtin` and its aliases, and the
    names it sets at container level from an OS choice, such as
    `const supported = switch (builtin.target.os.tag) { .linux, .macos => true, ... };`."""

    reads: list[re.Pattern[str]]
    derived: list[re.Pattern[str]]

    def selects(self, text: str) -> bool:
        """Whether `text` picks a path by OS in a way that tells macOS from
        Linux. Passing the OS along as data, or comparing it only with
        Windows-family tags, does not."""
        if DIRECT_OS_CODE.search(text) or mac_named(text):
            return True
        if any(pattern.search(text) for pattern in self.derived):
            return True
        if not any(pattern.search(text) for pattern in self.reads):
            return False
        tags = {match.group("tag") for match in OS_TAG.finditer(text)}
        if tags & MAC_OR_LINUX_TAGS:
            return True
        if tags & OTHER_OS_TAGS:
            return False
        return OS_PREDICATE_OR_VERSION.search(text) is not None


def os_names(code: list[str], units: list[Unit], bodies: set[int]) -> OsNames:
    builtin_names = {"builtin"}
    for line in code:
        alias = re.match(r"^\s*(?:pub\s+)?const\s+(\w+)\s*=\s*builtin\s*;", line)
        if alias:
            builtin_names.add(alias.group(1))
    names = OsNames(
        [re.compile(rf"\b{re.escape(name)}\.(?:os\b|target\.os\b|target\.is[A-Z]\w*)") for name in sorted(builtin_names)],
        [],
    )
    derived: set[str] = set()
    changed = True
    while changed:
        changed = False
        for unit in units:
            if unit.start in bodies or unit.name is None or unit.name in derived or unit.name in builtin_names:
                continue
            if names.selects("\n".join(unit.own)):
                derived.add(unit.name)
                names.derived.append(re.compile(rf"(?<![\w.]){re.escape(unit.name)}\b"))
                changed = True
    return names


@dataclass
class Analysis:
    code: list[str]
    imports: list[list[str]]
    units: list[Unit]
    owner: list[Unit | None]
    names: OsNames
    os_units: list[Unit]
    # The units an OS declaration outside any body names, such as the struct
    # `const Selected = if (builtin.os.tag == .macos) MacOnly else Other;` picks.
    picked: list[Unit]
    related: list[Unit]


def mac_named(text: str) -> bool:
    for token in NAMED_TOKEN.findall(text):
        if token == ".macos":
            continue
        if MAC_WORD.search(token):
            return True
    return False


def check_balanced(code: list[str]) -> None:
    """Brackets balance over the whole file, as they do in Zig that builds.
    A file where they do not cannot be split into units."""
    depth = 0
    for index, line in enumerate(code):
        for char in line:
            if char in OPENERS:
                depth += 1
            elif char in CLOSERS:
                depth -= 1
                if depth < 0:
                    raise CannotDecide(f"line {index + 1} closes more than the file opened")
    if depth != 0:
        raise CannotDecide("the file's brackets do not balance")


def analyze(source: str) -> Analysis:
    stripped = [strip_line(line) for line in source.split("\n")]
    code = [line.code for line in stripped]
    check_balanced(code)
    units, owner = split_units(code)
    bodies = {unit.start for unit in units if FN_HEADER.match(code[unit.start]) or TEST_HEADER.match(code[unit.start])}
    names = os_names(code, units, bodies)
    os_units = [unit for unit in units if names.selects("\n".join(unit.own))]
    os_unit_names = {unit.name for unit in os_units if unit.name}
    named_by_os = {ident for unit in os_units for line in unit.own for ident in IDENT.findall(line)}
    # A test or a function that only uses a type does not pick it by OS.
    named_by_os_declarations = {
        ident for unit in os_units if unit.start not in bodies for line in unit.own for ident in IDENT.findall(line)
    }
    picked = [unit for unit in units if unit.name is not None and unit.name in named_by_os_declarations]
    related = [
        unit
        for unit in units
        if unit in os_units
        or (unit.name is not None and unit.name in named_by_os)
        or any(ident in os_unit_names for line in unit.own for ident in IDENT.findall(line))
    ]
    return Analysis(code, [line.imports for line in stripped], units, owner, names, os_units, picked, related)


def line_reason(analysis: Analysis, number: int) -> str | None:
    """Why line `number` (1-based) counts, or None."""
    index = number - 1
    if index < 0 or index >= len(analysis.code):
        return None
    if analysis.names.selects(analysis.code[index]):
        return f"line {number} picks a path by OS"
    if any(OS_ONLY_IMPORT.search(path) for path in analysis.imports[index]):
        return f"line {number} imports a macOS file"
    unit = analysis.owner[index]
    if unit is not None and unit in analysis.related:
        label = f" {unit.name}" if unit.name else ""
        kind = "an OS branch" if unit in analysis.os_units else "a unit that an OS branch picks or that calls one"
        return f"line {number} is in{label}, {kind}"
    # A method of a struct that an OS branch is, or picks, runs only there.
    for outer in analysis.units:
        if outer is unit or not outer.start <= index <= outer.end:
            continue
        if outer in analysis.os_units or outer in analysis.picked:
            label = f" {outer.name}" if outer.name else ""
            kind = "an OS branch" if outer in analysis.os_units else "a unit that an OS branch picks"
            return f"line {number} is inside{label}, {kind}"
    for near in (index - 1, index + 1):
        if 0 <= near < len(analysis.code) and analysis.names.selects(analysis.code[near]):
            return f"line {number} is next to OS code on line {near + 1}"
    return None


def changed_lines(base: str, head: str, path: str) -> tuple[list[int], list[int]]:
    """The base lines a change removed and the head lines it added. The lines
    next to each are checked in `line_reason`."""
    result = git(["-c", "core.quotePath=false", "diff", "--no-renames", "-U0", "--no-color", base, head, "--", path])
    if result.returncode != 0:
        raise CannotDecide(f"git diff failed for {path}")
    removed: list[int] = []
    added: list[int] = []
    for raw in result.stdout.decode("utf-8", "replace").splitlines():
        hunk = HUNK.match(raw)
        if not hunk:
            continue
        old_start, old_count = int(hunk.group(1)), int(hunk.group(2) or "1")
        new_start, new_count = int(hunk.group(3)), int(hunk.group(4) or "1")
        removed += range(old_start, old_start + old_count)
        added += range(new_start, new_start + new_count)
    return removed, added


def git(args: list[str]) -> subprocess.CompletedProcess:
    try:
        return child_process.run(git_command(os.curdir, *args), timeout_s=GIT_SECONDS, env=clean_git_environment())
    except subprocess.TimeoutExpired:
        raise CannotDecide(f"git {args[0]} did not finish in {GIT_SECONDS} s") from None
    except OSError as error:
        raise CannotDecide(f"cannot run git: {error.strerror or error}") from None


def show(revision: str, path: str) -> str | None:
    result = git(["show", f"{revision}:{path}"])
    if result.returncode != 0:
        # Not on this side: the file was added or deleted.
        exists = git(["cat-file", "-e", f"{revision}^{{commit}}"])
        if exists.returncode != 0:
            raise CannotDecide(f"cannot read revision {revision}")
        return None
    try:
        return result.stdout.decode("utf-8")
    except UnicodeDecodeError:
        raise NotText from None


def decide(base: str, head: str, path: str) -> str | None:
    """The reason the change to `path` needs macOS, or None."""
    name = path.rsplit("/", 1)[-1]
    if OS_ONLY_FILE.search(name.removesuffix(".zig")):
        return "a macOS-only file"
    removed, added = changed_lines(base, head, path)
    for revision, numbers in ((base, removed), (head, added)):
        try:
            source = show(revision, path)
        except NotText:
            return "it is not UTF-8 text, so every change counts"
        if source is None or not numbers:
            continue
        try:
            analysis = analyze(source)
        except CannotDecide as error:
            return f"cannot split it into units ({error}), so every change counts"
        for number in numbers:
            reason = line_reason(analysis, number)
            if reason:
                side = "before" if revision == base else "after"
                return f"{reason} ({side} the change)"
    return None


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: python3 -m scripts.zig_platform_code <base> <head> < paths", file=sys.stderr)
        return 2
    base, head = argv[1], argv[2]
    paths = [path for path in sys.stdin.buffer.read().decode("utf-8").split("\0") if path]
    try:
        for path in paths:
            reason = decide(base, head, path)
            if reason:
                sys.stdout.write(f"{path}\0{reason}\0")
    except CannotDecide as error:
        show_error("zig_platform_code", f"{error}; the macOS check cannot decide")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
