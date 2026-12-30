from __future__ import annotations

import base64
import hashlib
import json
import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest

from scripts.tests.workflow_text import (
    WORKFLOW_SUFFIXES,
    first_code_line,
    has_line,
    key_value,
    permissions_entries,
    read_workflow,
    run_script,
    step_end,
    step_index,
    step_start,
    trigger_blocks,
    workflow_files,
    workflow_job,
    workflow_job_span,
    workflow_jobs,
    workflow_step,
)


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "sign-and-notarize-macos.sh"
RELEASE_WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "release.yml"
RELEASE_BUILD_WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "_release-build.yml"
SETUP_LLVM_ACTION_PATH = REPO_ROOT / ".github" / "actions" / "setup-llvm" / "action.yml"
PUBLISH_LIBFX_WORKFLOW_PATH = (
    REPO_ROOT / ".github" / "workflows" / "publish-libfx.yml"
)
PGSO_WORKFLOW_PATH = (
    REPO_ROOT / ".github" / "workflows" / "pgso-macos-arm64.yml"
)
PGSO_LINUX_WORKFLOW_PATH = (
    REPO_ROOT / ".github" / "workflows" / "pgso-linux-arm64.yml"
)
PGSO_LINUX_X86_64_WORKFLOW_PATH = (
    REPO_ROOT / ".github" / "workflows" / "pgso-linux-x86_64.yml"
)
DEV_RELEASE_WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "dev.yml"
PGSO_SETUP_ACTION_PATH = REPO_ROOT / ".github" / "actions" / "setup-pgso" / "action.yml"
SIGNING_IDENTITY = "Developer ID Application: Vercel, Inc (JW6Y669B67)"
TEST_CDHASH = "0123456789abcdef0123456789abcdef01234567"
SECRET_NAMES = (
    "APPLE_DEVELOPER_ID_P12_BASE64",
    "APPLE_DEVELOPER_ID_P12_PASSWORD",
    "APPLE_NOTARY_KEY_P8_BASE64",
    "APPLE_NOTARY_KEY_ID",
    "APPLE_NOTARY_ISSUER_ID",
)
LIBFX_PUBLISH_STEP_NAME = "      - name: Publish the verified archive with npm trusted publishing\n"


def insert_after_libfx_publish_step(workflow: str, step: str) -> str:
    """Return the workflow with `step` added as the publish job's last step,
    right after the npm publish step, which ends that job."""
    _, job_end = workflow_job_span(workflow, "publish")
    before = workflow[:job_end]
    if before and not before.endswith("\n"):
        before += "\n"
    return before + step + workflow[job_end:]


def publish_env_moved_to_trailing_step(workflow: str) -> str:
    """`workflow` with the npm publish step's `env:` block, from its whole line
    at the step key indent, which may end in whitespace or a comment after
    whitespace, to the next line at that indent or less that is not a
    comment, moved
    into a new unnamed step after it, as a test's broken workflow. A step with
    no such line of its own, such as one with only a deeper copy, raises."""
    body_start = step_index(workflow, LIBFX_PUBLISH_STEP_NAME) + len(LIBFX_PUBLISH_STEP_NAME)
    stop = step_end(workflow, body_start)
    header = re.compile(r"(?m)^        env:(?:[ \t]+(?:#.*)?)?\n").search(workflow, body_start, stop)
    if header is None:
        raise ValueError("the publish step has no env: line")
    after = re.compile(r"(?m)^ {0,8}[^ #\n]").search(workflow, header.end(), stop)
    env_end = stop if after is None else after.start()
    without_env = workflow[: header.start()] + workflow[env_end:]
    return insert_after_libfx_publish_step(without_env, "      - run: echo done\n" + workflow[header.start() : env_end])


GOOGLE_CLIENT_SECRET_ONLY = (
    "    secrets:\n"
    "      FX_GOOGLE_OAUTH_CLIENT_SECRET: ${{ secrets.FX_GOOGLE_OAUTH_CLIENT_SECRET }}\n"
)


def local_uses_file(target: pathlib.Path) -> pathlib.Path:
    """The file a local `uses: ./<target>` reads: a reusable workflow itself,
    or the action.yml of an action folder."""
    return target if target.suffix in WORKFLOW_SUFFIXES else target / "action.yml"


def assert_pgso_caller_passes_only_google_client_secret(test: unittest.TestCase, caller: str) -> None:
    """A PGSO caller may pass fx's Google OAuth client secret, which the
    release binaries are built with, and no other secret: signing secrets
    stay in the signing jobs."""
    test.assertEqual(1, caller.count("secrets:"))
    test.assertIn(GOOGLE_CLIENT_SECRET_ONLY, caller)
    test.assertEqual(1, caller.count("${{ secrets."))
    for secret_name in SECRET_NAMES:
        test.assertNotIn(secret_name, caller)


class MacosSigningScriptTests(unittest.TestCase):
    def write_tool(self, root: pathlib.Path, name: str, body: str) -> pathlib.Path:
        path = root / name
        path.write_text(
            "#!/usr/bin/env python3\n" + textwrap.dedent(body),
            encoding="utf-8",
        )
        path.chmod(0o755)
        return path

    def make_tools(self, root: pathlib.Path) -> dict[str, pathlib.Path]:
        tools = root / "tools"
        tools.mkdir()

        openssl = self.write_tool(
            tools,
            "openssl",
            r'''
import base64
import os
import pathlib
import sys

args = sys.argv[1:]
if args[:2] == ["rand", "-hex"]:
    print("temporary-keychain-password")
    raise SystemExit(0)
if args and args[0] == "base64":
    output = pathlib.Path(args[args.index("-out") + 1])
    output.write_bytes(base64.b64decode(sys.stdin.buffer.read()))
    raise SystemExit(0)
raise SystemExit(f"unexpected openssl arguments: {args}")
''',
        )
        security = self.write_tool(
            tools,
            "security",
            f'''
import os
import pathlib
import sys

args = sys.argv[1:]
event_log = pathlib.Path(os.environ["FX_SIGNING_TEST_LOG"])
with event_log.open("a") as log:
    log.write("security " + " ".join(args) + "\\n")
if args and args[0] == os.environ.get("FX_SIGNING_TEST_SECURITY_FAIL_COMMAND"):
    print("injected security failure", file=sys.stderr)
    raise SystemExit(1)
if args and args[0] == "set-key-partition-list":
    import_event = next(
        line
        for line in event_log.read_text(encoding="utf-8").splitlines()
        if line.startswith("security import ")
    )
    partition_list = args[args.index("-S") + 1] if "-S" in args else ""
    key_type = args[args.index("-t") + 1] if "-t" in args else ""
    search_list_configured = any(
        line.startswith("security list-keychains -d user -s ")
        for line in event_log.read_text(encoding="utf-8").splitlines()
    )
    if (
        "-s" in args
        or partition_list != "apple-tool:,apple:"
        or key_type != "private"
        or "-l" in args
        or not search_list_configured
        or " -t cert " in f" {{import_event}} "
    ):
        print("error: The specified item could not be found in the keychain.", file=sys.stderr)
        raise SystemExit(1)
if args and args[0] == "find-identity":
    print('  1) HASH "{SIGNING_IDENTITY}"')
    print("     1 valid identities found")
''',
        )
        codesign = self.write_tool(
            tools,
            "codesign",
            f'''
import os
import pathlib
import sys

args = sys.argv[1:]
with pathlib.Path(os.environ["FX_SIGNING_TEST_LOG"]).open("a") as log:
    log.write("codesign " + " ".join(args) + "\\n")
if os.environ.get("FX_SIGNING_TEST_CODESIGN_FAIL_STAGE") == "sign" and "--force" in args:
    print("injected codesign failure", file=sys.stderr)
    raise SystemExit(1)
if "--force" in args:
    binary = pathlib.Path(args[-1])
    binary.write_bytes(binary.read_bytes() + b"signed\\n")
if "--display" in args:
    identifier = os.environ.get("FX_SIGNING_TEST_IDENTIFIER", "com.vercel.fx")
    team_id = os.environ.get("FX_SIGNING_TEST_TEAM_ID", "JW6Y669B67")
    print(f"Identifier={{identifier}}", file=sys.stderr)
    print(f"TeamIdentifier={{team_id}}", file=sys.stderr)
    print("CDHash={TEST_CDHASH}", file=sys.stderr)
''',
        )
        ditto = self.write_tool(
            tools,
            "ditto",
            r'''
import os
import pathlib
import sys

args = sys.argv[1:]
with pathlib.Path(os.environ["FX_SIGNING_TEST_LOG"]).open("a") as log:
    log.write("ditto " + " ".join(args) + "\n")
pathlib.Path(args[-1]).write_bytes(b"notary archive")
''',
        )
        xcrun = self.write_tool(
            tools,
            "xcrun",
            f'''
import json
import os
import pathlib
import sys

args = sys.argv[1:]
with pathlib.Path(os.environ["FX_SIGNING_TEST_LOG"]).open("a") as log:
    log.write("xcrun " + " ".join(args[:2]) + "\\n")
if len(args) > 1 and args[1] == os.environ.get("FX_SIGNING_TEST_XCRUN_FAIL_COMMAND"):
    print("injected xcrun failure", file=sys.stderr)
    raise SystemExit(1)
if args[:2] == ["lipo", "-archs"]:
    print(os.environ.get("FX_SIGNING_TEST_ARCHS", "arm64"))
elif args[:2] == ["notarytool", "submit"]:
    status = os.environ.get("FX_SIGNING_TEST_SUBMISSION_STATUS", "Accepted")
    print(json.dumps({{"id": "test-submission", "status": status}}))
elif args[:2] == ["notarytool", "log"]:
    issues = json.loads(os.environ.get("FX_SIGNING_TEST_NOTARY_ISSUES", "null"))
    ticket_cdhash = os.environ.get("FX_SIGNING_TEST_TICKET_CDHASH", "{TEST_CDHASH}")
    pathlib.Path(args[-1]).write_text(json.dumps({{
        "status": "Accepted",
        "statusSummary": "Ready for distribution",
        "statusCode": 0,
        "issues": issues,
        "ticketContents": [{{"cdhash": ticket_cdhash, "arch": "arm64"}}],
    }}))
else:
    raise SystemExit(f"unexpected xcrun arguments: {{args}}")
''',
        )
        return {
            "FX_SIGNING_OPENSSL_BIN": openssl,
            "FX_SIGNING_SECURITY_BIN": security,
            "FX_SIGNING_CODESIGN_BIN": codesign,
            "FX_SIGNING_DITTO_BIN": ditto,
            "FX_SIGNING_XCRUN_BIN": xcrun,
        }

    def run_script(
        self,
        root: pathlib.Path,
        extra_env: dict[str, str] | None = None,
        page_size: str | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], pathlib.Path, pathlib.Path, pathlib.Path]:
        runner_temp = root / "runner-temp"
        runner_temp.mkdir()
        tool_paths = self.make_tools(root)
        binary = root / "fx"
        binary.write_bytes(b"unsigned\n")
        binary.chmod(0o755)
        event_log = root / "events.log"
        env = os.environ.copy()
        env.update(
            {
                "RUNNER_TEMP": str(runner_temp),
                "FX_SIGNING_TEST_LOG": str(event_log),
                "APPLE_DEVELOPER_ID_P12_BASE64": base64.b64encode(
                    b"p12-private-material"
                ).decode(),
                "APPLE_DEVELOPER_ID_P12_PASSWORD": "p12-password",
                "APPLE_NOTARY_KEY_P8_BASE64": base64.b64encode(
                    b"p8-private-material"
                ).decode(),
                "APPLE_NOTARY_KEY_ID": "TESTKEY123",
                "APPLE_NOTARY_ISSUER_ID": "00000000-0000-0000-0000-000000000000",
            }
        )
        env.update({key: str(value) for key, value in tool_paths.items()})
        if extra_env:
            env.update(extra_env)
        result = subprocess.run(
            [str(SCRIPT_PATH), str(binary)]
            + ([page_size] if page_size is not None else []),
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        return result, binary, runner_temp, event_log

    def test_selects_native_defaults_and_preserves_explicit_page_sizes(self) -> None:
        for arch, page_size, expected in (
            ("arm64", None, "16384"),
            ("x86_64", None, "4096"),
            ("arm64 x86_64", None, "4096"),
            ("x86_64 arm64", None, "4096"),
            ("x86_64", "4096", "4096"),
            ("arm64", "4096", "4096"),
            ("arm64", "16384", "16384"),
        ):
            with self.subTest(arch=arch, page_size=page_size):
                with tempfile.TemporaryDirectory(prefix="fx-signing-pages-") as tmp:
                    result, _, runner_temp, event_log = self.run_script(
                        pathlib.Path(tmp),
                        {"FX_SIGNING_TEST_ARCHS": arch},
                        page_size,
                    )
                    self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                    self.assertIn(f"--pagesize {expected} ", event_log.read_text())
                    self.assertEqual([], list(runner_temp.iterdir()))

    def test_rejects_unsupported_page_sizes_before_importing_credentials(self) -> None:
        for arch, page_size in (
            ("arm64", "8192"),
            ("arm64", "0"),
            ("arm64", ""),
            ("arm64", "--force"),
            ("x86_64", "16384"),
            ("arm64 x86_64", "16384"),
            ("x86_64 arm64", "16384"),
            ("", "16384"),
        ):
            with self.subTest(arch=arch, page_size=page_size):
                with tempfile.TemporaryDirectory(prefix="fx-signing-pages-") as tmp:
                    result, binary, runner_temp, event_log = self.run_script(
                        pathlib.Path(tmp),
                        {"FX_SIGNING_TEST_ARCHS": arch},
                        page_size,
                    )
                    self.assertNotEqual(0, result.returncode)
                    self.assertEqual(b"unsigned\n", binary.read_bytes())
                    events = event_log.read_text() if event_log.exists() else ""
                    self.assertNotIn("security import", events)
                    self.assertEqual([], list(runner_temp.iterdir()))

    def test_signs_notarizes_and_cleans_credentials_without_printing_secrets(
        self,
    ) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)
            p12_secret = "p12-private-material"
            p8_secret = "p8-private-material"
            p12_password = "p12-password"
            result, binary, runner_temp, event_log = self.run_script(root)

            output = result.stdout + result.stderr
            self.assertEqual(0, result.returncode, output)
            self.assertEqual(b"unsigned\nsigned\n", binary.read_bytes())
            self.assertIn("test-submission", output)
            self.assertNotIn(p12_secret, output)
            self.assertNotIn(p8_secret, output)
            self.assertNotIn(p12_password, output)
            self.assertEqual([], list(runner_temp.iterdir()))
            events = event_log.read_text(encoding="utf-8")
            self.assertIn("security import", events)
            self.assertIn("security delete-keychain", events)
            self.assertIn("codesign --force", events)
            self.assertIn("--identifier com.vercel.fx", events)
            self.assertIn("--options runtime", events)
            self.assertIn("--timestamp", events)
            self.assertIn("xcrun notarytool submit", events)
            self.assertIn("xcrun notarytool log", events)

    def test_imports_pkcs12_private_key_for_codesign_and_security(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)
            result, _, _, event_log = self.run_script(root)

            output = result.stdout + result.stderr
            self.assertEqual(0, result.returncode, output)
            import_event = next(
                line
                for line in event_log.read_text(encoding="utf-8").splitlines()
                if line.startswith("security import ")
            )
            self.assertNotIn(" -t cert ", f" {import_event} ")
            self.assertIn(" -f pkcs12 ", f" {import_event} ")
            self.assertIn(" -T /usr/bin/codesign ", f" {import_event} ")
            self.assertIn(" -T /usr/bin/security ", f" {import_event} ")
            partition_event = next(
                line
                for line in event_log.read_text(encoding="utf-8").splitlines()
                if line.startswith("security set-key-partition-list ")
            )
            partition_args = partition_event.split()[2:]
            self.assertEqual(
                "apple-tool:,apple:",
                partition_args[partition_args.index("-S") + 1],
            )
            self.assertEqual(
                "private",
                partition_args[partition_args.index("-t") + 1],
            )
            self.assertNotIn("-l", partition_args)
            self.assertNotIn("-s", partition_args)
            self.assertNotIn("codesign:", partition_args)
            events = event_log.read_text(encoding="utf-8").splitlines()
            search_index = next(
                index
                for index, line in enumerate(events)
                if line.startswith("security list-keychains -d user -s ")
            )
            partition_index = events.index(partition_event)
            self.assertLess(search_index, partition_index)

    def test_reports_failing_signing_stage_without_printing_secrets(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        cases = (
            (
                {"FX_SIGNING_TEST_XCRUN_FAIL_COMMAND": "-archs"},
                "architecture inspection",
            ),
            (
                {"FX_SIGNING_TEST_SECURITY_FAIL_COMMAND": "import"},
                "PKCS#12 import",
            ),
            (
                {"FX_SIGNING_TEST_SECURITY_FAIL_COMMAND": "list-keychains"},
                "keychain search configuration",
            ),
            (
                {"FX_SIGNING_TEST_SECURITY_FAIL_COMMAND": "set-key-partition-list"},
                "private-key ACL configuration",
            ),
            (
                {"FX_SIGNING_TEST_SECURITY_FAIL_COMMAND": "find-identity"},
                "signing identity lookup",
            ),
            (
                {"FX_SIGNING_TEST_CODESIGN_FAIL_STAGE": "sign"},
                "code signing",
            ),
            (
                {"FX_SIGNING_TEST_XCRUN_FAIL_COMMAND": "submit"},
                "notarization submission",
            ),
        )
        for extra_env, stage in cases:
            with self.subTest(stage=stage):
                with tempfile.TemporaryDirectory(
                    prefix="fx-macos-signing-test-"
                ) as tmp:
                    root = pathlib.Path(tmp)
                    result, _, _, _ = self.run_script(root, extra_env)

                    output = result.stdout + result.stderr
                    self.assertNotEqual(0, result.returncode, output)
                    self.assertIn(f"Apple signing failed during {stage}", output)
                    self.assertNotIn("p12-password", output)
                    self.assertNotIn("p8-private-material", output)

    def test_rejects_notarization_log_issues_and_cleans_credentials(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)
            issues = json.dumps(
                [
                    {
                        "severity": "warning",
                        "message": "unexpected notarization warning",
                    }
                ]
            )

            result, _, runner_temp, event_log = self.run_script(
                root,
                {"FX_SIGNING_TEST_NOTARY_ISSUES": issues},
            )

            output = result.stdout + result.stderr
            self.assertNotEqual(0, result.returncode, output)
            self.assertIn("notarization log contains issues", output)
            self.assertEqual([], list(runner_temp.iterdir()))
            self.assertIn(
                "security delete-keychain",
                event_log.read_text(encoding="utf-8"),
            )

    def test_rejects_empty_secret_without_echoing_credential_material(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)

            result, _, runner_temp, _ = self.run_script(
                root,
                {"APPLE_DEVELOPER_ID_P12_BASE64": ""},
            )

            output = result.stdout + result.stderr
            self.assertNotEqual(0, result.returncode, output)
            self.assertIn(
                "Missing required environment variable: "
                "APPLE_DEVELOPER_ID_P12_BASE64",
                output,
            )
            self.assertNotIn("p12-password", output)
            self.assertNotIn("p8-private-material", output)
            self.assertEqual([], list(runner_temp.iterdir()))

    def test_rejects_a_signature_from_the_wrong_apple_team(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)

            result, _, runner_temp, _ = self.run_script(
                root,
                {"FX_SIGNING_TEST_TEAM_ID": "WRONGTEAM1"},
            )

            output = result.stdout + result.stderr
            self.assertNotEqual(0, result.returncode, output)
            self.assertIn("wrong team identifier", output)
            self.assertEqual([], list(runner_temp.iterdir()))

    def test_rejects_a_signature_with_the_wrong_identifier(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)

            result, _, runner_temp, _ = self.run_script(
                root,
                {"FX_SIGNING_TEST_IDENTIFIER": "com.example.fx"},
            )

            output = result.stdout + result.stderr
            self.assertNotEqual(0, result.returncode, output)
            self.assertIn("wrong signing identifier", output)
            self.assertEqual([], list(runner_temp.iterdir()))

    def test_rejects_a_notarization_ticket_for_another_binary(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)

            result, _, runner_temp, _ = self.run_script(
                root,
                {
                    "FX_SIGNING_TEST_TICKET_CDHASH":
                        "ffffffffffffffffffffffffffffffffffffffff"
                },
            )

            output = result.stdout + result.stderr
            self.assertNotEqual(0, result.returncode, output)
            self.assertIn("ticket does not match", output)
            self.assertEqual([], list(runner_temp.iterdir()))

    def test_rejects_a_failed_notarization_submission(self) -> None:
        self.assertTrue(SCRIPT_PATH.is_file(), "macOS signing helper is missing")
        with tempfile.TemporaryDirectory(prefix="fx-macos-signing-test-") as tmp:
            root = pathlib.Path(tmp)

            result, _, runner_temp, event_log = self.run_script(
                root,
                {"FX_SIGNING_TEST_SUBMISSION_STATUS": "Invalid"},
            )

            output = result.stdout + result.stderr
            self.assertNotEqual(0, result.returncode, output)
            self.assertIn("notarization failed with status: Invalid", output)
            self.assertNotIn(
                "xcrun notarytool log",
                event_log.read_text(encoding="utf-8"),
            )
            self.assertEqual([], list(runner_temp.iterdir()))


class MacosSigningWorkflowTests(unittest.TestCase):
    def test_validation_builds_existing_versions_without_publishing(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        check_job = workflow_job(release, "check-version")
        check_step = workflow_step(check_job, "      - name: Check if release needed\n")
        check_script = step_script(check_step)
        # A push starts a release only when it changes the version; a later
        # push under the same version skips, and a manual run still releases.
        for event, validate, tag_exists, previous, expected_needed, expected_publish in (
            ("workflow_dispatch", "true", True, "0.0.8", "true", "false"),
            ("workflow_dispatch", "true", False, "0.0.8", "true", "false"),
            ("push", "false", True, "0.0.7", "false", "false"),
            ("push", "false", False, "0.0.7", "true", "true"),
            ("push", "false", False, "0.0.8", "false", "false"),
            ("push", "false", False, None, "true", "true"),
            ("workflow_dispatch", "false", False, "0.0.8", "true", "true"),
        ):
            with self.subTest(event=event, validate=validate, tag_exists=tag_exists, previous=previous):
                with tempfile.TemporaryDirectory(prefix="fx-release-check-") as tmp:
                    root = pathlib.Path(tmp)
                    (root / "src").mkdir()
                    (root / "src/version.zig").write_text(
                        'pub const version = "0.0.8";\n'
                    )
                    shown = (
                        f"printf 'pub const version = \"{previous}\";\\n'"
                        if previous is not None
                        else "exit 128"
                    )
                    git = root / "git"
                    git.write_text(
                        "#!/bin/sh\n"
                        'case "$1" in\n'
                        f"  rev-parse) exit {0 if tag_exists else 1} ;;\n"
                        f"  show) {shown} ;;\n"
                        "esac\n"
                    )
                    git.chmod(0o755)
                    output = root / "outputs"
                    env = dict(
                        os.environ,
                        PATH=f"{root}:{os.environ['PATH']}",
                        GITHUB_OUTPUT=str(output),
                        VALIDATE_ONLY=validate,
                        EVENT_NAME=event,
                        BEFORE_SHA="before",
                    )
                    result = subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", check_script],
                        cwd=root, env=env, capture_output=True, text=True,
                    )
                    self.assertEqual(0, result.returncode, result.stderr)
                    self.assertIn(f"needed={expected_needed}\n", output.read_text())
                    self.assertIn(f"publish={expected_publish}\n", output.read_text())
                    self.assertIn("version=v0.0.8\n", output.read_text())

    def test_a_push_reads_the_previous_version_from_main_zig_before_version_zig_existed(self) -> None:
        # The push that adds src/version.zig compares it with the version
        # src/main.zig held before, so it does not release again.
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        check_step = workflow_step(workflow_job(release, "check-version"), "      - name: Check if release needed\n")
        check_script = step_script(check_step)
        for previous, expected_needed in (("0.0.8", "false"), ("0.0.7", "true")):
            with self.subTest(previous=previous), tempfile.TemporaryDirectory(prefix="fx-release-check-") as tmp:
                root = pathlib.Path(tmp)
                (root / "src").mkdir()
                (root / "src/version.zig").write_text('pub const version = "0.0.8";\n')
                git = root / "git"
                git.write_text(
                    "#!/bin/sh\n"
                    'case "$1 $2" in\n'
                    "  rev-parse*) exit 1 ;;\n"
                    f"  'show before:src/main.zig') printf 'pub const version = \"{previous}\";\\n' ;;\n"
                    "  show*) exit 128 ;;\n"
                    "esac\n"
                )
                git.chmod(0o755)
                output = root / "outputs"
                env = dict(
                    os.environ,
                    PATH=f"{root}:{os.environ['PATH']}",
                    GITHUB_OUTPUT=str(output),
                    VALIDATE_ONLY="false",
                    EVENT_NAME="push",
                    BEFORE_SHA="before",
                )
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", check_script],
                    cwd=root, env=env, capture_output=True, text=True,
                )
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(f"needed={expected_needed}\n", output.read_text())

    def test_validation_keeps_both_arm64_signatures(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        step = workflow_step(release, "      - name: Sign and notarize stable release candidate\n")
        script = step_script(step)
        for validate in ("true", "false"):
            with self.subTest(validate=validate):
                with tempfile.TemporaryDirectory(prefix="fx-signing-route-") as tmp:
                    root = pathlib.Path(tmp)
                    (root / "scripts").mkdir()
                    signer = root / "scripts/sign-and-notarize-macos.sh"
                    signer.write_text(
                        "#!/bin/sh\nprintf '%s' \"${2-default}\" >> \"$1\"\n"
                    )
                    signer.chmod(0o755)
                    candidate = root / "fx-split-opt/fx"
                    candidate.parent.mkdir(parents=True)
                    candidate.write_bytes(b"native:")
                    result = subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", script],
                        cwd=root,
                        env=dict(
                            os.environ, RUNNER_TEMP=str(root), VALIDATE_ONLY=validate,
                        ),
                        capture_output=True, text=True,
                    )
                    self.assertEqual(0, result.returncode, result.stderr)
                    control = root / "fx-signing-control/fx"
                    if validate == "true":
                        self.assertEqual(b"native:16384", candidate.read_bytes())
                        self.assertEqual(b"native:4096", control.read_bytes())
                    else:
                        self.assertEqual(b"native:default", candidate.read_bytes())
                        self.assertFalse(control.exists())

    def test_every_privileged_publish_job_uses_an_environment_gate(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        publish_libfx = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")

        release_job = workflow_job(release, "release")
        npm_publish_job = workflow_job(publish_libfx, "publish")

        self.assertTrue(has_line(release_job, "environment: release"))
        self.assertIn(
            "environment: ${{ github.event_name == 'workflow_run' && "
            "needs.metadata.outputs.channel == 'dev' && 'npm-dev' || 'npm' }}",
            npm_publish_job,
        )
        self.assertIn(
            'if [ "$CHANNEL" != stable ] && [ "$NPM_TAG" != dev ]; then',
            npm_publish_job,
        )

    def test_workflow_step_ends_at_the_next_step_or_job(self) -> None:
        workflow = (
            "jobs:\n"
            "  one:\n"
            "    steps:\n"
            "      - name: First\n"
            "        run: echo one\n"
            "      - run: echo unnamed\n"
            "      - name: Second\n"
            "        run: echo two\n"
            "      -\n"
            "        run: echo bare\n"
            "      - name: Empty\n"
            "      - name: Third\n"
            "        run: echo three\n"
            "  two:\n"
            "    steps:\n"
            "      - name: Empty last\n"
            "  three:\n"
            "    steps:\n"
            "      - name: Before a header with a trailing space\n"
            "        run: echo spaced\n"
            "  four: \n"
            "    steps:\n"
            "      - name: Before a header with a comment\n"
            "        run: echo commented\n"
            "  five:  # the last job\n"
            "    steps:\n"
            "      - name: Last\n"
            "        run: echo last\n"
            "env:\n"
            "  GLOBAL: value\n"
        )
        for name, expected in (
            ("First", "        run: echo one\n"),
            ("Second", "        run: echo two\n"),
            ("Empty", ""),
            ("Third", "        run: echo three\n"),
            ("Empty last", ""),
            ("Before a header with a trailing space", "        run: echo spaced\n"),
            ("Before a header with a comment", "        run: echo commented\n"),
            ("Last", "        run: echo last\n"),
        ):
            with self.subTest(step=name):
                self.assertEqual(expected, workflow_step(workflow, f"      - name: {name}\n"))

    def test_workflow_job_ends_at_the_next_job_header_or_top_level_key(self) -> None:
        workflow = (
            "jobs:\n"
            "  one:\n"
            "    runs-on: ubuntu-latest\n"
            "  two: \n"
            "    runs-on: macos-latest\n"
            "  three:  # the last job\n"
            "    runs-on: windows-latest\n"
            "env:\n"
            "  GLOBAL: value\n"
        )
        for name, expected in (
            ("one", "    runs-on: ubuntu-latest\n"),
            ("two", "    runs-on: macos-latest\n"),
            ("three", "    runs-on: windows-latest\n"),
        ):
            with self.subTest(job=name):
                self.assertEqual(expected, workflow_job(workflow, name))
        with self.subTest(job="no jobs: block"):
            with self.assertRaises(AssertionError):
                workflow_job("on:\n  one:\n    types: [published]\n", "one")
        with self.subTest(job="missing"):
            with self.assertRaises(AssertionError):
                workflow_job(workflow, "four")
        with self.subTest(job="a key under env:, not a job"):
            with self.assertRaises(AssertionError):
                workflow_job(workflow, "GLOBAL")

    def test_workflow_job_reads_only_job_headers_inside_jobs(self) -> None:
        for name, workflow, expected in (
            ("an empty job", "jobs:\n  one:\n  two:\n    runs-on: b\n", ""),
            ("an empty last job with no final newline", "jobs:\n  zero:\n    runs-on: a\n  one:", ""),
            (
                "the same name under on: before jobs:",
                "on:\n  one:\n    types: [published]\njobs:\n  one:\n    runs-on: real\n",
                "    runs-on: real\n",
            ),
            (
                "the same name under env: before jobs:",
                "env:\n  one: true\njobs:\n  one:\n    runs-on: real\n",
                "    runs-on: real\n",
            ),
            (
                "a key with no space after its colon",
                "jobs:\n  one:not_a_header\n    runs-on: fake\n  one:\n    runs-on: real\n",
                "    runs-on: real\n",
            ),
            ("a jobs: line with a comment", "jobs:  # all jobs\n  one:\n    runs-on: real\n", "    runs-on: real\n"),
        ):
            with self.subTest(workflow=name):
                self.assertEqual(expected, workflow_job(workflow, "one"))

    def test_insert_after_libfx_publish_step_works_when_publish_is_the_last_job(self) -> None:
        job = "jobs:\n  publish:\n    steps:\n      - name: Publish\n        run: echo publish"
        step = "      - run: echo done\n"
        for name, workflow, expected in (
            ("ends with a newline", job + "\n", job + "\n" + step),
            ("ends without a newline", job, job + "\n" + step),
            ("a top-level key follows", job + "\nenv:\n  GLOBAL: value\n", job + "\n" + step + "env:\n  GLOBAL: value\n"),
            ("a job header with a trailing space follows", job + "\n  later: \n", job + "\n" + step + "  later: \n"),
            (
                "the publish header has a trailing space",
                job.replace("  publish:\n", "  publish: \n") + "\n",
                job.replace("  publish:\n", "  publish: \n") + "\n" + step,
            ),
            (
                "the publish header has a comment",
                job.replace("  publish:\n", "  publish:  # npm\n") + "\n",
                job.replace("  publish:\n", "  publish:  # npm\n") + "\n" + step,
            ),
        ):
            with self.subTest(workflow=name):
                self.assertEqual(expected, insert_after_libfx_publish_step(workflow, step))

    def test_libfx_publish_guard_lets_only_stable_publish_a_tag_other_than_dev(
        self,
    ) -> None:
        self.assert_libfx_publish_step_is_guarded(
            PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        )

    def test_libfx_publish_step_check_ignores_a_trailing_unnamed_step(self) -> None:
        workflow = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        trailing_step = "      - run: echo done\n        env:\n          EXTRA: value\n"

        self.assert_libfx_publish_step_is_guarded(
            insert_after_libfx_publish_step(workflow, trailing_step)
        )

    def test_libfx_publish_step_check_rejects_env_moved_into_a_trailing_unnamed_step(
        self,
    ) -> None:
        workflow = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        broken = publish_env_moved_to_trailing_step(workflow)
        trailing = broken[broken.index("      - run: echo done\n") :]
        for line in ("        env:\n", "          NPM_TAG: ${{ needs.metadata.outputs.npm_tag }}\n", "          CHANNEL: ${{ needs.metadata.outputs.channel }}\n"):
            self.assertIn(line, trailing)

        # The guard fails on the missing env: line itself, not on a cut that
        # broke the workflow some other way.
        with self.assertRaisesRegex(AssertionError, r"^1 != 0 : "):
            self.assert_libfx_publish_step_is_guarded(broken)

    def test_moving_the_publish_env_moves_only_its_block(self) -> None:
        # With env: after run: |, the move must not cut from env: to the next
        # `        run: |` text in a later job: the guard would still fail on
        # that cut, so assertRaises would pass on a wrong match.
        workflow = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        step = workflow_step(workflow, LIBFX_PUBLISH_STEP_NAME)
        env = step[step.index("        env:\n") : step.index("        run: |\n")]
        reordered = workflow.replace(step, step.replace(env, "", 1).rstrip("\n") + "\n" + env + "\n", 1)
        self.assert_libfx_publish_step_is_guarded(reordered)
        expected = insert_after_libfx_publish_step(reordered.replace(env, "", 1), "      - run: echo done\n" + env)
        # Blank lines may move with the block; every other line must match.
        self.assertEqual(
            [line for line in expected.splitlines() if line.strip()],
            [line for line in publish_env_moved_to_trailing_step(reordered).splitlines() if line.strip()],
        )

    def test_moving_the_publish_env_keeps_its_comments_and_trailing_spaces(self) -> None:
        # A comment at the step key indent inside env: does not end the
        # block, so the whole block moves, and `env:  ` with trailing spaces
        # is an env: line.
        workflow = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        step = workflow_step(workflow, LIBFX_PUBLISH_STEP_NAME)
        for header in ("        env:\n        # note\n", "        env:  \n", "        env:\t# note\n"):
            with self.subTest(header=header):
                broken = workflow.replace(step, step.replace("        env:\n", header, 1), 1)
                moved = publish_env_moved_to_trailing_step(broken)
                trailing = moved[moved.index("      - run: echo done\n") :]
                self.assertTrue(trailing.startswith(f"      - run: echo done\n{header}"))
                for line in ("          NPM_TAG: ${{ needs.metadata.outputs.npm_tag }}\n", "          CHANNEL: ${{ needs.metadata.outputs.channel }}\n"):
                    self.assertIn(line, trailing)
                    self.assertNotIn(line, workflow_step(moved, LIBFX_PUBLISH_STEP_NAME))

    def test_moving_the_publish_env_needs_the_steps_own_env_line(self) -> None:
        # The move reads only the step's own `        env:` line, not a deeper
        # copy, so a step with no env: of its own fails as such, not on a
        # wrong cut.
        workflow = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        step = workflow_step(workflow, LIBFX_PUBLISH_STEP_NAME)
        broken = workflow.replace(step, step.replace("        env:\n", "        with:\n          env:\n", 1), 1)
        self.assertNotEqual(workflow, broken)
        with self.assertRaisesRegex(ValueError, "no env: line"):
            publish_env_moved_to_trailing_step(broken)

    def assert_libfx_publish_step_is_guarded(self, publish_libfx: str) -> None:
        publish_job = workflow_job(publish_libfx, "publish")
        publish_step = workflow_step(publish_job, LIBFX_PUBLISH_STEP_NAME)
        script_text = step_script(publish_step)

        # Step keys sit at indent 8 and the run script at indent 10, so this also
        # finds a second env: after run: |.
        step_lines = publish_step.splitlines()
        key_pattern = re.compile(r"""^( *)(["']?)([A-Za-z_][A-Za-z0-9_]*)\2\s*:\s*(.*?)\s*$""")
        step_keys = [
            (i, match.group(3), match.group(4))
            for i, match in enumerate(map(key_pattern.match, step_lines))
            if match and len(match.group(1)) == 8
        ]
        env_entries = [(i, rest) for i, key, rest in step_keys if key == "env"]
        self.assertEqual(1, len(env_entries), step_keys)
        env_start, env_rest = env_entries[0]
        self.assertTrue(
            env_rest == "" or env_rest.startswith("#"),
            f"the publish step's env: line is not a plain mapping: {env_rest!r}",
        )
        env_block = []
        for line in step_lines[env_start + 1 :]:
            if not line.strip() or line.strip().startswith("#"):
                continue
            if len(line) - len(line.lstrip()) <= 8:
                break
            env_block.append(line)
        env_keys = []
        for line in env_block:
            match = key_pattern.match(line)
            self.assertTrue(
                match and len(match.group(1)) == 10,
                f"the publish step's env block has a line that is not one plain key: {line!r}",
            )
            env_keys.append((match.group(3), match.group(4)))
        for name, value in (
            ("NPM_TAG", "${{ needs.metadata.outputs.npm_tag }}"),
            ("CHANNEL", "${{ needs.metadata.outputs.channel }}"),
        ):
            with self.subTest(env=name):
                self.assertEqual([value], [v for key, v in env_keys if key == name], env_keys)

        script_lines = [line.strip() for line in script_text.splitlines()]
        # The guard must run before anything else in the step, so nothing can
        # publish or change CHANNEL or NPM_TAG before it decides.
        self.assertEqual("set -euo pipefail", script_lines[0])
        self.assertTrue(
            script_lines[1].startswith('if [ "$CHANNEL" != stable ]'),
            f"the dev-tag guard is not the first command of the publish step: {script_lines[1]!r}",
        )
        guard_start = 1
        guard_end = script_lines.index("fi", guard_start) + 1
        guard = "\n".join(script_lines[guard_start:guard_end]) + "\n"

        cases = [
            ("stable", "latest", 0),
            ("stable", "dev", 0),
            ("dev", "dev", 0),
            ("dev", "latest", 1),
            ("dev", "", 1),
            ("", "latest", 1),
            ("", "dev", 0),
        ]
        for channel, npm_tag, want in cases:
            with self.subTest(channel=channel, npm_tag=npm_tag):
                result = subprocess.run(
                    ["bash", "-c", "set -euo pipefail\n" + guard],
                    env={"PATH": os.environ["PATH"], "CHANNEL": channel, "NPM_TAG": npm_tag},
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(want, result.returncode, result.stdout + result.stderr)

    def test_stable_release_is_the_only_workflow_with_signing_secrets(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        release_build = RELEASE_BUILD_WORKFLOW_PATH.read_text(encoding="utf-8")
        pgso = PGSO_WORKFLOW_PATH.read_text(encoding="utf-8")
        pgso_linux = PGSO_LINUX_WORKFLOW_PATH.read_text(
            encoding="utf-8"
        ) + PGSO_LINUX_X86_64_WORKFLOW_PATH.read_text(encoding="utf-8")
        dev_release = DEV_RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")

        self.assertIn("build:", release)
        self.assertIn("sign-macos-x86_64:", release)
        self.assertIn("sign-macos-arm64:", release)
        # Only the two parallel macOS signing jobs hold the signing secrets.
        self.assertEqual(2, release.count("environment: apple-signing"))
        self.assertNotIn("environment:", release_build)
        self.assertNotIn("secrets.APPLE_", release_build)
        intel_build = workflow_job(release_build, "build-macos-x86_64")
        self.assertNotIn("environment:", intel_build)
        self.assertNotIn("secrets.APPLE_", intel_build)
        self.assertNotIn("sign-stable-release:", pgso)
        self.assertNotIn("package_release", pgso)
        self.assertNotIn("environment: apple-signing", pgso)
        self.assertIn(
            "scripts/sign-and-notarize-macos.sh "
            '"$RUNNER_TEMP/fx-split-opt/fx"',
            release,
        )
        build_caller = workflow_job(release, "build")
        assert_pgso_caller_passes_only_google_client_secret(self, build_caller)
        self.assertIn("uses: ./.github/workflows/_release-build.yml", build_caller)
        self.assertIn("require_oauth_secret: true", build_caller)
        self.assertNotIn("package_release", build_caller)
        sign_x64 = workflow_job(release, "sign-macos-x86_64")
        sign_arm64 = workflow_job(release, "sign-macos-arm64")
        self.assertTrue(has_line(sign_x64, "needs: [check-version, build]"))
        self.assertTrue(has_line(sign_x64, "environment: apple-signing"))
        self.assertIn(
            'scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-macos-x86_64/fx"',
            sign_x64,
        )
        self.assertTrue(has_line(sign_arm64, "needs: [check-version, build]"))
        self.assertTrue(has_line(sign_arm64, "environment: apple-signing"))
        sign_release = sign_arm64
        self.assertIn(
            "needs: [check-version, build, package-linux, sign-macos-x86_64, sign-macos-arm64, verify-macos-x86_64, verify-release, sign-release]",
            release,
        )
        for removed_job in (
            "build-linux-aarch64",
            "build-linux-x86_64",
            "build-macos-arm64",
            "build-linux-aarch64-fast",
            "build-linux-x86_64-fast",
            "build-macos-arm64-fast",
            "build-macos-x86_64",
        ):
            self.assertNotIn(f"\n  {removed_job}:\n", release)
        workflow_call = trigger_blocks(pgso)["workflow_call"]
        aggregate = workflow_job(pgso, "aggregate")
        self.assertIn(
            "actions/checkout@11d5960a326750d5838078e36cf38b85af677262",
            sign_release,
        )
        self.assertIn(
            "actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093",
            sign_release,
        )
        self.assertIn(
            "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02",
            sign_release,
        )
        self.assertTrue(in_code_order(sign_arm64, SIGN_RELEASE_ORDERS[0]), SIGN_RELEASE_ORDERS[0])
        self.assertTrue(in_code_order(sign_x64, SIGN_RELEASE_ORDERS[1]), SIGN_RELEASE_ORDERS[1])
        for secret_name in SECRET_NAMES:
            secret_reference = f"${{{{ secrets.{secret_name} }}}}"
            self.assertIn(secret_reference, release)
            self.assertIn(secret_reference, sign_arm64)
            self.assertIn(secret_reference, sign_x64)
            self.assertNotIn(secret_name, release_build)
            self.assertNotIn(secret_name, workflow_call)
            self.assertNotIn(secret_name, aggregate)
            self.assertNotIn(secret_name, pgso)
            self.assertNotIn(secret_name, pgso_linux)
            self.assertNotIn(secret_name, dev_release)
        self.assertNotIn("sign-and-notarize-macos", release_build)
        self.assertNotIn("sign-and-notarize-macos", pgso)
        self.assertNotIn("sign-and-notarize-macos", dev_release)

    def test_a_local_uses_reads_a_yml_or_yaml_workflow_or_an_action_folder(self) -> None:
        workflows = REPO_ROOT / ".github" / "workflows"
        for name in ("pgso.yml", "pgso.yaml"):
            with self.subTest(name):
                self.assertEqual(workflows / name, local_uses_file(workflows / name))
        action = REPO_ROOT / ".github" / "actions" / "setup-pgso"
        self.assertEqual(action / "action.yml", local_uses_file(action))

    @staticmethod
    def _parse_uses_value(line: str) -> str | None:
        """Return the scalar value of a YAML `uses:` line, ignoring comments, or None."""
        match = re.match(r"^[ \t]*(?:-[ \t]+)?uses:(?:[ \t]+(.*))?$", line)
        if match is None:
            code = re.split(r"[ \t]+#", line, maxsplit=1)[0]
            return line.strip() if not line.lstrip().startswith("#") and re.search(r'(?:[{,\[]\s*["\']?uses["\']?|^[ \t]*(?:-[ \t]+)?["\']uses["\'])[ \t]*:', code) else None
        raw = (match.group(1) or "").strip()
        if not raw or raw.startswith("#"):
            return "uses:"
        if raw[0] in ("'", '"'):
            end = raw.find(raw[0], 1)
            if end == -1:
                return raw
            after = raw[end + 1 :]
            if after and re.match(r"[ \t]+#", after) is None:
                return raw
            return raw[1:end]
        return re.split(r"[ \t]+#", raw, maxsplit=1)[0].rstrip()

    @classmethod
    def _collect_workflow_uses(
        cls,
        entry_path: pathlib.Path,
        root: pathlib.Path = REPO_ROOT,
        entry_span: tuple[int, int] | None = None,
    ) -> tuple[set[pathlib.Path], list[str], list[tuple[pathlib.Path, int, str, str]]]:
        """Walk local `./` workflows and actions reachable from `entry_path`.

        Returns `(checked, mutable_references, external_references)`, reporting
        every external `uses:` entry not pinned to a 40-lowercase-hex commit SHA.
        """
        mutable_references: list[str] = []
        external_references: list[tuple[pathlib.Path, int, str, str]] = []
        pending = [(entry_path, entry_span)]
        checked: set[pathlib.Path] = set()
        while pending:
            path, span = pending.pop()
            if path in checked:
                continue
            if span is None:
                checked.add(path)
            text = path.read_text(encoding="utf-8")
            body, first = (text, 1) if span is None else (text[span[0] : span[1]], text.count("\n", 0, span[0]) + 1)
            for line_number, line in enumerate(body.splitlines(), start=first):
                value = cls._parse_uses_value(line)
                if value is None:
                    continue
                if value.startswith("./") and re.fullmatch(r"\./\S+", value):
                    pending.append((local_uses_file(root / value[2:]), None))
                    continue
                action, sep, ref = value.partition("@")
                if sep:
                    external_references.append((path, line_number, action, ref))
                if re.fullmatch(r"[^\s@'\"#]+@[0-9a-f]{40}", value) is None:
                    mutable_references.append(
                        f"{path.relative_to(root)}:{line_number}: {line.strip()}"
                    )
        return checked, mutable_references, external_references

    def test_pgso_release_chain_pins_every_external_action(self) -> None:
        checked, mutable_references, _ = self._collect_workflow_uses(RELEASE_WORKFLOW_PATH)
        for path in (
            RELEASE_BUILD_WORKFLOW_PATH,
            SETUP_LLVM_ACTION_PATH,
        ):
            self.assertIn(path, checked)
        self.assertEqual([], mutable_references)
        for pgso_path in (
            PGSO_WORKFLOW_PATH,
            PGSO_LINUX_WORKFLOW_PATH,
            PGSO_LINUX_X86_64_WORKFLOW_PATH,
        ):
            pgso_checked, pgso_mutable, _ = self._collect_workflow_uses(pgso_path)
            self.assertIn(PGSO_SETUP_ACTION_PATH, pgso_checked)
            self.assertEqual([], pgso_mutable)

    def test_release_dry_run_chain_pins_every_external_action(self) -> None:
        dry_run_path = REPO_ROOT / ".github" / "workflows" / "release-dry-run.yml"
        release_build_path = REPO_ROOT / ".github" / "workflows" / "_release-build.yml"
        checked, mutable_references, _ = self._collect_workflow_uses(dry_run_path)
        for path in (
            dry_run_path,
            release_build_path,
            REPO_ROOT / ".github" / "actions" / "setup-llvm" / "action.yml",
        ):
            self.assertIn(path, checked)
        self.assertEqual([], mutable_references)

    def test_publish_libfx_chain_pins_every_external_action(self) -> None:
        checked, mutable_references, external_references = self._collect_workflow_uses(
            PUBLISH_LIBFX_WORKFLOW_PATH
        )
        for action_name in ("setup-zig", "setup-llvm", "save-zig-cache"):
            self.assertIn(
                REPO_ROOT / ".github" / "actions" / action_name / "action.yml",
                checked,
            )
        self.assertEqual([], mutable_references)

        publish_bun_refs = {
            ref
            for path, _, action, ref in external_references
            if path == PUBLISH_LIBFX_WORKFLOW_PATH and action == "oven-sh/setup-bun"
        }
        _, _, pgso_external_references = self._collect_workflow_uses(PGSO_SETUP_ACTION_PATH)
        pgso_bun_refs = {
            ref for _, _, action, ref in pgso_external_references if action == "oven-sh/setup-bun"
        }
        self.assertEqual(1, len(pgso_bun_refs))
        pgso_bun_sha = next(iter(pgso_bun_refs))
        self.assertIsNotNone(re.fullmatch(r"[0-9a-f]{40}", pgso_bun_sha))
        self.assertEqual({pgso_bun_sha}, publish_bun_refs)

    def test_workflow_uses_pin_checker_accepts_only_40_hex_shas(self) -> None:
        import random

        rng = random.Random(20261227)
        lower_hex = "0123456789abcdef"
        upper_hex = "ABCDEF"
        non_hex = "ghijklmnopqrstuvwxyz"
        prefixes = ("    ", "      - ", "        ", "      -   ")
        comments = ("", " # v2", "   # pinned", "\t# note")

        def rand_hex(length: int) -> str:
            return "".join(rng.choice(lower_hex) for _ in range(length))

        def rand_action() -> str:
            parts = rng.choice((2, 2, 3))
            names = [f"seg{rng.randrange(1000)}" for _ in range(parts)]
            return "/".join(names)

        def wrap(text: str) -> str:
            quote = rng.choice(("", "'", '"'))
            return f"{quote}{text}{quote}" if quote else text

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            workflow = root / ".github" / "workflows" / "ci.yml"
            local_action = root / ".github" / "actions" / "helper" / "action.yml"
            local_workflow = root / ".github" / "workflows" / "sub.yaml"
            workflow.parent.mkdir(parents=True)
            local_action.parent.mkdir(parents=True)

            for trial in range(50):
                local_action_pinned = (trial % 2) == 0
                local_ref = rand_hex(40) if local_action_pinned else f"v{rng.randint(1, 9)}"
                local_action_line = f"      - uses: {wrap(f'{rand_action()}@{local_ref}')}"
                local_action.write_text(f"{local_action_line}\n", encoding="utf-8")
                local_workflow.write_text(
                    f"        uses: {rand_action()}@{rand_hex(40)} # ok\n"
                    f"        # uses: {rand_action()}@v1\n",
                    encoding="utf-8",
                )

                lines: list[str] = [
                    f"        uses: {wrap('./.github/actions/helper')}{rng.choice(comments)}",
                    f"    uses: ./.github/workflows/sub.yaml{rng.choice(comments)}",
                ]
                expected_mutable: list[str] = []
                if not local_action_pinned:
                    expected_mutable.append(
                        f".github/actions/helper/action.yml:1: {local_action_line.strip()}"
                    )

                # Valid pinned references and ignored comment lines.
                for _ in range(4):
                    valid_value = f"{rand_action()}@{rand_hex(40)}"
                    lines.append(
                        f"{rng.choice(prefixes)}uses: {wrap(valid_value)}{rng.choice(comments)}"
                    )
                    lines.append(f"        # uses: {wrap(f'{rand_action()}@v{rng.randint(1, 9)}')}")

                # Invalid references of every class must be reported.
                sha = rand_hex(40)
                pos = rng.randrange(40)
                upper_sha = sha[:pos] + rng.choice(upper_hex) + sha[pos + 1 :]
                bad_char_sha = sha[:pos] + rng.choice(non_hex) + sha[pos + 1 :]
                invalid_raws = [
                    wrap(f"{rand_action()}@v{rng.randint(1, 9)}"),
                    wrap(f"{rand_action()}@main"),
                    wrap(f"{rand_action()}@{rand_hex(rng.choice((7, 39)))}"),
                    wrap(f"{rand_action()}@{rand_hex(rng.choice((41, 64)))}"),
                    wrap(f"{rand_action()}@{upper_sha}"),
                    wrap(f"{rand_action()}@{bad_char_sha}"),
                    f"{rand_action()}@{sha} extra",
                    f"{rand_action()}@{sha}#nospace",
                    f'"{rand_action()}@{sha}" extra',
                    f"'{rand_action()}@{sha}'#nospace",
                    f'"{rand_action()}@{sha}',
                    f"'{rand_action()}@{sha}\"",
                    wrap(rand_action()),
                    wrap(f"{rand_action()}@"),
                    wrap(f"{rand_action()}@{sha}@{sha}"),
                ]
                for raw in invalid_raws:
                    line = f"{rng.choice(prefixes)}uses: {raw}"
                    lines.append(line)
                    expected_mutable.append(f".github/workflows/ci.yml:{len(lines)}: {line.strip()}")

                workflow.write_text("\n".join(lines) + "\n", encoding="utf-8")
                checked, mutable, _ = self._collect_workflow_uses(workflow, root=root)
                self.assertEqual({workflow, local_action, local_workflow}, checked)
                self.assertEqual(sorted(expected_mutable), sorted(mutable))

    @staticmethod
    def _is_privileged_job(top: dict[str, str] | None, body: str) -> bool:
        eff = top if (p := permissions_entries(body, "    ")) is None else p
        sec = r"\bsecrets\s*(?:\.\s*([A-Za-z_][A-Za-z0-9_]*)|\[)|(?:to|from)json\s*\([^)]*\bsecrets\b"
        return (
            not eff or any(v not in ("{}", "read-all") if k == "" else v not in ("read", "none") for k, v in eff.items())
            or key_value(body, "    ", "environment") is not None or key_value(body, "    ", "secrets") is not None
            or any((m.group(1) or "").upper() != "GITHUB_TOKEN" for line in body.splitlines() if not (line.lstrip().startswith("#") and "${{" not in line) for m in re.finditer(sec, line, re.I))
        )

    @classmethod
    def _audit_pinned_uses(cls, root: pathlib.Path = REPO_ROOT, full_files: tuple[pathlib.Path, ...] = ()) -> tuple[set[pathlib.Path], set[str], list[str], dict[str, set[str]]]:
        """Return `(checked, privileged_jobs, mutable_refs, action_shas)` for `full_files` and privileged jobs."""
        checked, privileged, mutable, shas = set(), set(), set(), {}
        def scan(target: pathlib.Path, span: tuple[int, int] | None = None) -> None:
            if target not in checked:
                seen, bad, ext = cls._collect_workflow_uses(target, root=root, entry_span=span)
                checked.update(seen)
                mutable.update(bad)
                for _, _, action, ref in ext:
                    shas.setdefault(action.lower(), set()).add(ref)
        for path in full_files:
            scan(path)
        for wf in workflow_files(root / ".github/workflows"):
            text = wf.read_text(encoding="utf-8")
            top = permissions_entries(text, "")
            for job, body in workflow_jobs(text).items():
                if cls._is_privileged_job(top, body):
                    privileged.add(f"{wf.name}:{job}")
                    scan(wf, workflow_job_span(text, job))
        return checked, privileged, sorted(mutable), shas

    @staticmethod
    def _sha_conflicts(action_shas: dict[str, set[str]]) -> dict[str, list[str]]:
        return {a: sorted(rs) for a, rs in sorted(action_shas.items()) if len(rs) != 1 or not re.fullmatch(r"[0-9a-f]{40}", next(iter(rs)))}

    def test_privileged_files_and_jobs_pin_every_external_action(self) -> None:
        gh = REPO_ROOT / ".github"
        full_files = (*(gh / "workflows" / n for n in ("_release-build.yml", "cdn-backfill.yml", "main-ci-rerun.yml", "maintenance.yml", "pr-retrigger-hint.yml")), DEV_RELEASE_WORKFLOW_PATH, gh / "actions/binary-size-report/action.yml", RELEASE_WORKFLOW_PATH, PUBLISH_LIBFX_WORKFLOW_PATH, gh / "actions/setup-zig/action.yml")
        expected_jobs = sorted((
            "_release-build.yml:build-macos-x86_64 _release-build.yml:build-split-opt cdn-backfill.yml:backfill dev.yml:build dev.yml:build-green dev.yml:deploy-web dev.yml:publish main-ci-rerun.yml:rerun-once maintenance.yml:macos-build maintenance.yml:prune nightly.yml:acp-live nightly.yml:binary-size-macos-build nightly.yml:dry-run-report nightly.yml:fuzz-1 "
            "nightly.yml:fuzz-2 nightly.yml:fuzz-3 nightly.yml:macos-e2e-report nightly.yml:pgso-stale-linux-arm64-report nightly.yml:pgso-stale-macos-arm64-report pgso-linux-arm64.yml:seed pgso-linux-x86_64.yml:seed pgso-macos-arm64.yml:seed pgso-weekly-e2e.yml:report pr-retrigger-hint.yml:hint pr.yml:binary-size publish-libfx.yml:publish "
            "release-dry-run.yml:report release.yml:build release.yml:release release.yml:sign-macos-arm64 release.yml:sign-macos-x86_64 release.yml:sign-release sign-macos-arm64-from-run.yml:sign-macos-arm64"
        ).split())
        checked, privileged, mutable, shas = self._audit_pinned_uses(full_files=full_files)
        self.assertLessEqual(set(full_files), checked)
        self.assertEqual(expected_jobs, sorted(privileged))
        self.assertTrue(shas)
        with self.subTest("mutable"):
            self.assertEqual([], mutable, f"{len(mutable)} mutable:\n" + "\n".join(mutable))
        with self.subTest("conflicts"):
            self.assertEqual({}, self._sha_conflicts(shas))

    def test_privileged_pin_audit_catches_planted_defects(self) -> None:
        sha1, sha2 = "a" * 40, "b" * 40
        triggers = (
            "    permissions:", "    permissions: {contents: write}", '    permissions:\n      contents: "write"', "    environment: prod", "    environment:\n      name: prod",
            "    secrets: inherit", '    secrets: "inherit"', "    secrets: { FOO: bar }", "    secrets:\n      K: x", '    run: echo "${{ secrets.API_KEY }}"',
            '    env: { A: "${{ SECRETS.FOO }}" }', "    run: ${{ secrets['FOO'] }}", "    run: ${{ toJSON(secrets) }}", '    run: echo "x # ${{ secrets.FOO }}"', "    # ${{ secrets.FOO }}",
        )
        a_yml = "\n".join((
            'on: push\npermissions:\n  contents: read\njobs:\n  ro:\n    steps:\n      # secrets.API_KEY\n      - run: |\n          environment: prod\n          echo "${{ secrets.GITHUB_TOKEN }}"\n      - uses: org/ro@v1',
            '  wr:\n    permissions:\n      actions: write\n    steps:\n      # - uses: org/c@v1\n      - uses: org/a@v1\n      - uses: ./.github/actions/helper\n      - uses:\n        org/m@v1\n      - {uses: org/f@v1}\n      - "uses": org/q@v1',
            *(f"  t{i}:\n{t}\n    uses: org/t{i}@v1" for i, t in enumerate(triggers)),
        )) + "\n"
        fixtures = {
            ".github/actions/helper/action.yml": "- uses: org/h@v1\n", ".github/workflows/a.yml": a_yml,
            ".github/workflows/b.yml": "on: push\npermissions: write-all\njobs:\n  all:\n    uses: org/b@v1\n  cleared:\n    permissions: {}\n    uses: org/ok@v1\n",
            ".github/workflows/c.yml": "on: push\njobs:\n  noperm:\n    uses: org/n@v1\n",
            "p1.yml": f"- uses: Org/Dup@{sha1}\n- uses: org/same@{sha1}\n", "p2.yml": f"- uses: org/dup@{sha2}\n- uses: org/same@{sha1}\n",
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for rel, content in fixtures.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(content, encoding="utf-8")
            checked, privileged, mutable, shas = self._audit_pinned_uses(root=root, full_files=(root / "p1.yml", root / "p2.yml"))
            self.assertEqual({root / "p1.yml", root / "p2.yml", root / ".github/actions/helper/action.yml"}, checked)
            self.assertEqual({"a.yml:wr", "b.yml:all", "c.yml:noperm", *(f"a.yml:t{i}" for i in range(len(triggers)))}, privileged)
            expected_mut = [
                ".github/actions/helper/action.yml:1: - uses: org/h@v1", ".github/workflows/b.yml:5: uses: org/b@v1", ".github/workflows/c.yml:4: uses: org/n@v1",
                ".github/workflows/a.yml:17: - uses: org/a@v1", ".github/workflows/a.yml:19: - uses:", ".github/workflows/a.yml:21: - {uses: org/f@v1}", '.github/workflows/a.yml:22: - "uses": org/q@v1',
                *(f".github/workflows/a.yml:{ln}: uses: org/t{i}@v1" for i, ln in enumerate((25, 28, 32, 35, 39, 42, 45, 48, 52, 55, 58, 61, 64, 67, 70))),
            ]
            self.assertEqual(sorted(expected_mut), mutable)
            self.assertEqual({"org/dup": [sha1, sha2]}, self._sha_conflicts({k: shas[k] for k in ("org/dup", "org/same")}))

    def test_privileged_pin_audit_fuzz(self) -> None:
        import random
        rng, asc, scopes = random.Random(0x20261228), "".join(chr(c) for c in range(32, 127)) + "\t", ("contents", "actions", "packages", "id-token", "issues")
        rhex, mcase = lambda n: "".join(rng.choices("0123456789abcdef", k=n)), lambda s: "".join(c.upper() if rng.getrandbits(1) else c for c in s)
        def gperm(ind: str) -> tuple[list[str], bool | None]:
            k, lv = rng.randrange(7), ("read", "write", "none")
            if k < 6: return ([], None) if k == 0 else ([f"{ind}permissions:{(' {}', ' read-all', ' write-all', rng.choice(('', ' #')), f' {{{rng.choice(scopes)}: {rng.choice(lv)}}}')[k - 1]}"], k > 2)
            ps = [(s, rng.choice(lv)) for s in rng.sample(scopes, rng.randint(1, 4))]
            return [f"{ind}permissions:", *(f"{ind}  {s}: {v}" for s, v in ps)], any(v == "write" for _, v in ps)
        def guses(act: str | None = None, sha: str | None = None) -> tuple[str, bool, str | None]:
            pre, q, c, a, s, k = rng.choice(("    ", "      - ", "        ")), rng.choice(("", "'", '"')), rng.choice(("", " # v4", "\t# p")), act or f"org/a{rng.randrange(50)}", sha or rhex(40), 0 if sha else rng.randrange(9)
            if k < 2: return (f"{pre}uses: {q}{a}@{s}{q}{c}", False, f"{a}@{s}") if k == 0 else (rng.choice((f"      # uses: {a}@v2", f"      - run: echo # {{uses: {a}@v2}}")), False, None)
            return (f"{pre}uses:" + rng.choice(("", " #")), f"{pre}{{uses: {a}@{rng.choice(('v2', s))}}}", f'{pre}"uses": {a}@v2', f"{pre}uses: '{a}@{s}" + rng.choice(("", '" x')), f"{pre}uses: {q}{a}@{s[:5]}{rng.choice('ABCDEF')}{s[6:]}{q}{c}", f"{pre}uses: {q}{a}@{rhex(rng.choice((7, 39, 41)))}{q}{c}", f"{pre}uses: {q}{a}@v2{q}{c}")[k - 2], True, None
        def gjob(tp: bool | None, tag: int) -> tuple[list[str], bool]:
            (jl, jp), je, js = gperm("    "), [] if rng.randrange(5) else rng.choice((["    environment: p"], ["    environment:", "      name: p"])), [] if rng.randrange(5) else rng.choice((["    secrets: inherit"], ["    secrets:", "      K: x"], ["    secrets: {K: x}"]))
            st = rng.choice((([], False), ([f"      - run: ${{{{ {mcase('secrets')}.{mcase('github_token')} }}}}"], False), (["      # secrets.X"], False), (["      # ${{ secrets.GITHUB_TOKEN }}"], False), (["      - run: |", "          environment: p"], False), (["      # ${{ secrets.X }}"], True), ([f"      - run: ${{{{ {mcase('secrets')}.X{tag} }}}}"], True), (["      - run: ${{ secrets['X'] }}"], True), ([f"      - run: ${{{{ {rng.choice(('toJSON', 'fromJSON'))}(secrets) }}}}"], True), (['      - run: "x # ${{ secrets.X }}"'], True)))
            return [*jl, *je, *js, "    steps:", *st[0]], ((True if tp is None else tp) if jp is None else jp) or bool(je or js) or st[1]
        with tempfile.TemporaryDirectory() as tmp:
            wf = pathlib.Path(tmp) / ".github/workflows/f.yml"
            wf.parent.mkdir(parents=True)
            for i in range(800):
                (tl, tp), (ul, mut, wu), s1, s2 = gperm(""), guses(), rhex(40), rhex(40)
                (body, want_p), raw = gjob(tp, i), rng.choice(("", "uses: ", "  - uses: ", "  {", '  "uses": ', "  # ")) + "".join(rng.choices(asc, k=rng.randrange(64)))
                pu, pv = self._parse_uses_value(ul), self._parse_uses_value(raw)
                self.assertEqual((want_p, True, True), (self._is_privileged_job(permissions_entries("\n".join(tl), ""), "\n".join(body) + "\n"), (pu is not None and re.fullmatch(r"[^\s@'\"#]+@[0-9a-f]{40}", pu) is None) if mut else pu == wu, pv is None if raw.lstrip().startswith("#") else pv is None or isinstance(pv, str)), (i, tl, body, ul, pu, raw, pv))
                pool = {f"o/x{n}": rng.choices(((s1, True), (s2, True), ("v2", False), (s1[:3] + "A" + s1[4:], False)), k=rng.randrange(4)) for n in range(rng.randrange(5))}
                self.assertEqual({k: sorted({r for r, _ in v}) for k, v in pool.items() if len({r for r, _ in v}) != 1 or not all(ok for _, ok in v)}, self._sha_conflicts({k: {r for r, _ in v} for k, v in pool.items()}), i)
                if i < 100:
                    ls, wp, wm, shs, sh2 = ["on: push", *tl, "jobs:"], set(), [], set(), (s1 if rng.getrandbits(1) else s1[:-1] + ("0" if s1[-1] != "0" else "1"))
                    for j in range(4):
                        (jb, priv), (u1, m1, _), sha = gjob(tp, j), guses(), (s1 if j % 2 == 0 else sh2)
                        ls += [f"  j{j}:", *jb, u1, guses(mcase("org/shared"), sha)[0]]
                        if priv: wp, wm, shs = wp | {f"f.yml:j{j}"}, wm + ([f".github/workflows/f.yml:{len(ls) - 1}: {u1.strip()}"] if m1 else []), shs | {sha}
                    wf.write_text("\n".join(ls) + "\n", encoding="utf-8")
                    gp, gm, gs = self._audit_pinned_uses(root=wf.parents[2])[1:]
                    self.assertEqual((wp, sorted(wm), shs, {"org/shared": sorted(shs)} if len(shs) > 1 else {}), (gp, gm, gs.get("org/shared", set()), self._sha_conflicts({k: v for k, v in gs.items() if k == "org/shared"})), i)


class LinuxReleaseWorkflowTests(unittest.TestCase):
    def release_job(self, name: str) -> str:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        return workflow_job(release, name)

    def test_release_ships_the_qualified_pgso_candidate_for_each_linux_target(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertNotIn("\n  build-linux:\n", release)
        self.assertNotIn("zig build -Doptimize=ReleaseSafe -Dtarget=${{ matrix.target }}", release)

        caller = self.release_job("build")
        self.assertIn("uses: ./.github/workflows/_release-build.yml", caller)
        self.assertIn("require_oauth_secret: true", caller)
        self.assertIn("enforce_artifact: true", caller)
        assert_pgso_caller_passes_only_google_client_secret(self, caller)
        build_workflow = RELEASE_BUILD_WORKFLOW_PATH.read_text(encoding="utf-8")
        triggers = trigger_blocks(build_workflow)
        self.assertIn("workflow_call", triggers)
        self.assertIn("name: split-opt-${{ matrix.target }}", build_workflow)

        package = self.release_job("package-linux")
        self.assertIn("needs: [check-version, build]", package)
        self.assertIn("runs-on: ${{ matrix.runner }}", package)
        for name, runner, arch, artifact in (
            ("linux-aarch64", "ubuntu-24.04-arm", "aarch64", "split-opt-aarch64-linux"),
            ("linux-x86_64", "ubuntu-24.04", "x86_64", "split-opt-x86_64-linux"),
        ):
            with self.subTest(name=name):
                self.assertIn(
                    f"          - name: {name}\n"
                    f"            runner: {runner}\n"
                    f"            arch: {arch}\n"
                    f"            artifact: {artifact}\n",
                    package,
                )
        self.assertIn('test "$(uname -m)" = "$ARCH"', package)
        self.assertIn("name: ${{ matrix.artifact }}", package)
        self.assertNotIn("environment:", package)
        self.assertTrue(in_code_order(package, PACKAGE_LINUX_ORDER))
        self.assertIn("ARCHIVE: fx-${{ matrix.name }}.tar.gz", package)
        self.assertIn("          name: fx-${{ matrix.name }}\n", package)

    def test_the_evidence_artifact_keeps_the_candidate_at_its_root(self) -> None:
        # package-linux reads candidate/fx and manifest.json from the root of
        # the evidence artifact, which is the folder `distributed aggregate`
        # writes them to.
        for workflow_path in (PGSO_LINUX_WORKFLOW_PATH, PGSO_LINUX_X86_64_WORKFLOW_PATH):
            with self.subTest(workflow=workflow_path.name):
                workflow = workflow_path.read_text(encoding="utf-8")
                aggregate = workflow_job(workflow, "aggregate")
                self.assertIn('--output-dir "$RUNNER_TEMP/fx-pgso-aggregate"', aggregate)
                evidence = workflow_step(aggregate, "      - name: Upload evidence\n")
                self.assertIn("        id: upload\n", evidence)
                self.assertIn("          path: ${{ runner.temp }}/fx-pgso-aggregate\n", evidence)
                logs = workflow_step(workflow, "      - name: Upload unit test logs\n")
                self.assertTrue(has_line(logs, "if: always()"))
                self.assertIn("${{ runner.temp }}/fx-pgso-unit-tests/logs\n", logs)
                self.assertIn("${{ runner.temp }}/fx-pgso-unit-tests/manifest.json\n", logs)
                self.assertNotIn("id: upload", logs)
                self.assertIn("needs: [driver-tests, unit-tests, candidate, benchmark-relink, differential, measure]", aggregate)

    def test_release_rejects_a_candidate_that_is_not_the_qualified_binary(self) -> None:
        package = self.release_job("package-linux")
        step = workflow_step(package, "      - name: Confirm the candidate is the qualified binary\n")
        script = step_script(step)
        qualified = hashlib.sha256(b"qualified").hexdigest()
        for shipped, expected_exit in ((b"qualified", 0), (b"rebuilt", 1)):
            with self.subTest(shipped=shipped):
                with tempfile.TemporaryDirectory(prefix="fx-linux-release-") as tmp:
                    root = pathlib.Path(tmp)
                    candidate = root / "fx-split-opt/fx"
                    candidate.parent.mkdir(parents=True)
                    candidate.write_bytes(shipped)
                    (root / "fx-split-opt/summary.json").write_text(
                        json.dumps({"output_sha256": qualified}),
                        encoding="utf-8",
                    )
                    result = subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", script],
                        cwd=root,
                        env=dict(os.environ, RUNNER_TEMP=str(root)),
                        capture_output=True,
                        text=True,
                    )
                    self.assertEqual(expected_exit, result.returncode, result.stderr)
                    if expected_exit:
                        self.assertIn("is not the qualified", result.stderr)


class IntelReleaseWorkflowTests(unittest.TestCase):
    """The Intel binary builds on Linux, sign-macos signs it with the arm64
    candidate, and an Intel Mac runs the signed archive before release."""

    def setUp(self) -> None:
        self.release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.release_build = RELEASE_BUILD_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.build = workflow_job(self.release_build, "build-macos-x86_64")
        self.build_caller = workflow_job(self.release, "build")
        self.sign = workflow_job(self.release, "sign-macos-x86_64")
        self.sign_arm64 = workflow_job(self.release, "sign-macos-arm64")
        self.verify = workflow_job(self.release, "verify-macos-x86_64")

    def test_builds_on_linux_with_the_release_flags(self) -> None:
        self.assertIn("uses: ./.github/workflows/_release-build.yml", self.build_caller)
        self.assertIn("require_oauth_secret: true", self.build_caller)
        self.assertIn("verify_intel_macos: false", self.build_caller)
        self.assertTrue(has_line(self.build, "runs-on: ubuntu-24.04", "    "))
        # The same shallow checkout as the macOS build had, so the build
        # number and commit that build.zig reads are the same.
        self.assertIn("      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4\n", self.build)
        self.assertNotIn("fetch-depth", self.build)
        setup = workflow_step(self.build, "      - name: Setup Zig\n")
        self.assertTrue(has_line(setup, 'version: "0.17.1"'))
        self.assertTrue(has_line(setup, "use-cache: false"))
        build = workflow_step(self.build, "      - name: Build\n")
        self.assertTrue(
            has_line(
                build,
                "FX_GOOGLE_OAUTH_CLIENT_SECRET: ${{ inputs.require_oauth_secret && secrets.FX_GOOGLE_OAUTH_CLIENT_SECRET || '' }}",
            )
        )
        self.assertTrue(has_line(build, "zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-macos"))
        self.assertNotIn("update-channel", self.build)
        upload = workflow_step(self.build, "      - name: Upload the unsigned Intel binary\n")
        # The release job downloads fx-*, so the unsigned binary never ships.
        self.assertTrue(has_line(upload, "name: unsigned-macos-x86_64"))

    def confirm_script(self) -> str:
        return step_script(workflow_step(self.sign, "      - name: Confirm the Intel binary is the one the build made\n"))

    def run_confirm(self, content: bytes, expected: str, archs: str = "x86_64") -> tuple[subprocess.CompletedProcess[str], pathlib.Path]:
        tmp = pathlib.Path(tempfile.mkdtemp(prefix="fx-intel-confirm-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(tmp)], check=False))
        binary = tmp / "fx-macos-x86_64" / "fx"
        binary.parent.mkdir()
        binary.write_bytes(content)
        binary.chmod(0o644)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        xcrun = bin_dir / "xcrun"
        xcrun.write_text(f"#!/bin/sh\ntest \"$1\" = lipo && test \"$2\" = -archs && echo {archs}\n")
        xcrun.chmod(0o755)
        shasum = bin_dir / "shasum"
        shasum.write_text('#!/bin/sh\ntest "$1 $2" = "-a 256" && sha256sum "$3"\n')
        shasum.chmod(0o755)
        result = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", self.confirm_script()],
            env=dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RUNNER_TEMP=str(tmp), EXPECTED_SHA256=expected),
            capture_output=True, text=True,
        )
        return result, binary

    def test_signs_only_the_bytes_the_build_checked(self) -> None:
        content = b"intel binary"
        good = hashlib.sha256(content).hexdigest()
        result, binary = self.run_confirm(content, good)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertTrue(os.access(binary, os.X_OK))
        for expected, archs in ((hashlib.sha256(b"other").hexdigest(), "x86_64"), ("", "x86_64"), (good, "arm64")):
            with self.subTest(expected=expected, archs=archs):
                result, binary = self.run_confirm(content, expected, archs)
                self.assertNotEqual(0, result.returncode)
                self.assertFalse(os.access(binary, os.X_OK))
        self.assertIn("EXPECTED_SHA256: ${{ needs.build.outputs.intel-sha256 }}", self.sign)
        self.assertIn("value: ${{ jobs.build-macos-x86_64.outputs.sha256 }}", self.release_build)
        self.assertIn("sha256: ${{ steps.binary.outputs.sha256 }}", self.build)

    def test_the_signed_archive_runs_on_an_intel_mac_before_release(self) -> None:
        self.assertTrue(has_line(self.verify, "runs-on: macos-15-intel", "    "))
        self.assertTrue(has_line(self.verify, "needs: [check-version, sign-macos-x86_64]", "    "))
        self.assertTrue(has_line(
            self.verify,
            "if: ${{ !cancelled() && needs.check-version.outputs.needed == 'true' && needs.sign-macos-x86_64.result == 'success' }}",
            "    ",
        ))
        self.assertIn('run: test "$(uname -m)" = x86_64', self.verify)
        verify = workflow_step(self.verify, "      - name: Verify notarized Intel binary\n")
        # It runs in every release, not only in a validation run.
        self.assertNotIn("if:", verify)
        binary = '"$RUNNER_TEMP/fx-macos-x86_64/unpacked/fx"'
        self.assertTrue(has_line(verify, f"codesign --verify --strict --check-notarization -R=notarized {binary}"))
        self.assertTrue(has_line(verify, f"python3 -m scripts.check_stable --run {binary}"))
        self.assertTrue(has_line(verify, f"{binary} --version"))
        self.assertTrue(has_line(verify, f"{binary} help"))
        download = workflow_step(self.verify, "      - name: Download the Intel release artifact\n")
        self.assertTrue(has_line(download, "name: fx-macos-x86_64"))
        self.assertIn("    needs: [check-version, build, package-linux, sign-macos-x86_64, sign-macos-arm64, verify-macos-x86_64, verify-release, sign-release]\n", self.release)

    def test_the_notarized_arm64_candidate_is_verified_on_every_release(self) -> None:
        sign_arm64 = workflow_job(self.release, "sign-macos-arm64")
        verify_cand = workflow_step(sign_arm64, "      - name: Verify notarized arm64 candidate\n")
        # Candidate notarization verification runs on every release, not only validate_only.
        self.assertNotIn("if:", verify_cand)
        self.assertNotIn("continue-on-error", verify_cand)
        self.assertTrue(has_line(verify_cand, 'binary="$RUNNER_TEMP/fx-split-opt/fx"'))
        self.assertTrue(has_line(verify_cand, 'codesign --verify --strict --check-notarization -R=notarized "$binary"'))
        self.assertTrue(has_line(verify_cand, 'python3 -m scripts.check_stable --run "$binary"'))
        self.assertTrue(has_line(verify_cand, '"$binary" --version'))
        self.assertTrue(has_line(verify_cand, '"$binary" help'))
        self.assertTrue(
            in_code_order(
                sign_arm64,
                (
                    "      - name: Sign and notarize stable release candidate\n",
                    "      - name: Verify notarized arm64 candidate\n",
                    "      - name: Package stable release candidate\n",
                ),
            )
        )
        verify_ctrl = workflow_step(sign_arm64, "      - name: Verify notarized arm64 signing control\n")
        self.assertTrue(
            has_line(verify_ctrl, "if: github.event_name == 'workflow_dispatch' && inputs.validate_only", "        ")
        )
        self.assertTrue(has_line(verify_ctrl, 'binary="$RUNNER_TEMP/fx-signing-control/fx"'))
        self.assertTrue(has_line(verify_ctrl, 'codesign --verify --strict --check-notarization -R=notarized "$binary"'))

    def test_the_unpack_step_refuses_an_archive_that_is_not_the_one_named(self) -> None:
        unpack = workflow_step(self.verify, "      - name: Unpack the archive it names\n")
        self.assertTrue(has_line(unpack, "shasum -a 256 -c fx-macos-x86_64.tar.gz.sha256"))
        self.assertTrue(has_line(unpack, "test -x unpacked/fx"))
        for key in ("if:", "continue-on-error"):
            self.assertNotIn(key, unpack)
        script = step_script(unpack)
        if subprocess.run(["sh", "-c", "command -v shasum"], capture_output=True).returncode != 0:
            self.skipTest("shasum is not installed")
        for case in ("good", "tampered", "not executable"):
            with self.subTest(case), tempfile.TemporaryDirectory(prefix="fx-intel-unpack-") as tmp:
                root = pathlib.Path(tmp)
                folder = root / "fx-macos-x86_64"
                package = root / "package"
                folder.mkdir()
                package.mkdir()
                fx = package / "fx"
                fx.write_bytes(b"signed intel binary")
                fx.chmod(0o644 if case == "not executable" else 0o755)
                for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
                    (package / name).write_text(name)
                subprocess.run(
                    ["tar", "-czf", "fx-macos-x86_64.tar.gz", "-C", str(package), "fx", "LICENSE", "THIRD_PARTY_NOTICES.md"],
                    cwd=folder, check=True,
                )
                digest = subprocess.run(
                    ["shasum", "-a", "256", "fx-macos-x86_64.tar.gz"], cwd=folder, check=True, capture_output=True, text=True,
                ).stdout
                (folder / "fx-macos-x86_64.tar.gz.sha256").write_text(digest)
                if case == "tampered":
                    with open(folder / "fx-macos-x86_64.tar.gz", "ab") as archive:
                        archive.write(b"x")
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", script],
                    env=dict(os.environ, RUNNER_TEMP=str(root)), capture_output=True, text=True,
                )
                self.assertEqual(case == "good", result.returncode == 0, result.stdout + result.stderr)

    def test_the_intel_steps_cannot_be_skipped(self) -> None:
        for name in (
            "Download the unsigned Intel binary",
            "Confirm the Intel binary is the one the build made",
            "Sign and notarize the Intel binary",
            "Package the Intel release binary",
            "Upload the Intel release artifact",
        ):
            with self.subTest(name):
                step = workflow_step(self.sign, f"      - name: {name}\n")
                self.assertNotIn("if:", step)
                self.assertNotIn("continue-on-error", step)

    def test_the_intel_archive_is_signed_in_parallel_without_waiting_on_arm64(self) -> None:
        # Intel and arm64 sign and notarize in parallel once _release-build.yml
        # finishes, without either signing job waiting on the other.
        self.assertTrue(has_line(self.sign, "needs: [check-version, build]", "    "))
        self.assertTrue(has_line(
            self.sign,
            "if: ${{ !cancelled() && needs.check-version.outputs.needed == 'true' && "
            "needs.build.result == 'success' }}",
            "    ",
        ))
        self.assertNotIn("sign-macos-arm64", self.sign.splitlines()[0])
        self.assertNotIn("sign-macos-x86_64", self.sign_arm64.splitlines()[0])
        order = [
            "      - name: Download the unsigned Intel binary\n",
            "      - name: Confirm the Intel binary is the one the build made\n",
            "      - name: Sign and notarize the Intel binary\n",
            "      - name: Package the Intel release binary\n",
            "      - name: Upload the Intel release artifact\n",
        ]
        positions = [step_index(self.sign, name) for name in order]
        self.assertEqual(sorted(positions), positions)
        arm64_order = [
            "      - name: Download eligible candidate\n",
            "      - name: Verify the arm64 bytes before signing\n",
            "      - name: Guard split-opt candidate\n",
            "      - name: Sign and notarize stable release candidate\n",
        ]
        arm64_positions = [step_index(self.sign_arm64, name) for name in arm64_order]
        self.assertEqual(sorted(arm64_positions), arm64_positions)

    def test_the_intel_archive_is_packaged_as_before(self) -> None:
        package = workflow_step(self.sign, "      - name: Package the Intel release binary\n")
        self.assertTrue(has_line(package, "tar -czf fx-macos-x86_64.tar.gz -C \"$package_dir\" fx LICENSE THIRD_PARTY_NOTICES.md"))
        self.assertTrue(has_line(package, "shasum -a 256 fx-macos-x86_64.tar.gz > fx-macos-x86_64.tar.gz.sha256"))
        upload = workflow_step(self.sign, "      - name: Upload the Intel release artifact\n")
        self.assertTrue(has_line(upload, "name: fx-macos-x86_64"))
        self.assertTrue(has_line(upload, "if-no-files-found: error"))


SIGN_FROM_RUN_WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "sign-macos-arm64-from-run.yml"
RELEASE_ARM64_COPIED_STEPS = (
    "      - name: Require native arm64 host\n",
    "      - name: Restore executable mode\n",
    "      - name: Package stable release candidate\n",
    "      - name: Upload stable release artifact\n",
)
SIGN_FROM_RUN_GUARD_STEP = "      - name: Confirm the run is a Release push run on main\n"
SIGN_FROM_RUN_HASH_STEP = "      - name: Confirm the candidate is the expected binary\n"
SIGN_FROM_RUN_CANDIDATE = '"$RUNNER_TEMP/fx-split-opt/fx"'
# The sign-from-run job's checkout step, its artifact download, and its
# signing command, each the start of a whole line at its indent.
SIGN_FROM_RUN_CHECKOUT = "      - uses: actions/checkout@"
SIGN_FROM_RUN_DOWNLOAD = "        uses: actions/download-artifact@"
SIGN_FROM_RUN_SIGN = "        run: scripts/sign-and-notarize-macos.sh "


def sign_from_run_fetches(job: str) -> tuple[int, int]:
    """Where the job's checkout and artifact download start. A comment or a
    deeper copy of either line is not the step, so a step that is gone
    raises instead of matching a mention of its action."""
    return step_index(job, SIGN_FROM_RUN_CHECKOUT), step_index(job, SIGN_FROM_RUN_DOWNLOAD)


def sign_from_run_signs(job: str) -> int:
    """Where the job's signing command starts, as the whole `run:` line of
    its step. A comment or a deeper copy is not the command."""
    return step_index(job, SIGN_FROM_RUN_SIGN)


def signs_only_after_hash(job: str) -> bool:
    """Whether the job signs only after its hash check: the signing step's
    whole `run:` line comes after the hash step, and no other line before the
    hash step names the signing script, in any form, such as a second sign
    step in a `run: |` block. A comment line is not a use (RULES M2)."""
    hash_at = step_index(job, SIGN_FROM_RUN_HASH_STEP)
    return hash_at < sign_from_run_signs(job) and first_code_line(job, "sign-and-notarize-macos.sh", 0, hash_at) == -1
GOOD_RUN_FIELDS = (
    ".github/workflows/release.yml",
    "push",
    "main",
    "vercel-labs/fx",
    "vercel-labs/fx",
    "1da8221cafc4df7893d5afd78ede6b93f1413837",
)


def step_code(step: str) -> list[str]:
    """The step's lines without whole-line comments or blank lines, so a
    comment before the next step does not count as part of this one."""
    return [line for line in step.splitlines() if line.strip() and not line.lstrip().startswith("#")]


def step_script(step: str) -> str:
    """The script of the step's `run: |` block, read from the whole line at
    the step key indent. A step that lost its `run:` raises instead of
    reading a deeper copy of the line in another key's block."""
    return run_script(step, "        ")


# The release's sign-macos job: each tuple's marks in the order they must run.
SIGN_RELEASE_ORDERS = (
    (
        "python3 -m scripts.release_guard check-candidate",
        'scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-split-opt/fx"',
        'tar -czf "$archive"',
    ),
    (
        "      - name: Confirm the Intel binary is the one the build made\n",
        'scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-macos-x86_64/fx"',
        "tar -czf fx-macos-x86_64.tar.gz",
    ),
)
# The release's package-linux job, in the order its marks must run.
PACKAGE_LINUX_ORDER = (
    'chmod +x "$RUNNER_TEMP/fx-split-opt/fx"',
    "      - name: Confirm the candidate is the qualified binary\n",
    "python3 -m scripts.release_guard check-candidate",
    'fx-split-opt/fx" --version',
    "tar -czf",
)


def in_code_order(job: str, marks: tuple[str, ...]) -> bool:
    """Whether each mark is in `job` and they come in this order. A step's
    whole name line (`      - name: ...\n`) is read with step_start, and
    any other mark at the first line that names it and is not a comment, in
    any form, so a comment left where a command was cannot stand in for it,
    and a second real use of it still counts (RULES M2). A missing mark of
    either kind is False."""
    positions = []
    for mark in marks:
        if mark.startswith("      - name: ") and mark.endswith("\n"):
            found = step_start(job, mark)
        else:
            found = first_code_line(job, mark)
        if found == -1:
            return False
        positions.append(found)
    return all(left < right for left, right in zip(positions, positions[1:]))


def moved_after_with_comment(job: str, mark: str) -> str:
    """`job` with the first code line that names `mark` commented out in place
    and the line itself moved to the job's end: a test's broken workflow in
    which only a comment is left where the command was."""
    start = first_code_line(job, mark)
    if start == -1:
        raise AssertionError(f"no code line names {mark!r}")
    end = job.index("\n", start) + 1
    line = job[start:end]
    indent = line[: len(line) - len(line.lstrip(" "))]
    return job[:start] + f"{indent}# {line.lstrip(' ')}" + job[end:] + line


class RawReadDecoyTests(unittest.TestCase):
    """These reads find a step's script or a command by its own line, not by
    a raw substring, so a comment or a deeper copy cannot stand in for the
    real line."""

    def test_a_step_that_lost_its_run_block_is_found(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        publish = PUBLISH_LIBFX_WORKFLOW_PATH.read_text(encoding="utf-8")
        sign_from_run = SIGN_FROM_RUN_WORKFLOW_PATH.read_text(encoding="utf-8")
        for workflow, job, name_line in (
            (release, "check-version", "      - name: Check if release needed\n"),
            (release, "package-linux", "      - name: Confirm the candidate is the qualified binary\n"),
            (release, "sign-macos-x86_64", "      - name: Confirm the Intel binary is the one the build made\n"),
            (release, "sign-macos-arm64", "      - name: Sign and notarize stable release candidate\n"),
            (publish, "publish", LIBFX_PUBLISH_STEP_NAME),
            (sign_from_run, "sign-macos-arm64", SIGN_FROM_RUN_GUARD_STEP),
            (sign_from_run, "sign-macos-arm64", SIGN_FROM_RUN_HASH_STEP),
        ):
            with self.subTest(step=name_line.strip()):
                step = workflow_step(workflow_job(workflow, job), name_line)
                self.assertTrue(step_script(step))
                # The `run:` key became another key whose block holds a
                # deeper copy of the line above the same script.
                broken = step.replace("        run: |\n", "        with:\n          script: |\n            run: |\n", 1)
                self.assertNotEqual(step, broken)
                with self.assertRaisesRegex(ValueError, "no step line"):
                    step_script(broken)

    def test_a_missing_mark_of_either_kind_is_out_of_order(self) -> None:
        # A missing step name line is False, as a missing command is, not a
        # ValueError.
        job = "    steps:\n      - run: echo hi\n"
        for order in (SIGN_RELEASE_ORDERS[1], PACKAGE_LINUX_ORDER, ("echo hi", "missing command")):
            with self.subTest(order=order[1]):
                self.assertFalse(in_code_order(job, order))
        package = workflow_job(RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8"), "package-linux")
        renamed = package.replace(PACKAGE_LINUX_ORDER[1], "      - name: Confirm the binary\n", 1)
        self.assertNotEqual(package, renamed)
        self.assertFalse(in_code_order(renamed, PACKAGE_LINUX_ORDER))

    def test_a_comment_left_where_a_command_was_is_not_the_command(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        sign_arm64 = workflow_job(release, "sign-macos-arm64")
        sign_x64 = workflow_job(release, "sign-macos-x86_64")
        package = workflow_job(release, "package-linux")
        for job, order, mark in (
            (sign_arm64, SIGN_RELEASE_ORDERS[0], SIGN_RELEASE_ORDERS[0][0]),
            (sign_x64, SIGN_RELEASE_ORDERS[1], SIGN_RELEASE_ORDERS[1][1]),
            (package, PACKAGE_LINUX_ORDER, PACKAGE_LINUX_ORDER[0]),
        ):
            with self.subTest(mark=mark):
                self.assertTrue(in_code_order(job, order))
                self.assertFalse(in_code_order(moved_after_with_comment(job, mark), order))


class ReleaseWorkflowStructureTests(unittest.TestCase):
    """release.yml read as YAML, so a file GitHub cannot load, or a key that
    the text checks above read from the wrong place, fails here."""

    # sign-macos runs when the arm64 build failed, so the Intel archive is
    # signed for the recovery path. Only release's implicit success() over
    # every job it needs stops a publish then: no status function belongs in
    # its condition.
    RELEASE_IF = (
        "needs.check-version.outputs.publish == 'true'"
        " && !(github.event_name == 'workflow_dispatch' && inputs.validate_only)"
    )
    RELEASE_NEEDS = [
        "check-version",
        "build",
        "package-linux",
        "sign-macos-x86_64",
        "sign-macos-arm64",
        "verify-macos-x86_64",
        "verify-release",
        "sign-release",
    ]

    def setUp(self) -> None:
        self.workflow = read_workflow(RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8"))

    def test_release_yml_is_a_workflow_github_can_load(self) -> None:
        self.assertIsInstance(self.workflow, dict)
        for key in ("name", "on", "jobs"):
            self.assertIn(key, self.workflow)
        jobs = self.workflow["jobs"]
        self.assertIsInstance(jobs, dict)
        self.assertIn("release", jobs)
        for name, job in jobs.items():
            with self.subTest(name):
                self.assertIsInstance(job, dict)
                needs = job.get("needs", [])
                needs = [needs] if isinstance(needs, str) else needs
                self.assertIsInstance(needs, list)
                for need in needs:
                    self.assertIn(need, jobs)
                    self.assertNotEqual(need, name)
                if "uses" in job:
                    # A job that calls a reusable workflow has no runner or steps.
                    self.assertIsInstance(job["uses"], str)
                    self.assertNotIn("runs-on", job)
                    self.assertNotIn("steps", job)
                    continue
                self.assertIsInstance(job.get("runs-on"), str)
                steps = job.get("steps")
                self.assertIsInstance(steps, list)
                self.assertTrue(steps)
                for step in steps:
                    self.assertIsInstance(step, dict)
                    self.assertEqual(1, ("uses" in step) + ("run" in step), step)

    def test_release_publishes_only_when_every_job_it_needs_passed(self) -> None:
        release = self.workflow["jobs"]["release"]
        self.assertEqual(release.get("if"), self.RELEASE_IF)
        self.assertIsNone(re.search(r"\b(?:always|cancelled|failure|success)\s*\(", release["if"]))
        self.assertEqual(release.get("needs"), self.RELEASE_NEEDS)
        self.assertEqual(release.get("environment"), "release")
        self.assertNotIn("continue-on-error", release)


class SignFromRunWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        release = RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.release_job = workflow_job(release, "sign-macos-arm64")
        self.workflow = SIGN_FROM_RUN_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.job = workflow_job(self.workflow, "sign-macos-arm64")

    def test_copied_steps_are_release_copies(self) -> None:
        for name_line in RELEASE_ARM64_COPIED_STEPS:
            with self.subTest(step=name_line.strip()):
                self.assertEqual(
                    step_code(workflow_step(self.release_job, name_line)),
                    step_code(workflow_step(self.job, name_line)),
                )
        for line in (
            "    runs-on: macos-15\n",
            "    environment: apple-signing\n",
            "      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4\n",
        ):
            self.assertIn(line, self.release_job)
            self.assertIn(line, self.job)

    def test_signing_runs_release_publish_command_with_the_same_secrets(self) -> None:
        name_line = "      - name: Sign and notarize stable release candidate\n"
        release_step = step_code(workflow_step(self.release_job, name_line))
        step = step_code(workflow_step(self.job, name_line))
        command = f"scripts/sign-and-notarize-macos.sh {SIGN_FROM_RUN_CANDIDATE}"
        self.assertIn("            " + command, release_step)
        self.assertEqual(
            ["        env:"]
            + [line for line in release_step if "secrets.APPLE_" in line]
            + ["        run: " + command],
            step,
        )

    def test_runs_only_on_main_outside_the_release_queue(self) -> None:
        self.assertTrue(has_line(self.workflow, "  workflow_dispatch:"))
        self.assertNotIn("\n  push:", self.workflow)
        self.assertTrue(has_line(self.job, "    if: github.ref == 'refs/heads/main'"))
        self.assertTrue(has_line(self.workflow, "  group: sign-macos-arm64-from-run"))
        self.assertNotIn("stable-release", self.workflow)
        self.assertIn("python3 -m scripts.release_guard check-candidate", self.release_job)
        self.assertNotIn("scripts.release_guard check-candidate", self.job)
        self.assertNotIn("scripts.pgso report", self.release_job)
        self.assertNotIn("scripts.pgso report", self.job)

    def test_the_run_guard_comes_before_checkout_and_download(self) -> None:
        guard = step_index(self.job, SIGN_FROM_RUN_GUARD_STEP)
        self.assertIsNone(re.search(r"(?m)^      - ", self.job[:guard]))
        checkout, download = sign_from_run_fetches(self.job)
        self.assertLess(guard, checkout)
        self.assertLess(guard, download)
        step = workflow_step(self.job, SIGN_FROM_RUN_GUARD_STEP)
        self.assertIn("GH_TOKEN: ${{ github.token }}", step)
        self.assertIn("RUN_ID: ${{ inputs.run_id }}", step)
        self.assertIn("run-id: ${{ inputs.run_id }}", self.job)

    def test_a_commented_out_checkout_download_or_signing_line_is_not_the_step(self) -> None:
        for line, read in (
            (SIGN_FROM_RUN_CHECKOUT, sign_from_run_fetches),
            (SIGN_FROM_RUN_DOWNLOAD, sign_from_run_fetches),
            (SIGN_FROM_RUN_SIGN, sign_from_run_signs),
        ):
            with self.subTest(line=line):
                indent = line[: len(line) - len(line.lstrip(" "))]
                broken = self.job.replace(line, f"{indent}# {line.lstrip(' ')}", 1)
                self.assertNotEqual(self.job, broken)
                with self.assertRaisesRegex(ValueError, "no step line"):
                    read(broken)

    def test_a_second_sign_step_before_the_hash_check_is_found(self) -> None:
        hash_at = step_index(self.job, SIGN_FROM_RUN_HASH_STEP)
        for early in (
            '      - name: Sign early\n        run: |\n          scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/early"\n',
            "      - name: Sign early\n        run: ./scripts/sign-and-notarize-macos.sh x\n",
        ):
            with self.subTest(early=early):
                self.assertFalse(signs_only_after_hash(self.job[:hash_at] + early + self.job[hash_at:]))
        # A comment that names the script before the hash check is no use.
        note = "      # scripts/sign-and-notarize-macos.sh runs after the hash check\n"
        self.assertTrue(signs_only_after_hash(self.job[:hash_at] + note + self.job[hash_at:]))

    def run_guard(self, fields: tuple[str, ...], run_id: str = "48386029908") -> subprocess.CompletedProcess[str]:
        script = step_script(workflow_step(self.job, SIGN_FROM_RUN_GUARD_STEP))
        with tempfile.TemporaryDirectory(prefix="fx-sign-from-run-") as tmp:
            root = pathlib.Path(tmp)
            calls = root / "gh-calls"
            fake_gh = root / "bin/gh"
            fake_gh.parent.mkdir()
            # The fake answers the guard's jq query with the fields in order;
            # the test of the query text below pins which fields it reads.
            fake_gh.write_text(
                "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$GH_CALLS\"\nprintf '%s' \"$FAKE_RUN_FIELDS\"\n",
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            result = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", script],
                cwd=root,
                env=dict(
                    os.environ,
                    PATH=f"{fake_gh.parent}:{os.environ['PATH']}",
                    GH_CALLS=str(calls),
                    GH_TOKEN="token",
                    FAKE_RUN_FIELDS="\n".join(fields),
                    RUN_ID=run_id,
                    REPOSITORY="vercel-labs/fx",
                    EXPECTED_HEAD_SHA=GOOD_RUN_FIELDS[-1],
                ),
                capture_output=True,
                text=True,
            )
            result.gh_calls = calls.read_text(encoding="utf-8") if calls.exists() else ""  # type: ignore[attr-defined]
            return result

    def test_the_run_guard_reads_each_field_it_checks(self) -> None:
        step = workflow_step(self.job, SIGN_FROM_RUN_GUARD_STEP)
        self.assertIn(
            "[.path, .event, .head_branch, .repository.full_name, .head_repository.full_name, .head_sha]",
            step,
        )
        self.assertIn('gh api "repos/$REPOSITORY/actions/runs/$RUN_ID"', step)
        self.assertIn("REPOSITORY: ${{ github.repository }}", step)
        self.assertIn("EXPECTED_HEAD_SHA: ${{ inputs.expected_head_sha }}", step)

    def test_the_run_guard_accepts_only_a_release_push_run_on_main(self) -> None:
        result = self.run_guard(GOOD_RUN_FIELDS)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("api repos/vercel-labs/fx/actions/runs/48386029908", result.gh_calls)  # type: ignore[attr-defined]
        bad_values = (
            ".github/workflows/ci.yml",
            "pull_request",
            "feature",
            "someone/fx",
            "someone/fx",
            "0" * 40,
        )
        for index, bad in enumerate(bad_values):
            fields = GOOD_RUN_FIELDS[:index] + (bad,) + GOOD_RUN_FIELDS[index + 1 :]
            with self.subTest(field=index, value=bad):
                result = self.run_guard(fields)
                self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        result = self.run_guard(GOOD_RUN_FIELDS[:4] + ("",) + GOOD_RUN_FIELDS[5:])
        self.assertEqual(1, result.returncode)

    def test_the_run_guard_refuses_a_run_id_that_is_not_a_number(self) -> None:
        for run_id in ("", "../../pulls/1", "48386029908/attempts/1"):
            with self.subTest(run_id=run_id):
                result = self.run_guard(GOOD_RUN_FIELDS, run_id=run_id)
                self.assertEqual(1, result.returncode)
                self.assertEqual("", result.gh_calls)  # type: ignore[attr-defined]

    def test_the_maintainer_hash_decides_not_the_manifest(self) -> None:
        step = workflow_step(self.job, SIGN_FROM_RUN_HASH_STEP)
        self.assertIn("EXPECTED_SHA256: ${{ inputs.expected_sha256 }}", step)
        self.assertNotIn("manifest", step)
        self.assertNotIn("summary", step)
        self.assertTrue(signs_only_after_hash(self.job))
        script = step_script(step)
        expected = hashlib.sha256(b"qualified").hexdigest()
        for shipped, given, expected_exit in (
            (b"qualified", expected, 0),
            (b"rebuilt", expected, 1),
            (b"qualified", expected.upper(), 1),
            (b"qualified", "", 1),
        ):
            with self.subTest(shipped=shipped, given=given):
                with tempfile.TemporaryDirectory(prefix="fx-sign-from-run-") as tmp:
                    root = pathlib.Path(tmp)
                    candidate = root / "fx-split-opt/fx"
                    candidate.parent.mkdir(parents=True)
                    candidate.write_bytes(shipped)
                    result = subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", script],
                        cwd=root,
                        env=dict(os.environ, RUNNER_TEMP=str(root), EXPECTED_SHA256=given),
                        capture_output=True,
                        text=True,
                    )
                    self.assertEqual(expected_exit, result.returncode, result.stdout + result.stderr)

    def test_no_step_runs_the_downloaded_candidate(self) -> None:
        code_lines = step_code(self.job)
        code = "\n".join(code_lines)
        self.assertNotIn("--version", code)
        self.assertNotIn(" help", code)
        self.assertNotIn("validate_only", "\n".join(step_code(self.workflow)))
        self.assertNotIn('"$binary"', code)
        self.assertNotIn("codesign --verify", code)
        for line in code_lines:
            code = line.strip().removeprefix("run: ")
            with self.subTest(line=code):
                self.assertFalse(code.startswith('"$RUNNER_TEMP/fx-split-opt'), code)
                self.assertNotIn('$("$RUNNER_TEMP', code)

    def test_the_signing_script_never_runs_the_binary(self) -> None:
        # Join continued lines, so an argument on its own line stays part of
        # the command that takes it.
        script = SCRIPT_PATH.read_text(encoding="utf-8").replace("\\\n", " ")
        uses = [line.strip() for line in script.splitlines() if "${binary_path}" in line]
        self.assertTrue(uses)
        for line in uses:
            with self.subTest(line=line):
                self.assertFalse(line.startswith('"${binary_path}"'), line)
                self.assertFalse(line.startswith("${binary_path}"), line)

    def test_mac_signing_refuses_changed_bytes_or_wrong_architecture(self) -> None:
        jobs = read_workflow(RELEASE_WORKFLOW_PATH.read_text(encoding="utf-8"))["jobs"]
        steps = jobs["sign-macos-arm64"]["steps"]
        names = [step.get("name") for step in steps]
        index = names.index("Verify the arm64 bytes before signing")
        self.assertLess(names.index("Download eligible candidate"), index)
        self.assertLess(index, names.index("Sign and notarize stable release candidate"))
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            directory = root / "fx-split-opt"
            binary = directory / "fx"
            binary.parent.mkdir(parents=True)
            expected = hashlib.sha256(b"verified").hexdigest()
            (directory / "summary.json").write_text(json.dumps({"output_sha256": expected}), encoding="utf-8")
            tool = root / "xcrun"
            tool.write_text('#!/bin/sh\ntest "$1" = lipo && test "$2" = -archs && echo "$ARCH"\n', encoding="utf-8")
            tool.chmod(0o700)
            for content, arch, valid in (
                (b"verified", "arm64", True),
                (b"changed", "arm64", False),
                (b"verified", "x86_64", False),
            ):
                with self.subTest(content=content, arch=arch):
                    binary.write_bytes(content)
                    env = dict(RUNNER_TEMP=tmp, ARCH=arch, PATH=tmp + os.pathsep + os.environ["PATH"])
                    result = subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", steps[index]["run"]],
                        env=env,
                        capture_output=True,
                    )
                    self.assertEqual(result.returncode == 0, valid, result.stderr)


if __name__ == "__main__":
    unittest.main()
