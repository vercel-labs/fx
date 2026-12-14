from __future__ import annotations

import functools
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
from scripts.tests.workflow_text import workflow_jobs


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "detect-ci-need.sh"
GATED_STEP = re.compile(r"needs\.ci-need\.outputs\.([a-z_]+) == 'true'")
CHECK_OUTPUTS = frozenset({"acp", "libfx", "login_per_team", "managed_execution", "mcp", "subagent", "transcript_window"})
# A path a step or a shell script names: from the repository root, or from the
# script's folder with ./ or ../. It may be a file, a folder, or a glob.
PATH_TOKEN = re.compile(r"""(?:^|[\s"'=(])((?:\.\.?/|(?:scripts|sdk|tests)/)[\w./*-]*[\w*])""")
SCRIPT_BESIDE = re.compile(r"""\$\(dirname\b[^)]*\)/([\w.-]+\.sh)""")
BUN_RUN = re.compile(r"""\bbun\s+run\s+([\w:-]+)""")
# Only relative specifiers: a package such as bun:test or node:fs is not a
# file of this repository.
RELATIVE_IMPORT = re.compile(r"""(?:\bfrom\s+|\bimport\s*\(\s*|\bimport\s+)["'](\.\.?/[^"']+)["']""")
# tests/tla/drivers/lib/context.ts loads these from tests/e2e/ by name.
E2E_MODULE = re.compile(r"""\btargetModule\(\s*["']([^"']+)["']\s*\)""")
E2E_HELPERS = re.compile(r"""\btargetHelpers\(\s*\)""")
IMPORT_SUFFIXES = ("", ".ts", ".mjs", ".js")
GUARD_DEADLINE_SECONDS = 60
AUTHOR = {
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}
LOADABLE_SUFFIXES = (".ts", ".mjs", ".js", ".sh", ".py")


@functools.cache
def files_git_would_track(root: pathlib.Path) -> frozenset[str]:
    """Every file of the repository at `root` that git tracks or would track:
    committed, staged, or new and not ignored by the repository's own
    .gitignore files. Ignored output, such as node_modules/, .zig-cache/, and
    zig-out/, is left out; a user's global or per-clone excludes are not
    read. Read once for each root."""
    listed = run_git(root, "ls-files", "-z", "--cached", "--others", "--exclude-per-directory=.gitignore")
    return frozenset(path for path in listed.split("\0") if path)


def repository_path(root: pathlib.Path, candidate: pathlib.Path) -> str | None:
    """`candidate`'s plain path relative to `root`, with no ./ and no //, and
    "" for `root` itself; None when it is outside `root`."""
    try:
        relative = candidate.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return None
    return "" if relative == "." else relative


def repository_file(root: pathlib.Path, candidate: pathlib.Path) -> str | None:
    """`candidate`'s plain path relative to `root` when it is a file of that
    repository (`files_git_would_track`)."""
    relative = repository_path(root, candidate)
    if relative is None or not candidate.is_file():
        return None
    return relative if relative in files_git_would_track(root) else None


def files_a_path_names(root: pathlib.Path, base: pathlib.Path, token: str) -> set[str]:
    """The files of the repository at `root` that `token`, read from `base`,
    names: the file itself, every loadable file under a folder, or the files
    a glob matches."""
    target = base / token
    folder = repository_path(root, target)
    if folder is None:
        return set()
    if "*" in token:
        matches = [path for path in base.glob(token) if path.is_file()]
    elif target.is_dir():
        prefix = f"{folder}/" if folder else ""
        matches = [root / path for path in files_git_would_track(root)
                   if path.startswith(prefix) and path.endswith(LOADABLE_SUFFIXES)]
    else:
        matches = [target]
    return {found for path in matches if (found := repository_file(root, path))}


def files_shell_text_names(
    root: pathlib.Path, folder: pathlib.Path, text: str, started: set[tuple[pathlib.Path, str]] | None = None,
) -> set[str]:
    """The files that shell `text` run from `folder` names: paths from the
    repository root or from `folder`, scripts beside it through
    `$(dirname "$0")`, and the `package.json` scripts it starts with
    `bun run`. `started` holds the scripts already read, so scripts that
    start each other are read once."""
    named: set[str] = set()
    for token in PATH_TOKEN.findall(text):
        base = folder if token.startswith(".") else root
        named |= files_a_path_names(root, base, token)
    for name in SCRIPT_BESIDE.findall(text):
        if found := repository_file(root, folder / name):
            named.add(found)
    package = folder / "package.json"
    if package.is_file():
        scripts = json.loads(package.read_text(encoding="utf-8")).get("scripts", {})
        started = set() if started is None else started
        for name in BUN_RUN.findall(text):
            if name in scripts and (folder, name) not in started:
                started.add((folder, name))
                named |= files_shell_text_names(root, folder, scripts[name], started)
    return named


def files_one_file_loads(root: pathlib.Path, path: str) -> set[str]:
    """The files of the repository at `root` that `path` loads itself: a TS
    or JS file's relative imports and the tests/e2e/ helpers it loads by name,
    and what a shell script names (`files_shell_text_names`). Comment lines
    are left out."""
    source = root / path
    lines = [line for line in source.read_text(encoding="utf-8", errors="replace").splitlines()
             if not line.lstrip().startswith(("#", "//", "*"))]
    text = "\n".join(lines)
    loaded: set[str] = set()
    if path.endswith(IMPORT_SUFFIXES[1:]):
        for specifier in RELATIVE_IMPORT.findall(text):
            for suffix in IMPORT_SUFFIXES:
                found = repository_file(root, source.parent / f"{specifier}{suffix}")
                if found:
                    loaded.add(found)
                    break
        e2e = root / "tests" / "e2e"
        names = E2E_MODULE.findall(text) + (["tmux-helpers.ts"] if E2E_HELPERS.search(text) else [])
        loaded |= {found for name in names if (found := repository_file(root, e2e / name))}
    if path.endswith(".sh"):
        loaded |= files_shell_text_names(root, source.parent, text)
    return loaded


def files_and_what_they_load(root: pathlib.Path, named: set[str]) -> set[str]:
    """`named` and every file they load, and those load, in turn."""
    found = set(named)
    waiting = sorted(named)
    while waiting:
        for loaded in files_one_file_loads(root, waiting.pop()):
            if loaded not in found:
                found.add(loaded)
                waiting.append(loaded)
    return found


def files_each_gated_job_runs(root: pathlib.Path = REPO_ROOT) -> dict[str, set[str]]:
    """Map each ci-need output to the files of the repository at `root` that
    the jobs it gates run: the files and folders their steps name, comment
    lines left out, and every file those load (`files_one_file_loads`)."""
    named: dict[str, set[str]] = {}
    workflow = (root / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
    for body in workflow_jobs(workflow).values():
        text = "\n".join(line for line in body.splitlines() if not line.lstrip().startswith("#"))
        for output in set(GATED_STEP.findall(text)):
            named.setdefault(output, set()).update(files_shell_text_names(root, root, text))
    return {output: files_and_what_they_load(root, paths) for output, paths in named.items()}


class DetectCiNeedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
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
            "src/core/session/session_sink.zig",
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
        ), libfx=False, mcp=False, subagent=True)

    def test_login_per_team_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/core/auth/oauth_session.zig",
            "src/core/auth/login_store.zig",
            "tests/tla/auth/LoginPerTeam.tla",
            "tests/tla/auth/LoginPerTeam-design-b.cfg",
            "tests/tla/auth/check.sh",
        ), libfx=False, mcp=False, login_per_team=True)

    def test_the_session_log_writer_needs_the_subagent_and_login_per_team_checks(self) -> None:
        # The session's login item (`login_type`) is written there.
        self.commit_each((
            "src/core/session/session_adapter.zig",
        ), libfx=False, mcp=False, subagent=True, login_per_team=True)

    def test_other_auth_callers_need_no_login_per_team_check(self) -> None:
        self.write("src/core/app/app_auth_runtime.zig", "pub fn run() void {}\n")
        self.write("tests/tla/drivers/auth/login-per-team.test.ts", "test\n")
        self.write("tests/e2e/login-per-team.test.ts", "test\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, login_per_team=False)

    def test_the_session_log_reserve_needs_the_libfx_and_subagent_checks(self) -> None:
        self.commit_each((
            "src/core/session_manager/log.zig",
            "src/core/session_manager/storage.zig",
        ), libfx=True, mcp=False, subagent=True)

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
        (self.root.parent / "outside.ts").write_text("export const far = 1;\n", encoding="utf-8")
        self.addCleanup((self.root.parent / "outside.ts").unlink)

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
            "src/acp/server.zig",
            "src/acp/libfx_steering.zig",
        ), libfx=True, mcp=False, acp=True)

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
            mcp=False,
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

        text = self.assert_needs(libfx=True, mcp=True, acp=True)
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
