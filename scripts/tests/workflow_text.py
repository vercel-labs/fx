"""Cut steps and jobs out of GitHub Actions workflow text for the workflow tests."""

from __future__ import annotations

import pathlib
import re

WORKFLOWS = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"
# GitHub runs every .github/workflows/*.yml and *.yaml file.
WORKFLOW_SUFFIXES = (".yml", ".yaml")

# A step ends at the start of the next step line, named or not (`- run:`,
# `- uses:`, or a bare `-`), the next job header, or a top-level key. Matching at
# the start of a line keeps the step's last newline, and matches an empty step.
# A header may have a trailing space or a comment after its colon.
STEP_END = re.compile(
    r"^(?:      -(?: |$)|  [A-Za-z0-9_-]+:(?: |$)|[A-Za-z0-9_-]+:(?: |$))", re.MULTILINE
)
TOP_LEVEL_KEY = re.compile(r"^[A-Za-z0-9_-]+:(?: |$)", re.MULTILINE)
JOB_END = re.compile(r"^(?:  [A-Za-z0-9_-]+:(?: |$)|[A-Za-z0-9_-]+:(?: |$))", re.MULTILINE)
JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):[ \t]*(?:#.*)?\n", re.MULTILINE)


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
    cannot pass on none."""
    block = header_line("", "jobs").search(workflow)
    if block is None:
        raise AssertionError("the workflow has no jobs: block")
    later_key = TOP_LEVEL_KEY.search(workflow, block.end())
    body = workflow[block.end() : len(workflow) if later_key is None else later_key.start()]
    parts = JOB_HEADER.split(body)
    found = dict(zip(parts[1::2], parts[2::2]))
    if not found:
        raise AssertionError("the workflow's jobs: block has no job at two-space indent")
    return found


def step_end(workflow: str, body_start: int) -> int:
    """Return where the step whose body starts at `body_start` ends."""
    end = STEP_END.search(workflow, body_start)
    return len(workflow) if end is None else end.start()


def workflow_step(workflow: str, name_line: str) -> str:
    """Return the text of the step that starts with `name_line`, up to the next
    step or the end of its job."""
    body_start = workflow.index(name_line) + len(name_line)
    return workflow[body_start : step_end(workflow, body_start)]


def header_line(indent: str, key: str) -> re.Pattern[str]:
    """Match the line `key:` at `indent`, with an optional space and text after
    the colon, and its newline if it has one."""
    return re.compile(rf"^{indent}{re.escape(key)}:(?: .*)?$\n?", re.MULTILINE)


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


def comment_out(text: str, line: str) -> str:
    """`text` with the first whole-line copy of `line` commented out, keeping
    its indent and any trailing comment, as a test's broken workflow."""
    found = re.search(rf"(?m)^([ \t]*){re.escape(line)}((?:[ \t]+(?:#.*)?)?)$", text)
    if found is None:
        raise AssertionError(f"no whole line {line!r} to comment out")
    return f"{text[: found.start()]}{found.group(1)}# {line}{found.group(2)}{text[found.end() :]}"
