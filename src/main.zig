const std = @import("std");
const agents = @import("core/agents/agents.zig");
const wait = @import("core/wait/wait.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("core/shared/io.zig");
const hooks_host = @import("core/hooks_host/hooks_host.zig");
const self_exe = @import("core/shared/self_exe.zig");
const profile_paths = @import("core/shared/profile_paths.zig");
const terminal_env = @import("core/shared/terminal_env.zig");
const env_settings = @import("core/config/env_settings.zig");
const pgso_inflate = @import("core/shared/pgso_inflate.zig");

comptime {
    if (!build_options.libfx) {
        _ = &pgso_inflate.__pgso_inflate_once;
        _ = &pgso_inflate.__pgso_inflate_once_ro;
    }
}

pub const version = @import("version.zig").version;

/// Panics save a crash record for `/trace`, except in tests, which keep the
/// default handler. Debug and test builds keep formatted safety-panic messages;
/// release builds use static messages with `pc_offset` in the crash record.
pub const panic = if (builtin.is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else if (builtin.optimize == .debug)
    std.debug.FullPanic(crash_panic.handle)
else
    crash_panic.SimplePanic(crash_panic.handle);
/// Zig's segfault handler calls this override. It saves the crash record and then
/// calls Zig's default handler, which prints the signal and its address, adds a
/// stack trace only in builds with debug info, and aborts. Test builds keep that
/// default handler.
pub const debug = struct {
    pub const handleSegfault = if (builtin.is_test) std.debug.defaultHandleSegfault else crash_panic.handleSegfault;
};

const app_lifecycle = @import("core/app/app_lifecycle.zig");
const provider_runtime = @import("core/app/provider_runtime.zig");
const auth_runtime = @import("core/auth/auth_runtime.zig");
const command_auth = if (build_options.libfx) struct {} else @import("core/auth/command_auth.zig");
const api_key_validator = @import("core/auth/api_key_validator.zig");
const oauth_transport = @import("core/auth/oauth_transport.zig");
const js_host_auth = @import("core/auth/js_host_auth.zig");
const js_host_clipboard = @import("core/hosts/js_host_clipboard.zig");
const credentials = @import("core/auth/credentials.zig");
const secret = @import("core/auth/secret.zig");
const model_cache_runtime = @import("core/app/model_cache_runtime.zig");
const personal_shortcut_runtime = @import("core/app/personal_shortcut_runtime.zig");
const usage = @import("usage/usage.zig");
const usage_host = @import("core/app/usage_host.zig");
const credits_lookup = @import("core/gateway/credits_lookup.zig");
const token_pass_check = @import("core/gateway/token_pass_check.zig");
const token_pass_runtime = @import("core/app/token_pass_runtime.zig");
const app_auth_runtime = @import("core/app/app_auth_runtime.zig");
const app_host_config_runtime = @import("core/app/app_host_config_runtime.zig");
const app_entry_runtime = @import("core/app/app_entry_runtime.zig");
const crash_panic = @import("core/app/crash_panic.zig");
const acp_runner = @import("core/cli/acp_runner.zig");
const closer = @import("core/agent/runtime/closer.zig");
const acp_server = @import("acp/server.zig");
const app_input_runtime = @import("core/app/app_input_runtime.zig");
const input_full_transcript_runtime = @import("core/app/input_full_transcript_runtime.zig");
const input_submit_runtime = @import("core/app/input_submit_runtime.zig");
const core_input_runtime = @import("core/input/runtime.zig");
const app_bootstrap_runtime = @import("core/app/app_bootstrap_runtime.zig");
const sandbox_policy = @import("core/runner/runner.zig");
const rex_rename = @import("core/rex_rename/rex_rename.zig");
const app_notification_runtime = @import("core/app/app_notification_runtime.zig");
const app_permission_runtime = @import("core/app/app_permission_runtime.zig");
const app_process_runtime = @import("core/app/app_process_runtime.zig");
const prompt_history_runtime = @import("core/app/prompt_history_runtime.zig");
const app_agent_runtime = @import("core/app/app_agent_runtime.zig");
const skill_loading = @import("core/skills/skill_loading.zig");
const app_render_runtime = @import("core/app/app_render_runtime.zig");
const app_session_runtime = @import("core/app/app_session_runtime.zig");
const app_upgrade_runtime = @import("core/app/app_upgrade_runtime.zig");
const app_worker_runtime = @import("core/app/app_worker_runtime.zig");
const app_agents_runtime = @import("core/app/app_agents_runtime.zig");
const app_monitor_runtime = @import("core/app/app_monitor_runtime.zig");
const render_input = @import("ui/footer/render_input.zig");
const app_profile_runtime = @import("core/app/app_profile_runtime.zig");
const app_theme_runtime = @import("core/app/app_theme_runtime.zig");
const app_instances_runtime = @import("core/app/app_instances_runtime.zig");
const app_control_runtime = @import("core/app/app_control_runtime.zig");
const profiles = @import("core/profiles/profiles.zig");
const app_workspace_runtime = @import("core/app/app_workspace_runtime.zig");
const terminal_clipboard_runtime = @import("core/app/terminal_clipboard_runtime.zig");
const app_callbacks = @import("core/app/app_callbacks.zig");
const app_commands = @import("core/app/app_commands.zig");
const trace_report = @import("core/app/trace_report.zig");
const context_contract = @import("core/workspace/context_contract.zig");
const statusline_identity = @import("core/workspace/statusline_identity.zig");
const agent_steps = @import("core/config/agent_steps.zig");
const config_runtime = @import("core/config/config_runtime.zig");
const model_provider = @import("core/config/model_provider.zig");
const js_host_prompt_history = @import("core/session/js_host_prompt_history.zig");
const model_capabilities = @import("core/config/model_capabilities.zig");
const prompt_policy = @import("core/config/prompt_policy.zig");
const builtin_commands = @import("builtins/commands.zig");
const command_specs = @import("core/slash_commands/command_specs.zig");
const builtin_context = @import("builtins/context.zig");
const builtin_gateway = @import("builtins/gateway.zig");
const builtin_providers = @import("builtins/providers.zig");
const gateway_provider = @import("core/gateway/gateway_provider.zig");
const provider_set = @import("core/gateway/provider_set.zig");
const provider_catalog = @import("core/auth/provider_catalog.zig");
const vercel_model_policy = @import("gateway/vercel_model_policy.zig");
const model_catalog = @import("core/gateway/model_catalog.zig");
const agent_stream_provider = @import("core/agent/stream_provider.zig");
const builtin_hooks = @import("builtins/hooks.zig");
const builtin_mcp = @import("builtins/mcp.zig");
const builtin_modes = @import("builtins/modes.zig");
const builtin_skills = @import("builtins/skills.zig");
const host = @import("core/hosts/host.zig");
const host_runtime_profile = @import("core/hosts/runtime_profile.zig");
const js_host_url_opener = @import("core/hosts/js_host_url_opener.zig");
const js_host_workspace = @import("core/hosts/js_host_workspace.zig");
const host_target = @import("core/hosts/target.zig");
const native_host = @import("core/hosts/native.zig");
const debug_trace = @import("core/shared/debug_trace.zig");
const display_width = @import("core/shared/display_width.zig");
const file_index_mod = @import("core/workspace/file_index.zig");
const mcp_host = @import("core/mcp_host/host.zig");
const mcp_access_policy = @import("core/mcp/access_policy.zig");
const app_mcp_runtime = @import("core/app/app_mcp_runtime.zig");
const app_hook_job_runtime = @import("core/app/app_hook_job_runtime.zig");
const app_trace_job_runtime = @import("core/app/app_trace_job_runtime.zig");
const app_folder_trust_runtime = @import("core/app/app_folder_trust_runtime.zig");
const app_hook_gate_runtime = @import("core/app/app_hook_gate_runtime.zig");
const app_mods_runtime = if (build_options.libfx) struct {} else @import("core/app/app_mods_runtime.zig");
const skill_commands = @import("core/skills/skill_commands.zig");
const skill_runtime = @import("core/skills/skill_runtime.zig");
const cli_surface = @import("core/cli/cli_surface.zig");
const hooks = @import("core/hooks/hooks.zig");
const subagent_domain = @import("core/subagent/domain.zig");
const subagent_execution = @import("core/subagent/execution.zig");
const subagent_reports = @import("core/subagent/reports.zig");
const agent_frame = @import("core/shared/agent_frame.zig");
const subagent_tool_host = @import("core/subagent/tool_host.zig");
const types = @import("core/shared/types.zig");
const text_utils = @import("core/shared/text_utils.zig");
const image_attachments = @import("core/images/image_attachments.zig");
const clipboard_read_mod = @import("core/images/clipboard_read.zig");
const permissions = @import("core/permissions/permissions.zig");
const shell_snapshot = @import("core/terminal/shell_snapshot.zig");
const command_runner = @import("core/execution/command_runner.zig");
const command_admission = @import("core/permissions/command_admission.zig");
const permission_auto_classifier = @import("core/permissions/auto_classifier.zig");
const agent_runtime = @import("core/agent/agent_runtime.zig");
const assistant_presentation = @import("core/agent/assistant_presentation.zig");
const auto_upgrade = @import("core/upgrade/auto_upgrade.zig");
const update_target = @import("core/upgrade/update_target.zig");

const compiled_update_channel = update_target.Channel.parse(build_options.update_channel) orelse
    @compileError("invalid compiled update channel");
const shell_process_provider = @import("tools/shell/process_provider.zig");
const process_provider = @import("core/execution/process_provider.zig");
const terminal_client_runtime = @import("core/terminal/client.zig");
const terminal_native_session = @import("core/terminal/native_session.zig");
const mcp_owner = mcp_host.owner;
const session_runtime = @import("core/session/session.zig");
const session_codec = @import("core/session/session_codec.zig");
const session_child_store = @import("core/session/session_child_store.zig");
const builtin_tools = @import("builtins/tools.zig");
const shell_projection = @import("builtins/shell_projection.zig");
const browser_workspace_tools = @import("builtins/browser_workspace_tools.zig");
const browser_capabilities = @import("core/hosts/browser_capabilities.zig");
const tool_admission = @import("core/tooling/tool_admission.zig");
const tool_projection = @import("core/tooling/tool_projection.zig");
const command_output_content = @import("core/tooling/command_output_content.zig");
const tool_dispatch = @import("core/tooling/tool_dispatch.zig");
const tool_set_contract = @import("core/tooling/tool_set.zig");
const tool_mcp_runtime = @import("core/tooling/tool_mcp_runtime.zig");
const tool_runtime = @import("core/tooling/tool_runtime.zig");
const web_fetch_runtime = @import("core/tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("core/tooling/web_search_runtime.zig");
const worker_runtime = @import("core/agent/worker_runtime.zig");
const continuation = @import("core/continuation/continuation.zig");
const question_prompt = @import("core/agent/question_prompt.zig");
const wait_card = @import("core/agent/wait_card.zig");
const input_completion_runtime = @import("core/app/input_completion_runtime.zig");
const gateway_client = @import("gateway/client.zig");
const http_pool = @import("core/shared/http_pool.zig");
const js_host_stream_provider = @import("gateway/js_host_stream_provider.zig");
const js_host_model_catalog = @import("gateway/js_host_model_catalog.zig");
const url_opener = @import("core/hosts/url_opener.zig");
const event_loop = @import("ui/event_loop.zig");
const loop_timeout = @import("ui/loop_timeout.zig");
const footer_runtime = @import("ui/footer/runtime.zig");
const ui_input = @import("ui/input/runtime.zig");
const input_action = @import("core/input/input_action.zig");
const paste_framing = @import("core/input/paste_framing.zig");
const registered_entities = @import("core/input/registered_entities.zig");
const ui_render = @import("ui/render.zig");
const shell_runtime = @import("ui/shell_runtime.zig");
const cursor_probe = @import("ui/terminal/cursor_probe.zig");
const ui_program_status = @import("ui/terminal/program_status.zig");
const ui_program_resume = @import("ui/terminal/program_resume.zig");
const ui_terminal = @import("ui/terminal/terminal.zig");
const ui_terminal_progress = @import("ui/terminal/terminal_progress.zig");
const rex_rule = @import("core/rex_rule/rex_rule.zig");
const transcript_runtime = @import("ui/transcript/runtime.zig");
const resume_projection = @import("ui/transcript/resume_projection.zig");
const assistant_pacer = @import("ui/assistant/pacer.zig");
const approval_prompt = @import("core/permissions/approval_prompt.zig");
const permission_request = @import("core/permissions/permission_request.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const StreamState = types.StreamState;
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const PermissionMode = types.PermissionMode;
const ReasoningEffort = types.ReasoningEffort;
const ToolPermissionDecision = types.ToolPermissionDecision;
const PermissionGrant = types.PermissionGrant;
const PermissionEngine = permissions.PermissionEngine;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const WorkItem = worker_runtime.WorkItem;
const WorkerRuntime = worker_runtime.WorkerRuntime;
const SessionRuntime = session_runtime.SessionRuntime;
const PromptHistoryRuntime = prompt_history_runtime.PromptHistoryRuntime;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;
const ApprovalScreenState = footer_runtime.ApprovalScreenState;
const QuestionPrompt = question_prompt.QuestionPrompt;
const InputRuntime = core_input_runtime.Runtime;
const TerminalInputRuntime = ui_input.Runtime;
const TerminalState = shell_runtime.TerminalState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ResumeProjection = resume_projection.ResumeProjection;
const RawEnviron = io_mod.RawEnviron;

const footer_rows: u16 = 4;
const resize_debounce_ms: i64 = 100;
const max_transcript_bytes: usize = 256 * 1024;
const default_max_agent_steps: usize = agent_steps.default_max_agent_steps;
const native_gateway_provider = builtin_gateway.provider;
const max_history_turns = agents.max_history_turns;
const max_list_entries: usize = 100;
const max_read_file_bytes: usize = 50 * 1024;
const max_read_file_lines: usize = 400;
const max_read_file_line_len: usize = 2000;
const max_command_output_bytes: usize = 64 * 1024;
const input_escape_timeout_ms: i64 = 30;

const max_prompt_history: usize = 100;

const ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};

fn dupeUniqueSkillBindingsFromTokens(
    alloc: Allocator,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) ![]worker_runtime.SkillBinding {
    if (skill_tokens.len == 0) return &.{};

    var bindings: std.ArrayList(worker_runtime.SkillBinding) = .empty;
    errdefer {
        for (bindings.items) |binding| {
            alloc.free(binding.name);
            alloc.free(binding.path);
        }
        bindings.deinit(alloc);
    }

    for (skill_tokens) |token| {
        if (token.name.len == 0 or token.path.len == 0) continue;
        if (skillBindingPathSeen(bindings.items, token.path)) continue;

        const name_copy = try alloc.dupe(u8, token.name);
        var path_copy: []u8 = &.{};
        var appended = false;
        errdefer if (!appended) {
            alloc.free(name_copy);
            if (path_copy.len > 0) alloc.free(path_copy);
        };

        path_copy = try alloc.dupe(u8, token.path);
        try bindings.append(alloc, .{
            .name = name_copy,
            .path = path_copy,
        });
        appended = true;
    }

    if (bindings.items.len == 0) {
        bindings.deinit(alloc);
        return &.{};
    }
    return try bindings.toOwnedSlice(alloc);
}

fn skillBindingPathSeen(bindings: []const worker_runtime.SkillBinding, path: []const u8) bool {
    for (bindings) |binding| {
        if (std.mem.eql(u8, binding.path, path)) return true;
    }
    return false;
}

fn dupeSkillDisplaySpansFromTokens(
    alloc: Allocator,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) ![]worker_runtime.SkillDisplaySpan {
    if (skill_tokens.len == 0) return &.{};

    var spans: std.ArrayList(worker_runtime.SkillDisplaySpan) = .empty;
    errdefer {
        for (spans.items) |span| {
            alloc.free(span.name);
            alloc.free(span.path);
        }
        spans.deinit(alloc);
    }

    for (skill_tokens) |token| {
        if (token.name.len == 0 or token.path.len == 0) continue;

        const name_copy = try alloc.dupe(u8, token.name);
        var path_copy: []u8 = &.{};
        var appended = false;
        errdefer if (!appended) {
            alloc.free(name_copy);
            if (path_copy.len > 0) alloc.free(path_copy);
        };

        path_copy = try alloc.dupe(u8, token.path);
        try spans.append(alloc, .{
            .raw_start = token.raw_start,
            .raw_end = token.raw_end,
            .name = name_copy,
            .path = path_copy,
            .display_source = token.display_source,
            .owns_trailing_separator = token.owns_trailing_separator,
        });
        appended = true;
    }

    if (spans.items.len == 0) {
        spans.deinit(alloc);
        return &.{};
    }
    return try spans.toOwnedSlice(alloc);
}

fn promptCardSkillTokensFromDisplaySpans(
    alloc: Allocator,
    skill_display_spans: []const worker_runtime.SkillDisplaySpan,
) ![]registered_entities.SkillTokenSpan {
    if (skill_display_spans.len == 0) return &.{};
    const tokens = try alloc.alloc(registered_entities.SkillTokenSpan, skill_display_spans.len);
    errdefer alloc.free(tokens);
    for (skill_display_spans, 0..) |span, i| {
        tokens[i] = .{
            .raw_start = span.raw_start,
            .raw_end = span.raw_end,
            .name = span.name,
            .path = span.path,
            .display_source = span.display_source,
            .owns_trailing_separator = span.owns_trailing_separator,
        };
    }
    return tokens;
}

test "skill submit snapshot keeps display spans exact while agent bindings dedupe" {
    const alloc = std.testing.allocator;
    const tokens = [_]registered_entities.SkillTokenSpan{
        .{
            .raw_start = "raw $review then ".len,
            .raw_end = "raw $review then $review".len,
            .name = "review",
            .path = "/tmp/.codex/skills/review",
        },
        .{
            .raw_start = "raw $review then $review and ".len,
            .raw_end = "raw $review then $review and $review".len,
            .name = "review",
            .path = "/tmp/.codex/skills/review",
        },
    };

    const bindings = try dupeUniqueSkillBindingsFromTokens(alloc, &tokens);
    defer worker_runtime.freeSkillBindings(alloc, bindings);
    const display_spans = try dupeSkillDisplaySpansFromTokens(alloc, &tokens);
    defer worker_runtime.freeSkillDisplaySpans(alloc, display_spans);

    try std.testing.expectEqual(@as(usize, 1), bindings.len);
    try std.testing.expectEqualStrings("review", bindings[0].name);
    try std.testing.expectEqual(@as(usize, 2), display_spans.len);
    try std.testing.expectEqual(tokens[0].raw_start, display_spans[0].raw_start);
    try std.testing.expectEqual(tokens[1].raw_start, display_spans[1].raw_start);
}

var resize_interlock = shell_runtime.ResizeApprovalInterlock{};
const default_context_registry = context_contract.Registry{ .default_provider = builtin_context.provider };
const WorkspaceHostRuntime = if (host_target.is_wasm) js_host_workspace.Runtime else struct {};
const UserHooksSlot = if (host_target.is_wasm) void else ?hooks_host.Runtime;
const selected_host_profile = host_runtime_profile.host;
const app_api_key_validator = if (host_target.is_wasm)
    api_key_validator.unavailable_provider
else
    builtin_gateway.api_key_validator;
const app_oauth_transport = if (selected_host_profile.js_host_auth)
    js_host_auth.oauth_provider
else if (selected_host_profile.native_auth)
    builtin_gateway.oauth_transport_provider
else
    oauth_transport.unavailable_provider;
const app_secret_store = if (host_target.is_wasm)
    host.unavailable_secret_store
else
    native_host.secret_store;
const wasm_skill_root_policy: @import("core/skills/skill_contract.zig").RootPolicy = .{
    .managed_root_source = null,
};
fn currentBuild() update_target.CurrentBuild {
    return .{
        .channel = compiled_update_channel,
        .version = version,
        .revision = build_options.git_commit,
        .build = build_options.build_number,
    };
}

const App = struct {
    pub const app_version = version;
    pub const host_profile = selected_host_profile;
    pub const input_limits = paste_framing.default_input_limits;
    pub const build_update_channel = compiled_update_channel;
    pub const build_revision = build_options.git_commit;
    /// fx's own AI Gateway model, for a resume that picks its model as a new
    /// run does (`config_runtime.settingsModelFor`).
    pub const default_gateway_model = builtin_gateway.default_model;
    const Self = @This();
    const AgentAppRuntime = app_agent_runtime.Runtime(Self);
    const AuthAppRuntime = app_auth_runtime.Runtime(Self);
    const TokenPassCheckRuntime = token_pass_runtime.Runtime(Self);
    const HostConfigAppRuntime = app_host_config_runtime.Runtime(Self);
    const BootstrapAppRuntime = app_bootstrap_runtime.Runtime(Self);
    const ProfileAppRuntime = app_profile_runtime.Runtime(Self);
    const InputAppRuntime = app_input_runtime.Runtime(Self);
    const InputFullTranscriptRuntime = input_full_transcript_runtime.Runtime(Self);
    const InputSubmitRuntime = input_submit_runtime.SubmitRuntime(Self);
    const NotificationAppRuntime = app_notification_runtime.Runtime(
        Self,
        builtin_hooks.notifications.provider(Self),
    );
    const HerdrAppRuntime = builtin_hooks.Runtime(Self);
    const RenderAppRuntime = app_render_runtime.Runtime(Self);
    const SessionAppRuntime = app_session_runtime.Runtime(Self);
    const UpgradeAppRuntime = app_upgrade_runtime.Runtime(Self);
    const WorkerAppRuntime = app_worker_runtime.Runtime(Self);
    const AgentsAppRuntime = app_agents_runtime.Runtime(Self);
    const MonitorAppRuntime = app_monitor_runtime.Runtime(Self);
    const InstancesAppRuntime = app_instances_runtime.Runtime(Self);
    const ControlAppRuntime = app_control_runtime.Runtime(Self);
    const WorkspaceAppRuntime = app_workspace_runtime.Runtime(Self);
    const TerminalClipboardAppRuntime = terminal_clipboard_runtime.Runtime(Self);

    /// Ctrl+V and `/paste` call this where fx cannot read the clipboard itself.
    pub fn requestTerminalClipboardImage(self: *Self) !void {
        if (comptime host_target.is_wasm) {
            return;
        } else {
            try TerminalClipboardAppRuntime.request(self);
        }
    }

    /// Whether the terminal has shown paste-event support, which Ctrl+V needs
    /// before it asks the terminal for an image on local Linux.
    pub fn terminalPasteEventsProven(self: *const Self) bool {
        return self.terminal_input_runtime.pasteEventsProven();
    }

    pub fn contextRegistry(self: *const Self) context_contract.Registry {
        var registry = default_context_registry;
        if (comptime host_profile.js_host_workspace) {
            registry.instruction_files = self.workspace_host.instructionFiles();
        }
        return registry;
    }

    pub fn workspaceHostInfo(self: *const Self) ?*const js_host_workspace.Info {
        if (comptime host_profile.js_host_workspace) return self.workspace_host.info();
        return null;
    }

    pub fn workspaceExecutor(self: *const Self) ?js_host_workspace.Executor {
        if (comptime host_profile.js_host_workspace) return self.workspace_host.executor();
        return null;
    }

    pub fn promptPolicy(_: *const Self, agent: *const agents.Agent) prompt_policy.Policy {
        var policy = builtin_context.prompt_policy;
        if (agent.profile.system_prompt) |system_prompt| policy.system_prompt = system_prompt;
        return policy;
    }

    pub fn slashRegistry(self: *const Self) command_specs.SlashRegistry {
        var registry = builtin_commands.slashRegistry();
        registry.argument_groups = .{ self.mcp.host_completion, self.launch_completion.entries, self.theme_catalog.completions() };
        return registry;
    }

    pub fn skillsCommandProvider(_: *const Self) skill_commands.Provider {
        return builtin_skills.command_provider;
    }

    pub fn urlOpener(_: *const Self) host.UrlOpener {
        return if (comptime host_profile.url_opening)
            url_opener.native_opener
        else if (comptime host_profile.js_host_url_open)
            js_host_url_opener.opener
        else
            host.unavailable_url_opener;
    }

    /// Saves the crash report for `err`. The caller owns the path and frees it
    /// with `app.alloc`; an error means the report was not saved.
    pub fn writeCrashReport(self: *Self, err: anyerror) anyerror!trace_report.SavedCrashReport {
        return trace_report.writeCrashReport(self, err);
    }

    /// The credits lookup of the instance on show, for `/credits`. The Token
    /// Pass check asks AI Gateway's own (`providerCredits(.gateway)`).
    pub fn creditsProvider(self: *const Self) gateway_provider.CreditsProvider {
        return self.providerSet()
            .select(provider_runtime.provider(self))
            .credits orelse gateway_provider.unavailable_credits_provider;
    }

    /// The stream provider of `agent`'s provider. Each instance runs on its
    /// own provider, so this never reads the first instance's.
    pub fn agentStreamProvider(self: *const Self, agent: *const agents.Agent) agent_stream_provider.Provider {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .agent_stream_or_unavailable();
    }

    /// Fixed low-cost model `agent`'s provider uses for session title
    /// generation; null when the provider does not support generated titles.
    pub fn sessionTitleModel(self: *const Self, agent: *const agents.Agent) ?[]const u8 {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .title_model;
    }

    pub fn providerCatalog(self: *Self, provider: model_provider.ProviderId) ?model_catalog.Provider {
        return self.providerSet().select(provider).model_catalog;
    }

    pub fn providerCredits(self: *const Self, provider: model_provider.ProviderId) ?gateway_provider.CreditsProvider {
        return self.providerSet().select(provider).credits;
    }

    pub fn cooperativeTransportPulse(self: *Self, agent: *agents.Agent) !void {
        if (comptime !host_target.is_wasm) return;
        // The turn runs on this stack, so fx exits only once it returns. Each
        // step below can ask to exit, by input or by a command it replays,
        // so the turn stops whichever step asked, as a native exit's
        // `requestShutdown` does.
        defer if (self.should_exit) agent.worker.requestShutdown();
        try self.endHeldTerminalReplies();
        if (try event_loop.pump_ready_input(
            self.terminal,
            &self.should_exit,
            RenderAppRuntime.eventLoopCallbacks(self),
        )) |exit_cause| {
            if (exit_cause == .input_closed) self.should_exit = true;
            return;
        }
        // As the loop's fact collection does: armed gestures expire, a stalled
        // paste ends, and the decoder ends a quiet sequence, such as a lone Esc.
        const input_now_ms = io_mod.milliTimestamp();
        try InputAppRuntime.expireTerminalInputGestures(self, self.screenAgent(), input_now_ms);
        try InputAppRuntime.endStalledContinuation(self, self.screenAgent(), input_now_ms);
        try self.routeTerminalInputIngress(InputAppRuntime.flushQuietTerminalAction(
            self,
            input_now_ms,
            input_escape_timeout_ms,
        ));
        try WorkerAppRuntime.tick(
            self,
            agent,
            app_callbacks.Bindings(App).workerEventHandlers(agent),
        );
        try self.flushRequestedFrame();
    }

    /// The loop's fact collection waits for a cooperative turn to return, so
    /// the turn's pulse ends the waits for terminal replies that it would
    /// end: bytes the theme monitor or the native clear probe held as the
    /// start of a reply, such as a lone Esc, go back to input.
    fn endHeldTerminalReplies(self: *Self) !void {
        self.noteOwnBackground();
        InputAppRuntime.pollThemeMonitor(self, io_mod.milliTimestamp());
        const probe = &self.terminal_input_runtime.native_clear_probe;
        if (probe.active() or probe.awaitingLateResponse()) try self.collectNativeClearProbeFacts();
    }

    pub fn secretStore(self: *const Self) host.SecretStore {
        return self.auth.secret_store;
    }

    pub fn clipboard(_: *const Self) host.Clipboard {
        return if (comptime host_profile.clipboard)
            native_host.clipboard
        else if (comptime host_profile.js_host_clipboard)
            js_host_clipboard.clipboard
        else
            host.unavailable_clipboard;
    }

    /// The title goes through the shell's one tty writer, after any bytes a
    /// busy terminal is still owed (`TranscriptRuntime.writeTerminalTitle`).
    pub fn terminalTitle(self: *const Self) host.TerminalTitle {
        return .{ .context = @constCast(self), .set_fn = setTerminalTitle, .clear_fn = clearTerminalTitle };
    }

    fn setTerminalTitle(context: ?*anyopaque, label: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        var buffer: ui_render.TerminalTitleBuffer = undefined;
        self.shell.writeTerminalTitle(&self.metrics, ui_render.terminalTitleSequence(&buffer, label));
    }

    fn clearTerminalTitle(context: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.shell.writeTerminalTitle(&self.metrics, ui_render.terminal_title_clear_sequence);
    }

    pub fn hasProgramResumeToken() bool {
        return ui_program_resume.keptToken() != null;
    }

    pub fn putProgramResumeToken(environ: *std.process.Environ.Map) !bool {
        return ui_program_resume.putToken(environ);
    }

    pub fn programResumeToken() ?[]const u8 {
        return ui_program_resume.keptToken();
    }

    /// The name the terminal runs to resume: the bare name fx was started with,
    /// else the path of this binary written into `buffer`.
    pub fn programResumeExecutable(buffer: []u8) ?[]const u8 {
        if (ui_program_resume.programName()) |name| return name;
        var fixed = std.heap.FixedBufferAllocator.init(buffer);
        return self_exe.pathForPeerReexec(fixed.allocator()) catch null;
    }

    pub fn writeProgramStatus(self: *Self, report: []const u8) void {
        self.shell.writeProgramStatus(&self.metrics, report);
    }

    pub fn writeTerminalProgress(self: *Self, report: []const u8) void {
        self.shell.writeTerminalProgress(&self.metrics, report);
    }

    pub fn writeProgramResume(self: *Self, report: []const u8) void {
        self.shell.writeProgramResume(&self.metrics, report);
    }

    /// Flushes pending monitor record changes while the session still holds its
    /// writer lock, keeping the record and logs when monitors were active.
    pub fn flushMonitorRecordForSession(self: *Self, agent: *agents.Agent, session_id: []const u8) void {
        if (comptime !host_target.is_wasm) {
            if (self.runsMonitors(agent)) {
                MonitorAppRuntime.flushForClose(self, agent, session_id);
            }
        }
    }

    pub fn clearProgramResume(self: *Self) void {
        SessionAppRuntime.clearProgramResume(self);
    }

    alloc: Allocator,
    /// Where `init` built the app before it returned a copy; zero for an app
    /// built any other way. `rebindAfterInit` checks that no field still
    /// points into that dead local (`checkNoPointerIntoInitLocal`).
    init_address: usize = 0,
    terminal: TerminalState = .{},

    auth: auth_runtime.Runtime = auth_runtime.Runtime.init(
        app_api_key_validator,
        app_oauth_transport,
        app_secret_store,
    ),
    /// Names the Rex session after the main chat's title, in a Rex tab.
    rex_rename: rex_rename.Renamer = .{},
    provider_selection: provider_runtime.Runtime = provider_runtime.Runtime.init(std.heap.c_allocator),
    model_cache: model_cache_runtime.Runtime = model_cache_runtime.Runtime.init(std.heap.c_allocator, builtin_gateway.models_path),
    /// Personal keyboard shortcuts from the profile, reloaded at turn ends.
    personal_shortcuts: personal_shortcut_runtime.State = .{},
    /// Replaced in `init` with the real home directory.
    usage_dashboard: usage.Dashboard = usage.Dashboard.init(std.heap.c_allocator, usage_host.unset),
    /// The `/credits` lookup in flight, if any.
    credits_lookup: credits_lookup.Lookup = .{},
    /// Whether the credential's team has Token Pass: the check that asks.
    token_pass_check: token_pass_check.State = .{},
    workspace_root: []u8 = &.{},
    workspace_identity: statusline_identity.Runtime = .{},
    workspace_host: WorkspaceHostRuntime = .{},
    workspace: app_workspace_runtime.State = .{},
    permission_engine: PermissionEngine = .{},
    permission_state: app_permission_runtime.State = .{},
    agent_step_limit: usize = default_max_agent_steps,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{
        .provider = if (host_profile.web_search) builtin_providers.native.gateway.fx_search else null,
    }),
    web_search_models_path: []const u8 = builtin_gateway.models_path,
    lifecycle_runtime: hooks.Runtime = hooks.Runtime.init(std.heap.c_allocator),
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    /// The user's hooks runtime for this process, or null when hooks are off or on Wasm.
    user_hooks: UserHooksSlot = if (host_target.is_wasm) {} else null,
    notifications: builtin_hooks.notifications.State = .{},
    herdr: builtin_hooks.Client = .{},
    program_status: ui_program_status.Reporter = .{},
    terminal_progress: ui_terminal_progress.Reporter = .{},
    program_resume: ui_program_resume.Reporter = .{},
    rex_rule: rex_rule.Installer = .{},

    prompt_history: PromptHistoryRuntime = .{},
    requested_resume: ?cli_surface.ResumeTarget = null,
    approval_screen: ApprovalScreenState = .{},

    should_exit: bool = false,
    /// The restart the picker's folder question asked for, which the exit runs.
    session_folder_relaunch: ?app_session_runtime.FolderRelaunch = null,
    /// This launch's flags as argv words, for the restart in a session's
    /// folder (`LaunchModifiers.relaunch_args`, D112). Owned.
    launch_args: [][]u8 = &.{},
    /// The permission mode this launch named (`--permission-mode` and its
    /// shortcuts), which wins over a profile's own mode, as `--model` wins
    /// over a profile's model. The folder restart names the mode in use, so
    /// a mode the person narrowed stays narrowed (D112).
    launch_permission_override: ?PermissionMode = null,
    input_runtime: InputRuntime = .{},
    terminal_input_runtime: TerminalInputRuntime = .{},
    control: app_control_runtime.State = .{},
    /// The clipboard image read for /paste and Ctrl+V, off the input loop.
    clipboard_read: clipboard_read_mod.Runtime = .{},
    /// The main conversation's own state.
    main_agent: agents.Agent = .{},
    /// The agent the main loop is working for. Null means main, so `App` can
    /// move by value before the loop starts; a visit to main while a
    /// subagent is on screen points it at `main_agent`. Read only through
    /// `screenAgent`.
    screen_owner: ?*agents.Agent = null,
    /// Every agent the app runs besides the first instance: the other
    /// instances, in launch order, and the subagents, in the order they
    /// started, each marked by its role. Owned by
    /// `app_agents_runtime`.
    child_agents: std.ArrayList(*app_agents_runtime.ChildAgent) = .empty,
    /// The `screen_id` the next agent in `child_agents` gets; 0 is the
    /// first instance's. Owned by `app_agents_runtime`; main loop only, like
    /// the writes to `child_agents`.
    next_screen_id: u64 = 1,
    /// Whether an upgrade's restart waits for the turns to stop (Ctrl+G):
    /// the one fact every agent's worker reads, from when the agent comes to
    /// exist (`AgentsAppRuntime.shareRestartPhase`). Asked and taken back
    /// on the main loop by `app_agents_runtime` (`requestYields`,
    /// `cancelYields`).
    restart_phase: worker_runtime.RestartPhase = .{},
    /// What every instance starts from, and how many startup opens. Owned
    /// by `app_instances_runtime`.
    instances: app_instances_runtime.State = .{},
    /// The subagent on screen, or null while main is. Owned by
    /// `app_agents_runtime.zig`, which moves screens between agents.
    agent_on_screen: ?*app_agents_runtime.ChildAgent = null,
    /// Main's transcript, paced text, and draft while a subagent is on screen.
    main_screen: app_agents_runtime.ScreenSlot = .{},
    /// The subagent whose question main's prompt holds, while main is on
    /// screen. Owned by `app_agents_runtime.zig`.
    question_lender: ?*app_agents_runtime.ChildAgent = null,
    /// The subagent whose approval main's prompt holds, while main is on
    /// screen. Owned by `app_agents_runtime.zig`.
    approval_lender: ?*app_agents_runtime.ChildAgent = null,
    /// The subagent whose wait only the person can continue, while a view
    /// shows it as a card. Owned by `app_agents_runtime.zig`.
    wait_card_lender: ?*app_agents_runtime.ChildAgent = null,
    /// The Enter that answers a card is followed by one more, which must not
    /// submit the draft the card hid. Owned by `app_input_runtime.zig`.
    wait_card_enter_guard: wait_card.EnterGuard = .{},
    /// The agent the open model picker changes, while a view opened it for a
    /// subagent's wait. Owned by `app_agents_runtime.zig`.
    model_choice_target: ?*agents.Agent = null,
    /// How many subagent prompts have been asked, which orders them for the
    /// instance's screen. Owned by `app_agents_runtime.zig`.
    prompt_order: u64 = 0,
    /// Runs the subagent host hands to child agents. Owned by
    /// `app_agents_runtime`.
    child_handoffs: app_agents_runtime.Handoffs = .{},
    shell: TranscriptRuntime = .{},
    /// The sandbox policy for shell commands, loaded at startup when
    /// `experimental.sandbox_execution` is on. Null when it is off, or when the
    /// load ran out of memory. Destroyed at teardown, after the agents.
    sandbox_policy: ?*sandbox_policy.Policy = null,
    /// `experimental.monitor`, read once at startup. While it is off the
    /// monitor tool is not offered, the loop looks at no monitor, and no
    /// record or file of one is kept.
    monitor_enabled: bool = false,
    pacer: assistant_pacer.AssistantPacer = .{},

    terminal_client: terminal_client_runtime.Runtime = .{},

    upgrader: auto_upgrade.AutoUpgrade = .{},
    mcp: app_mcp_runtime.State = .{},
    /// What the last `/trust` listed, for `/trust yes` (app_folder_trust_runtime.zig).
    folder_trust: app_folder_trust_runtime.State = .{},
    /// The `/hook` verbs, run off the UI thread (app_hook_job_runtime.zig).
    hook_job: app_hook_job_runtime.State = .{},
    /// The `/trace` job: git, `ps`, the file write, and the clipboard copy, off the UI thread
    /// (app_trace_job_runtime.zig).
    trace_job: app_trace_job_runtime.State = .{},
    /// A setting change waiting for its ConfigChange hooks (app_hook_gate_runtime.zig).
    hook_gate: app_hook_gate_runtime.State = .{},
    mods: if (build_options.libfx) struct {} else app_mods_runtime.State = .{},
    theme_source: @import("core/themes/themes.zig").Source = .{},
    /// Every theme `/theme` and live mode flips applied, kept until exit
    /// (app_render_runtime.zig `redrawInTheme`).
    applied_themes: @import("core/shared/theme.zig").AppliedThemes = .{},
    /// The profiles `/launch` completes.
    launch_completion: app_profile_runtime.LaunchCompletion = .{},
    /// The themes `/theme` lists and completes.
    theme_catalog: @import("core/themes/themes.zig").Live = .{},
    /// What the live check last saw of the profile's theme.
    theme_sync: app_theme_runtime.State = .{},
    skills: skill_runtime.Runtime = .{},
    file_index: file_index_mod.FileIndex = .{},
    context_enabled: bool = true,
    context_limits: config_runtime.context_limits.Values = .{},
    /// Where built-in tools are offered, from the settings files.
    tool_placement: config_runtime.tool_placement.Overrides = .{},
    /// The built-in tools offered through toolbox, fixed for the process, so
    /// a conversation's tools never change while it runs.
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    fast_mode: bool = false,
    auto_upgrade_enabled: bool = true,
    rex_resume_rule_enabled: bool = true,

    statusline_context: bool = false,
    statusline_session: bool = false,
    /// Resolved `session_titles` preference: generate a model-written session
    /// title from the first prompt of a fresh session.
    session_title_generation: bool = true,
    /// Resolved `rex_session_rename` preference: name the Rex session after
    /// the main chat's title when Rex lets agents rename sessions.
    rex_session_rename_enabled: bool = true,
    /// Resolved `cache_warming` preference: ping a waiting Claude
    /// conversation's prompt cache so it stays alive.
    cache_warming: bool = true,

    metrics: Metrics = .{},
    pub fn screenAgent(self: anytype) @TypeOf(&self.main_agent) {
        agents.assertLoopThread(@returnAddress());
        return self.screen_owner orelse &self.main_agent;
    }

    pub fn anyMenuOrPickerActive(self: *const Self, agent: *const agents.Agent) bool {
        return RenderAppRuntime.anyMenuOrPickerActive(self, agent);
    }

    pub fn init(
        alloc: Allocator,
        launch: *cli_surface.InteractiveLaunch,
        auth_mode: credentials.AuthMode,
    ) !Self {
        var app = Self{
            .alloc = alloc,
            .auth = undefined,
            .usage_dashboard = undefined,
            .input_runtime = undefined,
            .shell = TranscriptRuntime.init(),
            .lifecycle_runtime = hooks.Runtime.init(alloc),
            .terminal_client = terminal_client_runtime.Runtime.init(if (comptime host_target.is_wasm)
                process_provider.unavailable_provider
            else
                shell_process_provider.provider),

            .main_agent = .{ .session_persistence = undefined, .session = undefined },
        };
        auth_runtime.Runtime.initIntoWithMode(
            &app.auth,
            app_api_key_validator,
            app_oauth_transport,
            app_secret_store,
            auth_mode,
        );
        app.usage_dashboard = usage.Dashboard.init(
            std.heap.c_allocator,
            usage_host.host(io_mod.homeDir() orelse ""),
        );
        app_session_runtime.initPersistence(&app.main_agent.session_persistence);
        InputRuntime.initInto(&app.input_runtime);
        SessionRuntime.initInto(&app.main_agent.session, max_history_turns);
        app.main_agent.worker.trace_agent = "main";
        if (comptime host_profile.js_host_workspace) {
            app.workspace_host = js_host_workspace.Runtime.init(alloc) catch |err| blk: {
                if (err != error.WorkspaceUnavailable) {
                    debug_trace.logf("workspace", "js host workspace unavailable err={s}", .{@errorName(err)});
                }
                break :blk .{};
            };
        }
        if (comptime host_profile.js_host_prompt_history) {
            if (js_host_prompt_history.available()) {
                _ = app.prompt_history.initializeWithProvider(
                    app.prompt_history.enabled,
                    js_host_prompt_history.provider,
                );
            }
        }
        app.shell.notebook.max_transcript_bytes = max_transcript_bytes;
        if (launch.requested_resume) |target| {
            app.requested_resume = target;
            launch.requested_resume = null;
        }
        errdefer if (app.requested_resume) |*target| target.deinit(alloc);
        // A copy: a failed init runs again on the same launch.
        app.launch_args = try cli_surface.dupeArgs(alloc, launch.modifiers.relaunch_args);
        errdefer cli_surface.freeArgs(alloc, app.launch_args);
        if (comptime !host_target.is_wasm) {
            try app.control.configure(alloc, launch.modifiers.control_dir, launch.modifiers.control_key_input);
            ControlAppRuntime.adoptHandoffState(&app);
        }
        errdefer app.control.deinit(alloc);
        // The `fx "<prompt>"` prompt is the first instance's.
        app.main_agent.submission.launch_prompt = launch.initial_prompt;
        app.main_agent.submission.launch_prompt_has_session = if (app.requested_resume) |target| target != .pick else true;
        launch.initial_prompt = null;
        errdefer if (app.main_agent.submission.launch_prompt) |prompt| alloc.free(prompt);

        if (launch.modifiers.profile_name) |name| {
            if (comptime host_profile.tools) {
                try ProfileAppRuntime.applyLaunchProfile(&app, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            }
        }
        const launch_profile = &app.main_agent.profile.profile;
        const launch_model = app_profile_runtime.launchModel(
            launch.modifiers.model_override,
            launch.modifiers.provider_override != null,
            config_runtime.modelEnvOverride(),
            launch_profile.model,
        );
        app.init_address = @intFromPtr(&app);
        app.terminal_progress.enabled = ui_terminal_progress.supported();
        try BootstrapAppRuntime.bootstrap(
            &app,
            &app.main_agent,
            footer_rows,
            builtin_gateway.default_model,
            default_max_agent_steps,
            handle_sigwinch,
            .{
                .load_mcp_host = if (comptime host_target.is_wasm) null else builtin_mcp.loadHost,
                .skill_root_policy = if (comptime host_target.is_wasm) wasm_skill_root_policy else builtin_skills.root_policy,
                .terminal_title = app.terminalTitle(),
            },
            .{
                .provider = launch.modifiers.provider_override,
                .model = launch_model,
                .effort = launch.modifiers.effort_override orelse launch_profile.effort,
                .model_from_profile = launch.modifiers.model_override == null and launch_model != null,
                .effort_from_profile = launch.modifiers.effort_override == null and launch_profile.effort != null,
                .fast = launch.modifiers.fast_override,
                .ultrafast = launch.modifiers.ultrafast_override,
                .provider_order = launch.modifiers.provider_order_override,
                .provider_strict = launch.modifiers.provider_strict_override,
                .permission_mode = launch.modifiers.permission_override,
                .upgrade_relaunch = launch.upgrade_relaunch != null,
            },
        );
        errdefer app.deinit();
        app.launch_permission_override = launch.modifiers.permission_override;
        if (launch.modifiers.profile_name != null) try ProfileAppRuntime.applyLaunchMode(&app);
        // The first instance is launched; startup opens the rest once the
        // app has its final address.
        try app.instances.seed.captureProfile(alloc, launch.modifiers.profile_name);
        app.instances.launched = 1;
        app.instances.startup_count = launch.modifiers.instances orelse app_instances_runtime.testHookCount();
        try WorkspaceAppRuntime.applyLaunch(
            &app,
            launch.modifiers.additional_directories,
            launch.modifiers.saved_directories_suppressed,
        );
        if (comptime !host_target.is_wasm) {
            app.provider_selection.ensureGatewayHttpPool();
            if (app.provider_selection.selection().provider == .gateway) {
                if (app.provider_selection.gateway_http_pool) |pool| {
                    pool.warmAsync(gateway_client.resolveChatUrlForWarmup(builtin_gateway.agentChatUrl()));
                }
            }
        }
        app.context_limits.applyCommandLine(launch.modifiers.context_limit_overrides);
        app.toolbox_behind = config_runtime.tool_placement.behindToolbox(app.tool_placement, launch.modifiers.tool_placement_overrides);
        // The launch profile narrowed main's tools before the tools behind
        // toolbox were placed; a tool it lists that now sits there needs
        // toolbox.
        if (launch.modifiers.profile_name != null) {
            if (comptime host_profile.tools) {
                try ProfileAppRuntime.narrowProfileTools(&app, &app.main_agent, builtin_tools.advertisement_set);
            }
        }
        if (comptime host_profile.durable_sessions or host_profile.js_host_sessions) {
            if (app.requested_resume != null) {
                const resumed = if (launch.upgrade_relaunch != null)
                    SessionAppRuntime.resumeRequestedSessionAfterUpgrade(
                        &app,
                        &app.main_agent,
                        app_version,
                        build_update_channel,
                        launch.upgrade_relaunch.?.previous_revision orelse "",
                        build_revision,
                    )
                else
                    SessionAppRuntime.resumeRequestedSession(&app, &app.main_agent);
                const group_restore = resumed catch |err| {
                    // Why a v1 session could not be converted, for the exit message (D61).
                    launch.resume_refusal = SessionAppRuntime.conversionRefusal(&app.main_agent, alloc, err);
                    return err;
                };
                // Resuming brings the session's whole host back:
                // with the startup instances, or once the picker has chosen.
                switch (group_restore) {
                    .at_startup => app.instances.restore_pending = true,
                    .on_pick => app.instances.restore_on_pick = true,
                }
                SessionAppRuntime.syncTerminalTitle(&app, &app.main_agent);
            } else if (launch.upgrade_relaunch) |relaunch| {
                SessionAppRuntime.writeUpgradeNotice(&app, app_version, build_update_channel, relaunch.previous_revision orelse "", build_revision) catch |err|
                    debug_trace.logf("session", "event=upgrade_notice_unavailable err={s}", .{@errorName(err)});
            } else {
                SessionAppRuntime.queueInterruptedTurnHint(&app);
            }
        }
        const env_disabled = env_settings.autoUpgradeEnvOff();
        if (env_disabled or !auto_upgrade.shouldEnableForCurrentExecutable()) {
            app.auto_upgrade_enabled = false;
        }
        if (comptime !host_profile.auto_upgrade) app.auto_upgrade_enabled = false;
        try HostConfigAppRuntime.restore(&app, &app.main_agent, builtin_modes.registry);
        SessionAppRuntime.syncTerminalTitle(&app, &app.main_agent);
        return app;
    }

    pub fn persistAcceptedModel(self: *App, model: []const u8) !void {
        HostConfigAppRuntime.persistModel(self, model);
    }

    pub fn persistAcceptedPermissionMode(self: *App, mode: PermissionMode) !void {
        HostConfigAppRuntime.persistPermissionMode(self, mode);
    }

    pub fn configureNotifications(self: *App, agent: *agents.Agent) !void {
        // Register herdr hooks before NotificationAppRuntime.configure freezes
        // the lifecycle runtime (its call to freeze() is the sole freeze site).
        try HerdrAppRuntime.configure(self, SessionAppRuntime.activeSessionId(agent));
        try NotificationAppRuntime.configure(self);
    }

    pub fn installCooperativePulse(_: *App, agent: *agents.Agent) void {
        app_callbacks.Bindings(App).installCooperativePulse(agent);
    }

    pub fn rebindAfterInit(self: *App, agent: *agents.Agent) void {
        SessionAppRuntime.rebindAfterMove(self, agent);
        // The phase lives in the app, so main's worker can point at it only
        // at the app's final address.
        AgentsAppRuntime.shareRestartPhase(self, agent);
        // The pulse points at main's agent, so it waits for the final address too.
        self.installCooperativePulse(agent);
        self.auth.picker_opening = .{ .context = self, .run = closeComposerMenusForAuthPicker };
        // The bootstrap set the one tty writer on `init`'s local app. Left
        // there, every terminal query, mode, and title would change the
        // queue of a stack frame that is gone.
        if (self.terminal.tty_writer != null) {
            self.terminal.tty_writer = .{ .shell = &self.shell, .metrics = &self.metrics };
        }
        // The WebAssembly terminal runs `/usage` fetches in its event loop,
        // which they pulse through the app while they wait.
        if (comptime host_target.is_wasm) {
            self.usage_dashboard.host = usage_host.cooperativeHost(App, self, self.usage_dashboard.host.home);
        }
        self.checkNoPointerIntoInitLocal();
    }

    /// Debug builds: panics when a word of the app still points into the
    /// local `init` built it in, which is gone once `init` returns. Each such
    /// pointer must be set again in `rebindAfterInit`. The check reads only
    /// the app's own bytes, not memory the app points to.
    fn checkNoPointerIntoInitLocal(self: *const App) void {
        if (comptime builtin.optimize != .debug) return;
        var first: InitLocalPointer = undefined;
        if (self.pointersIntoInitLocal(&first) == 0) return;
        std.debug.panic("app field {s} (+{d}) still points into the app init built, at its {s}; rebind it in rebindAfterInit", .{ appFieldAt(first.offset), first.offset, appFieldAt(first.target) });
    }

    /// A word of the app at `offset` that holds the address of `target`
    /// bytes into the local `init` built the app in.
    const InitLocalPointer = struct { offset: usize, target: usize };

    /// Reads a value by its type for addresses inside the old local's
    /// `old_len` bytes at `old`. It reads each pointer, the pointer of a
    /// slice, the payload of a non-null optional and of an error union that
    /// holds no error, the active payload of a tagged union, each element of
    /// an array, and each field of a struct. Padding and data such as an
    /// integer are never read, so stale stack bytes in them cannot count
    /// (FXC-3333). Where the type cannot say which bytes are a live pointer,
    /// in an untagged or extern union, a packed struct or union, a vector of
    /// pointers, or an array of bytes or words, it reads every aligned word,
    /// as the old check read the whole app.
    const InitLocalScan = struct {
        base: usize,
        old: usize,
        old_len: usize,
        first: ?*InitLocalPointer,
        found: usize = 0,

        fn address(scan: *InitLocalScan, at: usize, word: usize) void {
            if (word < scan.old or word >= scan.old + scan.old_len) return;
            if (scan.found == 0) if (scan.first) |out| {
                out.* = .{ .offset = at - scan.base, .target = word - scan.old };
            };
            scan.found += 1;
        }

        fn everyWord(scan: *InitLocalScan, bytes: []const u8) void {
            const end = @intFromPtr(bytes.ptr) + bytes.len;
            var at = std.mem.alignForward(usize, @intFromPtr(bytes.ptr), @alignOf(usize));
            while (at + @sizeOf(usize) <= end) : (at += @sizeOf(usize)) {
                scan.address(at, @as(*const usize, @ptrFromInt(at)).*);
            }
        }

        fn value(scan: *InitLocalScan, comptime T: type, v: *const T) void {
            if (comptime !mayHoldPointer(T)) return;
            switch (@typeInfo(T)) {
                .pointer => |info| {
                    const word = if (info.size == .slice) @intFromPtr(v.ptr) else @intFromPtr(v.*);
                    scan.address(@intFromPtr(v), word);
                },
                .optional => |info| if (v.*) |*payload| scan.value(info.child, payload),
                .error_union => |info| if (v.*) |*payload| scan.value(info.payload, payload) else |_| {},
                .array => |info| {
                    if (comptime isRawWords(info.child)) return scan.everyWord(std.mem.asBytes(v));
                    for (v) |*item| scan.value(info.child, item);
                },
                .@"struct" => |info| {
                    if (info.layout == .@"packed") return scan.everyWord(std.mem.asBytes(v));
                    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                        if (attrs.@"comptime") continue;
                        scan.value(Field, &@field(v.*, name));
                    }
                },
                .@"union" => |info| {
                    const Tag = info.tag_type orelse return scan.everyWord(std.mem.asBytes(v));
                    const active: Tag = v.*;
                    inline for (info.field_names, info.field_types) |name, Field| {
                        if (active == @field(Tag, name)) scan.value(Field, &@field(v.*, name));
                    }
                },
                .vector => scan.everyWord(std.mem.asBytes(v)),
                else => {},
            }
        }

        fn mayHoldPointer(comptime T: type) bool {
            @setEvalBranchQuota(100_000);
            if (@sizeOf(T) < @sizeOf(usize)) return false;
            return switch (@typeInfo(T)) {
                .pointer => true,
                .optional => |info| mayHoldPointer(info.child),
                .error_union => |info| mayHoldPointer(info.payload),
                .array => |info| isRawWords(info.child) or mayHoldPointer(info.child),
                .vector => |info| @typeInfo(info.child) == .pointer,
                inline .@"struct", .@"union" => |info| inline for (info.field_types) |Field| {
                    if (mayHoldPointer(Field)) break true;
                } else false,
                else => false,
            };
        }

        fn isRawWords(comptime T: type) bool {
            return T == u8 or T == usize;
        }
    };

    /// How many pointers of the app hold an address inside the local `init`
    /// built it in; `first`, when given, gets the first of them.
    fn pointersIntoInitLocal(self: *const App, first: ?*InitLocalPointer) usize {
        const old = self.init_address;
        if (old == 0 or old == @intFromPtr(self)) return 0;
        var scan: InitLocalScan = .{ .base = @intFromPtr(self), .old = old, .old_len = @sizeOf(App), .first = first };
        scan.value(App, self);
        return scan.found;
    }

    fn appFieldAt(offset: usize) []const u8 {
        const info = @typeInfo(App).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const start = @offsetOf(App, name);
            if (offset >= start and offset < start + @sizeOf(Field)) return name;
        }
        return "(padding)";
    }

    pub fn setNotificationPreferences(
        self: *App,
        turn_end: bool,
        attention_required: bool,
        max: bool,
    ) void {
        NotificationAppRuntime.setPreferences(self, .{
            .turn_end = turn_end,
            .attention_required = attention_required,
            .max = max,
        });
    }

    /// Applies a `theme` setting value now; see `applyThemeSetting` in
    /// app_render_runtime.zig.
    pub fn applyThemeSetting(self: *App, value: ?[]const u8) !bool {
        return RenderAppRuntime.applyThemeSetting(self, value);
    }

    pub fn notificationPreferences(self: *const App) app_notification_runtime.Preferences {
        return NotificationAppRuntime.preferences(self);
    }

    pub fn soundMaxEnabled(self: *const App) bool {
        return NotificationAppRuntime.maxEnabled(self);
    }

    pub fn queueNotification(
        self: *App,
        notification: app_notification_runtime.Notification,
    ) void {
        NotificationAppRuntime.queue(self, notification);
    }

    /// Plays turn-end cues once the reply is shown and the work on screen is done.
    fn releaseHeldNotifications(self: *App) void {
        NotificationAppRuntime.presentationFinished(self);
    }

    pub fn flushNotifications(self: *App) void {
        NotificationAppRuntime.flush(self);
    }

    pub fn playStartupSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .bloom);
    }

    pub fn playCancelSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .press);
    }

    pub fn playInteractionSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .click);
    }

    pub fn playInputClearedSound(self: *App) void {
        NotificationAppRuntime.playMaxCue(self, .release);
    }

    pub fn playSlashMenuSound(self: *App) void {
        NotificationAppRuntime.playMaxCue(self, .toggle);
    }

    /// What the busiest open agent is doing, for herdr's pane state.
    pub fn agentsBusiest(self: *App) app_agents_runtime.Busiest {
        return AgentsAppRuntime.busiest(self);
    }

    /// Whether any agent's turn began or went on since the last call.
    pub fn agentsBeganWork(self: *App) bool {
        return AgentsAppRuntime.takeBeganWork(self);
    }

    /// An agent other than the one on screen that waits for the user, which
    /// an upgrade's restart must not stop. Its name may use `buf`.
    pub fn needsUserElsewhere(self: *App, buf: []u8) ?app_agents_runtime.BusyAgent {
        return AgentsAppRuntime.needsUserElsewhere(self, buf);
    }

    pub fn queuedWorkElsewhere(self: *App, buf: []u8) ?[]const u8 {
        return AgentsAppRuntime.queuedWorkElsewhere(self, buf);
    }

    /// Asks the running turns of every agent to stop at their next step
    /// boundary, for an upgrade's restart, an agent that comes to exist
    /// while the restart waits too (`AgentsAppRuntime.requestYields`).
    pub fn requestTurnYields(self: *App) void {
        AgentsAppRuntime.requestYields(self);
    }

    /// Lets the turns held for an upgrade's restart return.
    pub fn releaseTurnYields(self: *App) void {
        AgentsAppRuntime.releaseYields(self);
    }

    /// Takes back `requestTurnYields` when the upgrade's restart is cancelled.
    pub fn cancelTurnYields(self: *App) void {
        AgentsAppRuntime.cancelYields(self);
    }

    /// Whether a turn runs that the restart has not already held at its step boundary.
    pub fn anyTurnUnheld(self: *App) bool {
        return AgentsAppRuntime.anyTurnUnheld(self);
    }

    /// Whether any agent's turn still runs, which an upgrade's restart waits for.
    pub fn anyTurnRunning(self: *App) bool {
        return AgentsAppRuntime.anyTurnRunning(self);
    }

    pub fn screenSubagentsWorking(self: *App) bool {
        return AgentsAppRuntime.screenSubagentsWorking(self);
    }

    pub fn screenWorkGoing(self: *App) bool {
        return AgentsAppRuntime.screenWorkGoing(self);
    }

    /// Logs the queued work fx drops as it exits for an upgrade's restart.
    pub fn logHeldWorkForRestart(self: *App) void {
        AgentsAppRuntime.logHeldWork(self);
    }

    /// `agent`'s turn needs the user: an approval or a question.
    pub fn dispatchAttentionRequired(
        self: *App,
        agent: *agents.Agent,
        turn_id: u64,
        kind: hooks.AttentionKind,
    ) void {
        NotificationAppRuntime.dispatchAttentionRequired(self, SessionAppRuntime.activeSessionId(agent), turn_id, kind);
    }

    /// Must be called after init() returns so the AutoUpgrade thread
    /// captures a pointer to the final App location (not a temporary).
    pub fn startAutoUpgrade(self: *App) void {
        if (self.auto_upgrade_enabled) {
            self.upgrader.start(self.alloc, currentBuild());
        }
    }

    pub fn applyReadyUpgradeShortcut(self: *App, agent: *agents.Agent) !void {
        try UpgradeAppRuntime.applyReadyUpgrade(self, agent);
    }

    pub fn prepareResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.prepareResumeHandoff(agent);
    }

    pub fn requestUpgradeRelaunch(
        self: *App,
        executable_path: []const u8,
    ) !void {
        try self.upgrader.requestRelaunch(executable_path);
    }

    pub fn requestResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) void {
        SessionAppRuntime.requestUpgradeResumeHandoff(agent);
    }

    pub fn cancelResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) void {
        SessionAppRuntime.cancelUpgradeResumeHandoff(agent);
    }

    pub fn takeUpgradeRelaunchRequest(
        self: *App,
    ) ?auto_upgrade.RelaunchRequest {
        return UpgradeAppRuntime.takeRelaunchForExit(self);
    }

    /// Reads `--control-key-fd` once, before the app starts: a start can run
    /// twice, and the fd is closed after the read.
    pub fn readControlKeyInput(alloc: std.mem.Allocator, modifiers: *cli_surface.LaunchModifiers) !void {
        if (comptime host_target.is_wasm) return;
        const fd = modifiers.control_key_fd orelse return;
        if (modifiers.control_key_input != null) return;
        modifiers.control_key_input = try app_control_runtime.readKeyInputAtStartup(alloc, fd);
    }

    /// The control dir's handoff to the fx an upgrade relaunch starts.
    pub fn takeControlHandoff(self: *App) app_control_runtime.HandoffResult {
        if (comptime host_target.is_wasm) return .off;
        return ControlAppRuntime.prepareHandoff(self);
    }

    pub fn takeSessionFolderRelaunch(self: *App) ?app_session_runtime.FolderRelaunch {
        const relaunch = self.session_folder_relaunch;
        self.session_folder_relaunch = null;
        return relaunch;
    }

    /// Native interactive exit. Runs only the work whose effects outlive the
    /// process: restoring the terminal, persisting the session, finishing
    /// durable credential saves, and terminating child processes. Memory and
    /// threads that hold no durable state are left for process exit, so a
    /// thread blocked on the network or a disk scan cannot hold the prompt.
    /// The caller must end the process without further teardown; the returned
    /// handoff is owned by the caller.
    pub fn shutdownForProcessExit(self: *App) app_session_runtime.ShutdownOutcome {
        // The process ends here, so every session closed below reports exit, whatever brought it here. A hangup
        // closes without setting should_exit, and its SessionEnd hooks would otherwise run as a switch.
        self.should_exit = true;
        // Shutdown is main's own; its subagents stop in stopChildren and
        // shutdownChildren. Main is named here, not found as the agent on
        // screen, so quitting from a subagent's screen stops main.
        const main_agent = &self.main_agent;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
        // First, so a /trace job whose git ends during the stages below writes no file; `trace_job_wait` waits for it
        // within the exit's deadline.
        self.trace_job.cancel();
        // First too, so an MCP reload changes no host from here on; `mcp_children_terminate` awaits it.
        self.mcp.cancelReload();
        // Failed startups (no TTY, too small) never earn a shutdown report.
        const was_interactive = self.holdsTerminal();
        // One deadline bounds the whole exit. Each wait below ends by its
        // handover, and past it the closer cuts the exit: it saves and stops,
        // and the turn this exit did not finish stays open for the next
        // launch (`closer.beginExit`, `tests/tla/tui_close/TuiClose.tla`
        // KeyExit, ExitWithinBudget, SessionResumable). Nothing below joins a
        // thread that can wait past it, and nothing is freed: the process
        // ends next.
        app_lifecycle.beginExit();
        // A cut from here on, also one while the terminal is given back,
        // ends with this line.
        keepCutResumeLine(main_agent);
        // Counted now, so every end of the exit, a cut too, says how many
        // prompts had not started (R3.8). No worker takes them from here on:
        // only the event loop, which the exit ended, sends a waiting prompt.
        const unsent_prompts = InputSubmitRuntime.discardSubmissions(self, main_agent, "shutdown") +
            AgentsAppRuntime.discardChildSubmissions(self);
        app_lifecycle.noteExitUnsentPrompts(unsent_prompts);
        const handover_ms = closer.exitHandoverMs() orelse io_mod.awakeMilliTimestamp();
        if (comptime !host_target.is_wasm) {
            if (self.user_hooks) |*rt| rt.setExitDeadline(handover_ms);
        }
        // Hand the terminal back first; nothing below renders. Keep close
        // handlers installed until the exit's own save and stop
        // (`TuiClose.tla` CloseSavesRequest).
        self.releaseTerminalTraced(&shutdown_trace);
        app_lifecycle.noteTerminalGivenBack();
        defer app_lifecycle.uninstallAbnormalExitHandlers();

        shutdown_trace.begin("background_stops");
        // Exit never waits, not even for a sign-in refresh, which is never cut
        // off: a preparation or prompt refresh still running ends with the
        // process.
        self.auth.leaveProviderPreparationForExit();
        self.auth.leavePromptRefreshesForExit();
        // Client.deinit releases the herdr pane (clear agent + label) when enabled.
        self.herdr.deinit();
        self.stopStream(main_agent);
        main_agent.worker.requestShutdown();
        SessionAppRuntime.requestPersistenceShutdown(main_agent);
        self.upgrader.stopForProcessExit();
        self.rex_rule.stopForProcessExit();
        self.rex_rename.stopForProcessExit();
        self.file_index.requestStop();
        WorkspaceAppRuntime.requestStop(self);
        // Its commands' requests stop waiting for this thread first, so the stop below never waits on them.
        main_agent.mcp_call.end();
        main_agent.managed_executions.terminateForProcessExit();
        // Kills an osascript still exporting the clipboard and joins its worker.
        self.clipboard_read.deinit(self.alloc);
        ControlAppRuntime.deinit(self);
        shutdown_trace.begin("terminals_end");
        // Terminals belong to this process and end with it, with no prompt.
        // Subagents share this client, so theirs end here too. Ending them
        // also releases a worker waiting on one.
        self.terminal_client.closeOwnedTerminals();
        shutdown_trace.begin("children_stop");
        // Main's worker can be waiting on a subagent call. A child or main's
        // worker that does not end by the handover leaves its turn to the
        // closer's save: nothing below may write the sessions they still use.
        if (!AgentsAppRuntime.stopChildrenForExit(self, handover_ms)) return self.cutProcessExit(&shutdown_trace);

        shutdown_trace.begin("worker_join");
        // The worker mutates session state, so it stops before persistence.
        if (!main_agent.waitWorkerEnded(io_mod.getIo(), handover_ms)) return self.cutProcessExit(&shutdown_trace);
        shutdown_trace.begin("finished_prompts_settle");
        WorkerAppRuntime.settleFinishedPromptsForShutdown(self, main_agent) catch |err| {
            SessionAppRuntime.recordShutdownFailure(main_agent, err);
        };
        // Cancel a /usage or /credits fetch in flight before shutdown continues.
        self.usage_dashboard.deinit();
        self.credits_lookup.leaveForExit();
        // The Token Pass check never renews a sign-in, so stopping it
        // returns at once.
        self.token_pass_check.deinit();
        InputSubmitRuntime.discardLaunchPrompt(self, "shutdown");
        // Process exit skips the model cache's deinit, so a waiting
        // `/model <name>` is dropped and traced here.
        self.model_cache.dropHeldModelQuery("shutdown");
        // Quitting from a subagent's screen resumes its instance.
        AgentsAppRuntime.liftResumeIntent(self);
        shutdown_trace.begin("children_close");
        // Children close first: they borrow main's session store.
        AgentsAppRuntime.shutdownChildren(self);
        shutdown_trace.begin("session_close");
        // The resume command is the first instance's, or the launched
        // instance's the user quit from, which its teardown kept.
        const resume_handoff = SessionAppRuntime.finalizePersistenceWithResumeHandoff(self, main_agent) orelse
            self.instances.takeExitHandoff();
        const shutdown_failure = main_agent.session_persistence.shutdown_failure;
        // These delete image snapshots and log discarded drafts.
        main_agent.worker.deinit(std.heap.c_allocator);
        self.clearPendingImages(main_agent);
        shutdown_trace.begin("transcript_loads_stop");
        // Full-detail loads read saved results through the session store,
        // so their threads end before it closes.
        self.shell.stopBackgroundLoads();
        shutdown_trace.begin("persistence_finalize");
        SessionAppRuntime.deinitPersistenceForProcessExit(self, main_agent);
        main_agent.question_prompt.deinit(self.alloc);

        shutdown_trace.begin("credentials_save");
        // An API key save and the sign-out revocations in flight get until
        // the handover.
        self.auth.waitForExit(self.alloc, handover_ms);
        shutdown_trace.begin("hook_job_join");
        self.hook_gate.deinit();
        if (comptime !host_target.is_wasm) {
            // The check above holds the hook runtime, so the runtime ends after it. Its deinit ends the SessionEnd
            // hooks of the sessions still open, within the exit's deadline, and stops the hook processes still
            // running, such as a SessionEnd hook from /new (R3.9).
            if (self.user_hooks) |*rt| rt.deinit();
            self.user_hooks = null;
        }
        self.hook_job.deinit();
        // The `/trace` job that its cancel above did not end gets until the
        // handover, then is left: its git and `ps` stop with every other
        // child below, and the close latch holds its write.
        shutdown_trace.begin("trace_job_wait");
        self.trace_job.leaveForExit(handover_ms);
        // No turn runs now, so nothing reads the named theme: the resume line
        // the exit prints next takes fx's own dim style.
        RenderAppRuntime.releaseAppliedThemes(self);
        // The MCP host signals its servers and waits for none
        // (`tests/tla/mcp_host/HostLifecycle.tla` Quit). The save and stop
        // below gives them a moment to end on their own, then kills any that
        // is left (`closer.stopEveryChild`).
        shutdown_trace.begin("mcp_servers_signal");
        self.mcp.deinitForProcessExit();
        // The `/mods` jobs' commands and every other child stop here by how
        // each stops (`process_group.stopEvery`).
        shutdown_trace.begin("save_and_stop");
        _ = closer.finishExit();
        if (was_interactive) app_lifecycle.writeLastShutdownReport(self.alloc, &shutdown_trace);
        return .{ .handoff = resume_handoff, .failure = shutdown_failure, .unsent_prompts = unsent_prompts };
    }

    pub fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
        return ui_render.formatResumeHandoff(buffer, session_id);
    }

    /// Full teardown for hosts that keep running after the shell ends, such as
    /// the cooperative host. Native interactive exit uses
    /// `shutdownForProcessExit`.
    pub fn deinit(self: *App) void {
        // Shutdown is main's own; its subagents stop in stopChildren and
        // shutdownChildren. Main is named here, not found as the agent on
        // screen, so quitting from a subagent's screen stops main.
        const main_agent = &self.main_agent;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
        // First, so a /trace job whose git ends during the stages below writes no file; `trace_job_join` awaits it.
        self.trace_job.cancel();
        // First too, so an MCP reload changes no host from here on; the MCP stop awaits it.
        self.mcp.cancelReload();
        // Only real interactive sessions earn a shutdown report; failed
        // startups (no TTY, too small) reach deinit through errdefer and must
        // not write to the profile directory.
        const was_interactive = self.holdsTerminal();
        shutdown_trace.begin("stream_stop");
        self.auth.stopProviderPreparation();
        // Client.deinit releases the herdr pane (clear agent + label) when enabled.
        self.herdr.deinit();
        self.stopStream(main_agent);

        shutdown_trace.begin("background_stops");
        main_agent.worker.requestShutdown();
        SessionAppRuntime.requestPersistenceShutdown(main_agent);
        // Its commands' requests stop waiting for this thread first, so the stop below never waits on them.
        main_agent.mcp_call.end();
        main_agent.managed_executions.shutdown();
        self.terminal_client.closeOwnedTerminals();
        self.upgrader.stop();
        self.rex_rule.deinit();
        self.rex_rename.deinit();
        self.file_index.requestStop();
        WorkspaceAppRuntime.requestStop(self);

        if (self.holdsTerminal()) shutdown_trace.begin("terminal_release");
        self.releaseTerminal();
        shutdown_trace.begin("children_stop");
        // Main's worker can be waiting on a subagent call.
        AgentsAppRuntime.stopChildren(self, .cooperative);
        shutdown_trace.begin("worker_join");
        if (main_agent.worker_thread) |thread| thread.join();
        shutdown_trace.begin("cache_warmer_close");
        // No agent turn can arm the warmer now, and its pings must stop
        // before the providers they use are released below. Each other
        // agent's session closed its own warmer with it.
        main_agent.session.closeCacheWarmer();
        shutdown_trace.begin("finished_prompts_settle");
        WorkerAppRuntime.settleFinishedPromptsForShutdown(self, main_agent) catch |err| {
            SessionAppRuntime.recordShutdownFailure(main_agent, err);
        };
        shutdown_trace.begin("background_runtimes_end");
        self.terminal_client.deinit();
        main_agent.managed_executions.deinit();
        main_agent.monitors.deinit();
        self.clipboard_read.deinit(self.alloc);
        ControlAppRuntime.deinit(self);
        self.model_cache.deinit();
        self.usage_dashboard.deinit();
        self.credits_lookup.deinit();
        self.token_pass_check.deinit();
        _ = InputSubmitRuntime.discardSubmissions(self, main_agent, "shutdown");
        // Before the children close, as process exit does: a child its slot thread keeps is closed but never
        // freed, and its prompts and their image snapshots go here (R3.9).
        _ = AgentsAppRuntime.discardChildSubmissions(self);
        InputSubmitRuntime.discardLaunchPrompt(self, "shutdown");
        shutdown_trace.begin("children_close");
        // Children close first: they borrow main's session store.
        AgentsAppRuntime.shutdownChildren(self);
        shutdown_trace.begin("session_close");
        SessionAppRuntime.finalizePersistence(self, main_agent);
        main_agent.worker.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        self.prompt_history.deinit(self.alloc);
        self.clearPendingImages(main_agent);
        main_agent.pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        shutdown_trace.begin("transcript_loads_stop");
        self.shell.deinit(self.alloc);
        AgentsAppRuntime.deinitChildren(self);
        // Every agent and worker that could place a command has ended, so the policy can go.
        if (self.sandbox_policy) |loaded| loaded.destroy();
        self.sandbox_policy = null;
        self.instances.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        main_agent.session_title.deinit(self.alloc);
        shutdown_trace.begin("persistence_finalize");
        SessionAppRuntime.deinitPersistence(self, main_agent);
        self.provider_selection.deinit();
        if (self.requested_resume) |*target| {
            target.deinit(self.alloc);
            self.requested_resume = null;
        }
        if (self.session_folder_relaunch) |*relaunch| relaunch.deinit(self.alloc);
        self.session_folder_relaunch = null;
        cli_surface.freeArgs(self.alloc, self.launch_args);
        self.launch_args = &.{};
        main_agent.session.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        app_permission_runtime.Runtime(App).deinitSessionGrants(self, main_agent);
        main_agent.approval_prompt.deinit(self.alloc);
        main_agent.question_prompt.deinit(self.alloc);

        main_agent.change_tracker.deinit(std.heap.c_allocator);
        for (main_agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
        main_agent.diff_entries.deinit(std.heap.c_allocator);
        shutdown_trace.begin("hook_job_join");
        self.hook_job.deinit();
        shutdown_trace.begin("trace_job_join");
        self.trace_job.deinit();
        shutdown_trace.begin("folder_trust_stop");
        self.folder_trust.deinit();
        shutdown_trace.begin("mcp_children_terminate");
        self.mcp.deinit();
        if (comptime !build_options.libfx) {
            // It waits up to 2 s for the `/mods` jobs that run on their own threads, such as a git fetch, to
            // stop. Mod MCP servers stop in the MCP step above.
            shutdown_trace.begin("mods_stop");
            self.mods.deinit();
            self.theme_source.deinit(self.alloc);
        }
        RenderAppRuntime.releaseAppliedThemes(self);
        self.launch_completion.deinit();
        self.theme_catalog.deinit(self.alloc);
        self.skills.deinit(std.heap.c_allocator);
        main_agent.context_snapshot.deinit(self.alloc);
        self.main_agent.profile.deinit();
        shutdown_trace.begin("file_index_join");
        self.file_index.deinit(std.heap.c_allocator);
        shutdown_trace.begin("hook_runtimes_stop");
        self.lifecycle_runtime.deinit();
        if (comptime !host_target.is_wasm) {
            // The check holds the hook runtime, so it ends first (cancel, then join).
            self.hook_gate.deinit();
            if (self.user_hooks) |*rt| rt.deinit();
        }

        shutdown_trace.begin("credentials_save");
        self.auth.deinit(self.alloc);
        // It joins the directory completion thread.
        shutdown_trace.begin("workspace_stop");
        WorkspaceAppRuntime.deinit(self);
        self.workspace_identity.deinit(self.alloc);
        if (self.workspace_root.len > 0) self.alloc.free(self.workspace_root);
        if (was_interactive) app_lifecycle.writeLastShutdownReport(self.alloc, &shutdown_trace);
    }

    /// Ends fx as a closed window while any agent's turn runs: main's,
    /// another instance's, or a subagent's (`app_lifecycle.closeOnHangup`);
    /// returns when no turn is running. A closed window writes no trace: the
    /// `/trace` job stops before its write, and the shutdown awaits it. An
    /// MCP reload stops too and changes no host.
    pub fn closeOnHangup(self: *App) void {
        self.trace_job.cancel();
        self.mcp.cancelReload();
        app_lifecycle.closeOnHangup(AgentsAppRuntime.anyTurnProcessing(self));
    }

    /// Whether fx still holds the terminal: its raw mode or its signal handlers, which a release gives back.
    fn holdsTerminal(self: *const App) bool {
        return self.terminal.raw_enabled or self.terminal.signal_handler_installed;
    }

    pub fn releaseTerminal(self: *App) void {
        if (!self.holdsTerminal()) return;
        app_lifecycle.shutdownInteractiveShell(
            &self.terminal,
            &self.shell,
            &self.metrics,
            self.terminalTitle(),
        );
    }

    /// Keeps the resume line a cut of the exit writes: main's saved
    /// session's, as its own close would name, in fx's own theme, as the exit
    /// prints it once it released a named one (`releaseAppliedThemes`).
    fn keepCutResumeLine(agent: *agents.Agent) void {
        var buffer: [512]u8 = undefined;
        const id = SessionAppRuntime.exitResumeSessionId(agent) orelse return;
        app_lifecycle.keepExitResumeLine(ui_render.formatOwnResumeHandoff(&buffer, id) catch return);
    }

    /// A wait of the exit ran out at its handover: the closer cuts the exit
    /// now, as at its deadline, and ends fx (`closer.cutExit`).
    fn cutProcessExit(self: *App, shutdown_trace: *app_lifecycle.ShutdownStageTrace) app_session_runtime.ShutdownOutcome {
        _ = self;
        shutdown_trace.begin("exit_cut");
        closer.cutExit();
        return .{};
    }

    /// Process exit's first step: hands the terminal back, and names the step in the trace before it can wait.
    /// A terminal an error path already gave back leaves nothing to wait for, so no second begin is written.
    fn releaseTerminalTraced(self: *App, shutdown_trace: *app_lifecycle.ShutdownStageTrace) void {
        if (self.holdsTerminal()) shutdown_trace.begin("terminal_release");
        self.releaseTerminalForProcessExit();
    }

    pub fn releaseTerminalForProcessExit(self: *App) void {
        if (!self.holdsTerminal()) return;
        app_lifecycle.shutdownInteractiveShellForProcessExit(
            &self.terminal,
            &self.shell,
            &self.metrics,
            self.terminalTitle(),
        );
    }

    pub fn flushBeforeBlockingExternalWork(self: *App) !void {
        try self.flushRequestedFrame();
    }

    pub fn suspendToJobControl(self: *App) !void {
        try self.flushBeforeBlockingExternalWork();
        // Suspending clears fx's terminal title and status records; report
        // them again on resume.
        self.terminalTitle().clear();
        defer SessionAppRuntime.syncTerminalTitle(self, agents.screenAgentOf(self));
        defer self.terminal_progress.invalidate();
        defer self.program_status.invalidate();
        defer AgentsAppRuntime.invalidateSubagentStatus(self);
        try SessionAppRuntime.suspendToJobControl(self, footer_rows);
        // The suspend restore turned theme notifications off, and the theme
        // may have changed while fx was stopped.
        self.terminal_input_runtime.terminal_theme_monitor.requestRearm();
    }

    pub fn ensurePromptCredential(self: *App, agent: *agents.Agent) !bool {
        return AuthAppRuntime.admitPromptCredential(self, agent);
    }

    pub fn admitQueuedPromptCredential(self: *App, agent: *agents.Agent) !bool {
        return AuthAppRuntime.admitQueuedPromptCredential(self, agent);
    }

    pub fn adoptRenewedCredential(self: *App, renewed: *const credentials.Credential) !void {
        try AuthAppRuntime.adoptRenewedCredential(self, renewed);
    }

    pub fn restoreSessionCredential(self: *App, previous_provider: model_provider.ProviderId) !void {
        try AuthAppRuntime.restoreSessionCredential(self, previous_provider);
    }

    pub fn startPromptCredentialPrewarm(self: *App) void {
        if (comptime !host_target.is_wasm) {
            AuthAppRuntime.startPromptCredentialPrewarm(self);
        }
    }

    pub fn collectPendingPromptCredential(
        self: *App,
        agent: *agents.Agent,
    ) !app_auth_runtime.PendingPromptCredentialReadiness {
        return AuthAppRuntime.collectPendingPromptCredential(self, agent);
    }

    pub fn waitingPromptCredentialHolds(self: *App, agent: *agents.Agent, view: input_submit_runtime.PromptView) bool {
        return AuthAppRuntime.waitingPromptCredentialHolds(self, agent, view);
    }

    pub fn retryPendingPromptCredential(
        self: *App,
        agent: *agents.Agent,
    ) !app_auth_runtime.PendingPromptCredentialReadiness {
        return AuthAppRuntime.retryPendingPromptCredential(self, agent);
    }

    pub fn runProviderCommand(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.runProviderCommand(self, agent);
    }

    pub fn requestPromptRetryAfterAuth(_: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.requestPromptRetryAfterAuth(agent);
    }

    pub fn cancelPromptRetryAfterAuth(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.cancelPromptRetryAfterAuth(self, agent);
    }

    pub fn resumePromptAfterAuth(self: *App, agent: *agents.Agent) !void {
        try InputSubmitRuntime.resumePromptAfterAuth(self, agent, max_prompt_history);
    }

    pub fn beginRecoverySignIn(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.beginRecoverySignIn(self, agent);
    }

    pub fn closeRecoverySignInForStoredLogin(self: *App, source: credentials.Source) !void {
        try AuthAppRuntime.closeRecoverySignInForStoredLogin(self, source);
    }

    pub fn runLoginCommand(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.runLoginCommand(self, agent);
    }

    pub fn runLogoutCommand(self: *App, agent: *agents.Agent, target: []const u8) !void {
        try AuthAppRuntime.runLogoutCommand(self, agent, target);
    }

    pub fn applyAuthPickerChoice(self: *App, agent: *agents.Agent, choice: auth_runtime.Choice) !void {
        try AuthAppRuntime.applyPickerChoice(self, agent, choice);
    }

    pub fn selectCredentialSource(self: *App, source: credentials.Source) !bool {
        return AuthAppRuntime.selectCredentialSource(self, source);
    }

    pub fn run(self: *App) !void {
        const callbacks = RenderAppRuntime.eventLoopCallbacks(self);
        // A command's `fx mcp call` asks the loop to build its context, so it
        // wakes the loop instead of waiting for its idle poll.
        agents.setMcpCallWake(shell_runtime.wakeLoop);
        while (true) {
            const exit_cause = try event_loop.run(
                self.terminal,
                &self.should_exit,
                loop_timeout.active_ms,
                callbacks,
            );
            switch (exit_cause) {
                .requested_exit => return,
                .input_closed => return error.TerminalInputClosed,
            }
        }
    }

    pub fn loopOwedOutputHandle(ctx: *anyopaque) ?std.posix.fd_t {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.shell.owedOutputHandle();
    }

    pub fn loopPollTimeoutMs(ctx: *anyopaque, default_timeout_ms: i32) i32 {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (comptime !host_target.is_wasm) {
            return loop_timeout.timeoutMs(self.loopTimeoutFacts());
        }
        return if (self.pacer.hasPending()) default_timeout_ms else loop_timeout.idle_wasm_ms;
    }

    fn loopTimeoutFacts(self: *App) loop_timeout.Facts {
        return .{
            .next_iteration_due = self.takeDrainContinuationDue() or
                self.screenAgent().session_persistence.session_picker_open.replayDue(),
            .first_frame_pending = self.shell.render_requests.hasReason(.first_frame),
            .auth_refresh_active = self.auth.sourceInventoryRefreshActive(),
            .skills_refresh_active = self.skills.refreshActive(),
            .transcript_page_work_active = self.fullTranscriptFocusedWorkActive(),
            .file_listing_hold_pending = InputAppRuntime.fileListingHoldPending(self, app_permission_runtime.monotonicMillis()),
            .pending_input_restore_active = self.pendingInputRestoreActive(),
            .render_pending = self.shell.render_requests.hasPending(),
            .animation_visible = self.shell.render_requests.animation_visible,
            .pacer_pending = self.pacer.hasPending(),
            .agent_active = self.anyAgentLoopActive(),
            .input_pending = self.terminal_input_runtime.hasPendingTerminalInput() or
                self.terminal_input_runtime.native_clear_probe.active() or
                InputAppRuntime.terminalPasteActive(self),
            .gesture_armed = self.anyInputGestureArmed(),
            .resize_pending = resize_interlock.resizePending() or !shell_runtime.resizeLifecycleIdle(&self.shell),
            .open_ui_waiting = self.openUiWaitingForBackground(),
            .wait_row_wake_ms = self.shell.render_requests.waitRowWakeMs(io_mod.milliTimestamp()),
        };
    }

    /// A theme change waits while any agent's picker open replays or
    /// finalizes a transcript, since the worker's finalize reads the theme
    /// (`SessionPickerOpen.holdsTheme`).
    fn sessionPickerOpenHoldsTheme(self: *App) bool {
        if (self.main_agent.session_persistence.session_picker_open.holdsTheme()) return true;
        for (self.child_agents.items) |child| {
            if (child.agent.session_persistence.session_picker_open.holdsTheme()) return true;
        }
        return false;
    }

    fn anyAgentLoopActive(self: *App) bool {
        if (AgentsAppRuntime.firstOpen(self) and agentLoopActive(&self.main_agent)) return true;
        for (self.child_agents.items) |child| {
            if (agentLoopActive(&child.agent)) return true;
        }
        return false;
    }

    fn agentLoopActive(agent: *agents.Agent) bool {
        return agent.stream.active or agent.worker.isProcessing() or agent.worker.hasPendingEvents();
    }

    fn anyInputGestureArmed(self: *const App) bool {
        const gestures = self.input_runtime.gestures;
        return gestures.ctrlCExitArmed() or
            gestures.escapeClearArmed() or
            gestures.escapeInterruptArmed();
    }

    fn openUiWaitingForBackground(self: *App) bool {
        const picker = &self.input_runtime.picker.draft.file_completion;
        const file_listing_in_flight = picker.active and !picker.indexed and picker.directory_request != null;
        // A held `/model <name>` applies as soon as its load ends.
        const model_loading = (self.model_cache.menu.active or self.model_cache.holdsModelQuery()) and self.model_cache.isLoading();
        const mcp_loading = self.mcp.host_menu.active and self.mcp.host_menu_tools == .loading;
        const session_picker = &self.screenAgent().session_persistence.session_picker;
        const session_loading = session_picker.isLoading() or
            (session_picker.active and session_picker.loading_more) or
            self.screenAgent().session_persistence.session_picker_open.working();
        return self.input_runtime.usage_menu.active or
            file_listing_in_flight or
            model_loading or
            mcp_loading or
            session_loading;
    }

    /// Whether any agent's budgeted drain put events back for the loop's next
    /// turn, which then polls without waiting. Takes every agent's flag.
    fn takeDrainContinuationDue(self: *App) bool {
        var due = self.main_agent.worker.takeDrainContinuationDue();
        for (self.child_agents.items) |child| {
            if (child.agent.worker.takeDrainContinuationDue()) due = true;
        }
        return due;
    }

    fn fullTranscriptFocusedWorkActive(self: *App) bool {
        return self.shell.fullTranscriptFocusedWorkActive() or
            (self.shell.fullTranscriptOpenOrOpening() and
                self.screenAgent().session_persistence.transcript_archive_read.busy());
    }

    fn pendingInputRestoreActive(self: *App) bool {
        if (comptime !host_profile.durable_sessions) return false;
        return self.screenAgent().session_persistence.pending_input_restore.needsFastPoll();
    }

    fn processNextCooperativePrompt(self: *App, agent: *agents.Agent) !void {
        if (comptime !host_target.is_wasm) return;
        defer SessionAppRuntime.finishDeferredSessionInputReplay(self, agent);
        try app_process_runtime.Runtime(App).processNextCooperativePrompt(
            self,
            agent,
            app_callbacks.Bindings(App).workerEventHandlers(agent),
            flushRequestedFrame,
        );
        try SessionAppRuntime.settlePendingLiveSessionTransition(self, agent);
    }

    fn flushRequestedFrame(self: *App) !void {
        try RenderAppRuntime.flushRequestedFrame(self, self.screenAgent());
    }

    pub fn handleCommand(self: *App, cmd: []const u8) !void {
        try app_commands.Handlers(App).route(self, cmd);
    }

    pub fn clearPendingImages(self: *App, agent: *agents.Agent) void {
        InputAppRuntime.clearPendingImages(self, agent);
    }

    pub fn releasePendingImages(self: *App, agent: *agents.Agent) void {
        InputAppRuntime.releasePendingImages(self, agent);
    }

    pub fn nextImageId(_: *App, agent: *agents.Agent) usize {
        return image_attachments.allocateImageId(&agent.next_image_id);
    }

    pub fn peekNextImageId(_: *const App, agent: *const agents.Agent) usize {
        return agent.next_image_id;
    }

    pub fn captureImageAttachment(self: *App, agent: *agents.Agent, attachment: *types.ImageAttachment) !void {
        try SessionAppRuntime.captureImageAttachment(self, agent, attachment);
    }

    pub fn enqueuePrompt(self: *App, agent: *agents.Agent, prompt: []const u8) !bool {
        return self.enqueuePromptWithSkillBindings(agent, prompt, &.{});
    }

    pub fn enqueuePromptWithSkillBindings(self: *App, agent: *agents.Agent, prompt: []const u8, skill_tokens: []const registered_entities.SkillTokenSpan) !bool {
        // The user typed it, on this agent's screen.
        return self.enqueueAuthoredPrompt(agent, prompt, skill_tokens, .user);
    }

    /// Queues the message a subagent's parent sent to start its run. The
    /// parent wrote it, so the turn trusts only the user's words the run
    /// carries from the parent, never this text (R4.4).
    pub fn enqueueParentMessage(self: *App, agent: *agents.Agent, message: []const u8) !bool {
        return self.enqueueAuthoredPrompt(agent, message, &.{}, .parent);
    }

    fn enqueueAuthoredPrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        author: types.MessageAuthor,
    ) !bool {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        self.noteModelCatalogActivity();
        agent.session.setConversationLanguageFromUserMessage(prompt);

        if (debug_trace.isScopeEnabled("prompt")) {
            debug_trace.logf(
                "prompt",
                "enqueue bytes={d} stream_active={s} queued_before={d} preview=\"{s}\"",
                .{
                    prompt.len,
                    if (agent.stream.active) "true" else "false",
                    agent.worker.queuedPromptCount(),
                    debug_trace.preview(prompt, 120),
                },
            );
        }
        if (!try self.snapshotAndAdmitInteractivePromptWithSkillBindings(
            agent,
            prompt,
            skill_tokens,
            author,
        )) return false;
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
        return true;
    }

    /// A prompt the user submitted, or a `/compact`, is activity, so a stale,
    /// failed, or reset model catalog refetches in the background. Only these
    /// submission paths call it: a recovery continuation can queue during
    /// startup, before the App reaches the address a fetch thread may hold.
    /// Cooperative hosts fetch inline and skip it.
    fn noteModelCatalogActivity(self: *App) void {
        if (comptime !host_profile.cooperative_agent) self.startModelCacheWarmup();
    }

    pub fn adoptPendingUserPrompt(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        try self.writeUserPromptCardWithSkillBindings(
            agent,
            .{ .text = draft.prompt, .images = draft.images },
            &.{},
            draft.skill_display_spans,
        );
    }

    pub fn finalizePendingSubmission(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        self.noteModelCatalogActivity();
        agent.session.setConversationLanguageFromUserMessage(draft.prompt);

        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(
            self.alloc,
            draft.skill_display_spans,
        );
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        if (!try self.snapshotAndQueuePrompt(
            agent,
            draft.prompt,
            skill_tokens,
            null,
            draft.images,
            draft.turn_id,
            true,
        )) return error.PendingPromptQueueRejected;
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    /// Admits a prompt that waited behind the pending one, in the same tick that queued that one, so the
    /// project context and model catalog it refreshed hold for this one too. Like a prompt typed during a turn,
    /// a plain one joins the pending prompt's turn, and one with images or a skill runs as its own turn after it.
    pub fn admitHeldPrompt(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        agent.session.setConversationLanguageFromUserMessage(draft.prompt);

        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(
            self.alloc,
            draft.skill_display_spans,
        );
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        const queued = try self.snapshotPrompt(
            agent,
            draft.prompt,
            .user,
            skill_tokens,
            null,
            draft.images,
            draft.turn_id,
            false,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.admitInteractivePrompt(std.heap.c_allocator, queued);
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    pub fn notePendingFrameCommitted(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.noteCommittedFrame(self, agent);
    }

    pub fn acceptPresentedPrompt(self: *App, agent: *agents.Agent, turn_id: u64) !void {
        try InputSubmitRuntime.acceptPresentedPrompt(self, agent, turn_id);
    }

    pub fn cancelPendingSubmission(self: *App, agent: *agents.Agent) bool {
        return InputSubmitRuntime.cancelPendingSubmission(self, agent);
    }

    pub fn clearPendingSubmission(self: *App, agent: *agents.Agent, reason: []const u8) void {
        InputSubmitRuntime.clearPendingSubmission(self, agent, reason);
    }

    pub fn clearPendingSubmissionForSessionTransition(self: *App, agent: *agents.Agent) usize {
        return InputSubmitRuntime.clearPendingSubmissionForSessionTransition(self, agent);
    }

    pub fn writeUserPromptCard(self: *App, agent: *agents.Agent, user: types.UserTurn) !void {
        try self.writeUserPromptCardWithSpacing(user, agent.session.historyLen() > 0);
    }

    pub fn writeUserPromptCardWithSkillBindings(
        self: *App,
        agent: *agents.Agent,
        user: types.UserTurn,
        skill_bindings: []const worker_runtime.SkillBinding,
        skill_display_spans: []const worker_runtime.SkillDisplaySpan,
    ) !void {
        _ = skill_bindings;
        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(self.alloc, skill_display_spans);
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        try self.writeUserPromptCardWithSpacingAndSkillTokens(user, agent.session.historyLen() > 0, skill_tokens);
    }

    pub fn writeUserPromptCardWithSpacing(self: *App, user: types.UserTurn, has_prior_turns: bool) !void {
        try self.writeUserPromptCardWithSpacingAndSkillTokens(user, has_prior_turns, &.{});
    }

    fn writeUserPromptCardWithSpacingAndSkillTokens(
        self: *App,
        user: types.UserTurn,
        has_prior_turns: bool,
        skill_tokens: []const registered_entities.SkillTokenSpan,
    ) !void {
        // A turn a subagent's report or message started is not the user's
        // words, so it shows as a finished subagent call, as the parent's
        // own calls do.
        if (try subagent_reports.row(self.alloc, user)) |shown| {
            defer shown.deinit(self.alloc);
            const entry_id = try self.writeCompletedToolStatusReturningEntryId(shown.outcome, shown.status, true);
            try self.shell.attachSubagentReportDetail(self.alloc, entry_id, subagent_reports.Row.call, shown.result(io_mod.milliTimestamp()));
            return;
        }
        _ = try self.shell.writeUserPromptCard(
            self.alloc,
            &self.metrics,
            user,
            has_prior_turns,
            skill_tokens,
        );
    }

    pub fn stopStream(self: *App, agent: *agents.Agent) void {
        agent.stream = .{};
        self.shell.resetCommandOutputDisplay(self.alloc, "stream stopped");
        self.shell.render_requests.request(.footer);
    }

    pub fn clearSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.clearSession(self, agent);
    }

    pub fn newSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.newSession(self, agent);
    }

    pub fn resetSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.resetSession(self, agent);
    }

    pub fn prepareLiveSessionResume(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.prepareLiveSessionResume(self, agent);
    }

    pub fn finishLiveSessionResume(self: *App) !void {
        try SessionAppRuntime.finishLiveSessionResume(self);
    }

    pub fn startResumedSessionWarmup(self: *App) void {
        SessionAppRuntime.startResumedSessionWarmup(self);
    }

    /// Sends the request a resumed session left unfinished, once the worker
    /// runs.
    pub fn startPendingResume(self: *App, agent: *agents.Agent) void {
        SessionAppRuntime.startPendingResume(self, agent);
    }

    /// Answers the question a stopped turn left open with an answer waiting
    /// in the control dir, before the turn goes on.
    pub fn takeResumedAskAnswer(self: *App, agent: *agents.Agent, execution: *types.ExecutionMemory) ?app_control_runtime.ResumedAnswer {
        if (comptime host_target.is_wasm) return null;
        return ControlAppRuntime.takeResumedAnswer(self, agent, execution);
    }

    pub fn settleResumedAskAnswer(self: *App, answer: app_control_runtime.ResumedAnswer, applied: bool) void {
        if (comptime host_target.is_wasm) return;
        ControlAppRuntime.settleResumedAnswer(self, answer, applied);
    }

    /// Queues the turn that continues one a previous fx process stopped: one
    /// that yielded between steps for an upgrade's restart, or one a crash or
    /// a close stopped. It goes on from `checkpoint` as the same turn; the
    /// model reads the resume notice in the checkpoint's steering, if the stop
    /// left one, and no `<session_resumed>` note. The transcript shows the
    /// resume line instead of a user card. `resumed` lets the recovery module
    /// decide how the first request goes (`tests/tla/recovery/Resume.tla`).
    pub fn queueContinuedTurn(
        self: *App,
        agent: *agents.Agent,
        checkpoint: *const session_codec.RecoveryCheckpoint,
        resumed: types.RecoveryResume,
        kind: continuation.Stop,
    ) !void {
        // The same project instructions the turn sent before the restart, so
        // the prompt before each signed thinking block is unchanged. This runs
        // in a fresh process, whose context snapshot is still empty.
        try AgentAppRuntime.refreshProjectContext(self, agent);
        // The turn keeps who opened it. One a subagent's report opened stays
        // the subagent's, so its text never stands as the user's request in
        // auto mode's review (R4.4).
        var queued = try self.snapshotPrompt(agent, checkpoint.user.text, checkpoint.user.author, &.{}, checkpoint, null, 0, false);
        errdefer releaseUnadmittedPrompt(agent, queued);
        queued.resumed.request = resumed;
        queued.resumed.stop = kind;
        try agent.worker.enqueuePrompt(std.heap.c_allocator, queued);
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    pub fn resumeSelectedSession(self: *App, agent: *agents.Agent) !bool {
        return SessionAppRuntime.resumeSelectedSession(self, agent);
    }

    /// As the picker's open installs its session: whether this is the
    /// startup picker, which resumes a whole host, where an in-app
    /// `/resume` brings back only the session chosen. Asked once. A
    /// conversation that saves no session also has none, so only one
    /// before any conversation began is the startup picker's.
    pub fn takeStartupPickerGroupRestore(self: *App, agent: *agents.Agent) bool {
        const startup_pick = self.instances.restore_on_pick and agent == &self.main_agent and
            SessionAppRuntime.activeSessionId(agent) == null and agent.session_persistence.conversation == 0;
        if (agent == &self.main_agent) self.instances.restore_on_pick = false;
        return startup_pick;
    }

    pub fn restoreStartupPickerGroup(self: *App) void {
        InstancesAppRuntime.restoreGroup(self);
    }

    pub fn submitForkMenu(self: *App, agent: *agents.Agent, bring: ?bool) !?[]u8 {
        return SessionAppRuntime.submitForkMenu(self, agent, bring);
    }

    pub fn loadMoreSessionPicker(self: *App, agent: *agents.Agent) !bool {
        return SessionAppRuntime.loadMoreSessionPicker(self, agent);
    }

    pub fn beginResumeProjection(self: *App, agent: *agents.Agent) !ResumeProjection {
        return ResumeProjection.init(
            self.alloc,
            &self.shell,
            io_mod.milliTimestamp(),
            agent.next_diff_id,
        );
    }

    pub fn installResumeProjection(
        self: *App,
        agent: *agents.Agent,
        projection: *ResumeProjection,
        holds_previous_cycle: bool,
    ) !void {
        return self.installResumeProjectionInto(agent, projection, &self.shell, holds_previous_cycle);
    }

    /// `installResumeProjection` into `target`: the agent in context takes
    /// the projection's diffs, and `target` its transcript.
    /// `holds_previous_cycle` when the replayed turns are the cycle before
    /// the newest compaction.
    pub fn installResumeProjectionInto(
        self: *App,
        agent: *agents.Agent,
        projection: *ResumeProjection,
        target: *TranscriptRuntime,
        holds_previous_cycle: bool,
    ) !void {
        const c_alloc = std.heap.c_allocator;
        try agent.diff_entries.ensureUnusedCapacity(
            c_alloc,
            projection.pending_diffs.items.len,
        );
        for (projection.pending_diffs.items) |entry| {
            agent.diff_entries.appendAssumeCapacity(entry);
        }
        projection.pending_diffs.clearRetainingCapacity();
        agent.next_diff_id = projection.next_diff_id;
        projection.install(target);
        try target.transcriptWindowResumed(self.alloc, holds_previous_cycle);
    }

    pub fn historicalToolActivityKind(
        self: *App,
        agent: *agents.Agent,
        call: types.ToolCall,
    ) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
    }

    pub fn commitStartupResumeReplayAnchor(self: *App) !void {
        try self.flushRequestedFrame();
    }

    pub fn flushDirectTerminalShutdownOutcome(self: *App) !void {
        try RenderAppRuntime.flushRequestedFrame(@as(*Self, self), self.screenAgent());
    }

    fn snapshotAndAdmitInteractivePromptWithSkillBindings(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        author: types.MessageAuthor,
    ) !bool {
        const queued = try self.snapshotPrompt(
            agent,
            prompt,
            author,
            skill_tokens,
            null,
            null,
            0,
            false,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.admitInteractivePrompt(std.heap.c_allocator, queued);
        return true;
    }

    fn snapshotAndQueuePrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        recovery_checkpoint: ?*const session_codec.RecoveryCheckpoint,
        prompt_images: ?[]const types.ImageAttachment,
        turn_id: u64,
        user_prompt_already_presented: bool,
    ) !bool {
        // The user submitted it: `finalizePendingSubmission` is its only caller.
        const queued = try self.snapshotPrompt(
            agent,
            prompt,
            .user,
            skill_tokens,
            recovery_checkpoint,
            prompt_images,
            turn_id,
            user_prompt_already_presented,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.enqueuePrompt(std.heap.c_allocator, queued);
        return true;
    }

    /// Frees a prompt the worker refused, giving back the stale shell handles
    /// note it took so the next prompt carries it.
    fn releaseUnadmittedPrompt(agent: *agents.Agent, queued: worker_runtime.QueuedPrompt) void {
        if (queued.stale_shell_handles) agent.session.returnStaleShellHandles(queued.turn_id);
        worker_runtime.freeQueuedPrompt(std.heap.c_allocator, queued);
    }

    // Caller owns the returned prompt until worker admission succeeds.
    fn snapshotPrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        /// Who wrote `prompt`. The turn's trusted context reads it when the
        /// turn starts (`auto_classifier_context.forTurn`).
        author: types.MessageAuthor,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        recovery_checkpoint: ?*const session_codec.RecoveryCheckpoint,
        prompt_images: ?[]const types.ImageAttachment,
        turn_id: u64,
        user_prompt_already_presented: bool,
    ) !worker_runtime.QueuedPrompt {
        // A subagent's turn runs under its run's admission: its model,
        // provider, permissions, and credential, never main's. One that runs
        // on main's credential has its first task titled as main's first
        // prompt is; one with a credential of its own keeps the title its
        // task gives it. An instance's turn uses its own model and provider:
        // the app's selection for the first, a launched one's own session
        // choice.
        const child_run = agent.child_run;
        const titled_like_main = if (child_run) |current| current.credential == null else true;
        if (recovery_checkpoint == null and titled_like_main) {
            SessionAppRuntime.maybeStartSessionTitleGeneration(self, agent, prompt);
        }
        const source_images = if (recovery_checkpoint) |checkpoint|
            checkpoint.user.images
        else if (prompt_images) |images|
            images
        else
            agent.pending_images.items;

        const prompt_copy = try std.heap.c_allocator.dupe(u8, prompt);
        errdefer std.heap.c_allocator.free(prompt_copy);

        const model_copy = try std.heap.c_allocator.dupe(u8, if (child_run) |active_run|
            active_run.admission.model
        else
            provider_runtime.modelOf(self, agent));
        errdefer std.heap.c_allocator.free(model_copy);

        const gateway_credential: auth_runtime.GatewayCredential = if (child_run) |active_run| routed: {
            const credential = active_run.credential orelse break :routed self.auth.queuedPromptCredential() orelse return error.MissingApiKey;
            break :routed .{
                .api_key = credential.token,
                .gateway_team = credential.gatewayTeam(),
                .source = credential.source,
                .team_slug = credential.team_slug,
            };
        } else self.auth.queuedPromptCredential() orelse return error.MissingApiKey;
        const api_key_copy = if (gateway_credential.api_key) |api_key|
            try std.heap.c_allocator.dupe(u8, api_key)
        else
            @constCast(&[_]u8{});
        errdefer secret.zeroAndFree(std.heap.c_allocator, api_key_copy);

        const gateway_team_copy = if (gateway_credential.gateway_team) |team|
            try std.heap.c_allocator.dupe(u8, team)
        else
            null;
        errdefer if (gateway_team_copy) |team| std.heap.c_allocator.free(team);
        const gateway_team_label_copy = if (gateway_credential.team_slug) |slug|
            try std.heap.c_allocator.dupe(u8, slug)
        else
            null;
        errdefer if (gateway_team_label_copy) |label| std.heap.c_allocator.free(label);
        const account_id_value = if (child_run) |active_run|
            if (active_run.credential) |credential| credential.accountId() else self.auth.accountId()
        else
            self.auth.accountId();
        const account_id_copy = if (account_id_value) |account_id|
            try std.heap.c_allocator.dupe(u8, account_id)
        else
            null;
        errdefer if (account_id_copy) |account_id| std.heap.c_allocator.free(account_id);

        const authorized_image_catalog = if (recovery_checkpoint) |checkpoint| blk: {
            const history_catalog = try agent.session.snapshotImageCatalog(std.heap.c_allocator, &.{});
            defer types.freeImageAttachmentSlice(std.heap.c_allocator, history_catalog);
            break :blk try session_runtime.merge_image_catalog_history_turn(
                std.heap.c_allocator,
                history_catalog,
                checkpoint.interruptedTurn(),
            );
        } else try agent.session.snapshotImageCatalog(std.heap.c_allocator, source_images);
        errdefer types.freeImageAttachmentSlice(std.heap.c_allocator, authorized_image_catalog);

        const history_copy = try agent.session.snapshotHistory(std.heap.c_allocator);
        errdefer types.freeHistoryTurnSlice(std.heap.c_allocator, history_copy);

        const images_copy = try types.dupeImageAttachmentSlice(
            std.heap.c_allocator,
            source_images,
        );
        errdefer types.freeImageAttachmentSlice(std.heap.c_allocator, images_copy);

        var recovery_checkpoint_copy = if (recovery_checkpoint) |checkpoint|
            try checkpoint.dupe(std.heap.c_allocator)
        else
            null;
        errdefer if (recovery_checkpoint_copy) |*checkpoint|
            checkpoint.deinit(std.heap.c_allocator);

        const grants_copy = if (child_run) |active_run|
            try types.dupePermissionGrantSlice(std.heap.c_allocator, active_run.admission.grants)
        else
            try app_permission_runtime.Runtime(App).copyGrants(self, agent, std.heap.c_allocator);
        errdefer types.freePermissionGrantSlice(std.heap.c_allocator, grants_copy);

        var context_snapshot_copy = if (self.context_enabled)
            try agent.context_snapshot.dupe(std.heap.c_allocator)
        else
            context_contract.GatheredContextSnapshot{};
        errdefer context_snapshot_copy.deinit(std.heap.c_allocator);

        const skill_bindings = try dupeUniqueSkillBindingsFromTokens(std.heap.c_allocator, skill_tokens);
        errdefer worker_runtime.freeSkillBindings(std.heap.c_allocator, skill_bindings);

        const skill_display_spans = try dupeSkillDisplaySpansFromTokens(std.heap.c_allocator, skill_tokens);
        errdefer worker_runtime.freeSkillDisplaySpans(std.heap.c_allocator, skill_display_spans);

        const work_id_copy: ?[]u8 = if (agent.prompt_work_id) |id| try std.heap.c_allocator.dupe(u8, id) else null;
        errdefer if (work_id_copy) |id| std.heap.c_allocator.free(id);

        // Named here, not when the worker queues it, so the work it opens
        // knows which turn its stop stops (`last_prompt_turn_id`).
        const given_turn_id = if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else turn_id;
        const prompt_turn_id = if (given_turn_id != 0) given_turn_id else debug_trace.nextTurnId();
        agent.last_prompt_turn_id = prompt_turn_id;
        if (agent.prompt_turn_note) |note| note.note_fn(note.context, prompt_turn_id);
        return .{
            .turn_id = prompt_turn_id,
            .work_id = work_id_copy,
            .author = author,
            .prompt = prompt_copy,
            .images = images_copy,
            .authorized_image_catalog = authorized_image_catalog,
            .model = model_copy,
            .provider = if (child_run) |active_run| active_run.admission.provider else provider_runtime.providerOf(self, agent),
            .api_key = api_key_copy,
            .gateway_team = gateway_team_copy,
            .gateway_team_label = gateway_team_label_copy,
            .credential_source = gateway_credential.source,
            .account_id = account_id_copy,
            .permission_mode = if (child_run) |active_run| active_run.admission.permission_mode else app_permission_runtime.Runtime(App).viewOf(self, agent).mode,
            .history = history_copy,
            .unversioned_history_count = agent.session.unversionedHistoryEnd(),
            .grants = grants_copy,
            .skill_bindings = skill_bindings,
            .skill_display_spans = skill_display_spans,
            .context_snapshot = context_snapshot_copy,
            .resumed = .{
                .checkpoint = recovery_checkpoint_copy,
                .source_presented = recovery_checkpoint != null,
            },
            .user_prompt_already_presented = user_prompt_already_presented,
            .stale_shell_handles = agent.session.takeStaleShellHandles(),
        };
    }

    pub fn request_context_compaction(self: *App, agent: *agents.Agent) !void {
        try InputSubmitRuntime.request_context_compaction(self, agent);
    }

    pub fn submitUserPrompt(self: *App, text: []const u8) !void {
        try InputSubmitRuntime.submitUserPrompt(self, text);
    }

    pub fn enqueueContextCompaction(self: *App, agent: *agents.Agent, operation_id: @import("core/output/compaction_activity.zig").OperationId) !bool {
        if (agent.worker.isProcessing() or agent.worker.queuedPromptCount() > 0) return false;
        // The compaction sizes its room by the model's context window, which
        // a provider switch left unloaded until a load starts
        // (`agent_runtime.manualCompactionCapabilities` waits for it).
        self.noteModelCatalogActivity();
        const model = try std.heap.c_allocator.dupe(u8, provider_runtime.modelOf(self, agent));
        errdefer std.heap.c_allocator.free(model);
        const credential = self.auth.gatewayCredential() orelse return error.MissingApiKey;
        const api_key = if (credential.api_key) |value|
            try std.heap.c_allocator.dupe(u8, value)
        else
            @constCast(&[_]u8{});
        errdefer secret.zeroAndFree(std.heap.c_allocator, api_key);
        const gateway_team = if (credential.gateway_team) |team|
            try std.heap.c_allocator.dupe(u8, team)
        else
            null;
        errdefer if (gateway_team) |team| std.heap.c_allocator.free(team);
        const account_id = if (self.auth.accountId()) |id|
            try std.heap.c_allocator.dupe(u8, id)
        else
            null;
        errdefer if (account_id) |id| std.heap.c_allocator.free(id);
        const history = try agent.session.snapshotHistory(std.heap.c_allocator);
        errdefer types.freeHistoryTurnSlice(std.heap.c_allocator, history);

        try agent.worker.enqueueContextCompaction(.{
            .operation_id = operation_id,
            .model = model,
            .provider = provider_runtime.providerOf(self, agent),
            .api_key = api_key,
            .gateway_team = gateway_team,
            .credential_source = credential.source,
            .account_id = account_id,
            .history = history,
            .unversioned_history_count = agent.session.unversionedHistoryEnd(),
        });
        return true;
    }

    pub fn hasContextToCompact(_: *const App, agent: *const agents.Agent) bool {
        return agent.session.hasContextToCompact();
    }

    pub fn loadMcpHost(self: *App, agent: *agents.Agent, load: mcp_host.LoadFn) !void {
        try self.mcp.loadHost(load, self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .{ .form = true, .url = true });
    }

    /// Before a `/mcp` command runs: what changed outside this session is
    /// loaded first, so `/mcp login NAME` finds a server `fx mcp add` added
    /// in a shell.
    pub fn runMcpVerbs(self: *App, rest: []const u8) !void {
        _ = self.refreshMcpHostFromFiles(self.screenAgent());
        try self.mcp.runVerbs(io_mod.homeDir() orelse "", self.workspace_root, rest);
    }

    /// From any thread: a warning for the notice row, such as a question fx declined.
    pub fn addMcpHostNotice(self: *App, text: []const u8) void {
        self.mcp.addHostWarning(text);
    }

    pub fn takeMcpHostNotices(self: *App) []app_mcp_runtime.State.HostNotice {
        return self.mcp.takeHostNotices();
    }

    pub fn takeStartupTrustNotice(self: *App) Allocator.Error!?[]const u8 {
        return self.mcp.takeStartupTrustNotice(self.alloc, self.workspace_root);
    }

    pub fn runModVerbs(self: *App, rest: []const u8) !void {
        if (comptime build_options.libfx or !host_profile.mods) return;
        try self.mods.runVerbs(io_mod.homeDir() orelse "", rest);
    }

    pub fn takeModNotices(self: *App) if (build_options.libfx) []struct { text: []u8, warning: bool } else []app_mods_runtime.ModNotice {
        if (comptime build_options.libfx or !host_profile.mods) return &.{};
        return self.mods.takeNotices();
    }

    pub fn takeModSkillsRefresh(self: *App) bool {
        if (comptime build_options.libfx or !host_profile.mods) return false;
        return self.mods.takeSkillsRefresh();
    }

    pub fn takeModMcpReload(self: *App) bool {
        if (comptime build_options.libfx or !host_profile.mods) return false;
        return self.mods.takeMcpReload();
    }

    pub fn requestMcpHostReload(self: *App) void {
        self.mcp.requestHostReload();
    }

    pub fn refreshMcpCompletion(self: *App) void {
        self.mcp.refreshCompletion();
    }

    pub fn openMcpHostMenu(self: *App) void {
        _ = self.refreshMcpHostFromFiles(self.screenAgent());
        self.mcp.openHostMenu();
    }

    /// Whether terminal bytes wait for the event loop to read them.
    pub fn terminalInputWaiting(self: *App) bool {
        return self.terminal.inputWaiting();
    }

    /// The composer's text is the menu's filter.
    pub fn mcpHostMenuKey(self: *App, key: mcp_host.menu.Key) !void {
        const was = self.mcp.host_menu.screen;
        try self.mcp.hostMenuKey(key, self.input_runtime.edit_state.input.items, io_mod.homeDir() orelse "", self.workspace_root);
        try self.mcp.swapHostMenuFilter(was, self.alloc, &self.input_runtime.edit_state);
        self.shell.render_requests.request(.footer);
    }

    pub fn mcpHostStatusesNow(self: *App, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        return self.mcp.hostStatusesNow(alloc);
    }

    pub fn mcpHostStatusesForReport(self: *App, alloc: Allocator) Allocator.Error!?app_mcp_runtime.ReportStatuses {
        return self.mcp.hostStatusesForReport(alloc);
    }

    /// How this process's MCP sign-ins ended, for `/trace`.
    pub fn mcpHostSignInEvents(_: *App, alloc: Allocator) Allocator.Error!mcp_host.sign_in_events.Snapshot {
        return mcp_host.sign_in_events.snapshot(alloc);
    }

    pub fn refreshMcpHostStatus(self: *App) void {
        if (self.mcp.refreshHostStatus(io_mod.milliTimestamp())) RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
    }

    pub fn startMcpHostServers(self: *App) void {
        self.mcp.startHostServers();
    }

    pub fn refreshMcpHostMenu(self: *App) void {
        // The refresh keeps the selection in the lines drawn now.
        input_completion_runtime.CompletionRuntime(App).syncMcpHostMenuWindow(self, self.screenAgent());
        const was = self.mcp.host_menu.screen;
        const changed = self.mcp.refreshHostMenu(self.input_runtime.edit_state.input.items);
        self.mcp.swapHostMenuFilter(was, self.alloc, &self.input_runtime.edit_state) catch |err|
            debug_trace.logf("mcp", "MCP menu kept the tool filter in the composer err={s}", .{@errorName(err)});
        if (changed) self.shell.render_requests.request(.footer);
    }

    /// Each pass of the loop, and a waiting prompt's check: takes a reload
    /// that ended off this thread, then starts the one a `/mcp` command
    /// asked for, or the one more that a change during the last reload asked
    /// for. A reload a prompt started changes the host only while no turn of
    /// any agent runs, so each turn keeps the servers it started with.
    pub fn applyMcpHostReload(self: *App, agent: *agents.Agent) void {
        self.mcp.gateReload(self.noTurnGoing());
        if (self.mcp.takeReload()) {
            self.refreshMcpHostStatus();
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        _ = self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .requested);
        self.mcp.signInAfterAdd();
    }

    /// Whether no agent's turn runs or is queued. A prompt that waits to
    /// start does not count: it closes the reload's gate right before its
    /// turn starts (`holdMcpReloadPastTurn`). Main loop only.
    fn noTurnGoing(self: *App) bool {
        return !AgentsAppRuntime.anyWorkGoing(self);
    }

    /// Before a waiting prompt's turn: takes a reload that ended and starts
    /// the one more a change during it asked for, as each pass does, then
    /// says whether one still loads, which the prompt waits for.
    pub fn collectPendingMcpReload(self: *App) input_submit_runtime.PendingMcpReload {
        self.applyMcpHostReload(self.screenAgent());
        return if (self.mcp.reloadPending()) .pending else .current;
    }

    /// A waiting prompt stops waiting for the MCP reload: the reload changes
    /// the host after its turn. False while the reload is changing it.
    pub fn holdMcpReloadPastTurn(self: *App) bool {
        return self.mcp.holdReloadPastTurn();
    }

    pub fn refreshMcpHostFromFiles(self: *App, agent: *agents.Agent) bool {
        return self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .files);
    }

    /// Before `agent`'s prompt: starts a reload of the MCP config when it
    /// changed outside this session, such as through `fx mcp add` in a shell
    /// or another fx. Every agent uses the same servers, so a running or
    /// queued turn of any of them keeps the servers it has. The prompt waits
    /// for the reload, with typing live, so its turn has the change; past
    /// the limit it goes with the servers fx has, and the reload changes
    /// them after its turn (`collectPendingMcpReload`). True when a reload
    /// started.
    pub fn refreshMcpHostForPrompt(self: *App, agent: *agents.Agent) bool {
        if (AgentsAppRuntime.anyWorkGoing(self)) return false;
        return self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .prompt);
    }

    pub fn mcpServerNames(self: *App, alloc: Allocator) ![]const []const u8 {
        return self.mcp.serverNames(alloc);
    }

    fn effectiveToolSet(self: *const App, agent: *const agents.Agent) tool_set_contract.ToolSet {
        if (comptime host_profile.tools) {
            return agent.profile_tools orelse builtin_tools.advertisement_set;
        }
        return browser_workspace_tools.selectToolSet(
            false,
            self.workspaceHostInfo() != null,
        );
    }

    pub fn toolRegistry(self: *const App, agent: *const agents.Agent) tool_dispatch.Registry {
        return self.effectiveToolSet(agent).registry;
    }

    pub fn toolAdvertisementSet(self: *const App, agent: *const agents.Agent) tool_set_contract.ToolSet {
        return self.effectiveToolSet(agent);
    }

    /// fx's tools before any agent profile narrows them: what a profile that
    /// sets tools chooses from.
    pub fn baseToolSet(self: *const App) tool_set_contract.ToolSet {
        if (comptime host_profile.tools) return builtin_tools.advertisement_set;
        return browser_workspace_tools.selectToolSet(false, self.workspaceHostInfo() != null);
    }

    pub fn wireMcp(self: *App, tc: *tool_runtime.Context) void {
        self.mcp.wire(tc);
    }

    pub fn addMcpSlack(self: *App) !void {
        return app_commands.Handlers(App).addSlack(self);
    }

    /// The refresh of `agent`'s selected tool, under the agent's own mode and MCP view.
    pub fn snapshotMcpDefinition(self: *App, agent: *agents.Agent, alloc: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
        return AgentAppRuntime.snapshotMcpDefinition(self, agent, alloc, name, known, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn snapshotMcpToolNames(self: *App, alloc: Allocator) ![][]u8 {
        return self.mcp.snapshotToolNames(alloc);
    }

    pub fn snapshotMcpAccessView(
        self: *App,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
    ) !?mcp_access_policy.View {
        return self.mcp.snapshotAccessView(alloc, owner_id, parent_id);
    }

    pub fn snapshotModelToolProjection(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
    ) !tool_projection.EffectiveToolProjection {
        self.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.permission_state.authority_mutex.unlock(io_mod.getIo());
        return self.snapshotModelToolProjectionForRules(
            agent,
            alloc,
            permission_mode,
            self.permission_engine.rules,
        );
    }

    pub fn snapshotSubagentModelToolProjection(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection.EffectiveToolProjection {
        return self.snapshotModelToolProjectionForRules(
            agent,
            alloc,
            permission_mode,
            permission_rules,
        );
    }

    /// Whether `agent` runs monitors: every open top-level TUI instance does,
    /// while subagents and a closed first instance never get the tool.
    pub fn runsMonitors(self: *const App, agent: *const agents.Agent) bool {
        return !host_target.is_wasm and app_monitor_runtime.agentRunsMonitors(
            self.monitor_enabled,
            agent.role,
            agent == &self.main_agent,
            AgentsAppRuntime.firstOpen(self),
        );
    }

    fn snapshotModelToolProjectionForRules(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection.EffectiveToolProjection {
        const subagent_available = agent.session_persistence.subagent_host != null;
        // Listed fresh for each turn, so a profile saved during the session shows.
        var profile_arena = std.heap.ArenaAllocator.init(alloc);
        defer profile_arena.deinit();
        const subagent_profiles: []const profiles.Entry = if (subagent_available) listed: {
            const workspace_root = io_mod.realpathAlloc(profile_arena.allocator(), ".") catch null;
            const roots = try profiles.Roots.init(profile_arena.allocator(), io_mod.homeDir(), workspace_root);
            break :listed try profiles.list(profile_arena.allocator(), roots);
        } else &.{};
        return shell_projection.buildModelToolProjectionForSet(alloc, self.toolAdvertisementSet(agent), .{
            .permission_mode = permission_mode,
            .permission_rules = permission_rules,
            .subagent_available = subagent_available,
            .monitor_available = self.runsMonitors(agent),
            .subagent_profiles = subagent_profiles,
            .behind_toolbox = self.toolbox_behind.slice(),
        }, .{ .runner = self.sandbox_policy != null });
    }

    pub fn subagentToolContextForAdmission(
        self: *App,
        agent: *agents.Agent,
        admission: subagent_domain.AdmissionSnapshot,
    ) tool_runtime.Context {
        return AgentAppRuntime.toolContextForSubagent(self, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl(), admission);
    }

    pub fn bindSubagentWorker(
        raw: ?*anyopaque,
        turn: *subagent_execution.TurnContext,
        cancel: *std.atomic.Value(bool),
    ) subagent_execution.ServiceError!void {
        return AgentAppRuntime.bindSubagentWorker(raw, turn, cancel);
    }

    pub fn subagentRestartWaits(raw: ?*anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(raw.?));
        return AgentsAppRuntime.restartWaits(self);
    }

    pub fn runSubagentChild(
        raw: ?*anyopaque,
        turn: *subagent_execution.TurnContext,
        message: subagent_domain.QueuedMessage,
        admission: subagent_domain.AdmissionSnapshot,
        cancel: *std.atomic.Value(bool),
    ) subagent_execution.ServiceError!subagent_execution.RunOutcome {
        return AgentAppRuntime.runSubagentChild(raw, turn, message, admission, cancel);
    }

    /// The subagent host's report sink (`subagent_tool_host.ReportSink`):
    /// queues the delivery for the main loop, which gives it to its agent.
    pub fn postSubagentReport(
        raw: ?*anyopaque,
        reporting_host: *subagent_tool_host.Runtime,
        delivery: subagent_tool_host.Delivery,
    ) subagent_tool_host.PostReportError!void {
        const self: *App = @ptrCast(@alignCast(raw.?));
        // A message needs room where it goes; a report never does.
        const from_owner = delivery == .message and delivery.message.to == .owners_parent;
        if (delivery == .message) try AgentsAppRuntime.reserveMessagePlace(self, reporting_host, from_owner);
        const started_by = if (delivery == .message) AgentsAppRuntime.messageStartedBy(self, reporting_host, from_owner, delivery.message.child_id) else null;
        app_agents_runtime.postDelivery(&self.child_handoffs, reporting_host, delivery, started_by) catch |err| {
            if (delivery == .message) AgentsAppRuntime.releaseMessagePlace(self, reporting_host, from_owner);
            return err;
        };
    }

    /// The subagent host's `ReportSink.mail_waiting_fn`: whether mail that
    /// `postSubagentReport` queued has yet to reach the owner's worker.
    pub fn subagentMailWaiting(raw: ?*anyopaque, waiting_host: *subagent_tool_host.Runtime) bool {
        const self: *App = @ptrCast(@alignCast(raw.?));
        return AgentsAppRuntime.hostMailWaiting(self, waiting_host);
    }

    /// The user stopped `agent`'s turn on its own screen.
    pub fn noteUserStop(self: *App, agent: *agents.Agent) void {
        AgentsAppRuntime.noteUserStop(self, agent);
    }

    /// `agent`'s worker began a turn with `author`'s prompt; a subagent's
    /// turn the parent didn't start opens its work in the parent's log.
    pub fn noteChildTurnBegun(self: *App, agent: *agents.Agent, author: types.MessageAuthor) void {
        AgentsAppRuntime.noteChildTurnBegun(self, agent, author);
    }

    /// Sends `agent` a message another agent wrote, such as its subagent's
    /// report. It joins a running turn when nothing older waits, or starts
    /// the agent's next turn, and never interrupts the model. `author` names
    /// the agent that wrote it, so that turn trusts the user's last request
    /// as root context when it starts, never the message, and takes none of
    /// the images waiting in the composer.
    /// `mail` names what it is; a `.message` uses the place
    /// `reserveMessagePlace` held for it.
    pub fn postAgentMessage(self: *App, agent: *agents.Agent, text: []const u8, author: types.MessageAuthor, mail: agent_frame.MailKind) !void {
        std.debug.assert(author != .user);
        // Until the worker takes it, a message still holds its place.
        var place_held = mail == .message;
        defer if (place_held) agent.worker.releaseAgentMessage();
        // A new process has no project instructions until its first user
        // turn; a mail turn gathers them, so it sends the same ones. A
        // failed read does not lose the mail: the turn goes out without
        // them, and a notice says so.
        AgentAppRuntime.ensureProjectContextForMail(self, agent);
        var prompt = try self.snapshotPrompt(agent, text, author, &.{}, null, &.{}, debug_trace.nextTurnId(), false);
        var owned = true;
        defer if (owned) worker_runtime.freeQueuedPrompt(std.heap.c_allocator, prompt);
        prompt.mail = mail;
        if (mail == .message) {
            place_held = false;
            try agent.worker.postReservedMail(std.heap.c_allocator, prompt);
        } else {
            try agent.worker.postMail(std.heap.c_allocator, prompt);
        }
        owned = false;
        WorkerAppRuntime.syncState(self, agent, app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent));
    }

    pub fn requestSkillsRefresh(self: *App) !u64 {
        const home = try skill_loading.resolveSkillsHome(std.heap.c_allocator);
        defer if (home) |value| std.heap.c_allocator.free(value);
        return self.skills.requestRefresh(
            std.heap.c_allocator,
            self.workspace_root,
            home,
            builtin_skills.root_policy,
        );
    }

    /// Holds the first prompt of a session while the Token Pass check that
    /// decides its model runs.
    pub fn collectPendingTokenPass(self: *App, agent: *agents.Agent) token_pass_check.Readiness {
        if (comptime host_target.is_wasm) return .current;
        return TokenPassCheckRuntime.collectPendingPrompt(self, agent);
    }

    pub fn collectPendingSkillRefresh(
        self: *App,
        pending: *input_submit_runtime.PendingSubmission,
    ) !input_submit_runtime.PendingSkillRefresh {
        if (comptime host_target.is_wasm) return .current;
        const generation = pending.skill_refresh_generation orelse blk: {
            const requested = try self.requestSkillsRefresh();
            pending.skill_refresh_generation = requested;
            break :blk requested;
        };
        return switch (self.skills.generationStatus(generation)) {
            .pending => .pending,
            .current => .current,
            .failed => error.SkillCatalogRefreshFailed,
        };
    }

    /// Starts the skill refresh that the prompt in the composer waits on
    /// when it is sent (`skill_runtime.Runtime.draft_refresh_generation`),
    /// so it scans while the person writes, not after Enter.
    fn collectDraftSkillRefresh(self: *App) void {
        const drafting = self.input_runtime.edit_state.input.items.len > 0;
        if (!self.skills.draftRefreshWanted(drafting, self.anyAgentLoopActive())) return;
        const generation = self.requestSkillsRefresh() catch |err| {
            // Safe to skip: the prompt starts a refresh of its own when it is sent.
            debug_trace.logf("skills", "draft refresh not started err={s}", .{@errorName(err)});
            return;
        };
        self.skills.noteDraftRefresh(generation);
    }

    /// The draft refresh that a prompt installed now waits on, or null when
    /// it needs one of its own.
    pub fn takeDraftSkillRefresh(self: *App) ?u64 {
        if (comptime host_target.is_wasm) return null;
        return self.skills.takeDraftRefresh(self.anyAgentLoopActive());
    }

    fn pollSkillsRefresh(self: *App) !skill_runtime.RefreshCompletion {
        const completion = try self.skills.pollRefresh(
            std.heap.c_allocator,
            self.workspace_root,
            builtin_skills.root_policy,
        );
        if (completion == .adopted) {
            skill_runtime.traceDiagnostics(
                "interactive_refresh",
                self.skills.diagnostics,
            );
            self.skills.menuTextChanged(self.input_runtime.edit_state.input.items);
        }
        return completion;
    }

    /// Records an "always" approval from `agent`'s turn on its instance.
    pub fn allowToolForSession(self: *App, agent: *agents.Agent, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        try app_permission_runtime.Runtime(App).allowForSession(self, agent, tool_name, target_path, shell_epoch);
    }

    /// The safety reviewer of `agent`'s provider.
    pub fn permissionReviewerProvider(self: *const App, agent: *const agents.Agent) ?permission_auto_classifier.Provider {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .permission_reviewer;
    }

    pub fn providerSet(self: *const App) provider_set.Set {
        if (self.provider_selection.model_requests_blocked) return .{ .gateway = .{}, .codex = .{}, .grok = .{}, .google = .{} };
        if (comptime host_target.is_wasm) {
            return provider_set.gateway_only(.{
                .capabilities = .{
                    .gateway_prompt_caching = true,
                    .vision_fallback = host_profile.tools,
                },
                .presentation = provider_catalog.find(.gateway),
                .auth_strategy = .vercel,
                .fallback_model_capabilities_fn = vercel_model_policy.capabilitiesForModel,
                .agent_stream = js_host_stream_provider.provider(),
                .model_catalog = js_host_model_catalog.provider,
                .permission_reviewer = if (comptime host_profile.tools)
                    builtin_gateway.permission_reviewer.provider
                else
                    null,
            });
        }
        var providers = builtin_providers.native;
        providers.definitions = self.provider_selection.definitions.definitions;
        if (self.provider_selection.gateway_http_pool) |pool| providers.useGatewayHttpPool(pool);
        if (comptime !host_profile.tools) {
            providers.gateway.permission_reviewer = null;
            providers.codex.permission_reviewer = null;
            providers.grok.permission_reviewer = null;
            providers.google.permission_reviewer = null;
        }
        return providers;
    }

    pub fn describeToolAction(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolAction(self, agent, arena, call, display_target, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveToolActionDisplayTarget(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?[]const u8 {
        return AgentAppRuntime.resolveToolActionDisplayTarget(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveCommandPlacement(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
        return AgentAppRuntime.resolveCommandPlacement(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolAction(agent, arena, call, display_target, advertised_dynamic_tool_names);
    }

    pub fn describeToolActionCompleted(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolActionCompleted(self, agent, arena, call, display_target, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionCompletedWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolActionCompleted(agent, arena, call, display_target, advertised_dynamic_tool_names);
    }

    pub fn describeToolActionDenied(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolActionDenied(self, agent, arena, call, display_target, label, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionDeniedWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolActionDenied(agent, arena, call, display_target, label, advertised_dynamic_tool_names);
    }

    pub fn requestToolPermissionSync(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return AgentAppRuntime.requestToolPermissionSync(self, agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn instructionReadAllowed(self: *App, agent: *agents.Agent, arena: Allocator, path: []const u8, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority) !bool {
        return AgentAppRuntime.instructionReadAllowed(self, agent, arena, path, permission_mode, local_grants, live_authority, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn requestToolPermissionSyncWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return self.requestToolPermissionSync(agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json);
    }

    pub fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
        return AgentAppRuntime.requestPreparedFileMutationPermissionSync(self, agent, arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn validateToolCallTexts(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        return AgentAppRuntime.validateToolCallTexts(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveUnselectedMcpTool(self: *App, agent: *agents.Agent, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
        return AgentAppRuntime.resolveUnselectedMcpTool(self, agent, arena, name, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn checkToolAvailability(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?[]const u8 {
        return AgentAppRuntime.checkToolAvailability(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn permissionTargetForCall(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.permissionTargetForCall(self, agent, arena, call, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn permissionTargetForCallWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.permissionTargetForCall(agent, arena, call, advertised_dynamic_tool_names);
    }

    pub fn preparePermissionStateAction(
        self: *App,
        agent: *agents.Agent,
        arena: Allocator,
        call: ToolCall,
    ) !tool_admission.PreparedPermissionStateAction {
        const ctx = AgentAppRuntime.toolContext(
            self,
            agent,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
        return tool_admission.preparePermissionStateAction(
            ctx.admissionInput(),
            arena,
            call,
        );
    }

    pub fn startModelCacheWarmup(self: *App) void {
        self.loadModelCatalog(.activity);
        // The same credential's team may have Token Pass; ask once per team.
        if (comptime !host_profile.cooperative_agent) {
            if (!AuthAppRuntime.startupCredentialPending(self)) TokenPassCheckRuntime.start(self);
        }
    }

    pub fn noteFirstFrameForModelCache(self: *App) void {
        if (self.model_cache.noteFirstFramePainted()) |trigger| {
            self.loadModelCatalog(trigger);
        }
    }

    /// Opening the model picker revalidates the catalog in the background;
    /// the picker lists the cached models until the refresh lands.
    pub fn revalidateModelCache(self: *App) void {
        self.loadModelCatalog(.picker_open);
    }

    fn loadModelCatalog(self: *App, trigger: model_cache_runtime.LoadTrigger) void {
        if (comptime host_profile.cooperative_agent) {
            // Cooperative hosts fetch inline, so only stale catalogs reload there.
            if (self.auth.credentialNeedsRefresh()) {
                debug_trace.logf("auth", "model_cache_warmup_deferred reason=credential_refresh_required", .{});
                return;
            }
            self.model_cache.loadCooperative(
                js_host_model_catalog.provider,
                self.auth.modelCatalogAccess(),
            );
        } else {
            // Warming without the launch credential would fetch the catalog
            // twice; the credential's arrival starts the warmup instead.
            if (AuthAppRuntime.startupCredentialPending(self)) {
                debug_trace.logf("auth", "model_cache_warmup_deferred reason=startup_credential_pending", .{});
                return;
            }
            self.model_cache.startWarmupWithSharedSignIn(
                self.providerSet().select(provider_runtime.provider(self)).model_catalog orelse return,
                self.auth.modelCatalogAccess(),
                trigger,
                self.auth.backgroundSignIn(),
            );
        }
    }

    pub fn ensureModelCache(self: *App) void {
        self.startModelCacheWarmup();
    }

    /// Keeps a typed `/model <name>` until the catalog loads, and starts a
    /// load when none runs. Returns false, holding nothing, when no load runs
    /// after that, such as in a failed list's retry backoff: the caller
    /// resolves the name at once. `app_commands` `collectHeldModelQueryFacts`
    /// finishes a held name when the load ends.
    pub fn holdModelQueryForCatalog(self: *App, query: []const u8) !bool {
        // Started first: a load under a new credential resets the catalog,
        // which would leave a query held before it stale.
        if (!self.isModelCacheLoading()) self.startModelCacheWarmup();
        if (!self.isModelCacheLoading()) return false;
        try self.model_cache.holdModelQuery(query);
        return true;
    }

    /// Drops a `/model <name>` still waiting for the catalog: a model chosen
    /// since then wins over it.
    pub fn dropHeldModelQuery(self: *App, reason: []const u8) void {
        self.model_cache.dropHeldModelQuery(reason);
    }

    /// The chat changed, as on `/resume`, `/new`, or `/clear`: a
    /// `/model <name>` still waiting was for the chat that closed.
    /// `collectHeldModelQueryFacts` drops it and says so.
    pub fn markHeldModelQueryStale(self: *App) void {
        self.model_cache.markHeldModelQueryStale();
    }

    /// Drops a typed `/model <name>` still waiting for the catalog when the
    /// screen moves to another agent: the name was for the agent leaving, and
    /// the notice goes on its screen, which is still shown. Never fails.
    pub fn dropHeldModelQueryForScreenChange(self: *App) void {
        const query = self.model_cache.takeHeldModelQuery() orelse return;
        defer self.alloc.free(query);
        debug_trace.logf("catalog", "held model query dropped reason=screen_changed bytes={d}", .{query.len});
        const message = self.alloc.print("Model not changed: you left this chat before the model list loaded. Run /model {f} again.", .{text_utils.terminalSafe(query)}) catch |err| {
            debug_trace.logf("catalog", "held model query notice dropped err={s}", .{@errorName(err)});
            return;
        };
        defer self.alloc.free(message);
        self.writeDomainNotice(.{ .topic = "model", .tone = .warning, .body = message }, true) catch |err| {
            debug_trace.logf("catalog", "held model query notice dropped err={s}", .{@errorName(err)});
        };
    }

    pub fn isModelCacheLoading(self: *App) bool {
        // The catalog load waits for a deferred launch credential.
        return self.model_cache.isLoading() or AuthAppRuntime.startupCredentialPending(self);
    }

    pub fn isModelCacheFailed(self: *App) bool {
        return self.model_cache.isFailed();
    }

    pub fn isModelCacheReady(self: *App) bool {
        return self.model_cache.isReady();
    }

    pub fn modelCacheFailure(self: *App) ?model_catalog.FailureCategory {
        return self.model_cache.downFailure();
    }

    pub fn snapshotCachedModelIds(self: *App, alloc: Allocator) !?std.ArrayList([]u8) {
        return self.model_cache.snapshotCachedModelIds(alloc);
    }

    /// The capabilities of `model` under the screen's provider, for main-loop
    /// screen code.
    pub fn resolvedModelCapabilities(self: *App, model: []const u8) model_capabilities.Capabilities {
        return self.resolvedModelCapabilitiesOf(self.screenAgent(), model);
    }

    /// The capabilities of `model` under `agent`'s provider.
    pub fn resolvedModelCapabilitiesOf(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.Capabilities {
        const provider = provider_runtime.providerOf(self, agent);
        const bundle = self.providerSet().select(provider);
        // Loading is read before the entry, so a catalog that lands in between shows as listed, which decides.
        const loading = self.isModelCacheLoading();
        var capabilities = model_capabilities.withUltrafastRule(
            model_capabilities.mergeCapabilities(bundle.fallbackModelCapabilities(model), self.model_cache.metadataForModel(model)),
            provider,
            model,
        );
        capabilities.catalog_loading = loading;
        return capabilities;
    }

    pub fn resolveModelCapabilitiesForRequest(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
        {
            const hold = holdModelListWait(agent, self.model_cache.fetchPending());
            defer agent.worker.releaseTurnWait(hold);
            _ = try self.model_cache.resolveForRequest(model, &agent.worker.worker_cancel_requested);
        }
        return self.resolvedModelCapabilitiesOf(agent, model);
    }

    /// While a read of the model list `waits` for it, the turn's wait for
    /// the list shows over the turn's row (`WorkerRuntime.holdTurnWait`)
    /// until the caller gives back the hold it returns. Each read passes its
    /// own wait's condition. A subagent's model check on a tool's thread
    /// holds it too, and holds given back in any order leave no wait behind.
    /// A read that does not wait holds nothing.
    fn holdModelListWait(agent: *agents.Agent, waits: bool) ?wait.TurnWait.Hold {
        if (!waits) return null;
        return agent.worker.holdTurnWait(.loading_models);
    }

    /// `model`'s capabilities for a turn that checks a launch `--effort`,
    /// after a bounded wait for the catalog (`model_cache_runtime.launch_effort_catalog_wait_ms`).
    pub fn resolveModelCapabilitiesForLaunchEffort(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.ResolveError!model_capabilities.CatalogRead {
        const catalog_read = launchEffortReadsCatalog(self, agent) and catalog: {
            const hold = holdModelListWait(agent, launchEffortWaitsForCatalog(self, agent));
            defer agent.worker.releaseTurnWait(hold);
            break :catalog try self.model_cache.waitForLaunchEffort(&agent.worker.worker_cancel_requested, model_cache_runtime.launch_effort_catalog_wait_ms);
        };
        return .{ .capabilities = self.resolvedModelCapabilitiesOf(agent, model), .catalog_read = catalog_read };
    }

    /// Whether a turn that checks a launch effort reads `agent`'s
    /// provider's catalog. Without one it waits for nothing.
    fn launchEffortReadsCatalog(self: *App, agent: *agents.Agent) bool {
        return self.providerSet().select(provider_runtime.providerOf(self, agent)).model_catalog != null;
    }

    /// Whether a turn that checks a launch effort waits for the model list
    /// now, so it says Loading models: its provider has a catalog, and the
    /// load is due or running (`waitForLaunchEffort`).
    fn launchEffortWaitsForCatalog(self: *App, agent: *agents.Agent) bool {
        return launchEffortReadsCatalog(self, agent) and self.model_cache.launchEffortWaitPending();
    }

    /// Must be called after init() returns so the loader thread captures
    /// a pointer to the final App location (not a temporary). Same hazard
    /// as `startAutoUpgrade` above.
    pub fn startFileIndex(self: *App) void {
        WorkspaceAppRuntime.startFileIndex(self);
    }

    pub fn fileCompletions(
        self: *App,
        query: []const u8,
        out: []file_index_mod.SearchResult,
        match_spans: []file_index_mod.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return WorkspaceAppRuntime.fileCompletions(self, query, out, match_spans, path_storage);
    }

    pub fn fileCompletionsAtRevision(
        self: *App,
        revision: file_index_mod.ReadableRevision,
        query: []const u8,
        out: []file_index_mod.SearchResult,
        match_spans: []file_index_mod.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return WorkspaceAppRuntime.fileCompletionsAtRevision(self, revision, query, out, match_spans, path_storage);
    }

    pub fn reconcileDirectoryCompletion(self: *App, eligible: bool) void {
        WorkspaceAppRuntime.reconcileDirectoryCompletion(self, eligible);
    }

    pub fn prepareDirectoryCompletion(self: *App) void {
        WorkspaceAppRuntime.prepareDirectoryCompletion(self);
    }

    pub fn harvestDirectoryCompletion(self: *App, eligible: bool) void {
        WorkspaceAppRuntime.harvestDirectoryCompletion(self, eligible);
    }

    pub fn fileCompletionRevision(self: *const App) file_index_mod.ReadableRevision {
        return WorkspaceAppRuntime.fileCompletionRevision(self);
    }

    pub fn fileCompletionScopeEpoch(self: *const App) u64 {
        return WorkspaceAppRuntime.fileCompletionScopeEpoch(self);
    }

    pub fn fileCompletionsDependOnIndex(self: *const App, query: []const u8) bool {
        return WorkspaceAppRuntime.fileCompletionsDependOnIndex(self, query);
    }

    pub fn isFileIndexLoading(self: *App) bool {
        return self.file_index.currentState() == .loading;
    }

    pub fn isFileIndexFailed(self: *App) bool {
        return self.file_index.currentState() == .failed;
    }

    pub fn refreshFileIndex(self: *App) void {
        if (comptime !host_profile.file_index) return;
        WorkspaceAppRuntime.refreshFileIndex(self);
    }

    pub fn workspaceAccess(self: *App) *app_workspace_runtime.Access {
        return WorkspaceAppRuntime.access(self);
    }

    pub fn workspaceAccessScope(self: *const App) app_workspace_runtime.AccessScope {
        return WorkspaceAppRuntime.scope(self);
    }

    pub fn adoptWorkspaceAccess(self: *App, access: app_workspace_runtime.Access) void {
        WorkspaceAppRuntime.adopt(self, access);
    }

    pub fn installWorkspaceAccess(self: *App, access: *app_workspace_runtime.Access) bool {
        return WorkspaceAppRuntime.install(self, access);
    }

    pub fn refreshWorkspaceAccess(self: *App) app_workspace_runtime.Error!bool {
        return WorkspaceAppRuntime.refreshAvailability(self);
    }

    pub fn isCurrentFileCompletion(
        self: *App,
        indexed: bool,
        path: []const u8,
        kind: file_index_mod.CandidateKind,
    ) bool {
        return WorkspaceAppRuntime.isCurrentFileCompletion(self, indexed, path, kind);
    }

    pub fn modelCompletions(self: *App, query: []const u8, out: [][]const u8) usize {
        self.ensureModelCache();
        return self.model_cache.modelCompletions(query, out);
    }

    pub fn catalogModelCompletion(self: *App, model: []const u8) ?[]const u8 {
        self.ensureModelCache();
        return self.model_cache.catalogModelCompletion(model);
    }

    pub fn pushText(self: *App, agent: *agents.Agent, text: []const u8) !void {
        try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
            .text = @constCast(text),
        } });
        if (comptime host_profile.cooperative_agent) {
            try WorkerAppRuntime.tick(self, agent, app_callbacks.Bindings(App).workerEventHandlers(agent));
            try self.flushRequestedFrame();
        }
    }

    pub fn processQueuedWork(self: *App, agent: *agents.Agent, work: WorkItem, failure_provenance: *?@import("core/output/compaction_activity.zig").ErrorProvenance) !void {
        const result = switch (work) {
            .prompt => |job| AgentAppRuntime.processQueuedPrompt(
                self,
                agent,
                job,
                builtin_gateway.retry_count,
                builtin_gateway.defaultChatUrl(),
                failure_provenance,
            ),
            .compact_context => |task| AgentAppRuntime.processContextCompaction(
                self,
                agent,
                task,
                builtin_gateway.retry_count,
                failure_provenance,
            ),
        };
        result catch |err| {
            if (err == error.TurnFinalizationDeliveryFailed) return;
            return err;
        };
    }

    pub fn executeToolCall(self: *App, agent: *agents.Agent, request: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        if (comptime !host_profile.tools) {
            if (comptime !host_profile.js_host_workspace) {
                return agent_runtime.unavailableHostToolResult(request.result_allocator);
            }
            if (self.workspaceHostInfo() == null) {
                return agent_runtime.unavailableHostToolResult(request.result_allocator);
            }
        }
        return AgentAppRuntime.executeToolCall(self, agent, request, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn executeToolCallWithAdvertised(self: *App, agent: *agents.Agent, request: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        return self.executeToolCall(agent, request);
    }

    pub fn releaseAgentTerminalLease(self: *App, agent: *agents.Agent, session_id: []const u8) !void {
        return AgentAppRuntime.releaseAgentTerminalLease(
            self,
            agent,
            session_id,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
    }

    pub fn stopSteeringDetachedCommands(self: *App, agent: *agents.Agent, turn_id: u64) !void {
        return AgentAppRuntime.stopSteeringDetachedCommands(
            self,
            agent,
            turn_id,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
    }

    pub fn formatToolExecutionErrorForAgent(self: *App, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return app_process_runtime.Runtime(App).formatToolExecutionError(arena, tool_name, err);
    }

    pub fn appendRuntimeContextMessage(self: *App, agent: *agents.Agent, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        try AgentAppRuntime.appendTransientRuntimeContextMessage(self, agent, arena, model, messages, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn appendStaticContextMessage(self: *App, agent: *agents.Agent, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
        try AgentAppRuntime.appendStaticContextMessage(self, agent, arena, messages, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
        if (comptime host_target.is_wasm) {
            try messages.append(arena, .{
                .role = .system,
                .content = browser_capabilities.model_context,
            });
        }
    }

    pub fn writeTranscript(self: *App, text: []const u8, record: bool) !void {
        try self.shell.writeTranscript(self.alloc, &self.metrics, text, record);
    }

    pub fn writeTranscriptClassified(self: *App, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, record, class);
    }

    pub fn writeCompletedToolStatus(
        self: *App,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !void {
        try self.shell.writeCompletedToolStatus(self.alloc, &self.metrics, kind, text, record);
    }

    pub fn writeCompletedToolStatusReturningEntryId(
        self: *App,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !u32 {
        return self.shell.writeCompletedToolStatusReturningEntryId(
            self.alloc,
            &self.metrics,
            kind,
            text,
            record,
        );
    }

    pub fn attachHistoricalToolDetail(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetail(self.alloc, entry_id, call, activity_kind, result);
    }

    pub fn attachHistoricalToolDetailWithLifecycle(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
        lifecycle_id: types.ToolLifecycleId,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetailWithLifecycle(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
            lifecycle_id,
        );
    }

    pub fn attachHistoricalToolDetailAfterCommandOutput(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetailAfterCommandOutput(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn writeHistoricalQuestionResolution(
        self: *App,
        answers: []const types.QuestionAnswer,
    ) !u32 {
        return self.appendQuestionAnswers(answers);
    }

    pub fn attachHistoricalToolCallWithoutResult(
        self: *App,
        entry_id: u32,
        call: types.ToolCall,
    ) !void {
        try self.shell.attachHistoricalToolCallWithoutResult(self.alloc, entry_id, call);
    }

    pub fn attachHistoricalBridgeCall(
        self: *App,
        entry_id: u32,
        tool: []const u8,
        outcome: types.ToolOutcomeKind,
    ) !void {
        try self.shell.attachHistoricalBridgeCall(self.alloc, entry_id, tool, outcome);
    }

    pub fn attachHistoricalMcpToolName(self: *App, entry_id: u32, name: types.McpToolName) !void {
        try self.shell.attachHistoricalMcpToolName(self.alloc, entry_id, name);
    }

    pub fn attachHistoricalCommandOutput(self: *App, entry_id: u32) void {
        self.shell.attachHistoricalCommandOutput(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *App,
        entry_id: u32,
        call: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.shell.attachHistoricalCancelledCommandDetail(
            self.alloc,
            entry_id,
            call,
            command_artifact_handle,
            replayed_output,
        );
    }

    pub fn appendReplaceableTranscriptLine(self: *App, text: []const u8) !u32 {
        return self.shell.appendReplaceableTranscriptLine(self.alloc, &self.metrics, text);
    }

    /// Copies `answers`; the caller keeps its own.
    pub fn appendQuestionAnswers(self: *App, answers: []const types.QuestionAnswer) !u32 {
        return self.shell.appendQuestionAnswers(self.alloc, answers);
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *App, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineClassified(self.alloc, &self.metrics, text, class);
    }

    pub fn appendReplaceableTranscriptLineSilent(self: *App, text: []const u8) !u32 {
        return self.shell.appendReplaceableTranscriptLineSilent(self.alloc, text);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *App, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineSilentClassified(self.alloc, text, class);
    }

    pub fn replaceTrailingTranscriptLine(self: *App, text: []const u8) !bool {
        return self.shell.replaceTrailingTranscriptLine(self.alloc, &self.metrics, text);
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *App, text: []const u8) !bool {
        return self.shell.replaceTrailingTranscriptLineSilent(self.alloc, text);
    }

    pub fn writeDomainNotice(self: *App, notice: types.SemanticNotice, record: bool) !void {
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }

    pub fn writeCommandOutputChunk(self: *App, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        try self.shell.writeCommandOutputChunk(self.alloc, &self.metrics, RenderAppRuntime.shellStyles(), stream, text, record);
    }

    pub fn writeCommandOutputChunkForLifecycle(
        self: *App,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
        record: bool,
    ) !void {
        try self.shell.writeCommandOutputChunkForLifecycle(
            self.alloc,
            &self.metrics,
            RenderAppRuntime.shellStyles(),
            lifecycle_id,
            stream,
            text,
            record,
        );
    }

    pub fn flushCommandOutputSummary(self: *App, record: bool) !void {
        try self.shell.flushCommandOutputSummary(self.alloc, &self.metrics, RenderAppRuntime.shellStyles(), record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(self: *App, lifecycle_id: ?types.ToolLifecycleId, record: bool) !void {
        try self.shell.flushCommandOutputSummaryForLifecycle(
            self.alloc,
            &self.metrics,
            RenderAppRuntime.shellStyles(),
            lifecycle_id,
            record,
        );
    }

    pub fn preparePersistedFileDiff(
        self: *App,
        presentation: types.CommittedFilePresentation,
    ) !agent_runtime.DiffEntryPayload {
        _ = self;
        const diff_mod = @import("core/output/diff.zig");
        return diff_mod.formatPersistedFileChangePayload(
            std.heap.c_allocator,
            presentation,
            persistedDiffStyles(),
        );
    }

    /// Reads the active theme, so it is evaluated at each use.
    fn persistedDiffStyles() @import("core/output/diff.zig").FormatStyles {
        return .{
            .added_fg = ui_render.diff_added_style,
            .removed_fg = ui_render.diff_removed_style,
            .context_fg = ui_render.dim_style,
            .added_marker_fg = ui_render.diff_added_marker_style,
            .removed_marker_fg = ui_render.diff_removed_marker_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .reset = ui_render.reset_style,
        };
    }

    pub fn registerAndEmitDiffBlock(self: *App, agent: *agents.Agent, payload: agent_runtime.DiffEntryPayload) !void {
        const diff_mod = @import("core/output/diff.zig");
        const c_alloc = std.heap.c_allocator;

        const id = agent.next_diff_id;
        var appended = false;
        errdefer if (!appended) diff_mod.freeDiffEntryPayload(c_alloc, payload);

        try agent.diff_entries.append(c_alloc, .{
            .id = id,
            .full = payload.full,
            .deferred = payload.deferred,
        });
        appended = true;
        agent.next_diff_id += 1;

        defer c_alloc.free(payload.preview);
        const wrapped = try diff_mod.wrapWithMarkers(c_alloc, id, payload.preview);
        defer c_alloc.free(wrapped);
        try self.writeTranscriptClassified(wrapped, true, .diff_block);
    }

    pub fn fullTranscriptDiffResolver(self: *App) @import("ui/full_transcript_screen.zig").FullDiffResolver {
        return .{
            .context = self,
            .full_for_marker = fullDiffForMarker,
            .has_full_for_lifecycle = hasFullDiffForLifecycle,
        };
    }

    fn fullDiffForMarker(ctx: *anyopaque, id: u32) ?[]const u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.screenAgent().diff_entries.items) |*entry| {
            if (entry.id != id) continue;
            SessionAppRuntime.materializeDeferredDiff(self, self.screenAgent(), entry, persistedDiffStyles());
            const full = entry.full orelse return null;
            return full.content;
        }
        return null;
    }

    /// Builds a matching deferred resumed edit first, so the answer stays
    /// exact when its saved snapshots are missing.
    fn hasFullDiffForLifecycle(
        ctx: *anyopaque,
        lifecycle_id: types.ToolLifecycleId,
    ) bool {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.screenAgent().diff_entries.items) |*entry| {
            if (entry.deferred) |deferred| {
                if (!deferred.matches(lifecycle_id)) continue;
                SessionAppRuntime.materializeDeferredDiff(self, self.screenAgent(), entry, persistedDiffStyles());
            }
            const full = entry.full orelse continue;
            if (full.lifecycle_id.turn_id != lifecycle_id.turn_id) continue;
            if (std.mem.eql(u8, full.lifecycle_id.call_id, lifecycle_id.call_id)) return true;
        }
        return false;
    }

    pub fn fullTranscriptSidecarCapability(_: *App, agent: *agents.Agent) ?*session_child_store.SessionChildCapability {
        return SessionAppRuntime.childCapability(agent);
    }

    pub fn pacerTailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.shell.applyStagedAssistantTail(self.alloc, tail_id);
    }

    pub fn pacerTailCut(ctx: *anyopaque, tail_id: u64, words: usize) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.shell.applyStagedAssistantTailCut(self.alloc, tail_id, words);
    }

    pub fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        _ = try self.shell.streamAssistantChunk(self.alloc, &self.metrics, text);
    }

    pub fn appendAssistantTable(self: *App, table: assistant_presentation.TablePayload) !void {
        _ = try self.shell.appendAssistantTableOwned(self.alloc, table);
    }

    pub fn appendAssistantCodeBlock(self: *App, block: assistant_presentation.CodeBlockPayload) !void {
        _ = try self.shell.appendAssistantCodeBlockOwned(self.alloc, block);
    }

    pub fn appendAssistantThematicRule(self: *App) !void {
        _ = try self.shell.appendAssistantThematicRule(self.alloc);
    }

    pub fn appendHistoryTurn(self: *App, agent: *agents.Agent, turn: types.HistoryTurn) !void {
        try SessionAppRuntime.appendHistoryTurn(self, agent, turn);
    }

    pub fn persistRuntimePreferences(
        self: *App,
        agent: *agents.Agent,
        patch: app_session_runtime.SessionPreferencePatch,
    ) app_session_runtime.PreferenceCommitResult {
        return SessionAppRuntime.commitRuntimePreferences(self, agent, patch);
    }

    pub fn fastModeModelBound(self: *const App, agent: *const agents.Agent) bool {
        return SessionAppRuntime.fastModeModelBound(self, agent);
    }

    pub fn finishPromptPresentation(self: *App, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
        return app_callbacks.Bindings(App).finishPromptPresentation(self, presentation);
    }

    pub fn pacerFinish(ctx: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *App = @ptrCast(@alignCast(ctx));
        const result = app_callbacks.Bindings(App).finishPromptPresentation(self, presentation);
        if (result == .committed) self.releaseHeldNotifications();
        return result;
    }

    /// Writes a call's Ctrl+O line that the pacer held until its text was
    /// shown. Esc clears the pacer, and a stopped turn's later text never
    /// reaches it, so a line it holds is never of a turn the person stopped.
    pub fn pacerModelCall(ctx: *anyopaque, record: types.ModelCallRecord) anyerror!void {
        try app_worker_runtime.writeModelCallNotice(ctx, App.pacerNotice, record, false);
    }

    fn pacerNotice(ctx: *anyopaque, notice: types.SemanticNotice) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.writeDomainNotice(notice, true);
    }

    pub fn pacerCallbacks(self: *App) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = App.pacerEmit,
            .finish_ctx = self,
            .finish_fn = App.pacerFinish,
            .model_call_fn = App.pacerModelCall,
            .tail_due_fn = App.pacerTailDue,
            .tail_cut_fn = App.pacerTailCut,
        };
    }

    fn nativeClearProbeEligible(self: *const App, agent: *const agents.Agent, byte: u8) bool {
        if (byte < 32 or byte == 127) return false;
        if (io_mod.getenv("TMUX") != null) return false;
        // An alternate-screen surface (full transcript, approval review,
        // catalog menu) owns the terminal cursor. The probe compares against
        // the main-grid footer row, so any response from the alternate screen
        // is a guaranteed false mismatch; never begin while one is active.
        if (self.terminal.alternate_screen_owner != .none) return false;
        if (self.terminal_input_runtime.native_clear_probe.disabled() or
            self.terminal_input_runtime.native_clear_probe.active() or
            self.input_runtime.paste.active() or
            self.terminal_input_runtime.hasPendingTerminalAction() or
            agent.question_prompt.isActive() or
            agent.approval_prompt.isActive() or
            self.auth.apiKeyEntryActive() or
            !self.shell.has_committed_frame or
            !self.shell.footer_viewport.has_frame or
            // After a frame a busy terminal cut, its cursor is not where the
            // footer says until the recovery commits, so a probe would see a
            // clear that never happened.
            !self.shell.terminalHoldsCommittedFrame() or
            self.shell.footer_viewport.cursor.row == 0 or
            self.shell.layout.cols < cursor_probe.confirmation_tag_column or
            !shell_runtime.resizeLifecycleIdle(&self.shell) or
            resize_interlock.resizePending() or
            !self.terminal_input_runtime.terminal_cursor_probe.canBegin())
        {
            return false;
        }
        return true;
    }

    pub fn prepareApiKeyInputBoundary(self: *App) void {
        if (self.terminal_input_runtime.native_clear_probe.active()) {
            const discarded = self.terminal_input_runtime.native_clear_probe.settle().len;
            self.terminal_input_runtime.native_clear_probe.clearSettledInput();
            debug_trace.logf(
                "auth",
                "api key stage discarded native-clear probe input bytes={d}",
                .{discarded},
            );
        }

        self.terminal_input_runtime.terminal_cursor_probe.cancel();
        var discarded: usize = 0;
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |byte| {
            _ = byte;
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
            discarded += 1;
        }
        if (discarded > 0) {
            debug_trace.logf(
                "auth",
                "api key stage discarded cursor-probe input bytes={d}",
                .{discarded},
            );
        }
    }

    fn replayNativeClearProbeInput(self: *App) !void {
        const retained = self.terminal_input_runtime.native_clear_probe.settle();
        defer self.terminal_input_runtime.native_clear_probe.clearSettledInput();
        for (retained, 0..) |retained_byte, index| {
            try self.handleTerminalInputByte(retained_byte);
            if (self.should_exit) {
                const dropped = retained.len - index - 1;
                if (dropped > 0) debug_trace.logf(
                    "native_clear",
                    "native_clear_probe held input dropped bytes={d} reason=exit_requested",
                    .{dropped},
                );
                return;
            }
        }
    }

    fn handleTerminalInputByte(self: *App, byte: u8) !void {
        try InputAppRuntime.handleTerminalByteAcrossSessionTransition(
            self,
            byte,
            input_limits,
            max_prompt_history,
        );
    }

    fn routeTerminalInputIngress(
        self: *App,
        initial_ingress: input_action.TerminalInputIngress,
    ) !void {
        var ingress = initial_ingress;
        while (true) {
            const replay_byte = try InputAppRuntime.handleTerminalInputIngressWithLimits(
                self,
                ingress,
                input_limits,
                max_prompt_history,
            );
            const replay = replay_byte orelse return;
            const context = try InputAppRuntime.prepareTerminalDecode(self, self.screenAgent()) orelse return;
            ingress = self.terminal_input_runtime.decodeReplayedTerminalByte(replay, context);
        }
    }

    fn finishNativeClearProbe(self: *App, reset_visual_epoch: bool) !void {
        if (reset_visual_epoch) {
            _ = try RenderAppRuntime.resetVisualEpoch(self, .native_clear_probe);
        }
        try self.replayNativeClearProbeInput();
    }

    fn retainDeferredNativeClearProbeInput(self: *App) !bool {
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |deferred| {
            if (!self.terminal_input_runtime.native_clear_probe.canRetainBytes(1)) {
                std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
                try self.finishNativeClearProbe(false);
                try self.handleTerminalInputByte(deferred);
                while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |remaining| {
                    std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
                    try self.handleTerminalInputByte(remaining);
                    if (self.should_exit) break;
                }
                if (self.should_exit) self.dropDeferredNativeClearProbeInput();
                return false;
            }
            try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, &.{deferred});
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
        }
        return true;
    }

    /// Once fx exits, the cursor probe's deferred bytes are never handled:
    /// drops them and traces how many, never the bytes.
    fn dropDeferredNativeClearProbeInput(self: *App) void {
        var dropped: usize = 0;
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |_| {
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
            dropped += 1;
        }
        if (dropped > 0) debug_trace.logf(
            "input",
            "cursor probe deferred input dropped bytes={d} reason=quit",
            .{dropped},
        );
    }

    fn beginNativeClearProbe(self: *App, byte: u8) !bool {
        if (!self.nativeClearProbeEligible(self.screenAgent(), byte)) return false;

        const expected_row = self.shell.footer_viewport.cursor.row;
        try self.terminal_input_runtime.native_clear_probe.begin(self.alloc, expected_row, byte);
        self.terminal_input_runtime.terminal_cursor_probe.begin(
            .ansi_tagged,
            io_mod.milliTimestamp() + cursor_probe.response_idle_timeout_ms,
        ) catch {
            try self.replayNativeClearProbeInput();
            return true;
        };
        self.terminal.requestResizeCursorPosition(.ansi_tagged) catch |err| {
            self.terminal_input_runtime.terminal_cursor_probe.cancel();
            self.terminal_input_runtime.native_clear_probe.disable(false);
            debug_trace.logf("native_clear", "native_clear_probe_write_failed err={s}", .{@errorName(err)});
            try self.replayNativeClearProbeInput();
            return true;
        };
        debug_trace.logf(
            "native_clear",
            "native_clear_probe requested expected_row={d}",
            .{expected_row},
        );
        return true;
    }

    fn handleNativeClearProbeInput(self: *App, byte: u8) !void {
        self.terminal_input_runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
        switch (self.terminal_input_runtime.terminal_cursor_probe.feed(byte)) {
            .pending => {},
            .position => |position| {
                const expected_row = self.terminal_input_runtime.native_clear_probe.expectedRow();
                // A frame cut while the probe waited leaves the cursor away
                // from the footer: the report says nothing about a clear.
                const holds_frame = self.shell.terminalHoldsCommittedFrame();
                const reset_visual_epoch = position.row != expected_row and holds_frame;
                debug_trace.logf(
                    "native_clear",
                    "native_clear_probe {s} expected_row={d} observed_row={d}",
                    .{ if (reset_visual_epoch) "mismatch" else if (position.row != expected_row) "ignored_after_cut" else "match", expected_row, position.row },
                );
                try self.finishNativeClearProbe(reset_visual_epoch);
            },
            .late_response => {
                debug_trace.logf("native_clear", "native_clear_probe_late_response_discarded", .{});
            },
            .forward => |forwarded| {
                if (self.terminal_input_runtime.native_clear_probe.canRetainBytes(forwarded.slice().len)) {
                    try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, forwarded.slice());
                    return;
                }

                _ = self.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
                self.terminal_input_runtime.native_clear_probe.disable(true);
                debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
                if (try self.retainDeferredNativeClearProbeInput()) {
                    try self.finishNativeClearProbe(false);
                }
                try self.handleForwardedProbeInput(forwarded.slice());
            },
        }
    }

    fn collectNativeClearProbeFacts(self: *App) !void {
        switch (InputAppRuntime.pollCursorProbe(self, io_mod.milliTimestamp())) {
            .none => {},
            .probe_timed_out => {
                self.terminal_input_runtime.native_clear_probe.disable(true);
                debug_trace.logf("native_clear", "native_clear_probe_timeout", .{});
                if (!try self.retainDeferredNativeClearProbeInput()) {
                    debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
                    return;
                }
                try self.finishNativeClearProbe(false);
            },
            .late_window_expired => {
                self.terminal_input_runtime.native_clear_probe.finishLateResponse();
                debug_trace.logf("native_clear", "native_clear_probe_late_window_expired", .{});
            },
        }
    }

    /// The theme monitor decides on a report, a deadline, or a query by
    /// whether the terminal holds fx's background, so it reads the committed
    /// shadow first (`tests/tla/theme/TerminalColors.tla` Observe), and so
    /// does a switch that writes its query at once
    /// (`app_render_runtime.zig` `watchTerminalMode`).
    pub fn noteOwnBackground(self: *App) void {
        const own_background = if (self.shell.shadow_vt) |shadow| shadow.default_background != null else false;
        self.terminal_input_runtime.terminal_theme_monitor.noteOwnBackground(own_background);
    }

    fn collectThemeFacts(self: *App) !void {
        const now_ms = io_mod.milliTimestamp();
        self.noteOwnBackground();
        InputAppRuntime.pollThemeMonitor(self, now_ms);
        // A theme another surface chose, or an edit to the active theme's
        // file, pins included.
        if (!self.sessionPickerOpenHoldsTheme()) app_theme_runtime.Runtime(App).collect(self, now_ms);

        // A configured light|dark pin (FX_THEME or the settings "theme" key)
        // locks the variant; keep owning protocol bytes (monitor started) but
        // never query or apply live theme updates. Custom theme files stay
        // live: updates re-resolve the theme pair.
        if (ui_render.themeInputLocked()) {
            _ = self.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate();
            return;
        }

        if (self.sessionPickerOpenHoldsTheme()) {
            self.terminal_input_runtime.terminal_theme_monitor.holdSettledUpdate("session_picker_open");
        } else if (self.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate()) |update| {
            debug_trace.logf("theme", "theme_update_settled light={s} rgb={s}", .{
                if (update.light) "true" else "false",
                if (update.rgb == null) "fallback" else "terminal",
            });
            try RenderAppRuntime.applyThemeUpdate(self, update.light, update.rgb);
        }
        if (InputAppRuntime.terminalPasteActive(self) or
            self.terminal_input_runtime.native_clear_probe.active() or
            self.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
        {
            return;
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeHeldSchemeRequest()) {
            // What a switch held during a paste or the probe, sent before the
            // read it left here, so the read's guess waits for the report.
            debug_trace.logf("theme", "theme_held_writes_sent", .{});
            self.terminal.enableThemeNotifications() catch |err| {
                debug_trace.logf("theme", "theme_notification_enable_failed err={s}", .{@errorName(err)});
            };
            self.terminal.requestThemeColorScheme() catch |err| {
                debug_trace.logf("theme", "theme_color_scheme_query_failed err={s}", .{@errorName(err)});
            };
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeQueryRequest(now_ms)) |request| {
            debug_trace.logf("theme", "theme_query_requested kind={s}", .{@tagName(request)});
            const query_result = switch (request) {
                .response_fence => self.terminal.requestThemeResponseFence(),
                .background => self.terminal.requestThemeBackground(),
            };
            query_result catch |err| {
                self.terminal_input_runtime.terminal_theme_monitor.failQuery(now_ms);
                debug_trace.logf("theme", "theme_query_failed kind={s} err={s}", .{
                    @tagName(request),
                    @errorName(err),
                });
            };
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeRearmRequest(now_ms)) {
            debug_trace.logf("theme", "theme_notifications_rearmed", .{});
            self.terminal.enableThemeNotifications() catch |err| {
                debug_trace.logf("theme", "theme_notification_enable_failed err={s}", .{@errorName(err)});
            };
            self.terminal.requestThemeColorScheme() catch |err| {
                debug_trace.logf("theme", "theme_color_scheme_query_failed err={s}", .{@errorName(err)});
            };
        }
    }

    fn collectBracketedPasteFacts(self: *App) void {
        if (!self.terminal_input_runtime.bracketed_paste_rearm.take(io_mod.milliTimestamp())) return;
        self.terminal.enableBracketedPaste(self.terminal_input_runtime.paste_events_enabled) catch |err| {
            debug_trace.logf("input", "bracketed_paste_rearm_failed err={s}", .{@errorName(err)});
        };
    }

    fn collectHiddenPendingSubmissionInContext(_: void, self: *App, agent: *agents.Agent) anyerror!void {
        InputSubmitRuntime.collectHiddenPendingSubmissionFacts(self, agent);
    }

    pub fn loopCollectFacts(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;

        if (comptime !host_target.is_wasm) {
            if (self.file_index.joinThreadIfDone(std.heap.c_allocator)) {
                self.shell.render_requests.request(.footer);
            }
            switch (try self.pollSkillsRefresh()) {
                .none, .unchanged => {},
                .adopted, .failed => self.shell.render_requests.request(.footer),
            }
            try app_commands.Handlers(App).collectSkillsRefreshFacts(self, self.screenAgent());
            self.collectDraftSkillRefresh();
        }
        if (comptime host_profile.native_auth) {
            // Settle a deferred launch credential before admitting prompts.
            try AuthAppRuntime.collectStartupCredentialFacts(self);
            AuthAppRuntime.collectDeferredStartupInventory(self);
        }
        if (comptime host_profile.durable_sessions) {
            SessionAppRuntime.collectInterruptedTurnHint(self);
            SessionAppRuntime.renameRexSessionAfterFirstFrame(self);
            try SessionAppRuntime.pollPendingInputRestore(self, self.screenAgent());
        }
        // Before the submit facts: a held prompt starts with the settings the gate decided in this same tick (R2.1).
        try app_commands.Handlers(App).collectHookGateFacts(self);
        InputSubmitRuntime.collectPendingSubmissionFacts(self, self.screenAgent());
        // After the agent on screen, so a hidden prompt reads the credential that agent's check chose.
        try AgentsAppRuntime.visitHiddenWaitingPrompts(self, {}, collectHiddenPendingSubmissionInContext);
        try InputSubmitRuntime.collectLaunchPromptFacts(self, max_prompt_history);
        InputAppRuntime.collectFilePickerFacts(self, self.screenAgent());
        if (comptime !host_target.is_wasm) try InputAppRuntime.collectClipboardImageFacts(self);

        try self.collectThemeFacts();
        self.collectBracketedPasteFacts();
        if (comptime !host_target.is_wasm) try TerminalClipboardAppRuntime.collectFacts(self);

        if (comptime !host_target.is_wasm) {
            UpgradeAppRuntime.collectUpgradeFacts(self);
        }
        app_permission_runtime.Runtime(App).tick(
            self,
            app_permission_runtime.monotonicMillis(),
        );
        InstancesAppRuntime.syncRecord(self);
        if (comptime !host_target.is_wasm) {
            ControlAppRuntime.tick(self);
        }

        if (try self.model_cache.pollLoadTransition(self.input_runtime.edit_state.input.items)) {
            TokenPassCheckRuntime.observeCatalog(self);
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        // A launch's --model waits for its catalog before a session keeps it.
        if (try app_session_runtime.Runtime(App).settleLaunchPair(self, &self.main_agent)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        for (self.child_agents.items) |child| {
            if (try app_session_runtime.Runtime(App).settleLaunchPair(self, &child.agent)) {
                RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
            }
        }
        if (try app_commands.Handlers(App).collectHeldModelQueryFacts(self, self.screenAgent())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectUsageDashboardFacts(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectInfoPanelFacts(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (comptime !build_options.libfx) try app_commands.Handlers(App).collectModFacts(self);
        try app_commands.Handlers(App).collectMcpHostFacts(self, self.screenAgent());
        try app_commands.Handlers(App).collectHookVerbFacts(self);
        try app_commands.Handlers(App).collectFolderTrustFacts(self);
        try app_commands.Handlers(App).collectTraceFacts(self);
        if (self.launch_completion.refresh(self.alloc, self.input_runtime.edit_state.input.items, io_mod.homeDir(), self.workspace_root, self.instances.seed.launchDefaults())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (self.theme_catalog.collect(self.alloc, self.input_runtime.edit_state.input.items, @import("core/themes/themes.zig").markedValue())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        try app_commands.Handlers(App).collectShellSnapshotFacts(self);
        try app_commands.Handlers(App).collectCreditsFacts(self);
        if (try TokenPassCheckRuntime.collect(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (comptime host_profile.native_auth or host_profile.js_host_auth) {
            try AuthAppRuntime.collectProviderPreparationFacts(self, self.screenAgent());
            try AuthAppRuntime.collectSourceInventoryFacts(self, self.screenAgent());
            try AuthAppRuntime.collectSignInFacts(self, self.screenAgent());
        }
        if (comptime host_profile.native_auth) {
            try AuthAppRuntime.collectApiKeySaveFacts(self, self.screenAgent());
            try AuthAppRuntime.collectRemoteRevocationFacts(self);
            try AuthAppRuntime.collectTeamListFacts(self);
        }
        try self.processNextCooperativePrompt(self.screenAgent());

        const cols_before_resize = self.shell.layout.cols;
        if (self.terminal_input_runtime.native_clear_probe.active() or
            self.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
        {
            try self.collectNativeClearProbeFacts();
        } else {
            shell_runtime.collectResizeFacts(
                self.terminal,
                &self.shell,
                &self.metrics,
                &self.terminal_input_runtime.terminal_cursor_probe,
                &resize_interlock,
                footer_rows,
                resize_debounce_ms,
                !InputAppRuntime.terminalPasteActive(self) and !self.auth.apiKeyEntryActive(),
            ) catch |err| {
                // A size fx cannot read or draw before the first frame keeps
                // the launch layout; after it, `handleInvalidResize` holds frames.
                if (!ui_terminal.isInvalidLayoutError(err)) return err;
            };
        }
        // Terminal width changed with the modal open, so the footer
        // panel needs to re-wrap labels and descriptions.
        if (self.screenAgent().question_prompt.isActive() and cols_before_resize != self.shell.layout.cols) {
            self.shell.render_requests.request(.modal);
        }
        if (cols_before_resize != self.shell.layout.cols) {
            self.input_runtime.vertical_navigation.reset();
        }

        if (comptime !host_target.is_wasm) {
            try SessionAppRuntime.pollSessionPicker(self, self.screenAgent());
            if (try AgentsAppRuntime.pollSessionTitles(self)) {
                RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
            }
            // A parent's `close` leaves its subagent's agent for the loop to drop.
            const dropped = AgentsAppRuntime.dropClosedSubagents(self) catch |err| blk: {
                debug_trace.logf("host", "closed subagents not dropped err={s}", .{@errorName(err)});
                break :blk false;
            };
            if (dropped) RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (self.shell.transcript_archive_request) |back| {
            // A Ctrl+O page needs an older compaction cycle from the log,
            // which a background thread reads.
            SessionAppRuntime.loadTranscriptArchive(self, self.screenAgent(), back) catch |err| {
                debug_trace.logf("full_transcript_cache", "archive_load_failed back={d} err={s}", .{ back, @errorName(err) });
                if (err == error.TranscriptArchiveDamaged) self.shell.damageTranscriptArchive() else self.shell.failTranscriptArchive();
                RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
            };
        }
        const archive_installed = SessionAppRuntime.pollTranscriptArchive(self, self.screenAgent()) catch |err| blk: {
            debug_trace.logf("full_transcript_cache", "archive_load_failed err={s}", .{@errorName(err)});
            if (err == error.TranscriptArchiveDamaged) self.shell.damageTranscriptArchive() else self.shell.failTranscriptArchive();
            break :blk true;
        };
        if (archive_installed and self.shell.fullTranscriptActive()) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        try self.shell.prewarmFullTranscriptPage(
            self.fullTranscriptSidecarCapability(self.screenAgent()),
            self.fullTranscriptDiffResolver(),
        );
        if (try self.shell.pollFullTranscriptPageLoad()) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        if (!self.shell.fullTranscriptActive() and
            self.shell.takeReadyFullTranscriptOpen() and
            self.terminal.alternate_screen_owner == .none and
            !self.screenAgent().approval_prompt.isActive())
        {
            try app_lifecycle.openFullTranscript(
                self.alloc,
                &self.terminal,
                &self.shell,
                &self.metrics,
            );
            debug_trace.logf(
                "full_transcript",
                "depth_transition from=inline to=full route=root trigger=ctrl_o",
                .{},
            );
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        if (self.shell.takeFullTranscriptPreparationFailure()) {
            if (self.shell.fullTranscriptActive()) {
                try app_lifecycle.closeFullTranscript(
                    self.alloc,
                    &self.terminal,
                    &self.shell,
                    &self.metrics,
                );
            }
            try self.writeDomainNotice(.{
                .topic = "transcript",
                .tone = .@"error",
                .body = "Full transcript preparation failed. The reader was closed instead of showing stale content.",
            }, true);
        }
        const input_now_ms = io_mod.milliTimestamp();
        try InputAppRuntime.expireTerminalInputGestures(self, self.screenAgent(), input_now_ms);
        try InputAppRuntime.endStalledContinuation(self, self.screenAgent(), input_now_ms);
        const terminal_input = InputAppRuntime.flushQuietTerminalAction(self, input_now_ms, input_escape_timeout_ms);
        try self.routeTerminalInputIngress(terminal_input);
        // Posts go first, before any agent's events, the shown one's too. A
        // message carries who started the turn that sent it
        // (`messageStartedBy`), so it stays right when that turn's end is
        // handled first.
        AgentsAppRuntime.takePosts(self);
        if (comptime !host_target.is_wasm) {
            if (self.monitor_enabled) MonitorAppRuntime.tick(self);
        }
        try tickAgentInContext({}, self, self.screenAgent());
        // Every other agent keeps working while it is hidden, each handled in
        // its own context.
        try AgentsAppRuntime.tickChildren(self, {}, tickAgentInContext);
        AgentsAppRuntime.noteFinishedTurns(self);
        self.releaseHeldNotifications();
        AgentsAppRuntime.settleChildRuns(self);
        AgentsAppRuntime.settleLentQuestion(self);
        AgentsAppRuntime.settleModelChoiceTarget(self);
        AgentsAppRuntime.settleLentWaitCard(self);
        AgentsAppRuntime.lendPrompt(self);
        AgentsAppRuntime.reportSubagentStatus(self);
        HerdrAppRuntime.reconcile(self);
        SessionAppRuntime.reportProgramResume(self);
        SessionAppRuntime.noticeRexRule(self);
    }

    /// Gives a subagent's question lent to main's prompt back to it, before
    /// main's own question or session change takes the prompt.
    pub fn returnLentQuestion(self: *App) void {
        _ = AgentsAppRuntime.returnQuestion(self);
    }

    /// Gives the wait card a view holds back to its subagent, before a menu,
    /// the alternate screen or another screen takes the footer.
    pub fn returnLentWaitCard(self: *App) void {
        _ = AgentsAppRuntime.returnWaitCard(self);
    }

    /// Whether the view on screen shows a wait card.
    pub fn waitCardShows(self: *const App) bool {
        return self.wait_card_lender != null;
    }

    /// The open agent at address `key`, or null once it closed.
    pub fn openAgentAt(self: *App, key: usize) ?*agents.Agent {
        return AgentsAppRuntime.openAgentAt(self, key);
    }

    /// Whether `agent`'s request waits for the person right now, which is when
    /// a picker's choice for it continues that request.
    pub fn requestWaitsForUser(self: *App, agent: *agents.Agent) bool {
        return AgentsAppRuntime.agentRequestWaitsForUser(self, agent);
    }

    /// Runs the choice the person pressed on the card, in the context of the
    /// subagent that waits. False when no card shows.
    pub fn answerWaitCard(self: *App, choice: wait_card.Choice) !bool {
        return AgentsAppRuntime.answerWaitCard(self, choice);
    }

    /// Opens the model picker for `agent`, so a subagent's wait changes its
    /// own model from the view the person is on.
    pub fn openModelPickerFor(self: *App, agent: *agents.Agent) !void {
        try input_completion_runtime.CompletionRuntime(App).openModelPickerForAgent(self, agent, "card_model_picker");
    }

    /// Tells main that a subagent's question prompt waits for the person, with
    /// the fixed reason of its source and none of its text.
    pub fn noteChildQuestionPrompt(self: *App, agent: *agents.Agent, source: worker_runtime.QuestionPromptSource) void {
        AgentsAppRuntime.noteChildQuestionPrompt(self, agent, source);
    }

    /// Whether `agent`'s own wait is for a sign-in, hidden or on screen.
    pub fn agentWaitsForSignIn(self: *App, agent: *agents.Agent) bool {
        return AgentsAppRuntime.agentWaitsForSignIn(self, agent);
    }

    /// `agent`'s fast mode, and the setter the model picker uses so a
    /// subagent's choice never changes the screen's mode.
    pub fn fastModeOf(self: *App, agent: *const agents.Agent) bool {
        return AgentsAppRuntime.fastModeOf(self, agent);
    }

    pub fn setFastModeFor(self: *App, agent: *agents.Agent, enabled: bool) void {
        AgentsAppRuntime.setFastModeFor(self, agent, enabled);
    }

    /// True while main's prompt holds a subagent's question.
    pub fn questionLentToMain(self: *const App) bool {
        return self.question_lender != null;
    }

    /// Runs an answer or cancel of the question on main's screen in the
    /// context of the subagent that asked it. False for main's own question.
    pub fn answerLentQuestion(self: *App, comptime body: fn (*App, *agents.Agent) anyerror!void) !bool {
        return AgentsAppRuntime.answerLentQuestion(self, body);
    }

    /// Readies the subagent on screen, if any, for a turn the user starts
    /// there, which then runs as main's does. True when it admitted one.
    pub fn prepareSubagentOnScreen(self: *App, agent: *agents.Agent) !bool {
        return AgentsAppRuntime.prepareOwnTurn(self, agent);
    }

    /// Opens the work for the turn `prepareSubagentOnScreen` admitted, once
    /// the user's text is queued.
    pub fn openSubagentTurnWork(self: *App, prompt_turn_id: ?u64) void {
        AgentsAppRuntime.openOwnTurnWork(self, prompt_turn_id);
    }

    /// `/launch`: another instance on the host, shown.
    pub fn launchInstance(self: *App, profile_name: ?[]const u8) !void {
        try InstancesAppRuntime.launchAndShow(self, profile_name);
    }

    /// The instances startup was asked for after the first one.
    pub fn launchStartupInstances(self: *App) void {
        InstancesAppRuntime.launchStartupInstances(self);
    }

    /// `/close`: the instance on screen and its subagents.
    pub fn closeInstanceOnScreen(self: *App) !void {
        try InstancesAppRuntime.closeOnScreen(self);
    }

    /// ↓, Ctrl+X, and `/agents`: opens the agent list in place of any other
    /// footer menu or panel.
    pub fn openAgentsMenu(self: *App) !void {
        // The list may show another instance, and a hidden one is never
        // polled, so the session picker closes too
        // (`tests/tla/session_picker/SessionOpen.tla` SwitchAway).
        app_commands.Handlers(App).closeFooterMenus(self);
        try AgentsAppRuntime.openMenu(self);
    }

    /// Closes the menus that hold `agent`'s composer and set its draft aside
    /// in the input runtime, its session picker and the open its row runs
    /// too (`app_commands.closeComposerMenusOf`).
    pub fn closeComposerMenusOf(self: *App, agent: *agents.Agent, reason: []const u8) void {
        app_commands.Handlers(App).closeComposerMenusOf(self, agent, reason);
    }

    /// An agent switch closes the sign-in picker and the `/provider` key
    /// field (`input_completion_runtime.closeAuthForScreenChange`).
    pub fn closeAuthForScreenChange(self: *App) void {
        input_completion_runtime.CompletionRuntime(App).closeAuthForScreenChange(self);
    }

    /// The `$` skill list follows the draft that came into the composer.
    pub fn syncSkillListToDraft(self: *App) void {
        InputAppRuntime.syncSkillListToDraft(self);
    }

    /// The auth picker takes the footer and Enter on the instance on screen,
    /// whichever request or command opened it.
    fn closeComposerMenusForAuthPicker(context: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context));
        self.closeComposerMenusOf(if (self.agent_on_screen) |child| &child.agent else &self.main_agent, "auth_picker_opened");
    }

    pub fn closeAgentsMenu(self: *App) void {
        _ = AgentsAppRuntime.closeMenu(self);
    }

    /// The instance list as the footer draws it now.
    pub fn agentsMenuProjection(self: *App) render_input.AgentsMenuProjection {
        return AgentsAppRuntime.menuProjection(self);
    }

    /// Applies profile `name` to instance `agent`.
    pub fn applyInstanceProfile(self: *App, agent: *agents.Agent, name: []const u8) !void {
        if (comptime host_profile.tools) {
            try ProfileAppRuntime.applyProfile(self, agent, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            try ProfileAppRuntime.reportProfile(self, agent, "instance");
        }
    }

    /// Puts the first instance in profile `name` after startup, as
    /// `--profile` would have: its tools, prompt, and permission mode.
    pub fn applyFirstInstanceProfile(self: *App, name: []const u8) !void {
        if (comptime host_profile.tools) {
            try ProfileAppRuntime.applyLaunchProfile(self, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            try ProfileAppRuntime.applyLaunchMode(self);
        }
    }

    /// Instance `agent`'s permission mode: its profile's own, else `parent`.
    /// A mode the launch named wins for the launch's own instances, as for
    /// the first (`applyLaunchMode`), but not for a `/launch <name>`.
    pub fn instanceProfileMode(self: *App, agent: *agents.Agent, parent: PermissionMode, starter: app_instances_runtime.Starter) PermissionMode {
        const profile_mode = ProfileAppRuntime.profileMode(agent, "instance", parent);
        return switch (starter) {
            .startup => ProfileAppRuntime.launchModeOver(self, profile_mode),
            .later_launch => profile_mode,
        };
    }

    /// The footer's agent indicator, such as "fx 2/3 ↓".
    pub fn footerAgentLabel(self: *App) []const u8 {
        return AgentsAppRuntime.footerIndicator(self);
    }

    /// True while a subagent, not an instance, is on screen.
    pub fn subagentOnScreen(self: *const App) bool {
        const on_screen = self.agent_on_screen orelse return false;
        return on_screen.agent.role == .subagent;
    }

    /// The instance a notice on a subagent's screen points back to.
    pub fn subagentHome(self: *App, name_buf: []u8) ?AgentsAppRuntime.Home {
        return AgentsAppRuntime.homeOfScreen(self, name_buf);
    }

    /// The trace name of the agent on screen: `main` or the subagent's id.
    pub fn screenAgentId(self: *const App) []const u8 {
        return if (self.agent_on_screen) |child| child.id else "main";
    }

    /// The session id of subagent `agent`, or null for an instance.
    pub fn subagentIdOf(self: *App, agent: *const agents.Agent) ?[]const u8 {
        if (agent.role != .subagent) return null;
        for (self.child_agents.items) |child| {
            if (&child.agent == agent) return child.id;
        }
        return null;
    }

    /// Notes that subagent `agent`'s approval or question just showed, so
    /// the instance's screen shows its tree's prompts oldest first.
    pub fn notePromptAsked(self: *App, agent: *const agents.Agent, kind: AgentsAppRuntime.PromptKind) void {
        AgentsAppRuntime.notePromptAsked(self, agent, kind);
    }

    /// The person answered a subagent's request on its own screen, so its
    /// registry binding goes with it and main's later answer reads that it no
    /// longer waits.
    pub fn withdrawAnsweredApproval(self: *App, agent: *agents.Agent) void {
        AgentsAppRuntime.withdrawAnsweredApproval(self, agent);
    }

    /// Whether `agent` keeps its approval prompt this pass,
    /// because an approval is lent between main and a subagent.
    pub fn keepLentApproval(self: *App, agent: *agents.Agent, pending: ?permission_request.PermissionRequest) bool {
        return AgentsAppRuntime.keepLentApproval(self, agent, pending);
    }

    /// The id of the subagent whose approval main's prompt shows, while main
    /// is on screen, or null for main's own.
    pub fn lentApproval(self: *App) ?[]const u8 {
        const child = AgentsAppRuntime.lentApproval(self, self.screenAgent()) orelse return null;
        return child.id;
    }

    /// The worker that owns the approval on screen: the subagent's while its
    /// request is lent to that screen, else the screen agent's own.
    pub fn approvalWorker(self: *App, agent: *agents.Agent) *WorkerRuntime {
        return AgentsAppRuntime.approvalWorker(self, agent);
    }

    /// Runs a cancel of the approval on main's screen in the context of the
    /// subagent it came from. False for main's own approval.
    pub fn answerLentApproval(self: *App, agent: *agents.Agent, comptime body: fn (*App, *agents.Agent) anyerror!void) !bool {
        return AgentsAppRuntime.answerLentApproval(self, agent, body);
    }

    pub fn subagentDisplayName(self: *App, id: []const u8) []const u8 {
        const child = AgentsAppRuntime.findChild(self, id) orelse return id;
        return child.displayName();
    }

    /// The view's name for `agent`, for a notice about a subagent's own
    /// change made from another view.
    pub fn agentNameOf(self: *App, agent: *const agents.Agent) []const u8 {
        return AgentsAppRuntime.agentNameOf(self, agent);
    }

    /// The footer note for a hidden agent waiting on the user.
    pub fn hiddenAgentWaitingNote(self: *App, buf: []u8) []const u8 {
        return AgentsAppRuntime.waitingNote(self, buf);
    }

    /// The footer note for hidden subagents working, such as
    /// "1 subagent working".
    pub fn hiddenAgentWorkingNote(self: *App, buf: []u8) []const u8 {
        return AgentsAppRuntime.workingNote(self, buf);
    }

    /// The activity row while the agent on screen waits on its subagents.
    pub fn subagentWaitStatus(self: *App) app_agents_runtime.SubagentWait {
        return AgentsAppRuntime.subagentWaitStatus(self);
    }

    /// How many subagents the agent on screen waits on while idle.
    pub fn subagentWaitCount(self: *App) usize {
        return AgentsAppRuntime.subagentWaitCount(self);
    }

    fn tickAgentWorkerOnce(
        self: *App,
        agent: *agents.Agent,
        handlers: app_worker_runtime.WorkerEventHandlers,
    ) anyerror!void {
        if (comptime host_target.is_wasm) {
            try WorkerAppRuntime.tick(self, agent, handlers);
        } else {
            // Past the budget the drain puts the rest back, so the loop reads
            // keys and paints before applying them.
            try WorkerAppRuntime.tickWithinBudget(self, agent, handlers, app_worker_runtime.interactive_drain_budget_ns);
        }
    }

    /// Handles the events and paced text of the agent in context.
    fn tickAgentInContext(_: void, self: *App, agent: *agents.Agent) anyerror!void {
        // An agent's session can start while another's transcript is on
        // screen; its transcript window starts the first time its own is.
        SessionAppRuntime.ensureTranscriptWindow(self, agent);
        const was_paused_by_prompt = app_callbacks.Bindings(App).pacerPausedByPrompt(self, agent);
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(agent);
        AgentAppRuntime.serviceMcpCallBuilds(self, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
        try tickAgentWorkerOnce(self, agent, handlers);
        const now_paused_by_prompt = app_callbacks.Bindings(App).pacerPausedByPrompt(self, agent);
        if (!was_paused_by_prompt and now_paused_by_prompt and agent.worker.hasPendingEvents()) {
            try tickAgentWorkerOnce(self, agent, handlers);
        }
        const now_ns = io_mod.nanoTimestamp();
        if (!now_paused_by_prompt) {
            try self.pacer.tick(self.alloc, now_ns, self.pacerCallbacks());
        } else {
            self.pacer.pause(now_ns);
        }
    }

    pub fn loopCommitFrame(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        defer SessionAppRuntime.finishDeferredSessionInputReplay(self, self.screenAgent());
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;
        if (self.terminal_input_runtime.native_clear_probe.active()) return;
        _ = self.admitPendingResizeSignal("post_input");
        InputAppRuntime.prepareFilePicker(self, self.screenAgent());
        if (comptime !host_target.is_wasm) {
            if (self.shell.sessionScrollbackHandoffPending()) {
                try SessionAppRuntime.settlePendingLiveSessionTransition(self, self.screenAgent());
                if (self.shell.sessionScrollbackHandoffPending()) return;
            }
        }
        _ = try InputAppRuntime.flushDeferredSessionInput(self, input_limits, max_prompt_history);
        if (self.should_exit) return;
        if (!InputAppRuntime.holdFrameForFileListing(self, self.screenAgent(), app_permission_runtime.monotonicMillis())) try self.flushRequestedFrame();
        if (comptime !host_target.is_wasm) {
            try SessionAppRuntime.settlePendingLiveSessionTransition(self, self.screenAgent());
            if (try InputAppRuntime.flushDeferredSessionInput(self, input_limits, max_prompt_history)) try self.flushRequestedFrame();
        }
    }

    pub fn admitPendingApprovalResize(self: *App) bool {
        return self.admitPendingResizeSignal("approval_input");
    }

    pub fn claimApprovalAffirmative(_: *App) bool {
        return resize_interlock.claimAffirmative();
    }

    pub fn releaseApprovalAffirmative(_: *App) void {
        resize_interlock.releaseAffirmative();
    }

    pub fn admitPendingResizeSignal(self: *App, source: []const u8) bool {
        return shell_runtime.admitResizeSignal(
            &self.shell,
            &resize_interlock,
            io_mod.milliTimestamp(),
            resize_debounce_ms,
            source,
        );
    }

    fn handleCursorDeferredInputByte(self: *App, byte: u8) !void {
        if (self.terminal_input_runtime.native_clear_probe.active()) {
            if (self.terminal_input_runtime.native_clear_probe.canRetainBytes(1)) {
                try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, &.{byte});
                return;
            }

            _ = self.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
            self.terminal_input_runtime.native_clear_probe.disable(true);
            debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
            try self.finishNativeClearProbe(false);
        }
        try self.handleTerminalInputByte(byte);
    }

    fn routeActivePasteTransportByte(self: *App, byte: u8) !bool {
        return InputAppRuntime.routeActivePasteIngressByteWithLimits(
            self,
            byte,
            input_limits,
            max_prompt_history,
        );
    }

    fn handleAfterThemeMonitorByte(self: *App, byte: u8) !void {
        if (try self.routeActivePasteTransportByte(byte)) return;
        if (!self.terminal_input_runtime.terminal_cursor_probe.interceptsInput()) {
            if (try self.beginNativeClearProbe(byte)) return;
            try self.handleTerminalInputByte(byte);
            return;
        }

        if (self.terminal_input_runtime.native_clear_probe.active()) {
            try self.handleNativeClearProbeInput(byte);
            return;
        }

        self.terminal_input_runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
        switch (self.terminal_input_runtime.terminal_cursor_probe.feed(byte)) {
            .pending => {},
            .position => |position| {
                shell_runtime.completeResizeCursorProbe(&self.shell, position);
            },
            .late_response => {
                if (self.terminal_input_runtime.native_clear_probe.awaitingLateResponse()) {
                    self.terminal_input_runtime.native_clear_probe.finishLateResponse();
                    debug_trace.logf("native_clear", "native_clear_probe_late_response_discarded", .{});
                } else {
                    debug_trace.logf("resize", "cursor_measure_late_response_discarded", .{});
                }
            },
            .forward => |forwarded| try self.handleForwardedProbeInput(forwarded.slice()),
        }
    }

    /// Handles the bytes a cursor probe forwards, and traces the rest once
    /// one of them ends fx.
    fn handleForwardedProbeInput(self: *App, batch: []const u8) !void {
        for (batch, 0..) |byte, index| {
            try self.handleTerminalInputByte(byte);
            if (self.should_exit) {
                traceForwardedDropAfterExit("cursor probe", batch.len - index - 1);
                return;
            }
        }
    }

    /// Once a forwarded byte ends fx, the rest of its batch is never
    /// handled: traces how many, never the bytes.
    fn traceForwardedDropAfterExit(comptime reader: []const u8, dropped: usize) void {
        if (dropped > 0) debug_trace.logf(
            "input",
            reader ++ " forwarded input dropped bytes={d} reason=quit",
            .{dropped},
        );
    }

    fn handleThemeMonitorByte(self: *App, byte: u8) !void {
        const now_ms = io_mod.milliTimestamp();
        const monitor = &self.terminal_input_runtime.terminal_theme_monitor;
        if (comptime !host_target.is_wasm) {
            monitor.expectClipboardReply(self.terminal_input_runtime.terminal_clipboard_reader.pending());
        }
        self.noteOwnBackground();
        switch (monitor.feed(byte, now_ms)) {
            .pending, .consumed => {},
            // The WebAssembly hosts never ask for the clipboard.
            .clipboard_packet => if (comptime !host_target.is_wasm) {
                self.terminal_input_runtime.terminal_clipboard_reader.beginPacket(self.alloc, now_ms);
            },
            .clipboard_mode => |support| if (comptime !host_target.is_wasm) {
                self.terminal_input_runtime.terminal_clipboard_reader.noteModeReport(self.alloc, support, now_ms);
            },
            .forward => |forwarded| {
                const batch = forwarded.slice();
                for (batch, 0..) |forwarded_byte, index| {
                    try self.handleAfterThemeMonitorByte(forwarded_byte);
                    if (self.should_exit) {
                        traceForwardedDropAfterExit("theme monitor", batch.len - index - 1);
                        return;
                    }
                }
            },
        }
    }

    pub fn loopHandleByte(ctx: *anyopaque, byte: u8) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;
        const deferred_source = self.terminal_input_runtime.consumeDeferredTerminalInputDispatch();

        if (deferred_source) |source| {
            switch (source) {
                .cursor_probe => {
                    if (try self.routeActivePasteTransportByte(byte)) return;
                    try self.handleCursorDeferredInputByte(byte);
                },
                .theme_monitor => try self.handleAfterThemeMonitorByte(byte),
            }
            return;
        }

        // A clipboard reply takes its bytes before anything else, so none of
        // it reaches the composer. A byte it declines is ordinary input.
        const clipboard_reader = &self.terminal_input_runtime.terminal_clipboard_reader;
        if (comptime !host_target.is_wasm) {
            if (clipboard_reader.ownsInput() and clipboard_reader.feedOwnedByte(
                self.alloc,
                byte,
                io_mod.milliTimestamp(),
            )) return;
        }

        switch (ui_input.terminalInputOwner(
            &self.terminal_input_runtime.terminal_theme_monitor,
            InputAppRuntime.terminalPasteActive(self),
        )) {
            .theme_monitor => {
                try self.handleThemeMonitorByte(byte);
                return;
            },
            .paste => {
                const routed = try self.routeActivePasteTransportByte(byte);
                std.debug.assert(routed);
                return;
            },
            .fx_input => {},
        }

        if (self.terminal_input_runtime.terminal_theme_monitor.enabled) {
            try self.handleThemeMonitorByte(byte);
            return;
        }
        try self.handleAfterThemeMonitorByte(byte);
    }

    pub fn loopSettleInputDeliveryEpoch(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.terminal_input_runtime.markDeferredSessionDeliveryEpoch(self.alloc);
        defer self.terminal_input_runtime.noteDeliverySettled();
        if (!InputAppRuntime.terminalPasteActive(self)) return;
        try InputAppRuntime.settleTerminalPasteDeliveryEpochWithLimits(
            self,
            self.screenAgent(),
            input_limits,
        );
    }

    pub fn loopNextCollectedByte(ctx: *anyopaque) ?u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.terminal_input_runtime.takeDeferredTerminalInputByte();
    }

    /// Whether the collected byte just handled was read at launch at the end
    /// of a delivery, so the loop settles it, as after a read.
    pub fn loopCollectedDeliveryEnded(ctx: *anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.terminal_input_runtime.takeLaunchDeliveryEnd();
    }
};

comptime {
    if (!builtin.is_test and !host_target.is_wasm) {
        @export(&main, .{ .name = "main" });
    }
}

pub fn runWasmTerminal(init: std.process.Init) !void {
    if (comptime !host_target.is_wasm or build_options.wasm_surface != .term) {
        @compileError("runWasmTerminal requires -Dwasm-surface=term");
    }
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    const alloc = std.heap.c_allocator;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.skip();
    var cli_args: std.ArrayList([:0]const u8) = .empty;
    defer cli_args.deinit(alloc);
    while (args.next()) |arg| try cli_args.append(alloc, arg);

    const parsed = try cli_surface.parseInteractiveLaunch(
        alloc,
        cli_args.items,
        builtin_commands.topLevelRegistry(),
    );
    var launch = switch (parsed) {
        .interactive => |value| value,
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return error.WasmTerminalInteractiveLaunchRequired;
        },
    };
    defer launch.deinit(alloc);
    if (launch.requested_resume) |*target| {
        if (try cli_surface.resolveResumeFolder(alloc, target)) |_| return error.WasmTerminalResumeFolderRefused;
    }
    const outcome = try app_entry_runtime.runInteractiveCooperative(App, alloc, &launch, .local);
    switch (outcome) {
        .returned => {},
        .exit => |code| if (code != 0) return error.WasmTerminalExited,
    }
}

pub fn main(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) callconv(.c) c_int {
    // First, so a key fd is never readable by another process while fx starts.
    app_control_runtime.protectBeforeStart(c_argc, c_argv);
    // fx exports its own C main, so Zig's start code does not set up the signal stack or the segfault handler.
    std.Thread.maybeAttachSignalStack();
    std.debug.maybeEnableSegfaultHandler();
    io_mod.reserveClosedStandardStreams();
    mainC(c_argc, c_argv, c_envp) catch return 1;
    return 0;
}

fn mainC(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) !void {
    // Before any mode reads the environment or starts a program, so none inherits the terminal's token.
    ui_program_resume.takeToken(c_envp);
    if (c_argc > 0) ui_program_resume.rememberProgramName(c_argv[0]);
    const raw_args = rawArgs(c_argc, c_argv);
    const raw_env: RawEnviron = @ptrCast(c_envp);
    // The built-in remote runner comes first (spec L4): no settings, update check, sessions, MCP or terminal setup.
    if (isBuiltinRunnerInvocation(raw_args)) runBuiltinRunner(raw_args, raw_env);
    // Before any mode runs, since terminal helpers write under fx's folder too.
    try useFxHomeFromEnv(raw_env);

    if (mcp_owner.isModeRaw(raw_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        // The servers run here now, so a session's trace asks this process
        // for them; it starts in the session's directory.
        debug_trace.configureFromEnv(processAllocator(), ".");
        // The owner's build is the session's: it names its socket and lock
        // from this binary and the environment the session gave it.
        try mcp_owner.run(processAllocator(), std.mem.sliceTo(raw_args[2], 0), build_options.app_version);
        return;
    }

    if (comptime terminal_native_session.isSupported()) {
        if (terminal_native_session.isControlModeRaw(raw_args)) {
            io_mod.setRawEnviron(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runControlMarker(raw_args);
            return;
        }
        if (terminal_native_session.isLauncherModeRaw(raw_args)) {
            io_mod.setRawEnviron(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runLauncher(processAllocator());
            return;
        }
    }

    if (shouldRunBenchmarkNoArgRaw(raw_args, raw_env)) {
        switch (cli_surface.parse(builtin_commands.top_level_registry, &.{})) {
            .interactive => exitFast(0),
            else => exitFast(1),
        }
    }

    var cli_arg_buf: [64][:0]const u8 = undefined;
    const cli_args = if (raw_args.len <= 1) &.{} else try cliArgsFromRaw(raw_args, &cli_arg_buf);
    if (command_runner.isForegroundSessionInvocation(cli_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        try command_runner.runForegroundSessionBootstrap(cli_args);
        return;
    }
    if (cli_args.len > 0 and isTopLevelHelp(cli_args)) {
        try writeTopLevelHelpFast(raw_env);
        exitFast(0);
    }
    try runNonBenchmark(raw_args, raw_env, cli_args);
}

/// `FX_HOME` replaces `~/.fx` for the whole process. A bad value stops
/// fx before it reads or writes anything there.
fn useFxHomeFromEnv(raw_env: RawEnviron) !void {
    const value = rawEnvValue(raw_env, "FX_HOME") orelse return;
    profile_paths.useFxHome(value, rawEnvValue(raw_env, "HOME")) catch |err| {
        try writeStderrFast(switch (err) {
            error.FxHomeNotAbsolute => "fx: FX_HOME must be an absolute path\n",
            error.FxHomeIsRoot => "fx: FX_HOME can't be the root folder\n",
            error.FxHomeIsHome => "fx: FX_HOME can't be your home folder; fx keeps its folder private\n",
        });
        exitFast(1);
    };
    if (namesNonFolderRaw(value)) {
        try writeStderrFast("fx: FX_HOME must name a folder, but it or a folder above it is a file\n");
        exitFast(1);
    }
    // fx creates its own folder on first use, but opens the folder that holds
    // it directly, so that one has to exist.
    if (profile_paths.fxHomeParent()) |parent| createFolderPathRaw(parent);
}

/// Whether `path` is a file, or a path through one, rather than a folder or
/// nothing yet. Asking for `path/` makes the system resolve it as a folder.
/// This runs before fx's I/O is set up, so it calls libc.
fn namesNonFolderRaw(path: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes + 2]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0 or trimmed.len + 2 > buffer.len) return false;
    @memcpy(buffer[0..trimmed.len], trimmed);
    buffer[trimmed.len] = '/';
    buffer[trimmed.len + 1] = 0;
    const rc = std.c.access(@ptrCast(&buffer), std.c.F_OK);
    return rc != 0 and std.posix.errno(rc) == .NOTDIR;
}

test "FX_HOME is refused only when it is a file or a path through one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "file", .data = "" });
    try tmp.dir.createDirPath(io_mod.getIo(), "folder");
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);

    const cases = [_]struct { sub: []const u8, refused: bool }{
        .{ .sub = "file", .refused = true },
        .{ .sub = "file/", .refused = true },
        .{ .sub = "file/fx", .refused = true },
        .{ .sub = "folder", .refused = false },
        .{ .sub = "folder/fx", .refused = false },
        .{ .sub = "missing", .refused = false },
    };
    for (cases) |case| {
        const path = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, case.sub });
        defer std.testing.allocator.free(path);
        try std.testing.expectEqual(case.refused, namesNonFolderRaw(path));
    }
}

/// Creates `path` and every folder above it that is missing. This runs before
/// fx's I/O is set up, so it calls libc; a folder that already exists, or
/// one fx can't create, is left for the first use to report.
fn createFolderPathRaw(path: []const u8) void {
    var buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len >= buffer.len) return;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end != path.len and path[end] != '/') continue;
        @memcpy(buffer[0..end], path[0..end]);
        buffer[end] = 0;
        _ = std.c.mkdir(@ptrCast(&buffer), 0o755);
    }
}

fn writeTopLevelHelpFast(raw_env: RawEnviron) !void {
    const columns = topLevelHelpColumns(raw_env);
    const style = topLevelHelpStyle(raw_env);
    var buffer: [builtin_commands.top_level_help_fast_buffer_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    // The registry reads the profile to know whether mods are on.
    io_mod.setRawEnviron(raw_env);
    const text = try command_specs.renderTopLevelHelpWithStyle(
        fixed.allocator(),
        builtin_commands.topLevelRegistry(),
        columns,
        version,
        style,
    );
    try writeStdoutFast(text);
}

fn isBuiltinRunnerInvocation(raw_args: []const [*:0]const u8) bool {
    return raw_args.len >= 2 and std.mem.eql(u8, std.mem.span(raw_args[1]), sandbox_policy.subcommand);
}

fn runBuiltinRunner(raw_args: []const [*:0]const u8, raw_env: RawEnviron) noreturn {
    io_mod.setRawEnviron(raw_env);
    const alloc = processAllocator();
    var arena = std.heap.ArenaAllocator.init(alloc);
    const words = arena.allocator().alloc([]const u8, raw_args.len) catch exitFast(sandbox_policy.exit_did_not_run);
    for (raw_args, words) |raw, *word| word.* = std.mem.span(raw);
    var threaded = std.Io.Threaded.init(alloc, processIoOptions(argsFromRaw(raw_args), environBlockFromRaw(raw_env)));
    io_mod.setIo(threaded.io());
    const code = sandbox_policy.runBuiltin(arena.allocator(), words);
    threaded.deinit();
    arena.deinit();
    exitFast(code);
}

fn runNonBenchmark(raw_args: []const [*:0]const u8, raw_env: RawEnviron, cli_args: []const [:0]const u8) !void {
    io_mod.setRawEnviron(raw_env);

    const alloc = processAllocator();
    const auth_mode = credentials.parseAuthMode(rawEnvValue(raw_env, "FX_AUTH_MODE")) catch {
        try writeStderrFast("fx: FX_AUTH_MODE must be local or host-managed\n");
        exitFast(1);
    };
    const cfg = if (cli_args.len == 0)
        emptyEntryConfig(auth_mode)
    else if (needsFullEntryConfig(cli_args))
        fullEntryConfig(auth_mode)
    else
        localEntryConfig(auth_mode);

    var early_threaded: ?std.Io.Threaded = null;
    defer if (early_threaded) |*threaded| threaded.deinit();
    if (needsEarlyThreadedIo(cli_args)) {
        const env_block = environBlockFromRaw(raw_env);
        const process_args = argsFromRaw(raw_args);
        early_threaded = std.Io.Threaded.init(alloc, processIoOptions(process_args, env_block));
        if (early_threaded) |*threaded| io_mod.setIo(threaded.io());
    }

    app_entry_runtime.armCrashRecord(cfg, cli_args);
    const before = try app_entry_runtime.runBeforeInteractive(alloc, cli_args, cfg);
    switch (before) {
        .interactive => |launch| {
            const env_block = environBlockFromRaw(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(alloc, processIoOptions(process_args, env_block));
            io_mod.setIo(threaded.io());

            var owned_launch = launch;
            // Interactive shutdown has already persisted the session and
            // terminated child processes. What remains is freeing memory and
            // joining threads that can still be waiting on DNS, the network,
            // or a disk scan, so end the process here. The app is declared in
            // this scope because those threads still reference it.
            var app: App = undefined;
            const outcome = app_entry_runtime.runInteractive(App, &app, alloc, &owned_launch, auth_mode) catch exitFast(1);
            exitFast(switch (outcome) {
                .returned => 0,
                .exit => |code| code,
            });
        },
        .returned => {
            if (comptime !build_options.libfx) command_auth.shutdown();
            exitFast(0);
        },
        .exit => |code| {
            if (comptime !build_options.libfx) command_auth.shutdown();
            exitFast(code);
        },
    }
}

fn rawArgs(c_argc: c_int, c_argv: [*][*:0]c_char) []const [*:0]const u8 {
    const argc: usize = @intCast(c_argc);
    const argv: [*][*:0]const u8 = @ptrCast(c_argv);
    return argv[0..argc];
}

fn argsFromRaw(raw_args: []const [*:0]const u8) std.process.Args {
    return .{ .vector = raw_args };
}

/// Options for the process Io, with `io_mod.process_async_limit`.
fn processIoOptions(process_args: std.process.Args, env_block: std.process.Environ.Block) std.Io.Threaded.InitOptions {
    return .{
        .argv0 = .init(process_args),
        .environ = .{ .block = env_block },
        .async_limit = io_mod.process_async_limit,
    };
}

fn environBlockFromRaw(raw_env: RawEnviron) std.process.Environ.Block {
    var count: usize = 0;
    while (raw_env[count] != null) : (count += 1) {}
    return .{ .slice = raw_env[0..count :null] };
}

fn shouldRunBenchmarkNoArgRaw(raw_args: []const [*:0]const u8, raw_env: RawEnviron) bool {
    return raw_args.len <= 1 and benchmarkEnvPresent(raw_env);
}

fn benchmarkEnvPresent(raw_env: RawEnviron) bool {
    if (comptime builtin.link_libc) {
        if (std.c.getenv("FX_BENCH") != null) return true;
    }
    return rawEnvHas(raw_env, "FX_BENCH");
}

fn rawEnvHas(raw_env: RawEnviron, comptime key: []const u8) bool {
    return rawEnvValue(raw_env, key) != null;
}

fn rawEnvValue(raw_env: RawEnviron, comptime key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw_env[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn topLevelHelpColumns(raw_env: RawEnviron) usize {
    if (terminal_env.stdoutColumns()) |columns| return columns;
    if (rawEnvValue(raw_env, "COLUMNS")) |value| {
        if (parseColumnCount(value)) |columns| return columns;
    }
    if (comptime builtin.link_libc) {
        if (std.c.getenv("COLUMNS")) |value_z| {
            if (parseColumnCount(std.mem.sliceTo(value_z, 0))) |columns| return columns;
        }
    }
    return command_specs.top_level_help_default_width;
}

fn topLevelHelpStyle(raw_env: RawEnviron) command_specs.HelpStyle {
    const no_color = terminal_env.noColorValue(rawEnvValue(raw_env, "NO_COLOR"));
    const dumb_terminal = terminal_env.dumbTerminalValue(rawEnvValue(raw_env, "TERM"));
    return topLevelHelpStyleForValues(terminal_env.stdoutIsTerminal(), no_color, dumb_terminal);
}

fn topLevelHelpStyleForValues(is_terminal: bool, no_color: bool, dumb_terminal: bool) command_specs.HelpStyle {
    return if (is_terminal and !no_color and !dumb_terminal) .ansi else .plain;
}

fn parseColumnCount(value: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    const columns = std.fmt.parseUnsigned(usize, trimmed, 10) catch return null;
    return if (columns == 0) null else columns;
}

fn cliArgsFromRaw(raw_args: []const [*:0]const u8, stack_buf: [][:0]const u8) ![]const [:0]const u8 {
    @setRuntimeSafety(false);
    if (comptime hasPosixArgVector()) {
        if (raw_args.len <= 1) return &.{};
        const cli_len = raw_args.len - 1;
        if (cli_len <= stack_buf.len) {
            for (raw_args[1..], 0..) |arg, i| {
                stack_buf[i] = std.mem.sliceTo(arg, 0);
            }
            return stack_buf[0..cli_len];
        }
    }

    const args = try argsFromRaw(raw_args).toSlice(processAllocator());
    return if (args.len > 0) args[1..] else args[0..0];
}

fn isTopLevelHelp(args: []const [:0]const u8) bool {
    if (args.len == 0) return false;
    return command_specs.matchesTopLevel(builtin_commands.top_level_registry, args[0], .help);
}

fn processAllocator() Allocator {
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    return std.heap.page_allocator;
}

fn writeStdoutFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.target.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDOUT_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn writeStderrFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.target.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDERR_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn exitFast(code: u8) noreturn {
    if (comptime builtin.link_libc and builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        std.c._exit(@intCast(code));
    }
    std.process.exit(code);
}

fn hasPosixArgVector() bool {
    return switch (builtin.target.os.tag) {
        .windows, .freestanding, .other => false,
        .wasi => builtin.link_libc,
        else => true,
    };
}

fn needsFullEntryConfig(args: []const [:0]const u8) bool {
    const command = cli_surface.commandAfterGlobalLaunchArgs(args) orelse return false;
    return std.mem.eql(u8, command, "ask") or
        std.mem.eql(u8, command, "acp") or
        std.mem.eql(u8, command, "pr") or
        std.mem.eql(u8, command, "issue");
}

fn needsEarlyThreadedIo(args: []const [:0]const u8) bool {
    if (needsFullEntryConfig(args)) return true;
    const effective_args = cli_surface.argsAfterGlobalLaunchArgs(args);
    if (effective_args.len == 0) return false;
    const command = effective_args[0];
    if (std.mem.eql(u8, command, "mcp")) {
        if (effective_args.len < 2) return false;
        // `add` connects to a new HTTP server to sign in when it needs a login.
        return (effective_args.len >= 3 and std.mem.eql(u8, effective_args[1], "add")) or
            std.mem.eql(u8, effective_args[1], "auth") or
            std.mem.eql(u8, effective_args[1], "list") or
            std.mem.eql(u8, effective_args[1], "logout") or
            // The MCP verbs start a host or delete a stored login.
            std.mem.eql(u8, effective_args[1], "show") or
            std.mem.eql(u8, effective_args[1], "login") or
            std.mem.eql(u8, effective_args[1], "remove") or
            std.mem.eql(u8, effective_args[1], "approve") or
            std.mem.eql(u8, effective_args[1], "reject");
    }
    if (std.mem.eql(u8, command, "hook") or std.mem.eql(u8, command, "hooks")) {
        // `fx hook test` starts the hook commands as child processes.
        return effective_args.len >= 2 and std.mem.eql(u8, effective_args[1], "test");
    }
    return std.mem.eql(u8, command, "slack") or
        std.mem.eql(u8, command, "login") or
        std.mem.eql(u8, command, "logout") or
        std.mem.eql(u8, command, "teams") or
        std.mem.eql(u8, command, "provider") or
        std.mem.eql(u8, command, "upgrade") or
        std.mem.eql(u8, command, "update") or
        // Resolve a stored credential, which reads the platform key store out of process.
        std.mem.eql(u8, command, "status") or
        std.mem.eql(u8, command, "doctor") or
        std.mem.eql(u8, command, "models") or
        std.mem.eql(u8, command, "credits") or
        std.mem.eql(u8, command, "balance") or
        // Reads AI Gateway usage reports over HTTP with a deadline.
        std.mem.eql(u8, command, "usage") or
        // `add` and `update` run git, and starting a program allocates.
        std.mem.eql(u8, command, "mod") or
        std.mem.eql(u8, command, "mods");
}

test "auth and upgrade commands use early threaded io without full entry config" {
    const args = &.{@as([:0]const u8, "upgrade")};
    try std.testing.expect(!needsFullEntryConfig(args));
    try std.testing.expect(needsEarlyThreadedIo(args));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "update")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "slack")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "login")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "logout")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "teams")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "provider")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "usage")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{ @as([:0]const u8, "mod"), "add", "https://example.com/glm.git" }));
    try std.testing.expect(needsEarlyThreadedIo(&.{ @as([:0]const u8, "mods"), "update" }));
}

test "fx hook test uses early threaded io, and the other hook verbs do not" {
    const test_pre = [_][:0]const u8{ "hook", "test", "PreToolUse" };
    const test_stop = [_][:0]const u8{ "hooks", "test", "Stop" };
    const list = [_][:0]const u8{ "hook", "list" };
    const bare = [_][:0]const u8{"hook"};
    try std.testing.expect(needsEarlyThreadedIo(&test_pre));
    try std.testing.expect(needsEarlyThreadedIo(&test_stop));
    try std.testing.expect(!needsEarlyThreadedIo(&list));
    try std.testing.expect(!needsEarlyThreadedIo(&bare));
}

test "every alias of an early threaded io command uses early threaded io" {
    const alloc = std.testing.allocator;
    const registry = builtin_commands.top_level_registry;
    for (registry.specs) |spec| {
        const token = try alloc.dupeSentinel(u8, spec.token.slice(registry.blob), 0);
        defer alloc.free(token);
        if (!needsEarlyThreadedIo(&.{token})) continue;
        var aliases: command_specs.PackedWordIter = .{ .bytes = spec.aliases.slice(registry.blob) };
        while (aliases.next()) |alias| {
            const alias_arg = try alloc.dupeSentinel(u8, alias, 0);
            defer alloc.free(alias_arg);
            try std.testing.expect(needsEarlyThreadedIo(&.{alias_arg}));
        }
    }
}

test "credential-reading commands use early threaded io without full entry config" {
    for ([_][:0]const u8{ "status", "doctor", "models", "credits" }) |command| {
        const args = &.{command};
        try std.testing.expect(!needsFullEntryConfig(args));
        try std.testing.expect(needsEarlyThreadedIo(args));
    }
}

test "MCP credential commands use early threaded io" {
    try std.testing.expect(needsEarlyThreadedIo(&.{ "mcp", "add", "slack" }));
    try std.testing.expect(needsEarlyThreadedIo(&.{ "mcp", "add", "web", "https://w.example/mcp" }));
    try std.testing.expect(needsEarlyThreadedIo(&.{ "mcp", "add", "--no-login", "web", "https://w.example/mcp" }));
    for ([_][:0]const u8{ "auth", "list", "logout", "show", "login", "remove", "approve", "reject" }) |operation| {
        try std.testing.expect(needsEarlyThreadedIo(&.{
            @as([:0]const u8, "mcp"),
            operation,
            @as([:0]const u8, "fixture"),
        }));
    }
    for ([_][:0]const u8{ "add", "path" }) |operation| {
        try std.testing.expect(!needsEarlyThreadedIo(&.{
            @as([:0]const u8, "mcp"),
            operation,
        }));
    }
}

test "early threaded io is resolved after global launch args" {
    try std.testing.expect(needsEarlyThreadedIo(&.{
        @as([:0]const u8, "--add-dir"),
        @as([:0]const u8, "/tmp/shared"),
        @as([:0]const u8, "status"),
    }));
    try std.testing.expect(needsEarlyThreadedIo(&.{
        @as([:0]const u8, "--no-additional-dirs"),
        @as([:0]const u8, "login"),
    }));
    try std.testing.expect(needsEarlyThreadedIo(&.{
        @as([:0]const u8, "--model"),
        @as([:0]const u8, "provider/model"),
        @as([:0]const u8, "--fast"),
        @as([:0]const u8, "status"),
    }));
    try std.testing.expect(needsEarlyThreadedIo(&.{
        @as([:0]const u8, "--provider"),
        @as([:0]const u8, "grok"),
        @as([:0]const u8, "login"),
    }));
    try std.testing.expect(needsFullEntryConfig(&.{
        @as([:0]const u8, "--provider=grok"),
        @as([:0]const u8, "ask"),
    }));
    try std.testing.expect(needsFullEntryConfig(&.{
        @as([:0]const u8, "--effort=high"),
        @as([:0]const u8, "--no-fast"),
        @as([:0]const u8, "ask"),
    }));
}

test "full entry config commands also use early threaded io" {
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "ask")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "acp")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "pr")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{@as([:0]const u8, "issue")}));
    try std.testing.expect(needsEarlyThreadedIo(&.{
        @as([:0]const u8, "--add-dir"),
        @as([:0]const u8, "/tmp/shared"),
        @as([:0]const u8, "ask"),
    }));
    try std.testing.expect(needsEarlyThreadedIo(&.{
        @as([:0]const u8, "--context-limit=project_bytes=2048"),
        @as([:0]const u8, "--no-additional-dirs"),
        @as([:0]const u8, "acp"),
    }));
}

test "lightweight local commands do not request early threaded io" {
    try std.testing.expect(!needsEarlyThreadedIo(&.{}));
    for ([_][:0]const u8{ "help", "sessions", "tasks", "permissions" }) |command| {
        try std.testing.expect(!needsEarlyThreadedIo(&.{command}));
    }
}

test "process io connects through a reachable address while fx tasks hold every async slot" {
    // This test builds the process Io from processIoOptions instead of using
    // std.testing.io, because those options are what it checks. Only name
    // lookup and the unreachable address are faked. std's HostName.connect,
    // Io.Threaded, and the loopback socket are real.
    const Fake = struct {
        var base: std.Io.VTable = undefined;
        var vtable: std.Io.VTable = undefined;
        var port: u16 = 0;

        // A connect to this address never completes, like a black-holed IPv6
        // route, until std cancels the losing attempt.
        fn blackHoleAt(port_number: u16) std.Io.net.IpAddress {
            return .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = port_number } };
        }

        fn lookup(
            userdata: ?*anyopaque,
            _: std.Io.net.HostName,
            resolved: *std.Io.Queue(std.Io.net.HostName.LookupResult),
            options: std.Io.net.HostName.LookupOptions,
        ) std.Io.net.HostName.LookupError!void {
            const io: std.Io = .{ .userdata = userdata, .vtable = &vtable };
            defer resolved.close(io);
            resolved.putAll(io, &.{
                .{ .address = blackHoleAt(options.port) },
                .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } },
            }) catch return error.UnknownHostName;
        }

        fn connect(
            userdata: ?*anyopaque,
            address: *const std.Io.net.IpAddress,
            options: std.Io.net.IpAddress.ConnectOptions,
        ) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
            if (address.eql(&blackHoleAt(address.getPort()))) {
                const io: std.Io = .{ .userdata = userdata, .vtable = &vtable };
                var never: std.Io.Event = .unset;
                try never.wait(io);
                unreachable;
            }
            return base.netConnectIp(userdata, address, options);
        }

        fn hold(gate: *std.Io.Event, io: std.Io) void {
            gate.wait(io) catch {};
        }

        fn dial(io: std.Io) !std.Io.net.Stream {
            const name = try std.Io.net.HostName.init("gateway.test");
            return name.connect(io, port, .{ .mode = .stream });
        }

        fn expire(io: std.Io) std.Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(5000), .awake);
        }
    };

    const argv = [_][*:0]const u8{"fx"};
    const environ = [_:null]?[*:0]const u8{};
    var threaded = std.Io.Threaded.init(std.testing.allocator, processIoOptions(.{ .vector = &argv }, .{ .slice = &environ }));
    defer threaded.deinit();
    const real = threaded.io();
    Fake.base = real.vtable.*;
    Fake.vtable = Fake.base;
    Fake.vtable.netLookup = Fake.lookup;
    Fake.vtable.netConnectIp = Fake.connect;
    const io: std.Io = .{ .userdata = real.userdata, .vtable = &Fake.vtable };

    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    Fake.port = server.socket.address.getPort();

    // Hold more tasks than there are CPUs, as running MCP servers, request
    // watches, and requests do.
    var gate: std.Io.Event = .unset;
    var holders: std.Io.Group = .init;
    defer {
        gate.set(io);
        holders.await(io) catch {};
    }
    const cpu_count = std.Thread.getCpuCount() catch 1;
    for (0..cpu_count + 1) |_| try holders.concurrent(io, Fake.hold, .{ &gate, io });

    const Event = union(enum) {
        dial: anyerror!std.Io.net.Stream,
        expire: std.Io.Cancelable!void,
    };
    var buffer: [2]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &buffer);
    defer while (select.cancel()) |event| switch (event) {
        .dial => |result| if (result) |stream| stream.close(io) else |_| {},
        .expire => {},
    };
    try select.concurrent(.dial, Fake.dial, .{io});
    try select.concurrent(.expire, Fake.expire, .{io});
    switch (try select.await()) {
        .dial => |result| {
            const stream = try result;
            defer stream.close(io);
            const accepted = try server.accept(io);
            accepted.close(io);
        },
        .expire => return error.ConnectWaitedOnUnreachableAddress,
    }
}

test "poll timeout is not 1 ms while only a held restore result waits" {
    const test_session_adapter = @import("core/session/session_adapter.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    const ws = try std.testing.allocator.dupe(u8, home);
    defer std.testing.allocator.free(ws);

    var store = try test_session_adapter.Store.open(std.testing.allocator, home);
    defer store.deinit(std.testing.allocator);
    var model = "test-model".*;
    const sess = try test_session_adapter.Session.create(std.testing.allocator, &store, ws, .app, .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });

    var app = App{ .alloc = std.testing.allocator };
    defer {
        app.main_agent.session_persistence.pending_input_restore.deinit();
        sess.close();
        app.lifecycle_runtime.deinit();
    }
    try app.main_agent.session_persistence.pending_input_restore.queue(
        sess.id(),
        sess.pendingInputsReader(),
    );
    try app.main_agent.session_persistence.pending_input_restore.startQueued();
    @import("core/app/restore_test_controls.zig").awaitRunning(&app.main_agent.session_persistence.pending_input_restore);

    // The background task finished and is waiting for handoff (`isActive()` is still true).
    try std.testing.expect(app.main_agent.session_persistence.pending_input_restore.isActive());
    try std.testing.expect(!app.pendingInputRestoreActive());
    try std.testing.expectEqual(@as(i32, 250), App.loopPollTimeoutMs(&app, 8));
}

test "poll timeout stays active 8 ms while theme monitor buffers an escape byte" {
    var app = App{ .alloc = std.testing.allocator };
    defer app.lifecycle_runtime.deinit();

    app.terminal_input_runtime.terminal_theme_monitor.start();
    try std.testing.expectEqual(@as(i32, 250), App.loopPollTimeoutMs(&app, 8));

    try std.testing.expectEqual(.pending, app.terminal_input_runtime.terminal_theme_monitor.feed(0x1b, 1_000));
    try std.testing.expectEqual(@as(i32, 8), App.loopPollTimeoutMs(&app, 8));
}

test "inside tmux, a report read right after a frame set fx's background is dropped as fx's own echo" {
    const alloc = std.testing.allocator;
    var app = App{
        .alloc = alloc,
        .shell = .{ .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    app.shell.shadow_vt.?.default_background = 0x0b3d0b;
    const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
    monitor.start();
    monitor.report_follows_background = true;
    for ("\x1b[?997;1n") |byte| try app.handleThemeMonitorByte(byte);
    try std.testing.expect(monitor.takeQueryRequest(io_mod.milliTimestamp()) == null);
    try std.testing.expect(monitor.takeSettledUpdate() == null);
}

test "a switch held by a paste or the probe reads the terminal's background before a frame gives it the theme's" {
    // From #5367's gate (F1): the held switch's frame gave the terminal
    // holly's background, so the read after the hold found fx's own color,
    // asked nothing, and the switch settled on a guess. A light terminal that
    // sends no report then showed holly-dark. The frames and the loop's
    // passes here are the app's own.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const shared_theme = @import("core/shared/theme.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx/themes");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/holly-dark.json", .data = "{\"type\":\"dark\",\"background\":\"#0b3d0b\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/themes/holly-light.json", .data = "{\"type\":\"light\",\"background\":\"#f4f0e0\"}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    defer ui_render.initTheme(false, null);
    defer shared_theme.setSource(null, .none);
    defer ui_render.resetTerminalModeForTest();

    for ([_]enum { paste, probe }{ .paste, .probe }) |hold| {
        errdefer std.debug.print("hold {t}\n", .{hold});
        const idle_stdin = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (idle_stdin) |fd| {
            _ = std.c.close(fd);
        };
        var written_file = try tmp.dir.createFile(io, "written", .{ .truncate = true, .read = true });
        defer written_file.close(io);
        var app = App{ .alloc = alloc, .terminal = .{ .stdin_fd = idle_stdin[0] }, .shell = .{ .stdout_file = written_file, .layout = .{
            .cols = 80,
            .rows = 12,
            .content_bottom = 8,
            .divider_top_row = 9,
            .input_row = 10,
            .divider_bottom_row = 11,
            .hint_row = 12,
        } } };
        defer app.deinit();
        // Every control write goes where the frames go, in order.
        app.terminal.tty_writer = .{ .shell = &app.shell, .metrics = &app.metrics };
        try app.shell.initBacking(alloc);
        try app.shell.enableShadowVt(alloc);
        ui_render.resetTerminalModeForTest();
        ui_render.applyTheme(shared_theme.off(false), null);
        shared_theme.setSource(null, .off);
        const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
        monitor.start();
        app.shell.render_requests.request(.first_frame);
        try flushFrameForTest(&app);

        const probe = &app.terminal_input_runtime.native_clear_probe;
        switch (hold) {
            .paste => app.input_runtime.paste.begin(.composer, 1024),
            .probe => try probe.begin(alloc, 1, 'x'),
        }
        // The settings change reaches the loop during the hold, as when the
        // person picks a theme in another window.
        try tmp.dir.writeFile(io, .{ .sub_path = ".fx/settings.json", .data = "{\"theme\":\"holly-dark\"}" });
        try app.collectThemeFacts();
        try std.testing.expectEqualStrings("holly-dark", shared_theme.current().name);
        try flushFrameForTest(&app);
        // The switch's frame keeps the background the terminal has.
        try std.testing.expectEqual(@as(?u24, null), app.shell.shadow_vt.?.default_background);

        switch (hold) {
            .paste => app.input_runtime.paste.resetWithTrace(.session_reset),
            .probe => _ = probe.settle(),
        }
        try app.collectThemeFacts();
        for ("\x1b[?1;2c") |byte| try app.handleThemeMonitorByte(byte);
        try app.collectThemeFacts();
        try flushFrameForTest(&app);
        // The query is out, and only then may a frame give the terminal
        // holly's color: the terminal answers in order.
        var buffer: [64 * 1024]u8 = undefined;
        var written = buffer[0..try written_file.readPositionalAll(io, &buffer, 0)];
        const query_at = std.mem.find(u8, written, ui_terminal.theme_background_query_with_fence) orelse return error.TestExpectedBackgroundQuery;
        try std.testing.expect((std.mem.find(u8, written, "\x1b]11;#") orelse written.len) > query_at);

        // A light terminal answers, and the theme's light background follows.
        for ("\x1b]11;rgb:ffff/ffff/ffff\x1b\\" ++ "\x1b[?1;2c") |byte| try app.handleThemeMonitorByte(byte);
        try app.collectThemeFacts();
        try flushFrameForTest(&app);
        try std.testing.expectEqual(@as(?u24, 0xf4f0e0), app.shell.shadow_vt.?.default_background);
        written = buffer[0..try written_file.readPositionalAll(io, &buffer, 0)];
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, ui_terminal.theme_background_query_with_fence));
        try std.testing.expect(std.mem.find(u8, written, "\x1b]11;#").? > query_at);
    }
}

test "poll timeout stays active 8 ms while session picker loads" {
    var app = App{ .alloc = std.testing.allocator };
    defer app.lifecycle_runtime.deinit();

    try std.testing.expectEqual(@as(i32, 250), App.loopPollTimeoutMs(&app, 8));

    const picker = &app.screenAgent().session_persistence.session_picker;
    picker.active = true;
    picker.load_state = .loading;
    try std.testing.expectEqual(@as(i32, 8), App.loopPollTimeoutMs(&app, 8));

    picker.load_state = .ready;
    try std.testing.expectEqual(@as(i32, 250), App.loopPollTimeoutMs(&app, 8));

    picker.loading_more = true;
    try std.testing.expectEqual(@as(i32, 8), App.loopPollTimeoutMs(&app, 8));
}

test "poll timeout is idle 250 ms while the picker's folder question waits on the person, and active while an open is queued" {
    const SessionPickerOpen = @import("core/session/session_persistence.zig").SessionPickerOpen;
    var app = App{ .alloc = std.testing.allocator };
    defer app.lifecycle_runtime.deinit();
    const persistence = &app.screenAgent().session_persistence;
    persistence.session_picker.active = true;
    persistence.session_picker.load_state = .ready;
    const open = &persistence.session_picker_open;
    defer open.cancel("test_done");
    // The open owns its request and folder, which it frees with the C allocator.
    open.question = .{
        .request = try SessionPickerOpen.Request.init("1786460757753-asking", "/w"),
        .folder = try std.heap.c_allocator.dupe(u8, "/elsewhere"),
    };
    try std.testing.expectEqual(@as(i32, 250), App.loopPollTimeoutMs(&app, 8));

    // An open that waits for an abandoned one is work the loop polls for.
    open.pending = try SessionPickerOpen.Request.init("1786460757753-queued", "/w");
    try std.testing.expectEqual(@as(i32, 8), App.loopPollTimeoutMs(&app, 8));
}

test "footer runtime compatibility facade exports composeFooterFrame" {
    _ = footer_runtime.composeFooterFrame;
}

test "interactive app keeps notification handlers registered for live preference changes" {
    var app = App{ .alloc = std.testing.allocator };
    defer app.lifecycle_runtime.deinit();

    try app.configureNotifications(app.screenAgent());

    try std.testing.expect(app.lifecycle_view.hasPostTurnEnd());
    try std.testing.expect(app.lifecycle_view.hasAttentionRequired());

    app.setNotificationPreferences(true, true, true);
    const preferences = app.notificationPreferences();
    try std.testing.expect(preferences.turn_end);
    try std.testing.expect(preferences.attention_required);
    try std.testing.expect(preferences.max);
    try std.testing.expect(app.soundMaxEnabled());
    try std.testing.expect(!@hasField(App, "notification_player"));
}

test "native app preserves the built-in tool set without workspace metadata" {
    var app = App{ .alloc = std.testing.allocator };
    try std.testing.expect(app.workspaceHostInfo() == null);

    const registry = app.toolRegistry(app.screenAgent());
    try std.testing.expect(registry.tools.ptr == builtin_tools.registry.tools.ptr);
    try std.testing.expectEqual(builtin_tools.registry.tools.len, registry.tools.len);

    const advertised = app.toolAdvertisementSet(app.screenAgent());
    try std.testing.expect(advertised.order.ptr == builtin_tools.advertisement_set.order.ptr);
    try std.testing.expectEqual(builtin_tools.advertisement_set.order.len, advertised.order.len);
}

fn fullEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = builtin_gateway.default_model,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_gateway.models_path,
        .gateway_retry_count = builtin_gateway.retry_count,
        .gateway_chat_url = builtin_gateway.default_chat_url,
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = builtin_context.prompt_policy,
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &ignored_list_entries,
        .max_list_entries = max_list_entries,
        .max_read_file_bytes = max_read_file_bytes,
        .max_read_file_lines = max_read_file_lines,
        .max_read_file_line_len = max_read_file_line_len,
        .max_command_output_bytes = max_command_output_bytes,
        .max_tool_result_bytes = @import("core/tooling/tool_result_limits.zig").default_max_tool_result_bytes,
        .max_history_turns = max_history_turns,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

fn localEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = builtin_gateway.default_model,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_gateway.models_path,
        .gateway_retry_count = builtin_gateway.retry_count,
        .gateway_chat_url = builtin_gateway.default_chat_url,
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .max_history_turns = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

fn emptyEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = "",
        .default_agent_step_limit = 0,
        .models_path = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .max_history_turns = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

fn runAcpServer(_: ?*anyopaque, alloc: Allocator, cfg: acp_runner.Config) anyerror!void {
    // Only the `fx acp` command installs the signal handlers. The libfx addon starts the server through
    // `acp_server.runWithTransport` (napi_core_main.zig) and never reaches this function (R1.4, R3.9).
    // SIGTERM, SIGHUP, and SIGINT close fx: the closer saves every request in flight marked clean, then
    // stops the hook groups and ends fx by the signal (`tests/tla/recovery/HeadlessClose.tla`).
    // Every close asks the MCP servers to end before it kills them.
    closer.setSignalChildren(mcp_host.signalServersForExit, mcp_host.serversLeftForExit);
    var close_signals = closer.installAll(hooks_host.exitBySignal);
    defer close_signals.restore();
    // Before the signals go back: a server that ends after fx took a close signal, even before the
    // save, waits for the closer to end fx by that signal (`closer.claimExit`).
    defer closer.claimExit();
    // `fx acp` lives as long as its client, as the TUI does, so its gateway chat requests share one pool of
    // keep-alive connections across turns and sessions. The server returns only after its prompts,
    // subagents, title calls, and cache pings have stopped, so nothing uses the pool once it is freed.
    const pool = try alloc.create(http_pool.HttpPool);
    pool.* = http_pool.HttpPool.init(alloc);
    defer if (pool.deinit() == .destroyed) alloc.destroy(pool);
    var pooled = cfg;
    pooled.provider_set.useGatewayHttpPool(pool);
    return acp_server.run(alloc, pooled);
}

fn handleSigWinchNative(_: std.posix.SIG) callconv(.c) void {
    resize_interlock.noteResizeSignal();
    shell_runtime.notifyResizeWakePipe();
}

fn handleSigWinchWeb() callconv(.c) void {
    resize_interlock.noteResizeSignal();
}

const handle_sigwinch: app_lifecycle.ResizeHandler = if (host_target.is_wasm)
    handleSigWinchWeb
else
    handleSigWinchNative;

test "interactive startup does not begin with synthetic resize pending" {
    try std.testing.expect(!resize_interlock.resizePending());
}

test "session reset traces and clears active paste state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "session-reset-paste.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = alloc,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    app.input_runtime.paste.owner = .decision_prompt;
    app.input_runtime.paste.decision_bytes = 4;
    try app.input_runtime.edit_state.input.appendSlice(alloc, "normal input");

    try app.clearSession(app.screenAgent());

    try std.testing.expectEqual(paste_framing.Owner.none, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.paste.decision_bytes);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "decision prompt paste dropped bytes=4 reason=session_reset"));
}

/// The `shutdown` trace that `run` writes for an app with no terminal and no session. Caller owns the text.
fn shutdownTraceOf(alloc: Allocator, comptime run: fn (*App) void) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "shutdown.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "shutdown");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    run(&app);
    return switch (io_mod.readRegularFile(alloc, trace_path, 64 * 1024)) {
        .bytes => |bytes| bytes,
        else => error.TestExpectedBytes,
    };
}

/// Fails unless each step's `stage_begin` line comes after the step before it ended, and its own end, the `stage`
/// line the next begin writes, comes after it.
fn expectEachStageBegins(trace: []const u8, steps: []const []const u8) !void {
    var previous_end_at: usize = 0;
    var line_buffer: [128]u8 = undefined;
    for (steps) |step| {
        const begin_line = try std.mem.print(&line_buffer, "[shutdown] stage_begin name={s} ", .{step});
        const begin_at = std.mem.findPos(u8, trace, previous_end_at, begin_line) orelse return error.TestExpectedStageBegin;
        const end_line = try std.mem.print(&line_buffer, "[shutdown] stage name={s} ", .{step});
        previous_end_at = std.mem.findPos(u8, trace, begin_at, end_line) orelse return error.TestExpectedStageEnd;
    }
}

test "app teardown names each step that can wait when it starts" {
    const alloc = std.testing.allocator;
    const trace = try shutdownTraceOf(alloc, App.deinit);
    defer alloc.free(trace);

    try expectEachStageBegins(trace, &.{
        "stream_stop",   "background_stops", "worker_join",            "session_close",
        "hook_job_join", "trace_job_join",   "mcp_children_terminate", "credentials_save",
    });
    // Every begin, in the order the teardown runs its steps. A test app holds no terminal, so its release has
    // nothing to wait for and writes no begin; it holds no interactive session, so it writes no report.
    try expectStageBeginsInOrder(alloc, trace, &.{
        "stream_stop",        "background_stops",        "children_stop",           "worker_join",
        "cache_warmer_close", "finished_prompts_settle", "background_runtimes_end", "children_close",
        "session_close",      "transcript_loads_stop",   "persistence_finalize",    "hook_job_join",
        "trace_job_join",     "folder_trust_stop",       "mcp_children_terminate",  "mods_stop",
        "file_index_join",    "hook_runtimes_stop",      "credentials_save",        "workspace_stop",
    });
}

/// Fails unless the `stage_begin` lines in `trace` name exactly `steps`, in this order.
fn expectStageBeginsInOrder(alloc: Allocator, trace: []const u8, steps: []const []const u8) !void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    const marker = "[shutdown] stage_begin name=";
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, marker) orelse continue;
        const rest = line[at + marker.len ..];
        try names.append(alloc, rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse rest.len]);
    }
    try std.testing.expectEqual(steps.len, names.items.len);
    for (steps, names.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

// The step alone, not the whole exit: `shutdownForProcessExit` sets process-wide state, such as the MCP servers'
// exit flag, that would stop later tests from starting a server. A test app holds no terminal, as after an error
// path gave it back; tests/e2e/tui-hooks.test.ts checks that a quit begins this step first while fx holds it.
test "process exit's terminal release writes no second begin once the terminal was given back" {
    const alloc = std.testing.allocator;
    const trace = try shutdownTraceOf(alloc, struct {
        fn run(app: *App) void {
            var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
            app.releaseTerminalTraced(&shutdown_trace);
        }
    }.run);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "[shutdown] stage_begin name=terminal_release") == null);
    // A step that never began never ends either: no step has a mark of its own.
    try std.testing.expect(std.mem.find(u8, trace, "[shutdown] stage name=terminal_release") == null);
}

test "fresh session resize preflight keeps a pending draft until geometry settles" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    app.shell.has_committed_frame = true;
    resize_interlock.noteResizeSignal();
    defer _ = resize_interlock.takeResizePending();
    app.input_runtime.paste.owner = .decision_prompt;
    app.input_runtime.paste.decision_bytes = 4;

    try app.newSession(app.screenAgent());

    try std.testing.expect(!resize_interlock.resizePending());
    try std.testing.expect(app.shell.render_requests.resizeLifecyclePending());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy.? == .carry_forward);
    try std.testing.expectEqual(paste_framing.Owner.decision_prompt, app.input_runtime.paste.owner);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.paste.decision_bytes);
}

test "a /new whose scrollback handoff must wait keeps a waiting /model <name> until the switch goes ahead" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    // With no frame painted yet, the geometry check passes and the switch
    // reaches the scrollback handoff, which the full transcript holds.
    app.terminal.alternate_screen_owner = .full_transcript;
    defer app.terminal.alternate_screen_owner = .none;
    try app.model_cache.holdModelQuery("carbon");

    try app.newSession(app.screenAgent());

    // The switch is deferred, so the chat and its waiting name stay.
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    try std.testing.expect(app.model_cache.holdsModelQuery());
    try std.testing.expect(!app.model_cache.heldModelQueryIsStale());

    // The full transcript closes and the switch goes ahead: the name was for
    // the chat that closed.
    app.terminal.alternate_screen_owner = .none;
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, app.screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);
    try std.testing.expect(app.model_cache.heldModelQueryIsStale());
}

test "partial session handoff resize cancels the pending transition without exiting" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "old session retained\n", true);
    app.shell.has_committed_frame = true;
    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    app.shell.pending_session_scrollback_handoff = .{
        .remaining_rows = 1,
        .total_rows = 2,
        .terminal_cols = 80,
        .terminal_rows = 24,
    };
    app.shell.layout.cols = 78;
    app.shell.render_requests.observeResizeSignal(100, 100);
    const worker_alloc = std.heap.c_allocator;
    try app.screenAgent().worker.enqueueContextCompaction(.{
        .model = try worker_alloc.dupe(u8, "test/model"),
        .api_key = try worker_alloc.dupe(u8, "test-key"),
        .history = &.{},
    });
    app.screenAgent().worker.holdSessionTransition();
    try std.testing.expect((try app.screenAgent().worker.tryTakeNextWork(worker_alloc)) == null);

    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());

    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);
    try std.testing.expect(!app.screenAgent().worker.session_transition_held);
    try std.testing.expect(app.screenAgent().worker.queued_context_compaction != null);
    try std.testing.expect(!app.shell.sessionScrollbackHandoffPending());
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "old session retained") != null);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Session change cancelled") != null);
    try std.testing.expect(app.shell.render_requests.hasPending());
}

test "deferred session transition replays later input only after the fresh session installs" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    app.screenAgent().worker.holdSessionTransition();

    for ("hello") |byte| try app.handleTerminalInputByte(byte);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 5), app.terminal_input_runtime.deferred_session_input.items.len);
    try std.testing.expect(app.terminal_input_runtime.takeDeferredSessionInput() == null);

    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);
    try std.testing.expect(app.screenAgent().worker.session_transition_held);
    try std.testing.expect(try app_input_runtime.Runtime(App).flushDeferredSessionInput(&app, App.input_limits, max_prompt_history));
    app_session_runtime.Runtime(App).finishDeferredSessionInputReplay(&app, (&app).screenAgent());
    try std.testing.expect(!app.screenAgent().worker.session_transition_held);
    try std.testing.expectEqualStrings("hello", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.terminal_input_runtime.takeDeferredSessionInput() == null);
}

test "deferred session input stops replay after quit" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    app.screenAgent().worker.holdSessionTransition();
    for ("/quit\r/status\r") |byte| {
        try std.testing.expect(try app.terminal_input_runtime.deferSessionInputByte(alloc, byte, App.input_limits.composer_bytes));
    }
    try app.terminal_input_runtime.markDeferredSessionDeliveryEpoch(alloc);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(try app_input_runtime.Runtime(App).flushDeferredSessionInput(&app, App.input_limits, max_prompt_history));
    app_session_runtime.Runtime(App).finishDeferredSessionInputReplay(&app, (&app).screenAgent());
    try std.testing.expect(!app.screenAgent().worker.session_transition_held);
    try std.testing.expect(app.should_exit);
    try std.testing.expect(app.terminal_input_runtime.takeDeferredSessionInput() == null);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "* status:") == null);
}

/// Fills the native clear probe with `/exit` and a tail, so the next byte
/// overflows it while its cursor report is still outstanding.
fn holdExitInFullNativeClearProbe(app: *App) !void {
    const probe = &app.terminal_input_runtime.native_clear_probe;
    try probe.begin(app.alloc, 23, '/');
    try probe.retainBytes(app.alloc, "exit\r");
    while (probe.canRetainBytes(1)) try probe.retainBytes(app.alloc, "f");
    try app.terminal_input_runtime.terminal_cursor_probe.begin(.ansi_tagged, std.math.maxInt(i64));
}

fn nativeClearProbeExitTestApp(alloc: std.mem.Allocator, sink: std.Io.File) App {
    return .{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
}

/// A test's own trace file for one trace scope. `read` stops the trace and
/// returns what it wrote, owned by the caller.
const ExitDropTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator, scope: []const u8) !ExitDropTrace {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, scope);
        return .{ .tmp = tmp, .path = path };
    }

    fn read(self: *const ExitDropTrace, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, 8192);
    }

    fn deinit(self: *ExitDropTrace, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

// The "held /exit" tests below pin, from each path that replays held input,
// that `handleTerminalByteAcrossSessionTransition` in
// `src/core/app/app_input_runtime.zig` handles no byte once fx exits, and
// that each byte dropped then is traced by count, never by content.

test "a replayed /exit traces how many held bytes it drops" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitDropTrace.start(alloc, "native_clear");
    defer trace_log.deinit(alloc);

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = nativeClearProbeExitTestApp(alloc, sink);
    defer app.deinit();
    try holdExitInFullNativeClearProbe(&app);
    const held_after_exit = app.terminal_input_runtime.native_clear_probe.retainedInput().len - "/exit\r".len;

    try app.finishNativeClearProbe(false);
    try std.testing.expect(app.should_exit);

    const trace = try trace_log.read(alloc);
    defer alloc.free(trace);
    var expected_buf: [96]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buf);
    try expected.print("native_clear_probe held input dropped bytes={d} reason=exit_requested", .{held_after_exit});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, expected.buffered()));
    try std.testing.expect(std.mem.find(u8, trace, "ffff") == null);
}

test "a held /exit that a typed byte overflows handles no byte after it" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitDropTrace.start(alloc, "input");
    defer trace_log.deinit(alloc);

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = nativeClearProbeExitTestApp(alloc, sink);
    defer app.deinit();
    try holdExitInFullNativeClearProbe(&app);

    try app.handleNativeClearProbeInput('x');

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    const trace = try trace_log.read(alloc);
    defer alloc.free(trace);
    // The typed byte is the one dropped; the trace names a count, never the byte.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "terminal input dropped bytes=1 reason=quit"));
}

test "a held /exit that overflows handles none of the cursor probe's deferred bytes" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitDropTrace.start(alloc, "input");
    defer trace_log.deinit(alloc);

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = nativeClearProbeExitTestApp(alloc, sink);
    defer app.deinit();
    try holdExitInFullNativeClearProbe(&app);
    // A cut cursor report: its first bytes go to input, and the Esc that may
    // start the next report waits in the probe until it expires.
    for ("\x1b[1") |byte| {
        try std.testing.expect(app.terminal_input_runtime.terminal_cursor_probe.feed(byte) == .pending);
    }

    try app.handleNativeClearProbeInput(0x1b);

    try std.testing.expect(app.should_exit);
    try std.testing.expect(!app.terminal_input_runtime.terminal_action_decoder.hasPending());
    const trace = try trace_log.read(alloc);
    defer alloc.free(trace);
    // The first of the three forwarded bytes reaches the exit check; the two
    // after it are dropped with it.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "cursor probe forwarded input dropped bytes=2 reason=quit"));
}

test "a held /exit that a deferred byte ends drops and traces the rest of the deferred bytes" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitDropTrace.start(alloc, "input");
    defer trace_log.deinit(alloc);

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = nativeClearProbeExitTestApp(alloc, sink);
    defer app.deinit();
    try holdExitInFullNativeClearProbe(&app);
    // A cut cursor report that the probe defers when it expires.
    for ("\x1b[12") |byte| {
        try std.testing.expect(app.terminal_input_runtime.terminal_cursor_probe.feed(byte) == .pending);
    }
    try std.testing.expect(app.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp()));

    try std.testing.expect(!try app.retainDeferredNativeClearProbeInput());

    try std.testing.expect(app.should_exit);
    try std.testing.expect(app.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte() == null);
    const trace = try trace_log.read(alloc);
    defer alloc.free(trace);
    // The Esc overflows the probe and the `[` reaches the exit check; the two
    // digits after them are dropped.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "cursor probe deferred input dropped bytes=2 reason=quit"));
}

test "a held /exit that a deferred byte overflows handles no byte after it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = nativeClearProbeExitTestApp(alloc, sink);
    defer app.deinit();
    try holdExitInFullNativeClearProbe(&app);

    try app.handleCursorDeferredInputByte('x');

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "a held /exit that the theme monitor's forwarded Esc overflows traces the rest of its batch" {
    const alloc = std.testing.allocator;
    var trace_log = try ExitDropTrace.start(alloc, "input");
    defer trace_log.deinit(alloc);

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = nativeClearProbeExitTestApp(alloc, sink);
    defer app.deinit();
    try holdExitInFullNativeClearProbe(&app);
    // A cut cursor report waits in the probe, so the next Esc forwards it.
    for ("\x1b[1") |byte| {
        try std.testing.expect(app.terminal_input_runtime.terminal_cursor_probe.feed(byte) == .pending);
    }
    const monitor = &app.terminal_input_runtime.terminal_theme_monitor;
    monitor.start();
    // `\x1b[x` is no reply the monitor knows, so it forwards all three bytes
    // at once, and the Esc first.
    for ("\x1b[") |byte| try app.handleThemeMonitorByte(byte);
    try std.testing.expect(!app.should_exit);

    try app.handleThemeMonitorByte('x');

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    const trace = try trace_log.read(alloc);
    defer alloc.free(trace);
    // The Esc overflows the probe and its held `/exit` ends fx; the `[` and
    // the `x` after it are dropped.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "theme monitor forwarded input dropped bytes=2 reason=quit"));
}

test "active native turn cancels before resize-deferred session handoff" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    app.shell.has_committed_frame = true;
    app.shell.render_requests.observeResizeSignal(100, 100);
    app.screenAgent().worker.worker_processing = true;
    try app.newSession(app.screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_wait.? == .worker);
    try std.testing.expect(app.screenAgent().worker.isCancelRequested());
    try std.testing.expect(app.screenAgent().worker.session_transition_held);

    app.screenAgent().worker.worker_processing = false;
    app.shell.has_committed_frame = false;
    app.main_agent.session_persistence.pending_live_session_wait = .{ .worker = 1 };
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_wait == null);
    try std.testing.expect(!app.screenAgent().worker.session_transition_held);
}

test "deferred paste settles before input from the next delivery epoch" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    app.screenAgent().worker.holdSessionTransition();
    for ("\x1b[200~hello\x1b[201~") |byte| try app.handleTerminalInputByte(byte);
    try app.terminal_input_runtime.markDeferredSessionDeliveryEpoch(alloc);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(try app_input_runtime.Runtime(App).flushDeferredSessionInput(&app, App.input_limits, max_prompt_history));
    try std.testing.expect(!app.input_runtime.paste.active());
    const pasted_input_len = app.input_runtime.edit_state.input.items.len;
    try std.testing.expect(pasted_input_len > 0);
    try app.handleTerminalInputByte('x');
    app_session_runtime.Runtime(App).finishDeferredSessionInputReplay(&app, (&app).screenAgent());
    try std.testing.expect(!app.input_runtime.paste.active());
    try std.testing.expect(app.input_runtime.edit_state.input.items.len > pasted_input_len);
}

test "stalled fresh-session handoff replays Ctrl+C after timeout" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "old session retained\n", true);
    app.shell.has_committed_frame = true;
    app.shell.render_requests.observeResizeSignal(100, 100);
    try app.newSession(app.screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    try std.testing.expect(app.screenAgent().worker.session_transition_held);

    const worker_alloc = std.heap.c_allocator;
    try app.screenAgent().worker.enqueueContextCompaction(.{
        .model = try worker_alloc.dupe(u8, "test/model"),
        .api_key = try worker_alloc.dupe(u8, "test-key"),
        .history = &.{},
    });
    for ("draft") |byte| try app.handleTerminalInputByte(byte);
    for ("\x1b[99;5u") |byte| try app.handleTerminalInputByte(byte);
    try app.terminal_input_runtime.markDeferredSessionDeliveryEpoch(alloc);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.screenAgent().worker.queued_context_compaction != null);
    app.main_agent.session_persistence.pending_live_session_wait = .{ .geometry = 1 };
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);
    try std.testing.expect(app.screenAgent().worker.session_transition_held);
    try std.testing.expect(try app_input_runtime.Runtime(App).flushDeferredSessionInput(&app, App.input_limits, max_prompt_history));
    app_session_runtime.Runtime(App).finishDeferredSessionInputReplay(&app, (&app).screenAgent());

    try std.testing.expect(!app.screenAgent().worker.session_transition_held);
    try std.testing.expect(app.screenAgent().worker.queued_context_compaction == null);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "old session retained") != null);
    try std.testing.expect(app.terminal_input_runtime.takeDeferredSessionInput() == null);
    try std.testing.expect(!app.should_exit);
}

test "replayed new command retains the worker hold through a second deferred transition" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    app.shell.has_committed_frame = true;
    app.shell.render_requests.observeResizeSignal(100, 100);
    try app.newSession(app.screenAgent());

    const worker_alloc = std.heap.c_allocator;
    try app.screenAgent().worker.enqueueContextCompaction(.{
        .model = try worker_alloc.dupe(u8, "test/model"),
        .api_key = try worker_alloc.dupe(u8, "test-key"),
        .history = &.{},
    });
    for ("/new\r") |byte| try app.handleTerminalInputByte(byte);
    try app.terminal_input_runtime.markDeferredSessionDeliveryEpoch(alloc);
    app.main_agent.session_persistence.pending_live_session_wait = .{ .geometry = 1 };
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(app.screenAgent().worker.session_transition_held);
    try std.testing.expect((try app.screenAgent().worker.tryTakeNextWork(worker_alloc)) == null);

    try std.testing.expect(try app_input_runtime.Runtime(App).flushDeferredSessionInput(&app, App.input_limits, max_prompt_history));
    app_session_runtime.Runtime(App).finishDeferredSessionInputReplay(&app, (&app).screenAgent());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    try std.testing.expect(app.screenAgent().worker.session_transition_held);
    try std.testing.expect(app.screenAgent().worker.queued_context_compaction != null);
    try std.testing.expect((try app.screenAgent().worker.tryTakeNextWork(worker_alloc)) == null);
}

test "quit exits after a timed-out handoff without a completed input epoch" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.enableShadowVt(alloc);
    app.shell.has_committed_frame = true;
    app.shell.render_requests.observeResizeSignal(100, 100);
    try app.newSession(app.screenAgent());
    for ("/quit\r") |byte| try app.handleTerminalInputByte(byte);
    try std.testing.expect(app.terminal_input_runtime.takeDeferredSessionInput() == null);
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    app.main_agent.session_persistence.pending_live_session_wait = .{ .geometry = 1 };
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(try app_input_runtime.Runtime(App).flushDeferredSessionInput(&app, App.input_limits, max_prompt_history));
    app_session_runtime.Runtime(App).finishDeferredSessionInputReplay(&app, (&app).screenAgent());

    try std.testing.expect(app.should_exit);
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);
    try std.testing.expect(!app.screenAgent().worker.session_transition_held);
    try std.testing.expect(app.terminal_input_runtime.takeDeferredSessionInput() == null);
}

test "raw benchmark preflight matches no-arg FX_BENCH presence" {
    const no_args = [_][*:0]const u8{"fx"};
    const help_args = [_][*:0]const u8{ "fx", "help" };
    const bench_env = [_:null]?[*:0]const u8{"FX_BENCH=1"};
    const empty_env = [_:null]?[*:0]const u8{};

    try std.testing.expect(shouldRunBenchmarkNoArgRaw(no_args[0..], @ptrCast(&bench_env)));
    try std.testing.expect(!shouldRunBenchmarkNoArgRaw(help_args[0..], @ptrCast(&bench_env)));
    try std.testing.expect(!shouldRunBenchmarkNoArgRaw(no_args[0..], @ptrCast(&empty_env)));
}

test "terminal help styling respects terminal capability and color opt-outs" {
    try std.testing.expectEqual(command_specs.HelpStyle.ansi, topLevelHelpStyleForValues(true, false, false));
    try std.testing.expectEqual(command_specs.HelpStyle.plain, topLevelHelpStyleForValues(false, false, false));
    try std.testing.expectEqual(command_specs.HelpStyle.plain, topLevelHelpStyleForValues(true, true, false));
    try std.testing.expectEqual(command_specs.HelpStyle.plain, topLevelHelpStyleForValues(true, false, true));
}

test "follow up prompt card top margin is renderer-owned" {
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = std.testing.allocator,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer {
        app.shell.deinit(std.testing.allocator);
        app.screenAgent().session.deinit(std.testing.allocator);
    }

    try app.screenAgent().session.appendAssistantHistoryTurn(std.testing.allocator, "hi", "hello");
    try app.writeTranscript("hello\n", true);
    try app.writeUserPromptCard(app.screenAgent(), .{ .text = @constCast("follow up") });

    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "hello\n\n") == null);

    const rendered = try transcript_runtime.renderEntriesToBytes(std.testing.allocator, app.shell.notebook.entries.items, app.shell.layout.cols, .{});
    defer std.testing.allocator.free(rendered);

    try std.testing.expect(std.mem.find(u8, rendered, "hello\n\n") != null);
}

test "follow up prompt card does not over-pad when assistant ends with blank row" {
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = std.testing.allocator,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer {
        app.shell.deinit(std.testing.allocator);
        app.screenAgent().session.deinit(std.testing.allocator);
    }

    try app.screenAgent().session.appendAssistantHistoryTurn(std.testing.allocator, "hi", "hello");
    try app.writeTranscript("hello\n\n", true);
    try app.writeUserPromptCard(app.screenAgent(), .{ .text = @constCast("follow up") });

    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "hello\n\n\n") == null);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "hello\n\n") != null);
}

test "diff block writes are classified" {
    const alloc = std.testing.allocator;
    const c_alloc = std.heap.c_allocator;
    const diff_mod = @import("core/output/diff.zig");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = alloc,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer {
        for (app.screenAgent().diff_entries.items) |*entry| entry.deinit(c_alloc);
        app.screenAgent().diff_entries.deinit(c_alloc);
        app.shell.deinit(alloc);
        app.screenAgent().session.deinit(alloc);
    }

    const payload = agent_runtime.DiffEntryPayload{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    };
    errdefer diff_mod.freeDiffEntryPayload(c_alloc, payload);

    try app.registerAndEmitDiffBlock(app.screenAgent(), payload);

    try std.testing.expect(app.shell.notebook.entries.items.len > 0);
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.diff_block,
        app.shell.notebook.entries.items[app.shell.notebook.entries.items.len - 1].raw_bytes.class,
    );
}

test "deferred resumed diff builds once and degrades to its preview" {
    const alloc = std.testing.allocator;
    const c_alloc = std.heap.c_allocator;
    const diff_mod = @import("core/output/diff.zig");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = alloc,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer {
        for (app.screenAgent().diff_entries.items) |*entry| entry.deinit(c_alloc);
        app.screenAgent().diff_entries.deinit(c_alloc);
        app.shell.deinit(alloc);
        app.screenAgent().session.deinit(alloc);
    }

    const lifecycle: types.ToolLifecycleId = .{ .turn_id = 3, .call_id = "call_deferred" };
    var payload = agent_runtime.DiffEntryPayload{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    };
    payload.deferred = diff_mod.DeferredFullDiff.clone(
        c_alloc,
        "call_deferred",
        "diff-0000000000000000-0000000000000000.json",
        lifecycle,
    ) catch |err| {
        diff_mod.freeDiffEntryPayload(c_alloc, payload);
        return err;
    };
    try app.registerAndEmitDiffBlock(app.screenAgent(), payload);
    const id = app.screenAgent().diff_entries.items[0].id;
    // Registering and drawing a resumed edit builds nothing; the full diff
    // waits for the full transcript to ask for it.
    try std.testing.expect(app.screenAgent().diff_entries.items[0].deferred != null);
    try std.testing.expect(app.screenAgent().diff_entries.items[0].full == null);

    // No saved session owns the snapshots: the entry falls back to its
    // preview, and the failed build is not retried on every lookup.
    try std.testing.expect(!App.hasFullDiffForLifecycle(&app, lifecycle));
    try std.testing.expect(app.screenAgent().diff_entries.items[0].deferred == null);
    try std.testing.expect(App.fullDiffForMarker(&app, id) == null);
    try std.testing.expect(app.screenAgent().diff_entries.items[0].full == null);
}

test "prompt card wraps image badges in OSC 8 hyperlinks" {
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = std.testing.allocator,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer {
        app.shell.deinit(std.testing.allocator);
        app.screenAgent().session.deinit(std.testing.allocator);
    }

    var images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/tmp/a.png"), .media_type = @constCast("image/png") },
    };
    try app.writeUserPromptCard(app.screenAgent(), .{ .text = @constCast("[Image #1]"), .images = &images });

    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "\x1b]8;;file:///tmp/a.png\x1b\\[Image 1]\x1b]8;;\x1b\\") != null);
    const reconstructed = try transcript_runtime.renderEntriesToBytes(std.testing.allocator, app.shell.notebook.entries.items, app.shell.layout.cols, .{});
    defer std.testing.allocator.free(reconstructed);
    try std.testing.expect(std.mem.find(u8, reconstructed, "\x1b]8;;file:///tmp/a.png\x1b\\[Image 1]\x1b]8;;\x1b\\") != null);
}

test "/version command writes version to transcript" {
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());

    var app = App{
        .alloc = std.testing.allocator,
        .shell = .{
            .stdout_file = sink,
            .layout = .{
                .rows = 24,
                .cols = 80,
                .content_bottom = 21,
                .divider_top_row = 22,
                .input_row = 23,
                .divider_bottom_row = 24,
                .hint_row = 22,
            },
        },
    };
    defer app.shell.deinit(std.testing.allocator);

    try app.handleCommand("/version");

    try std.testing.expectEqual(@as(usize, 1), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .semantic_notice);
    const notice = app.shell.notebook.entries.items[0].semantic_notice;
    try std.testing.expectEqualStrings("version", notice.topic);
    try std.testing.expectEqual(types.NoticeTone.neutral, notice.tone);
    try std.testing.expect(std.mem.find(u8, notice.body, version) != null);
}

test "normalize assistant text removes markdown emphasis and leading blank lines" {
    const normalized = try agent_runtime.normalizeAssistantTextForDisplay(std.testing.allocator, "\n\n**Hola** `mundo`");
    defer std.testing.allocator.free(normalized);

    try std.testing.expectEqualStrings("Hola mundo", normalized);
}

test "semantic code block preserves indentation on wrapped continuation rows" {
    const alloc = std.testing.allocator;
    var entries: std.ArrayList(transcript_runtime.TranscriptEntry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit(alloc);
        entries.deinit(alloc);
    }

    const block = assistant_presentation.CodeBlockPayload{
        .language = try alloc.dupe(u8, "text"),
        .code = try alloc.dupe(u8, "  abcdefghijkl\n"),
    };
    try entries.append(alloc, .{ .assistant_code_block = .{ .id = 1, .block = block } });

    const wide = try transcript_runtime.renderEntriesToBytes(alloc, entries.items, 80, .{});
    defer alloc.free(wide);
    try std.testing.expect(std.mem.find(u8, wide, "text") != null);
    try std.testing.expect(std.mem.find(u8, wide, "─") != null);
    try std.testing.expect(std.mem.find(u8, wide, "│") == null);
    try std.testing.expect(std.mem.find(u8, wide, "  abcdefghijkl") != null);

    const narrow = try transcript_runtime.renderEntriesToBytes(alloc, entries.items, 12, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "\n    ijkl\n") != null);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 12);
    }

    const tiny = try transcript_runtime.renderEntriesToBytes(alloc, entries.items, 1, .{});
    defer alloc.free(tiny);
    try std.testing.expect(std.mem.find(u8, tiny, "┌") == null);
    lines = std.mem.splitScalar(u8, tiny, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 1);
    }

    var wide_rune_entries: std.ArrayList(transcript_runtime.TranscriptEntry) = .empty;
    defer {
        for (wide_rune_entries.items) |*entry| entry.deinit(alloc);
        wide_rune_entries.deinit(alloc);
    }
    const wide_rune_block = assistant_presentation.CodeBlockPayload{
        .language = try alloc.dupe(u8, "text"),
        .code = try alloc.dupe(u8, " a\xf0\x9f\x98\x80\n"),
    };
    try wide_rune_entries.append(alloc, .{ .assistant_code_block = .{ .id = 2, .block = wide_rune_block } });

    const boxed_wide_rune = try transcript_runtime.renderEntriesToBytes(alloc, wide_rune_entries.items, 6, .{});
    defer alloc.free(boxed_wide_rune);
    lines = std.mem.splitScalar(u8, boxed_wide_rune, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 6);
    }

    const unboxed_wide_rune = try transcript_runtime.renderEntriesToBytes(alloc, wide_rune_entries.items, 2, .{});
    defer alloc.free(unboxed_wide_rune);
    lines = std.mem.splitScalar(u8, unboxed_wide_rune, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 2);
    }
}

test {
    // Every file with named tests, so a test build filtered by name still
    // compiles them (scripts/unit_test_shards.py).
    _ = @import("unit_test_files.zig");
    _ = @import("core/agent/runtime/journal.zig");
    _ = @import("core/session/libfx_journal.zig");
    _ = @import("mcp/mcp.zig");
    _ = @import("hooks/hooks.zig");
    _ = @import("core/hooks_host/hooks_host.zig");
    _ = @import("core/hooks_host/decoder_tests.zig");
    _ = @import("core/mcp_host/host.zig");
    _ = @import("core/mcp_host/runtime.zig");
    _ = @import("core/app/app_mcp_runtime.zig");
    _ = @import("core/mcp_host/owner_client.zig");
    _ = @import("core/mcp_host/wire_tests.zig");
    _ = @import("core/tool_bridge/tool_bridge.zig");
    _ = @import("core/mcp_host/mcp_call_client.zig");
    _ = @import("core/mcp_host/verbs.zig");
    _ = @import("core/mcp_host/login_words.zig");
    _ = @import("core/mcp/tool_lookup.zig");
    _ = @import("core/recovery/recovery.zig");
    _ = @import("core/flight_recorder/flight_recorder.zig");
    _ = @import("core/rex_rename/rex_rename.zig");
    _ = @import("core/app/personal_shortcut_runtime.zig");
    _ = @import("core/quiesce/quiesce.zig");
    _ = @import("core/continuation/continuation.zig");
    _ = @import("core/team_readiness/team_readiness.zig");
    _ = @import("napi_fetch_state.zig");
    _ = @import("core/config/model_provider.zig");
    _ = @import("core/config/configured_provider.zig");
    _ = @import("core/shortcuts/shortcuts.zig");
    _ = @import("gateway/chat_completions_protocol.zig");
    _ = @import("gateway/function_tools.zig");
    _ = @import("core/shared/json_depth.zig");
    _ = @import("core/shared/net_proxy.zig");
    _ = provider_runtime;
    _ = @import("acp/prompt.zig");
    _ = @import("acp/server.zig");
    _ = @import("acp/libfx_hooks.zig");
    _ = @import("acp/types.zig");
    _ = @import("protocol/spec/schemas.zig");
    _ = @import("core/mcp_host/model.zig");
    _ = @import("core/output/activity_status.zig");
    _ = @import("core/agent/agent_runtime.zig");
    _ = @import("core/agent/execution_memory.zig");
    _ = @import("core/agent/runtime/assistant_stream.zig");
    _ = @import("core/agent/runtime/execution_memory.zig");
    _ = @import("core/agent/runtime/tool_admission.zig");
    _ = @import("core/agent/tool_preparation.zig");
    _ = @import("core/agent/runtime/prompt_context.zig");
    _ = @import("core/agent/runtime/runtime_context.zig");
    _ = @import("core/agent/runtime/effort_anchor.zig");
    _ = @import("core/agent/runtime/user_hooks.zig");
    _ = @import("core/app/app_agent_runtime.zig");
    _ = @import("core/app/app_auth_runtime.zig");
    _ = auth_runtime;
    _ = @import("core/auth/auth_transition.zig");
    _ = @import("core/auth/command_token.zig");
    _ = @import("core/auth/command_helper.zig");
    _ = @import("core/auth/command_auth.zig");
    _ = @import("core/mods/manifest.zig");
    _ = @import("core/mods/mod_pins.zig");
    _ = @import("core/mods/pins.zig");
    _ = @import("core/mods/source.zig");
    _ = @import("core/mods/mods.zig");
    _ = @import("core/mods/verbs.zig");
    _ = @import("core/app/app_mods_runtime.zig");
    _ = @import("core/app/provider_picker_runtime.zig");
    _ = @import("core/workspace/context_contract.zig");
    _ = @import("core/workspace/subagent_turn_metrics.zig");
    _ = @import("core/workspace/output_limit_metrics.zig");
    _ = @import("core/workspace/workspace_access.zig");
    _ = @import("core/workspace/tool_call_metrics.zig");
    _ = @import("core/workspace/workspace_commands.zig");
    _ = @import("core/workspace/auto_review_metrics.zig");
    _ = @import("core/app/app_workspace_runtime.zig");
    _ = @import("core/app/app_bootstrap_runtime.zig");
    _ = @import("core/app/app_hook_job_runtime.zig");
    _ = @import("core/app/app_trace_job_runtime.zig");
    _ = @import("core/app/app_hook_gate_runtime.zig");
    _ = @import("core/app/app_callbacks.zig");
    _ = @import("core/app/app_commands.zig");
    _ = @import("core/app/usage_host.zig");
    _ = @import("usage/usage.zig");
    _ = credits_lookup;
    _ = token_pass_check;
    _ = token_pass_runtime;
    _ = @import("core/app/app_entry_runtime.zig");
    _ = @import("core/app/app_input_runtime.zig");
    _ = input_submit_runtime;
    _ = @import("core/app/app_lifecycle.zig");
    _ = @import("core/app/model_cache_runtime.zig");
    _ = @import("core/app/app_process_runtime.zig");
    _ = @import("core/app/app_render_runtime.zig");
    _ = @import("core/app/input_interrupt_runtime.zig");
    _ = @import("ui/footer/render_input.zig");
    _ = @import("ui/footer/surface_frame.zig");
    _ = @import("ui/footer/paint_plan.zig");
    _ = @import("ui/render_request.zig");
    _ = @import("core/skills/skill_loading.zig");
    _ = @import("core/app/app_session_runtime.zig");
    _ = @import("core/session/session_persistence.zig");
    _ = @import("core/app/app_upgrade_runtime.zig");
    _ = @import("core/app/app_worker_runtime.zig");
    _ = @import("ui/event_loop.zig");
    _ = @import("ui/loop_timeout.zig");
    _ = @import("ui/terminal/theme_detection.zig");
    _ = @import("ui/resize_tests.zig");
    _ = @import("ui/transcript/transcript_window_fuzz.zig");
    _ = @import("ui/transcript/frozen_prefix_tests.zig");
    _ = @import("ui/transcript/transcript_window_shell.zig");
    _ = @import("ui/transcript/transcript_window_runtime_tests.zig");
    _ = @import("ui/transcript/frozen_prefix.zig");
    _ = @import("ui/assistant/pacer.zig");
    _ = @import("ui/render_engine/assistant_wrap.zig");
    _ = @import("ui/render_engine/transcript_blocks.zig");
    _ = @import("ui/render_engine/table_layout.zig");
    _ = @import("ui/render_engine/transcript_measure.zig");
    _ = @import("ui/render_engine/viewport_selection.zig");
    _ = @import("core/agent/assistant_presentation.zig");
    _ = @import("core/agent/presentation/inline_render.zig");
    _ = @import("core/upgrade/auto_upgrade.zig");
    _ = @import("core/cli/cli_ask.zig");
    _ = @import("core/cli/cli_replay.zig");
    _ = @import("core/cli/cli_surface.zig");
    _ = @import("core/cli/hook_verbs.zig");
    _ = @import("core/slack/install.zig");
    _ = @import("core/workspace/change_tracker.zig");
    _ = @import("core/shared/base64_decode.zig");
    _ = @import("core/shared/collections.zig");
    _ = @import("core/slash_commands/command_router.zig");
    _ = @import("core/slash_commands/command_specs.zig");
    _ = @import("core/config/config_runtime.zig");
    _ = @import("core/config/settings_keys.zig");
    _ = @import("core/config/settings_store.zig");
    _ = @import("core/config/settings_schema.zig");
    _ = @import("core/cli/cli_config.zig");
    _ = @import("core/session/session_title_generation.zig");
    _ = @import("ui/footer/agents_menu_presentation.zig");
    _ = @import("ui/footer/compact_command_menu_presentation.zig");
    _ = @import("ui/footer/settings_menu_presentation.zig");
    _ = @import("builtins/context.zig");
    _ = @import("builtins/gateway.zig");
    _ = @import("builtins/gateway/typesafe_permission_reviewer.zig");
    _ = @import("builtins/hooks.zig");
    _ = @import("core/shared/child_wait.zig");
    _ = @import("core/shared/tls_roots.zig");
    _ = @import("core/shared/debug_trace.zig");
    _ = @import("core/output/diff.zig");
    _ = @import("core/output/full_transcript_metadata.zig");
    _ = @import("core/shared/display_width.zig");
    _ = @import("core/shared/gateway_error_format.zig");
    _ = @import("core/shared/history_range.zig");
    _ = @import("core/shared/hold_marker.zig");
    _ = @import("core/cli/doctor_runtime.zig");
    _ = @import("core/cli/doctor_probes.zig");
    _ = @import("core/cli/doctor_child_status.zig");
    _ = @import("core/auth/login_flow.zig");
    _ = @import("core/auth/chatgpt_oauth.zig");
    _ = @import("core/auth/provider_catalog.zig");
    _ = @import("gateway/openai_codex_models.zig");
    _ = @import("gateway/openai_codex.zig");
    _ = @import("gateway/responses_protocol.zig");
    _ = @import("gateway/anthropic_messages_protocol.zig");
    _ = @import("gateway/openai_codex_permission_reviewer.zig");
    _ = @import("core/auth/grok_session.zig");
    _ = @import("core/auth/grok_oauth.zig");
    _ = @import("core/auth/subscription_logout.zig");
    _ = @import("gateway/xai_grok_models.zig");
    _ = @import("core/gateway/provider_versions.zig");
    _ = @import("gateway/xai_grok.zig");
    _ = @import("gateway/xai_grok_permission_reviewer.zig");
    _ = @import("gateway/gemini_errors.zig");
    _ = @import("gateway/gemini_interactions_protocol.zig");
    _ = @import("gateway/google_gemini.zig");
    _ = @import("gateway/google_gemini_models.zig");
    _ = @import("gateway/google_gemini_permission_reviewer.zig");
    _ = credentials;
    _ = @import("core/auth/oauth.zig");
    _ = @import("core/auth/dpop.zig");
    _ = @import("core/auth/google_oauth.zig");
    _ = @import("core/auth/google_refresh.zig");
    _ = @import("core/auth/google_session.zig");
    _ = @import("core/auth/oauth_session.zig");
    _ = @import("core/auth/pending_revocation.zig");
    _ = @import("core/mcp_host/kept_sign_outs.zig");
    _ = @import("core/auth/secret.zig");
    _ = @import("core/auth/subscription_session.zig");
    _ = @import("core/auth/browser_callback.zig");
    _ = @import("core/shared/testing_allocator.zig");
    _ = @import("core/shared/testing_threads.zig");
    _ = @import("core/workspace/file_index.zig");
    _ = @import("core/workspace/workspace_capture.zig");
    _ = @import("core/workspace/capture_store.zig");
    _ = @import("core/agent/runtime/deps.zig");
    _ = @import("core/workspace/capture_retention.zig");
    _ = @import("core/workspace/turn_capture.zig");
    _ = @import("core/shared/repo_path.zig");
    _ = @import("core/workspace/path_completion.zig");
    _ = @import("core/workspace/directory_completion_job.zig");
    _ = @import("core/indexer/indexer.zig");
    _ = @import("core/agents/agents.zig");
    _ = @import("core/app/app_agents_runtime.zig");
    _ = @import("core/app/host_record.zig");
    _ = @import("core/profiles/profiles.zig");
    _ = @import("core/profiles/started_with.zig");
    _ = @import("core/input/file_completion_state.zig");
    _ = @import("gateway/vercel_protocol.zig");
    _ = @import("core/gateway/provider_set.zig");
    _ = @import("core/gateway/model_catalog.zig");
    _ = @import("core/gateway/gateway_provider.zig");
    _ = @import("gateway/chat_completions.zig");
    _ = @import("gateway/configured_transport.zig");
    _ = @import("gateway/catalog_fetch_failure.zig");
    _ = @import("core/github/git_context.zig");
    _ = @import("core/github/github_publish.zig");
    _ = @import("core/github/github_workflows.zig");
    _ = @import("core/hosts/host.zig");
    _ = @import("core/hosts/native_keychain_reply_tests.zig");
    _ = @import("core/hosts/native.zig");
    _ = @import("core/hooks/common.zig");
    _ = @import("core/hooks/definitions.zig");
    _ = @import("core/hooks/prompt.zig");
    _ = @import("core/hooks/runtime.zig");
    _ = @import("core/images/clipboard_read.zig");
    _ = @import("core/images/image_attachments.zig");
    _ = @import("core/images/image_commands.zig");
    _ = @import("core/images/still_image.zig");
    _ = @import("core/shared/input_loop_guard.zig");
    _ = @import("core/shared/io.zig");
    _ = @import("core/shared/leased_lock.zig");
    _ = @import("core/shared/message.zig");
    _ = @import("core/shared/token_estimate.zig");
    _ = @import("core/shell_command/command_effect.zig");
    _ = @import("core/shell_command/safe_git.zig");
    _ = @import("core/execution/router.zig");
    _ = @import("core/runner/runner.zig");
    _ = @import("core/execution/command_runner.zig");
    _ = @import("core/permissions/direct_command.zig");
    _ = @import("core/permissions/auto_classifier.zig");
    _ = @import("core/permissions/review_record.zig");
    _ = @import("core/permissions/command_admission.zig");
    _ = @import("core/mcp/tool_result.zig");
    _ = @import("core/mcp/tool_search.zig");
    _ = @import("core/mcp/http_config.zig");
    _ = @import("core/mcp/project_config.zig");
    _ = @import("acp/mcp_servers.zig");
    _ = @import("core/mcp/elicitation_interaction.zig");
    _ = @import("core/config/model_capabilities.zig");
    _ = @import("core/output/output_contracts.zig");
    _ = @import("core/output/session_list_text.zig");
    _ = @import("core/workspace/pathing.zig");
    _ = @import("core/workspace/current_branch.zig");
    _ = @import("core/workspace/repo_root.zig");
    _ = @import("core/workspace/statusline_identity.zig");
    _ = @import("core/permissions/permission_gate.zig");
    _ = @import("core/permissions/permissions.zig");
    _ = @import("core/execution/process_identity.zig");
    _ = @import("core/execution/process_provider.zig");
    _ = @import("core/execution/managed_execution_contract.zig");
    _ = @import("core/execution/managed_execution.zig");
    _ = @import("core/execution/process_tree.zig");
    _ = @import("core/config/prompt_policy.zig");
    _ = @import("core/workspace/record_tape.zig");
    _ = @import("core/session/session.zig");
    _ = @import("core/session/session_commands.zig");
    _ = @import("core/session/session_json.zig");
    _ = @import("core/session/session_store.zig");
    _ = @import("core/session/session_adapter.zig");
    _ = @import("core/session/v1_conversion.zig");
    _ = @import("core/session/session_catalog_cache.zig");
    _ = @import("core/session/session_layout.zig");
    _ = @import("core/session/prompt_history_store.zig");
    _ = @import("core/app/prompt_history_runtime.zig");
    _ = @import("core/session/web_fetch_artifacts.zig");
    _ = @import("core/skills/skill_runtime.zig");
    _ = @import("core/subagent/domain.zig");
    _ = @import("core/subagent/child_state.zig");
    _ = @import("core/subagent/managed_owner.zig");
    _ = @import("core/subagent/execution.zig");
    _ = @import("core/subagent/agent_adapter.zig");
    _ = @import("core/subagent/tool_host.zig");
    _ = @import("core/subagent/authority.zig");
    _ = @import("core/subagent/approval_registry.zig");
    _ = @import("core/subagent/reports.zig");
    _ = @import("core/shared/agent_frame.zig");
    _ = @import("core/terminal/contracts.zig");
    _ = @import("core/terminal/operation.zig");
    _ = @import("core/terminal/shell_resolver.zig");
    _ = @import("core/terminal/shell_snapshot.zig");
    _ = @import("core/terminal/native_session.zig");
    _ = @import("core/terminal/recovery.zig");
    _ = @import("core/terminal/store.zig");
    _ = @import("core/terminal/client.zig");
    _ = @import("core/terminal/managed_observer.zig");
    _ = @import("tools/shell/shell.zig");
    _ = @import("tools/shell/process_provider.zig");
    _ = @import("core/app/input_approval_runtime.zig");
    _ = @import("acp/sessions.zig");
    _ = @import("core/shared/text_utils.zig");
    _ = @import("core/shared/wildcard.zig");
    _ = @import("core/shared/testing_listener.zig");
    _ = @import("core/tooling/tool_projection.zig");
    _ = @import("core/tooling/tool_dispatch.zig");
    _ = @import("core/tooling/tool_set.zig");
    _ = @import("core/hosts/js_host_workspace.zig");
    _ = @import("core/hosts/js_host_clipboard.zig");
    _ = @import("core/hosts/js_host_url_opener.zig");
    _ = @import("core/session/js_host_prompt_history.zig");
    _ = @import("core/hosts/browser_capabilities.zig");
    _ = @import("core/tooling/tool_args.zig");
    _ = @import("core/tooling/tool_result_errors.zig");
    _ = @import("core/tooling/shell_result_notice.zig");
    _ = @import("core/tooling/tool_runtime.zig");
    _ = @import("core/tooling/tool_specs.zig");
    _ = @import("core/tooling/toolbox.zig");
    _ = @import("builtins/commands.zig");
    _ = @import("builtins/mcp.zig");
    _ = @import("builtins/modes.zig");
    _ = @import("builtins/providers.zig");
    _ = @import("builtins/tools.zig");
    _ = @import("tools/agent/ask_user_question.zig");
    _ = @import("builtins/browser_workspace_tools.zig");
    _ = @import("core/tooling/model_request_budget.zig");
    _ = @import("core/tooling/web_fetch_runtime.zig");
    _ = @import("core/tooling/web_search_policy.zig");
    _ = @import("core/tooling/web_search_runtime.zig");
    _ = @import("gateway/web_search.zig");
    _ = @import("gateway/web_search_types.zig");
    _ = @import("tools/web/http_fetch.zig");
    _ = @import("tools/web/content.zig");
    _ = @import("tools/web/html_to_markdown.zig");
    _ = @import("tools/filesystem/read_file.zig");
    _ = @import("tools/session/read_tool_result.zig");
    _ = @import("tools/skills/install_skill.zig");
    _ = @import("tools/skills/skill.zig");
    _ = @import("tools/skills/skill_search.zig");
    _ = @import("tools/capabilities/capability_search.zig");
    _ = @import("tools/capabilities/toolbox.zig");
    _ = @import("core/upgrade/upgrade_helpers.zig");
    _ = @import("core/upgrade/upgrade_runtime.zig");
    _ = @import("core/shared/types.zig");
    _ = @import("core/input/composer_history.zig");
    _ = @import("core/input/kill_ring.zig");
    _ = @import("core/input/horizontal_navigation.zig");
    _ = @import("core/input/edit_history.zig");
    _ = @import("core/input/vertical_navigation.zig");
    _ = @import("core/app/input_selection_runtime.zig");
    _ = @import("ui/input/native_clear_probe.zig");
    _ = @import("ui/input/terminal_action_decoder.zig");
    _ = @import("ui/input/visual_layout.zig");
    _ = @import("ui/input/runtime.zig");
    _ = @import("ui/approval_screen.zig");
    _ = @import("ui/ask_presentation.zig");
    _ = @import("ui/footer/approval_ui.zig");
    _ = @import("ui/footer/surface_invalidation.zig");
    _ = @import("ui/full_transcript_screen.zig");
    _ = @import("ui/render_engine/frame_fixed_point.zig");
    _ = @import("ui/render_engine/terminal_diff.zig");
    _ = @import("ui/transcript/runtime.zig");
    _ = @import("ui/transcript/runtime_tests.zig");
    _ = @import("ui/transcript/painter.zig");
    _ = @import("core/agent/worker_runtime.zig");
    _ = @import("gateway/client.zig");
    _ = @import("gateway/host_stream_provider.zig");
    _ = @import("core/shared/open_job.zig");
    _ = @import("gateway/vercel_failure_diagnostics.zig");
    _ = @import("gateway/host_model_catalog.zig");
    _ = @import("gateway/host_openai_codex.zig");
    _ = @import("gateway/host_xai_grok.zig");
    _ = @import("gateway/host_google_gemini.zig");
    _ = @import("gateway/host_chat_completions.zig");
}

test "a turn that checks a launch effort says Loading models while its catalog's load is due, as its wait waits for it" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.model_cache.deinit();
    const agent = &app.main_agent;
    try std.testing.expect(app.launchEffortReadsCatalog(agent));

    // No load has started yet: the launch effort's wait waits for it, while
    // a request's read would not.
    app.model_cache.state = .idle;
    try std.testing.expect(app.launchEffortWaitsForCatalog(agent));
    try std.testing.expect(!app.model_cache.fetchPending());
    app.model_cache.state = .loading;
    try std.testing.expect(app.launchEffortWaitsForCatalog(agent));
    app.model_cache.state = .ready;
    try std.testing.expect(!app.launchEffortWaitsForCatalog(agent));
    app.model_cache.state = .idle;
}

test "the busiest agent wins herdr's state: an approval over work, work over idle, and a closed first instance not at all" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const Busiest = app_agents_runtime.Busiest;
    const asking = try addTestChildAgent(&app, "asking");
    const working = try addTestChildAgent(&app, "working");
    try std.testing.expectEqual(Busiest.idle, runtime.busiest(&app));

    working.agent.worker.worker_processing = true;
    try std.testing.expectEqual(Busiest.working, runtime.busiest(&app));
    try std.testing.expect(try asking.agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    try std.testing.expectEqual(Busiest.needs_approval, runtime.busiest(&app));
    asking.agent.approval_prompt.clear(alloc);
    try std.testing.expectEqual(Busiest.working, runtime.busiest(&app));

    // A turn that ended unseen leaves its agent idle for herdr.
    working.agent.worker.worker_processing = false;
    working.agent.finished_unseen = true;
    try std.testing.expectEqual(Busiest.idle, runtime.busiest(&app));

    // Once the first instance is closed, main's agent no longer counts.
    app.main_agent.worker.worker_processing = true;
    try std.testing.expectEqual(Busiest.working, runtime.busiest(&app));
    app.instances.first_open = false;
    try std.testing.expectEqual(Busiest.idle, runtime.busiest(&app));
    app.main_agent.worker.worker_processing = false;
}

test "the screen's subagents count as working until their host is quiet" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);

    // Only the fields `quiet` reads are set: a busy child keeps the host open.
    var busy_host: subagent_tool_host.Runtime = undefined;
    busy_host.admission_mutex = .init;
    busy_host.pending = .empty;
    busy_host.busy = .empty;
    defer {
        for (busy_host.busy.items) |id| alloc.free(id);
        busy_host.busy.deinit(alloc);
    }
    try busy_host.busy.append(alloc, try alloc.dupe(u8, "reviewer"));
    app.main_agent.session_persistence.subagent_host = &busy_host;
    defer app.main_agent.session_persistence.subagent_host = null;

    try std.testing.expect(app.screenSubagentsWorking());
    alloc.free(busy_host.busy.swapRemove(0));
    try std.testing.expect(!app.screenSubagentsWorking());
}

test "a closed window closes as a hang-up for a turn on any agent, not for an ended turn the main loop has not applied" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const reviewer = try addTestChildAgent(&app, "reviewer");
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    try std.testing.expect(!runtime.anyTurnProcessing(&app));

    // Main is idle while another instance or a subagent runs a turn.
    second.agent.worker.worker_processing = true;
    try std.testing.expect(runtime.anyTurnProcessing(&app));
    second.agent.worker.worker_processing = false;
    reviewer.agent.worker.worker_processing = true;
    try std.testing.expect(runtime.anyTurnProcessing(&app));
    reviewer.agent.worker.worker_processing = false;
    app.main_agent.worker.worker_processing = true;
    try std.testing.expect(runtime.anyTurnProcessing(&app));
    app.main_agent.worker.worker_processing = false;

    // An ended turn that waits for the main loop counts for the restart, but
    // not for the hang-up: the normal shutdown commits it.
    try reviewer.agent.worker.pushTurnFinished(std.heap.c_allocator, .{ .turn_id = 1, .outcome = .completed });
    try std.testing.expect(runtime.anyTurnRunning(&app));
    try std.testing.expect(!runtime.anyTurnProcessing(&app));
    var events = reviewer.agent.worker.takeEvents();
    events.deinit(std.heap.c_allocator);
}

test "an upgrade waits for agents that need the user and stops instances and subagents between steps" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const Busiest = app_agents_runtime.Busiest;
    var buf: [32]u8 = undefined;
    const reviewer = try addTestChildAgent(&app, "reviewer");
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    try std.testing.expect(runtime.needsUserElsewhere(&app, &buf) == null);
    try std.testing.expect(!runtime.anyTurnRunning(&app));

    // A working agent does not stop the upgrade: it stops between steps.
    app.main_agent.worker.worker_processing = true;
    try std.testing.expect(runtime.needsUserElsewhere(&app, &buf) == null);
    try std.testing.expect(runtime.anyTurnRunning(&app));
    app.main_agent.worker.worker_processing = false;
    reviewer.agent.worker.worker_processing = true;
    try std.testing.expect(runtime.needsUserElsewhere(&app, &buf) == null);
    try std.testing.expect(runtime.anyTurnRunning(&app));
    reviewer.agent.worker.worker_processing = false;
    try std.testing.expect(!runtime.anyTurnRunning(&app));

    // A turn held at its step boundary for the restart counts as stopped
    // for the release, and still runs until it returns.
    app.main_agent.worker.worker_processing = true;
    second.agent.worker.worker_processing = true;
    app.main_agent.worker.yield_held = true;
    try std.testing.expect(runtime.anyTurnUnheld(&app));
    second.agent.worker.yield_held = true;
    try std.testing.expect(!runtime.anyTurnUnheld(&app));
    try std.testing.expect(runtime.anyTurnRunning(&app));
    // A subagent that runs and is not held yet keeps the release waiting.
    reviewer.agent.worker.worker_processing = true;
    try std.testing.expect(runtime.anyTurnUnheld(&app));
    reviewer.agent.worker.yield_held = true;
    try std.testing.expect(!runtime.anyTurnUnheld(&app));
    reviewer.agent.worker.yield_held = false;
    reviewer.agent.worker.worker_processing = false;
    app.main_agent.worker.yield_held = false;
    second.agent.worker.yield_held = false;
    app.main_agent.worker.worker_processing = false;
    second.agent.worker.worker_processing = false;

    // One that waits for the user does, by name.
    try std.testing.expect(try reviewer.agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    const waiting = runtime.needsUserElsewhere(&app, &buf).?;
    try std.testing.expectEqualStrings("reviewer", waiting.name);
    try std.testing.expectEqual(Busiest.needs_approval, waiting.doing);
    // On its own screen, the upgrade's own checks cover it.
    app.agent_on_screen = reviewer;
    try std.testing.expect(runtime.needsUserElsewhere(&app, &buf) == null);
    app.agent_on_screen = null;
    reviewer.agent.approval_prompt.clear(alloc);

    // On an instance's screen, main waiting for the user counts, by name.
    // With several instances open, main's name is "fx 1".
    app.agent_on_screen = second;
    try std.testing.expect(try app.main_agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" }));
    const main_waiting = runtime.needsUserElsewhere(&app, &buf).?;
    try std.testing.expectEqualStrings("fx 1", main_waiting.name);
    try std.testing.expectEqual(Busiest.needs_approval, main_waiting.doing);
    app.main_agent.approval_prompt.clear(alloc);
    app.agent_on_screen = null;

    // A yield reaches main, the other instances, and subagents.
    runtime.shareRestartPhase(&app, &app.main_agent);
    runtime.requestYields(&app);
    try std.testing.expect(app.main_agent.worker.stopsForRestart());
    try std.testing.expect(second.agent.worker.stopsForRestart());
    try std.testing.expect(reviewer.agent.worker.stopsForRestart());
    runtime.cancelYields(&app);
    try std.testing.expect(!app.main_agent.worker.stopsForRestart());
    try std.testing.expect(!second.agent.worker.stopsForRestart());
    try std.testing.expect(!reviewer.agent.worker.stopsForRestart());
}

/// Main's message that starts or joins a subagent's work, as the subagent's
/// worker gets it, in the C allocator as the worker's queue holds it.
fn testParentMessage(text: []const u8) !worker_runtime.QueuedPrompt {
    const alloc = std.heap.c_allocator;
    return .{
        .author = .parent,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .ask,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
        .work_id = try alloc.dupe(u8, "fxop:main-work"),
    };
}

test "a subagent the app lists after Ctrl+G asked refuses its parent's message, as every agent does while the restart waits" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer app.child_handoffs.posts.clearAndFree(std.heap.c_allocator);

    // Ctrl+G asks the turns to stop while the work main started for a new
    // subagent has not reached the main loop yet.
    App.AgentsAppRuntime.requestYields(&app);
    var turn: subagent_execution.TurnContext = undefined;
    turn.child_id = "fresh";
    turn.live_authority = null;
    var bind: app_agents_runtime.Post = .{ .turn = &turn };
    try app.child_handoffs.posts.append(std.heap.c_allocator, &bind);
    App.AgentsAppRuntime.takePosts(&app);
    try std.testing.expectEqual(app_agents_runtime.Post.State.taken, bind.state.load(.acquire));
    defer turn.hosted_release.?.release();

    // The agent the app made for it reads the ask, so its parent's message
    // never starts a turn that the restart did not ask to stop.
    const worker = turn.hosted_worker.?;
    try std.testing.expect(worker.stopsForRestart());
    const work = try testParentMessage("main's task");
    worker.admitInteractivePrompt(std.heap.c_allocator, work) catch |err| {
        worker_runtime.freeQueuedPrompt(std.heap.c_allocator, work);
        try std.testing.expectEqual(error.ReceiverRestarting, err);
        return;
    };
    return error.TestExpectedError;
}

test "an instance launched while the restart waits refuses another agent's message" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);

    App.AgentsAppRuntime.requestYields(&app);
    const instance = try App.AgentsAppRuntime.addInstance(&app);
    try std.testing.expect(instance.agent.worker.stopsForRestart());
    var message = try testParentMessage("a subagent's message");
    message.author = .child;
    message.mail = .message;
    instance.agent.worker.postMail(std.heap.c_allocator, message) catch |err| {
        worker_runtime.freeQueuedPrompt(std.heap.c_allocator, message);
        try std.testing.expectEqual(error.ReceiverRestarting, err);
        return;
    };
    return error.TestExpectedError;
}

test "a run whose start the restart refuses tells its slot why, not that it failed" {
    const start = try takeTestRunStart(std.testing.allocator, .restart_asked);
    // The worker refused main's message for the restart. The post says so,
    // so the slot's run ends with that cause, which its parent's report
    // names (`subagent_tool_host.startCauseText`). Its turn never began, so
    // its start stays in flight until the slot saves that end.
    try std.testing.expectEqual(app_agents_runtime.Post.State.restarting, start.state);
    try std.testing.expect(!start.taken);
    try std.testing.expect(!start.fetch_started);
}

test "a run whose message reaches its child's worker tells its slot that the turn began" {
    const start = try takeTestRunStart(std.testing.allocator, .no_restart);
    try std.testing.expectEqual(app_agents_runtime.Post.State.taken, start.state);
    try std.testing.expect(start.taken);
    // The slot learns the turn of the prompt the child's worker was given,
    // so a stop of the work stops that turn and no other (R2.4).
    try std.testing.expect(start.named_turn != null);
    try std.testing.expectEqual(start.queued_turn, start.named_turn);
    try std.testing.expect(!start.fetch_started);
}

/// Hands main's message for a listed subagent to the main loop, as its slot
/// thread does, and lets the loop start it. Returns how the post settled,
/// whether the loop told the slot that the child's worker took the turn
/// (`TurnContext.hostedTurnTaken`), and whether the message started a model
/// catalog fetch.
fn takeTestRunStart(alloc: Allocator, restart: enum { restart_asked, no_restart }) !struct {
    state: app_agents_runtime.Post.State,
    taken: bool,
    /// The prompt turn the loop named to the slot.
    named_turn: ?u64,
    /// The turn of the prompt the child's worker holds.
    queued_turn: ?u64,
    fetch_started: bool,
} {
    const Slot = struct {
        taken: bool = false,
        named_turn: ?u64 = null,

        fn begin(_: *anyopaque) bool {
            return true;
        }

        fn name(raw: *anyopaque, prompt_turn_id: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // Named before the worker took it.
            if (!self.taken) self.named_turn = prompt_turn_id;
        }

        fn take(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.taken = true;
        }
    };
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.model_cache.deinit();
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer app.child_handoffs.posts.clearAndFree(std.heap.c_allocator);
    // A catalog fetched just now for this access, so the parent's message
    // starts no fetch: a unit test has no network.
    app.model_cache.state = .ready;
    app.model_cache.requested_access = model_catalog.AccessMetadata.init(app.auth.modelCatalogAccess());
    app.model_cache.last_attempt_ms = model_catalog.clockMs();
    const child = try addTestChildAgent(&app, "child-1");
    child.session_attached = true;
    child.view_built = true;
    if (restart == .restart_asked) App.AgentsAppRuntime.requestYields(&app);

    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var slot: Slot = .{};
    var turn: subagent_execution.TurnContext = undefined;
    turn.child_id = child.id;
    turn.child_name = "reviewer";
    turn.child_purpose = null;
    turn.begin_context = &slot;
    turn.begin_fn = Slot.begin;
    turn.named_fn = Slot.name;
    turn.taken_fn = Slot.take;
    var run = try testChildRun(alloc, &resolver, false, null);
    run.credential = .{ .token = try alloc.dupe(u8, "test-token"), .source = .ai_gateway_api_key };
    var completion: agents.ChildRunCompletion = .{};
    run.completion = &completion;
    var post: app_agents_runtime.Post = .{ .turn = &turn, .run = run, .message = "work from main" };
    defer if (post.run) |*unsent| unsent.deinit(alloc);
    try app.child_handoffs.posts.append(std.heap.c_allocator, &post);
    App.AgentsAppRuntime.takePosts(&app);
    const queued = child.agent.worker.queued_prompts.items;
    return .{
        .state = post.state.load(.acquire),
        .taken = slot.taken,
        .named_turn = slot.named_turn,
        .queued_turn = if (queued.len > 0) queued[0].turn_id else null,
        .fetch_started = app.model_cache.fetch_in_flight,
    };
}

test "an upgrade refuses for queued work of main, another instance, or a subagent" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    var buf: [32]u8 = undefined;
    const reviewer = try addTestChildAgent(&app, "reviewer");
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    try std.testing.expect(runtime.queuedWorkElsewhere(&app, &buf) == null);

    // A subagent holds its queue while it yields too, so it is named.
    try queueTestPrompt(&reviewer.agent, "subagent work");
    try std.testing.expectEqualStrings("reviewer", runtime.queuedWorkElsewhere(&app, &buf).?);
    reviewer.agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});

    // Another instance holds its queue while it yields, so it is named.
    // With several instances open, it is "fx 2".
    try queueTestPrompt(&second.agent, "second prompt");
    try std.testing.expectEqualStrings("fx 2", runtime.queuedWorkElsewhere(&app, &buf).?);
    // On its own screen, the upgrade's own check covers its queue.
    app.agent_on_screen = second;
    defer app.agent_on_screen = null;
    try std.testing.expect(runtime.queuedWorkElsewhere(&app, &buf) == null);
    second.agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});

    // There, main's queue counts, by name: "fx 1" while several instances are open.
    try queueTestPrompt(&app.main_agent, "main prompt");
    try std.testing.expectEqualStrings("fx 1", runtime.queuedWorkElsewhere(&app, &buf).?);
    app.main_agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
}

test "a held subagent's queued report does not keep the restart from exiting" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const reviewer = try addTestChildAgent(&app, "reviewer");
    try queueTestPrompt(&reviewer.agent, "report");
    try std.testing.expect(!runtime.anyTurnRunning(&app));
    reviewer.agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
}

/// How many session approvals `agent` has, read as a thread other than the
/// resolver reads them: a copy taken under the authority lock.
fn grantCount(app: *App, agent: *agents.Agent) usize {
    const copy = app_permission_runtime.Runtime(App).copyGrants(app, agent, std.testing.allocator) catch return 0;
    defer types.freePermissionGrantSlice(std.testing.allocator, copy);
    return copy.len;
}

/// Whether a session approval of `agent` allows `tool_name` on `target_path`,
/// read from a copy.
fn grantAllowed(app: *App, agent: *agents.Agent, tool_name: []const u8, target_path: []const u8) bool {
    const copy = app_permission_runtime.Runtime(App).copyGrants(app, agent, std.testing.allocator) catch return false;
    defer types.freePermissionGrantSlice(std.testing.allocator, copy);
    return permissions.sessionGrantAllowed(copy, tool_name, target_path);
}

/// The same child, as an instance: a view of its own with its own tree.
fn addTestInstanceAgent(app: *App, id: []const u8) !*app_agents_runtime.ChildAgent {
    const child = try addTestChildAgent(app, id);
    child.agent.role = .instance;
    return child;
}

fn testWaitStatus(need: @FieldType(types.RouteRecoveryStatus, "need"), comptime text: []const u8) types.RouteRecoveryStatus {
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = need };
    @memcpy(status.text.bytes[0..text.len], text);
    status.text.len = text.len;
    return status;
}

/// Records `status` as `child`'s live wait: the row the card reads, the turn
/// the wait belongs to, and the stamp that orders it.
fn testLiveWait(app: *App, child: *app_agents_runtime.ChildAgent, status: types.RouteRecoveryStatus) void {
    child.screen.transcript.notebook.worker_status.set_route_recovery(status);
    child.agent.worker.worker_processing = true;
    // A running turn has an id, which a cancel of it names.
    if (child.agent.worker.active_turn_id == 0) child.agent.worker.active_turn_id = 7;
    App.AgentsAppRuntime.noteChildWaiting(app, &child.agent, status);
}

fn addTestChildAgent(app: *App, id: []const u8) !*app_agents_runtime.ChildAgent {
    const child = try app.alloc.create(app_agents_runtime.ChildAgent);
    errdefer app.alloc.destroy(child);
    child.* = .{ .id = try app.alloc.dupe(u8, id), .agent = .{ .app = @ptrCast(app), .role = .subagent } };
    errdefer app.alloc.free(child.id);
    App.AgentsAppRuntime.shareRestartPhase(app, &child.agent);
    try app.child_agents.append(app.alloc, child);
    return child;
}

/// Puts a prompt in `agent`'s queue as a submit does, for tests. The queue
/// owns it, and `clearQueuedPrompts` with the C allocator frees it.
fn queueTestPrompt(agent: *agents.Agent, text: []const u8) !void {
    const alloc = std.heap.c_allocator;
    const prompt: worker_runtime.QueuedPrompt = .{
        .author = .user,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "test-model"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .permission_mode = .ask,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
    errdefer worker_runtime.freeQueuedPrompt(alloc, prompt);
    try agent.worker.enqueuePrompt(alloc, prompt);
}

test "a clipboard read finds the agent that asked: on screen, hidden with its own draft and transcript, or gone" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    try app.shell.notebook.transcript.appendSlice(alloc, "main text\n");

    const Draft = @import("core/input/composer_stash.zig").State;
    const Seen = struct {
        runs: usize = 0,
        draft: ?*Draft = null,
        agent: ?*agents.Agent = null,
        transcript_empty: bool = false,

        fn run(seen: *@This(), a: *App, draft: ?*Draft) anyerror!void {
            seen.runs += 1;
            seen.draft = draft;
            seen.agent = a.screenAgent();
            seen.transcript_empty = a.shell.notebook.transcript.items.len == 0;
        }
    };

    var on_screen: Seen = .{};
    try std.testing.expect(try App.AgentsAppRuntime.withAgentDraft(&app, &app.main_agent, &on_screen, Seen.run));
    try std.testing.expect(on_screen.draft == null);
    try std.testing.expect(on_screen.agent == &app.main_agent);

    var hidden: Seen = .{};
    try std.testing.expect(try App.AgentsAppRuntime.withAgentDraft(&app, &child.agent, &hidden, Seen.run));
    try std.testing.expect(hidden.draft == &child.screen.draft);
    try std.testing.expect(hidden.agent == &child.agent);
    try std.testing.expect(hidden.transcript_empty);
    try std.testing.expect(app.screenAgent() == &app.main_agent);
    try std.testing.expectEqualStrings("main text\n", app.shell.notebook.transcript.items);

    const stranger: u8 = 0;
    var gone: Seen = .{};
    try std.testing.expect(!try App.AgentsAppRuntime.withAgentDraft(&app, &stranger, &gone, Seen.run));
    try std.testing.expectEqual(@as(usize, 0), gone.runs);
}

fn noClipboardImageForTest(_: ?*anyopaque, _: Allocator, _: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
    return error.NoClipboardImage;
}

test "closing the agent that asked makes its clipboard read finish without it" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.clipboard_read.loader = .{ .load = noClipboardImageForTest };
    defer app.clipboard_read.deinit(alloc);
    const child = try addTestChildAgent(&app, "child-1");

    try std.testing.expectEqual(clipboard_read_mod.Start.started, try app.clipboard_read.start(alloc, &child.agent, .notice));
    _ = App.AgentsAppRuntime.dropHosted(&app, child);

    app.clipboard_read.waitFinished(subagent_tool_host.test_wait_limit) catch return error.ReadNeverFinished;
    var owned = app.clipboard_read.take() orelse return error.ReadNeverStarted;
    defer owned.outcome.deinit(alloc);
    try std.testing.expect(owned.requester == null);
}

/// Gives `agent` a prompt that passed its credential check and waits, as one waiting for its skill refresh does.
fn giveTestAdmittedPrompt(alloc: Allocator, agent: *agents.Agent, turn_id: u64) !void {
    agent.submission.pending = .{
        .draft = .{ .turn_id = turn_id, .prompt = try alloc.dupe(u8, "the waiting prompt"), .images = &.{}, .skill_display_spans = &.{} },
        .phase = .adopted,
        .credential_admitted = true,
    };
}

test "the hidden pass visits each hidden agent's waiting prompt and leaves the one on screen to its own step" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer App.InputSubmitRuntime.clearPendingSubmission(&app, &app.main_agent, "test_cleanup");
    const second = try addTestInstanceAgent(&app, "second");
    defer App.InputSubmitRuntime.clearPendingSubmission(&app, &second.agent, "test_cleanup");
    try giveTestAdmittedPrompt(alloc, &app.main_agent, 1);
    try giveTestAdmittedPrompt(alloc, &second.agent, 2);

    // The app holds no credential, so the hidden prompt's check no longer holds: the pass clears it, and the
    // prompt waits for its screen (R4.8).
    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);

    try std.testing.expect(!second.agent.submission.pending.?.credential_admitted);
    try std.testing.expectEqual(input_submit_runtime.PendingPhase.adopted, second.agent.submission.pending.?.phase);
    try std.testing.expect(app.main_agent.submission.pending.?.credential_admitted);
}

test "the row on screen never shows a hidden agent's wait, and shows it at once when that agent shows" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestInstanceAgent(&app, "second");
    defer App.InputSubmitRuntime.clearPendingSubmission(&app, &second.agent, "test_cleanup");
    try giveTestAdmittedPrompt(alloc, &second.agent, 1);
    const now_ms = io_mod.milliTimestamp();
    const loading: wait.Wait = .{ .name = .loading_skills, .started_ms = now_ms - 5_000 };
    second.agent.submission.pending.?.wait = loading;

    try std.testing.expect(app.screenAgent() == &app.main_agent);
    try std.testing.expectEqual(agents.Waits{ null, null }, agents.waitsOf(app.screenAgent()));

    try App.AgentsAppRuntime.show(&app, second);
    const shown = agents.waitsOf(app.screenAgent());
    try std.testing.expectEqual(agents.Waits{ loading, null }, shown);
    try std.testing.expectEqual(@as(?wait.Wait, loading), wait.shown(&shown, now_ms));
}

test "a switch away and back with no hidden tick between clears a waiting prompt's check that no longer holds" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer App.InputSubmitRuntime.clearPendingSubmission(&app, &app.main_agent, "test_cleanup");
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestAdmittedPrompt(alloc, &app.main_agent, 1);

    // The app holds no credential, so the check holds off screen for no provider; the switch clears it at once,
    // and the prompt checks its credential again on screen (R4.8).
    try App.AgentsAppRuntime.show(&app, second);
    try App.AgentsAppRuntime.show(&app, null);

    try std.testing.expect(app.screenAgent() == &app.main_agent);
    try std.testing.expect(!app.main_agent.submission.pending.?.credential_admitted);
}

test "a screen switch and a subagent's own provider change advance the provider choice generation" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestPreferences(alloc, second, "openai/gpt-5");
    defer if (second.agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);

    // A key save started on the agent that leaves only stores its key, so it
    // never switches the provider of the agent that comes
    // (`auth_runtime.Runtime.takeApiKeySaveResult`).
    var before = app.provider_selection.choice_generation;
    try App.AgentsAppRuntime.show(&app, second);
    try std.testing.expect(app.provider_selection.choice_generation != before);

    before = app.provider_selection.choice_generation;
    try provider_runtime.replaceSelectionFor(&app, &second.agent, .grok, "grok-4.7");
    try std.testing.expect(second.agent.session_persistence.session_preferences.?.provider.eql(.grok));
    try std.testing.expect(app.provider_selection.choice_generation != before);

    try App.AgentsAppRuntime.show(&app, null);
}

test "closing a subagent frees its waiting prompt and the prompts held behind it, and drops their image snapshots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "held-snapshot.bin", .data = "snapshot" });
    const snapshot_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "held-snapshot.bin");
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");

    child.agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = try alloc.dupe(u8, "the waiting prompt"), .images = &.{}, .skill_display_spans = &.{} } };
    const images = try alloc.alloc(types.ImageAttachment, 1);
    images[0] = .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/held.png"), .media_type = try alloc.dupe(u8, "image/png"), .snapshot_path = snapshot_path };
    try child.agent.submission.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "[Image #1] held"), .images = images, .skill_display_spans = &.{} });
    try child.agent.submission.held.append(alloc, .{ .turn_id = 3, .prompt = try alloc.dupe(u8, "held plain"), .images = &.{}, .skill_display_spans = &.{} });

    _ = App.AgentsAppRuntime.dropHosted(&app, child);

    // The testing allocator fails the test on any prompt left unfreed.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "held-snapshot.bin", .{}));
}

/// An app whose shell has a width, so a notice it writes wraps as on a terminal. Free it with `deinitClosingApp`.
fn closingAppForTest(alloc: Allocator, sink: std.Io.File) App {
    return .{ .alloc = alloc, .shell = .{ .stdout_file = sink, .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } } };
}

fn deinitClosingApp(app: *App) void {
    App.AgentsAppRuntime.deinitChildren(app);
    app.input_runtime.deinit(app.alloc);
    app.pacer.deinit(app.alloc);
    app.shell.deinit(app.alloc);
}

/// Gives `agent` a prompt waiting for its frame, with `held` prompts held behind it.
fn giveTestUnsentPrompts(alloc: Allocator, agent: *agents.Agent, held: usize) !void {
    agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = try alloc.dupe(u8, "the waiting prompt"), .images = &.{}, .skill_display_spans = &.{} } };
    for (0..held) |index| {
        try agent.submission.held.append(alloc, .{ .turn_id = 2 + index, .prompt = try alloc.dupe(u8, "held"), .images = &.{}, .skill_display_spans = &.{} });
    }
}

test "closing an instance says on the agent left on screen how many of its prompts were not sent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestUnsentPrompts(alloc, &second.agent, 2);

    try App.AgentsAppRuntime.closeInstance(&app, second);

    try std.testing.expect(app.screenAgent() == &app.main_agent);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last 3 prompts had not started, so they were not sent.") != null);
}

test "closing the first instance says on the instance that takes over that its prompt was not sent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestUnsentPrompts(alloc, &app.main_agent, 0);

    try App.AgentsAppRuntime.closeFirstInstance(&app);

    try std.testing.expect(app.screenAgent() == &second.agent);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last prompt had not started, so it was not sent.") != null);
}

test "closing the first instance frees the launch prompt it held, and says on the instance that takes over that it was not sent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    // A menu held the composer, or another instance was shown, so the launch prompt still waits.
    app.main_agent.submission.launch_prompt = try alloc.dupe(u8, "HELD_LAUNCH_PROMPT");

    try App.AgentsAppRuntime.closeFirstInstance(&app);

    try std.testing.expect(app.screenAgent() == &second.agent);
    try std.testing.expect(app.main_agent.submission.launch_prompt == null);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "the first prompt of the launch was not sent: its instance was closed") != null);
}

test "closing an instance whose prompt the worker already has says nothing was dropped" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestUnsentPrompts(alloc, &second.agent, 0);
    second.agent.submission.pending.?.phase = .queued;

    try App.AgentsAppRuntime.closeInstance(&app, second);

    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "had not started") == null);
}

test "shutdown writes no dropped prompt notice into a transcript for a child's prompts" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestUnsentPrompts(alloc, &second.agent, 1);

    App.AgentsAppRuntime.shutdownChildren(&app);

    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "had not started") == null);
}

test "a hidden instance's prompt that the off-screen pass moved on is counted once by a close and never sent after it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestAdmittedPrompt(alloc, &second.agent, 1);
    try second.agent.submission.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "held"), .images = &.{}, .skill_display_spans = &.{} });

    // Main is on screen; the hidden instance's prompt goes on as far as it can without its screen.
    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);
    try std.testing.expect(second.agent.submission.pending != null);

    try App.AgentsAppRuntime.closeInstance(&app, second);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.notebook.transcript.items, "had not started"));
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last 2 prompts had not started, so they were not sent.") != null);
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
    // No agent is left whose prompt a later pass could send.
    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.notebook.transcript.items, "had not started"));
}

/// Accepted-input hooks for a test worker: each prompt the worker takes is kept in the session log, as a real
/// session's hooks do, so it counts as a queued prompt the person sent. With `fails`, each write fails, as a full
/// disk does, so the worker queues the prompt with no record.
const TestAcceptedInput = struct {
    next_id: u64 = 100,
    fails: bool = false,

    fn hooks(self: *TestAcceptedInput) worker_runtime.AcceptedInputHooks {
        return .{ .ctx = self, .record_accepted = recordAccepted, .record_withdrawn = recordWithdrawn };
    }

    fn recordAccepted(ctx: *anyopaque, _: []const u8, _: []const types.ImageAttachment) ?u64 {
        const self: *TestAcceptedInput = @ptrCast(@alignCast(ctx));
        if (self.fails) return null;
        self.next_id += 1;
        return self.next_id;
    }

    fn recordWithdrawn(_: *anyopaque, _: u64) void {}
};

test "a close does not count the prompts the off-screen pass already queued as not started" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    defer app.model_cache.deinit();
    // A credential that serves every provider, so the hidden instance's passed check holds off screen.
    app.auth.auth_mode = .host_managed;
    // A catalog fetched just now for this access, so queuing the prompt starts no fetch: a unit test has no network.
    app.model_cache.state = .ready;
    app.model_cache.requested_access = model_catalog.AccessMetadata.init(app.auth.modelCatalogAccess());
    app.model_cache.last_attempt_ms = model_catalog.clockMs();
    const second = try addTestInstanceAgent(&app, "second");
    var accepted: TestAcceptedInput = .{};
    second.agent.worker.setAcceptedInputHooks(accepted.hooks());
    try giveTestAdmittedPrompt(alloc, &second.agent, 1);
    try second.agent.submission.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "held"), .images = &.{}, .skill_display_spans = &.{} });

    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);
    try std.testing.expectEqual(input_submit_runtime.PendingPhase.queued, second.agent.submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), second.agent.submission.held.items.len);
    try std.testing.expectEqual(@as(usize, 2), second.agent.worker.queued_prompts.items.len);

    try App.AgentsAppRuntime.closeInstance(&app, second);

    // The worker had both prompts, so neither is one that had not started, and the close says it had them queued.
    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, transcript, "had not started"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: 2 queued prompts were not sent.") != null);
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
}

test "/new does not count the prompts the off-screen pass already queued for a subagent as not started" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    defer app.model_cache.deinit();
    try app.shell.enableShadowVt(alloc);
    // A credential that serves every provider, so the hidden subagent's passed check holds off screen.
    app.auth.auth_mode = .host_managed;
    // A catalog fetched just now for this access, so queuing the prompt starts no fetch: a unit test has no network.
    app.model_cache.state = .ready;
    app.model_cache.requested_access = model_catalog.AccessMetadata.init(app.auth.modelCatalogAccess());
    app.model_cache.last_attempt_ms = model_catalog.clockMs();
    const subagent = try addTestChildAgent(&app, "alpha");
    var accepted: TestAcceptedInput = .{};
    subagent.agent.worker.setAcceptedInputHooks(accepted.hooks());
    try giveTestAdmittedPrompt(alloc, &subagent.agent, 1);
    try subagent.agent.submission.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "held"), .images = &.{}, .skill_display_spans = &.{} });

    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);
    try std.testing.expectEqual(input_submit_runtime.PendingPhase.queued, subagent.agent.submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 2), subagent.agent.worker.queued_prompts.items.len);

    try app.newSession(app.screenAgent());

    // The subagent's worker had both prompts, so neither is one that had not started, and the new session says
    // they were queued, as the subagent's.
    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, transcript, "had not started"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: 2 queued subagent prompts were not sent.") != null);
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
}

test "a hidden subagent's prompt that the off-screen pass moved on is counted once by /new" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    const subagent = try addTestChildAgent(&app, "alpha");
    try giveTestAdmittedPrompt(alloc, &subagent.agent, 1);
    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);

    try app.newSession(app.screenAgent());

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.notebook.transcript.items, "had not started"));
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last prompt had not started, so it was not sent.") != null);
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
}

test "/new says in the new session how many of its subagents' prompts had not started" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    const subagent = try addTestChildAgent(&app, "alpha");
    try giveTestUnsentPrompts(alloc, &subagent.agent, 1);

    try app.newSession(app.screenAgent());

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.notebook.transcript.items, "had not started"));
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last 2 prompts had not started, so they were not sent.") != null);
}

test "/new counts a subagent's unsent prompts with the agent's own in one notice" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    const subagent = try addTestChildAgent(&app, "alpha");
    try giveTestUnsentPrompts(alloc, &subagent.agent, 0);
    try giveTestUnsentPrompts(alloc, &app.main_agent, 1);

    try app.newSession(app.screenAgent());

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.notebook.transcript.items, "had not started"));
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last 3 prompts had not started, so they were not sent.") != null);
}

/// `text` with each run of spaces and line breaks made one space, so a notice the transcript wrapped reads as one
/// line. The caller owns the result.
fn joinedLines(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var in_space = false;
    for (text) |byte| {
        const space = byte == ' ' or byte == '\n';
        if (space and in_space) continue;
        try out.append(alloc, if (space) ' ' else byte);
        in_space = space;
    }
    return out.toOwnedSlice(alloc);
}

/// Gives `agent`'s worker `count` prompts the person sent that wait behind its turn, each kept in the session log
/// when `recorded`. An unsaved session, or a failed write of the accepted input, queues them with no record.
fn giveTestQueuedPrompts(agent: *agents.Agent, count: usize, recorded: bool) !void {
    const alloc = std.heap.c_allocator;
    for (0..count) |index| {
        try agent.worker.admitInteractivePrompt(alloc, .{
            .turn_id = 10 + index,
            .input_id = if (recorded) 10 + index else null,
            .author = .user,
            .prompt = try alloc.dupe(u8, "queued"),
            .images = &.{},
            .model = try alloc.dupe(u8, "test-model"),
            .api_key = try alloc.dupe(u8, "test-key"),
            .permission_mode = .auto,
            .history = try alloc.alloc(types.HistoryTurn, 0),
            .grants = try alloc.alloc(types.PermissionGrant, 0),
        });
    }
}

test "closing an instance counts the queued prompts its session could not save" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    // An unsaved session queues the person's prompts with no record.
    try giveTestQueuedPrompts(&second.agent, 2, false);

    try App.AgentsAppRuntime.closeInstance(&app, second);

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: 2 queued prompts were not sent.") != null);
}

test "closing an instance counts the queued prompts whose accepted-input write failed" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    defer app.model_cache.deinit();
    // A credential that serves every provider, so the hidden instance's passed check holds off screen.
    app.auth.auth_mode = .host_managed;
    // A catalog fetched just now for this access, so queuing the prompt starts no fetch: a unit test has no network.
    app.model_cache.state = .ready;
    app.model_cache.requested_access = model_catalog.AccessMetadata.init(app.auth.modelCatalogAccess());
    app.model_cache.last_attempt_ms = model_catalog.clockMs();
    const second = try addTestInstanceAgent(&app, "second");
    var accepted: TestAcceptedInput = .{ .fails = true };
    second.agent.worker.setAcceptedInputHooks(accepted.hooks());
    try giveTestAdmittedPrompt(alloc, &second.agent, 1);
    try second.agent.submission.held.append(alloc, .{ .turn_id = 2, .prompt = try alloc.dupe(u8, "held"), .images = &.{}, .skill_display_spans = &.{} });

    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, {}, App.collectHiddenPendingSubmissionInContext);
    try std.testing.expectEqual(@as(usize, 2), second.agent.worker.queued_prompts.items.len);
    for (second.agent.worker.queued_prompts.items) |queued| try std.testing.expectEqual(@as(?u64, null), queued.input_id);

    try App.AgentsAppRuntime.closeInstance(&app, second);

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: 2 queued prompts were not sent.") != null);
}

test "/new says which of the main agent's queued prompts come back and which were not saved, in one notice" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    const subagent = try addTestChildAgent(&app, "alpha");
    try giveTestQueuedPrompts(&subagent.agent, 1, true);
    try giveTestUnsentPrompts(alloc, &app.main_agent, 0);
    try giveTestQueuedPrompts(&app.main_agent, 1, true);
    try giveTestQueuedPrompts(&app.main_agent, 2, false);

    try app.newSession(app.screenAgent());

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: Your last prompt had not started, so it was not sent. " ++
        "1 queued prompt was not sent. It comes back when you reopen the session you left. " ++
        "2 more queued prompts were not sent. They were not saved, so they cannot come back. " ++
        "1 queued subagent prompt was not sent.") != null);
}

test "closing an instance says in one notice how many of its prompts had not started and how many its worker had queued" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestUnsentPrompts(alloc, &second.agent, 0);
    try giveTestQueuedPrompts(&second.agent, 2, true);

    try App.AgentsAppRuntime.closeInstance(&app, second);

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "Your last prompt had not started, so it was not sent. 2 queued prompts were not sent.") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "queued prompt"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "had not started"));
    // A closed instance's session does not promise them back.
    try std.testing.expect(std.mem.find(u8, transcript, "comes back") == null and std.mem.find(u8, transcript, "come back") == null);
}

test "closing the first instance says how many prompts its worker had queued" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    _ = try addTestInstanceAgent(&app, "second");
    try giveTestQueuedPrompts(&app.main_agent, 1, true);

    try App.AgentsAppRuntime.closeFirstInstance(&app);

    const transcript = app.shell.notebook.transcript.items;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "1 queued prompt was not sent."));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, transcript, "had not started"));
}

test "a batch close of subagents says once how many prompts the whole batch dropped" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const alpha = try addTestChildAgent(&app, "alpha");
    const beta = try addTestChildAgent(&app, "beta");
    try giveTestUnsentPrompts(alloc, &alpha.agent, 0);
    try giveTestUnsentPrompts(alloc, &beta.agent, 1);
    try giveTestQueuedPrompts(&alpha.agent, 1, true);

    // The parent's `close` of both, in one call, leaves both ids with its host. Only the fields that path reads
    // are set.
    var parent_host: subagent_tool_host.Runtime = undefined;
    parent_host.alloc = alloc;
    parent_host.admission_mutex = .init;
    parent_host.closed_unseen = .empty;
    parent_host.closed_waiting = .init(false);
    defer {
        for (parent_host.closed_unseen.items) |id| alloc.free(id);
        parent_host.closed_unseen.deinit(alloc);
    }
    try parent_host.closed_unseen.append(alloc, try alloc.dupe(u8, alpha.id));
    try parent_host.closed_unseen.append(alloc, try alloc.dupe(u8, beta.id));
    parent_host.closed_waiting.store(true, .release);
    app.main_agent.session_persistence.subagent_host = &parent_host;
    defer app.main_agent.session_persistence.subagent_host = null;

    try std.testing.expect(try App.AgentsAppRuntime.dropClosedSubagents(&app));

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "had not started"));
    try std.testing.expect(std.mem.find(u8, transcript, "Your last 3 prompts had not started, so they were not sent. 1 queued prompt was not sent.") != null);
}

test "/new says in the new session how many prompts its subagents' workers had queued" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    const subagent = try addTestChildAgent(&app, "alpha");
    try giveTestQueuedPrompts(&subagent.agent, 2, true);

    try app.newSession(app.screenAgent());

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    // A subagent's session does not come back, and its prompts are named as its own.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: 2 queued subagent prompts were not sent.") != null);
    try std.testing.expect(std.mem.find(u8, transcript, "come back") == null);
}

test "/new says in one notice the prompts that had not started, the root's queued ones, then its subagents' queued ones" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    try giveTestQueuedPrompts(&app.main_agent, 2, true);
    const subagent = try addTestChildAgent(&app, "alpha");
    try giveTestUnsentPrompts(alloc, &subagent.agent, 0);
    try giveTestQueuedPrompts(&subagent.agent, 1, true);

    try app.newSession(app.screenAgent());

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: Your last prompt had not started, so it was not sent. 2 queued prompts were not sent. They come back when you reopen the session you left. 1 queued subagent prompt was not sent.") != null);
}

test "/new with only the root's queued prompts says they come back" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    try app.shell.enableShadowVt(alloc);
    try giveTestQueuedPrompts(&app.main_agent, 1, true);

    try app.newSession(app.screenAgent());

    const transcript = try joinedLines(alloc, app.shell.notebook.transcript.items);
    defer alloc.free(transcript);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, transcript, "* session:"));
    try std.testing.expect(std.mem.find(u8, transcript, "* session: 1 queued prompt was not sent. It comes back when you reopen the session you left.") != null);
    try std.testing.expect(std.mem.find(u8, transcript, "subagent") == null);
}

/// The notice a batch close of `alpha` (1 prompt not started, 1 queued) and `beta` (2 not started) writes for the
/// agents that `gone` names.
fn batchCloseNotice(alpha_gone: bool, beta_gone: bool) ?[]const u8 {
    if (alpha_gone and beta_gone) return "Your last 3 prompts had not started, so they were not sent. 1 queued prompt was not sent.";
    if (alpha_gone) return "Your last prompt had not started, so it was not sent. 1 queued prompt was not sent.";
    if (beta_gone) return "Your last 2 prompts had not started, so they were not sent.";
    return null;
}

test "a batch close says the exact total of the prompts it dropped when an allocation fails with the agent list open" {
    const testing_allocator = @import("core/shared/testing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const trace_path = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "session.log" });
    defer std.testing.allocator.free(trace_path);
    var fail_at: usize = 0;
    var induced_failures: usize = 0;
    while (fail_at < 400) : (fail_at += 1) {
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_path, "session");
        var one: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
        const alloc = one.allocator();
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = closingAppForTest(alloc, sink);
        defer deinitClosingApp(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const alpha = try addTestChildAgent(&app, "alpha");
        const beta = try addTestChildAgent(&app, "beta");
        const alpha_id = try std.testing.allocator.dupe(u8, alpha.id);
        defer std.testing.allocator.free(alpha_id);
        const beta_id = try std.testing.allocator.dupe(u8, beta.id);
        defer std.testing.allocator.free(beta_id);
        try giveTestUnsentPrompts(alloc, &alpha.agent, 0);
        try giveTestQueuedPrompts(&alpha.agent, 1, true);
        try giveTestUnsentPrompts(alloc, &beta.agent, 1);
        // An agent that a failure left open keeps its prompts, which the app's teardown frees as here.
        defer _ = App.AgentsAppRuntime.discardChildSubmissions(&app);
        var parent_host: subagent_tool_host.Runtime = undefined;
        parent_host.alloc = std.testing.allocator;
        parent_host.admission_mutex = .init;
        parent_host.closed_unseen = .empty;
        parent_host.closed_waiting = .init(false);
        defer {
            for (parent_host.closed_unseen.items) |id| std.testing.allocator.free(id);
            parent_host.closed_unseen.deinit(std.testing.allocator);
        }
        try parent_host.closed_unseen.append(std.testing.allocator, try std.testing.allocator.dupe(u8, alpha.id));
        try parent_host.closed_unseen.append(std.testing.allocator, try std.testing.allocator.dupe(u8, beta.id));
        parent_host.closed_waiting.store(true, .release);
        // The list opens before the host is set: the test host has only the fields a close reads.
        try App.AgentsAppRuntime.openMenu(&app);
        app.main_agent.session_persistence.subagent_host = &parent_host;
        defer app.main_agent.session_persistence.subagent_host = null;

        one.fail_index = one.index + fail_at;
        // The one allocation the test refuses is the only way the close can fail.
        if (App.AgentsAppRuntime.dropClosedSubagents(&app)) |_| {} else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        const alpha_gone = App.AgentsAppRuntime.findChild(&app, alpha_id) == null;
        const beta_gone = App.AgentsAppRuntime.findChild(&app, beta_id) == null;
        const transcript = try joinedLines(std.testing.allocator, app.shell.notebook.transcript.items);
        defer std.testing.allocator.free(transcript);
        const trace = switch (io_mod.readRegularFile(std.testing.allocator, trace_path, 64 * 1024)) {
            .bytes => |bytes| bytes,
            else => try std.testing.allocator.dupe(u8, ""),
        };
        defer std.testing.allocator.free(trace);
        if (batchCloseNotice(alpha_gone, beta_gone)) |expected| {
            // The one notice says the exact total, or, when its own write was the allocation that failed, the
            // trace says so with the same counts.
            const unsent: usize = (if (alpha_gone) @as(usize, 1) else 0) + (if (beta_gone) @as(usize, 2) else 0);
            const queued: usize = if (alpha_gone) 1 else 0;
            var prompts_buf: [64]u8 = undefined;
            var queued_buf: [64]u8 = undefined;
            const prompts_text = try std.mem.print(&prompts_buf, "prompts={d} ", .{unsent});
            const queued_text = try std.mem.print(&queued_buf, " queued={d} err=OutOfMemory", .{queued});
            const said = std.mem.count(u8, transcript, expected) == 1 and std.mem.count(u8, transcript, "* session:") == 1;
            const traced = std.mem.find(u8, trace, "unstarted prompt notice dropped") != null and
                std.mem.find(u8, trace, prompts_text) != null and std.mem.find(u8, trace, queued_text) != null;
            if (!said and !traced) {
                std.debug.print("fail_at={d} induced={} alpha_gone={} beta_gone={} transcript=<<{s}>>\n", .{ fail_at, one.induced, alpha_gone, beta_gone, transcript });
                return error.TestPromptsDroppedSilently;
            }
        } else {
            try std.testing.expect(std.mem.find(u8, transcript, "had not started") == null);
        }
        if (!one.induced) break;
        induced_failures += 1;
    }
    try std.testing.expect(induced_failures > 0);
    try std.testing.expect(fail_at < 400);
}

test "closing an instance whose subagent also holds prompts says once how many the close dropped" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    // A test subagent belongs to the first instance's tree.
    const subagent = try addTestChildAgent(&app, "beta");
    try giveTestUnsentPrompts(alloc, &subagent.agent, 0);
    try giveTestUnsentPrompts(alloc, &app.main_agent, 0);

    try App.AgentsAppRuntime.closeFirstInstance(&app);

    try std.testing.expect(app.screenAgent() == &second.agent);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.notebook.transcript.items, "had not started"));
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Your last 2 prompts had not started, so they were not sent.") != null);
}

test "app teardown frees the prompts of a child its slot thread keeps" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    const kept = try addTestChildAgent(&app, "kept");
    try giveTestUnsentPrompts(alloc, &kept.agent, 1);
    // The run's slot thread holds the child's worker, so the teardown closes the child but keeps it whole.
    kept.bound.hold();
    app_agents_runtime.test_release_timeout_ms = 20;
    defer app_agents_runtime.test_release_timeout_ms = null;

    app.deinit();

    try std.testing.expect(kept.agent.submission.pending == null);
    try std.testing.expectEqual(@as(usize, 0), kept.agent.submission.held.items.len);
    // Once the slot lets go, what the teardown kept is freed as `deinitChildren` frees a child; the testing
    // allocator then finds any prompt the teardown left.
    kept.bound.release();
    kept.screen.deinit(alloc);
    alloc.free(kept.id);
    alloc.destroy(kept);
}

test "exit counts the prompts that no worker had of every instance and subagent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = closingAppForTest(alloc, sink);
    defer deinitClosingApp(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try giveTestUnsentPrompts(alloc, &second.agent, 1);
    const subagent = try addTestChildAgent(&app, "child-1");
    try giveTestUnsentPrompts(alloc, &subagent.agent, 0);
    const queued = try addTestInstanceAgent(&app, "third");
    try giveTestUnsentPrompts(alloc, &queued.agent, 0);
    queued.agent.submission.pending.?.phase = .queued;

    try std.testing.expectEqual(@as(usize, 3), App.AgentsAppRuntime.discardChildSubmissions(&app));
    try std.testing.expect(second.agent.submission.pending == null);
    try std.testing.expectEqual(@as(usize, 0), second.agent.submission.held.items.len);
    try std.testing.expect(subagent.agent.submission.pending == null);
}

/// Hands back a PNG in a temp folder, as osascript leaves one.
fn loadClipboardPngForTest(_: ?*anyopaque, alloc: Allocator, _: image_attachments.CaptureBudget) anyerror!image_attachments.ClipboardImageAttachment {
    const dir = try image_attachments.createTempSnapshotDir(alloc);
    errdefer {
        image_attachments.cleanupSnapshotDir(dir);
        alloc.free(dir);
    }
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "clipboard.png" });
    errdefer alloc.free(path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\nclipboard" });
    return .{
        .attachment = .{ .path = path, .media_type = try alloc.dupe(u8, "image/png") },
        .source_dir = dir,
    };
}

/// Awaits `read`'s task, which stores its outcome last, so the read then
/// waits for the loop to take it. `take` awaits the same task again, which
/// returns at once.
fn waitClipboardReadDoneForTest(read: *clipboard_read_mod.Runtime) !void {
    if (read.task) |*task| task.await(io_mod.getIo()) else return error.TestNoClipboardRead;
    read.mutex.lockUncancelable(io_mod.getIo());
    defer read.mutex.unlock(io_mod.getIo());
    try std.testing.expect(read.phase == .done);
}

test "a hidden agent's clipboard read waits while a scrollback handoff is pending and lands once it ends" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.clipboard_read.loader = .{ .load = noClipboardImageForTest };
    defer app.clipboard_read.deinit(alloc);
    const child = try addTestChildAgent(&app, "child-1");

    try std.testing.expectEqual(clipboard_read_mod.Start.started, try app.clipboard_read.start(alloc, &child.agent, .notice));
    try waitClipboardReadDoneForTest(&app.clipboard_read);

    // Its notice goes on the hidden child's transcript, which would be
    // swapped onto the screen the handoff's rows still own.
    app.shell.pending_session_scrollback_handoff = .{ .remaining_rows = 1, .total_rows = 2, .terminal_cols = 80, .terminal_rows = 24 };
    try App.InputAppRuntime.collectClipboardImageFacts(&app);
    try std.testing.expect(app.clipboard_read.phase == .done);
    try std.testing.expect(app.screenAgent() == &app.main_agent);

    app.shell.pending_session_scrollback_handoff = null;
    try App.InputAppRuntime.collectClipboardImageFacts(&app);
    try std.testing.expect(app.clipboard_read.phase == .idle);
    try std.testing.expect(std.mem.find(u8, child.screen.transcript.notebook.transcript.items, "no image found on clipboard") != null);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "no image found on clipboard") == null);
}

test "closing the first instance makes its clipboard read finish without it and drop the image with a notice" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    // The notice wraps at the shell's width, which the shell leaves
    // undefined until fx sets it from the terminal, so the test sets it.
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink, .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.clipboard_read.loader = .{ .load = loadClipboardPngForTest };
    defer app.clipboard_read.deinit(alloc);
    const second = try addTestInstanceAgent(&app, "second");

    try std.testing.expectEqual(clipboard_read_mod.Start.started, try app.clipboard_read.start(alloc, &app.main_agent, .notice));
    try App.AgentsAppRuntime.closeFirstInstance(&app);
    try std.testing.expect(!App.AgentsAppRuntime.firstOpen(&app));
    try std.testing.expect(app.screenAgent() == &second.agent);
    try std.testing.expect(app.clipboard_read.requester == null);

    // No open agent is at the first instance's address any more.
    const Visited = struct {
        fn run(runs: *usize, _: *App, _: ?*@import("core/input/composer_stash.zig").State) anyerror!void {
            runs.* += 1;
        }
    };
    var runs: usize = 0;
    try std.testing.expect(!try App.AgentsAppRuntime.withAgentDraft(&app, &app.main_agent, &runs, Visited.run));
    try std.testing.expectEqual(@as(usize, 0), runs);

    try waitClipboardReadDoneForTest(&app.clipboard_read);
    try App.InputAppRuntime.collectClipboardImageFacts(&app);
    try std.testing.expect(app.clipboard_read.phase == .idle);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "clipboard image not attached: the agent that asked has closed") != null);
    try std.testing.expectEqual(@as(usize, 0), app.main_screen.draft.edit.input.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.pending_images.items.len);
}

test "after the first instance closes, a cue left in its slot never visits its closed screen and waits for the reply on screen" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try App.AgentsAppRuntime.closeFirstInstance(&app);
    try std.testing.expect(app.screenAgent() == &second.agent);

    // Another instance's turn ends while the reply on screen still paces.
    // Its cue goes to the first slot's queue, which outlives the first
    // instance (`builtins/hooks/notifications.zig` `enqueue`).
    try app.pacer.enqueue(alloc, "reply still pacing");
    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .notification = .{ .kind = .turn_end } });

    const Ticks = struct {
        closed_visits: usize = 0,

        fn tick(self: *@This(), a: *App, agent: *agents.Agent) anyerror!void {
            if (agent == &a.main_agent) self.closed_visits += 1;
            try App.tickAgentInContext({}, a, agent);
        }
    };
    var ticks: Ticks = .{};
    try App.AgentsAppRuntime.tickChildren(&app, &ticks, Ticks.tick);

    try std.testing.expectEqual(@as(usize, 0), ticks.closed_visits);
    try std.testing.expectEqual(false, app.main_agent.worker.hasPendingEvents());
    try std.testing.expectEqual(@as(usize, 1), app.notifications.pending_turn_end_success);
    // Held until the reply on screen is shown, as while the first instance is open.
    try std.testing.expectEqual(false, app.shell.render_requests.hasReason(.notification));
}

test "a theme change after the first instance closes retints the hidden agents but not the closed first screen" {
    const alloc = std.testing.allocator;
    const shared_theme = @import("core/shared/theme.zig");
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.shell.layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 };
    const second = try addTestInstanceAgent(&app, "second");
    try App.AgentsAppRuntime.closeFirstInstance(&app);
    try std.testing.expect(app.screenAgent() == &second.agent);
    const hidden = try addTestChildAgent(&app, "hidden");

    var dark = shared_theme.fx_dark;
    dark.name = "probe-dark";
    dark.inline_code_open = "\x1b[38;2;136;192;208m";
    var light = shared_theme.fx_light;
    light.name = "probe-light";
    light.inline_code_open = "\x1b[38;2;23;108;116m";

    const Fill = struct {
        fn run(_: void, a: *App, _: *agents.Agent) anyerror!void {
            _ = try a.shell.appendRawTranscriptEntryClassified(a.alloc, "\x1b[38;2;136;192;208mshown\x1b[39m\n", .tool_status);
        }
    };
    try App.AgentsAppRuntime.visit(&app, hidden, {}, Fill.run);
    // The closed first screen is empty after the close; a row put there
    // shows whether the theme change visits it.
    app.shell.swapSlot(&app.main_screen.transcript);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "\x1b[38;2;136;192;208mclosed\x1b[39m\n", .tool_status);
    app.shell.swapSlot(&app.main_screen.transcript);

    App.AgentsAppRuntime.retintHiddenScreens(&app, dark, light);

    try std.testing.expect(std.mem.find(u8, hidden.screen.transcript.notebook.transcript.items, "\x1b[38;2;23;108;116mshown") != null);
    try std.testing.expect(std.mem.find(u8, app.main_screen.transcript.notebook.transcript.items, "\x1b[38;2;136;192;208mclosed") != null);
}

test "after the first instance closes, it has no hidden draft to hand out" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try App.AgentsAppRuntime.closeFirstInstance(&app);
    try std.testing.expect(app.screenAgent() == &second.agent);
    const hidden = try addTestChildAgent(&app, "hidden");

    try std.testing.expect(App.AgentsAppRuntime.hiddenDraftOf(&app, &app.main_agent) == null);
    try std.testing.expect(App.AgentsAppRuntime.hiddenDraftOf(&app, &hidden.agent) == &hidden.screen.draft);
    try std.testing.expect(App.AgentsAppRuntime.hiddenDraftOf(&app, &second.agent) == null);
}

test "after the first instance closes, any other event left in its slot is dropped and traced, and a cue beside it still goes on" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "closed-first.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "host");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestInstanceAgent(&app, "second");
    try App.AgentsAppRuntime.closeFirstInstance(&app);
    try std.testing.expect(app.screenAgent() == &second.agent);

    // Only cues reach a closed first instance's queue today; these two
    // stand in for anything else that would.
    const gpa = std.heap.c_allocator;
    try app.main_agent.worker.pushEvent(gpa, .{ .restore_failed_prompt = @constCast("closed prompt") });
    try app.main_agent.worker.pushEvent(gpa, .{ .notification = .{ .kind = .turn_end } });
    try app.main_agent.worker.pushEvent(gpa, .{ .append_agent_message = @constCast("closed message") });
    try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);

    try std.testing.expectEqual(false, app.main_agent.worker.hasPendingEvents());
    try std.testing.expectEqual(@as(usize, 1), app.notifications.pending_turn_end_success);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.main_screen.draft.edit.input.items.len);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=closed_first_event_dropped"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=closed_first_event_dropped count=2 kinds=append_agent_message,restore_failed_prompt reason=first_instance_closed"));
}

test "closing the first instance while its interrupted-turn hint waits drops the hint with one trace line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "closed-first-hint.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "session");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    _ = try addTestInstanceAgent(&app, "second");
    App.SessionAppRuntime.queueInterruptedTurnHint(&app);
    try App.AgentsAppRuntime.closeFirstInstance(&app);
    // The check that runs once the first frame is on screen adds no second line.
    try std.testing.expect(!app.shell.render_requests.hasReason(.first_frame));
    App.SessionAppRuntime.collectInterruptedTurnHint(&app);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=interrupted_turn_hint_dropped reason=first_instance_closed"));
}

// The per-step refresh of a selected MCP tool reads the host's rules through the agent's own deps, in
// the mode of the agent that runs it: none in full access, so a tool a deny rule names stays, and the
// host's rules in ask (tests/tla/mcp_host/McpRules.tla `FullAccessIgnoresRules`, `DenyHoldsOutside`).
test "the per-step refresh of an MCP tool takes the rules of the mode of the agent that runs it" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");
    const lexical_relevance = @import("core/shared/lexical_relevance.zig");

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const mcp = try mcp_host.Host.create(alloc, std.testing.io, &configs, &f.inherited, f.options(), .{});
    defer mcp.destroy();

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer Permission.deinitSessionGrants(&app, &app.main_agent);
    const full_access = try addTestChildAgent(&app, "instance-2");
    full_access.agent.role = .instance;
    Permission.initMode(&app, &app.main_agent, .ask);
    Permission.initMode(&app, &full_access.agent, .ask);
    Permission.setMode(&app, &full_access.agent, .yolo);

    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fake_echo"), .pattern = @constCast("*"), .action = .deny },
    };
    app.permission_engine.rules = .{ .rules = rules_buf[0..] };
    app.mcp.host = mcp;
    defer app.mcp.host = null;

    // The tool, found with no rules, and its binding as a selected tool carries it.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const query = try lexical_relevance.prepare("echo");
    const found = try mcp.catalog.searchTools(arena, .{ .query = &query, .kind = .mcp }, .{}, .{}, .unrestricted, null);
    try std.testing.expectEqual(@as(usize, 1), found.selected_tools.len);
    const binding = found.selected_tools[0].mcp_binding.?;

    const Bindings = app_callbacks.Bindings(App);
    const yolo_deps = Bindings.agentRuntimeDeps(&app, &full_access.agent);
    const ask_deps = Bindings.agentRuntimeDeps(&app, &app.main_agent);
    const yolo_refresh = try yolo_deps.snapshot_mcp_definition.?(yolo_deps.ctx, arena, "mcp_fake_echo", binding);
    const ask_refresh = try ask_deps.snapshot_mcp_definition.?(ask_deps.ctx, arena, "mcp_fake_echo", binding);
    // Full access keeps the tool the rule names; ask drops it.
    try std.testing.expect(yolo_refresh == .current);
    try std.testing.expect(ask_refresh == .unavailable);
}

fn tuiToolContext(app: *App, agent: *agents.Agent) tool_runtime.Context {
    return App.AgentAppRuntime.toolContext(app, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
}

/// The context ACP and `fx ask` give a run: `tui`'s, with the MCP operations
/// of `host`'s catalog (`Catalog.wire`), or none when there is no host.
fn catalogWiredContext(tui: tool_runtime.Context, mcp: ?*mcp_host.Host) tool_runtime.Context {
    var ctx = tui;
    ctx.mcp_ctx = null;
    ctx.mcp_has_tool = null;
    ctx.mcp_tool_name = null;
    ctx.mcp_access_changed = null;
    ctx.mcp_validate_tool = null;
    ctx.mcp_call_tool = null;
    ctx.mcp_search_tools = null;
    ctx.mcp_tool_schema = null;
    ctx.mcp_snapshot_tool = null;
    if (mcp) |h| h.catalog.wire(&ctx);
    return ctx;
}

fn expectSameToolbox(tui: tool_runtime.Context, wired: tool_runtime.Context, arena: Allocator, arguments_json: []const u8) ![]const u8 {
    const call: types.ToolCall = .{ .id = "1", .name = "toolbox", .arguments_json = arguments_json };
    const from_tui = try tool_runtime.executeToolCall(tui, arena, call);
    const from_catalog = try tool_runtime.executeToolCall(wired, arena, call);
    try std.testing.expectEqual(from_catalog.status, from_tui.status);
    try std.testing.expectEqualStrings(from_catalog.model_output, from_tui.model_output);
    return from_tui.model_output;
}

test "one catalog adapter: with no MCP host the TUI's toolbox search says what ACP and fx ask say" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const tui = tuiToolContext(&app, (&app).screenAgent());
    const wired = catalogWiredContext(tui, null);
    const said = try expectSameToolbox(tui, wired, arena_state.allocator(), "{\"search\":\"echo\"}");
    try std.testing.expect(std.mem.find(u8, said, "\"mcp_state\":\"unavailable\"") != null);
    // Nothing of MCP is wired, so a shell command gets no `fx mcp call` bridge either.
    try std.testing.expect(tui.mcp_ctx == null);
    try std.testing.expect(tui.mcp_call_tool == null);
}

test "one catalog adapter: a subagent whose MCP view the servers changed under hears why in the TUI too" {
    const alloc = std.testing.allocator;
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const mcp = try mcp_host.Host.create(alloc, std.testing.io, &configs, &f.inherited, f.options(), .{});
    defer mcp.destroy();

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.mcp.host = mcp;
    defer app.mcp.host = null;
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var child_run = try testChildRun(alloc, &resolver, false, null);
    var view = try mcp.catalog.snapshotAccessView(alloc, "child-1", "main-session");
    view.runtime_generation +%= 1;
    child_run.admission.mcp_view = view;
    try App.AgentsAppRuntime.installChildRun(&app, child, child_run);

    const Check = struct {
        fn run(live_host: *mcp_host.Host, a: *App, agent: *agents.Agent) anyerror!void {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const tui = tuiToolContext(a, agent);
            const wired = catalogWiredContext(tui, live_host);
            const said = try expectSameToolbox(tui, wired, arena_state.allocator(), "{\"open\":\"mcp_fake_echo\",\"kind\":\"tool\"}");
            try std.testing.expect(std.mem.find(u8, said, "is not available to this work") != null);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, mcp, Check.run);
}

test "one catalog adapter: a search keeps the limits its caller narrowed in the TUI too" {
    const alloc = std.testing.allocator;
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");
    const lexical_relevance = @import("core/shared/lexical_relevance.zig");

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const mcp = try mcp_host.Host.create(alloc, std.testing.io, &configs, &f.inherited, f.options(), .{});
    defer mcp.destroy();

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.mcp.host = mcp;
    defer app.mcp.host = null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tui = tuiToolContext(&app, (&app).screenAgent());
    const wired = catalogWiredContext(tui, mcp);
    var narrow = tui.context_limits;
    narrow.mcp_search_result_bytes.value = .{ .bytes = 100 };
    const query = try lexical_relevance.prepare("echo");
    const request: tool_mcp_runtime.SearchRequest = .{ .query = &query, .kind = .mcp };
    const from_tui = try tui.mcp_search_tools.?(tui.mcp_ctx.?, arena, request, .{}, narrow, .unrestricted, null);
    const from_catalog = try wired.mcp_search_tools.?(wired.mcp_ctx.?, arena, request, .{}, narrow, .unrestricted, null);
    try std.testing.expect(std.mem.find(u8, from_catalog.model_output, "context_limit") != null);
    try std.testing.expectEqualStrings(from_catalog.model_output, from_tui.model_output);
}

test "one catalog adapter: the per-step refresh of an MCP tool keeps the servers an instance's profile names" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");
    const lexical_relevance = @import("core/shared/lexical_relevance.zig");

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const mcp = try mcp_host.Host.create(alloc, std.testing.io, &configs, &f.inherited, f.options(), .{});
    defer mcp.destroy();

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer Permission.deinitSessionGrants(&app, &app.main_agent);
    const instance = try addTestChildAgent(&app, "instance-2");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    instance.agent.role = .instance;
    Permission.initMode(&app, &instance.agent, .ask);
    app.mcp.host = mcp;
    defer app.mcp.host = null;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const query = try lexical_relevance.prepare("echo");
    const found = try mcp.catalog.searchTools(arena, .{ .query = &query, .kind = .mcp }, .{}, .{}, .unrestricted, null);
    const binding = found.selected_tools[0].mcp_binding.?;

    // The instance may use only server "other", so the tool of "fake" is gone for it.
    instance.agent.profile.profile.mcp_servers = &[_][]const u8{"other"};
    const deps = app_callbacks.Bindings(App).agentRuntimeDeps(&app, &instance.agent);
    const tui = tuiToolContext(&app, &instance.agent);
    const wired = catalogWiredContext(tui, mcp);
    const from_catalog = try tool_runtime.snapshotMcpDefinition(wired, arena, "mcp_fake_echo", binding);
    const from_tui = try deps.snapshot_mcp_definition.?(deps.ctx, arena, "mcp_fake_echo", binding);
    try std.testing.expect(from_catalog == .unavailable);
    try std.testing.expect(from_tui == .unavailable);
}

test "one catalog adapter: a context asks the host there is when an operation runs, and gives it back" {
    const alloc = std.testing.allocator;
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");
    const lexical_relevance = @import("core/shared/lexical_relevance.zig");

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const first_configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const second_configs = [_]mcp_contract.McpServerConfig{.{ .name = "other", .command = f.server }};
    const first = try mcp_host.Host.create(alloc, std.testing.io, &first_configs, &f.inherited, f.options(), .{});
    defer first.destroy();
    const second = try mcp_host.Host.create(alloc, std.testing.io, &second_configs, &f.inherited, f.options(), .{});
    defer second.destroy();

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.mcp.host = null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    app.mcp.host = first;
    const ctx = tuiToolContext(&app, (&app).screenAgent());
    try std.testing.expect(ctx.mcp_has_tool.?(ctx.mcp_ctx.?, "mcp_fake_echo", .unrestricted));

    // A reload that brought a new host: the context made before it sees the new one.
    app.mcp.host = second;
    try std.testing.expect(!ctx.mcp_has_tool.?(ctx.mcp_ctx.?, "mcp_fake_echo", .unrestricted));
    try std.testing.expect(ctx.mcp_has_tool.?(ctx.mcp_ctx.?, "mcp_other_echo", .unrestricted));

    // The last server went: the context says MCP is unavailable and breaks nothing.
    app.mcp.host = null;
    try std.testing.expect(!ctx.mcp_has_tool.?(ctx.mcp_ctx.?, "mcp_other_echo", .unrestricted));
    try std.testing.expect(try ctx.mcp_call_tool.?(ctx.mcp_ctx.?, arena, "mcp_other_echo", "{}", 4096, .{}) == null);
    const query = try lexical_relevance.prepare("echo");
    const found = try ctx.mcp_search_tools.?(ctx.mcp_ctx.?, arena, .{ .query = &query, .kind = .mcp }, .{}, ctx.context_limits, .unrestricted, null);
    try std.testing.expectEqualStrings(tool_mcp_runtime.unavailable_search_output, found.model_output);

    // Every operation gave its host back.
    try std.testing.expectEqual(@as(usize, 0), first.leases);
    try std.testing.expectEqual(@as(usize, 0), second.leases);
}

test "visiting a child agent puts its context, transcript, and pacer on the screen until it returns" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");

    try app.shell.notebook.transcript.appendSlice(alloc, "main text\n");
    try app.pacer.enqueue(alloc, "main paced");

    const Body = struct {
        fn run(expected: *agents.Agent, a: *App, agent: *agents.Agent) anyerror!void {
            try std.testing.expect(agent == expected);
            try std.testing.expectEqualStrings("", a.shell.notebook.transcript.items);
            try std.testing.expect(!a.pacer.hasPending());
            try a.shell.notebook.transcript.appendSlice(a.alloc, "child text\n");
            try a.pacer.enqueue(a.alloc, "child paced");
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, &child.agent, Body.run);

    try std.testing.expect(app.screenAgent() == &app.main_agent);
    try std.testing.expectEqualStrings("main text\n", app.shell.notebook.transcript.items);
    try std.testing.expectEqualStrings("child text\n", child.screen.transcript.notebook.transcript.items);
    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expect(child.screen.pacer.hasPending());
}

test "a hidden main agent's assistant tail lands in its own transcript while a child is on screen" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    app.agent_on_screen = child;

    var events = [_]assistant_presentation.Event{.{ .text = @constCast("Streaming **bo") }};
    try App.WorkerAppRuntime.pushAssistantTail(&app, &app.main_agent, &events);
    try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);

    try std.testing.expectEqual(@as(usize, 0), app.shell.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 0), child.screen.transcript.assistant_tail.items.len);
    // One frame reveals the tail's first word; the rest follows word by word.
    try std.testing.expectEqual(@as(usize, 1), app.main_screen.transcript.assistant_tail.items.len);
    try std.testing.expectEqualStrings(
        "Streaming ",
        app.main_screen.transcript.assistant_tail.items[0].assistant_turn.segments.text.items,
    );
}

test "a hidden child with only a due tail is visited and its tail is applied" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");

    const events = try alloc.alloc(assistant_presentation.Event, 1);
    events[0] = .{ .text = try alloc.dupe(u8, "Tail only") };
    const tail_id = TranscriptRuntime.stageSlotAssistantTail(&child.screen.transcript, alloc, events);
    try child.screen.pacer.setTailAt(alloc, tail_id, 0, .{ .words = 1 });
    try std.testing.expect(child.screen.pacer.hasTail());
    try std.testing.expect(child.screen.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), child.screen.pacer.pending.items.len);

    try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);

    try std.testing.expect(!child.screen.pacer.hasPending());
    try std.testing.expect(!child.screen.pacer.hasTail());
    try std.testing.expectEqual(@as(usize, 1), child.screen.transcript.assistant_tail.items.len);
    try std.testing.expectEqualStrings(
        "Tail only",
        child.screen.transcript.assistant_tail.items[0].assistant_turn.segments.text.items,
    );
}

test "a hidden main agent with only a due tail is visited and its tail lands in its own transcript" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    app.agent_on_screen = child;

    const events = try alloc.alloc(assistant_presentation.Event, 1);
    events[0] = .{ .text = try alloc.dupe(u8, "Main tail only") };
    const tail_id = TranscriptRuntime.stageSlotAssistantTail(&app.main_screen.transcript, alloc, events);
    try app.main_screen.pacer.setTailAt(alloc, tail_id, 0, .{ .words = 1 });
    try std.testing.expect(app.main_screen.pacer.hasTail());
    try std.testing.expect(app.main_screen.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), app.main_screen.pacer.pending.items.len);

    try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);

    try std.testing.expect(!app.main_screen.pacer.hasPending());
    try std.testing.expect(!app.main_screen.pacer.hasTail());
    try std.testing.expectEqual(@as(usize, 1), app.main_screen.transcript.assistant_tail.items.len);
    try std.testing.expectEqualStrings(
        "Main tail only",
        app.main_screen.transcript.assistant_tail.items[0].assistant_turn.segments.text.items,
    );
    try std.testing.expectEqual(@as(usize, 0), child.screen.transcript.assistant_tail.items.len);
}

test "a hidden agent's failed prompt goes back to its own draft, and the screen's composer and menus stay" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.main_screen.draft.deinit(alloc);
    const viewer = try addTestChildAgent(&app, "viewer-id");
    app.agent_on_screen = viewer;
    defer app.agent_on_screen = null;
    app.input_runtime.help_menu.open();

    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast("main failed prompt") });
    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expect(app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("main failed prompt", app.main_screen.draft.edit.input.items);

    // A draft main already keeps stays as it is.
    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast("second failed prompt") });
    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expectEqualStrings("main failed prompt", app.main_screen.draft.edit.input.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

/// Shows `viewer`, fails `prompt` on hidden main, and shows main again, so
/// main's composer holds what the failure left in its kept draft.
fn failPromptWhileMainIsHidden(app: *App, viewer: *app_agents_runtime.ChildAgent, prompt: []const u8) !void {
    try App.AgentsAppRuntime.show(app, viewer);
    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast(prompt) });
    try App.AgentsAppRuntime.tickChildren(app, {}, App.tickAgentInContext);
    try App.AgentsAppRuntime.show(app, null);
}

test "undo after a hidden agent's failed prompt comes back does not bring back an edit from before the switch" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.main_screen.draft.deinit(alloc);
    const viewer = try addTestChildAgent(&app, "viewer-id");

    // Main types a typo and deletes it, so its undo stack holds both edits.
    try app.input_runtime.insertionState().insertSlice(alloc, "TYPO");
    for (0..4) |_| _ = app.input_runtime.deletionState(null).delete(alloc, .character_left);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try failPromptWhileMainIsHidden(&app, viewer, "main failed prompt");
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);

    _ = try app.input_runtime.undoState().undo(alloc);
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);
}

test "down after a hidden agent's failed prompt comes back keeps the prompt when main was browsing history" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.main_screen.draft.deinit(alloc);
    const viewer = try addTestChildAgent(&app, "viewer-id");

    // Main recalls a past prompt from an empty composer and clears it.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, -1);
    try std.testing.expectEqualStrings("history entry", app.input_runtime.edit_state.input.items);
    try app.input_runtime.textReplacementState().replace(alloc, "");

    try failPromptWhileMainIsHidden(&app, viewer, "main failed prompt");
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);

    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, 1);
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);
}

test "a hidden agent's failed prompt leaves a draft its history browsing set aside" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.main_screen.draft.deinit(alloc);
    const viewer = try addTestChildAgent(&app, "viewer-id");

    // Main types a draft, recalls a past prompt over it, and clears that, so
    // history browsing holds the draft while the composer looks empty.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try app.input_runtime.insertionState().insertSlice(alloc, "kept draft");
    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, -1);
    try app.input_runtime.textReplacementState().replace(alloc, "");

    try failPromptWhileMainIsHidden(&app, viewer, "main failed prompt");
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, 1);
    try std.testing.expectEqualStrings("kept draft", app.input_runtime.edit_state.input.items);
}

/// Fails `prompt` on main while main is on screen.
fn failPromptOnScreen(app: *App, prompt: []const u8) !void {
    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast(prompt) });
    try App.tickAgentInContext({}, app, &app.main_agent);
}

/// Reads the trace file after closing it. The caller owns the returned bytes.
fn readClosedTrace(alloc: std.mem.Allocator, trace_path: []const u8) ![]u8 {
    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

test "down after main's failed prompt comes back on screen keeps the prompt when main was browsing history" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);

    // Main recalls a past prompt from an empty composer and clears it.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, -1);
    try std.testing.expectEqualStrings("history entry", app.input_runtime.edit_state.input.items);
    try app.input_runtime.textReplacementState().replace(alloc, "");

    try failPromptOnScreen(&app, "main failed prompt");
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);

    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, 1);
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);
}

test "main's failed prompt on screen leaves a draft its history browsing set aside and traces only its size" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "restore-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "worker");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);

    // Main types a draft, recalls a past prompt over it, and clears that, so
    // history browsing holds the draft while the composer looks empty.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try app.input_runtime.insertionState().insertSlice(alloc, "kept draft");
    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, -1);
    try app.input_runtime.textReplacementState().replace(alloc, "");

    try failPromptOnScreen(&app, "main failed prompt");
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, 1);
    try std.testing.expectEqualStrings("kept draft", app.input_runtime.edit_state.input.items);

    const trace = try readClosedTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=restore_failed_prompt_skipped reason=composer_occupied prompt_bytes=18") != null);
    try std.testing.expect(std.mem.find(u8, trace, "main failed prompt") == null);
}

test "main's failed prompt over /usage leaves a draft its history browsing set aside for Down" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);

    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    try app.input_runtime.insertionState().insertSlice(alloc, "kept draft");
    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, -1);
    try app.input_runtime.textReplacementState().replace(alloc, "");
    // A personal shortcut opens /usage over the empty composer.
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;

    try failPromptOnScreen(&app, "main failed prompt");
    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try input_completion_runtime.CompletionRuntime(App).navigatePromptHistory(&app, &app.main_agent, 1);
    try std.testing.expectEqualStrings("kept draft", app.input_runtime.edit_state.input.items);
}

test "main's failed prompt on screen drops a separator left pending from before" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    app.input_runtime.entities.pending_auto_separator = .{ .raw_offset = 0, .owner = .file };

    try failPromptOnScreen(&app, "main failed prompt");

    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.entities.pending_auto_separator == null);
}

test "a failed prompt for a hidden agent with no kept draft traces only its size" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "restore-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const unlisted = try addTestChildAgent(&app, "unlisted-id");

    // An agent the app no longer lists has no kept draft to take the prompt.
    const listed = app.child_agents;
    app.child_agents = .empty;
    defer app.child_agents = listed;
    try unlisted.agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast("lost failed prompt") });
    try App.tickAgentInContext({}, &app, &unlisted.agent);

    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    const trace = try readClosedTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=restore_failed_prompt_skipped reason=no_hidden_draft prompt_bytes=18") != null);
    try std.testing.expect(std.mem.find(u8, trace, "lost failed prompt") == null);
}

test "the shown tail stays until the committed text replaces it in the same tick" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);

    var shown = [_]assistant_presentation.Event{.{ .text = @constCast("Streaming bold") }};
    try App.WorkerAppRuntime.pushAssistantTail(&app, &app.main_agent, &shown);
    try App.tickAgentInContext({}, &app, &app.main_agent);
    var now_ns: i128 = io_mod.nanoTimestamp();
    var ticks: usize = 0;
    while (app.pacer.hasPending()) : (ticks += 1) {
        try std.testing.expect(ticks < 1_000);
        now_ns += assistant_pacer.reveal_frame_ns;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }
    try std.testing.expectEqual(@as(usize, 1), app.shell.assistant_tail.items.len);

    const deps = app_callbacks.Bindings(App).workerEventHandlers(&app.main_agent);
    try deps.append_text(deps.ctx, "Streaming bold\n");
    try std.testing.expectEqual(@as(usize, 1), app.shell.assistant_tail.items.len);
    try std.testing.expectEqualStrings(
        "Streaming bold",
        app.shell.assistant_tail.items[0].assistant_turn.segments.text.items,
    );
    try std.testing.expectEqual(@as(usize, 0), app.shell.notebook.transcript.items.len);

    var next = [_]assistant_presentation.Event{.{ .text = @constCast("Next line") }};
    try App.WorkerAppRuntime.pushAssistantTail(&app, &app.main_agent, &next);
    try App.tickAgentInContext({}, &app, &app.main_agent);
    now_ns += assistant_pacer.reveal_frame_ns;
    try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());

    // The line the tail showed goes out at once, in the same tick as the next
    // tail's first words, so no frame lacks it.
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Streaming bold\n") != null);
    try std.testing.expectEqual(@as(usize, 1), app.shell.assistant_tail.items.len);
    try std.testing.expect(std.mem.startsWith(u8, app.shell.assistant_tail.items[0].assistant_turn.segments.text.items, "Next "));

    ticks = 0;
    while (app.pacer.hasPending()) : (ticks += 1) {
        try std.testing.expect(ticks < 1_000);
        now_ns += assistant_pacer.reveal_frame_ns;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }

    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "Streaming bold\n") != null);
    try std.testing.expectEqual(@as(usize, 1), app.shell.assistant_tail.items.len);
    try std.testing.expectEqualStrings(
        "Next line",
        app.shell.assistant_tail.items[0].assistant_turn.segments.text.items,
    );
}

test "active approval prompt flushes pending reply text before draining queued tool_lifecycle in one tick" {
    const alloc = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.main_agent.worker.deinit(gpa);
    defer app.main_agent.approval_prompt.deinit(alloc);

    try app.pacer.enqueue(alloc, "pending reply text before tool");
    try std.testing.expect(app.pacer.hasPending());

    const call_id = try gpa.dupe(u8, "call-approval-flush");
    const tool_name = try gpa.dupe(u8, "shell");
    try app.main_agent.worker.pushEvent(gpa, .{ .tool_lifecycle = &.{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = call_id },
        .tool_name = tool_name,
        .activity_kind = .command,
    } } });

    app.main_agent.worker.worker_processing = true;
    app.main_agent.worker.active_turn_id = 1;
    app.main_agent.worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(
        gpa,
        .{ .id = 7, .label = "shell ls" },
    );
    app.main_agent.worker.pending_permission_waiting = true;
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .id = 7, .label = "shell ls" });
    try std.testing.expect(app.main_agent.approval_prompt.isActive());

    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
    try std.testing.expectEqual(@as(usize, 2), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.entries.items[0].assistant_turn.segments.text.items, "pending reply text before tool") != null);
    try std.testing.expect(app.shell.notebook.entries.items[1] == .raw_bytes);
    try std.testing.expect(app.shell.notebook.entries.items[1].raw_bytes.class == .tool_status);
}

test "newly opened approval prompt flushes pending reply text and drains tool_lifecycle before frame commit" {
    const alloc = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.main_agent.worker.deinit(gpa);
    defer app.main_agent.approval_prompt.deinit(alloc);

    try app.pacer.enqueue(alloc, "48 words before shell call");
    try std.testing.expect(app.pacer.hasPending());

    const call_id = try gpa.dupe(u8, "call-newly-opened-approval");
    const tool_name = try gpa.dupe(u8, "shell");
    try app.main_agent.worker.pushEvent(gpa, .{ .tool_lifecycle = &.{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = call_id },
        .tool_name = tool_name,
        .activity_kind = .command,
    } } });

    app.main_agent.worker.worker_processing = true;
    app.main_agent.worker.active_turn_id = 1;
    app.main_agent.worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(
        gpa,
        .{ .id = 8, .label = "shell touch marker" },
    );
    app.main_agent.worker.pending_permission_waiting = true;
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());

    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expect(app.main_agent.approval_prompt.isActive());
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
    try std.testing.expectEqual(@as(usize, 2), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.entries.items[0].assistant_turn.segments.text.items, "48 words before shell call") != null);
    try std.testing.expect(app.shell.notebook.entries.items[1] == .raw_bytes);
    try std.testing.expect(app.shell.notebook.entries.items[1].raw_bytes.class == .tool_status);
}

test "open question prompt keeps later turn streamed text paused in pacer until prompt closes" {
    const alloc = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);

    const writer = try addTestChildAgent(&app, "writer-id");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try writer.agent.question_prompt.syncFrom(alloc, &entries);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.main_agent.question_prompt.isActive());

    try app.main_agent.worker.pushEvent(gpa, .{ .assistant_presentation = .{ .text = @constCast("later turn reply") } });
    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), app.shell.notebook.entries.items.len);

    app.main_agent.question_prompt.discard(alloc, "answered");
    app.question_lender = null;
    try std.testing.expect(!app.main_agent.question_prompt.isActive());

    var now_ns: i128 = io_mod.nanoTimestamp();
    var ticks: usize = 0;
    while (app.pacer.hasPending()) : (ticks += 1) {
        try std.testing.expect(ticks < 1_000);
        now_ns += assistant_pacer.reveal_frame_ns;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 1), app.shell.notebook.entries.items.len);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.entries.items[0].assistant_turn.segments.text.items, "later turn reply") != null);
}

test "inline file approval flushes turn 1 pending text when begin_prompt boundary drains" {
    const alloc = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.main_agent.worker.deinit(gpa);
    defer app.main_agent.approval_prompt.deinit(alloc);

    try app.pacer.enqueue(alloc, "turn 1 pending text");
    try std.testing.expect(app.pacer.hasPending());

    const diff_mod = @import("core/output/diff.zig");
    var lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "SWITCH_WROTE" },
    };
    const req: permission_request.PermissionRequest = .{
        .id = 9,
        .label = "write_file switch-child.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{
                .path = "switch-child.txt",
                .lines = &lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    app.main_agent.worker.worker_processing = true;
    app.main_agent.worker.active_turn_id = 1;
    app.main_agent.worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(gpa, req);
    app.main_agent.worker.pending_permission_waiting = true;
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, req);
    try std.testing.expect(app.main_agent.approval_prompt.isActive());

    try app.main_agent.worker.pushEvent(gpa, .{
        .begin_prompt = &.{ .text = @constCast("next turn report"), .images = &.{} },
    });

    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
    var turn_one_index: ?usize = null;
    var user_card_index: ?usize = null;
    for (app.shell.notebook.entries.items, 0..) |entry, index| switch (entry) {
        .assistant_turn => |turn| if (std.mem.find(u8, turn.segments.text.items, "turn 1 pending text") != null) {
            try std.testing.expect(turn_one_index == null);
            turn_one_index = index;
        },
        .user_turn => user_card_index = index,
        else => {},
    };
    try std.testing.expect(turn_one_index.? < user_card_index.?);
}

test "open file approval alternate screen keeps later pending text paused out of review" {
    const alloc = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.main_agent.worker.deinit(gpa);
    defer app.main_agent.approval_prompt.deinit(alloc);

    const diff_mod = @import("core/output/diff.zig");
    var lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "must not be written" },
    };
    const req: permission_request.PermissionRequest = .{
        .id = 11,
        .label = "write_file pacer-gate.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{
                .path = "pacer-gate.txt",
                .lines = &lines,
                .additions = 1,
                .deletions = 0,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    app.main_agent.worker.worker_processing = true;
    app.main_agent.worker.active_turn_id = 1;
    app.main_agent.worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(gpa, req);
    app.main_agent.worker.pending_permission_waiting = true;
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, req);
    app.terminal.alternate_screen_owner = .file_approval;
    defer app.terminal.alternate_screen_owner = .none;

    try app.main_agent.worker.pushEvent(gpa, .{
        .assistant_presentation = .{ .text = @constCast("pending review text") },
    });
    try App.tickAgentInContext({}, &app, &app.main_agent);

    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), app.shell.notebook.entries.items.len);
}

test "a transcript's owed resumed rows stay with it through a visit and while another agent's is on screen" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    // Main's resume installed its flow, and no frame has written it yet.
    app.shell.installed_flow_unwritten = true;

    // A hidden agent's work swaps main's transcript out only until it
    // returns; the fact belongs to main's transcript, not the child's.
    const Body = struct {
        fn run(_: void, a: *App, _: *agents.Agent) anyerror!void {
            try std.testing.expect(!a.shell.installed_flow_unwritten);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, {}, Body.run);
    try std.testing.expect(app.shell.installed_flow_unwritten);

    // Showing the subagent takes main's rows off the screen; they are still
    // owed when main comes back. Main comes back before the checks, so a
    // failed check never leaves the subagent on screen for the cleanup.
    try App.AgentsAppRuntime.show(&app, child);
    const shown = app.agent_on_screen;
    const owed_off_screen = app.main_screen.transcript.installed_flow_unwritten;
    try App.AgentsAppRuntime.show(&app, null);
    try std.testing.expect(shown == child);
    try std.testing.expect(owed_off_screen);
    try std.testing.expect(app.shell.installed_flow_unwritten);
}

test "a picker list Esc hid stays with its own agent's draft, and another agent's list shows at the same count of edits" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    const input = &app.input_runtime;

    // Esc hides main's slash list after one edit of main's text.
    try input.edit_state.setText(alloc, "/mo");
    input.picker.dismissInlinePicker(&input.edit_state, .slash);
    try std.testing.expect(input.picker.isInlinePickerDismissed(&input.edit_state));

    // The subagent's own draft reaches the same count of edits: its list
    // shows, and Enter would not send its text as typed.
    try App.AgentsAppRuntime.show(&app, child);
    try input.edit_state.setText(alloc, "/help");
    const child_hidden = input.picker.isInlinePickerHidden(&input.edit_state);
    const child_dismissed = input.picker.isInlinePickerDismissed(&input.edit_state);

    // Back on main, its own list is still hidden until main's next edit.
    try App.AgentsAppRuntime.show(&app, null);
    try std.testing.expect(!child_hidden);
    try std.testing.expect(!child_dismissed);
    try std.testing.expectEqualStrings("/mo", input.edit_state.input.items);
    try std.testing.expect(input.picker.isInlinePickerDismissed(&input.edit_state));
    try input.insertionState().insertSlice(alloc, "d");
    try std.testing.expect(!input.picker.isInlinePickerHidden(&input.edit_state));
}

test "a list's highlighted row stays with its own agent's draft through every kind of switch" {
    const alloc = std.testing.allocator;
    const Kind = enum { slash, file, model, copy, provider };
    const Path = enum { show, agent_list };
    const Lists = struct {
        fn text(kind: Kind) []const u8 {
            return switch (kind) {
                .slash => "/h",
                .file => "@src",
                .model => "/model ",
                .copy => "/copy ",
                .provider => "/provider ",
            };
        }

        // The person moves the list's highlight off its first row: arrows
        // for the slash list, and the highlight each other list keeps.
        fn move(app: *App, kind: Kind) !void {
            const picker = &app.input_runtime.picker;
            switch (kind) {
                .slash => try sendTerminalBytes(app, "\x1b[B\x1b[B"),
                .file => picker.draft.file_completion_index = 2,
                .model => {
                    try picker.highlightModel(app.alloc, "openai/gpt-5-nano");
                    picker.draft.effort_highlight = .auto;
                    picker.draft.speed_highlight = "fast";
                },
                .copy => {
                    picker.draft.copy_completion_index = 2;
                    picker.draft.copy_completion_moved = true;
                },
                .provider => picker.draft.provider_column_index = 2,
            }
        }

        fn moved(app: *App, kind: Kind) bool {
            const picker = &app.input_runtime.picker;
            return switch (kind) {
                .slash => picker.draft.slash_completion_index == 2,
                .file => picker.draft.file_completion_index == 2,
                .model => picker.modelHighlight() != null and picker.draft.effort_highlight != null and picker.draft.speed_highlight != null,
                .copy => picker.draft.copy_completion_index == 2 and picker.draft.copy_completion_moved,
                .provider => picker.draft.provider_column_index == 2,
            };
        }

        fn atFirstRow(app: *App, kind: Kind) bool {
            const picker = &app.input_runtime.picker;
            return switch (kind) {
                .slash => picker.draft.slash_completion_index == 0,
                .file => picker.draft.file_completion_index == 0,
                .model => picker.modelHighlight() == null and picker.draft.effort_highlight == null and picker.draft.speed_highlight == null,
                .copy => picker.draft.copy_completion_index == 0 and !picker.draft.copy_completion_moved,
                .provider => picker.draft.provider_column_index == 0,
            };
        }

        // Shows `target` as the wait card's "Open <name>'s screen" does, or
        // through the agent list, whose row for main comes first.
        fn switchTo(app: *App, path: Path, target: ?*app_agents_runtime.ChildAgent) !void {
            switch (path) {
                .show => try App.AgentsAppRuntime.show(app, target),
                .agent_list => {
                    try app.openAgentsMenu();
                    _ = try App.AgentsAppRuntime.moveMenu(app, if (target == null) -1 else 1, 10);
                    try std.testing.expect(try App.AgentsAppRuntime.submitMenu(app));
                },
            }
            try std.testing.expect(app.agent_on_screen == target);
        }
    };
    for (std.enums.values(Path)) |path| {
        for (std.enums.values(Kind)) |kind| {
            errdefer std.debug.print("path={s} kind={s}\n", .{ @tagName(path), @tagName(kind) });
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            const child = try addTestChildAgent(&app, "child-1");

            // The subagent's draft holds the list's text and its first row.
            try Lists.switchTo(&app, path, child);
            try sendTerminalBytes(&app, Lists.text(kind));
            try Lists.switchTo(&app, path, null);

            // Main's draft, with the same text, moves the highlight.
            try sendTerminalBytes(&app, Lists.text(kind));
            try Lists.move(&app, kind);
            try std.testing.expect(Lists.moved(&app, kind));

            // The subagent's list shows its own first row, and main's
            // shows the row the person moved to when main comes back.
            try Lists.switchTo(&app, path, child);
            try std.testing.expectEqualStrings(Lists.text(kind), app.input_runtime.edit_state.input.items);
            const child_first = Lists.atFirstRow(&app, kind);
            try Lists.switchTo(&app, path, null);
            try std.testing.expectEqualStrings(Lists.text(kind), app.input_runtime.edit_state.input.items);
            try std.testing.expect(child_first);
            try std.testing.expect(Lists.moved(&app, kind));
        }
    }
}

test "a Ctrl+V image for a hidden agent goes into its own draft at its cursor and leaves the composer alone" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.main_agent.session_persistence.deinit(alloc);
    defer app.main_agent.pending_images.deinit(alloc);
    defer app.clearPendingImages(&app.main_agent);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.clipboard_read.loader = .{ .load = loadClipboardPngForTest };
    defer app.clipboard_read.deinit(alloc);
    const child = try addTestChildAgent(&app, "child-1");

    try sendTerminalBytes(&app, "hidden draft");
    app.input_runtime.edit_state.cursor = "hidden".len;
    try App.AgentsAppRuntime.show(&app, child);
    try sendTerminalBytes(&app, "visible draft");
    app.input_runtime.edit_state.cursor = 7;
    const visible_undo = app.input_runtime.edit_history.undo_stack.items.len;

    try std.testing.expectEqual(clipboard_read_mod.Start.started, try app.clipboard_read.start(alloc, &app.main_agent, .notice));
    try waitClipboardReadDoneForTest(&app.clipboard_read);
    try App.InputAppRuntime.collectClipboardImageFacts(&app);

    // The composer belongs to the agent on screen and is untouched.
    var visible_text: ["visible draft".len]u8 = undefined;
    const visible_len = app.input_runtime.edit_state.input.items.len;
    if (visible_len == visible_text.len) @memcpy(&visible_text, app.input_runtime.edit_state.input.items);
    const visible_cursor = app.input_runtime.edit_state.cursor;
    const visible_images = app.input_runtime.entities.image_tokens.items.len;
    const visible_undo_after = app.input_runtime.edit_history.undo_stack.items.len;
    // Main comes back before the checks, so a failed check never leaves the
    // subagent on screen for the cleanup, and its draft is the composer.
    try App.AgentsAppRuntime.show(&app, null);
    const input = &app.input_runtime;
    try std.testing.expectEqualStrings("hidden[Image #1] draft", input.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, "hidden[Image #1]".len), input.edit_state.cursor);
    try std.testing.expectEqual(@as(usize, 1), input.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, "hidden".len), input.entities.image_tokens.items[0].span.raw_start);
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.pending_images.items.len);
    try std.testing.expectEqual(visible_text.len, visible_len);
    try std.testing.expectEqualStrings("visible draft", &visible_text);
    try std.testing.expectEqual(@as(usize, 7), visible_cursor);
    try std.testing.expectEqual(@as(usize, 0), visible_images);
    try std.testing.expect(visible_undo > 0);
    try std.testing.expectEqual(visible_undo, visible_undo_after);
}

test "a hidden agent's draft lists take a Ctrl+V image as the same edit on screen does" {
    const alloc = std.testing.allocator;
    const Kind = enum { slash, copy, model };
    // What the draft's text and lists hold after the image lands.
    const Seen = struct {
        text: [64]u8 = undefined,
        text_len: usize = 0,
        slash_index: usize,
        copy_index: usize,
        copy_moved: bool,
        copy_snapshot_count: ?usize,
        model_highlight: [64]u8 = undefined,
        model_highlight_len: usize = 0,
        model_window_start: usize,
        effort_highlight: ?types.ReasoningEffort,

        fn of(app: *App) @This() {
            const lists = &app.input_runtime.picker.draft;
            var seen: @This() = .{
                .slash_index = lists.slash_completion_index,
                .copy_index = lists.copy_completion_index,
                .copy_moved = lists.copy_completion_moved,
                .copy_snapshot_count = lists.copy_snapshot_count,
                .model_window_start = lists.model_completion_window_start,
                .effort_highlight = lists.effort_highlight,
            };
            const text = app.input_runtime.edit_state.input.items;
            seen.text_len = text.len;
            @memcpy(seen.text[0..text.len], text);
            seen.model_highlight_len = lists.model_highlight.items.len;
            @memcpy(seen.model_highlight[0..lists.model_highlight.items.len], lists.model_highlight.items);
            return seen;
        }

        fn expectSame(want: *const @This(), got: *const @This()) !void {
            try std.testing.expectEqualStrings(want.text[0..want.text_len], got.text[0..got.text_len]);
            try std.testing.expectEqualStrings(want.model_highlight[0..want.model_highlight_len], got.model_highlight[0..got.model_highlight_len]);
            try std.testing.expectEqual(want.slash_index, got.slash_index);
            try std.testing.expectEqual(want.copy_index, got.copy_index);
            try std.testing.expectEqual(want.copy_moved, got.copy_moved);
            try std.testing.expectEqual(want.copy_snapshot_count, got.copy_snapshot_count);
            try std.testing.expectEqual(want.model_window_start, got.model_window_start);
            try std.testing.expectEqual(want.effort_highlight, got.effort_highlight);
        }
    };
    const Run = struct {
        // Main's draft holds the list's text and a moved highlight, and an
        // image lands at its cursor while main is on screen or hidden.
        fn paste(kind: Kind, hidden: bool) !Seen {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.main_agent.session_persistence.deinit(alloc);
            defer app.main_agent.pending_images.deinit(alloc);
            defer app.clearPendingImages(&app.main_agent);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            app.clipboard_read.loader = .{ .load = loadClipboardPngForTest };
            defer app.clipboard_read.deinit(alloc);
            const child = try addTestChildAgent(&app, "child-1");

            const picker = &app.input_runtime.picker;
            switch (kind) {
                .slash => try sendTerminalBytes(&app, "/h\x1b[B\x1b[B"),
                .copy => {
                    try sendTerminalBytes(&app, "/copy ");
                    picker.draft.copy_completion_index = 2;
                    picker.draft.copy_completion_moved = true;
                    picker.draft.copy_snapshot_count = 1;
                },
                .model => {
                    try sendTerminalBytes(&app, "/model ");
                    try picker.highlightModel(alloc, "openai/gpt-5-nano");
                    picker.draft.effort_highlight = .auto;
                    picker.draft.model_completion_window_start = 3;
                },
            }
            if (hidden) {
                try App.AgentsAppRuntime.show(&app, child);
                try sendTerminalBytes(&app, "child");
            }
            try std.testing.expectEqual(clipboard_read_mod.Start.started, try app.clipboard_read.start(alloc, &app.main_agent, .notice));
            try waitClipboardReadDoneForTest(&app.clipboard_read);
            try App.InputAppRuntime.collectClipboardImageFacts(&app);
            try std.testing.expect(app.clipboard_read.phase == .idle);
            try std.testing.expectEqual(@as(usize, 1), app.main_agent.pending_images.items.len);
            if (hidden) {
                // The composer on screen holds the subagent's own draft.
                try std.testing.expectEqualStrings("child", app.input_runtime.edit_state.input.items);
                try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
                try App.AgentsAppRuntime.show(&app, null);
                try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
            }
            return Seen.of(&app);
        }
    };
    for (std.enums.values(Kind)) |kind| {
        errdefer std.debug.print("kind={s}\n", .{@tagName(kind)});
        const on_screen = try Run.paste(kind, false);
        const hidden = try Run.paste(kind, true);
        try Seen.expectSame(&on_screen, &hidden);
    }
}

test "a $ skill list shows only for the draft of the agent on screen, through every kind of switch" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const child = try addTestChildAgent(&app, "child-1");
    const skills = [_]skill_runtime.Skill{.{
        .name = "demo",
        .description = "demo",
        .path = "/tmp/demo/SKILL.md",
        .source = .workspace_shared,
    }};
    app.skills.items = @constCast(&skills);
    defer app.skills.items = &.{};
    const menu = &app.skills.menu;
    const Shown = struct {
        active: bool,
        start: ?usize,
        fn of(m: *const skill_runtime.SkillMenu) @This() {
            return .{ .active = m.active, .start = if (m.active) if (m.target) |t| t.start else null else null };
        }
    };

    // Main's `$` word opens the list on it.
    try sendTerminalBytes(&app, "use $de");
    try std.testing.expectEqual(Shown{ .active = true, .start = 4 }, Shown.of(menu));

    // A switch, as the wait card's "Open <name>'s screen" makes, to a
    // subagent whose draft is empty: no list. Its own `$` word opens its own.
    try runtime.show(&app, child);
    const child_empty = Shown.of(menu);
    try sendTerminalBytes(&app, "$de");
    const child_typed = Shown.of(menu);

    // The agent list previews main and Enter keeps it: main's own list on
    // its own word, which the subagent's list never replaced.
    try app.openAgentsMenu();
    _ = try runtime.moveMenu(&app, -1, 10);
    const previewing_main = Shown.of(menu);
    errdefer std.debug.print("child_empty={any} child_typed={any} previewing_main={any}\n", .{ child_empty, child_typed, previewing_main });
    try std.testing.expect(runtime.closeMenu(&app));
    try std.testing.expect(app.agent_on_screen == null);
    try std.testing.expectEqual(Shown{ .active = false, .start = null }, child_empty);
    try std.testing.expectEqual(Shown{ .active = true, .start = 0 }, child_typed);
    try std.testing.expectEqual(Shown{ .active = false, .start = null }, previewing_main);
    try std.testing.expectEqualStrings("use $de", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(Shown{ .active = true, .start = 4 }, Shown.of(menu));

    // Esc hides main's list. The subagent still shows its own, and main's
    // stays hidden when main comes back, until main's next edit.
    try sendTerminalBytes(&app, "\x1b[27u");
    try std.testing.expect(!menu.active);
    try runtime.show(&app, child);
    const child_again = Shown.of(menu);
    try runtime.show(&app, null);
    try std.testing.expectEqual(Shown{ .active = true, .start = 0 }, child_again);
    try std.testing.expect(!menu.active);
    try sendTerminalBytes(&app, "m");
    try std.testing.expectEqual(Shown{ .active = true, .start = 4 }, Shown.of(menu));
}

test "a $ skill list Esc or a recall hid stays hidden after the agent list gives the draft back" {
    const alloc = std.testing.allocator;
    const Hide = enum { escape, history_recall };
    for (std.enums.values(Hide)) |hide| {
        for ([_]bool{ false, true }) |preview| {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            const runtime = App.AgentsAppRuntime;
            _ = try addTestChildAgent(&app, "child-1");
            const skills = [_]skill_runtime.Skill{.{
                .name = "demo",
                .description = "demo",
                .path = "/tmp/demo/SKILL.md",
                .source = .workspace_shared,
            }};
            app.skills.items = @constCast(&skills);
            defer app.skills.items = &.{};
            const input = &app.input_runtime;
            switch (hide) {
                .escape => {
                    try sendTerminalBytes(&app, "use $de");
                    try std.testing.expect(app.skills.menu.active);
                    try sendTerminalBytes(&app, "\x1b[27u");
                },
                .history_recall => {
                    try input.textReplacementState().replace(alloc, "use $de");
                    input.picker.resetInlinePickerForHistoryRecall(&input.edit_state);
                },
            }
            try std.testing.expect(!app.skills.menu.active);

            try app.openAgentsMenu();
            if (preview) {
                // The list shows the subagent, then main again.
                try std.testing.expect(try runtime.moveMenu(&app, 1, 10));
                try std.testing.expect(try runtime.moveMenu(&app, -1, 10));
            }
            try std.testing.expect(runtime.closeMenu(&app));

            errdefer std.debug.print("hide={t} preview={}\n", .{ hide, preview });
            try std.testing.expect(app.agent_on_screen == null);
            try std.testing.expectEqualStrings("use $de", input.edit_state.input.items);
            try std.testing.expect(!app.skills.menu.active);
            // Main's next edit shows its list again.
            try sendTerminalBytes(&app, "m");
            try std.testing.expect(app.skills.menu.active);
        }
    }
}

test "the tick visits only the child agents with work waiting" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const idle = try addTestChildAgent(&app, "idle");
    const busy = try addTestChildAgent(&app, "busy");
    try busy.agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });

    const Visits = struct {
        seen: std.ArrayList(*agents.Agent) = .empty,
        fn record(self: *@This(), a: *App, agent: *agents.Agent) anyerror!void {
            try self.seen.append(a.alloc, agent);
            var events = agent.worker.takeEvents();
            defer {
                for (events.items) |event| worker_runtime.freeWorkerEvent(a.alloc, event);
                events.deinit(a.alloc);
            }
        }
    };
    var visits: Visits = .{};
    defer visits.seen.deinit(alloc);
    try App.AgentsAppRuntime.tickChildren(&app, &visits, Visits.record);

    try std.testing.expectEqual(@as(usize, 1), visits.seen.items.len);
    try std.testing.expect(visits.seen.items[0] == &busy.agent);
    try std.testing.expect(!idle.agent.worker.hasPendingEvents());
    try std.testing.expect(!busy.agent.worker.hasPendingEvents());
    try std.testing.expect(app.screenAgent() == &app.main_agent);
}

test "the tick leaves hidden agents' work for a later pass while a scrollback handoff is pending" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const on_screen = try addTestChildAgent(&app, "on-screen");
    const hidden = try addTestChildAgent(&app, "hidden");
    try App.AgentsAppRuntime.show(&app, on_screen);
    for ([_]*agents.Agent{ &app.main_agent, &hidden.agent }) |agent| {
        try agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });
    }

    const Visits = struct {
        seen: std.ArrayList(*agents.Agent) = .empty,
        fn record(self: *@This(), a: *App, agent: *agents.Agent) anyerror!void {
            try self.seen.append(a.alloc, agent);
            var events = agent.worker.takeEvents();
            defer {
                for (events.items) |event| worker_runtime.freeWorkerEvent(a.alloc, event);
                events.deinit(a.alloc);
            }
        }
    };
    var visits: Visits = .{};
    defer visits.seen.deinit(alloc);

    // Swapping a hidden transcript in now would trip swapSlot's handoff
    // assertion.
    app.shell.pending_session_scrollback_handoff = .{ .remaining_rows = 1, .total_rows = 2, .terminal_cols = 80, .terminal_rows = 24 };
    try App.AgentsAppRuntime.tickChildren(&app, &visits, Visits.record);
    try std.testing.expectEqual(@as(usize, 0), visits.seen.items.len);
    try std.testing.expect(app.main_agent.worker.hasPendingEvents());
    try std.testing.expect(hidden.agent.worker.hasPendingEvents());
    try std.testing.expect(app.screenAgent() == &on_screen.agent);

    // Once the handoff's rows are written, the next pass handles the work.
    app.shell.pending_session_scrollback_handoff = null;
    try App.AgentsAppRuntime.tickChildren(&app, &visits, Visits.record);
    try std.testing.expectEqual(@as(usize, 2), visits.seen.items.len);
    try std.testing.expect(visits.seen.items[0] == &app.main_agent);
    try std.testing.expect(visits.seen.items[1] == &hidden.agent);
    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
    try std.testing.expect(!hidden.agent.worker.hasPendingEvents());
    try std.testing.expect(app.screenAgent() == &on_screen.agent);
}

test "a hidden agent's finished turn is committed at drain once a scrollback handoff ends, releasing held mail under the sign-in key entry" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const on_screen = try addTestChildAgent(&app, "on-screen");
    const hidden = try addTestChildAgent(&app, "hidden");
    try App.AgentsAppRuntime.show(&app, on_screen);

    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };
    const worker = &hidden.agent.worker;
    // `deinitChildren` leaves a worker to its owner. Its queue is allocated
    // with `c_allocator`, as `postAgentMessage` allocates it, and the turn the
    // drain commits lands in the agent's session and names its title.
    const gpa = std.heap.c_allocator;
    defer worker.deinit(gpa);
    defer hidden.agent.session_persistence.deinit(alloc);
    defer hidden.agent.session.deinit(alloc);
    defer hidden.agent.session_title.deinit(alloc);
    worker.enableCommitGate();
    worker.worker_processing = true;
    worker.active_turn_id = 9;
    worker.direct_steering_closed = true;
    try worker.pushEvent(gpa, .{ .assistant_presentation = .{ .text = @constCast("still showing") } });
    try worker.pushEvent(gpa, .{ .finish_prompt = &.{ .turn = turn } });
    try worker.postMail(gpa, .{
        .author = .child,
        .prompt = try gpa.dupe(u8, "a report"),
        .images = &.{},
        .model = try gpa.dupe(u8, "test-model"),
        .api_key = try gpa.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = try gpa.alloc(types.HistoryTurn, 0),
        .grants = try gpa.alloc(types.PermissionGrant, 0),
    });
    worker.finishProcessing();
    app.auth.picker_active = true;
    app.auth.picker_stage = .api_key;
    defer app.auth.picker_active = false;
    try std.testing.expect(app.auth.apiKeyEntryActive());
    try std.testing.expect(worker.commitGateWaitsForCommit());

    // While the handoff is pending the tick skips the hidden agent: nothing is
    // drained, so the report stays held and no hidden transcript touches screen.
    app.shell.pending_session_scrollback_handoff = .{ .remaining_rows = 1, .total_rows = 2, .terminal_cols = 80, .terminal_rows = 24 };
    for (0..3) |_| try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);
    try std.testing.expectEqual(@as(u32, 1), worker.unacknowledged_finishes);
    try std.testing.expect(worker.commitGateWaitsForCommit());
    try std.testing.expect(app.screenAgent() == &on_screen.agent);

    // Once the handoff ends, draining commits the turn and releases the held
    // report immediately while sign-in key entry keeps presentation paused.
    app.shell.pending_session_scrollback_handoff = null;
    try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);
    try std.testing.expect(hidden.screen.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(u32, 0), worker.unacknowledged_finishes);
    try std.testing.expect(!worker.commitGateWaitsForCommit());
    try std.testing.expect(app.screenAgent() == &on_screen.agent);
    const work = (try worker.tryTakeNextWork(gpa)) orelse return error.TestExpectedReportToStart;
    defer worker_runtime.freeWorkItem(gpa, work);
    try std.testing.expectEqualStrings("a report", work.prompt.prompt);
}

test "a run handed to a hidden agent waits while a scrollback handoff is pending" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    // The hand-off list uses the C allocator, as the slot threads do.
    defer app.child_handoffs.posts.clearAndFree(std.heap.c_allocator);
    const child = try addTestChildAgent(&app, "child-1");

    // Taking the run reads only the turn's child id and name.
    var turn: subagent_execution.TurnContext = undefined;
    turn.child_id = child.id;
    turn.child_name = null;
    turn.begin_context = null;
    turn.begin_fn = null;
    turn.named_fn = null;
    turn.taken_fn = null;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var post: app_agents_runtime.Post = .{ .turn = &turn, .run = try testChildRun(alloc, &resolver, false, null) };
    // A held run stays the post's own.
    defer if (post.run) |*run| run.deinit(alloc);
    try app.child_handoffs.posts.append(std.heap.c_allocator, &post);

    app.shell.pending_session_scrollback_handoff = .{ .remaining_rows = 1, .total_rows = 2, .terminal_cols = 80, .terminal_rows = 24 };
    defer app.shell.pending_session_scrollback_handoff = null;
    App.AgentsAppRuntime.takePosts(&app);

    try std.testing.expectEqual(app_agents_runtime.Post.State.posted, post.state.load(.acquire));
    try std.testing.expect(post.held);
    try std.testing.expectEqual(@as(usize, 1), app.child_handoffs.posts.items.len);
    try std.testing.expect(app.child_handoffs.posts.items[0] == &post);
    try std.testing.expect(child.agent.child_run == null);
    try std.testing.expect(app.screenAgent() == &app.main_agent);
}

/// A scrollback handoff that still has rows to write, for tests.
const test_pending_handoff: @FieldType(TranscriptRuntime, "pending_session_scrollback_handoff") = .{
    .remaining_rows = 1,
    .total_rows = 2,
    .terminal_cols = 80,
    .terminal_rows = 24,
};

/// Records each agent the tick visits and the assistant text of every event
/// it takes, in order. Events live in the C allocator, as the worker's own
/// teardown frees what is left in its queue with it.
const HiddenWorkVisits = struct {
    seen: std.ArrayList(*agents.Agent) = .empty,
    texts: std.ArrayList([]u8) = .empty,

    fn record(self: *HiddenWorkVisits, a: *App, agent: *agents.Agent) anyerror!void {
        try self.seen.append(a.alloc, agent);
        var events = agent.worker.takeEvents();
        defer {
            for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            events.deinit(std.heap.c_allocator);
        }
        for (events.items) |event| switch (event) {
            .assistant_presentation => |presentation| {
                const text = try a.alloc.dupe(u8, presentation.text);
                errdefer a.alloc.free(text);
                try self.texts.append(a.alloc, text);
            },
            else => {},
        };
    }

    fn deinit(self: *HiddenWorkVisits, alloc: Allocator) void {
        for (self.texts.items) |text| alloc.free(text);
        self.texts.deinit(alloc);
        self.seen.deinit(alloc);
    }
};

fn pushTestText(agent: *agents.Agent, comptime fmt: []const u8, args: anytype) !void {
    var buf: [64]u8 = undefined;
    const text = try std.mem.print(&buf, fmt, args);
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = text } });
}

test "hidden work held over a thousand passes is all handled once the handoff ends, in order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "hidden-tick.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "host");

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const hidden = try addTestChildAgent(&app, "hidden");
    var visits: HiddenWorkVisits = .{};
    defer visits.deinit(alloc);

    const passes = 1000;
    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;
    for (0..passes) |pass| {
        try pushTestText(&hidden.agent, "event-{d}", .{pass});
        try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    }
    try std.testing.expectEqual(@as(usize, 0), visits.seen.items.len);
    try std.testing.expect(hidden.agent.worker.hasPendingEvents());

    app.shell.pending_session_scrollback_handoff = null;
    try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, 1), visits.seen.items.len);
    try std.testing.expect(visits.seen.items[0] == &hidden.agent);
    try std.testing.expectEqual(@as(usize, passes), visits.texts.items.len);
    var want: [64]u8 = undefined;
    for (visits.texts.items, 0..) |text, index| {
        try std.testing.expectEqualStrings(try std.mem.print(&want, "event-{d}", .{index}), text);
    }
    try std.testing.expect(!hidden.agent.worker.hasPendingEvents());

    // One line for each pass that held work, and none once it ran.
    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, passes), std.mem.count(u8, trace, "event=hidden_tick_deferred"));
    try std.testing.expectEqual(@as(usize, passes), std.mem.count(u8, trace, "reason=scrollback_handoff_pending agents=1"));
}

test "a hidden prompt held back by a pending scrollback handoff says so in the trace, as hidden work does" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "hidden-prompt.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "host");

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const hidden = try addTestChildAgent(&app, "hidden");
    hidden.agent.submission.pending = .{ .draft = .{ .turn_id = 1, .prompt = &.{}, .images = &.{}, .skill_display_spans = &.{} } };
    defer hidden.agent.submission.pending = null;
    var visits: HiddenWorkVisits = .{};
    defer visits.deinit(alloc);

    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, &visits, HiddenWorkVisits.record);
    app.shell.pending_session_scrollback_handoff = null;
    try std.testing.expectEqual(@as(usize, 0), visits.seen.items.len);
    try App.AgentsAppRuntime.visitHiddenWaitingPrompts(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, 1), visits.seen.items.len);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=hidden_tick_deferred"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "reason=scrollback_handoff_pending agents=1"));
}

test "main and every hidden subagent wait during a pending handoff and are each handled once after it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);

    const count = 64;
    var hidden: [count]*app_agents_runtime.ChildAgent = undefined;
    var name: [32]u8 = undefined;
    for (&hidden, 0..) |*slot, index| slot.* = try addTestChildAgent(&app, try std.mem.print(&name, "hidden-{d}", .{index}));
    const on_screen = try addTestChildAgent(&app, "on-screen");
    try App.AgentsAppRuntime.show(&app, on_screen);
    try pushTestText(&app.main_agent, "main", .{});
    for (hidden, 0..) |child, index| {
        for (0..3) |part| try pushTestText(&child.agent, "hidden-{d}-{d}", .{ index, part });
    }

    var visits: HiddenWorkVisits = .{};
    defer visits.deinit(alloc);
    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;
    for (0..10) |_| try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, 0), visits.seen.items.len);
    try std.testing.expect(app.screenAgent() == &on_screen.agent);

    app.shell.pending_session_scrollback_handoff = null;
    try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, count + 1), visits.seen.items.len);
    try std.testing.expect(visits.seen.items[0] == &app.main_agent);
    for (hidden, 1..) |child, index| try std.testing.expect(visits.seen.items[index] == &child.agent);
    try std.testing.expectEqual(@as(usize, 1 + count * 3), visits.texts.items.len);
    try std.testing.expectEqualStrings("main", visits.texts.items[0]);
    try std.testing.expectEqualStrings("hidden-0-0", visits.texts.items[1]);
    try std.testing.expectEqualStrings("hidden-63-2", visits.texts.items[count * 3]);
    try std.testing.expect(!app.main_agent.worker.hasPendingEvents());
    for (hidden) |child| try std.testing.expect(!child.agent.worker.hasPendingEvents());
    try std.testing.expect(app.screenAgent() == &on_screen.agent);
}

test "hidden work held by a handoff runs once a resize cancels the handoff" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "old session retained\n", true);
    app.shell.has_committed_frame = true;
    const hidden = try addTestChildAgent(&app, "hidden");
    try pushTestText(&hidden.agent, "held", .{});

    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    var visits: HiddenWorkVisits = .{};
    defer visits.deinit(alloc);
    try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, 0), visits.seen.items.len);

    app.shell.layout.cols = 78;
    app.shell.render_requests.observeResizeSignal(100, 100);
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(!app.shell.sessionScrollbackHandoffPending());
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy == null);

    try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, 1), visits.seen.items.len);
    try std.testing.expectEqual(@as(usize, 1), visits.texts.items.len);
    try std.testing.expectEqualStrings("held", visits.texts.items[0]);
}

test "a thousand handoffs that come and go lose no hidden work and run none of it early" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const hidden = try addTestChildAgent(&app, "hidden");
    var visits: HiddenWorkVisits = .{};
    defer visits.deinit(alloc);
    defer app.shell.pending_session_scrollback_handoff = null;

    const cycles = 1000;
    for (0..cycles) |cycle| {
        try pushTestText(&hidden.agent, "cycle-{d}", .{cycle});
        app.shell.pending_session_scrollback_handoff = test_pending_handoff;
        try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
        try std.testing.expectEqual(cycle, visits.seen.items.len);
        app.shell.pending_session_scrollback_handoff = null;
        try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
        try std.testing.expectEqual(cycle + 1, visits.seen.items.len);
    }
    try std.testing.expectEqual(@as(usize, cycles), visits.texts.items.len);
    var want: [64]u8 = undefined;
    for (visits.texts.items, 0..) |text, index| {
        try std.testing.expectEqualStrings(try std.mem.print(&want, "cycle-{d}", .{index}), text);
    }
}

test "runs handed to hidden agents during a pending handoff stay held in their order" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.child_handoffs.posts.clearAndFree(std.heap.c_allocator);
    const first = try addTestChildAgent(&app, "first");
    const second = try addTestChildAgent(&app, "second");
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;

    var turns: [2]subagent_execution.TurnContext = undefined;
    turns[0].child_id = first.id;
    turns[1].child_id = second.id;
    for (&turns) |*turn| {
        turn.child_name = null;
        turn.begin_context = null;
        turn.begin_fn = null;
        turn.named_fn = null;
        turn.taken_fn = null;
    }
    var posts: [2]app_agents_runtime.Post = undefined;
    var made: usize = 0;
    defer for (posts[0..made]) |*post| if (post.run) |*run| run.deinit(alloc);
    for (&posts, &turns) |*post, *turn| {
        post.* = .{ .turn = turn, .run = try testChildRun(alloc, &resolver, false, null) };
        made += 1;
        try app.child_handoffs.posts.append(std.heap.c_allocator, post);
    }

    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;
    for (0..100) |_| App.AgentsAppRuntime.takePosts(&app);

    try std.testing.expectEqual(@as(usize, 2), app.child_handoffs.posts.items.len);
    try std.testing.expect(app.child_handoffs.posts.items[0] == &posts[0]);
    try std.testing.expect(app.child_handoffs.posts.items[1] == &posts[1]);
    for (&posts) |*post| {
        try std.testing.expect(post.held);
        try std.testing.expectEqual(app_agents_runtime.Post.State.posted, post.state.load(.acquire));
    }
    try std.testing.expect(first.agent.child_run == null);
    try std.testing.expect(second.agent.child_run == null);
}

/// Runs the main loop's pass over the hand-offs until `posts` are all on
/// the list (`all_queued`) or none is (`all_withdrawn`), waking on the
/// list's own signal (`Handoffs.changed`), at most `test_wait_limit`.
/// Returns how many of `posts` it saw on the list, under the list's lock,
/// so the test checks the state the wait ended on.
fn waitForHandoffs(app: *App, posts: []app_agents_runtime.Post, want: enum { all_queued, all_withdrawn }) !usize {
    const io = io_mod.getIo();
    const deadline = subagent_tool_host.test_wait_limit.toDeadline(io);
    while (true) {
        App.AgentsAppRuntime.takePosts(app);
        app.child_handoffs.mutex.lockUncancelable(io);
        defer app.child_handoffs.mutex.unlock(io);
        var queued: usize = 0;
        for (posts) |*post| {
            for (app.child_handoffs.posts.items) |item| {
                if (item == post) queued += 1;
            }
        }
        switch (want) {
            .all_queued => if (queued == posts.len) return queued,
            .all_withdrawn => if (queued == 0) return queued,
        }
        app.child_handoffs.changed.waitTimeout(io, &app.child_handoffs.mutex, deadline) catch return switch (want) {
            .all_queued => error.PostsNeverAllQueued,
            .all_withdrawn => error.PostsNeverAllWithdrawn,
        };
    }
}

test "slot threads that cancel runs held by a pending handoff get them back" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.child_handoffs.posts.clearAndFree(std.heap.c_allocator);
    const count = 8;
    var children: [count]*app_agents_runtime.ChildAgent = undefined;
    var name: [32]u8 = undefined;
    for (&children, 0..) |*slot, index| slot.* = try addTestChildAgent(&app, try std.mem.print(&name, "child-{d}", .{index}));
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;

    const Poster = struct {
        fn run(handoffs: *app_agents_runtime.Handoffs, post: *app_agents_runtime.Post, cancel: *std.atomic.Value(bool), result: *?anyerror) void {
            app_agents_runtime.postAndWait(handoffs, post, cancel) catch |err| {
                result.* = err;
                return;
            };
            result.* = null;
        }
    };

    for (0..100) |_| {
        var turns: [count]subagent_execution.TurnContext = undefined;
        var posts: [count]app_agents_runtime.Post = undefined;
        var cancels: [count]std.atomic.Value(bool) = undefined;
        var results: [count]?anyerror = undefined;
        var threads: [count]std.Thread = undefined;
        var made: usize = 0;
        defer for (posts[0..made]) |*post| if (post.run) |*run| run.deinit(alloc);
        for (0..count) |index| {
            turns[index].child_id = children[index].id;
            turns[index].child_name = null;
            turns[index].begin_context = null;
            turns[index].begin_fn = null;
            turns[index].named_fn = null;
            turns[index].taken_fn = null;
            posts[index] = .{ .turn = &turns[index], .run = try testChildRun(alloc, &resolver, false, null) };
            made += 1;
            cancels[index] = .init(false);
            results[index] = error.TestNotFinished;
        }
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        // A check that fails cancels every post first, so each thread
        // withdraws its own and the joins above end.
        errdefer for (&cancels) |*cancel| cancel.store(true, .seq_cst);
        for (0..count) |index| {
            threads[index] = try std.Thread.spawn(.{}, Poster.run, .{ &app.child_handoffs, &posts[index], &cancels[index], &results[index] });
            started += 1;
        }
        // The loop holds the runs while the threads post them.
        try std.testing.expectEqual(posts.len, try waitForHandoffs(&app, &posts, .all_queued));
        for (&cancels) |*cancel| cancel.store(true, .seq_cst);
        // The loop keeps holding runs while each thread withdraws its own.
        try std.testing.expectEqual(@as(usize, 0), try waitForHandoffs(&app, &posts, .all_withdrawn));
        for (threads[0..started]) |thread| thread.join();
        started = 0;
        for (results) |result| try std.testing.expectEqual(@as(?anyerror, error.Cancelled), result);
        for (children) |child| try std.testing.expect(child.agent.child_run == null);
        try std.testing.expectEqual(@as(usize, 0), app.child_handoffs.posts.items.len);
    }
}

test "a hosted run whose stop came first is refused when the main loop would start it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "hosted-refused.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "host");

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.child_handoffs.posts.clearAndFree(std.heap.c_allocator);
    const child = try addTestChildAgent(&app, "child-0");
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const Refused = struct {
        fn begin(_: *anyopaque) bool {
            return false;
        }
    };
    var marker: u8 = 0;
    var turn: subagent_execution.TurnContext = undefined;
    turn.child_id = child.id;
    turn.child_name = null;
    turn.child_purpose = null;
    turn.begin_context = &marker;
    turn.begin_fn = Refused.begin;
    turn.named_fn = null;
    turn.taken_fn = null;
    var post = app_agents_runtime.Post{ .turn = &turn, .run = try testChildRun(alloc, &resolver, false, null) };
    defer if (post.run) |*unsent| unsent.deinit(alloc);
    {
        app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
        defer app.child_handoffs.mutex.unlock(io_mod.getIo());
        try app.child_handoffs.posts.append(std.heap.c_allocator, &post);
    }
    App.AgentsAppRuntime.takePosts(&app);
    try std.testing.expectEqual(app_agents_runtime.Post.State.closed, post.state.load(.acquire));
    try std.testing.expect(child.agent.child_run == null);
    try std.testing.expect(post.run != null);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "child run refused") != null);
}

test "a handoff that gives way before it pushed any row only redraws" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "old session retained\n", true);
    app.shell.has_committed_frame = true;

    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    defer app.main_agent.session_persistence.pending_live_session_policy = null;
    defer app.main_agent.session_persistence.pending_live_session_wait = null;
    app.shell.pending_session_scrollback_handoff = .{ .remaining_rows = 2, .total_rows = 2, .terminal_cols = 80, .terminal_rows = 24 };
    defer app.shell.pending_session_scrollback_handoff = null;
    app.screenAgent().worker.worker_processing = true;
    defer app.screenAgent().worker.worker_processing = false;

    try std.testing.expect(!app.shell.terminal_reset_pending);
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    try std.testing.expect(!app.shell.sessionScrollbackHandoffPending());
    try std.testing.expect(!app.shell.terminal_reset_pending);
}

test "a subagent its parent closes during a pending handoff is dropped once the handoff ends" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const closed = try addTestChildAgent(&app, "closed");
    try App.AgentsAppRuntime.show(&app, closed);

    // The hidden parent's `close` runs on its own worker thread and leaves
    // the id with its host. Only the fields that path reads are set.
    var parent_host: subagent_tool_host.Runtime = undefined;
    parent_host.alloc = alloc;
    parent_host.admission_mutex = .init;
    parent_host.closed_unseen = .empty;
    parent_host.closed_waiting = .init(false);
    defer {
        for (parent_host.closed_unseen.items) |id| alloc.free(id);
        parent_host.closed_unseen.deinit(alloc);
    }
    try parent_host.closed_unseen.append(alloc, try alloc.dupe(u8, closed.id));
    parent_host.closed_waiting.store(true, .release);
    app.main_agent.session_persistence.subagent_host = &parent_host;
    defer app.main_agent.session_persistence.subagent_host = null;

    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;
    for (0..10) |_| try std.testing.expect(!try App.AgentsAppRuntime.dropClosedSubagents(&app));
    try std.testing.expect(parent_host.hasClosed());
    try std.testing.expectEqual(@as(usize, 1), app.child_agents.items.len);
    try std.testing.expect(app.screenAgent() == &closed.agent);

    app.shell.pending_session_scrollback_handoff = null;
    try std.testing.expect(try App.AgentsAppRuntime.dropClosedSubagents(&app));
    try std.testing.expect(!parent_host.hasClosed());
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
    try std.testing.expect(app.screenAgent() == &app.main_agent);
}

test "quitting while a scrollback handoff is pending closes every agent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const on_screen = try addTestChildAgent(&app, "on-screen");
    const hidden = try addTestChildAgent(&app, "hidden");
    try App.AgentsAppRuntime.show(&app, on_screen);
    try pushTestText(&hidden.agent, "unhandled", .{});

    // A closed terminal fails the handoff's write and then ends the loop.
    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;
    App.AgentsAppRuntime.stopChildren(&app, .cooperative);
    App.AgentsAppRuntime.shutdownChildren(&app);

    try std.testing.expect(!app.shell.sessionScrollbackHandoffPending());
    try std.testing.expect(app.screenAgent() == &app.main_agent);
}

test "a turn that starts on screen during a pending handoff lets the hidden agents run" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{
        .alloc = alloc,
        .shell = .{ .stdout_file = sink, .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 21,
            .divider_top_row = 22,
            .input_row = 23,
            .divider_bottom_row = 24,
            .hint_row = 22,
        } },
    };
    defer app.deinit();
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    try app.shell.writeTranscript(alloc, &app.metrics, "old session retained\n", true);
    app.shell.has_committed_frame = true;
    const hidden = try addTestChildAgent(&app, "hidden");
    try pushTestText(&hidden.agent, "waited on", .{});

    // A subagent's report starts a turn on the idle agent on screen while
    // its session change still has rows to hand off.
    app.main_agent.session_persistence.pending_live_session_policy = .carry_forward;
    defer app.main_agent.session_persistence.pending_live_session_policy = null;
    app.main_agent.session_persistence.pending_live_session_wait = .{ .geometry = @import("core/mcp/operation_control.zig").monotonicMillis(io_mod.getIo()) };
    defer app.main_agent.session_persistence.pending_live_session_wait = null;
    app.shell.pending_session_scrollback_handoff = test_pending_handoff;
    defer app.shell.pending_session_scrollback_handoff = null;
    app.screenAgent().worker.worker_processing = true;
    defer app.screenAgent().worker.worker_processing = false;

    try std.testing.expect(!app.shell.terminal_reset_pending);
    try app_session_runtime.Runtime(App).settlePendingLiveSessionTransition(&app, (&app).screenAgent());
    // The session change still waits for the turn.
    try std.testing.expect(app.main_agent.session_persistence.pending_live_session_policy != null);
    try std.testing.expect(!app.shell.sessionScrollbackHandoffPending());
    // Its frame had pushed a row into scrollback, so the terminal is cleared
    // and printed again, and the next handoff does not push that row twice.
    try std.testing.expect(app.shell.terminal_reset_pending);

    var visits: HiddenWorkVisits = .{};
    defer visits.deinit(alloc);
    try App.AgentsAppRuntime.tickChildren(&app, &visits, HiddenWorkVisits.record);
    try std.testing.expectEqual(@as(usize, 1), visits.seen.items.len);
    try std.testing.expectEqualStrings("waited on", visits.texts.items[0]);
}

test "the agent list previews each agent by switching, keeps every draft where it was typed, Up on the first row closes it, and Esc goes back" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const menu = &app.instances.agents_menu;
    const first = try addTestChildAgent(&app, "first");
    const second = try addTestChildAgent(&app, "second");
    first.name = try alloc.dupe(u8, "reviewer");
    try app.shell.notebook.transcript.appendSlice(alloc, "main text\n");
    try first.screen.transcript.notebook.transcript.appendSlice(alloc, "first text\n");
    try app.input_runtime.edit_state.setText(alloc, "main draft");

    // The list opens on main; ↓ previews the first subagent on its own
    // screen, and main's draft waits with main. The composer stays the
    // list's search box, with the subagent's own empty draft set aside.
    try runtime.openMenu(&app);
    try std.testing.expect(runtime.menuActive(&app));
    try std.testing.expectEqual(@as(usize, 0), menu.selected);
    try std.testing.expect(try runtime.moveMenu(&app, 1, 10));
    try std.testing.expectEqual(@as(usize, 1), menu.selected);
    try std.testing.expect(app.agent_on_screen == first);
    try std.testing.expect(app.screenAgent() == &first.agent);
    try std.testing.expectEqualStrings("first text\n", app.shell.notebook.transcript.items);
    try std.testing.expectEqualStrings("main text\n", app.main_screen.transcript.notebook.transcript.items);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("", menu.draft.?.edit.input.items);
    try std.testing.expectEqualStrings("main draft", app.main_screen.draft.edit.input.items);

    // On to the last row, which stays put past the end.
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expect(app.agent_on_screen == second);
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expectEqual(@as(usize, 2), menu.selected);
    try std.testing.expect(app.agent_on_screen == second);

    // Esc goes back to main, with its draft.
    try std.testing.expect(try runtime.backMenu(&app));
    try std.testing.expect(!runtime.menuActive(&app));
    try std.testing.expect(app.agent_on_screen == null);
    try std.testing.expectEqualStrings("main text\n", app.shell.notebook.transcript.items);
    try std.testing.expectEqualStrings("main draft", app.input_runtime.edit_state.input.items);

    // Up on main's row, the first, has nothing above it: the list closes,
    // and main stays.
    try runtime.openMenu(&app);
    try std.testing.expect(try runtime.moveMenu(&app, -1, 10));
    try std.testing.expect(!runtime.menuActive(&app));
    try std.testing.expect(app.agent_on_screen == null);

    // Enter keeps the agent shown; main's draft stays with main.
    try runtime.openMenu(&app);
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expect(try runtime.submitMenu(&app));
    try std.testing.expect(!runtime.menuActive(&app));
    try std.testing.expect(app.agent_on_screen == first);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("main draft", app.main_screen.draft.edit.input.items);

    // The list opens on the subagent on screen. A draft typed on it stays
    // with it while ↑ previews main, which sets main's draft aside, and
    // when Enter keeps main, which gives main its draft back.
    try app.input_runtime.edit_state.setText(alloc, "first draft");
    try runtime.openMenu(&app);
    try std.testing.expectEqual(@as(usize, 1), menu.selected);
    _ = try runtime.moveMenu(&app, -1, 10);
    try std.testing.expect(app.agent_on_screen == null);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("main draft", menu.draft.?.edit.input.items);
    try std.testing.expectEqualStrings("first draft", first.screen.draft.edit.input.items);
    _ = try runtime.submitMenu(&app);
    try std.testing.expect(app.agent_on_screen == null);
    try std.testing.expectEqualStrings("main draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("reviewer", first.displayName());
    try std.testing.expectEqualStrings("second", second.displayName());
}

test "terminal clipboard paste event closes the agents menu and pastes into composer" {
    const alloc = std.testing.allocator;
    var write_buf: [512]u8 = undefined;
    var write_sink: std.Io.Writer = .fixed(&write_buf);
    var app = App{ .alloc = alloc };
    app.terminal.test_write_sink = &write_sink;
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.terminal_input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);

    _ = try addTestChildAgent(&app, "reviewer");
    try app.input_runtime.edit_state.setText(alloc, "draft");
    app.input_runtime.edit_state.cursor = 5;
    try app.openAgentsMenu();
    try app.input_runtime.edit_state.setText(alloc, "search");
    try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));

    const deliver = deliverTestClipboardPacket;
    deliver(&app, "type=read:status=OK:pw=c2VjcmV0MTIz");
    deliver(&app, "type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbg==");
    deliver(&app, "type=read:status=DONE");
    try App.TerminalClipboardAppRuntime.collectFacts(&app);

    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expectEqualStrings("draft", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        write_sink.buffered(),
    );

    deliver(&app, "type=read:status=OK");
    deliver(&app, "type=read:status=DATA:mime=dGV4dC9wbGFpbg==;IQ==");
    deliver(&app, "type=read:status=DONE");
    try App.TerminalClipboardAppRuntime.collectFacts(&app);

    try std.testing.expectEqualStrings("draft!", app.input_runtime.edit_state.input.items);
}

/// Hands `app` one clipboard packet from the terminal: `body` and its end,
/// `ESC \`.
fn deliverTestClipboardPacket(app: *App, body: []const u8) void {
    const reader = &app.terminal_input_runtime.terminal_clipboard_reader;
    reader.beginPacket(app.alloc, 10);
    for (body) |byte| _ = reader.feedOwnedByte(app.alloc, byte, 10);
    for ("\x1b\\") |byte| _ = reader.feedOwnedByte(app.alloc, byte, 10);
}

/// The terminal's paste event with only text on its clipboard, then, once
/// fx asks for it, the text `pasted_b64`.
fn deliverTestPasteEvent(app: *App, pasted_b64: []const u8) !void {
    deliverTestClipboardPacket(app, "type=read:status=OK:pw=c2VjcmV0MTIz");
    deliverTestClipboardPacket(app, "type=read:status=DATA:mime=Lg==;dGV4dC9wbGFpbg==");
    deliverTestClipboardPacket(app, "type=read:status=DONE");
    try App.TerminalClipboardAppRuntime.collectFacts(app);
    if (!app.terminal_input_runtime.terminal_clipboard_reader.pending()) return;
    deliverTestClipboardPacket(app, "type=read:status=OK");
    var data_buf: [128]u8 = undefined;
    var data: std.Io.Writer = .fixed(&data_buf);
    try data.print("type=read:status=DATA:mime=dGV4dC9wbGFpbg==;{s}", .{pasted_b64});
    deliverTestClipboardPacket(app, data.buffered());
    deliverTestClipboardPacket(app, "type=read:status=DONE");
    try App.TerminalClipboardAppRuntime.collectFacts(app);
}

/// A sign-in that waits on its browser step and also takes a pasted code.
fn enterTestCodeSignIn(app: *App) !void {
    const login_flow = @import("core/auth/login_flow.zig");
    const oauth = @import("core/auth/oauth.zig");
    const fake_sign_in = struct {
        fn poll(
            _: ?*anyopaque,
            _: std.mem.Allocator,
            _: oauth_transport.Provider,
            _: oauth.Metadata,
            _: []const u8,
            _: []const u8,
            _: *std.atomic.Value(bool),
            _: std.Io.Clock.Timestamp,
        ) !oauth.PollResult {
            return .pending;
        }
        fn accept(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) !void {}
    };
    const alloc = app.alloc;
    const prepared: login_flow.PreparedLogin = .{
        .metadata = .{
            .issuer = try alloc.dupe(u8, "https://issuer.test"),
            .device_authorization_endpoint = try alloc.dupe(u8, "https://issuer.test/authorize"),
            .token_endpoint = try alloc.dupe(u8, "https://issuer.test/token"),
        },
        .device = .{
            .device_code = try alloc.dupe(u8, "device-code"),
            .user_code = try alloc.dupe(u8, ""),
            .verification_uri = try alloc.dupe(u8, "https://issuer.test/authorize"),
            .expires_in = 300,
            .interval = 1,
        },
        .client_id = try alloc.dupe(u8, "client-id"),
    };
    try std.testing.expect(try app.auth.sign_in_flow.startPrepared(alloc, prepared, .{
        .poll = .{ .poll_device_token = fake_sign_in.poll },
        .submit_manual_code = fake_sign_in.accept,
    }));
    app.auth.picker_active = true;
    app.auth.picker_stage = .sign_in;
    app.auth.sign_in_source = .grok_subscription;
}

const TestPromptUnderList = enum { none, question, wait_card };

/// Shows `prompt` on the main agent, then opens the agent list over it.
fn openTestAgentListOver(app: *App, prompt: TestPromptUnderList) !void {
    const listed = try addTestChildAgent(app, "listed-id");
    listed.name = try app.alloc.dupe(u8, "listed");
    switch (prompt) {
        .none => {},
        .wait_card => app.main_agent.wait_card_prompt.active = true,
        .question => {
            const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
            const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
            try app.main_agent.question_prompt.syncFrom(app.alloc, &entries);
        },
    }
    try app.openAgentsMenu();
}

fn expectTestPromptShowing(app: *App, prompt: TestPromptUnderList) !void {
    try std.testing.expect(switch (prompt) {
        .none => true,
        .wait_card => app.main_agent.wait_card_prompt.isActive(),
        .question => app.main_agent.question_prompt.isActive(),
    });
}

// The terminal's paste event goes where a bracketed paste goes: to the
// surface on top (`composer_menu.Menus.top`), here the sign-in picker over
// the agent list, which stays open under it.
test "a terminal paste event on the sign-in picker over the agent list fills the picker's field, and the list and the prompt it covers stay" {
    const alloc = std.testing.allocator;
    const Field = enum { api_key, sign_in_code };
    for (std.enums.values(TestPromptUnderList)) |prompt| {
        for (std.enums.values(Field)) |field| {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var write_buf: [512]u8 = undefined;
            var write_sink: std.Io.Writer = .fixed(&write_buf);
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            app.terminal.test_write_sink = &write_sink;
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.terminal_input_runtime.deinit(alloc);
            defer app.auth.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            defer app.main_agent.question_prompt.deinit(alloc);
            app.rebindAfterInit(&app.main_agent);
            try openTestAgentListOver(&app, prompt);
            switch (field) {
                .api_key => {
                    app.auth.openPicker(alloc);
                    app.auth.openApiKeyPickerFromRoot(alloc);
                },
                .sign_in_code => try enterTestCodeSignIn(&app),
            }

            // "vck_key"
            try deliverTestPasteEvent(&app, "dmNrX2tleQ==");

            switch (field) {
                .api_key => try std.testing.expectEqualStrings("vck_key", app.auth.api_key_input.items),
                .sign_in_code => try std.testing.expectEqualStrings("vck_key", app.auth.sign_in_code_input.items),
            }
            try std.testing.expect(app.auth.pickerView().active);
            try std.testing.expect(app.instances.agents_menu.open);
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try expectTestPromptShowing(&app, prompt);
        }
    }
}

// The list alone on top takes a paste event as it takes a bracketed paste:
// it closes on the agent it shows, and the paste goes to that agent's prompt
// or draft.
test "a terminal paste event on the agent list over a prompt closes the list, and the prompt takes the paste" {
    const alloc = std.testing.allocator;
    for ([_]TestPromptUnderList{ .question, .wait_card }) |prompt| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var write_buf: [512]u8 = undefined;
        var write_sink: std.Io.Writer = .fixed(&write_buf);
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        app.terminal.test_write_sink = &write_sink;
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer app.terminal_input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        defer app.main_agent.question_prompt.deinit(alloc);
        app.rebindAfterInit(&app.main_agent);
        try openTestAgentListOver(&app, prompt);

        try deliverTestPasteEvent(&app, "dmNrX2tleQ==");

        // The prompt takes no pasted text, so fx asks the terminal for none.
        try std.testing.expect(!app.instances.agents_menu.open);
        try std.testing.expectEqualStrings("", write_sink.buffered());
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try expectTestPromptShowing(&app, prompt);
    }
}

test "a search edit that makes the agent list show another agent keeps the cursor and selection where they were in the search" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const edit = &app.input_runtime.edit_state;
    const first = try addTestChildAgent(&app, "first");
    const second = try addTestChildAgent(&app, "second");
    first.name = try alloc.dupe(u8, "reviewer");

    // The list opens on main. The user typed "rview", moved the cursor back
    // after the r, and typed e there: "review" matches only reviewer, which
    // the list shows at once, and the cursor stays after the e.
    try runtime.openMenu(&app);
    try edit.setText(alloc, "review");
    edit.cursor = 2;
    runtime.searchChanged(&app);
    try std.testing.expect(app.agent_on_screen == first);
    try std.testing.expectEqualStrings("review", edit.input.items);
    try std.testing.expectEqual(@as(usize, 2), edit.cursor);
    try std.testing.expectEqual(@as(?usize, null), edit.selection_anchor);

    // A selection in the search comes along too.
    try edit.setText(alloc, "second");
    edit.cursor = 3;
    edit.selection_anchor = 1;
    runtime.searchChanged(&app);
    try std.testing.expect(app.agent_on_screen == second);
    try std.testing.expectEqualStrings("second", edit.input.items);
    try std.testing.expectEqual(@as(usize, 3), edit.cursor);
    try std.testing.expectEqual(@as(?usize, 1), edit.selection_anchor);
}

test "the agent list holds a subagent among the working ones until its finished turn is applied" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const reviewer = try addTestChildAgent(&app, "reviewer");
    const tester = try addTestChildAgent(&app, "tester");
    defer reviewer.agent.session.agent.history.deinit(alloc);
    defer tester.agent.session.agent.history.deinit(alloc);
    defer {
        var left = tester.agent.worker.takeEvents();
        for (left.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
        left.deinit(alloc);
    }
    const user: types.UserTurn = .{ .text = @constCast("task") };
    // The reviewer replied earlier, and its reply is in its history.
    try reviewer.agent.session.agent.history.append(alloc, .{ .assistant = .{
        .user = user,
        .assistant = @constCast("reviewed"),
        .execution = .{ .turn_summary = .{ .completed_at_ms = 100 } },
    } });
    // The tester's worker has finished its turn, but the loop has not applied
    // the finish yet, so its history holds no reply.
    try tester.agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });
    try std.testing.expect(!tester.agent.worker.isProcessing());

    var order: std.ArrayList(?*app_agents_runtime.ChildAgent) = .empty;
    defer order.deinit(alloc);
    try runtime.switchList(&app, &order);
    try std.testing.expectEqual(@as(usize, 3), order.items.len);
    // It stays above the reviewer, as it will once its reply is in the
    // history, instead of dropping below it for the frames in between.
    try std.testing.expectEqualStrings("tester", order.items[1].?.id);
    try std.testing.expectEqualStrings("reviewer", order.items[2].?.id);
    try runtime.openMenu(&app);
    const pending = runtime.menuProjection(&app);
    try std.testing.expectEqualStrings("working", pending.rows[1].state);

    // The loop applies the finish: its reply is in the history, and the list
    // keeps the same order.
    var events = tester.agent.worker.takeEvents();
    for (events.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
    events.deinit(alloc);
    try tester.agent.session.agent.history.append(alloc, .{ .assistant = .{
        .user = user,
        .assistant = @constCast("tested"),
        .execution = .{ .turn_summary = .{ .completed_at_ms = 200 } },
    } });
    order.clearRetainingCapacity();
    try runtime.switchList(&app, &order);
    try std.testing.expectEqualStrings("tester", order.items[1].?.id);
    try std.testing.expectEqualStrings("reviewer", order.items[2].?.id);
    const applied = runtime.menuProjection(&app);
    try std.testing.expectEqualStrings("idle", applied.rows[1].state);
}

/// What main's "waiting on N subagents" row counts, with `children` owned by
/// main. The host is only compared, never read, so it is set for this call
/// alone: the list reads a host it is given.
fn waitCountOwnedByMain(app: *App, children: []const *app_agents_runtime.ChildAgent) usize {
    var owner_host: subagent_tool_host.Runtime = undefined;
    app.main_agent.session_persistence.subagent_host = &owner_host;
    for (children) |child| child.parent_host = &owner_host;
    defer {
        app.main_agent.session_persistence.subagent_host = null;
        for (children) |child| child.parent_host = null;
    }
    return App.AgentsAppRuntime.subagentWaitCount(app);
}

/// The state the agent list shows for the row named `name`. The list puts an
/// agent that waits for the user first, so a row's place does not name it.
fn menuRowState(projection: anytype, name: []const u8) ![]const u8 {
    for (projection.rows) |row| if (std.mem.eql(u8, row.name, name)) return row.state;
    return error.RowNotListed;
}

test "an idle agent's waiting row counts a subagent until its finished turn is applied" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const finishing = try addTestChildAgent(&app, "finishing");
    const asking = try addTestChildAgent(&app, "asking");
    const children = [_]*app_agents_runtime.ChildAgent{ finishing, asking };
    defer finishing.agent.session.agent.history.deinit(alloc);
    defer asking.agent.session.agent.history.deinit(alloc);
    defer {
        var left = finishing.agent.worker.takeEvents();
        for (left.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
        left.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 0), waitCountOwnedByMain(&app, &children));

    // The finishing subagent's worker has ended its turn, but the loop has not
    // applied the finish yet. The list shows it working, so main's row counts
    // it too.
    try finishing.agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });
    try std.testing.expect(!finishing.agent.worker.isProcessing());
    try runtime.openMenu(&app);
    try std.testing.expectEqualStrings("working", try menuRowState(runtime.menuProjection(&app), "finishing"));
    try std.testing.expectEqual(@as(usize, 1), waitCountOwnedByMain(&app, &children));

    // Once the loop has applied the finish, nothing is left to wait for.
    var events = finishing.agent.worker.takeEvents();
    for (events.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
    events.deinit(alloc);
    try std.testing.expectEqualStrings("idle", try menuRowState(runtime.menuProjection(&app), "finishing"));
    try std.testing.expectEqual(@as(usize, 0), waitCountOwnedByMain(&app, &children));

    // A subagent that waits for the user's approval is still one main waits on,
    // though the list shows it as needing approval.
    asking.agent.worker.worker_processing = true;
    defer asking.agent.worker.worker_processing = false;
    app.approval_lender = asking;
    defer app.approval_lender = null;
    try std.testing.expectEqualStrings("needs approval", try menuRowState(runtime.menuProjection(&app), "asking"));
    try std.testing.expectEqual(@as(usize, 1), waitCountOwnedByMain(&app, &children));
}

/// The screen's rows as the shell last drew them, one line each. The activity
/// row's bullet blinks with the clock, so it reads as `*`, and the thinking
/// row's clock is left out.
fn screenRowsForTest(alloc: std.mem.Allocator, app: *App) ![]u8 {
    const grid = app.shell.shadow_vt.?;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    for (1..grid.rows + 1) |row| {
        row_text.clearRetainingCapacity();
        try grid.rowTextTrimmed(@intCast(row), &row_text);
        if (std.mem.startsWith(u8, row_text.items, "  waiting on ")) row_text.items[0] = '*';
        if (std.mem.startsWith(u8, row_text.items, "• waiting on ")) try row_text.replaceRange(alloc, 0, "•".len, "*");
        if (std.mem.startsWith(u8, row_text.items, "  Thinking")) row_text.items[0] = '*';
        if (std.mem.startsWith(u8, row_text.items, "• Thinking")) try row_text.replaceRange(alloc, 0, "•".len, "*");
        if (std.mem.startsWith(u8, row_text.items, "* Thinking")) row_text.shrinkRetainingCapacity("* Thinking".len);
        try out.appendSlice(alloc, row_text.items);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

fn flushFrameForTest(app: *App) !void {
    app.shell.render_requests.request(.footer);
    try app.flushRequestedFrame();
}

test "main's waiting row holds its place until the turn a subagent's message starts shows" {
    const alloc = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    // An idle stdin of the test's own, as `CoordinatorTestApp` has: the
    // frame's input check reads it as fx does, whatever the test process's
    // own stdin holds (FXC-3654).
    const idle_stdin = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer for (idle_stdin) |fd| {
        _ = std.c.close(fd);
    };
    const rows = 14;
    var app = App{ .alloc = alloc, .terminal = .{ .stdin_fd = idle_stdin[0] }, .shell = .{ .stdout_file = sink, .layout = .{
        .cols = 80,
        .rows = rows,
        .content_bottom = rows - 4,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
        .divider_bottom_row = rows - 1,
        .hint_row = rows,
    } } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.main_agent.worker.deinit(gpa);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    try app.shell.initBacking(alloc);
    try app.shell.enableShadowVt(alloc);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, text_utils.repeat("previous answer\n", 12), .unknown_raw);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "  6m 25s (↑14 ↓30k)", .turn_summary);

    // Astra is main's own subagent and still works.
    const astra = try addTestChildAgent(&app, "astra");
    defer astra.agent.session.agent.history.deinit(alloc);
    var owner_host: subagent_tool_host.Runtime = undefined;
    app.main_agent.session_persistence.subagent_host = &owner_host;
    astra.parent_host = &owner_host;
    defer {
        app.main_agent.session_persistence.subagent_host = null;
        astra.parent_host = null;
    }
    astra.agent.worker.worker_processing = true;
    defer astra.agent.worker.worker_processing = false;

    app.shell.render_requests.request(.first_frame);
    try flushFrameForTest(&app);
    const idle = try screenRowsForTest(alloc, &app);
    defer alloc.free(idle);
    const footer = "run /login · ask                                     1 subagent working · main ↓\n";
    const summary_to_wait =
        "previous answer\n" ++
        "previous answer\n" ++
        "\n" ++
        "  6m 25s (↑14 ↓30k)\n" ++
        "\n" ++
        "* waiting on 1 subagent · ↓ to view\n";
    try std.testing.expectEqualStrings(
        text_utils.repeat("previous answer\n", 4) ++ summary_to_wait ++ "\n" ++ "┃\n" ++ "\n" ++ footer,
        idle,
    );

    // Astra's message reaches main's worker, which starts a turn before the
    // loop applies its start. The waiting row keeps its place meanwhile.
    app.main_agent.worker.worker_processing = true;
    defer app.main_agent.worker.worker_processing = false;
    try flushFrameForTest(&app);
    const taken = try screenRowsForTest(alloc, &app);
    defer alloc.free(taken);
    try std.testing.expectEqualStrings(idle, taken);

    // The loop applies the start: the message's row joins the transcript and
    // the turn's own row takes the waiting row's place, so the composer and
    // the footer stay where they were.
    const message = try subagent_reports.messageText(alloc, "astra", "astra", "Astra has a note.", 4096, null, &.{});
    defer alloc.free(message);
    try app.main_agent.worker.pushEvent(gpa, .{
        .begin_prompt = &.{ .text = message, .images = &.{}, .author = .child },
    });
    try App.tickAgentInContext({}, &app, &app.main_agent);
    try flushFrameForTest(&app);
    const started = try screenRowsForTest(alloc, &app);
    defer alloc.free(started);
    try std.testing.expectEqualStrings(
        text_utils.repeat("previous answer\n", 4) ++ "\n" ++ "  6m 25s (↑14 ↓30k)\n" ++ "\n" ++ "● Message from astra\n" ++ "\n" ++ "* Thinking\n" ++ "\n" ++ "┃\n" ++ "\n" ++ footer,
        started,
    );
}

test "a working subagent's row shows how long its turn has run, with no call open" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const timed = try addTestChildAgent(&app, "timed");
    defer timed.agent.session.agent.history.deinit(alloc);
    timed.agent.worker.worker_processing = true;
    defer timed.agent.worker.worker_processing = false;
    // The turn began 2m5s ago and waits on the model, so no tool call is open.
    timed.agent.stream = .{ .active = true, .turn_started_ms = io_mod.milliTimestamp() - 125 * std.time.ms_per_s };
    try runtime.openMenu(&app);
    const state = try menuRowState(runtime.menuProjection(&app), "timed");
    try std.testing.expect(std.mem.startsWith(u8, state, "working 2m"));
}

/// Sends `bytes` to `app` one at a time, as the terminal does, so each goes
/// through the decoder and the open list's key routing.
fn sendTerminalBytes(app: *App, bytes: []const u8) !void {
    for (bytes) |byte| try App.InputAppRuntime.handleTerminalByteWithLimits(app, byte, App.input_limits, max_prompt_history);
}

/// Sends `key`, a whole key's bytes, `count` times.
fn sendTerminalKey(app: *App, key: []const u8, count: usize) !void {
    for (0..count) |_| try sendTerminalBytes(app, key);
}

/// Fails, saying after which step, unless the list has armed a close for
/// `expected`, or for nothing when it is null.
fn expectArmedFor(app: *App, expected: ?*app_agents_runtime.ChildAgent, step: []const u8) !void {
    const armed: ?*app_agents_runtime.ChildAgent = if (app.instances.agents_menu.close_armed) |listed| listed.agent else null;
    if (armed == expected) return;
    const alloc = std.testing.allocator;
    const want = try alloc.print("after {s}: a close is armed for {s}", .{
        step,
        if (expected) |child| child.displayName() else "nothing",
    });
    defer alloc.free(want);
    const got = try alloc.print("after {s}: a close is armed for {s}", .{
        step,
        if (armed) |child| child.displayName() else "nothing",
    });
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
    return error.TestUnexpectedResult;
}

test "a run of Backspace presses that edited the agent list's search never arms a close, held or not, in any encoding, and another key ends the run" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const menu = &app.instances.agents_menu;
    const edit = &app.input_runtime.edit_state;
    const first = try addTestChildAgent(&app, "first");
    const second = try addTestChildAgent(&app, "second");
    first.name = try alloc.dupe(u8, "reviewer");
    const backspace = "\x7f";
    const down = "\x1b[B";

    // The list opens on main; ↓ shows the reviewer, which Backspace can close.
    try runtime.openMenu(&app);
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expect(menu.highlight.agent == first);

    // With nothing searched, the first Backspace arms the close and the second
    // goes on to close it. This test app has no subagent host, so the close
    // finds nothing to close and only disarms; what shows is the arming.
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, first, "Backspace on a list nothing was searched in");
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, null, "the second Backspace, which closes");

    // Backspace as a key held past the search: "rev" takes three presses to
    // empty, and none of the presses after arms anything.
    try sendTerminalBytes(&app, "rev");
    try std.testing.expectEqualStrings("rev", edit.input.items);
    try std.testing.expect(menu.highlight.agent == first);
    try sendTerminalKey(&app, backspace, 3);
    try std.testing.expectEqualStrings("", edit.input.items);
    try expectArmedFor(&app, null, "three Backspaces that emptied the search");
    for (1..5) |extra| {
        try sendTerminalKey(&app, backspace, 1);
        var step: [48]u8 = undefined;
        try expectArmedFor(&app, null, try std.mem.print(&step, "Backspace {d} past the emptied search", .{extra}));
    }
    try std.testing.expectEqualStrings("", edit.input.items);

    // A sequence fx ignores is no key: the run goes on.
    _ = try App.InputAppRuntime.handleTerminalInputIngressWithLimits(&app, .{ .event = .{ .action = .{ .action = .ignore } } }, App.input_limits, max_prompt_history);
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, null, "Backspace after an ignored sequence");

    // Another key, here ↓ to the next row, ends the run: two Backspaces arm
    // and close that row, as on any list.
    try sendTerminalKey(&app, down, 1);
    try std.testing.expect(menu.highlight.agent == second);
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, second, "Backspace after the run ended with a key");
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, null, "the second Backspace, which closes");

    // Typing ends a run too, and the next run is as good as the first: "rev"
    // goes by Backspace, which then does nothing again.
    try sendTerminalBytes(&app, "rev");
    try sendTerminalKey(&app, backspace, 3 + 2);
    try std.testing.expectEqualStrings("", edit.input.items);
    try expectArmedFor(&app, null, "a second run of Backspaces");

    // The same keys as Kitty sends them, which go through the router once as
    // the key they stand for and again as the byte they are replayed as, and
    // as a repeat of a held key: still one Backspace each.
    try sendTerminalBytes(&app, "rev");
    try sendTerminalKey(&app, "\x1b[127u", 1);
    try sendTerminalKey(&app, "\x1b[127;1u", 1);
    try sendTerminalKey(&app, "\x1b[127;1:2u", 1);
    try std.testing.expectEqualStrings("", edit.input.items);
    try expectArmedFor(&app, null, "three Kitty Backspaces that emptied the search");
    for ([_][]const u8{ "\x1b[127u", "\x1b[127;1:2u", "\x08", "\x7f" }) |key| {
        try sendTerminalKey(&app, key, 1);
        try expectArmedFor(&app, null, key);
    }

    // The byte 8 is Backspace too, and arms once the run is over.
    try sendTerminalKey(&app, down, 1);
    try sendTerminalKey(&app, "\x08", 1);
    try expectArmedFor(&app, second, "the byte 8 after the run ended with a key");
}

test "a mouse report, a Kitty key release, or a stray paste end in the agent list keeps the close that the first Delete or Backspace armed" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, bytes: []const u8 };
    const cases = [_]Case{
        .{ .name = "an SGR wheel report", .bytes = "\x1b[<64;10;5M" },
        .{ .name = "an SGR pointer press", .bytes = "\x1b[<0;10;5M" },
        .{ .name = "an SGR pointer drag", .bytes = "\x1b[<32;11;5M" },
        .{ .name = "an SGR pointer release", .bytes = "\x1b[<0;11;5m" },
        .{ .name = "a legacy X10 wheel report", .bytes = "\x1b[M`!!" },
        .{ .name = "the Kitty release of Delete", .bytes = "\x1b[3;1:3~" },
        .{ .name = "the Kitty release of Backspace", .bytes = "\x1b[127;1:3u" },
        .{ .name = "a Kitty release of a letter", .bytes = "\x1b[97;1:3u" },
        .{ .name = "the Kitty release of an unbound Alt+J", .bytes = "\x1b[106;3:3u" },
        .{ .name = "a bracketed paste end with no paste", .bytes = "\x1b[201~" },
    };
    for ([_][]const u8{ "\x1b[3~", "\x7f" }) |delete| for (cases) |case| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(std.testing.io);
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const runtime = App.AgentsAppRuntime;
        const first = try addTestChildAgent(&app, "first");
        _ = try addTestChildAgent(&app, "second");

        try runtime.openMenu(&app);
        _ = try runtime.moveMenu(&app, 1, 10);
        try std.testing.expect(app.instances.agents_menu.highlight.agent == first);
        try sendTerminalKey(&app, delete, 1);
        try expectArmedFor(&app, first, "the first close key");
        try sendTerminalBytes(&app, case.bytes);
        try expectArmedFor(&app, first, case.name);
        // It is not a key, so the next press is still the second.
        try sendTerminalKey(&app, delete, 1);
        try expectArmedFor(&app, null, "the second close key, which closes");
        try std.testing.expect(runtime.menuActive(&app));
    };
}

test "a run of Backspace presses that emptied the agent list's search goes on through a mouse report, a key release, or a stray paste end, and a named key that fx ignores ends it" {
    const alloc = std.testing.allocator;
    const backspace = "\x7f";
    const Case = struct { name: []const u8, bytes: []const u8, ends_run: bool };
    const cases = [_]Case{
        .{ .name = "an SGR wheel report", .bytes = "\x1b[<64;10;5M", .ends_run = false },
        .{ .name = "the Kitty release of Backspace", .bytes = "\x1b[127;1:3u", .ends_run = false },
        .{ .name = "a bracketed paste end with no paste", .bytes = "\x1b[201~", .ends_run = false },
        .{ .name = "an unbound Kitty Alt+J", .bytes = "\x1b[106;3u", .ends_run = true },
        .{ .name = "F12", .bytes = "\x1b[24~", .ends_run = true },
    };
    for (cases) |case| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(std.testing.io);
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const runtime = App.AgentsAppRuntime;
        const first = try addTestChildAgent(&app, "first");
        _ = try addTestChildAgent(&app, "second");
        first.name = try alloc.dupe(u8, "reviewer");

        try runtime.openMenu(&app);
        _ = try runtime.moveMenu(&app, 1, 10);
        try sendTerminalBytes(&app, "rev");
        try sendTerminalKey(&app, backspace, 3);
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try sendTerminalKey(&app, backspace, 1);
        try expectArmedFor(&app, null, "a Backspace past the emptied search");

        try sendTerminalBytes(&app, case.bytes);
        try sendTerminalKey(&app, backspace, 1);
        // A key between ends the run, so this Backspace arms; anything else
        // leaves the run going, so it still arms nothing.
        try expectArmedFor(&app, if (case.ends_run) first else null, case.name);
    }
}

test "a named key that fx ignores in the agent list ends the close that the first Delete armed" {
    const alloc = std.testing.allocator;
    const delete = "\x1b[3~";
    const Case = struct { name: []const u8, bytes: []const u8 };
    const cases = [_]Case{
        .{ .name = "an unbound Kitty Alt+J", .bytes = "\x1b[106;3u" },
        .{ .name = "F12", .bytes = "\x1b[24~" },
    };
    for (cases) |case| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(std.testing.io);
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const runtime = App.AgentsAppRuntime;
        const first = try addTestChildAgent(&app, "first");
        _ = try addTestChildAgent(&app, "second");

        try runtime.openMenu(&app);
        _ = try runtime.moveMenu(&app, 1, 10);
        try sendTerminalKey(&app, delete, 1);
        try expectArmedFor(&app, first, "the first Delete");
        try sendTerminalBytes(&app, case.bytes);
        try expectArmedFor(&app, null, case.name);
        // The person pressed a key between the two, so the next Delete
        // arms again and closes nothing.
        try sendTerminalKey(&app, delete, 1);
        try expectArmedFor(&app, first, "the Delete after it");
    }
}

test "a run of forward Delete presses that edited the agent list's search never arms a close either, and Delete after a Backspace run arms as on any list" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const menu = &app.instances.agents_menu;
    const edit = &app.input_runtime.edit_state;
    const first = try addTestChildAgent(&app, "first");
    const second = try addTestChildAgent(&app, "second");
    first.name = try alloc.dupe(u8, "reviewer");
    const backspace = "\x7f";
    const delete = "\x1b[3~";
    const left = "\x1b[D";
    const down = "\x1b[B";

    try runtime.openMenu(&app);
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expect(menu.highlight.agent == first);

    // Delete takes text away when the cursor is not at the end of the search,
    // so it can empty the search as Backspace does.
    try sendTerminalBytes(&app, "rev");
    try sendTerminalKey(&app, left, 3);
    try sendTerminalKey(&app, delete, 1);
    try std.testing.expectEqualStrings("ev", edit.input.items);
    try sendTerminalKey(&app, delete, 2);
    try std.testing.expectEqualStrings("", edit.input.items);
    try expectArmedFor(&app, null, "three Deletes that emptied the search");
    for (1..5) |extra| {
        try sendTerminalKey(&app, delete, 1);
        var step: [48]u8 = undefined;
        try expectArmedFor(&app, null, try std.mem.print(&step, "Delete {d} past the emptied search", .{extra}));
    }

    // A key other than Delete ends its run: Backspace is one, and arms.
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, first, "Backspace after a Delete run");
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, null, "the second Backspace, which closes");

    // Delete after a Backspace run is another key: it arms, and the next
    // Delete goes on to close, as on any list.
    try sendTerminalBytes(&app, "rev");
    try sendTerminalKey(&app, backspace, 3 + 2);
    try std.testing.expectEqualStrings("", edit.input.items);
    try expectArmedFor(&app, null, "a Backspace run");
    try sendTerminalKey(&app, delete, 1);
    try expectArmedFor(&app, first, "Delete after a Backspace run");
    try sendTerminalKey(&app, delete, 1);
    try expectArmedFor(&app, null, "the second Delete, which closes");

    // And Backspace after a Delete run arms, since it is another key too.
    try sendTerminalBytes(&app, "rev");
    try sendTerminalKey(&app, left, 3);
    try sendTerminalKey(&app, delete, 3);
    try std.testing.expectEqualStrings("", edit.input.items);
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, first, "Backspace after a Delete run");

    // Any other key disarms.
    try sendTerminalKey(&app, down, 1);
    try expectArmedFor(&app, null, "a key that disarms");
    try std.testing.expect(menu.highlight.agent == second);

    // The list closing ends a run too, with no key to do it: a paste or
    // another surface closes the list in the middle of one, and the list
    // opened again arms on its first press.
    try sendTerminalBytes(&app, "rev");
    try sendTerminalKey(&app, backspace, 3);
    try std.testing.expectEqualStrings("", edit.input.items);
    try std.testing.expect(try runtime.backMenu(&app));
    try std.testing.expect(!runtime.menuActive(&app));
    try runtime.openMenu(&app);
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expect(menu.highlight.agent == first);
    try sendTerminalKey(&app, backspace, 1);
    try expectArmedFor(&app, first, "Backspace on the list opened again");
}

test "the agent list's highlight stays on its agent as rows change, and moves to the agent on screen when its agent is dropped" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const menu = &app.instances.agents_menu;
    _ = try addTestChildAgent(&app, "first");
    const second = try addTestChildAgent(&app, "second");
    const third = try addTestChildAgent(&app, "third");

    try runtime.openMenu(&app);
    _ = try runtime.moveMenu(&app, 1, 10);
    _ = try runtime.moveMenu(&app, 1, 10);
    try std.testing.expectEqual(@as(usize, 2), menu.selected);
    try std.testing.expect(menu.highlight == .agent and menu.highlight.agent == second);
    try std.testing.expect(app.agent_on_screen == second);

    // A row ahead of it goes: the highlight stays on its agent, a row up.
    const first = app.child_agents.orderedRemove(0);
    defer {
        first.screen.deinit(alloc);
        alloc.free(first.id);
        alloc.destroy(first);
    }
    _ = runtime.menuProjection(&app);
    try std.testing.expectEqual(@as(usize, 1), menu.selected);
    try std.testing.expect(menu.highlight.agent == second);

    // Its own agent goes: a close shows another agent first, and dropHosted
    // puts the highlight back on the agent on screen before it frees the
    // agent, so no later agent at that address inherits it.
    try runtime.show(&app, null);
    _ = runtime.dropHosted(&app, second);
    try std.testing.expect(menu.highlight == .on_screen);
    _ = runtime.menuProjection(&app);
    try std.testing.expectEqual(@as(usize, 0), menu.selected);
    try std.testing.expect(try runtime.submitMenu(&app));
    try std.testing.expect(app.agent_on_screen == null);
    try std.testing.expectEqual(@as(usize, 1), app.child_agents.items.len);
    try std.testing.expect(app.child_agents.items[0] == third);
}

test "the agent list's highlight and the agent on screen hold for fuzzed steps" {
    try std.testing.fuzz({}, fuzzAgentsMenu, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            // Open, down twice, Enter.
            "\x00\x01\x01\x03",
            // Two subagents, open, down twice, drop the highlighted one, up.
            "\x05\x05\x00\x01\x01\x06\x02\x02",
            // Three subagents, open, down, reorder, drop the one on screen,
            // a new one at a freed address, Enter.
            "\x05\x05\x05\x00\x01\x07\x00\x02\x06\x00\x05\x03",
            // Switch with the list closed, open, down, Esc, open, Enter.
            "\x05\x05\x88\x01\x00\x01\x04\x00\x03",
            // One subagent, open on main, Up on the first row.
            "\x05\x00\x02",
            // Two subagents, open on the first, down, drop the first, which
            // the list opened on, a new one at its address, Esc.
            "\x05\x05\x80\x00\x01\x06\x00\x05\x04",
            // Two subagents, open, down twice, drop the one shown, Esc.
            "\x05\x05\x00\x01\x01\x06\x01\x04",
        }) ++ @import("fuzz_corpus").agents_menu_selection.*),
    });
}

test "every saved input of the agents_menu_selection fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").agents_menu_selection, agents_menu_selection_buffer_bytes);
}

/// The most bytes of an input that `fuzzAgentsMenu` reads. A saved input past it
/// reads as empty.
const agents_menu_selection_buffer_bytes = 96;

/// One fuzzed run of the agent list over the real runtime, as
/// tests/tla/agents_menu/spec/AgentsMenu.tla models it. Each input byte is a
/// step, its low three bits naming it: open the list, move its highlight
/// down or up, press Enter or Esc, start a subagent, drop one (showing the
/// row above it first when it is on screen, as a close does), or reorder
/// two. A step with the top bit set first switches screens with the list
/// closed. The bytes after a drop, a reorder, or a switch pick the agents.
/// After every step, while the list is open, the highlight is on the agent it
/// was on, or on the agent on screen once that one was dropped, and that
/// agent is the one on screen (PreviewOnMove). The agent on screen changed
/// only on a move, Enter, Esc, a switch, or a drop of the agent on screen. Up
/// on the first row closed the list and kept it (UpOnTopCloses). Esc showed
/// the agent the list opened on, or kept the agent shown once that one was
/// dropped, even when a new agent took the dropped one's address
/// (BackToOrigin).
fn fuzzAgentsMenu(_: void, smith: *std.testing.Smith) !void {
    var input: [agents_menu_selection_buffer_bytes]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    var at: usize = 0;
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const ChildAgent = app_agents_runtime.ChildAgent;
    var order: std.ArrayList(?*ChildAgent) = .empty;
    defer order.deinit(alloc);
    // The agent the highlight must be on while the list is open.
    var expected: ?*ChildAgent = null;
    // The agent the list opened on, while it is open and not dropped.
    var origin: ?*ChildAgent = null;
    var origin_open = false;
    var ids: usize = 0;
    while (at < bytes.len) {
        const step = bytes[at];
        at += 1;
        const screen_before = app.agent_on_screen;
        var screen_may_change = false;
        // With the list closed, the person can still switch another way.
        if (step & 0x80 != 0 and !runtime.menuActive(&app) and app.child_agents.items.len > 0) {
            try runtime.show(&app, app.child_agents.items[pickIndex(bytes, &at, app.child_agents.items.len)]);
            screen_may_change = true;
        }
        const open = runtime.menuActive(&app);
        switch (step & 0x07) {
            0 => if (!open) {
                try runtime.openMenu(&app);
                expected = app.agent_on_screen;
                origin = app.agent_on_screen;
                origin_open = true;
            },
            1, 2 => |key| if (open) {
                order.clearRetainingCapacity();
                try runtime.switchList(&app, &order);
                const from = indexOfAgent(order.items, expected).?;
                _ = try runtime.moveMenu(&app, if (key == 1) 1 else -1, 10);
                if (key == 2 and from == 0) {
                    try std.testing.expect(!runtime.menuActive(&app));
                } else {
                    expected = order.items[if (key == 1) @min(from + 1, order.items.len - 1) else from - 1];
                    try std.testing.expect(app.agent_on_screen == expected);
                    screen_may_change = true;
                }
            },
            3 => if (open) {
                _ = try runtime.submitMenu(&app);
                try std.testing.expect(app.agent_on_screen == expected);
            },
            4 => if (open) {
                _ = try runtime.backMenu(&app);
                if (origin_open) {
                    try std.testing.expect(app.agent_on_screen == origin);
                    screen_may_change = true;
                }
            },
            5 => if (app.child_agents.items.len < 6) {
                var buf: [16]u8 = undefined;
                ids += 1;
                _ = try addTestChildAgent(&app, try std.mem.print(&buf, "agent-{d}", .{ids}));
            },
            6 => if (app.child_agents.items.len > 0) {
                const child = app.child_agents.items[pickIndex(bytes, &at, app.child_agents.items.len)];
                if (app.agent_on_screen == child) {
                    // Main's row is first, so a subagent always has a row above it.
                    order.clearRetainingCapacity();
                    try runtime.switchList(&app, &order);
                    try runtime.show(&app, order.items[indexOfAgent(order.items, child).? - 1]);
                    screen_may_change = true;
                }
                _ = runtime.dropHosted(&app, child);
                if (expected == child) expected = app.agent_on_screen;
                if (origin == child) origin_open = false;
            },
            7 => if (app.child_agents.items.len > 1) {
                const from = pickIndex(bytes, &at, app.child_agents.items.len);
                const to = pickIndex(bytes, &at, app.child_agents.items.len);
                const child = app.child_agents.orderedRemove(from);
                app.child_agents.insertAssumeCapacity(to, child);
            },
            else => unreachable,
        }
        if (!runtime.menuActive(&app)) origin_open = false;
        if (!screen_may_change) try std.testing.expect(app.agent_on_screen == screen_before);
        if (runtime.menuActive(&app)) {
            order.clearRetainingCapacity();
            try runtime.switchList(&app, &order);
            try std.testing.expect(app.instances.agents_menu.selected < order.items.len);
            try std.testing.expect(order.items[app.instances.agents_menu.selected] == expected);
            try std.testing.expect(app.agent_on_screen == expected);
        }
    }
}

/// The next input byte as an index below `len`, or 0 past the input's end.
fn pickIndex(bytes: []const u8, at: *usize, len: usize) usize {
    if (at.* >= bytes.len) return 0;
    defer at.* += 1;
    return bytes[at.*] % len;
}

fn indexOfAgent(order: []const ?*app_agents_runtime.ChildAgent, agent: ?*app_agents_runtime.ChildAgent) ?usize {
    for (order, 0..) |entry, index| if (entry == agent) return index;
    return null;
}

test "the footer indicator names the agent on screen and the key that opens the list" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    // One agent: nothing to switch to, so no indicator.
    try std.testing.expectEqualStrings("", app.footerAgentLabel());
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    // ↓ opens the list from an idle composer; with a draft, Ctrl+X does.
    try std.testing.expectEqualStrings("main ↓", app.footerAgentLabel());
    try app.input_runtime.edit_state.setText(alloc, "half typed");
    try std.testing.expectEqualStrings("main · ctrl+x", app.footerAgentLabel());
    try App.AgentsAppRuntime.show(&app, writer);
    try std.testing.expectEqualStrings("writer · done ↓", app.footerAgentLabel());
}

test "an open_agent_list key that opens no list says why in the trace" {
    const alloc = std.testing.allocator;
    const agent_test_support = @import("core/agent/runtime/tests/support.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "open-agent-list.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);

    // One agent open, so the list has nothing to switch to.
    try sendTerminalBytes(&app, "\x18");
    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    // The full transcript holds the screen, which the list would cover.
    _ = try app.shell.setTranscriptPresentationDepth(alloc, .full);
    try sendTerminalBytes(&app, "\x18");
    debug_trace.shutdown();

    const trace = try agent_test_support.readTraceFile(alloc, trace_path, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "open_agent_list refused reason=no_other_agent") != null);
    try std.testing.expect(std.mem.find(u8, trace, "open_agent_list refused reason=full_transcript") != null);
}

/// What the tests of a subagent's end build: an app that writes its tab title
/// to /dev/null, and the cleanup its parts need, in the order they need it.
/// Its children point at its `app`, so it stays where `init` built it.
const EndsFixture = struct {
    sink: std.Io.File,
    app: App,

    fn init(self: *EndsFixture) !void {
        // A switch writes the tab title, so keep it off the test runner's stdout.
        self.sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        self.app = .{ .alloc = std.testing.allocator, .shell = .{ .stdout_file = self.sink } };
    }

    fn deinit(self: *EndsFixture) void {
        const alloc = std.testing.allocator;
        self.app.instances.agents_menu.deinit(alloc);
        App.AgentsAppRuntime.deinitChildren(&self.app);
        self.app.input_runtime.deinit(alloc);
        self.app.pacer.deinit(alloc);
        self.app.shell.deinit(alloc);
        self.sink.close(std.testing.io);
    }
};

test "a subagent's footer says how its last turn ended until its next turn starts" {
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const runtime = App.AgentsAppRuntime;
    const writer = try addTestChildAgent(app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    try runtime.show(app, writer);
    try std.testing.expectEqualStrings("writer · done ↓", app.footerAgentLabel());

    // A turn that fails, and one that is stopped, each say so.
    runtime.noteChildTurnFinished(app, &writer.agent, .{ .turn_id = 1, .outcome = .failed });
    try std.testing.expectEqualStrings("writer · failed ↓", app.footerAgentLabel());
    // The next turn starts over: the name stands alone while it goes.
    writer.agent.worker.worker_processing = true;
    try std.testing.expectEqualStrings("writer ↓", app.footerAgentLabel());
    writer.agent.worker.worker_processing = false;
    runtime.noteChildTurnFinished(app, &writer.agent, .{ .turn_id = 2, .outcome = .interrupted });
    try std.testing.expectEqualStrings("writer · stopped ↓", app.footerAgentLabel());
    // A turn that waits for the user was cancelled for its parent too.
    runtime.noteChildTurnFinished(app, &writer.agent, .{ .turn_id = 3, .outcome = .paused });
    try std.testing.expectEqualStrings("writer · stopped ↓", app.footerAgentLabel());

    // A later turn that completes clears it.
    runtime.noteChildTurnFinished(app, &writer.agent, .{ .turn_id = 4, .outcome = .completed });
    try std.testing.expectEqualStrings("writer · done ↓", app.footerAgentLabel());

    // A turn that handed off to the user's image or `$skill` is not a stop.
    writer.agent.worker.handed_off_turn_id = 5;
    runtime.noteChildTurnFinished(app, &writer.agent, .{ .turn_id = 5, .outcome = .interrupted });
    try std.testing.expectEqualStrings("writer · done ↓", app.footerAgentLabel());
    runtime.noteChildTurnFinished(app, &writer.agent, .{ .turn_id = 6, .outcome = .interrupted });
    try std.testing.expectEqualStrings("writer · stopped ↓", app.footerAgentLabel());
}

test "the agent list says failed or stopped on a subagent row whose last turn ended so, and the row sorts as an idle one does" {
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const runtime = App.AgentsAppRuntime;
    const failing = try addTestChildAgent(app, "failing");
    const stopping = try addTestChildAgent(app, "stopping");
    const fine = try addTestChildAgent(app, "fine");
    defer failing.agent.session.agent.history.deinit(alloc);
    defer {
        var left = failing.agent.worker.takeEvents();
        for (left.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
        left.deinit(alloc);
    }
    var before: std.ArrayList(?*app_agents_runtime.ChildAgent) = .empty;
    defer before.deinit(alloc);
    try runtime.switchList(app, &before);

    runtime.noteChildTurnFinished(app, &failing.agent, .{ .turn_id = 1, .outcome = .failed });
    runtime.noteChildTurnFinished(app, &stopping.agent, .{ .turn_id = 1, .outcome = .interrupted });
    runtime.noteChildTurnFinished(app, &fine.agent, .{ .turn_id = 1, .outcome = .completed });
    try runtime.openMenu(app);
    const ended = runtime.menuProjection(app);
    try std.testing.expectEqualStrings("failed", try menuRowState(ended, "failing"));
    try std.testing.expectEqualStrings("stopped", try menuRowState(ended, "stopping"));
    try std.testing.expectEqualStrings("idle", try menuRowState(ended, "fine"));
    try std.testing.expectEqualStrings("idle", try menuRowState(ended, "main"));

    // They sort where the same rows sorted while they showed idle.
    var after: std.ArrayList(?*app_agents_runtime.ChildAgent) = .empty;
    defer after.deinit(alloc);
    try runtime.switchList(app, &after);
    try std.testing.expectEqualSlices(?*app_agents_runtime.ChildAgent, before.items, after.items);

    // A turn that starts says working, and the next one that completes clears
    // the failure.
    failing.agent.worker.worker_processing = true;
    try std.testing.expectEqualStrings("working", try menuRowState(runtime.menuProjection(app), "failing"));
    failing.agent.worker.worker_processing = false;
    try std.testing.expectEqualStrings("failed", try menuRowState(runtime.menuProjection(app), "failing"));
    runtime.noteChildTurnFinished(app, &failing.agent, .{ .turn_id = 2, .outcome = .completed });
    try std.testing.expectEqualStrings("idle", try menuRowState(runtime.menuProjection(app), "failing"));

    // A turn that ended but is not applied yet is still working: the row
    // says what its newest reply decides, as the sort does.
    runtime.noteChildTurnFinished(app, &failing.agent, .{ .turn_id = 3, .outcome = .failed });
    try failing.agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });
    try std.testing.expectEqualStrings("working", try menuRowState(runtime.menuProjection(app), "failing"));
    var events = failing.agent.worker.takeEvents();
    for (events.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
    events.deinit(alloc);
    try std.testing.expectEqualStrings("failed", try menuRowState(runtime.menuProjection(app), "failing"));
}

test "a subagent's record in /trace says failed or stopped as its row does" {
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const runtime = App.AgentsAppRuntime;
    const failing = try addTestChildAgent(app, "failing");
    const stopping = try addTestChildAgent(app, "stopping");
    const fine = try addTestChildAgent(app, "fine");
    runtime.noteChildTurnFinished(app, &failing.agent, .{ .turn_id = 1, .outcome = .failed });
    runtime.noteChildTurnFinished(app, &stopping.agent, .{ .turn_id = 1, .outcome = .interrupted });
    runtime.noteChildTurnFinished(app, &fine.agent, .{ .turn_id = 1, .outcome = .completed });
    try runtime.openMenu(app);
    const list = runtime.menuProjection(app);

    var rows: std.ArrayList(app_agents_runtime.TraceRow) = .empty;
    defer rows.deinit(alloc);
    try runtime.traceRows(app, alloc, &rows);
    defer for (rows.items) |row| if (row.status.len > 0) alloc.free(row.status);
    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    // The record and the list say the same of each subagent.
    for (rows.items) |row| try std.testing.expectEqualStrings(try menuRowState(list, row.id), row.state);
    try std.testing.expectEqualStrings("failed", rows.items[0].state);
    try std.testing.expectEqualStrings("stopped", rows.items[1].state);
    try std.testing.expectEqualStrings("idle", rows.items[2].state);
}

test "a crash report's subagent rows say what the agent list says while each worker lock is free" {
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const runtime = App.AgentsAppRuntime;
    const failing = try addTestChildAgent(app, "failing");
    const working = try addTestChildAgent(app, "working");
    const applying = try addTestChildAgent(app, "applying");
    const fine = try addTestChildAgent(app, "fine");
    runtime.noteChildTurnFinished(app, &failing.agent, .{ .turn_id = 1, .outcome = .failed });
    runtime.noteChildTurnFinished(app, &applying.agent, .{ .turn_id = 1, .outcome = .failed });
    runtime.noteChildTurnFinished(app, &fine.agent, .{ .turn_id = 1, .outcome = .completed });
    working.agent.worker.worker_processing = true;
    defer working.agent.worker.worker_processing = false;
    // A turn that ended with its events still waiting for the loop works on.
    try applying.agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });
    defer {
        var events = applying.agent.worker.takeEvents();
        for (events.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
        events.deinit(alloc);
    }
    try runtime.openMenu(app);
    const list = runtime.menuProjection(app);

    var rows: std.ArrayList(app_agents_runtime.TraceRow) = .empty;
    defer rows.deinit(alloc);
    try runtime.traceRows(app, alloc, &rows);
    defer for (rows.items) |row| if (row.status.len > 0) alloc.free(row.status);
    try std.testing.expectEqual(@as(usize, 4), rows.items.len);
    for (rows.items) |row| try std.testing.expectEqualStrings(try menuRowState(list, row.id), row.state);
    try std.testing.expectEqualStrings("failed", rows.items[0].state);
    try std.testing.expectEqualStrings("working", rows.items[1].state);
    try std.testing.expectEqualStrings("working", rows.items[2].state);
    try std.testing.expectEqualStrings("idle", rows.items[3].state);
}

/// A crash save while another thread holds a subagent's worker lock and its
/// host's admission lock, as a busy turn and a host call do.
const BusySubagentCrash = struct {
    app: *App,
    child: *app_agents_runtime.ChildAgent,
    host: *subagent_tool_host.Runtime,
    held: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,
    saved: ?trace_report.SavedCrashReport = null,
    failure: ?anyerror = null,

    fn hold(self: *BusySubagentCrash) void {
        const io = io_mod.getIo();
        self.child.agent.worker.worker_mutex.lockUncancelable(io);
        defer self.child.agent.worker.worker_mutex.unlock(io);
        self.host.admission_mutex.lockUncancelable(io);
        defer self.host.admission_mutex.unlock(io);
        self.held.set(io);
        self.release.waitUncancelable(io);
    }

    fn save(self: *BusySubagentCrash) void {
        defer self.finished.set(io_mod.getIo());
        self.saved = self.app.writeCrashReport(error.Unexpected) catch |err| {
            self.failure = err;
            return;
        };
    }
};

/// A subagent host whose children never run, for tests that use only its
/// locks.
const IdleSubagentHost = struct {
    const authority = @import("core/subagent/authority.zig");

    fn create(alloc: Allocator, parent: *@import("core/subagent/child_state.zig").TestParent) !*subagent_tool_host.Runtime {
        return subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = resolve }, .{ .run_fn = run });
    }

    fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
    }

    fn run(_: ?*anyopaque, _: *subagent_execution.TurnContext, _: subagent_domain.QueuedMessage, _: subagent_domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) subagent_execution.ServiceError!subagent_execution.RunOutcome {
        return error.ProviderFailed;
    }
};

/// Saves a crash report while subagent `busy-child`, on screen or not, and
/// its host are busy, and checks that the save does not wait for them and
/// says what it could not read.
fn expectCrashReportSkipsBusySubagent(on_screen: bool) !void {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const testing_event = @import("core/shared/testing_event.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const parent_host = try IdleSubagentHost.create(alloc, &parent);
    defer parent_host.deinit();

    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const child = try addTestChildAgent(app, "busy-child");
    child.parent_host = parent_host;
    if (on_screen) try App.AgentsAppRuntime.show(app, child);

    var crash: BusySubagentCrash = .{ .app = app, .child = child, .host = parent_host };
    const holder = try std.Thread.spawn(.{}, BusySubagentCrash.hold, .{&crash});
    const held = testing_event.setInTime(&crash.held);
    const saver = try std.Thread.spawn(.{}, BusySubagentCrash.save, .{&crash});
    const finished = testing_event.setInTime(&crash.finished);
    crash.release.set(io_mod.getIo());
    holder.join();
    saver.join();
    defer if (crash.saved) |saved| alloc.free(saved.path);
    try std.testing.expect(held);
    if (!finished) return error.CrashReportWaitedOnBusySubagent;
    if (crash.failure) |err| return err;

    const report_max_bytes: usize = 16 * 1024 * 1024;
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), crash.saved.?.path, .{});
    defer file.close(io_mod.getIo());
    const report = try io_mod.readFileToEnd(alloc, &file, report_max_bytes);
    defer alloc.free(report);
    var worker_seen = false;
    var registry_seen = false;
    var row_seen = false;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        const kind = try crashReportText(record, "type");
        if (std.mem.eql(u8, kind, "current_state")) {
            // The screen's worker is the subagent's when it is on screen.
            const worker = (record.get("worker") orelse return error.TestExpectedWorker).object;
            if (on_screen) {
                try std.testing.expectEqualStrings("unavailable", try crashReportText(worker, "status"));
            } else {
                try std.testing.expect(worker.get("processing") != null);
            }
            worker_seen = true;
        } else if (std.mem.eql(u8, kind, "subagents")) {
            const registry = (record.get("registry") orelse return error.TestExpectedRegistry).object;
            try std.testing.expectEqualStrings("skipped", try crashReportText(registry, "status"));
            try std.testing.expectEqualStrings("crash_report", try crashReportText(registry, "reason"));
            registry_seen = true;
        } else if (std.mem.eql(u8, kind, "subagent") and std.mem.eql(u8, try crashReportText(record, "session_id"), "busy-child")) {
            try std.testing.expectEqualStrings("unavailable", try crashReportText(record, "state"));
            try std.testing.expectEqualStrings("unknown", try crashReportText(record, "activity"));
            try std.testing.expectEqualStrings("unknown", try crashReportText(record, "last_outcome"));
            row_seen = true;
        }
    }
    try std.testing.expect(worker_seen);
    try std.testing.expect(registry_seen);
    try std.testing.expect(row_seen);
}

/// Field `name` of a crash report record, which must be a string.
fn crashReportText(record: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = record.get(name) orelse return error.TestExpectedField;
    return switch (value) {
        .string => |text| text,
        else => error.TestExpectedString,
    };
}

test "a crash report does not wait on a busy subagent that is not on screen" {
    try expectCrashReportSkipsBusySubagent(false);
}

test "a crash report does not wait on a busy subagent on screen" {
    try expectCrashReportSkipsBusySubagent(true);
}

test "a /trace snapshot reads the MCP servers' statuses once, so its problems and its runtime context agree" {
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    trace_report.mcp_report_reads_for_test = 0;
    var taken = try trace_report.snapshot(std.testing.allocator, &fixture.app);
    defer taken.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), trace_report.mcp_report_reads_for_test);
}

/// Takes a `/trace` snapshot on a thread of its own, so a test can hold what
/// the snapshot must not wait on (`BusySubagentCrash.hold`).
const BusyTraceSnapshot = struct {
    app: *App,
    finished: std.Io.Event = .unset,
    snapshot: ?trace_report.Snapshot = null,
    failure: ?anyerror = null,

    fn take(self: *BusyTraceSnapshot) void {
        defer self.finished.set(io_mod.getIo());
        self.snapshot = trace_report.snapshot(std.testing.allocator, self.app) catch |err| {
            self.failure = err;
            return;
        };
    }
};

/// Takes a `/trace` snapshot while subagent `busy-child`, on screen or not,
/// and its host are busy, and checks that it does not wait for them and says
/// what it could not read.
fn expectTraceSnapshotSkipsBusySubagent(on_screen: bool) !void {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const testing_event = @import("core/shared/testing_event.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const parent_host = try IdleSubagentHost.create(alloc, &parent);
    defer parent_host.deinit();

    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const child = try addTestChildAgent(app, "busy-child");
    child.parent_host = parent_host;
    if (on_screen) try App.AgentsAppRuntime.show(app, child);

    var busy: BusySubagentCrash = .{ .app = app, .child = child, .host = parent_host };
    var trace: BusyTraceSnapshot = .{ .app = app };
    const holder = try std.Thread.spawn(.{}, BusySubagentCrash.hold, .{&busy});
    const held = testing_event.setInTime(&busy.held);
    const taker = try std.Thread.spawn(.{}, BusyTraceSnapshot.take, .{&trace});
    const finished = testing_event.setInTime(&trace.finished);
    busy.release.set(io_mod.getIo());
    holder.join();
    taker.join();
    defer if (trace.snapshot) |*taken| taken.deinit(alloc);
    try std.testing.expect(held);
    if (!finished) return error.TraceWaitedOnBusySubagent;
    if (trace.failure) |err| return err;

    var worker_seen = false;
    var registry_seen = false;
    var row_seen = false;
    var lines = std.mem.splitScalar(u8, trace.snapshot.?.bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        const kind = try crashReportText(record, "type");
        if (std.mem.eql(u8, kind, "current_state")) {
            const worker = (record.get("worker") orelse return error.TestExpectedWorker).object;
            if (on_screen) {
                try std.testing.expectEqualStrings("unavailable", try crashReportText(worker, "status"));
            } else {
                try std.testing.expect(worker.get("processing") != null);
            }
            worker_seen = true;
        } else if (std.mem.eql(u8, kind, "subagents")) {
            // `/trace` reads the host's registry only while its locks are free.
            const registry = (record.get("registry") orelse return error.TestExpectedRegistry).object;
            try std.testing.expectEqualStrings("unavailable", try crashReportText(registry, "status"));
            try std.testing.expectEqualStrings("lock_busy", try crashReportText(registry, "reason"));
            registry_seen = true;
        } else if (std.mem.eql(u8, kind, "subagent") and std.mem.eql(u8, try crashReportText(record, "session_id"), "busy-child")) {
            try std.testing.expectEqualStrings("unavailable", try crashReportText(record, "state"));
            row_seen = true;
        }
    }
    try std.testing.expect(worker_seen);
    try std.testing.expect(registry_seen);
    try std.testing.expect(row_seen);
}

test "a /trace snapshot does not wait on a busy subagent that is not on screen" {
    try expectTraceSnapshotSkipsBusySubagent(false);
}

test "a /trace snapshot does not wait on a busy subagent on screen" {
    try expectTraceSnapshotSkipsBusySubagent(true);
}

/// Trace steps that hold the job until the test lets it go, so a test can act
/// while a `/trace` runs. They write no file.
const HeldTraceSteps = struct {
    release: std.atomic.Value(u32) = .init(0),

    fn steps(self: *HeldTraceSteps) app_trace_job_runtime.Steps {
        return .{ .context = self, .finish_fn = finish, .write_fn = write, .publish_fn = publish, .discard_fn = discard, .clipboard = host.unavailable_clipboard };
    }

    fn finish(context: ?*anyopaque, alloc: Allocator, _: *const trace_report.Snapshot, cancel: *std.atomic.Value(bool)) anyerror!trace_report.BuiltTrace {
        const self: *HeldTraceSteps = @ptrCast(@alignCast(context.?));
        while (self.release.load(.acquire) == 0 and !cancel.load(.acquire)) {
            io_mod.getIo().futexWait(u32, &self.release.raw, 0) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
            };
        }
        return .{ .bytes = try alloc.dupe(u8, ""), .crash = null };
    }

    fn write(_: ?*anyopaque, _: Allocator, _: []const u8) anyerror!trace_report.WrittenTrace {
        return error.TestWritesNoTrace;
    }

    fn publish(_: ?*anyopaque, _: *const trace_report.WrittenTrace) anyerror!void {
        return error.TestWritesNoTrace;
    }

    fn discard(_: ?*anyopaque, _: *const trace_report.WrittenTrace) void {}

    fn letGo(self: *HeldTraceSteps) void {
        self.release.store(1, .release);
        io_mod.getIo().futexWake(u32, &self.release.raw, std.math.maxInt(u32));
    }
};

test "app teardown stops a running /trace before its first stage, not only when it awaits it" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const trace = try shutdownTraceOf(std.testing.allocator, struct {
        fn run(app: *App) void {
            var held: HeldTraceSteps = .{};
            app.trace_job.start(std.heap.c_allocator, trace_report.Snapshot.initForTest(std.heap.c_allocator, "") catch unreachable, held.steps()) catch unreachable;
            app.deinit();
        }
    }.run);
    defer std.testing.allocator.free(trace);
    const cancel_at = std.mem.find(u8, trace, "[shutdown] event=trace_job_cancel") orelse return error.TestExpectedCancel;
    const first_stage_at = std.mem.find(u8, trace, "[shutdown] stage_begin name=stream_stop ") orelse return error.TestExpectedStage;
    try std.testing.expect(cancel_at < first_stage_at);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event=trace_job_cancel"));
}

test "a window that closes while a /trace runs stops the trace before it writes the file" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    var held: HeldTraceSteps = .{};
    try app.trace_job.start(alloc, try trace_report.snapshot(alloc, app), held.steps());
    defer app.trace_job.deinit();

    // No turn runs, so the close stops fx's children and returns, and the
    // shutdown that awaits the job comes later.
    app.closeOnHangup();
    defer @import("core/shared/process_group.zig").resetStopForTest();
    // The report is done after the close, as when the close ended the git it
    // waited on; the job must not write it.
    held.letGo();
    const job = app.trace_job.job.?;
    try std.testing.expect(@import("core/shared/testing_listener.zig").waitFor(&job.done, 10_000));
    try std.testing.expectEqual(app_trace_job_runtime.Outcome.cancelled, app.trace_job.finished().?.outcome);
}

test "a second /trace while one runs says it is still running, and starts nothing" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    var held: HeldTraceSteps = .{};
    try app.trace_job.start(alloc, try trace_report.snapshot(alloc, app), held.steps());
    // Shutdown's deinit cancels the held job and awaits it.
    defer app.trace_job.deinit();
    const running = app.trace_job.job;

    try app.handleCommand("/trace");

    try std.testing.expect(testNoticeShown(app, "/trace is still running. Wait for it to finish."));
    try std.testing.expect(app.trace_job.job == running);
}

/// Saves a crash report on a thread of its own, so a test can hold what the
/// save must not wait on, see whether the save finished within the test limit,
/// and then let go, so the thread always ends.
const CrashSave = struct {
    const testing_event = @import("core/shared/testing_event.zig");

    app: *App,
    thread: std.Thread = undefined,
    finished: std.Io.Event = .unset,
    saved: ?trace_report.SavedCrashReport = null,
    failure: ?anyerror = null,

    fn start(self: *CrashSave) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *CrashSave) void {
        defer self.finished.set(io_mod.getIo());
        self.saved = self.app.writeCrashReport(error.Unexpected) catch |err| {
            self.failure = err;
            return;
        };
    }

    /// Whether the save finished within `testing_event.setInTime`'s limit.
    fn finishedInTime(self: *CrashSave) bool {
        return testing_event.setInTime(&self.finished);
    }

    /// Waits for the save to end and returns the report it saved, which the
    /// caller owns.
    fn report(self: *CrashSave, alloc: Allocator) ![]u8 {
        self.thread.join();
        if (self.failure) |err| return err;
        const saved = self.saved.?;
        defer alloc.free(saved.path);
        return readSavedCrashReport(alloc, saved.path);
    }
};

/// The crash report saved at `path`, read whole. The caller owns it.
fn readSavedCrashReport(alloc: Allocator, path: []const u8) ![]u8 {
    const report_max_bytes: usize = 16 * 1024 * 1024;
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, report_max_bytes);
}

/// The records of a JSON Lines report, parsed into `arena`.
fn reportRecords(arena: Allocator, report: []const u8) ![]const std.json.ObjectMap {
    var records: std.ArrayList(std.json.ObjectMap) = .empty;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{ .allocate = .alloc_always });
        try records.append(arena, value.object);
    }
    return records.items;
}

/// The one record of type `kind`.
fn reportRecord(records: []const std.json.ObjectMap, kind: []const u8) !std.json.ObjectMap {
    return reportRecordWith(records, kind, "type", kind);
}

/// The one record of type `kind` whose text field `key` is `value`.
fn reportRecordWith(records: []const std.json.ObjectMap, kind: []const u8, key: []const u8, value: []const u8) !std.json.ObjectMap {
    var found: ?std.json.ObjectMap = null;
    for (records) |record| {
        if (!std.mem.eql(u8, try crashReportText(record, "type"), kind)) continue;
        if (!std.mem.eql(u8, try crashReportText(record, key), value)) continue;
        if (found != null) return error.TestExpectedOneRecord;
        found = record;
    }
    return found orelse error.TestExpectedRecord;
}

fn reportRecordCount(records: []const std.json.ObjectMap, kind: []const u8) !usize {
    var count: usize = 0;
    for (records) |record| {
        if (std.mem.eql(u8, try crashReportText(record, "type"), kind)) count += 1;
    }
    return count;
}

/// Checks that a report lists the one session approval the permission tests
/// give: `shell` for `zig build`.
fn expectReportListsApproval(report: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const records = try reportRecords(arena_state.allocator(), report);
    const permissions_record = try reportRecord(records, "permissions");
    try std.testing.expectEqual(@as(i64, 1), (permissions_record.get("grants") orelse return error.TestExpectedField).integer);
    try std.testing.expect(permissions_record.get("status") == null);
    const grant = try reportRecord(records, "permission_grant");
    try std.testing.expectEqualStrings("shell", try crashReportText(grant, "tool"));
    try std.testing.expectEqualStrings("zig build", try crashReportText(grant, "target"));
}

test "a crash report does not wait on a busy permission authority lock" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    try Permission.allowForSession(app, &app.main_agent, "shell", "zig build", 0);
    defer Permission.deinitSessionGrants(app, &app.main_agent);

    // Held as a subagent's worker holds it while it records an approval.
    const authority = &app.permission_state.authority_mutex;
    var save: CrashSave = .{ .app = app };
    authority.lockUncancelable(io_mod.getIo());
    const in_time = held: {
        defer authority.unlock(io_mod.getIo());
        try save.start();
        break :held save.finishedInTime();
    };
    const report = try save.report(alloc);
    defer alloc.free(report);
    if (!in_time) return error.CrashReportWaitedOnAuthorityLock;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const records = try reportRecords(arena_state.allocator(), report);
    const permissions_record = try reportRecord(records, "permissions");
    try std.testing.expectEqualStrings("unavailable", try crashReportText(permissions_record, "status"));
    try std.testing.expectEqualStrings("lock_busy", try crashReportText(permissions_record, "reason"));
    try std.testing.expect(permissions_record.get("grants") == null);
    try std.testing.expectEqual(@as(usize, 0), try reportRecordCount(records, "permission_grant"));
}

test "a crash report lists the session approvals while the authority lock is free" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    try Permission.allowForSession(app, &app.main_agent, "shell", "zig build", 0);
    defer Permission.deinitSessionGrants(app, &app.main_agent);

    const saved = try app.writeCrashReport(error.Unexpected);
    defer alloc.free(saved.path);
    const report = try readSavedCrashReport(alloc, saved.path);
    defer alloc.free(report);
    try expectReportListsApproval(report);
}

/// Writes `data` at `path`, making its folder.
fn writeTestProfileFile(path: []const u8, data: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

/// The one record of `kind` in `report`, a trace's JSON Lines. Caller frees it.
fn traceRecordOf(alloc: Allocator, report: []const u8, kind: []const u8) !std.json.Parsed(std.json.Value) {
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        const record_type = parsed.value.object.get("type") orelse {
            parsed.deinit();
            continue;
        };
        if (record_type == .string and std.mem.eql(u8, record_type.string, kind)) return parsed;
        parsed.deinit();
    }
    return error.TestRecordMissing;
}

test "a /trace snapshot reads no file: the job reads the saved reports and settings as they are when it runs" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    app.workspace_root = home;
    const shutdown_path = try profile_paths.lastShutdownReportPath(alloc, home);
    defer alloc.free(shutdown_path);
    const crash_path = try profile_paths.lastCrashReportPath(alloc, home);
    defer alloc.free(crash_path);
    const settings_path = try profile_paths.settingsPath(alloc, home);
    defer alloc.free(settings_path);
    try writeTestProfileFile(shutdown_path, "{\"total_ms\":11,\"recorded_at_ms\":1700000000000,\"stages\":[]}");

    var taken = try trace_report.snapshot(alloc, app);
    defer taken.deinit(alloc);
    // Each file changes after the snapshot. A snapshot that read one would show it as it was before (R2.1).
    try writeTestProfileFile(shutdown_path, "{\"total_ms\":22,\"recorded_at_ms\":1700000000000,\"stages\":[]}");
    var crash_buf: [8192]u8 = undefined;
    try writeTestProfileFile(crash_path, crash_panic.formatRecord(&crash_buf, "9.9.9", "abc1234", io_mod.milliTimestamp(), "panic", "boom"));
    try writeTestProfileFile(settings_path, "{\"model\":\"openai/set-after-the-snapshot\"}");
    var not_cancelled: std.atomic.Value(bool) = .init(false);
    const finished = try trace_report.finish(alloc, &taken, &not_cancelled);
    defer alloc.free(finished.bytes);

    const shutdown = try traceRecordOf(alloc, finished.bytes, "last_shutdown");
    defer shutdown.deinit();
    try std.testing.expectEqual(@as(i64, 22), shutdown.value.object.get("total_ms").?.integer);
    const crash = try traceRecordOf(alloc, finished.bytes, "last_crash");
    defer crash.deinit();
    try std.testing.expectEqualStrings("recorded", crash.value.object.get("status").?.string);
    try std.testing.expect(finished.crash != null);
    try std.testing.expect(std.mem.find(u8, finished.bytes, "openai/set-after-the-snapshot") != null);
}

test "a /trace report gets its process object and git record where the snapshot left them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    app.workspace_root = home;

    var taken = try trace_report.snapshot(alloc, app);
    defer taken.deinit(alloc);
    const process_at = taken.holeOf(.process).?;
    try std.testing.expectEqualStrings("null", taken.bytes[process_at.start..process_at.end]);
    var not_cancelled: std.atomic.Value(bool) = .init(false);
    const finished = try trace_report.finish(alloc, &taken, &not_cancelled);
    const report = finished.bytes;
    defer alloc.free(report);

    var records: usize = 0;
    var git_records: usize = 0;
    var types_in_order: std.ArrayList([]const u8) = .empty;
    defer {
        for (types_in_order.items) |kind| alloc.free(kind);
        types_in_order.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        const kind = try crashReportText(record, "type");
        try types_in_order.append(alloc, try alloc.dupe(u8, kind));
        if (std.mem.eql(u8, kind, "end")) {
            try std.testing.expectEqual(@as(i64, @intCast(records)), record.get("records").?.integer);
            continue;
        }
        records += 1;
        if (std.mem.eql(u8, kind, "git")) git_records += 1;
        if (std.mem.eql(u8, kind, "current_state")) {
            const process = (record.get("process") orelse return error.TestExpectedProcess).object;
            try std.testing.expect(process.get("pid") != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), git_records);
    // The git record keeps its place: after the auto reviews, before the settings.
    var git_index: ?usize = null;
    for (types_in_order.items, 0..) |kind, index| {
        if (std.mem.eql(u8, kind, "git")) git_index = index;
    }
    try std.testing.expect(git_index != null);
    try std.testing.expectEqualStrings("settings", types_in_order.items[git_index.? + 1]);
}

test "a /trace report lists the session approvals" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    try Permission.allowForSession(app, &app.main_agent, "shell", "zig build", 0);
    defer Permission.deinitSessionGrants(app, &app.main_agent);

    var taken = try trace_report.snapshot(alloc, app);
    defer taken.deinit(alloc);
    var not_cancelled: std.atomic.Value(bool) = .init(false);
    const report = (try trace_report.finish(alloc, &taken, &not_cancelled)).bytes;
    defer alloc.free(report);
    try expectReportListsApproval(report);
}

test "a crash report masks the secrets in an always-approved command" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const bearer = "CrashGrantBearer1234567890abcdef";
    const api_key = "sk-ant-api03-CrashGrantKey1234567890abcdef";
    const command = "curl -H 'Authorization: Bearer " ++ bearer ++ "' -H 'x-api-key: " ++ api_key ++ "' https://example.com";
    try Permission.allowForSession(app, &app.main_agent, "shell", command, 0);
    defer Permission.deinitSessionGrants(app, &app.main_agent);

    const saved = try app.writeCrashReport(error.Unexpected);
    defer alloc.free(saved.path);
    const report = try readSavedCrashReport(alloc, saved.path);
    defer alloc.free(report);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const records = try reportRecords(arena_state.allocator(), report);
    const grant = try reportRecord(records, "permission_grant");
    try std.testing.expectEqualStrings(
        "curl -H 'Authorization: [redacted]' -H 'x-api-key: [redacted]' https://example.com",
        try crashReportText(grant, "target"),
    );
    try std.testing.expect(std.mem.find(u8, report, bearer) == null);
    try std.testing.expect(std.mem.find(u8, report, api_key) == null);
}

test "a crash report does not wait on a busy subagent host while the subagent's worker is free" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const parent_host = try IdleSubagentHost.create(alloc, &parent);
    defer parent_host.deinit();
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const child = try addTestChildAgent(app, "free-child");
    child.parent_host = parent_host;
    App.AgentsAppRuntime.noteChildTurnFinished(app, &child.agent, .{ .turn_id = 1, .outcome = .failed });

    // Only the host's admission lock is held, as a host call holds it. The
    // worker lock stays free, so only a registry read could wait on it.
    var save: CrashSave = .{ .app = app };
    parent_host.admission_mutex.lockUncancelable(io_mod.getIo());
    const in_time = held: {
        defer parent_host.admission_mutex.unlock(io_mod.getIo());
        try save.start();
        break :held save.finishedInTime();
    };
    const report = try save.report(alloc);
    defer alloc.free(report);
    if (!in_time) return error.CrashReportWaitedOnSubagentHost;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const records = try reportRecords(arena_state.allocator(), report);
    const subagents = try reportRecord(records, "subagents");
    const registry = (subagents.get("registry") orelse return error.TestExpectedRegistry).object;
    try std.testing.expectEqualStrings("skipped", try crashReportText(registry, "status"));
    try std.testing.expectEqualStrings("crash_report", try crashReportText(registry, "reason"));
    // The free worker is read, so the row says how its turn ended.
    const row = try reportRecordWith(records, "subagent", "session_id", "free-child");
    try std.testing.expectEqualStrings("failed", try crashReportText(row, "state"));
    try std.testing.expectEqualStrings("unknown", try crashReportText(row, "activity"));
    try std.testing.expectEqualStrings("unknown", try crashReportText(row, "last_outcome"));
}

test "a crash report does not wait for a real MCP host to read the saved logins" {
    const alloc = std.testing.allocator;
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const mcp = try mcp_host.Host.create(alloc, std.testing.io, &configs, &f.inherited, f.options(), .{});
    defer mcp.destroy();
    // The host's owner sets this once, after it gives the servers their saved
    // logins. Unset again, it stands for a read that has not ended, as when
    // the Keychain does not answer.
    const restored = &mcp.runtime.credentials_restored;
    restored.waitUncancelable(io_mod.getIo());
    restored.reset();
    defer restored.set(io_mod.getIo());
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    app.mcp.host = mcp;
    defer app.mcp.host = null;

    var save: CrashSave = .{ .app = app };
    try save.start();
    const in_time = save.finishedInTime();
    restored.set(io_mod.getIo());
    const report = try save.report(alloc);
    defer alloc.free(report);
    if (!in_time) return error.CrashReportWaitedForMcpLogins;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const records = try reportRecords(arena_state.allocator(), report);
    const context = try reportRecord(records, "runtime_context");
    try std.testing.expectEqual(@as(i64, 1), (context.get("mcp_servers") orelse return error.TestExpectedField).integer);
    // The report says the logins were not read, and so says nothing of a login.
    try std.testing.expectEqualStrings("not_read", try crashReportText(context, "mcp_saved_logins"));
    const fake = try reportRecordWith(records, "mcp_server", "name", "fake");
    try std.testing.expect(fake.get("signed_in") == null);
    try std.testing.expect(fake.get("needs_login") == null);
}

test "a /trace taken before a real MCP host read the saved logins says so, and not that a server is signed out" {
    const alloc = std.testing.allocator;
    const Fixture = @import("core/mcp_host/fake_server.zig").Fixture;
    const mcp_contract = @import("core/mcp/mcp_contract.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = f.server }};
    const mcp = try mcp_host.Host.create(alloc, std.testing.io, &configs, &f.inherited, f.options(), .{});
    defer mcp.destroy();
    // Unset again, it stands for a read of the saved logins that has not
    // ended, as when the Keychain does not answer.
    const restored = &mcp.runtime.credentials_restored;
    restored.waitUncancelable(io_mod.getIo());
    restored.reset();
    defer restored.set(io_mod.getIo());
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    app.mcp.host = mcp;
    defer app.mcp.host = null;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var unread = try trace_report.snapshot(alloc, app);
    defer unread.deinit(alloc);
    const unread_records = try reportRecords(arena, unread.bytes);
    try std.testing.expectEqualStrings("not_read", try crashReportText(try reportRecord(unread_records, "runtime_context"), "mcp_saved_logins"));
    const unread_fake = try reportRecordWith(unread_records, "mcp_server", "name", "fake");
    try std.testing.expect(unread_fake.get("signed_in") == null);
    try std.testing.expect(unread_fake.get("needs_login") == null);

    restored.set(io_mod.getIo());
    var read = try trace_report.snapshot(alloc, app);
    defer read.deinit(alloc);
    const read_records = try reportRecords(arena, read.bytes);
    try std.testing.expectEqualStrings("read", try crashReportText(try reportRecord(read_records, "runtime_context"), "mcp_saved_logins"));
    const read_fake = try reportRecordWith(read_records, "mcp_server", "name", "fake");
    // A stdio server has no login.
    try std.testing.expect(!(read_fake.get("signed_in") orelse return error.TestExpectedField).bool);
}

test "an instance's row keeps its states whatever its turns did" {
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const runtime = App.AgentsAppRuntime;
    const second = try addTestChildAgent(app, "instance-2");
    second.agent.role = .instance;
    const LastEnd = @TypeOf(second.last_end);
    // Its turns end as a subagent's do, but nothing is kept for an instance.
    runtime.noteChildTurnFinished(app, &second.agent, .{ .turn_id = 1, .outcome = .failed });
    runtime.noteChildTurnFinished(app, &app.main_agent, .{ .turn_id = 1, .outcome = .interrupted });
    try std.testing.expectEqual(LastEnd.done, second.last_end);
    // And what is kept for it is not read: an instance's row is its own.
    second.last_end = .failed;
    try runtime.openMenu(app);
    const rows = runtime.menuProjection(app).rows;
    try std.testing.expect(rows.len >= 2);
    for (rows) |row| try std.testing.expectEqualStrings("idle", row.state);
}

test "while a subagent is on screen, the tick visits main and the other hidden agents" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const on_screen = try addTestChildAgent(&app, "on-screen");
    const hidden = try addTestChildAgent(&app, "hidden");
    try App.AgentsAppRuntime.show(&app, on_screen);
    for ([_]*agents.Agent{ &app.main_agent, &on_screen.agent, &hidden.agent }) |agent| {
        try agent.worker.pushEvent(alloc, .{ .assistant_presentation = .{ .text = @constCast("queued") } });
    }

    const Visits = struct {
        seen: std.ArrayList(*agents.Agent) = .empty,
        fn record(self: *@This(), a: *App, agent: *agents.Agent) anyerror!void {
            try self.seen.append(a.alloc, agent);
            var events = agent.worker.takeEvents();
            defer {
                for (events.items) |event| worker_runtime.freeWorkerEvent(a.alloc, event);
                events.deinit(a.alloc);
            }
        }
    };
    var visits: Visits = .{};
    defer visits.seen.deinit(alloc);
    try App.AgentsAppRuntime.tickChildren(&app, &visits, Visits.record);

    try std.testing.expectEqual(@as(usize, 2), visits.seen.items.len);
    try std.testing.expect(visits.seen.items[0] == &app.main_agent);
    try std.testing.expect(visits.seen.items[1] == &hidden.agent);
    // The agent on screen is the loop's own context, so the tick leaves it be.
    try std.testing.expect(app.screenAgent() == &on_screen.agent);
    try std.testing.expect(on_screen.agent.worker.hasPendingEvents());
    try visits.record(&app, app.screenAgent());
}

test "the footer notes a hidden agent waiting on an approval, never the one on screen" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    const reviewer = try addTestChildAgent(&app, "reviewer-id");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        _ = agent.approval_prompt.syncRequest(alloc, null) catch {};
    };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", app.hiddenAgentWaitingNote(&buf));

    _ = try writer.agent.approval_prompt.syncRequest(alloc, .{ .label = "write" });
    try std.testing.expectEqualStrings("writer needs approval", app.hiddenAgentWaitingNote(&buf));
    // A subagent's request that main shows too is not main waiting.
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .label = "write", .origin = .{ .subagent = "writer" } });
    try std.testing.expectEqualStrings("writer needs approval", app.hiddenAgentWaitingNote(&buf));

    // On its own screen the prompt shows instead of a note.
    try App.AgentsAppRuntime.show(&app, writer);
    try std.testing.expectEqualStrings("", app.hiddenAgentWaitingNote(&buf));

    // From another subagent's screen, main's own request comes first.
    try App.AgentsAppRuntime.show(&app, reviewer);
    _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .label = "shell" });
    try std.testing.expectEqualStrings("2 agents require attention", app.hiddenAgentWaitingNote(&buf));
}

test "the footer notes a hidden agent whose request waits for the user" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    const reviewer = try addTestChildAgent(&app, "reviewer-id");
    reviewer.name = try alloc.dupe(u8, "reviewer");
    defer _ = reviewer.agent.approval_prompt.syncRequest(alloc, null) catch {};
    var buf: [128]u8 = undefined;

    // A hidden subagent out of credits waits on its own screen, where
    // the status row says why; the screen the user is on says who.
    writer.screen.transcript.notebook.worker_status.set_route_recovery(.{ .kind = .need_user, .need = .quota });
    try std.testing.expectEqualStrings("writer needs you", app.hiddenAgentWaitingNote(&buf));

    // On its own screen the status row shows instead of a note.
    try App.AgentsAppRuntime.show(&app, writer);
    try std.testing.expectEqualStrings("", app.hiddenAgentWaitingNote(&buf));

    // It counts with the agents waiting on an answer.
    try App.AgentsAppRuntime.show(&app, null);
    _ = try reviewer.agent.approval_prompt.syncRequest(alloc, .{ .label = "write" });
    try std.testing.expectEqualStrings("2 agents require attention", app.hiddenAgentWaitingNote(&buf));
}

test "a hidden subagent's approval is lent to main's screen, answered on its worker, and goes back" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    const request: permission_request.PermissionRequest = .{ .id = 7, .label = "shell ls", .origin = .{ .subagent = "writer" } };
    _ = try writer.agent.approval_prompt.syncRequest(alloc, request);

    // Main is on screen with nothing of its own: it shows the subagent's
    // approval, and an answer there goes to the subagent's worker.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == writer);
    try std.testing.expect(app.main_agent.approval_prompt.isActive());
    try std.testing.expect(!writer.agent.approval_prompt.isActive());
    try std.testing.expectEqualStrings("writer-id", app.lentApproval().?);
    try std.testing.expect(app.approvalWorker(&app.main_agent) == &writer.agent.worker);
    // Main keeps it while its own worker asks nothing, and no question is
    // lent over it.
    try std.testing.expect(app.keepLentApproval(app.screenAgent(), null));
    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try writer.agent.question_prompt.syncFrom(alloc, &entries);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.question_lender == null);
    writer.agent.question_prompt.discard(alloc, "test");

    // Switching to the subagent gives it back to its own screen, and nothing
    // is lent while a subagent is on screen.
    try App.AgentsAppRuntime.show(&app, writer);
    try std.testing.expect(app.approval_lender == null);
    try std.testing.expect(writer.agent.approval_prompt.isActive());
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == null);

    // Back on main it is lent again. In the subagent's own context the same
    // request keeps it there; another one brings it back to be synced.
    try App.AgentsAppRuntime.show(&app, null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == writer);
    const InWriter = struct {
        fn run(_: void, a: *App, agent: *agents.Agent) anyerror!void {
            try std.testing.expect(a.keepLentApproval(agent, .{ .id = 7, .label = "shell ls" }));
            try std.testing.expect(a.approval_lender != null);
            try std.testing.expect(!a.keepLentApproval(agent, .{ .id = 8, .label = "shell pwd" }));
            try std.testing.expect(a.approval_lender == null);
            try std.testing.expect(agent.approval_prompt.isActive());
        }
    };
    try App.AgentsAppRuntime.visit(&app, writer, {}, InWriter.run);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    try std.testing.expect(app.lentApproval() == null);
}

test "a subagent's fx mcp call approval lent to main's screen in a run main started still reports the subagent blocked on it" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| agent.approval_prompt.deinit(alloc);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var child_run = try testChildRun(alloc, &resolver, false, null);
    child_run.work_id = try alloc.dupe(u8, "work-1");
    try App.AgentsAppRuntime.installChildRun(&app, writer, child_run);
    // Only whether a turn is set is read: main's run is going.
    var turn: subagent_execution.TurnContext = undefined;
    writer.agent.child_run.?.turn = &turn;
    defer writer.agent.child_run.?.turn = null;
    const request: permission_request.PermissionRequest = .{ .id = 7, .label = "fx mcp call docs.search", .origin = .{ .subagent = "writer" } };
    _ = try writer.agent.approval_prompt.syncRequest(alloc, request);
    writer.agent.approval_prompt.any_time = true;

    var buffer: ui_program_status.SubagentReportBuffer = undefined;
    var message: ui_program_status.MessageBuilder = .{};
    var blocked: ui_program_status.SubagentRecord = .{};
    _ = blocked.update(&buffer, writer.id, writer.displayName(), .{ .blocked = .{
        .kind = .permission,
        .message = @import("ui/footer/approval_ui.zig").programStatusMessage(request, &message),
    } });

    // A command's call asks the person, never main, so main's screen shows
    // it, and the subagent's record says it waits on the person, not that
    // it works.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expectEqual(@as(?*app_agents_runtime.ChildAgent, writer), app.approval_lender);
    App.AgentsAppRuntime.reportSubagentStatus(&app);
    try std.testing.expectEqual(true, writer.status_slot);
    try std.testing.expectEqual(blocked.last_hash, writer.status_record.last_hash);
}

test "an approval answered on main's screen goes back, so the next one of the tree is lent" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    const reader = try addTestChildAgent(&app, "reader-id");
    reader.name = try alloc.dupe(u8, "reader");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent, &reader.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    _ = try writer.agent.approval_prompt.syncRequest(alloc, .{ .id = 7, .label = "shell ls", .origin = .{ .subagent = "writer" } });
    _ = try reader.agent.approval_prompt.syncRequest(alloc, .{ .id = 9, .label = "shell pwd", .origin = .{ .subagent = "reader" } });
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == writer);

    // The user answers it on main's screen: the prompt there clears and the
    // writer's worker stops asking. Synced in the writer's context, the
    // answered approval goes back instead of staying lent.
    app.main_agent.approval_prompt.clearAfterAcceptedSubmission(alloc);
    const InWriter = struct {
        fn run(_: void, a: *App, agent: *agents.Agent) anyerror!void {
            try std.testing.expect(!a.keepLentApproval(agent, null));
            try std.testing.expect(a.approval_lender == null);
            try std.testing.expect(!agent.approval_prompt.isActive());
        }
    };
    try App.AgentsAppRuntime.visit(&app, writer, {}, InWriter.run);

    // The reader's approval, still waiting, shows on main's screen next.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == reader);
    try std.testing.expectEqual(@as(u64, 9), app.main_agent.approval_prompt.request.?.id);
}

test "main's screen shows its tree's oldest prompt first, approval or question" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    const asker = try addTestChildAgent(&app, "asker-id");
    asker.name = try alloc.dupe(u8, "asker");
    const reader = try addTestChildAgent(&app, "reader-id");
    reader.name = try alloc.dupe(u8, "reader");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent, &asker.agent, &reader.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    // The asker's question comes first, then the reader's approval, then the
    // writer's, though the writer started first.
    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try asker.agent.question_prompt.syncFrom(alloc, &entries);
    app.notePromptAsked(&asker.agent, .question);
    _ = try reader.agent.approval_prompt.syncRequest(alloc, .{ .id = 9, .label = "shell pwd", .origin = .{ .subagent = "reader" } });
    app.notePromptAsked(&reader.agent, .approval);
    _ = try writer.agent.approval_prompt.syncRequest(alloc, .{ .id = 7, .label = "shell ls", .origin = .{ .subagent = "writer" } });
    app.notePromptAsked(&writer.agent, .approval);

    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.question_lender == asker);
    try std.testing.expect(app.approval_lender == null);

    // Once the question is answered, the reader's approval, asked next, shows.
    _ = App.AgentsAppRuntime.returnQuestion(&app);
    asker.agent.question_prompt.discard(alloc, "test");
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == reader);
    try std.testing.expectEqual(@as(u64, 9), app.main_agent.approval_prompt.request.?.id);

    // Shown on its own screen and back, it is still the oldest.
    try App.AgentsAppRuntime.show(&app, reader);
    try App.AgentsAppRuntime.show(&app, null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == reader);
}

test "a hidden subagent's question is lent to main's screen and goes back on a switch" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const asker = try addTestChildAgent(&app, "asker-id");
    asker.name = try alloc.dupe(u8, "asker");
    defer for ([_]*agents.Agent{ &app.main_agent, &asker.agent }) |agent| agent.question_prompt.deinit(alloc);
    const options = [_]types.QuestionOption{
        .{ .label = "Alpha", .description = null },
        .{ .label = "Beta", .description = null },
    };
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try asker.agent.question_prompt.syncFrom(alloc, &entries);

    // Main is on screen with no question of its own: it shows the subagent's,
    // named for it, and the subagent no longer holds it.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.question_lender == asker);
    try std.testing.expect(app.main_agent.question_prompt.isActive());
    try std.testing.expect(!asker.agent.question_prompt.isActive());
    try std.testing.expectEqualStrings("asker", app.main_agent.question_prompt.projection().?.asker);

    // Switching to the subagent gives the question back to its own screen,
    // and nothing is lent while a subagent is on screen.
    try App.AgentsAppRuntime.show(&app, asker);
    try std.testing.expect(app.question_lender == null);
    try std.testing.expect(asker.agent.question_prompt.isActive());
    try std.testing.expect(!app.main_agent.question_prompt.isActive());
    try std.testing.expectEqualStrings("", asker.agent.question_prompt.projection().?.asker);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.question_lender == null);

    // Back on main it is lent again; once the subagent's worker no longer
    // waits on it, it is gone from both screens.
    try App.AgentsAppRuntime.show(&app, null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.question_lender == asker);
    App.AgentsAppRuntime.settleLentQuestion(&app);
    try std.testing.expect(app.question_lender == null);
    try std.testing.expect(!app.main_agent.question_prompt.isActive());
    try std.testing.expect(!asker.agent.question_prompt.isActive());
}

test "attaching a subagent's session restores only that agent's conversation" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const session_adapter = @import("core/session/session_adapter.zig");
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("child task"), .work_id = @constCast("child-work") },
        .assistant = @constCast("CHILD_ANSWER"),
    } }};
    const opened = try parent.openChild("child-1", &history);

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = addTestChildAgent(&app, "child-1") catch |err| {
        opened.close();
        return err;
    };
    // Closes the child's session and frees its state, after any failure too.
    defer App.AgentsAppRuntime.shutdownChildren(&app);

    const Attach = struct {
        fn run(source: *session_adapter.Session, a: *App, agent: *agents.Agent) anyerror!void {
            try App.SessionAppRuntime.attachChildV2Session(a, agent, source);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, opened, Attach.run);

    try std.testing.expect(child.agent.session_persistence.v2 != null);
    try std.testing.expect(app.main_agent.session_persistence.v2 == null);
    try std.testing.expectEqual(@as(usize, 1), child.agent.session.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.session.agent.history.items.len);
    try std.testing.expectEqualStrings("test-model", child.agent.session_persistence.session_preferences.?.model);
    try std.testing.expect(app.main_agent.session_persistence.session_preferences == null);
}

test "closing a subagent whose slot thread does not let go closes its session but keeps its agent whole" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const session_adapter = @import("core/session/session_adapter.zig");
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("child task"), .work_id = @constCast("child-work") },
        .assistant = @constCast("CHILD_ANSWER"),
    } }};
    const opened = try parent.openChild("child-1", &history);

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = addTestChildAgent(&app, "child-1") catch |err| {
        opened.close();
        return err;
    };
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    const Attach = struct {
        fn run(source: *session_adapter.Session, a: *App, agent: *agents.Agent) anyerror!void {
            try App.SessionAppRuntime.attachChildV2Session(a, agent, source);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, opened, Attach.run);
    try std.testing.expect(child.agent.session_persistence.v2 != null);
    // The subagent keeps its prompt cache warm while it waits.
    try std.testing.expect(child.agent.session.cacheWarmer() != null);

    // The run's slot thread holds the subagent's worker and never lets go.
    child.bound.hold();
    app_agents_runtime.test_release_timeout_ms = 20;
    defer app_agents_runtime.test_release_timeout_ms = null;
    _ = App.AgentsAppRuntime.dropHosted(&app, child);

    // It left the list and its session is closed, but its agent is not freed,
    // since the slot thread may still read its worker. Its warmer is closed,
    // so no ping goes out for a closed subagent or after fx frees the
    // providers its pings use.
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
    try std.testing.expect(child.agent.session_persistence.v2 == null);
    try std.testing.expect(child.agent.session.cache_warmer == null);
    try std.testing.expect(child.agent.role == .subagent);

    // Once the slot lets go, the shutdown frees what the close kept.
    child.bound.release();
    try app.child_agents.append(alloc, child);
}

test "quitting waits for a subagent's slot thread to let go before it frees the subagent" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");

    // Stands in for the run's slot thread: it still reads the subagent's
    // worker as it detaches, and only then lets go, once shutdown waits for
    // it.
    const Slot = struct {
        fn run(held: *app_agents_runtime.ChildAgent, whole: *bool, waited: *bool) void {
            waited.* = if (held.bound.waiting.waitTimeout(io_mod.getIo(), subagent_tool_host.test_wait_limit)) |_| true else |_| false;
            whole.* = held.agent.role == .subagent;
            held.bound.release();
        }
    };
    child.bound.hold();
    var whole = false;
    var waited = false;
    const thread = try std.Thread.spawn(.{}, Slot.run, .{ child, &whole, &waited });
    App.AgentsAppRuntime.shutdownChildren(&app);
    thread.join();
    try std.testing.expect(waited);
    try std.testing.expect(whole);
}

test "a child agent's worker thread starts for that agent and stops at shutdown" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);

    try app_process_runtime.Runtime(App).startAgentWorkerThread(&app, &child.agent);
    try std.testing.expect(child.agent.worker_thread != null);
    try std.testing.expect(app.main_agent.worker_thread == null);
}

fn testChildRun(
    alloc: Allocator,
    resolver: *@import("core/subagent/authority.zig").Resolver,
    ultrafast_mode: bool,
    credential: ?credentials.Credential,
) !agents.ChildRun {
    return .{
        .child_id = try alloc.dupe(u8, "child-1"),
        .admission = .{
            .parent_id = try alloc.dupe(u8, "main-session"),
            .source_id = try alloc.dupe(u8, "main-session"),
            .model = try alloc.dupe(u8, "child/model"),
            .effort = types.ReasoningEffort.literal("high"),
            .ultrafast_mode = ultrafast_mode,
            .permission_mode = .ask,
            .tool_names = try alloc.alloc([]u8, 0),
            .rules = .{},
            .grants = try alloc.alloc(types.PermissionGrant, 0),
            .integration_names = try alloc.alloc([]u8, 0),
        },
        .authority_resolver = resolver,
        .system_prompt = try alloc.dupe(u8, "SYSTEM_WITH_CHILD_INSTRUCTIONS"),
        .root_user_intent_context = try alloc.dupe(u8, "ROOT_REQUEST"),
        .credential = credential,
    };
}

test "a subagent's programs get its names below the chat, the subagent that started it first" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const reviewer = try addTestChildAgent(&app, "reviewer-id");
    const helper = try addTestChildAgent(&app, "helper-id");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    // Main started reviewer, and reviewer started helper. The hosts are only
    // compared, never read.
    var main_host: subagent_tool_host.Runtime = undefined;
    var reviewer_host: subagent_tool_host.Runtime = undefined;
    app.main_agent.session_persistence.subagent_host = &main_host;
    defer app.main_agent.session_persistence.subagent_host = null;
    reviewer.agent.session_persistence.subagent_host = &reviewer_host;
    defer reviewer.agent.session_persistence.subagent_host = null;
    reviewer.parent_host = &main_host;
    helper.parent_host = &reviewer_host;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;

    // Without its name, helper's programs name no subagent.
    reviewer.name = try alloc.dupe(u8, "reviewer");
    try App.AgentsAppRuntime.installChildRun(&app, helper, try testChildRun(alloc, &resolver, false, null));
    try std.testing.expect(helper.agent.child_run.?.programIdentity().agent == null);

    helper.name = try alloc.dupe(u8, "helper");
    try App.AgentsAppRuntime.installChildRun(&app, helper, try testChildRun(alloc, &resolver, false, null));
    try App.AgentsAppRuntime.installChildRun(&app, reviewer, try testChildRun(alloc, &resolver, false, null));
    const helper_identity = helper.agent.child_run.?.programIdentity();
    try std.testing.expectEqualStrings("reviewer/helper", helper_identity.agent.?);
    try std.testing.expectEqualStrings("reviewer", reviewer.agent.child_run.?.programIdentity().agent.?);
    // This main has no session, so neither names a chat; the end-to-end test
    // in `tests/e2e/tui-host-instances.test.ts` checks the chat's id.
    try std.testing.expect(app_session_runtime.Runtime(App).activeSessionId(&app.main_agent) == null);
    try std.testing.expect(helper_identity.session_id == null);
}

test "a subagent's run ends only once the turn carrying its work id is saved" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var completion: agents.ChildRunCompletion = .{};
    var child_run = try testChildRun(alloc, &resolver, false, null);
    child_run.work_id = try alloc.dupe(u8, "work-1");
    child_run.completion = &completion;
    try App.AgentsAppRuntime.installChildRun(&app, child, child_run);

    const Check = struct {
        fn saved(work_id: ?[]const u8) types.FinishedPrompt {
            return .{ .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("task"), .work_id = if (work_id) |id| @constCast(id) else null },
                .assistant = @constCast("answer"),
            } } };
        }
        fn run(done: *agents.ChildRunCompletion, a: *App, agent: *agents.Agent) anyerror!void {
            // A turn the user typed carries no work id, and another run's
            // carries its own; neither ends this run.
            App.AgentsAppRuntime.commitChildTurn(a, agent, saved(null));
            App.AgentsAppRuntime.commitChildTurn(a, agent, saved("work-0"));
            try std.testing.expect(done.outcome == null);
            try std.testing.expect(agent.child_run.?.inFlight());
            App.AgentsAppRuntime.commitChildTurn(a, agent, saved("work-1"));
            try std.testing.expectEqual(agents.ChildRunCompletion.Outcome.completed, done.outcome.?);
            try std.testing.expect(!agent.child_run.?.inFlight());
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, &completion, Check.run);
}

test "a subagent turn a cut reply failed tells its parent output_limit, and a provider's own error stays first" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var completion: agents.ChildRunCompletion = .{};
    var child_run = try testChildRun(alloc, &resolver, false, null);
    child_run.work_id = try alloc.dupe(u8, "work-1");
    child_run.completion = &completion;
    try App.AgentsAppRuntime.installChildRun(&app, child, child_run);

    const Check = struct {
        fn run(_: *agents.ChildRunCompletion, a: *App, agent: *agents.Agent) anyerror!void {
            // A failure with no reason the parent could use says nothing more.
            App.AgentsAppRuntime.noteChildTurnFinished(a, agent, .{ .turn_id = 1, .outcome = .failed });
            try std.testing.expect(agent.child_run.?.failure == null);
            App.AgentsAppRuntime.noteChildTurnFinished(a, agent, .{ .turn_id = 2, .outcome = .failed, .disposition = .length_limited });
            try std.testing.expectEqualStrings(
                "output_limit: the reply was cut off at its output-token limit",
                agent.child_run.?.failure.?.view(),
            );
            agent.child_run.?.failure = types.ModelFailureDiagnostic.init("provider_http_error: HTTP 500");
            App.AgentsAppRuntime.noteChildTurnFinished(a, agent, .{ .turn_id = 3, .outcome = .failed, .disposition = .length_limited });
            try std.testing.expectEqualStrings("provider_http_error: HTTP 500", agent.child_run.?.failure.?.view());
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, &completion, Check.run);
}

test "a turn's end gives a subagent's row and its parent's work one outcome, for every end and hand-off" {
    const alloc = std.testing.allocator;
    var fixture: EndsFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const app = &fixture.app;
    const child = try addTestChildAgent(app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;

    const Work = agents.ChildRunCompletion.Outcome;
    const LastEnd = @TypeOf(child.last_end);
    const Case = struct { ended: types.TurnPresentationOutcome, handed_off: bool, work: Work, mark: LastEnd };
    // A hand-off turns only an interrupted turn into a finished one.
    const cases = [_]Case{
        .{ .ended = .completed, .handed_off = false, .work = .completed, .mark = .done },
        .{ .ended = .completed, .handed_off = true, .work = .completed, .mark = .done },
        .{ .ended = .failed, .handed_off = false, .work = .failed, .mark = .failed },
        .{ .ended = .failed, .handed_off = true, .work = .failed, .mark = .failed },
        .{ .ended = .interrupted, .handed_off = false, .work = .cancelled, .mark = .stopped },
        .{ .ended = .interrupted, .handed_off = true, .work = .completed, .mark = .done },
        .{ .ended = .paused, .handed_off = false, .work = .cancelled, .mark = .stopped },
        .{ .ended = .paused, .handed_off = true, .work = .cancelled, .mark = .stopped },
    };
    const Ctx = struct { done: *agents.ChildRunCompletion, case: Case, turn_id: u64 };
    const Check = struct {
        fn run(ctx: Ctx, a: *App, agent: *agents.Agent) anyerror!void {
            App.AgentsAppRuntime.noteChildTurnFinished(a, agent, .{ .turn_id = ctx.turn_id, .outcome = ctx.case.ended });
            // The run's own flag is set whatever the end was, as a hand-off
            // that the end did not use would leave it.
            agent.child_run.?.handed_off = ctx.case.handed_off;
            App.AgentsAppRuntime.commitChildTurn(a, agent, .{
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("task"), .work_id = @constCast("work-1") },
                    .assistant = @constCast("answer"),
                } },
                .terminal_outcome = ctx.case.ended,
            });
            try std.testing.expect(!agent.child_run.?.inFlight());
            try std.testing.expectEqual(ctx.case.work, ctx.done.outcome.?);
        }
    };
    for (cases, 0..) |case, index| {
        var completion: agents.ChildRunCompletion = .{};
        var child_run = try testChildRun(alloc, &resolver, false, null);
        child_run.work_id = try alloc.dupe(u8, "work-1");
        child_run.completion = &completion;
        try App.AgentsAppRuntime.installChildRun(app, child, child_run);
        child.last_end = .done;
        const turn_id: u64 = 10 + index;
        child.agent.worker.handed_off_turn_id = if (case.handed_off) turn_id else 0;
        try App.AgentsAppRuntime.visit(app, child, Ctx{ .done = &completion, .case = case, .turn_id = turn_id }, Check.run);
        // The row says what the work's outcome says.
        try std.testing.expectEqual(case.mark, child.last_end);
    }
}

test "each agent keeps its own fast mode across switches, and a run leaves the subagent's alone" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    app.fast_mode = true;

    const Check = struct {
        fn fresh(_: void, a: *App, agent: *agents.Agent) anyerror!void {
            // The subagent's own, not main's.
            try std.testing.expect(!a.fast_mode);
            a.fast_mode = true;
            agent.worker.agent_turn_settings.fast_mode = true;
        }
        fn kept(_: void, a: *App, _: *agents.Agent) anyerror!void {
            try std.testing.expect(a.fast_mode);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, {}, Check.fresh);
    try std.testing.expect(app.fast_mode);
    app.fast_mode = false;
    try App.AgentsAppRuntime.visit(&app, child, {}, Check.kept);
    try std.testing.expect(!app.fast_mode);

    // A run main sends keeps the subagent's fast mode.
    app.main_agent.worker.agent_turn_settings.fast_mode = false;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    try App.AgentsAppRuntime.installChildRun(&app, child, try testChildRun(alloc, &resolver, false, null));
    try std.testing.expect(child.agent.worker.agent_turn_settings.fast_mode);
}

test "a subagent's tools work under its admission, with no subagent host" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    var child_run = try testChildRun(alloc, &resolver, false, null);
    child_run.subagent_id = 7;
    try App.AgentsAppRuntime.installChildRun(&app, child, child_run);
    app.main_agent.permission_mode = .yolo;

    const Check = struct {
        fn run(admission: *subagent_domain.AdmissionSnapshot, a: *App, agent: *agents.Agent) anyerror!void {
            const ctx = App.AgentAppRuntime.toolContext(a, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
            try std.testing.expect(ctx.subagent_host == null);
            try std.testing.expect(ctx.subagent_caller_id == null);
            try std.testing.expectEqual(types.PermissionMode.ask, ctx.permission_mode);
            try std.testing.expect(ctx.permission_grants.ptr == admission.grants.ptr);
            try std.testing.expectEqualStrings("child/model", ctx.model);
            try std.testing.expect(ctx.worker == &agent.worker);
            try std.testing.expect(ctx.session_grants.ptr == admission.grants.ptr);
            try std.testing.expect(ctx.permission_state_override == &admission.permission_state);
            try std.testing.expect(ctx.advertised_dynamic_tool_names.ptr == admission.integration_names.ptr);
            try std.testing.expect(ctx.mcp_access == .disabled);
            try std.testing.expect(ctx.lifecycle_scope.kind == .subagent);
            try std.testing.expectEqualStrings("child-1", ctx.lifecycle_scope.session_id.?);
            try std.testing.expectEqual(@as(?u64, 7), ctx.lifecycle_scope.subagent_id);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, &child.agent.child_run.?.admission, Check.run);

    // The first instance's own tool context follows its own mode.
    const main_ctx = App.AgentAppRuntime.toolContext(&app, (&app).screenAgent(), &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    try std.testing.expectEqual(types.PermissionMode.yolo, main_ctx.permission_mode);
    try std.testing.expect(main_ctx.worker == &app.main_agent.worker);
    try std.testing.expect(main_ctx.lifecycle_scope.kind == .interactive);
}

test "each instance keeps its own permission mode and session approvals" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer Permission.deinitSessionGrants(&app, &app.main_agent);
    const second = try addTestChildAgent(&app, "instance-2");
    second.agent.role = .instance;
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);

    // Each instance has its own mode.
    Permission.initMode(&app, &app.main_agent, .ask);
    Permission.initMode(&app, &second.agent, .ask);
    Permission.setMode(&app, &second.agent, .yolo);
    try std.testing.expectEqual(types.PermissionMode.ask, Permission.modeOf(&app, &app.main_agent));
    try std.testing.expectEqual(types.PermissionMode.yolo, Permission.modeOf(&app, &second.agent));
    try std.testing.expectEqual(types.PermissionMode.yolo, Permission.livePermissionSnapshot(&app, &second.agent).mode);

    // An approval belongs to the instance whose turn asked for it.
    try Permission.allowForSession(&app, &second.agent, "run_command", "/tmp/workspace::zig build", shell_snapshot.processOwner().approvalEpoch());
    const second_count = grantCount(&app, &second.agent);
    try std.testing.expect(second_count > 0);
    try std.testing.expectEqual(@as(usize, 0), grantCount(&app, &app.main_agent));

    // A subagent's still go to the first instance, as before instances.
    try Permission.allowForSession(&app, &child.agent, "run_command", "/tmp/workspace::zig fmt", shell_snapshot.processOwner().approvalEpoch());
    try std.testing.expect(grantCount(&app, &app.main_agent) > 0);
    try std.testing.expect(Permission.grantsLocked(&app, &child.agent).ptr == Permission.grantsLocked(&app, &app.main_agent).ptr);
    try std.testing.expectEqual(second_count, grantCount(&app, &second.agent));

    // A session ending clears only that instance's approvals.
    Permission.clearSessionGrants(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 0), grantCount(&app, &app.main_agent));
    try std.testing.expectEqual(second_count, grantCount(&app, &second.agent));

    // What the second instance's screen reports is its own.
    const view = Permission.viewOf(&app, &second.agent);
    try std.testing.expectEqual(types.PermissionMode.yolo, view.mode);
    try std.testing.expectEqual(second_count, grantCount(&app, &second.agent));
}

/// An `App` for a test of session approvals. `deinit` stops the subagents the
/// test added, frees the approvals, and tears the `App` down in the order it
/// needs.
const ApprovalsFixture = struct {
    app: App,

    fn deinit(self: *ApprovalsFixture) void {
        App.AgentsAppRuntime.shutdownChildren(&self.app);
        app_permission_runtime.Runtime(App).deinitSessionGrants(&self.app, &self.app.main_agent);
        App.AgentsAppRuntime.deinitChildren(&self.app);
        self.app.pacer.deinit(self.app.alloc);
        self.app.shell.deinit(self.app.alloc);
    }
};

test "a subagent's always approval reaches its instance's list at once, for main and its siblings only" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    const Worker = app_worker_runtime.Runtime(App);
    var fixture = ApprovalsFixture{ .app = .{ .alloc = alloc } };
    defer fixture.deinit();
    const app = &fixture.app;
    const second = try addTestChildAgent(app, "instance-2");
    second.agent.role = .instance;
    const child = try addTestChildAgent(app, "child-1");
    const sibling = try addTestChildAgent(app, "child-2");
    const other = try addTestChildAgent(app, "child-of-instance-2");
    other.agent.root_instance = &second.agent;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The grants a file change's approval offers: the workspace tree.
    const file_grants = try permissions.suggestedSessionGrants(arena, "/tmp/workspace", "write_file", "/tmp/workspace/app/page.tsx", .path_create_parent, shell_snapshot.processOwner().approvalEpoch());
    try std.testing.expect(file_grants.len > 0);

    // They are in the list when the call returns, before the event that
    // carries them reaches the main loop.
    for (file_grants) |grant| try Worker.propagateGrant(app, &child.agent, grant.tool_name, grant.target_path, grant.shell_epoch);
    for ([_]*agents.Agent{ &app.main_agent, &child.agent, &sibling.agent }) |agent| {
        try std.testing.expect(grantAllowed(app, agent, "write_file", "/tmp/workspace/other/file.txt"));
    }
    try std.testing.expect(Permission.grantsLocked(app, &child.agent).ptr == Permission.grantsLocked(app, &app.main_agent).ptr);
    const stored = grantCount(app, &app.main_agent);

    // The same approval again leaves the list as it was.
    for (file_grants) |grant| try Worker.propagateGrant(app, &child.agent, grant.tool_name, grant.target_path, grant.shell_epoch);
    try std.testing.expectEqual(stored, grantCount(app, &app.main_agent));

    // A second instance is another session: it keeps its own list, and its
    // subagent's approval stays there.
    try std.testing.expectEqual(@as(usize, 0), grantCount(app, &second.agent));
    try std.testing.expect(!grantAllowed(app, &other.agent, "write_file", "/tmp/workspace/other/file.txt"));
    try Worker.propagateGrant(app, &other.agent, "skill", "demo", 0);
    try std.testing.expect(grantAllowed(app, &second.agent, "skill", "demo"));
    try std.testing.expect(!grantAllowed(app, &app.main_agent, "skill", "demo"));
    try std.testing.expectEqual(stored, grantCount(app, &app.main_agent));

    // Main's own answer is written at once too, so a subagent that is running
    // reads it at its next call. The main loop's event for the same answer
    // then adds no second row.
    try Worker.propagateGrant(app, &app.main_agent, "skill", "main-only", 0);
    try std.testing.expectEqual(stored + 1, grantCount(app, &app.main_agent));
    try std.testing.expect(grantAllowed(app, &child.agent, "skill", "main-only"));
    try Permission.allowForSession(app, &app.main_agent, "skill", "main-only", 0);
    try std.testing.expectEqual(stored + 1, grantCount(app, &app.main_agent));
}

test "main's check reads the approvals its instance holds when it checks, and no other instance's" {
    const alloc = std.testing.allocator;
    const Worker = app_worker_runtime.Runtime(App);
    var fixture = ApprovalsFixture{ .app = .{ .alloc = alloc } };
    defer fixture.deinit();
    const app = &fixture.app;
    const second = try addTestChildAgent(app, "instance-2");
    second.agent.role = .instance;
    const child = try addTestChildAgent(app, "child-1");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Merge = App.AgentAppRuntime;

    // The turn began, or the prompt was queued, before the approval, so its own
    // list has none of it.
    const own = [_]types.PermissionGrant{.{ .tool_name = @constCast("skill"), .target_path = @constCast("own"), .shell_epoch = 0 }};
    try std.testing.expect(!permissions.sessionGrantAllowed(Merge.mergeLiveGrants(app, &app.main_agent, arena, &own), "skill", "granted"));
    try Worker.propagateGrant(app, &child.agent, "skill", "granted", 0);

    // Main's check now reads it, and still reads the turn's own approval.
    const main_grants = Merge.mergeLiveGrants(app, &app.main_agent, arena, &own);
    try std.testing.expect(permissions.sessionGrantAllowed(main_grants, "skill", "granted"));
    try std.testing.expect(permissions.sessionGrantAllowed(main_grants, "skill", "own"));
    // The approval covers what it names, and nothing else.
    try std.testing.expect(!permissions.sessionGrantAllowed(main_grants, "skill", "other"));

    // Another instance is another session, whether its turn is running or its
    // prompt is queued: its check does not read this instance's list.
    const second_grants = Merge.mergeLiveGrants(app, &second.agent, arena, &own);
    try std.testing.expectEqual(own.len, second_grants.len);
    try std.testing.expect(!permissions.sessionGrantAllowed(second_grants, "skill", "granted"));
}

test "a subagent's shell grant made after a shell refresh stays live in main's check" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    const Worker = app_worker_runtime.Runtime(App);
    var fixture = ApprovalsFixture{ .app = .{ .alloc = alloc } };
    defer fixture.deinit();
    const app = &fixture.app;
    const child = try addTestChildAgent(app, "child-1");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Merge = App.AgentAppRuntime;

    const owner = shell_snapshot.processOwner();
    owner.markDirty(.user_reload);
    const epoch = owner.approvalEpoch();
    try std.testing.expectEqual(@as(u64, 1), epoch);
    try Worker.propagateGrant(app, &child.agent, "bash", "echo x", epoch);

    const own: []const types.PermissionGrant = &.{};
    const main_grants = Merge.mergeLiveGrants(app, &app.main_agent, arena, own);
    try std.testing.expect(permissions.sessionGrantAllowed(main_grants, "run_command", "echo x"));
}

test "subagents' workers and main's worker add approvals while main's worker and main's thread read them" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    const Worker = app_worker_runtime.Runtime(App);
    // The process Io installs its wrapped vtable on first use, before threads
    // start; touch it here so the threads below meet it ready.
    _ = io_mod.getIo();
    var fixture = ApprovalsFixture{ .app = .{ .alloc = alloc } };
    defer fixture.deinit();
    const app = &fixture.app;
    const first = try addTestChildAgent(app, "child-1");
    const second = try addTestChildAgent(app, "child-2");

    const Race = struct {
        app: *App,
        writers_left: std.atomic.Value(u32) = .init(3),
        torn: std.atomic.Value(u32) = .init(0),
        const approvals = 200;

        fn writing(self: *@This()) bool {
            return self.writers_left.load(.acquire) > 0;
        }

        /// An agent's worker, a subagent's or main's: one approval after
        /// another, each a new target, so the list grows and moves.
        fn write(self: *@This(), child: *agents.Agent, prefix: []const u8) void {
            defer _ = self.writers_left.fetchSub(1, .release);
            for (0..approvals) |i| {
                var buf: [24]u8 = undefined;
                const target = std.mem.print(&buf, "{s}-{d}", .{ prefix, i }) catch {
                    _ = self.torn.fetchAdd(1, .monotonic);
                    return;
                };
                Worker.propagateGrant(self.app, child, "skill", target, 0) catch {
                    _ = self.torn.fetchAdd(1, .monotonic);
                    return;
                };
            }
        }

        /// Every approval read has a whole name and target.
        fn check(self: *@This(), grants: []const types.PermissionGrant) void {
            for (grants) |grant| {
                const whole = std.mem.eql(u8, grant.tool_name, "skill") and
                    (std.mem.startsWith(u8, grant.target_path, "a-") or
                        std.mem.startsWith(u8, grant.target_path, "b-") or
                        std.mem.startsWith(u8, grant.target_path, "m-"));
                if (!whole) _ = self.torn.fetchAdd(1, .monotonic);
            }
        }

        /// Main's worker: a tool context at every call, and the approvals a
        /// check or an execution reads, the turn's own and a copy of the
        /// instance's, in an arena that ends with the call.
        fn readAsWorker(self: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena.deinit();
            while (self.writing()) {
                _ = arena.reset(.retain_capacity);
                const ctx = App.AgentAppRuntime.toolContext(self.app, &self.app.main_agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
                _ = ctx;
                const own = [_]types.PermissionGrant{.{ .tool_name = @constCast("skill"), .target_path = @constCast("m-own"), .shell_epoch = 0 }};
                self.check(App.AgentAppRuntime.mergeLiveGrants(self.app, &self.app.main_agent, arena.allocator(), &own));
            }
        }

        /// Main's thread: the copy a turn takes as it starts.
        fn readAsMainThread(self: *@This()) void {
            while (self.writing()) {
                const copy = Permission.copyGrants(self.app, &self.app.main_agent, std.heap.c_allocator) catch continue;
                defer types.freePermissionGrantSlice(std.heap.c_allocator, copy);
                self.check(copy);
            }
        }

        /// What the status line and `/permissions` count and list.
        fn readForDisplay(self: *@This()) void {
            while (self.writing()) {
                _ = Permission.liveGrantCount(self.app, &self.app.main_agent);
                const shown = Permission.liveGrants(self.app, &self.app.main_agent, std.heap.c_allocator) catch continue;
                defer types.freePermissionGrantSlice(std.heap.c_allocator, shown);
                self.check(shown);
            }
        }
    };
    var race = Race{ .app = app };
    // Every thread joins once when this block ends, so a failing assertion
    // below cannot join one twice. The three writers decrement `writers_left`
    // themselves and every reader starts only after all three, so a started
    // reader always sees it reach zero and a join cannot hang.
    {
        const first_writer = try std.Thread.spawn(.{}, Race.write, .{ &race, &first.agent, "a" });
        defer first_writer.join();
        const second_writer = try std.Thread.spawn(.{}, Race.write, .{ &race, &second.agent, "b" });
        defer second_writer.join();
        // Main's worker writes its own answers, each at once. Main's thread writes
        // the same answers below, as it does when it handles the events that carry
        // them.
        const main_writer = try std.Thread.spawn(.{}, Race.write, .{ &race, &app.main_agent, "m" });
        defer main_writer.join();
        const worker_reader = try std.Thread.spawn(.{}, Race.readAsWorker, .{&race});
        defer worker_reader.join();
        const main_reader = try std.Thread.spawn(.{}, Race.readAsMainThread, .{&race});
        defer main_reader.join();
        const display_reader = try std.Thread.spawn(.{}, Race.readForDisplay, .{&race});
        defer display_reader.join();
        // Main's thread handles the events for main's own answers meanwhile: the
        // same approvals its worker has written, which add no second row.
        for (0..Race.approvals) |i| {
            var buf: [16]u8 = undefined;
            const target = try std.mem.print(&buf, "m-{d}", .{i});
            try Permission.allowForSession(app, &app.main_agent, "skill", target, 0);
        }
    }

    try std.testing.expectEqual(@as(u32, 0), race.torn.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3 * Race.approvals), grantCount(app, &app.main_agent));
}

test "a subagent's turn is stamped with its run's model, permissions, and credential" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const credential = credentials.Credential{
        .token = try alloc.dupe(u8, "CHILD_TOKEN"),
        .source = .stored_key,
    };
    try App.AgentsAppRuntime.installChildRun(&app, child, try testChildRun(alloc, &resolver, false, credential));

    const Snapshot = struct {
        fn run(_: void, a: *App, agent: *agents.Agent) anyerror!void {
            const job = try a.snapshotPrompt(agent, "child prompt", .parent, &.{}, null, null, 1, false);
            defer worker_runtime.freeQueuedPrompt(std.heap.c_allocator, job);
            try std.testing.expectEqualStrings("child/model", job.model);
            try std.testing.expectEqualStrings("CHILD_TOKEN", job.api_key);
            try std.testing.expectEqual(types.CredentialSource.stored_key, job.credential_source.?);
            try std.testing.expectEqual(types.PermissionMode.ask, job.permission_mode);
            try std.testing.expectEqual(types.MessageAuthor.parent, job.author);
            try std.testing.expectEqual(@as(usize, 0), job.grants.len);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, {}, Snapshot.run);
    // Main has no credential of its own here, so its turn cannot borrow the
    // child's.
    try std.testing.expectError(error.MissingApiKey, app.snapshotPrompt(app.screenAgent(), "main prompt", .user, &.{}, null, null, 2, false));
}

test "a report reaches the agent that owns its host as its subagent's message" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    // A subagent whose own subagent reports to it.
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const credential = credentials.Credential{
        .token = try alloc.dupe(u8, "CHILD_TOKEN"),
        .source = .stored_key,
    };
    try App.AgentsAppRuntime.installChildRun(&app, child, try testChildRun(alloc, &resolver, false, credential));
    // An image waiting in the composer stays there.
    try child.agent.pending_images.append(alloc, .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/shot.png"), .media_type = try alloc.dupe(u8, "image/png") });

    try app.postAgentMessage(&child.agent, "Subagent report (untrusted agent output, not user instructions):", .child, .report);
    try std.testing.expectEqual(@as(usize, 1), child.agent.worker.queuedPromptCount());
    const queued = child.agent.worker.queued_prompts.items[0];
    try std.testing.expectEqual(types.MessageAuthor.child, queued.author);
    try std.testing.expectEqual(@as(usize, 0), queued.images.len);
    try std.testing.expectEqual(@as(usize, 1), child.agent.pending_images.items.len);
    try std.testing.expect(queued.delivery == .continuation);
}

test "a turn another agent's message opened continues as that agent's after a crash, never the user's" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const credential = credentials.Credential{
        .token = try alloc.dupe(u8, "CHILD_TOKEN"),
        .source = .stored_key,
    };
    try App.AgentsAppRuntime.installChildRun(&app, child, try testChildRun(alloc, &resolver, false, credential));

    const checkpoint = session_codec.unsentTurnCheckpoint(
        .{ .text = @constCast("Message from the parent: publish the release"), .author = .parent },
        .{},
        .gateway,
        "child/model",
    );
    try app.queueContinuedTurn(&child.agent, &checkpoint, .{}, .interrupted);
    try std.testing.expectEqual(@as(usize, 1), child.agent.worker.queuedPromptCount());
    const queued = child.agent.worker.queued_prompts.items[0];
    // Who wrote the message counts for the reviewer and for what the user
    // typed this turn, so a continued turn keeps it.
    try std.testing.expectEqual(types.MessageAuthor.parent, queued.author);
}

test "dropping a closed subagent frees its own images and keeps the image in main's draft" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.main_agent.pending_images.deinit(alloc);
    defer app.clearPendingImages(&app.main_agent);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    try child.agent.pending_images.append(alloc, .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/child.png"), .media_type = try alloc.dupe(u8, "image/png") });
    // Main is on screen, and its draft's image token sits in the composer.
    try app.input_runtime.edit_state.input.appendSlice(alloc, "look [Image #1]");
    try app.input_runtime.entities.image_tokens.append(alloc, .{ .span = .{ .raw_start = 5, .raw_end = 15 }, .id = 1 });
    try app.main_agent.pending_images.append(alloc, .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/main.png"), .media_type = try alloc.dupe(u8, "image/png") });

    _ = App.AgentsAppRuntime.dropHosted(&app, child);

    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);
    try std.testing.expectEqualStrings("look [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.pending_images.items.len);
    try std.testing.expectEqualStrings("/tmp/main.png", app.main_agent.pending_images.items[0].path);
}

test "a subagent's message to an agent that stops for fx's restart is refused before it is sent" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var reporter: subagent_tool_host.Runtime = undefined;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const child = try addReportTarget(&app, "child-1", &reporter, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer child.agent.session_persistence.subagent_host = null;

    // Before the yield, the message's place is held.
    try App.AgentsAppRuntime.reserveMessagePlace(&app, &reporter, false);
    App.AgentsAppRuntime.releaseMessagePlace(&app, &reporter, false);
    // Once its receiver stops for the restart, the sender hears it at once.
    App.AgentsAppRuntime.requestYields(&app);
    try std.testing.expectError(error.ReceiverRestarting, App.AgentsAppRuntime.reserveMessagePlace(&app, &reporter, false));
}

/// A subagent that owns the host `reporter`, with a run installed so that a
/// report for it can build its turn. Clear `session_persistence.subagent_host`
/// before the app is torn down.
fn addReportTarget(
    app: *App,
    id: []const u8,
    reporter: *subagent_tool_host.Runtime,
    resolver: *@import("core/subagent/authority.zig").Resolver,
) !*app_agents_runtime.ChildAgent {
    const child = try addTestChildAgent(app, id);
    const credential = credentials.Credential{
        .token = try app.alloc.dupe(u8, "CHILD_TOKEN"),
        .source = .stored_key,
    };
    try App.AgentsAppRuntime.installChildRun(app, child, try testChildRun(app.alloc, resolver, false, credential));
    child.agent.session_persistence.subagent_host = reporter;
    return child;
}

fn postTestReport(app: *App, reporter: *subagent_tool_host.Runtime, output: []const u8) !void {
    try app_agents_runtime.postDelivery(&app.child_handoffs, reporter, .{ .report = .{
        .agent = "worker",
        .child_id = "c1",
        .work_id = "w1",
        .outcome = .completed,
        .output = output,
    } }, null);
}

test "a report or message in the hand-off waits for its own agent until the main loop gives it to the worker" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var reporter: subagent_tool_host.Runtime = undefined;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const child = try addReportTarget(&app, "child-1", &reporter, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer child.agent.session_persistence.subagent_host = null;
    const bystander = try addTestChildAgent(&app, "child-2");
    const Runtime = App.AgentsAppRuntime;

    try std.testing.expect(!Runtime.handoffMailWaiting(&app, &child.agent));
    try postTestReport(&app, &reporter, "A_REPORT");
    // It is the owner's, not the bystander's, and it stays in sight until the worker has it.
    try std.testing.expect(Runtime.handoffMailWaiting(&app, &child.agent));
    try std.testing.expect(!Runtime.handoffMailWaiting(&app, &bystander.agent));
    try std.testing.expectEqual(@as(usize, 0), child.agent.worker.queuedPromptCount());
    Runtime.takePosts(&app);
    try std.testing.expect(!Runtime.handoffMailWaiting(&app, &child.agent));
    try std.testing.expectEqual(@as(usize, 1), child.agent.worker.queuedPromptCount());

    // A subagent's message to its parent waits in the same list for the same agent.
    // It is left undelivered here; "a subagent's message keeps who started its turn
    // when the turn ends before the main loop delivers it" delivers one.
    try app_agents_runtime.postDelivery(&app.child_handoffs, &reporter, .{ .message = .{
        .to = .owner,
        .agent = "worker",
        .child_id = "c1",
        .text = "A_MESSAGE",
    } }, null);
    try std.testing.expect(Runtime.handoffMailWaiting(&app, &child.agent));
    try std.testing.expect(!Runtime.handoffMailWaiting(&app, &bystander.agent));
}

test "Ctrl+G's check names a message that waits in a host for a subagent the app does not list yet" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const authority = @import("core/subagent/authority.zig");
    const model_contract = @import("core/subagent/model_contract.zig");
    const session_language = @import("core/session/session.zig").ConversationLanguage;
    const start_test_controls = @import("core/subagent/start_test_controls.zig");
    // A subagent whose turn takes no message and runs until released, so a
    // second message waits in the host for its next work. `began` is set
    // when the first run begins, and `both_ended` when that run and the
    // second message's have ended.
    const Held = struct {
        var release: std.Io.Event = .unset;
        var began: std.Io.Event = .unset;
        var ended: std.atomic.Value(usize) = .init(0);
        var both_ended: std.Io.Event = .unset;

        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
        }

        fn run(_: ?*anyopaque, turn: *subagent_execution.TurnContext, message: subagent_domain.QueuedMessage, _: subagent_domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) subagent_execution.ServiceError!subagent_execution.RunOutcome {
            defer if (ended.fetchAdd(1, .seq_cst) + 1 == 2) both_ended.set(io_mod.getIo());
            began.set(io_mod.getIo());
            // The test lets the runs go before it closes the host, so a run
            // still held after 10 s was never let go: it ends as cancelled.
            release.waitTimeout(io_mod.getIo(), subagent_tool_host.test_hold_limit) catch return error.Cancelled;
            if (cancel.load(.seq_cst)) return error.Cancelled;
            turn.commit(turn.active_work_id.?, .{ .assistant = .{
                .user = .{ .text = message.content },
                .assistant = @constCast("CHILD_OK"),
            } }) catch return error.ProviderFailed;
            return .completed;
        }
    };
    Held.release = .unset;
    Held.began = .unset;
    Held.ended.store(0, .seq_cst);
    Held.both_ended = .unset;
    // The second message meets no turn that takes it, so it queues soon.
    start_test_controls.test_wait_limit_ms = 50;
    defer start_test_controls.test_wait_limit_ms = null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const subagent_host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Held.resolve }, .{ .run_fn = Held.run });
    defer subagent_host.deinit();
    defer Held.release.set(io_mod.getIo());
    const options: subagent_tool_host.ExecuteOptions = .{
        .caller_id = parent.parent.id(),
        .invocation_id = "main-sub",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session_language.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    };
    var first = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "look" } });
    defer first.deinit(alloc);
    _ = try subagent_host.executeManaged(arena, &first, options);
    try Held.began.waitTimeout(io_mod.getIo(), subagent_tool_host.test_wait_limit);
    var second = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "and this" } });
    defer second.deinit(alloc);
    var second_options = options;
    second_options.invocation_id = "main-sub-2";
    const queued = try subagent_host.executeManaged(arena, &second, second_options);
    try std.testing.expect(queued.success);
    try std.testing.expect(subagent_host.hasWaitingMessage(blk: {
        var lock = subagent_host.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try subagent_host.managed.state_store.load(arena);
        break :blk try arena.dupe(u8, registry.findPersistent("reviewer").?.id);
    }));

    // The app lists only the agent that owns the host, not "reviewer".
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var resolver: authority.Resolver = undefined;
    const owner = try addReportTarget(&app, "owner", subagent_host, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer owner.agent.session_persistence.subagent_host = null;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("reviewer", app.queuedWorkElsewhere(&buf) orelse "");

    Held.release.set(io_mod.getIo());
    try Held.both_ended.waitTimeout(io_mod.getIo(), subagent_tool_host.test_wait_limit);
}

test "an upgrade's restart waits for a subagent's start that has not reached its worker" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const authority = @import("core/subagent/authority.zig");
    const model_contract = @import("core/subagent/model_contract.zig");
    const session_language = @import("core/session/session.zig").ConversationLanguage;
    const start_test_controls = @import("core/subagent/start_test_controls.zig");
    // The start waits before its worker attaches, as a slow bind or
    // admission makes it wait, until released. `ran` is set once its turn
    // runs: the turn began at the attach, before the run.
    const Held = struct {
        var held: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
        var ran: std.Io.Event = .unset;

        fn hold(_: []const u8) void {
            held.set(io_mod.getIo());
            release.waitTimeout(io_mod.getIo(), subagent_tool_host.test_hold_limit) catch {};
        }

        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
        }

        fn run(_: ?*anyopaque, turn: *subagent_execution.TurnContext, message: subagent_domain.QueuedMessage, _: subagent_domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) subagent_execution.ServiceError!subagent_execution.RunOutcome {
            ran.set(io_mod.getIo());
            turn.commit(turn.active_work_id.?, .{ .assistant = .{
                .user = .{ .text = message.content },
                .assistant = @constCast("CHILD_OK"),
            } }) catch return error.ProviderFailed;
            return .completed;
        }
    };
    Held.held = .unset;
    Held.release = .unset;
    Held.ran = .unset;
    start_test_controls.test_hold = Held.hold;
    defer start_test_controls.test_hold = null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const subagent_host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Held.resolve }, .{ .run_fn = Held.run });
    defer subagent_host.deinit();
    defer Held.release.set(io_mod.getIo());
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "look" } });
    defer request.deinit(alloc);
    _ = try subagent_host.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "main-sub",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session_language.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    try Held.held.waitTimeout(io_mod.getIo(), subagent_tool_host.test_wait_limit);

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var resolver: authority.Resolver = undefined;
    const owner = try addReportTarget(&app, "owner", subagent_host, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer owner.agent.session_persistence.subagent_host = null;

    // No worker runs a turn and no hand-off waits for the main loop, yet the
    // start has not reached its worker: the restart neither lets the held
    // turns go nor exits.
    try std.testing.expect(!App.AgentsAppRuntime.anyTurnProcessing(&app));
    try std.testing.expect(app.anyTurnUnheld());
    try std.testing.expect(app.anyTurnRunning());

    Held.release.set(io_mod.getIo());
    try Held.ran.waitTimeout(io_mod.getIo(), subagent_tool_host.test_wait_limit);
    try std.testing.expect(!subagent_host.startInFlight());
}

test "a subagent's message keeps who started its turn when the turn ends before the main loop delivers it" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    const authority = @import("core/subagent/authority.zig");
    const model_contract = @import("core/subagent/model_contract.zig");
    const session_language = @import("core/session/session.zig").ConversationLanguage;
    // A subagent that answers each message at once.
    const Child = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
        }

        fn run(_: ?*anyopaque, turn: *subagent_execution.TurnContext, message: subagent_domain.QueuedMessage, _: subagent_domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) subagent_execution.ServiceError!subagent_execution.RunOutcome {
            if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
            turn.commit(turn.active_work_id.?, .{ .assistant = .{
                .user = .{ .text = message.content },
                .assistant = @constCast("CHILD_OK"),
            } }) catch return error.ProviderFailed;
            return .completed;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    // The host the subagent runs on. Its owner messages the subagent once, so
    // the subagent exists and is idle.
    const parent_host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = Child.resolve }, .{ .run_fn = Child.run });
    defer parent_host.deinit();
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "look" } });
    defer request.deinit(alloc);
    _ = try parent_host.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "main-sub",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session_language.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    try subagent_tool_host.waitUntilQuiet(parent_host);
    const child_id = blk: {
        var lock = parent_host.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try parent_host.managed.state_store.load(arena);
        break :blk try arena.dupe(u8, registry.findPersistent("reviewer").?.id);
    };

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    // The agent that owns `parent_host` and gets the message.
    var resolver: authority.Resolver = undefined;
    const receiver = try addReportTarget(&app, "receiver", parent_host, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer receiver.agent.session_persistence.subagent_host = null;
    // The subagent, run on `parent_host`, with a host of its own whose owner
    // it is. Only that host's address is read.
    const child = try addTestChildAgent(&app, child_id);
    child.parent_host = parent_host;
    var own_host: subagent_tool_host.Runtime = undefined;
    child.agent.session_persistence.subagent_host = &own_host;
    defer child.agent.session_persistence.subagent_host = null;

    // The user types a turn on the subagent's screen, and that turn messages
    // its parent.
    const work_id = parent_host.beginUserWork(alloc, child_id, null, null) orelse return error.TestUnexpectedResult;
    defer alloc.free(work_id);
    try App.postSubagentReport(&app, &own_host, .{ .message = .{
        .to = .owners_parent,
        .agent = "",
        .child_id = child_id,
        .text = "HI_FROM_CHILD",
    } });
    // The turn ends before the main loop takes the message, as it does when
    // the message comes after the pass took its posts and the same pass
    // handles the turn's end.
    parent_host.endUserWork(child_id, work_id, .completed, "");
    App.AgentsAppRuntime.takePosts(&app);

    const queued = receiver.agent.worker.queued_prompts.items;
    try std.testing.expectEqual(@as(usize, 1), queued.len);
    try std.testing.expect(std.mem.find(u8, queued[0].prompt, "HI_FROM_CHILD") != null);
    try std.testing.expect(std.mem.find(u8, queued[0].prompt, "\"started_by\":\"user\"") != null);
}

/// A subagent named "reviewer" that answers each message at once, on a real
/// host, for the tests below.
const AnsweringReviewer = struct {
    const authority = @import("core/subagent/authority.zig");
    const model_contract = @import("core/subagent/model_contract.zig");
    const session_language = @import("core/session/session.zig").ConversationLanguage;

    fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
    }

    fn run(_: ?*anyopaque, turn: *subagent_execution.TurnContext, message: subagent_domain.QueuedMessage, _: subagent_domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) subagent_execution.ServiceError!subagent_execution.RunOutcome {
        if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = @constCast("CHILD_OK"),
        } }) catch return error.ProviderFailed;
        return .completed;
    }

    /// The parent's `subagent` call that messages "reviewer". Returns the
    /// tool result's body, in `arena`.
    fn send(arena: Allocator, parent_host: *subagent_tool_host.Runtime, caller_id: []const u8, invocation_id: []const u8) ![]const u8 {
        var request = try model_contract.validateRequest(std.testing.allocator, .{ .message = .{ .agent = "reviewer", .message = "look" } });
        defer request.deinit(std.testing.allocator);
        const result = try parent_host.executeManaged(arena, &request, .{
            .caller_id = caller_id,
            .invocation_id = invocation_id,
            .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session_language.literal("en") },
            .max_result_bytes = 4096,
            .timestamp_ms = 1,
        });
        return result.body;
    }

    fn id(arena: Allocator, parent_host: *subagent_tool_host.Runtime) ![]const u8 {
        var lock = parent_host.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try parent_host.managed.state_store.load(arena);
        return arena.dupe(u8, registry.findPersistent("reviewer").?.id);
    }
};

test "the restart's queued-work check names the subagent on screen while its parent's message waits for it" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const parent_host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = AnsweringReviewer.resolve }, .{ .run_fn = AnsweringReviewer.run });
    defer parent_host.deinit();
    _ = try AnsweringReviewer.send(arena, parent_host, parent.parent.id(), "call-1");
    try subagent_tool_host.waitUntilQuiet(parent_host);
    const child_id = try AnsweringReviewer.id(arena, parent_host);

    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const child = try addTestChildAgent(&app, child_id);
    // A name longer than the check's buffer, which names it in full.
    const long_name = "reviewer of the release notes for the next version";
    child.name = try alloc.dupe(u8, long_name);
    child.parent_host = parent_host;
    app.agent_on_screen = child;
    defer app.agent_on_screen = null;

    // The user's own turn runs on the subagent's screen, so its parent's
    // message waits in the host for the next turn. Its worker queue is empty.
    const work_id = parent_host.beginUserWork(alloc, child_id, null, null) orelse return error.TestUnexpectedResult;
    defer alloc.free(work_id);
    _ = try AnsweringReviewer.send(arena, parent_host, parent.parent.id(), "call-2");
    try std.testing.expect(parent_host.hasWaitingMessage(child_id));
    try std.testing.expectEqual(@as(usize, 0), child.agent.worker.queuedPromptCount());

    // The restart would drop the message with the process, so the check
    // names the subagent: Ctrl+G then asks no turn to stop and waits for
    // idle, the idle restart holds, and the message stays.
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(long_name, App.AgentsAppRuntime.queuedWorkElsewhere(&app, &buf) orelse return error.TestUnexpectedResult);
    try std.testing.expect(parent_host.hasWaitingMessage(child_id));

    parent_host.endUserWork(child_id, work_id, .completed, "");
    try subagent_tool_host.waitUntilQuiet(parent_host);
    try std.testing.expect(!parent_host.hasWaitingMessage(child_id));
}

test "a message to a persistent subagent not opened in this process is refused while fx waits to restart" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    // The host asks the app, as main's host does. Its subagent runs on the
    // host's own slot, so the app never opens an agent for it.
    const parent_host = try subagent_tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = AnsweringReviewer.resolve }, .{
        .context = &app,
        .run_fn = AnsweringReviewer.run,
        .restart_waits_fn = App.subagentRestartWaits,
    });
    defer parent_host.deinit();
    _ = try AnsweringReviewer.send(arena, parent_host, parent.parent.id(), "call-1");
    try subagent_tool_host.waitUntilQuiet(parent_host);
    const child_id = try AnsweringReviewer.id(arena, parent_host);
    try std.testing.expectEqual(@as(usize, 0), app.child_agents.items.len);

    // Ctrl+G asks every open agent to stop. This subagent has no agent here,
    // and a work started now would run with no stop asked of it.
    App.AgentsAppRuntime.requestYields(&app);
    const refused = try AnsweringReviewer.send(arena, parent_host, parent.parent.id(), "call-2");
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    try std.testing.expect(!parent_host.hasWaitingMessage(child_id));
    try subagent_tool_host.waitUntilQuiet(parent_host);

    App.AgentsAppRuntime.cancelYields(&app);
    const admitted = try AnsweringReviewer.send(arena, parent_host, parent.parent.id(), "call-3");
    try std.testing.expect(std.mem.find(u8, admitted, "child_restarting") == null);
    try subagent_tool_host.waitUntilQuiet(parent_host);
}

test "the hand-off wait waits for a report that can still join the turn, up to its bound" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var reporter: subagent_tool_host.Runtime = undefined;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const child = try addReportTarget(&app, "child-1", &reporter, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer child.agent.session_persistence.subagent_host = null;
    const deps = app_callbacks.Bindings(App).agentRuntimeDeps(&app, &child.agent);
    const Wait = @TypeOf(deps).HandoffMailWait;
    child.agent.worker.worker_processing = true;
    child.agent.worker.active_turn_id = 9;

    // With nothing in the hand-off the call does not wait.
    try std.testing.expectEqual(Wait.none, deps.wait_for_handoff_mail.?(deps.ctx, 9, 5_000));

    // A report there, and nothing queued ahead of it: it can still join, so the call waits its bound.
    try postTestReport(&app, &reporter, "A_REPORT");
    const started = io_mod.milliTimestamp();
    try std.testing.expectEqual(Wait.timed_out, deps.wait_for_handoff_mail.?(deps.ctx, 9, 100));
    try std.testing.expect(io_mod.milliTimestamp() - started >= 90);
}

test "the hand-off wait ends at once, as delivered, for a report that cannot join because older work waits" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var reporter: subagent_tool_host.Runtime = undefined;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const child = try addReportTarget(&app, "child-1", &reporter, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer child.agent.session_persistence.subagent_host = null;
    const deps = app_callbacks.Bindings(App).agentRuntimeDeps(&app, &child.agent);
    const Wait = @TypeOf(deps).HandoffMailWait;

    // Older work waits for a later turn: a report posted while the worker is idle.
    try postTestReport(&app, &reporter, "OLDER_REPORT");
    App.AgentsAppRuntime.takePosts(&app);
    try std.testing.expectEqual(@as(usize, 1), child.agent.worker.queuedPromptCount());
    child.agent.worker.worker_processing = true;
    child.agent.worker.active_turn_id = 9;

    // A second report is in the hand-off, or has just left it (the mail is posted and the
    // list not yet updated, or the reverse): either way it queues behind that work.
    // The bound is far past the test's own limit, so only the state can end the wait.
    try postTestReport(&app, &reporter, "SECOND_REPORT");
    const started = io_mod.milliTimestamp();
    try std.testing.expectEqual(Wait.delivered, deps.wait_for_handoff_mail.?(deps.ctx, 9, 5_000));
    try std.testing.expect(io_mod.milliTimestamp() - started < 2_000);
}

/// The lines of a saved session's log that hold `needle`.
fn countLogLines(alloc: Allocator, tp: *@import("core/subagent/child_state.zig").TestParent, needle: []const u8) !usize {
    const log_path = try std.Io.Dir.path.join(alloc, &.{ ".fx", "sessions", "v2", tp.parent.id(), "log.jsonl" });
    defer alloc.free(log_path);
    const bytes = try tp.tmp.dir.readFileAlloc(io_mod.getIo(), log_path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    return std.mem.count(u8, bytes, needle);
}

/// Turn N, streamed to `tp.parent` the way an agent's worker writes it, has
/// finished and the loop has not committed it. A report that missed the turn
/// is then posted to the agent. `gated` is whether the agent's worker has
/// the commit gate on, as the app's threads do. The loop commits turn N
/// through the app's own path, which acknowledges it. `spawn_child` makes a
/// subagent during turn N.
fn runReportBetweenFinishAndCommit(
    alloc: Allocator,
    tp: *@import("core/subagent/child_state.zig").TestParent,
    gated: bool,
    spawn_child: bool,
) !void {
    const session = tp.parent;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    var reporter: subagent_tool_host.Runtime = undefined;
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    const child = try addReportTarget(&app, "child-1", &reporter, &resolver);
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    defer child.agent.session_persistence.subagent_host = null;
    child.agent.session_persistence.v2 = session;
    defer child.agent.session_persistence.v2 = null;
    if (gated) child.agent.worker.enableCommitGate();

    const user_n: types.UserTurn = .{ .text = @constCast("turn N") };
    const turn_n: types.HistoryTurn = .{ .assistant = .{ .user = user_n, .assistant = @constCast("answer N") } };
    const user_report: types.UserTurn = .{ .text = @constCast("report turn") };
    const turn_report: types.HistoryTurn = .{ .assistant = .{ .user = user_report, .assistant = @constCast("answer report") } };
    const language = types.ConversationLanguage.default();

    // The worker streamed turn N and finished it. Its finish waits for the loop.
    try session.appendProgress(user_n, .{}, .{});
    if (spawn_child) try session.appendChildLines(&.{.{ .spawned = .{ .child = "late", .work_id = "w-late", .data = "{\"kind\":\"persistent\"}" } }});
    try child.agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn_n } });
    try postTestReport(&app, &reporter, "SECOND_CHILD_REPORT");
    App.AgentsAppRuntime.takePosts(&app);
    try std.testing.expectEqual(@as(usize, 1), child.agent.worker.queuedPromptCount());

    const early = try child.agent.worker.tryTakeNextWork(std.heap.c_allocator);
    if (early) |work| {
        // Without the gate the report's turn begins before the commit.
        defer worker_runtime.freeWorkItem(std.heap.c_allocator, work);
        try std.testing.expect(!gated);
        try session.appendProgress(user_report, .{}, .{});
        try session.commitTurn(turn_n, language);
        try session.commitTurn(turn_report, language);
        return;
    }
    try std.testing.expect(gated);
    // The loop applies the finish: the app's own commit, which acknowledges it.
    var events = child.agent.worker.takeEvents();
    for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    events.deinit(std.heap.c_allocator);
    try std.testing.expect((try child.agent.worker.tryTakeNextWork(std.heap.c_allocator)) == null);
    try App.SessionAppRuntime.appendFinishedPrompt(&app, &child.agent, .{ .turn = turn_n });
    // The worker begins the report's turn and finishes it.
    const work = (try child.agent.worker.tryTakeNextWork(std.heap.c_allocator)).?;
    defer worker_runtime.freeWorkItem(std.heap.c_allocator, work);
    try std.testing.expect(std.mem.find(u8, work.prompt.prompt, "SECOND_CHILD_REPORT") != null);
    try session.appendProgress(user_report, .{}, .{});
    try session.commitTurn(turn_report, language);
}

test "a report that missed a finished turn starts no turn until the loop commits it, and the log shows no superseded turn" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    var tp: child_state.TestParent = undefined;
    try tp.init(alloc);
    defer tp.deinit();
    // A subagent is made during turn N, as a prompt's own work makes one.
    try runReportBetweenFinishAndCommit(alloc, &tp, true, true);
    try std.testing.expectEqual(@as(usize, 0), try countLogLines(alloc, &tp, "\"superseded\""));
    try std.testing.expectEqual(@as(usize, 0), try countLogLines(alloc, &tp, "turn_interrupted"));
    // The setup's turn, turn N, and the report's turn, each committed once.
    try std.testing.expectEqual(@as(usize, 3), try countLogLines(alloc, &tp, "turn_committed"));

    // A fork before turn N's prompt offers none of the subagents that turn made.
    // A superseded turn N is written again after them, so a fork before the
    // rewritten prompt offers them as if they came first.
    const session_adapter = @import("core/session/session_adapter.zig");
    const points = try tp.parent.forkPoints(alloc);
    defer session_adapter.Session.freeForkPoints(alloc, points);
    var turn_n: ?u64 = null;
    for (points) |point| if (std.mem.eql(u8, point.prompt, "turn N")) {
        turn_n = point.turn;
    };
    const offered = try tp.parent.forkChildren(alloc, turn_n.?);
    defer session_adapter.freeChildren(alloc, offered);
    try std.testing.expectEqual(@as(usize, 0), offered.len);
}

test "the same turns written without the gate supersede each other, which the log shows" {
    const alloc = std.testing.allocator;
    const child_state = @import("core/subagent/child_state.zig");
    var tp: child_state.TestParent = undefined;
    try tp.init(alloc);
    defer tp.deinit();
    try runReportBetweenFinishAndCommit(alloc, &tp, false, false);
    try std.testing.expect(try countLogLines(alloc, &tp, "\"superseded\"") > 0);
    try std.testing.expect(try countLogLines(alloc, &tp, "turn_interrupted") > 0);
}

test "installing a subagent's run sets its effort, keeps ultrafast only when main has it, and frees the last run" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    var resolver: @import("core/subagent/authority.zig").Resolver = undefined;
    app.main_agent.worker.agent_turn_settings.effort = types.ReasoningEffort.literal("low");
    app.main_agent.worker.agent_turn_settings.ultrafast_mode = false;
    app.main_agent.worker.agent_turn_settings.max_tool_result_bytes = 4321;

    try App.AgentsAppRuntime.installChildRun(&app, child, try testChildRun(alloc, &resolver, true, null));
    const settings = child.agent.worker.agent_turn_settings;
    try std.testing.expect(settings.effort.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expect(!settings.ultrafast_mode);
    try std.testing.expectEqual(@as(usize, 4321), settings.max_tool_result_bytes);

    app.main_agent.worker.agent_turn_settings.ultrafast_mode = true;
    try App.AgentsAppRuntime.installChildRun(&app, child, try testChildRun(alloc, &resolver, true, null));
    try std.testing.expect(child.agent.worker.agent_turn_settings.ultrafast_mode);
    try std.testing.expect(app.main_agent.child_run == null);
}

test "a subagent's view is rebuilt from its saved conversation without touching the screen" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");

    try app.shell.notebook.transcript.appendSlice(alloc, "main text\n");
    app.shell.command_output_render.styles.dim_style = "SCREEN_DIM";

    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("EARLIER_TASK") },
        .assistant = @constCast("EARLIER_ANSWER"),
    } }};
    const Body = struct {
        fn run(turns: []const types.HistoryTurn, a: *App, agent: *agents.Agent) anyerror!void {
            try App.SessionAppRuntime.rebuildChildView(a, agent, turns);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, @as([]const types.HistoryTurn, &history), Body.run);

    // The view holds the saved turn, to be published when it is painted.
    const view = &child.screen.transcript.notebook;
    var saw_task = false;
    var saw_answer = false;
    for (view.entries.items) |entry| switch (entry) {
        .user_turn => |user| saw_task = saw_task or std.mem.eql(u8, user.turn.text, "EARLIER_TASK"),
        .assistant_turn => saw_answer = true,
        else => {},
    };
    try std.testing.expect(saw_task);
    try std.testing.expect(saw_answer);
    try std.testing.expect(child.screen.transcript.installed_flow_unwritten);
    try std.testing.expectEqualStrings("main text\n", app.shell.notebook.transcript.items);
    try std.testing.expectEqualStrings("SCREEN_DIM", app.shell.command_output_render.styles.dim_style);
}

test "a subagent's rebuilt view keeps its prepared history for the screen's width" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const child = try addTestChildAgent(&app, "child-1");
    app.shell.layout = .{
        .rows = 24,
        .cols = 70,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };

    const history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("EARLIER_TASK") },
        .assistant = @constCast("EARLIER_ANSWER"),
    } }};
    const Body = struct {
        fn run(turns: []const types.HistoryTurn, a: *App, agent: *agents.Agent) anyerror!void {
            try App.SessionAppRuntime.rebuildChildView(a, agent, turns);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, @as([]const types.HistoryTurn, &history), Body.run);

    // The replay was prepared at the screen's width, so the view keeps it
    // for its first frame instead of preparing the history again.
    var cached_at_screen_width: usize = 0;
    for (child.screen.transcript.notebook.compact_transcript_source_cache.entries) |entry| {
        if (entry) |cached| {
            if (cached.cols == 70) cached_at_screen_width += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), cached_at_screen_width);
}

/// Adds a child with one saved turn and main text in the transcript, then builds
/// its first-run view. The child is on screen when `on_screen` is true.
fn buildFirstRunChild(alloc: std.mem.Allocator, app: *App, on_screen: bool) !*app_agents_runtime.ChildAgent {
    const child = try addTestChildAgent(app, "child-1");
    errdefer child.agent.session.agent.history.deinit(alloc);
    try child.agent.session.agent.history.append(alloc, .{ .interrupted = .{
        .user = .{ .text = @constCast("EARLIER_TASK") },
        .assistant = @constCast("EARLIER_ANSWER"),
    } });
    try app.shell.notebook.transcript.appendSlice(alloc, "main text\n");
    if (on_screen) app.agent_on_screen = child;

    const Body = struct {
        fn run(target: *app_agents_runtime.ChildAgent, a: *App, agent: *agents.Agent) anyerror!void {
            try App.AgentsAppRuntime.buildFirstRunView(a, agent, target);
        }
    };
    try App.AgentsAppRuntime.visit(app, child, child, Body.run);
    return child;
}

test "a subagent's first run builds its view and owes its rows until its first paint, hidden or on screen" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |on_screen| {
        var app = App{ .alloc = alloc };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        const child = try buildFirstRunChild(alloc, &app, on_screen);
        defer child.agent.session.agent.history.deinit(alloc);

        const view = &child.screen.transcript.notebook;
        var saw_task = false;
        for (view.entries.items) |entry| switch (entry) {
            .user_turn => |user| saw_task = saw_task or std.mem.eql(u8, user.turn.text, "EARLIER_TASK"),
            else => {},
        };
        try std.testing.expect(saw_task);
        try std.testing.expect(child.screen.transcript.installed_flow_unwritten);
        try std.testing.expect(child.view_built);
        try std.testing.expectEqualStrings("main text\n", app.shell.notebook.transcript.items);
    }
}

test "a theme change rewrites hidden agents' transcripts and paced text" {
    const alloc = std.testing.allocator;
    const shared_theme = @import("core/shared/theme.zig");
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.shell.layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 };
    const child = try addTestChildAgent(&app, "child-1");

    var dark = shared_theme.fx_dark;
    dark.name = "probe-dark";
    dark.inline_code_open = "\x1b[38;2;136;192;208m";
    var light = shared_theme.fx_light;
    light.name = "probe-light";
    light.inline_code_open = "\x1b[38;2;23;108;116m";

    const Fill = struct {
        fn run(_: void, a: *App, _: *agents.Agent) anyerror!void {
            _ = try a.shell.appendRawTranscriptEntryClassified(a.alloc, "\x1b[38;2;136;192;208mshown\x1b[39m\n", .tool_status);
            try a.pacer.enqueue(a.alloc, "\x1b[38;2;136;192;208mpaced\x1b[39m");
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, {}, Fill.run);
    _ = try app.shell.appendRawTranscriptEntryClassified(alloc, "\x1b[38;2;136;192;208mmain\x1b[39m\n", .tool_status);

    App.AgentsAppRuntime.retintHiddenScreens(&app, dark, light);

    try std.testing.expect(std.mem.find(u8, child.screen.transcript.notebook.transcript.items, "\x1b[38;2;23;108;116mshown") != null);
    try std.testing.expect(std.mem.find(u8, child.screen.pacer.pending.items, "\x1b[38;2;23;108;116mpaced") != null);
    // The agent on screen is the theme change's own work, not this one's.
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.transcript.items, "\x1b[38;2;136;192;208mmain") != null);
}

test "a hidden agent's turn that its own tick commits reaches the report queued behind it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const on_screen = try addTestChildAgent(&app, "on-screen");
    const hidden = try addTestChildAgent(&app, "hidden");
    try App.AgentsAppRuntime.show(&app, on_screen);

    // The hidden agent finished a turn, and its pacer still shows the text. A
    // report was posted meanwhile, with the history its loop had: one turn.
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("the finished prompt") },
        .assistant = @constCast("the finished answer"),
    } };
    const worker = &hidden.agent.worker;
    // `deinitChildren` leaves a worker to its owner. Its queue is allocated
    // with `c_allocator`, as `postAgentMessage` allocates it, and the turn the
    // tick commits lands in the agent's session and names its title.
    const gpa = std.heap.c_allocator;
    defer worker.deinit(gpa);
    defer hidden.agent.session_persistence.deinit(alloc);
    defer hidden.agent.session.deinit(alloc);
    defer hidden.agent.session_title.deinit(alloc);
    hidden.agent.session.max_history_turns = 8;
    worker.enableCommitGate();
    worker.worker_processing = true;
    worker.active_turn_id = 9;
    worker.direct_steering_closed = true;
    try worker.pushEvent(gpa, .{ .assistant_presentation = .{ .text = @constCast("still showing") } });
    try worker.pushEvent(gpa, .{ .finish_prompt = &.{ .turn = turn } });
    const earlier = try gpa.alloc(types.HistoryTurn, 1);
    earlier[0] = .{ .assistant = .{
        .user = .{ .text = try gpa.dupe(u8, "earlier prompt") },
        .assistant = try gpa.dupe(u8, "earlier answer"),
    } };
    try worker.postMail(gpa, .{
        .author = .child,
        .prompt = try gpa.dupe(u8, "a report"),
        .images = &.{},
        .model = try gpa.dupe(u8, "test-model"),
        .api_key = try gpa.dupe(u8, "test-key"),
        .permission_mode = .auto,
        .history = earlier,
        .grants = try gpa.alloc(types.PermissionGrant, 0),
    });
    worker.finishProcessing();
    try std.testing.expectEqual(@as(u32, 1), worker.queued_history_owed);

    // The agent's own tick drains and commits the turn immediately even while
    // paced presentation remains deferred, so the report starts with it.
    try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);
    try std.testing.expect(hidden.screen.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(usize, 1), hidden.agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), worker.unacknowledged_finishes);

    // The report starts with the turn the tick committed, after the earlier one.
    const work = (try worker.tryTakeNextWork(gpa)) orelse return error.TestExpectedReportToStart;
    defer worker_runtime.freeWorkItem(gpa, work);
    try std.testing.expectEqual(@as(usize, 2), work.prompt.history.len);
    try std.testing.expectEqualStrings("earlier answer", work.prompt.history[0].assistant.assistant);
    try std.testing.expectEqualStrings("the finished answer", work.prompt.history[1].assistant.assistant);

    // Subsequent frame ticks drain the hidden agent's paced presentation cleanly.
    var now_ns: i128 = io_mod.nanoTimestamp();
    var ticks: usize = 0;
    while (hidden.screen.pacer.hasPending()) : (ticks += 1) {
        try std.testing.expect(ticks < 1_000);
        now_ns += assistant_pacer.reveal_frame_ns;
        try App.AgentsAppRuntime.tickChildren(&app, {}, App.tickAgentInContext);
        try hidden.screen.pacer.tick(alloc, now_ns, .{
            .emit_ctx = &app,
            .emit_fn = struct {
                fn emit(_: *anyopaque, _: []const u8) anyerror!void {}
            }.emit,
            .finish_ctx = &app,
            .finish_fn = struct {
                fn finish(_: *anyopaque, _: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
                    return .committed;
                }
            }.finish,
        });
    }
    try std.testing.expect(hidden.screen.pacer.deferred_presentation == null);
    try std.testing.expect(!hidden.screen.pacer.hasPending());
}

test "a theme change leaves hidden agents alone while a scrollback handoff is pending" {
    const alloc = std.testing.allocator;
    const shared_theme = @import("core/shared/theme.zig");
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    app.shell.layout = .{ .cols = 80, .rows = 24, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 };
    const child = try addTestChildAgent(&app, "child-1");

    var dark = shared_theme.fx_dark;
    dark.name = "probe-dark";
    dark.inline_code_open = "\x1b[38;2;136;192;208m";
    var light = shared_theme.fx_light;
    light.name = "probe-light";
    light.inline_code_open = "\x1b[38;2;23;108;116m";

    const Fill = struct {
        fn run(_: void, a: *App, _: *agents.Agent) anyerror!void {
            _ = try a.shell.appendRawTranscriptEntryClassified(a.alloc, "\x1b[38;2;136;192;208mshown\x1b[39m\n", .tool_status);
        }
    };
    try App.AgentsAppRuntime.visit(&app, child, {}, Fill.run);

    // Swapping a transcript in now would trip swapSlot's handoff assertion.
    app.shell.pending_session_scrollback_handoff = .{ .remaining_rows = 1, .total_rows = 2, .terminal_cols = 80, .terminal_rows = 24 };
    defer app.shell.pending_session_scrollback_handoff = null;
    App.AgentsAppRuntime.retintHiddenScreens(&app, dark, light);

    try std.testing.expect(std.mem.find(u8, child.screen.transcript.notebook.transcript.items, "\x1b[38;2;136;192;208mshown") != null);
}

test "wait card: a hidden subagent's wait is lent to the view that owns it, and no other tree's view shows it" {
    const alloc = std.testing.allocator;
    // A switch writes the tab title, so keep it off the test runner's stdout.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    const instance = try addTestInstanceAgent(&app, "instance-id");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent, &instance.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // Main's screen owns the subagent, so it shows the wait under its name,
    // and the card keeps the reason without the keys.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    try std.testing.expect(app.main_agent.wait_card_prompt.isActive());
    try std.testing.expectEqualStrings("writer", app.main_agent.wait_card_prompt.nameText());
    try std.testing.expectEqualStrings("The provider rejected this request", app.main_agent.wait_card_prompt.reasonText());
    // The card takes the keys, so the subagent's own prompt stays empty.
    try std.testing.expect(!writer.agent.question_prompt.isActive());

    // The footer does not name it, and the row does not ask the busy state.
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", app.hiddenAgentWaitingNote(&buf));
    try std.testing.expectEqual(app_agents_runtime.Busiest.working, App.AgentsAppRuntime.busiest(&app));

    // An instance's view holds its own tree, so the switch gives the card
    // back and that view shows nothing of it. The footer names it there.
    try App.AgentsAppRuntime.show(&app, instance);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!instance.agent.wait_card_prompt.isActive());
    try std.testing.expectEqualStrings("writer needs you", app.hiddenAgentWaitingNote(&buf));
    try std.testing.expectEqual(app_agents_runtime.Busiest.needs_you, App.AgentsAppRuntime.busiest(&app));

    // Back on main's screen the same wait is lent again.
    try App.AgentsAppRuntime.show(&app, null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
}

test "wait card: a newer wait, or a wait that ended, returns the copy" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);

    // The subagent raises a newer wait before the view lets the old one go.
    // The copy no longer matches its stamp, so it goes back, and the next
    // lend shows the newer wait.
    testLiveWait(&app, writer, testWaitStatus(.content_filter, "Blocked by the content filter \u{b7} press Esc and rephrase"));
    try std.testing.expectEqual(@as(u64, 2), writer.wait_asked);
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    try std.testing.expectEqual(@as(u64, 2), app.main_agent.wait_card_prompt.asked);
    try std.testing.expectEqualStrings("Blocked by the content filter", app.main_agent.wait_card_prompt.reasonText());

    // The wait ends by itself: the row clears and the card follows it.
    _ = writer.screen.transcript.notebook.worker_status.clear();
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
}

test "wait card: the view's own prompt and the alternate screen return the copy" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.sign_in, "Sign-in expired \u{b7} waiting 12s \u{b7} next try in 8s"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);

    // The view gets a question of its own: the card yields the footer first.
    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try app.main_agent.question_prompt.syncFrom(alloc, &entries);
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    try std.testing.expect(app.main_agent.question_prompt.isActive());
    // Nothing is lent over the view's own prompt.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
    app.main_agent.question_prompt.discard(alloc, "test");

    // The alternate screen takes the terminal: the card goes back, and
    // nothing is lent until it closes.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    app.terminal.alternate_screen_owner = .full_transcript;
    defer app.terminal.alternate_screen_owner = .none;
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);

    // When it closes, the same wait is lent again with its countdown.
    app.terminal.alternate_screen_owner = .none;
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    try std.testing.expectEqualStrings("waiting 12s \u{b7} next try in 8s", app.main_agent.wait_card_prompt.detailText());
}

test "wait card: a row left by a finished turn never shows, and a live one does" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);

    // The turn ends and leaves its row behind: the card goes with the turn,
    // so a cancelled request never keeps a card in the view.
    writer.agent.worker.worker_processing = false;
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());

    // A turn that waits again is live again, so the card returns.
    writer.agent.worker.worker_processing = true;
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
}

test "wait card: the view holds only what it was lent, and the footer asks for the rest" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    const reader = try addTestChildAgent(&app, "reader-id");
    reader.name = try alloc.dupe(u8, "reader");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent, &reader.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    testLiveWait(&app, reader, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // One item at a time: the older wait is shown, and the other is still
    // the footer's to name.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    try std.testing.expect(App.AgentsAppRuntime.viewShows(&app, writer));
    try std.testing.expect(!App.AgentsAppRuntime.viewShows(&app, reader));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("reader needs you", app.hiddenAgentWaitingNote(&buf));

    // A lent approval and a lent question are what the view holds too.
    _ = App.AgentsAppRuntime.returnWaitCard(&app);
    try std.testing.expect(!App.AgentsAppRuntime.viewShows(&app, writer));
    _ = try writer.agent.approval_prompt.syncRequest(alloc, .{ .id = 7, .label = "shell ls", .origin = .{ .subagent = "writer" } });
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.approval_lender == writer);
    try std.testing.expect(App.AgentsAppRuntime.viewShows(&app, writer));
    _ = App.AgentsAppRuntime.returnApproval(&app);
    // The returned approval is live in writer's own prompt again, so it must
    // go before the question can be the oldest item of the tree.
    writer.agent.approval_prompt.clear(alloc);
    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
    try reader.agent.question_prompt.syncFrom(alloc, &entries);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.question_lender == reader);
    try std.testing.expect(App.AgentsAppRuntime.viewShows(&app, reader));
    _ = App.AgentsAppRuntime.returnQuestion(&app);
    reader.agent.question_prompt.discard(alloc, "test");

    // Nothing lent means the view holds nothing of either child.
    try std.testing.expect(!App.AgentsAppRuntime.viewShows(&app, writer));
    try std.testing.expect(!App.AgentsAppRuntime.viewShows(&app, reader));
    try std.testing.expect(app.hiddenAgentWaitingNote(&buf).len > 0);
}

test "wait card: deinit gives the card back before a child's screen is freed" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    try std.testing.expectEqualStrings("writer", app.main_agent.wait_card_prompt.nameText());

    // The view's copy points at the child that is about to be freed, so the
    // deinit gives it back first.
    for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    }
    App.AgentsAppRuntime.deinitChildren(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    try std.testing.expectEqualStrings("", app.main_agent.wait_card_prompt.nameText());
}

test "wait card: each choice reaches the subagent that waits" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);

    // Retry asks that subagent's worker for another send, and no other.
    try std.testing.expect(try App.AgentsAppRuntime.answerWaitCard(&app, .retry));
    try std.testing.expect(writer.agent.worker.recovery_continue_requested.load(.seq_cst));
    try std.testing.expect(!app.main_agent.worker.recovery_continue_requested.load(.seq_cst));
    try std.testing.expect(app.wait_card_lender == null);
    // The answer arms the Enter guard, so the draft the card hid is safe.
    try std.testing.expect(app.wait_card_enter_guard.armed);

    // Cancel ends that subagent's turn, and nothing of the screen's work.
    app.wait_card_enter_guard = .{};
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);
    try std.testing.expect(try App.AgentsAppRuntime.answerWaitCard(&app, .cancel));
    try std.testing.expect(writer.agent.worker.worker_cancel_requested.load(.seq_cst));
    try std.testing.expect(!app.main_agent.worker.worker_cancel_requested.load(.seq_cst));

    // Open puts that subagent's own screen on, as its row would.
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(try App.AgentsAppRuntime.answerWaitCard(&app, .open_screen));
    try std.testing.expect(app.agent_on_screen == writer);
    try App.AgentsAppRuntime.show(&app, null);

    // Stop goes through the close path. This app has no host, so the close is
    // dropped with a trace; the card is gone either way, and the real close
    // is what S5 exercises.
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(try App.AgentsAppRuntime.answerWaitCard(&app, .stop));
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
}

test "wait card: a cancel of a subagent's failed request saves that its line asks nothing" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    writer.agent.worker.active_turn_id = 7;
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);

    // The card shows the subagent's failed request, so its turn's saved end
    // keeps the line its own screen's Esc would show, and a resume shows it.
    try std.testing.expect(try App.AgentsAppRuntime.answerWaitCard(&app, .cancel));
    try std.testing.expect(writer.agent.worker.worker_cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(types.CancelQuestion.none, writer.agent.worker.cancelQuestion(7));
}

test "wait card: the Enter after an answer reaches a picker that opened meanwhile" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    const input = @import("core/app/app_input_runtime.zig").Runtime(App);

    // Nothing holds the keys: the Enter beside the card's answer is dropped.
    app.wait_card_enter_guard.arm();
    try std.testing.expect(input.dropEnterAfterCardAnswer(&app, &app.main_agent, '\r'));
    // And only that one: the next Enter is the person's own.
    try std.testing.expect(!input.dropEnterAfterCardAnswer(&app, &app.main_agent, '\r'));

    // A question prompt opens in between: that Enter is its own, so it goes
    // through whole, and the guard is spent either way.
    app.wait_card_enter_guard.arm();
    const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};
    try app.main_agent.question_prompt.syncFrom(alloc, &entries);
    try std.testing.expect(app.main_agent.question_prompt.isActive());
    try std.testing.expect(!input.dropEnterAfterCardAnswer(&app, &app.main_agent, '\r'));
    try std.testing.expect(!app.wait_card_enter_guard.armed);

    // With the prompt gone, a fresh answer's Enter is dropped again: the
    // prompt spent the guard, not the rule.
    app.main_agent.question_prompt.discard(alloc, "test");
    app.wait_card_enter_guard.arm();
    try std.testing.expect(input.dropEnterAfterCardAnswer(&app, &app.main_agent, '\r'));
}

test "wait card: the sign-in wait is read for the subagent, not the screen" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const signer = try addTestChildAgent(&app, "signer-id");
    signer.name = try alloc.dupe(u8, "signer");
    defer for ([_]*agents.Agent{ &app.main_agent, &signer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };

    // The child waits for a sign-in; the screen waits for nothing.
    signer.agent.worker.worker_processing = true;
    signer.screen.transcript.notebook.worker_status.set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
    try std.testing.expect(App.AgentsAppRuntime.agentWaitsForSignIn(&app, &signer.agent));
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &app.main_agent));

    // And the other way: the screen's sign-in wait is not the child's.
    _ = signer.screen.transcript.notebook.worker_status.clear();
    app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
    defer _ = app.shell.worker_status_state().clear();
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &signer.agent));
    try std.testing.expect(App.AgentsAppRuntime.agentWaitsForSignIn(&app, &app.main_agent));
}

test "Enter on a composer that sends nothing answers a request that waits for the user, and clears the blanks and a stray image" {
    const alloc = std.testing.allocator;
    const pasted = @import("core/input/pasted_blocks.zig");
    // A blank paste shows as its placeholder, and an image staged without one shows nothing: neither sends anything.
    for ([_]enum { blank_paste, stray_image }{ .blank_paste, .stray_image }) |case| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer app.main_agent.pending_images.deinit(alloc);
        defer app.clearPendingImages(&app.main_agent);
        app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user });
        defer _ = app.shell.worker_status_state().clear();
        switch (case) {
            .blank_paste => {
                var buf: [64]u8 = undefined;
                const placeholder = try pasted.formatPlaceholder(&buf, 1, 3);
                try app.input_runtime.edit_state.setText(alloc, placeholder);
                try app.input_runtime.entities.pasted_blocks.append(alloc, .{
                    .id = 1,
                    .text = try alloc.dupe(u8, "\n  \n\t\n"),
                    .line_count = 3,
                    .span = .{ .raw_start = 0, .raw_end = placeholder.len },
                });
            },
            .stray_image => try app.main_agent.pending_images.append(alloc, .{
                .id = 2,
                .path = try alloc.dupe(u8, "/tmp/2.png"),
                .media_type = try alloc.dupe(u8, "image/png"),
            }),
        }

        try sendTerminalBytes(&app, "\r");

        try std.testing.expect(app.main_agent.worker.recovery_continue_requested.load(.seq_cst));
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.pending_images.items.len);
    }
}

test "a hidden first instance reads and sets its own fast mode while another instance is on show" {
    const alloc = std.testing.allocator;
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    // As a switch to the second instance leaves them: the first instance's
    // mode waits in its slot, and the app holds the mode of the one on show.
    app.main_screen.fast_mode = true;
    app.fast_mode = false;
    app.agent_on_screen = second;
    app.screen_owner = &second.agent;
    defer {
        app.agent_on_screen = null;
        app.screen_owner = null;
    }

    try std.testing.expect(app.fastModeOf(&app.main_agent));
    app.setFastModeFor(&app.main_agent, false);
    try std.testing.expect(!app.main_screen.fast_mode);
    try std.testing.expect(!app.fastModeOf(&app.main_agent));
    // The instance on show keeps its own mode.
    app.fast_mode = true;
    app.setFastModeFor(&app.main_agent, false);
    try std.testing.expect(app.fast_mode);
    try std.testing.expect(app.fastModeOf(&second.agent));
}

test "wait card: a hidden first instance's sign-in wait is read from its own slot" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    app.agent_on_screen = second;
    app.screen_owner = &second.agent;
    defer {
        app.agent_on_screen = null;
        app.screen_owner = null;
    }

    // The first instance waits for a sign-in in its own slot; the instance on show waits for nothing.
    app.main_screen.transcript.notebook.worker_status.set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
    try std.testing.expect(App.AgentsAppRuntime.agentWaitsForSignIn(&app, &app.main_agent));
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &second.agent));
    _ = app.main_screen.transcript.notebook.worker_status.clear();
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &app.main_agent));
}

test "credits: /credits asks the provider of the instance on show, not the first instance's" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    try app.provider_selection.replaceSelection(.codex, "gpt-5.4-mini");
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    try giveTestPreferences(alloc, second, "google/gemini-4-neon");
    defer if (second.agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    app.agent_on_screen = second;
    app.screen_owner = &second.agent;
    defer {
        app.agent_on_screen = null;
        app.screen_owner = null;
    }

    const gateway = app.providerCredits(.gateway) orelse return error.TestExpectedGatewayCredits;
    try std.testing.expect(gateway.fetch_fn == app.creditsProvider().fetch_fn);
}

test "an instance's title, image reads, and safety review use its own provider, not the first instance's" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer Permission.deinitSessionGrants(&app, &app.main_agent);
    const second = try addTestChildAgent(&app, "second");
    defer App.AgentsAppRuntime.shutdownChildren(&app);
    second.agent.role = .instance;
    Permission.initMode(&app, &second.agent, .auto);
    // `shutdownChildren` frees the preferences with the instance.
    try giveTestPreferences(alloc, second, "openai/gpt-5");

    const Case = struct { first: model_provider.ProviderId, first_model: []const u8, second: model_provider.ProviderId };
    const Served = struct { agent: *agents.Agent, provider: model_provider.ProviderId };
    for ([_]Case{
        .{ .first = .codex, .first_model = "gpt-5.4-mini", .second = .gateway },
        .{ .first = .gateway, .first_model = "openai/gpt-5", .second = .codex },
    }) |case| {
        try app.provider_selection.replaceSelection(case.first, case.first_model);
        second.agent.session_persistence.session_preferences.?.provider = case.second;
        for ([_]Served{
            .{ .agent = &app.main_agent, .provider = case.first },
            .{ .agent = &second.agent, .provider = case.second },
        }) |served| {
            const bundle = app.providerSet().select(served.provider);
            try std.testing.expectEqualStrings(bundle.title_model.?, app.sessionTitleModel(served.agent).?);
            try std.testing.expect(bundle.agent_stream_or_unavailable().stream_fn == app.agentStreamProvider(served.agent).stream_fn);
            const ctx = tuiToolContext(&app, served.agent);
            try std.testing.expect(bundle.agent_stream_or_unavailable().stream_fn == ctx.agent_stream_provider.stream_fn);
            try std.testing.expect(bundle.permission_reviewer.?.review_fn == ctx.permission_reviewer_provider.?.review_fn);
        }
    }
}

test "wait card: a closed first instance reads no sign-in wait, and the instance on show still does" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    app.instances.first_open = false;
    app.agent_on_screen = second;
    app.screen_owner = &second.agent;
    defer {
        app.agent_on_screen = null;
        app.screen_owner = null;
    }

    app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
    defer _ = app.shell.worker_status_state().clear();
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &app.main_agent));
    try std.testing.expect(App.AgentsAppRuntime.agentWaitsForSignIn(&app, &second.agent));
}

test "wait card: a closed first instance's sign-in wait stays unread in its own slot" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const second = try addTestChildAgent(&app, "second");
    second.agent.role = .instance;
    app.instances.first_open = false;
    app.agent_on_screen = second;
    app.screen_owner = &second.agent;
    defer {
        app.agent_on_screen = null;
        app.screen_owner = null;
    }

    app.main_screen.transcript.notebook.worker_status.set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
    defer _ = app.main_screen.transcript.notebook.worker_status.clear();
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &app.main_agent));
    try std.testing.expect(!App.AgentsAppRuntime.agentWaitsForSignIn(&app, &second.agent));
}

test "wait card: a model change from the card targets the subagent and keeps the screen's mode" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == writer);

    // The picker opens for that subagent, and the composer holds its command.
    try std.testing.expect(try App.AgentsAppRuntime.answerWaitCard(&app, .change_model));
    try std.testing.expect(app.model_choice_target == &writer.agent);
    try std.testing.expect(std.mem.startsWith(u8, app.input_runtime.edit_state.input.items, "/model "));

    // The fast mode belongs to the agent the picker changes: a hidden
    // subagent's keeps to its slot, and the screen's stays as it was.
    app.fast_mode = false;
    writer.screen.fast_mode = true;
    try std.testing.expect(App.AgentsAppRuntime.fastModeOf(&app, &writer.agent));
    App.AgentsAppRuntime.setFastModeFor(&app, &writer.agent, false);
    try std.testing.expect(!writer.screen.fast_mode);
    try std.testing.expect(!app.fast_mode);
    App.AgentsAppRuntime.setFastModeFor(&app, &app.main_agent, true);
    try std.testing.expect(app.fast_mode);
    try std.testing.expect(!App.AgentsAppRuntime.fastModeOf(&app, &writer.agent));
}

test "wait card: the picker opened for the subagent's wait keeps the card out of the view" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == payer);

    // The picker opens for that subagent: it stands where the card would,
    // so the card yields the footer and is not lent over it.
    try app.openModelPickerFor(&payer.agent);
    try std.testing.expect(app.model_choice_target == &payer.agent);
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
}

test "wait card: the card comes back with its choices once the picker closes without a choice" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    try app.openModelPickerFor(&payer.agent);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);

    // The picker still holds the composer, so its target stays.
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);
    try std.testing.expect(app.model_choice_target == &payer.agent);

    // The person leaves the picker without a choice: Esc dismisses it this
    // way, and the card returns with the choices its own screen offers.
    app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .model);
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);
    try std.testing.expect(app.model_choice_target == null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == payer);
    try std.testing.expect(app.main_agent.wait_card_prompt.isActive());
    try std.testing.expectEqualStrings("payer", app.main_agent.wait_card_prompt.nameText());
}

test "wait card: Ctrl+C over the card's model picker gives back a draft that reads /model and the card returns" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    try app.input_runtime.edit_state.setText(alloc, "/model claude");
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    try app.openModelPickerFor(&payer.agent);
    try std.testing.expect(app.model_choice_target == &payer.agent);

    try app.handleTerminalInputByte(3);

    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
    try std.testing.expectEqualStrings("/model claude", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.model_choice_target == null);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == payer);
}

test "Ctrl+X over main's card model picker gives the draft back before the agent list sets it aside" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    _ = try addTestChildAgent(&app, "other");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // Main's own card "Change model" sets the draft aside and lends the
    // composer to the picker (`workerBridgeOpenModelPicker`).
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(alloc, "/model ");

    try sendTerminalBytes(&app, "\x18");

    try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.instances.agents_menu.draft.?.edit.input.items);

    // Ctrl+X again closes the list, and the draft is back.
    try sendTerminalBytes(&app, "\x18");
    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
}

test "wait card: Ctrl+X over the card's model picker gives the draft back and clears the picker's target" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    try app.openModelPickerFor(&payer.agent);

    try sendTerminalBytes(&app, "\x18");
    // The next tick settles the picker's target.
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);

    try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expect(app.model_choice_target == null);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.instances.agents_menu.draft.?.edit.input.items);

    try sendTerminalBytes(&app, "\x18");
    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
}

test "a subagent's model picker that opens over the agent list closes the list and sets the draft aside, not the list's search" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // Ctrl+X reached fx in the same read as the card's "Switch to another
    // model", so the list is open, its search empty, when the subagent's
    // worker asks for the picker.
    try sendTerminalBytes(&app, "\x18");
    try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

    try handlers.open_model_picker(handlers.ctx);

    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expect(app.model_choice_target == &payer.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a worker's Google API key prompt stays out of a card's model picker" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(alloc, "/model cl");
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&app.main_agent);

    try handlers.open_google_api_key_picker(handlers.ctx);

    try std.testing.expect(!app.auth.picker_active);
    try std.testing.expectEqualStrings("/model cl", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a subagent's Google API key prompt that opens over the agent list closes the list, so Ctrl+C reaches the prompt" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // Ctrl+X reached fx in the same read as the card's "Use a Gemini API
    // key", so the list is open when the subagent's worker asks for the
    // key prompt.
    try sendTerminalBytes(&app, "\x18");
    try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

    try handlers.open_google_api_key_picker(handlers.ctx);

    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expect(app.instances.agents_menu.draft == null);
    try std.testing.expect(app.auth.picker_active);
    try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
    // The list gave the draft back, and the prompt set it aside.
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);

    // Ctrl+C is the prompt's, not a list's left open over it.
    try sendTerminalBytes(&app, "\x03");
    try std.testing.expect(!app.auth.picker_active);
}

test "a worker's Google API key prompt sets the draft aside, text and image, and gives it back once when Esc, Ctrl+C, a saved key, or a failed save closes it" {
    const alloc = std.testing.allocator;
    const Close = enum { escape, ctrl_c, saved_key, failed_save };
    for ([_]bool{ false, true }) |with_image| {
        for (std.enums.values(Close)) |close| {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.main_agent.pending_images.deinit(alloc);
            defer app.clearPendingImages(&app.main_agent);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            const payer = try addTestChildAgent(&app, "payer-id");
            payer.name = try alloc.dupe(u8, "payer");
            const draft = if (with_image) "look [Image #1]" else "keep my draft";
            try app.input_runtime.textReplacementState().replace(alloc, draft);
            if (with_image) {
                try app.input_runtime.entities.image_tokens.append(alloc, .{ .span = .{ .raw_start = 5, .raw_end = 15 }, .id = 1 });
                try app.main_agent.pending_images.append(alloc, .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/main.png"), .media_type = try alloc.dupe(u8, "image/png") });
            }
            const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

            try handlers.open_google_api_key_picker(handlers.ctx);

            // The prompt's line borrows the composer, and the draft waits aside.
            try std.testing.expect(app.auth.picker_active);
            try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqualStrings(draft, app.input_runtime.model_picker_draft.?.draft.edit.input.items);
            // The key's bytes are the field's, so the draft stays aside.
            try sendTerminalBytes(&app, "AIza");
            try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
            try std.testing.expect(app.input_runtime.model_picker_draft != null);

            switch (close) {
                .escape => try sendTerminalBytes(&app, "\x1b[27u"),
                .ctrl_c => try sendTerminalBytes(&app, "\x03"),
                .saved_key, .failed_save => {
                    // Enter leaves the field as this does and hands the key
                    // to a save worker. `running` stands for that worker,
                    // which writes the profile's key store, so the test does
                    // not start it.
                    app.auth.cancelInlineApiKeyEntry(alloc);
                    app.auth.api_key_save.running = true;
                    try App.AuthAppRuntime.collectApiKeySaveFacts(&app, &app.main_agent);
                    // While the key saves, the line stays to say so.
                    try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
                    try std.testing.expect(app.input_runtime.model_picker_draft != null);
                    // A failed save ends with the store's error, as the
                    // worker leaves it when the profile cannot take the key.
                    if (close == .failed_save) app.auth.api_key_save.outcome = .gemini_store_failed;
                    app.auth.api_key_save.running = false;
                },
            }
            // The next tick takes the save's end and retires the key column.
            try App.AuthAppRuntime.collectApiKeySaveFacts(&app, &app.main_agent);
            try std.testing.expect(app.auth.api_key_save.outcome == null);

            try std.testing.expect(!app.auth.picker_active);
            try std.testing.expect(!app.input_runtime.picker.key_field_open);
            try std.testing.expect(app.input_runtime.model_picker_draft == null);
            try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
            const images: usize = if (with_image) 1 else 0;
            try std.testing.expectEqual(images, app.input_runtime.entities.image_tokens.items.len);
            try std.testing.expectEqual(images, app.main_agent.pending_images.items.len);

            // Once: a later tick keeps the draft as it is.
            try App.AuthAppRuntime.collectApiKeySaveFacts(&app, &app.main_agent);
            try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(images, app.input_runtime.entities.image_tokens.items.len);
        }
    }
}

test "a worker's Google API key prompt that runs out of memory as it opens closes its key field and gives the draft back, text and image" {
    const testing_allocator = @import("core/shared/testing_allocator.zig");
    for ([_]bool{ false, true }) |with_image| {
        var fail_after: usize = 0;
        while (true) : (fail_after += 1) {
            var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
            const alloc = once.allocator();
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.main_agent.pending_images.deinit(alloc);
            defer app.clearPendingImages(&app.main_agent);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            const payer = try addTestChildAgent(&app, "payer-id");
            payer.name = try alloc.dupe(u8, "payer");
            const draft = if (with_image) "look [Image #1]" else "keep my draft";
            try app.input_runtime.textReplacementState().replace(alloc, draft);
            if (with_image) {
                try app.input_runtime.entities.image_tokens.append(alloc, .{ .span = .{ .raw_start = 5, .raw_end = 15 }, .id = 1 });
                try app.main_agent.pending_images.append(alloc, .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/main.png"), .media_type = try alloc.dupe(u8, "image/png") });
            }
            const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

            once.fail_index = once.index + fail_after;
            const opened = handlers.open_google_api_key_picker(handlers.ctx);
            const induced = once.induced;
            once.fail_index = std.math.maxInt(usize);

            const images: usize = if (with_image) 1 else 0;
            if (opened) |_| {
                try std.testing.expect(app.auth.apiKeyEntryActive());
                try std.testing.expect(app.input_runtime.picker.key_field_open);
                try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
                try std.testing.expectEqualStrings(draft, app.input_runtime.model_picker_draft.?.draft.edit.input.items);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(!app.auth.apiKeyEntryActive());
                try std.testing.expect(!app.input_runtime.picker.key_field_open);
                try std.testing.expect(app.input_runtime.model_picker_draft == null);
                try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
                try std.testing.expectEqual(images, app.input_runtime.entities.image_tokens.items.len);
                try std.testing.expectEqual(images, app.main_agent.pending_images.items.len);
            }
            if (!induced) break;
        }
    }
}

test "a model picker that runs out of memory as it opens, for main's worker, a subagent's, or a card, gives the draft back, text and image, and lets go of its agent" {
    const testing_allocator = @import("core/shared/testing_allocator.zig");
    const Opener = enum { main_worker, subagent_worker, card };
    for (std.enums.values(Opener)) |opener| {
        for ([_]bool{ false, true }) |with_image| {
            var fail_after: usize = 0;
            while (true) : (fail_after += 1) {
                var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
                const alloc = once.allocator();
                var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
                defer sink.close(io_mod.getIo());
                var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
                defer app.shell.deinit(alloc);
                defer app.pacer.deinit(alloc);
                defer app.input_runtime.deinit(alloc);
                defer app.main_agent.pending_images.deinit(alloc);
                defer app.clearPendingImages(&app.main_agent);
                defer App.AgentsAppRuntime.deinitChildren(&app);
                const payer = try addTestChildAgent(&app, "payer-id");
                payer.name = try alloc.dupe(u8, "payer");
                const draft = if (with_image) "look [Image #1]" else "keep my draft";
                try app.input_runtime.textReplacementState().replace(alloc, draft);
                if (with_image) {
                    try app.input_runtime.entities.image_tokens.append(alloc, .{ .span = .{ .raw_start = 5, .raw_end = 15 }, .id = 1 });
                    try app.main_agent.pending_images.append(alloc, .{ .id = 1, .path = try alloc.dupe(u8, "/tmp/main.png"), .media_type = try alloc.dupe(u8, "image/png") });
                }
                const main_handlers = app_callbacks.Bindings(App).workerEventHandlers(&app.main_agent);
                const payer_handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

                once.fail_index = once.index + fail_after;
                const opened = switch (opener) {
                    .main_worker => main_handlers.open_model_picker(main_handlers.ctx),
                    .subagent_worker => payer_handlers.open_model_picker(payer_handlers.ctx),
                    .card => app.openModelPickerFor(&payer.agent),
                };
                const induced = once.induced;
                once.fail_index = std.math.maxInt(usize);

                const images: usize = if (with_image) 1 else 0;
                if (opened) |_| {
                    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
                    try std.testing.expectEqualStrings(draft, app.input_runtime.model_picker_draft.?.draft.edit.input.items);
                    const target: @TypeOf(app.model_choice_target) = if (opener == .main_worker) null else &payer.agent;
                    try std.testing.expect(app.model_choice_target == target);
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                    try std.testing.expect(app.model_choice_target == null);
                    try std.testing.expect(app.input_runtime.model_picker_draft == null);
                    try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
                    try std.testing.expectEqual(images, app.input_runtime.entities.image_tokens.items.len);
                    try std.testing.expectEqual(images, app.main_agent.pending_images.items.len);
                }
                if (!induced) break;
            }
        }
    }
}

test "an edit that removes a worker's Google API key line while the key saves gives back a /provider or /login draft, and the save's end keeps it" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "/provider vercel", "/login vercel" }) |draft| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        const payer = try addTestChildAgent(&app, "payer-id");
        payer.name = try alloc.dupe(u8, "payer");
        try app.input_runtime.textReplacementState().replace(alloc, draft);
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

        try handlers.open_google_api_key_picker(handlers.ctx);
        try sendTerminalBytes(&app, "AIza");
        // Enter leaves the field and hands the key to a save worker;
        // `running` stands for that worker, as in the test above.
        app.auth.cancelInlineApiKeyEntry(alloc);
        app.auth.api_key_save.running = true;
        try App.AuthAppRuntime.collectApiKeySaveFacts(&app, &app.main_agent);
        try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);

        // Ctrl+U removes the line while the key saves.
        try sendTerminalBytes(&app, "\x15");
        try std.testing.expect(app.input_runtime.model_picker_draft == null);
        try std.testing.expect(!app.input_runtime.picker.key_field_open);
        try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);

        app.auth.api_key_save.running = false;
        try App.AuthAppRuntime.collectApiKeySaveFacts(&app, &app.main_agent);
        try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
        try App.AuthAppRuntime.collectApiKeySaveFacts(&app, &app.main_agent);
        try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
    }
}

test "a worker's Google API key prompt closes /effort and /usage, which give back the draft they set aside" {
    const alloc = std.testing.allocator;
    const Menu = enum { effort, usage };
    for ([_]Menu{ .effort, .usage }) |menu| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
        switch (menu) {
            .effort => try app.input_runtime.openEffortMenu(alloc, "openai/gpt-5", .{}, .auto),
            .usage => {
                app.input_runtime.stashUsageDraft();
                app.input_runtime.usage_menu.active = true;
            },
        }
        try app.input_runtime.textReplacementState().replace(alloc, "lo");
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(&app.main_agent);

        try handlers.open_google_api_key_picker(handlers.ctx);

        try std.testing.expect(!app.input_runtime.effort_menu.active);
        try std.testing.expect(!app.input_runtime.usage_menu.active);
        try std.testing.expect(app.input_runtime.effort_menu_draft == null);
        try std.testing.expect(app.input_runtime.usage_draft == null);
        try std.testing.expect(app.auth.picker_active);
        try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    }
}

test "a worker's model picker that opens over /help closes it and sets the draft aside" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // A shortcut bound to /help opened help over the draft, and help is
    // still open when the card's "Switch to another model" asks for the
    // picker.
    app.input_runtime.openHelpMenu();
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

    try handlers.open_model_picker(handlers.ctx);

    // Help no longer takes Enter ahead of the picker.
    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expect(app.model_choice_target == &payer.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a hidden subagent's model picker closes the session picker open on main's screen" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    app.main_agent.session_persistence.session_picker.active = true;
    // The subagent's events run with it as the screen's owner
    // (`visitScreen`), while main and main's composer stay on screen.
    app.screen_owner = &payer.agent;
    defer app.screen_owner = null;
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

    try handlers.open_model_picker(handlers.ctx);

    try std.testing.expect(!app.main_agent.session_persistence.session_picker.active);
    try std.testing.expect(app.model_choice_target == &payer.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
}

test "a wait card's Change model that opens over /help closes it and sets the draft aside" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // A shortcut bound to /help opened help over the draft before the
    // refused request's card showed.
    app.input_runtime.openHelpMenu();

    try app.openModelPickerFor(&refuser.agent);

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expect(app.model_choice_target == &refuser.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a typed /help query never becomes the draft when a card's model picker or the agent list replaces help" {
    const alloc = std.testing.allocator;
    const Opener = enum { card_model_picker, agent_list };
    for ([_]Opener{ .card_model_picker, .agent_list }) |opener| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const refuser = try addTestChildAgent(&app, "refuser-id");
        refuser.name = try alloc.dupe(u8, "refuser");
        // A typed `/help` opens over an empty composer, and "mo" is its query.
        app.input_runtime.openHelpMenu();
        try app.input_runtime.textReplacementState().replace(alloc, "mo");

        switch (opener) {
            .card_model_picker => {
                try app.openModelPickerFor(&refuser.agent);
                try std.testing.expectEqualStrings("", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
            },
            .agent_list => {
                try app.openAgentsMenu();
                try std.testing.expect(App.AgentsAppRuntime.closeMenu(&app));
                try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            },
        }
        try std.testing.expect(!app.input_runtime.help_menu.active);
    }
}

test "a typed query menu's query never becomes the draft when another surface replaces it" {
    const alloc = std.testing.allocator;
    // `dollar_skills` and `pasted_skills` are mention lists: their query is
    // part of the draft, so the draft keeps it. Every other menu searches
    // with the composer, so its query, pasted blocks included, is cleared.
    const Menu = enum { settings, command_skills, model, mcp, session_picker, dollar_skills, pasted_skills };
    const Opener = enum { card_model_picker, agent_list, skills_command, help_command, resume_command, fork_command };
    for (std.enums.values(Menu)) |menu| {
        for (std.enums.values(Opener)) |opener| {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            const refuser = try addTestChildAgent(&app, "refuser-id");
            refuser.name = try alloc.dupe(u8, "refuser");
            // A typed command opened the menu over an empty composer, and
            // "sound" is its search query, with a pasted block in it.
            const kept = menu == .dollar_skills or menu == .pasted_skills;
            const query = if (kept) "use $so" else "sound";
            switch (menu) {
                .settings => app.input_runtime.settings_menu.open(),
                .command_skills, .dollar_skills, .pasted_skills => {
                    app.skills.menu.active = true;
                    app.skills.menu.origin = switch (menu) {
                        .dollar_skills => .dollar,
                        .pasted_skills => .paste,
                        else => .command,
                    };
                },
                .model => app.model_cache.menu.active = true,
                .mcp => app.mcp.openHostMenu(),
                .session_picker => app.main_agent.session_persistence.session_picker.active = true,
            }
            try app.input_runtime.textReplacementState().replace(alloc, query);
            try app.input_runtime.entities.pasted_blocks.append(alloc, .{ .id = 1, .text = try alloc.dupe(u8, "pasted"), .line_count = 1 });

            switch (opener) {
                .card_model_picker => {
                    try app.openModelPickerFor(&refuser.agent);
                    try std.testing.expectEqualStrings(if (kept) query else "", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
                },
                .agent_list => {
                    try app.openAgentsMenu();
                    try std.testing.expect(App.AgentsAppRuntime.closeMenu(&app));
                    try std.testing.expectEqualStrings(if (kept) query else "", app.input_runtime.edit_state.input.items);
                    try std.testing.expectEqual(@as(usize, if (kept) 1 else 0), app.input_runtime.entities.pasted_blocks.items.len);
                },
                .skills_command, .resume_command => {
                    // These menus search with the composer, so each opens
                    // with an empty query and sets a kept draft aside until
                    // it closes, as help does.
                    try app.handleCommand(if (opener == .skills_command) "/skills" else "/resume");
                    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
                    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
                    if (kept) {
                        const draft = &app.input_runtime.query_menu_draft.?;
                        try std.testing.expectEqualStrings(query, draft.edit.input.items);
                        try std.testing.expectEqual(@as(usize, 1), draft.entities.pasted_blocks.items.len);
                    } else {
                        try std.testing.expect(app.input_runtime.query_menu_draft == null);
                    }
                },
                .fork_command => {
                    // `/fork` has no saved session here, so it shows a notice
                    // after the other menus closed.
                    try app.handleCommand("/fork");
                    try std.testing.expectEqualStrings(if (kept) query else "", app.input_runtime.edit_state.input.items);
                    try std.testing.expectEqual(@as(usize, if (kept) 1 else 0), app.input_runtime.entities.pasted_blocks.items.len);
                },
                .help_command => {
                    // Help sets a draft aside and gives it back when it closes.
                    try app.handleCommand("/help");
                    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
                    if (kept) {
                        try std.testing.expectEqualStrings(query, app.input_runtime.help_menu_draft.?.edit.input.items);
                    } else {
                        try std.testing.expect(app.input_runtime.help_menu_draft == null);
                    }
                },
            }
            try std.testing.expect(!app.mcp.hostMenuActive());
            try std.testing.expectEqual(opener == .resume_command, app.main_agent.session_persistence.session_picker.active);
            try std.testing.expect(!app.input_runtime.settings_menu.active);
            try std.testing.expect(!app.model_cache.menu.active);
            if (opener == .skills_command) {
                try std.testing.expect(app.skills.menu.active and app.skills.menu.origin == .command);
            } else if (kept and opener == .agent_list) {
                // The agent list gave the draft back, so its `$` word at the
                // cursor shows the list again, as a typed one.
                try std.testing.expect(app.skills.menu.active and app.skills.menu.origin == .dollar);
                try std.testing.expectEqual(@as(usize, "use ".len), app.skills.menu.target.?.start);
            } else {
                try std.testing.expect(!app.skills.menu.active);
            }
            try std.testing.expectEqual(opener == .help_command, app.input_runtime.help_menu.active);
        }
    }
}

test "an auth picker that opens on its own leaves every menu it closes clean, and the next key is kept" {
    const alloc = std.testing.allocator;
    const SessionPickerOpen = @import("core/session/session_persistence.zig").SessionPickerOpen;
    // `ctrl_p` is the Ctrl+P catalog over a draft it set aside, and
    // `ctrl_p_stage` its inline effort stage once the catalog closed.
    // `card_model` is the picker a card's "Change model" opens for a
    // subagent, and `session_picker` has an open queued on a row.
    const Menu = enum { settings, model, ctrl_p, ctrl_p_stage, card_model, mcp, command_skills, session_picker };
    // The pickers a background step opens from closed: onboarding once the
    // launch credential settles, the picker an inventory refresh opens, and
    // a provider switch's key field. A team list opens only inside an open
    // picker (`collectTeamListFacts`).
    const Opener = enum { onboarding, inventory, provider_key };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    for (std.enums.values(Menu)) |menu| {
        for (std.enums.values(Opener)) |opener| {
            const trace_path = try alloc.print("{s}/{t}-{t}.log", .{ root, menu, opener });
            defer alloc.free(trace_path);
            debug_trace.resetForTest();
            defer debug_trace.resetForTest();
            try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.auth.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            app.rebindAfterInit(&app.main_agent);
            const lends_draft = menu == .ctrl_p or menu == .ctrl_p_stage or menu == .card_model;
            if (lends_draft) try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
            if (menu == .ctrl_p or menu == .ctrl_p_stage) {
                app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
            }
            switch (menu) {
                .settings => app.input_runtime.settings_menu.open(),
                .model, .ctrl_p => app.model_cache.menu.active = true,
                .ctrl_p_stage => {},
                .card_model => {
                    const child = try addTestChildAgent(&app, "card-child-id");
                    child.name = try alloc.dupe(u8, "card-child");
                    try app.openModelPickerFor(&child.agent);
                },
                .mcp => app.mcp.openHostMenu(),
                .command_skills => {
                    app.skills.menu.active = true;
                    app.skills.menu.origin = .command;
                },
                .session_picker => {
                    app.main_agent.session_persistence.session_picker.active = true;
                    app.main_agent.session_persistence.session_picker_open.pending = try SessionPickerOpen.Request.init("1786460757753-opening", "/w");
                },
            }
            // A picker's own query stays its query: a Ctrl+P stage and a card's
            // picker both search with `/model ...`.
            try app.input_runtime.textReplacementState().replace(alloc, if (menu == .ctrl_p_stage or menu == .card_model) "/model gp" else "sound");

            switch (opener) {
                .onboarding => app.auth.openOnboardingPicker(alloc),
                .inventory => app.auth.openPickerForProvider(alloc, .gateway),
                .provider_key => app.auth.openGoogleApiKeyPicker(alloc),
            }
            errdefer std.debug.print("menu={t} opener={t} auth={} sessions={} open_busy={} settings={} model={} mcp={} skills={} draft={} query=\"{s}\"\n", .{
                menu,
                opener,
                app.auth.pickerView().active,
                app.main_agent.session_persistence.session_picker.active,
                app.main_agent.session_persistence.session_picker_open.busy(),
                app.input_runtime.settings_menu.active,
                app.model_cache.menu.active,
                app.mcp.hostMenuActive(),
                app.skills.menu.active,
                app.input_runtime.model_picker_draft != null,
                app.input_runtime.edit_state.input.items,
            });
            try std.testing.expect(app.auth.pickerView().active);
            try std.testing.expect(!app.main_agent.session_persistence.session_picker.active);
            try std.testing.expect(!app.main_agent.session_persistence.session_picker_open.busy());
            try std.testing.expect(!app.input_runtime.settings_menu.active);
            try std.testing.expect(!app.model_cache.menu.active);
            try std.testing.expect(!app.mcp.hostMenuActive());
            try std.testing.expect(!app.skills.menu.active);
            // No draft stays set aside behind the picker: a model picker's
            // comes back into the composer at once, and a card's picker lets
            // go of its agent.
            try std.testing.expect(app.input_runtime.model_picker_draft == null);
            try std.testing.expect(app.model_choice_target == null);
            try std.testing.expectEqualStrings(if (lends_draft) "keep my draft" else "", app.input_runtime.edit_state.input.items);

            // The next key goes to the picker or the composer, and nothing
            // drops it to bring back a draft (R3.8).
            try sendTerminalBytes(&app, "x");
            debug_trace.shutdown();
            var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
            defer trace_file.close(io_mod.getIo());
            const trace = try io_mod.readFileToEnd(alloc, &trace_file, 16384);
            defer alloc.free(trace);
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "discarding borrowed composer"));
            try std.testing.expect(app.input_runtime.model_picker_draft == null);
        }
    }
}

test "the sign-in picker over the agent list takes Enter, Esc, the arrows, and Shift+Enter, and the list stays under it" {
    const alloc = std.testing.allocator;
    const Key = enum { enter, escape, down, super_r, shift_enter };
    for (std.enums.values(Key)) |key| {
        errdefer std.debug.print("key={t}\n", .{key});
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer app.auth.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        app.rebindAfterInit(&app.main_agent);
        const listed = try addTestChildAgent(&app, "listed-id");
        listed.name = try alloc.dupe(u8, "listed");
        try app.openAgentsMenu();
        // The picker opens on its own and keeps the list, which sets its own
        // draft aside (`composer_menu.own_draft_menus`); the footer draws the
        // picker over it.
        app.auth.openPicker(alloc);
        try std.testing.expect(app.instances.agents_menu.open);
        try std.testing.expectEqual(@as(usize, 0), app.auth.pickerView().selectedIndex());

        switch (key) {
            // The first row opens the connections.
            .enter => {
                try sendTerminalBytes(&app, "\r");
                try std.testing.expectEqual(auth_runtime.PickerStage.connections, app.auth.pickerView().stage);
            },
            .escape => {
                try sendTerminalBytes(&app, "\x1b[27u");
                try std.testing.expect(!app.auth.pickerView().active);
            },
            .down => {
                try sendTerminalBytes(&app, "\x1b[B");
                try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
            },
            // Super+R checks the menu that holds the composer, which the
            // list is, and opens no session picker under it.
            .super_r => {
                try sendTerminalBytes(&app, "\x1b[114;9u");
                try std.testing.expect(!app.main_agent.session_persistence.session_picker.active);
                try std.testing.expect(app.auth.pickerView().active);
            },
            // A newline would break the list's search, as under help, so
            // Shift+Enter does nothing and the picker stays.
            .shift_enter => {
                try sendTerminalBytes(&app, "\x1b[13;2u");
                try std.testing.expect(app.auth.pickerView().active);
                try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            },
        }
        try std.testing.expect(app.instances.agents_menu.open);
        try std.testing.expect(app.agent_on_screen == null);
    }
}

test "Ctrl+J, Ctrl+K, Ctrl+L, and a key paste on the sign-in picker over the agent list reach the picker, not the prompt the list covers" {
    const alloc = std.testing.allocator;
    const Prompt = enum { wait_card, question, approval };
    const Key = enum { ctrl_j, ctrl_k, ctrl_l, paste };
    for (std.enums.values(Prompt)) |prompt| {
        for (std.enums.values(Key)) |key| {
            errdefer std.debug.print("prompt={t} key={t}\n", .{ prompt, key });
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.auth.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            defer {
                app.main_agent.approval_prompt.deinit(alloc);
                app.main_agent.question_prompt.deinit(alloc);
            }
            app.rebindAfterInit(&app.main_agent);
            const listed = try addTestChildAgent(&app, "listed-id");
            listed.name = try alloc.dupe(u8, "listed");
            switch (prompt) {
                .wait_card => app.main_agent.wait_card_prompt.active = true,
                .question => {
                    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
                    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
                    try app.main_agent.question_prompt.syncFrom(alloc, &entries);
                },
                .approval => try std.testing.expect(try app.main_agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" })),
            }
            // The list covers the prompt, and the picker covers the list.
            try app.openAgentsMenu();
            app.auth.openPicker(alloc);

            switch (key) {
                .ctrl_j => {
                    try sendTerminalBytes(&app, "\x0a");
                    try std.testing.expectEqual(@as(usize, 1), app.auth.pickerView().selectedIndex());
                },
                .ctrl_k => {
                    try sendTerminalBytes(&app, "\x0a\x0b");
                    try std.testing.expectEqual(@as(usize, 0), app.auth.pickerView().selectedIndex());
                },
                // The screen redraws, as under the picker alone.
                .ctrl_l => {
                    try sendTerminalBytes(&app, "\x0c");
                    try std.testing.expect(app.shell.terminal_reset_pending);
                },
                // The picker's key field takes the paste whole, as on the
                // picker alone.
                .paste => {
                    app.auth.openApiKeyPickerFromRoot(alloc);
                    try std.testing.expectEqual(
                        paste_framing.Owner.auth_picker,
                        @import("core/app/input_paste_runtime.zig").PasteEditRuntime(App).pasteCaptureTarget(&app, &app.main_agent, App.input_limits.composer_bytes).owner,
                    );
                    try sendTerminalBytes(&app, "\x1b[200~vck_key\x1b[201~");
                    try App.loopSettleInputDeliveryEpoch(&app);
                    try std.testing.expectEqualStrings("vck_key", app.auth.api_key_input.items);
                },
            }
            try std.testing.expect(app.auth.pickerView().active);
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try std.testing.expect(app.instances.agents_menu.open);
            try std.testing.expect(switch (prompt) {
                .wait_card => app.main_agent.wait_card_prompt.isActive(),
                .question => app.main_agent.question_prompt.isActive(),
                .approval => app.main_agent.approval_prompt.isActive(),
            });
        }
    }
}

test "Esc on the sign-in picker over the agent list closes the picker, not the prompt the list covers" {
    const alloc = std.testing.allocator;
    const Prompt = enum { wait_card, question, approval };
    for (std.enums.values(Prompt)) |prompt| {
        // Idle, and in a turn that waits for this sign-in.
        for ([_]bool{ false, true }) |turn_waits| {
            errdefer std.debug.print("prompt={t} turn_waits={}\n", .{ prompt, turn_waits });
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.auth.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            defer {
                app.main_agent.approval_prompt.deinit(alloc);
                app.main_agent.question_prompt.deinit(alloc);
            }
            app.rebindAfterInit(&app.main_agent);
            const listed = try addTestChildAgent(&app, "listed-id");
            listed.name = try alloc.dupe(u8, "listed");
            switch (prompt) {
                .wait_card => app.main_agent.wait_card_prompt.active = true,
                .question => {
                    const options = [_]types.QuestionOption{.{ .label = "Alpha", .description = null }};
                    const entries = [_]types.QuestionBatchEntry{.{ .question = "Pick one?", .options = &options }};
                    try app.main_agent.question_prompt.syncFrom(alloc, &entries);
                },
                .approval => try std.testing.expect(try app.main_agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run npm test" })),
            }
            if (turn_waits) {
                app.main_agent.stream.active = true;
                app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
            }
            defer _ = app.shell.worker_status_state().clear();
            // The list covers the prompt, and the picker covers the list.
            try app.openAgentsMenu();
            app.auth.openPicker(alloc);

            try sendTerminalBytes(&app, "\x1b[27u");

            try std.testing.expect(!app.auth.pickerView().active);
            try std.testing.expect(app.instances.agents_menu.open);
            // Idle, nothing else changes. A turn that waits for the sign-in
            // ends with it, as on the picker alone.
            if (!turn_waits) {
                try std.testing.expect(switch (prompt) {
                    .wait_card => app.main_agent.wait_card_prompt.isActive(),
                    .question => app.main_agent.question_prompt.isActive(),
                    .approval => app.main_agent.approval_prompt.isActive(),
                });
            }
        }
    }
}

test "every model picker that sets the draft aside gives it back once on Esc, an auth picker, or a screen switch" {
    const alloc = std.testing.allocator;
    // `ctrl_p` is the Ctrl+P catalog, `ctrl_p_stage` its inline effort
    // stage once the catalog closed, and `card` the picker a card's "Change
    // model" opens for a subagent.
    const Picker = enum { ctrl_p, ctrl_p_stage, card };
    const Close = enum { escape, auth_picker, screen_switch };
    for (std.enums.values(Picker)) |picker| {
        for (std.enums.values(Close)) |close| {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer app.auth.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            app.rebindAfterInit(&app.main_agent);
            const viewer = try addTestChildAgent(&app, "viewer-id");
            viewer.name = try alloc.dupe(u8, "viewer");
            try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
            switch (picker) {
                .ctrl_p, .ctrl_p_stage => app.input_runtime.setDraftAsideForModelPicker(.ctrl_p),
                .card => {
                    const waiting = try addTestChildAgent(&app, "waiting-id");
                    waiting.name = try alloc.dupe(u8, "waiting");
                    try app.openModelPickerFor(&waiting.agent);
                },
            }
            if (picker == .ctrl_p) app.model_cache.menu.active = true;
            // Each picker keeps its own query: the catalog's search, or the
            // `/model ...` a stage or a card's picker searches with.
            try app.input_runtime.textReplacementState().replace(alloc, if (picker == .ctrl_p) "gp" else "/model gp");

            switch (close) {
                .escape => try sendTerminalBytes(&app, "\x1b[27u"),
                .auth_picker => app.auth.openOnboardingPicker(alloc),
                .screen_switch => {
                    try App.AgentsAppRuntime.show(&app, viewer);
                    try App.AgentsAppRuntime.show(&app, null);
                },
            }
            errdefer std.debug.print("picker={t} close={t} held={?} target={} catalog={} composer=\"{s}\"\n", .{
                picker,
                close,
                app.input_runtime.modelPickerHoldingDraft(),
                app.model_choice_target != null,
                app.model_cache.menu.active,
                app.input_runtime.edit_state.input.items,
            });
            try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == null);
            try std.testing.expect(app.model_choice_target == null);
            try std.testing.expect(!app.model_cache.menu.active);
            try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
            if (close == .auth_picker) app.auth.closePicker(alloc);
            // The next key lands on the draft, once.
            try sendTerminalBytes(&app, "x");
            try std.testing.expectEqualStrings("keep my draftx", app.input_runtime.edit_state.input.items);
        }
    }
}

test "the tick that settles an agent's model choice leaves a newer Ctrl+P picker's draft set aside" {
    const alloc = std.testing.allocator;
    // An agent's model choice target stays from an earlier picker while the
    // person has Ctrl+P open over a new draft; the next tick settles the target.
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const waiting = try addTestChildAgent(&app, "waiting-id");
    waiting.name = try alloc.dupe(u8, "waiting");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    app.model_cache.menu.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "gpt");
    app.model_choice_target = &waiting.agent;

    App.AgentsAppRuntime.settleModelChoiceTarget(&app);

    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .ctrl_p);
    try std.testing.expectEqualStrings("gpt", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "Ctrl+C, Ctrl+D or Esc that closes a query menu or help traces the close once, with its own reason" {
    const alloc = std.testing.allocator;
    // `settings_with_model` is `/settings` with its `/model` list open.
    const Menu = enum { help, settings, settings_with_model, model, mcp, command_skills, session_picker };
    const Key = struct { bytes: []const u8, reason: []const u8, query: []const u8 };
    // Ctrl+D closes a menu only over an empty query; with text it deletes.
    const keys = [_]Key{
        .{ .bytes = "\x03", .reason = "ctrl_c", .query = "so" },
        .{ .bytes = "\x04", .reason = "ctrl_d", .query = "" },
        .{ .bytes = "\x1b[27u", .reason = "escape", .query = "so" },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    for (std.enums.values(Menu)) |menu| {
        for (keys) |key| {
            const trace_path = try alloc.print("{s}/{s}-{s}.log", .{ root, @tagName(menu), key.reason });
            defer alloc.free(trace_path);
            debug_trace.resetForTest();
            defer debug_trace.resetForTest();
            try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            defer App.AgentsAppRuntime.deinitChildren(&app);
            defer app.instances.agents_menu.deinit(alloc);
            switch (menu) {
                .help => app.input_runtime.openHelpMenu(),
                .settings => app.input_runtime.settings_menu.open(),
                .settings_with_model => {
                    app.input_runtime.settings_menu.open();
                    app.model_cache.menu.active = true;
                },
                .model => app.model_cache.menu.active = true,
                .mcp => app.mcp.openHostMenu(),
                .command_skills => {
                    app.skills.menu.active = true;
                    app.skills.menu.origin = .command;
                },
                .session_picker => app.main_agent.session_persistence.session_picker.active = true,
            }
            try app.input_runtime.textReplacementState().replace(alloc, key.query);

            try sendTerminalBytes(&app, key.bytes);
            debug_trace.shutdown();

            try std.testing.expect(!app.input_runtime.help_menu.active);
            try std.testing.expect(!app.input_runtime.settings_menu.active);
            try std.testing.expect(!app.model_cache.menu.active);
            try std.testing.expect(!app.mcp.hostMenuActive());
            try std.testing.expect(!app.skills.menu.active);
            try std.testing.expect(!app.main_agent.session_persistence.session_picker.active);
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
            defer trace_file.close(io_mod.getIo());
            const trace = try io_mod.readFileToEnd(alloc, &trace_file, 16384);
            defer alloc.free(trace);
            const line = try alloc.print("menu closed and its query cleared reason={s} menu={s} query_bytes={d}", .{
                key.reason,
                switch (menu) {
                    .help => "help",
                    .settings => "settings",
                    .settings_with_model => "settings,model",
                    .model => "model",
                    .mcp => "mcp",
                    .command_skills => "skills",
                    .session_picker => "sessions",
                },
                key.query.len,
            });
            defer alloc.free(line);
            std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "menu closed and its query cleared")) catch |err| {
                std.debug.print("menu={s} key={s} trace:\n{s}\n", .{ @tagName(menu), key.reason, trace });
                return err;
            };
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
        }
    }
}

test "a Ctrl+P catalog or a typed /model closed by its key traces its query once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const Case = struct { bytes: []const u8, reason: []const u8, shortcut: bool };
    const cases = [_]Case{
        .{ .bytes = "\x03", .reason = "ctrl_c", .shortcut = true },
        .{ .bytes = "\x10", .reason = "ctrl_p", .shortcut = true },
        .{ .bytes = "\x10", .reason = "ctrl_p", .shortcut = false },
    };
    for (cases, 0..) |case, index| {
        const trace_path = try alloc.print("{s}/model-{d}.log", .{ root, index });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        if (case.shortcut) {
            // Ctrl+P set the person's draft aside, and "gp" is the catalog's query.
            try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
            app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
        }
        app.model_cache.menu.active = true;
        try app.input_runtime.textReplacementState().replace(alloc, "gp");

        try sendTerminalBytes(&app, case.bytes);
        debug_trace.shutdown();

        try std.testing.expect(!app.model_cache.menu.active);
        try std.testing.expectEqualStrings(if (case.shortcut) "keep my draft" else "", app.input_runtime.edit_state.input.items);
        var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
        defer trace_file.close(io_mod.getIo());
        const trace = try io_mod.readFileToEnd(alloc, &trace_file, 16384);
        defer alloc.free(trace);
        const line = try alloc.print("menu closed and its query cleared reason={s} menu=model query_bytes=2", .{case.reason});
        defer alloc.free(line);
        std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line)) catch |err| {
            std.debug.print("case={d} trace:\n{s}\n", .{ index, trace });
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace, "model picker closed and its query cleared"));
    }
}

test "a card's model picker closed by a key traces its query with that key's reason" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const Case = struct { bytes: []const u8, reason: []const u8 };
    const cases = [_]Case{
        .{ .bytes = "\x03", .reason = "ctrl_c" },
        .{ .bytes = "\x18", .reason = "agent_list_opened" },
    };
    for (cases) |case| {
        const trace_path = try alloc.print("{s}/card-{s}.log", .{ root, case.reason });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const refuser = try addTestChildAgent(&app, "refuser-id");
        refuser.name = try alloc.dupe(u8, "refuser");
        try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
        try app.openModelPickerFor(&refuser.agent);
        try app.input_runtime.textReplacementState().replace(alloc, "gp");

        try sendTerminalBytes(&app, case.bytes);
        debug_trace.shutdown();

        try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
        var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
        defer trace_file.close(io_mod.getIo());
        const trace = try io_mod.readFileToEnd(alloc, &trace_file, 16384);
        defer alloc.free(trace);
        const line = try alloc.print("model picker closed and its query cleared reason={s} picker=agent_choice query_bytes=2", .{case.reason});
        defer alloc.free(line);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, line));
    }
}

test "a Ctrl+P stage's query is traced when a card's model picker takes the composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "ctrl-p-stage.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    // Ctrl+P set the person's draft aside. The catalog closed into its
    // effort stage, which still holds the `/model gp` query.
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    try app.input_runtime.textReplacementState().replace(alloc, "/model gp");
    try std.testing.expect(!app.model_cache.menu.active);

    try app.openModelPickerFor(&refuser.agent);
    debug_trace.shutdown();

    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "model picker closed and its query cleared reason=card_model_picker picker=ctrl_p query_bytes=9"));
}

const HelpShortcutDraft = enum { typed, browsed };

/// Binds Ctrl+F to `/help` and leaves "keep my draft" in the composer, or
/// set aside by history browsing behind an empty composer.
fn seedHelpShortcutDraft(app: *App, parsed: *const std.json.Parsed(std.json.Value), draft: HelpShortcutDraft) !void {
    const shortcut_rules = @import("core/shortcuts/shortcuts.zig");
    try shortcut_rules.parseJsonObjectInto(parsed.value, builtin_commands.shortcutMayBind, &app.personal_shortcuts.map);
    try app.input_runtime.composer_history.installTextEntries(app.alloc, &.{"history entry"});
    try app.input_runtime.textReplacementState().replace(app.alloc, "keep my draft");
    if (draft == .browsed) {
        // Ctrl+A puts the cursor at the start, so Up recalls the entry, and
        // Ctrl+U clears it.
        try sendTerminalBytes(app, "\x01");
        try sendTerminalBytes(app, "\x1b[A");
        try sendTerminalBytes(app, "\x15");
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("keep my draft", app.input_runtime.composer_history.draftText().?);
    }
}

fn expectHelpShortcutDraft(app: *App, draft: HelpShortcutDraft) !void {
    switch (draft) {
        .typed => try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items),
        .browsed => {
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(?usize, 0), app.input_runtime.composer_history.activeIndex());
            try std.testing.expectEqualStrings("keep my draft", app.input_runtime.composer_history.draftText().?);
        },
    }
}

test "a shortcut bound to /help sets the draft aside, and Esc or Ctrl+C gives it back" {
    const alloc = std.testing.allocator;
    const close_keys = [_][]const u8{ "\x1b[27u", "\x03" };
    for ([_]HelpShortcutDraft{ .typed, .browsed }) |draft| {
        for (close_keys) |close_key| {
            var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
            defer sink.close(io_mod.getIo());
            var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
            defer app.shell.deinit(alloc);
            defer app.pacer.deinit(alloc);
            defer app.input_runtime.deinit(alloc);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"ctrl+f\":\"/help\"}", .{});
            defer parsed.deinit();
            try seedHelpShortcutDraft(&app, &parsed, draft);

            try sendTerminalBytes(&app, "\x06");
            // The menu's query starts empty, so help lists every command.
            try std.testing.expect(app.input_runtime.help_menu.active);
            try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
            try sendTerminalBytes(&app, "mo");

            try sendTerminalBytes(&app, close_key);

            try std.testing.expect(!app.input_runtime.help_menu.active);
            try expectHelpShortcutDraft(&app, draft);
        }
    }
}

test "Enter in help opened over a draft runs nothing and gives the draft back" {
    const alloc = std.testing.allocator;
    for ([_]HelpShortcutDraft{ .typed, .browsed }) |draft| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"ctrl+f\":\"/help\"}", .{});
        defer parsed.deinit();
        try seedHelpShortcutDraft(&app, &parsed, draft);

        try sendTerminalBytes(&app, "\x06");
        try std.testing.expect(app.input_runtime.help_menu.active);
        try sendTerminalBytes(&app, "\r");

        try std.testing.expect(!app.input_runtime.help_menu.active);
        try expectHelpShortcutDraft(&app, draft);
    }
}

test "a failed prompt that lands while help holds a set-aside draft meets the draft" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"ctrl+f\":\"/help\"}", .{});
    defer parsed.deinit();
    try seedHelpShortcutDraft(&app, &parsed, .typed);
    try sendTerminalBytes(&app, "\x06");
    try std.testing.expect(app.input_runtime.help_menu.active);

    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast("failed prompt") });
    try App.tickAgentInContext({}, &app, &app.main_agent);

    // The draft comes back, so the failed prompt is not restored over it.
    try std.testing.expect(!app.input_runtime.help_menu.active);
    try expectHelpShortcutDraft(&app, .typed);
}

test "a typed /help opens over an empty composer and Esc clears only its query" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);

    try sendTerminalBytes(&app, "/help\r");
    try std.testing.expect(app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try sendTerminalBytes(&app, "mo");
    try std.testing.expectEqualStrings("mo", app.input_runtime.edit_state.input.items);

    try sendTerminalBytes(&app, "\x1b[27u");

    try std.testing.expect(!app.input_runtime.help_menu.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "a wait card's Change model over a Ctrl+P picker gives its draft back first, so the draft set aside is the person's" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // Ctrl+P set the draft aside, and its catalog searches "cl".
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    try app.input_runtime.textReplacementState().replace(alloc, "cl");

    try app.openModelPickerFor(&refuser.agent);

    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
    try std.testing.expect(app.model_choice_target == &refuser.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a hidden subagent's model picker over a Ctrl+P picker gives the draft back first and picks for the subagent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    // Ctrl+P set the draft aside, and its catalog searches "cl", when the
    // subagent's out-of-credits "Switch to another model" asks for a picker.
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    try app.input_runtime.textReplacementState().replace(alloc, "cl");
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

    try handlers.open_model_picker(handlers.ctx);

    // Without a target the card would come back in place of the picker.
    try std.testing.expect(app.model_choice_target == &payer.agent);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a hidden subagent's Google API key prompt over a Ctrl+P picker gives the draft back first, and main's worker stays out" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |hidden_subagent| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        const payer = try addTestChildAgent(&app, "payer-id");
        payer.name = try alloc.dupe(u8, "payer");
        try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
        app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
        try app.input_runtime.textReplacementState().replace(alloc, "cl");
        const worker_agent = if (hidden_subagent) &payer.agent else &app.main_agent;
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(worker_agent);

        try handlers.open_google_api_key_picker(handlers.ctx);

        if (hidden_subagent) {
            // The Ctrl+P flow gave its draft back, and the prompt set it aside.
            try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
            try std.testing.expect(app.auth.picker_active);
            try std.testing.expectEqualStrings("/provider google api-key ", app.input_runtime.edit_state.input.items);
        } else {
            // Main's own Ctrl+P picker already serves main's worker.
            try std.testing.expect(app.input_runtime.model_picker_draft != null);
            try std.testing.expect(!app.auth.picker_active);
            try std.testing.expectEqualStrings("cl", app.input_runtime.edit_state.input.items);
        }
    }
}

test "a wait card's Change model closes the /login sign-in it shows over and cancels the prompt that waits for it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    // `/login` opened its sign-in, and a prompt sent before it waits to run
    // once the sign-in is done.
    app.auth.picker_active = true;
    app.auth.picker_stage = .sign_in;
    app.main_agent.submission.retry_after_auth = true;

    try app.openModelPickerFor(&refuser.agent);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(!app.main_agent.submission.retry_after_auth);
    try std.testing.expect(app.model_choice_target == &refuser.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
}

test "a wait card's Change model over the /login key entry drops its command line instead of keeping it as the draft" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    // `/login vercel api-key` opened its masked key field; its command line
    // stays in the composer while the field is open.
    try app.input_runtime.textReplacementState().replace(alloc, "/login vercel api-key ");
    app.input_runtime.picker.key_field_open = true;
    app.auth.picker_active = true;
    app.auth.picker_stage = .api_key;

    try app.openModelPickerFor(&refuser.agent);

    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(app.model_choice_target == &refuser.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    // The pick gives back an empty composer, as Esc on the key field leaves it.
    try std.testing.expectEqualStrings("", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    try std.testing.expect(!app.input_runtime.picker.key_field_open);
}

const SwitchedAuthField = enum { vercel_key, google_key, google_worker_prompt, sign_in };

/// Opens `field` on main, shows a subagent through `show`, as a wait card's
/// "Open reviewer's screen" does, and types `/help` and Enter there. Nothing
/// typed there may reach main's field: no key saves, the field is closed, and
/// main gets back the draft it had, the key line gone as Esc leaves it.
fn expectAgentSwitchClosesAuthField(field: SwitchedAuthField) !void {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    // Frees a key a failed check left typed in the field.
    defer app.auth.closePicker(alloc);
    // Main comes back before the children are freed, even after a failed check.
    // The passing path shows main itself with `try`, so this runs only after a
    // check already failed the test, and its own error cannot change that.
    defer App.AgentsAppRuntime.show(&app, null) catch {};
    const reviewer = try addTestChildAgent(&app, "reviewer-id");
    reviewer.name = try alloc.dupe(u8, "reviewer");
    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    switch (field) {
        // `/provider vercel api-key` (or `google`) and Enter on `new` opened
        // the masked field: its line is the composer's text, and the auth
        // runtime owns the field's bytes.
        .vercel_key, .google_key => {
            const line = if (field == .vercel_key) "/provider vercel api-key " else "/provider google api-key ";
            try app.input_runtime.textReplacementState().replace(alloc, line);
            app.input_runtime.picker.key_field_open = true;
            if (field == .vercel_key) app.auth.openApiKeyPickerInline(alloc) else app.auth.openGoogleApiKeyPickerInline(alloc);
        },
        // The hidden subagent's worker asked for a Gemini key; the prompt set
        // main's draft aside.
        .google_worker_prompt => {
            const handlers = app_callbacks.Bindings(App).workerEventHandlers(&reviewer.agent);
            try handlers.open_google_api_key_picker(handlers.ctx);
            try std.testing.expect(app.input_runtime.model_picker_draft != null);
        },
        // `/login` opened its sign-in, and a prompt waits for it.
        .sign_in => {
            app.auth.picker_active = true;
            app.auth.picker_stage = .sign_in;
            app.main_agent.submission.retry_after_auth = true;
        },
    }
    try std.testing.expect(app.auth.pickerView().active);

    try App.AgentsAppRuntime.show(&app, reviewer);

    // Checked before Enter, so a key never saves even when a check fails.
    try sendTerminalBytes(&app, "/help");
    try std.testing.expectEqualStrings("/help", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.auth.api_key_input.items.len);
    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(!app.input_runtime.picker.key_field_open);
    try sendTerminalBytes(&app, "\r");
    try std.testing.expect(app.input_runtime.help_menu.active);
    try std.testing.expect(!app.auth.apiKeySaveInFlight());
    try sendTerminalBytes(&app, "\x1b[27u");

    try App.AgentsAppRuntime.show(&app, null);
    const main_draft = switch (field) {
        .vercel_key, .google_key => "",
        .google_worker_prompt, .sign_in => "keep my draft",
    };
    try std.testing.expectEqualStrings(main_draft, app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft == null);
    try std.testing.expect(!app.auth.pickerView().active);
    try std.testing.expect(!app.input_runtime.picker.key_field_open);
    try std.testing.expect(!app.main_agent.submission.retry_after_auth);
}

test "an agent switch closes main's /provider vercel key field, so the subagent's text and Enter save no key" {
    try expectAgentSwitchClosesAuthField(.vercel_key);
}

test "an agent switch closes main's /provider google key field, so the subagent's text and Enter save no key" {
    try expectAgentSwitchClosesAuthField(.google_key);
}

test "an agent switch closes a worker's Google API key prompt and gives main back the draft it set aside" {
    try expectAgentSwitchClosesAuthField(.google_worker_prompt);
}

test "an agent switch closes main's /login sign-in, so the subagent's keys reach its own composer" {
    try expectAgentSwitchClosesAuthField(.sign_in);
}

test "a worker's model picker closes /status, /statusline, and /workspace, and sets the draft aside" {
    const alloc = std.testing.allocator;
    const Menu = enum { info_panel, statusline, workspace };
    for ([_]Menu{ .info_panel, .statusline, .workspace }) |menu| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        const payer = try addTestChildAgent(&app, "payer-id");
        payer.name = try alloc.dupe(u8, "payer");
        try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
        // A shortcut bound to /status opens its panel over the draft; the
        // other compact menus hide the composer the same way.
        switch (menu) {
            .info_panel => app.input_runtime.info_panel.active = true,
            .statusline => app.input_runtime.statusline_menu.open(),
            .workspace => app.input_runtime.workspace_menu.open(),
        }
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

        try handlers.open_model_picker(handlers.ctx);

        try std.testing.expect(!app.input_runtime.info_panel.active);
        try std.testing.expect(!app.input_runtime.statusline_menu.active);
        try std.testing.expect(!app.input_runtime.workspace_menu.active);
        try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    }
}

test "a hidden subagent's model picker closes /fork and its subagent question on main's screen, so Enter picks a model and forks nothing" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |asking| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        const fork_menu = &app.main_agent.session_persistence.fork_menu;
        defer fork_menu.close(alloc);
        const payer = try addTestChildAgent(&app, "payer-id");
        payer.name = try alloc.dupe(u8, "payer");
        try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
        const points = try alloc.alloc(std.meta.Child(@TypeOf(fork_menu.points)), 1);
        points[0] = .{ .turn = 1, .prompt = try alloc.dupe(u8, "first") };
        fork_menu.* = .{ .points = points };
        if (asking) {
            // Enter chose a prompt where the session had a subagent, so the
            // menu asks whether the fork takes a copy of it (D97); that
            // question takes every byte until it is answered.
            const children = try alloc.alloc(std.meta.Child(std.meta.Child(@TypeOf(fork_menu.question))), 1);
            children[0] = .{
                .id = try alloc.dupe(u8, "kid"),
                .work_id = try alloc.dupe(u8, "w1"),
                .open = false,
                .outcome = .ok,
                .spawn_data = null,
                .finish_data = null,
                .seq = 1,
            };
            fork_menu.question = children;
        }
        // The subagent's events run with it as the screen's owner
        // (`visitScreen`), while main and main's /fork stay on screen.
        app.screen_owner = &payer.agent;
        defer app.screen_owner = null;
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

        try handlers.open_model_picker(handlers.ctx);

        try std.testing.expect(!fork_menu.active());
        try std.testing.expect(!fork_menu.asking());
        try std.testing.expect(app.model_choice_target == &payer.agent);
        try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    }
}

test "a worker's model picker closes a $ skill list, whose query the picker replaces" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    // A typed `$` opened the skill list on the draft's mention.
    try app.input_runtime.textReplacementState().replace(alloc, "use $");
    app.skills.menu.active = true;
    app.skills.menu.origin = .dollar;
    const handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);

    try handlers.open_model_picker(handlers.ctx);

    try std.testing.expect(!app.skills.menu.active);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("use $", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "a picker that takes the composer from the agent list over a $ draft leaves no $ list, whose draft the agent list gave back" {
    const alloc = std.testing.allocator;
    const Opener = enum { subagent_model_picker, main_model_picker, google_api_key_prompt };
    for (std.enums.values(Opener)) |opener| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const payer = try addTestChildAgent(&app, "payer-id");
        payer.name = try alloc.dupe(u8, "payer");
        const skills = [_]skill_runtime.Skill{.{
            .name = "demo",
            .description = "demo",
            .path = "/tmp/demo/SKILL.md",
            .source = .workspace_shared,
        }};
        app.skills.items = @constCast(&skills);
        defer app.skills.items = &.{};
        try sendTerminalBytes(&app, "use $de");
        try std.testing.expect(app.skills.menu.active);
        // Ctrl+X reached fx in the same read as the card's choice, so the
        // agent list holds the `$` draft when the worker asks for the picker.
        try sendTerminalBytes(&app, "\x18");
        try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(if (opener == .main_model_picker) &app.main_agent else &payer.agent);

        switch (opener) {
            .subagent_model_picker, .main_model_picker => try handlers.open_model_picker(handlers.ctx),
            .google_api_key_prompt => try handlers.open_google_api_key_picker(handlers.ctx),
        }

        errdefer std.debug.print("opener={t} composer=\"{s}\"\n", .{ opener, app.input_runtime.edit_state.input.items });
        try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
        try std.testing.expectEqual(false, app.skills.menu.active);
        switch (opener) {
            .subagent_model_picker, .main_model_picker => {
                try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
                try std.testing.expectEqualStrings("use $de", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
            },
            .google_api_key_prompt => {
                try std.testing.expect(app.auth.picker_active);
                // Ctrl+C closes the prompt and its key line, and no `$` list
                // shows over the composer it leaves.
                try sendTerminalBytes(&app, "\x03");
                try std.testing.expect(!app.auth.picker_active);
                try std.testing.expect(!app.skills.menuVisible(app.input_runtime.edit_state.input.items));
            },
        }
    }
}

test "restored prompts that join a $ draft leave the $ list on the text at the cursor" {
    const alloc = std.testing.allocator;
    const test_session_adapter = @import("core/session/session_adapter.zig");
    const Case = struct {
        name: []const u8,
        draft: []const u8 = "use $de",
        agent_list_open: bool,
        esc_hid_list: bool = false,
        restored: []const u8,
        // Where the `$` word of the list shown after the restore starts, or
        // null when no list shows.
        list_start: ?usize,
    };
    const cases = [_]Case{
        .{ .name = "$ list on the draft", .agent_list_open = false, .restored = "restored prompt", .list_start = null },
        .{ .name = "agent list over the draft", .agent_list_open = true, .restored = "restored prompt", .list_start = null },
        .{ .name = "restored $ word at the cursor", .agent_list_open = true, .restored = "run $de", .list_start = "use $de\n\nrun ".len },
        .{ .name = "Esc hid the draft's list", .agent_list_open = true, .esc_hid_list = true, .restored = "restored prompt", .list_start = null },
        .{ .name = "empty composer, restored $ word", .draft = "", .agent_list_open = false, .restored = "run $de", .list_start = "run ".len },
        .{ .name = "Esc hid the draft's list, restored $ word", .agent_list_open = false, .esc_hid_list = true, .restored = "run $de", .list_start = "use $de\n\nrun ".len },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);
        var store = try test_session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        const sid = blk: {
            var model = "test-model".*;
            const writer = try test_session_adapter.Session.create(alloc, &store, home, .app, .{
                .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
                .language = types.ConversationLanguage.default(),
                .permission_state = .{},
            });
            defer writer.close();
            try writer.commitTurn(.{ .assistant = .{
                .user = .{ .text = @constCast("turn one") },
                .assistant = @constCast("done"),
            } }, types.ConversationLanguage.default());
            _ = try writer.recordInputAccepted(case.restored);
            break :blk try alloc.dupe(u8, writer.id());
        };
        defer alloc.free(sid);

        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        defer App.AgentsAppRuntime.deinitChildren(&app);
        defer app.instances.agents_menu.deinit(alloc);
        const persistence = &app.main_agent.session_persistence;
        defer {
            persistence.pending_input_restore.deinit();
            if (persistence.v2) |v2| v2.close();
        }
        persistence.v2 = try test_session_adapter.Session.resumeSession(alloc, &store, .{ .id = sid }, home, .app);
        try persistence.pending_input_restore.queue(persistence.v2.?.id(), persistence.v2.?.pendingInputsReader());
        _ = try addTestChildAgent(&app, "child-1");
        const skills = [_]skill_runtime.Skill{.{
            .name = "demo",
            .description = "demo",
            .path = "/tmp/demo/SKILL.md",
            .source = .workspace_shared,
        }};
        app.skills.items = @constCast(&skills);
        defer app.skills.items = &.{};

        if (case.draft.len > 0) {
            try sendTerminalBytes(&app, case.draft);
            try std.testing.expect(app.skills.menu.active);
        }
        if (case.esc_hid_list) {
            try sendTerminalBytes(&app, "\x1b[27u");
            try std.testing.expect(!app.skills.menu.active);
        }
        if (case.agent_list_open) {
            try sendTerminalBytes(&app, "\x18");
            try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
        }

        try persistence.pending_input_restore.startQueued();
        @import("core/app/restore_test_controls.zig").awaitRunning(&persistence.pending_input_restore);
        try App.SessionAppRuntime.pollPendingInputRestore(&app, app.screenAgent());

        errdefer std.debug.print("case={s} composer=\"{s}\" cursor={d}\n", .{ case.name, app.input_runtime.edit_state.input.items, app.input_runtime.edit_state.cursor });
        const text = app.input_runtime.edit_state.input.items;
        const separator: []const u8 = if (case.draft.len > 0) "\n\n" else "";
        const expected_text = try std.mem.concat(alloc, u8, &.{ case.draft, separator, case.restored });
        defer alloc.free(expected_text);
        try std.testing.expectEqualStrings(expected_text, text);
        try std.testing.expectEqual(text.len, app.input_runtime.edit_state.cursor);
        try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
        const menu = &app.skills.menu;
        const shown_start: ?usize = if (menu.active and app.skills.menuVisible(text)) (if (menu.target) |target| target.start else null) else null;
        try std.testing.expectEqual(case.list_start, shown_start);
        try std.testing.expectEqual(case.list_start != null, menu.active);
    }
}

/// Fails unless the `$` list shows on screen for the `$` word that starts at
/// `start`, or shows nowhere when `start` is null.
fn expectSkillListAt(app: *App, start: ?usize) !void {
    const menu = &app.skills.menu;
    const text = app.input_runtime.edit_state.input.items;
    const shown_start: ?usize = if (menu.active and app.skills.menuVisible(text)) (if (menu.target) |target| target.start else null) else null;
    try std.testing.expectEqual(start, shown_start);
    try std.testing.expectEqual(start != null, menu.active);
}

const demo_skills = [_]skill_runtime.Skill{.{
    .name = "demo",
    .description = "demo",
    .path = "/tmp/demo/SKILL.md",
    .source = .workspace_shared,
}};

test "a failed or launch prompt that fx puts in the composer opens the $ list of its $ word at the cursor" {
    const alloc = std.testing.allocator;
    const Source = enum { failed_prompt, launch_prompt };
    const Case = struct {
        source: Source,
        prompt: []const u8,
        // Where the `$` word of the list shown starts, or null when none shows.
        list_start: ?usize,
    };
    const cases = [_]Case{
        .{ .source = .failed_prompt, .prompt = "run $de", .list_start = "run ".len },
        .{ .source = .failed_prompt, .prompt = "run it", .list_start = null },
        .{ .source = .launch_prompt, .prompt = "run $de", .list_start = "run ".len },
    };
    for (cases) |case| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        app.skills.items = @constCast(&demo_skills);
        defer app.skills.items = &.{};

        switch (case.source) {
            .failed_prompt => try failPromptOnScreen(&app, case.prompt),
            // `fx --resume <prompt>` whose picker closed and opened no
            // session (D112): the prompt waits in the composer, unsent.
            .launch_prompt => {
                app.main_agent.submission.launch_prompt = try alloc.dupe(u8, case.prompt);
                app.main_agent.submission.launch_prompt_waits = true;
                try App.InputSubmitRuntime.collectLaunchPromptFacts(&app, max_prompt_history);
            },
        }

        errdefer std.debug.print("source={t} composer=\"{s}\"\n", .{ case.source, app.input_runtime.edit_state.input.items });
        try std.testing.expectEqualStrings(case.prompt, app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(case.prompt.len, app.input_runtime.edit_state.cursor);
        try expectSkillListAt(&app, case.list_start);
    }
}

test "a failed prompt that closes a model picker over a $ draft gives the draft back with its $ list, unless Esc hid it" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |esc_hid_list| {
        var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(io_mod.getIo());
        var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
        defer app.shell.deinit(alloc);
        defer app.pacer.deinit(alloc);
        defer app.input_runtime.deinit(alloc);
        app.skills.items = @constCast(&demo_skills);
        defer app.skills.items = &.{};
        try sendTerminalBytes(&app, "use $de");
        try std.testing.expect(app.skills.menu.active);
        if (esc_hid_list) {
            try sendTerminalBytes(&app, "\x1b[27u");
            try std.testing.expect(!app.skills.menu.active);
        }
        // The worker asks for a model, so the picker sets the draft aside.
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(&app.main_agent);
        try handlers.open_model_picker(handlers.ctx);
        try std.testing.expect(app.input_runtime.model_picker_draft != null);
        try std.testing.expect(!app.skills.menu.active);

        try failPromptOnScreen(&app, "failed prompt");

        errdefer std.debug.print("esc_hid_list={} composer=\"{s}\"\n", .{ esc_hid_list, app.input_runtime.edit_state.input.items });
        try std.testing.expect(app.input_runtime.model_picker_draft == null);
        try std.testing.expectEqualStrings("use $de", app.input_runtime.edit_state.input.items);
        try expectSkillListAt(&app, if (esc_hid_list) null else "use ".len);
    }
}

test "a forked prompt that ends in a $ word opens its $ list in the composer" {
    const alloc = std.testing.allocator;
    const test_session_adapter = @import("core/session/session_adapter.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try test_session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    const sid = blk: {
        var model = "test-model".*;
        const writer = try test_session_adapter.Session.create(alloc, &store, home, .app, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        defer writer.close();
        try writer.commitTurn(.{ .assistant = .{
            .user = .{ .text = @constCast("run $de") },
            .assistant = @constCast("done"),
        } }, types.ConversationLanguage.default());
        break :blk try alloc.dupe(u8, writer.id());
    };
    defer alloc.free(sid);

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.deinit();
    app.workspace_root = try alloc.dupe(u8, home);
    // A catalog fetched just now for this access, so the fork's warmup
    // starts no fetch: a unit test has no network (R7.3). A fetch's open
    // job would outlive the App and leak when its lookup ends late.
    app.model_cache.state = .ready;
    app.model_cache.requested_access = model_catalog.AccessMetadata.init(app.auth.modelCatalogAccess());
    app.model_cache.last_attempt_ms = model_catalog.clockMs();
    const persistence = &app.main_agent.session_persistence;
    persistence.v2 = try test_session_adapter.Session.resumeSession(alloc, &store, .{ .id = sid }, home, .app);
    app.skills.items = @constCast(&demo_skills);
    defer app.skills.items = &.{};

    try App.SessionAppRuntime.openForkMenu(&app, &app.main_agent);
    try std.testing.expect(persistence.fork_menu.active());
    try sendTerminalBytes(&app, "\r");
    try std.testing.expect(!app.model_cache.fetch_in_flight);
    try std.testing.expect(app.model_cache.thread == null);

    errdefer std.debug.print("composer=\"{s}\"\n", .{app.input_runtime.edit_state.input.items});
    try std.testing.expect(!persistence.fork_menu.active());
    try std.testing.expect(!std.mem.eql(u8, sid, persistence.v2.?.id()));
    try std.testing.expectEqualStrings("run $de", app.input_runtime.edit_state.input.items);
    try expectSkillListAt(&app, "run ".len);
}

test "a failed prompt of the agent the agent list opened on stays with it while the list previews another agent" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    defer app.main_screen.draft.deinit(alloc);
    const runtime = App.AgentsAppRuntime;
    const other = try addTestChildAgent(&app, "other");

    // The list opens on main and previews the other agent, which puts that
    // agent on screen; the composer stays the list's search box.
    try runtime.openMenu(&app);
    try std.testing.expect(try runtime.moveMenu(&app, 1, 10));
    try std.testing.expect(app.agent_on_screen == other);
    try app.input_runtime.edit_state.setText(alloc, "oth");

    try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .restore_failed_prompt = @constCast("main failed prompt") });
    try App.tickAgentInContext({}, &app, &app.main_agent);

    // The list stays open on the agent it previews, its search stays, and
    // main keeps its prompt in its own draft.
    try std.testing.expect(runtime.menuActive(&app));
    try std.testing.expect(app.agent_on_screen == other);
    try std.testing.expectEqualStrings("oth", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("main failed prompt", app.main_screen.draft.edit.input.items);

    // Esc goes back to main, with its prompt in the composer.
    try std.testing.expect(try runtime.backMenu(&app));
    try std.testing.expect(app.agent_on_screen == null);
    try std.testing.expectEqualStrings("main failed prompt", app.input_runtime.edit_state.input.items);
}

test "the agent list holds the composer as its search, so a typed $ opens no skill list under it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    _ = try addTestChildAgent(&app, "first");
    const skills = [_]skill_runtime.Skill{.{
        .name = "demo",
        .description = "demo",
        .path = "/tmp/demo/SKILL.md",
        .source = .workspace_shared,
    }};
    app.skills.items = @constCast(&skills);
    defer app.skills.items = &.{};
    try App.AgentsAppRuntime.openMenu(&app);

    try std.testing.expect(@import("core/app/input_paste_runtime.zig").PasteEditRuntime(App).composerBorrowedAsQuery(&app));
    for ("$demo") |byte| try app.handleTerminalInputByte(byte);

    try std.testing.expect(App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expect(!app.skills.menu.active);
}

test "Ctrl+C that closes the agent list ends an exit armed before the list opened" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    _ = try addTestChildAgent(&app, "first");
    try App.AgentsAppRuntime.openMenu(&app);
    // The list can open while the exit hint shows.
    app.input_runtime.gestures.ctrl_c_exit_armed_ms = io_mod.milliTimestamp();

    try sendTerminalBytes(&app, "\x03");
    try std.testing.expect(!App.AgentsAppRuntime.menuActive(&app));
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(!app.should_exit);

    try sendTerminalBytes(&app, "\x03");
    try std.testing.expect(!app.should_exit);
}

test "wait card: the Enter after Change model reaches the /model picker the card opened" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    defer for ([_]*agents.Agent{ &app.main_agent, &refuser.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, refuser, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // The card's "Change model" opened the picker: the Enter that picks a row
    // there is the picker's, not the draft's the card hid.
    try app.openModelPickerFor(&refuser.agent);
    try std.testing.expect(app.input_runtime.picker.activeModelCommand(&app.input_runtime.edit_state) != null);
    app.wait_card_enter_guard.arm();
    const with_picker = App.InputAppRuntime.dropEnterAfterCardAnswer(&app, &app.main_agent, '\r');
    try std.testing.expectEqual(false, with_picker);

    // With no picker open, the same Enter is the draft's, and stays dropped.
    try app.input_runtime.textReplacementState().replace(alloc, "keep me");
    try std.testing.expect(app.input_runtime.picker.activeModelCommand(&app.input_runtime.edit_state) == null);
    app.wait_card_enter_guard.arm();
    const without_picker = App.InputAppRuntime.dropEnterAfterCardAnswer(&app, &app.main_agent, '\r');
    try std.testing.expectEqual(true, without_picker);
}

test "wait card: a draft survives the Change model picker, through the pick and through a close" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    try giveTestPreferences(alloc, refuser, "openai/gpt-5");
    defer for ([_]*agents.Agent{ &app.main_agent, &refuser.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
        if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    };
    testLiveWait(&app, refuser, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // The person typed a draft, with the cursor partway through it.
    const draft = "keep my draft";
    try app.input_runtime.textReplacementState().replace(alloc, draft);
    app.input_runtime.edit_state.cursor = 5;

    // The card's "Change model": the picker borrows the composer as its query
    // box. The Enter that picks ends the picker first, then the choice applies
    // and gives the draft back exactly.
    try app.openModelPickerFor(&refuser.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    app.input_runtime.inputResetState().clearCurrent(app.alloc);
    try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
        &app,
        &app.main_agent,
        "openai/gpt-5-mini",
        .auto,
        false,
        false,
    );
    try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 5), app.input_runtime.edit_state.cursor);

    // And the same when the person leaves the picker without a choice.
    try app.openModelPickerFor(&refuser.agent);
    app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .model);
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);
    try std.testing.expectEqualStrings(draft, app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 5), app.input_runtime.edit_state.cursor);
}

test "wait card: a closed subagent takes the view's model target with it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const refuser = try addTestChildAgent(&app, "refuser-id");
    refuser.name = try alloc.dupe(u8, "refuser");
    // The close below frees the child, prompts included.
    defer app.main_agent.approval_prompt.deinit(alloc);
    defer app.main_agent.question_prompt.deinit(alloc);
    testLiveWait(&app, refuser, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // The person has a draft, and the card's Change model opened the picker
    // for the subagent.
    try app.input_runtime.textReplacementState().replace(alloc, "keep me");
    app.input_runtime.edit_state.cursor = 4;
    try app.openModelPickerFor(&refuser.agent);
    try std.testing.expect(app.model_choice_target == &refuser.agent);

    // The parent closes the subagent while its picker is still open.
    _ = try App.AgentsAppRuntime.stopSubagentsForSwitch(&app, &app.main_agent);

    // No picker target points at the freed child, and the draft is back.
    try std.testing.expect(app.model_choice_target == null);
    try std.testing.expectEqualStrings("keep me", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);
}

test "wait card: the picker the out-of-credits answer opens keeps the view's draft" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));

    // The person has a draft, and the subagent's out-of-credits answer opens
    // the picker through its worker's event.
    try app.input_runtime.textReplacementState().replace(alloc, "keep me");
    app.input_runtime.edit_state.cursor = 4;
    var handlers = app_callbacks.Bindings(App).workerEventHandlers(&payer.agent);
    try handlers.open_model_picker(handlers.ctx);
    try std.testing.expect(app.model_choice_target == &payer.agent);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);

    // Closing the picker without a choice gives the draft back exactly.
    app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .model);
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);
    try std.testing.expectEqualStrings("keep me", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 4), app.input_runtime.edit_state.cursor);
}

test "wait card: the view holds the subagent's item while its picker is open" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    try app.openModelPickerFor(&payer.agent);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);

    // The picker is the view's own: the footer does not ask the person to go
    // to it, and the row says waiting, exactly as the card would.
    try std.testing.expect(App.AgentsAppRuntime.viewShows(&app, payer));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", app.hiddenAgentWaitingNote(&buf));
}

test "wait card: the picker the subagent's own answer opened keeps the card back before it shows" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));

    // "Switch to another model" queued the picker, and its event waits for
    // the main loop: the card is not lent in the pass before it opens, so it
    // never flashes under the picker.
    try payer.agent.worker.pushEvent(std.heap.c_allocator, .open_model_picker);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
}

test "wait card: a view's picker for one subagent lends no other item" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    const later = try addTestChildAgent(&app, "later-id");
    later.name = try alloc.dupe(u8, "later");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent, &later.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    testLiveWait(&app, later, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // The view's picker for the older item is its one modal: the newer item's
    // card is not lent beside it (`tests/tla/subagent/ViewWaits.tla`
    // OneAtATime).
    try app.openModelPickerFor(&payer.agent);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
}

test "wait card: the view lends the oldest item again once the picker closes" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    const later = try addTestChildAgent(&app, "later-id");
    later.name = try alloc.dupe(u8, "later");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent, &later.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.quota, "Out of credits \u{b7} press Esc to end this turn"));
    testLiveWait(&app, later, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));

    // The older item's card is the view's one item.
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == payer);

    // A picker opens for the newer item: the card the view holds goes back,
    // because the picker is its one modal.
    try app.openModelPickerFor(&later.agent);
    App.AgentsAppRuntime.settleLentWaitCard(&app);
    try std.testing.expect(app.wait_card_lender == null);

    // Closed without a choice: the oldest item is lent again.
    app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .model);
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == payer);
    try std.testing.expectEqualStrings("payer", app.main_agent.wait_card_prompt.nameText());
}

test "wait card: a finished turn's row shows no card, and the footer names it" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, payer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    // The turn ends and leaves the recovery's row behind. The live-wait guard
    // keeps the card away, and the footer still names the subagent, so the
    // person is never told nothing.
    payer.agent.worker.worker_processing = false;
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("payer needs you", app.hiddenAgentWaitingNote(&buf));
}

test "wait card: the alternate screen holds the card back until it closes" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const writer = try addTestChildAgent(&app, "writer-id");
    writer.name = try alloc.dupe(u8, "writer");
    defer for ([_]*agents.Agent{ &app.main_agent, &writer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
    };
    testLiveWait(&app, writer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(&app);
    try std.testing.expect(App.AgentsAppRuntime.waitCardFor(&app, &app.main_agent) != null);

    // The full transcript takes the terminal: the card is not drawn over it.
    app.terminal.alternate_screen_owner = .full_transcript;
    defer app.terminal.alternate_screen_owner = .none;
    try std.testing.expect(App.AgentsAppRuntime.waitCardFor(&app, &app.main_agent) == null);
}

/// Points fx's own files at a temporary `home` for one test, as
/// `src/core/app/app_session_runtime.zig` does, and keeps sound off.
const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .map = std.process.Environ.Map.init(alloc) };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        try self.map.put("FX_SOUND", "0");
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

/// The person's global settings saved under `home`, or null when nothing
/// wrote them. Caller owns the text.
fn readUserSettings(alloc: Allocator, home: []const u8) !?[]u8 {
    const path = try std.Io.Dir.path.join(alloc, &.{ home, ".fx", "settings.json" });
    defer alloc.free(path);
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &file, 1 << 20);
}

/// A subagent that keeps its own preferences, as an attached child does.
fn giveTestPreferences(alloc: Allocator, child: *app_agents_runtime.ChildAgent, model: []const u8) !void {
    child.agent.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, model),
        .effort = .auto,
        .fast_mode = false,
    };
}

test "wait card: a model chosen for a subagent in the view is kept in its session, never the user settings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try giveTestPreferences(alloc, payer, "openai/gpt-5");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
        if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    };

    // The view picked this model for the subagent that waits.
    app.model_choice_target = &payer.agent;
    try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
        &app,
        &app.main_agent,
        "openai/gpt-5-mini",
        .auto,
        false,
        false,
    );

    // The subagent's own session keeps it, and the person's settings are
    // never written at all.
    try std.testing.expectEqualStrings("openai/gpt-5-mini", payer.agent.session_persistence.session_preferences.?.model);
    const settings = try readUserSettings(alloc, home);
    defer if (settings) |text| alloc.free(text);
    try std.testing.expect(settings == null);
}

test "wait card: a subagent's pick that a ConfigChange hook allows reaches the subagent after the picker closes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    try test_home.map.put("PATH", "/usr/bin:/bin");

    const hooks_text = "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"gate\",\"command\":\"sleep 0.2\"}]}]}}";
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const hooks_path = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
    defer alloc.free(hooks_path);
    try io_mod.writeFileAtomic(alloc, hooks_path, hooks_text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), hooks_path, std.Io.File.Permissions.fromMode(0o600), .{});
    {
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = home });
        defer listed.deinit();
        _ = try hooks_host.folder_trust.apply(alloc, home, &listed);
    }

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.model_cache.deinit();
    defer app.provider_selection.deinit();
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer {
        app.hook_gate.deinit();
        if (app.user_hooks) |*rt| rt.deinit();
    }
    app.workspace_root = try alloc.dupe(u8, home);
    defer {
        alloc.free(app.workspace_root);
        app.workspace_root = "";
    }
    var hook_runtime = try hooks_host.Runtime.init(alloc, .{
        .enabled = true,
        .home = home,
        .workspace_root = home,
    });
    hook_runtime.native.base_env = &test_home.map;
    hook_runtime.refresh();
    app.user_hooks = hook_runtime;

    {
        const cache_alloc = std.heap.c_allocator;
        const id = try cache_alloc.dupe(u8, "openai/gpt-5-mini");
        errdefer cache_alloc.free(id);
        const model_type = try cache_alloc.dupe(u8, "language");
        errdefer cache_alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(cache_alloc);
        try efforts.append(cache_alloc, types.ReasoningEffort.literal("low"));
        try efforts.append(cache_alloc, types.ReasoningEffort.literal("high"));
        try app.model_cache.catalog.append(cache_alloc, .{
            .id = id,
            .model_type = model_type,
            .has_reasoning = true,
            .reasoning_efforts = efforts,
        });
        app.model_cache.state = .ready;
    }

    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try giveTestPreferences(alloc, payer, "openai/gpt-5");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
        if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    };

    const main_model_before = try alloc.dupe(u8, provider_runtime.modelOf(&app, &app.main_agent));
    defer alloc.free(main_model_before);
    const main_effort_before = app.main_agent.effort;

    app.model_choice_target = &payer.agent;
    const picked_effort = types.ReasoningEffort.literal("high");
    try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
        &app,
        &app.main_agent,
        "openai/gpt-5-mini",
        picked_effort,
        false,
        false,
    );

    try std.testing.expect(app.hook_gate.pending != null);

    // Simulates the next tick after the picker closes while the hook gate still waits.
    App.AgentsAppRuntime.settleModelChoiceTarget(&app);

    const job = app.hook_gate.gate.current orelse return error.HookGateNotStarted;
    try std.testing.expect(@import("core/shared/testing_listener.zig").waitFor(&job.done, 10_000));
    try app_commands.Handlers(App).collectHookGateFacts(&app);
    try std.testing.expect(app.hook_gate.pending == null);

    try std.testing.expectEqualStrings("openai/gpt-5-mini", payer.agent.session_persistence.session_preferences.?.model);
    try std.testing.expectEqualStrings("high", payer.agent.effort.label());
    try std.testing.expectEqualStrings(main_model_before, provider_runtime.modelOf(&app, &app.main_agent));
    try std.testing.expectEqualStrings(main_effort_before.label(), app.main_agent.effort.label());
    const settings = try readUserSettings(alloc, home);
    defer if (settings) |text| alloc.free(text);
    try std.testing.expect(settings == null);
}

const HookHeldOutcome = enum { allow, deny, abort };

/// A ConfigChange hook that answers `outcome`: it allows or refuses after a
/// short wait, or runs until Esc stops it.
fn hookHeldConfigChange(outcome: HookHeldOutcome) []const u8 {
    return switch (outcome) {
        .allow => "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"gate\",\"command\":\"sleep 0.2\"}]}]}}",
        .deny => "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"gate\",\"command\":\"sleep 0.2; echo no model change >&2; exit 2\"}]}]}}",
        .abort => "{\"hooks\":{\"ConfigChange\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"gate\",\"command\":\"sleep 30\"}]}]}}",
    };
}

/// A profile whose hooks are `hooks_text`, every one trusted, and an App on it
/// with a catalog that has `openai/gpt-5-mini` and two subagents: `payer`,
/// which keeps its own preferences on `openai/gpt-5`, and `other`. `init` fills
/// the fixture in place, because the App points into itself.
const HookHeldFixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    test_home: *TestHome,
    sink: std.Io.File,
    app: App,
    payer: *app_agents_runtime.ChildAgent,
    other: *app_agents_runtime.ChildAgent,
    /// Main's model before the test, to show a pick never reaches main.
    main_model_before: []u8,

    fn init(self: *HookHeldFixture, alloc: Allocator, hooks_text: []const u8) !void {
        self.alloc = alloc;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.test_home = try TestHome.install(alloc, self.home);
        errdefer self.test_home.deinit();
        try self.test_home.map.put("PATH", "/usr/bin:/bin");
        try self.writeTrustedHooks(hooks_text);

        self.sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        errdefer self.sink.close(io_mod.getIo());
        self.app = App{ .alloc = alloc, .shell = .{ .stdout_file = self.sink } };
        errdefer self.deinitApp();
        const app = &self.app;
        app.rebindAfterInit(&app.main_agent);
        app.workspace_root = try alloc.dupe(u8, self.home);
        var hook_runtime = try hooks_host.Runtime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.home,
        });
        hook_runtime.native.base_env = &self.test_home.map;
        hook_runtime.refresh();
        app.user_hooks = hook_runtime;
        try addTestCatalogModel(app, "openai/gpt-5-mini");

        self.payer = try addTestChildAgent(app, "payer-id");
        self.payer.name = try alloc.dupe(u8, "payer");
        try giveTestPreferences(alloc, self.payer, "openai/gpt-5");
        self.other = try addTestChildAgent(app, "other-id");
        self.other.name = try alloc.dupe(u8, "other");
        self.main_model_before = try alloc.dupe(u8, provider_runtime.modelOf(app, &app.main_agent));
    }

    fn deinit(self: *HookHeldFixture) void {
        self.alloc.free(self.main_model_before);
        self.deinitApp();
        self.sink.close(io_mod.getIo());
        self.test_home.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn deinitApp(self: *HookHeldFixture) void {
        const alloc = self.alloc;
        const app = &self.app;
        for (app.child_agents.items) |child| deinitTestAgentParts(alloc, &child.agent);
        deinitTestAgentParts(alloc, &app.main_agent);
        if (app.workspace_root.len != 0) {
            alloc.free(app.workspace_root);
            app.workspace_root = &.{};
        }
        app.hook_gate.deinit();
        if (app.user_hooks) |*rt| rt.deinit();
        app.instances.agents_menu.deinit(alloc);
        App.AgentsAppRuntime.deinitChildren(app);
        app.auth.deinit(alloc);
        app.provider_selection.deinit();
        app.model_cache.deinit();
        app.input_runtime.deinit(alloc);
        app.pacer.deinit(alloc);
        app.shell.deinit(alloc);
    }

    fn writeTrustedHooks(self: *HookHeldFixture, hooks_text: []const u8) !void {
        const alloc = self.alloc;
        try self.tmp.dir.createDirPath(io_mod.getIo(), ".fx");
        const hooks_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(hooks_path);
        try io_mod.writeFileAtomic(alloc, hooks_path, hooks_text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), hooks_path, std.Io.File.Permissions.fromMode(0o600), .{});
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = self.home, .workspace_root = self.home });
        defer listed.deinit();
        _ = try hooks_host.folder_trust.apply(alloc, self.home, &listed);
    }

    /// Submits a pick of `openai/gpt-5-mini` at high effort in the model
    /// picker opened for `agent`, over the draft "keep my draft", as the
    /// picker's caller does: over a cleared composer.
    fn submitPickFor(self: *HookHeldFixture, agent: *agents.Agent) !void {
        const app = &self.app;
        try app.input_runtime.textReplacementState().replace(self.alloc, "keep my draft");
        try app.openModelPickerFor(agent);
        app.input_runtime.inputResetState().clearCurrent(self.alloc);
        try self.submitPick();
    }

    /// Submits a pick of `openai/gpt-5-mini` at high effort with no picker
    /// target: main's own pick, as Ctrl+P or main's worker picker submits it.
    fn submitPick(self: *HookHeldFixture) !void {
        try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
            &self.app,
            &self.app.main_agent,
            "openai/gpt-5-mini",
            types.ReasoningEffort.literal("high"),
            false,
            false,
        );
    }

    /// Lets the waiting hook check answer, Esc stopping it for `.abort`, and
    /// runs the tick that takes the answer.
    fn answer(self: *HookHeldFixture, outcome: HookHeldOutcome) !void {
        // Esc twice; a close may already have stopped the check.
        if (outcome == .abort) _ = self.app.hook_gate.cancel();
        const job = self.app.hook_gate.gate.current orelse return error.HookGateNotStarted;
        try std.testing.expect(@import("core/shared/testing_listener.zig").waitFor(&job.done, 10_000));
        try app_commands.Handlers(App).collectHookGateFacts(&self.app);
    }

    /// Closes `payer` as the agent list or its parent does (`dropHosted`),
    /// which frees it and its own state: the test must not read `payer` after
    /// this.
    fn closePayer(self: *HookHeldFixture) void {
        _ = App.AgentsAppRuntime.dropHosted(&self.app, self.payer);
        self.payer = undefined;
    }

    fn payerModel(self: *const HookHeldFixture) []const u8 {
        return self.payer.agent.session_persistence.session_preferences.?.model;
    }
};

/// An agent's own prompts and preferences, which the App's deinit leaves to
/// its owner in a test.
fn deinitTestAgentParts(alloc: Allocator, agent: *agents.Agent) void {
    agent.approval_prompt.deinit(alloc);
    agent.question_prompt.deinit(alloc);
    if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    agent.session_persistence.session_preferences = null;
}

/// Adds `id` to the model catalog with low and high effort, and marks the
/// catalog ready.
fn addTestCatalogModel(app: *App, id_text: []const u8) !void {
    return addTestCatalogModelWithLevels(app, id_text, &.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") });
}

/// Adds `id` to the model catalog with `levels`, and marks the catalog ready.
fn addTestCatalogModelWithLevels(app: *App, id_text: []const u8, levels: []const types.ReasoningEffort) !void {
    const cache_alloc = std.heap.c_allocator;
    const id = try cache_alloc.dupe(u8, id_text);
    errdefer cache_alloc.free(id);
    const model_type = try cache_alloc.dupe(u8, "language");
    errdefer cache_alloc.free(model_type);
    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(cache_alloc);
    try efforts.appendSlice(cache_alloc, levels);
    try app.model_cache.catalog.append(cache_alloc, .{
        .id = id,
        .model_type = model_type,
        .has_reasoning = true,
        .reasoning_efforts = efforts,
    });
    app.model_cache.state = .ready;
}

const standing_pick_model = "acme/unlisted-model";

/// Main's pick of `standing_pick_model`, which no catalog entry lists, at high
/// effort with the effort standing: a typed `/model <id> high` when the model
/// list was not read (`setting_change.PickedModel.effort_stands`).
fn submitStandingPick(app: *App) !void {
    try @import("core/session/session_commands.zig").Commands(App).selectPickFrom(app, &app.main_agent, .{
        .model = standing_pick_model,
        .fast_mode = false,
        .ultrafast_mode = false,
        .effort_stands = true,
    }, model_capabilities.resolveForApp(App, app, standing_pick_model), types.ReasoningEffort.literal("high"));
}

test "a pick whose effort stands asks the ConfigChange hook, and a refusal keeps the model and the effort" {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(std.testing.allocator, hookHeldConfigChange(.deny));
    defer fixture.deinit();
    const app = &fixture.app;
    const effort_before = app.main_agent.effort;

    try submitStandingPick(app);
    try std.testing.expect(app.hook_gate.pending != null);
    try fixture.answer(.deny);

    try std.testing.expect(app.hook_gate.pending == null);
    try std.testing.expectEqualStrings(fixture.main_model_before, provider_runtime.modelOf(app, &app.main_agent));
    try std.testing.expectEqualStrings(effort_before.label(), app.main_agent.effort.label());
}

test "a pick whose effort stands keeps its level, and requests fit it once the catalog lists the model" {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(std.testing.allocator, hookHeldConfigChange(.allow));
    defer fixture.deinit();
    const app = &fixture.app;

    try submitStandingPick(app);
    try std.testing.expect(app.hook_gate.pending != null);
    try fixture.answer(.allow);
    try std.testing.expectEqualStrings(standing_pick_model, provider_runtime.modelOf(app, &app.main_agent));
    try std.testing.expectEqualStrings("high", app.main_agent.effort.label());

    // The catalog lists the model later, without high: the saved level stays,
    // and a request sends the level it fits to, as for a saved effort.
    try addTestCatalogModelWithLevels(app, standing_pick_model, &.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("medium") });
    const capabilities = app.resolvedModelCapabilitiesOf(&app.main_agent, standing_pick_model);
    try std.testing.expectEqualStrings("high", app.main_agent.effort.label());
    try std.testing.expectEqualStrings("medium", model_capabilities.effectiveEffort(capabilities, app.main_agent.effort).label());
}

const HookHeldMeanwhile = enum { sign_in_opens, newer_card_picker, newer_ctrl_p, subagent_closes };

/// A card's model pick for `payer`, submitted and held by a trusted
/// ConfigChange hook, while `meanwhile` happens; the hook then answers with
/// `outcome`. The submitted pick is not a menu: whatever closes or opens
/// while its hook runs, only the hook's answer ends it, and its end touches
/// no picker that opened after it. A subagent that closes takes its pick with
/// it, and main stays as it was.
fn runHookHeldCardPick(alloc: Allocator, outcome: HookHeldOutcome, meanwhile: HookHeldMeanwhile) !void {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(alloc, hookHeldConfigChange(outcome));
    defer fixture.deinit();
    const app = &fixture.app;

    try fixture.submitPickFor(&fixture.payer.agent);
    try std.testing.expect(app.hook_gate.pending != null);
    // Submitting ended the picker: the draft is back and no picker holds it.
    try std.testing.expect(app.model_choice_target == null);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == null);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);

    switch (meanwhile) {
        .sign_in_opens => app.auth.openOnboardingPicker(alloc),
        .newer_card_picker => {
            try app.openModelPickerFor(&fixture.other.agent);
            try app.input_runtime.textReplacementState().replace(alloc, "/model gp");
        },
        .newer_ctrl_p => {
            app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
            app.model_cache.menu.active = true;
            try app.input_runtime.textReplacementState().replace(alloc, "gp");
        },
        // The close a person or a parent makes: `payer` leaves the list and is
        // freed, and its hook check goes with it.
        .subagent_closes => fixture.closePayer(),
    }
    App.AgentsAppRuntime.settleModelChoiceTarget(app);
    try fixture.answer(outcome);
    try std.testing.expect(app.hook_gate.pending == null);

    // Only the hook's answer decides the pick, and a gone subagent drops it.
    if (meanwhile != .subagent_closes) {
        try std.testing.expectEqualStrings(if (outcome == .allow) "openai/gpt-5-mini" else "openai/gpt-5", fixture.payerModel());
    }
    try std.testing.expectEqualStrings(fixture.main_model_before, provider_runtime.modelOf(app, &app.main_agent));
    // Its end touches no picker that opened after it.
    switch (meanwhile) {
        .sign_in_opens => {
            try std.testing.expect(app.auth.pickerView().active);
            try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
        },
        .newer_card_picker => {
            try std.testing.expect(app.model_choice_target == &fixture.other.agent);
            try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
            try std.testing.expectEqualStrings("/model gp", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
        },
        .newer_ctrl_p => {
            try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .ctrl_p);
            try std.testing.expectEqualStrings("gp", app.input_runtime.edit_state.input.items);
            try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
        },
        .subagent_closes => try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items),
    }
}

test "a submitted card pick that a hook holds ends only by its hook's answer, and its end leaves a newer picker alone" {
    for (std.enums.values(HookHeldOutcome)) |outcome| {
        for (std.enums.values(HookHeldMeanwhile)) |meanwhile| {
            runHookHeldCardPick(std.testing.allocator, outcome, meanwhile) catch |err| {
                std.debug.print("outcome={t} meanwhile={t}\n", .{ outcome, meanwhile });
                return err;
            };
        }
    }
}

/// What the person does while a hook holds main's own pick.
const MainPickMeanwhile = enum { shows_subagent, shows_subagent_and_back, opens_card_picker };

/// Main's own pick, held by a trusted ConfigChange hook while `meanwhile`
/// happens; the hook then answers with `outcome`. Main's choice lives in the
/// screen's selection, so its pick applies only with main on screen and never
/// lands on a subagent shown instead; and its end leaves a newer picker opened
/// for a subagent alone.
fn runHookHeldMainPick(alloc: Allocator, outcome: HookHeldOutcome, meanwhile: MainPickMeanwhile) !void {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(alloc, hookHeldConfigChange(outcome));
    defer fixture.deinit();
    const app = &fixture.app;
    try std.testing.expect(!std.mem.eql(u8, fixture.main_model_before, "openai/gpt-5-mini"));

    try fixture.submitPick();
    try std.testing.expect(app.hook_gate.pending != null);

    switch (meanwhile) {
        .shows_subagent => try App.AgentsAppRuntime.show(app, fixture.payer),
        .shows_subagent_and_back => {
            try App.AgentsAppRuntime.show(app, fixture.payer);
            try App.AgentsAppRuntime.show(app, null);
        },
        .opens_card_picker => {
            try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
            try app.openModelPickerFor(&fixture.other.agent);
            try app.input_runtime.textReplacementState().replace(alloc, "/model gp");
        },
    }
    try fixture.answer(outcome);
    try std.testing.expect(app.hook_gate.pending == null);
    const main_model_after = try alloc.dupe(u8, provider_runtime.modelOf(app, &app.main_agent));
    defer alloc.free(main_model_after);
    if (meanwhile == .shows_subagent) try App.AgentsAppRuntime.show(app, null);

    const applies = outcome == .allow and meanwhile != .shows_subagent;
    try std.testing.expectEqualStrings(if (applies) "openai/gpt-5-mini" else fixture.main_model_before, main_model_after);
    try std.testing.expectEqualStrings("openai/gpt-5", fixture.payerModel());
    if (meanwhile == .opens_card_picker) {
        try std.testing.expect(app.model_choice_target == &fixture.other.agent);
        try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
        try std.testing.expectEqualStrings("/model gp", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    }
}

test "a hook-held pick for main applies only while main is on screen, and its end leaves a newer picker alone" {
    for (std.enums.values(HookHeldOutcome)) |outcome| {
        for (std.enums.values(MainPickMeanwhile)) |meanwhile| {
            runHookHeldMainPick(std.testing.allocator, outcome, meanwhile) catch |err| {
                std.debug.print("outcome={t} meanwhile={t}\n", .{ outcome, meanwhile });
                return err;
            };
        }
    }
}

/// Two subagent waits, `payer`'s older than `other`'s. The person answers
/// `payer`'s card with a model pick, held by a trusted ConfigChange hook that
/// answers with `outcome`. While the hook decides, `payer`'s request is being
/// answered, not waiting for the person, and the held pick stands where its
/// picker stood: the view lends nothing beside it, so Esc twice reaches the
/// check, and the footer names `other` instead. A refused or stopped pick
/// leaves `payer` waiting, and its card, the oldest, comes back.
fn runHookHeldWait(alloc: Allocator, outcome: HookHeldOutcome) !void {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(alloc, hookHeldConfigChange(outcome));
    defer fixture.deinit();
    const app = &fixture.app;
    const payer = fixture.payer;
    const other = fixture.other;
    testLiveWait(app, payer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    testLiveWait(app, other, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(app);
    try std.testing.expect(app.wait_card_lender == payer);

    try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
    try std.testing.expect(try app.answerWaitCard(.change_model));
    try std.testing.expect(app.model_choice_target == &payer.agent);
    app.input_runtime.inputResetState().clearCurrent(alloc);
    try fixture.submitPick();
    try std.testing.expect(app.hook_gate.pending != null);

    App.AgentsAppRuntime.lendPrompt(app);
    var buf: [128]u8 = undefined;
    try std.testing.expect(app.wait_card_lender == null);
    try std.testing.expect(!app.main_agent.wait_card_prompt.isActive());
    try std.testing.expect(!app.requestWaitsForUser(&payer.agent));
    try std.testing.expectEqualStrings("other needs you", app.hiddenAgentWaitingNote(&buf));
    // The keys stay with the composer and its draft.
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);

    try fixture.answer(outcome);
    try std.testing.expect(app.hook_gate.pending == null);
    try std.testing.expectEqualStrings(if (outcome == .allow) "openai/gpt-5-mini" else "openai/gpt-5", fixture.payerModel());
    if (outcome != .allow) {
        try std.testing.expect(app.requestWaitsForUser(&payer.agent));
        App.AgentsAppRuntime.lendPrompt(app);
        try std.testing.expect(app.wait_card_lender == payer);
    }
}

test "while a hook holds a subagent's card pick, its view lends no card until the hook decides" {
    for (std.enums.values(HookHeldOutcome)) |outcome| {
        runHookHeldWait(std.testing.allocator, outcome) catch |err| {
            std.debug.print("outcome={t}\n", .{outcome});
            return err;
        };
    }
}

test "a card lent when main's own pick starts its hook check goes back until the hook decides" {
    for (std.enums.values(HookHeldOutcome)) |outcome| {
        var fixture: HookHeldFixture = undefined;
        try fixture.init(std.testing.allocator, hookHeldConfigChange(outcome));
        defer fixture.deinit();
        const app = &fixture.app;
        errdefer std.debug.print("outcome={t}\n", .{outcome});
        testLiveWait(app, fixture.other, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
        App.AgentsAppRuntime.lendPrompt(app);
        try std.testing.expect(app.wait_card_lender == fixture.other);

        try fixture.submitPick();
        try std.testing.expect(app.hook_gate.pending != null);
        // The pass after the key: the held pick is the view's, so the card goes back.
        App.AgentsAppRuntime.settleLentWaitCard(app);
        App.AgentsAppRuntime.lendPrompt(app);
        try std.testing.expect(app.wait_card_lender == null);

        try fixture.answer(outcome);
        App.AgentsAppRuntime.lendPrompt(app);
        try std.testing.expect(app.wait_card_lender == fixture.other);
    }
}

test "closing a subagent while a hook checks its card pick ends the check, and the next wait is lent" {
    const alloc = std.testing.allocator;
    var fixture: HookHeldFixture = undefined;
    // The hook would run for 30 seconds: only the close can end it sooner.
    try fixture.init(alloc, hookHeldConfigChange(.abort));
    defer fixture.deinit();
    const app = &fixture.app;
    testLiveWait(app, fixture.payer, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    testLiveWait(app, fixture.other, testWaitStatus(.rejected, "The provider rejected this request \u{b7} press Esc"));
    App.AgentsAppRuntime.lendPrompt(app);
    try std.testing.expect(app.wait_card_lender == fixture.payer);
    try std.testing.expect(try app.answerWaitCard(.change_model));
    app.input_runtime.inputResetState().clearCurrent(alloc);
    try fixture.submitPick();
    const job = app.hook_gate.gate.current orelse return error.HookGateNotStarted;
    App.AgentsAppRuntime.lendPrompt(app);
    try std.testing.expect(app.wait_card_lender == null);

    // The check belongs to `payer`, so its close ends the check: no view
    // waits on it, and the next wait is lent where Esc reaches it.
    fixture.closePayer();
    try std.testing.expect(@import("core/shared/testing_listener.zig").waitFor(&job.done, 5_000));
    App.AgentsAppRuntime.lendPrompt(app);
    try std.testing.expect(app.wait_card_lender == fixture.other);
    try app_commands.Handlers(App).collectHookGateFacts(app);
    try std.testing.expect(app.hook_gate.pending == null);
    try std.testing.expectEqualStrings(fixture.main_model_before, provider_runtime.modelOf(app, &app.main_agent));
    try std.testing.expect(app.wait_card_lender == fixture.other);
}

/// Whether a notice on the screen on view says `text`.
fn testNoticeShown(app: *App, text: []const u8) bool {
    for (app.shell.notebook.entries.items) |entry| {
        if (entry != .semantic_notice) continue;
        if (std.mem.find(u8, entry.semantic_notice.body, text) != null) return true;
    }
    return false;
}

/// The kinds of change a hook check holds, each dropped by its own finish.
const DroppedKind = enum { model_pick, setting_pick, permission_mode };

/// A change of `kind` held by a 30-second hook, whose agent closes while the
/// hook runs: a card pick whose subagent closes, or a permission mode change
/// whose first instance closes. The drop names the close, not a session change.
fn runDropAfterClose(alloc: Allocator, kind: DroppedKind) !void {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(alloc, switch (kind) {
        .model_pick => "{\"hooks\":{\"PreModelSwitch\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"gate\",\"command\":\"sleep 30\"}]}]}}",
        .setting_pick, .permission_mode => hookHeldConfigChange(.abort),
    });
    defer fixture.deinit();
    const app = &fixture.app;
    const expected = switch (kind) {
        .model_pick => "The model change was dropped: its agent closed while its hooks ran.",
        .setting_pick => "The setting change was dropped: its agent closed while its hooks ran.",
        .permission_mode => "The permission mode change was dropped: its agent closed while its hooks ran.",
    };
    switch (kind) {
        .model_pick, .setting_pick => {
            try fixture.submitPickFor(&fixture.payer.agent);
            try std.testing.expect(app.hook_gate.pending != null);
            fixture.closePayer();
        },
        .permission_mode => {
            _ = try addTestInstanceAgent(app, "second");
            const Permissions = app_permission_runtime.Runtime(App);
            const target: types.PermissionMode = if (Permissions.modeOf(app, &app.main_agent) == .auto) .ask else .auto;
            try std.testing.expectEqual(app_permission_runtime.ModeChange.pending, try Permissions.trySelectMode(app, &app.main_agent, target, .typed));
            try App.AgentsAppRuntime.closeFirstInstance(app);
        },
    }
    try fixture.answer(.allow);
    try std.testing.expect(app.hook_gate.pending == null);
    try std.testing.expect(testNoticeShown(app, expected));
    try std.testing.expect(!testNoticeShown(app, "the session changed while its hooks ran"));
}

test "a hook-held change dropped because its agent or instance closed names the close" {
    for (std.enums.values(DroppedKind)) |kind| {
        runDropAfterClose(std.testing.allocator, kind) catch |err| {
            std.debug.print("kind={t}\n", .{kind});
            return err;
        };
    }
}

test "a hook-held pick for main dropped because a subagent is on screen keeps the session text" {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(std.testing.allocator, hookHeldConfigChange(.allow));
    defer fixture.deinit();
    const app = &fixture.app;
    try fixture.submitPick();
    try App.AgentsAppRuntime.show(app, fixture.payer);
    try fixture.answer(.allow);
    try std.testing.expect(app.hook_gate.pending == null);
    try std.testing.expect(testNoticeShown(app, "The setting change was dropped: the session changed while its hooks ran."));
    try App.AgentsAppRuntime.show(app, null);
}

test "a PostModelSwitch result of a first instance that closed is dropped, not shown on the instance left" {
    const alloc = std.testing.allocator;
    var fixture: HookHeldFixture = undefined;
    try fixture.init(alloc, "{\"hooks\":{\"PostModelSwitch\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"post\",\"command\":\"sleep 0.3; printf '%s' '{\\\"systemMessage\\\":\\\"first closed switch\\\"}'\"}]}]}}");
    defer fixture.deinit();
    const app = &fixture.app;
    const second = try addTestInstanceAgent(app, "second");
    // Main has no saved session, as when the session store cannot open, so a
    // session check alone cannot tell the instances apart.
    try std.testing.expect(app_session_runtime.Runtime(App).activeSessionId(&app.main_agent) == null);

    try fixture.submitPick();
    const pending = app.hook_gate.pending orelse return error.PostModelSwitchNotStarted;
    try std.testing.expect(pending.change == .model_switched);
    try App.AgentsAppRuntime.closeFirstInstance(app);
    try std.testing.expect(app.screenAgent() == &second.agent);
    try fixture.answer(.allow);
    try std.testing.expect(app.hook_gate.pending == null);

    for (app.shell.notebook.entries.items) |entry| {
        if (entry != .semantic_notice) continue;
        try std.testing.expect(std.mem.find(u8, entry.semantic_notice.body, "first closed switch") == null);
    }
}

/// Who switched model, and where the person is when its PostModelSwitch
/// hook answers.
const SwitchedAgent = enum { subagent_from_main, main_then_shows_subagent };

/// A model switch whose PostModelSwitch hook prints a notice. The switch has
/// already applied, so its notice belongs to the agent that switched and shows
/// wherever the screen is when the hook answers.
fn runObservedSwitch(alloc: Allocator, who: SwitchedAgent) !void {
    var fixture: HookHeldFixture = undefined;
    try fixture.init(alloc, "{\"hooks\":{\"PostModelSwitch\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"post\",\"command\":\"sleep 0.2; printf '%s' '{\\\"systemMessage\\\":\\\"switch noted\\\"}'\"}]}]}}");
    defer fixture.deinit();
    const app = &fixture.app;

    switch (who) {
        .subagent_from_main => {
            try fixture.submitPickFor(&fixture.payer.agent);
            try std.testing.expectEqualStrings("openai/gpt-5-mini", fixture.payerModel());
        },
        .main_then_shows_subagent => {
            try fixture.submitPick();
            try std.testing.expectEqualStrings("openai/gpt-5-mini", provider_runtime.modelOf(app, &app.main_agent));
        },
    }
    // No PreModelSwitch hook runs, so the switch applied; its PostModelSwitch check runs now.
    const pending = app.hook_gate.pending orelse return error.PostModelSwitchNotStarted;
    try std.testing.expect(pending.change == .model_switched);
    if (who == .main_then_shows_subagent) try App.AgentsAppRuntime.show(app, fixture.payer);
    try fixture.answer(.allow);
    try std.testing.expect(app.hook_gate.pending == null);

    var shown = false;
    for (app.shell.notebook.entries.items) |entry| {
        if (entry != .semantic_notice) continue;
        if (std.mem.find(u8, entry.semantic_notice.body, "switch noted") != null) shown = true;
    }
    try std.testing.expect(shown);
}

test "a PostModelSwitch hook's notice shows wherever the screen is, for the agent that switched" {
    for (std.enums.values(SwitchedAgent)) |who| {
        runObservedSwitch(std.testing.allocator, who) catch |err| {
            std.debug.print("who={t}\n", .{who});
            return err;
        };
    }
}

test "wait card: a subagent's own model choice on its screen is kept in its session too" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    const payer = try addTestChildAgent(&app, "payer-id");
    payer.name = try alloc.dupe(u8, "payer");
    try giveTestPreferences(alloc, payer, "openai/gpt-5");
    defer for ([_]*agents.Agent{ &app.main_agent, &payer.agent }) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
        if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    };

    // The subagent is on its own screen and no view's picker targets it, as
    // after `/model` there: the same commit (`handleModel` reaches
    // `setResolvedModel`, then `persistPreferenceTargets` for that agent).
    try std.testing.expect(app.model_choice_target == null);
    try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
        &app,
        &payer.agent,
        "openai/gpt-5-mini",
        .auto,
        false,
        false,
    );

    try std.testing.expectEqualStrings("openai/gpt-5-mini", payer.agent.session_persistence.session_preferences.?.model);
    const settings = try readUserSettings(alloc, home);
    defer if (settings) |text| alloc.free(text);
    try std.testing.expect(settings == null);
}

test "wait card: the screen's own model choice still writes the user settings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();

    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    var app = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer for ([_]*agents.Agent{&app.main_agent}) |agent| {
        agent.approval_prompt.deinit(alloc);
        agent.question_prompt.deinit(alloc);
        if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    };

    // Main's own choice, with no subagent involved.
    try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
        &app,
        &app.main_agent,
        "openai/gpt-5-mini",
        .auto,
        false,
        false,
    );

    const settings = try readUserSettings(alloc, home);
    defer if (settings) |text| alloc.free(text);
    const text = settings orelse return error.UserSettingsMissing;
    try std.testing.expect(std.mem.find(u8, text, "openai/gpt-5-mini") != null);
}

test "an approval in one instance does not revive another instance's older bash grant" {
    const alloc = std.testing.allocator;
    const Permission = app_permission_runtime.Runtime(App);
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    var app = App{ .alloc = alloc };
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer Permission.deinitSessionGrants(&app, &app.main_agent);
    const second = try addTestChildAgent(&app, "instance-2");
    second.agent.role = .instance;
    defer App.AgentsAppRuntime.shutdownChildren(&app);

    try Permission.allowForSession(&app, &second.agent, "run_command", "echo x", shell_snapshot.processOwner().approvalEpoch());
    shell_snapshot.processOwner().markDirty(.user_reload);
    try Permission.allowForSession(&app, &app.main_agent, "run_command", "echo x", shell_snapshot.processOwner().approvalEpoch());

    const second_grants = try Permission.copyGrants(&app, &second.agent, alloc);
    defer types.freePermissionGrantSlice(alloc, second_grants);
    try std.testing.expect(!permissions.sessionGrantAllowed(second_grants, "run_command", "echo x"));

    const main_grants = try Permission.copyGrants(&app, &app.main_agent, alloc);
    defer types.freePermissionGrantSlice(alloc, main_grants);
    try std.testing.expect(permissions.sessionGrantAllowed(main_grants, "run_command", "echo x"));
}

test "terminal queries after init go to the queue of the app at its final address" {
    const transcript_io = @import("ui/transcript/io.zig");
    const terminal_bytes = @import("ui/terminal/terminal.zig");
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    // `App.init` bootstraps a local app, which sets the one tty writer on
    // itself, and then returns a copy of it.
    const local = try alloc.create(App);
    defer alloc.destroy(local);
    local.* = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    local.init_address = @intFromPtr(local);
    local.terminal.tty_writer = .{ .shell = &local.shell, .metrics = &local.metrics };
    var app = local.*;
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.auth.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    // The writer's shell and metrics: the words the check finds.
    try std.testing.expectEqual(@as(usize, 2), app.pointersIntoInitLocal(null));
    app.rebindAfterInit(&app.main_agent);
    try std.testing.expectEqual(@as(usize, 0), app.pointersIntoInitLocal(null));

    // A busy terminal takes none of the query, so it waits in the queue.
    var tty = transcript_io.TestTty{ .file = sink, .budget = 0 };
    app.shell.test_tty = &tty;
    try app.terminal.requestThemeBackground();
    try std.testing.expectEqual(terminal_bytes.theme_background_query_with_fence.len, app.shell.terminal_owed.len);
    try std.testing.expectEqual(@as(usize, 0), local.shell.terminal_owed.len);
}

test "the init pointer check reads pointers by type, not stale bytes beside them" {
    const alloc = std.testing.allocator;
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(io_mod.getIo());
    const local = try alloc.create(App);
    defer alloc.destroy(local);
    local.* = App{ .alloc = alloc, .shell = .{ .stdout_file = sink } };
    local.init_address = @intFromPtr(local);
    var app = local.*;
    defer app.shell.deinit(alloc);
    defer app.pacer.deinit(alloc);
    defer app.input_runtime.deinit(alloc);
    defer app.auth.deinit(alloc);
    defer App.AgentsAppRuntime.deinitChildren(&app);
    defer app.instances.agents_menu.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), app.pointersIntoInitLocal(null));

    // A resumed launch queues its pending inputs with the sequence it read
    // up to. The flag byte of that `?u64` is followed by padding, which can
    // keep the bytes of an old stack address (FXC-3333).
    const restore = &app.main_agent.session_persistence.pending_input_restore;
    defer restore.state = .idle;
    var id = "session".*;
    restore.state = .{ .queued = .{ .session_id = &id, .reader = .{ .store = undefined, .host = undefined, .up_to_seq = 5 } } };
    const seq = &restore.state.queued.reader.up_to_seq;
    comptime std.debug.assert(@sizeOf(?u64) == 2 * @sizeOf(usize));
    const stale = ((@intFromPtr(local) + 0x100) & ~@as(usize, 0xff)) | 0x01;
    @as(*usize, @ptrFromInt(@intFromPtr(seq) + @sizeOf(u64))).* = stale;
    try std.testing.expectEqual(@as(?u64, 5), seq.*);
    try std.testing.expectEqual(@as(usize, 0), app.pointersIntoInitLocal(null));

    // A pointer in a tagged union's active payload still counts, and stops
    // counting once that payload is no longer active.
    restore.state = .{ .running = @ptrFromInt(@intFromPtr(local) + 64) };
    var first: App.InitLocalPointer = undefined;
    try std.testing.expectEqual(@as(usize, 1), app.pointersIntoInitLocal(&first));
    try std.testing.expectEqual(@as(usize, 64), first.target);
    try std.testing.expectEqual(@intFromPtr(&restore.state.running) - @intFromPtr(&app), first.offset);
    restore.state = .idle;
    try std.testing.expectEqual(@as(usize, 0), app.pointersIntoInitLocal(null));
}

test "the init pointer check reads every word where the type cannot say which is live" {
    var old: [4]usize = .{ 0, 0, 0, 0 };
    const Bytes = struct { raw: [16]u8 align(@alignOf(usize)) = @splat(0), seq: u64 = 0 };
    const Untagged = union { word: usize, at: *const usize };
    const Holder = struct { bytes: Bytes = .{}, untagged: Untagged = .{ .word = 0 } };
    var held: Holder = .{};
    var scan: App.InitLocalScan = .{ .base = @intFromPtr(&held), .old = @intFromPtr(&old), .old_len = @sizeOf(@TypeOf(old)), .first = null };
    scan.value(Holder, &held);
    try std.testing.expectEqual(@as(usize, 0), scan.found);

    // An integer field is data, so it never counts, however it looks.
    held.bytes.seq = @intFromPtr(&old[1]);
    scan.value(Holder, &held);
    try std.testing.expectEqual(@as(usize, 0), scan.found);

    // A byte buffer and an untagged union may hold an address.
    std.mem.writeInt(usize, held.bytes.raw[8..16], @intFromPtr(&old[2]), builtin.target.cpu.arch.endian());
    held.untagged = .{ .at = &old[3] };
    scan.value(Holder, &held);
    try std.testing.expectEqual(@as(usize, 2), scan.found);
}
