from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "detect-ci-need.sh"


class DetectCiNeedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": self.temp.name,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        self.git("init", "-q")
        self.write("src/acp/server.zig", "pub fn serve() void {}\n")
        self.write("src/mcp/engine.zig", "pub fn run() void {}\n")
        self.write("README.md", "fx\n")
        self.base = self.commit("base")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def git(self, *args: str) -> str:
        result = subprocess.run(
            ["git", *args], cwd=self.root, env=self.env, check=True,
            capture_output=True, text=True,
        )
        return result.stdout.strip()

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
        turns: bool = False,
        tui_leader: bool = False,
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
                "turns": str(turns).lower(),
                "tui_leader": str(tui_leader).lower(),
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
        turns: bool = False,
        tui_leader: bool = False,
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
                    turns=turns,
                    tui_leader=tui_leader,
                )
                self.assertIn(path, text)
                self.base = self.git("rev-parse", "HEAD")

    def test_change_outside_both_checks_skips_them(self) -> None:
        self.write("README.md", "fx docs\n")
        self.write("docs/x.md", "note\n")
        self.write("src/ui/foo.zig", "pub fn draw() void {}\n")
        self.write("src/ui/composer.zig", "pub fn draw() void {}\n")
        self.write("src/wasm_term_main.zig", "pub fn main() void {}\n")
        self.write("tests/e2e/composer.test.ts", "test\n")
        self.write("tests/e2e/fixtures/fake-gateway.ts", "export {};\n")
        self.write(".github/workflows/macos.yml", "name: macOS\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False)

    def test_libfx_paths_need_only_the_libfx_check(self) -> None:
        self.commit_each((
            "tests/tla/sdk/DurableSession.tla",
            "tests/tla/drivers/drive.mjs",
            "tests/tla/drivers/session-process.mjs",
            "tests/tla/drivers/sdk/ui-order.ts",
            "tests/tla/drivers/sdk/recovery-process.mjs",
            "src/core/hosts/host.zig",
            "scripts/sdk-model-check.sh",
        ), libfx=True, mcp=False)

    def test_libfx_code_a_turn_runs_through_needs_the_libfx_and_turn_checks(self) -> None:
        self.commit_each((
            "sdk/durable.js",
            "sdk/tests/test-durable.mjs",
            "src/napi_core_main.zig",
            "src/napi_fetch_state.zig",
            "src/wasm_core_main.zig",
        ), libfx=True, mcp=False, turns=True)

    def test_turn_paths_need_only_the_turn_check(self) -> None:
        self.commit_each((
            "src/libfx/lib.zig",
            "src/libfx/agent/loop.zig",
            "src/libfx/agent/runtime/turn_event.zig",
            "tests/tla/agent_runtime/TurnEvents.tla",
            "tests/tla/agent_runtime/TurnEventsTrace.tla",
            "tests/tla/agent_runtime/TurnEventsRules.tla",
            "tests/tla/agent_runtime/TurnRules.tla",
            "tests/tla/agent_runtime/MCTurnEvents.tla",
            "tests/tla/agent_runtime/turn-events.cfg",
            "tests/tla/agent_runtime/turn-events-mutation-late-event.cfg",
            "tests/tla/drivers/agent_runtime/turn_events.ts",
            "tests/tla/drivers/agent_runtime/turn_events_sdk.mjs",
        ), libfx=False, mcp=False, turns=True)

    def test_the_libfx_socket_model_and_its_rules_need_the_turn_check(self) -> None:
        self.commit_each((
            "tests/tla/libfx/Sockets.tla",
            "tests/tla/libfx/sockets.cfg",
            "tests/tla/drivers/libfx/sockets.ts",
            "tests/tla/drivers/libfx/sdk-run.mjs",
        ), libfx=False, mcp=False, turns=True)

    def test_the_libfx_startup_and_host_permission_need_the_socket_check(self) -> None:
        self.commit_each((
            "src/core/config/startup_state.zig",
        ), libfx=False, mcp=False, turns=True)
        self.commit_each((
            "src/core/hosts/js_host_permission.zig",
        ), libfx=True, mcp=False, turns=True)

    def test_the_turn_driver_acp_client_needs_the_acp_and_turn_checks(self) -> None:
        self.commit_each((
            "tests/tla/drivers/acp/turn_events/harness.ts",
        ), libfx=False, mcp=False, acp=True, turns=True)

    def test_other_agent_runtime_models_need_no_turn_check(self) -> None:
        self.write("tests/tla/agent_runtime/EmptyReply.tla", "---- MODULE EmptyReply ----\n")
        self.write("tests/tla/agent_runtime/check.sh", "#!/bin/sh\n")
        self.write("tests/tla/drivers/agent_runtime/driver.ts", "export {};\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, turns=False)

    def test_the_session_under_libfx_needs_the_session_write_and_turn_event_checks(self) -> None:
        # Every file under src/libfx/ is code a turn runs through, and the
        # session-write models check the session that lives there.
        self.commit_each(("src/libfx/session/session_adapter.zig",), libfx=False, mcp=False, subagent=True, turns=True)

    def test_the_subagent_logic_under_libfx_needs_the_subagent_and_turn_event_checks(self) -> None:
        # Every file under src/libfx/ is code a turn runs through, and the
        # subagent models check the subagent logic that lives there.
        self.commit_each(("src/libfx/subagent/managed_owner.zig",), libfx=False, mcp=False, subagent=True, turns=True)

    def test_the_mcp_core_under_libfx_needs_the_mcp_and_turn_event_checks(self) -> None:
        # Every file under src/libfx/ is code a turn runs through, and the MCP
        # core, the engine's core and its client protocol live there.
        self.commit_each(
            ("src/libfx/mcp/config.zig", "src/libfx/mcp/core/engine.zig", "src/libfx/mcp/protocol/wire.zig"),
            libfx=False,
            mcp=True,
            turns=True,
        )

    def test_mcp_paths_need_only_the_mcp_check(self) -> None:
        self.commit_each((
            "src/mcp/engine.zig",
            "src/core/mcp_host/host.zig",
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
            "tests/e2e/conditional-guidance-oracle.ts",
        ), libfx=False, mcp=True)

    def test_modern_http_fixture_needs_the_mcp_and_subagent_checks(self) -> None:
        self.commit_each((
            "tests/e2e/fixtures/mcp-modern-http.ts",
        ), libfx=False, mcp=True, subagent=True)

    def test_native_keychain_needs_the_libfx_and_mcp_checks(self) -> None:
        self.commit_each((
            "src/core/hosts/native_keychain.zig",
        ), libfx=True, mcp=True)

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
        ), libfx=True, mcp=False, acp=True, turns=True)

    def test_files_that_only_call_into_the_mcp_host_need_no_mcp_check(self) -> None:
        self.write("src/main.zig", "pub fn main() void {}\n")
        self.write("src/host/tools/tool_runtime.zig", "pub fn run() void {}\n")
        self.write("src/core/app/app_render_runtime.zig", "pub fn draw() void {}\n")
        self.write("src/builtins/commands.zig", "pub fn list() void {}\n")
        self.commit("head")

        # src/main.zig publishes the TUI's settings to its leader socket each UI tick.
        self.assert_needs(libfx=False, mcp=False, tui_leader=True)

    def test_the_eval_helpers_need_each_check_that_loads_them(self) -> None:
        self.commit_each(
            ("tests/evals/eval-helpers.ts",),
            libfx=False,
            mcp=True,
            transcript_window=True,
            subagent=True,
            managed_execution=True,
            acp=True,
            tui_leader=True,
        )

    def test_the_fake_gateway_needs_each_check_that_loads_it(self) -> None:
        self.commit_each(
            ("tests/e2e/tmux-helpers.ts",),
            libfx=False,
            mcp=True,
            transcript_window=True,
            subagent=True,
            managed_execution=True,
            acp=True,
            tui_leader=True,
        )

    def test_the_saved_session_helpers_need_the_subagent_and_transcript_window_checks(self) -> None:
        self.commit_each(
            ("tests/e2e/saved-sessions.ts",),
            libfx=False,
            mcp=False,
            transcript_window=True,
            subagent=True,
        )

    def test_the_session_storage_needs_the_libfx_and_storage_socket_checks(self) -> None:
        self.commit_each(("src/core/session_storage/storage.zig",), libfx=True, mcp=False, subagent=True)

    def test_the_session_format_needs_the_libfx_storage_socket_and_turn_checks(self) -> None:
        # Every file under src/libfx/ is code a turn runs through.
        self.commit_each(("src/libfx/session_manager/api.zig",), libfx=True, mcp=False, subagent=True, turns=True)

    def test_the_storage_socket_model_and_driver_need_only_the_session_write_check(self) -> None:
        self.commit_each((
            "tests/tla/session_manager/StorageSocket.tla",
            "tests/tla/session_manager/StorageSocket-mutant-cut_is_noop.cfg",
            "tests/tla/session_manager/check.sh",
            "tests/tla/drivers/session_manager/storage-socket.test.ts",
            "tests/tla/drivers/session_manager/storage_socket_lab.zig",
        ), libfx=False, mcp=False, subagent=True)

    def test_subagent_and_session_write_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/host/subagent/tool_host.zig",
            "tests/tla/subagent/StopMessage.tla",
            "tests/tla/subagent/check.sh",
            "tests/tla/session/SessionWrite.tla",
            "tests/tla/session/session-write.cfg",
            "tests/tla/session/LiveSessions.tla",
            "tests/tla/session/live-holds.cfg",
            "tests/tla/drivers/subagent/stop-message.test.ts",
            "tests/tla/drivers/session/write.test.ts",
            "tests/tla/drivers/session/live.test.ts",
        ), libfx=False, mcp=False, subagent=True)

    def test_agent_files_the_subagent_models_check_need_the_subagent_and_turn_checks(self) -> None:
        self.commit_each((
            "src/libfx/agent/worker_runtime.zig",
            "src/libfx/agent/runtime/parallel_execution.zig",
        ), libfx=False, mcp=False, subagent=True, turns=True)

    def test_managed_execution_paths_need_only_that_check(self) -> None:
        self.commit_each((
            "src/core/shared/quiet_notice.zig",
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
        )

    def test_other_session_and_agent_files_need_no_subagent_check(self) -> None:
        self.write("tests/tla/session/ShellSession.tla", "---- MODULE ShellSession ----\n")
        self.write("tests/tla/drivers/session/stream.test.ts", "test\n")
        self.write("src/libfx/agent/runtime/orchestrator.zig", "pub fn run() void {}\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False, subagent=False, turns=True)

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
        ), libfx=True, mcp=False, acp=True, turns=True)

    def test_tui_leader_socket_code_needs_the_acp_check(self) -> None:
        self.commit_each((
            "src/core/app/tui_leader_connection.zig",
            "src/core/app/tui_served_session.zig",
            "src/core/app/app_session_leader_runtime.zig",
        ), libfx=False, mcp=False, acp=True, tui_leader=True)

    def test_tui_publish_points_need_the_tui_leader_check(self) -> None:
        self.commit_each(("src/core/app/app_session_runtime.zig",), libfx=False, mcp=False, subagent=True, tui_leader=True)
        self.commit_each(("src/main.zig",), libfx=False, mcp=False, tui_leader=True)

    def test_tui_leader_drivers_need_the_acp_and_tui_leader_checks(self) -> None:
        self.commit_each((
            "tests/tla/drivers/acp/tui_leader/join.ts",
            "tests/tla/drivers/acp/tui_leader/publish.ts",
            "tests/tla/drivers/acp/tui_leader/socket.ts",
        ), libfx=False, mcp=False, acp=True, tui_leader=True)

    def test_protocol_code_needs_the_libfx_and_acp_checks(self) -> None:
        self.commit_each((
            "src/protocol/acp/types.zig",
            "src/protocol/jsonrpc.zig",
            "src/protocol/fx/sh_fx.zig",
            "src/protocol/spec/sh-fx.md",
        ), libfx=True, mcp=False, acp=True)

    def test_acp_driver_folders_do_not_need_the_libfx_check(self) -> None:
        self.write("tests/tla/drivers/acp/speed/fixtures/plan.mjs", "export {};\n")
        self.commit("nested driver")

        self.assert_needs(libfx=False, mcp=False, acp=True)

    def test_the_tui_message_shadow_needs_the_acp_check(self) -> None:
        self.commit_each((
            "src/core/app/app_callbacks.zig",
            "src/core/app/tui_messages.zig",
        ), libfx=False, mcp=False, acp=True)

    def test_other_tui_app_files_need_no_acp_check(self) -> None:
        self.write("src/core/app/app_worker_runtime.zig", "pub fn run() void {}\n")
        self.write("src/core/app/app_input_runtime.zig", "pub fn read() void {}\n")
        self.commit("head")

        self.assert_needs(libfx=False, mcp=False)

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
            turns=True,
            tui_leader=True,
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
        ), libfx=True, mcp=True, transcript_window=True, subagent=True, managed_execution=True, acp=True, turns=True, tui_leader=True)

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

        text = self.assert_needs(libfx=True, mcp=True, acp=True, turns=True)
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
            turns=True,
            tui_leader=True,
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
        self.write('src/libfx/session/a "quoted" name.zig', "pub fn run() void {}\n")
        self.commit("quoted path")

        text = self.assert_needs(libfx=False, mcp=False, subagent=True, turns=True)
        self.assertIn('src/libfx/session/a "quoted" name.zig', text)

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
