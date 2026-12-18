"""Only a manual dry run on main can receive external builds."""

from __future__ import annotations

import base64
import json
import os
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts.tests.workflow_text import WORKFLOWS, read_workflow, workflow_job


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
            self.assertIn("needs: select", incoming)
            self.assertIn("uses: ./.github/workflows/receive-pgso.yml", incoming)
            self.assertIn("target: " + target, incoming)
        self.assertEqual(2, dry.count("uses: ./.github/workflows/receive-pgso.yml"))
        for name in ("build-linux-aarch64", "build-macos-x86_64"):
            self.assertNotIn("outputs.external", workflow_job(dry, name))
        self.assertNotIn("receive-pgso", (WORKFLOWS / "release.yml").read_text())

    def test_only_the_download_step_receives_the_private_store_token(self):
        text = (WORKFLOWS / "receive-pgso.yml").read_text()
        jobs = read_workflow(text)["jobs"]
        self.assertEqual(set(jobs), {"receive"})
        job = jobs["receive"]
        self.assertEqual(job["environment"], "dry-run-inbox")
        self.assertEqual(job["permissions"], {"contents": "read"})
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        self.assertIn("github.event_name == 'workflow_dispatch'", job["if"])
        self.assertEqual(text.count("secrets."), 1)
        self.assertNotIn("continue-on-error", text)
        check, checkout, fetch, verify, upload = job["steps"]
        self.assertEqual(checkout["with"]["persist-credentials"], "false")
        self.assertEqual(checkout["with"]["ref"], "${{ github.sha }}")
        self.assertEqual(fetch["env"]["INBOX_TOKEN"], "${{ secrets.FX_INBOX_TOKEN }}")
        self.assertIn("scripts.release_inbox --mode dry-run", fetch["run"])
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
        required = {"select", "build-linux-aarch64", "receive-linux-x86_64", "receive-macos-arm64",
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

    def test_only_temporary_read_access_to_the_configured_store(self):
        def token(**overrides):
            scope = {"storeId": "store_Example", "operations": ["get"], "validUntil": 1_200_000, **overrides}
            segment = base64.urlsafe_b64encode(json.dumps(scope).encode()).decode().rstrip("=")
            return json.dumps({"delegationToken": segment + ".fixture", "clientSigningToken": "fixture-get-key"})

        path = self.inbox.prefix("dry-run", "x86_64-linux", "42", "1", "a" * 40) + "handoff.json.sig"
        with mock.patch.object(self.inbox.time, "time", return_value=1000):
            signed = self.inbox.signed_get(path, "store_Example", token())
            self.assertIn("vercel-blob-signature=EkbLfCL5I2nRvxgHkhJMOTvjQD7nckKQ9RTS0bbZzeg", signed)
            self.assertNotIn("fixture-get-key", signed)
            self.assertNotEqual(signed.split("signature=")[-1], self.inbox.signed_get(path + "x", "store_Example", token()).split("signature=")[-1])
            for bad in ("", "not-json", "[]", "{}", token(storeId="store_Other"), token(operations=["get", "put"]),
                        token(validUntil=1_000_000), token(validUntil=1_000_000_000)):
                with self.assertRaisesRegex(ValueError, "invalid dry-run read access"):
                    self.inbox.signed_get(path, "store_Example", bad)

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

    def test_reconnects_only_to_the_same_object_after_a_transient_read_failure(self):
        first, second, third = [mock.MagicMock() for _ in range(3)]
        first.request.side_effect = ConnectionResetError()
        second.getresponse.return_value.__enter__.return_value.status = 503
        response = third.getresponse.return_value.__enter__.return_value
        response.status = 200
        response.getheader.return_value = "3"
        response.read.return_value = b"sig"
        expected = self.inbox.prefix("dry-run", "aarch64-macos", "42", "1", "a" * 40)
        self.assertEqual(expected, "/fx-handoff/v1/dry-run/42/1/" + "a" * 40 + "/aarch64-macos/")
        with (
            mock.patch.object(self.inbox.http.client, "HTTPSConnection", side_effect=[first, second, third]),
            mock.patch.object(self.inbox.time, "sleep"),
        ):
            data = self.inbox.download("example.invalid", expected + "handoff.json.sig", 16)
        self.assertEqual(data, b"sig")
        for connection in (first, second, third):
            self.assertEqual(connection.request.call_args.args, ("GET", expected + "handoff.json.sig"))
            self.assertNotIn("headers", connection.request.call_args.kwargs)
            connection.close.assert_called_once()

    def test_a_rerun_cannot_read_the_inbox(self):
        with self.assertRaises(ValueError):
            self.inbox.prefix("dry-run", "x86_64-linux", "42", "2", "a" * 40)

    def test_only_private_store_can_receive_a_read_token(self):
        self.assertEqual(self.inbox.store_host("store_A1b2c3"), "a1b2c3.private.blob.vercel-storage.com")
        for value in [
            "",
            "../",
            "x.public.blob.vercel-storage.com",
            "store_x@outside.local",
            "store_A\n",
            "store_",
        ]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.inbox.store_host(value)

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
