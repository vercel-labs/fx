from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts.tests.git_env import run_git
from scripts.tests.job_files import files_a_path_names, files_git_would_track, files_job_runs
from scripts.tests.workflow_text import workflow_jobs


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "detect-ci-need.sh"
GATED_STEP = re.compile(r"needs\.ci-need\.outputs\.([a-z_]+) == 'true'")
CHECK_OUTPUTS = frozenset({"acp", "libfx", "login_per_team", "managed_execution", "mcp", "subagent", "transcript_window"})
# The job that runs the detector. The files it runs decide every check, so a
# change to any of them starts every check.
DETECTOR_JOB = "ci-need"
GUARD_DEADLINE_SECONDS = 60
AUTHOR = {
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}


def files_each_gated_job_runs(root: pathlib.Path = REPO_ROOT) -> dict[str, set[str]]:
    """Map each ci-need output to the files of the repository at `root` that
    the jobs it gates run (`job_files.files_job_runs`), and that the detector's
    own job runs, for every output."""
    runs: dict[str, set[str]] = {}
    workflow = (root / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
    for job, body in workflow_jobs(workflow).items():
        text = "\n".join(line for line in body.splitlines() if not line.lstrip().startswith("#"))
        outputs = CHECK_OUTPUTS if job == DETECTOR_JOB else set(GATED_STEP.findall(text))
        files = files_job_runs(root, body) if outputs else set()
        for output in outputs if files else ():
            runs.setdefault(output, set()).update(files)
    return runs


def code_lines(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def subagent_job_model_folders(workflow: str) -> set[str]:
    """The tests/tla/ folders whose check.sh a job gated on the subagent
    output runs."""
    folders: set[str] = set()
    for body in workflow_jobs(workflow).values():
        code = code_lines(body)
        if "needs.ci-need.outputs.subagent == 'true'" in code:
            folders.update(re.findall(r"\btests/tla/([a-z_]+)/check\.sh\b", code))
    return folders


def comment_above_job(workflow: str, job: str) -> str:
    """The comment lines right above the header of `job`."""
    lines = workflow.splitlines()
    end = lines.index(f"  {job}:")
    start = end
    while start > 0 and lines[start - 1].startswith("  #"):
        start -= 1
    if start == end:
        raise AssertionError(f"no comment above job {job}")
    return "\n".join(lines[start:end])


def detector_header_part(output: str) -> str:
    """The paragraph of the detector's header comment that starts with
    `<output>:`."""
    header = SCRIPT_PATH.read_text(encoding="utf-8").split("\n\n", 1)[0]
    for paragraph in header.split("\n#\n"):
        if paragraph.startswith(f"# {output}:"):
            return paragraph
    raise AssertionError(f"no {output}: paragraph in the detector header")


def markdown_part(text: str, heading: str) -> str:
    """The text under `heading`, up to the next heading of the same level."""
    level = heading.split(" ", 1)[0]
    start = text.index(f"\n{heading}\n")
    end = text.find(f"\n{level} ", start + 1)
    return text[start : len(text) if end == -1 else end]


def contributing_subagent_list() -> str:
    """The sentence in CONTRIBUTING.md that names the subagent jobs, and the
    list of what starts them below it."""
    text = (REPO_ROOT / "CONTRIBUTING.md").read_text(encoding="utf-8")
    start = text.index("The `TLA+ subagent deep models`")
    intro, rest = text[start:].split("\n\n", 1)
    items = []
    for line in rest.splitlines():
        if not line.startswith("- "):
            break
        items.append(line)
    if not items:
        raise AssertionError("no list below the subagent jobs in CONTRIBUTING.md")
    return "\n".join([intro, *items])


class DetectCiNeedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        # The repository is a folder inside the private one, so a file a test
        # keeps beside it (`root.parent`) stays private too.
        self.root = pathlib.Path(self.temp.name) / "repo"
        self.root.mkdir()
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": self.temp.name,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        self.git("init", "-q")
        self.write("src/acp/server.zig", "pub fn serve() void {}\n")
        self.write("src/mcp/engine.zig", "pub fn run() void {}\n")
        self.write("README.md", "fx\n")
        self.base = self.commit("base")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def git(self, *args: str) -> str:
        return run_git(self.root, *args, **AUTHOR).strip()

    def write(self, path: str, content: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def detect(
        self, base: str | None = None, head: str = "HEAD", **env: str,
    ) -> tuple[int, dict[str, str], str]:
        output_path = self.root.parent / f"{self.root.name}-output"
        output_path.write_text("", encoding="utf-8")
        result = subprocess.run(
            ["bash", str(SCRIPT_PATH), base or self.base, head],
            cwd=self.root,
            env={**self.env, "GITHUB_OUTPUT": str(output_path), **env},
            capture_output=True,
            text=True,
        )
        outputs = dict(
            line.split("=", 1)
            for line in output_path.read_text(encoding="utf-8").splitlines()
        )
        output_path.unlink()
        return result.returncode, outputs, result.stdout + result.stderr

    def assert_needs(
        self,
        *,
        libfx: bool,
        mcp: bool,
        transcript_window: bool = False,
        subagent: bool = False,
        managed_execution: bool = False,
        acp: bool = False,
        login_per_team: bool = False,
        **env: str,
    ) -> str:
        code, outputs, text = self.detect(**env)
        self.assertEqual(0, code, text)
        self.assertEqual(
            {
                "libfx": str(libfx).lower(),
                "mcp": str(mcp).lower(),
                "transcript_window": str(transcript_window).lower(),
                "subagent": str(subagent).lower(),
                "managed_execution": str(managed_execution).lower(),
                "acp": str(acp).lower(),
                "login_per_team": str(login_per_team).lower(),
            },
            outputs,
            text,
        )
        return text

    def commit_each(
        self,
        paths: tuple[str, ...],
        *,
        libfx: bool,
        mcp: bool,
        transcript_window: bool = False,
        subagent: bool = False,
        managed_execution: bool = False,
        acp: bool = False,
        login_per_team: bool = False,
    ) -> None:
        for path in paths:
            with self.subTest(path=path):
                self.write(path, f"// {path}\n")
                self.commit(path)
                text = self.assert_needs(
                    libfx=libfx,
                    mcp=mcp,
                    transcript_window=transcript_window,
                    subagent=subagent,
                    managed_execution=managed_execution,
                    acp=acp,
                    login_per_team=login_per_team,
                )
                self.assertIn(path, text)
                self.base = self.git("rev-parse", "HEAD")

    def test_change_outside_both_checks_skips_them(self) -> None:
        self.write("README.md", "fx docs\n")
        self.write("docs/x.md", "note\n")
        self.write("src/ui/foo.zig", "pub fn draw() void {}\n")
        self.write("src/ui/composer.zig", "pub fn draw() void {}\n")
        self.write("src/core/agent/loop.zig", "pub fn run() void {}\n")
        self.write("src/wasm_term_main.zig", "pub fn main() void {}\n")
        self.write("tests/e2e/composer.test.ts", "test\n")
        self.write("tests/e2e/fixtures/fake-gateway.ts", "export {};\n")
        self.write(".github/workflows/macos.yml", "name: macOS\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False)

    def test_libfx_paths_need_only_the_libfx_check(self) -> None:
        self.commit_each((
            "sdk/durable.js",
            "sdk/tests/test-durable.mjs",
            "tests/tla/sdk/DurableSession.tla",
            "tests/tla/drivers/drive.mjs",
            "tests/tla/drivers/session-process.mjs",
            "tests/tla/drivers/sdk/ui-order.ts",
            "tests/tla/drivers/sdk/recovery-process.mjs",
            "src/napi_core_main.zig",
            "src/napi_fetch_state.zig",
            "src/wasm_core_main.zig",
            "src/core/hosts/host.zig",
            "src/core/session_manager/api.zig",
            "scripts/sdk-model-check.sh",
        ), libfx=True, mcp=False)

    def test_mcp_paths_need_only_the_mcp_check(self) -> None:
        self.commit_each((
            "src/mcp/engine.zig",
            "src/core/mcp_host/host.zig",
            "src/core/tool_bridge/bridge.zig",
            "src/core/mcp/config.zig",
            "src/core/shared/net_connect.zig",
            "tests/tla/mcp/Engine.tla",
            "tests/tla/mcp_host/Host.tla",
            "tests/tla/drivers/mcp/driver.ts",
            "tests/tla/drivers/mcp_host/sign-in.test.ts",
            "tests/e2e/fixtures/mcp-legacy-stdio.mjs",
            "tests/e2e/render-lab/tape.ts",
        ), libfx=False, mcp=True)

    def test_host_files_outside_the_mcp_folders_need_the_mcp_check(self) -> None:
        # The host models check these (HostSwap.tla, HostLifecycle.tla, SignIn.tla, ConfigEdit.tla).
        self.commit_each((
            "src/core/app/app_mcp_runtime.zig",
            "src/builtins/mcp.zig",
        ), libfx=False, mcp=True)

    def test_mcp_rules_helpers_need_only_the_mcp_check(self) -> None:
        self.commit_each((
            "tests/e2e/mcp-rules-paths.ts",
            "tests/e2e/fx-spawn.ts",
            "tests/e2e/conditional-guidance-oracle.ts",
        ), libfx=False, mcp=True)

    def test_modern_http_fixture_needs_the_mcp_and_subagent_checks(self) -> None:
        self.commit_each((
            "tests/e2e/fixtures/mcp-modern-http.ts",
        ), libfx=False, mcp=True, subagent=True)

    def test_native_keychain_needs_the_libfx_and_mcp_checks(self) -> None:
        self.commit_each((
            "src/core/hosts/native_keychain.zig",
        ), libfx=True, mcp=True, login_per_team=True)

    def test_other_host_and_mcp_fixture_files_keep_their_narrow_checks(self) -> None:
        self.commit_each((
            "src/core/hosts/host.zig",
        ), libfx=True, mcp=False)
        self.commit_each((
            "tests/e2e/fixtures/mcp-legacy-stdio.mjs",
        ), libfx=False, mcp=True)

    def test_acp_sessions_file_needs_libfx_and_acp_but_not_mcp(self) -> None:
        self.commit_each((
            "src/acp/sessions.zig",
        ), libfx=True, mcp=False, acp=True)

    def test_files_that_only_call_into_the_mcp_host_need_no_mcp_check(self) -> None:
        self.write("src/main.zig", "pub fn main() void {}\n")
        self.write("src/core/tooling/tool_runtime.zig", "pub fn run() void {}\n")
        self.write("src/core/app/app_render_runtime.zig", "pub fn draw() void {}\n")
        self.write("src/builtins/commands.zig", "pub fn list() void {}\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False)

    def test_the_eval_helpers_need_each_check_that_loads_them(self) -> None:
        self.commit_each(
            ("tests/evals/eval-helpers.ts",),
            libfx=False,
            mcp=True,
            transcript_window=True,
            subagent=True,
            managed_execution=True,
            acp=True,
        )

    def test_the_fake_gateway_needs_each_check_that_loads_it(self) -> None:
        self.commit_each(
            ("tests/e2e/tmux-helpers.ts", "tests/e2e/fixtures/held-replies.ts"),
            libfx=False,
            mcp=True,
            transcript_window=True,
            subagent=True,
            managed_execution=True,
            acp=True,
        )

    def test_the_saved_session_helpers_need_the_subagent_transcript_window_and_acp_checks(self) -> None:
        self.commit_each(
            ("tests/e2e/saved-sessions.ts",),
            libfx=False,
            mcp=False,
            transcript_window=True,
            subagent=True,
            acp=True,
        )

    def test_subagent_and_session_write_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/core/subagent/managed_owner.zig",
            "src/core/subagent/tool_host.zig",
            "src/core/session/session_adapter.zig",
            "src/core/agent/worker_runtime.zig",
            "src/core/agent/runtime/parallel_execution.zig",
            "tests/tla/subagent/StopMessage.tla",
            "tests/tla/subagent/check.sh",
            "tests/tla/session/SessionWrite.tla",
            "tests/tla/session/session-write.cfg",
            "tests/tla/session/LiveSessions.tla",
            "tests/tla/session/live-holds.cfg",
            "tests/tla/drivers/subagent/stop-message.test.ts",
            "tests/tla/drivers/session/write.test.ts",
            "tests/tla/drivers/session/live.test.ts",
            "src/core/app/app_session_runtime.zig",
            "tests/tla/turn_cancel/TurnCancel.tla",
            "tests/tla/turn_cancel/check.sh",
            "tests/tla/drivers/turn_cancel/full_disk.test.ts",
            "tests/tla/session/AcceptedInput.tla",
            "tests/tla/session/accepted-design-a.cfg",
            "tests/tla/drivers/session/accepted-input.test.ts",
            "tests/tla/session/check.sh",
            "src/core/app/input_submit_runtime.zig",
            "src/core/session/submission_state.zig",
            "tests/tla/submit_gate/SubmitRecord.tla",
            "tests/tla/submit_gate/record-design.cfg",
            "tests/tla/submit_gate/check.sh",
        ), libfx=False, mcp=False, subagent=True)

    def test_login_per_team_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/core/auth/oauth_session.zig",
            "src/core/auth/login_store.zig",
            "tests/tla/auth/LoginPerTeam.tla",
            "tests/tla/auth/LoginPerTeam-design-b.cfg",
            "tests/tla/auth/check.sh",
        ), libfx=False, mcp=False, login_per_team=True)

    def test_other_auth_callers_need_no_login_per_team_check(self) -> None:
        self.write("tests/tla/drivers/auth/login-per-team.test.ts", "test\n")
        self.write("tests/e2e/login-per-team.test.ts", "test\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, login_per_team=False)

    def test_widened_auth_callers_need_login_per_team_check(self) -> None:
        self.commit_each((
            "src/core/team_readiness/team_readiness.zig",
            "src/core/app/app_auth_runtime.zig",
            "src/core/app/app_callbacks.zig",
            "src/core/gateway/gateway_provider.zig",
            "src/core/gateway_endpoint/gateway_endpoint.zig",
            "src/core/cli/cli_surface.zig",
        ), libfx=False, mcp=False, login_per_team=True)

    def test_the_session_log_reserve_needs_the_libfx_and_subagent_checks(self) -> None:
        self.commit_each((
            "src/core/session_manager/log.zig",
            "src/core/session_manager/storage.zig",
        ), libfx=True, mcp=False, subagent=True)

    def test_the_session_batch_cut_back_needs_the_libfx_and_subagent_checks(self) -> None:
        self.commit_each((
            "src/core/session_manager/session.zig",
        ), libfx=True, mcp=False, subagent=True)

    def test_the_agent_views_runtime_needs_the_subagent_check(self) -> None:
        # This file holds the view's lent cards
        # (subagent/ViewWaits.tla) and the drop notice of a session change
        # or close (submit_gate/SubmitGate.tla NoSilentDrop), which the
        # subagent jobs check and drive.
        self.commit_each(("src/core/app/app_agents_runtime.zig",), libfx=False, mcp=False, subagent=True)

    def test_every_list_of_the_subagent_jobs_models_names_each_one(self) -> None:
        workflow = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        folders = subagent_job_model_folders(workflow)
        self.assertIn("submit_gate", folders)
        readme = (REPO_ROOT / "tests" / "tla" / "README.md").read_text(encoding="utf-8")
        lists = {
            "ci.yml comment": (comment_above_job(workflow, "tla-subagent-deep"), "tests/tla/{}/"),
            "detector header": (detector_header_part("subagent"), "tests/tla/{}/"),
            "CONTRIBUTING.md": (contributing_subagent_list(), "`tests/tla/{}/`"),
            "tests/tla/README.md intro": (readme.split("\n\n")[1], "{}"),
            "tests/tla/README.md CI part": (markdown_part(readme, "## Subagent and session-write models in CI"), "`{}/check.sh"),
        }
        for name, (text, form) in lists.items():
            for folder in sorted(folders):
                with self.subTest(list=name, folder=folder):
                    self.assertRegex(text, rf"(?<![\w/]){re.escape(form.format(folder))}(?![\w])")

    def test_every_file_a_gated_job_runs_starts_its_check(self) -> None:
        runs = files_each_gated_job_runs()
        self.assertEqual(CHECK_OUTPUTS, set(runs))
        for output, paths in sorted(runs.items()):
            for path in sorted(paths):
                with self.subTest(output=output, path=path):
                    # Each output changes the file anew, so no commit is empty.
                    self.write(path, f"// {output} {path}\n")
                    self.commit(path)
                    code, outputs, text = self.detect(base="HEAD~1")
                    self.assertEqual(0, code, text)
                    self.assertEqual("true", outputs[output], text)

    def test_gated_job_files_are_read_from_steps_and_followed_through_what_they_load(self) -> None:
        self.write(".github/workflows/ci.yml", """\
jobs:
  ci-need:
    runs-on: ubuntu-latest
  gated:
    steps:
      - if: needs.ci-need.outputs.subagent == 'true'
        run: |
          # tests/tla/commented/check.sh
          tests/tla/a/check.sh
          bun test ./tests/tla/drivers/a/x.test.ts
          file=./tests/tla/drivers/a/y.test.ts
          tests/tla/missing/check.sh
  ungated:
    steps:
      - run: tests/tla/b/check.sh
""")
        self.write("tests/tla/commented/check.sh", "true\n")
        self.write("tests/tla/a/check.sh", 'exec "$(dirname -- "$0")/beside.sh"\n# "$(dirname "$0")/commented.sh"\n')
        self.write("tests/tla/a/beside.sh", "true\n")
        self.write("tests/tla/a/commented.sh", "true\n")
        self.write("tests/tla/b/check.sh", "true\n")
        self.write("tests/tla/drivers/a/x.test.ts", "\n".join((
            'import { expect } from "bun:test";',
            'import { wait } from "../../../e2e/fixtures/helper";',
            'import { far } from "../../../../../outside";',
            '// import { old } from "./commented";',
            "",
        )))
        self.write("tests/tla/drivers/a/y.test.ts", 'const helper = await import("./z.mjs");\n')
        self.write("tests/tla/drivers/a/z.mjs", "export {};\n")
        self.write("tests/tla/drivers/a/commented.ts", "export {};\n")
        self.write("tests/e2e/fixtures/helper.ts", "export const wait = 1;\n")
        self.assertEqual(pathlib.Path(self.temp.name), self.root.parent)
        (self.root.parent / "outside.ts").write_text("export const far = 1;\n", encoding="utf-8")

        self.assertEqual(
            {"subagent": {
                "tests/tla/a/check.sh",
                "tests/tla/a/beside.sh",
                "tests/tla/drivers/a/x.test.ts",
                "tests/tla/drivers/a/y.test.ts",
                "tests/tla/drivers/a/z.mjs",
                "tests/e2e/fixtures/helper.ts",
            }},
            files_each_gated_job_runs(self.root),
        )

    def test_gated_job_folders_globs_named_helpers_and_package_scripts_are_followed(self) -> None:
        self.write(".github/workflows/ci.yml", """\
jobs:
  ci-need:
    runs-on: ubuntu-latest
  gated:
    steps:
      - if: needs.ci-need.outputs.mcp == 'true'
        run: |
          dir=./tests/tla/drivers/m
          tests/tla/m/check.sh
""")
        self.write("tests/tla/drivers/m/one.test.ts", "\n".join((
            'const { spawn } = await targetModule("rules-paths.ts");',
            "const helpers = await targetHelpers();",
            "",
        )))
        self.write("tests/tla/drivers/m/notes.md", "not loaded\n")
        self.write("tests/e2e/rules-paths.ts", 'import { bunSpawnFx } from "./fx-spawn";\n')
        self.write("tests/e2e/fx-spawn.ts", "export const bunSpawnFx = 1;\n")
        self.write("tests/e2e/tmux-helpers.ts", "export {};\n")
        self.write("tests/tla/m/check.sh", "\n".join((
            'for driver in ../drivers/m2/*/driver.ts; do bun "$driver"; done',
            "bun tests/tla/drivers/root.mjs",
            "bun run verify",
            "",
        )))
        self.write("tests/tla/m/package.json", '{"scripts": {"verify": "bun ../drivers/m3/verify.ts"}}\n')
        self.write("tests/tla/drivers/m2/a/driver.ts", "export {};\n")
        self.write("tests/tla/drivers/m2/a/other.ts", "export {};\n")
        self.write("tests/tla/drivers/root.mjs", "export {};\n")
        self.write("tests/tla/drivers/m3/verify.ts", "export {};\n")

        self.assertEqual(
            {"mcp": {
                "tests/tla/m/check.sh",
                "tests/tla/drivers/m/one.test.ts",
                "tests/e2e/rules-paths.ts",
                "tests/e2e/fx-spawn.ts",
                "tests/e2e/tmux-helpers.ts",
                "tests/tla/drivers/m2/a/driver.ts",
                "tests/tla/drivers/root.mjs",
                "tests/tla/drivers/m3/verify.ts",
            }},
            files_each_gated_job_runs(self.root),
        )

    def test_a_folder_or_glob_walk_counts_only_files_git_would_track(self) -> None:
        self.write(".gitignore", "node_modules/\n.zig-cache/\nzig-out/\n")
        self.write(".github/workflows/ci.yml", """\
jobs:
  ci-need:
    runs-on: ubuntu-latest
  gated:
    steps:
      - if: needs.ci-need.outputs.libfx == 'true'
        run: |
          npm ci --prefix sdk/node
          tests/tla/m/check.sh
""")
        self.write("sdk/node/test.mjs", "export {};\n")
        self.write("sdk/node/node_modules/pkg/index.js", "export {};\n")
        self.write("sdk/node/.zig-cache/o/cached.js", "export {};\n")
        self.write("sdk/node/zig-out/bin/built.js", "export {};\n")
        self.write("tests/tla/m/check.sh", 'for driver in ../drivers/m/*/driver.ts; do bun "$driver"; done\n')
        self.write("tests/tla/drivers/m/a/driver.ts", "export {};\n")
        self.write("tests/tla/drivers/m/node_modules/driver.ts", "export {};\n")

        self.assertEqual(
            {"libfx": {
                "sdk/node/test.mjs",
                "tests/tla/m/check.sh",
                "tests/tla/drivers/m/a/driver.ts",
            }},
            files_each_gated_job_runs(self.root),
        )

    def test_package_scripts_that_start_each_other_are_read_once(self) -> None:
        self.write(".github/workflows/ci.yml", """\
jobs:
  ci-need:
    runs-on: ubuntu-latest
  gated:
    steps:
      - if: needs.ci-need.outputs.subagent == 'true'
        run: tests/tla/m/check.sh
""")
        self.write("tests/tla/m/check.sh", "bun run first\n")
        self.write("tests/tla/m/package.json", json.dumps({"scripts": {
            "first": "bun run second && bun ../drivers/m/one.ts",
            "second": "bun run first",
        }}))
        self.write("tests/tla/drivers/m/one.ts", "export {};\n")
        # A child process with a deadline, so a loop fails the test instead
        # of holding CI.
        result = subprocess.run(
            [sys.executable, "-c", (
                "import json, pathlib, sys\n"
                "from scripts.tests.test_detect_ci_need import files_each_gated_job_runs\n"
                "runs = files_each_gated_job_runs(pathlib.Path(sys.argv[1]))\n"
                "print(json.dumps({output: sorted(paths) for output, paths in runs.items()}))\n"
            ), str(self.root)],
            cwd=REPO_ROOT, capture_output=True, text=True, timeout=GUARD_DEADLINE_SECONDS,
        )
        self.assertEqual(0, result.returncode, result.stderr[-2000:])
        self.assertEqual(
            {"subagent": ["tests/tla/drivers/m/one.ts", "tests/tla/m/check.sh"]},
            json.loads(result.stdout),
        )

    def write_guard_repository(self) -> set[str]:
        """A gated job that walks tests/tla/m/; returns the files the guard
        must find there."""
        self.write(".gitignore", "node_modules/\n")
        self.write(".github/workflows/ci.yml", """\
jobs:
  ci-need:
    runs-on: ubuntu-latest
  gated:
    steps:
      - if: needs.ci-need.outputs.subagent == 'true'
        run: bun test ./tests/tla/m
""")
        self.write("tests/tla/m/check.sh", "true\n")
        self.write("tests/tla/m/driver.ts", "export {};\n")
        self.write("tests/tla/m/node_modules/pkg.js", "export {};\n")
        return {"tests/tla/m/check.sh", "tests/tla/m/driver.ts"}

    def guard_in(self, **variables: str) -> dict[str, set[str]]:
        """The guard's answer for this test's repository, read anew in an
        environment with `variables` set."""
        files_git_would_track.cache_clear()
        self.addCleanup(files_git_would_track.cache_clear)
        with mock.patch.dict(os.environ, variables):
            return files_each_gated_job_runs(self.root)

    def test_the_guard_reads_its_own_repository_whatever_git_variables_are_set(self) -> None:
        expected = self.write_guard_repository()
        other = self.root.parent / f"{self.root.name}-other"
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(other)], check=True))
        # Its index holds a file that this repository has but ignores, so a
        # guard that reads the other index counts it.
        (other / "tests" / "tla" / "m" / "node_modules").mkdir(parents=True)
        (other / "tests" / "tla" / "m" / "node_modules" / "pkg.js").write_text("export {};\n", encoding="utf-8")
        run_git(other, "init", "-q")
        run_git(other, "add", "-A")
        run_git(other, "commit", "-q", "-m", "other", **AUTHOR)
        for variables in (
            {"GIT_DIR": str(other / ".git")},
            {"GIT_DIR": str(other / ".git"), "GIT_WORK_TREE": str(other)},
            {"GIT_INDEX_FILE": str(other / ".git" / "index")},
        ):
            with self.subTest(variables=sorted(variables)):
                self.assertEqual({"subagent": expected}, self.guard_in(**variables))

    def test_the_guard_applies_only_the_repository_gitignore_files(self) -> None:
        expected = self.write_guard_repository()
        personal = self.root.parent / f"{self.root.name}-personal"
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(personal)], check=True))
        (personal / "git").mkdir(parents=True)
        (personal / "ignore").write_text("check.sh\n", encoding="utf-8")
        (personal / "git" / "ignore").write_text("check.sh\n", encoding="utf-8")
        (personal / "gitconfig").write_text(f"[core]\n\texcludesFile = {personal / 'ignore'}\n", encoding="utf-8")
        cases = (
            ("global core.excludesFile", {"GIT_CONFIG_GLOBAL": str(personal / "gitconfig")}),
            ("default excludes file", {"XDG_CONFIG_HOME": str(personal), "HOME": str(personal)}),
        )
        for name, variables in cases:
            with self.subTest(name):
                self.assertEqual({"subagent": expected}, self.guard_in(**variables))
        with self.subTest("the clone's info/exclude"):
            (self.root / ".git" / "info").mkdir(exist_ok=True)
            (self.root / ".git" / "info" / "exclude").write_text("check.sh\n", encoding="utf-8")
            self.assertEqual({"subagent": expected}, self.guard_in())

    def test_the_tests_own_commits_ignore_personal_excludes(self) -> None:
        personal = self.root.parent / f"{self.root.name}-home"
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(personal)], check=True))
        for folder in (personal / "xdg" / "git", personal / ".config" / "git"):
            folder.mkdir(parents=True)
            (folder / "ignore").write_text("*.sh\n", encoding="utf-8")
        for name, variables in (
            ("XDG_CONFIG_HOME", {"XDG_CONFIG_HOME": str(personal / "xdg")}),
            ("HOME", {"HOME": str(personal), "XDG_CONFIG_HOME": ""}),
        ):
            with self.subTest(name), mock.patch.dict(os.environ, variables):
                path = f"tests/tla/{name.lower()}/check.sh"
                self.write(path, "true\n")
                self.commit(path)
                self.assertIn(path, self.git("ls-files").splitlines())

    def test_a_walk_yields_plain_repository_paths(self) -> None:
        self.write("tests/tla/m/check.sh", "true\n")
        self.write("tests/tla/m/driver.ts", "export {};\n")
        self.write("scripts/tool.py", "pass\n")
        files_git_would_track.cache_clear()
        self.addCleanup(files_git_would_track.cache_clear)
        everything = {"scripts/tool.py", "tests/tla/m/check.sh", "tests/tla/m/driver.ts"}
        under_tests = {"tests/tla/m/check.sh", "tests/tla/m/driver.ts"}
        for base, token, expected in (
            (self.root, ".", everything),
            (self.root, "./", everything),
            (self.root / "tests", "..", everything),
            (self.root, "./tests", under_tests),
            (self.root, "tests//tla/m", under_tests),
            (self.root, "./tests/tla/m/check.sh", {"tests/tla/m/check.sh"}),
        ):
            with self.subTest(token=token):
                self.assertEqual(expected, files_a_path_names(self.root, base, token))

    def test_managed_execution_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/core/execution/quiet_notice.zig",
            "src/core/execution/managed_execution.zig",
            "src/tools/shell/shell.zig",
            "src/tools/shell/format.zig",
            "tests/tla/managed_execution/QuietWait.tla",
            "tests/tla/managed_execution/check.sh",
            "tests/tla/drivers/managed_execution/walk.ts",
            "tests/tla/drivers/managed_execution/binary.ts",
            "tests/tla/drivers/managed_execution/lab.zig",
        ), libfx=False, mcp=False, managed_execution=True)

    def test_other_execution_and_tool_files_need_no_managed_execution_check(self) -> None:
        self.write("src/core/execution/command_runner.zig", "pub fn run() void {}\n")
        self.write("src/tools/fs/read.zig", "pub fn read() void {}\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, managed_execution=False)

    def test_shared_model_check_code_needs_each_check_that_loads_it(self) -> None:
        self.commit_each(
            ("tests/tla/lib/tlc.sh",), libfx=True, mcp=True, subagent=True, managed_execution=True, acp=True,
            login_per_team=True,
        )

    def test_other_session_and_agent_files_need_no_subagent_check(self) -> None:
        self.write("tests/tla/session/ShellSession.tla", "---- MODULE ShellSession ----\n")
        self.write("tests/tla/drivers/session/stream.test.ts", "test\n")
        self.write("src/core/agent/runtime/orchestrator.zig", "pub fn run() void {}\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, subagent=False)

    def test_transcript_window_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/ui/transcript/transcript_window.zig",
            "src/ui/transcript/transcript_window_shell.zig",
            "src/ui/transcript/transcript_window_runtime_tests.zig",
            "tests/tla/transcript_window/spec/TranscriptWindow.tla",
            "tests/tla/transcript_window/check.sh",
            "tests/tla/drivers/transcript_window/verify.ts",
        ), libfx=False, mcp=False, transcript_window=True)

    def test_acp_paths_need_only_the_acp_check(self) -> None:
        self.commit_each((
            "tests/tla/acp/AcpSpeed.tla",
            "tests/tla/acp/MCAcpSpeed.cfg",
            "tests/tla/acp/check.sh",
            "tests/tla/drivers/acp/speed/driver.ts",
            "tests/tla/drivers/acp/permission_modes/harness.ts",
        ), libfx=False, mcp=False, acp=True)

    def test_acp_code_needs_the_libfx_and_acp_checks(self) -> None:
        self.commit_each((
            "src/acp/libfx_steering.zig",
        ), libfx=True, mcp=False, acp=True)
        self.commit_each((
            "src/acp/server.zig",
            "src/acp/prompt.zig",
        ), libfx=True, mcp=False, acp=True, login_per_team=True)

    def test_acp_driver_folders_do_not_need_the_libfx_check(self) -> None:
        self.write("tests/tla/drivers/acp/speed/fixtures/plan.mjs", "export {};\n")
        self.commit("nested driver")

        self.assert_needs(libfx=False, mcp=False, acp=True)

    def test_the_rest_of_the_transcript_needs_no_model_check(self) -> None:
        self.write("src/ui/transcript/runtime.zig", "pub fn run() void {}\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, transcript_window=False)

    def test_shared_driver_code_needs_each_check_that_loads_it(self) -> None:
        self.commit_each(
            ("tests/tla/drivers/lib/context.ts", "tests/tla/drivers/lib/tlc.ts"),
            libfx=True,
            mcp=True,
            transcript_window=True,
            subagent=True,
            managed_execution=True,
            acp=True,
        )
        self.commit_each(
            ("tests/tla/drivers/graph.mjs",),
            libfx=True,
            mcp=True,
            transcript_window=True,
            managed_execution=True,
        )

    def test_build_and_check_inputs_need_every_check(self) -> None:
        self.commit_each((
            "build.zig",
            "build.zig.zon",
            ".github/workflows/ci.yml",
            "scripts/detect-ci-need.sh",
            "scripts/ci-diff-base.sh",
            "scripts/clean-git.sh",
            "scripts/download-tla2tools.sh",
            "scripts/download-verified.sh",
        ), libfx=True, mcp=True, transcript_window=True, subagent=True, managed_execution=True, acp=True,
            login_per_team=True)

    def test_a_helper_only_the_subagent_drivers_load_needs_only_that_check(self) -> None:
        self.commit_each(("tests/e2e/fixtures/shared-helpers.ts",), libfx=False, mcp=False, subagent=True)

    def test_mcp_driver_folders_do_not_need_the_libfx_check(self) -> None:
        self.write("tests/tla/drivers/mcp/scenarios/u01-wire.mjs", "export {};\n")
        self.commit("nested driver")

        self.assert_needs(libfx=False, mcp=True)

    def test_transcript_window_driver_folder_does_not_need_the_libfx_check(self) -> None:
        self.write("tests/tla/drivers/transcript_window/fixtures/trace.mjs", "export {};\n")
        self.commit("nested driver")

        self.assert_needs(libfx=False, mcp=False, transcript_window=True)

    def test_deleted_and_renamed_files_need_their_checks(self) -> None:
        self.git("mv", "src/acp/server.zig", "src/server.zig")
        self.git("rm", "-q", "src/mcp/engine.zig")
        self.commit("head")

        text = self.assert_needs(libfx=True, mcp=True, acp=True, login_per_team=True)
        self.assertIn("src/acp/server.zig", text)
        self.assertIn("src/mcp/engine.zig", text)

    def test_request_forces_every_check(self) -> None:
        text = self.assert_needs(
            libfx=True,
            mcp=True,
            transcript_window=True,
            subagent=True,
            managed_execution=True,
            acp=True,
            login_per_team=True,
            CI_NEED_REQUESTED="push to main",
        )
        self.assertIn("push to main", text)

    def test_unreadable_revision_fails_instead_of_skipping(self) -> None:
        code, outputs, text = self.detect(base="does-not-exist")

        self.assertNotEqual(0, code, text)
        self.assertEqual({}, outputs)
        self.assertIn("cannot read revision", text)

    def test_non_ascii_path_triggers_its_check(self) -> None:
        self.write("src/mcp/café.zig", "pub fn cafe() void {}\n")
        self.commit("non-ascii path")

        text = self.assert_needs(libfx=False, mcp=True)
        self.assertIn("src/mcp/café.zig", text)

    def test_quoted_path_triggers_its_check(self) -> None:
        self.write('src/core/subagent/a "quoted" name.zig', "pub fn run() void {}\n")
        self.commit("quoted path")

        text = self.assert_needs(libfx=False, mcp=False, subagent=True)
        self.assertIn('src/core/subagent/a "quoted" name.zig', text)

    def test_newline_in_path_triggers_its_check_without_crashing(self) -> None:
        self.write("src/ui/transcript/transcript_window_x\ny.zig", "pub fn draw() void {}\n")
        self.commit("newline path")

        text = self.assert_needs(libfx=False, mcp=False, transcript_window=True)
        self.assertIn("src/ui/transcript/transcript_window_x\ny.zig", text)

    def test_git_diff_failure_exits_nonzero(self) -> None:
        tree_sha = self.git("rev-parse", "HEAD^{tree}")
        obj_path = self.root / ".git" / "objects" / tree_sha[:2] / tree_sha[2:]
        obj_path.chmod(0o644)
        obj_path.unlink()

        code, outputs, text = self.detect()

        self.assertNotEqual(0, code, text)
        self.assertEqual({}, outputs)
        self.assertIn("git diff", text)
        self.assertIn("failed", text)


if __name__ == "__main__":
    unittest.main()
