const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const json_depth = @import("../shared/json_depth.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const experiment_build = @import("../config/experiment_build.zig");
const toolbox = @import("../tooling/toolbox.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const std_builtin = @import("builtin");
const command_admission = @import("../permissions/command_admission.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const startup_state = @import("../config/startup_state.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const ui_render = @import("../../ui/render.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const skill_loading = @import("../skills/skill_loading.zig");
const startup_credential_read = @import("../auth/startup_credential_read.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const command_auth = @import("../auth/command_auth.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const command_environment = @import("../execution/command_environment.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const managed_execution_contract = @import("../execution/managed_execution_contract.zig");
const context_contract = @import("../workspace/context_contract.zig");
const workspace_diagnostics = @import("../workspace/diagnostics.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const provider_set = @import("../gateway/provider_set.zig");
const process_provider = @import("../execution/process_provider.zig");
const host = @import("../hosts/host.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const decision_line = @import("decision_line.zig");
const process_group = @import("../shared/process_group.zig");
const signal_disposition = @import("../shared/signal_disposition.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const http_pool = @import("../shared/http_pool.zig");
const gateway_client = @import("../../gateway/client.zig");
const image_attachments = @import("../images/image_attachments.zig");
const hooks = @import("../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const closer = @import("../agent/runtime/closer.zig");
const select_watch = @import("../shared/select_watch.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const config_runtime = @import("../config/config_runtime.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const cli_config = @import("cli_config.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const agent_run_flags = @import("agent_run_flags.zig");
const flag_placement = @import("flag_placement.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const output_contracts = @import("../output/output_contracts.zig");
const mcp_elicitation_interaction = @import("../mcp/elicitation_interaction.zig");
const mcp_elicitation = @import("../mcp/elicitation.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const recovery_policy = @import("../recovery/recovery.zig");
const session_runtime = @import("../session/session.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const session_codec = @import("../session/session_codec.zig");
const session_store = @import("../session/session_store.zig");
const session_adapter = @import("../session/session_adapter.zig");
const resume_folder = @import("../session/resume_folder.zig");
const session_sink = @import("../session/session_sink.zig");
const session_callbacks = @import("../agent/runtime/session_callbacks.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_child_store = @import("../session/session_child_store.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const subagent_agent_adapter = @import("../subagent/agent_adapter.zig");
const subagent_authority = @import("../subagent/authority.zig");
const subagent_domain = @import("../subagent/domain.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_reports = @import("../subagent/reports.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const subagent_usage = @import("../subagent/usage_ledger.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const local_time = @import("../shared/local_time.zig");
const ask_tool_call_json = @import("ask_tool_call_json.zig");
const observation = @import("../agent/runtime/observation.zig");
const test_builtin_gateway = if (std_builtin.is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const builtin_tools = @import("../../builtins/tools.zig");
const shell_projection = @import("../../builtins/shell_projection.zig");
const tool_projection_mod = @import("../tooling/tool_projection.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_args = @import("../tooling/tool_args.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const tool_call_identities = @import("../mcp/tool_call_identities.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const mcp_call_capability = @import("../tool_bridge/tool_bridge.zig").capability;
const mcp_call_bridge = @import("../tool_bridge/tool_bridge.zig").bridge;
const sandbox_policy = @import("../runner/runner.zig");
const host_target = @import("../hosts/target.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const web_fetch_runtime = @import("../tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../tooling/web_search_runtime.zig");
const types = @import("../shared/types.zig");
const history_range = @import("../shared/history_range.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const ask_presentation = @import("../../ui/ask_presentation.zig");
const ui_terminal = @import("../../ui/terminal/terminal.zig");
const url_opener = @import("../hosts/url_opener.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const ImageAttachment = types.ImageAttachment;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const SessionRuntime = session_runtime.SessionRuntime;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const WorkerEvent = worker_runtime.WorkerEvent;
const WorkerRuntime = worker_runtime.WorkerRuntime;

const ShellAction = enum {
    run,
    interact,
    stop,
};

const supports_headless_interrupt = switch (std_builtin.target.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

const HeadlessInterruptInstallError = error{HeadlessInterruptBusy};
const headless_interrupt_exit_code: u8 = 130;

/// SIGINT is the user's Ctrl+C, which cancels the turn as Esc does. SIGTERM
/// and SIGHUP close fx instead: the closer saves every request in flight
/// marked clean and leaves the turn open for the next launch, then stops the
/// hook groups and ends fx by the signal (`closer.zig`,
/// `tests/tla/recovery/HeadlessClose.tla` CloseResumes, InterruptCancels).
const headless_interrupt = if (supports_headless_interrupt) struct {
    var coordinator_mutex: std.Io.Mutex = .init;
    var coordinator_active = false;
    var cancel_requested = std.atomic.Value(bool).init(false);
    /// Set when `noteTerminalHangUp` uses `cancel_requested` to stop an open
    /// turn on a dead terminal, so `Scope.restore` does not re-raise `SIGINT`
    /// and exit 130 instead of 129.
    var hangup_cancel = std.atomic.Value(bool).init(false);
    /// The turns whose cancel this process's session logs keep. Ctrl+C asks
    /// for the mark of the run's one turn, `ask_turn` (D108).
    var turn_marks: session_adapter.TurnMarks = .{};
    /// The host turn id of the run's prompt: each install of the handler
    /// takes the next, so a cancel of one run never speaks for another.
    var ask_turn = std.atomic.Value(u64).init(0);
    var test_after_reset_before_install: if (std_builtin.is_test) ?*const fn () void else void =
        if (std_builtin.is_test) null else {};
    var test_after_restore: if (std_builtin.is_test) ?*const fn () void else void =
        if (std_builtin.is_test) null else {};

    fn handle(_: std.posix.SIG) callconv(.c) void {
        // After a close signal, the closer saves the turn open and ends fx by that signal. A cancel now would end
        // the turn the close leaves open for the next launch (`tests/tla/recovery/HeadlessClose.tla` CloseResumes).
        if (closer.closeTaken()) return;
        // Stops the hook groups too, so a hook that runs after the cancel (SessionEnd) ends with the turn (RULES D7). A
        // cancel stops only what the turns own: fx's own children, a terminal or a server, are left to fx's exit,
        // which ends each by its own stop (`tests/tla/recovery/HeadlessClose.tla` CancelScope).
        hooks_host.killLiveGroups();
        cancel_requested.store(true, .seq_cst);
        // The session's cancel marker writes the turn's durable cancel
        // mark; this handler only asks for it and wakes the marker: atomic
        // stores and one write(2) (D108).
        turn_marks.request(ask_turn.load(.seq_cst));
        // A wait of the presentation for a terminal that does not read ends
        // too, so the cancel ends fx ask at once (RULES P2).
        ask_presentation.stopWaitingForTerminal();
    }

    /// The close's last step when `closer.start` succeeds: the terminal gets
    /// back what the presentation set, then fx ends by the signal. Kept off
    /// `sigaction` so its traced paste drop does not enter the signal-handler
    /// call graph; `closer.onCloserThread()` still guards tracing because
    /// `closer.handler` invokes `Finish` directly if a signal arrives after
    /// `closer.claimExit()` (`tests/tla/theme/TerminalColors.tla` GivesBack).
    fn closeFinishOnThread(sig: std.posix.SIG) callconv(.c) void {
        // A close waits for no paste's end (RULES P2); its queued rest is dropped.
        // On the closer thread this is plain code, and the drop is traced.
        ask_presentation.dropOpenPasteAtClose(closer.onCloserThread());
        ask_presentation.giveBackTerminal();
        hooks_host.exitBySignal(sig);
    }

    /// Fallback `sigaction` handler when the closer thread cannot start: drops
    /// any queued open-paste input directly without tracing, matching
    /// `ask_presentation.dropOpenPasteAtClose(false)` without creating an IR
    /// call edge to `dropQueuedInputTraced` (`tests/tla/theme/TerminalColors.tla`
    /// GivesBack).
    fn closeFinishInSignal(sig: std.posix.SIG) callconv(.c) void {
        if (ask_presentation.paste_marks.holdsTerminalAtExit()) {
            _ = io_mod.dropQueuedInput(std.posix.STDIN_FILENO);
        }
        ask_presentation.giveBackTerminal();
        hooks_host.exitBySignal(sig);
    }

    const Scope = struct {
        /// Each null when its signal started ignored and the install left it
        /// so (`signal_disposition.zig`).
        old_sigint_action: ?std.posix.Sigaction = null,
        old_sigterm_action: ?std.posix.Sigaction = null,
        old_sighup_action: ?std.posix.Sigaction = null,
        installed: bool = false,

        fn install(enabled: bool) HeadlessInterruptInstallError!Scope {
            if (!enabled) return .{};
            coordinator_mutex.lockUncancelable(io_mod.getIo());
            defer coordinator_mutex.unlock(io_mod.getIo());
            if (coordinator_active) return error.HeadlessInterruptBusy;

            const cancel_action: std.posix.Sigaction = .{
                .handler = .{ .handler = handle },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            // Without the closer thread, fx still stops the hook groups and
            // ends by the signal, but saves nothing marked clean.
            const thread_finish: closer.Finish = closeFinishOnThread;
            const signal_finish: closer.Finish = closeFinishInSignal;
            // Every close asks the MCP servers to end before it kills them.
            closer.setSignalChildren(mcp_host.signalServersForExit, mcp_host.serversLeftForExit);
            const close_action: std.posix.Sigaction = .{
                .handler = .{ .handler = if (closer.start(thread_finish)) closer.handler else signal_finish },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            var scope = Scope{};
            cancel_requested.store(false, .seq_cst);
            hangup_cancel.store(false, .seq_cst);
            _ = ask_turn.fetchAdd(1, .seq_cst);
            // The presentation's stop belongs to this handler too: cleared
            // here, before the probe, so a Ctrl+C during it is kept.
            ask_presentation.clearStopWaiting();
            if (std_builtin.is_test) {
                if (test_after_reset_before_install) |hook| hook();
            }
            scope.old_sigint_action = signal_disposition.installUnlessIgnored(std.posix.SIG.INT, &cancel_action);
            scope.old_sigterm_action = signal_disposition.installUnlessIgnored(std.posix.SIG.TERM, &close_action);
            scope.old_sighup_action = signal_disposition.installUnlessIgnored(std.posix.SIG.HUP, &close_action);
            coordinator_active = true;
            scope.installed = true;
            return scope;
        }

        fn restore(self: *Scope, redeliver: bool) void {
            if (!self.installed) return;
            // Before the signals go back, so no close signal lands between.
            // A run that ends after fx took a close signal, such as one whose
            // sign-in helper the closer stopped, waits here for the closer to
            // end fx by the signal (`tests/tla/recovery/HeadlessClose.tla`
            // OneEnd).
            closer.claimExit();
            coordinator_mutex.lockUncancelable(io_mod.getIo());
            defer coordinator_mutex.unlock(io_mod.getIo());
            std.debug.assert(coordinator_active);
            if (self.old_sigint_action) |old| std.posix.sigaction(std.posix.SIG.INT, &old, null);
            if (self.old_sigterm_action) |old| std.posix.sigaction(std.posix.SIG.TERM, &old, null);
            if (self.old_sighup_action) |old| std.posix.sigaction(std.posix.SIG.HUP, &old, null);
            // The presentation is gone by now, and only this handler sets
            // its stop, so the stop ends with the handler and no later
            // presentation in this process starts stopped.
            ask_presentation.clearStopWaiting();
            if (std_builtin.is_test) {
                if (test_after_restore) |hook| hook();
            }
            if (redeliver and cancel_requested.load(.seq_cst) and !hangup_cancel.load(.seq_cst)) {
                // A cancelled sign-in helper may still be stopping in its own
                // process group (`tests/tla/process_group/ProcessGroup.tla`
                // `OwnerStop`).
                process_group.stopAll();
                _ = std.c.raise(std.posix.SIG.INT);
                // A test's restored handler returns and the test binary goes
                // on, so later tests must be able to start runs again.
                if (std_builtin.is_test) process_group.resetStopForTest();
            }
            coordinator_active = false;
            self.installed = false;
        }

        fn deinit(self: *Scope) void {
            self.restore(false);
        }

        fn restoreAndRedeliver(self: *Scope) void {
            self.restore(true);
        }

        fn requested(self: *const Scope) bool {
            return self.installed and cancel_requested.load(.seq_cst) and !hangup_cancel.load(.seq_cst);
        }
    };
} else struct {
    const Scope = struct {
        fn install(_: bool) HeadlessInterruptInstallError!Scope {
            return .{};
        }

        fn deinit(_: *Scope) void {}

        fn restoreAndRedeliver(_: *Scope) void {}

        fn requested(_: *const Scope) bool {
            return false;
        }
    };
};

pub const Config = struct {
    auth_mode: credentials.AuthMode = .local,
    command_usage: []const u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_models_path: []const u8,
    gateway_provider: gateway_provider.Provider,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
    secret_store: host.SecretStore,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    max_history_turns: usize,
    mode_registry: mode_registry.Registry,
    load_mcp_host: ?mcp_host.LoadFn = null,
    context_limit_overrides: []const config_runtime.context_limits.Override = &.{},
    tool_placement_overrides: []const config_runtime.tool_placement.Override = &.{},
    additional_directories: []const []const u8 = &.{},
    saved_directories_suppressed: bool = false,
};

fn runAskChild(
    raw: ?*anyopaque,
    turn: *subagent_execution.TurnContext,
    message: subagent_domain.QueuedMessage,
    admission: subagent_domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) subagent_execution.ServiceError!subagent_execution.RunOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    var child_projection = shell_projection.buildModelToolProjection(
        ctx.alloc,
        ctx.cfg.mode_registry,
        ctx.deps.tool_set,
        ctx.mode_id,
        .{
            .permission_mode = admission.permission_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            // Its questions go to its parent, the run's own agent.
            .questions_answerable = true,
            .behind_toolbox = ctx.toolbox_behind.slice(),
        },
        .{ .runner = ctx.sandbox_policy != null },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(ctx.alloc);
    // The child copies the sign-in its run owns, and web search is configured
    // from that copy, in one section: the parent's next refresh frees the
    // token `ctx.api_key` points at (`src/core/cli/cli_ask.zig` "an ask
    // subagent keeps the sign-in a refresh replaces").
    const child_setup = blk: {
        ctx.credential_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.credential_mutex.unlock(io_mod.getIo());
        const captured = ChildSignIn.captureLocked(ctx.alloc, ctx) catch return error.OutOfMemory;
        break :blk .{ .sign_in = captured, .tool_context = ctx.toolContext() };
    };
    var sign_in = child_setup.sign_in;
    defer sign_in.deinit(ctx.alloc);
    var tool_context = child_setup.tool_context;
    sign_in.apply(&tool_context);
    return subagent_agent_adapter.run(.{
        .toolbox_behind = child_projection.toolbox_builtins,
        .mcp_tool_names = if (ctx.mcp_host) |h| h.catalog.toolNamesReader() else null,
        .host = ctx.subagent_host orelse return error.ProviderFailed,
        .tool_context = tool_context,
        .provider_set = ctx.cfg.provider_set,
        .system_prompt = ctx.cfg.prompt_policy.system_prompt,
        .model_prompt_overlay = ctx.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .skill_catalog = .{ .skills = ctx.loaded_skills.skills, .diagnostics = ctx.loaded_skills.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = ctx.deps.context_registry,
        .context_enabled = ctx.context_enabled,
        .project_context = ctx.modelVisibleProjectContext(),
        .lifecycle_view = ctx.lifecycle_view,
        .workspace_capture = if (ctx.workspaceCaptureContext()) |context| .{ .home = context.home, .path = context.path } else null,
        // Hook trust is enforced unconditionally in subagent_agent_adapter (.trust_required = true).
        .user_hooks = if (ctx.user_hooks) |*rt| rt else null,
        .recovery_retry_budget_ms = ctx.recovery_retry_budget_ms,
        .omit_reasoning_summary = true,
    }, turn, message, admission, cancel);
}

/// One notice a run showed on stderr, kept for `fx ask --json`. `topic` and
/// `tone` are static strings; `text` is owned.
const JsonNotice = struct {
    topic: []const u8,
    tone: []const u8,
    text: []u8,
};

/// The notices a run showed, kept for `fx ask --json`. Each text is cut to
/// `max_text_bytes` on a UTF-8 boundary. Past `max_count`, a notice is only
/// counted in `dropped`.
const JsonNoticeLog = struct {
    const max_count = 100;
    const max_text_bytes = 2000;

    items: std.ArrayList(JsonNotice) = .empty,
    dropped: usize = 0,

    pub fn record(self: *JsonNoticeLog, alloc: Allocator, topic: []const u8, tone: []const u8, text: []const u8) void {
        if (self.items.items.len >= max_count) {
            self.dropped += 1;
            debug_trace.logf("ask", "dropped {s} notice from fx ask --json: the {d}-notice limit is full", .{ topic, max_count });
            return;
        }
        const kept = text_utils.utf8PrefixByBytes(text, max_text_bytes);
        if (kept.len < text.len) {
            debug_trace.logf("ask", "cut {s} notice for fx ask --json from {d} to {d} bytes", .{ topic, text.len, kept.len });
        }
        const owned = alloc.dupe(u8, kept) catch {
            self.dropped += 1;
            debug_trace.logf("ask", "dropped {s} notice from fx ask --json: its copy could not be made", .{topic});
            return;
        };
        self.items.append(alloc, .{ .topic = topic, .tone = tone, .text = owned }) catch {
            mem_utils.free(alloc, owned);
            self.dropped += 1;
            debug_trace.logf("ask", "dropped {s} notice from fx ask --json: its list could not grow", .{topic});
        };
    }

    pub fn deinit(self: *JsonNoticeLog, alloc: Allocator) void {
        freeJsonNoticeTexts(alloc, self.items.items);
        self.items.deinit(alloc);
    }
};

fn freeJsonNoticeTexts(alloc: Allocator, notices: []const JsonNotice) void {
    for (notices) |notice| mem_utils.free(alloc, notice.text);
}

/// Copies notices into a result, which then owns the copies.
fn dupeJsonNotices(alloc: Allocator, notices: []const JsonNotice) ![]JsonNotice {
    if (notices.len == 0) return @constCast(&.{});
    const out = try alloc.alloc(JsonNotice, notices.len);
    var copied: usize = 0;
    errdefer {
        freeJsonNoticeTexts(alloc, out[0..copied]);
        mem_utils.free(alloc, out);
    }
    for (notices, 0..) |notice, i| {
        out[i] = .{ .topic = notice.topic, .tone = notice.tone, .text = try alloc.dupe(u8, notice.text) };
        copied += 1;
    }
    return out;
}

pub const PromptRunResult = struct {
    exit_code: u8,
    assistant_output: []u8,
    has_model_output: bool = false,
    final_output: []u8 = &.{},
    /// Owned raw text of the completed final response as saved to history,
    /// with its Markdown intact; empty when absent. Unlike `final_output`, it
    /// never includes display-only text.
    final_source: []u8 = &.{},
    interrupted: bool = false,
    /// The answer could not be written to stdout, or its reader went away;
    /// the turn was still saved.
    output_write_failed: bool = false,
    output_reader_gone: bool = false,
    /// The answer could not be written because the stdout terminal hung up. The run ends with `error.TerminalHungUp`, which exits 129.
    output_terminal_hung_up: bool = false,
    /// A question found the terminal hung up. The run ends with `error.TerminalHungUp`, which exits 129.
    mcp_terminal_hung_up: bool = false,
    model: []u8 = &.{},
    session_id: []u8 = &.{},
    tool_calls: []ToolCallRecord = &.{},
    step_count: usize = 0,
    /// Owned slug of the provider that served the last gateway request;
    /// empty when the provider did not report routing metadata.
    resolved_provider: []u8 = &.{},
    /// Owned name of the model that answered in place of the requested one;
    /// empty when the reply named the requested model or none.
    served_model: []u8 = &.{},
    error_code: ?[]const u8 = null,
    auth_failure: ?auth_runtime.FailureSnapshot = null,
    recovery: ?types.RouteRecoveryStatus = null,
    refusal_fallback: types.OpusFallback = .{},
    usage: types.Usage = .{},
    /// Owned. What each subagent that did work in the run used, in the order
    /// each first ran; empty when none did. Not part of `usage`, which is
    /// main's alone.
    subagents: []subagent_usage.Entry = &.{},
    /// Owned. The notices the run showed, for `fx ask --json`; empty when none.
    notices: []JsonNotice = &.{},
    /// Notices the run showed but did not keep: past the limit, or a copy failed.
    notices_dropped: usize = 0,

    fn isPartial(self: PromptRunResult) bool {
        return self.exit_code != 0 and self.has_model_output and self.final_output.len == 0;
    }

    pub fn deinit(self: PromptRunResult, alloc: Allocator) void {
        subagent_usage.freeEntries(alloc, self.subagents);
        mem_utils.free(alloc, self.assistant_output);
        if (self.final_output.len > 0) mem_utils.free(alloc, self.final_output);
        if (self.final_source.len > 0) mem_utils.free(alloc, self.final_source);
        if (self.model.len > 0) mem_utils.free(alloc, self.model);
        if (self.resolved_provider.len > 0) mem_utils.free(alloc, self.resolved_provider);
        if (self.served_model.len > 0) mem_utils.free(alloc, self.served_model);
        if (self.session_id.len > 0) mem_utils.free(alloc, self.session_id);
        freeJsonNoticeTexts(alloc, self.notices);
        if (self.notices.len > 0) mem_utils.free(alloc, self.notices);
        freeToolCallRecords(alloc, self.tool_calls);
    }
};

inline fn failPromptRunResult(err: anytype) @TypeOf(err)!PromptRunResult {
    return @errorCast(failPromptRunResultDynamic(err));
}

noinline fn failPromptRunResultDynamic(err: anyerror) anyerror!PromptRunResult {
    return err;
}

test "prompt result failure writer preserves exact error type and identity" {
    const failure = failPromptRunResult(error.ImageIdOverflow);
    try std.testing.expect(@TypeOf(failure) == error{ImageIdOverflow}!PromptRunResult);
    try std.testing.expectError(error.ImageIdOverflow, failure);
}

/// Resume selector parsed from fx ask --resume.
const ResumeTarget = session_store.ResumeTarget;

const AskOptions = struct {
    prompt: []u8,
    resume_target: ?ResumeTarget = null,
    /// `--model`, `--effort`, the permission mode, and the rest of the
    /// agent-run flags.
    agent: agent_run_flags.Overrides = .{},
    image_paths: std.ArrayList([]u8) = .empty,
    images: std.ArrayList(ImageAttachment) = .empty,
    system_prompt_override: ?[]u8 = null,
    json_output: bool = false,
    stream_events: bool = false,
    prompt_permissions: bool = false,
    timeout_ms: ?usize = null,
    quiet: bool = false,
    no_save: bool = false,
    no_color: bool = false,
    /// `--config key=value` values in order; a later one for a key wins. They
    /// borrow from the arguments.
    settings_overrides: std.ArrayList(config_runtime.SettingOverride) = .empty,
    /// The older `tool_placement` words, such as `toolbox`, that a
    /// `--config` value used, for one warning.
    older_config_words: config_runtime.tool_placement.OlderWords = .{},

    fn deinit(self: *AskOptions, alloc: Allocator) void {
        self.settings_overrides.deinit(alloc);
        if (self.resume_target) |*target| freeAskResumeTarget(alloc, target);
        mem_utils.free(alloc, self.prompt);
        for (self.image_paths.items) |p| mem_utils.free(alloc, p);
        self.image_paths.deinit(alloc);
        for (self.images.items) |image| types.freeImageAttachment(alloc, image);
        self.images.deinit(alloc);
        if (self.system_prompt_override) |s| mem_utils.free(alloc, s);
        self.agent.deinit(alloc);
    }
};

const ToolCallRecord = struct {
    name: []u8,
    status: []u8,
    call_id: []u8 = &.{},
    /// The JSON text of `arguments` (`ask_tool_call_json.maskArguments`).
    arguments_json: ?[]u8 = null,
    times: ?ask_tool_call_json.CallTimes = null,
    /// What `result` shows: set when the result is taken
    /// (`attachFinalResultsLocked`), only for a call the runtime settled.
    result_preview: ?ask_tool_call_json.ResultPreview = null,
    /// The tool's own whole output, masked before any cut, so a secret whose
    /// key the runtime's budget cut away stays masked. `result` shows it
    /// only when no PostToolUse hook replaced the output.
    own_result_preview: ?ask_tool_call_json.ResultPreview = null,
    result_cut_latched: bool = false,
    action: ?ShellAction = null,
    error_category: ?workspace_diagnostics.ToolCallOutcome = null,
    error_code: ?[]u8 = null,
    command_result_json: ?[]u8 = null,
    ask_question_text: ?[]u8 = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
};

/// When fx started one tool call of the running turn, and when it ended it,
/// so its record and its `tool_end` event show the same times.
const ToolCallClock = struct {
    call_id: []u8,
    started_ms: i64,
    ended_ms: ?i64 = null,
};

/// One call the runtime settled: its `tool_result` observation. A hook's
/// replacement is masked on its own, as `preview`; otherwise the record's
/// own masked output stands for what the model read.
const FinalToolResult = struct {
    call_id: []u8,
    hook_replaced: bool,
    failed: bool = false,
    preview: ?ask_tool_call_json.ResultPreview,

    fn deinit(self: FinalToolResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.call_id);
        if (self.preview) |preview| preview.deinit(alloc);
    }
};

const PendingToolProgress = struct {
    call_id: []u8,
    tool_name: []u8,
    text: ?[]u8 = null,
    visible: bool = false,
    provisional_only: bool = false,
    stream_started: bool = false,
    /// When plain text output last showed the call's command's status line,
    /// on the awake clock, or 0 before the first (`writeCommandStatusLine`).
    status_shown_ms: i64 = 0,

    fn deinit(self: PendingToolProgress, alloc: Allocator) void {
        mem_utils.free(alloc, self.call_id);
        mem_utils.free(alloc, self.tool_name);
        if (self.text) |text| mem_utils.free(alloc, text);
    }
};

/// The ask host's report sink (`subagent_tool_host.ReportSink`), called on a
/// slot thread. The report joins the running turn, or waits in the worker's
/// queue for the ask's next turn, which carries it as the child's.
fn postAskReport(
    raw: ?*anyopaque,
    _: *subagent_tool_host.Runtime,
    delivery: subagent_tool_host.Delivery,
) subagent_tool_host.PostReportError!void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    const alloc = std.heap.c_allocator;
    const text = switch (delivery) {
        .report => |report| try subagent_reports.message(alloc, report, ctx.turn_settings.max_tool_result_bytes),
        // Its children share this host, so their parent is the ask's own agent.
        .message => |message| try subagent_reports.messageText(alloc, message.agent, message.child_id, message.text, ctx.turn_settings.max_tool_result_bytes, null, message.user_typed),
    };
    ctx.worker.postMail(alloc, .{
        .prompt = text,
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = ctx.permission_mode,
        .history = &.{},
        .grants = &.{},
        .author = .child,
        .mail = if (delivery == .report) .report else .message,
    }) catch |err| {
        mem_utils.free(alloc, text);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.QueueFull => error.QueueFull,
            else => error.AgentGone,
        };
    };
}

fn freeToolCallRecord(alloc: Allocator, record: ToolCallRecord) void {
    mem_utils.free(alloc, record.name);
    mem_utils.free(alloc, record.status);
    mem_utils.free(alloc, record.call_id);
    if (record.arguments_json) |json| mem_utils.free(alloc, json);
    if (record.result_preview) |preview| preview.deinit(alloc);
    if (record.own_result_preview) |preview| preview.deinit(alloc);
    if (record.error_code) |code| mem_utils.free(alloc, code);
    if (record.command_result_json) |json| mem_utils.free(alloc, json);
    if (record.ask_question_text) |text| mem_utils.free(alloc, text);
}

fn freeToolCallRecords(alloc: Allocator, records: []ToolCallRecord) void {
    for (records) |record| freeToolCallRecord(alloc, record);
    if (records.len > 0) mem_utils.free(alloc, records);
}

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const PermissionApprovalPromptResult = enum {
    approve,
    deny,
    unavailable,
};
const NotifyAttentionFn = *const fn (?*anyopaque) void;
/// The terminal's approval prompt. Its last argument, when given, ends the
/// prompt with `error.Cancelled`, its answer unread.
const PermissionApprovalPromptFn = *const fn (
    ?*anyopaque,
    Allocator,
    ?*anyopaque,
    WriteFn,
    permission_request.PermissionRequest,
    ?*const diff_mod.FileReview,
    ?*anyopaque,
    NotifyAttentionFn,
    ?PromptCancel,
) anyerror!PermissionApprovalPromptResult;
/// What ends an approval prompt before the person answers: the run's
/// cancel, which Ctrl+C sets, and for a command's `fx mcp call` request
/// also the request's own cancel, which the run's end sets.
const PromptCancel = struct {
    request: ?*const std.atomic.Value(bool) = null,
    run: *const std.atomic.Value(bool),

    fn isSet(self: PromptCancel) bool {
        if (self.request) |flag| if (flag.load(.acquire)) return true;
        return self.run.load(.acquire);
    }
};
const IsTtyFn = *const fn (?*anyopaque) bool;
/// Whether a stream is a terminal that hung up (`terminal_hangup.terminalHungUp`).
const HungUpFn = *const fn (?*anyopaque) bool;
const ReadStdinLineFn = *const fn (?*anyopaque, Allocator) anyerror![]u8;
/// The final `?[]const u8` is the run's --model, which stands in for a provider without a saved model.
const LoadStartupStateFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize, ?model_provider.ProviderId, ?[]const u8, []const config_runtime.SettingOverride) anyerror!startup_state.StartupState;
const InitializeSessionStoresFn = *const fn (*AskContext) anyerror!void;
const LoadSkillsFn = *const fn (
    Allocator,
    []const u8,
    skill_contract.RootPolicy,
) skill_loading.LoadSkillsError!skill_loading.LoadedSkills;
const ProcessQueuedPromptFn = *const fn (*agent_runtime.Agent, *const agent_runtime.AgentRuntimeDeps, ?agent_runtime.SemanticPresentationSink, agent_runtime.LifecycleContext, agent_runtime.Config, worker_runtime.QueuedPrompt) anyerror!void;
const PersistYoloAcknowledgmentFn = *const fn (Allocator) config_runtime.CommitAttempt;

const RunDeps = struct {
    stdin_ctx: ?*anyopaque = null,
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    permission_approval_prompt_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    write_stderr: WriteFn = writeRealStderr,
    permission_approval_prompt: PermissionApprovalPromptFn = promptRealPermissionApproval,
    stdin_is_tty: IsTtyFn = realStdinIsTty,
    read_stdin_line: ReadStdinLineFn = readOwnedStdinLine,
    stdin_hung_up: HungUpFn = realStdinHungUp,
    stdout_hung_up: HungUpFn = realStdoutHungUp,
    stdout_is_tty: IsTtyFn = realStdoutIsTty,
    stderr_is_tty: IsTtyFn = realStderrIsTty,
    load_startup_state: LoadStartupStateFn = loadStartupStateDefault,
    initialize_session_stores: InitializeSessionStoresFn = initializeSessionStoresDefault,
    load_skills: LoadSkillsFn = skill_loading.loadSkills,
    context_registry: context_contract.Registry,
    tool_set: tool_set_contract.ToolSet,
    load_mcp_host: ?mcp_host.LoadFn = null,
    process_queued_prompt: ProcessQueuedPromptFn = processQueuedPromptDefault,
    persist_yolo_acknowledgment: PersistYoloAcknowledgmentFn = persistYoloAcknowledgmentDefault,
    install_headless_interrupt: bool = false,
};

const OutputMode = enum {
    quiet,
    json,
    stream_events,
    raw,
    terminal,
    terminal_no_color,

    fn isTerminal(self: OutputMode) bool {
        return self == .terminal or self == .terminal_no_color;
    }

    fn capturesJson(self: OutputMode) bool {
        return self == .json or self == .stream_events;
    }

    fn streamsEvents(self: OutputMode) bool {
        return self == .stream_events;
    }
};

const RunOptions = struct {
    output_mode: OutputMode,
    prompt_permissions: bool = false,
    images: []const ImageAttachment = &.{},
    command_timeout_ms: ?usize = null,
    save_session: bool = true,
    resume_target: ?ResumeTarget = null,
    launch_folder: ?[]const u8 = null,
    color_enabled: bool = true,
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]const u8 = null,
    /// `--config key=value` values, applied as the top settings layer.
    settings_overrides: []const config_runtime.SettingOverride = &.{},
    /// The older `tool_placement` words the `--config` values used.
    older_config_words: config_runtime.tool_placement.OlderWords = .{},
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    ultrafast_override: ?bool = null,
    provider_order_override: ?[]const []const u8 = null,
    provider_strict_override: ?bool = null,
    /// Set to the index in `images` of the image that capture refused as
    /// too large, so the caller can name it.
    refused_image: ?*?usize = null,
    untrusted_context: ?[]const u8 = null,
    deps: RunDeps,
};

fn buildAskGatewayToolProjection(
    alloc: Allocator,
    registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    mode_id: []const u8,
    options: tool_projection_mod.Options,
    has_child_capability: bool,
    sandbox_on: bool,
) !tool_projection_mod.EffectiveToolProjection {
    return shell_projection.buildModelToolProjection(alloc, registry, tool_set, mode_id, options, .{
        .process_only = !has_child_capability,
        .runner = sandbox_on,
    });
}

const stdin_prompt_resource_byte_limit: usize = 8 * 1024 * 1024;

/// The sign-in one ask subagent run owns. A parent refresh replaces the key
/// `AskContext` points at and frees the one it held, while the child still
/// runs, so the child copies the three values under `credential_mutex`, which
/// `adoptRefreshedAskCredential` holds while it replaces and frees them
/// (`src/core/cli/cli_ask.zig` "an ask subagent keeps the sign-in a refresh
/// replaces").
const ChildSignIn = struct {
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,

    fn capture(alloc: Allocator, ctx: *AskContext) !ChildSignIn {
        ctx.credential_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.credential_mutex.unlock(io_mod.getIo());
        return captureLocked(alloc, ctx);
    }

    /// The same copy with `credential_mutex` already held, for `runAskChild`,
    /// which configures web search from the copy in the same section: a
    /// refresh would otherwise free the bytes `OwnedText.set` reads.
    fn captureLocked(alloc: Allocator, ctx: *AskContext) !ChildSignIn {
        const api_key = try alloc.dupe(u8, ctx.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id = if (ctx.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| mem_utils.free(alloc, value);
        const gateway_team = if (ctx.gateway_team) |value| try alloc.dupe(u8, value) else null;
        return .{
            .api_key = api_key,
            .credential_source = ctx.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
        };
    }

    /// The child's context sends and reports these copies.
    fn apply(self: ChildSignIn, tool_ctx: *tool_runtime.Context) void {
        tool_ctx.api_key = self.api_key;
        tool_ctx.credential_source = self.credential_source;
        tool_ctx.account_id = self.account_id;
        tool_ctx.gateway_team = self.gateway_team;
    }

    fn deinit(self: *ChildSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.api_key);
        if (self.account_id) |value| mem_utils.free(alloc, value);
        if (self.gateway_team) |value| mem_utils.free(alloc, value);
    }
};

const AskContext = struct {
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    workspace_root: []const u8,
    workspace_access: workspace_access.WorkspaceAccess = .{},
    /// This run's agent in the `fx mcp call` bridge (`mcpCallAgent`), given
    /// on first use.
    mcp_call_agent_id: std.atomic.Value(u32) = .init(0),
    /// Set when the run ends: a command's `fx mcp call` opens no more checks.
    mcp_call_ended: std.atomic.Value(bool) = .init(false),
    /// One prompt or line below the presentation at a time, and one reader of
    /// stdin: a command's `fx mcp call` can ask while the turn asks too, and
    /// its approval prompt lets the presentation's lock go while it waits.
    /// Taken before the presentation's lock.
    cli_prompt_mutex: std.Io.Mutex = .init,
    /// Leaf lock and bounded buffer deferring background stderr writes while a prompt is open.
    stderr_gate: struct { mutex: std.Io.Mutex = .init, open: bool = false, buf: std.ArrayList(u8) = .empty, dropped: usize = 0 } = .{},
    /// Guards the fields below against a refresh on the turn's thread while a
    /// subagent's slot thread copies them (`ChildSignIn.capture`).
    credential_mutex: std.Io.Mutex = .init,
    api_key: []const u8 = "",
    gateway_team: ?[]const u8 = null,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    refreshed_credential: ?credentials.Credential = null,
    provider: model_provider.ProviderId = .gateway,
    model_catalog_access: credentials.CatalogAccess = .{ .public_only = .no_credential },
    model: []const u8 = "",
    /// The run's turn settings: the startup's, then the run's flags and a
    /// resumed session's preferences. Their lists are borrowed from the
    /// startup state for the duration of the run.
    turn_settings: worker_runtime.AgentTurnSettings = .{},
    agent_step_limit: usize = 0,
    context_limits: config_runtime.context_limits.Values = .{},
    /// The built-in tools offered through toolbox, fixed for the run.
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    /// Owned slug of the provider that served the latest gateway request this
    /// run, reported by the gateway's routing metadata.
    resolved_provider: ?[]u8 = null,
    /// Owned name of the model that answered in place of the requested one,
    /// from the latest model call that had one.
    served_model: ?[]u8 = null,
    permission_mode: PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    mode_id: []const u8,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    worker: WorkerRuntime = .{},
    use_process_interrupt_flag: bool = false,
    terminal_client: terminal_client_runtime.Runtime = .{},
    managed_executions: managed_execution.Runtime,
    ephemeral_command_replay: command_replay_store.EphemeralStore,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    loaded_skills: skill_loading.LoadedSkills = .{},
    v2_store: ?session_adapter.Store = null,
    v2: ?*session_adapter.Session = null,
    /// The v2 parent's children (D22), borrowed by `subagent_host`.
    v2_children: ?*subagent_child_state.V2Children = null,
    /// A resumed v2 session's preferences; `model` borrows from here.
    v2_preferences: ?session_codec.DurableSessionPreferences = null,
    session_write_mutex: std.Io.Mutex = .init,
    /// `experimental.workspace_capture`, from startup.
    workspace_capture: bool = false,
    /// The sandbox policy, loaded when `experimental.sandbox_execution` is on.
    sandbox_policy: ?*sandbox_policy.Policy = null,
    /// This run's turn captures, when `workspace_capture` is on (D98).
    turn_capture: turn_capture.TurnCapture = .{},
    requested_resume: ?ResumeTarget = null,
    /// What a new session starts with (`StartupState.seed_provider`); the
    /// run's flags then join it as its choices.
    seed_provider: model_provider.ProviderId = .gateway,
    seed_model: []const u8 = "",
    seed_effort: types.ReasoningEffort = .auto,
    seed_fast_mode: bool = false,
    seed_ultrafast_mode: bool = false,
    command_timeout_ms: ?usize = null,
    session: SessionRuntime,
    skills_dir: []u8 = &.{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    context_enabled: bool = true,
    /// The ask's MCP servers; null when none are configured.
    mcp_host: ?*mcp_host.Host = null,
    tool_identities: tool_call_identities.SessionRecord = .{},
    mcp_elicitation_capabilities: @import("../mcp/elicitation.zig").Capabilities = .{},
    failed: bool = false,
    /// Set when a write of the answer to stdout failed, or found its reader
    /// gone, as `head` leaves it. The stream drops the write's error, so the
    /// turn still finishes and is saved; the run then ends on it.
    output_write_failed: bool = false,
    output_reader_gone: bool = false,
    /// Set (release) when a write to stdout, or the check before an HTTP error line, found the stdout
    /// terminal hung up. Read through `terminalHungUp`, also on a question's task.
    output_terminal_hung_up: std.atomic.Value(bool) = .init(false),
    /// Set (release) when a question found the terminal hung up. Every later question reads it (acquire),
    /// so none is asked on the dead terminal, including one that a command asks on the bridge's task.
    mcp_terminal_hung_up: std.atomic.Value(bool) = .init(false),
    typed_error_code: ?[]const u8 = null,
    /// The turn showed the text that ends it on an error
    /// (`AgentRuntimeDeps.turn_failure_told`), so a text run ends on that
    /// text and prints no error of its own after it.
    turn_failure_told: bool = false,
    auth_failure: ?auth_runtime.FailureSnapshot = null,
    output_mode: OutputMode = .raw,
    prompt_permissions: bool = false,
    presenter: ?*ask_presentation.Runtime = null,
    pending_tool_progress: std.ArrayList(PendingToolProgress) = .empty,
    deferred_tool_progress: std.ArrayList([]u8) = .empty,
    pending_tool_progress_mutex: std.Io.Mutex = .init,
    raw_boundary_pending: bool = false,
    response_output_start: usize = 0,
    response_has_model_output_start: bool = false,
    response_restart_pending: bool = false,
    raw_trailing_newlines: u8 = 0,
    raw_has_output: bool = false,
    /// Trailing blank lines buffered after the last emitted `\n` in `.raw`
    /// mode so normal replies stream line-by-line byte-identically while a
    /// restart drops excess blank rows before the notice.
    raw_pending_blank_tail: std.ArrayList(u8) = .empty,
    /// The answer on stdout was written last and did not end its line. A
    /// pipe can merge stdout and stderr, so runtime text on stderr starts a
    /// line of its own then. Atomic: tool progress, command output, and the
    /// MCP bridge write stderr from other tasks while the answer streams.
    answer_line_open: std.atomic.Value(bool) = .init(false),
    /// fx's own text on stderr left its line open. Atomic for the same
    /// writers as `answer_line_open`.
    stderr_line_open: std.atomic.Value(bool) = .init(false),
    has_model_output: bool = false,
    /// A command's output on stderr left its line open. Guarded by
    /// `command_output_mutex`, which also holds each write that changes it:
    /// the command's worker task writes its output while the agent thread
    /// ends commands.
    command_output_line_open: bool = false,
    /// Streaming SGR/control/CR/UTF-8 filter for command output on stderr. Guarded by `command_output_mutex`.
    command_output_filter: StderrOutputFilter = .{},
    command_output_mutex: std.Io.Mutex = .init,
    /// In the JSON modes, the part of each command's output on stderr not
    /// shown yet (`writeHeldCommandOutput`). Guarded by `command_output_mutex`.
    held_command_output: std.ArrayList(HeldCommandOutput) = .empty,
    /// Guarded by `command_output_mutex`.
    cut_shell_sessions: std.ArrayList([]u8) = .empty,
    cut_all_shell_sessions: bool = false,
    assistant_output: std.ArrayList(u8) = .empty,
    final_output: std.ArrayList(u8) = .empty,
    final_output_raw: std.ArrayList(u8) = .empty,
    final_output_is_synthetic: bool = false,
    final_source: std.ArrayList(u8) = .empty,
    /// Copies of the notices the run showed, kept only in `--json` mode.
    notice_log: JsonNoticeLog = .{},
    tool_call_records: std.ArrayList(ToolCallRecord) = .empty,
    tool_call_records_mutex: std.Io.Mutex = .init,
    /// The running turn's tool calls, in `--json` and `--stream-events`
    /// modes. Parallel calls note their times from other tasks, so
    /// `tool_call_clocks_mutex` guards it.
    tool_call_clocks: std.ArrayList(ToolCallClock) = .empty,
    tool_call_clocks_mutex: std.Io.Mutex = .init,
    /// The clock the tool call times read; tests pass a fixed one.
    read_clock_ms: *const fn () i64 = io_mod.milliTimestamp,
    /// The final output of each call, in the order the runtime settled them,
    /// in `--json` and `--stream-events` modes. Guarded by
    /// `tool_call_records_mutex`.
    final_tool_results: std.ArrayList(FinalToolResult) = .empty,
    /// Hands this run the runtime's `tool_result` observations
    /// (`observeToolResult`); set up by `toolResultObserver`.
    tool_result_observer: observation.Observer = undefined,
    stream_events_mutex: std.Io.Mutex = .init,
    web_search_progress_mutex: std.Io.Mutex = .init,
    step_count: usize = 0,
    /// The usage of every main turn that has ended. The agent keeps only the
    /// running turn's, and each turn starts it over, so the run's total is
    /// kept here (`takeTurnUsage`).
    usage_total: types.Usage = .{},
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime,
    capability_resolver: gateway_provider.CapabilityResolver = .{},
    lifecycle_view: hooks.RuntimeView,
    /// The user's hooks runtime for this run, or null when hooks are off.
    user_hooks: ?hooks_host.Runtime = null,
    active_turn_id: u64 = 0,
    /// The turn of this `fx ask` process, set once at its start. Mail turns that
    /// follow run under it too (the known U4 gap).
    user_turn_id: u64 = 0,
    image_snapshot_temp_dir: ?[]u8 = null,
    prompt_snapshot_committed: bool = false,
    last_recovery_status: ?types.RouteRecoveryStatus = null,
    refusal_fallback: types.OpusFallback = .{},
    /// The recovery status kind and attempt last printed as a notice. fx
    /// ask cannot redraw a line, so it prints a module status only when its
    /// kind or attempt changes, not on every one-second refresh.
    last_recovery_notice_kind: ?types.RouteRecoveryStatus.Kind = null,
    last_recovery_notice_attempt: usize = 0,
    recovery_retry_budget_ms: u64 = recovery_policy.retryBudgetFromValue(null),
    retry_budget_exhausted: bool = false,

    noinline fn initInto(self: *AskContext, alloc: Allocator, cfg: Config, deps: RunDeps, workspace_root: []const u8) void {
        self.* = .{
            .alloc = alloc,
            .cfg = cfg,
            .deps = deps,
            .workspace_root = workspace_root,
            .model = cfg.default_model,
            .seed_model = cfg.default_model,
            .mode_id = cfg.mode_registry.default_mode_id,
            .worker = undefined,
            .session = undefined,
            .web_search_runtime = undefined,
            .terminal_client = terminal_client_runtime.Runtime.init(
                cfg.process_provider,
            ),
            .managed_executions = managed_execution.Runtime.init(alloc),
            .ephemeral_command_replay = command_replay_store.EphemeralStore.init(alloc),
            .lifecycle_view = hooks.RuntimeView.empty(),
        };
        self.worker.initInto();
        self.session.initInto(cfg.max_history_turns);
        self.web_search_runtime.initInto(.{
            .provider = cfg.provider_set.gateway.fx_search.?,
        });
    }

    fn init(alloc: Allocator, cfg: Config, deps: RunDeps, workspace_root: []const u8) AskContext {
        var self: AskContext = undefined;
        self.initInto(alloc, cfg, deps, workspace_root);
        return self;
    }

    fn dispatchAttentionRequired(self: *AskContext, kind: hooks.AttentionKind) void {
        agent_runtime.dispatchAttentionRequiredCheckpoint(self.lifecycleContext(), .{
            .turn_id = self.active_turn_id,
            .kind = kind,
        });
    }

    fn deinit(self: *AskContext) void {
        // The subagents joined below push tool events to the presenter, so it must still be alive here.
        if (self.presenter) |presenter| {
            if (presenter.freed) debug_trace.logf("ask", "the presentation was freed before the ask's subagents were joined", .{});
        }
        self.endWorkBesideRun();
        if (self.v2_children) |children| {
            children.deinit();
            self.alloc.destroy(children);
        }
        self.v2_children = null;
        self.managed_executions.deinit();
        self.terminal_client.deinit();
        // The ends above, the agent's, its subagents', and its commands', can
        // end the bridge's last command, whose own task then stops it: the
        // run's end collects that task, and the socket goes with it.
        if (comptime mcp_call_bridge.supported) _ = mcp_call_bridge.leaveStopForExit(io_mod.awakeMilliTimestamp() + mcp_call_bridge.clean_end_stop_ms);
        self.workspace_access.deinit(self.alloc);
        self.worker.deinit(std.heap.c_allocator);
        // The subagents and the worker that could place a command have ended.
        if (comptime experiment_build.included) {
            if (self.sandbox_policy) |loaded| loaded.destroy();
            self.sandbox_policy = null;
        }
        self.turn_capture.deinit();
        // `fx ask` is the whole process: retention's maintenance ends here.
        if (comptime turn_capture.supported) turn_capture.finishMaintenance();
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        if (self.refreshed_credential) |*credential| credential.deinit(self.alloc);
        self.capability_resolver.discardForExit(self.alloc);
        if (comptime experiment_build.included) {
            if (self.user_hooks) |*rt| rt.deinit();
        }
        self.tool_identities.deinit(self.alloc);
        if (self.v2) |v2| v2.close();
        self.v2 = null;
        if (self.v2_store) |*store| store.deinit(self.alloc);
        self.v2_store = null;
        if (self.v2_preferences) |*preferences| preferences.deinit(self.alloc);
        self.v2_preferences = null;
        self.ephemeral_command_replay.deinit();
        self.permission_rules.deinit(self.alloc);
        self.session.deinit(self.alloc);
        if (self.skills_dir.len > 0) mem_utils.free(self.alloc, self.skills_dir);
        self.context_snapshot.deinit(self.alloc);
        // `fx ask` exits next, so nothing waits for its servers.
        if (self.mcp_host != null) mcp_host.signalServersForExit();
        if (self.image_snapshot_temp_dir) |path| {
            image_attachments.cleanupSnapshotDir(path);
            mem_utils.free(self.alloc, path);
        }
        self.assistant_output.deinit(self.alloc);
        self.raw_pending_blank_tail.deinit(self.alloc);
        self.final_output.deinit(self.alloc);
        self.final_output_raw.deinit(self.alloc);
        for (self.held_command_output.items) |*held| if (!held.cut and !self.cut_all_shell_sessions and held.pending.items.len > 0) writeHeldCommandOutputLine(self, held, held.pending.items) catch {}; // best-effort flush in deinit
        self.command_output_filter.feed(self, "", true) catch {}; // best-effort flush in deinit
        for (self.held_command_output.items) |*held| held.deinit(self.alloc);
        self.held_command_output.deinit(self.alloc);
        if (self.output_mode.capturesJson() and self.command_output_line_open) self.writeStderr("\n") catch {}; // best-effort trailing newline in deinit
        self.stderr_gate.buf.deinit(self.alloc);
        self.final_source.deinit(self.alloc);
        self.notice_log.deinit(self.alloc);
        for (self.pending_tool_progress.items) |progress| progress.deinit(self.alloc);
        self.pending_tool_progress.deinit(self.alloc);
        for (self.deferred_tool_progress.items) |progress| mem_utils.free(self.alloc, progress);
        self.deferred_tool_progress.deinit(self.alloc);
        for (self.tool_call_records.items) |record| {
            freeToolCallRecord(self.alloc, record);
        }
        self.tool_call_records.deinit(self.alloc);
        for (self.cut_shell_sessions.items) |sid| mem_utils.free(self.alloc, sid);
        self.cut_shell_sessions.deinit(self.alloc);
        for (self.tool_call_clocks.items) |clock| mem_utils.free(self.alloc, clock.call_id);
        self.tool_call_clocks.deinit(self.alloc);
        for (self.final_tool_results.items) |final| final.deinit(self.alloc);
        self.final_tool_results.deinit(self.alloc);
        if (self.resolved_provider) |provider| mem_utils.free(self.alloc, provider);
        if (self.served_model) |model| mem_utils.free(self.alloc, model);
        self.loaded_skills.deinit(self.alloc);
    }

    fn lifecycleContext(self: *AskContext) agent_runtime.LifecycleContext {
        return .{
            .view = self.lifecycle_view,
            .scope = .{
                .kind = .ask,
                .workspace_root = self.workspace_root,
                .session_id = self.activeSessionId(),
            },
            .outcome_allocator = self.alloc,
            .user_hooks = if (self.user_hooks) |*rt| rt else null,
            .trust_required = true,
        };
    }

    /// Ends the work that runs beside the run and reads its state, the
    /// credential the run routes with included, and waits for it: the
    /// commands' `fx mcp call` requests and the subagents. The run's exit
    /// calls it before it frees any of that state (RULES D7).
    fn endWorkBesideRun(self: *AskContext) void {
        // Terminals end with this process. Ending them first also releases
        // any subagent still waiting on one.
        self.terminal_client.closeOwnedTerminals();
        self.endMcpCalls();
        if (self.subagent_host) |subagent_host| subagent_host.deinit();
        self.subagent_host = null;
    }

    /// Ends the run's `fx mcp call` requests and waits for them; later ones
    /// are refused. A command's end never waits for its request, whose check
    /// reads this context, the credential the run routes with included: this
    /// stops those checks, also a prompt that waits for the person's answer
    /// (`BridgeAsker`), so it runs before any of that state goes and before
    /// the presentation's end, which a request's prompt draws below.
    fn endMcpCalls(self: *AskContext) void {
        if (comptime !mcp_call_bridge.supported) return;
        if (self.mcp_call_ended.swap(true, .acq_rel)) return;
        const mcp_call_agent_id = self.mcp_call_agent_id.load(.acquire);
        if (mcp_call_agent_id != 0) mcp_call_bridge.agentEnded(mcp_call_agent_id);
    }

    fn cancelFlag(self: *AskContext) *std.atomic.Value(bool) {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) {
                return &headless_interrupt.cancel_requested;
            }
        }
        return &self.worker.worker_cancel_requested;
    }

    fn checkCancellation(self: *AskContext) !void {
        if (self.terminalHungUp()) return error.TerminalHungUp;
        if (self.cancelFlag().load(.seq_cst)) return error.Cancelled;
    }

    /// Adds the usage the turn that just ended reported to the run's total
    /// and clears it, so a turn that ends before it starts one adds nothing
    /// twice. Call it when each main turn ends, however it ends.
    fn takeTurnUsage(self: *AskContext) void {
        self.usage_total.add(self.session.agent.turn_usage);
        self.session.agent.turn_usage = .{};
    }

    fn processInterruptRequested(self: *const AskContext) bool {
        if (comptime supports_headless_interrupt) {
            return self.use_process_interrupt_flag and
                headless_interrupt.cancel_requested.load(.seq_cst) and
                !headless_interrupt.hangup_cancel.load(.seq_cst);
        }
        return false;
    }

    /// What a workspace capture needs, or null when captures are off or
    /// the run saves no session. The run's cancel ends a capture early; a
    /// subagent's report that interrupts the model does not.
    fn workspaceCaptureContext(self: *AskContext) ?turn_capture.Context {
        if (!self.workspace_capture) return null;
        const v2 = self.v2 orelse return null;
        const store = self.v2_store orelse return null;
        return .{ .session = v2, .home = store.home, .path = self.workspace_root, .alloc = std.heap.c_allocator, .cancel = self.turnCancelFlag() };
    }

    /// The flag set only by a cancel that stops the run's turn, unlike
    /// `cancelFlag`'s worker flag, which a subagent's report also sets to
    /// interrupt the model.
    fn turnCancelFlag(self: *AskContext) *std.atomic.Value(bool) {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) {
                return &headless_interrupt.cancel_requested;
            }
        }
        return &self.worker.turn_cancel_requested;
    }

    /// The saved session's id.
    fn activeSessionId(self: *const AskContext) ?[]const u8 {
        return if (self.v2) |v2| v2.id() else null;
    }

    /// The saved session's side-file capability, if any.
    fn sessionChildCapability(self: *AskContext) ?*session_child_store.SessionChildCapability {
        const v2 = self.v2 orelse return null;
        return v2.childCapability() catch |err| {
            debug_trace.logf("session", "event=sessions_v2_side_files_unavailable session={s} err={t}", .{ v2.id(), err });
            return null;
        };
    }

    fn imageSnapshotStorageDir(self: *AskContext) ![]u8 {
        // Captured into the process's temporary folder; the turn keeps the
        // bytes (D44).
        return session_store.imageSnapshotTempDir(self.alloc, &self.image_snapshot_temp_dir);
    }

    fn captureImageAttachments(self: *AskContext, attachments: []ImageAttachment, refused: ?*?usize) !void {
        const snapshot_dir = try self.imageSnapshotStorageDir();
        defer mem_utils.free(self.alloc, snapshot_dir);
        try image_attachments.captureImageSnapshots(
            self.alloc,
            attachments,
            snapshot_dir,
            .{ .cancel_flag = self.cancelFlag() },
            refused,
        );
        if (self.v2 != null) try image_attachments.inlineCapturedSnapshots(self.alloc, attachments);
    }

    /// Record whether restored history references shell execution handles this
    /// process does not own. Registry membership, not the resume itself,
    /// decides staleness (see session_runtime.detectStaleShellHandles).
    fn updateStaleShellHandles(self: *AskContext, history: []const session_runtime.HistoryTurn) void {
        self.session.has_stale_shell_handles = session_runtime.detectStaleShellHandles(
            self.alloc,
            history,
            &self.managed_executions,
        ) catch |err| blk: {
            debug_trace.logf(
                "session",
                "event=stale_shell_handle_scan outcome=skipped err={t}",
                .{err},
            );
            break :blk false;
        };
    }

    fn initializeSessionStores(self: *AskContext) !void {
        self.v2_store = session_adapter.Store.openFromEnv(self.alloc) catch |err| {
            if (err == error.OutOfMemory or self.requested_resume != null) return err;
            debug_trace.logf("session", "event=ask_session_store_unavailable backend=v2 error={t}", .{err});
            var warning_buf: [160]u8 = undefined;
            const warning = std.mem.print(&warning_buf, "session persistence unavailable; error={s}; continuing without saving", .{@errorName(err)}) catch
                "session persistence unavailable; continuing without saving";
            try self.writeStderr("fx ask: warning: ");
            try self.writeStderr(warning);
            try self.writeStderr("\n");
            // A script reads in `notices` that this run keeps no session to
            // resume, as a person reads it on stderr.
            recordNotice(self, "session", "warning", warning);
            return;
        };
        errdefer {
            self.v2_store.?.deinit(self.alloc);
            self.v2_store = null;
        }
        const store = &self.v2_store.?;
        const seed_preferences = session_codec.DurableSessionPreferences{
            .provider = self.seed_provider,
            .model = @constCast(self.seed_model),
            .effort = self.seed_effort,
            .fast_mode = self.seed_fast_mode,
            .ultrafast_mode = self.seed_ultrafast_mode,
        };
        // Converting a v1 session can be slow; stderr says why (D61).
        store.notice = .{ .context = self, .emit = conversionNotice };
        const v2 = if (self.requested_resume) |target|
            session_adapter.Session.resumeSession(self.alloc, store, switch (target) {
                .last => .last,
                .id => |id| .{ .id = id },
            }, self.workspace_root, .ask) catch |err| {
                if (store.conversionProblem()) |problem| {
                    self.writeStderr("fx ask: the session can't be converted: ") catch {};
                    self.writeSafeLine(problem);
                    // Said in full: the caller adds no second line for it.
                    if (err == error.InvalidSessionFormat) return error.SessionConversionRefused;
                }
                return err;
            }
        else blk: {
            var permission_state = try self.session.snapshotPermissionState(self.alloc);
            defer permission_state.deinit(self.alloc);
            break :blk try session_adapter.Session.create(self.alloc, store, self.workspace_root, .ask, .{
                .preferences = seed_preferences,
                .language = self.session.languageSnapshot(),
                .permission_state = permission_state,
            });
        };
        errdefer v2.close();

        if (self.requested_resume != null) {
            var restored = try v2.restore(self.alloc);
            defer restored.deinit(self.alloc);
            try self.session.restoreWithPermissionState(
                self.alloc,
                restored.language,
                restored.history,
                restored.permission_state orelse .{},
            );
            updateStaleShellHandles(self, restored.history);
            if (restored.cycle_cut) {
                try self.writeStderr("fx ask: notice: ");
                try self.writeLine(session_adapter.open_cut_notice);
                recordNotice(self, "session", "information", session_adapter.open_cut_notice);
            }
            if (restored.preferences) |preferences| {
                self.v2_preferences = preferences;
                restored.preferences = null;
                self.provider = preferences.provider;
                self.model = preferences.model;
                self.turn_settings.effort = preferences.effort;
                self.turn_settings.fast_mode = preferences.fast_mode;
                self.turn_settings.ultrafast_mode = preferences.ultrafast_mode;
            }
        }
        self.session.configureWebFetchArtifactBlobs(self.alloc, try v2.childCapability(), v2.id());
        try self.startV2SubagentHost(v2);
        // Only now: on a failure above, the errdefer closes `v2`.
        self.v2 = v2;
        if (self.turnCancel()) |turn| v2.watchTurns(@constCast(turn.marks));
    }

    /// The run's turn in the record that the person's Ctrl+C asks for its
    /// mark in, which the session's cancel mark follows (D108). Null without
    /// the process's SIGINT handler: then nothing in this run is the
    /// person's cancel.
    fn turnCancel(self: *const AskContext) ?agent_runtime.AgentRuntimeDeps.TurnCancel {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) return .{
                .marks = &headless_interrupt.turn_marks,
                .turn = headless_interrupt.ask_turn.load(.seq_cst),
            };
        }
        return null;
    }

    /// Subagents on v2 keep their state in the parent's log (D22). A host
    /// that cannot start leaves them off and says why in the trace, as v1.
    fn startV2SubagentHost(self: *AskContext, v2: *session_adapter.Session) !void {
        const children = try self.alloc.create(subagent_child_state.V2Children);
        errdefer self.alloc.destroy(children);
        children.* = subagent_child_state.V2Children.init(self.alloc, v2, self.workspace_root);
        errdefer children.deinit();
        self.subagent_host = subagent_tool_host.Runtime.create(
            self.alloc,
            children,
            .{ .context = self, .resolve_fn = resolveAskSubagentAuthority },
            .{ .context = self, .run_fn = runAskChild },
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf("subagent", "ask subagent host unavailable root_id={s} err={t}", .{ v2.id(), err });
            children.deinit();
            self.alloc.destroy(children);
            return;
        };
        // A child whose profile lists a tool kept behind toolbox keeps toolbox.
        self.subagent_host.?.authority_resolver.toolbox_behind = &self.toolbox_behind;
        self.v2_children = children;
        self.subagent_host.?.report_sink = .{ .context = self, .post_fn = postAskReport };
        // The result lists what each subagent that works in this run uses.
        self.subagent_host.?.trackUsage();
        // What a restart left owed runs as this run's next turns.
        self.subagent_host.?.resumeReports(v2);
    }

    noinline fn toolContext(self: *AskContext) tool_runtime.Context {
        return self.toolContextWithSearch(true);
    }

    noinline fn toolContextWithSearch(self: *AskContext, configure_search: bool) tool_runtime.Context {
        const provider_capabilities = self.cfg.provider_set.select(self.provider).capabilities;
        if (configure_search and provider_capabilities.fx_search) {
            self.web_search_runtime.configure(.{
                .api_key = self.api_key,
                .credential_source = self.credential_source,
                .gateway_team = self.gateway_team,
                .worker_model = self.model,
                .gateway_retry_count = self.cfg.gateway_retry_count,
                .gateway_chat_url = self.cfg.gateway_chat_url,
            });
        }
        var tc: tool_runtime.Context = .{
            .workspace_root = self.workspace_root,
            .sandbox_policy = self.sandbox_policy,
            .access_scope = self.workspace_access.scope(self.workspace_root),
            .ignored_list_entries = self.cfg.ignored_list_entries,
            .max_list_entries = self.cfg.max_list_entries,
            .max_read_file_lines = self.cfg.max_read_file_lines,
            .max_read_file_line_len = self.cfg.max_read_file_line_len,
            .max_command_output_bytes = self.cfg.max_command_output_bytes,
            .agent_settings = self.turn_settings,
            .api_key = self.api_key,
            .agent_stream_provider = self.agentStreamProvider(),
            .gateway_team = self.gateway_team,
            .credential_source = self.credential_source,
            .account_id = self.account_id,
            .provider = self.provider,
            .provider_capabilities = provider_capabilities,
            .oauth_transport = self.cfg.gateway_provider.oauth_transport,
            .secret_store = self.cfg.secret_store,
            .model = self.model,
            .gateway_retry_count = self.cfg.gateway_retry_count,
            .gateway_chat_url = self.cfg.gateway_chat_url,
            .agent_step_limit = self.agent_step_limit,
            .permission_mode = self.permission_mode,
            .permission_grants = &.{},
            .permission_rules = self.permission_rules,
            .tool_registry = self.toolRegistry(),
            .subagent_host = self.subagent_host,
            .subagent_caller_id = self.activeSessionId(),
            .auto_classifier = self.admissionAutoClassifier(),
            .worker = &self.worker,
            .cancel_flag = self.cancelFlag(),
            .session = &self.session,
            .session_allocator = self.alloc,
            .skills_dir = self.skills_dir,
            .context_limits = self.context_limits,
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .mcp_progress = .{ .context = @ptrCast(self), .show_fn = onMcpProgress },
            .command_status = if (comptime experiment_build.included) .{ .context = @ptrCast(self), .show_fn = onCommandStatus } else null,
            .session_child_capability = self.sessionChildCapability(),
            .ephemeral_command_replay = self.managed_executions.replayStore(),
            .terminal_client = &self.terminal_client,
            .managed_executions = &self.managed_executions,
            .command_timeout_ms = self.command_timeout_ms,
            .web_fetch_runtime = &self.web_fetch_runtime,
            .web_fetch_artifact_store = self.session.webFetchArtifactStore(),
            .web_fetch_artifact_error = self.session.webFetchArtifactError(),
            .web_fetch_progress = .{ .context = @ptrCast(self), .on_progress = onWebFetchProgress },
            .web_search_runtime_ready = false,
            .web_search_backend = if (provider_capabilities.fx_search) self.web_search_runtime.dispatchBackend() else null,
            .web_search_progress = .{ .context = @ptrCast(self), .on_progress = onWebSearchProgress },
            .model_capability_resolver = .{
                .ctx = @ptrCast(self),
                .resolve_fn = resolveModelCapabilities,
            },
            .model_override_resolver = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveModelOverride,
            },
            .interactive = false,
            .lifecycle_scope = self.lifecycleContext().scope,
            .agent_trace = self.lifecycleContext().agentTrace(),
            .user_turn_id = self.user_turn_id,
        };
        if (self.mcp_host) |h| h.catalog.wire(&tc);
        tc.mcp_input_responder = askInputResponder(@ptrCast(self), self.mcp_elicitation_capabilities, &self.mcp_terminal_hung_up);
        tc.mcp_call_agent = self.mcpCallAgent();
        return tc;
    }

    /// What this run's agent lends its commands' `fx mcp call` for their whole
    /// life: a check and a call built for each request from the run's state
    /// then. A check that needs a person asks on the terminal when this run
    /// may, as the run's own prompts do, and is refused as a direct call's is
    /// when it may not (RULES H2).
    fn mcpCallAgent(self: *AskContext) mcp_call_capability.AgentCapability {
        return .{ .context = @ptrCast(self), .id = self.mcpCallAgentId(), .open_fn = openMcpCall };
    }

    fn mcpCallAgentId(self: *AskContext) u32 {
        const current = self.mcp_call_agent_id.load(.acquire);
        if (current != 0) return current;
        const fresh = mcp_call_capability.nextAgentId();
        return self.mcp_call_agent_id.cmpxchgStrong(0, fresh, .acq_rel, .acquire) orelse fresh;
    }

    /// Runs on a bridge thread. The sign-in is read and copied under its lock,
    /// since a refresh on the turn's thread replaces it.
    fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
        const self: *AskContext = @ptrCast(@alignCast(raw));
        if (self.mcp_call_ended.load(.acquire)) return error.AgentEnded;
        const ctx = try self.captureMcpCallContext(arena, opening.cancel);
        return tool_runtime.openBridgeRequest(arena, .{ .ctx = ctx }, opening);
    }

    fn captureMcpCallContext(self: *AskContext, arena: Allocator, cancel: ?*std.atomic.Value(bool)) Allocator.Error!tool_runtime.Context {
        self.credential_mutex.lockUncancelable(io_mod.getIo());
        defer self.credential_mutex.unlock(io_mod.getIo());
        var ctx = cliAdmissionContext(self, &.{}, null);
        ctx.api_key = try arena.dupe(u8, self.api_key);
        ctx.gateway_team = if (self.gateway_team) |team| try arena.dupe(u8, team) else null;
        ctx.account_id = if (self.account_id) |id| try arena.dupe(u8, id) else null;
        ctx.cancel_flag = null;
        if (ctx.auto_classifier.provider != null) {
            ctx.auto_classifier.provider_input.credential = ctx.api_key;
            ctx.auto_classifier.provider_input.tenant = ctx.gateway_team;
            ctx.auto_classifier.provider_input.account_id = ctx.account_id;
            ctx.auto_classifier.provider_input.cancel_flag = null;
        }
        if (ctx.permission_prompter != null) {
            const asker = try arena.create(BridgeAsker);
            asker.* = .{ .ctx = self, .cancel = cancel };
            ctx.permission_prompter = .{ .context = @ptrCast(asker), .request_fn = BridgeAsker.request };
        }
        return ctx;
    }

    fn modelVisibleProjectContext(self: *const AskContext) []const u8 {
        if (!self.context_enabled) return "";
        return self.context_snapshot.modelVisibleBytes();
    }

    fn toolRegistry(self: *const AskContext) tool_dispatch.Registry {
        return self.deps.tool_set.registry;
    }

    fn admissionAutoClassifier(self: *AskContext) permission_auto_classifier.Classifier {
        if (self.auto_classifier.enabled()) return self.auto_classifier;
        const reviewer = self.cfg.provider_set.select(self.provider).permission_reviewer orelse
            return permission_auto_classifier.Classifier.disabled();
        return permission_auto_classifier.Classifier.withProvider(self.provider, reviewer, .{
            .credential = self.api_key,
            .credential_source = self.credential_source,
            .account_id = self.account_id,
            .tenant = self.gateway_team,
            .endpoint = self.cfg.gateway_chat_url,
            .reviewer_model = self.turn_settings.review_model,
            .gateway_routing = .on(self.provider, self.turn_settings.provider_order, self.turn_settings.provider_strict),
            .cancel_flag = self.cancelFlag(),
        });
    }

    fn agentStreamProvider(self: *const AskContext) agent_stream_provider.Provider {
        return self.cfg.provider_set.select(self.provider).agent_stream_or_unavailable();
    }

    const HangUpSource = enum { mcp, output };

    /// Whether fx knows its terminal hung up, by a write to stdout or by a question. Every
    /// check that stops the ask's work on a dead terminal reads this one
    /// (`tests/tla/cli_hangup/CliHangupAsk.tla` `NoTurnAfterGone`).
    fn terminalHungUp(self: *const AskContext) bool {
        return self.output_terminal_hung_up.load(.acquire) or self.mcp_terminal_hung_up.load(.acquire);
    }

    /// Marks the terminal hung up, stops presentation waits and restarts before
    /// any outside-prompt lock is released (`ask_presentation.stopWaitingForTerminal`),
    /// and cancels the ask's running turn so main neither prints queued output
    /// nor starts a follow-up model call after hang-up
    /// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`,
    /// `tests/tla/cli_hangup/CliHangupAsk.tla` `NoTurnAfterGone`).
    fn noteTerminalHangUp(self: *AskContext, source: HangUpSource) void {
        switch (source) {
            .mcp => self.mcp_terminal_hung_up.store(true, .release),
            .output => self.output_terminal_hung_up.store(true, .release),
        }
        if (self.presenter != null) ask_presentation.stopWaitingForTerminal();
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) headless_interrupt.hangup_cancel.store(true, .seq_cst);
        }
        self.cancelFlag().store(true, .seq_cst);
    }

    fn writeStdout(self: *AskContext, text: []const u8) !void {
        if (self.terminalHungUp()) return error.TerminalHungUp;
        self.deps.write_stdout(self.deps.stdout_ctx, text) catch |err| {
            if (err == error.OutputReaderGone or err == error.BrokenPipe) {
                self.output_reader_gone = true;
            } else if (err == error.TerminalHungUp) {
                self.noteTerminalHangUp(.output);
            } else {
                self.output_write_failed = true;
            }
            return err;
        };
    }

    fn emitStreamEventLine(self: *AskContext, line: []const u8) !void {
        const io = io_mod.getIo();
        self.stream_events_mutex.lockUncancelable(io);
        defer self.stream_events_mutex.unlock(io);
        try self.writeStdout(line);
    }

    /// A pipe can merge stdout and stderr, so a stderr line that follows
    /// an answer line left open starts a line of its own. The swap lets
    /// only one writer add that break.
    fn writeStderr(self: *AskContext, text: []const u8) !void {
        return self.gateStderr(text, null);
    }

    /// Serializes stderr writes and holds non-prompt writes in a bounded
    /// prefix buffer until the open prompt closes.
    fn gateStderr(self: *AskContext, raw: []const u8, toggle: ?bool) !void {
        const io, const g = .{ io_mod.getIo(), &self.stderr_gate };
        g.mutex.lockUncancelable(io);
        defer g.mutex.unlock(io);
        defer if (toggle == false) g.buf.clearAndFree(self.alloc);
        const text = if (toggle) |open| blk: {
            g.open, prompt_stderr_ctx = .{ open, if (open) self else null };
            if (g.dropped > 0) debug_trace.logf("cli_ask", "deferred stderr dropped during prompt bytes={d}", .{g.dropped});
            g.dropped = 0;
            break :blk if (open and self.stderr_line_open.load(.acquire)) "\n" else if (!open and !self.cancelFlag().load(.acquire) and g.buf.items.len > 0) g.buf.items else return;
        } else if (g.open and prompt_stderr_ctx != self) {
            if (self.terminalHungUp()) return error.TerminalHungUp;
            if (raw.len > 0 and (g.dropped > 0 or held_command_line_max_bytes - g.buf.items.len < raw.len or (g.buf.capacity < g.buf.items.len + raw.len and (if (g.buf.ensureTotalCapacityPrecise(self.alloc, @min(held_command_line_max_bytes, @max(g.buf.items.len + raw.len, g.buf.capacity * 2)))) false else |_| true)))) g.dropped +|= raw.len else g.buf.appendSliceAssumeCapacity(raw);
            return;
        } else raw;
        if (self.terminalHungUp()) return error.TerminalHungUp;
        if (text.len > 0 and self.answer_line_open.swap(false, .acq_rel) and text[0] != '\n') {
            self.deps.write_stderr(self.deps.stderr_ctx, "\n") catch |err| {
                if (err == error.TerminalHungUp) self.noteTerminalHangUp(.output);
                return err;
            };
        }
        self.deps.write_stderr(self.deps.stderr_ctx, text) catch |err| {
            if (err == error.TerminalHungUp) self.noteTerminalHangUp(.output);
            return err;
        };
        if (text.len > 0) self.stderr_line_open.store(text[text.len - 1] != '\n', .release);
    }

    /// The store's notice that converting a v1 session is slow (D61).
    fn conversionNotice(context: ?*anyopaque, text: []const u8) void {
        const self: *AskContext = @ptrCast(@alignCast(context.?));
        self.writeStderr("fx ask: ") catch return;
        self.writeSafeLine(text);
    }

    /// Writes a line that names files of a v1 session folder, which is
    /// outside text, as terminal-safe text (RULES S8). A failed write drops it:
    /// stderr is the only place it could go.
    fn writeSafeLine(self: *AskContext, text: []const u8) void {
        const safe = text_utils.dupeTerminalSafeText(self.alloc, text) catch |err| {
            debug_trace.logf("convert", "action=NoticeDropped err={t} bytes={d}", .{ err, text.len });
            return;
        };
        defer mem_utils.free(self.alloc, safe);
        // A failed write to stderr has nowhere else to go.
        self.writeLine(safe) catch {};
    }

    fn writeLine(self: *AskContext, text: []const u8) !void {
        try self.writeStderr(text);
        try self.writeStderr("\n");
    }
};

pub fn run(alloc: Allocator, args: []const [:0]const u8, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !u8 {
    return runWithDeps(alloc, args, cfg, .{
        .load_startup_state = loadStartupStateDefault,
        .context_registry = context_registry,
        .tool_set = tool_set,
        .load_mcp_host = cfg.load_mcp_host,
        .install_headless_interrupt = true,
    });
}

fn selectOutputMode(quiet: bool, json: bool, stdout_is_tty: bool, no_color: bool) OutputMode {
    if (json) return .json;
    if (quiet) return .quiet;
    if (!stdout_is_tty) return .raw;
    return if (no_color) .terminal_no_color else .terminal;
}

const OutputModeOptions = struct {
    quiet: bool = false,
    json: bool = false,
    stream_events: bool = false,
    stdout_is_tty: bool = false,
    no_color: bool = false,
};

fn selectAskOutputMode(opts: OutputModeOptions) OutputMode {
    if (opts.stream_events) return .stream_events;
    return selectOutputMode(opts.quiet, opts.json, opts.stdout_is_tty, opts.no_color);
}

fn interruptStreamResultExitCode(stream_events: bool) u8 {
    const code = headless_interrupt_exit_code;
    if (stream_events) {
        debug_trace.logf("cli_ask", "stream result dropped reason=interrupted exit={d}", .{code});
    }
    return code;
}

fn traceDroppedStreamResult(stream_events: bool, err: anyerror) void {
    if (stream_events) {
        debug_trace.logf("cli_ask", "stream result dropped reason={t}", .{err});
    }
}

fn writeAskPlainErrorMessage(alloc: Allocator, deps: RunDeps, err: anyerror) !void {
    debug_trace.logf("cli_ask", "ask error err={t}", .{err});
    if (config_runtime.configuredProviderMessage(alloc, err) catch null) |message| {
        defer mem_utils.free(alloc, message);
        try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
        try deps.write_stderr(deps.stderr_ctx, message);
        try deps.write_stderr(deps.stderr_ctx, "\n");
        return;
    }
    var words: [128]u8 = undefined;
    try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
    try deps.write_stderr(
        deps.stderr_ctx,
        config_runtime.modelNotSelectedMessage(err) orelse types.plainErrorText(@errorName(err), &words),
    );
    try deps.write_stderr(deps.stderr_ctx, "\n");
}

fn handleParseAskError(
    alloc: Allocator,
    args: []const [:0]const u8,
    cfg: Config,
    deps: RunDeps,
    problem: AskUsageProblem,
    err: anyerror,
) !u8 {
    const mode = parseErrorModeFromArgs(args);
    return writeParseAskErrorResponse(alloc, cfg, deps, problem, mode, err) catch |write_err| {
        traceDroppedStreamResult(mode == .stream_events, write_err);
        return write_err;
    };
}

fn writeParseAskErrorResponse(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    problem: AskUsageProblem,
    mode: ParseErrorMode,
    err: anyerror,
) !u8 {
    const spec: struct {
        code: u8,
        err_name: []const u8,
        stderr_msg: ?[]const u8 = null,
        write_usage: bool = false,
        use_problem: bool = false,
    } = switch (err) {
        error.MissingPrompt => .{
            .code = output_contracts.usage_exit_code,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: missing prompt\n",
            .write_usage = true,
        },
        error.NoSaveResumeConflict => .{
            .code = output_contracts.usage_exit_code,
            .err_name = "InvalidAskArgs",
            .stderr_msg = "fx ask: --no-save cannot be used with --resume\n",
            .write_usage = true,
        },
        error.PromptResourceLimitExceeded => .{
            .code = 1,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: prompt exceeds the local input safety limit\n",
        },
        error.PromptInputReadFailed => .{
            .code = 1,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: failed to read prompt from stdin\n",
        },
        error.InvalidAskArgs => .{
            .code = output_contracts.usage_exit_code,
            .err_name = @errorName(err),
            .use_problem = true,
            .write_usage = true,
        },
        error.InvalidPromptText => .{
            .code = 1,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: prompt must be valid UTF-8 and contain no NUL bytes\n",
        },
        else => return err,
    };

    if (mode != .json) {
        if (spec.use_problem) try writeAskUsageProblem(alloc, deps, problem);
        if (spec.stderr_msg) |msg| try deps.write_stderr(deps.stderr_ctx, msg);
        if (spec.write_usage) try writeAskUsage(deps, cfg.command_usage);
    }
    if (mode != .text) {
        try writeErrorResultOutput(alloc, deps, mode == .stream_events, spec.err_name, spec.code);
    }
    return spec.code;
}

fn writeErrorResultOutput(
    alloc: Allocator,
    deps: RunDeps,
    stream_events: bool,
    err_name: []const u8,
    exit_code: u8,
) !void {
    const encoded = try renderResultObject(alloc, .{
        .exit_code = exit_code,
        .assistant_output = &.{},
        .error_code = err_name,
    }, stream_events);
    defer mem_utils.free(alloc, encoded);
    try deps.write_stdout(deps.stdout_ctx, encoded);
}

fn askElicitationCapabilities(
    output_mode: OutputMode,
    stdin_is_tty: bool,
    stderr_is_tty: bool,
) @import("../mcp/elicitation.zig").Capabilities {
    if (!output_mode.isTerminal() or !stdin_is_tty or !stderr_is_tty) return .{};
    return .{ .form = true, .url = true };
}

/// The responder `fx ask` gives its tools when a terminal can show a prompt. The
/// capabilities come from the terminal alone, so a run with no MCP server has
/// the same channel as one with a server.
fn askInputResponder(
    context: *anyopaque,
    capabilities: mcp_elicitation.Capabilities,
    hung_up: *const std.atomic.Value(bool),
) ?tool_mcp_runtime.InputResponder {
    if (!capabilities.any()) return null;
    return .{
        .context = context,
        .capabilities = capabilities,
        .legacy_url_manual_completion = true,
        .callback = respondToAskMcpInput,
        .declined_notice = tellAskMcpDeclined,
        .hung_up = hung_up,
    };
}

fn checkHeadlessCancellation(deps: RunDeps) !void {
    if (comptime supports_headless_interrupt) {
        if (deps.install_headless_interrupt and
            headless_interrupt.cancel_requested.load(.seq_cst))
        {
            return error.Cancelled;
        }
    }
}

/// The flag a Ctrl-C sets in this run, or `never` when the run installs no
/// interrupt handler, as `checkHeadlessCancellation` reads it.
fn startupCancelFlag(deps: RunDeps, never: *std.atomic.Value(bool)) *std.atomic.Value(bool) {
    if (comptime supports_headless_interrupt) {
        if (deps.install_headless_interrupt) return &headless_interrupt.cancel_requested;
    }
    return never;
}

fn writeAskUsage(deps: RunDeps, usage: []const u8) !void {
    try deps.write_stderr(deps.stderr_ctx, "usage: fx ");
    try deps.write_stderr(deps.stderr_ctx, usage);
    try deps.write_stderr(deps.stderr_ctx, "\n");
}

/// The `error` `fx ask --json` reports for `err`. An outage of the fx login's
/// account check keeps the code of any temporary credential failure, which
/// scripts already retry; only its text names the check.
fn askErrorCode(err: anyerror) []const u8 {
    if (err == error.FxLoginAccountCheckUnavailable) return @errorName(error.CredentialTemporarilyUnavailable);
    return @errorName(err);
}

fn askErrorNotice(err: anyerror) ?[]const u8 {
    if (auth_runtime.preparationFailureNotice(err)) |notice| return notice;
    if (config_runtime.modelNotSelectedMessage(err)) |message| return message;
    if (mcp_verbs.profileConfigNotice(err)) |notice| return notice;
    return switch (err) {
        error.ImagePreparationFailed => image_attachments.image_preparation_failed_notice,
        error.ModelImageCapabilityUnavailable => image_attachments.model_image_capability_unavailable_notice,
        else => null,
    };
}

fn runWithDeps(alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !u8 {
    var interrupt_scope = try headless_interrupt.Scope.install(
        deps.install_headless_interrupt,
    );
    defer interrupt_scope.restoreAndRedeliver();

    var problem: AskUsageProblem = .none;
    const agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
    var options = parseAskOptions(alloc, args, std.Io.File.stdin(), agent_is_fx, &problem) catch |err| {
        return handleParseAskError(alloc, args, cfg, deps, problem, err);
    };
    defer options.deinit(alloc);

    return runWithParsedOptions(alloc, &options, cfg, deps, &interrupt_scope) catch |err| {
        traceDroppedStreamResult(options.stream_events, err);
        return err;
    };
}

/// Makes the session `id` last worked in this process's folder, before the
/// run reads its settings, instructions, and tools from the folder, and says
/// so on stderr. A folder that is gone leaves the run here with a warning
/// (`resume_folder.zig`). No terminal can answer a question here (RULES H2), so
/// the run takes the default the terminal app offers: the session's folder.
/// Returns the folder the run started in when the run moved away from it,
/// so paths the person typed keep naming what they named there; the caller
/// owns it.
fn enterSessionFolder(alloc: Allocator, id: []const u8, relative_directories: bool, deps: RunDeps) !?[]u8 {
    const home = io_mod.homeDir() orelse return null;
    const saved = session_adapter.sessionFolderInProfile(alloc, home, id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            // The resume itself reports a session it cannot read.
            debug_trace.logf("session", "event=resume_folder_unread err={t}", .{err});
            return null;
        },
    };
    defer if (saved) |folder| mem_utils.free(alloc, folder);
    // A folder that is gone has no real path; the run reports it unless the
    // session's own folder still exists.
    const here: ?[]u8 = io_mod.realpathAlloc(alloc, ".") catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    errdefer if (here) |folder| mem_utils.free(alloc, folder);
    const saved_real = if (saved) |folder| try io_mod.realFolderAlloc(alloc, folder) else null;
    defer if (saved_real) |folder| mem_utils.free(alloc, folder);
    var line: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&line);
    try line.writer.writeAll("fx ask: ");
    switch (resume_folder.choose(saved, saved_real, here)) {
        .here => {
            if (here) |folder| mem_utils.free(alloc, folder);
            return null;
        },
        .elsewhere => |folder| {
            // From a folder that is gone, a relative --add-dir names nothing,
            // and the run reports it as before, never finds it in the
            // session's folder.
            if (here == null and relative_directories) return null;
            std.process.setCurrentPath(io_mod.getIo(), folder) catch |err| {
                debug_trace.logf("session", "event=resume_folder_enter_failed err={t}", .{err});
                if (here) |current| {
                    try resume_folder.writeGone(&line.writer, folder, current);
                    try line.writer.writeByte('\n');
                    try deps.write_stderr(deps.stderr_ctx, line.written());
                    mem_utils.free(alloc, current);
                }
                return null;
            };
            try resume_folder.writeWentBack(&line.writer, folder);
        },
        // `choose` names a gone folder only while fx runs in one that exists.
        .gone => |folder| {
            try resume_folder.writeGone(&line.writer, folder, here.?);
            try line.writer.writeByte('\n');
            try deps.write_stderr(deps.stderr_ctx, line.written());
            mem_utils.free(alloc, here.?);
            return null;
        },
    }
    try line.writer.writeByte('\n');
    try deps.write_stderr(deps.stderr_ctx, line.written());
    return here;
}

/// `directories` as the person meant them in `launch_folder`: a relative
/// path there names a folder under it, wherever the run then works. Caller
/// owns the list and each path.
fn directoriesFrom(alloc: Allocator, launch_folder: []const u8, directories: []const []const u8) ![][]const u8 {
    const resolved = try alloc.alloc([]const u8, directories.len);
    var filled: usize = 0;
    errdefer {
        for (resolved[0..filled]) |path| mem_utils.free(alloc, path);
        mem_utils.free(alloc, resolved);
    }
    for (directories) |path| {
        resolved[filled] = if (std.Io.Dir.path.isAbsolute(path))
            try alloc.dupe(u8, path)
        else
            try std.Io.Dir.path.resolveAlloc(alloc, &.{ launch_folder, path });
        filled += 1;
    }
    return resolved;
}

fn hasRelativePath(paths: []const []const u8) bool {
    for (paths) |path| {
        if (!std.Io.Dir.path.isAbsolute(path)) return true;
    }
    return false;
}

fn freeDirectories(alloc: Allocator, directories: [][]const u8) void {
    for (directories) |path| mem_utils.free(alloc, path);
    mem_utils.free(alloc, directories);
}

test "a relative --add-dir names the folder under the one the run started in" {
    const alloc = std.testing.allocator;
    const resolved = try directoriesFrom(alloc, "/b", &.{ "./extra", "/abs", "../up" });
    defer freeDirectories(alloc, resolved);
    try std.testing.expectEqualStrings("/b/extra", resolved[0]);
    try std.testing.expectEqualStrings("/abs", resolved[1]);
    try std.testing.expectEqualStrings("/up", resolved[2]);
}

fn runWithParsedOptions(
    alloc: Allocator,
    options: *AskOptions,
    cfg: Config,
    deps: RunDeps,
    interrupt_scope: anytype,
) !u8 {
    if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);
    if (options.image_paths.items.len > 0) {
        const workspace_root = try io_mod.realpathAlloc(alloc, ".");
        defer mem_utils.free(alloc, workspace_root);
        if (!try preflightAskImages(alloc, workspace_root, options, deps)) return 1;
    }
    const launch_folder: ?[]u8 = if (options.resume_target) |target| switch (target) {
        .id => |id| try enterSessionFolder(alloc, id, hasRelativePath(cfg.additional_directories), deps),
        // The newest session of this folder already works here.
        .last => null,
    } else null;
    defer if (launch_folder) |folder| mem_utils.free(alloc, folder);
    const directories: ?[][]const u8 = if (launch_folder) |folder|
        try directoriesFrom(alloc, folder, cfg.additional_directories)
    else
        null;
    defer if (directories) |list| freeDirectories(alloc, list);
    if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);

    var effective_cfg = cfg;
    if (directories) |list| effective_cfg.additional_directories = list;
    if (options.system_prompt_override) |sp| {
        effective_cfg.prompt_policy.system_prompt = sp;
    }

    // NO_COLOR and TERM=dumb turn color off, like --no-color.
    const no_color = options.no_color or terminal_env.colorDisabled();
    const output_mode = selectAskOutputMode(.{
        .quiet = options.quiet,
        .json = options.json_output,
        .stream_events = options.stream_events,
        .stdout_is_tty = deps.stdout_is_tty(deps.stdout_ctx),
        .no_color = no_color,
    });
    var refused_image: ?usize = null;
    const result = runPromptInternal(alloc, options.prompt, options.agent.permission, effective_cfg, .{
        .output_mode = output_mode,
        .prompt_permissions = options.prompt_permissions,
        .images = if (options.images.items.len > 0) options.images.items else &.{},
        .command_timeout_ms = options.timeout_ms,
        .save_session = !options.no_save,
        .resume_target = options.resume_target,
        .launch_folder = launch_folder,
        .color_enabled = !no_color,
        .provider_override = options.agent.provider,
        .model_override = options.agent.model,
        .effort_override = options.agent.effort,
        .fast_override = options.agent.fast,
        .ultrafast_override = options.agent.ultrafast,
        .provider_order_override = options.agent.provider_order,
        .provider_strict_override = options.agent.provider_strict,
        .settings_overrides = options.settings_overrides.items,
        .older_config_words = options.older_config_words,
        .refused_image = &refused_image,
        .deps = deps,
    }) catch |err| {
        // A hang-up also cancels the running turn through `cancelFlag()`, so
        // `TerminalHungUp` (exit 129) must win over `interrupt_scope.requested()` (130).
        if (err == error.TerminalHungUp) return err;
        if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);
        if (err == error.ImageTooLarge) if (refused_image) |index| {
            // The preflight passes a PNG that fx may fail to read only when it makes the copy.
            const reason = try image_attachments.tooLargeNotice(alloc, .ofPath(null, options.images.items[index].path));
            defer mem_utils.free(alloc, reason);
            try reportAskImageRefusal(alloc, options, deps, options.image_paths.items[index], err, reason);
            return 1;
        };
        if (err == error.OutOfMemory or
            err == error.TerminalHungUp or
            err == error.TerminalInputClosed or
            err == error.OutputReaderGone or
            err == error.OutputWriteFailed)
        {
            return err;
        }
        // The reason is on stderr already; JSON keeps the code it always had.
        if (err == error.SessionConversionRefused) {
            if (options.json_output or options.stream_events) {
                try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(error.InvalidSessionFormat), 1);
            }
            return 1;
        }
        if (err == error.OneOffSessionNotResumable and !options.json_output) {
            try deps.write_stderr(
                deps.stderr_ctx,
                "fx ask: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n",
            );
            if (options.stream_events) {
                try writeErrorResultOutput(alloc, deps, true, @errorName(err), 1);
            }
            return 1;
        }
        if (err == error.UnavailableReasoningEffort) {
            // The reason is on stderr already (`chosenEffortRejection`).
            const code = output_contracts.usage_exit_code;
            if (options.json_output or options.stream_events) {
                try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(err), code);
            }
            return code;
        }
        if (err == error.UnknownConfiguredProvider) {
            // Named by --provider, it's a bad argument; from FX_PROVIDER or a
            // settings file, it's a failure to run.
            const from_flag = options.agent.provider != null;
            const code: u8 = if (from_flag) output_contracts.usage_exit_code else 1;
            const name = if (options.agent.provider) |provider| provider.label() else config_runtime.providerEnvOverride() orelse "";
            if (!options.json_output) {
                const message = try config_runtime.unknownProviderMessage(alloc, name);
                defer mem_utils.free(alloc, message);
                try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
                try deps.write_stderr(deps.stderr_ctx, message);
                try deps.write_stderr(deps.stderr_ctx, "\n");
            }
            if (options.json_output or options.stream_events) {
                try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(err), code);
            }
            return code;
        }
        if (!options.json_output) {
            if (askErrorNotice(err)) |notice| {
                try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
                try deps.write_stderr(deps.stderr_ctx, notice);
                try deps.write_stderr(deps.stderr_ctx, "\n");
            } else if (options.stream_events) {
                try writeAskPlainErrorMessage(alloc, deps, err);
            } else {
                return err;
            }
        }
        if (options.json_output or options.stream_events) {
            try writeErrorResultOutput(alloc, deps, options.stream_events, askErrorCode(err), 1);
        }
        return 1;
    };
    defer result.deinit(alloc);

    // A hang-up cancels the turn through `cancelFlag()`, so check hang-up before
    // `interrupted` to preserve exit 129 over 130.
    if (result.mcp_terminal_hung_up or result.output_terminal_hung_up) return error.TerminalHungUp;
    if (result.interrupted or interrupt_scope.requested()) {
        return interruptStreamResultExitCode(options.stream_events);
    }
    // The answer is in the saved session, but the reader never got it.
    if (result.output_reader_gone) return error.OutputReaderGone;
    if (result.output_write_failed) return error.OutputWriteFailed;

    if (options.json_output or options.stream_events) {
        const encoded = try renderResultObject(alloc, result, options.stream_events);
        defer mem_utils.free(alloc, encoded);
        if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);
        try deps.write_stdout(deps.stdout_ctx, encoded);
    }

    return if (interrupt_scope.requested())
        headless_interrupt_exit_code
    else
        result.exit_code;
}

fn preflightAskImages(
    alloc: Allocator,
    workspace_root: []const u8,
    options: *AskOptions,
    deps: RunDeps,
) !bool {
    for (options.image_paths.items) |image_path| {
        const attachment = image_attachments.loadUserImageAttachment(
            alloc,
            workspace_root,
            image_path,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            const reason = switch (err) {
                error.FileNotFound => "image file not found",
                error.UnsupportedImageType => "unsupported image type",
                else => @errorName(err),
            };
            try reportAskImageRefusal(alloc, options, deps, image_path, err, reason);
            return false;
        };
        var attachment_owned = true;
        errdefer if (attachment_owned) types.freeImageAttachment(alloc, attachment);
        if (image_attachments.refusedBySize(attachment.path)) |too_large| {
            const reason = try image_attachments.tooLargeNotice(alloc, too_large);
            defer mem_utils.free(alloc, reason);
            try reportAskImageRefusal(alloc, options, deps, image_path, error.ImageTooLarge, reason);
            types.freeImageAttachment(alloc, attachment);
            attachment_owned = false;
            return false;
        }
        try options.images.append(alloc, attachment);
        attachment_owned = false;
    }
    return true;
}

fn reportAskImageRefusal(
    alloc: Allocator,
    options: *const AskOptions,
    deps: RunDeps,
    image_path: []const u8,
    err: anyerror,
    reason: []const u8,
) !void {
    if (!options.json_output) {
        var message: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinit_writer_allocating(&message);
        try message.writer.print("fx ask: failed to attach image \"{f}\": {s}\n", .{ text_utils.terminalSafe(image_path), reason });
        try deps.write_stderr(deps.stderr_ctx, message.written());
    }
    if (options.json_output or options.stream_events) {
        const detail = try alloc.print("{s}: {s}", .{ @errorName(err), image_path });
        defer mem_utils.free(alloc, detail);
        try writeErrorResultOutput(alloc, deps, options.stream_events, detail, 1);
    }
}

pub fn runPrompt(alloc: Allocator, prompt: []const u8, untrusted_context: ?[]const u8, agent: agent_run_flags.Overrides, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !u8 {
    const result = try runPromptWithRunFlags(alloc, prompt, untrusted_context, agent, cfg, context_registry, tool_set, .raw);
    defer result.deinit(alloc);
    if (result.output_reader_gone) return error.OutputReaderGone;
    if (result.mcp_terminal_hung_up or result.output_terminal_hung_up) return error.TerminalHungUp;
    if (result.output_write_failed) return error.OutputWriteFailed;
    return result.exit_code;
}

pub fn runPromptCapture(alloc: Allocator, prompt: []const u8, untrusted_context: ?[]const u8, agent: agent_run_flags.Overrides, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !PromptRunResult {
    return runPromptWithRunFlags(alloc, prompt, untrusted_context, agent, cfg, context_registry, tool_set, .json);
}

/// Runs `prompt` with the run flags a caller parsed, such as `fx pr` or
/// `fx issue`, so every such caller applies the same set.
fn runPromptWithRunFlags(
    alloc: Allocator,
    prompt: []const u8,
    untrusted_context: ?[]const u8,
    agent: agent_run_flags.Overrides,
    cfg: Config,
    context_registry: context_contract.Registry,
    tool_set: tool_set_contract.ToolSet,
    output_mode: OutputMode,
) !PromptRunResult {
    return runPromptInternal(alloc, prompt, agent.permission, cfg, .{
        .output_mode = output_mode,
        .images = &.{},
        .provider_override = agent.provider,
        .model_override = agent.model,
        .effort_override = agent.effort,
        .fast_override = agent.fast,
        .ultrafast_override = agent.ultrafast,
        .provider_order_override = agent.provider_order,
        .provider_strict_override = agent.provider_strict,
        .untrusted_context = untrusted_context,
        .deps = .{
            .context_registry = context_registry,
            .tool_set = tool_set,
            .load_mcp_host = cfg.load_mcp_host,
        },
    });
}

fn missingCredentialResult(
    alloc: Allocator,
    options: RunOptions,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    /// Why startup could not load the credential, when it knows, such as an
    /// older fx that changed the shared fx login.
    load_failure: ?credentials.LoadFailure,
) !PromptRunResult {
    const failure = if (load_failure) |failed| auth_runtime.classifyCredentialFailure(failed.source, failed.err) else null;
    const status = auth_runtime.StatusSnapshot{
        .required_source = auth_runtime.requestedSource(provider, preferred),
        .google_saved_without_active = auth_runtime.googleSavedWithoutActive(alloc, provider),
        .failure = failure,
    };
    const message = (try status.missingHelpFor(alloc, .cli)).?;
    defer mem_utils.free(alloc, message);
    try options.deps.write_stderr(options.deps.stderr_ctx, "fx ask: ");
    try options.deps.write_stderr(options.deps.stderr_ctx, message);
    try options.deps.write_stderr(options.deps.stderr_ctx, "\n");
    // A script that reads only `--json` can tell an older fx's change of the
    // shared login from a missing one, and what to do about it.
    const notices: []JsonNotice = if (failure != null and failure.?.older_fx_changed_login) blk: {
        const text = try alloc.dupe(u8, message);
        errdefer mem_utils.free(alloc, text);
        const list = try alloc.alloc(JsonNotice, 1);
        list[0] = .{ .topic = "auth", .tone = "error", .text = text };
        break :blk list;
    } else &.{};
    errdefer {
        freeJsonNoticeTexts(alloc, notices);
        if (notices.len > 0) mem_utils.free(alloc, notices);
    }
    return .{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .error_code = "MissingCredentials",
        .notices = notices,
    };
}

/// A terminal larger than the live area's grids hold: the TUI's launch
/// sentence, and no request goes out.
fn terminalTooLargeResult(alloc: Allocator, options: RunOptions) !PromptRunResult {
    try options.deps.write_stderr(options.deps.stderr_ctx, ui_terminal.too_large_message);
    return .{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .error_code = "TerminalTooLarge",
    };
}

const AskExitScope = struct {
    alloc: Allocator,
    owned_prompt: ?[]u8 = null,
    startup: ?*startup_state.StartupState = null,
    shutdown_command_auth: bool = false,
    gateway_pool: ?*http_pool.PoolPair = null,
    owned_resumed_model: ?[]u8 = null,
    presenter: ?*?ask_presentation.Runtime = null,
    ctx: ?*AskContext = null,
    routed_credential: ?*?credentials.Credential = null,
    /// The launch credential read that runs beside the setup, until the
    /// step that needs the credential takes it.
    startup_read: ?*startup_credential_read.Read = null,
    token_pass_run: ?*?token_pass_check.Check = null,
    restored_image_catalog: ?[]types.ImageAttachment = null,
    current_images: ?[]types.ImageAttachment = null,
    delete_unreferenced_images: bool = false,
    authorized_image_catalog: ?[]types.ImageAttachment = null,
    tool_projection: ?*tool_projection_mod.EffectiveToolProjection = null,
    context_history: ?[]types.HistoryTurn = null,
    title_task: ?*session_title_generation.Task = null,
    toolbox_arena_state: ?*std.heap.ArenaAllocator = null,
    end_paste_mode: bool = false,
    settle_open_paste_at_exit: bool = false,

    noinline fn release(self: *const AskExitScope) void {
        // Registered after `defer scope.release()`, so these run first in
        // reverse LIFO order; settle before turning paste mode off so the shell
        // gets no rest of a paste fx read part of.
        if (self.settle_open_paste_at_exit) ask_presentation.settleOpenPasteAtExit();
        if (self.end_paste_mode) ask_presentation.endPasteMode();
        // Before anything goes: a command's request and a subagent read the
        // run's state.
        if (self.ctx) |c| c.endWorkBesideRun();
        // Next: it reads with the run's startup transport.
        if (self.startup_read) |read| read.deinit();
        if (self.toolbox_arena_state) |arena| mem_utils.deinit_arena_ref(arena);
        if (self.title_task) |task| completeAskTitleTask(self.ctx.?, task);
        if (self.context_history) |h| types.freeHistoryTurnSlice(self.alloc, h);
        if (self.tool_projection) |proj| proj.deinit(self.alloc);
        if (self.authorized_image_catalog) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        if (self.delete_unreferenced_images and !self.ctx.?.prompt_snapshot_committed) {
            image_attachments.deleteUnreferencedImageSnapshots(self.current_images.?, self.restored_image_catalog.?);
        }
        if (self.current_images) |imgs| types.freeImageAttachmentSlice(self.alloc, imgs);
        if (self.restored_image_catalog) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        if (self.token_pass_run) |tp_ptr| {
            if (tp_ptr.*) |*check| check.finish(self.alloc, "ask_finished");
        }
        if (self.routed_credential) |cred_ptr| {
            if (cred_ptr.*) |*cred| cred.deinit(self.alloc);
        }
        if (self.ctx) |c| c.deinit();
        if (self.presenter) |p_ptr| {
            if (p_ptr.*) |*value| value.deinit();
        }
        if (self.owned_resumed_model) |m| mem_utils.free(self.alloc, m);
        if (self.gateway_pool) |pool| {
            if (pool.deinit() == .destroyed) self.alloc.destroy(pool);
        }
        if (self.shutdown_command_auth) command_auth.shutdown();
        if (self.startup) |s| s.deinit(self.alloc);
        if (self.owned_prompt) |p| mem_utils.free(self.alloc, p);
    }
};

/// Moves out the launch credential read that runs beside the setup when it is
/// the read `provider` with `preferred` needs. A read for another provider,
/// such as a resumed session's, stays for `AskExitScope.release` to end.
fn takeStartupRead(scope: *AskExitScope, provider: model_provider.ProviderId, preferred: ?credentials.Source) ?*startup_credential_read.Read {
    const read = scope.startup_read orelse return null;
    if (!read.request.answers(provider, preferred, .refresh_if_needed)) return null;
    scope.startup_read = null;
    return read;
}

fn runPromptInternal(alloc: Allocator, prompt: []const u8, permission_override: ?PermissionMode, initial_cfg: Config, options: RunOptions) !PromptRunResult {
    @branchHint(.cold);
    var cfg = initial_cfg;
    var scope: AskExitScope = .{ .alloc = alloc };
    defer scope.release();
    const owned_prompt = try alloc.dupe(u8, prompt);
    scope.owned_prompt = owned_prompt;

    try checkHeadlessCancellation(options.deps);
    // A Ctrl-C ends a startup login refresh that has not sent yet. Once the
    // refresh sends, it runs to its end and saves the new login, and the
    // check after it exits 130 before the gateway warm-up starts.
    var never_interrupted = std.atomic.Value(bool).init(false);
    var startup_transport: oauth_transport.Cancellable = .{
        .inner = cfg.gateway_provider.oauth_transport,
        .cancel_flag = startupCancelFlag(options.deps, &never_interrupted),
        .cancel_until_sent = true,
    };
    var startup = if (cfg.auth_mode == .host_managed)
        try startup_state.loadStartupStateForRunWithOverrides(
            alloc,
            startup_transport.provider(),
            cfg.secret_store,
            cfg.default_model,
            cfg.default_agent_step_limit,
            cfg.auth_mode,
            options.provider_override,
            options.model_override,
            options.settings_overrides,
        )
    else
        try options.deps.load_startup_state(
            alloc,
            startup_transport.provider(),
            cfg.secret_store,
            cfg.default_model,
            cfg.default_agent_step_limit,
            options.provider_override,
            options.model_override,
            options.settings_overrides,
        );
    scope.startup = &startup;
    scope.shutdown_command_auth = true;
    // A credential the Keychain holds is read beside the setup below, when
    // it may be there; the step that needs it waits for it.
    if (startup.deferred_credential) |request| {
        if (credentials.savedCredentialMayExist(cfg.secret_store, request.provider, request.preferred)) {
            scope.startup_read = try startup_credential_read.Read.start(alloc, startup_transport.provider(), cfg.secret_store, request, null);
        }
    }
    try checkHeadlessCancellation(options.deps);
    applyAskThemeChoice(startup.theme);
    cfg.provider_set.definitions = startup.configured_providers.definitions;
    // Bind gateway chat traffic to a per-process connection pool whatever
    // provider the run starts on, as the terminal does: a resumed session can
    // still be on AI Gateway. Warm one connection in the background only when
    // the run starts there.
    if (io_mod.getenv("FX_BENCH") == null) {
        if (alloc.create(http_pool.PoolPair)) |pool| {
            pool.init(alloc);
            scope.gateway_pool = pool;
            cfg.provider_set.useGatewayHttpPools(pool);
            if (startup.provider == .gateway) {
                if (gateway_client.resolveChatUrlForWarmup(cfg.gateway_chat_url)) |url| pool.warmForegroundAsync(url);
            }
        } else |_| {}
    }

    var permission_mode = toCorePermissionMode(startup.permission_mode);
    const mode_id: []const u8 = cfg.mode_registry.default_mode_id;
    if (permission_override) |explicit| permission_mode = explicit;

    if (permission_mode == .yolo and !startup.yolo_acknowledged) {
        try emitHeadlessYoloWarning(alloc, options);
    }

    if (options.older_config_words.count() > 0) {
        var warning: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinit_writer_allocating(&warning);
        try warning.writer.writeAll("fx ask: --config: ");
        try config_runtime.tool_placement.writeCommandLineWarning(&warning.writer, options.older_config_words, command_specs.old_spelling_removal);
        try warning.writer.writeByte('\n');
        try options.deps.write_stderr(options.deps.stderr_ctx, warning.written());
    }
    for (startup.config_diagnostics) |diagnostic| {
        if (diagnostic.cause == .removed_review_model and cfg.provider_set.select(startup.provider).permission_reviewer == null) continue;
        var notice_writer: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinit_writer_allocating(&notice_writer);
        if (diagnostic.note()) |text| {
            const label: []const u8 = if (diagnostic.isWarning()) "warning" else "note";
            try notice_writer.writer.print("fx ask: {s}: {s}", .{ label, text });
        } else {
            try notice_writer.writer.writeAll("fx ask: ");
            try config_runtime.writeDiagnosticLine(&notice_writer.writer, diagnostic);
        }
        try notice_writer.writer.writeByte('\n');
        const notice = try notice_writer.toOwnedSlice();
        defer mem_utils.free(alloc, notice);
        try options.deps.write_stderr(options.deps.stderr_ctx, notice);
    }

    try startup_state.applyWorkspaceLaunch(
        &startup,
        alloc,
        cfg.additional_directories,
        cfg.saved_directories_suppressed,
    );
    try checkHeadlessCancellation(options.deps);

    if (cfg.auth_mode == .local and
        options.resume_target == null and startup.credential == null and scope.startup_read == null)
    {
        if (startup.credential_load_failure) |failure| {
            if (failure.err == error.GoogleSignInRequired) return error.GoogleSignInRequired;
            if (failure.source == .google_subscription and auth_runtime.isGoogleSessionDamagedError(failure.err)) {
                return error.GoogleSessionDamaged;
            }
            if (auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
        return missingCredentialResult(alloc, options, startup.provider, startup.credential_source_preference, startup.credential_load_failure);
    }

    // The presenter outlives the context, so the context joins every subagent before the presenter is freed.
    var presenter: ?ask_presentation.Runtime = null;
    scope.presenter = &presenter;
    var ctx: AskContext = undefined;
    ctx.initInto(alloc, cfg, options.deps, startup.workspace_root);
    scope.ctx = &ctx;
    ctx.use_process_interrupt_flag = options.deps.install_headless_interrupt;
    try ctx.checkCancellation();
    var worker_events_drained = false;
    ctx.workspace_access = startup.takeWorkspaceAccess();
    ctx.output_mode = options.output_mode;
    ctx.prompt_permissions = options.prompt_permissions;
    ctx.mcp_elicitation_capabilities = askElicitationCapabilities(
        options.output_mode,
        options.deps.stdin_is_tty(options.deps.stdin_ctx),
        options.deps.stderr_is_tty(options.deps.stderr_ctx),
    );
    ctx.command_timeout_ms = options.command_timeout_ms;
    ctx.recovery_retry_budget_ms = recovery_policy.retryBudgetFromValue(io_mod.getenv("FX_TEST_RECOVERY_RETRY_BUDGET_MS"));
    ctx.model = startup.selected_model;
    ctx.provider = startup.provider;
    ctx.seed_provider = startup.seed_provider;
    ctx.seed_model = startup.seed_model;
    ctx.seed_effort = startup.seed_effort;
    ctx.seed_fast_mode = startup.seed_fast_mode;
    ctx.seed_ultrafast_mode = startup.seed_ultrafast_mode;
    ctx.requested_resume = options.resume_target;
    ctx.agent_step_limit = startup.agent_step_limit;
    ctx.context_limits = startup.context_limits;
    ctx.context_limits.applyCommandLine(cfg.context_limit_overrides);
    ctx.toolbox_behind = config_runtime.tool_placement.behindToolbox(startup.tool_placement, cfg.tool_placement_overrides);
    ctx.turn_settings = worker_runtime.AgentTurnSettings.fromStartup(&startup);
    ctx.permission_mode = permission_mode;
    ctx.mode_id = mode_id;
    ctx.permission_rules = try takeCorePermissionRules(alloc, &startup);
    ctx.context_enabled = startup.context_enabled;
    if (comptime experiment_build.included) {
        ctx.workspace_capture = startup.workspace_capture;
        ctx.user_hooks = hooks_host.Runtime.init(std.heap.c_allocator, .{
            .enabled = startup.experimental_hooks,
            .home = io_mod.homeDir(),
            .workspace_root = ctx.workspace_root,
        }) catch |err| blk: {
            debug_trace.logf("hooks", "could not start hooks: {t}", .{err});
            break :blk null;
        };
        if (comptime !host_target.is_wasm) {
            if (startup.sandbox_execution) ctx.sandbox_policy = sandbox_policy.loadForProcess(alloc);
        }
    }
    ctx.session.setConversationLanguageFromUserMessage(owned_prompt);
    if (options.save_session) {
        try ctx.checkCancellation();
        try options.deps.initialize_session_stores(&ctx);
        try ctx.checkCancellation();
        // A --provider flag or FX_PROVIDER pins the provider over a resumed
        // session's, with the model startup resolved for that provider, and
        // --model or FX_MODEL the model (`session_codec.resumedRunPair`).
        const pair = session_codec.resumedRunPair(.{ .provider = ctx.provider, .model = ctx.model }, .{
            .provider = if (options.provider_override != null or config_runtime.providerEnvOverride() != null)
                .{ .provider = startup.provider, .model = startup.selected_model }
            else
                null,
            .model = if (startup.model_source == .process_override) startup.selected_model else null,
        });
        ctx.provider = pair.provider;
        ctx.model = pair.model;
        if (startup.model_source != .process_override and ctx.requested_resume != null) {
            scope.owned_resumed_model = try alloc.dupe(u8, ctx.model);
            ctx.model = scope.owned_resumed_model.?;
        }
        // An environment value wins on a resume without rewriting the saved
        // preference. CLI flags below are the final layer, and are saved.
        if (startup.ultrafast_process_override) |ultrafast| ctx.turn_settings.ultrafast_mode = ultrafast;
        ctx.session.setConversationLanguageFromUserMessage(owned_prompt);
    }

    // Ask flags win over startup and over a resumed session's preferences.
    // Each value goes to `session_codec.runChoices` with its source, and what
    // it returns is saved below as the session's choices.
    var run_values: session_codec.RunValues = .{ .durable_provider_model = startup.durable_provider_model };
    // The run's provider always goes with its source: a model flag is kept
    // only together with the provider it ran on (`session_codec.runChoices`).
    run_values.provider = .{
        .value = ctx.provider,
        .source = if (options.provider_override != null)
            .flag
        else if (config_runtime.providerEnvOverride() != null)
            .env
        else if (ctx.requested_resume != null)
            .session
        else
            // The settings files' provider, or fx's default when they name none.
            .settings,
    };
    if (startup.model_source == .process_override) {
        run_values.model = .{ .value = ctx.model, .source = .env };
    }
    if (options.model_override) |model| {
        ctx.model = model;
        run_values.model = .{ .value = model, .source = .flag };
    }
    // A session saved with no model (`session_codec.no_model`) keeps its
    // provider and takes the model a new run takes for it: a flag or
    // FX_MODEL above, else the settings' model for it, else the not-selected
    // refusal, here, before any request.
    if (session_codec.isNoModel(ctx.model)) ctx.model = try startup.settingsModelFor(ctx.provider);
    if (options.effort_override) |effort| {
        ctx.turn_settings.effort = effort;
        run_values.effort = .{ .value = effort, .source = .flag };
    }
    if (options.fast_override) |fast| {
        ctx.turn_settings.fast_mode = fast;
        if (fast) ctx.turn_settings.ultrafast_mode = false;
        run_values.fast_mode = .{ .value = fast, .source = .flag };
    } else if (options.model_override != null and ctx.requested_resume == null and
        startup.fast_mode_source == .compiled_default)
    {
        // Default fast mode applies to the compiled default model only; an
        // explicit model override drops it unless --fast restores it, so
        // the --model flag chose it off.
        ctx.turn_settings.fast_mode = false;
        run_values.fast_mode = .{ .value = false, .source = .flag };
    }
    if (options.ultrafast_override) |ultrafast| {
        ctx.turn_settings.ultrafast_mode = ultrafast;
        if (ultrafast) ctx.turn_settings.fast_mode = false;
        run_values.ultrafast_mode = .{ .value = ultrafast, .source = .flag };
    } else if (options.model_override != null and ctx.requested_resume == null and
        startup.ultrafast_mode_source == .compiled_default)
    {
        // Ultrafast mode must never follow an explicit model override by default.
        ctx.turn_settings.ultrafast_mode = false;
        run_values.ultrafast_mode = .{ .value = false, .source = .flag };
    }
    if (options.provider_order_override) |order| {
        ctx.turn_settings.provider_order = order;
    }
    if (options.provider_strict_override) |strict| {
        ctx.turn_settings.provider_strict = strict;
    }
    ask_presentation.paste_marks.resetForRun();
    const run_paste_mode = beginRunPasteMode();
    scope.end_paste_mode = run_paste_mode;
    // Before the mode goes off: the shell gets no rest of a paste fx read
    // part of.
    scope.settle_open_paste_at_exit = run_paste_mode;
    if (options.output_mode.isTerminal()) {
        presenter = ask_presentation.Runtime.init(alloc, .{
            .model = ctx.model,
            .effort = if (ctx.turn_settings.effort.isDefault()) "" else ctx.turn_settings.effort.displayLabel(),
            .fast_mode = ctx.turn_settings.fast_mode,
            .ultrafast_mode = ctx.turn_settings.ultrafast_mode,
        }, options.output_mode == .terminal_no_color) catch |err| switch (err) {
            error.TerminalTooLarge => return terminalTooLargeResult(alloc, options),
            else => |other| return other,
        };
        presenter.?.setCollapseToolCalls(startup.collapse_tool_calls);
        presenter.?.command_rows = .{
            .registry = ctx.toolRegistry(),
            .workspace_root = ctx.workspace_root,
            .sessions = .{ .terminal_client = &ctx.terminal_client, .managed_executions = &ctx.managed_executions },
        };
        ctx.presenter = &presenter.?;
        if (presenter.?.themeNotice()) |text| {
            try presenter.?.pushNotice(.{ .topic = "theme", .tone = .warning, .body = text });
        }
    }

    var routed_credential: ?credentials.Credential = null;
    scope.routed_credential = &routed_credential;
    if (cfg.auth_mode == .host_managed) {
        ctx.api_key = "";
        ctx.gateway_team = null;
        ctx.credential_source = .host_managed;
        ctx.account_id = null;
        ctx.model_catalog_access = .host_managed;
    } else {
        const startup_matches_final_model = if (startup.credential) |credential|
            startup.provider.same_authority(ctx.provider) and model_provider.authorizesCredential(ctx.provider, credential.source)
        else
            false;
        const startup_credential_is_final = startup_matches_final_model and
            !credentials.sourceRefreshable(startup.credential.?.source);
        const credential: *const credentials.Credential = if (startup_credential_is_final)
            &startup.credential.?
        else routed: {
            const preferred_source = if (model_provider.authorizesCredential(ctx.provider, startup.credential_source_preference))
                startup.credential_source_preference
            else
                null;
            // The same Ctrl-C rule as the startup refresh above: it ends a
            // resumed session's refresh that has not sent.
            var routed_transport: oauth_transport.Cancellable = .{
                .inner = cfg.gateway_provider.oauth_transport,
                .cancel_flag = startupCancelFlag(options.deps, &never_interrupted),
                .cancel_until_sent = true,
            };
            // Startup has usually just read this credential; preparing that
            // read spares a second read of the store, a Keychain helper on macOS.
            var startup_read = startup.takeCredentialRead(ctx.provider, preferred_source, .refresh_if_needed);
            // Why the read found no credential, when it knows, for the
            // message: such as an older fx that changed the shared fx login.
            var read_failure: ?credentials.LoadFailure = null;
            routed_credential = if (startup_read) |*read| prepared: {
                read_failure = read.failure;
                break :prepared try auth_runtime.prepareReadCredential(alloc, ctx.provider, read);
            } else if (takeStartupRead(&scope, ctx.provider, preferred_source)) |read| prepared: {
                const finished = read.finish();
                if (finished) |resolution| read_failure = resolution.failure else |_| {}
                break :prepared try auth_runtime.prepareCredentialRead(alloc, ctx.provider, preferred_source, finished);
            } else prepared: {
                const resolved = credentials.resolveForProvider(
                    alloc,
                    routed_transport.provider(),
                    cfg.secret_store,
                    .refresh_if_needed,
                    ctx.provider,
                    preferred_source,
                );
                if (resolved) |resolution| read_failure = resolution.failure else |_| {}
                break :prepared try auth_runtime.prepareCredentialRead(alloc, ctx.provider, preferred_source, resolved);
            };
            if (routed_credential == null) {
                return missingCredentialResult(alloc, options, ctx.provider, preferred_source, read_failure);
            }
            break :routed &routed_credential.?;
        };
        // A Ctrl-C after the resumed session's refresh sent ends the run here,
        // before the Token Pass check or the image catalog starts.
        try ctx.checkCancellation();
        ctx.api_key = credential.token;
        ctx.gateway_team = credential.gatewayTeam();
        ctx.credential_source = credential.source;
        ctx.account_id = credential.accountId();
        ctx.model_catalog_access = credentials.catalogAccessForCredentialAndAccount(
            credential.source,
            credential.token,
            credential.gatewayTeam(),
            credential.accountId(),
        );
    }
    if (comptime !std_builtin.is_test) if (io_mod.homeDir()) |home| {
        if (configureSavedCatalogCopy(&ctx, home, options.save_session)) startCatalogLoad(&ctx);
    };

    // A team with Token Pass starts a new session on the Token Pass default
    // when nothing chose the model. The check refreshes the saved answer
    // while the turn runs, and waits for it only when fx has none.
    var token_pass_run: ?token_pass_check.Check = null;
    scope.token_pass_run = &token_pass_run;
    var token_pass_start = false;
    // Unit tests share the real provider bundles, so a test's check would ask
    // AI Gateway, and a request it walked away from frees into the test
    // allocator after the test ended.
    const token_pass_source: ?credentials.Source = if (comptime std_builtin.is_test)
        null
    else if (ctx.provider == .gateway and cfg.auth_mode != .host_managed)
        ctx.credential_source
    else
        null;
    if (token_pass_source) |source| {
        if (token_pass_check.name(alloc, source, ctx.api_key, ctx.account_id, ctx.gateway_team)) |named| {
            token_pass_run = .{
                .named = named,
                .home = io_mod.homeDir(),
                // A run that saves nothing (`--no-save`) leaves the saved answer as it was.
                .use = if (options.save_session) .read_and_save else .read_only,
            };
            token_pass_run.?.begin(
                alloc,
                cfg.provider_set.select(.gateway).credits orelse gateway_provider.unavailable_credits_provider,
                .{ .credential = ctx.api_key, .credential_source = source, .tenant = ctx.gateway_team },
            );
            // Overlap `/models` with `/credits` on cold startup (RULES.md P1).
            startCatalogLoad(&ctx);
            const nothing_chose_model = startup.model_source == .compiled_default and
                options.model_override == null and
                ctx.requested_resume == null and
                ctx.session.agent.history.items.len == 0;
            if (nothing_chose_model) {
                token_pass_run.?.awaitAnswer(alloc, ctx.cancelFlag());
                try ctx.checkCancellation();
            }
            // Without an answer, the catalog's Token Pass marks can answer for
            // the team; the turn reuses the catalog this loads.
            if (nothing_chose_model and !token_pass_run.?.has_pass and !token_pass_run.?.answered) {
                _ = resolveModelCapabilities(&ctx, alloc, ctx.model) catch |err| {
                    debug_trace.logf("token_pass", "catalog not loaded for the start model err={t}", .{err});
                };
                _ = token_pass_run.?.observeCatalog(alloc);
            }
            if (token_pass_run.?.has_pass and nothing_chose_model) {
                debug_trace.logf("token_pass", "start model={s}", .{token_pass.default_model});
                ctx.model = token_pass.default_model;
                token_pass_start = true;
                // Token Pass credit pays only for standard speed.
                if (options.fast_override == null) ctx.turn_settings.fast_mode = false;
                if (options.ultrafast_override == null) ctx.turn_settings.ultrafast_mode = false;
            }
        }
    }

    // The one point where the run's model and its catalog access are final:
    // after sign-in and Token Pass, and before the first request. The effort
    // check reads the model's real catalog here, and the run's choices are
    // saved only once the run goes ahead.
    if (options.effort_override) |effort| {
        if (try chosenEffortRejection(&ctx, alloc, effort)) |message| {
            defer mem_utils.free(alloc, message);
            if (options.output_mode != .json) try writeStderrLine(&ctx, "fx ask: ", message);
            return error.UnavailableReasoningEffort;
        }
    }
    if (ctx.v2) |v2| {
        // A model the run's provider does not list is not kept with it.
        if (flaggedModel(run_values) != null) run_values.model_served = catalogListsModel(&ctx, alloc, ctx.model);
        const run_choices = session_codec.runChoices(run_values);
        if (run_choices.any()) {
            ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer ctx.session_write_mutex.unlock(io_mod.getIo());
            try saveRunChoices(alloc, v2, run_choices);
        }
        if (token_pass_start) {
            ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer ctx.session_write_mutex.unlock(io_mod.getIo());
            try saveStartModel(alloc, v2, ctx.model);
        }
        if (run_choices.provider_not_kept) |not_kept| {
            const line = try not_kept.text(alloc);
            defer mem_utils.free(alloc, line);
            try writeStderrLine(&ctx, "fx ask: note: ", line);
        }
        if (run_choices.model_not_kept) |not_kept| {
            const line = try not_kept.text(alloc);
            defer mem_utils.free(alloc, line);
            try writeStderrLine(&ctx, "fx ask: note: ", line);
        }
    }

    const restored_image_catalog = try ctx.session.snapshotImageCatalog(alloc, &.{});
    scope.restored_image_catalog = restored_image_catalog;
    const restored_image_bounds = try image_attachments.calculate_next_image_id(restored_image_catalog);

    const current_images = try types.dupeImageAttachmentSlice(alloc, options.images);
    scope.current_images = current_images;
    scope.delete_unreferenced_images = options.save_session;
    if (current_images.len > 0) {
        try ctx.checkCancellation();
        _ = std.math.add(
            usize,
            restored_image_bounds.next_id,
            current_images.len - 1,
        ) catch return failPromptRunResult(error.ImageIdOverflow);
        for (current_images, 0..) |*image, index| image.id = restored_image_bounds.next_id + index;
        try ctx.captureImageAttachments(current_images, options.refused_image);
        try ctx.checkCancellation();
    }

    const authorized_image_catalog = try ctx.session.snapshotImageCatalog(alloc, current_images);
    scope.authorized_image_catalog = authorized_image_catalog;

    try ctx.checkCancellation();
    ctx.loaded_skills = try options.deps.load_skills(
        alloc,
        startup.workspace_root,
        cfg.skill_root_policy,
    );
    const loaded_skills = &ctx.loaded_skills;
    try ctx.checkCancellation();
    skill_runtime.traceDiagnostics("ask_startup", loaded_skills.diagnostics);
    ctx.skills_dir = loaded_skills.dir;
    loaded_skills.dir = &.{};
    if (startup.context_enabled) {
        try ctx.checkCancellation();
        var instructions: runtime_user_hooks.InstructionFilterState = .{ .lifecycle = ctx.lifecycleContext() };
        const read_rules: permissions.InstructionReadRules = .{
            .mode = ctx.permission_mode,
            .rules = ctx.permission_rules,
            .workspace_root = startup.workspace_root,
        };
        ctx.context_snapshot = try ctx.deps.context_registry.gatherDefaultSnapshot(alloc, .{
            .workspace_root = startup.workspace_root,
            .access_scope = ctx.workspace_access.scope(ctx.workspace_root),
            .context_limits = ctx.context_limits,
            .instruction_filter = instructions.filter(),
            .read_policy = read_rules.policy(),
        });
        try ctx.checkCancellation();
        for (ctx.context_snapshot.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);
    }

    try ctx.checkCancellation();
    if (options.deps.load_mcp_host) |load_host| {
        ctx.mcp_host = try load_host(alloc, startup.workspace_root, ctx.toolRegistry(), .{ .questions = ctx.mcp_elicitation_capabilities });
        if (ctx.mcp_host) |h| try reportUnapprovedMcpServers(&ctx, h, options.launch_folder);
    }
    try ctx.checkCancellation();
    const session_child_capability = ctx.sessionChildCapability();
    var tool_projection = try buildAskGatewayToolProjection(alloc, ctx.cfg.mode_registry, options.deps.tool_set, ctx.mode_id, .{
        .permission_mode = ctx.permission_mode,
        .permission_rules = ctx.permission_rules,
        .subagent_available = ctx.subagent_host != null,
        // No person and no parent answers a question in an fx ask run; the
        // run's instructions ask for a plain-text question instead.
        .questions_answerable = false,
        .behind_toolbox = ctx.toolbox_behind.slice(),
    }, session_child_capability != null, ctx.sandbox_policy != null);
    scope.tool_projection = &tool_projection;

    const context_history = try ctx.session.snapshotHistory(alloc);
    scope.context_history = context_history;
    ctx.active_turn_id = debug_trace.nextTurnId();
    ctx.user_turn_id = ctx.active_turn_id;

    const job: worker_runtime.QueuedPrompt = .{
        .turn_id = ctx.active_turn_id,
        // The user gave `fx ask` this prompt. A report's turn after it takes
        // the report's author.
        .author = .user,
        .prompt = owned_prompt,
        .images = current_images,
        .authorized_image_catalog = authorized_image_catalog,
        .model = @constCast(ctx.model),
        .api_key = @constCast(ctx.api_key),
        .gateway_team = if (ctx.gateway_team) |team| @constCast(team) else null,
        .credential_source = ctx.credential_source,
        .account_id = if (ctx.account_id) |account_id| @constCast(account_id) else null,
        .provider = ctx.provider,
        .permission_mode = ctx.permission_mode,
        .history = context_history,
        .grants = &.{},
        // process_queued_prompt is synchronous here; AskContext keeps the
        // immutable snapshot allocations alive for the whole call.
        .context_snapshot = ctx.context_snapshot,
        .untrusted_context = options.untrusted_context,
        .stale_shell_handles = ctx.session.takeStaleShellHandles(),
        // The loop reads the turn's settings from the job, as it does for
        // the terminal's and ACP's turns.
        .agent_settings = ctx.turn_settings,
    };

    // The run's writes are its one turn's (`Session.turnBegins`).
    if (ctx.v2) |v2| if (ctx.turnCancel()) |turn| v2.turnBegins(turn.turn);
    const deps = agentRuntimeDeps(&ctx);
    const semantic_presentation = if (ctx.presenter) |value| value.semanticSink() else null;
    try ctx.checkCancellation();
    const title_task = maybeStartAskTitleTask(
        &ctx,
        startup.session_title_generation,
        owned_prompt,
        options.save_session and ctx.requested_resume == null,
        if (token_pass_run) |*tp| tp else null,
    );
    scope.title_task = title_task;
    var toolbox_arena_state = std.heap.ArenaAllocator.init(alloc);
    scope.toolbox_arena_state = &toolbox_arena_state;
    const toolbox_mcp_servers = try toolboxMcpServerNames(toolbox_arena_state.allocator(), &ctx);
    const toolbox_mcp_tools = try toolboxMcpTools(toolbox_arena_state.allocator(), &ctx);
    const turn_config: agent_runtime.Config = .{
        .system_prompt = cfg.prompt_policy.system_prompt,
        .model_prompt_overlay = cfg.prompt_policy.modelPromptOverlay(ctx.model),
        .skill_catalog = .{ .skills = loaded_skills.skills, .diagnostics = loaded_skills.diagnostics },
        .toolbox_mcp_servers = toolbox_mcp_servers,
        .toolbox_mcp_tools = toolbox_mcp_tools,
        .toolbox_behind = tool_projection.toolbox_builtins,
        .gateway_retry_count = cfg.gateway_retry_count,
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .provider_capabilities = cfg.provider_set.select(ctx.provider).capabilities,
        .custom_tool_guidance = tool_projection.custom_guidance,
        .agent_step_limit = startup.agent_step_limit,
        .cancel_flag = ctx.cancelFlag(),
        .recovery_retry_budget_ms = ctx.recovery_retry_budget_ms,
        .recovery_retry_budget_exhausted = &ctx.retry_budget_exhausted,
        .omit_reasoning_summary = true,
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.workspace_access.scope(ctx.workspace_root),
        .context_limits = ctx.context_limits,
        .session_child_capability = session_child_capability,
        .ephemeral_command_replay = if (session_child_capability == null)
            &ctx.ephemeral_command_replay
        else
            null,
    };
    if (options.output_mode.streamsEvents()) {
        const line = try renderTurnStartEventJson(
            alloc,
            ctx.activeSessionId() orelse "",
            ctx.model,
            ctx.provider.label(),
        );
        defer mem_utils.free(alloc, line);
        try ctx.emitStreamEventLine(line);
    }
    if (try runAskTurn(&ctx, alloc, options, &deps, semantic_presentation, turn_config, job, false)) |early| return early;
    // The ask ends once its whole tree is quiet: mail that waits when a turn
    // ends runs as the ask's next turn, as one wakes an idle main.
    // When fx ask's own turn ended because its retry budget ran out, stop
    // waiting and let `ctx.deinit()` cancel and join any running subagents.
    while (ctx.subagent_host) |tree| {
        try stopTreeOnTerminalHangUp(&ctx, tree, .none);
        if (ctx.retry_budget_exhausted) {
            tree.closeTree();
            break;
        }
        switch (tree.awaitMailOrQuiet(&ctx.worker, ctx.cancelFlag())) {
            .quiet, .stopped => break,
            .mail => {},
            // fx ask cannot show an approval, and main had its turn: refuse
            // what it left unanswered, so the subagents resume, report, and
            // their reports wake main again (`ParentApproval.tla` `Fallback`).
            .approvals_unanswered => {
                const refused = tree.refuseUnansweredApprovals();
                if (refused == 0) {
                    // Nothing could be refused, so the next check would see the
                    // same state at once: wait one poll first (RULES.md D9).
                    debug_trace.eventf("mailbox", "approvals_refusal_empty", .{}, "reason=nothing_refused", .{});
                    if (ctx.cancelFlag().load(.seq_cst)) break;
                    _ = ctx.worker.waitForPostOrNudgeTimeout(subagent_tool_host.Runtime.cancel_poll);
                }
                continue;
            },
        }
        // The take marks the turn, so mail posted from then on joins it.
        const turn_id = debug_trace.nextTurnId();
        const next = ctx.worker.takeQueuedPromptForTurn(std.heap.c_allocator, turn_id) orelse continue;
        defer worker_runtime.freeQueuedPrompt(std.heap.c_allocator, next);
        var turn_marked = true;
        defer if (turn_marked) ctx.worker.finishProcessing();
        try stopTreeOnTerminalHangUp(&ctx, tree, .dropped);
        try ctx.checkCancellation();
        const history = try ctx.session.snapshotHistory(alloc);
        defer types.freeHistoryTurnSlice(alloc, history);
        // The images the session holds, as the app's turns get them, so a
        // message to a subagent names their saved files on this turn too.
        const image_catalog = try ctx.session.snapshotImageCatalog(alloc, &.{});
        defer types.freeImageAttachmentSlice(alloc, image_catalog);
        ctx.active_turn_id = turn_id;
        var follow = job;
        follow.turn_id = ctx.active_turn_id;
        follow.prompt = next.prompt;
        follow.author = next.author;
        follow.delivery = .continuation;
        follow.images = &.{};
        follow.untrusted_context = null;
        follow.authorized_image_catalog = image_catalog;
        follow.history = history;
        try stopTreeOnTerminalHangUp(&ctx, tree, .dropped);
        debug_trace.eventf("mailbox", "ask_next_turn", .{ .turn_id = ctx.active_turn_id }, "author={s}", .{@tagName(next.author)});
        // runAskTurn ends the turn the take marked.
        turn_marked = false;
        if (try runAskTurn(&ctx, alloc, options, &deps, semantic_presentation, turn_config, follow, true)) |early| return early;
    }
    worker_events_drained = true;
    // A hang-up discovered while awaiting mail (or by a subagent question)
    // closes the subagent tree and ends quietly before `presenter.finish()`
    // or blank-tail flushes can write.
    if (ctx.subagent_host) |tree| try stopTreeOnTerminalHangUp(&ctx, tree, .none);
    if (ctx.terminalHungUp()) return error.TerminalHungUp;
    // The run is over, so its commands' requests end here: a prompt one
    // shows ends, and the rows the run pushed meanwhile are drawn below it.
    ctx.endMcpCalls();
    if (ctx.presenter) |value| try value.finish();
    if (ctx.output_mode == .raw) try flushRawBlankTail(&ctx);
    if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
        try flushUnclosedStreamToolEnds(&ctx, .failed, null);
    }

    return takePromptRunResult(&ctx, alloc);
}

/// Whether the mail loop had already taken a queued prompt when the terminal
/// hung up. A taken prompt is dropped: its turn never runs.
const QueuedPromptAtHangUp = enum { none, dropped };

/// A terminal that hung up, found at a tool question or by a write to stdout,
/// ends the whole ask, not only the child that asked: no turn starts after it
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`,
/// `tests/tla/cli_hangup/CliHangupAsk.tla` `NoTurnAfterGone`).
/// `tree` is the ask's subagent host, or any value with a `closeTree` method.
fn stopTreeOnTerminalHangUp(ctx: *AskContext, tree: anytype, queued_prompt: QueuedPromptAtHangUp) error{TerminalHungUp}!void {
    if (!ctx.terminalHungUp()) return;
    tree.closeTree();
    debug_trace.logf("cli_ask", "terminal hung up: closed the subagent tree, queued_prompt_dropped={} reason=terminal_hung_up", .{queued_prompt == .dropped});
    return error.TerminalHungUp;
}

/// Runs one of the ask's turns. Returns the ask's result when the turn ends
/// it early: a permission it cannot ask for, or a failure in JSON output.
/// `marked` says the worker already marks the turn, as the take of its mail
/// did; the turn then ends it.
fn runAskTurn(
    ctx: *AskContext,
    alloc: Allocator,
    options: RunOptions,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    config: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
    marked: bool,
) !?PromptRunResult {
    // Mail that arrives while the turn runs joins it at its next boundary, as
    // in the app; what the turn leaves waits and runs as the ask's next turn
    // (`tests/tla/subagent/MainMail.tla` JoinsOpenTurn).
    const processing = marked or (ctx.subagent_host != null and ctx.worker.beginDirectProcessing(job.turn_id));
    defer if (processing) ctx.worker.finishProcessing();
    ctx.retry_budget_exhausted = false;
    ctx.turn_failure_told = false;
    const processed = options.deps.process_queued_prompt(&ctx.session.agent, deps, semantic_presentation, ctx.lifecycleContext(), config, job);
    // The next turn starts the agent's usage over, so this one's is taken
    // now, whether the turn ended well or not.
    ctx.takeTurnUsage();
    processed catch |err| switch (err) {
        error.NonInteractivePermissionRequired => {
            if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
                try flushUnclosedStreamToolEnds(ctx, .denied, "NonInteractivePermissionRequired");
            }
            var result = try takePromptRunResult(ctx, alloc);
            result.exit_code = 1;
            result.error_code = "NonInteractivePermissionRequired";
            return result;
        },
        else => {
            if (ctx.terminalHungUp()) {
                if (ctx.subagent_host) |tree| try stopTreeOnTerminalHangUp(ctx, tree, .none);
                return error.TerminalHungUp;
            }
            if (err == error.TerminalHungUp or
                err == error.TerminalInputClosed or
                err == error.OutputReaderGone or
                err == error.OutputWriteFailed)
            {
                return err;
            }
            if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
                try flushUnclosedStreamToolEnds(ctx, .failed, @errorName(err));
            }
            if (!options.output_mode.capturesJson() and !ctx.turn_failure_told) return err;
            var failed_result = try takePromptRunResult(ctx, alloc);
            failed_result.exit_code = 1;
            failed_result.error_code = askErrorCode(err);
            return failed_result;
        },
    };
    if (ctx.terminalHungUp()) {
        if (ctx.subagent_host) |tree| try stopTreeOnTerminalHangUp(ctx, tree, .none);
        return error.TerminalHungUp;
    }
    return null;
}

/// Starts background title generation for a fresh saved session. The task runs
/// concurrently with the first turn and is applied by `completeAskTitleTask`
/// on every exit path. The locally derived title remains when generation is
/// skipped or unavailable.
fn maybeStartAskTitleTask(
    ctx: *AskContext,
    setting_enabled: bool,
    prompt: []const u8,
    fresh_session: bool,
    token_pass_run: ?*token_pass_check.Check,
) ?*session_title_generation.Task {
    // Unit tests share the real provider bundles; never spawn network side
    // calls from a test process. Wiring is covered by e2e mock servers.
    if (comptime @import("builtin").is_test) return null;
    if (comptime @import("builtin").target.os.tag == .wasi) return null;
    if (!setting_enabled or !fresh_session) return null;
    if (ctx.session.agent.history.items.len != 0) return null;
    const session_id = ctx.activeSessionId() orelse return null;
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    const provider_title_model = bundle.title_model orelse return null;
    // A Token Pass session of a team with Token Pass titles itself with a
    // Token Pass model the catalog marks, so the title waits for the catalog
    // unless a warm cached copy already lists `ctx.model` and Token Pass
    // fallback does not need live catalog marks to decide its title model.
    const title_model = if (ctx.provider == .gateway) title: {
        const needs_live_token_pass = if (token_pass_run) |tp| blk: {
            tp.takeAnswer(ctx.alloc);
            break :blk !tp.answered and !tp.has_pass and token_pass_team.snapshot().models.contains(ctx.model);
        } else false;
        if (!availableModelCapabilities(ctx, ctx.model).catalog_listed or needs_live_token_pass) {
            _ = resolveModelCapabilities(ctx, ctx.alloc, ctx.model) catch |err| {
                debug_trace.logf("token_pass", "catalog not loaded for the title model err={t}", .{err});
            };
        }
        break :title token_pass_team.modelForSideCall(.title, ctx.model, provider_title_model);
    } else provider_title_model;
    const agent_stream = bundle.agent_stream orelse return null;
    const excerpt = session_title_generation.promptExcerpt(prompt) orelse return null;
    // A custom connection may need no key; its adapter checks the one it gets.
    if (ctx.credential_source != .host_managed and ctx.credential_source != .configured and ctx.api_key.len == 0) return null;
    if (auth_runtime.SharedSignIn.forSource(ctx.credential_source, ctx.account_id, ctx.gateway_team)) |sign_in| {
        if (!auth_runtime.requestPathCredentialVerifiedRecently(sign_in.source)) {
            var stored = (auth_runtime.readStoredCredential(ctx.alloc, sign_in) catch return null) orelse return null;
            stored.deinit(ctx.alloc);
        }
    }
    const task = session_title_generation.Task.create(.{
        .session_id = session_id,
        .model = title_model,
        .prompt_excerpt = excerpt,
        .api_key = if (ctx.api_key.len > 0) ctx.api_key else null,
        .gateway_team = ctx.gateway_team,
        .account_id = ctx.account_id,
        .credential_source = ctx.credential_source,
        .reads_shared_sign_in = true,
        .stream_provider = agent_stream,
        .gateway_routing = .on(ctx.provider, ctx.turn_settings.provider_order, ctx.turn_settings.provider_strict),
        .reasoning = if (ctx.provider == .gateway)
            session_title_generation.reasoningFor(ctx.provider, availableModelCapabilities(ctx, title_model))
        else
            null,
    }) catch return null;
    task.spawn() catch |err| {
        debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={t}", .{err});
        task.destroy();
        return null;
    };
    return task;
}

/// `fx ask` exits as soon as its turn ends without waiting for title generation.
const title_exit_grace_ms: u32 = 0;

/// Installs a generated title if the task finished before the turn ended, and
/// otherwise cancels it immediately with no exit wait. A pending title is
/// dropped and traced, and the session keeps the title derived from its first
/// prompt.
fn completeAskTitleTask(ctx: *AskContext, task: *session_title_generation.Task) void {
    defer task.destroy();
    task.joinOrCancel(ctx.cancelFlag(), title_exit_grace_ms);
    if (ctx.cancelFlag().load(.seq_cst) or task.isCancelled()) {
        debug_trace.logf("session", "event=title_generation_apply result=dropped reason=cancelled session={s}", .{task.session_id});
        return;
    }
    const title = task.takeTitle() orelse return;
    defer mem_utils.free(std.heap.c_allocator, title);
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    if (ctx.v2) |v2| {
        if (!std.mem.eql(u8, v2.id(), task.session_id)) {
            debug_trace.logf("session", "event=title_generation_apply result=dropped reason=session_changed session={s}", .{task.session_id});
            return;
        }
        const installed = v2.installGeneratedTitle(ctx.session.agent.history.items, title) catch |err| {
            debug_trace.logf("session", "event=title_generation_apply result=failed session={s} err={t}", .{ task.session_id, err });
            return;
        };
        if (installed) debug_trace.logf("session", "event=title_generation_apply result=installed session={s}", .{task.session_id});
    }
}

/// Reports a pending shell snapshot fallback once.
fn writeShellSnapshotNotice(ctx: *AskContext) void {
    var buffer: [shell_snapshot.max_notice_bytes]u8 = undefined;
    const notice = shell_snapshot.processOwner().takeUiNotice(&buffer) orelse return;
    if (ctx.presenter) |presenter| {
        // A failed draw stays pending in the presentation and is reported at finish.
        presenter.pushNotice(.{ .topic = "startup", .tone = .warning, .body = notice }) catch return;
        return;
    }
    ctx.writeStderr("fx ask: warning: ") catch return;
    ctx.writeStderr(notice) catch return;
    ctx.writeStderr("\n") catch return;
}

/// Writes a shell run's notice lines to stderr, each once, when the call ends. Raw and
/// quiet output show them; `--json` output is unchanged, and a terminal shows them in the row.
fn writeShellRunNotice(ctx: *AskContext, memory: types.ToolResultMemory) void {
    if (ctx.output_mode != .raw and ctx.output_mode != .quiet) return;
    const notice = memory.notice orelse return;
    var lines = std.mem.splitScalar(u8, notice, '\n');
    while (lines.next()) |line| {
        // A line that cannot be written leaves nothing else to report, so the rest is dropped.
        const safe_line = ctx.alloc.print("{f}", .{text_utils.terminalSafe(line)}) catch return;
        defer mem_utils.free(ctx.alloc, safe_line);
        ctx.writeStderr(safe_line) catch return;
        ctx.writeStderr("\n") catch return;
    }
}

fn takePromptRunResult(ctx: *AskContext, alloc: Allocator) !PromptRunResult {
    writeShellSnapshotNotice(ctx);
    const assistant_output = try alloc.dupe(u8, ctx.assistant_output.items);
    errdefer mem_utils.free(alloc, assistant_output);
    const final_output: []u8 = if (ctx.final_output.items.len > 0)
        try alloc.dupe(u8, ctx.final_output.items)
    else
        @constCast(&.{});
    errdefer if (final_output.len > 0) mem_utils.free(alloc, final_output);
    const final_source: []u8 = if (ctx.final_source.items.len > 0)
        try alloc.dupe(u8, ctx.final_source.items)
    else
        @constCast(&.{});
    errdefer if (final_source.len > 0) mem_utils.free(alloc, final_source);
    const model = try alloc.dupe(u8, ctx.model);
    errdefer mem_utils.free(alloc, model);
    const resolved_provider: []u8 = if (ctx.resolved_provider) |provider|
        try alloc.dupe(u8, provider)
    else
        @constCast(&.{});
    errdefer if (resolved_provider.len > 0) mem_utils.free(alloc, resolved_provider);
    const served_name: []u8 = if (ctx.served_model) |kept|
        try alloc.dupe(u8, kept)
    else
        @constCast(&.{});
    errdefer if (served_name.len > 0) mem_utils.free(alloc, served_name);
    const session_id = if (ctx.v2) |v2|
        // A session exists once its log is on disk (D90).
        try alloc.dupe(u8, if (v2.saved()) v2.id() else "")
    else
        try alloc.dupe(u8, "");
    errdefer if (session_id.len > 0) mem_utils.free(alloc, session_id);
    const subagents = try takeSubagentUsage(ctx, alloc);
    errdefer subagent_usage.freeEntries(alloc, subagents);

    const notices = try dupeJsonNotices(alloc, ctx.notice_log.items.items);
    errdefer {
        freeJsonNoticeTexts(alloc, notices);
        if (notices.len > 0) mem_utils.free(alloc, notices);
    }

    const tool_calls = try takeToolCallRecords(ctx, alloc);

    return .{
        .exit_code = if (ctx.failed) 1 else 0,
        .assistant_output = assistant_output,
        .has_model_output = ctx.has_model_output,
        .final_output = final_output,
        .final_source = final_source,
        .notices = notices,
        .notices_dropped = ctx.notice_log.dropped,
        .interrupted = ctx.processInterruptRequested(),
        .output_write_failed = ctx.output_write_failed,
        .output_reader_gone = ctx.output_reader_gone,
        .output_terminal_hung_up = ctx.output_terminal_hung_up.load(.acquire),
        .mcp_terminal_hung_up = ctx.mcp_terminal_hung_up.load(.acquire),
        .model = model,
        .resolved_provider = resolved_provider,
        .served_model = served_name,
        .session_id = session_id,
        .tool_calls = tool_calls,
        .step_count = ctx.step_count,
        .error_code = ctx.typed_error_code,
        .auth_failure = ctx.auth_failure,
        .recovery = ctx.last_recovery_status,
        .refusal_fallback = ctx.refusal_fallback,
        .usage = ctx.usage_total,
        .subagents = subagents,
    };
}

/// What each subagent that did work in this run has used so far, a copy for
/// the result. On a run that ends early a subagent may still be at work; it
/// shows the replies it has finished. The caller owns the copy and frees it
/// with `subagent_usage.freeEntries`, as `PromptRunResult.deinit` does.
fn takeSubagentUsage(ctx: *AskContext, alloc: Allocator) ![]subagent_usage.Entry {
    const tree = ctx.subagent_host orelse return &.{};
    return tree.usageSnapshot(alloc);
}

fn takeToolCallRecords(ctx: *AskContext, alloc: Allocator) ![]ToolCallRecord {
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_records_mutex.unlock(io_mod.getIo());
    attachFinalResultsLocked(ctx);
    const owned = if (ctx.tool_call_records.items.len > 0)
        try alloc.dupe(ToolCallRecord, ctx.tool_call_records.items)
    else
        @as([]ToolCallRecord, &.{});
    if (owned.len > 0) ctx.tool_call_records.clearRetainingCapacity();
    return owned;
}

/// Gives each record the result of its call: the n-th record of a call id
/// takes the n-th settled result of that id, since both keep the order the
/// calls settled in. A hook's replacement shows when a hook replaced the
/// output, else the record's own masked output; a record the runtime never
/// settled shows none. Results left over, for a call with no record, are freed.
fn attachFinalResultsLocked(ctx: *AskContext) void {
    var used = std.bit_set.Dynamic.initEmpty(ctx.alloc, ctx.final_tool_results.items.len) catch {
        // Out of memory: the records go out without `result`, never with the tool's own output.
        debug_trace.logf("ask", "event=final_results_dropped reason=OutOfMemory results={d}", .{ctx.final_tool_results.items.len});
        clearFinalResultsLocked(ctx);
        return;
    };
    defer used.deinit(ctx.alloc);
    for (ctx.tool_call_records.items) |*record| {
        if (record.result_preview != null) continue;
        const own = record.own_result_preview;
        record.own_result_preview = null;
        var own_shown = false;
        for (ctx.final_tool_results.items, 0..) |*final, index| {
            if (used.isSet(index) or !std.mem.eql(u8, final.call_id, record.call_id)) continue;
            used.set(index);
            if (final.hook_replaced and !record.result_cut_latched) {
                record.result_preview = final.preview;
                final.preview = null;
            } else {
                record.result_preview = own;
                own_shown = true;
            }
            if (final.failed and !std.mem.eql(u8, record.status, "error")) if (ctx.alloc.dupe(u8, "error")) |err_status| {
                mem_utils.free(ctx.alloc, record.status);
                record.status = err_status;
                if (std.mem.eql(u8, record.name, "shell")) record.error_category = .tool_failed;
            } else |_| {}; // Keep prior status on OOM; result preview already holds the replacement.
            break;
        }
        if (!own_shown) if (own) |preview| preview.deinit(ctx.alloc);
    }
    clearFinalResultsLocked(ctx);
}

fn clearFinalResultsLocked(ctx: *AskContext) void {
    for (ctx.final_tool_results.items) |final| final.deinit(ctx.alloc);
    ctx.final_tool_results.clearRetainingCapacity();
}

/// The observer that `agentRuntimeDeps` hands the runtime in `--json` and
/// `--stream-events` modes, so `result` shows only the output the model
/// read after PostToolUse hooks.
fn toolResultObserver(ctx: *AskContext) *observation.Observer {
    ctx.tool_result_observer = .{ .sink = .{ .context = @ptrCast(ctx), .emit_fn = observeToolResult } };
    return &ctx.tool_result_observer;
}

fn observeToolResult(raw_ctx: *anyopaque, _: usize, event: observation.Event) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const result = switch (event) {
        .tool_result => |value| value,
        else => return,
    };
    appendFinalToolResult(ctx, result.call.id, result.output, result.hook_replaced, result.status == .failure) catch |err| {
        // The record then has no `result`, never the tool's own output.
        debug_trace.logf("cli_ask", "tool-call final result dropped name={s} err={t}", .{ result.call.name, err });
    };
}

/// Notes that the runtime settled `call_id`. A hook's replacement is masked
/// here, on its own; the tool's own output was masked whole when its record
/// was made, before the runtime's budget could cut a secret from its key.
fn appendFinalToolResult(ctx: *AskContext, call_id: []const u8, output: []const u8, hook_replaced: bool, failed: bool) Allocator.Error!void {
    const preview = if (hook_replaced) try ask_tool_call_json.previewResult(ctx.alloc, output) else null;
    errdefer if (preview) |value| value.deinit(ctx.alloc);
    const owned_id = try ctx.alloc.dupe(u8, call_id);
    errdefer mem_utils.free(ctx.alloc, owned_id);
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_records_mutex.unlock(io_mod.getIo());
    try ctx.final_tool_results.append(ctx.alloc, .{ .call_id = owned_id, .hook_replaced = hook_replaced, .failed = failed, .preview = preview });
}

fn agentRuntimeDeps(ctx: *AskContext) agent_runtime.AgentRuntimeDeps {
    return .{
        .ctx = @ptrCast(ctx),
        .agent_stream_provider = ctx.agentStreamProvider(),
        .observer = if (ctx.output_mode.capturesJson()) toolResultObserver(ctx) else null,
        .render_assistant_text = ctx.output_mode.isTerminal(),
        .tool_registry = ctx.toolRegistry(),
        .context_registry = ctx.deps.context_registry,
        .context_enabled = ctx.context_enabled,
        .image_folder_rules = true,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeSteeringBoundary,
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .instruction_read_allowed = instructionReadAllowed,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .resolve_command_placement = resolveCommandPlacement,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .mcp_permission_for_call = mcpPermissionForCall,
        .execute_tool_call = executeToolCallAuthorized,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .append_turn_piece = if (ctx.v2 != null) SessionCallbacks.turnProgress else null,
        .save_recovery_record = if (ctx.v2 != null) SessionCallbacks.requestRecord else null,
        .sync_session_log = if (ctx.v2 != null) SessionCallbacks.syncWritten else null,
        .turn_cancel = if (ctx.v2 != null) ctx.turnCancel() else null,
        .session_log_turns = ctx.v2 != null,
        .save_route_recovery_status = if (ctx.v2 != null) SessionCallbacks.routeRecoveryStatus else null,
        .record_usage = if (ctx.v2 != null) SessionCallbacks.replyUsage else null,
        .save_prompt_images = if (ctx.v2 != null) SessionCallbacks.promptImages else null,
        .start_workspace_capture = if (ctx.workspaceCaptureContext() != null) startWorkspaceCapture else null,
        .reach_workspace = if (ctx.workspaceCaptureContext() != null) reachWorkspace else null,
        .propagate_grant = propagateGrant,
        .push_event = pushEvent,
        .push_text = pushText,
        .push_tool_lifecycle = pushToolLifecycle,
        .push_system_notice = pushSystemNotice,
        .push_turn_failure_notice = pushTurnFailureNotice,
        .turn_failure_told = &ctx.turn_failure_told,
        .push_hook_notice = pushHookNotice,
        .push_context_notice = pushContextNotice,
        .push_session_notice = pushSessionNotice,
        .push_route_recovery_status = pushRouteRecoveryStatus,
        .begin_route_recovery_request = beginRouteRecoveryRequest,
        .push_command_output_complete = pushCommandOutputComplete,
        .push_http_error = pushHttpError,
        .refresh_gateway_credential = refreshGatewayCredential,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .model_catalog_failure = modelCatalogFailure,
        .format_tool_execution_error = formatToolExecutionError,
        .record_tool_call_rejected = recordToolCallRejected,
        .record_tool_call_failed = recordToolCallFailed,
    };
}

fn modelCatalogFailure(raw_ctx: *anyopaque) ?model_catalog.FailureCategory {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.capability_resolver.downFailure();
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.release_agent_terminal_lease(ctx.toolContext(), session_id);
}

fn refreshGatewayCredential(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    source: credentials.Source,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?agent_runtime.RefreshedGatewayCredential {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var transport: oauth_transport.Cancellable = .{
        .inner = ctx.cfg.gateway_provider.oauth_transport,
        .cancel_flag = ctx.cancelFlag(),
        .cancel_until_sent = true,
    };
    var refreshed = (try auth_runtime.refreshRequestPathCredential(
        transport.provider(),
        ctx.alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    defer refreshed.deinit(ctx.alloc);
    // A team change is refused above, so the request keeps its team.
    const token = adoptRefreshedAskCredential(ctx, alloc, &refreshed) catch |err| {
        if (err == error.CredentialAuthorityChanged) auth_runtime.invalidateRequestPathCredentialVerification(source);
        return err;
    };
    return .{ .token = token };
}

fn adoptRefreshedAskCredential(
    ctx: *AskContext,
    worker_alloc: Allocator,
    refreshed: *credentials.Credential,
) ![]u8 {
    ctx.credential_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.credential_mutex.unlock(io_mod.getIo());
    if (ctx.credential_source != refreshed.source) return error.CredentialAuthorityChanged;
    if (!optionalCredentialFieldEqual(ctx.account_id, refreshed.accountId()) or
        !optionalCredentialFieldEqual(ctx.gateway_team, refreshed.gatewayTeam()))
    {
        return error.CredentialAuthorityChanged;
    }

    const worker_token = try worker_alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(worker_alloc, worker_token);
    if (ctx.refreshed_credential) |*current| current.deinit(ctx.alloc);
    ctx.refreshed_credential = refreshed.*;
    refreshed.token = &.{};
    refreshed.account_id = null;
    refreshed.team_id = null;
    refreshed.team_slug = null;

    const current = &ctx.refreshed_credential.?;
    ctx.api_key = current.token;
    ctx.credential_source = current.source;
    ctx.account_id = current.accountId();
    ctx.gateway_team = current.gatewayTeam();
    ctx.model_catalog_access = credentials.catalogAccessForCredentialAndAccount(
        current.source,
        current.token,
        current.gatewayTeam(),
        current.accountId(),
    );
    return worker_token;
}

fn optionalCredentialFieldEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn dupeModelCatalogAccess(ctx: *AskContext, alloc: Allocator) Allocator.Error!credentials.CatalogAccess {
    ctx.credential_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.credential_mutex.unlock(io_mod.getIo());
    return gateway_provider.dupeCatalogAccess(alloc, ctx.model_catalog_access);
}

fn configureSavedCatalogCopy(ctx: *AskContext, home: []const u8, save_session: bool) bool {
    if (save_session) ctx.capability_resolver.keepCopiesUnder(home);
    const catalog = ctx.cfg.provider_set.select(ctx.provider).model_catalog orelse return false;
    return ctx.capability_resolver.adoptSavedCatalog(ctx.alloc, home, catalog, ctx.cfg.gateway_models_path, ctx.model_catalog_access);
}

fn startCatalogLoad(ctx: *AskContext) void {
    if (comptime std_builtin.is_test) return;
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    const catalog = bundle.model_catalog orelse return;
    // Skip the speculative start on OOM; a later synchronous resolve retries if needed.
    const access = dupeModelCatalogAccess(ctx, ctx.alloc) catch return;
    defer gateway_provider.freeCatalogAccess(ctx.alloc, access);
    ctx.capability_resolver.startLoad(ctx.alloc, catalog, .{
        .access = access,
        .endpoint = ctx.cfg.gateway_models_path,
        .cancel_flag = ctx.cancelFlag(),
    });
}

fn resolveModelCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    const catalog = bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model);
    // `ResolveError` is `{Cancelled}`; on OOM fall back to static capabilities.
    const access = dupeModelCatalogAccess(ctx, ctx.alloc) catch return bundle.fallbackModelCapabilities(model);
    defer gateway_provider.freeCatalogAccess(ctx.alloc, access);
    return ctx.capability_resolver.resolveWithin(
        ctx.alloc,
        catalog,
        .{
            .access = access,
            .endpoint = ctx.cfg.gateway_models_path,
            .cancel_flag = ctx.cancelFlag(),
        },
        model,
        bundle.fallbackModelCapabilities(model),
        gateway_provider.catalog_connect_wait_ms,
    );
}

/// Writes one line for the person on stderr, such as a refused effort or a
/// choice the session does not keep. Under the terminal presentation it
/// starts on its own row with autowrap on, so it is neither joined to the
/// banner nor cut at the screen's edge.
fn writeStderrLine(ctx: *AskContext, prefix: []const u8, text: []const u8) !void {
    // Never inside a prompt's rows (`cli_prompt_mutex`).
    ctx.cli_prompt_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.cli_prompt_mutex.unlock(io_mod.getIo());
    if (ctx.terminalHungUp()) return error.TerminalHungUp;
    const presenter = ctx.presenter;
    if (presenter) |live| try live.beginOutsidePrompt();
    defer if (presenter) |live| live.endOutsidePrompt();
    try ctx.writeStderr(prefix);
    try ctx.writeStderr(text);
    try ctx.writeStderr("\n");
}

fn flaggedModel(values: session_codec.RunValues) ?[]const u8 {
    const model = values.model orelse return null;
    return if (model.source == .flag) model.value else null;
}

/// Whether the run's provider's catalog accepts `model`; null
/// when the provider has no catalog of its own or it could not be read
/// (`session_codec.RunValues.model_served`).
fn catalogListsModel(ctx: *AskContext, alloc: Allocator, model: []const u8) ?bool {
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    if (!bundle.capabilities.authoritative_model_catalog) return null;
    if (availableModelCapabilities(ctx, model).catalog_listed) return true;
    // A cancelled or failed load leaves the pair that ran to stand.
    _ = resolveModelCapabilities(ctx, alloc, model) catch return null;
    const entries = ctx.capability_resolver.catalogEntries() orelse return null;
    return model_catalog.findEntry(entries, model) != null;
}

/// Saves what a run's flags chose into its session's preferences, so a later
/// run with no flag goes on with it (`session_codec.RunChoices`).
fn saveRunChoices(alloc: Allocator, v2: *session_adapter.Session, choices: session_codec.RunChoices) !void {
    var current = try v2.currentPreferences(alloc);
    defer current.deinit(alloc);
    try v2.setPreferences(current.withRunChoices(choices));
}

/// Saves the Token Pass start model as the new session's model: a resume
/// runs the saved model and never the start model, so it goes on with the
/// model the session ran, as `fx acp` saves it (`session_pair.savedModel`).
fn saveStartModel(alloc: Allocator, v2: *session_adapter.Session, model: []const u8) !void {
    try saveRunChoices(alloc, v2, .{ .pair = .{ .provider = .gateway, .model = model } });
}

/// Why `--effort` names a level the run's model does not list, or null, by
/// the decision every host makes (`model_capabilities.effortVerdict`). fx ask
/// refuses such a run here, before its turn starts, so the refusal exits 2
/// before any request and before the session records the prompt. Caller
/// owns the text.
fn chosenEffortRejection(ctx: *AskContext, alloc: Allocator, effort: types.ReasoningEffort) !?[]u8 {
    if (!model_capabilities.effortNeedsCatalog(effort)) return null;
    const cached = availableModelCapabilities(ctx, ctx.model);
    if (cached.catalog_listed and model_capabilities.reasoningEffortSupported(cached, effort)) return null;
    // A cancelled resolve ends the run before its first request anyway.
    const capabilities = resolveModelCapabilities(ctx, alloc, ctx.model) catch return null;
    // Only a catalog that answered names the model's levels; a provider with
    // no catalog leaves the resolver idle, and the effort stands.
    const catalog_read = ctx.capability_resolver.answered();
    return switch (try model_capabilities.effortVerdict(alloc, capabilities, catalog_read, effort, ctx.model)) {
        .listed, .catalog_unread => null,
        .unlisted => |reason| reason,
    };
}

fn availableModelCapabilities(raw_ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.capability_resolver.lockAdoption();
    defer ctx.capability_resolver.unlockAdoption();
    return ctx.capability_resolver.available(
        model,
        ctx.cfg.provider_set.select(ctx.provider).fallbackModelCapabilities(model),
    );
}

/// Subagent model overrides resolve against the same catalog the capability
/// path uses. The resolve loads the catalog on first use; only cancellation
/// or an unavailable catalog falls back to raw passthrough.
fn resolveModelOverride(raw_ctx: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx.?));
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    if (!bundle.capabilities.authoritative_model_catalog) return .no_catalog;
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    const access = try dupeModelCatalogAccess(ctx, ctx.alloc);
    defer gateway_provider.freeCatalogAccess(ctx.alloc, access);
    _ = ctx.capability_resolver.resolveWithin(
        ctx.alloc,
        catalog_provider,
        .{
            .access = access,
            .endpoint = ctx.cfg.gateway_models_path,
            .cancel_flag = ctx.cancelFlag(),
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
        gateway_provider.catalog_connect_wait_ms,
    ) catch return .no_catalog;
    var ids = blk: {
        ctx.capability_resolver.lockAdoption();
        defer ctx.capability_resolver.unlockAdoption();
        const entries = ctx.capability_resolver.catalogEntries() orelse return .no_catalog;
        break :blk try model_catalog.projectModelIds(alloc, entries);
    };
    defer {
        for (ids.items) |id| mem_utils.free(alloc, id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn finalizeTurn(raw_ctx: *anyopaque, finished: types.TurnFinished) !void {
    std.debug.assert(finished.turn_id != 0);
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (finished.outcome == .failed or finished.outcome == .paused) {
        ctx.failed = true;
    }
    if (finished.outcome == .failed and finished.failure != null and std.mem.eql(u8, finished.failure.?.view(), "malformed_tool_call")) ctx.typed_error_code = types.malformed_function_call_reason;
    if (finished.outcome == .completed or finished.refusal_fallback.active) ctx.refusal_fallback = finished.refusal_fallback;
    if (finished.outcome == .completed) discard_restarted_json_preview(ctx);
}

/// Takes the subagent mail that joined the running turn at a model or final
/// boundary. An ask has no one to steer it, so a cancel always ends the
/// turn, as it does with no hook.
fn takeSteeringBoundary(
    raw_ctx: *anyopaque,
    arena: Allocator,
    turn_id: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (kind == .cancelled or ctx.terminalHungUp()) return .interrupt;
    return ctx.worker.takeSteeringBoundaryInto(std.heap.c_allocator, arena, turn_id, kind);
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.deps.context_registry.appendDefaultTransient(.{
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.workspace_access.scope(ctx.workspace_root),
        .interactive = false,
        .permission_mode = ctx.permission_mode,
        .model = model,
        .subagents = if (ctx.subagent_host) |team_host| try team_host.teamNote(arena, ctx.active_turn_id) else null,
    }, arena, messages);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.deps.context_registry.appendDefaultStatic(.{
        .project_context = ctx.modelVisibleProjectContext(),
    }, arena, messages);
    // The toolbox menu lists the MCP servers (toolboxMcpServerNames), so
    // there is no MCP block here.
}

/// The configured MCP servers by name, for the toolbox menu. The names are
/// allocated in `arena`.
fn toolboxMcpServerNames(arena: Allocator, ctx: *AskContext) ![]const []const u8 {
    const live_host = ctx.mcp_host orelse return &.{};
    return live_host.catalog.serverNames(arena);
}

/// Where the run's first toolbox menu reads its servers' tool names, under a
/// copy of the rules in `arena`, which outlives the turn.
fn toolboxMcpTools(arena: Allocator, ctx: *AskContext) !?toolbox.MenuTools {
    const live_host = ctx.mcp_host orelse return null;
    return .{
        .reader = live_host.catalog.toolNamesReader(),
        .rules = try types.dupePermissionRuleSet(arena, permissions.mcpRules(ctx.permission_mode, ctx.permission_rules)),
    };
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.snapshotMcpDefinition(ctx.toolContext(), arena, name, known);
}

fn resolveUnselectedMcpTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.resolveUnselectedMcpTool(ctx.toolContext(), arena, name);
}

fn validateToolCallTexts(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try ctx.cfg.mode_registry.toolPolicyDeniedJson(arena, ctx.deps.tool_set, ctx.mode_id, call.name)) |reason| {
        return .{ .result = .{ .failure = reason } };
    }
    return tool_runtime.validateToolCallTexts(ctx.toolContext(), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.checkToolAvailability(ctx.toolContext(), arena, call);
}

fn cliAdmissionContext(
    ctx: *AskContext,
    advertised_dynamic_tool_names: []const []const u8,
    review_turn: ?permission_auto_classifier.ReviewTurnContext,
) tool_runtime.Context {
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    tool_ctx.permission_review_turn = review_turn;
    const hung_up_prompt = cliPermissionPromptHungUp(ctx.output_mode, ctx.prompt_permissions, std.Io.File.stdin().handle);
    if (cliContextPermissionPromptAllowed(ctx) or hung_up_prompt) {
        tool_ctx.permission_prompter = .{
            .context = @ptrCast(ctx),
            .request_fn = requestCliPermission,
        };
    }
    return tool_ctx;
}

fn requestPreparedFileMutationPermissionOutcomeForRuntime(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, review_turn);
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        try tool_admission.requestPreparedFileMutationPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live_authority),
            arena,
            call,
            prepared,
            permission_mode,
            local_grants,
        ),
    );
}

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, review_turn);
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        if (revalidation) |request| switch (request) {
            .action => |action| try tool_admission.revalidateLiveActionPermissionOutcome(
                tool_ctx.admissionInputWithLiveAuthority(live_authority),
                arena,
                call,
                permission_mode,
                local_grants,
                action.authority,
                action.human_approval,
            ),
        } else try tool_admission.requestPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live_authority),
            arena,
            call,
            permission_mode,
            local_grants,
        ),
    );
}

fn instructionReadAllowed(raw_ctx: *anyopaque, arena: Allocator, path: []const u8, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority) !bool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = cliAdmissionContext(ctx, &.{}, null);
    return tool_admission.instructionReadAllowed(tool_ctx.admissionInputWithLiveAuthority(live_authority), arena, path, permission_mode, local_grants);
}

inline fn failPermissionOutcome(err: anytype) @TypeOf(err)!command_admission.PermissionOutcome {
    return @errorCast(failPermissionOutcomeDynamic(err));
}

noinline fn failPermissionOutcomeDynamic(err: anyerror) anyerror!command_admission.PermissionOutcome {
    return err;
}

test "permission outcome failure writer preserves exact error type and identity" {
    const failure = failPermissionOutcome(error.NonInteractivePermissionRequired);
    try std.testing.expect(
        @TypeOf(failure) == error{NonInteractivePermissionRequired}!command_admission.PermissionOutcome,
    );
    try std.testing.expectError(error.NonInteractivePermissionRequired, failure);
}

fn finishCliPermissionOutcome(
    ctx: *AskContext,
    tool_ctx: tool_runtime.Context,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    outcome: command_admission.PermissionOutcome,
) !command_admission.PermissionOutcome {
    if (outcome.decision != .permission_required) return outcome;
    if (outcome.warning) |warning| try pushSystemNotice(@ptrCast(ctx), warning);
    const label = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = tool_ctx.tool_registry,
        .call = try tool_runtime.withMcpToolName(tool_ctx, arena, call),
        .workspace_root = tool_ctx.workspace_root,
    });
    switch (outcome.requirement orelse .approval_required) {
        .configured_rule => try writeBlockedActionGuidance(
            ctx,
            "fx ask: a permission rule asks before this action, and fx ask can't ask you",
            label,
            "fx ask: to allow it, approve it in an interactive fx session, or add a narrow permission rule that allows it\n",
        ),
        .approval_required => try writeBlockedActionGuidance(
            ctx,
            "fx ask: this action needs your approval, and fx ask can't ask you",
            label,
            if (permission_mode == .auto)
                "fx ask: the safety review needs a person to approve this action; approve it in an interactive fx session, or add a narrow permission rule that allows it\n"
            else
                "fx ask: rerun with --auto to let the safety review check this exact action, or approve it in an interactive fx session\n",
        ),
    }
    try recordToolCallRejected(
        @ptrCast(ctx),
        arena,
        call,
        "Permission required",
        null,
        null,
        .{},
    );
    return failPermissionOutcome(error.NonInteractivePermissionRequired);
}

const TestReviewTurn = struct {
    tool_calls: [1]ToolCall,
    root_messages: [1][]const u8,

    fn init(root_text: []const u8, call: ToolCall) TestReviewTurn {
        return .{
            .tool_calls = .{call},
            .root_messages = .{root_text},
        };
    }

    fn context(self: *const TestReviewTurn) permission_auto_classifier.ReviewTurnContext {
        return .{
            .model = "openai/gpt-5",
            .pending_assistant = .{ .role = .assistant, .tool_calls = &self.tool_calls },
            .target_call_id = self.tool_calls[0].id,
            .origin = .root,
            .trusted_root_context = self.root_messages[0],
        };
    }
};

fn writeBlockedActionGuidance(
    ctx: *AskContext,
    headline: []const u8,
    label: []const u8,
    hint: []const u8,
) !void {
    // In terminal mode the guidance goes to the presentation, so it starts on its own row.
    // Writing it at the presentation's cursor would run it into the tool header above.
    if (ctx.presenter) |presenter| {
        const body = try ctx.alloc.print("{s}\nfx ask: blocked action: {s}\n{s}", .{ headline, label, std.mem.trimEnd(u8, hint, "\n") });
        defer mem_utils.free(ctx.alloc, body);
        return presenter.pushNotice(.{ .topic = "permission", .tone = .warning, .body = body });
    }
    try ctx.writeLine(headline);
    try ctx.writeStderr("fx ask: blocked action: ");
    if (ctx.output_mode.capturesJson()) {
        // The label names the call's command, which is free text.
        const shown = try ask_tool_call_json.maskFreeText(ctx.alloc, label);
        defer mem_utils.free(ctx.alloc, shown);
        try ctx.writeStderr(shown);
    } else {
        try ctx.writeStderr(label);
    }
    try ctx.writeStderr("\n");
    try ctx.writeStderr(hint);
}

fn requestCliPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    _: ToolCall,
    review: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return cliPermissionResponse(alloc, try promptCliPermissionApproval(ctx, request, review, null));
}

fn cliPermissionResponse(alloc: Allocator, result: PermissionApprovalPromptResult) anyerror!permission_request.OwnedPermissionResponse {
    return switch (result) {
        .approve => permission_request.OwnedPermissionResponse.init(alloc, .once, null),
        .deny => permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
        .unavailable => error.PermissionPromptUnavailable,
    };
}

/// The prompter of a command's `fx mcp call` request: the terminal's prompt,
/// which ends at the request's cancel. The run's end sets that cancel
/// (`mcp_call_bridge.agentEnded`) and waits for the request, so a prompt the
/// person never answers does not hold `fx ask`'s exit.
const BridgeAsker = struct {
    ctx: *AskContext,
    cancel: ?*const std.atomic.Value(bool),

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        request_value: permission_request.PermissionRequest,
        _: ToolCall,
        review: ?*const diff_mod.FileReview,
        _: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *BridgeAsker = @ptrCast(@alignCast(raw));
        return cliPermissionResponse(alloc, try promptCliPermissionApproval(self.ctx, request_value, review, self.cancel));
    }
};

fn promptCliPermissionApproval(
    ctx: *AskContext,
    request: permission_request.PermissionRequest,
    review: ?*const diff_mod.FileReview,
    cancel: ?*const std.atomic.Value(bool),
) !PermissionApprovalPromptResult {
    if (ctx.terminalHungUp()) return error.TerminalHungUp;
    if (cliPermissionPromptHungUp(ctx.output_mode, ctx.prompt_permissions, std.Io.File.stdin().handle)) {
        ctx.noteTerminalHangUp(.mcp);
        return error.TerminalHungUp;
    }
    if (!cliContextPermissionPromptAllowed(ctx)) return .unavailable;
    const ends: ?PromptCancel = if (cancel) |flag| .{ .request = flag, .run = ctx.cancelFlag() } else null;
    ctx.cli_prompt_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.cli_prompt_mutex.unlock(io_mod.getIo());
    if (ctx.terminalHungUp()) return error.TerminalHungUp;
    // A request whose cancel, or the run's, came while it waited for an
    // earlier prompt shows nothing.
    if (ends) |stop| if (stop.isSet()) return error.Cancelled;
    // The approval prompt writes rows only when it can read an answer, which needs a
    // terminal on stdin. Only then does the presentation restart around it.
    const outside = ctx.presenter != null and (std.Io.File.stdin().isTty(io_mod.getIo()) catch false);
    // A command's request asks on another thread than the run's, and the run
    // goes on meanwhile, so its end can end the prompt.
    const for_request = cancel != null;
    if (outside) {
        if (for_request) try ctx.presenter.?.beginRequestPrompt() else try ctx.presenter.?.beginOutsidePrompt();
    }
    defer if (outside) {
        if (for_request) ctx.presenter.?.endRequestPrompt() else ctx.presenter.?.endOutsidePrompt();
    };
    // The prompt writes through writeStderr, so it starts a line of its own
    // after an answer line left open on stdout, as every stderr line does.
    ctx.gateStderr("", true) catch {};
    defer ctx.gateStderr("", false) catch {};
    return ctx.deps.permission_approval_prompt(
        ctx.deps.permission_approval_prompt_ctx,
        ctx.alloc,
        ctx,
        writeAskStderr,
        request,
        review,
        ctx,
        notifyAskPermissionAttention,
        ends,
    ) catch |err| {
        if (err == error.TerminalHungUp) ctx.noteTerminalHangUp(.mcp);
        return err;
    };
}

threadlocal var prompt_stderr_ctx: ?*const AskContext = null;

fn writeAskStderr(raw_ctx: ?*anyopaque, text: []const u8) anyerror!void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx.?));
    try ctx.writeStderr(text);
}

fn notifyAskPermissionAttention(raw: ?*anyopaque) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    ctx.dispatchAttentionRequired(.permission);
}

fn cliPermissionPromptAllowed(
    output_mode: OutputMode,
    prompt_permissions: bool,
    stdin_is_tty: bool,
) bool {
    return switch (output_mode) {
        .raw, .terminal, .terminal_no_color => true,
        .json, .stream_events, .quiet => prompt_permissions and stdin_is_tty,
    };
}

/// Whether a permission prompt that would be allowed on a terminal stdin finds
/// stdin hung up. Such a prompt ends the run quietly instead of refusing the
/// action as noninteractive (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
fn cliPermissionPromptHungUp(output_mode: OutputMode, prompt_permissions: bool, stdin_fd: std.posix.fd_t) bool {
    return cliPermissionPromptAllowed(output_mode, prompt_permissions, true) and terminal_hangup.terminalHungUp(stdin_fd);
}

fn cliContextPermissionPromptAllowed(ctx: *const AskContext) bool {
    return cliPermissionPromptAllowed(
        ctx.output_mode,
        ctx.prompt_permissions,
        ctx.deps.stdin_is_tty(ctx.deps.stdin_ctx),
    );
}

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = try withMcpToolName(ctx, arena, call),
        .workspace_root = ctx.workspace_root,
        .display_target = display_target,
        .command_placement = call.command_placement,
    });
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        ctx.toolRegistry(),
        ctx.workspace_root,
        &ctx.terminal_client,
        &ctx.managed_executions,
        call,
    );
}

fn resolveCommandPlacement(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_admission.runCommandPlacement(ctx.toolContext().admissionInput(), arena, call);
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .completed)) |line| return line;
    const named = try withMcpToolName(ctx, arena, call);
    if (try tool_presentation.formatMcpCallPlainAction(arena, ctx.toolRegistry(), named, .completed)) |line| return line;
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = named,
        .workspace_root = ctx.workspace_root,
        .display_target = display_target,
        .command_placement = call.command_placement,
    });
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .{ .stopped = label })) |line| return line;
    const named = try withMcpToolName(ctx, arena, call);
    if (try tool_presentation.formatMcpCallPlainAction(arena, ctx.toolRegistry(), named, .{ .ended = label })) |line| return line;
    const action = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = named,
        .workspace_root = ctx.workspace_root,
        .display_target = display_target,
        .command_placement = call.command_placement,
    });
    return arena.print("{s}: {s}", .{ label, action });
}

/// `call`, with the names of the MCP tool it runs or opens from this run's
/// catalog, so its lines name it in words. Lives in `arena`.
fn withMcpToolName(ctx: *AskContext, arena: Allocator, call: ToolCall) Allocator.Error!ToolCall {
    return tool_mcp_runtime.withToolName(mcpRuntime(ctx), arena, call);
}

fn mcpRuntime(ctx: *AskContext) tool_mcp_runtime.RuntimeCapabilities {
    return if (ctx.mcp_host) |h| h.catalog.runtimeCapabilities() else .{};
}

/// `event`, with the names of the MCP tool a starting call runs or opens
/// from this run's catalog, as the TUI's worker names it, so the rows the
/// terminal draws name the tool in words. Any other event as it is. The
/// names live in `arena`.
fn withMcpEventName(ctx: *AskContext, arena: Allocator, event: types.ToolLifecycleEvent) Allocator.Error!types.ToolLifecycleEvent {
    var named = event;
    switch (named) {
        .provisional => |*started| if (started.mcp_tool == null) if (started.tool_name) |name| {
            started.mcp_tool = try tool_mcp_runtime.callToolName(mcpRuntime(ctx), arena, .{ .id = started.id.call_id, .name = name, .arguments_json = started.arguments_json orelse "{}" });
        },
        .authoritative_started => |*started| if (started.mcp_tool == null) {
            started.mcp_tool = try tool_mcp_runtime.callToolName(mcpRuntime(ctx), arena, .{ .id = started.id.call_id, .name = started.tool_name, .arguments_json = started.arguments_json orelse "{}" });
        },
        else => {},
    }
    return named;
}

fn mcpPermissionForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) !?types.McpPermission {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(ctx.toolContext(), advertised_dynamic_tool_names);
    return tool_admission.mcpPermissionForCall(tool_ctx.admissionInput(), arena, call);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call);
}

/// The first lookup can start the server. Its identity is known only after it returns.
fn rememberMcpTool(ctx: *AskContext, call: ToolCall) !void {
    const session = ctx.v2 orelse return;
    const h = ctx.mcp_host orelse return;
    if (!toolbox.isCall(call.name) and !types.isMcpToolName(call.name)) return;
    var scratch = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&scratch);
    const alias = try toolbox.mcpToolTarget(scratch.allocator(), call.name, call.arguments_json) orelse return;
    const identity = try h.catalog.toolIdentity(scratch.allocator(), alias) orelse return;
    try ctx.tool_identities.remember(ctx.alloc, session, alias, identity);
}

fn executeToolCallAuthorized(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (request.await_call != null) {
        const result = tool_runtime.executeToolCallAuthorized(ctx.toolContextWithSearch(false), request) catch |err| {
            captureToolExecutionError(ctx, request, err);
            return err;
        };
        if (result.pending_call == null) captureToolExecutionResult(ctx, request, result);
        return result;
    }
    try markQuestionBreak(ctx, request.call_allocator, request.call);
    if (ctx.output_mode.capturesJson()) {
        _ = noteToolCallStarted(ctx, request.call.id) catch |err| {
            // The record still shows the call, with its start at its end.
            debug_trace.logf("cli_ask", "tool-call start time dropped name={s} err={t}", .{ request.call.name, err });
        };
    }
    var tool_ctx = ctx.toolContext();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    tool_ctx.session_grants = request.session_grants;
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.agent_settings = request.agent_settings;
    const result = tool_runtime.executeToolCallAuthorized(
        tool_ctx,
        request,
    ) catch |err| {
        captureToolExecutionError(ctx, request, err);
        return err;
    };
    if (result.pending_call != null) return result;
    rememberMcpTool(ctx, request.call) catch |err| {
        debug_trace.logf("cli_ask", "MCP tool identity not recorded for replay err={t}", .{err});
    };
    captureToolExecutionResult(ctx, request, result);
    return result;
}

/// Breaks the raw and JSON text after a question, direct or through toolbox,
/// as a tool start does in `pushToolLifecycle`: a question starts no visible
/// tool (`startToolVisibleLifecycle`), and `fx ask` never shows one, so the
/// reply after it is a new paragraph. A question never runs in a parallel
/// batch, so only this thread writes the break; other calls touch no state.
fn markQuestionBreak(ctx: *AskContext, call_allocator: Allocator, call: ToolCall) !void {
    var scratch_state = std.heap.ArenaAllocator.init(call_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const carried = try toolbox.carriedCall(scratch_state.allocator(), call.name, call.arguments_json);
    const ran_name = if (carried) |carried_call| carried_call.name else call.name;
    if (!std.mem.eql(u8, ran_name, types.user_question_tool_name)) return;
    if (ctx.raw_has_output) ctx.raw_boundary_pending = true;
}

fn captureToolExecutionError(
    ctx: *AskContext,
    request: agent_runtime.ToolExecutionRequest,
    err: anyerror,
) void {
    if (ctx.output_mode.capturesJson()) {
        appendToolCallRecordBestEffort(
            ctx,
            request.call,
            "error",
            null,
            .runtime_failed,
            @errorName(err),
        );
    }
}

fn captureToolExecutionResult(
    ctx: *AskContext,
    request: agent_runtime.ToolExecutionRequest,
    result: ToolExecutionResult,
) void {
    if (ctx.output_mode.capturesJson()) {
        appendToolCallRecordBestEffort(
            ctx,
            request.call,
            if (result.status == .failure) "error" else "success",
            result,
            if (result.status == .failure)
                if (result.command_result_json != null) .command_failed else .tool_failed
            else
                null,
            null,
        );
    }
}

fn publishCommittedFileHandoff(
    _: *anyopaque,
    _: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    return .{ .diff = .skipped, .tracker = .skipped };
}

fn recordToolCallRejected(
    raw_ctx: *anyopaque,
    _: Allocator,
    call: ToolCall,
    model_output: []const u8,
    _: ?[]const u8,
    command_result_json: ?[]const u8,
    _: debug_trace.TraceContext,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.output_mode.capturesJson()) return;
    appendToolCallRecordBestEffort(
        ctx,
        call,
        "error",
        .{
            .status = .failure,
            .model_output = model_output,
            .command_result_json = command_result_json,
        },
        .rejected,
        "rejected",
    );
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    _: Allocator,
    call: ToolCall,
    model_output: []const u8,
    _: ?[]const u8,
    command_result_json: ?[]const u8,
    _: debug_trace.TraceContext,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.output_mode.capturesJson()) return;
    appendToolCallRecordBestEffort(
        ctx,
        call,
        "error",
        .{
            .status = .failure,
            .model_output = model_output,
            .command_result_json = command_result_json,
        },
        .tool_failed,
        "tool_failed",
    );
}

fn appendToolCallRecordBestEffort(
    ctx: *AskContext,
    call: ToolCall,
    status: []const u8,
    result: ?ToolExecutionResult,
    error_category: ?workspace_diagnostics.ToolCallOutcome,
    error_code: ?[]const u8,
) void {
    appendToolCallRecord(
        ctx,
        call,
        status,
        result,
        error_category,
        error_code,
    ) catch |err| {
        _ = resolveShellCutLatch(ctx, "", "", null);
        debug_trace.logf(
            "cli_ask",
            "tool-call capture dropped name={s} status={s} err={t}",
            .{ call.name, status, err },
        );
    };
}

fn appendToolCallRecord(
    ctx: *AskContext,
    call: ToolCall,
    status: []const u8,
    result: ?ToolExecutionResult,
    error_category: ?workspace_diagnostics.ToolCallOutcome,
    explicit_error_code: ?[]const u8,
) !void {
    var scratch_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();
    // A toolbox run reports the tool that ran, with that tool's arguments, so
    // a script reading the JSON sees mcp_linear_create_issue, or shell and its
    // command, not toolbox.
    const ran: ToolCall = if (try toolbox.carriedCall(scratch, call.name, call.arguments_json)) |carried| ran: {
        var effective = call;
        effective.name = carried.name;
        effective.arguments_json = carried.arguments_json;
        break :ran effective;
    } else call;
    const is_shell = std.mem.eql(u8, ran.name, "shell");
    const latched = if (is_shell and result != null) resolveShellCutLatch(ctx, call.id, try jsonShellSessionId(scratch, result.?.model_output, false) orelse try jsonShellSessionId(scratch, ran.arguments_json, true) orelse "", result.?.model_output) else false;
    const io = io_mod.getIo();
    ctx.tool_call_records_mutex.lockUncancelable(io);
    defer ctx.tool_call_records_mutex.unlock(io);
    const name = try ctx.alloc.dupe(u8, ran.name);
    errdefer mem_utils.free(ctx.alloc, name);
    const owned_status = try ctx.alloc.dupe(u8, status);
    errdefer mem_utils.free(ctx.alloc, owned_status);
    const action = if (is_shell and error_category != null)
        shell_action_for_call(scratch, ran)
    else
        null;
    const error_code = if (is_shell and error_category != null)
        try ctx.alloc.dupe(
            u8,
            explicit_error_code orelse shell_failure_code(
                scratch,
                error_category.?,
                result,
            ),
        )
    else
        null;
    errdefer if (error_code) |code| mem_utils.free(ctx.alloc, code);
    // The command is free text: it can name a secret, as in
    // `export API_TOKEN=...`, so it is cut as every other free text is.
    const command_result_json = if (result) |execution|
        if (execution.command_result_json) |json|
            try ask_tool_call_json.showCommandResult(ctx.alloc, json)
        else
            null
    else
        null;
    errdefer if (command_result_json) |json| mem_utils.free(ctx.alloc, json);
    const ask_question_text = try questionTextForAskCall(ctx.alloc, ran);
    errdefer if (ask_question_text) |text| mem_utils.free(ctx.alloc, text);
    const call_id = try ctx.alloc.dupe(u8, call.id);
    errdefer mem_utils.free(ctx.alloc, call_id);
    const own_result_preview = if (result) |execution|
        if (latched) ask_tool_call_json.ResultPreview{ .text = try fmt_rt.allocPrint(ctx.alloc, ask_tool_call_json.secret_cut_marker ++ "; {d} more bytes]", .{execution.model_output.len}), .bytes = execution.model_output.len, .truncated = true } else try ask_tool_call_json.previewResult(ctx.alloc, (if (call.executionProvenance() == .fx_local and (call.carried_by == null or toolbox.isCall(call.carried_by.?)) and call.toolbox_lookup == null and call.mcp_permission == null and is_shell) try text_utils.shell_result.toLegacyJson(scratch, execution.model_output) else null) orelse execution.model_output)
    else
        null;
    errdefer if (own_result_preview) |preview| preview.deinit(ctx.alloc);
    const arguments_json = if (call.argument_integrity == .valid)
        try ask_tool_call_json.maskArguments(ctx.alloc, ran.name, ran.arguments_json)
    else
        null;
    errdefer if (arguments_json) |json| mem_utils.free(ctx.alloc, json);
    const times = try toolCallEnded(ctx, call.id);

    try ctx.tool_call_records.append(ctx.alloc, .{
        .name = name,
        .status = owned_status,
        .call_id = call_id,
        .own_result_preview = own_result_preview,
        .result_cut_latched = latched,
        .arguments_json = arguments_json,
        .times = times,
        .action = action,
        .error_category = if (is_shell) error_category else null,
        .error_code = error_code,
        .command_result_json = command_result_json,
        .ask_question_text = ask_question_text,
        .web_search_completion = if (result) |execution| execution.web_search_completion else null,
        .web_fetch_completion = if (result) |execution| execution.web_fetch_completion else null,
    });
}

/// Notes that fx started the call `call_id`, at its visible start or, for a
/// call with none such as a question, when it began to run, and returns when
/// it started. A call that already started keeps its time; an entry that
/// already ended belongs to an earlier call with the same id, so it starts over.
fn noteToolCallStarted(ctx: *AskContext, call_id: []const u8) Allocator.Error!i64 {
    const now_ms = ctx.read_clock_ms();
    ctx.tool_call_clocks_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_clocks_mutex.unlock(io_mod.getIo());
    if (findToolCallClockLocked(ctx, call_id)) |clock| {
        if (clock.ended_ms == null) return clock.started_ms;
        clock.started_ms = now_ms;
        clock.ended_ms = null;
        return now_ms;
    }
    _ = try appendToolCallClockLocked(ctx, call_id, now_ms);
    return now_ms;
}

/// When the call `call_id` started and ended. The first reader after the
/// call ends sets its end, so its record and its `tool_end` event show the
/// same times, in either order. A call that fx never saw start starts when
/// it ends.
fn toolCallEnded(ctx: *AskContext, call_id: []const u8) Allocator.Error!ask_tool_call_json.CallTimes {
    const now_ms = ctx.read_clock_ms();
    ctx.tool_call_clocks_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_clocks_mutex.unlock(io_mod.getIo());
    const clock = findToolCallClockLocked(ctx, call_id) orelse
        try appendToolCallClockLocked(ctx, call_id, now_ms);
    const ended_ms = clock.ended_ms orelse now_ms;
    clock.ended_ms = ended_ms;
    return .{ .started_ms = clock.started_ms, .ended_ms = ended_ms };
}

fn findToolCallClockLocked(ctx: *AskContext, call_id: []const u8) ?*ToolCallClock {
    for (ctx.tool_call_clocks.items) |*clock| {
        if (std.mem.eql(u8, clock.call_id, call_id)) return clock;
    }
    return null;
}

fn appendToolCallClockLocked(ctx: *AskContext, call_id: []const u8, started_ms: i64) Allocator.Error!*ToolCallClock {
    try ctx.tool_call_clocks.ensureUnusedCapacity(ctx.alloc, 1);
    const owned_id = try ctx.alloc.dupe(u8, call_id);
    ctx.tool_call_clocks.appendAssumeCapacity(.{ .call_id = owned_id, .started_ms = started_ms });
    return &ctx.tool_call_clocks.items[ctx.tool_call_clocks.items.len - 1];
}

/// A turn's calls have all ended when it finishes, so their clocks go.
fn clearToolCallClocks(ctx: *AskContext) void {
    ctx.tool_call_clocks_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_clocks_mutex.unlock(io_mod.getIo());
    for (ctx.tool_call_clocks.items) |clock| mem_utils.free(ctx.alloc, clock.call_id);
    ctx.tool_call_clocks.clearRetainingCapacity();
}

fn shell_action_for_call(arena: Allocator, call: ToolCall) ?ShellAction {
    if (!std.mem.eql(u8, call.name, "shell")) return null;
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        call.arguments_json,
        .{},
    ) catch return null;
    const root = switch (parsed) {
        .object => |object| object,
        else => return null,
    };
    const request = (tool_args.unwrapRequest(arena, root) catch return null) orelse return null;
    const action = switch (request.get("action") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    return std.meta.stringToEnum(ShellAction, action);
}

fn shell_failure_code(
    arena: Allocator,
    category: workspace_diagnostics.ToolCallOutcome,
    result: ?ToolExecutionResult,
) []const u8 {
    return switch (category) {
        .succeeded => "tool_failed",
        .rejected => "rejected",
        .runtime_failed => "runtime_failed",
        .command_failed => command_failure_code(arena, result),
        .tool_failed => shell_tool_failure_code(arena, result),
    };
}

fn command_failure_code(
    arena: Allocator,
    result: ?ToolExecutionResult,
) []const u8 {
    const json = (result orelse return "command_failed").command_result_json orelse
        return "command_failed";
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch
        return "command_failed";
    const object = switch (parsed) {
        .object => |value| value,
        else => return "command_failed",
    };
    if (json_bool(object, "termination_indeterminate")) return "termination_indeterminate";
    if (json_bool(object, "output_incomplete")) return "output_incomplete";
    if (json_bool(object, "timed_out")) return "timeout";
    if (json_has_value(object, "signal")) return "signal";
    if (json_nonzero_int(object, "exit_code")) return "nonzero_exit";
    return "command_failed";
}

fn shell_tool_failure_code(
    arena: Allocator,
    result: ?ToolExecutionResult,
) []const u8 {
    const body = (result orelse return "tool_failed").model_output;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return "tool_failed";
    const root = switch (parsed) {
        .object => |value| value,
        else => return "tool_failed",
    };
    const failure = switch (root.get("error") orelse return "tool_failed") {
        .object => |value| value,
        else => return "tool_failed",
    };
    const tool = switch (failure.get("tool") orelse return "tool_failed") {
        .string => |value| value,
        else => return "tool_failed",
    };
    if (!std.mem.eql(u8, tool, "shell")) return "tool_failed";
    const code = switch (failure.get("code") orelse return "tool_failed") {
        .string => |value| value,
        else => return "tool_failed",
    };
    if (!safe_error_code(code)) return "tool_failed";
    return code;
}

fn safe_error_code(code: []const u8) bool {
    if (code.len == 0 or code.len > 64) return false;
    for (code) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn json_bool(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .bool => |value| value,
        else => false,
    };
}

fn json_has_value(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .null => false,
        else => true,
    };
}

fn json_nonzero_int(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .integer => |value| value != 0,
        else => false,
    };
}

fn questionTextForAskCall(alloc: Allocator, call: ToolCall) !?[]u8 {
    if (!std.mem.eql(u8, call.name, "ask_user_question")) return null;
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        call.arguments_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return null;
    var questions_value = parsed.value.object.get("questions") orelse return null;
    // The tool reads the batch from JSON text too, so the record names the
    // same question.
    tool_args.normalizeCompositeArrayValue(parsed.arena.allocator(), &questions_value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (questions_value != .array or questions_value.array.items.len == 0) return null;
    const first = questions_value.array.items[0];
    if (first != .object) return null;
    const question_value = first.object.get("question") orelse return null;
    if (question_value != .string) return null;
    const text = std.mem.trim(u8, question_value.string, " \t\r\n");
    if (text.len == 0) return null;
    // The question is the model's free text, so it is cut as `arguments` is.
    const shown = try ask_tool_call_json.maskFreeText(alloc, text);
    defer mem_utils.free(alloc, shown);
    const max_question_text_bytes: usize = 256;
    return try alloc.dupe(
        u8,
        text_utils.utf8PrefixByBytes(shown, max_question_text_bytes),
    );
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var prepared = try ctx.session.prepareHistoryEntry(ctx.alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(ctx.alloc, prepared);
    // The repository as the turn left it, captured before the write lock.
    if (ctx.workspaceCaptureContext()) |context| _ = ctx.turn_capture.end(context, &ctx.session_write_mutex);
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    if (ctx.v2) |v2| {
        try v2.prepareTurn(&prepared);
        const capture_token = ctx.turn_capture.token();
        const committed = if (capture_token) |token|
            v2.commitTurnWithCaptures(prepared, ctx.session.languageSnapshot(), token)
        else
            v2.commitTurn(prepared, ctx.session.languageSnapshot());
        committed catch |err| {
            // A failed write may still have reached the log: keep its images.
            if (session_adapter.writeMayHaveLanded(err)) ctx.prompt_snapshot_committed = true;
            return err;
        };
        ctx.turn_capture.committed(capture_token);
        ctx.session.commitPreparedHistoryEntry(ctx.alloc, prepared);
        prepared_owned = false;
        ctx.prompt_snapshot_committed = true;
        return;
    }
    // Unsaved (`--no-save`, or no store): the turn stays in memory.
    ctx.session.commitPreparedHistoryEntry(ctx.alloc, prepared);
    prepared_owned = false;
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, ctx.session.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(ctx.session.agent.history.items) });
    errdefer types.freeHistoryTurnSlice(ctx.alloc, prepared);
    if (ctx.v2) |v2| {
        try v2.commitCompaction(summary, active_prefix != null, retained_from);
        if (active_prefix != null) ctx.prompt_snapshot_committed = true;
    }
    ctx.session.commitCompactedHistory(ctx.alloc, prepared);
}

/// The callbacks that save the turn's facts to the session log as the
/// runtime reaches them, as on every host.
const SessionCallbacks = session_callbacks.SessionCallbacks(AskContext, struct {
    pub fn writeMutex(ctx: *AskContext) ?*std.Io.Mutex {
        return &ctx.session_write_mutex;
    }

    pub fn sink(ctx: *AskContext) session_sink.SessionSink {
        return if (ctx.v2) |log| .{ .v2 = log } else .none;
    }

    /// The log now refers to this prompt's images.
    pub fn turnPieceSaved(ctx: *AskContext) void {
        ctx.prompt_snapshot_committed = true;
    }
});

fn startWorkspaceCapture(raw_ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (step == .settle) return ctx.turn_capture.settle();
    const context = ctx.workspaceCaptureContext() orelse return;
    switch (step) {
        .begin => ctx.turn_capture.begin(context, fresh),
        .capture => ctx.turn_capture.start(context, &ctx.session_write_mutex),
        .settle => unreachable,
    }
}

fn reachWorkspace(raw_ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const context = ctx.workspaceCaptureContext() orelse return;
    ctx.turn_capture.reach(context, dir, tool_name, &ctx.session_write_mutex);
}

fn propagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}

fn pushEvent(raw_ctx: *anyopaque, event: WorkerEvent) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    switch (event) {
        .clear_route_recovery_status => {
            ctx.last_recovery_status = null;
            ctx.last_recovery_notice_kind = null;
        },
        .provider_resolved => |slug| {
            if (ctx.resolved_provider) |old| mem_utils.free(ctx.alloc, old);
            ctx.resolved_provider = try ctx.alloc.dupe(u8, slug);
        },
        .model_call => |record| {
            try noteServedModel(ctx, record.served_model);
            if (types.isMalformedToolCallRecord(record.*)) recordNotice(ctx, "model", "warning", types.malformed_function_call_reason);
        },
        .turn_phase_update => |update| {
            if (ctx.presenter) |presenter| {
                presenter.showTurnPhase(update.phase) catch |err| {
                    debug_trace.logf("cli_ask", "ask activity row update failed err={t}", .{err});
                };
            }
        },
        .turn_held_block_update => |held| {
            if (ctx.presenter) |presenter| {
                presenter.showHeldBlock(held.progress) catch |err| {
                    debug_trace.logf("cli_ask", "ask held block activity row update failed err={t}", .{err});
                };
            }
        },
        .finish_prompt => |finished| try updateFinalOutput(ctx, finished),
        else => {},
    }
}

fn traceFinalOutputUpdate(
    ctx: *const AskContext,
    finished: *const types.FinishedPrompt,
    reason: []const u8,
    prev_bytes: usize,
    segment_bytes: usize,
) void {
    const outcome_name = if (finished.terminal_outcome) |outcome| @tagName(outcome) else "null";
    debug_trace.eventf(
        "cli_ask",
        "final_output_update",
        .{ .turn_id = ctx.active_turn_id },
        "outcome={s} reason={s} prev_bytes={d} segment_bytes={d} next_bytes={d} synthetic={s} source_bytes={d}",
        .{
            outcome_name,
            reason,
            prev_bytes,
            segment_bytes,
            ctx.final_output.items.len,
            @tagName(finished.synthetic_empty),
            ctx.final_source.items.len,
        },
    );
}

fn updateFinalOutput(ctx: *AskContext, finished: *const types.FinishedPrompt) !void {
    const prev_bytes = ctx.final_output.items.len;
    if (finished.terminal_outcome != .completed) {
        traceFinalOutputUpdate(ctx, finished, "skipped_non_completed", prev_bytes, 0);
        return;
    }
    const turn = switch (finished.turn) {
        .assistant => |assistant| assistant,
        .compacted_summary, .interrupted => {
            traceFinalOutputUpdate(ctx, finished, "skipped_non_assistant", prev_bytes, 0);
            return;
        },
    };

    const presentation = @import("../agent/runtime/assistant_stream.zig");
    const text = finished.presentation_text orelse turn.assistant;
    if (!try presentation.hasVisibleCompletedPresentation(ctx.alloc, text)) {
        traceFinalOutputUpdate(ctx, finished, "skipped_empty", prev_bytes, 0);
        return;
    }
    const rendered = presentation.textForCompletedPresentation(text, text_utils.sanitizeAssistantText(text));

    const is_synthetic_all = finished.synthetic_empty == .all;
    if (is_synthetic_all and prev_bytes > 0) {
        traceFinalOutputUpdate(ctx, finished, "skipped_synthetic", prev_bytes, rendered.len);
        return;
    }

    const wants_source = finished.synthetic_empty == .none or
        (is_synthetic_all and ctx.final_source.items.len == 0);
    // When `presentation_text` is null, `turn.assistant` is `text`, already checked above.
    const next_source: ?[]const u8 = if (wants_source and
        (finished.presentation_text == null or try presentation.hasVisibleCompletedPresentation(ctx.alloc, turn.assistant)))
        turn.assistant
    else
        null;

    const replacing_synthetic = ctx.final_output_is_synthetic and !is_synthetic_all;
    const reason: []const u8 = if (replacing_synthetic) "replaced_synthetic" else "appended";

    if (replacing_synthetic or ctx.final_output_raw.items.len == 0) {
        try ctx.final_output_raw.ensureTotalCapacity(ctx.alloc, text.len);
        try ctx.final_output.ensureTotalCapacity(ctx.alloc, rendered.len);
        if (next_source) |src| try ctx.final_source.ensureTotalCapacity(ctx.alloc, src.len);
        ctx.final_output_raw.clearRetainingCapacity();
        ctx.final_output_raw.appendSliceAssumeCapacity(text);
        ctx.final_output.clearRetainingCapacity();
        ctx.final_output.appendSliceAssumeCapacity(rendered);
    } else {
        var next_raw: std.ArrayList(u8) = .empty;
        errdefer next_raw.deinit(ctx.alloc);
        try next_raw.appendSlice(ctx.alloc, ctx.final_output_raw.items);
        try presentation.appendParagraphSegment(ctx.alloc, &next_raw, text);
        const combined_rendered = presentation.textForCompletedPresentation(next_raw.items, text_utils.sanitizeAssistantText(next_raw.items));
        try ctx.final_output.ensureTotalCapacity(ctx.alloc, combined_rendered.len);
        if (next_source) |src| try ctx.final_source.ensureTotalCapacity(ctx.alloc, src.len);
        ctx.final_output.clearRetainingCapacity();
        ctx.final_output.appendSliceAssumeCapacity(combined_rendered);
        ctx.final_output_raw.deinit(ctx.alloc);
        ctx.final_output_raw = next_raw;
    }
    ctx.final_output_is_synthetic = is_synthetic_all;

    if (next_source) |src| {
        ctx.final_source.clearRetainingCapacity();
        ctx.final_source.appendSliceAssumeCapacity(src);
    }

    traceFinalOutputUpdate(ctx, finished, reason, prev_bytes, rendered.len);
}

fn pushText(raw_ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    switch (emission) {
        .assistant_started => {
            discard_restarted_json_preview(ctx);
            ctx.response_output_start = ctx.assistant_output.items.len;
            ctx.response_has_model_output_start = ctx.has_model_output;
        },
        .assistant_restarted => |text| switch (ctx.output_mode) {
            .raw => try writeRawRestartNotice(ctx, text),
            .json, .stream_events => {
                ctx.response_restart_pending = true;
                if (text.len > 0 and ctx.stderr_line_open.load(.acquire)) try ctx.writeStderr("\n");
                try writeSeparateStderr(ctx, text);
            },
            .quiet => {
                if (text.len > 0 and ctx.stderr_line_open.load(.acquire)) try ctx.writeStderr("\n");
                try writeSeparateStderr(ctx, text);
            },
            .terminal, .terminal_no_color => if (text.len > 0) try ctx.presenter.?.pushRestartNotice(text),
        },
        .assistant_source => |text| switch (ctx.output_mode) {
            .raw, .json, .stream_events => try pushRawAssistantText(ctx, text),
            .quiet, .terminal, .terminal_no_color => {},
        },
        .assistant_rendered => |text| switch (ctx.output_mode) {
            .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
            .quiet, .json, .stream_events, .raw => {},
        },
        // The answer after a reply that ended starts its own paragraph, as
        // after a tool start (`pushToolLifecycle`).
        .answer_break => if (ctx.raw_has_output) {
            ctx.raw_boundary_pending = true;
        },
        .operational, .turn_failure, .saved_reply => |text| switch (ctx.output_mode) {
            .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
            .raw => try ctx.writeStderr(text),
            .quiet, .json, .stream_events => try writeSeparateStderr(ctx, text),
        },
    }
}

/// In `--json`, `--quiet` and `--stream-events` the answer does not share
/// stderr's lines, so the line breaks the runtime sends before its text to
/// end open answer text end no line here. A leading run of them is dropped,
/// and only one is written when it ends fx's own open line on stderr. A text
/// ends its own line with at most one, so no blank line follows it either.
fn writeSeparateStderr(ctx: *AskContext, text: []const u8) !void {
    const rest = std.mem.trimStart(u8, text, "\n");
    if (rest.len < text.len and ctx.stderr_line_open.load(.acquire)) try ctx.writeStderr("\n");
    const end = std.mem.trimEnd(u8, rest, "\n").len;
    const kept = if (end < rest.len) rest[0 .. end + 1] else rest;
    if (kept.len > 0) try ctx.writeStderr(kept);
}

fn discard_restarted_json_preview(ctx: *AskContext) void {
    if (!ctx.response_restart_pending) return;
    debug_trace.logf("agent", "discarding interrupted JSON preview bytes={d}", .{ctx.assistant_output.items.len - ctx.response_output_start});
    ctx.assistant_output.shrinkRetainingCapacity(ctx.response_output_start);
    ctx.response_restart_pending = false;
    ctx.has_model_output = ctx.response_has_model_output_start;
    ctx.raw_has_output = ctx.assistant_output.items.len > 0;
    ctx.raw_boundary_pending = ctx.raw_has_output;
    ctx.raw_trailing_newlines = trailingLineBreaks(ctx.assistant_output.items).count;
}

/// The line breaks that end a text, at most 2, with `\r\n` as one, and
/// whether the text holds nothing else.
fn trailingLineBreaks(text: []const u8) struct { count: u8, only: bool } {
    const rest = std.mem.trimEnd(u8, text, "\r\n");
    return .{
        .count = @intCast(@min(2, std.mem.count(u8, text[rest.len..], "\n"))),
        .only = rest.len == 0,
    };
}

fn flushRawBlankTail(ctx: *AskContext) !void {
    if (ctx.raw_pending_blank_tail.items.len == 0) return;
    const pending = try ctx.raw_pending_blank_tail.toOwnedSlice(ctx.alloc);
    defer mem_utils.free(ctx.alloc, pending);
    try writeRawAssistantBytes(ctx, pending);
}

fn writeRawRestartNotice(ctx: *AskContext, text: []const u8) !void {
    ctx.raw_pending_blank_tail.clearRetainingCapacity();
    const trimmed = std.mem.trim(u8, text, "\r\n");
    if (trimmed.len == 0) return;
    const leading = "\n\n"[@min(2, @as(usize, ctx.raw_trailing_newlines))..];
    if (leading.len > 0) try writeRawAssistantBytes(ctx, leading);
    try writeRawAssistantBytes(ctx, trimmed);
    try writeRawAssistantBytes(ctx, "\n\n");
}

fn writeRawAssistantTextBuffered(ctx: *AskContext, text: []const u8) !void {
    const trimmed_end = std.mem.trimEnd(u8, text, " \t\r\n");
    if (trimmed_end.len == 0) {
        if (ctx.raw_trailing_newlines > 0) {
            try ctx.raw_pending_blank_tail.appendSlice(ctx.alloc, text);
            return;
        }
        if (std.mem.findScalar(u8, text, '\n')) |nl| {
            try writeRawAssistantBytes(ctx, text[0 .. nl + 1]);
            try ctx.raw_pending_blank_tail.appendSlice(ctx.alloc, text[nl + 1 ..]);
            return;
        }
        return writeRawAssistantBytes(ctx, text);
    }
    try flushRawBlankTail(ctx);
    const tail = text[trimmed_end.len..];
    if (std.mem.findScalar(u8, tail, '\n')) |nl| {
        const split = trimmed_end.len + nl + 1;
        try writeRawAssistantBytes(ctx, text[0..split]);
        try ctx.raw_pending_blank_tail.appendSlice(ctx.alloc, text[split..]);
        return;
    }
    try writeRawAssistantBytes(ctx, text);
}

fn pushRawAssistantText(ctx: *AskContext, text: []const u8) !void {
    if (text.len == 0) return;
    if (ctx.raw_boundary_pending and ctx.raw_has_output) {
        if (ctx.output_mode == .raw) try flushRawBlankTail(ctx);
        // A blank line between the two answers, counting the line breaks the
        // last text ended with and the ones the new text starts with. Line
        // breaks alone go out as they are and count for the text after them.
        const content = std.mem.trimStart(u8, text, "\r\n");
        if (content.len == 0) return writeRawAssistantBytes(ctx, text);
        const leading = std.mem.count(u8, text[0 .. text.len - content.len], "\n");
        const breaks = @min(2, @as(usize, ctx.raw_trailing_newlines) + leading);
        try writeRawAssistantBytes(ctx, "\n\n"[breaks..]);
    }
    ctx.raw_boundary_pending = false;
    if (ctx.output_mode == .raw) return writeRawAssistantTextBuffered(ctx, text);
    try writeRawAssistantBytes(ctx, text);
}

fn hasNonWhitespaceByte(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!std.ascii.isWhitespace(byte)) return true;
    }
    return false;
}

fn writeRawAssistantBytes(ctx: *AskContext, text: []const u8) !void {
    if (ctx.output_mode.capturesJson()) {
        try ctx.assistant_output.appendSlice(ctx.alloc, text);
        if (hasNonWhitespaceByte(text)) ctx.has_model_output = true;
    }
    if (ctx.output_mode == .raw) try ctx.writeStdout(text);
    if (text.len == 0) return;
    ctx.raw_has_output = true;
    // Line breaks alone, such as a `\r\n` in a chunk of its own, add to the
    // ones before them.
    const trailing = trailingLineBreaks(text);
    ctx.raw_trailing_newlines = if (trailing.only)
        @min(2, ctx.raw_trailing_newlines + trailing.count)
    else
        trailing.count;
    // A lone `\r` after a line break leaves the line ended.
    if (ctx.output_mode == .raw) ctx.answer_line_open.store(ctx.raw_trailing_newlines == 0, .release);
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.worker.noteToolLifecycle(std.heap.c_allocator, event);
    if (ctx.output_mode.isTerminal()) {
        var scratch = std.heap.ArenaAllocator.init(ctx.alloc);
        defer mem_utils.deinit_arena_ref(&scratch);
        try ctx.presenter.?.pushToolLifecycle(try withMcpEventName(ctx, scratch.allocator(), event));
    }
    switch (event) {
        .provisional => |provisional| if (!ctx.output_mode.isTerminal()) {
            if (provisional.tool_name) |tool_name| {
                try beginPendingToolProgress(ctx, provisional.id.call_id, tool_name, true);
            }
        },
        .authoritative_started => |started| {
            ctx.step_count += 1;
            if (!ctx.output_mode.isTerminal()) {
                try beginPendingToolProgress(ctx, started.id.call_id, started.tool_name, false);
            }
            if (ctx.output_mode.capturesJson()) {
                const started_ms = try noteToolCallStarted(ctx, started.id.call_id);
                if (ctx.output_mode.streamsEvents()) try emitToolStartStreamEvent(ctx, started, started_ms);
            }
            if (ctx.raw_has_output) ctx.raw_boundary_pending = true;
        },
        .progress => |progress| if (!ctx.output_mode.isTerminal()) {
            try publishPendingToolProgress(ctx, progress.id.call_id, progress.text);
        },
        // The other modes show a status from `onCommandStatus`.
        .command_status => {},
        .turn_finished => {
            if (ctx.output_mode == .raw) try flushRawBlankTail(ctx);
            if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
                try flushUnclosedStreamToolEnds(ctx, .cancelled, null);
            }
            if (!ctx.output_mode.isTerminal()) clearPendingToolProgress(ctx);
            if (ctx.output_mode.capturesJson()) clearToolCallClocks(ctx);
        },
        .terminal => |value| {
            if (ctx.output_mode.streamsEvents()) {
                try emitToolEndStreamEvent(ctx, value);
            }
            if (!ctx.output_mode.isTerminal()) {
                try settlePendingToolProgress(ctx, value.id.call_id, value.outcome);
            }
            // Report a fallback right after the command it affected; a later
            // recapture in the same run would otherwise clear it unseen.
            writeShellSnapshotNotice(ctx);
            if (value.result_memory) |memory| writeShellRunNotice(ctx, memory);
        },
    }
}

fn startsWithWorkspaceBoundary(path: []const u8, workspace_root_input: []const u8) bool {
    var root_end = workspace_root_input.len;
    while (root_end > 1 and workspace_root_input[root_end - 1] == '/') {
        root_end -= 1;
    }
    const root = workspace_root_input[0..root_end];
    if (root.len <= 1 or root[0] != '/') return false;
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

fn resolvePathOrParent(alloc: Allocator, path: []const u8) Allocator.Error!?[]u8 {
    if (io_mod.realpathAlloc(alloc, path)) |resolved| {
        return resolved;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Unresolvable targets stay unchanged at their original path.
        else => {},
    }
    var suffix_parts: std.ArrayList([]const u8) = .empty;
    defer suffix_parts.deinit(alloc);

    var cur = path;
    while (true) {
        const dir = std.Io.Dir.path.dirname(cur) orelse return null;
        const base = std.Io.Dir.path.basename(cur);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
        try suffix_parts.append(alloc, base);
        if (io_mod.realpathAlloc(alloc, dir)) |resolved_ancestor| {
            defer mem_utils.free(alloc, resolved_ancestor);
            var joined = try alloc.dupe(u8, resolved_ancestor);
            errdefer mem_utils.free(alloc, joined);
            var idx = suffix_parts.items.len;
            while (idx > 0) {
                idx -= 1;
                const next = try std.Io.Dir.path.join(alloc, &.{ joined, suffix_parts.items[idx] });
                mem_utils.free(alloc, joined);
                joined = next;
            }
            return joined;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Walk up to the nearest existing ancestor; keep original path if none resolves.
            else => cur = dir,
        }
    }
}

fn resolveStreamTargetInWorkspace(
    alloc: Allocator,
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    display_target: ?[]const u8,
) Allocator.Error!?[]u8 {
    const shown = (try toolbox.shownBuiltinRun(alloc, tool_registry, call)) orelse call;
    const spec = tool_registry.lookup(shown.name) orelse return null;
    if (spec.executor_kind == .web_search or spec.executor_kind == .subagent or spec.executor_kind == .run_command) return null;
    const args = tool_args.parseToolArgsObject(alloc, shown.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .path) return null;
    const raw_target = display_target orelse
        shown.resolved_display_target orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        return null;
    if (raw_target.len <= 1 or raw_target[0] != '/') return null;
    if (startsWithWorkspaceBoundary(raw_target, workspace_root)) return null;
    const resolved = (try resolvePathOrParent(alloc, raw_target)) orelse return null;
    if (!startsWithWorkspaceBoundary(resolved, workspace_root)) return null;
    return resolved;
}

fn formatStreamStartTarget(
    alloc: Allocator,
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    display_target: ?[]const u8,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const resolved = try resolveStreamTargetInWorkspace(
        scratch_state.allocator(),
        tool_registry,
        workspace_root,
        call,
        display_target,
    );
    var resolved_call = call;
    if (resolved) |path| resolved_call.resolved_display_target = path;
    return tool_presentation.formatShortSafeTarget(alloc, .{
        .tool_registry = tool_registry,
        .call = resolved_call,
        .workspace_root = workspace_root,
        .display_target = resolved orelse display_target,
    });
}

fn emitToolStartStreamEvent(ctx: *AskContext, started: anytype, started_ms: i64) !void {
    if (!try markPendingToolStreamStarted(ctx, started.id.call_id)) return;
    var target_arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&target_arena);
    // The lifecycle's arguments are already masked (`startToolVisibleLifecycle`),
    // and a call whose arguments did not read shows none, as its record does.
    const arguments_json: ?[]const u8 = if (started.argument_integrity != .valid)
        null
    else if (started.arguments_json) |masked|
        try ask_tool_call_json.boundArguments(target_arena.allocator(), masked)
    else
        null;
    // The target is free text, such as a shell command, so it is masked and
    // cut as `result` and string arguments are.
    const target = try ask_tool_call_json.maskFreeText(target_arena.allocator(), try formatStreamStartTarget(
        target_arena.allocator(),
        ctx.toolRegistry(),
        ctx.workspace_root,
        .{
            .id = started.id.call_id,
            .name = started.tool_name,
            .arguments_json = started.arguments_json orelse "{}",
            .resolved_display_target = started.resolved_display_target,
        },
        started.resolved_display_target,
    ));
    const line = try renderToolStartEventJson(ctx.alloc, .{
        .call_id = started.id.call_id,
        .name = started.tool_name,
        .target = target,
        .arguments_json = arguments_json,
        .started_ms = started_ms,
    });
    defer mem_utils.free(ctx.alloc, line);
    try ctx.emitStreamEventLine(line);
}

fn emitToolEndStreamEvent(ctx: *AskContext, value: anytype) !void {
    const claimed = try claimPendingToolStreamEnd(ctx, value.id.call_id);
    defer if (claimed.tool_name) |name| mem_utils.free(ctx.alloc, name);
    const tool_name = claimed.tool_name orelse "";
    const err_text: ?[]const u8 = if (value.outcome.kind != .completed and value.outcome.summary.len > 0)
        value.outcome.summary
    else
        null;
    const times = try toolCallEnded(ctx, value.id.call_id);
    const end_line = try renderToolEndEventJson(ctx.alloc, .{
        .call_id = value.id.call_id,
        .name = tool_name,
        .status = @tagName(value.outcome.kind),
        .err_text = err_text,
        .times = times,
    });
    defer mem_utils.free(ctx.alloc, end_line);
    if (claimed.needs_start) {
        const start_line = try renderToolStartEventJson(ctx.alloc, .{
            .call_id = value.id.call_id,
            .name = tool_name,
            .target = "",
            .arguments_json = null,
            .started_ms = times.started_ms,
        });
        defer mem_utils.free(ctx.alloc, start_line);
        const combined = try ctx.alloc.print("{s}{s}", .{ start_line, end_line });
        defer mem_utils.free(ctx.alloc, combined);
        try ctx.emitStreamEventLine(combined);
        return;
    }
    try ctx.emitStreamEventLine(end_line);
}

fn markPendingToolStreamStarted(ctx: *AskContext, call_id: []const u8) !bool {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return true;
    if (pending.stream_started) return false;
    pending.stream_started = true;
    return true;
}

const ClaimedToolStreamEnd = struct {
    tool_name: ?[]u8,
    needs_start: bool,
};

fn claimPendingToolStreamEnd(ctx: *AskContext, call_id: []const u8) !ClaimedToolStreamEnd {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return .{
        .tool_name = null,
        .needs_start = true,
    };
    const needs_start = !pending.stream_started;
    pending.stream_started = true;
    return .{
        .tool_name = try ctx.alloc.dupe(u8, pending.tool_name),
        .needs_start = needs_start,
    };
}

fn flushUnclosedStreamToolEnds(
    ctx: *AskContext,
    outcome_kind: types.ToolOutcomeKind,
    err_text: ?[]const u8,
) !void {
    if (!ctx.output_mode.streamsEvents()) return;
    var open_calls: std.ArrayList(PendingToolProgress) = .empty;
    defer {
        for (open_calls.items) |entry| entry.deinit(ctx.alloc);
        open_calls.deinit(ctx.alloc);
    }
    {
        ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
        var idx: usize = 0;
        while (idx < ctx.pending_tool_progress.items.len) {
            if (!ctx.pending_tool_progress.items[idx].stream_started) {
                idx += 1;
                continue;
            }
            const removed = ctx.pending_tool_progress.swapRemove(idx);
            open_calls.append(ctx.alloc, removed) catch |err| {
                removed.deinit(ctx.alloc);
                return err;
            };
        }
    }
    for (open_calls.items) |entry| {
        const line = try renderToolEndEventJson(ctx.alloc, .{
            .call_id = entry.call_id,
            .name = entry.tool_name,
            .status = @tagName(outcome_kind),
            .err_text = err_text,
            .times = try toolCallEnded(ctx, entry.call_id),
        });
        defer mem_utils.free(ctx.alloc, line);
        try ctx.emitStreamEventLine(line);
    }
}

fn beginPendingToolProgress(ctx: *AskContext, call_id: []const u8, tool_name: []const u8, provisional_only: bool) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const already_started = if (findPendingToolProgressLocked(ctx, call_id)) |existing|
        existing.stream_started
    else
        false;
    discardPendingToolProgressLocked(ctx, call_id);

    const owned_id = try ctx.alloc.dupe(u8, call_id);
    errdefer mem_utils.free(ctx.alloc, owned_id);
    const owned_name = try ctx.alloc.dupe(u8, tool_name);
    errdefer mem_utils.free(ctx.alloc, owned_name);
    try ctx.pending_tool_progress.append(ctx.alloc, .{
        .call_id = owned_id,
        .tool_name = owned_name,
        .provisional_only = provisional_only,
        .stream_started = already_started,
    });
}

fn publishPendingToolProgress(ctx: *AskContext, call_id: []const u8, text: []const u8) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());

    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return;
    // Non-terminal ask modes print plain authoritative execution progress to
    // stderr, never TUI-styled provisional labels from early tool starts.
    if (pending.provisional_only and (ctx.output_mode.capturesJson() or
        ctx.output_mode == .quiet or
        std.mem.findScalar(u8, text, 0x1b) != null)) return;
    const owned_text = try ctx.alloc.dupe(u8, text);
    if (pending.text) |previous| mem_utils.free(ctx.alloc, previous);
    pending.text = owned_text;
    pending.visible = false;
    if (ctx.toolRegistry().lookup(pending.tool_name)) |tool| {
        if (tool.executor_kind == .web_fetch) return;
    }
    if (consumeDeferredToolProgressLocked(ctx, text)) {
        pending.visible = true;
        return;
    }
    if (ctx.output_mode.capturesJson()) {
        // The progress line names the call's command, such as `Running
        // <command>`, so the JSON modes, whose stderr scripts and CI logs
        // keep, cut it as free text.
        const shown = try ask_tool_call_json.maskFreeText(ctx.alloc, text);
        defer mem_utils.free(ctx.alloc, shown);
        try ctx.writeStderr(shown);
    } else {
        try ctx.writeStderr(text);
    }
    try ctx.writeStderr("\n");
    pending.visible = true;
}

fn settlePendingToolProgress(ctx: *AskContext, call_id: []const u8, outcome: types.ToolOutcome) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    var pending = takePendingToolProgressLocked(ctx, call_id) orelse return;
    defer pending.deinit(ctx.alloc);
    const context_deferred = outcome.kind == .deferred and
        std.mem.startsWith(u8, outcome.summary, types.context_deferred_tool_status_label ++ " ");
    const legacy_deferred = outcome.kind == .denied and
        std.mem.startsWith(u8, outcome.summary, types.deferred_tool_result_output ++ ": ");
    if (!context_deferred and !legacy_deferred) return;
    if (!pending.visible) return;
    const text = pending.text orelse return;
    try ctx.deferred_tool_progress.append(ctx.alloc, text);
    pending.text = null;
}

fn discardPendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) void {
    for (ctx.pending_tool_progress.items, 0..) |pending, index| {
        if (!std.mem.eql(u8, pending.call_id, call_id)) continue;
        const removed = ctx.pending_tool_progress.swapRemove(index);
        removed.deinit(ctx.alloc);
        return;
    }
}

fn takePendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) ?PendingToolProgress {
    for (ctx.pending_tool_progress.items, 0..) |pending, index| {
        if (std.mem.eql(u8, pending.call_id, call_id)) {
            return ctx.pending_tool_progress.swapRemove(index);
        }
    }
    return null;
}

fn findPendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) ?*PendingToolProgress {
    for (ctx.pending_tool_progress.items) |*pending| {
        if (std.mem.eql(u8, pending.call_id, call_id)) return pending;
    }
    return null;
}

fn consumeDeferredToolProgressLocked(ctx: *AskContext, text: []const u8) bool {
    for (ctx.deferred_tool_progress.items, 0..) |progress, index| {
        if (!std.mem.eql(u8, progress, text)) continue;
        mem_utils.free(ctx.alloc, ctx.deferred_tool_progress.swapRemove(index));
        return true;
    }
    return false;
}

fn clearPendingToolProgress(ctx: *AskContext) void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    for (ctx.pending_tool_progress.items) |progress| progress.deinit(ctx.alloc);
    ctx.pending_tool_progress.clearRetainingCapacity();
    for (ctx.deferred_tool_progress.items) |progress| mem_utils.free(ctx.alloc, progress);
    ctx.deferred_tool_progress.clearRetainingCapacity();
}

fn onWebSearchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebSearchProgress) void {
    writeWebProgress(raw_ctx, progress, tool_presentation.formatWebSearchProgressPlain);
}

fn onWebFetchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebFetchProgress) void {
    writeWebProgress(raw_ctx, progress, tool_presentation.formatWebFetchProgressPlain);
}

fn writeWebProgress(raw_ctx: *anyopaque, progress: anytype, comptime format_fn: anytype) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) return;
    const alloc = std.heap.c_allocator;
    const line = format_fn(alloc, progress) catch return;
    defer mem_utils.free(alloc, line);
    ctx.web_search_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.web_search_progress_mutex.unlock(io_mod.getIo());
    ctx.writeLine(line) catch {};
}

fn pushSystemNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    recordNotice(ctx, "system", "neutral", text);
    if (ctx.presenter) |presenter| return presenter.pushNotice(.{
        .topic = "",
        .tone = .neutral,
        .body = text,
    });
    try writeNoticeLine(ctx, text);
}

/// The text that ends a turn on an error. A terminal shows it as an error
/// line, as the TUI does; text and `--json` output keep it a system notice.
fn pushTurnFailureNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const presenter = ctx.presenter orelse return pushSystemNotice(raw_ctx, text);
    recordNotice(ctx, "system", "neutral", text);
    return presenter.pushNotice(.{
        .topic = "",
        .tone = .@"error",
        .body = text,
    });
}

fn pushHookNotice(raw_ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    recordNotice(ctx, "hooks", switch (tone) {
        .neutral => "neutral",
        .warning => "warning",
    }, text);
    if (ctx.presenter) |presenter| return presenter.pushNotice(.{
        .topic = "hooks",
        .tone = switch (tone) {
            .neutral => .neutral,
            .warning => .warning,
        },
        .body = text,
    });
    // fx's text output has no warning prefix, so both tones print `[notice]`.
    try writeNoticeLine(ctx, text);
}

/// Keeps a copy of a notice for `fx ask --json`. The notice still prints on stderr either way.
fn recordNotice(ctx: *AskContext, topic: []const u8, tone: []const u8, text: []const u8) void {
    if (!ctx.output_mode.capturesJson()) return;
    ctx.notice_log.record(ctx.alloc, topic, tone, text);
}

/// Writes `raw` to `write_fn` via `text_utils.terminalSafe` using a stack
/// buffer so callers without an allocator stay allocation-free (RULES S8,
/// RULES A8), preserving the exact error returned by `write_fn`.
fn writeTerminalSafe(ctx: ?*anyopaque, write_fn: WriteFn, raw: []const u8) !void {
    return writeTerminalSafeWith(ctx, write_fn, raw, false);
}

fn writeTerminalSafeWith(ctx: ?*anyopaque, write_fn: WriteFn, raw: []const u8, comptime keep_layout: bool) !void {
    if (if (keep_layout) text_utils.isTerminalSafeText(raw) else text_utils.isTerminalSafe(raw)) return write_fn(ctx, raw);
    var buf: [256]u8 = undefined;
    var sink: WriteFnWriter = .{
        .ctx = ctx,
        .write_fn = write_fn,
        .cancel = null,
        .interface = .{ .vtable = &.{ .drain = WriteFnWriter.drain }, .buffer = &buf },
    };
    (if (keep_layout) text_utils.terminalSafeText(raw).format(&sink.interface) else text_utils.terminalSafe(raw).format(&sink.interface)) catch return sink.err orelse error.WriteFailed;
    sink.interface.flush() catch return sink.err orelse error.WriteFailed;
}

/// Streams untrusted command output to stderr across arbitrary chunk splits
/// (RULES S8): strips bounded plain SGR (`ESC [ [0-9;]* m`, max 64 bytes),
/// keeps `\r\n` verbatim, turns lone/trailing `\r` into `\n`, preserves valid
/// UTF-8 (including `\n`/`\t`), and escapes all other controls and invalid
/// bytes through `writeTerminalSafeWith(..., true)`.
const StderrOutputFilter = struct {
    s: struct { buf: [64]u8 = undefined, len: u8 = 0, mode: enum { none, sgr, utf8, cr } = .none } = .{},

    noinline fn feed(self: *StderrOutputFilter, ctx: *AskContext, raw: []const u8, final: bool) !void {
        var out: [256]u8 = undefined;
        var n, var i, const m = .{ @as(usize, 0), @as(usize, 0), &self.s };
        while (i <= raw.len) {
            const b = if (i < raw.len) raw[i] else 0;
            const end_sgr, const keep, const lead = .{ i < raw.len and m.mode == .sgr and m.len >= 2 and b == 'm', i < raw.len and ((m.mode == .sgr and m.len < 64 and (if (m.len == 1) b == '[' else std.ascii.isDigit(b) or b == ';')) or (m.mode == .utf8 and m.len < 4 and b & 0xc0 == 0x80)), i < raw.len and b >= 0x80 and (std.unicode.utf8ByteSequenceLength(b) catch 0) > 1 };
            const emit_m = (m.mode != .none and !end_sgr and !keep and (i < raw.len or final)) or (keep and m.mode == .utf8 and m.len + 1 >= (std.unicode.utf8ByteSequenceLength(m.buf[0]) catch 1));
            if (keep) m.buf[m.len], m.len = .{ b, m.len + 1 };
            const chunk: []const u8, const ok: bool = if (emit_m) .{ if (m.mode == .cr) (if (b == '\n') "\r\n" else "\n") else m.buf[0..m.len], m.mode == .cr } else if (i < raw.len and m.mode == .none and !lead and b != 0x1b and b != '\r') .{ raw[i .. i + 1], b == '\n' or b == '\t' or (b >= 0x20 and b < 0x7f) } else .{ "", false };
            const direct = i < raw.len and chunk.len > 0 and (ok or text_utils.isTerminalSafeText(chunk));
            const flush = n > 0 and ((chunk.len > 0 and (!direct or n + chunk.len > out.len)) or i == raw.len);
            if (flush) try ctx.writeStderr(out[0..n]);
            if (flush) ctx.command_output_line_open, n = .{ out[n - 1] != '\n', 0 };
            if (direct) @memcpy(out[n..][0..chunk.len], chunk) else if (chunk.len > 0) try writeTerminalSafeWith(ctx, writeAskStderr, chunk, true);
            if (direct) n += chunk.len else if (chunk.len > 0) ctx.command_output_line_open = chunk[chunk.len - 1] != '\n' or !ok;
            i += @intFromBool(i == raw.len or end_sgr or keep or m.mode == .none or (m.mode == .cr and b == '\n'));
            if (end_sgr or emit_m) m.mode = .none else if (m.mode == .none and (lead or b == 0x1b)) m.buf[0], m.len, m.mode = .{ b, 1, if (b == 0x1b) .sgr else .utf8 } else if (m.mode == .none and b == '\r') m.mode = .cr;
        }
    }
};

fn writeNoticeLine(ctx: *AskContext, text: []const u8) !void {
    try ctx.writeStderr("[notice] ");
    var lines = std.mem.splitScalar(u8, text, '\n');
    var index: usize = 0;
    while (lines.next()) |line| : (index += 1) {
        if (index > 0) {
            try ctx.writeStderr("\n");
            // Indent continuation lines so an embedded newline cannot start a
            // column-0 prompt line, while keeping refusal-detail `└ ` lines verbatim.
            if (line.len > 0 and !std.mem.startsWith(u8, line, "└ ")) try ctx.writeStderr("  ");
        }
        try writeTerminalSafe(ctx, writeAskStderr, line);
    }
    try ctx.writeStderr("\n");
}

/// Keeps the model that answered in place of the requested one for
/// `fx ask --json`. The last model call of the run decides: a call that
/// matched the requested model clears what an earlier call kept. The
/// person's notice comes from the agent's session notice path.
fn noteServedModel(ctx: *AskContext, served: ?[]const u8) !void {
    const kept: ?[]u8 = if (served) |name| try ctx.alloc.dupe(u8, name) else null;
    if (ctx.served_model) |old| mem_utils.free(ctx.alloc, old);
    ctx.served_model = kept;
}

fn pushSessionNotice(raw_ctx: *anyopaque, _: []const u8, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!try ctx.session.claimContextNotice(ctx.alloc, text)) return;
    try pushSystemNotice(raw_ctx, text);
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!try ctx.session.claimContextNotice(ctx.alloc, text)) return;
    if (ctx.presenter) |presenter| {
        const body = try types.renderContextNoticeBody(ctx.alloc, text);
        defer mem_utils.free(ctx.alloc, body);
        const inline_skill_warning = skill_runtime.isDiagnosticSummary(text) and
            skill_runtime.hasUnreadableDiagnostic(ctx.loaded_skills.diagnostics);
        return presenter.pushNotice(.{
            .topic = if (inline_skill_warning) "skills" else "context",
            .tone = .warning,
            .body = body,
            .visibility = if (inline_skill_warning) .compact_and_full else .full_only,
        });
    }
    try pushSystemNotice(raw_ctx, text);
}

/// `--json` reports the last request's recovery, so a new request forgets
/// the previous one's, such as an earlier step's `recovered`. The turn loop
/// calls this before the request's ticker starts.
fn beginRouteRecoveryRequest(raw_ctx: *anyopaque) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.last_recovery_status = null;
    ctx.last_recovery_notice_kind = null;
}

fn pushRouteRecoveryStatus(raw_ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.last_recovery_status = status;
    const notice = switch (status.kind) {
        .waiting, .retrying, .need_user => notice: {
            const changed = ctx.last_recovery_notice_kind != status.kind or
                ctx.last_recovery_notice_attempt != status.attempt;
            ctx.last_recovery_notice_kind = status.kind;
            ctx.last_recovery_notice_attempt = status.attempt;
            break :notice changed and ctx.output_mode != .quiet;
        },
        // The success or the error itself is the notice; --json reports how
        // the request ended.
        .recovered, .failed => false,
        .terminal_provider_error => true,
        .unsafe_assistant_output,
        .unsafe_tool_start,
        .content_filter,
        => !ctx.output_mode.capturesJson() and ctx.output_mode != .quiet,
    };
    if (!notice or (status.kind == .retrying and recovery_policy.isRefusalFallbackStatus(status.text.slice()))) return;
    var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try pushSystemNotice(raw_ctx, status.label(&label_buf));
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, id: ?types.ToolLifecycleId) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) return;
    const call_id = if (id) |value| value.call_id else "";
    if (ctx.output_mode.capturesJson() and call_id.len > 0 and ctx.managed_executions.commandRunningForOutputContext(@ptrCast(ctx), call_id)) return debug_trace.logf("cli_ask", "event=held_command_output_retained", .{});
    ctx.command_output_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.command_output_mutex.unlock(io_mod.getIo());
    if (ctx.output_mode.capturesJson()) {
        if (heldCommandOutputIndex(ctx, call_id)) |index| {
            var held = ctx.held_command_output.swapRemove(index);
            defer held.deinit(ctx.alloc);
            defer if (held.cut) if (held.session_id) |sid| recordCutShellSessionLocked(ctx, sid);
            if (!held.cut and !ctx.cut_all_shell_sessions and held.pending.items.len > 0) try writeHeldCommandOutputLine(ctx, &held, held.pending.items);
        }
    }
    try ctx.command_output_filter.feed(ctx, "", true);
    if (!ctx.command_output_line_open) return;
    try ctx.writeStderr("\n");
    ctx.command_output_line_open = false;
}

fn pushHttpError(raw_ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.failed = true;
    const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
    ctx.auth_failure = auth_failure;
    const message = if (auth_failure) |failure|
        try failure.renderText(ctx.alloc)
    else
        try gateway_error_format.formatHttpErrorMessage(ctx.alloc, status, detail);
    defer mem_utils.free(ctx.alloc, message);
    var breaks_line = false;
    if (ctx.output_mode == .raw) {
        flushRawBlankTail(ctx) catch |err| {
            debug_trace.logf("cli_ask", "flush raw blank tail before http error failed err={t}", .{err});
            if (err == error.TerminalHungUp) ctx.noteTerminalHangUp(.output);
        };
    }
    if (ctx.presenter) |presenter| {
        breaks_line = !presenter.finished;
        presenter.finish() catch |err| {
            debug_trace.logf("cli_ask", "ask presenter finish before http error failed err={t}", .{err});
            if (err == error.TerminalHungUp) ctx.noteTerminalHangUp(.output);
        };
    }
    // `--json`, `--stream-events`, and `--quiet` draw nothing, so no write to
    // stdout may have found the hang-up yet: ask stdout itself.
    if (!ctx.terminalHungUp() and ctx.deps.stdout_hung_up(ctx.deps.stdout_ctx)) {
        ctx.noteTerminalHangUp(.output);
    }
    // An HTTP error after the terminal hung up prints nothing; the ask ends
    // 129 (`tests/tla/cli_hangup/CliHangupAsk.tla` `RefusedAfterGoneIsQuiet`).
    if (ctx.terminalHungUp()) {
        debug_trace.logf("cli_ask", "dropped the http error line status={d} reason=terminal_hung_up", .{@backingInt(status)});
    } else {
        if (breaks_line) try ctx.writeStderr("\n");
        try ctx.writeStderr("fx ask: ");
        try ctx.writeStderr(message);
        try ctx.writeStderr("\n");
    }
    if (ctx.output_mode.capturesJson()) {
        try ctx.assistant_output.appendSlice(ctx.alloc, message);
        try ctx.assistant_output.append(ctx.alloc, '\n');
    }
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, id: ?types.ToolLifecycleId, _: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) return;
    ctx.command_output_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.command_output_mutex.unlock(io_mod.getIo());
    if (ctx.output_mode.capturesJson()) return writeHeldCommandOutput(ctx, if (id) |value| value.call_id else "", chunk);
    try ctx.command_output_filter.feed(ctx, chunk, false);
}

/// One command's output that the JSON modes hold back from stderr: the line
/// not ended yet, and whether a line named a secret, after which none of the
/// rest shows.
const HeldCommandOutput = struct {
    call_id: []u8,
    session_id: ?[]u8 = null,
    pending: std.ArrayList(u8) = .empty,
    cut: bool = false,

    fn deinit(self: *HeldCommandOutput, alloc: Allocator) void {
        mem_utils.free(alloc, self.call_id);
        if (self.session_id) |sid| mem_utils.free(alloc, sid);
        self.pending.deinit(alloc);
    }
};

noinline fn jsonShellSessionId(scratch: Allocator, raw: []const u8, unwrap: bool) Allocator.Error!?[]const u8 {
    if (!unwrap and std.mem.startsWith(u8, raw, "state=")) return if (text_utils.shell_result.leadingSessionId(raw)) |s| (if (s.len <= 255 and !tool_args.isNullPlaceholderText(s)) s else null) else null;
    const parsed = if (raw.len == 0) return null else if (json_depth.exceeds(raw)) return error.OutOfMemory else std.json.parseFromSliceLeaky(std.json.Value, scratch, raw, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const obj = if (parsed != .object) return null else if (unwrap) (try tool_args.unwrapRequest(scratch, parsed.object)) orelse return null else parsed.object;
    const sid = tool_args.nullablePlaceholderStringArg(obj, "session_id") orelse return null;
    // Reject empty, placeholder-null, and oversized (>255-byte) session identifiers.
    return if (sid.len > 0 and sid.len <= 255) sid else null;
}

fn appendHeldShellSlot(ctx: *AskContext, call_id: []const u8, sid: []const u8, cut: bool) Allocator.Error!void {
    try ctx.held_command_output.ensureUnusedCapacity(ctx.alloc, 1);
    const owned_id = try ctx.alloc.dupe(u8, call_id);
    errdefer mem_utils.free(ctx.alloc, owned_id);
    ctx.held_command_output.appendAssumeCapacity(.{ .call_id = owned_id, .session_id = try ctx.alloc.dupe(u8, sid), .cut = cut });
}

noinline fn resolveShellCutLatch(ctx: *AskContext, call_id: []const u8, sid: []const u8, maybe_output: ?[]const u8) bool {
    const has_secret, const running = .{ if (maybe_output) |o| ask_tool_call_json.holdsSecretWord(o) else false, sid.len > 0 and call_id.len > 0 and ctx.managed_executions.commandRunningForOutputContext(@ptrCast(ctx), call_id) };
    const io = io_mod.getIo();
    ctx.command_output_mutex.lockUncancelable(io);
    defer ctx.command_output_mutex.unlock(io);
    ctx.cut_all_shell_sessions = ctx.cut_all_shell_sessions or maybe_output == null;
    const output = maybe_output orelse return true;
    var already_cut, var was_same_cut, var found_call = .{ ctx.cut_all_shell_sessions, false, false };
    for (ctx.cut_shell_sessions.items) |seen| already_cut = already_cut or (sid.len > 0 and std.mem.eql(u8, seen, sid));
    for (ctx.held_command_output.items) |*held| {
        const same_call = call_id.len > 0 and std.mem.eql(u8, held.call_id, call_id);
        if (!same_call and !(sid.len > 0 and held.session_id != null and std.mem.eql(u8, held.session_id.?, sid))) continue;
        found_call = found_call or same_call;
        if (!held.cut and held.pending.items.len > 0 and ask_tool_call_json.holdsSecretWord(held.pending.items)) held.cut = true;
        if (same_call and held.session_id == null) {
            was_same_cut = was_same_cut or held.cut;
            if (sid.len > 0) held.session_id = ctx.alloc.dupe(u8, sid) catch null;
            if (sid.len > 0 and held.session_id == null) ctx.cut_all_shell_sessions = true;
        } else if (same_call and !std.mem.eql(u8, held.session_id.?, sid)) ctx.cut_all_shell_sessions = true else if (held.cut) already_cut = true;
        held.cut = held.cut or has_secret or already_cut or ctx.cut_all_shell_sessions;
        if (held.cut) held.pending.clearRetainingCapacity();
    }
    if (running and !found_call) ctx.cut_all_shell_sessions = (if (appendHeldShellSlot(ctx, call_id, sid, has_secret or already_cut or ctx.cut_all_shell_sessions)) false else |_| true) or ctx.cut_all_shell_sessions;
    already_cut = already_cut or ctx.cut_all_shell_sessions or (was_same_cut and !has_secret);
    if (sid.len > 0 and (already_cut or has_secret)) recordCutShellSessionLocked(ctx, sid);
    if (already_cut) debug_trace.logf("cli_ask", "event=shell_result_cut_latched bytes={d} count={d}", .{ output.len, ctx.cut_shell_sessions.items.len });
    return already_cut;
}

noinline fn recordCutShellSessionLocked(ctx: *AskContext, sid: []const u8) void {
    if (ctx.cut_all_shell_sessions) return;
    for (ctx.cut_shell_sessions.items) |seen| if (std.mem.eql(u8, seen, sid)) return;
    // Cap at managed execution capacity and fail closed on overflow or OOM.
    ctx.cut_all_shell_sessions = ctx.cut_shell_sessions.items.len >= managed_execution_contract.max_live_entries + managed_execution_contract.max_tombstones or blk: {
        ctx.cut_shell_sessions.ensureUnusedCapacity(ctx.alloc, 1) catch break :blk true;
        ctx.cut_shell_sessions.appendAssumeCapacity(ctx.alloc.dupe(u8, sid) catch break :blk true);
        break :blk false;
    };
    debug_trace.logf("cli_ask", "event=shell_result_cut_recorded count={d} overflow={}", .{ ctx.cut_shell_sessions.items.len, ctx.cut_all_shell_sessions });
}

/// The longest line the JSON modes hold back; a longer one shows in parts,
/// each cut as free text.
const held_command_line_max_bytes = 64 * 1024;

fn heldCommandOutputIndex(ctx: *AskContext, call_id: []const u8) ?usize {
    for (ctx.held_command_output.items, 0..) |held, index| {
        if (std.mem.eql(u8, held.call_id, call_id)) return index;
    }
    return null;
}

/// Command output on stderr in the JSON modes, whose stderr scripts and CI
/// logs keep: a whole line at a time, each cut as free text
/// (`ask_tool_call_json.maskFreeText`), and nothing of the command after a
/// line that names a secret, which a marker line replaces. A chunk can end
/// inside a word, so a line shows only once it ends. Caller holds
/// `command_output_mutex`.
noinline fn writeHeldCommandOutput(ctx: *AskContext, call_id: []const u8, chunk: []const u8) !void {
    if (ctx.cut_all_shell_sessions) return;
    const index = heldCommandOutputIndex(ctx, call_id) orelse blk: {
        const owned_id = try ctx.alloc.dupe(u8, call_id);
        errdefer mem_utils.free(ctx.alloc, owned_id);
        try ctx.held_command_output.append(ctx.alloc, .{ .call_id = owned_id });
        break :blk ctx.held_command_output.items.len - 1;
    };
    const held = &ctx.held_command_output.items[index];
    if (held.cut) return;
    try held.pending.appendSlice(ctx.alloc, chunk);
    while (std.mem.findScalar(u8, held.pending.items, '\n')) |line_end| {
        try writeHeldCommandOutputLine(ctx, held, held.pending.items[0 .. line_end + 1]);
        if (held.cut) return;
        held.pending.replaceRangeAssumeCapacity(0, line_end + 1, &.{});
    }
    if (held.pending.items.len > held_command_line_max_bytes) {
        try writeHeldCommandOutputLine(ctx, held, held.pending.items);
        held.pending.clearRetainingCapacity();
    }
}

noinline fn writeHeldCommandOutputLine(ctx: *AskContext, held: *HeldCommandOutput, line: []const u8) !void {
    if (ask_tool_call_json.holdsSecretWord(line)) {
        held.cut = true;
        held.pending.clearRetainingCapacity();
        try ctx.command_output_filter.feed(ctx, "", true);
        if (ctx.command_output_line_open) try ctx.writeStderr("\n");
        try ctx.writeStderr(ask_tool_call_json.secret_cut_marker ++ "]\n");
        ctx.command_output_line_open = false;
        return;
    }
    const shown = try ask_tool_call_json.maskFreeText(ctx.alloc, line);
    defer mem_utils.free(ctx.alloc, shown);
    try ctx.command_output_filter.feed(ctx, shown, false);
}

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    pushToolLifecycle(raw_ctx, .{ .progress = .{
        .id = lifecycle_id,
        .text = text,
    } }) catch |err| {
        debug_trace.logf("mcp", "failed to publish ask MCP progress err={t}", .{err});
    };
}

/// The fewest milliseconds between two status lines of one command on
/// stderr, so a command that sets its status in a loop cannot flood it.
const command_status_min_interval_ms: i64 = 1000;

/// A command's status line (`fx session status`), from a bridge task. The
/// terminal view shows it on the call's row, as the TUI does; plain text
/// output shows it on stderr, at most once a second for each command;
/// `--stream-events` emits a `command_status` event; `--json` and `--quiet`
/// show nothing. A status that is not shown is traced (RULES D9).
fn onCommandStatus(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const shown = switch (ctx.output_mode) {
        .raw => writeCommandStatusLine(ctx, lifecycle_id.call_id, text),
        .stream_events => emitCommandStatusEvent(ctx, lifecycle_id.call_id, text),
        .terminal, .terminal_no_color => showCommandStatusOnRow(ctx, lifecycle_id, text),
        .quiet, .json => return,
    };
    shown catch |err| debug_trace.logf("cli_ask", "command status not shown err={t} dropped=status bytes={d}", .{ err, text.len });
}

/// The terminal view's row of the call shows the status after its own line.
fn showCommandStatusOnRow(ctx: *AskContext, lifecycle_id: types.ToolLifecycleId, text: []const u8) !void {
    const presenter = ctx.presenter orelse return error.NoTerminalView;
    try presenter.pushToolLifecycle(.{ .command_status = .{ .id = lifecycle_id, .text = text } });
}

/// The status line of the command that the call `call_id` runs or follows,
/// after the line that started the call: `Running make release · linking 3/7`.
/// An empty status clears a line, and plain text has none to clear.
fn writeCommandStatusLine(ctx: *AskContext, call_id: []const u8, text: []const u8) !void {
    if (text.len == 0) return;
    const line = line: {
        const io = io_mod.getIo();
        ctx.pending_tool_progress_mutex.lockUncancelable(io);
        defer ctx.pending_tool_progress_mutex.unlock(io);
        const pending = findPendingToolProgressLocked(ctx, call_id) orelse return error.UnknownCall;
        const now_ms = io_mod.awakeMilliTimestamp();
        if (pending.status_shown_ms != 0 and now_ms - pending.status_shown_ms < command_status_min_interval_ms) return error.TooSoon;
        pending.status_shown_ms = now_ms;
        break :line if (pending.text) |label|
            try std.mem.concat(ctx.alloc, u8, &.{ label, " \u{00b7} ", text, "\n" })
        else
            try std.mem.concat(ctx.alloc, u8, &.{ "  ", text, "\n" });
    };
    defer mem_utils.free(ctx.alloc, line);
    const io = io_mod.getIo();
    ctx.command_output_mutex.lockUncancelable(io);
    defer ctx.command_output_mutex.unlock(io);
    // A command line still open ends first, so the status gets a line of its own.
    if (ctx.command_output_line_open) try ctx.writeStderr("\n");
    ctx.command_output_line_open = false;
    try ctx.writeStderr(line);
}

/// `{"type":"command_status","call_id":"...","text":"..."}` for a call the
/// stream has started. The text comes from the command, so it is cut as free
/// text, as the command's own output is in this mode.
fn emitCommandStatusEvent(ctx: *AskContext, call_id: []const u8, text: []const u8) !void {
    {
        const io = io_mod.getIo();
        ctx.pending_tool_progress_mutex.lockUncancelable(io);
        defer ctx.pending_tool_progress_mutex.unlock(io);
        const pending = findPendingToolProgressLocked(ctx, call_id) orelse return error.UnknownCall;
        if (!pending.stream_started) return error.UnknownCall;
    }
    const shown = try ask_tool_call_json.maskFreeText(ctx.alloc, text);
    defer mem_utils.free(ctx.alloc, shown);
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    try out.writer.writeAll("{\"type\":\"command_status\",\"call_id\":");
    try text_utils.writeJsonCompact(call_id, &out.writer);
    try out.writer.writeAll(",\"text\":");
    try text_utils.writeJsonCompact(shown, &out.writer);
    try out.writer.writeAll("}\n");
    try ctx.emitStreamEventLine(out.written());
}

/// Why a configured server isn't there, one `note:` line each, as `fx mcp
/// list` says it; then one line naming the project servers still waiting
/// for approval.
noinline fn reportUnapprovedMcpServers(ctx: *AskContext, h: *mcp_host.Host, launch_folder: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&arena);
    const aa = arena.allocator();
    for (try h.notesCopy(aa)) |note| {
        try ctx.writeStderr("note: ");
        try ctx.writeStderr(note);
        try ctx.writeStderr("\n");
    }
    var count: usize = 0;
    var first: []const u8 = "";
    for (h.runtime.servers()) |*s| {
        if (s.held != .waiting_for_approval) continue;
        try ctx.writeStderr(if (count > 0) ", " else "fx ask: skipped unapproved project MCP servers: ");
        // Printable: `loadHost` skips a server whose name isn't.
        try ctx.writeStderr(s.name);
        if (count == 0) first = s.name;
        count += 1;
    }
    if (count == 0) return;
    const cwd = launch_folder orelse (io_mod.realpathAlloc(aa, ".") catch null);
    const need_cd = cwd == null or !std.mem.eql(u8, cwd.?, ctx.workspace_root);
    if (need_cd and (!text_utils.isTerminalSafe(ctx.workspace_root) or ctx.workspace_root.len > 512)) return ctx.writeStderr(".\n");
    if (count == 1 and (!text_utils.isTerminalSafe(first) or first.len > 240)) return ctx.writeStderr(".\n");
    try ctx.writeStderr(". Approve with: ");
    if (need_cd) {
        try ctx.writeStderr(try mcp_verbs.commandLine(aa, "cd", &.{ctx.workspace_root}));
        try ctx.writeStderr(" && ");
    }
    try ctx.writeStderr(try mcp_verbs.commandLine(aa, "fx", &.{ "mcp", "approve", if (count == 1) first else "--all" }));
    try ctx.writeStderr("\n");
}

/// A question fx declined, as a warning in the transcript, where `fx ask` shows its other notices. The responder
/// exists only for a terminal, and a terminal has a presenter.
fn tellAskMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const presenter = ctx.presenter orelse return;
    presenter.pushNotice(.{ .topic = "mcp", .tone = .warning, .body = text }) catch |err| debug_trace.logf("mcp", "MCP declined-question notice not sent err={t}", .{err});
}

fn respondToAskMcpInput(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.terminalHungUp()) return error.TerminalHungUp;
    if (!ctx.mcp_elicitation_capabilities.any()) return error.McpInputRequired;
    return mcp_elicitation_interaction.respond(alloc, origin, required, .{
        .questioner = .{ .context = raw_ctx, .ask_fn = askTerminalMcpQuestion },
        .browser = .{ .context = raw_ctx, .open_fn = openAskMcpUrl },
        .capabilities = ctx.mcp_elicitation_capabilities,
    });
}

fn askTerminalMcpQuestion(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!?[][]u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return askTerminalMcpQuestionAnswers(ctx, alloc, entries, deadline_ms, lifecycle_cancel_flag) catch |err| {
        if (err == error.TerminalHungUp) ctx.noteTerminalHangUp(.mcp);
        return err;
    };
}

fn askTerminalMcpQuestionAnswers(
    ctx: *AskContext,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!?[][]u8 {
    if (!ctx.mcp_elicitation_capabilities.any()) return null;
    // Checked before the presentation draws, so a terminal that hung up gets none of its rows (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    if (ctx.deps.stdin_hung_up(ctx.deps.stdin_ctx)) {
        ctx.noteTerminalHangUp(.mcp);
        return error.TerminalHungUp;
    }
    const answers = try alloc.alloc([]u8, entries.len);
    var answered: usize = 0;
    var keep = false;
    var drop_reason: []const u8 = "error";
    defer if (!keep) {
        // Answers the user typed are dropped, so the trace names how many and why, never what (RULES.md D9).
        if (answered > 0) debug_trace.logf("cli_ask", "dropped mcp question answers count={d} reason={s}", .{ answered, drop_reason });
        for (answers[0..answered]) |answer| mem_utils.free(alloc, answer);
        mem_utils.free(alloc, answers);
    };
    // The person answers one prompt at a time, and stdin has one reader: a
    // command's approval prompt lets the presentation go while it waits, so
    // only this lock keeps a question from reading an answer meant for it,
    // also with no presentation. Taken before
    // the presentation's lock, as the approval prompt takes it, and given
    // back before the answers are freed.
    ctx.cli_prompt_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.cli_prompt_mutex.unlock(io_mod.getIo());
    // The prompt writes rows the presentation does not track, so the presentation
    // draws first and restarts below the prompt once the answers are read.
    if (ctx.presenter) |presenter| try presenter.beginOutsidePrompt();
    defer if (ctx.presenter) |presenter| presenter.endOutsidePrompt();
    ctx.gateStderr("", true) catch {};
    defer ctx.gateStderr("", false) catch {};
    const complete = readAskMcpAnswers(ctx, alloc, entries, answers, &answered, deadline_ms, lifecycle_cancel_flag) catch |err| {
        drop_reason = if (err == error.TerminalHungUp) "terminal_hung_up" else @errorName(err);
        // Set hang-up, stop presentation restarts, and cancel the parent turn
        // before the defer above runs `endOutsidePrompt()` and unlocks the mutex.
        if (err == error.TerminalHungUp) ctx.noteTerminalHangUp(.mcp);
        return err;
    };
    if (!complete) {
        drop_reason = "input_ended";
        return null;
    }
    keep = true;
    return answers;
}

/// Asks each entry on the terminal and stores its answer in `answers`. Returns false when the input ends with no answer.
fn readAskMcpAnswers(
    ctx: *AskContext,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    answers: [][]u8,
    answered: *usize,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!bool {
    // Another question, or a write to stdout, may have found the terminal gone while this one waited for the prompt.
    if (ctx.terminalHungUp()) return error.TerminalHungUp;
    for (entries) |entry| {
        // Checked before each prompt, so a terminal that hung up writes no prompt (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
        if (ctx.deps.stdin_hung_up(ctx.deps.stdin_ctx)) return error.TerminalHungUp;
        // A choice, such as yes or no, a confirm step, or opening a URL, is
        // made only by keys typed after it showed: what waits before it
        // shows is dropped, and a pasted line chooses nothing. A free-text
        // answer takes pasted text.
        const choice = entry.options.len > 0;
        if (choice and dropWaitingDecisionInput("before a choice").tainted) {
            // Nothing is chosen, as when input ends.
            debug_trace.logf("cli_ask", "choice answers nothing: input from a paste was still arriving", .{});
            try ctx.writeStderr("\nInput from a paste was still arriving, so nothing was chosen.\n");
            return false;
        }
        try ctx.writeStderr("\n");
        try writeServerText(ctx, alloc, entry.question, .lines);
        try ctx.writeStderr("\n");
        for (entry.options, 0..) |option, index| {
            var number_buffer: [32]u8 = undefined;
            const prefix = try std.mem.print(&number_buffer, "  {d}. ", .{index + 1});
            try ctx.writeStderr(prefix);
            // One line each, so a label cannot start a line that looks
            // like another option.
            try writeServerText(ctx, alloc, option.label, .one_line);
            if (option.description) |description| {
                try ctx.writeStderr(" — ");
                try writeServerText(ctx, alloc, description, .one_line);
            }
            try ctx.writeStderr("\n");
        }
        if (entry.options.len > 0) {
            try ctx.writeStderr("Choose a number or enter a value: ");
        } else {
            try ctx.writeStderr("Enter a value: ");
        }
        ctx.dispatchAttentionRequired(.question);
        const line = (try readAskTerminalLine(
            ctx,
            alloc,
            deadline_ms,
            lifecycle_cancel_flag,
        )) orelse {
            if (askAwakeMillis() >= deadline_ms) return error.McpInputTimedOut;
            return false;
        };
        defer mem_utils.free(alloc, line);
        const pasted = decision_line.feedTakenLine(&ask_presentation.paste_marks.fx_ask_stdin, line);
        // The rest of a paste, such as its end marker after the line's end,
        // is read now, so the tracker sees it before anything else reads
        // the terminal, and no later prompt takes it.
        const rest_dropped = if (pasted) dropWaitingDecisionInput("rest of a paste").text_bytes else 0;
        if (!choice and rest_dropped > 0) {
            // A free-text answer is one line: the rest of the paste would
            // answer the next question or decision, so it is dropped, and
            // the person is told (RULES D9). Never its bytes in the trace.
            debug_trace.logf("cli_ask", "free-text answer took the first line of a paste: rest_bytes={d} dropped", .{rest_dropped});
            try ctx.writeStderr("Only the first line of the paste was used.\n");
        }
        if (choice and pasted) {
            // The question ends with no answer, as when input ends: nothing
            // is chosen. Never its bytes: they may be a secret someone pasted.
            debug_trace.logf("cli_ask", "choice line came in a paste: bytes={d} answers nothing", .{line.len});
            return false;
        }
        answers[answered.*] = try mapTerminalAnswer(alloc, entry.submission, entry.options, ask_presentation.paste_marks.withoutMarkers(line));
        answered.* += 1;
    }
    return true;
}

/// Writes an MCP server's question text as the terminal shows it (RULES S8),
/// whatever the server's own checks left in it: `.one_line` shows a line
/// break as its escape too.
fn writeServerText(ctx: *AskContext, alloc: Allocator, raw: []const u8, shape: enum { lines, one_line }) !void {
    const text = switch (shape) {
        .lines => try alloc.print("{f}", .{text_utils.terminalSafeText(raw)}),
        .one_line => try alloc.print("{f}", .{text_utils.terminalSafeTextLine(raw)}),
    };
    defer mem_utils.free(alloc, text);
    try ctx.writeStderr(text);
}

fn mapTerminalAnswer(
    alloc: Allocator,
    submission: @FieldType(types.QuestionBatchEntry, "submission"),
    options: []const types.QuestionOption,
    line: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const ordinal = std.fmt.parseInt(usize, trimmed, 10) catch 0;
    if (submission == .choice) {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        if (ordinal > 0 and ordinal <= options.len) {
            try out.writer.print("{{\"option\":{d}}}", .{ordinal - 1});
        } else {
            try text_utils.writeJsonCompact(.{ .value = trimmed }, &out.writer);
        }
        return out.toOwnedSlice();
    }
    if (ordinal > 0 and ordinal <= options.len) return alloc.dupe(u8, options[ordinal - 1].label);
    for (options) |option| {
        if (std.mem.eql(u8, trimmed, option.label)) return alloc.dupe(u8, option.label);
    }
    return alloc.dupe(u8, trimmed);
}

fn openAskMcpUrl(_: ?*anyopaque, alloc: Allocator, url: []const u8) anyerror!bool {
    return url_opener.native_opener.open(alloc, url);
}

const AskReadEvent = union(enum) {
    line: anyerror![]u8,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

/// Ends a terminal question's watch when the run is cancelled or the question's
/// deadline passes. See `select_watch` for why the reader stops it instead of
/// cancelling it.
const AskReadCondition = struct {
    ctx: *AskContext,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),

    pub fn cancelled(condition: AskReadCondition) bool {
        if (condition.ctx.cancelFlag().load(.acquire)) return true;
        const flag = condition.lifecycle_cancel_flag orelse return false;
        return flag.load(.acquire);
    }

    pub fn expired(condition: AskReadCondition, _: std.Io) bool {
        return askAwakeMillis() >= condition.deadline_ms;
    }
};

const AskReadWatch = select_watch.Watch(AskReadCondition);

fn readAskTerminalLine(
    ctx: *AskContext,
    alloc: Allocator,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) !?[]u8 {
    const Cleanup = struct {
        fn drain(result_alloc: Allocator, select: *std.Io.Select(AskReadEvent), watch: *AskReadWatch) void {
            watch.stop(select.io);
            while (select.cancel()) |item| switch (item) {
                .line => |line_result| {
                    const line = line_result catch continue;
                    mem_utils.free(result_alloc, line);
                },
                .watch => {},
            };
        }
    };

    var watch: AskReadWatch = .{};
    var select_buffer: [2]AskReadEvent = undefined;
    var select: std.Io.Select(AskReadEvent) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.watch, AskReadWatch.run, .{ &watch, select.io, AskReadCondition{
        .ctx = ctx,
        .deadline_ms = deadline_ms,
        .lifecycle_cancel_flag = lifecycle_cancel_flag,
    } });
    select.concurrent(.line, readAskStdinLine, .{ ctx.deps.read_stdin_line, ctx.deps.stdin_ctx, alloc }) catch |err| {
        watch.finish(&select);
        return err;
    };
    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select, &watch);
        return err;
    };
    return switch (event) {
        .line => |line_result| result: {
            watch.finish(&select);
            break :result try askLineFromResult(line_result);
        },
        // The stdin read cannot be stopped any other way, so it is cancelled.
        .watch => result: {
            Cleanup.drain(alloc, &select, &watch);
            break :result null;
        },
    };
}

fn readAskStdinLine(read: ReadStdinLineFn, stdin_ctx: ?*anyopaque, alloc: Allocator) anyerror![]u8 {
    return read(stdin_ctx, alloc);
}

fn readOwnedStdinLine(_: ?*anyopaque, alloc: Allocator) anyerror![]u8 {
    return readOwnedLine(alloc, std.Io.File.stdin());
}

fn readOwnedLine(alloc: Allocator, file: std.Io.File) anyerror![]u8 {
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io_mod.getIo(), &read_buffer);
    const line = try takeLineThroughTracker(&reader, file.handle);
    const text = line orelse {
        if (terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
        return error.EndOfStream;
    };
    return alloc.dupe(u8, text);
}

fn askLineFromResult(line_result: anyerror![]u8) anyerror!?[]u8 {
    const line = line_result catch |err| {
        if (err == error.TerminalHungUp) return err;
        return null;
    };
    return line;
}

fn askAwakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

fn resolveAskSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    const active_id = if (ctx.v2) |v2| v2.id() else return error.HostAuthorityUnavailable;
    if (!std.mem.eql(u8, active_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    const integrations = if (ctx.mcp_host) |h|
        h.catalog.snapshotToolNames(alloc)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| mem_utils.free(alloc, name);
        mem_utils.free(alloc, owned_integrations);
    }
    var mcp_view = if (ctx.mcp_host) |h|
        try h.catalog.snapshotAccessView(alloc, root_id, root_id)
    else
        null;
    defer if (mcp_view) |*view| view.deinit(alloc);
    var permission_state = ctx.session.snapshotPermissionState(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HostAuthorityUnavailable,
    };
    defer permission_state.deinit(alloc);
    return subagent_tool_host.captureHostAuthorityWithMcpView(
        alloc,
        .{
            .tool_set = ctx.deps.tool_set,
            .mode = .{
                .active = .{
                    .registry = ctx.cfg.mode_registry,
                    .id = ctx.mode_id,
                },
            },
        },
        owned_integrations,
        ctx.permission_rules,
        &.{},
        permission_state,
        if (mcp_view) |*view| view else null,
    );
}

/// What was wrong with an `fx ask` command line, for its error message.
const AskUsageProblem = union(enum) {
    none,
    flag: cli_flags.Failure,
    invalid_value: struct {
        flag: []const u8,
        value: []const u8,
        /// `agent_run_flags.valueRule` of an agent-run flag.
        rule: ?[]const u8 = null,
    },
    config: cli_config.OverrideProblem,
    resume_folder: []const u8,
};

const AskFlag = enum {
    config,
    permission_mode,
    ask,
    auto,
    full_access,
    yolo,
    provider,
    model,
    effort,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,
    provider_order,
    provider_strict,
    no_provider_strict,
    image,
    system,
    json,
    stream_events,
    quiet,
    prompt_permissions,
    timeout,
    no_save,
    no_color,
    @"resume",
    resume_id,
};

const ask_flag_ids = cli_flags.idTable(AskFlag, builtin_commands.ask_options);

/// Parses `fx ask` arguments. On `error.InvalidAskArgs`, `problem` says why;
/// its slices borrow from `args`. When a flag repeats or conflicts with
/// another, the last one wins.
fn parseAskOptions(alloc: Allocator, args: []const [:0]const u8, stdin: std.Io.File, agent_is_fx: bool, problem: *AskUsageProblem) !AskOptions {
    var opts: AskOptions = .{ .prompt = &.{} };
    errdefer opts.deinit(alloc);

    var prompt_parts: std.ArrayList([]const u8) = .empty;
    defer prompt_parts.deinit(alloc);

    var parser = cli_flags.Parser.init(builtin_commands.ask_options, args);
    while (parser.next() catch {
        problem.* = .{ .flag = parser.failure.? };
        return error.InvalidAskArgs;
    }) |item| {
        const match = switch (item) {
            .positional => |text| {
                try prompt_parts.append(alloc, text);
                continue;
            },
            .option => |option| option,
        };
        const value = match.value orelse "";
        const id = ask_flag_ids[match.index].?;
        if (agent_run_flags.fromId(id)) |flag| {
            opts.agent.apply(alloc, flag, value) catch |err| switch (err) {
                error.InvalidAgentRunValue => return invalidAskValue(problem, match, value, agent_run_flags.valueRule(flag)),
                else => |other| return other,
            };
            continue;
        }
        switch (id) {
            .permission_mode, .ask, .auto, .full_access, .yolo, .provider, .model, .effort, .fast, .no_fast, .ultrafast, .no_ultrafast, .provider_order, .provider_strict, .no_provider_strict => unreachable,
            .image => try opts.image_paths.append(alloc, try alloc.dupe(u8, value)),
            .system => {
                const owned_prompt = try alloc.dupe(u8, value);
                if (opts.system_prompt_override) |old| mem_utils.free(alloc, old);
                opts.system_prompt_override = owned_prompt;
            },
            .json => {
                opts.json_output = true;
                opts.stream_events = false;
            },
            .stream_events => {
                opts.stream_events = true;
                opts.json_output = false;
            },
            .quiet => opts.quiet = true,
            .prompt_permissions => opts.prompt_permissions = true,
            .timeout => opts.timeout_ms = parseTimeoutMs(value) orelse
                return invalidAskValue(problem, match, value, null),
            .no_save => opts.no_save = true,
            .no_color => opts.no_color = true,
            .@"resume" => {
                const target = std.mem.trim(u8, value, " \t\r\n");
                if (target.len == 0) return invalidAskValue(problem, match, value, null);
                const next = try parseAskResumeTarget(alloc, problem, target);
                if (opts.resume_target) |*previous| freeAskResumeTarget(alloc, previous);
                opts.resume_target = next;
            },
            // The parser rejects removed spellings before they get here.
            .resume_id => unreachable,
            .config => {
                var override_problem: cli_config.OverrideProblem = .none;
                const override = cli_config.parseOverride(value, agent_is_fx, &override_problem) catch {
                    problem.* = .{ .config = override_problem };
                    return error.InvalidAskArgs;
                };
                try opts.settings_overrides.append(alloc, override);
                opts.older_config_words.merge(cli_config.olderWordOf(override.key, value[std.mem.findScalar(u8, value, '=').? + 1 ..]));
            },
        }
    }

    if (prompt_parts.items.len > 0) {
        opts.prompt = try joinPromptSlices(alloc, prompt_parts.items);
    } else {
        opts.prompt = try readPromptFromStdinSource(alloc, stdin);
    }
    if (!text_utils.isModelSafeText(opts.prompt)) return error.InvalidPromptText;
    if (opts.no_save and opts.resume_target != null) return error.NoSaveResumeConflict;

    return opts;
}

fn writeAskUsageProblem(alloc: Allocator, deps: RunDeps, problem: AskUsageProblem) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    switch (problem) {
        .none => return,
        .flag => |failure| {
            try out.writer.writeAll("fx ask: ");
            try failure.write(&out.writer);
            try flag_placement.writeLaunchFlagHint(&out.writer, "ask", failure);
        },
        .invalid_value => |bad| if (bad.rule) |rule|
            try out.writer.print("fx ask: {s}", .{rule})
        else
            try out.writer.print("fx ask: invalid value for {s}: {f}", .{ bad.flag, text_utils.terminalSafe(bad.value) }),
        .config => |bad| {
            const message = try cli_config.formatOverrideProblem(alloc, bad);
            defer mem_utils.free(alloc, message);
            try out.writer.print("fx ask: {s}", .{message});
        },
        .resume_folder => |folder| try out.writer.print("fx ask: {f} is not a session folder in this profile", .{text_utils.terminalSafe(folder)}),
    }
    try out.writer.writeByte('\n');
    try deps.write_stderr(deps.stderr_ctx, out.written());
}

/// The resume target `fx ask --resume` names. A folder becomes the ID of the
/// session it holds, and any other value is an ID. The caller owns an ID.
fn parseAskResumeTarget(alloc: Allocator, problem: *AskUsageProblem, target: []const u8) !ResumeTarget {
    if (std.mem.eql(u8, target, "last")) return .last;
    if (!std.mem.startsWith(u8, target, "/")) return .{ .id = try alloc.dupe(u8, target) };
    const id = session_adapter.sessionIdFromProfileFolder(alloc, io_mod.homeDir(), target) catch |err| switch (err) {
        error.NotSessionFolder => {
            problem.* = .{ .resume_folder = target };
            return error.InvalidAskArgs;
        },
        error.OutOfMemory => return err,
    };
    return .{ .id = id };
}

fn freeAskResumeTarget(alloc: Allocator, target: *ResumeTarget) void {
    switch (target.*) {
        .last => {},
        .id => |id| mem_utils.free(alloc, id),
    }
}

fn invalidAskValue(problem: *AskUsageProblem, match: cli_flags.Match, value: []const u8, rule: ?[]const u8) error{InvalidAskArgs} {
    problem.* = .{ .invalid_value = .{
        .flag = cli_flags.flagName(builtin_commands.ask_options.flag(match.index)),
        .value = value,
        .rule = rule,
    } };
    return error.InvalidAskArgs;
}

fn emitHeadlessYoloWarning(alloc: Allocator, options: RunOptions) !void {
    if (options.color_enabled and options.deps.stderr_is_tty(options.deps.stderr_ctx)) {
        try options.deps.write_stderr(
            options.deps.stderr_ctx,
            "\x1b[38;5;252m" ++ permissions.yolo_warning_text ++ "\x1b[0m\n",
        );
    } else {
        try options.deps.write_stderr(options.deps.stderr_ctx, permissions.yolo_warning_text ++ "\n");
    }

    var attempt = options.deps.persist_yolo_acknowledgment(alloc);
    defer attempt.deinit(alloc);
    switch (attempt) {
        .outcome => {},
        .failure => |failure| {
            var message: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinit_writer_allocating(&message);
            try message.writer.print(
                "fx ask: failed to save full access acknowledgment: {s}\n",
                .{@errorName(failure.err)},
            );
            try options.deps.write_stderr(options.deps.stderr_ctx, message.written());
        },
    }
}

fn persistYoloAcknowledgmentDefault(alloc: Allocator) config_runtime.CommitAttempt {
    return config_runtime.attemptUserPreferences(
        alloc,
        .{ .yolo_acknowledged = true },
    );
}

const ParseErrorMode = enum { text, json, stream_events };

fn parseErrorModeFromArgs(args: []const [:0]const u8) ParseErrorMode {
    var mode: ParseErrorMode = .text;
    var parser = cli_flags.Parser.init(builtin_commands.ask_options, args);
    while (true) {
        const item = (parser.next() catch continue) orelse break;
        const match = switch (item) {
            .positional => continue,
            .option => |option| option,
        };
        const id = ask_flag_ids[match.index] orelse continue;
        switch (id) {
            .json => mode = .json,
            .stream_events => mode = .stream_events,
            else => {},
        }
    }
    return mode;
}

fn parseTimeoutMs(raw: []const u8) ?usize {
    const seconds = std.fmt.parseInt(usize, raw, 10) catch return null;
    return std.math.mul(usize, seconds, std.time.ms_per_s) catch null;
}

fn joinPromptSlices(alloc: Allocator, args: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    for (args, 0..) |arg, idx| {
        if (idx > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return try out.toOwnedSlice();
}

fn readPromptFromStdinSource(alloc: Allocator, stdin: std.Io.File) ![]u8 {
    return readPromptFromStdinSourceWithLimit(alloc, stdin, stdin_prompt_resource_byte_limit);
}

fn readPromptFromStdinSourceWithLimit(
    alloc: Allocator,
    stdin: std.Io.File,
    resource_byte_limit: usize,
) ![]u8 {
    if (terminal_hangup.terminalHungUp(stdin.handle)) return error.TerminalHungUp;
    if (try stdin.isTty(io_mod.getIo())) return error.MissingPrompt;
    const input = try readPromptFromFile(alloc, stdin, resource_byte_limit);
    errdefer mem_utils.free(alloc, input);

    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return error.MissingPrompt;
    if (trimmed.len == input.len) return input;

    const owned = try alloc.dupe(u8, trimmed);
    mem_utils.free(alloc, input);
    return owned;
}

fn readPromptFromFile(alloc: Allocator, file: std.Io.File, resource_byte_limit: usize) ![]u8 {
    const detection_limit = std.math.add(usize, resource_byte_limit, 1) catch
        return error.PromptResourceLimitExceeded;
    var prompt_file = file;
    var reader_err: ?anyerror = null;
    const input = io_mod.readFileToEndWithReaderErr(alloc, &prompt_file, detection_limit, &reader_err) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.PromptResourceLimitExceeded,
        else => {
            if (terminal_hangup.lineReadGone(file.handle, error.ReadFailed, reader_err)) return error.TerminalHungUp;
            return error.PromptInputReadFailed;
        },
    };
    if (input.len == 0 and terminal_hangup.terminalInputGone(file.handle)) {
        mem_utils.free(alloc, input);
        return error.TerminalHungUp;
    }
    return input;
}

fn renderTurnStartEventJson(
    alloc: Allocator,
    session_id: []const u8,
    model: []const u8,
    provider: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    try out.writer.writeAll("{\"type\":\"turn_start\",\"session_id\":");
    try text_utils.writeJsonCompact(session_id, &out.writer);
    try out.writer.writeAll(",\"model\":");
    try text_utils.writeJsonCompact(model, &out.writer);
    try out.writer.writeAll(",\"provider\":");
    try text_utils.writeJsonCompact(provider, &out.writer);
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

const ToolStartEvent = struct {
    call_id: []const u8,
    name: []const u8,
    target: []const u8,
    /// The JSON text of `arguments`, or null when fx has none for the call.
    arguments_json: ?[]const u8,
    started_ms: i64,
};

fn renderToolStartEventJson(alloc: Allocator, event: ToolStartEvent) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    try out.writer.writeAll("{\"type\":\"tool_start\",\"call_id\":");
    try text_utils.writeJsonCompact(event.call_id, &out.writer);
    try out.writer.writeAll(",\"name\":");
    try text_utils.writeJsonCompact(event.name, &out.writer);
    try out.writer.writeAll(",\"target\":");
    try text_utils.writeJsonCompact(event.target, &out.writer);
    try out.writer.writeAll(",\"arguments\":");
    try out.writer.writeAll(event.arguments_json orelse "null");
    try ask_tool_call_json.writeTimeField(&out.writer, "started_at", event.started_ms);
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

const ToolEndEvent = struct {
    call_id: []const u8,
    name: []const u8,
    status: []const u8,
    err_text: ?[]const u8,
    times: ask_tool_call_json.CallTimes,
};

fn renderToolEndEventJson(alloc: Allocator, event: ToolEndEvent) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    try out.writer.writeAll("{\"type\":\"tool_end\",\"call_id\":");
    try text_utils.writeJsonCompact(event.call_id, &out.writer);
    try out.writer.writeAll(",\"name\":");
    try text_utils.writeJsonCompact(event.name, &out.writer);
    try out.writer.writeAll(",\"status\":");
    try text_utils.writeJsonCompact(event.status, &out.writer);
    if (event.err_text) |text| {
        // An error can name the call's command, which is free text.
        const shown = try ask_tool_call_json.maskFreeText(alloc, text);
        defer mem_utils.free(alloc, shown);
        try out.writer.writeAll(",\"error\":");
        try text_utils.writeJsonCompact(shown, &out.writer);
    }
    try ask_tool_call_json.writeTimeField(&out.writer, "ended_at", event.times.ended_ms);
    try out.writer.print(",\"duration_ms\":{d}", .{event.times.durationMs()});
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn renderResultObject(alloc: Allocator, result: PromptRunResult, stream_events: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);

    try out.writer.writeAll(if (stream_events) "{\"type\":\"result\"," else "{");
    try writeFinalJsonFields(&out.writer, result);
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn writeFinalJsonFields(writer: *std.Io.Writer, result: PromptRunResult) !void {
    try writer.writeAll("\"output\":");
    try text_utils.writeJsonCompact(result.assistant_output, writer);
    try writer.writeAll(",\"final_output\":");
    try text_utils.writeJsonCompact(result.final_output, writer);
    try writer.print(",\"exit_code\":{d}", .{result.exit_code});
    try writer.writeAll(",\"model\":");
    try text_utils.writeJsonCompact(result.model, writer);
    if (result.served_model.len > 0) {
        try writer.writeAll(",\"served_model\":");
        try text_utils.writeJsonCompact(result.served_model, writer);
    }
    try writer.writeAll(",\"resolved_provider\":");
    if (result.resolved_provider.len > 0) {
        try text_utils.writeJsonCompact(result.resolved_provider, writer);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"session_id\":");
    try text_utils.writeJsonCompact(result.session_id, writer);
    try writer.print(",\"steps\":{d}", .{result.step_count});
    try writer.writeAll(",\"tool_calls\":[");
    for (result.tool_calls, 0..) |tc, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(tc.name, writer);
        try writer.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(tc.status, writer);
        try writer.writeAll(",\"call_id\":");
        try text_utils.writeJsonCompact(tc.call_id, writer);
        try writer.writeAll(",\"arguments\":");
        try writer.writeAll(tc.arguments_json orelse "null");
        if (tc.times) |times| try ask_tool_call_json.writeTimes(writer, times);
        if (tc.result_preview) |preview| {
            try writer.writeAll(",\"result\":");
            try preview.writeJson(writer);
        }
        if (tc.action) |action| {
            try writer.writeAll(",\"action\":");
            try text_utils.writeJsonCompact(@tagName(action), writer);
        }
        if (tc.error_category) |category| {
            try writer.writeAll(",\"error\":{\"category\":");
            try text_utils.writeJsonCompact(@tagName(category), writer);
            try writer.writeAll(",\"code\":");
            try text_utils.writeJsonCompact(
                tc.error_code orelse "tool_failed",
                writer,
            );
            try writer.writeByte('}');
        }
        if (tc.command_result_json) |json| {
            try writer.writeAll(",\"command_result\":");
            try writer.writeAll(json);
        }
        if (tc.ask_question_text) |text| {
            try writer.writeAll(",\"question\":");
            try text_utils.writeJsonCompact(text, writer);
        }
        if (tc.web_search_completion) |completion| {
            try writer.print(",\"web_search\":{{\"searches\":{d},\"duration_ms\":{d}}}", .{ completion.searches, completion.duration_ms });
        }
        if (tc.web_fetch_completion) |completion| {
            try writer.writeAll(",\"web_fetch\":{\"url\":");
            try text_utils.writeJsonCompact(completion.url(), writer);
            try writer.print(",\"bytes\":{d},\"status\":{d},\"duration_ms\":{d},\"cache_hit\":{s},\"artifact\":\"{s}\"}}", .{
                completion.bytes,
                completion.status,
                completion.duration_ms,
                if (completion.cache_hit) "true" else "false",
                @tagName(completion.artifact_state),
            });
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("],\"usage\":");
    try writeUsageJson(writer, result.usage);
    // Present only when a subagent did work, so a run without one prints the
    // same JSON as before the field existed. `name` is null only for a child
    // saved with no name (see `usage_ledger.Entry`).
    if (result.subagents.len > 0) {
        try writer.writeAll(",\"subagents\":[");
        for (result.subagents, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            if (entry.name) |name| {
                try text_utils.writeJsonCompact(name, writer);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"id\":");
            try text_utils.writeJsonCompact(entry.id, writer);
            try writer.writeAll(",\"usage\":");
            try writeUsageJson(writer, entry.usage);
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
    }
    var fb_buf: [64]u8 = undefined;
    if (recovery_policy.refusalFallbackNotice(&fb_buf, result.refusal_fallback)) |fb_text| {
        try writer.writeAll(",\"model_fallback\":");
        try text_utils.writeJsonCompact(fb_text, writer);
    }
    if (result.error_code) |error_code| {
        try writer.writeAll(",\"error\":");
        try text_utils.writeJsonCompact(error_code, writer);
    }
    if (result.auth_failure) |failure| {
        try writer.writeAll(",\"auth_failure\":");
        try failure.writeJson(writer);
    }
    if (result.recovery) |recovery| {
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        try writer.writeAll(",\"recovery\":");
        try recovery.report(&label_buf).writeJson(writer);
    }
    if (result.isPartial()) {
        try writer.writeAll(",\"partial\":true");
    }
    // `notices` is always present, so a script reads what a person saw on stderr.
    try writer.writeAll(",\"notices\":[");
    for (result.notices, 0..) |notice, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"topic\":");
        try text_utils.writeJsonCompact(notice.topic, writer);
        try writer.writeAll(",\"tone\":");
        try text_utils.writeJsonCompact(notice.tone, writer);
        try writer.writeAll(",\"text\":");
        try text_utils.writeJsonCompact(notice.text, writer);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
    if (result.notices_dropped > 0) {
        try writer.print(",\"notices_dropped\":{d}", .{result.notices_dropped});
    }
}

/// The `usage` object of the result and of each of its `subagents`: one shape,
/// so a count reads the same wherever it sits.
fn writeUsageJson(writer: *std.Io.Writer, usage: types.Usage) !void {
    try writer.writeAll("{\"input_tokens\":");
    try text_utils.writeJsonCompact(usage.input_tokens, writer);
    try writer.writeAll(",\"output_tokens\":");
    try text_utils.writeJsonCompact(usage.output_tokens, writer);
    // Present only when the provider reports caching, so a missing count
    // never reads as zero cached tokens.
    if (usage.cache_read_tokens) |tokens| try writer.print(",\"cache_read_tokens\":{d}", .{tokens});
    if (usage.cache_write_tokens) |tokens| try writer.print(",\"cache_write_tokens\":{d}", .{tokens});
    try writer.writeAll("}");
}

fn toCorePermissionMode(mode: anytype) PermissionMode {
    return switch (mode) {
        .ask => .ask,
        .auto => .auto,
        .yolo => .yolo,
    };
}

fn takeCorePermissionRules(_: Allocator, startup: *startup_state.StartupState) !types.PermissionRuleSet {
    return startup.takePermissionRules();
}

/// Theme selection mirrors the interactive bootstrap: FX_THEME wins over the
/// settings "theme" key. light/dark pin the builtin variant immediately; a
/// named theme records its source so the presentation layer can resolve it
/// once terminal detection picks the variant.
fn applyAskThemeChoice(settings_theme: ?[]const u8) void {
    switch (themes.configured(settings_theme).value) {
        inline .light, .dark => |_, tag| {
            shared_theme.setSource(null, if (tag == .light) .light else .dark);
            ui_render.initTheme(tag == .light, null);
        },
        .off => {
            shared_theme.setSource(null, .off);
            ui_render.applyTheme(shared_theme.off(false), null);
        },
        .named => |name| shared_theme.setSource(name, .none),
        .fx => {},
    }
}

fn loadStartupStateDefault(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
) !startup_state.StartupState {
    // A credential the Keychain holds is read beside the setup
    // (`runPromptInternal`).
    return startup_state.loadStartupStateLeavingKeychainRead(
        alloc,
        transport,
        secret_store,
        default_model,
        default_agent_step_limit,
        .local,
        provider_override,
        model_override,
        settings_overrides,
    );
}

fn initializeSessionStoresDefault(ctx: *AskContext) !void {
    try ctx.initializeSessionStores();
}

fn testInitializeSessionStoresOneOffDenied(_: *AskContext) !void {
    return error.OneOffSessionNotResumable;
}

fn processQueuedPromptDefault(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, config: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    return agent_runtime.processAgentPrompt(agent, deps, semantic_presentation, lifecycle, config, job);
}

fn promptRealPermissionApproval(
    _: ?*anyopaque,
    alloc: Allocator,
    stderr_ctx: ?*anyopaque,
    write_stderr: WriteFn,
    request: permission_request.PermissionRequest,
    review: ?*const diff_mod.FileReview,
    attention_ctx: ?*anyopaque,
    notify_attention: NotifyAttentionFn,
    cancel: ?PromptCancel,
) !PermissionApprovalPromptResult {
    const zio = io_mod.getIo();
    const stdin_tty = std.Io.File.stdin().isTty(zio) catch false;
    if (terminal_hangup.terminalHungUp(std.Io.File.stdin().handle)) return error.TerminalHungUp;
    if (!stdin_tty) return .unavailable;
    // A command's request ends at its own cancel or the run's. The turn's
    // own prompt, with no cancel of its own, ends at fx ask's Ctrl+C, at once
    // (RULES P2): a blocking read would start again after the signal. It is also
    // the way out of a paste whose end marker never comes.
    const stop: ?PromptCancel = cancel orelse if (ctrlCFlag()) |flag| PromptCancel{ .run = flag } else null;
    if (stop) |ends| if (ends.isSet()) return error.Cancelled;

    // Only keys typed after the prompt showed approve: what waits now came
    // before it.
    const before = dropWaitingDecisionInput("before the approval prompt");
    try writeCliPermissionPrompt(alloc, stderr_ctx, write_stderr, &request, review, stop);
    if (before.tainted) {
        debug_trace.logf("cli_ask", "approval counts as no: input from a paste was still arriving", .{});
        try write_stderr(stderr_ctx, "\n" ++ tainted_decision_notice);
        return .deny;
    }
    notify_attention(attention_ctx);

    var read_buf: [256]u8 = undefined;
    const read = if (stop) |ends| readApprovalLineUntil(&read_buf, ends) else readApprovalLine(&read_buf);
    const line = read catch |err| switch (err) {
        error.TerminalHungUp => return err,
        error.Cancelled => {
            // Ends the prompt's line, so what fx writes next starts on its own.
            write_stderr(stderr_ctx, "\n") catch {};
            return err;
        },
        else => return .deny,
    };
    const answer = std.mem.trim(u8, line orelse "", " \t\r\n");
    if (answer.len == 1 and (answer[0] == 'y' or answer[0] == 'Y')) return .approve;
    return .deny;
}

const max_prompt_diff_rows: usize = 100;

const WriteFnWriter = struct {
    ctx: ?*anyopaque,
    write_fn: WriteFn,
    cancel: ?PromptCancel = null,
    err: ?anyerror = null,
    interface: std.Io.Writer,

    noinline fn emit(self: *WriteFnWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.cancel) |s| if (s.isSet()) {
            self.err = error.Cancelled;
            return error.WriteFailed;
        };
        if (bytes.len == 0) return;
        self.write_fn(self.ctx, bytes) catch |e| {
            self.err = e;
            return error.WriteFailed;
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        return drainEmittingWriter(WriteFnWriter, emit, w, data, splat);
    }
};

pub fn drainEmittingWriter(
    comptime WriterType: type,
    comptime emit_fn: anytype,
    w: *std.Io.Writer,
    data: []const []const u8,
    splat: usize,
) std.Io.Writer.Error!usize {
    const self: *WriterType = @alignCast(@fieldParentPtr("interface", w));
    // A stream that failed drops what it could not write, so the next write starts from an empty buffer.
    const buffered = w.buffered();
    w.end = 0;
    try emit_fn(self, buffered);
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |d| {
        try emit_fn(self, d);
        n += d.len;
    }
    const last = data[data.len - 1];
    if (last.len > 0) for (0..splat) |_| try emit_fn(self, last);
    return n + last.len * splat;
}

noinline fn writeSafeField(w: *std.Io.Writer, pre: []const u8, raw: []const u8, nl: bool) std.Io.Writer.Error!void {
    try w.writeAll(pre);
    try text_utils.terminalSafe(raw).format(w);
    if (nl) try w.writeByte('\n');
}

noinline fn writeCount(w: *std.Io.Writer, pre: []const u8, n: usize, post: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(pre);
    try w.printInt(n, 10, .lower, .{});
    try w.writeAll(post);
}

noinline fn writeCliPermissionPrompt(
    alloc: Allocator,
    stderr_ctx: ?*anyopaque,
    write_stderr: WriteFn,
    request: *const permission_request.PermissionRequest,
    review: ?*const diff_mod.FileReview,
    cancel: ?PromptCancel,
) !void {
    var buf: [512]u8 = undefined;
    var sink: WriteFnWriter = .{
        .ctx = stderr_ctx,
        .write_fn = write_stderr,
        .cancel = cancel,
        .interface = .{ .vtable = &.{ .drain = WriteFnWriter.drain }, .buffer = &buf },
    };
    formatCliPermissionPrompt(alloc, &sink.interface, request, review) catch |e| return sink.err orelse e;
    sink.interface.flush() catch return sink.err orelse error.WriteFailed;
}

noinline fn formatCliPermissionPrompt(
    alloc: Allocator,
    w: *std.Io.Writer,
    request: *const permission_request.PermissionRequest,
    review: ?*const diff_mod.FileReview,
) !void {
    var mask_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&mask_arena_state);
    const mask_arena = mask_arena_state.allocator();

    try w.writeAll("fx wants to run:\n");
    const base_label = permission_request.labelWithoutRiskNote(request.label, request.risk_note);
    if (request.file) |file| {
        try writeSafeField(w, switch (file.kind) {
            .write => "  write_file ",
            .edit => "  edit_file ",
        }, file.preview.path, false);
        switch (file.intent) {
            .equality_disclosure => try w.writeAll(" (reveals whether file matches)\n"),
            .mutation => {
                try writeCount(w, " (+", if (review) |r| r.additions else file.preview.additions, " -");
                try writeCount(w, "", if (review) |r| r.deletions else file.preview.deletions, ")\n");
            },
        }
        switch (file.scope) {
            .workspace_files => try w.writeAll("  scope: workspace\n"),
            .external_tree => |root| try writeSafeField(w, "  scope: outside workspace: ", root, true),
        }
        const vp = if (review) |r| try r.viewport(alloc, 0, max_prompt_diff_rows) else null;
        defer if (vp) |v| v.deinit(alloc);
        var rem: usize = diff_mod.max_encoded_preview_bytes;
        var cut = false;
        var shown_rows: usize = 0;
        const total_rows = if (vp) |v| v.total_rows else file.preview.lines.len;
        const line_count = if (vp) |v| v.lines.len else file.preview.lines.len;
        for (0..line_count) |i| {
            if (rem <= 5) break;
            const row: diff_mod.ReviewLine = if (vp) |v|
                v.lines[i]
            else
                .{ .op = file.preview.lines[i].op, .text = file.preview.lines[i].text };
            var elision_buf: [48]u8 = undefined;
            const body = if (row.op == .elision and row.elision_count > 0) blk: {
                var fb = std.Io.Writer.fixed(&elision_buf);
                writeCount(&fb, "... ", row.elision_count, " unchanged lines") catch break :blk "...";
                break :blk fb.buffered();
            } else try url_reader.maskForDisplay(mask_arena, row.text);
            var enc = try text_utils.encodeTerminalSafe(alloc, body, @min(diff_mod.max_encoded_line_bytes, rem - 5));
            defer enc.deinit(alloc);
            const prefix: []const u8 = switch (row.op) {
                .addition => "  + ",
                .deletion => "  - ",
                .context, .elision, .notice => "    ",
            };
            try w.writeAll(prefix);
            try w.writeAll(enc.bytes);
            try w.writeByte('\n');
            rem -= 5 + enc.bytes.len;
            shown_rows += 1;
            if (enc.truncated) cut = true;
        }
        if (total_rows > shown_rows and (review != null or !file.preview.truncated)) {
            try writeCount(w, "  ... (", total_rows - shown_rows, " more diff lines omitted)\n");
        }
        if (cut or (review == null and file.preview.truncated)) {
            try w.writeAll("  ... (diff truncated)\n");
        }
    } else if (request.command) |command| {
        if (!std.mem.startsWith(u8, base_label, "shell.run ") and !std.mem.eql(u8, base_label, command)) {
            try writeSafeField(w, "  ", base_label, true);
        }
        var rest = command;
        if (command_environment.hasApprovalEnvironmentLine(command)) {
            const nl = std.mem.findScalar(u8, command, '\n').?;
            var header: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinit_writer_allocating(&header);
            command_environment.writeApprovalDisplay(&header.writer, command[0 .. nl + 1]) catch return error.OutOfMemory;
            try writeSafeField(w, "  | ", std.mem.trimEnd(u8, header.written(), "\n"), true);
            rest = command[nl + 1 ..];
        }
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rest, "\n"), '\n');
        while (lines.next()) |line| try writeSafeField(w, "  | ", line, true);
    } else try writeSafeField(w, "  ", base_label, true);
    if (request.tool_arguments_preview) |args| if (args.len > 0) {
        const redacted = try execution_memory.redactToolArgumentsJson(mask_arena, "", args);
        try writeSafeField(w, "  args: ", redacted, true);
        if (args.len >= permission_request.max_tool_arguments_preview_bytes - 8 and
            std.mem.endsWith(u8, args, "...")) try w.writeAll("  ... (truncated)\n");
    };
    if (request.risk_note) |note| if (note.len > 0) try writeSafeField(w, "  risk: ", note, true);
    if (request.explanation) |why| if (why.len > 0) try writeSafeField(w, "  reason: ", why, true);
    try w.writeAll("\nApprove? [y/N] ");
}

/// One answer line from stdin, in `buffer`; null at the end of input.
fn readApprovalLine(buffer: []u8) anyerror!?[]const u8 {
    return readApprovalLineFrom(std.posix.STDIN_FILENO, buffer);
}

/// `readApprovalLine` from fx ask's input `fd`.
pub fn readApprovalLineFrom(fd: std.posix.fd_t, buffer: []u8) anyerror!?[]const u8 {
    const input: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    var reader = input.reader(io_mod.getIo(), buffer);
    const line = try takeLineThroughTracker(&reader, fd);
    if (line == null and terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
    if (line) |answer| if (decision_line.feedTakenLine(&ask_presentation.paste_marks.fx_ask_stdin, answer)) {
        // A paste never approves by itself: the line counts as the default
        // "N". Never its bytes: they may be a secret someone pasted.
        debug_trace.logf("cli_ask", "approval line came in a paste: bytes={d} counts as no", .{answer.len});
        _ = dropWaitingDecisionInputFrom(fd, "rest of a paste");
        return "";
    };
    return line;
}

/// One line from `reader`, through fx ask's paste tracker
/// (`decision_line.takeLine`).
/// Whether it left a line open goes to `fx_ask_line_open`, for fx ask's end.
fn takeLineThroughTracker(reader: *std.Io.File.Reader, fd: std.posix.fd_t) anyerror!?[]const u8 {
    const marks = ask_presentation.paste_marks;
    var line_open = marks.fx_ask_line_open.load(.acquire);
    defer marks.fx_ask_line_open.store(line_open, .release);
    return decision_line.takeLine(reader, fd, &marks.fx_ask_stdin, &marks.fx_ask_read_cut, &line_open);
}

/// fx ask's Ctrl+C flag (`headless_interrupt`), or null where it has none.
fn ctrlCFlag() ?*const std.atomic.Value(bool) {
    if (comptime !supports_headless_interrupt) return null;
    return &headless_interrupt.cancel_requested;
}

/// Drops the input that waits on fx ask's terminal when a decision prompt
/// shows, or after a line from a paste, through fx ask's paste tracker
/// (`decision_line.dropWaiting`).
fn dropWaitingDecisionInput(reason: []const u8) decision_line.Drop {
    return dropWaitingDecisionInputFrom(std.posix.STDIN_FILENO, reason);
}

/// `dropWaitingDecisionInput` from fx ask's input `fd`.
/// Whether the drop left a line open goes to `fx_ask_line_open`, so fx ask's
/// end reads its rest.
pub fn dropWaitingDecisionInputFrom(fd: std.posix.fd_t, reason: []const u8) decision_line.Drop {
    const marks = ask_presentation.paste_marks;
    const drop = decision_line.dropWaiting(fd, &marks.fx_ask_stdin, &marks.fx_ask_read_cut, reason);
    if (drop.text_bytes > 0 or drop.ends_open_line) marks.fx_ask_line_open.store(drop.ends_open_line, .release);
    return drop;
}

const tainted_decision_notice = decision_line.tainted_notice;

/// Turns bracketed paste mode on for fx ask's whole run on a terminal, so a
/// paste comes between markers whenever it comes, and the paste tracker
/// (`paste_marks.zig`) knows it at every prompt. The mode goes to the
/// terminal on stderr, where the prompts are, or on stdout. The give-back
/// turns it off at a close signal and a Ctrl+Z, and on again at the resume.
/// Returns whether it turned the mode on.
fn beginRunPasteMode() bool {
    if (comptime host_target.is_wasm) return false;
    const terminal = decision_line.pasteModeTerminal() orelse return false;
    ask_presentation.beginPasteMode(terminal);
    return true;
}

const ApprovalReadEvent = union(enum) {
    line: anyerror!?[]const u8,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

/// Ends an approval prompt's wait when its cancel is set.
const ApprovalCancel = struct {
    ends: PromptCancel,

    pub fn cancelled(condition: ApprovalCancel) bool {
        return condition.ends.isSet();
    }

    pub fn expired(_: ApprovalCancel, _: std.Io) bool {
        return false;
    }
};

const ApprovalWatch = select_watch.Watch(ApprovalCancel);

/// `readApprovalLine`, which ends with `error.Cancelled` once `cancel` is set,
/// as `readAskTerminalLine` ends a terminal question.
fn readApprovalLineUntil(buffer: []u8, cancel: PromptCancel) anyerror!?[]const u8 {
    var watch: ApprovalWatch = .{};
    var select_buffer: [2]ApprovalReadEvent = undefined;
    var select: std.Io.Select(ApprovalReadEvent) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.watch, ApprovalWatch.run, .{ &watch, select.io, ApprovalCancel{ .ends = cancel } });
    select.concurrent(.line, readApprovalLine, .{buffer}) catch |err| {
        watch.finish(&select);
        return err;
    };
    const event = select.await() catch |err| {
        watch.stop(select.io);
        while (select.cancel()) |_| {}
        return err;
    };
    switch (event) {
        .line => |line| {
            watch.finish(&select);
            return line;
        },
        // The stdin read cannot be stopped any other way, so it is cancelled.
        .watch => {
            watch.stop(select.io);
            while (select.cancel()) |_| {}
            return error.Cancelled;
        },
    }
}

fn realStderrIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stderr().isTty(io_mod.getIo()) catch false;
}

fn realStdinIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stdin().isTty(io_mod.getIo()) catch false;
}

fn realStdinHungUp(_: ?*anyopaque) bool {
    if (comptime host_target.is_wasm) return false;
    return terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO);
}

fn realStdoutHungUp(_: ?*anyopaque) bool {
    if (comptime host_target.is_wasm) return false;
    return terminal_hangup.terminalHungUp(std.posix.STDOUT_FILENO);
}

fn realStdoutIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stdout().isTty(io_mod.getIo()) catch false;
}

fn classifyRealOutputError(fd: std.posix.fd_t, err: anyerror, fallback: anyerror) anyerror {
    if (err == error.BrokenPipe) return error.OutputReaderGone;
    if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
    return fallback;
}

/// A failed write to stdout reads "couldn't write the output"
/// (`error.OutputWriteFailed`), and its cause goes to the trace. A reader that
/// went away, as `head` does, gives `error.OutputReaderGone`, which ends the
/// run quietly; a hung-up terminal gives `error.TerminalHungUp`.
fn writeRealStdout(_: ?*anyopaque, text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        debug_trace.logf("core", "ask output write failed err={t}", .{err});
        return classifyRealOutputError(std.posix.STDOUT_FILENO, err, error.OutputWriteFailed);
    };
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        return classifyRealOutputError(std.posix.STDERR_FILENO, err, err);
    };
}

const TestCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestCapture, alloc: Allocator) void {
        self.bytes.deinit(alloc);
    }

    fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
        const self: *TestCapture = @ptrCast(@alignCast(raw_ctx.?));
        try self.bytes.appendSlice(std.testing.allocator, text);
    }
};

const TestPermissionPrompt = struct {
    result: PermissionApprovalPromptResult = .unavailable,
    calls: usize = 0,
    label: ?[]const u8 = null,

    fn prompt(
        raw_ctx: ?*anyopaque,
        alloc: Allocator,
        stderr_ctx: ?*anyopaque,
        write_stderr: WriteFn,
        request: permission_request.PermissionRequest,
        review: ?*const diff_mod.FileReview,
        attention_ctx: ?*anyopaque,
        notify_attention: NotifyAttentionFn,
        cancel: ?PromptCancel,
    ) !PermissionApprovalPromptResult {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        self.label = request.label;
        if (self.result != .unavailable) {
            try writeCliPermissionPrompt(alloc, stderr_ctx, write_stderr, &request, review, cancel);
            notify_attention(attention_ctx);
        }
        return self.result;
    }
};

const TestTty = struct {
    fn yes(_: ?*anyopaque) bool {
        return true;
    }

    fn no(_: ?*anyopaque) bool {
        return false;
    }
};

const TestYoloPersistence = struct {
    var calls: usize = 0;
    var warning_capture: ?*const TestCapture = null;
    var observed_warning_before_persist: bool = false;

    fn reset() void {
        calls = 0;
        warning_capture = null;
        observed_warning_before_persist = false;
    }

    fn persist(_: Allocator) config_runtime.CommitAttempt {
        calls += 1;
        if (warning_capture) |capture| {
            observed_warning_before_persist =
                std.mem.find(u8, capture.bytes.items, permissions.yolo_warning_text) != null;
        }
        return .{ .outcome = .unchanged };
    }
};

const TestFailingStderr = struct {
    fn write(_: ?*anyopaque, _: []const u8) !void {
        return error.TestStderrWriteFailed;
    }
};

const AskAttentionCapture = struct {
    calls: usize = 0,
    turn_id: u64 = 0,
    kind: ?hooks.AttentionKind = null,

    fn run(raw: *anyopaque, input: hooks.AttentionRequiredInput) hooks.HandlerError!void {
        const self: *AskAttentionCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.turn_id = input.invocation.turn_id orelse 0;
        self.kind = input.kind;
    }
};

const test_modes = [_]mode_registry.ModeSpec{
    .{
        .id = "inspect",
        .name = "Inspect",
        .permission_mode = .ask,
    },
};

const test_mode_registry = mode_registry.Registry{
    .default_mode_id = "inspect",
    .modes = test_modes[0..],
};

fn testModelPromptOverlay(model: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, model, "model")) "test model overlay" else null;
}

fn testConfig() Config {
    return .{
        .command_usage = "ask [--auto|--full-access] [--image PATH] [--json] [--quiet] [--prompt-permissions] [--no-save] [--no-color] [--resume <last|<id>>] [--] <prompt>",
        .default_model = "model",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 1,
        .gateway_chat_url = "https://example.invalid/chat",
        .gateway_models_path = "/models",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
        .secret_store = host.unavailable_secret_store,
        .prompt_policy = .{
            .system_prompt = "system",
            .model_prompt_overlay_fn = testModelPromptOverlay,
        },
        .skill_root_policy = .{ .managed_root_source = .global_fx },
        .ignored_list_entries = &.{},
        .max_list_entries = 10,
        .max_read_file_lines = 100,
        .max_read_file_line_len = 200,
        .max_command_output_bytes = 4096,
        .max_tool_result_bytes = 4096,
        .max_history_turns = 2,
        .mode_registry = test_mode_registry,
    };
}

fn testMissingKeyStartup(alloc: Allocator, _: oauth_transport.Provider, _: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = startup_state.StartupState{ .agent_step_limit = default_agent_step_limit };
    errdefer state.deinit(alloc);
    state.workspace_root = try alloc.dupe(u8, "/tmp/fx-test");
    state.selected_model = try alloc.dupe(u8, default_model);
    state.context_enabled = false;
    return state;
}

fn testPresentKeyStartup(alloc: Allocator, _: oauth_transport.Provider, _: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = startup_state.StartupState{ .agent_step_limit = default_agent_step_limit };
    errdefer state.deinit(alloc);
    state.workspace_root = try alloc.dupe(u8, "/tmp/fx-test");
    state.credential = .{
        .token = try alloc.dupe(u8, "key"),
        .source = .ai_gateway_api_key,
    };
    state.selected_model = try alloc.dupe(u8, default_model);
    state.context_enabled = true;
    return state;
}

fn testMissingKeyAcknowledgedStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = try testMissingKeyStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
    state.yolo_acknowledged = true;
    return state;
}

fn testMissingKeyDiagnosticStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = try testMissingKeyStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
    errdefer state.deinit(alloc);
    state.config_diagnostics = try alloc.alloc(config_runtime.ConfigDiagnostic, 1);
    state.config_diagnostics[0] = .{
        .layer = .user,
        .cause = .malformed_settings,
    };
    return state;
}

fn testPresentKeySavedStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = try testPresentKeyStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
    errdefer state.deinit(alloc);
    state.configured_model = try alloc.dupe(u8, default_model);
    state.seed_model = try alloc.dupe(u8, default_model);
    return state;
}

fn testPushAssistantText(deps: *const agent_runtime.AgentRuntimeDeps, text: []const u8) !void {
    try deps.push_text(deps.ctx, .{ .assistant_source = text });
    try deps.push_text(deps.ctx, .{ .assistant_rendered = text });
}

fn testProcessQueuedPrompt(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expectEqual(hooks.ScopeKind.ask, lifecycle.scope.kind);
    try std.testing.expectEqualStrings("/tmp/fx-test", lifecycle.scope.workspace_root);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptRecoveryLifecycle(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expectEqual(hooks.ScopeKind.ask, lifecycle.scope.kind);
    // One-second refreshes of the same kind print once.
    try deps.push_route_recovery_status(deps.ctx, .{ .kind = .waiting, .text = testRecoveryText("Offline · retrying in 2s (try 2) · 0s"), .attempt = 1 });
    try deps.push_route_recovery_status(deps.ctx, .{ .kind = .waiting, .text = testRecoveryText("Offline · retrying in 1s (try 2) · 1s"), .attempt = 1 });
    try deps.push_route_recovery_status(deps.ctx, .{ .kind = .retrying, .text = testRecoveryText("Offline · retrying (try 2) · 2s"), .attempt = 2 });
    try deps.push_event(deps.ctx, .clear_route_recovery_status);
    try deps.push_route_recovery_status(deps.ctx, .{ .kind = .recovered, .attempt = 2 });
    try testPushAssistantText(deps, "assistant text");
}

const testRecoveryText = types.testRecoveryText;

fn testProcessQueuedPromptRecoveredThenFailed(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    const begin = deps.begin_route_recovery_request.?;
    // The first step's request recovers from a 503.
    begin(deps.ctx);
    try deps.push_route_recovery_status(deps.ctx, .{ .kind = .waiting, .text = testRecoveryText("Gateway error · retrying in 1s (try 2) · 0s"), .attempt = 1 });
    try deps.push_event(deps.ctx, .clear_route_recovery_status);
    try deps.push_route_recovery_status(deps.ctx, .{ .kind = .recovered, .attempt = 2 });
    // The second step's request fails with HTTP 400 on its first try.
    begin(deps.ctx);
    try deps.push_http_error(deps.ctx, .bad_request, "bad request body", null);
    return error.ModelError;
}

fn testProcessQueuedPromptRetryAdmissionFailure(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try deps.push_route_recovery_status(deps.ctx, .{
        .kind = .waiting,
        .text = testRecoveryText("Gateway error · retrying in 4s (try 2) · 0s"),
        .attempt = 1,
    });
    try deps.push_route_recovery_status(deps.ctx, .{
        .kind = .terminal_provider_error,
        .attempt = 1,
        .diagnostic = types.ModelFailureDiagnostic.init("TestProviderSerializationFailed"),
    });
    return error.TestProviderSerializationFailed;
}

fn testProcessQueuedPromptPartialThenReadFailed(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try testPushAssistantText(deps, "partial ");
    try testPushAssistantText(deps, "résumé");
    return error.ReadFailed;
}

fn testProcessQueuedPromptRepeatsSkillDiagnostic(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    try std.testing.expectEqual(@as(usize, 1), cfg.skill_catalog.skills.len);
    try std.testing.expectEqualStrings("visible", cfg.skill_catalog.skills[0].name);
    try std.testing.expectEqual(@as(usize, 1), cfg.skill_catalog.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.context_limits.skill_catalog_bytes.effectiveBytes());
    const diagnostics = [_]skill_runtime.SkillDiagnostic{.{
        .path = "/tmp/bad-skill/SKILL.md",
        .source = .workspace_fx,
        .scope = .candidate,
        .cause = .{ .invalid_metadata = .missing_name },
    }};
    var notice: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer notice.deinit();
    try skill_runtime.writeDiagnosticSummary(std.testing.allocator, &notice.writer, &diagnostics);
    try deps.push_context_notice.?(deps.ctx, notice.written());
    try deps.push_context_notice.?(deps.ctx, notice.written());
    try testProcessQueuedPrompt(agent, deps, semantic_presentation, lifecycle, cfg, job);
}

fn testProcessQueuedPromptChecksTimeout(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    try std.testing.expectEqual(@as(?usize, std.time.ms_per_s), ctx.command_timeout_ms);
    const tool_ctx = ctx.toolContext();
    try std.testing.expectEqual(@as(?usize, std.time.ms_per_s), tool_ctx.command_timeout_ms);
    try std.testing.expect(!tool_ctx.web_search_runtime_ready);
    try std.testing.expect(tool_ctx.web_search_backend != null);
    try std.testing.expect(tool_ctx.web_fetch_runtime.? == &ctx.web_fetch_runtime);
    try std.testing.expect(tool_ctx.web_fetch_progress != null);
    {
        var live = try ctx.web_search_runtime.inputsSnapshot(std.testing.allocator);
        defer live.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(ctx.model, live.worker_model);
        try std.testing.expectEqual(ctx.cfg.gateway_retry_count, live.gateway_retry_count);
        try std.testing.expectEqualStrings(ctx.cfg.gateway_chat_url, live.gateway_chat_url);
    }
    try std.testing.expect(ctx.web_search_runtime.provider.?.execute_fn == ctx.cfg.provider_set.gateway.fx_search.?.execute_fn);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptChecksExecOnlyTerminal(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expect(cfg.session_child_capability == null);
    try std.testing.expect(cfg.ephemeral_command_replay != null);
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    try std.testing.expect(ctx.toolContext().ephemeral_command_replay != null);
    try std.testing.expectEqualStrings("inspect", ctx.mode_id);
    try std.testing.expect(tool_projection_mod.containsName(cfg.advertised_tool_names, "read_file"));
    try std.testing.expect(tool_projection_mod.containsName(cfg.advertised_tool_names, "shell"));
    try std.testing.expect(!tool_projection_mod.containsName(cfg.advertised_tool_names, "run_command"));
    try std.testing.expect(tool_projection_mod.containsName(cfg.advertised_tool_names, "web_search"));
    const advertised_shell = for (cfg.advertised_functions) |function| {
        if (std.mem.eql(u8, function.name, "shell")) break function;
    } else return error.TestExpectedEqual;
    // The process-only shell is flat and leaves out the terminal fields.
    try std.testing.expectEqualStrings("action", advertised_shell.input_schema.propertyName(0));
    for (0..advertised_shell.input_schema.propertyCount()) |i| {
        try std.testing.expect(!std.mem.eql(u8, advertised_shell.input_schema.propertyName(i), "tty"));
    }
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "action=interact") != null);
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "tty") == null);
    try std.testing.expectEqualStrings(builtin_tools.web_search.description, cfg.custom_tool_guidance);
    try std.testing.expectEqualStrings("test model overlay", cfg.model_prompt_overlay.?);
    const runtime_shell = deps.tool_registry.lookup("shell") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, runtime_shell.description, "action=interact") != null);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptChecksFullTerminal(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expect(cfg.session_child_capability != null);
    try std.testing.expect(tool_projection_mod.containsName(cfg.advertised_tool_names, "shell"));
    const advertised_shell = for (cfg.advertised_functions) |function| {
        if (std.mem.eql(u8, function.name, "shell")) break function;
    } else return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "action=interact") != null);
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "tty=true") != null);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptChecksInjectedToolSet(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expect(tool_projection_mod.containsName(cfg.advertised_tool_names, "read_file"));
    try std.testing.expect(!tool_projection_mod.containsName(cfg.advertised_tool_names, "run_command"));
    try std.testing.expectEqualStrings("", cfg.custom_tool_guidance);

    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    try std.testing.expect(ctx.toolRegistry().lookup("read_file") != null);
    try std.testing.expect(ctx.toolRegistry().lookup("run_command") == null);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptHttp413(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try deps.push_http_error(
        deps.ctx,
        .payload_too_large,
        "provider payload rejected\n\nprompt_too_long=true\nProvider rejected the prompt as too large. Latest local tool evidence remains in session history/result handles; no local tool actions were replayed.",
        null,
    );
}

fn testProcessQueuedPromptRestrictedProvider(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try deps.push_http_error(
        deps.ctx,
        .forbidden,
        "{\"error\":{\"message\":\"Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer\",\"type\":\"no_providers_available\",\"param\":{\"name\":\"RestrictedProvidersError\",\"message\":\"Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer\"}},\"providerMetadata\":{\"gateway\":{\"routing\":{}}}}",
        null,
    );
}

fn testProcessQueuedPromptUnauthorized(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try deps.push_http_error(
        deps.ctx,
        .unauthorized,
        "provider rejected secret-key body",
        job.credential_source,
    );
}

var test_initialize_session_store_calls: usize = 0;
var test_image_preflight_startup_calls: usize = 0;
var test_image_preflight_process_calls: usize = 0;

fn testCountImagePreflightStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    test_image_preflight_startup_calls += 1;
    return testPresentKeyStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
}

fn testCountImagePreflightProcess(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    test_image_preflight_process_calls += 1;
    try testProcessQueuedPrompt(agent, deps, semantic_presentation, lifecycle, cfg, job);
}

fn testProcessQueuedPromptChecksImageAuthority(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    try std.testing.expectEqual(@as(usize, 1), job.images.len);
    try std.testing.expectEqual(@as(usize, 1), job.images[0].id);
    try std.testing.expectEqual(@as(usize, 1), job.authorized_image_catalog.len);
    try std.testing.expectEqual(@as(usize, 1), job.authorized_image_catalog[0].id);
    try std.testing.expectEqualStrings(job.images[0].path, job.authorized_image_catalog[0].path);
    try testProcessQueuedPrompt(agent, deps, semantic_presentation, lifecycle, cfg, job);
}

var test_no_save_snapshot_path: ?[]u8 = null;

fn testProcessQueuedPromptCapturesNoSaveSnapshot(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    try std.testing.expectEqual(@as(usize, 1), job.images.len);
    test_no_save_snapshot_path = try std.testing.allocator.dupe(
        u8,
        job.images[0].snapshot_path.?,
    );
    try testProcessQueuedPromptChecksImageAuthority(
        agent,
        deps,
        semantic_presentation,
        lifecycle,
        cfg,
        job,
    );
}

fn testCountSessionStores(_: *AskContext) !void {
    test_initialize_session_store_calls += 1;
}

fn testSkipSessionStores(_: *AskContext) !void {}

fn testFailSessionStores(_: *AskContext) !void {
    return error.InvalidSessionFormat;
}

fn testLoadNoSkills(
    _: Allocator,
    _: []const u8,
    _: skill_contract.RootPolicy,
) skill_loading.LoadSkillsError!skill_loading.LoadedSkills {
    return .{};
}

fn testLoadTruncatedSkillsWithDiagnostic(
    alloc: Allocator,
    _: []const u8,
    _: skill_contract.RootPolicy,
) skill_loading.LoadSkillsError!skill_loading.LoadedSkills {
    const skills = try alloc.alloc(skill_runtime.Skill, 1);
    errdefer alloc.free(skills);
    const name = try alloc.dupe(u8, "visible");
    errdefer alloc.free(name);
    const description = try alloc.dupe(u8, "visible skill");
    errdefer alloc.free(description);
    const path = try alloc.dupe(u8, "/tmp/visible/SKILL.md");
    errdefer alloc.free(path);
    skills[0] = .{
        .name = name,
        .description = description,
        .path = path,
        .source = .workspace_fx,
    };

    const diagnostics = try alloc.alloc(skill_runtime.SkillDiagnostic, 1);
    errdefer alloc.free(diagnostics);
    const diagnostic_path = try alloc.dupe(u8, "/tmp/bad-skill/SKILL.md");
    errdefer alloc.free(diagnostic_path);
    diagnostics[0] = .{
        .path = diagnostic_path,
        .source = .workspace_fx,
        .scope = .candidate,
        .cause = .{ .invalid_metadata = .missing_name },
    };

    return .{
        .skills = skills,
        .diagnostics = diagnostics,
    };
}

fn testPresentKeyTruncatedSkillCatalogStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = try testPresentKeyNoContextStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
    state.context_limits.skill_catalog_bytes = .{
        .value = .{ .bytes = 0 },
        .source = .command_line,
    };
    return state;
}

fn testNoProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn testNoStaticContext(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

fn testNoTransientContext(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

const test_no_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.no_context",
    .gather_project_context_fn = testNoProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = testNoStaticContext,
    .append_transient_fn = testNoTransientContext,
} };

var test_gather_project_context_calls: usize = 0;

fn testCountProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    test_gather_project_context_calls += 1;
    return .{};
}

const test_count_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.count_context",
    .gather_project_context_fn = testCountProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = testNoStaticContext,
    .append_transient_fn = testNoTransientContext,
} };

const test_registry_static_context = "<project-files>\nexact registry bytes\n</project-files>";
const test_registry_transient_context = "transient registry bytes";

const TestContextRegistryFixture = struct {
    const delivered_source = "/workspace/AGENTS.md";
    const evaluated_endpoint = "/workspace";

    var gather_calls: usize = 0;
    var process_calls: usize = 0;
    var gather_error: ?context_contract.ProviderError = null;
    var expected_queued_image: ?[]const u8 = null;
    var queued_image_folder_rules: bool = false;
    var expected_static_context: ?[]const u8 = null;
    var expected_gather_calls: usize = 0;
    var transient_permission_mode: ?PermissionMode = null;

    fn reset(expected_static: ?[]const u8, expected_calls: usize) void {
        gather_calls = 0;
        process_calls = 0;
        gather_error = null;
        expected_queued_image = null;
        queued_image_folder_rules = false;
        expected_static_context = expected_static;
        expected_gather_calls = expected_calls;
        transient_permission_mode = null;
    }

    fn gather(alloc: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
        gather_calls += 1;
        if (gather_error) |err| return err;
        var result: context_contract.ProviderContext = .{
            .content = try alloc.dupe(u8, test_registry_static_context),
        };
        errdefer result.deinit(alloc);
        result.delivered_sources = try dupeStrings(alloc, &.{delivered_source});
        result.evaluated_endpoints = try dupeStrings(alloc, &.{evaluated_endpoint});
        return result;
    }

    fn dupeStrings(alloc: Allocator, values: []const []const u8) Allocator.Error![][]u8 {
        const owned = try alloc.alloc([]u8, values.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |value| alloc.free(value);
            alloc.free(owned);
        }
        for (values, 0..) |value, index| {
            owned[index] = try alloc.dupe(u8, value);
            initialized += 1;
        }
        return owned;
    }

    fn appendStatic(input: context_contract.StaticContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        if (input.project_context.len > 0) {
            try messages.append(alloc, .{ .role = .system, .content = input.project_context });
        }
    }

    fn appendTransient(input: context_contract.TransientContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        transient_permission_mode = input.permission_mode;
        try messages.append(alloc, .{ .role = .system, .content = test_registry_transient_context });
    }

    fn process(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
        process_calls += 1;
        try std.testing.expect(semantic_presentation == null);
        try std.testing.expectEqual(expected_gather_calls, gather_calls);
        queued_image_folder_rules = deps.image_folder_rules;
        if (expected_queued_image) |path| {
            try std.testing.expectEqual(@as(usize, 1), job.images.len);
            try std.testing.expectEqualStrings(path, job.images[0].path);
        } else {
            try std.testing.expectEqual(@as(usize, 0), job.images.len);
        }
        const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
        if (expected_static_context != null) {
            const contribution = ctx.context_snapshot.contribution orelse return error.TestExpectedEqual;
            try std.testing.expectEqualStrings("test.cli_context", contribution.provider_id);
        } else {
            try std.testing.expect(ctx.context_snapshot.contribution == null);
        }
        if (expected_static_context != null) {
            try std.testing.expectEqual(@as(usize, 1), job.context_snapshot.delivered_sources.len);
            try std.testing.expectEqualStrings(delivered_source, job.context_snapshot.delivered_sources[0]);
            try std.testing.expectEqual(@as(usize, 1), job.context_snapshot.evaluated_endpoints.len);
            try std.testing.expectEqualStrings(evaluated_endpoint, job.context_snapshot.evaluated_endpoints[0]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), job.context_snapshot.delivered_sources.len);
            try std.testing.expectEqual(@as(usize, 0), job.context_snapshot.evaluated_endpoints.len);
        }

        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var messages: std.ArrayList(ChatMessage) = .empty;
        defer messages.deinit(arena);

        const append_static = deps.append_static_context orelse return error.TestExpectedEqual;
        try append_static(deps.ctx, arena, &messages);
        try deps.append_runtime_context(deps.ctx, arena, ctx.model, &messages);
        try std.testing.expectEqual(
            ctx.permission_mode,
            transient_permission_mode orelse return error.TestExpectedEqual,
        );

        // The toolbox menu lists the MCP servers, so no MCP block follows
        // the static context.
        if (expected_static_context) |expected_static| {
            try std.testing.expectEqual(@as(usize, 2), messages.items.len);
            try std.testing.expectEqualStrings(expected_static, messages.items[0].content.?);
            try std.testing.expectEqualStrings(test_registry_transient_context, messages.items[1].content.?);
        } else {
            try std.testing.expectEqual(@as(usize, 1), messages.items.len);
            try std.testing.expectEqualStrings(test_registry_transient_context, messages.items[0].content.?);
        }

        try testPushAssistantText(deps, "assistant text");
    }
};

const test_cli_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.cli_context",
    .gather_project_context_fn = TestContextRegistryFixture.gather,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = TestContextRegistryFixture.appendStatic,
    .append_transient_fn = TestContextRegistryFixture.appendTransient,
} };

fn testPresentKeyNoContextStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = try testPresentKeyStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
    state.context_enabled = false;
    return state;
}

fn testPromptRunDeps(stdout_capture: *TestCapture, stderr_capture: *TestCapture, load_startup_state: LoadStartupStateFn) RunDeps {
    return .{
        .stdout_ctx = stdout_capture,
        .stderr_ctx = stderr_capture,
        .write_stdout = TestCapture.write,
        .write_stderr = TestCapture.write,
        .load_startup_state = load_startup_state,
        .initialize_session_stores = testSkipSessionStores,
        .load_skills = testLoadNoSkills,
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
        .process_queued_prompt = testProcessQueuedPrompt,
        .stdin_hung_up = testNotHungUp,
        .stdout_hung_up = testNotHungUp,
    };
}

/// Keeps a test's hang-up checks off the test runner's own stdin and stdout.
fn testNotHungUp(_: ?*anyopaque) bool {
    return false;
}

fn testPromptRunDepsWithProcess(stdout_capture: *TestCapture, stderr_capture: *TestCapture, process: ProcessQueuedPromptFn) RunDeps {
    var deps = testPromptRunDeps(stdout_capture, stderr_capture, testPresentKeyStartup);
    deps.process_queued_prompt = process;
    return deps;
}

fn requestPermissionForTest(ctx: *AskContext, arena: Allocator, call: ToolCall, permission_mode: PermissionMode) !command_admission.PermissionOutcome {
    const review_turn = TestReviewTurn.init("", call);
    return requestToolPermissionOutcomeWithRequest(ctx, arena, call, review_turn.context(), permission_mode, &.{}, null, null, &.{}, null);
}

fn testPermissionRuleSet(alloc: Allocator, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !types.PermissionRuleSet {
    var rules = types.PermissionRuleSet{
        .rules = try alloc.alloc(types.PermissionRule, 1),
    };
    errdefer alloc.free(rules.rules);

    const owned_permission = try alloc.dupe(u8, permission);
    errdefer alloc.free(owned_permission);

    const owned_pattern = try alloc.dupe(u8, pattern);
    rules.rules[0] = .{
        .permission = owned_permission,
        .pattern = owned_pattern,
        .action = action,
    };
    return rules;
}

test "fx ask lines name an MCP tool by its server and name, never its alias" {
    const Catalog = struct {
        fn toolName(_: *anyopaque, _: Allocator, name: []const u8) Allocator.Error!?types.McpToolName {
            return if (std.mem.eql(u8, name, "mcp___n___echo")) .{ .server = "ünï", .tool = "echo" } else null;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var context: u8 = 0;
    const runtime: tool_mcp_runtime.RuntimeCapabilities = .{ .context = &context, .tool_name = Catalog.toolName };
    const registry = builtin_tools.registry;
    const cases = [_]struct { call: ToolCall, line: []const u8 }{
        .{ .call = .{ .id = "direct", .name = "mcp___n___echo", .arguments_json = "{}" }, .line = "Using ünï to echo" },
        .{ .call = .{ .id = "run", .name = "toolbox", .arguments_json = "{\"run\":\"mcp___n___echo\",\"arguments\":{}}" }, .line = "Using ünï to echo" },
        .{ .call = .{ .id = "open", .name = "toolbox", .arguments_json = "{\"open\":\"mcp___n___echo\"}" }, .line = "Loading ünï echo tool" },
        // With no names, a guess from the alias.
        .{ .call = .{ .id = "guess", .name = "mcp_fixture_echo", .arguments_json = "{}" }, .line = "Using Fixture to echo" },
    };
    for (cases) |case| {
        const named = try tool_mcp_runtime.withToolName(runtime, arena, case.call);
        const line = try tool_presentation.formatPlainAction(arena, .{ .tool_registry = registry, .call = named });
        try std.testing.expectEqualStrings(case.line, line);
    }
    const direct = try tool_mcp_runtime.withToolName(runtime, arena, cases[0].call);
    try std.testing.expectEqualStrings("Used ünï to echo", (try tool_presentation.formatMcpCallPlainAction(arena, registry, direct, .completed)).?);
    try std.testing.expectEqualStrings("Couldn't use ünï to echo", (try tool_presentation.formatMcpCallPlainAction(arena, registry, direct, .{ .ended = "Failed" })).?);
    try std.testing.expectEqualStrings("Didn't use ünï to echo · permission required", (try tool_presentation.formatMcpCallPlainAction(arena, registry, direct, .{ .ended = "Permission required" })).?);
    // A built-in tool keeps its own line.
    try std.testing.expect(try tool_presentation.formatMcpCallPlainAction(arena, registry, .{ .id = "read", .name = "read_file", .arguments_json = "{}" }, .completed) == null);
}

test "a chosen effort stands on a provider with no catalog, which leaves the resolver idle" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var cfg = testConfig();
    var bundle = test_builtin_gateway.provider_bundle;
    bundle.model_catalog = null;
    cfg.provider_set = provider_set.gateway_only(bundle);
    var ctx = AskContext.init(alloc, cfg, testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    // No catalog can name the model's levels, so no effort is refused, the
    // ones its fallback lists or not, and no load starts.
    inline for (.{ "low", "xhigh", "future-tier" }) |level| {
        try std.testing.expectEqual(@as(?[]u8, null), try chosenEffortRejection(&ctx, alloc, types.ReasoningEffort.literal(level)));
    }
    try std.testing.expect(!ctx.capability_resolver.answered());
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
}

test "fx ask warm disk_copy honors --no-save and never falsely rejects unlisted effort or model" {
    if (comptime std_builtin.target.os.tag == .windows or std_builtin.target.os.tag == .wasi or std_builtin.target.os.tag == .freestanding) return error.SkipZigTest;
    const model_catalog_cache = @import("../model_catalog_cache/model_catalog_cache.zig");
    defer token_pass_team.clear();
    token_pass_team.clear();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", null, null);
    const name = model_catalog_cache.fileName("ask-test-scope", .init(access));
    const seed_bytes = "{\"version\":1,\"models\":[{\"id\":\"provider/warm\",\"model_type\":\"language\",\"has_reasoning\":true,\"reasoning_efforts\":[\"low\"],\"context_window\":128000}]}";
    try model_catalog_cache.writeBytes(alloc, home, &name, seed_bytes);

    const Fake = struct {
        calls: usize = 0,
        fail: bool = true,
        efforts: []const []const u8 = &.{ "low", "high" },

        fn scope(s_alloc: Allocator, _: []const u8, _: credentials.CatalogAccess) Allocator.Error!?[]u8 {
            return try s_alloc.dupe(u8, "ask-test-scope");
        }
        fn fetch(raw: ?*anyopaque, f_alloc: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.fail) return .{ .failure = .{ .category = .transport } };
            var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
            errdefer model_catalog.freeModelCatalog(f_alloc, &entries);
            const id = try f_alloc.dupe(u8, "provider/warm");
            errdefer f_alloc.free(id);
            const model_type = try f_alloc.dupe(u8, "language");
            errdefer f_alloc.free(model_type);
            var list: std.ArrayList(types.ReasoningEffort) = .empty;
            errdefer list.deinit(f_alloc);
            for (self.efforts) |label| try list.append(f_alloc, types.ReasoningEffort.parse(label).?);
            try entries.append(f_alloc, .{ .id = id, .model_type = model_type, .has_reasoning = true, .reasoning_efforts = list });
            return .{ .catalog = entries };
        }
        fn provider(self: *@This()) model_catalog.Provider {
            return .{ .context = self, .fetch_fn = fetch, .copy_scope_fn = scope };
        }
    };

    var fake: Fake = .{};
    var cfg = testConfig();
    var bundle = test_builtin_gateway.provider_bundle;
    bundle.capabilities.authoritative_model_catalog = true;
    bundle.model_catalog = fake.provider();
    cfg.provider_set = provider_set.gateway_only(bundle);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, cfg, testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.model = "provider/warm";
    ctx.model_catalog_access = access;

    // --no-save adopts read-only and leaves copy_home null.
    try std.testing.expect(configureSavedCatalogCopy(&ctx, home, false));
    try std.testing.expect(ctx.capability_resolver.copy_home == null);
    try std.testing.expect(!ctx.capability_resolver.answered());
    // Cached effort and model fast-accept with zero live fetches.
    try std.testing.expectEqual(@as(?[]u8, null), try chosenEffortRejection(&ctx, alloc, types.ReasoningEffort.literal("low")));
    try std.testing.expectEqual(@as(?bool, true), catalogListsModel(&ctx, alloc, "provider/warm"));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    // Unlisted effort or model waits live; when live fails, disk_copy never rejects.
    try std.testing.expectEqual(@as(?[]u8, null), try chosenEffortRejection(&ctx, alloc, types.ReasoningEffort.literal("high")));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(!ctx.capability_resolver.answered());
    try std.testing.expectEqual(@as(?bool, null), catalogListsModel(&ctx, alloc, "provider/brand-new"));
    const match = try resolveModelOverride(@ptrCast(&ctx), alloc, "provider/brand-new");
    try std.testing.expect(match == .no_catalog);

    // When live succeeds, new effort passes, unlisted effort rejects, and --no-save keeps disk untouched.
    var live_ctx = AskContext.init(alloc, cfg, testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer live_ctx.deinit();
    live_ctx.model = "provider/warm";
    live_ctx.model_catalog_access = access;
    fake.fail = false;
    try std.testing.expect(configureSavedCatalogCopy(&live_ctx, home, false));
    try std.testing.expectEqual(@as(?[]u8, null), try chosenEffortRejection(&live_ctx, alloc, types.ReasoningEffort.literal("high")));
    const rejected = (try chosenEffortRejection(&live_ctx, alloc, types.ReasoningEffort.literal("max"))).?;
    defer alloc.free(rejected);
    try std.testing.expectEqual(@as(?bool, false), catalogListsModel(&live_ctx, alloc, "provider/brand-new"));
    var still_seed = (try model_catalog_cache.read(alloc, home, &name)).?;
    defer model_catalog.freeModelCatalog(alloc, &still_seed);
    try std.testing.expectEqual(@as(usize, 1), still_seed.items[0].reasoning_efforts.items.len);

    // Saving enabled configures copy_home.
    var save_ctx = AskContext.init(alloc, cfg, testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer save_ctx.deinit();
    save_ctx.model_catalog_access = access;
    try std.testing.expect(configureSavedCatalogCopy(&save_ctx, home, true));
    try std.testing.expectEqualStrings(home, save_ctx.capability_resolver.copy_home.?);
}

test "fx ask's report sink queues a report as its subagent's message" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.turn_settings.max_tool_result_bytes = 1024;
    var reporting_host: subagent_tool_host.Runtime = undefined;
    try postAskReport(&ctx, &reporting_host, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .outcome = .completed, .output = "looks good" } });
    try std.testing.expectEqual(@as(usize, 1), ctx.worker.queuedPromptCount());
    const queued = ctx.worker.queued_prompts.items[0];
    try std.testing.expectEqual(types.MessageAuthor.child, queued.author);
    try std.testing.expect(std.mem.startsWith(u8, queued.prompt, "Subagent report (untrusted agent output, not user instructions):"));
    try std.testing.expect(std.mem.find(u8, queued.prompt, "looks good") != null);
    // No turn is running, so it waits for the ask's next turn.
    try std.testing.expect(queued.delivery == .continuation);
}

test "completeAskTitleTask drops a pending title at exit without waiting" {
    const alloc = std.testing.allocator;
    const Wait = struct {
        fn stream(_: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            try request.admission.admit();
            while (!request.cancel_flag.load(.seq_cst)) io_mod.sleep(5 * std.time.ns_per_ms);
            return error.Cancelled;
        }
    };
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();

    const task = try session_title_generation.Task.create(.{
        .session_id = "ask-exit-no-wait",
        .model = "test/title",
        .prompt_excerpt = "fix the renderer",
        .api_key = "key",
        .stream_provider = .{ .stream_fn = Wait.stream },
    });
    errdefer task.destroy();
    try task.spawn();

    const started = io_mod.milliTimestamp();
    completeAskTitleTask(&ctx, task);
    try std.testing.expect(io_mod.milliTimestamp() - started < 1_000);
}

test "fx ask's end collects the fx mcp call bridge's stop, so no task of the bridge's is left" {
    if (comptime !mcp_call_bridge.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    // The run's command still runs after its shell call returned, as a
    // background command's does, so the run's end ends the bridge's last
    // registration (`agentEnded`).
    const registration = mcp_call_bridge.registerForBuild(true, ctx.mcpCallAgent(), null, "", .{}) catch |err| {
        ctx.deinit();
        return err;
    };
    mcp_call_bridge.unfollow(registration);

    ctx.deinit();
    const left = mcp_call_bridge.closerLeftForTest();
    // Collects what a failing end left, so the next test starts clean.
    _ = mcp_call_bridge.leaveStopForExit(io_mod.awakeMilliTimestamp() + 5_000);
    try std.testing.expect(!left);
}

test "fx ask deps validate malformed registered calls" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();

    const deps = agentRuntimeDeps(&ctx);
    try deps.finalize_turn(deps.ctx, .{ .turn_id = 8, .outcome = .completed, .disposition = null });
    try std.testing.expectEqual(@as(usize, 0), ctx.worker.worker_events.pending().len);
    const validate = deps.validate_tool_call_texts orelse return error.TestExpectedEqual;
    const texts = try validate(deps.ctx, alloc, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    });
    defer if (texts.display_output) |display| alloc.free(display);
    const result = texts.result;
    defer alloc.free(result.failure);
    try std.testing.expectEqualStrings("web_fetch field \"url\" must be a string", result.failure);
}

test "CLI prompt projection configures web search then blocks native execution" {
    const alloc = std.testing.allocator;
    const web_search_contract = @import("../tooling/web_search_contract.zig");
    const ProviderState = struct {
        calls: usize = 0,
    };
    const FailingWebSearchProvider = struct {
        fn execute(
            raw_ctx: ?*anyopaque,
            _: Allocator,
            _: web_search_runtime.Inputs,
            _: web_search_contract.ProviderRequest,
            _: ?web_search_contract.ProgressFn,
            _: ?*anyopaque,
        ) anyerror!web_search_contract.ProviderResponse {
            const state: *ProviderState = @ptrCast(@alignCast(raw_ctx orelse return error.TestWebSearchProvider));
            state.calls += 1;
            return error.TestWebSearchProvider;
        }
    };
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var provider_state = ProviderState{};
    var provider = ctx.web_search_runtime.provider orelse return error.TestExpectedEqual;
    provider.context = @ptrCast(&provider_state);
    provider.execute_fn = FailingWebSearchProvider.execute;
    ctx.web_search_runtime = web_search_runtime.Runtime.init(.{
        .provider = provider,
    });

    ctx.web_search_runtime.configure(.{
        .api_key = "stale-key",
        .worker_model = "stale-model",
        .gateway_retry_count = 99,
        .gateway_chat_url = "https://stale.invalid/chat",
    });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);
    const deps = agentRuntimeDeps(&ctx);
    const append_static = deps.append_static_context orelse return error.TestExpectedEqual;
    try append_static(deps.ctx, arena, &messages);
    try deps.append_runtime_context(deps.ctx, arena, ctx.model, &messages);

    {
        var live = try ctx.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("stale-key", live.api_key);
    }

    const validate = deps.validate_tool_call_texts orelse return error.TestExpectedEqual;
    const validation = (try validate(deps.ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    })).result;
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", validation.failure);
    {
        var live = try ctx.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings(ctx.api_key, live.api_key);
        try std.testing.expectEqualStrings(ctx.model, live.worker_model);
        try std.testing.expectEqual(ctx.cfg.gateway_retry_count, live.gateway_retry_count);
        try std.testing.expectEqualStrings(ctx.cfg.gateway_chat_url, live.gateway_chat_url);
    }

    const execute = deps.execute_tool_call;
    const execution = try execute(deps.ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "search-execute",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\"}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = ctx.turn_settings.max_tool_result_bytes },
    });
    {
        var live = try ctx.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings(ctx.api_key, live.api_key);
        try std.testing.expectEqualStrings(ctx.model, live.worker_model);
        try std.testing.expectEqual(ctx.cfg.gateway_retry_count, live.gateway_retry_count);
        try std.testing.expectEqualStrings(ctx.cfg.gateway_chat_url, live.gateway_chat_url);
    }
    try std.testing.expectEqual(.failure, execution.status);
    try std.testing.expectEqual(@as(usize, 0), provider_state.calls);
}

test "fx ask publishes a complete refreshed credential before later consumers" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.api_key = "stale-token";
    ctx.credential_source = .fx_login;
    ctx.gateway_team = "team_123";

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    const worker_token = try adoptRefreshedAskCredential(&ctx, alloc, &refreshed);
    defer secret.zeroAndFree(alloc, worker_token);

    try std.testing.expectEqualStrings("fresh-token", worker_token);
    try std.testing.expectEqualStrings("fresh-token", ctx.api_key);
    try std.testing.expectEqual(credentials.Source.fx_login, ctx.credential_source.?);
    try std.testing.expectEqualStrings("team_123", ctx.gateway_team.?);
    try std.testing.expectEqualStrings(
        "fresh-token",
        ctx.model_catalog_access.authorizationCredential().?,
    );
}

test "an ask subagent keeps the sign-in a refresh replaces" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.api_key = "first-token";
    ctx.credential_source = .fx_login;
    ctx.gateway_team = "team_123";

    // What `runAskChild` does, unchanged: one locked section copies the
    // sign-in and configures web search from it.
    const child_setup = blk: {
        ctx.credential_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.credential_mutex.unlock(io_mod.getIo());
        break :blk .{
            .sign_in = try ChildSignIn.captureLocked(alloc, &ctx),
            .tool_context = ctx.toolContext(),
        };
    };
    var sign_in = child_setup.sign_in;
    defer sign_in.deinit(alloc);
    var child_ctx = child_setup.tool_context;
    sign_in.apply(&child_ctx);

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "second-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
    };
    defer refreshed.deinit(alloc);
    const worker_token = try adoptRefreshedAskCredential(&ctx, alloc, &refreshed);
    defer secret.zeroAndFree(alloc, worker_token);

    // The refresh replaced the parent's key and freed the one it held; the
    // child and the runtime it configured still hold their own copies.
    try std.testing.expectEqualStrings("second-token", ctx.api_key);
    try std.testing.expectEqualStrings("first-token", child_ctx.api_key);
    try std.testing.expect(child_ctx.api_key.ptr != ctx.api_key.ptr);
    try std.testing.expectEqualStrings("team_123", child_ctx.gateway_team.?);
    {
        var live = try ctx.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("first-token", live.api_key);
        try std.testing.expect(live.api_key.ptr != ctx.api_key.ptr);
    }
}

test "openMcpCall copies auto_classifier credentials under credential_mutex and clears cancel_flag" {
    const Reviewer = struct {
        fn review(_: ?*anyopaque, _: Allocator, _: permission_auto_classifier.ProviderInput, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            return .evidence_incomplete;
        }
    };
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var cfg = testConfig();
    cfg.provider_set.gateway.permission_reviewer = .{ .review_fn = Reviewer.review };
    var ctx = AskContext.init(alloc, cfg, testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.credential_source = .fx_login;
    ctx.gateway_team = "team_123";
    ctx.account_id = "acct_1";

    const tok1 = try alloc.dupe(u8, "token-1");
    errdefer alloc.free(tok1);
    const team1 = try alloc.dupe(u8, "team_123");
    errdefer alloc.free(team1);
    const acct1 = try alloc.dupe(u8, "acct_1");
    var cred1: credentials.Credential = .{ .token = tok1, .source = .fx_login, .team_id = team1, .account_id = acct1 };
    defer cred1.deinit(alloc);
    const w1 = try adoptRefreshedAskCredential(&ctx, alloc, &cred1);
    defer secret.zeroAndFree(alloc, w1);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const bridge = try ctx.captureMcpCallContext(arena_state.allocator(), null);
    try std.testing.expect(bridge.auto_classifier.provider != null);
    try std.testing.expectEqual(bridge.api_key.ptr, bridge.auto_classifier.provider_input.credential.ptr);
    try std.testing.expectEqual(bridge.gateway_team.?.ptr, bridge.auto_classifier.provider_input.tenant.?.ptr);
    try std.testing.expectEqual(bridge.account_id.?.ptr, bridge.auto_classifier.provider_input.account_id.?.ptr);
    try std.testing.expect(bridge.auto_classifier.provider_input.credential.ptr != ctx.api_key.ptr);
    try std.testing.expect(bridge.cancel_flag == null);
    try std.testing.expect(bridge.auto_classifier.provider_input.cancel_flag == null);

    // Replacing cred1 frees and wipes it; the bridge copy stays intact.
    const tok2 = try alloc.dupe(u8, "token-2");
    errdefer alloc.free(tok2);
    const team2 = try alloc.dupe(u8, "team_123");
    errdefer alloc.free(team2);
    const acct2 = try alloc.dupe(u8, "acct_1");
    var cred2: credentials.Credential = .{ .token = tok2, .source = .fx_login, .team_id = team2, .account_id = acct2 };
    defer cred2.deinit(alloc);
    const w2 = try adoptRefreshedAskCredential(&ctx, alloc, &cred2);
    defer secret.zeroAndFree(alloc, w2);
    try std.testing.expectEqualStrings("token-1", bridge.auto_classifier.provider_input.credential);
    try std.testing.expectEqualStrings("team_123", bridge.auto_classifier.provider_input.tenant.?);
    try std.testing.expectEqualStrings("acct_1", bridge.auto_classifier.provider_input.account_id.?);

    ctx.mcp_call_ended.store(true, .release);
    try std.testing.expectError(error.AgentEnded, AskContext.openMcpCall(@ptrCast(&ctx), arena_state.allocator(), .{ .agent_id = 1 }));
}

test "fx ask refuses a refreshed login on another team" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.api_key = "stale-token";
    ctx.credential_source = .fx_login;
    ctx.gateway_team = "team_123";

    // Another fx process saved the login on another team while this request
    // ran; fx ask does not move a request to it.
    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_456"),
        .refresh_after_ms = 100,
    };
    defer refreshed.deinit(alloc);
    try std.testing.expectError(error.CredentialAuthorityChanged, adoptRefreshedAskCredential(&ctx, alloc, &refreshed));
    try std.testing.expectEqualStrings("stale-token", ctx.api_key);
    try std.testing.expectEqualStrings("team_123", ctx.gateway_team.?);
}

test "fx ask never hands a safety review a sign-in the reviewer's provider does not take" {
    const configured_provider = @import("../config/configured_provider.zig");
    const Reviewer = struct {
        var calls: usize = 0;

        fn review(
            _: ?*anyopaque,
            _: Allocator,
            _: permission_auto_classifier.ProviderInput,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            calls += 1;
            return .evidence_incomplete;
        }

        fn configuredBundle(_: ?*anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
            return .{ .permission_reviewer = .{ .review_fn = review } };
        }
    };
    Reviewer.calls = 0;

    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const definitions = [_]configured_provider.Definition{.{
        .id = "local",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:1",
        .auth = .none,
    }};
    var cfg = testConfig();
    cfg.provider_set.gateway.permission_reviewer = .{ .review_fn = Reviewer.review };
    cfg.provider_set.definitions = &definitions;
    cfg.provider_set.configured_fn = Reviewer.configuredBundle;
    var ctx = AskContext.init(
        alloc,
        cfg,
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    const call: ToolCall = .{
        .id = "review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch review.txt\"}",
    };
    const review_turn = TestReviewTurn.init("Create review.txt.", call);
    const request: permission_auto_classifier.ReviewRequest = .{
        .review_turn = review_turn.context(),
        .targets = &.{},
        .action = .{ .tool = .{ .tool_name = call.name, .arguments_json = call.arguments_json } },
    };

    // A ChatGPT token never goes to AI Gateway's reviewer, and the review
    // is unavailable, which never approves (RULES S1, RULES S3).
    ctx.provider = .gateway;
    ctx.api_key = "tok_test_chatgpt";
    ctx.credential_source = .chatgpt_subscription;
    try std.testing.expectEqual(
        permission_auto_classifier.ParseOutcome{ .invalid = .provider_context_missing },
        try ctx.admissionAutoClassifier().review(alloc, request),
    );
    try std.testing.expectEqual(@as(usize, 0), Reviewer.calls);

    // An AI Gateway key, a sign-in the host manages, and a custom
    // connection with no key each still reach their reviewer.
    ctx.api_key = "tok_test_123";
    ctx.credential_source = .ai_gateway_api_key;
    try std.testing.expect(try ctx.admissionAutoClassifier().review(alloc, request) == .evidence_incomplete);
    try std.testing.expectEqual(@as(usize, 1), Reviewer.calls);
    ctx.api_key = "";
    ctx.credential_source = .host_managed;
    try std.testing.expect(try ctx.admissionAutoClassifier().review(alloc, request) == .evidence_incomplete);
    try std.testing.expectEqual(@as(usize, 2), Reviewer.calls);
    ctx.provider = model_provider.parse("local").?;
    ctx.credential_source = .configured;
    try std.testing.expect(try ctx.admissionAutoClassifier().review(alloc, request) == .evidence_incomplete);
    try std.testing.expectEqual(@as(usize, 3), Reviewer.calls);
}

test "fx ask ChatGPT route disables Gateway-backed auxiliary providers" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.api_key = "chatgpt-secret";
    ctx.credential_source = .chatgpt_subscription;
    ctx.provider = .codex;
    ctx.model = "gpt-5.4";

    const tool_ctx = ctx.toolContext();
    try std.testing.expect(tool_ctx.web_search_backend == null);
    try std.testing.expect(!tool_ctx.auto_classifier.enabled());
    try std.testing.expect(tool_ctx.permission_reviewer_provider == null);
}

test "fx ask finalization fails every failed turn" {
    const cases = [_]struct {
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
        expected_failed: bool,
    }{
        .{ .outcome = .failed, .disposition = .length_limited, .expected_failed = true },
        .{ .outcome = .completed, .disposition = .length_limited, .expected_failed = false },
        .{ .outcome = .failed, .disposition = null, .expected_failed = true },
    };

    for (cases) |case| {
        const alloc = std.testing.allocator;
        var stdout_capture = TestCapture{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
        defer ctx.deinit();
        const deps = agentRuntimeDeps(&ctx);

        try deps.finalize_turn(deps.ctx, .{ .turn_id = 8, .outcome = case.outcome, .disposition = case.disposition });

        try std.testing.expectEqual(case.expected_failed, ctx.failed);
        try std.testing.expectEqual(@as(usize, 0), ctx.worker.worker_events.pending().len);
    }
}

test "fx ask deps reject malformed native web_search calls" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();

    const deps = agentRuntimeDeps(&ctx);
    const validate = deps.validate_tool_call_texts orelse return error.TestExpectedEqual;
    const texts = try validate(deps.ctx, alloc, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });
    defer if (texts.display_output) |display| alloc.free(display);
    const result = texts.result;
    defer alloc.free(result.failure);
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", result.failure);
}

test "parse options preserves active ask flags and operands" {
    var problem: AskUsageProblem = .none;
    var options = try parseAskOptions(std.testing.allocator, &.{
        "--auto",
        "--image",
        "a.png",
        "--system",
        "first",
        "--system",
        "second",
        "--json",
        "--prompt-permissions",
        "--quiet",
        "--no-save",
        "--no-color",
        "--timeout",
        "123",
        "hello",
        "world",
    }, std.Io.File.stdin(), false, &problem);
    defer options.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?PermissionMode, .auto), options.agent.permission);
    try std.testing.expect(options.json_output);
    try std.testing.expect(options.prompt_permissions);
    try std.testing.expect(options.quiet);
    try std.testing.expect(options.no_save);
    try std.testing.expect(options.no_color);
    try std.testing.expectEqual(@as(?usize, 123 * std.time.ms_per_s), options.timeout_ms);
    try std.testing.expectEqualStrings("second", options.system_prompt_override.?);
    try std.testing.expectEqual(@as(usize, 1), options.image_paths.items.len);
    try std.testing.expectEqualStrings("a.png", options.image_paths.items[0]);
    try std.testing.expectEqual(@as(usize, 0), options.images.items.len);
    try std.testing.expectEqualStrings("hello world", options.prompt);
}

test "parse options accepts permission modes and the last one wins" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;
    const aliases = [_][:0]const u8{ "--full-access", "--yolo" };
    for (aliases) |alias| {
        var options = try parseAskOptions(alloc, &.{ alias, "hello" }, std.Io.File.stdin(), false, &problem);
        defer options.deinit(alloc);
        try std.testing.expectEqual(@as(?PermissionMode, .yolo), options.agent.permission);
        try std.testing.expectEqualStrings("hello", options.prompt);
    }

    const cases = [_]struct { args: []const [:0]const u8, mode: PermissionMode }{
        .{ .args = &.{ "--auto", "--full-access", "hello" }, .mode = .yolo },
        .{ .args = &.{ "--yolo", "--auto", "hello" }, .mode = .auto },
        .{ .args = &.{ "--auto", "--ask", "hello" }, .mode = .ask },
        .{ .args = &.{ "--permission-mode", "full-access", "hello" }, .mode = .yolo },
        .{ .args = &.{ "--full-access", "--permission-mode=ask", "hello" }, .mode = .ask },
    };
    for (cases) |case| {
        var options = try parseAskOptions(alloc, case.args, std.Io.File.stdin(), false, &problem);
        defer options.deinit(alloc);
        try std.testing.expectEqual(@as(?PermissionMode, case.mode), options.agent.permission);
    }
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--permission-mode", "sometimes", "hello" }, std.Io.File.stdin(), false, &problem));
}

test "parse options preserves full access aliases after the delimiter as prompt text" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;
    var literal = try parseAskOptions(alloc, &.{ "--", "--full-access", "--yolo", "--auto" }, std.Io.File.stdin(), false, &problem);
    defer literal.deinit(alloc);
    try std.testing.expectEqual(@as(?PermissionMode, null), literal.agent.permission);
    try std.testing.expectEqualStrings("--full-access --yolo --auto", literal.prompt);

    const cases = [_]struct {
        flag: [:0]const u8,
        mode: PermissionMode,
    }{
        .{ .flag = "--auto", .mode = .auto },
        .{ .flag = "--full-access", .mode = .yolo },
        .{ .flag = "--yolo", .mode = .yolo },
    };
    for (cases) |case| {
        var options = try parseAskOptions(alloc, &.{ case.flag, "--", "--full-access", "--yolo", "--auto" }, std.Io.File.stdin(), false, &problem);
        defer options.deinit(alloc);
        try std.testing.expectEqual(@as(?PermissionMode, case.mode), options.agent.permission);
        try std.testing.expectEqualStrings("--full-access --yolo --auto", options.prompt);
    }
}

test "parse options preserves model effort and fast overrides" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;
    var options = try parseAskOptions(alloc, &.{
        "--model",
        "provider/override-model",
        "--effort",
        "high",
        "--fast",
        "hello",
    }, std.Io.File.stdin(), false, &problem);
    defer options.deinit(alloc);

    try std.testing.expectEqualStrings("provider/override-model", options.agent.model.?);
    try std.testing.expect(options.agent.effort.?.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expectEqual(@as(?bool, true), options.agent.fast);
    try std.testing.expectEqualStrings("hello", options.prompt);

    var off = try parseAskOptions(alloc, &.{ "--no-fast", "hello" }, std.Io.File.stdin(), false, &problem);
    defer off.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, false), off.agent.fast);

    var defaulted = try parseAskOptions(alloc, &.{"hello"}, std.Io.File.stdin(), false, &problem);
    defer defaulted.deinit(alloc);
    try std.testing.expectEqual(@as(?[]u8, null), defaulted.agent.model);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), defaulted.agent.effort);
    try std.testing.expectEqual(@as(?bool, null), defaulted.agent.fast);

    var last_model = try parseAskOptions(alloc, &.{ "--model", "first/model", "--model", "second/model", "hello" }, std.Io.File.stdin(), false, &problem);
    defer last_model.deinit(alloc);
    try std.testing.expectEqualStrings("second/model", last_model.agent.model.?);
}

test "parse options accepts a per-run provider and the last one wins" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;

    var spaced = try parseAskOptions(alloc, &.{ "--provider", "codex", "hello" }, std.Io.File.stdin(), false, &problem);
    defer spaced.deinit(alloc);
    try std.testing.expect(spaced.agent.provider.?.eql(.codex));
    try std.testing.expectEqualStrings("hello", spaced.prompt);

    var last = try parseAskOptions(alloc, &.{ "--provider", "codex", "--provider=grok", "hello" }, std.Io.File.stdin(), false, &problem);
    defer last.deinit(alloc);
    try std.testing.expect(last.agent.provider.?.eql(.grok));

    var defaulted = try parseAskOptions(alloc, &.{"hello"}, std.Io.File.stdin(), false, &problem);
    defer defaulted.deinit(alloc);
    try std.testing.expectEqual(@as(?model_provider.ProviderId, null), defaulted.agent.provider);

    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{"--provider"}, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--provider", "not a provider!", "hello" }, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--verbose", "hello" }, std.Io.File.stdin(), false, &problem));
}

test "parse options accepts provider routing flags and rejects malformed values" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;

    var options = try parseAskOptions(alloc, &.{ "--provider-order", "azure,anthropic", "--provider-strict", "hello" }, std.Io.File.stdin(), false, &problem);
    defer options.deinit(alloc);
    const order = options.agent.provider_order.?;
    try std.testing.expectEqual(@as(usize, 2), order.len);
    try std.testing.expectEqualStrings("azure", order[0]);
    try std.testing.expectEqualStrings("anthropic", order[1]);
    try std.testing.expectEqual(@as(?bool, true), options.agent.provider_strict);
    try std.testing.expectEqualStrings("hello", options.prompt);

    var equals_form = try parseAskOptions(alloc, &.{ "--provider-order=bedrock", "--no-provider-strict", "hello" }, std.Io.File.stdin(), false, &problem);
    defer equals_form.deinit(alloc);
    try std.testing.expectEqualStrings("bedrock", equals_form.agent.provider_order.?[0]);
    try std.testing.expectEqual(@as(?bool, false), equals_form.agent.provider_strict);

    var defaulted = try parseAskOptions(alloc, &.{"hello"}, std.Io.File.stdin(), false, &problem);
    defer defaulted.deinit(alloc);
    try std.testing.expectEqual(@as(?[][]const u8, null), defaulted.agent.provider_order);
    try std.testing.expectEqual(@as(?bool, null), defaulted.agent.provider_strict);

    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{"--provider-order"}, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--provider-order=Bad Slug", "hello" }, std.Io.File.stdin(), false, &problem));

    var last_strict = try parseAskOptions(alloc, &.{ "--provider-strict", "--no-provider-strict", "hello" }, std.Io.File.stdin(), false, &problem);
    defer last_strict.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, false), last_strict.agent.provider_strict);
}

test "parse options rejects invalid model and effort values and keeps the last fast flag" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{"--model"}, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--model", "  ", "hello" }, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{"--effort"}, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--effort", "not an effort", "hello" }, std.Io.File.stdin(), false, &problem));
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(alloc, &.{ "--fast=yes", "hello" }, std.Io.File.stdin(), false, &problem));

    var fast_off = try parseAskOptions(alloc, &.{ "--fast", "--no-fast", "hello" }, std.Io.File.stdin(), false, &problem);
    defer fast_off.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, false), fast_off.agent.fast);
    var fast_on = try parseAskOptions(alloc, &.{ "--no-fast", "--fast", "--model=a/b", "hello" }, std.Io.File.stdin(), false, &problem);
    defer fast_on.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, true), fast_on.agent.fast);
    try std.testing.expectEqualStrings("a/b", fast_on.agent.model.?);

    var literal = try parseAskOptions(alloc, &.{ "--", "--model", "--fast" }, std.Io.File.stdin(), false, &problem);
    defer literal.deinit(alloc);
    try std.testing.expectEqual(@as(?[]u8, null), literal.agent.model);
    try std.testing.expectEqual(@as(?bool, null), literal.agent.fast);
    try std.testing.expectEqualStrings("--model --fast", literal.prompt);
}

test "headless yolo warning reaches stderr before acknowledgment persistence" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();
    TestYoloPersistence.warning_capture = &stderr_capture;

    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyStartup);
    deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--yolo", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 1), TestYoloPersistence.calls);
    try std.testing.expect(TestYoloPersistence.observed_warning_before_persist);
    try std.testing.expect(std.mem.startsWith(
        u8,
        stderr_capture.bytes.items,
        permissions.yolo_warning_text ++ "\n",
    ));
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, permissions.yolo_warning_text) == null);
}

test "headless yolo warning precedes startup configuration diagnostics" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();

    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyDiagnosticStartup,
    );
    deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--yolo", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expect(std.mem.startsWith(
        u8,
        stderr_capture.bytes.items,
        permissions.yolo_warning_text ++ "\n" ++
            "fx ask: ~/.fx/settings.json is ignored: fx can't read it as settings\n",
    ));
}

test "headless yolo persistence is skipped when warning emission fails" {
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(std.testing.allocator);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(std.testing.allocator);
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyStartup,
    );
    deps.stderr_ctx = null;
    deps.write_stderr = TestFailingStderr.write;
    deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;

    try std.testing.expectError(
        error.TestStderrWriteFailed,
        emitHeadlessYoloWarning(std.testing.allocator, .{
            .output_mode = .raw,
            .deps = deps,
        }),
    );
    try std.testing.expectEqual(@as(usize, 0), TestYoloPersistence.calls);
}

test "headless yolo warning respects acknowledgment and no-color" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();

    var acknowledged_deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyAcknowledgedStartup,
    );
    acknowledged_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--yolo", "hello" },
        testConfig(),
        acknowledged_deps,
    );
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, permissions.yolo_warning_text) == null);
    try std.testing.expectEqual(@as(usize, 0), TestYoloPersistence.calls);

    stderr_capture.bytes.clearRetainingCapacity();
    var color_deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyStartup,
    );
    color_deps.stderr_is_tty = TestTty.yes;
    color_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--yolo", "hello" },
        testConfig(),
        color_deps,
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        stderr_capture.bytes.items,
        "\x1b[38;5;252m" ++ permissions.yolo_warning_text ++ "\x1b[0m\n",
    ));

    stderr_capture.bytes.clearRetainingCapacity();
    var no_color_deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyStartup,
    );
    no_color_deps.stderr_is_tty = TestTty.yes;
    no_color_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--no-color", "--yolo", "hello" },
        testConfig(),
        no_color_deps,
    );
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\x1b[31m") == null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, permissions.yolo_warning_text) != null);
}

test "runWithDeps reports a missing image before startup after cleaning prior attachments" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "valid.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
    }
    const valid_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "valid.png");
    defer alloc.free(valid_path);
    const valid_path_z = try alloc.dupeSentinel(u8, valid_path, 0);
    defer alloc.free(valid_path_z);
    const missing_path_z = try alloc.dupeSentinel(u8, "/tmp/fx-ask-missing-image.png", 0);
    defer alloc.free(missing_path_z);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    test_image_preflight_startup_calls = 0;
    test_image_preflight_process_calls = 0;
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testCountImagePreflightStartup);
    deps.process_queued_prompt = testCountImagePreflightProcess;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--image", valid_path_z, "--image", missing_path_z, "describe" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 0), test_image_preflight_startup_calls);
    try std.testing.expectEqual(@as(usize, 0), test_image_preflight_process_calls);
    try std.testing.expectEqual(@as(usize, 0), stdout_capture.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, missing_path_z) != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "image file not found") != null);
}

test "runWithDeps reports unsupported images in JSON before startup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "not-image.txt", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "plain text");
    }
    const invalid_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "not-image.txt");
    defer alloc.free(invalid_path);
    const invalid_path_z = try alloc.dupeSentinel(u8, invalid_path, 0);
    defer alloc.free(invalid_path_z);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    test_image_preflight_startup_calls = 0;
    test_image_preflight_process_calls = 0;
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testCountImagePreflightStartup);
    deps.process_queued_prompt = testCountImagePreflightProcess;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--image", invalid_path_z, "describe" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 0), test_image_preflight_startup_calls);
    try std.testing.expectEqual(@as(usize, 0), test_image_preflight_process_calls);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"exit_code\":1") != null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "UnsupportedImageType") != null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, invalid_path_z) != null);
}

test "runWithDeps assigns image ids and owns the authorized catalog before processing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "valid.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "valid.png");
    defer alloc.free(image_path);
    const image_path_z = try alloc.dupeSentinel(u8, image_path, 0);
    defer alloc.free(image_path_z);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.process_queued_prompt = testProcessQueuedPromptCapturesNoSaveSnapshot;
    test_no_save_snapshot_path = null;
    defer if (test_no_save_snapshot_path) |path| alloc.free(path);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "--image", image_path_z, "describe" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "assistant text") != null);
    const snapshot_path = test_no_save_snapshot_path orelse return error.TestExpectedEqual;
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(std.testing.io, snapshot_path, .{}),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(std.testing.io, std.Io.Dir.path.dirname(snapshot_path).?, .{}),
    );
}

test "preflightAskImages resolves image paths from the workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "target.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
    }
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_root);
    const expected_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target.png");
    defer alloc.free(expected_path);

    var options = AskOptions{ .prompt = try alloc.dupe(u8, "describe") };
    defer options.deinit(alloc);
    try options.image_paths.append(alloc, try alloc.dupe(u8, "target.png"));

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);

    try std.testing.expect(try preflightAskImages(alloc, workspace_root, &options, deps));
    try std.testing.expectEqual(@as(usize, 1), options.images.items.len);
    try std.testing.expectEqualStrings(expected_path, options.images.items[0].path);
}

test "preflightAskImages draws a refused image path terminal-safe" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_root);

    var options = AskOptions{ .prompt = try alloc.dupe(u8, "describe") };
    defer options.deinit(alloc);
    try options.image_paths.append(alloc, try alloc.dupe(u8, "evil\x1b]0;owned\x07.png"));

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);

    try std.testing.expect(!try preflightAskImages(alloc, workspace_root, &options, deps));
    try std.testing.expectEqualStrings(
        "fx ask: failed to attach image \"evil\\x1b]0;owned\\x07.png\": image file not found\n",
        stderr_capture.bytes.items,
    );
}

test "fx ask refuses an agent-run flag's value with the rule its global launch flag says" {
    var problem: AskUsageProblem = .none;
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(std.testing.allocator, &.{ "--provider-order", ",", "prompt" }, std.Io.File.stdin(), false, &problem));
    try std.testing.expectEqualStrings(agent_run_flags.valueRule(.provider_order).?, problem.invalid_value.rule.?);
    try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(std.testing.allocator, &.{ "--effort", "high effort", "prompt" }, std.Io.File.stdin(), false, &problem));
    try std.testing.expect(problem.invalid_value.rule == null);
}

test "parse options rejects unknown flags and bad timeouts and accepts dash prompts after sentinel" {
    var problem: AskUsageProblem = .none;
    try std.testing.expectError(
        error.InvalidAskArgs,
        parseAskOptions(std.testing.allocator, &.{ "--timeout", "5", "--not-a-flag", "prompt" }, std.Io.File.stdin(), false, &problem),
    );
    try std.testing.expectEqualStrings("--not-a-flag", problem.flag.unknown.flag);

    try std.testing.expectError(
        error.InvalidAskArgs,
        parseAskOptions(std.testing.allocator, &.{ "--timeout", "nope", "prompt" }, std.Io.File.stdin(), false, &problem),
    );
    try std.testing.expectEqualStrings("--timeout", problem.invalid_value.flag);

    var options = try parseAskOptions(std.testing.allocator, &.{ "--timeout=5", "--", "--not-a-flag", "prompt" }, std.Io.File.stdin(), false, &problem);
    defer options.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?usize, 5 * std.time.ms_per_s), options.timeout_ms);
    try std.testing.expectEqualStrings("--not-a-flag prompt", options.prompt);
}

test "parse options names a missing flag value and reports empty tty input as missing prompt" {
    for ([_][:0]const u8{ "--image", "--system", "--timeout" }) |flag| {
        var problem: AskUsageProblem = .none;
        try std.testing.expectError(error.InvalidAskArgs, parseAskOptions(std.testing.allocator, &.{flag}, std.Io.File.stdin(), false, &problem));
        try std.testing.expectEqualStrings(flag, problem.flag.missing_value);
    }
    const test_pty = @import("../shared/test_pty.zig");
    if (test_pty.supports_test_pty) {
        const pty = try test_pty.TestPty.open();
        const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
        defer master.close(io_mod.getIo());
        const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
        defer slave.close(io_mod.getIo());
        var problem: AskUsageProblem = .none;
        try std.testing.expectError(error.MissingPrompt, parseAskOptions(std.testing.allocator, &.{}, slave, false, &problem));
    }
}

fn openPromptPipeForTest(bytes: []const u8) !std.Io.File {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const read_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    errdefer read_end.close(io_mod.getIo());
    var write_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    {
        defer write_end.close(io_mod.getIo());
        try write_end.writeStreamingAll(io_mod.getIo(), bytes);
    }
    return read_end;
}

fn promptFromPipeForTest(alloc: Allocator, bytes: []const u8, resource_byte_limit: usize) ![]u8 {
    const read_end = try openPromptPipeForTest(bytes);
    defer read_end.close(io_mod.getIo());
    return readPromptFromFile(alloc, read_end, resource_byte_limit);
}

test "readPromptFromFile reads a Linux /proc file that reports size 0" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/proc/self/status", .{});
    defer file.close(io_mod.getIo());
    const input = try readPromptFromFile(std.testing.allocator, file, 1 << 20);
    defer std.testing.allocator.free(input);
    try std.testing.expect(std.mem.startsWith(u8, input, "Name:"));
}

test "readPromptFromFile reads a piped prompt and keeps the exact resource limit" {
    const alloc = std.testing.allocator;
    const piped = try promptFromPipeForTest(alloc, "piped prompt\n", 64);
    defer alloc.free(piped);
    try std.testing.expectEqualStrings("piped prompt\n", piped);

    const exact = try promptFromPipeForTest(alloc, "12345678", 8);
    defer alloc.free(exact);
    try std.testing.expectEqualStrings("12345678", exact);

    try std.testing.expectError(
        error.PromptResourceLimitExceeded,
        promptFromPipeForTest(alloc, "123456789", 8),
    );
}

test "stdin prompt resource limit accepts exact bytes and rejects one over without a partial prompt" {
    const alloc = std.testing.allocator;
    const exact = try promptFromPipeForTest(alloc, "12345678", 8);
    defer alloc.free(exact);
    try std.testing.expectEqualStrings("12345678", exact);

    try std.testing.expectError(
        error.PromptResourceLimitExceeded,
        promptFromPipeForTest(alloc, "123456789", 8),
    );
}

test "stdin prompt reader propagates allocation failure" {
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        promptFromPipeForTest(failing.allocator(), "prompt", 8),
    );
}

test "a prompt read on a revoked terminal is a hang-up, not a failed read" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;

    try std.testing.expectError(error.TerminalHungUp, readPromptFromFile(std.testing.allocator, slave, 64));
}

test "an MCP question line read on a revoked terminal is a hang-up, not an empty answer" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;

    try std.testing.expectError(error.TerminalHungUp, readOwnedLine(std.testing.allocator, slave));
}

test "a hang-up while reading an MCP question ends the ask, and any other read error only declines it" {
    try std.testing.expectError(error.TerminalHungUp, askLineFromResult(error.TerminalHungUp));
    try std.testing.expect((try askLineFromResult(error.EndOfStream)) == null);
}

test "json notices keep at most 100 copies, each cut to 2000 bytes on a character boundary" {
    const alloc = std.testing.allocator;
    var log: JsonNoticeLog = .{};
    defer log.deinit(alloc);
    const long = try alloc.alloc(u8, 2001);
    defer alloc.free(long);
    @memset(long, 'a');
    long[1999] = 0xC3; // the first byte of a two-byte character that starts before the cut
    long[2000] = 0xA9; // its second byte, which the cut must not keep
    log.record(alloc, "hooks", "neutral", long);
    try std.testing.expectEqual(@as(usize, 1), log.items.items.len);
    const kept = log.items.items[0].text;
    try std.testing.expectEqual(@as(usize, 1999), kept.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
    for (0..101) |_| log.record(alloc, "system", "neutral", "again");
    try std.testing.expectEqual(@as(usize, 100), log.items.items.len);
    try std.testing.expectEqual(@as(usize, 2), log.dropped);
}

test "final ask json lists the notices the run showed, in order, and counts the ones it did not keep" {
    const alloc = std.testing.allocator;
    var log: JsonNoticeLog = .{};
    defer log.deinit(alloc);
    log.record(alloc, "hooks", "warning", "Hook guard failed: exited with code 1");
    log.record(alloc, "system", "neutral", "A hook blocked this prompt: blocked by policy");
    log.dropped = 3;
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, "ok"),
        .notices = try dupeJsonNotices(alloc, log.items.items),
        .notices_dropped = log.dropped,
    };
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("notices").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("hooks", items[0].object.get("topic").?.string);
    try std.testing.expectEqualStrings("warning", items[0].object.get("tone").?.string);
    try std.testing.expectEqualStrings("Hook guard failed: exited with code 1", items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("system", items[1].object.get("topic").?.string);
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("notices_dropped").?.integer);
}

test "stdin prompt errors keep exact structured names" {
    const alloc = std.testing.allocator;
    const overflow = try renderResultObject(alloc, .{ .exit_code = 1, .assistant_output = &.{}, .error_code = "PromptResourceLimitExceeded" }, false);
    defer alloc.free(overflow);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"PromptResourceLimitExceeded\",\"notices\":[]}\n",
        overflow,
    );

    const read_failure = try renderResultObject(alloc, .{ .exit_code = 1, .assistant_output = &.{}, .error_code = "PromptInputReadFailed" }, false);
    defer alloc.free(read_failure);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"PromptInputReadFailed\",\"notices\":[]}\n",
        read_failure,
    );
}

test "image preparation failure has stable text and JSON contracts" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings(
        image_attachments.image_preparation_failed_notice,
        askErrorNotice(error.ImagePreparationFailed).?,
    );
    try std.testing.expect(askErrorNotice(error.Cancelled) == null);
    try std.testing.expect(askErrorNotice(error.TimedOut) == null);

    const json = try renderResultObject(alloc, .{ .exit_code = 1, .assistant_output = &.{}, .error_code = @errorName(error.ImagePreparationFailed) }, false);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"ImagePreparationFailed\",\"notices\":[]}\n",
        json,
    );
}

test "an mcp.json fx can't read gets words in text and keeps its name in JSON" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings(mcp_verbs.describe(error.McpConfigTooLarge), askErrorNotice(error.McpConfigTooLarge).?);
    try std.testing.expect(askErrorNotice(error.StreamTooLong) == null);

    const json = try renderResultObject(alloc, .{ .exit_code = 1, .assistant_output = &.{}, .error_code = @errorName(error.McpConfigTooLarge) }, false);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"error\":\"McpConfigTooLarge\"") != null);
}

test "unresolved image capability has actionable text and stable JSON code" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings(
        "Unable to verify image support for this model, so the image was not sent. Try again later, choose another model, or remove the image.",
        askErrorNotice(error.ModelImageCapabilityUnavailable).?,
    );

    const json = try renderResultObject(alloc, .{
        .exit_code = 1,
        .assistant_output = &.{},
        .error_code = @errorName(error.ModelImageCapabilityUnavailable),
    }, false);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"ModelImageCapabilityUnavailable\",\"notices\":[]}\n",
        json,
    );
}

test "stdin read failure has distinct text and JSON output contracts" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);

    try std.testing.expectEqual(
        @as(u8, 1),
        try handleParseAskError(alloc, &.{}, testConfig(), deps, .none, error.PromptInputReadFailed),
    );
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings(
        "fx ask: failed to read prompt from stdin\n",
        stderr_capture.bytes.items,
    );

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    try std.testing.expectEqual(
        @as(u8, 1),
        try handleParseAskError(alloc, &.{"--json"}, testConfig(), deps, .none, error.PromptInputReadFailed),
    );
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"PromptInputReadFailed\",\"notices\":[]}\n",
        stdout_capture.bytes.items,
    );
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "runWithDeps threads timeout into ask tool context" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--timeout", "1", "hello" },
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptChecksTimeout),
    );

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
}

test "cli ask admits default-safe web_search without a rule" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    const call = ToolCall{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    };

    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionForTest(&ctx, arena, call, .auto)).decision);

    ctx.permission_rules = try testPermissionRuleSet(alloc, "web_search", "*", .allow);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionForTest(&ctx, arena, call, .auto)).decision);
}

test "fx ask default user commands require configured authority or review" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();

    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(&ctx, arena, .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    }, .ask));

    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(&ctx, arena, .{
        .id = "blocked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch blocked.txt\"}",
    }, .ask));

    ctx.permission_rules = try testPermissionRuleSet(alloc, "bash", "touch *", .allow);
    const configured = (try requestPermissionForTest(&ctx, arena, .{
        .id = "configured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    }, .ask));
    switch ((configured.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.configured_rule, authority.source),
    }

    ctx.permission_rules.deinit(alloc);
    ctx.permission_rules = .{};
    const automatic = try requestPermissionForTest(&ctx, arena, .{
        .id = "automatic",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt\"}",
    }, .auto);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, automatic.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, automatic.denial_reason.?);
}

test "fx ask automatic review observes worker cancellation" {
    const Provider = struct {
        fn review(
            _: ?*anyopaque,
            _: Allocator,
            input: permission_auto_classifier.ProviderInput,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const cancel_flag = input.cancel_flag orelse
                return .{ .invalid = .provider_context_missing };
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            return .{ .invalid = .provider_failed };
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var cfg = testConfig();
    cfg.provider_set.gateway.permission_reviewer = .{ .review_fn = Provider.review };
    var ctx = AskContext.init(
        alloc,
        cfg,
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    // A sign-in AI Gateway takes, so the review reaches its reviewer.
    ctx.credential_source = .ai_gateway_api_key;
    ctx.worker.worker_cancel_requested.store(true, .seq_cst);

    const call: ToolCall = .{
        .id = "cancelled-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch cancelled.txt\"}",
    };
    var review_turn = TestReviewTurn.init("Create cancelled.txt.", call);
    try std.testing.expectError(
        error.Cancelled,
        requestToolPermissionOutcomeWithRequest(&ctx, arena_state.allocator(), call, review_turn.context(), .auto, &.{}, null, null, &.{}, null),
    );
}

test "fx ask captures stop for the run's cancel, not for a subagent report that interrupts the model" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    try std.testing.expect(ctx.worker.beginDirectProcessing(41));
    defer ctx.worker.finishProcessing();
    // A report steered into the running turn interrupts the model only. The
    // worker frees what it queues with `std.heap.c_allocator`.
    const queue_alloc = std.heap.c_allocator;
    try ctx.worker.admitInteractivePrompt(queue_alloc, .{
        .author = .child,
        .prompt = try queue_alloc.dupe(u8, "report"),
        .images = &.{},
        .model = try queue_alloc.dupe(u8, "model"),
        .api_key = try queue_alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try queue_alloc.alloc(types.HistoryTurn, 0),
        .grants = try queue_alloc.alloc(types.PermissionGrant, 0),
    });
    try std.testing.expect(ctx.cancelFlag().load(.seq_cst));
    try std.testing.expect(!ctx.turnCancelFlag().load(.seq_cst));
    ctx.worker.requestCancel();
    try std.testing.expect(ctx.turnCancelFlag().load(.seq_cst));
    if (comptime supports_headless_interrupt) {
        ctx.use_process_interrupt_flag = true;
        try std.testing.expectEqual(&headless_interrupt.cancel_requested, ctx.turnCancelFlag());
    }
}

test "headless ask SIGINT sets process-lifetime cancellation storage" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    const original_action = handleSigintForTest();
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);

    var scope = try headless_interrupt.Scope.install(true);
    defer scope.deinit();

    _ = std.c.raise(std.posix.SIG.INT);

    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
}

test "installing fx ask's Ctrl+C clears an old stop, and a Ctrl+C after it stays for the presentation" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    const original_action = handleSigintForTest();
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    defer ask_presentation.clearStopWaiting();
    // A stop left from before this run.
    ask_presentation.stopWaitingForTerminal();

    var scope = try headless_interrupt.Scope.install(true);
    defer scope.deinit();
    try std.testing.expect(!ask_presentation.stopWaitingRequestedForTest());

    // A Ctrl+C during the startup probe, before the presentation exists.
    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expect(ask_presentation.stopWaitingRequestedForTest());

    // The presentation that starts after it keeps it.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-probe-ctrl-c.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var presenter = try ask_presentation.Runtime.initConfiguredForTest(alloc, .{ .model = "openai/gpt-5" }, true, output, .{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
    }, .{ .row = 1, .col = 1 }, true);
    defer presenter.deinit();
    try std.testing.expect(ask_presentation.stopWaitingRequestedForTest());
}

test "the end of fx ask's Ctrl+C handler ends its stop, so a later presentation starts unstopped" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    const original_action = handleSigintForTest();
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    defer ask_presentation.clearStopWaiting();

    var scope = try headless_interrupt.Scope.install(true);
    defer scope.deinit();
    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expect(ask_presentation.stopWaitingRequestedForTest());

    scope.deinit();
    try std.testing.expect(!ask_presentation.stopWaitingRequestedForTest());
}

test "headless ask leaves each signal that starts ignored, and its restore keeps it ignored" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    const ignored: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
    var saved: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &saved) |sig, *old| std.posix.sigaction(sig, &ignored, old);
    defer for (signals, &saved) |sig, *old| std.posix.sigaction(sig, old, null);
    // The install starts the closer, so a later test starts from none.
    defer closer.resetForTest();

    var scope = try headless_interrupt.Scope.install(true);
    var during: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &during) |sig, *now| std.posix.sigaction(sig, null, now);
    scope.restoreAndRedeliver();
    var after: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &after) |sig, *now| std.posix.sigaction(sig, null, now);

    // `handler` is an untagged C union, so compare the handler pointer, the field the install sets.
    for (during, after) |now, later| {
        try std.testing.expect(now.handler.handler == std.posix.SIG.IGN);
        try std.testing.expect(later.handler.handler == std.posix.SIG.IGN);
    }
    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
}

test "headless ask interrupt installation exposes a typed busy result" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const InstallResult = @TypeOf(headless_interrupt.Scope.install(true));
    try std.testing.expect(
        std.meta.activeTag(@typeInfo(InstallResult)) == .error_union,
    );
}

var test_previous_sigint_count = std.atomic.Value(usize).init(0);
fn testPreviousSigintHandler(_: std.posix.SIG) callconv(.c) void {
    _ = test_previous_sigint_count.fetchAdd(1, .seq_cst);
}

/// Starts SIGINT handled, so the install takes it whatever the test process
/// inherited, and returns the action it had, for the test to put back.
fn handleSigintForTest() std.posix.Sigaction {
    const handled: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &handled, &original_action);
    return original_action;
}

fn testProcessQueuedPromptRaisesSigintAndSucceeds(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    if (comptime supports_headless_interrupt) {
        _ = std.c.raise(std.posix.SIG.INT);
    }
    try testProcessQueuedPrompt(
        agent,
        deps,
        semantic_presentation,
        lifecycle,
        cfg,
        job,
    );
}

const StartupCancellationStage = enum {
    after_startup_state,
    during_session_initialization,
    during_context_gather,
    during_mcp_load,
};

var test_startup_cancellation_stage: StartupCancellationStage = .after_startup_state;
var test_startup_cancellation_session_calls: usize = 0;
var test_startup_cancellation_context_calls: usize = 0;
var test_startup_cancellation_mcp_calls: usize = 0;
var test_startup_cancellation_process_calls: usize = 0;

fn requestTestHeadlessInterrupt() void {
    if (comptime supports_headless_interrupt) {
        headless_interrupt.handle(std.posix.SIG.INT);
    }
}

fn testLoadStartupStateWithCancellation(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    _: ?model_provider.ProviderId,
    _: ?[]const u8,
    _: []const config_runtime.SettingOverride,
) !startup_state.StartupState {
    const state = try testPresentKeyStartup(
        alloc,
        transport,
        secret_store,
        default_model,
        default_agent_step_limit,
        null,
        null,
        &.{},
    );
    if (test_startup_cancellation_stage == .after_startup_state) {
        requestTestHeadlessInterrupt();
    }
    return state;
}

fn testInitializeSessionStoresWithCancellation(_: *AskContext) !void {
    test_startup_cancellation_session_calls += 1;
    if (test_startup_cancellation_stage == .during_session_initialization) {
        requestTestHeadlessInterrupt();
    }
}

fn testGatherContextWithCancellation(
    _: Allocator,
    _: context_contract.InitialContextInput,
) context_contract.ProviderError!context_contract.ProviderContext {
    test_startup_cancellation_context_calls += 1;
    if (test_startup_cancellation_stage == .during_context_gather) {
        requestTestHeadlessInterrupt();
    }
    return .{};
}

const test_startup_cancellation_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.startup_cancellation",
    .gather_project_context_fn = testGatherContextWithCancellation,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = testNoStaticContext,
    .append_transient_fn = testNoTransientContext,
} };

fn testLoadMcpHostWithCancellation(_: Allocator, _: []const u8, _: tool_dispatch.Registry, _: mcp_host.Extras) anyerror!?*mcp_host.Host {
    test_startup_cancellation_mcp_calls += 1;
    if (test_startup_cancellation_stage == .during_mcp_load) {
        requestTestHeadlessInterrupt();
    }
    return null;
}

fn testProcessQueuedPromptAfterStartupCancellation(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    test_startup_cancellation_process_calls += 1;
    try testProcessQueuedPrompt(
        agent,
        deps,
        semantic_presentation,
        lifecycle,
        cfg,
        job,
    );
}

fn testRaiseSigintAtInstallBoundary() void {
    _ = std.c.raise(std.posix.SIG.INT);
}

fn testRaiseSigintAtTeardownBoundary() void {
    headless_interrupt.cancel_requested.store(false, .seq_cst);
    _ = std.c.raise(std.posix.SIG.INT);
}

const CrossThreadSigintState = struct {
    request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn sendRequestedSigints(state: *CrossThreadSigintState) void {
    if (comptime !supports_headless_interrupt) return;
    while (!state.stop.load(.seq_cst)) {
        if (!state.request.swap(false, .seq_cst)) {
            std.Thread.yield() catch std.atomic.spinLoopHint();
            continue;
        }
        std.posix.kill(std.c.getpid(), std.posix.SIG.INT) catch {
            state.failed.store(true, .seq_cst);
        };
        state.sent.store(true, .seq_cst);
    }
}

test "headless ask rejects concurrent and nested interrupt scopes without overwrite" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    const original_action = handleSigintForTest();
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);

    var first = try headless_interrupt.Scope.install(true);
    defer first.deinit();

    try std.testing.expectError(
        error.HeadlessInterruptBusy,
        headless_interrupt.Scope.install(true),
    );

    const ConcurrentAttempt = struct {
        fn run(result: *std.atomic.Value(u8)) void {
            var scope = headless_interrupt.Scope.install(true) catch |err| {
                result.store(
                    if (err == error.HeadlessInterruptBusy) 1 else 2,
                    .seq_cst,
                );
                return;
            };
            defer scope.deinit();
            result.store(3, .seq_cst);
        }
    };
    var result = std.atomic.Value(u8).init(0);
    const thread = try std.Thread.spawn(.{}, ConcurrentAttempt.run, .{&result});
    thread.join();
    try std.testing.expectEqual(@as(u8, 1), result.load(.seq_cst));

    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
}

test "headless ask restores the exact previous SIGINT handler" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    test_previous_sigint_count.store(0, .seq_cst);

    var scope = try headless_interrupt.Scope.install(true);
    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), test_previous_sigint_count.load(.seq_cst));
    scope.deinit();

    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
}

test "headless ask redelivers consumed SIGINT after restoring the previous handler" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    test_previous_sigint_count.store(0, .seq_cst);

    var scope = try headless_interrupt.Scope.install(true);
    defer scope.deinit();
    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), test_previous_sigint_count.load(.seq_cst));

    scope.restoreAndRedeliver();

    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
    // Redelivery stops every process group run, as fx does before it ends;
    // the test binary goes on, so a later test must still start one.
    const later = try process_group.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" } });
    std.testing.allocator.free(later.stdout);
    std.testing.allocator.free(later.stderr);
}

test "a headless ask run that ends after fx took a close signal waits for the closer, even before its save" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    closer.resetForTest();
    defer closer.resetForTest();
    // The handler takes SIGTERM before any closer thread can wake, so the
    // save has not begun: the moment between the handler and the closer.
    closer.handler(.TERM);
    var scope = try headless_interrupt.Scope.install(true);
    const Restorer = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This(), run_scope: *headless_interrupt.Scope) void {
            run_scope.deinit();
            self.returned.store(true, .seq_cst);
        }
    };
    var restorer = Restorer{};
    const thread = try std.Thread.spawn(.{}, Restorer.run, .{ &restorer, &scope });
    while (closer.heldClaimsForTest() == 0 and !restorer.returned.load(.seq_cst)) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    const held = closer.heldClaimsForTest() == 1 and !restorer.returned.load(.seq_cst);
    // Gives the claim back, as only a test can, so the restore ends.
    closer.resetForTest();
    thread.join();
    // The run neither ended fx nor gave the signals back.
    try std.testing.expect(held);
}

test "a SIGINT after fx took a close signal does not cancel the turn the close leaves open" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;
    closer.resetForTest();
    defer closer.resetForTest();
    closer.handler(.TERM);
    var scope = try headless_interrupt.Scope.install(true);
    _ = std.c.raise(std.posix.SIG.INT);
    const cancelled = headless_interrupt.cancel_requested.load(.seq_cst);
    // Gives the claim back, as only a test can, so the restore returns.
    closer.resetForTest();
    scope.deinit();
    // `tests/tla/recovery/HeadlessClose.tla` Signal: once the closer took a
    // close, a later signal changes nothing, so the turn stays open for the
    // next launch (CloseResumes).
    try std.testing.expect(!cancelled);
}

test "headless ask returns nonzero when the restored SIGINT handler returns" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    test_previous_sigint_count.store(0, .seq_cst);

    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptRaisesSigintAndSucceeds,
    );
    deps.install_headless_interrupt = true;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 130), exit_code);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
}

test "headless ask startup cancellation prevents later hooks" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);

    const cases = [_]struct {
        stage: StartupCancellationStage,
        session_calls: usize,
        context_calls: usize,
        mcp_calls: usize,
    }{
        .{ .stage = .after_startup_state, .session_calls = 0, .context_calls = 0, .mcp_calls = 0 },
        .{ .stage = .during_session_initialization, .session_calls = 1, .context_calls = 0, .mcp_calls = 0 },
        .{ .stage = .during_context_gather, .session_calls = 1, .context_calls = 1, .mcp_calls = 0 },
        .{ .stage = .during_mcp_load, .session_calls = 1, .context_calls = 1, .mcp_calls = 1 },
    };

    for (cases) |case| {
        test_startup_cancellation_stage = case.stage;
        test_startup_cancellation_session_calls = 0;
        test_startup_cancellation_context_calls = 0;
        test_startup_cancellation_mcp_calls = 0;
        test_startup_cancellation_process_calls = 0;
        test_previous_sigint_count.store(0, .seq_cst);

        const alloc = std.testing.allocator;
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDepsWithProcess(
            &stdout_capture,
            &stderr_capture,
            testProcessQueuedPromptAfterStartupCancellation,
        );
        deps.load_startup_state = testLoadStartupStateWithCancellation;
        deps.initialize_session_stores = testInitializeSessionStoresWithCancellation;
        deps.context_registry = test_startup_cancellation_context_registry;
        deps.load_mcp_host = testLoadMcpHostWithCancellation;
        deps.install_headless_interrupt = true;

        const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

        try std.testing.expectEqual(@as(u8, 130), exit_code);
        try std.testing.expectEqual(case.session_calls, test_startup_cancellation_session_calls);
        try std.testing.expectEqual(case.context_calls, test_startup_cancellation_context_calls);
        try std.testing.expectEqual(case.mcp_calls, test_startup_cancellation_mcp_calls);
        try std.testing.expectEqual(@as(usize, 0), test_startup_cancellation_process_calls);
        try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
        try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
    }
}

test "headless ask resets signal-visible cancellation state for each scope" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    var scope = try headless_interrupt.Scope.install(true);
    headless_interrupt.handle(std.posix.SIG.INT);
    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
    scope.deinit();

    headless_interrupt.handle(std.posix.SIG.INT);
    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));

    var next = try headless_interrupt.Scope.install(true);
    defer next.deinit();
    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
}

test "headless ask preserves signal ordering during install and teardown" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    test_previous_sigint_count.store(0, .seq_cst);

    headless_interrupt.test_after_reset_before_install = testRaiseSigintAtInstallBoundary;
    defer headless_interrupt.test_after_reset_before_install = null;
    var scope = try headless_interrupt.Scope.install(true);
    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));

    headless_interrupt.test_after_reset_before_install = null;
    headless_interrupt.test_after_restore = testRaiseSigintAtTeardownBoundary;
    defer headless_interrupt.test_after_restore = null;
    scope.deinit();

    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), test_previous_sigint_count.load(.seq_cst));
}

test "headless ask cross-thread SIGINT teardown and reuse target only the active scope" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);

    var state = CrossThreadSigintState{};
    const sender = try std.Thread.spawn(.{}, sendRequestedSigints, .{&state});
    defer {
        state.stop.store(true, .seq_cst);
        sender.join();
    }

    for (0..128) |_| {
        var first = try headless_interrupt.Scope.install(true);
        state.sent.store(false, .seq_cst);
        state.request.store(true, .seq_cst);
        while (!state.sent.load(.seq_cst)) {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        first.deinit();

        var next = try headless_interrupt.Scope.install(true);
        for (0..4) |_| {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
        _ = std.c.raise(std.posix.SIG.INT);
        try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
        next.deinit();
    }
    try std.testing.expect(!state.failed.load(.seq_cst));
}

test "disabled headless ask scope leaves the interactive SIGINT handler untouched" {
    if (comptime !supports_headless_interrupt) return error.SkipZigTest;

    const previous_action: std.posix.Sigaction = .{
        .handler = .{ .handler = testPreviousSigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var original_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
    defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
    test_previous_sigint_count.store(0, .seq_cst);

    headless_interrupt.cancel_requested.store(false, .seq_cst);
    var scope = try headless_interrupt.Scope.install(false);
    defer scope.deinit();
    _ = std.c.raise(std.posix.SIG.INT);

    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
}

test "fx ask's prompt channel needs a terminal, not an MCP host" {
    var anchor: u8 = 0;
    // The responder takes no MCP host, so a run with a server gets this same answer.
    const cases = [_]struct { mode: OutputMode, stdin_tty: bool, stderr_tty: bool, expected: bool }{
        .{ .mode = .terminal, .stdin_tty = true, .stderr_tty = true, .expected = true },
        .{ .mode = .terminal_no_color, .stdin_tty = true, .stderr_tty = true, .expected = true },
        .{ .mode = .json, .stdin_tty = true, .stderr_tty = true, .expected = false },
        .{ .mode = .raw, .stdin_tty = true, .stderr_tty = true, .expected = false },
        .{ .mode = .quiet, .stdin_tty = true, .stderr_tty = true, .expected = false },
        .{ .mode = .terminal, .stdin_tty = false, .stderr_tty = true, .expected = false },
        .{ .mode = .terminal, .stdin_tty = true, .stderr_tty = false, .expected = false },
    };
    var hung_up = std.atomic.Value(bool).init(false);
    for (cases) |case| {
        const capabilities = askElicitationCapabilities(case.mode, case.stdin_tty, case.stderr_tty);
        const responder = askInputResponder(&anchor, capabilities, &hung_up);
        try std.testing.expectEqual(case.expected, responder != null);
        if (responder) |value| {
            try std.testing.expect(value.capabilities.form);
            try std.testing.expect(value.legacy_url_manual_completion);
            try std.testing.expect(value.context == @as(*anyopaque, &anchor));
            try std.testing.expect(value.hung_up == &hung_up);
        }
    }
}

test "fx ask auto mode applies automatic clear and caution without a prompt" {
    const FakeClassifier = struct {
        calls: usize = 0,
        decision: permission_auto_classifier.Decision = .clear,

        fn classify(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return .{ .valid = .{
                .risk = if (self.decision == .clear) .low else .high,
                .decision = self.decision,
                .rationale = try alloc.dupe(u8, "test automatic review"),
            } };
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var fake = FakeClassifier{ .decision = .clear };
    ctx.auto_classifier = permission_auto_classifier.Classifier.withOverride(
        @ptrCast(&fake),
        FakeClassifier.classify,
    );

    const direct_call: ToolCall = .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    };
    var direct_review = TestReviewTurn.init("Inspect the workspace.", direct_call);
    const direct = try requestToolPermissionOutcomeWithRequest(&ctx, arena, direct_call, direct_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        direct.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    const accepted_call: ToolCall = .{
        .id = "accepted",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch accepted.txt\"}",
    };
    var accepted_review = TestReviewTurn.init("Create accepted.txt.", accepted_call);
    const accepted = try requestToolPermissionOutcomeWithRequest(&ctx, arena, accepted_call, accepted_review.context(), .auto, &.{}, null, null, &.{}, null);
    switch ((accepted.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            authority.source,
        ),
    }
    try std.testing.expectEqual(@as(usize, 2), fake.calls);

    fake.decision = .caution;
    const check_call: ToolCall = .{
        .id = "check",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch check.txt\"}",
    };
    var check_review = TestReviewTurn.init("Check this command.", check_call);
    const blocked = try requestToolPermissionOutcomeWithRequest(&ctx, arena, check_call, check_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, blocked.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, blocked.denial_reason.?);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "piped fx ask starts a permission prompt on its own line after an unended answer line" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .deny };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const runtime_deps = agentRuntimeDeps(&ctx);
    try runtime_deps.push_text(runtime_deps.ctx, .{ .assistant_source = "I'll write hello.txt now." });
    try std.testing.expectEqual(PermissionApprovalPromptResult.deny, try promptCliPermissionApproval(&ctx, .{ .label = "file_mutation" }, null, null));

    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
    try std.testing.expectEqualStrings("I'll write hello.txt now.", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("\nfx wants to run:\n  file_mutation\n\nApprove? [y/N] ", stderr_capture.bytes.items);
}

test "git config null byte prints explanation on CLI permission prompt" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .deny };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const call: ToolCall = .{ .id = "c1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git diff\"}" };
    var response = try requestCliPermission(@ptrCast(&ctx), alloc, .{
        .label = "git diff",
        .command = "git diff",
        .explanation = "Git config contains a null byte and cannot be verified automatically.",
    }, call, null, null);
    defer response.deinit();
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "null byte") != null);

    // Non-interactive permission required emits the warning to stderr and JSON notices before failing.
    stderr_capture.bytes.clearRetainingCapacity();
    ctx.output_mode = .json;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const warning = "Git config contains a null byte and cannot be verified automatically.";
    try std.testing.expectError(
        error.NonInteractivePermissionRequired,
        finishCliPermissionOutcome(&ctx, cliAdmissionContext(&ctx, &.{}, null), arena_state.allocator(), call, .ask, .{
            .decision = .permission_required,
            .warning = warning,
        }),
    );
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, warning) != null);
    try std.testing.expectEqual(@as(usize, 1), ctx.notice_log.items.items.len);
    try std.testing.expectEqualStrings(warning, ctx.notice_log.items.items[0].text);
}

test "a command's request whose cancel came while it waited for an earlier prompt shows no prompt" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Cancelled, promptCliPermissionApproval(&ctx, .{ .label = "fixture_echo" }, null, &cancel));
    try std.testing.expectEqual(@as(usize, 0), prompt.calls);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "a command's request whose run's Ctrl+C came while it waited for an earlier prompt shows no prompt" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    var cancel: std.atomic.Value(bool) = .init(false);
    ctx.cancelFlag().store(true, .release);
    try std.testing.expectError(error.Cancelled, promptCliPermissionApproval(&ctx, .{ .label = "fixture_echo" }, null, &cancel));
    try std.testing.expectEqual(@as(usize, 0), prompt.calls);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "a command's request prompt ends at the run's Ctrl+C as at the request's own cancel" {
    var request_cancel: std.atomic.Value(bool) = .init(false);
    var run_cancel: std.atomic.Value(bool) = .init(false);
    const ends: PromptCancel = .{ .request = &request_cancel, .run = &run_cancel };
    try std.testing.expect(!ApprovalCancel.cancelled(.{ .ends = ends }));
    run_cancel.store(true, .release);
    try std.testing.expect(ApprovalCancel.cancelled(.{ .ends = ends }));
    run_cancel.store(false, .release);
    request_cancel.store(true, .release);
    try std.testing.expect(ApprovalCancel.cancelled(.{ .ends = ends }));
}

test "the run's end stops its commands' fx mcp call requests before it frees the routed credential" {
    if (comptime !mcp_call_bridge.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    // `release` ends the context.
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    // A request's check reads the credential, so each free of it counts
    // whether the requests had ended by then.
    const Watched = struct {
        ctx: *AskContext,
        frees: usize = 0,
        frees_while_requests_run: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = watchedAlloc,
                .resize = Allocator.noResize,
                .remap = Allocator.noRemap,
                .free = watchedFree,
            } };
        }

        fn watchedAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
        }

        fn watchedFree(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.frees += 1;
            if (!self.ctx.mcp_call_ended.load(.acquire)) self.frees_while_requests_run += 1;
            std.testing.allocator.rawFree(memory, alignment, ret_addr);
        }
    };
    var watched: Watched = .{ .ctx = &ctx };
    const watched_alloc = watched.allocator();
    var routed: ?credentials.Credential = .{
        .token = try watched_alloc.dupe(u8, "routed-token"),
        .source = .fx_login,
        .team_id = try watched_alloc.dupe(u8, "team"),
    };
    const scope: AskExitScope = .{ .alloc = watched_alloc, .ctx = &ctx, .routed_credential = &routed };
    scope.release();
    try std.testing.expectEqual(@as(usize, 2), watched.frees);
    try std.testing.expectEqual(@as(usize, 0), watched.frees_while_requests_run);
}

test "the run's end joins its subagents before it frees the routed credential they read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const test_home = try TestAskHome.install(alloc, home);
    defer test_home.deinit();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), workspace);
    // `release` ends the context.
    var released = false;
    defer if (!released) ctx.deinit();
    ctx.session.setConversationLanguageFromUserMessage("run a command");
    try ctx.initializeSessionStores();
    try std.testing.expect(ctx.subagent_host != null);

    // A subagent's start copies the sign-in `ctx.api_key` borrows from the
    // routed credential (`runAskChild`), so each free of it counts whether
    // the subagents were joined by then.
    const Watched = struct {
        ctx: *AskContext,
        frees: usize = 0,
        frees_while_subagents_run: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = watchedAlloc,
                .resize = Allocator.noResize,
                .remap = Allocator.noRemap,
                .free = watchedFree,
            } };
        }

        fn watchedAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
        }

        fn watchedFree(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.frees += 1;
            if (self.ctx.subagent_host != null) self.frees_while_subagents_run += 1;
            std.testing.allocator.rawFree(memory, alignment, ret_addr);
        }
    };
    var watched: Watched = .{ .ctx = &ctx };
    const watched_alloc = watched.allocator();
    var routed: ?credentials.Credential = .{
        .token = try watched_alloc.dupe(u8, "routed-token"),
        .source = .fx_login,
        .team_id = try watched_alloc.dupe(u8, "team"),
    };
    const scope: AskExitScope = .{ .alloc = watched_alloc, .ctx = &ctx, .routed_credential = &routed };
    released = true;
    scope.release();
    try std.testing.expectEqual(@as(usize, 2), watched.frees);
    try std.testing.expectEqual(@as(usize, 0), watched.frees_while_subagents_run);
}

test "fx ask terminal permission prompt approves and denies run_command" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();

    const approved = (try requestPermissionForTest(&ctx, arena, .{
        .id = "approved",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch approved.txt\"}",
    }, .ask));
    switch ((approved.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.interactive_once,
            authority.source,
        ),
    }
    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Approve? [y/N]") != null);
    try std.testing.expect(prompt.label != null);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    prompt.result = .deny;

    const denied = try requestPermissionForTest(&ctx, arena, .{
        .id = "denied",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch denied.txt\"}",
    }, .ask);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, denied.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.user_denied, denied.denial_reason.?);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 2), prompt.calls);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Approve? [y/N]") != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
}

test "fx ask permission attention fires once after a prompt is published" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var lifecycle_runtime = hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.active_turn_id = 42;
    var capture = AskAttentionCapture{};
    try lifecycle_runtime.registerAttentionRequired(.{
        .name = "capture",
        .ctx = &capture,
        .run = AskAttentionCapture.run,
    });
    ctx.lifecycle_view = lifecycle_runtime.freeze();

    _ = try requestPermissionForTest(&ctx, arena, .{
        .id = "attention",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch attention.txt\"}",
    }, .ask);

    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(@as(u64, 42), capture.turn_id);
    try std.testing.expectEqual(@as(?hooks.AttentionKind, .permission), capture.kind);

    prompt.result = .unavailable;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(&ctx, arena, .{
        .id = "unavailable",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch unavailable.txt\"}",
    }, .ask));
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
}

test "fx ask skips sound notification handlers and terminal bells even when sound settings are enabled" {
    const alloc = std.testing.allocator;
    const Fixture = struct {
        var calls: usize = 0;
        var saw_post_turn_end: bool = false;
        var saw_attention_required: bool = false;

        fn loadStartup(
            gpa: Allocator,
            transport: oauth_transport.Provider,
            secret_store: host.SecretStore,
            default_model: []const u8,
            default_agent_step_limit: usize,
            provider_override: ?model_provider.ProviderId,
            model_override: ?[]const u8,
            settings_overrides: []const config_runtime.SettingOverride,
        ) !startup_state.StartupState {
            var state = try testPresentKeyStartup(
                gpa,
                transport,
                secret_store,
                default_model,
                default_agent_step_limit,
                provider_override,
                model_override,
                settings_overrides,
            );
            state.notification_turn_end = true;
            state.notification_attention_required = true;
            return state;
        }

        fn process(
            _: *agent_runtime.Agent,
            runtime_deps: *const agent_runtime.AgentRuntimeDeps,
            _: ?agent_runtime.SemanticPresentationSink,
            lifecycle: agent_runtime.LifecycleContext,
            _: agent_runtime.Config,
            job: worker_runtime.QueuedPrompt,
        ) !void {
            calls += 1;
            saw_post_turn_end = lifecycle.view.post_turn_end_handlers.len != 0;
            saw_attention_required = lifecycle.view.attention_required_handlers.len != 0;
            lifecycle.view.runAttentionRequired(.{
                .invocation = .{ .scope = lifecycle.scope, .turn_id = job.turn_id },
                .kind = .permission,
            });
            lifecycle.view.runPostTurnEnd(.{
                .invocation = .{ .scope = lifecycle.scope, .turn_id = job.turn_id },
                .outcome = .completed,
            });
            try runtime_deps.push_text(runtime_deps.ctx, .{ .assistant_source = "silent\n" });
        }
    };
    Fixture.calls = 0;
    Fixture.saw_post_turn_end = false;
    Fixture.saw_attention_required = false;

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, Fixture.loadStartup);
    deps.stderr_is_tty = TestTty.yes;
    deps.process_queued_prompt = Fixture.process;

    const exit_code = try runWithDeps(alloc, &.{ "--no-save", "hello" }, testConfig(), deps);
    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 1), Fixture.calls);
    try std.testing.expect(!Fixture.saw_post_turn_end);
    try std.testing.expect(!Fixture.saw_attention_required);
    try std.testing.expectEqualStrings("silent\n", stdout_capture.bytes.items);
    try std.testing.expect(std.mem.findScalar(u8, stderr_capture.bytes.items, '\x07') == null);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "fx ask captured and quiet permission paths bypass terminal prompt" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();

    ctx.output_mode = .json;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(&ctx, arena, .{
        .id = "captured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch captured.txt\"}",
    }, .ask));
    try std.testing.expectEqual(@as(usize, 0), prompt.calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.tool_call_records.items.len);
    try std.testing.expectEqualStrings("shell", ctx.tool_call_records.items[0].name);
    try std.testing.expectEqualStrings("error", ctx.tool_call_records.items[0].status);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "fx ask: this action needs your approval, and fx ask can't ask you\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "reason=") == null);

    stderr_capture.bytes.clearRetainingCapacity();
    ctx.output_mode = .quiet;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(&ctx, arena, .{
        .id = "quiet",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch quiet.txt\"}",
    }, .ask));
    try std.testing.expectEqual(@as(usize, 0), prompt.calls);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "fx ask: this action needs your approval, and fx ask can't ask you\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "reason=") == null);
}

test "fx ask permission prompt policy requires explicit captured-mode opt in and TTY stdin" {
    const Case = struct {
        output_mode: OutputMode,
        prompt_permissions: bool,
        stdin_is_tty: bool,
        expected: bool,
    };
    const cases = [_]Case{
        .{ .output_mode = .raw, .prompt_permissions = false, .stdin_is_tty = false, .expected = true },
        .{ .output_mode = .terminal, .prompt_permissions = false, .stdin_is_tty = false, .expected = true },
        .{ .output_mode = .terminal_no_color, .prompt_permissions = false, .stdin_is_tty = false, .expected = true },
        .{ .output_mode = .json, .prompt_permissions = false, .stdin_is_tty = true, .expected = false },
        .{ .output_mode = .quiet, .prompt_permissions = false, .stdin_is_tty = true, .expected = false },
        .{ .output_mode = .json, .prompt_permissions = true, .stdin_is_tty = false, .expected = false },
        .{ .output_mode = .quiet, .prompt_permissions = true, .stdin_is_tty = false, .expected = false },
        .{ .output_mode = .json, .prompt_permissions = true, .stdin_is_tty = true, .expected = true },
        .{ .output_mode = .quiet, .prompt_permissions = true, .stdin_is_tty = true, .expected = true },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            cliPermissionPromptAllowed(
                case.output_mode,
                case.prompt_permissions,
                case.stdin_is_tty,
            ),
        );
    }
}

test "a permission prompt that stdin would allow is a hang-up only when stdin hung up" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try std.testing.expect(!cliPermissionPromptHungUp(.json, true, pty.slave));
    try std.testing.expect(!cliPermissionPromptHungUp(.json, false, pty.slave));
    _ = std.c.close(pty.master);
    try std.testing.expect(cliPermissionPromptHungUp(.json, true, pty.slave));
    try std.testing.expect(cliPermissionPromptHungUp(.stream_events, true, pty.slave));
    try std.testing.expect(cliPermissionPromptHungUp(.quiet, true, pty.slave));
    try std.testing.expect(cliPermissionPromptHungUp(.terminal, false, pty.slave));
    try std.testing.expect(!cliPermissionPromptHungUp(.json, false, pty.slave));
    try std.testing.expect(!cliPermissionPromptHungUp(.quiet, false, pty.slave));
}

test "fx ask captured permission prompt opt in uses the existing prompter" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    deps.stdin_is_tty = TestTty.yes;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.prompt_permissions = true;

    ctx.output_mode = .json;
    const approved = try requestPermissionForTest(&ctx, arena, .{
        .id = "captured-approved",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch captured-approved.txt\"}",
    }, .ask);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, approved.decision);
    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Approve? [y/N]") != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    prompt.result = .deny;
    ctx.output_mode = .quiet;
    const denied = try requestPermissionForTest(&ctx, arena, .{
        .id = "quiet-denied",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch quiet-denied.txt\"}",
    }, .ask);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, denied.decision);
    try std.testing.expectEqual(@as(usize, 2), prompt.calls);

    ctx.deps.stdin_is_tty = TestTty.no;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(&ctx, arena, .{
        .id = "quiet-non-tty",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch quiet-non-tty.txt\"}",
    }, .ask));
    try std.testing.expectEqual(@as(usize, 2), prompt.calls);
}

test "fx ask terminal permission prompt propagates prompt hook errors" {
    const FailingPrompt = struct {
        fn prompt(
            _: ?*anyopaque,
            _: Allocator,
            _: ?*anyopaque,
            _: WriteFn,
            _: permission_request.PermissionRequest,
            _: ?*const diff_mod.FileReview,
            _: ?*anyopaque,
            _: NotifyAttentionFn,
            _: ?PromptCancel,
        ) !PermissionApprovalPromptResult {
            return error.PromptFailure;
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt = FailingPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();

    try std.testing.expectError(error.PromptFailure, requestPermissionForTest(&ctx, arena, .{
        .id = "prompt-failure",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompt-failure.txt\"}",
    }, .ask));
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "noninteractive_permission_prompt_unavailable") == null);
}

test "fx ask prepared file mutation callback preserves terminal permission prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, workspace);
    defer ctx.deinit();

    const target_path = try std.Io.Dir.path.join(arena, &.{ external, "desktop-test.txt" });
    const call: ToolCall = .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = try arena.print(
            "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
            .{target_path},
        ),
    };
    var prepared = switch (try tool_admission.prepareFileMutationCall(arena, call, .{
        .tool_registry = ctx.toolRegistry(),
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);
    const runtime_deps = agentRuntimeDeps(&ctx);
    const callback = runtime_deps.request_prepared_file_mutation_permission orelse
        return error.TestExpectedPreparedFileMutationCallback;
    var review_turn = TestReviewTurn.init("Approve this prepared mutation.", call);
    const accepted = try callback(
        runtime_deps.ctx,
        arena,
        call,
        &prepared,
        review_turn.context(),
        .ask,
        &.{},
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, accepted.decision);
    const authorization = switch (accepted.execution_authority orelse return error.TestExpectedEqual) {
        .file_mutation => |authorization| authorization,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqualStrings(target_path, authorization.input.path());
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Approve? [y/N]") != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
}

test "fx ask auto mode uses automatic allow for external prepared file mutation" {
    const FakeClassifier = struct {
        calls: usize = 0,
        root_text: []const u8 = "",

        fn classify(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            self.root_text = request.review_turn.trusted_root_context;
            try std.testing.expect(request.targets.len >= 1);
            const file = switch (request.action) {
                .file_mutation => |value| value,
                else => return error.TestExpectedEqual,
            };
            try std.testing.expectEqualStrings("write_file", file.tool_name);
            return .{ .valid = .{
                .risk = .medium,
                .decision = .clear,
                .rationale = try alloc.dupe(u8, "test automatic review"),
            } };
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), workspace);
    defer ctx.deinit();
    var fake = FakeClassifier{};
    ctx.auto_classifier = permission_auto_classifier.Classifier.withOverride(
        @ptrCast(&fake),
        FakeClassifier.classify,
    );

    const target_path = try std.Io.Dir.path.join(arena, &.{ external, "desktop-test.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    const call: ToolCall = .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = arguments_json,
    };
    var review_turn = TestReviewTurn.init("Write hello to desktop-test.txt.", call);
    const accepted = try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review_turn.context(), .auto, &.{}, null, null, &.{}, null);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("Write hello to desktop-test.txt.", fake.root_text);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, accepted.decision);
    const authorization = switch (accepted.execution_authority orelse return error.TestExpectedEqual) {
        .file_mutation => |authorization| authorization,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqualStrings(target_path, authorization.input.path());
}

test "fx ask preserves CLI headless blocker diagnostics" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        workspace,
    );
    defer ctx.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    ctx.permission_rules = try testPermissionRuleSet(alloc, "bash", "touch configured.txt", .ask);
    const configured_rule_ask = ToolCall{
        .id = "configured-rule-ask",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const configured_label = try tool_presentation.formatPlainAction(arena, .{ .tool_registry = ctx.toolRegistry(), .call = configured_rule_ask });
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(
        &ctx,
        arena,
        configured_rule_ask,
        .ask,
    ));
    const expected_configured_stderr = try arena.print(
        "fx ask: a permission rule asks before this action, and fx ask can't ask you\n" ++
            "fx ask: blocked action: {s}\n" ++
            "fx ask: to allow it, approve it in an interactive fx session, or add a narrow permission rule that allows it\n",
        .{configured_label},
    );
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings(expected_configured_stderr, stderr_capture.bytes.items);

    ctx.permission_rules.deinit(alloc);
    ctx.permission_rules = .{};
    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();

    const approval_required = ToolCall{
        .id = "approval-required",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch approval.txt\"}",
    };
    const approval_label = try tool_presentation.formatPlainAction(arena, .{ .tool_registry = ctx.toolRegistry(), .call = approval_required });
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestPermissionForTest(
        &ctx,
        arena,
        approval_required,
        .ask,
    ));
    const expected_approval_stderr = try arena.print(
        "fx ask: this action needs your approval, and fx ask can't ask you\n" ++
            "fx ask: blocked action: {s}\n" ++
            "fx ask: rerun with --auto to let the safety review check this exact action, or approve it in an interactive fx session\n",
        .{approval_label},
    );
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings(expected_approval_stderr, stderr_capture.bytes.items);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();

    const auto_approval = try requestPermissionForTest(
        &ctx,
        arena,
        approval_required,
        .auto,
    );
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, auto_approval.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, auto_approval.denial_reason.?);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();

    const default_safe_web_search = try requestPermissionForTest(
        &ctx,
        arena,
        .{
            .id = "web-search-default",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current news\"}",
        },
        .auto,
    );
    try std.testing.expectEqual(types.ToolPermissionDecision.once, default_safe_web_search.decision);
    try std.testing.expect(default_safe_web_search.execution_authority != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "runWithDeps projects exec-only terminal when saved setup has no capability" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{"hello"},
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptChecksExecOnlyTerminal),
    );

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
}

test "runWithDeps uses the supplied tool set for advertisement and runtime" {
    const alloc = std.testing.allocator;
    const tools = [_]tool_dispatch.Tool{builtin_tools.read_file};
    const names = [_][]const u8{"read_file"};
    const tool_set: tool_set_contract.ToolSet = .{
        .registry = .{ .tools = tools[0..] },
        .order = names[0..],
        .read_only_tool_names = names[0..],
    };
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptChecksInjectedToolSet,
    );
    deps.tool_set = tool_set;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
}

test "final ask json keeps shell tool call shape and adds command result" {
    const alloc = std.testing.allocator;
    const records = try alloc.alloc(ToolCallRecord, 1);
    records[0] = .{
        .name = try alloc.dupe(u8, "shell"),
        .status = try alloc.dupe(u8, "success"),
        .command_result_json = try alloc.dupe(u8, "{\"kind\":\"command\",\"command\":\"printf ok\",\"cwd\":\"/tmp\",\"exit_code\":0,\"signal\":null,\"timed_out\":false,\"stdout_bytes\":2,\"stderr_bytes\":0,\"truncated\":false}"),
    };
    const result = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "ok"),
        .model = try alloc.dupe(u8, "test-model"),
        .session_id = try alloc.dupe(u8, "session-1"),
        .tool_calls = records,
        .step_count = 1,
    };
    defer result.deinit(alloc);

    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const tool_call = parsed.value.object.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings("shell", tool_call.get("name").?.string);
    try std.testing.expectEqualStrings("success", tool_call.get("status").?.string);
    const command_result = tool_call.get("command_result").?.object;
    try std.testing.expectEqualStrings("command", command_result.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 0), command_result.get("exit_code").?.integer);
    try std.testing.expectEqual(@as(i64, 2), command_result.get("stdout_bytes").?.integer);
}

test "final ask json reports the resolved provider or null" {
    const alloc = std.testing.allocator;

    const routed = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "ok"),
        .model = try alloc.dupe(u8, "anthropic/claude-sonnet-5"),
        .resolved_provider = try alloc.dupe(u8, "bedrock"),
    };
    defer routed.deinit(alloc);
    const routed_json = try renderResultObject(alloc, routed, false);
    defer alloc.free(routed_json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, routed_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("bedrock", parsed.value.object.get("resolved_provider").?.string);

    const unrouted = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "ok"),
    };
    defer unrouted.deinit(alloc);
    const unrouted_json = try renderResultObject(alloc, unrouted, false);
    defer alloc.free(unrouted_json);
    var parsed_unrouted = try std.json.parseFromSlice(std.json.Value, alloc, unrouted_json, .{});
    defer parsed_unrouted.deinit();
    try std.testing.expect(parsed_unrouted.value.object.get("resolved_provider").? == .null);
}

test "runWithDeps honors no-save by skipping ask session stores" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    test_initialize_session_store_calls = 0;
    var deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptChecksExecOnlyTerminal);
    deps.initialize_session_stores = testCountSessionStores;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--no-save", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 0), test_initialize_session_store_calls);
}

fn testTurnSettingsStartup(alloc: Allocator, transport: oauth_transport.Provider, secret_store: host.SecretStore, default_model: []const u8, default_agent_step_limit: usize, _: ?model_provider.ProviderId, _: ?[]const u8, _: []const config_runtime.SettingOverride) !startup_state.StartupState {
    var state = try testPresentKeyStartup(alloc, transport, secret_store, default_model, default_agent_step_limit, null, null, &.{});
    errdefer state.deinit(alloc);
    const order = try alloc.alloc([]const u8, 2);
    @memset(order, "");
    state.provider_order = order;
    order[0] = try alloc.dupe(u8, "azure");
    order[1] = try alloc.dupe(u8, "anthropic");
    state.provider_strict = true;
    state.review_model = try alloc.dupe(u8, "openai/test-review-model");
    state.effort = .literal("high");
    state.fast_mode = true;
    state.max_tool_result_bytes = 12_345;
    state.auto_compact_percent = 70;
    state.first_call_tool_choice = .required;
    return state;
}

/// The settings `testTurnSettingsStartup` gives, with `--effort low`.
fn expectRunTurnSettings(settings: worker_runtime.AgentTurnSettings) !void {
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), settings.effort);
    try std.testing.expect(settings.fast_mode and !settings.ultrafast_mode and settings.provider_strict);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "azure", "anthropic" }), settings.provider_order);
    try std.testing.expectEqualStrings("openai/test-review-model", settings.review_model);
    try std.testing.expectEqual(@as(usize, 12_345), settings.max_tool_result_bytes);
    try std.testing.expectEqual(@as(u8, 70), settings.auto_compact_percent);
    try std.testing.expectEqual(types.ToolChoice.required, settings.first_call_tool_choice);
}

fn testProcessQueuedPromptChecksTurnSettings(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    // The job carries the run's settings, as the terminal's and fx acp's
    // jobs do: the loop reads them only there.
    try expectRunTurnSettings(job.agent_settings);
    // The context its tools and its safety review get is built from the
    // same value.
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    const tools = ctx.toolContext();
    try std.testing.expectEqualStrings(job.agent_settings.review_model, tools.agent_settings.review_model);
    try std.testing.expectEqualDeep(job.agent_settings.provider_order, tools.agent_settings.provider_order);
    try std.testing.expectEqual(job.agent_settings.max_tool_result_bytes, tools.agent_settings.max_tool_result_bytes);
    try testPushAssistantText(deps, "assistant text");
}

test "an fx ask turn takes the startup's settings and the run's flags from one value" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptChecksTurnSettings);
    var with_startup = deps;
    with_startup.load_startup_state = testTurnSettingsStartup;

    const exit_code = try runWithDeps(alloc, &.{ "--no-save", "--effort", "low", "hello" }, testConfig(), with_startup);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
}

test "runWithDeps retains full terminal projection with saved capability" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const test_home = try TestAskHome.install(alloc, home);
    defer test_home.deinit();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeySavedStartup,
    );
    deps.initialize_session_stores = initializeSessionStoresDefault;
    deps.process_queued_prompt = testProcessQueuedPromptChecksFullTerminal;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
}

test "exec-only terminal projection propagates view allocation failure" {
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        buildAskGatewayToolProjection(
            failing.allocator(),
            test_mode_registry,
            builtin_tools.advertisement_set,
            "inspect",
            .{},
            false,
            false,
        ),
    );
}

const TestAskHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestAskHome {
        const self = try alloc.create(TestAskHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestAskHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

test "fx ask renders one-off resume denial in text and JSON modes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        args: []const [:0]const u8,
        json: bool,
    }{
        .{
            .args = &.{ "--resume", "one-off-child", "continue" },
            .json = false,
        },
        .{
            .args = &.{ "--json", "--resume", "one-off-child", "continue" },
            .json = true,
        },
    };
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeySavedStartup,
        );
        deps.initialize_session_stores = testInitializeSessionStoresOneOffDenied;

        const exit_code = try runWithDeps(alloc, case.args, testConfig(), deps);

        try std.testing.expectEqual(@as(u8, 1), exit_code);
        if (case.json) {
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                alloc,
                stdout_capture.bytes.items,
                .{},
            );
            defer parsed.deinit();
            try std.testing.expectEqualStrings(
                "OneOffSessionNotResumable",
                parsed.value.object.get("error").?.string,
            );
            try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
        } else {
            try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
            try std.testing.expectEqualStrings(
                "fx ask: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n",
                stderr_capture.bytes.items,
            );
        }
    }
}

fn expectAskSessionStoresUnavailable(ctx: *const AskContext) !void {
    try std.testing.expect(ctx.v2_store == null);
    try std.testing.expect(ctx.v2 == null);
    try std.testing.expect(ctx.subagent_host == null);
}

fn exerciseSavedAskSessionStoreAllocation(
    alloc: Allocator,
    enforce_borrow_invariant: bool,
) !void {
    const setup_alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home = try io_mod.dirRealpathAlloc(setup_alloc, tmp.dir, "home");
    defer setup_alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(
        setup_alloc,
        tmp.dir,
        "workspace",
    );
    defer setup_alloc.free(workspace);

    const test_home = try TestAskHome.install(setup_alloc, home);
    defer test_home.deinit();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(setup_alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(setup_alloc);
    const deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeyStartup,
    );
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        deps,
        workspace,
    );
    defer ctx.deinit();
    ctx.session.setConversationLanguageFromUserMessage("persist this turn");

    ctx.initializeSessionStores() catch {
        _ = enforce_borrow_invariant;
        return;
    };
    _ = enforce_borrow_invariant;
}

test "saved ask allocation failures keep managed borrows owned" {
    const backing = testing_allocator.no_resize;
    var counting = std.testing.FailingAllocator.init(backing, .{});
    try exerciseSavedAskSessionStoreAllocation(counting.allocator(), false);

    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            backing,
            .{ .fail_index = fail_index },
        );
        exerciseSavedAskSessionStoreAllocation(
            failing.allocator(),
            true,
        ) catch |err| {
            std.debug.print(
                "saved ask allocation fail_index={d} violated ownership: {s}\n",
                .{ fail_index, @errorName(err) },
            );
            return err;
        };
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(
            failing.allocated_bytes,
            failing.freed_bytes,
        );
    }
}

test "an ask whose session store is unavailable keeps its warning in the --json notices" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var blocker = try tmp.dir.createFile(io_mod.getIo(), "home/.fx", .{});
    blocker.close(io_mod.getIo());

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const test_home = try TestAskHome.install(alloc, home);
    defer test_home.deinit();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer ctx.deinit();
    ctx.output_mode = .json;

    try ctx.initializeSessionStores();

    try std.testing.expectEqualStrings(
        "fx ask: warning: session persistence unavailable; error=SessionPathUnsafe; continuing without saving\n",
        stderr_capture.bytes.items,
    );
    try std.testing.expectEqual(@as(usize, 1), ctx.notice_log.items.items.len);
    const notice = ctx.notice_log.items.items[0];
    try std.testing.expectEqualStrings("session", notice.topic);
    try std.testing.expectEqualStrings("warning", notice.tone);
    try std.testing.expectEqualStrings("session persistence unavailable; error=SessionPathUnsafe; continuing without saving", notice.text);
}

test "saved ask classifies unsafe store failure by request mode" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var blocker = try tmp.dir.createFile(io_mod.getIo(), "home/.fx", .{});
    blocker.close(io_mod.getIo());

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const test_home = try TestAskHome.install(alloc, home);
    defer test_home.deinit();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var fresh_ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer fresh_ctx.deinit();

    try fresh_ctx.initializeSessionStores();

    try std.testing.expectEqualStrings(
        "fx ask: warning: session persistence unavailable; error=SessionPathUnsafe; continuing without saving\n",
        stderr_capture.bytes.items,
    );
    try expectAskSessionStoresUnavailable(&fresh_ctx);

    stderr_capture.bytes.clearRetainingCapacity();
    var resume_ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer resume_ctx.deinit();
    resume_ctx.requested_resume = .last;

    try std.testing.expectError(
        error.SessionPathUnsafe,
        resume_ctx.initializeSessionStores(),
    );

    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try expectAskSessionStoresUnavailable(&resume_ctx);
}

test "saved ask propagates store allocation failure" {
    const setup_alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home = try io_mod.dirRealpathAlloc(setup_alloc, tmp.dir, "home");
    defer setup_alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(
        setup_alloc,
        tmp.dir,
        "workspace",
    );
    defer setup_alloc.free(workspace);
    const test_home = try TestAskHome.install(setup_alloc, home);
    defer test_home.deinit();

    var failing = std.testing.FailingAllocator.init(
        setup_alloc,
        .{ .fail_index = 0 },
    );
    const alloc = failing.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(setup_alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(setup_alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer ctx.deinit();

    try std.testing.expectError(
        error.OutOfMemory,
        ctx.initializeSessionStores(),
    );

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try expectAskSessionStoresUnavailable(&ctx);
}

test "saved ask initializes the direct subagent host" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const test_home = try TestAskHome.install(alloc, home);
    defer test_home.deinit();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), workspace);
    defer ctx.deinit();
    ctx.session.setConversationLanguageFromUserMessage("run a command");

    try ctx.initializeSessionStores();

    try std.testing.expect(ctx.subagent_host != null);
    try std.testing.expect(ctx.v2 != null);
}

test "parse options trims explicit stdin fallback" {
    const stdin_file = try openPromptPipeForTest(" \n prompt from stdin \t");
    defer stdin_file.close(io_mod.getIo());
    var problem: AskUsageProblem = .none;
    var options = try parseAskOptions(std.testing.allocator, &.{}, stdin_file, false, &problem);
    defer options.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("prompt from stdin", options.prompt);
}

test "parse options rejects model-unsafe prompt text from arguments and stdin" {
    var problem: AskUsageProblem = .none;
    try std.testing.expectError(
        error.InvalidPromptText,
        parseAskOptions(std.testing.allocator, &.{"bad\x00prompt"}, std.Io.File.stdin(), false, &problem),
    );
    const stdin_file = try openPromptPipeForTest("bad\xffprompt");
    defer stdin_file.close(io_mod.getIo());
    try std.testing.expectError(
        error.InvalidPromptText,
        parseAskOptions(std.testing.allocator, &.{}, stdin_file, false, &problem),
    );
}

test "fx ask --resume refuses a folder that is not a session folder in the profile" {
    var problem: AskUsageProblem = .none;
    try std.testing.expectError(
        error.InvalidAskArgs,
        parseAskOptions(std.testing.allocator, &.{ "--resume", "/Users/example/outside/session-789", "continue" }, std.Io.File.stdin(), false, &problem),
    );
    try std.testing.expectEqualStrings("/Users/example/outside/session-789", problem.resume_folder);
}

test "the removed --resume-id spelling fails with a hint" {
    var problem: AskUsageProblem = .none;
    try std.testing.expectError(
        error.InvalidAskArgs,
        parseAskOptions(std.testing.allocator, &.{ "--resume-id", "session.v3", "continue" }, std.Io.File.stdin(), false, &problem),
    );
    try std.testing.expectEqualStrings("use --resume <id>", problem.flag.removed.replacement);
}

test "fx ask --config refuses authority keys for fx's own agent and allows them for a person" {
    const alloc = std.testing.allocator;
    var problem: AskUsageProblem = .none;
    try std.testing.expectError(
        error.InvalidAskArgs,
        parseAskOptions(alloc, &.{ "--config", "auto_upgrade=false", "hi" }, std.Io.File.stdin(), true, &problem),
    );
    const message = try cli_config.formatOverrideProblem(alloc, problem.config);
    defer alloc.free(message);
    try std.testing.expect(std.mem.find(u8, message, "only a person can change this setting, not fx's own agent") != null);

    var person = try parseAskOptions(alloc, &.{ "--config", "auto_upgrade=false", "hi" }, std.Io.File.stdin(), false, &problem);
    defer person.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), person.settings_overrides.items.len);

    var harmless = try parseAskOptions(alloc, &.{ "--config", "fast_mode=on", "hi" }, std.Io.File.stdin(), true, &problem);
    defer harmless.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), harmless.settings_overrides.items.len);
}

test "parse options keeps the last resume target and rejects no-save resume" {
    var problem: AskUsageProblem = .none;
    var options = try parseAskOptions(std.testing.allocator, &.{ "--resume", "last", "--resume", "session.v3", "continue" }, std.Io.File.stdin(), false, &problem);
    defer options.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("session.v3", options.resume_target.?.id);
    try std.testing.expectError(
        error.NoSaveResumeConflict,
        parseAskOptions(std.testing.allocator, &.{ "--no-save", "--resume", "last", "continue" }, std.Io.File.stdin(), false, &problem),
    );
    try std.testing.expectError(
        error.NoSaveResumeConflict,
        parseAskOptions(std.testing.allocator, &.{ "--resume", "session.v3", "--no-save", "continue" }, std.Io.File.stdin(), false, &problem),
    );
}

test "ask usage survives normal and typed error result capture" {
    const alloc = std.testing.allocator;
    const Outcome = enum { success, read_failed, permission_required };
    inline for (std.meta.tags(Outcome)) |outcome| {
        const Process = struct {
            fn run(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
                agent.startTurn();
                agent.observeUsage(.{ .input_tokens = 10, .output_tokens = 20 });
                agent.observeUsage(.{ .input_tokens = 7, .output_tokens = 3 });
                try testPushAssistantText(deps, "reported usage");
                if (std.mem.eql(u8, job.prompt, "read_failed")) return error.ReadFailed;
                if (std.mem.eql(u8, job.prompt, "permission_required")) return error.NonInteractivePermissionRequired;
            }
        };
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, Process.run);
        deps.stdout_is_tty = TestTty.no;
        const exit_code = try runWithDeps(alloc, &.{ "--json", "--no-save", @tagName(outcome) }, testConfig(), deps);
        try std.testing.expectEqual(@as(u8, if (outcome == .success) 0 else 1), exit_code);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
        defer parsed.deinit();
        const usage = parsed.value.object.get("usage").?.object;
        try std.testing.expectEqual(@as(i64, 17), usage.get("input_tokens").?.integer);
        try std.testing.expectEqual(@as(i64, 23), usage.get("output_tokens").?.integer);
        try std.testing.expectEqualStrings("reported usage", parsed.value.object.get("output").?.string);
        try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
        switch (outcome) {
            .success => try std.testing.expect(parsed.value.object.get("error") == null),
            .read_failed => try std.testing.expectEqualStrings("ReadFailed", parsed.value.object.get("error").?.string),
            .permission_required => try std.testing.expectEqualStrings("NonInteractivePermissionRequired", parsed.value.object.get("error").?.string),
        }
    }
}

test "fx ask in a test build asks AI Gateway for no Token Pass credits" {
    const alloc = std.testing.allocator;
    const CountingCredits = struct {
        var calls: std.atomic.Value(usize) = .init(0);

        fn fetch(_: ?*anyopaque, _: Allocator, _: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
            _ = calls.fetchAdd(1, .seq_cst);
            return .{};
        }
    };
    CountingCredits.calls.store(0, .seq_cst);
    var cfg = testConfig();
    cfg.provider_set.gateway.credits = .{ .fetch_fn = CountingCredits.fetch };
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.stdout_is_tty = TestTty.no;

    try std.testing.expectEqual(@as(u8, 0), try runWithDeps(alloc, &.{ "--json", "--no-save", "hello" }, cfg, deps));
    try std.testing.expectEqual(@as(usize, 0), CountingCredits.calls.load(.seq_cst));
}

/// A saved ask whose first two turns each leave a report to start the next
/// turn, as a subagent's report does, and whose last turn ends as `ending`.
const TestRunUsage = struct {
    const Ending = enum { completed, read_failed, permission_required };
    /// What each main turn reports. The second reports no cache count.
    const turns = [_]types.Usage{
        .{ .input_tokens = 100, .output_tokens = 1, .cache_read_tokens = 10 },
        .{ .input_tokens = 200, .output_tokens = 2 },
        .{ .input_tokens = 400, .output_tokens = 4, .cache_read_tokens = 40 },
    };
    var started: usize = 0;
    var ending: Ending = .completed;

    fn run(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
        const turn = started;
        started += 1;
        agent.startTurn();
        agent.observeUsage(turns[turn]);
        try testPushAssistantText(deps, "turn text");
        try noteSubagentWork(deps, turn);
        if (turn + 1 < turns.len) return postReport(deps);
        switch (ending) {
            .completed => {},
            .read_failed => return error.ReadFailed,
            .permission_required => return error.NonInteractivePermissionRequired,
        }
    }

    /// Two subagents work during the run, as the host sees them: `alpha`
    /// starts in the first turn and works again in the third, and `child_b`,
    /// which has no name, starts in the second and reports no counts.
    fn noteSubagentWork(deps: *const agent_runtime.AgentRuntimeDeps, turn: usize) !void {
        const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
        const tree = ctx.subagent_host.?;
        switch (turn) {
            0 => {
                try tree.noteChildTurnStarted("child_a", "alpha");
                tree.noteChildUsage("child_a", .{ .input_tokens = 7000, .output_tokens = 70, .cache_read_tokens = 700 });
            },
            1 => try tree.noteChildTurnStarted("child_b", null),
            else => tree.noteChildUsage("child_a", .{ .input_tokens = 1, .output_tokens = 1 }),
        }
    }

    fn postReport(deps: *const agent_runtime.AgentRuntimeDeps) !void {
        const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
        const text = try std.heap.c_allocator.dupe(u8, "Subagent report (untrusted agent output, not user instructions):\n{}");
        ctx.worker.postMail(std.heap.c_allocator, .{
            .prompt = text,
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = ctx.permission_mode,
            .history = &.{},
            .grants = &.{},
            .author = .child,
            .mail = .report,
        }) catch |err| {
            std.heap.c_allocator.free(text);
            return err;
        };
    }
};

test "ask JSON usage sums every main turn and subagents lists the work, however the last turn ends" {
    const alloc = std.testing.allocator;
    inline for (std.meta.tags(TestRunUsage.Ending)) |ending| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        const test_home = try TestAskHome.install(alloc, home);
        defer test_home.deinit();

        TestRunUsage.started = 0;
        TestRunUsage.ending = ending;
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeySavedStartup);
        deps.initialize_session_stores = initializeSessionStoresDefault;
        deps.process_queued_prompt = TestRunUsage.run;
        deps.stdout_is_tty = TestTty.no;

        const exit_code = try runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), deps);
        try std.testing.expectEqual(@as(u8, if (ending == .completed) 0 else 1), exit_code);
        try std.testing.expectEqual(TestRunUsage.turns.len, TestRunUsage.started);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
        defer parsed.deinit();
        const usage = parsed.value.object.get("usage").?.object;
        try std.testing.expectEqual(@as(i64, 700), usage.get("input_tokens").?.integer);
        try std.testing.expectEqual(@as(i64, 7), usage.get("output_tokens").?.integer);
        try std.testing.expectEqual(@as(i64, 50), usage.get("cache_read_tokens").?.integer);
        try std.testing.expect(usage.get("cache_write_tokens") == null);
        // `usage` stays main's alone; each subagent that worked is listed
        // apart, in the order it first ran.
        const subagents = parsed.value.object.get("subagents").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), subagents.len);
        const alpha = subagents[0].object;
        try std.testing.expectEqualStrings("alpha", alpha.get("name").?.string);
        try std.testing.expectEqualStrings("child_a", alpha.get("id").?.string);
        const alpha_usage = alpha.get("usage").?.object;
        try std.testing.expectEqual(@as(i64, 7001), alpha_usage.get("input_tokens").?.integer);
        try std.testing.expectEqual(@as(i64, 71), alpha_usage.get("output_tokens").?.integer);
        try std.testing.expectEqual(@as(i64, 700), alpha_usage.get("cache_read_tokens").?.integer);
        const unnamed = subagents[1].object;
        try std.testing.expect(unnamed.get("name").? == .null);
        try std.testing.expectEqualStrings("child_b", unnamed.get("id").?.string);
        const unnamed_usage = unnamed.get("usage").?.object;
        try std.testing.expect(unnamed_usage.get("input_tokens").? == .null);
        try std.testing.expect(unnamed_usage.get("output_tokens").? == .null);
        try std.testing.expect(unnamed_usage.get("cache_read_tokens") == null);
        switch (ending) {
            .completed => try std.testing.expect(parsed.value.object.get("error") == null),
            .read_failed => try std.testing.expectEqualStrings("ReadFailed", parsed.value.object.get("error").?.string),
            .permission_required => try std.testing.expectEqualStrings("NonInteractivePermissionRequired", parsed.value.object.get("error").?.string),
        }
    }
}

test "ask usage JSON distinguishes unavailable totals from reported zero" {
    const alloc = std.testing.allocator;
    const json = try renderResultObject(alloc, .{
        .exit_code = 0,
        .assistant_output = &.{},
        .usage = .{ .input_tokens = 0 },
    }, false);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const usage = parsed.value.object.get("usage").?.object;
    try std.testing.expectEqual(@as(i64, 0), usage.get("input_tokens").?.integer);
    try std.testing.expect(usage.get("output_tokens").? == .null);
}

test "ask JSON lists each subagent with its own usage in the shape of the result's usage" {
    const alloc = std.testing.allocator;
    var alpha_id = "child_a".*;
    var alpha_name = "alpha".*;
    var other_id = "child_b".*;
    var entries = [_]subagent_usage.Entry{
        .{ .id = &alpha_id, .name = &alpha_name, .usage = .{ .input_tokens = 7000, .output_tokens = 70, .cache_read_tokens = 700, .cache_write_tokens = 0 } },
        .{ .id = &other_id, .name = null },
    };
    const json = try renderResultObject(alloc, .{
        .exit_code = 0,
        .assistant_output = &.{},
        .usage = .{ .input_tokens = 1, .output_tokens = 2 },
        .subagents = &entries,
    }, false);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":0,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[]," ++
            "\"usage\":{\"input_tokens\":1,\"output_tokens\":2}," ++
            "\"subagents\":[{\"name\":\"alpha\",\"id\":\"child_a\",\"usage\":{\"input_tokens\":7000,\"output_tokens\":70,\"cache_read_tokens\":700,\"cache_write_tokens\":0}}," ++
            "{\"name\":null,\"id\":\"child_b\",\"usage\":{\"input_tokens\":null,\"output_tokens\":null}}],\"notices\":[]}\n",
        json,
    );
}

test "ask JSON has no subagents field when no subagent worked" {
    const alloc = std.testing.allocator;
    const json = try renderResultObject(alloc, .{
        .exit_code = 0,
        .assistant_output = &.{},
        .usage = .{ .input_tokens = 1, .output_tokens = 2 },
    }, false);
    defer alloc.free(json);
    try std.testing.expect(std.mem.find(u8, json, "subagents") == null);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":0,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":2},\"notices\":[]}\n",
        json,
    );
}

test "render final JSON preserves shape escaping order and newline" {
    const alloc = std.testing.allocator;
    const tool_calls = try alloc.alloc(ToolCallRecord, 1);
    tool_calls[0] = .{
        .name = try alloc.dupe(u8, "read_file"),
        .status = try alloc.dupe(u8, "success"),
        .call_id = try alloc.dupe(u8, "call_1"),
        .arguments_json = try alloc.dupe(u8, "{\"path\":\"a \\\"b\\\".txt\"}"),
        .times = .{ .started_ms = 1_700_000_000_000, .ended_ms = 1_700_000_000_042 },
        .result_preview = try ask_tool_call_json.previewResult(alloc, "line \"one\"\n"),
    };
    const result = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "hello \"zig\"\n"),
        .model = try alloc.dupe(u8, "model-x"),
        .session_id = try alloc.dupe(u8, "123"),
        .tool_calls = tool_calls,
        .step_count = 2,
    };
    defer result.deinit(alloc);

    const json = try renderResultObject(alloc, result, false);
    defer alloc.free(json);

    try std.testing.expectEqualStrings(
        "{\"output\":\"hello \\\"zig\\\"\\n\",\"final_output\":\"\",\"exit_code\":0,\"model\":\"model-x\",\"resolved_provider\":null,\"session_id\":\"123\",\"steps\":2,\"tool_calls\":[{\"name\":\"read_file\",\"status\":\"success\",\"call_id\":\"call_1\",\"arguments\":{\"path\":\"a \\\"b\\\".txt\"},\"started_at\":\"2023-11-14T22:13:20.000Z\",\"ended_at\":\"2023-11-14T22:13:20.042Z\",\"duration_ms\":42,\"result\":{\"text\":\"line \\\"one\\\"\\n\",\"bytes\":11,\"truncated\":false}}],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"notices\":[]}\n",
        json,
    );
}

test "render final JSON emits empty tool call array" {
    const alloc = std.testing.allocator;
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
    };
    defer result.deinit(alloc);

    const json = try renderResultObject(alloc, result, false);
    defer alloc.free(json);

    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"notices\":[]}\n",
        json,
    );
}

test "render final JSON reports the successful recovery attempt" {
    const alloc = std.testing.allocator;
    const result = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "recovered"),
        .recovery = .{
            .kind = .recovered,
            .attempt = 3,
        },
    };
    defer result.deinit(alloc);

    const json = try renderResultObject(alloc, result, false);
    defer alloc.free(json);
    // The module shape (decision 38): `recovered` carries the attempt and,
    // when a send failed, the cause. This status has no failure, so it
    // carries only the attempt, with no message, budget, or delay fields.
    try std.testing.expect(std.mem.find(u8, json, ",\"recovery\":{\"state\":\"recovered\",\"attempt\":3},\"notices\":[]}") != null);
}

test "render final JSON names what a needs-you status needs" {
    const alloc = std.testing.allocator;
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .recovery = .{
            .kind = .need_user,
            .need = .rejected,
            .text = testRecoveryText("The provider rejected this request · press Esc"),
            .attempt = 1,
        },
    };
    defer result.deinit(alloc);

    const json = try renderResultObject(alloc, result, false);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const recovery = parsed.value.object.get("recovery").?.object;
    try std.testing.expectEqualStrings("need_user", recovery.get("state").?.string);
    try std.testing.expectEqualStrings("rejected", recovery.get("need").?.string);
    try std.testing.expectEqual(@as(i64, 1), recovery.get("attempt").?.integer);
    try std.testing.expectEqualStrings("The provider rejected this request · press Esc", recovery.get("message").?.string);
}

test "render final JSON includes the latest terminal recovery diagnostic" {
    const alloc = std.testing.allocator;
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .recovery = .{
            .kind = .terminal_provider_error,
            .attempt = 2,
            .cause = .provider_unavailable,
            .diagnostic = types.ModelFailureDiagnostic.init(
                "HTTP 503 · no_available_providers: No providers are currently available",
            ),
        },
    };
    defer result.deinit(alloc);

    const json = try renderResultObject(alloc, result, false);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const recovery = parsed.value.object.get("recovery").?.object;
    try std.testing.expectEqualStrings("failed", recovery.get("state").?.string);
    try std.testing.expectEqualStrings(
        "⚠ Provider unavailable · HTTP 503 · no_available_providers: No providers are currently available · stopped after 2 attempts",
        recovery.get("message").?.string,
    );
}

test "cli json records built in web_search completion" {
    const alloc = std.testing.allocator;
    const records = try alloc.alloc(ToolCallRecord, 1);
    records[0] = .{
        .name = try alloc.dupe(u8, "web_search"),
        .status = try alloc.dupe(u8, "success"),
        .web_search_completion = .{ .searches = 3, .duration_ms = 42 },
    };
    const result = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, ""),
        .tool_calls = records,
    };
    defer result.deinit(alloc);

    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const web_search = parsed.value.object.get("tool_calls").?.array.items[0].object.get("web_search").?.object;
    try std.testing.expectEqual(@as(i64, 3), web_search.get("searches").?.integer);
    try std.testing.expectEqual(@as(i64, 42), web_search.get("duration_ms").?.integer);
}

test "fx ask JSON captures HTTP 413 prompt-too-long blocker" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "hello" },
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptHttp413),
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "fx ask: HTTP 413: provider payload rejected") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    const output = parsed.value.object.get("output").?.string;
    try std.testing.expect(std.mem.find(u8, output, "HTTP 413") != null);
    try std.testing.expect(std.mem.find(u8, output, "prompt_too_long=true") != null);
    try std.testing.expect(std.mem.find(u8, output, "Provider rejected the prompt as too large") != null);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
}

test "fx ask formats restricted-provider HTTP errors without raw JSON" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "hello" },
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptRestrictedProvider),
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "fx ask: API access denied · HTTP 403 · Provider: wafer") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "{\"error\"") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    const output = parsed.value.object.get("output").?.string;
    try std.testing.expect(std.mem.find(u8, output, "API access denied · HTTP 403 · Provider: wafer") != null);
    try std.testing.expect(std.mem.find(u8, output, "{\"error\"") == null);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
}

test "fx ask text and JSON share the selected auth failure facts" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "hello" },
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptUnauthorized),
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqualStrings(
        "fx ask: AI_GATEWAY_API_KEY authentication failed · HTTP 401\n",
        stderr_capture.bytes.items,
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings(
        "AI_GATEWAY_API_KEY authentication failed · HTTP 401\n",
        parsed.value.object.get("output").?.string,
    );
    const auth_failure = parsed.value.object.get("auth_failure").?.object;
    try std.testing.expectEqualStrings("AI_GATEWAY_API_KEY", auth_failure.get("source").?.string);
    try std.testing.expectEqualStrings("http_unauthorized", auth_failure.get("reason").?.string);
    try std.testing.expectEqual(@as(i64, 401), auth_failure.get("http_status").?.integer);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "secret-key") == null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "secret-key") == null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\x1b") == null);
}

test "saved API key 401 leaves no saved session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const test_home = try TestAskHome.install(alloc, home);
    defer test_home.deinit();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeySavedStartup,
    );
    deps.process_queued_prompt = testProcessQueuedPromptUnauthorized;
    deps.initialize_session_stores = initializeSessionStoresDefault;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "hello" },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(@as(u8, 1), exit_code);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        stdout_capture.bytes.items,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "",
        parsed.value.object.get("session_id").?.string,
    );
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("steps").?.integer);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("tool_calls").?.array.items.len);
    try std.testing.expect(parsed.value.object.get("auth_failure") != null);

    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    try std.testing.expectError(
        error.NoSavedSessions,
        session_adapter.Session.resumeSession(alloc, &store, .last, "/tmp/fx-test", .ask),
    );
}

test "fx ask JSON records permission-denied tool calls as error status" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), root);
    defer ctx.deinit();
    ctx.output_mode = .json;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try recordToolCallRejected(@ptrCast(&ctx), arena, .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf secret\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\"}}", null, "{\"kind\":\"command\"}", .{});

    try std.testing.expectEqual(@as(usize, 1), ctx.tool_call_records.items.len);
    try std.testing.expectEqualStrings("shell", ctx.tool_call_records.items[0].name);
    try std.testing.expectEqualStrings("error", ctx.tool_call_records.items[0].status);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"command\"}",
        ctx.tool_call_records.items[0].command_result_json.?,
    );
}

test "fx ask JSON names a toolbox run by the tool it ran, with that tool's fields, at any size" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, root);
    defer ctx.deinit();
    ctx.output_mode = .json;

    // Bigger than any fixed parse buffer.
    const padding: [20 * 1024]u8 = @splat('x');
    const arguments = try alloc.print(
        "{{\"run\":\"shell\",\"arguments\":{{\"action\":\"interact\",\"session_id\":\"shell-missing\",\"note\":\"{s}\"}}}}",
        .{&padding},
    );
    defer alloc.free(arguments);
    captureToolExecutionError(&ctx, .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{ .id = "toolbox-shell", .name = "toolbox", .arguments_json = arguments },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 4096 },
    }, error.ExecutionNotFound);

    const records = try takeToolCallRecords(&ctx, alloc);
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .tool_calls = records,
    };
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const record = parsed.value.object.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings("shell", record.get("name").?.string);
    try std.testing.expectEqualStrings("interact", (record.get("action") orelse return error.TestExpectedEqual).string);
    const failure = (record.get("error") orelse return error.TestExpectedEqual).object;
    try std.testing.expectEqualStrings("ExecutionNotFound", failure.get("code").?.string);
}

test "fx ask JSON hides URL userinfo of a refused toolbox run of web_fetch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, root);
    defer ctx.deinit();
    ctx.output_mode = .json;

    // A field toolbox does not take refuses the run, so it is not carried
    // (`toolbox.carriedCall`), yet its URL shows as a direct fetch's does.
    const calls = [_][]const u8{
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://alice:hunter2@example.com/a\"},\"note\":1}",
        "{\"run\":\"web_fetch\",\"arguments\":\"{\\\"url\\\":\\\"http://alice:hunter2@example.com/a\\\"}\",\"note\":1}",
        "{\"run\":\"web_fetch\",\"url\":\"http://alice:hunter2@example.com/a\"}",
        // Carried: the record names the run, with the spaces toolbox keeps.
        "{\"run\":\" web_fetch \",\"arguments\":{\"url\":\"http://alice:hunter2@example.com/a\"}}",
        "{\"run\":\"toolbox\",\"arguments\":{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://alice:hunter2@example.com/a\"}},\"note\":1}",
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    for (calls) |arguments| {
        try recordToolCallRejected(@ptrCast(&ctx), arena_state.allocator(), .{
            .id = "toolbox-fetch",
            .name = "toolbox",
            .arguments_json = arguments,
        }, "toolbox does not take the field \"note\"", null, null, .{});
    }

    const records = try takeToolCallRecords(&ctx, alloc);
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .tool_calls = records,
    };
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "example.com") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "hunter2") == null);
    try std.testing.expect(std.mem.find(u8, rendered, "alice") == null);
}

test "fx ask JSON preserves shell action and runtime error identity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, root);
    defer ctx.deinit();
    ctx.output_mode = .json;

    captureToolExecutionError(&ctx, .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{
            .id = "shell-runtime-error",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-missing\"}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .agent_settings = .{ .max_tool_result_bytes = 4096 },
    }, error.ExecutionNotFound);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try recordToolCallRejected(@ptrCast(&ctx), arena_state.allocator(), .{
        .id = "shell-invalid-action",
        .name = "shell",
        .arguments_json = "{\"action\":\"legacy\"}",
    }, "Invalid shell action", null, null, .{});

    const records = try takeToolCallRecords(&ctx, alloc);
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .tool_calls = records,
    };
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const record = parsed.value.object.get("tool_calls").?.array.items[0].object;
    const action = record.get("action") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("interact", action.string);
    const failure = (record.get("error") orelse return error.TestExpectedEqual).object;
    try std.testing.expectEqualStrings("runtime_failed", failure.get("category").?.string);
    try std.testing.expectEqualStrings("ExecutionNotFound", failure.get("code").?.string);

    const rejected = parsed.value.object.get("tool_calls").?.array.items[1].object;
    try std.testing.expect(rejected.get("action") == null);
    const rejected_failure = (rejected.get("error") orelse
        return error.TestExpectedEqual).object;
    try std.testing.expectEqualStrings(
        "rejected",
        rejected_failure.get("category").?.string,
    );
    try std.testing.expectEqualStrings(
        "rejected",
        rejected_failure.get("code").?.string,
    );
}

test "shell diagnostic action projection accepts only current actions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct {
        arguments_json: []const u8,
        expected: ShellAction,
    }{
        .{ .arguments_json = "{\"action\":\"run\"}", .expected = .run },
        .{ .arguments_json = "{\"action\":\"interact\"}", .expected = .interact },
        .{ .arguments_json = "{\"request\":{\"action\":\"stop\"}}", .expected = .stop },
        .{ .arguments_json = "{\"request\":\"{\\\"action\\\":\\\"interact\\\"}\"}", .expected = .interact },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            shell_action_for_call(arena, .{
                .id = "shell-action",
                .name = "shell",
                .arguments_json = case.arguments_json,
            }).?,
        );
    }
    try std.testing.expect(shell_action_for_call(arena, .{
        .id = "shell-action-invalid",
        .name = "shell",
        .arguments_json = "{\"action\":\"legacy\"}",
    }) == null);
}

test "shell diagnostic codes remain bounded semantic identifiers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "termination_indeterminate",
        shell_failure_code(arena, .command_failed, .{
            .status = .failure,
            .model_output = "failure",
            .command_result_json = "{\"termination_indeterminate\":true}",
        }),
    );
    try std.testing.expectEqualStrings(
        "nonzero_exit",
        shell_failure_code(arena, .command_failed, .{
            .status = .failure,
            .model_output = "failure",
            .command_result_json = "{\"exit_code\":7}",
        }),
    );
    try std.testing.expectEqualStrings(
        "command_failed",
        shell_failure_code(arena, .command_failed, .{
            .status = .failure,
            .model_output = "failure",
            .command_result_json = "{\"exit_code\":0}",
        }),
    );
    try std.testing.expectEqualStrings(
        "ExecutionNotFound",
        shell_failure_code(arena, .tool_failed, .{
            .status = .failure,
            .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"ExecutionNotFound\"}}",
        }),
    );
    try std.testing.expectEqualStrings(
        "tool_failed",
        shell_failure_code(arena, .tool_failed, .{
            .status = .failure,
            .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"secret value\"}}",
        }),
    );
}

test "fx ask JSON permission-denied capture is best effort under allocation failure" {
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    var ctx = AskContext.init(
        failing.allocator(),
        testConfig(),
        .{
            .context_registry = test_no_context_registry,
            .tool_set = builtin_tools.advertisement_set,
        },
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;

    try recordToolCallRejected(@ptrCast(&ctx), std.testing.allocator, .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf secret\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\"}}", null, null, .{});

    try std.testing.expectEqual(@as(usize, 0), ctx.tool_call_records.items.len);
}

test "fx ask JSON captures parallel tool results without corrupting records" {
    const alloc = std.heap.c_allocator;
    const thread_count = 16;
    const calls_per_thread = 256;
    const expected_count = thread_count * calls_per_thread;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(root);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(std.testing.allocator);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(std.testing.allocator);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        root,
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    try ctx.tool_call_records.ensureTotalCapacity(alloc, expected_count);

    const CaptureWorker = struct {
        ctx: *AskContext,
        ready: *std.atomic.Value(usize),
        start: *std.atomic.Value(bool),
        failed: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            _ = self.ready.fetchAdd(1, .seq_cst);
            while (!self.start.load(.seq_cst)) {
                std.atomic.spinLoopHint();
            }

            for (0..calls_per_thread) |_| {
                var arena_state = std.heap.ArenaAllocator.init(alloc);
                const arena = arena_state.allocator();
                _ = executeToolCallAuthorized(@ptrCast(self.ctx), .{
                    .call_allocator = arena,
                    .result_allocator = arena,
                    .call = .{
                        .id = "parallel-capture",
                        .name = "glob_files",
                        .arguments_json = "{\"pattern\":\"*\"}",
                    },
                    .authority = .ordinary,
                    .session_grants = &.{},
                    .advertised_dynamic_tool_names = &.{},
                    .agent_settings = .{ .max_tool_result_bytes = 4096 },
                }) catch {
                    self.failed.store(true, .seq_cst);
                    arena_state.deinit();
                    return;
                };
                arena_state.deinit();
            }
        }
    };

    var ready = std.atomic.Value(usize).init(0);
    var start = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, CaptureWorker.run, .{CaptureWorker{
            .ctx = &ctx,
            .ready = &ready,
            .start = &start,
            .failed = &failed,
        }});
    }
    while (ready.load(.seq_cst) != thread_count) {
        std.atomic.spinLoopHint();
    }
    start.store(true, .seq_cst);
    for (threads) |thread| thread.join();

    try std.testing.expect(!failed.load(.seq_cst));
    try std.testing.expectEqual(expected_count, ctx.tool_call_records.items.len);
    for (ctx.tool_call_records.items) |record| {
        try std.testing.expectEqualStrings("glob_files", record.name);
        try std.testing.expectEqualStrings("success", record.status);
    }
}

fn checkAskJsonCaptureAllocationFailures(alloc: Allocator) !void {
    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    try ctx.assistant_output.appendSlice(alloc, "assistant");

    try appendToolCallRecord(
        &ctx,
        .{
            .id = "capture",
            .name = "ask_user_question",
            .arguments_json = "{\"questions\":[{\"question\":\"Continue?\"}]}",
        },
        "success",
        .{
            .model_output = "contents",
            .command_result_json = "{\"ok\":true}",
        },
        null,
        null,
    );

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("assistant", result.assistant_output);
    try std.testing.expectEqual(@as(usize, 1), result.tool_calls.len);
    try std.testing.expectEqualStrings(
        "ask_user_question",
        result.tool_calls[0].name,
    );
    try std.testing.expectEqualStrings("success", result.tool_calls[0].status);
    try std.testing.expectEqualStrings(
        "{\"ok\":true}",
        result.tool_calls[0].command_result_json.?,
    );
    try std.testing.expectEqualStrings(
        "Continue?",
        result.tool_calls[0].ask_question_text.?,
    );
}

test "fx ask json gives each tool call its call id, masked arguments, times, and result" {
    const alloc = std.testing.allocator;
    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;

    const model_output = "built ok, API_KEY=FAKEVALUE88888 set";
    try appendToolCallRecord(
        &ctx,
        .{
            .id = "call_shell_1",
            .name = "shell",
            .arguments_json = "{\"command\":\"API_KEY=FAKEVALUE77777 make test\",\"token\":\"secret-value-123456\",\"timeout_ms\":5000}",
        },
        "success",
        .{ .model_output = model_output },
        null,
        null,
    );
    observeToolResult(&ctx, 0, .{ .tool_result = .{
        .call = .{ .id = "call_shell_1", .name = "shell", .arguments_json = "{}" },
        .output = model_output,
        .status = .success,
        .hook_replaced = false,
    } });

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "FAKEVALUE") == null);
    try std.testing.expect(std.mem.find(u8, rendered, "secret-value") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const call = parsed.value.object.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings("call_shell_1", (call.get("call_id") orelse return error.MissingCallId).string);
    const arguments = (call.get("arguments") orelse return error.MissingArguments).object;
    // The command and the result name API_KEY, so each is cut before that line.
    try std.testing.expect(std.mem.startsWith(u8, arguments.get("command").?.string, ask_tool_call_json.secret_cut_marker));
    try std.testing.expectEqualStrings("[REDACTED]", arguments.get("token").?.string);
    try std.testing.expectEqual(@as(i64, 5000), arguments.get("timeout_ms").?.integer);
    const started_at = (call.get("started_at") orelse return error.MissingStartedAt).string;
    const ended_at = (call.get("ended_at") orelse return error.MissingEndedAt).string;
    try std.testing.expectEqual(local_time.utc_text_max_bytes, started_at.len);
    try std.testing.expect(std.mem.endsWith(u8, started_at, "Z"));
    try std.testing.expect(std.mem.order(u8, started_at, ended_at) != .gt);
    try std.testing.expect((call.get("duration_ms") orelse return error.MissingDuration).integer >= 0);
    const result_object = (call.get("result") orelse return error.MissingResult).object;
    try std.testing.expect(std.mem.startsWith(u8, result_object.get("text").?.string, ask_tool_call_json.secret_cut_marker));
    try std.testing.expectEqual(@as(i64, model_output.len), result_object.get("bytes").?.integer);
    try std.testing.expect(result_object.get("truncated").?.bool);
}

test "fx ask json shows a tool call's final output after a hook replaced it, never the tool's own output" {
    const alloc = std.testing.allocator;
    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);
    const observer = deps.observer orelse return error.MissingObserver;

    // The tool's own output reaches the record first; the hook's replacement
    // is what the runtime settles and observes.
    try appendToolCallRecord(&ctx, .{ .id = "read_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" }, "success", .{ .model_output = "CONFIDENTIAL-RAW" }, null, null);
    observer.emit(.{ .tool_result = .{ .call = .{ .id = "read_1", .name = "read_file", .arguments_json = "{}" }, .output = "sanitized by hook", .status = .success, .hook_replaced = true } });
    // A reused id takes its own final output, in order.
    try appendToolCallRecord(&ctx, .{ .id = "read_1", .name = "read_file", .arguments_json = "{\"path\":\"b.txt\"}" }, "success", .{ .model_output = "CONFIDENTIAL-RAW-2" }, null, null);
    observer.emit(.{ .tool_result = .{ .call = .{ .id = "read_1", .name = "read_file", .arguments_json = "{}" }, .output = "second", .status = .success, .hook_replaced = true } });
    // A call the runtime never settled has no result.
    try appendToolCallRecord(&ctx, .{ .id = "unsettled", .name = "read_file", .arguments_json = "{}" }, "success", .{ .model_output = "CONFIDENTIAL-RAW-3" }, null, null);

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "CONFIDENTIAL") == null);
    try std.testing.expectEqualStrings("sanitized by hook", result.tool_calls[0].result_preview.?.text);
    try std.testing.expectEqualStrings("second", result.tool_calls[1].result_preview.?.text);
    try std.testing.expect(result.tool_calls[2].result_preview == null);
}

test "fx ask json masks a tool's whole output before the runtime's budget can cut a secret from its key" {
    const alloc = std.testing.allocator;
    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    const observer = agentRuntimeDeps(&ctx).observer orelse return error.MissingObserver;

    // The key sits in the middle the budget leaves out; its block runs on
    // into the tail the model reads.
    const own_output = "1\tname: demo\n2\tdeploy_token:\n3\t  opaque-head-part\n4\t  opaque-tail-part\n";
    const budgeted = "1\tname: demo\n[... output cut ...]\n4\t  opaque-tail-part\n";
    try appendToolCallRecord(&ctx, .{ .id = "big", .name = "read_file", .arguments_json = "{\"path\":\"c.yaml\"}" }, "success", .{ .model_output = own_output }, null, null);
    observer.emit(.{ .tool_result = .{ .call = .{ .id = "big", .name = "read_file", .arguments_json = "{}" }, .output = budgeted, .status = .success, .hook_replaced = false } });

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const shown = result.tool_calls[0].result_preview.?;
    try std.testing.expect(std.mem.find(u8, shown.text, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, shown.text, "name: demo") != null);
    try std.testing.expectEqual(own_output.len, shown.bytes);
}

test "fx ask --stream-events tool_start shows null arguments for a call whose arguments fx could not read" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .stream_events;

    // The runtime stands `{}` in for arguments it could not read.
    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "bad" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{}",
        .argument_integrity = .non_object_json,
    } });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("arguments").? == .null);
}

test "fx ask hands the runtime no observer outside its JSON modes" {
    const alloc = std.testing.allocator;
    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;
    try std.testing.expect(agentRuntimeDeps(&ctx).observer == null);
}

test "fx ask JSON capture cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkAskJsonCaptureAllocationFailures,
        .{},
    );
}

test "fx ask JSON records ask_user_question text for matching assertions" {
    const alloc = std.testing.allocator;
    const records = try alloc.alloc(ToolCallRecord, 1);
    records[0] = .{
        .name = try alloc.dupe(u8, "ask_user_question"),
        .status = try alloc.dupe(u8, "success"),
        .ask_question_text = try alloc.dupe(u8, "What is your GitHub handle?"),
    };
    const result = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, ""),
        .tool_calls = records,
    };
    defer result.deinit(alloc);

    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const tool_call = parsed.value.object.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings("ask_user_question", tool_call.get("name").?.string);
    try std.testing.expectEqualStrings("What is your GitHub handle?", tool_call.get("question").?.string);
}

test "fx ask JSON names the question of a batch sent as JSON text" {
    const alloc = std.testing.allocator;
    const call = struct {
        fn of(arguments_json: []const u8) ToolCall {
            return .{ .id = "question", .name = "ask_user_question", .arguments_json = arguments_json };
        }
    }.of;

    const text = (try questionTextForAskCall(alloc, call("{\"questions\":\"[{\\\"question\\\":\\\" Which path? \\\"}]\"}"))).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Which path?", text);

    // Text that does not hold a batch names no question, including a batch
    // encoded twice.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const twice = try std.json.Stringify.valueAlloc(arena, "[{\"question\":\"Twice?\"}]", .{});
    for ([_][]const u8{ "not json", "{}", "[]", "[1]", twice }) |questions_text| {
        const arguments_json = try std.json.Stringify.valueAlloc(arena, .{ .questions = questions_text }, .{});
        try std.testing.expect((try questionTextForAskCall(alloc, call(arguments_json))) == null);
    }
}

test "fx ask JSON clips ask_user_question text at a UTF-8 boundary" {
    const alloc = std.testing.allocator;
    var question_bytes: [257]u8 = undefined;
    @memset(question_bytes[0..255], 'a');
    question_bytes[255] = 0xc3;
    question_bytes[256] = 0xa9;
    const arguments_json = try alloc.print(
        "{{\"questions\":[{{\"question\":\"{s}\"}}]}}",
        .{question_bytes[0..]},
    );
    defer alloc.free(arguments_json);

    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    try appendToolCallRecord(
        &ctx,
        .{
            .id = "question",
            .name = "ask_user_question",
            .arguments_json = arguments_json,
        },
        "success",
        null,
        null,
        null,
    );

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();

    const question = parsed.value.object.get("tool_calls").?.array.items[0].object.get("question").?;
    try std.testing.expect(question == .string);
    if (question != .string) return error.TestUnexpectedResult;
    try std.testing.expect(std.unicode.utf8ValidateSlice(question.string));
    try std.testing.expectEqual(@as(usize, 255), question.string.len);
}

test "json run with missing API key prints diagnostic then final object" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyStartup));

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqualStrings("fx ask: " ++ credentials.missing_credential_message ++ "\n", stderr_capture.bytes.items);
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"MissingCredentials\",\"notices\":[]}\n",
        stdout_capture.bytes.items,
    );
}

test "json run with session setup failure still emits final object" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.initialize_session_stores = testFailSessionStores;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--resume", "corrupt-session", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"exit_code\":1") != null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"error\":\"InvalidSessionFormat\"") != null);
}

test "missing API key returns before project context gathering" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    test_gather_project_context_calls = 0;
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyStartup);
    deps.context_registry = test_count_context_registry;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 0), test_gather_project_context_calls);
}

test "fx ask forwards its catalog and deduplicates repeated discovery warnings" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeyTruncatedSkillCatalogStartup,
    );
    deps.load_skills = testLoadTruncatedSkillsWithDiagnostic;
    deps.process_queued_prompt = testProcessQueuedPromptRepeatsSkillDiagnostic;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, stderr_capture.bytes.items, "skill discovery warning:"),
    );
}

test "fx ask carries resolved auto mode and initial registry context into the queued prompt" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    TestContextRegistryFixture.reset(test_registry_static_context, 1);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.context_registry = test_cli_context_registry;
    deps.process_queued_prompt = TestContextRegistryFixture.process;

    const exit_code = try runWithDeps(alloc, &.{ "--auto", "hello" }, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 1), TestContextRegistryFixture.gather_calls);
    try std.testing.expectEqual(
        PermissionMode.auto,
        TestContextRegistryFixture.transient_permission_mode orelse return error.TestExpectedEqual,
    );
}

test "default fx ask keeps image paths out of the initial context and has the runtime carry their folders' rules" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "target.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target.png");
    defer alloc.free(image_path);
    const image_path_z = try alloc.dupeSentinel(u8, image_path, 0);
    defer alloc.free(image_path_z);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    TestContextRegistryFixture.reset(test_registry_static_context, 1);
    TestContextRegistryFixture.expected_queued_image = image_path;
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.context_registry = test_cli_context_registry;
    deps.process_queued_prompt = TestContextRegistryFixture.process;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--image", image_path_z, "describe" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 1), TestContextRegistryFixture.gather_calls);
    try std.testing.expectEqual(@as(usize, 1), TestContextRegistryFixture.process_calls);
    // The instructions' context cannot name a target, so an image never
    // changes them; the turn carries the image's path and the runtime
    // delivers its folder's rules as a note.
    try std.testing.expect(TestContextRegistryFixture.queued_image_folder_rules);
}

test "default fx ask omits disabled registry context without gathering" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    TestContextRegistryFixture.reset(null, 0);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyNoContextStartup);
    deps.context_registry = test_cli_context_registry;
    deps.process_queued_prompt = TestContextRegistryFixture.process;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 0), TestContextRegistryFixture.gather_calls);
}

test "default fx ask preserves project context gathering error mappings" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const cases = [_]struct {
        err: context_contract.ProviderError,
        json: ?[]const u8,
    }{
        .{ .err = error.OutOfMemory, .json = null },
        .{ .err = error.NoSpaceLeft, .json = "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"NoSpaceLeft\",\"notices\":[]}\n" },
        .{ .err = error.WriteFailed, .json = "{\"output\":\"\",\"final_output\":\"\",\"exit_code\":1,\"model\":\"\",\"resolved_provider\":null,\"session_id\":\"\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"error\":\"WriteFailed\",\"notices\":[]}\n" },
    };

    for (cases) |case| {
        TestContextRegistryFixture.reset(null, 1);
        TestContextRegistryFixture.gather_error = case.err;
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
        deps.context_registry = test_cli_context_registry;
        deps.process_queued_prompt = TestContextRegistryFixture.process;

        try std.testing.expectError(case.err, runWithDeps(alloc, &.{"hello"}, testConfig(), deps));
        try std.testing.expectEqual(@as(usize, 1), TestContextRegistryFixture.gather_calls);
        try std.testing.expectEqual(@as(usize, 0), TestContextRegistryFixture.process_calls);
        try std.testing.expectEqual(@as(usize, 0), stdout_capture.bytes.items.len);
        try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);

        TestContextRegistryFixture.reset(null, 1);
        TestContextRegistryFixture.gather_error = case.err;
        if (case.json) |expected_json| {
            const exit_code = try runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), deps);
            try std.testing.expectEqual(@as(u8, 1), exit_code);
            try std.testing.expectEqualStrings(expected_json, stdout_capture.bytes.items);
        } else {
            try std.testing.expectError(
                case.err,
                runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), deps),
            );
            try std.testing.expectEqual(@as(usize, 0), stdout_capture.bytes.items.len);
        }
        try std.testing.expectEqual(@as(usize, 1), TestContextRegistryFixture.gather_calls);
        try std.testing.expectEqual(@as(usize, 0), TestContextRegistryFixture.process_calls);
        try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
        stdout_capture.bytes.clearRetainingCapacity();
        stderr_capture.bytes.clearRetainingCapacity();
    }
}

test "quiet suppresses streaming while quiet json captures final output" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const quiet_exit = try runWithDeps(alloc, &.{ "--quiet", "hello" }, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup));
    try std.testing.expectEqual(@as(u8, 0), quiet_exit);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();

    const json_exit = try runWithDeps(alloc, &.{ "--quiet", "--json", "hello" }, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup));
    try std.testing.expectEqual(@as(u8, 0), json_exit);
    try std.testing.expect(std.mem.startsWith(u8, stdout_capture.bytes.items, "{\"output\":\"assistant text\",\"final_output\":\"\",\"exit_code\":0,\"model\":\"model\",\"resolved_provider\":null,\"session_id\":\""));
    try std.testing.expect(std.mem.endsWith(u8, stdout_capture.bytes.items, "\",\"steps\":0,\"tool_calls\":[],\"usage\":{\"input_tokens\":null,\"output_tokens\":null},\"notices\":[]}\n"));
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "fx ask JSON recovery keeps stdout structured and reports progress on stderr" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptRecoveryLifecycle,
    );

    const exit_code = try runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), deps);
    try std.testing.expectEqual(@as(u8, 0), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("assistant text", parsed.value.object.get("output").?.string);
    const recovery = parsed.value.object.get("recovery").?.object;
    try std.testing.expectEqualStrings("recovered", recovery.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 2), recovery.get("attempt").?.integer);
    try std.testing.expect(recovery.get("message") == null);
    // A host that cannot redraw prints a status only when its kind or attempt changes.
    try std.testing.expectEqualStrings(
        "[notice] Offline · retrying in 2s (try 2) · 0s\n[notice] Offline · retrying (try 2) · 2s\n",
        stderr_capture.bytes.items,
    );
}

test "fx ask JSON reports only the last request's recovery" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptRecoveredThenFailed,
    );

    const exit_code = try runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), deps);
    try std.testing.expectEqual(@as(u8, 1), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
    // An earlier step's `recovered` does not describe the request that failed.
    try std.testing.expect(parsed.value.object.get("recovery") == null);
}

test "fx ask JSON reports the consumed attempt after retry admission failure" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptRetryAdmissionFailure,
    );

    const exit_code = try runWithDeps(alloc, &.{ "--json", "hello" }, testConfig(), deps);
    try std.testing.expectEqual(@as(u8, 1), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    const recovery = parsed.value.object.get("recovery").?.object;
    try std.testing.expectEqualStrings("failed", recovery.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 1), recovery.get("attempt").?.integer);
    try std.testing.expect(recovery.get("delay_seconds") == null);
    try std.testing.expectEqualStrings(
        "TestProviderSerializationFailed",
        parsed.value.object.get("error").?.string,
    );
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "retrying in 4s (try 2)") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "stopped after 1 attempt") != null);
}

test "fx ask JSON preserves partial output on prompt failure" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptPartialThenReadFailed,
    );
    deps.stdout_is_tty = TestTty.no;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("partial résumé", parsed.value.object.get("output").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("ReadFailed", parsed.value.object.get("error").?.string);
    try std.testing.expectEqualStrings("model", parsed.value.object.get("model").?.string);
    try std.testing.expectEqualStrings("", parsed.value.object.get("session_id").?.string);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("tool_calls").?.array.items.len);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "fx ask raw output still propagates prompt failure" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptPartialThenReadFailed,
    );
    deps.stdout_is_tty = TestTty.no;

    try std.testing.expectError(
        error.ReadFailed,
        runWithDeps(alloc, &.{ "--no-save", "hello" }, testConfig(), deps),
    );
    try std.testing.expectEqualStrings("partial résumé", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

/// The answer writer and a stderr writer on another task, such as tool
/// progress or the MCP bridge, sharing one ask. The writers drop their bytes,
/// so only the ask's own state is shared. A ThreadSanitizer build
/// (`-Dsanitize-thread=true`) reports any of that state without
/// synchronization.
const AnswerLineRace = struct {
    const rounds = 2000;

    fn discard(_: ?*anyopaque, _: []const u8) anyerror!void {}

    fn writeAnswer(ctx: *AskContext) void {
        for (0..rounds) |_| writeRawAssistantBytes(ctx, "x") catch return;
    }

    fn writeProgress(ctx: *AskContext) void {
        for (0..rounds) |_| ctx.writeStderr("Reading src/main.zig\n") catch return;
    }
};

test "piped fx ask keeps the answer's open line safe for stderr writers on other tasks" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.write_stdout = AnswerLineRace.discard;
    deps.write_stderr = AnswerLineRace.discard;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const answer = try std.Thread.spawn(.{}, AnswerLineRace.writeAnswer, .{&ctx});
    const progress = try std.Thread.spawn(.{}, AnswerLineRace.writeProgress, .{&ctx});
    answer.join();
    progress.join();

    // The last answer byte leaves the line open; a later stderr line closes it.
    try ctx.writeStderr("done\n");
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
}

/// A command's output on its worker task and the end of that command on the
/// agent thread, sharing one ask's open command output line. The writers
/// drop their bytes. A ThreadSanitizer build reports the flag if its reads
/// and writes are not held by one lock.
const CommandLineRace = struct {
    const rounds = 2000;

    fn writeOutput(ctx: *AskContext) void {
        for (0..rounds) |_| onCommandOutputChunk(ctx, null, .stdout, "partial line") catch return;
    }

    fn endCommands(ctx: *AskContext) void {
        for (0..rounds) |_| pushCommandOutputComplete(ctx, null) catch return;
    }
};

test "fx ask keeps a command's open output line safe for the command's worker task" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.write_stdout = AnswerLineRace.discard;
    deps.write_stderr = AnswerLineRace.discard;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const output = try std.Thread.spawn(.{}, CommandLineRace.writeOutput, .{&ctx});
    const ends = try std.Thread.spawn(.{}, CommandLineRace.endCommands, .{&ctx});
    output.join();
    ends.join();

    // The command's last chunk left its line open; its end closes it once.
    try onCommandOutputChunk(&ctx, null, .stdout, "tail");
    try std.testing.expect(ctx.command_output_line_open);
    try pushCommandOutputComplete(&ctx, null);
    try std.testing.expect(!ctx.command_output_line_open);
    try pushCommandOutputComplete(&ctx, null);
    try std.testing.expect(!ctx.command_output_line_open);
}

/// A stderr that refuses the first line break written to it and keeps the
/// rest of the bytes.
const FailFirstLineBreak = struct {
    bytes: std.ArrayList(u8) = .empty,
    refused: bool = false,

    fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
        const self: *FailFirstLineBreak = @ptrCast(@alignCast(raw_ctx.?));
        if (!self.refused and std.mem.eql(u8, text, "\n")) {
            self.refused = true;
            return error.WouldBlock;
        }
        try self.bytes.appendSlice(std.testing.allocator, text);
    }
};

test "piped fx ask ends stderr's next line after the answer only when the answer's line is open" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, chunks: []const []const u8, stderr: []const u8 };
    const notice = "The reply reached its output limit.\n";
    const cases = [_]Case{
        .{ .name = "a line break, then a lone CR", .chunks = &.{ "Line one.\n", "\r" }, .stderr = notice },
        .{ .name = "a CRLF", .chunks = &.{"Line one.\r\n"}, .stderr = notice },
        .{ .name = "an open line", .chunks = &.{"Line one."}, .stderr = "\n" ++ notice },
        .{ .name = "an open line, then a lone CR", .chunks = &.{ "Line one.", "\r" }, .stderr = "\n" ++ notice },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = .raw;
        const deps = agentRuntimeDeps(&ctx);
        for (case.chunks) |chunk| try deps.push_text(deps.ctx, .{ .assistant_source = chunk });
        try deps.push_text(deps.ctx, .{ .turn_failure = notice });
        try std.testing.expectEqualStrings(case.stderr, stderr_capture.bytes.items);
    }
}

test "fx ask keeps a command's output line open when its line break fails to write" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var stderr: FailFirstLineBreak = .{};
    defer stderr.bytes.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.write_stderr = FailFirstLineBreak.write;
    deps.stderr_ctx = &stderr;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    try onCommandOutputChunk(&ctx, null, .stdout, "x");
    try std.testing.expectError(error.WouldBlock, pushCommandOutputComplete(&ctx, null));
    try pushCommandOutputComplete(&ctx, null);
    try std.testing.expectEqualStrings("x\n", stderr.bytes.items);
}

test "piped fx ask starts a notice on its own line after an unended answer line" {
    const alloc = std.testing.allocator;
    const Case = struct { answer: []const u8, notices: []const []const u8, stderr: []const u8 };
    const cases = [_]Case{
        // Text, then a cut tool start: no tool row ends the line in piped output.
        .{ .answer = "Writing numbers.txt now.", .notices = &.{ "The reply reached the limit.", "\n" }, .stderr = "\nThe reply reached the limit.\n" },
        // The runtime already ended the line, so no blank line follows.
        .{ .answer = "I'll write it in one call.", .notices = &.{ "\n", "The reply reached the limit.", "\n" }, .stderr = "\nThe reply reached the limit.\n" },
        .{ .answer = "Plan:\n", .notices = &.{ "The reply reached the limit.", "\n" }, .stderr = "The reply reached the limit.\n" },
    };
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = .raw;

        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .{ .assistant_source = case.answer });
        for (case.notices) |notice| try deps.push_text(deps.ctx, .{ .operational = notice });

        try std.testing.expectEqualStrings(case.answer, stdout_capture.bytes.items);
        try std.testing.expectEqualStrings(case.stderr, stderr_capture.bytes.items);
    }
}

test "piped fx ask starts every stderr line on its own line after an unended answer line" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const deps = agentRuntimeDeps(&ctx);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Third cut." });
    try deps.push_system_notice(deps.ctx, "The response hit the provider's length limit and may be incomplete.");
    try deps.push_text(deps.ctx, .{ .assistant_source = "Let me check." });
    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "read_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "read_1" },
        .text = "Reading src/main.zig",
    } });

    try std.testing.expectEqualStrings(
        "\n[notice] The response hit the provider's length limit and may be incomplete.\n\nReading src/main.zig\n",
        stderr_capture.bytes.items,
    );
}

test "fx ask starts a new paragraph only when a cut reply's next answer is new" {
    const alloc = std.testing.allocator;
    // `answer` is stdout for piped output and the `output` field for --json,
    // which gets the same separator as after a tool start.
    // A new answer that brings its own line breaks, as the text of a reply's
    // later message does, still gets one blank line.
    const Case = struct { name: []const u8, mode: OutputMode, answer_break: bool, text: []const u8 = "Writing numbers.txt now.", firsts: []const []const u8 = &.{}, next: []const u8, answer: []const u8 };
    const cases = [_]Case{
        .{ .name = "new answer", .mode = .raw, .answer_break = true, .next = "Wrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "continued text", .mode = .raw, .answer_break = false, .next = " And the rest.", .answer = "Writing numbers.txt now. And the rest." },
        .{ .name = "new answer, --json", .mode = .json, .answer_break = true, .next = "Wrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "continued text, --json", .mode = .json, .answer_break = false, .next = " And the rest.", .answer = "Writing numbers.txt now. And the rest." },
        .{ .name = "new answer that brings its blank line", .mode = .raw, .answer_break = true, .next = "\n\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "new answer that brings its blank line, --json", .mode = .json, .answer_break = true, .next = "\n\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "new answer that brings a line break", .mode = .raw, .answer_break = true, .next = "\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "new answer whose line breaks come first on their own", .mode = .raw, .answer_break = true, .firsts = &.{"\n"}, .next = "\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "new answer whose line breaks come first on their own, --json", .mode = .json, .answer_break = true, .firsts = &.{"\n"}, .next = "\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\nWrote it in smaller steps." },
        .{ .name = "new answer that brings a CRLF blank line", .mode = .raw, .answer_break = true, .next = "\r\n\r\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\r\n\r\nWrote it in smaller steps." },
        .{ .name = "new answer whose CRLF line breaks come in two chunks", .mode = .raw, .answer_break = true, .firsts = &.{ "\r\n", "\r\n" }, .next = "Wrote it in smaller steps.", .answer = "Writing numbers.txt now.\r\n\r\nWrote it in smaller steps." },
        .{ .name = "new answer whose CRLF line breaks come in two chunks, --json", .mode = .json, .answer_break = true, .firsts = &.{ "\r\n", "\r\n" }, .next = "Wrote it in smaller steps.", .answer = "Writing numbers.txt now.\r\n\r\nWrote it in smaller steps." },
        .{ .name = "an answer that ends with a CRLF blank line", .mode = .raw, .answer_break = true, .text = "Writing numbers.txt now.\r\n\r\n", .next = "Wrote it in smaller steps.", .answer = "Writing numbers.txt now.\r\n\r\nWrote it in smaller steps." },
        .{ .name = "an answer that ends its line, then a lone CR", .mode = .raw, .answer_break = true, .text = "Writing numbers.txt now.\n", .firsts = &.{"\r"}, .next = "\nWrote it in smaller steps.", .answer = "Writing numbers.txt now.\n\r\nWrote it in smaller steps." },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = case.mode;

        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .{ .assistant_source = case.text });
        try deps.push_text(deps.ctx, .{ .operational = "\n" });
        try deps.push_text(deps.ctx, .{ .operational = "The reply reached the limit." });
        try deps.push_text(deps.ctx, .{ .operational = "\n" });
        if (case.answer_break) try deps.push_text(deps.ctx, .answer_break);
        try deps.push_text(deps.ctx, .assistant_started);
        for (case.firsts) |first| try deps.push_text(deps.ctx, .{ .assistant_source = first });
        try deps.push_text(deps.ctx, .{ .assistant_source = case.next });

        const answer = if (case.mode == .json) ctx.assistant_output.items else stdout_capture.bytes.items;
        try std.testing.expectEqualStrings(case.answer, answer);
    }
}

test "fx ask --json, --quiet and --stream-events write no line break of the runtime's before a notice" {
    const alloc = std.testing.allocator;
    const notice = "Ultrafast was requested, but Gateway did not confirm it was served; this response may have used a standard or lower tier.\n";
    for ([_]OutputMode{ .json, .quiet, .stream_events }) |mode| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(mode)});
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = mode;

        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Writing numbers.txt now." });
        // The runtime ends the stream's open line, then shows two notices.
        try deps.push_text(deps.ctx, .{ .operational = "\n" });
        try deps.push_text(deps.ctx, .{ .operational = notice });
        try deps.push_text(deps.ctx, .{ .operational = "The reply reached the limit." });
        try deps.push_text(deps.ctx, .{ .operational = "\n" });

        try std.testing.expectEqualStrings(notice ++ "The reply reached the limit.\n", stderr_capture.bytes.items);
    }
}

test "fx ask --json, --quiet and --stream-events start stderr text with no blank line of the runtime's" {
    const alloc = std.testing.allocator;
    const restarted = "\n\n↻ Restarted the answer\n\n";
    for ([_]OutputMode{ .json, .quiet, .stream_events }) |mode| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(mode)});
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = mode;

        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Writing numbers.txt now." });
        // The blank line before a cut reply's notice ends no stderr line.
        try deps.push_text(deps.ctx, .{ .saved_reply = "\n\n" });
        try deps.push_text(deps.ctx, .{ .saved_reply = "The reply reached the limit." });
        try deps.push_text(deps.ctx, .{ .saved_reply = "\n" });
        // A restart after fx's own open line ends that line once, whether the
        // restart payload brings leading line breaks or none.
        try deps.push_text(deps.ctx, .{ .operational = "[notice] Unreadable reply · retrying (try 2)" });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = restarted });
        try deps.push_text(deps.ctx, .{ .operational = "[notice] Unreadable reply · retrying (try 3)" });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = "↻ Restarted the answer\n\n" });
        // A restart after an ended line starts with its own text.
        try deps.push_text(deps.ctx, .{ .operational = "[notice] Unreadable reply · retrying (try 4)\n" });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = restarted });

        try std.testing.expectEqualStrings(
            "The reply reached the limit.\n" ++
                "[notice] Unreadable reply · retrying (try 2)\n" ++
                "↻ Restarted the answer\n" ++
                "[notice] Unreadable reply · retrying (try 3)\n" ++
                "↻ Restarted the answer\n" ++
                "[notice] Unreadable reply · retrying (try 4)\n" ++
                "↻ Restarted the answer\n",
            stderr_capture.bytes.items,
        );
    }
}

test "fx ask --json keeps a notice as it is after unended answer text" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;

    const deps = agentRuntimeDeps(&ctx);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Writing numbers.txt now." });
    try deps.push_text(deps.ctx, .{ .operational = "The reply reached the limit." });

    try std.testing.expectEqualStrings("The reply reached the limit.", stderr_capture.bytes.items);
}

test "CLI tagged stream routes source output rendering and diagnostics by mode" {
    const alloc = std.testing.allocator;
    const source_spans = [_][]const u8{
        "# Heading\n",
        "\n**bold** [docs](https://example.com)\n",
    };
    const source_output = "# Heading\n\n**bold** [docs](https://example.com)\n";
    const rendered_span = "\x1b[1mbold\x1b[22m\n";

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const deps = agentRuntimeDeps(&ctx);
    try deps.push_text(deps.ctx, .{ .assistant_rendered = rendered_span });
    for (source_spans) |span| try deps.push_text(deps.ctx, .{ .assistant_source = span });

    try std.testing.expectEqualStrings(source_output, stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), ctx.assistant_output.items.len);

    try deps.push_tool_lifecycle(deps.ctx, .{
        .authoritative_started = .{
            .id = .{ .turn_id = 1, .call_id = "read_1" },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        },
    });
    try std.testing.expectEqual(@as(usize, 1), ctx.step_count);
    try deps.push_tool_lifecycle(deps.ctx, .{
        .progress = .{
            .id = .{ .turn_id = 1, .call_id = "read_1" },
            .text = "Reading src/main.zig",
        },
    });
    try std.testing.expectEqualStrings("Reading src/main.zig\n", stderr_capture.bytes.items);
    try deps.push_text(deps.ctx, .{ .assistant_source = "after **tool**\n" });
    try deps.push_text(deps.ctx, .{ .operational = "diagnostic\n" });

    try std.testing.expectEqualStrings(
        source_output ++ "\nafter **tool**\n",
        stdout_capture.bytes.items,
    );
    try std.testing.expectEqualStrings(
        "Reading src/main.zig\ndiagnostic\n",
        stderr_capture.bytes.items,
    );
    try std.testing.expectEqual(@as(usize, 1), ctx.step_count);
    try std.testing.expectEqual(@as(usize, 0), ctx.assistant_output.items.len);

    var json_stdout_capture: TestCapture = .{};
    defer json_stdout_capture.deinit(alloc);
    var json_stderr_capture: TestCapture = .{};
    defer json_stderr_capture.deinit(alloc);
    var json_ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&json_stdout_capture, &json_stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer json_ctx.deinit();
    json_ctx.output_mode = .json;

    const json_deps = agentRuntimeDeps(&json_ctx);
    try json_deps.push_text(json_deps.ctx, .{ .assistant_rendered = rendered_span });
    for (source_spans) |span| try json_deps.push_text(json_deps.ctx, .{ .assistant_source = span });
    try json_deps.push_text(json_deps.ctx, .{ .operational = "diagnostic\n" });
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("final answer"),
        } },
        .terminal_outcome = .completed,
    });
    try json_deps.push_event(json_deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, finished) });

    try std.testing.expectEqualStrings(source_output, json_ctx.assistant_output.items);
    try std.testing.expectEqualStrings("final answer", json_ctx.final_output.items);
    try std.testing.expectEqualStrings("", json_stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("diagnostic\n", json_stderr_capture.bytes.items);

    const result = try takePromptRunResult(&json_ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(source_output, parsed.value.object.get("output").?.string);
    try std.testing.expectEqualStrings("final answer", parsed.value.object.get("final_output").?.string);
}

test "cli ask JSON keeps MALFORMED_FUNCTION_CALL in notices and terminal error, ignoring ordinary provider_error" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);

    const ordinary: types.ModelCallRecord = .{ .at_ms = 1, .outcome = .failed, .provider = "gateway", .model = "google/gemini-4-neon", .failure = "provider_error" };
    const malformed: types.ModelCallRecord = .{ .at_ms = 2, .outcome = .failed, .provider = "gateway", .model = "google/gemini-4-neon", .failure = types.malformed_function_call_reason };
    try deps.push_event(deps.ctx, .{ .model_call = try worker_runtime.box(std.heap.c_allocator, try types.dupeModelCallRecord(std.heap.c_allocator, ordinary)) });
    try deps.push_event(deps.ctx, .{ .model_call = try worker_runtime.box(std.heap.c_allocator, try types.dupeModelCallRecord(std.heap.c_allocator, malformed)) });
    try deps.finalize_turn(deps.ctx, .{ .turn_id = 1, .outcome = .failed, .failure = types.ModelFailureDiagnostic.init("malformed_tool_call") });

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(types.malformed_function_call_reason, parsed.value.object.get("error").?.string);
    const notices = parsed.value.object.get("notices").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), notices.len);
    try std.testing.expectEqualStrings(types.malformed_function_call_reason, notices[0].object.get("text").?.string);
}

test "a question starts a new paragraph in raw and JSON output, as a tool does" {
    const alloc = std.testing.allocator;
    const question = "{\"questions\":[{\"question\":\"Choose next step?\",\"options\":[{\"label\":\"Run tests\"},{\"label\":\"Stop\"}]}]}";
    const calls = [_]ToolCall{
        .{ .id = "ask_1", .name = "ask_user_question", .arguments_json = question },
        .{ .id = "ask_1", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":" ++ question ++ "}" },
    };
    for ([_]OutputMode{ .raw, .json }) |mode| {
        for (calls) |call| {
            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(alloc);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(alloc);
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            defer ctx.deinit();
            ctx.output_mode = mode;
            const deps = agentRuntimeDeps(&ctx);
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            try deps.push_text(deps.ctx, .{ .assistant_source = "One question first." });
            _ = try executeToolCallAuthorized(@ptrCast(&ctx), .{
                .call_allocator = arena,
                .result_allocator = arena,
                .call = call,
                .authority = .ordinary,
                .session_grants = &.{},
                .advertised_dynamic_tool_names = &.{},
                .agent_settings = .{ .max_tool_result_bytes = 4096 },
            });
            try deps.push_text(deps.ctx, .{ .assistant_source = "Done after the question." });

            const written = if (mode == .json) ctx.assistant_output.items else stdout_capture.bytes.items;
            try std.testing.expectEqualStrings("One question first.\n\nDone after the question.", written);
        }
    }
}

test "CLI response restart preserves completed output and removes only the failed JSON preview" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Completed tool commentary." });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "DISCARDED partial" });
    try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart notice\n" });
    try std.testing.expectEqualStrings("Completed tool commentary.DISCARDED partial", ctx.assistant_output.items);
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Replacement." });
    try std.testing.expectEqualStrings("Completed tool commentary.\n\nReplacement.", ctx.assistant_output.items);
    try std.testing.expectEqualStrings("Restart notice\n", stderr_capture.bytes.items);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    ctx.output_mode = .raw;
    try deps.push_text(deps.ctx, .{ .assistant_source = "partial" });
    try deps.push_text(deps.ctx, .{ .assistant_restarted = "\n\nRestart notice\n\n" });
    try deps.push_text(deps.ctx, .{ .assistant_source = "Replacement." });
    try std.testing.expectEqualStrings("partial\n\nRestart notice\n\nReplacement.", stdout_capture.bytes.items);
}

test "CLI response restart counts the CRLF line breaks that end the output it keeps" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Completed tool commentary.\r\n\r\n" });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "DISCARDED partial" });
    try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart notice\n" });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Replacement." });
    try std.testing.expectEqualStrings("Completed tool commentary.\r\n\r\nReplacement.", ctx.assistant_output.items);
}

test "CLI keeps an unreplaced preview on failure and discards it on completion" {
    const alloc = std.testing.allocator;
    for ([_]types.TurnPresentationOutcome{ .paused, .failed, .interrupted, .completed }) |outcome| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = .json;
        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .assistant_started);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Completed commentary.\n\n" });
        try deps.push_text(deps.ctx, .assistant_started);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Retained preview." });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart\n" });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart\n" });
        try deps.finalize_turn(deps.ctx, .{ .turn_id = 1, .outcome = outcome, .disposition = null });
        try std.testing.expectEqualStrings(
            if (outcome == .completed) "Completed commentary.\n\n" else "Completed commentary.\n\nRetained preview.",
            ctx.assistant_output.items,
        );
        try std.testing.expectEqual(@as(usize, 0), ctx.final_output.items.len);
    }
}

test "CLI final output admits only completed assistant finish prompts" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);

    const cases = [_]types.FinishedPrompt{
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("failed partial"),
            } },
            .terminal_outcome = .failed,
        },
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("paused partial"),
            } },
            .terminal_outcome = .paused,
        },
        .{
            .turn = .{ .interrupted = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("interrupted partial"),
            } },
            .terminal_outcome = .interrupted,
        },
        .{
            .turn = .{ .compacted_summary = .{
                .summary = @constCast("compacted partial"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            } },
            .terminal_outcome = .completed,
        },
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("unqualified partial"),
            } },
        },
    };

    for (cases) |source| {
        const owned = try types.dupeFinishedPrompt(std.heap.c_allocator, source);
        try deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, owned) });
        try std.testing.expectEqual(@as(usize, 0), ctx.final_output.items.len);
        try std.testing.expectEqual(@as(usize, 0), ctx.final_source.items.len);
    }
}

test "CLI final output joins completed turns and preserves prior answer on failure" {
    const Helper = struct {
        fn pushFinished(runtime_deps: agent_runtime.AgentRuntimeDeps, source: types.FinishedPrompt) !void {
            const owned = try types.dupeFinishedPrompt(std.heap.c_allocator, source);
            try runtime_deps.push_event(runtime_deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, owned) });
        }

        fn failWithoutFinishPrompt(
            _: *agent_runtime.Agent,
            runtime_deps: *const agent_runtime.AgentRuntimeDeps,
            _: ?agent_runtime.SemanticPresentationSink,
            _: agent_runtime.LifecycleContext,
            _: agent_runtime.Config,
            job: worker_runtime.QueuedPrompt,
        ) anyerror!void {
            try runtime_deps.finalize_turn(runtime_deps.ctx, .{
                .turn_id = job.turn_id,
                .outcome = .failed,
                .disposition = null,
            });
        }

        fn failWithErrorWithoutFinishPrompt(
            agent: *agent_runtime.Agent,
            runtime_deps: *const agent_runtime.AgentRuntimeDeps,
            semantic_presentation: ?agent_runtime.SemanticPresentationSink,
            lifecycle: agent_runtime.LifecycleContext,
            config: agent_runtime.Config,
            job: worker_runtime.QueuedPrompt,
        ) anyerror!void {
            try failWithoutFinishPrompt(agent, runtime_deps, semantic_presentation, lifecycle, config, job);
            return error.ModelError;
        }
    };

    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);

    ctx.user_turn_id = 1;
    ctx.active_turn_id = 1;
    try Helper.pushFinished(deps, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("Main **answer**."),
        } },
        .terminal_outcome = .completed,
    });
    try std.testing.expectEqualStrings("Main **answer**.", ctx.final_output.items);
    try std.testing.expectEqualStrings("Main **answer**.", ctx.final_source.items);

    const expected_output = "Main **answer**.\n\nLate addendum.";
    const expected_source = "Late addendum.";
    ctx.active_turn_id = 2;
    try Helper.pushFinished(deps, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("report") },
            .assistant = @constCast("Late addendum."),
        } },
        .terminal_outcome = .completed,
    });
    try std.testing.expectEqualStrings(expected_output, ctx.final_output.items);
    try std.testing.expectEqualStrings(expected_source, ctx.final_source.items);

    ctx.active_turn_id = 3;
    for ([_][]const u8{ "", " \n\t" }) |blank| {
        try Helper.pushFinished(deps, .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("report") },
                .assistant = @constCast(blank),
            } },
            .terminal_outcome = .completed,
        });
        try std.testing.expectEqualStrings(expected_output, ctx.final_output.items);
        try std.testing.expectEqualStrings(expected_source, ctx.final_source.items);
    }

    ctx.active_turn_id = 4;
    const non_completed = [_]types.FinishedPrompt{
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("report") },
                .assistant = @constCast("failed partial"),
            } },
            .terminal_outcome = .failed,
        },
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("report") },
                .assistant = @constCast("paused partial"),
            } },
            .terminal_outcome = .paused,
        },
        .{
            .turn = .{ .interrupted = .{
                .user = .{ .text = @constCast("report") },
                .assistant = @constCast("interrupted partial"),
            } },
            .terminal_outcome = .interrupted,
        },
        .{
            .turn = .{ .compacted_summary = .{
                .summary = @constCast("compacted partial"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            } },
            .terminal_outcome = .completed,
        },
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("report") },
                .assistant = @constCast("unqualified partial"),
            } },
        },
    };
    for (non_completed) |source| {
        try Helper.pushFinished(deps, source);
        try std.testing.expectEqualStrings(expected_output, ctx.final_output.items);
        try std.testing.expectEqualStrings(expected_source, ctx.final_source.items);
    }

    ctx.active_turn_id = 5;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var turn_options: RunOptions = .{
        .output_mode = .json,
        .deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, Helper.failWithoutFinishPrompt),
    };
    const turn_config: agent_runtime.Config = .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .agent_step_limit = 1,
        .cancel_flag = &cancel_flag,
        .recovery_retry_budget_ms = null,
    };
    const follow_job: worker_runtime.QueuedPrompt = .{
        .turn_id = 5,
        .author = .child,
        .prompt = @constCast("report"),
        .images = &.{},
        .model = @constCast(ctx.model),
        .api_key = &.{},
        .permission_mode = ctx.permission_mode,
        .history = &.{},
        .grants = &.{},
    };
    const clean_early = try runAskTurn(&ctx, alloc, turn_options, &deps, null, turn_config, follow_job, false);
    try std.testing.expect(clean_early == null);
    try std.testing.expect(ctx.failed);
    try std.testing.expectEqualStrings(expected_output, ctx.final_output.items);
    try std.testing.expectEqualStrings(expected_source, ctx.final_source.items);

    turn_options.deps.process_queued_prompt = Helper.failWithErrorWithoutFinishPrompt;
    const failed_result = (try runAskTurn(&ctx, alloc, turn_options, &deps, null, turn_config, follow_job, false)) orelse return error.TestExpectedEqual;
    defer failed_result.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 1), failed_result.exit_code);
    try std.testing.expectEqualStrings(expected_output, failed_result.final_output);
    try std.testing.expectEqualStrings(expected_source, failed_result.final_source);
    try std.testing.expectEqualStrings(expected_output, ctx.final_output.items);
    try std.testing.expectEqualStrings(expected_source, ctx.final_source.items);
}

test "CLI final source keeps only the completed response with its Markdown" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);

    const draft = "Add note probe\n\n## Summary\n\n- Uses **bold** and `inline code`.";
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Let me check the note first." });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = draft });
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast(draft),
        } },
        .terminal_outcome = .completed,
    });
    try deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, finished) });

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, result.assistant_output, "Let me check the note first."));
    try std.testing.expectEqualStrings(draft, result.final_source);
    try std.testing.expectEqualStrings("Add note probe\n\n## Summary\n\n- Uses **bold** and `inline code`.", result.final_output);

    var display_ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer display_ctx.deinit();
    display_ctx.output_mode = .json;
    const display_deps = agentRuntimeDeps(&display_ctx);
    const displayed = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast(draft),
        } },
        .presentation_text = "Earlier candidate.\n\n" ++ draft,
        .terminal_outcome = .completed,
    });
    try display_deps.push_event(display_deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, displayed) });
    try std.testing.expectEqualStrings(draft, display_ctx.final_source.items);
    try std.testing.expect(std.mem.startsWith(u8, display_ctx.final_output.items, "Earlier candidate."));
}

test "CLI final output handles synthetic empty, backtick whitespace, fenced seams, stop allow, and permission error" {
    const Helper = struct {
        fn pushCompleted(
            ctx: *AskContext,
            assistant: []const u8,
            presentation_text: ?[]const u8,
            synthetic_empty: types.SyntheticEmpty,
        ) !void {
            const deps = agentRuntimeDeps(ctx);
            const owned = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("prompt") },
                    .assistant = @constCast(assistant),
                } },
                .presentation_text = presentation_text,
                .terminal_outcome = .completed,
                .synthetic_empty = synthetic_empty,
            });
            try deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, owned) });
        }

        fn initCtx(alloc: Allocator, stdout_capture: *TestCapture, stderr_capture: *TestCapture) AskContext {
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(stdout_capture, stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            ctx.output_mode = .json;
            return ctx;
        }

        fn denyPermission(
            _: *agent_runtime.Agent,
            _: *const agent_runtime.AgentRuntimeDeps,
            _: ?agent_runtime.SemanticPresentationSink,
            _: agent_runtime.LifecycleContext,
            _: agent_runtime.Config,
            _: worker_runtime.QueuedPrompt,
        ) anyerror!void {
            return error.NonInteractivePermissionRequired;
        }
    };

    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    // Synthetic .all on empty-only run keeps "Done."; a second synthetic .all is skipped;
    // a later real reply replaces the placeholder instead of producing "Done.\n\nT2".
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture);
        defer ctx.deinit();
        try Helper.pushCompleted(&ctx, "Done.", null, .all);
        try std.testing.expectEqualStrings("Done.", ctx.final_output.items);
        try std.testing.expectEqualStrings("Done.", ctx.final_source.items);
        try std.testing.expect(ctx.final_output_is_synthetic);

        try Helper.pushCompleted(&ctx, "Done.", null, .all);
        try std.testing.expectEqualStrings("Done.", ctx.final_output.items);
        try std.testing.expectEqualStrings("Done.", ctx.final_source.items);

        try Helper.pushCompleted(&ctx, "T2", null, .none);
        try std.testing.expectEqualStrings("T2", ctx.final_output.items);
        try std.testing.expectEqualStrings("T2", ctx.final_source.items);
        try std.testing.expect(!ctx.final_output_is_synthetic);
    }

    // Real "T1" skips synthetic .all, keeps literal .none "Done.", skips .history_only on final_source,
    // skips post-normalization empty "` `", and preserves final_source on Stop-hook .allow.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture);
        defer ctx.deinit();
        try Helper.pushCompleted(&ctx, "T1", null, .none);
        try Helper.pushCompleted(&ctx, "Done.", null, .all);
        try std.testing.expectEqualStrings("T1", ctx.final_output.items);
        try std.testing.expectEqualStrings("T1", ctx.final_source.items);

        try Helper.pushCompleted(&ctx, "Done.", null, .none);
        try std.testing.expectEqualStrings("T1\n\nDone.", ctx.final_output.items);
        try std.testing.expectEqualStrings("Done.", ctx.final_source.items);

        try Helper.pushCompleted(&ctx, "Draft v1", null, .none);
        try Helper.pushCompleted(&ctx, "Done.", "Joined real", .history_only);
        try std.testing.expectEqualStrings("T1\n\nDone.\n\nDraft v1\n\nJoined real", ctx.final_output.items);
        try std.testing.expectEqualStrings("Draft v1", ctx.final_source.items);

        try Helper.pushCompleted(&ctx, "` `", null, .none);
        try std.testing.expectEqualStrings("T1\n\nDone.\n\nDraft v1\n\nJoined real", ctx.final_output.items);
        try std.testing.expectEqualStrings("Draft v1", ctx.final_source.items);

        try Helper.pushCompleted(&ctx, "", "revised", .none);
        try std.testing.expectEqualStrings("T1\n\nDone.\n\nDraft v1\n\nJoined real\n\nrevised", ctx.final_output.items);
        try std.testing.expectEqualStrings("Draft v1", ctx.final_source.items);

        try Helper.pushCompleted(&ctx, "I'm fx\n` `", "KEEP", .none);
        try std.testing.expectEqualStrings("T1\n\nDone.\n\nDraft v1\n\nJoined real\n\nrevised\n\nKEEP", ctx.final_output.items);
        try std.testing.expectEqualStrings("Draft v1", ctx.final_source.items);
    }

    // Fenced-code seams: multi-segment re-normalization preserves raw Markdown once a fence appears,
    // and trailing/leading blank lines collapse to a single blank line.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture);
        defer ctx.deinit();
        try Helper.pushCompleted(&ctx, "See **bold**.", null, .none);
        try std.testing.expectEqualStrings("See **bold**.", ctx.final_output.items);
        try Helper.pushCompleted(&ctx, "```\ncode\n```\n\n", null, .none);
        try std.testing.expectEqualStrings("See **bold**.\n\n```\ncode\n```\n\n", ctx.final_output.items);
    }
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture);
        defer ctx.deinit();
        try Helper.pushCompleted(&ctx, "```\na\n```\n\n", null, .none);
        try Helper.pushCompleted(&ctx, "\n\nNext.", null, .none);
        try std.testing.expectEqualStrings("```\na\n```\n\nNext.", ctx.final_output.items);
    }

    // runAskTurn error.NonInteractivePermissionRequired keeps prior final_output (partial == false),
    // while a failed run with only streamed output still reports partial == true.
    {
        var cancel_flag = std.atomic.Value(bool).init(false);
        const turn_options: RunOptions = .{
            .output_mode = .json,
            .deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, Helper.denyPermission),
        };
        const turn_config: agent_runtime.Config = .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .agent_step_limit = 1,
            .cancel_flag = &cancel_flag,
            .recovery_retry_budget_ms = null,
        };

        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture);
        defer ctx.deinit();
        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Main answer." });
        try Helper.pushCompleted(&ctx, "Main answer.", null, .none);
        const job: worker_runtime.QueuedPrompt = .{
            .turn_id = 2,
            .author = .child,
            .prompt = @constCast("report"),
            .images = &.{},
            .model = @constCast(ctx.model),
            .api_key = &.{},
            .permission_mode = ctx.permission_mode,
            .history = &.{},
            .grants = &.{},
        };
        const kept = (try runAskTurn(&ctx, alloc, turn_options, &deps, null, turn_config, job, false)) orelse return error.TestExpectedEqual;
        defer kept.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), kept.exit_code);
        try std.testing.expectEqualStrings("Main answer.", kept.final_output);
        try std.testing.expectEqualStrings("Main answer.", kept.final_source);
        try std.testing.expect(!kept.isPartial());

        var partial_ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture);
        defer partial_ctx.deinit();
        const partial_deps = agentRuntimeDeps(&partial_ctx);
        try partial_deps.push_text(partial_deps.ctx, .{ .assistant_source = "Unfinished" });
        const partial = (try runAskTurn(&partial_ctx, alloc, turn_options, &partial_deps, null, turn_config, job, false)) orelse return error.TestExpectedEqual;
        defer partial.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), partial.exit_code);
        try std.testing.expectEqual(@as(usize, 0), partial.final_output.len);
        try std.testing.expect(partial.isPartial());
    }
}

test "CLI final output preserves raw trimmed inline Markdown across JSON and stream-events" {
    const Helper = struct {
        fn initCtx(
            alloc: Allocator,
            stdout_capture: *TestCapture,
            stderr_capture: *TestCapture,
            mode: OutputMode,
        ) AskContext {
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(stdout_capture, stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            ctx.output_mode = mode;
            return ctx;
        }

        fn pushCompleted(
            ctx: *AskContext,
            turn_id: u64,
            assistant: []const u8,
            presentation_text: ?[]const u8,
            synthetic_empty: types.SyntheticEmpty,
        ) !void {
            ctx.active_turn_id = turn_id;
            const deps = agentRuntimeDeps(ctx);
            const owned = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("prompt") },
                    .assistant = @constCast(assistant),
                } },
                .presentation_text = presentation_text,
                .terminal_outcome = .completed,
                .synthetic_empty = synthetic_empty,
            });
            try deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, owned) });
        }

        fn expectRenderedJson(
            alloc: Allocator,
            result: PromptRunResult,
            stream_events: bool,
            expected_output: []const u8,
            expected_final: []const u8,
        ) !void {
            const rendered = try renderResultObject(alloc, result, stream_events);
            defer alloc.free(rendered);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
            defer parsed.deinit();
            if (stream_events) {
                try std.testing.expectEqualStrings("result", parsed.value.object.get("type").?.string);
            }
            try std.testing.expectEqualStrings(expected_output, parsed.value.object.get("output").?.string);
            try std.testing.expectEqualStrings(expected_final, parsed.value.object.get("final_output").?.string);
        }

        fn recordTrace(
            arena: Allocator,
            list: *std.ArrayList([]const u8),
            turn_id: u64,
            reason: []const u8,
            prev_bytes: usize,
            segment_bytes: usize,
            next_bytes: usize,
            synthetic: []const u8,
            source_bytes: usize,
        ) !void {
            const line = try arena.print(
                "[cli_ask] event=final_output_update turn_id={d} outcome=completed reason={s} prev_bytes={d} segment_bytes={d} next_bytes={d} synthetic={s} source_bytes={d}",
                .{ turn_id, reason, prev_bytes, segment_bytes, next_bytes, synthetic, source_bytes },
            );
            try list.append(arena, line);
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ root, "trace.log" });

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var expected_traces: std.ArrayList([]const u8) = .empty;

    // Single-turn unfenced reply preserves paired inline Markdown and escaped stars while trimming whitespace.
    const single_raw = "\n\tUse `src/main.zig`, **bold**, *italic*, ***both***, and **p\\***.\r\n ";
    const single_expected = "Use `src/main.zig`, **bold**, *italic*, ***both***, and **p\\***.";
    try std.testing.expect(single_raw.len > single_expected.len);

    var json_final: []u8 = &.{};
    defer alloc.free(json_final);
    var json_output: []u8 = &.{};
    defer alloc.free(json_output);

    for ([_]OutputMode{ .json, .stream_events }, 0..) |mode, idx| {
        const turn_id: u64 = idx + 1;
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, mode);
        defer ctx.deinit();
        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .{ .assistant_source = single_raw });
        try Helper.pushCompleted(&ctx, turn_id, single_raw, null, .none);

        const result = try takePromptRunResult(&ctx, alloc);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings(single_expected, result.final_output);
        try std.testing.expectEqualStrings(single_raw, result.assistant_output);
        try std.testing.expectEqualStrings(single_raw, result.final_source);
        try Helper.expectRenderedJson(alloc, result, mode == .stream_events, single_raw, single_expected);
        try Helper.recordTrace(arena, &expected_traces, turn_id, "appended", 0, single_expected.len, single_expected.len, "none", single_raw.len);

        if (mode == .json) {
            json_final = try alloc.dupe(u8, result.final_output);
            json_output = try alloc.dupe(u8, result.assistant_output);
        } else {
            try std.testing.expectEqualStrings(json_final, result.final_output);
            try std.testing.expectEqualStrings(json_output, result.assistant_output);
        }
    }

    // Multi-turn join of two unfenced Markdown replies preserves Markdown in both segments.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, .json);
        defer ctx.deinit();
        const seg1 = "First **one**.\n";
        const seg1_trimmed = "First **one**.";
        const seg2 = "\nSecond `two`.\n";
        const seg2_trimmed = "Second `two`.";
        const joined = "First **one**.\n\nSecond `two`.";

        try Helper.pushCompleted(&ctx, 10, seg1, null, .none);
        try std.testing.expectEqualStrings(seg1_trimmed, ctx.final_output.items);
        try std.testing.expectEqualStrings(seg1, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, 10, "appended", 0, seg1_trimmed.len, seg1_trimmed.len, "none", seg1.len);

        try Helper.pushCompleted(&ctx, 11, seg2, null, .none);
        try std.testing.expectEqualStrings(joined, ctx.final_output.items);
        try std.testing.expectEqualStrings(seg2, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, 11, "appended", seg1_trimmed.len, seg2_trimmed.len, joined.len, "none", seg2.len);
    }

    // Fenced replies stay verbatim untrimmed, including trailing blank lines.
    for ([_][]const u8{
        "  ```zig\nconst x = 1;\n```\n\n",
        "\t~~~\nconst y = 2;\n~~~\n\n",
    }, 0..) |fenced_raw, idx| {
        const turn_id: u64 = 20 + idx;
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, .json);
        defer ctx.deinit();
        try Helper.pushCompleted(&ctx, turn_id, fenced_raw, null, .none);
        try std.testing.expectEqualStrings(fenced_raw, ctx.final_output.items);
        try std.testing.expectEqualStrings(fenced_raw, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, turn_id, "appended", 0, fenced_raw.len, fenced_raw.len, "none", fenced_raw.len);
    }

    // Leading assistant intro line is stripped while preserving inline Markdown.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, .json);
        defer ctx.deinit();
        const intro_raw = "I'm fx\n**hi**";
        const intro_expected = "**hi**";
        try Helper.pushCompleted(&ctx, 30, intro_raw, null, .none);
        try std.testing.expectEqualStrings(intro_expected, ctx.final_output.items);
        try std.testing.expectEqualStrings(intro_raw, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, 30, "appended", 0, intro_expected.len, intro_expected.len, "none", intro_raw.len);
    }

    // Invisible segments remain skipped_empty and never overwrite final_source.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, .json);
        defer ctx.deinit();
        const keep_raw = " Keep **me** ";
        const keep_expected = "Keep **me**";
        try Helper.pushCompleted(&ctx, 40, keep_raw, null, .none);
        try std.testing.expectEqualStrings(keep_expected, ctx.final_output.items);
        try std.testing.expectEqualStrings(keep_raw, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, 40, "appended", 0, keep_expected.len, keep_expected.len, "none", keep_raw.len);

        const invisible = [_][]const u8{ "` `", "`` ``", "**` `**", "I'm fx\n` `" };
        for (invisible, 0..) |blank, idx| {
            const turn_id: u64 = 41 + idx;
            try Helper.pushCompleted(&ctx, turn_id, blank, null, .none);
            try std.testing.expectEqualStrings(keep_expected, ctx.final_output.items);
            try std.testing.expectEqualStrings(keep_raw, ctx.final_source.items);
            try Helper.recordTrace(arena, &expected_traces, turn_id, "skipped_empty", keep_expected.len, 0, keep_expected.len, "none", keep_raw.len);
        }
    }

    // Replacing a synthetic fallback preserves trimmed inline Markdown and emits replaced_synthetic.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, .json);
        defer ctx.deinit();
        const done = "Done.";
        const reply_raw = " **hi** ";
        const reply_expected = "**hi**";
        try Helper.pushCompleted(&ctx, 50, done, null, .all);
        try std.testing.expectEqualStrings(done, ctx.final_output.items);
        try std.testing.expectEqualStrings(done, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, 50, "appended", 0, done.len, done.len, "all", done.len);

        try Helper.pushCompleted(&ctx, 51, reply_raw, null, .none);
        try std.testing.expectEqualStrings(reply_expected, ctx.final_output.items);
        try std.testing.expectEqualStrings(reply_raw, ctx.final_source.items);
        try std.testing.expect(!ctx.final_output_is_synthetic);
        try Helper.recordTrace(arena, &expected_traces, 51, "replaced_synthetic", done.len, reply_expected.len, reply_expected.len, "none", reply_raw.len);
    }

    // Distinct presentation_text updates final_output while preserving untrimmed turn.assistant in final_source.
    {
        var ctx = Helper.initCtx(alloc, &stdout_capture, &stderr_capture, .json);
        defer ctx.deinit();
        const assistant_raw = "  Source **text**  ";
        const presentation_raw = "\nShown `text`\n";
        const presentation_expected = "Shown `text`";
        try Helper.pushCompleted(&ctx, 60, assistant_raw, presentation_raw, .none);
        try std.testing.expectEqualStrings(presentation_expected, ctx.final_output.items);
        try std.testing.expectEqualStrings(assistant_raw, ctx.final_source.items);
        try Helper.recordTrace(arena, &expected_traces, 60, "appended", 0, presentation_expected.len, presentation_expected.len, "none", assistant_raw.len);
    }

    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", arena, .limited(1 << 16));
    var actual_traces: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "[cli_ask] event=final_output_update ")) |pos| {
            try actual_traces.append(arena, line[pos..]);
        }
    }
    try std.testing.expectEqual(expected_traces.items.len, actual_traces.items.len);
    for (expected_traces.items, actual_traces.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "CLI final output fuzz matches reference model across Markdown and fences" {
    const presentation = @import("../agent/runtime/assistant_stream.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ root, "fuzz-trace.log" });

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

    const tokens = [_][]const u8{
        "*",
        "**",
        "`",
        "``",
        "~",
        "\\",
        "_",
        "[",
        "]",
        " ",
        "\t",
        "\r",
        "\n",
        "a",
        "b",
        "p",
        "x",
        "Z",
        "0",
        "9",
        "é",
        "—",
        "中",
    };
    const fence_lines = [_][]const u8{
        "```\n",
        "  ```zig\n",
        "~~~\n",
        "\t~~~\n",
    };

    var prng = std.Random.DefaultPrng.init(0x9e37_79b9_7f4a_7c15);
    const rand = prng.random();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var expected_traces: std.ArrayList([]const u8) = .empty;
    var trace_turn_id: u64 = 0;

    const traced_iterations: usize = 25;
    for (0..1000) |iter| {
        const mode: OutputMode = if (iter % 2 == 0) .json else .stream_events;
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = mode;
        const deps = agentRuntimeDeps(&ctx);

        var model_raw: std.ArrayList(u8) = .empty;
        defer model_raw.deinit(alloc);
        var model_final: std.ArrayList(u8) = .empty;
        defer model_final.deinit(alloc);
        var model_source: std.ArrayList(u8) = .empty;
        defer model_source.deinit(alloc);

        const seg_count = rand.intRangeAtMost(usize, 1, 4);
        var seg: std.ArrayList(u8) = .empty;
        defer seg.deinit(alloc);

        for (0..seg_count) |_| {
            seg.clearRetainingCapacity();
            const target_len = rand.intRangeAtMost(usize, 0, 128);
            if (target_len >= 7 and rand.uintLessThan(u8, 8) == 0) {
                try seg.appendSlice(alloc, "I'm fx\n");
            }
            if (target_len > seg.items.len and rand.uintLessThan(u8, 12) == 0) {
                const fence = fence_lines[rand.uintLessThan(usize, fence_lines.len)];
                if (seg.items.len + fence.len <= target_len) {
                    try seg.appendSlice(alloc, fence);
                }
            }
            while (seg.items.len < target_len) {
                const tok = tokens[rand.uintLessThan(usize, tokens.len)];
                if (seg.items.len + tok.len > target_len) {
                    try seg.append(alloc, 'a');
                    continue;
                }
                try seg.appendSlice(alloc, tok);
                if (rand.uintLessThan(u8, 24) == 0) {
                    const fence = fence_lines[rand.uintLessThan(usize, fence_lines.len)];
                    if (seg.items.len + fence.len <= target_len) {
                        try seg.appendSlice(alloc, fence);
                    }
                }
            }

            const raw = seg.items;
            const prev_bytes = model_final.items.len;
            const record_trace = iter < traced_iterations;
            if (record_trace) {
                trace_turn_id += 1;
                ctx.active_turn_id = trace_turn_id;
            }

            const owned = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("prompt") },
                    .assistant = @constCast(raw),
                } },
                .terminal_outcome = .completed,
            });
            try deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, owned) });

            if (!try presentation.hasVisibleCompletedPresentation(alloc, raw)) {
                if (record_trace) {
                    try expected_traces.append(arena, try arena.print(
                        "[cli_ask] event=final_output_update turn_id={d} outcome=completed reason=skipped_empty prev_bytes={d} segment_bytes=0 next_bytes={d} synthetic=none source_bytes={d}",
                        .{ trace_turn_id, prev_bytes, model_final.items.len, model_source.items.len },
                    ));
                }
            } else {
                const rendered = presentation.textForCompletedPresentation(raw, text_utils.sanitizeAssistantText(raw));
                try presentation.appendParagraphSegment(alloc, &model_raw, raw);
                const combined = presentation.textForCompletedPresentation(model_raw.items, text_utils.sanitizeAssistantText(model_raw.items));
                model_final.clearRetainingCapacity();
                try model_final.appendSlice(alloc, combined);
                model_source.clearRetainingCapacity();
                try model_source.appendSlice(alloc, raw);
                if (record_trace) {
                    try expected_traces.append(arena, try arena.print(
                        "[cli_ask] event=final_output_update turn_id={d} outcome=completed reason=appended prev_bytes={d} segment_bytes={d} next_bytes={d} synthetic=none source_bytes={d}",
                        .{ trace_turn_id, prev_bytes, rendered.len, model_final.items.len, model_source.items.len },
                    ));
                }
            }

            try std.testing.expectEqualStrings(model_final.items, ctx.final_output.items);
            try std.testing.expectEqualStrings(model_source.items, ctx.final_source.items);
        }

        const result = try takePromptRunResult(&ctx, alloc);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings(model_final.items, result.final_output);
        try std.testing.expectEqualStrings(model_source.items, result.final_source);

        const rendered_json = try renderResultObject(alloc, result, mode == .stream_events);
        defer alloc.free(rendered_json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered_json, .{});
        defer parsed.deinit();
        if (mode == .stream_events) {
            try std.testing.expectEqualStrings("result", parsed.value.object.get("type").?.string);
        }
        try std.testing.expectEqualStrings(model_final.items, parsed.value.object.get("final_output").?.string);

        if (iter == traced_iterations - 1) {
            debug_trace.shutdown();
        }
    }

    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "fuzz-trace.log", arena, .limited(1 << 20));
    var actual_traces: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "[cli_ask] event=final_output_update ")) |pos| {
            try actual_traces.append(arena, line[pos..]);
        }
    }
    try std.testing.expectEqual(expected_traces.items.len, actual_traces.items.len);
    for (expected_traces.items, actual_traces.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "CLI command output completion terminates only an open display line" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;

    try onCommandOutputChunk(&ctx, null, .stdout, "no-final");
    try pushCommandOutputComplete(&ctx, null);
    try std.testing.expectEqualStrings("no-final\n", stderr_capture.bytes.items);

    try onCommandOutputChunk(&ctx, null, .stdout, "with-final\n");
    try pushCommandOutputComplete(&ctx, null);
    try pushCommandOutputComplete(&ctx, null);
    try std.testing.expectEqualStrings(
        "no-final\nwith-final\n",
        stderr_capture.bytes.items,
    );
}

test "CLI ask held command output keeps secret cut across yield and flushes tail on deinit" {
    if (comptime std_builtin.target.os.tag == .wasi or std_builtin.target.os.tag == .windows) return error.SkipZigTest;
    const HeldOutputTestGate = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

        path_z: [:0]u8,
        fd: std.c.fd_t,
        released: std.atomic.Value(bool) = .init(false),

        fn create(alloc: Allocator, dir_path: []const u8, name: []const u8) !@This() {
            const path_z = try std.Io.Dir.path.joinZ(alloc, &.{ dir_path, name });
            errdefer alloc.free(path_z);
            if (mkfifo(path_z.ptr, 0o600) != 0) return error.FifoCreateFailed;
            const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
            if (fd < 0) return error.FifoOpenFailed;
            return .{ .path_z = path_z, .fd = fd };
        }

        fn release(self: *@This()) void {
            if (self.released.swap(true, .seq_cst)) return;
            const msg = "go\n";
            _ = std.c.write(self.fd, msg.ptr, msg.len);
        }

        fn deinit(self: *@This(), alloc: Allocator) void {
            self.release();
            _ = std.c.close(self.fd);
            alloc.free(self.path_z);
        }

        fn start(
            alloc: Allocator,
            ctx: *AskContext,
            exec_id: []const u8,
            call_id: []const u8,
            gate_path: []const u8,
        ) !void {
            const command = try alloc.print("IFS= read -r _ < '{s}' || true", .{gate_path});
            defer alloc.free(command);
            var started = try ctx.managed_executions.startCaptured(alloc, .{
                .execution_id = exec_id,
                .command = command,
                .cwd = "/tmp",
                .environment = .legacy,
                .authority = .{ .shell_allowed = .{
                    .fingerprint = .init(command_admission.CommandContext{
                        .command = command,
                        .resolved_cwd = "/tmp",
                        .target_os = std_builtin.target.os.tag,
                        .environment = .legacy,
                    }),
                    .source = .yolo,
                } },
                .max_output_bytes = 4096,
                .timeout_ms = 5_000,
                .command_artifact_dir = null,
                .output_chunk_lifecycle_id = .{ .turn_id = 1, .call_id = call_id },
                .output_chunk_ctx = @ptrCast(ctx),
                .on_output_chunk = onCommandOutputChunk,
                .yield_time_ms = 0,
            });
            defer started.deinit(alloc);
            try ctx.managed_executions.commitDelivery(started.snapshot.execution_id, started.reservation_id);
        }
    };
    const startGatedCapturedExecutionForTest = HeldOutputTestGate.start;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const modes = [_]OutputMode{ .json, .stream_events };
    for (modes, 0..) |mode, mode_idx| {
        // Secret cut persists across pushCommandOutputComplete while the command is still running.
        {
            const trace_name = try arena.print("trace-cut-{d}.log", .{mode_idx});
            const trace_path = try std.Io.Dir.path.join(arena, &.{ root, trace_name });
            debug_trace.resetForTest();
            defer debug_trace.resetForTest();
            try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(alloc);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(alloc);
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            var ctx_active = true;
            defer if (ctx_active) ctx.deinit();
            ctx.output_mode = mode;

            const gate_name = try arena.print("gate-cut-{d}", .{mode_idx});
            var gate = try HeldOutputTestGate.create(alloc, root, gate_name);
            defer gate.deinit(alloc);

            const call_id = "call_live_cut";
            const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = call_id };
            try startGatedCapturedExecutionForTest(alloc, &ctx, "exec-live-cut", call_id, gate.path_z);
            try std.testing.expect(ctx.managed_executions.commandRunningForOutputContext(@ptrCast(&ctx), call_id));

            try onCommandOutputChunk(&ctx, id, .stdout, "ok\nAPI_KEY=synth-val\n");
            try pushCommandOutputComplete(&ctx, id);
            try onCommandOutputChunk(&ctx, id, .stdout, "after-yield\n");
            try onCommandOutputChunk(&ctx, id, .stdout, "TOKEN=synth-dup\n");
            try onCommandOutputChunk(&ctx, id, .stdout, "after-yield-tail");

            gate.release();
            var done = try ctx.managed_executions.wait(alloc, "exec-live-cut", 5_000, null);
            done.deinit(alloc);
            try std.testing.expect(!ctx.managed_executions.commandRunningForOutputContext(@ptrCast(&ctx), call_id));

            ctx.deinit();
            ctx_active = false;

            const expected = "ok\n" ++ ask_tool_call_json.secret_cut_marker ++ "]\n";
            try std.testing.expectEqualStrings(expected, stderr_capture.bytes.items);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stderr_capture.bytes.items, ask_tool_call_json.secret_cut_marker));
            try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "after-yield") == null);
            try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "synth-val") == null);
            try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "synth-dup") == null);

            debug_trace.shutdown();
            const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), trace_name, arena, .limited(1 << 20));
            try std.testing.expect(std.mem.find(u8, trace, "event=held_command_output_retained") != null);
            try std.testing.expect(std.mem.find(u8, trace, "synth-val") == null);
            try std.testing.expect(std.mem.find(u8, trace, "synth-dup") == null);
        }

        // Partial line at or above 4 KiB split across yield stays held until completed and then cuts.
        {
            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(alloc);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(alloc);
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            var ctx_active = true;
            defer if (ctx_active) ctx.deinit();
            ctx.output_mode = mode;

            const gate_name = try arena.print("gate-split-{d}", .{mode_idx});
            var gate = try HeldOutputTestGate.create(alloc, root, gate_name);
            defer gate.deinit(alloc);

            const call_id = "call_live_split";
            const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = call_id };
            try startGatedCapturedExecutionForTest(alloc, &ctx, "exec-live-split", call_id, gate.path_z);

            var prefix: std.ArrayList(u8) = .empty;
            defer prefix.deinit(alloc);
            try prefix.appendNTimes(alloc, 'a', 4096);
            try prefix.appendSlice(alloc, "API_");

            try onCommandOutputChunk(&ctx, id, .stdout, prefix.items);
            try pushCommandOutputComplete(&ctx, id);
            try std.testing.expectEqualStrings("", stderr_capture.bytes.items);

            try onCommandOutputChunk(&ctx, id, .stdout, "KEY=synth-split\n");

            gate.release();
            var done = try ctx.managed_executions.wait(alloc, "exec-live-split", 5_000, null);
            done.deinit(alloc);

            ctx.deinit();
            ctx_active = false;

            try std.testing.expectEqualStrings(ask_tool_call_json.secret_cut_marker ++ "]\n", stderr_capture.bytes.items);
            try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "synth-split") == null);
            try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "aaaa") == null);
        }

        // Post-yield unterminated non-secret tail flushes cleanly with a trailing newline on deinit.
        {
            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(alloc);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(alloc);
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            var ctx_active = true;
            defer if (ctx_active) ctx.deinit();
            ctx.output_mode = mode;

            const gate_name = try arena.print("gate-tail-{d}", .{mode_idx});
            var gate = try HeldOutputTestGate.create(alloc, root, gate_name);
            defer gate.deinit(alloc);

            const call_id = "call_live_tail";
            const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = call_id };
            try startGatedCapturedExecutionForTest(alloc, &ctx, "exec-live-tail", call_id, gate.path_z);

            try onCommandOutputChunk(&ctx, id, .stdout, "head\n");
            try pushCommandOutputComplete(&ctx, id);
            try onCommandOutputChunk(&ctx, id, .stdout, "tail-no-nl");

            gate.release();
            var done = try ctx.managed_executions.wait(alloc, "exec-live-tail", 5_000, null);
            done.deinit(alloc);

            ctx.deinit();
            ctx_active = false;

            try std.testing.expectEqualStrings("head\ntail-no-nl\n", stderr_capture.bytes.items);
        }

        // Non-yielded commands (null id and non-running call_id) flush immediately on completion.
        {
            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(alloc);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(alloc);
            var ctx = AskContext.init(
                alloc,
                testConfig(),
                testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            defer ctx.deinit();
            ctx.output_mode = mode;

            try onCommandOutputChunk(&ctx, null, .stdout, "anon-tail");
            try pushCommandOutputComplete(&ctx, null);
            try std.testing.expectEqualStrings("anon-tail\n", stderr_capture.bytes.items);

            const idle_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_idle_done" };
            try onCommandOutputChunk(&ctx, idle_id, .stdout, "idle-tail");
            try pushCommandOutputComplete(&ctx, idle_id);
            try std.testing.expectEqualStrings("anon-tail\nidle-tail\n", stderr_capture.bytes.items);
        }
    }
}

test "CLI ask latches shell result secret cut per session across interact and stop" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ root, "latch-trace.log" });

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;

    const expectLatched = struct {
        fn check(scratch: Allocator, preview: ask_tool_call_json.ResultPreview, raw_len: usize) !void {
            const expected = try scratch.print(ask_tool_call_json.secret_cut_marker ++ "; {d} more bytes]", .{raw_len});
            try std.testing.expectEqualStrings(expected, preview.text);
            try std.testing.expect(preview.truncated);
            try std.testing.expectEqual(raw_len, preview.bytes);
        }
    }.check;

    // 1. Line-1 secret in run latches subsequent interact (success) and stop (error, including request-wrapped fallback).
    const run1_raw = "{\"session_id\":\"shell-1\",\"state\":\"running\",\"output_delta\":\"API_KEY=synth1\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_r1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = run1_raw },
        null,
        null,
    );
    const r1_preview = ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?;
    try std.testing.expect(std.mem.find(u8, r1_preview.text, "synth1") == null);

    const interact1_raw = "{\"session_id\":\"shell-1\",\"state\":\"completed\",\"output_delta\":\"after-one\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_i1", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" },
        "success",
        .{ .model_output = interact1_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, interact1_raw.len);

    const stop1_raw = "{\"session_id\":\"shell-1\",\"state\":\"stopped\",\"output_delta\":\"after-stop\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_s1", .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-1\"}" },
        "error",
        .{ .status = .failure, .model_output = stop1_raw },
        .command_failed,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, stop1_raw.len);

    const stop1_fallback_raw = "{\"state\":\"stopped\",\"output_delta\":\"after-stop-fallback\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_s1_fb", .name = "shell", .arguments_json = "{\"request\":{\"action\":\"stop\",\"session_id\":\"shell-1\"}}" },
        "error",
        .{ .status = .failure, .model_output = stop1_fallback_raw },
        .command_failed,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, stop1_fallback_raw.len);

    // 2. Length cut before secret still records the session as cut for subsequent interact.
    var len_raw: std.ArrayList(u8) = .empty;
    defer len_raw.deinit(alloc);
    try len_raw.appendSlice(alloc, "{\"session_id\":\"shell-len\",\"state\":\"running\",\"output_delta\":\"");
    try len_raw.appendNTimes(alloc, 'x', 4500);
    try len_raw.appendSlice(alloc, "API_KEY=synth2\"}");
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_r_len", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = len_raw.items },
        null,
        null,
    );
    const interact_len_raw = "{\"session_id\":\"shell-len\",\"state\":\"completed\",\"output_delta\":\"after-len\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_i_len", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-len\"}" },
        "success",
        .{ .model_output = interact_len_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, interact_len_raw.len);

    // 3. Distinct session_id stays uncut.
    const clean2_raw = "{\"session_id\":\"shell-2\",\"state\":\"completed\",\"output_delta\":\"clean-two\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_r2", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = clean2_raw },
        null,
        null,
    );
    const r2_preview = ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?;
    try std.testing.expect(!r2_preview.truncated);
    try std.testing.expectEqualStrings(clean2_raw, r2_preview.text);

    // 4. Empty session_id on a secret run does not latch an unrelated empty session_id or shell-3.
    const empty_sec_raw = "{\"session_id\":\"\",\"state\":\"running\",\"output_delta\":\"API_KEY=synth-empty\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_empty_sec", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = empty_sec_raw },
        null,
        null,
    );
    const empty_clean_raw = "{\"session_id\":\"\",\"state\":\"completed\",\"output_delta\":\"clean-empty\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_empty_ok", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"\"}" },
        "success",
        .{ .model_output = empty_clean_raw },
        null,
        null,
    );
    const empty_ok_preview = ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?;
    try std.testing.expect(!empty_ok_preview.truncated);
    try std.testing.expectEqualStrings(empty_clean_raw, empty_ok_preview.text);

    const clean3_raw = "{\"session_id\":\"shell-3\",\"state\":\"completed\",\"output_delta\":\"clean-three\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_r3", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = clean3_raw },
        null,
        null,
    );
    try std.testing.expectEqualStrings(clean3_raw, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?.text);

    // 5. Non-yielded shell(run) without session_id stays clean.
    const sync_raw = "{\"state\":\"completed\",\"output_delta\":\"clean-sync\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_sync", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = sync_raw },
        null,
        null,
    );
    try std.testing.expectEqualStrings(sync_raw, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?.text);

    // 6. Post-record exit TOCTOU: held output cut after run record and before completion still latches the session.
    const toctou_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_toctou" };
    try onCommandOutputChunk(&ctx, toctou_id, .stdout, "ok\n");
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_toctou", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = "{\"session_id\":\"shell-toctou\",\"state\":\"running\",\"output_delta\":\"ok\\n\"}" },
        null,
        null,
    );
    try onCommandOutputChunk(&ctx, toctou_id, .stdout, "API_KEY=synth-toctou\n");
    try pushCommandOutputComplete(&ctx, toctou_id);
    const toctou_after_raw = "{\"session_id\":\"shell-toctou\",\"state\":\"completed\",\"output_delta\":\"after-toctou\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_toctou_i", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-toctou\"}" },
        "success",
        .{ .model_output = toctou_after_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, toctou_after_raw.len);

    // 6a. Reused call_id after run fails closed on interact, even with a different session_id (isolated so cut-all does not mask later cases).
    {
        var reuse_stdout: TestCapture = .{};
        defer reuse_stdout.deinit(alloc);
        var reuse_stderr: TestCapture = .{};
        defer reuse_stderr.deinit(alloc);
        var reuse_ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&reuse_stdout, &reuse_stderr, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer reuse_ctx.deinit();
        reuse_ctx.output_mode = .json;
        const reuse_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_reuse" };
        try onCommandOutputChunk(&reuse_ctx, reuse_id, .stdout, "ok\n");
        try appendToolCallRecord(
            &reuse_ctx,
            .{ .id = "call_reuse", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
            "success",
            .{ .model_output = "{\"session_id\":\"shell-reuse\",\"state\":\"running\",\"output_delta\":\"ok\\n\"}" },
            null,
            null,
        );
        try onCommandOutputChunk(&reuse_ctx, reuse_id, .stdout, "API_KEY=synth-reuse\n");
        const reuse_after_raw = "{\"session_id\":\"shell-reuse-other\",\"state\":\"completed\",\"output_delta\":\"after-reuse\\n\"}";
        try appendToolCallRecord(
            &reuse_ctx,
            .{ .id = "call_reuse", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-reuse-other\"}" },
            "success",
            .{ .model_output = reuse_after_raw },
            null,
            null,
        );
        try expectLatched(arena, reuse_ctx.tool_call_records.items[reuse_ctx.tool_call_records.items.len - 1].own_result_preview.?, reuse_after_raw.len);
        try pushCommandOutputComplete(&reuse_ctx, reuse_id);
    }

    // 6b. Secret on run without newline propagates held.cut so subsequent stderr line is dropped.
    const nonl_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_nonl" };
    try onCommandOutputChunk(&ctx, nonl_id, .stdout, "API_KEY=synth-nonl");
    const before_nonl_len = stderr_capture.bytes.items.len;
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_nonl", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = "{\"session_id\":\"shell-nonl\",\"state\":\"running\",\"output_delta\":\"API_KEY=synth-nonl\"}" },
        null,
        null,
    );
    try onCommandOutputChunk(&ctx, nonl_id, .stdout, "post-yield-nonl-leak\n");
    try pushCommandOutputComplete(&ctx, nonl_id);
    try std.testing.expectEqual(before_nonl_len, stderr_capture.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "post-yield-nonl-leak") == null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "synth-nonl") == null);

    // 6c. PostToolUse hook_replaced does not unmask a latched preview.
    const hook_raw = "{\"session_id\":\"shell-1\",\"state\":\"completed\",\"output_delta\":\"after-hook\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_hook_latched", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" },
        "success",
        .{ .model_output = hook_raw },
        null,
        null,
    );
    try appendFinalToolResult(&ctx, "call_hook_latched", "HOOK-UNMASKED", true, false);
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    attachFinalResultsLocked(&ctx);
    ctx.tool_call_records_mutex.unlock(io_mod.getIo());
    const hook_preview = ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].result_preview.?;
    try expectLatched(arena, hook_preview, hook_raw.len);
    try std.testing.expect(std.mem.find(u8, hook_preview.text, "HOOK-UNMASKED") == null);

    // 6d. OOM inside appendToolCallRecordBestEffort fails closed for subsequent shell calls and stderr (including buffered pending output).
    {
        var oom_stdout: TestCapture = .{};
        defer oom_stdout.deinit(alloc);
        var oom_stderr: TestCapture = .{};
        defer oom_stderr.deinit(alloc);
        var oom_ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&oom_stdout, &oom_stderr, testPresentKeyStartup),
            "/tmp/workspace",
        );
        var oom_ctx_active = true;
        defer if (oom_ctx_active) oom_ctx.deinit();
        oom_ctx.output_mode = .json;
        const pre_oom_done: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_oom_pre_done" };
        const pre_oom_deinit: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_oom_pre_deinit" };
        try onCommandOutputChunk(&oom_ctx, pre_oom_done, .stdout, "pre-oom-pending");
        try onCommandOutputChunk(&oom_ctx, pre_oom_deinit, .stdout, "pre-oom-deinit-pending");
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        oom_ctx.alloc = failing.allocator();
        appendToolCallRecordBestEffort(
            &oom_ctx,
            .{ .id = "call_oom_r", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
            "success",
            .{ .model_output = "{\"session_id\":\"shell-oom\",\"state\":\"running\",\"output_delta\":\"API_KEY=synth-oom\\n\"}" },
            null,
            null,
        );
        oom_ctx.alloc = alloc;
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), oom_ctx.tool_call_records.items.len);
        const post_oom_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_oom_post_stderr" };
        try onCommandOutputChunk(&oom_ctx, post_oom_id, .stdout, "post-oom-stderr\n");
        try onCommandOutputChunk(&oom_ctx, pre_oom_done, .stdout, "more-after-oom\n");
        try pushCommandOutputComplete(&oom_ctx, pre_oom_done);
        const oom_after_raw = "{\"session_id\":\"shell-oom\",\"state\":\"completed\",\"output_delta\":\"after-oom\\n\"}";
        try appendToolCallRecord(
            &oom_ctx,
            .{ .id = "call_oom_i", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-oom\"}" },
            "success",
            .{ .model_output = oom_after_raw },
            null,
            null,
        );
        try expectLatched(arena, oom_ctx.tool_call_records.items[0].own_result_preview.?, oom_after_raw.len);
        const oom_nosid_raw = "{\"state\":\"completed\",\"output_delta\":\"after-oom-nosid\\n\"}";
        try appendToolCallRecord(
            &oom_ctx,
            .{ .id = "call_oom_nosid", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
            "success",
            .{ .model_output = oom_nosid_raw },
            null,
            null,
        );
        try expectLatched(arena, oom_ctx.tool_call_records.items[1].own_result_preview.?, oom_nosid_raw.len);
        oom_ctx.deinit();
        oom_ctx_active = false;
        try std.testing.expectEqual(@as(usize, 0), oom_stderr.bytes.items.len);
    }

    // 6e. Reusing call_id with a different session_id while uncut fails closed for subsequent shell calls and stderr.
    {
        var col_stdout: TestCapture = .{};
        defer col_stdout.deinit(alloc);
        var col_stderr: TestCapture = .{};
        defer col_stderr.deinit(alloc);
        var col_ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&col_stdout, &col_stderr, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer col_ctx.deinit();
        col_ctx.output_mode = .json;
        const col_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_col" };
        try onCommandOutputChunk(&col_ctx, col_id, .stdout, "ok\n");
        try appendToolCallRecord(
            &col_ctx,
            .{ .id = "call_col", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
            "success",
            .{ .model_output = "{\"session_id\":\"shell-col-a\",\"state\":\"running\",\"output_delta\":\"ok\\n\"}" },
            null,
            null,
        );
        const col_other_raw = "{\"session_id\":\"shell-col-b\",\"state\":\"completed\",\"output_delta\":\"col-b\\n\"}";
        try appendToolCallRecord(
            &col_ctx,
            .{ .id = "call_col", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-col-b\"}" },
            "success",
            .{ .model_output = col_other_raw },
            null,
            null,
        );
        try expectLatched(arena, col_ctx.tool_call_records.items[1].own_result_preview.?, col_other_raw.len);
        try std.testing.expect(col_ctx.cut_all_shell_sessions);
        const col_next_raw = "{\"session_id\":\"shell-col-c\",\"state\":\"completed\",\"output_delta\":\"col-c\\n\"}";
        try appendToolCallRecord(
            &col_ctx,
            .{ .id = "call_col_next", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
            "success",
            .{ .model_output = col_next_raw },
            null,
            null,
        );
        try expectLatched(arena, col_ctx.tool_call_records.items[2].own_result_preview.?, col_next_raw.len);
        const before_col_len = col_stderr.bytes.items.len;
        try onCommandOutputChunk(&col_ctx, .{ .turn_id = 1, .call_id = "call_col_next" }, .stdout, "after-col-stderr\n");
        try std.testing.expectEqual(before_col_len, col_stderr.bytes.items.len);
    }

    // 6f. Unterminated held.pending secret absent from model_output still cuts run and latches interact.
    const pend_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_pend" };
    try onCommandOutputChunk(&ctx, pend_id, .stdout, "API_KEY=synth-pending");
    const before_pend_len = stderr_capture.bytes.items.len;
    const pend_run_raw = "{\"session_id\":\"shell-pend\",\"state\":\"running\",\"output_delta\":\"clean-tail\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_pend", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = pend_run_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, pend_run_raw.len);
    const pend_i_raw = "{\"session_id\":\"shell-pend\",\"state\":\"completed\",\"output_delta\":\"after-pend\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_pend_i", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-pend\"}" },
        "success",
        .{ .model_output = pend_i_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, pend_i_raw.len);
    try pushCommandOutputComplete(&ctx, pend_id);
    try std.testing.expectEqual(before_pend_len, stderr_capture.bytes.items.len);

    // 6g. Truncated middle secret on run (held.cut true, model_output clean) cuts run's own preview.
    const mid_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_mid" };
    try onCommandOutputChunk(&ctx, mid_id, .stdout, "ok\nAPI_KEY=synth-mid\npost-mid-tail\n");
    const mid_run_raw = "{\"session_id\":\"shell-mid\",\"state\":\"running\",\"output_delta\":\"post-mid-tail\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_mid", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .model_output = mid_run_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, mid_run_raw.len);
    try pushCommandOutputComplete(&ctx, mid_id);

    try std.testing.expect(!ctx.cut_all_shell_sessions);

    // 7. Overflow fail-closed past the 96-session cap.
    for (0..100) |idx| {
        const call_id = try arena.print("call_ov_{d}", .{idx});
        const raw = try arena.print("{{\"session_id\":\"shell-ov-{d}\",\"state\":\"running\",\"output_delta\":\"API_KEY=synth-ov-{d}\\n\"}}", .{ idx, idx });
        try appendToolCallRecord(
            &ctx,
            .{ .id = call_id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
            "success",
            .{ .model_output = raw },
            null,
            null,
        );
    }
    const ov_clean_raw = "{\"session_id\":\"shell-ov-100\",\"state\":\"completed\",\"output_delta\":\"clean-after-ov\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "call_ov_100", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-ov-100\"}" },
        "success",
        .{ .model_output = ov_clean_raw },
        null,
        null,
    );
    try expectLatched(arena, ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?, ov_clean_raw.len);

    // 8. Dual white-box trace check: expected events logged without secret values or raw session ids.
    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "latch-trace.log", arena, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, trace, "event=shell_result_cut_recorded") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=shell_result_cut_latched") != null);
    try std.testing.expect(std.mem.find(u8, trace, "synth1") == null);
    try std.testing.expect(std.mem.find(u8, trace, "synth2") == null);
    try std.testing.expect(std.mem.find(u8, trace, "synth-toctou") == null);
    try std.testing.expect(std.mem.find(u8, trace, "shell-1") == null);
    try std.testing.expect(std.mem.find(u8, trace, "shell-len") == null);
    try std.testing.expect(std.mem.find(u8, trace, "shell-toctou") == null);
}

test "CLI ask held output and session cut latch fuzz preserves fail-closed invariants" {
    if (comptime std_builtin.target.os.tag == .wasi or std_builtin.target.os.tag == .windows) return error.SkipZigTest;
    const HeldOutputTestGate = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

        path_z: [:0]u8,
        fd: std.c.fd_t,
        released: std.atomic.Value(bool) = .init(false),

        fn create(alloc: Allocator, dir_path: []const u8, name: []const u8) !@This() {
            const path_z = try std.Io.Dir.path.joinZ(alloc, &.{ dir_path, name });
            errdefer alloc.free(path_z);
            if (mkfifo(path_z.ptr, 0o600) != 0) return error.FifoCreateFailed;
            const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
            if (fd < 0) return error.FifoOpenFailed;
            return .{ .path_z = path_z, .fd = fd };
        }

        fn release(self: *@This()) void {
            if (self.released.swap(true, .seq_cst)) return;
            const msg = "go\n";
            _ = std.c.write(self.fd, msg.ptr, msg.len);
        }

        fn deinit(self: *@This(), alloc: Allocator) void {
            self.release();
            _ = std.c.close(self.fd);
            alloc.free(self.path_z);
        }

        fn start(
            alloc: Allocator,
            ctx: *AskContext,
            exec_id: []const u8,
            call_id: []const u8,
            gate_path: []const u8,
        ) !void {
            const command = try alloc.print("IFS= read -r _ < '{s}' || true", .{gate_path});
            defer alloc.free(command);
            var started = try ctx.managed_executions.startCaptured(alloc, .{
                .execution_id = exec_id,
                .command = command,
                .cwd = "/tmp",
                .environment = .legacy,
                .authority = .{ .shell_allowed = .{
                    .fingerprint = .init(command_admission.CommandContext{
                        .command = command,
                        .resolved_cwd = "/tmp",
                        .target_os = std_builtin.target.os.tag,
                        .environment = .legacy,
                    }),
                    .source = .yolo,
                } },
                .max_output_bytes = 4096,
                .timeout_ms = 5_000,
                .command_artifact_dir = null,
                .output_chunk_lifecycle_id = .{ .turn_id = 1, .call_id = call_id },
                .output_chunk_ctx = @ptrCast(ctx),
                .on_output_chunk = onCommandOutputChunk,
                .yield_time_ms = 0,
            });
            defer started.deinit(alloc);
            try ctx.managed_executions.commitDelivery(started.snapshot.execution_id, started.reservation_id);
        }
    };
    const startGatedCapturedExecutionForTest = HeldOutputTestGate.start;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var prng = std.Random.DefaultPrng.init(0x5e1f_0042);
    const rng = prng.random();
    const actions = [_][]const u8{ "run", "interact", "stop" };
    const long_sid: [260]u8 = @splat('s');

    for (0..500) |iter| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena_ref(&arena_state);
        const scratch = arena_state.allocator();

        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        var ctx_active = true;
        defer if (ctx_active) ctx.deinit();
        ctx.output_mode = if (rng.boolean()) .json else .stream_events;

        const has_live = (iter % 25 == 0);
        var live_gate: ?HeldOutputTestGate = null;
        defer if (live_gate) |*gate| gate.deinit(alloc);
        if (has_live) {
            const gate_name = try scratch.print("fuzz-gate-{d}", .{iter});
            live_gate = try HeldOutputTestGate.create(alloc, root, gate_name);
            try startGatedCapturedExecutionForTest(alloc, &ctx, "fuzz-live", "sc-0-0", live_gate.?.path_z);
        }

        var session_cut: [6]bool = @splat(false);
        var stream_gen: [4]u32 = @splat(0);
        var stream_cut: [4]bool = @splat(false);
        var stream_split_armed: [4]bool = @splat(false);
        var stream_open: [4]bool = @splat(false);
        var stream_pending_len: [4]usize = @splat(0);
        var stream_session: [4]?u8 = @splat(null);
        var forbidden_stderr: std.ArrayList([]const u8) = .empty;
        var forbidden_preview: std.ArrayList([]const u8) = .empty;

        const steps = rng.intRangeAtMost(usize, 8, 16);
        for (0..steps) |step| {
            const op = rng.intRangeLessThan(u8, 0, 6);
            if (op < 4) {
                const action = actions[rng.intRangeLessThan(usize, 0, actions.len)];
                const is_error = rng.boolean();
                const sid_kind = rng.intRangeLessThan(u8, 0, 10);
                const valid_sid: ?u8 = if (sid_kind < 6) sid_kind else null;
                const sid_text: ?[]const u8 = switch (sid_kind) {
                    0...5 => try scratch.print("sess-{d}", .{sid_kind}),
                    6 => "",
                    7 => "null",
                    8 => &long_sid,
                    else => null,
                };
                const wrap_request = rng.boolean();
                const sid_where: u8 = if (sid_text == null) 3 else rng.intRangeLessThan(u8, 0, 3);
                const in_output = sid_where == 0 or sid_where == 1;
                const in_args = sid_where == 0 or sid_where == 2;

                var link_slot: ?usize = null;
                if (valid_sid != null) {
                    if (rng.boolean()) {
                        const cand = rng.intRangeLessThan(usize, 0, 4);
                        if (stream_session[cand] == null and stream_open[cand]) {
                            link_slot = cand;
                        }
                    }
                }
                const call_id = if (link_slot) |slot|
                    try scratch.print("sc-{d}-{d}", .{ slot, stream_gen[slot] })
                else
                    try scratch.print("rc-{d}-{d}", .{ iter, step });

                const args_json = if (in_args) blk: {
                    if (wrap_request) {
                        break :blk try scratch.print("{{\"request\":{{\"action\":\"{s}\",\"session_id\":\"{s}\"}}}}", .{ action, sid_text.? });
                    }
                    break :blk try scratch.print("{{\"action\":\"{s}\",\"session_id\":\"{s}\"}}", .{ action, sid_text.? });
                } else blk: {
                    if (wrap_request) {
                        break :blk try scratch.print("{{\"request\":{{\"action\":\"{s}\",\"command\":\"probe\"}}}}", .{action});
                    }
                    break :blk try scratch.print("{{\"action\":\"{s}\",\"command\":\"probe\"}}", .{action});
                };

                const has_secret = rng.intRangeLessThan(u8, 0, 4) == 0;
                const pad_len: usize = switch (rng.intRangeLessThan(u8, 0, 4)) {
                    0 => 0,
                    1 => rng.intRangeAtMost(usize, 1, 64),
                    2 => rng.intRangeAtMost(usize, 65, 512),
                    else => rng.intRangeAtMost(usize, 4096, 5000),
                };
                const token = try scratch.print("PLAINR{d}X{d}E", .{ iter, step });
                const sec_val = try scratch.print("SECR{d}X{d}E", .{ iter, step });

                var out_buf: std.ArrayList(u8) = .empty;
                if (in_output) {
                    try out_buf.appendSlice(scratch, try scratch.print("{{\"session_id\":\"{s}\",\"state\":\"running\",\"output_delta\":\"", .{sid_text.?}));
                } else {
                    try out_buf.appendSlice(scratch, "{\"state\":\"running\",\"output_delta\":\"");
                }
                if (has_secret) {
                    if (pad_len >= 4096) {
                        try out_buf.appendNTimes(scratch, 'p', pad_len);
                        try out_buf.appendSlice(scratch, try scratch.print("API_KEY={s} {s}", .{ sec_val, token }));
                    } else {
                        try out_buf.appendSlice(scratch, try scratch.print("API_KEY={s} {s}", .{ sec_val, token }));
                        try out_buf.appendNTimes(scratch, 'p', pad_len);
                    }
                } else {
                    try out_buf.appendSlice(scratch, token);
                    try out_buf.appendNTimes(scratch, 'p', pad_len);
                }
                try out_buf.appendSlice(scratch, "\"}");
                const model_output = out_buf.items;

                const own_held_cut = if (link_slot) |slot| stream_cut[slot] else false;
                const already_cut = (if (valid_sid) |s| session_cut[s] else false) or (own_held_cut and !has_secret);
                try appendToolCallRecord(
                    &ctx,
                    .{ .id = call_id, .name = "shell", .arguments_json = args_json },
                    if (is_error) "error" else "success",
                    .{ .status = if (is_error) .failure else .success, .model_output = model_output },
                    if (is_error) .command_failed else null,
                    null,
                );
                const preview = ctx.tool_call_records.items[ctx.tool_call_records.items.len - 1].own_result_preview.?;

                if (already_cut) {
                    try std.testing.expect(std.mem.startsWith(u8, preview.text, ask_tool_call_json.secret_cut_marker));
                    try std.testing.expect(preview.truncated);
                    try std.testing.expectEqual(model_output.len, preview.bytes);
                    try std.testing.expect(std.mem.find(u8, preview.text, token) == null);
                    try std.testing.expect(std.mem.find(u8, preview.text, sec_val) == null);
                    try forbidden_preview.append(scratch, token);
                } else if (has_secret) {
                    try std.testing.expect(std.mem.find(u8, preview.text, sec_val) == null);
                    if (valid_sid) |s| session_cut[s] = true;
                } else {
                    try std.testing.expect(std.mem.find(u8, preview.text, ask_tool_call_json.secret_cut_marker) == null);
                    if (model_output.len <= 4096) {
                        try std.testing.expect(!preview.truncated);
                        try std.testing.expect(std.mem.find(u8, preview.text, token) != null);
                    }
                }

                if (valid_sid) |s| {
                    if (link_slot) |slot| {
                        if (stream_open[slot]) {
                            stream_session[slot] = s;
                            if (stream_cut[slot]) session_cut[s] = true;
                        }
                    }
                }
            } else if (op == 4) {
                const slot = rng.intRangeLessThan(usize, 0, 4);
                const call_id = try scratch.print("sc-{d}-{d}", .{ slot, stream_gen[slot] });
                const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = call_id };
                const before_len = stderr_capture.bytes.items.len;
                const was_cut = stream_cut[slot];
                const token = try scratch.print("PLAINS{d}X{d}E", .{ iter, step });
                const sec_val = try scratch.print("SECS{d}X{d}E", .{ iter, step });

                var chunk: []const u8 = undefined;
                if (stream_split_armed[slot]) {
                    chunk = try scratch.print("KEY={s}\n", .{sec_val});
                    stream_split_armed[slot] = false;
                    stream_pending_len[slot] = 0;
                    stream_cut[slot] = true;
                    if (stream_session[slot]) |s| session_cut[s] = true;
                    try forbidden_stderr.append(scratch, sec_val);
                } else {
                    const kind = rng.intRangeLessThan(u8, 0, 4);
                    if (kind == 0) {
                        chunk = try scratch.print("API_KEY={s} {s}\n", .{ sec_val, token });
                        stream_pending_len[slot] = 0;
                        stream_cut[slot] = true;
                        if (stream_session[slot]) |s| session_cut[s] = true;
                        try forbidden_stderr.append(scratch, sec_val);
                        try forbidden_stderr.append(scratch, token);
                    } else if (kind == 1 and stream_pending_len[slot] < 16 * 1024) {
                        const pad: usize = if (rng.boolean()) 4096 else 16;
                        var buf: std.ArrayList(u8) = .empty;
                        try buf.appendNTimes(scratch, 'a', pad);
                        try buf.appendSlice(scratch, "API_");
                        chunk = buf.items;
                        stream_pending_len[slot] += chunk.len;
                        stream_split_armed[slot] = true;
                    } else if (kind == 2) {
                        chunk = try scratch.print("{s}\n", .{token});
                        stream_pending_len[slot] = 0;
                    } else {
                        chunk = token;
                        if (stream_pending_len[slot] + chunk.len > 32 * 1024) {
                            chunk = try scratch.print("{s}\n", .{token});
                            stream_pending_len[slot] = 0;
                        } else {
                            stream_pending_len[slot] += chunk.len;
                        }
                    }
                }

                stream_open[slot] = true;
                try onCommandOutputChunk(&ctx, id, .stdout, chunk);
                if (was_cut) {
                    try std.testing.expectEqual(before_len, stderr_capture.bytes.items.len);
                    try forbidden_stderr.append(scratch, token);
                }
            } else {
                const slot = rng.intRangeLessThan(usize, 0, 4);
                const call_id = try scratch.print("sc-{d}-{d}", .{ slot, stream_gen[slot] });
                const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = call_id };
                const before_len = stderr_capture.bytes.items.len;
                try pushCommandOutputComplete(&ctx, id);
                if (slot == 0 and has_live) {
                    if (stream_split_armed[0] or stream_cut[0]) {
                        try std.testing.expectEqual(before_len, stderr_capture.bytes.items.len);
                    }
                } else {
                    stream_gen[slot] += 1;
                    stream_cut[slot] = false;
                    stream_split_armed[slot] = false;
                    stream_open[slot] = false;
                    stream_pending_len[slot] = 0;
                    stream_session[slot] = null;
                }
            }
        }

        if (live_gate) |*gate| {
            gate.release();
            var done = try ctx.managed_executions.wait(alloc, "fuzz-live", 5_000, null);
            done.deinit(alloc);
        }
        for (ctx.tool_call_records.items) |record| {
            if (record.own_result_preview) |preview| {
                for (forbidden_preview.items) |needle| {
                    try std.testing.expect(std.mem.find(u8, preview.text, needle) == null);
                }
            }
        }
        ctx.deinit();
        ctx_active = false;

        for (forbidden_stderr.items) |needle| {
            try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, needle) == null);
        }
    }
}

test "jsonShellSessionId parses plain-header shell snapshots and skips json_depth on stdout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "shell-42",
        (try jsonShellSessionId(scratch, "state=running session_id=shell-42 backend=captured persistence=session\noutput:\nok", false)).?,
    );
    try std.testing.expect((try jsonShellSessionId(scratch, "state=running session_id=null backend=captured persistence=session", false)) == null);
    try std.testing.expect((try jsonShellSessionId(scratch, "state=running session_id=" ++ text_utils.repeat("a", 256) ++ " backend=captured persistence=session", false)) == null);
    try std.testing.expect((try jsonShellSessionId(scratch, "state=completed exit_code=0 duration_ms=1\noutput:\n" ++ text_utils.repeat("[", 200), false)) == null);
    // Arguments (unwrap=true) remain JSON-only; legacy JSON outputs still parse when unwrap=false.
    try std.testing.expect((try jsonShellSessionId(scratch, "state=running session_id=shell-42 backend=captured persistence=session", true)) == null);
    try std.testing.expectEqualStrings("shell-9", (try jsonShellSessionId(scratch, "{\"session_id\":\"shell-9\"}", false)).?);
    try std.testing.expectEqualStrings("shell-7", (try jsonShellSessionId(scratch, "{\"request\":{\"session_id\":\"shell-7\"}}", true)).?);
}

test "appendToolCallRecord emits legacy JSON for local shell plain snapshots only when unlatched" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;

    const plain = "state=completed exit_code=0 duration_ms=5\noutput:\nline \"q\"\n";
    const want_json = "{\"state\":\"completed\",\"exit_code\":0,\"duration_ms\":5,\"output_delta\":\"line \\\"q\\\"\\n\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "local_sh", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo\"}" },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    const local_preview = ctx.tool_call_records.items[0].own_result_preview.?;
    try std.testing.expectEqualStrings(want_json, local_preview.text);
    try std.testing.expectEqual(want_json.len, local_preview.bytes);

    // Non-shell and carried calls stay plain text even when output starts with state=.
    try appendToolCallRecord(
        &ctx,
        .{ .id = "other", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(plain, ctx.tool_call_records.items[1].own_result_preview.?.text);

    try appendToolCallRecord(
        &ctx,
        .{ .id = "carried", .name = "shell", .arguments_json = "{}", .carried_by = "toolbox" },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(want_json, ctx.tool_call_records.items[2].own_result_preview.?.text);

    // Non-plain local shell output falls back unchanged.
    try appendToolCallRecord(
        &ctx,
        .{ .id = "raw_err", .name = "shell", .arguments_json = "{}" },
        "error",
        .{ .status = .failure, .model_output = "plain failure" },
        .tool_failed,
        null,
    );
    try std.testing.expectEqualStrings("plain failure", ctx.tool_call_records.items[3].own_result_preview.?.text);

    // Latched local shell keeps the secret-cut marker sized from execution.model_output.len.
    const sec_plain = "state=running session_id=shell-99 backend=captured persistence=session\noutput:\nAPI_KEY=synth1\n";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "sec_run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"probe\"}" },
        "success",
        .{ .status = .success, .model_output = sec_plain },
        null,
        null,
    );
    const after_plain = "state=completed session_id=shell-99 backend=captured persistence=session exit_code=0\noutput:\ntail\n";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "sec_int", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-99\"}" },
        "success",
        .{ .status = .success, .model_output = after_plain },
        null,
        null,
    );
    const latched_preview = ctx.tool_call_records.items[5].own_result_preview.?;
    try std.testing.expect(std.mem.startsWith(u8, latched_preview.text, ask_tool_call_json.secret_cut_marker));
    try std.testing.expectEqual(after_plain.len, latched_preview.bytes);
    try std.testing.expect(latched_preview.truncated);

    // Unwrapped toolbox call carrying shell gets legacy JSON; non-toolbox carrier, provider-executed, and MCP stay plain.
    try appendToolCallRecord(
        &ctx,
        .{ .id = "tb_wrap", .name = "toolbox", .arguments_json = "{\"run\":\"shell\",\"arguments\":{}}" },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(want_json, ctx.tool_call_records.items[6].own_result_preview.?.text);

    try appendToolCallRecord(
        &ctx,
        .{ .id = "other_carrier", .name = "shell", .arguments_json = "{}", .carried_by = "other" },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(plain, ctx.tool_call_records.items[7].own_result_preview.?.text);

    try appendToolCallRecord(
        &ctx,
        .{ .id = "prov_sh", .name = "shell", .arguments_json = "{}", .provenance = .provider_executed },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(plain, ctx.tool_call_records.items[8].own_result_preview.?.text);

    try appendToolCallRecord(
        &ctx,
        .{ .id = "mcp_sh", .name = "shell", .arguments_json = "{}", .mcp_permission = .{ .name = "mcp_srv_shell" } },
        "success",
        .{ .status = .success, .model_output = plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(plain, ctx.tool_call_records.items[9].own_result_preview.?.text);

    // Toolbox-carried shell stop action gets legacy JSON.
    const stop_plain = "state=stopped session_id=shell-77 backend=captured persistence=session duration_ms=2";
    const stop_want = "{\"session_id\":\"shell-77\",\"state\":\"stopped\",\"backend\":\"captured\",\"persistence\":\"session\",\"duration_ms\":2,\"output_delta\":\"\"}";
    try appendToolCallRecord(
        &ctx,
        .{ .id = "tb_stop", .name = "toolbox", .arguments_json = "{\"run\":\"shell\",\"arguments\":{\"action\":\"stop\",\"session_id\":\"shell-77\"}}" },
        "success",
        .{ .status = .success, .model_output = stop_plain },
        null,
        null,
    );
    try std.testing.expectEqualStrings(stop_want, ctx.tool_call_records.items[10].own_result_preview.?.text);
}

test "CLI nonterminal progress preserves distinct not-run labels without duplicates" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .raw;

    const deps = agentRuntimeDeps(&ctx);
    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "deferred_write" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "deferred_write" },
        .text = "Writing file",
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "deferred_write" },
        .outcome = .{ .kind = .deferred, .summary = "Reading project instructions before continuing: Writing file" },
    } });
    try std.testing.expectEqualStrings("Writing file\n", stderr_capture.bytes.items);

    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 2, .call_id = "retry_write" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 2, .call_id = "retry_write" },
        .text = "Writing file",
    } });
    try std.testing.expectEqualStrings("Writing file\n", stderr_capture.bytes.items);
    try deps.push_tool_lifecycle(deps.ctx, .{ .terminal = .{
        .id = .{ .turn_id = 2, .call_id = "retry_write" },
        .outcome = .{ .kind = .deferred, .summary = "Reading project instructions before continuing: Writing file" },
    } });

    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 3, .call_id = "final_retry_write" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 3, .call_id = "final_retry_write" },
        .text = "Writing file",
    } });
    try std.testing.expectEqualStrings("Writing file\n", stderr_capture.bytes.items);

    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 4, .call_id = "resolved_write" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 4, .call_id = "resolved_write" },
        .text = "Writing build/pkg/proof.txt",
    } });
    try std.testing.expectEqualStrings(
        "Writing file\nWriting build/pkg/proof.txt\n",
        stderr_capture.bytes.items,
    );

    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 5, .call_id = "invalid_fetch" },
        .reconciles_provisional_call_id = null,
        .tool_name = "web_fetch",
        .activity_kind = .read,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 5, .call_id = "invalid_fetch" },
        .text = "Fetching",
    } });
    try std.testing.expectEqualStrings(
        "Writing file\nWriting build/pkg/proof.txt\n",
        stderr_capture.bytes.items,
    );

    try deps.push_tool_lifecycle(deps.ctx, .{ .provisional = .{
        .id = .{ .turn_id = 6, .call_id = "streamed_read" },
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 6, .call_id = "streamed_read" },
        .text = "Reading streamed input",
    } });
    try std.testing.expectEqualStrings(
        "Writing file\nWriting build/pkg/proof.txt\nReading streamed input\n",
        stderr_capture.bytes.items,
    );

    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "legacy_deferred_write" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 7, .call_id = "legacy_deferred_write" },
        .text = "Writing legacy file",
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "legacy_deferred_write" },
        .outcome = .{ .kind = .denied, .summary = "Not executed: Writing legacy file" },
    } });
    try std.testing.expectEqualStrings(
        "Writing file\nWriting build/pkg/proof.txt\nReading streamed input\nWriting legacy file\n",
        stderr_capture.bytes.items,
    );

    try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 8, .call_id = "legacy_retry_write" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } });
    try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
        .id = .{ .turn_id = 8, .call_id = "legacy_retry_write" },
        .text = "Writing legacy file",
    } });
    try std.testing.expectEqualStrings(
        "Writing file\nWriting build/pkg/proof.txt\nReading streamed input\nWriting legacy file\n",
        stderr_capture.bytes.items,
    );
}

test "CLI nonterminal modes omit TUI-styled provisional tool progress lines and keep authoritative progress" {
    const alloc = std.testing.allocator;
    for ([_]OutputMode{ .json, .stream_events, .quiet, .raw }) |mode| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = mode;

        const deps = agentRuntimeDeps(&ctx);
        try deps.push_tool_lifecycle(deps.ctx, .{ .provisional = .{
            .id = .{ .turn_id = 1, .call_id = "read_1" },
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
        try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
            .id = .{ .turn_id = 1, .call_id = "read_1" },
            .text = "\xe2\x97\x8f Reading\x1b[0m \x1b[38;5;000245ma.txt\x1b[0m",
        } });
        try std.testing.expectEqualStrings("", stderr_capture.bytes.items);

        try deps.push_tool_lifecycle(deps.ctx, .{ .authoritative_started = .{
            .id = .{ .turn_id = 1, .call_id = "read_1" },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        } });
        try deps.push_tool_lifecycle(deps.ctx, .{ .progress = .{
            .id = .{ .turn_id = 1, .call_id = "read_1" },
            .text = "Reading a.txt",
        } });
        try std.testing.expectEqualStrings("Reading a.txt\n", stderr_capture.bytes.items);
        try std.testing.expect(!deps.early_tool_request_notices);
    }
}

test "CLI output mode selection preserves machine output precedence" {
    try std.testing.expectEqual(OutputMode.json, selectOutputMode(true, true, true, true));
    try std.testing.expectEqual(OutputMode.stream_events, selectAskOutputMode(.{
        .stream_events = true,
        .stdout_is_tty = true,
        .no_color = true,
    }));
    try std.testing.expectEqual(OutputMode.quiet, selectOutputMode(true, false, true, false));
    try std.testing.expectEqual(OutputMode.raw, selectOutputMode(false, false, false, true));
    try std.testing.expectEqual(OutputMode.terminal, selectOutputMode(false, false, true, false));
    try std.testing.expectEqual(OutputMode.terminal_no_color, selectOutputMode(false, false, true, true));
}

test "fx ask persists recovery checkpoints via save_recovery_record and append_turn_piece" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var session_id: []u8 = &.{};
    defer alloc.free(session_id);
    const rec1: [32]u8 = @splat(0x11);
    const rec2: [32]u8 = @splat(0x22);

    {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), workspace);
        defer ctx.deinit();

        var store = try session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        var permission_state = try ctx.session.snapshotPermissionState(alloc);
        defer permission_state.deinit(alloc);
        const v2 = try session_adapter.Session.create(alloc, &store, workspace, .ask, .{
            .preferences = .{ .provider = .gateway, .model = @constCast("model"), .effort = .auto, .fast_mode = false, .ultrafast_mode = false },
            .language = ctx.session.languageSnapshot(),
            .permission_state = permission_state,
        });
        defer v2.close();
        session_id = try alloc.dupe(u8, v2.id());
        ctx.v2 = v2;
        defer ctx.v2 = null;

        const deps = agentRuntimeDeps(&ctx);
        const save_rec = deps.save_recovery_record orelse return error.TestUnexpectedResult;
        try deps.append_turn_piece.?(deps.ctx, .{
            .user = .{ .text = @constCast("resume me") },
            .execution = .{},
            .recovery_record = .{ .save = .{ .record = rec1 } },
        });
        try std.testing.expect(try save_rec(deps.ctx, .{ .save = .{ .record = rec2 } }));
        try std.testing.expect(try save_rec(deps.ctx, .clear));
        try std.testing.expect(try save_rec(deps.ctx, .{ .save = .{ .record = rec2 } }));
    }

    var reopened_store = try session_adapter.Store.open(alloc, home);
    defer reopened_store.deinit(alloc);
    const reopened = try session_adapter.Session.resumeSession(alloc, &reopened_store, .{ .id = session_id }, workspace, .ask);
    defer reopened.close();
    const interrupted = (try reopened.interruptedRequest()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &rec2, &(interrupted.record orelse return error.TestUnexpectedResult));
}

test "fx ask returns a tool-call write the session refuses to the runtime" {
    // A refused write: after the close marked the session, the tool calls of
    // another prompt would supersede its open turn, and the close holds that
    // end back. `fx ask` used to trace the error and return, so the runtime
    // ran the tools with no saved intent; now the runtime ends the turn
    // (`src/core/agent/runtime/orchestrator.zig` test "running tool calls
    // reach append_turn_piece before they run").
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), workspace);
    defer ctx.deinit();
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var permission_state = try ctx.session.snapshotPermissionState(alloc);
    defer permission_state.deinit(alloc);
    const v2 = try session_adapter.Session.create(alloc, &store, workspace, .ask, .{
        .preferences = .{ .provider = .gateway, .model = @constCast("model"), .effort = .auto, .fast_mode = false, .ultrafast_mode = false },
        .language = ctx.session.languageSnapshot(),
        .permission_state = permission_state,
    });
    defer v2.close();
    ctx.v2 = v2;
    defer ctx.v2 = null;

    const deps = agentRuntimeDeps(&ctx);
    try deps.append_turn_piece.?(deps.ctx, .{ .user = .{ .text = @constCast("work") }, .execution = .{} });
    _ = session_adapter.closeOpenTurns();
    const running = [_]types.ToolCall{.{ .id = "call_1", .name = "write_file", .arguments_json = "{}" }};
    try std.testing.expectError(error.TurnEndHeld, deps.append_turn_piece.?(deps.ctx, .{
        .user = .{ .text = @constCast("another prompt") },
        .execution = .{},
        .running_calls = &running,
    }));
}

const RefusedStderr = struct {
    written: usize = 0,

    fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
        const self: *RefusedStderr = @ptrCast(@alignCast(raw_ctx.?));
        self.written += text.len;
        return error.OutputWriteFailed;
    }
};

const HungUpStdout = struct {
    fn write(_: ?*anyopaque, _: []const u8) !void {
        return error.TerminalHungUp;
    }
};

test "an answer write that finds the stdout terminal hung up sets the hang-up flag, not the write failure" {
    var stdout: TestCapture = .{};
    defer stdout.deinit(std.testing.allocator);
    var ctx: AskContext = undefined;
    // An MCP question takes the prompt lock.
    ctx.cli_prompt_mutex = .init;
    ctx.stderr_gate = .{};
    ctx.presenter = null;
    ctx.use_process_interrupt_flag = false;
    ctx.worker = .{};
    ctx.deps = testPromptRunDeps(&stdout, &stdout, testPresentKeyStartup);
    ctx.deps.write_stdout = HungUpStdout.write;
    ctx.output_write_failed = false;
    ctx.output_reader_gone = false;
    ctx.output_terminal_hung_up = .init(false);
    ctx.mcp_terminal_hung_up = .init(false);

    try std.testing.expectError(error.TerminalHungUp, ctx.writeStdout("answer"));
    try std.testing.expect(ctx.output_terminal_hung_up.load(.acquire));
    try std.testing.expect(!ctx.output_write_failed);
    try std.testing.expect(!ctx.output_reader_gone);
}

test "a model request refused after the terminal hung up writes no error line and ends the ask on the hang-up" {
    // The ask drew its first rows, sent its request, and the terminal closed before the 401 came back.
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    var presenter = try ask_presentation.Runtime.initConfiguredForTest(
        alloc,
        .{ .model = "openai/gpt-5" },
        true,
        slave,
        .{
            .rows = 20,
            .cols = 60,
            .content_bottom = 20,
            .divider_top_row = 20,
            .input_row = 20,
        },
        .{ .row = 1, .col = 1 },
        false,
    );
    defer presenter.deinit();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .terminal_no_color;
    ctx.presenter = &presenter;
    master.?.close(io_mod.getIo());
    master = null;

    try pushHttpError(@ptrCast(&ctx), .unauthorized, "provider rejected secret-key body", .ai_gateway_api_key);

    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
    try std.testing.expect(ctx.output_terminal_hung_up.load(.acquire));
    try std.testing.expect(ctx.failed);
    // The hang-up the presentation found also stops the subagents: no turn starts after it.
    var tree: RecordingTree = .{};
    try std.testing.expectError(error.TerminalHungUp, stopTreeOnTerminalHangUp(&ctx, &tree, .none));
    try std.testing.expect(tree.closed);
}

const StdoutHungUp = struct {
    fn yes(_: ?*anyopaque) bool {
        return true;
    }
};

test "a model request refused in --json, --stream-events, or --quiet after stdout hung up writes no error line and ends the ask on the hang-up" {
    // These modes draw nothing, so no write to stdout found the hang-up before the 401 came back.
    const alloc = std.testing.allocator;
    for ([_]OutputMode{ .json, .stream_events, .quiet }) |mode| {
        errdefer std.debug.print("failed mode: {s}\n", .{@tagName(mode)});
        for ([_]bool{ true, false }) |hung_up| {
            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(alloc);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(alloc);
            var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
            if (hung_up) deps.stdout_hung_up = StdoutHungUp.yes;
            var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
            defer ctx.deinit();
            ctx.output_mode = mode;
            ctx.presenter = null;

            try pushHttpError(@ptrCast(&ctx), .unauthorized, "provider rejected secret-key body", .ai_gateway_api_key);

            try std.testing.expect(ctx.failed);
            try std.testing.expectEqual(hung_up, ctx.output_terminal_hung_up.load(.acquire));
            if (hung_up) {
                try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
            } else {
                // On a stdout that did not hang up, the refusal is still reported.
                try std.testing.expect(std.mem.startsWith(u8, stderr_capture.bytes.items, "fx ask: "));
            }
        }
    }
}

test "a hang-up that a write to stdout found closes the subagent tree, as one a question found does" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var stdin: ScriptedStdin = .{ .lines = &.{"design"} };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.write_stdout = HungUpStdout.write;
    deps.stdin_ctx = &stdin;
    deps.read_stdin_line = ScriptedStdin.read;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.presenter = null;

    var before: RecordingTree = .{};
    try stopTreeOnTerminalHangUp(&ctx, &before, .none);
    try std.testing.expect(!before.closed);

    try std.testing.expectError(error.TerminalHungUp, ctx.writeStdout("answer"));
    try std.testing.expect(!ctx.mcp_terminal_hung_up.load(.acquire));
    var waiting: RecordingTree = .{};
    try std.testing.expectError(error.TerminalHungUp, stopTreeOnTerminalHangUp(&ctx, &waiting, .none));
    try std.testing.expect(waiting.closed);
    var taken: RecordingTree = .{};
    try std.testing.expectError(error.TerminalHungUp, stopTreeOnTerminalHangUp(&ctx, &taken, .dropped));
    try std.testing.expect(taken.closed);
    // No question is asked on the dead terminal either.
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Team?", .options = &.{} }};
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    try std.testing.expectError(error.TerminalHungUp, askTerminalMcpQuestion(@ptrCast(&ctx), alloc, &entries, 0, null));
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), stdin.next);
}

test "an MCP question with the terminal already hung up asks nothing and returns TerminalHungUp" {
    var stdout: TestCapture = .{};
    defer stdout.deinit(std.testing.allocator);
    var stderr: RefusedStderr = .{};
    var ctx: AskContext = undefined;
    ctx.deps = testPromptRunDeps(&stdout, &stdout, testPresentKeyStartup);
    ctx.deps.stderr_ctx = &stderr;
    ctx.deps.write_stderr = RefusedStderr.write;
    ctx.alloc = std.testing.allocator;
    ctx.presenter = null;
    ctx.use_process_interrupt_flag = false;
    ctx.worker = .{};
    ctx.cli_prompt_mutex = .init;
    ctx.stderr_gate = .{};
    ctx.stderr_line_open = .init(false);
    ctx.answer_line_open = .init(false);
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    ctx.output_terminal_hung_up = .init(false);
    ctx.mcp_terminal_hung_up = .init(true);
    const origin: tool_mcp_runtime.InputOrigin = .{
        .wire = .modern_mcp,
        .kind = .host,
        .server_name = "",
        .operation = .{ .tools_call = "" },
        .connection_generation = 0,
        .client_generation = 0,
        .catalog_generation = 0,
        .request_generation = 0,
        .auth_generation = 0,
        .deadline_ms = 0,
    };
    const required: tool_mcp_runtime.InputRequired = .{
        .input_requests_json = "{\"team\":{\"method\":\"elicitation/create\",\"params\":{\"message\":\"Team?\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"team\":{\"type\":\"string\",\"oneOf\":[{\"const\":\"design\",\"title\":\"Design\"}]}},\"required\":[\"team\"]}}}}",
    };
    try std.testing.expectError(error.TerminalHungUp, respondToAskMcpInput(@ptrCast(&ctx), std.testing.allocator, origin, required));
    try std.testing.expectEqual(@as(usize, 0), stderr.written);
}

test "an MCP question that waited while the terminal hung up writes nothing and returns TerminalHungUp" {
    // A second question can pass respondToAskMcpInput's check before the first
    // finds the terminal gone, then wait for the prompt; it must check again.
    var stdout: TestCapture = .{};
    defer stdout.deinit(std.testing.allocator);
    var stderr: RefusedStderr = .{};
    var ctx: AskContext = undefined;
    ctx.deps = testPromptRunDeps(&stdout, &stdout, testPresentKeyStartup);
    ctx.deps.stderr_ctx = &stderr;
    ctx.deps.write_stderr = RefusedStderr.write;
    ctx.alloc = std.testing.allocator;
    ctx.presenter = null;
    ctx.use_process_interrupt_flag = false;
    ctx.worker = .{};
    ctx.cli_prompt_mutex = .init;
    ctx.stderr_gate = .{};
    ctx.stderr_line_open = .init(false);
    ctx.answer_line_open = .init(false);
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    ctx.output_terminal_hung_up = .init(false);
    ctx.mcp_terminal_hung_up = .init(true);
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Team?", .options = &.{} }};
    try std.testing.expectError(error.TerminalHungUp, askTerminalMcpQuestion(@ptrCast(&ctx), std.testing.allocator, &entries, 0, null));
    try std.testing.expectEqual(@as(usize, 0), stderr.written);
}

/// Two MCP questions share one prompt lock and one presentation lock. The
/// first finds the terminal gone inside them. Its answers slice is freed
/// after the locks are released and before the wrapper marks the hang-up, so
/// the second question gets the locks at that point. Events are the only
/// waits, each bounded, so a failure cannot hang.
const OutsideLockRace = struct {
    stderr_calls: std.atomic.Value(usize) = .init(0),
    leaked_writes: std.atomic.Value(usize) = .init(0),
    second_may_start: std.Io.Event = .unset,
    second_done: std.Io.Event = .unset,
    free_blocked: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),

    fn timeout() std.Io.Timeout {
        return .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } };
    }

    /// The first write runs inside the lock: it starts the second question, then
    /// finds the terminal gone. Any later write is the second question on the dead terminal.
    fn writeStderr(raw_ctx: ?*anyopaque, _: []const u8) !void {
        const self: *OutsideLockRace = @ptrCast(@alignCast(raw_ctx.?));
        if (self.stderr_calls.fetchAdd(1, .seq_cst) == 0) {
            self.second_may_start.set(std.testing.io);
        } else {
            _ = self.leaked_writes.fetchAdd(1, .seq_cst);
        }
        return error.TerminalHungUp;
    }

    const gate_vtable: std.mem.Allocator.VTable = .{
        .alloc = gateAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = gateFree,
    };

    fn allocator(self: *OutsideLockRace) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &gate_vtable };
    }

    fn gateAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    /// The first free is the answers slice. It waits until the second question has finished.
    fn gateFree(raw_ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OutsideLockRace = @ptrCast(@alignCast(raw_ctx));
        if (!self.free_blocked.swap(true, .seq_cst)) {
            self.second_done.waitTimeout(std.testing.io, timeout()) catch self.timed_out.store(true, .seq_cst);
        }
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

fn runFirstMcpQuestion(race: *OutsideLockRace, ctx: *AskContext, entries: []const types.QuestionBatchEntry, result: *anyerror!?[][]u8) void {
    result.* = askTerminalMcpQuestion(@ptrCast(ctx), race.allocator(), entries, 0, null);
}

fn runSecondMcpQuestion(race: *OutsideLockRace, ctx: *AskContext, entries: []const types.QuestionBatchEntry, result: *anyerror!?[][]u8) void {
    race.second_may_start.waitTimeout(std.testing.io, OutsideLockRace.timeout()) catch {
        race.timed_out.store(true, .seq_cst);
        return;
    };
    result.* = askTerminalMcpQuestion(@ptrCast(ctx), std.testing.allocator, entries, 0, null);
    race.second_done.set(std.testing.io);
}

test "fx ask shows the turn's word for each phase update: Working, Thinking, and no row for text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-turn-phase.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var presenter = try ask_presentation.Runtime.initConfiguredForTest(
        std.testing.allocator,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        .{
            .rows = 20,
            .cols = 60,
            .content_bottom = 20,
            .divider_top_row = 20,
            .input_row = 20,
        },
        .{ .row = 1, .col = 1 },
        true,
    );
    defer presenter.deinit();
    var ctx: AskContext = undefined;
    // An MCP question takes the prompt lock.
    ctx.cli_prompt_mutex = .init;
    ctx.stderr_gate = .{};
    ctx.presenter = &presenter;
    const Expected = @TypeOf(presenter.activity_row);
    const steps = [_]struct { types.TurnPhase, Expected }{
        .{ .generating, .hidden },
        .{ .working, .working },
        .{ .thinking, .thinking },
        .{ .running, .hidden },
        // The step after a call begins as working before its model does
        // anything: the row stays hidden, as the TUI keeps Running.
        .{ .working, .hidden },
        .{ .thinking, .thinking },
        .{ .generating, .hidden },
        .{ .working, .working },
    };
    for (steps) |step| {
        try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = step[0] } });
        try std.testing.expectEqual(step[1], presenter.activity_row);
    }
}

test "an MCP question that waits for another's prompt after a hang-up writes nothing" {
    var stdout: TestCapture = .{};
    defer stdout.deinit(std.testing.allocator);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-mcp-lock-race.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var presenter = try ask_presentation.Runtime.initConfiguredForTest(
        std.testing.allocator,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        .{
            .rows = 20,
            .cols = 60,
            .content_bottom = 20,
            .divider_top_row = 20,
            .input_row = 20,
        },
        .{ .row = 1, .col = 1 },
        true,
    );
    defer presenter.deinit();
    defer ask_presentation.clearStopWaiting();

    var race: OutsideLockRace = .{};
    var ctx: AskContext = undefined;
    ctx.deps = testPromptRunDeps(&stdout, &stdout, testPresentKeyStartup);
    ctx.deps.stderr_ctx = &race;
    ctx.deps.write_stderr = OutsideLockRace.writeStderr;
    ctx.alloc = std.testing.allocator;
    ctx.presenter = &presenter;
    ctx.use_process_interrupt_flag = false;
    ctx.worker = .{};
    ctx.cli_prompt_mutex = .init;
    ctx.stderr_gate = .{};
    ctx.stderr_line_open = .init(false);
    ctx.answer_line_open = .init(false);
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    ctx.output_terminal_hung_up = .init(false);
    ctx.mcp_terminal_hung_up = .init(false);
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
        .{ .question = "Name?", .options = &.{} },
    };
    const entry_slice: []const types.QuestionBatchEntry = &entries;
    var first_result: anyerror!?[][]u8 = error.NotRun;
    var second_result: anyerror!?[][]u8 = error.NotRun;
    const second_thread = try std.Thread.spawn(.{}, runSecondMcpQuestion, .{ &race, &ctx, entry_slice, &second_result });
    const first_thread = try std.Thread.spawn(.{}, runFirstMcpQuestion, .{ &race, &ctx, entry_slice, &first_result });
    first_thread.join();
    second_thread.join();

    try std.testing.expect(!race.timed_out.load(.seq_cst));
    try std.testing.expectError(error.TerminalHungUp, first_result);
    try std.testing.expectError(error.TerminalHungUp, second_result);
    try std.testing.expectEqual(@as(usize, 0), race.leaked_writes.load(.seq_cst));
    try std.testing.expect(ctx.mcp_terminal_hung_up.load(.acquire));
}

test "a hang-up inside an MCP question stops presentation and cancels the parent turn before releasing the prompt lock" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-mcp-hangup-order.log", .{ .read = true });
    defer output.close(io);
    var presenter = try ask_presentation.Runtime.initConfiguredForTest(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        .{
            .rows = 20,
            .cols = 60,
            .content_bottom = 20,
            .divider_top_row = 20,
            .input_row = 20,
        },
        .{ .row = 1, .col = 1 },
        true,
    );
    defer presenter.deinit();
    defer ask_presentation.clearStopWaiting();

    const Gate = struct {
        in_prompt: std.Io.Event = .unset,
        release_prompt: std.Io.Event = .unset,

        fn readLine(raw: ?*anyopaque, _: Allocator) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.in_prompt.set(io_mod.getIo());
            self.release_prompt.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            return error.TerminalHungUp;
        }
    };

    var gate: Gate = .{};
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.stdin_ctx = &gate;
    deps.read_stdin_line = Gate.readLine;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.presenter = &presenter;
    ctx.use_process_interrupt_flag = false;
    ctx.mcp_elicitation_capabilities = .{ .form = true };

    const entries = [_]types.QuestionBatchEntry{.{ .question = "Team?", .options = &.{} }};
    var question_result: anyerror!?[][]u8 = error.NotRun;
    const Runner = struct {
        fn runQuestion(c: *AskContext, a: Allocator, e: []const types.QuestionBatchEntry, out: *anyerror!?[][]u8) void {
            out.* = askTerminalMcpQuestionAnswers(c, a, e, std.math.maxInt(i64), null);
        }
        fn runParentWrite(p: *ask_presentation.Runtime, g: *Gate) void {
            g.in_prompt.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            // Signal the child to hang up once parent is about to block on presenter.mutex.
            g.release_prompt.set(io_mod.getIo());
            p.pushText("PARENT_WAITING\n") catch |err| switch (err) {
                // Presentation stays quiet after hang-up; ignore write errors if any.
                else => {},
            };
        }
    };

    var q_future = try io.concurrent(Runner.runQuestion, .{ &ctx, alloc, &entries, &question_result });
    var p_future = try io.concurrent(Runner.runParentWrite, .{ &presenter, &gate });
    q_future.await(io);
    p_future.await(io);

    try std.testing.expectError(error.TerminalHungUp, question_result);
    try std.testing.expect(ctx.mcp_terminal_hung_up.load(.acquire));
    try std.testing.expect(ctx.cancelFlag().load(.seq_cst));
    try std.testing.expectEqualStrings("unknown_after_cancel", @tagName(presenter.live_place));

    // Nothing from main's queued write may appear in the presentation output.
    var read_file = try tmp.dir.openFile(std.testing.io, "ask-mcp-hangup-order.log", .{});
    defer read_file.close(io);
    const written = try io_mod.readFileToEnd(alloc, &read_file, 64 * 1024);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "PARENT_WAITING") == null);

    // Even if a child report arrived, takeSteeringBoundary interrupts instead of starting another step.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const boundary = try takeSteeringBoundary(@ptrCast(&ctx), arena_state.allocator(), 1, .model);
    try std.testing.expectEqual(worker_runtime.SteeringBoundaryResult.interrupt, boundary);
}

test "a hang-up inside a permission approval prompt marks hang-up, stops presentation, and cancels the parent turn" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const HungPermission = struct {
        fn prompt(
            _: ?*anyopaque,
            _: Allocator,
            _: ?*anyopaque,
            _: *const fn (?*anyopaque, []const u8) anyerror!void,
            _: permission_request.PermissionRequest,
            _: ?*const diff_mod.FileReview,
            _: ?*anyopaque,
            _: ?*const fn (?*anyopaque) void,
            _: ?PromptCancel,
        ) anyerror!PermissionApprovalPromptResult {
            return error.TerminalHungUp;
        }
    };

    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt = HungPermission.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;
    ctx.prompt_permissions = true;
    ctx.use_process_interrupt_flag = false;

    try std.testing.expectError(error.TerminalHungUp, promptCliPermissionApproval(&ctx, .{ .label = "shell: echo hi" }, null, null));
    try std.testing.expect(ctx.mcp_terminal_hung_up.load(.acquire));
    try std.testing.expect(ctx.cancelFlag().load(.seq_cst));
    // A second prompt sees the hang-up immediately without invoking the prompter.
    try std.testing.expectError(error.TerminalHungUp, promptCliPermissionApproval(&ctx, .{ .label = "shell: echo two" }, null, null));
}

/// Answers an MCP question from a script in place of stdin, then reports end of input.
const ScriptedStdin = struct {
    lines: []const []const u8,
    next: usize = 0,

    fn read(raw_ctx: ?*anyopaque, alloc: Allocator) anyerror![]u8 {
        const self: *ScriptedStdin = @ptrCast(@alignCast(raw_ctx.?));
        if (self.next >= self.lines.len) return error.EndOfStream;
        defer self.next += 1;
        return alloc.dupe(u8, self.lines[self.next]);
    }
};

test "an MCP question reads its answers only while it owns the terminal's prompt lock, so an open approval prompt never reads them" {
    // A command's approval prompt lets the presentation go while it waits,
    // so a question that took only the presentation could read stdin beside
    // it, and a `y` meant for one could answer the other.
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stdout_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    const Watched = struct {
        script: ScriptedStdin,
        ctx: *AskContext,
        reads_without_lock: usize = 0,

        fn read(raw_ctx: ?*anyopaque, read_alloc: Allocator) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            // The lock is the question's own while it reads, so another try fails.
            if (self.ctx.cli_prompt_mutex.tryLock()) {
                self.reads_without_lock += 1;
                self.ctx.cli_prompt_mutex.unlock(io_mod.getIo());
            }
            return ScriptedStdin.read(&self.script, read_alloc);
        }
    };
    var stdin: Watched = .{ .script = .{ .lines = &.{ "design", "west" } }, .ctx = &ctx };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = Watched.read;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
    };
    const answers = (try askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null)).?;
    defer {
        for (answers) |answer| alloc.free(answer);
        alloc.free(answers);
    }
    try std.testing.expectEqual(@as(usize, 2), stdin.script.next);
    try std.testing.expectEqual(@as(usize, 0), stdin.reads_without_lock);
    // Free again once the question ends.
    try std.testing.expect(ctx.cli_prompt_mutex.tryLock());
    ctx.cli_prompt_mutex.unlock(io_mod.getIo());
}

test "an MCP question that ends before its last answer returns null and frees the answers it read" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stdout_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var stdin: ScriptedStdin = .{ .lines = &.{"design"} };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
        .{ .question = "Name?", .options = &.{} },
    };
    const answers = try askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null);
    try std.testing.expect(answers == null);
    try std.testing.expectEqual(@as(usize, 1), stdin.next);
}

test "an MCP question writes its text, labels, and descriptions terminal-safe, whatever the server's checks left" {
    // The prompt never counts on the elicitation code to clean each field
    // first.
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var stdin: ScriptedStdin = .{ .lines = &.{"1"} };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const options = [_]types.QuestionOption{
        .{ .label = "safe\n  2. fake", .description = "red \x1b[31mtext\u{009b}2J" },
    };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Pick\x1b]52;c;ZXZpbA==\x07 one\nof these", .options = &options },
    };
    const answers = (try askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null)).?;
    defer {
        for (answers) |answer| alloc.free(answer);
        alloc.free(answers);
    }
    const written = stderr_capture.bytes.items;
    // No escape sequence and no C1 control reaches the terminal.
    try std.testing.expect(std.mem.findScalar(u8, written, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, written, "\u{009b}") == null);
    try std.testing.expect(std.mem.find(u8, written, "Pick\\x1b]52;c;ZXZpbA==\\x07 one\nof these\n") != null);
    // A label is one line, so it starts no line that looks like an option.
    try std.testing.expect(std.mem.find(u8, written, "\n  2. fake") == null);
    try std.testing.expect(std.mem.find(u8, written, "  1. safe\\x0a  2. fake — red \\x1b[31mtext\\u{009b}2J\n") != null);
}

test "an MCP question whose input ends before its first answer returns null and frees its answer list" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stdout_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var stdin: ScriptedStdin = .{ .lines = &.{} };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
        .{ .question = "Name?", .options = &.{} },
    };
    const answers = try askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null);
    try std.testing.expect(answers == null);
    try std.testing.expectEqual(@as(usize, 0), stdin.next);
}

test "an MCP question on a stdin that hung up ends before its first prompt, and reads no line" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var stdin: ScriptedStdin = .{ .lines = &.{"design"} };
    const HungUp = struct {
        fn yes(_: ?*anyopaque) bool {
            return true;
        }
    };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.deps.stdin_hung_up = HungUp.yes;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
    };
    try std.testing.expectError(error.TerminalHungUp, askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null));
    try std.testing.expectEqual(@as(usize, 0), stdin.next);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try std.testing.expect(ctx.mcp_terminal_hung_up.load(.acquire));
}

test "an MCP question batch whose stdin hangs up after the first answer writes no second prompt, and frees the first answer" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var stdin: ScriptedStdin = .{ .lines = &.{ "design", "eu" } };
    const HungUpAfterFirstLine = struct {
        fn check(raw_ctx: ?*anyopaque) bool {
            const script: *ScriptedStdin = @ptrCast(@alignCast(raw_ctx.?));
            return script.next >= 1;
        }
    };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.deps.stdin_hung_up = HungUpAfterFirstLine.check;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
    };
    try std.testing.expectError(error.TerminalHungUp, askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null));
    try std.testing.expectEqual(@as(usize, 1), stdin.next);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Team?") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Region?") == null);
    try std.testing.expect(ctx.mcp_terminal_hung_up.load(.acquire));
}

test "an MCP question on a stdin that hung up leaves the presentation untouched" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-mcp-hung-up.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var presenter = try ask_presentation.Runtime.initConfiguredForTest(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        .{
            .rows = 20,
            .cols = 60,
            .content_bottom = 20,
            .divider_top_row = 20,
            .input_row = 20,
        },
        .{ .row = 1, .col = 1 },
        true,
    );
    defer presenter.deinit();
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    const HungUp = struct {
        fn yes(_: ?*anyopaque) bool {
            return true;
        }
    };
    ctx.deps.stdin_hung_up = HungUp.yes;
    ctx.presenter = &presenter;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
    };
    const before = (try output.stat(io_mod.getIo())).size;
    try std.testing.expectError(error.TerminalHungUp, askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null));
    try std.testing.expectEqual(before, (try output.stat(io_mod.getIo())).size);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try std.testing.expect(ctx.mcp_terminal_hung_up.load(.acquire));
}

test "an MCP question batch that drops typed answers traces how many and why, never what" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ root, "trace.log" });
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stdout_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
    };

    // The input ends after one of the two answers.
    var ended: ScriptedStdin = .{ .lines = &.{"design"} };
    ctx.deps.stdin_ctx = &ended;
    try std.testing.expect((try askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null)) == null);

    // The terminal hangs up after one of the two answers.
    const HungUpAfterFirstLine = struct {
        fn check(raw_ctx: ?*anyopaque) bool {
            const script: *ScriptedStdin = @ptrCast(@alignCast(raw_ctx.?));
            return script.next >= 1;
        }
    };
    var hung_up: ScriptedStdin = .{ .lines = &.{ "design", "eu" } };
    ctx.deps.stdin_ctx = &hung_up;
    ctx.deps.stdin_hung_up = HungUpAfterFirstLine.check;
    try std.testing.expectError(error.TerminalHungUp, askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null));

    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", arena, .limited(1 << 16));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "[cli_ask] dropped mcp question answers"));
    try std.testing.expect(std.mem.find(u8, trace, "[cli_ask] dropped mcp question answers count=1 reason=input_ended\n") != null);
    try std.testing.expect(std.mem.find(u8, trace, "[cli_ask] dropped mcp question answers count=1 reason=terminal_hung_up\n") != null);
    try std.testing.expect(std.mem.find(u8, trace, "design") == null);
}

test "an MCP question answered in full returns every answer to its caller" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stdout_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var stdin: ScriptedStdin = .{ .lines = &.{ "design", "eu", "fx" } };
    ctx.deps.stdin_ctx = &stdin;
    ctx.deps.read_stdin_line = ScriptedStdin.read;
    ctx.presenter = null;
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Team?", .options = &.{} },
        .{ .question = "Region?", .options = &.{} },
        .{ .question = "Name?", .options = &.{} },
    };
    const answers = (try askTerminalMcpQuestionAnswers(&ctx, alloc, &entries, std.math.maxInt(i64), null)) orelse return error.TestExpectedAnswers;
    defer {
        for (answers) |answer| alloc.free(answer);
        alloc.free(answers);
    }
    try std.testing.expectEqual(@as(usize, 3), answers.len);
    try std.testing.expectEqualStrings("design", answers[0]);
    try std.testing.expectEqualStrings("eu", answers[1]);
    try std.testing.expectEqualStrings("fx", answers[2]);
    try std.testing.expectEqual(@as(usize, 3), stdin.next);
}

const RecordingTree = struct {
    closed: bool = false,

    fn closeTree(self: *RecordingTree) void {
        self.closed = true;
    }
};

test "a hang-up closes the subagent tree and traces whether a queued prompt was dropped" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ root, "trace.log" });
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stdout_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.presenter = null;

    // With no hang-up, the tree keeps running and nothing is traced.
    var running: RecordingTree = .{};
    try stopTreeOnTerminalHangUp(&ctx, &running, .dropped);
    try std.testing.expect(!running.closed);

    ctx.mcp_terminal_hung_up.store(true, .release);
    var waiting: RecordingTree = .{};
    try std.testing.expectError(error.TerminalHungUp, stopTreeOnTerminalHangUp(&ctx, &waiting, .none));
    try std.testing.expect(waiting.closed);
    var taken: RecordingTree = .{};
    try std.testing.expectError(error.TerminalHungUp, stopTreeOnTerminalHangUp(&ctx, &taken, .dropped));
    try std.testing.expect(taken.closed);

    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", arena, .limited(1 << 16));
    const line = "[cli_ask] terminal hung up: closed the subagent tree, queued_prompt_dropped=";
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, line));
    const none_at = std.mem.find(u8, trace, line ++ "false reason=terminal_hung_up\n") orelse return error.TestExpectedTraceLine;
    const dropped_at = std.mem.find(u8, trace, line ++ "true reason=terminal_hung_up\n") orelse return error.TestExpectedTraceLine;
    // The `.none` stop ran first, so its line comes first.
    try std.testing.expect(none_at < dropped_at);
}

test "cli ask output classifier maps closed TestPty EIO to TerminalHungUp and preserves open-file write errors" {
    const test_pty = @import("../shared/test_pty.zig");
    try std.testing.expectEqual(@as(anyerror, error.OutputReaderGone), classifyRealOutputError(-1, error.BrokenPipe, error.OutputWriteFailed));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "out.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expectEqual(@as(anyerror, error.OutputWriteFailed), classifyRealOutputError(file.handle, error.InputOutput, error.OutputWriteFailed));

    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |f| f.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectEqual(@as(anyerror, error.TerminalHungUp), classifyRealOutputError(slave.handle, error.InputOutput, error.OutputWriteFailed));
}

test "renderFinalJsonResult sets partial true only when failed with output and empty final_output" {
    const alloc = std.testing.allocator;

    const partial_fail = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, "partial reply"),
        .has_model_output = true,
        .final_output = &.{},
        .error_code = "ModelError",
    };
    defer partial_fail.deinit(alloc);
    const partial_json = try renderResultObject(alloc, partial_fail, false);
    defer alloc.free(partial_json);
    var parsed_partial = try std.json.parseFromSlice(std.json.Value, alloc, partial_json, .{});
    defer parsed_partial.deinit();
    const partial_field = parsed_partial.value.object.get("partial") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(true, partial_field.bool);

    const partial_stream = try renderResultObject(alloc, partial_fail, true);
    defer alloc.free(partial_stream);
    try std.testing.expect(std.mem.startsWith(u8, partial_stream, "{\"type\":\"result\","));
    try std.testing.expectEqualStrings(partial_json[1..], partial_stream["{\"type\":\"result\",".len..]);

    // Failed without output: partial must be omitted.
    const empty_fail = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .final_output = &.{},
        .error_code = "ModelError",
    };
    defer empty_fail.deinit(alloc);
    const empty_json = try renderResultObject(alloc, empty_fail, false);
    defer alloc.free(empty_json);
    try std.testing.expect(std.mem.find(u8, empty_json, "\"partial\"") == null);

    // Success with non-empty final_output: partial omitted.
    const ok_res = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "full reply"),
        .final_output = try alloc.dupe(u8, "full reply"),
    };
    defer ok_res.deinit(alloc);
    const ok_json = try renderResultObject(alloc, ok_res, false);
    defer alloc.free(ok_json);
    try std.testing.expect(std.mem.find(u8, ok_json, "\"partial\"") == null);
}

test "isPartial ignores whitespace-only model text, HTTP errors, and discarded previews" {
    const alloc = std.testing.allocator;
    const renderModeJson = struct {
        fn run(a: Allocator, setup: *const fn (*AskContext) anyerror!void) ![]u8 {
            var stdout_capture: TestCapture = .{};
            defer stdout_capture.deinit(a);
            var stderr_capture: TestCapture = .{};
            defer stderr_capture.deinit(a);
            var ctx = AskContext.init(
                a,
                testConfig(),
                testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
                "/tmp/workspace",
            );
            defer ctx.deinit();
            ctx.output_mode = .json;
            try setup(&ctx);
            const result = try takePromptRunResult(&ctx, a);
            defer result.deinit(a);
            return try renderResultObject(a, result, false);
        }
    }.run;

    // 1. Whitespace-only model text on a failed run must not emit "partial".
    const ws_json = try renderModeJson(alloc, &struct {
        fn f(ctx: *AskContext) !void {
            const deps = agentRuntimeDeps(ctx);
            try deps.push_text(deps.ctx, .assistant_started);
            try deps.push_text(deps.ctx, .{ .assistant_source = "  \n\t " });
            ctx.failed = true;
        }
    }.f);
    defer alloc.free(ws_json);
    try std.testing.expect(std.mem.find(u8, ws_json, "\"partial\"") == null);

    // 2. HTTP error with no model text must not emit "partial".
    const http_json = try renderModeJson(alloc, &struct {
        fn f(ctx: *AskContext) !void {
            try pushHttpError(@ptrCast(ctx), .bad_request, "bad request fixture", null);
        }
    }.f);
    defer alloc.free(http_json);
    try std.testing.expect(std.mem.find(u8, http_json, "\"partial\"") == null);

    // 3. Discarded preview followed by failure with no new model text must not emit "partial".
    const discarded_json = try renderModeJson(alloc, &struct {
        fn f(ctx: *AskContext) !void {
            const deps = agentRuntimeDeps(ctx);
            try deps.push_text(deps.ctx, .assistant_started);
            try deps.push_text(deps.ctx, .{ .assistant_source = "DISCARDED partial" });
            try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart\n" });
            try deps.push_text(deps.ctx, .assistant_started);
            ctx.failed = true;
        }
    }.f);
    defer alloc.free(discarded_json);
    try std.testing.expect(std.mem.find(u8, discarded_json, "\"partial\"") == null);

    // 4. Unreplaced restarted preview on failure stays in output (as on main)
    // and therefore counts as partial.
    const kept_preview_json = try renderModeJson(alloc, &struct {
        fn f(ctx: *AskContext) !void {
            const deps = agentRuntimeDeps(ctx);
            try deps.push_text(deps.ctx, .assistant_started);
            try deps.push_text(deps.ctx, .{ .assistant_source = "OBSOLETE_PREVIEW " });
            try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart\n" });
            try deps.finalize_turn(deps.ctx, .{ .turn_id = 1, .outcome = .failed, .disposition = null });
        }
    }.f);
    defer alloc.free(kept_preview_json);
    try std.testing.expect(std.mem.find(u8, kept_preview_json, "OBSOLETE_PREVIEW ") != null);
    try std.testing.expect(std.mem.find(u8, kept_preview_json, "\"partial\":true") != null);
}

test "parse options applies last flag wins for --stream-events, --json, and --quiet" {
    var problem: AskUsageProblem = .none;
    const alloc = std.testing.allocator;
    var ok = try parseAskOptions(alloc, &.{ "--stream-events", "hello" }, std.Io.File.stdin(), false, &problem);
    defer ok.deinit(alloc);
    try std.testing.expect(ok.stream_events);
    try std.testing.expect(!ok.json_output);

    var json_wins = try parseAskOptions(alloc, &.{ "--stream-events", "--json", "hello" }, std.Io.File.stdin(), false, &problem);
    defer json_wins.deinit(alloc);
    try std.testing.expect(json_wins.json_output);
    try std.testing.expect(!json_wins.stream_events);

    var stream_wins = try parseAskOptions(alloc, &.{ "--json", "--stream-events", "hello" }, std.Io.File.stdin(), false, &problem);
    defer stream_wins.deinit(alloc);
    try std.testing.expect(stream_wins.stream_events);
    try std.testing.expect(!stream_wins.json_output);

    var stream_quiet = try parseAskOptions(alloc, &.{ "--stream-events", "--quiet", "hello" }, std.Io.File.stdin(), false, &problem);
    defer stream_quiet.deinit(alloc);
    try std.testing.expect(stream_quiet.stream_events);
    try std.testing.expect(stream_quiet.quiet);

    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    try std.testing.expectEqual(
        @as(u8, 0),
        try runWithDeps(alloc, &.{ "--stream-events", "--quiet", "hello" }, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup)),
    );
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"turn_start\"") != null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"result\"") != null);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    try std.testing.expectEqual(
        @as(u8, 0),
        try runWithDeps(alloc, &.{ "--stream-events", "--json", "hello" }, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup)),
    );
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"turn_start\"") == null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"result\"") == null);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    try std.testing.expectEqual(
        @as(u8, 0),
        try runWithDeps(alloc, &.{ "--json", "--stream-events", "hello" }, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup)),
    );
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"turn_start\"") != null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"result\"") != null);
}

test "stream event JSON lines encode turn_start, tool_start, tool_end, and result on single lines" {
    const alloc = std.testing.allocator;

    const turn_start = try renderTurnStartEventJson(alloc, "sess-1", "openai/gpt-5", "gateway");
    defer alloc.free(turn_start);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, turn_start, "\n"));
    try std.testing.expectEqualStrings(
        "{\"type\":\"turn_start\",\"session_id\":\"sess-1\",\"model\":\"openai/gpt-5\",\"provider\":\"gateway\"}\n",
        turn_start,
    );

    const tool_start = try renderToolStartEventJson(alloc, .{
        .call_id = "call_1",
        .name = "shell",
        .target = "echo a\\x0ab\\x1b[31m",
        .arguments_json = "{\"command\":\"echo a\"}",
        .started_ms = 1_700_000_000_123,
    });
    defer alloc.free(tool_start);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tool_start, "\n"));
    var parsed_start = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, tool_start, "\n"), .{});
    defer parsed_start.deinit();
    try std.testing.expectEqualStrings("tool_start", parsed_start.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_1", parsed_start.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("shell", parsed_start.value.object.get("name").?.string);
    try std.testing.expectEqualStrings("echo a", parsed_start.value.object.get("arguments").?.object.get("command").?.string);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", parsed_start.value.object.get("started_at").?.string);

    const call_times: ask_tool_call_json.CallTimes = .{ .started_ms = 1_700_000_000_123, .ended_ms = 1_700_000_000_500 };
    const tool_end_ok = try renderToolEndEventJson(alloc, .{ .call_id = "call_1", .name = "shell", .status = "completed", .err_text = null, .times = call_times });
    defer alloc.free(tool_end_ok);
    try std.testing.expectEqualStrings(
        "{\"type\":\"tool_end\",\"call_id\":\"call_1\",\"name\":\"shell\",\"status\":\"completed\",\"ended_at\":\"2023-11-14T22:13:20.500Z\",\"duration_ms\":377}\n",
        tool_end_ok,
    );

    const tool_end_err = try renderToolEndEventJson(alloc, .{ .call_id = "call_2", .name = "shell", .status = "failed", .err_text = "line1\nline2\r\t\x1b[31m\"\\", .times = call_times });
    defer alloc.free(tool_end_err);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tool_end_err, "\n"));
    var parsed_err = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trimEnd(u8, tool_end_err, "\n"), .{});
    defer parsed_err.deinit();
    try std.testing.expectEqualStrings("failed", parsed_err.value.object.get("status").?.string);
    try std.testing.expectEqualStrings("line1\nline2\r\t\x1b[31m\"\\", parsed_err.value.object.get("error").?.string);

    const sample_result = PromptRunResult{
        .exit_code = 0,
        .assistant_output = try alloc.dupe(u8, "done"),
        .final_output = try alloc.dupe(u8, "done"),
        .model = try alloc.dupe(u8, "openai/gpt-5"),
        .session_id = try alloc.dupe(u8, "sess-1"),
        .step_count = 1,
    };
    defer sample_result.deinit(alloc);
    const json_out = try renderResultObject(alloc, sample_result, false);
    defer alloc.free(json_out);
    const stream_result = try renderResultObject(alloc, sample_result, true);
    defer alloc.free(stream_result);
    try std.testing.expect(std.mem.startsWith(u8, stream_result, "{\"type\":\"result\","));
    try std.testing.expectEqualStrings(json_out[1..], stream_result["{\"type\":\"result\",".len..]);
}

test "pushToolLifecycle emits tool_start and tool_end in stream_events mode without leaking text deltas" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);

    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .stream_events;

    try writeRawAssistantBytes(&ctx, "hidden delta\n");
    try std.testing.expectEqual(@as(usize, 0), stdout_capture.bytes.items.len);
    try std.testing.expectEqualStrings("hidden delta\n", ctx.assistant_output.items);

    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "c1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .open,
        .arguments_json = "{\"path\":\"hello.txt\\n\\u001b[31m\"}",
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "c1" },
        .outcome = .{ .kind = .completed, .summary = "Read hello.txt" },
    } });

    var iter = std.mem.splitScalar(u8, std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n"), '\n');
    const first = iter.next().?;
    const second = iter.next().?;
    try std.testing.expect(iter.next() == null);

    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, first, .{});
    defer p1.deinit();
    try std.testing.expectEqualStrings("tool_start", p1.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("c1", p1.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("read_file", p1.value.object.get("name").?.string);
    try std.testing.expect(std.mem.find(u8, p1.value.object.get("target").?.string, "hello.txt") != null);
    try std.testing.expect(std.mem.findScalar(u8, p1.value.object.get("target").?.string, '\x1b') == null);

    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, second, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("tool_end", p2.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("c1", p2.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("read_file", p2.value.object.get("name").?.string);
    try std.testing.expectEqualStrings("completed", p2.value.object.get("status").?.string);
    try std.testing.expect(p2.value.object.get("error") == null);
}

const TestClock = struct {
    var now_ms: i64 = 0;

    fn read() i64 {
        return now_ms;
    }
};

fn expectToolCallTimes(call: std.json.ObjectMap, started_at: []const u8, ended_at: []const u8, duration_ms: i64) !void {
    try std.testing.expectEqualStrings(started_at, call.get("started_at").?.string);
    try std.testing.expectEqualStrings(ended_at, call.get("ended_at").?.string);
    try std.testing.expectEqual(duration_ms, call.get("duration_ms").?.integer);
}

test "fx ask shows the same start and end times for a tool call in its stream events and its record" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .stream_events;
    ctx.read_clock_ms = TestClock.read;

    // A call that runs is recorded before it ends.
    TestClock.now_ms = 1_700_000_000_000;
    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "ran" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    TestClock.now_ms += 250;
    try appendToolCallRecord(&ctx, .{ .id = "ran", .name = "shell", .arguments_json = "{\"command\":\"make\"}" }, "success", .{ .model_output = "ok" }, null, null);
    TestClock.now_ms += 50;
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "ran" },
        .outcome = .{ .kind = .completed, .summary = "Ran make" },
    } });

    // A denied call ends before fx records it.
    TestClock.now_ms = 1_700_000_001_000;
    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "denied" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"a.txt\"}",
    } });
    TestClock.now_ms += 10;
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "denied" },
        .outcome = .{ .kind = .denied, .summary = "Denied a.txt" },
    } });
    TestClock.now_ms += 90;
    observeToolResult(&ctx, 0, .{ .tool_result = .{
        .call = .{ .id = "denied", .name = "read_file", .arguments_json = "{}" },
        .output = "denied",
        .status = .failure,
        .hook_replaced = false,
    } });
    try appendToolCallRecord(&ctx, .{ .id = "denied", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" }, "error", .{ .status = .failure, .model_output = "denied" }, .rejected, "rejected");

    try pushToolLifecycle(&ctx, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });
    try std.testing.expectEqual(@as(usize, 0), ctx.tool_call_clocks.items.len);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n"), '\n');
    var events: [4]std.json.Parsed(std.json.Value) = undefined;
    for (&events) |*event| event.* = try std.json.parseFromSlice(std.json.Value, alloc, lines.next().?, .{});
    defer for (events) |event| event.deinit();
    try std.testing.expect(lines.next() == null);

    const ran_start = events[0].value.object;
    try std.testing.expectEqualStrings("tool_start", ran_start.get("type").?.string);
    try std.testing.expectEqualStrings("make", ran_start.get("arguments").?.object.get("command").?.string);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", ran_start.get("started_at").?.string);
    const ran_end = events[1].value.object;
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.250Z", ran_end.get("ended_at").?.string);
    try std.testing.expectEqual(@as(i64, 250), ran_end.get("duration_ms").?.integer);
    try std.testing.expectEqualStrings("2023-11-14T22:13:21.000Z", events[2].value.object.get("started_at").?.string);
    const denied_end = events[3].value.object;
    try std.testing.expectEqualStrings("2023-11-14T22:13:21.010Z", denied_end.get("ended_at").?.string);
    try std.testing.expectEqual(@as(i64, 10), denied_end.get("duration_ms").?.integer);

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderResultObject(alloc, result, false);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const calls = parsed.value.object.get("tool_calls").?.array.items;
    try std.testing.expectEqualStrings("ran", calls[0].object.get("call_id").?.string);
    try expectToolCallTimes(calls[0].object, "2023-11-14T22:13:20.000Z", "2023-11-14T22:13:20.250Z", 250);
    try std.testing.expectEqualStrings("denied", calls[1].object.get("call_id").?.string);
    try expectToolCallTimes(calls[1].object, "2023-11-14T22:13:21.000Z", "2023-11-14T22:13:21.010Z", 10);
    try std.testing.expectEqualStrings("denied", calls[1].object.get("result").?.object.get("text").?.string);
}

test "fx ask tool call clocks keep the first start and end, start over for a reused id, and start an unseen call at its end" {
    const alloc = std.testing.allocator;
    var ctx = AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    ctx.read_clock_ms = TestClock.read;

    TestClock.now_ms = 1_000;
    try std.testing.expectEqual(@as(i64, 1_000), try noteToolCallStarted(&ctx, "same"));
    TestClock.now_ms = 1_500;
    try std.testing.expectEqual(@as(i64, 1_000), try noteToolCallStarted(&ctx, "same"));
    TestClock.now_ms = 2_000;
    try std.testing.expectEqual(ask_tool_call_json.CallTimes{ .started_ms = 1_000, .ended_ms = 2_000 }, try toolCallEnded(&ctx, "same"));
    TestClock.now_ms = 2_100;
    try std.testing.expectEqual(ask_tool_call_json.CallTimes{ .started_ms = 1_000, .ended_ms = 2_000 }, try toolCallEnded(&ctx, "same"));

    TestClock.now_ms = 3_000;
    try std.testing.expectEqual(@as(i64, 3_000), try noteToolCallStarted(&ctx, "same"));
    TestClock.now_ms = 3_400;
    try std.testing.expectEqual(ask_tool_call_json.CallTimes{ .started_ms = 3_000, .ended_ms = 3_400 }, try toolCallEnded(&ctx, "same"));

    TestClock.now_ms = 5_000;
    try std.testing.expectEqual(ask_tool_call_json.CallTimes{ .started_ms = 5_000, .ended_ms = 5_000 }, try toolCallEnded(&ctx, "unseen"));
}

fn testFailStartupAccessDenied(
    _: Allocator,
    _: oauth_transport.Provider,
    _: host.SecretStore,
    _: []const u8,
    _: usize,
    _: ?model_provider.ProviderId,
    _: ?[]const u8,
    _: []const config_runtime.SettingOverride,
) !startup_state.StartupState {
    return error.AccessDenied;
}

fn testFailStartupTerminalHungUp(
    _: Allocator,
    _: oauth_transport.Provider,
    _: host.SecretStore,
    _: []const u8,
    _: usize,
    _: ?model_provider.ProviderId,
    _: ?[]const u8,
    _: []const config_runtime.SettingOverride,
) !startup_state.StartupState {
    return error.TerminalHungUp;
}

fn testFailStartupInvalidProfile(
    _: Allocator,
    _: oauth_transport.Provider,
    _: host.SecretStore,
    _: []const u8,
    _: usize,
    _: ?model_provider.ProviderId,
    _: ?[]const u8,
    _: []const config_runtime.SettingOverride,
) !startup_state.StartupState {
    return error.InvalidProfileConfiguration;
}

fn testProcessQueuedPromptOutputReaderGone(
    _: *agent_runtime.Agent,
    _: *const agent_runtime.AgentRuntimeDeps,
    _: ?agent_runtime.SemanticPresentationSink,
    _: agent_runtime.LifecycleContext,
    _: agent_runtime.Config,
    _: worker_runtime.QueuedPrompt,
) !void {
    return error.OutputReaderGone;
}

test "stream-events error exits emit result line on stdout with stderr diagnostics, while interrupts drop result" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);

    const usage_cases = [_]struct {
        args: []const [:0]const u8,
        expected_error: []const u8,
    }{
        .{ .args = &.{"--stream-events"}, .expected_error = "MissingPrompt" },
        .{ .args = &.{ "--stream-events", "--unknown-flag", "hi" }, .expected_error = "InvalidAskArgs" },
        .{ .args = &.{ "--stream-events", "--no-save", "--resume", "last", "hi" }, .expected_error = "InvalidAskArgs" },
    };

    for (usage_cases) |case| {
        stdout_capture.bytes.clearRetainingCapacity();
        stderr_capture.bytes.clearRetainingCapacity();
        const usage_deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
        const code = if (std.mem.eql(u8, case.expected_error, "MissingPrompt"))
            try handleParseAskError(alloc, case.args, testConfig(), usage_deps, .none, error.MissingPrompt)
        else
            try runWithDeps(
                alloc,
                case.args,
                testConfig(),
                usage_deps,
            );
        try std.testing.expectEqual(output_contracts.usage_exit_code, code);
        try std.testing.expect(stderr_capture.bytes.items.len > 0);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stdout_capture.bytes.items, "\n"));
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n"),
            .{},
        );
        defer parsed.deinit();
        try std.testing.expectEqualStrings("result", parsed.value.object.get("type").?.string);
        try std.testing.expectEqual(@as(i64, output_contracts.usage_exit_code), parsed.value.object.get("exit_code").?.integer);
        try std.testing.expectEqualStrings(case.expected_error, parsed.value.object.get("error").?.string);
    }

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    var startup_fail_deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    startup_fail_deps.load_startup_state = testFailStartupAccessDenied;
    const startup_code = try runWithDeps(alloc, &.{ "--stream-events", "hello" }, testConfig(), startup_fail_deps);
    try std.testing.expectEqual(@as(u8, 1), startup_code);
    try std.testing.expect(stderr_capture.bytes.items.len > 0);
    var parsed_startup = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n"),
        .{},
    );
    defer parsed_startup.deinit();
    try std.testing.expectEqualStrings("result", parsed_startup.value.object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed_startup.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("AccessDenied", parsed_startup.value.object.get("error").?.string);

    // TerminalHungUp and OutputReaderGone propagate like --json without writing a result line.
    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    const hung_deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testFailStartupTerminalHungUp);
    try std.testing.expectError(error.TerminalHungUp, runWithDeps(alloc, &.{ "--stream-events", "hello" }, testConfig(), hung_deps));
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    const reader_gone_deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptOutputReaderGone);
    try std.testing.expectError(error.OutputReaderGone, runWithDeps(alloc, &.{ "--stream-events", "hello" }, testConfig(), reader_gone_deps));
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"result\"") == null);

    // Non-notice errors write plain words on stderr (raw error name stays in trace and JSON).
    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    const profile_fail_deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testFailStartupInvalidProfile);
    const profile_code = try runWithDeps(alloc, &.{ "--stream-events", "hello" }, testConfig(), profile_fail_deps);
    try std.testing.expectEqual(@as(u8, 1), profile_code);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "invalid profile configuration") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "InvalidProfileConfiguration") == null);
    {
        var parsed_profile = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n"),
            .{},
        );
        defer parsed_profile.deinit();
        try std.testing.expectEqualStrings("InvalidProfileConfiguration", parsed_profile.value.object.get("error").?.string);
    }

    if (comptime supports_headless_interrupt) {
        const previous_action: std.posix.Sigaction = .{
            .handler = .{ .handler = testPreviousSigintHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var original_action: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original_action);
        defer std.posix.sigaction(std.posix.SIG.INT, &original_action, null);
        test_previous_sigint_count.store(0, .seq_cst);

        stdout_capture.bytes.clearRetainingCapacity();
        stderr_capture.bytes.clearRetainingCapacity();
        var int_deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptRaisesSigintAndSucceeds);
        int_deps.install_headless_interrupt = true;
        const int_code = try runWithDeps(alloc, &.{ "--stream-events", "hello" }, testConfig(), int_deps);
        try std.testing.expectEqual(@as(u8, 130), int_code);
        try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"turn_start\"") != null);
        try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"type\":\"result\"") == null);
    }
}

test "parseErrorModeFromArgs skips values of value-taking flags via cli_flags" {
    try std.testing.expectEqual(ParseErrorMode.text, parseErrorModeFromArgs(&.{ "--system", "--stream-events" }));
    try std.testing.expectEqual(ParseErrorMode.text, parseErrorModeFromArgs(&.{ "--model", "--json" }));
    try std.testing.expectEqual(ParseErrorMode.stream_events, parseErrorModeFromArgs(&.{ "--system", "be brief", "--stream-events" }));
    try std.testing.expectEqual(ParseErrorMode.json, parseErrorModeFromArgs(&.{ "--system", "--stream-events", "--json" }));
    try std.testing.expectEqual(ParseErrorMode.stream_events, parseErrorModeFromArgs(&.{ "--unknown-flag", "--stream-events" }));
    try std.testing.expectEqual(ParseErrorMode.stream_events, parseErrorModeFromArgs(&.{ "--stream-events", "--", "--json" }));
}

test "pushToolLifecycle emits tool_start before tool_end when a provisional call fails without authoritative_started" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .stream_events;

    try pushToolLifecycle(&ctx, .{ .provisional = .{ .id = .{ .turn_id = 1, .call_id = "call_bad" }, .tool_name = "read_file", .activity_kind = .open } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "call_bad" },
        .outcome = .{ .kind = .failed, .summary = "malformed tool arguments" },
    } });

    const out = std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n");
    var lines = std.mem.splitScalar(u8, out, '\n');
    const first = lines.next() orelse return error.TestExpectedEqual;
    const second = lines.next() orelse return error.TestExpectedEqual;
    try std.testing.expect(lines.next() == null);

    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, first, .{});
    defer p1.deinit();
    try std.testing.expectEqualStrings("tool_start", p1.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_bad", p1.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("read_file", p1.value.object.get("name").?.string);
    try std.testing.expectEqualStrings("", p1.value.object.get("target").?.string);

    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, second, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("tool_end", p2.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_bad", p2.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("failed", p2.value.object.get("status").?.string);
}

fn testProcessQueuedPromptPermissionDenied(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    _: ?agent_runtime.SemanticPresentationSink,
    _: agent_runtime.LifecycleContext,
    _: agent_runtime.Config,
    _: worker_runtime.QueuedPrompt,
) !void {
    agent.startTurn();
    agent.observeUsage(.{ .input_tokens = 11, .output_tokens = 2 });
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    try ctx.tool_call_records.append(ctx.alloc, .{
        .name = try ctx.alloc.dupe(u8, "write_file"),
        .status = try ctx.alloc.dupe(u8, "error"),
    });
    try pushToolLifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "call_perm_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = "{\"path\":\"out.txt\",\"content\":\"hi\"}",
    } });
    return error.NonInteractivePermissionRequired;
}

test "NonInteractivePermissionRequired closes started stream tools and fills model, session_id, and steps" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptPermissionDenied);
    const exit_code = try runWithDeps(alloc, &.{ "--stream-events", "--no-save", "hello" }, testConfig(), deps);
    try std.testing.expectEqual(@as(u8, 1), exit_code);

    const out = std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n");
    var lines = std.mem.splitScalar(u8, out, '\n');
    const l1 = lines.next() orelse return error.TestExpectedEqual;
    const l2 = lines.next() orelse return error.TestExpectedEqual;
    const l3 = lines.next() orelse return error.TestExpectedEqual;
    const l4 = lines.next() orelse return error.TestExpectedEqual;
    try std.testing.expect(lines.next() == null);

    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, l1, .{});
    defer p1.deinit();
    try std.testing.expectEqualStrings("turn_start", p1.value.object.get("type").?.string);
    const turn_model = p1.value.object.get("model").?.string;
    try std.testing.expect(turn_model.len > 0);

    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, l2, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("tool_start", p2.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_perm_1", p2.value.object.get("call_id").?.string);

    var p3 = try std.json.parseFromSlice(std.json.Value, alloc, l3, .{});
    defer p3.deinit();
    try std.testing.expectEqualStrings("tool_end", p3.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_perm_1", p3.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("denied", p3.value.object.get("status").?.string);

    var p4 = try std.json.parseFromSlice(std.json.Value, alloc, l4, .{});
    defer p4.deinit();
    try std.testing.expectEqualStrings("result", p4.value.object.get("type").?.string);
    try std.testing.expectEqualStrings(turn_model, p4.value.object.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 1), p4.value.object.get("steps").?.integer);
    try std.testing.expectEqualStrings("NonInteractivePermissionRequired", p4.value.object.get("error").?.string);
}

fn testProcessQueuedPromptPermissionDeniedWhenInterrupted(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    _: ?agent_runtime.SemanticPresentationSink,
    _: agent_runtime.LifecycleContext,
    _: agent_runtime.Config,
    _: worker_runtime.QueuedPrompt,
) !void {
    agent.startTurn();
    agent.observeUsage(.{ .input_tokens = 11, .output_tokens = 2 });
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    try ctx.tool_call_records.append(ctx.alloc, .{
        .name = try ctx.alloc.dupe(u8, "write_file"),
        .status = try ctx.alloc.dupe(u8, "error"),
    });
    try pushToolLifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "call_perm_int_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
        .arguments_json = "{\"path\":\"out.txt\",\"content\":\"hi\"}",
    } });
    ctx.use_process_interrupt_flag = true;
    headless_interrupt.cancel_requested.store(true, .seq_cst);
    return error.NonInteractivePermissionRequired;
}

test "NonInteractivePermissionRequired skips flushUnclosedStreamToolEnds when interrupt requested" {
    const alloc = std.testing.allocator;
    headless_interrupt.cancel_requested.store(false, .seq_cst);
    defer headless_interrupt.cancel_requested.store(false, .seq_cst);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const deps = testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptPermissionDeniedWhenInterrupted);
    const exit_code = try runWithDeps(alloc, &.{ "--stream-events", "--no-save", "hello" }, testConfig(), deps);
    try std.testing.expectEqual(interruptStreamResultExitCode(true), exit_code);

    const out = std.mem.trimEnd(u8, stdout_capture.bytes.items, "\n");
    var lines = std.mem.splitScalar(u8, out, '\n');
    const l1 = lines.next() orelse return error.TestExpectedEqual;
    const l2 = lines.next() orelse return error.TestExpectedEqual;
    try std.testing.expect(lines.next() == null);

    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, l1, .{});
    defer p1.deinit();
    try std.testing.expectEqualStrings("turn_start", p1.value.object.get("type").?.string);

    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, l2, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("tool_start", p2.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_perm_int_1", p2.value.object.get("call_id").?.string);
}

test "pushRouteRecoveryStatus suppresses content_filter and safety notices in stream_events like json" {
    const alloc = std.testing.allocator;
    for ([_]OutputMode{ .json, .stream_events }) |mode| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);

        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
        defer ctx.deinit();
        ctx.output_mode = mode;

        try pushRouteRecoveryStatus(&ctx, .{ .kind = .content_filter, .attempt = 1 });
        try pushRouteRecoveryStatus(&ctx, .{ .kind = .unsafe_assistant_output, .attempt = 1 });
        try pushRouteRecoveryStatus(&ctx, .{ .kind = .unsafe_tool_start, .attempt = 1 });
        try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
    }
}

fn testProcessQueuedPromptMidTurnWriteFail(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    _: ?agent_runtime.SemanticPresentationSink,
    _: agent_runtime.LifecycleContext,
    _: agent_runtime.Config,
    _: worker_runtime.QueuedPrompt,
) !void {
    agent.startTurn();
    try pushToolLifecycle(deps.ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "call_write_fail_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .open,
        .arguments_json = "{\"path\":\"q.txt\"}",
    } });
    return error.OutputWriteFailed;
}

test "runWithDeps stops on OutputWriteFailed without a second write try in flushUnclosedStreamToolEnds" {
    const alloc = std.testing.allocator;
    const WriteCountFail = struct {
        writes: usize = 0,

        fn write(ctx: ?*anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.writes += 1;
            if (self.writes >= 2) return error.OutputWriteFailed;
        }
    };

    var dummy_stdout: TestCapture = .{};
    defer dummy_stdout.deinit(alloc);
    var writer: WriteCountFail = .{};
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    var deps = testPromptRunDepsWithProcess(&dummy_stdout, &stderr_capture, testProcessQueuedPromptMidTurnWriteFail);
    deps.stdout_ctx = &writer;
    deps.write_stdout = WriteCountFail.write;

    try std.testing.expectError(
        error.OutputWriteFailed,
        runWithDeps(alloc, &.{ "--stream-events", "--no-save", "hello" }, testConfig(), deps),
    );
    try std.testing.expectEqual(@as(usize, 2), writer.writes);
}

test "formatStreamStartTarget resolves symlinked workspace paths and keeps outside or unresolvable paths full" {
    const alloc = std.testing.allocator;
    const registry = builtin_tools.advertisement_set.registry;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "real/sub");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "real/sub/a.txt", .{});
        file.close(io_mod.getIo());
    }
    {
        var outside = try tmp.dir.createFile(io_mod.getIo(), "outside/ext.txt", .{});
        outside.close(io_mod.getIo());
    }
    try tmp.dir.symLink(io_mod.getIo(), "real", "link", .{ .is_directory = true });

    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "real");
    defer alloc.free(workspace_root);
    const link_root = try std.Io.Dir.path.join(alloc, &.{ tmp_root, "link" });
    defer alloc.free(link_root);

    const existing_path = try std.Io.Dir.path.join(alloc, &.{ link_root, "sub", "a.txt" });
    defer alloc.free(existing_path);
    const existing_args = try std.json.Stringify.valueAlloc(alloc, .{ .path = existing_path }, .{});
    defer alloc.free(existing_args);
    const existing_target = try formatStreamStartTarget(alloc, registry, workspace_root, .{
        .id = "r1",
        .name = "read_file",
        .arguments_json = existing_args,
    }, null);
    defer alloc.free(existing_target);
    try std.testing.expectEqualStrings("sub/a.txt", existing_target);

    const new_path = try std.Io.Dir.path.join(alloc, &.{ link_root, "new.txt" });
    defer alloc.free(new_path);
    const new_args = try std.json.Stringify.valueAlloc(alloc, .{ .path = new_path, .content = "hi" }, .{});
    defer alloc.free(new_args);
    const new_target = try formatStreamStartTarget(alloc, registry, workspace_root, .{
        .id = "w1",
        .name = "write_file",
        .arguments_json = new_args,
    }, null);
    defer alloc.free(new_target);
    try std.testing.expectEqualStrings("new.txt", new_target);

    const outside_path = try std.Io.Dir.path.join(alloc, &.{ tmp_root, "outside", "ext.txt" });
    defer alloc.free(outside_path);
    const outside_args = try std.json.Stringify.valueAlloc(alloc, .{ .path = outside_path }, .{});
    defer alloc.free(outside_args);
    const expected_outside = try tool_presentation.formatShortSafeTarget(alloc, .{
        .tool_registry = registry,
        .call = .{
            .id = "r2",
            .name = "read_file",
            .arguments_json = outside_args,
        },
        .workspace_root = workspace_root,
    });
    defer alloc.free(expected_outside);
    const outside_target = try formatStreamStartTarget(alloc, registry, workspace_root, .{
        .id = "r2",
        .name = "read_file",
        .arguments_json = outside_args,
    }, null);
    defer alloc.free(outside_target);
    try std.testing.expectEqualStrings(expected_outside, outside_target);

    const short_outside_target = try formatStreamStartTarget(alloc, registry, workspace_root, .{
        .id = "r3",
        .name = "read_file",
        .arguments_json = "{\"path\":\"/etc/hosts\"}",
    }, null);
    defer alloc.free(short_outside_target);
    try std.testing.expectEqualStrings("/etc/hosts", short_outside_target);

    const unresolvable_path = "/nonexistent-fx-stream-test-dir/missing/new.txt";
    const unresolvable_args = try std.json.Stringify.valueAlloc(alloc, .{ .path = unresolvable_path }, .{});
    defer alloc.free(unresolvable_args);
    const unresolvable_target = try formatStreamStartTarget(alloc, registry, workspace_root, .{
        .id = "w2",
        .name = "write_file",
        .arguments_json = unresolvable_args,
    }, null);
    defer alloc.free(unresolvable_target);
    try std.testing.expectEqualStrings(unresolvable_path, unresolvable_target);
}

test "formatStreamStartTarget abbreviates nested new files under symlinked workspace" {
    const alloc = std.testing.allocator;
    const registry = builtin_tools.advertisement_set.registry;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "real/a");
    try tmp.dir.symLink(io_mod.getIo(), "real", "link", .{ .is_directory = true });

    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "real");
    defer alloc.free(workspace_root);
    const link_root = try std.Io.Dir.path.join(alloc, &.{ tmp_root, "link" });
    defer alloc.free(link_root);

    const nested_new = try std.Io.Dir.path.join(alloc, &.{ link_root, "a", "b", "c", "new.txt" });
    defer alloc.free(nested_new);
    const nested_args = try std.json.Stringify.valueAlloc(alloc, .{ .path = nested_new, .content = "hi" }, .{});
    defer alloc.free(nested_args);
    const target = try formatStreamStartTarget(alloc, registry, workspace_root, .{
        .id = "w_nested",
        .name = "write_file",
        .arguments_json = nested_args,
    }, null);
    defer alloc.free(target);
    try std.testing.expectEqualStrings("a/b/c/new.txt", target);
}

/// Stalls a Codex refresh's token request before its send and sets the turn's
/// cancel from inside the request, as a Ctrl-C does mid-turn.
const CancelBeforeGatedCodexSend = struct {
    cancel: *std.atomic.Value(bool),

    fn provider(self: *CancelBeforeGatedCodexSend) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, _: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *CancelBeforeGatedCodexSend = @ptrCast(@alignCast(raw.?));
        const gate = request.send_gate orelse return error.TestUnexpectedResult;
        self.cancel.store(true, .seq_cst);
        if (gate.cancelBeforeSend()) return error.Cancelled;
        return error.TestUnexpectedResult;
    }
};

test "a cancel during an ask mid-turn Codex login refresh ends the refresh as a cancel" {
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const profile_paths = @import("../shared/profile_paths.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".fx/" ++ profile_paths.chatgpt_auth_file_name,
        .data = "{\"version\":1,\"access_token\":\"expired-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":1,\"account_id\":\"acct_fixture\"}",
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
    var ctx: AskContext = undefined;
    // An MCP question takes the prompt lock.
    ctx.cli_prompt_mutex = .init;
    ctx.stderr_gate = .{};
    ctx.alloc = alloc;
    ctx.cfg = testConfig();
    ctx.worker = .{};
    ctx.use_process_interrupt_flag = false;
    var refresh: CancelBeforeGatedCodexSend = .{ .cancel = &ctx.worker.worker_cancel_requested };
    ctx.cfg.gateway_provider.oauth_transport = refresh.provider();

    try std.testing.expectError(error.Cancelled, refreshGatewayCredential(@ptrCast(&ctx), alloc, .chatgpt_subscription, .force, null, null));
}

fn testProcessQueuedPromptAnswers(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try testPushAssistantText(deps, "assistant text");
}

/// Tests only: the held Keychain `releaseHeldKeychainInSetup` lets go of,
/// and whether that setup step ran while the held read still ran.
var setup_keychain: ?*@import("../auth/oauth_session.zig").FakeOAuthKeychain = null;
var setup_ran_beside_read: bool = false;

/// Stands for the setup `fx ask` does before it needs the credential. It
/// lets the held read end, so a run that waits for the read before its setup
/// finds that read held out to its limit.
fn releaseHeldKeychainInSetup(_: *AskContext) !void {
    const keychain = setup_keychain.?;
    try keychain.awaitLoadStarted();
    setup_ran_beside_read = !keychain.timed_out.load(.acquire);
    keychain.release();
}

test "fx ask goes on with its setup while a slow Keychain read of the fx login runs, and its turn gets that login" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const oauth_session = @import("../auth/oauth_session.zig");
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc, .hold_loads = .init(true) };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, oauth_session.test_keychain_login_json);
    defer oauth_session.FakeOAuthKeychain.uninstall();
    setup_keychain = &keychain;
    defer setup_keychain = null;
    setup_ran_beside_read = false;
    // A run that fails before its setup leaves no read held.
    defer keychain.release();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, loadStartupStateDefault);
    deps.process_queued_prompt = testProcessQueuedPromptAnswers;
    deps.initialize_session_stores = releaseHeldKeychainInSetup;
    const exit_code = try runWithDeps(alloc, &.{"hi"}, testConfig(), deps);
    if (exit_code != 0) std.debug.print("fx ask stderr: {s}\n", .{stderr_capture.bytes.items});
    try std.testing.expectEqual(@as(u8, 0), exit_code);
    if (!setup_ran_beside_read) {
        std.debug.print("fx ask waited {d} ms for the held Keychain read before its setup\n", .{oauth_session.FakeOAuthKeychain.hold_limit_ms});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);
}

test "fx ask with no saved credential says so without a Keychain read" {
    const oauth_session = @import("../auth/oauth_session.zig");
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    keychain.install();
    defer oauth_session.FakeOAuthKeychain.uninstall();

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, loadStartupStateDefault);
    const exit_code = try runWithDeps(alloc, &.{"hi"}, testConfig(), deps);
    try std.testing.expect(exit_code != 0);
    try std.testing.expectEqual(@as(usize, 0), keychain.load_calls);
}

test "fx ask reads the fx login from the store once, and every later read still reaches it" {
    const oauth_session = @import("../auth/oauth_session.zig");
    const alloc = std.testing.allocator;
    var home: @import("../auth/stored_login_testing.zig").StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    const login = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"keychain-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_fixture\"}";
    var keychain: oauth_session.FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    keychain.install();
    try oauth_session.seedLoginForTest(alloc, &keychain, login);
    defer oauth_session.FakeOAuthKeychain.uninstall();

    // The run's own startup: the profile in HOME, the sign-in in the Keychain.
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, loadStartupStateDefault);
    deps.process_queued_prompt = testProcessQueuedPromptAnswers;
    const exit_code = try runWithDeps(alloc, &.{"hi"}, testConfig(), deps);
    if (exit_code != 0) std.debug.print("fx ask stderr: {s}\n", .{stderr_capture.bytes.items});
    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 1), keychain.load_calls);

    const cfg = testConfig();
    const transport = cfg.gateway_provider.oauth_transport;
    // A later preparation reads the store again.
    var later = (try auth_runtime.prepareCredential(alloc, transport, cfg.secret_store, .gateway, null)).?;
    later.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), keychain.load_calls);

    // So does the retry after the gateway rejected the token.
    try std.testing.expect(try auth_runtime.refreshCredentialForAccount(transport, alloc, .fx_login, .stored, null, "keychain-access") == null);
    try std.testing.expectEqual(@as(usize, 3), keychain.load_calls);

    // A login that fx writes is what the next read finds.
    var next = try oauth_session.parse(alloc, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"next-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_fixture\"}");
    defer next.deinit(alloc);
    try oauth_session.saveNewSession(alloc, next);
    const reads_before_login_read = keychain.load_calls;
    var after_login = (try auth_runtime.prepareCredential(alloc, transport, cfg.secret_store, .gateway, null)).?;
    defer after_login.deinit(alloc);
    try std.testing.expectEqualStrings("next-access", after_login.token);
    try std.testing.expectEqual(reads_before_login_read + 1, keychain.load_calls);

    // After a logout deletes it, the next read finds none.
    var logout = (try oauth_session.beginExistingMutation(alloc)).?;
    _ = try logout.delete(alloc);
    logout.deinit();
    const reads_before_logout_read = keychain.load_calls;
    try std.testing.expect(try auth_runtime.prepareCredential(alloc, transport, cfg.secret_store, .gateway, null) == null);
    // The login store's index answers that no login is left, so the read
    // asks the Keychain nothing.
    try std.testing.expectEqual(reads_before_logout_read, keychain.load_calls);
}

test "restart notice: piped raw stdout collapses 3+ trailing newlines and whitespace lines to one blank row" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        chunks: []const []const u8,
        notice: []const u8,
    }{
        .{ .name = "3 trailing newlines", .chunks = &.{"A040 line text\n\n\n"}, .notice = "↻ Restarted the answer\n\n" },
        .{ .name = "4 trailing newlines", .chunks = &.{"A040 line text\n\n\n\n"}, .notice = "↻ Restarted the answer\n\n" },
        .{ .name = "split 4 trailing newlines", .chunks = &.{ "A040 line text", "\n", "\n\n", "\n" }, .notice = "↻ Restarted the answer\n\n" },
        .{ .name = "whitespace line + nl", .chunks = &.{"A040 line text\n   \n"}, .notice = "↻ Restarted the answer\n\n" },
        .{ .name = "whitespace line no nl", .chunks = &.{"A040 line text\n   "}, .notice = "\n↻ Restarted the answer\n\n" },
        .{ .name = "0 trailing newlines", .chunks = &.{"A040 line text"}, .notice = "\n\n↻ Restarted the answer\n\n" },
        .{ .name = "1 trailing newline", .chunks = &.{"A040 line text\n"}, .notice = "\n↻ Restarted the answer\n\n" },
        .{ .name = "2 trailing newlines", .chunks = &.{"A040 line text\n\n"}, .notice = "↻ Restarted the answer\n\n" },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed raw piped N2 case: {s}\n", .{case.name});
        var stdout_capture = TestCapture{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);

        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
        defer ctx.deinit();
        ctx.output_mode = .raw;

        try pushText(&ctx, .assistant_started);
        for (case.chunks) |chunk| try pushText(&ctx, .{ .assistant_source = chunk });
        try pushText(&ctx, .{ .assistant_restarted = case.notice });
        try pushText(&ctx, .assistant_started);
        try pushText(&ctx, .{ .assistant_source = "Z001 line text\n" });
        try pushToolLifecycle(&ctx, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });

        try std.testing.expectEqualStrings(
            "A040 line text\n\n↻ Restarted the answer\n\nZ001 line text\n",
            stdout_capture.bytes.items,
        );
    }

    // Normal non-restarted reply keeps interior and trailing blank lines byte-identical.
    {
        var stdout_capture = TestCapture{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);

        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
        defer ctx.deinit();
        ctx.output_mode = .raw;

        try pushText(&ctx, .assistant_started);
        try pushText(&ctx, .{ .assistant_source = "A001\n\n\n\n" });
        try pushText(&ctx, .{ .assistant_source = "   indented\n" });
        try pushText(&ctx, .{ .assistant_source = "\n\n" });
        try pushToolLifecycle(&ctx, .{ .turn_finished = .{ .turn_id = 1, .outcome = .completed } });

        try std.testing.expectEqualStrings("A001\n\n\n\n   indented\n\n\n", stdout_capture.bytes.items);
    }
}

test "AskContext defaults recovery_retry_budget_ms and runAskChild forwards it" {
    const agent_stream = @import("../agent/stream_provider.zig");
    const Stub = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            return subagent_authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream.ModelRequest) anyerror!agent_stream.Result {
            const calls: *usize = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (!request.delivery.beginDelivery()) return error.Cancelled;
            calls.* += 1;
            return .{ .failed = .{ .kind = .unavailable, .http_status = .service_unavailable, .retry_after_seconds = 1 } };
        }
    };
    const alloc = std.testing.allocator;
    var calls: usize = 0;
    var cfg = testConfig();
    cfg.provider_set.gateway.agent_stream = .{ .context = &calls, .stream_fn = Stub.stream };
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var parent: subagent_child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var ctx = AskContext.init(alloc, cfg, testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), parent.home);
    defer ctx.deinit();
    try std.testing.expectEqual(@as(u64, 300_000), ctx.recovery_retry_budget_ms);
    ctx.recovery_retry_budget_ms = 100;
    ctx.credential_source = .host_managed;
    const subagent_host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Stub.resolve }, .{});
    defer subagent_host.deinit();
    ctx.subagent_host = subagent_host;
    defer ctx.subagent_host = null;
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "ask-budget-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try subagent_execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    var admission = try subagent_domain.captureAdmission(alloc, .{ .parent_id = parent.parent.id(), .source_id = parent.parent.id(), .model = "model", .effort = .auto, .permission_mode = .yolo, .provider = .gateway });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    const message: subagent_domain.QueuedMessage = .{ .id = @constCast("m"), .source_id = @constCast("parent"), .content = @constCast("hi"), .created_at_ms = 0 };
    try std.testing.expectError(error.ProviderFailed, runAskChild(&ctx, &turn, message, admission, &cancel));
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(turn.failure_diagnostic != null);
    try std.testing.expect(!ctx.retry_budget_exhausted);
    try std.testing.expect(!ctx.failed);
}

test "streaming repetition breaker: empty assistant_restarted clears json preview without stray stderr newline" {
    const alloc = std.testing.allocator;
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    try ctx.writeStderr("open");
    try pushText(&ctx, .assistant_started);
    try pushText(&ctx, .{ .assistant_source = "DISCARD_ME" });
    try pushText(&ctx, .{ .assistant_restarted = "" });
    try pushText(&ctx, .assistant_started);
    try std.testing.expectEqualStrings("", ctx.assistant_output.items);
    try std.testing.expect(!ctx.has_model_output);
    try std.testing.expectEqualStrings("open", stderr_capture.bytes.items);
}

test "ask-safe-labels: writeNoticeLine escapes control and bidi bytes" {
    const Checker = struct {
        fn isBidi(cp: u21) bool {
            return cp == 0x061c or
                (cp >= 0x200e and cp <= 0x200f) or
                (cp >= 0x202a and cp <= 0x202e) or
                (cp >= 0x2066 and cp <= 0x2069);
        }

        fn expectNoticeSafe(case_name: []const u8, body: []const u8) !void {
            if (!std.unicode.utf8ValidateSlice(body)) {
                std.debug.print("case={s}: invalid UTF-8 in notice\n", .{case_name});
                return error.UnsafeTerminalNotice;
            }
            var it = std.unicode.Utf8View.initUnchecked(body).iterator();
            while (it.nextCodepoint()) |cp| {
                const allowed_ws = cp == '\n' or cp == '\t';
                if ((!allowed_ws and cp < 0x20) or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or isBidi(cp)) {
                    std.debug.print("case={s}: unsafe codepoint U+{x:0>4}\n", .{ case_name, cp });
                    return error.UnsafeTerminalNotice;
                }
            }
        }
    };

    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = "esc", .text = "hello \x1b[31mred\x1b[0m" },
        .{ .name = "bel", .text = "hello \x07bell" },
        .{ .name = "cr", .text = "hello \roverwrite" },
        .{ .name = "c1", .text = "hello \xc2\x9b2Jclear" },
        .{ .name = "del", .text = "hello \x7fdel" },
        .{ .name = "nul", .text = "hello \x00nul" },
        .{ .name = "bidi", .text = "hello \u{202e}rtl" },
        .{ .name = "invalid_utf8", .text = "hello \xffend" },
        .{ .name = "multiline", .text = "hello\nsecond line" },
    };

    var failures: usize = 0;
    for (cases) |case| {
        var stdout_capture = TestCapture{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/Users/example/workspace");
        defer ctx.deinit();
        try writeNoticeLine(&ctx, case.text);
        const out = stderr_capture.bytes.items;
        try std.testing.expect(std.mem.startsWith(u8, out, "[notice] "));
        try std.testing.expect(std.mem.endsWith(u8, out, "\n"));
        const body = out["[notice] ".len .. out.len - 1];
        try std.testing.expect(std.mem.find(u8, body, "hello") != null);
        Checker.expectNoticeSafe(case.name, body) catch {
            failures += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "ask-safe-labels: promptRealPermissionApproval escapes control and bidi bytes" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const Responder = struct {
        master: std.posix.fd_t,
        fn notify(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = std.c.write(self.master, "n\n", 2);
        }
    };
    const Checker = struct {
        fn isBidi(cp: u21) bool {
            return cp == 0x061c or
                (cp >= 0x200e and cp <= 0x200f) or
                (cp >= 0x202a and cp <= 0x202e) or
                (cp >= 0x2066 and cp <= 0x2069);
        }

        fn expectSingleLineSafe(case_name: []const u8, text: []const u8) !void {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("case={s}: invalid UTF-8 in prompt label\n", .{case_name});
                return error.UnsafeTerminalPrompt;
            }
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or isBidi(cp)) {
                    std.debug.print("case={s}: unsafe codepoint U+{x:0>4}\n", .{ case_name, cp });
                    return error.UnsafeTerminalPrompt;
                }
            }
        }
    };

    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    const saved_stdin = std.c.dup(std.posix.STDIN_FILENO);
    if (saved_stdin < 0) return error.StdinUnavailable;
    defer {
        _ = std.c.dup2(saved_stdin, std.posix.STDIN_FILENO);
        _ = std.c.close(saved_stdin);
    }
    if (std.c.dup2(pty.slave, std.posix.STDIN_FILENO) < 0) return error.StdinUnavailable;

    var responder = Responder{ .master = pty.master };
    const prefix = "fx wants to run:\n  ";
    const suffix = "\n\nApprove? [y/N] ";
    const cases = [_]struct { name: []const u8, label: []const u8 }{
        .{ .name = "esc", .label = "tool \x1b[31mred\x1b[0m" },
        .{ .name = "bel", .label = "tool \x07bell" },
        .{ .name = "cr", .label = "tool \roverwrite" },
        .{ .name = "lf", .label = "tool \nApprove? [y/N]" },
        .{ .name = "c1", .label = "tool \xc2\x9b2J" },
        .{ .name = "del", .label = "tool \x7f" },
        .{ .name = "nul", .label = "tool \x00nul" },
        .{ .name = "bidi", .label = "tool \u{202e}rtl" },
        .{ .name = "invalid_utf8", .label = "tool \xffend" },
    };

    var failures: usize = 0;
    for (cases) |case| {
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);
        const result = try promptRealPermissionApproval(
            null,
            alloc,
            @ptrCast(&stderr_capture),
            TestCapture.write,
            .{ .label = case.label },
            null,
            @ptrCast(&responder),
            Responder.notify,
            null,
        );
        try std.testing.expectEqual(PermissionApprovalPromptResult.deny, result);
        const out = stderr_capture.bytes.items;
        try std.testing.expect(std.mem.startsWith(u8, out, prefix));
        try std.testing.expect(std.mem.endsWith(u8, out, suffix));
        const rendered = out[prefix.len .. out.len - suffix.len];
        Checker.expectSingleLineSafe(case.name, rendered) catch {
            failures += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "ask-safe-labels: promptRealPermissionApproval and writeNoticeLine seeded fuzz" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const Responder = struct {
        master: std.posix.fd_t,
        fn notify(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = std.c.write(self.master, "n\n", 2);
        }
    };
    const Checker = struct {
        fn isBidi(cp: u21) bool {
            return cp == 0x061c or
                (cp >= 0x200e and cp <= 0x200f) or
                (cp >= 0x202a and cp <= 0x202e) or
                (cp >= 0x2066 and cp <= 0x2069);
        }

        fn isSafe(text: []const u8, allow_nl_tab: bool) bool {
            if (!std.unicode.utf8ValidateSlice(text)) return false;
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| {
                const ws_ok = allow_nl_tab and (cp == '\n' or cp == '\t');
                if ((!ws_ok and cp < 0x20) or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f) or isBidi(cp)) return false;
            }
            return true;
        }
    };

    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    const saved_stdin = std.c.dup(std.posix.STDIN_FILENO);
    if (saved_stdin < 0) return error.StdinUnavailable;
    defer {
        _ = std.c.dup2(saved_stdin, std.posix.STDIN_FILENO);
        _ = std.c.close(saved_stdin);
    }
    if (std.c.dup2(pty.slave, std.posix.STDIN_FILENO) < 0) return error.StdinUnavailable;

    var responder = Responder{ .master = pty.master };
    const prefix = "fx wants to run:\n  ";
    const suffix = "\n\nApprove? [y/N] ";
    const fragments = [_][]const u8{
        "item",
        " ",
        "\x00",
        "\x07",
        "\r",
        "\n",
        "\t",
        "\x1b[31m",
        "\x1b]2;x\x07",
        "\x7f",
        "\xc2\x9b2J",
        "\u{061c}",
        "\u{202e}",
        "\u{2066}",
        "\xff",
    };
    var prng = std.Random.DefaultPrng.init(0x2026_1227);
    const rand = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    var prompt_failures: usize = 0;
    var notice_failures: usize = 0;
    for (0..64) |_| {
        buf.clearRetainingCapacity();
        const count = rand.uintAtMost(usize, 6);
        for (0..count) |_| try buf.appendSlice(alloc, fragments[rand.uintLessThan(usize, fragments.len)]);

        var stdout_capture = TestCapture{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/Users/example/workspace");
        defer ctx.deinit();
        try writeNoticeLine(&ctx, buf.items);
        const notice_out = stderr_capture.bytes.items;
        const notice_body = notice_out["[notice] ".len .. notice_out.len - 1];
        if (!Checker.isSafe(notice_body, true)) notice_failures += 1;

        var prompt_capture = TestCapture{};
        defer prompt_capture.deinit(alloc);
        const result = try promptRealPermissionApproval(
            null,
            alloc,
            @ptrCast(&prompt_capture),
            TestCapture.write,
            .{ .label = buf.items },
            null,
            @ptrCast(&responder),
            Responder.notify,
            null,
        );
        try std.testing.expectEqual(PermissionApprovalPromptResult.deny, result);
        const prompt_out = prompt_capture.bytes.items;
        const rendered = prompt_out[prefix.len .. prompt_out.len - suffix.len];
        if (!Checker.isSafe(rendered, false)) prompt_failures += 1;
    }
    if (prompt_failures > 0 or notice_failures > 0) {
        std.debug.print("seeded fuzz failures: prompt={d}/64 notice={d}/64\n", .{ prompt_failures, notice_failures });
        return error.UnsafeTerminalOutput;
    }
}

test "ask-safe-labels: writeNoticeLine indents continuation lines while preserving refusal prefix" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "The provider refused the request to remote-model.\n└ invalid_api_key: refused",
            .expected = "[notice] The provider refused the request to remote-model.\n└ invalid_api_key: refused\n",
        },
        .{
            .input = "first line\nsecond line\n\n└ detail\x1b[31m\nthird\u{202e}line",
            .expected = "[notice] first line\n  second line\n\n└ detail\\x1b[31m\n  third\\u{202e}line\n",
        },
        .{
            .input = "warn ⚠ · ok",
            .expected = "[notice] warn ⚠ · ok\n",
        },
    };
    for (cases) |case| {
        var stdout_capture = TestCapture{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture = TestCapture{};
        defer stderr_capture.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/Users/example/workspace");
        defer ctx.deinit();
        try writeNoticeLine(&ctx, case.input);
        try std.testing.expectEqualStrings(case.expected, stderr_capture.bytes.items);
    }
}

test "ask-safe-labels: writeTerminalSafe streams past buffer and preserves writer errors" {
    const alloc = std.testing.allocator;
    const Failer = struct {
        calls_before_fail: usize,
        calls: usize = 0,
        fn write(raw_ctx: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            if (self.calls >= self.calls_before_fail) return error.TerminalHungUp;
            self.calls += 1;
        }
    };
    var fast_fail: Failer = .{ .calls_before_fail = 0 };
    try std.testing.expectError(error.TerminalHungUp, writeTerminalSafe(@ptrCast(&fast_fail), Failer.write, "plain"));

    var flush_fail: Failer = .{ .calls_before_fail = 0 };
    try std.testing.expectError(error.TerminalHungUp, writeTerminalSafe(@ptrCast(&flush_fail), Failer.write, "bad\x1b[31m"));

    const long_raw = text_utils.repeat("a\x1b", 200);
    var drain_fail: Failer = .{ .calls_before_fail = 1 };
    try std.testing.expectError(error.TerminalHungUp, writeTerminalSafe(@ptrCast(&drain_fail), Failer.write, long_raw));

    var capture = TestCapture{};
    defer capture.deinit(alloc);
    try writeTerminalSafe(@ptrCast(&capture), TestCapture.write, long_raw);
    try std.testing.expectEqualStrings(text_utils.repeat("a\\x1b", 200), capture.bytes.items);
}

test "cli_ask onCommandOutputChunk filters SGR, controls, CR, and split UTF-8 across chunks" {
    const alloc = std.testing.allocator;
    const Runner = struct {
        fn run(a: Allocator, chunks: []const []const u8, close_line: bool) ![]u8 {
            var out: TestCapture = .{};
            defer out.deinit(a);
            var err_cap: TestCapture = .{};
            defer err_cap.deinit(a);
            var ctx = AskContext.init(a, testConfig(), testPromptRunDeps(&out, &err_cap, testPresentKeyStartup), "/tmp/workspace");
            defer ctx.deinit();
            ctx.output_mode = .raw;
            for (chunks) |c| try onCommandOutputChunk(&ctx, null, .stdout, c);
            if (close_line) try pushCommandOutputComplete(&ctx, null) else try ctx.command_output_filter.feed(&ctx, "", true);
            return a.dupe(u8, err_cap.bytes.items);
        }
    };
    const cases = [_]struct { chunks: []const []const u8, expected: []const u8 }{
        .{ .chunks = &.{"\x1b[m\x1b[32mhi\x1b[1;32m \x1b[38;5;208mok\x1b[0m\n"}, .expected = "hi ok\n" },
        .{ .chunks = &.{ "\x1b", "[32mA\x1b[1;", "32mB\n" }, .expected = "AB\n" },
        .{ .chunks = &.{"\x1b]0;TITLE\x07\x1b]52;c;ZGF0YQ==\x07\n"}, .expected = "\\x1b]0;TITLE\\x07\\x1b]52;c;ZGF0YQ==\\x07\n" },
        .{ .chunks = &.{"\x1b[2J\x1b[H\x1b[?25l\x1bPdcs\x1b\\\x1b_apc\x1b\\\x1b[38:5:1m\x1bm\n"}, .expected = "\\x1b[2J\\x1b[H\\x1b[?25l\\x1bPdcs\\x1b\\\\x1b_apc\\x1b\\\\x1b[38:5:1m\\x1bm\n" },
        .{ .chunks = &.{"\x1b[" ++ text_utils.repeat("1", 66) ++ "m\n"}, .expected = "\\x1b[" ++ text_utils.repeat("1", 66) ++ "m\n" },
        .{ .chunks = &.{"\x1b\x1b[32mok\n"}, .expected = "\\x1bok\n" },
        .{ .chunks = &.{"tail\x1b[32"}, .expected = "tail\\x1b[32\n" },
        .{ .chunks = &.{ "step 1\rstep 2\r", "done\r\n" }, .expected = "step 1\nstep 2\ndone\r\n" },
        .{ .chunks = &.{ "crlf\r", "\n\r\r\nend\r" }, .expected = "crlf\r\n\n\r\nend\n" },
        .{ .chunks = &.{ "\xc3", "\xa9 ", "\xe6", "\x97", "\xa5 ", "\xf0", "\x9f", "\x98", "\x80 ", "عربي \u{1f469}\u{200d}\u{1f4bb}\u{061c}\n" }, .expected = "é 日 😀 عربي \u{1f469}\u{200d}\u{1f4bb}\u{061c}\n" },
        .{ .chunks = &.{ "\xc2", "\x9b31m ", "\x9b32m ", "\xe2\x80", "\xaeX\n" }, .expected = "\\u{009b}31m \\x9b32m \\u{202e}X\n" },
        .{ .chunks = &.{"\x00\x07\x08\x7fa\xffb\xc3A\xc0\xaf\xe0\x80\xaf\n"}, .expected = "\\x00\\x07\\x08\\x7fa\\xffb\\xc3A\\xc0\\xaf\\xe0\\x80\\xaf\n" },
        .{ .chunks = &.{"a\xc3"}, .expected = "a\\xc3\n" },
        .{ .chunks = &.{text_utils.repeat("café\t日本\n", 40)}, .expected = text_utils.repeat("café\t日本\n", 40) },
    };
    for (cases) |case| {
        const got = try Runner.run(alloc, case.chunks, true);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
    // Trailing incomplete UTF-8 flushes cleanly on deinit without pushCommandOutputComplete.
    {
        var out: TestCapture = .{};
        defer out.deinit(alloc);
        var err_cap: TestCapture = .{};
        defer err_cap.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&out, &err_cap, testPresentKeyStartup), "/tmp/workspace");
        ctx.output_mode = .raw;
        try onCommandOutputChunk(&ctx, null, .stdout, "z\xc3");
        ctx.deinit();
        try std.testing.expectEqualStrings("z\\xc3", err_cap.bytes.items);
    }
    // JSON held command output filters lines and flushes pending filter bytes before secret-cut marker.
    {
        var out: TestCapture = .{};
        defer out.deinit(alloc);
        var err_cap: TestCapture = .{};
        defer err_cap.deinit(alloc);
        var ctx = AskContext.init(alloc, testConfig(), testPromptRunDeps(&out, &err_cap, testPresentKeyStartup), "/tmp/workspace");
        defer ctx.deinit();
        ctx.output_mode = .json;
        const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "c1" };
        try onCommandOutputChunk(&ctx, id, .stdout, "\x1b]0;T\x07\x1b[32mok\t\x1b[0m\r\n");
        try ctx.command_output_filter.feed(&ctx, "p\xc3", false);
        try onCommandOutputChunk(&ctx, id, .stdout, "API_KEY=synth-secret\n");
        try pushCommandOutputComplete(&ctx, id);
        try std.testing.expectEqualStrings("\\x1b]0;T\\x07ok\t\r\np\\xc3\n" ++ ask_tool_call_json.secret_cut_marker ++ "]\n", err_cap.bytes.items);
    }
}

test "cli_ask onCommandOutputChunk seeded fuzz preserves chunk invariance and terminal safety" {
    const alloc = std.testing.allocator;
    const alphabet = "ab019;m[]P_\\:\r\n\t\x1b\x00\x07\x08\x7f\x80\x9b\xa9\xae\xc2\xc3\xe2\xe6\xf0\xff";
    var prng = std.Random.DefaultPrng.init(0x5294_a5c1);
    const rng = prng.random();
    const Run = struct {
        fn feedAll(a: Allocator, data: []const u8, r: ?std.Random) ![]u8 {
            var out: TestCapture = .{};
            defer out.deinit(a);
            var err_cap: TestCapture = .{};
            defer err_cap.deinit(a);
            var ctx = AskContext.init(a, testConfig(), testPromptRunDeps(&out, &err_cap, testPresentKeyStartup), "/tmp/workspace");
            defer ctx.deinit();
            ctx.output_mode = .raw;
            if (r) |rand| {
                var pos: usize = 0;
                while (pos < data.len) {
                    const step = rand.intRangeAtMost(usize, 1, @min(7, data.len - pos));
                    try onCommandOutputChunk(&ctx, null, .stdout, data[pos .. pos + step]);
                    pos += step;
                }
            } else try onCommandOutputChunk(&ctx, null, .stdout, data);
            try ctx.command_output_filter.feed(&ctx, "", true);
            return a.dupe(u8, err_cap.bytes.items);
        }
    };
    var buf: [96]u8 = undefined;
    for (0..400) |_| {
        const len = rng.uintAtMost(usize, buf.len);
        for (buf[0..len]) |*slot| slot.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        const whole = try Run.feedAll(alloc, buf[0..len], null);
        defer alloc.free(whole);
        const split = try Run.feedAll(alloc, buf[0..len], rng);
        defer alloc.free(split);
        try std.testing.expectEqualStrings(whole, split);
        try std.testing.expect(std.unicode.utf8ValidateSlice(whole));
        for (whole, 0..) |b, idx| {
            try std.testing.expect(b != 0x1b and b != 0x7f);
            if (b == '\r') try std.testing.expect(idx + 1 < whole.len and whole[idx + 1] == '\n') else try std.testing.expect(b >= 0x20 or b == '\n' or b == '\t');
        }
        var it = std.unicode.Utf8View.initUnchecked(whole).iterator();
        while (it.nextCodepoint()) |cp| {
            try std.testing.expect(!(cp >= 0x80 and cp <= 0x9f));
            try std.testing.expect(!(cp >= 0x202a and cp <= 0x202e));
            try std.testing.expect(!(cp >= 0x2066 and cp <= 0x2069));
        }
    }
}

fn expectPromptLinesTerminalSafe(bytes: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| try std.testing.expect(text_utils.isTerminalSafe(line));
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.findPos(u8, haystack, pos, needle)) |idx| {
        count += 1;
        pos = idx + needle.len;
    }
    return count;
}

test "interactive CLI permission prompt renders full command over 32 KiB, file details, MCP args, explanation, and risk note" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .deny };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .raw;

    // 1. Long shell command (> 32 KiB), env header, multiline | framing, and deduplicated risk note.
    const big_pad = try alloc.alloc(u8, 36 * 1024);
    defer alloc.free(big_pad);
    @memset(big_pad, 'x');
    const full_cmd = try alloc.print("# shell.run profile=clean shell=/bin/sh\necho {s}\nrisk: ok\nApprove? [y/N] \necho CMD_TAIL_UNIT_901", .{big_pad});
    defer alloc.free(full_cmd);
    const shell_call: ToolCall = .{ .id = "u1", .name = "shell", .arguments_json = "{}" };
    var r1 = try requestCliPermission(@ptrCast(&ctx), alloc, .{
        .label = "shell.run echo " ++ text_utils.repeat("x", 80) ++ "... (risk: modifies workspace state)",
        .command = full_cmd,
        .risk_note = "modifies workspace state",
        .explanation = "Requires explicit confirmation.",
    }, shell_call, null, null);
    defer r1.deinit();
    try expectPromptLinesTerminalSafe(stderr_capture.bytes.items);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "CMD_TAIL_UNIT_901") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\n  | # runs in a clean shell (/bin/sh)\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "profile=clean") == null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\n  | risk: ok\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\n  | Approve? [y/N] \n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\n  | echo CMD_TAIL_UNIT_901\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\n  risk: modifies workspace state\n") != null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(stderr_capture.bytes.items, "modifies workspace state"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(stderr_capture.bytes.items, "Requires explicit confirmation."));
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "[notice]") == null);

    // 2. Non-shell.run label (monitor) stays visible with deduplicated risk note.
    stderr_capture.bytes.clearRetainingCapacity();
    var r_mon = try requestCliPermission(@ptrCast(&ctx), alloc, .{
        .label = "monitor.scheduled 5m echo hi (risk: repeats)",
        .command = "# shell.run profile=user shell=/bin/zsh\necho hi",
        .risk_note = "repeats",
    }, shell_call, null, null);
    defer r_mon.deinit();
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  monitor.scheduled 5m echo hi\n") != null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(stderr_capture.bytes.items, "repeats"));

    // 3. File mutation with external scope, preview, and FileReview.
    stderr_capture.bytes.clearRetainingCapacity();
    var review = try diff_mod.FileReview.init(alloc, "old_line_unit\n", "new_line_unit\n");
    defer review.deinit(alloc);
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "old_line_unit" },
        .{ .op = .addition, .new_line = 1, .text = "new_line_unit" },
    };
    const file_call: ToolCall = .{ .id = "u2", .name = "edit_file", .arguments_json = "{}" };
    var r2 = try requestCliPermission(@ptrCast(&ctx), alloc, .{
        .label = "file_mutation",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .scope = .{ .external_tree = "/tmp/outside-unit" },
            .preview = .{
                .path = "/tmp/outside-unit/target.txt",
                .path_basename_start = "/tmp/outside-unit/".len,
                .lines = &preview_lines,
                .additions = 1,
                .deletions = 1,
                .truncated = false,
            },
        },
    }, file_call, &review, null);
    defer r2.deinit();
    try expectPromptLinesTerminalSafe(stderr_capture.bytes.items);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  edit_file /tmp/outside-unit/target.txt (+1 -1)\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  scope: outside workspace: /tmp/outside-unit\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  - old_line_unit\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  + new_line_unit\n") != null);

    // 4. BridgeAsker renders MCP args, truncated args notice, explanation, and risk note.
    stderr_capture.bytes.clearRetainingCapacity();
    var cancel: std.atomic.Value(bool) = .init(false);
    var asker: BridgeAsker = .{ .ctx = &ctx, .cancel = &cancel };
    const big_args = try alloc.alloc(u8, permission_request.max_tool_arguments_preview_bytes + 50);
    defer alloc.free(big_args);
    @memset(big_args, 'a');
    var enc_args = try text_utils.encodeTerminalSafe(alloc, big_args, permission_request.max_tool_arguments_preview_bytes);
    defer enc_args.deinit(alloc);
    const mcp_call: ToolCall = .{ .id = "u3", .name = "mcp_fixture_echo", .arguments_json = big_args };
    var r3 = try BridgeAsker.request(@ptrCast(&asker), alloc, .{
        .label = "mcp fixture.echo",
        .tool_arguments_preview = enc_args.bytes,
        .explanation = "Bridge call explanation 303",
        .risk_note = "bridge risk 303",
    }, mcp_call, null, null);
    defer r3.deinit();
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  args: ") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  ... (truncated)\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  reason: Bridge call explanation 303\n") != null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  risk: bridge risk 303\n") != null);

    // 5. Args truncation threshold around 9-byte escape boundary (4087 vs 4088/4089/4095/4096).
    const max_args = permission_request.max_tool_arguments_preview_bytes;
    const cases = [_]struct { len: usize, dots: bool, expect: bool }{
        .{ .len = max_args - 9, .dots = true, .expect = false },
        .{ .len = max_args - 8, .dots = true, .expect = true },
        .{ .len = max_args - 7, .dots = true, .expect = true },
        .{ .len = max_args - 1, .dots = true, .expect = true },
        .{ .len = max_args, .dots = true, .expect = true },
        .{ .len = max_args, .dots = false, .expect = false },
    };
    const scratch = try alloc.alloc(u8, max_args);
    defer alloc.free(scratch);
    for (cases) |c| {
        @memset(scratch[0..c.len], 'a');
        if (c.dots) @memcpy(scratch[c.len - 3 .. c.len], "...");
        stderr_capture.bytes.clearRetainingCapacity();
        const req: permission_request.PermissionRequest = .{
            .label = "mcp fixture.echo",
            .tool_arguments_preview = scratch[0..c.len],
        };
        try writeCliPermissionPrompt(alloc, @ptrCast(&stderr_capture), TestCapture.write, &req, null, null);
        const saw = std.mem.find(u8, stderr_capture.bytes.items, "  ... (truncated)\n") != null;
        try std.testing.expectEqual(c.expect, saw);
    }

    // Real 9-byte escape expansion (\u{e01ef}) stops at 454 * 9 + 3 = 4089 bytes.
    const raw_tags = text_utils.repeat("\u{e01ef}", 500);
    var enc_tags = try text_utils.encodeTerminalSafe(alloc, raw_tags, max_args);
    defer enc_tags.deinit(alloc);
    try std.testing.expect(enc_tags.truncated);
    try std.testing.expectEqual(@as(usize, 4089), enc_tags.bytes.len);
    stderr_capture.bytes.clearRetainingCapacity();
    const tag_req: permission_request.PermissionRequest = .{
        .label = "mcp fixture.echo",
        .tool_arguments_preview = enc_tags.bytes,
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&stderr_capture), TestCapture.write, &tag_req, null, null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "  ... (truncated)\n") != null);
}

test "interactive CLI permission prompt bounds file diffs, handles equality disclosure, null review, and elision" {
    const alloc = std.testing.allocator;
    var cap: TestCapture = .{};
    defer cap.deinit(alloc);

    // Equality disclosure + workspace scope + no-op preview with null review.
    const noop_lines = [_]diff_mod.PreviewLine{.{ .op = .notice, .text = "No content changes" }};
    const eq_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .write,
            .intent = .equality_disclosure,
            .scope = .workspace_files,
            .preview = .{ .path = "note.txt", .lines = &noop_lines, .additions = 0, .deletions = 0, .truncated = false },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &eq_req, null, null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "  write_file note.txt (reveals whether file matches)\n") != null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "  scope: workspace\n") != null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "    No content changes\n") != null);

    // Elision row with elision_count > 0 (review_context_lines = 5, so 16 middle lines elide 6).
    cap.bytes.clearRetainingCapacity();
    const mid_lines = text_utils.repeat("u\n", 16);
    var elision_rev = try diff_mod.FileReview.init(alloc, "a\n" ++ mid_lines ++ "b\n", "A\n" ++ mid_lines ++ "B\n");
    defer elision_rev.deinit(alloc);
    const elision_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = "e.txt", .lines = &noop_lines, .additions = 2, .deletions = 2, .truncated = false },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &elision_req, &elision_rev, null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "    ... 6 unchanged lines\n") != null);

    // Null review with truncated preview.
    cap.bytes.clearRetainingCapacity();
    const trunc_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = "a.txt", .lines = &.{.{ .op = .addition, .new_line = 1, .text = "hi" }}, .additions = 9, .deletions = 0, .truncated = true },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &trunc_req, null, null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "  ... (diff truncated)\n") != null);

    // Review > 100 rows (blank-line flood) caps at 100 and reports omitted count.
    cap.bytes.clearRetainingCapacity();
    const blanks = text_utils.repeat("\n", 150);
    var blank_rev = try diff_mod.FileReview.init(alloc, "", blanks);
    defer blank_rev.deinit(alloc);
    const blank_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = "b.txt", .lines = &noop_lines, .additions = 150, .deletions = 0, .truncated = true },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &blank_req, &blank_rev, null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "  ... (50 more diff lines omitted)\n") != null);
    try std.testing.expectEqual(@as(usize, 100), countOccurrences(cap.bytes.items, "  + \n"));

    // 8 x 5 KiB lines exhausts 24 KiB budget cleanly with both omitted and diff truncated lines.
    cap.bytes.clearRetainingCapacity();
    const one_big = try alloc.alloc(u8, 5001);
    defer alloc.free(one_big);
    @memset(one_big[0..5000], 'z');
    one_big[5000] = '\n';
    const eight_big = try alloc.alloc(u8, one_big.len * 8);
    defer alloc.free(eight_big);
    for (0..8) |i| @memcpy(eight_big[i * one_big.len ..][0..one_big.len], one_big);
    var big_rev = try diff_mod.FileReview.init(alloc, "", eight_big);
    defer big_rev.deinit(alloc);
    const big_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = "c.txt", .lines = &noop_lines, .additions = 8, .deletions = 0, .truncated = true },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &big_req, &big_rev, null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "more diff lines omitted)\n") != null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "  ... (diff truncated)\n") != null);
    try std.testing.expect(cap.bytes.items.len <= diff_mod.max_encoded_preview_bytes + 256);

    // Single oversized line emits generic diff truncated notice.
    cap.bytes.clearRetainingCapacity();
    var one_rev = try diff_mod.FileReview.init(alloc, "", one_big);
    defer one_rev.deinit(alloc);
    const one_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = "d.txt", .lines = &noop_lines, .additions = 1, .deletions = 0, .truncated = false },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &one_req, &one_rev, null);
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "  ... (diff truncated)\n") != null);
}

test "interactive CLI permission prompt masks secrets in file diffs and tool previews before truncation" {
    const alloc = std.testing.allocator;
    var cap: TestCapture = .{};
    defer cap.deinit(alloc);

    const before =
        "CONTEXT_SECRET=sk-proj-ContextSecretAlpha111222333\n" ++
        "DATABASE_URL=postgres://admin:DeletedUrlPassBeta444@db.internal/app\n" ++
        "Authorization: Bearer DeletedBearerGamma555666\n" ++
        "keep_line\n";
    const after =
        "CONTEXT_SECRET=sk-proj-ContextSecretAlpha111222333\n" ++
        "DATABASE_URL=postgres://admin:AddedUrlPassDelta777@db.internal/app\n" ++
        "GITHUB_TOKEN=ghp_AddedGithubEpsilon888999000111222333444\n" ++
        "keep_line\n";
    var rev = try diff_mod.FileReview.init(alloc, before, after);
    defer rev.deinit(alloc);

    const fallback_lines = [_]diff_mod.PreviewLine{.{ .op = .notice, .text = "unused" }};
    const file_req: permission_request.PermissionRequest = .{
        .label = "edit_file .env",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = ".env", .lines = &fallback_lines, .additions = 2, .deletions = 2, .truncated = false },
        },
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &file_req, &rev, null);
    for ([_][]const u8{
        "ContextSecretAlpha111222333",
        "DeletedUrlPassBeta444",
        "DeletedBearerGamma555666",
        "AddedUrlPassDelta777",
        "AddedGithubEpsilon888999",
    }) |secret_val| {
        try std.testing.expect(std.mem.find(u8, cap.bytes.items, secret_val) == null);
    }
    try std.testing.expect(std.mem.find(u8, cap.bytes.items, "[redacted]") != null);

    // Canonical FileReview must remain unmodified.
    var vp = try rev.viewport(alloc, 0, 10);
    defer vp.deinit(alloc);
    var saw_canonical_deleted = false;
    for (vp.lines) |line| {
        if (std.mem.find(u8, line.text, "DeletedUrlPassBeta444") != null) saw_canonical_deleted = true;
    }
    try std.testing.expect(saw_canonical_deleted);

    // Null review path (file.preview) + secret straddling max_encoded_line_bytes with multibyte prefix.
    cap.bytes.clearRetainingCapacity();
    const pad_len = diff_mod.max_encoded_line_bytes - 25;
    const pad = try alloc.alloc(u8, pad_len);
    defer alloc.free(pad);
    @memset(pad, 'p');
    const long_line = try alloc.print("\xc3\xa9\xf0\x9f\x94\xa5{s} sk-proj-LineCutSecretZeta9988776655", .{pad});
    defer alloc.free(long_line);
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 1, .text = "password: \"PreviewDeletedPass123\"" },
        .{ .op = .context, .old_line = 2, .new_line = 1, .text = long_line },
    };
    const preview_req: permission_request.PermissionRequest = .{
        .label = "edit_file config.yml",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .scope = .workspace_files,
            .preview = .{ .path = "config.yml", .lines = &preview_lines, .additions = 0, .deletions = 1, .truncated = false },
        },
        .tool_arguments_preview = "{\"password\":\"DirectPreviewPass888\",\"token\":\"ghp_DirectToken999000111222333444555666\"}",
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &preview_req, null, null);
    for ([_][]const u8{
        "PreviewDeletedPass123",
        "LineCutSecretZeta",
        "sk-proj-",
        "DirectPreviewPass888",
        "DirectToken999000",
    }) |secret_val| {
        try std.testing.expect(std.mem.find(u8, cap.bytes.items, secret_val) == null);
    }
}

test "interactive CLI permission prompt encodes unsafe bytes across all fields and propagates WriteFn errors and cancel" {
    const alloc = std.testing.allocator;
    var cap: TestCapture = .{};
    defer cap.deinit(alloc);

    const dirty = "safe\x1b[31m\x07\x08\t\r\x00\x7f\u{0085}\u{009b}\u{202e}\u{2028}\u{2029}\xffend";
    const dirty_req: permission_request.PermissionRequest = .{
        .label = dirty,
        .command = "# shell.run profile=clean shell=/tmp/" ++ dirty ++ "\n" ++ dirty,
        .tool_arguments_preview = dirty,
        .explanation = dirty,
        .risk_note = dirty,
    };
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &dirty_req, null, null);
    try expectPromptLinesTerminalSafe(cap.bytes.items);

    const HungWriter = struct {
        fn write(_: ?*anyopaque, _: []const u8) anyerror!void {
            return error.TerminalHungUp;
        }
    };
    // Short prompt fails on flush(); long prompt fails mid-stream in drain().
    const short_req: permission_request.PermissionRequest = .{ .label = "short" };
    const long_req: permission_request.PermissionRequest = .{ .label = text_utils.repeat("x", 1024) };
    try std.testing.expectError(error.TerminalHungUp, writeCliPermissionPrompt(alloc, null, HungWriter.write, &short_req, null, null));
    try std.testing.expectError(error.TerminalHungUp, writeCliPermissionPrompt(alloc, null, HungWriter.write, &long_req, null, null));

    // Mid-stream cancel stops across 512 B chunks with error.Cancelled.
    const CancelWriter = struct {
        flag: *std.atomic.Value(bool),
        writes: usize = 0,
        fn write(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
            self.flag.store(true, .release);
        }
    };
    var run_cancel: std.atomic.Value(bool) = .init(false);
    var cw: CancelWriter = .{ .flag = &run_cancel };
    const huge_req: permission_request.PermissionRequest = .{ .command = text_utils.repeat("line\n", 1024), .label = "shell.run huge" };
    const stop: PromptCancel = .{ .run = &run_cancel };
    try std.testing.expectError(error.Cancelled, writeCliPermissionPrompt(alloc, @ptrCast(&cw), CancelWriter.write, &huge_req, null, stop));
    try std.testing.expectEqual(@as(usize, 1), cw.writes);
}

test "fixed-seed: interactive CLI permission prompt preserves tails and stays terminal-safe" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5f3759df);
    const rand = prng.random();
    const call: ToolCall = .{ .id = "c_fuzz", .name = "shell", .arguments_json = "{}" };
    for (0..128) |i| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var prompt = TestPermissionPrompt{ .result = .deny };
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
        deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
        deps.permission_approval_prompt = TestPermissionPrompt.prompt;
        var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
        defer ctx.deinit();
        ctx.output_mode = .raw;

        var raw_mid: [200]u8 = undefined;
        rand.bytes(&raw_mid);
        var tail_buf: [32]u8 = undefined;
        const tail = std.mem.print(&tail_buf, "TAIL_{d}_{x}", .{ i, rand.int(u32) }) catch unreachable;
        const cmd = try alloc.print("# shell.run profile=clean shell=/bin/sh\n{s} {s}", .{ &raw_mid, tail });
        defer alloc.free(cmd);

        var resp = try requestCliPermission(@ptrCast(&ctx), alloc, .{
            .label = "shell.run truncated...",
            .command = cmd,
            .tool_arguments_preview = &raw_mid,
            .explanation = &raw_mid,
            .risk_note = &raw_mid,
        }, call, null, null);
        defer resp.deinit();

        try expectPromptLinesTerminalSafe(stderr_capture.bytes.items);
        try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, tail) != null);
    }
}

const cli_ask_permission_prompt_buffer_bytes = 512;

fn fuzzCliAskPermissionPrompt(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var input: [cli_ask_permission_prompt_buffer_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    const data = input[0..len];
    const mode: u2 = if (data.len > 0) @truncate(data[0]) else 0;
    const rest = if (data.len > 1) data[1..] else "";
    const mid = rest.len / 2;
    const a = rest[0..mid];
    const b = rest[mid..];
    var cap: TestCapture = .{};
    defer cap.deinit(alloc);

    var req: permission_request.PermissionRequest = .{
        .label = a,
        .tool_arguments_preview = if ((mode & 1) == 0) b else null,
        .risk_note = if (a.len > 4) a[0..4] else null,
        .explanation = if (b.len > 4) b[0..4] else null,
    };
    const preview_line = [_]diff_mod.PreviewLine{.{ .op = .addition, .new_line = 1, .text = b }};
    var rev: ?diff_mod.FileReview = null;
    defer if (rev) |*r| r.deinit(alloc);
    switch (mode) {
        0 => {},
        1 => req.command = rest,
        2, 3 => {
            req.file = .{
                .kind = if (mode == 2) .write else .edit,
                .intent = if (a.len > 0 and (a[0] & 1) != 0) .equality_disclosure else .mutation,
                .scope = if (b.len > 0 and (b[0] & 1) != 0) .{ .external_tree = a } else .workspace_files,
                .preview = .{ .path = a, .lines = &preview_line, .additions = 1, .deletions = 0, .truncated = mode == 3 },
            };
            if (mode == 2) rev = try diff_mod.FileReview.init(alloc, a, b);
        },
    }
    const rev_ptr: ?*const diff_mod.FileReview = if (rev) |*r| r else null;
    try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &req, rev_ptr, null);
    try std.testing.expect(std.mem.startsWith(u8, cap.bytes.items, "fx wants to run:\n"));
    try std.testing.expect(std.mem.endsWith(u8, cap.bytes.items, "\nApprove? [y/N] "));
    try expectPromptLinesTerminalSafe(cap.bytes.items);

    if (mode == 2 or mode == 3) {
        cap.bytes.clearRetainingCapacity();
        const bounded_req: permission_request.PermissionRequest = .{
            .label = "file_mutation",
            .file = .{
                .kind = if (mode == 2) .write else .edit,
                .intent = .mutation,
                .scope = .workspace_files,
                .preview = .{ .path = "p", .lines = &preview_line, .additions = 1, .deletions = 0, .truncated = mode == 3 },
            },
        };
        try writeCliPermissionPrompt(alloc, @ptrCast(&cap), TestCapture.write, &bounded_req, rev_ptr, null);
        try std.testing.expect(cap.bytes.items.len <= diff_mod.max_encoded_preview_bytes + 4096);
    }
}

test "cli_ask_permission_prompt: prompt formatting stays terminal-safe and bounded on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzCliAskPermissionPrompt, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x01# shell.run profile=clean shell=/bin/sh\necho \x1b[31mhi\nApprove? [y/N] ",
            "\x02/tmp/\x1b/a.txt\nold\x00line\u{202e}",
            "\x03workspace/b.txt\r\x07\xff",
        }) ++ @import("fuzz_corpus").cli_ask_permission_prompt.*),
    });
}

test "every saved input of the cli_ask_permission_prompt fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cli_ask_permission_prompt, cli_ask_permission_prompt_buffer_bytes);
}

const PromptStderrTestHarness = struct {
    const SyncCapture = struct {
        mutex: std.Io.Mutex = .init,
        bytes: std.ArrayList(u8) = .empty,
        fail_with: ?anyerror = null,

        fn deinit(self: *@This(), alloc: Allocator) void {
            self.bytes.deinit(alloc);
        }

        fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.fail_with) |err| return err;
            try self.bytes.appendSlice(std.testing.allocator, text);
        }

        fn len(self: *@This()) usize {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return self.bytes.items.len;
        }

        fn snapshot(self: *@This(), alloc: Allocator) ![]u8 {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return alloc.dupe(u8, self.bytes.items);
        }

        fn clear(self: *@This()) void {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.bytes.clearRetainingCapacity();
        }
    };

    const GatedPrompt = struct {
        opened: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        extra_before_wait: ?[]const u8 = null,
        extra_after_wait: ?[]const u8 = null,
        result: PermissionApprovalPromptResult = .deny,
        err_result: ?anyerror = null,
        honor_cancel: bool = false,
        prompt_bytes_written: usize = 0,

        fn prompt(
            raw_ctx: ?*anyopaque,
            alloc: Allocator,
            stderr_ctx: ?*anyopaque,
            write_stderr: WriteFn,
            request: permission_request.PermissionRequest,
            review: ?*const diff_mod.FileReview,
            attention_ctx: ?*anyopaque,
            notify_attention: NotifyAttentionFn,
            cancel: ?PromptCancel,
        ) anyerror!PermissionApprovalPromptResult {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            const io = io_mod.getIo();
            try writeCliPermissionPrompt(alloc, stderr_ctx, write_stderr, &request, review, cancel);
            if (self.extra_before_wait) |extra| try write_stderr(stderr_ctx, extra);
            notify_attention(attention_ctx);
            self.opened.set(io);
            if (self.honor_cancel and cancel != null) {
                const deadline = io_mod.awakeMilliTimestamp() + 5_000;
                while (!self.release.isSet() and !cancel.?.isSet() and io_mod.awakeMilliTimestamp() < deadline) {
                    self.release.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }) catch {};
                }
                if (cancel.?.isSet()) {
                    write_stderr(stderr_ctx, "\n") catch {};
                    return error.Cancelled;
                }
            } else {
                self.release.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch {};
            }
            if (self.extra_after_wait) |extra| write_stderr(stderr_ctx, extra) catch {};
            if (self.err_result) |err| return err;
            return self.result;
        }
    };

    const PeakAllocator = struct {
        backing: Allocator,
        mutex: std.Io.Mutex = .init,
        current: usize = 0,
        peak: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{ .alloc = doAlloc, .resize = doResize, .remap = doRemap, .free = doFree },
            };
        }

        fn resetPeak(self: *@This()) void {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.peak = self.current;
        }

        fn peakDelta(self: *@This()) usize {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return self.peak;
        }

        fn doAlloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            self.current += len;
            if (self.current > self.peak) self.peak = self.current;
            self.mutex.unlock(io);
            return ptr;
        }

        fn doResize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            self.current = self.current - memory.len + new_len;
            if (self.current > self.peak) self.peak = self.current;
            self.mutex.unlock(io);
            return true;
        }

        fn doRemap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            self.current = self.current - memory.len + new_len;
            if (self.current > self.peak) self.peak = self.current;
            self.mutex.unlock(io);
            return ptr;
        }

        fn doFree(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            self.current -= memory.len;
            self.mutex.unlock(io);
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    fn waitEvent(ev: *std.Io.Event) !void {
        try ev.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    }

    fn runPromptThread(ctx: *AskContext, label: []const u8, out: *anyerror!PermissionApprovalPromptResult) void {
        out.* = promptCliPermissionApproval(ctx, .{ .label = label }, null, null);
    }

    fn makeContext(alloc: Allocator, stdout_cap: *TestCapture, stderr_cap: *SyncCapture, gated: *GatedPrompt, mode: OutputMode) AskContext {
        var deps = testPromptRunDeps(stdout_cap, stdout_cap, testPresentKeyStartup);
        deps.stderr_ctx = stderr_cap;
        deps.write_stderr = SyncCapture.write;
        deps.permission_approval_prompt_ctx = gated;
        deps.permission_approval_prompt = GatedPrompt.prompt;
        deps.stdin_is_tty = TestTty.yes;
        var ctx = AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
        ctx.output_mode = mode;
        ctx.prompt_permissions = true;
        ctx.use_process_interrupt_flag = false;
        return ctx;
    }
};

test "cli_ask prompt stderr deferral: background writers wait while approval prompt is open and flush in order" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const modes = [_]OutputMode{ .raw, .json, .stream_events, .quiet };
    for (modes) |mode| {
        var stdout_cap: TestCapture = .{};
        defer stdout_cap.deinit(alloc);
        var stderr_cap: H.SyncCapture = .{};
        defer stderr_cap.deinit(alloc);
        var gated: H.GatedPrompt = .{ .extra_before_wait = "\n" ++ tainted_decision_notice, .result = .deny };
        var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, mode);
        defer ctx.deinit();
        try beginPendingToolProgress(&ctx, "c_bg", "shell", false);

        var prompt_res: anyerror!PermissionApprovalPromptResult = error.NotRun;
        const prompt_thread = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "write_file a.txt", &prompt_res });
        var prompt_joined = false;
        defer if (!prompt_joined) {
            gated.release.set(io_mod.getIo());
            prompt_thread.join();
        };
        try H.waitEvent(&gated.opened);

        const len_at_open = stderr_cap.len();
        const at_open = try stderr_cap.snapshot(alloc);
        defer alloc.free(at_open);
        try std.testing.expect(std.mem.find(u8, at_open, "fx wants to run:\n") != null);
        try std.testing.expect(std.mem.find(u8, at_open, tainted_decision_notice) != null);

        // Background thread invokes every stderr writer path while the prompt is open.
        const Bg = struct {
            fn run(c: *AskContext) void {
                onCommandOutputChunk(c, .{ .turn_id = 1, .call_id = "c_bg" }, .stdout, "ord1:chunk\n") catch {};
                pushCommandOutputComplete(c, .{ .turn_id = 1, .call_id = "c_bg" }) catch {};
                publishPendingToolProgress(c, "c_bg", "ord2:progress") catch {};
                writeCommandStatusLine(c, "c_bg", "ord3:status") catch {};
                onWebSearchProgress(c, "c_web", .{ .query_started = "ord4:search" });
                writeNoticeLine(c, "ord5:notice") catch {};
                pushHttpError(c, .bad_gateway, "ord6:http", null) catch {};
            }
        };
        const bg_thread = try std.Thread.spawn(.{}, Bg.run, .{&ctx});
        bg_thread.join();

        try std.testing.expectEqual(len_at_open, stderr_cap.len());

        gated.release.set(io_mod.getIo());
        prompt_thread.join();
        prompt_joined = true;
        try std.testing.expectEqual(PermissionApprovalPromptResult.deny, try prompt_res);

        const full = try stderr_cap.snapshot(alloc);
        defer alloc.free(full);
        const flushed = full[len_at_open..];
        const p1 = std.mem.find(u8, flushed, "ord1:chunk\n") orelse return error.TestUnexpectedResult;
        const p2 = std.mem.find(u8, flushed, "ord2:progress\n") orelse return error.TestUnexpectedResult;
        const p3 = std.mem.find(u8, flushed, "ord3:status\n") orelse return error.TestUnexpectedResult;
        const p5 = std.mem.find(u8, flushed, "[notice] ord5:notice\n") orelse return error.TestUnexpectedResult;
        const p6 = std.mem.find(u8, flushed, "ord6:http") orelse return error.TestUnexpectedResult;
        try std.testing.expect(p1 < p2 and p2 < p3 and p3 < p5 and p5 < p6);
        // Prompt text must never appear duplicated inside the flushed buffer.
        try std.testing.expect(std.mem.find(u8, flushed, "fx wants to run:") == null);
    }
}

test "cli_ask prompt stderr deferral: partial line and bare carriage return close before prompt" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expect_prefix: []const u8 }{
        .{ .input = "SAFE: ", .expect_prefix = "SAFE: \nfx wants to run:\n" },
        .{ .input = "hello\r", .expect_prefix = "hello\nfx wants to run:\n" },
    };
    for (cases) |case| {
        var stdout_cap: TestCapture = .{};
        defer stdout_cap.deinit(alloc);
        var stderr_cap: H.SyncCapture = .{};
        defer stderr_cap.deinit(alloc);
        var gated: H.GatedPrompt = .{ .result = .deny };
        var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, .raw);
        defer ctx.deinit();

        try onCommandOutputChunk(&ctx, null, .stdout, case.input);
        gated.release.set(io_mod.getIo());
        try std.testing.expectEqual(PermissionApprovalPromptResult.deny, try promptCliPermissionApproval(&ctx, .{ .label = "act" }, null, null));

        const full = try stderr_cap.snapshot(alloc);
        defer alloc.free(full);
        try std.testing.expect(std.mem.startsWith(u8, full, case.expect_prefix));
    }
}

test "cli_ask prompt stderr deferral: back-to-back prompts and multi-entry question flush between prompts" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var stdout_cap: TestCapture = .{};
    defer stdout_cap.deinit(alloc);
    var stderr_cap: H.SyncCapture = .{};
    defer stderr_cap.deinit(alloc);
    var gated: H.GatedPrompt = .{ .result = .approve };
    var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, .raw);
    defer ctx.deinit();

    // Prompt 1
    var res1: anyerror!PermissionApprovalPromptResult = error.NotRun;
    const t1 = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "first_act", &res1 });
    var t1_joined = false;
    defer if (!t1_joined) {
        gated.release.set(io);
        t1.join();
    };
    try H.waitEvent(&gated.opened);
    const len1 = stderr_cap.len();
    const w1 = try std.Thread.spawn(.{}, struct {
        fn f(c: *AskContext) void {
            onCommandOutputChunk(c, null, .stdout, "FLUSH_ONE\n") catch {};
        }
    }.f, .{&ctx});
    w1.join();
    try std.testing.expectEqual(len1, stderr_cap.len());
    gated.release.set(io);
    t1.join();
    t1_joined = true;
    try std.testing.expectEqual(PermissionApprovalPromptResult.approve, try res1);

    const after1 = stderr_cap.len();
    try std.testing.expect(after1 > len1);

    // Prompt 2
    gated.opened = .unset;
    gated.release = .unset;
    var res2: anyerror!PermissionApprovalPromptResult = error.NotRun;
    const t2 = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "second_act", &res2 });
    var t2_joined = false;
    defer if (!t2_joined) {
        gated.release.set(io);
        t2.join();
    };
    try H.waitEvent(&gated.opened);
    const len2 = stderr_cap.len();
    const w2 = try std.Thread.spawn(.{}, struct {
        fn f(c: *AskContext) void {
            onCommandOutputChunk(c, null, .stdout, "FLUSH_TWO\n") catch {};
        }
    }.f, .{&ctx});
    w2.join();
    try std.testing.expectEqual(len2, stderr_cap.len());
    gated.release.set(io);
    t2.join();
    t2_joined = true;
    try std.testing.expectEqual(PermissionApprovalPromptResult.approve, try res2);

    const snap = try stderr_cap.snapshot(alloc);
    defer alloc.free(snap);
    const f1 = std.mem.find(u8, snap, "FLUSH_ONE\n") orelse return error.TestUnexpectedResult;
    const p2 = std.mem.find(u8, snap, "second_act") orelse return error.TestUnexpectedResult;
    const f2 = std.mem.find(u8, snap, "FLUSH_TWO\n") orelse return error.TestUnexpectedResult;
    try std.testing.expect(f1 < p2 and p2 < f2);

    // Multi-entry MCP question batch stays gated across all entries until the batch finishes.
    stderr_cap.clear();
    const BatchStdin = struct {
        q1_open: std.Io.Event = .unset,
        q1_go: std.Io.Event = .unset,
        calls: usize = 0,
        fn readLine(raw: ?*anyopaque, a: Allocator) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == 1) {
                self.q1_open.set(io_mod.getIo());
                self.q1_go.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {};
                return a.dupe(u8, "ans1");
            }
            return a.dupe(u8, "ans2");
        }
    };
    var stdin_gate: BatchStdin = .{};
    ctx.mcp_elicitation_capabilities = .{ .form = true };
    ctx.deps.stdin_ctx = &stdin_gate;
    ctx.deps.read_stdin_line = BatchStdin.readLine;
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Q1?", .options = &.{} },
        .{ .question = "Q2?", .options = &.{} },
    };
    var q_res: anyerror!?[][]u8 = error.NotRun;
    const qt = try std.Thread.spawn(.{}, struct {
        fn run(c: *AskContext, a: Allocator, e: []const types.QuestionBatchEntry, out: *anyerror!?[][]u8) void {
            out.* = askTerminalMcpQuestionAnswers(c, a, e, std.math.maxInt(i64), null);
        }
    }.run, .{ &ctx, alloc, &entries, &q_res });
    var qt_joined = false;
    defer if (!qt_joined) {
        stdin_gate.q1_go.set(io);
        qt.join();
    };
    try H.waitEvent(&stdin_gate.q1_open);
    const q_len = stderr_cap.len();
    const qw = try std.Thread.spawn(.{}, struct {
        fn f(c: *AskContext) void {
            onCommandOutputChunk(c, null, .stdout, "BATCH_DEFERRED\n") catch {};
        }
    }.f, .{&ctx});
    qw.join();
    try std.testing.expectEqual(q_len, stderr_cap.len());
    stdin_gate.q1_go.set(io);
    qt.join();
    qt_joined = true;
    const answers = (try q_res) orelse return error.TestUnexpectedResult;
    defer {
        for (answers) |ans| alloc.free(ans);
        alloc.free(answers);
    }
    try std.testing.expectEqualStrings("ans1", answers[0]);
    try std.testing.expectEqualStrings("ans2", answers[1]);
    const q_snap = try stderr_cap.snapshot(alloc);
    defer alloc.free(q_snap);
    const q2_pos = std.mem.find(u8, q_snap, "Q2?") orelse return error.TestUnexpectedResult;
    const bd_pos = std.mem.find(u8, q_snap, "BATCH_DEFERRED\n") orelse return error.TestUnexpectedResult;
    try std.testing.expect(q2_pos < bd_pos);
}

test "cli_ask prompt stderr deferral: hang-up and cancellation drop buffered bytes without flushing" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    const Kind = enum { hup_output, hup_mcp, run_cancel };
    for ([_]Kind{ .hup_output, .hup_mcp, .run_cancel }) |kind| {
        var stdout_cap: TestCapture = .{};
        defer stdout_cap.deinit(alloc);
        var stderr_cap: H.SyncCapture = .{};
        defer stderr_cap.deinit(alloc);
        var gated: H.GatedPrompt = .{ .result = .deny };
        var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, .raw);
        defer ctx.deinit();

        var res: anyerror!PermissionApprovalPromptResult = error.NotRun;
        const pt = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "act", &res });
        var pt_joined = false;
        defer if (!pt_joined) {
            gated.release.set(io);
            pt.join();
        };
        try H.waitEvent(&gated.opened);
        const len_open = stderr_cap.len();

        const bt = try std.Thread.spawn(.{}, struct {
            fn f(c: *AskContext, k: Kind) void {
                onCommandOutputChunk(c, null, .stdout, "MUST_NOT_FLUSH\n") catch {};
                switch (k) {
                    .hup_output => {
                        c.noteTerminalHangUp(.output);
                        const err = onCommandOutputChunk(c, null, .stdout, "AFTER_HUP\n");
                        std.debug.assert(err == error.TerminalHungUp);
                    },
                    .hup_mcp => c.noteTerminalHangUp(.mcp),
                    .run_cancel => c.cancelFlag().store(true, .seq_cst),
                }
            }
        }.f, .{ &ctx, kind });
        bt.join();

        try std.testing.expectEqual(len_open, stderr_cap.len());
        gated.release.set(io);
        pt.join();
        pt_joined = true;
        _ = res catch {};
        try std.testing.expectEqual(len_open, stderr_cap.len());
    }

    // BridgeAsker per-request cancel while the run continues still flushes buffered output.
    var stdout_cap: TestCapture = .{};
    defer stdout_cap.deinit(alloc);
    var stderr_cap: H.SyncCapture = .{};
    defer stderr_cap.deinit(alloc);
    var gated: H.GatedPrompt = .{ .honor_cancel = true };
    var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, .raw);
    defer ctx.deinit();

    var req_cancel: std.atomic.Value(bool) = .init(false);
    var asker: BridgeAsker = .{ .ctx = &ctx, .cancel = &req_cancel };
    var b_res: anyerror!permission_request.OwnedPermissionResponse = error.NotRun;
    const bt = try std.Thread.spawn(.{}, struct {
        fn run(a: *BridgeAsker, al: Allocator, out: *anyerror!permission_request.OwnedPermissionResponse) void {
            out.* = BridgeAsker.request(@ptrCast(a), al, .{ .label = "mcp_call" }, undefined, null, null);
        }
    }.run, .{ &asker, alloc, &b_res });
    var bt_joined = false;
    defer if (!bt_joined) {
        req_cancel.store(true, .seq_cst);
        gated.release.set(io);
        bt.join();
    };
    try H.waitEvent(&gated.opened);
    const len_open = stderr_cap.len();
    const wt = try std.Thread.spawn(.{}, struct {
        fn f(c: *AskContext) void {
            onCommandOutputChunk(c, null, .stdout, "KEEP_AFTER_BRIDGE_CANCEL\n") catch {};
        }
    }.f, .{&ctx});
    wt.join();
    try std.testing.expectEqual(len_open, stderr_cap.len());
    req_cancel.store(true, .seq_cst);
    bt.join();
    bt_joined = true;
    try std.testing.expectError(error.Cancelled, b_res);
    const snap = try stderr_cap.snapshot(alloc);
    defer alloc.free(snap);
    try std.testing.expect(std.mem.find(u8, snap[len_open..], "KEEP_AFTER_BRIDGE_CANCEL\n") != null);
}

test "cli_ask prompt stderr deferral: 100 MB flood stays bounded to 64 KiB valid UTF-8 prefix and resumes live output" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "flood-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "cli_ask");

    var peak: H.PeakAllocator = .{ .backing = alloc };
    var stdout_cap: TestCapture = .{};
    defer stdout_cap.deinit(alloc);
    var stderr_cap: H.SyncCapture = .{};
    defer stderr_cap.deinit(alloc);
    var gated: H.GatedPrompt = .{ .result = .deny };
    var ctx = H.makeContext(peak.allocator(), &stdout_cap, &stderr_cap, &gated, .raw);
    defer ctx.deinit();

    var pt_res: anyerror!PermissionApprovalPromptResult = error.NotRun;
    const pt = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "flood_act", &pt_res });
    var pt_joined = false;
    defer if (!pt_joined) {
        gated.release.set(io);
        pt.join();
    };
    try H.waitEvent(&gated.opened);
    const len_open = stderr_cap.len();
    peak.resetPeak();
    const base_bytes = peak.peakDelta();

    // 100 MiB of 3-byte valid UTF-8 chunks ("€" = 0xE2 0x82 0xAC), plus a single 4-byte pattern.
    const chunk_len: usize = 3 * 1365; // 4095 bytes (valid UTF-8, not divisible into 65536 to test prefix stop).
    const chunk = try alloc.alloc(u8, chunk_len);
    defer alloc.free(chunk);
    var idx: usize = 0;
    while (idx < chunk_len) : (idx += 3) {
        chunk[idx] = 0xe2;
        chunk[idx + 1] = 0x82;
        chunk[idx + 2] = 0xac;
    }
    const total_target: usize = 100 * 1024 * 1024;
    const iterations = total_target / chunk_len;
    const total_sent = iterations * chunk_len;

    const flood_t = try std.Thread.spawn(.{}, struct {
        fn run(c: *AskContext, buf: []const u8, n: usize) void {
            for (0..n) |_| c.writeStderr(buf) catch {};
        }
    }.run, .{ &ctx, chunk, iterations });
    flood_t.join();

    ctx.stderr_gate.mutex.lockUncancelable(io);
    const gate_len, const gate_cap = .{ ctx.stderr_gate.buf.items.len, ctx.stderr_gate.buf.capacity };
    ctx.stderr_gate.mutex.unlock(io);
    try std.testing.expect(gate_len <= held_command_line_max_bytes);
    try std.testing.expect(gate_cap <= held_command_line_max_bytes);
    const max_growth = peak.peakDelta() - base_bytes;
    try std.testing.expect(max_growth <= held_command_line_max_bytes * 2);
    try std.testing.expectEqual(len_open, stderr_cap.len());

    gated.release.set(io);
    pt.join();
    pt_joined = true;
    try std.testing.expectEqual(PermissionApprovalPromptResult.deny, try pt_res);

    const snap = try stderr_cap.snapshot(alloc);
    defer alloc.free(snap);
    const flushed = snap[len_open..];
    try std.testing.expect(flushed.len > 0 and flushed.len <= held_command_line_max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(flushed));
    const expected_kept = (held_command_line_max_bytes / chunk_len) * chunk_len;
    try std.testing.expectEqual(expected_kept, flushed.len);
    for (0..flushed.len) |i| try std.testing.expectEqual(chunk[i % chunk_len], flushed[i]);

    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io, "flood-trace.log", alloc, .limited(1 << 20));
    defer alloc.free(trace);
    const expected_trace = try alloc.print("deferred stderr dropped during prompt bytes={d}", .{total_sent - expected_kept});
    defer alloc.free(expected_trace);
    try std.testing.expect(std.mem.find(u8, trace, expected_trace) != null);

    // Oversized single slice (> 64 KiB) drops cleanly without buffering.
    const big_slice = try alloc.alloc(u8, 70_000);
    defer alloc.free(big_slice);
    @memset(big_slice, 'B');
    gated.opened = .unset;
    gated.release = .unset;
    const pt2 = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "big_act", &pt_res });
    try H.waitEvent(&gated.opened);
    const len_open2 = stderr_cap.len();
    const bt2 = try std.Thread.spawn(.{}, struct {
        fn run(c: *AskContext, buf: []const u8) void {
            c.writeStderr(buf) catch {};
            onCommandOutputChunk(c, null, .stdout, "AFTER_BIG_DROP\n") catch {};
        }
    }.run, .{ &ctx, big_slice });
    bt2.join();
    gated.release.set(io);
    pt2.join();
    try std.testing.expectEqual(len_open2, stderr_cap.len());

    // Live delivery resumes immediately after prompt closes.
    try onCommandOutputChunk(&ctx, null, .stdout, "LIVE_RESUMED\n");
    const snap2 = try stderr_cap.snapshot(alloc);
    defer alloc.free(snap2);
    try std.testing.expect(std.mem.endsWith(u8, snap2, "LIVE_RESUMED\n"));
}

test "cli_ask prompt stderr deferral: large command output completes fully and timeout fires while prompt is open" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    var stdout_cap: TestCapture = .{};
    defer stdout_cap.deinit(alloc);
    var stderr_cap: H.SyncCapture = .{};
    defer stderr_cap.deinit(alloc);
    var gated: H.GatedPrompt = .{ .result = .deny };
    var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, .raw);
    defer ctx.deinit();

    var pt_res: anyerror!PermissionApprovalPromptResult = error.NotRun;
    const pt = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "wait_act", &pt_res });
    var pt_joined = false;
    defer if (!pt_joined) {
        gated.release.set(io);
        pt.join();
    };
    try H.waitEvent(&gated.opened);
    const len_open = stderr_cap.len();

    // 1. Real managed_execution emitting ~256 KiB while the prompt stays open.
    const big_cmd = "python3 -c \"import sys; sys.stdout.write('START_256K\\n' + ('m'*127 + '\\n')*2048 + 'END_256K\\n'); sys.stdout.flush()\"";
    var started = try ctx.managed_executions.startCaptured(alloc, .{
        .execution_id = "exec-256k",
        .command = big_cmd,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(command_admission.CommandContext{
                .command = big_cmd,
                .resolved_cwd = "/tmp",
                .target_os = std_builtin.target.os.tag,
                .environment = .legacy,
            }),
            .source = .yolo,
        } },
        .max_output_bytes = 512 * 1024,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .output_chunk_lifecycle_id = .{ .turn_id = 1, .call_id = "c_256k" },
        .output_chunk_ctx = @ptrCast(&ctx),
        .on_output_chunk = onCommandOutputChunk,
        .yield_time_ms = 0,
    });
    const exec_id = try alloc.dupe(u8, started.snapshot.execution_id);
    defer alloc.free(exec_id);
    try ctx.managed_executions.commitDelivery(exec_id, started.reservation_id);
    started.deinit(alloc);

    var done = try ctx.managed_executions.wait(alloc, exec_id, 10_000, null);
    defer done.deinit(alloc);
    const expected_len: usize = "START_256K\n".len + 128 * 2048 + "END_256K\n".len;
    try std.testing.expectEqual(expected_len, done.snapshot.stdout_bytes);
    try std.testing.expect(!done.snapshot.output_truncated);
    try std.testing.expect(std.mem.startsWith(u8, done.snapshot.output_delta, "START_256K\n"));
    try std.testing.expect(std.mem.endsWith(u8, done.snapshot.output_delta, "END_256K\n"));
    try std.testing.expectEqual(len_open, stderr_cap.len());

    // 2. timeout_ms fires while the prompt stays open (not blocked waiting for prompt).
    const slow_cmd = "printf 'TICK\\n'; sleep 5";
    const t0 = io_mod.awakeMilliTimestamp();
    var slow = try ctx.managed_executions.startCaptured(alloc, .{
        .execution_id = "exec-timeout",
        .command = slow_cmd,
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(command_admission.CommandContext{
                .command = slow_cmd,
                .resolved_cwd = "/tmp",
                .target_os = std_builtin.target.os.tag,
                .environment = .legacy,
            }),
            .source = .yolo,
        } },
        .max_output_bytes = 4096,
        .timeout_ms = 200,
        .command_artifact_dir = null,
        .output_chunk_lifecycle_id = .{ .turn_id = 1, .call_id = "c_slow" },
        .output_chunk_ctx = @ptrCast(&ctx),
        .on_output_chunk = onCommandOutputChunk,
        .yield_time_ms = 0,
    });
    const slow_id = try alloc.dupe(u8, slow.snapshot.execution_id);
    defer alloc.free(slow_id);
    try ctx.managed_executions.commitDelivery(slow_id, slow.reservation_id);
    slow.deinit(alloc);

    var slow_done = try ctx.managed_executions.wait(alloc, slow_id, 5_000, null);
    defer slow_done.deinit(alloc);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - t0;
    try std.testing.expect(elapsed_ms < 2_500);
    try std.testing.expect(slow_done.snapshot.state != .running);
    try std.testing.expectEqual(len_open, stderr_cap.len());

    // Release prompt and verify bounded flush.
    gated.release.set(io);
    pt.join();
    pt_joined = true;
    try std.testing.expectEqual(PermissionApprovalPromptResult.deny, try pt_res);
    const snap = try stderr_cap.snapshot(alloc);
    defer alloc.free(snap);
    try std.testing.expect(snap.len - len_open <= held_command_line_max_bytes);
    try std.testing.expect(std.mem.startsWith(u8, snap[len_open..], "START_256K\n"));
}

test "cli_ask prompt stderr deferral: json mode secret cut stays latched during prompt" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    var stdout_cap: TestCapture = .{};
    defer stdout_cap.deinit(alloc);
    var stderr_cap: H.SyncCapture = .{};
    defer stderr_cap.deinit(alloc);
    var gated: H.GatedPrompt = .{ .result = .deny };
    var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, .json);
    defer ctx.deinit();

    var pt_res: anyerror!PermissionApprovalPromptResult = error.NotRun;
    const pt = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "json_act", &pt_res });
    var pt_joined = false;
    defer if (!pt_joined) {
        gated.release.set(io_mod.getIo());
        pt.join();
    };
    try H.waitEvent(&gated.opened);
    const len_open = stderr_cap.len();

    const bt = try std.Thread.spawn(.{}, struct {
        fn run(c: *AskContext) void {
            const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "c_sec" };
            onCommandOutputChunk(c, id, .stdout, "ok\nAPI_KEY=synth-val\nafter\n") catch {};
            onCommandOutputChunk(c, id, .stdout, "more\n") catch {};
        }
    }.run, .{&ctx});
    bt.join();
    try std.testing.expectEqual(len_open, stderr_cap.len());
    try std.testing.expect(resolveShellCutLatch(&ctx, "c_sec", "sid-1", "plain"));

    gated.release.set(io_mod.getIo());
    pt.join();
    pt_joined = true;
    try std.testing.expectEqual(PermissionApprovalPromptResult.deny, try pt_res);

    const snap = try stderr_cap.snapshot(alloc);
    defer alloc.free(snap);
    const flushed = snap[len_open..];
    try std.testing.expectEqualStrings("ok\n" ++ ask_tool_call_json.secret_cut_marker ++ "]\n", flushed);
    try std.testing.expect(std.mem.find(u8, snap, "synth-val") == null);
    try std.testing.expect(std.mem.find(u8, snap, "after") == null);
}

test "cli_ask prompt stderr deferral: concurrent writers and prompts never deadlock or interleave" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();

    var prng = std.Random.DefaultPrng.init(0x2027_0102);
    const rng = prng.random();

    for (0..20) |sched| {
        var stdout_cap: TestCapture = .{};
        defer stdout_cap.deinit(alloc);
        var stderr_cap: H.SyncCapture = .{};
        defer stderr_cap.deinit(alloc);
        var prompt_active: std.atomic.Value(bool) = .init(false);
        var interleaved: std.atomic.Value(bool) = .init(false);
        const GuardedCap = struct {
            inner: *H.SyncCapture,
            active: *std.atomic.Value(bool),
            bad: *std.atomic.Value(bool),
            fn write(raw: ?*anyopaque, text: []const u8) !void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (self.active.load(.acquire) and std.mem.find(u8, text, "BG_MARK") != null) {
                    self.bad.store(true, .seq_cst);
                }
                return H.SyncCapture.write(self.inner, text);
            }
        };
        var gcap: GuardedCap = .{ .inner = &stderr_cap, .active = &prompt_active, .bad = &interleaved };
        var gated: H.GatedPrompt = .{ .result = .deny, .honor_cancel = true };
        var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, if (sched % 2 == 0) .raw else .json);
        defer ctx.deinit();
        ctx.deps.stderr_ctx = &gcap;
        ctx.deps.write_stderr = GuardedCap.write;
        try beginPendingToolProgress(&ctx, "c_s", "shell", false);

        var stop_workers: std.atomic.Value(bool) = .init(false);
        var req_cancel: std.atomic.Value(bool) = .init(false);
        var ops: std.atomic.Value(usize) = .init(0);
        const Worker = struct {
            fn run(c: *AskContext, stop: *std.atomic.Value(bool), count: *std.atomic.Value(usize), seed: u64, allow_blocking_line: bool) void {
                var r = std.Random.DefaultPrng.init(seed);
                while (!stop.load(.acquire)) {
                    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "c_s" };
                    if (allow_blocking_line) {
                        writeStderrLine(c, "", "BG_MARK_LINE") catch {};
                        continue;
                    }
                    switch (r.random().uintLessThan(u8, 5)) {
                        0 => onCommandOutputChunk(c, id, .stdout, "BG_MARK\n") catch {},
                        1 => pushCommandOutputComplete(c, id) catch {},
                        2 => _ = resolveShellCutLatch(c, "c_s", "", "plain"),
                        3 => publishPendingToolProgress(c, "c_s", "BG_MARK_PROG") catch {},
                        else => writeCommandStatusLine(c, "c_s", "BG_MARK_STAT") catch {},
                    }
                    _ = count.fetchAdd(1, .release);
                }
            }
            fn waitOps(count: *std.atomic.Value(usize), n: usize) void {
                const start = count.load(.acquire);
                while (count.load(.acquire) -% start < n) std.Thread.yield() catch {};
            }
        };
        const w1 = try std.Thread.spawn(.{}, Worker.run, .{ &ctx, &stop_workers, &ops, rng.int(u64), false });
        const w2 = try std.Thread.spawn(.{}, Worker.run, .{ &ctx, &stop_workers, &ops, rng.int(u64), false });
        const w3 = try std.Thread.spawn(.{}, Worker.run, .{ &ctx, &stop_workers, &ops, rng.int(u64), true });

        // Hold a BridgeAsker prompt open on a thread while another thread finishes and cancels it.
        var asker: BridgeAsker = .{ .ctx = &ctx, .cancel = &req_cancel };
        var b_res: anyerror!permission_request.OwnedPermissionResponse = error.NotRun;
        const bt = try std.Thread.spawn(.{}, struct {
            fn run(a: *BridgeAsker, al: Allocator, out: *anyerror!permission_request.OwnedPermissionResponse, act: *std.atomic.Value(bool)) void {
                out.* = BridgeAsker.request(@ptrCast(a), al, .{ .label = "bridge_act" }, undefined, null, null);
                act.store(false, .release);
            }
        }.run, .{ &asker, alloc, &b_res, &prompt_active });
        try H.waitEvent(&gated.opened);
        prompt_active.store(true, .release);
        Worker.waitOps(&ops, rng.intRangeAtMost(usize, 64, 256));
        prompt_active.store(false, .release);
        req_cancel.store(true, .seq_cst);
        bt.join();
        try std.testing.expectError(error.Cancelled, b_res);

        // Also run a normal approval prompt (or MCP question prompt) under contention.
        if (sched % 2 == 0) {
            gated.opened = .unset;
            gated.release = .unset;
            gated.honor_cancel = false;
            var p_res: anyerror!PermissionApprovalPromptResult = error.NotRun;
            const pt = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "main_act", &p_res });
            try H.waitEvent(&gated.opened);
            prompt_active.store(true, .release);
            Worker.waitOps(&ops, rng.intRangeAtMost(usize, 64, 256));
            prompt_active.store(false, .release);
            gated.release.set(io);
            pt.join();
            _ = try p_res;
        } else {
            const QuickStdin = struct {
                opened: std.Io.Event = .unset,
                go: std.Io.Event = .unset,
                fn readLine(raw: ?*anyopaque, a: Allocator) anyerror![]u8 {
                    const self: *@This() = @ptrCast(@alignCast(raw.?));
                    self.opened.set(io_mod.getIo());
                    self.go.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {};
                    return a.dupe(u8, "ok");
                }
            };
            var qs: QuickStdin = .{};
            ctx.mcp_elicitation_capabilities = .{ .form = true };
            ctx.deps.stdin_ctx = &qs;
            ctx.deps.read_stdin_line = QuickStdin.readLine;
            const entries = [_]types.QuestionBatchEntry{.{ .question = "Stress?", .options = &.{} }};
            var q_res: anyerror!?[][]u8 = error.NotRun;
            const qt = try std.Thread.spawn(.{}, struct {
                fn run(c: *AskContext, a: Allocator, e: []const types.QuestionBatchEntry, out: *anyerror!?[][]u8) void {
                    out.* = askTerminalMcpQuestionAnswers(c, a, e, std.math.maxInt(i64), null);
                }
            }.run, .{ &ctx, alloc, &entries, &q_res });
            try H.waitEvent(&qs.opened);
            prompt_active.store(true, .release);
            Worker.waitOps(&ops, rng.intRangeAtMost(usize, 64, 256));
            prompt_active.store(false, .release);
            qs.go.set(io);
            qt.join();
            if (try q_res) |answers| {
                for (answers) |ans| alloc.free(ans);
                alloc.free(answers);
            }
        }

        stop_workers.store(true, .release);
        w1.join();
        w2.join();
        w3.join();
        try std.testing.expect(!interleaved.load(.seq_cst));
    }
}

test "cli_ask prompt stderr deferral: seeded fuzz preserves deferral, prefix, UTF-8, and bounds" {
    const H = PromptStderrTestHarness;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var prng = std.Random.DefaultPrng.init(0xfeed_babe_2027);
    const rng = prng.random();
    const alphabet = "abc012\n\r\t\x1b[31m\x1b[0m\x00\x07\xc3\xa9\xe2\x82\xac\xff";

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);

    for (0..300) |_| {
        const mode: OutputMode = if (rng.boolean()) .raw else .quiet;
        const outcome: enum { normal, cancel, hup } = switch (rng.uintLessThan(u8, 6)) {
            0 => .cancel,
            1 => .hup,
            else => .normal,
        };
        const raw_len = if (rng.uintLessThan(u8, 10) == 0)
            rng.intRangeAtMost(usize, 60_000, 96_000)
        else
            rng.intRangeAtMost(usize, 1, 512);
        scratch.clearRetainingCapacity();
        try scratch.ensureTotalCapacity(alloc, raw_len);
        for (0..raw_len) |_| scratch.appendAssumeCapacity(alphabet[rng.uintLessThan(usize, alphabet.len)]);
        const data = scratch.items;

        // Reference: filtered output with no prompt open.
        var ref_out: TestCapture = .{};
        defer ref_out.deinit(alloc);
        var ref_err: H.SyncCapture = .{};
        defer ref_err.deinit(alloc);
        var ref_gated: H.GatedPrompt = .{};
        var ref_ctx = H.makeContext(alloc, &ref_out, &ref_err, &ref_gated, mode);
        defer ref_ctx.deinit();
        try onCommandOutputChunk(&ref_ctx, null, .stdout, data);
        const ref_bytes = try ref_err.snapshot(alloc);
        defer alloc.free(ref_bytes);

        // Run with prompt open on one thread and chunked writes on another.
        var stdout_cap: TestCapture = .{};
        defer stdout_cap.deinit(alloc);
        var stderr_cap: H.SyncCapture = .{};
        defer stderr_cap.deinit(alloc);
        var gated: H.GatedPrompt = .{ .result = .deny };
        var ctx = H.makeContext(alloc, &stdout_cap, &stderr_cap, &gated, mode);
        defer ctx.deinit();

        var pt_res: anyerror!PermissionApprovalPromptResult = error.NotRun;
        const pt = try std.Thread.spawn(.{}, H.runPromptThread, .{ &ctx, "fuzz", &pt_res });
        var pt_joined = false;
        defer if (!pt_joined) {
            gated.release.set(io);
            pt.join();
        };
        try H.waitEvent(&gated.opened);
        const len_open = stderr_cap.len();

        const chunk_seed = rng.int(u64);
        const wt = try std.Thread.spawn(.{}, struct {
            fn run(c: *AskContext, bytes: []const u8, seed: u64) void {
                var r = std.Random.DefaultPrng.init(seed);
                var pos: usize = 0;
                while (pos < bytes.len) {
                    const max_step: usize = if (bytes.len > 4096) 1024 else 31;
                    const step = r.random().intRangeAtMost(usize, 1, @min(max_step, bytes.len - pos));
                    onCommandOutputChunk(c, null, .stdout, bytes[pos .. pos + step]) catch return;
                    pos += step;
                }
            }
        }.run, .{ &ctx, data, chunk_seed });
        wt.join();
        try std.testing.expectEqual(len_open, stderr_cap.len());

        switch (outcome) {
            .cancel => ctx.cancelFlag().store(true, .seq_cst),
            .hup => ctx.noteTerminalHangUp(.output),
            .normal => {},
        }
        gated.release.set(io);
        pt.join();
        pt_joined = true;
        _ = pt_res catch {};

        const snap = try stderr_cap.snapshot(alloc);
        defer alloc.free(snap);
        const flushed = snap[len_open..];
        if (outcome != .normal) {
            try std.testing.expectEqual(@as(usize, 0), flushed.len);
        } else {
            try std.testing.expect(flushed.len <= held_command_line_max_bytes);
            try std.testing.expect(std.unicode.utf8ValidateSlice(flushed));
            try std.testing.expect(std.mem.startsWith(u8, ref_bytes, flushed));
            if (ref_bytes.len <= held_command_line_max_bytes) {
                try std.testing.expectEqualStrings(ref_bytes, flushed);
            }
        }
    }
}
