"""Cut steps and jobs out of GitHub Actions workflow text for the workflow tests."""

from __future__ import annotations

import pathlib
import re
import textwrap

WORKFLOWS = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"
# GitHub runs every .github/workflows/*.yml and *.yaml file.
WORKFLOW_SUFFIXES = (".yml", ".yaml")

# A step ends at the start of the next step line, named or not (`- run:`,
# `- uses:`, or a bare `-`), the next job header, or a top-level key. Matching at
# the start of a line keeps the step's last newline, and matches an empty step.
# A header may have a trailing space or tab, or a comment after either, as
# header_line reads it.
STEP_END = re.compile(
    r"^(?:      -(?:[ \t]|$)|  [A-Za-z0-9_-]+:(?:[ \t]|$)|[A-Za-z0-9_-]+:(?:[ \t]|$))", re.MULTILINE
)
TOP_LEVEL_KEY = re.compile(r"^[A-Za-z0-9_-]+:(?:[ \t]|$)", re.MULTILINE)
JOB_END = re.compile(r"^(?:  [A-Za-z0-9_-]+:(?:[ \t]|$)|[A-Za-z0-9_-]+:(?:[ \t]|$))", re.MULTILINE)
JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):(?:[ \t]+(?:#.*)?)?(?:\n|\Z)", re.MULTILINE)
# A whole job header line: a plain id at two spaces, its colon, and maybe a
# comment after whitespace. A `#` glued to the colon is part of the key.
JOB_HEADER_LINE = re.compile(r"  [A-Za-z0-9_-]+:(?:[ \t]+(?:#.*)?)?")
# A whole trigger header line in `on:`: a plain name at two spaces, maybe
# `{}` (group 2), and maybe a comment after whitespace.
TRIGGER_HEADER_LINE = re.compile(r"  ([A-Za-z_]+):(?:[ \t]+(\{\}))?(?:[ \t]+(?:#.*)?)?")
# A job's own `uses:` line that calls a reusable workflow of this repository,
# with the called file's name (group 1). A comment after whitespace is not
# part of the name; a `#` glued to it is, as YAML reads it.
CALLED_WORKFLOW = re.compile(r"(?m)^    uses: \./\.github/workflows/([^\s@]+)(?:[ \t]+(?:#.*)?)?$")


def workflow_files(folder: pathlib.Path = WORKFLOWS) -> list[pathlib.Path]:
    """Every workflow GitHub runs from `folder`: its *.yml and *.yaml regular
    files. A directory or a link with such a name is not a workflow."""
    return sorted(
        path
        for suffix in WORKFLOW_SUFFIXES
        for path in folder.glob(f"*{suffix}")
        if path.is_file() and not path.is_symlink()
    )


def workflow_jobs(workflow: str) -> dict[str, str]:
    """Map each job id to the text of its body. Jobs are read only inside the
    top-level `jobs:` block, which ends at the next top-level key. A workflow
    with no job at two-space indent is an error, so a check over every job
    cannot pass on none. So is a line left of the job keys that is not a
    whole job header or a comment, such as `  lint:#note`, which YAML does
    not read as job `lint`: read as part of the job above, it would hide
    that job's own lines from a check."""
    block = header_line("", "jobs").search(workflow)
    if block is None:
        raise AssertionError("the workflow has no jobs: block")
    later_key = TOP_LEVEL_KEY.search(workflow, block.end())
    body = workflow[block.end() : len(workflow) if later_key is None else later_key.start()]
    for line in body.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if len(line) - len(line.lstrip(" ")) < 4 and JOB_HEADER_LINE.fullmatch(line) is None:
            raise AssertionError(f"the jobs: block has a line that is no job header: {line!r}")
    parts = JOB_HEADER.split(body)
    found = dict(zip(parts[1::2], parts[2::2]))
    if not found:
        raise AssertionError("the workflow's jobs: block has no job at two-space indent")
    return found


def trigger_blocks(workflow: str) -> dict[str, str]:
    """Map each trigger of the workflow's top-level `on:` block to the text
    below its header line. `on:` must be a block mapping, and each line left
    of a trigger's settings must be a whole trigger header or a comment, so a
    trigger written another way raises instead of dropping out of a check."""
    if re.search(r"(?m)^on:[ \t]*[^ \t#\n]", workflow):
        raise AssertionError("on: must be a block mapping")
    found: dict[str, str] = {}
    current: str | None = None
    holds_none = False
    for line in top_level_block(workflow, "on").splitlines(keepends=True):
        text = line.rstrip("\n")
        if text.strip() and not text.lstrip().startswith("#") and len(text) - len(text.lstrip(" ")) < 4:
            header = TRIGGER_HEADER_LINE.fullmatch(text)
            if header is None or header.group(1) in found:
                raise AssertionError(f"on: has a line that is no trigger header: {text!r}")
            current = header.group(1)
            holds_none = header.group(2) is not None
            found[current] = ""
        elif current is not None:
            if holds_none and text.strip() and not text.lstrip().startswith("#"):
                # YAML refuses a block under a one-line value.
                raise AssertionError(f"on: has a line under '{current}: {{}}': {text!r}")
            found[current] += line
        elif text.strip() and not text.lstrip().startswith("#"):
            raise AssertionError(f"on: has a setting before any trigger: {text!r}")
    if not found:
        raise AssertionError("on: has no trigger")
    return found


def step_end(workflow: str, body_start: int) -> int:
    """Return where the step whose body starts at `body_start` ends."""
    end = STEP_END.search(workflow, body_start)
    return len(workflow) if end is None else end.start()


def step_start(workflow: str, name_line: str) -> int:
    """Return where the first whole line `name_line` starts, or -1. A deeper
    copy of the line, such as one in a block scalar, does not count."""
    found = re.search(rf"(?m)^{re.escape(name_line)}", workflow)
    return -1 if found is None else found.start()


def step_index(workflow: str, name_line: str) -> int:
    """Return where the first whole line `name_line` starts, or raise
    ValueError. A deeper copy of the line does not count."""
    start = step_start(workflow, name_line)
    if start == -1:
        raise ValueError(f"no step line {name_line!r}")
    return start


def workflow_step(workflow: str, name_line: str) -> str:
    """Return the text of the step that starts with the whole line
    `name_line`, up to the next step or the end of its job."""
    body_start = step_index(workflow, name_line) + len(name_line)
    return workflow[body_start : step_end(workflow, body_start)]


def step_or_empty(workflow: str, name_line: str) -> str:
    """Return the text of the step that starts with the whole line
    `name_line`, or an empty string when there is no such step, so a check
    reports a missing step as a problem instead of raising."""
    return workflow_step(workflow, name_line) if step_start(workflow, name_line) != -1 else ""


def run_script(step: str, key_indent: str) -> str:
    """Return the script of `step`'s `run: |` block, dedented: the lines
    below the whole line `run: |` at `key_indent`, which may end in a
    comment after whitespace, as `has_line` reads a comment (`run: |#note` is
    no such line), up to the first line with content at that indent or less. A
    deeper copy of the line, such as one in another key's block scalar, and a
    commented-out one do not count, so a step that lost its `run:` raises
    ValueError instead of reading another block. A line left of the block's
    own indent but right of `key_indent`, which YAML refuses, raises too, and
    so does a tab in the indent at or left of `key_indent`. A tab past the
    block's indent is part of the script."""
    header = re.search(rf"(?m)^{re.escape(key_indent)}run: \|(?:[ \t]+(?:#.*)?)?\n", step)
    if header is None:
        raise ValueError(f"no step line {key_indent + 'run: |'!r}")
    lines = []
    block_indent: int | None = None
    for line in step[header.end() :].splitlines():
        if line.strip() and not line.startswith(f"{key_indent} "):
            space_indent(line)
            break
        if line.strip():
            indent = len(line) - len(line.lstrip(" "))
            if block_indent is None:
                block_indent = indent
            elif indent < block_indent:
                raise ValueError(f"a line left of the run block's indent: {line!r}")
        lines.append(line)
    return textwrap.dedent("\n".join(lines))


def first_code_line(text: str, needle: str, start: int = 0, end: int | None = None) -> int:
    """Return where the first line of `text[start:end]` that names `needle`
    starts, or -1. A comment line, YAML's or the shell's, does not count; any
    other line does, in any form or at any indent, so a second real use of a
    step or command is found where a whole-line read would miss it. `start`
    and `end` must each be a line start, such as a step's start from
    `step_index`, or the text's end; any other offset, a negative one or one
    past the end too, raises ValueError, since a line cut there could not be
    read as code or comment, and a missing step's -1 must not read as the
    text's end."""
    stop = len(text) if end is None else end
    for offset in (start, stop):
        if offset < 0 or offset > len(text) or (offset not in (0, len(text)) and text[offset - 1] != "\n"):
            raise ValueError(f"offset {offset} is not a line start")
    for found in re.finditer(r"(?m)^.*$", text[:stop]):
        if found.start() < start:
            continue
        line = found.group(0)
        if needle in line and not line.lstrip().startswith("#"):
            return found.start()
    return -1


def header_line(indent: str, key: str) -> re.Pattern[str]:
    """Match the line `key:` at `indent` that opens a block, maybe with a
    comment after whitespace, and its newline if it has one. A one-line value,
    such as `concurrency: my-group`, opens no block, since YAML refuses a
    block under it, and a `#` glued to the colon is part of the key."""
    return re.compile(rf"^{indent}{re.escape(key)}:(?:[ \t]+(?:#.*)?)?$\n?", re.MULTILINE)


def top_level_span(workflow: str, key: str) -> tuple[int, int]:
    """Return where the block of top-level `key` starts and ends: after its
    header line, up to the next top-level key. Blank lines and comments at
    column 0 stay in the block."""
    header = header_line("", key).search(workflow)
    if header is None:
        raise AssertionError(f"the workflow has no top-level '{key}'")
    later_key = TOP_LEVEL_KEY.search(workflow, header.end())
    return header.end(), len(workflow) if later_key is None else later_key.start()


def top_level_block(workflow: str, key: str) -> str:
    """Return the text of top-level `key`'s block after its header line."""
    start, end = top_level_span(workflow, key)
    return workflow[start:end]


def workflow_job_span(workflow: str, name: str) -> tuple[int, int]:
    """Return where the body of job `name` starts and ends. The job header is
    searched only inside the top-level `jobs:` block, and the body runs up to
    the next job header or top-level key."""
    jobs_start, jobs_end = top_level_span(workflow, "jobs")
    header = header_line("  ", name).search(workflow, jobs_start, jobs_end)
    if header is None:
        raise AssertionError(f"the workflow has no {name} job")
    end = JOB_END.search(workflow, header.end(), jobs_end)
    return header.end(), jobs_end if end is None else end.start()


def workflow_job(workflow: str, name: str) -> str:
    """Return the text of job `name` after its header line, up to the next job
    header or top-level key."""
    start, end = workflow_job_span(workflow, name)
    return workflow[start:end]


def has_line(text: str, line: str, indent: str | None = None) -> bool:
    """Whether `line` is a whole YAML line of `text`, maybe with a comment
    after it. A commented-out line, a line with more text, and a `#` glued to
    the value, which YAML reads as part of the value, do not count. With
    `indent`, the line must have exactly that indent."""
    start = "[ \t]*" if indent is None else re.escape(indent)
    return re.search(rf"(?m)^{start}{re.escape(line)}(?:[ \t]+(?:#.*)?)?$", text) is not None


def space_indent(line: str) -> int:
    """The number of spaces that indent `line`. YAML refuses a tab in an
    indent, as read_workflow does, so a tab there raises instead of ending a
    block early and dropping its later lines out of a check."""
    lead = line[: len(line) - len(line.lstrip(" \t"))]
    if "\t" in lead:
        raise AssertionError(f"a tab in the indent: {line!r}")
    return len(lead)


def _split_quoted(text: str) -> tuple[str, str] | None:
    """(value, rest after the closing quote) for `text`, which starts with a
    single or double quote, or None when the quote does not close in `text`.
    `''` in single quotes is one quote, and a backslash in double quotes
    keeps the next character, as YAML reads them."""
    quote = text[0]
    i = 1
    out: list[str] = []
    while i < len(text):
        ch = text[i]
        if quote == "'" and ch == "'":
            if text[i + 1 : i + 2] == "'":
                out.append("'")
                i += 2
                continue
            return "".join(out), text[i + 1 :]
        if quote == '"' and ch == "\\":
            if i + 1 >= len(text):
                return None
            out.append(text[i : i + 2])
            i += 2
            continue
        if quote == '"' and ch == '"':
            return "".join(out), text[i + 1 :]
        out.append(ch)
        i += 1
    return None


def _key_line_value(line: str, indent: str, key: str, what: str) -> str:
    """The value of `line`, a whole `key:` line at `indent`, with a comment
    after whitespace left out, so `key: # note` and `key: ` are empty. A `#`
    glued to a word stays in the value, as YAML reads it, and so does a `#`
    inside a quoted value, which keeps its quotes. A plain value ends at ` #`
    even inside quote marks, as YAML reads it. A line with more after the
    colon, such as `key:#note`, which YAML does not read as the key, a quote
    that does not close on the line, and text after the closing quote that is
    no comment, raise, naming the line as a `what`."""
    whole = re.fullmatch(rf"{re.escape(indent)}{re.escape(key)}:(?:[ \t]+(.*?))?[ \t]*", line)
    if whole is None:
        raise AssertionError(f"not a whole {key}: {what}: {line!r}")
    value = whole.group(1) or ""
    if value[:1] in ("'", '"'):
        quoted = _split_quoted(value)
        if quoted is None:
            raise AssertionError(f"an unclosed quote in a {key}: {what}: {line!r}")
        after = quoted[1]
        if after and re.match(r"[ \t]+#", after) is None:
            raise AssertionError(f"text after a quoted {key}: {what}: {line!r}")
        return value[: len(value) - len(after)]
    return "" if value.startswith("#") else re.split(r"[ \t]+#", value, maxsplit=1)[0]


def key_value(text: str, indent: str, key: str) -> str | None:
    """The one-line value of the `key:` line at exactly `indent` in `text`,
    or None when there is none. It is empty when YAML reads no value there,
    as after `name: # shown`; it never reads the next line. A deeper copy of
    the key is not it. A line that starts with the key but is no whole key
    line, such as `name:#note`, and a second `key:` line, both of which YAML
    reads otherwise or refuses, raise."""
    found: str | None = None
    for line in text.splitlines():
        if not line.startswith(f"{indent}{key}:"):
            continue
        value = _key_line_value(line, indent, key, "line")
        if found is not None:
            raise AssertionError(f"a second {key}: key: {line!r}")
        found = value
    return found


def permissions_entries(text: str, indent: str) -> dict[str, str] | None:
    """The `permissions:` key at exactly `indent` in `text`, or None when there
    is none: its one-line value under `""`, or each `key: value` line of its
    block, two spaces deeper, up to the next line at `indent` or less that is
    not a comment. A comment after whitespace is not part of a value. A line
    that starts with the key but is no whole header, such as
    `permissions:#note`, which YAML does not read as the key, a second
    `permissions:` key, a block line under a one-line value, a block line that
    is not one `key: value`, such as `contents: #note`, whose value YAML reads
    as empty, a tab in a block line's indent, and a key that appears twice in
    the block, all of which YAML refuses, raise."""
    found: dict[str, str] | None = None
    lines = text.splitlines()
    for index, line in enumerate(lines):
        if not line.startswith(f"{indent}permissions:"):
            continue
        value = _key_line_value(line, indent, "permissions", "header")
        if found is not None:
            raise AssertionError(f"a second permissions: key: {line!r}")
        found = {"": value} if value else {}
        for entry in lines[index + 1 :]:
            if not entry.strip() or entry.lstrip().startswith("#"):
                continue
            if space_indent(entry) <= len(indent):
                break
            if value:
                raise AssertionError(f"a permissions: line under a one-line value: {entry!r}")
            pair = re.fullmatch(rf"{indent}  ([A-Za-z_-]+):[ \t]+([^\s#]\S*)(?:[ \t]+#.*)?[ \t]*", entry)
            if pair is None:
                raise AssertionError(f"a permissions: line that is not one key: value: {entry!r}")
            if pair.group(1) in found:
                raise AssertionError(f"a permissions: key that appears twice: {entry!r}")
            found[pair.group(1)] = pair.group(2)
    return found


def comment_out(text: str, line: str) -> str:
    """`text` with the first whole-line copy of `line` commented out, keeping
    its indent and any trailing comment, as a test's broken workflow."""
    found = re.search(rf"(?m)^([ \t]*){re.escape(line)}((?:[ \t]+(?:#.*)?)?)$", text)
    if found is None:
        raise AssertionError(f"no whole line {line!r} to comment out")
    return f"{text[: found.start()]}{found.group(1)}# {line}{found.group(2)}{text[found.end() :]}"


class WorkflowYamlError(ValueError):
    """The workflow text is not YAML that read_workflow can read."""


_PLAIN_KEY = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
_BLOCK_SCALAR = re.compile(r"[|>][-+]?")
_FLOW_ITEM = re.compile(r"[^\s\[\]{},:#'\"&*!|>%@`][^\[\]{},#]*")


class _Reader:
    """Reads the block YAML that the workflows use: mappings, sequences, `|`
    block scalars, quoted and plain scalars, and flow lists of plain
    words. Every value is a str, a list, a dict, or None. It refuses what YAML
    refuses in that subset, such as a tab in an indent, a line at an indent
    that fits no block, a repeated key, an unclosed quote, and `: ` inside a
    plain scalar, and also what it does not read, such as anchors, tags,
    flow mappings, folded `>` scalars, a plain scalar over several lines,
    and a second document."""

    def __init__(self, text: str) -> None:
        self.lines = text.split("\n")
        self.pos = 0
        # A sequence item that opens a mapping (`- key: value`) is read as a
        # line of its own at the key's column, which overrides the real line.
        self.override: tuple[int, int, str] | None = None

    def fail(self, message: str, line: int | None = None) -> WorkflowYamlError:
        number = (self.pos if line is None else line) + 1
        return WorkflowYamlError(f"line {number}: {message}")

    def peek(self) -> tuple[int, str] | None:
        """The next line with content, as (indent, text), skipping blank and
        comment lines, or None at the end."""
        while self.pos < len(self.lines):
            if self.override is not None and self.override[0] == self.pos:
                return self.override[1], self.override[2]
            raw = self.lines[self.pos]
            body = raw.lstrip(" ")
            if body.startswith("\t"):
                raise self.fail("a tab in an indent")
            if body.strip(" ") == "" or body.startswith("#"):
                self.pos += 1
                continue
            if raw.startswith(("---", "...", "%")):
                raise self.fail("a document marker or directive")
            return len(raw) - len(body), body.rstrip(" ")
        return None

    def advance(self) -> None:
        if self.override is not None and self.override[0] == self.pos:
            self.override = None
        self.pos += 1

    def document(self) -> dict[str, object]:
        first = self.peek()
        if first is None:
            raise self.fail("no content")
        if first[0] != 0:
            raise self.fail("the document does not start at column 0")
        if first[1] == "-" or first[1].startswith("- "):
            raise self.fail("a workflow is a mapping, not a sequence")
        # A mapping at column 0 reads every line to the end, or raises.
        return self.mapping(0)

    def node(self, indent: int) -> object:
        line = self.peek()
        if line is None or line[0] != indent:
            raise self.fail(f"expected a line at column {indent}")
        if line[1] == "-" or line[1].startswith("- "):
            return self.sequence(indent)
        return self.mapping(indent)

    def split_key(self, text: str) -> tuple[str, str] | None:
        """(key, rest) for a `key:` or `key: value` line, else None."""
        if text[:1] in ("'", '"'):
            key, after = self.quoted(text)
        else:
            found = _PLAIN_KEY.match(text)
            if found is None:
                return None
            key, after = found.group(0), text[found.end() :]
        if after == ":" or after.startswith(": "):
            return key, after[1:].strip(" ")
        return None

    def mapping(self, indent: int) -> dict[str, object]:
        result: dict[str, object] = {}
        while True:
            line = self.peek()
            if line is None or line[0] < indent:
                return result
            if line[0] > indent:
                raise self.fail("a line at an indent that fits no block")
            if line[1] == "-" or line[1].startswith("- "):
                raise self.fail("a sequence item inside a mapping")
            split = self.split_key(line[1])
            if split is None:
                raise self.fail(f"not a `key: value` line: {line[1]!r}")
            key, rest = split
            if key in result:
                raise self.fail(f"the key {key!r} appears twice")
            key_line = self.pos
            self.advance()
            result[key] = self.value_after_key(indent, rest, key_line)

    def value_after_key(self, indent: int, rest: str, key_line: int) -> object:
        if rest == "" or rest.startswith("#"):
            nxt = self.peek()
            if nxt is None or nxt[0] < indent:
                return None
            if nxt[0] == indent:
                if nxt[1] == "-" or nxt[1].startswith("- "):
                    return self.sequence(indent)
                return None
            return self.node(nxt[0])
        header = rest.split(" #", 1)[0].rstrip(" ")
        if _BLOCK_SCALAR.fullmatch(header):
            if header[0] == ">":
                raise self.fail("a folded `>` block scalar, which this reader does not read")
            return self.block_scalar(indent, header[1:])
        return self.scalar(rest, key_line)

    def sequence(self, indent: int) -> list[object]:
        result: list[object] = []
        while True:
            line = self.peek()
            if line is None or line[0] < indent:
                return result
            if line[0] > indent:
                raise self.fail("a line at an indent that fits no block")
            if not (line[1] == "-" or line[1].startswith("- ")):
                return result
            item_line = self.pos
            rest = line[1][1:]
            inner = rest.lstrip(" ")
            if inner == "" or inner.startswith("#"):
                self.advance()
                nxt = self.peek()
                if nxt is None or nxt[0] <= indent:
                    result.append(None)
                else:
                    result.append(self.node(nxt[0]))
                continue
            column = indent + 1 + len(rest) - len(inner)
            if inner == "-" or inner.startswith("- ") or self.split_key(inner) is not None:
                self.override = (item_line, column, inner)
                result.append(self.node(column))
                continue
            self.advance()
            result.append(self.scalar(inner, item_line))

    def block_scalar(self, indent: int, chomp: str) -> str:
        body: list[str] = []
        content_indent: int | None = None
        while self.pos < len(self.lines):
            raw = self.lines[self.pos]
            if raw.strip(" ") == "":
                body.append("")
                self.pos += 1
                continue
            own = len(raw) - len(raw.lstrip(" "))
            if own <= indent:
                break
            if content_indent is None:
                content_indent = own
            elif own < content_indent:
                raise self.fail("a block scalar line left of the block's indent")
            body.append(raw[content_indent:])
            self.pos += 1
        if content_indent is None:
            raise self.fail("an empty block scalar")
        if chomp == "+":
            return "\n".join(body) + "\n"
        while body and body[-1] == "":
            body.pop()
        return "\n".join(body) + ("" if chomp == "-" else "\n")

    def quoted(self, text: str) -> tuple[str, str]:
        """(value, rest after the closing quote) for a quoted scalar."""
        found = _split_quoted(text)
        if found is None:
            raise self.fail("an unclosed quote (a quoted scalar must close on its line here)")
        return found

    def scalar(self, text: str, line: int) -> object:
        if text[:1] in ("'", '"'):
            value, after = self.quoted(text)
            after = after.strip(" ")
            if after and not after.startswith("#"):
                raise self.fail(f"text after a quoted scalar: {after!r}", line)
            return value
        if text.startswith("["):
            close = text.find("]")
            if close < 0:
                raise self.fail("an unclosed flow list", line)
            after = text[close + 1 :].strip(" ")
            if after and not after.startswith("#"):
                raise self.fail(f"text after a flow list: {after!r}", line)
            inside = text[1:close].strip(" ")
            if inside == "":
                return []
            items = [item.strip(" ") for item in inside.split(",")]
            for item in items:
                if not _FLOW_ITEM.fullmatch(item):
                    raise self.fail(f"a flow list item it does not read: {item!r}", line)
            return items
        if text[0] in "{&*!|>%@`,]}#?:" or text.startswith("- "):
            raise self.fail(f"a scalar that starts with {text[0]!r}", line)
        value = re.split(r"\s#", text, maxsplit=1)[0].rstrip(" ")
        if ": " in value or value.endswith(":"):
            raise self.fail(f"`: ` inside a plain scalar: {value!r}", line)
        return value


def read_workflow(text: str) -> dict[str, object]:
    """Parse workflow `text` as YAML into dicts, lists, and strings, or raise
    WorkflowYamlError. The repository has no YAML library, so this reads the
    subset that the workflows use and refuses everything else."""
    return _Reader(text).document()


def workflow_name(workflow: str) -> str:
    """The workflow's top-level `name:`, read with key_value, so a comment is
    never part of it. A workflow without one raises."""
    name = key_value(workflow, "", "name")
    if not name:
        raise AssertionError("the workflow has no name")
    return name


def concurrency(workflow: str) -> tuple[str, str]:
    """The group and cancel-in-progress of the workflow's top-level
    `concurrency:` block, read with top_level_block and key_value, so a header
    with a comment after it is read as one, and a comment is never a key or
    part of a value. A block without either raises."""
    block = top_level_block(workflow, "concurrency")
    values = []
    for key in ("group", "cancel-in-progress"):
        value = key_value(block, "  ", key)
        if not value:
            raise AssertionError(f"the workflow's concurrency has no {key}")
        values.append(value)
    return values[0], values[1]


def called_and_dispatched(workflow: str) -> bool:
    """Whether the workflow's on: block, read with trigger_blocks, has both a
    `workflow_call` and a `workflow_dispatch` trigger."""
    return {"workflow_call", "workflow_dispatch"} <= set(trigger_blocks(workflow))


def top_level_triggers(workflow: str) -> dict[str, str]:
    """Returns each trigger under `on:` with its lines indented four spaces or
    more. The triggers are read with trigger_blocks, so a header with a comment
    after it reads as the trigger, and a header that YAML does not read as
    one, such as `  merge_group:#note`, raises."""
    return {
        name: "".join(line for line in block.splitlines(keepends=True) if line.startswith("    "))
        for name, block in trigger_blocks(workflow).items()
    }


def render(template: str, github: dict[str, str]) -> str:
    """Fill in ${{ github.<key> }} the way GitHub does. Any other expression
    fails the test, so it can't hide a group this check doesn't understand."""

    def value(match: re.Match[str]) -> str:
        expression = match.group(1).strip()
        key = re.fullmatch(r"github\.([a-z_]+)", expression)
        if key is None:
            raise AssertionError(f"unexpected expression in the group: {expression}")
        return github[key.group(1)]

    return re.sub(r"\$\{\{(.*?)\}\}", value, template)
