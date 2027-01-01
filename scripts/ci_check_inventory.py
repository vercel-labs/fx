"""Pin every command that .github/workflows/pr.yml runs, so no change drops,
moves, or skips a check without saying so.

scripts/ci_check_inventory.json lists each step with a `run` command: its job,
its name, the command, the job's and the step's `if` and `continue-on-error`,
the step's `working-directory` and `shell`, and the required checks whose jobs
need its job, directly or through other jobs they need. A required check
passes only when every job it needs succeeds, and a job whose need fails or is
skipped does not succeed, so a failing step fails its required checks. A step
whose own `continue-on-error`, or its job's, can be true fails no job, so it
counts for no required check: it is listed as informational. The file also
lists the events that start the workflow. `check` fails when pr.yml and the
file differ in any of these, or when a listed step runs in no job or in more
than one. Deleting a step, moving it to a job that no required check needs,
adding an `if` that skips it, or letting it fail without failing its job is
therefore an edit of the file, which a review sees. A key may be written bare
or quoted. The job's and the workflow's `defaults`, `env`, and
`timeout-minutes` are not pinned.

Usage:
  python3 -m scripts.ci_check_inventory check
  python3 -m scripts.ci_check_inventory write
"""

from __future__ import annotations

import json
import pathlib
import re
import sys
from collections import Counter

from scripts.tests.test_merge_group import REQUIRED_CHECKS, triggers
from scripts.tests.workflow_text import WORKFLOWS, workflow_jobs
from scripts.zig_imports import display

CI = WORKFLOWS / "pr.yml"
INVENTORY = pathlib.Path(__file__).resolve().parent / "ci_check_inventory.json"
FIELDS = ("job", "step", "job_if", "if", "job_continue_on_error", "continue_on_error", "working_directory", "shell", "required_by", "run")

_STEP_START = re.compile(r"(?m)^      - ")
_RUN_BLOCK_INDENT = " " * 10


def _key(key: str) -> str:
    """A pattern for `key` written bare, or in single or double quotes."""
    bare = re.escape(key)
    return rf"(?:{bare}|'{bare}'|\"{bare}\")"


def _job_key(job: str, key: str) -> str:
    found = re.search(rf"(?m)^    {_key(key)}:[ \t]*(.*?)[ \t]*$", job)
    return "" if found is None else found.group(1)


def _needs(job: str) -> list[str]:
    value = _job_key(job, "needs")
    if value.startswith("["):
        return [name.strip() for name in value.strip("[]").split(",") if name.strip()]
    if value:
        return [value]
    found = re.search(rf"(?m)^    {_key('needs')}:[ \t]*\n((?:(?:      - [^\n]+|[ \t]*#[^\n]*|[ \t]*)\n)*)", job)
    if found is None:
        return []
    return [item.strip() for item in re.findall(r"(?m)^      - ([^\s#]+)", found.group(1))]


def _step_key(step: str, key: str) -> str:
    """The value of `key` on the step's first line or at eight spaces."""
    found = re.search(rf"(?m)^(?:        )?{_key(key)}:[ \t]*(.*?)[ \t]*$", step)
    return "" if found is None else found.group(1)


def _run(step: str) -> str | None:
    """The step's command: an inline `run:` value, or the lines of a `run: |`
    block without their indent. None for a step that runs no command."""
    lines = step.split("\n")
    for index, line in enumerate(lines):
        found = re.match(rf"^(?:        )?{_key('run')}:[ \t]*(.*?)[ \t]*$", line)
        if not found:
            continue
        if found.group(1) not in ("|", "|-"):
            return found.group(1)
        block = []
        for body in lines[index + 1 :]:
            if body.strip() and not body.startswith(_RUN_BLOCK_INDENT):
                break
            block.append(body[len(_RUN_BLOCK_INDENT) :])
        return "\n".join(block).rstrip("\n")
    return None


def required_by(workflow: str) -> dict[str, list[str]]:
    """For each job, the required checks of pr.yml whose jobs are it or need
    it, directly or through other jobs."""
    jobs = workflow_jobs(workflow)
    covered: dict[str, set[str]] = {job: set() for job in jobs}
    for check, file in REQUIRED_CHECKS.items():
        if file != CI.name:
            continue
        roots = [job for job, body in jobs.items() if _job_key(body, "name") == check]
        if len(roots) != 1:
            raise AssertionError(f"pr.yml has {len(roots)} jobs named {check!r}, not 1")
        pending = list(roots)
        while pending:
            job = pending.pop()
            if job not in jobs:
                raise AssertionError(f"a job needs {job!r}, which pr.yml does not have")
            if check not in covered[job]:
                covered[job].add(check)
                pending.extend(_needs(jobs[job]))
    return {job: sorted(checks) for job, checks in covered.items()}


def may_continue(value: str) -> bool:
    """Whether a `continue-on-error` value can be true: anything but unset or
    false, an expression included."""
    return value not in ("", "false", "False")


def inventory(workflow: str) -> dict:
    """What pr.yml runs, in the inventory file's shape."""
    covered = required_by(workflow)
    steps = []
    for job, body in workflow_jobs(workflow).items():
        job_continue = _job_key(body, "continue-on-error")
        for step in _STEP_START.split(body)[1:]:
            command = _run(step)
            if command is not None:
                step_continue = _step_key(step, "continue-on-error")
                informational = may_continue(job_continue) or may_continue(step_continue)
                steps.append(
                    {
                        "job": job,
                        "step": _step_key(step, "name"),
                        "job_if": _job_key(body, "if"),
                        "if": _step_key(step, "if"),
                        "job_continue_on_error": job_continue,
                        "continue_on_error": step_continue,
                        "working_directory": _step_key(step, "working-directory"),
                        "shell": _step_key(step, "shell"),
                        "required_by": [] if informational else covered[job],
                        "run": command,
                    }
                )
    return {"events": sorted(triggers(workflow)), "steps": steps}


def _label(step: dict) -> str:
    return f"{step['job']}: {step['step'] or step['run'].splitlines()[0]}"


def problems(workflow: str, pinned: dict) -> list[str]:
    """How `workflow` differs from the `pinned` inventory."""
    found = []
    actual = inventory(workflow)
    if actual["events"] != pinned["events"]:
        found.append(f"pr.yml runs on {actual['events']}, the inventory lists {pinned['events']}")
    key = lambda step: json.dumps([step[field] for field in FIELDS])
    have = Counter(key(step) for step in actual["steps"])
    want = Counter(key(step) for step in pinned["steps"])
    for entry, count in sorted((want | have).items()):
        if want[entry] > 1 or have[entry] > 1:
            found.append(f"{_label(dict(zip(FIELDS, json.loads(entry))))} is listed {want[entry]} times and runs {have[entry]} times, not once")
    missing = [dict(zip(FIELDS, json.loads(entry))) for entry in (want - have).elements()]
    extra = [dict(zip(FIELDS, json.loads(entry))) for entry in (have - want).elements()]
    for step in missing:
        renamed = next((other for other in extra if step["step"] and other["step"] == step["step"]), None)
        if renamed is None:
            found.append(f"{_label(step)} no longer runs")
            continue
        extra.remove(renamed)
        changed = [field for field in FIELDS if renamed[field] != step[field]]
        found.append(f"{_label(step)} changed its {', '.join(changed)}, now {_label(renamed)} required by {renamed['required_by']} if {renamed['job_if']!r} and {renamed['if']!r}")
    found += [f"{_label(step)} is not in the inventory" for step in extra]
    return found


def inventory_text(value: dict) -> str:
    return json.dumps(value, indent=2, ensure_ascii=False) + "\n"


def main(argv: list[str]) -> int:
    workflow = CI.read_text(encoding="utf-8")
    if len(argv) == 2 and argv[1] == "write":
        INVENTORY.write_text(inventory_text(inventory(workflow)), encoding="utf-8")
        return 0
    if len(argv) == 2 and argv[1] == "check":
        found = problems(workflow, json.loads(INVENTORY.read_text(encoding="utf-8")))
        for line in found:
            print(display(line), file=sys.stderr)
        if found:
            print("When the change is meant, run python3 -m scripts.ci_check_inventory write and review the diff.", file=sys.stderr)
        return 1 if found else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
