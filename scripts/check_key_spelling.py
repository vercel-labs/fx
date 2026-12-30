"""Fail CI when user-facing text uses non-canonical keyboard key spelling.

RULES W7: write `fx` in lowercase and use one name per concept. Keyboard keys
and chords in user-facing text follow `Chord.format`
(`src/core/shortcuts/chord.zig`) and the terminal footer: lowercase, `+`-joined
modifiers and keys in `ctrl+alt+shift+super+key` order (such as `ctrl+g`,
`alt+k`, `shift+tab`, `esc`, `enter`, `tab`, `space`, `delete`), keeping arrow
glyphs as they are. When a key would be the first word of a prose sentence,
rephrase so the sentence does not start with a key (such as
`Press esc to cancel.`).

The check reads production Zig files under `src/` using Zig's own parser
(`scripts/zig_facts.py`, with `code=True, strings=True`) so comments and doc
comments are ignored. It scans all production strings (not excluding parser
literals; `src/core/shortcuts/chord.zig` passes because its parser compares
lowercase strings case-insensitively), skips top-level `test` blocks and
private test-only helpers via `parts_in_test_code`
(`scripts/check_test_sleeps.py`), and skips
`debug_trace.{log,logf,event,eventf}` call arguments. It also scans
`README.md`, `src/builtins/system_prompt.md`, `docs/**/*.md` (ignoring fenced
code blocks), and lines of `CHANGELOG.md` before the first release heading.

Usage:
  python3 -m scripts.check_key_spelling [--root <path>]
"""

from __future__ import annotations

import argparse
import bisect
import pathlib
import re
import sys
from dataclasses import dataclass

from scripts import zig_facts, zig_text
from scripts.check_test_sleeps import parts_in_test_code
from scripts.zig_imports import display, show_error, string_value

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SKIP_DIRS = frozenset({"tests"})
SKIP_SUFFIXES = ("_test.zig", "_tests.zig", "_testing.zig", "_test_controls.zig")
CONTEXT_WINDOW = 64

MODIFIER_MAP = {
    "ctrl": "ctrl", "control": "ctrl",
    "alt": "alt", "opt": "alt", "option": "alt", "meta": "alt",
    "shift": "shift",
    "super": "super", "cmd": "super", "command": "super",
}
UNAMBIGUOUS_MODIFIERS = frozenset({"ctrl"})
OTHER_MODIFIERS = frozenset(MODIFIER_MAP) - UNAMBIGUOUS_MODIFIERS
MODIFIER_ORDER = {"ctrl": 0, "alt": 1, "shift": 2, "super": 3}

# `pgup`/`pgdn` stay distinct from `page_up`/`page_down` to match the existing
# terminal footer wording in `src/ui/footer/paint_plan.zig`.
KEY_MAP = {
    "esc": "esc", "escape": "esc", "enter": "enter", "return": "enter", "ret": "enter",
    "tab": "tab", "space": "space", "spacebar": "space",
    "backspace": "backspace", "bksp": "backspace", "delete": "delete", "del": "delete",
    "up": "up", "down": "down", "left": "left", "right": "right",
    "home": "home", "end": "end", "pgup": "pgup", "pgdn": "pgdn",
    "pageup": "page_up", "pagedown": "page_down", "page_up": "page_up", "page_down": "page_down",
    "insert": "insert", "ins": "insert", "capslock": "caps lock",
    **{f"f{n}": f"f{n}" for n in range(1, 13)},
}

MAC_MOD_GLYPHS = {"⌃": "ctrl", "⌥": "alt", "⇧": "shift", "⌘": "super"}
MAC_KEY_GLYPHS = {
    "↵": "enter", "⏎": "enter", "↩": "enter", "⌤": "enter",
    "⌫": "backspace", "⌦": "delete", "⎋": "esc", "⇥": "tab",
    "␣": "space", "⇪": "caps lock", "⇞": "page_up", "⇟": "page_down",
}

UNAMBIGUOUS_ALT_KEYS = {
    "Backspace": "backspace", "BackSpace": "backspace", "BACKSPACE": "backspace",
    "Spacebar": "space", "SpaceBar": "space", "SPACEBAR": "space", "spacebar": "space",
    "PgUp": "pgup", "PGUP": "pgup", "PgDn": "pgdn", "PGDN": "pgdn",
    "PageUp": "page_up", "PAGEUP": "page_up", "Page Up": "page_up",
    "PageDown": "page_down", "PAGEDOWN": "page_down", "Page Down": "page_down",
    "CapsLock": "caps lock", "CAPSLOCK": "caps lock", "Caps Lock": "caps lock",
    "BKSP": "backspace",
}

# Trigger only on explicit `press <key>` or `<key> key/arrow/bar/button` cues.
EXPLICIT_ONLY_KEYS = {
    "Escape": "esc", "ESCAPE": "esc", "escape": "esc",
    "Return": "enter", "RETURN": "enter", "return": "enter",
    "Ctrl": "ctrl", "Control": "ctrl", "Alt": "alt", "Option": "alt",
    "Shift": "shift", "Super": "super", "Command": "super", "Cmd": "super",
    "SPACE": "space", "DELETE": "delete",
    "UP": "up", "DOWN": "down", "LEFT": "left", "RIGHT": "right",
    "Home": "home", "End": "end", "Insert": "insert", "Ins": "insert",
    "Del": "delete", "Bksp": "backspace", "Ret": "enter",
    **{f"F{n}": f"f{n}" for n in range(1, 13)},
}

CONTEXT_KEYS = {
    "ESC": "esc", "CTRL": "ctrl", "ALT": "alt", "SHIFT": "shift",
    "ENTER": "enter", "TAB": "tab", "RET": "enter", "DEL": "delete",
    "Esc": "esc", "Enter": "enter", "Tab": "tab", "Space": "space",
    "Delete": "delete", "Up": "up", "Down": "down", "Left": "left", "Right": "right",
}
_CONTEXT_WORD_MAP = {**EXPLICIT_ONLY_KEYS, **CONTEXT_KEYS}
_SUBJECT_3SG_KEYS = frozenset({"Esc", "Enter", "Tab", "ESC", "ENTER", "TAB", "RET", "DEL"})
SENTENCE_KEYS = frozenset(
    {"esc", "enter", "tab", "backspace", "bksp", "spacebar", "pgup", "pgdn", "page_up", "page_down", "del", "ret"}
)


def _third_person(verb: str) -> str:
    if verb.endswith(("s", "x", "z", "ch", "sh", "o")):
        return f"{verb}es"
    if verb.endswith("y") and verb[-2] not in "aeiou":
        return f"{verb[:-1]}ies"
    return f"{verb}s"


def _alt(words: set[str] | frozenset[str] | dict[str, str] | tuple[str, ...], *, escape: bool = False) -> str:
    ordered = sorted(words, key=len, reverse=True)
    return "|".join(re.escape(w) if escape else w for w in ordered)


_BASE_VERBS = frozenset(
    "accept amend apply approve cancel change choose clear close collapse complete confirm continue copy cycle "
    "decline delete deny discard dismiss drop edit enter exit expand filter finish focus fork go hide insert "
    "inspect interrupt jump keep leave list load move navigate open paste pause pick preview proceed quit redo "
    "refresh reject reload remove rename reopen replay reset restart resume retry return run save scroll search "
    "select send set skip start stop submit switch toggle try undo use view".split()
)
_CHORD_ONLY_VERBS = frozenset("show abort end suspend redraw indent execute display print".split())
KEY_VERBS_INF = _BASE_VERBS
KEY_VERBS_3SG = frozenset(_third_person(v) for v in _BASE_VERBS)
_ALL_INF = _BASE_VERBS | _CHORD_ONLY_VERBS
_ALL_3SG = frozenset(_third_person(v) for v in _ALL_INF)

_MOD_ALT = _alt(MODIFIER_MAP)
_UNAMBIG_MOD_ALT = _alt(UNAMBIGUOUS_MODIFIERS)
_OTHER_MOD_ALT = _alt(OTHER_MODIFIERS)
_NAMED_KEY_ALT = _alt(KEY_MAP)
_KEY_INF_ALT, _KEY_3SG_ALT = _alt(KEY_VERBS_INF), _alt(KEY_VERBS_3SG)
_ALL_INF_ALT, _ALL_3SG_ALT = _alt(_ALL_INF), _alt(_ALL_3SG)

# Rule 1: modifier chords. `+`-chords allow optional spaces around `+` (with
# prose/expression guards in `_is_valid_spaced_chord`), allow `/` and `:` before
# them (e.g. `Esc/Ctrl+C`, `key:Ctrl+G`; bare `https?://` URLs are skipped), and
# allow `-<2+ letters>` after an alnum/named key (e.g. `Ctrl+C-style`).
# `-`-chords keep `/` and `:` blocked, allow spaced `-` and punctuation only for
# `UNAMBIGUOUS_MODIFIERS` (`ctrl`), and allow unspaced `-<arrows>` for
# `ctrl|alt|shift` so `fx control -h`, `shift - 1`, and `https://.../Ctrl-C`
# stay safe. `_MOD_MINUS_STEP` branches are disjoint and chains are capped at 8
# segments so scanning stays strictly linear with no overlap backtracking.
_PUNCT_NO_MINUS = r"[!#$%&'(*+,./:;<=>?@\[\\\]^_`{|}~]"
_PUNCT_KEY = rf"(?:{_PUNCT_NO_MINUS}|-(?![A-Za-z0-9-]))"
_PLUS_KEY_END = r"(?![A-Za-z0-9_]|-(?![A-Za-z]{2}))"
_MINUS_KEY_END = r"(?![A-Za-z0-9_-])"
_PLUS_KEY = rf"(?:(?:{_NAMED_KEY_ALT}|[A-Za-z0-9]){_PLUS_KEY_END}|{_PUNCT_KEY}|[↑↓←→]+)"
_MINUS_KEY = rf"(?:{_NAMED_KEY_ALT}|[A-Za-z0-9]){_MINUS_KEY_END}"
_UNAMBIG_MINUS_KEY = rf"(?:(?:{_NAMED_KEY_ALT}|[A-Za-z0-9]){_MINUS_KEY_END}|{_PUNCT_KEY})"
_MOD_PLUS_STEP = rf"(?:{_MOD_ALT})[ \t]*\+[ \t]*"
_MOD_MINUS_STEP = rf"(?:(?:{_UNAMBIG_MOD_ALT})[ \t]*-[ \t]*|(?:{_OTHER_MOD_ALT})-)"
_MOD_ANY_STEP = rf"(?:{_MOD_PLUS_STEP}|{_MOD_MINUS_STEP})"
CHORD_PLUS_CORE = rf"{_MOD_ANY_STEP}{{0,7}}{_MOD_PLUS_STEP}{_PLUS_KEY}"
CHORD_MINUS_CORE = (
    rf"{_MOD_ANY_STEP}{{0,7}}"
    rf"(?:(?:{_UNAMBIG_MOD_ALT})[ \t]*-[ \t]*{_UNAMBIG_MINUS_KEY}|(?:{_OTHER_MOD_ALT})-{_MINUS_KEY}|(?:ctrl|alt|shift)-[↑↓←→]+)"
)
CHORD_PLUS_RE = re.compile(rf"(?<![A-Za-z0-9_.+-]){CHORD_PLUS_CORE}", re.IGNORECASE)
CHORD_MINUS_RE = re.compile(rf"(?<![A-Za-z0-9_./:+-]){CHORD_MINUS_CORE}", re.IGNORECASE)
MOD_PREFIX_RE = re.compile(rf"({_MOD_ALT})[ \t]*[+-][ \t]*", re.IGNORECASE)
_SPACED_PLUS_RE = re.compile(r"[ \t]\+|\+[ \t]")
URL_RE = re.compile(r"https?://\S+")

# Rule 2: caret notation, Mac modifier/key glyph symbols, and alternate names.
CARET_RE = re.compile(r"(?<![A-Za-z0-9_\[\\^~!#$%&'*+\-|.=:])\^([A-Z])(?![A-Za-z0-9_\[\]\-$*+?|.\{(])")
_MAC_KEY_CHARS = "".join(MAC_KEY_GLYPHS)
MAC_GLYPH_RE = re.compile(
    rf"([⌃⌥⇧⌘]+(?:\+[⌃⌥⇧⌘]+)*)(?:\+?([{_MAC_KEY_CHARS}↑↓←→]|[A-Za-z0-9](?![A-Za-z0-9_])))?|([{_MAC_KEY_CHARS}])"
)
UNAMBIGUOUS_ALT_RE = re.compile(rf"(?<![A-Za-z0-9_-])(?:{_alt(UNAMBIGUOUS_ALT_KEYS, escape=True)})(?![A-Za-z0-9_-])")

# Rules 2 & 3: context-sensitive alternate, all-caps, and capitalized key names.
_STRICT_PEER_KEYS = (
    "esc|escape|enter|tab|backspace|bksp|spacebar|delete|del|"
    "pgup|pgdn|pageup|pagedown|page_up|page_down|capslock|ctrl|alt|shift|super"
)
CONTEXT_WORD_RE = re.compile(rf"(?<![A-Za-z0-9_-])(?:{_alt(_CONTEXT_WORD_MAP, escape=True)})(?![A-Za-z0-9_-])")
PRESS_BEFORE_RE = re.compile(r"(?i)\b(?:press|pressing|hit|hitting|tap|tapping|hold|holding|push|pushing)[ \t]+(?:the[ \t]+)?[`\"'(\[]?$")
KEY_NOUN_AFTER_RE = re.compile(r"(?i)^[`\"')\]]?[ \t]+(?:keys?|arrows?|bars?|buttons?|again|twice)\b")
KEY_TO_VERB_AFTER_RE = re.compile(rf"^[`\"')\]]?[ \t]+to[ \t]+(?:{_KEY_INF_ALT})\b")
KEY_3SG_AFTER_RE = re.compile(rf"^[`\"')\]]?[ \t]+(?:{_KEY_3SG_ALT})\b")
KEY_ON_SURFACE_AFTER_RE = re.compile(
    r"(?i)^[ \t]+on[ \t]+(?:an?[ \t]+|the[ \t]+)?(?:empty[ \t]+)?(?:composer|input|prompt|line|field|menu|list|selection|item)\b"
)
KEY_COMMA_THEN_AFTER_RE = re.compile(r"(?i)^,[ \t]+then\b")
PEER_KEY_BEFORE_RE = re.compile(
    rf"(?i)(?:^|[\s(,])(?:{_STRICT_PEER_KEYS}|{_MOD_ALT}[+-][A-Za-z0-9_+-]+)[ \t]*(?:,[ \t]*(?:or|and)[ \t]+|(?:or|and)[ \t]+|/[ \t]*)$"
)
PEER_KEY_AFTER_RE = re.compile(
    rf"(?i)^[ \t]*(?:,[ \t]*(?:or|and)[ \t]+|(?:or|and)[ \t]+|/[ \t]*)(?:{_STRICT_PEER_KEYS}|{_MOD_ALT}[+-][A-Za-z0-9_+-]+)\b"
)
ANSI_AFTER_RE = re.compile(r"^[\[\\O\]]")

# Rule 4: sentence-initial key in a prose sentence ending with `.`, `!`, or `?`.
SENT_BREAK_RE = re.compile(r"[.!?][ \t]+")
SENT_END_RE = re.compile(r"[.!?](?=$|[\s\"')\]])")
SENT_START_CHORD_RE = re.compile(
    rf"(?P<key>{CHORD_PLUS_CORE}|{CHORD_MINUS_CORE})"
    rf"(?=(?:[ \t]+(?:{_ALL_3SG_ALT})|[ \t]+to[ \t]+(?:{_ALL_INF_ALT})|[ \t]+(?:twice|again))\b)",
    re.IGNORECASE,
)
SENT_START_BARE_RE = re.compile(
    rf"(?P<key>{_alt(SENTENCE_KEYS)})(?![A-Za-z0-9_+-])"
    rf"(?=(?:[ \t]+(?:{_KEY_3SG_ALT})|[ \t]+to[ \t]+(?:{_KEY_INF_ALT})|[ \t]+(?:twice|again))\b)",
    re.IGNORECASE,
)

# Zig strings view tokens (operated on bytes so offsets match the code view).
ZIG_STRING_BYTES_RE = re.compile(rb'"((?:[^"\\\n]|\\.)*)"|\\\\([^\n]*)')
TRACE_CALL_BYTES_RE = re.compile(rb"\bdebug_trace[ \t\r\n]*\.[ \t\r\n]*(?:logf|log|eventf|event)[ \t\r\n]*\(")
PAREN_BYTES_RE = re.compile(rb"[()]")

# Markdown helpers.
FENCE_RE = re.compile(r"^[ \t]*(`{3,}|~{3,})")
CHANGELOG_RELEASE_RE = re.compile(r"^##[ \t]+\[?\d")
MD_LINK_TARGET_RE = re.compile(r"\]\([^)\n]*\)")
MD_DBL_CODE_RE = re.compile(r"``([^`\n]+)``")
MD_INLINE_CODE_RE = re.compile(r"`([^`\n]+)`")
MD_BOLD_RE = re.compile(r"\*\*([^*\n]+)\*\*")
MD_LIST_PREFIX_RE = re.compile(r"^[ \t]*(?:>[ \t]*)*(?:[-*+][ \t]+|\d+\.[ \t]+)?")

Span = tuple[int, int, str, str]


@dataclass(frozen=True)
class Violation:
    path: str
    line: int
    found: str
    suggestion: str

    def format(self) -> str:
        return f"{self.path}:{self.line}: {self.found} -> {self.suggestion}"


def _split_chord(text: str) -> tuple[list[str], str]:
    pos = 0
    mods: list[str] = []
    while (match := MOD_PREFIX_RE.match(text, pos)) is not None and match.end() < len(text):
        mods.append(match.group(1))
        pos = match.end()
    return mods, text[pos:]


def _is_valid_spaced_chord(raw: str, text: str, end: int) -> bool:
    if not _SPACED_PLUS_RE.search(raw):
        return True
    raw_mods, key_raw = _split_chord(raw)
    if key_raw in ("(", ")") or (key_raw == "." and text[end : end + 2] == ".."):
        return False
    return not (len(key_raw) == 1 and all(m in OTHER_MODIFIERS for m in raw_mods))


def canonicalize_chord(text: str) -> str:
    """Return the canonical lowercase `+`-joined, deduplicated, sorted chord."""
    raw_mods, key_raw = _split_chord(text)
    ordered = sorted({MODIFIER_MAP[m.lower()] for m in raw_mods}, key=MODIFIER_ORDER.__getitem__)
    key_lower = key_raw.lower()
    return "+".join([*ordered, KEY_MAP.get(key_lower, key_lower)])


def has_key_context(word: str, before: str, after: str) -> bool:
    """Whether `word` is used as a keyboard key rather than an ordinary word."""
    if word.lower() in ("esc", "escape") and ANSI_AFTER_RE.match(after):
        return False
    if word == "Esc":
        return True
    if PRESS_BEFORE_RE.search(before) or KEY_NOUN_AFTER_RE.match(after):
        return True
    if word in EXPLICIT_ONLY_KEYS:
        return False
    if word not in ("Up", "Down") and KEY_TO_VERB_AFTER_RE.match(after):
        return True
    if word in _SUBJECT_3SG_KEYS and KEY_3SG_AFTER_RE.match(after):
        return True
    if KEY_ON_SURFACE_AFTER_RE.match(after) or KEY_COMMA_THEN_AFTER_RE.match(after):
        return True
    return bool(PEER_KEY_BEFORE_RE.search(before) or PEER_KEY_AFTER_RE.match(after))


def _merge_disjoint(accepted: list[Span], batch: list[Span]) -> list[Span]:
    """Merge sorted disjoint `batch` into sorted disjoint `accepted`, keeping
    earlier (higher-priority) spans on overlap."""
    if not batch:
        return accepted
    if not accepted:
        return batch
    out: list[Span] = []
    i = j = 0
    while i < len(accepted) and j < len(batch):
        a, b = accepted[i], batch[j]
        if a[1] <= b[0]:
            out.append(a)
            i += 1
        elif b[1] <= a[0]:
            out.append(b)
            j += 1
        else:
            j += 1
    out.extend(accepted[i:])
    out.extend(batch[j:])
    return out


def _chord_spans(pattern: re.Pattern[str], text: str, url_spans: list[tuple[int, int]]) -> list[Span]:
    spans: list[Span] = []
    ui = 0
    for match in pattern.finditer(text):
        start, end = match.start(), match.end()
        while ui < len(url_spans) and url_spans[ui][1] <= start:
            ui += 1
        if ui < len(url_spans) and url_spans[ui][0] < end:
            continue
        raw = match.group(0)
        if not _is_valid_spaced_chord(raw, text, end):
            continue
        canonical = canonicalize_chord(raw)
        if canonical != raw:
            spans.append((start, end, raw, canonical))
    return spans


def _mac_glyph_suggestion(mods: str | None, tail: str | None, solo: str | None) -> str:
    if solo is not None:
        return MAC_KEY_GLYPHS[solo]
    assert mods is not None
    ordered = sorted({MAC_MOD_GLYPHS[ch] for ch in mods if ch != "+"}, key=MODIFIER_ORDER.__getitem__)
    if tail is None:
        return "+".join(ordered)
    return "+".join([*ordered, MAC_KEY_GLYPHS.get(tail, tail.lower())])


def check_text_line(text: str, *, markdown: bool = False) -> list[tuple[str, str]]:
    """Return `(found, suggestion)` pairs for one decoded single-line text."""
    # Rule 4: key as the first word of a prose sentence ending with `.`, `!`, `?`.
    # Match the key first so chords ending in `.` or `?` (e.g. `ctrl+.`) do not
    # prematurely satisfy `SENT_END_RE`.
    rule4: list[Span] = []
    base = MD_LIST_PREFIX_RE.match(text).end() if markdown else 0
    starts = [base] + [m.end() for m in SENT_BREAK_RE.finditer(text, base)]
    n = len(text)
    for pos in starts:
        while pos < n and text[pos] in " \t":
            pos += 1
        if pos >= n:
            continue
        chord_match = SENT_START_CHORD_RE.match(text, pos)
        if chord_match is not None and not _is_valid_spaced_chord(chord_match.group("key"), text, chord_match.end("key")):
            chord_match = None
        key_match = chord_match or SENT_START_BARE_RE.match(text, pos)
        if key_match is None or SENT_END_RE.search(text, key_match.end()) is None:
            continue
        raw = key_match.group("key")
        canonical = canonicalize_chord(raw) if ("+" in raw or "-" in raw) else KEY_MAP.get(raw.lower(), raw.lower())
        rule4.append((pos, key_match.end("key"), raw, f"Press {canonical} ..."))

    hits = rule4
    url_spans = [(m.start(), m.end()) for m in URL_RE.finditer(text)] if "://" in text else []
    # Rule 1: non-canonical modifier chords (`+`-joined first so `Ctrl+C-style` wins).
    hits = _merge_disjoint(hits, _chord_spans(CHORD_PLUS_RE, text, url_spans))
    hits = _merge_disjoint(hits, _chord_spans(CHORD_MINUS_RE, text, url_spans))

    # Rule 2a-c: caret notation, Mac glyph symbols, unambiguous alternate names.
    hits = _merge_disjoint(hits, [(m.start(), m.end(), m.group(0), f"ctrl+{m.group(1).lower()}") for m in CARET_RE.finditer(text)])
    hits = _merge_disjoint(hits, [(m.start(), m.end(), m.group(0), _mac_glyph_suggestion(m.group(1), m.group(2), m.group(3))) for m in MAC_GLYPH_RE.finditer(text)])
    hits = _merge_disjoint(hits, [(m.start(), m.end(), m.group(0), UNAMBIGUOUS_ALT_KEYS[m.group(0)]) for m in UNAMBIGUOUS_ALT_RE.finditer(text)])

    # Rules 2d & 3: context-sensitive alternate, all-caps, and capitalized key names.
    ctx_hits: list[Span] = []
    for match in CONTEXT_WORD_RE.finditer(text):
        start, end = match.start(), match.end()
        raw = match.group(0)
        if has_key_context(raw, text[max(0, start - CONTEXT_WINDOW) : start], text[end : end + CONTEXT_WINDOW]):
            ctx_hits.append((start, end, raw, _CONTEXT_WORD_MAP[raw]))
    hits = _merge_disjoint(hits, ctx_hits)
    return [(found, suggestion) for _, _, found, suggestion in hits]


def check_text(text: str, *, markdown: bool = False) -> list[tuple[str, str]]:
    """Scan a decoded string (possibly containing embedded newlines)."""
    results: list[tuple[str, str]] = []
    for segment in text.split("\n"):
        if segment:
            results.extend(check_text_line(segment, markdown=markdown))
    return results


def _trace_call_spans(code_bytes: bytes) -> list[tuple[int, int]]:
    """Byte intervals `[open_paren, close_paren]` of `debug_trace.{log,logf,event,eventf}` calls."""
    if b"debug_trace" not in code_bytes:
        return []
    calls = list(TRACE_CALL_BYTES_RE.finditer(code_bytes))
    if not calls:
        return []
    pairs: dict[int, int] = {}
    stack: list[int] = []
    for match in PAREN_BYTES_RE.finditer(code_bytes):
        if match.group(0) == b"(":
            stack.append(match.start())
        elif stack:
            pairs[stack.pop()] = match.start()
    spans = sorted((c.end() - 1, close) for c in calls if (close := pairs.get(c.end() - 1)) is not None)
    merged: list[tuple[int, int]] = []
    for start, end in spans:
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged


def _in_spans(value: int, starts: list[int], spans: list[tuple[int, int]]) -> bool:
    at = bisect.bisect_right(starts, value) - 1
    return at >= 0 and value <= spans[at][1]


def is_production_zig(relative: pathlib.Path) -> bool:
    """Whether `relative` (under `root`) is a production Zig file to scan."""
    return not any(part in SKIP_DIRS for part in relative.parts) and not relative.name.endswith(SKIP_SUFFIXES)


def _scan_zig_facts(path: str, facts: zig_facts.Facts) -> list[Violation]:
    if facts.code is None or facts.strings is None:
        return []
    test_spans = parts_in_test_code(facts)
    test_starts = [first for first, _ in test_spans]
    trace_spans = _trace_call_spans(facts.code.encode("utf-8", "surrogateescape"))
    trace_starts = [first for first, _ in trace_spans]
    strings_bytes = facts.strings.encode("utf-8", "surrogateescape")

    violations: list[Violation] = []
    offset = 0
    for line_number, line_bytes in enumerate(strings_bytes.split(b"\n"), 1):
        line_start = offset
        offset += len(line_bytes) + 1
        if not line_bytes.strip() or _in_spans(line_number, test_starts, test_spans):
            continue
        for match in ZIG_STRING_BYTES_RE.finditer(line_bytes):
            if trace_spans and _in_spans(line_start + match.start(), trace_starts, trace_spans):
                continue
            quoted, multiline = match.group(1), match.group(2)
            value = (
                string_value(quoted.decode("utf-8", "surrogateescape"))
                if quoted is not None
                else multiline.rstrip(b"\r").decode("utf-8", "surrogateescape")
            )
            for found, suggestion in check_text(value):
                violations.append(Violation(path, line_number, found, suggestion))
    return violations


def _strip_markdown_noise(line: str) -> str:
    """Drop link destination URLs and unwrap inline code/bold markers."""
    open_at = line.find("](")
    cleaned = MD_LINK_TARGET_RE.sub("]()", line) if open_at != -1 and line.find(")", open_at + 2) != -1 else line
    cleaned = MD_DBL_CODE_RE.sub(r"\1", cleaned)
    cleaned = MD_INLINE_CODE_RE.sub(r"\1", cleaned)
    return MD_BOLD_RE.sub(r"\1", cleaned)


def _scan_markdown(path: str, text: str, *, unreleased_only: bool = False) -> list[Violation]:
    violations: list[Violation] = []
    fence_char = ""
    fence_len = 0
    for line_number, raw_line in enumerate(zig_text.lines(text), 1):
        line = raw_line.rstrip("\r")
        fence = FENCE_RE.match(line)
        if fence is not None:
            marker, rest = fence.group(1), line[fence.end() :]
            if not fence_char:
                # Per CommonMark, a backtick fence info string cannot contain `` ` ``.
                if marker[0] == "~" or "`" not in rest:
                    fence_char, fence_len = marker[0], len(marker)
                    continue
            elif marker[0] == fence_char and len(marker) >= fence_len and not rest.strip():
                fence_char, fence_len = "", 0
                continue
        if fence_char:
            continue
        if unreleased_only and CHANGELOG_RELEASE_RE.match(line):
            break
        for found, suggestion in check_text_line(_strip_markdown_noise(line), markdown=True):
            violations.append(Violation(path, line_number, found, suggestion))
    return violations


def check_root(root: pathlib.Path) -> list[Violation]:
    """Scan all production Zig files and configured Markdown files under `root`."""
    if not root.is_dir():
        raise FileNotFoundError(f"root directory does not exist: {root}")
    violations: list[Violation] = []

    src = root / "src"
    if src.is_dir():
        paths = sorted(
            path.relative_to(root).as_posix()
            for path in src.rglob("*.zig")
            if path.is_file() and is_production_zig(path.relative_to(root))
        )
        facts_by_path = zig_facts.read(root, paths, code=True, strings=True)
        for path in paths:
            facts = facts_by_path[path]
            if facts.error is not None:
                raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
            violations.extend(_scan_zig_facts(path, facts))

    markdown_files: list[tuple[str, bool]] = [("README.md", False), ("src/builtins/system_prompt.md", False)]
    docs = root / "docs"
    if docs.is_dir():
        markdown_files.extend((doc.relative_to(root).as_posix(), False) for doc in sorted(docs.rglob("*.md")) if doc.is_file())
    markdown_files.append(("CHANGELOG.md", True))

    for rel, unreleased_only in markdown_files:
        target = root / rel
        if target.is_file():
            violations.extend(_scan_markdown(rel, zig_text.read(target), unreleased_only=unreleased_only))

    violations.sort(key=lambda item: (item.path, item.line, item.found, item.suggestion))
    return violations


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check user-facing text for canonical lowercase key spelling.")
    parser.add_argument("--root", type=pathlib.Path, default=REPO_ROOT, help="repository root to scan")
    args = parser.parse_args(argv)
    try:
        violations = check_root(args.root)
    except (zig_facts.FactsError, OSError) as error:
        show_error("check_key_spelling", error)
        return 1
    for violation in violations:
        print(display(violation.format()), file=sys.stderr)
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
