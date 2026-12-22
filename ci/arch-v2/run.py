#!/usr/bin/env python3
"""Runs the temporary fx-architect v2 checks for one pull request.

    python3 ci/arch-v2/run.py --self-test
    python3 ci/arch-v2/run.py ci --base <sha> --head <sha> --event <event.json> --repo <owner/name> [--tree <checkout>]

On every pull request it runs each check file, ci/arch-v2/FXC-<n>.json
(check_files.py), and fails when one is weaker than on the base commit. On a
pull request with the `architecture` label it also checks the PR text, the diff
against its kind, the frozen E2E tests and TLA+ models (pr_rules.py), and the
size change from the Binary Size report (size_report.py): growth needs a
`Size reason:` line, and 16 KB or more, or a size that cannot be read, needs
the `size-ok` label (size_rule.py). On any other
pull request it runs the lane check (scripts/check_architecture_lane.py): such
a pull request may not create the new folders or move files the v2 work moves.
On every pull request but a move it also runs the architecture ratchet
(scripts/check_architecture_ratchet.py), and fails when the ratchet's baseline
allows more imports than on the base commit.

`--tree` names the pull request's checkout, and defaults to the checkout this
file is in. The workflow runs this file from the base commit, so the runner,
the lane check and the ratchet, with the scripts they import, are main's: a
pull request cannot pass by editing them. The check files, their commands, and
the tree are the pull request's.

Task 11 of the plan removes this folder and the `arch-v2` job in .github/workflows/pr.yml.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(1, str(REPO_ROOT))

import check_files  # noqa: E402
import pr_rules  # noqa: E402
import size_report  # noqa: E402
import size_rule  # noqa: E402
from scripts import check_architecture_lane as lane  # noqa: E402
from scripts import check_architecture_ratchet as ratchet  # noqa: E402
from scripts import count_baseline  # noqa: E402
from scripts.zig_imports import display  # noqa: E402

LABEL = lane.LABEL
# Binary Size takes up to 45 minutes.
DEFAULT_SIZE_WAIT_SECONDS = 60 * 60
# GitHub takes at most 1 MiB of summary from one step.
SUMMARY_MAX_BYTES = 256 * 1024
LONE_SURROGATE = re.compile("[\ud800-\udfff]")


def check_file_report(repo: pathlib.Path, base: str) -> tuple[list[str], list[str]]:
    """Runs every check file. Returns the lines to show and the failures."""
    lines: list[str] = []
    failures: list[str] = []
    try:
        old = check_files.base_files(repo, base)
        new = check_files.tree_files(repo)
    except check_files.CheckFileError as error:
        # One line, though a check name in the file may hold a line break.
        return [], [display(str(error))]
    except subprocess.CalledProcessError as error:
        return [], [f"check files: cannot read the base commit: {display(error.stderr.decode('utf-8', 'surrogateescape').strip())}"]
    for path, base_file in old.items():
        failures.extend(check_files.weaker_than_base(base_file, new.get(path)))
    for file in new.values():
        results = check_files.run_all(repo, {file.path: file})
        passed = sum(r.passed for r in results)
        lines.append(f"{file.ticket} ({file.state}): {passed}/{len(results)} checks pass")
        for result in results:
            mark = "pass" if result.passed else ("FAIL" if result.required else "not yet")
            lines.append(f"  {mark}: {result.name}")
            if result.required and not result.passed:
                failures.append(f"{file.path}: check {result.name!r} failed:\n{result.output.rstrip()}")
            if not result.required and result.passed:
                lines.append("    it passes now: set \"passes\": true so it cannot go back")
    if not new:
        lines.append("no check files")
    return lines, failures


def architecture_report(repo: pathlib.Path, base: str, head: str, body: str) -> tuple[str | None, list[str], list[str]]:
    """The kind the PR text names, or None, and the lines and failures."""
    kind, failures = pr_rules.text_problems(body)
    try:
        changes = pr_rules.diff_changes(repo, base, head)
        tree = pr_rules.read_base_tree(repo, base, head, changes) if kind == "move" else None
    except subprocess.CalledProcessError as error:
        reason = display(error.stderr.decode("utf-8", "surrogateescape").strip())
        return kind, [f"kind: {kind or 'unknown'}, diff cannot be read"], [display(failure) for failure in failures] + [f"diff: cannot read the change: {reason}"]
    failures += pr_rules.frozen_problems(changes)
    if kind is not None:
        failures += pr_rules.kind_problems(kind, changes, tree)
    # Each failure is one line that may name a path, so a line break in the
    # path is escaped too.
    return kind, [f"kind: {kind or 'unknown'}, {len(changes)} files changed"], [display(failure) for failure in failures]


def ratchet_report(repo: pathlib.Path, base: str, kind: str | None) -> tuple[list[str], list[str]]:
    """Runs this runner's ratchet on the tree at `repo`, and fails when the
    tree's baseline allows a rule more imports in total than the base
    commit's: editing the baseline would pass as well as editing the ratchet.
    A move PR is left out: the move script rewrites the ratchet's folders and
    the baseline's paths with the files, and pr_rules lets it change nothing
    else."""
    if kind == "move":
        return ["ratchet: not run on a move PR, which changes only path lines"], []
    try:
        result = ratchet.check(repo)
    except ratchet.CheckError as error:
        return ["ratchet: cannot run"], [f"ratchet: {display(str(error))}"]
    failures = ["ratchet: " + "\n".join(result.problems)] if result.problems else []
    failures += baseline_growth(repo, base)
    return [f"ratchet: {'fails' if failures else 'passes'}"], failures


def baseline_growth(repo: pathlib.Path, base: str) -> list[str]:
    """A failure for each rule whose total in the tree's ratchet baseline is
    above its total in the base commit's. Moving an import's count from one
    file to another, as `--write` does when a file splits, keeps the total."""
    name = ratchet.BASELINE.as_posix()
    try:
        head = count_baseline.read(repo, ratchet.BASELINE)
        listed = check_files.git_bytes(repo, "ls-tree", "--name-only", "--end-of-options", base, name)
        if head is None or not listed.strip():
            # The ratchet itself fails on a tree with no baseline, and a base
            # with none holds nothing to compare.
            return []
        text = check_files.git_bytes(repo, "show", "--end-of-options", f"{base}:{name}")
        with tempfile.TemporaryDirectory() as folder:
            (pathlib.Path(folder) / name).parent.mkdir(parents=True)
            (pathlib.Path(folder) / name).write_bytes(text)
            old = count_baseline.read(pathlib.Path(folder), ratchet.BASELINE)
    except count_baseline.BaselineError as error:
        return [f"ratchet: {display(str(error))}"]
    except subprocess.CalledProcessError as error:
        return [f"ratchet: cannot read {name} on the base commit: {display(error.stderr.decode('utf-8', 'surrogateescape').strip())}"]
    assert old is not None
    now, allowed = ratchet.totals(head), ratchet.totals(old)
    return [
        f"ratchet: {name} allows {now[rule]} {rule} imports, {allowed[rule]} on the base commit; it may only go down"
        for rule in now
        if now[rule] > allowed[rule]
    ]


def lane_report(repo: pathlib.Path, base: str, head: str) -> tuple[list[str], list[str]]:
    try:
        found = lane.problems(repo, base, head)
    except lane.LaneError as error:
        return ["lane check: cannot run"], [f"lane check: {display(str(error))}"]
    if not found:
        return ["lane check: passes"], []
    return [f"lane check: {len(found)} problems"], [f"lane check: {display(line)}; {lane.HOW_TO_FIX}" for line in found]


def ci(args: argparse.Namespace) -> int:
    event = json.loads(pathlib.Path(args.event).read_text(encoding="utf-8"))
    pull = event["pull_request"]
    labels = {label["name"] for label in pull.get("labels", [])}
    tree = REPO_ROOT if args.tree is None else pathlib.Path(args.tree)
    # The checks in this runner's own code read the tree first. A check
    # file's command is the pull request's code, so the check files run after.
    if LABEL in labels:
        kind, lines, failures = architecture_report(tree, args.base, args.head, pull.get("body") or "")
    else:
        kind = None
        lines, failures = lane_report(tree, args.base, args.head)
    for more_lines, more_failures in (ratchet_report(tree, args.base, kind), check_file_report(tree, args.base)):
        lines += more_lines
        failures += more_failures
    if LABEL in labels:
        lines.append("size (Binary Size report):")
        if failures:
            # The pull request fails anyway, so it need not wait up to an
            # hour for its size.
            lines.append("  not read: the failures below come first")
        else:
            print(f"waiting up to {args.size_wait_seconds} seconds for the Binary Size run", flush=True)
            with tempfile.TemporaryDirectory() as folder:
                sizes = size_report.fetch(args.repo, args.head, int(pull["number"]), pathlib.Path(folder), args.size_wait_seconds)
            lines += [f"  {size.line()}" for size in sizes]
            failures += size_rule.problems(sizes, labels, pull.get("body") or "")
    else:
        lines.append(f"no `{LABEL}` label: the check files and the lane check ran")
    show(lines, failures)
    return 1 if failures else 0


def show(lines: list[str], failures: list[str]) -> None:
    text = "\n".join(lines)
    if failures:
        text += "\n\nFailures:\n" + "\n".join(f"- {failure}" for failure in failures)
    # A check's output keeps its line breaks; every other character that
    # drives a terminal or changes the layout is escaped (RULES.md R4.6).
    text = "\n".join(display(line) for line in text.split("\n"))
    # display shows a byte that is not UTF-8 as \xNN. A lone surrogate from
    # the event JSON stands for no byte, and no UTF-8 writer takes it.
    text = LONE_SURROGATE.sub("\ufffd", text)
    print(text)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as out:
            out.write(summary_section(text))


def summary_section(text: str) -> str:
    """The step summary's section: `text` in a code block whose fence is
    longer than any run of backticks in it, so the text cannot close it, cut
    to SUMMARY_MAX_BYTES."""
    data = text.encode("utf-8", "replace")
    text = data[:SUMMARY_MAX_BYTES].decode("utf-8", "ignore")
    if len(data) > SUMMARY_MAX_BYTES:
        text += f"\n... (cut at {SUMMARY_MAX_BYTES:,} bytes; the rest is in the job log)"
    longest = max((len(run) for run in re.findall(r"`+", text)), default=0)
    fence = "`" * max(3, longest + 1)
    return f"## arch-v2\n\n{fence}\n{text}\n{fence}\n"


def self_test() -> int:
    suite = unittest.defaultTestLoader.discover(str(HERE), pattern="test_*.py", top_level_dir=str(HERE))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() and result.testsRun > 0 else 1


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true", help="run the runner's own tests and planted fixtures")
    sub = parser.add_subparsers(dest="command")
    run = sub.add_parser("ci", help="check one pull request")
    run.add_argument("--base", required=True, help="the pull request's base commit")
    run.add_argument("--head", required=True, help="the pull request's head commit")
    run.add_argument("--event", required=True, help="the pull_request event JSON file")
    run.add_argument("--repo", required=True, help="owner/name, for the Binary Size report")
    run.add_argument("--tree", help="the pull request's checkout (default: the checkout this file is in)")
    run.add_argument("--size-wait-seconds", type=int, default=DEFAULT_SIZE_WAIT_SECONDS)
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if args.command == "ci":
        return ci(args)
    parser.print_usage(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
