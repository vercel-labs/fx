"""Checks .github/CODEOWNERS layout, syntax, exact entries, and owner resolution."""

from __future__ import annotations

import pathlib, re, unittest
from typing import NamedTuple

from scripts.tests.test_ci_modules import ci_runs_module

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
CODEOWNERS = REPO_ROOT / ".github" / "CODEOWNERS"
OWNER = ("@fazxes",)
OWNER_RE = re.compile(r"^@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:/[A-Za-z0-9][A-Za-z0-9_-]*)?$")
EXPECTED_PATTERNS = ("/README.md", "/CONTRIBUTING.md", "/sdk/README.md", "/RULES.md", "/src/gateway/", "/src/core/recovery/", "/.github/", "/scripts/", "/src/version.zig", "/src/core/upgrade/", "/sdk/")
VALID_TEXT = "".join(f"{p} {OWNER[0]}\n" for p in EXPECTED_PATTERNS)
HOMONYMS = (".fx/skills/zig/scripts/x", ".fx/skills/fx-cli-shape/scripts/x", "tests/tla/sdk/x", "tests/tla/drivers/sdk/x")
Entry = NamedTuple("Entry", [("line", int), ("pattern", str), ("owners", tuple[str, ...]), ("raw", str)])


def has_exact_real_path(rel: str, is_dir: bool) -> bool:
    cur = REPO_ROOT
    for seg in rel.rstrip("/").split("/"):
        if cur.is_symlink() or not cur.is_dir() or seg not in {c.name for c in cur.iterdir()}:
            return False
        cur = cur / seg
    return not cur.is_symlink() and (cur.is_dir() if is_dir else cur.is_file())


def parse_codeowners(text: str) -> tuple[list[Entry], list[str]]:
    entries, errors, seen = [], [], {}
    for line, raw in enumerate((text[:-1] if text.endswith("\n") else text).split("\n"), 1):
        err = "non-ASCII or control character" if re.search(r"[^\x20-\x7e]", raw) else "leading whitespace" if raw.startswith(" ") else "trailing whitespace" if raw.endswith(" ") else ""
        if err:
            errors.append(f"line {line}: {err}")
            continue
        if not raw or raw[0] == "#":
            continue
        parts = [t for t in re.split(r" +#", raw, maxsplit=1)[0].split(" ") if t]
        pat, owners = parts[0], tuple(parts[1:])
        if any(ch in pat for ch in "![]*?\\") or pat == "/" or "//" in pat:
            errors.append(f"line {line}: unsupported syntax in {pat!r}")
            continue
        errors.extend(f"line {line}: {m}" for bad, m in ((not pat.startswith("/"), f"unanchored pattern {pat!r}"), (not owners, f"ownerless rule {pat!r}"), (pat in seen, f"duplicate pattern {pat!r} (first on line {seen.get(pat)})")) if bad)
        errors.extend(f"line {line}: malformed owner token {o!r}" for o in owners if not OWNER_RE.fullmatch(o))
        seen.setdefault(pat, line)
        entries.append(Entry(line, pat, owners, raw))
    return entries, errors


def pattern_matches(pattern: str, path: str) -> bool:
    norm, anchored = path.lstrip("/"), pattern.startswith("/") or "/" in pattern.rstrip("/")
    rel = pattern.strip("/") if pattern.endswith("/") else pattern.lstrip("/")
    if pattern.endswith("/"):
        return bool(rel) and (norm.startswith(f"{rel}/") if anchored else f"/{rel}/" in f"/{norm}")
    return norm == rel or norm.startswith(f"{rel}/") or (not anchored and (norm.endswith(f"/{rel}") or f"/{rel}/" in f"/{norm}"))


def match_trace(entries: list[Entry], path: str) -> list[Entry]:
    return [e for e in entries if pattern_matches(e.pattern, path)]


def resolve_owners(entries: list[Entry], path: str) -> tuple[str, tuple[str, ...]] | None:
    return (t[-1].pattern, t[-1].owners) if (t := match_trace(entries, path)) else None


def validate_codeowners(text: str) -> list[str]:
    entries, parse_errors = parse_codeowners(text)
    errors = ([] if text.endswith("\n") else ["missing trailing newline"]) + (["double trailing newline"] if text.endswith("\n\n") else []) + parse_errors
    for line, pat, owners, raw in entries:
        if owners and raw != " ".join((pat, *owners)):
            errors.append(f"line {line}: non-canonical spacing or inline comment")
        if pat not in EXPECTED_PATTERNS:
            errors.append(f"line {line}: unexpected entry {pat!r}")
        elif owners and owners != OWNER:
            kind = "extra" if OWNER[0] in owners and len(owners) > 1 else "wrong"
            errors.append(f"line {line}: {kind} owner for {pat!r}: {owners!r}")
    errors.extend(f"missing required entry: {p}" for p in EXPECTED_PATTERNS if p not in {e.pattern for e in entries})
    if len(entries) != len(EXPECTED_PATTERNS) or [(e.pattern, e.owners) for e in entries] != [(p, OWNER) for p in EXPECTED_PATTERNS]:
        errors.append(f"expected {len(EXPECTED_PATTERNS)} entries, found {len(entries)}" if len(entries) != len(EXPECTED_PATTERNS) else "entries do not match expected order and owners")
    for pat in EXPECTED_PATTERNS:
        probes = [f"{pat}__p__" if pat.endswith("/") else pat] + ([f"{e.pattern}__p__" if e.pattern.endswith("/") else e.pattern for e in entries if e.pattern != pat] if pat.endswith("/") else [])
        for probe in dict.fromkeys(p for p in probes if p == probes[0] or pattern_matches(pat, p)):
            if (t := match_trace(entries, probe)) and t[-1].owners != OWNER and t[-1].pattern != pat:
                errors.append(f"line {t[-1].line}: overrides {pat!r} via {t[-1].pattern!r} with {t[-1].owners!r}")
    return errors


class CodeownersTests(unittest.TestCase):
    maxDiff = None

    def test_black_box_layout_and_registration(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_codeowners") and has_exact_real_path(".github/CODEOWNERS", False) and not has_exact_real_path("src/Version.zig", False))
        self.assertEqual([".github/CODEOWNERS"], [f"{d}/{c.name}" if d else c.name for d in ("", "docs", ".github") if (REPO_ROOT / d).is_dir() for c in (REPO_ROOT / d).iterdir() if c.name.lower() == "codeowners"])
        raw = CODEOWNERS.read_bytes()
        self.assertTrue(len(raw) < 3 * 1024 * 1024 and raw.endswith(b"\n") and raw.isascii())
        entries, errors = parse_codeowners(raw.decode("utf-8"))
        self.assertEqual([], errors)
        self.assertEqual([], [e.pattern for e in entries if not has_exact_real_path(e.pattern[1:], e.pattern.endswith("/"))])

    def test_exact_entries_and_resolution(self) -> None:
        text = CODEOWNERS.read_bytes().decode("utf-8", errors="surrogateescape")
        self.assertEqual([], validate_codeowners(text))
        entries, _ = parse_codeowners(text)
        expected = {(f"{p}x" if p.endswith("/") else p): ("/sdk/" if p == "/sdk/README.md" else p, OWNER) for p in EXPECTED_PATTERNS} | {"/.github/CODEOWNERS": ("/.github/", OWNER), "/.github/workflows/release.yml": ("/.github/", OWNER), "/sdk/scripts/x": ("/sdk/", OWNER)}
        self.assertEqual(expected, {p: resolve_owners(entries, p) for p in expected})
        self.assertEqual(["/sdk/README.md", "/sdk/"], [e.pattern for e in match_trace(entries, "/sdk/README.md")])
        self.assertEqual([None] * len(HOMONYMS), [resolve_owners(entries, p) for p in HOMONYMS])

    def test_comments_trace_and_unanchored_control(self) -> None:
        self.assertEqual(([Entry(3, "/README.md", OWNER, "/README.md @fazxes  # note"), Entry(4, "/foo#bar", OWNER, "/foo#bar @fazxes")], []), parse_codeowners("# hdr\n\n/README.md @fazxes  # note\n/foo#bar @fazxes\n"))
        valid, _ = parse_codeowners(VALID_TEXT)
        self.assertEqual([Entry(3, "/sdk/README.md", OWNER, "/sdk/README.md @fazxes"), Entry(11, "/sdk/", OWNER, "/sdk/ @fazxes")], match_trace(valid, "/sdk/README.md"))
        self.assertEqual([None] * 8, [resolve_owners(valid, p) for p in HOMONYMS + ("scripts-extra/x", "sdk2/x", "src/version.zig.bak", ".github-ci/x")])
        self.assertEqual([("scripts/", OWNER), ("scripts/", OWNER), ("sdk/", OWNER), ("sdk/", OWNER)], [resolve_owners([Entry(1, pat, OWNER, "")], path) for pat, path in zip(("scripts/", "scripts/", "sdk/", "sdk/"), HOMONYMS)])

    def test_planted_defects(self) -> None:
        self.assertEqual([], validate_codeowners(VALID_TEXT))
        s = "/scripts/ @fazxes\n"
        cases = (
            *((k, VALID_TEXT.replace(s, v), ("missing required entry: /scripts/",)) for k, v in (("missing", ""), ("commented required", "# " + s))),
            *((k, VALID_TEXT.replace(s, v), (f"line 8: {m}",)) for k, v, m in (("unanchored", "scripts/ @fazxes\n", "unanchored pattern 'scripts/'"), ("extra owner", "/scripts/ @fazxes @other\n", "extra owner for '/scripts/': ('@fazxes', '@other')"), ("wrong owner", "/scripts/ @other\n", "wrong owner for '/scripts/': ('@other',)"))),
            *((f"owner:{o}", VALID_TEXT.replace(s, f"/scripts/ {o}\n"), (f"line 8: malformed owner token {o!r}",)) for o in ("fazxes", "owner@example.com")),
            ("subpath override", VALID_TEXT + "/scripts/sub @other\n", ("line 12: overrides '/scripts/' via '/scripts/sub' with ('@other',)",)),
            ("ownerless override", VALID_TEXT + "/sdk/sub\n", ("line 12: ownerless rule '/sdk/sub'", "line 12: overrides '/sdk/' via '/sdk/sub' with ()")),
            ("duplicate", VALID_TEXT + s, ("line 12: duplicate pattern '/scripts/' (first on line 8)",)),
            ("wrong order", VALID_TEXT.replace("/README.md @fazxes\n/CONTRIBUTING.md @fazxes\n", "/CONTRIBUTING.md @fazxes\n/README.md @fazxes\n"), ("entries do not match expected order and owners",)),
            *((k, t, (m,)) for k, t, m in (("no trailing nl", VALID_TEXT.rstrip("\n"), "missing trailing newline"), ("double trailing nl", VALID_TEXT + "\n", "double trailing newline"), ("bom start", "\ufeff" + VALID_TEXT, "line 1: non-ASCII or control character"))),
            *((k, t, (m,)) for k, t, m in (("lead rule", VALID_TEXT.replace(s, " " + s), "line 8: leading whitespace"), ("lead comment", VALID_TEXT + " # note\n", "line 12: leading whitespace"), ("trail space", VALID_TEXT.replace(s, "/scripts/ @fazxes \n"), "line 8: trailing whitespace"))),
            *((k, VALID_TEXT.replace(s, v), ("line 8: non-canonical spacing or inline comment",)) for k, v in (("dbl space", "/scripts/  @fazxes\n"), ("inline cmt", "/scripts/ @fazxes # note\n"))),
            *((k, VALID_TEXT.replace(s, v), ("line 8: non-ASCII or control character",)) for k, v in (("crlf", "/scripts/ @fazxes\r\n"), ("cr", "/scripts/ @fazxes\r"), ("ls", "/scripts/ @fazxes\u2028"), ("tab", "/scripts/\t@fazxes\n"), ("nbsp", "/scripts/\u00a0@fazxes\n"))),
            *((k, VALID_TEXT + v, ("line 12: non-ASCII or control character",)) for k, v in (("bidi", "# \u202e\n"), ("nul", "# \x00\n"), ("bom cmt", "# \ufeff\n"))),
            *((f"syntax:{p}", VALID_TEXT + f"{p} @fazxes\n", (f"line 12: unsupported syntax in {p!r}",)) for p in ("!/scripts/", r"\#note", "/[a-z]/", "/bad]/", "/scripts/*", "/src/version.zi?", "/scripts/\\", "/", "//scripts/")),
        )
        for case, bad, want in cases:
            with self.subTest(case=case):
                got = validate_codeowners(bad)
                self.assertTrue(bad != VALID_TEXT and all(m in got for m in want), (want, got))


if __name__ == "__main__":
    unittest.main()
