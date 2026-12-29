"""Reject forbidden symbols, link-map entries, and binary regressions in fx artifacts.

    python3 -m scripts.check_forbidden_symbols --object fx_zcu.o --binary fx
"""

from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Iterable, Sequence
import dataclasses
import json
import os
from pathlib import Path
import re
import shutil
import subprocess

from scripts import child_process
from scripts.zig_imports import display, show_error


PROGRAM = "check_forbidden_symbols"
HOMEBREW_LLVM_NM = Path("/opt/homebrew/opt/llvm@22/bin/llvm-nm")
NM_TIMEOUT_SECONDS = 30.0

DEFINED_SYMBOL_TYPES = frozenset("TtSsDdBbRr")
LOCAL_DEFINED_SYMBOL_TYPES = frozenset("tsdbr")
# Linker-synthesized local symbols that Zig's Mach-O linker still emits under
# `-fstrip` even after every Zig function/data symbol has been stripped.
_LINKER_SYNTHETIC_LOCAL_NAMES = frozenset({"dyld_private", "__dyld_private"})
# Synthetic compiler/linker/PGSO local symbol prefixes that do not expose Zig
# user/stdlib function bodies (e.g. an ELF `.o` built without `name-functions`
# hides all `private`-linkage Zig functions as `.L*` labels while still emitting
# thousands of `OUTLINED_FUNCTION_*`, `_pgso.*`, and `.LCPI*` symbols).
_SYNTHETIC_LOCAL_PREFIXES: tuple[str, ...] = (
    "OUTLINED_FUNCTION_",
    "_OUTLINED_FUNCTION_",
    "_pgso.",
    "pgso.",
    "LCPI",
    "__anon_",
    "L__anon_",
    "Ltmp",
    "LBB",
    "L.str",
    "LJTI",
    "dyld_private",
    "__dyld_private",
)
_ELF_SYNTHETIC_HINT_PREFIXES: tuple[str, ...] = (
    "OUTLINED_FUNCTION_",
    "_OUTLINED_FUNCTION_",
    "pgso.",
    "_pgso.",
    "LCPI",
)
# Zig 0.17.1 `lib/c/malloc.zig` backs static musl `malloc` with
# `std.heap.SmpAllocator.vtable` when `!builtin.single_threaded`. `src/` stays
# zero-tolerance via `check_binary_size_hygiene.py`, and macOS/glibc targets
# keep this substring strictly forbidden.
MUSL_MALLOC_SMP_PATTERN = "heap.SmpAllocator."

CATEGORY_DEFINED = "defined_symbol"
CATEGORY_ANY = "any_symbol"
CATEGORY_BINARY_MARKER = "binary_marker"
CATEGORY_EMPTY_SYMTAB = "empty_symtab"
CATEGORY_LINK_MAP = "link_map"
CATEGORY_SAFETY_PANIC = "safety_panic"

# Substrings checked against defined object symbols (T/t/S/s/D/d/B/b/R/r).
# Active stable contracts (FX_TEST_*, libfx_hooks, libfx_steering,
# hooks_host/{trust,exit_signals}) and Base64Encoder / core.shared.base64_decode
# / json_decode.innerParseFromValue are intentionally excluded.
# `json.static.innerParse` is omitted because 3 tiny (172 B) Value/Text/bool
# forwarding wrappers only remain out-of-line under -Oz, while `Decimal(f128)`
# and the 15 f128 symbols below already guard `RequestEstimate.jsonParse`.
FORBIDDEN_DEFINED_SUBSTRINGS: tuple[str, ...] = (
    "Sha1.",
    "Sha224",
    "crypto.aegis.",
    "tls.Client.logSecrets",
    "math.big.",
    "heap.SmpAllocator.",
    "__zig_tag_name_Target.Os.Tag",
    "__zig_tag_name_c.darwin.E",
    "__zig_is_named_enum_value_c.darwin.E",
    "__zig_tag_name_os.linux.E",
    "__zig_is_named_enum_value_os.linux.E",
    "core.monitor.capture.",
    "core.monitor.menu.Row.deinit",
    "core.regex.regex.",
    "core.session.libfx_journal.",
    "runtime.journal.",
    "base64.standard",
    "parse_float.decimal.Decimal(f128)",
)

# Exact f128 compiler_rt helper names checked across all symbol types (including
# undefined `U`), matching both ELF names and Mach-O names with one optional
# leading `_` or `l_` prefix.
FORBIDDEN_ANY_SYMBOLS: tuple[str, ...] = (
    "__addtf3",
    "__cmptf2",
    "__divtf3",
    "__eqtf2",
    "__fixtfti",
    "__floatuntitf",
    "__getf2",
    "__gttf2",
    "__letf2",
    "__lttf2",
    "__multf3",
    "__netf2",
    "__subtf3",
    "logl",
    "roundf128",
)

# Raw ASCII literals checked directly in linked (including stripped) binaries.
FORBIDDEN_BINARY_MARKERS: tuple[bytes, ...] = (
    b"CLIENT_HANDSHAKE_TRAFFIC_SECRET",
    b"SERVER_HANDSHAKE_TRAFFIC_SECRET",
    b"InjectedCrash",
    b"InjectedFailure",
    b"InjectedCancellationPersistenceFailure",
)

# Substrings checked against referenced `# Object files:` entries in Apple
# `ld -map` files (guards `-lSystem` remaining before `libcompiler_rt.a` on
# macOS without rejecting the SDK's `libcompiler_rt.tbd`).
FORBIDDEN_LINK_MAP_SUBSTRINGS: tuple[str, ...] = (
    "libcompiler_rt.a",
)

# Exact 27 safety-panic literals from Zig 0.17.1 `lib/std/debug/simple_panic.zig`.
SIMPLE_PANIC_MESSAGES: tuple[bytes, ...] = (
    b"sentinel mismatch",
    b"attempt to unwrap error",
    b"index out of bounds",
    b"start index is larger than end index",
    b"access of inactive union field",
    b"slice length does not divide exactly into destination elements",
    b"reached unreachable code",
    b"attempt to use null value",
    b"cast causes pointer to be null",
    b"incorrect alignment",
    b"invalid error code",
    b"unexpected error code",
    b"integer does not fit in destination type",
    b"integer overflow",
    b"left shift overflowed bits",
    b"right shift overflowed bits",
    b"division by zero",
    b"exact division produced remainder",
    b"integer part of floating point value out of bounds",
    b"switch on corrupt value",
    b"shift amount is greater than the type size",
    b"invalid enum value",
    b"for loop over objects with non-equal lengths",
    b"source and destination have non-equal lengths",
    b"@memcpy arguments alias",
    b"'noreturn' function returned",
    b"attempt to load uninstantiable type",
)

_BSD_UNDEF_RE = re.compile(r"^\s+([A-Za-z?])\s+(.*\S)\s*$")
_BSD_ADDR_RE = re.compile(r"^([0-9a-fA-F]+)\s+([A-Za-z?])\s+(.*\S)\s*$")
_POSIX_RE = re.compile(
    r"^(\S.*\S|\S)\s+([A-Za-z?])(?:\s+[0-9a-fA-F]+(?:\s+[0-9a-fA-F]+)?)?\s*$"
)
_HEX_PAIR_RE = re.compile(r"^[0-9a-fA-F]+(?:\s+[0-9a-fA-F]+)?$")
_LINK_MAP_OBJECT_RE = re.compile(r"^\[\s*\d+\]\s+(.*\S)\s*$")


class UsageError(Exception):
    """Invalid CLI invocation, missing/unreadable artifact, or nm failure."""


@dataclasses.dataclass(frozen=True)
class SymbolEntry:
    symbol_type: str
    name: str


@dataclasses.dataclass(frozen=True, order=True)
class Violation:
    category: str
    pattern: str
    match: str
    source: str
    symbol_type: str | None = None

    def to_dict(self) -> dict[str, str | None]:
        return {
            "category": self.category,
            "pattern": self.pattern,
            "match": self.match,
            "source": self.source,
            "symbol_type": self.symbol_type,
        }


def strip_symbol_prefix(name: str) -> str:
    """Remove at most one leading Mach-O `l_` or `_` prefix from `name`."""
    if name.startswith("l_"):
        return name[2:]
    if name.startswith("_"):
        return name[1:]
    return name


def parse_nm_output(text: str) -> list[SymbolEntry]:
    """Parse default (BSD) and POSIX (`-P`) `llvm-nm` / `nm` output.

    Preserves spaces inside Zig generic symbol names and skips blank lines and
    object headers (e.g. `foo.o:`).
    """
    entries: list[SymbolEntry] = []
    for raw_line in text.splitlines():
        line = raw_line.rstrip("\r\n")
        if not line.strip():
            continue
        if match := _BSD_UNDEF_RE.match(line):
            entries.append(SymbolEntry(match.group(1), match.group(2)))
            continue
        if match := _BSD_ADDR_RE.match(line):
            addr, sym_type, rest = match.group(1), match.group(2), match.group(3)
            # Disambiguate short hex-only POSIX symbol names (`dead T 10 20`)
            # from 32/64-bit BSD addresses (`00000000 T a`).
            if not (len(addr) < 8 and _HEX_PAIR_RE.fullmatch(rest)):
                entries.append(SymbolEntry(sym_type, rest))
                continue
        if match := _POSIX_RE.match(line):
            entries.append(SymbolEntry(match.group(2), match.group(1)))
    return entries


def find_nm_tool() -> str:
    """Return `llvm-nm` (checking Homebrew LLVM 22 first, then PATH) or `nm`."""
    if HOMEBREW_LLVM_NM.is_file() and os.access(HOMEBREW_LLVM_NM, os.X_OK):
        return str(HOMEBREW_LLVM_NM)
    for candidate in ("llvm-nm", "nm"):
        resolved = shutil.which(candidate)
        if resolved:
            return resolved
    raise UsageError("neither llvm-nm nor nm was found")


def _require_file(path: Path) -> Path:
    if not path.exists():
        raise UsageError(f"file not found: {path}")
    if not path.is_file():
        raise UsageError(f"not a regular file: {path}")
    return path


def _is_no_symbols_detail(detail: str) -> bool:
    """Return True if every non-blank line reports an empty symbol table."""
    lines = [line.strip().rstrip(".").lower() for line in detail.splitlines() if line.strip()]
    if not lines:
        return False
    return all(
        line in ("no symbols", "no name list")
        or line.endswith((": no symbols", ": no name list"))
        for line in lines
    )


def run_nm(nm_tool: str, path: Path) -> str:
    """Run `nm_tool` in default BSD format on `path` and return its stdout.

    A non-zero exit that solely reports `"no symbols"` / `"no name list"` (with
    no defined symbols emitted) returns stdout so callers can enforce
    `--require-symbols` as an exit-1 violation rather than an exit-2 tool error.
    """
    # Default BSD format places the variable-length symbol name last, which
    # avoids ambiguity when Zig generic symbols contain spaces. Pass a resolved
    # absolute path instead of `--` because llvm-nm rejects `--` as an option.
    try:
        resolved = path.resolve(strict=True)
    except OSError as error:
        raise UsageError(f"failed to resolve {path}: {error}") from None
    try:
        result = child_process.run(
            [nm_tool, str(resolved)],
            timeout_s=NM_TIMEOUT_SECONDS,
            text=True,
            errors="replace",
        )
    except subprocess.TimeoutExpired:
        raise UsageError(f"{nm_tool} timed out after {NM_TIMEOUT_SECONDS:g} s on {path}") from None
    except OSError as error:
        raise UsageError(f"failed to run {nm_tool}: {error}") from None
    stdout = result.stdout or ""
    if result.returncode != 0:
        detail = (result.stderr or stdout).strip()
        if _is_no_symbols_detail(detail) and not any(
            entry.symbol_type in DEFINED_SYMBOL_TYPES for entry in parse_nm_output(stdout)
        ):
            return stdout
        suffix = f": {detail}" if detail else ""
        raise UsageError(f"{nm_tool} failed on {path} (exit {result.returncode}){suffix}")
    return stdout


def _local_name_variants(name: str) -> tuple[str, ...]:
    """Return `name` and prefix-trimmed variants for synthetic-local matching."""
    variants = [name]
    if name.startswith(".L"):
        variants.append(name[1:])
        variants.append(name[2:])
    elif name.startswith("."):
        variants.append(name[1:])
    stripped = strip_symbol_prefix(name)
    if stripped != name:
        variants.append(stripped)
        if stripped.startswith(".L"):
            variants.append(stripped[1:])
            variants.append(stripped[2:])
    return tuple(variants)


def _is_synthetic_local_name(name: str) -> bool:
    """Return True if `name` is a linker/compiler/PGSO synthetic local label."""
    if name in _LINKER_SYNTHETIC_LOCAL_NAMES or name.endswith("__thunk"):
        return True
    return any(
        variant.startswith(_SYNTHETIC_LOCAL_PREFIXES)
        for variant in _local_name_variants(name)
    )


def _has_elf_synthetic_hint(name: str) -> bool:
    """Return True for synthetic symbols typical of unnamed ELF `private` objects."""
    return any(
        variant.startswith(_ELF_SYNTHETIC_HINT_PREFIXES)
        for variant in _local_name_variants(name)
    )


def _is_inspectable_local_symbol(entry: SymbolEntry) -> bool:
    """Return True for a non-synthetic local defined symbol (`t`/`s`/`d`/`b`/`r`).

    On macOS, `strip -S -x` retains global `T` symbols (`__mh_execute_header`,
    `_main`, runtime hooks), plain `strip` retains `T __mh_execute_header`, and
    Zig's `-fstrip` retains linker-generated `*__thunk` / `dyld_private` local
    entries; on ELF, `strip -x` retains global symbols and objects emitted
    without `ir_size.py name-functions` retain only synthetic local symbols
    (`OUTLINED_FUNCTION_*`, `_pgso.*`, `pgso.*`, `.LCPI*`, `.Ltmp*`, `.LBB*`,
    `.L.str*`, `.LJTI*`, `.L__anon_*`, `__anon_*`). None of those expose
    internal Zig functions checked by `FORBIDDEN_DEFINED_SUBSTRINGS`.
    """
    return (
        entry.symbol_type in LOCAL_DEFINED_SYMBOL_TYPES
        and not _is_synthetic_local_name(entry.name)
    )


def check_symbols(
    entries: Iterable[SymbolEntry],
    source: str,
    *,
    defined_substrings: Sequence[str] = FORBIDDEN_DEFINED_SUBSTRINGS,
    any_symbols: Iterable[str] = FORBIDDEN_ANY_SYMBOLS,
    allow: Iterable[str] = (),
    allow_musl_malloc_smp: bool = False,
    require_symbols: bool = True,
) -> list[Violation]:
    """Return sorted violations for parsed `nm` symbol entries.

    When `allow_musl_malloc_smp` is True, `heap.SmpAllocator.` is omitted from
    `defined_substrings` because Zig 0.17.1 `lib/c/malloc.zig` backs static musl
    `malloc` with `std.heap.SmpAllocator.vtable` when `!builtin.single_threaded`.
    `src/` remains zero-tolerance via `check_binary_size_hygiene.py`, and macOS
    / glibc builds must leave this flag False.
    """
    allowed = frozenset(allow)
    if allow_musl_malloc_smp:
        allowed = allowed | {MUSL_MALLOC_SMP_PATTERN}
    active_substrings = tuple(pattern for pattern in defined_substrings if pattern not in allowed)
    active_any = frozenset(pattern for pattern in any_symbols if pattern not in allowed)
    found: set[Violation] = set()
    defined_count = 0
    inspectable_local_count = 0
    inspectable_local_text_count = 0
    synthetic_local_count = 0
    saw_elf_synthetic = False
    for entry in entries:
        if entry.symbol_type in DEFINED_SYMBOL_TYPES:
            defined_count += 1
            if entry.symbol_type in LOCAL_DEFINED_SYMBOL_TYPES:
                if _is_inspectable_local_symbol(entry):
                    inspectable_local_count += 1
                    if entry.symbol_type == "t":
                        inspectable_local_text_count += 1
                else:
                    synthetic_local_count += 1
                    if _has_elf_synthetic_hint(entry.name):
                        saw_elf_synthetic = True
            for pattern in active_substrings:
                if pattern in entry.name:
                    found.add(
                        Violation(
                            category=CATEGORY_DEFINED,
                            pattern=pattern,
                            match=entry.name,
                            source=source,
                            symbol_type=entry.symbol_type,
                        )
                    )
        # Check both the exact ELF name and the name after stripping one
        # optional Mach-O `l_` / `_` prefix (so ELF `__divtf3` is not turned
        # into `_divtf3` and missed).
        stripped = strip_symbol_prefix(entry.name)
        matched_any = (
            entry.name
            if entry.name in active_any
            else (stripped if stripped in active_any else None)
        )
        if matched_any is not None:
            found.add(
                Violation(
                    category=CATEGORY_ANY,
                    pattern=matched_any,
                    match=entry.name,
                    source=source,
                    symbol_type=entry.symbol_type,
                )
            )
    if require_symbols:
        if defined_count == 0:
            found.add(
                Violation(
                    category=CATEGORY_EMPTY_SYMTAB,
                    pattern="require_symbols",
                    match=(
                        "0 defined symbols; stripped binary cannot verify forbidden "
                        "symbols (pass -Dstrip=false or --object)"
                    ),
                    source=source,
                )
            )
        elif inspectable_local_text_count == 0 and saw_elf_synthetic:
            found.add(
                Violation(
                    category=CATEGORY_EMPTY_SYMTAB,
                    pattern="require_symbols",
                    match=(
                        f"0 inspectable local text symbols ({defined_count} defined, "
                        f"{synthetic_local_count} synthetic local); ELF private linkage "
                        "hides Zig functions from nm (run ir_size.py name-functions "
                        "before llc or pass -Dstrip=false)"
                    ),
                    source=source,
                )
            )
        elif inspectable_local_count == 0:
            found.add(
                Violation(
                    category=CATEGORY_EMPTY_SYMTAB,
                    pattern="require_symbols",
                    match=(
                        f"0 local defined symbols ({defined_count} global/linker-only); "
                        "stripped binary cannot verify forbidden symbols "
                        "(pass -Dstrip=false or --object)"
                    ),
                    source=source,
                )
            )
        elif inspectable_local_text_count == 0:
            found.add(
                Violation(
                    category=CATEGORY_EMPTY_SYMTAB,
                    pattern="require_symbols",
                    match=(
                        f"0 inspectable local text symbols ({defined_count} defined, "
                        f"{inspectable_local_count} local non-text); incomplete symbol "
                        "table cannot verify forbidden functions "
                        "(pass -Dstrip=false or --object)"
                    ),
                    source=source,
                )
            )
    return sorted(found)


def check_binary_markers(
    data: bytes,
    source: str,
    *,
    markers: Sequence[bytes] = FORBIDDEN_BINARY_MARKERS,
    allow: Iterable[str] = (),
) -> list[Violation]:
    """Return sorted violations for forbidden ASCII markers in raw `data`."""
    allowed = frozenset(allow)
    found: set[Violation] = set()
    for marker in markers:
        pattern = marker.decode("ascii")
        if pattern in allowed:
            continue
        if marker in data:
            found.add(
                Violation(
                    category=CATEGORY_BINARY_MARKER,
                    pattern=pattern,
                    match=pattern,
                    source=source,
                )
            )
    return sorted(found)


def parse_link_map_objects(text: str) -> list[str]:
    """Return referenced object/archive entries from an Apple `ld -map` file."""
    in_objects = False
    saw_objects = False
    objects: list[str] = []
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if line == "# Object files:":
            in_objects = True
            saw_objects = True
            continue
        if in_objects:
            if line.startswith("#"):
                break
            if match := _LINK_MAP_OBJECT_RE.match(line):
                objects.append(match.group(1))
    if not saw_objects:
        raise UsageError("missing '# Object files:' section in Apple ld -map input")
    return objects


def check_link_map(
    entries: Iterable[str],
    source: str,
    *,
    forbidden_substrings: Sequence[str] = FORBIDDEN_LINK_MAP_SUBSTRINGS,
    allow: Iterable[str] = (),
) -> list[Violation]:
    """Return sorted violations for forbidden entries in Apple `ld -map` objects."""
    allowed = frozenset(allow)
    active = tuple(pattern for pattern in forbidden_substrings if pattern not in allowed)
    found: set[Violation] = set()
    for entry in entries:
        for pattern in active:
            if pattern in entry:
                found.add(
                    Violation(
                        category=CATEGORY_LINK_MAP,
                        pattern=pattern,
                        match=entry,
                        source=source,
                    )
                )
    return sorted(found)


def check_simple_panic(
    data: bytes,
    source: str,
    minimum: int,
    *,
    messages: Sequence[bytes] = SIMPLE_PANIC_MESSAGES,
) -> list[Violation]:
    """Return a violation if fewer than `minimum` `simple_panic` literals appear in `data`."""
    present = sum(1 for message in messages if message in data)
    if present < minimum:
        return [
            Violation(
                category=CATEGORY_SAFETY_PANIC,
                pattern=f"min_simple_panic>={minimum}",
                match=f"{present}/{len(messages)} simple_panic strings present (minimum {minimum})",
                source=source,
            )
        ]
    return []


def format_table(violations: Sequence[Violation]) -> str:
    """Format sorted violations as a terminal-safe plain-text table."""
    rows = [
        (
            display(v.category),
            display(v.pattern),
            display(v.symbol_type if v.symbol_type is not None else "-"),
            display(v.match),
            display(v.source),
        )
        for v in violations
    ]
    headers = ("CATEGORY", "PATTERN", "TYPE", "MATCH", "SOURCE")
    widths = [
        max(len(headers[i]), *(len(row[i]) for row in rows))
        for i in range(len(headers))
    ]
    def render(cols: Sequence[str]) -> str:
        return "  ".join(cols[i].ljust(widths[i]) for i in range(len(cols))).rstrip()

    lines = [render(headers), render(["-" * w for w in widths])]
    lines.extend(render(row) for row in rows)
    noun = "violation" if len(violations) == 1 else "violations"
    lines.append(f"found {len(violations)} forbidden symbol {noun}")
    return "\n".join(lines)


def build_json_payload(violations: Sequence[Violation]) -> dict[str, object]:
    counts = Counter(v.category for v in violations)
    return {
        "ok": len(violations) == 0,
        "count": len(violations),
        "counts_by_category": dict(sorted(counts.items())),
        "violations": [v.to_dict() for v in violations],
    }


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog=PROGRAM,
        description=__doc__.splitlines()[0],
    )
    parser.add_argument(
        "--object",
        action="append",
        type=Path,
        default=[],
        metavar="PATH",
        help="object file to inspect via llvm-nm/nm (repeatable)",
    )
    parser.add_argument(
        "--binary",
        action="append",
        type=Path,
        default=[],
        metavar="PATH",
        help="linked binary to scan for forbidden raw byte markers (repeatable)",
    )
    parser.add_argument(
        "--check-binary-symbols",
        action="store_true",
        help="also run llvm-nm/nm symbol checks on --binary inputs",
    )
    parser.add_argument(
        "--require-symbols",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="fail if symbol inspection finds no unstripped local defined symbols (default: enabled)",
    )
    parser.add_argument(
        "--link-map",
        action="append",
        type=Path,
        default=[],
        metavar="PATH",
        help="Apple ld -map file to reject libcompiler_rt.a object/archive entries (repeatable)",
    )
    parser.add_argument(
        "--min-simple-panic",
        type=int,
        default=None,
        metavar="COUNT",
        help="require at least COUNT of Zig's 27 simple_panic literals in each --binary",
    )
    parser.add_argument(
        "--allow",
        action="append",
        default=[],
        metavar="PATTERN",
        help="suppress a specific forbidden pattern (repeatable)",
    )
    parser.add_argument(
        "--allow-musl-malloc-smp",
        action=argparse.BooleanOptionalAction,
        default=False,
        help=(
            "allow heap.SmpAllocator. for static musl Linux targets (Zig 0.17.1 "
            "lib/c/malloc.zig backs static musl malloc with SmpAllocator.vtable when "
            "!builtin.single_threaded; src/ remains zero-tolerance and macOS/glibc "
            "keep it strictly forbidden)"
        ),
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="emit structured JSON output",
    )
    return parser


def _run(argv: Sequence[str] | None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    if not args.object and not args.binary and not args.link_map:
        raise UsageError("at least one --object, --binary, or --link-map path is required")
    if args.min_simple_panic is not None and not (
        0 <= args.min_simple_panic <= len(SIMPLE_PANIC_MESSAGES)
    ):
        raise UsageError(
            f"--min-simple-panic must be between 0 and {len(SIMPLE_PANIC_MESSAGES)}"
        )

    objects = [_require_file(path) for path in args.object]
    binaries = [_require_file(path) for path in args.binary]
    link_maps = [_require_file(path) for path in args.link_map]
    needs_nm = bool(objects) or (bool(binaries) and args.check_binary_symbols)
    nm_tool = find_nm_tool() if needs_nm else None

    found: set[Violation] = set()
    for obj_path in objects:
        if nm_tool is None:
            raise UsageError("neither llvm-nm nor nm was found")
        entries = parse_nm_output(run_nm(nm_tool, obj_path))
        found.update(
            check_symbols(
                entries,
                str(obj_path),
                allow=args.allow,
                allow_musl_malloc_smp=args.allow_musl_malloc_smp,
                require_symbols=args.require_symbols,
            )
        )

    for bin_path in binaries:
        try:
            data = bin_path.read_bytes()
        except OSError as error:
            raise UsageError(f"failed to read {bin_path}: {error}") from None
        found.update(check_binary_markers(data, str(bin_path), allow=args.allow))
        if args.min_simple_panic is not None:
            found.update(check_simple_panic(data, str(bin_path), args.min_simple_panic))
        if args.check_binary_symbols:
            if nm_tool is None:
                raise UsageError("neither llvm-nm nor nm was found")
            entries = parse_nm_output(run_nm(nm_tool, bin_path))
            found.update(
                check_symbols(
                    entries,
                    str(bin_path),
                    allow=args.allow,
                    allow_musl_malloc_smp=args.allow_musl_malloc_smp,
                    require_symbols=args.require_symbols,
                )
            )

    for map_path in link_maps:
        try:
            map_text = map_path.read_bytes().decode("utf-8", errors="replace")
        except OSError as error:
            raise UsageError(f"failed to read {map_path}: {error}") from None
        try:
            map_objects = parse_link_map_objects(map_text)
        except UsageError as error:
            raise UsageError(f"{map_path}: {error}") from None
        found.update(check_link_map(map_objects, str(map_path), allow=args.allow))

    violations = sorted(found)
    if args.as_json:
        print(json.dumps(build_json_payload(violations), indent=2))
    elif violations:
        print(format_table(violations))
    else:
        print("forbidden symbol check passed")
    return 1 if violations else 0


def main(argv: Sequence[str] | None = None) -> int:
    try:
        return _run(argv)
    except UsageError as error:
        show_error(PROGRAM, error)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
