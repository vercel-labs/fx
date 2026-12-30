"""Guard binary-size hygiene invariants across production Zig code in src/.

Each Zig file under src/ is parsed by Zig's own parser (scripts/zig_facts.py)
with `code=True, strings=True` so comments and strings are blanked byte for
byte (omitting `calls=True` avoids its extra IPC/JSON decoding cost and
256-byte argument truncation; call spans are parsed directly from the
byte-aligned AST-blanked views). Test blocks and transitively test-only private
top-level declarations are skipped via `parts_in_test_code` from
scripts/check_test_sleeps.py. Parse errors always fail via `FactsError`.

Zero-tolerance rules (must be 0 in production src/; no baseline, no ignore):
  - std_math_big: `std.math.big` in production code.
  - std_smp_allocator: `SmpAllocator` or `smp_allocator` in production code.
  - fmt_b64_spec: `{b64` (for example `{b64}` or `{b64e}`, excluding `{{b64`)
    in production string literals.
  - mem_utils_deinit_arena_by_value: `deinit_arena(` (exact word boundary, not
    `deinit_arena_ref` or `deinit_arena_ptr`) in production code.
  - release_mode_unsafe: `ReleaseSmall`, `ReleaseFast`, `release_small`, or
    `release_fast` in production code under src/.
  - pinned_noinline: all 11 pinned `noinline fn` declarations must still exist
    in production code in their exact files.

Strict shrinking-ratchet rules (no inline ignore comments; stored in
scripts/binary_size_hygiene_baseline.json):
  - debug_trace_error_name: `debug_trace.{logf,eventf}` or
    `trace.{logf,eventf}` (when `debug_trace` is imported) passing
    `@errorName(` in any argument.
  - std_json_inner_parse: `std.json.innerParse(` or `json.innerParse(` in
    production code outside `src/core/shared/json_decode.zig` (does not match
    `innerParseFromValue` or `json_decode.innerParse`).
  - set_runtime_safety_false: `@setRuntimeSafety(false)` in production code.
  - tag_name_errno_or_os: `@tagName(` whose argument references `std.posix.E`,
    `std.c.E`, `std.os.linux.E`, `std.Target.Os.Tag`, `target_os`, `errno`, or
    `os_tag`, excluding comptime `builtin.target.os.tag`.
  - raw_fmt_print: production calls to `.allocPrint(`, `.bufPrint(`, or
    `.print(` (including `std.mem.print`, `std.fmt.allocPrint`,
    `std.fmt.bufPrint`), excluding `fmt_rt.*`, `std.debug.print`,
    `debug_trace.*`, `src/core/shared/fmt_rt.zig`, and `src/protocol/`, whose
    format argument is a plain string literal with 1..24 `{...}` placeholders
    all in `{"s", "d", "x", "X", "c"}` (ignoring `{{` and `}}`).
  - raw_arena_parsed_deinit: production `.deinit()` calls on locals or struct
    fields declared as `ArenaAllocator`, `Parsed(`, `std.json.Parsed(`, or
    `Writer.Allocating` (skipping `src/core/shared/mem_utils.zig` and
    `src/protocol/`).
  - queued_prompt_by_value: production `fn` parameter typed `QueuedPrompt` by
    value (not pointer, optional, slice, array, or return type).

Usage:
  python3 -m scripts.check_binary_size_hygiene
  python3 -m scripts.check_binary_size_hygiene --root DIR --baseline PATH
  python3 -m scripts.check_binary_size_hygiene --write
  python3 -m scripts.check_binary_size_hygiene --init --write
  python3 -m scripts.check_binary_size_hygiene --check-baseline-against OLD.json
  python3 -m scripts.check_binary_size_hygiene --fix
"""

from __future__ import annotations

import bisect
import json
import pathlib
import re
import sys
from collections import defaultdict
from dataclasses import dataclass

from scripts import count_baseline, zig_facts, zig_text
from scripts.check_test_sleeps import parts_in_test_code
from scripts.zig_imports import display, show_error, string_value

PROGRAM = "check_binary_size_hygiene"
REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BASELINE = pathlib.Path("scripts") / "binary_size_hygiene_baseline.json"
BaselineError = count_baseline.BaselineError

ZERO_TOLERANCE_RULES: tuple[str, ...] = (
    "std_math_big",
    "std_smp_allocator",
    "fmt_b64_spec",
    "mem_utils_deinit_arena_by_value",
    "release_mode_unsafe",
    "pinned_noinline",
)

RATCHET_RULES: tuple[str, ...] = (
    "debug_trace_error_name",
    "queued_prompt_by_value",
    "raw_arena_parsed_deinit",
    "raw_fmt_print",
    "set_runtime_safety_false",
    "std_json_inner_parse",
    "tag_name_errno_or_os",
)

ALL_RULES: tuple[str, ...] = ZERO_TOLERANCE_RULES + RATCHET_RULES
RATCHET_RULE_SET = frozenset(RATCHET_RULES)

FIX_HINTS: dict[str, str] = {
    "std_math_big": "use bounded fixed-width / base-10^9 arithmetic (see src/core/mcp/json_number.zig)",
    "std_smp_allocator": "do not reference SmpAllocator/smp_allocator in production src/",
    "fmt_b64_spec": "encode base64 explicitly instead of using {b64}/{b64e} format specifiers",
    "mem_utils_deinit_arena_by_value": "use mem_utils.deinit_arena_ref(&arena)",
    "release_mode_unsafe": "do not select ReleaseSmall/ReleaseFast in production src/",
    "pinned_noinline": "keep the `noinline fn` qualifier on this pinned cold/outline declaration",
    "debug_trace_error_name": "use {t} with the error value directly (or run --fix)",
    "std_json_inner_parse": "use json_decode.innerParse instead of std.json.innerParse",
    "set_runtime_safety_false": "remove @setRuntimeSafety(false) and keep runtime safety checks enabled",
    "tag_name_errno_or_os": "avoid runtime @tagName on errno or OS tag enums; format explicitly or at comptime",
    "raw_fmt_print": "route simple format calls through fmt_rt.{print,allocPrint,bufPrint,appendPrint}",
    "raw_arena_parsed_deinit": "use mem_utils.{deinit_arena_ref,deinitParsed,deinit_writer_allocating}",
    "queued_prompt_by_value": "pass `*const QueuedPrompt` (or `*QueuedPrompt`) instead of by value",
}

FMT_RT_SPECS = frozenset({"s", "d", "x", "X", "c"})
FMT_RT_MAX_PLACEHOLDERS = 24
JSON_DECODE_PATH = "src/core/shared/json_decode.zig"
FMT_RT_PATH = "src/core/shared/fmt_rt.zig"
MEM_UTILS_PATH = "src/core/shared/mem_utils.zig"
PROTOCOL_PREFIX = "src/protocol/"

ASCII_WS = frozenset(b" \t\r\n")
IDENT_BYTES = frozenset(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_")
IDENT_START_BYTES = frozenset(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_")

PINNED_NOINLINE: tuple[tuple[str, str, re.Pattern[bytes]], ...] = (
    (
        "src/core/shared/text_utils.zig",
        "pub noinline fn format (TerminalSafe)",
        re.compile(rb"\bpub noinline fn format\s*\([^)]*\bTerminalSafe\b"),
    ),
    (
        "src/core/agent/runtime/cache_warmer.zig",
        "pub noinline fn deinit",
        re.compile(rb"\bpub noinline fn deinit\s*\("),
    ),
    (
        "src/core/skills/skill_runtime.zig",
        "noinline fn deinit (SkillPromptEntry)",
        re.compile(rb"\bnoinline fn deinit\s*\([^)]*\bSkillPromptEntry\b"),
    ),
    (
        "src/core/auth/credentials.zig",
        "pub noinline fn deinit",
        re.compile(rb"\bpub noinline fn deinit\s*\("),
    ),
    (
        "src/core/shared/io.zig",
        "pub noinline fn close (*VerifiedDir)",
        re.compile(rb"\bpub noinline fn close\s*\([^)]*\*\s*VerifiedDir\b"),
    ),
    (
        "src/core/shared/io.zig",
        "pub noinline fn awakeMilliTimestamp",
        re.compile(rb"\bpub noinline fn awakeMilliTimestamp\s*\("),
    ),
    (
        "src/core/subagent/child_state.zig",
        "pub noinline fn deinit (*Registry)",
        re.compile(rb"\bpub noinline fn deinit\s*\([^)]*\*\s*Registry\b"),
    ),
    (
        "src/core/session_manager/session.zig",
        "pub noinline fn deinit (*Page)",
        re.compile(rb"\bpub noinline fn deinit\s*\([^)]*\*\s*Page\b"),
    ),
    (
        "src/core/shared/types.zig",
        "pub noinline fn freeImageAttachmentSlice",
        re.compile(rb"\bpub noinline fn freeImageAttachmentSlice\s*\("),
    ),
    (
        "src/core/gateway/model_catalog.zig",
        "pub noinline fn freeModelCatalog",
        re.compile(rb"\bpub noinline fn freeModelCatalog\s*\("),
    ),
    (
        "src/core/shared/profile_paths.zig",
        "pub noinline fn fxHomeParent",
        re.compile(rb"\bpub noinline fn fxHomeParent\s*\("),
    ),
)

PINNED_BY_PATH: dict[str, list[tuple[str, re.Pattern[bytes]]]] = defaultdict(list)
for _pinned_path, _pinned_label, _pinned_rx in PINNED_NOINLINE:
    PINNED_BY_PATH[_pinned_path].append((_pinned_label, _pinned_rx))

RE_SMP_ALLOCATOR = re.compile(rb"\b(?:SmpAllocator|smp_allocator)\b")
RE_FMT_B64 = re.compile(rb"(?<!\{)\{b64")
RE_DEINIT_ARENA = re.compile(rb"\bdeinit_arena\s*\(")
RE_SET_RUNTIME_SAFETY_FALSE = re.compile(rb"@setRuntimeSafety\s*\(\s*false\s*\)")
RE_TAG_NAME_ARG = re.compile(
    rb"(?<![A-Za-z0-9_])(?:std\.posix\.E|std\.c\.E|std\.os\.linux\.E|std\.Target\.Os\.Tag)(?![A-Za-z0-9_])"
    rb"|(?:target_os|errno|os_tag)"
)
RE_WS = re.compile(rb"\s+")
RE_NL = re.compile(rb"\n")
RE_DOT_WS = re.compile(rb"\s*\.\s*")
RE_FN_NAMED = re.compile(rb"\bfn\s+(?:[A-Za-z_]\w*|@)\s*\(")
RE_QUEUED_PROMPT_VALUE = re.compile(rb"(?:[A-Za-z_]\w*\.)*QueuedPrompt")
RE_PARAM_QUAL = re.compile(rb"^(?:(?:noalias|comptime)\s+)+")
RE_ERROR_NAME_PREFIX = re.compile(rb"^@errorName\s*\(")

DEBUG_TRACE_TARGETS = ("debug_trace", "debug_trace.zig")
DEBUG_TRACE_METHODS = (b"logf", b"eventf")
RELEASE_MODE_TOKENS = (b"ReleaseSmall", b"ReleaseFast", b"release_small", b"release_fast")
FMT_METHOD_NAMES = (b"allocPrint", b"bufPrint", b"print")
DEINIT_PARSE_INITS = (b"parseFromSlice(", b"parseFromTokenSource(", b"parseFromValue(")
DEINIT_QUICK_TOKENS = (
    b"ArenaAllocator",
    b"Parsed(",
    b"Allocating",
    b"parseFromSlice(",
    b"parseFromTokenSource(",
    b"parseFromValue(",
)


@dataclass(frozen=True)
class Violation:
    rule: str
    path: str
    line: int
    message: str

    def format_line(self) -> str:
        return f"{self.path}:{self.line}: [{self.rule}] {self.message} (fix: {FIX_HINTS[self.rule]})"


class LineIndex:
    """Lazy 1-based line lookup for ASCII-LF byte offsets in a Zig file."""

    __slots__ = ("_data", "_newlines")

    def __init__(self, data: bytes) -> None:
        self._data = data
        self._newlines: list[int] | None = None

    def line_of(self, offset: int) -> int:
        newlines = self._newlines
        if newlines is None:
            newlines = [match.start() for match in RE_NL.finditer(self._data)]
            self._newlines = newlines
        return bisect.bisect_left(newlines, offset) + 1

    def line_bounds(self, line: int) -> tuple[int, int]:
        """Byte bounds `(start, end_exclusive)` of 1-based `line` (excluding LF)."""
        self.line_of(0)
        newlines = self._newlines
        assert newlines is not None
        start = 0 if line <= 1 else newlines[line - 2] + 1
        end = newlines[line - 1] if line <= len(newlines) else len(self._data)
        return start, end


class TestFilter:
    """Fast line membership test for `parts_in_test_code(facts)`."""

    __slots__ = ("ranges", "_firsts")

    def __init__(self, facts: zig_facts.Facts) -> None:
        self.ranges = parts_in_test_code(facts) if facts.tests else []
        self._firsts = [first for first, _ in self.ranges]

    def in_test(self, line: int) -> bool:
        if not self._firsts:
            return False
        at = bisect.bisect_right(self._firsts, line) - 1
        return at >= 0 and line <= self.ranges[at][1]


def iter_literal(data: bytes, needle: bytes) -> list[int]:
    """All starting byte offsets of `needle` in `data`."""
    found: list[int] = []
    step = len(needle)
    pos = data.find(needle)
    while pos != -1:
        found.append(pos)
        pos = data.find(needle, pos + step)
    return found


def is_whole_ident(data: bytes, start: int, end: int) -> bool:
    if start > 0 and data[start - 1] in IDENT_BYTES:
        return False
    if end < len(data) and data[end] in IDENT_BYTES:
        return False
    return True


def skip_ws_fwd(data: bytes, pos: int) -> int:
    n = len(data)
    while pos < n and data[pos] in ASCII_WS:
        pos += 1
    return pos


def skip_ws_back(data: bytes, pos: int) -> int:
    """Index of the last non-whitespace byte at or before `pos`, or -1."""
    while pos >= 0 and data[pos] in ASCII_WS:
        pos -= 1
    return pos


def read_ident_back(data: bytes, end_inclusive: int) -> tuple[int, bytes] | None:
    """Identifier ending at `end_inclusive`, as `(start, name)` or None."""
    if end_inclusive < 0 or data[end_inclusive] not in IDENT_BYTES:
        return None
    start = end_inclusive
    while start > 0 and data[start - 1] in IDENT_BYTES:
        start -= 1
    if data[start] not in IDENT_START_BYTES:
        return None
    return start, data[start : end_inclusive + 1]


def skip_qualifiers_back(data: bytes, before_pos: int) -> int:
    """Walk backwards past any `ident .` qualifier chain immediately before
    `before_pos`. Returns the index of the last byte before the chain."""
    cur = skip_ws_back(data, before_pos)
    while cur >= 0 and data[cur] == ord("."):
        ident_end = skip_ws_back(data, cur - 1)
        ident = read_ident_back(data, ident_end)
        if ident is None:
            break
        cur = skip_ws_back(data, ident[0] - 1)
    return cur


def find_matching_paren(data: bytes, open_pos: int) -> int | None:
    """Offset of `)` matching `(` at `open_pos` in blanked `code` bytes."""
    depth = 0
    n = len(data)
    pos = open_pos
    while pos < n:
        next_open = data.find(b"(", pos)
        next_close = data.find(b")", pos)
        if next_close == -1:
            return None
        if next_open != -1 and next_open < next_close:
            depth += 1
            pos = next_open + 1
        else:
            depth -= 1
            if depth == 0:
                return next_close
            pos = next_close + 1
    return None


def split_top_level(data: bytes, start: int, end: int) -> list[tuple[int, int]]:
    """Byte spans `(a, b)` of top-level comma-separated items in `data[start:end]`.

    A trailing empty item after a trailing comma is omitted.
    """
    items: list[tuple[int, int]] = []
    depth = 0
    item_start = start
    for idx in range(start, end):
        byte = data[idx]
        if byte in (ord("("), ord("["), ord("{")):
            depth += 1
        elif byte in (ord(")"), ord("]"), ord("}")):
            depth -= 1
        elif byte == ord(",") and depth == 0:
            items.append((item_start, idx))
            item_start = idx + 1
    if data[item_start:end].strip():
        items.append((item_start, end))
    return items


def strip_bounds(data: bytes, start: int, end: int) -> tuple[int, int]:
    while start < end and data[start] in ASCII_WS:
        start += 1
    while end > start and data[end - 1] in ASCII_WS:
        end -= 1
    return start, end


def imports_debug_trace(facts: zig_facts.Facts) -> bool:
    for _, target in facts.imports:
        if target in DEBUG_TRACE_TARGETS or target.endswith("/debug_trace.zig"):
            return True
    return False


def blank_test_ranges(code: bytes, lines: LineIndex, tests: TestFilter) -> bytes:
    """Copy of `code` with every test-code line replaced by ASCII spaces."""
    if not tests.ranges:
        return code
    buf = bytearray(code)
    for first, last in tests.ranges:
        start, _ = lines.line_bounds(first)
        _, end = lines.line_bounds(last)
        buf[start:end] = b" " * (end - start)
    return bytes(buf)


def extract_plain_string_literal(code_slice: bytes, strings_slice: bytes) -> str | None:
    """Decoded text when the slice is solely a single Zig string literal
    (single-line or multiline), else None."""
    if code_slice.strip():
        return None
    stripped = strings_slice.strip()
    if len(stripped) >= 2 and stripped[0] == ord('"') and stripped[-1] == ord('"'):
        inner = stripped[1:-1].decode("utf-8", "surrogateescape")
        return string_value(inner)
    if stripped.startswith(b"\\\\"):
        raw_lines = zig_text.lines(stripped.decode("utf-8", "surrogateescape"))
        parts: list[str] = []
        for raw_line in raw_lines:
            cleaned = raw_line.lstrip(" \t")
            if not cleaned:
                continue
            if not cleaned.startswith("\\\\"):
                return None
            parts.append(cleaned[2:].rstrip("\r"))
        return "\n".join(parts)
    return None


def parse_fmt_placeholders(text: str) -> list[str] | None:
    """Placeholder bodies in `text`, ignoring `{{` and `}}`, or None if malformed."""
    specs: list[str] = []
    idx = 0
    length = len(text)
    while idx < length:
        ch = text[idx]
        if ch == "{":
            if idx + 1 < length and text[idx + 1] == "{":
                idx += 2
                continue
            close = text.find("}", idx + 1)
            if close == -1:
                return None
            specs.append(text[idx + 1 : close])
            idx = close + 1
        elif ch == "}":
            if idx + 1 < length and text[idx + 1] == "}":
                idx += 2
                continue
            return None
        else:
            idx += 1
    return specs


def scan_simple_regex(
    rule: str,
    pattern: re.Pattern[bytes],
    data: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    for match in pattern.finditer(data):
        line = lines.line_of(match.start())
        if tests.in_test(line):
            continue
        snippet = RE_WS.sub(b" ", match.group(0)).decode("utf-8", "surrogateescape")
        out.append(Violation(rule, path, line, f"found `{snippet}`"))


def scan_tag_name(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    for pos in iter_literal(code, b"@tagName"):
        after = skip_ws_fwd(code, pos + 8)
        if after >= len(code) or code[after] != ord("("):
            continue
        close = find_matching_paren(code, after)
        if close is None:
            continue
        line = lines.line_of(pos)
        if tests.in_test(line):
            continue
        arg_compact = RE_WS.sub(b"", code[after + 1 : close])
        if arg_compact == b"builtin.target.os.tag":
            continue
        if RE_TAG_NAME_ARG.search(arg_compact):
            shown = arg_compact.decode("utf-8", "surrogateescape")
            out.append(Violation("tag_name_errno_or_os", path, line, f"found `@tagName({shown})`"))


def scan_std_math_big(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    if b"math" not in code or b"big" not in code:
        return
    for pos in iter_literal(code, b"big"):
        if not is_whole_ident(code, pos, pos + 3):
            continue
        dot = skip_ws_back(code, pos - 1)
        if dot < 0 or code[dot] != ord("."):
            continue
        if receiver_before_dot(code, dot) != b"std.math":
            continue
        line = lines.line_of(pos)
        if not tests.in_test(line):
            out.append(Violation("std_math_big", path, line, "found `std.math.big`"))


def scan_release_mode_unsafe(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    for token in RELEASE_MODE_TOKENS:
        if token not in code:
            continue
        tlen = len(token)
        for pos in iter_literal(code, token):
            if not is_whole_ident(code, pos, pos + tlen):
                continue
            line = lines.line_of(pos)
            if not tests.in_test(line):
                out.append(Violation("release_mode_unsafe", path, line, f"found `{token.decode('ascii')}`"))


def scan_inner_parse(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    if path == JSON_DECODE_PATH or b"innerParse" not in code:
        return
    n = len(code)
    for pos in iter_literal(code, b"innerParse"):
        if not is_whole_ident(code, pos, pos + 10):
            continue
        open_pos = skip_ws_fwd(code, pos + 10)
        if open_pos >= n or code[open_pos] != ord("("):
            continue
        dot = skip_ws_back(code, pos - 1)
        if dot < 0 or code[dot] != ord("."):
            continue
        recv = receiver_before_dot(code, dot)
        if recv not in (b"std.json", b"json"):
            continue
        line = lines.line_of(pos)
        if not tests.in_test(line):
            out.append(Violation("std_json_inner_parse", path, line, f"found `{recv.decode('ascii')}.innerParse(`"))


def iter_debug_trace_calls(code: bytes) -> list[tuple[int, bytes, bytes, int, int]]:
    """Each `(call_start, recv, method, open_pos, close_pos)` for
    `debug_trace.{logf,eventf}(...)` and `trace.{logf,eventf}(...)`."""
    calls: list[tuple[int, bytes, bytes, int, int]] = []
    n = len(code)
    for method in DEBUG_TRACE_METHODS:
        if method not in code:
            continue
        mlen = len(method)
        for pos in iter_literal(code, method):
            if not is_whole_ident(code, pos, pos + mlen):
                continue
            open_pos = skip_ws_fwd(code, pos + mlen)
            if open_pos >= n or code[open_pos] != ord("("):
                continue
            dot = skip_ws_back(code, pos - 1)
            if dot < 0 or code[dot] != ord("."):
                continue
            recv_ident = read_ident_back(code, skip_ws_back(code, dot - 1))
            if recv_ident is None or recv_ident[1] not in (b"debug_trace", b"trace"):
                continue
            recv_start, recv_name = recv_ident
            prev = skip_ws_back(code, recv_start - 1)
            if prev >= 0 and code[prev] == ord("."):
                continue
            close = find_matching_paren(code, open_pos)
            if close is None:
                continue
            calls.append((recv_start, recv_name, method, open_pos, close))
    calls.sort(key=lambda item: item[0])
    return calls


def scan_debug_trace(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    if b"@errorName" not in code:
        return
    for call_start, recv, method, open_pos, close in iter_debug_trace_calls(code):
        line = lines.line_of(call_start)
        if tests.in_test(line):
            continue
        body = code[open_pos + 1 : close]
        if b"@errorName(" in body or re.search(rb"@errorName\s*\(", body) is not None:
            callee = f"{recv.decode('ascii')}.{method.decode('ascii')}"
            out.append(Violation("debug_trace_error_name", path, line, f"`{callee}` passes `@errorName(...)`"))


def receiver_before_dot(code: bytes, dot_pos: int) -> bytes:
    """Dotted identifier chain immediately before `dot_pos` (allowing spaces
    around `.` only, never across keyword/identifier boundaries), or empty
    bytes if the receiver ends in `)` / `]`."""
    parts: list[bytes] = []
    cur = skip_ws_back(code, dot_pos - 1)
    while True:
        ident = read_ident_back(code, cur)
        if ident is None:
            break
        parts.append(ident[1])
        prev = skip_ws_back(code, ident[0] - 1)
        if prev >= 0 and code[prev] == ord("."):
            cur = skip_ws_back(code, prev - 1)
        else:
            break
    if not parts:
        return b""
    parts.reverse()
    return b".".join(parts)


def is_excluded_fmt_receiver(recv: bytes, has_debug_trace: bool) -> bool:
    if not recv:
        return False
    if recv == b"fmt_rt" or recv.endswith(b".fmt_rt"):
        return True
    if recv == b"std.debug" or recv.endswith(b".std.debug"):
        return True
    if recv == b"debug_trace" or recv.endswith(b".debug_trace"):
        return True
    if has_debug_trace and (recv == b"trace" or recv.endswith(b".trace")):
        return True
    return False


def scan_raw_fmt_print(
    code: bytes,
    strings: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    has_debug_trace: bool,
    out: list[Violation],
) -> None:
    if path == FMT_RT_PATH or path.startswith(PROTOCOL_PREFIX):
        return
    if b"print" not in code and b"Print" not in code:
        return
    for method in FMT_METHOD_NAMES:
        mlen = len(method)
        for pos in iter_literal(code, method):
            if not is_whole_ident(code, pos, pos + mlen):
                continue
            open_pos = skip_ws_fwd(code, pos + mlen)
            if open_pos >= len(code) or code[open_pos] != ord("("):
                continue
            dot_pos = skip_ws_back(code, pos - 1)
            if dot_pos < 0 or code[dot_pos] != ord("."):
                continue
            line = lines.line_of(pos)
            if tests.in_test(line):
                continue
            recv = receiver_before_dot(code, dot_pos)
            if is_excluded_fmt_receiver(recv, has_debug_trace):
                continue
            close = find_matching_paren(code, open_pos)
            if close is None:
                continue
            args = split_top_level(code, open_pos + 1, close)
            if method in (b"allocPrint", b"bufPrint"):
                if len(args) != 3:
                    continue
                fmt_span = args[1]
            else:
                if len(args) == 2:
                    fmt_span = args[0]
                elif len(args) == 3:
                    fmt_span = args[1]
                else:
                    continue
            fa, fb = fmt_span
            literal = extract_plain_string_literal(code[fa:fb], strings[fa:fb])
            if literal is None:
                continue
            specs = parse_fmt_placeholders(literal)
            if specs is None or not (1 <= len(specs) <= FMT_RT_MAX_PLACEHOLDERS):
                continue
            if all(spec in FMT_RT_SPECS for spec in specs):
                label = f"{recv.decode('utf-8', 'surrogateescape')}.{method.decode('ascii')}" if recv else f".{method.decode('ascii')}"
                out.append(Violation("raw_fmt_print", path, line, f"`{label}` has fmt_rt-compatible format string ({len(specs)} placeholders)"))


def classify_typed_binding(code: bytes, before_type: int) -> tuple[str, int, bytes] | None:
    """Given the index right before a target type's root qualifier, classify a
    preceding `var|const name: [?][*][const] Type` (local) or struct field
    `name: [?][*][const] Type` (field)."""
    cur = skip_qualifiers_back(code, before_type)
    # Strip optional pointer/const/optional prefixes: ?, *, *const
    while cur >= 0:
        if code[cur] == ord("?") or code[cur] == ord("*"):
            cur = skip_ws_back(code, cur - 1)
            continue
        ident = read_ident_back(code, cur)
        if ident is not None and ident[1] == b"const":
            cur = skip_ws_back(code, ident[0] - 1)
            continue
        break
    if cur < 0 or code[cur] != ord(":"):
        return None
    name_ident = read_ident_back(code, skip_ws_back(code, cur - 1))
    if name_ident is None:
        return None
    name_start, name = name_ident
    if name in (b"var", b"const", b"pub", b"fn", b"comptime", b"return"):
        return None
    prev = skip_ws_back(code, name_start - 1)
    if prev >= 0:
        kw = read_ident_back(code, prev)
        if kw is not None and kw[1] in (b"var", b"const"):
            return ("local", kw[0], name)
        if code[prev] in (ord(","), ord("{"), ord(";")):
            return ("field", name_start, name)
        return None
    return ("field", name_start, name)


def classify_init_binding(code: bytes, before_expr: int) -> tuple[int, bytes] | None:
    """Classify `var|const name = [try] ...expr` immediately before `before_expr`."""
    cur = skip_qualifiers_back(code, before_expr)
    ident = read_ident_back(code, cur)
    if ident is not None and ident[1] == b"try":
        cur = skip_ws_back(code, ident[0] - 1)
    if cur < 0 or code[cur] != ord("="):
        return None
    if cur > 0 and code[cur - 1] in (ord("="), ord("!"), ord("<"), ord(">")):
        return None
    name_ident = read_ident_back(code, skip_ws_back(code, cur - 1))
    if name_ident is None:
        return None
    name_start, name = name_ident
    kw = read_ident_back(code, skip_ws_back(code, name_start - 1))
    if kw is None or kw[1] not in (b"var", b"const"):
        return None
    return (kw[0], name)


def has_init_suffix(code: bytes, after_type: int, allow_capacity: bool) -> bool:
    dot = skip_ws_fwd(code, after_type)
    if dot >= len(code) or code[dot] != ord("."):
        return False
    mstart = skip_ws_fwd(code, dot + 1)
    if code.startswith(b"init", mstart):
        mend = mstart + 4
        if allow_capacity and code.startswith(b"Capacity", mend):
            mend += 8
        if mend < len(code) and code[mend] in IDENT_BYTES:
            return False
        return skip_ws_fwd(code, mend) < len(code) and code[skip_ws_fwd(code, mend)] == ord("(")
    return False


def enclosing_brace_end(code: bytes, start: int) -> int:
    """Byte offset of the `}` closing the block containing `start`, or `len(code)`."""
    depth = 0
    pos = start
    n = len(code)
    while pos < n:
        next_open = code.find(b"{", pos)
        next_close = code.find(b"}", pos)
        if next_close == -1:
            return n
        if next_open != -1 and next_open < next_close:
            depth += 1
            pos = next_open + 1
        else:
            if depth == 0:
                return next_close
            depth -= 1
            pos = next_close + 1
    return n


def scan_raw_arena_parsed_deinit(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    if path == MEM_UTILS_PATH or path.startswith(PROTOCOL_PREFIX):
        return
    if b"deinit" not in code:
        return
    if not any(token in code for token in DEINIT_QUICK_TOKENS):
        return

    # 1. Collect production `.deinit()` sites first.
    deinits: list[tuple[int, int, bytes, bool]] = []
    n = len(code)
    for pos in iter_literal(code, b"deinit"):
        if not is_whole_ident(code, pos, pos + 6):
            continue
        open_pos = skip_ws_fwd(code, pos + 6)
        if open_pos >= n or code[open_pos] != ord("("):
            continue
        close_pos = skip_ws_fwd(code, open_pos + 1)
        if close_pos >= n or code[close_pos] != ord(")"):
            continue
        dot_pos = skip_ws_back(code, pos - 1)
        if dot_pos < 0 or code[dot_pos] != ord("."):
            continue
        recv = read_ident_back(code, skip_ws_back(code, dot_pos - 1))
        if recv is None:
            continue
        line = lines.line_of(pos)
        if tests.in_test(line):
            continue
        recv_start, recv_name = recv
        prev = skip_ws_back(code, recv_start - 1)
        is_field_access = prev >= 0 and code[prev] == ord(".")
        deinits.append((pos, line, recv_name, is_field_access))
    if not deinits:
        return

    # 2. Collect local bindings and struct field names for target types.
    fields: set[bytes] = set()
    locals_by_name: dict[bytes, set[int]] = defaultdict(set)

    def record_typed(before_pos: int) -> None:
        bound = classify_typed_binding(code, before_pos)
        if bound is None:
            return
        kind, decl_pos, name = bound
        if kind == "local":
            if not tests.in_test(lines.line_of(decl_pos)):
                locals_by_name[name].add(decl_pos)
        else:
            fields.add(name)

    def record_init(before_pos: int) -> None:
        bound = classify_init_binding(code, before_pos)
        if bound is not None and not tests.in_test(lines.line_of(bound[0])):
            locals_by_name[bound[1]].add(bound[0])

    for pos in iter_literal(code, b"ArenaAllocator"):
        if not is_whole_ident(code, pos, pos + 14):
            continue
        record_typed(pos - 1)
        if has_init_suffix(code, pos + 14, allow_capacity=False):
            record_init(pos - 1)

    for pos in iter_literal(code, b"Parsed("):
        if not is_whole_ident(code, pos, pos + 6):
            continue
        record_typed(pos - 1)

    for pos in iter_literal(code, b"Allocating"):
        if not is_whole_ident(code, pos, pos + 10):
            continue
        dot = skip_ws_back(code, pos - 1)
        if dot < 0 or code[dot] != ord("."):
            continue
        writer_ident = read_ident_back(code, skip_ws_back(code, dot - 1))
        if writer_ident is None or writer_ident[1] != b"Writer":
            continue
        before_writer = writer_ident[0] - 1
        record_typed(before_writer)
        if has_init_suffix(code, pos + 10, allow_capacity=True):
            record_init(before_writer)

    for needle in DEINIT_PARSE_INITS:
        ident_len = len(needle) - 1
        for pos in iter_literal(code, needle):
            if not is_whole_ident(code, pos, pos + ident_len):
                continue
            record_init(pos - 1)

    if not fields and not locals_by_name:
        return

    # 3. Resolve enclosing lexical block end lazily only for names that call `.deinit()`.
    local_spans: dict[bytes, list[tuple[int, int]]] = {}
    for pos, line, recv_name, is_field_access in deinits:
        if is_field_access:
            if recv_name in fields:
                shown = recv_name.decode("utf-8", "surrogateescape")
                out.append(Violation("raw_arena_parsed_deinit", path, line, f"`{shown}.deinit()` on arena/parsed/allocating-writer field"))
            continue
        decl_positions = locals_by_name.get(recv_name)
        if not decl_positions:
            continue
        spans = local_spans.get(recv_name)
        if spans is None:
            spans = sorted((dp, enclosing_brace_end(code, dp)) for dp in decl_positions)
            local_spans[recv_name] = spans
        if any(dp < pos < end for dp, end in spans):
            shown = recv_name.decode("utf-8", "surrogateescape")
            out.append(Violation("raw_arena_parsed_deinit", path, line, f"`{shown}.deinit()` on arena/parsed/allocating-writer local"))


def scan_queued_prompt_by_value(
    code: bytes,
    path: str,
    lines: LineIndex,
    tests: TestFilter,
    out: list[Violation],
) -> None:
    if b"QueuedPrompt" not in code:
        return
    for match in RE_FN_NAMED.finditer(code):
        open_pos = match.end() - 1
        close = find_matching_paren(code, open_pos)
        if close is None:
            continue
        params = code[open_pos + 1 : close]
        if b"QueuedPrompt" not in params:
            continue
        line = lines.line_of(match.start())
        if tests.in_test(line):
            continue
        for pa, pb in split_top_level(code, open_pos + 1, close):
            item = code[pa:pb]
            colon = item.find(b":")
            if colon == -1:
                continue
            ptype = RE_WS.sub(b" ", item[colon + 1 :]).strip()
            ptype = RE_PARAM_QUAL.sub(b"", ptype)
            ptype = RE_DOT_WS.sub(b".", ptype)
            if RE_QUEUED_PROMPT_VALUE.fullmatch(ptype):
                param_name = item[:colon].strip().decode("utf-8", "surrogateescape")
                type_name = ptype.decode("utf-8", "surrogateescape")
                out.append(Violation("queued_prompt_by_value", path, line, f"parameter `{param_name}: {type_name}` passed by value"))


def scan_pinned_noinline(
    facts_by_path: dict[str, zig_facts.Facts],
    prod_code_cache: dict[str, bytes],
    out: list[Violation],
) -> None:
    for path, entries in sorted(PINNED_BY_PATH.items()):
        facts = facts_by_path.get(path)
        if facts is None or facts.code is None:
            for label, _ in entries:
                out.append(Violation("pinned_noinline", path, 1, f"missing pinned file for `{label}`"))
            continue
        prod = prod_code_cache[path]
        normalized = RE_WS.sub(b" ", prod)
        for label, pattern in entries:
            if pattern.search(normalized) is None:
                out.append(Violation("pinned_noinline", path, 1, f"missing `{label}`"))


def zig_paths(root: pathlib.Path) -> list[str]:
    src = root / "src"
    if not src.is_dir():
        return []
    return sorted(path.relative_to(root).as_posix() for path in src.rglob("*.zig"))


def scan(root: pathlib.Path) -> list[Violation]:
    paths = zig_paths(root)
    facts_by_path = zig_facts.read(root, paths, code=True, strings=True)
    violations: list[Violation] = []
    prod_code_cache: dict[str, bytes] = {}
    for path in paths:
        facts = facts_by_path[path]
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        assert facts.code is not None and facts.strings is not None
        code = facts.code.encode("utf-8", "surrogateescape")
        lines = LineIndex(code)
        tests = TestFilter(facts)
        has_dt = imports_debug_trace(facts)

        if path in PINNED_BY_PATH:
            prod_code_cache[path] = blank_test_ranges(code, lines, tests)

        scan_std_math_big(code, path, lines, tests, violations)
        if b"SmpAllocator" in code or b"smp_allocator" in code:
            scan_simple_regex("std_smp_allocator", RE_SMP_ALLOCATOR, code, path, lines, tests, violations)
        if "{b64" in facts.strings:
            strings_for_b64 = facts.strings.encode("utf-8", "surrogateescape")
            scan_simple_regex("fmt_b64_spec", RE_FMT_B64, strings_for_b64, path, lines, tests, violations)
        if b"deinit_arena" in code:
            scan_simple_regex("mem_utils_deinit_arena_by_value", RE_DEINIT_ARENA, code, path, lines, tests, violations)
        scan_release_mode_unsafe(code, path, lines, tests, violations)

        if has_dt:
            scan_debug_trace(code, path, lines, tests, violations)
        scan_inner_parse(code, path, lines, tests, violations)
        if b"@setRuntimeSafety" in code:
            scan_simple_regex("set_runtime_safety_false", RE_SET_RUNTIME_SAFETY_FALSE, code, path, lines, tests, violations)
        if b"@tagName" in code:
            scan_tag_name(code, path, lines, tests, violations)

        if path != FMT_RT_PATH and not path.startswith(PROTOCOL_PREFIX) and (b"print" in code or b"Print" in code):
            strings = facts.strings.encode("utf-8", "surrogateescape")
            scan_raw_fmt_print(code, strings, path, lines, tests, has_dt, violations)
        scan_raw_arena_parsed_deinit(code, path, lines, tests, violations)
        scan_queued_prompt_by_value(code, path, lines, tests, violations)

    scan_pinned_noinline(facts_by_path, prod_code_cache, violations)
    violations.sort(key=lambda item: (item.rule, item.path, item.line, item.message))
    return violations


def raw_string_placeholders(source: bytes, quote_start: int, quote_end: int) -> list[tuple[int, int, bytes]] | None:
    """List of `(open_brace, close_brace, raw_spec)` inside a single-line Zig
    string literal `source[quote_start:quote_end + 1]`, or None if malformed."""
    placeholders: list[tuple[int, int, bytes]] = []
    idx = quote_start + 1
    while idx < quote_end:
        byte = source[idx]
        if byte == ord("\\"):
            if idx + 1 >= quote_end:
                return None
            esc = source[idx + 1]
            if esc == ord("x"):
                idx += 4
            elif esc == ord("u") and idx + 2 < quote_end and source[idx + 2] == ord("{"):
                close = source.find(b"}", idx + 3, quote_end)
                if close == -1:
                    return None
                idx = close + 1
            else:
                idx += 2
            continue
        if byte == ord("{"):
            if idx + 1 < quote_end and source[idx + 1] == ord("{"):
                idx += 2
                continue
            close = source.find(b"}", idx + 1, quote_end)
            if close == -1:
                return None
            inner = source[idx + 1 : close]
            if b"{" in inner or b"\\" in inner:
                return None
            placeholders.append((idx, close, inner))
            idx = close + 1
        elif byte == ord("}"):
            if idx + 1 < quote_end and source[idx + 1] == ord("}"):
                idx += 2
                continue
            return None
        else:
            idx += 1
    return placeholders


def fix_file_bytes(source: bytes, code: bytes, strings: bytes, tests: TestFilter) -> tuple[bytes, int]:
    """Rewrite simple single-line `debug_trace`/`trace` `{logf,eventf}` calls
    that pass bare `@errorName(expr)` aligned with `{s}` to `{t}` + `expr`."""
    if b"@errorName" not in code:
        return source, 0
    lines = LineIndex(code)
    edits: list[tuple[int, int, bytes]] = []
    rewritten_calls = 0

    for call_start, _recv, method, open_pos, close in iter_debug_trace_calls(code):
        if b"\n" in code[call_start : close + 1]:
            continue
        line = lines.line_of(call_start)
        if tests.in_test(line):
            continue
        body = code[open_pos + 1 : close]
        if b"@errorName" not in body:
            continue
        args = split_top_level(code, open_pos + 1, close)
        if method == b"logf":
            if len(args) != 3:
                continue
            fmt_idx, tuple_idx = 1, 2
        else:
            if len(args) != 5:
                continue
            fmt_idx, tuple_idx = 3, 4

        fa, fb = args[fmt_idx]
        if code[fa:fb].strip():
            continue
        qs, qe_excl = strip_bounds(strings, fa, fb)
        qe = qe_excl - 1
        if qe <= qs or strings[qs] != ord('"') or strings[qe] != ord('"'):
            continue
        placeholders = raw_string_placeholders(source, qs, qe)
        if placeholders is None:
            continue

        ta, tb = args[tuple_idx]
        ts, te = strip_bounds(code, ta, tb)
        if not code[ts:te].startswith(b".") or te <= ts or code[te - 1] != ord("}"):
            continue
        brace_open = skip_ws_fwd(code, ts + 1)
        if brace_open >= te - 1 or code[brace_open] != ord("{"):
            continue
        tuple_items = split_top_level(code, brace_open + 1, te - 1)
        if len(placeholders) != len(tuple_items):
            continue

        call_edits: list[tuple[int, int, bytes]] = []
        ok = True
        for idx, (ia, ib) in enumerate(tuple_items):
            ia_s, ib_e = strip_bounds(code, ia, ib)
            snippet = code[ia_s:ib_e]
            if b"@errorName" not in snippet:
                continue
            prefix = RE_ERROR_NAME_PREFIX.match(snippet)
            if prefix is None or ib_e - 1 <= ia_s:
                ok = False
                break
            arg_open = ia_s + prefix.end() - 1
            arg_close = find_matching_paren(code, arg_open)
            if arg_close != ib_e - 1:
                ok = False
                break
            ph_open, ph_close, raw_spec = placeholders[idx]
            if raw_spec != b"s":
                ok = False
                break
            inner_expr = source[arg_open + 1 : arg_close].strip()
            if not inner_expr:
                ok = False
                break
            call_edits.append((ph_open + 1, ph_close, b"t"))
            call_edits.append((ia_s, ib_e, inner_expr))

        if ok and call_edits:
            edits.extend(call_edits)
            rewritten_calls += 1

    if not edits:
        return source, 0

    edits.sort(key=lambda item: item[0], reverse=True)
    buf = bytearray(source)
    last_start = len(buf) + 1
    for start, end, replacement in edits:
        if end > last_start:
            continue
        buf[start:end] = replacement
        last_start = start
    return bytes(buf), rewritten_calls


def apply_fixes(root: pathlib.Path) -> tuple[int, int]:
    """Apply `--fix` across `root/src/**/*.zig`. Returns `(files_changed, calls_fixed)`."""
    paths = zig_paths(root)
    facts_by_path = zig_facts.read(root, paths, code=True, strings=True)
    files_changed = 0
    calls_fixed = 0
    for path in paths:
        facts = facts_by_path[path]
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        if not imports_debug_trace(facts):
            continue
        assert facts.code is not None and facts.strings is not None
        code = facts.code.encode("utf-8", "surrogateescape")
        if b"@errorName" not in code:
            continue
        strings = facts.strings.encode("utf-8", "surrogateescape")
        full = root / path
        source = full.read_bytes()
        updated, count = fix_file_bytes(source, code, strings, TestFilter(facts))
        if count > 0 and updated != source:
            full.write_bytes(updated)
            files_changed += 1
            calls_fixed += count
    return files_changed, calls_fixed


def _reject_duplicate_keys(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result: dict[str, object] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key!r}")
        result[key] = value
    return result


def read_baseline(path: pathlib.Path) -> dict[str, dict[str, int]]:
    if not path.is_file():
        raise BaselineError(f"{path} is missing")
    try:
        raw = path.read_text(encoding="utf-8")
        data = json.loads(raw, object_pairs_hook=_reject_duplicate_keys)
    except (OSError, UnicodeDecodeError, ValueError, RecursionError) as error:
        raise BaselineError(f"cannot read {path}: {error}") from None
    if not isinstance(data, dict):
        raise BaselineError(f"{path} must hold a JSON object mapping each ratchet rule to file counts")
    keys = set(data.keys())
    unknown = sorted(keys - RATCHET_RULE_SET)
    missing = sorted(RATCHET_RULE_SET - keys)
    if unknown:
        raise BaselineError(f"{path} has unknown rule keys: {', '.join(unknown)}")
    if missing:
        raise BaselineError(f"{path} is missing rule keys: {', '.join(missing)}")
    parsed: dict[str, dict[str, int]] = {}
    for rule in RATCHET_RULES:
        entry = data[rule]
        if not isinstance(entry, dict):
            raise BaselineError(f"{path}[{rule!r}] must be an object mapping file paths to non-negative ints")
        counts: dict[str, int] = {}
        for file_path, count in entry.items():
            if not isinstance(file_path, str) or not file_path:
                raise BaselineError(f"{path}[{rule!r}] contains an invalid file path key")
            if not isinstance(count, int) or isinstance(count, bool) or count < 0:
                raise BaselineError(f"{path}[{rule!r}][{file_path!r}] must be a non-negative integer")
            counts[file_path] = count
        parsed[rule] = counts
    return parsed


def write_baseline(path: pathlib.Path, counts: dict[str, dict[str, int]]) -> None:
    normalized = {
        rule: {file_path: count for file_path, count in sorted(counts[rule].items()) if count > 0}
        for rule in sorted(RATCHET_RULES)
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(normalized, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def group_ratchet_counts(violations: list[Violation]) -> tuple[list[Violation], dict[str, dict[str, list[Violation]]]]:
    zero_hits: list[Violation] = []
    ratchet_hits: dict[str, dict[str, list[Violation]]] = {rule: defaultdict(list) for rule in RATCHET_RULES}
    zero_set = frozenset(ZERO_TOLERANCE_RULES)
    for item in violations:
        if item.rule in zero_set:
            zero_hits.append(item)
        else:
            ratchet_hits[item.rule][item.path].append(item)
    return zero_hits, ratchet_hits


def check_baseline_against(current_path: pathlib.Path, old_path: pathlib.Path) -> list[str]:
    current = read_baseline(current_path)
    old = read_baseline(old_path)
    problems: list[str] = []
    for rule in sorted(RATCHET_RULES):
        cur_total = sum(current[rule].values())
        old_total = sum(old[rule].values())
        if cur_total > old_total:
            problems.append(
                f"{current_path}: [{rule}] total increased from {old_total} to {cur_total} (refusing baseline inflation)"
            )
    return problems


def parse_args(argv: list[str]) -> tuple[pathlib.Path, pathlib.Path, bool, bool, pathlib.Path | None, bool] | None:
    root = REPO_ROOT
    baseline: pathlib.Path | None = None
    write = False
    init = False
    compare_against: pathlib.Path | None = None
    fix = False

    idx = 1
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--root" and idx + 1 < len(argv):
            root = pathlib.Path(argv[idx + 1])
            idx += 2
        elif arg == "--baseline" and idx + 1 < len(argv):
            baseline = pathlib.Path(argv[idx + 1])
            idx += 2
        elif arg == "--check-baseline-against" and idx + 1 < len(argv):
            compare_against = pathlib.Path(argv[idx + 1])
            idx += 2
        elif arg == "--write":
            write = True
            idx += 1
        elif arg == "--init":
            init = True
            idx += 1
        elif arg == "--fix":
            fix = True
            idx += 1
        else:
            return None

    if init and not write:
        return None
    if compare_against is not None and (write or init or fix):
        return None

    resolved_baseline = (root / BASELINE) if baseline is None else (baseline if baseline.is_absolute() else root / baseline)
    return root, resolved_baseline, write, init, compare_against, fix


def run_check(root: pathlib.Path, baseline_path: pathlib.Path, *, write: bool, init: bool) -> tuple[list[str], list[str]]:
    violations = scan(root)
    zero_hits, ratchet_hits = group_ratchet_counts(violations)
    new_counts = {
        rule: {file_path: len(items) for file_path, items in sorted(ratchet_hits[rule].items())}
        for rule in RATCHET_RULES
    }

    problems: list[str] = [item.format_line() for item in zero_hits]
    notes: list[str] = []

    if write:
        if not baseline_path.is_file():
            if not init:
                problems.append(f"{baseline_path} is missing; pass --init --write to create it")
                return problems, notes
            if problems:
                return problems, notes
            write_baseline(baseline_path, new_counts)
            return [], [f"Wrote initial baseline to {baseline_path}"]

        old = read_baseline(baseline_path)
        increased = False
        for rule in sorted(RATCHET_RULES):
            new_total = sum(new_counts[rule].values())
            old_total = sum(old[rule].values())
            if new_total > old_total:
                increased = True
                problems.append(f"{baseline_path}: [{rule}] total increased from {old_total} to {new_total}; refusing --write")
                for file_path, items in sorted(ratchet_hits[rule].items()):
                    if len(items) > old[rule].get(file_path, 0):
                        problems.extend(item.format_line() for item in items)
        if increased or problems:
            return problems, notes
        write_baseline(baseline_path, new_counts)
        return [], []

    baseline = read_baseline(baseline_path)
    lowered_rules: list[str] = []
    for rule in sorted(RATCHET_RULES):
        cur_map = new_counts[rule]
        old_map = baseline[rule]
        cur_total = sum(cur_map.values())
        old_total = sum(old_map.values())
        if cur_total > old_total:
            problems.append(f"{baseline_path}: [{rule}] total {cur_total} exceeds baseline {old_total}")
        for file_path, items in sorted(ratchet_hits[rule].items()):
            allowed = old_map.get(file_path, 0)
            if len(items) > allowed:
                problems.append(f"{file_path}: [{rule}] {len(items)} hits exceed baseline {allowed}")
                problems.extend(item.format_line() for item in items)
        if any(cur_map.get(file_path, 0) < old_map[file_path] for file_path in old_map if old_map[file_path] > 0):
            lowered_rules.append(f"{rule} ({old_total} -> {cur_total})")

    if not problems and lowered_rules:
        notes.append(
            f"{baseline_path} can be tightened for {', '.join(lowered_rules)}; "
            "run: python3 -m scripts.check_binary_size_hygiene --write"
        )
    return problems, notes


def main(argv: list[str]) -> int:
    parsed = parse_args(argv)
    if parsed is None:
        usage = (__doc__ or "").split("Usage:")[-1].rstrip()
        print(f"Usage:{display(usage)}", file=sys.stderr)
        return 2
    root, baseline_path, write, init, compare_against, fix = parsed

    try:
        if compare_against is not None:
            problems = check_baseline_against(baseline_path, compare_against)
            for problem in problems:
                print(display(problem), file=sys.stderr)
            return 1 if problems else 0

        if fix:
            files_changed, calls_fixed = apply_fixes(root)
            print(f"Rewrote {calls_fixed} debug_trace @errorName call(s) across {files_changed} file(s)")

        problems, notes = run_check(root, baseline_path, write=write, init=init)
    except (zig_facts.FactsError, BaselineError, OSError) as error:
        show_error(PROGRAM, error)
        return 1

    for note in notes:
        print(note)
    for problem in problems:
        print(display(problem), file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
