"""Fail CI when a module's code crosses its boundary.

Each module boundary in AGENTS.md is one rule below, written as data, and
scripts/check-<name>-boundary.sh runs this check for it:

    python3 -B -m scripts.check_boundaries NAME...

Every rule reads a path as its exact bytes and applies to the file Zig reads:
the imports come from the one reader (scripts/zig_imports.py), and each
import path is resolved by its rule, from the folder of the importing file
as written (`import_path`), and as the file it really is when it is a link
(`real_path`). A rule matches folders and files, never the text of a path,
so `my_recovery/plan.zig` is not in `recovery/`, and a name with a line break
or a byte that is not UTF-8 is matched and shown whole.

The check reads every Zig file git lists for a rule, tracked or untracked but
not ignored: for a front door, every one in the repository outside the
module. It prints each finding with every byte that could drive a terminal
written as \\xNN, and exits 1 when a rule finds any, or 2 when it cannot read
a file or git, when a folder or a file a rule names is not in the tree, or
when an import path holds a NUL byte.
"""

from __future__ import annotations

import os
import re
import stat
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from scripts.zig_imports import WHITESPACE, ImportPathError, display, import_path, import_paths, real_path

# A generated, test-only list that imports every file with tests for the unit
# test shards; it is not a dependency.
UNIT_TEST_LIST = "src/unit_test_files.zig"


@dataclass(frozen=True)
class FrontDoor:
    """Code outside `folder` imports only its front door, `door`, from it."""

    folder: str
    door: str
    message: str


@dataclass(frozen=True)
class OwnImports:
    """The files of `sources`, a folder or a list of files, import only the
    modules `names`, the files in their own folder when `own` is set, and the
    files `paths`."""

    sources: str | tuple[str, ...]
    message: str
    names: frozenset[str] = frozenset({"std"})
    own: bool = True
    paths: tuple[str, ...] = ()


@dataclass(frozen=True)
class NoReach:
    """The files of `folder` import nothing in `banned`, and a file outside
    the folder that they import imports nothing in `step_banned` itself."""

    folder: str
    banned: tuple[str, ...]
    message: str
    step_banned: tuple[str, ...]
    step_message: str


@dataclass(frozen=True)
class Scan:
    """No line of the files of `sources`, a folder or a list of files, holds
    one of `patterns`: above each file's first test when `until_test` is set,
    and outside line comments when `skip_comments` is set."""

    sources: str | tuple[str, ...]
    patterns: tuple[str, ...]
    message: str
    until_test: bool = True
    skip_comments: bool = True


# A container-level variable: mutable global state, per thread or not.
MUTABLE_GLOBAL = r"^(?:pub )?(?:export |extern )?(?:threadlocal )?var "
@dataclass(frozen=True)
class NameFrontDoor:
    """Production code outside `module`, everything outside its files' test
    blocks, compares no name with the module's `constant`, through any import
    of the module or a constant bound to it, or with the text `value`: only
    the module's own functions read such a name."""

    module: str
    constant: str
    value: str
    message: str


# What a module that decides and never acts may not hold in its production
# code: I/O, clocks, threads, allocation, or mutable globals.
ACTS = (
    r"std\.(?:Io|fs|posix|os|process|Thread|time|heap|crypto\.random)(?![A-Za-z0-9_])",
    r"std\.debug\.print",
    r"Allocator",
    MUTABLE_GLOBAL,
)

RULES: dict[str, tuple[FrontDoor | OwnImports | NoReach | Scan | NameFrontDoor, ...]] = {
    "agents": (
        FrontDoor("src/core/agents", "agents.zig", "Only src/core/agents/agents.zig may be imported from outside the agents folder:"),
        NoReach(
            "src/core/agents",
            ("src/ui", "src/core/terminal", "src/main.zig"),
            "An agent holds no screen or terminal state, so src/core/agents may not import src/ui, the terminal runtime, or main.zig:",
            ("src/ui", "src/main.zig"),
            "An agent reaches no screen through the files it imports:",
        ),
    ),
    "compactor": (
        FrontDoor("src/core/compactor", "compactor.zig", "Only src/core/compactor/compactor.zig may be imported from outside the compactor:"),
        OwnImports(
            "src/core/compactor",
            "The compactor may import only shared basics; hand anything else in through its API:",
            names=frozenset({"std", "builtin", "fuzz_seed", "fuzz_corpus"}),
            paths=tuple(f"src/core/shared/{name}.zig" for name in ("types", "debug_trace", "token_estimate", "text_utils", "io", "history_range", "testing_allocator", "json_decode", "sort_utils"))
            + ("src/core/config/model_capabilities.zig", "src/core/config/model_provider.zig"),
        ),
    ),
    "continuation": (
        FrontDoor("src/core/continuation", "continuation.zig", "Only src/core/continuation/continuation.zig may be imported from outside the continuation module:"),
        OwnImports("src/core/continuation", "The continuation module may import only std and its own files:"),
        Scan("src/core/continuation", ACTS, "The continuation module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals above its tests:"),
    ),
    "hooks": (
        FrontDoor("src/hooks", "hooks.zig", "Only src/hooks/hooks.zig may be imported from outside the hooks engine:"),
        OwnImports("src/hooks", "The hooks engine may import only std and its own files:"),
        Scan(
            "src/hooks",
            (
                MUTABLE_GLOBAL,
                # The engine writes through a writer its host hands in.
                r"std\.Io(?!\.Writer)",
                r"std\.(?:fs|posix|os|process|Thread|time|net)(?![A-Za-z0-9_])",
                r"std\.crypto\.random(?![A-Za-z0-9_])",
                r"std\.debug\.print",
                r"std\.heap\.(?:page_allocator|c_allocator|raw_c_allocator|smp_allocator|wasm_allocator|DebugAllocator|GeneralPurposeAllocator)(?![A-Za-z0-9_])",
            ),
            "The hooks engine does no I/O of its own: no files, processes, threads, clocks, random numbers, printing, or mutable globals above its tests:",
        ),
    ),
    "indexer": (
        FrontDoor("src/core/indexer", "indexer.zig", "Only src/core/indexer/indexer.zig may be imported from outside the indexer:"),
        OwnImports(
            "src/core/indexer",
            "The indexer may import only std, its own files, io.zig and debug_trace.zig:",
            names=frozenset({"std", "builtin"}),
            paths=("src/core/shared/io.zig", "src/core/shared/debug_trace.zig"),
        ),
        Scan(
            "src/core/indexer",
            (r"std\.process", r"posix_spawn", r"execv[pe]*\(", r"fork\(", r"popen\("),
            "The indexer must never start a process:",
            until_test=False,
            skip_comments=False,
        ),
        Scan(
            (
                "src/core/workspace/file_index.zig",
                "src/core/workspace/tool_files.zig",
                "src/core/workspace/grep_search.zig",
                "src/tools/filesystem/glob_files.zig",
                "src/tools/filesystem/grep_files.zig",
            ),
            (r"std\.process\.(?:run|spawn|Child)", r"safe_git"),
            "@-completion, glob_files and grep_files must list files through the indexer and never start a process:",
            skip_comments=False,
        ),
    ),
    "mods-store": (
        OwnImports(
            ("src/core/mods/store.zig", "src/core/mods/pins.zig", "src/core/mods/manifest.zig"),
            "The mod store builds standalone for its TLA+ labs, so store.zig, pins.zig, and manifest.zig may import only std, builtin, and each other:",
            names=frozenset({"std", "builtin", "fuzz_seed", "fuzz_corpus"}),
            own=False,
            paths=("src/core/mods/store.zig", "src/core/mods/pins.zig", "src/core/mods/manifest.zig"),
        ),
    ),
    "recovery": (
        FrontDoor("src/core/recovery", "recovery.zig", "Only src/core/recovery/recovery.zig may be imported from outside the recovery module:"),
        OwnImports("src/core/recovery", "The recovery module may import only std and its own files:"),
        Scan("src/core/recovery", ACTS, "The recovery module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals above its tests:"),
    ),
    "toolbox": (
        NameFrontDoor(
            "src/core/tooling/toolbox.zig",
            "tool_name",
            "toolbox",
            "Only src/core/tooling/toolbox.zig compares a name with the toolbox tool's; ask toolbox.isCall or toolbox.isAdvertised, which a build without toolbox answers too:",
        ),
    ),
    "team-readiness": (
        FrontDoor("src/core/team_readiness", "team_readiness.zig", "Only src/core/team_readiness/team_readiness.zig may be imported from outside the team readiness module:"),
        OwnImports("src/core/team_readiness", "The team readiness module may import only std and its own files:"),
        Scan("src/core/team_readiness", ACTS, "The team readiness module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals above its tests:"),
    ),
}

TEST_START = re.compile(r"test(?![A-Za-z0-9_])")
COMMENT_LINE = re.compile(rf"{WHITESPACE}*//")
# A name bound at the start of a declaration, such as `const toolbox = @import(...)`.
BOUND_NAME = re.compile(rf"(?:pub{WHITESPACE}+)?const{WHITESPACE}+([A-Za-z_][A-Za-z0-9_]*){WHITESPACE}*(?::[^=]*)?=")
NAME_COMPARE = re.compile(r"\bmem\.eql\(")


class CheckError(Exception):
    """A file or a git listing the check cannot read, with the reason."""


@dataclass(frozen=True)
class Import:
    """One @import: the file that holds it, its line, its decoded target, the
    path of the file it names (None for a module), and that file's real path
    when it is inside the repository."""

    file: str
    line: int
    target: str
    path: str | None
    real: str | None

    def shown(self) -> str:
        return f'{display(self.file)}:{self.line}:@import("{display(self.target)}")'

    def paths(self) -> tuple[str, ...]:
        """The paths this import names: as written, and the file it really is."""
        if self.path is None:
            return ()
        return (self.path,) if self.real in (None, self.path) else (self.path, self.real)


def inside(path: str, place: str) -> bool:
    """Whether `path` is the file `place` or lies in the folder `place`."""
    return path == place or path.startswith(place + "/")


class Tree:
    """The repository the check reads, each file read once."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.resolved = root.resolve()
        self.parsed: dict[str, list[Import]] = {}
        self.reals: dict[str, str | None] = {}
        self.listed: dict[tuple[str, ...], list[str]] = {}

    def files(self, *pathspecs: str) -> list[str]:
        """Every Zig file git lists for `pathspecs`, tracked or untracked but
        not ignored, by its exact name."""
        if pathspecs in self.listed:
            return self.listed[pathspecs]
        result = subprocess.run(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *pathspecs],
            cwd=self.root,
            capture_output=True,
        )
        if result.returncode != 0:
            reason = result.stderr.decode("utf-8", "surrogateescape").strip()
            raise CheckError(f"git ls-files failed with status {result.returncode}: {reason}")
        names = (os.fsdecode(name) for name in result.stdout.split(b"\0") if name)
        self.listed[pathspecs] = sorted({name for name in names if name.endswith(".zig") and self.is_file(name)})
        return self.listed[pathspecs]

    def is_file(self, path: str) -> bool:
        """Whether `path` names a file, through any link. A name git lists that
        is gone, such as a file deleted but not yet staged, and a link to
        nothing name none; a link loop or a folder that cannot be searched
        fails the check."""
        try:
            info = os.stat(self.root / path)
        except (FileNotFoundError, NotADirectoryError):
            return False
        except OSError as error:
            raise CheckError(f"cannot read {path}: {error.strerror or error}") from None
        return stat.S_ISREG(info.st_mode)

    def need(self, path: str, folder: bool = False) -> None:
        """Fails the check unless `path` is in the tree, as a folder or a file:
        a rule about a module that moved would check nothing."""
        there = (self.root / path).is_dir() if folder else self.is_file(path)
        if not there:
            raise CheckError(f"{path} is named in a boundary rule but is not in the tree")

    def real(self, path: str) -> str | None:
        """The real path of `path` (`real_path`), found once for each path."""
        if path not in self.reals:
            self.reals[path] = real_path(self.resolved, path)
        return self.reals[path]

    def sources(self, sources: str | tuple[str, ...]) -> list[str]:
        """The files of a folder, or the files a rule lists by name, each of
        which must be there."""
        if isinstance(sources, str):
            # git is asked first, so outside a repository its error is the one shown.
            files = self.files(sources)
            self.need(sources, folder=True)
            return files
        for name in sources:
            self.need(name)
        return list(sources)

    def text(self, path: str) -> str:
        """The text of the file `path` with its line breaks as written, and
        bytes that are not UTF-8 kept as they are. It is read when asked, so
        the check never holds the whole tree's text at once."""
        try:
            return (self.root / path).read_bytes().decode("utf-8", "surrogateescape")
        except OSError as error:
            raise CheckError(f"cannot read {path}: {error.strerror or error}") from None

    def imports(self, path: str) -> list[Import]:
        """Each @import of the file `path`, read once."""
        if path in self.parsed:
            return self.parsed[path]
        found = []
        for line, target in import_paths(self.text(path)):
            try:
                named = import_path(path, target)
                real = None if named is None else self.real(named)
            except ImportPathError as error:
                raise CheckError(f"{path}:{line}: {error}") from None
            found.append(Import(path, line, target, named, real))
        self.parsed[path] = found
        return found


def front_door(tree: Tree, rule: FrontDoor) -> list[str]:
    door = f"{rule.folder}/{rule.door}"
    sources = tree.files(".", f":(exclude){rule.folder}", f":(exclude){UNIT_TEST_LIST}")
    tree.need(rule.folder, folder=True)
    tree.need(door)
    found = []
    for source in sources:
        for imported in tree.imports(source):
            crossing = next((p for p in imported.paths() if inside(p, rule.folder) and p != door), None)
            if crossing is not None:
                link = f", a link to {display(crossing)}" if crossing != imported.path else ""
                found.append(imported.shown() + link)
    return found


def own_imports(tree: Tree, rule: OwnImports) -> list[str]:
    found = []
    for source in tree.sources(rule.sources):
        home = source.rsplit("/", 1)[0] if isinstance(rule.sources, tuple) else rule.sources

        def allowed(path: str) -> bool:
            return (rule.own and inside(path, home)) or path in rule.paths

        for imported in tree.imports(source):
            if imported.path is None:
                ok = imported.target in rule.names
            else:
                # A file outside the repository, as written or through a
                # link, is never the module's own.
                ok = imported.real is not None and all(allowed(p) for p in imported.paths())
            if not ok:
                found.append(imported.shown())
    return found


def no_reach(tree: Tree, rule: NoReach) -> tuple[list[str], list[str]]:
    direct, one_step = [], []
    for source in tree.sources(rule.folder):
        for imported in tree.imports(source):
            paths = imported.paths()
            if any(inside(p, place) for p in paths for place in rule.banned):
                direct.append(imported.shown())
                continue
            # A module, a path out of the repository, a file that is not
            # there, or a file of the folder itself leads nowhere. A link
            # into the folder is still read from its own folder, as Zig
            # reads it, so only the path as written counts here.
            if imported.real is None or inside(imported.path, rule.folder) or not tree.is_file(imported.path):
                continue
            for step in tree.imports(imported.path):
                if any(inside(p, place) for p in step.paths() for place in rule.step_banned):
                    one_step.append(f"{imported.shown()} leads to {step.shown()}")
    return direct, one_step


def scan(tree: Tree, rule: Scan) -> list[str]:
    patterns = [re.compile(pattern) for pattern in rule.patterns]
    found = []
    for source in tree.sources(rule.sources):
        for number, line in enumerate(tree.text(source).split("\n"), start=1):
            if rule.until_test and TEST_START.match(line):
                break
            if rule.skip_comments and COMMENT_LINE.match(line):
                continue
            if any(pattern.search(line) for pattern in patterns):
                found.append(f"{display(source)}:{number}: {display(line)}")
    return found


def literal_end(text: str, index: int) -> int:
    """Where the string, char literal, or comment that starts at `index` ends,
    or `index` when none starts there. None runs past its line."""
    char = text[index]
    if char in "\"'":
        end = index + 1
        while end < len(text) and text[end] not in (char, "\n"):
            end += 2 if text[end] == "\\" else 1
        return min(end + 1, len(text))
    if text.startswith("//", index) or text.startswith("\\\\", index):
        newline = text.find("\n", index)
        return len(text) if newline < 0 else newline
    return index


def closing(text: str, index: int, opening: str, closer: str) -> int:
    """Where the bracket that closes the one just before `index` ends, past
    any bracket inside a string, a char literal, or a comment."""
    depth = 1
    while index < len(text) and depth > 0:
        end = literal_end(text, index)
        if end != index:
            index = end
            continue
        depth += {opening: 1, closer: -1}.get(text[index], 0)
        index += 1
    return index


def without_tests(text: str) -> str:
    """A Zig file's text with each top-level test block blanked, line breaks
    kept, so what is left is its production code, on its own lines."""
    out = []
    written = 0
    for test in re.finditer(r"(?m)^test(?![A-Za-z0-9_])", text):
        if test.start() < written:
            continue
        index = test.end()
        while index < len(text) and text[index] != "{":
            end = literal_end(text, index)
            index = end if end != index else index + 1
        end = closing(text, index + 1, "{", "}")
        out.append(text[written : test.start()])
        out.append(re.sub(r"[^\n]", " ", text[test.start() : end]))
        written = end
    out.append(text[written:])
    return "".join(out)


def name_front_door(tree: Tree, rule: NameFrontDoor) -> list[str]:
    sources = tree.files(".", f":(exclude){rule.module}")
    tree.need(rule.module)
    found = []
    for source in sources:
        text = without_tests(tree.text(source))
        lines = text.split("\n")
        # The names a file gives the module, and the constants it binds to the
        # module's constant, such as `const tool_name = toolbox.tool_name;`.
        aliases = []
        for imported in tree.imports(source):
            if imported.line <= len(lines) and rule.module in imported.paths():
                bound = BOUND_NAME.match(lines[imported.line - 1].lstrip(" \t"))
                if bound:
                    aliases.append(bound.group(1))
        names = [rf"\b{re.escape(alias)}\.{re.escape(rule.constant)}(?![A-Za-z0-9_])" for alias in aliases]
        for alias in aliases:
            for bound in re.finditer(rf"\bconst{WHITESPACE}+([A-Za-z_][A-Za-z0-9_]*){WHITESPACE}*={WHITESPACE}*{re.escape(alias)}\.{re.escape(rule.constant)}{WHITESPACE}*;", text):
                names.append(rf"(?<![A-Za-z0-9_.]){re.escape(bound.group(1))}(?![A-Za-z0-9_])")
        compared = re.compile("|".join([*names, re.escape(f'"{rule.value}"')]))
        for call in NAME_COMPARE.finditer(text):
            number = text.count("\n", 0, call.start()) + 1
            line = lines[number - 1]
            if "//" in line[: call.start() - (text.rfind("\n", 0, call.start()) + 1)]:
                continue
            if compared.search(text[call.end() : closing(text, call.end(), "(", ")")]):
                found.append(f"{display(source)}:{number}: {display(line.strip())}")
    return found


def check(tree: Tree, name: str) -> list[tuple[str, list[str]]]:
    """Each broken rule of the boundary `name`, with its message and findings."""
    broken = []
    for rule in RULES[name]:
        if isinstance(rule, FrontDoor):
            broken.append((rule.message, front_door(tree, rule)))
        elif isinstance(rule, OwnImports):
            broken.append((rule.message, own_imports(tree, rule)))
        elif isinstance(rule, NoReach):
            direct, one_step = no_reach(tree, rule)
            broken += [(rule.message, direct), (rule.step_message, one_step)]
        elif isinstance(rule, NameFrontDoor):
            broken.append((rule.message, name_front_door(tree, rule)))
        else:
            broken.append((rule.message, scan(tree, rule)))
    return [(message, found) for message, found in broken if found]


def say(line: str) -> None:
    """Writes one line to stderr as UTF-8, whatever the locale's encoding."""
    sys.stderr.buffer.write(line.encode("utf-8") + b"\n")
    sys.stderr.buffer.flush()


def main(argv: list[str] | None = None) -> int:
    names = sys.argv[1:] if argv is None else argv
    if not names or any(name not in RULES for name in names):
        say(f"usage: python3 -B -m scripts.check_boundaries NAME..., where NAME is one of {', '.join(RULES)}")
        return 2
    tree = Tree(Path("."))
    try:
        broken = [result for name in names for result in check(tree, name)]
    except CheckError as error:
        say(f"boundary check: {display(str(error))}")
        return 2
    for message, found in broken:
        say(message)
        for line in found:
            say(line)
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
