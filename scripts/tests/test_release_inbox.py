"""Keep release uploads separate from manual rehearsals on main."""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts.tests.workflow_text import WORKFLOWS, read_workflow, workflow_job

RELEASE_DRAFT_PATH = WORKFLOWS.parent / "release-draft" / "release.yml"


class HostedReleaseWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.release_text = (WORKFLOWS / "release.yml").read_text()
        self.jobs = read_workflow(self.release_text)["jobs"]
        self.draft_text = RELEASE_DRAFT_PATH.read_text()

    def test_release_workflow_builds_all_targets_on_github_with_no_external_path(self):
        for forbidden in (
            "FX_EXTERNAL_BUILDS",
            "stage-external",
            "receive-linux-x86_64",
            "receive-macos-arm64",
            "receive-release-pgso",
            "release-inbox",
            "FX_RELEASE_INBOX_SIGNERS",
            "release_artifact",
            "scripts.release_inbox",
            "scripts.release_handoff",
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.release_text)

        self.assertNotIn("external", self.jobs["check-version"]["outputs"])
        for job_name, pgso_workflow in (
            ("build-linux-aarch64", "./.github/workflows/pgso-linux-arm64.yml"),
            ("build-linux-x86_64", "./.github/workflows/pgso-linux-x86_64.yml"),
            ("build-macos-arm64", "./.github/workflows/pgso-macos-arm64.yml"),
        ):
            with self.subTest(job=job_name):
                job = self.jobs[job_name]
                self.assertEqual(job["needs"], "check-version")
                self.assertEqual(job["if"], "needs.check-version.outputs.needed == 'true'")
                self.assertEqual(job["uses"], pgso_workflow)
                self.assertEqual(job["with"]["embed-google-client-secret"], "true")

        # Every release archive comes only from a PGSO workflow artifact or the plain Intel build.
        package_linux = self.jobs["package-linux"]
        self.assertEqual(package_linux["needs"], ["check-version", "build-linux-aarch64", "build-linux-x86_64"])
        matrix_sources = {entry["name"]: entry["artifact-id"] for entry in package_linux["strategy"]["matrix"]["include"]}
        self.assertEqual(
            matrix_sources,
            {
                "linux-aarch64": "${{ needs.build-linux-aarch64.outputs.artifact-id }}",
                "linux-x86_64": "${{ needs.build-linux-x86_64.outputs.artifact-id }}",
            },
        )
        sign = self.jobs["sign-macos"]
        self.assertEqual(sign["needs"], ["check-version", "build-macos-arm64", "build-macos-x86_64", "package-linux"])
        self.assertEqual(sign["environment"], "apple-signing")
        arm64_download = next(s for s in sign["steps"] if s.get("name") == "Download eligible candidate")
        self.assertEqual(arm64_download["with"]["artifact-ids"], "${{ needs.build-macos-arm64.outputs.artifact-id }}")
        intel_download = next(s for s in sign["steps"] if s.get("name") == "Download the unsigned Intel binary")
        self.assertEqual(intel_download["with"]["name"], "unsigned-macos-x86_64")
        self.assertEqual(self.jobs["build-macos-x86_64"]["if"], "needs.check-version.outputs.needed == 'true'")
        self.assertEqual(self.jobs["release"]["environment"], "release")

    def test_release_draft_removes_external_release_path_and_sources_only_pgso_or_intel(self):
        for forbidden in (
            "FX_EXTERNAL_BUILDS",
            "stage-external",
            "receive-linux-x86_64",
            "receive-macos-arm64",
            "receive-release-pgso",
            "release-inbox",
            "FX_RELEASE_INBOX_SIGNERS",
            "release_artifact",
            "outputs.external",
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.draft_text)

        package_linux = workflow_job(self.draft_text, "package-linux")
        self.assertIn("needs: [check-version, pgso-linux-arm64-aggregate, pgso-linux-x86_64-aggregate]", package_linux)
        self.assertIn("artifact-id: ${{ needs.pgso-linux-arm64-aggregate.outputs.artifact-id }}", package_linux)
        self.assertIn("artifact-id: ${{ needs.pgso-linux-x86_64-aggregate.outputs.artifact-id }}", package_linux)

        sign_macos = workflow_job(self.draft_text, "sign-macos")
        self.assertIn("needs: [check-version, pgso-macos-arm64-aggregate, build-macos-x86_64, package-linux]", sign_macos)
        self.assertIn("artifact-ids: ${{ needs.pgso-macos-arm64-aggregate.outputs.artifact-id }}", sign_macos)
        self.assertIn("name: unsigned-macos-x86_64", sign_macos)

        release_job = workflow_job(self.draft_text, "release")
        self.assertIn(
            "needs: [check-version, pgso-linux-arm64-aggregate, pgso-linux-x86_64-aggregate, pgso-macos-arm64-aggregate, build-macos-x86_64, package-linux, sign-macos, verify-macos-x86_64, verify-release]",
            release_job,
        )
        self.assertNotIn("release_inbox discard", release_job)

        for entry_job in ("pgso-linux-x86_64-unit-tests", "pgso-linux-x86_64-seed", "pgso-macos-arm64-seed"):
            with self.subTest(job=entry_job):
                body = workflow_job(self.draft_text, entry_job)
                self.assertIn("(needs.check-version.result == 'success' && needs.check-version.outputs.needed == 'true')", body)

    def test_mac_signing_refuses_changed_bytes_or_wrong_architecture(self):
        steps = self.jobs["sign-macos"]["steps"]
        names = [step.get("name") for step in steps]
        index = names.index("Verify the arm64 bytes before signing")
        self.assertLess(names.index("Download eligible candidate"), index)
        self.assertLess(index, names.index("Sign and notarize stable release candidate"))
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            directory = root / "fx-pgso-aggregate"
            binary = directory / "candidate/fx"
            binary.parent.mkdir(parents=True)
            expected = hashlib.sha256(b"verified").hexdigest()
            manifest = {"evidence": {"artifacts": {"candidate": {"sha256": expected}}}}
            (directory / "manifest.json").write_text(json.dumps(manifest))
            tool = root / "xcrun"
            tool.write_text('#!/bin/sh\ntest "$1" = lipo && test "$2" = -archs && echo "$ARCH"\n')
            tool.chmod(0o700)
            for content, arch, valid in [(b"verified", "arm64", True), (b"changed", "arm64", False),
                                          (b"verified", "x86_64", False)]:
                with self.subTest(content=content, arch=arch):
                    binary.write_bytes(content)
                    env = dict(RUNNER_TEMP=tmp, ARCH=arch, PATH=tmp + os.pathsep + os.environ["PATH"])
                    result = subprocess.run(["bash", "-euo", "pipefail", "-c", steps[index]["run"]],
                                            env=env, capture_output=True)
                    self.assertEqual(result.returncode == 0, valid, result.stderr)

    def test_release_inbox_refuses_production_release_pushes(self):
        from scripts import release_inbox

        env = {
            "GITHUB_REPOSITORY": "vercel-labs/fx",
            "GITHUB_SHA": "a" * 40,
            "GITHUB_RUN_ID": "5176",
            "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_WORKFLOW_REF": "vercel-labs/fx/.github/workflows/release.yml@refs/heads/main",
        }
        with mock.patch.dict(os.environ, env, clear=True), self.assertRaises(ValueError):
            release_inbox.Draft.current()


class ExternalWorkflowTests(unittest.TestCase):
    def test_only_two_manually_selected_jobs_can_receive_evidence(self):
        dry = (WORKFLOWS / "release-dry-run.yml").read_text()
        select = workflow_job(dry, "select")
        self.assertIn("external: ${{ github.event_name == 'workflow_dispatch' && inputs.external_builds }}", select)
        for name, target in (("linux-x86_64", "x86_64-linux"), ("macos-arm64", "aarch64-macos")):
            native = workflow_job(dry, "build-" + name)
            self.assertIn("if: needs.select.outputs.external != 'true'", native)
            incoming = workflow_job(dry, "receive-" + name)
            self.assertIn("if: needs.select.outputs.external == 'true'", incoming)
            self.assertIn("needs: [select, stage-external]", incoming)
            self.assertIn("draft-id: ${{ needs.stage-external.outputs.draft-id }}", incoming)
            self.assertIn("uses: ./.github/workflows/receive-pgso.yml", incoming)
            self.assertIn("target: " + target, incoming)
        self.assertEqual(2, dry.count("uses: ./.github/workflows/receive-pgso.yml"))
        for name in ("build-linux-aarch64", "build-macos-x86_64"):
            self.assertNotIn("outputs.external", workflow_job(dry, name))
        self.assertNotIn("receive-pgso", (WORKFLOWS / "release.yml").read_text())

    def test_only_this_dispatch_can_create_and_discard_its_draft(self):
        dry = (WORKFLOWS / "release-dry-run.yml").read_text()
        for name, operation in (("stage-external", "create"), ("discard-staging", "discard")):
            body = workflow_job(dry, name)
            self.assertIn("environment: dry-run-inbox", body)
            self.assertIn("github.ref == 'refs/heads/main'", body)
            self.assertIn("github.event_name == 'workflow_dispatch'", body)
            self.assertIn("GH_TOKEN: ${{ github.token }}", body)
            self.assertIn("persist-credentials: false", body)
            self.assertIn("python3 -m scripts.release_inbox " + operation, body)
        cleanup = workflow_job(dry, "discard-staging")
        self.assertIn("needs: [stage-external, confirm-external]", cleanup)
        self.assertIn("needs.confirm-external.result == 'success'", cleanup)
        self.assertIn("needs.stage-external.outputs.draft-id", cleanup)

    def test_only_download_uses_the_github_token_in_the_receiver(self):
        text = (WORKFLOWS / "receive-pgso.yml").read_text()
        jobs = read_workflow(text)["jobs"]
        self.assertEqual(set(jobs), {"receive"})
        job = jobs["receive"]
        self.assertEqual(job["environment"], "dry-run-inbox")
        self.assertEqual(job["permissions"], {"contents": "write"})
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        self.assertIn("github.event_name == 'workflow_dispatch'", job["if"])
        self.assertNotIn("secrets.", text)
        self.assertEqual(1, text.count("github.token"))
        self.assertNotIn("continue-on-error", text)
        check, checkout, fetch, verify, upload = job["steps"]
        self.assertEqual(checkout["with"]["persist-credentials"], "false")
        self.assertEqual(checkout["with"]["ref"], "${{ github.sha }}")
        self.assertEqual(fetch["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertEqual(fetch["env"]["DRAFT_ID"], "${{ inputs.draft-id }}")
        self.assertIn("scripts.release_inbox receive", fetch["run"])
        self.assertNotIn("GH_TOKEN", verify["env"])
        self.assertIn("scripts.release_handoff import-one", verify["run"])
        for part in ("--mode dry-run", "$GITHUB_RUN_ID", "$GITHUB_RUN_ATTEMPT", "$GITHUB_SHA", "$TARGET"):
            self.assertIn(part, verify["run"])
        self.assertEqual(upload["with"]["if-no-files-found"], "error")
        self.assertEqual(upload["with"]["path"].splitlines(), [
            "${{ runner.temp }}/fx-pgso-aggregate/candidate/fx",
            "${{ runner.temp }}/fx-pgso-aggregate/manifest.json",
        ])
        self.assertNotIn("candidate/fx", text.partition("      - name: Upload verified evidence")[0])
        for caller, attempt, accepted in (("release-dry-run", "1", True), ("release", "1", False), ("release-dry-run", "2", False)):
            env = {"GITHUB_REPOSITORY": "example/repo", "GITHUB_RUN_ATTEMPT": attempt,
                   "CALLER": f"example/repo/.github/workflows/{caller}.yml@refs/heads/main"}
            with self.subTest(caller=caller, attempt=attempt):
                result = subprocess.run(["bash", "-e", "-c", check["run"]], env=env, capture_output=True)
                self.assertEqual(result.returncode == 0, accepted)

    def test_external_run_needs_every_result_and_no_fallback(self):
        dry = (WORKFLOWS / "release-dry-run.yml").read_text()
        gate = workflow_job(dry, "confirm-external")
        self.assertIn("if: always() && inputs.external_builds", gate)
        self.assertIn("NEEDS: ${{ toJSON(needs) }}", gate)
        required = {"select", "stage-external", "build-linux-aarch64", "receive-linux-x86_64", "receive-macos-arm64",
                    "package-linux", "check-macos-arm64", "build-macos-x86_64", "smoke-macos-x86_64"}
        unused = {"build-macos-arm64", "build-linux-x86_64"}
        self.assertEqual(set(read_workflow("jobs:\n  confirm-external:\n" + gate)["jobs"]["confirm-external"]["needs"]), required | unused)
        script = read_workflow("jobs:\n  confirm-external:\n" + gate)["jobs"]["confirm-external"]["steps"][0]["run"]
        good = {name: {"result": "success" if name in required else "skipped"} for name in required | unused}
        for fault in [None, "rerun", *good]:
            row = dict(good)
            if fault in required:
                row[fault] = {"result": "skipped"}
            if fault in unused:
                row[fault] = {"result": "success"}
            env = {"NEEDS": json.dumps(row), "GITHUB_RUN_ATTEMPT": "2" if fault == "rerun" else "1", "PATH": os.environ["PATH"]}
            with self.subTest(fault=fault):
                checked = subprocess.run(["bash", "-e", "-c", script], env=env, capture_output=True)
                self.assertEqual(checked.returncode == 0, fault is None, checked.stderr)

    def test_download_requires_one_artifact_id(self):
        workflow, mac_job = "release-dry-run.yml", "check-macos-arm64"
        # The final dry-run report has a folded scalar outside this reader's subset.
        body = (WORKFLOWS / workflow).read_text().partition("\n  report:\n")[0]
        jobs = read_workflow(body)["jobs"]
        for job in (mac_job, "package-linux"):
            steps = jobs[job]["steps"]
            names = [step.get("name") for step in steps]
            guard = names.index("Require one evidence artifact")
            self.assertLess(guard, names.index("Download eligible candidate"))
            step = steps[guard]
            download = steps[names.index("Download eligible candidate")]
            self.assertEqual(step["env"]["ARTIFACT_ID"], download["with"]["artifact-ids"])
            for value in ("", "0", "123,456", "1*", "123"):
                with self.subTest(job=job, value=value):
                    result = subprocess.run(
                        ["bash", "-e", "-c", step["run"]],
                        env={"ARTIFACT_ID": value},
                        check=False,
                        capture_output=True,
                    )
                    self.assertEqual(result.returncode == 0, value == "123")
            if job == mac_job:
                digest = steps[names.index("Verify the arm64 candidate")]["run"]
                self.assertIn("lipo -archs", digest)
                self.assertIn("sha256", digest)
                self.assertLess(
                    names.index("Verify the arm64 candidate"), names.index("Check stable feature set")
                )


class InboxTests(unittest.TestCase):
    def setUp(self):
        from scripts import release_inbox

        self.inbox = release_inbox
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.out = pathlib.Path(self.temp.name) / "in"

    def test_request_first_waits_for_signature_then_fetches_only_named_files(self):
        fetch = mock.Mock(side_effect=[None, b"sig", b"proof", b"manifest", b"native", b"binary"])
        with mock.patch.object(self.inbox.time, "sleep"):
            self.inbox.receive(self.out, fetch, timeout=30)
        self.assertEqual(
            [c.args[0] for c in fetch.call_args_list],
            [
                "handoff.json.sig",
                "handoff.json.sig",
                "handoff.json",
                "manifest.json",
                "native-tests.json",
                "candidate/fx",
            ],
        )
        self.assertEqual((self.out / "candidate/fx").read_bytes(), b"binary")
        self.assertEqual((self.out / "candidate/fx").stat().st_mode & 0o111, 0)

    def test_partial_or_expired_result_is_not_eligible(self):
        with self.assertRaisesRegex(ValueError, "missing"):
            self.inbox.receive(self.out, mock.Mock(side_effect=[b"sig", None]), timeout=30)
        with self.assertRaisesRegex(TimeoutError, "timed out"):
            self.inbox.receive(self.out.parent / "other", lambda *args: None, timeout=0)

    def test_no_redirects_no_oversize_no_partial_bodies(self):
        for status, data, length in [
            (302, b"abc", 3),
            (401, b"", 0),
            (200, b"012345", 6),
            (200, b"", 0),
            (200, b"a", 4),
        ]:
            response = mock.Mock(status=status)
            response.getheader.return_value = str(length)
            response.read.return_value = data
            with self.subTest(status=status, data=data), self.assertRaises(ValueError):
                self.inbox.content(response, 4)
        response = mock.Mock(status=200)
        response.getheader.return_value = "4"
        response.read.return_value = b"1234"
        self.assertEqual(self.inbox.content(response, 4), b"1234")


class DraftTests(unittest.TestCase):
    def setUp(self):
        from scripts import release_inbox

        self.inbox = release_inbox
        env = {"GITHUB_REPOSITORY": "vercel-labs/fx", "GITHUB_SHA": "a" * 40,
               "GITHUB_RUN_ID": "5176", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_REF": "refs/heads/main",
               "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_WORKFLOW_REF":
                   "vercel-labs/fx/.github/workflows/release-dry-run.yml@refs/heads/main"}
        self.environment = mock.patch.dict(os.environ, env, clear=True)
        self.environment.start()
        self.addCleanup(self.environment.stop)
        self.draft = release_inbox.Draft.current()
        self.meta = {"id": 77, "name": "fx-staging-dry-run-5176-1", "tag_name": "fx-staging-dry-run-5176-1",
                     "target_commitish": "a" * 40, "author": {"login": "github-actions[bot]"},
                     "draft": True, "prerelease": False, "assets": []}
        self.assets = [dict(id=i, name=name, digest="sha256:" + hashlib.sha256(b"ok").hexdigest(),
                            state="uploaded", size=2) for i, name in enumerate(sorted(release_inbox.ASSET_NAMES), 1)]

    def test_only_first_attempt_on_main(self):
        for key, value in (("GITHUB_RUN_ID", "../1"), ("GITHUB_RUN_ATTEMPT", "2"), ("GITHUB_SHA", "bad"),
                           ("GITHUB_REPOSITORY", "other/fx"), ("GITHUB_REF", "refs/heads/test"),
                           ("GITHUB_EVENT_NAME", "push"), ("GITHUB_WORKFLOW_REF", "not-dry-run")):
            with self.subTest(key=key), mock.patch.dict(os.environ, {key: value}), self.assertRaises(ValueError):
                self.inbox.Draft.current()

    def test_create_pins_draft_to_this_run_and_never_retries_unknown_write(self):
        with mock.patch.object(self.inbox, "api", return_value=self.meta) as api:
            self.assertEqual(77, self.draft.create())
            api.assert_called_once_with("POST", "releases", {k: self.meta[k] for k in (
                "tag_name", "name", "target_commitish", "draft", "prerelease")})
        with mock.patch.object(self.inbox, "api", side_effect=TimeoutError) as api, self.assertRaises(TimeoutError):
            self.draft.create()
        api.assert_called_once()

    def test_discard_only_exact_unpublished_and_complete_draft(self):
        ready = self.meta | {"assets": self.assets}
        for bad in ({"id": 78}, {"tag_name": "v0.0.20"}, {"target_commitish": "b" * 40}, {"draft": False},
                    {"name": "wrong"}, {"author": {"login": "other"}}, {"prerelease": True}, {"assets": []},
                    {"assets": self.assets + [self.assets[0]]}, {"assets": [self.assets[0] | {"name": "extra"}]}):
            with self.subTest(field=list(bad)), mock.patch.object(self.inbox, "api", return_value=ready | bad) as api:
                with self.assertRaises(ValueError):
                    self.draft.discard(77)
                api.assert_called_once_with("GET", "releases/77")
        with mock.patch.object(self.inbox, "api", side_effect=[ready, None]) as api:
            self.draft.discard(77)
            self.assertEqual(api.call_args_list, [mock.call("GET", "releases/77"), mock.call("DELETE", "releases/77")])

    def test_wait_then_pin_the_exact_asset_ids_and_verify_each_digest(self):
        target = "aarch64-macos"
        ready = self.meta | {"assets": self.assets}
        with mock.patch.object(self.inbox, "api", side_effect=[self.meta, ready]) as api, mock.patch.object(
            self.inbox, "download", return_value=b"ok"
        ) as download, tempfile.TemporaryDirectory() as td, mock.patch.object(self.inbox.time, "sleep"):
            self.draft.receive(77, target, pathlib.Path(td) / "in")
            self.assertEqual(api.call_count, 2)
            self.assertEqual({row["id"] for row in self.assets if row["name"].startswith(target)},
                             {call.args[0] for call in download.call_args_list})
            self.assertEqual((pathlib.Path(td) / "in/candidate/fx").read_bytes(), b"ok")
        with mock.patch.object(self.inbox, "api", return_value=ready), mock.patch.object(
            self.inbox, "download", return_value=b"no"
        ), tempfile.TemporaryDirectory() as td, self.assertRaises(ValueError):
            self.draft.receive(77, target, pathlib.Path(td) / "in")

    def test_transient_signature_failure_keeps_waiting_for_the_same_draft(self):
        def connection(status):
            client = mock.MagicMock()
            response = client.getresponse.return_value.__enter__.return_value
            response.status = status
            response.getheader.return_value = "https://release-assets.githubusercontent.com/path" if status == 302 else "2"
            response.read.return_value = b"ok"
            return client

        for fault in (408, 429, 503, 599, "reset", "redirect"):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as td:
                start = [connection(302), connection(503)] if fault == "redirect" else [connection(fault)]
                if fault == "reset":
                    start[0].request.side_effect = ConnectionResetError()
                calls = start + [connection(200) for _ in range(5)]
                with (mock.patch.dict(os.environ, GH_TOKEN="fixture"),
                      mock.patch.object(self.inbox.http.client, "HTTPSConnection", side_effect=calls),
                      mock.patch.object(self.inbox, "api", return_value=self.meta | {"assets": self.assets}) as api,
                      mock.patch.object(self.inbox.time, "sleep") as pause):
                    self.draft.receive(77, "aarch64-macos", pathlib.Path(td) / "in")
                self.assertEqual(api.call_args_list, [mock.call("GET", "releases/77")] * 2)
                pause.assert_called_once()
                for client in calls:
                    client.close.assert_called_once()

    def test_retries_only_failed_reads_and_stops_at_the_limit(self):
        with (mock.patch.object(self.inbox, "api", return_value=self.meta | {"assets": self.assets}),
              mock.patch.object(self.inbox.time, "sleep"), tempfile.TemporaryDirectory() as td):
            for index in range(1, 5):
                sequence = [b"ok"] * index + [ConnectionResetError(), TimeoutError()] + [b"ok"] * (5 - index)
                with self.subTest(index=index), mock.patch.object(self.inbox, "download", side_effect=sequence) as get:
                    self.draft.receive(77, "x86_64-linux", pathlib.Path(td) / str(index))
                    self.assertEqual(get.call_args_list[index:index + 3], [get.call_args_list[index]] * 3)
                    self.assertEqual(get.call_count, 7)
            with mock.patch.object(self.inbox, "download", side_effect=[b"ok"] + [TimeoutError()] * 3) as get:
                with self.assertRaises(OSError):
                    self.draft.receive(77, "x86_64-linux", pathlib.Path(td) / "stop")
                self.assertEqual(get.call_count, 4)
            with mock.patch.object(self.inbox, "download", side_effect=[b"ok", b"no"]) as get:
                with self.assertRaisesRegex(ValueError, "digest mismatch"):
                    self.draft.receive(77, "x86_64-linux", pathlib.Path(td) / "reject")
                self.assertEqual(get.call_count, 2)

    def test_download_redirect_never_gets_the_github_token(self):
        first, second = mock.MagicMock(), mock.MagicMock()
        redirect = first.getresponse.return_value.__enter__.return_value
        redirect.status = 302
        redirect.getheader.return_value = "https://release-assets.githubusercontent.com/path?download=fixture"
        success = second.getresponse.return_value.__enter__.return_value
        success.status = 200
        success.getheader.return_value = "2"
        success.read.return_value = b"ok"
        with mock.patch.dict(os.environ, GH_TOKEN="test-credential"), mock.patch.object(
            self.inbox.http.client, "HTTPSConnection", side_effect=[first, second]
        ):
            self.assertEqual(self.inbox.download(12, 128), b"ok")
        self.assertIn("test-credential", str(first.request.call_args))
        self.assertNotIn("test-credential", str(second.request.call_args))
        for url in ("http://release-assets.githubusercontent.com/path", "https://other.invalid/path", "//other.invalid"):
            redirect.getheader.return_value = url
            with mock.patch.dict(os.environ, GH_TOKEN="test-credential"), mock.patch.object(
                self.inbox.http.client, "HTTPSConnection", return_value=first
            ) as connect, self.assertRaises(ValueError):
                self.inbox.download(12, 128)
            self.assertEqual(connect.call_count, 1)
