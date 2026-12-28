"""Decide whether a pull request `labeled`, `unlabeled`, or `edited` event needs
a fresh `pr.yml` run, and post or update one deduped re-run hint comment.

Used by `.github/workflows/pr-retrigger-hint.yml`. Keeping `labeled`,
`unlabeled`, and `edited` out of `.github/workflows/pr.yml` stops same-SHA
cancellations and prevents skipped `CI` check runs; this module tells the
maintainer the exact command when a change actually requires a re-run or
reopen.

Usage:
  python3 -m scripts.pr_label_plan <base> <head> \\
    --action labeled|unlabeled --label NAME --labels L1,L2 [--map MAP]
  python3 -m scripts.pr_label_plan hint --event EVENT_JSON --repo OWNER/NAME \\
    [--map MAP] [--summary-path PATH]
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import sys
from collections.abc import Callable, Iterable

from scripts import child_process, select_checks
from scripts.zig_imports import display

# Labels read directly by pr.yml jobs outside scripts/ci_checks/*.json:
# - `architecture`: switches static's lane check and arch-v2's architecture rules.
# - `size-ok`: checked by arch-v2 only when `architecture` is also present.
ARCH_LABEL = "architecture"
SIZE_OK_LABEL = "size-ok"
WORKFLOW_LABELS = (ARCH_LABEL, SIZE_OK_LABEL)
SELECT_TIMEOUT_SECONDS = 120
GH_TIMEOUT_SECONDS = 30
COMMENT_MARKER = "<!-- fx-pr-retrigger-hint -->"
BOT_LOGIN = "github-actions[bot]"


def select_check_labels(groups_dir: pathlib.Path | None = None) -> tuple[str, ...]:
    """Every label declared in `scripts/ci_checks/*.json`, sorted and unique."""
    folder = select_checks.REPO_ROOT / select_checks.GROUPS if groups_dir is None else groups_dir
    groups = select_checks.read_groups_dir(folder)
    return tuple(sorted({label for group in groups for label in group.labels}))


def trigger_labels(groups_dir: pathlib.Path | None = None) -> tuple[str, ...]:
    """Every label that can change which checks pr.yml runs, sorted and unique."""
    return tuple(sorted({*select_check_labels(groups_dir), *WORKFLOW_LABELS}))


def labels_before_event(current_labels: Iterable[str], action: str, event_label: str) -> list[str]:
    """Reconstruct the PR's label set just before `action` (`labeled`/`unlabeled`)."""
    unique = sorted({label for label in current_labels if label})
    if action == "labeled":
        return [label for label in unique if label != event_label]
    if action == "unlabeled":
        return sorted({*unique, event_label}) if event_label else unique
    raise ValueError(f"unsupported pull_request action {action!r}")


def plan_changed(
    *,
    action: str,
    event_label: str,
    current_labels: Iterable[str],
    known_select_labels: Iterable[str],
    groups_for_labels: Callable[[list[str]], set[str]],
) -> tuple[bool, str]:
    """Return `(changed, reason)` for one `labeled` or `unlabeled` event.

    Pure decision function: invokes `groups_for_labels` only when `event_label`
    is a `select_checks` label on a `labeled` event.
    """
    if action not in ("labeled", "unlabeled"):
        return False, f"action {action!r} is not a label change"
    current = sorted({label for label in current_labels if label})
    if event_label == ARCH_LABEL:
        return True, f"{ARCH_LABEL} label {action} changes static lane and arch-v2 checks"
    if event_label == SIZE_OK_LABEL:
        if ARCH_LABEL in current:
            return True, f"{SIZE_OK_LABEL} label {action} on an {ARCH_LABEL} PR"
        return False, f"{SIZE_OK_LABEL} has no effect without {ARCH_LABEL}"
    select_set = set(known_select_labels)
    if event_label not in select_set:
        return False, f"label {event_label!r} does not affect check selection"
    if action == "unlabeled":
        return False, f"removing opt-in label {event_label!r} adds no checks"
    before_labels = labels_before_event(current, action, event_label)
    before_groups = groups_for_labels(before_labels)
    after_groups = groups_for_labels(current)
    added = sorted(after_groups - before_groups)
    if added:
        return True, f"adding {event_label!r} adds groups: {', '.join(added)}"
    return False, f"adding {event_label!r} adds no new groups (already selected)"


def _rerun_section(pr_number: int, repo: str, latest_run: dict[str, object] | None) -> str:
    reopen = f"gh pr close {pr_number} -R {repo} && gh pr reopen {pr_number} -R {repo}"
    if latest_run is None or not latest_run.get("id"):
        return f"Start a `PR` run by closing and reopening the PR:\n\n```sh\n{reopen}\n```"
    run_id = latest_run["id"]
    status = str(latest_run.get("status") or "")
    if status == "completed":
        return f"Re-run `PR` to apply this change:\n\n```sh\ngh run rerun {run_id} -R {repo}\n```"
    return (
        f"`PR` run `{run_id}` is currently `{status or 'active'}`. Once it finishes, re-run it:\n\n"
        f"```sh\ngh run rerun {run_id} -R {repo}\n```\n\n"
        f"Or start a fresh run now:\n\n```sh\n{reopen}\n```"
    )


def hint_for_event(
    *,
    action: str,
    event_label: str,
    current_labels: Iterable[str],
    base_ref: str,
    base_changed: bool,
    pr_number: int,
    repo: str,
    head_sha: str,
    latest_run: dict[str, object] | None,
    known_select_labels: Iterable[str],
    groups_for_labels: Callable[[list[str]], set[str]],
) -> tuple[str | None, str]:
    """Return `(comment_markdown_or_None, reason)` for a `pull_request` event.

    Pure decision function. Returns None when no re-run or reopen is needed.
    """
    short_sha = head_sha[:10] if head_sha else "HEAD"
    if base_ref != "main":
        return None, f"base branch is {base_ref!r}, not 'main'"

    current = sorted({label for label in current_labels if label})
    if action == "edited":
        if base_changed:
            reopen = f"gh pr close {pr_number} -R {repo} && gh pr reopen {pr_number} -R {repo}"
            body = (
                f"{COMMENT_MARKER}\n"
                f"Base branch changed to `main` on `{short_sha}`. `pr.yml` does not auto-run on `edited` events, "
                f"and `gh run rerun` reuses the previous merge commit.\n\n"
                f"Start a fresh `CI` run against `main` by pushing a commit or closing and reopening the PR:\n\n"
                f"```sh\n{reopen}\n```"
            )
            return body, "base branch changed to main"
        if ARCH_LABEL in current:
            body = (
                f"{COMMENT_MARKER}\n"
                f"PR text changed on `{short_sha}` with the `{ARCH_LABEL}` label set. `pr.yml` does not auto-run on "
                f"`edited` events, and `arch-v2` reads live PR text on re-run.\n\n"
                f"{_rerun_section(pr_number, repo, latest_run)}"
            )
            return body, f"PR text edited with {ARCH_LABEL} label"
        return None, "title/body edit on non-architecture PR needs no re-run"

    if action in ("labeled", "unlabeled"):
        changed, reason = plan_changed(
            action=action,
            event_label=event_label,
            current_labels=current,
            known_select_labels=known_select_labels,
            groups_for_labels=groups_for_labels,
        )
        if not changed:
            return None, reason
        body = (
            f"{COMMENT_MARKER}\n"
            f"Label update ({reason}) on `{short_sha}` changes which checks `pr.yml` runs. `pr.yml` does not "
            f"auto-run on label events, and reads live PR labels on re-run.\n\n"
            f"{_rerun_section(pr_number, repo, latest_run)}"
        )
        return body, reason

    return None, f"action {action!r} needs no re-run hint"


def _is_permission_error(stderr: str) -> bool:
    lower = stderr.lower()
    return (
        "403" in lower
        or "resource not accessible by integration" in lower
        or "must have push access" in lower
        or "not permitted" in lower
    )


def upsert_comment(
    *,
    repo: str,
    pr_number: int,
    body: str,
    is_fork: bool,
    gh: Callable[[list[str], str | None], tuple[int, str, str]],
    summary_path: pathlib.Path | None = None,
) -> tuple[str, int | None]:
    """Post or update the single marker comment, degrading quietly on forks/403."""
    if summary_path is not None:
        with summary_path.open("a", encoding="utf-8") as handle:
            handle.write(f"## PR re-run hint\n\n{body}\n")

    if is_fork:
        print("::notice::Fork pull request token is read-only; wrote PR re-run hint to the job summary instead of commenting.")
        return "fork-summary", None

    code, stdout, stderr = gh(
        ["api", "--paginate", f"repos/{repo}/issues/{pr_number}/comments", "--jq", ".[] | {id, body, user: .user.login}"],
        None,
    )
    if code != 0:
        if _is_permission_error(stderr):
            print("::notice::Token cannot read PR comments (HTTP 403); wrote PR re-run hint to the job summary instead.")
            return "readonly-summary", None
        raise select_checks.SelectError(f"failed to list hint comments: {stderr.strip() or f'exit {code}'}")

    existing_id: int | None = None
    if stdout.strip():
        for line in stdout.splitlines():
            line = line.strip()
            if not line:
                continue
            item = json.loads(line)
            if item.get("user") == BOT_LOGIN and COMMENT_MARKER in str(item.get("body") or ""):
                existing_id = int(item["id"])
                break

    payload = json.dumps({"body": body})
    if existing_id is not None:
        code, stdout, stderr = gh(["api", "-X", "PATCH", f"repos/{repo}/issues/comments/{existing_id}", "--input", "-"], payload)
        outcome_name, error_verb = "updated", "update"
    else:
        code, stdout, stderr = gh(["api", "-X", "POST", f"repos/{repo}/issues/{pr_number}/comments", "--input", "-"], payload)
        outcome_name, error_verb = "created", "create"

    if code != 0:
        if _is_permission_error(stderr):
            print("::notice::Token cannot write PR comments (HTTP 403); wrote PR re-run hint to the job summary instead.")
            return "readonly-summary", None
        raise select_checks.SelectError(f"failed to {error_verb} hint comment: {stderr.strip() or f'exit {code}'}")

    created_id = existing_id
    if stdout.strip():
        try:
            created_id = int(json.loads(stdout)["id"])
        except (ValueError, KeyError, TypeError):
            pass
    return outcome_name, created_id


def _run_gh(args: list[str], stdin: str | None) -> tuple[int, str, str]:
    result = child_process.run(
        ["gh", *args],
        cwd=select_checks.REPO_ROOT,
        input=stdin.encode("utf-8") if stdin is not None else None,
        timeout_s=GH_TIMEOUT_SECONDS,
    )
    return result.returncode, result.stdout.decode("utf-8", "replace"), result.stderr.decode("utf-8", "replace")


def _latest_pr_run(repo: str, head_sha: str, gh: Callable[[list[str], str | None], tuple[int, str, str]]) -> dict[str, object] | None:
    if not head_sha:
        return None
    code, stdout, _ = gh(
        ["api", f"repos/{repo}/actions/workflows/pr.yml/runs?event=pull_request&head_sha={head_sha}&per_page=10"],
        None,
    )
    if code != 0 or not stdout.strip():
        return None
    try:
        data = json.loads(stdout)
    except ValueError:
        return None
    runs = data.get("workflow_runs")
    if not isinstance(runs, list):
        return None
    for run in runs:
        if isinstance(run, dict) and run.get("conclusion") != "cancelled":
            return {"id": run.get("id"), "status": run.get("status")}
    return {"id": runs[0].get("id"), "status": runs[0].get("status")} if runs and isinstance(runs[0], dict) else None


def _run_select_checks(base: str, head: str, map_path: pathlib.Path | None, labels: list[str]) -> set[str]:
    argv = [sys.executable, "-m", "scripts.select_checks", base, head]
    if map_path is not None and map_path.is_file():
        argv += ["--map", str(map_path)]
    argv += ["--labels", ",".join(labels)]
    result = child_process.run(argv, cwd=select_checks.REPO_ROOT, timeout_s=SELECT_TIMEOUT_SECONDS)
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", "replace").strip() or f"exit {result.returncode}"
        raise select_checks.SelectError(f"select_checks failed: {detail}")
    data = json.loads(result.stdout.decode("utf-8"))
    groups = data.get("groups")
    if not isinstance(groups, dict) or not all(isinstance(name, str) for name in groups):
        raise select_checks.SelectError("select_checks returned malformed groups")
    return set(groups)


def _hint_main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="pr_label_plan hint", description="Post a PR re-run hint when needed.")
    parser.add_argument("--event", type=pathlib.Path, required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--map", type=pathlib.Path)
    parser.add_argument("--summary-path", type=pathlib.Path)
    parser.add_argument("--groups-dir", type=pathlib.Path, default=select_checks.REPO_ROOT / select_checks.GROUPS)
    options = parser.parse_args(argv)
    try:
        event = json.loads(options.event.read_text(encoding="utf-8"))
        pull = event.get("pull_request") or {}
        if pull.get("state") != "open":
            print(json.dumps({"commented": False, "reason": "pull request is not open"}))
            return 0
        action = str(event.get("action") or "")
        event_label = str((event.get("label") or {}).get("name") or "")
        current_labels = [str(item.get("name") or "") for item in pull.get("labels", []) if isinstance(item, dict)]
        base = pull.get("base") or {}
        head = pull.get("head") or {}
        base_ref = str(base.get("ref") or "")
        base_sha = str(base.get("sha") or "")
        head_sha = str(head.get("sha") or "")
        head_repo = str((head.get("repo") or {}).get("full_name") or "")
        pr_number = int(pull["number"])
        changes = event.get("changes") or {}
        base_changed = isinstance(changes, dict) and changes.get("base") is not None
        known = select_check_labels(options.groups_dir)
        latest_run = _latest_pr_run(options.repo, head_sha, _run_gh) if base_ref == "main" and not base_changed else None
        body, reason = hint_for_event(
            action=action,
            event_label=event_label,
            current_labels=current_labels,
            base_ref=base_ref,
            base_changed=base_changed,
            pr_number=pr_number,
            repo=options.repo,
            head_sha=head_sha,
            latest_run=latest_run,
            known_select_labels=known,
            groups_for_labels=lambda labels: _run_select_checks(base_sha, head_sha, options.map, labels),
        )
        if body is None:
            print(json.dumps({"commented": False, "reason": reason}))
            return 0
        summary = options.summary_path
        if summary is None and os.environ.get("GITHUB_STEP_SUMMARY"):
            summary = pathlib.Path(os.environ["GITHUB_STEP_SUMMARY"])
        outcome, comment_id = upsert_comment(
            repo=options.repo,
            pr_number=pr_number,
            body=body,
            is_fork=(head_repo != options.repo),
            gh=_run_gh,
            summary_path=summary,
        )
        print(json.dumps({"commented": outcome in ("created", "updated"), "outcome": outcome, "comment_id": comment_id, "reason": reason}))
        return 0
    except (select_checks.SelectError, OSError, ValueError, KeyError, TypeError) as error:
        print(display(f"pr_label_plan: {error}"), file=sys.stderr)
        return 1


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "hint":
        return _hint_main(argv[2:])
    parser = argparse.ArgumentParser(prog="pr_label_plan", description="Check whether a PR label event changes the pr.yml plan.")
    parser.add_argument("base")
    parser.add_argument("head")
    parser.add_argument("--action", required=True, choices=("labeled", "unlabeled"))
    parser.add_argument("--label", required=True)
    parser.add_argument("--labels", default="")
    parser.add_argument("--map", type=pathlib.Path)
    parser.add_argument("--groups-dir", type=pathlib.Path, default=select_checks.REPO_ROOT / select_checks.GROUPS)
    options = parser.parse_args(argv[1:])
    try:
        known = select_check_labels(options.groups_dir)
        current = [label for label in options.labels.split(",") if label]
        changed, reason = plan_changed(
            action=options.action,
            event_label=options.label,
            current_labels=current,
            known_select_labels=known,
            groups_for_labels=lambda labels: _run_select_checks(options.base, options.head, options.map, labels),
        )
    except (select_checks.SelectError, OSError, ValueError, KeyError) as error:
        print(display(f"pr_label_plan: {error}"), file=sys.stderr)
        return 1
    print(json.dumps({"changed": changed, "reason": reason}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
