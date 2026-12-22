"""Decide whether a pull request `labeled` or `unlabeled` event changes which
checks `pr.yml` runs.

Used by `.github/workflows/pr-label.yml` so label events that do not change the
check plan (such as `type:*` labels, or adding `ci:macos` when changed files
already select the `macos` group) never cancel or restart a full run.

Usage:
  python3 -m scripts.pr_label_plan <base> <head> \\
    --action labeled|unlabeled --label NAME --labels L1,L2 [--map MAP]
"""

from __future__ import annotations

import argparse
import json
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
    return set(data["groups"])


def main(argv: list[str]) -> int:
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
