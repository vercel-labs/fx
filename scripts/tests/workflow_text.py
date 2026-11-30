"""Cut steps and jobs out of GitHub Actions workflow text for the workflow tests."""

from __future__ import annotations

import re

# A step ends at the start of the next step line, named or not (`- run:`,
# `- uses:`, or a bare `-`), the next job header, or a top-level key. Matching at
# the start of a line keeps the step's last newline, and matches an empty step.
# A header may have a trailing space or a comment after its colon.
STEP_END = re.compile(
    r"^(?:      -(?: |$)|  [A-Za-z0-9_-]+:(?: |$)|[A-Za-z0-9_-]+:(?: |$))", re.MULTILINE
)
TOP_LEVEL_KEY = re.compile(r"^[A-Za-z0-9_-]+:(?: |$)", re.MULTILINE)
JOB_END = re.compile(r"^(?:  [A-Za-z0-9_-]+:(?: |$)|[A-Za-z0-9_-]+:(?: |$))", re.MULTILINE)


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


def workflow_job_span(workflow: str, name: str) -> tuple[int, int]:
    """Return where the body of job `name` starts and ends. The job header is
    searched only inside the top-level `jobs:` block, and the body runs up to
    the next job header or top-level key."""
    jobs = header_line("", "jobs").search(workflow)
    if jobs is None:
        raise AssertionError("the workflow has no jobs: block")
    later_key = TOP_LEVEL_KEY.search(workflow, jobs.end())
    jobs_end = len(workflow) if later_key is None else later_key.start()
    header = header_line("  ", name).search(workflow, jobs.end(), jobs_end)
    if header is None:
        raise AssertionError(f"the workflow has no {name} job")
    end = JOB_END.search(workflow, header.end(), jobs_end)
    return header.end(), jobs_end if end is None else end.start()


def workflow_job(workflow: str, name: str) -> str:
    """Return the text of job `name` after its header line, up to the next job
    header or top-level key."""
    start, end = workflow_job_span(workflow, name)
    return workflow[start:end]
