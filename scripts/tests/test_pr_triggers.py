"""Regression tests for Option A PR trigger hygiene, live PR label/body reads
on manual re-runs, `pr-retrigger-hint.yml` comment behavior, and the quiet-hours
macOS E2E nightly cron."""

from __future__ import annotations

import json
import os
import pathlib
import re
import stat
import subprocess
import tempfile
import unittest

from scripts import ci_check_inventory, pr_label_plan
from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.test_detect_macos_need import MacosWorkflowConcurrencyTests, _workflow_triggers
from scripts.tests.test_pgso_concurrency import concurrency
from scripts.tests.workflow_text import WORKFLOWS, trigger_blocks, workflow_job

PR_YML = WORKFLOWS / "pr.yml"
HINT_YML = WORKFLOWS / "pr-retrigger-hint.yml"
NIGHTLY_YML = WORKFLOWS / "nightly.yml"

_FROM_JSON_LIST = re.compile(r"fromJSON\('(\[[^\]]*\])'\)")


def _embedded_label_lists(text: str) -> list[list[str]]:
    return [json.loads(match.group(1)) for match in _FROM_JSON_LIST.finditer(text)]


def _step_run(workflow: str, step_name: str) -> str:
    matches = [step["run"] for step in ci_check_inventory.inventory(workflow)["steps"] if step["step"] == step_name]
    if len(matches) != 1:
        raise AssertionError(f"expected 1 step named {step_name!r}, found {len(matches)}")
    return matches[0]


def _write_fake_gh(bin_dir: pathlib.Path, script_body: str) -> None:
    gh_path = bin_dir / "gh"
    gh_path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + script_body, encoding="utf-8")
    gh_path.chmod(gh_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class PrTriggerHygieneTests(unittest.TestCase):
    def test_pr_yml_triggers_only_on_code_events_into_main(self) -> None:
        text = PR_YML.read_text(encoding="utf-8")
        triggers = _workflow_triggers(text)
        self.assertEqual({"opened", "synchronize", "reopened"}, triggers["pull_request"])
        self.assertIn("push", triggers)
        self.assertIn("merge_group", triggers)
        self.assertNotIn("workflow_call", triggers)
        pr_block = trigger_blocks(text)["pull_request"]
        self.assertIn("branches: [main]", pr_block)
        group, cancel = concurrency(text)
        self.assertEqual("pr-${{ github.ref }}", group)
        self.assertEqual("${{ github.event_name != 'push' }}", cancel)

    def test_old_split_workflows_are_removed_and_hint_has_no_ci_check(self) -> None:
        self.assertFalse((WORKFLOWS / "pr-label.yml").exists())
        self.assertFalse((WORKFLOWS / "arch-v2-text.yml").exists())
        text = HINT_YML.read_text(encoding="utf-8")
        triggers = _workflow_triggers(text)
        self.assertEqual({"pull_request": {"labeled", "unlabeled", "edited"}}, triggers)
        self.assertNotIn("name: CI", text)
        self.assertNotIn("uses: ./.github/workflows/pr.yml", text)
        self.assertNotIn("pull_request_target", text)

    def test_hint_allowlists_stay_in_sync_with_ci_checks_and_workflow_labels(self) -> None:
        text = HINT_YML.read_text(encoding="utf-8")
        expected = list(pr_label_plan.trigger_labels())
        self.assertIn("macos", expected)
        self.assertIn("ci:macos", expected)
        self.assertIn("architecture", expected)
        self.assertIn("size-ok", expected)
        lists = _embedded_label_lists(text)
        self.assertEqual(2, len(lists), "concurrency.group and hint.if must both embed the allowlist")
        for embedded in lists:
            self.assertEqual(expected, embedded)

    def test_event_table_routing_and_concurrency_isolation(self) -> None:
        pr_text = PR_YML.read_text(encoding="utf-8")
        hint_text = HINT_YML.read_text(encoding="utf-8")
        pr_types = _workflow_triggers(pr_text)["pull_request"]
        hint_types = _workflow_triggers(hint_text)["pull_request"]
        hint_group_expr, hint_cancel = concurrency(hint_text)
        self.assertEqual("true", hint_cancel)
        hint_if = next(
            line.strip()[len("if:") :].strip()
            for line in workflow_job(hint_text, "hint").splitlines()
            if line.startswith("    if:")
        )

        # (event_name, action, label, labels, state, changes_base, pr_runs, hint_job_runs, shared_hint_group)
        table = [
            ("opened", "opened", None, [], "open", None, True, False, False),
            ("synchronize", "synchronize", None, [], "open", None, True, False, False),
            ("reopened", "reopened", None, [], "open", None, True, False, False),
            ("labeled type: bug", "labeled", "type: bug", ["type: bug"], "open", None, False, False, False),
            ("labeled ci:size-growth", "labeled", "ci:size-growth", ["ci:size-growth"], "open", None, False, False, False),
            ("labeled ci:macos", "labeled", "ci:macos", ["ci:macos"], "open", None, False, True, True),
            ("unlabeled ci:macos", "unlabeled", "ci:macos", [], "open", None, False, False, False),
            ("unlabeled architecture", "unlabeled", "architecture", [], "open", None, False, True, True),
            ("edited body (normal PR)", "edited", None, ["type: bug"], "open", None, False, False, False),
            ("edited body (architecture PR)", "edited", None, ["architecture"], "open", None, False, True, True),
            ("edited base_ref_changed", "edited", None, [], "open", {"ref": {"from": "feat"}}, False, True, True),
            ("labeled ci:macos on closed PR", "labeled", "ci:macos", ["ci:macos"], "closed", None, False, False, True),
        ]

        for name, action, label, labels, state, changes_base, want_pr, want_hint, want_shared_group in table:
            with self.subTest(event=name):
                self.assertEqual(want_pr, action in pr_types)
                case = {
                    "event_name": "pull_request",
                    "action": action,
                    "label": label,
                    "labels": labels,
                    "state": state,
                    "changes_base": changes_base,
                    "pr_number": "42",
                    "ref": "refs/pull/42/merge",
                    "run_id": "5555",
                    "head_repo": "vercel-labs/fx",
                    "repository": "vercel-labs/fx",
                }
                if action in hint_types:
                    got_hint = MacosWorkflowConcurrencyTests._eval_job_if(hint_if, case)
                    self.assertEqual(want_hint, got_hint)
                    got_group = MacosWorkflowConcurrencyTests._eval_gha_value(hint_group_expr, case)
                    if want_shared_group:
                        self.assertEqual("pr-hint-42", got_group)
                    else:
                        self.assertEqual("pr-hint-ignore-5555", got_group)
                    self.assertNotEqual("pr-refs/pull/42/merge", got_group)
                else:
                    self.assertFalse(want_hint)

    def test_nightly_macos_e2e_cron_avoids_us_workday_and_other_macos_crons(self) -> None:
        text = NIGHTLY_YML.read_text(encoding="utf-8")
        self.assertNotIn("17 1,4,19 * * *", text)
        self.assertIn('cron: "17 1,4,9 * * *"', text)
        self.assertEqual(2, text.count("github.event.schedule == '17 1,4,9 * * *'"))


class LiveRerunReadTests(unittest.TestCase):
    def test_plan_rerun_reads_live_ci_macos_label_even_when_event_payload_is_stale(self) -> None:
        # Execute the real `Choose the checks` step script from pr.yml with a
        # frozen empty PR_LABELS (as on a GitHub re-run) while live `gh api`
        # returns `ci:macos`. Verify `select_checks` selects `macos`.
        repo_root = pathlib.Path(__file__).resolve().parents[2]
        step_script = _step_run(PR_YML.read_text(encoding="utf-8"), "Choose the checks")
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo_root, text=True).strip()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            _write_fake_gh(
                bin_dir,
                'if [[ "$*" == *"issues/42/labels"* ]]; then\n'
                '  printf "type: bug\\nci:macos\\n"\n'
                '  exit 0\n'
                'fi\n'
                'echo "unexpected gh call: $*" >&2; exit 2\n',
            )
            runner_temp = root / "runner-temp"
            (runner_temp / "map").mkdir(parents=True)
            gh_output = root / "github-output.txt"
            gh_summary = root / "github-summary.md"
            gh_output.write_text("", encoding="utf-8")
            gh_summary.write_text("", encoding="utf-8")
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_OUTPUT": str(gh_output),
                "GITHUB_STEP_SUMMARY": str(gh_summary),
                "GITHUB_REPOSITORY": "vercel-labs/fx",
                "EVENT_NAME": "pull_request",
                "PR_NUMBER": "42",
                "BASE_SHA": head,
                "HEAD_SHA": head,
                # Frozen event payload from initial PR open had no labels.
                "PR_LABELS": "",
            }
            done = subprocess.run(
                ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step_script],
                cwd=repo_root,
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(0, done.returncode, done.stdout + done.stderr)
            plan = json.loads((runner_temp / "plan.json").read_text(encoding="utf-8"))
            self.assertIn("macos", plan["groups"])
            self.assertIn("macos-sdk-native", plan["groups"])
            self.assertIn("the pull request has the label ci:macos", plan["groups"]["macos"])

    def test_static_lane_step_reads_live_architecture_label_on_rerun(self) -> None:
        step_script = _step_run(PR_YML.read_text(encoding="utf-8"), "Check the architecture lane")
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            _write_fake_gh(
                bin_dir,
                'if [[ "$*" == *"issues/42/labels"* ]]; then\n'
                '  printf "architecture\\n"\n'
                '  exit 0\n'
                'fi\n'
                'echo "unexpected gh call: $*" >&2; exit 2\n',
            )
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "GITHUB_REPOSITORY": "vercel-labs/fx",
                "PR_NUMBER": "42",
                "RUNNER_TEMP": str(root),
                "GITHUB_SHA": "0" * 40,
            }
            done = subprocess.run(
                ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step_script],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(0, done.returncode, done.stdout + done.stderr)
            self.assertIn("Skipping architecture lane check", done.stdout)

    def test_arch_v2_step_refreshes_live_body_and_labels_on_rerun(self) -> None:
        step_script = _step_run(PR_YML.read_text(encoding="utf-8"), "Run the arch-v2 checks")
        self.assertIn('gh api "repos/$GITHUB_REPOSITORY/pulls/$PR_NUMBER"', step_script)
        self.assertIn('pull["body"] = live.get("body")', step_script)
        self.assertIn('pull["labels"] = live.get("labels", [])', step_script)
        self.assertIn('--event "$event_path"', step_script)


class PrLabelPlanAndHintTests(unittest.TestCase):
    KNOWN = pr_label_plan.select_check_labels()

    def test_non_plan_labels_never_trigger_or_call_selector(self) -> None:
        called = False

        def fail_if_called(labels: list[str]) -> set[str]:
            nonlocal called
            called = True
            return set()

        for label in ("type: bug", "type: improvement", "type: maintenance", "type: security", "ci:size-growth"):
            for action in ("labeled", "unlabeled"):
                with self.subTest(action=action, label=label):
                    changed, _ = pr_label_plan.plan_changed(
                        action=action,
                        event_label=label,
                        current_labels=[label] if action == "labeled" else [],
                        known_select_labels=self.KNOWN,
                        groups_for_labels=fail_if_called,
                    )
                    self.assertFalse(changed)
                    self.assertFalse(called)

    def test_redundant_opt_in_label_does_not_trigger(self) -> None:
        # Changed files already selected macos before ci:macos was added.
        changed, reason = pr_label_plan.plan_changed(
            action="labeled",
            event_label="ci:macos",
            current_labels=["type: bug", "ci:macos"],
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: {"e2e", "macos", "macos-sdk-native"},
        )
        self.assertFalse(changed)
        self.assertIn("no new groups", reason)

    def test_opt_in_label_that_adds_a_group_produces_rerun_hint(self) -> None:
        def groups_for(labels: list[str]) -> set[str]:
            base = {"e2e"}
            if "ci:macos" in labels or "macos" in labels:
                base |= {"macos", "macos-sdk-native"}
            return base

        body, reason = pr_label_plan.hint_for_event(
            action="labeled",
            event_label="ci:macos",
            current_labels=["type: maintenance", "ci:macos"],
            base_ref="main",
            base_changed=False,
            pr_number=42,
            repo="vercel-labs/fx",
            head_sha="abcdef1234567890",
            latest_run={"id": 98765, "status": "completed"},
            known_select_labels=self.KNOWN,
            groups_for_labels=groups_for,
        )
        self.assertIsNotNone(body)
        assert body is not None
        self.assertIn(pr_label_plan.COMMENT_MARKER, body)
        self.assertIn("gh run rerun 98765 -R vercel-labs/fx", body)
        self.assertIn("macos", reason)

    def test_base_ref_changed_to_main_produces_reopen_hint_not_rerun(self) -> None:
        body, reason = pr_label_plan.hint_for_event(
            action="edited",
            event_label="",
            current_labels=[],
            base_ref="main",
            base_changed=True,
            pr_number=42,
            repo="vercel-labs/fx",
            head_sha="abcdef1234567890",
            latest_run={"id": 98765, "status": "completed"},
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: set(),
        )
        self.assertIsNotNone(body)
        assert body is not None
        self.assertIn("Base branch changed to `main`", body)
        self.assertIn("gh pr close 42 -R vercel-labs/fx && gh pr reopen 42 -R vercel-labs/fx", body)
        self.assertEqual("base branch changed to main", reason)

    def test_non_main_base_produces_no_hint(self) -> None:
        body, _ = pr_label_plan.hint_for_event(
            action="edited",
            event_label="",
            current_labels=["architecture"],
            base_ref="feature-base",
            base_changed=True,
            pr_number=42,
            repo="vercel-labs/fx",
            head_sha="abcdef1234567890",
            latest_run=None,
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: set(),
        )
        self.assertIsNone(body)

    def test_architecture_text_edit_produces_rerun_hint(self) -> None:
        body, _ = pr_label_plan.hint_for_event(
            action="edited",
            event_label="",
            current_labels=["architecture"],
            base_ref="main",
            base_changed=False,
            pr_number=42,
            repo="vercel-labs/fx",
            head_sha="abcdef1234567890",
            latest_run={"id": 111222, "status": "completed"},
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: set(),
        )
        self.assertIsNotNone(body)
        assert body is not None
        self.assertIn("gh run rerun 111222 -R vercel-labs/fx", body)

    def test_upsert_comment_dedupes_only_bot_marker_comment(self) -> None:
        calls: list[tuple[list[str], str | None]] = []

        def fake_gh(args: list[str], stdin: str | None) -> tuple[int, str, str]:
            calls.append((args, stdin))
            if "issues/42/comments" in " ".join(args) and "-X" not in args:
                line1 = json.dumps({"id": 10, "body": f"{pr_label_plan.COMMENT_MARKER}\nuser decoy", "user": "someone-else"})
                line2 = json.dumps({"id": 77, "body": f"{pr_label_plan.COMMENT_MARKER}\nold text", "user": "github-actions[bot]"})
                return 0, f"{line1}\n{line2}\n", ""
            return 0, json.dumps({"id": 77}), ""

        outcome, cid = pr_label_plan.upsert_comment(
            repo="vercel-labs/fx",
            pr_number=42,
            body=f"{pr_label_plan.COMMENT_MARKER}\nnew text",
            is_fork=False,
            gh=fake_gh,
        )
        self.assertEqual(("updated", 77), (outcome, cid))
        self.assertEqual(2, len(calls))
        self.assertIn("PATCH", calls[1][0])
        self.assertIn("repos/vercel-labs/fx/issues/comments/77", calls[1][0])

    def test_upsert_comment_list_failure_never_posts_duplicate(self) -> None:
        from scripts import select_checks

        calls_500: list[list[str]] = []

        def fail_500(args: list[str], stdin: str | None) -> tuple[int, str, str]:
            calls_500.append(args)
            return 1, "", "gh: HTTP 500 Internal Server Error"

        with self.assertRaisesRegex(select_checks.SelectError, "failed to list hint comments"):
            pr_label_plan.upsert_comment(
                repo="vercel-labs/fx",
                pr_number=42,
                body=f"{pr_label_plan.COMMENT_MARKER}\nhint",
                is_fork=False,
                gh=fail_500,
            )
        self.assertEqual(1, len(calls_500))

        calls_403: list[list[str]] = []

        def fail_403(args: list[str], stdin: str | None) -> tuple[int, str, str]:
            calls_403.append(args)
            return 1, "", "gh: Resource not accessible by integration (HTTP 403)"

        with tempfile.TemporaryDirectory() as tmp:
            summary = pathlib.Path(tmp) / "summary.md"
            outcome, cid = pr_label_plan.upsert_comment(
                repo="vercel-labs/fx",
                pr_number=42,
                body=f"{pr_label_plan.COMMENT_MARKER}\nhint 403",
                is_fork=False,
                gh=fail_403,
                summary_path=summary,
            )
            self.assertEqual(("readonly-summary", None), (outcome, cid))
            self.assertEqual(1, len(calls_403))
            self.assertIn("hint 403", summary.read_text(encoding="utf-8"))

        def fail_post_500(args: list[str], stdin: str | None) -> tuple[int, str, str]:
            if "-X" in args:
                return 1, "", "gh: HTTP 500"
            return 0, "", ""

        with self.assertRaisesRegex(select_checks.SelectError, "failed to create hint comment"):
            pr_label_plan.upsert_comment(
                repo="vercel-labs/fx",
                pr_number=42,
                body=f"{pr_label_plan.COMMENT_MARKER}\nhint",
                is_fork=False,
                gh=fail_post_500,
            )

    def test_upsert_comment_degrades_quietly_on_fork_and_403(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            summary = pathlib.Path(tmp) / "summary.md"
            calls: list[list[str]] = []
            outcome, cid = pr_label_plan.upsert_comment(
                repo="vercel-labs/fx",
                pr_number=42,
                body=f"{pr_label_plan.COMMENT_MARKER}\nhint text",
                is_fork=True,
                gh=lambda args, stdin: (calls.append(args) or (0, "", "")),
                summary_path=summary,
            )
            self.assertEqual(("fork-summary", None), (outcome, cid))
            self.assertEqual([], calls)
            self.assertIn("hint text", summary.read_text(encoding="utf-8"))

            summary2 = pathlib.Path(tmp) / "summary2.md"

            def deny_post(args: list[str], stdin: str | None) -> tuple[int, str, str]:
                if "-X" in args:
                    return 1, "", "gh: Resource not accessible by integration (HTTP 403)"
                return 0, "", ""

            outcome2, cid2 = pr_label_plan.upsert_comment(
                repo="vercel-labs/fx",
                pr_number=42,
                body=f"{pr_label_plan.COMMENT_MARKER}\nhint 403",
                is_fork=False,
                gh=deny_post,
                summary_path=summary2,
            )
            self.assertEqual(("readonly-summary", None), (outcome2, cid2))
            self.assertIn("hint 403", summary2.read_text(encoding="utf-8"))

    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_pr_triggers"), "pr.yml must run this test")


if __name__ == "__main__":
    unittest.main()
