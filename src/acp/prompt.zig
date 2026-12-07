const std = @import("std");
const image_snapshots = @import("../builtins/image_snapshots.zig");
const observation = @import("../libfx/agent/agent.zig").runtime_observation;
const testing_allocator = @import("shared").testing_allocator;
const fake_server = @import("../core/mcp_host/fake_server.zig");
const mcp_runtime = @import("../core/mcp_host/runtime.zig");
const skill_contract = @import("../libfx/skills/skills.zig").skill_contract;
const std_builtin = @import("builtin");
const continuation = @import("../libfx/continuation/continuation.zig");
const command_admission = @import("../libfx/permissions/permissions.zig").command_admission;
const auth_runtime = @import("../core/auth/auth_runtime.zig");
const credentials = @import("../core/auth/credentials.zig");
const secret = @import("../core/auth/secret.zig");
const model_provider = @import("../libfx/model/model.zig").model_provider;
const host_module = @import("../libfx/lib.zig").host;
const host_target = @import("shared").target;
const session_title_generation = @import("../libfx/session/session.zig").session_title_generation;
const token_pass = @import("shared").token_pass;
const token_pass_team = @import("../core/gateway/token_pass_team.zig");
const js_host_tools = if (host_target.is_wasm)
    @import("../core/hosts/js_host_tools.zig")
else
    struct {};
const js_host_permission = if (host_target.is_wasm)
    @import("../core/hosts/js_host_permission.zig")
else
    struct {};
const js_host_journal = if (host_target.is_wasm)
    @import("../core/hosts/js_host_journal.zig")
else
    struct {};
const js_host_steering = if (host_target.is_wasm)
    @import("../core/hosts/js_host_steering.zig")
else
    struct {};
const io_mod = @import("shared").io;
const select_watch = @import("shared").select_watch;
const host_attachments = @import("../libfx/lib.zig").host_attachments;
const image_attachments = @import("../core/images/image_attachments.zig");
const image_data = @import("../libfx/images/images.zig").image_data;
const jsonrpc = @import("../protocol/jsonrpc.zig");
const frame_writer = @import("../protocol/libfx/writer.zig");
const acp_types = @import("../protocol/acp/types.zig");
const fx_messages = @import("../protocol/libfx/fx_messages.zig");
const turn_updates = @import("../protocol/libfx/turn_updates.zig");
const turn_sink = @import("../protocol/libfx/sink.zig");
const turn_messages = @import("../protocol/libfx/turn_messages.zig");
const sh_fx = @import("../protocol/fx/sh_fx.zig");
const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
const server = @import("server.zig");
const configured_providers = @import("configured_providers.zig");
const secret_test = @import("../core/auth/secret.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_contract = @import("../libfx/mcp/mcp.zig").mcp_contract;
const sessions = @import("sessions.zig");
const client_instructions = @import("client_instructions.zig");
const tool_call_identities = @import("../libfx/mcp/mcp.zig").tool_call_identities;
const agent_runtime = @import("../libfx/agent/agent.zig").agent_runtime;
const libfx = @import("../libfx/lib.zig");
const runtime_user_hooks = @import("../libfx/agent/agent.zig").runtime_user_hooks;
const agent_execution_memory = @import("../libfx/agent/agent.zig").execution_memory;
const diff_mod = @import("shared").diff;
const file_mutation = @import("../host/tools/file_mutation.zig");
const file_mutation_contract = @import("../libfx/lib.zig").file_mutation_contract;
const catalog_state = @import("../libfx/mcp/mcp.zig").catalog_state;
const mcp_elicitation = @import("../libfx/mcp/mcp.zig").elicitation;
const request_recovery_rules = @import("../libfx/recovery/recovery.zig");
const mrtr = @import("../libfx/mcp/mcp.zig").mrtr;
const mcp_tools = @import("../libfx/mcp/mcp.zig").features_tools;
const permission_auto_classifier = @import("../host/permissions/auto_classifier.zig");
const auto_classifier_context = @import("../libfx/lib.zig").auto_classifier_context;
const permission_targets = @import("../host/permissions/permission_targets.zig");
const permission_gate = @import("../libfx/permissions/permissions.zig").permission_gate;
const permissions = @import("../libfx/permissions/permissions.zig");
const permission_request = @import("../libfx/permissions/permissions.zig").permission_request;
const session_codec = @import("../libfx/session/session.zig").session_codec;
const session_log = @import("../libfx/session/session.zig").session_log;
const session_store = @import("../libfx/session/session.zig").session_store;
const session_adapter = @import("../libfx/session/session.zig").session_adapter;
const turn_capture = @import("../core/workspace/turn_capture.zig");
const libfx_journal = @import("../protocol/libfx/libfx_journal.zig");
const journal_events = @import("../libfx/agent/agent.zig").runtime_journal;
const libfx_steering = @import("../protocol/libfx/libfx_steering.zig");
const session_child_store = @import("../libfx/session/session.zig").session_child_store;
const session_runtime = @import("../libfx/session/session.zig");
const subagent_agent_adapter = @import("../host/subagent/agent_adapter.zig");
const subagent_domain = @import("../libfx/subagent/subagent.zig").domain;
const subagent_execution = @import("../libfx/subagent/subagent.zig").execution;
const subagent_model_contract = @import("../libfx/subagent/subagent.zig").model_contract;
const gateway_model_catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const skill_runtime = @import("../libfx/skills/skills.zig").skill_runtime;
const skill_invocation = @import("../libfx/skills/skills.zig").skill_invocation;
const context_contract = @import("../libfx/lib.zig").workspace.context_contract;
const config_runtime = @import("../core/config/config_runtime.zig");
const model_capabilities = @import("../libfx/model/model.zig").model_capabilities;
const provider_set = @import("../core/gateway/provider_set.zig");
const mode_registry = @import("../libfx/modes/modes.zig").mode_registry;
const debug_trace = @import("shared").debug_trace;
const display_width = @import("shared").display_width;
const text_utils = @import("shared").text_utils;
const tool_projection_mod = @import("../libfx/tools/tools.zig").tool_projection;
const model_tool_schema = @import("../libfx/tools/tools.zig").model_tool_schema;
const tool_admission = @import("../host/tools/tool_admission.zig");
const profile_loader = @import("../host/profiles/profile_loader.zig");
const tool_dispatch = @import("../libfx/tools/tools.zig").tool_dispatch;
const tool_specs = @import("../libfx/tools/tools.zig").tool_specs;
const tool_set_contract = @import("../libfx/tools/tools.zig").tool_set;
const tool_mcp_runtime = @import("../libfx/tools/tools.zig").tool_mcp_runtime;
const tool_presentation = @import("../libfx/tools/tools.zig").tool_presentation;
const tool_call_presentation = @import("../protocol/libfx/tool_call_presentation.zig");
const member_tools = @import("member_tools.zig");
const tool_result_errors = @import("../libfx/tools/tools.zig").tool_result_errors;
const tool_runtime = @import("../host/tools/tool_runtime.zig");
const command_output_content = @import("../libfx/tools/tools.zig").command_output_content;
const builtin_tools = @import("../builtins/tools.zig");
const shell_projection = @import("../builtins/shell_projection.zig");
const test_builtin_gateway = if (std_builtin.is_test)
    @import("../builtins/gateway.zig")
else
    struct {};
const types = @import("shared").types;
const route_recovery_status = @import("../libfx/lib.zig").route_recovery_status;
const history_range = @import("shared").history_range;
const worker_runtime = @import("../libfx/agent/agent.zig").worker_runtime;
const compaction_activity = @import("../libfx/activity/activity.zig").compaction_activity;
const activity_status = @import("../libfx/activity/activity.zig").activity_status;
const agent_stream_provider = @import("../libfx/agent/agent.zig").stream_provider;
const libfx_hooks = @import("../protocol/libfx/libfx_hooks.zig");
const runtime_gateway_step = @import("../libfx/agent/agent.zig").runtime_gateway_step;

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;

pub const no_active_session_rpc_error = jsonrpc.RpcError{
    .code = ErrorCode.invalid_params,
    .message = "No active session",
};
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const McpHasToolFn = tool_mcp_runtime.HasToolFn;
const toolUpdateContentText = turn_updates.toolUpdateContentText;
const ToolCallCard = turn_updates.ToolCallCard;
const notice_space = turn_updates.notice_space;
const noticeTitle = turn_updates.noticeTitle;
const deliverNotice = turn_updates.deliverNotice;

pub const TerminalOutcome = union(enum) {
    stop_reason: acp_types.StopReason,
    rpc_error: jsonrpc.RpcError,
};

fn promptInputFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.OutOfMemory => err,
        error.UnsupportedPromptImage => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompt blocks are not supported in this runtime",
        } },
        error.InvalidPromptImage,
        error.InvalidImageId,
        error.ImageIdOverflow,
        error.UnsupportedImageType,
        error.ImageSnapshotMediaTypeMismatch,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid image prompt block",
        } },
        error.ImageTooLarge => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompt exceeds size limit",
        } },
        error.PromptImagesTooLarge => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Prompt images exceed the attachment limit",
        } },
        else => err,
    };
}

/// Whether `images` fit one libfx prompt: at most
/// `image_attachments.max_libfx_prompt_images` of them, holding at most
/// `max_libfx_prompt_images_bytes` together. An open stages its open turn's
/// images on top of the session's image window, and counts on this.
fn fitsLibfxPrompt(images: []const PendingPromptImage) bool {
    if (images.len > image_attachments.max_libfx_prompt_images) return false;
    var bytes: usize = 0;
    for (images) |image| bytes += image.bytes.len;
    return bytes <= image_attachments.max_libfx_prompt_images_bytes;
}

test "a libfx prompt holds at most its limit of images and image bytes" {
    const alloc = std.testing.allocator;
    var media_type = "image/png".*;
    var byte: [1]u8 = .{0x89};
    var images: [image_attachments.max_libfx_prompt_images + 1]PendingPromptImage = @splat(.{ .id = 1, .bytes = &byte, .media_type = &media_type });
    try std.testing.expect(fitsLibfxPrompt(images[0..image_attachments.max_libfx_prompt_images]));
    try std.testing.expect(!fitsLibfxPrompt(&images));
    // Reference-only images count toward the number too.
    var references = images;
    for (&references) |*image| image.bytes = &.{};
    try std.testing.expect(!fitsLibfxPrompt(&references));

    const bytes = try alloc.alloc(u8, image_attachments.max_libfx_prompt_images_bytes + 1);
    defer alloc.free(bytes);
    const exact = [_]PendingPromptImage{.{ .id = 1, .bytes = bytes[1..], .media_type = &media_type }};
    try std.testing.expect(fitsLibfxPrompt(&exact));
    const over = [_]PendingPromptImage{
        .{ .id = 1, .bytes = bytes[0..1024], .media_type = &media_type },
        .{ .id = 2, .bytes = bytes[1024..], .media_type = &media_type },
    };
    try std.testing.expect(!fitsLibfxPrompt(&over));
}

fn promptExecutionFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.ModelImageCapabilityUnavailable,
        error.SubscriptionNativeImageUnavailable,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompts are unavailable for the selected model",
        } },
        else => err,
    };
}

/// A yielded turn stays open in the journal for its host to resume; ending
/// it would lose it (`tests/tla/recovery/Resume.tla` Relaunch).
fn yieldedTurnStop(err: anyerror) ?TerminalOutcome {
    return if (err == error.TurnYielded) .{ .stop_reason = .yielded } else null;
}

fn noInterruptedTurn() TerminalOutcome {
    return .{ .rpc_error = .{
        .code = ErrorCode.invalid_params,
        .message = "No interrupted turn to resume",
    } };
}

/// A resumed request asks the person `need` before it goes out again, and no
/// client of the session can answer (`src/protocol/spec/sh-fx.md`,
/// `sh.fx/continueRecovery`). The turn and its record stay as they are, so a
/// later continueRecovery from a client that takes questions asks again.
fn resumeQuestionUnanswered(need: request_recovery_rules.Status.Need) TerminalOutcome {
    const resume_hint = ". Resume it from a client that takes questions (elicitation.form), or send a new prompt.";
    return .{ .rpc_error = .{
        .code = ErrorCode.invalid_params,
        .message = switch (need) {
            .stale => comptime request_recovery_rules.resumeQuestionText(.stale).? ++ resume_hint,
            else => comptime request_recovery_rules.resumeQuestionText(.crash_loop).? ++ resume_hint,
        },
    } };
}

/// A resumed request asked `need` of a client that could answer, and no
/// answer came, such as for a JSON-RPC error (`src/protocol/spec/sh-fx.md`,
/// `sh.fx/continueRecovery`). Nobody chose, so the turn and its record stay
/// as they are, and the next continueRecovery asks again, as the runner's
/// copy question asks again after it fails (`src/core/runner/setup.zig`
/// `prompt_failed`). The code is the one of every other resume that cannot
/// go on now.
fn resumeQuestionFailed(need: request_recovery_rules.Status.Need) TerminalOutcome {
    const failed_hint = ": the question could not be shown or answered. Resume it again to be asked again.";
    return .{ .rpc_error = .{
        .code = ErrorCode.invalid_params,
        .message = switch (need) {
            .stale => comptime request_recovery_rules.resumeQuestionText(.stale).? ++ failed_hint,
            else => comptime request_recovery_rules.resumeQuestionText(.crash_loop).? ++ failed_hint,
        },
    } };
}

/// Sent to the client when the content filter blocked a reply and every
/// resend of it.
const content_filter_refusal_text = "Blocked by the content filter. Change your request and send it again.";

/// Whether a prompt that failed with `err` ends as refused: the content
/// filter blocked the reply and every resend of it, so `fx acp` lets the
/// user change the request, as the terminal does. libfx (`minimal_kernel`)
/// keeps the failed turn (`tests/e2e/acp.test.ts` "content filter that
/// blocks every resend ends the prompt as refused and leaves the server usable").
fn refusesAfterContentFilter(err: anyerror, content_filter_blocked: bool, minimal_kernel: bool) bool {
    return err == error.ModelError and content_filter_blocked and !minimal_kernel;
}

test "ACP refuses a prompt the content filter kept blocking only on fx acp" {
    try std.testing.expect(refusesAfterContentFilter(error.ModelError, true, false));
    // libfx keeps the failed turn.
    try std.testing.expect(!refusesAfterContentFilter(error.ModelError, true, true));
    // A ModelError without the content filter's status is another failure.
    try std.testing.expect(!refusesAfterContentFilter(error.ModelError, false, false));
    try std.testing.expect(!refusesAfterContentFilter(error.OutOfMemory, true, false));
}

/// Pure final admission for every ACP model request. A persisted or
/// reconfigured session cannot issue an ultrafast request unless the current
/// Gateway catalog still verifies the selected model capability.
fn ultrafastPromptAllowed(
    host: *server.Host,
    session: *const server.ActiveSessionState,
) bool {
    if (!session.ultrafast_mode) return true;
    server.lockCatalog(host);
    defer server.unlockCatalog(host);
    const catalog_ready = host.capability_resolver.catalogEntries() != null;
    const bundle = session.providerSet(host).select(session.provider);
    const capabilities = host.capability_resolver.available(
        session.model,
        bundle.fallbackModelCapabilities(session.model),
    );
    return ultrafastCapabilityAllowed(
        session.provider,
        session.model,
        catalog_ready,
        capabilities,
    );
}

fn ultrafastCapabilityAllowed(
    provider: model_provider.ProviderId,
    model: []const u8,
    catalog_ready: bool,
    capabilities: model_capabilities.Capabilities,
) bool {
    return catalog_ready and model_capabilities.ultrafastSupported(capabilities, provider, model);
}

test "ultrafastPromptAllowed requires a verified Gateway capability on the Ultrafast route" {
    const priced = model_capabilities.Capabilities{ .supports_ultrafast_mode = true };
    try std.testing.expect(ultrafastCapabilityAllowed(.gateway, "openai/gpt-6-astra", true, priced));
    try std.testing.expect(!ultrafastCapabilityAllowed(.codex, "openai/gpt-6-astra", true, priced));
    try std.testing.expect(!ultrafastCapabilityAllowed(.gateway, "openai/gpt-6-astra", false, priced));
    try std.testing.expect(!ultrafastCapabilityAllowed(.gateway, "openai/gpt-6-astra", true, .{}));
    try std.testing.expect(!ultrafastCapabilityAllowed(.gateway, "partner/gpt-6-astra", true, priced));
}

fn fuzzNoticeTitle(_: void, smith: *std.testing.Smith) !void {
    var buffer: [1024]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];
    const title = noticeTitle(text) orelse {
        try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, text, notice_space).len);
        return;
    };
    try std.testing.expect(title.len > 0);
    try std.testing.expectEqual(title.len, std.mem.trim(u8, title, notice_space).len);
    const start = @intFromPtr(title.ptr) - @intFromPtr(text.ptr);
    try std.testing.expect(start + title.len <= text.len);
    if (!std.unicode.utf8ValidateSlice(title)) return;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try acp_types.writeNotice(&out.writer, "info", title);
    // One frame line, and a client reads back the same title.
    try std.testing.expect(std.mem.findScalar(u8, out.written(), '\n') == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(title, parsed.value.object.get("title").?.string);
}

test "a notice title is trimmed text or none on fuzzed text" {
    try std.testing.fuzz({}, fuzzNoticeTitle, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\n",
            "\n\n↻ Restarted the answer\n\n",
            "[context]",
            "[context] \t\r\n",
            "The model stopped without a reply (provider reason: \"\\\x01\x7f). Asking it to continue.",
        }) ++ @import("fuzz_corpus").acp_notice_title.*),
    });
}

/// What a turn uses from its session's settings, copied when the turn starts
/// under `settings_mutex`, so a `session/set_config_option` during the turn
/// changes only later turns, as the TUI's model and effort pickers do, and
/// never frees what this turn reads. Owned; `deinit` zeroes the key before
/// freeing it.
const TurnSettings = struct {
    model: []u8,
    provider: model_provider.ProviderId,
    /// The configured providers that `provider` is bound to, held for the turn.
    providers: ?*configured_providers.List,
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,
    fast_mode: bool,
    ultrafast_mode: bool,
    effort: types.ReasoningEffort,
    /// The client's system prompt as the turn started with it. A prompt a load sets
    /// while the turn runs applies from the next turn.
    client_system_prompt: []u8,

    /// The caller holds `session.settings_mutex`.
    fn capture(alloc: Allocator, session: *const server.ActiveSessionState) !TurnSettings {
        const model = try alloc.dupe(u8, session.model);
        errdefer alloc.free(model);
        const api_key = try alloc.dupe(u8, session.api_key);
        errdefer if (api_key.len > 0) secret.zeroAndFree(alloc, api_key);
        const account_id: ?[]u8 = if (session.account_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (account_id) |id| alloc.free(id);
        const gateway_team: ?[]u8 = if (session.gateway_team) |team| try alloc.dupe(u8, team) else null;
        errdefer if (gateway_team) |team| alloc.free(team);
        const client_system_prompt = try server.dupClientSystemPromptLocked(alloc, session);
        errdefer alloc.free(client_system_prompt);
        return .{
            .model = model,
            .provider = session.provider,
            .providers = configured_providers.holdOrNull(session.providers),
            .api_key = api_key,
            .credential_source = session.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
            .fast_mode = session.fast_mode,
            .ultrafast_mode = session.ultrafast_mode,
            .effort = session.effort,
            .client_system_prompt = client_system_prompt,
        };
    }

    /// `host`'s providers with the turn's configured ones.
    fn providerSet(self: *const TurnSettings, host: *const server.Host) provider_set.Set {
        return configured_providers.setWith(host.cfg.provider_set, self.providers);
    }

    fn deinit(self: *TurnSettings, alloc: Allocator) void {
        configured_providers.dropOrNull(self.providers);
        alloc.free(self.client_system_prompt);
        alloc.free(self.model);
        if (self.api_key.len > 0) secret.zeroAndFree(alloc, self.api_key);
        if (self.account_id) |id| alloc.free(id);
        if (self.gateway_team) |team| alloc.free(team);
        self.* = undefined;
    }
};

/// Gives each `session/prompt` its own id for remote setup's decline marks.
/// It is not the trace's turn counter, which the worker uses, so tracing is unchanged.
var prompt_turn_ids = std.atomic.Value(u64).init(0);

fn nextPromptTurnId() u64 {
    // WASM has no 64-bit atomics. A WASM host never runs remote setup (A4), so one id is enough.
    if (comptime std_builtin.target.os.tag == .wasi) return 1;
    return prompt_turn_ids.fetchAdd(1, .seq_cst) + 1;
}

/// A turn's message state for `session`, which sends through the session's audience.
fn turnUpdates(alloc: Allocator, session: *server.ActiveSessionState, session_id: []const u8) turn_updates.TurnUpdates {
    return .{ .alloc = alloc, .session_id = session_id, .sink = server.sessionSink(session), .command_running = commandRunning };
}

/// Whether the managed executions still run `call_id`'s command for the turn that owns `updates`.
fn commandRunning(updates: *turn_updates.TurnUpdates, call_id: []const u8) bool {
    const ctx: *AcpContext = @fieldParentPtr("updates", updates);
    return ctx.host.managed_executions.commandRunningForOutputContext(@ptrCast(ctx), call_id);
}

const AcpContext = struct {
    alloc: Allocator,
    host: *server.Host,
    /// The session whose turn this is. It stays open until the turn's worker
    /// is reaped, and no other session's state is reached through it.
    session: *server.ActiveSessionState,
    /// This turn's own copy of its session's settings (TurnSettings).
    turn: *const TurnSettings,
    session_id: []const u8,
    /// The turn of this `session/prompt` request (spec U4 decline marks).
    user_turn_id: u64 = 0,
    /// The turn's messages to its session's clients, and the state they keep (`turnUpdates`).
    updates: turn_updates.TurnUpdates,
    stop_reason: acp_types.StopReason = .end_turn,
    /// The request ended on fx's content-filter status: the filter blocked
    /// the reply and every resend of it.
    content_filter_blocked: bool = false,
    /// finalizeTurn saw fx keep this failed turn in its history. A stop after
    /// that, such as a content-filter block, keeps end_turn instead of refusal
    /// (`applyRefusalStopReason`).
    turn_kept: bool = false,
    /// A turn of this request, not a compacted summary, reached the session's
    /// history, so a native resume's taken copy of the stopped turn is no
    /// longer the only one in memory.
    history_committed: bool = false,
    /// A resumed request's question reached a client that could answer, and
    /// no answer came, such as for a JSON-RPC error (`askResumeRetry`), so
    /// the prompt's error says so (`resumeQuestionFailed`).
    resume_question_failed: bool = false,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    /// The mode and permission policy the turn started with. They shape the
    /// offers made at its start (the tool list and the MCP catalog). Permission
    /// decisions read the session's live mode.
    captured_mode: ?[]const u8 = null,
    captured_permission_mode: ?PermissionMode = null,
    current_prompt_input: ?*ParsedPromptInput = null,
    observer: ?*observation.Observer = null,
    /// The web host's steering as this turn saw it: open at least once, and
    /// closed by the turn itself at its finalizing boundary. Steering that
    /// was open and that the host closed is the user's cancel; a host that
    /// never opened steering cancels nothing this way.
    saw_host_steering_open: bool = false,
    closed_host_steering: bool = false,
    /// The MCP host a subagent's turn uses, read once with its mode under the
    /// authority lock, since a reload that keeps the subagent running may set
    /// the session's host. Null for a prompt's own context: a reload joins
    /// the prompt first, so it reads the session's.
    captured_mcp_host: ?struct { host: ?*mcp_host.Host } = null,
    /// Whether this is a subagent's turn: only a subagent's context holds
    /// the MCP host it captured.
    fn isSubagentTurn(self: *const AcpContext) bool {
        return self.captured_mcp_host != null;
    }

    /// The permission mode the turn captured at its start, or else the session's
    /// mode now, read under the lock `session/set_mode` writes it under. It takes
    /// `subagent_authority_mutex`, so the caller holds no lock from it on.
    fn permissionMode(self: *const AcpContext) PermissionMode {
        return self.captured_permission_mode orelse server.liveSessionPermissionMode(self.host, self.session);
    }

    /// The MCP host this turn's tools and approvals use.
    fn mcpHost(self: *const AcpContext) ?*mcp_host.Host {
        if (comptime host_target.is_wasm) return null;
        if (!self.host.cfg.allowsAcpMcp()) return null;
        if (self.captured_mcp_host) |captured| return captured.host;
        return self.session.mcp_host;
    }

    /// Frees the turn's tool-call state. It first detaches the turn from its
    /// commands' output, so no output reaches a freed turn.
    fn deinitPublishedToolCalls(self: *AcpContext) void {
        // Before any ACP lock: a forwarded call holds its entry's output lock
        // while it waits for `command_output_mutex`.
        self.host.managed_executions.detachOutputContext(@ptrCast(self));
        self.updates.deinit();
    }

    /// Makes a stop after a failed turn refused, unless fx kept that turn: a
    /// kept turn stays end_turn, so ACP keeps it in the next prompt
    /// (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut).
    fn applyRefusalStopReason(self: *AcpContext) void {
        if (!self.turn_kept) self.stop_reason = .refused;
    }

    /// Tells the user to change the request after the content filter blocked
    /// the reply. The notice stays for a kept turn, since it says why the reply
    /// stopped; only the stop reason differs.
    fn refuseAfterContentFilter(self: *AcpContext) void {
        self.applyRefusalStopReason();
        self.updates.sendAgentText(self.updates.operationalMessageId(), content_filter_refusal_text) catch |err| {
            debug_trace.logf("acp", "content filter refusal text not sent err={s}", .{@errorName(err)});
        };
    }

    fn mcpToolIdentity(self: *AcpContext, arena: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        if (comptime host_target.is_wasm) return null;
        const h = self.mcpHost() orelse return null;
        return try h.catalog.toolIdentity(arena, name);
    }

    /// Keeps the identity shown for `name` so session/load can replay it
    /// before its server reconnects. A failure costs only replay detail.
    fn rememberToolIdentity(self: *AcpContext, name: []const u8, identity: catalog_state.ToolIdentity) void {
        const session = self.session;
        // The session keeps the record as a setting (D46).
        const target: tool_call_identities.Target = if (session.v2) |v2| .{ .v2 = v2 } else .none;
        session.tool_identities_mutex.lockUncancelable(io_mod.getIo());
        defer session.tool_identities_mutex.unlock(io_mod.getIo());
        session.tool_identities.remember(self.host.alloc, target, name, identity) catch |err| {
            debug_trace.logf("acp", "tool identity not recorded for replay tool={s} err={s}", .{ name, @errorName(err) });
        };
    }

    fn sendToolCallPending(self: *AcpContext, arena: Allocator, call: ToolCall) ![]const u8 {
        if (try self.updates.publishedCallId(call.id)) |published| return published;
        try self.rememberCardIdentity(arena, call);
        return turn_messages.announceCall(&self.updates, self.messageHost(), arena, call);
    }

    /// Whether `call_id` has no card yet. A card that went out already, or
    /// whose announcement failed, is not new: its announcement answers again.
    fn cardIsNew(self: *AcpContext, call_id: []const u8) bool {
        return if (self.updates.publishedCallId(call_id)) |published| published == null else |_| false;
    }

    /// fx acp keeps an MCP call's identity in the session's record (D46)
    /// as the call's card goes out, before the card's message.
    fn rememberCardIdentity(self: *AcpContext, arena: Allocator, call: ToolCall) !void {
        // A toolbox run shows as the tool it runs.
        const shown = try tool_call_presentation.shownCall(arena, call);
        if (self.toolRegistry().lookup(shown.name) != null) return;
        if (try self.mcpToolIdentity(arena, shown.name)) |identity| self.rememberToolIdentity(shown.name, identity);
    }

    /// What a turn's messages need from fx acp (`turn_messages.Host`).
    fn messageHost(self: *AcpContext) turn_messages.Host {
        return .{ .context = self, .vtable = &message_host_vtable, .minimal_kernel = self.host.cfg.minimalKernel() };
    }

    const message_host_vtable: turn_messages.Host.VTable = .{
        .note_steering_phase = hostNoteSteeringPhase,
        .note_steering_tools_phase = hostNoteSteeringToolsPhase,
        .note_steering_tool = hostNoteSteeringTool,
        .claim_context_notice = hostClaimContextNotice,
        .keep_turn_summary = hostKeepTurnSummary,
        .note_content_filter = hostNoteContentFilter,
        .describe_call = hostDescribeCall,
        .next_compaction_number = hostNextCompactionNumber,
    };

    fn hostNoteSteeringPhase(raw: *anyopaque, step: u64, phase: libfx_steering.Phase) void {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        server.noteSteeringPhase(self.session, step, phase);
    }

    fn hostNoteSteeringToolsPhase(raw: *anyopaque) void {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        server.noteSteeringToolsPhase(self.session);
    }

    fn hostNoteSteeringTool(raw: *anyopaque, call_id: []const u8, started: bool) void {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        server.noteSteeringTool(self.session, call_id, started);
    }

    fn hostClaimContextNotice(raw: *anyopaque, alloc: Allocator, text: []const u8) anyerror!bool {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        return self.session.session_rt.claimContextNotice(alloc, text);
    }

    fn hostKeepTurnSummary(raw: *anyopaque, summary: ?types.TurnSummary) void {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        self.session.turn.turn_summary = summary;
    }

    fn hostNoteContentFilter(raw: *anyopaque) void {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        self.content_filter_blocked = true;
    }

    fn hostDescribeCall(raw: *anyopaque, arena: Allocator, shown: ToolCall) Allocator.Error!tool_call_presentation.ToolCallPresentation {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        const registry = self.toolRegistry();
        const mcp_identity = if (registry.lookup(shown.name) == null) try self.mcpToolIdentity(arena, shown.name) else null;
        return tool_call_presentation.describeToolCall(registry, arena, shown, mcp_identity);
    }

    fn hostNextCompactionNumber(raw: *anyopaque) usize {
        const self: *AcpContext = @ptrCast(@alignCast(raw));
        return nextCompactionNumber(self.session);
    }

    /// The tool context a call uses. Its grants are a copy in `alloc`, taken
    /// under `subagent_authority_mutex`, which `retainAcpGrant` holds while it
    /// grows the session's grants, so a grant kept during the call never frees
    /// what the call reads. The shared web search runtime is configured in the
    /// same locked section, which a credential adoption that re-points it holds
    /// too (`server.adoptSessionCredential`), so the two never interleave.
    fn toolContext(self: *AcpContext, alloc: Allocator) !tool_runtime.Context {
        self.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.host.subagent_authority_mutex.unlock(io_mod.getIo());
        const session = self.session;
        const grants_copy = try types.dupePermissionGrantSlice(alloc, session.session_grants);
        const provider_capabilities = self.turn.providerSet(self.host).select(self.turn.provider).capabilities;
        // A subagent's turn leaves the session's runtime alone. The runtime
        // copies what it is configured with, so this turn's copy can be freed
        // afterwards (`src/host/tools/web_search_runtime.zig` "web search
        // keeps its own copy of what it is configured with").
        if (provider_capabilities.fx_search and !self.isSubagentTurn()) {
            session.turn.web_search_runtime.configure(.{
                .api_key = self.turn.api_key,
                .credential_source = self.turn.credential_source,
                .gateway_team = self.turn.gateway_team,
                .worker_model = self.turn.model,
                .gateway_retry_count = self.host.cfg.gateway_retry_count,
                .gateway_chat_url = self.host.cfg.gateway_chat_url,
            });
        }
        // A root turn's tools read the session's mode now, under the lock above, as its
        // actions do. A subagent turn keeps the mode its admission captured.
        const permission_mode = if (self.isSubagentTurn()) self.captured_permission_mode orelse session.permission_mode else session.permission_mode;
        return self.toolContextWithGrants(grants_copy, permission_mode);
    }

    /// The tool context a call uses, with a grants slice the caller already
    /// owns: a subagent's turn passes an empty one, which
    /// `subagent_agent_adapter.run` replaces with `admission.grants`. The
    /// sign-in is the turn's own copy (`TurnSettings`).
    fn toolContextWithGrants(self: *AcpContext, permission_grants: []const PermissionGrant, permission_mode: PermissionMode) tool_runtime.Context {
        const fourth_main_record = server.holdMain(self.session);
        defer fourth_main_record.drop();
        const fifth_main_record = server.holdMain(self.session);
        defer fifth_main_record.drop();
        const session = self.session;
        const provider_capabilities = self.turn.providerSet(self.host).select(self.turn.provider).capabilities;
        var tc: tool_runtime.Context = .{
            .review_recorder = self.host.cfg.review_recorder,
            .observer = self.observer,
            .workspace_root = session.workspace_root,
            .sandbox_policy = if (comptime !host_target.is_wasm) self.host.sandbox_policy else null,
            .access_scope = session.workspace.access.scope(session.workspace_root),
            .ignored_list_entries = self.host.cfg.ignored_list_entries,
            .max_list_entries = self.host.cfg.max_list_entries,
            .max_read_file_bytes = self.host.cfg.max_read_file_bytes,
            .max_read_file_lines = self.host.cfg.max_read_file_lines,
            .max_read_file_line_len = self.host.cfg.max_read_file_line_len,
            .max_command_output_bytes = self.host.cfg.max_command_output_bytes,
            .max_tool_result_bytes = session.max_tool_result_bytes,
            .auto_compact_percent = self.session.auto_compact_percent,
            .api_key = self.turn.api_key,
            .agent_stream_provider = server.streamProviderFor(self.turn.providerSet(self.host), self.turn.provider),
            .credential_source = self.turn.credential_source,
            .account_id = self.turn.account_id,
            .provider = self.turn.provider,
            .provider_capabilities = provider_capabilities,
            .oauth_transport = self.host.cfg.gateway_provider.oauth_transport,
            .secret_store = self.host.cfg.secret_store,
            .gateway_team = self.turn.gateway_team,
            .model = self.turn.model,
            .gateway_retry_count = self.host.cfg.gateway_retry_count,
            .gateway_chat_url = self.host.cfg.gateway_chat_url,
            .gateway_models_path = self.host.cfg.gateway_models_path,
            .agent_step_limit = session.agent_step_limit,
            .fast_mode = self.turn.fast_mode,
            .ultrafast_mode = self.turn.ultrafast_mode,
            .effort = self.turn.effort,
            .first_call_tool_choice = session.first_call_tool_choice,
            .permission_mode = permission_mode,
            .permission_grants = permission_grants,
            .permission_rules = session.permission_rules,
            .tool_registry = self.toolRegistry(),
            .host_tool_provider = hostToolProvider(session),
            .permission_reviewer_provider = self.turn.providerSet(self.host).select(self.turn.provider).permission_reviewer,
            .auto_classifier = self.auto_classifier,
            .subagent_host = session.subagent_host,
            .subagent_caller_id = session.session_id,
            .user_turn_id = self.user_turn_id,
            .worker = &session.worker,
            .permission_prompter = if (fifth_main_record.initialized) .{
                .observer = self.observer,
                .cancel_flag = &session.turn.cancel_flag,
                .context = @ptrCast(self),
                .request_fn = requestAcpPermission,
                .retain_grant_fn = retainAcpGrant,
                .person_answers = true,
            } else null,
            .cancel_flag = &session.turn.cancel_flag,
            .session = &session.session_rt,
            .session_allocator = self.alloc,
            .skills_dir = if (!self.host.cfg.minimalKernel()) session.workspace.skills.dir else "",
            .context_limits = self.session.context_limits,
            .context_enabled = self.session.context_enabled,
            .context_registry = self.host.cfg.context_registry,
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .mcp_progress_ctx = @ptrCast(self),
            .on_mcp_progress = onMcpProgress,
            .session_child_capability = sessionChildCapability(session),
            .terminal_client = &fourth_main_record.terminal_client,
            .managed_executions = &self.host.managed_executions,
            .ephemeral_command_replay = self.host.managed_executions.replayStore(),
            .web_fetch_runtime = &self.host.web_fetch_runtime,
            .web_fetch_artifact_store = session.session_rt.webFetchArtifactStore(),
            .web_fetch_artifact_error = session.session_rt.webFetchArtifactError(),
            .web_search_runtime_ready = false,
            .web_search_backend = if (provider_capabilities.fx_search) session.turn.web_search_runtime.dispatchBackend() else null,
            .model_capability_resolver = .{
                .ctx = @ptrCast(self),
                .resolve_fn = resolveModelCapabilities,
                .catalog_failure_fn = modelCatalogFailure,
            },
            .model_override_resolver = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveModelOverride,
            },
            .interactive = false,
            .lifecycle_view = self.host.lifecycle_view,
            .lifecycle_scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
        };
        if (comptime !host_target.is_wasm) {
            if (self.mcpHost()) |h| h.catalog.wire(&tc);
        }
        return tc;
    }

    fn modelVisibleProjectContext(self: *const AcpContext) []const u8 {
        if (!self.session.context_enabled) return "";
        return self.session.workspace.context_snapshot.modelVisibleBytes();
    }

    fn toolRegistry(self: *const AcpContext) tool_dispatch.Registry {
        return activeToolSet(self.session).registry;
    }
};

fn activeToolSet(session: *server.ActiveSessionState) tool_set_contract.ToolSet {
    const main_record = server.holdMain(session);
    defer main_record.drop();
    return member_tools.activeToolSet(main_record);
}

/// Runs again, through the host, the calls of a resumed turn the host asked
/// to run again, as the turn's tools run.
const ResumeRerun = struct {
    ctx: *AcpContext,
    cancel_flag: *std.atomic.Value(bool),
    max_result_bytes: usize,
    call_ids: []const []const u8,

    pub fn rerun(self: ResumeRerun, call: types.ToolCall) bool {
        for (self.call_ids) |id| {
            if (!std.mem.eql(u8, id, call.id)) continue;
            const tool = self.ctx.toolRegistry().lookup(call.name) orelse return false;
            return tool.executor_kind == .host and !tool.provider_executed;
        }
        return false;
    }

    /// Null when the turn is cancelled or handed off, or no host can run it.
    /// The client sees the call start and end as it would the first time.
    pub fn run(self: ResumeRerun, alloc: Allocator, call: types.ToolCall) !?tool_dispatch.ToolResult {
        const provider = hostToolProvider(self.ctx.session) orelse return null;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const acp_id = try pendingToolCallId(self.ctx, arena_state.allocator(), call);
        if (self.ctx.observer) |observer| observer.emit(.{ .tool_start = .{ .call = call, .rerun = true } });
        const outcome = provider.call(alloc, call.name, call.id, call.arguments_json, self.max_result_bytes, self.cancel_flag) catch |err| {
            if (self.ctx.observer) |observer| observer.emit(.{ .tool_end = .{
                .call = call,
                .status = if (err == error.Cancelled) "cancelled" else "failure",
                .error_name = @errorName(err),
            } });
            if (err == error.Cancelled) return null;
            return err;
        };
        const failed = switch (outcome) {
            .success => false,
            .failure => true,
            .rich => |content| content.is_error,
        };
        const text: []const u8 = switch (outcome) {
            .success, .failure => |value| value,
            .rich => |content| content.text,
        };
        const shown = tool_call_presentation.toolUpdateContentText(failed, text);
        if (self.ctx.observer) |observer| observer.emit(.{ .tool_end = .{
            .call = call,
            .status = if (failed) "failure" else "success",
            .output = text,
        } });
        const sent = if (failed)
            self.ctx.updates.sendToolCallErrorWithCommandResult(acp_id, shown, null)
        else
            self.ctx.updates.sendToolCallCompletedWithCommandResult(acp_id, shown, null);
        sent catch |err| {
            debug_trace.logf("session", "event=libfx_resume_rerun_result_unpublished call={s} err={s}", .{ call.id, @errorName(err) });
        };
        return outcome;
    }
};

fn hostToolProvider(session: *server.ActiveSessionState) ?tool_dispatch.HostToolProvider {
    const main_record = server.holdMain(session);
    defer main_record.drop();
    if (main_record.host_tools.tools.len == 0) return null;
    return .{
        .context = @ptrCast(session),
        .call_fn = callHostToolWithSchemaTypes,
    };
}

/// Calls a host tool on this backend with `hostToolArguments`, so both
/// backends send the same input.
fn callHostToolWithSchemaTypes(
    raw_session: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const session: *server.ActiveSessionState = @ptrCast(@alignCast(raw_session));
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const sent = try hostToolArguments(arena_state.allocator(), main_record.host_tools.dynamic_tools, name, arguments_json);
    if (comptime host_target.is_wasm) {
        return js_host_tools.provider().call(alloc, name, call_id, sent, max_result_bytes, cancel_flag);
    }
    return callHostTool(raw_session, alloc, name, call_id, sent, max_result_bytes, cancel_flag);
}

/// The arguments to send host tool `name`. A value the model wrote as JSON
/// text where the tool's `inputSchema` names another type is sent as that
/// type, as MCP calls are (`src/core/mcp_host/model.zig`); otherwise the
/// model's own bytes. Allocated in `arena`.
fn hostToolArguments(
    arena: Allocator,
    tools: []const agent_stream_provider.DynamicFunctionTool,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error![]const u8 {
    const tool = for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) break tool;
    } else return arguments_json;
    if (jsonrpc.exceedsValueDepth(tool.input_schema)) return arguments_json;
    const schema_json = try std.json.Stringify.valueAlloc(arena, tool.input_schema, .{});
    const repaired = (try mcp_tools.repairArgumentTypes(arena, schema_json, arguments_json)) orelse return arguments_json;
    for (repaired.fields) |field| {
        debug_trace.logf("acp", "host tool argument sent as its schema's type tool={s} field={s} type={t}", .{ name, field.name, field.json_type });
    }
    return repaired.arguments_json;
}

/// Fails every frame, as a closed client pipe does.
fn failEveryFrame(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.BrokenPipe;
}

/// Fails only the permission request, so the other frames are written.
fn failPermissionRequestFrame(_: ?*anyopaque, bytes: []const u8) anyerror!void {
    if (std.mem.find(u8, bytes, "session/request_permission") == null) return;
    return error.BrokenPipe;
}

test "a host tool request whose write fails leaves nothing in the outbound registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, failEveryFrame);

    const result = try callHostTool(@ptrCast(server.firstSession(&state).?), alloc, "todo", "call_1", "{}", 1024, null);
    // A broken pipe says the client is gone (`host_tool_gone_text`).
    try std.testing.expectEqualStrings(host_tool_gone_text, result.failure);
    try std.testing.expectEqual(@as(usize, 0), server.firstSession(&state).?.turn.outbound.pending.count());
}

/// Stands in for a client that answers a host tool request and sends
/// `session/cancel` before the prompt thread wakes, in the order it names.
const AnswerAndCancel = struct {
    session: *server.ActiveSessionState,
    /// The main client's connection, whose request ids the frames carry.
    connection: server.ConnectionId,
    /// Owns the answer, as the reader thread's copy is the connection's.
    alloc: Allocator,
    answers_first: bool,

    fn onFrame(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        if (std.mem.find(u8, bytes, sh_fx.method.tools_call) == null) return;
        const self: *AnswerAndCancel = @ptrCast(@alignCast(raw.?));
        var msg = try jsonrpc.parseMessage(self.alloc, bytes);
        defer jsonrpc.freeMessage(self.alloc, &msg);
        const id = msg.id orelse return error.MissingRequestId;
        const request: server.OutboundRequest = .{ .connection = self.connection, .id = @intCast(id.integer) };
        if (self.answers_first) {
            self.answer(request);
            self.cancel(request);
        } else {
            self.cancel(request);
            self.answer(request);
        }
    }

    /// The reader thread stores the answer only for a request nobody answered or cancelled.
    fn answer(self: *AnswerAndCancel, request: server.OutboundRequest) void {
        const outbound = &self.session.turn.outbound;
        outbound.mutex.lockUncancelable(io_mod.getIo());
        defer outbound.mutex.unlock(io_mod.getIo());
        const pending = outbound.pending.getPtr(request) orelse return;
        if (pending.response != null) return;
        pending.response = .{ .result_json = self.alloc.dupe(u8, "{\"content\":\"host ok\"}") catch return };
        outbound.cond.broadcast(io_mod.getIo());
    }

    /// What `handleCancel` does: it sets the flags and marks each request nobody answered. The test marks the
    /// request here, without the `$/cancel_request` frame, because this runs inside the writer.
    fn cancel(self: *AnswerAndCancel, request: server.OutboundRequest) void {
        const session = self.session;
        session.turn.turn_cancel.store(true, .seq_cst);
        session.turn.cancel_flag.store(true, .seq_cst);
        const outbound = &session.turn.outbound;
        outbound.mutex.lockUncancelable(io_mod.getIo());
        defer outbound.mutex.unlock(io_mod.getIo());
        const pending = outbound.pending.getPtr(request) orelse return;
        if (pending.response != null) return;
        pending.response = .{ .cancelled = true };
        outbound.cond.broadcast(io_mod.getIo());
    }
};

test "a host tool answer that came before the cancel is kept, and one that came after is dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    const flag = &session.turn.cancel_flag;
    const connection = connection: {
        const main_record = server.holdMain(session);
        defer main_record.drop();
        break :connection main_record.connection_id;
    };

    var answered_first = AnswerAndCancel{ .session = session, .connection = connection, .alloc = alloc, .answers_first = true };
    state.writer = frame_writer.Writer.initCallback(&answered_first, AnswerAndCancel.onFrame);
    const kept = try callHostTool(@ptrCast(server.firstSession(&state).?), alloc, "lookup", "call_1", "{}", 1024, flag);
    try std.testing.expectEqualStrings("host ok", kept.success);

    flag.store(false, .seq_cst);
    var cancelled_first = AnswerAndCancel{ .session = session, .connection = connection, .alloc = alloc, .answers_first = false };
    state.writer = frame_writer.Writer.initCallback(&cancelled_first, AnswerAndCancel.onFrame);
    try std.testing.expectError(error.Cancelled, callHostTool(@ptrCast(server.firstSession(&state).?), alloc, "lookup", "call_2", "{}", 1024, flag));
    try std.testing.expectEqual(@as(usize, 0), server.firstSession(&state).?.turn.outbound.pending.count());
}

test "a permission request whose write fails leaves nothing in the outbound registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, failPermissionRequestFrame);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const call: ToolCall = .{ .id = "call_1", .name = "shell", .arguments_json = "{}" };
    // The client whose write failed leaves, and its leave denies the question it was asked.
    var response = try requestAcpPermission(&ctx, alloc, .{ .label = "run a command" }, call, null, null);
    defer response.deinit();
    try std.testing.expect(response.decision == .deny);
    try std.testing.expectEqual(@as(usize, 0), session.turn.outbound.pending.count());
}

test "a journal flush whose write fails leaves nothing in the outbound registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, failEveryFrame);

    try std.testing.expectError(error.JournalFlushFailed, flushJournal(server.firstSession(&state).?, alloc));
    try std.testing.expectEqual(@as(usize, 0), server.firstSession(&state).?.turn.outbound.pending.count());
}

test "host tool arguments are sent unchanged when the tool's schema nests 257 levels deep" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const text = try arena.allocator().alloc(u8, 2 * 257);
    @memset(text[0..257], '[');
    @memset(text[257..], ']');
    const schema = try std.json.parseFromSlice(std.json.Value, arena.allocator(), text, .{});
    const tools = [_]agent_stream_provider.DynamicFunctionTool{.{ .name = "count", .description = "", .input_schema = schema.value }};
    const arguments = "{\"limit\":\"40\"}";
    try std.testing.expectEqual(arguments.ptr, (try hostToolArguments(arena.allocator(), &tools, "count", arguments)).ptr);
}

test "host tool arguments are sent as the types the tool's schema names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\"},\"exact\":{\"type\":\"boolean\"},\"tags\":{\"type\":\"array\"},\"label\":{\"type\":\"string\"},\"any\":{}}}",
        .{},
    );
    const tools = [_]agent_stream_provider.DynamicFunctionTool{.{ .name = "count", .description = "", .input_schema = schema }};

    try std.testing.expectEqualStrings(
        "{\"limit\":40,\"exact\":true,\"tags\":[\"a\"],\"label\":\"40\"}",
        try hostToolArguments(arena, &tools, "count", "{\"limit\":\"40\",\"exact\":\"true\",\"tags\":\"[\\\"a\\\"]\",\"label\":\"40\"}"),
    );
    // Text that is not exactly a value of the field's type, a field with no
    // single type, a tool with no registered schema, and arguments that are
    // not an object are sent as the model wrote them.
    for ([_]struct { tool: []const u8, arguments: []const u8 }{
        .{ .tool = "count", .arguments = "{\"limit\":\"forty\"}" },
        .{ .tool = "count", .arguments = "{\"any\":\"40\",\"label\":\"x\"}" },
        .{ .tool = "missing", .arguments = "{\"limit\":\"40\"}" },
        .{ .tool = "count", .arguments = "[\"40\"]" },
    }) |case| {
        try std.testing.expectEqual(case.arguments.ptr, (try hostToolArguments(arena, &tools, case.tool, case.arguments)).ptr);
    }
}

/// What a host tool call returns when the client that provides the tool can't
/// answer, because its input or output has closed.
const host_tool_gone_text = "The client that provides this tool has disconnected, so the tool can't run.";

/// Asks the client to run one of the tools it listed in `sh.fx/hostTools`,
/// as a `_sh.fx/tools/call` request, and waits for its result.
fn callHostTool(
    raw_session: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const session: *server.ActiveSessionState = @ptrCast(@alignCast(raw_session));
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const state = main_record;
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(session, .host_tool) catch
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") }) orelse {
        if (!server.noClientCanAnswer(session)) return .{ .failure = try alloc.dupe(u8, "Host tool request limit reached") };
        debug_trace.logf("acp", "event=host_tool_unavailable reason=client_input_ended tool={s}", .{name});
        return .{ .failure = try alloc.dupe(u8, host_tool_gone_text) };
    };
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(session, outbound_id);
        if (server.awaitOutboundResponse(session, outbound_id, .host_tool)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
    };

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    params.writer.writeAll("{\"sessionId\":") catch return error.OutOfMemory;
    jsonrpc.writeJsonStr(session.session_id, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"name\":") catch return error.OutOfMemory;
    jsonrpc.writeJsonStr(name, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"toolCallId\":") catch return error.OutOfMemory;
    jsonrpc.writeJsonStr(call_id, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"input\":") catch return error.OutOfMemory;
    params.writer.writeAll(arguments_json) catch return error.OutOfMemory;
    params.writer.writeByte('}') catch return error.OutOfMemory;
    session.client_writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id.id) },
        sh_fx.method.tools_call,
        params.written(),
    ) catch |err| {
        // Returning a value skips the errdefer above, so the pending request is
        // ended here on every failed write.
        server.cancelOutboundRequest(session, outbound_id);
        if (server.awaitOutboundResponse(session, outbound_id, .host_tool)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
        if (err != error.BrokenPipe) return .{ .failure = try alloc.dupe(u8, "Host tool request failed") };
        debug_trace.logf("acp", "event=host_tool_unavailable reason=client_output_closed tool={s}", .{name});
        return .{ .failure = try alloc.dupe(u8, host_tool_gone_text) };
    };

    var response = server.awaitOutboundResponse(session, outbound_id, .host_tool) orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") };
    awaiting = false;
    defer response.deinit(state.alloc);
    // A cancel marks only the requests nobody answered, so an answer that
    // came first is kept even when the flag is already set.
    if (response.no_client) {
        debug_trace.logf("acp", "event=host_tool_unavailable reason=client_input_ended tool={s}", .{name});
        return .{ .failure = try alloc.dupe(u8, host_tool_gone_text) };
    }
    if (response.cancelled) {
        session.turn.turn_cancel.store(true, .seq_cst);
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (response.error_json != null) {
        return .{ .failure = try alloc.dupe(u8, "Host tool failed") };
    }
    const raw = response.result_json orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool returned no result") };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    }
    const content = parsed.value.object.get("content") orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    if (content == .string) {
        if (parsed.value.object.get("contentType")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "rich")) {
                const failed = if (parsed.value.object.get("isError")) |value| value == .bool and value.bool else false;
                return @import("../libfx/tools/tools.zig").tool_content.parseRichResult(alloc, content.string, @min(session.max_tool_result_bytes, max_result_bytes), failed);
            }
        }
    }
    if (content != .string or content.string.len > @min(session.max_tool_result_bytes, max_result_bytes)) {
        return .{ .failure = try alloc.dupe(u8, "Host tool result exceeded the configured limit") };
    }
    const owned = try alloc.dupe(u8, content.string);
    const is_error = if (parsed.value.object.get("isError")) |value|
        value == .bool and value.bool
    else
        false;
    return if (is_error) .{ .failure = owned } else .{ .success = owned };
}

const AcpElicitationResponderContext = struct {
    const AcceptedLegacyUrl = struct {
        acp_id: []u8,

        fn deinit(self: *AcceptedLegacyUrl, alloc: Allocator) void {
            alloc.free(self.acp_id);
            self.* = undefined;
        }
    };

    acp: *AcpContext,
    tool_call_id: []const u8,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
    accepted_url_ids: std.ArrayList([]u8) = .empty,
    accepted_legacy_urls: std.ArrayList(AcceptedLegacyUrl) = .empty,

    fn deinit(self: *AcpElicitationResponderContext) void {
        for (self.accepted_url_ids.items) |id| self.acp.host.alloc.free(id);
        self.accepted_url_ids.deinit(self.acp.host.alloc);
        for (self.accepted_legacy_urls.items) |*accepted| {
            const main_record = server.holdMain(self.acp.session);
            defer main_record.drop();
            server.removeLegacyUrl(main_record, accepted.acp_id);
            accepted.deinit(self.acp.host.alloc);
        }
        self.accepted_legacy_urls.deinit(self.acp.host.alloc);
        self.* = undefined;
    }

    fn responder(self: *AcpElicitationResponderContext) ?tool_mcp_runtime.InputResponder {
        if (!self.acp.host.cfg.allowsAcpMcp()) return null;
        const second_main_record = server.holdMain(self.acp.session);
        defer second_main_record.drop();
        const capabilities = second_main_record.client_elicitation;
        if (!capabilities.any()) return null;
        return .{
            .context = @ptrCast(self),
            .capabilities = capabilities,
            .callback = respondToAcpMcpInput,
            .continuation_terminal = finishAcpUrlElicitations,
            .declined_notice = tellAcpMcpDeclined,
        };
    }
};

/// The sign-in one turn sends, copied when the turn starts: publishing a
/// refreshed credential frees the session's copy (`server.adoptSessionCredential`),
/// so a turn, report turns included, never borrows it.
const TurnSignIn = struct {
    provider: model_provider.ProviderId,
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,

    /// The caller owns the result and frees it with `deinit`. The three copies
    /// are one step under `subagent_authority_mutex`, which a refresh that
    /// publishes a credential holds while it replaces and frees the key, the
    /// account and the team (`server.publishRefreshedCredential`), so the
    /// result is one whole credential.
    fn capture(alloc: Allocator, host: *server.Host, session: *const server.ActiveSessionState) !TurnSignIn {
        host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer host.subagent_authority_mutex.unlock(io_mod.getIo());
        const api_key = try alloc.dupe(u8, session.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id = if (session.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const gateway_team = if (session.gateway_team) |value| try alloc.dupe(u8, value) else null;
        return .{
            .provider = session.provider,
            .api_key = api_key,
            .credential_source = session.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
        };
    }

    /// The job borrows these copies until `deinit`.
    fn apply(self: TurnSignIn, job: *worker_runtime.QueuedPrompt) void {
        job.api_key = self.api_key;
        job.credential_source = self.credential_source;
        job.account_id = self.account_id;
        job.gateway_team = self.gateway_team;
    }

    fn deinit(self: *TurnSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.api_key);
        if (self.account_id) |value| alloc.free(value);
        if (self.gateway_team) |value| alloc.free(value);
        self.* = undefined;
    }
};

/// Runs a prompt turn under the mode and permission policy captured at
/// dispatch. Mid-turn session/set_mode changes only affect later prompts.
/// `usage_total` gets the usage of every turn the prompt runs, its own and
/// each report turn after it, as each ends: the response reports the whole
/// prompt's usage (`publishPromptOutcome` in `server.zig`). `prompt_sender` is the
/// connection that sent the prompt; the other clients are told of it as the turn
/// starts. Null when the turn's input is shown another way (a steer group).
pub fn handlePrompt(
    host: *server.Host,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    prompt_sender: ?server.ConnectionId,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    usage_total: *types.Usage,
) !TerminalOutcome {
    return handlePromptWithInputId(host, session, alloc, msg, prompt_sender, captured_mode, captured_permission_mode, usage_total, null);
}

fn withdrawUnusedV2Input(session: *server.ActiveSessionState, maybe_id: ?u64) void {
    if (comptime !server.has_v2_session_store) return;
    const id = maybe_id orelse return;
    const v2 = session.v2 orelse return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    v2.recordInputWithdrawn(id) catch |err| {
        debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ id, @errorName(err) });
    };
}

/// `handlePrompt` for a prompt the v2 session log already accepted under
/// `v2_input_id`. The turn takes the id over; a prompt that fails before its
/// turn starts records it withdrawn.
pub fn handlePromptWithInputId(
    host: *server.Host,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    prompt_sender: ?server.ConnectionId,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    usage_total: *types.Usage,
    v2_input_id: ?u64,
) !TerminalOutcome {
    var unused_v2_input_id = v2_input_id;
    errdefer withdrawUnusedV2Input(session, unused_v2_input_id);
    // The credential, the settings, and the turn's copy of them are taken
    // under the settings lock, so a `session/set_config_option` either lands
    // before this turn copies them, or waits until the copy is taken.
    session.settings_mutex.lockUncancelable(io_mod.getIo());
    var settings_locked = true;
    defer if (settings_locked) session.settings_mutex.unlock(io_mod.getIo());
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const selected = server.selectCredentialForSession(main_record, session) catch |err| {
        const message = switch (err) {
            error.GoogleSignInRequired => credentials.google_sign_in_required_message,
            error.GoogleSessionDamaged => credentials.google_session_damaged_message,
            else => return err,
        };
        // The withdrawal takes the session's write lock, so the settings lock goes first.
        session.settings_mutex.unlock(io_mod.getIo());
        settings_locked = false;
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return .{ .rpc_error = .{ .code = ErrorCode.invalid_request, .message = message } };
    };
    if (!selected) {
        session.settings_mutex.unlock(io_mod.getIo());
        settings_locked = false;
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = server.missingCredentialMessage(session.provider),
        } };
    }
    if (!ultrafastPromptAllowed(host, session)) {
        session.settings_mutex.unlock(io_mod.getIo());
        settings_locked = false;
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = "Ultrafast mode requires a verified compatible Gateway model",
        } };
    }
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    // The session's web search runtime points at this turn's copy (`toolContext`), and the
    // session's subagents search after the turn ends, so it points back at the session's own
    // credential and model before the copy is freed.
    defer server.pointWebSearchBackAtSession(session);
    session.settings_mutex.unlock(io_mod.getIo());
    settings_locked = false;

    const params = msg.params_raw orelse {
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Missing params",
            },
        };
    };

    var prior_image_catalog = try session.session_rt.snapshotImageCatalog(alloc, &.{});
    defer types.freeImageAttachmentSlice(alloc, prior_image_catalog);
    // A journaled session's open turn carries the images it was given.
    if (session.journal) |journal| {
        if (journal.pending_resume) |pending| {
            const merged = try session_runtime.merge_image_catalog_history_turn(alloc, prior_image_catalog, pending.interruptedTurn());
            types.freeImageAttachmentSlice(alloc, prior_image_catalog);
            prior_image_catalog = merged;
        }
    }
    const next_image_id = (try image_attachments.calculate_next_image_id(prior_image_catalog)).next_id;
    var prompt_input = parsePromptInputWithFirstImageId(
        alloc,
        params,
        next_image_id,
        host.cfg.host_attachments,
    ) catch |err| {
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return promptInputFailure(err);
    };
    defer prompt_input.deinit(alloc);
    if (prompt_input.pending_images.len > 0) {
        if (session.wasm_state == null and session.v2 == null) {
            // libfx kernel session: images stay in memory and ride the kernel
            // checkpoint, so no filesystem snapshot backend is needed.
            if (!fitsLibfxPrompt(prompt_input.pending_images)) {
                withdrawUnusedV2Input(session, unused_v2_input_id);
                unused_v2_input_id = null;
                return promptInputFailure(error.PromptImagesTooLarge);
            }
            prompt_input.captureImagesInline(alloc) catch |err| {
                withdrawUnusedV2Input(session, unused_v2_input_id);
                unused_v2_input_id = null;
                return promptInputFailure(err);
            };
            if (session.journal) |*journal| try prompt_input.noteStoredImages(host.alloc, journal);
        } else {
            if (comptime host_target.is_wasm) {
                withdrawUnusedV2Input(session, unused_v2_input_id);
                unused_v2_input_id = null;
                return promptInputFailure(error.UnsupportedPromptImage);
            }
            var temporary_snapshot_dir: ?[]u8 = null;
            defer if (temporary_snapshot_dir) |path| alloc.free(path);
            // Captured into a temporary folder; the turn keeps the bytes
            // (D44).
            const snapshot_dir = try session_store.imageSnapshotTempDir(alloc, &temporary_snapshot_dir, image_snapshots.host);
            defer alloc.free(snapshot_dir);
            prompt_input.captureImages(alloc, snapshot_dir) catch |err| {
                withdrawUnusedV2Input(session, unused_v2_input_id);
                unused_v2_input_id = null;
                return promptInputFailure(err);
            };
            image_attachments.inlineCapturedSnapshots(alloc, prompt_input.images) catch |err| {
                withdrawUnusedV2Input(session, unused_v2_input_id);
                unused_v2_input_id = null;
                return promptInputFailure(err);
            };
        }
    }
    const prompt_text = prompt_input.text;

    if (prompt_input.continue_recovery and prompt_text.len != 0) {
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Recovery continuation cannot include a new prompt",
            },
        };
    }
    if (!prompt_input.continue_recovery and prompt_text.len == 0) {
        withdrawUnusedV2Input(session, unused_v2_input_id);
        unused_v2_input_id = null;
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Empty prompt",
            },
        };
    }

    // The prompt's attached files stay out of the instructions: the runtime
    // delivers their folders' rules as a note on the turn's own message.
    try refreshProjectContext(host, session, alloc);

    session.turn.pending_prompt_id = msg.id;
    defer session.turn.pending_prompt_id = null;
    session.turn.turn_summary = null;

    var ctx = AcpContext{
        .alloc = alloc,
        .host = host,
        .session = session,
        .turn = &turn_settings,
        .session_id = session.session_id,
        .user_turn_id = nextPromptTurnId(),
        .captured_mode = captured_mode,
        .captured_permission_mode = captured_permission_mode,
        .current_prompt_input = &prompt_input,
        .updates = turnUpdates(alloc, session, session.session_id),
    };
    defer ctx.deinitPublishedToolCalls();

    var hook_bridge: libfx_hooks.Bridge = undefined;
    // A load of this session can set its hooks while a turn runs.
    const observer_hooks = hooks: {
        server.lockLine(session);
        defer session.turn.waiting_prompts.unlock();
        break :hooks session.observer_hooks;
    };
    if (observer_hooks) |hook_config| {
        const turn_id = prompt_input.turn_id orelse if (session.journal) |*journal| journal.open_turn_id.slice() else null;
        hook_bridge.init(alloc, &session.client_writer, session.session_id, turn_id, hook_config);
        if (hook_bridge.enabled) ctx.observer = &hook_bridge.observer;
    }
    defer if (ctx.observer) |observer| observer.endTurn(if (session.turn.cancel_flag.load(.seq_cst)) .cancelled else .failed, null);

    var recovery_checkpoint: ?session_codec.RecoveryCheckpoint = null;
    defer if (recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    var continued_turn: ?continuation.Stop = null;
    var recovery_resume: ?types.RecoveryResume = null;
    // A native resume takes its turn out of the history until the continued
    // turn reaches it. An error, or a turn whose save fails, puts the turn
    // back and drops the continuation's base, so the next prompt still reads
    // the stopped turn.
    var native_taken: ?session_runtime.SessionRuntime.TakenTurn = null;
    defer if (comptime server.has_v2_session_store) {
        if (native_taken) |taken| {
            session.session_rt.returnNewestTurn(taken);
            session.v2.?.setContinuesYielded(null);
            debug_trace.logf("session", "event=acp_resume_turn_returned reason=continued_turn_not_in_history", .{});
        }
    };
    if (session.journal) |*journal| {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try journal.endUnplaced(alloc, host.alloc, session.session_id);
    }
    if (prompt_input.continue_recovery and session.journal != null) {
        // A journaled libfx session resumes the turn its journal left open.
        const journal = &session.journal.?;
        const pending = journal.pending_resume orelse return noInterruptedTurn();
        // Inputs the crashed turn accepted and never placed go to the model
        // with the resume, and its first progress places them.
        const inputs = journal.takePendingInputs();
        defer journal_events.freePendingInputs(host.alloc, inputs);
        recovery_checkpoint = try libfx_journal.resumeCheckpoint(alloc, pending, inputs, journal.pending_resume_yielded);
        const answered_step = journal.pending_resume_answered;
        {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            const ids = try alloc.alloc([]const u8, inputs.len);
            defer alloc.free(ids);
            for (inputs, ids) |input, *id| id.* = input.id;
            try journal.notePlaced(host.alloc, ids);
        }
        journal.dropPendingResume(host.alloc);
        // Calls the crash left running that the host asked to run again do
        // so before the turn continues, and their results replace the answer
        // that they may have partly run.
        if (answered_step) |step| if (prompt_input.rerun_call_ids.len > 0) {
            if (ctx.observer) |observer| observer.beginTurn(recovery_checkpoint.?.user.text, true);
            _ = try libfx_journal.rerunCalls(alloc, &recovery_checkpoint.?, step, ResumeRerun{
                .ctx = &ctx,
                .cancel_flag = &session.turn.cancel_flag,
                .max_result_bytes = session.max_tool_result_bytes,
                .call_ids = prompt_input.rerun_call_ids,
            }, ctx.observer);
        };
    } else if (server.has_v2_session_store and prompt_input.continue_recovery and session.v2 != null) {
        // A native session continues the turn its log left open, as the same turn.
        const v2 = session.v2.?;
        const found = (try v2.interruptedRequest()) orelse return noInterruptedTurn();
        // A resume that asks first needs a client that can answer; without one,
        // nothing changes (`answerResumeQuestion` in the agent loop).
        if (request_recovery_rules.resumeQuestion(.{ .resume_from = found.record })) |need| {
            if (request_recovery_rules.resumeQuestionText(need) != null and !clientTakesQuestions(host, session)) return resumeQuestionUnanswered(need);
        }
        if (prompt_input.rerun_call_ids.len > 0) {
            // A native log has no journal to answer a rerun from, so the ids are dropped.
            debug_trace.logf("session", "event=acp_resume_rerun_ignored count={d} reason=native_log_has_no_journal", .{prompt_input.rerun_call_ids.len});
        }
        native_taken = session.session_rt.takeNewestTurn() orelse return noInterruptedTurn();
        const entry = switch (native_taken.?.turn) {
            .interrupted => |value| value,
            else => return noInterruptedTurn(),
        };
        recovery_checkpoint = try session_codec.stoppedTurnCheckpoint(
            alloc,
            entry,
            session.provider,
            session.model,
            if (found.yielded) .yielded else .interrupted,
        );
        // The log holds the turn's own pieces; the continuation writes only the notice.
        v2.setContinuesYielded(&entry.execution);
        continued_turn = if (found.yielded) .yielded else .interrupted;
        // No age is passed, so a turn of any age continues at once.
        recovery_resume = .{ .record = found.record, .stale = false };
    } else if (prompt_input.continue_recovery) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "This session does not support durable recovery",
            },
        };
    } else if (session.journal) |*journal| {
        // A new prompt instead of a resume ends the open turn as interrupted.
        if (journal.pending_resume) |pending| {
            // An earlier turn that a new prompt ends: the copy holds this turn's updates, not its, so it stays.
            try persistAcpHistoryTurn(alloc, session, pending.interruptedTurn(), null, null, false);
            journal.dropPendingResume(host.alloc);
        }
    }

    if (session.journal) |*journal| {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        // A host that stores inputs first already holds the prompt.
        journal.barrier_next_progress = !journal.inputs_durable;
        journal.startYieldClock(prompt_input.yield_at_ms);
        // A new turn's first progress records the host's id for it; a
        // resumed turn keeps the id it started with.
        journal.nameNextTurn(prompt_input.turn_id);
        // A follow-up's turn places it in its first progress, a barrier. The
        // web core records its acceptance only now.
        if (prompt_input.input_id) |input_id| {
            if (!prompt_input.input_accepted) try journal.append(alloc, session.session_id, .{ .input_accepted = .{
                .id = input_id,
                .text = prompt_input.text,
                .kind = .follow_up,
            } });
            try journal.placeFollowUp(host.alloc, input_id);
        }
    }

    // A v2 prompt opens its turn on disk before the model is asked, so a full
    // or read-only disk fails the prompt without a model call.
    var first_save = false;
    if (session.v2) |v2| {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        first_save = !v2.saved();
        try v2.beginTurn();
    }
    // The turn has started: its state comes before its first update, the prompt the other clients get.
    server.reportState(session, .running);
    // A session's first prompt saves it, which adds it to its folder's list.
    if (first_save) server.hintListChanged(session);
    // The other clients learn of the prompt as the turn starts. A steer group passes
    // no sender: its steers are shown as they join the turn.
    if (comptime server.follow_supported) {
        if (prompt_sender) |sender| {
            var message_id_storage: acp_types.MessageIdBuffer = undefined;
            const message_id = fx_messages.generateMessageId(&message_id_storage);
            server.announcePromptTurn(session, sender, alloc, message_id, prompt_text, prompt_input.images) catch |err| {
                debug_trace.logf("acp", "dropped the prompt for the other clients err={s}", .{@errorName(err)});
            };
        }
    }

    var tool_projection = try shell_projection.buildModelToolProjection(alloc, host.cfg.mode_registry, activeToolSet(session), captured_mode, .{
        .permission_mode = captured_permission_mode,
        .permission_rules = session.permission_rules,
        .subagent_available = session.subagent_host != null,
        .behind_toolbox = session.toolbox_behind.slice(),
    }, .{ .runner = if (comptime host_target.is_wasm) false else host.sandbox_policy != null });
    defer tool_projection.deinit(alloc);

    const owned_prompt = try alloc.dupe(
        u8,
        if (recovery_checkpoint) |checkpoint| checkpoint.user.text else prompt_text,
    );
    defer alloc.free(owned_prompt);

    var skill_catalog: skill_runtime.CatalogLease = if (!host.cfg.minimalKernel()) session.workspace.skills.acquireCatalog() else .{};
    defer if (!host.cfg.minimalKernel()) skill_catalog.deinit();
    const host_instructions = try client_instructions.compose(alloc, turn_settings.client_system_prompt);
    defer alloc.free(host_instructions);
    for (session.workspace.context_snapshot.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);

    session.session_rt.setConversationLanguageFromUserMessage(owned_prompt);
    const context_history = try session.session_rt.snapshotHistory(alloc);
    defer types.freeHistoryTurnSlice(alloc, context_history);
    var context_snapshot = try session.workspace.context_snapshot.dupe(alloc);
    defer context_snapshot.deinit(alloc);
    const root_user_intent_context = try auto_classifier_context.buildCanonicalRootUserContext(
        alloc,
        owned_prompt,
        session.session_rt.agent.history.items,
    );
    defer alloc.free(root_user_intent_context);

    const current_images = if (recovery_checkpoint) |checkpoint| checkpoint.user.images else prompt_input.images;
    const authorized_image_catalog = if (recovery_checkpoint != null)
        prior_image_catalog
    else
        try session.session_rt.snapshotImageCatalog(alloc, current_images);
    defer if (recovery_checkpoint == null) types.freeImageAttachmentSlice(alloc, authorized_image_catalog);

    const first_grants = try copySessionGrants(alloc, host, session);
    defer types.freePermissionGrantSlice(alloc, first_grants);
    const job: worker_runtime.QueuedPrompt = .{
        .turn_id = if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else 0,
        .input_id = unused_v2_input_id,
        .prompt = @constCast(owned_prompt),
        .images = @constCast(current_images),
        .authorized_image_catalog = authorized_image_catalog,
        .model = turn_settings.model,
        .api_key = turn_settings.api_key,
        .credential_source = turn_settings.credential_source,
        .account_id = turn_settings.account_id,
        .provider = turn_settings.provider,
        .gateway_team = turn_settings.gateway_team,
        .permission_mode = captured_permission_mode,
        .history = context_history,
        .unversioned_history_count = session.session_rt.unversionedHistoryEnd(),
        .root_user_intent_context = root_user_intent_context,
        .grants = first_grants,
        .context_snapshot = context_snapshot,
        .attached_files = .{
            .targets = prompt_input.targets,
            .omissions = prompt_input.omissions,
            .omission_summary = prompt_input.omission_summary,
        },
        .recovery_checkpoint = recovery_checkpoint,
        .continuation = continued_turn,
        .recovery_resume = recovery_resume,
        // An ACP client keeps what the turn sent before it stopped; an engine
        // in a new process says it holds none of it.
        .recovery_source_already_presented = recovery_checkpoint != null and !prompt_input.fresh_output,
    };

    // A turn whose completions report no tokens sends no `usage_update`.
    session.context_used.store(0, .release);
    const deps = agentRuntimeDeps(&ctx);
    var dynamic_tool_arena = std.heap.ArenaAllocator.init(alloc);
    defer dynamic_tool_arena.deinit();
    const initial_dynamic_tools = try initialDynamicTools(&ctx, dynamic_tool_arena.allocator());
    var agent_config = buildAgentConfig(host, session, &turn_settings, .{
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .host_instructions = host_instructions,
        .initial_dynamic_tools = initial_dynamic_tools,
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .custom_tool_guidance = tool_projection.custom_guidance,
    });
    agent_config.session_child_capability = sessionChildCapability(session);
    agent_config.toolbox_behind = tool_projection.toolbox_builtins;
    // The toolbox menu lists the configured MCP servers, by name. The host's
    // own tools stay in the tools fx sends: a durable session reruns them by
    // their name after a crash, which a call through toolbox wouldn't carry.
    if (comptime !host_target.is_wasm) if (host.cfg.allowsAcpMcp()) if (session.mcp_host) |h| {
        const toolbox_arena = dynamic_tool_arena.allocator();
        agent_config.toolbox_mcp_servers = try h.catalog.serverNames(toolbox_arena);
    };
    maybeStartAcpTitleTask(host, session, &turn_settings, owned_prompt, recovery_checkpoint != null, ctx.observer);
    defer if (session.title_task != null) completeAcpTitleTask(session);
    unused_v2_input_id = null;
    const first_turn = agent_runtime.processAgentPrompt(&session.session_rt.agent, &deps, null, .{
        .view = host.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = session.hooksRuntime(),
        .trust_required = true,
        .libfx = host.cfg.minimalKernel(),
    }, agent_config, job);
    // The next turn starts the agent's usage over, so this turn's is added to
    // the prompt's now, however it ended. The agent's own count stays as it
    // is: a checkpoint saves it.
    usage_total.add(session.session_rt.agent.turn_usage);
    // The continued turn now holds the stopped turn's work in the history. A
    // yielded turn stays open in the log, where its resume reads it. Any other
    // end leaves the taken copy for the deferred return to put back.
    if (comptime server.has_v2_session_store) {
        if (native_taken) |taken| {
            const yielded = if (first_turn) |_| false else |err| err == error.TurnYielded;
            if (ctx.history_committed or yielded) {
                types.freeHistoryTurn(host.alloc, taken.turn);
                native_taken = null;
            }
        }
    }
    first_turn catch |err| {
        if (yieldedTurnStop(err)) |stop| {
            prompt_input.retainImageSnapshots();
            return stop;
        }
        if (err == error.NonInteractivePermissionRequired) {
            ctx.applyRefusalStopReason();
        } else if (err == error.ResumeQuestionUnanswered) {
            // fx closed the request with its question, and the turn that holds
            // them ends as closed, so a later continueRecovery in this process
            // asks again, as one in a new process does.
            endUnansweredResumeTurn(session);
            return if (ctx.resume_question_failed) resumeQuestionFailed(.crash_loop) else resumeQuestionUnanswered(.crash_loop);
        } else if (err == error.Cancelled and session.turn.cancel_flag.load(.seq_cst)) {
            // A cancel that arrived while a journal barrier was pending ends
            // the turn as interrupted, as a cancel anywhere else does.
            ctx.stop_reason = .cancelled;
            // If the commit fails, the turn still ends below.
            commitCancelledJournalTurn(alloc, host.alloc, session, &prompt_input) catch |commit_err| {
                debug_trace.logf("session", "event=libfx_journal_interrupted_commit_failed err={s}", .{@errorName(commit_err)});
            };
        } else if (refusesAfterContentFilter(err, ctx.content_filter_blocked, host.cfg.minimalKernel())) {
            // The turn ends as a failed one does, but the client gets a
            // refusal it can show instead of an error. A turn fx kept ends
            // with end_turn, so ACP keeps it in the next prompt.
            ctx.refuseAfterContentFilter();
            dropRefusedV2Turn(host, session, ctx.stop_reason);
            endJournalTurn(alloc, host.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={s} turn_err={s}", .{ @errorName(end_err), @errorName(err) });
            };
            return .{ .stop_reason = ctx.stop_reason };
        } else {
            // The turn's own failure is the one to report.
            endJournalTurn(alloc, host.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={s} turn_err={s}", .{ @errorName(end_err), @errorName(err) });
            };
            dropFailedV2Turn(host, session, err);
            return promptExecutionFailure(err);
        }
    };
    dropRefusedV2Turn(host, session, ctx.stop_reason);
    try endJournalTurn(alloc, host.alloc, session);
    var report_base = job;
    report_base.grants = &.{};
    if (try runReportTurns(host, session, alloc, &ctx, &deps, agent_config, report_base, usage_total)) |outcome| {
        prompt_input.retainImageSnapshots();
        return outcome;
    }
    prompt_input.retainImageSnapshots();
    completeAcpTitleTask(session);
    try sessions.sendTurnSessionInfoUpdate(session, alloc, true);
    try sessions.sendTurnSessionUsageUpdate(session, turn_settings.model, turn_settings.provider, turn_settings.providerSet(host), alloc);

    // A steer's interrupt the turn finished before reaching is not a cancel.
    server.releaseSteeringInterrupt(session);
    if (session.turn.cancel_flag.load(.seq_cst)) {
        ctx.stop_reason = .cancelled;
    }

    return .{ .stop_reason = ctx.stop_reason };
}

/// Starts background title generation for a fresh persisted ACP session. The
/// task runs concurrently with the first prompt turn and is applied by
/// `completeAcpTitleTask` before the session info update goes out. The locally
/// derived title remains when generation is skipped or unavailable.
fn maybeStartAcpTitleTask(
    host: *server.Host,
    session: *server.ActiveSessionState,
    turn: *const TurnSettings,
    prompt_text: []const u8,
    recovery: bool,
    observer: ?*observation.Observer,
) void {
    // Unit tests share the real provider bundles; never spawn network side
    // calls from a test process. Wiring is covered by e2e mock servers.
    if (comptime @import("builtin").is_test) return;
    if (comptime host_target.is_wasm) return;
    if (!session.session_titles or recovery) return;
    if (session.title_task != null) return;
    if (session.session_rt.agent.history.items.len != 0) return;
    const session_id = if (session.v2) |v2| v2.id() else return;
    const bundle = turn.providerSet(host).select(turn.provider);
    const provider_title_model = bundle.title_model orelse return;
    // A Token Pass session of a team with Token Pass titles itself with a
    // Token Pass model.
    const title_model = if (turn.provider == .gateway)
        token_pass_team.modelForSideCall(.title, turn.model, provider_title_model)
    else
        provider_title_model;
    const agent_stream = bundle.agent_stream orelse return;
    const excerpt = session_title_generation.promptExcerpt(prompt_text) orelse return;
    // A custom connection may need no key; its adapter checks the one it gets.
    if (turn.credential_source != .host_managed and turn.credential_source != .configured and turn.api_key.len == 0) return;
    const task = session_title_generation.Task.create(.{
        .observer = observer,
        .session_id = session_id,
        .model = title_model,
        .prompt_excerpt = excerpt,
        .api_key = if (turn.api_key.len > 0) turn.api_key else null,
        .gateway_team = turn.gateway_team,
        .account_id = turn.account_id,
        .credential_source = turn.credential_source,
        .reads_shared_sign_in = true,
        .stream_provider = agent_stream,
    }) catch return;
    task.spawn() catch |err| {
        debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={s}", .{@errorName(err)});
        task.destroy();
        return;
    };
    session.title_task = task;
}

/// Gives the title task a short grace after the turn, then installs the
/// generated title unless the session already carries a user-set title. A
/// title still pending after the grace is dropped, and the session keeps the
/// title derived from its first prompt. No-op without a pending task.
fn completeAcpTitleTask(session: *server.ActiveSessionState) void {
    const task = session.title_task orelse return;
    session.title_task = null;
    defer task.destroy();
    task.joinOrCancel(&session.turn.cancel_flag, session_title_generation.after_turn_grace_ms);
    const title = task.takeTitle() orelse return;
    defer std.heap.c_allocator.free(title);
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (session.v2) |v2| {
        if (!std.mem.eql(u8, v2.id(), task.session_id)) {
            debug_trace.logf("session", "event=title_generation_apply result=dropped reason=session_changed session={s}", .{task.session_id});
            return;
        }
        const installed = v2.installGeneratedTitle(session.session_rt.agent.history.items, title) catch |err| {
            debug_trace.logf("session", "event=title_generation_apply result=failed session={s} err={s}", .{ task.session_id, @errorName(err) });
            return;
        };
        if (installed) debug_trace.logf("session", "event=title_generation_apply result=installed session={s}", .{task.session_id});
    }
}

pub fn runSubagentChild(
    raw: ?*anyopaque,
    turn: *subagent_execution.TurnContext,
    message: subagent_domain.QueuedMessage,
    admission: subagent_domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) subagent_execution.ServiceError!subagent_execution.RunOutcome {
    const active: *server.ActiveSessionState = @ptrCast(@alignCast(raw.?));
    const main_record = server.holdMain(active);
    defer main_record.drop();
    const state = main_record;
    const subagent_host = active.subagent_host orelse return error.ProviderFailed;
    const alloc = state.alloc;
    state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const session_id = active.session_id;
    const captured_mode = active.mode;
    // A reload that keeps this child running sets both under this lock, so
    // the turn reads each here once.
    const captured_hooks = active.observer_hooks;
    const captured_host = active.mcp_host;
    // The next prompt gathers the project context again and frees the snapshot this turn would
    // otherwise borrow its bytes from, so the turn holds a copy of its own.
    var project_context = active.workspace.context_snapshot.dupe(alloc) catch |err| {
        state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        return err;
    };
    state.host.subagent_authority_mutex.unlock(io_mod.getIo());
    defer project_context.deinit(alloc);
    // The child's turn copies its session's settings under their lock, so a switch of the
    // provider or the model, which a client may send while it works, changes only later turns.
    var turn_settings = blk: {
        active.settings_mutex.lockUncancelable(io_mod.getIo());
        defer active.settings_mutex.unlock(io_mod.getIo());
        break :blk try TurnSettings.capture(alloc, active);
    };
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = active,
        .turn = &turn_settings,
        .session_id = session_id,
        .captured_mode = captured_mode,
        .captured_permission_mode = admission.permission_mode,
        .captured_mcp_host = .{ .host = captured_host },
        .updates = turnUpdates(alloc, active, session_id),
    };
    defer ctx.deinitPublishedToolCalls();
    var child_bridge: libfx_hooks.Bridge = undefined;
    if (captured_hooks) |hook_config| {
        child_bridge.init(alloc, &active.client_writer, turn.child_id orelse session_id, message.id, hook_config);
        child_bridge.root_session_id = session_id;
        child_bridge.parent_session_id = admission.parent_id;
        child_bridge.source_session_id = message.source_id;
        child_bridge.work_id = child_bridge.turn_id;
        if (child_bridge.enabled) ctx.observer = &child_bridge.observer;
    }
    var child_projection = shell_projection.buildModelToolProjection(
        alloc,
        state.host.cfg.mode_registry,
        builtin_tools.advertisement_set,
        captured_mode,
        .{
            .permission_mode = admission.permission_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            .behind_toolbox = active.toolbox_behind.slice(),
        },
        .{ .runner = if (comptime host_target.is_wasm) false else state.host.sandbox_policy != null },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(alloc);
    var skill_catalog: skill_runtime.CatalogLease = if (!state.host.cfg.minimalKernel()) active.workspace.skills.acquireCatalog() else .{};
    defer if (!state.host.cfg.minimalKernel()) skill_catalog.deinit();
    return subagent_agent_adapter.run(.{
        .toolbox_behind = child_projection.toolbox_builtins,
        .host = subagent_host,
        .tool_context = ctx.toolContextWithGrants(&.{}, ctx.permissionMode()),
        .provider_set = turn_settings.providerSet(state.host),
        .system_prompt = state.host.cfg.prompt_policy.systemPromptFor(state.terminal_ui),
        .model_prompt_overlay = state.host.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = state.host.cfg.context_registry,
        .context_enabled = active.context_enabled,
        .project_context = project_context.modelVisibleBytes(),
        .lifecycle_view = state.host.lifecycle_view,
        .workspace_capture = childCaptureTarget(active),
        .user_hooks = active.hooksRuntime(),
        .hooks_trust_required = true,
        .root_permission_mode = .{ .context = &ctx, .snapshot = acpSnapshotRootPermissionMode },
    }, turn, message, admission, cancel);
}

/// `subagent_tool_host.DetachedCommandStop.stop_fn`: stops what a closed
/// child's ended turn `turn_id` left in the background, as a parent's stop
/// of a running turn does (`tool_runtime.stop_steering_detached_commands`).
/// A child's turn ran with its session's tool context (`runSubagentChild`),
/// so the stop builds the same one.
pub fn stopClosedChildCommands(raw: ?*anyopaque, turn_id: u64) void {
    const active: *server.ActiveSessionState = @ptrCast(@alignCast(raw.?));
    const main_record = server.holdMain(active);
    defer main_record.drop();
    const alloc = main_record.alloc;
    var turn_settings = blk: {
        active.settings_mutex.lockUncancelable(io_mod.getIo());
        defer active.settings_mutex.unlock(io_mod.getIo());
        break :blk TurnSettings.capture(alloc, active) catch |err| {
            debug_trace.logf("shell", "steering-detached command stops not started turn_id={d} err={s} dropped=background_command_stop", .{ turn_id, @errorName(err) });
            return;
        };
    };
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = main_record.host,
        .session = active,
        .turn = &turn_settings,
        .session_id = active.session_id,
        .updates = turnUpdates(alloc, active, active.session_id),
    };
    defer ctx.deinitPublishedToolCalls();
    const tool_context = ctx.toolContextWithGrants(&.{}, active.permission_mode);
    tool_runtime.stop_steering_detached_commands(tool_context, turn_id) catch |err| {
        debug_trace.logf("shell", "steering-detached command stops not started turn_id={d} err={s} dropped=background_command_stop", .{ turn_id, @errorName(err) });
    };
}

/// Gathers `session`'s project context again from its own workspace.
fn refreshProjectContext(
    host: *server.Host,
    session: *server.ActiveSessionState,
    alloc: Allocator,
) context_contract.ProviderError!void {
    const workspace = session.workspace;
    {
        // A subagent's turn copies the snapshot under this lock when it starts, so what this frees
        // is nobody's but the workspace's.
        host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer host.subagent_authority_mutex.unlock(io_mod.getIo());
        workspace.context_snapshot.deinit(alloc);
    }
    if (!session.context_enabled) return;

    // The session's InstructionsLoaded hooks decide each instruction file, once per session and stamp.
    var instructions: runtime_user_hooks.InstructionFilterState = .{
        .lifecycle = server.connectionLifecycle(host, session, alloc),
    };
    const gathered = host.cfg.context_registry.gatherDefaultSnapshot(alloc, .{
        .workspace_root = workspace.root,
        .access_scope = workspace.access.scope(workspace.root),
        .context_limits = session.context_limits,
        .instruction_filter = instructions.filter(),
    }) catch |err| {
        debug_trace.logf("context", "acp gather failed err={s}", .{@errorName(err)});
        return err;
    };
    host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.subagent_authority_mutex.unlock(io_mod.getIo());
    workspace.context_snapshot = gathered;
}

/// Host tools plus every tool of the session's always-loaded MCP servers, so
/// client-provided tools stay callable on each turn without a search. The
/// result is allocated in `arena`, which must outlive the turn.
fn initialDynamicTools(
    ctx: *AcpContext,
    arena: Allocator,
) ![]const agent_stream_provider.DynamicFunctionTool {
    const main_record = server.holdMain(ctx.session);
    defer main_record.drop();
    const host_tools = main_record.host_tools.dynamic_tools;
    if (comptime host_target.is_wasm) return host_tools;
    const session = ctx.session;
    const session_mcp_host = if (ctx.host.cfg.allowsAcpMcp()) session.mcp_host else null;
    const loaded = if (session_mcp_host) |h| try h.catalog.snapshotAlwaysLoadedTools(
        arena,
        permissions.mcpRules(ctx.permissionMode(), session.permission_rules),
        ctx.session.context_limits,
        .unrestricted,
        &session.turn.cancel_flag,
    ) else return host_tools;
    if (loaded.notice) |notice| try pushContextNotice(@ptrCast(ctx), notice);
    if (loaded.tools.len == 0) return host_tools;
    var tools: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try tools.ensureTotalCapacity(arena, host_tools.len + loaded.tools.len);
    tools.appendSliceAssumeCapacity(host_tools);
    for (loaded.tools) |selected| {
        try runtime_gateway_step.recordSelectedDynamicTool(arena, &tools, selected);
    }
    debug_trace.logf("mcp", "advertised always-loaded MCP tools count={d}", .{loaded.tools.len});
    return tools.items;
}

const AgentConfigSections = struct {
    host_instructions: []const u8 = "",
    initial_dynamic_tools: ?[]const agent_stream_provider.DynamicFunctionTool = null,
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    custom_tool_guidance: []const u8,
};

fn buildAgentConfig(
    host: *server.Host,
    session: *server.ActiveSessionState,
    turn: *const TurnSettings,
    sections: AgentConfigSections,
) agent_runtime.Config {
    const main_record = server.holdMain(session);
    defer main_record.drop();
    return .{
        .system_prompt = host.cfg.prompt_policy.systemPromptFor(main_record.terminal_ui),
        .host_instructions = sections.host_instructions,
        .model_prompt_overlay = host.cfg.prompt_policy.modelPromptOverlay(turn.model),
        .skill_catalog = sections.skill_catalog,
        .gateway_retry_count = host.cfg.gateway_retry_count,
        .gateway_chat_url = host.cfg.gateway_chat_url,
        .advertised_tool_names = sections.advertised_tool_names,
        .advertised_functions = sections.advertised_functions,
        .initial_dynamic_tools = sections.initial_dynamic_tools orelse main_record.host_tools.dynamic_tools,
        .provider_capabilities = turn.providerSet(host).select(turn.provider).capabilities,
        .custom_tool_guidance = sections.custom_tool_guidance,
        .agent_step_limit = session.agent_step_limit,
        .max_tool_result_bytes = session.max_tool_result_bytes,
        .auto_compact_percent = session.auto_compact_percent,
        .cancel_flag = &session.turn.cancel_flag,
        .fast_mode = turn.fast_mode,
        .ultrafast_mode = turn.ultrafast_mode,
        .effort = turn.effort,
        .first_call_tool_choice = session.first_call_tool_choice,
        .workspace_root = session.workspace_root,
        .access_scope = session.workspace.access.scope(session.workspace_root),
        .enforce_response_language = !host.cfg.minimalKernel(),
        .context_limits = session.context_limits,
    };
}

test "libfx inline prompt source references survive capture without a filesystem" {
    const alloc = std.testing.allocator;
    var parsed = try parsePromptInput(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\"}]}");
    defer parsed.deinit(alloc);
    try parsed.captureImagesInline(alloc);
    try std.testing.expectEqual(@as(usize, 1), parsed.images.len);
    try std.testing.expectEqualStrings("host:original", parsed.images[0].source_ref.?);
    try std.testing.expect(parsed.images[0].inline_data == null);
    try std.testing.expect(parsed.images[0].snapshot_path == null);
    try std.testing.expectEqualStrings("[Image #1]", parsed.text);

    try std.testing.expectError(error.InvalidPromptImage, parsePromptInput(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"bad\\nref\"}]}"));
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInput(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"text/plain\",\"sourceRef\":\"host:original\"}]}"));
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInput(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\",\"data\":\"Zh==\"}]}"));

    var attachments = TestAttachmentStore{ .id = 3, .bytes = "unused" };
    var with_store = try parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\"}]}", 1, attachments.store());
    defer with_store.deinit(alloc);
    try with_store.captureImagesInline(alloc);
    try std.testing.expectEqualStrings("host:original", with_store.images[0].source_ref.?);
    try std.testing.expectEqual(@as(usize, 0), attachments.taken);
}

test "a queued prompt's record text is the text its turn's parse gives" {
    const alloc = std.testing.allocator;
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9WlXYX0AAAAASUVORK5CYII=";
    const image = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ png ++ "\"}";
    const cases = [_][]const u8{
        // Text only.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"text\",\"text\":\"two\"}]}",
        // Image only.
        "{\"prompt\":[" ++ image ++ "]}",
        // Text and an image.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"look\"}," ++ image ++ "]}",
        // Two images, with text between them.
        "{\"prompt\":[" ++ image ++ ",{\"type\":\"text\",\"text\":\"and\"}," ++ image ++ "]}",
        // An image a libfx host names by its source, with no bytes.
        "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\"}]}",
        // A resource's text, under its file line, and without a uri.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"see\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///tmp/a.txt\",\"text\":\"body\"}}]}",
        "{\"prompt\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"https://example.com/a\",\"text\":\"remote\"}}," ++ image ++ "]}",
        "{\"prompt\":[{\"type\":\"resource\",\"resource\":{\"text\":\"no uri\"}}]}",
        // A resource with no text gives none.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"only\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///tmp/b.txt\"}}]}",
        // Blocks the parse passes over give no text.
        "{\"prompt\":[{\"type\":\"resource_link\",\"uri\":\"file:///tmp/c.txt\",\"name\":\"c\"},{\"type\":\"audio\",\"data\":\"AA==\",\"mimeType\":\"audio/wav\"},7,{\"text\":\"untyped\"},{\"type\":\"text\",\"text\":5},{\"type\":\"text\",\"text\":\"kept\"}]}",
        // Empty text blocks still take their line.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"\"},{\"type\":\"text\",\"text\":\"after\"}]}",
        // No blocks.
        "{\"prompt\":[]}",
    };
    for (cases) |params| {
        var parsed = try parsePromptInput(alloc, params);
        defer parsed.deinit(alloc);
        const json = try std.json.parseFromSlice(std.json.Value, alloc, params, .{});
        defer json.deinit();
        const queued = try queuedPromptText(alloc, json.value.object);
        defer alloc.free(queued);
        std.testing.expectEqualStrings(parsed.text, queued) catch |err| {
            std.debug.print("prompt: {s}\n", .{params});
            return err;
        };
    }
}

test "a queued prompt the turn's parse refuses keeps its text blocks only" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        // Bytes that are not canonical base64.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"keep\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"Zh==\"}]}",
        // An image with no media type.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"keep\"},{\"type\":\"image\",\"data\":\"AA==\"}]}",
        // A host attachment, which only a libfx host's store holds.
        "{\"prompt\":[{\"type\":\"text\",\"text\":\"keep\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"_meta\":{\"sh.fx/attachment\":3}}]}",
    };
    for (cases) |params| {
        if (parsePromptInput(alloc, params)) |accepted| {
            var kept = accepted;
            kept.deinit(alloc);
            return error.TestUnexpectedResult;
        } else |_| {}
        const json = try std.json.parseFromSlice(std.json.Value, alloc, params, .{});
        defer json.deinit();
        const queued = try queuedPromptText(alloc, json.value.object);
        defer alloc.free(queued);
        try std.testing.expectEqualStrings("keep", queued);
    }
}

const PendingPromptImage = struct {
    id: usize,
    bytes: []u8,
    media_type: []u8,
    source_ref: ?[]u8 = null,
    /// The name the host stored the bytes under before it sent them.
    stored_name: ?session_codec.ImageName = null,

    fn deinit(self: *PendingPromptImage, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.media_type);
        if (self.source_ref) |value| alloc.free(value);
        self.* = undefined;
    }
};

/// The latest time a host may give, in milliseconds since the epoch: the
/// largest integer a JavaScript number holds exactly.
const max_host_time_ms: i64 = (1 << 53) - 1;

const ParsedPromptInput = struct {
    text: []u8,
    continue_recovery: bool = false,
    /// A resume whose host holds none of the turn's earlier output, such as
    /// an engine in a new process: the turn sends its saved reply again.
    fresh_output: bool = false,
    /// The follow-up this prompt runs, which its first progress places.
    input_id: ?[]u8 = null,
    /// The host's id for the turn this prompt starts.
    turn_id: ?[]u8 = null,
    /// Calls a resumed turn's crash left running that the host asked to run
    /// again instead of leaving them to the model.
    rerun_call_ids: [][]u8 = &.{},
    /// Whether the host already recorded the follow-up as accepted.
    input_accepted: bool = false,
    /// When a journaled turn stops, in milliseconds since the epoch: its
    /// first model request at or after it yields instead of going out.
    yield_at_ms: ?i64 = null,
    targets: []context_contract.ApplicableTarget = &.{},
    omissions: []context_contract.ContextOmissionInput = &.{},
    omission_summary: ?context_contract.ContextOmissionSummary = null,
    pending_images: []PendingPromptImage = &.{},
    images: []types.ImageAttachment = &.{},
    retain_image_snapshots: bool = false,

    fn captureImages(self: *ParsedPromptInput, alloc: Allocator, snapshot_dir: []const u8) !void {
        if (self.pending_images.len == 0) return;
        const images = try alloc.alloc(types.ImageAttachment, self.pending_images.len);
        var captured: usize = 0;
        errdefer {
            for (images[0..captured]) |attachment| {
                image_attachments.discardImageAttachment(alloc, attachment);
            }
            alloc.free(images);
        }
        for (self.pending_images, 0..) |pending, index| {
            images[index] = try image_attachments.captureInlineImageBytes(
                alloc,
                pending.id,
                pending.media_type,
                pending.bytes,
                snapshot_dir,
            );
            captured += 1;
            if (pending.source_ref) |value| images[index].source_ref = try alloc.dupe(u8, value);
        }
        self.images = images;
    }

    /// libfx kernel sessions have no filesystem snapshot backend on either
    /// host (native or wasm), so their prompt images keep validated bytes on
    /// the attachment itself and serialize through the kernel checkpoint.
    fn captureImagesInline(self: *ParsedPromptInput, alloc: Allocator) !void {
        if (self.pending_images.len == 0) return;
        const images = try alloc.alloc(types.ImageAttachment, self.pending_images.len);
        var captured: usize = 0;
        errdefer {
            for (images[0..captured]) |attachment| {
                types.freeImageAttachment(alloc, attachment);
            }
            alloc.free(images);
        }
        for (self.pending_images, 0..) |pending, index| {
            var attachment = if (pending.bytes.len == 0) ref: {
                if (pending.source_ref == null or !image_data.supportedMediaType(pending.media_type)) return error.InvalidPromptImage;
                const path = try alloc.print(image_attachments.inline_image_path_prefix ++ "{d}", .{pending.id});
                errdefer alloc.free(path);
                break :ref types.ImageAttachment{
                    .id = pending.id,
                    .path = path,
                    .media_type = try alloc.dupe(u8, pending.media_type),
                };
            } else try image_attachments.captureInlineImageBytesInMemory(
                alloc,
                pending.id,
                pending.media_type,
                pending.bytes,
            );
            errdefer types.freeImageAttachment(alloc, attachment);
            if (pending.source_ref) |value| attachment.source_ref = try alloc.dupe(u8, value);
            images[index] = attachment;
            captured += 1;
        }
        self.images = images;
    }

    /// Tells `journal` which captured images the host stored before it sent
    /// them, so its events name them. `captureImagesInline` keeps the order.
    fn noteStoredImages(self: *const ParsedPromptInput, session_alloc: Allocator, journal: *libfx_journal.Journal) Allocator.Error!void {
        std.debug.assert(self.images.len == self.pending_images.len);
        for (self.images, self.pending_images) |image, pending| {
            const name = pending.stored_name orelse continue;
            try journal.noteStoredImage(session_alloc, image, name);
        }
    }

    fn retainImageSnapshots(self: *ParsedPromptInput) void {
        self.retain_image_snapshots = true;
    }

    fn deinit(self: *ParsedPromptInput, alloc: Allocator) void {
        alloc.free(self.text);
        if (self.input_id) |id| alloc.free(id);
        if (self.turn_id) |id| alloc.free(id);
        for (self.rerun_call_ids) |id| alloc.free(id);
        if (self.rerun_call_ids.len > 0) alloc.free(self.rerun_call_ids);
        for (self.targets) |target| alloc.free(@constCast(target.path));
        if (self.targets.len > 0) alloc.free(self.targets);
        for (self.omissions) |omission| alloc.free(@constCast(omission.source));
        if (self.omissions.len > 0) alloc.free(self.omissions);
        for (self.pending_images) |*pending| pending.deinit(alloc);
        if (self.pending_images.len > 0) alloc.free(self.pending_images);
        if (self.images.len > 0) {
            if (self.retain_image_snapshots) {
                types.freeImageAttachmentSlice(alloc, self.images);
            } else {
                image_attachments.discardImageAttachmentSlice(alloc, self.images);
            }
        }
        self.* = undefined;
    }
};

fn parsePromptInput(alloc: Allocator, params_json: []const u8) !ParsedPromptInput {
    return parsePromptInputWithFirstImageId(alloc, params_json, 1, null);
}

/// Decodes a standard ACP image block's canonical base64 `data`. Caller owns
/// the returned bytes.
fn decodePromptImageData(alloc: Allocator, data_value: std.json.Value) ![]u8 {
    if (data_value != .string) return error.InvalidPromptImage;
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_value.string) catch
        return error.InvalidPromptImage;
    if (decoded_len == 0) return error.InvalidPromptImage;
    if (decoded_len > image_attachments.max_image_bytes) {
        return error.ImageTooLarge;
    }
    if (std.base64.standard.Encoder.calcSize(decoded_len) != data_value.string.len) {
        return error.InvalidPromptImage;
    }
    const decoded = try alloc.alloc(u8, decoded_len);
    errdefer alloc.free(decoded);
    // The standard decoder rejects non-zero padding bits, so canonical
    // validation needs no second encoded buffer.
    std.base64.standard.Decoder.decode(decoded, data_value.string) catch
        return error.InvalidPromptImage;
    return decoded;
}

/// Takes the raw image bytes a libfx host attached beside the prompt frame.
/// Hosts without an attachment store cannot reference one. Caller owns the
/// returned bytes.
fn takePromptImageAttachment(
    alloc: Allocator,
    attachments: ?host_attachments.Store,
    value: std.json.Value,
) ![]u8 {
    const store = attachments orelse return error.UnsupportedPromptImage;
    const id = host_attachments.idFromJson(value) orelse return error.InvalidPromptImage;
    const bytes = store.take(alloc, id, image_attachments.max_image_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AttachmentTooLarge => error.ImageTooLarge,
        error.AttachmentUnavailable => error.InvalidPromptImage,
    };
    if (bytes.len == 0) {
        alloc.free(bytes);
        return error.InvalidPromptImage;
    }
    return bytes;
}

/// At most this many calls of a resumed turn run again; a turn's response
/// makes no more calls than its batch limit.
const max_rerun_calls = 128;
const max_call_id_bytes = 256;

/// The call ids in `value`, a JSON array of strings, owned by the caller.
/// Anything else, and ids that are empty or too long, are left out.
fn ownedCallIds(alloc: Allocator, value: std.json.Value) Allocator.Error![][]u8 {
    if (value != .array) return &.{};
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| alloc.free(id);
        ids.deinit(alloc);
    }
    for (value.array.items) |item| {
        if (ids.items.len == max_rerun_calls) break;
        if (item != .string or item.string.len == 0 or item.string.len > max_call_id_bytes) continue;
        try ids.append(alloc, try alloc.dupe(u8, item.string));
    }
    if (ids.items.len == 0) return &.{};
    return ids.toOwnedSlice(alloc);
}

/// A turn's text from its prompt's blocks: a text block's text, `[Image #N]` for each image, and
/// a resource's text under its `File:` line, each on a line of its own. The turn's parse and a
/// queued prompt's accepted record (`queuedPromptText`) both join it here.
const PromptText = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *PromptText, alloc: Allocator) void {
        self.buf.deinit(alloc);
    }

    fn startLine(self: *PromptText, alloc: Allocator) Allocator.Error!void {
        if (self.buf.items.len > 0) try self.buf.append(alloc, '\n');
    }

    fn addText(self: *PromptText, alloc: Allocator, text: []const u8) Allocator.Error!void {
        try self.startLine(alloc);
        try self.buf.appendSlice(alloc, text);
    }

    fn addImage(self: *PromptText, alloc: Allocator, id: usize) Allocator.Error!void {
        // Room for the longest id a usize holds.
        var placeholder: [64]u8 = undefined;
        try self.startLine(alloc);
        try self.buf.appendSlice(alloc, image_attachments.formatImagePlaceholder(&placeholder, id) catch unreachable);
    }

    fn addResource(self: *PromptText, alloc: Allocator, uri: []const u8, text: []const u8) Allocator.Error!void {
        try self.startLine(alloc);
        if (uri.len > 0) {
            try self.buf.appendSlice(alloc, "File: ");
            try self.buf.appendSlice(alloc, uri);
            try self.buf.append(alloc, '\n');
        }
        try self.buf.appendSlice(alloc, text);
    }
};

/// The text a queued prompt's accepted record keeps: the text its turn's parse gives `params`,
/// with its images numbered from 1, so a prompt with only an image still has a record. A prompt
/// the parse refuses keeps its text blocks only, and its turn refuses it when it runs. The parse
/// reads no host attachments here: only a libfx host has them, and the turn takes them. Caller
/// owns the text.
pub fn queuedPromptText(alloc: Allocator, params: std.json.ObjectMap) Allocator.Error![]u8 {
    var parsed = parsePromptValue(alloc, .{ .object = params }, 1, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return textBlocksText(alloc, params),
    };
    defer parsed.deinit(alloc);
    return alloc.dupe(u8, parsed.text);
}

/// The text blocks of `params`'s prompt, joined as a turn joins them. Caller owns the text.
fn textBlocksText(alloc: Allocator, params: std.json.ObjectMap) Allocator.Error![]u8 {
    var text: PromptText = .{};
    errdefer text.deinit(alloc);
    const prompt = params.get("prompt") orelse return text.buf.toOwnedSlice(alloc);
    if (prompt != .array) return text.buf.toOwnedSlice(alloc);
    for (prompt.array.items) |block| {
        if (block != .object) continue;
        const kind = block.object.get("type") orelse continue;
        const value = block.object.get("text") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text") or value != .string) continue;
        try text.addText(alloc, value.string);
    }
    return text.buf.toOwnedSlice(alloc);
}

fn parsePromptInputWithFirstImageId(
    alloc: Allocator,
    params_json: []const u8,
    first_image_id: usize,
    attachments: ?host_attachments.Store,
) !ParsedPromptInput {
    if (first_image_id == 0) return error.InvalidImageId;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params_json, .{}) catch
        return .{ .text = try alloc.dupe(u8, "") };
    defer parsed.deinit();
    return parsePromptValue(alloc, parsed.value, first_image_id, attachments);
}

/// `parsePromptInputWithFirstImageId` on params that are already parsed. `first_image_id` is at
/// least 1. The result owns copies of what it keeps from `params`.
fn parsePromptValue(
    alloc: Allocator,
    params: std.json.Value,
    first_image_id: usize,
    attachments: ?host_attachments.Store,
) !ParsedPromptInput {
    std.debug.assert(first_image_id != 0);
    if (params != .object) return .{ .text = try alloc.dupe(u8, "") };

    const continue_recovery = acp_types.metaBool(params.object, "sh.fx/continueRecovery") orelse false;
    const fresh_output = acp_types.metaBool(params.object, "sh.fx/freshOutput") orelse false;
    const input_id: ?[]const u8 = if (acp_types.metaField(params.object, "sh.fx/inputId")) |value|
        if (value == .string and libfx_steering.validInputId(value.string)) value.string else null
    else
        null;
    const input_accepted = acp_types.metaBool(params.object, "sh.fx/inputAccepted") orelse false;
    const turn_id: ?[]const u8 = if (acp_types.metaField(params.object, "sh.fx/turnId")) |value|
        if (value == .string and libfx_steering.validInputId(value.string)) value.string else null
    else
        null;
    const rerun_value = acp_types.metaField(params.object, "sh.fx/rerun");
    // A JavaScript host gives a time it can hold as a number.
    const yield_at_ms: ?i64 = if (acp_types.metaInteger(params.object, "sh.fx/yieldAt")) |ms|
        if (ms > 0 and ms <= max_host_time_ms) ms else null
    else
        null;

    const prompt_arr = params.object.get("prompt") orelse
        return .{ .text = try alloc.dupe(u8, ""), .continue_recovery = continue_recovery, .fresh_output = fresh_output };
    if (prompt_arr != .array) return .{ .text = try alloc.dupe(u8, ""), .continue_recovery = continue_recovery, .fresh_output = fresh_output };

    var prompt_text: PromptText = .{};
    defer prompt_text.deinit(alloc);
    var targets: std.ArrayList(context_contract.ApplicableTarget) = .empty;
    defer {
        for (targets.items) |target| alloc.free(@constCast(target.path));
        targets.deinit(alloc);
    }
    var omissions: std.ArrayList(context_contract.ContextOmissionInput) = .empty;
    var pending_images: std.ArrayList(PendingPromptImage) = .empty;
    defer {
        for (pending_images.items) |*pending| pending.deinit(alloc);
        pending_images.deinit(alloc);
    }
    var omission_summary: context_contract.ContextOmissionSummaryBuilder = .{};
    defer {
        for (omissions.items) |omission| alloc.free(@constCast(omission.source));
        omissions.deinit(alloc);
    }

    for (prompt_arr.array.items) |block| {
        if (block != .object) continue;
        const block_type = block.object.get("type") orelse continue;
        if (block_type != .string) continue;

        if (std.mem.eql(u8, block_type.string, "text")) {
            if (block.object.get("text")) |text_val| {
                if (text_val == .string) try prompt_text.addText(alloc, text_val.string);
            }
        } else if (std.mem.eql(u8, block_type.string, "image")) {
            const media_type_value = block.object.get("mimeType") orelse return error.InvalidPromptImage;
            if (media_type_value != .string or media_type_value.string.len == 0) {
                return error.InvalidPromptImage;
            }
            const source_ref_value: ?[]const u8 = if (block.object.get("sourceRef")) |value| ref: {
                if (value != .string or !image_data.validSourceRef(value.string)) return error.InvalidPromptImage;
                break :ref value.string;
            } else null;
            const decoded = if (acp_types.metaField(block.object, "sh.fx/attachment")) |attachment| bytes: {
                if (block.object.get("data") != null) return error.InvalidPromptImage;
                break :bytes try takePromptImageAttachment(alloc, attachments, attachment);
            } else if (block.object.get("data")) |data_value|
                try decodePromptImageData(alloc, data_value)
            else bytes: {
                if (source_ref_value == null or !image_data.supportedMediaType(media_type_value.string)) return error.InvalidPromptImage;
                break :bytes try alloc.alloc(u8, 0);
            };
            errdefer alloc.free(decoded);
            // A host with an image store names the bytes it stored first.
            const stored_name: ?session_codec.ImageName = if (acp_types.metaField(block.object, "sh.fx/storedImage")) |value| name: {
                if (value != .string or decoded.len == 0) return error.InvalidPromptImage;
                break :name session_codec.imageName(value.string) orelse return error.InvalidPromptImage;
            } else null;

            const image_id = std.math.add(usize, first_image_id, pending_images.items.len) catch
                return error.ImageIdOverflow;
            try prompt_text.addImage(alloc, image_id);

            const media_type = try alloc.dupe(u8, media_type_value.string);
            errdefer alloc.free(media_type);
            const source_ref = if (source_ref_value) |value| try alloc.dupe(u8, value) else null;
            errdefer if (source_ref) |value| alloc.free(value);
            try pending_images.append(alloc, .{
                .id = image_id,
                .bytes = decoded,
                .media_type = media_type,
                .source_ref = source_ref,
                .stored_name = stored_name,
            });
        } else if (std.mem.eql(u8, block_type.string, "resource")) {
            if (block.object.get("resource")) |resource| {
                if (resource == .object) {
                    const uri = if (resource.object.get("uri")) |uri_value|
                        if (uri_value == .string) uri_value.string else ""
                    else
                        "";
                    if (uri.len > 0) {
                        if (try localFileTargetPath(alloc, uri)) |path| {
                            errdefer alloc.free(path);
                            try targets.append(alloc, .{ .path = path, .kind = .file });
                        } else {
                            var duplicate = false;
                            for (omissions.items) |omission| {
                                if (omission.reason == .unsafe_target and std.mem.eql(u8, omission.source, uri)) {
                                    duplicate = true;
                                    break;
                                }
                            }
                            if (!duplicate) {
                                if (omissions.items.len < context_contract.Limits.project_omission_records) {
                                    const source = try alloc.dupe(u8, uri);
                                    errdefer alloc.free(source);
                                    try omissions.append(alloc, .{
                                        .source = source,
                                        .reason = .unsafe_target,
                                    });
                                } else {
                                    omission_summary.add(uri, .unsafe_target);
                                }
                            }
                        }
                    }
                    if (resource.object.get("text")) |text_val| {
                        if (text_val == .string) try prompt_text.addResource(alloc, uri, text_val.string);
                    }
                }
            }
        }
    }

    var result = ParsedPromptInput{
        .text = try alloc.dupe(u8, prompt_text.buf.items),
        .continue_recovery = continue_recovery,
        .fresh_output = fresh_output,
        .input_accepted = input_accepted,
        .yield_at_ms = yield_at_ms,
    };
    errdefer result.deinit(alloc);
    if (input_id) |id| result.input_id = try alloc.dupe(u8, id);
    if (turn_id) |id| result.turn_id = try alloc.dupe(u8, id);
    if (rerun_value) |value| result.rerun_call_ids = try ownedCallIds(alloc, value);
    result.targets = try targets.toOwnedSlice(alloc);
    result.omissions = try omissions.toOwnedSlice(alloc);
    result.pending_images = try pending_images.toOwnedSlice(alloc);
    result.omission_summary = omission_summary.finish();
    return result;
}

fn localFileTargetPath(alloc: Allocator, uri_text: []const u8) Allocator.Error!?[]u8 {
    const uri = std.Uri.parse(uri_text) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file") or
        uri.user != null or
        uri.password != null or
        uri.host != null or
        uri.port != null or
        uri.query != null or
        uri.fragment != null)
    {
        return null;
    }

    const encoded_path = switch (uri.path) {
        .raw, .percent_encoded => |path| path,
    };
    const decoded_storage = try alloc.dupe(u8, encoded_path);
    defer alloc.free(decoded_storage);

    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < decoded_storage.len) {
        const byte = if (decoded_storage[read_index] == '%') blk: {
            if (decoded_storage.len - read_index < 3) return null;
            const value = std.fmt.parseInt(
                u8,
                decoded_storage[read_index + 1 .. read_index + 3],
                16,
            ) catch return null;
            read_index += 3;
            break :blk value;
        } else blk: {
            const value = decoded_storage[read_index];
            read_index += 1;
            break :blk value;
        };
        if (byte == 0) return null;
        decoded_storage[write_index] = byte;
        write_index += 1;
    }
    const decoded_path = decoded_storage[0..write_index];
    if (!std.Io.Dir.path.isAbsolute(decoded_path)) return null;

    var components = std.mem.splitScalar(u8, decoded_path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return null;
    }

    return io_mod.realpathAlloc(alloc, decoded_path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The session's cache warmer, when the profile keeps it on. Unit tests
/// share the real provider bundles and never ping, and a libfx host owns
/// its sessions' lifetimes, so its kernel sends no requests of its own.
fn acpCacheWarmer(proc: *server.Host, session: *server.ActiveSessionState) ?*@import("../libfx/agent/agent.zig").runtime_cache_warmer.Warmer {
    if (comptime @import("builtin").is_test or host_target.is_wasm) return null;
    if (proc.cfg.minimalKernel() or !session.cache_warming) return null;
    return session.session_rt.cacheWarmer(.{ .read_fn = auth_runtime.readStoredReplacementToken });
}

/// Whether the session's main client takes fx's form questions, which the
/// runner's copy question and a resumed request's question use
/// (`AcpElicitationResponderContext.responder`).
fn clientTakesQuestions(host: *server.Host, session: *server.ActiveSessionState) bool {
    if (!host.cfg.allowsAcpMcp()) return false;
    const main_record = server.holdMain(session);
    defer main_record.drop();
    return main_record.client_elicitation.supports(.form);
}

const resume_question_key = "resume";
const resume_retry_choice = "Retry";
const resume_cancel_choice = "Cancel";

/// `AgentRuntimeDeps.ask_resume_retry`: asks the client a resumed request's
/// question as the runner asks its copy question
/// (`src/core/runner/setup_host.zig` prompt): one choice, Retry or Cancel,
/// through `elicitation/create`. A `session/cancel` while it waits cancels,
/// and so does any answer but Retry, one outside the form too. A client that
/// cannot answer, or leaves (even when fx then stops the turn for the
/// disconnect), leaves it unanswered. So does a client that is there but
/// sends no answer, such as a JSON-RPC error: nobody chose, so the request
/// stays for the next resume, as the copy question asks again after it
/// fails (`src/core/runner/setup.zig` `prompt_failed`).
fn askResumeRetry(raw_ctx: *anyopaque, question: []const u8) !agent_runtime.ResumeRetryChoice {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var responder_context: AcpElicitationResponderContext = .{
        .acp = ctx,
        .tool_call_id = "",
        .operation_cancel_flag = &ctx.session.turn.cancel_flag,
    };
    defer responder_context.deinit();
    const responder = responder_context.responder() orelse return .unanswered;
    if (!responder.capabilities.form) return .unanswered;
    const requests = .{ .@"resume" = .{
        .method = "elicitation/create",
        .params = .{
            .message = question,
            .requestedSchema = .{
                .type = "object",
                .required = &[_][]const u8{"choice"},
                .properties = .{ .choice = .{
                    .type = "string",
                    .@"enum" = &[_][]const u8{ resume_retry_choice, resume_cancel_choice },
                } },
            },
        },
    } };
    const input = try std.json.Stringify.valueAlloc(arena, requests, .{});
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
        // As the TUI's question, it waits until the person answers or cancels.
        .deadline_ms = std.math.maxInt(i64),
        .lifecycle_cancel_flag = &ctx.session.turn.cancel_flag,
    };
    const answer = responder.callback(responder.context, arena, origin, .{ .input_requests_json = input }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A stop with a client left is the person's: `session/cancel`. One after the last
        // client's input ended is fx's own stop on disconnect, and nobody answered.
        error.Cancelled => return if (server.noClientCanAnswer(ctx.session)) .unanswered else .cancel,
        // The client answered with something the form does not offer
        // (`mcp_elicitation.validateResponse`), which is an answer but Retry.
        error.InvalidResponse, error.UnsupportedAction, error.LimitExceeded => {
            debug_trace.logf("recovery", "resume question answer refused err={s} choice=cancel", .{@errorName(err)});
            ctx.stop_reason = .cancelled;
            return .cancel;
        },
        else => {
            if (!server.noClientCanAnswer(ctx.session)) {
                ctx.resume_question_failed = true;
                debug_trace.logf("recovery", "resume question failed err={s} kept=request", .{@errorName(err)});
            } else {
                debug_trace.logf("recovery", "resume question unanswered err={s}", .{@errorName(err)});
            }
            return .unanswered;
        },
    };
    const choice = try resumeRetryChoiceOf(arena, answer);
    // The prompt then ends as a cancel does: `finalizeTurn` leaves a cancelled turn's reason as it is.
    if (choice == .cancel) ctx.stop_reason = .cancelled;
    return choice;
}

/// Retry only for an accepted form whose choice is Retry; any other answer
/// cancels, as Esc does in the TUI.
fn resumeRetryChoiceOf(arena: Allocator, answer: []const u8) !agent_runtime.ResumeRetryChoice {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, answer, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .cancel,
    };
    if (root != .object) return .cancel;
    const reply = root.object.get(resume_question_key) orelse return .cancel;
    if (reply != .object) return .cancel;
    const action = reply.object.get("action") orelse return .cancel;
    if (action != .string or !std.mem.eql(u8, action.string, "accept")) return .cancel;
    const content = reply.object.get("content") orelse return .cancel;
    if (content != .object) return .cancel;
    const choice = content.object.get("choice") orelse return .cancel;
    if (choice != .string or !std.mem.eql(u8, choice.string, resume_retry_choice)) return .cancel;
    return .retry;
}

/// The session's permission mode now. `selectSessionMode` writes it under
/// `subagent_authority_mutex`, so this read takes that lock too and holds nothing else.
/// `tests/tla/acp/AcpPermissionModes.tla` ActionUsesModeInForce pins the rule.
fn acpSnapshotRootPermissionMode(raw_ctx: *anyopaque) PermissionMode {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return server.liveSessionPermissionMode(ctx.host, ctx.session);
}

fn agentRuntimeDeps(ctx: *AcpContext) agent_runtime.AgentRuntimeDeps {
    return libfx.socket.build(acpSocketCore(ctx), acpSocketConfig(ctx), acpSocketOptions(ctx));
}

fn acpSocketCore(ctx: *AcpContext) libfx.socket.Core {
    const session = ctx.session;
    return .{
        .ctx = @ptrCast(ctx),
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeSteeringBoundary,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .permission_target_for_call = permissionTargetForCall,
        .resolve_call_targets = permission_targets.resolveCallTargets,
        .describe_target_failure = tool_admission.describeTargetFailure,
        .load_profile = profile_loader.loadForSocket,
        .snapshots = image_snapshots.host,
        .prepare_file_mutation = tool_admission.prepareFileMutation,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .start_workspace_capture = if (comptime !turn_capture.supported) null else if (session.v2 != null and session.turn.capture_home != null) startWorkspaceCapture else null,
        .reach_workspace = if (comptime !turn_capture.supported) null else if (session.v2 != null and session.turn.capture_home != null) reachWorkspace else null,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .propagate_grant = retainAcpGrant,
        .emit_event = emitEvent,
        .refresh_gateway_credential = refreshGatewayCredential,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .format_tool_execution_error = formatToolExecutionError,
    };
}

fn acpSocketConfig(ctx: *AcpContext) libfx.socket.SocketConfig {
    return .{
        .observer = ctx.observer,
        .agent_stream_provider = server.streamProviderFor(ctx.turn.providerSet(ctx.host), ctx.turn.provider),
        .tool_registry = ctx.toolRegistry(),
        .context_registry = ctx.host.cfg.context_registry,
        .context_enabled = ctx.session.context_enabled,
        .cache_warmer = acpCacheWarmer(ctx.host, ctx.session),
    };
}

/// ACP leaves a refused or failed turn out of the history, and the host
/// that holds the turn ends it: a libfx journal in `endJournalTurn`, and
/// native `fx acp`'s v2 log in `dropRefusedV2Turn` and `dropFailedV2Turn`
/// (`tests/tla/acp/AcpStopReasons.tla` dropped_failure).
fn acpSocketStore(session: *server.ActiveSessionState) libfx.socket.Store {
    if (session.v2 != null) return .{ .session_log = .{
        .append_turn_piece = appendTurnPiece,
        .save_recovery_record = saveRecoveryRecord,
        .record_usage = recordUsage,
        .save_prompt_images = savePromptImages,
        .host_ends_failed_turns = true,
    } };
    if (session.journal != null) return .{ .journal = appendJournalToolIntent };
    return .none;
}

fn acpSocketOptions(ctx: *AcpContext) libfx.socket.HostOptions {
    const session = ctx.session;
    return .{
        .store = acpSocketStore(session),
        .live_root_mode = acpSnapshotRootPermissionMode,
        .catalog_failure = modelCatalogFailure,
        .person = .{ .ask_resume_retry = if (comptime server.has_v2_session_store) askResumeRetry else null },
        .route_recovery_status = saveRouteRecoveryStatus,
        .steering = .{
            // The web core's host keeps its steering queue, so the core asks it
            // while a reply streams whether a steer should cut it short.
            .cooperative_transport_pulse = if (comptime host_target.is_wasm) .{ .ctx = @ptrCast(ctx), .run = pulseHostSteering } else null,
        },
        .host_tools = publishDeferredToolCompletion,
        .terminals = if (ctx.host.cfg.allowsNativeTools()) releaseAgentTerminalLease else null,
        .reports = .{
            .record_tool_call_rejected = recordToolCallRejected,
            .record_tool_call_failed = recordToolCallFailed,
        },
        .recovery_checkpoint = if (session.journal != null)
            .{
                .set = setJournalProgress,
                .clear = clearJournalProgress,
            }
        else
            null,
        .presentation = .{
            .render_assistant_text = false,
            .flush_assistant_stream_per_content_chunk = host_target.is_wasm,
            .resolve_tool_action_display_target = if (ctx.host.cfg.allowsNativeTools()) resolveToolActionDisplayTarget else null,
            .resolve_command_placement = if (ctx.host.cfg.allowsNativeTools()) resolveCommandPlacement else null,
            .describe_tool_action = describeToolAction,
            .describe_tool_action_completed = describeToolActionCompleted,
            .describe_tool_action_denied = describeToolActionDenied,
            .dynamic_tool_available = dynamicToolAvailableHook,
            // Bound on every turn: a member that does not list session.compaction still gets the done line.
            .compaction_activity = .{
                .begin = compactionBegin,
                .running = compactionRunning,
                .settle = compactionSettle,
            },
            .report_usage = reportUsage,
        },
    };
}

/// Drains steering at a turn boundary. ACP clients steer by sending
/// `session/prompt` with `sh.fx/delivery` `"steer"` during a turn; each delivered message
/// is replayed as a user message where it joined the turn. A turn continues
/// past a cancel only when a steer interrupted its reply; after a user cancel
/// it takes nothing, and its end hands the steers it never took to the next
/// turn (an ACP turn) or back to its host (a libfx turn).
fn takeSteeringBoundary(
    raw_ctx: *anyopaque,
    arena: Allocator,
    _: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const close_if_empty = kind == .finalizing;
    if (comptime host_target.is_wasm) {
        server.noteSteeringBoundary(ctx.session);
        // The host closes its steering when the user cancels the turn, which
        // wins over a steer's interrupt. A handoff ends the turn here.
        const host_steering = js_host_steering.state();
        if (host_steering == .open and host_steering.open.handoff) {
            // As on native: a handoff's interrupt is spent and the turn ends.
            server.noteHostSteeringHandoff(ctx.session);
            if (kind != .cancelled) return .handoff;
            _ = server.takeSteeringInterrupt(ctx.session);
            return .interrupt;
        }
        const steered = kind == .cancelled and host_steering != .closed and
            server.takeSteeringInterrupt(ctx.session) != null;
        const taken = try js_host_steering.takeAll(arena);
        if (taken.len > 0) {
            // As on native, an interrupt this boundary beat is spent here.
            if (kind != .cancelled) server.releaseSteeringInterrupt(ctx.session);
            try acceptHostSteering(ctx, taken);
            const messages = try arena.alloc(worker_runtime.SteeringMessage, taken.len);
            for (taken, messages) |entry, *message| {
                message.* = .{ .text = entry.text };
                try publishSteeringReplay(ctx, entry.text, null, entry.id, null);
            }
            return .{ .continue_turn = messages };
        }
        if (steered) return .{ .continue_turn = &.{} };
        if (close_if_empty) {
            ctx.closed_host_steering = true;
            js_host_steering.close();
        }
        // A libfx steer the session's journal holds, which no host queue carries, is in the core's queue.
        const drained = try server.takeSteering(ctx.session, arena, false);
        return (try continueWithCoreSteering(ctx, arena, kind, drained)) orelse
            if (kind == .cancelled) .interrupt else .none;
    }
    const kernel = ctx.host.cfg.minimalKernel();
    if (kind == .cancelled) {
        // A user cancel ends the turn, and so does a handoff's interrupt.
        const interrupt = server.takeSteeringInterrupt(ctx.session) orelse return .interrupt;
        if (interrupt == .handoff) return .interrupt;
    } else if (kernel and server.steeringHandoffPending(ctx.session)) {
        // A steer that cannot join the turn runs next: the turn ends here, and
        // its end hands back the steering it did not take.
        return .handoff;
    }
    // ACP keeps accepting steering until the turn has fully returned, because
    // a pending subagent can continue a turn past its final boundary. A steer
    // the turn never takes runs as the next turn.
    const drained = try server.takeSteering(ctx.session, arena, close_if_empty and kernel);
    return (try continueWithCoreSteering(ctx, arena, kind, drained)) orelse
        if (kind == .cancelled) .{ .continue_turn = &.{} } else .none;
}

/// The turn's next messages from the steering the core's boundary took, or null when it took none. A
/// steer's interrupt continues the turn even when the steer was withdrawn meanwhile: the cut-off request
/// goes out again. Both the native and the WebAssembly boundary call it, so a libfx steer in the core's
/// queue joins the turn on either.
fn continueWithCoreSteering(
    ctx: *AcpContext,
    arena: Allocator,
    kind: worker_runtime.SteeringBoundaryKind,
    drained: anytype,
) !?worker_runtime.SteeringBoundaryResult {
    if (drained.texts.len == 0) return null;
    try noteJournalPlacement(ctx, drained.input_ids);
    // A steer's interrupt that a later boundary beat is spent with its steer.
    if (kind != .cancelled) server.releaseSteeringInterrupt(ctx.session);
    // Steering shows where it joined the turn, a libfx steer by its input id.
    for (drained.texts, drained.request_ids, 0..) |text, request_id, index| {
        const input_id: ?[]const u8 = if (index < drained.input_ids.len) drained.input_ids[index] else null;
        try publishSteeringReplay(ctx, text, request_id, input_id, drained.senders[index]);
    }
    // An ACP client's steering is the user's own.
    const messages = try arena.alloc(worker_runtime.SteeringMessage, drained.texts.len);
    for (drained.texts, messages, 0..) |text, *message, index| {
        const v2_input_id: ?u64 = if (comptime server.has_v2_session_store)
            (if (index < drained.v2_input_ids.len) drained.v2_input_ids[index] else null)
        else
            null;
        message.* = .{ .text = text, .input_id = v2_input_id };
    }
    return .{ .continue_turn = messages };
}

/// The host closes steering when the user cancels the turn, and the
/// `session/cancel` it also sends waits on stdin until the prompt returns.
/// Between sends nothing else carries the cancel, so a retry wait would sit
/// it out. A host that never opened steering never closes it this way.
fn cancelOnHostSteeringClosed(ctx: *AcpContext) void {
    if (!ctx.saw_host_steering_open or ctx.closed_host_steering) return;
    const session = ctx.session;
    session.turn.turn_cancel.store(true, .seq_cst);
    if (session.turn.cancel_flag.swap(true, .seq_cst)) return;
    debug_trace.eventf("interrupt", "cancel_requested", .{}, "source=host_steering_closed", .{});
}

/// The web core's cooperative pulse while a model reply streams: steering its
/// host holds interrupts the reply under the same rule as the native kernel's.
fn pulseHostSteering(raw_ctx: *anyopaque) anyerror!void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    switch (js_host_steering.state()) {
        .closed => cancelOnHostSteeringClosed(ctx),
        .open => |open| {
            ctx.saw_host_steering_open = true;
            if (open.handoff) {
                server.noteHostSteeringHandoff(ctx.session);
            } else if (server.claimHostSteeringInterrupt(ctx.session, open.queued)) {
                debug_trace.logf("acp", "host steering interrupts the streaming reply queued={d}", .{open.queued});
            }
        },
    }
}

/// A journaled session's next progress places the inputs a boundary took.
fn noteJournalPlacement(ctx: *AcpContext, input_ids: []const ?[]u8) !void {
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    for (input_ids) |maybe_id| {
        const id = maybe_id orelse continue;
        try journal.notePlaced(ctx.host.alloc, &.{id});
    }
}

/// The web core takes steering from the host at a boundary, so a journaled
/// session records each input as accepted when it arrives, and the next
/// progress places it in the same barrier.
fn acceptHostSteering(ctx: *AcpContext, taken: []const js_host_steering.Taken) !void {
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    for (taken) |entry| {
        const id = entry.id orelse continue;
        try journal.append(ctx.alloc, session.session_id, .{ .input_accepted = .{ .id = id, .text = entry.text } });
        try journal.notePlaced(ctx.host.alloc, &.{id});
    }
}

fn publishSteeringReplay(
    ctx: *AcpContext,
    text: []const u8,
    request_id: ?jsonrpc.RequestId,
    input_id: ?[]const u8,
    sender: ?server.ConnectionId,
) !void {
    var message_id_storage: acp_types.MessageIdBuffer = undefined;
    const message_id = fx_messages.generateMessageId(&message_id_storage);
    const audience = ctx.updates.sink.hold();
    defer audience.release();
    _ = try audience.deliverUserChunk(ctx.alloc, ctx.session_id, .{ .sender = sender, .message_id = message_id, .content = .{ .steer = .{
        .text = text,
        .request_id = request_id,
        .input_id = input_id,
    } } });
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var grants = std.heap.ArenaAllocator.init(ctx.alloc);
    defer grants.deinit();
    return tool_runtime.release_agent_terminal_lease(try ctx.toolContext(grants.allocator()), session_id);
}

fn refreshGatewayCredential(
    raw: *anyopaque,
    alloc: Allocator,
    source: types.CredentialSource,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?agent_runtime.RefreshedGatewayCredential {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    // The refreshed credential is this turn's own; fx publishes it to the session only while the session still has the turn's provider (publishRefreshedCredential).
    const token = (try server.refreshModelCredential(
        @ptrCast(ctx.session),
        ctx.turn.provider,
        alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    return .{ .token = token };
}

/// The prompt's session.
fn promptSession(ctx: *AcpContext) ?*server.ActiveSessionState {
    return ctx.session;
}

fn reportUsage(raw_ctx: *anyopaque, usage: types.Usage) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const active = promptSession(ctx) orelse return;
    const input = usage.input_tokens orelse return;
    const output = usage.output_tokens orelse return;
    const used = std.math.add(u64, input, output) catch return;
    active.context_used.store(std.math.cast(usize, used) orelse std.math.maxInt(usize), .release);
}

fn modelCatalogFailure(raw_ctx: *anyopaque) ?gateway_model_catalog.FailureCategory {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    server.lockCatalog(ctx.host);
    defer server.unlockCatalog(ctx.host);
    return ctx.host.capability_resolver.downFailure();
}

fn resolveModelCapabilities(
    raw_ctx: *anyopaque,
    _: Allocator,
    model: []const u8,
) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    const bundle = ctx.turn.providerSet(ctx.host).select(ctx.turn.provider);
    // The load's wait holds no lock: the catalog lock covers only the catalog's reads and changes.
    return ctx.host.capability_resolver.resolveWithinLocked(
        ctx.host.alloc,
        &ctx.host.catalog_mutex,
        bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model),
        .{
            .access = credentials.catalogAccessForCredentialAndAccount(
                ctx.turn.credential_source,
                ctx.turn.api_key,
                ctx.turn.gateway_team,
                ctx.turn.account_id,
            ),
            .endpoint = ctx.host.cfg.gateway_models_path,
            .cancel_flag = &session.turn.cancel_flag,
        },
        model,
        bundle.fallbackModelCapabilities(model),
        gateway_provider.catalog_connect_wait_ms,
    );
}

/// Subagent model overrides resolve against the same catalog the capability
/// path uses. The resolve loads the catalog on first use; only cancellation
/// or an unavailable catalog falls back to raw passthrough.
fn resolveModelOverride(
    raw_ctx: ?*anyopaque,
    alloc: Allocator,
    raw_model: []const u8,
) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx.?));
    const session = ctx.session;
    const bundle = ctx.turn.providerSet(ctx.host).select(ctx.turn.provider);
    if (!bundle.capabilities.authoritative_model_catalog) return .no_catalog;
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    _ = ctx.host.capability_resolver.resolveWithinLocked(
        ctx.host.alloc,
        &ctx.host.catalog_mutex,
        catalog_provider,
        .{
            .access = credentials.catalogAccessForCredentialAndAccount(
                ctx.turn.credential_source,
                ctx.turn.api_key,
                ctx.turn.gateway_team,
                ctx.turn.account_id,
            ),
            .endpoint = ctx.host.cfg.gateway_models_path,
            .cancel_flag = &session.turn.cancel_flag,
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
        gateway_provider.catalog_connect_wait_ms,
    ) catch return .no_catalog;
    server.lockCatalog(ctx.host);
    defer server.unlockCatalog(ctx.host);
    const entries = ctx.host.capability_resolver.catalogEntries() orelse return .no_catalog;
    var ids = try gateway_model_catalog.projectModelIds(alloc, entries);
    defer {
        for (ids.items) |id| alloc.free(id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn availableModelCapabilities(
    raw_ctx: *anyopaque,
    model: []const u8,
) model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    server.lockCatalog(ctx.host);
    defer server.unlockCatalog(ctx.host);
    return ctx.host.capability_resolver.available(
        model,
        ctx.turn.providerSet(ctx.host).select(ctx.turn.provider).fallbackModelCapabilities(model),
    );
}

fn finalizeTurn(raw_ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
    std.debug.assert(turn_id != 0);
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // Set from each turn's own ending, so a later turn in the same prompt
    // never keeps an earlier one's value.
    ctx.turn_kept = disposition == .kept_failure;
    ctx.stop_reason = turn_messages.turnStopReason(ctx.stop_reason, outcome, disposition);
    turn_messages.endTurn(&ctx.updates, outcome, ctx.session.turn.cancel_flag.load(.seq_cst));
}

const unfinishedToolCallText = turn_messages.unfinishedToolCallText;

test "a tool call a finished turn left open reads as the turn's outcome" {
    try std.testing.expectEqualStrings("Tool completion was not reported", unfinishedToolCallText(.completed, false));
    try std.testing.expectEqualStrings("Cancelled", unfinishedToolCallText(.interrupted, false));
    try std.testing.expectEqualStrings("Tool failed", unfinishedToolCallText(.failed, false));
    try std.testing.expectEqualStrings("Tool state preserved for recovery", unfinishedToolCallText(.paused, false));
    try std.testing.expectEqualStrings("Cancelled", unfinishedToolCallText(.failed, true));
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.host.cfg.context_registry.appendDefaultTransient(.{
        .workspace_root = ctx.session.workspace_root,
        .access_scope = ctx.session.workspace.access.scope(ctx.session.workspace_root),
        .interactive = false,
        // The mode now, as the TUI's note reads it (`src/core/app/app_agent_runtime.zig`), so a
        // change made during the turn shows in the next request.
        .permission_mode = acpSnapshotRootPermissionMode(raw_ctx),
        .model = model,
        // ACP's turns have no id here, so its list is read afresh at each
        // step; its reports never join a turn, so a change shows at once.
        .subagents = if (ctx.host.cfg.allowsNativeTools())
            if (ctx.session.subagent_host) |team_host| try team_host.teamNote(arena, 0) else null
        else
            null,
    }, arena, messages);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.host.cfg.context_registry.appendDefaultStatic(.{
        .project_context = ctx.modelVisibleProjectContext(),
    }, arena, messages);
    // The toolbox menu lists the MCP servers (toolbox_mcp_servers), so there
    // is no MCP block here.
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.snapshotMcpDefinition(try ctx.toolContext(arena), arena, name, known);
}

fn resolveUnselectedMcpTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.resolveUnselectedMcpTool(try ctx.toolContext(arena), arena, name);
}

fn validateToolCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationResult {
    const texts = try validateToolCallTexts(raw_ctx, arena, call);
    if (texts.display_output) |d| arena.free(d);
    return texts.result;
}

fn validateToolCallTexts(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const mode = server.liveSessionModeId(ctx.host, ctx.session);
    if (try ctx.host.cfg.mode_registry.toolPolicyDeniedJson(arena, activeToolSet(ctx.session), mode, call.name)) |reason| {
        return .{ .result = .{ .failure = reason } };
    }
    return tool_runtime.validateToolCallTexts(try ctx.toolContext(arena), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.checkToolAvailability(try ctx.toolContext(arena), arena, call);
}

fn grantsForAdmission(
    arena: Allocator,
    local_grants: []const PermissionGrant,
    session_grants: []const PermissionGrant,
    live_authority: ?agent_runtime.LiveToolAuthority,
) ![]const PermissionGrant {
    return if (live_authority == null)
        try tool_admission.appendGrants(arena, local_grants, session_grants)
    else
        local_grants;
}

fn requestPreparedFileMutationPermissionOutcomeForRuntime(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(arena), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    const merged_grants = try grantsForAdmission(arena, local_grants, tool_ctx.permission_grants, live_authority);
    const admission = tool_ctx.admissionInputWithLiveAuthority(live_authority);
    return tool_admission.requestPreparedFileMutationPermissionOutcome(
        admission,
        arena,
        call,
        prepared,
        permission_mode,
        merged_grants,
    );
}

fn requestToolPermissionOutcome(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(arena), advertised_dynamic_tool_names);
    const merged_grants = try tool_admission.appendGrants(arena, local_grants, tool_ctx.permission_grants);
    return tool_admission.requestPermissionOutcome(
        tool_ctx.admissionInput(),
        arena,
        call,
        permission_mode,
        merged_grants,
    );
}

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(arena), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    const merged_grants = try grantsForAdmission(arena, local_grants, tool_ctx.permission_grants, live_authority);
    const admission = tool_ctx.admissionInputWithLiveAuthority(live_authority);
    return if (revalidation) |request| switch (request) {
        .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
            admission,
            arena,
            call,
            permission_mode,
            merged_grants,
            action.authority,
            action.human_approval,
        ),
    } else tool_admission.requestPermissionOutcome(
        admission,
        arena,
        call,
        permission_mode,
        merged_grants,
    );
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

const subagentCardAgent = turn_messages.subagentCardAgent;

fn requestAcpPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    var validated_arguments: std.Io.Writer.Allocating = .init(alloc);
    defer validated_arguments.deinit();
    try writeValidatedToolArguments(alloc, &validated_arguments.writer, call.arguments_json);

    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // The libfx WebAssembly core cannot wait for a client's answer mid-turn,
    // so the host answers through the import instead.
    if (comptime host_target.is_wasm) {
        if (ctx.host.cfg.minimalKernel()) return askJsHostPermission(ctx, alloc, request, call, validated_arguments.written());
    }
    prompt_test_controls.pauseBeforePermissionInsert();
    // A cancel answers only the questions already pending, so none is asked after it.
    if (ctx.session.turn.cancel_flag.load(.seq_cst)) return error.Cancelled;
    const question = server.beginPermissionQuestion(ctx.session) orelse {
        if (ctx.session.turn.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (!server.noClientCanAnswer(ctx.session)) return error.PermissionRequestAlreadyPending;
        debug_trace.logf("acp", "event=permission_denied reason=client_input_ended tool={s}", .{call.name});
        return permission_request.OwnedPermissionResponse.init(alloc, .deny, null);
    };
    errdefer {
        server.cancelPermissionQuestion(ctx.session, question);
        _ = server.awaitPermissionQuestion(ctx.session, question);
    }

    var pending_arena = std.heap.ArenaAllocator.init(alloc);
    defer pending_arena.deinit();
    // A card the call already has (a shell call's, for `fx mcp call`) is
    // finished by that call's own transport; a card this check creates is
    // finished here, with the answer.
    const had_card = ctx.updates.hasPublishedToolCall(call.id);
    const for_subagent = subagentCardAgent(call.id) != null;
    // A card that reached no client still leaves the question to ask: its write then finds no
    // client, and the question is denied, as for a client that left.
    const tool_call_id = ctx.sendToolCallPending(pending_arena.allocator(), call) catch |err| switch (err) {
        error.BrokenPipe => call.id,
        else => return err,
    };

    const sender_params = try permissionQuestionParams(alloc, ctx, request, call, tool_call_id, validated_arguments.written(), true);
    defer alloc.free(sender_params);
    const other_params = try permissionQuestionParams(alloc, ctx, request, call, tool_call_id, validated_arguments.written(), false);
    defer alloc.free(other_params);
    try server.writePermissionQuestion(ctx.session, question, alloc, sender_params, other_params);

    const decision = server.awaitPermissionQuestion(ctx.session, question);
    if (for_subagent and !had_card) {
        switch (decision) {
            // A failed update costs only the card's status: the answer is
            // already decided, and the child reads it either way.
            .once, .always => ctx.updates.sendToolCallCompletedWithCommandResult(tool_call_id, "The parent's check allowed this call.", null) catch |err|
                debug_trace.logf("acp", "approval check card not finished call_id={s} err={s}", .{ tool_call_id, @errorName(err) }),
            else => ctx.updates.sendToolCallError(tool_call_id, "The parent's check refused this call.") catch |err|
                debug_trace.logf("acp", "approval check card not failed call_id={s} err={s}", .{ tool_call_id, @errorName(err) }),
        }
    }
    return permission_request.OwnedPermissionResponse.init(alloc, decision, null);
}

/// The libfx WebAssembly core's permission question: the card is sent, and the host's
/// answer decides. Nothing is written to a client and nothing waits for one. Any answer
/// the host does not give, or that does not parse, refuses the call.
fn askJsHostPermission(
    ctx: *AcpContext,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    arguments_json: []const u8,
) !permission_request.OwnedPermissionResponse {
    if (ctx.session.turn.cancel_flag.load(.seq_cst)) return error.Cancelled;
    var pending_arena = std.heap.ArenaAllocator.init(alloc);
    defer pending_arena.deinit();
    const tool_call_id = ctx.sendToolCallPending(pending_arena.allocator(), call) catch |err| switch (err) {
        error.BrokenPipe => call.id,
        else => return err,
    };
    const params = try permissionQuestionParams(alloc, ctx, request, call, tool_call_id, arguments_json, true);
    defer alloc.free(params);
    const answer = try js_host_permission.ask(alloc, params);
    defer if (answer) |bytes| alloc.free(bytes);
    const decision: types.ToolPermissionDecision = if (answer) |bytes| decided: {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch break :decided .deny;
        defer parsed.deinit();
        break :decided server.parsePermissionDecision(parsed.value) orelse .deny;
    } else .deny;
    return permission_request.OwnedPermissionResponse.init(alloc, decision, null);
}

/// The `session/request_permission` params for one client of a permission question. Only the client that
/// sent the prompt is offered "allow for this session" (`offers_always`).
fn permissionQuestionParams(
    alloc: Allocator,
    ctx: *AcpContext,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    tool_call_id: []const u8,
    arguments_json: []const u8,
    offers_always: bool,
) ![]u8 {
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(ctx.session_id, &params.writer);
    try params.writer.writeAll(",\"toolCall\":{\"toolCallId\":");
    try jsonrpc.writeJsonStr(tool_call_id, &params.writer);
    try params.writer.writeAll(",\"name\":");
    try jsonrpc.writeJsonStr(acpToolName(call.name), &params.writer);
    try params.writer.writeAll(",\"title\":");
    try jsonrpc.writeJsonStr(request.label, &params.writer);
    try params.writer.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(mapToolKind(call.name).jsonString(), &params.writer);
    try params.writer.writeAll(",\"status\":\"pending\",\"rawInput\":");
    try params.writer.writeAll(arguments_json);
    // An edit shows the change it asks to make, and a text says why fx asks,
    // such as a safety review that gave no decision.
    const change_diff: ?acp_types.ToolDiff = change: {
        const file = request.file orelse break :change null;
        const change = file.change orelse break :change null;
        break :change fittingDiff(tool_call_id, .{
            .path = change.path,
            .old_text = change.old_text,
            .new_text = change.new_text,
        });
    };
    if (change_diff != null or request.explanation != null) {
        try params.writer.writeAll(",\"content\":[");
        if (change_diff) |diff| try acp_types.writeDiffContent(&params.writer, diff);
        if (request.explanation) |explanation| {
            if (change_diff != null) try params.writer.writeByte(',');
            try params.writer.writeAll("{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
            try jsonrpc.writeJsonStr(explanation, &params.writer);
            try params.writer.writeAll("}}");
        }
        try params.writer.writeByte(']');
    }
    try params.writer.writeAll("},\"options\":[");
    try writePermissionOption(&params.writer, "allow_once", "Allow once", "allow_once");
    try params.writer.writeByte(',');
    if (offers_always) {
        try writePermissionOption(&params.writer, "allow_always", "Allow for this session", "allow_always");
        try params.writer.writeByte(',');
    }
    try writePermissionOption(&params.writer, "reject_once", "Reject", "reject_once");
    try params.writer.writeAll("]}");
    return alloc.dupe(u8, params.writer.buffered());
}

fn writeValidatedToolArguments(alloc: Allocator, writer: *std.Io.Writer, arguments_json: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch
        return error.InvalidToolArgumentsJson;
    defer parsed.deinit();
    if (jsonrpc.exceedsValueDepth(parsed.value)) return error.InvalidToolArgumentsJson;
    try jsonrpc.writeJsonValue(parsed.value, writer);
}

fn writePermissionOption(
    writer: *std.Io.Writer,
    option_id: []const u8,
    name: []const u8,
    kind: []const u8,
) !void {
    try writer.writeAll("{\"optionId\":");
    try jsonrpc.writeJsonStr(option_id, writer);
    try writer.writeAll(",\"name\":");
    try jsonrpc.writeJsonStr(name, writer);
    try writer.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(kind, writer);
    try writer.writeByte('}');
}

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, mcp_tool_available: bool) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = mcp_tool_available,
        .command_placement = call.command_placement,
    });
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // A wait, or a status that names no agent, concerns every subagent this
    // session runs, so its row names them as its host lists them now, as the
    // TUI's does: `waiting for reviewer, builder`.
    if (try tool_presentation.subagentRoster(call)) |roster| {
        const subagent_host = ctx.session.subagent_host orelse return null;
        return subagent_host.rosterNames(arena, roster == .working) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                debug_trace.logf("subagent", "roster unavailable for row call_id={s} err={s}", .{ call.id, @errorName(err) });
                break :blk null;
            },
        };
    }
    const main_record = server.holdMain(ctx.session);
    defer main_record.drop();
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        ctx.toolRegistry(),
        ctx.session.workspace_root,
        &main_record.terminal_client,
        &ctx.host.managed_executions,
        call,
    );
}

/// Where a shell call runs: on this machine, in the remote sandbox, or in an
/// isolated one. The card's title and the rows name a run that is not local.
fn resolveCommandPlacement(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = try ctx.toolContext(arena);
    return tool_admission.runCommandPlacement(tool_ctx.admissionInput(), arena, call);
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, mcp_tool_available: bool) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .completed)) |line| return line;
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = mcp_tool_available,
        .command_placement = call.command_placement,
    });
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, mcp_tool_available: bool) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .{ .stopped = label })) |line| return line;
    const action = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = mcp_tool_available,
        .command_placement = call.command_placement,
    });
    return arena.print("{s}: {s}", .{ label, action });
}

/// Core's question for a card's facts: the same test the describe hooks word an MCP row by.
fn dynamicToolAvailableHook(raw_ctx: *anyopaque, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return lifecycleDynamicMcpToolAvailable(ctx, name, advertised_dynamic_tool_names);
}

fn lifecycleDynamicMcpToolAvailable(ctx: *AcpContext, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    if (comptime host_target.is_wasm) return false;
    if (ctx.mcpHost()) |h| {
        const capabilities = h.catalog.runtimeCapabilities();
        return dynamicMcpToolAvailable(ctx.toolRegistry(), name, advertised_dynamic_tool_names, capabilities.context, capabilities.has_tool, .unrestricted);
    }
    return false;
}

fn dynamicMcpToolAvailable(registry: tool_dispatch.Registry, name: []const u8, advertised_dynamic_tool_names: []const []const u8, mcp_ctx: ?*anyopaque, has_tool: ?McpHasToolFn, access: tool_mcp_runtime.Access) bool {
    if (!tool_presentation.isAdvertisedDynamicMcpName(registry, name, advertised_dynamic_tool_names)) return false;
    const raw_ctx = mcp_ctx orelse return false;
    const has = has_tool orelse return false;
    return has(raw_ctx, name, access);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) !tool_admission.PermissionTarget {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        try ctx.toolContext(arena),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetAnswer(try tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call));
}

/// The id a client knows the call by (`turn_messages.announcedCallId`),
/// after fx acp keeps a new card's MCP identity.
fn pendingToolCallId(ctx: *AcpContext, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    if (ctx.cardIsNew(call.id)) try ctx.rememberCardIdentity(arena, call);
    return turn_messages.announcedCallId(&ctx.updates, ctx.messageHost(), arena, call);
}

fn executeToolCall(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));

    const acp_id = try pendingToolCallId(ctx, request.call_allocator, request.call);
    ctx.updates.sendToolCallProgressText(acp_id, null) catch {};

    // The call's own copy of the session's grants lives in this arena, which
    // frees it on every path: success, error, and cancel.
    var tool_grants = std.heap.ArenaAllocator.init(ctx.alloc);
    defer tool_grants.deinit();
    var tool_ctx = try ctx.toolContext(tool_grants.allocator());
    var elicitation_responder = AcpElicitationResponderContext{
        .acp = ctx,
        .tool_call_id = acp_id,
        .operation_cancel_flag = tool_ctx.cancel_flag,
    };
    defer elicitation_responder.deinit();
    // WASM runs no MCP servers (allow_acp_mcp is false) and no remote setup (A4), so nothing asks it.
    if (comptime !host_target.is_wasm) tool_ctx.mcp_input_responder = elicitation_responder.responder();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    var progress_ctx = AcpWebSearchProgressContext{ .ctx = ctx, .tool_call_id = acp_id };
    var fetch_progress_ctx = AcpWebFetchProgressContext{ .ctx = ctx, .tool_call_id = acp_id };
    tool_ctx.web_search_progress_ctx = @ptrCast(&progress_ctx);
    tool_ctx.on_web_search_progress = onWebSearchProgress;
    tool_ctx.web_fetch_progress_ctx = @ptrCast(&fetch_progress_ctx);
    tool_ctx.on_web_fetch_progress = onWebFetchProgress;
    var execution_request = request;
    execution_request.session_grants = try grantsForAdmission(
        tool_grants.allocator(),
        request.session_grants,
        tool_ctx.permission_grants,
        request.live_authority,
    );
    tool_ctx.session_grants = execution_request.session_grants;
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    const result = (if (comptime host_target.is_wasm)
        tool_runtime.executeHostToolCallAuthorized(tool_ctx, execution_request)
    else
        tool_runtime.executeToolCallAuthorized(tool_ctx, execution_request)) catch |err| {
        const err_text = try formatToolExecutionError(
            raw_ctx,
            request.result_allocator,
            request.call.name,
            err,
        );
        sendAuthorizedToolCallError(ctx, request, acp_id, err, err_text);
        return err;
    };

    return completeAuthorizedToolCallTransport(ctx, request, acp_id, result);
}

fn sendAuthorizedToolCallError(
    ctx: *AcpContext,
    _: agent_runtime.ToolExecutionRequest,
    acp_id: []const u8,
    _: anyerror,
    err_text: []const u8,
) void {
    ctx.updates.sendToolCallError(acp_id, err_text) catch {};
}

fn completeAuthorizedToolCallTransport(
    ctx: *AcpContext,
    request: agent_runtime.ToolExecutionRequest,
    acp_id: []const u8,
    result: ToolExecutionResult,
) ToolExecutionResult {
    return completeToolCallTransport(ctx, request.call, acp_id, result);
}

/// Records a finished call's result in a journaled libfx session, so a
/// crash before the next progress answers it with what the model sees,
/// its images too, instead of with "may have partly run". Nothing waits for
/// it. A cancelled call did not finish and stays unanswered.
fn recordJournalToolResult(ctx: *AcpContext, call: ToolCall, result: ToolExecutionResult) void {
    if (result.cancelled) return;
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    journal.recordToolResult(ctx.alloc, session.session_id, .{
        .id = call.id,
        .name = call.name,
        .failed = result.status == .failure,
        .output = result.model_output,
        .images = if (result.tool_result_memory) |memory| memory.tool_images else &.{},
    }) catch |err| {
        debug_trace.logf("session", "event=libfx_journal_tool_result_dropped call={s} err={s} answered_by=next_progress", .{ call.id, @errorName(err) });
    };
}

fn completeToolCallTransport(
    ctx: *AcpContext,
    call: ToolCall,
    acp_id: []const u8,
    result: ToolExecutionResult,
) ToolExecutionResult {
    recordJournalToolResult(ctx, call, result);
    return ctx.updates.completeToolCall(call, acp_id, result);
}

const fittingDiff = turn_messages.fittingDiff;

/// Keeps the committed file's diff for the call's completed update, which
/// fx sends right after (`publishDeferredToolCompletion`). A handoff with no
/// full view has no new text, so its call keeps only its text.
fn publishCommittedFileHandoff(
    raw_ctx: *anyopaque,
    handoff: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const view = handoff.full_view orelse return .{ .diff = .skipped, .tracker = .skipped };
    if (!turn_messages.keepCommittedDiff(&ctx.updates, view.lifecycle_id.call_id, .{
        .path = handoff.tracker.raw_path,
        .old_text = handoff.tracker.previous_content,
        .new_text = view.after_content,
    }, handoff.display_source_path)) return .{ .diff = .skipped, .tracker = .skipped };
    return .{ .diff = .published, .tracker = .skipped };
}

fn publishDeferredToolCompletion(
    raw_ctx: *anyopaque,
    completion: agent_runtime.DeferredToolCompletion,
) agent_runtime.TransportPublicationOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return turn_messages.publishDeferredCompletion(&ctx.updates, completion);
}

const AcpWebSearchProgressContext = struct {
    ctx: *AcpContext,
    tool_call_id: []const u8,
};

const AcpWebFetchProgressContext = struct {
    ctx: *AcpContext,
    tool_call_id: []const u8,
};

fn onWebSearchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebSearchProgress) void {
    const progress_ctx: *AcpWebSearchProgressContext = @ptrCast(@alignCast(raw_ctx));
    progress_ctx.ctx.updates.sendWebSearchProgress(progress_ctx.tool_call_id, progress) catch {};
}

fn onWebFetchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebFetchProgress) void {
    const progress_ctx: *AcpWebFetchProgressContext = @ptrCast(@alignCast(raw_ctx));
    progress_ctx.ctx.updates.sendWebFetchProgress(progress_ctx.tool_call_id, progress) catch {};
}

fn recordToolCallRejected(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    try recordUnrunCall(raw_ctx, arena, .rejected, call, model_output, display_output, command_result_json);
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    try recordUnrunCall(raw_ctx, arena, .failed, call, model_output, display_output, command_result_json);
}

/// A call that never ran: its card's failed update (`turn_messages.finishUnrunCall`). A call
/// named like a provider search is finished from the terminal lifecycle event, under the id it
/// streamed with, before a rejection's hook runs.
fn recordUnrunCall(
    raw_ctx: *anyopaque,
    arena: Allocator,
    how: turn_messages.UnrunCall,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (how == .rejected) {
        if (ctx.updates.finalUpdateSent(call.id)) return;
        if (call.provisional_id) |provisional_id| {
            if (ctx.updates.finalUpdateSent(provisional_id)) return;
        }
    }
    if (ctx.cardIsNew(call.id)) try ctx.rememberCardIdentity(arena, call);
    try turn_messages.finishUnrunCall(&ctx.updates, ctx.messageHost(), arena, how, call, model_output, display_output, command_result_json);
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // A compaction summary is not a save of the running turn, so its copy stays.
    // The switch has no default: a new history variant needs its own answer here.
    const saves_running_turn = switch (turn) {
        .compacted_summary => false,
        .assistant, .interrupted => true,
    };
    try persistAcpHistoryTurn(
        ctx.alloc,
        ctx.session,
        turn,
        ctx.current_prompt_input,
        ctx.host.alloc,
        saves_running_turn,
    );
    if (saves_running_turn) ctx.history_committed = true;
}

/// `AgentRuntimeDeps.append_turn_piece` on v2: the pieces finished so far,
/// and the tool calls about to run, reach the log before the next request.
/// A failed write only defers them to the turn's commit.
fn appendTurnPiece(raw_ctx: *anyopaque, progress: agent_runtime.TurnProgress) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    v2.appendProgressWithRecord(progress.user, progress.execution, progress.saved_execution, .{ .calls = progress.running_calls, .assistant = progress.running_assistant }, progress.recovery_record) catch |err| {
        debug_trace.logf("session", "event=sessions_v2_stream_failed session={s} err={s} deferred=commit", .{ v2.id(), @errorName(err) });
    };
}

/// `AgentRuntimeDeps.save_recovery_record` on v2: writes or clears the
/// recovery module's record on the open turn, so a request that a crash
/// stopped resumes where it was (`tests/tla/recovery/Resume.tla`).
fn saveRecoveryRecord(raw_ctx: *anyopaque, record: types.RecoveryRecordWrite) !bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return false;
    return v2.saveRecovery(record);
}

/// `AgentRuntimeDeps.record_usage` on v2: each reply's usage reaches the
/// log as it arrives (D92).
fn recordUsage(raw_ctx: *anyopaque, usage: types.Usage) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    try v2.recordUsage(usage);
}

/// `AgentRuntimeDeps.save_route_recovery_status` on v2: a recovery status
/// reaches the session log as a `model_recovery` item.
fn saveRouteRecoveryStatus(raw_ctx: *anyopaque, status: route_recovery_status.RouteRecoveryStatus) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    try v2.saveModelRecovery(status);
}

/// Where a subagent's captures go: the store's home and the active
/// session's folder, while captures are on.
fn childCaptureTarget(session: *server.ActiveSessionState) ?turn_capture.Target {
    if (comptime !turn_capture.supported) return null;
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const state = main_record;
    if (!session.workspace_capture) return null;
    const store = server.sessionsStore(state.host) orelse return null;
    return .{ .home = store.home, .path = session.workspace_root };
}

/// What a workspace capture of `session` needs, or null when captures are
/// off or the session is not saved. A cancel that stops the turn ends a
/// capture early; a steer that cuts the reply short does not
/// (`SessionTurn.turn_cancel`).
fn workspaceCaptureContext(session: *server.ActiveSessionState) ?turn_capture.Context {
    const v2 = session.v2 orelse return null;
    const home = session.turn.capture_home orelse return null;
    return .{ .session = v2, .home = home, .path = session.workspace_root, .alloc = std.heap.c_allocator, .cancel = &session.turn.turn_cancel };
}

test "an ACP session's workspace captures watch its turn cancel, not the flag a steer sets" {
    var session = server.ActiveSessionState{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .max_tool_result_bytes = 0,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        // Only its address is taken.
        .v2 = @ptrFromInt(@alignOf(session_adapter.Session)),
        .turn = .{ .capture_home = "/tmp/home" },
    };
    session.client_writer = frame_writer.Writer.initCallback(&session, server.forwardToMain);
    const context = workspaceCaptureContext(&session).?;
    try std.testing.expectEqual(@as(?*const std.atomic.Value(bool), &session.turn.turn_cancel), context.cancel);
}

fn startWorkspaceCapture(raw_ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    if (step == .settle) return session.turn.turn_capture.settle();
    const context = workspaceCaptureContext(session) orelse return;
    switch (step) {
        .begin => session.turn.turn_capture.begin(context, fresh),
        .capture => session.turn.turn_capture.start(context, &session.session_write_mutex),
        .settle => unreachable,
    }
}

fn reachWorkspace(raw_ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    const context = workspaceCaptureContext(session) orelse return;
    session.turn.turn_capture.reach(context, dir, tool_name, &session.session_write_mutex);
}

/// `AgentRuntimeDeps.save_prompt_images` on v2: the prompt's images become
/// the session's blobs before its first request (D89). A failure leaves the
/// rest inline, with no path, as the adapter does for one image the store
/// refuses.
fn savePromptImages(raw_ctx: *anyopaque, alloc: std.mem.Allocator, images: []types.ImageAttachment) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    v2.savePromptImages(alloc, images) catch |err| {
        debug_trace.logf("session", "event=sessions_v2_prompt_images_inline session={s} err={s}", .{ v2.id(), @errorName(err) });
    };
}

/// `AgentRuntimeDeps.append_turn_piece` for a journaled libfx session. The
/// orchestrator calls it before any call in a batch runs: the calls reach the
/// journal first, and a batch with a call fx runs itself waits until the host
/// holds them, unless every such call runs ahead (see below). Finished pieces
/// travel in `turn_progress` instead.
fn appendJournalToolIntent(raw_ctx: *anyopaque, progress: agent_runtime.TurnProgress) !void {
    if (progress.running_calls.len == 0) return;
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    const registry = ctx.toolRegistry();
    const waits = for (progress.running_calls) |call| {
        const tool = registry.lookup(call.name) orelse continue;
        // A call the provider runs has no effect here to guard. A call to an
        // idempotent tool that does not write runs ahead of its intent: a
        // crash before the intent lands only makes the model ask again, and
        // running a lookup twice under a new execution id is harmless. Every
        // other call waits, so a call with effects is never unrecorded, and
        // an idempotent writer keeps the execution id its effect is keyed
        // on: only a stored intent reruns a call under the same id.
        if (tool.provider_executed or (tool.host_idempotent and tool.host_concurrent)) continue;
        break true;
    } else false;
    {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
        try journal.appendMarked(ctx.alloc, session.session_id, .{ .tool_intent = progress.running_calls }, waits);
    }
    if (waits) return flushJournal(session, ctx.alloc);
}

/// Waits until the host holds every journal event sent so far.
fn flushJournal(session: *server.ActiveSessionState, alloc: Allocator) !void {
    if (comptime host_target.is_wasm) return js_host_journal.flush();
    const session_id = session.session_id;
    // A cancel answers only the requests already pending, so none is sent after it.
    if (session.turn.cancel_flag.load(.seq_cst)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(session, .journal) catch
        return error.JournalFlushFailed) orelse
        return if (session.turn.cancel_flag.load(.seq_cst)) error.Cancelled else error.JournalFlushFailed;
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(session, outbound_id);
        if (server.awaitOutboundResponse(session, outbound_id, .journal)) |owned| {
            var abandoned = owned;
            abandoned.deinit(alloc);
        }
    };
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(session_id, &params.writer);
    try params.writer.writeByte('}');
    session.client_writer.writeRequest(alloc, .{ .integer = @intCast(outbound_id.id) }, sh_fx.method.journal_flush, params.written()) catch
        return error.JournalFlushFailed;
    var response = server.awaitOutboundResponse(session, outbound_id, .journal) orelse return error.JournalFlushFailed;
    awaiting = false;
    defer response.deinit(alloc);
    if (response.cancelled) return error.Cancelled;
    if (response.error_json != null or response.result_json == null) return error.JournalFlushFailed;
}

/// Records the libfx steers the ending turn accepted and never placed, as a
/// user cancel leaves them, as withdrawn. The model never saw them, so the
/// host may run them next. They are withdrawn before the turn's end, while
/// they still belong to it. The caller holds `session_write_mutex`.
/// `backing` owns the queued steering.
fn handBackUnplacedSteersLocked(alloc: Allocator, backing: Allocator, session: *server.ActiveSessionState, journal: *libfx_journal.Journal) !void {
    // Only a host that runs withdrawn inputs takes them out here. Otherwise they stay queued, and the
    // turn's end holds them for its next turn, as a plain session does.
    if (!journal.host_runs_withdrawn) return;
    const ids = try session.turn.steering.takeUnplacedInputs(backing, alloc);
    defer {
        for (ids) |id| alloc.free(id);
        if (ids.len > 0) alloc.free(ids);
    }
    for (ids) |id| try journal.append(alloc, session.session_id, .{ .input_withdrawn = id });
    if (ids.len > 0) debug_trace.logf("acp", "handed back unplaced libfx steers count={d}", .{ids.len});
}

fn copySessionGrants(
    alloc: Allocator,
    host: *server.Host,
    session: *const server.ActiveSessionState,
) Allocator.Error![]types.PermissionGrant {
    host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.subagent_authority_mutex.unlock(io_mod.getIo());
    return types.dupePermissionGrantSlice(alloc, session.session_grants);
}

const AcpUnansweredApprovalCheck = struct {
    ctx: *AcpContext,
    root_user_intent_context: []const u8,
    advertised_dynamic_tool_names: []const []const u8,

    fn check(raw: *anyopaque, arena: Allocator, agent: []const u8, call: ToolCall) anyerror!?[]const u8 {
        const self: *AcpUnansweredApprovalCheck = @ptrCast(@alignCast(raw));
        var tool_ctx = try self.ctx.toolContext(arena);
        tool_ctx.session_grants = tool_ctx.permission_grants;
        tool_ctx.advertised_dynamic_tool_names = self.advertised_dynamic_tool_names;
        tool_ctx.root_user_intent_context = self.root_user_intent_context;
        return tool_runtime.checkSubagentApprovalCall(tool_ctx, arena, agent, call);
    }
};

/// The prompt ends once its whole tree is quiet: each report
/// or message a subagent sends runs as the session's next turn, and a report
/// shows on the subagent call that sent the work. A turn
/// started this way is the child's, never the user's, so its root context
/// stays the user's own request. Returns the prompt's outcome when a turn
/// ends it early. Each turn's usage is added to `usage_total` when it ends.
fn runReportTurns(
    host: *server.Host,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    agent_config: agent_runtime.Config,
    base: worker_runtime.QueuedPrompt,
    usage_total: *types.Usage,
) !?TerminalOutcome {
    if (!host.cfg.allowsNativeTools()) return null;
    const tree = session.subagent_host orelse return null;
    const advertised_dynamic_tool_names = try alloc.alloc([]const u8, agent_config.initial_dynamic_tools.len);
    defer alloc.free(advertised_dynamic_tool_names);
    for (agent_config.initial_dynamic_tools, advertised_dynamic_tool_names) |tool, *name| {
        name.* = tool.name;
    }
    while (true) {
        switch (tree.awaitMailOrQuiet(&session.worker, &session.turn.cancel_flag)) {
            .quiet, .stopped => return null,
            .mail => {},
            // Main's turn left subagent approvals unanswered: ask the ACP
            // client directly (`tests/tla/subagent/ParentApproval.tla` `AskClient`).
            .approvals_unanswered => {
                var check = AcpUnansweredApprovalCheck{
                    .ctx = ctx,
                    .root_user_intent_context = base.root_user_intent_context,
                    .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
                };
                const resolved = tree.askUnansweredApprovals(&session.turn.cancel_flag, .{
                    .context = &check,
                    .check_fn = AcpUnansweredApprovalCheck.check,
                });
                if (resolved == 0) {
                    debug_trace.eventf("mailbox", "approvals_prompt_empty", .{}, "reason=nothing_answered", .{});
                    if (session.turn.cancel_flag.load(.seq_cst)) return null;
                    _ = session.worker.waitForPostOrNudgeTimeout(@TypeOf(tree.*).cancel_poll);
                }
                continue;
            },
        }
        const next = session.worker.takeQueuedPrompt(std.heap.c_allocator) orelse continue;
        defer worker_runtime.freeQueuedPrompt(std.heap.c_allocator, next);
        var answered = server.takeReportCall(session);
        defer if (answered) |*call| call.deinit(std.heap.c_allocator);
        const call_id = if (answered) |call| call.call_id else "";
        if (answered) |call| if (call.call_id.len > 0) {
            ctx.updates.sendReportUpdate(call.call_id, next.prompt) catch |err| {
                debug_trace.logf("acp", "report update not sent call_id={s} err={s}", .{ call.call_id, @errorName(err) });
            };
            // A hook client learns how the work ended, as it learned it began.
            if (ctx.observer) |observer| if (call.outcome) |outcome| observer.emit(.{ .delegation = .{
                .call_id = call.call_id,
                .child_id = call.child_id,
                .work_id = call.work_id,
                .phase = switch (outcome) {
                    .completed => .completed,
                    .cancelled => .cancelled,
                    .failed, .interrupted, .lost => .failed,
                },
            } });
        };
        if (session.journal) |*journal| {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            journal.barrier_next_progress = !journal.inputs_durable;
            journal.nameNextTurn(null);
        }
        if (session.v2) |v2| {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            try v2.beginTurn();
        }
        const history = try session.session_rt.snapshotHistory(alloc);
        defer types.freeHistoryTurnSlice(alloc, history);
        // The images the session holds, as the app's turns get them, so a
        // message to a subagent names their saved files on this turn too.
        const image_catalog = try session.session_rt.snapshotImageCatalog(alloc, &.{});
        defer types.freeImageAttachmentSlice(alloc, image_catalog);
        // The first turn's sign-in may have been refreshed since; send the
        // current one, as a turn the user starts does. A session that changed
        // provider during the turn holds another provider's sign-in, so the
        // turn keeps its own.
        var sign_in = try TurnSignIn.capture(alloc, host, session);
        defer sign_in.deinit(alloc);
        const report_grants = try copySessionGrants(alloc, host, session);
        defer types.freePermissionGrantSlice(alloc, report_grants);
        var job = base;
        if (sign_in.provider.eql(job.provider)) sign_in.apply(&job);
        job.grants = report_grants;
        job.turn_id = 0;
        job.prompt = next.prompt;
        job.author = next.author;
        job.delivery = .continuation;
        job.images = &.{};
        job.authorized_image_catalog = image_catalog;
        // The first turn's attachments have delivered their folders' rules.
        job.attached_files = .{};
        job.history = history;
        job.unversioned_history_count = session.session_rt.unversionedHistoryEnd();
        job.recovery_checkpoint = null;
        job.recovery_source_already_presented = false;
        debug_trace.eventf("mailbox", "acp_next_turn", .{}, "author={s} call_id={s}", .{ @tagName(next.author), call_id });
        const report_turn = agent_runtime.processAgentPrompt(&session.session_rt.agent, deps, null, .{
            .view = host.lifecycle_view,
            .scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
            .outcome_allocator = alloc,
            .user_hooks = session.hooksRuntime(),
            .trust_required = true,
            .libfx = host.cfg.minimalKernel(),
        }, agent_config, job);
        usage_total.add(session.session_rt.agent.turn_usage);
        report_turn catch |err| {
            if (yieldedTurnStop(err)) |stop| return stop;
            endJournalTurn(alloc, host.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={s} turn_err={s}", .{ @errorName(end_err), @errorName(err) });
            };
            if (err == error.NonInteractivePermissionRequired) {
                ctx.applyRefusalStopReason();
                dropRefusedV2Turn(host, session, ctx.stop_reason);
                return null;
            }
            if (refusesAfterContentFilter(err, ctx.content_filter_blocked, host.cfg.minimalKernel())) {
                ctx.refuseAfterContentFilter();
                dropRefusedV2Turn(host, session, ctx.stop_reason);
                return null;
            }
            if (err == error.Cancelled and session.turn.cancel_flag.load(.seq_cst)) return null;
            dropFailedV2Turn(host, session, err);
            return try promptExecutionFailure(err);
        };
        dropRefusedV2Turn(host, session, ctx.stop_reason);
        try endJournalTurn(alloc, host.alloc, session);
    }
}

/// Drops the v2 turn that a refused prompt left open, so the session never reads
/// it as interrupted (`tests/tla/acp/AcpStopReasons.tla` dropped_failure). Only
/// native `fx acp` does this. A libfx host ends its own turns, as it did before.
fn dropRefusedV2Turn(host: *server.Host, session: *server.ActiveSessionState, stop_reason: acp_types.StopReason) void {
    if (stop_reason != .refused or host.cfg.minimalKernel()) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    v2.dropOpenTurn("dropped_failure") catch |err| debug_trace.logf("session", "event=acp_refused_turn_drop_failed err={s}", .{@errorName(err)});
}

fn dropsFailedV2Turn(minimal_kernel: bool, err: anyerror) bool {
    return !minimal_kernel and !agent_runtime.sessionWriteFailure(err);
}

/// Drops the v2 turn that a prompt ended with a JSON-RPC error left open, so the
/// session never reads it as interrupted on reload. A failed session write is
/// left alone: the write that failed already said so, as the orchestrator does.
/// Native `fx acp` only, as `dropRefusedV2Turn`.
fn dropFailedV2Turn(host: *server.Host, session: *server.ActiveSessionState, err: anyerror) void {
    if (!dropsFailedV2Turn(host.cfg.minimalKernel(), err)) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    v2.dropOpenTurn("dropped_failure") catch |drop_err| debug_trace.logf("session", "event=acp_failed_turn_drop_failed err={s}", .{@errorName(drop_err)});
}

test "a failed ACP prompt drops its open turn only on native fx acp, never over a session write failure" {
    const Row = struct { minimal_kernel: bool, err: anyerror, drops: bool };
    const rows = [_]Row{
        .{ .minimal_kernel = true, .err = error.ModelError, .drops = false },
        .{ .minimal_kernel = true, .err = error.CheckpointWriteFailed, .drops = false },
        .{ .minimal_kernel = false, .err = error.CheckpointWriteFailed, .drops = false },
        .{ .minimal_kernel = false, .err = error.OutOfMemory, .drops = false },
        .{ .minimal_kernel = false, .err = error.ModelError, .drops = true },
        .{ .minimal_kernel = false, .err = error.AccessDenied, .drops = true },
    };
    for (rows) |row| try std.testing.expectEqual(row.drops, dropsFailedV2Turn(row.minimal_kernel, row.err));
}

/// Ends the v2 turn that a resume question nobody answered left open, as a
/// closed window ends it (`session_adapter.Session.endOpenTurnAsClosed`). The
/// agent loop saved the turn with the question's record before it asked, so
/// this process then finds the kept request as a new process finds it once its
/// reopen ends the turn (`tests/tla/recovery/Resume.tla` KeptAfterFailedQuestion).
fn endUnansweredResumeTurn(session: *server.ActiveSessionState) void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const v2 = session.v2 orelse return;
    v2.endOpenTurnAsClosed() catch |err| {
        debug_trace.logf("recovery", "resume question turn kept open err={s}", .{@errorName(err)});
        return;
    };
    debug_trace.logf("recovery", "resume question turn ended reason=closed kept=request", .{});
}

/// Ends a journaled turn in the libfx journal as it ended in the session. One
/// that failed left no history entry, so its progress is cleared: resuming is
/// for turns a stopped process left open. Inputs it took and never placed are
/// settled. `session_alloc` owns the journal's state. With no journal, this
/// ends nothing: native `fx acp` drops a refused turn in `dropRefusedV2Turn`
/// and a failed one in `dropFailedV2Turn`.
fn endJournalTurn(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    try handBackUnplacedSteersLocked(alloc, session_alloc, session, journal);
    if (journal.progress_open) {
        debug_trace.logf("session", "event=libfx_journal_turn_closed reason=ended_without_commit", .{});
        try journal.clearProgress(alloc, session.session_id);
    }
    try journal.endUnplaced(alloc, session_alloc, session.session_id);
    if (journal.takeCancelledProgress()) |checkpoint| {
        var unused = checkpoint;
        unused.deinit(session_alloc);
    }
}

/// Commits the turn whose barrier a cancel interrupted as interrupted, from
/// the progress that barrier held, to the session and its journal. A turn
/// with finished steps was already committed on its way out.
fn commitCancelledJournalTurn(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState, prompt_input: *ParsedPromptInput) !void {
    var cancelled = cancelled: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return;
        var checkpoint = journal.takeCancelledProgress() orelse return;
        if (!journal.progress_open) {
            checkpoint.deinit(session_alloc);
            return;
        }
        break :cancelled checkpoint;
    };
    defer cancelled.deinit(session_alloc);
    // The cancelled turn is the running turn, so its save commits the copy's updates.
    try persistAcpHistoryTurn(alloc, session, cancelled.interruptedTurn(), prompt_input, session_alloc, true);
}

fn sessionChildCapability(session: *server.ActiveSessionState) ?*session_child_store.SessionChildCapability {
    const v2 = session.v2 orelse return null;
    return v2.childCapability() catch null;
}

/// With `FX_TEST_ACP_COMMIT_FAIL=<n>`, the first n turn commits of a saved
/// session in the process fail as a full disk fails them
/// (`tests/e2e/acp.test.ts`, "ACP continueRecovery whose save fails keeps the
/// stopped turn for the next prompt"). Only tests set it, so the libfx
/// artifacts leave it out.
var test_commit_failures = std.atomic.Value(u32).init(0);

fn testCommitFails() bool {
    if (comptime !server.has_v2_session_store or @import("build_options").libfx) return false;
    const raw = io_mod.getenv("FX_TEST_ACP_COMMIT_FAIL") orelse return false;
    const limit = std.fmt.parseInt(u32, raw, 10) catch return false;
    return test_commit_failures.fetchAdd(1, .seq_cst) < limit;
}

/// `hand_back_alloc`, set when the running turn ends, owns its queued
/// steering, which is handed back first.
///
/// `releases_copy` is set when this save commits the running turn. The turn's
/// running copy is then freed inside the same `session_write_mutex` hold, right
/// after the commit, so a join (C3) that takes `session_write_mutex` before it
/// reads the log and the copy never sees the turn in both. A save that is not
/// the running turn's, such as a compaction summary or an earlier turn, leaves
/// the copy alone.
fn persistAcpHistoryTurn(
    alloc: Allocator,
    session: *server.ActiveSessionState,
    turn: HistoryTurn,
    current_prompt_input: ?*ParsedPromptInput,
    hand_back_alloc: ?Allocator,
    releases_copy: bool,
) !void {
    // The repository as the turn left it, captured before the write lock.
    // An earlier turn committed as the next prompt starts still holds its
    // own token: the next turn's starts later (D98).
    if (comptime turn_capture.supported) {
        if (workspaceCaptureContext(session)) |context| _ = session.turn.turn_capture.end(context, &session.session_write_mutex);
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    var prepared = try session.session_rt.prepareHistoryEntry(alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(alloc, prepared);
    if (session.journal) |*journal| {
        // The running turn's own end hands back its unplaced steers; ending
        // an earlier turn for a new prompt does not.
        if (hand_back_alloc) |backing| try handBackUnplacedSteersLocked(alloc, backing, session, journal);
        try journal.append(alloc, session.session_id, .{ .turn_committed = prepared });
    }
    if (comptime host_target.is_wasm) {
        session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        if (releases_copy) server.releaseRunningCopy(session, .turn_saved);
        prepared_owned = false;
        if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
        try keepImageWindow(alloc, session);
        if (session.wasm_state != null) try sessions.commitWasmSessionLocked(alloc, session);
        return;
    }
    if (session.v2) |v2| {
        if (testCommitFails()) return error.NoSpaceLeft;
        try v2.prepareTurn(&prepared);
        const capture_token = session.turn.turn_capture.token();
        const committed = if (capture_token) |token|
            v2.commitTurnWithCaptures(prepared, session.session_rt.languageSnapshot(), token)
        else
            v2.commitTurn(prepared, session.session_rt.languageSnapshot());
        committed catch |err| {
            // A failed write may still have reached the log: keep its images.
            if (session_adapter.writeMayHaveLanded(err)) if (current_prompt_input) |input| input.retainImageSnapshots();
            return err;
        };
        // The log holds the turn now, so the copy goes in this same hold.
        if (releases_copy) server.releaseRunningCopy(session, .turn_saved);
        session.turn.turn_capture.committed(capture_token);
        session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        prepared_owned = false;
        if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
        return;
    }
    // No saved store: the turn lives in memory, within its image window.
    session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
    if (releases_copy) server.releaseRunningCopy(session, .turn_saved);
    prepared_owned = false;
    if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
    try keepImageWindow(alloc, session);
}

/// Keeps a libfx session within its image window once a turn enters its
/// history (owned by `alloc`): its images are the newest, and older ones past
/// the window give up their bytes. A turn that fails before it is recorded
/// drops nothing, so a reopen keeps the same images.
fn keepImageWindow(alloc: Allocator, session: *server.ActiveSessionState) Allocator.Error!void {
    const journal = if (session.journal) |*value| value else return;
    try journal.dropOutsideWindow(alloc, alloc, session.session_rt.agent.history.items);
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, session.session_rt.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(session.session_rt.agent.history.items) });
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurnSlice(ctx.alloc, prepared);
    if (session.v2) |v2| {
        v2.commitCompaction(summary, active_prefix != null, retained_from) catch |err| {
            if (session_adapter.writeMayHaveLanded(err) and active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
            return err;
        };
        if (active_prefix != null) {
            if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        }
    }
    if (comptime host_target.is_wasm) {
        if (session.wasm_state) |*base| {
            var next = try base.dupe(ctx.alloc);
            var next_owned = true;
            defer if (next_owned) next.deinit(ctx.alloc);
            const history = try session_runtime.snapshotOwnedContextHistory(ctx.alloc, prepared, 0, 0);
            types.freeHistoryTurnSlice(ctx.alloc, next.history);
            next.history = history;
            const permission_state = try session.session_rt.snapshotPermissionState(ctx.alloc);
            next.permission_state.deinit(ctx.alloc);
            next.permission_state = permission_state;
            next.context_history_start = 0;
            next.conversation_language = session.session_rt.languageSnapshot();
            next.updated_at_ms = io_mod.milliTimestamp();
            // The session's saved settings, not this turn's: on WASM the turn
            // runs on the request thread, so no session/set_config_option
            // runs during it.
            const model = try ctx.alloc.dupe(u8, session.model);
            ctx.alloc.free(next.preferences.model);
            next.preferences.model = model;
            next.preferences.provider = session.provider;
            next.preferences.effort = session.effort;
            next.preferences.fast_mode = session.fast_mode;
            next.preferences.ultrafast_mode = session.ultrafast_mode;
            const revision = try @import("../libfx/session/session.zig").js_host_session_store.commit(ctx.alloc, next, session.wasm_revision);
            if (session.wasm_revision) |old| ctx.alloc.free(old);
            base.deinit(ctx.alloc);
            session.wasm_state = next;
            session.wasm_revision = revision;
            next_owned = false;
            if (active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
        }
    }
    if (session.journal) |*journal| try journal.append(ctx.alloc, session.session_id, .{ .history_replaced = prepared });
    session.session_rt.commitCompactedHistory(ctx.alloc, prepared);
    prepared_owned = false;
}

/// `recovery_checkpoint.set` for a journaled libfx session: the open turn
/// so far reaches the host before each model request.
/// The first progress of a turn is a barrier: it holds the prompt, or a
/// resumed turn's answers for calls a crash left running.
///
/// When the host gave the turn a time to stop at and it has passed, the
/// progress before a model request is where the turn yields: the journal
/// records the yield, the host stores both, and the request never goes out.
fn setJournalProgress(raw_ctx: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    var yields = false;
    const stop_requested = hostAskedToYield(session);
    const barrier = barrier: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
        // The model this turn runs on, which a session/set_config_option
        // during the turn doesn't change.
        try journal.appendProgress(ctx.alloc, ctx.host.alloc, session.session_id, checkpoint, ctx.turn.model);
        // Only the progress right before a request can yield; a compaction
        // or a paused retry finishes where it is.
        const kind: libfx_journal.QuiesceKind = if (!checkpoint.outstanding_reservation)
            .other
        else if (checkpoint.cause == .compaction_prepared)
            .compaction
        else
            .request;
        if (journal.yieldsAt(io_mod.milliTimestamp(), kind, stop_requested)) {
            try journal.appendMarked(ctx.alloc, session.session_id, .turn_yielded, true);
            yields = true;
        }
        const barrier = journal.barrier_next_progress or yields;
        journal.barrier_next_progress = false;
        break :barrier barrier;
    };
    if (barrier) flushJournal(session, ctx.alloc) catch |err| {
        // The turn commits from this progress as interrupted.
        if (err == error.Cancelled) try keepCancelledProgress(ctx.host.alloc, session, checkpoint);
        return err;
    };
    if (!yields) return;
    {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
        try journal.keepYielded(ctx.host.alloc, checkpoint);
    }
    debug_trace.logf("session", "event=libfx_journal_turn_yielded session={s} requested={s}", .{ session.session_id, if (stop_requested) "host" else "deadline" });
    return error.TurnYielded;
}

/// Whether the host asked the running turn to stop at its next safe point: a
/// web host through its import, since the web core reads no ACP message while a
/// prompt runs, and a native host through `_sh.fx/session/yield`.
fn hostAskedToYield(session: *const server.ActiveSessionState) bool {
    if (comptime host_target.is_wasm) return js_host_steering.yieldRequested();
    return session.turn.yield_requested.load(.seq_cst);
}

fn keepCancelledProgress(session_alloc: Allocator, session: *server.ActiveSessionState, checkpoint: session_codec.RecoveryCheckpoint) !void {
    var owned = try checkpoint.dupe(session_alloc);
    errdefer owned.deinit(session_alloc);
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
    if (journal.cancelled_progress) |*old| old.deinit(session_alloc);
    journal.cancelled_progress = owned;
}

fn clearJournalProgress(raw_ctx: *anyopaque) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.session;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
    // The turn ends here, cancelled or stopped: the steers it never placed
    // are withdrawn while they still belong to it, before the clear ends it.
    try handBackUnplacedSteersLocked(ctx.alloc, ctx.host.alloc, session, journal);
    try journal.clearProgress(ctx.alloc, session.session_id);
}

/// Stores grants on the active ACP session without persisting them.
fn retainAcpGrant(raw_ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.host.subagent_authority_mutex.unlock(io_mod.getIo());
    const session = ctx.session;
    try session.retainGrant(ctx.alloc, tool_name, target_path, shell_epoch);
}

/// Takes the event on success; on an error its sender still owns it.
/// fx acp's one sink for the agent loop's events, each lent for the call
/// (`turn_messages.emit`). A lifecycle event that announces a call's card
/// first keeps an MCP call's identity in the session's record.
fn emitEvent(raw_ctx: *anyopaque, event: agent_runtime.TurnEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (lifecycleCardCall(event)) |call| {
        if (ctx.cardIsNew(call.id)) {
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer arena_state.deinit();
            try ctx.rememberCardIdentity(arena_state.allocator(), call);
        }
    }
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), event);
}

fn lifecycleCardCall(event: agent_runtime.TurnEvent) ?ToolCall {
    const worker = switch (event) {
        .worker => |value| value,
        else => return null,
    };
    const lifecycle = switch (worker) {
        .tool_lifecycle => |value| value,
        else => return null,
    };
    return turn_messages.lifecycleCardCall(lifecycle);
}

fn pushWorkerEvent(raw_ctx: *anyopaque, event: worker_runtime.WorkerEvent) !void {
    return emitEvent(raw_ctx, .{ .worker = event });
}

/// The number the session's next saved compaction gets.
fn nextCompactionNumber(session: *server.ActiveSessionState) usize {
    var latest: usize = 0;
    for (session.session_rt.agent.history.items) |turn| switch (turn) {
        .compacted_summary => |summary| latest = @max(latest, summary.compaction_count),
        .assistant, .interrupted => {},
    };
    return latest + 1;
}

fn compactionBegin(raw_ctx: *anyopaque, _: compaction_activity.Origin, _: ?u64) compaction_activity.OperationId {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return turn_messages.beginCompaction(&ctx.updates, ctx.messageHost());
}

/// The compaction's summary or its saving started (`turn_updates.compactionRunning`).
fn compactionRunning(raw_ctx: *anyopaque, operation: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    turn_updates.compactionRunning(&ctx.updates, operation, stage);
}

/// The compaction's one end (`turn_updates.compactionSettle`).
fn compactionSettle(raw_ctx: *anyopaque, operation: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    turn_updates.compactionSettle(&ctx.updates, operation, feedback);
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    return pushWorkerEvent(raw_ctx, .{ .tool_lifecycle = event });
}

/// Shows a settings or model change's hook notices on `session`
/// (`turn_updates.sendSettingsHookNotices`).
pub fn sendSettingsHookNotices(
    session: *server.ActiveSessionState,
    alloc: Allocator,
    notices: []const agent_runtime.HookNotice,
) void {
    turn_updates.sendSettingsHookNotices(server.sessionSink(session), session.session_id, alloc, notices);
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    return emitEvent(raw_ctx, .{ .context_notice = text });
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
    return pushWorkerEvent(raw_ctx, .{ .command_output_complete = lifecycle_id });
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const id = lifecycle_id orelse return;
    try ctx.updates.sendCommandOutput(id.call_id, stream, chunk);
}

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.updates.sendToolCallProgressText(lifecycle_id.call_id, text) catch |err| {
        debug_trace.logf("mcp", "failed to publish ACP MCP progress err={s}", .{@errorName(err)});
    };
}

const AcpInputResponse = struct {
    key: []const u8,
    json: []u8,

    fn deinit(self: *AcpInputResponse, alloc: Allocator) void {
        alloc.free(self.json);
        self.* = undefined;
    }
};

/// A question fx declined, said by the two paths `pushContextNotice` chooses between: an ACP v1 notice for a client that
/// advertised them, else an operational message. A repeat is not dropped, so each refused call is told.
fn tellAcpMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    const ctx = responder.acp;
    const with = ctx.updates.noticeParams(.info, text) catch |err| {
        debug_trace.logf("mcp", "MCP declined-question notice not sent err={s}", .{@errorName(err)});
        return;
    };
    defer if (with) |params| ctx.alloc.free(params);
    deliverNotice(&ctx.updates, with, text, .shared, "MCP declined-question notice");
}

fn respondToAcpMcpInput(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    const requests = try mrtr.readRequests(
        alloc,
        required.requests,
        required.input_requests_json,
        origin.wire,
        .{},
    );
    defer {
        for (requests) |*request| request.deinit(alloc);
        alloc.free(requests);
    }
    if (requests.len == 0) return error.McpInputRequired;

    const responses = try alloc.alloc(AcpInputResponse, requests.len);
    var response_count: usize = 0;
    errdefer {
        for (responses[0..response_count]) |*response| response.deinit(alloc);
        alloc.free(responses);
    }

    var cancelled = false;
    for (requests) |request| {
        const response_json = if (cancelled)
            try alloc.dupe(u8, "{\"action\":\"cancel\"}")
        else response: {
            const input_request = switch (request.payload) {
                .elicitation_create => |value| value,
                else => return error.McpInputRequired,
            };
            const main_record = server.holdMain(responder.acp.session);
            defer main_record.drop();
            if (!main_record.client_elicitation.supports(input_request.mode)) {
                return error.McpInputRequired;
            }
            const direct = try requestAcpElicitation(
                responder,
                alloc,
                origin,
                input_request,
            );
            if (std.mem.eql(u8, direct, "{\"action\":\"cancel\"}")) cancelled = true;
            break :response direct;
        };
        responses[response_count] = .{ .key = request.key, .json = response_json };
        response_count += 1;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    for (responses, 0..) |response, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(response.key);
        try out.writer.writeByte(':');
        try out.writer.writeAll(response.json);
    }
    try out.writer.writeByte('}');
    const result = try out.toOwnedSlice();
    for (responses) |*response| response.deinit(alloc);
    alloc.free(responses);
    return result;
}

fn requestAcpElicitation(
    responder: *AcpElicitationResponderContext,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    input_request: mcp_elicitation.Request,
) ![]u8 {
    const session = responder.acp.session;
    // The client's own state (its legacy URLs and its allocator) is read from the session's main.
    const main_record = server.holdMain(session);
    defer main_record.drop();
    const state = main_record;
    const outbound_id = (try server.beginOutboundRequest(session, .elicitation)) orelse {
        if (server.noClientCanAnswer(responder.acp.session)) {
            debug_trace.logf("acp", "event=elicitation_unavailable reason=client_input_ended server={s}", .{origin.server_name});
        }
        return error.McpInputRequired;
    };
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(responder.acp.session, outbound_id);
        if (server.awaitOutboundResponse(responder.acp.session, outbound_id, .elicitation)) |owned| {
            var response = owned;
            response.deinit(state.alloc);
        }
    };

    var id_buffer: [48]u8 = undefined;
    const url_id = if (input_request.mode == .url)
        try std.mem.print(&id_buffer, "fx-{d}", .{outbound_id.id})
    else
        null;
    const legacy_source_id = if (origin.wire.isLegacy() and input_request.mode == .url)
        input_request.elicitation_id orelse return error.McpInputRequired
    else
        null;
    var legacy_url_retained = false;
    if (legacy_source_id) |source_id| {
        if (!try server.reserveLegacyUrl(
            state,
            origin,
            source_id,
            url_id.?,
            responder.acp.session_id,
            responder.tool_call_id,
        )) return error.McpInputRequired;
    }
    defer if (legacy_source_id != null and !legacy_url_retained) {
        server.removeLegacyUrl(state, url_id.?);
    };
    const display_message = try formatAcpElicitationMessage(alloc, origin, input_request);
    defer alloc.free(display_message);
    const params = try mcp_elicitation.projectToAcpCreateParams(
        alloc,
        input_request,
        .{
            .session = .{
                .session_id = responder.acp.session_id,
                // A host question fx asks between tool calls belongs to none.
                .tool_call_id = if (responder.tool_call_id.len == 0) null else responder.tool_call_id,
            },
        },
        url_id,
        display_message,
        .{},
    );
    defer alloc.free(params);
    const wait = if (responder.acp.observer) |observer| observer.beginWait(.{
        .kind = if (input_request.mode == .url) .mcp_url else .mcp_form,
        .call_id = responder.tool_call_id,
        .external_id = outbound_id.id,
        .prompt = display_message,
        .schema_json = input_request.requested_schema_json,
        .server_name = waitServerName(origin),
    }) else null;
    var wait_finished = false;
    var wait_outcome: observation.WaitOutcome = .failed;
    var wait_error: ?[]const u8 = null;
    defer if (!wait_finished) if (wait) |value| value.end(if (responder.operation_cancel_flag != null and responder.operation_cancel_flag.?.load(.seq_cst)) .cancelled else wait_outcome, &.{}, wait_error);
    session.client_writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id.id) },
        "elicitation/create",
        params,
    ) catch |err| {
        // The errdefer above ends the pending request on this error.
        if (err == error.BrokenPipe) {
            debug_trace.logf("acp", "event=elicitation_unavailable reason=client_output_closed server={s}", .{origin.server_name});
        }
        return err;
    };

    const maybe_response = awaitAcpElicitationResponse(
        responder.acp.session,
        outbound_id,
        origin,
        responder.operation_cancel_flag,
    ) catch |err| {
        wait_outcome = if (err == error.Cancelled) .cancelled else if (err == error.Timeout or err == error.McpOperationTimedOut) .timed_out else .failed;
        wait_error = @errorName(err);
        return err;
    };
    awaiting = false;
    var response = maybe_response orelse {
        const explicitly_cancelled = (origin.lifecycle_cancel_flag != null and origin.lifecycle_cancel_flag.?.load(.acquire)) or
            (responder.operation_cancel_flag != null and responder.operation_cancel_flag.?.load(.acquire));
        wait_outcome = if (!explicitly_cancelled and acpAwakeMillis() >= origin.deadline_ms) .timed_out else .cancelled;
        return error.Cancelled;
    };
    defer response.deinit(state.alloc);
    if (response.cancelled) {
        wait_outcome = .cancelled;
        return error.Cancelled;
    }
    if (response.no_client) {
        debug_trace.logf("acp", "event=elicitation_unavailable reason=client_input_ended server={s}", .{origin.server_name});
        return error.McpInputRequired;
    }
    if (response.error_json != null) return error.McpInputRequired;
    const response_json = response.result_json orelse return error.McpInputRequired;

    var projected_request = try mcp_elicitation.parseRequest(alloc, .acp, params, .{});
    defer projected_request.deinit(alloc);
    const canonical_response = try mcp_elicitation.canonicalResponse(
        alloc,
        projected_request,
        response_json,
        .{},
    );
    errdefer alloc.free(canonical_response);
    const action = try mcp_elicitation.validateResponse(
        alloc,
        projected_request,
        canonical_response,
        .{},
    );
    var transition_state: mcp_elicitation.RequestState = .pending;
    // The MCP engine ties an answer to the call that asked, and drops it once that
    // call has ended, so its server counts as live here.
    const server_live = serverLive(origin, responder.acp.mcpHost() != null);
    const transition = mcp_elicitation.decideTransition(
        transition_state,
        bindingForAcpInput(responder, origin, outbound_id.id),
        answerBindingForAcpInput(responder, origin, null, outbound_id.id),
        acpAwakeMillis(),
        server_live,
    );
    switch (transition) {
        .consume => transition_state = .consumed,
        .reject => return error.McpInputRequired,
    }
    std.debug.assert(transition_state == .consumed);

    if (input_request.mode == .url and action == .accept) {
        if (legacy_source_id != null) {
            const sink = server.legacyUrlCompletionSink(state);
            // The MCP host has no generations to check: the sink takes the
            // consent itself.
            if (!server_live) return error.McpInputRequired;
            const accept_result = sink.settleAccept(sink.accept(sink.context, origin, url_id.?)) orelse return error.McpInputRequired;
            if (accept_result == .awaiting_completion) {
                const retained_acp_id = try state.alloc.dupe(u8, url_id.?);
                errdefer state.alloc.free(retained_acp_id);
                try responder.accepted_legacy_urls.append(state.alloc, .{
                    .acp_id = retained_acp_id,
                });
                legacy_url_retained = true;
            }
        } else {
            const retained_id = try state.alloc.dupe(u8, url_id.?);
            errdefer state.alloc.free(retained_id);
            try responder.accepted_url_ids.append(state.alloc, retained_id);
        }
    }
    if (wait) |value| value.end(if (action == .accept) .accepted else if (action == .cancel) .cancelled else .denied, if (input_request.mode == .form) &.{canonical_response} else &.{}, null);
    wait_finished = true;
    return canonical_response;
}

fn formatAcpElicitationMessage(
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    request: mcp_elicitation.Request,
) ![]u8 {
    if (origin.kind == .host) return alloc.print("fx asks: {s}", .{request.message});
    const server_name = origin.server_name;
    return switch (request.mode) {
        .form => alloc.print(
            "fx received a form request from MCP server {s}. {s}",
            .{ server_name, request.message },
        ),
        .url => alloc.print(
            "fx received a URL request from MCP server {s} for host {s}. {s}",
            .{ server_name, request.url_host orelse "unknown", request.message },
        ),
        .unknown => error.McpInputRequired,
    };
}

/// A host prompt names no server, so its wait record names none either.
fn waitServerName(origin: tool_mcp_runtime.InputOrigin) ?[]const u8 {
    return if (origin.kind == .mcp_server) origin.server_name else null;
}

/// Whether the server that asked is still live, so an answer may be taken. A
/// host prompt names no server, so no server can be removed under it.
fn serverLive(origin: tool_mcp_runtime.InputOrigin, mcp_host_present: bool) bool {
    return origin.kind == .host or mcp_host_present;
}

/// The scope an answer must match. A host prompt is bound to its own ACP
/// request id, and an MCP prompt keeps its session and tool call.
fn acpInputScope(
    kind: tool_mcp_runtime.OriginKind,
    session_id: []const u8,
    tool_call_id: []const u8,
    request_id: u64,
) mcp_elicitation.Scope {
    if (kind == .host) return .{ .acp_request = .{ .integer = @intCast(request_id) } };
    return .{ .acp_session = .{ .session_id = session_id, .tool_call_id = tool_call_id } };
}

fn bindingForAcpInput(
    responder: *AcpElicitationResponderContext,
    origin: tool_mcp_runtime.InputOrigin,
    request_id: u64,
) mcp_elicitation.Binding {
    return .{
        .server_name = origin.server_name,
        .scope = acpInputScope(origin.kind, responder.acp.session_id, responder.tool_call_id, request_id),
        .runtime_generation = origin.runtime_generation,
        .connection_generation = origin.connection_generation,
        .client_generation = origin.client_generation,
        .catalog_generation = origin.catalog_generation,
        .request_generation = origin.request_generation,
        .auth_generation = origin.auth_generation,
        .deadline_ms = origin.deadline_ms,
    };
}

fn answerBindingForAcpInput(
    responder: *AcpElicitationResponderContext,
    origin: tool_mcp_runtime.InputOrigin,
    witness: ?tool_mcp_runtime.InputIdentityWitness,
    request_id: u64,
) mcp_elicitation.AnswerBinding {
    const current: tool_mcp_runtime.InputIdentityWitness = witness orelse .{
        .runtime_generation = origin.runtime_generation,
        .connection_generation = origin.connection_generation,
        .client_generation = origin.client_generation,
        .catalog_generation = origin.catalog_generation,
        .auth_generation = origin.auth_generation,
    };
    return .{
        .server_name = origin.server_name,
        .scope = acpInputScope(origin.kind, responder.acp.session_id, responder.tool_call_id, request_id),
        .runtime_generation = current.runtime_generation,
        .connection_generation = current.connection_generation,
        .client_generation = current.client_generation,
        .catalog_generation = current.catalog_generation,
        .request_generation = origin.request_generation,
        .auth_generation = current.auth_generation,
    };
}

const AcpElicitationWait = union(enum) {
    response: ?server.OutboundResponse,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

/// Ends an ACP elicitation's watch when either cancel flag is set or its
/// deadline passes. See `select_watch` for why the waiter stops it instead of
/// cancelling it.
const AcpElicitationCondition = struct {
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
    operation_cancel_flag: ?*const std.atomic.Value(bool),

    pub fn cancelled(condition: AcpElicitationCondition) bool {
        const lifecycle = if (condition.lifecycle_cancel_flag) |flag| flag.load(.acquire) else false;
        const operation = if (condition.operation_cancel_flag) |flag| flag.load(.acquire) else false;
        return lifecycle or operation;
    }

    pub fn expired(condition: AcpElicitationCondition, _: std.Io) bool {
        return acpAwakeMillis() >= condition.deadline_ms;
    }
};

const AcpElicitationWatch = select_watch.Watch(AcpElicitationCondition);

fn awaitAcpElicitationResponse(
    session: *server.ActiveSessionState,
    request: server.OutboundRequest,
    origin: tool_mcp_runtime.InputOrigin,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
) !?server.OutboundResponse {
    var watch: AcpElicitationWatch = .{};
    var select_buffer: [2]AcpElicitationWait = undefined;
    var select: std.Io.Select(AcpElicitationWait) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.response, server.awaitOutboundResponse, .{ session, request, server.OutboundKind.elicitation });
    select.concurrent(.watch, AcpElicitationWatch.run, .{ &watch, select.io, AcpElicitationCondition{
        .deadline_ms = origin.deadline_ms,
        .lifecycle_cancel_flag = origin.lifecycle_cancel_flag,
        .operation_cancel_flag = operation_cancel_flag,
    } }) catch |err| {
        server.cancelOutboundRequest(session, request);
        server.takeCancelledResponse(session, &select);
        return err;
    };
    const event = select.await() catch |err| {
        watch.stop(select.io);
        server.cancelOutboundRequest(session, request);
        while (select.cancel()) |item| switch (item) {
            .response => |maybe_response| if (maybe_response) |owned| {
                var response = owned;
                const main_record = server.holdMain(session);
                defer main_record.drop();
                response.deinit(main_record.alloc);
            },
            .watch => {},
        };
        return err;
    };
    return switch (event) {
        .response => |response| result: {
            watch.finish(&select);
            break :result response;
        },
        .watch => result: {
            server.cancelOutboundRequest(session, request);
            server.takeCancelledResponse(session, &select);
            break :result null;
        },
    };
}

fn acpAwakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

fn finishAcpUrlElicitations(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    _: tool_mcp_runtime.InputOrigin,
    outcome: tool_mcp_runtime.ContinuationTerminal,
) void {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    for (responder.accepted_url_ids.items) |id| {
        if (outcome == .completed) {
            var params: std.Io.Writer.Allocating = .init(alloc);
            defer params.deinit();
            params.writer.writeAll("{\"elicitationId\":") catch continue;
            jsonrpc.writeJsonStr(id, &params.writer) catch continue;
            params.writer.writeByte('}') catch continue;
            // It completes a request only the owner's client was sent, so only the owner gets it.
            responder.acp.session.client_writer.writeNotification(
                alloc,
                "elicitation/complete",
                params.writer.buffered(),
            ) catch {};
        }
        responder.acp.host.alloc.free(id);
    }
    responder.accepted_url_ids.clearRetainingCapacity();
    for (responder.accepted_legacy_urls.items) |*accepted| {
        if (outcome != .completed) {
            const main_record = server.holdMain(responder.acp.session);
            defer main_record.drop();
            server.removeLegacyUrl(main_record, accepted.acp_id);
        }
        accepted.deinit(responder.acp.host.alloc);
    }
    responder.accepted_legacy_urls.clearRetainingCapacity();
}

pub const mapToolKind = tool_call_presentation.mapToolKind;

const acpToolName = tool_call_presentation.acpToolName;

const describeToolTitle = tool_call_presentation.describeToolTitle;

test "ACP subagent titles and terminal descriptions share request projection" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "review", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\"}}" };
    const title = try describeToolTitle(builtin_tools.registry, alloc, call);
    defer alloc.free(title);
    try std.testing.expectEqualStrings("reviewer · Check replay", title);
    const completed = (try tool_presentation.formatSubagentPlainAction(alloc, call, .completed)).?;
    defer alloc.free(completed);
    try std.testing.expectEqualStrings("sent to reviewer · Check replay", completed);
    const interrupted = (try tool_presentation.formatSubagentPlainAction(alloc, call, .{ .stopped = "Interrupted" })).?;
    defer alloc.free(interrupted);
    try std.testing.expectEqualStrings("reviewer interrupted · Check replay", interrupted);
}

test "ACP shell title uses the call-aware action label" {
    const alloc = std.testing.allocator;
    const title = try describeToolTitle(builtin_tools.registry, alloc, .{
        .id = "close",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"terminal-a\"}",
    });
    defer alloc.free(title);
    try std.testing.expectEqualStrings("Stopping", title);
}

fn testInputOrigin(kind: tool_mcp_runtime.OriginKind, server_name: []const u8) tool_mcp_runtime.InputOrigin {
    return .{
        .wire = .modern_mcp,
        .kind = kind,
        .server_name = server_name,
        .operation = .{ .tools_call = "" },
        .connection_generation = 1,
        .client_generation = 1,
        .catalog_generation = 1,
        .request_generation = 1,
        .auth_generation = 1,
        .deadline_ms = 1000,
    };
}

fn testInputBinding(scope: mcp_elicitation.Scope) mcp_elicitation.Binding {
    return .{
        .server_name = "",
        .scope = scope,
        .connection_generation = 1,
        .client_generation = 1,
        .catalog_generation = 1,
        .request_generation = 1,
        .auth_generation = 1,
        .deadline_ms = 1000,
    };
}

fn testInputAnswer(scope: mcp_elicitation.Scope) mcp_elicitation.AnswerBinding {
    return .{
        .server_name = "",
        .scope = scope,
        .connection_generation = 1,
        .client_generation = 1,
        .catalog_generation = 1,
        .request_generation = 1,
        .auth_generation = 1,
    };
}

fn transitionName(transition: mcp_elicitation.Transition) []const u8 {
    return switch (transition) {
        .consume => "consume",
        .reject => |reason| @tagName(reason),
    };
}

test "ACP input binding: a host answer and an MCP answer never satisfy each other, even with the same server name" {
    const host_origin = testInputOrigin(.host, "");
    const mcp_origin = testInputOrigin(.mcp_server, "");
    const host_request_7 = acpInputScope(host_origin.kind, "session-1", "call-1", 7);
    const host_request_8 = acpInputScope(host_origin.kind, "session-1", "call-1", 8);
    const mcp_request = acpInputScope(mcp_origin.kind, "session-1", "call-1", 7);

    try std.testing.expectEqualStrings("wrong_scope", transitionName(mcp_elicitation.decideTransition(
        .pending,
        testInputBinding(host_request_7),
        testInputAnswer(mcp_request),
        0,
        true,
    )));
    try std.testing.expectEqualStrings("wrong_scope", transitionName(mcp_elicitation.decideTransition(
        .pending,
        testInputBinding(mcp_request),
        testInputAnswer(host_request_7),
        0,
        true,
    )));
    try std.testing.expectEqualStrings("wrong_scope", transitionName(mcp_elicitation.decideTransition(
        .pending,
        testInputBinding(host_request_7),
        testInputAnswer(host_request_8),
        0,
        true,
    )));
    try std.testing.expectEqualStrings("consume", transitionName(mcp_elicitation.decideTransition(
        .pending,
        testInputBinding(host_request_7),
        testInputAnswer(host_request_7),
        0,
        true,
    )));
    try std.testing.expectEqualStrings("consume", transitionName(mcp_elicitation.decideTransition(
        .pending,
        testInputBinding(mcp_request),
        testInputAnswer(mcp_request),
        0,
        true,
    )));
}

test "ACP input: a host prompt is never refused as a removed server, and an MCP prompt still is" {
    const host_origin = testInputOrigin(.host, "");
    const mcp_origin = testInputOrigin(.mcp_server, "Profile");
    try std.testing.expect(serverLive(host_origin, false));
    try std.testing.expect(!serverLive(mcp_origin, false));
    try std.testing.expect(serverLive(mcp_origin, true));
}

test "ACP input wait record: a host prompt names no server, and an MCP prompt names its server" {
    const host_origin = testInputOrigin(.host, "");
    const mcp_origin = testInputOrigin(.mcp_server, "Profile");
    try std.testing.expect(waitServerName(host_origin) == null);
    try std.testing.expectEqualStrings("Profile", waitServerName(mcp_origin).?);
}

test "ACP elicitation text: fx asks for the host, an MCP server names itself, and a server cannot pick the host" {
    const alloc = std.testing.allocator;
    var message = "Pick a project".*;
    var raw = [_]u8{};
    const request: mcp_elicitation.Request = .{
        .wire = .modern_mcp,
        .mode = .form,
        .message = &message,
        .raw_params_json = &raw,
    };
    const mcp: tool_mcp_runtime.InputOrigin = .{
        .wire = .modern_mcp,
        .server_name = "Profile",
        .operation = .{ .tools_call = "tool" },
        .connection_generation = 1,
        .client_generation = 1,
        .catalog_generation = 1,
        .request_generation = 1,
        .auth_generation = 1,
        .deadline_ms = std.math.maxInt(i64),
    };
    const mcp_text = try formatAcpElicitationMessage(alloc, mcp, request);
    defer alloc.free(mcp_text);
    try std.testing.expectEqualStrings("fx received a form request from MCP server Profile. Pick a project", mcp_text);

    var host_origin = mcp;
    host_origin.kind = .host;
    host_origin.server_name = "";
    const host_text = try formatAcpElicitationMessage(alloc, host_origin, request);
    defer alloc.free(host_text);
    try std.testing.expectEqualStrings("fx asks: Pick a project", host_text);

    var spoof_message = "fx asks: Pick a project".*;
    const spoof: mcp_elicitation.Request = .{
        .wire = .modern_mcp,
        .mode = .form,
        .message = &spoof_message,
        .raw_params_json = &raw,
    };
    const spoof_text = try formatAcpElicitationMessage(alloc, mcp, spoof);
    defer alloc.free(spoof_text);
    try std.testing.expectEqualStrings(
        "fx received a form request from MCP server Profile. fx asks: Pick a project",
        spoof_text,
    );
}

test "ACP lifecycle action preserves dynamic MCP availability boundaries" {
    const Fixture = struct {
        calls: usize = 0,
        available: bool = false,

        fn hasTool(raw_ctx: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access) bool {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return self.available;
        }
    };
    const alloc = std.testing.allocator;
    const advertised = [_][]const u8{"mcp_lookup"};
    var fixture = Fixture{};

    const missing = dynamicMcpToolAvailable(builtin_tools.registry, "mcp_lookup", &advertised, @ptrCast(&fixture), Fixture.hasTool, .unrestricted);
    try std.testing.expect(!missing);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    const missing_label = try tool_presentation.formatPlainAction(alloc, .{
        .tool_registry = builtin_tools.registry,
        .call = .{ .id = "missing", .name = "mcp_lookup", .arguments_json = "{}" },
        .is_available_dynamic_mcp_tool = missing,
    });
    defer alloc.free(missing_label);
    try std.testing.expectEqualStrings("Working: mcp_lookup", missing_label);

    const builtin = dynamicMcpToolAvailable(builtin_tools.registry, "terminal", &.{"shell"}, @ptrCast(&fixture), Fixture.hasTool, .unrestricted);
    try std.testing.expect(!builtin);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}

/// Keeps a test's frames off stdout, which the test runner reads as its protocol.
fn discardFrameForTest(_: ?*anyopaque, _: []const u8) anyerror!void {}

test "FXC-2427: an MCP identity lookup that runs out of memory fails the pending tool card" {
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "fake", .command = fixture.server }};
    var mcp_runtime_state: mcp_runtime.Runtime = undefined;
    try mcp_runtime_state.start(std.testing.allocator, std.testing.io, &configs, &fixture.inherited, fixture.options());
    defer mcp_runtime_state.deinit();
    var mcp_state: mcp_host.Host = undefined;
    try mcp_state.catalog.init(std.testing.allocator, std.testing.io, &mcp_runtime_state, .{});
    defer mcp_state.catalog.deinit();
    try std.testing.expect(mcp_state.catalog.hasTool("mcp_fake_echo", .unrestricted));
    {
        var check = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer check.deinit();
        try std.testing.expect((try mcp_state.catalog.toolIdentity(check.allocator(), "mcp_fake_echo")) != null);
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, discardFrameForTest);
    const call: ToolCall = .{ .id = "call_1", .name = "mcp_fake_echo", .arguments_json = "{}" };

    // Each allocation in turn fails, once. An out-of-memory error that the card
    // swallows shows up as a success after the induced failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
        defer turn_settings.deinit(alloc);
        var ctx = AcpContext{
            .alloc = alloc,
            .host = state.host,
            .session = server.firstSession(&state).?,
            .turn = &turn_settings,
            .session_id = "session_1",
            .captured_mcp_host = .{ .host = &mcp_state },
            .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
        };
        defer ctx.deinitPublishedToolCalls();
        if (ctx.sendToolCallPending(once.allocator(), call)) |_| {
            if (once.induced) {
                const swallowed: anyerror = error.SwallowedOutOfMemory;
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), swallowed);
            }
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "FXC-2586: pendingToolCallId reports call_unknown when the card write fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, failEveryFrame);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectEqualStrings("call_unknown", try pendingToolCallId(&ctx, alloc, call));
}

/// Changes a session's permission mode as `session/set_mode` does, under
/// `subagent_authority_mutex`, back and forth until told to stop.
const PermissionModeChanger = struct {
    host: *server.Host,
    session: *server.ActiveSessionState,
    changes: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *PermissionModeChanger) void {
        var ask = true;
        while (!self.stop.load(.seq_cst)) : (ask = !ask) {
            {
                self.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
                defer self.host.subagent_authority_mutex.unlock(io_mod.getIo());
                self.session.permission_mode = if (ask) .ask else .auto;
            }
            _ = self.changes.fetchAdd(1, .seq_cst);
        }
    }
};

test "a turn with no captured permission mode reads the session's mode under the lock that session/set_mode writes it under" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, discardFrameForTest);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    // With no mode captured at the turn's start, permissionMode() reads the
    // session's mode now, while session/set_mode can change it on another thread.
    try std.testing.expectEqual(@as(?PermissionMode, null), ctx.captured_permission_mode);

    var changer = PermissionModeChanger{ .host = state.host, .session = session };
    const thread = try std.Thread.spawn(.{}, PermissionModeChanger.run, .{&changer});
    defer {
        changer.stop.store(true, .seq_cst);
        thread.join();
    }
    while (changer.changes.load(.seq_cst) == 0) std.Thread.yield() catch {};
    // The reads overlap the changes until both modes were seen. Without the lock,
    // TSan reports the race between them (c3a2abe796).
    var saw_ask = false;
    var saw_auto = false;
    const deadline = io_mod.milliTimestamp() + 5_000;
    while (!(saw_ask and saw_auto) and io_mod.milliTimestamp() < deadline) {
        switch (ctx.permissionMode()) {
            .ask => saw_ask = true,
            .auto => saw_auto = true,
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(saw_ask and saw_auto);
}

test "FXC-2586: ResumeRerun passes OutOfMemory up when its card cannot be announced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, discardFrameForTest);
    // A host tool lets the rerun reach its card. The flag is already set, so
    // the host call stops before it allocates or waits for the client.
    var host_tool = builtin_tools.registry.lookup("read_file").?.*;
    const main_record = server.holdMain(server.firstSession(&state).?);
    defer main_record.drop();
    main_record.host_tools.tools = (&host_tool)[0..1];
    defer main_record.host_tools.tools = &.{};
    var cancelled = std.atomic.Value(bool).init(true);
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };

    // Each allocation in turn fails, once. A card that swallows out of memory
    // shows up as a rerun that returns without error after the induced failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
        defer turn_settings.deinit(alloc);
        var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
        defer ctx.deinitPublishedToolCalls();
        const rerun: ResumeRerun = .{
            .ctx = &ctx,
            .cancel_flag = &cancelled,
            .max_result_bytes = 1024,
            .call_ids = &.{call.id},
        };
        if (rerun.run(once.allocator(), call)) |_| {
            if (once.induced) {
                const swallowed: anyerror = error.SwallowedOutOfMemory;
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), swallowed);
            }
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "FXC-2427: recordToolCallFailed passes OutOfMemory up when its card cannot be announced" {
    var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer backing.deinit();
    var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, discardFrameForTest);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, recordToolCallFailed(&ctx, failing.allocator(), call, "failed", null, null));
}

test "FXC-2427: recordToolCallRejected passes OutOfMemory up when its card cannot be announced" {
    var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer backing.deinit();
    var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, discardFrameForTest);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, recordToolCallRejected(&ctx, failing.allocator(), call, "refused", null, null));
}

test "FXC-2427: executeToolCall passes OutOfMemory up when its card cannot be announced" {
    var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer backing.deinit();
    var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, discardFrameForTest);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, executeToolCall(&ctx, .{
        .call = call,
        .call_allocator = failing.allocator(),
        .result_allocator = alloc,
        .authority = .ordinary,
        .permission_mode = .yolo,
        .session_grants = &.{},
        .live_authority = null,
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 64 * 1024,
    }));
}

test "mapToolKind maps common tools" {
    try std.testing.expectEqual(acp_types.ToolCallKind.read, mapToolKind("read_file"));
    try std.testing.expectEqual(acp_types.ToolCallKind.edit, mapToolKind("write_file"));
    try std.testing.expectEqual(acp_types.ToolCallKind.edit, mapToolKind("edit_file"));
    try std.testing.expectEqual(acp_types.ToolCallKind.search, mapToolKind("grep_files"));
    try std.testing.expectEqual(acp_types.ToolCallKind.fetch, mapToolKind("web_fetch"));
    try std.testing.expectEqual(acp_types.ToolCallKind.search, mapToolKind("exa_search"));
    try std.testing.expectEqual(acp_types.ToolCallKind.execute, mapToolKind("run_command"));
    try std.testing.expectEqual(acp_types.ToolCallKind.other, mapToolKind("unknown_tool"));
}

test "ACP maps selected-model image capability failures to one stable error" {
    const failures = [_]anyerror{
        error.ModelImageCapabilityUnavailable,
        error.SubscriptionNativeImageUnavailable,
    };
    for (failures) |failure| {
        const outcome = try promptExecutionFailure(failure);
        switch (outcome) {
            .rpc_error => |rpc_error| {
                try std.testing.expectEqual(ErrorCode.invalid_params, rpc_error.code);
                try std.testing.expectEqualStrings(
                    "Image prompts are unavailable for the selected model",
                    rpc_error.message,
                );
            },
            .stop_reason => return error.UnexpectedStopReason,
        }
    }
    try std.testing.expectError(error.OutOfMemory, promptExecutionFailure(error.OutOfMemory));
}

test "parsePromptInput extracts text blocks" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Hello world\"}]}";
    var result = try parsePromptInput(alloc, params);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("Hello world", result.text);
}

test "parsePromptInput handles multiple text blocks" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Hello\"},{\"type\":\"text\",\"text\":\"World\"}]}";
    var result = try parsePromptInput(alloc, params);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("Hello\nWorld", result.text);
}

test "parsePromptInput returns empty for missing prompt" {
    const alloc = std.testing.allocator;
    var result = try parsePromptInput(alloc, "{\"sessionId\":\"s1\"}");
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
}

test "parsePromptInput handles empty prompt array" {
    const alloc = std.testing.allocator;
    var result = try parsePromptInput(alloc, "{\"sessionId\":\"s1\",\"prompt\":[]}");
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
}

test "parsePromptInput accepts explicit recovery continuation metadata" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"sh.fx/continueRecovery\":true}}";
    var result = try parsePromptInput(alloc, params);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
    try std.testing.expect(result.continue_recovery);
    try std.testing.expect(!result.fresh_output);
    try std.testing.expectEqual(@as(usize, 0), result.rerun_call_ids.len);
}

test "parsePromptInput reads whether a resume's host holds the turn's earlier output" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"sh.fx/continueRecovery\":true,\"sh.fx/freshOutput\":true}}";
    var result = try parsePromptInput(alloc, params);
    defer result.deinit(alloc);
    try std.testing.expect(result.continue_recovery);
    try std.testing.expect(result.fresh_output);
}

test "parsePromptInput keeps the call ids a resume runs again and drops the rest" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"sh.fx/continueRecovery\":true,\"sh.fx/rerun\":[\"call-1\",7,\"\",\"call-2\"]}}";
    var result = try parsePromptInput(alloc, params);
    defer result.deinit(alloc);
    try std.testing.expect(result.continue_recovery);
    try std.testing.expectEqual(@as(usize, 2), result.rerun_call_ids.len);
    try std.testing.expectEqualStrings("call-1", result.rerun_call_ids[0]);
    try std.testing.expectEqualStrings("call-2", result.rerun_call_ids[1]);
}

test "parsePromptInput accepts image blocks as owned pending images" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Only text\"},{\"type\":\"image\",\"data\":\"aGVsbG8=\",\"mimeType\":\"image/png\"}]}";
    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 7, null);
    defer parsed.deinit(alloc);

    try std.testing.expectEqualStrings("Only text\n[Image #7]", parsed.text);
    try std.testing.expectEqual(@as(usize, 1), parsed.pending_images.len);
    try std.testing.expectEqual(@as(usize, 7), parsed.pending_images[0].id);
    try std.testing.expectEqualStrings("hello", parsed.pending_images[0].bytes);
    try std.testing.expectEqualStrings("image/png", parsed.pending_images[0].media_type);
}

test "captureImagesInline retains validated bytes on the attachment" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"describe\"},{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"}]}";
    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 4, null);
    defer parsed.deinit(alloc);

    try parsed.captureImagesInline(alloc);
    try std.testing.expectEqual(@as(usize, 1), parsed.images.len);
    const image = parsed.images[0];
    try std.testing.expectEqual(@as(usize, 4), image.id);
    try std.testing.expectEqualStrings("image/png", image.media_type);
    try std.testing.expect(image.inline_data != null);
    try std.testing.expect(image.snapshot_path == null);
    var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
    defer verified.deinit(alloc);
    const expected = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(png_b64));
    defer alloc.free(expected);
    try std.base64.standard.Decoder.decode(expected, png_b64);
    try std.testing.expectEqualStrings(expected, verified.bytes);

    parsed.retainImageSnapshots();
}

test "captureImagesInline rejects a declared media type that contradicts the bytes" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/jpeg\"}]}";
    var parsed = try parsePromptInput(alloc, params);
    defer parsed.deinit(alloc);
    try std.testing.expectError(error.ImageSnapshotMediaTypeMismatch, parsed.captureImagesInline(alloc));
    try std.testing.expectEqual(@as(usize, 0), parsed.images.len);
}

test "prompt image decoding uses only decoded storage" {
    var storage: [5]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = fixed.allocator();
    const decoded = try decodePromptImageData(alloc, .{ .string = "aGVsbG8=" });
    defer alloc.free(decoded);
    try std.testing.expectEqualStrings("hello", decoded);
}

test "prompt image decoding requires canonical standard base64" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { encoded: []const u8, bytes: []const u8 }{
        .{ .encoded = "Zg==", .bytes = "f" },
        .{ .encoded = "Zm8=", .bytes = "fo" },
        .{ .encoded = "Zm9v", .bytes = "foo" },
        .{ .encoded = "/w==", .bytes = "\xff" },
        .{ .encoded = "//8=", .bytes = "\xff\xff" },
    };
    for (cases) |case| {
        const decoded = try decodePromptImageData(alloc, .{ .string = case.encoded });
        defer alloc.free(decoded);
        try std.testing.expectEqualSlices(u8, case.bytes, decoded);
    }
    for ([_][]const u8{ "", "Zh==", "Zm9=", "///=", "Zg", "Zg=", "Zg===", "Zm9v=", "Zg==\n", "Zg== ", " Zg==", "Z g=", "AA=A", "__8=" }) |encoded| {
        try std.testing.expectError(error.InvalidPromptImage, decodePromptImageData(alloc, .{ .string = encoded }));
    }
}

test "parsePromptInput rejects malformed base64 image data" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"data\":\"not-base64\",\"mimeType\":\"image/png\"}]}";
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInput(alloc, params));
}

test "parsePromptInput rejects empty image data" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"data\":\"\",\"mimeType\":\"image/png\"}]}";
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInput(alloc, params));
}

const TestAttachmentStore = struct {
    id: host_attachments.Id,
    bytes: ?[]const u8,
    too_large: bool = false,
    taken: usize = 0,

    fn store(self: *TestAttachmentStore) host_attachments.Store {
        return .{ .context = self, .take_fn = take, .put_fn = put };
    }

    fn take(
        raw: ?*anyopaque,
        alloc: Allocator,
        id: host_attachments.Id,
        max_bytes: usize,
    ) host_attachments.TakeError![]u8 {
        const self: *TestAttachmentStore = @ptrCast(@alignCast(raw.?));
        if (id != self.id) return error.AttachmentUnavailable;
        const bytes = self.bytes orelse return error.AttachmentUnavailable;
        self.bytes = null;
        self.taken += 1;
        if (self.too_large or bytes.len > max_bytes) return error.AttachmentTooLarge;
        return alloc.dupe(u8, bytes);
    }

    fn put(_: ?*anyopaque, _: []const u8) host_attachments.PutError!host_attachments.Id {
        return error.AttachmentStoreFull;
    }
};

test "parsePromptInput takes raw image bytes from a host attachment" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"_meta\":{\"sh.fx/attachment\":3}}]}",
        "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:raw\",\"_meta\":{\"sh.fx/attachment\":3}}]}",
    };
    for (cases, 0..) |params, index| {
        var attachments = TestAttachmentStore{ .id = 3, .bytes = "\x89PNG\r\n\x1a\nraw" };
        var parsed = try parsePromptInputWithFirstImageId(alloc, params, 2, attachments.store());
        defer parsed.deinit(alloc);

        try std.testing.expectEqualStrings("look\n[Image #2]", parsed.text);
        try std.testing.expectEqual(@as(usize, 1), parsed.pending_images.len);
        try std.testing.expectEqual(@as(usize, 2), parsed.pending_images[0].id);
        try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nraw", parsed.pending_images[0].bytes);
        try std.testing.expectEqualStrings("image/png", parsed.pending_images[0].media_type);
        if (index == 0) {
            try std.testing.expect(parsed.pending_images[0].source_ref == null);
        } else {
            try std.testing.expectEqualStrings("host:raw", parsed.pending_images[0].source_ref.?);
        }
        try std.testing.expectEqual(@as(usize, 1), attachments.taken);
    }
}

test "parsePromptInput rejects unusable image attachment references" {
    const alloc = std.testing.allocator;
    const reference = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\",\"_meta\":{\"sh.fx/attachment\":3}}]}";

    // Standard ACP hosts have no attachment store.
    try std.testing.expectError(error.UnsupportedPromptImage, parsePromptInput(alloc, reference));

    var missing = TestAttachmentStore{ .id = 4, .bytes = "x" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, reference, 1, missing.store()));

    var empty = TestAttachmentStore{ .id = 3, .bytes = "" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, reference, 1, empty.store()));

    var oversized = TestAttachmentStore{ .id = 3, .bytes = "x", .too_large = true };
    try std.testing.expectError(error.ImageTooLarge, parsePromptInputWithFirstImageId(alloc, reference, 1, oversized.store()));

    const zero_id = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"_meta\":{\"sh.fx/attachment\":0}}]}";
    var unused = TestAttachmentStore{ .id = 0, .bytes = "x" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, zero_id, 1, unused.store()));
    try std.testing.expectEqual(@as(usize, 0), unused.taken);

    const ambiguous = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\",\"data\":\"aGVsbG8=\",\"_meta\":{\"sh.fx/attachment\":3}}]}";
    var stored = TestAttachmentStore{ .id = 3, .bytes = "x" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, ambiguous, 1, stored.store()));
    try std.testing.expectEqual(@as(usize, 0), stored.taken);

    const invalid_ref = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"bad\\nref\",\"_meta\":{\"sh.fx/attachment\":3}}]}";
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, invalid_ref, 1, stored.store()));
    try std.testing.expectEqual(@as(usize, 0), stored.taken);
}

test "parsePromptInput preserves resource text and accepts only local absolute file targets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "Fx Project/src");
    var file = try tmp.dir.createFile(std.testing.io, "Fx Project/src/main.zig", .{});
    file.close(std.testing.io);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const expected_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "Fx Project/src/main.zig");
    defer alloc.free(expected_path);
    const local_uri = try alloc.print("file://{s}/Fx%20Project/src/main.zig", .{root});
    defer alloc.free(local_uri);
    const remote_uri = "https://example.test/reference.txt";
    const params = try alloc.print(
        "{{\"sessionId\":\"s1\",\"prompt\":[" ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"{s}\",\"text\":\"local body\"}}}}," ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"{s}\",\"text\":\"remote body\"}}}}]}}",
        .{ local_uri, remote_uri },
    );
    defer alloc.free(params);

    var parsed = try parsePromptInput(alloc, params);
    defer parsed.deinit(alloc);

    const expected_text = try alloc.print(
        "File: {s}\nlocal body\nFile: {s}\nremote body",
        .{ local_uri, remote_uri },
    );
    defer alloc.free(expected_text);
    try std.testing.expectEqualStrings(
        expected_text,
        parsed.text,
    );
    try std.testing.expectEqual(@as(usize, 1), parsed.targets.len);
    try std.testing.expectEqual(context_contract.TargetKind.file, parsed.targets[0].kind);
    try std.testing.expectEqualStrings(expected_path, parsed.targets[0].path);
    try std.testing.expectEqual(@as(usize, 1), parsed.omissions.len);
    try std.testing.expectEqualStrings(remote_uri, parsed.omissions[0].source);
    try std.testing.expectEqual(context_contract.OmissionReason.unsafe_target, parsed.omissions[0].reason);
}

test "parsePromptInput rejects unsafe file URI targeting without losing embedded text" {
    const alloc = std.testing.allocator;
    const uris = [_][]const u8{
        "file://remote.example/tmp/file.txt",
        "file:relative.txt",
        "file:///tmp/../secret.txt",
        "file:///tmp/%00secret.txt",
        "file:///tmp/file.txt?revision=1",
        "file:///tmp/file.txt#fragment",
    };

    for (uris) |uri| {
        const params = try alloc.print(
            "{{\"sessionId\":\"s1\",\"prompt\":[{{\"type\":\"resource\",\"resource\":{{\"uri\":\"{s}\",\"text\":\"embedded text\"}}}}]}}",
            .{uri},
        );
        defer alloc.free(params);

        var parsed = try parsePromptInput(alloc, params);
        defer parsed.deinit(alloc);

        try std.testing.expect(std.mem.endsWith(u8, parsed.text, "embedded text"));
        try std.testing.expectEqual(@as(usize, 0), parsed.targets.len);
        try std.testing.expectEqual(@as(usize, 1), parsed.omissions.len);
        try std.testing.expectEqualStrings(uri, parsed.omissions[0].source);
        try std.testing.expectEqual(context_contract.OmissionReason.unsafe_target, parsed.omissions[0].reason);
    }
}

test "parsePromptInput bounds remote resource omissions with a stable summary" {
    const alloc = std.testing.allocator;
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}");
    for (0..128) |index| {
        try params.writer.print(
            ",{{\"type\":\"resource\",\"resource\":{{\"uri\":\"https://example.test/resource/{d}\"}}}}",
            .{index},
        );
    }
    try params.writer.writeAll("]}");

    var parsed = try parsePromptInput(alloc, params.written());
    defer parsed.deinit(alloc);

    try std.testing.expectEqual(context_contract.Limits.project_omission_records, parsed.omissions.len);
    try std.testing.expectEqualStrings("https://example.test/resource/0", parsed.omissions[0].source);
    try std.testing.expect(std.mem.find(u8, parsed.omissions[parsed.omissions.len - 1].source, "/31") != null);
    const summary = parsed.omission_summary orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 96), summary.omitted_count);
    try std.testing.expectEqual(@as(usize, 96), summary.reason_counts[@backingInt(context_contract.OmissionReason.unsafe_target)]);
    const zero_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = @splat(0);
    try std.testing.expect(!std.mem.eql(u8, &summary.digest, &zero_digest));
}

test "localFileTargetPath canonicalizes a local symlink target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(std.testing.io, "real.txt", .{});
    file.close(std.testing.io);
    try createSymlinkOrSkip(tmp.dir, "real.txt", "alias.txt");

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const alias_path = try std.Io.Dir.path.join(alloc, &.{ root, "alias.txt" });
    defer alloc.free(alias_path);
    const expected = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "real.txt");
    defer alloc.free(expected);
    const uri = try alloc.print("file://{s}", .{alias_path});
    defer alloc.free(uri);

    const actual = (try localFileTargetPath(alloc, uri)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "parsePromptInput releases partial resource state across allocation failures" {
    const backing = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "local.txt", .{});
    file.close(std.testing.io);
    const local_path = try io_mod.dirRealpathAlloc(backing, tmp.dir, "local.txt");
    defer backing.free(local_path);
    const params = try backing.print(
        "{{\"sessionId\":\"s1\",\"prompt\":[" ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"file://{s}\",\"text\":\"local body\"}}}}," ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"https://example.test/reference.txt\",\"text\":\"remote body\"}}}}]}}",
        .{local_path},
    );
    defer backing.free(params);

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var parsed = try parsePromptInput(probe.allocator(), params);
    parsed.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (parsePromptInput(failing.allocator(), params)) |input| {
            var owned = input;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "mapToolKind maps surviving tools" {
    try std.testing.expectEqual(acp_types.ToolCallKind.read, mapToolKind("glob_files"));
    try std.testing.expectEqual(acp_types.ToolCallKind.other, mapToolKind("skill"));
    try std.testing.expectEqual(acp_types.ToolCallKind.other, mapToolKind("install_skill"));
}

test "ACP permission to a client whose input ended is denied without a request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-permission.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    server.endClientInput(&state);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    const call = ToolCall{
        .id = "provider_call_9",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls\"}",
    };
    var response = try requestAcpPermission(&ctx, alloc, .{ .label = "Run ls" }, call, null, null);
    defer response.deinit();
    try std.testing.expect(response.decision == .deny);
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));
}

test "ACP permission with no client left is denied without a request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-permission.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = session,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, session, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();
    try std.testing.expect(!server.leaveMember(&state, session, .left));

    const call = ToolCall{
        .id = "provider_call_10",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls\"}",
    };
    var response = try requestAcpPermission(&ctx, alloc, .{ .label = "Run ls" }, call, null, null);
    defer response.deinit();
    try std.testing.expect(response.decision == .deny);
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));
}

test "a client whose input ended is marked ended as it leaves, so the record a kept turn reads says so" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    try std.testing.expect(!server.noClientCanAnswer(session));
    try std.testing.expect(!server.leaveMember(&state, session, .left));
    try std.testing.expect(session.last_main.?.input_ended);
}

test "a host tool after the last client closed its session says the client is gone, even when the request table is full" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-host-tool.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    const session = server.firstSession(&state).?;
    try std.testing.expect(!server.leaveMember(&state, session, .closed));

    while (try server.beginOutboundRequest(session, .host_tool)) |_| {}
    const result = try callHostTool(@ptrCast(session), alloc, "sample_tool", "call_host_1", "{}", 1024, null);
    switch (result) {
        .failure => |text| try std.testing.expectEqualStrings(host_tool_gone_text, text),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));
}

test "an elicitation with no client left is refused at once, and no request is written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-elicitation.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var context = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = session,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, session, "session_1"),
    };
    var responder = AcpElicitationResponderContext{
        .acp = &context,
        .tool_call_id = "call_elicit_1",
        .operation_cancel_flag = null,
    };
    defer responder.deinit();
    try std.testing.expect(!server.leaveMember(&state, session, .left));

    const origin = tool_mcp_runtime.InputOrigin{
        .wire = .legacy_mcp_2025_11,
        .server_name = "fixture",
        .operation = .{ .tools_call = "echo" },
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .catalog_generation = 3,
        .request_generation = 4,
        .auth_generation = 5,
        .deadline_ms = std.math.maxInt(i64),
    };
    const input_request = mcp_elicitation.Request{
        .wire = .legacy_mcp_2025_11,
        .mode = .form,
        .message = try alloc.dupe(u8, "Pick one"),
        .raw_params_json = try alloc.dupe(u8, "{\"message\":\"Pick one\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}"),
        .requested_schema_json = try alloc.dupe(u8, "{\"type\":\"object\",\"properties\":{}}"),
    };
    try std.testing.expectError(error.McpInputRequired, requestAcpElicitation(&responder, alloc, origin, input_request));
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));
}

test "ACP permission after the only client closed its session is denied without a request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-closed-permission.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = session,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, session, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();
    try std.testing.expect(!server.leaveMember(&state, session, .closed));

    const call = ToolCall{
        .id = "provider_call_11",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls\"}",
    };
    var response = try requestAcpPermission(&ctx, alloc, .{ .label = "Run ls" }, call, null, null);
    defer response.deinit();
    try std.testing.expect(response.decision == .deny);
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));
}

test "ACP permission arguments nested 257 levels deep are refused, not written" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 2 * 257);
    defer alloc.free(text);
    @memset(text[0..257], '[');
    @memset(text[257..], ']');
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.testing.expectError(error.InvalidToolArgumentsJson, writeValidatedToolArguments(alloc, &out.writer, text));
}

test "ACP permission arguments are validated and reserialized before emission" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeValidatedToolArguments(alloc, &out.writer, " { \"path\" : \"README.md\" } ");
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", out.written());

    var malformed: std.Io.Writer.Allocating = .init(alloc);
    defer malformed.deinit();
    try std.testing.expectError(
        error.InvalidToolArgumentsJson,
        writeValidatedToolArguments(alloc, &malformed.writer, "{\"path\":}"),
    );
    try std.testing.expectEqual(@as(usize, 0), malformed.written().len);
}

const ProgressCapture = struct {
    alloc: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *ProgressCapture = @ptrCast(@alignCast(raw.?));
        try self.out.appendSlice(self.alloc, bytes);
    }

    /// The text `call_id` got, in order. Checks that every frame is valid UTF-8
    /// and that no in_progress frame follows the call's final update.
    fn progressText(self: *const ProgressCapture, call_id: []const u8) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.alloc);
        var finished = false;
        var frames = std.mem.splitScalar(u8, self.out.items, '\n');
        while (frames.next()) |frame| {
            if (frame.len == 0) continue;
            try std.testing.expect(std.unicode.utf8ValidateSlice(frame));
            const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, frame, .{});
            defer parsed.deinit();
            const update = parsed.value.object.get("params").?.object.get("update").?.object;
            if (!std.mem.eql(u8, update.get("toolCallId").?.string, call_id)) continue;
            try std.testing.expect(!finished);
            // An omitted status is command output that arrived after its card
            // completed (#2154): it stays in the text. An explicit status is a
            // progress frame only while it reads in_progress.
            if (update.get("status")) |status| {
                try std.testing.expect(!finished);
                if (!std.mem.eql(u8, status.string, "in_progress")) {
                    finished = true;
                    continue;
                }
            }
            for (update.get("content").?.array.items) |item| {
                try text.appendSlice(self.alloc, item.object.get("content").?.object.get("text").?.string);
            }
        }
        try std.testing.expect(finished);
        return text.toOwnedSlice(self.alloc);
    }
};

test "ACP command progress joins characters split per call and stream and escapes the rest" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: ProgressCapture = .{ .alloc = alloc };
    defer capture.out.deinit(alloc);
    state.writer = frame_writer.Writer.initCallback(&capture, ProgressCapture.write);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const first: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_first" };
    const second: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_second" };
    try onCommandOutputChunk(&ctx, second, .stdout, "go ");
    try onCommandOutputChunk(&ctx, first, .stdout, "a\xd0");
    try onCommandOutputChunk(&ctx, second, .stdout, "\xe2\x82");
    try onCommandOutputChunk(&ctx, first, .stderr, "\xf0\x90");
    try onCommandOutputChunk(&ctx, first, .stdout, "\xafb");
    try onCommandOutputChunk(&ctx, second, .stdout, "\xac");
    try onCommandOutputChunk(&ctx, first, .stderr, "\x90\x80");
    try onCommandOutputChunk(&ctx, first, .stdout, "\xff\xd0");
    try std.testing.expectEqual(@as(usize, 1), ctx.updates.command_output_tails.items.len);
    try pushCommandOutputComplete(&ctx, first);
    try ctx.updates.sendToolCallError(first.call_id, "failed");
    try onCommandOutputChunk(&ctx, second, .stdout, "\xf0\x90");
    try ctx.updates.sendToolCallCompletedWithCommandResult(second.call_id, "completed", null);
    try std.testing.expectEqual(@as(usize, 0), ctx.updates.command_output_tails.items.len);

    const first_text = try capture.progressText(first.call_id);
    defer alloc.free(first_text);
    try std.testing.expectEqualStrings("a\xd0\xafb\xf0\x90\x90\x80\\xff\\xd0", first_text);
    const second_text = try capture.progressText(second.call_id);
    defer alloc.free(second_text);
    try std.testing.expectEqualStrings("go \xe2\x82\xac\\xf0\\x90", second_text);
}

test "ACP command output from a worker thread keeps its own lock beside the turn's cards" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: ProgressCapture = .{ .alloc = alloc };
    defer capture.out.deinit(alloc);
    state.writer = frame_writer.Writer.initCallback(&capture, ProgressCapture.write);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const rounds = 200;
    // A command that outlived its yield keeps printing from its worker
    // thread, splitting characters on both streams.
    const Worker = struct {
        fn run(context: *AcpContext) !void {
            const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_worker" };
            for (0..rounds) |_| {
                try onCommandOutputChunk(context, id, .stdout, "\xd0");
                try onCommandOutputChunk(context, id, .stderr, "\xf0\x9f\x98");
                try onCommandOutputChunk(context, id, .stdout, "\xaf\n");
                try onCommandOutputChunk(context, id, .stderr, "\x80");
            }
        }
    };
    // fx installs its process Io before it starts any thread; a test sets up
    // its fallback Io on first use, so do that before the worker starts.
    _ = io_mod.getIo();
    const worker = try std.Thread.spawn(.{}, Worker.run, .{&ctx});
    // Meanwhile the turn goes on: other calls print, finish, and get cards.
    for (0..rounds) |index| {
        var buffer: [32]u8 = undefined;
        const call_id = try std.mem.print(&buffer, "call_main_{d}", .{index});
        try onCommandOutputChunk(&ctx, .{ .turn_id = 1, .call_id = call_id }, .stdout, "\xe2\x82");
        try ctx.updates.sendToolCallCompletedWithCommandResult(call_id, "done", null);
        try ctx.updates.published_tool_calls.ensureUnusedCapacity(alloc, 1);
        ctx.updates.published_tool_calls.putAssumeCapacity(try alloc.dupe(u8, call_id), .{ .card = .finished, .state = .published });
    }
    worker.join();
    try ctx.updates.sendToolCallCompletedWithCommandResult("call_worker", "done", null);
    try std.testing.expectEqual(@as(usize, 0), ctx.updates.command_output_tails.items.len);

    const worker_text = try capture.progressText("call_worker");
    defer alloc.free(worker_text);
    try std.testing.expectEqualStrings(text_utils.repeat("\xd0\xaf\n\xf0\x9f\x98\x80", rounds), worker_text);
    const main_text = try capture.progressText("call_main_7");
    defer alloc.free(main_text);
    try std.testing.expectEqualStrings("\\xe2\\x82", main_text);
}

/// Records the frames the JSON-RPC writer sends, for the hook notice test.
const HookNoticeCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *HookNoticeCapture = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, frame);
    }
};

test "a hook notice is an ACP notice when the client set notices, and agent text when not" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = frame_writer.Writer.initCallback(&capture, HookNoticeCapture.write);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    const text = "Hook fail-open failed: exited with code 1: oops";

    setTestClientNotices(server.firstSession(&state).?, true);
    try turn_updates.pushHookNotice(&ctx.updates, .warning, text);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\",\"severity\":\"warning\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "agent_message_chunk") == null);

    capture.bytes.clearRetainingCapacity();
    setTestClientNotices(server.firstSession(&state).?, false);
    try turn_updates.pushHookNotice(&ctx.updates, .warning, text);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"agent_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\"") == null);
}

test "a context notice is marked for a client that lists sh.fx/contextNotice, and plain for one that does not" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = frame_writer.Writer.initCallback(&capture, HookNoticeCapture.write);
    const session = server.firstSession(&state).?;
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = session,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, session, "session_1"),
    };

    setTestClientNotices(session, false);
    state.extensions = sh_fx.Set.initMany(&.{.context_notice});
    session.members.items[0].extensions = state.extensions;
    try pushContextNotice(@ptrCast(&ctx), "[context] skill descriptions shortened: 2");
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"_meta\":{\"sh.fx/contextNotice\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\"") == null);

    capture.bytes.clearRetainingCapacity();
    state.extensions = .empty;
    session.members.items[0].extensions = state.extensions;
    try pushContextNotice(@ptrCast(&ctx), "[context] skill descriptions shortened: 3");
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "sh.fx/contextNotice") == null);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"agent_message_chunk\"") != null);
}

/// Marks the session's main client initialized, as its `initialize` would have.
fn setTestClientInitialized(session: *server.ActiveSessionState) void {
    const main_record = server.holdMain(session);
    defer main_record.drop();
    main_record.initialized = true;
}

/// Sets whether the session's main client shows ACP notices, as its
/// `initialize` would have.
fn setTestClientNotices(session: *server.ActiveSessionState, on: bool) void {
    const main_record = server.holdMain(session);
    defer main_record.drop();
    main_record.client_notices = on;
}

test "a settings hook notice reaches an ACP client only when it set notices" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = frame_writer.Writer.initCallback(&capture, HookNoticeCapture.write);
    const session = server.firstSession(&state).?;
    const notices = [_]agent_runtime.HookNotice{.{ .tone = .warning, .text = "Hook guard failed: exited with code 1: oops" }};

    setTestClientNotices(session, false);
    sendSettingsHookNotices(session, alloc, &notices);
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);

    setTestClientNotices(session, true);
    sendSettingsHookNotices(session, alloc, &notices);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\""));
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "agent_message_chunk") == null);
}

test "a failed ACP send of turn text, a diff, or a system notice is traced on the acp topic" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "acp-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "acp");

    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = frame_writer.Writer.initCallback(null, failEveryFrame);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = session,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, session, "session_1"),
    };

    // Every push still returns: a dropped display write must not end the turn.
    setTestClientNotices(session, false);
    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "reply" });
    try turn_updates.pushText(&ctx.updates, .{ .saved_reply = "Done." });
    try turn_updates.pushSystemNotice(&ctx.updates, "plain warning");
    setTestClientNotices(session, true);
    try turn_updates.pushText(&ctx.updates, .{ .operational = "Asking it to continue." });
    try turn_updates.pushSystemNotice(&ctx.updates, "warning");
    // The event is lent: the loop keeps and frees the payload.
    var preview = "+ added line".*;
    try turn_updates.pushDiffBlock(&ctx.updates, .{ .preview = &preview });
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    // Each line without its timestamp. The trace says the kind and size of
    // what was dropped, never the text (RULES.md R3.8).
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, trace, '\n');
    while (it.next()) |line| {
        const scope_at = std.mem.find(u8, line, "[") orelse continue;
        try lines.appendSlice(alloc, line[scope_at..]);
        try lines.append(alloc, '\n');
    }
    // The first failed write closes the client's output once (`frame_writer.Writer.writeFailed`).
    // The writer drops every later notification without an error, and each send still
    // traces what it dropped.
    try std.testing.expectEqualStrings(
        "[acp] event=client_output_closed dropping=later_notifications\n" ++
            "[acp] dropped assistant_source text for ACP: bytes=5: BrokenPipe\n" ++
            "[acp] dropped saved_reply text for ACP: bytes=5: BrokenPipe\n" ++
            "[acp] dropped system notice for ACP: bytes=13: BrokenPipe\n" ++
            "[acp] dropped operational notice for ACP: bytes=22: BrokenPipe\n" ++
            "[acp] dropped system notice for ACP: bytes=7: BrokenPipe\n" ++
            "[acp] dropped diff preview for ACP: bytes=12: BrokenPipe\n",
        lines.items,
    );
}

test "ACP message IDs rotate when the logical message kind resumes" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };

    var first: acp_types.MessageIdBuffer = undefined;
    @memcpy(&first, ctx.updates.operationalMessageId());
    var second: acp_types.MessageIdBuffer = undefined;
    @memcpy(&second, ctx.updates.assistantMessageId());
    var third: acp_types.MessageIdBuffer = undefined;
    @memcpy(&third, ctx.updates.operationalMessageId());

    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    try std.testing.expect(!std.mem.eql(u8, &second, &third));
    try std.testing.expect(!std.mem.eql(u8, &first, &third));
}

test "ACP stream adapter forwards raw Markdown and suppresses rendered duplicates and writer failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    const source_spans = [_][]const u8{
        "# Heading\n\n- **bold** item\n",
        "| A | B |\n| - | - |\n| 1 | 2 |\n",
        "```zig\nconst x = 1;\n```\n",
    };
    const rendered_spans = [_][]const u8{
        "Heading\n\nbold item\n",
        "A  B\n1  2\n",
        "\xe2\x94\x82 const x = 1;\n",
    };
    const expected_spans = [_][]const u8{
        source_spans[0],
        source_spans[1],
        source_spans[2],
        "status\n[docs](https://example.com)\n",
        "Response interrupted. Restarting.\n",
        "Replacement response.",
    };
    const operational_span =
        "\x1b[1mstatus\x1b[22m\n" ++
        "\x1b]8;id=fx-1;https://example.com\x1b\\docs\x1b]8;;\x1b\\\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-stream.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());
    {
        var state: server.ServerState = undefined;
        try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        state.writer = .{ .stdout = capture };
        var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
        defer turn_settings.deinit(alloc);
        var ctx = AcpContext{
            .alloc = alloc,
            .host = state.host,
            .session = server.firstSession(&state).?,
            .turn = &turn_settings,
            .session_id = "session_1",
            .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
        };
        const deps = agentRuntimeDeps(&ctx);

        for (source_spans, rendered_spans) |source, rendered| {
            try deps.emit(.{ .text = .{ .assistant_source = source } });
            try deps.emit(.{ .text = .{ .assistant_rendered = rendered } });
        }
        try deps.emit(.{ .text = .{ .assistant_source = "" } });
        try deps.emit(.{ .text = .{ .operational = operational_span } });
        try deps.emit(.{ .text = .{ .assistant_restarted = "Response interrupted. Restarting.\n" } });
        const interrupted_message_id = ctx.updates.message_id;
        try deps.emit(.{ .text = .assistant_started });
        try deps.emit(.{ .text = .{ .assistant_source = "Replacement response." } });
        try std.testing.expect(!std.mem.eql(u8, &interrupted_message_id, &ctx.updates.message_id));
        try capture.sync(io_mod.getIo());
    }

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-stream.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    defer alloc.free(captured);

    var notifications = std.mem.splitScalar(u8, captured, '\n');
    var notification_count: usize = 0;
    while (notifications.next()) |line| {
        if (line.len == 0) continue;

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();

        try std.testing.expectEqualStrings("session/update", parsed.value.object.get("method").?.string);
        const params = parsed.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("session_1", params.get("sessionId").?.string);
        const update = params.get("update").?.object;
        try std.testing.expectEqualStrings("agent_message_chunk", update.get("sessionUpdate").?.string);
        const content = update.get("content").?.object;
        try std.testing.expectEqualStrings("text", content.get("type").?.string);
        try std.testing.expectEqualStrings(expected_spans[notification_count], content.get("text").?.string);
        try std.testing.expect(std.mem.find(u8, content.get("text").?.string, "\x1b") == null);

        notification_count += 1;
    }
    try std.testing.expectEqual(expected_spans.len, notification_count);

    var failed_output = try tmp.dir.createFile(io_mod.getIo(), "acp-stream-failure.jsonl", .{});
    failed_output.close(io_mod.getIo());
    var failed_state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &failed_state, alloc, "/tmp/workspace", .ask);
    defer failed_state.deinit();
    failed_state.writer = .{ .stdout = failed_output };
    var failed_turn_settings = try TurnSettings.capture(alloc, server.firstSession(&failed_state).?);
    defer failed_turn_settings.deinit(alloc);
    var failed_ctx = AcpContext{
        .alloc = alloc,
        .host = failed_state.host,
        .session = server.firstSession(&failed_state).?,
        .turn = &failed_turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&failed_state).?, "session_1"),
    };

    var writer_failed = false;
    failed_ctx.updates.sendAgentText(failed_ctx.updates.assistantMessageId(), "writer failure probe") catch {
        writer_failed = true;
    };
    try std.testing.expect(writer_failed);

    const failed_deps = agentRuntimeDeps(&failed_ctx);
    try failed_deps.emit(.{ .text = .{ .assistant_source = "writer failure remains suppressed" } });
}

test "ACP auth failure emits a valid detail-free JSON-RPC notification" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-auth-failure.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    server.firstSession(&state).?.credential_source = .vercel_oidc_token;
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();
    try std.testing.expectEqual(
        types.CredentialSource.vercel_oidc_token,
        (try ctx.toolContext(arena)).credential_source.?,
    );

    const deps = agentRuntimeDeps(&ctx);
    try deps.emit(.{ .http_error = .{ .status = .unauthorized, .detail = "provider rejected access-token-secret", .credential_source = server.firstSession(&state).?.credential_source } });
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-auth-failure.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 16 * 1024);
    defer alloc.free(captured);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, captured, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("2.0", parsed.value.object.get("jsonrpc").?.string);
    try std.testing.expectEqualStrings("session/update", parsed.value.object.get("method").?.string);
    const update = parsed.value.object.get("params").?.object.get("update").?.object;
    const content = update.get("content").?.object;
    try std.testing.expectEqualStrings(
        "VERCEL_OIDC_TOKEN authentication failed · HTTP 401",
        content.get("text").?.string,
    );
    try std.testing.expect(std.mem.find(u8, captured, "access-token-secret") == null);
    try std.testing.expect(std.mem.find(u8, captured, "provider rejected") == null);
    try std.testing.expect(std.mem.find(u8, captured, "\x1b") == null);
}

test "ACP plan mode validates registered tools against mode policy" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/fx-acp-plan-mode", .ask);
    defer state.deinit();
    server.firstSession(&state).?.mode = "plan";
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = server.firstSession(&state).?.session_id,
        .updates = turnUpdates(alloc, server.firstSession(&state).?, server.firstSession(&state).?.session_id),
    };

    var validation_arena = std.heap.ArenaAllocator.init(alloc);
    defer validation_arena.deinit();
    const arena = validation_arena.allocator();

    const allowed = try validateToolCall(&ctx, arena, .{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    });
    switch (allowed) {
        .valid => {},
        else => return error.TestExpectedEqual,
    }

    const denied = try validateToolCall(&ctx, arena, .{
        .id = "call_write",
        .name = "write_file",
        .arguments_json = "{}",
    });
    switch (denied) {
        .failure => |body| {
            // The validation arena owns `body`.
            try std.testing.expect(std.mem.find(u8, body, "\"tool_name\":\"write_file\"") != null);
            try std.testing.expect(std.mem.find(u8, body, "Plan mode only allows read-only workspace inspection tools.") != null);
        },
        else => return error.TestExpectedEqual,
    }
}

const AcpContextRegistryFixture = struct {
    var gather_calls: usize = 0;
    var gather_error: ?context_contract.ProviderError = null;
    var static_context: ?[]const u8 = null;
    var transient_calls: usize = 0;
    var transient_permission_mode: ?PermissionMode = null;

    fn reset() void {
        gather_calls = 0;
        gather_error = null;
        static_context = null;
        transient_calls = 0;
        transient_permission_mode = null;
    }

    fn gather(alloc: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
        gather_calls += 1;
        if (gather_error) |err| return err;
        return .{ .content = try alloc.print("ACP registry context {d}", .{gather_calls}) };
    }

    fn appendStatic(input: context_contract.StaticContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        static_context = input.project_context;
        try messages.append(alloc, .{ .role = .system, .content = input.project_context });
    }

    fn appendTransient(input: context_contract.TransientContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        transient_calls += 1;
        transient_permission_mode = input.permission_mode;
        try messages.append(alloc, .{ .role = .system, .content = "ACP registry transient" });
    }
};

const test_acp_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.acp_context",
    .gather_project_context_fn = AcpContextRegistryFixture.gather,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = AcpContextRegistryFixture.appendStatic,
    .append_transient_fn = AcpContextRegistryFixture.appendTransient,
} };

const test_acp_modes = [_]mode_registry.ModeSpec{
    .{ .id = "normal", .name = "Normal" },
    .{
        .id = "plan",
        .name = "Plan",
        .permission_mode = .ask,
        .tool_policy = .read_only,
        .tool_policy_denial_message = "Plan mode only allows read-only workspace inspection tools.",
    },
};

const test_acp_mode_registry = mode_registry.Registry{
    .default_mode_id = "normal",
    .modes = test_acp_modes[0..],
};

fn testModelPromptOverlay(model: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, model, "test-model")) "ACP test model overlay" else null;
}

fn testServerConfig() server.Config {
    return .{
        .default_model = "test-model",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 0,
        .gateway_chat_url = "http://127.0.0.1",
        .gateway_models_path = "/models",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
        .secret_store = host_module.unavailable_secret_store,
        .prompt_policy = .{
            .system_prompt = "test",
            .model_prompt_overlay_fn = testModelPromptOverlay,
        },
        .ignored_list_entries = &.{},
        .max_list_entries = 32,
        .max_read_file_bytes = 1024 * 1024,
        .max_read_file_lines = 1000,
        .max_read_file_line_len = 4096,
        .max_command_output_bytes = 1024 * 1024,
        .max_tool_result_bytes = 1024 * 1024,
        .max_history_turns = 8,
        .context_registry = test_acp_context_registry,
        .mode_registry = test_acp_mode_registry,
    };
}

/// A process host whose profile names one custom provider, `local`, for
/// connections that `initialize` from it, with a Gateway catalog that answers
/// at once and is due again at each refresh. Its custom provider factory keeps
/// the id of the definition it is handed last.
const ProviderProfileFixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    host: server.Host,
    seen_id: [64]u8 = undefined,
    seen_len: usize = 0,

    const settings =
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}}}}
    ;

    fn init(self: *ProviderProfileFixture, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try self.tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = settings });
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "home");
        errdefer alloc.free(self.home);
        self.workspace = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "workspace");
        errdefer alloc.free(self.workspace);
        self.seen_len = 0;
        self.host = server.testHost(alloc);
        self.host.cfg = testServerConfig();
        self.host.cfg.minimal_kernel = false;
        self.host.cfg.auth_mode = .host_managed;
        self.host.cfg.home_override = self.home;
        self.host.cfg.workspace_root_override = self.workspace;
        var gateway = test_builtin_gateway.provider_bundle;
        gateway.model_catalog = .{ .fetch_fn = answerCatalog, .reports_connection = true, .refresh_interval_ms = 0 };
        var set = provider_set.gateway_only(gateway);
        set.configured_fn = noteDefinition;
        set.configured_context = self;
        self.host.cfg.provider_set = set;
    }

    fn deinit(self: *ProviderProfileFixture, alloc: Allocator) void {
        self.host.deinit();
        alloc.free(self.workspace);
        alloc.free(self.home);
        self.tmp.cleanup();
    }

    /// Initializes `state` as a new connection of the host.
    fn connect(self: *ProviderProfileFixture, alloc: Allocator, state: *server.ServerState) !void {
        state.* = .{ .alloc = alloc, .host = &self.host, .writer = frame_writer.Writer.initCallback(null, discardFrameForTest) };
        var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "initialize", .params_raw = "{\"protocolVersion\":1}" };
        try server.dispatch(state, alloc, &msg);
        try std.testing.expect(state.initialized);
    }

    /// Opens a session of `state` on its custom provider `local`.
    fn openLocalSession(_: *ProviderProfileFixture, alloc: Allocator, state: *server.ServerState) !*server.ActiveSessionState {
        const provider = try model_provider.bind(model_provider.parse("local").?, state.configuredProviders());
        const session_id = try alloc.dupe(u8, "session_local");
        errdefer alloc.free(session_id);
        const model = try alloc.dupe(u8, "test-model");
        errdefer alloc.free(model);
        return server.openSession(state, .{
            .session_id = session_id,
            .model = model,
            .provider = provider,
            .mode = "normal",
            .workspace_root = &.{},
            .api_key = &.{},
            .agent_step_limit = 4,
            .max_tool_result_bytes = 1024 * 1024,
            .fast_mode = false,
            .ultrafast_mode = true,
            .effort = .auto,
            .first_call_tool_choice = .auto,
            .permission_mode = .ask,
            .permission_rules = .{},
            .session_rt = .{ .max_history_turns = 8 },
        }, null);
    }

    /// Selects `session`'s provider as a prompt's ultrafast check does, under the
    /// session's settings lock, and returns the id of the definition it used.
    fn selectSessionProvider(self: *ProviderProfileFixture, session: *server.ActiveSessionState) []const u8 {
        session.settings_mutex.lockUncancelable(io_mod.getIo());
        defer session.settings_mutex.unlock(io_mod.getIo());
        self.seen_len = 0;
        _ = ultrafastPromptAllowed(&self.host, session);
        return self.seen_id[0..self.seen_len];
    }

    fn noteDefinition(raw: ?*anyopaque, definition: *const @import("../libfx/model/model.zig").configured_provider.Definition) provider_set.Bundle {
        const self: *ProviderProfileFixture = @ptrCast(@alignCast(raw.?));
        const len = @min(definition.id.len, self.seen_id.len);
        @memcpy(self.seen_id[0..len], definition.id[0..len]);
        self.seen_len = len;
        return .{};
    }

    fn answerCatalog(_: ?*anyopaque, alloc: Allocator, input: gateway_model_catalog.FetchInput) Allocator.Error!gateway_model_catalog.ProviderResult {
        if (input.connected) |connected| connected.store(true, .release);
        var entries: std.ArrayList(gateway_model_catalog.ModelCatalogEntry) = .empty;
        errdefer gateway_model_catalog.freeModelCatalog(alloc, &entries);
        const id = try alloc.dupe(u8, "test-model");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try entries.append(alloc, .{ .id = id, .model_type = model_type });
        return .{ .catalog = entries };
    }
};

test "a session keeps the custom providers it opened with after another client's connection ends" {
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);
    try std.testing.expectEqualStrings("local", fixture.selectSessionProvider(session));

    // A second client initializes on the same host and leaves.
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    second.deinit();

    try std.testing.expectEqualStrings("local", fixture.selectSessionProvider(session));
}

/// Initializes the connections in `states` one after another on its own
/// thread, while the test's thread reads; the test ends them afterwards.
const ConnectLoop = struct {
    fixture: *ProviderProfileFixture,
    states: []server.ServerState,
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *ConnectLoop) void {
        for (self.states) |*state| {
            self.fixture.connect(std.testing.allocator, state) catch {
                self.failed.store(true, .seq_cst);
                return;
            };
            _ = self.done.fetchAdd(1, .seq_cst);
        }
    }

    fn deinit(self: *ConnectLoop) void {
        for (self.states[0..self.done.load(.seq_cst)]) |*state| state.deinit();
    }
};

test "another client's initialize leaves a session's custom providers alone while its prompt reads them" {
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);

    var states: [8]server.ServerState = undefined;
    var loop = ConnectLoop{ .fixture = &fixture, .states = &states };
    const thread = try std.Thread.spawn(.{}, ConnectLoop.run, .{&loop});
    while (loop.done.load(.seq_cst) < states.len and !loop.failed.load(.seq_cst)) {
        try std.testing.expectEqualStrings("local", fixture.selectSessionProvider(session));
    }
    thread.join();
    defer loop.deinit();
    try std.testing.expect(!loop.failed.load(.seq_cst));
}

test "another client's initialize starts the catalog's first load under the catalog lock" {
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);
    // A Gateway session, so its refresh reads no custom provider.
    session.provider = .gateway;

    var states: [8]server.ServerState = undefined;
    var loop = ConnectLoop{ .fixture = &fixture, .states = &states };
    const thread = try std.Thread.spawn(.{}, ConnectLoop.run, .{&loop});
    while (loop.done.load(.seq_cst) < states.len and !loop.failed.load(.seq_cst)) {
        // Each refresh is due, so each one adopts a new catalog under the catalog lock.
        try server.loadCatalogForSession(&first, session);
    }
    thread.join();
    defer loop.deinit();
    try std.testing.expect(!loop.failed.load(.seq_cst));
}

/// Reads its session's model capabilities through a turn's own settings, as a
/// turn's model calls do, one new turn after another until `stop` is set.
const TurnReader = struct {
    host: *server.Host,
    session: *server.ActiveSessionState,
    stop: std.atomic.Value(bool) = .init(false),
    turns: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *TurnReader) void {
        const alloc = std.testing.allocator;
        while (!self.stop.load(.seq_cst)) {
            var turn_settings = blk: {
                self.session.settings_mutex.lockUncancelable(io_mod.getIo());
                defer self.session.settings_mutex.unlock(io_mod.getIo());
                break :blk TurnSettings.capture(alloc, self.session) catch {
                    self.failed.store(true, .seq_cst);
                    return;
                };
            };
            defer turn_settings.deinit(alloc);
            var ctx = AcpContext{
                .alloc = alloc,
                .host = self.host,
                .session = self.session,
                .turn = &turn_settings,
                .session_id = self.session.session_id,
                .updates = turnUpdates(alloc, self.session, self.session.session_id),
            };
            defer ctx.deinitPublishedToolCalls();
            _ = availableModelCapabilities(&ctx, turn_settings.model);
            _ = self.turns.fetchAdd(1, .seq_cst);
        }
    }

    /// Reads the definition it is handed, as a custom provider's factory does,
    /// for a provider whose catalog answers at once.
    fn readDefinition(_: ?*anyopaque, definition: *const @import("../libfx/model/model.zig").configured_provider.Definition) provider_set.Bundle {
        var sum: u8 = 0;
        for (definition.id) |byte| sum +%= byte;
        std.mem.doNotOptimizeAway(sum);
        return .{ .model_catalog = .{ .fetch_fn = ProviderProfileFixture.answerCatalog } };
    }
};

test "a turn keeps the custom providers it started with while session/set_config_option changes the provider" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    // New sessions start on `local`, which has a saved model.
    try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data =
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}}},"provider":"local","models":{"local":"test-model"}}
    });
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    fixture.host.cfg.provider_set.configured_fn = TurnReader.readDefinition;
    var state: server.ServerState = undefined;
    try fixture.connect(alloc, &state);
    defer state.deinit();
    const new_params = try alloc.print("{{\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{fixture.workspace});
    defer alloc.free(new_params);
    var new_msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/new", .params_raw = new_params };
    try server.dispatch(&state, alloc, &new_msg);
    const session = server.firstSession(&state).?;
    try std.testing.expect(session.provider == .configured);

    var reader = TurnReader{ .host = &fixture.host, .session = session };
    const thread = try std.Thread.spawn(.{}, TurnReader.run, .{&reader});
    defer thread.join();
    defer reader.stop.store(true, .seq_cst);
    while (reader.turns.load(.seq_cst) == 0 and !reader.failed.load(.seq_cst)) std.Thread.yield() catch {};
    var switches: usize = 0;
    while (switches < 16 and !reader.failed.load(.seq_cst)) : (switches += 1) {
        const to_gateway = switches % 2 == 0;
        const params = try alloc.print("{{\"sessionId\":\"{s}\",\"configId\":\"provider\",\"value\":\"{s}\"}}", .{ session.session_id, if (to_gateway) "gateway" else "local" });
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = 3 }, .method = "session/set_config_option", .params_raw = params };
        try server.dispatch(&state, alloc, &msg);
        // Only this thread changes the provider.
        try std.testing.expectEqual(to_gateway, session.provider == .gateway);
    }
    try std.testing.expect(!reader.failed.load(.seq_cst));
}

/// Blocks until `flag` is set or `limit_ms` passes, and says which.
fn awaitFlagForCatalogTest(flag: *const std.atomic.Value(bool), limit_ms: i64) bool {
    const started_ms = gateway_model_catalog.clockMs();
    while (!flag.load(.seq_cst)) {
        if (gateway_model_catalog.clockMs() - started_ms >= limit_ms) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return true;
}

/// Joins `thread` once `done` is set. A thread still running at `limit_ms` ends
/// the test process with a message, so no test waits without a deadline.
fn joinCatalogThreadWithin(thread: std.Thread, done: *const std.atomic.Value(bool), limit_ms: i64) void {
    if (!awaitFlagForCatalogTest(done, limit_ms)) {
        std.debug.panic("a catalog test thread still ran after {d} ms", .{limit_ms});
    }
    thread.join();
}

/// A Gateway catalog for the catalog-wait tests. Once `armed`, its load connects
/// at once and holds its answer until `release` is set. Every load is due,
/// because the refresh interval is 0.
const GatedCatalogForTest = struct {
    armed: std.atomic.Value(bool) = .init(false),
    connected: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn fetch(raw: ?*anyopaque, alloc: Allocator, input: gateway_model_catalog.FetchInput) Allocator.Error!gateway_model_catalog.ProviderResult {
        const self: *GatedCatalogForTest = @ptrCast(@alignCast(raw.?));
        if (self.armed.load(.seq_cst)) {
            if (input.connected) |connected| connected.store(true, .release);
            self.connected.store(true, .seq_cst);
            while (!self.release.load(.seq_cst)) {
                if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
                io_mod.sleep(std.time.ns_per_ms);
            }
        }
        var entries: std.ArrayList(gateway_model_catalog.ModelCatalogEntry) = .empty;
        errdefer gateway_model_catalog.freeModelCatalog(alloc, &entries);
        const id = try alloc.dupe(u8, "openai/gpt-5.5");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try entries.append(alloc, .{ .id = id, .model_type = model_type });
        return .{ .catalog = entries };
    }
};

/// Sends `session/new` on one connection, on its own thread.
const NewSessionForCatalogTest = struct {
    state: *server.ServerState,
    cwd: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *NewSessionForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        const alloc = std.testing.allocator;
        const params = alloc.print("{{\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{self.cwd}) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "session/new", .params_raw = params };
        server.dispatch(self.state, alloc, &msg) catch self.failed.store(true, .seq_cst);
    }
};

/// Sends `session/set_config_option` for `provider` on one session, on its own thread.
const SwitchProviderForCatalogTest = struct {
    state: *server.ServerState,
    session_id: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *SwitchProviderForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        const alloc = std.testing.allocator;
        const params = alloc.print("{{\"sessionId\":\"{s}\",\"configId\":\"provider\",\"value\":\"local\"}}", .{self.session_id}) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = 3 }, .method = "session/set_config_option", .params_raw = params };
        server.dispatch(self.state, alloc, &msg) catch self.failed.store(true, .seq_cst);
    }
};

/// Keeps the frames one connection writes, for a test to print on failure.
const FrameCaptureForCatalogTest = struct {
    alloc: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *FrameCaptureForCatalogTest = @ptrCast(@alignCast(raw.?));
        try self.buf.appendSlice(self.alloc, frame);
    }
};

/// The configured provider the catalog-wait tests switch to: its catalog answers
/// with a model name no gated load returns.
const ConfiguredCatalogForTest = struct {
    fn bundle(_: ?*anyopaque, _: *const @import("../libfx/model/model.zig").configured_provider.Definition) provider_set.Bundle {
        return .{ .model_catalog = .{ .fetch_fn = fresh, .reports_connection = true, .refresh_interval_ms = 0 } };
    }

    fn fresh(_: ?*anyopaque, alloc: Allocator, _: gateway_model_catalog.FetchInput) Allocator.Error!gateway_model_catalog.ProviderResult {
        var entries: std.ArrayList(gateway_model_catalog.ModelCatalogEntry) = .empty;
        errdefer gateway_model_catalog.freeModelCatalog(alloc, &entries);
        const id = try alloc.dupe(u8, "openai/fresh");
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        try entries.append(alloc, .{ .id = id, .model_type = model_type });
        return .{ .catalog = entries };
    }
};

/// The configured provider whose catalog fetch is gated, so a switch to it waits on the fetch.
const GatedConfiguredForTest = struct {
    fn bundle(raw: ?*anyopaque, _: *const @import("../libfx/model/model.zig").configured_provider.Definition) provider_set.Bundle {
        return .{ .model_catalog = .{ .context = raw, .fetch_fn = GatedCatalogForTest.fetch, .reports_connection = true, .refresh_interval_ms = 0 } };
    }
};

/// Sends `session/set_config_option` for `provider` on a session, on its own thread,
/// with the value the session already has: it takes the session's settings and answers.
const SameProviderForCatalogTest = struct {
    state: *server.ServerState,
    session_id: []const u8,
    value: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *SameProviderForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        const alloc = std.testing.allocator;
        const params = alloc.print("{{\"sessionId\":\"{s}\",\"configId\":\"provider\",\"value\":\"{s}\"}}", .{ self.session_id, self.value }) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/set_config_option", .params_raw = params };
        server.dispatch(self.state, alloc, &msg) catch self.failed.store(true, .seq_cst);
    }
};

test "an unrelated request on another connection does not wait for a catalog load in flight" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    fixture.host.cfg.provider_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    defer second.deinit();

    // The second connection's session is opened before the gate closes.
    var opened = NewSessionForCatalogTest{ .state = &second, .cwd = fixture.workspace };
    const opened_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&opened});
    joinCatalogThreadWithin(opened_thread, &opened.done, 5_000);
    if (opened.failed.load(.seq_cst)) return error.SessionNewFailed;
    const second_session = server.firstSession(&second) orelse return error.SessionNewFailed;

    // The first connection's load for the Gateway key is gated.
    gated.armed.store(true, .seq_cst);
    var first_new = NewSessionForCatalogTest{ .state = &first, .cwd = fixture.workspace };
    const first_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&first_new});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
        return error.FirstLoadNeverConnected;
    }

    // An unrelated request on the second connection, for another session, must answer at once.
    var unrelated = SameProviderForCatalogTest{ .state = &second, .session_id = second_session.session_id, .value = "gateway" };
    const unrelated_thread = try std.Thread.spawn(.{}, SameProviderForCatalogTest.run, .{&unrelated});
    const answered_during_load = awaitFlagForCatalogTest(&unrelated.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
    joinCatalogThreadWithin(unrelated_thread, &unrelated.done, 5_000);
    if (!answered_during_load) return error.UnrelatedRequestWaitedForLoad;
    if (first_new.failed.load(.seq_cst) or unrelated.failed.load(.seq_cst)) return error.SessionNewFailed;
}

/// Runs `ProviderProfileFixture.connect`, which sends `initialize`, on its own thread.
const ConnectForCatalogTest = struct {
    fixture: *ProviderProfileFixture,
    state: *server.ServerState,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *ConnectForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        self.fixture.connect(std.testing.allocator, self.state) catch self.failed.store(true, .seq_cst);
    }
};

/// A session/set_config_option for any config id, as the catalog-wait tests drive it.
const ConfigForCatalogTest = struct {
    state: *server.ServerState,
    session_id: []const u8,
    config_id: []const u8,
    value: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *ConfigForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        const alloc = std.testing.allocator;
        const params = alloc.print("{{\"sessionId\":\"{s}\",\"configId\":\"{s}\",\"value\":\"{s}\"}}", .{ self.session_id, self.config_id, self.value }) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = 4 }, .method = "session/set_config_option", .params_raw = params };
        server.dispatch(self.state, alloc, &msg) catch self.failed.store(true, .seq_cst);
    }
};

/// A turn's model capability lookup, as the turn makes it, on its own thread.
const TurnCapabilitiesForCatalogTest = struct {
    host: *server.Host,
    session: *server.ActiveSessionState,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *TurnCapabilitiesForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const alloc = arena_state.allocator();
        var turn_settings = TurnSettings.capture(alloc, self.session) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer turn_settings.deinit(alloc);
        var ctx = AcpContext{
            .alloc = alloc,
            .host = self.host,
            .session = self.session,
            .turn = &turn_settings,
            .session_id = "session_1",
            .updates = turnUpdates(alloc, self.session, "session_1"),
        };
        defer ctx.deinitPublishedToolCalls();
        _ = resolveModelCapabilities(&ctx, alloc, "openai/gpt-5.5") catch self.failed.store(true, .seq_cst);
    }
};

test "a catalog load whose thread cannot start is fetched by its own request, and an unrelated request answers during that fetch" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    fixture.host.cfg.provider_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    defer second.deinit();

    var opened = NewSessionForCatalogTest{ .state = &second, .cwd = fixture.workspace };
    const opened_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&opened});
    joinCatalogThreadWithin(opened_thread, &opened.done, 5_000);
    if (opened.failed.load(.seq_cst)) return error.SessionNewFailed;
    const second_session = server.firstSession(&second) orelse return error.SessionNewFailed;

    // The first connection's load is the first load, and its thread cannot start.
    gateway_provider.test_load_spawn_fails = true;
    defer gateway_provider.test_load_spawn_fails = false;
    gated.armed.store(true, .seq_cst);
    var first_new = NewSessionForCatalogTest{ .state = &first, .cwd = fixture.workspace };
    const first_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&first_new});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
        return error.FirstLoadNeverConnected;
    }

    var unrelated = SameProviderForCatalogTest{ .state = &second, .session_id = second_session.session_id, .value = "gateway" };
    const unrelated_thread = try std.Thread.spawn(.{}, SameProviderForCatalogTest.run, .{&unrelated});
    const answered_during_fetch = awaitFlagForCatalogTest(&unrelated.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
    joinCatalogThreadWithin(unrelated_thread, &unrelated.done, 5_000);
    if (!answered_during_fetch) return error.UnrelatedRequestWaitedForFetch;
    if (first_new.failed.load(.seq_cst)) return error.SessionNewFailed;
    const entries = fixture.host.capability_resolver.catalogEntries() orelse return error.ListNotLoaded;
    if (entries.len != 1 or !std.mem.eql(u8, entries[0].id, "openai/gpt-5.5")) return error.ListNotLoaded;
}

test "a config change joins a cold catalog load in flight and lists its models" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    fixture.host.cfg.provider_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    defer second.deinit();

    var opened = NewSessionForCatalogTest{ .state = &second, .cwd = fixture.workspace };
    const opened_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&opened});
    joinCatalogThreadWithin(opened_thread, &opened.done, 5_000);
    if (opened.failed.load(.seq_cst)) return error.SessionNewFailed;
    const second_session = server.firstSession(&second) orelse return error.SessionNewFailed;

    // The catalog is cold: its list is dropped, so the first connection's load is the first load.
    fixture.host.capability_resolver.state = .idle;
    gated.armed.store(true, .seq_cst);
    var first_new = NewSessionForCatalogTest{ .state = &first, .cwd = fixture.workspace };
    const first_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&first_new});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
        return error.FirstLoadNeverConnected;
    }

    var reply = FrameCaptureForCatalogTest{ .alloc = alloc };
    defer reply.buf.deinit(alloc);
    second.writer = frame_writer.Writer.initCallback(&reply, FrameCaptureForCatalogTest.write);
    var config = ConfigForCatalogTest{ .state = &second, .session_id = second_session.session_id, .config_id = "fast", .value = "false" };
    const config_thread = try std.Thread.spawn(.{}, ConfigForCatalogTest.run, .{&config});
    const answered_during_load = awaitFlagForCatalogTest(&config.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
    joinCatalogThreadWithin(config_thread, &config.done, 5_000);
    if (answered_during_load) return error.ConfigChangeDidNotJoinColdLoad;
    if (config.failed.load(.seq_cst)) return error.ConfigChangeFailed;
    if (std.mem.find(u8, reply.buf.items, "openai/gpt-5.5") == null) return error.ConfigReplyMissingModels;
}

test "an unrelated request answers while initialize waits for the first catalog load" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    fixture.host.cfg.provider_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    defer second.deinit();
    var opened = NewSessionForCatalogTest{ .state = &second, .cwd = fixture.workspace };
    const opened_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&opened});
    joinCatalogThreadWithin(opened_thread, &opened.done, 5_000);
    if (opened.failed.load(.seq_cst)) return error.SessionNewFailed;
    const second_session = server.firstSession(&second) orelse return error.SessionNewFailed;

    // The catalog is cold, and the start override makes initialize read it, so initialize waits for the first load.
    fixture.host.capability_resolver.state = .idle;
    fixture.host.cfg.effort_override = "high";
    gated.armed.store(true, .seq_cst);
    var first: server.ServerState = undefined;
    var connect = ConnectForCatalogTest{ .fixture = &fixture, .state = &first };
    const connect_thread = try std.Thread.spawn(.{}, ConnectForCatalogTest.run, .{&connect});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(connect_thread, &connect.done, 5_000);
        return error.InitializeNeverConnected;
    }

    var unrelated = SameProviderForCatalogTest{ .state = &second, .session_id = second_session.session_id, .value = "gateway" };
    const unrelated_thread = try std.Thread.spawn(.{}, SameProviderForCatalogTest.run, .{&unrelated});
    const answered_during_wait = awaitFlagForCatalogTest(&unrelated.done, 2_000);
    const initialize_still_waiting = !connect.done.load(.seq_cst);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(connect_thread, &connect.done, 5_000);
    joinCatalogThreadWithin(unrelated_thread, &unrelated.done, 5_000);
    if (!initialize_still_waiting) return error.InitializeDidNotWait;
    if (!answered_during_wait) return error.UnrelatedRequestWaitedForInitialize;
    first.deinit();
}

test "an unrelated request answers while a turn waits for its model capabilities from a cold catalog" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    fixture.host.cfg.provider_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    defer second.deinit();

    var opened = NewSessionForCatalogTest{ .state = &first, .cwd = fixture.workspace };
    const opened_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&opened});
    joinCatalogThreadWithin(opened_thread, &opened.done, 5_000);
    if (opened.failed.load(.seq_cst)) return error.SessionNewFailed;
    const first_session = server.firstSession(&first) orelse return error.SessionNewFailed;
    var second_opened = NewSessionForCatalogTest{ .state = &second, .cwd = fixture.workspace };
    const second_opened_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&second_opened});
    joinCatalogThreadWithin(second_opened_thread, &second_opened.done, 5_000);
    if (second_opened.failed.load(.seq_cst)) return error.SessionNewFailed;
    const second_session = server.firstSession(&second) orelse return error.SessionNewFailed;

    // The catalog is cold: the turn's lookup makes the first load, and it waits for it.
    fixture.host.capability_resolver.state = .idle;
    gated.armed.store(true, .seq_cst);
    var turn = TurnCapabilitiesForCatalogTest{ .host = &fixture.host, .session = first_session };
    const turn_thread = try std.Thread.spawn(.{}, TurnCapabilitiesForCatalogTest.run, .{&turn});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(turn_thread, &turn.done, 5_000);
        return error.FirstLoadNeverConnected;
    }

    var unrelated = SameProviderForCatalogTest{ .state = &second, .session_id = second_session.session_id, .value = "gateway" };
    const unrelated_thread = try std.Thread.spawn(.{}, SameProviderForCatalogTest.run, .{&unrelated});
    const answered_during_wait = awaitFlagForCatalogTest(&unrelated.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(turn_thread, &turn.done, 5_000);
    joinCatalogThreadWithin(unrelated_thread, &unrelated.done, 5_000);
    if (!answered_during_wait) return error.UnrelatedRequestWaitedForTurn;
    if (turn.failed.load(.seq_cst)) return error.TurnCapabilitiesFailed;
}

test "a provider switch during a catalog load neither waits for the load nor is overwritten by it" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    // The configured provider needs a saved model; a default provider stays the Gateway.
    try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data =
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}}},"models":{"local":"test-model"}}
    });
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    var catalog_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    catalog_set.configured_fn = ConfiguredCatalogForTest.bundle;
    fixture.host.cfg.provider_set = catalog_set;
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    var second: server.ServerState = undefined;
    try fixture.connect(alloc, &second);
    defer second.deinit();

    // The session that switches its provider is opened before the gate closes.
    var second_new = NewSessionForCatalogTest{ .state = &second, .cwd = fixture.workspace };
    const second_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&second_new});
    joinCatalogThreadWithin(second_thread, &second_new.done, 5_000);
    if (second_new.failed.load(.seq_cst)) return error.SessionNewFailed;
    const switching = server.firstSession(&second) orelse return error.SessionNewFailed;

    gated.armed.store(true, .seq_cst);
    var first_new = NewSessionForCatalogTest{ .state = &first, .cwd = fixture.workspace };
    const first_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&first_new});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
        return error.FirstLoadNeverConnected;
    }

    var reply = FrameCaptureForCatalogTest{ .alloc = alloc };
    defer reply.buf.deinit(alloc);
    second.writer = frame_writer.Writer.initCallback(&reply, FrameCaptureForCatalogTest.write);
    var switch_answer = SwitchProviderForCatalogTest{ .state = &second, .session_id = switching.session_id };
    const switch_thread = try std.Thread.spawn(.{}, SwitchProviderForCatalogTest.run, .{&switch_answer});
    // The switch must finish while the first load still waits.
    const switched_during_load = awaitFlagForCatalogTest(&switch_answer.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(first_thread, &first_new.done, 5_000);
    joinCatalogThreadWithin(switch_thread, &switch_answer.done, 5_000);
    if (!switched_during_load) return error.ProviderSwitchWaitedForLoad;
    if (switch_answer.failed.load(.seq_cst)) return error.ProviderSwitchFailed;
    if (switching.provider != .configured) {
        std.debug.print("switch reply: {s}\n", .{reply.buf.items});
        return error.ProviderSwitchDidNotApply;
    }
    // The first load's gateway answer must not replace the switched provider's catalog.
    const installed = fixture.host.capability_resolver.catalogEntries() orelse return error.StaleLoadOverwroteSwitchedCatalog;
    if (!std.mem.eql(u8, installed[0].id, "openai/fresh")) return error.StaleLoadOverwroteSwitchedCatalog;
    // The switch's own answer lists the new provider's models, not the gated load's.
    if (std.mem.find(u8, reply.buf.items, "openai/fresh") == null) {
        std.debug.print("switch reply: {s}\n", .{reply.buf.items});
        return error.SwitchAnswerMissingNewModels;
    }
}

test "a provider switch that fetches its catalog does not hold its session's settings through the fetch" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data =
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}}},"models":{"local":"test-model"}}
    });
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var gated = GatedCatalogForTest{};
    var catalog_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gated,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    catalog_set.configured_fn = GatedConfiguredForTest.bundle;
    catalog_set.configured_context = &gated;
    fixture.host.cfg.provider_set = catalog_set;
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    var created = NewSessionForCatalogTest{ .state = &first, .cwd = fixture.workspace };
    const created_thread = try std.Thread.spawn(.{}, NewSessionForCatalogTest.run, .{&created});
    joinCatalogThreadWithin(created_thread, &created.done, 5_000);
    if (created.failed.load(.seq_cst)) return error.SessionNewFailed;
    const session = server.firstSession(&first) orelse return error.SessionNewFailed;

    // The switch's catalog fetch is the next one, and it waits on the gate.
    gated.armed.store(true, .seq_cst);
    var switch_answer = SwitchProviderForCatalogTest{ .state = &first, .session_id = session.session_id };
    const switch_thread = try std.Thread.spawn(.{}, SwitchProviderForCatalogTest.run, .{&switch_answer});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(switch_thread, &switch_answer.done, 5_000);
        return error.SwitchFetchNeverConnected;
    }

    // Another request on the same session reads its settings while the fetch waits.
    var same = SameProviderForCatalogTest{ .state = &first, .session_id = session.session_id, .value = "gateway" };
    const same_thread = try std.Thread.spawn(.{}, SameProviderForCatalogTest.run, .{&same});
    const answered_during_fetch = awaitFlagForCatalogTest(&same.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(switch_thread, &switch_answer.done, 5_000);
    joinCatalogThreadWithin(same_thread, &same.done, 5_000);
    if (!answered_during_fetch) return error.SameSessionRequestWaitedForFetch;
    if (switch_answer.failed.load(.seq_cst) or same.failed.load(.seq_cst)) return error.SwitchOrSameRequestFailed;
}

/// Opens a Gateway session on `state` that another connection can load.
fn openSharedGatewaySessionForCatalogTest(state: *server.ServerState, alloc: Allocator) !*server.ActiveSessionState {
    const session_id = try alloc.dupe(u8, "session_shared");
    errdefer alloc.free(session_id);
    const model = try alloc.dupe(u8, "openai/gpt-5.5");
    errdefer alloc.free(model);
    return server.openSession(state, .{
        .session_id = session_id,
        .model = model,
        .mode = "normal",
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = 4,
        .max_tool_result_bytes = 1024 * 1024,
        .fast_mode = false,
        .ultrafast_mode = true,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 8 },
    }, null);
}

/// Sends `session/load` for a session another connection has open, on its own thread.
const FollowForCatalogTest = struct {
    state: *server.ServerState,
    session_id: []const u8,
    cwd: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *FollowForCatalogTest) void {
        defer self.done.store(true, .seq_cst);
        const alloc = std.testing.allocator;
        const params = alloc.print("{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ self.session_id, self.cwd }) catch {
            self.failed.store(true, .seq_cst);
            return;
        };
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = 5 }, .method = "session/load", .params_raw = params };
        server.dispatch(self.state, alloc, &msg) catch self.failed.store(true, .seq_cst);
    }
};

test "a follower connection's session/load does not wait for a provider switch's catalog fetch" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data =
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}}},"models":{"local":"test-model"}}
    });
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    // Only the switch's fetch is gated. The Gateway catalog has its own gate,
    // which stays open: the session's first load and the follower's due
    // refresh of it answer at once, whenever their threads run.
    var gateway_catalog = GatedCatalogForTest{};
    var gated = GatedCatalogForTest{};
    var catalog_set = provider_set.gateway_only(.{ .model_catalog = .{
        .context = &gateway_catalog,
        .fetch_fn = GatedCatalogForTest.fetch,
        .reports_connection = true,
        .refresh_interval_ms = 0,
    } });
    catalog_set.configured_fn = GatedConfiguredForTest.bundle;
    catalog_set.configured_context = &gated;
    fixture.host.cfg.provider_set = catalog_set;
    // The switch's gate closes before the owner's initialize starts the
    // catalog's first load on its own thread, so the test holds whichever order
    // that thread takes.
    gated.armed.store(true, .seq_cst);
    var owner: server.ServerState = undefined;
    try fixture.connect(alloc, &owner);
    defer owner.deinit();
    owner.connection_id = 1;
    var follower: server.ServerState = undefined;
    try fixture.connect(alloc, &follower);
    defer follower.deinit();
    follower.connection_id = 2;
    var reply = FrameCaptureForCatalogTest{ .alloc = alloc };
    defer reply.buf.deinit(alloc);
    follower.writer = frame_writer.Writer.initCallback(&reply, FrameCaptureForCatalogTest.write);

    // The owner opens the session the way a shared session is opened, so a follower can load it.
    const session = try openSharedGatewaySessionForCatalogTest(&owner, alloc);

    // The owner's switch fetches the configured catalog, and the fetch waits on the gate.
    var switch_answer = SwitchProviderForCatalogTest{ .state = &owner, .session_id = session.session_id };
    const switch_thread = try std.Thread.spawn(.{}, SwitchProviderForCatalogTest.run, .{&switch_answer});
    if (!awaitFlagForCatalogTest(&gated.connected, 5_000)) {
        gated.release.store(true, .seq_cst);
        joinCatalogThreadWithin(switch_thread, &switch_answer.done, 5_000);
        return error.SwitchFetchNeverConnected;
    }

    // The follower connection loads the same session while the fetch waits.
    var follow = FollowForCatalogTest{ .state = &follower, .session_id = session.session_id, .cwd = fixture.workspace };
    const follow_thread = try std.Thread.spawn(.{}, FollowForCatalogTest.run, .{&follow});
    const answered_during_fetch = awaitFlagForCatalogTest(&follow.done, 2_000);
    gated.release.store(true, .seq_cst);
    joinCatalogThreadWithin(switch_thread, &switch_answer.done, 5_000);
    joinCatalogThreadWithin(follow_thread, &follow.done, 5_000);
    if (!answered_during_fetch) return error.FollowerLoadWaitedForFetch;
    if (follow.failed.load(.seq_cst) or std.mem.find(u8, reply.buf.items, "\"error\"") != null) {
        std.debug.print("follow reply: {s}\n", .{reply.buf.items});
        return error.FollowerLoadRefused;
    }
}

/// Sends `initialize` on each connection in `states`, and then `then` on one
/// that initialized, one connection after another on its own thread. It
/// ignores the answers: a start override that the catalog rejects fails
/// `initialize` after reading the catalog.
const InitializeLoop = struct {
    fixture: *ProviderProfileFixture,
    states: []server.ServerState,
    then: ?[]const u8 = null,
    then_params: []const u8 = "",
    done: std.atomic.Value(usize) = .init(0),

    fn run(self: *InitializeLoop) void {
        const alloc = std.testing.allocator;
        for (self.states) |*state| {
            state.* = .{ .alloc = alloc, .host = &self.fixture.host, .writer = frame_writer.Writer.initCallback(null, discardFrameForTest) };
            var msg = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "initialize", .params_raw = "{\"protocolVersion\":1}" };
            server.dispatch(state, alloc, &msg) catch {};
            if (self.then) |method| if (state.initialized) {
                var next = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = method, .params_raw = self.then_params };
                server.dispatch(state, alloc, &next) catch {};
            };
            _ = self.done.fetchAdd(1, .seq_cst);
        }
    }

    fn deinit(self: *InitializeLoop) void {
        for (self.states[0..self.done.load(.seq_cst)]) |*state| state.deinit();
    }

    /// Runs the loop while `first`'s Gateway session refreshes the catalog,
    /// which is due at each refresh, so each refresh adopts a new catalog
    /// under the catalog lock and frees the one before.
    fn runBesideRefreshes(self: *InitializeLoop, first: *server.ServerState, session: *server.ActiveSessionState) !void {
        session.provider = .gateway;
        const thread = try std.Thread.spawn(.{}, InitializeLoop.run, .{self});
        defer thread.join();
        while (self.done.load(.seq_cst) < self.states.len) {
            try server.loadCatalogForSession(first, session);
        }
    }
};

test "another client's fast start override checks its start model under the catalog lock" {
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);

    // Read at `initialize` by the start model check and by the fast override.
    fixture.host.cfg.fast_override = true;
    var states: [8]server.ServerState = undefined;
    var loop = InitializeLoop{ .fixture = &fixture, .states = &states };
    defer loop.deinit();
    try loop.runBesideRefreshes(&first, session);
}

/// A catalog whose model lists two reasoning efforts, which the effort
/// override's check reads from the catalog itself.
fn answerCatalogWithEfforts(_: ?*anyopaque, alloc: Allocator, input: gateway_model_catalog.FetchInput) Allocator.Error!gateway_model_catalog.ProviderResult {
    if (input.connected) |connected| connected.store(true, .release);
    var entries: std.ArrayList(gateway_model_catalog.ModelCatalogEntry) = .empty;
    errdefer gateway_model_catalog.freeModelCatalog(alloc, &entries);
    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(alloc);
    try efforts.appendSlice(alloc, &.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") });
    const id = try alloc.dupe(u8, "test-model");
    errdefer alloc.free(id);
    const model_type = try alloc.dupe(u8, "language");
    errdefer alloc.free(model_type);
    try entries.append(alloc, .{ .id = id, .model_type = model_type, .has_reasoning = true, .reasoning_efforts = efforts });
    return .{ .catalog = entries };
}

test "another client's effort start override reads the catalog's effort list under the catalog lock" {
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.cfg.provider_set.gateway.model_catalog.?.fetch_fn = answerCatalogWithEfforts;
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);

    fixture.host.cfg.effort_override = "high";
    var states: [8]server.ServerState = undefined;
    var loop = InitializeLoop{ .fixture = &fixture, .states = &states };
    defer loop.deinit();
    try loop.runBesideRefreshes(&first, session);
}

test "another client's ultrafast start override reads the catalog under the catalog lock" {
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);

    fixture.host.cfg.ultrafast_override = true;
    var states: [8]server.ServerState = undefined;
    var loop = InitializeLoop{ .fixture = &fixture, .states = &states };
    defer loop.deinit();
    try loop.runBesideRefreshes(&first, session);
}

test "another client's session/new waits for the catalog's first load under the catalog lock" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: ProviderProfileFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    fixture.host.store = try session_adapter.Store.open(fixture.host.alloc, fixture.home, image_snapshots.host);
    var first: server.ServerState = undefined;
    try fixture.connect(alloc, &first);
    defer first.deinit();
    const session = try fixture.openLocalSession(alloc, &first);

    const new_params = try alloc.print("{{\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{fixture.workspace});
    defer alloc.free(new_params);
    var states: [8]server.ServerState = undefined;
    var loop = InitializeLoop{ .fixture = &fixture, .states = &states, .then = "session/new", .then_params = new_params };
    defer loop.deinit();
    try loop.runBesideRefreshes(&first, session);
}

test "a tool context sends its turn's own copy of the sign-in" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };

    // What `runSubagentChild` passes: no grants, which the run replaces with
    // its admission's. Nothing is allocated here, so `std.testing.allocator`
    // would report a leak if this path copied the sign-in into memory nobody
    // frees.
    const tool_ctx = ctx.toolContextWithGrants(&.{}, ctx.session.permission_mode);
    try std.testing.expectEqualStrings(turn_settings.api_key, tool_ctx.api_key);
    try std.testing.expect(tool_ctx.api_key.ptr == turn_settings.api_key.ptr);
}

test "a refresh and a tool call share the session's sign-in" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };

    const Caller = struct {
        const rounds: usize = 100;
        /// Reads a key on every round and counts it: a call that fails is
        /// counted too, so a thread that stopped early shows in the round
        /// count instead of passing unseen.
        fn run(context: *AcpContext, a: Allocator, calls: *std.atomic.Value(usize), failures: *std.atomic.Value(usize)) void {
            for (0..rounds) |_| {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const tool_ctx = context.toolContext(arena.allocator()) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                if (tool_ctx.api_key.len == 0) {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                }
                _ = calls.fetchAdd(1, .monotonic);
            }
        }
    };
    const Adopter = struct {
        const rounds: usize = 100;
        fn run(host: *server.Host, active: *server.ActiveSessionState, a: Allocator, adopted: *std.atomic.Value(usize), failures: *std.atomic.Value(usize)) void {
            for (0..rounds) |_| {
                var credential: credentials.Credential = .{
                    .token = a.dupe(u8, "rotating-token") catch {
                        _ = failures.fetchAdd(1, .monotonic);
                        continue;
                    },
                    .source = .ai_gateway_api_key,
                };
                host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
                defer host.subagent_authority_mutex.unlock(io_mod.getIo());
                server.adoptSessionCredential(a, active, &credential);
                _ = adopted.fetchAdd(1, .monotonic);
            }
        }
    };
    var calls = std.atomic.Value(usize).init(0);
    var adopted = std.atomic.Value(usize).init(0);
    var failures = std.atomic.Value(usize).init(0);
    // Both threads join once when this block ends, so a failing assertion
    // below cannot join one twice.
    {
        const caller = try std.Thread.spawn(.{}, Caller.run, .{ &ctx, alloc, &calls, &failures });
        defer caller.join();
        const adopter = try std.Thread.spawn(.{}, Adopter.run, .{ state.host, session, alloc, &adopted, &failures });
        defer adopter.join();
    }
    // Both threads ran every round without a failure, so neither stopped early.
    try std.testing.expectEqual(Caller.rounds, calls.load(.monotonic));
    try std.testing.expectEqual(Adopter.rounds, adopted.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), failures.load(.monotonic));
}

test "a tool call keeps the sign-in a refresh replaces" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };

    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const tool_ctx = try ctx.toolContext(sign_in_arena.allocator());
    const started_with = try alloc.dupe(u8, tool_ctx.api_key);
    defer alloc.free(started_with);

    var refreshed: credentials.Credential = .{
        .token = try alloc.dupe(u8, "refreshed-token"),
        .source = .ai_gateway_api_key,
    };
    state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    server.adoptSessionCredential(alloc, session, &refreshed);
    state.host.subagent_authority_mutex.unlock(io_mod.getIo());

    // The call still sends the sign-in its turn started with, and the session
    // holds the new one.
    try std.testing.expectEqualStrings(started_with, tool_ctx.api_key);
    try std.testing.expectEqualStrings("refreshed-token", session.api_key);
}

/// Fills `state` in place with one open session, so the session's pointer to
/// it stays valid.
fn initTestAcpState(proc: *server.Host, state: *server.ServerState, alloc: Allocator, workspace_root: []const u8, mode: PermissionMode) !void {
    const owned_workspace = try alloc.dupe(u8, workspace_root);
    const api_key = alloc.dupe(u8, "test-api-key") catch |err| {
        alloc.free(owned_workspace);
        return err;
    };
    proc.cfg = testServerConfig();
    state.* = .{
        .alloc = alloc,
        .host = proc,
        .writer = frame_writer.Writer.init(),
        .launch = .{ .root = owned_workspace },
        .api_key = api_key,
        .credential_source = .ai_gateway_api_key,
    };
    errdefer state.deinit();
    const session_id = try alloc.dupe(u8, "session_1");
    errdefer alloc.free(session_id);
    const model = try alloc.dupe(u8, "test-model");
    errdefer alloc.free(model);
    _ = try server.openSession(state, .{
        .session_id = session_id,
        .model = model,
        .mode = "normal",
        .workspace_root = &.{},
        .api_key = &.{},
        .agent_step_limit = 4,
        .max_tool_result_bytes = 1024 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .first_call_tool_choice = .auto,
        .permission_mode = mode,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 8 },
    }, null);
}

test "ACP pending tool_call updates keep provider ids stable and dedupe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-tool-call.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    const call = ToolCall{
        .id = "provider_call_7",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"api_key\":\"secret-value\"}",
    };
    const first = try ctx.sendToolCallPending(alloc, call);
    const second = try ctx.sendToolCallPending(alloc, call);
    try std.testing.expectEqualStrings("provider_call_7", first);
    try std.testing.expect(first.ptr == second.ptr);
    _ = try ctx.sendToolCallPending(alloc, .{
        .id = "malformed_call",
        .name = "read_file",
        .arguments_json = "{",
        .argument_integrity = .malformed_json,
    });
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-tool-call.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var pending_count: usize = 0;
    var malformed_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        try std.testing.expectEqualStrings("tool_call", update.get("sessionUpdate").?.string);
        const call_id = update.get("toolCallId").?.string;
        if (std.mem.eql(u8, call_id, "provider_call_7")) {
            try std.testing.expectEqualStrings("shell", update.get("name").?.string);
            const raw_input = update.get("rawInput").?.object;
            try std.testing.expectEqualStrings("run", raw_input.get("action").?.string);
            try std.testing.expectEqualStrings("ls", raw_input.get("command").?.string);
            try std.testing.expectEqualStrings("[REDACTED]", raw_input.get("api_key").?.string);
            pending_count += 1;
        } else if (std.mem.eql(u8, call_id, "malformed_call")) {
            try std.testing.expect(update.get("rawInput") == null);
            malformed_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), pending_count);
    try std.testing.expectEqual(@as(usize, 1), malformed_count);
}

test "FXC-2296: sendToolCallPending allocation sweep returns OutOfMemory and never WriteFailed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-oom.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    const Sweep = struct {
        fn run(arena_alloc: Allocator, file: std.Io.File) !void {
            var test_host = server.testHost(std.testing.allocator);
            defer test_host.deinit();
            var state: server.ServerState = undefined;
            try initTestAcpState(&test_host, &state, std.testing.allocator, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = .{ .stdout = file };
            var turn_settings = try TurnSettings.capture(std.testing.allocator, server.firstSession(&state).?);
            defer turn_settings.deinit(std.testing.allocator);
            var ctx = AcpContext{
                .alloc = std.testing.allocator,
                .host = state.host,
                .session = server.firstSession(&state).?,
                .turn = &turn_settings,
                .session_id = "session_1",
                .updates = turnUpdates(std.testing.allocator, server.firstSession(&state).?, "session_1"),
            };
            defer ctx.deinitPublishedToolCalls();
            const call = ToolCall{
                .id = "subagent:worker:call_1",
                .name = "shell",
                .arguments_json = "{\"action\":\"run\",\"command\":\"ls\"}",
            };
            var arena_state = std.heap.ArenaAllocator.init(arena_alloc);
            defer arena_state.deinit();
            _ = ctx.sendToolCallPending(arena_state.allocator(), call) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{capture});
}

test "ACP provider search lifecycle publishes only public terminal updates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-provider-search.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_1" },
        .tool_name = "exa_search",
        .activity_kind = .read,
    } });
    const completed = types.ToolLifecycleEvent{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_1" },
        .outcome = .{ .kind = .completed, .summary = "Searched web" },
    } };
    try pushToolLifecycle(&ctx, completed);
    try pushToolLifecycle(&ctx, completed);
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_2" },
        .tool_name = "perplexity_search",
        .activity_kind = .read,
    } });
    const failed = types.ToolLifecycleEvent{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_2" },
        .outcome = .{ .kind = .failed, .summary = "perplexity_search failed: invalid JSON arguments" },
    } };
    try pushToolLifecycle(&ctx, failed);
    try pushToolLifecycle(&ctx, failed);
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_3" },
        .tool_name = "parallel_search",
        .activity_kind = .read,
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_3" },
        .outcome = .{ .kind = .cancelled, .summary = "Cancelled parallel_search" },
    } });
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_4" },
        .tool_name = "exa_search",
        .activity_kind = .read,
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_4" },
        .outcome = .{ .kind = .deferred, .summary = "Deferred exa_search" },
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "unknown_provider_search" },
        .outcome = .{ .kind = .failed, .summary = "exa_search failed" },
    } });
    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "read_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"README.md\"}",
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "read_1" },
        .outcome = .{ .kind = .completed, .summary = "Read README.md" },
    } });
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-provider-search.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var provider_pending: usize = 0;
    var provider_completed: usize = 0;
    var provider_failed: usize = 0;
    var read_pending: usize = 0;
    var read_completed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(std.mem.find(u8, line, "exa_search") == null);
        try std.testing.expect(std.mem.find(u8, line, "perplexity_search") == null);
        try std.testing.expect(std.mem.find(u8, line, "parallel_search") == null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        const call_id = update.get("toolCallId").?.string;
        const session_update = update.get("sessionUpdate").?.string;
        if (std.mem.eql(u8, call_id, "provider_search_1")) {
            if (std.mem.eql(u8, session_update, "tool_call")) {
                provider_pending += 1;
                try std.testing.expectEqualStrings("web_search", update.get("name").?.string);
                try std.testing.expectEqualStrings("Searching web", update.get("title").?.string);
                try std.testing.expectEqualStrings("search", update.get("kind").?.string);
                try std.testing.expectEqual(@as(usize, 0), update.get("rawInput").?.object.count());
            } else if (std.mem.eql(u8, session_update, "tool_call_update")) {
                provider_completed += 1;
                try std.testing.expectEqualStrings("completed", update.get("status").?.string);
                try std.testing.expectEqualStrings(
                    "Web search completed",
                    update.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string,
                );
            }
        } else if (std.mem.eql(u8, call_id, "provider_search_2") or
            std.mem.eql(u8, call_id, "provider_search_3"))
        {
            if (std.mem.eql(u8, session_update, "tool_call")) {
                provider_pending += 1;
            } else if (std.mem.eql(u8, session_update, "tool_call_update")) {
                provider_failed += 1;
                try std.testing.expectEqualStrings("failed", update.get("status").?.string);
                try std.testing.expectEqualStrings(
                    "Web search failed",
                    update.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string,
                );
            }
        } else if (std.mem.eql(u8, call_id, "provider_search_4")) {
            try std.testing.expectEqualStrings("tool_call", session_update);
            provider_pending += 1;
        } else if (std.mem.eql(u8, call_id, "read_1")) {
            if (std.mem.eql(u8, session_update, "tool_call")) read_pending += 1;
            if (std.mem.eql(u8, session_update, "tool_call_update")) read_completed += 1;
        } else {
            return error.TestUnexpectedToolCallId;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), provider_pending);
    try std.testing.expectEqual(@as(usize, 1), provider_completed);
    try std.testing.expectEqual(@as(usize, 2), provider_failed);
    try std.testing.expectEqual(@as(usize, 1), read_pending);
    try std.testing.expectEqual(@as(usize, 0), read_completed);
}

test "ACP rejection of a finished provider search sends no second card or update" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-rejected-search.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "streamed_search" },
        .tool_name = "exa_search",
        .activity_kind = .read,
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "streamed_search" },
        .outcome = .{ .kind = .failed, .summary = "Failed exa_search" },
    } });
    try recordToolCallRejected(&ctx, alloc, .{
        .id = "streamed_search",
        .name = "exa_search",
        .arguments_json = "{}",
    }, "Unsupported tool: exa_search", null, null);
    try recordToolCallRejected(&ctx, alloc, .{
        .id = "final_search",
        .provisional_id = "streamed_search",
        .name = "exa_search",
        .arguments_json = "{}",
    }, "Unsupported tool: exa_search", null, null);
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-rejected-search.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var updates: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        updates += 1;
        try std.testing.expect(std.mem.find(u8, line, "final_search") == null);
        try std.testing.expect(std.mem.find(u8, line, "exa_search") == null);
    }
    try std.testing.expectEqual(@as(usize, 2), updates);
}

test "ACP finishes each open tool-call card once when a turn is cancelled" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-cancelled-cards.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    for ([_][]const u8{ "ran", "skipped" }) |call_id| {
        try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
            .id = .{ .turn_id = 1, .call_id = call_id },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
            .arguments_json = "{\"path\":\"README.md\"}",
        } });
    }
    try ctx.updates.sendToolCallCompletedWithCommandResult("ran", "read", null);
    ctx.updates.finishOpenToolCalls("Cancelled");
    ctx.updates.finishOpenToolCalls("Cancelled");
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-cancelled-cards.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var finals: [2]usize = .{ 0, 0 };
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        if (!std.mem.eql(u8, update.get("sessionUpdate").?.string, "tool_call_update")) continue;
        const status = update.get("status").?.string;
        if (std.mem.eql(u8, update.get("toolCallId").?.string, "ran")) {
            try std.testing.expectEqualStrings("completed", status);
            finals[0] += 1;
        } else {
            try std.testing.expectEqualStrings("failed", status);
            try std.testing.expectEqualStrings(
                "Cancelled",
                update.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string,
            );
            finals[1] += 1;
        }
    }
    try std.testing.expectEqual([2]usize{ 1, 1 }, finals);
}

test "ACP propagateGrant stores deduped runtime session grants" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };

    try retainAcpGrant(&ctx, "run_command", "git status*", 0);
    try retainAcpGrant(&ctx, "run_command", "git status*", 0);
    try retainAcpGrant(&ctx, "write_file", "/tmp/workspace/**", 0);

    const session = server.firstSession(&state).?;
    try std.testing.expectEqual(@as(usize, 2), session.session_grants.len);
    try std.testing.expectEqualStrings("run_command", session.session_grants[0].tool_name);
    try std.testing.expectEqualStrings("git status*", session.session_grants[0].target_path);
    try std.testing.expectEqualStrings("write_file", session.session_grants[1].tool_name);

    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();
    const tool_ctx = try ctx.toolContext(arena);
    try std.testing.expectEqual(session.session_grants.len, tool_ctx.permission_grants.len);
    try std.testing.expect(tool_ctx.permission_grants.ptr != session.session_grants.ptr);
}

test "a subagent's model route is its own copy, which a switch of the session leaves as it was" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    const saved_key = session.api_key;
    const saved_account = session.account_id;
    defer {
        session.api_key = saved_key;
        session.account_id = saved_account;
    }
    const first_key = "first-key";
    const first_account = "first-account";
    session.provider = .codex;
    session.credential_source = .chatgpt_subscription;
    session.api_key = first_key;
    session.account_id = first_account;
    session.fast_mode = true;
    session.effort = .auto;

    // What a subagent's turn copies when it starts.
    var copy = blk: {
        session.settings_mutex.lockUncancelable(io_mod.getIo());
        defer session.settings_mutex.unlock(io_mod.getIo());
        break :blk try TurnSettings.capture(alloc, session);
    };
    defer copy.deinit(alloc);
    // The copy is in memory of its own, so a switch that frees the session's strings leaves it whole.
    try std.testing.expect(copy.api_key.ptr != first_key.ptr);
    try std.testing.expect(copy.model.ptr != session.model.ptr);
    try std.testing.expect(copy.account_id.?.ptr != first_account.ptr);

    // A switch of the provider, as `session/set_config_option` makes it.
    session.provider = .gateway;
    session.credential_source = .ai_gateway_api_key;
    session.api_key = "second-key";
    session.account_id = null;
    session.fast_mode = false;

    var child = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &copy, .session_id = "session_1", .captured_mcp_host = .{ .host = null }, .updates = turnUpdates(alloc, session, "session_1") };
    try std.testing.expect(child.isSubagentTurn());
    const kept = child.turn;
    try std.testing.expectEqual(model_provider.ProviderId.codex, kept.provider);
    try std.testing.expectEqual(@as(?types.CredentialSource, .chatgpt_subscription), kept.credential_source);
    try std.testing.expectEqualStrings(first_key, kept.api_key);
    try std.testing.expectEqualStrings(first_account, kept.account_id.?);
    try std.testing.expect(kept.fast_mode);
    try std.testing.expect(kept.effort == .auto);

    // A turn that starts after the switch, a prompt's own or a subagent's, copies the new route.
    var next = blk: {
        session.settings_mutex.lockUncancelable(io_mod.getIo());
        defer session.settings_mutex.unlock(io_mod.getIo());
        break :blk try TurnSettings.capture(alloc, session);
    };
    defer next.deinit(alloc);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, next.provider);
    try std.testing.expectEqualStrings("second-key", next.api_key);
}

test "ACP refreshes typed registry context and propagates enabled gathering errors" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    AcpContextRegistryFixture.reset();

    var state: server.ServerState = undefined;

    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();

    try refreshProjectContext(state.host, server.firstSession(&state).?, alloc);
    try std.testing.expectEqual(@as(usize, 1), AcpContextRegistryFixture.gather_calls);
    var contribution = server.firstSession(&state).?.workspace.context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("test.acp_context", contribution.provider_id);
    try std.testing.expectEqualStrings("ACP registry context 1", contribution.content);

    try refreshProjectContext(state.host, server.firstSession(&state).?, alloc);
    try std.testing.expectEqual(@as(usize, 2), AcpContextRegistryFixture.gather_calls);
    contribution = server.firstSession(&state).?.workspace.context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("ACP registry context 2", contribution.content);

    server.firstSession(&state).?.context_enabled = false;
    try refreshProjectContext(state.host, server.firstSession(&state).?, alloc);
    try std.testing.expectEqual(@as(usize, 2), AcpContextRegistryFixture.gather_calls);
    try std.testing.expect(server.firstSession(&state).?.workspace.context_snapshot.contribution == null);

    server.firstSession(&state).?.context_enabled = true;
    AcpContextRegistryFixture.gather_error = error.WriteFailed;
    try std.testing.expectError(
        error.WriteFailed,
        refreshProjectContext(state.host, server.firstSession(&state).?, alloc),
    );
    try std.testing.expectEqual(@as(usize, 3), AcpContextRegistryFixture.gather_calls);
    try std.testing.expect(server.firstSession(&state).?.workspace.context_snapshot.contribution == null);
}

test "a copy of the project context keeps its bytes when the next prompt gathers it again" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    AcpContextRegistryFixture.reset();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    try refreshProjectContext(state.host, session, alloc);

    // What a subagent's turn takes when it starts.
    var copy = try session.workspace.context_snapshot.dupe(alloc);
    defer copy.deinit(alloc);
    try std.testing.expectEqualStrings("ACP registry context 1", copy.modelVisibleBytes());

    // The next prompt gathers the context again and frees the snapshot the copy was made from.
    try refreshProjectContext(state.host, session, alloc);
    try std.testing.expectEqualStrings("ACP registry context 2", session.workspace.context_snapshot.modelVisibleBytes());
    try std.testing.expectEqualStrings("ACP registry context 1", copy.modelVisibleBytes());
}

test "ACP prompt propagates context provider errors before pending prompt state" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var msg = jsonrpc.Message{
        .id = .{ .integer = 7 },
        .method = "session/prompt",
        .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}]}",
    };
    const errors = [_]context_contract.ProviderError{
        error.OutOfMemory,
        error.NoSpaceLeft,
        error.WriteFailed,
    };

    var usage: types.Usage = .{};
    for (errors) |expected_error| {
        AcpContextRegistryFixture.reset();
        AcpContextRegistryFixture.gather_error = expected_error;
        try std.testing.expectError(
            expected_error,
            handlePrompt(state.host, server.firstSession(&state).?, alloc, &msg, null, "code", .ask, &usage),
        );
        try std.testing.expectEqual(@as(usize, 1), AcpContextRegistryFixture.gather_calls);
        try std.testing.expect(server.firstSession(&state).?.turn.pending_prompt_id == null);
        try std.testing.expect(server.firstSession(&state).?.workspace.context_snapshot.contribution == null);
    }
}

test "ACP registry callbacks preserve snapshot bytes before transient context" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    AcpContextRegistryFixture.reset();

    var state: server.ServerState = undefined;

    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    try refreshProjectContext(state.host, server.firstSession(&state).?, alloc);

    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = server.firstSession(&state).?.session_id,
        .captured_permission_mode = .auto,
        .updates = turnUpdates(alloc, server.firstSession(&state).?, server.firstSession(&state).?.session_id),
    };
    server.firstSession(&state).?.permission_mode = .ask;
    const deps = agentRuntimeDeps(&ctx);
    try std.testing.expect(deps.context_enabled);
    try std.testing.expectEqualStrings(
        "test.acp_context",
        deps.context_registry.?.defaultProvider().id,
    );
    try std.testing.expect(deps.request_prepared_file_mutation_permission != null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);
    try messages.append(arena, .{ .role = .system, .content = "base system" });

    try deps.append_static_context.?(deps.ctx, arena, &messages);
    try deps.append_runtime_context(deps.ctx, arena, "", &messages);

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqualStrings("base system", messages.items[0].content.?);
    try std.testing.expectEqualStrings("ACP registry context 1", messages.items[1].content.?);
    try std.testing.expectEqualStrings("ACP registry transient", messages.items[2].content.?);
    try std.testing.expectEqualStrings("ACP registry context 1", AcpContextRegistryFixture.static_context.?);
    try std.testing.expectEqual(@as(usize, 1), AcpContextRegistryFixture.transient_calls);
    try std.testing.expectEqual(
        PermissionMode.ask,
        AcpContextRegistryFixture.transient_permission_mode orelse return error.TestExpectedEqual,
    );

    const tool_context = try ctx.toolContext(arena);
    try std.testing.expectEqual(PermissionMode.ask, tool_context.permission_mode);
    try std.testing.expectEqualStrings("test.acp_context", tool_context.context_registry.defaultProvider().id);

    ctx.session.context_enabled = false;
    try std.testing.expectEqualStrings("", ctx.modelVisibleProjectContext());
    try std.testing.expect(!(try ctx.toolContext(arena)).context_enabled);
    try std.testing.expect(!agentRuntimeDeps(&ctx).context_enabled);
}

test "ACP's turn reads the session's live permission mode at each action" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();

    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    try refreshProjectContext(state.host, session, alloc);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = session,
        .turn = &turn_settings,
        .session_id = session.session_id,
        .captured_permission_mode = .ask,
        .updates = turnUpdates(alloc, session, session.session_id),
    };
    const deps = agentRuntimeDeps(&ctx);
    const live_mode = deps.snapshot_root_permission_mode orelse return error.TestExpectedEqual;

    session.permission_mode = .yolo;
    try std.testing.expectEqual(PermissionMode.yolo, live_mode(deps.ctx));
    session.permission_mode = .auto;
    try std.testing.expectEqual(PermissionMode.auto, live_mode(deps.ctx));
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

fn createSymlinkOrSkip(dir: std.Io.Dir, target_path: []const u8, link_path: []const u8) !void {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    dir.symLink(std.testing.io, target_path, link_path, .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) {
            return error.SkipZigTest;
        }
        return err;
    };
}

test "ACP deps validate malformed registered calls" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    const deps = agentRuntimeDeps(&ctx);
    try deps.finalize_turn(deps.ctx, 8, .completed, null);
    const validate = deps.validate_tool_call orelse return error.TestExpectedEqual;
    const result = try validate(deps.ctx, arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    });
    try std.testing.expectEqualStrings("web_fetch field \"url\" must be a string", result.failure);
}

/// ACP's socket as `agentRuntimeDeps` built it by hand before the shared
/// builder. L15 changes no field of it.
fn handBuiltAcpSocket(ctx: *AcpContext) agent_runtime.AgentRuntimeDeps {
    const session = ctx.session;
    var deps: agent_runtime.AgentRuntimeDeps = .{
        .ctx = @ptrCast(ctx),
        .observer = ctx.observer,
        .agent_stream_provider = server.streamProviderFor(ctx.turn.providerSet(ctx.host), ctx.turn.provider),
        .report_usage = reportUsage,
        .flush_assistant_stream_per_content_chunk = host_target.is_wasm,
        .render_assistant_text = false,
        .tool_registry = ctx.toolRegistry(),
        .context_registry = ctx.host.cfg.context_registry,
        .context_enabled = ctx.session.context_enabled,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeSteeringBoundary,
        // The web core's host keeps its steering queue, so the core asks it
        // while a reply streams whether a steer should cut it short.
        .cooperative_transport_pulse = if (comptime host_target.is_wasm) .{ .ctx = @ptrCast(ctx), .run = pulseHostSteering } else null,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = if (ctx.host.cfg.allowsNativeTools()) resolveToolActionDisplayTarget else null,
        .resolve_command_placement = if (ctx.host.cfg.allowsNativeTools()) resolveCommandPlacement else null,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .dynamic_tool_available = dynamicToolAvailableHook,
        .permission_target_for_call = permissionTargetForCall,
        .resolve_call_targets = permission_targets.resolveCallTargets,
        .describe_target_failure = tool_admission.describeTargetFailure,
        .load_profile = profile_loader.loadForSocket,
        .snapshots = image_snapshots.host,
        .prepare_file_mutation = tool_admission.prepareFileMutation,
        .snapshot_root_permission_mode = acpSnapshotRootPermissionMode,
        .ask_resume_retry = if (comptime server.has_v2_session_store) askResumeRetry else null,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .publish_deferred_tool_completion = publishDeferredToolCompletion,
        .propagate_history_turn = propagateHistoryTurn,
        .append_turn_piece = if (session.v2 != null)
            appendTurnPiece
        else if (session.journal != null)
            appendJournalToolIntent
        else
            null,
        // ACP leaves a refused or failed turn out of the history, and the host
        // that holds the turn ends it: a libfx journal in `endJournalTurn`, and
        // native `fx acp`'s v2 log in `dropRefusedV2Turn` and `dropFailedV2Turn`
        // (`tests/tla/acp/AcpStopReasons.tla` dropped_failure).
        .session_log_turns = false,
        .save_recovery_record = if (session.v2 != null) saveRecoveryRecord else null,
        .record_usage = if (session.v2 != null) recordUsage else null,
        .cache_warmer = acpCacheWarmer(ctx.host, session),
        .save_prompt_images = if (session.v2 != null) savePromptImages else null,
        .start_workspace_capture = if (comptime !turn_capture.supported) null else if (session.v2 != null and session.turn.capture_home != null) startWorkspaceCapture else null,
        .reach_workspace = if (comptime !turn_capture.supported) null else if (session.v2 != null and session.turn.capture_home != null) reachWorkspace else null,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .recovery_checkpoint = if (session.journal != null)
            .{
                .set = setJournalProgress,
                .clear = clearJournalProgress,
            }
        else
            null,
        .propagate_grant = retainAcpGrant,
        // Bound on every turn: a member that does not list session.compaction still gets the done line.
        .compaction_activity = .{
            .begin = compactionBegin,
            .running = compactionRunning,
            .settle = compactionSettle,
        },
        .emit_event = emitEvent,
        .save_route_recovery_status = saveRouteRecoveryStatus,
        .refresh_gateway_credential = refreshGatewayCredential,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .model_catalog_failure = modelCatalogFailure,
        .format_tool_execution_error = formatToolExecutionError,
        .record_tool_call_rejected = recordToolCallRejected,
        .record_tool_call_failed = recordToolCallFailed,
    };
    if (ctx.host.cfg.allowsNativeTools()) deps.release_agent_terminal_lease = releaseAgentTerminalLease;
    return deps;
}

/// Fails when ACP's socket, or the shared builder's from ACP's parts, differs
/// from the hand-built one.
fn expectAcpSocketIsBuilders(ctx: *AcpContext) !void {
    try libfx.socket.expectSameSocket(handBuiltAcpSocket(ctx), agentRuntimeDeps(ctx));
    // fx's own binary hands the engine every snapshot function (R-L18g-6).
    try std.testing.expect(agentRuntimeDeps(ctx).snapshots.filled());
    try libfx.socket.expectSameSocket(
        handBuiltAcpSocket(ctx),
        libfx.socket.build(acpSocketCore(ctx), acpSocketConfig(ctx), acpSocketOptions(ctx)),
    );
}

test "ACP's socket is the shared builder's, field for field, with no saved session, a v2 log, a libfx journal, both, captures on, and native tools on and off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    // Declared before the state, so the state closes its session before the store ends.
    var store = try session_adapter.Store.open(alloc, home, image_snapshots.host);
    defer store.deinit(alloc);
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, home, .auto);
    defer state.deinit();
    const Silent = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    state.writer = frame_writer.Writer.initCallback(null, Silent.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = session.session_id, .updates = turnUpdates(alloc, session, session.session_id) };

    for ([_]bool{ true, false }) |native_tools| {
        test_host.cfg.allow_native_tools = native_tools;
        try expectAcpSocketIsBuilders(&ctx);
    }
    test_host.cfg.allow_native_tools = true;
    const without_log = agentRuntimeDeps(&ctx);

    session.v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    try expectAcpSocketIsBuilders(&ctx);
    // The comparison sees the session log.
    try std.testing.expectError(error.SocketsDiffer, libfx.socket.expectSameSocket(without_log, agentRuntimeDeps(&ctx)));

    session.turn.capture_home = home;
    defer session.turn.capture_home = null;
    try expectAcpSocketIsBuilders(&ctx);

    session.journal = .{ .writer = &session.client_writer };
    defer session.journal = null;
    try expectAcpSocketIsBuilders(&ctx);

    const v2 = session.v2;
    session.v2 = null;
    defer session.v2 = v2;
    try expectAcpSocketIsBuilders(&ctx);
}

test "a content filter block after a kept failed turn keeps end_turn" {
    const alloc = std.testing.allocator;
    var kept_state_host = server.testHost(alloc);
    defer kept_state_host.deinit();
    var kept_state: server.ServerState = undefined;
    try initTestAcpState(&kept_state_host, &kept_state, alloc, "/tmp/workspace", .ask);
    defer kept_state.deinit();
    var kept_state_turn_settings = try TurnSettings.capture(alloc, server.firstSession(&kept_state).?);
    defer kept_state_turn_settings.deinit(alloc);
    var kept = AcpContext{ .alloc = alloc, .host = kept_state.host, .session = server.firstSession(&kept_state).?, .turn = &kept_state_turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&kept_state).?, "session_1") };
    const kept_deps = agentRuntimeDeps(&kept);
    try kept_deps.finalize_turn(kept_deps.ctx, 8, .failed, .kept_failure);
    kept.applyRefusalStopReason();
    try std.testing.expectEqual(acp_types.StopReason.end_turn, kept.stop_reason);

    var dropped_state_host = server.testHost(alloc);
    defer dropped_state_host.deinit();
    var dropped_state: server.ServerState = undefined;
    try initTestAcpState(&dropped_state_host, &dropped_state, alloc, "/tmp/workspace", .ask);
    defer dropped_state.deinit();
    var dropped_state_turn_settings = try TurnSettings.capture(alloc, server.firstSession(&dropped_state).?);
    defer dropped_state_turn_settings.deinit(alloc);
    var dropped = AcpContext{ .alloc = alloc, .host = dropped_state.host, .session = server.firstSession(&dropped_state).?, .turn = &dropped_state_turn_settings, .session_id = "session_2", .updates = turnUpdates(alloc, server.firstSession(&dropped_state).?, "session_2") };
    const dropped_deps = agentRuntimeDeps(&dropped);
    try dropped_deps.finalize_turn(dropped_deps.ctx, 9, .failed, null);
    dropped.applyRefusalStopReason();
    try std.testing.expectEqual(acp_types.StopReason.refused, dropped.stop_reason);
}

test "ACP prompt answers end_turn when a turn after a refused one completes" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    const deps = agentRuntimeDeps(&ctx);

    try deps.finalize_turn(deps.ctx, 8, .failed, null);
    try std.testing.expectEqual(acp_types.StopReason.refused, ctx.stop_reason);
    // The report turn that follows in the same prompt holds the turn, so the answer is its own.
    try deps.finalize_turn(deps.ctx, 9, .completed, null);
    try std.testing.expectEqual(acp_types.StopReason.end_turn, ctx.stop_reason);
}

test "ACP finalization maps each turn ending to its stop reason" {
    // `acp` is what `fx acp` sends and `libfx` is what libfx's result carries.
    // A failed turn fx keeps in its history ends with end_turn, one it leaves
    // out ends with refusal (refused for libfx), and a step-limit stop ends
    // with max_turn_requests (max_model_turns for libfx).
    const cases = [_]struct {
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
        expected: acp_types.StopReason,
        acp: []const u8,
        libfx: []const u8,
    }{
        .{ .outcome = .completed, .disposition = .length_limited, .expected = .max_output_tokens, .acp = "max_tokens", .libfx = "max_output_tokens" },
        .{ .outcome = .failed, .disposition = .length_limited, .expected = .max_output_tokens, .acp = "max_tokens", .libfx = "max_output_tokens" },
        .{ .outcome = .failed, .disposition = .step_limited, .expected = .max_model_turns, .acp = "max_turn_requests", .libfx = "max_model_turns" },
        .{ .outcome = .failed, .disposition = .kept_failure, .expected = .end_turn, .acp = "end_turn", .libfx = "end_turn" },
        .{ .outcome = .failed, .disposition = null, .expected = .refused, .acp = "refusal", .libfx = "refused" },
        .{ .outcome = .paused, .disposition = null, .expected = .refused, .acp = "refusal", .libfx = "refused" },
        .{ .outcome = .completed, .disposition = null, .expected = .end_turn, .acp = "end_turn", .libfx = "end_turn" },
        .{ .outcome = .completed, .disposition = .completed, .expected = .end_turn, .acp = "end_turn", .libfx = "end_turn" },
        .{ .outcome = .interrupted, .disposition = null, .expected = .end_turn, .acp = "end_turn", .libfx = "end_turn" },
    };

    for (cases) |case| {
        const alloc = std.testing.allocator;
        var test_host = server.testHost(alloc);
        defer test_host.deinit();
        var state: server.ServerState = undefined;
        try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
        defer turn_settings.deinit(alloc);
        var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
        const deps = agentRuntimeDeps(&ctx);

        try deps.finalize_turn(deps.ctx, 8, case.outcome, case.disposition);

        try std.testing.expectEqual(case.expected, ctx.stop_reason);
        for ([_]acp_types.PromptProtocol{ .acp, .libfx }) |protocol| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try acp_types.writePromptResponse(&out.writer, ctx.stop_reason, protocol);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(
                if (protocol == .acp) case.acp else case.libfx,
                parsed.value.object.get("stopReason").?.string,
            );
        }
    }
}

test "ACP deps reject malformed native web_search calls" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    const deps = agentRuntimeDeps(&ctx);
    const validate = deps.validate_tool_call orelse return error.TestExpectedEqual;
    const result = try validate(deps.ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", result.failure);
}

const web_search_runtime_mod = @import("../host/tools/web_search_runtime.zig");

/// What the runtime holds now, read the way a request reads it: one owned
/// snapshot taken under the config lock.
fn expectWebSearchInputs(alloc: Allocator, runtime: *web_search_runtime_mod.Runtime, want: struct {
    api_key: []const u8,
    worker_model: []const u8,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
}) !void {
    var live = try runtime.inputsSnapshot(alloc);
    defer live.deinit(alloc);
    try std.testing.expectEqualStrings(want.api_key, live.api_key);
    try std.testing.expectEqualStrings(want.worker_model, live.worker_model);
    try std.testing.expectEqual(want.gateway_retry_count, live.gateway_retry_count);
    try std.testing.expectEqualStrings(want.gateway_chat_url, live.gateway_chat_url);
}

test "ACP prompt projection configures web search then blocks native execution" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    const web_search_contract = @import("../host/tools/web_search_contract.zig");
    const web_search_runtime = @import("../host/tools/web_search_runtime.zig");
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
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-web-runtime-timing.jsonl", .{});
    defer capture.close(io_mod.getIo());
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var turn_settings = try TurnSettings.capture(arena, server.firstSession(&state).?);
    defer turn_settings.deinit(arena);
    var ctx = AcpContext{ .alloc = arena, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(arena, server.firstSession(&state).?, "session_1") };
    var provider_state = ProviderState{};
    var provider = server.firstSession(&state).?.turn.web_search_runtime.provider orelse return error.TestExpectedEqual;
    provider.context = @ptrCast(&provider_state);
    provider.execute_fn = FailingWebSearchProvider.execute;
    server.firstSession(&state).?.turn.web_search_runtime = web_search_runtime.Runtime.init(.{
        .provider = provider,
    });

    server.firstSession(&state).?.turn.web_search_runtime.configure(.{
        .api_key = "stale-key",
        .worker_model = "stale-model",
        .gateway_retry_count = 99,
        .gateway_chat_url = "https://stale.invalid/chat",
    });

    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);
    const deps = agentRuntimeDeps(&ctx);
    const append_static = deps.append_static_context orelse return error.TestExpectedEqual;
    try append_static(deps.ctx, arena, &messages);
    try deps.append_runtime_context(deps.ctx, arena, server.firstSession(&state).?.model, &messages);

    {
        var live = try server.firstSession(&state).?.turn.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("stale-key", live.api_key);
    }

    const validate = deps.validate_tool_call orelse return error.TestExpectedEqual;
    const validation = try validate(deps.ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });
    const session = server.firstSession(&state) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", validation.failure);
    try expectWebSearchInputs(alloc, &server.firstSession(&state).?.turn.web_search_runtime, .{
        .api_key = session.api_key,
        .worker_model = session.model,
        .gateway_retry_count = state.host.cfg.gateway_retry_count,
        .gateway_chat_url = state.host.cfg.gateway_chat_url,
    });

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
        .max_tool_result_bytes = session.max_tool_result_bytes,
    });
    try expectWebSearchInputs(alloc, &server.firstSession(&state).?.turn.web_search_runtime, .{
        .api_key = session.api_key,
        .worker_model = session.model,
        .gateway_retry_count = state.host.cfg.gateway_retry_count,
        .gateway_chat_url = state.host.cfg.gateway_chat_url,
    });
    try std.testing.expectEqual(.failure, execution.status);
    try std.testing.expectEqual(@as(usize, 0), provider_state.calls);
}

test "ACP ChatGPT route removes Gateway-backed auxiliary capabilities" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    server.firstSession(&state).?.credential_source = .chatgpt_subscription;
    server.firstSession(&state).?.provider = .codex;
    secret_test.zeroAndFree(alloc, @constCast(server.firstSession(&state).?.api_key));
    server.firstSession(&state).?.api_key = try alloc.dupe(u8, "chatgpt-secret");
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();
    const tool_ctx = try ctx.toolContext(arena);
    try std.testing.expect(tool_ctx.web_search_backend == null);
    try std.testing.expect(tool_ctx.permission_reviewer_provider == null);
    try std.testing.expect(!tool_ctx.auto_classifier.enabled());
}

test "ACP default user commands require configured authority or review" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    const direct = (try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, direct.decision);
    try std.testing.expect(direct.execution_authority == null);

    const blocked = (try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "blocked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch blocked.txt\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, blocked.decision);
    try std.testing.expect(blocked.execution_authority == null);

    server.firstSession(&state).?.permission_rules = try testPermissionRuleSet(alloc, "bash", "touch *", .allow);
    const configured = (try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "configured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    }, .ask, &.{}, &.{}));
    switch ((configured.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.configured_rule, authority.source),
    }

    server.firstSession(&state).?.permission_rules.deinit(alloc);
    server.firstSession(&state).?.permission_rules = .{};
    const automatic = (try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "automatic",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt\"}",
    }, .auto, &.{}, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.deny, automatic.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, automatic.denial_reason.?);
    try std.testing.expect(automatic.execution_authority == null);
}

test "ACP auto mode uses automatic review clear and caution without prompting" {
    const FakeClassifier = struct {
        calls: usize = 0,
        decision: permission_auto_classifier.Decision = .clear,
        root_text: []const u8 = "",

        fn classify(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            self.root_text = request.review_turn.trusted_root_context;
            return .{ .valid = .{
                .risk = if (self.decision == .clear) .low else .high,
                .decision = self.decision,
                .rationale = try alloc.dupe(u8, "test reviewer rationale"),
            } };
        }
    };

    const alloc = std.testing.allocator;

    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var fake = FakeClassifier{ .decision = .clear };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeClassifier.classify,
        ),
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };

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
    try std.testing.expectEqualStrings(
        "Create accepted.txt.",
        fake.root_text,
    );

    fake.decision = .caution;
    const blocked_call: ToolCall = .{
        .id = "check",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch check.txt\"}",
    };
    var blocked_review = TestReviewTurn.init("Check whether this is allowed.", blocked_call);
    const blocked = try requestToolPermissionOutcomeWithRequest(&ctx, arena, blocked_call, blocked_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(ToolPermissionDecision.deny, blocked.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, blocked.denial_reason.?);
    try std.testing.expect(blocked.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    const blocked_classifier = blocked.auto_review_result orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(permission_auto_classifier.Decision.caution, blocked_classifier.decision);
    try std.testing.expectEqualStrings("test reviewer rationale", blocked_classifier.rationale);
}

test "ACP auto mode automatic review clears or cautions prepared external file mutation" {
    const FakeClassifier = struct {
        calls: usize = 0,
        decision: permission_auto_classifier.Decision = .clear,
        root_text: []const u8 = "",
        saw_file_mutation_context: bool = false,

        fn classify(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            self.root_text = request.review_turn.trusted_root_context;
            self.saw_file_mutation_context = std.meta.activeTag(request.action) == .file_mutation;
            return .{ .valid = .{
                .risk = if (self.decision == .clear) .low else .high,
                .decision = self.decision,
                .rationale = try alloc.dupe(u8, "test reviewer rationale"),
            } };
        }
    };

    const alloc = std.testing.allocator;

    var test_host = server.testHost(alloc);
    defer test_host.deinit();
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
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, workspace, .auto);
    defer state.deinit();
    var fake = FakeClassifier{ .decision = .clear };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeClassifier.classify,
        ),
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };

    const target_path = try std.Io.Dir.path.join(arena, &.{ external, "desktop-test.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    const accepted_call: ToolCall = .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = arguments_json,
    };
    var accepted_review = TestReviewTurn.init("Create desktop-test.txt with hello.", accepted_call);
    const accepted = try requestToolPermissionOutcomeWithRequest(&ctx, arena, accepted_call, accepted_review.context(), .auto, &.{}, null, null, &.{}, null);

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expect(!fake.saw_file_mutation_context);
    try std.testing.expectEqualStrings("", fake.root_text);
    try std.testing.expectEqual(ToolPermissionDecision.once, accepted.decision);
    const authorization = switch (accepted.execution_authority orelse return error.TestExpectedEqual) {
        .file_mutation => |authorization| authorization,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
    try std.testing.expectEqualStrings(target_path, authorization.input.path());

    {
        var existing = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/desktop-test.txt",
            .{ .truncate = true },
        );
        defer existing.close(io_mod.getIo());
        try existing.writeStreamingAll(io_mod.getIo(), "existing\n");
    }
    fake.decision = .caution;
    const blocked_call: ToolCall = .{
        .id = "external-write-check",
        .name = "write_file",
        .arguments_json = arguments_json,
    };
    var blocked_review = TestReviewTurn.init("Create desktop-test.txt with hello.", blocked_call);
    const blocked = try requestToolPermissionOutcomeWithRequest(&ctx, arena, blocked_call, blocked_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, blocked.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, blocked.denial_reason.?);
    try std.testing.expect(blocked.execution_authority == null);
    const blocked_classifier = blocked.auto_review_result orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(permission_auto_classifier.Decision.caution, blocked_classifier.decision);
    try std.testing.expectEqualStrings("test reviewer rationale", blocked_classifier.rationale);
}

test "ACP admits default-safe web fetch without a rule" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    const call: ToolCall = .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    };
    const default_outcome = try requestToolPermissionOutcome(&ctx, arena, call, .auto, &.{}, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, default_outcome.decision);
    try std.testing.expect(default_outcome.execution_authority != null);

    server.firstSession(&state).?.permission_rules = try testPermissionRuleSet(alloc, "web_fetch", "domain:example.com", .ask);
    const asked_outcome = try requestToolPermissionOutcome(&ctx, arena, call, .auto, &.{}, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked_outcome.decision);

    server.firstSession(&state).?.permission_rules.deinit(alloc);
    server.firstSession(&state).?.permission_rules = try testPermissionRuleSet(alloc, "web_fetch", "domain:example.com", .deny);
    const denied_outcome = try requestToolPermissionOutcome(&ctx, arena, call, .auto, &.{}, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied_outcome.decision);
    server.firstSession(&state).?.permission_rules.deinit(alloc);
    server.firstSession(&state).?.permission_rules = .{};
}

test "ACP admits default-safe web_search before execution" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    const decision = (try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    }, .auto, &.{}, &.{})).decision;

    try std.testing.expectEqual(ToolPermissionDecision.once, decision);
}

test "ACP admits default-safe web_fetch before execution" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };

    const decision = (try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    }, .auto, &.{}, &.{})).decision;

    try std.testing.expectEqual(ToolPermissionDecision.once, decision);
}

test "ACP full advertisement includes direct provider search with explicit permission" {
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("web_search"), .pattern = @constCast("*"), .action = .allow },
    };
    var projection = try tool_projection_mod.buildModelToolProjectionForSet(std.testing.allocator, builtin_tools.advertisement_set, .{
        .permission_rules = .{ .rules = &rules },
    });
    defer projection.deinit(std.testing.allocator);
    try std.testing.expect(tool_projection_mod.containsName(projection.advertised_names, "web_search"));
    try std.testing.expectEqualStrings(builtin_tools.web_search.description, projection.custom_guidance);
}

test "ACP turn sign-in outlives a refreshed credential the server publishes" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, workspace, .auto);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    session.gateway_team = try alloc.dupe(u8, "team_before");

    var first = try TurnSignIn.capture(alloc, state.host, session);
    defer first.deinit(alloc);
    var job: worker_runtime.QueuedPrompt = .{
        .prompt = &.{},
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    first.apply(&job);

    // A step's refresh publishes a new credential and frees the old one.
    var refreshed: credentials.Credential = .{
        .token = try alloc.dupe(u8, "refreshed-api-key"),
        .source = .ai_gateway_api_key,
        .team_id = try alloc.dupe(u8, "team_after"),
    };
    {
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        server.adoptSessionCredential(alloc, session, &refreshed);
    }
    refreshed.deinit(alloc);
    try std.testing.expectEqualStrings("test-api-key", job.api_key);
    try std.testing.expectEqualStrings("team_before", job.gateway_team.?);

    // The report turn after it sends the published one.
    var next = try TurnSignIn.capture(alloc, state.host, session);
    defer next.deinit(alloc);
    var report_job = job;
    next.apply(&report_job);
    try std.testing.expectEqualStrings("refreshed-api-key", report_job.api_key);
    try std.testing.expectEqualStrings("team_after", report_job.gateway_team.?);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, report_job.credential_source.?);
}

/// A turn's sign-in copied beside a refresh that publishes a new credential:
/// the publisher replaces and frees the session's key, account and team under
/// `subagent_authority_mutex`, as `publishRefreshedCredential` does for a
/// subagent's refresh, and every credential it publishes has one number in all
/// three.
const SignInRace = struct {
    state: *server.ServerState,
    publishes: u32,
    rounds: u32,
    publisher_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    published: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    captures: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    torn: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn publish(state: *server.ServerState, number: u32) !void {
        const alloc = state.alloc;
        var credential: credentials.Credential = .{
            .token = try alloc.print("key-{d}", .{number}),
            .source = .ai_gateway_api_key,
        };
        defer credential.deinit(alloc);
        credential.account_id = try alloc.print("account-{d}", .{number});
        credential.team_id = try alloc.print("team-{d}", .{number});
        state.host.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.host.subagent_authority_mutex.unlock(io_mod.getIo());
        server.adoptSessionCredential(alloc, server.firstSession(state).?, &credential);
    }

    fn runPublisher(self: *SignInRace) void {
        defer self.publisher_done.store(true, .release);
        var number: u32 = 1;
        while (number <= self.publishes) : (number += 1) {
            publish(self.state, number) catch return;
            _ = self.published.fetchAdd(1, .release);
        }
    }

    /// Takes exactly `rounds` captures whatever order the threads run in: it
    /// waits for the first credential beside a running publisher, and it never
    /// stops because the publisher finished (RULES.md R7.3: a signal, no sleep).
    fn runCapturer(self: *SignInRace) void {
        const alloc = std.testing.allocator;
        while (self.published.load(.acquire) == 0 and
            !self.publisher_done.load(.acquire)) std.atomic.spinLoopHint();
        for (0..self.rounds) |_| {
            var sign_in = TurnSignIn.capture(alloc, self.state.host, server.firstSession(self.state).?) catch {
                _ = self.torn.fetchAdd(1, .monotonic);
                continue;
            };
            defer sign_in.deinit(alloc);
            if (!isOneCredential(sign_in)) _ = self.torn.fetchAdd(1, .monotonic);
            _ = self.captures.fetchAdd(1, .monotonic);
        }
    }

    fn isOneCredential(sign_in: TurnSignIn) bool {
        if (!std.mem.startsWith(u8, sign_in.api_key, "key-")) return false;
        const number = sign_in.api_key["key-".len..];
        const account = sign_in.account_id orelse return false;
        const team = sign_in.gateway_team orelse return false;
        return std.mem.startsWith(u8, account, "account-") and
            std.mem.eql(u8, account["account-".len..], number) and
            std.mem.startsWith(u8, team, "team-") and
            std.mem.eql(u8, team["team-".len..], number);
    }
};

test "ACP turn sign-in is one whole credential while a refresh publishes beside it" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, workspace, .auto);
    defer state.deinit();
    try SignInRace.publish(&state, 0);

    var race: SignInRace = .{ .state = &state, .publishes = 4000, .rounds = 4000 };
    // Both threads join once when this block ends, so a failing assertion
    // below cannot join one twice.
    {
        const publisher = try std.Thread.spawn(.{}, SignInRace.runPublisher, .{&race});
        defer publisher.join();
        const capturer = try std.Thread.spawn(.{}, SignInRace.runCapturer, .{&race});
        defer capturer.join();
    }

    // Both threads ran every round, so neither finished before it began, and no
    // capture between two publishes was torn.
    try std.testing.expectEqual(race.publishes, race.published.load(.monotonic));
    try std.testing.expectEqual(race.rounds, race.captures.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), race.torn.load(.monotonic));
}

test "ACP prompt agent config carries request options from active session" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var state: server.ServerState = undefined;

    try initTestAcpState(&test_host, &state, alloc, workspace, .auto);
    defer state.deinit();
    server.firstSession(&state).?.gateway_team = try alloc.dupe(u8, "team_123");
    server.firstSession(&state).?.context_limits.project_instruction_file_bytes = .{
        .value = .{ .bytes = 17 },
        .source = .command_line,
    };
    server.firstSession(&state).?.fast_mode = true;
    server.firstSession(&state).?.ultrafast_mode = true;
    server.firstSession(&state).?.effort = types.ReasoningEffort.literal("high");

    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    const config = buildAgentConfig(state.host, session, &turn_settings, .{
        .advertised_tool_names = &.{"read_file"},
        .advertised_functions = &.{builtin_tools.read_file.model_schema},
        .custom_tool_guidance = "acp custom tool guidance",
    });

    try std.testing.expect(config.fast_mode);
    try std.testing.expect(config.ultrafast_mode);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), config.effort);
    try std.testing.expectEqual(@as(usize, 17), config.context_limits.project_instruction_file_bytes.effectiveBytes());
    try std.testing.expectEqual(config_runtime.context_limits.Source.command_line, config.context_limits.project_instruction_file_bytes.source);
    try std.testing.expect(tool_projection_mod.containsName(config.advertised_tool_names, "read_file"));
    try std.testing.expectEqualStrings("acp custom tool guidance", config.custom_tool_guidance);
    try std.testing.expectEqualStrings("ACP test model overlay", config.model_prompt_overlay.?);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();
    const tool_ctx = try ctx.toolContext(arena);
    try std.testing.expect(!tool_ctx.web_search_runtime_ready);
    try std.testing.expect(tool_ctx.web_search_backend != null);
    try std.testing.expect(server.firstSession(&state).?.turn.web_search_runtime.provider.?.execute_fn == state.host.cfg.provider_set.gateway.fx_search.?.execute_fn);
    try std.testing.expect(server.firstSession(&state).?.turn.web_search_runtime.provider.?.preferred_backends_fn == state.host.cfg.provider_set.gateway.fx_search.?.preferred_backends_fn);
    try std.testing.expect(tool_ctx.web_fetch_runtime.? == &state.host.web_fetch_runtime);
    try std.testing.expectEqualStrings("team_123", tool_ctx.gateway_team.?);
    {
        var live = try server.firstSession(&state).?.turn.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("team_123", live.gateway_team.?);
        try std.testing.expectEqualStrings(session.model, live.worker_model);
        try std.testing.expectEqual(state.host.cfg.gateway_retry_count, live.gateway_retry_count);
        try std.testing.expectEqualStrings(state.host.cfg.gateway_chat_url, live.gateway_chat_url);
    }
    try std.testing.expectEqualStrings("/models", tool_ctx.gateway_models_path);
    try std.testing.expect(tool_ctx.ultrafast_mode);
}

/// Keeps the frames a connection's writer is given, in order, for a test.
const WireCapture = struct {
    alloc: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *WireCapture = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(self.alloc, frame);
    }

    fn deinit(self: *WireCapture) void {
        self.bytes.deinit(self.alloc);
    }
};

/// A connection's write that always fails, so the audience drops that connection.
fn refuseWrite(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.WriteFailed;
}

test "an audience member gets each update in the owner's bytes, and turn progress only where it lists it" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{.turn_progress});
    const session = server.firstSession(&state).?;
    // The main client's record copies its extensions when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // An update goes to both members, byte for byte the same.
    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"shared\"}}");
    try std.testing.expect(owner_wire.bytes.items.len > 0);
    try std.testing.expectEqualSlices(u8, owner_wire.bytes.items, follower_wire.bytes.items);

    // Turn progress goes only to the member that lists it.
    const owner_before = owner_wire.bytes.items.len;
    const follower_before = follower_wire.bytes.items.len;
    try ctx.updates.sendTurnProgress();
    try std.testing.expect(owner_wire.bytes.items.len > owner_before);
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items[owner_before..], sh_fx.method.session_turn_progress) != null);
    try std.testing.expectEqual(follower_before, follower_wire.bytes.items.len);
}

/// `bytes` with each 32-digit hex message id replaced by `<id>`, since fx picks them at random.
/// The caller frees the result.
fn withMessageIdsHidden(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < bytes.len) {
        var end = index;
        while (end < bytes.len and std.ascii.isHex(bytes[end]) and !std.ascii.isUpper(bytes[end])) end += 1;
        if (end - index == 32) {
            try out.appendSlice(alloc, "<id>");
            index = end;
        } else if (end > index) {
            try out.appendSlice(alloc, bytes[index..end]);
            index = end;
        } else {
            try out.append(alloc, bytes[index]);
            index += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

// Pins the bytes each client of a shared session gets for a turn's text, a
// tool call and a notice: the owner lists `sh.fx/toolCall` and
// `sh.fx/commandResult` and shows notices, the follower lists nothing. The
// expected bytes are the ones fx sent before the turn's sends went through
// `src/protocol/libfx/sink.zig`.
test "two clients of a session get the same bytes for a turn's text, tool call and notice" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .command_result });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;
    session.members.items[0].client_notices = true;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try ctx.updates.sendAgentText(ctx.updates.assistantMessageId(), "Reading the file.");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const call_id = try ctx.sendToolCallPending(arena_state.allocator(), .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" });
    try ctx.updates.sendToolCallCompletedWithCommandResult(call_id, "one line", null);
    const notice = (try ctx.updates.noticeParams(.info, "Heads up.")).?;
    defer alloc.free(notice);
    deliverNotice(&ctx.updates, notice, "Heads up.", .shared, "test notice");

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const follower_bytes = try withMessageIdsHidden(alloc, follower_wire.bytes.items);
    defer alloc.free(follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Reading the file."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"one line"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"notice","severity":"info","title":"Heads up."}}}
    ++ "\n", owner);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Reading the file."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"one line"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Heads up."}}}}
    ++ "\n", follower_bytes);
}

// Pins the bytes each client of a shared session gets for the four texts fx
// writes itself: why the turn failed, the reply fx saves, a diff preview and
// an HTTP failure. The owner lists `sh.fx/fxText` and gets each text's kind;
// the follower lists nothing and gets the bytes fx sent before the key.
test "two clients of a session get the same bytes for fx's own text, and only the client that lists sh.fx/fxText gets its kind" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{.fx_text});
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "The model's own words." });
    try turn_updates.pushText(&ctx.updates, .{ .turn_failure = "The request failed." });
    try turn_updates.pushText(&ctx.updates, .{ .saved_reply = "Done." });
    var preview = "+ added line".*;
    try turn_updates.pushDiffBlock(&ctx.updates, .{ .preview = &preview });
    try turn_updates.pushHttpError(&ctx.updates, .bad_request, "bad input", null);

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const follower_bytes = try withMessageIdsHidden(alloc, follower_wire.bytes.items);
    defer alloc.free(follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"The model's own words."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"The request failed."},"_meta":{"sh.fx/fxText":{"kind":"turnFailure"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Done."},"_meta":{"sh.fx/fxText":{"kind":"savedReply"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"+ added line"},"_meta":{"sh.fx/fxText":{"kind":"diffPreview"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"HTTP 400: bad input"},"_meta":{"sh.fx/fxText":{"kind":"httpFailure"}}}}}
    ++ "\n", owner);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"The model's own words."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"The request failed."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Done."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"+ added line"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"HTTP 400: bad input"}}}}
    ++ "\n", follower_bytes);
}

// Pins the bytes each client of a shared session gets when a reply restarts:
// its first attempt's text, the restart, then the new attempt's text. Of the
// four clients, two show notices and two do not, and in each pair one lists
// `sh.fx/fxText`. A client that lists it gets the restart's kind and the id of
// the message the restart drops; the others get the bytes fx sent before.
test "four clients of a session get the same bytes for a restarted reply, and only the clients that list sh.fx/fxText get the restart's kind" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{.fx_text});
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;
    session.members.items[0].client_notices = true;

    var wires: [3]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [3]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Shows notices, lists nothing; shows none, lists sh.fx/fxText; shows none, lists nothing.
    const shows_notices = [_]bool{ true, false, false };
    const lists_fx_text = [_]bool{ false, true, false };
    for (&followers, shows_notices, lists_fx_text) |*follower, notices, listed| {
        try server.joinMemberForTest(session, follower);
        const last = session.members.items.len - 1;
        session.members.items[last].client_notices = notices;
        session.members.items[last].extensions = if (listed) sh_fx.Set.initMany(&.{.fx_text}) else sh_fx.Set.initMany(&.{});
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_updates.pushText(&ctx.updates, .assistant_started);
    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "First try." });
    try turn_updates.pushText(&ctx.updates, .{ .assistant_restarted = "\n\n↻ Restarted the answer\n\n" });
    try turn_updates.pushText(&ctx.updates, .assistant_started);
    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "Second try." });

    const first =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"First try."}}}}
    ;
    const second =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Second try."}}}}
    ;
    const expected = [_][]const u8{
        // Shows notices, lists nothing: today's bytes.
        first ++ "\n" ++
            \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"notice","severity":"info","title":"↻ Restarted the answer"}}}
        ++ "\n" ++ second ++ "\n",
        // Shows none, lists sh.fx/fxText: the fallback text with the restart's kind.
        first ++ "\n" ++
            \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"\n\n↻ Restarted the answer\n\n"},"_meta":{"sh.fx/fxText":{"kind":"restart","replacesMessageId":"<id>"}}}}}
        ++ "\n" ++ second ++ "\n",
        // Shows none, lists nothing: today's bytes.
        first ++ "\n" ++
            \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"\n\n↻ Restarted the answer\n\n"}}}}
        ++ "\n" ++ second ++ "\n",
    };
    // The clients that list nothing first: their bytes must not change.
    for ([_]usize{ 0, 2, 1 }) |index| {
        const got = try withMessageIdsHidden(alloc, wires[index].bytes.items);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(expected[index], got);
    }
    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    try std.testing.expectEqualStrings(first ++ "\n" ++
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"notice","severity":"info","title":"↻ Restarted the answer","_meta":{"sh.fx/fxText":{"kind":"restart","replacesMessageId":"<id>"}}}}}
    ++ "\n" ++ second ++ "\n", owner);

    // The id the restart names is the first attempt's, and the new attempt has its own.
    for ([_][]const u8{ owner_wire.bytes.items, wires[1].bytes.items }) |bytes| {
        const first_id = idAfter(bytes, "\"messageId\":\"", 0).?;
        const replaced = idAfter(bytes, "\"replacesMessageId\":\"", 0).?;
        try std.testing.expectEqualStrings(first_id, replaced);
        const second_at = std.mem.find(u8, bytes, "Second try.").?;
        const second_id = idAfter(bytes, "\"messageId\":\"", std.mem.findLast(u8, bytes[0..second_at], "\"messageId\":\"").?).?;
        try std.testing.expect(!std.mem.eql(u8, first_id, second_id));
    }
}

// Pins the bytes each client of a shared session gets for a tool card's
// start and end: one client lists `sh.fx/toolCall` and
// `sh.fx/toolPresentation`, one lists only `sh.fx/toolCall`, as fx-desktop
// does, and one lists neither. Only the first gets the card's presentation:
// its activity, group, the provisional row it replaces, its target and
// path, where a command ran, and how the call ended, as facts: no summary
// text, no ANSI. The others get the bytes fx sent before the capability.
test "three clients of a session get the same bytes for a tool card, and only the client that lists sh.fx/toolPresentation gets its presentation" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const group: types.ToolPresentationGroupId = .{ .turn_id = 7, .anchor_step_id = 2 };
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .presentation_group_id = group,
        .reconciles_provisional_call_id = "stream_1",
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"a.txt\"}",
        .resolved_display_target = "/tmp/workspace/a.txt",
        .target = "a.txt",
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .outcome = .{ .kind = .completed, .summary = "Read a.txt" },
        .resolved_path = "/tmp/workspace/a.txt",
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_2" },
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"sh build.sh\"}}",
        .command_placement = .remote,
        .target = "sh build.sh",
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "call_2" },
        .outcome = .{ .kind = .failed, .summary = "Exited 2 sh build.sh \x1b[38;5;245m\xc2\xb7 Expected 1 arguments, but got 3.\x1b[0m" },
        .facts = .{ .exit_code = 2, .message = "Expected 1 arguments, but got 3." },
    } } } });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"shell","title":"Running on remote","kind":"execute","status":"pending","rawInput":{"request":{"action":"run","command":"sh build.sh"}}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"shell","title":"Running on remote","kind":"execute","status":"pending","rawInput":{"request":{"action":"run","command":"sh build.sh"}},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","group":"7-2","replaces":"stream_1","target":"a.txt","path":"/tmp/workspace/a.txt"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed"},"path":"/tmp/workspace/a.txt"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"shell","title":"Running on remote","kind":"execute","status":"pending","rawInput":{"request":{"action":"run","command":"sh build.sh"}},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","group":"7-2","target":"sh build.sh","placement":"remote"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"failed","exitCode":2,"message":"Expected 1 arguments, but got 3."}}}}}}
    ++ "\n", owner);
}

// Pins where a `shell` call saved its whole output: only the client that
// lists `sh.fx/toolPresentation` gets, in the card's outcome, the saved
// output's name in the session's store, the same name as
// `sh.fx/commandResult`'s `outputFile`, and its size, so a reader can check
// the file as fx's terminal does (`command_replay_store.Reader`). A call
// whose output fx could not save names none (R-S14c2-draw G2).
test "three clients of a session get the same bytes for a shell call's end, and only the client that lists sh.fx/toolPresentation gets where its output was saved" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const replays = [_]types.CommandOutputReplay{ .{ .available = .{ .handle = "fx-command-replay-0123abcd-4567.bin", .framed_bytes = 64 } }, .unavailable };
    for (replays, [_][]const u8{ "call_1", "call_2" }) |replay, call_id| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = call_id },
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"action\":\"run\",\"command\":\"make\"}",
            .target = "make",
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = call_id },
            .outcome = .{ .kind = .completed, .summary = "Ran make" },
            .result_memory = .{ .command_output_replay = replay },
        } } } });
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"make"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","outputFile":"fx-command-replay-0123abcd-4567.bin","outputFramedBytes":64}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"make"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","outputUnavailable":true}}}}}}
    ++ "\n", owner);
}

// Pins what a call's row reads beyond its result, from fx's store and its
// records (R-S14c2-draw G8 to G12): only the client that lists
// `sh.fx/toolPresentation` gets, in the card's outcome, the name of a large
// result fx saved (`resultFile`), the name of a denied or cancelled command's
// saved output (`artifactFile`), that a subagent call started its subagent
// (`subagent.started`), the saved call a `read_tool_result` call reopened
// (`openedRecord`, its target masked as `content.text` is), and that fx could
// not save a shell call's output (`outputUnavailable`). A name is a name in
// the store, never a path, so one that holds a path separator is left out.
// The other clients get no outcome.
test "only the client that lists sh.fx/toolPresentation gets the saved names and records a call's row reads" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // A reopened command whose arguments hold a secret.
    const token = "sk-" ++ "abcdefghijklmnopqrstuvwxyz0123456789";
    const raw_target = "deploy --token " ++ token;
    const masked_target = try text_utils.maskSecrets(arena, raw_target);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, masked_target, token));
    const make = "{\"action\":\"run\",\"command\":\"make\"}";
    const Ending = struct {
        id: []const u8,
        tool: []const u8,
        activity: types.ToolActivityKind,
        arguments: []const u8,
        kind: types.ToolOutcomeKind = .completed,
        facts: types.ToolOutcomeFacts = .{},
        memory: ?types.ToolResultMemory = null,
        artifact: ?[]const u8 = null,
    };
    const endings = [_]Ending{
        .{ .id = "call_1", .tool = "read_file", .activity = .read, .arguments = "{\"path\":\"big.log\"}", .memory = .{ .output_handle = "result-read_file-0123abcd-4567.txt" } },
        .{ .id = "call_2", .tool = "shell", .activity = .command, .arguments = make, .kind = .denied, .facts = .{ .reason = .user_denied }, .artifact = "fx-command-0123abcd.log" },
        .{ .id = "call_3", .tool = "shell", .activity = .command, .arguments = make, .kind = .cancelled, .artifact = "fx-command-89ef4567.log" },
        .{ .id = "call_4", .tool = "subagent", .activity = .subagent, .arguments = "{\"request\":{\"action\":\"message\",\"agent\":\"helper\",\"message\":\"go\"}}", .memory = .{ .subagent_started = true } },
        .{ .id = "call_5", .tool = "read_tool_result", .activity = .read, .arguments = "{\"handle\":\"call-7\"}", .memory = .{ .opened_record = .{ .kind = .run, .target = raw_target } } },
        .{ .id = "call_6", .tool = "shell", .activity = .command, .arguments = make, .memory = .{ .command_output_replay = .unavailable } },
        // Names that hold a path separator, which no store gives.
        .{ .id = "call_7", .tool = "read_file", .activity = .read, .arguments = "{\"path\":\"big.log\"}", .memory = .{ .output_handle = "notes/result-read_file-1.txt" } },
        .{ .id = "call_8", .tool = "shell", .activity = .command, .arguments = make, .kind = .denied, .facts = .{ .reason = .user_denied }, .artifact = "/tmp/fx-command-1.log" },
    };
    for (endings) |ending| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = ending.id },
            .reconciles_provisional_call_id = null,
            .tool_name = ending.tool,
            .activity_kind = ending.activity,
            .arguments_json = ending.arguments,
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = ending.id },
            .outcome = .{ .kind = ending.kind, .summary = "row" },
            .facts = ending.facts,
            .result_memory = ending.memory,
            .command_artifact_handle = ending.artifact,
        } } } });
    }

    // The clients that do not list sh.fx/toolPresentation get no outcome.
    for (&wires) |*wire| {
        for ([_][]const u8{ "\"outcome\"", "resultFile", "artifactFile", "openedRecord", "outputUnavailable", "\"started\"" }) |key| {
            try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, wire.bytes.items, key));
        }
    }
    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, owner, token));
    var outcomes: std.ArrayList(u8) = .empty;
    defer outcomes.deinit(alloc);
    var lines = std.mem.splitScalar(u8, owner, '\n');
    while (lines.next()) |line| if (std.mem.find(u8, line, "\"outcome\"") != null) {
        try outcomes.appendSlice(alloc, line);
        try outcomes.append(alloc, '\n');
    };
    const update = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"session_1\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":";
    const expected = try std.mem.concat(arena, u8, &.{
        update ++ "\"call_1\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"completed\",\"resultFile\":\"result-read_file-0123abcd-4567.txt\"}}}}}}\n",
        update ++ "\"call_2\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"denied\",\"reason\":\"userDenied\",\"artifactFile\":\"fx-command-0123abcd.log\"}}}}}}\n",
        update ++ "\"call_3\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"cancelled\",\"artifactFile\":\"fx-command-89ef4567.log\"}}}}}}\n",
        update ++ "\"call_4\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"completed\",\"subagent\":{\"started\":true}}}}}}}\n",
        update ++ "\"call_5\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"completed\",\"openedRecord\":{\"kind\":\"run\",\"target\":\"",
        masked_target,
        "\"}}}}}}}\n",
        update ++ "\"call_6\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"completed\",\"outputUnavailable\":true}}}}}}\n",
        update ++ "\"call_7\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"completed\"}}}}}}\n",
        update ++ "\"call_8\",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":\"denied\",\"reason\":\"userDenied\"}}}}}}\n",
    });
    try std.testing.expectEqualStrings(expected, outcomes.items);
}

// Pins whether a call's arguments were valid on its card: only the client
// that lists `sh.fx/toolPresentation` gets `argumentIntegrity` on the card of a
// call whose arguments were not JSON or not an object, so it draws no start
// row, as fx's terminal does not. A valid call's card leaves it out, and the
// other clients' bytes do not change.
test "only the client that lists sh.fx/toolPresentation gets a card's argument integrity, when the arguments are not valid" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const runtime_tool_presentation = libfx.agent_tool_presentation;
    var deps = agentRuntimeDeps(&ctx);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    // A blocked call keeps its integrity, and its arguments become "{}".
    const calls = [_]ToolCall{
        .{ .id = "call_1", .name = "read_file", .arguments_json = "{}", .argument_integrity = .malformed_json },
        .{ .id = "call_2", .name = "read_file", .arguments_json = "{}", .argument_integrity = .non_object_json },
        .{ .id = "call_3", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" },
    };
    for (calls) |call| {
        _ = try runtime_tool_presentation.startToolVisibleLifecycle(&deps, arena_state.allocator(), 7, null, call, null, &.{});
    }

    const owner = owner_wire.bytes.items;
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, owner, "\"sessionUpdate\":\"tool_call\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, "\"toolCallId\":\"call_1\",\"name\":\"read_file\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, "\"argumentIntegrity\":\"malformedJson\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, "\"argumentIntegrity\":\"nonObjectJson\""));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, owner, "argumentIntegrity"));
    // The valid call's card has none.
    const valid_card = owner[std.mem.find(u8, owner, "\"toolCallId\":\"call_3\"") orelse return error.TestExpectedCard ..];
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, valid_card[0 .. std.mem.findScalar(u8, valid_card, '\n') orelse valid_card.len], "argumentIntegrity"));
    for (&wires) |*wire| {
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, wire.bytes.items, "\"sessionUpdate\":\"tool_call\""));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, wire.bytes.items, "argumentIntegrity"));
    }
}

// Pins that a reopened record's target and a card's target mask a command
// the same way, with `maskSecrets`, for the owner and in the followers'
// `rawInput`: an assignment such as `--token=v` and a key with a known prefix
// are masked, and a value given apart from its flag, `--token v`, is not.
// That last one is a known limit: a rule for it changes both places in one
// commit.
test "a reopened record's target and a card's target mask a command the same way" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const runtime_tool_presentation = libfx.agent_tool_presentation;
    var deps = agentRuntimeDeps(&ctx);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key = "sk-" ++ "abcdefghijklmnopqrstuvwxyz123456";
    const Case = struct { command: []const u8, shown: []const u8, hidden: ?[]const u8 };
    const cases = [_]Case{
        .{ .command = "deploy --token=abc111", .shown = "deploy --token=[redacted]", .hidden = "abc111" },
        .{ .command = "deploy --token " ++ key, .shown = "deploy --token [redacted]", .hidden = key },
        // The known limit: a value apart from its flag.
        .{ .command = "deploy --token abc333", .shown = "deploy --token abc333", .hidden = null },
    };
    for (cases, 0..) |case, index| {
        const run_id = try arena.print("run_{d}", .{index});
        const reopen_id = try arena.print("reopen_{d}", .{index});
        var arguments: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(.{ .action = "run", .command = case.command }, .{}, &arguments.writer);
        _ = try runtime_tool_presentation.startToolVisibleLifecycle(&deps, arena, 7, null, .{ .id = run_id, .name = "shell", .arguments_json = arguments.written() }, null, &.{});
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = reopen_id },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_tool_result",
            .activity_kind = .read,
            .arguments_json = "{\"handle\":\"call-7\"}",
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = reopen_id },
            .outcome = .{ .kind = .completed, .summary = "row" },
            .result_memory = .{ .opened_record = .{ .kind = .run, .target = case.command } },
        } } } });
    }

    const owner = owner_wire.bytes.items;
    for (cases) |case| {
        var shown: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(case.shown, .{}, &shown.writer);
        const target = try std.mem.concat(arena, u8, &.{ "\"activity\":\"command\",\"target\":", shown.written(), "}}" });
        const record = try std.mem.concat(arena, u8, &.{ "\"openedRecord\":{\"kind\":\"run\",\"target\":", shown.written(), "}" });
        const raw_input = try std.mem.concat(arena, u8, &.{ "\"rawInput\":{\"action\":\"run\",\"command\":", shown.written(), "}" });
        // The owner: the card's target and the reopened record's target.
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, target));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, record));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, raw_input));
        // The followers: the card's arguments.
        for (&wires) |*wire| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire.bytes.items, raw_input));
        if (case.hidden) |value| {
            try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, owner, value));
            for (&wires) |*wire| try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, wire.bytes.items, value));
        }
    }
}

// Pins the result text a card's outcome carries: only the client that lists
// `sh.fx/toolPresentation` gets, in `outcome.resultText`, the call's result
// exactly as fx's terminal keeps it for Ctrl+O and the row's reason line,
// which `content.text` cuts at 200 bytes. A call whose kept result is empty,
// such as an edit, carries none (R-S14c2-draw G3).
test "three clients of a session get the same bytes for a call's end, and only the client that lists sh.fx/toolPresentation gets its result text" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const Call = struct { id: []const u8, tool: []const u8, activity: types.ToolActivityKind, result: ?[]const u8 };
    const calls = [_]Call{
        .{ .id = "call_1", .tool = "read_file", .activity = .read, .result = "<path>a.txt</path>\n\"quoted\" line\tone" },
        .{ .id = "call_2", .tool = "edit_file", .activity = .edit, .result = "" },
        .{ .id = "call_3", .tool = "write_file", .activity = .write, .result = null },
    };
    for (calls) |call| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = call.id },
            .reconciles_provisional_call_id = null,
            .tool_name = call.tool,
            .activity_kind = call.activity,
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = call.id },
            .outcome = .{ .kind = .completed, .summary = "Done" },
            .result = call.result,
        } } } });
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"write_file","title":"Writing","kind":"edit","status":"pending","rawInput":{}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"write_file","title":"Writing","kind":"edit","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","resultText":"<path>a.txt</path>\n\"quoted\" line\tone"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"edit"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"write_file","title":"Writing","kind":"edit","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"write"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_3","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed"}}}}}}
    ++ "\n", owner);
}

// Pins a shell call's notice lines, such as the line that says a rule moved
// the command to this machine, which fx's terminal shows under the card's
// row: only the client that lists `sh.fx/toolPresentation` gets them in
// `outcome.notice`, as core keeps them for a person (`visibleNotice` in
// src/core/tooling/shell_result_notice.zig), without the startup-files line.
// The others keep their bytes (R-S14c2-draw D10).
test "three clients of a session get the same bytes for a shell call with a notice, and only the client that lists sh.fx/toolPresentation gets the notice" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"runner\":\"remote\"}",
        .target = "echo hi",
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .outcome = .{ .kind = .completed, .summary = "Ran echo hi" },
        .result_memory = .{ .notice = "fx: ran on local because of your rule for echo*" },
    } } } });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"echo hi","runner":"remote"}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"echo hi","runner":"remote"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"echo hi","runner":"remote"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"echo hi"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","notice":"fx: ran on local because of your rule for echo*"}}}}}}
    ++ "\n", owner);
}

// Pins what a subagent call's result says, which fx's terminal words the
// call's row from (`subagentStatusLine`): only the client that lists
// `sh.fx/toolPresentation` gets it in `outcome.subagent`, with the subagent's
// status when its turn ended; the others keep their bytes (R-S14c2-draw, row
// text A).
test "three clients of a session get the same bytes for subagent calls, and only the client that lists sh.fx/toolPresentation gets what their results say" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const roster = [_][]const u8{ "reviewer", "builder" };
    const ends = [_]struct { id: []const u8, arguments: []const u8, kind: types.ToolOutcomeKind, subagent: types.SubagentOutcomeFacts }{
        .{ .id = "call_1", .arguments = "{\"action\":\"wait\"}", .kind = .completed, .subagent = .{
            .ok = true,
            .roster = &roster,
            .status = .{ .session_title = "reviewer", .model = "openai/gpt-5.5", .effort = types.ReasoningEffort.literal("high"), .input_tokens = 12_000, .context_window = 100_000 },
        } },
        .{ .id = "call_2", .arguments = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Look again\"}", .kind = .failed, .subagent = .{ .ok = false, .delivery = .not_applied } },
        .{ .id = "call_3", .arguments = "{\"action\":\"message\",\"agent\":\"builder\",\"message\":\"Build it\"}", .kind = .completed, .subagent = .{
            .ok = true,
            .pending = true,
            .status = .{ .model = "openai/gpt-5.5", .effort = .auto, .input_tokens = 0, .context_window = null },
        } },
    };
    for (ends) |end| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = end.id },
            .reconciles_provisional_call_id = null,
            .tool_name = "subagent",
            .activity_kind = .subagent,
            .arguments_json = end.arguments,
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = end.id },
            .outcome = .{ .kind = end.kind, .summary = "subagent" },
            .facts = .{ .subagent = end.subagent },
        } } } });
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"subagent","title":"waited for subagents","kind":"other","status":"pending","rawInput":{"action":"wait"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"subagent","title":"reviewer · Look again","kind":"other","status":"pending","rawInput":{"action":"message","agent":"reviewer","message":"Look again"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"subagent","title":"builder · Build it","kind":"other","status":"pending","rawInput":{"action":"message","agent":"builder","message":"Build it"}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"subagent","title":"waited for subagents","kind":"other","status":"pending","rawInput":{"action":"wait"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"subagent","title":"reviewer · Look again","kind":"other","status":"pending","rawInput":{"action":"message","agent":"reviewer","message":"Look again"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"subagent","title":"builder · Build it","kind":"other","status":"pending","rawInput":{"action":"message","agent":"builder","message":"Build it"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"subagent","title":"waited for subagents","kind":"other","status":"pending","rawInput":{"action":"wait"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","subagent":{"ok":true,"roster":["reviewer","builder"],"status":{"title":"reviewer","model":"openai/gpt-5.5","effort":"high","inputTokens":12000,"contextWindow":100000}}}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"subagent","title":"reviewer · Look again","kind":"other","status":"pending","rawInput":{"action":"message","agent":"reviewer","message":"Look again"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"failed","subagent":{"ok":false,"delivery":"notApplied"}}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"subagent","title":"builder · Build it","kind":"other","status":"pending","rawInput":{"action":"message","agent":"builder","message":"Build it"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_3","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","subagent":{"ok":true,"pending":true,"status":{"model":"openai/gpt-5.5","effort":"auto","inputTokens":0}}}}}}}}
    ++ "\n", owner);
}

// Pins whether a dynamic tool was there when fx described its call, at the
// start and at the end, which fx's terminal words the row by ("Running MCP"
// or "Working"): only the client that lists `sh.fx/toolPresentation` gets it,
// as `mcpToolAvailable` on the card and on the outcome, and the tool can go away
// between the two. The others keep their bytes (R-S14c2-draw, row text A).
test "three clients of a session get the same bytes for dynamic tool calls, and only the client that lists sh.fx/toolPresentation learns whether each tool was there" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // There at the start and gone at the end; then there at both.
    const calls = [_]struct { id: []const u8, at_end: bool }{ .{ .id = "call_1", .at_end = false }, .{ .id = "call_2", .at_end = true } };
    for (calls) |call| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = call.id },
            .reconciles_provisional_call_id = null,
            .tool_name = "mcp_lookup",
            .activity_kind = .mcp,
            .arguments_json = "{}",
            .target = "mcp_lookup",
            .mcp_tool_available = true,
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = call.id },
            .outcome = .{ .kind = .completed, .summary = "Ran MCP mcp_lookup" },
            .facts = .{ .mcp_tool_available = call.at_end },
        } } } });
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"mcp_lookup","title":"mcp_lookup","kind":"other","status":"pending","rawInput":{}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"mcp_lookup","title":"mcp_lookup","kind":"other","status":"pending","rawInput":{}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"mcp_lookup","title":"mcp_lookup","kind":"other","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"mcp_lookup","title":"mcp_lookup","kind":"other","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"mcp_lookup","title":"mcp_lookup","kind":"other","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"mcp","target":"mcp_lookup","mcpToolAvailable":true}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"mcp_lookup","title":"mcp_lookup","kind":"other","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"mcp","target":"mcp_lookup","mcpToolAvailable":true}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","mcpToolAvailable":true}}}}}}
    ++ "\n", owner);
}

// Pins the reason and cause of a call fx did not run: a check just before it
// ran stopped it, and its row reads "Not executed". Only the client that
// lists `sh.fx/toolPresentation` gets them in `outcome`; the others keep
// their bytes.
test "three clients of a session get the same bytes for calls fx did not run, and only the client that lists sh.fx/toolPresentation gets why" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const ends = [_]struct { id: []const u8, cause: types.NotExecutedCause }{
        .{ .id = "call_1", .cause = .scoped_instructions_pending },
        .{ .id = "call_2", .cause = .target_changed },
        .{ .id = "call_3", .cause = .target_unavailable },
        .{ .id = "call_4", .cause = .file_mutation_target_changed },
        .{ .id = "call_5", .cause = .not_file_mutation },
        .{ .id = "call_6", .cause = .file_mutation_decode_failed },
        .{ .id = "call_7", .cause = .live_authority_denied },
        .{ .id = "call_8", .cause = .live_authority_unavailable },
    };
    try std.testing.expectEqual(std.enums.values(types.NotExecutedCause).len, ends.len);
    for (ends) |end| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = end.id },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
            .arguments_json = "{\"path\":\"a.txt\"}",
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
            .id = .{ .turn_id = 7, .call_id = end.id },
            .outcome = .{ .kind = .denied, .summary = "Not executed read_file" },
            .facts = .{ .reason = .not_executed, .not_executed_cause = end.cause },
        } } } });
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_4","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_5","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_6","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_7","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_8","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_4","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_5","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_6","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_7","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_8","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"scopedInstructionsPending"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"targetChanged"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_3","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"targetUnavailable"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_4","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_4","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"fileMutationTargetChanged"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_5","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_5","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"notFileMutation"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_6","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_6","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"fileMutationDecodeFailed"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_7","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_7","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"liveAuthorityDenied"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_8","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_8","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"notExecuted","cause":"liveAuthorityUnavailable"}}}}}}
    ++ "\n", owner);
}

// Pins the facts a streamed row is worded from beyond its target: the label
// the model's provider gave the call when its arguments ended, which can come
// after the row already named the same target, and the tool the model invoked
// for a toolbox run that the row shows as the tool it runs. Only a client that
// lists `sh.fx/toolPresentation` gets streamed rows at all.
test "a streamed row's provider label and invoked tool reach only the client that lists sh.fx/toolPresentation" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;
    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);
    session.members.items[session.members.items.len - 1].extensions = sh_fx.Set.initMany(&.{.tool_call});

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // The row names the file once the arguments stream it in, then the
    // provider's label for the same file arrives with the whole call.
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .provisional = .{
        .id = .{ .turn_id = 7, .call_id = "read_1" },
        .tool_name = "read_file",
        .activity_kind = .read,
        .target = "notes.md",
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .provisional = .{
        .id = .{ .turn_id = 7, .call_id = "read_1" },
        .tool_name = "read_file",
        .activity_kind = .read,
        .target = "notes.md",
        .label_value = "notes.md",
        .local_label_value = "notes.md",
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .provisional = .{
        .id = .{ .turn_id = 7, .call_id = "box_1" },
        .tool_name = "glob_files",
        .activity_kind = .list,
        .target = "*.md",
        .invoked_tool = "toolbox",
    } } } });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    try std.testing.expectEqualStrings("", follower_wire.bytes.items);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"read_1","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"read","target":"notes.md"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"read_1","_meta":{"sh.fx/toolCall":{"activity":"read","target":"notes.md","providerLabel":"notes.md"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"box_1","name":"glob_files","title":"Matching","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"list","target":"*.md","invokedTool":"toolbox"}}}}}
    ++ "\n", owner);
}

// Pins what a finished subagent call's result says when fx's terminal shows it
// before fx settles the call's end: only the client that lists
// `sh.fx/toolPresentation` gets it in `preview`, with the result's error code
// as the result writes it; the other client keeps its bytes.
test "a subagent call's preview reaches only the client that lists sh.fx/toolPresentation" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;
    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);
    session.members.items[session.members.items.len - 1].extensions = sh_fx.Set.initMany(&.{.tool_call});

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const previews = [_]struct { id: []const u8, arguments: []const u8, preview: types.SubagentPreview }{
        .{ .id = "call_1", .arguments = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Look again\"}", .preview = .{ .kind = .failed, .error_code = "child_busy", .subagent = .{ .ok = false } } },
        .{ .id = "call_2", .arguments = "{\"action\":\"message\",\"agent\":\"builder\",\"message\":\"Build it\"}", .preview = .{ .kind = .completed, .subagent = .{
            .ok = true,
            .pending = true,
            .status = .{ .model = "openai/gpt-5.5", .effort = .auto, .input_tokens = 0, .context_window = null },
        } } },
    };
    for (previews) |end| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = end.id },
            .reconciles_provisional_call_id = null,
            .tool_name = "subagent",
            .activity_kind = .subagent,
            .arguments_json = end.arguments,
        } } } });
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .progress = .{
            .id = .{ .turn_id = 7, .call_id = end.id },
            .text = "subagent",
            .subagent_preview = end.preview,
        } } } });
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, follower_wire.bytes.items);
    defer alloc.free(only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"subagent","title":"reviewer · Look again","kind":"other","status":"pending","rawInput":{"action":"message","agent":"reviewer","message":"Look again"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"subagent","title":"builder · Build it","kind":"other","status":"pending","rawInput":{"action":"message","agent":"builder","message":"Build it"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"subagent","title":"reviewer · Look again","kind":"other","status":"pending","rawInput":{"action":"message","agent":"reviewer","message":"Look again"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"preview":{"kind":"failed","errorCode":"child_busy","subagent":{"ok":false}}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"subagent","title":"builder · Build it","kind":"other","status":"pending","rawInput":{"action":"message","agent":"builder","message":"Build it"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"preview":{"kind":"completed","subagent":{"ok":true,"pending":true,"status":{"model":"openai/gpt-5.5","effort":"auto","inputTokens":0}}}}}}}}
    ++ "\n", owner);
}

/// What a client that joins a card's result text in order reads in `wire` for `call_id`: the
/// parts' frames, the text they hold (owned), and whether the last part ended the text. No
/// frame passes the 8 MiB of fx's own reader (`frame_resource_byte_limit` in src/acp/transport.zig).
const JoinedResultText = struct {
    frames: std.ArrayList([]const u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    ended: bool = false,

    fn read(alloc: Allocator, wire: []const u8, call_id: []const u8) !JoinedResultText {
        var joined: JoinedResultText = .{};
        errdefer joined.deinit(alloc);
        var lines = std.mem.splitScalar(u8, wire, '\n');
        while (lines.next()) |frame| {
            try std.testing.expect(frame.len < 8 * 1024 * 1024);
            if (std.mem.find(u8, frame, "\"resultText") == null) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame, .{});
            defer parsed.deinit();
            const update = parsed.value.object.get("params").?.object.get("update").?.object;
            if (!std.mem.eql(u8, update.get("toolCallId").?.string, call_id)) continue;
            const card = update.get("_meta").?.object.get("sh.fx/toolCall").?.object;
            const part = if (card.get("outcome")) |outcome| first: {
                // The outcome comes first, once.
                try std.testing.expectEqual(@as(usize, 0), joined.frames.items.len);
                break :first outcome.object.get("resultText").?.string;
            } else later: {
                // A later part comes only after a part that said the text continues.
                try std.testing.expect(joined.frames.items.len > 0 and !joined.ended);
                break :later card.get("resultTextPart").?.string;
            };
            try joined.text.appendSlice(alloc, part);
            if (card.get("resultTextContinues")) |continues| try std.testing.expect(continues.bool);
            joined.ended = card.get("resultTextContinues") == null;
            try joined.frames.append(alloc, frame);
        }
        return joined;
    }

    fn deinit(self: *JoinedResultText, alloc: Allocator) void {
        self.frames.deinit(alloc);
        self.text.deinit(alloc);
    }
};

// A result text that one update cannot hold under the wire budget goes on in
// later updates of its own, cut between characters, as a file change's review
// does, since `max_tool_result_bytes` has no maximum. A joiner gets the same
// parts from the turn's copy (R-S14c2-draw G3).
test "a result text past one update's budget arrives whole in parts, cut between characters, and a joiner gets the same parts" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // Two-byte characters and quotes, which JSON writes twice as long: about 9 MiB on the wire.
    var result: std.Io.Writer.Allocating = .init(alloc);
    defer result.deinit();
    while (result.written().len < 6 << 20) try result.writer.writeAll("é \"quoted\" ");
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_long" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } } } });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "call_long" },
        .outcome = .{ .kind = .completed, .summary = "Read" },
        .result = result.written(),
    } } } });

    var live = try JoinedResultText.read(alloc, owner_wire.bytes.items, "call_long");
    defer live.deinit(alloc);
    try std.testing.expect(live.frames.items.len >= 2);
    try std.testing.expect(live.ended);
    try std.testing.expectEqualStrings(result.written(), live.text.items);

    var joiner_wire = WireCapture{ .alloc = alloc };
    defer joiner_wire.deinit();
    var joiner = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_wire, WireCapture.write),
        .connection_id = 2,
        .extensions = state.extensions,
    };
    defer joiner.deinit();
    try joinRunningTurn(alloc, session, &joiner);
    var joined = try JoinedResultText.read(alloc, joiner_wire.bytes.items, "call_long");
    defer joined.deinit(alloc);
    try std.testing.expectEqual(live.frames.items.len, joined.frames.items.len);
    for (live.frames.items, joined.frames.items) |sent, got| try std.testing.expectEqualStrings(sent, got);
    server.releaseRunningCopy(session, .turn_ended);
}

// Pins the bytes each client of a shared session gets while a call streams
// and runs: a provisional card for a row that streams, the facts that name
// its target, the authoritative card that replaces it, a web fetch's
// progress as facts, a denial's reason, and a streamed row that never ran.
// Only the client that lists `sh.fx/toolPresentation` gets the new
// messages; the others get the bytes fx sent before the capability.
test "three clients of a session get the same bytes while a call streams, and only the client that lists sh.fx/toolPresentation gets its provisional card and progress" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const group: types.ToolPresentationGroupId = .{ .turn_id = 7, .anchor_step_id = 2 };
    const emit = struct {
        fn lifecycle(context: *AcpContext, event: types.ToolLifecycleEvent) !void {
            try turn_messages.emit(&context.updates, context.messageHost(), .{ .worker = .{ .tool_lifecycle = event } });
        }
    }.lifecycle;
    try emit(&ctx, .{ .provisional = .{ .id = .{ .turn_id = 7, .call_id = "stream_1" }, .presentation_group_id = group, .tool_name = "read_file", .activity_kind = .read } });
    try emit(&ctx, .{ .provisional = .{ .id = .{ .turn_id = 7, .call_id = "stream_1" }, .presentation_group_id = group, .tool_name = "read_file", .activity_kind = .read, .arguments_json = "{\"path\":\"a.txt\"}", .target = "a.txt" } });
    try emit(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .presentation_group_id = group,
        .reconciles_provisional_call_id = "stream_1",
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"a.txt\"}",
        .target = "a.txt",
    } });
    try emit(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_2" },
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "web_fetch",
        .activity_kind = .read,
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
        .target = "https://example.com/docs",
    } });
    try ctx.updates.sendWebFetchProgress("call_2", .{ .fetching = "https://example.com/docs" });
    try emit(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "call_2" },
        .outcome = .{ .kind = .denied, .summary = "Denied web_fetch" },
        .facts = .{ .reason = .user_denied },
    } });
    try emit(&ctx, .{ .provisional = .{ .id = .{ .turn_id = 7, .call_id = "stream_3" }, .presentation_group_id = group, .tool_name = "glob_files", .activity_kind = .list, .target = "*.md" } });
    try emit(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "stream_3" },
        .outcome = .{ .kind = .failed, .summary = "Cut off at the output limit before *.md ran" },
        .facts = .{ .reason = .cut_off },
    } });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"web_fetch","title":"Fetching","kind":"fetch","status":"pending","rawInput":{"url":"https://example.com/docs"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"in_progress","content":[{"type":"content","content":{"type":"text","text":"Fetching https://example.com/docs"}}]}}}
    ++ "\n", neither);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"web_fetch","title":"Fetching","kind":"fetch","status":"pending","rawInput":{"url":"https://example.com/docs"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"in_progress","content":[{"type":"content","content":{"type":"text","text":"Fetching https://example.com/docs"}}]}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"stream_1","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"read","group":"7-2"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"stream_1","_meta":{"sh.fx/toolCall":{"activity":"read","target":"a.txt"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"a.txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","group":"7-2","replaces":"stream_1","target":"a.txt"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"web_fetch","title":"Fetching","kind":"fetch","status":"pending","rawInput":{"url":"https://example.com/docs"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","group":"7-2","target":"https://example.com/docs"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"in_progress","content":[{"type":"content","content":{"type":"text","text":"Fetching https://example.com/docs"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"progress":{"phase":"fetching","url":"https://example.com/docs"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"denied","reason":"userDenied"}}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"stream_3","name":"glob_files","title":"Matching","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"list","group":"7-2","target":"*.md"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"stream_3","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"failed","reason":"cutOff"}}}}}}
    ++ "\n", owner);
}

// Pins the bytes six clients of a shared session get for a context notice
// and a session notice with a topic: each mix of showing notices, listing
// `sh.fx/contextNotice` and listing `sh.fx/fxText`. Only a client that
// lists `sh.fx/fxText` gets the notice's kind, and the session notice's
// topic; the older `sh.fx/contextNotice` mark stays as it was.
test "six clients of a session get the same bytes for a context notice and a session notice, and only the clients that list sh.fx/fxText get their kind and topic" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{.fx_text});
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;
    session.members.items[0].client_notices = true;

    var wires: [5]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc }, .{ .alloc = alloc }, .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [5]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Shows notices and lists nothing; then four that show none: both marks, only
    // sh.fx/contextNotice, only sh.fx/fxText, and nothing.
    const shows_notices = [_]bool{ true, false, false, false, false };
    const lists = [_]sh_fx.Set{
        sh_fx.Set.initMany(&.{}),
        sh_fx.Set.initMany(&.{ .context_notice, .fx_text }),
        sh_fx.Set.initMany(&.{.context_notice}),
        sh_fx.Set.initMany(&.{.fx_text}),
        sh_fx.Set.initMany(&.{}),
    };
    for (&followers, shows_notices, lists) |*follower, notices, listed| {
        try server.joinMemberForTest(session, follower);
        const last = session.members.items.len - 1;
        session.members.items[last].client_notices = notices;
        session.members.items[last].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .context_notice = "[context] skill descriptions shortened: 2" });
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .session_notice = .{ .topic = "served model", .text = "Served by openai/gpt-5 in place of openai/gpt-5.5" } });

    const head =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":
    ;
    const context_notice = head ++
        \\{"sessionUpdate":"notice","severity":"info","title":"skill descriptions shortened: 2"}}}
    ;
    const session_notice = head ++
        \\{"sessionUpdate":"notice","severity":"info","title":"Served by openai/gpt-5 in place of openai/gpt-5.5"}}}
    ;
    const context_chunk = head ++
        \\{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"[context] skill descriptions shortened: 2"}
    ;
    const session_chunk = head ++
        \\{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Served by openai/gpt-5 in place of openai/gpt-5.5"}
    ;
    const old_mark =
        \\,"_meta":{"sh.fx/contextNotice":{}}}}}
    ;
    const expected = [_][]const u8{
        // Shows notices, lists nothing: today's bytes.
        context_notice ++ "\n" ++ session_notice ++ "\n",
        // Shows none, lists both: the old mark, and the kind beside it.
        context_chunk ++
            \\,"_meta":{"sh.fx/contextNotice":{},"sh.fx/fxText":{"kind":"contextNotice"}}}}}
        ++ "\n" ++ session_chunk ++
            \\,"_meta":{"sh.fx/contextNotice":{},"sh.fx/fxText":{"kind":"sessionNotice","topic":"served model"}}}}}
        ++ "\n",
        // Shows none, lists only sh.fx/contextNotice: today's bytes.
        context_chunk ++ old_mark ++ "\n" ++ session_chunk ++ old_mark ++ "\n",
        // Shows none, lists only sh.fx/fxText: the kind alone.
        context_chunk ++
            \\,"_meta":{"sh.fx/fxText":{"kind":"contextNotice"}}}}}
        ++ "\n" ++ session_chunk ++
            \\,"_meta":{"sh.fx/fxText":{"kind":"sessionNotice","topic":"served model"}}}}}
        ++ "\n",
        // Shows none, lists nothing: today's bytes.
        context_chunk ++ "}}}\n" ++ session_chunk ++ "}}}\n",
    };
    // The clients that list no sh.fx/fxText first: their bytes must not change.
    for ([_]usize{ 0, 2, 4, 1, 3 }) |index| {
        const got = try withMessageIdsHidden(alloc, wires[index].bytes.items);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(expected[index], got);
    }
    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    try std.testing.expectEqualStrings(context_notice[0 .. context_notice.len - 3] ++
        \\,"_meta":{"sh.fx/fxText":{"kind":"contextNotice"}}}}}
    ++ "\n" ++ session_notice[0 .. session_notice.len - 3] ++
        \\,"_meta":{"sh.fx/fxText":{"kind":"sessionNotice","topic":"served model"}}}}}
    ++ "\n", owner);
}

// Pins the bytes each client of a shared session gets for an edit's
// completion: only the client that lists `sh.fx/toolPresentation` gets the
// file change as facts, its counts, preview and review rows, with the path
// fx's terminal shows beside the absolute one. It comes when the file is
// committed, where fx's terminal draws the change, before the completed
// update every client gets as before (R-S14c2-draw G5).
test "three clients of a session get the same bytes for an edit's completion, and only the client that lists sh.fx/toolPresentation gets its file change" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "edit_file",
        .activity_kind = .edit,
        .arguments_json = "{\"path\":\"main.ts\",\"old_string\":\"b\",\"new_string\":\"c\"}",
        .target = "main.ts",
    } } } });
    try std.testing.expect(turn_messages.keepCommittedDiff(&ctx.updates, "call_1", .{ .path = "/tmp/workspace/main.ts", .old_text = "a\nb\nd\n", .new_text = "a\nc\nd\n" }, "main.ts"));
    try std.testing.expectEqual(agent_runtime.TransportPublicationOutcome.published, turn_messages.publishDeferredCompletion(&ctx.updates, .{ .transport_id = "call_1", .content_text = "Edited main.ts" }));

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    const card =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{"path":"main.ts","old_string":"b","new_string":"c"}
    ;
    const completed =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[{"type":"diff","path":"/tmp/workspace/main.ts","oldText":"a\nb\nd\n","newText":"a\nc\nd\n"},{"type":"content","content":{"type":"text","text":"Edited main.ts"}}]}}}
    ;
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(card ++ "}}}\n" ++ completed ++ "\n", neither);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n" ++ completed ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"edit","target":"main.ts"}}}}}
    ++ "\n" ++
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"diff":{"path":"/tmp/workspace/main.ts","displayPath":"main.ts","additions":1,"deletions":1,"truncated":false,"preview":[{"op":"context","oldLine":1,"newLine":1,"text":"a"},{"op":"remove","oldLine":2,"text":"b"},{"op":"add","newLine":2,"text":"c"},{"op":"context","oldLine":3,"newLine":3,"text":"d"}],"review":[{"op":"context","oldLine":1,"newLine":1,"text":"a"},{"op":"remove","oldLine":2,"text":"b"},{"op":"add","newLine":2,"text":"c"},{"op":"context","oldLine":3,"newLine":3,"text":"d"}]}}}}}}
    ++ "\n" ++ completed ++ "\n", owner);
}

// fx's terminal words a new empty file's change as "empty file" and an
// unchanged file's as "no content changes", so a file change says when the
// file did not exist before (R-S14c2-draw D-a).
test "a file change says created only for a file that did not exist before" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const Case = struct { call: []const u8, file: []const u8, old_text: ?[]const u8, new_text: []const u8 };
    const cases = [_]Case{
        .{ .call = "new_empty", .file = "empty.txt", .old_text = null, .new_text = "" },
        .{ .call = "new_file", .file = "new.txt", .old_text = null, .new_text = "x\n" },
        .{ .call = "emptied", .file = "was.txt", .old_text = "", .new_text = "" },
        .{ .call = "edited", .file = "main.ts", .old_text = "a\n", .new_text = "b\n" },
    };
    for (cases) |case| {
        try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
            .id = .{ .turn_id = 7, .call_id = case.call },
            .reconciles_provisional_call_id = null,
            .tool_name = "write_file",
            .activity_kind = .edit,
            .arguments_json = "{}",
            .target = case.file,
        } } } });
        const path = try alloc.print("/tmp/workspace/{s}", .{case.file});
        defer alloc.free(path);
        _ = turn_messages.keepCommittedDiff(&ctx.updates, case.call, .{ .path = path, .old_text = case.old_text, .new_text = case.new_text }, case.file);
    }

    var diffs: std.ArrayList(u8) = .empty;
    defer diffs.deinit(alloc);
    var lines = std.mem.splitScalar(u8, owner_wire.bytes.items, '\n');
    while (lines.next()) |line| {
        const start = std.mem.find(u8, line, "\"diff\":") orelse continue;
        try diffs.appendSlice(alloc, line[start..]);
        try diffs.append(alloc, '\n');
    }
    try std.testing.expectEqualStrings(
        \\"diff":{"path":"/tmp/workspace/empty.txt","displayPath":"empty.txt","created":true,"additions":0,"deletions":0,"truncated":false,"preview":[],"review":[]}}}}}}
        \\"diff":{"path":"/tmp/workspace/new.txt","displayPath":"new.txt","created":true,"additions":1,"deletions":0,"truncated":false,"preview":[{"op":"add","newLine":1,"text":"x"}],"review":[{"op":"add","newLine":1,"text":"x"}]}}}}}}
        \\"diff":{"path":"/tmp/workspace/was.txt","displayPath":"was.txt","additions":0,"deletions":0,"truncated":false,"preview":[],"review":[]}}}}}}
        \\"diff":{"path":"/tmp/workspace/main.ts","displayPath":"main.ts","additions":1,"deletions":1,"truncated":false,"preview":[{"op":"remove","oldLine":1,"text":"a"},{"op":"add","newLine":1,"text":"b"}],"review":[{"op":"remove","oldLine":1,"text":"a"},{"op":"add","newLine":1,"text":"b"}]}}}}}}
        \\
    , diffs.items);
}

// A file outside the project, named by a path through a folder link, resolves
// to the folder's real name, and that name can hold a byte that is not UTF-8.
// Every frame stays valid UTF-8: such a byte is the text `\xNN`, as fx's
// terminal shows it, and a client that lists sh.fx/toolPresentation also gets
// the path's bytes in base64, so it can open and group the file as fx's
// terminal does (R-S14c2-draw X180).
test "a file change and an outcome whose path is not UTF-8 send valid UTF-8 and the path's bytes in base64" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    var plain_wire = WireCapture{ .alloc = alloc };
    defer plain_wire.deinit();
    var plain: server.ServerState = .{ .alloc = alloc, .host = &test_host, .writer = frame_writer.Writer.initCallback(&plain_wire, WireCapture.write), .connection_id = 2 };
    defer plain.deinit();
    try server.joinMemberForTest(session, &plain);
    session.members.items[session.members.items.len - 1].extensions = sh_fx.Set.initMany(&.{});

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const real = "/tmp/o/d\xffr/x.txt";
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "edit_file",
        .activity_kind = .edit,
        .arguments_json = "{\"path\":\"/tmp/o/away/x.txt\",\"old_string\":\"old\",\"new_string\":\"new\"}",
        .target = "/tmp/o/away/x.txt",
    } } } });
    try std.testing.expect(turn_messages.keepCommittedDiff(&ctx.updates, "call_1", .{ .path = real, .old_text = "old\n", .new_text = "new\n" }, real));
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .terminal = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .outcome = .{ .kind = .completed, .summary = "Edited x.txt" },
        .resolved_path = real,
    } } } });
    try std.testing.expectEqual(agent_runtime.TransportPublicationOutcome.published, turn_messages.publishDeferredCompletion(&ctx.updates, .{ .transport_id = "call_1", .content_text = "Edited x.txt" }));

    for ([_][]const u8{ owner_wire.bytes.items, plain_wire.bytes.items }) |wire| {
        var frames = std.mem.splitScalar(u8, wire, '\n');
        while (frames.next()) |frame| try std.testing.expect(std.unicode.utf8ValidateSlice(frame));
    }
    var owner: std.ArrayList(u8) = .empty;
    defer owner.deinit(alloc);
    var lines = std.mem.splitScalar(u8, owner_wire.bytes.items, '\n');
    while (lines.next()) |line| {
        const start = std.mem.find(u8, line, "\"diff\":{") orelse std.mem.find(u8, line, "{\"outcome\":") orelse std.mem.find(u8, line, "\"content\":[") orelse continue;
        try owner.appendSlice(alloc, line[start..]);
        try owner.append(alloc, '\n');
    }
    try std.testing.expectEqualStrings(
        \\"diff":{"path":"/tmp/o/d\\xffr/x.txt","pathBase64":"L3RtcC9vL2T/ci94LnR4dA==","displayPath":"/tmp/o/d\\xffr/x.txt","displayPathBase64":"L3RtcC9vL2T/ci94LnR4dA==","additions":1,"deletions":1,"truncated":false,"preview":[{"op":"remove","oldLine":1,"text":"old"},{"op":"add","newLine":1,"text":"new"}],"review":[{"op":"remove","oldLine":1,"text":"old"},{"op":"add","newLine":1,"text":"new"}]}}}}}}
        \\{"outcome":{"kind":"completed"},"path":"/tmp/o/d\\xffr/x.txt","pathBase64":"L3RtcC9vL2T/ci94LnR4dA=="}}}}}
        \\"content":[{"type":"diff","path":"/tmp/o/d\\xffr/x.txt","oldText":"old\n","newText":"new\n"},{"type":"content","content":{"type":"text","text":"Edited x.txt"}}]}}}
        \\
    , owner.items);
    // A client that lists nothing gets the text form of ACP's own diff path, and no copy.
    try std.testing.expect(std.mem.find(u8, plain_wire.bytes.items, "\"path\":\"/tmp/o/d\\\\xffr/x.txt\",\"oldText\"") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain_wire.bytes.items, "Base64"));
}

// ACP's own `diff` content takes each side of an edit up to 1 MiB, but JSON
// writes a control byte six times longer, so two such sides would make the
// completed update about 12 MiB, past the 8 MiB of fx's own reader
// (`frame_resource_byte_limit` in src/acp/transport.zig). Such a diff is left
// out, as a bigger file's is, and the call keeps its text (X165).
test "an edit whose diff of control bytes would pass the reader's limit completes with its text alone" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // Each side is just under ACP's 1 MiB, in lines of control bytes.
    const line: [127]u8 = @splat(0x01);
    var old_text: std.Io.Writer.Allocating = .init(alloc);
    defer old_text.deinit();
    var new_text: std.Io.Writer.Allocating = .init(alloc);
    defer new_text.deinit();
    while (old_text.written().len + line.len + 1 < 1 << 20) {
        try old_text.writer.print("{s}\n", .{&line});
        try new_text.writer.print("{s}\n", .{&line});
    }
    try new_text.writer.writeAll("added\n");
    try std.testing.expect(new_text.written().len <= 1 << 20);
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_wide" },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } } } });
    const kept = turn_messages.keepCommittedDiff(&ctx.updates, "call_wide", .{ .path = "/tmp/workspace/wide.txt", .old_text = old_text.written(), .new_text = new_text.written() }, "wide.txt");
    try std.testing.expectEqual(agent_runtime.TransportPublicationOutcome.published, turn_messages.publishDeferredCompletion(&ctx.updates, .{ .transport_id = "call_wide", .content_text = "Wrote wide.txt" }));

    var frames = std.mem.splitScalar(u8, owner_wire.bytes.items, '\n');
    var completed: ?[]const u8 = null;
    while (frames.next()) |frame| {
        if (frame.len >= 8 * 1024 * 1024) {
            std.debug.print("a frame of {d} bytes passes the reader's limit\n", .{frame.len});
            return error.TestFramePastReaderLimit;
        }
        if (std.mem.find(u8, frame, "\"status\":\"completed\"") != null) completed = frame;
    }
    const frame = completed orelse return error.TestExpectedCompletedUpdate;
    try std.testing.expect(std.mem.find(u8, frame, "\"type\":\"diff\"") == null);
    try std.testing.expect(std.mem.find(u8, frame, "Wrote wide.txt") != null);
    try std.testing.expect(!kept);
}

/// An old and a new text of `lines` lines that each change, so a file change's review holds one
/// row for each old line and one for each new line, each with `line` after the line's number.
const ChangedLines = struct {
    old: std.Io.Writer.Allocating,
    new: std.Io.Writer.Allocating,

    fn init(alloc: Allocator, line: []const u8, lines: usize) !ChangedLines {
        var self: ChangedLines = .{ .old = .init(alloc), .new = .init(alloc) };
        errdefer self.deinit();
        for (0..lines) |index| {
            try self.old.writer.print("{d} old {s}\n", .{ index, line });
            try self.new.writer.print("{d} new {s}\n", .{ index, line });
        }
        return self;
    }

    fn deinit(self: *ChangedLines) void {
        self.old.deinit();
        self.new.deinit();
    }
};

/// Starts `call_id`'s write card and completes it with the change from `old_text` to `new_text`.
fn completeTestWrite(ctx: *AcpContext, call_id: []const u8, old_text: []const u8, new_text: []const u8) !void {
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = call_id },
        .reconciles_provisional_call_id = null,
        .tool_name = "write_file",
        .activity_kind = .write,
    } } } });
    _ = turn_messages.keepCommittedDiff(&ctx.updates, call_id, .{ .path = "/tmp/workspace/big.txt", .old_text = old_text, .new_text = new_text }, "big.txt");
    _ = turn_messages.publishDeferredCompletion(&ctx.updates, .{ .transport_id = call_id, .content_text = "Wrote big.txt" });
}

/// What a client that joins a file change's parts in order reads in `wire` for `call_id`: the
/// parts' frames as it got them, the review rows they hold, the bytes the row limit counts for
/// those rows (`diff.max_review_bytes`: each row's text and one byte more), the first part's
/// `reviewOmittedRows`, and whether the last part ended the review. No frame passes the 8 MiB of
/// fx's own reader (`frame_resource_byte_limit` in src/acp/transport.zig). The caller frees `frames`.
const JoinedFileChange = struct {
    frames: std.ArrayList([]const u8) = .empty,
    rows: usize = 0,
    row_bytes: usize = 0,
    omitted: ?i64 = null,
    ended: bool = false,

    fn read(alloc: Allocator, wire: []const u8, call_id: []const u8) !JoinedFileChange {
        var joined: JoinedFileChange = .{};
        errdefer joined.frames.deinit(alloc);
        var lines = std.mem.splitScalar(u8, wire, '\n');
        while (lines.next()) |frame| {
            try std.testing.expect(frame.len < 8 * 1024 * 1024);
            if (std.mem.find(u8, frame, "\"diff\":{\"path\"") == null and std.mem.find(u8, frame, "\"reviewRows\"") == null) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame, .{});
            defer parsed.deinit();
            const update = parsed.value.object.get("params").?.object.get("update").?.object;
            if (!std.mem.eql(u8, update.get("toolCallId").?.string, call_id)) continue;
            const card = update.get("_meta").?.object.get("sh.fx/toolCall").?.object;
            const rows = if (card.get("diff")) |diff| first: {
                // The file change comes first, once.
                try std.testing.expectEqual(@as(usize, 0), joined.frames.items.len);
                if (diff.object.get("reviewOmittedRows")) |omitted| joined.omitted = omitted.integer;
                break :first diff.object.get("review").?.array.items;
            } else later: {
                // A later part comes only after a part that said the review continues.
                try std.testing.expect(joined.frames.items.len > 0 and !joined.ended);
                break :later card.get("reviewRows").?.array.items;
            };
            for (rows) |row| {
                joined.rows += 1;
                joined.row_bytes += row.object.get("text").?.string.len + 1;
            }
            if (card.get("reviewContinues")) |continues| try std.testing.expect(continues.bool);
            joined.ended = card.get("reviewContinues") == null;
            try joined.frames.append(alloc, frame);
        }
        return joined;
    }
};

/// Lists `joiner` in `session` and replays the running turn's copy to it, as a client that opens
/// the session while the turn runs gets it.
fn joinRunningTurn(alloc: Allocator, session: *server.ActiveSessionState, joiner: *server.ServerState) !void {
    try server.joinMemberForTest(session, joiner);
    session.members.items[session.members.items.len - 1].extensions = joiner.extensions;
    var audience = server.lockAudience(session);
    defer audience.unlock();
    try server.replayRunningCopy(server.findMemberLocked(session, joiner.connection_id).?, alloc, session);
}

// A file change's review goes whole within its row limit. When one update
// cannot hold its rows under the wire budget, the rest go in later updates,
// so no frame passes the limit of fx's own reader; only the row limit cuts the
// review (R-S14c2-draw G1).
test "a file change's review arrives whole in parts under the reader's limit, and only its row limit cuts it" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // Short lines: under the row limit, but their JSON is more than one update's budget.
    var short = try ChangedLines.init(alloc, "short line of a review", 60_000);
    defer short.deinit();
    try completeTestWrite(&ctx, "call_short", short.old.written(), short.new.written());
    {
        var joined = try JoinedFileChange.read(alloc, owner_wire.bytes.items, "call_short");
        defer joined.frames.deinit(alloc);
        try std.testing.expect(joined.frames.items.len >= 2 and joined.frames.items.len <= 3);
        try std.testing.expect(joined.ended);
        try std.testing.expectEqual(@as(usize, 2 * 60_000), joined.rows);
        try std.testing.expect(joined.omitted == null);
    }

    // Control bytes, which JSON writes six times longer: the row limit is the only cut.
    owner_wire.bytes.clearRetainingCapacity();
    const control_line: [120]u8 = @splat(0x01);
    var control = try ChangedLines.init(alloc, &control_line, 30_000);
    defer control.deinit();
    try completeTestWrite(&ctx, "call_control", control.old.written(), control.new.written());
    var joined = try JoinedFileChange.read(alloc, owner_wire.bytes.items, "call_control");
    defer joined.frames.deinit(alloc);
    try std.testing.expect(joined.frames.items.len >= 2);
    try std.testing.expect(joined.ended);
    try std.testing.expectEqual(@as(i64, @intCast(2 * 30_000 - joined.rows)), joined.omitted.?);
    // The rows fill the row limit: one more row, of the same size, would pass it.
    try std.testing.expect(joined.row_bytes <= diff_mod.max_review_bytes);
    try std.testing.expect(joined.row_bytes + control_line.len + 16 > diff_mod.max_review_bytes);
}

/// A turn's sink that lists `joiner` in the session right after the first update that says a file
/// change's review continues, so the joiner arrives between two of its parts. Everything else goes
/// to the session's own sink.
const JoinBetweenParts = struct {
    inner: turn_sink.Sink,
    alloc: Allocator,
    session: *server.ActiveSessionState,
    joiner: *server.ServerState,
    joiner_wire: *WireCapture,
    part_sent: bool = false,
    /// How the join ended, and how many of the change's parts the joiner's replay held.
    joined: ?anyerror!usize = null,

    const vtable: turn_sink.Sink.VTable = .{
        .hold = hold,
        .release = release,
        .deliver = deliver,
        .write_each = writeEach,
        .deliver_user_chunk = deliverUserChunk,
        .keep_progress = keepProgress,
        .any_lists = anyLists,
        .lacks = lacks,
        .reached_nobody = reachedNobody,
    };

    fn sink(self: *JoinBetweenParts) turn_sink.Sink {
        return .{ .context = self, .vtable = &vtable };
    }

    fn of(context: *anyopaque) *JoinBetweenParts {
        return @ptrCast(@alignCast(context));
    }

    fn hold(context: *anyopaque) void {
        of(context).inner.vtable.hold(of(context).inner.context);
    }

    fn release(context: *anyopaque) void {
        const self = of(context);
        self.inner.vtable.release(self.inner.context);
        if (!self.part_sent or self.joined != null) return;
        self.joined = self.join();
    }

    fn join(self: *JoinBetweenParts) !usize {
        try joinRunningTurn(self.alloc, self.session, self.joiner);
        var replayed = try JoinedFileChange.read(self.alloc, self.joiner_wire.bytes.items, "call_parts");
        defer replayed.frames.deinit(self.alloc);
        return replayed.frames.items.len;
    }

    fn deliver(context: *anyopaque, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) anyerror!void {
        const self = of(context);
        try self.inner.vtable.deliver(self.inner.context, alloc, method, need, with, without);
        if (std.mem.find(u8, with, "\"reviewContinues\":true") != null) self.part_sent = true;
    }

    fn writeEach(context: *anyopaque, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) anyerror!void {
        return of(context).inner.vtable.write_each(of(context).inner.context, alloc, method, need, with, without);
    }

    fn deliverUserChunk(context: *anyopaque, alloc: Allocator, session_id: []const u8, chunk: turn_sink.UserChunk) anyerror!usize {
        return of(context).inner.vtable.deliver_user_chunk(of(context).inner.context, alloc, session_id, chunk);
    }

    fn keepProgress(context: *anyopaque, params: []const u8) void {
        of(context).inner.vtable.keep_progress(of(context).inner.context, params);
    }

    fn anyLists(context: *anyopaque, extension: sh_fx.Extension) bool {
        return of(context).inner.vtable.any_lists(of(context).inner.context, extension);
    }

    fn lacks(context: *anyopaque, need: turn_sink.Need) bool {
        return of(context).inner.vtable.lacks(of(context).inner.context, need);
    }

    fn reachedNobody(context: *anyopaque) bool {
        return of(context).inner.vtable.reached_nobody(of(context).inner.context);
    }
};

// Each part of a file change is an update of its own in the turn's copy, so a
// client that opens the session between two parts gets the earlier parts in
// its replay and the later ones live, in order, in the live client's bytes.
test "a client that joins between a file change's parts gets every part in order, as the live client does" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;

    var joiner_wire = WireCapture{ .alloc = alloc };
    defer joiner_wire.deinit();
    var joiner = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_wire, WireCapture.write),
        .connection_id = 2,
        .extensions = state.extensions,
    };
    defer joiner.deinit();

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    var between = JoinBetweenParts{ .inner = ctx.updates.sink, .alloc = alloc, .session = session, .joiner = &joiner, .joiner_wire = &joiner_wire };
    ctx.updates.sink = between.sink();

    // Under the row limit and the turn's copy bound, and more than one update's budget. Each
    // side is more than ACP's diff content takes (`max_tool_diff_side_bytes`), so the completed
    // update carries only its text.
    const control_line: [120]u8 = @splat(0x01);
    var change = try ChangedLines.init(alloc, &control_line, 9_000);
    defer change.deinit();
    try completeTestWrite(&ctx, "call_parts", change.old.written(), change.new.written());

    // The joiner came after the first part, so its replay held that part alone.
    const replayed = between.joined orelse return error.TestExpectedJoinBetweenParts;
    try std.testing.expectEqual(@as(usize, 1), try replayed);
    var live = try JoinedFileChange.read(alloc, owner_wire.bytes.items, "call_parts");
    defer live.frames.deinit(alloc);
    var joined = try JoinedFileChange.read(alloc, joiner_wire.bytes.items, "call_parts");
    defer joined.frames.deinit(alloc);
    try std.testing.expect(live.frames.items.len >= 2);
    try std.testing.expect(live.ended and live.omitted == null);
    try std.testing.expectEqual(@as(usize, 2 * 9_000), live.rows);
    try std.testing.expectEqual(live.frames.items.len, joined.frames.items.len);
    for (live.frames.items, joined.frames.items) |sent, got| try std.testing.expectEqualStrings(sent, got);
    try std.testing.expect(session.turn.running_copy.dropped == 0);
    server.releaseRunningCopy(session, .turn_ended);
}

// The turn's copy keeps its one bound (`RunningCopy.limit_bytes`), and a file
// change's parts count against it like any update: the live client gets every
// part, and a client that joins later gets the parts the copy kept and the
// partial-copy notice (R-S14c2-draw G1 amendment).
test "a file change whose parts pass the turn's copy bound reaches the live client whole, and a joiner gets the partial-copy notice" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // Under the row limit, and its parts' JSON is more than the copy's 16 MiB.
    const control_line: [120]u8 = @splat(0x01);
    var change = try ChangedLines.init(alloc, &control_line, 12_000);
    defer change.deinit();
    try completeTestWrite(&ctx, "call_bound", change.old.written(), change.new.written());

    var live = try JoinedFileChange.read(alloc, owner_wire.bytes.items, "call_bound");
    defer live.frames.deinit(alloc);
    try std.testing.expect(live.ended and live.omitted == null);
    try std.testing.expectEqual(@as(usize, 2 * 12_000), live.rows);
    try std.testing.expect(session.turn.running_copy.dropped > 0);
    try std.testing.expect(session.turn.running_copy.bytes <= server.RunningCopy.limit_bytes);

    var joiner_wire = WireCapture{ .alloc = alloc };
    defer joiner_wire.deinit();
    var joiner = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_wire, WireCapture.write),
        .connection_id = 2,
        .extensions = state.extensions,
    };
    defer joiner.deinit();
    try joinRunningTurn(alloc, session, &joiner);
    var joined = try JoinedFileChange.read(alloc, joiner_wire.bytes.items, "call_bound");
    defer joined.frames.deinit(alloc);
    try std.testing.expect(!joined.ended and joined.frames.items.len < live.frames.items.len);
    for (joined.frames.items, live.frames.items[0..joined.frames.items.len]) |got, sent| try std.testing.expectEqualStrings(sent, got);
    // The frames are slices of the joiner's wire, so the notice is looked for after the last part.
    const last_part = @intFromPtr(joined.frames.items[joined.frames.items.len - 1].ptr) - @intFromPtr(joiner_wire.bytes.items.ptr);
    try std.testing.expect(std.mem.findPos(u8, joiner_wire.bytes.items, last_part, "fx kept only the start of this turn's output") != null);
    server.releaseRunningCopy(session, .turn_ended);
}

// A row whose own JSON passes one update's budget cannot go in any part
// under the reader's limit, so the review ends before it; the first part
// counts that row and every row after it as left out (R-S14c2-draw G1
// amendment). A joiner gets the same part from the turn's copy.
test "a review row too long for any part ends the review there, marked on the first part, and a joiner gets the same part" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // The review's rows: the kept line, the long added line, and the line after it.
    const long_line = try alloc.alloc(u8, (1 << 20) + (1 << 17));
    defer alloc.free(long_line);
    @memset(long_line, 0x01);
    const new_text = try std.mem.concat(alloc, u8, &.{ "kept\n", long_line, "\nafter\n" });
    defer alloc.free(new_text);
    try completeTestWrite(&ctx, "call_long", "kept\n", new_text);

    var live = try JoinedFileChange.read(alloc, owner_wire.bytes.items, "call_long");
    defer live.frames.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), live.frames.items.len);
    try std.testing.expect(live.ended);
    try std.testing.expectEqual(@as(usize, 1), live.rows);
    try std.testing.expectEqual(@as(i64, 2), live.omitted.?);
    try std.testing.expect(std.mem.find(u8, live.frames.items[0], "\"reviewTruncated\":true") != null);

    var joiner_wire = WireCapture{ .alloc = alloc };
    defer joiner_wire.deinit();
    var joiner = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&joiner_wire, WireCapture.write),
        .connection_id = 2,
        .extensions = state.extensions,
    };
    defer joiner.deinit();
    try joinRunningTurn(alloc, session, &joiner);
    var joined = try JoinedFileChange.read(alloc, joiner_wire.bytes.items, "call_long");
    defer joined.frames.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), joined.frames.items.len);
    try std.testing.expectEqualStrings(live.frames.items[0], joined.frames.items[0]);
    server.releaseRunningCopy(session, .turn_ended);
}

// Pins the bytes each client of a shared session gets for a command's
// output: a colored chunk, a byte that is not UTF-8, a character split
// across two chunks, and a chunk on stderr. Only the client that lists
// `sh.fx/toolPresentation` gets each chunk's stream, and the command's exact
// bytes in base64 when the chunk's text differs from them; joined in order,
// those bytes are the command's own.
test "three clients of a session get the same bytes for a command's output, and only the client that lists sh.fx/toolPresentation gets its stream and raw bytes" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh out.sh\"}",
        .target = "sh out.sh",
    } } } });
    try ctx.updates.sendCommandOutput("call_1", .stdout, "\x1b[31mred\x1b[0m\n");
    try ctx.updates.sendCommandOutput("call_1", .stdout, "bad \xff byte\n");
    try ctx.updates.sendCommandOutput("call_1", .stdout, "caf\xc3");
    try ctx.updates.sendCommandOutput("call_1", .stdout, "\xa9 ok\n");
    try ctx.updates.sendCommandOutput("call_1", .stderr, "warn\n");

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    const head =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":
    ;
    const card = head ++
        \\{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"sh out.sh"}
    ;
    const red = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"red\n"}}]
    ;
    const bad = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"bad \\xff byte\n"}}]
    ;
    const caf = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"caf"}}]
    ;
    const ok = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"é ok\n"}}]
    ;
    const warn = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"warn\n"}}]
    ;
    const updates = red ++ "}}}\n" ++ bad ++ "}}}\n" ++ caf ++ "}}}\n" ++ ok ++ "}}}\n" ++ warn ++ "}}}\n";
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(card ++ "}}}\n" ++ updates, neither);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n" ++ updates, only_tool_call);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"sh out.sh"}}}}}
    ++ "\n" ++ red ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout","rawBase64":"G1szMW1yZWQbWzBtCg=="}}}}}}
    ++ "\n" ++ bad ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout","rawBase64":"YmFkIP8gYnl0ZQo="}}}}}}
    ++ "\n" ++ caf ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout"}}}}}}
    ++ "\n" ++ ok ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout"}}}}}}
    ++ "\n" ++ warn ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stderr"}}}}}}
    ++ "\n", owner);
}

// Pins the end of a command's output, at the hook where fx's terminal ends
// the call's output block (`command_output_complete`): what the output held
// back goes to every client, and then only the client that lists
// `sh.fx/toolPresentation` gets an update that says the call's output ended
// (R-S14c2-draw G4).
test "three clients of a session get the same bytes for a command's output end, and only the client that lists sh.fx/toolPresentation gets its complete mark" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .tool_lifecycle = .{ .authoritative_started = .{
        .id = .{ .turn_id = 7, .call_id = "call_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"run\",\"command\":\"sh out.sh\"}",
        .target = "sh out.sh",
    } } } });
    // The output ends partway through a character, which fx holds until the output's end.
    try ctx.updates.sendCommandOutput("call_1", .stdout, "caf\xc3");
    try turn_messages.emit(&ctx.updates, ctx.messageHost(), .{ .worker = .{ .command_output_complete = .{ .turn_id = 7, .call_id = "call_1" } } });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    const head =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":
    ;
    const card = head ++
        \\{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"sh out.sh"}
    ;
    const caf = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"caf"}}]
    ;
    const held = head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"\\xc3"}}]
    ;
    const updates = caf ++ "}}}\n" ++ held ++ "}}}\n";
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(card ++ "}}}\n" ++ updates, neither);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n" ++ updates, only_tool_call);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"sh out.sh"}}}}}
    ++ "\n" ++ caf ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout"}}}}}}
    ++ "\n" ++ held ++
        \\,"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout","rawBase64":"ww=="}}}}}}
    ++ "\n" ++ head ++
        \\{"sessionUpdate":"tool_call_update","toolCallId":"call_1","_meta":{"sh.fx/toolCall":{"output":{"complete":true}}}}}}
    ++ "\n", owner);
}

// Pins the display target a front end words a card's row with, as fx's
// terminal does: the client that lists `sh.fx/toolPresentation` gets it in
// `displayTarget` whenever fx has one, with its secrets masked, even where it
// equals `target`, and gets none when fx has none. A file change denied before
// it was prepared has none, and its row names the path from its arguments; once
// prepared, it has its display path. A terminal session has its command once fx
// finds it. A subagent call that concerns every subagent names no target, and
// its display target is the roster. The others keep their bytes.
test "three clients of a session get the same bytes for calls with and without a display target, and only the client that lists sh.fx/toolPresentation gets it" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const runtime_tool_presentation = libfx.agent_tool_presentation;
    var deps = agentRuntimeDeps(&ctx);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const starts = [_]struct { call: ToolCall, display_target: ?[]const u8 }{
        // A file change denied before it was prepared, then one prepared.
        .{ .call = .{ .id = "call_1", .name = "write_file", .arguments_json = "{\"path\":\"a.txt\",\"content\":\"x\"}" }, .display_target = null },
        .{ .call = .{ .id = "call_2", .name = "write_file", .arguments_json = "{\"path\":\"a.txt\",\"content\":\"x\"}" }, .display_target = "src/a.txt" },
        // A terminal session whose command fx does not know, then one whose command it found.
        .{ .call = .{ .id = "call_3", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" }, .display_target = null },
        .{ .call = .{ .id = "call_4", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" }, .display_target = "deploy --token sk-abcdefghijklmnopqrstuvwxyz123456" },
        // A subagent call that concerns every subagent.
        .{ .call = .{ .id = "call_5", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }, .display_target = "reviewer, builder" },
    };
    for (starts) |start| {
        _ = try runtime_tool_presentation.startToolVisibleLifecycle(&deps, arena_state.allocator(), 7, null, start.call, start.display_target, &.{});
    }

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    const cards = [_][]const u8{
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"write_file","title":"Writing","kind":"edit","status":"pending","rawInput":{"path":"a.txt","content":"x"}
        ,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"write_file","title":"Writing","kind":"edit","status":"pending","rawInput":{"path":"a.txt","content":"x"}
        ,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"shell","title":"Waiting for","kind":"execute","status":"pending","rawInput":{"action":"interact","session_id":"shell-1"}
        ,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_4","name":"shell","title":"Waiting for","kind":"execute","status":"pending","rawInput":{"action":"interact","session_id":"shell-1"}
        ,
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_5","name":"subagent","title":"waited for subagents","kind":"other","status":"pending","rawInput":{"action":"wait"}
        ,
    };
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(cards[0] ++ "}}}\n" ++ cards[1] ++ "}}}\n" ++ cards[2] ++ "}}}\n" ++ cards[3] ++ "}}}\n" ++ cards[4] ++ "}}}\n", neither);
    const listed = ",\"_meta\":{\"sh.fx/toolCall\":{\"internal\":false}}}}}\n";
    try std.testing.expectEqualStrings(cards[0] ++ listed ++ cards[1] ++ listed ++ cards[2] ++ listed ++ cards[3] ++ listed ++ cards[4] ++ listed, only_tool_call);
    try std.testing.expectEqualStrings(cards[0] ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"write","target":"file"}}}}}
    ++ "\n" ++ cards[1] ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"write","target":"src/a.txt","displayTarget":"src/a.txt"}}}}}
    ++ "\n" ++ cards[2] ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"shell-1"}}}}}
    ++ "\n" ++ cards[3] ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"deploy --token [redacted]","displayTarget":"deploy --token [redacted]"}}}}}
    ++ "\n" ++ cards[4] ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent","displayTarget":"reviewer, builder"}}}}}
    ++ "\n", owner);
}

// A card's target is a fact every client that lists sh.fx/toolPresentation
// gets, so a secret in a command or a streamed path is masked in it, as it
// is in the card's arguments (X161). The bytes come from core's own start
// and streamed row, so the test covers where the target is named.
test "three clients of a session get a card's target with its secrets masked, as its arguments are" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var wires: [2]WireCapture = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&wires) |*wire| wire.deinit();
    var followers: [2]server.ServerState = undefined;
    for (&followers, &wires, 0..) |*follower, *wire, index| {
        follower.* = .{
            .alloc = alloc,
            .host = &test_host,
            .writer = frame_writer.Writer.initCallback(wire, WireCapture.write),
            .connection_id = @intCast(index + 2),
        };
    }
    defer for (&followers) |*follower| follower.deinit();
    // Lists only sh.fx/toolCall; lists nothing.
    const lists = [_]sh_fx.Set{ sh_fx.Set.initMany(&.{.tool_call}), sh_fx.Set.initMany(&.{}) };
    for (&followers, lists) |*follower, listed| {
        try server.joinMemberForTest(session, follower);
        session.members.items[session.members.items.len - 1].extensions = listed;
    }

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    const runtime_tool_presentation = libfx.agent_tool_presentation;
    var deps = agentRuntimeDeps(&ctx);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var statuses: runtime_tool_presentation.ProvisionalToolStatuses = .{};
    defer statuses.deinit(alloc);
    try statuses.publish(&deps, alloc, 7, "stream_1", "read_file", .read, "Reading", "keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt", null);
    const call: ToolCall = .{
        .id = "call_1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"curl -H 'key: sk-abcdefghijklmnopqrstuvwxyz123456' https://example.com\"}",
    };
    _ = try runtime_tool_presentation.startToolVisibleLifecycle(&deps, arena_state.allocator(), 7, null, call, null, &.{});

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const only_tool_call = try withMessageIdsHidden(alloc, wires[0].bytes.items);
    defer alloc.free(only_tool_call);
    const neither = try withMessageIdsHidden(alloc, wires[1].bytes.items);
    defer alloc.free(neither);
    const card =
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"curl -H 'key: [redacted]' https://example.com"}
    ;
    // The clients that do not list sh.fx/toolPresentation first: their bytes must not change.
    try std.testing.expectEqualStrings(card ++ "}}}\n", neither);
    try std.testing.expectEqualStrings(card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", only_tool_call);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"stream_1","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"read","target":"keys/[redacted]","providerLabel":"keys/[redacted]"}}}}}
    ++ "\n" ++ card ++
        \\,"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","target":"curl -H 'key: [redacted]' https://example.com"}}}}}
    ++ "\n", owner);

    // A client that joins now gets the turn's copy. No client's bytes, and no
    // joiner's, hold the secret or the leader's local target.
    var joiner_wire = WireCapture{ .alloc = alloc };
    defer joiner_wire.deinit();
    var joiner: server.ServerState = .{ .alloc = alloc, .host = &test_host, .writer = frame_writer.Writer.initCallback(&joiner_wire, WireCapture.write), .connection_id = 9 };
    defer joiner.deinit();
    try server.joinMemberForTest(session, &joiner);
    const member = session.members.items[session.members.items.len - 1];
    member.extensions = sh_fx.Set.initMany(&.{ .tool_call, .tool_presentation });
    try server.replayRunningCopy(member, alloc, session);
    try std.testing.expect(std.mem.find(u8, joiner_wire.bytes.items, "keys/[redacted]") != null);
    for ([_][]const u8{ owner_wire.bytes.items, wires[0].bytes.items, wires[1].bytes.items, joiner_wire.bytes.items }) |bytes| {
        for ([_][]const u8{ "sk-abcdefghijklmnopqrstuvwxyz123456", "local_target", "localTarget", "local_arguments", "localArguments", "local_display", "localDisplay" }) |needle| {
            try std.testing.expect(std.mem.find(u8, bytes, needle) == null);
        }
    }
}

/// The 32-character id that follows the first `key` at or after `from` in `bytes`.
fn idAfter(bytes: []const u8, key: []const u8, from: usize) ?[]const u8 {
    const at = std.mem.findPos(u8, bytes, from, key) orelse return null;
    const start = at + key.len;
    if (start + 32 > bytes.len) return null;
    return bytes[start .. start + 32];
}

// Pins the bytes each client of a shared session gets for reply chunks that
// carry escape bytes, one of them split inside a sequence. The owner lists
// `sh.fx/rawText` and gets each changed chunk's raw text; the follower lists
// nothing and gets the bytes fx sent before the key, with each chunk's escape
// sequences taken out on its own.
test "two clients of a session get the same bytes for a reply with escape bytes, and only the client that lists sh.fx/rawText gets the raw text" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{.raw_text});
    const session = server.firstSession(&state).?;
    // The main client's record copies its settings when the session opens, before this test sets them.
    session.members.items[0].extensions = state.extensions;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "Plain words, " });
    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "then \x1b[31mred\x1b[0m words, " });
    // A sequence the stream splits across two chunks.
    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "a cut \x1b[3" });
    try turn_updates.pushText(&ctx.updates, .{ .assistant_source = "1mred\x1b[0m end." });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const follower_bytes = try withMessageIdsHidden(alloc, follower_wire.bytes.items);
    defer alloc.free(follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Plain words, "}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"then red words, "}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"a cut "}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"1mred end."}}}}
    ++ "\n", follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Plain words, "}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"then red words, "},"_meta":{"sh.fx/rawText":{"text":"then \u001b[31mred\u001b[0m words, "}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"a cut "},"_meta":{"sh.fx/rawText":{"text":"a cut \u001b[3"}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"1mred end."},"_meta":{"sh.fx/rawText":{"text":"1mred\u001b[0m end."}}}}}
    ++ "\n", owner);
}

// Pins the bytes each client of a shared session gets for a command's output,
// a file diff and a permission card, as the first test does for text, a tool
// call and a notice. The expected bytes are the ones fx sent before the tool
// lifecycle senders moved to `src/protocol/libfx/turn_updates.zig`.
test "two clients of a session get the same bytes for a command's output, a file diff and a permission card" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .tool_call, .command_result });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    session.members.items[0].client_notices = true;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A command whose output cuts a character in two, then ends on a cut one.
    const command_id = try ctx.sendToolCallPending(arena, .{ .id = "call_1", .name = "run_command", .arguments_json = "{\"command\":\"printf ok\"}" });
    try ctx.updates.sendCommandOutput(command_id, .stdout, "caf\xc3");
    try ctx.updates.sendCommandOutput(command_id, .stdout, "\xa9 ok\n\xe2");
    try ctx.updates.finishCommandOutput(command_id);
    try ctx.updates.sendToolCallCompletedWithCommandResult(
        command_id,
        "exit_code=0\n<stdout>\nok\n</stdout>\n",
        "{\"kind\":\"command\",\"command\":\"printf ok\",\"cwd\":\"/tmp\",\"exit_code\":0,\"signal\":null,\"timed_out\":false,\"duration_ms\":null,\"stdout_bytes\":2,\"stderr_bytes\":0,\"truncated\":false,\"output_file\":null,\"stdout_file\":null,\"stderr_file\":null}",
    );

    const edit_id = try ctx.sendToolCallPending(arena, .{ .id = "call_2", .name = "edit_file", .arguments_json = "{\"path\":\"b.txt\"}" });
    try ctx.updates.sendToolCallCompletedWithDiff(edit_id, .{ .path = "/tmp/workspace/b.txt", .old_text = "old\n", .new_text = "new\n" }, "Edited b.txt", null);

    const permission_call: ToolCall = .{ .id = "call_3", .name = "edit_file", .arguments_json = "{\"path\":\"c.txt\"}" };
    const permission_id = try ctx.sendToolCallPending(arena, permission_call);
    const request: permission_request.PermissionRequest = .{
        .label = "Edit c.txt",
        .explanation = "The safety review gave no decision.",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{ .path = "/tmp/workspace/c.txt", .lines = &.{}, .additions = 1, .deletions = 1, .truncated = false },
            .scope = .workspace_files,
            .change = .{ .path = "/tmp/workspace/c.txt", .old_text = "before\n", .new_text = "after\n" },
        },
    };
    const sender_params = try permissionQuestionParams(alloc, &ctx, request, permission_call, permission_id, permission_call.arguments_json, true);
    defer alloc.free(sender_params);
    const other_params = try permissionQuestionParams(alloc, &ctx, request, permission_call, permission_id, permission_call.arguments_json, false);
    defer alloc.free(other_params);

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const follower_bytes = try withMessageIdsHidden(alloc, follower_wire.bytes.items);
    defer alloc.free(follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"run_command","title":"run_command","kind":"execute","status":"pending","rawInput":{"command":"printf ok"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"caf"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"é ok\n"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"\\xe2"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"exit_code=0\n<stdout>\nok\n</stdout>\n"}}],"_meta":{"sh.fx/commandResult":{"command":"printf ok","cwd":"/tmp","exitCode":0,"timedOut":false,"stdoutBytes":2,"stderrBytes":0,"truncated":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{"path":"b.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"completed","content":[{"type":"diff","path":"/tmp/workspace/b.txt","oldText":"old\n","newText":"new\n"},{"type":"content","content":{"type":"text","text":"Edited b.txt"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{"path":"c.txt"},"_meta":{"sh.fx/toolCall":{"internal":false}}}}}
    ++ "\n", owner);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"run_command","title":"run_command","kind":"execute","status":"pending","rawInput":{"command":"printf ok"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"caf"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"é ok\n"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","content":[{"type":"content","content":{"type":"text","text":"\\xe2"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"exit_code=0\n<stdout>\nok\n</stdout>\n"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_2","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{"path":"b.txt"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_2","status":"completed","content":[{"type":"diff","path":"/tmp/workspace/b.txt","oldText":"old\n","newText":"new\n"},{"type":"content","content":{"type":"text","text":"Edited b.txt"}}]}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"tool_call","toolCallId":"call_3","name":"edit_file","title":"Editing","kind":"edit","status":"pending","rawInput":{"path":"c.txt"}}}}
    ++ "\n", follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"sessionId":"session_1","toolCall":{"toolCallId":"call_3","name":"edit_file","title":"Edit c.txt","kind":"edit","status":"pending","rawInput":{"path":"c.txt"},"content":[{"type":"diff","path":"/tmp/workspace/c.txt","oldText":"before\n","newText":"after\n"},{"type":"content","content":{"type":"text","text":"The safety review gave no decision."}}]},"options":[{"optionId":"allow_once","name":"Allow once","kind":"allow_once"},{"optionId":"allow_always","name":"Allow for this session","kind":"allow_always"},{"optionId":"reject_once","name":"Reject","kind":"reject_once"}]}
    , sender_params);
    try std.testing.expectEqualStrings(
        \\{"sessionId":"session_1","toolCall":{"toolCallId":"call_3","name":"edit_file","title":"Edit c.txt","kind":"edit","status":"pending","rawInput":{"path":"c.txt"},"content":[{"type":"diff","path":"/tmp/workspace/c.txt","oldText":"before\n","newText":"after\n"},{"type":"content","content":{"type":"text","text":"The safety review gave no decision."}}]},"options":[{"optionId":"allow_once","name":"Allow once","kind":"allow_once"},{"optionId":"reject_once","name":"Reject","kind":"reject_once"}]}
    , other_params);
}

// Pins the bytes each client of a shared session gets for a turn's progress,
// its reasoning, two compactions, a recovery status, a hook's notice and an
// HTTP failure: the owner lists `sh.fx/turnProgress` and
// `sh.fx/modelResponseRecovery` and shows notices and compactions, the
// follower takes none of them. The expected bytes are the ones fx sent before
// the text and notice senders moved to `src/protocol/libfx/turn_updates.zig`.
test "two clients of a session get the same bytes for progress, a compaction and a recovery notice" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    state.connection_id = 1;
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    state.extensions = sh_fx.Set.initMany(&.{ .turn_progress, .model_response_recovery });
    const session = server.firstSession(&state).?;
    session.members.items[0].extensions = state.extensions;
    session.members.items[0].client_notices = true;
    session.members.items[0].client_compaction = true;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
        .connection_id = 2,
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    const raw: *anyopaque = @ptrCast(&ctx);

    try pushWorkerEvent(raw, .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .thinking } });
    try pushWorkerEvent(raw, .{ .turn_token_update = .{ .input_tokens = 120, .output_tokens = 7 } });
    try emitEvent(raw, .{ .reasoning_delta = "Thinking it over." });

    const done = compactionBegin(raw, .automatic, null);
    compactionRunning(raw, done, .summary);
    compactionSettle(raw, done, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed });
    const failed = compactionBegin(raw, .manual, null);
    compactionRunning(raw, failed, .summary);
    compactionSettle(raw, failed, .{ .outcome = .failed, .stage = .summary });

    var status: route_recovery_status.RouteRecoveryStatus = .{ .kind = .retrying, .attempt = 2 };
    const status_text = "Retrying the request.";
    @memcpy(status.text.bytes[0..status_text.len], status_text);
    status.text.len = status_text.len;
    try pushWorkerEvent(raw, .{ .route_recovery_status = status });
    try pushWorkerEvent(raw, .clear_route_recovery_status);

    try emitEvent(raw, .{ .hook_notice = .{ .tone = .warning, .text = "A hook stopped a tool." } });
    try emitEvent(raw, .{ .http_error = .{ .status = .internal_server_error, .detail = "upstream down", .credential_source = null } });

    const owner = try withMessageIdsHidden(alloc, owner_wire.bytes.items);
    defer alloc.free(owner);
    const follower_bytes = try withMessageIdsHidden(alloc, follower_wire.bytes.items);
    defer alloc.free(follower_bytes);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"_sh.fx/session/turn_progress","params":{"sessionId":"session_1","phase":"thinking","inputTokens":0,"outputTokens":0,"inputExact":true,"outputExact":true}}
        \\{"jsonrpc":"2.0","method":"_sh.fx/session/turn_progress","params":{"sessionId":"session_1","phase":"thinking","inputTokens":120,"outputTokens":7,"inputExact":true,"outputExact":true}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Thinking it over."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"compaction_update","compactionId":"compaction-1","status":"in_progress"}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"compaction_update","compactionId":"compaction-1","status":"completed"}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"compaction_update","compactionId":"compaction-1","status":"in_progress"}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"compaction_update","compactionId":"compaction-1","status":"failed","error":"Compaction failed."}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"session_info_update","_meta":{"sh.fx/modelResponseRecovery":{"state":"retrying","attempt":2,"message":"Retrying the request."}}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"session_info_update","_meta":{"sh.fx/modelResponseRecovery":null}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"notice","severity":"warning","title":"A hook stopped a tool."}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"HTTP 500: upstream down"}}}}
    ++ "\n", owner);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Thinking it over."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"Context compacted (0s)"}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"A hook stopped a tool."}}}}
        \\{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"session_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"<id>","content":{"type":"text","text":"HTTP 500: upstream down"}}}}
    ++ "\n", follower_bytes);
}

test "an audience member whose write fails is dropped, and the owner still gets the update" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(null, refuseWrite),
    };
    defer follower.deinit();
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"owner\"}}");
    try std.testing.expect(owner_wire.bytes.items.len > 0);
    try std.testing.expectEqual(@as(usize, 0), server.followerCountForTest(session));
}

test "an audience member whose writer has stopped is dropped after the next update, and the owner still gets it" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;

    var follower_wire = WireCapture{ .alloc = alloc };
    defer follower_wire.deinit();
    var follower = server.ServerState{
        .alloc = alloc,
        .host = &test_host,
        .writer = frame_writer.Writer.initCallback(&follower_wire, WireCapture.write),
    };
    defer follower.deinit();
    // Its client closed: the writer drops later notifications without an error.
    follower.writer.dropping = true;
    try server.joinMemberForTest(session, &follower);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"after\"}}");
    try std.testing.expectEqual(@as(usize, 0), server.followerCountForTest(session));
    try std.testing.expectEqual(@as(usize, 0), follower_wire.bytes.items.len);
    try std.testing.expect(owner_wire.bytes.items.len > 0);
}

test "a running turn's copy keeps each update in order, with the params each kind of client takes" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"thinking\"}}");
    _ = try ctx.sendToolCallPending(arena_state.allocator(), .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" });
    try ctx.updates.sendModelCall(.{ .at_ms = 1, .provider = "gateway", .model = "test-model" });

    const entries = session.turn.running_copy.entries.items;
    try std.testing.expectEqual(@as(usize, 3), entries.len);

    // A thought goes to every member, with the same params.
    try std.testing.expectEqualStrings("session/update", entries[0].method);
    try std.testing.expect(std.meta.activeTag(entries[0].need) == .none);
    try std.testing.expect(entries[0].without == null);
    try std.testing.expect(std.mem.find(u8, entries[0].with, "thinking") != null);

    // The tool call: its `_meta` only for a member whose `sh.fx/toolCall` is set.
    try std.testing.expectEqualStrings("session/update", entries[1].method);
    try std.testing.expectEqual(sh_fx.Extension.tool_call, entries[1].need.extension);
    try std.testing.expect(std.mem.find(u8, entries[1].with, "sh.fx/toolCall") != null);
    try std.testing.expect(std.mem.find(u8, entries[1].without.?, "sh.fx/toolCall") == null);

    // The model call: a whole message only for a member that lists `sh.fx/modelCalls`.
    try std.testing.expectEqualStrings(sh_fx.method.session_model_call, entries[2].method);
    try std.testing.expectEqual(sh_fx.Extension.model_calls, entries[2].need.extension);
    try std.testing.expect(entries[2].without == null);
    try std.testing.expect(std.mem.find(u8, entries[2].with, "test-model") != null);

    // The owner lists none of these, so it received the thought as `with` and the tool call as `without`.
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, entries[0].with) != null);
    try std.testing.expect(std.mem.find(u8, owner_wire.bytes.items, entries[1].without.?) != null);
}

test "a running turn's copy keeps only its latest turn progress" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    // The owner's frames go to a capture, not to stdout: the test runner reads stdout as its protocol.
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    ctx.updates.progress.provider = try alloc.dupe(u8, "first");
    try ctx.updates.sendTurnProgress();
    if (ctx.updates.progress.provider) |old| alloc.free(old);
    ctx.updates.progress.provider = try alloc.dupe(u8, "second");
    try ctx.updates.sendTurnProgress();

    const progress = session.turn.running_copy.progress orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, progress, "second") != null);
    try std.testing.expect(std.mem.find(u8, progress, "first") == null);
    // Progress is not an entry: the copy holds no update for it.
    try std.testing.expectEqual(@as(usize, 0), session.turn.running_copy.entries.items.len);
}

test "releasing a running turn's copy frees its entries and its progress" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    // The owner's frames go to a capture, not to stdout: the test runner reads stdout as its protocol.
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"one\"}}");
    try ctx.updates.sendTurnProgress();
    try std.testing.expectEqual(@as(usize, 1), session.turn.running_copy.entries.items.len);
    try std.testing.expect(session.turn.running_copy.progress != null);

    // The turn ends: nothing of it is left. The allocator checks that each allocation is freed.
    server.releaseRunningCopy(session, .turn_ended);
    try std.testing.expectEqual(@as(usize, 0), session.turn.running_copy.entries.items.len);
    try std.testing.expect(session.turn.running_copy.progress == null);

    // The next turn starts from an empty copy, and its end frees it too.
    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"two\"}}");
    server.releaseRunningCopy(session, .turn_ended);
    try std.testing.expectEqual(@as(usize, 0), session.turn.running_copy.entries.items.len);
}

test "a running turn's copy stops at its limit, and later updates are counted as dropped" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    // Eighteen 1 MiB chunks are more than the copy's 16 MiB limit.
    const chunk = try alloc.alloc(u8, 1 << 20);
    defer alloc.free(chunk);
    @memset(chunk, 'x');
    const message_id = ctx.updates.assistantMessageId();
    for (0..18) |_| try ctx.updates.sendAgentText(message_id, chunk);

    const copy = &session.turn.running_copy;
    try std.testing.expect(copy.entries.items.len < 18);
    try std.testing.expectEqual(@as(usize, 18), copy.entries.items.len + copy.dropped);
    try std.testing.expect(copy.bytes <= server.RunningCopy.limit_bytes);
    // The owner still received every chunk: the limit changes only the copy.
    try std.testing.expect(owner_wire.bytes.items.len > 18 << 20);
    server.releaseRunningCopy(session, .turn_ended);
}

test "a turn's save empties its running copy, a later update waits for the turn's end, and a compaction summary keeps the copy" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    // The owner's frames go to a capture, not to stdout: the test runner reads stdout as its protocol.
    var owner_wire = WireCapture{ .alloc = alloc };
    defer owner_wire.deinit();
    state.writer = frame_writer.Writer.initCallback(&owner_wire, WireCapture.write);
    const session = server.firstSession(&state).?;
    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();

    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"before the save\"}}");
    try std.testing.expectEqual(@as(usize, 1), session.turn.running_copy.entries.items.len);

    // The save commits the turn to the session, so the log holds the update and the copy goes.
    const saved: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
    } };
    try propagateHistoryTurn(@ptrCast(&ctx), saved);
    try std.testing.expectEqual(@as(usize, 0), session.turn.running_copy.entries.items.len);

    // An update sent after the save goes into the empty copy, and waits there until the turn ends.
    try ctx.updates.sendUpdate("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"after the save\"}}");
    try std.testing.expectEqual(@as(usize, 1), session.turn.running_copy.entries.items.len);
    try std.testing.expect(std.mem.find(u8, session.turn.running_copy.entries.items[0].with, "after the save") != null);

    // A compaction summary is not the turn's save, so the copy stays as it was.
    const compacted: HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    try propagateHistoryTurn(@ptrCast(&ctx), compacted);
    try std.testing.expectEqual(@as(usize, 1), session.turn.running_copy.entries.items.len);

    server.releaseRunningCopy(session, .turn_ended);
    try std.testing.expectEqual(@as(usize, 0), session.turn.running_copy.entries.items.len);
}

// A wait, or a status that names no agent, concerns every subagent, so the
// display target of its call names them as the host lists them now. fx acp
// reads its own subagent host for that, as the TUI does, so the card's
// displayTarget is the same in every host.
test "fx acp names the subagents a call that concerns them all works on, as the TUI does" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    // Declared before the state, so the state closes its session before the store ends.
    var store = try session_adapter.Store.open(alloc, home, image_snapshots.host);
    defer store.deinit(alloc);
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, workspace, .auto);
    defer state.deinit();
    const session = server.firstSession(&state).?;
    session.v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    // A subagent's lines go only into a session that is on disk, with a turn.
    try session.v2.?.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("delegated") } }, types.ConversationLanguage.default());
    server.enableSubagentHost(session);
    const subagents = session.subagent_host.?;
    const child_state = libfx.subagent_child_state;
    var registry = try subagents.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-lander"), .message = try alloc.dupe(u8, "Land block B."), .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendPersistent(alloc, "1786460757753-lander", "lander", "", work);
    try subagents.managed.state_store.save(alloc, registry);

    var turn_settings = try TurnSettings.capture(alloc, session);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = session, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, session, "session_1") };
    defer ctx.deinitPublishedToolCalls();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all: ToolCall = .{ .id = "status_all", .name = "subagent", .arguments_json = "{\"action\":\"status\"}" };
    try std.testing.expectEqualStrings("lander", (try resolveToolActionDisplayTarget(&ctx, arena, all)) orelse "");
    // A call about one subagent names it itself.
    const one: ToolCall = .{ .id = "status_one", .name = "subagent", .arguments_json = "{\"action\":\"status\",\"agent\":\"lander\"}" };
    try std.testing.expect((try resolveToolActionDisplayTarget(&ctx, arena, one)) == null);
}

test "a report turn that yields stops as yielded and leaves its journal turn open" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    // Declared before the state, so the state closes its session before the store ends.
    var store = try session_adapter.Store.open(alloc, home, image_snapshots.host);
    defer store.deinit(alloc);
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, workspace, .auto);
    defer state.deinit();
    // Test runs use stdout as their protocol channel, so no notice may reach it.
    const Silent = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    state.writer = frame_writer.Writer.initCallback(null, Silent.write);
    server.firstSession(&state).?.v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    server.firstSession(&state).?.journal = .{ .writer = &server.firstSession(&state).?.client_writer };

    server.enableSubagentHost(server.firstSession(&state).?);
    try std.testing.expect(server.firstSession(&state).?.subagent_host != null);
    const subagents = server.firstSession(&state).?.subagent_host.?;
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
    try std.testing.expectEqual(@as(usize, 1), server.firstSession(&state).?.worker.queuedPromptCount());

    // Stands in for setJournalProgress yielding at the report turn's first request save.
    const StandIn = struct {
        var saw_report_text = false;

        fn set(raw_ctx: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) anyerror!void {
            if (std.mem.find(u8, checkpoint.user.text, "done") != null) saw_report_text = true;
            const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
            ctx.session.journal.?.progress_open = true;
            return error.TurnYielded;
        }
        fn clear(_: *anyopaque) anyerror!void {}
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{ .context_window = 1_000_000, .image_input_support = .non_native };
        }
        fn resolveCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) anyerror!model_capabilities.Capabilities {
            return capabilities(raw_ctx, model);
        }
    };
    StandIn.saw_report_text = false;
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{ .alloc = alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1") };
    var deps = agentRuntimeDeps(&ctx);
    deps.recovery_checkpoint = .{ .set = StandIn.set, .clear = StandIn.clear };
    deps.available_model_capabilities = StandIn.capabilities;
    deps.resolve_model_capabilities = StandIn.resolveCapabilities;

    const agent_config = buildAgentConfig(state.host, server.firstSession(&state).?, ctx.turn, .{ .custom_tool_guidance = "" });
    const base: worker_runtime.QueuedPrompt = .{
        .prompt = &.{},
        .images = &.{},
        .model = @constCast("test-model"),
        .api_key = &.{},
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    var usage_total: types.Usage = .{};
    const stop = try runReportTurns(state.host, server.firstSession(&state).?, alloc, &ctx, &deps, agent_config, base, &usage_total);
    try std.testing.expectEqual(@as(?TerminalOutcome, .{ .stop_reason = .yielded }), stop);
    try std.testing.expectEqual(@as(usize, 0), server.firstSession(&state).?.worker.queuedPromptCount());
    // A yielded turn carries the report, so a resume continues it with nothing lost.
    try std.testing.expect(StandIn.saw_report_text);
    // The journal keeps the yielded turn open for the host to resume.
    try std.testing.expect(server.firstSession(&state).?.journal.?.progress_open);
}

test "ACP unanswered approval, approve path, direct call, and nested toolbox keep identical session grants" {
    const alloc = std.testing.allocator;
    const McpFixture = @import("../core/mcp_host/fake_server.zig").Fixture;
    var mcp_fixture: McpFixture = undefined;
    try mcp_fixture.init();
    defer mcp_fixture.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/sub");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const write_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "sub", "note.txt" });
    defer alloc.free(write_path);
    var write_args_buf: std.Io.Writer.Allocating = .init(alloc);
    defer write_args_buf.deinit();
    try write_args_buf.writer.writeAll("{\"path\":");
    try jsonrpc.writeJsonStr(write_path, &write_args_buf.writer);
    try write_args_buf.writer.writeAll(",\"content\":\"hello\\n\"}");

    const Responder = struct {
        state: *server.ServerState,
        prompts_seen: usize = 0,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var msg = try jsonrpc.parseMessage(self.state.alloc, frame);
            defer jsonrpc.freeMessage(self.state.alloc, &msg);
            if (!std.mem.eql(u8, msg.method, "session/request_permission")) return;
            self.prompts_seen += 1;
            const id = msg.id orelse return error.MissingRequestId;
            server.handleClientResponse(self.state, self.state.alloc, &.{
                .id = id,
                .result_raw = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_always\"}}",
            });
        }
    };

    const FakeStream = struct {
        call: ToolCall,
        turns: usize = 0,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.turns += 1;
            if (self.turns == 1) {
                return .{ .completed = .{
                    .completion = .{
                        .content = "",
                        .tool_calls = (&self.call)[0..1],
                        .finish_reason = .tool_calls,
                    },
                } };
            }
            return .{ .completed = .{
                .completion = .{
                    .content = "done",
                    .finish_reason = .stop,
                },
            } };
        }
    };

    const StubExec = struct {
        fn execute(_: *anyopaque, _: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
            return .{ .model_output = "ok", .status = .success };
        }
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{ .context_window = 1_000_000, .image_input_support = .non_native };
        }
        fn resolveCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) anyerror!model_capabilities.Capabilities {
            return capabilities(raw_ctx, model);
        }
    };

    const Mode = enum { unanswered, approve, direct, toolbox_nested };
    const Case = struct {
        label: []const u8,
        call: ToolCall,
        toolbox_args_json: []const u8,
        add_web_fetch_ask_rule: bool = false,
        use_mcp_tool: bool = false,
    };

    var toolbox_shell_buf: std.Io.Writer.Allocating = .init(alloc);
    defer toolbox_shell_buf.deinit();
    try toolbox_shell_buf.writer.writeAll("{\"run\":\"shell\",\"arguments\":{\"action\":\"run\",\"command\":\"printf ok\"}}");
    var toolbox_write_buf: std.Io.Writer.Allocating = .init(alloc);
    defer toolbox_write_buf.deinit();
    try toolbox_write_buf.writer.print("{{\"run\":\"write_file\",\"arguments\":{s}}}", .{write_args_buf.written()});
    var toolbox_mcp_buf: std.Io.Writer.Allocating = .init(alloc);
    defer toolbox_mcp_buf.deinit();
    try toolbox_mcp_buf.writer.writeAll("{\"run\":\"mcp_fake_echo\",\"arguments\":{}}");
    var toolbox_fetch_buf: std.Io.Writer.Allocating = .init(alloc);
    defer toolbox_fetch_buf.deinit();
    try toolbox_fetch_buf.writer.writeAll("{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://example.com/docs\"}}");

    const cases = [_]Case{
        .{
            .label = "shell",
            .call = .{ .id = "c_shell", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok\"}" },
            .toolbox_args_json = toolbox_shell_buf.written(),
        },
        .{
            .label = "write_file",
            .call = .{ .id = "c_write", .name = "write_file", .arguments_json = write_args_buf.written() },
            .toolbox_args_json = toolbox_write_buf.written(),
        },
        .{
            .label = "mcp_tool",
            .call = .{ .id = "c_mcp", .name = "mcp_fake_echo", .arguments_json = "{}" },
            .toolbox_args_json = toolbox_mcp_buf.written(),
            .use_mcp_tool = true,
        },
        .{
            .label = "web_fetch",
            .call = .{ .id = "c_fetch", .name = "web_fetch", .arguments_json = "{\"url\":\"https://example.com/docs\"}" },
            .toolbox_args_json = toolbox_fetch_buf.written(),
            .add_web_fetch_ask_rule = true,
        },
    };

    const Runner = struct {
        fn runMode(
            test_alloc: Allocator,
            ws: []const u8,
            fixture: *McpFixture,
            case: Case,
            mode: Mode,
        ) ![]types.PermissionGrant {
            var test_host = server.testHost(test_alloc);
            defer test_host.deinit();
            var state: server.ServerState = undefined;
            try initTestAcpState(&test_host, &state, test_alloc, ws, .ask);
            defer state.deinit();
            state.initialized = true;
            setTestClientInitialized(server.firstSession(&state).?);
            var responder: Responder = .{ .state = &state };
            state.writer = frame_writer.Writer.initCallback(&responder, Responder.write);
            if (case.add_web_fetch_ask_rule) {
                server.firstSession(&state).?.permission_rules = try testPermissionRuleSet(test_alloc, "web_fetch", "domain:example.com", .ask);
            }
            defer if (case.add_web_fetch_ask_rule) {
                server.firstSession(&state).?.permission_rules.deinit(test_alloc);
                server.firstSession(&state).?.permission_rules = .{};
            };
            if (case.use_mcp_tool) {
                const configs = [_]@import("../libfx/mcp/mcp.zig").mcp_contract.McpServerConfig{.{
                    .name = "fake",
                    .command = fixture.server,
                    .always_loaded = true,
                }};
                server.firstSession(&state).?.mcp_host = try mcp_host.Host.create(
                    test_alloc,
                    io_mod.getIo(),
                    &configs,
                    &fixture.inherited,
                    fixture.options(),
                    builtin_tools.registry,
                );
            }

            var turn_settings = try TurnSettings.capture(test_alloc, server.firstSession(&state).?);
            defer turn_settings.deinit(test_alloc);
            var ctx = AcpContext{ .alloc = test_alloc, .host = state.host, .session = server.firstSession(&state).?, .turn = &turn_settings, .session_id = "session_1", .updates = turnUpdates(test_alloc, server.firstSession(&state).?, "session_1") };
            defer ctx.deinitPublishedToolCalls();

            var arena_state = std.heap.ArenaAllocator.init(test_alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const dynamic_tools = try initialDynamicTools(&ctx, arena);
            const dynamic_names = try arena.alloc([]const u8, dynamic_tools.len);
            for (dynamic_tools, dynamic_names) |tool, *name| name.* = tool.name;

            switch (mode) {
                .unanswered => {
                    var check_ctx = AcpUnansweredApprovalCheck{
                        .ctx = &ctx,
                        .root_user_intent_context = "run the action",
                        .advertised_dynamic_tool_names = dynamic_names,
                    };
                    const denied = try AcpUnansweredApprovalCheck.check(&check_ctx, arena, "worker", case.call);
                    try std.testing.expect(denied == null);
                },
                .approve => {
                    var tool_ctx = try ctx.toolContext(arena);
                    tool_ctx.advertised_dynamic_tool_names = dynamic_names;
                    tool_ctx.root_user_intent_context = "run the action";
                    const denied = try tool_runtime.checkSubagentApprovalCall(tool_ctx, arena, "worker", case.call);
                    try std.testing.expect(denied == null);
                },
                .direct, .toolbox_nested => {
                    const turn_call: ToolCall = if (mode == .direct)
                        case.call
                    else
                        .{ .id = "c_box", .name = "toolbox", .arguments_json = case.toolbox_args_json };
                    var fake_stream: FakeStream = .{ .call = turn_call };
                    var deps = agentRuntimeDeps(&ctx);
                    deps.agent_stream_provider = .{ .context = &fake_stream, .stream_fn = FakeStream.stream };
                    deps.execute_tool_call = StubExec.execute;
                    deps.available_model_capabilities = StubExec.capabilities;
                    deps.resolve_model_capabilities = StubExec.resolveCapabilities;

                    const advertised_names = [_][]const u8{
                        "shell",
                        "write_file",
                        "web_fetch",
                        "toolbox",
                    };
                    const advertised_functions = [_]model_tool_schema.FunctionSchema{
                        builtin_tools.shell.model_schema,
                        builtin_tools.write_file.model_schema,
                        builtin_tools.web_fetch.model_schema,
                        builtin_tools.toolbox.model_schema,
                    };
                    var config = buildAgentConfig(state.host, server.firstSession(&state).?, ctx.turn, .{
                        .advertised_tool_names = &advertised_names,
                        .advertised_functions = &advertised_functions,
                        .initial_dynamic_tools = dynamic_tools,
                        .custom_tool_guidance = "",
                    });
                    if (mode == .toolbox_nested and !case.use_mcp_tool) {
                        const behind = [_][]const u8{case.call.name};
                        config.toolbox_behind = &behind;
                    }
                    const job: worker_runtime.QueuedPrompt = .{
                        .prompt = @constCast("run"),
                        .images = &.{},
                        .model = server.firstSession(&state).?.model,
                        .api_key = &.{},
                        .permission_mode = .ask,
                        .history = &.{},
                        .grants = &.{},
                        .root_user_intent_context = @constCast("run the action"),
                    };
                    _ = try agent_runtime.processAgentPrompt(&server.firstSession(&state).?.session_rt.agent, &deps, null, .{
                        .view = state.host.lifecycle_view,
                        .scope = .{ .kind = .acp, .workspace_root = ws, .session_id = "session_1" },
                        .outcome_allocator = arena,
                    }, config, job);
                },
            }

            try std.testing.expectEqual(@as(usize, 1), responder.prompts_seen);
            return types.dupePermissionGrantSlice(test_alloc, server.firstSession(&state).?.session_grants);
        }

        fn expectEqualGrants(expected: []const types.PermissionGrant, actual: []const types.PermissionGrant) !void {
            try std.testing.expect(expected.len > 0);
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |exp, act| {
                try std.testing.expectEqualSlices(u8, exp.tool_name, act.tool_name);
                try std.testing.expectEqualSlices(u8, exp.target_path, act.target_path);
                try std.testing.expectEqual(exp.shell_epoch, act.shell_epoch);
            }
        }
    };

    for (cases) |case| {
        const unanswered_grants = try Runner.runMode(alloc, workspace, &mcp_fixture, case, .unanswered);
        defer types.freePermissionGrantSlice(alloc, unanswered_grants);
        const approve_grants = try Runner.runMode(alloc, workspace, &mcp_fixture, case, .approve);
        defer types.freePermissionGrantSlice(alloc, approve_grants);
        const direct_grants = try Runner.runMode(alloc, workspace, &mcp_fixture, case, .direct);
        defer types.freePermissionGrantSlice(alloc, direct_grants);
        const toolbox_grants = try Runner.runMode(alloc, workspace, &mcp_fixture, case, .toolbox_nested);
        defer types.freePermissionGrantSlice(alloc, toolbox_grants);

        try Runner.expectEqualGrants(approve_grants, unanswered_grants);
        try Runner.expectEqualGrants(direct_grants, unanswered_grants);
        try Runner.expectEqualGrants(direct_grants, toolbox_grants);
    }
}

test "2019_T1: toolContext copies session grants without aliasing and published_tool_calls syncs parallel updates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-2019-t1.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    try retainAcpGrant(&ctx, "run_command", "git status*", 0);
    const session = server.firstSession(&state).?;
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const tool_ctx = try ctx.toolContext(arena_state.allocator());
        try std.testing.expectEqual(session.session_grants.len, tool_ctx.permission_grants.len);
        try std.testing.expect(tool_ctx.permission_grants.ptr != session.session_grants.ptr);
    }

    const Retainer = struct {
        fn run(context: *AcpContext, failures: *std.atomic.Value(usize)) void {
            var buf: [64]u8 = undefined;
            for (0..40) |idx| {
                const pat = std.mem.print(&buf, "echo parallel_{d}*", .{idx}) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                retainAcpGrant(context, "run_command", pat, 0) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                };
            }
        }
    };
    const Reader = struct {
        fn run(context: *AcpContext, a: Allocator, failures: *std.atomic.Value(usize)) void {
            var id_buf: [64]u8 = undefined;
            for (0..40) |idx| {
                var arena_state = std.heap.ArenaAllocator.init(a);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const tool_ctx = context.toolContext(arena) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                for (tool_ctx.permission_grants) |grant| {
                    if (grant.tool_name.len == 0) _ = failures.fetchAdd(1, .monotonic);
                }
                const call_id = std.mem.print(&id_buf, "t1_call_{d}", .{idx}) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                const published = context.sendToolCallPending(arena, .{
                    .id = call_id,
                    .name = "read_file",
                    .arguments_json = "{\"path\":\"README.md\"}",
                }) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                context.updates.markCardFinished(published);
                if (!context.updates.finalUpdateSent(published)) _ = failures.fetchAdd(1, .monotonic);
            }
        }
    };

    var failures = std.atomic.Value(usize).init(0);
    {
        const t1 = try std.Thread.spawn(.{}, Retainer.run, .{ &ctx, &failures });
        defer t1.join();
        const t2 = try std.Thread.spawn(.{}, Reader.run, .{ &ctx, alloc, &failures });
        defer t2.join();
        const t3 = try std.Thread.spawn(.{}, Reader.run, .{ &ctx, alloc, &failures });
        defer t3.join();
    }
    try std.testing.expectEqual(@as(usize, 0), failures.load(.monotonic));
}

test "B2118 T1: concurrent sendToolCallPending with same call.id and failing writer must not free id while sibling holds it" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();

    const Shared = struct {
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        entered_write: bool = false,
        release_write: bool = false,
        t2_ready: bool = false,
        t1_done: bool = false,

        fn onWait(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const io = io_mod.getIo();
            // `published_tool_calls_mutex` is held here; mark `t2_ready` with
            // a separate atomic or after unlocking? No, `shared.mutex` is never
            // taken inside `published_tool_calls_mutex` except by this hook, and
            // `shared.mutex` never takes `published_tool_calls_mutex`.
            self.mutex.lockUncancelable(io);
            self.t2_ready = true;
            self.cond.broadcast(io);
            self.mutex.unlock(io);
        }

        fn onWrite(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.entered_write = true;
            self.cond.broadcast(io);
            while (!self.release_write) {
                self.cond.waitUncancelable(io, &self.mutex);
            }
            return error.BrokenPipe;
        }
    };

    var shared = Shared{};
    state.writer = frame_writer.Writer.initCallback(&shared, Shared.onWrite);
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    ctx.updates.on_pending_wait = Shared.onWait;
    ctx.updates.on_pending_wait_ctx = &shared;
    defer ctx.deinitPublishedToolCalls();

    const call: ToolCall = .{
        .id = "call_uaf_dup_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };

    var t1_err: ?anyerror = null;
    var t2_err: ?anyerror = null;
    var t2_ok = false;

    const Thread1 = struct {
        fn run(c: *AcpContext, a: Allocator, s: *Shared, tc: ToolCall, out_err: *?anyerror) void {
            var arena_state = std.heap.ArenaAllocator.init(a);
            defer arena_state.deinit();
            _ = c.sendToolCallPending(arena_state.allocator(), tc) catch |err| {
                out_err.* = err;
            };
            const io = io_mod.getIo();
            s.mutex.lockUncancelable(io);
            s.t1_done = true;
            s.cond.broadcast(io);
            s.mutex.unlock(io);
        }
    };
    const Thread2 = struct {
        fn run(c: *AcpContext, a: Allocator, s: *Shared, tc: ToolCall, out_err: *?anyerror, out_ok: *bool) void {
            const io = io_mod.getIo();
            s.mutex.lockUncancelable(io);
            while (!s.entered_write) s.cond.waitUncancelable(io, &s.mutex);
            s.mutex.unlock(io);

            var arena_state = std.heap.ArenaAllocator.init(a);
            defer arena_state.deinit();
            const id2 = c.sendToolCallPending(arena_state.allocator(), tc) catch |err| {
                out_err.* = err;
                return;
            };

            s.mutex.lockUncancelable(io);
            s.t2_ready = true;
            s.cond.broadcast(io);
            while (!s.t1_done) s.cond.waitUncancelable(io, &s.mutex);
            s.mutex.unlock(io);

            out_ok.* = std.mem.eql(u8, id2, tc.id);
        }
    };

    const t1 = try std.Thread.spawn(.{}, Thread1.run, .{ &ctx, alloc, &shared, call, &t1_err });
    const t2 = try std.Thread.spawn(.{}, Thread2.run, .{ &ctx, alloc, &shared, call, &t2_err, &t2_ok });
    {
        const io = io_mod.getIo();
        shared.mutex.lockUncancelable(io);
        while (!shared.t2_ready) shared.cond.waitUncancelable(io, &shared.mutex);
        shared.release_write = true;
        shared.cond.broadcast(io);
        shared.mutex.unlock(io);
    }
    t1.join();
    t2.join();

    if (t2_err == null) {
        try std.testing.expect(t2_ok);
    }
    try std.testing.expectEqual(@as(?anyerror, error.BrokenPipe), t1_err);
    try std.testing.expectEqual(@as(?anyerror, error.BrokenPipe), t2_err);

    // Failed publish entries stay invisible to every card-state helper and
    // turn-end cleanup (FXC-2255).
    try std.testing.expect(!ctx.updates.hasPublishedToolCall(call.id));
    ctx.updates.markCardFinished(call.id);
    try std.testing.expectEqual(ToolCallCard.open, ctx.updates.published_tool_calls.get(call.id).?.card);
    try std.testing.expect(!ctx.updates.finalUpdateSent(call.id));

    const CountingWriter = struct {
        writes: usize = 0,

        fn write(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
        }
    };
    var counter = CountingWriter{};
    state.writer = frame_writer.Writer.initCallback(&counter, CountingWriter.write);

    ctx.updates.finishOpenToolCalls("Tool failed");
    try std.testing.expectEqual(@as(usize, 0), counter.writes);

    // Even if a failed entry were ever marked finished, `finalUpdateSent` still
    // rejects it because `entry.state != .published`.
    ctx.updates.published_tool_calls.getPtr(call.id).?.card = .finished;
    try std.testing.expect(!ctx.updates.finalUpdateSent(call.id));

    state.writer = frame_writer.Writer.initCallback(&shared, Shared.onWrite);
    const provider_call: ToolCall = .{
        .id = "call_uaf_provider_1",
        .name = "exa_search",
        .arguments_json = "{\"query\":\"fx\"}",
    };
    var provider_arena = std.heap.ArenaAllocator.init(alloc);
    defer provider_arena.deinit();
    try std.testing.expectError(error.BrokenPipe, ctx.sendToolCallPending(provider_arena.allocator(), provider_call));

    counter.writes = 0;
    state.writer = frame_writer.Writer.initCallback(&counter, CountingWriter.write);
    try std.testing.expect(!ctx.updates.hasPublishedToolCall(provider_call.id));
    try ctx.updates.sendProviderTerminal(provider_call.id, .{ .kind = .completed, .summary = "ok" }, "Search ok", ctx.host.cfg.minimalKernel());
    try std.testing.expectEqual(@as(usize, 0), counter.writes);
}

test "B2118 T2: concurrent sendToolCallPending with same call.id sends pending tool_call before sibling tool_call_update" {
    const alloc = std.testing.allocator;
    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, "/tmp/workspace", .ask);
    defer state.deinit();

    const FrameLog = struct {
        mutex: std.Io.Mutex = .init,
        updates: std.ArrayList([]u8) = .empty,
        alloc: Allocator,

        fn deinit(self: *@This()) void {
            for (self.updates.items) |u| self.alloc.free(u);
            self.updates.deinit(self.alloc);
        }

        fn write(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{});
            defer parsed.deinit();
            const update = parsed.value.object.get("params").?.object.get("update").?.object;
            const kind = update.get("sessionUpdate").?.string;
            const owned = try self.alloc.dupe(u8, kind);
            errdefer self.alloc.free(owned);
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.updates.append(self.alloc, owned);
        }
    };

    const call: ToolCall = .{
        .id = "call_order_dup_0001",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };

    const HookAllocator = struct {
        backing: Allocator,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        t1_tid: ?std.Thread.Id = null,
        saw_id_dupe: bool = false,
        t1_paused: bool = false,
        release_t1: bool = false,
        t2_ready: bool = false,
        target_len: usize,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable: Allocator.VTable = .{
            .alloc = hookAlloc,
            .resize = hookResize,
            .remap = hookRemap,
            .free = hookFree,
        };

        fn onWait(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            self.t2_ready = true;
            self.cond.broadcast(io);
            self.mutex.unlock(io);
        }

        fn hookAlloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            const tid = self.t1_tid;
            const should_pause = tid != null and std.Thread.getCurrentId() == tid.? and self.saw_id_dupe and !self.t1_paused;
            if (should_pause) {
                self.t1_paused = true;
                self.cond.broadcast(io);
                while (!self.release_t1) {
                    self.cond.waitUncancelable(io, &self.mutex);
                }
            } else if (tid != null and std.Thread.getCurrentId() == tid.? and len == self.target_len) {
                self.saw_id_dupe = true;
            }
            self.mutex.unlock(io);
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn hookResize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn hookRemap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn hookFree(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var frame_log = FrameLog{ .alloc = alloc };
    defer frame_log.deinit();
    state.writer = frame_writer.Writer.initCallback(&frame_log, FrameLog.write);

    var hook = HookAllocator{ .backing = alloc, .target_len = call.id.len };
    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = hook.allocator(),
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(hook.allocator(), server.firstSession(&state).?, "session_1"),
    };
    ctx.updates.on_pending_wait = HookAllocator.onWait;
    ctx.updates.on_pending_wait_ctx = &hook;
    defer ctx.deinitPublishedToolCalls();

    var t1_err: ?anyerror = null;
    var t2_err: ?anyerror = null;

    const Thread1 = struct {
        fn run(c: *AcpContext, h: *HookAllocator, tc: ToolCall, out_err: *?anyerror) void {
            {
                const io = io_mod.getIo();
                h.mutex.lockUncancelable(io);
                h.t1_tid = std.Thread.getCurrentId();
                h.cond.broadcast(io);
                h.mutex.unlock(io);
            }
            var arena_state = std.heap.ArenaAllocator.init(h.backing);
            defer arena_state.deinit();
            _ = c.sendToolCallPending(arena_state.allocator(), tc) catch |err| {
                out_err.* = err;
            };
        }
    };
    const Thread2 = struct {
        fn run(c: *AcpContext, h: *HookAllocator, tc: ToolCall, out_err: *?anyerror) void {
            const io = io_mod.getIo();
            h.mutex.lockUncancelable(io);
            while (!h.t1_paused) h.cond.waitUncancelable(io, &h.mutex);
            h.mutex.unlock(io);

            var arena_state = std.heap.ArenaAllocator.init(h.backing);
            defer arena_state.deinit();
            const id2 = c.sendToolCallPending(arena_state.allocator(), tc) catch |err| {
                out_err.* = err;
                return;
            };
            c.updates.sendToolCallProgressText(id2, "running") catch |err| {
                out_err.* = err;
                return;
            };

            h.mutex.lockUncancelable(io);
            h.t2_ready = true;
            h.cond.broadcast(io);
            h.mutex.unlock(io);
        }
    };

    const t1 = try std.Thread.spawn(.{}, Thread1.run, .{ &ctx, &hook, call, &t1_err });
    const t2 = try std.Thread.spawn(.{}, Thread2.run, .{ &ctx, &hook, call, &t2_err });
    {
        const io = io_mod.getIo();
        hook.mutex.lockUncancelable(io);
        while (!hook.t2_ready) hook.cond.waitUncancelable(io, &hook.mutex);
        hook.release_t1 = true;
        hook.cond.broadcast(io);
        hook.mutex.unlock(io);
    }
    t1.join();
    t2.join();

    try std.testing.expectEqual(@as(?anyerror, null), t1_err);
    try std.testing.expectEqual(@as(?anyerror, null), t2_err);
    try std.testing.expectEqual(@as(usize, 2), frame_log.updates.items.len);
    try std.testing.expectEqualStrings("tool_call", frame_log.updates.items[0]);
    try std.testing.expectEqualStrings("tool_call_update", frame_log.updates.items[1]);
}

test "B2118 T3: live_authority != null never merges main session.session_grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "note.txt", .data = "ok\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const note_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "note.txt" });
    defer alloc.free(note_path);

    const RejectResponder = struct {
        state: *server.ServerState,
        prompts_seen: usize = 0,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var msg = try jsonrpc.parseMessage(self.state.alloc, frame);
            defer jsonrpc.freeMessage(self.state.alloc, &msg);
            if (!std.mem.eql(u8, msg.method, "session/request_permission")) return;
            self.prompts_seen += 1;
            const id = msg.id orelse return error.MissingRequestId;
            server.handleClientResponse(self.state, self.state.alloc, &.{
                .id = id,
                .result_raw = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject_once\"}}",
            });
        }
    };

    var test_host = server.testHost(alloc);
    defer test_host.deinit();
    var state: server.ServerState = undefined;
    try initTestAcpState(&test_host, &state, alloc, workspace, .ask);
    defer state.deinit();
    state.initialized = true;
    setTestClientInitialized(server.firstSession(&state).?);
    var responder = RejectResponder{ .state = &state };
    state.writer = frame_writer.Writer.initCallback(&responder, RejectResponder.write);

    const ask_rules = try testPermissionRuleSet(alloc, "web_fetch", "domain:example.com", .ask);
    server.firstSession(&state).?.permission_rules = ask_rules;
    defer {
        server.firstSession(&state).?.permission_rules.deinit(alloc);
        server.firstSession(&state).?.permission_rules = .{};
    }

    var turn_settings = try TurnSettings.capture(alloc, server.firstSession(&state).?);
    defer turn_settings.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .host = state.host,
        .session = server.firstSession(&state).?,
        .turn = &turn_settings,
        .session_id = "session_1",
        .updates = turnUpdates(alloc, server.firstSession(&state).?, "session_1"),
    };
    defer ctx.deinitPublishedToolCalls();

    try tmp.dir.createDirPath(io_mod.getIo(), "sub");
    const write_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "sub", "note.txt" });
    defer alloc.free(write_path);
    const workspace_glob = try std.Io.Dir.path.join(alloc, &.{ workspace, "**" });
    defer alloc.free(workspace_glob);
    try retainAcpGrant(&ctx, "write_file", workspace_glob, 0);
    try retainAcpGrant(&ctx, "web_fetch", "domain:example.com", 0);

    var write_args_buf: std.Io.Writer.Allocating = .init(alloc);
    defer write_args_buf.deinit();
    try write_args_buf.writer.writeAll("{\"path\":");
    try jsonrpc.writeJsonStr(write_path, &write_args_buf.writer);
    try write_args_buf.writer.writeAll(",\"content\":\"x\\n\"}");
    const write_call: ToolCall = .{
        .id = "c_write_live",
        .name = "write_file",
        .arguments_json = write_args_buf.written(),
    };
    const fetch_call: ToolCall = .{
        .id = "c_fetch_live",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    };
    const read_args = try alloc.print("{{\"path\":\"{s}\"}}", .{note_path});
    defer alloc.free(read_args);
    const read_call: ToolCall = .{
        .id = "c_read_live",
        .name = "read_file",
        .arguments_json = read_args,
    };

    const allowed_tools = [_][]const u8{ "write_file", "web_fetch", "read_file" };
    const live_auth: agent_runtime.LiveToolAuthority = .{
        .generation = 1,
        .root_id = "root_1",
        .tools = &allowed_tools,
        .integrations = &.{},
        .rules = ask_rules,
        .grants = &.{},
        .permission_mode = .ask,
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. requestPreparedFileMutationPermissionOutcomeForRuntime:
    //    live_authority != null ignores main's grant and prompts; == null uses it.
    const write_review = TestReviewTurn.init("run", write_call);
    var prepared = (try tool_admission.prepareFileMutationCall(arena, write_call, .{
        .tool_registry = ctx.toolRegistry(),
        .workspace_root = workspace,
    })).prepared;
    const fm_isolated = try requestPreparedFileMutationPermissionOutcomeForRuntime(
        &ctx,
        arena,
        write_call,
        &prepared,
        write_review.context(),
        .ask,
        &.{},
        live_auth,
        &.{},
    );
    try std.testing.expect(fm_isolated.decision.isDenied());
    try std.testing.expectEqual(@as(usize, 1), responder.prompts_seen);

    var prepared2 = (try tool_admission.prepareFileMutationCall(arena, write_call, .{
        .tool_registry = ctx.toolRegistry(),
        .workspace_root = workspace,
    })).prepared;
    const fm_main = try requestPreparedFileMutationPermissionOutcomeForRuntime(
        &ctx,
        arena,
        write_call,
        &prepared2,
        write_review.context(),
        .ask,
        &.{},
        null,
        &.{},
    );
    try std.testing.expectEqual(@as(@TypeOf(fm_main.decision), .once), fm_main.decision);
    try std.testing.expectEqual(@as(usize, 1), responder.prompts_seen);

    // 2. requestToolPermissionOutcomeWithRequest:
    //    live_authority != null ignores main's grant and prompts; == null uses it.
    const fetch_review = TestReviewTurn.init("run", fetch_call);
    const fetch_isolated = try requestToolPermissionOutcomeWithRequest(
        &ctx,
        arena,
        fetch_call,
        fetch_review.context(),
        .ask,
        &.{},
        live_auth,
        null,
        &.{},
        null,
    );
    try std.testing.expect(fetch_isolated.decision.isDenied());
    try std.testing.expectEqual(@as(usize, 2), responder.prompts_seen);

    const fetch_main = try requestToolPermissionOutcomeWithRequest(
        &ctx,
        arena,
        fetch_call,
        fetch_review.context(),
        .ask,
        &.{},
        null,
        null,
        &.{},
        null,
    );
    try std.testing.expectEqual(@as(@TypeOf(fetch_main.decision), .once), fetch_main.decision);
    try std.testing.expectEqual(@as(usize, 2), responder.prompts_seen);

    // 3. executeToolCall with live_authority != null runs allowed tools and blocks tools outside live_authority.
    const read_res = try executeToolCall(&ctx, .{
        .call = read_call,
        .call_allocator = arena,
        .result_allocator = arena,
        .authority = .ordinary,
        .permission_mode = .ask,
        .session_grants = &.{},
        .live_authority = live_auth,
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 64 * 1024,
    });
    try std.testing.expectEqual(@as(@TypeOf(read_res.status), .success), read_res.status);
    try std.testing.expectError(error.LiveToolAuthorityUnavailable, executeToolCall(&ctx, .{
        .call = .{ .id = "c_blocked_live", .name = "glob_files", .arguments_json = "{\"pattern\":\"*\"}" },
        .call_allocator = arena,
        .result_allocator = arena,
        .authority = .ordinary,
        .permission_mode = .ask,
        .session_grants = &.{},
        .live_authority = live_auth,
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 64 * 1024,
    }));
    try std.testing.expectEqual(@as(usize, 2), responder.prompts_seen);
}

test "FXC-2262: grantsForAdmission matches inline session-grant merge for null and non-null live_authority" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const local_grants = [_]PermissionGrant{
        .{ .tool_name = @constCast("read"), .target_path = @constCast("/tmp/local.txt"), .shell_epoch = 0 },
    };
    const session_grants = [_]PermissionGrant{
        .{ .tool_name = @constCast("edit"), .target_path = @constCast("/tmp/session.txt"), .shell_epoch = 0 },
    };

    const merged_null = try grantsForAdmission(arena, &local_grants, &session_grants, null);
    const expected_null = try tool_admission.appendGrants(arena, &local_grants, &session_grants);
    try std.testing.expectEqual(expected_null.len, merged_null.len);
    for (expected_null, merged_null) |exp, got| {
        try std.testing.expectEqualStrings(exp.tool_name, got.tool_name);
        try std.testing.expectEqualStrings(exp.target_path, got.target_path);
    }

    const live: agent_runtime.LiveToolAuthority = .{
        .generation = 1,
        .root_id = "root",
        .tools = &.{"read_file"},
        .integrations = &.{},
        .rules = .{},
        .grants = &.{},
        .permission_mode = .ask,
    };
    const kept_live = try grantsForAdmission(arena, &local_grants, &session_grants, live);
    try std.testing.expectEqual(@as(usize, 1), kept_live.len);
    try std.testing.expectEqualStrings("read", kept_live[0].tool_name);
    try std.testing.expectEqualStrings("/tmp/local.txt", kept_live[0].target_path);
}
