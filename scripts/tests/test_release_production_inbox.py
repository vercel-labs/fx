"""Production release drafts: their identity, name, and wait."""

from __future__ import annotations

import hashlib
import os
import unittest
from unittest import mock

REPOSITORY = "vercel-labs/fx"
RELEASE_REF = f"{REPOSITORY}/.github/workflows/release.yml@refs/heads/main"
DRY_RUN_REF = f"{REPOSITORY}/.github/workflows/release-dry-run.yml@refs/heads/main"


def identity(**overrides: str) -> dict[str, str]:
    env = {
        "GITHUB_REPOSITORY": REPOSITORY,
        "GITHUB_SHA": "a" * 40,
        "GITHUB_RUN_ID": "5176",
        "GITHUB_RUN_ATTEMPT": "1",
        "GITHUB_REF": "refs/heads/main",
        "GITHUB_EVENT_NAME": "push",
        "GITHUB_WORKFLOW_REF": RELEASE_REF,
    }
    env.update(overrides)
    return env


class ReleaseDraftIdentityTests(unittest.TestCase):
    def setUp(self) -> None:
        from scripts import release_inbox

        self.inbox = release_inbox

    def current(self, **overrides: str):
        with mock.patch.dict(os.environ, identity(**overrides), clear=True):
            return self.inbox.Draft.current()

    def meta(self, name: str, draft_id: int = 77) -> dict:
        return {
            "id": draft_id,
            "name": name,
            "tag_name": name,
            "target_commitish": "a" * 40,
            "author": {"login": "github-actions[bot]"},
            "draft": True,
            "prerelease": False,
            "assets": [
                {"id": index, "name": asset, "digest": "sha256:" + hashlib.sha256(b"ok").hexdigest(),
                 "state": "uploaded", "size": 2}
                for index, asset in enumerate(sorted(self.inbox.ASSET_NAMES), 1)
            ],
        }

    def test_a_push_to_main_of_the_release_workflow_stages_a_release_draft(self) -> None:
        draft = self.current()

        self.assertEqual("fx-staging-release-5176-1", draft.name)
        self.assertEqual("release", draft.mode)
        self.assertEqual("a" * 40, draft.sha)
        self.assertEqual(5 * 60 * 60, draft.wait_seconds)

    def test_the_dry_run_keeps_its_name_mode_and_three_hour_wait(self) -> None:
        draft = self.current(GITHUB_WORKFLOW_REF=DRY_RUN_REF, GITHUB_EVENT_NAME="workflow_dispatch")

        self.assertEqual("fx-staging-dry-run-5176-1", draft.name)
        self.assertEqual("dry-run", draft.mode)
        self.assertEqual(3 * 60 * 60, draft.wait_seconds)

    def test_a_release_draft_comes_only_from_a_push_to_main_on_the_first_attempt(self) -> None:
        cases = (
            {"GITHUB_EVENT_NAME": "workflow_dispatch"},
            {"GITHUB_RUN_ATTEMPT": "2"},
            {"GITHUB_RUN_ATTEMPT": "0"},
            {"GITHUB_REF": "refs/heads/feature"},
            {"GITHUB_REPOSITORY": "other/fx"},
            {"GITHUB_RUN_ID": "../5176"},
            {"GITHUB_SHA": "bad"},
            {"GITHUB_WORKFLOW_REF": f"{REPOSITORY}/.github/workflows/release.yml@refs/heads/feature"},
            {"GITHUB_WORKFLOW_REF": f"{REPOSITORY}/.github/workflows/release-other.yml@refs/heads/main"},
        )
        for overrides in cases:
            with self.subTest(overrides=overrides), self.assertRaises(ValueError):
                self.current(**overrides)

    def test_the_dry_run_still_needs_its_own_dispatch(self) -> None:
        with self.assertRaises(ValueError):
            self.current(GITHUB_WORKFLOW_REF=DRY_RUN_REF, GITHUB_EVENT_NAME="push")

    def test_a_release_run_cannot_accept_a_dry_run_draft(self) -> None:
        draft = self.current()

        with self.assertRaisesRegex(ValueError, "wrong staging draft"):
            draft.validate(self.meta("fx-staging-dry-run-5176-1"), 77)

    def test_a_release_run_accepts_its_own_complete_draft(self) -> None:
        draft = self.current()

        assets = draft.validate(self.meta("fx-staging-release-5176-1"), 77)

        self.assertEqual(self.inbox.ASSET_NAMES, set(assets))

    def test_a_published_draft_is_refused_in_both_modes(self) -> None:
        release = self.current()
        dry_run = self.current(GITHUB_WORKFLOW_REF=DRY_RUN_REF, GITHUB_EVENT_NAME="workflow_dispatch")
        for draft in (release, dry_run):
            with self.subTest(name=draft.name):
                published = self.meta(draft.name) | {"published_at": "2026-12-18T17:00:00Z"}
                with self.assertRaisesRegex(ValueError, "already published"):
                    draft.validate(published, 77)
                unpublished = self.meta(draft.name) | {"published_at": None}
                self.assertEqual(self.inbox.ASSET_NAMES, set(draft.validate(unpublished, 77)))


if __name__ == "__main__":
    unittest.main()
