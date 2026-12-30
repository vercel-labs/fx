"""Find the newest commit on main that CI passed, and pick a dev build's commit.

`newest` walks main's first-parent history, newest first, and prints the
first commit whose `pr.yml` run for a push to main concluded `success`. A
push run on main runs every job of CI, so such a commit passed all of them.
It prints nothing when no commit in the walk has one, and fails when it
cannot read the history or the runs.

`pick` decides which commit Dev Release builds once its dev gate ends: main's
head when the gate passed on it, as before, and otherwise the newest green
commit, when it is newer than the commit the dev channel names. It writes
`needed` and `sha` to $GITHUB_OUTPUT when that is set, and prints why.

Run both in a checkout that has main's history (`fetch-depth: 0`).
`scripts/tests/test_green_main.py` tests them.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from collections.abc import Callable, Iterable, Mapping, Sequence

from scripts import child_process
from scripts.clean_git import clean_git_environment, command_name, git_command
from scripts.zig_imports import display, show_error

CI_WORKFLOW_PATH = ".github/workflows/pr.yml"
# Green push runs come about every hour, so the newest 100 reach back days,
# and main's newest 500 first-parent commits reach back further than that.
GREEN_RUNS_PER_PAGE = 100
FIRST_PARENT_LIMIT = 500
CHILD_SECONDS = 2 * 60

Runner = Callable[[Sequence[str]], str]


class GreenMainError(Exception):
    pass


def is_green_push_run(run: Mapping[str, object], *, repo: str, branch: str) -> bool:
    """A pr.yml run of this repository for a push to the branch that passed.
    The API filters ask for that already; each field is checked again so a
    wider answer can never count."""
    head_repository = run.get("head_repository")
    return (
        run.get("path") == CI_WORKFLOW_PATH
        and run.get("event") == "push"
        and run.get("head_branch") == branch
        and run.get("status") == "completed"
        and run.get("conclusion") == "success"
        and isinstance(head_repository, Mapping)
        and head_repository.get("full_name") == repo
        and isinstance(run.get("head_sha"), str)
    )


def newest_green(first_parent: Sequence[str], green: Iterable[str]) -> str | None:
    """The first commit of `first_parent`, newest first, that is in `green`."""
    passed = set(green)
    return next((sha for sha in first_parent if sha in passed), None)


def pick(
    *,
    gate_result: str,
    head: str,
    find_green: Callable[[], str | None],
    channel: str,
    is_ancestor: Callable[[str, str], bool],
) -> tuple[str | None, str]:
    """Returns (the commit to build, or None, and why). `channel` is "" when
    the channel's commit is not known; then the publish job's forward-only
    check decides, as it does for every build."""
    if gate_result == "success":
        return head, f"the dev gate passed on main's head {head}; building it"
    green = find_green()
    why = f"the dev gate on main's head {head} ended with {gate_result or 'no result'}"
    if green is None:
        return None, f"{why}, and no commit in main's recent history passed CI on push; nothing to build"
    if green == channel:
        return None, f"{why}, and the dev channel already names {green}, main's newest green commit; nothing to build"
    if channel and is_ancestor(green, channel):
        return None, f"{why}, and the dev channel names {channel}, which already includes {green}, main's newest green commit; nothing to build"
    return green, f"{why}; building {green}, main's newest commit that passed CI on push"


def run_child(args: Sequence[str]) -> str:
    command = command_name(args)
    try:
        # gh reads no GIT_* variable, and git reads only this checkout.
        completed = child_process.run(list(args), timeout_s=CHILD_SECONDS, text=True, check=True, env=clean_git_environment())
    except subprocess.TimeoutExpired:
        raise GreenMainError(f"{command} did not finish in {CHILD_SECONDS} s") from None
    except OSError as error:
        raise GreenMainError(f"cannot run {command}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        reason = (error.stderr or "").strip()
        raise GreenMainError(
            f"{command} failed with status {error.returncode}" + (f": {reason}" if reason else "")
        ) from None
    return completed.stdout


def green_shas(repo: str, branch: str, run: Runner) -> list[str]:
    path = (
        f"repos/{repo}/actions/workflows/pr.yml/runs"
        f"?branch={branch}&event=push&status=success&per_page={GREEN_RUNS_PER_PAGE}"
    )
    answer = run(["gh", "api", path])
    try:
        runs = json.loads(answer)["workflow_runs"]
        if not isinstance(runs, list) or not all(isinstance(item, dict) for item in runs):
            raise TypeError
    except (json.JSONDecodeError, TypeError, KeyError):
        raise GreenMainError("gh api did not return a list of workflow runs") from None
    return [item["head_sha"] for item in runs if is_green_push_run(item, repo=repo, branch=branch)]


def first_parent_history(ref: str, run: Runner) -> list[str]:
    listed = run(git_command(os.curdir, "rev-list", "--first-parent", f"--max-count={FIRST_PARENT_LIMIT}", ref))
    history = listed.split()
    if not history:
        raise GreenMainError(f"git rev-list listed no commits for {ref}")
    return history


def find_newest_green(repo: str, branch: str, run: Runner = run_child) -> str | None:
    return newest_green(first_parent_history(f"origin/{branch}", run), green_shas(repo, branch, run))


def git_is_ancestor(ancestor: str, descendant: str) -> bool:
    """False also when either commit is not in this checkout."""
    try:
        child_process.run(
            git_command(os.curdir, "merge-base", "--is-ancestor", ancestor, descendant),
            timeout_s=CHILD_SECONDS, text=True, check=True, env=clean_git_environment(),
        )
    except subprocess.CalledProcessError:
        return False
    except (subprocess.TimeoutExpired, OSError) as error:
        raise GreenMainError(f"git merge-base could not compare {ancestor} with {descendant}: {error}") from None
    return True


def write_outputs(values: Mapping[str, str]) -> None:
    path = os.environ.get("GITHUB_OUTPUT")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as output:
        for key, value in values.items():
            output.write(f"{key}={value}\n")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.green_main")
    commands = parser.add_subparsers(dest="command", required=True)
    for name, help_text in (
        ("newest", "print main's newest commit whose CI push run passed"),
        ("pick", "decide which commit a dev build builds after its dev gate"),
    ):
        command = commands.add_parser(name, help=help_text)
        command.add_argument("--repo", required=True)
        command.add_argument("--branch", default="main")
        if name == "pick":
            command.add_argument("--gate-result", required=True)
            command.add_argument("--head", required=True)
            command.add_argument("--channel", default="")
    args = parser.parse_args(argv)
    try:
        if args.command == "newest":
            green = find_newest_green(args.repo, args.branch)
            if green is None:
                print(f"no commit in {display(args.branch)}'s newest {FIRST_PARENT_LIMIT} passed CI on push", file=sys.stderr)
            else:
                print(green)
            return 0
        sha, why = pick(
            gate_result=args.gate_result,
            head=args.head,
            find_green=lambda: find_newest_green(args.repo, args.branch),
            channel=args.channel,
            is_ancestor=git_is_ancestor,
        )
        print(why)
        write_outputs({"needed": "true" if sha else "false", "sha": sha or ""})
    except GreenMainError as error:
        show_error("green_main", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
