"""Keep the old rule names out of the repository.

Until December 2026, RULES.md named its rules R0.1 to R8.4. The table in
docs/rules-history.md gives each old name its new one: a rule name such as
`H3`, a name followed by a note such as `REL1 (**meaning changed**)`, or
`dropped`.

`check` reads every text file that git tracks and fails when one names an old
rule, with the file, the line, and the new name to use. The table itself and
this script and its test are left out.

`rewrite` replaces every old name with its new one, in place, with `RULES` in
front, as RULES.md asks: the code uses short names such as `D6` for other
things too. `(R2.4)` becomes `(RULES D6)`; `RULES.md R2.4` becomes
`RULES.md D6`. Another name right after it, such as a design decision, is set
off with a semicolon: `(R2.4, D108)` becomes `(RULES D6; D108)`. A dropped rule's name is removed with the comma or the
parentheses around it. Two old names that became the same new name, such as
`R1.1, R1.7`, become one, `RULES A3`.

Usage:
  python3 -m scripts.rule_ids check
  python3 -m scripts.rule_ids rewrite
"""

from __future__ import annotations

import pathlib
import re
import sys

from scripts import child_process, clean_git
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
HISTORY = pathlib.Path("docs") / "rules-history.md"
EXEMPT = frozenset({HISTORY.as_posix(), "scripts/rule_ids.py", "scripts/tests/test_rule_ids.py"})
DROPPED = "dropped"

OLD_NAME = re.compile(r"(?<![\w.])R\d+\.\d+(?!\d)")
NEW_NAME = r"(?:[A-Z]{1,3}\d+)"
ROW = re.compile(r"^\|\s*(R\d+\.\d+)\s*\|.*\|\s*([^|]+?)\s*\|\s*$")
NEW_CELL = re.compile(rf"^({NEW_NAME}|{DROPPED})\b")
LEADING_COMMENT = re.compile(r"^[ \t]*(?:(?:///?|#|/\*|\*)[ \t]*)?$")
# A name after a comma that is not an old rule name, such as the design
# decision in `(R2.4, D108)`. The list then gets a semicolon, `(RULES D6; D108)`,
# so D108 does not read as a rule.
OTHER_NAME_AFTER = re.compile(r",\s*(?!R\d+\.\d+(?!\d))[A-Z]{1,3}\d+(?![\w.])")
REPEAT_GAP = re.compile(r"^[ \t]*(?:,[ \t]*and|,|and)[ \t]*(?:(?:RULES\.md`?|RULES)[ \t]+)?$")


class TableError(Exception):
    pass


def read_table(text: str) -> dict[str, str]:
    """Each old name in the history table, with its new name or `dropped`."""
    table: dict[str, str] = {}
    for number, line in enumerate(text.splitlines(), start=1):
        row = ROW.match(line)
        if row is None:
            continue
        old, cell = row.groups()
        new = NEW_CELL.match(cell)
        if new is None:
            raise TableError(f"{HISTORY}:{number}: {old} has no new name: {cell!r}")
        if old in table:
            raise TableError(f"{HISTORY}:{number}: {old} is in the table twice")
        table[old] = new.group(1)
    if not table:
        raise TableError(f"{HISTORY}: no rows")
    return table


def drop(text: str, old: str) -> str:
    """`text` without the old name `old`, and without the comma or the
    parentheses that only held it."""
    if old not in text:
        return text
    name = re.escape(old)
    cite = rf"(?:RULES\.md[ \t]+|`RULES\.md`[ \t]+)?{name}(?!\d)"
    paren = re.compile(rf"\([ \t]*{cite}[ \t]*\)")
    parts: list[str] = []
    pos = 0
    for match in paren.finditer(text):
        start = match.start()
        while start > pos and text[start - 1] in " \t":
            start -= 1
        parts.append(text[pos:start])
        pos = match.end()
    if pos:
        parts.append(text[pos:])
        text = "".join(parts)
    for pattern in (rf",[ \t]*{cite}", rf"{cite}[ \t]*,[ \t]*", cite):
        text = re.sub(pattern, "", text)
    return text


def cited_before(line: str, start: int) -> bool:
    """True when `RULES`, `RULES.md`, or `` `RULES.md` `` sits right before `start`."""
    end = start
    while end > 0 and line[end - 1].isspace():
        end -= 1
    if end == start:
        return False
    return line.endswith(("RULES.md", "RULES.md`", "RULES"), 0, end)


def rewrite_line(line: str, table: dict[str, str], *, prev_ended_with_rules_md: bool = False) -> str:
    """`line` with every old name in `table` replaced by its new name."""
    for old, new in table.items():
        if new == DROPPED:
            line = drop(line, old)

    parts: list[str] = []
    pos = 0
    prev_new: str | None = None
    first = True

    for match in OLD_NAME.finditer(line):
        is_first = first
        first = False
        new = table.get(match.group(0))
        gap = line[pos : match.start()]
        if new is None:
            parts.append(gap)
            parts.append(match.group(0))
            pos = match.end()
            prev_new = None
            continue

        has_other_after = OTHER_NAME_AFTER.match(line, match.end()) is not None
        if prev_new == new and REPEAT_GAP.match(gap) is not None:
            if has_other_after and parts and not parts[-1].endswith(";"):
                parts.append(";")
            pos = match.end() + (1 if has_other_after else 0)
            continue

        already_cited = cited_before(line, match.start()) or (
            is_first and prev_ended_with_rules_md and LEADING_COMMENT.match(line, 0, match.start()) is not None
        )
        replacement = new if already_cited else f"RULES {new}"
        if has_other_after:
            replacement += ";"
        parts.append(gap)
        parts.append(replacement)
        pos = match.end() + (1 if has_other_after else 0)
        prev_new = new

    parts.append(line[pos:])
    return "".join(parts)


def rewrite_text(text: str, table: dict[str, str]) -> str:
    """`text` with every old name in `table` replaced. Only lines that name an
    old rule change, so text elsewhere that happens to repeat a name stays."""
    lines = text.splitlines(keepends=True)
    out = []
    prev_ended_with_rules_md = False
    for line in lines:
        if OLD_NAME.search(line):
            out.append(rewrite_line(line, table, prev_ended_with_rules_md=prev_ended_with_rules_md))
        else:
            out.append(line)
        prev_ended_with_rules_md = line.rstrip().endswith(("RULES.md", "RULES.md`"))
    return "".join(out)


def read_utf8(path: pathlib.Path) -> str | None:
    """The UTF-8 text of `path`, or None when its bytes are not valid UTF-8."""
    try:
        return path.read_bytes().decode("utf-8")
    except UnicodeDecodeError:
        return None


def tracked_text_files(root: pathlib.Path) -> list[pathlib.Path]:
    """The files git tracks under `root`, without binary files and the exempt ones."""
    listing = child_process.run(
        clean_git.git_command(root, "ls-files", "-z"),
        env=clean_git.clean_git_environment(),
        check=True,
        timeout_s=60,
    ).stdout
    paths = []
    for name in listing.decode("utf-8").split("\0"):
        if not name or name in EXEMPT:
            continue
        path = root / name
        if not path.is_file() or path.is_symlink():
            continue
        if b"\0" in path.read_bytes()[:8192]:
            continue
        paths.append(path)
    return paths


def check(root: pathlib.Path, table: dict[str, str]) -> list[str]:
    """One problem for each old name that a tracked UTF-8 text file still has."""
    problems = []
    for path in tracked_text_files(root):
        text = read_utf8(path)
        if text is None:
            continue
        for number, line in enumerate(text.splitlines(), start=1):
            for match in OLD_NAME.finditer(line):
                old = match.group(0)
                new = table.get(old)
                if new is None:
                    hint = f"add {old} to {HISTORY}"
                elif new == DROPPED:
                    hint = "the rule was dropped; remove the name"
                else:
                    hint = f"use {new}"
                problems.append(f"{path.relative_to(root).as_posix()}:{number}: old rule name {old}: {hint}")
    return problems


def rewrite(root: pathlib.Path, table: dict[str, str]) -> list[str]:
    """Rewrite every tracked text file that names an old rule. Returns the changed paths."""
    changed = []
    for path in tracked_text_files(root):
        text = read_utf8(path)
        if text is None or not OLD_NAME.search(text):
            continue
        new_text = rewrite_text(text, table)
        if new_text != text:
            path.write_bytes(new_text.encode("utf-8"))
            changed.append(path.relative_to(root).as_posix())
    return changed


def main(argv: list[str]) -> int:
    if argv[1:] not in (["check"], ["rewrite"]):
        print(__doc__.split("Usage:")[1].rstrip(), file=sys.stderr)
        return 2
    try:
        table = read_table((REPO_ROOT / HISTORY).read_text(encoding="utf-8"))
    except (OSError, TableError) as error:
        print(display(f"rule_ids: {error}"), file=sys.stderr)
        return 1
    if argv[1] == "rewrite":
        for path in rewrite(REPO_ROOT, table):
            print(display(path))
        return 0
    problems = check(REPO_ROOT, table)
    for problem in problems:
        print(display(problem), file=sys.stderr)
    if problems:
        print(display(f"{len(problems)} old rule names; {HISTORY} gives each new name."), file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
