"""Facts about Zig files, read by Zig's own parser.

Every repository script that reads Zig source gets its facts here, so it
reads the source the way Zig does: scripts/zig_facts.zig parses each file
with std.zig.Ast and reports its imports, top-level tests, container-level
variables, std.mem.eql calls, the calls that start a process, top-level
declarations and the references to their names, each @field call and the
name it reads, and each switch and the name its operand ends in. When asked,
it also reports every call, the file with its comments and strings blanked,
the file with all but its strings blanked, and, with --names, every name as
Zig reads it with the names of what it is a field of (`names`), each
function's bytes and name (`fn_spans`), and each binding's value and kind
(`bindings`). See that file for the exact facts. The first use builds the
tool once, in ReleaseSafe for the baseline CPU, into fx-zig-facts/ in Zig's
global cache, keyed by its source, the Zig version and its build options, so
every checkout shares the build; later uses run that binary.

Each name, path, and text keeps its exact bytes: a byte that is not UTF-8
is held as a surrogate, as os.fsdecode holds it.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path
from typing import NamedTuple

from scripts import child_process, zig_text
from scripts.zig_imports import string_value

REPOSITORY = Path(__file__).resolve().parent.parent
SOURCE = REPOSITORY / "scripts" / "zig_facts.zig"


class FactsError(Exception):
    """Zig or the tool cannot run, with the reason."""


@dataclass(frozen=True)
class EqlCall:
    """One std.mem.eql call: its line, whether it is in a top-level test, and
    each value its arguments name, as ("import", path, field...), ("str",
    text), or ("other",)."""

    line: int
    in_test: bool
    values: tuple[tuple[str, ...], ...]


@dataclass(frozen=True)
class Call:
    """One call: the line of its first token, the innermost function it is
    in ("" outside one), its callee and each argument as their tokens
    joined, without spaces or comments, each cut to its first 256 bytes,
    and the byte its first token starts at."""

    line: int
    function: str
    callee: str
    args: tuple[str, ...]
    start: int


@dataclass(frozen=True)
class StartCall:
    """One call that starts a process: its line, whether it is in a top-level
    test, the innermost function it is in (None at container level), whether
    an argument names something in std.testing, and the std path it calls,
    such as ("std", "process", "spawn")."""

    line: int
    in_test: bool
    function: str | None
    testing: bool
    path: tuple[str, ...]


class NameAt(NamedTuple):
    """One name as Zig reads it: the byte it starts at, the name, a quoted
    one or an @field call's decoded, and each name of what it is a field of
    (see zig_facts.zig's `names`). A file holds thousands, so it is a tuple,
    which builds faster than a dataclass."""

    start: int
    name: str
    objects: tuple[str, ...]


class FnSpan(NamedTuple):
    """One function: its bytes, from `start` to `end`, the byte after its
    last token, the line and name of its name, and whether a test holds it."""

    start: int
    end: int
    line: int
    name: str
    in_test: bool


class Binding(NamedTuple):
    """One `const` or `var` with a value: its name, its value's bytes and
    kind, read through parentheses, `comptime`, and `@as`, the kind being its
    node's tag or a builtin's name such as `@field`, whether parentheses or
    `comptime` wrap the value anywhere on the way to it, also inside `@as`,
    and whether a test holds it (see zig_facts.zig's `bindings`)."""

    name: str
    start: int
    end: int
    kind: str
    wrapped: bool
    in_test: bool


@dataclass(frozen=True)
class Facts:
    """What Zig reads in one file. `error` is set when Zig cannot parse it or
    rejects an @import path in it, and the other facts are then empty."""

    path: str
    error: str | None
    imports: tuple[tuple[int, str], ...] = ()
    # The first and last lines of each top-level test and its name as Zig
    # names it, a string's text with its escapes decoded or an identifier's
    # name, or None for an unnamed test; and the byte the first test starts at.
    tests: tuple[tuple[int, int, str | None], ...] = ()
    tests_start: int | None = None
    # Each top-level test's bytes, in the same order: the byte it starts at
    # and the byte after its last token.
    test_bytes: tuple[tuple[int, int], ...] = ()
    # Each container-level var: its line, and the byte its declaration
    # starts at.
    globals: tuple[tuple[int, int], ...] = ()
    eql: tuple[EqlCall, ...] = ()
    # Each top-level declaration: its first and last lines, whether it is a
    # test, whether code outside the file can reach it (`pub` or `export`),
    # and its name, or None.
    decls: tuple[tuple[int, int, bool, bool, str | None], ...] = ()
    # Each top-level `const` whose value Zig reads as a string: the line it
    # starts on, whether it is `pub`, its name, and its text, decoded (see
    # zig_facts.zig's `const_strings`).
    const_strings: tuple[tuple[int, bool, str, str], ...] = ()
    # Each reference to a name that a top-level declaration declares, as its
    # line and the name; a field's name or a name after a dot is not one.
    uses: tuple[tuple[int, str], ...] = ()
    starts: tuple[StartCall, ...] = ()
    # Each @field call: its line, whether it is in a top-level test, and each
    # field name its second argument can give, as Zig decodes it (see
    # zig_facts.zig's `fields`).
    fields: tuple[tuple[int, bool, tuple[str, ...]], ...] = ()
    # Each switch: its line, whether it is in a top-level test, and each
    # name, a field's or a plain one, that its operand can end in (see
    # zig_facts.zig's `switches`).
    switches: tuple[tuple[int, bool, tuple[str, ...]], ...] = ()
    calls: tuple[Call, ...] | None = None
    # Each named function: its first and last lines and its name. Read with
    # the calls.
    functions: tuple[tuple[int, int, str], ...] | None = None
    # Each name, function, and binding, read with --names (see
    # zig_facts.zig's `names`, `fn_spans`, and `bindings`).
    names: tuple[NameAt, ...] | None = None
    fn_spans: tuple[FnSpan, ...] | None = None
    bindings: tuple[Binding, ...] | None = None
    code: str | None = None
    strings: str | None = None


def text(hex_bytes: str) -> str:
    return zig_text.decode(bytes.fromhex(hex_bytes))


_tool: Path | None = None


def zon_string(output: str, name: str) -> str | None:
    """The value of one string field of `zig env`'s output, such as
    `.version = "0.17.1",`, with its escapes decoded."""
    match = re.search(rf'^[ ]*\.{name} = "((?:[^"\\\n]|\\.)*)",$', output, re.MULTILINE)
    return None if match is None else string_value(match.group(1))


# How long `zig env`, the one build of the tool, and one run of it may take.
# A Zig that hangs, such as on a cache folder it cannot use, or a read that
# waits, fails the check instead.
ZIG_ENV_SECONDS = 60
BUILD_SECONDS = 900
READ_SECONDS = 300

# The tool is built for the oldest CPU of its architecture, not the building
# machine's: CI saves Zig's global cache and restores it on other runners, and
# a build for one runner's CPU stopped with SIGILL on a runner without its
# instructions. The options are part of the binary's key, so a build made
# with other options is never run.
BUILD_OPTIONS = ("-O", "ReleaseSafe", "-mcpu=baseline")


def zig_run(command: list[str], seconds: int, **options: object) -> subprocess.CompletedProcess[bytes]:
    """`command` run to its end, or FactsError when it takes more than `seconds`
    or cannot start, such as a zig whose interpreter is missing."""
    try:
        return child_process.run(command, timeout_s=seconds, **options)
    except subprocess.TimeoutExpired:
        raise FactsError(f"{' '.join(command[:2])} did not finish in {seconds} s") from None
    except OSError as error:
        raise FactsError(f"cannot run {' '.join(command[:2])}: {error.strerror or error}") from None


def failed(what: str, returncode: int, stderr: bytes) -> str:
    """The message for `what` that ended with `returncode`, with the reason
    from its stderr when it gave one."""
    reason = stderr.decode("utf-8", "surrogateescape").strip()
    return f"{what} failed with status {returncode}" + (f": {reason}" if reason else "")


def tool() -> Path:
    """The built tool, built once for this source, Zig version and build options."""
    global _tool
    if _tool is not None:
        return _tool
    zig = shutil.which("zig")
    if zig is None:
        raise FactsError("zig is not on PATH; the check reads Zig files with Zig's own parser")
    env = zig_run([zig, "env"], ZIG_ENV_SECONDS)
    if env.returncode != 0:
        raise FactsError(failed("zig env", env.returncode, env.stderr))
    output = env.stdout.decode("utf-8", "surrogateescape")
    named, version = zon_string(output, "global_cache_dir"), zon_string(output, "version")
    if named is None or version is None:
        raise FactsError("zig env names no global cache folder or version")
    # Zig reads a relative ZIG_GLOBAL_CACHE_DIR from the folder it runs in,
    # this one, so the folder is fixed here once, and the build is told it:
    # a build run elsewhere would read it from there instead.
    cache = Path(os.path.abspath(named))
    try:
        options = " ".join(BUILD_OPTIONS).encode("utf-8")
        key = hashlib.sha256(SOURCE.read_bytes() + b"\0" + version.encode("utf-8", "surrogateescape") + b"\0" + options).hexdigest()[:16]
    except OSError as error:
        raise FactsError(f"cannot read {SOURCE}: {error.strerror or error}") from None
    binary = cache / "fx-zig-facts" / key / "zig_facts"
    if not binary.is_file():
        try:
            binary.parent.mkdir(parents=True, exist_ok=True)
            # A build beside it, moved in whole, so a check running at the
            # same time never runs half a binary.
            with tempfile.TemporaryDirectory(dir=binary.parent) as scratch:
                built = Path(scratch) / "zig_facts"
                # The build runs in its scratch folder with both caches named,
                # so it writes nothing in the repository or the folder the
                # check runs from.
                command = [
                    zig,
                    "build-exe",
                    *BUILD_OPTIONS,
                    str(SOURCE),
                    f"-femit-bin={built}",
                    "--global-cache-dir",
                    str(cache),
                    "--cache-dir",
                    str(Path(scratch) / "cache"),
                ]
                result = zig_run(command, BUILD_SECONDS, cwd=scratch)
                if result.returncode != 0:
                    raise FactsError(failed(f"zig build-exe {SOURCE.name}", result.returncode, result.stderr))
                os.replace(built, binary)
        except OSError as error:
            raise FactsError(f"cannot build {SOURCE.name} into {binary.parent}: {error.strerror or error}") from None
    _tool = binary
    return binary


def read(root: Path, paths: Iterable[str], code: bool = False, calls: bool = False, strings: bool = False, names: bool = False) -> dict[str, Facts]:
    """The facts of each file of `paths`, relative to `root` or absolute,
    read in one run of the tool; with `code`, each file's code view too, with
    `calls`, its calls, with `strings`, its strings view, and with `names`,
    its names, functions, and bindings."""
    wanted = list(dict.fromkeys(paths))
    if not wanted:
        return {}
    program = tool()
    with tempfile.TemporaryDirectory() as scratch:
        listing = Path(scratch) / "paths"
        output = Path(scratch) / "facts"
        listing.write_bytes(b"".join(os.fsencode(name) + b"\0" for name in wanted))
        command = (
            [str(program), str(root), str(listing), str(output)]
            + (["--code"] if code else [])
            + (["--calls"] if calls else [])
            + (["--strings"] if strings else [])
            + (["--names"] if names else [])
        )
        try:
            result = child_process.run(command, timeout_s=READ_SECONDS)
        except subprocess.TimeoutExpired:
            raise FactsError(f"{SOURCE.name} did not finish in {READ_SECONDS} s") from None
        except OSError as error:
            # A tool in the cache that cannot start, such as one without its
            # exec bit or built for another system, fails the check with the
            # reason, not a traceback.
            raise FactsError(f"cannot run {SOURCE.name} from {program}: {error.strerror or error}") from None
        if result.returncode != 0:
            raise FactsError(failed(SOURCE.name, result.returncode, result.stderr))
        lines = output.read_bytes().splitlines()
    found = {}
    # A file's names repeat, so each is decoded once.
    seen: dict[str, str] = {}

    def decoded(hex_bytes: str) -> str:
        name = seen.get(hex_bytes)
        if name is None:
            name = seen[hex_bytes] = text(hex_bytes)
        return name

    for line in lines:
        entry = json.loads(line)
        path = text(entry["path"])
        if entry["error"] is not None:
            found[path] = Facts(path, text(entry["error"]))
            continue
        found[path] = Facts(
            path,
            None,
            imports=tuple((number, text(target)) for number, target in entry["imports"]),
            tests=tuple((first, last, None if name is None else text(name)) for first, last, name in entry["tests"]),
            tests_start=entry["tests_start"],
            test_bytes=tuple(map(tuple, entry["test_bytes"])),
            globals=tuple(map(tuple, entry["globals"])),
            eql=tuple(
                EqlCall(number, bool(in_test), tuple((value[0], *(text(part) for part in value[1:])) for value in values))
                for number, in_test, values in entry["eql"]
            ),
            decls=tuple((first, last, bool(is_test), bool(public), None if name is None else text(name)) for first, last, is_test, public, name in entry["decls"]),
            const_strings=tuple((number, bool(public), text(name), text(value)) for number, public, name, value in entry["const_strings"]),
            uses=tuple((number, text(name)) for number, name in entry["uses"]),
            starts=tuple(
                StartCall(number, bool(in_test), None if function is None else text(function), bool(testing), tuple(text(part) for part in parts))
                for number, in_test, function, testing, parts in entry["starts"]
            ),
            fields=tuple((number, bool(in_test), tuple(text(name) for name in given)) for number, in_test, given in entry["fields"]),
            switches=tuple((number, bool(in_test), tuple(text(name) for name in given)) for number, in_test, given in entry["switches"]),
            calls=tuple(
                Call(number, text(function), text(callee), tuple(text(arg) for arg in args), start)
                for number, function, callee, args, start in entry["calls"]
            )
            if "calls" in entry
            else None,
            functions=tuple((first, last, text(name)) for first, last, name in entry["functions"]) if "functions" in entry else None,
            names=tuple(NameAt(start, decoded(name), tuple(map(decoded, objects)) if objects else ()) for start, name, objects in entry["names"]) if "names" in entry else None,
            fn_spans=tuple(FnSpan(start, end, line, text(name), bool(in_test)) for start, end, line, name, in_test in entry["fn_spans"]) if "fn_spans" in entry else None,
            bindings=tuple(Binding(text(name), start, end, text(kind), bool(wrapped), bool(in_test)) for name, start, end, kind, wrapped, in_test in entry["bindings"]) if "bindings" in entry else None,
            code=text(entry["code"]) if "code" in entry else None,
            strings=text(entry["strings"]) if "strings" in entry else None,
        )
    if set(found) != set(wanted):
        raise FactsError(f"{SOURCE.name} reported {len(found)} of {len(wanted)} files")
    return found


def read_text(source: str | bytes, code: bool = False, calls: bool = False, strings: bool = False, names: bool = False) -> Facts:
    """The facts of Zig source given as text or bytes, as one file."""
    data = source if isinstance(source, bytes) else source.encode("utf-8", "surrogateescape")
    with tempfile.TemporaryDirectory() as scratch:
        (Path(scratch) / "source.zig").write_bytes(data)
        return read(Path(scratch), ["source.zig"], code, calls, strings, names)["source.zig"]
