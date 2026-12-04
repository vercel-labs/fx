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

import bisect
import os
import re
import stat
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from scripts.zig_imports import OPEN_CHAR, OPEN_STRING, WHITESPACE, ImportPathError, display, import_path, import_paths, real_path, string_value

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
    and outside line comments when `skip_comments` is set. The files and
    folders `allowed`, each of which must be in the tree, may hold them."""

    sources: str | tuple[str, ...]
    patterns: tuple[str, ...]
    message: str
    until_test: bool = True
    skip_comments: bool = True
    allowed: tuple[str, ...] = ()


# A container-level variable: mutable global state, per thread or not.
MUTABLE_GLOBAL = r"^(?:pub )?(?:export |extern )?(?:threadlocal )?var "
@dataclass(frozen=True)
class NameFrontDoor:
    """Production code outside `module`, everything outside its files'
    top-level test blocks, compares no name with the module's `constant`, through any import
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
    "request-door": (
        Scan(
            "src",
            (
                # std.http.Client.request and std.http.Client.fetch, which
                # opens through it.
                r"\.request\((?:\.[A-Z]+|[A-Za-z_.]*method)\s*,",
                r"\.fetch\(\.\{",
                # A raw connect(2) or a DNS lookup of fx's own.
                r"(?:system|std\.c)\.connect\(",
                r"HostName\.lookup\(",
                r"getaddrinfo\(",
            ),
            "Every request fx sends opens through net_proxy.open, and web_fetch's own lookups and connects go through "
            "src/tools/web/http_fetch.zig; both hold once a close saved the turns "
            "(tests/tla/recovery/HeadlessClose.tla NoStepAfterClose). Open requests there, not with std.http.Client or a raw socket:",
            allowed=(
                "src/core/shared/net_proxy.zig",
                "src/core/shared/ipv6_loopback.zig",
                # fx's connect for the process std.Io, which std.http's
                # connects reach only under net_proxy.open.
                "src/core/shared/net_connect.zig",
                # web_fetch's pinned client, which holds before each lookup
                # and each connect.
                "src/tools/web/http_fetch.zig",
                # The MCP engine imports only std. Its host hands in how a
                # request opens, and fx's hands in net_proxy.open; this is
                # the default for the engine's own lab.
                "src/mcp/host.zig",
            ),
        ),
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
    sources = tree.sources(rule.sources)
    for place in rule.allowed:
        tree.need(place, folder=not place.endswith(".zig"))
    for source in sources:
        if any(inside(source, place) for place in rule.allowed):
            continue
        for number, line in enumerate(tree.text(source).split("\n"), start=1):
            if rule.until_test and TEST_START.match(line):
                break
            if rule.skip_comments and COMMENT_LINE.match(line):
                continue
            if any(pattern.search(line) for pattern in patterns):
                found.append(f"{display(source)}:{number}: {display(line)}")
    return found


class Code:
    """A Zig file's text read as Zig's tokenizer reads it, with the same
    string, char literal, and comment rules as the reader. `code` is the text
    with every string, char literal, comment, and multiline string line
    blanked, offsets and line breaks kept, so brackets and names in it are
    code; a quoted name such as @"tb" stays. `strings` holds each string's
    offset and decoded value. `tests` holds each top-level test block's span."""

    TOKEN = re.compile(
        rf"(?P<name>@{OPEN_STRING})|(?P<string>{OPEN_STRING})|{OPEN_CHAR}|//[^\n]*|\\\\[^\n]*",
        re.MULTILINE,
    )

    def __init__(self, text: str) -> None:
        self.text = text
        parts = []
        self.strings: list[tuple[int, str]] = []
        written = 0
        for token in self.TOKEN.finditer(text):
            if token.group("name") is not None:
                continue
            if token.group("string") is not None:
                literal = token.group("string")
                closed = len(literal) > 1 and literal.endswith('"')
                self.strings.append((token.start(), string_value(literal[1:-1] if closed else literal[1:])))
            parts.append(text[written : token.start()])
            parts.append(" " * (token.end() - token.start()))
            written = token.end()
        parts.append(text[written:])
        self.code = "".join(parts)
        self.tests: list[tuple[int, int]] = []
        for test in re.finditer(r"(?m)^test(?![A-Za-z0-9_])", self.code):
            if self.tests and test.start() < self.tests[-1][1]:
                continue
            brace = self.code.find("{", test.end())
            self.tests.append((test.start(), len(self.code) if brace < 0 else self.closing(brace, "{", "}")))

    BRACKETS = {"(": re.compile(r"[()]"), "{": re.compile(r"[{}]")}

    def closing(self, opening_at: int, opening: str, closer: str) -> int:
        """Where the bracket that closes the one at `opening_at` ends."""
        depth = 0
        for bracket in self.BRACKETS[opening].finditer(self.code, opening_at):
            depth += 1 if bracket.group() == opening else -1
            if depth == 0:
                return bracket.end()
        return len(self.code)

    def block(self, offset: int) -> tuple[int, int]:
        """The span of the innermost block that holds `offset`: the braces of a
        function, a struct, or any other block, or the whole file."""
        opened: list[int] = []
        for brace in self.BRACKETS["{"].finditer(self.code, 0, offset):
            if brace.group() == "{":
                opened.append(brace.start())
            elif opened:
                opened.pop()
        if not opened:
            return (0, len(self.code))
        return (opened[-1], self.closing(opened[-1], "{", "}"))

    def in_test(self, offset: int) -> bool:
        index = bisect.bisect_right(self.tests, (offset, len(self.code))) - 1
        return index >= 0 and self.tests[index][0] <= offset < self.tests[index][1]

    def line(self, offset: int) -> int:
        return self.text.count("\n", 0, offset) + 1


IDENTIFIER = r'(?:[A-Za-z_][A-Za-z0-9_]*|@"[^"\n]*")'
# The start of a declaration: `const` or `var` where a statement starts, at
# the start of the file or after `;`, `{`, or `}`, as in `pub const x = ...`
# or `comptime var i = ...`. In `[]const u8` or `*const T`, const qualifies a
# pointer and declares nothing.
DECLARES = rf"(?:\A|(?<=[;{{}}])){WHITESPACE}*(?:(?:pub|export|threadlocal|comptime){WHITESPACE}+)*(?:const|var){WHITESPACE}+({IDENTIFIER}){WHITESPACE}*(?::[^=;]*)?={WHITESPACE}*"
# A declaration `const name = value;` whose value is a short path such as
# std.mem or toolbox.tool_name.
DECLARATION = re.compile(rf"{DECLARES}([A-Za-z0-9_@\"{WHITESPACE[1:-1]}.]{{1,200}}?){WHITESPACE}*;")


def declarations(code: str) -> dict[str, list[tuple[str, int]]]:
    """Each short value a file declares a constant as, with no white space,
    and the names it declares as it, with each declaration's offset."""
    found: dict[str, list[tuple[str, int]]] = {}
    for declaration in DECLARATION.finditer(code):
        found.setdefault(re.sub(WHITESPACE, "", declaration.group(2)), []).append((declaration.group(1), declaration.start()))
    return found


def spells(text: str, value: str) -> bool:
    """Whether a string in `text` may hold `value`, written as it is or with
    escapes. Only a string made of escapes and the letters of `value` can, so
    only those are decoded."""
    if f'"{value}"' in text:
        return True
    letters = re.escape("".join(sorted(set(value))))
    candidates = re.finditer(rf'"((?:\\(?:x[0-9a-fA-F]{{2}}|u\{{[0-9a-fA-F]*\}}|.)|[{letters}])*)"', text)
    return any("\\" in match.group(1) and string_value(match.group(1)) == value for match in candidates)


def name_front_door(tree: Tree, rule: NameFrontDoor) -> list[str]:
    sources = tree.files(".", f":(exclude){rule.module}")
    tree.need(rule.module)
    found = []
    for source in sources:
        imports = [i for i in tree.imports(source) if rule.module in i.paths()]
        text = tree.text(source)
        if not imports and not spells(text, rule.value):
            continue
        code = Code(text)
        declared = declarations(code.code)
        line_starts = [0] + [m.end() for m in re.finditer("\n", text)]
        # Each name the file gives the module or its constant, with the block
        # it holds in: a name declared in a function holds only there.
        aliases: list[tuple[str, tuple[int, int]]] = []
        constants: list[tuple[str, tuple[int, int]]] = []
        spans: list[tuple[int, int]] = []
        for imported in imports:
            at = code.code.find("@import", line_starts[imported.line - 1])
            if at < 0:
                continue
            after = code.closing(code.code.find("(", at), "(", ")")
            field = re.compile(rf"{WHITESPACE}*\.{WHITESPACE}*{re.escape(rule.constant)}(?![A-Za-z0-9_])").match(code.code, after)
            statement = max(code.code.rfind(mark, 0, at) for mark in ";{}") + 1
            bound = re.match(rf"{DECLARES}$", code.code[statement:at])
            if field is None:
                if bound is not None:
                    aliases.append((bound.group(1), code.block(at)))
            elif bound is not None:
                constants.append((bound.group(1), code.block(at)))
            else:
                spans.append((at, field.end()))
        for alias, _ in aliases:
            constants += [(name, code.block(offset)) for name, offset in declared.get(f"{alias}.{rule.constant}", [])]
        # A constant bound to one of those constants, as in `const b = a;`.
        known = {name for name, _ in constants}
        while True:
            more = [(name, code.block(offset)) for value in known for name, offset in declared.get(value, []) if name not in known]
            if not more:
                break
            constants += more
            known |= {name for name, _ in more}
        names = [(re.compile(rf"(?<![A-Za-z0-9_.@]){re.escape(alias)}{WHITESPACE}*\.{WHITESPACE}*{re.escape(rule.constant)}(?![A-Za-z0-9_])"), block) for alias, block in aliases]
        names += [(re.compile(rf"(?<![A-Za-z0-9_.@]){re.escape(constant)}(?![A-Za-z0-9_])"), block) for constant, block in constants]
        named = [at for at, value in code.strings if value == rule.value]
        # std.mem.eql, and the names the file gives std.mem or std.mem.eql,
        # each in its block. std.mem.eql has a dot before mem; a name the file
        # gives it has none.
        callees = [(re.compile(rf"(?<![A-Za-z0-9_@])mem{WHITESPACE}*\.{WHITESPACE}*eql{WHITESPACE}*\("), (0, len(code.code)))]
        callees += [(re.compile(rf"(?<![A-Za-z0-9_.@]){re.escape(m)}{WHITESPACE}*\.{WHITESPACE}*eql{WHITESPACE}*\("), code.block(offset)) for m, offset in declared.get("std.mem", [])]
        callees += [(re.compile(rf"(?<![A-Za-z0-9_.@]){re.escape(e)}{WHITESPACE}*\("), code.block(offset)) for e, offset in declared.get("std.mem.eql", [])]
        calls = sorted({call.end() - 1: call.start() for callee, (low, high) in callees for call in callee.finditer(code.code, low, high)}.items())
        for opening, start in calls:
            if code.in_test(start):
                continue
            closing = code.closing(opening, "(", ")")
            hit = (
                any(low <= start < high and pattern.search(code.code, opening, closing) for pattern, (low, high) in names)
                or any(opening <= at < closing for at, _ in spans)
                or any(opening <= at < closing for at in named)
            )
            if hit:
                number = code.line(start)
                found.append(f"{display(source)}:{number}: {display(text[line_starts[number - 1] :].split(chr(10), 1)[0].strip())}")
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
