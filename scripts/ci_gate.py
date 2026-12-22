"""Gate for .github/workflows/pr.yml.

Reads the job results from GitHub Actions (`toJSON(needs)`), the chosen group
names from the plan job, and the group definitions in scripts/ci_checks/*.json:

- A job in no group is always-on and must have result `success`.
- A job in a chosen group must have result `success`.
- A job in an unchosen group must have result `skipped` or `success`.
- Every job listed in a group file must appear in `needs`.
- Every chosen group name must be declared in a group file.

When `--workflow` is given, also verifies that every job in the workflow other
than `ci` is in `ci`'s `needs`, every declared group job exists in the workflow
and in `ci`'s `needs`, and every job whose `if:` checks a group in
`needs.plan.outputs.groups` (or `e2e_count`) is declared in that group's `jobs`.

Usage:
  RESULTS='${{ toJSON(needs) }}' GROUPS='${{ needs.plan.outputs.groups }}' \\
    python3 -m scripts.ci_gate [--checks-dir DIR] [--workflow FILE]
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import sys
from collections.abc import Iterable
from dataclasses import dataclass

from scripts import select_checks
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
GATE_JOB = "ci"

_TOP_LEVEL_KEY = re.compile(r"^[A-Za-z0-9_-]+:(?:[ \t]|$)", re.MULTILINE)
_JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):(?:[ \t]+(?:#.*)?)?(?:\n|\Z)", re.MULTILINE)
_GROUP_IF = re.compile(r"contains\(\s*fromJSON\(\s*needs\.plan\.outputs\.groups\s*\)\s*,\s*['\"]([^'\"]+)['\"]\s*\)")
_E2E_COUNT_IF = re.compile(r"\bneeds\.plan\.outputs\.e2e_count\b")


@dataclass(frozen=True)
class GateVerdict:
    passed: bool
    lines: list[str]
    problems: list[str]


def evaluate(
    needs: dict[str, dict[str, object]],
    chosen_groups: Iterable[str],
    groups: Iterable[select_checks.Group],
) -> GateVerdict:
    """Decide whether the CI gate passes. Pure function: reads nothing itself."""
    group_list = list(groups)
    group_by_name = {group.name: group for group in group_list}
    job_to_group: dict[str, str] = {}
    problems: list[str] = []
    lines: list[str] = []

    for group in group_list:
        for job_id in group.jobs:
            if job_id in job_to_group:
                problems.append(f"job {job_id} is declared in both {job_to_group[job_id]} and {group.name}")
            else:
                job_to_group[job_id] = group.name

    chosen = set(chosen_groups)
    for name in sorted(chosen):
        if name not in group_by_name:
            problems.append(f"chosen group {name} is not declared in any group file")

    if not isinstance(needs, dict) or not needs:
        problems.append("needs has no jobs")
        return GateVerdict(False, lines, problems)

    for job_id in sorted(job_to_group):
        if job_id not in needs:
            problems.append(f"group {job_to_group[job_id]} declares job {job_id}, which is not in needs")

    for job_id in sorted(needs):
        entry = needs[job_id]
        result = entry.get("result") if isinstance(entry, dict) else None
        group_name = job_to_group.get(job_id)
        if group_name is None:
            if result == "success":
                lines.append(f"{job_id}: {result} (always-on, ok)")
            else:
                lines.append(f"{job_id}: {result} (always-on, FAIL)")
                if result == "skipped":
                    problems.append(f"{job_id}: skipped (always-on job or undeclared group job)")
                else:
                    problems.append(f"{job_id}: {result} (always-on job must succeed)")
        elif group_name in chosen:
            if result == "success":
                lines.append(f"{job_id}: {result} (group {group_name}, chosen, ok)")
            else:
                lines.append(f"{job_id}: {result} (group {group_name}, chosen, FAIL)")
                problems.append(f"{job_id}: {result} (group {group_name} was chosen and must succeed)")
        else:
            if result in ("success", "skipped"):
                lines.append(f"{job_id}: {result} (group {group_name}, not chosen, ok)")
            else:
                lines.append(f"{job_id}: {result} (group {group_name}, not chosen, FAIL)")
                problems.append(f"{job_id}: {result} (group {group_name} was not chosen; expected skipped or success)")

    return GateVerdict(not problems, lines, problems)


def _strip_comment(text: str) -> str:
    return re.split(r"[ \t]+#", text, maxsplit=1)[0].strip()


def _parse_workflow_jobs(workflow: str) -> dict[str, str]:
    header = re.search(r"(?m)^jobs:(?:[ \t]+(?:#.*)?)?$\n?", workflow)
    if header is None:
        return {}
    later = _TOP_LEVEL_KEY.search(workflow, header.end())
    body = workflow[header.end() : len(workflow) if later is None else later.start()]
    parts = _JOB_HEADER.split(body)
    return dict(zip(parts[1::2], parts[2::2]))


def _parse_job_needs(job_body: str) -> list[str]:
    lines = job_body.splitlines()
    for index, line in enumerate(lines):
        if not line.startswith("    needs:"):
            continue
        rest = _strip_comment(line[len("    needs:") :])
        if rest:
            if rest.startswith("[") and rest.endswith("]"):
                return [item.strip() for item in rest[1:-1].split(",") if item.strip()]
            return [rest]
        items: list[str] = []
        for entry in lines[index + 1 :]:
            stripped = entry.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if not entry.startswith("      "):
                break
            match = re.fullmatch(r"      -[ \t]+([A-Za-z0-9_-]+)(?:[ \t]+#.*)?[ \t]*", entry)
            if match:
                items.append(match.group(1))
        return items
    return []


def _parse_job_if(job_body: str) -> str:
    for line in job_body.splitlines():
        if line.startswith("    if:"):
            return _strip_comment(line[len("    if:") :])
    return ""


def workflow_problems(workflow: str, groups: Iterable[select_checks.Group], gate_job: str = GATE_JOB) -> list[str]:
    """Check that `workflow` and `groups` agree on every job id and group `if:`."""
    problems: list[str] = []
    jobs = _parse_workflow_jobs(workflow)
    if gate_job not in jobs:
        return [f"workflow has no {gate_job} job"]
    gate_needs = _parse_job_needs(jobs[gate_job])
    gate_need_set = set(gate_needs)

    for job_id in sorted(jobs):
        if job_id != gate_job and job_id not in gate_need_set:
            problems.append(f"job {job_id} in workflow is not in {gate_job}.needs")
    for job_id in sorted(gate_need_set):
        if job_id not in jobs:
            problems.append(f"{gate_job}.needs names {job_id}, which is not a job in workflow")

    job_to_group: dict[str, str] = {}
    for group in groups:
        for job_id in group.jobs:
            job_to_group[job_id] = group.name
            if job_id not in jobs:
                problems.append(f"group {group.name} declares job {job_id}, which is not a job in workflow")
            elif job_id not in gate_need_set:
                problems.append(f"group {group.name} declares job {job_id}, which is not in {gate_job}.needs")

    for job_id, body in sorted(jobs.items()):
        if job_id == gate_job:
            continue
        if_expr = _parse_job_if(body)
        if not if_expr:
            continue
        referenced = _GROUP_IF.findall(if_expr)
        if _E2E_COUNT_IF.search(if_expr) and select_checks.E2E_GROUP not in referenced:
            referenced.append(select_checks.E2E_GROUP)
        for group_name in referenced:
            declared = job_to_group.get(job_id)
            if declared != group_name:
                if declared is None:
                    problems.append(f"job {job_id} checks group {group_name} in workflow but is not declared in any group file")
                else:
                    problems.append(f"job {job_id} checks group {group_name} in workflow but is declared in group {declared}")

    return problems


def _parse_chosen_groups(raw: str, needs: dict[str, dict[str, object]]) -> list[str]:
    text = raw.strip()
    if not text:
        plan_result = needs.get("plan", {}).get("result") if isinstance(needs.get("plan"), dict) else None
        if plan_result != "success":
            return []
        raise ValueError("chosen groups JSON is empty")
    parsed = json.loads(text)
    if not isinstance(parsed, list) or not all(isinstance(item, str) for item in parsed):
        raise ValueError("chosen groups must be a JSON list of strings")
    return parsed


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="ci_gate", description="Evaluate the pr.yml CI gate.")
    parser.add_argument("--needs", default=os.environ.get("RESULTS", ""))
    parser.add_argument("--groups", default=os.environ.get("GROUPS", ""))
    parser.add_argument("--checks-dir", type=pathlib.Path, default=REPO_ROOT / select_checks.GROUPS)
    parser.add_argument("--workflow", type=pathlib.Path)
    options = parser.parse_args(argv[1:])

    try:
        needs = json.loads(options.needs) if options.needs.strip() else {}
        if not isinstance(needs, dict):
            raise ValueError("needs must be a JSON object")
        groups = select_checks.read_groups_dir(options.checks_dir)
        chosen = _parse_chosen_groups(options.groups, needs)
    except (select_checks.SelectError, OSError, ValueError) as error:
        print(display(f"ci_gate: {error}"), file=sys.stderr)
        return 1

    verdict = evaluate(needs, chosen, groups)
    extra_problems: list[str] = []
    if options.workflow is not None:
        try:
            extra_problems = workflow_problems(options.workflow.read_text(encoding="utf-8"), groups)
        except OSError as error:
            print(display(f"ci_gate: {error}"), file=sys.stderr)
            return 1

    for line in verdict.lines:
        print(line)
    all_problems = [*verdict.problems, *extra_problems]
    if all_problems:
        print("Gate failed:")
        for problem in all_problems:
            print(f"- {problem}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
