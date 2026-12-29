"""Reject forbidden symbols and binary markers in fx build artifacts.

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

CATEGORY_DEFINED = "defined_symbol"
CATEGORY_ANY = "any_symbol"
CATEGORY_BINARY_MARKER = "binary_marker"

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

_BSD_UNDEF_RE = re.compile(r"^\s+([A-Za-z?])\s+(.*\S)\s*$")
_BSD_ADDR_RE = re.compile(r"^([0-9a-fA-F]+)\s+([A-Za-z?])\s+(.*\S)\s*$")
_POSIX_RE = re.compile(
    r"^(\S.*\S|\S)\s+([A-Za-z?])(?:\s+[0-9a-fA-F]+(?:\s+[0-9a-fA-F]+)?)?\s*$"
)
_HEX_PAIR_RE = re.compile(r"^[0-9a-fA-F]+(?:\s+[0-9a-fA-F]+)?$")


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


def run_nm(nm_tool: str, path: Path) -> str:
    """Run `nm_tool` in default BSD format on `path` and return its stdout."""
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
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        suffix = f": {detail}" if detail else ""
        raise UsageError(f"{nm_tool} failed on {path} (exit {result.returncode}){suffix}")
    return result.stdout or ""


def check_symbols(
    entries: Iterable[SymbolEntry],
    source: str,
    *,
    defined_substrings: Sequence[str] = FORBIDDEN_DEFINED_SUBSTRINGS,
    any_symbols: Iterable[str] = FORBIDDEN_ANY_SYMBOLS,
    allow: Iterable[str] = (),
) -> list[Violation]:
    """Return sorted violations for parsed `nm` symbol entries."""
    allowed = frozenset(allow)
    active_substrings = tuple(pattern for pattern in defined_substrings if pattern not in allowed)
    active_any = frozenset(pattern for pattern in any_symbols if pattern not in allowed)
    found: set[Violation] = set()
    for entry in entries:
        if entry.symbol_type in DEFINED_SYMBOL_TYPES:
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
        "--allow",
        action="append",
        default=[],
        metavar="PATTERN",
        help="suppress a specific forbidden pattern (repeatable)",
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
    if not args.object and not args.binary:
        raise UsageError("at least one --object or --binary path is required")

    objects = [_require_file(path) for path in args.object]
    binaries = [_require_file(path) for path in args.binary]
    needs_nm = bool(objects) or (bool(binaries) and args.check_binary_symbols)
    nm_tool = find_nm_tool() if needs_nm else None

    found: set[Violation] = set()
    for obj_path in objects:
        assert nm_tool is not None
        entries = parse_nm_output(run_nm(nm_tool, obj_path))
        found.update(check_symbols(entries, str(obj_path), allow=args.allow))

    for bin_path in binaries:
        try:
            data = bin_path.read_bytes()
        except OSError as error:
            raise UsageError(f"failed to read {bin_path}: {error}") from None
        found.update(check_binary_markers(data, str(bin_path), allow=args.allow))
        if args.check_binary_symbols:
            assert nm_tool is not None
            entries = parse_nm_output(run_nm(nm_tool, bin_path))
            found.update(check_symbols(entries, str(bin_path), allow=args.allow))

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
