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


def workflow_job(workflow: str, name: str) -> str:
    """Return the text of job `name` after its header line, up to the next job
    header or top-level key."""
    header = re.search(rf"^  {re.escape(name)}:.*\n", workflow, re.MULTILINE)
    if header is None:
        raise AssertionError(f"the workflow has no {name} job")
    end = JOB_END.search(workflow, header.end())
    return workflow[header.end() : len(workflow) if end is None else end.start()]
