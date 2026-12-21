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


class ProductionWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.jobs = read_workflow((WORKFLOWS / "release.yml").read_text())["jobs"]

    def test_release_dispatch_keeps_hosted_builds_and_push_selects_only_two_targets(self):
        self.assertEqual(self.jobs["check-version"]["outputs"]["external"],
                         "${{ github.event_name == 'push' && vars.FX_EXTERNAL_BUILDS == 'true' }}")
        for platform in ("linux-aarch64", "macos-x86_64"):
            self.assertEqual(self.jobs["build-" + platform]["if"], "needs.check-version.outputs.needed == 'true'")
        stage = self.jobs["stage-external"]
        self.assertEqual(stage["environment"], "release-inbox")
        self.assertIn("needs.check-version.outputs.publish == 'true'", stage["if"])
        self.assertIn("needs.check-version.outputs.external == 'true'", stage["if"])
        self.assertIn("scripts.release_inbox create", stage["steps"][-1]["run"])
        for platform, target in (("linux-x86_64", "x86_64-linux"), ("macos-arm64", "aarch64-macos")):
            hosted = self.jobs["hosted-" + platform]
            self.assertEqual(hosted["if"], "needs.check-version.outputs.needed == 'true' && needs.check-version.outputs.external == 'false'")
            self.assertEqual(hosted["uses"], "./.github/workflows/pgso-" + platform + ".yml")
            receive = self.jobs["receive-" + platform]
            self.assertEqual(receive["needs"], ["check-version", "stage-external"])
            self.assertEqual(receive["if"], "needs.check-version.outputs.external == 'true'")
            self.assertEqual(receive["uses"], "./.github/workflows/receive-release-pgso.yml")
            self.assertNotIn("secrets", receive)
            self.assertEqual(receive["with"]["target"], target)
            self.assertEqual(receive["with"]["draft-id"], "${{ needs.stage-external.outputs.draft-id }}")

    def test_select_one_successful_producer_by_number_with_no_fallback(self):
        for platform in ("linux-x86_64", "macos-arm64"):
            gate = self.jobs["build-" + platform]
            self.assertEqual(gate["needs"], ["check-version", "hosted-" + platform, "receive-" + platform])
            self.assertEqual(gate["outputs"]["artifact-id"], "${{ steps.select.outputs.artifact-id }}")
            self.assertIn("!cancelled()", gate["if"])
            step = gate["steps"][-1]
            self.assertEqual(step["env"]["EXTERNAL"], "${{ needs.check-version.outputs.external }}")
            for key, source in (("HOSTED", "hosted-"), ("RECEIVED", "receive-")):
                for suffix, field in (("_ID", "outputs.artifact-id"), ("_RESULT", "result")):
                    self.assertEqual(step["env"][key + suffix], "${{ needs." + source + platform + "." + field + " }}")
            for external, host, incoming, hosted, received, attempt, expected in (
                ("false", "success", "skipped", "12", "", "2", "12"),
                ("true", "skipped", "success", "", "34", "1", "34"),
                ("true", "success", "skipped", "12", "", "1", None),
                ("true", "skipped", "success", "", "34", "2", None),
                ("true", "skipped", "success", "12", "34", "1", None),
                ("true", "skipped", "failure", "", "34", "1", None),
                ("true", "skipped", "success", "", "0", "1", None),
                ("true", "skipped", "success", "", "34,56", "1", None),
                ("false", "success", "success", "12", "34", "1", None),
                ("false", "skipped", "success", "", "34", "1", None),
            ):
                with self.subTest(platform=platform, host=host, incoming=incoming, attempt=attempt), tempfile.TemporaryDirectory() as tmp:
                    output = pathlib.Path(tmp) / "output"
                    env = dict(PATH=os.environ["PATH"], EXTERNAL=external, HOSTED_RESULT=host, RECEIVED_RESULT=incoming, HOSTED_ID=hosted,
                               RECEIVED_ID=received, GITHUB_RUN_ATTEMPT=attempt, GITHUB_OUTPUT=str(output))
                    result = subprocess.run(["bash", "-e", "-c", step["run"]], env=env, capture_output=True)
                    self.assertEqual(result.returncode == 0, expected is not None, result.stderr)
                    self.assertEqual(output.read_text() if output.exists() else None,
                                     f"artifact-id={expected}\n" if expected else None)

    def test_release_receiver_isolated_from_dry_runs_and_signing(self):
        text = (WORKFLOWS / "receive-release-pgso.yml").read_text()
        job = read_workflow(text)["jobs"]["receive"]
        self.assertEqual(job["environment"], "release-inbox")
        self.assertNotIn("secrets.", text)
        self.assertNotIn("FX_INBOX_SIGNERS", text)
        self.assertIn("github.event_name == 'push'", job["if"])
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        guard, checkout, fetch, verify, upload = job["steps"]
        self.assertEqual(checkout["with"]["persist-credentials"], "false")
        self.assertEqual(fetch["env"]["DRAFT_ID"], "${{ inputs.draft-id }}")
        self.assertEqual(verify["env"]["SIGNERS"], "${{ vars.FX_RELEASE_INBOX_SIGNERS }}")
        self.assertIn("--mode release", verify["run"])
        self.assertEqual(upload["with"]["retention-days"], "90")
        self.assertNotIn("candidate/fx", text.split("      - name: Upload verified evidence")[0])
        for caller, attempt, ok in (("release", "1", True), ("release-dry-run", "1", False), ("release", "2", False)):
            env = {"CALLER": f"example/repo/.github/workflows/{caller}.yml@refs/heads/main",
                   "GITHUB_REPOSITORY": "example/repo", "GITHUB_RUN_ATTEMPT": attempt, "TARGET": "x86_64-linux"}
            result = subprocess.run(["bash", "-e", "-c", guard["run"]], env=env, capture_output=True)
            self.assertEqual(result.returncode == 0, ok, result.stderr)


    def test_release_step_verifies_both_signed_uploads_but_never_rehearsal_bytes(self):
        from scripts.tests import test_release_handoff as fixtures

        workflow = read_workflow((WORKFLOWS / "receive-release-pgso.yml").read_text())
        verify = workflow["jobs"]["receive"]["steps"][3]["run"]
        corpus = fixtures.pgso_corpus.load_corpus(fixtures.DEFAULT_CORPUS, repo_root=fixtures.REPO_ROOT)
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            key, public = fixtures._generate_ed25519_keypair(root)
            for target in ("aarch64-macos", "x86_64-linux"):
                for mode in ("release", "dry-run"):
                    work = root / target / mode
                    data = fixtures._write_bundle(work / "incoming", target=target, key_path=key,
                                                  loaded_corpus=corpus, mode=mode)
                    env = dict(PATH=os.environ["PATH"], TARGET=target, RUNNER_TEMP=str(work),
                               GITHUB_SHA=fixtures.TEST_COMMIT, GITHUB_RUN_ID=str(fixtures.TEST_RUN_ID),
                               GITHUB_RUN_ATTEMPT="1", SIGNERS=f"{fixtures.TEST_SIGNER} {public}")
                    with self.subTest(target=target, mode=mode):
                        proc = subprocess.run(["bash", "-e", "-c", verify], cwd=fixtures.REPO_ROOT, env=env, capture_output=True)
                        staged = work / "fx-pgso-aggregate"
                        if mode == "release":
                            self.assertEqual(proc.returncode, 0, proc.stderr)
                            for name in ("candidate/fx", "manifest.json"):
                                self.assertEqual((data / name).read_bytes(), (staged / name).read_bytes())
                        else:
                            self.assertNotEqual(proc.returncode, 0)
                            self.assertIn(b"mode mismatch", proc.stderr)
                            self.assertFalse(staged.exists())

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

    def test_production_requires_both_targets_before_signing_or_publishing(self):
        sign = self.jobs["sign-macos"]
        self.assertIn("package-linux", sign["needs"])
        self.assertIn("needs.package-linux.result == 'success'", sign["if"])
        self.assertIn("needs.build-macos-arm64.result == 'success'", sign["if"])
        self.assertIn("github.run_attempt == '1'", sign["if"])
        self.assertEqual(sign["environment"], "apple-signing")
        self.assertEqual(self.jobs["release"]["environment"], "release")
        steps = self.jobs["release"]["steps"]
        names = [s.get("name") for s in steps]
        cleanup = names.index("Remove the verified release upload draft")
        self.assertLess(cleanup, names.index("Create git tag"))
        self.assertEqual(steps[cleanup]["if"], "needs.check-version.outputs.external == 'true'")
        self.assertIn("scripts.release_inbox discard", steps[cleanup]["run"])
        self.assertEqual(steps[cleanup]["env"]["DRAFT_ID"], "${{ needs.build-macos-arm64.outputs.draft-id }}")
        self.assertIn("needs.receive-macos-arm64.outputs.draft-id", self.jobs["build-macos-arm64"]["outputs"]["draft-id"])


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
