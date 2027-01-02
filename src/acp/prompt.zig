const std = @import("std");
const experiment_build = @import("../core/config/experiment_build.zig");
const collections = @import("../core/shared/collections.zig");
const observation = @import("../core/agent/runtime/observation.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const fake_server = @import("../core/mcp_host/fake_server.zig");
const mcp_runtime = @import("../core/mcp_host/runtime.zig");
const std_builtin = @import("builtin");
const continuation = @import("../core/continuation/continuation.zig");
const command_admission = @import("../core/permissions/command_admission.zig");
const auth_runtime = @import("../core/auth/auth_runtime.zig");
const credentials = @import("../core/auth/credentials.zig");
const secret = @import("../core/auth/secret.zig");
const model_provider = @import("../core/config/model_provider.zig");
const host = @import("../core/hosts/host.zig");
const host_target = @import("../core/hosts/target.zig");
const session_title_generation = @import("../core/session/session_title_generation.zig");
const session_display_metadata = @import("../core/session/session_display_metadata.zig");
const token_pass_team = @import("../core/gateway/token_pass_team.zig");
const js_host_tools = if (host_target.is_wasm)
    @import("../core/hosts/js_host_tools.zig")
else
    struct {};
const js_host_steering = if (host_target.is_wasm)
    @import("../core/hosts/js_host_steering.zig")
else
    struct {};
const io_mod = @import("../core/shared/io.zig");
const select_watch = @import("../core/shared/select_watch.zig");
const host_attachments = @import("../core/hosts/host_attachments.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const image_data = @import("../core/images/image_data.zig");
const jsonrpc = @import("jsonrpc.zig");
const acp_types = @import("types.zig");
const prompt_test_controls = @import("prompt_test_controls.zig");
const server = @import("server.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const sessions = @import("sessions.zig");
const client_instructions = @import("client_instructions.zig");
const agent_runtime = @import("../core/agent/agent_runtime.zig");
const runtime_user_hooks = @import("../core/agent/runtime/user_hooks.zig");
const agent_execution_memory = @import("../core/agent/execution_memory.zig");
const diff_mod = @import("../core/output/diff.zig");
const file_mutation = @import("../core/tooling/file_mutation.zig");
const file_mutation_contract = @import("../core/tooling/file_mutation_contract.zig");
const catalog_state = @import("../core/mcp/catalog_state.zig");
const mcp_elicitation = @import("../core/mcp/elicitation.zig");
const question_form = @import("../core/agent/question_form.zig");
const mrtr = @import("../core/mcp/mrtr.zig");
const mcp_tools = @import("../core/mcp/features/tools.zig");
const permission_auto_classifier = @import("../core/permissions/auto_classifier.zig");
const auto_classifier_context = @import("../core/permissions/auto_classifier_context.zig");
const permissions = @import("../core/permissions/permissions.zig");
const permission_request = @import("../core/permissions/permission_request.zig");
const permission_prompter = @import("../core/permissions/permission_prompter.zig");
const mcp_call_capability = @import("../core/tool_bridge/tool_bridge.zig").capability;
const mcp_call_bridge = @import("../core/tool_bridge/tool_bridge.zig").bridge;
const session_codec = @import("../core/session/session_codec.zig");
const session_store = @import("../core/session/session_store.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const session_sink = @import("../core/session/session_sink.zig");
const session_usage = @import("../core/session_usage/session_usage.zig");
const session_callbacks = @import("../core/agent/runtime/session_callbacks.zig");
const compaction_activity = @import("../core/output/compaction_activity.zig");
const activity_status = @import("../core/output/activity_status.zig");
const turn_capture = @import("../core/workspace/turn_capture.zig");
const libfx_steering = @import("libfx_steering.zig");
const session_child_store = @import("../core/session/session_child_store.zig");
const result_store = @import("../core/session/result_store.zig");
const session_runtime = @import("../core/session/session.zig");
const subagent_agent_adapter = @import("../core/subagent/agent_adapter.zig");
const subagent_domain = @import("../core/subagent/domain.zig");
const subagent_execution = @import("../core/subagent/execution.zig");
const subagent_model_contract = @import("../core/subagent/model_contract.zig");
const subagent_tool_host = @import("../core/subagent/tool_host.zig");
const gateway_model_catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const skill_invocation = @import("../core/skills/skill_invocation.zig");
const context_contract = @import("../core/workspace/context_contract.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const display_width = @import("../core/shared/display_width.zig");
const link_rows = @import("../core/shared/link_rows.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const command_output_text = @import("command_output_text.zig");
const CommandOutputText = command_output_text.CommandOutputText;
const tool_projection_mod = @import("../core/tooling/tool_projection.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_admission = @import("../core/tooling/tool_admission.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_set_contract = @import("../core/tooling/tool_set.zig");
const tool_mcp_runtime = @import("../core/tooling/tool_mcp_runtime.zig");
const tool_presentation = @import("../core/tooling/tool_presentation.zig");
const toolbox = @import("../core/tooling/toolbox.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const tool_result_errors = @import("../core/tooling/tool_result_errors.zig");
const tool_runtime = @import("../core/tooling/tool_runtime.zig");
const command_output_content = @import("../core/tooling/command_output_content.zig");
const builtin_tools = @import("../builtins/tools.zig");
const shell_projection = @import("../builtins/shell_projection.zig");
const test_builtin_gateway = if (std_builtin.is_test)
    @import("../builtins/gateway.zig")
else
    struct {};
const types = @import("../core/shared/types.zig");
const history_range = @import("../core/shared/history_range.zig");
const recovery_rules = @import("../core/recovery/recovery.zig");
const worker_runtime = @import("../core/agent/worker_runtime.zig");
const AgentTurnSettings = worker_runtime.AgentTurnSettings;
const agent_stream_provider = @import("../core/agent/stream_provider.zig");
const libfx_hooks = @import("libfx_hooks.zig");
const runtime_gateway_step = @import("../core/agent/runtime/gateway_step.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;

const no_active_session_rpc_error = jsonrpc.RpcError{
    .code = ErrorCode.invalid_params,
    .message = "No active session",
};
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;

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
            .message = "Prompt images exceed the libfx limit",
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

fn promptExecutionFailure(alloc: Allocator, err: anyerror, provider: model_provider.ProviderId) anyerror!TerminalOutcome {
    if (server.signInRequiredError(alloc, err, provider)) |rpc_error| return .{ .rpc_error = rpc_error };
    return switch (err) {
        error.ModelImageCapabilityUnavailable,
        error.SubscriptionNativeImageUnavailable,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompts are unavailable for the selected model",
        } },
        // The guard's notice is the message; `crash_loop` tells a client why.
        // A server error code: the request's parameters were fine.
        error.CrashLoop => .{ .rpc_error = .{
            .code = ErrorCode.crash_loop,
            .message = recovery_rules.crash_loop_notice,
            .data = .{ .code = "crash_loop" },
        } },
        // Only a compaction's save reports it (`session_adapter.Session.commitCompaction`),
        // so a turn whose own compaction hit it says what `/compact` says.
        error.SessionPersistenceUncertain => .{ .rpc_error = .{
            .code = ErrorCode.internal_error,
            .message = manualCompactFailureMessage(err),
        } },
        else => err,
    };
}

fn expectAuthRpc(err: anyerror, provider: model_provider.ProviderId, msg: []const u8) !void {
    const out = try promptExecutionFailure(std.testing.allocator, err, provider);
    try std.testing.expectEqual(ErrorCode.authentication_required, out.rpc_error.code);
    try std.testing.expectEqualStrings(msg, out.rpc_error.message);
}

test "a turn whose shared fx login an older fx changed ends asking the person to confirm their account" {
    try expectAuthRpc(error.OldFxLoginChanged, .gateway, credentials.older_fx_changed_login_message);
}

test "a turn whose Google account signed out with no account active ends with that message" {
    try expectAuthRpc(error.GoogleNoActiveAccount, .google, credentials.no_active_google_account_message);
}

test "promptExecutionFailure maps credential refresh and authority errors to auth_required" {
    const chg = auth_runtime.preparationFailureNotice(error.CredentialAuthorityChanged).?;
    try expectAuthRpc(error.CredentialRefreshUnavailable, .codex, credentials.missing_chatgpt_credential_message);
    for ([_]anyerror{
        error.CredentialAuthorityChanged, error.ChatGptAccountChanged,
        error.GoogleAccountChanged,       error.GrokAccountChanged,
    }) |e| try expectAuthRpc(e, .codex, chg);
    const t_err = promptExecutionFailure(std.testing.allocator, error.OAuthRequestFailed, .codex);
    try std.testing.expectError(error.OAuthRequestFailed, t_err);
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

/// Where an announced tool-call card stands. A card is open until ACP sends
/// its final update; a provider-executed search waits for its terminal
/// lifecycle event instead of a tool result.
const ToolCallCard = enum {
    open,
    awaiting_provider_terminal,
    finished,
};

/// What one call's command output holds back, per stream.
const CommandOutputTail = struct {
    /// Owned.
    call_id: []u8,
    streams: std.EnumArray(command_output_content.Stream, CommandOutputText) = .initFill(.{}),
    /// Each stream's escapes, which a chunk can cut off as it can a character.
    plain: std.EnumArray(command_output_content.Stream, ChunkStripper) = .initFill(.{}),

    fn held(self: *const CommandOutputTail) bool {
        for (self.streams.values) |output| {
            if (output.pending_len > 0) return true;
        }
        for (&self.plain.values) |*plain| {
            if (plain.holds()) return true;
        }
        return false;
    }

    fn deinit(self: *CommandOutputTail, alloc: Allocator) void {
        for (&self.plain.values) |*plain| plain.end(alloc, "a command's output");
        mem_utils.free(alloc, self.call_id);
    }
};

const PublishedToolCall = struct {
    action: ?tool_call_presentation.Action = null,
    card: ToolCallCard,
    state: enum { announcing, published, failed } = .announcing,
    err: anyerror = error.Unexpected,
};

/// Pure final admission for every ACP model request. A persisted or
/// reconfigured session cannot issue an ultrafast request unless the current
/// Gateway catalog still verifies the selected model capability.
fn ultrafastPromptAllowed(
    state: *const server.ServerState,
    session: *const server.ActiveSessionState,
) bool {
    if (!session.turn_settings.ultrafast_mode) return true;
    const catalog_ready = state.capability_resolver.answered();
    const bundle = state.cfg.provider_set.select(session.provider);
    const capabilities = state.capability_resolver.available(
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

const NoticeSeverity = enum { info, warning };

const notice_space = " \t\r\n";

/// The title of the notice for `plain`, or null when it holds only
/// whitespace, such as the line break the runtime sends after a line. A
/// title stands alone, so the `[context]` tag, which is for the model, and
/// the whitespace around the text are left out (`tests/tla/acp/AcpNotices.tla`
/// OneNoticePerMessage).
fn noticeTitle(plain: []const u8) ?[]const u8 {
    const untagged = std.mem.cutPrefix(u8, plain, "[context]") orelse plain;
    const title = std.mem.trim(u8, untagged, notice_space);
    if (title.len > 0) return title;
    const whole = std.mem.trim(u8, plain, notice_space);
    return if (whole.len > 0) whole else null;
}

test "noticeTitle trims a notice and drops whitespace alone" {
    try std.testing.expectEqualStrings("MCP description for x", noticeTitle("[context] MCP description for x\n").?);
    try std.testing.expectEqualStrings("↻ Restarted the answer", noticeTitle("\n\n↻ Restarted the answer\n\n").?);
    try std.testing.expectEqualStrings("[context]", noticeTitle("[context]").?);
    try std.testing.expect(noticeTitle("\n") == null);
    try std.testing.expect(noticeTitle(" \t\r\n") == null);
    try std.testing.expect(noticeTitle("") == null);
}

/// The most bytes of an input that `fuzzNoticeTitle` reads. A saved input past it
/// reads as empty.
const acp_notice_title_buffer_bytes = 1024;

fn fuzzNoticeTitle(_: void, smith: *std.testing.Smith) !void {
    var buffer: [acp_notice_title_buffer_bytes]u8 = undefined;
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

test "every saved input of the acp_notice_title fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").acp_notice_title, acp_notice_title_buffer_bytes);
}

const AgentMessageKind = enum {
    assistant,
    operational,
};

/// How the agent text a request sent so far ends. A client without notices
/// reads fx's notice as agent text, and many join every message into one
/// text, so a notice is its own paragraph between the text before it and the
/// text after it (`AcpContext.sendAgentTextPart`).
const AgentTextEnd = enum {
    none,
    open_line,
    line_break,
    blank_line,

    /// The line breaks that end text with a blank line.
    const blank_line_breaks = "\n\n".len;

    /// How the text ends once `text` follows text that ended at `end`. Text
    /// streams in chunks, so a chunk of line breaks alone adds to the line
    /// breaks before it. Line breaks before any text show nothing. A `\r\n`
    /// counts as one line break, and a lone `\r` changes nothing.
    fn after(end: AgentTextEnd, text: []const u8) AgentTextEnd {
        if (text.len == 0) return end;
        const rest = std.mem.trimEnd(u8, text, "\r\n");
        const breaks = std.mem.count(u8, text[rest.len..], "\n");
        if (rest.len == 0) return if (breaks == 0) end else switch (end) {
            .none => .none,
            .open_line => if (breaks == 1) .line_break else .blank_line,
            .line_break, .blank_line => .blank_line,
        };
        return switch (breaks) {
            0 => .open_line,
            1 => .line_break,
            else => .blank_line,
        };
    }

    /// What goes before the next text so that it starts a new paragraph.
    fn paragraphBreak(end: AgentTextEnd) []const u8 {
        return switch (end) {
            .none, .blank_line => "",
            .line_break => "\n",
            .open_line => "\n\n",
        };
    }
};

/// How much of a notice's text to keep so that it ends with at most a blank
/// line, with `\r\n` as one line break.
fn keptForBlankLine(text: []const u8) usize {
    var end = std.mem.trimEnd(u8, text, "\r\n").len;
    var breaks: usize = 0;
    while (end < text.len and breaks < AgentTextEnd.blank_line_breaks) : (end += 1) {
        if (text[end] == '\n') breaks += 1;
    }
    return end;
}

/// What a turn reads of the session's model route.
const RouteView = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    turn_settings: AgentTurnSettings,
};

/// The sign-in one tool call sends. A refresh publishes a new credential and
/// frees the server's previous one (`src/acp/server.zig` `adoptServerCredential`),
/// so a call keeps its own copy while it runs (`src/acp/prompt.zig` "a tool call
/// keeps the sign-in a refresh replaces", "a refresh and a tool call share the
/// server's sign-in"), and a subagent's turn borrows the copy its run owns.
const ToolSignIn = struct {
    api_key: []const u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]const u8,
    gateway_team: ?[]const u8,
};

/// What a subagent's turn reads of the session's model route, copied under
/// `subagent_authority_mutex` when the turn starts, with its model catalog.
/// `session/set_config_option` sets the route under the same lock and frees
/// what it held: the model, the key, the account, the team and the catalog.
/// A turn that kept pointers into the session would read freed memory, so it
/// reads this copy, which a later switch leaves as it was. A switch does not
/// move a subagent that exists: it keeps the provider and model it was
/// created with, and a subagent created after the switch takes the new ones.
const ModelRoute = struct {
    provider: model_provider.ProviderId,
    model: []u8,
    /// The session's turn settings when the subagent's turn started; its
    /// lists borrow the server's.
    turn_settings: AgentTurnSettings,
    credential_source: ?types.CredentialSource,
    api_key: []u8,
    credential_refresh_after_ms: ?i64,
    account_id: ?[]u8,
    gateway_team: ?[]u8,
    resolver: gateway_provider.CapabilityResolver,

    /// Copies the active session's route. Call with `subagent_authority_mutex` held.
    fn take(alloc: Allocator, state: *server.ServerState, active: *const server.ActiveSessionState) Allocator.Error!ModelRoute {
        const model = try alloc.dupe(u8, active.model);
        errdefer mem_utils.free(alloc, model);
        const api_key = try alloc.dupe(u8, active.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id: ?[]u8 = if (active.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| mem_utils.free(alloc, value);
        const gateway_team: ?[]u8 = if (state.gateway_team) |value| try alloc.dupe(u8, value) else null;
        errdefer if (gateway_team) |value| mem_utils.free(alloc, value);
        var resolver = try state.capability_resolver.snapshot(alloc);
        errdefer resolver.deinit(alloc);
        return .{
            .provider = active.provider,
            .model = model,
            .turn_settings = active.turn_settings,
            .credential_source = active.credential_source,
            .api_key = api_key,
            .credential_refresh_after_ms = active.credential_refresh_after_ms,
            .account_id = account_id,
            .gateway_team = gateway_team,
            .resolver = resolver,
        };
    }

    fn deinit(self: *ModelRoute, alloc: Allocator) void {
        self.resolver.deinit(alloc);
        if (self.gateway_team) |value| mem_utils.free(alloc, value);
        if (self.account_id) |value| mem_utils.free(alloc, value);
        secret.zeroAndFree(alloc, self.api_key);
        mem_utils.free(alloc, self.model);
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

const AcpContext = struct {
    alloc: Allocator,
    state: *server.ServerState,
    session_id: []const u8,
    /// The turn of this `session/prompt` request (spec U4 decline marks).
    user_turn_id: u64 = 0,
    /// Tool-call IDs already announced with a pending update, and where each
    /// card stands. Keys are owned copies of provider call ids so the ID
    /// stays stable from permission review through execution, and are freed
    /// only in `deinitPublishedToolCalls` at turn end (`RULES.md` D7).
    published_tool_calls: collections.StringArrayMap(PublishedToolCall) = .empty,
    published_tool_calls_mutex: std.Io.Mutex = .init,
    /// Calls whose command output ended partway through a character. A
    /// command's worker thread sends its output, and keeps sending after
    /// `yield_time_ms` while the turn goes on, so this list has its own lock.
    /// The output path never touches `published_tool_calls`. A card's final
    /// update takes `command_output_mutex` and then, once it is released,
    /// `published_tool_calls_mutex`; no code holds one while it takes the other.
    command_output_tails: std.ArrayList(CommandOutputTail) = .empty,
    command_output_mutex: std.Io.Mutex = .init,
    published_tool_calls_cond: std.Io.Condition = .init,
    on_pending_wait: if (std_builtin.is_test) ?*const fn (?*anyopaque) void else void = if (std_builtin.is_test) null else {},
    on_pending_wait_ctx: if (std_builtin.is_test) ?*anyopaque else void = if (std_builtin.is_test) null else {},
    message_id: acp_types.MessageIdBuffer = undefined,
    message_kind: ?AgentMessageKind = null,
    /// The reply's escapes, which a delta can cut off. Only the turn's
    /// worker sends reply text, so this needs no lock.
    reply_text: ChunkStripper = .{},
    text_end: AgentTextEnd = .none,
    /// The last agent text with more than line breaks in it was fx's notice,
    /// so the text after it starts a new paragraph.
    after_notice: bool = false,
    stop_reason: acp_types.StopReason = .end_turn,
    /// Set when the request ends on a content-filter status. The diagnostic
    /// owns the bounded, terminal-safe text from that status.
    content_filter_diagnostic: ?types.ModelFailureDiagnostic = null,
    /// finalizeTurn saw fx keep this failed turn in its history. A stop after
    /// that, such as a content-filter block, keeps end_turn instead of refusal
    /// (`applyRefusalStopReason`).
    turn_kept: bool = false,
    /// A turn of this request, not a compacted summary, reached the session's
    /// history, so a native resume's taken copy of the stopped turn is no
    /// longer the only one in memory.
    history_committed: bool = false,
    /// Mode captured at prompt dispatch.
    captured_mode: ?[]const u8 = null,
    /// The permission mode of a context that brings its own: a subagent's
    /// admission, or an `fx mcp call` request's. Null for a prompt's own
    /// context, which reads the session's live mode (`permissionMode`), so
    /// a change the client makes during the turn applies at its next tool
    /// step.
    captured_permission_mode: ?PermissionMode = null,
    current_prompt_input: ?*ParsedPromptInput = null,
    observer: ?*observation.Observer = null,
    /// The web host's steering as this turn saw it: open at least once, and
    /// closed by the turn itself at its finalizing boundary. Steering that
    /// was open and that the host closed is the user's cancel; a host that
    /// never opened steering cancels nothing this way.
    saw_host_steering_open: bool = false,
    closed_host_steering: bool = false,
    /// The web core's model stream for this turn (`WebModelStream`).
    web_model_stream: if (host_target.is_wasm) WebModelStream else void = undefined,
    /// The compaction this turn or `/compact` runs, for ACP v1 compaction
    /// updates and completion notices (`tests/tla/acp/AcpCompaction.tla`).
    compaction: ?LiveCompaction = null,
    next_compaction_operation: u64 = 1,
    /// The MCP host a subagent's turn uses, read once with its mode under the
    /// authority lock, since a reload that keeps the subagent running may set
    /// the session's host. Null for a prompt's own context: a reload joins
    /// the prompt first, so it reads the session's.
    captured_mcp_host: ?struct { host: ?*mcp_host.Host } = null,
    /// The model route a subagent's turn reads, copied under the authority
    /// lock when it starts. Null for a prompt's own context, which reads the
    /// session's: a prompt and a switch of the provider never overlap.
    route: ?*ModelRoute = null,
    /// Author of the lead `.report` started by `runReportTurns`, cleared via
    /// `defer` when `processAgentPrompt` returns or once the first `.model`
    /// boundary drains trailing matching `.report` continuations via
    /// `server.takeQueuedReportContinuations`. Leaving trailing reports in the
    /// queue until step 0 consumes them ensures pre-step-0 cancel, error, or
    /// OOM never drops them or emits premature updates/hooks (`RULES.md` D9).
    pending_report_batch_author: ?types.MessageAuthor = null,

    /// What this turn reads of the session's model route.
    fn routeView(self: *const AcpContext, session: *const server.ActiveSessionState) RouteView {
        if (self.route) |route| return .{
            .provider = route.provider,
            .model = route.model,
            .turn_settings = route.turn_settings,
        };
        return .{
            .provider = session.provider,
            .model = session.model,
            .turn_settings = session.turn_settings,
        };
    }

    /// The capability resolver this turn reads: a subagent's own copy, or the server's.
    fn capabilityResolver(self: *AcpContext) *gateway_provider.CapabilityResolver {
        if (self.route) |route| return &route.resolver;
        return &self.state.capability_resolver;
    }

    /// The MCP host this turn's tools and approvals use.
    fn mcpHost(self: *const AcpContext) ?*mcp_host.Host {
        if (comptime host_target.is_wasm) return null;
        if (!self.state.cfg.allowsAcpMcp()) return null;
        if (self.captured_mcp_host) |captured| return captured.host;
        const session = if (self.state.active_session) |*active| active else return null;
        return session.mcp_host;
    }

    /// Frees the turn's tool-call state. It first detaches the turn from its
    /// commands' output, so no output reaches a freed turn, then sends each
    /// call's held character escaped, as a finished call's output would, and
    /// frees the published cards. It also ends the reply's text, whose held
    /// escape no delta can finish now.
    fn deinitPublishedToolCalls(self: *AcpContext) void {
        const io = io_mod.getIo();
        // Before any ACP lock: a forwarded call holds its entry's output lock
        // while it waits for `command_output_mutex`.
        self.state.managed_executions.detachOutputContext(@ptrCast(self));
        {
            self.published_tool_calls_mutex.lockUncancelable(io);
            defer self.published_tool_calls_mutex.unlock(io);
            var cards = self.published_tool_calls.iterator();
            while (cards.next()) |entry| {
                mem_utils.free(self.alloc, entry.key_ptr.*);
                if (entry.value_ptr.action) |action| mem_utils.free(self.alloc, action.target);
            }
            self.published_tool_calls.deinit(self.alloc);
        }
        // Taken only after the card lock is released, so the two never nest.
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        while (self.command_output_tails.pop()) |popped| {
            var tail = popped;
            defer tail.deinit(self.alloc);
            for (&tail.streams.values, &tail.plain.values) |*output, *plain| {
                if (output.pending_len == 0) continue;
                const text = output.finish(self.alloc) catch |err| {
                    debug_trace.logf("acp", "held command output dropped at turn end call_id={s} err={t}", .{ tail.call_id, err });
                    continue;
                };
                defer mem_utils.free(self.alloc, text);
                const shown = plain.strip(self.alloc, text) catch |err| {
                    debug_trace.logf("acp", "held command output dropped at turn end call_id={s} err={t}", .{ tail.call_id, err });
                    continue;
                };
                defer mem_utils.free(self.alloc, shown);
                if (shown.len == 0) continue;
                self.sendToolCallOutputText(tail.call_id, shown) catch |err| {
                    debug_trace.logf("acp", "held command output not sent at turn end call_id={s} err={t}", .{ tail.call_id, err });
                };
            }
        }
        self.command_output_tails.deinit(self.alloc);
        self.reply_text.end(self.alloc, "a reply");
    }

    fn hasPublishedToolCall(self: *AcpContext, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published;
    }

    fn awaitPublishedToolCallLocked(self: *AcpContext, call_id: []const u8) !?[]const u8 {
        while (self.published_tool_calls.getEntry(call_id)) |entry| {
            switch (entry.value_ptr.state) {
                .announcing => {
                    if (comptime std_builtin.is_test) {
                        if (self.on_pending_wait) |hook| hook(self.on_pending_wait_ctx);
                    }
                    self.published_tool_calls_cond.waitUncancelable(io_mod.getIo(), &self.published_tool_calls_mutex);
                },
                .published => return entry.key_ptr.*,
                .failed => return entry.value_ptr.err,
            }
        }
        return null;
    }

    fn sendUpdate(self: *AcpContext, update_json: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeSessionUpdate(&out.writer, self.session_id, update_json);
        try self.state.writer.writeNotification(self.alloc, "session/update", out.writer.buffered());
    }

    fn sendCompactionUpdate(
        self: *AcpContext,
        number: usize,
        nonce: *const acp_types.CompactionNonceBuffer,
        status: acp_types.CompactionStatus,
        error_text: ?[]const u8,
    ) !void {
        var id: acp_types.CompactionIdBuffer = undefined;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeCompactionUpdate(&out.writer, try acp_types.writeLiveCompactionId(&id, number, nonce), status, error_text);
        try self.sendUpdate(out.written());
    }

    fn assistantMessageId(self: *AcpContext) []const u8 {
        return self.messageId(.assistant);
    }

    fn operationalMessageId(self: *AcpContext) []const u8 {
        return self.messageId(.operational);
    }

    fn messageId(self: *AcpContext, kind: AgentMessageKind) []const u8 {
        if (self.message_kind != kind) {
            _ = acp_types.generateMessageId(&self.message_id);
            self.message_kind = kind;
        }
        return &self.message_id;
    }

    /// fx's own text that stays in the conversation, such as why a turn
    /// failed or stopped, starts a line of its own in the agent text. For a
    /// client that shows notices, the line break before it can go out with a
    /// notice, as before the Ultrafast notice, so the agent text's line can
    /// still be open.
    fn sendOwnText(self: *AcpContext, message_id: []const u8, text: []const u8) !void {
        if (text.len > 0 and text[0] != '\n' and self.text_end == .open_line) try self.sendAgentText(message_id, "\n");
        try self.sendAgentText(message_id, text);
    }

    fn sendAgentText(self: *AcpContext, message_id: []const u8, text: []const u8) !void {
        try self.sendAgentTextPart(message_id, text, .text);
    }

    /// fx's notice as agent text, for a client without notices.
    fn sendNoticeAsText(self: *AcpContext, message_id: []const u8, text: []const u8) !void {
        try self.sendAgentTextPart(message_id, text, .notice);
    }

    fn sendAgentTextPart(self: *AcpContext, message_id: []const u8, text: []const u8, part: enum { text, notice }) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        const content = std.mem.trimStart(u8, plain, "\r\n");
        const leading = plain[0 .. plain.len - content.len];
        // Line breaks alone start no paragraph: they only add to how the text
        // ends. fx sets the line breaks around its notice itself, so the
        // notice sits one blank line from the text around it, however the
        // agent loop framed it: a notice drops the line breaks it starts
        // with, ends with at most a blank line, and a part of only line
        // breaks sends no more than the text needs for a blank line.
        const lead = if (content.len == 0)
            ""
        else if (part == .notice)
            self.text_end.paragraphBreak()
        else if (self.after_notice)
            self.text_end.after(leading).paragraphBreak()
        else
            "";
        const body = switch (part) {
            .text => plain,
            .notice => if (content.len == 0)
                plain[0..@min(plain.len, self.text_end.paragraphBreak().len)]
            else
                content[0..keptForBlankLine(content)],
        };
        const chunk = if (lead.len == 0) body else try std.mem.concat(self.alloc, u8, &.{ lead, body });
        defer if (lead.len > 0) self.alloc.free(chunk);
        // A part that sends no chunk has no text, so it leaves the text's
        // end as it was.
        const sent = acp_types.ChunkText.of(chunk) orelse return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeAgentMessageChunk(&out.writer, message_id, sent);
        try self.sendUpdate(out.writer.buffered());
        self.text_end = self.text_end.after(chunk);
        if (content.len > 0) self.after_notice = part == .notice;
    }

    /// A hook's notice as an ACP v1 Session Notice, with the tone as its severity.
    fn sendHookNotice(self: *AcpContext, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) mem_utils.free(self.alloc, plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeNotice(&out.writer, hookNoticeSeverity(tone), plain);
        try self.sendUpdate(out.writer.buffered());
    }

    /// A notice the client shows outside the conversation (ACP v1). Text
    /// that is only whitespace sends nothing.
    fn sendNotice(self: *AcpContext, severity: NoticeSeverity, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) mem_utils.free(self.alloc, plain);
        const title = noticeTitle(plain) orelse return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeNotice(&out.writer, @tagName(severity), title);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendModelRecoveryStatus(
        self: *AcpContext,
        status: types.RouteRecoveryStatus,
    ) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeModelRecoveryInfoUpdate(&out.writer, status);
        try self.sendUpdate(out.writer.buffered());
    }

    fn clearModelRecoveryStatus(self: *AcpContext) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeModelRecoveryInfoUpdate(&out.writer, null);
        try self.sendUpdate(out.writer.buffered());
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
        const detail = if (self.content_filter_diagnostic) |*diagnostic| diagnostic.view() else "";
        const text = if (detail.len == 0) content_filter_refusal_text else detail;
        self.sendOwnText(self.operationalMessageId(), text) catch |err| {
            debug_trace.logf("acp", "content filter refusal text not sent err={t}", .{err});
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
        const session = if (self.state.active_session) |*active| active else return;
        // The session keeps the record as a setting (D46).
        const target = session.sink.toolIdentityTarget();
        session.tool_identities.remember(self.state.alloc, target, name, identity) catch |err| {
            debug_trace.logf("acp", "tool identity not recorded for replay tool={s} err={t}", .{ name, err });
        };
    }

    /// The identity of MCP tool `name`: from the catalog, else from the
    /// session's record of the tools it called, which outlives a tool that
    /// went away, as session/load reads it. Every card and every result of
    /// a call names its tool by this one rule (RULES A1). Lives in `arena`.
    fn knownMcpToolIdentity(self: *AcpContext, arena: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        if (try self.mcpToolIdentity(arena, name)) |identity| return identity;
        const session = if (self.state.active_session) |*active| active else return null;
        return session.tool_identities.lookup(arena, name);
    }

    /// The names of the MCP tool `call` runs (`knownMcpToolIdentity`). Null
    /// for any other call. Lives in `arena`.
    fn executionMcpToolName(self: *AcpContext, arena: Allocator, call: ToolCall) Allocator.Error!?types.McpToolName {
        const target = try toolbox.mcpToolTarget(arena, call.name, call.arguments_json) orelse return null;
        const identity = try self.knownMcpToolIdentity(arena, target) orelse return null;
        return .{ .server = identity.server, .tool = identity.tool };
    }

    /// Records the names of the MCP tool `call` ran once the call ended: a
    /// server starts on its first call, so its list may only be known now,
    /// and a later call of a tool that went away, and session/load, read
    /// them from the session's record. A failure costs only those lines.
    fn rememberRanMcpTool(self: *AcpContext, arena: Allocator, call: ToolCall) void {
        const target = (toolbox.mcpToolTarget(arena, call.name, call.arguments_json) catch return) orelse return;
        const identity = (self.mcpToolIdentity(arena, target) catch return) orelse return;
        self.rememberToolIdentity(target, identity);
    }

    fn sendToolCallPending(self: *AcpContext, arena: Allocator, call: ToolCall) ![]const u8 {
        {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            if (try self.awaitPublishedToolCallLocked(call.id)) |published| return published;
        }
        const registry = self.toolRegistry();
        // A toolbox run shows as the tool it runs.
        const shown = try tool_call_presentation.shownCall(arena, call);
        const mcp_target = try tool_call_presentation.mcpTarget(registry, arena, shown);
        const mcp_identity = if (mcp_target) |target| try self.knownMcpToolIdentity(arena, target) else null;
        if (mcp_identity) |identity| self.rememberToolIdentity(mcp_target.?, identity);
        const presentation = try tool_call_presentation.describeToolCall(registry, arena, shown, mcp_identity);
        const name = acpToolName(shown.name);
        const kind = mapToolKind(name);
        const masked_arguments = try agent_execution_memory.redactToolArgumentsJson(
            arena,
            shown.name,
            shown.arguments_json,
        );
        defer mem_utils.free(arena, masked_arguments);
        const parsed_arguments: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
            std.json.Value,
            arena,
            masked_arguments,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (parsed_arguments) |parsed| mem_utils.deinitParsed(parsed);
        // Arguments that did not read show none, also when the runtime stood
        // `{}` in for them, as `fx ask` shows them (`arguments` is null).
        const raw_input = if (call.argument_integrity != .valid)
            null
        else if (parsed_arguments) |parsed| parsed.value else null;

        // A check for another agent's call says whose it is, so main's screen
        // never shows it as main's own.
        var titled: std.Io.Writer.Allocating = .init(arena);
        defer mem_utils.deinit_writer_allocating(&titled);
        const title = if (subagentCardAgent(call.id)) |agent| blk: {
            titled.writer.print("{s}: {s}", .{ agent, presentation.title }) catch return error.OutOfMemory;
            break :blk titled.writer.buffered();
        } else presentation.title;

        var tool_update_out: std.Io.Writer.Allocating = .init(arena);
        defer mem_utils.deinit_writer_allocating(&tool_update_out);
        acp_types.writeToolCall(&tool_update_out.writer, call.id, name, title, kind, .pending, raw_input, presentation.meta) catch return error.OutOfMemory;
        var session_update_out: std.Io.Writer.Allocating = .init(arena);
        defer mem_utils.deinit_writer_allocating(&session_update_out);
        acp_types.writeSessionUpdate(&session_update_out.writer, self.session_id, tool_update_out.writer.buffered()) catch return error.OutOfMemory;

        var action = try tool_call_presentation.progressAction(arena, shown, mcp_identity, title);
        const card_state: ToolCallCard = if (tool_presentation.isProviderSearchAlias(call.name))
            .awaiting_provider_terminal
        else
            .open;
        const owned_id = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            if (try self.awaitPublishedToolCallLocked(call.id)) |published| return published;
            try self.published_tool_calls.ensureUnusedCapacity(self.alloc, 1);
            const id_copy = try self.alloc.dupe(u8, call.id);
            errdefer mem_utils.free(self.alloc, id_copy);
            if (action) |*item| item.target = try self.alloc.dupe(u8, item.target);
            self.published_tool_calls.putAssumeCapacity(id_copy, .{ .card = card_state, .state = .announcing, .action = action });
            break :blk id_copy;
        };

        if (self.state.writer.writeNotification(self.alloc, "session/update", session_update_out.writer.buffered())) |_| {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            if (self.published_tool_calls.getPtr(owned_id)) |entry| entry.state = .published;
            self.published_tool_calls_cond.broadcast(io_mod.getIo());
            self.published_tool_calls_mutex.unlock(io_mod.getIo());
            return owned_id;
        } else |err| {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            if (self.published_tool_calls.getPtr(owned_id)) |entry| {
                entry.state = .failed;
                entry.err = err;
            }
            self.published_tool_calls_cond.broadcast(io_mod.getIo());
            self.published_tool_calls_mutex.unlock(io_mod.getIo());
            return err;
        }
    }

    fn sendProviderTerminal(
        self: *AcpContext,
        tool_call_id: []const u8,
        outcome: types.ToolOutcome,
        result: ?[]const u8,
    ) !void {
        const card = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            const entry = self.published_tool_calls.get(tool_call_id) orelse return;
            if (entry.state != .published) return;
            break :blk entry.card;
        };
        if (card != .awaiting_provider_terminal) return;
        const status = providerTerminalStatus(outcome.kind) orelse return;

        const detail = if (self.state.cfg.minimalKernel()) result else null;
        switch (status) {
            .completed => try self.sendToolCallCompletedWithCommandResult(tool_call_id, detail orelse "Web search completed", null),
            .failed => try self.sendToolCallErrorWithCommandResult(tool_call_id, detail orelse "Web search failed", null),
            .pending, .in_progress => unreachable,
        }
    }

    fn finalUpdateSent(self: *AcpContext, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published and entry.card == .finished;
    }

    fn markCardFinished(self: *AcpContext, tool_call_id: []const u8) void {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        if (self.published_tool_calls.getPtr(tool_call_id)) |entry| {
            if (entry.state == .published) {
                entry.card = .finished;
                if (entry.action) |action| mem_utils.free(self.alloc, action.target);
                entry.action = null;
            }
        }
    }

    /// Sends a final failed update for every announced card that never got
    /// one. A cancel can stop a step before some of its calls run, and a
    /// failed or paused turn can end with a provider search still announced,
    /// so the turn's end is the last point where the client can learn that.
    fn finishOpenToolCalls(self: *AcpContext, text: []const u8) void {
        var open_ids: std.ArrayList([]const u8) = .empty;
        defer open_ids.deinit(self.alloc);
        {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            var cards = self.published_tool_calls.iterator();
            while (cards.next()) |entry| {
                if (entry.value_ptr.state != .published or entry.value_ptr.card == .finished) continue;
                open_ids.append(self.alloc, entry.key_ptr.*) catch |err| {
                    debug_trace.logf("acp", "tool call card finish list truncated call_id={s} err={t}", .{ entry.key_ptr.*, err });
                    break;
                };
            }
        }
        for (open_ids.items) |call_id| {
            self.sendToolCallFinal(call_id, if (std.mem.eql(u8, text, "Cancelled")) .cancelled else .failed, text, null) catch |err| {
                debug_trace.logf("acp", "tool call card left open call_id={s} err={t}", .{ call_id, err });
            };
        }
    }

    /// Shows a subagent's report on the call that sent its work, after that
    /// call's own result.
    fn sendReportUpdate(self: *AcpContext, tool_call_id: []const u8, text: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .completed, text);
        try self.sendUpdate(out.writer.buffered());
    }

    fn emitReportDelivery(self: *AcpContext, entry: *const server.QueuedReport) void {
        const call = entry.call orelse return;
        if (call.call_id.len == 0) return;
        self.sendReportUpdate(call.call_id, entry.prompt.prompt) catch |err| {
            debug_trace.logf("acp", "report update not sent call_id={s} err={t}", .{ call.call_id, err });
        };
        // A hook client learns how the work ended, as it learned it began.
        if (self.observer) |observer| if (call.outcome) |outcome| observer.emit(.{ .delegation = .{
            .call_id = call.call_id,
            .child_id = call.child_id,
            .work_id = call.work_id,
            .phase = switch (outcome) {
                .completed => .completed,
                .cancelled => .cancelled,
                .failed, .interrupted, .lost => .failed,
            },
        } });
    }

    fn sendToolCallProgressText(self: *AcpContext, tool_call_id: []const u8, text: ?[]const u8) !void {
        const plain = if (text) |value| try stripAnsiAlloc(self.alloc, value) else null;
        defer if (plain) |value| if (text) |original| {
            if (value.ptr != original.ptr) mem_utils.free(self.alloc, value);
        };
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .in_progress, plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendCommandStatus(self: *AcpContext, tool_call_id: []const u8, text: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeToolCallStatusMeta(&out.writer, tool_call_id, text);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendToolCallOutputText(self: *AcpContext, tool_call_id: []const u8, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try acp_types.writeToolCallContentUpdate(&out.writer, tool_call_id, plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendWebSearchProgress(self: *AcpContext, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try writeWebSearchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendWebFetchProgress(self: *AcpContext, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        try writeWebFetchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }

    /// Sends one chunk of a command's output as content, holding back a
    /// character or an escape the chunk cuts off. Runs on the command's
    /// worker thread.
    /// No status: a yielded `run` can print after its card completed, and a status would reopen it.
    fn sendCommandOutput(self: *AcpContext, call_id: []const u8, stream: command_output_content.Stream, chunk: []const u8) !void {
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const held = self.commandOutputTailIndex(call_id);
        if (held == null and std.unicode.utf8ValidateSlice(chunk) and std.mem.findScalar(u8, chunk, 0x1b) == null) {
            return self.sendToolCallOutputText(call_id, chunk);
        }
        const index = held orelse index: {
            const owned_id = try self.alloc.dupe(u8, call_id);
            errdefer mem_utils.free(self.alloc, owned_id);
            try self.command_output_tails.append(self.alloc, .{ .call_id = owned_id });
            break :index self.command_output_tails.items.len - 1;
        };
        const tail = &self.command_output_tails.items[index];
        const text = try tail.streams.getPtr(stream).append(self.alloc, chunk);
        defer self.alloc.free(text);
        const plain = try tail.plain.getPtr(stream).strip(self.alloc, text);
        defer self.alloc.free(plain);
        if (!tail.held()) {
            var done = self.command_output_tails.swapRemove(index);
            done.deinit(self.alloc);
        }
        if (plain.len > 0) try self.sendToolCallOutputText(call_id, plain);
    }

    /// Sends what a call's command output held back, escaped, once its
    /// output ends or its card gets its final update. A yielded command that
    /// still runs keeps its held character: its next bytes complete it, and
    /// `deinitPublishedToolCalls` sends what is left at the turn's end.
    fn finishCommandOutput(self: *AcpContext, call_id: []const u8) !void {
        if (self.state.managed_executions.commandRunningForOutputContext(@ptrCast(self), call_id)) return;
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const index = self.commandOutputTailIndex(call_id) orelse return;
        var tail = self.command_output_tails.swapRemove(index);
        defer tail.deinit(self.alloc);
        for (&tail.streams.values, &tail.plain.values) |*output, *plain| {
            if (output.pending_len == 0) continue;
            const text = try output.finish(self.alloc);
            defer mem_utils.free(self.alloc, text);
            const shown = try plain.strip(self.alloc, text);
            defer mem_utils.free(self.alloc, shown);
            if (shown.len > 0) try self.sendToolCallOutputText(call_id, shown);
        }
    }

    /// Caller holds `command_output_mutex`.
    fn commandOutputTailIndex(self: *const AcpContext, call_id: []const u8) ?usize {
        for (self.command_output_tails.items, 0..) |tail, index| {
            if (std.mem.eql(u8, tail.call_id, call_id)) return index;
        }
        return null;
    }

    fn sendToolCallCompletedWithCommandResult(self: *AcpContext, tool_call_id: []const u8, result_text: ?[]const u8, command_result_json: ?[]const u8) !void {
        try self.sendToolCallFinal(tool_call_id, .completed, result_text, command_result_json);
    }

    fn sendToolCallError(self: *AcpContext, tool_call_id: []const u8, err_text: []const u8) !void {
        try self.sendToolCallErrorWithCommandResult(tool_call_id, err_text, null);
    }

    fn sendToolCallErrorWithCommandResult(self: *AcpContext, tool_call_id: []const u8, err_text: []const u8, command_result_json: ?[]const u8) !void {
        try self.sendToolCallFinal(tool_call_id, .failed, err_text, command_result_json);
    }

    /// A finished call's final update, with what the tool update contract
    /// shows of its output (`tool_call_presentation.toolUpdateContentText`).
    fn sendToolCallOutcome(self: *AcpContext, tool_call_id: []const u8, failed: bool, output: []const u8, command_result_json: ?[]const u8) !void {
        const shown = try tool_call_presentation.toolUpdateContentText(self.alloc, failed, output);
        defer mem_utils.free(self.alloc, shown);
        try self.sendToolCallFinal(tool_call_id, if (failed) .failed else .completed, shown, command_result_json);
    }

    fn finalToolTitle(self: *AcpContext, id: []const u8, end: tool_call_presentation.End) Allocator.Error!?[]u8 {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const card = self.published_tool_calls.get(id) orelse return null;
        const action = card.action orelse return null;
        return try tool_call_presentation.finalTitle(self.alloc, action, end);
    }

    /// A call's final update. Its text is the tool's whole output, which a
    /// client often shows in place of the output it streamed, so it loses
    /// its escapes as the streamed output does (`stripAnsiAlloc`).
    fn sendToolCallFinal(self: *AcpContext, tool_call_id: []const u8, end: tool_call_presentation.End, text: ?[]const u8, command_result_json: ?[]const u8) !void {
        try self.finishCommandOutput(tool_call_id);
        const plain = if (text) |value| try stripAnsiAlloc(self.alloc, value) else null;
        defer if (plain) |value| if (value.ptr != text.?.ptr) mem_utils.free(self.alloc, value);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinit_writer_allocating(&out);
        const title = try self.finalToolTitle(tool_call_id, end);
        defer if (title) |value| mem_utils.free(self.alloc, value);
        const status: acp_types.ToolCallStatus = if (end == .completed) .completed else .failed;
        try acp_types.writeTitledToolCallUpdate(&out.writer, tool_call_id, status, plain, command_result_json, title);
        try self.sendUpdate(out.writer.buffered());
        self.markCardFinished(tool_call_id);
    }

    /// The permission mode this context's actions run under now: its own
    /// when it brings one, else the session's live mode. A session that is no
    /// longer active gets ask. Takes `subagent_authority_mutex`, so a caller
    /// that holds it reads `captured_permission_mode orelse
    /// session.permission_mode` itself, as `toolContext` does.
    fn permissionMode(self: *const AcpContext) PermissionMode {
        return self.captured_permission_mode orelse server.livePermissionMode(self.state, self.session_id) orelse .ask;
    }

    /// Copies the route this turn sends as `alloc`'s, in one step under the
    /// lock a refresh holds while it replaces the server's credential.
    fn toolSignIn(self: *AcpContext, alloc: Allocator) !ToolSignIn {
        self.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.state.subagent_authority_mutex.unlock(io_mod.getIo());
        return self.toolSignInLocked(alloc);
    }

    /// The same copy with `subagent_authority_mutex` already held. A turn with
    /// a route copies the route it owns; every other turn copies the session's
    /// sign-in the way `TurnSignIn.captureLocked` does.
    fn toolSignInLocked(self: *AcpContext, alloc: Allocator) !ToolSignIn {
        const session = if (self.state.active_session) |*active| active else unreachable;
        if (self.route) |route| {
            const api_key = try alloc.dupe(u8, route.api_key);
            errdefer secret.zeroAndFree(alloc, api_key);
            const account_id = if (route.account_id) |value| try alloc.dupe(u8, value) else null;
            errdefer if (account_id) |value| mem_utils.free(alloc, value);
            const gateway_team = if (route.gateway_team) |value| try alloc.dupe(u8, value) else null;
            return .{
                .api_key = api_key,
                .credential_source = route.credential_source,
                .account_id = account_id,
                .gateway_team = gateway_team,
            };
        }
        const captured = try TurnSignIn.captureLocked(alloc, self.state, session);
        return .{
            .api_key = captured.api_key,
            .credential_source = captured.credential_source,
            .account_id = captured.account_id,
            .gateway_team = captured.gateway_team,
        };
    }

    /// The tool context a call uses, whose sign-in belongs to `alloc`.
    ///
    /// The shared web search runtime is configured inside the same locked
    /// section, because a refresh publishes and re-points it under
    /// `subagent_authority_mutex` (`server.publishRefreshedCredential`): a
    /// configure after the unlock would overwrite that newer key with this
    /// older copy.
    fn toolContext(self: *AcpContext, alloc: Allocator) !tool_runtime.Context {
        self.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.state.subagent_authority_mutex.unlock(io_mod.getIo());
        const sign_in = try self.toolSignInLocked(alloc);
        const session = if (self.state.active_session) |*active| active else unreachable;
        const grants_copy = try types.dupePermissionGrantSlice(alloc, session.session_grants);
        const route = self.routeView(session);
        const provider_capabilities = self.state.cfg.provider_set.select(route.provider).capabilities;
        // The runtime copies what it is configured with, so a lease, an
        // adoption or a switch of the model can free the slices afterwards
        // (`src/core/tooling/web_search_runtime.zig` "web search keeps its own
        // copy of what it is configured with").
        if (provider_capabilities.fx_search and self.route == null) {
            self.state.web_search_runtime.configure(.{
                .api_key = sign_in.api_key,
                .credential_source = sign_in.credential_source,
                .gateway_team = sign_in.gateway_team,
                .worker_model = route.model,
                .gateway_retry_count = self.state.cfg.gateway_retry_count,
                .gateway_chat_url = self.state.cfg.gateway_chat_url,
            });
        }
        return self.toolContextWithSignIn(sign_in, grants_copy);
    }

    /// The tool context a call uses, with a sign-in and grants slice the
    /// caller already owns: a subagent's turn passes its own route copy and an
    /// empty grants slice (overwritten by `admission.grants` in
    /// `subagent_agent_adapter.run`), which lives as long as the run and is
    /// zeroed when it ends (`ModelRoute.deinit`).
    noinline fn toolContextWithSignIn(
        self: *AcpContext,
        sign_in: ToolSignIn,
        permission_grants: []const PermissionGrant,
    ) tool_runtime.Context {
        const session = if (self.state.active_session) |*active| active else unreachable;
        const route = self.routeView(session);
        const provider_capabilities = self.state.cfg.provider_set.select(route.provider).capabilities;
        var tc: tool_runtime.Context = .{
            .observer = self.observer,
            .workspace_root = self.state.workspace_root,
            .sandbox_policy = if (comptime !host_target.is_wasm) self.state.sandbox_policy else null,
            .access_scope = self.state.workspace_access.scope(self.state.workspace_root),
            .ignored_list_entries = self.state.cfg.ignored_list_entries,
            .max_list_entries = self.state.cfg.max_list_entries,
            .max_read_file_lines = self.state.cfg.max_read_file_lines,
            .max_read_file_line_len = self.state.cfg.max_read_file_line_len,
            .max_command_output_bytes = self.state.cfg.max_command_output_bytes,
            .agent_settings = route.turn_settings,
            .api_key = sign_in.api_key,
            .agent_stream_provider = server.streamProviderFor(self.state, route.provider),
            .credential_source = sign_in.credential_source,
            .account_id = sign_in.account_id,
            .provider = route.provider,
            .provider_capabilities = provider_capabilities,
            .oauth_transport = self.state.cfg.gateway_provider.oauth_transport,
            .secret_store = self.state.cfg.secret_store,
            .gateway_team = sign_in.gateway_team,
            .model = route.model,
            .gateway_retry_count = self.state.cfg.gateway_retry_count,
            .gateway_chat_url = self.state.cfg.gateway_chat_url,
            .agent_step_limit = session.agent_step_limit,
            .permission_mode = self.captured_permission_mode orelse session.permission_mode,
            .permission_grants = permission_grants,
            .permission_rules = session.permission_rules,
            .tool_registry = self.toolRegistry(),
            .host_tool_provider = hostToolProvider(self.state),
            .permission_reviewer_provider = self.state.cfg.provider_set.select(route.provider).permission_reviewer,
            .subagent_host = self.state.subagent_host,
            .subagent_caller_id = session.session_id,
            .user_turn_id = self.user_turn_id,
            .worker = &self.state.worker,
            .permission_prompter = if (self.state.initialized) .{
                .observer = self.observer,
                .cancel_flag = &session.cancel_flag,
                .context = @ptrCast(self),
                .request_fn = requestAcpPermission,
                .retain_grant_fn = retainAcpGrant,
                .person_answers = true,
            } else null,
            .cancel_flag = &session.cancel_flag,
            .session = &session.session_rt,
            .session_allocator = self.alloc,
            .skills_dir = if (!self.state.cfg.minimalKernel()) self.state.skills.dir else "",
            .context_limits = self.state.context_limits,
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .mcp_progress = .{ .context = @ptrCast(self), .show_fn = onMcpProgress },
            .command_status = if (comptime experiment_build.included) .{ .context = @ptrCast(self), .show_fn = onCommandStatus } else null,
            .session_child_capability = sessionChildCapability(session),
            .terminal_client = &self.state.terminal_client,
            .managed_executions = &self.state.managed_executions,
            .ephemeral_command_replay = self.state.managed_executions.replayStore(),
            .web_fetch_runtime = &self.state.web_fetch_runtime,
            .web_fetch_artifact_store = session.session_rt.webFetchArtifactStore(),
            .web_fetch_artifact_error = session.session_rt.webFetchArtifactError(),
            .web_search_runtime_ready = false,
            .web_search_backend = if (provider_capabilities.fx_search) self.state.web_search_runtime.dispatchBackend() else null,
            .model_capability_resolver = .{
                .ctx = @ptrCast(self),
                .resolve_fn = resolveModelCapabilities,
            },
            .model_override_resolver = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveModelOverride,
            },
            .interactive = false,
            .lifecycle_scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
            .agent_trace = .{ .kind = .main },
        };
        if (comptime !host_target.is_wasm) {
            if (self.mcpHost()) |h| h.catalog.wire(&tc);
        }
        // Main's own calls: a subagent's run lends its commands its own
        // agent (`subagent_agent_adapter`), and a bridge request's context,
        // which has a route of its own, starts no command.
        if (self.route == null and mcpCallServes(self.state)) tc.mcp_call_agent = mcpCallAgent(self.state);
        return tc;
    }

    fn modelVisibleProjectContext(self: *const AcpContext) []const u8 {
        if (!self.state.context_enabled) return "";
        return self.state.context_snapshot.modelVisibleBytes();
    }

    fn toolRegistry(self: *const AcpContext) tool_dispatch.Registry {
        return activeToolSet(self.state).registry;
    }
};

fn activeToolSet(state: *const server.ServerState) tool_set_contract.ToolSet {
    return tool_call_presentation.activeToolSet(state);
}

/// Runs again, through the host, the calls of a resumed turn the host asked
/// to run again, as the turn's tools run.
const ResumeRerun = struct {
    ctx: *AcpContext,
    cancel_flag: *std.atomic.Value(bool),
    max_result_bytes: usize,
    call_ids: []const []const u8,

    pub fn rerun(self: ResumeRerun, call: types.ToolCall) bool {
        if (call.argument_integrity != .valid or call.executionProvenance() != .fx_local) return false;
        for (self.call_ids) |id| {
            if (!std.mem.eql(u8, id, call.id)) continue;
            const tool = self.ctx.toolRegistry().lookup(call.name) orelse return false;
            if (tool.executor_kind != .host or tool.provider_executed) return false;
            // Fail closed on allocation failure while checking arguments so the
            // call keeps its unfinished answer instead of running unvalidated.
            const integrity = types.ToolArgumentIntegrity.classifyFunctionInput(self.ctx.alloc, call.arguments_json) catch return false;
            return integrity == .valid;
        }
        return false;
    }

    /// Null when the turn is cancelled or handed off, or no host can run it.
    /// The client sees the call start and end as it would the first time.
    pub fn run(self: ResumeRerun, alloc: Allocator, call: types.ToolCall) !?tool_dispatch.ToolResult {
        const provider = hostToolProvider(self.ctx.state) orelse return null;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena_ref(&arena_state);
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
        if (self.ctx.observer) |observer| observer.emit(.{ .tool_end = .{
            .call = call,
            .status = if (failed) "failure" else "success",
            .output = text,
        } });
        self.ctx.sendToolCallOutcome(acp_id, failed, text, null) catch |err| {
            debug_trace.logf("session", "event=libfx_resume_rerun_result_unpublished call={s} err={t}", .{ call.id, err });
        };
        return outcome;
    }
};

fn hostToolProvider(state: *server.ServerState) ?tool_dispatch.HostToolProvider {
    if (state.host_tools.tools.len == 0) return null;
    return .{
        .context = @ptrCast(state),
        .call_fn = callHostToolWithSchemaTypes,
    };
}

/// Calls a host tool on this backend with `hostToolArguments`, so both
/// backends send the same input.
fn callHostToolWithSchemaTypes(
    raw_state: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state: *server.ServerState = @ptrCast(@alignCast(raw_state));
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const sent = try hostToolArguments(arena_state.allocator(), state.host_tools.dynamic_tools, name, arguments_json);
    if (comptime host_target.is_wasm) {
        const result = js_host_tools.provider().call(alloc, name, call_id, sent, max_result_bytes, cancel_flag);
        // The web core reads no ACP message while a host tool runs, so it
        // learns of a user cancel when the call comes back cancelled: the
        // cancel's journal mark goes now, before the turn's end.
        if (result) |_| {} else |err| {
            if (err == error.Cancelled and js_host_steering.state() == .closed) hearHostUserCancel(state);
        }
        return result;
    }
    return callHostTool(raw_state, alloc, name, call_id, sent, max_result_bytes, cancel_flag);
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
    if (debug_trace.isScopeEnabled("acp")) {
        for (repaired.fields) |field| {
            debug_trace.logf("acp", "host tool argument sent as its schema's type tool={s} field={s} type={t}", .{ name, field.name, field.json_type });
        }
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
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, failEveryFrame);

    const result = try callHostTool(&state, alloc, "todo", "call_1", "{}", 1024, null);
    try std.testing.expectEqualStrings("Host tool request failed", result.failure);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "an ACP server's end collects the fx mcp call bridge's stop, so no task of the bridge's is left" {
    if (comptime !mcp_call_bridge.supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var state = try initTestAcpState(arena_state.allocator(), "/tmp/workspace", .ask);
    // The open session's command still runs after its shell call returned, as
    // a background terminal's does, so the session's end at the server's end
    // ends the bridge's last registration (`endMcpCallAgent`).
    const registration = try mcp_call_bridge.registerForBuild(true, mcpCallAgent(&state), null, "", .{});
    mcp_call_bridge.unfollow(registration);

    state.deinit();
    const left = mcp_call_bridge.closerLeftForTest();
    // Collects what a failing end left, so the next test starts clean.
    _ = mcp_call_bridge.leaveStopForExit(io_mod.awakeMilliTimestamp() + 5_000);
    try std.testing.expect(!left);
}

/// Stands in for a client that answers a host tool request and sends
/// `session/cancel` before the prompt thread wakes, in the order it names.
const AnswerAndCancel = struct {
    state: *server.ServerState,
    answers_first: bool,

    fn onFrame(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        if (std.mem.find(u8, bytes, "libfx/tool_call") == null) return;
        const self: *AnswerAndCancel = @ptrCast(@alignCast(raw.?));
        const id = self.state.next_outbound_request_id - 1;
        if (self.answers_first) {
            self.answer(id);
            self.cancel(id);
        } else {
            self.cancel(id);
            self.answer(id);
        }
    }

    /// The reader thread stores the answer only for a request nobody answered or cancelled.
    fn answer(self: *AnswerAndCancel, id: u64) void {
        const state = self.state;
        state.outbound_mutex.lockUncancelable(io_mod.getIo());
        defer state.outbound_mutex.unlock(io_mod.getIo());
        const pending = state.pending_outbound.getPtr(id) orelse return;
        if (pending.response != null) return;
        pending.response = .{ .result_json = state.alloc.dupe(u8, "{\"content\":\"host ok\"}") catch return };
        state.outbound_cond.broadcast(io_mod.getIo());
    }

    /// What `handleCancel` does: it sets the flags and marks each request nobody answered. The test marks the
    /// request here, without the `$/cancel_request` frame, because this runs inside the writer.
    fn cancel(self: *AnswerAndCancel, id: u64) void {
        const state = self.state;
        const session = &state.active_session.?;
        session.turn_cancel.store(true, .seq_cst);
        session.cancel_flag.store(true, .seq_cst);
        state.outbound_mutex.lockUncancelable(io_mod.getIo());
        defer state.outbound_mutex.unlock(io_mod.getIo());
        const pending = state.pending_outbound.getPtr(id) orelse return;
        if (pending.response != null) return;
        pending.response = .{ .cancelled = true };
        state.outbound_cond.broadcast(io_mod.getIo());
    }
};

test "a host tool answer that came before the cancel is kept, and one that came after is dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const flag = &state.active_session.?.cancel_flag;

    var answered_first = AnswerAndCancel{ .state = &state, .answers_first = true };
    state.writer = jsonrpc.Writer.initCallback(&answered_first, AnswerAndCancel.onFrame);
    const kept = try callHostTool(&state, alloc, "lookup", "call_1", "{}", 1024, flag);
    try std.testing.expectEqualStrings("host ok", kept.success);

    flag.store(false, .seq_cst);
    state.active_session.?.turn_cancel.store(false, .seq_cst);
    var cancelled_first = AnswerAndCancel{ .state = &state, .answers_first = false };
    state.writer = jsonrpc.Writer.initCallback(&cancelled_first, AnswerAndCancel.onFrame);
    try std.testing.expectError(error.Cancelled, callHostTool(&state, alloc, "lookup", "call_2", "{}", 1024, flag));
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

/// Answers a host tool request with `result_json`. When `once` is set, it arms
/// the allocator first, so the next allocation fails: the parse of the answer.
const AnswerHostToolResult = struct {
    state: *server.ServerState,
    result_json: []const u8,
    once: ?*testing_allocator.OneShotFailure = null,

    fn onFrame(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        if (std.mem.find(u8, bytes, "libfx/tool_call") == null) return;
        const self: *AnswerHostToolResult = @ptrCast(@alignCast(raw.?));
        if (self.once) |once| once.fail_index = once.index;
        const state = self.state;
        const io = io_mod.getIo();
        state.outbound_mutex.lockUncancelable(io);
        defer state.outbound_mutex.unlock(io);
        const pending = state.pending_outbound.getPtr(state.next_outbound_request_id - 1) orelse return;
        pending.response = .{ .result_json = try state.alloc.dupe(u8, self.result_json) };
        state.outbound_cond.broadcast(io);
    }
};

test "a host tool result whose parse runs out of memory returns OutOfMemory, and bad JSON stays an invalid result" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var answer: AnswerHostToolResult = .{ .state = &state, .result_json = "{\"content\":\"host ok\"}", .once = &once };
    state.writer = jsonrpc.Writer.initCallback(&answer, AnswerHostToolResult.onFrame);
    try std.testing.expectError(error.OutOfMemory, callHostTool(&state, once.allocator(), "lookup", "call_1", "{}", 1024, null));
    try std.testing.expect(once.induced);

    var bad = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer bad.deinit();
    var bad_answer: AnswerHostToolResult = .{ .state = &bad, .result_json = "{" };
    bad.writer = jsonrpc.Writer.initCallback(&bad_answer, AnswerHostToolResult.onFrame);
    const result = try callHostTool(&bad, alloc, "lookup", "call_2", "{}", 1024, null);
    switch (result) {
        .failure => |text| try std.testing.expectEqualStrings("Host tool returned an invalid result", text),
        else => return error.TestUnexpectedResult,
    }
}

test "a permission request whose write fails leaves nothing in the outbound registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, failPermissionRequestFrame);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();

    const call: ToolCall = .{ .id = "call_1", .name = "shell", .arguments_json = "{}" };
    try std.testing.expectError(
        error.BrokenPipe,
        requestAcpPermission(&ctx, alloc, .{ .label = "run a command" }, call, null, null),
    );
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "a journal flush whose write fails leaves nothing in the outbound registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, failEveryFrame);

    try std.testing.expectError(error.JournalFlushFailed, flushJournal(&state, alloc, "session_1"));
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

test "a journal flush succeeds during a steering interrupt and cancels on turn cancel" {
    const AnswerFlush = struct {
        state: *server.ServerState,
        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            if (std.mem.find(u8, frame, "libfx/journal_flush") == null) return;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const id = self.state.next_outbound_request_id - 1;
            self.state.outbound_mutex.lockUncancelable(io_mod.getIo());
            defer self.state.outbound_mutex.unlock(io_mod.getIo());
            self.state.pending_outbound.getPtr(id).?.response = .{ .result_json = try self.state.alloc.dupe(u8, "{}") };
            self.state.outbound_cond.broadcast(io_mod.getIo());
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var responder = AnswerFlush{ .state = &state };
    state.writer = jsonrpc.Writer.initCallback(&responder, AnswerFlush.write);
    const session = &state.active_session.?;
    session.steering.open(alloc);
    defer session.steering.deinit(alloc);
    _ = session.steering.noteToolsPhaseEnded(1, &session.cancel_flag);
    try session.steering.enqueueInput(alloc, "steer", "s1");
    try std.testing.expect(session.steering.claimInterrupt(&session.cancel_flag));

    try flushJournal(&state, alloc, "session_1");
    session.turn_cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, flushJournal(&state, alloc, "session_1"));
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

fn callHostTool(
    raw_state: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state: *server.ServerState = @ptrCast(@alignCast(raw_state));
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    if (server.outboundClosedOrCancelled(state)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(state, .host_tool) catch
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") }) orelse
        return if (server.outboundClosedOrCancelled(state))
            error.Cancelled
        else
            .{ .failure = try alloc.dupe(u8, "Host tool request limit reached") };
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .host_tool)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
    };

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&params);
    params.writer.writeAll("{\"sessionId\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(
        if (state.active_session) |*session| session.session_id else "",
        &params.writer,
    ) catch return error.OutOfMemory;
    params.writer.writeAll(",\"name\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(name, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"toolCallId\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(call_id, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"input\":") catch return error.OutOfMemory;
    params.writer.writeAll(arguments_json) catch return error.OutOfMemory;
    params.writer.writeByte('}') catch return error.OutOfMemory;
    state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id) },
        "libfx/tool_call",
        params.written(),
    ) catch {
        // The client never got the request, so no answer comes. Forget it
        // here: the errdefer above runs only on an error return, and a
        // leftover entry would keep one of the outbound slots for good.
        server.discardOutboundRequest(state, outbound_id);
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") };
    };

    var response = server.awaitOutboundResponse(state, outbound_id, .host_tool) orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") };
    awaiting = false;
    defer response.deinit(state.alloc);
    // A cancel marks only the requests nobody answered, so an answer that
    // came first is kept even when the flag is already set.
    if (response.cancelled) {
        if (state.active_session) |*session| session.turn_cancel.store(true, .seq_cst);
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (response.error_json != null) {
        return .{ .failure = try alloc.dupe(u8, "Host tool failed") };
    }
    const raw = response.result_json orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool returned no result") };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") },
    };
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) {
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    }
    const content = parsed.value.object.get("content") orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    if (content == .string) {
        if (parsed.value.object.get("contentType")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "rich")) {
                const failed = if (parsed.value.object.get("isError")) |value| value == .bool and value.bool else false;
                return @import("../core/tooling/tool_content.zig").parseRichResult(alloc, content.string, @min(state.turn_settings.max_tool_result_bytes, max_result_bytes), failed);
            }
        }
    }
    if (content != .string or content.string.len > @min(state.turn_settings.max_tool_result_bytes, max_result_bytes)) {
        return .{ .failure = try alloc.dupe(u8, "Host tool result exceeded the configured limit") };
    }
    const owned = try alloc.dupe(u8, content.string);
    const is_error = if (parsed.value.object.get("isError")) |value|
        value == .bool and value.bool
    else
        false;
    return if (is_error) .{ .failure = owned } else .{ .success = owned };
}

/// Whether main's questions reach this client: it shows forms, and this fx
/// can ask it for one. The tool list offers fx's question tool by this, and
/// each call asks through `AcpQuestionAsker` by it.
fn questionsReachClient(state: *const server.ServerState) bool {
    if (comptime host_target.is_wasm) return false;
    return state.cfg.allowsAcpMcp() and state.client_elicitation.supports(.form);
}

/// Puts ask_user_question's questions to the ACP client as one form of fx's
/// own (`elicitation/create`), as fx asks for remote setup, and reads the
/// client's reply as the answers.
const AcpQuestionAsker = struct {
    responder: *AcpElicitationResponderContext,

    fn ask(raw: ?*anyopaque, alloc: Allocator, entries: []const types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *AcpQuestionAsker = @ptrCast(@alignCast(raw.?));
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer mem_utils.deinit_arena_ref(&arena_state);
        const arena = arena_state.allocator();
        const requests = try question_form.requestsJson(arena, entries);
        const cancel_flag = self.responder.operation_cancel_flag;
        const deadline_ms = acpAwakeMillis() +| questionLimitMs();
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
            .deadline_ms = deadline_ms,
            .lifecycle_cancel_flag = cancel_flag,
        };
        const reply = respondToAcpMcpInput(@ptrCast(self.responder), arena, origin, .{ .input_requests_json = requests }) catch |err| {
            const turn_cancelled = if (cancel_flag) |flag| flag.load(.acquire) else false;
            return unanswered(err, turn_cancelled, acpAwakeMillis() >= deadline_ms);
        };
        return switch (try question_form.readReply(alloc, entries, reply)) {
            .answered => |answers| answers,
            .dismissed => null,
        };
    }

    /// What a form that got no answer means for the question: null when the
    /// question is dismissed, else the error the tool reports.
    fn unanswered(err: anyerror, turn_cancelled: bool, past_deadline: bool) anyerror!?[][]u8 {
        switch (err) {
            // A cancelled turn reads as a dismissed question, as Esc on the
            // terminal's box; the wait's end with no cancel is its deadline.
            error.Cancelled => {
                if (turn_cancelled) return null;
                if (past_deadline) return error.QuestionTimedOut;
                return err;
            },
            error.McpInputTimedOut => return error.QuestionTimedOut,
            // A form past a size limit of the form path is too long, the
            // answer `question_form.requestsJson` gives before it is sent.
            error.MetadataLimitExceeded, error.LimitExceeded => return error.QuestionsTooLong,
            else => return err,
        }
    }
};

test "an ACP question form that got no answer reads as dismissed, timed out, too long, or its own error" {
    const unanswered = AcpQuestionAsker.unanswered;
    try std.testing.expectEqual(@as(?[][]u8, null), try unanswered(error.Cancelled, true, true));
    try std.testing.expectError(error.QuestionTimedOut, unanswered(error.Cancelled, false, true));
    try std.testing.expectError(error.Cancelled, unanswered(error.Cancelled, false, false));
    // An answer that came after the deadline is a timeout too.
    try std.testing.expectError(error.QuestionTimedOut, unanswered(error.McpInputTimedOut, false, true));
    // A form past a size limit of the form path.
    try std.testing.expectError(error.QuestionsTooLong, unanswered(error.MetadataLimitExceeded, false, false));
    try std.testing.expectError(error.QuestionsTooLong, unanswered(error.LimitExceeded, false, false));
    try std.testing.expectError(error.McpInputRequired, unanswered(error.McpInputRequired, false, false));
}

/// How long a question waits for the client's reply.
/// `FX_TEST_QUESTION_LIMIT_MS` shortens it (down to 100 ms) for E2E tests.
fn questionLimitMs() i64 {
    const text = io_mod.getenv("FX_TEST_QUESTION_LIMIT_MS") orelse return question_form.answer_limit_ms;
    const ms = std.fmt.parseInt(i64, text, 10) catch return question_form.answer_limit_ms;
    return if (ms < 100) question_form.answer_limit_ms else ms;
}

const AcpElicitationResponderContext = struct {
    const AcceptedLegacyUrl = struct {
        acp_id: []u8,

        fn deinit(self: *AcceptedLegacyUrl, alloc: Allocator) void {
            mem_utils.free(alloc, self.acp_id);
            self.* = undefined;
        }
    };

    acp: *AcpContext,
    tool_call_id: []const u8,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
    accepted_url_ids: std.ArrayList([]u8) = .empty,
    accepted_legacy_urls: std.ArrayList(AcceptedLegacyUrl) = .empty,

    fn deinit(self: *AcpElicitationResponderContext) void {
        for (self.accepted_url_ids.items) |id| mem_utils.free(self.acp.state.alloc, id);
        self.accepted_url_ids.deinit(self.acp.state.alloc);
        for (self.accepted_legacy_urls.items) |*accepted| {
            server.removeLegacyUrl(self.acp.state, accepted.acp_id);
            accepted.deinit(self.acp.state.alloc);
        }
        self.accepted_legacy_urls.deinit(self.acp.state.alloc);
        self.* = undefined;
    }

    fn responder(self: *AcpElicitationResponderContext) ?tool_mcp_runtime.InputResponder {
        if (!self.acp.state.cfg.allowsAcpMcp()) return null;
        const capabilities = self.acp.state.client_elicitation;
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

/// Removes ANSI escape sequences so ACP clients receive Markdown-compatible
/// text. OSC-8 hyperlinks become Markdown links so their targets survive the
/// conversion; a link whose address fx's own Markdown would not link
/// (`text_utils.isLinkAddressText`), such as one with a control byte, keeps
/// only its text. Returns the original slice when no escape byte is present;
/// callers free the result only when it differs from the input.
pub fn stripAnsiAlloc(alloc: Allocator, text: []const u8) ![]const u8 {
    return (try stripAnsiWith(alloc, text, .{ .bracket = .at_opener })).text;
}

/// What `stripAnsiPrefixAlloc` keeps of a text, and whether it left text out.
pub const StrippedPrefix = struct { text: []const u8, cut: bool };

/// `stripAnsiAlloc`, kept to its first `max_bytes` bytes, the Markdown of its
/// links included, and cut before a character that would pass them. The
/// escapes come out before the cut, so the cut never splits one, and a link
/// the cut leaves open closes with its target, so text that fx puts after the
/// result, such as a cut marker, is never read as part of an escape or a
/// link. A link shows nothing until its first character, so a cut there
/// leaves no empty `[]`. A link whose Markdown would not fit in the bytes
/// left, with an address that can be longer than all of them, shows only its
/// text: a preview shows what was printed. `cut` is true when shown text was
/// left out; escapes and addresses left out are not counted. Returns a prefix
/// of `text` when it holds no escape byte; callers free the result only when
/// it does not start where `text` does.
pub fn stripAnsiPrefixAlloc(alloc: Allocator, text: []const u8, max_bytes: usize) !StrippedPrefix {
    return stripAnsiWith(alloc, text, .{ .bracket = .at_text, .max_bytes = max_bytes });
}

fn stripAnsiWith(alloc: Allocator, text: []const u8, options: StripOptions) !StrippedPrefix {
    if (std.mem.findScalar(u8, text, 0x1b) == null) {
        const prefix = text_utils.utf8PrefixByBytes(text, options.max_bytes);
        return .{ .text = prefix, .cut = prefix.len < text.len };
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var link: ?OpenLink = null;
    const cut = try stripAnsiInto(alloc, &out, text, &link, options);
    // A link left open by the end of the text or the cut still closes with
    // its target so the emitted Markdown stays balanced.
    if (link) |open| {
        if (open.shown) try appendMarkdownLinkClose(alloc, &out, open.uri);
    }
    return .{ .text = try out.toOwnedSlice(alloc), .cut = cut };
}

/// A link that text left open, so the text after it is the link's.
const OpenLink = struct {
    /// Borrowed.
    uri: []const u8,
    /// Whether the output holds the link's `[`.
    shown: bool,
    /// Whether the link shows only its text, because its Markdown did not
    /// fit in the bytes left.
    plain: bool = false,
};

/// How `stripAnsiInto` shows a text.
const StripOptions = struct {
    /// Where a link's `[` goes: at its opener, or before its first
    /// character, so that a link with no text shows nothing.
    bracket: enum { at_opener, at_text },
    /// The most bytes to write, the Markdown of links included, cut before
    /// a character that would pass them.
    max_bytes: usize = std.math.maxInt(usize),
};

/// Appends `text` to `out` without its escapes, with each link as Markdown,
/// starting inside the link that `link` holds open. Leaves in `link` the link
/// that the text leaves open, with no close in `out`; what it appends and
/// that close together stay within `options.max_bytes`. A link whose
/// Markdown would not fit shows only its text. Returns true when it left
/// shown text out at `options.max_bytes`.
fn stripAnsiInto(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, link: *?OpenLink, options: StripOptions) !bool {
    const start = out.items.len;
    var index: usize = 0;
    while (index < text.len) {
        const left = options.max_bytes -| (out.items.len - start);
        if (text[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, index);
            // An OSC 8 is read as the terminal reads it (`link_rows`): one
            // that never ends or has no second `;` links nothing.
            if (link_rows.linkAddress(text[index..end])) |address| {
                if (address.len > 0) {
                    if (link.* == null and text_utils.isLinkAddressText(address)) {
                        link.* = .{ .uri = address, .shown = false };
                        if (options.bracket == .at_opener) try openLinkMarkdown(alloc, out, &link.*.?, left, 0);
                    }
                } else if (link.*) |open| {
                    if (open.shown) try appendMarkdownLinkClose(alloc, out, open.uri);
                    link.* = null;
                }
            }
            index = end;
        } else {
            // A character's first byte admits the whole character, so the
            // cut falls between two characters.
            const byte = text[index];
            const units: usize = if (byte & 0xc0 == 0x80) 1 else std.unicode.utf8ByteSequenceLength(byte) catch 1;
            if (link.*) |*open| {
                if (!open.shown and !open.plain) try openLinkMarkdown(alloc, out, open, left, units);
            }
            const close_len = if (link.*) |open| (if (open.shown) markdownLinkCloseLen(open.uri) else 0) else 0;
            if (units > options.max_bytes -| (out.items.len - start) -| close_len) return true;
            try out.append(alloc, byte);
            index += 1;
        }
    }
    return false;
}

/// Writes the `[` of `open` when it, the next `units` bytes of text, and the
/// link's close fit in the `left` bytes; else the link shows only its text.
fn openLinkMarkdown(alloc: Allocator, out: *std.ArrayList(u8), open: *OpenLink, left: usize, units: usize) !void {
    if (1 + units + markdownLinkCloseLen(open.uri) > left) {
        debug_trace.logf("acp", "showed a link's text without its address, which did not fit: address_bytes={d} bytes_left={d}", .{ open.uri.len, left });
        open.plain = true;
        return;
    }
    try out.append(alloc, '[');
    open.shown = true;
}

fn markdownLinkCloseLen(uri: []const u8) usize {
    return "](".len + uri.len + ")".len;
}

/// Strips the escapes of text that comes in chunks, such as one stream of a
/// command's output or the deltas of a reply, as `stripAnsiAlloc` strips the
/// whole text. A chunk can end partway through an escape: its start waits for
/// the next chunk, so the rest of it never shows as text. A link stays open
/// from one chunk to the next: each chunk closes it with its target after its
/// own text, and the next chunk's text opens it again, so each chunk's
/// Markdown stands alone.
const ChunkStripper = struct {
    /// The start of an escape that the last chunk cut off. Owned.
    held: std.ArrayList(u8) = .empty,
    /// The address of the link that the last chunk left open. Owned.
    link: ?[]u8 = null,

    /// The most bytes of an unfinished escape that wait for the next chunk.
    /// Longer ones are dropped, and the bytes after them show as text, as
    /// they did before any escape waited; a link's escape is much shorter.
    const max_held_bytes = 4096;

    /// The text to send for `chunk`, after what the chunk before held.
    /// Caller owns the result.
    fn strip(self: *ChunkStripper, alloc: Allocator, chunk: []const u8) ![]u8 {
        const held_len = self.held.items.len;
        if (held_len > 0) try self.held.appendSlice(alloc, chunk);
        errdefer self.held.shrinkRetainingCapacity(held_len);
        const raw = if (held_len > 0) self.held.items else chunk;
        const cut = unfinishedEscapeStart(raw);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var link: ?OpenLink = if (self.link) |uri| .{ .uri = uri, .shown = false } else null;
        _ = try stripAnsiInto(alloc, &out, raw[0..cut], &link, .{ .bracket = .at_text });
        if (link) |open| {
            if (open.shown) try appendMarkdownLinkClose(alloc, &out, open.uri);
        }
        const text = try out.toOwnedSlice(alloc);
        errdefer mem_utils.free(alloc, text);
        // The link still open is the one the chunk before left, or one that
        // this chunk opened, whose address is in bytes that go away.
        const same_link = if (link) |open| self.link != null and open.uri.ptr == self.link.?.ptr else false;
        const new_link: ?[]u8 = if (link) |open| (if (same_link) null else try alloc.dupe(u8, open.uri)) else null;
        errdefer if (new_link) |uri| mem_utils.free(alloc, uri);

        var rest = raw[cut..];
        if (rest.len > max_held_bytes) {
            debug_trace.logf("acp", "dropped an unfinished escape longer than fx holds: bytes={d}", .{rest.len});
            rest = rest[rest.len..];
        }
        if (held_len > 0) {
            @memmove(self.held.items[0..rest.len], rest);
            self.held.shrinkRetainingCapacity(rest.len);
        } else {
            try self.held.appendSlice(alloc, rest);
        }

        if (!same_link) {
            if (self.link) |old| mem_utils.free(alloc, old);
            self.link = new_link;
        }
        return text;
    }

    /// Whether the stream's next chunk depends on what this one left.
    fn holds(self: *const ChunkStripper) bool {
        return self.held.items.len > 0 or self.link != null;
    }

    /// Ends the stream, `what`: drops an escape that its last chunk cut off,
    /// which no byte can finish now and which would show nothing, and
    /// forgets the open link.
    fn end(self: *ChunkStripper, alloc: Allocator, what: []const u8) void {
        if (self.held.items.len > 0) debug_trace.logf("acp", "dropped an unfinished escape at the end of {s}: bytes={d}", .{ what, self.held.items.len });
        self.held.clearAndFree(alloc);
        if (self.link) |uri| mem_utils.free(alloc, uri);
        self.link = null;
    }
};

/// Where the escape that `bytes` cuts off starts, or `bytes.len` when every
/// escape in it is whole.
fn unfinishedEscapeStart(bytes: []const u8) usize {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, index, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(bytes, start);
        if (end == bytes.len and !display_width.ansiSequenceComplete(bytes, start, end)) return start;
        index = end;
    }
    return bytes.len;
}

fn appendMarkdownLinkClose(alloc: Allocator, out: *std.ArrayList(u8), uri: []const u8) !void {
    try out.appendSlice(alloc, "](");
    try out.appendSlice(alloc, uri);
    try out.append(alloc, ')');
}

/// The sign-in one turn sends, copied when the turn starts: publishing a
/// refreshed credential frees the server's copy (`server.adoptServerCredential`),
/// so a turn, report turns included, never borrows it.
const TurnSignIn = struct {
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,
    warming_epoch: u64 = 0,

    /// The caller owns the result and frees it with `deinit`. The three copies
    /// are one step under `subagent_authority_mutex`, which a refresh that
    /// publishes a credential holds while it replaces and frees the key, the
    /// account and the team (`server.publishRefreshedCredential`), so the
    /// result is one whole credential.
    fn capture(alloc: Allocator, state: *server.ServerState, session: *const server.ActiveSessionState) !TurnSignIn {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        return captureLocked(alloc, state, session);
    }

    /// The same copy with `subagent_authority_mutex` already held, for a caller
    /// that must copy and act under one lock.
    fn captureLocked(alloc: Allocator, state: *server.ServerState, session: *const server.ActiveSessionState) !TurnSignIn {
        const api_key = try alloc.dupe(u8, session.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id = if (session.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| mem_utils.free(alloc, value);
        const gateway_team = if (state.gateway_team) |value| try alloc.dupe(u8, value) else null;
        return .{
            .api_key = api_key,
            .credential_source = session.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
            .warming_epoch = session.session_rt.warmingEpoch(),
        };
    }

    /// The job borrows these copies until `deinit`.
    fn apply(self: TurnSignIn, job: *worker_runtime.QueuedPrompt) void {
        job.api_key = self.api_key;
        job.credential_source = self.credential_source;
        job.account_id = self.account_id;
        job.gateway_team = self.gateway_team;
        job.warming_epoch = self.warming_epoch;
    }

    fn deinit(self: *TurnSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.api_key);
        if (self.account_id) |value| mem_utils.free(alloc, value);
        if (self.gateway_team) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

/// A prompt that runs one of fx's own commands instead of a turn. ACP
/// clients list them from `output_contracts.StatusSnapshot.native_acp_commands`.
/// `/rename <title>` asks no model; `/rename` alone asks the title model for
/// a title from the newest messages, so only it needs the sign-in.
pub const PromptCommand = enum {
    compact,
    rename,
    rename_from_messages,

    pub fn renames(self: PromptCommand) bool {
        return self == .rename or self == .rename_from_messages;
    }
};

/// What the server found a prompt to be before its worker started.
const Preclassified = union(enum) {
    turn,
    command: PromptCommand,
};

/// Pure, I/O-free check for a prompt that holds only `/compact`, or
/// `/rename` with or without a title. Rejects any prompt with non-text
/// content blocks (images, resources, resource links, etc.) or
/// recovery/rerun metadata (`continueRecovery`, `freshOutput`, `rerun`), and
/// fast-paths out without JSON parsing when neither command's name nor a
/// `\u` escape, which could spell one, appears in `params_raw`, so the
/// reader thread never touches the filesystem or decodes attachments
/// (`RULES.md` H3, RULES D6). A session whose store keeps no title takes
/// `/rename` as prompt text, and a libfx kernel `/compact`.
pub fn promptCommand(
    state: *const server.ServerState,
    session: *const server.ActiveSessionState,
    alloc: Allocator,
    params_raw: ?[]const u8,
) Allocator.Error!?PromptCommand {
    if (comptime host_target.is_wasm) return null;
    const raw = params_raw orelse return null;
    if (std.mem.find(u8, raw, "compact") == null and
        std.mem.find(u8, raw, "rename") == null and
        std.mem.find(u8, raw, "\\u") == null) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    if ((acp_types.fxMetaBool(obj, "continueRecovery") orelse false) or
        (acp_types.fxMetaBool(obj, "freshOutput") orelse false) or
        hasRerunMeta(obj)) return null;
    const prompt_arr = obj.get("prompt") orelse return null;
    if (prompt_arr != .array or prompt_arr.array.items.len == 0) return null;

    var command: ?PromptCommand = null;
    for (prompt_arr.array.items) |block| {
        if (block != .object) return null;
        const kind = block.object.get("type") orelse return null;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) return null;
        const content = block.object.get("text") orelse return null;
        if (content != .string) return null;
        const trimmed = std.mem.trim(u8, content.string, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (command != null) return null;
        command = commandOfText(trimmed) orelse return null;
    }
    const found = command orelse return null;
    return switch (found) {
        .compact => if (state.cfg.minimalKernel() or session.sink.keeps(.checkpoints)) null else found,
        .rename, .rename_from_messages => if (session.sink.keeps(.title)) found else null,
    };
}

const rename_command = "/rename";

pub fn commandOfText(trimmed: []const u8) ?PromptCommand {
    if (std.mem.eql(u8, trimmed, "/compact")) return .compact;
    if (!std.mem.startsWith(u8, trimmed, rename_command)) return null;
    const after = trimmed[rename_command.len..];
    if (after.len == 0) return .rename_from_messages;
    if (after[0] != ' ' and after[0] != '\t') return null;
    return if (std.mem.trim(u8, after, " \t\r\n").len == 0) .rename_from_messages else .rename;
}

/// Whether the prompt carries `_meta.fx.rerun`. It is a list of call ids on
/// the wire, so any value but null or false counts.
fn hasRerunMeta(obj: std.json.ObjectMap) bool {
    const value = acp_types.fxMetaField(obj, "rerun") orelse return false;
    return switch (value) {
        .null => false,
        .bool => |set| set,
        else => true,
    };
}

fn noContextToCompactOutcome() TerminalOutcome {
    return .{ .rpc_error = .{
        .code = ErrorCode.invalid_request,
        .message = activity_status.compactionFeedbackLabel(.{ .outcome = .no_op }),
    } };
}

/// The terminal app's text for the same failure. Almost every failure here
/// comes after the compactor chose turns to summarize, so it counts as one
/// in the summary.
fn manualCompactFailureMessage(err: anyerror) []const u8 {
    var feedback = compaction_activity.failure(err, .summary, false);
    // A session write that failed with an I/O fault may still have landed.
    if (session_adapter.writeMayHaveLanded(err)) feedback.publication = .uncertain;
    return activity_status.compactionFeedbackLabel(feedback);
}

/// What `/compact` does once the compactor has found turns to compact, before
/// any request: a `/compact` that finds none drops nothing, so it notes nothing.
const ManualCompactStart = struct {
    arena: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    model: []const u8,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *const ManualCompactStart = @ptrCast(@alignCast(raw));
        sendManualCompactionNote(self.arena, self.ctx, self.deps.agent_stream_provider, self.model);
    }
};

/// Records each completed ACP manual `/compact` request in the prompt's usage
/// total and the session ledger, attributed to the provider and billing mode.
const ManualCompactUsage = struct {
    usage_total: *types.Usage,
    deps: *const agent_runtime.AgentRuntimeDeps,
    provider: model_provider.ProviderId,
    credential_source: ?types.CredentialSource,

    fn sink(self: *ManualCompactUsage) agent_runtime.UsageSink {
        return .{
            .context = self,
            .record_fn = record,
            .record_stopped_fn = if (comptime experiment_build.included) recordStopped else null,
        };
    }

    fn record(raw: *anyopaque, receipt: *const session_usage.Receipt) void {
        const self: *ManualCompactUsage = @ptrCast(@alignCast(raw));
        self.usage_total.add(receipt.usage);
        self.writeSession(receipt);
    }

    fn recordStopped(raw: *anyopaque, receipt: *const session_usage.Receipt) void {
        const self: *ManualCompactUsage = @ptrCast(@alignCast(raw));
        self.writeSession(receipt);
    }

    fn writeSession(self: *const ManualCompactUsage, receipt: *const session_usage.Receipt) void {
        const write = self.deps.record_usage orelse return;
        write(self.deps.ctx, receipt.reply(self.provider.label(), types.billingOf(self.credential_source))) catch |err| {
            debug_trace.logf("session", "event=manual_compact_usage_record_failed surface=acp err={t}", .{err});
        };
    }
};

/// Sent before the compaction sends anything, so the client's stop, which
/// sends `session/cancel`, still cancels it with nothing lost. A client that
/// set `session.notices` gets an `info` Session Notice; any other gets agent
/// text inside the `/compact` prompt. The model never reads it.
fn sendManualCompactionNote(arena: Allocator, ctx: *AcpContext, route: agent_stream_provider.Provider, model: []const u8) void {
    const note = agent_runtime.manualCompactionNote(arena, route, model, .stop_prompt) catch |err| {
        debug_trace.logf("acp", "manual compaction note not built: {t}", .{err});
        return;
    } orelse return;
    sendManualCompactionInfo(ctx, note);
}

/// `text` as an `info` Session Notice for a client that set
/// `session.notices`, and as agent text inside the `/compact` prompt for any
/// other. The model never reads it.
fn sendManualCompactionInfo(ctx: *AcpContext, text: []const u8) void {
    const sent = if (ctx.state.client_notices) ctx.sendNotice(.info, text) else ctx.sendNoticeAsText(ctx.operationalMessageId(), text);
    // A closed client or no memory drops the text; the compaction still answers its prompt.
    sent catch |err| debug_trace.logf("acp", "dropped manual compaction text: bytes={d}: {t}", .{ text.len, err });
}

/// How the person answered `compaction_note.local_compaction_question`.
const LocalCompactionAnswer = enum { yes, no, cancelled };

/// Asks `compaction_note.local_compaction_question` with
/// `session/request_permission` on a card of fx's own, which this finishes
/// with the answer. A dismissed question is No; a `session/cancel` while it
/// waits is `cancelled`.
fn askLocalCompaction(ctx: *AcpContext, alloc: Allocator, cancel_flag: *const std.atomic.Value(bool)) !LocalCompactionAnswer {
    const request_id = server.beginPermissionRequest(ctx.state) orelse
        return if (server.outboundClosedOrCancelled(ctx.state)) .cancelled else error.PermissionRequestAlreadyPending;
    errdefer {
        server.cancelPermissionRequest(ctx.state, request_id);
        _ = server.awaitPermissionDecision(ctx.state, request_id);
    }
    const card_id = try alloc.print("fx-compact-{d}", .{ctx.user_turn_id});
    defer mem_utils.free(alloc, card_id);
    const question = agent_runtime.local_compaction_question;

    var card: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&card);
    try acp_types.writeToolCall(&card.writer, card_id, "compact", question, .other, .pending, null, .{});
    try ctx.sendUpdate(card.writer.buffered());

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&params);
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(ctx.session_id, &params.writer);
    try params.writer.writeAll(",\"toolCall\":{\"toolCallId\":");
    try jsonrpc.writeJsonStr(card_id, &params.writer);
    try params.writer.writeAll(",\"title\":");
    try jsonrpc.writeJsonStr(question, &params.writer);
    try params.writer.writeAll(",\"kind\":\"other\",\"status\":\"pending\"},\"options\":[");
    try writePermissionOption(&params.writer, "allow_once", agent_runtime.local_compaction_yes, "allow_once");
    try params.writer.writeByte(',');
    try writePermissionOption(&params.writer, "reject_once", agent_runtime.local_compaction_no, "reject_once");
    try params.writer.writeAll("]}");
    try ctx.state.writer.writeRequest(alloc, .{ .integer = @intCast(request_id) }, "session/request_permission", params.writer.buffered());

    const decision = server.awaitPermissionDecision(ctx.state, request_id);
    const answer: LocalCompactionAnswer = if (cancel_flag.load(.seq_cst)) .cancelled else switch (decision) {
        .once, .always => .yes,
        else => .no,
    };
    const shown: ?[]const u8 = switch (answer) {
        .yes => agent_runtime.local_compaction_yes,
        .no => agent_runtime.local_compaction_no,
        .cancelled => null,
    };
    // A failed update costs only the card's status: the answer is decided.
    finishLocalCompactionCard(ctx, alloc, card_id, if (answer == .cancelled) .failed else .completed, shown) catch |err|
        debug_trace.logf("acp", "compaction question card not finished: {t}", .{err});
    return answer;
}

fn finishLocalCompactionCard(ctx: *AcpContext, alloc: Allocator, card_id: []const u8, status: acp_types.ToolCallStatus, text: ?[]const u8) !void {
    var finished: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&finished);
    try acp_types.writeToolCallUpdate(&finished.writer, card_id, status, text);
    try ctx.sendUpdate(finished.writer.buffered());
}

fn handleManualCompact(
    state: *server.ServerState,
    alloc: Allocator,
    session: *server.ActiveSessionState,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    prompt_input: *const ParsedPromptInput,
    usage_total: *types.Usage,
) !TerminalOutcome {
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    if (session.session_rt.historyLen() == 0) {
        return noContextToCompactOutcome();
    }

    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session.session_id,
        .user_turn_id = nextPromptTurnId(),
        .captured_mode = captured_mode,
    };
    defer ctx.deinitPublishedToolCalls();

    var hook_bridge: libfx_hooks.Bridge = undefined;
    if (session.observer_hooks) |hook_config| {
        hook_bridge.init(alloc, &state.writer, session.session_id, prompt_input.turn_id, hook_config);
        if (hook_bridge.enabled) {
            ctx.observer = &hook_bridge.observer;
            ctx.observer.?.beginTurn("/compact", false);
        }
    }
    var observer_outcome: observation.TurnOutcome = .failed;
    defer if (ctx.observer) |observer| observer.endTurn(
        if (session.cancel_flag.load(.seq_cst) and observer_outcome != .completed) .cancelled else observer_outcome,
        null,
    );

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&arena_state);
    const arena = arena_state.allocator();

    var sign_in = try TurnSignIn.capture(alloc, state, session);
    defer sign_in.deinit(alloc);

    const history = try session.session_rt.snapshotHistory(alloc);
    defer types.freeHistoryTurnSlice(alloc, history);

    const deps = agentRuntimeDeps(&ctx);
    // A model whose provider writes the compaction block compacts by itself
    // as requests go. A typed /compact there writes fx's own summary
    // instead, so fx asks first, and the question replaces the note about
    // saved thinking.
    const asked = deps.agent_stream_provider.providerCompaction(session.model) != null;
    var start: ManualCompactStart = .{ .arena = arena, .ctx = &ctx, .deps = &deps, .model = session.model };
    const capabilities = agent_runtime.manualCompactionCapabilities(&deps, arena, session.model);
    // The summary request takes the session's turn settings, as its prompts
    // do, so it sends their routing too.
    const turn_config = buildAgentConfig(state, session, .{ .custom_tool_guidance = "" });
    const settings = &session.turn_settings;
    const provider_options = turn_config.requestProviderOptions(
        model_capabilities.resolveProviderOptionsForCapabilities(capabilities, settings.effort, settings.fast_mode),
        settings.gatewayRouting(session.provider),
    );

    var compact_usage: ManualCompactUsage = .{
        .usage_total = usage_total,
        .deps = &deps,
        .provider = session.provider,
        .credential_source = sign_in.credential_source,
    };

    var summary_model: agent_runtime.CompactorCaller = .{
        .observer = ctx.observer,
        .stream_provider = deps.agent_stream_provider,
        .provider = session.provider,
        .model = session.model,
        .api_key = sign_in.api_key,
        .credential_source = sign_in.credential_source,
        .account_id = sign_in.account_id,
        .gateway_team = sign_in.gateway_team,
        .session_id = session.session_id,
        // /compact runs on the ACP session itself, which is always the main agent.
        .agent_trace = .{ .kind = .main },
        .retry_count = state.cfg.gateway_retry_count,
        .provider_options = provider_options,
        .max_output_tokens = model_capabilities.requestOutputTokens(capabilities),
        .capabilities_context = deps.ctx,
        .capabilities_fn = deps.available_model_capabilities,
        .usage_sink = compact_usage.sink(),
        .renewal_deps = &deps,
    };
    defer summary_model.deinit();

    const refold = try agent_runtime.keptReasoningToRefold(arena, deps.agent_stream_provider, history);
    // Restores the conversation's calibration, which tells the size of the
    // last request its model took.
    const size = try agent_runtime.manualCompactionSize(arena, &session.session_rt.agent, history, capabilities, session.turn_settings.auto_compact_percent, session.provider, session.model);
    if (asked) {
        // A /compact with nothing to compact says so, and asks nothing.
        if (!try agent_runtime.compactionFindsTurns(arena, history, size, .{ .provider = session.provider, .model = session.model }, refold != null, .{ .turn_id = ctx.user_turn_id })) {
            return noContextToCompactOutcome();
        }
        switch (try askLocalCompaction(&ctx, alloc, &session.cancel_flag)) {
            .yes => {},
            .no => {
                sendManualCompactionInfo(&ctx, activity_status.compactionFeedbackLabel(.{ .outcome = .no_op, .declined = true }));
                observer_outcome = .completed;
                return .{ .stop_reason = .end_turn };
            },
            .cancelled => return .{ .stop_reason = .cancelled },
        }
    }

    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (state.hooksRuntime()) |hooks_runtime| hooks_runtime.refresh();
    }
    var user_hooks = runtime_user_hooks.TurnHooks.init(.{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = state.hooksRuntime(),
        .trust_required = true,
        .libfx = state.cfg.minimalKernel(),
    }, &deps, ctx.user_turn_id, &session.cancel_flag, captured_permission_mode);
    const pre_compact = user_hooks.preCompact(arena, "manual");
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    if (pre_compact.blocked_notice) |notice| {
        deps.pushHookNotice(.warning, notice) catch |err| {
            debug_trace.logf("hooks", "compaction block notice dropped: {t}", .{err});
        };
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = "Compaction blocked by hook.",
        } };
    }

    const toolbox_menu = try session.session_rt.agent.compactionToolboxMenu(alloc, arena, history);
    summary_model.last_taken_bytes = session.session_rt.agent.lastTakenRequestBytes(session.provider.label(), session.model);
    // The summary works in `c_allocator` under the arena, which frees as the
    // summary goes (`compactor.compact`).
    var result = agent_runtime.compactContext(arena, std.heap.c_allocator, &deps, .{
        .activity_origin = .manual,
        .before_summary = if (asked) null else .{ .context = &start, .run_fn = ManualCompactStart.run },
        .instructions = pre_compact.instructions,
        .compactor = .{
            .history = history,
            .append_messages = agent_runtime.appendCompactionHistoryMessages,
            .size = size,
            .caller = summary_model.caller(),
            .records = if (sessionChildCapability(session)) |capability| result_store.compactorStore(capability) else null,
            .cancel_flag = &session.cancel_flag,
            .trace_ctx = .{ .turn_id = ctx.user_turn_id },
            .toolbox_menu = toolbox_menu,
            .toolbox_name = toolbox.call_name,
            .toolbox_opened = toolbox.resultKind,
            .fold_every_turn = refold != null,
        },
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) {
            return .{ .stop_reason = .cancelled };
        }
        return .{ .rpc_error = .{
            .code = if (err == error.NothingToCompact) ErrorCode.invalid_request else ErrorCode.internal_error,
            .message = manualCompactFailureMessage(err),
        } };
    };
    if (result) |*outcome| {
        defer outcome.deinit();
        user_hooks.postCompact(arena, "manual", outcome.cut.turns, outcome.model_text.len);
        session.context_used.store(0, .release);
        observer_outcome = .completed;
        return .{ .stop_reason = .end_turn };
    }
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    return noContextToCompactOutcome();
}

/// `/rename <title>` names the session `title`. A bare `/rename` asks the
/// title model, with the session's sign-in, for a title from the newest
/// messages, waiting at most `session_title_generation.default_timeout_ms`
/// or until the client cancels. A title is saved as the person's own and
/// goes to the client in a `session_info_update`. When the model gives
/// none, the session keeps its title and a warning note says why.
fn handleRename(
    state: *server.ServerState,
    alloc: Allocator,
    session: *server.ActiveSessionState,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    prompt_text: []const u8,
    launch_sign_in_failure: ?anyerror,
) !TerminalOutcome {
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session.session_id,
        .user_turn_id = nextPromptTurnId(),
        .captured_mode = captured_mode,
        .captured_permission_mode = captured_permission_mode,
    };
    defer ctx.deinitPublishedToolCalls();

    const command_text = std.mem.trim(u8, prompt_text, " \t\r\n");
    if (!std.mem.startsWith(u8, command_text, rename_command)) {
        return .{ .rpc_error = .{ .code = ErrorCode.invalid_params, .message = "usage: /rename [title]" } };
    }
    const after_name = command_text[rename_command.len..];
    var generated: ?[]u8 = null;
    defer if (generated) |title| mem_utils.free(alloc, title);
    const raw_title = if (std.mem.trim(u8, after_name, " \t\r\n").len > 0) after_name else named: {
        switch (try titleFromRecentMessages(state, alloc, session, launch_sign_in_failure)) {
            .title => |title| generated = title,
            .cancelled => return .{ .stop_reason = .cancelled },
            .kept => |kept| {
                try sendKeptTitleNote(&ctx, session, kept.why, kept.detail);
                return .{ .stop_reason = .end_turn };
            },
        }
        break :named generated.?;
    };
    const title = session_display_metadata.validateTitle(raw_title) catch |err| {
        if (generated != null) {
            try sendKeptTitleNote(&ctx, session, session_title_generation.failureText(.unsanitizable), "");
            return .{ .stop_reason = .end_turn };
        }
        return .{ .rpc_error = .{ .code = ErrorCode.invalid_params, .message = switch (err) {
            error.EmptyTitle => "usage: /rename [title]",
            error.TitleTooLong => std.fmt.comptimePrint("Title is too long (at most {d} bytes)", .{session_display_metadata.max_title_bytes}),
            error.MultilineTitle => "Title must be one line",
            error.InvalidTitle => "Title must be printable text",
        } } };
    };
    {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        session.sink.rename(title) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("session", "event=title_rename_save_failed surface=acp err={t}", .{err});
            return .{ .rpc_error = .{
                .code = ErrorCode.internal_error,
                .message = sessions.v2StorageFaultMessage("Session title could not be saved", err) orelse "Session title could not be saved",
            } };
        };
    }
    debug_trace.logf("session", "event=title_rename_apply result=installed surface=acp session={s}", .{session.session_id});
    try sessions.sendActiveSessionInfoUpdate(state, alloc);
    const note = try alloc.print("Renamed to \"{s}\".", .{title});
    defer mem_utils.free(alloc, note);
    sendRenameNote(&ctx, .info, note);
    return .{ .stop_reason = .end_turn };
}

/// `Kept "<title>": <why> (<detail>).`, for a bare `/rename` that gave no title.
fn sendKeptTitleNote(ctx: *AcpContext, session: *server.ActiveSessionState, why: []const u8, detail: []const u8) !void {
    const alloc = ctx.alloc;
    var current = try session_display_metadata.deriveFromHistory(alloc, session.session_rt.agent.history.items);
    defer current.deinit(alloc);
    const info = try session.sink.info(alloc);
    defer if (info) |saved| if (saved.title) |title| mem_utils.free(alloc, title);
    const title = if (info) |saved| saved.title orelse current.title else current.title;
    const note = try keptTitleNote(alloc, title, why, detail);
    defer mem_utils.free(alloc, note);
    sendRenameNote(ctx, .warning, note);
}

/// `Kept "<title>": <why> (<detail>).` Caller owns the result. The title can
/// come from the first prompt and the detail from a provider's reply, so each
/// loses its escapes on its own, before fx's words follow it, and the strip of
/// the whole note never reads those words as part of an escape or a link.
fn keptTitleNote(alloc: Allocator, title: []const u8, why: []const u8, detail: []const u8) ![]u8 {
    const shown_title = try stripAnsiAlloc(alloc, title);
    defer if (shown_title.ptr != title.ptr) mem_utils.free(alloc, shown_title);
    const shown_detail = try stripAnsiAlloc(alloc, detail);
    defer if (shown_detail.ptr != detail.ptr) mem_utils.free(alloc, shown_detail);
    var note: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&note);
    try note.writer.print("Kept \"{s}\": {s}", .{ shown_title, why });
    if (shown_detail.len > 0) try note.writer.print(" ({s})", .{shown_detail});
    try note.writer.writeAll(".");
    return note.toOwnedSlice();
}

test "a kept-title note keeps fx's words out of the title's and the detail's escapes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { title: []const u8, detail: []const u8, shown: []const u8 }{
        // The title's link closes in the title, before fx's words.
        .{ .title = "\x1b]8;;https://a.example\x1b\\pasted", .detail = "", .shown = "Kept \"[pasted](https://a.example)\": why." },
        .{ .title = "abc\x1b]8;;htt", .detail = "", .shown = "Kept \"abc\": why." },
        .{ .title = "plain", .detail = "HTTP 500 \x1b[31", .shown = "Kept \"plain\": why (HTTP 500 )." },
    };
    for (cases) |case| {
        errdefer std.debug.print("{f} {f}\n", .{ std.zig.fmtString(case.title), std.zig.fmtString(case.detail) });
        const note = try keptTitleNote(alloc, case.title, "why", case.detail);
        defer alloc.free(note);
        // What `sendNotice` and `sendNoticeAsText` send.
        const shown = try stripAnsiAlloc(alloc, note);
        defer if (shown.ptr != note.ptr) alloc.free(shown);
        try std.testing.expectEqualStrings(case.shown, shown);
    }
}

fn sendRenameNote(ctx: *AcpContext, severity: NoticeSeverity, note: []const u8) void {
    const sent = if (ctx.state.client_notices) ctx.sendNotice(severity, note) else ctx.sendNoticeAsText(ctx.operationalMessageId(), note);
    // The title, saved or kept, is unchanged by a note the client never got.
    sent catch |err| debug_trace.logf("acp", "dropped the rename note: bytes={d}: {t}", .{ note.len, err });
}

const RecentTitle = union(enum) {
    /// Owned by the caller's allocator.
    title: []u8,
    cancelled,
    kept: struct { why: []const u8, detail: []const u8 = "" },
};

fn titleFromRecentMessages(
    state: *server.ServerState,
    alloc: Allocator,
    session: *server.ActiveSessionState,
    launch_sign_in_failure: ?anyerror,
) !RecentTitle {
    const excerpt = try session_title_generation.recentMessagesExcerpt(alloc, session.session_rt.agent.history.items) orelse
        return .{ .kept = .{ .why = session_title_generation.nothing_to_name_text } };
    defer mem_utils.free(alloc, excerpt);
    // A provider with no title model needs no sign-in to say so.
    if (!providerNamesTitles(state, session)) return .{ .kept = .{ .why = session_title_generation.no_title_model_text } };
    if (launch_sign_in_failure) |err| return titleWithoutSignIn(err);
    const signed_in = server.selectCredentialForProvider(state, session.provider) catch |err| return titleWithoutSignIn(err);
    if (!signed_in) return .{ .kept = .{ .why = session_title_generation.needs_sign_in_text } };
    var sign_in = try TurnSignIn.capture(alloc, state, session);
    defer sign_in.deinit(alloc);
    const call = switch (acpTitleCall(state, session, sign_in)) {
        .ready => |ready| ready,
        .unavailable => |why| return .{ .kept = .{ .why = why } },
    };
    const outcome = try session_title_generation.run(alloc, .{
        .stream_provider = call.stream,
        .model = call.model,
        .api_key = sign_in.api_key,
        .credential_source = sign_in.credential_source,
        .account_id = sign_in.account_id,
        .gateway_team = sign_in.gateway_team,
        .session_id = session.sink.id(),
        .prompt_excerpt = excerpt,
        .source = .recent_messages,
        .cancel_flag = &session.cancel_flag,
        .shared_sign_in = auth_runtime.SharedSignIn.forSource(sign_in.credential_source, sign_in.account_id, sign_in.gateway_team),
        .gateway_routing = .on(session.provider, session.turn_settings.provider_order, session.turn_settings.provider_strict),
        .reasoning = call.reasoning,
    });
    return switch (outcome) {
        .generated => |title| .{ .title = title },
        .unavailable => |failure| if (failure.reason == .cancelled)
            .cancelled
        else
            .{ .kept = .{ .why = session_title_generation.failureText(failure.reason), .detail = failure.detail } },
    };
}

const PromptExitScope = struct {
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    unused_v2_input_id: ?u64 = null,
    prior_image_catalog: ?*?[]types.ImageAttachment = null,
    prompt_input: ?*ParsedPromptInput = null,
    ctx: ?*AcpContext = null,
    end_observer_turn: bool = false,
    recovery_checkpoint: ?*?session_codec.RecoveryCheckpoint = null,
    native_taken: ?*?session_runtime.SessionRuntime.TakenTurn = null,
    tool_projection: ?*tool_projection_mod.EffectiveToolProjection = null,
    owned_prompt: ?[]const u8 = null,
    skill_catalog: ?*skill_runtime.CatalogLease = null,
    host_instructions: ?[]const u8 = null,
    context_history: ?[]types.HistoryTurn = null,
    context_snapshot: ?*context_contract.GatheredContextSnapshot = null,
    authorized_image_catalog: ?[]types.ImageAttachment = null,
    sign_in: ?*TurnSignIn = null,
    first_grants: ?[]types.PermissionGrant = null,
    dynamic_tool_arena: ?*std.heap.ArenaAllocator = null,
    complete_title_task: bool = false,
    /// The prompter this turn lent its session's commands' `fx mcp call`.
    mcp_call_turn: ?*BridgeTurnAsker = null,

    noinline fn release(self: *const PromptExitScope) void {
        // First: a question of the turn uses the turn's context and observer.
        if (self.mcp_call_turn) |asker| asker.end();
        if (self.complete_title_task and self.session.title_task != null) {
            completeAcpTitleTask(self.state, self.session);
        }
        if (self.dynamic_tool_arena) |arena| mem_utils.deinit_arena_ref(arena);
        if (self.first_grants) |grants| types.freePermissionGrantSlice(self.alloc, grants);
        if (self.sign_in) |s| s.deinit(self.alloc);
        if (self.authorized_image_catalog) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        if (self.context_snapshot) |snap| snap.deinit(self.alloc);
        if (self.context_history) |hist| types.freeHistoryTurnSlice(self.alloc, hist);
        if (self.host_instructions) |s| mem_utils.free(self.alloc, s);
        if (self.skill_catalog) |cat| cat.deinit();
        if (self.owned_prompt) |s| mem_utils.free(self.alloc, s);
        if (self.tool_projection) |proj| proj.deinit(self.alloc);
        if (self.native_taken) |taken_ptr| {
            if (taken_ptr.*) |taken| returnStoppedTurn(self.state.alloc, self.session, taken);
        }
        if (self.recovery_checkpoint) |cp_ptr| {
            if (cp_ptr.*) |*cp| cp.deinit(self.alloc);
        }
        if (self.end_observer_turn) {
            if (self.ctx.?.observer) |observer| {
                observer.endTurn(if (self.session.cancel_flag.load(.seq_cst)) .cancelled else .failed, null);
            }
        }
        if (self.ctx) |ctx| ctx.deinitPublishedToolCalls();
        if (self.prompt_input) |pi| pi.deinit(self.alloc);
        if (self.prior_image_catalog) |cat_ptr| {
            if (cat_ptr.*) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        }
        if (self.unused_v2_input_id) |id| server.withdrawUnusedV2Input(self.session, id);
    }
};

pub fn handlePromptWithInputId(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    usage_total: *types.Usage,
    v2_input_id: ?u64,
    preclassified: ?Preclassified,
    /// Why the launch credential read gave a bare `/rename` no sign-in, if
    /// it did (`server.preparePrompt`). The prompt reads no sign-in again.
    launch_sign_in_failure: ?anyerror,
) !TerminalOutcome {
    const session = if (state.active_session) |*active| active else return .{
        .rpc_error = no_active_session_rpc_error,
    };
    var scope: PromptExitScope = .{
        .state = state,
        .session = session,
        .alloc = alloc,
        .unused_v2_input_id = v2_input_id,
    };
    defer scope.release();
    const classified: Preclassified = preclassified orelse
        if (try promptCommand(state, session, alloc, msg.params_raw)) |command| .{ .command = command } else .turn;
    // `/rename` sends no turn, so the turn's sign-in and Ultrafast checks do
    // not hold it up: a typed title needs no model, and a bare one checks
    // the sign-in for its own title request (`titleFromRecentMessages`).
    const renames = classified == .command and classified.command.renames();
    if (!renames) {
        const selected = server.selectCredentialForProvider(state, session.provider) catch |err|
            return turnSignInFailure(alloc, err, session.provider);
        if (!selected) return .{ .rpc_error = server.missingSignInError(alloc, session.provider) };
        if (!ultrafastPromptAllowed(state, session)) {
            return .{ .rpc_error = .{
                .code = ErrorCode.invalid_request,
                .message = "Ultrafast mode requires a verified compatible Gateway model",
            } };
        }
    }

    const params = msg.params_raw orelse {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Missing params",
            },
        };
    };

    var prior_image_catalog_opt: ?[]types.ImageAttachment = try session.session_rt.snapshotImageCatalog(alloc, &.{});
    scope.prior_image_catalog = &prior_image_catalog_opt;
    // The turn a stop left open carries the images it was given.
    if (leftTurnEnded(session)) |left| {
        const merged = try session_runtime.merge_image_catalog_history_turn(alloc, prior_image_catalog_opt.?, left);
        types.freeImageAttachmentSlice(alloc, prior_image_catalog_opt.?);
        prior_image_catalog_opt = merged;
    }
    const prior_image_catalog = prior_image_catalog_opt.?;
    const next_image_id = (try image_attachments.calculate_next_image_id(prior_image_catalog)).next_id;
    var prompt_input = parsePromptInputWithFirstImageId(
        alloc,
        params,
        next_image_id,
        state.cfg.host_attachments,
    ) catch |err| {
        return promptInputFailure(err);
    };
    scope.prompt_input = &prompt_input;
    if (prompt_input.pending_images.len > 0) {
        if (!session.sink.keeps(.whole_session) and !session.sink.keeps(.prompt_images)) {
            // libfx kernel session: images stay in memory and ride the kernel
            // checkpoint, so no filesystem snapshot backend is needed.
            if (!fitsLibfxPrompt(prompt_input.pending_images)) {
                return promptInputFailure(error.PromptImagesTooLarge);
            }
            prompt_input.captureImagesInline(alloc) catch |err| {
                return promptInputFailure(err);
            };
            try prompt_input.noteStoredImages(session.sink);
        } else {
            if (comptime host_target.is_wasm) {
                return promptInputFailure(error.UnsupportedPromptImage);
            }
            var temporary_snapshot_dir: ?[]u8 = null;
            defer if (temporary_snapshot_dir) |path| mem_utils.free(alloc, path);
            // Captured into a temporary folder; the turn keeps the bytes
            // (D44).
            const snapshot_dir = try session_store.imageSnapshotTempDir(alloc, &temporary_snapshot_dir);
            defer mem_utils.free(alloc, snapshot_dir);
            prompt_input.captureImages(alloc, snapshot_dir) catch |err| {
                return promptInputFailure(err);
            };
            image_attachments.inlineCapturedSnapshots(alloc, prompt_input.images) catch |err| {
                return promptInputFailure(err);
            };
        }
    }
    const prompt_text = prompt_input.text;

    if (prompt_input.continue_recovery and prompt_text.len != 0) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Recovery continuation cannot include a new prompt",
            },
        };
    }
    if (!prompt_input.continue_recovery and prompt_text.len == 0) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Empty prompt",
            },
        };
    }

    switch (classified) {
        .turn => {},
        .command => |command| {
            server.withdrawUnusedV2Input(session, scope.unused_v2_input_id);
            scope.unused_v2_input_id = null;
            return switch (command) {
                .compact => handleManualCompact(state, alloc, session, captured_mode, captured_permission_mode, &prompt_input, usage_total),
                .rename, .rename_from_messages => handleRename(state, alloc, session, captured_mode, captured_permission_mode, prompt_text, launch_sign_in_failure),
            };
        },
    }

    // The prompt's attached files stay out of the instructions: the runtime
    // delivers their folders' rules as a note on the turn's own message.
    try refreshProjectContext(state, alloc, session);

    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session.session_id,
        .user_turn_id = nextPromptTurnId(),
        .captured_mode = captured_mode,
        .current_prompt_input = &prompt_input,
    };
    scope.ctx = &ctx;
    // A web host opens its steering before it sends the prompt, so a cancel
    // that closes it before the turn's first pulse still reads as the user's,
    // as one in a retry wait does (`cancelOnHostSteeringClosed`).
    if (comptime host_target.is_wasm) {
        if (js_host_steering.state() == .open) ctx.saw_host_steering_open = true;
    }

    var hook_bridge: libfx_hooks.Bridge = undefined;
    if (session.observer_hooks) |hook_config| {
        const turn_id = prompt_input.turn_id orelse session.sink.openTurnId();
        hook_bridge.init(alloc, &state.writer, session.session_id, turn_id, hook_config);
        if (hook_bridge.enabled) ctx.observer = &hook_bridge.observer;
    }
    scope.end_observer_turn = true;
    // While this request runs, a person can answer the session's commands'
    // `fx mcp call` prompts in this turn.
    var mcp_call_turn: BridgeTurnAsker = undefined;
    if (mcpCallServes(state)) {
        mcp_call_turn = .{ .ctx = &ctx, .lease = &state.mcp_call_lease, .turn = ctx.user_turn_id, .agent = state.mcp_call_lease.agentId() };
        mcp_call_turn.start();
        scope.mcp_call_turn = &mcp_call_turn;
    }

    var recovery_checkpoint: ?session_codec.RecoveryCheckpoint = null;
    scope.recovery_checkpoint = &recovery_checkpoint;
    var continued_turn: ?continuation.Stop = null;
    var recovery_resume: ?types.RecoveryResume = null;
    // A native resume takes its turn out of the history until the continued
    // turn reaches it. An error, or a turn whose save fails, ends the
    // continuation and puts the turn back, so the next prompt, a retry, and a
    // reload all still read the stopped turn.
    var native_taken: ?session_runtime.SessionRuntime.TakenTurn = null;
    scope.native_taken = &native_taken;
    if (session.sink.keeps(.input_placement)) {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try session.sink.unplacedInputsEnd(alloc);
    }
    if (prompt_input.continue_recovery and session.sink.keeps(.checkpoints)) {
        // A session whose host keeps checkpoints resumes the turn a stop left.
        const left_turn = leftTurnEnded(session) orelse return noInterruptedTurn();
        // A turn its host cancelled ends as cancelled, with no rerun and no
        // model request, whether the store holds the cancel or the host
        // does (D108, `tests/tla/sdk/CancelMark.tla` `CancelledTurnNeverSent`).
        if (left_turn.interrupted.terminal_reason == .cancelled or prompt_input.resume_cancelled) {
            try endCancelledResume(alloc, state.alloc, session);
            return .{ .stop_reason = .cancelled };
        }
        var answered_step: ?usize = null;
        var yielded_turn = false;
        var crashes: u8 = 0;
        const rerun_ids = try alloc.alloc([]const u8, prompt_input.rerun_call_ids.len);
        defer alloc.free(rerun_ids);
        var rerun_count: usize = 0;
        const resumed_mark = resumed: {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            for (prompt_input.rerun_call_ids) |id| {
                for (session.sink.leftRunningCalls()) |call| {
                    if (std.mem.eql(u8, call.id, id)) {
                        rerun_ids[rerun_count] = id;
                        rerun_count += 1;
                        break;
                    }
                }
            }
            // Inputs the stopped turn accepted and never placed go to the
            // model with the resume, and its first progress places them.
            const left = (try session.sink.takeLeftTurn(alloc)) orelse return noInterruptedTurn();
            recovery_checkpoint = left.checkpoint;
            answered_step = left.answered_step;
            yielded_turn = left.yielded;
            // A host that stopped the turn itself closed it, so that stop is not a death.
            const stop: recovery_rules.Stop = if (yielded_turn) .yield else if (prompt_input.host_stopped) .close else .crash;
            crashes = recovery_rules.crashesAfter(left.crashes, stop);
            break :resumed try session.sink.continueTurn(null, crashes);
        };
        // Stored before a rerun or a send, so a death after it still counts.
        // A cancel refuses the store. The turn then reruns nothing and ends
        // at its first cancel check, saved as interrupted; one that steering
        // takes on stores the count with the progress before its request.
        const resumed_stored = if (session.sink.store(resumed_mark)) true else |err| stored: {
            if (err != error.Cancelled) return err;
            debug_trace.logf("session", "event=libfx_journal_resume_store_cancelled session={s} next=progress_barrier", .{session.session_id});
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            session.sink.resumeStoreRefused();
            break :stored false;
        };
        dropLeftTurn(session);
        recovery_resume = .{ .crashes = crashes };
        continued_turn = if (yielded_turn) .yielded else .interrupted;
        // At the crash-loop guard the turn ends with no rerun and no send.
        const rerun_step = if (recovery_rules.stopsTurn(crashes) or !resumed_stored) null else answered_step;
        // Calls the crash left running that the host asked to run again do
        // so before the turn continues, and their results replace the answer
        // that they may have partly run.
        if (rerun_step) |step| if (rerun_count > 0) {
            if (ctx.observer) |observer| observer.beginTurn(recovery_checkpoint.?.user.text, true);
            _ = try session_sink.rerunCalls(alloc, &recovery_checkpoint.?, step, ResumeRerun{
                .ctx = &ctx,
                .cancel_flag = &session.cancel_flag,
                .max_result_bytes = session.turn_settings.max_tool_result_bytes,
                .call_ids = rerun_ids[0..rerun_count],
            }, ctx.observer);
        };
    } else if (prompt_input.continue_recovery and session.sink.keeps(.request_records)) {
        // A native session continues the turn its log left open, as the same turn.
        const found = (try session.sink.interruptedRequest()) orelse return noInterruptedTurn();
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
        // The log holds the turn's own pieces; the continuation writes only the
        // notice, or the whole turn when it asks an open question again (D118).
        try session.sink.store(try session.sink.continueTurn(try session_codec.continuationBase(alloc, &entry.execution), found.crashes));
        continued_turn = if (found.yielded) .yielded else .interrupted;
        recovery_resume = .{ .record = resumeRecord(found.record, found.yielded), .crashes = found.crashes };
    } else if (prompt_input.continue_recovery) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "This session does not support durable recovery",
            },
        };
    } else if (leftTurnEnded(session)) |turn| {
        // A new prompt instead of a resume ends the turn a stop left as
        // interrupted, and one its host cancelled as cancelled.
        try persistAcpHistoryTurn(alloc, session, turn, null, null);
        dropLeftTurn(session);
        session.steering.allowAccepting(state.alloc);
    }

    if (session.sink.keeps(.checkpoints)) {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        // A new turn's first progress records the host's id for it; a
        // resumed turn keeps the id it started with.
        session.sink.turnStarting(prompt_input.turn_id, prompt_input.yield_at_ms);
        // A follow-up's turn places it in its first progress, a barrier. The
        // web core records its acceptance only now.
        if (prompt_input.input_id) |input_id| {
            if (!prompt_input.input_accepted) _ = try session.sink.inputAccepted(prompt_input.text, input_id, .follow_up);
            try session.sink.followUpPlaced(input_id);
        }
    }

    // A saved prompt opens its turn before the model is asked, so a full or
    // read-only disk fails the prompt without a model call, and a journal
    // stores the prompt before the model sees it.
    if (session.sink.keeps(.turns)) {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try session.sink.openTurn();
    }

    var tool_projection = try shell_projection.buildModelToolProjection(alloc, state.cfg.mode_registry, activeToolSet(state), captured_mode, .{
        .permission_mode = captured_permission_mode,
        .permission_rules = session.permission_rules,
        .subagent_available = state.subagent_host != null,
        .questions_answerable = questionsReachClient(state),
        .behind_toolbox = state.toolbox_behind.slice(),
    }, .{ .runner = if (comptime host_target.is_wasm) false else state.sandbox_policy != null });
    scope.tool_projection = &tool_projection;

    const owned_prompt = try alloc.dupe(
        u8,
        if (recovery_checkpoint) |checkpoint| checkpoint.user.text else prompt_text,
    );
    scope.owned_prompt = owned_prompt;

    var skill_catalog: skill_runtime.CatalogLease = if (!state.cfg.minimalKernel()) state.skills.acquireCatalog() else .{};
    if (!state.cfg.minimalKernel()) scope.skill_catalog = &skill_catalog;
    const host_instructions = try client_instructions.compose(
        alloc,
        state.host_instructions,
        session.client_system_prompt,
    );
    scope.host_instructions = host_instructions;
    for (state.context_snapshot.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);

    session.session_rt.setConversationLanguageFromUserMessage(owned_prompt);
    const context_history = try session.session_rt.snapshotHistory(alloc);
    scope.context_history = context_history;
    var context_snapshot = try state.context_snapshot.dupe(alloc);
    scope.context_snapshot = &context_snapshot;
    // The ACP client sends what its person typed. A continued turn keeps the
    // author of the message that opened it, so one a subagent's report opened
    // trusts the user's last request when it starts, never the report, as the
    // report's own turn did (`runReportTurns`).
    const prompt_author: types.MessageAuthor = if (recovery_checkpoint) |checkpoint| checkpoint.user.author else .user;

    const current_images = if (recovery_checkpoint) |checkpoint| checkpoint.user.images else prompt_input.images;
    const authorized_image_catalog = if (recovery_checkpoint != null)
        prior_image_catalog
    else
        try session.session_rt.snapshotImageCatalog(alloc, current_images);
    if (recovery_checkpoint == null) scope.authorized_image_catalog = authorized_image_catalog;

    var sign_in = try TurnSignIn.capture(alloc, state, session);
    scope.sign_in = &sign_in;
    const first_grants = try copySessionGrants(alloc, state, session);
    scope.first_grants = first_grants;
    var job: worker_runtime.QueuedPrompt = .{
        .turn_id = if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else 0,
        .input_id = scope.unused_v2_input_id,
        .prompt = @constCast(owned_prompt),
        .author = prompt_author,
        .images = @constCast(current_images),
        .authorized_image_catalog = authorized_image_catalog,
        .model = session.model,
        .api_key = &.{},
        .provider = session.provider,
        .agent_settings = session.turn_settings,
        .permission_mode = captured_permission_mode,
        .history = context_history,
        .grants = first_grants,
        .context_snapshot = context_snapshot,
        .attached_files = .{
            .targets = prompt_input.targets,
            .omissions = prompt_input.omissions,
            .omission_summary = prompt_input.omission_summary,
        },
        .resumed = .{
            .checkpoint = recovery_checkpoint,
            .request = recovery_resume,
            .stop = continued_turn,
            // An ACP client keeps what the turn sent before it stopped; an
            // engine in a new process says it holds none of it.
            .source_presented = recovery_checkpoint != null and !prompt_input.fresh_output,
        },
    };
    sign_in.apply(&job);

    // A turn whose completions report no tokens sends no `usage_update`.
    session.context_used.store(0, .release);
    var deps = agentRuntimeDeps(&ctx);
    deps.cache_warmer_epoch = sign_in.warming_epoch;
    var dynamic_tool_arena = std.heap.ArenaAllocator.init(alloc);
    scope.dynamic_tool_arena = &dynamic_tool_arena;
    const initial_dynamic_tools = try initialDynamicTools(&ctx, dynamic_tool_arena.allocator());
    var agent_config = buildAgentConfig(state, session, .{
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
    if (comptime !host_target.is_wasm) if (state.cfg.allowsAcpMcp()) if (session.mcp_host) |h| {
        const toolbox_arena = dynamic_tool_arena.allocator();
        agent_config.toolbox_mcp_servers = try h.catalog.serverNames(toolbox_arena);
        agent_config.toolbox_mcp_tools = .{
            .reader = h.catalog.toolNamesReader(),
            .rules = try types.dupePermissionRuleSet(toolbox_arena, permissions.mcpRules(ctx.permissionMode(), session.permission_rules)),
        };
    };
    maybeStartAcpTitleTask(state, session, sign_in, owned_prompt, recovery_checkpoint != null, ctx.observer);
    scope.complete_title_task = true;
    scope.unused_v2_input_id = null;
    const first_turn = agent_runtime.processAgentPrompt(&session.session_rt.agent, &deps, null, .{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = state.hooksRuntime(),
        .trust_required = true,
        .libfx = state.cfg.minimalKernel(),
    }, agent_config, job);
    // The next turn starts the agent's usage over, so this turn's is added to
    // the prompt's now, however it ended. The agent's own count stays as it
    // is: a checkpoint saves it.
    usage_total.add(session.session_rt.agent.turn_usage);
    return endPrompt(state, session, alloc, &ctx, &deps, agent_config, job, usage_total, &prompt_input, &native_taken, first_turn);
}

/// Ends a prompt once its first turn returned `first_turn`. A native resume's
/// stopped turn goes back first, unless the continued turn holds it: a
/// dropped turn's close, a report turn, and the session info all read the
/// history after it. A yielded turn stays open in the log, where its resume
/// reads it, so its copy is freed.
fn endPrompt(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    agent_config: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
    usage_total: *types.Usage,
    prompt_input: *ParsedPromptInput,
    native_taken: *?session_runtime.SessionRuntime.TakenTurn,
    first_turn: anyerror!void,
) !TerminalOutcome {
    if (native_taken.*) |taken| {
        const yielded = if (first_turn) |_| false else |err| err == error.TurnYielded;
        if (ctx.history_committed or yielded) {
            types.freeHistoryTurn(state.alloc, taken.turn);
        } else returnStoppedTurn(state.alloc, session, taken);
        native_taken.* = null;
    }
    first_turn catch |err| {
        if (yieldedTurnStop(err)) |stop| {
            prompt_input.retainImageSnapshots();
            return stop;
        }
        if (err == error.NonInteractivePermissionRequired) {
            ctx.applyRefusalStopReason();
        } else if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) {
            // A cancel that arrived while a journal barrier was pending ends
            // the turn as interrupted, as a cancel anywhere else does.
            ctx.stop_reason = .cancelled;
            // If the commit fails, the turn still ends below.
            commitCancelledJournalTurn(alloc, state.alloc, session, prompt_input) catch |commit_err| {
                debug_trace.logf("session", "event=libfx_journal_interrupted_commit_failed err={t}", .{commit_err});
            };
        } else if (refusesAfterContentFilter(err, ctx.content_filter_diagnostic != null, state.cfg.minimalKernel())) {
            // The turn ends as a failed one does, but the client gets a
            // refusal it can show instead of an error. A turn fx kept ends
            // with end_turn, so ACP keeps it in the next prompt.
            ctx.refuseAfterContentFilter();
            dropRefusedV2Turn(state, session, ctx.stop_reason);
            endJournalTurn(alloc, state.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={t} turn_err={t}", .{ end_err, err });
            };
            return .{ .stop_reason = ctx.stop_reason };
        } else {
            // The turn's own failure is the one to report.
            endJournalTurn(alloc, state.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={t} turn_err={t}", .{ end_err, err });
            };
            dropFailedV2Turn(state, session, err);
            return promptExecutionFailure(alloc, err, session.provider);
        }
    };
    dropRefusedV2Turn(state, session, ctx.stop_reason);
    try endJournalTurn(alloc, state.alloc, session);
    var report_base = job;
    report_base.grants = &.{};
    if (try runReportTurns(state, session, alloc, ctx, deps, agent_config, report_base, usage_total)) |outcome| {
        prompt_input.retainImageSnapshots();
        return outcome;
    }
    prompt_input.retainImageSnapshots();
    completeAcpTitleTask(state, session);
    try sessions.sendActiveSessionInfoUpdate(state, alloc);
    try sessions.sendActiveSessionUsageUpdate(state, alloc);

    // A steer's interrupt the turn finished before reaching is not a cancel.
    if (state.cfg.minimalKernel()) server.releaseSteeringInterrupt(state);
    if (session.cancel_flag.load(.seq_cst)) {
        ctx.stop_reason = .cancelled;
    }

    return .{ .stop_reason = ctx.stop_reason };
}

/// Starts background title generation for a fresh persisted ACP session. The
/// task runs concurrently with the first prompt turn and is applied by
/// `completeAcpTitleTask` before the session info update goes out. The locally
/// derived title remains when generation is skipped or unavailable.
fn maybeStartAcpTitleTask(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    sign_in: TurnSignIn,
    prompt_text: []const u8,
    recovery: bool,
    observer: ?*observation.Observer,
) void {
    // Unit tests share the real provider bundles; never spawn network side
    // calls from a test process. Wiring is covered by e2e mock servers.
    if (comptime @import("builtin").is_test) return;
    if (comptime host_target.is_wasm) return;
    if (!state.session_titles or recovery) return;
    // A prompt cancelled while its MCP tools loaded goes on only to end
    // cancelled, and sends no model request
    // (`tests/e2e/acp.test.ts` "ACP session/cancel ends a prompt as cancelled
    // while it waits on an always-loaded server's tools/list that never answers").
    if (session.cancel_flag.load(.seq_cst)) return;
    if (session.title_task != null) return;
    if (session.session_rt.agent.history.items.len != 0) return;
    const task = createAcpTitleTask(state, session, sign_in, prompt_text, observer) orelse return;
    task.spawn() catch |err| {
        debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={t}", .{err});
        task.destroy();
        return;
    };
    session.title_task = task;
}

/// Builds an unspawned ACP title task from the turn's captured sign-in so
/// background title requests never read live session/server credential fields.
fn createAcpTitleTask(
    state: *server.ServerState,
    session: *const server.ActiveSessionState,
    sign_in: TurnSignIn,
    prompt_text: []const u8,
    observer: ?*observation.Observer,
) ?*session_title_generation.Task {
    const session_id = session.sink.id() orelse return null;
    const call = switch (acpTitleCall(state, session, sign_in)) {
        .ready => |ready| ready,
        .unavailable => return null,
    };
    const excerpt = session_title_generation.promptExcerpt(prompt_text) orelse return null;
    return session_title_generation.Task.create(.{
        .observer = observer,
        .session_id = session_id,
        .model = call.model,
        .prompt_excerpt = excerpt,
        .api_key = if (sign_in.api_key.len > 0) sign_in.api_key else null,
        .gateway_team = sign_in.gateway_team,
        .account_id = sign_in.account_id,
        .credential_source = sign_in.credential_source,
        .reads_shared_sign_in = true,
        .stream_provider = call.stream,
        .gateway_routing = .on(session.provider, session.turn_settings.provider_order, session.turn_settings.provider_strict),
        .reasoning = call.reasoning,
    }) catch null;
}

/// The model and route a title request for the ACP session takes, or why
/// none can go.
const AcpTitleCall = union(enum) {
    ready: struct {
        model: []const u8,
        stream: agent_stream_provider.Provider,
        reasoning: ?types.ReasoningEffort = null,
    },
    unavailable: []const u8,
};

/// What a bare `/rename` does when reading its sign-in failed with `err`: a
/// turn fails on such a sign-in, but `/rename` keeps the title and names the
/// error. A cancelled read is the person's cancel, not a failure
/// (`auth_runtime.prepareCredential`), so the prompt ends cancelled.
fn titleWithoutSignIn(err: anyerror) error{OutOfMemory}!RecentTitle {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => .cancelled,
        error.StartupCredentialMissing, error.ProviderCredentialUnavailable => .{ .kept = .{ .why = session_title_generation.needs_sign_in_text } },
        else => .{ .kept = .{ .why = session_title_generation.needs_sign_in_text, .detail = @errorName(err) } },
    };
}

/// Whether a bare `/rename` sends a title request at all, and so needs the
/// sign-in: a session with no message, or a provider with no title model,
/// keeps its title without one.
pub fn renameAsksModel(state: *server.ServerState, session: *const server.ActiveSessionState) bool {
    return session_title_generation.hasRecentMessages(session.session_rt.agent.history.items) and providerNamesTitles(state, session);
}

/// Whether a prompt sends any model request, and so waits for what one
/// needs, such as the Token Pass answer: a turn and `/compact` do,
/// `/rename <title>` never does, and a bare `/rename` only when it has a
/// sign-in and something to name.
pub fn promptAsksModel(
    state: *server.ServerState,
    session: *const server.ActiveSessionState,
    command: ?PromptCommand,
    launch_sign_in_failure: ?anyerror,
) bool {
    return switch (command orelse return true) {
        .compact => true,
        .rename => false,
        .rename_from_messages => launch_sign_in_failure == null and renameAsksModel(state, session),
    };
}

/// A turn's answer when reading its sign-in failed with `err`: a cancelled
/// read is the person's cancel, not a failure (`auth_runtime.prepareCredential`),
/// so the turn ends cancelled; a missing sign-in is the client's error; any
/// other error is the caller's.
fn turnSignInFailure(alloc: Allocator, err: anyerror, provider: model_provider.ProviderId) !TerminalOutcome {
    if (err == error.Cancelled) return .{ .stop_reason = .cancelled };
    return .{ .rpc_error = server.signInRequiredError(alloc, err, provider) orelse return err };
}

/// Whether the session's provider has a model that writes titles, and a
/// route to send it on.
fn providerNamesTitles(state: *server.ServerState, session: *const server.ActiveSessionState) bool {
    const bundle = state.cfg.provider_set.select(session.provider);
    return bundle.title_model != null and bundle.agent_stream != null;
}

fn acpTitleCall(state: *server.ServerState, session: *const server.ActiveSessionState, sign_in: TurnSignIn) AcpTitleCall {
    const no_model: AcpTitleCall = .{ .unavailable = session_title_generation.no_title_model_text };
    const bundle = state.cfg.provider_set.select(session.provider);
    const provider_title_model = bundle.title_model orelse return no_model;
    // A Token Pass session of a team with Token Pass titles itself with a
    // Token Pass model.
    const title_model = if (session.provider == .gateway)
        token_pass_team.modelForSideCall(.title, session.model, provider_title_model)
    else
        provider_title_model;
    const agent_stream = bundle.agent_stream orelse return no_model;
    // A custom connection may need no key; its adapter checks the one it gets.
    if (sign_in.credential_source != .host_managed and sign_in.credential_source != .configured and sign_in.api_key.len == 0) {
        return .{ .unavailable = session_title_generation.needs_sign_in_text };
    }
    const reasoning = if (session.provider == .gateway)
        session_title_generation.reasoningFor(
            session.provider,
            state.capability_resolver.available(title_model, bundle.fallbackModelCapabilities(title_model)),
        )
    else
        null;
    return .{ .ready = .{ .model = title_model, .stream = agent_stream, .reasoning = reasoning } };
}

/// Gives the title task a short grace after the turn, then installs the
/// generated title unless the session already carries a user-set title. A
/// title still pending after the grace is dropped, and the session keeps the
/// title derived from its first prompt. No-op without a pending task.
fn completeAcpTitleTask(state: *server.ServerState, session: *server.ActiveSessionState) void {
    _ = state;
    const task = session.title_task orelse return;
    session.title_task = null;
    defer task.destroy();
    task.joinOrCancel(&session.cancel_flag, session_title_generation.after_turn_grace_ms);
    if (session.cancel_flag.load(.seq_cst) or task.isCancelled()) {
        debug_trace.logf("session", "event=title_generation_apply result=dropped reason=cancelled session={s}", .{task.session_id});
        return;
    }
    const title = task.takeTitle() orelse return;
    defer mem_utils.free(std.heap.c_allocator, title);
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (session.sink.id()) |stored_id| {
        if (!std.mem.eql(u8, stored_id, task.session_id)) {
            debug_trace.logf("session", "event=title_generation_apply result=dropped reason=session_changed session={s}", .{task.session_id});
            return;
        }
        const installed = session.sink.generatedTitle(session.session_rt.agent.history.items, title) catch |err| {
            debug_trace.logf("session", "event=title_generation_apply result=failed session={s} err={t}", .{ task.session_id, err });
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
    const state: *server.ServerState = @ptrCast(@alignCast(raw.?));
    const subagent_host = state.subagent_host orelse return error.ProviderFailed;
    const alloc = state.alloc;
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const active = if (state.active_session) |*session| session else {
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return error.ProviderFailed;
    };
    const session_id = active.session_id;
    const captured_mode = active.mode;
    // A reload that keeps this child running sets both under this lock, so
    // the turn reads each here once.
    const captured_hooks = active.observer_hooks;
    const captured_host = active.mcp_host;
    // A switch of the provider or the model, which a client may send while this subagent works,
    // sets the route under this lock and frees what it held, so the turn reads a copy.
    var route = ModelRoute.take(alloc, state, active) catch |err| {
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return err;
    };
    // The next prompt gathers the project context again and frees the snapshot this turn would
    // otherwise borrow its bytes from, so the turn holds a copy of its own.
    var project_context = state.context_snapshot.dupe(alloc) catch |err| {
        route.deinit(alloc);
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return err;
    };
    state.subagent_authority_mutex.unlock(io_mod.getIo());
    defer route.deinit(alloc);
    defer project_context.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session_id,
        .captured_mode = captured_mode,
        .captured_permission_mode = admission.permission_mode,
        .captured_mcp_host = .{ .host = captured_host },
        .route = &route,
    };
    defer ctx.deinitPublishedToolCalls();
    var child_bridge: libfx_hooks.Bridge = undefined;
    if (captured_hooks) |hook_config| {
        child_bridge.init(alloc, &state.writer, turn.child_id orelse session_id, message.id, hook_config);
        child_bridge.root_session_id = session_id;
        child_bridge.parent_session_id = admission.parent_id;
        child_bridge.source_session_id = message.source_id;
        child_bridge.work_id = child_bridge.turn_id;
        if (child_bridge.enabled) ctx.observer = &child_bridge.observer;
    }
    var child_projection = shell_projection.buildModelToolProjection(
        alloc,
        state.cfg.mode_registry,
        builtin_tools.advertisement_set,
        captured_mode,
        .{
            .permission_mode = admission.permission_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            // Its questions go to its parent.
            .questions_answerable = true,
            .behind_toolbox = state.toolbox_behind.slice(),
        },
        .{ .runner = if (comptime host_target.is_wasm) false else state.sandbox_policy != null },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(alloc);
    var skill_catalog: skill_runtime.CatalogLease = if (!state.cfg.minimalKernel()) state.skills.acquireCatalog() else .{};
    defer if (!state.cfg.minimalKernel()) skill_catalog.deinit();
    // The run's own route copy is the sign-in its tool context sends, so the
    // context borrows it and nothing is copied or left behind (`route.deinit`
    // zeroes it when the run ends).
    const subagent_sign_in: ToolSignIn = .{
        .api_key = route.api_key,
        .credential_source = route.credential_source,
        .account_id = route.account_id,
        .gateway_team = route.gateway_team,
    };
    return subagent_agent_adapter.run(.{
        .toolbox_behind = child_projection.toolbox_builtins,
        .mcp_tool_names = if (ctx.mcpHost()) |h| h.catalog.toolNamesReader() else null,
        .host = subagent_host,
        .tool_context = ctx.toolContextWithSignIn(subagent_sign_in, &.{}),
        .provider_set = state.cfg.provider_set,
        .system_prompt = state.cfg.prompt_policy.systemPromptFor(state.terminal_ui),
        .model_prompt_overlay = state.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = state.cfg.context_registry,
        .context_enabled = state.context_enabled,
        .project_context = project_context.modelVisibleBytes(),
        .lifecycle_view = state.lifecycle_view,
        .workspace_capture = childCaptureTarget(state),
        .user_hooks = state.hooksRuntime(),
        // The rule keeps only what this run sends: its own copy of the route.
        .route_credential = .{ .context = state, .prepare_fn = childRouteCredential },
        .credential_refresh_after_ms = route.credential_refresh_after_ms,
        .recovery_retry_budget_ms = null,
    }, turn, message, admission, cancel);
}

/// A subagent's route gets its credential by the main agent's rule.
fn childRouteCredential(
    raw: *anyopaque,
    alloc: Allocator,
    transport: @import("../core/auth/oauth_transport.zig").Provider,
    provider: model_provider.ProviderId,
    copy: subagent_agent_adapter.CredentialInUse,
) subagent_agent_adapter.RouteCredentialError!?credentials.Credential {
    const state: *server.ServerState = @ptrCast(@alignCast(raw));
    return server.prepareChildCredentialForRoute(state, alloc, transport, provider, copy);
}

fn refreshProjectContext(
    state: *server.ServerState,
    alloc: Allocator,
    session: ?*server.ActiveSessionState,
) context_contract.ProviderError!void {
    {
        // A subagent's turn copies the snapshot under this lock when it starts, so what this frees
        // is nobody's but the server's.
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        state.context_snapshot.deinit(alloc);
    }
    if (!state.context_enabled) return;

    // The session's InstructionsLoaded hooks decide each instruction file, once per session and stamp.
    var instructions: runtime_user_hooks.InstructionFilterState = .{
        .lifecycle = if (session) |active| server.connectionLifecycle(state, active, alloc) else null,
    };
    const read_rules: ?permissions.InstructionReadRules = if (session) |active| .{
        .mode = active.permission_mode,
        .rules = active.permission_rules,
        .workspace_root = state.workspace_root,
    } else null;
    const gathered = state.cfg.context_registry.gatherDefaultSnapshot(alloc, .{
        .workspace_root = state.workspace_root,
        .access_scope = state.workspace_access.scope(state.workspace_root),
        .context_limits = state.context_limits,
        .instruction_filter = instructions.filter(),
        .read_policy = if (read_rules) |*rules| rules.policy() else null,
    }) catch |err| {
        debug_trace.logf("context", "acp gather failed err={t}", .{err});
        return err;
    };
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    state.context_snapshot = gathered;
}

/// Host tools plus every tool of the session's always-loaded MCP servers, so
/// client-provided tools stay callable on each turn without a search. The
/// result is allocated in `arena`, which must outlive the turn.
fn initialDynamicTools(
    ctx: *AcpContext,
    arena: Allocator,
) ![]const agent_stream_provider.DynamicFunctionTool {
    const host_tools = ctx.state.host_tools.dynamic_tools;
    if (comptime host_target.is_wasm) return host_tools;
    const session = if (ctx.state.active_session) |*active| active else return host_tools;
    const session_mcp_host = if (ctx.state.cfg.allowsAcpMcp()) session.mcp_host else null;
    const loaded = if (session_mcp_host) |h| h.catalog.snapshotAlwaysLoadedTools(
        arena,
        permissions.mcpRules(ctx.permissionMode(), session.permission_rules),
        ctx.state.context_limits,
        .unrestricted,
        &session.cancel_flag,
    ) catch |err| {
        // The prompt's cancel came before the servers' tools loaded. The
        // turn goes on with the host's tools and ends at its first cancel
        // check, so the prompt ends cancelled, as a cancel anywhere else
        // ends it, and its open turn closes the same way (RULES D6).
        if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) return host_tools;
        return err;
    } else return host_tools;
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
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    sections: AgentConfigSections,
) agent_runtime.Config {
    return .{
        .system_prompt = state.cfg.prompt_policy.systemPromptFor(state.terminal_ui),
        .host_instructions = sections.host_instructions,
        .model_prompt_overlay = state.cfg.prompt_policy.modelPromptOverlay(session.model),
        .skill_catalog = sections.skill_catalog,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .advertised_tool_names = sections.advertised_tool_names,
        .advertised_functions = sections.advertised_functions,
        .initial_dynamic_tools = sections.initial_dynamic_tools orelse state.host_tools.dynamic_tools,
        .provider_capabilities = state.cfg.provider_set.select(session.provider).capabilities,
        .custom_tool_guidance = sections.custom_tool_guidance,
        .agent_step_limit = session.agent_step_limit,
        .cancel_flag = &session.cancel_flag,
        .recovery_retry_budget_ms = null,
        .workspace_root = state.workspace_root,
        .access_scope = state.workspace_access.scope(state.workspace_root),
        .enforce_response_language = !state.cfg.minimalKernel(),
        .context_limits = state.context_limits,
    };
}

test "libfx inline prompt source references survive capture without a filesystem" {
    const alloc = std.testing.allocator;
    var parsed = try parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\"}]}", 1, null);
    defer parsed.deinit(alloc);
    try parsed.captureImagesInline(alloc);
    try std.testing.expectEqual(@as(usize, 1), parsed.images.len);
    try std.testing.expectEqualStrings("host:original", parsed.images[0].source_ref.?);
    try std.testing.expect(parsed.images[0].inline_data == null);
    try std.testing.expect(parsed.images[0].snapshot_path == null);
    try std.testing.expectEqualStrings("[Image #1]", parsed.text);

    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"bad\\nref\"}]}", 1, null));
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"text/plain\",\"sourceRef\":\"host:original\"}]}", 1, null));
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\",\"data\":\"Zh==\"}]}", 1, null));

    var attachments = TestAttachmentStore{ .id = 3, .bytes = "unused" };
    var with_store = try parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\"}]}", 1, attachments.store());
    defer with_store.deinit(alloc);
    try with_store.captureImagesInline(alloc);
    try std.testing.expectEqualStrings("host:original", with_store.images[0].source_ref.?);
    try std.testing.expectEqual(@as(usize, 0), attachments.taken);
}

const PendingPromptImage = struct {
    id: usize,
    bytes: []u8,
    media_type: []u8,
    source_ref: ?[]u8 = null,
    /// The name the host stored the bytes under before it sent them.
    stored_name: ?session_codec.ImageName = null,

    fn deinit(self: *PendingPromptImage, alloc: Allocator) void {
        mem_utils.free(alloc, self.bytes);
        mem_utils.free(alloc, self.media_type);
        if (self.source_ref) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

/// The latest time a host may give, in milliseconds since the epoch: the
/// largest integer a JavaScript number holds exactly.
const max_host_time_ms: i64 = (1 << 53) - 1;

const ParsedPromptInput = struct {
    text: []u8,
    continue_recovery: bool = false,
    /// A resume whose host stopped the turn itself, as a close or a deadline
    /// cut-off (`_meta.fx.hostStopped`).
    host_stopped: bool = false,
    /// A resume of a turn its host cancelled (`_meta.fx.cancelled`), such as
    /// a durable session whose stored cancel the engine never heard: it ends
    /// the turn as cancelled and sends nothing.
    resume_cancelled: bool = false,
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
            mem_utils.free(alloc, images);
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
            mem_utils.free(alloc, images);
        }
        for (self.pending_images, 0..) |pending, index| {
            var attachment = if (pending.bytes.len == 0) ref: {
                if (pending.source_ref == null or !image_data.supportedMediaType(pending.media_type)) return error.InvalidPromptImage;
                const path = try alloc.print(image_attachments.inline_image_path_prefix ++ "{d}", .{pending.id});
                errdefer mem_utils.free(alloc, path);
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

    /// Tells the session's store which captured images the host stored
    /// before it sent them, so its events name them. `captureImagesInline`
    /// keeps the order.
    fn noteStoredImages(self: *const ParsedPromptInput, sink: session_sink.SessionSink) Allocator.Error!void {
        std.debug.assert(self.images.len == self.pending_images.len);
        for (self.images, self.pending_images) |image, pending| {
            const name = pending.stored_name orelse continue;
            try sink.promptImageStored(image, name);
        }
    }

    fn retainImageSnapshots(self: *ParsedPromptInput) void {
        self.retain_image_snapshots = true;
    }

    fn deinit(self: *ParsedPromptInput, alloc: Allocator) void {
        mem_utils.free(alloc, self.text);
        if (self.input_id) |id| mem_utils.free(alloc, id);
        if (self.turn_id) |id| mem_utils.free(alloc, id);
        for (self.rerun_call_ids) |id| mem_utils.free(alloc, id);
        if (self.rerun_call_ids.len > 0) mem_utils.free(alloc, self.rerun_call_ids);
        for (self.targets) |target| mem_utils.free(alloc, @constCast(target.path));
        if (self.targets.len > 0) mem_utils.free(alloc, self.targets);
        for (self.omissions) |omission| mem_utils.free(alloc, @constCast(omission.source));
        if (self.omissions.len > 0) mem_utils.free(alloc, self.omissions);
        for (self.pending_images) |*pending| pending.deinit(alloc);
        if (self.pending_images.len > 0) mem_utils.free(alloc, self.pending_images);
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

/// Decodes a standard ACP image block's canonical base64 `data`. Caller owns
/// the returned bytes.
fn decodePromptImageData(alloc: Allocator, data_value: std.json.Value) ![]u8 {
    if (data_value != .string) return error.InvalidPromptImage;
    const decoder = @import("../core/shared/base64_decode.zig").standard;
    const decoded_len = decoder.calcSizeForSlice(data_value.string) catch
        return error.InvalidPromptImage;
    if (decoded_len == 0) return error.InvalidPromptImage;
    if (decoded_len > image_attachments.max_image_bytes) {
        return error.ImageTooLarge;
    }
    if (std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(decoded_len) != data_value.string.len) {
        return error.InvalidPromptImage;
    }
    const decoded = try alloc.alloc(u8, decoded_len);
    errdefer mem_utils.free(alloc, decoded);
    // The standard decoder rejects non-zero padding bits, so canonical
    // validation needs no second encoded buffer.
    decoder.decode(decoded, data_value.string) catch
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
        mem_utils.free(alloc, bytes);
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
        for (ids.items) |id| mem_utils.free(alloc, id);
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

fn parsePromptInputWithFirstImageId(
    alloc: Allocator,
    params_json: []const u8,
    first_image_id: usize,
    attachments: ?host_attachments.Store,
) !ParsedPromptInput {
    if (first_image_id == 0) return error.InvalidImageId;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params_json, .{}) catch
        return .{ .text = try alloc.dupe(u8, "") };
    defer mem_utils.deinitParsed(parsed);

    if (parsed.value != .object) return .{ .text = try alloc.dupe(u8, "") };

    const continue_recovery = acp_types.fxMetaBool(parsed.value.object, "continueRecovery") orelse false;
    const host_stopped = acp_types.fxMetaBool(parsed.value.object, "hostStopped") orelse false;
    const resume_cancelled = continue_recovery and (acp_types.fxMetaBool(parsed.value.object, "cancelled") orelse false);
    const fresh_output = acp_types.fxMetaBool(parsed.value.object, "freshOutput") orelse false;
    const input_id: ?[]const u8 = if (acp_types.fxMetaField(parsed.value.object, "inputId")) |value|
        if (value == .string and libfx_steering.validInputId(value.string)) value.string else null
    else
        null;
    const input_accepted = acp_types.fxMetaBool(parsed.value.object, "inputAccepted") orelse false;
    const turn_id: ?[]const u8 = if (acp_types.fxMetaField(parsed.value.object, "turnId")) |value|
        if (value == .string and libfx_steering.validInputId(value.string)) value.string else null
    else
        null;
    const rerun_value = acp_types.fxMetaField(parsed.value.object, "rerun");
    // A JavaScript host gives a time it can hold as a number.
    const yield_at_ms: ?i64 = if (acp_types.fxMetaInteger(parsed.value.object, "yieldAt")) |ms|
        if (ms > 0 and ms <= max_host_time_ms) ms else null
    else
        null;

    const prompt_arr = parsed.value.object.get("prompt") orelse
        return .{ .text = try alloc.dupe(u8, ""), .continue_recovery = continue_recovery, .host_stopped = host_stopped, .resume_cancelled = resume_cancelled, .fresh_output = fresh_output };
    if (prompt_arr != .array) return .{ .text = try alloc.dupe(u8, ""), .continue_recovery = continue_recovery, .host_stopped = host_stopped, .resume_cancelled = resume_cancelled, .fresh_output = fresh_output };

    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(alloc);
    var targets: std.ArrayList(context_contract.ApplicableTarget) = .empty;
    defer {
        for (targets.items) |target| mem_utils.free(alloc, @constCast(target.path));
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
        for (omissions.items) |omission| mem_utils.free(alloc, @constCast(omission.source));
        omissions.deinit(alloc);
    }

    for (prompt_arr.array.items) |block| {
        if (block != .object) continue;
        const block_type = block.object.get("type") orelse continue;
        if (block_type != .string) continue;

        if (std.mem.eql(u8, block_type.string, "text")) {
            if (block.object.get("text")) |text_val| {
                if (text_val == .string) {
                    if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
                    try text_buf.appendSlice(alloc, text_val.string);
                }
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
            const decoded = if (acp_types.fxMetaField(block.object, "attachment")) |attachment| bytes: {
                if (block.object.get("data") != null) return error.InvalidPromptImage;
                break :bytes try takePromptImageAttachment(alloc, attachments, attachment);
            } else if (block.object.get("data")) |data_value|
                try decodePromptImageData(alloc, data_value)
            else bytes: {
                if (source_ref_value == null or !image_data.supportedMediaType(media_type_value.string)) return error.InvalidPromptImage;
                break :bytes try alloc.alloc(u8, 0);
            };
            errdefer mem_utils.free(alloc, decoded);
            // A host with an image store names the bytes it stored first.
            const stored_name: ?session_codec.ImageName = if (acp_types.fxMetaField(block.object, "stored")) |value| name: {
                if (value != .string or decoded.len == 0) return error.InvalidPromptImage;
                break :name session_codec.imageName(value.string) orelse return error.InvalidPromptImage;
            } else null;

            const image_id = std.math.add(usize, first_image_id, pending_images.items.len) catch
                return error.ImageIdOverflow;
            if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
            var placeholder: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinit_writer_allocating(&placeholder);
            try image_attachments.writeImagePlaceholder(&placeholder.writer, image_id);
            try text_buf.appendSlice(alloc, placeholder.writer.buffered());

            const media_type = try alloc.dupe(u8, media_type_value.string);
            errdefer mem_utils.free(alloc, media_type);
            const source_ref = if (source_ref_value) |value| try alloc.dupe(u8, value) else null;
            errdefer if (source_ref) |value| mem_utils.free(alloc, value);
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
                            errdefer mem_utils.free(alloc, path);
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
                                    errdefer mem_utils.free(alloc, source);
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
                        if (text_val == .string) {
                            if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
                            if (uri.len > 0) {
                                try text_buf.appendSlice(alloc, "File: ");
                                try text_buf.appendSlice(alloc, uri);
                                try text_buf.append(alloc, '\n');
                            }
                            try text_buf.appendSlice(alloc, text_val.string);
                        }
                    }
                }
            }
        }
    }

    var result = ParsedPromptInput{
        .text = try alloc.dupe(u8, text_buf.items),
        .continue_recovery = continue_recovery,
        .host_stopped = host_stopped,
        .resume_cancelled = resume_cancelled,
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
    defer mem_utils.free(alloc, decoded_storage);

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
fn acpCacheWarmer(state: *server.ServerState, session: *server.ActiveSessionState) ?*@import("../core/agent/runtime/cache_warmer.zig").Warmer {
    if (comptime @import("builtin").is_test or host_target.is_wasm) return null;
    if (state.cfg.minimalKernel() or !state.cache_warming) return null;
    return session.session_rt.cacheWarmer();
}

fn agentRuntimeDeps(ctx: *AcpContext) agent_runtime.AgentRuntimeDeps {
    const session = if (ctx.state.active_session) |*active| active else unreachable;
    session.capture_home = if (!ctx.state.workspace_capture)
        null
    else if (server.sessionsStore(ctx.state)) |store|
        store.home
    else
        null;
    var deps: agent_runtime.AgentRuntimeDeps = .{
        .ctx = @ptrCast(ctx),
        .observer = ctx.observer,
        .agent_stream_provider = webModelStream(ctx, server.streamProviderFor(ctx.state, ctx.state.active_session.?.provider)),
        .report_usage = reportUsage,
        .flush_assistant_stream_per_content_chunk = host_target.is_wasm,
        .render_assistant_text = false,
        .tool_registry = ctx.toolRegistry(),
        .context_registry = ctx.state.cfg.context_registry,
        .context_enabled = ctx.state.context_enabled,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeSteeringBoundary,
        .turn_handed_off = turnHandedOff,
        // The web core's host keeps its steering queue, so the core asks it
        // while a reply streams whether a steer should cut it short.
        .cooperative_transport_pulse = if (comptime host_target.is_wasm) .{ .ctx = @ptrCast(ctx), .run = pulseHostSteering } else null,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .snapshot_root_permission_mode = snapshotSessionPermissionMode,
        .instruction_read_allowed = if (ctx.state.cfg.allowsNativeTools()) instructionReadAllowed else null,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = if (ctx.state.cfg.allowsNativeTools()) resolveToolActionDisplayTarget else null,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .mcp_permission_for_call = mcpPermissionForCall,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .publish_deferred_tool_completion = publishDeferredToolCompletion,
        .propagate_history_turn = propagateHistoryTurn,
        .append_turn_piece = if (session.sink.keeps(.turn_pieces)) SessionCallbacks.turnProgress else null,
        // ACP leaves a refused or failed turn out of the history, and the host
        // that holds the turn ends it: a libfx journal in `endJournalTurn`, and
        // native `fx acp`'s v2 log in `dropRefusedV2Turn` and `dropFailedV2Turn`
        // (`tests/tla/acp/AcpStopReasons.tla` dropped_failure).
        .session_log_turns = false,
        .record_usage = if (session.sink.keeps(.usage)) SessionCallbacks.replyUsage else null,
        .cache_warmer = acpCacheWarmer(ctx.state, session),
        .cache_warmer_epoch = session.session_rt.warmingEpoch(),
        .save_prompt_images = if (session.sink.keeps(.prompt_images)) SessionCallbacks.promptImages else null,
        .start_workspace_capture = if (comptime !turn_capture.supported) null else if (session.sink.keeps(.workspace_captures) and session.capture_home != null) startWorkspaceCapture else null,
        .reach_workspace = if (comptime !turn_capture.supported) null else if (session.sink.keeps(.workspace_captures) and session.capture_home != null) reachWorkspace else null,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .turn_cancel = .{ .marks = &session.turn_marks, .turn = session.prompt_turn },
        .recovery_checkpoint = if (session.sink.keeps(.checkpoints))
            .{
                .set = SessionCallbacks.requestCheckpoint,
                .clear = SessionCallbacks.checkpointCleared,
            }
        else
            null,
        .propagate_grant = retainAcpGrant,
        // Bound whenever the client advertised session.compaction or can show
        // a completion notice/line (non-libfx ACP clients).
        .compaction_activity = if (ctx.state.client_compaction or !ctx.state.cfg.minimalKernel()) .{
            .begin = compactionBegin,
            .running = compactionRunning,
            .settle = compactionSettle,
        } else null,
        .push_event = pushEvent,
        .push_text = pushText,
        .push_reasoning_delta = pushReasoningDelta,
        .push_route_recovery_status = pushRouteRecoveryStatus,
        .save_route_recovery_status = SessionCallbacks.routeRecoveryStatus,
        .save_recovery_record = if (session.sink.keeps(.request_records)) SessionCallbacks.requestRecord else null,
        .sync_session_log = if (session.sink.keeps(.request_records)) SessionCallbacks.syncWritten else null,
        .push_tool_lifecycle = pushToolLifecycle,
        .push_system_notice = pushSystemNotice,
        .push_turn_failure_notice = pushTurnFailureNotice,
        .push_hook_notice = pushHookNotice,
        .push_context_notice = pushContextNotice,
        .skill_description_notices = .trace,
        // The same path: once per session, as a notice where the client shows them.
        .push_session_notice = pushSessionNotice,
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
    if (ctx.state.cfg.allowsNativeTools()) deps.release_agent_terminal_lease = releaseAgentTerminalLease;
    return deps;
}

/// The permission mode at this tool step, so a mode the client chose during
/// the turn applies at its next one (`AcpContext.permissionMode`).
fn snapshotSessionPermissionMode(raw_ctx: *anyopaque) PermissionMode {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.permissionMode();
}

/// Drains steering at a turn boundary. ACP clients steer by sending
/// `session/prompt` with `_meta.fx.steer` during a turn; each delivered message
/// is replayed as a user message where it joined the turn. A cancelled ACP
/// turn stops instead of continuing with queued steering, and the steering
/// prompt responses report what was dropped. A libfx turn continues past a
/// cancel only when a steer interrupted its reply; after a user cancel it
/// takes nothing, and its end hands back what was still queued.
fn takeSteeringBoundary(
    raw_ctx: *anyopaque,
    arena: Allocator,
    _: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (kind == .release) {
        // As on native: the turn takes nothing here, and a user cancel stays.
        server.releaseSteeringInterrupt(ctx.state);
        return .none;
    }
    // Only `runReportTurns` sets `pending_report_batch_author`, and it returns
    // early when `allowsNativeTools()` is false (constant false in libfx
    // builds, keeping `QueuedReportBatch` out of `fx-core.wasm` and the addon).
    if (ctx.state.cfg.allowsNativeTools()) if (kind == .model) if (ctx.pending_report_batch_author) |author| {
        var drained = try server.takeQueuedReportContinuations(ctx.state, arena, author);
        defer drained.batch.deinit(std.heap.c_allocator);
        ctx.pending_report_batch_author = null;
        if (drained.messages.len > 0) {
            for (drained.batch.slice()) |*entry| ctx.emitReportDelivery(entry);
            return .{ .continue_turn = drained.messages };
        }
    };
    const close_if_empty = kind == .finalizing;
    if (comptime host_target.is_wasm) {
        server.noteSteeringBoundary(ctx.state);
        // The host closes its steering when the user cancels the turn, which
        // wins over a steer's interrupt. A handoff ends the turn here.
        const host_steering = js_host_steering.state();
        if (host_steering == .open and host_steering.open.handoff) {
            // As on native: a handoff's interrupt is spent and the turn ends.
            server.noteHostSteeringHandoff(ctx.state);
            if (kind != .cancelled) {
                // The turn ends with its reply, so the interrupt stops none of its Stop hooks.
                server.releaseSteeringInterrupt(ctx.state);
                return .handoff;
            }
            _ = server.takeSteeringInterrupt(ctx.state);
            return .interrupt;
        }
        // The host closed its steering for a user cancel, which the turn
        // learns here or at a pulse: the cancel's journal mark goes before
        // the turn's end, as the native reader writes it.
        if (kind == .cancelled and host_steering == .closed and !ctx.closed_host_steering) {
            hearHostUserCancel(ctx.state);
        }
        const steered = kind == .cancelled and host_steering != .closed and
            server.takeSteeringInterrupt(ctx.state) != null;
        const taken = try js_host_steering.takeAll(arena);
        if (taken.len > 0) {
            // As on native, an interrupt this boundary beat is spent here.
            if (kind != .cancelled) server.releaseSteeringInterrupt(ctx.state);
            try acceptHostSteering(ctx, taken);
            const messages = try arena.alloc(worker_runtime.SteeringMessage, taken.len);
            for (taken, messages) |entry, *message| {
                message.* = .{ .text = entry.text };
                try publishSteeringReplay(ctx, entry.text, null, entry.id);
            }
            return .{ .continue_turn = messages };
        }
        if (steered) return .{ .continue_turn = &.{} };
        if (close_if_empty) {
            ctx.closed_host_steering = true;
            js_host_steering.close();
        }
        return if (kind == .cancelled) .interrupt else .none;
    }
    const kernel = ctx.state.cfg.minimalKernel();
    if (kind == .cancelled and !kernel) return .interrupt;
    if (kind == .cancelled) {
        // A user cancel ends the turn, and so does a handoff's interrupt.
        const interrupt = server.takeSteeringInterrupt(ctx.state) orelse return .interrupt;
        if (interrupt == .handoff) return .interrupt;
    } else if (kernel and server.steeringHandoffPending(ctx.state)) {
        // A steer that cannot join the turn runs next: the turn ends here, and
        // its end hands back the steering it did not take. The turn ends with
        // its reply, so a steer's interrupt stops none of its Stop hooks.
        server.releaseSteeringInterrupt(ctx.state);
        return .handoff;
    }
    // ACP keeps accepting steering until the turn has fully returned: a
    // pending subagent can continue a turn past its final boundary, and a
    // steering prompt that arrives after input closes joins the worker from
    // the connection reader, which must never wait on work that needs it.
    const drained = try server.takeSteering(ctx.state, arena, close_if_empty and kernel);
    // A steer's interrupt continues the turn even when the steer was
    // withdrawn meanwhile: the cut-off request goes out again.
    if (drained.texts.len == 0) return if (kind == .cancelled) .{ .continue_turn = &.{} } else .none;
    try noteJournalPlacement(ctx, drained.input_ids);
    // A steer's interrupt that a later boundary beat is spent with its steer.
    if (kernel and kind != .cancelled) server.releaseSteeringInterrupt(ctx.state);
    // Steering shows where it joined the turn, a libfx steer by its input id.
    for (drained.texts, drained.request_ids, 0..) |text, request_id, index| {
        const input_id: ?[]const u8 = if (index < drained.input_ids.len) drained.input_ids[index] else null;
        try publishSteeringReplay(ctx, text, request_id, input_id);
    }
    // An ACP client's steering is the user's own.
    const messages = try arena.alloc(worker_runtime.SteeringMessage, drained.texts.len);
    for (drained.texts, messages, 0..) |text, *message, index| {
        const v2_input_id: ?u64 = if (index < drained.v2_input_ids.len) drained.v2_input_ids[index] else null;
        message.* = .{ .text = text, .input_id = v2_input_id };
    }
    return .{ .continue_turn = messages };
}

test "takeSteeringBoundary drains pending report continuations as intact child frames once" {
    const agent_frame = @import("../core/shared/agent_frame.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const prompt_alloc = std.heap.c_allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    state.active_session.?.steering.open(alloc);

    const frames = [_][]const u8{
        agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w1\",\"outcome\":\"completed\",\"output\":\"one\"}\n",
        agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c2\",\"work_id\":\"w2\",\"outcome\":\"completed\",\"output\":\"two\"}\n",
        agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c3\",\"work_id\":\"w3\",\"outcome\":\"completed\",\"output\":\"three\"}\n",
    };
    for (frames) |frame| {
        const text = try prompt_alloc.dupe(u8, frame);
        errdefer prompt_alloc.free(text);
        try state.worker.postMail(prompt_alloc, .{
            .prompt = text,
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .ask,
            .history = &.{},
            .grants = &.{},
            .author = .child,
            .mail = .report,
        });
    }

    var lead = server.takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
    defer lead.deinit(prompt_alloc);
    try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
    try std.testing.expect(!state.worker.isProcessing());

    const lead_sender = (try agent_frame.reportSender(alloc, lead.prompt.prompt)) orelse return error.TestExpectedReportSender;
    defer lead_sender.deinit();
    try std.testing.expectEqualStrings("c1", lead_sender.value.child_id);
    try std.testing.expectEqualStrings("w1", lead_sender.value.work_id);

    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    ctx.pending_report_batch_author = lead.prompt.author;
    defer ctx.pending_report_batch_author = null;

    for ([_]usize{ 0, 1, 2 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, takeSteeringBoundary(@ptrCast(&ctx), failing.allocator(), 0, .model));
        try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
    }

    const first = try takeSteeringBoundary(@ptrCast(&ctx), alloc, 0, .model);
    const messages = switch (first) {
        .continue_turn => |items| items,
        else => return error.TestExpectedContinueTurn,
    };
    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqual(types.MessageAuthor.child, messages[0].author);
    try std.testing.expectEqual(types.MessageAuthor.child, messages[1].author);
    try std.testing.expect(ctx.pending_report_batch_author == null);
    try std.testing.expectEqual(@as(usize, 0), state.worker.queuedPromptCount());

    const second_sender = (try agent_frame.reportSender(alloc, messages[0].text)) orelse return error.TestExpectedReportSender;
    defer second_sender.deinit();
    try std.testing.expectEqualStrings("c2", second_sender.value.child_id);
    try std.testing.expectEqualStrings("w2", second_sender.value.work_id);
    const third_sender = (try agent_frame.reportSender(alloc, messages[1].text)) orelse return error.TestExpectedReportSender;
    defer third_sender.deinit();
    try std.testing.expectEqualStrings("c3", third_sender.value.child_id);
    try std.testing.expectEqualStrings("w3", third_sender.value.work_id);

    if (comptime !host_target.is_wasm) {
        try std.testing.expect((try takeSteeringBoundary(@ptrCast(&ctx), alloc, 0, .model)) == .none);
    }
}

/// The host closes steering when the user cancels the turn, and the
/// `session/cancel` it also sends waits on stdin until the prompt returns.
/// Between sends nothing else carries the cancel, so a retry wait would sit
/// it out. A host that never opened steering never closes it this way.
fn cancelOnHostSteeringClosed(ctx: *AcpContext) void {
    if (!ctx.saw_host_steering_open or ctx.closed_host_steering) return;
    const session = if (ctx.state.active_session) |*active| active else return;
    const already_cancelled = session.cancel_flag.load(.seq_cst);
    hearHostUserCancel(ctx.state);
    if (already_cancelled) return;
    debug_trace.eventf("interrupt", "cancel_requested", .{}, "source=host_steering_closed", .{});
}

/// The web core reads no ACP message while a prompt runs, so it hears the
/// user's cancel as closed host steering and does what the native reader's
/// `server.handleCancel` does. The cancel's journal mark goes first, so the
/// turn's end comes after it (`server.markCancelling`). The turn's steering
/// learns that the user cancelled, so a handoff it noted earlier does not
/// save the turn as a handoff (`sdk/tests/test-core-steering-tools.mjs`
/// handoffThenCancel).
fn hearHostUserCancel(state: *server.ServerState) void {
    const session = if (state.active_session) |*active| active else return;
    server.markCancelling(session);
    session.turn_cancel.store(true, .seq_cst);
    session.cancel_flag.store(true, .seq_cst);
    if (state.cfg.minimalKernel()) session.steering.cancelForUser(&session.cancel_flag);
}

/// The turn's model stream: on the web core, `WebModelStream` over `inner`.
fn webModelStream(ctx: *AcpContext, inner: agent_stream_provider.Provider) agent_stream_provider.Provider {
    if (comptime !host_target.is_wasm) return inner;
    ctx.web_model_stream = .{ .inner = inner, .ctx = ctx };
    return ctx.web_model_stream.provider();
}

/// The web core's model stream. Its host closes steering and aborts the open
/// request in one step when the user cancels, so the read fails before any
/// pulse sees the closed steering. A read that fails as cancelled while the
/// host's steering is closed is that cancel: the turn's mark and cancel flags
/// go before the error does, so the turn ends cancelled, not as a finished
/// turn with an empty reply (`tests/tla/sdk/CancelMark.tla`
/// `HearAtAbortedRead`). A cancel a pulse already took for the closed
/// steering is taken again at no cost, as every pulse does while steering is
/// closed: the journal keeps one mark and the flags stay set. A read that
/// fails for another reason, or while steering is open, such as one the
/// host's own fetch aborts, fails as before (`sdk/tests/test-journal.mjs` "a
/// model read the host's own fetch aborts while steering is open, or a
/// network fault, ends as before, with no cancel mark").
const WebModelStream = struct {
    inner: agent_stream_provider.Provider,
    ctx: *AcpContext,

    fn provider(self: *WebModelStream) agent_stream_provider.Provider {
        var wrapped = self.inner;
        wrapped.context = self;
        wrapped.stream_fn = stream;
        if (self.inner.build_request_fn != null) wrapped.build_request_fn = buildRequest;
        return wrapped;
    }

    fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        const self: *WebModelStream = @ptrCast(@alignCast(raw.?));
        return self.inner.stream(alloc, request) catch |err| {
            if (err == error.Cancelled and js_host_steering.state() == .closed) cancelOnHostSteeringClosed(self.ctx);
            return err;
        };
    }

    fn buildRequest(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.RequestData) anyerror![]u8 {
        const self: *WebModelStream = @ptrCast(@alignCast(raw.?));
        return self.inner.build_request_fn.?(self.inner.context, alloc, request);
    }
};

/// The web core's cooperative pulse while a model reply streams: steering its
/// host holds interrupts the reply under the same rule as the native kernel's.
fn pulseHostSteering(raw_ctx: *anyopaque) anyerror!void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    switch (js_host_steering.state()) {
        .closed => cancelOnHostSteeringClosed(ctx),
        .open => |open| {
            ctx.saw_host_steering_open = true;
            if (open.handoff) {
                server.noteHostSteeringHandoff(ctx.state);
            } else if (server.claimHostSteeringInterrupt(ctx.state, open.queued)) {
                debug_trace.logf("acp", "host steering interrupts the streaming reply queued={d}", .{open.queued});
            }
        },
    }
}

/// The next progress of a session whose store keeps where inputs go places
/// the inputs a boundary took.
fn noteJournalPlacement(ctx: *AcpContext, input_ids: []const ?[]u8) !void {
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!session.sink.keeps(.input_placement)) return;
    for (input_ids) |maybe_id| {
        const id = maybe_id orelse continue;
        try session.sink.inputsPlaced(&.{id});
    }
}

/// The web core takes steering from the host at a boundary, so a session
/// whose store keeps where inputs go records each input as accepted when it
/// arrives, and the next progress places it in the same barrier.
fn acceptHostSteering(ctx: *AcpContext, taken: []const js_host_steering.Taken) !void {
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!session.sink.keeps(.input_placement)) return;
    for (taken) |entry| {
        const id = entry.id orelse continue;
        _ = try session.sink.inputAccepted(entry.text, id, .steer);
        try session.sink.inputsPlaced(&.{id});
    }
}

fn publishSteeringReplay(ctx: *AcpContext, text: []const u8, request_id: ?jsonrpc.RequestId, input_id: ?[]const u8) !void {
    var message_id_storage: acp_types.MessageIdBuffer = undefined;
    const message_id = acp_types.generateMessageId(&message_id_storage);
    var update: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer mem_utils.deinit_writer_allocating(&update);
    try update.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(ctx.session_id, &update.writer);
    try update.writer.writeAll(",\"update\":");
    try acp_types.writeSteeringUserMessageChunk(&update.writer, message_id, text, request_id, input_id);
    try update.writer.writeByte('}');
    try ctx.state.writer.writeNotification(ctx.alloc, "session/update", update.written());
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var sign_in = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&sign_in);
    return tool_runtime.release_agent_terminal_lease(try ctx.toolContext(sign_in.allocator()), session_id);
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
    // The server refuses a team change during a request, so the request
    // keeps its team.
    const token = (try server.refreshModelCredential(
        @ptrCast(ctx.state),
        alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    return .{ .token = token };
}

/// The prompt's session while it is still the active one.
fn promptSession(ctx: *AcpContext) ?*server.ActiveSessionState {
    const active = if (ctx.state.active_session) |*session| session else return null;
    return if (std.mem.eql(u8, active.session_id, ctx.session_id)) active else null;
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
    return ctx.capabilityResolver().downFailure();
}

fn resolveModelCapabilities(
    raw_ctx: *anyopaque,
    _: Allocator,
    model: []const u8,
) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return .{};
    const route = ctx.routeView(session);
    const bundle = ctx.state.cfg.provider_set.select(route.provider);
    var sign_in_arena = std.heap.ArenaAllocator.init(ctx.state.alloc);
    defer mem_utils.deinit_arena_ref(&sign_in_arena);
    const sign_in = ctx.toolSignIn(sign_in_arena.allocator()) catch |err| {
        debug_trace.logf("acp", "event=model_capabilities_fallback reason=sign_in_copy_failed err={t}", .{err});
        return bundle.fallbackModelCapabilities(model);
    };
    return ctx.capabilityResolver().resolveWithin(
        ctx.state.alloc,
        bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model),
        .{
            .access = credentials.catalogAccessForCredentialAndAccount(
                sign_in.credential_source,
                sign_in.api_key,
                sign_in.gateway_team,
                sign_in.account_id,
            ),
            .endpoint = ctx.state.cfg.gateway_models_path,
            .cancel_flag = &session.cancel_flag,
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
    const session = if (ctx.state.active_session) |*active| active else return .no_catalog;
    const route = ctx.routeView(session);
    const bundle = ctx.state.cfg.provider_set.select(route.provider);
    if (!bundle.capabilities.authoritative_model_catalog) return .no_catalog;
    var sign_in_arena = std.heap.ArenaAllocator.init(ctx.state.alloc);
    defer mem_utils.deinit_arena_ref(&sign_in_arena);
    const sign_in = try ctx.toolSignIn(sign_in_arena.allocator());
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    _ = ctx.capabilityResolver().resolveWithin(
        ctx.state.alloc,
        catalog_provider,
        .{
            .access = credentials.catalogAccessForCredentialAndAccount(
                sign_in.credential_source,
                sign_in.api_key,
                sign_in.gateway_team,
                sign_in.account_id,
            ),
            .endpoint = ctx.state.cfg.gateway_models_path,
            .cancel_flag = &session.cancel_flag,
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
        gateway_provider.catalog_connect_wait_ms,
    ) catch return .no_catalog;
    const entries = ctx.capabilityResolver().catalogEntries() orelse return .no_catalog;
    var ids = try gateway_model_catalog.projectModelIds(alloc, entries);
    defer {
        for (ids.items) |id| mem_utils.free(alloc, id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn availableModelCapabilities(
    raw_ctx: *anyopaque,
    model: []const u8,
) model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return .{};
    return ctx.capabilityResolver().available(
        model,
        ctx.state.cfg.provider_set.select(ctx.routeView(session).provider).fallbackModelCapabilities(model),
    );
}

fn turnHandedOff(raw_ctx: *anyopaque, _: u64) bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return server.steeringHandoffPending(ctx.state);
}

fn finalizeTurn(raw_ctx: *anyopaque, finished: types.TurnFinished) !void {
    std.debug.assert(finished.turn_id != 0);
    const outcome = finished.outcome;
    const disposition = finished.disposition;
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // Set from each turn's own ending, so a later turn in the same prompt
    // never keeps an earlier one's value.
    ctx.turn_kept = disposition == .kept_failure;
    if (disposition == .length_limited) {
        ctx.stop_reason = .max_output_tokens;
    } else if (disposition == .step_limited) {
        // The turn keeps its prompt and tool calls for a follow-up, so it is
        // not a refusal, which ACP drops from the next prompt
        // (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut).
        ctx.stop_reason = .max_model_turns;
    } else if (disposition == .kept_failure) {
        // fx saved this failed turn, so the next prompt holds it. ACP drops a
        // refused turn from the next prompt, so the turn ends with end_turn
        // (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut).
        ctx.stop_reason = .end_turn;
    } else if (outcome == .failed or outcome == .paused) {
        ctx.stop_reason = .refused;
    } else if (outcome == .completed) {
        // A refused turn earlier in the same prompt must not carry over: the
        // answer is the last turn's (`tests/tla/acp/AcpStopReasons.tla`).
        ctx.stop_reason = .end_turn;
    }
    // The core reports no more tool events once a turn finishes, so close
    // what it left open, as the terminal transcript does at the same point.
    const cancel_requested = if (ctx.state.active_session) |*session| session.cancel_flag.load(.seq_cst) else false;
    ctx.finishOpenToolCalls(unfinishedToolCallText(outcome, cancel_requested));
}

/// The text of the final update for a tool call a finished turn left open.
/// It matches the terminal transcript's wording for the same outcome. A
/// requested cancel reads as one even when the turn ends as failed.
fn unfinishedToolCallText(outcome: types.TurnPresentationOutcome, cancel_requested: bool) []const u8 {
    if (cancel_requested) return "Cancelled";
    return switch (outcome) {
        .completed => "Tool completion was not reported",
        .interrupted => "Cancelled",
        .failed => "Tool failed",
        .paused => "Tool state preserved for recovery",
    };
}

test "a tool call a finished turn left open reads as the turn's outcome" {
    try std.testing.expectEqualStrings("Tool completion was not reported", unfinishedToolCallText(.completed, false));
    try std.testing.expectEqualStrings("Cancelled", unfinishedToolCallText(.interrupted, false));
    try std.testing.expectEqualStrings("Tool failed", unfinishedToolCallText(.failed, false));
    try std.testing.expectEqualStrings("Tool state preserved for recovery", unfinishedToolCallText(.paused, false));
    try std.testing.expectEqualStrings("Cancelled", unfinishedToolCallText(.failed, true));
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.state.cfg.context_registry.appendDefaultTransient(.{
        .workspace_root = ctx.state.workspace_root,
        .access_scope = ctx.state.workspace_access.scope(ctx.state.workspace_root),
        .interactive = false,
        .permission_mode = ctx.permissionMode(),
        .model = model,
        // ACP's turns have no id here, so its list is read afresh at each
        // step; its reports never join a turn, so a change shows at once.
        .subagents = if (ctx.state.cfg.allowsNativeTools())
            if (ctx.state.subagent_host) |team_host| try team_host.teamNote(arena, 0) else null
        else
            null,
    }, arena, messages);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.state.cfg.context_registry.appendDefaultStatic(.{
        .project_context = ctx.modelVisibleProjectContext(),
    }, arena, messages);
    // The toolbox menu lists the MCP servers (toolbox_mcp_servers), so there
    // is no MCP block here.
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    return tool_runtime.snapshotMcpDefinition(try ctx.toolContext(copy.allocator()), arena, name, known);
}

fn resolveUnselectedMcpTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    return tool_runtime.resolveUnselectedMcpTool(try ctx.toolContext(copy.allocator()), arena, name);
}

fn validateToolCallTexts(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.state.active_session) |*session| {
        const mode = ctx.captured_mode orelse session.mode;
        if (try ctx.state.cfg.mode_registry.toolPolicyDeniedJson(arena, activeToolSet(ctx.state), mode, call.name)) |reason| {
            return .{ .result = .{ .failure = reason } };
        }
    }
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    return tool_runtime.validateToolCallTexts(try ctx.toolContext(copy.allocator()), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    return tool_runtime.checkToolAvailability(try ctx.toolContext(copy.allocator()), arena, call);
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
    // The outcome holds nothing of the sign-in or approvals, so the copies end with the check.
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(copy.allocator()), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    const merged_grants = try grantsForAdmission(copy.allocator(), local_grants, tool_ctx.permission_grants, live_authority);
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

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // The outcome holds nothing of the sign-in or approvals, so the copies end with the check.
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(copy.allocator()), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    const merged_grants = try grantsForAdmission(copy.allocator(), local_grants, tool_ctx.permission_grants, live_authority);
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

fn instructionReadAllowed(raw_ctx: *anyopaque, arena: Allocator, path: []const u8, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority) !bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    const tool_ctx = try ctx.toolContext(copy.allocator());
    const merged_grants = try grantsForAdmission(copy.allocator(), local_grants, tool_ctx.permission_grants, live_authority);
    return tool_admission.instructionReadAllowed(tool_ctx.admissionInputWithLiveAuthority(live_authority), arena, path, permission_mode, merged_grants);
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

/// The subagent whose call `call_id` is, for a check the parent answers
/// (`SubagentApprovalCheck` builds `subagent:<name>:<call>`), or null for
/// main's own call.
fn subagentCardAgent(call_id: []const u8) ?[]const u8 {
    const prefix = "subagent:";
    if (!std.mem.startsWith(u8, call_id, prefix)) return null;
    const rest = call_id[prefix.len..];
    const end = std.mem.findScalar(u8, rest, ':') orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

fn requestAcpPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return askAcpPermission(ctx, alloc, request, call, null);
}

/// The prompter a prompt turn lends its session's commands' `fx mcp call`
/// for the turn (`mcp_call_lease.zig`): it asks in this turn, as the turn's
/// own prompts do, and the turn's end takes its question back.
const BridgeTurnAsker = struct {
    ctx: *AcpContext,
    lease: *server.mcp_call_lease.TurnLease,
    turn: u64,
    /// The session's agent in the bridge, as the turn started.
    agent: u32,

    /// The turn starts: it lends its prompter first, so the requests that
    /// waited for a turn find it when the bridge checks them again.
    fn start(self: *BridgeTurnAsker) void {
        self.lease.lend(self.prompter(), self.turn);
        mcp_call_bridge.turnStarted(self.agent);
    }

    /// The turn ends: the bridge first learns that no turn runs, so a
    /// question taken back waits for the next turn, and then the turn takes
    /// its prompter and its open questions back.
    fn end(self: *BridgeTurnAsker) void {
        mcp_call_bridge.turnEnded(self.agent);
        self.lease.revoke(withdrawMcpCallQuestions, @ptrCast(self.ctx.state));
    }

    fn prompter(self: *BridgeTurnAsker) permission_prompter.Prompter {
        return .{
            .observer = self.ctx.observer,
            .context = @ptrCast(self),
            .request_fn = requestAcpBridgePermission,
            .retain_grant_fn = retainAcpBridgeGrant,
            .person_answers = true,
        };
    }
};

fn withdrawMcpCallQuestions(raw: *anyopaque) void {
    server.cancelBridgePermissionRequests(@ptrCast(@alignCast(raw)));
}

/// Whether the session's commands reach their MCP tools with `fx mcp call`:
/// where the bridge exists, for a client that can be asked, with fx's own
/// shell tool.
fn mcpCallServes(state: *const server.ServerState) bool {
    if (comptime !mcp_call_bridge.supported) return false;
    return state.initialized and state.cfg.allowsNativeTools();
}

/// What the open session's agent lends its commands' `fx mcp call`.
fn mcpCallAgent(state: *server.ServerState) mcp_call_capability.AgentCapability {
    return .{ .context = @ptrCast(state), .id = state.mcp_call_lease.agentId(), .open_fn = openMcpCall };
}

/// Runs on a bridge thread: builds one request's check and call from the
/// open session as it is now, with copies of what a switch of the model or
/// the mode frees. Its prompts go to the running prompt turn, if one runs
/// (`mcp_call_lease.zig`); between turns a check that needs a person waits
/// for the next one. The session that started the command must still be
/// the open one: a closed session's agent has ended.
fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
    const state: *server.ServerState = @ptrCast(@alignCast(raw));
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    if (!state.mcp_call_lease.isAgent(opening.agent_id)) return error.AgentEnded;
    const session = if (state.active_session) |*active| active else return error.AgentEnded;
    const route = try arena.create(ModelRoute);
    route.* = try ModelRoute.take(arena, state, session);
    const ctx = try arena.create(AcpContext);
    ctx.* = .{
        .alloc = state.alloc,
        .state = state,
        .session_id = try arena.dupe(u8, session.session_id),
        .captured_mode = try arena.dupe(u8, session.mode),
        .captured_permission_mode = session.permission_mode,
        .captured_mcp_host = .{ .host = null },
        .route = route,
    };
    const sign_in = try ctx.toolSignInLocked(arena);
    const grants = try types.dupePermissionGrantSlice(arena, session.session_grants);
    var tc = ctx.toolContextWithSignIn(sign_in, grants);
    if (comptime !host_target.is_wasm) if (state.cfg.allowsAcpMcp() and session.mcp_host != null) {
        mcp_host.Catalog.wireVia(server.ServerState, state, &tc);
    };
    tc.session_grants = grants;
    tc.permission_prompter = try state.mcp_call_lease.prompter(arena);
    // No turn's cancel, observer, or progress applies to the call.
    tc.cancel_flag = null;
    tc.observer = null;
    tc.mcp_progress = null;
    return tool_runtime.openBridgeRequest(arena, .{ .ctx = tc, .prompt_later = true }, opening);
}

fn requestAcpBridgePermission(
    raw: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const asker: *BridgeTurnAsker = @ptrCast(@alignCast(raw));
    return askAcpPermission(asker.ctx, alloc, request, call, asker);
}

fn retainAcpBridgeGrant(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
    const asker: *BridgeTurnAsker = @ptrCast(@alignCast(raw));
    return retainAcpGrant(@ptrCast(asker.ctx), tool_name, target_path, shell_epoch);
}

/// Asks the client, in `ctx`'s turn, whether `call` may run. `bridge` is set
/// for a command's `fx mcp call`: its question shows only while the turn
/// that lent `bridge` runs, under a card of its own that this finishes with
/// the answer, since no row of the call shows in ACP.
fn askAcpPermission(
    ctx: *AcpContext,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    asked_call: ToolCall,
    bridge: ?*BridgeTurnAsker,
) anyerror!permission_request.OwnedPermissionResponse {
    var validated_arguments: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&validated_arguments);
    try writeValidatedToolArguments(alloc, &validated_arguments.writer, asked_call.arguments_json);

    var pending_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena_ref(&pending_arena);
    // A request asks again in each turn until one answers, so each turn's
    // card has its own id.
    var call = asked_call;
    if (bridge) |asker| call.id = try pending_arena.allocator().print("{s}-turn-{d}", .{ asked_call.id, asker.turn });

    prompt_test_controls.pauseBeforePermissionInsert();
    if (server.outboundClosedOrCancelled(ctx.state)) return error.Cancelled;
    if (bridge) |asker| if (!asker.lease.startQuestion(asker.turn)) return error.PermissionPromptUnavailable;
    // Until the client has the question, a turn end waits to take it back.
    var question_started = bridge != null;
    defer if (question_started) bridge.?.lease.questionShown();
    const begun = if (bridge != null) server.beginBridgePermissionRequest(ctx.state) else server.beginPermissionRequest(ctx.state);
    const request_id = begun orelse
        return if (server.outboundClosedOrCancelled(ctx.state))
            error.Cancelled
        else
            error.PermissionRequestAlreadyPending;
    errdefer {
        server.cancelPermissionRequest(ctx.state, request_id);
        _ = server.awaitPermissionDecision(ctx.state, request_id);
    }

    // A card the call already has (a shell call's) is finished by that
    // call's own transport; a card this check creates is finished here, with
    // the answer.
    const had_card = ctx.hasPublishedToolCall(call.id);
    const for_subagent = subagentCardAgent(call.id) != null;
    const tool_call_id = try ctx.sendToolCallPending(pending_arena.allocator(), call);

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&params);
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
    try params.writer.writeAll(validated_arguments.written());
    // Why fx asks, such as a safety review that gave no decision.
    if (request.explanation) |explanation| {
        try params.writer.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
        try jsonrpc.writeJsonStr(explanation, &params.writer);
        try params.writer.writeAll("}}]");
    }
    try params.writer.writeAll("},\"options\":[");
    try writePermissionOption(&params.writer, "allow_once", "Allow once", "allow_once");
    try params.writer.writeByte(',');
    try writePermissionOption(&params.writer, "allow_always", "Allow for this session", "allow_always");
    try params.writer.writeByte(',');
    try writePermissionOption(&params.writer, "reject_once", "Reject", "reject_once");
    try params.writer.writeAll("]}");

    try ctx.state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(request_id) },
        "session/request_permission",
        params.writer.buffered(),
    );
    if (question_started) {
        question_started = false;
        bridge.?.lease.questionShown();
    }
    const decision = server.awaitPermissionDecision(ctx.state, request_id);
    if (bridge) |asker| if (!had_card) {
        // A failed update costs only the card's status, as below.
        const finished = switch (decision) {
            .once, .always => ctx.sendToolCallCompletedWithCommandResult(tool_call_id, "Allowed. The command's fx mcp call runs.", null),
            else => ctx.sendToolCallError(tool_call_id, if (asker.lease.turnRuns(asker.turn))
                "Refused. The command's fx mcp call runs nothing."
            else
                "The turn ended before an answer. The command's fx mcp call asks again in the next turn."),
        };
        finished catch |err| debug_trace.logf("acp", "fx mcp call approval card not finished call_id={s} err={t}", .{ tool_call_id, err });
    };
    if (for_subagent and !had_card) {
        switch (decision) {
            // A failed update costs only the card's status: the answer is
            // already decided, and the child reads it either way.
            .once, .always => ctx.sendToolCallCompletedWithCommandResult(tool_call_id, "The parent's check allowed this call.", null) catch |err|
                debug_trace.logf("acp", "approval check card not finished call_id={s} err={t}", .{ tool_call_id, err }),
            else => ctx.sendToolCallError(tool_call_id, "The parent's check refused this call.") catch |err|
                debug_trace.logf("acp", "approval check card not failed call_id={s} err={t}", .{ tool_call_id, err }),
        }
    }
    return permission_request.OwnedPermissionResponse.init(alloc, decision, null);
}

fn writeValidatedToolArguments(alloc: Allocator, writer: *std.Io.Writer, arguments_json: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolArgumentsJson,
    };
    defer mem_utils.deinitParsed(parsed);
    if (jsonrpc.exceedsValueDepth(parsed.value)) return error.InvalidToolArgumentsJson;
    try text_utils.writeJsonCompact(parsed.value, writer);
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

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
    });
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        ctx.toolRegistry(),
        ctx.state.workspace_root,
        &ctx.state.terminal_client,
        &ctx.state.managed_executions,
        call,
    );
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .completed)) |line| return line;
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
    });
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .{ .stopped = label })) |line| return line;
    const action = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
    });
    return arena.print("{s}: {s}", .{ label, action });
}

fn mcpPermissionForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) !?types.McpPermission {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        try ctx.toolContext(copy.allocator()),
        advertised_dynamic_tool_names,
    );
    return tool_admission.mcpPermissionForCall(tool_ctx.admissionInput(), arena, call);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var copy = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&copy);
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        try ctx.toolContext(copy.allocator()),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call);
}

/// The id a client knows the call by. Out of memory reaches the caller. Any
/// other failure drops the card, so the call's updates go under "call_unknown".
fn pendingToolCallId(ctx: *AcpContext, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    return ctx.sendToolCallPending(arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "tool call card dropped, updates use call_unknown call={s} err={t}", .{ call.id, err });
            return "call_unknown";
        },
    };
}

fn executeToolCall(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (request.await_call != null) {
        if (comptime host_target.is_wasm) unreachable;
        const tc = ctx.toolContextWithSignIn(.{ .api_key = "", .credential_source = null, .account_id = null, .gateway_team = null }, &.{});
        const result = tool_runtime.executeToolCallAuthorized(tc, request) catch |err| {
            if (pendingToolCallId(ctx, request.call_allocator, request.call)) |id| {
                sendAuthorizedToolCallError(ctx, request, id, err, formatToolExecutionError(raw_ctx, request.result_allocator, request.call.name, err) catch @errorName(err));
            } else |_| {} // Best-effort error notify when ACP id cannot be allocated.
            return err;
        };
        if (result.pending_call != null) return result;
        return completeAuthorizedToolCallTransport(ctx, request, try pendingToolCallId(ctx, request.call_allocator, request.call), result);
    }

    const acp_id = try pendingToolCallId(ctx, request.call_allocator, request.call);
    // Best-effort progress update; a missed final update is closed at turn end.
    ctx.sendToolCallProgressText(acp_id, null) catch {};

    // The call's own copy of the sign-in lives in this arena, which frees it on
    // every path: success, error, and cancel.
    var tool_sign_in = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena_ref(&tool_sign_in);
    var tool_ctx = try ctx.toolContext(tool_sign_in.allocator());
    var elicitation_responder = AcpElicitationResponderContext{
        .acp = ctx,
        .tool_call_id = acp_id,
        .operation_cancel_flag = tool_ctx.cancel_flag,
    };
    defer elicitation_responder.deinit();
    // WASM runs no MCP servers (allow_acp_mcp is false) and no remote setup (A4), so nothing asks it.
    if (comptime !host_target.is_wasm) tool_ctx.mcp_input_responder = elicitation_responder.responder();
    var question_asker: AcpQuestionAsker = .{ .responder = &elicitation_responder };
    if (questionsReachClient(ctx.state)) tool_ctx.question_asker = .{ .ctx = @ptrCast(&question_asker), .ask = AcpQuestionAsker.ask };
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    var progress_ctx = AcpWebSearchProgressContext{ .ctx = ctx, .tool_call_id = acp_id };
    var fetch_progress_ctx = AcpWebFetchProgressContext{ .ctx = ctx, .tool_call_id = acp_id };
    tool_ctx.web_search_progress = .{ .context = @ptrCast(&progress_ctx), .on_progress = onWebSearchProgress };
    tool_ctx.web_fetch_progress = .{ .context = @ptrCast(&fetch_progress_ctx), .on_progress = onWebFetchProgress };
    var execution_request = request;
    execution_request.session_grants = try grantsForAdmission(
        tool_sign_in.allocator(),
        request.session_grants,
        tool_ctx.permission_grants,
        request.live_authority,
    );
    tool_ctx.session_grants = execution_request.session_grants;
    // The result names the MCP tool for the person even when it went away.
    execution_request.call.mcp_tool = request.call.mcp_tool orelse try ctx.executionMcpToolName(tool_sign_in.allocator(), request.call);
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.agent_settings = request.agent_settings;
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

    if (result.pending_call != null) return result;
    ctx.rememberRanMcpTool(tool_sign_in.allocator(), request.call);
    return completeAuthorizedToolCallTransport(ctx, request, acp_id, result);
}

fn sendAuthorizedToolCallError(
    ctx: *AcpContext,
    _: agent_runtime.ToolExecutionRequest,
    acp_id: []const u8,
    err: anyerror,
    err_text: []const u8,
) void {
    ctx.sendToolCallFinal(acp_id, if (err == error.Cancelled) .cancelled else .failed, err_text, null) catch |send_err| {
        debug_trace.logf("acp", "tool error update not sent call_id={s} err={t}", .{ acp_id, send_err });
    };
}

fn completeAuthorizedToolCallTransport(
    ctx: *AcpContext,
    request: agent_runtime.ToolExecutionRequest,
    acp_id: []const u8,
    result: ToolExecutionResult,
) ToolExecutionResult {
    return completeToolCallTransport(ctx, request.call, acp_id, result);
}

/// Gives the session's store a finished call's result (`SessionSink.toolResult`):
/// a journal keeps it, so a crash before the next checkpoint answers the call
/// with what the model sees, its images too, instead of with "may have partly
/// run". Nothing waits for it. A cancelled call did not finish and stays
/// unanswered.
fn keepToolResult(ctx: *AcpContext, call: ToolCall, result: ToolExecutionResult) void {
    if (result.cancelled or call.id.len == 0 or call.name.len == 0) return;
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.toolResult(.{
        .id = call.id,
        .name = call.name,
        .failed = result.status == .failure,
        .output = result.model_output,
        .images = if (result.tool_result_memory) |memory| memory.tool_images else &.{},
    }) catch |err| {
        debug_trace.logf("session", "event=libfx_journal_tool_result_dropped call={s} err={t} answered_by=next_progress", .{ call.id, err });
    };
}

fn completeToolCallTransport(
    ctx: *AcpContext,
    call: ToolCall,
    acp_id: []const u8,
    result: ToolExecutionResult,
) ToolExecutionResult {
    keepToolResult(ctx, call, result);
    if (result.status != .failure and file_mutation_contract.isToolName(call.name) and
        result.committed_file_handoff != null)
    {
        // The output lives as long as the result, so the publisher makes
        // its preview (`publishDeferredToolCompletion`).
        var deferred = result;
        deferred.deferred_tool_completion = .{
            .transport_id = acp_id,
            .content_text = result.model_output,
            .command_result_json = result.command_result_json,
        };
        return deferred;
    }
    const shell_text = tool_call_presentation.shellUpdateContentText(
        ctx.alloc,
        call.name,
        result.display_output orelse result.model_output,
    ) catch null;
    defer if (shell_text) |text| mem_utils.free(ctx.alloc, text);
    const sent = if (shell_text) |text|
        ctx.sendToolCallFinal(acp_id, if (result.status == .failure) .failed else .completed, text, result.command_result_json)
    else
        ctx.sendToolCallOutcome(acp_id, result.status == .failure, toolUpdateOutput(result), result.command_result_json);
    // A card whose final update was not sent is closed when the turn ends
    // (`AcpContext.finishOpenToolCalls`).
    sent catch {};
    return result;
}

fn publishCommittedFileHandoff(
    _: *anyopaque,
    _: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    return .{ .diff = .skipped, .tracker = .skipped };
}

fn publishDeferredToolCompletion(
    raw_ctx: *anyopaque,
    completion: agent_runtime.DeferredToolCompletion,
) agent_runtime.TransportPublicationOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendToolCallOutcome(
        completion.transport_id,
        false,
        completion.content_text,
        completion.command_result_json,
    ) catch |err| {
        debug_trace.logf(
            "acp",
            "deferred ACP completion publication failed call_id={s} err={t}",
            .{ completion.transport_id, err },
        );
        return .failed;
    };
    return .published;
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
    // Best-effort progress update from a void callback; the search continues.
    progress_ctx.ctx.sendWebSearchProgress(progress_ctx.tool_call_id, progress) catch {};
}

fn onWebFetchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebFetchProgress) void {
    const progress_ctx: *AcpWebFetchProgressContext = @ptrCast(@alignCast(raw_ctx));
    // Best-effort progress update from a void callback; the fetch continues.
    progress_ctx.ctx.sendWebFetchProgress(progress_ctx.tool_call_id, progress) catch {};
}

/// The query and the address are the model's words, so the label shows them
/// through `progressLabelAlloc`: without escapes, and with a link that the
/// clip cuts closed before fx's "...".
fn writeWebSearchProgressUpdate(alloc: Allocator, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
    const query = switch (progress) {
        .query_started => |value| value,
        .results_received => |entry| entry.query,
    };
    const label = try progressLabelAlloc(alloc, query, tool_presentation.web_search_progress_query_width);
    defer mem_utils.free(alloc, label);
    const text = try tool_presentation.formatWebSearchProgressShown(alloc, progress, label);
    defer mem_utils.free(alloc, text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

fn writeWebFetchProgressUpdate(alloc: Allocator, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
    const url = switch (progress) {
        .fetching, .converting => |value| value,
    };
    const label = try progressLabelAlloc(alloc, url, tool_presentation.web_fetch_progress_url_width);
    defer mem_utils.free(alloc, label);
    const text = try tool_presentation.formatWebFetchProgressShown(alloc, progress, label);
    defer mem_utils.free(alloc, text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

/// `text` as a label of at most `max_width` columns, as
/// `text_utils.clippedLabel` clips one, in the Markdown that `stripAnsiAlloc`
/// makes. The columns count only the text it shows: escapes and the brackets
/// and target of a link do not take any. A text too wide is cut by
/// `display_width.cutPrefixIgnoringAnsi` to `max_width - 3` columns and then
/// stripped, so a link that the cut leaves open closes with its target, and
/// fx's "..." comes after it. A link that would open just after the cut never
/// opens. The caller owns the result.
fn progressLabelAlloc(alloc: Allocator, text: []const u8, max_width: usize) ![]u8 {
    const fits = display_width.fitsWidthIgnoringAnsi(text, max_width);
    const kept = if (fits) text else display_width.cutPrefixIgnoringAnsi(text, max_width -| 3);
    const plain = try stripAnsiAlloc(alloc, kept);
    defer if (plain.ptr != kept.ptr) mem_utils.free(alloc, plain);
    return alloc.print("{s}{s}", .{ plain, if (fits) "" else "..." });
}

fn recordToolCallRejected(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
    _: debug_trace.TraceContext,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    keepToolResult(ctx, call, .{ .status = .failure, .model_output = model_output });
    // A card gets one final update. A call named like a provider search is
    // finished from the terminal lifecycle event, under the id it streamed
    // with, before this hook runs.
    if (ctx.finalUpdateSent(call.id)) return;
    if (call.provisional_id) |provisional_id| {
        if (ctx.finalUpdateSent(provisional_id)) return;
    }
    const acp_id = try pendingToolCallId(ctx, arena, call);
    // A card whose final update was not sent is closed when the turn ends
    // (`AcpContext.finishOpenToolCalls`).
    ctx.sendToolCallOutcome(acp_id, true, display_output orelse model_output, command_result_json) catch {};
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
    _: debug_trace.TraceContext,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    keepToolResult(ctx, call, .{ .status = .failure, .model_output = model_output });
    const acp_id = try pendingToolCallId(ctx, arena, call);
    // A card whose final update was not sent is closed when the turn ends
    // (`AcpContext.finishOpenToolCalls`).
    ctx.sendToolCallOutcome(acp_id, true, display_output orelse model_output, command_result_json) catch {};
}

/// The output whose preview a finished call's tool_call_update shows: a
/// failure's display output when it has one.
fn toolUpdateOutput(result: ToolExecutionResult) []const u8 {
    return if (result.status == .failure) (result.display_output orelse result.model_output) else result.model_output;
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.state.active_session) |*session| {
        try persistAcpHistoryTurn(
            ctx.alloc,
            session,
            turn,
            ctx.current_prompt_input,
            ctx.state.alloc,
        );
        if (std.meta.activeTag(turn) != .compacted_summary) ctx.history_committed = true;
    }
}

/// The callbacks that save the turn's facts to the active session's sink
/// as the runtime reaches them, as on every host.
const SessionCallbacks = session_callbacks.SessionCallbacks(AcpContext, struct {
    pub fn writeMutex(ctx: *AcpContext) ?*std.Io.Mutex {
        const session = if (ctx.state.active_session) |*value| value else return null;
        return &session.session_write_mutex;
    }

    pub fn sink(ctx: *AcpContext) session_sink.SessionSink {
        const session = if (ctx.state.active_session) |*value| value else return .none;
        return session.sink;
    }

    /// A call to an idempotent tool that does not write runs ahead of its
    /// intent: a crash before the intent lands only makes the model ask
    /// again, and running a lookup twice under a new execution id is
    /// harmless. Every other call waits, so a call with effects is never
    /// unrecorded, and an idempotent writer keeps the execution id its effect
    /// is keyed on: only a stored intent reruns a call under the same id. A
    /// call fx's registry does not hold runs nothing here, so it does not
    /// wait. That is every call the provider ran: it is named for the
    /// provider's search backend, such as `exa_search`, and a libfx session
    /// registers its provider tool as `web_search` (`server.zig`
    /// `libfx_provider_tools`).
    pub fn intentWaits(ctx: *AcpContext, calls: []const ToolCall) bool {
        const registry = ctx.toolRegistry();
        for (calls) |call| {
            const tool = registry.lookup(call.name) orelse continue;
            if (tool.host_idempotent and tool.host_concurrent) continue;
            return true;
        }
        return false;
    }

    pub fn model(ctx: *AcpContext) []const u8 {
        const session = if (ctx.state.active_session) |*value| value else return "";
        return session.model;
    }

    pub fn yieldRequested(ctx: *AcpContext) bool {
        const session = if (ctx.state.active_session) |*value| value else return false;
        return hostAskedToYield(session);
    }

    /// The turn ends here, cancelled or stopped: the libfx steers it never
    /// placed are withdrawn while they still belong to it, before the clear
    /// ends it.
    pub fn turnEnding(ctx: *AcpContext) !void {
        const session = if (ctx.state.active_session) |*value| value else return;
        try handBackUnplacedSteersLocked(ctx.alloc, ctx.state.alloc, session);
    }
});

/// Where a subagent's captures go: the store's home and the active
/// session's folder, while captures are on.
fn childCaptureTarget(state: *server.ServerState) ?turn_capture.Target {
    if (comptime !turn_capture.supported) return null;
    if (!state.workspace_capture) return null;
    const store = server.sessionsStore(state) orelse return null;
    const path = if (state.active_session) |*active| active.workspace_root else state.workspace_root;
    return .{ .home = store.home, .path = path };
}

/// What a workspace capture of `session` needs, or null when captures are
/// off or the session is not saved. A cancel that stops the turn ends a
/// capture early; a steer that cuts the reply short does not
/// (`ActiveSessionState.turn_cancel`).
fn workspaceCaptureContext(session: *server.ActiveSessionState) ?turn_capture.Context {
    return turn_capture.contextFor(session.sink, session.capture_home, session.workspace_root, std.heap.c_allocator, &session.turn_cancel);
}

test "an ACP session's workspace captures watch its turn cancel, not the flag a steer sets" {
    var session = server.ActiveSessionState{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = "default",
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .turn_settings = .{ .max_tool_result_bytes = 0 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{ .max_history_turns = 0 },
        .cancel_flag = std.atomic.Value(bool).init(false),
        // Only its address is taken.
        .sink = .{ .v2 = @ptrFromInt(@alignOf(session_adapter.Session)) },
        .capture_home = "/tmp/home",
    };
    const context = workspaceCaptureContext(&session).?;
    try std.testing.expectEqual(@as(?*const std.atomic.Value(bool), &session.turn_cancel), context.cancel);
}

fn startWorkspaceCapture(raw_ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    if (step == .settle) return session.turn_capture.settle();
    const context = workspaceCaptureContext(session) orelse return;
    switch (step) {
        .begin => session.turn_capture.begin(context, fresh),
        .capture => session.turn_capture.start(context, &session.session_write_mutex),
        .settle => unreachable,
    }
}

fn reachWorkspace(raw_ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    const context = workspaceCaptureContext(session) orelse return;
    session.turn_capture.reach(context, dir, tool_name, &session.session_write_mutex);
}

/// The wire a libfx journal on this connection reaches its host by: each
/// event as a `libfx/journal_append` notification, and a wait for the host's
/// store as a `libfx/journal_flush` request, which the web core asks its
/// host's import for instead.
pub fn journalWire(state: *server.ServerState) session_sink.JournalWire {
    return .{ .context = state, .append_fn = appendJournalEvents, .flush_fn = flushJournalWire };
}

fn appendJournalEvents(context: *anyopaque, alloc: Allocator, params_json: []const u8) !void {
    const state: *server.ServerState = @ptrCast(@alignCast(context));
    try state.writer.writeNotification(alloc, "libfx/journal_append", params_json);
}

fn flushJournalWire(context: *anyopaque, alloc: Allocator, session_id: []const u8) !void {
    try flushJournal(@ptrCast(@alignCast(context)), alloc, session_id);
}

/// Waits until the host holds every journal event sent so far: through the
/// host's own flush where it gives one (`acp_runner.Config.journal_flush`),
/// else with a `libfx/journal_flush` request.
fn flushJournal(state: *server.ServerState, alloc: Allocator, session_id: []const u8) !void {
    if (state.cfg.journal_flush) |flush| return flush();
    if (server.outboundClosedOrCancelled(state)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(state, .journal) catch
        return error.JournalFlushFailed) orelse
        return if (server.outboundClosedOrCancelled(state))
            error.Cancelled
        else
            error.JournalFlushFailed;
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .journal)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
    };
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&params);
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(session_id, &params.writer);
    try params.writer.writeByte('}');
    state.writer.writeRequest(alloc, .{ .integer = @intCast(outbound_id) }, "libfx/journal_flush", params.written()) catch
        return error.JournalFlushFailed;
    var response = server.awaitOutboundResponse(state, outbound_id, .journal) orelse return error.JournalFlushFailed;
    awaiting = false;
    defer response.deinit(state.alloc);
    if (response.cancelled) return error.Cancelled;
    if (response.error_json != null or response.result_json == null) return error.JournalFlushFailed;
}

/// Records the libfx steers the ending turn accepted and never placed, as a
/// user cancel leaves them, as withdrawn. The model never saw them, so the
/// host may run them next. They are withdrawn before the turn's end, while
/// they still belong to it. The caller holds `session_write_mutex`.
/// `backing` owns the queued steering.
pub fn handBackUnplacedSteersLocked(alloc: Allocator, backing: Allocator, session: *server.ActiveSessionState) !void {
    const ids = try session.steering.takeUnplacedInputs(backing, alloc);
    defer {
        for (ids) |id| mem_utils.free(alloc, id);
        if (ids.len > 0) mem_utils.free(alloc, ids);
    }
    for (ids) |id| try session.sink.inputWithdrawn(.{ .named = id });
    if (ids.len > 0) debug_trace.logf("acp", "handed back unplaced libfx steers count={d}", .{ids.len});
}

fn copySessionGrants(
    alloc: Allocator,
    state: *server.ServerState,
    session: *const server.ActiveSessionState,
) Allocator.Error![]types.PermissionGrant {
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    return types.dupePermissionGrantSlice(alloc, session.session_grants);
}

const AcpUnansweredApprovalCheck = struct {
    ctx: *AcpContext,
    root_user_intent_context: []const u8,
    advertised_dynamic_tool_names: []const []const u8,

    fn check(raw: *anyopaque, arena: Allocator, agent: []const u8, call: ToolCall) anyerror!subagent_tool_host.ApprovalVerdict {
        const self: *AcpUnansweredApprovalCheck = @ptrCast(@alignCast(raw));
        var copy = std.heap.ArenaAllocator.init(self.ctx.alloc);
        defer mem_utils.deinit_arena_ref(&copy);
        var tool_ctx = try self.ctx.toolContext(copy.allocator());
        tool_ctx.session_grants = tool_ctx.permission_grants;
        tool_ctx.advertised_dynamic_tool_names = self.advertised_dynamic_tool_names;
        tool_ctx.root_user_intent_context = self.root_user_intent_context;
        return tool_runtime.checkSubagentApprovalCall(tool_ctx, arena, agent, call);
    }
};

/// The prompt ends once its whole tree is quiet: each report
/// or message a subagent sends runs as the session's next turn, and a report
/// shows on the subagent call that sent the work. A turn
/// started this way is the child's, never the user's, so the root context it
/// builds when it starts holds the user's requests, never the report. Returns the prompt's outcome when a turn
/// ends it early. Each turn's usage is added to `usage_total` when it ends.
fn runReportTurns(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    agent_config: agent_runtime.Config,
    base: worker_runtime.QueuedPrompt,
    usage_total: *types.Usage,
) !?TerminalOutcome {
    if (!state.cfg.allowsNativeTools()) return null;
    const tree = state.subagent_host orelse return null;
    const advertised_dynamic_tool_names = try alloc.alloc([]const u8, agent_config.initial_dynamic_tools.len);
    defer mem_utils.free(alloc, advertised_dynamic_tool_names);
    for (agent_config.initial_dynamic_tools, advertised_dynamic_tool_names) |tool, *name| {
        name.* = tool.name;
    }
    while (true) {
        switch (tree.awaitMailOrQuiet(&state.worker, &session.cancel_flag)) {
            .quiet, .stopped => return null,
            .mail => {},
            // Main's turn left subagent approvals unanswered: ask the ACP
            // client directly (`tests/tla/subagent/ParentApproval.tla` `AskClient`).
            .approvals_unanswered => {
                // Between turns, so the user's requests in the history are
                // all the check trusts.
                const history = try session.session_rt.snapshotHistory(alloc);
                defer types.freeHistoryTurnSlice(alloc, history);
                const root_user_intent_context = try auto_classifier_context.forTurn(alloc, null, history);
                defer mem_utils.free(alloc, root_user_intent_context);
                var check = AcpUnansweredApprovalCheck{
                    .ctx = ctx,
                    .root_user_intent_context = root_user_intent_context,
                    .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
                };
                const resolved = tree.askUnansweredApprovals(&session.cancel_flag, .{
                    .context = &check,
                    .check_fn = AcpUnansweredApprovalCheck.check,
                });
                if (resolved == 0) {
                    debug_trace.eventf("mailbox", "approvals_prompt_empty", .{}, "reason=nothing_answered", .{});
                    if (session.cancel_flag.load(.seq_cst)) return null;
                    _ = state.worker.waitForPostOrNudgeTimeout(@TypeOf(tree.*).cancel_poll);
                }
                continue;
            },
        }
        var lead = server.takeQueuedReport(state) orelse continue;
        defer lead.deinit(std.heap.c_allocator);
        const call_id = if (lead.call) |call| call.call_id else "";
        ctx.emitReportDelivery(&lead);
        if (session.sink.keeps(.turns)) {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            try session.sink.openTurn();
        }
        const history = try session.session_rt.snapshotHistory(alloc);
        defer types.freeHistoryTurnSlice(alloc, history);
        // The images the session holds, as the app's turns get them, so a
        // message to a subagent names their saved files on this turn too.
        const image_catalog = try session.session_rt.snapshotImageCatalog(alloc, &.{});
        defer types.freeImageAttachmentSlice(alloc, image_catalog);
        // The first turn's sign-in may have been refreshed since; send the
        // current one, as a turn the user starts does.
        var sign_in = try TurnSignIn.capture(alloc, state, session);
        defer sign_in.deinit(alloc);
        const report_grants = try copySessionGrants(alloc, state, session);
        defer types.freePermissionGrantSlice(alloc, report_grants);
        var job = base;
        sign_in.apply(&job);
        job.grants = report_grants;
        job.turn_id = 0;
        job.prompt = lead.prompt.prompt;
        job.author = lead.prompt.author;
        job.delivery = .continuation;
        job.images = &.{};
        job.authorized_image_catalog = image_catalog;
        // The first turn's attachments have delivered their folders' rules.
        job.attached_files = .{};
        job.history = history;
        // A report's turn is a new turn: it resumes nothing of the first one.
        job.resumed = .{};
        // Leave trailing matching `.report` continuations queued until step 0's
        // first `.model` boundary drains them as intact frames so pre-step-0
        // cancel, error, or OOM never drops them (`RULES.md` D9) while
        // `job.turn_id` stays 0.
        ctx.pending_report_batch_author = if (lead.prompt.mail == .report) lead.prompt.author else null;
        defer ctx.pending_report_batch_author = null;
        debug_trace.eventf("mailbox", "acp_next_turn", .{}, "author={s} call_id={s}", .{ @tagName(lead.prompt.author), call_id });
        var report_deps = deps.*;
        report_deps.cache_warmer_epoch = sign_in.warming_epoch;
        const report_turn = agent_runtime.processAgentPrompt(&session.session_rt.agent, &report_deps, null, .{
            .view = state.lifecycle_view,
            .scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
            .outcome_allocator = alloc,
            .user_hooks = state.hooksRuntime(),
            .trust_required = true,
            .libfx = state.cfg.minimalKernel(),
        }, agent_config, job);
        usage_total.add(session.session_rt.agent.turn_usage);
        report_turn catch |err| {
            if (yieldedTurnStop(err)) |stop| return stop;
            endJournalTurn(alloc, state.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={t} turn_err={t}", .{ end_err, err });
            };
            if (err == error.NonInteractivePermissionRequired) {
                ctx.applyRefusalStopReason();
                dropRefusedV2Turn(state, session, ctx.stop_reason);
                return null;
            }
            if (refusesAfterContentFilter(err, ctx.content_filter_diagnostic != null, state.cfg.minimalKernel())) {
                ctx.refuseAfterContentFilter();
                dropRefusedV2Turn(state, session, ctx.stop_reason);
                return null;
            }
            if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) return null;
            dropFailedV2Turn(state, session, err);
            return try promptExecutionFailure(alloc, err, session.provider);
        };
        dropRefusedV2Turn(state, session, ctx.stop_reason);
        try endJournalTurn(alloc, state.alloc, session);
    }
}

/// Drops the v2 turn that a refused prompt left open, so the session never reads
/// it as interrupted (`tests/tla/acp/AcpStopReasons.tla` dropped_failure). Only
/// native `fx acp` does this. A libfx host ends its own turns, as it did before.
fn dropRefusedV2Turn(state: *server.ServerState, session: *server.ActiveSessionState, stop_reason: acp_types.StopReason) void {
    if (stop_reason != .refused or state.cfg.minimalKernel()) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.dropOpenTurn("dropped_failure") catch |err| debug_trace.logf("session", "event=acp_refused_turn_drop_failed err={t}", .{err});
}

fn dropsFailedV2Turn(minimal_kernel: bool, err: anyerror) bool {
    return !minimal_kernel and !agent_runtime.sessionWriteFailure(err);
}

/// Drops the v2 turn that a prompt ended with a JSON-RPC error left open, so the
/// session never reads it as interrupted on reload. A failed session write is
/// left alone: the write that failed already said so, as the orchestrator does.
/// Native `fx acp` only, as `dropRefusedV2Turn`.
fn dropFailedV2Turn(state: *server.ServerState, session: *server.ActiveSessionState, err: anyerror) void {
    if (!dropsFailedV2Turn(state.cfg.minimalKernel(), err)) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.dropOpenTurn("dropped_failure") catch |drop_err| debug_trace.logf("session", "event=acp_failed_turn_drop_failed err={t}", .{drop_err});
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

/// Ends a journaled turn in the libfx journal as it ended in the session. One
/// that failed left no history entry, so its progress is cleared: resuming is
/// for turns a stopped process left open. Inputs it took and never placed are
/// settled. `session_alloc` owns the journal's state. With no journal, this
/// ends nothing: native `fx acp` drops a refused turn in `dropRefusedV2Turn`
/// and a failed one in `dropFailedV2Turn`.
///
/// The steers the turn never placed go back to the host here for a turn that
/// ended with no commit and no clear, as a failed or refused one does. A
/// committed turn handed them back with its commit (`persistAcpHistoryTurn`),
/// and a cancelled one whose checkpoint the runtime cleared handed them back
/// before the clear (`SessionCallbacks.checkpointCleared`), so a crash between
/// the two never leaves an accepted steer on an ended turn; here none are
/// left.
fn endJournalTurn(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!session.sink.keeps(.input_placement)) return;
    try handBackUnplacedSteersLocked(alloc, session_alloc, session);
    try session.sink.turnEndedUncommitted(alloc);
}

noinline fn leftTurnEnded(session: *server.ActiveSessionState) ?HistoryTurn {
    if (!session.sink.keeps(.checkpoints)) return null;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    return session.sink.leftTurnEnded();
}

noinline fn dropLeftTurn(session: *server.ActiveSessionState) void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.dropLeftTurn();
}

/// Ends the turn a stop left that its host cancelled, as a cancel ends a
/// running turn: the steers it accepted and never placed, before the stop and
/// during this resume, go back to the host as withdrawn, and it commits as
/// interrupted. Nothing reruns and no model request goes out. `session_alloc`
/// owns the queued steering.
fn endCancelledResume(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState) !void {
    var turn = turn: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const withdrawn = try session.sink.withdrawLeftInputs();
        if (withdrawn > 0) debug_trace.logf("acp", "handed back unplaced libfx steers count={d} reason=cancelled_resume", .{withdrawn});
        break :turn session.sink.leftTurn().?;
    };
    turn.interrupted.terminal_reason = .cancelled;
    try persistAcpHistoryTurn(alloc, session, turn, null, session_alloc);
    dropLeftTurn(session);
    debug_trace.logf("session", "event=libfx_journal_cancelled_turn_ended session={s} sent=none", .{session.session_id});
}

/// Commits the turn whose barrier a cancel interrupted as interrupted, from
/// the progress that barrier held, to the session and its journal. A turn
/// with finished steps was already committed on its way out.
fn commitCancelledJournalTurn(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState, prompt_input: *ParsedPromptInput) !void {
    var cancelled = cancelled: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        break :cancelled session.sink.takeCancelledCheckpoint() orelse return;
    };
    defer cancelled.deinit(session_alloc);
    try persistAcpHistoryTurn(alloc, session, cancelled.interruptedTurn(), prompt_input, session_alloc);
}

/// The saved record a native resume continues from. A record whose resume
/// asks the user first, as one saved while a terminal waited for its user
/// does, would wait for an answer ACP has no way to send. The client's request to continue is that answer, so the
/// request starts without the record, as a new one does.
fn resumeRecord(saved: ?recovery_rules.Record, yielded: bool) ?recovery_rules.Record {
    const record = saved orelse return null;
    var probe: recovery_rules.State = .{};
    const plan = recovery_rules.step(&probe, .{ .start = .{ .resume_from = record, .continues = yielded } }, 0);
    if (plan.send != null) return record;
    debug_trace.logf("session", "event=acp_resume_record_dropped reason=asks_user need={s}", .{if (probe.need) |need| @tagName(need) else "none"});
    return null;
}

/// Gives the history back the stopped turn a native resume took, when the
/// continued turn did not reach the history: the continuation ends, and the
/// turn goes back whole, as a reload reads it
/// (`session_adapter.Session.endFailedContinuation`). A turn that cannot go
/// back is freed, with a trace line.
fn returnStoppedTurn(session_alloc: Allocator, session: *server.ActiveSessionState, taken: session_runtime.SessionRuntime.TakenTurn) void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.endFailedContinuation();
    session.session_rt.restoreTakenTurn(session_alloc, taken) catch |err| {
        debug_trace.logf("session", "event=acp_resume_turn_dropped reason=history_append_failed err={t}", .{err});
        types.freeHistoryTurn(session_alloc, taken.turn);
        return;
    };
    debug_trace.logf("session", "event=acp_resume_turn_returned reason=continued_turn_not_in_history", .{});
}

fn sessionChildCapability(session: *server.ActiveSessionState) ?*session_child_store.SessionChildCapability {
    return session.sink.childCapability() catch null;
}

/// With `FX_TEST_ACP_COMMIT_FAIL=<n>`, the first n turn commits of a saved
/// session in the process fail as a full disk fails them
/// (`tests/e2e/acp.test.ts`, "ACP continueRecovery whose save fails keeps the
/// stopped turn for the next prompt"). Only tests set it, so the libfx
/// artifacts leave it out.
var test_commit_failures = std.atomic.Value(u32).init(0);

fn testCommitFails() bool {
    if (comptime host_target.is_wasm or @import("build_options").libfx) return false;
    const raw = io_mod.getenv("FX_TEST_ACP_COMMIT_FAIL") orelse return false;
    const limit = std.fmt.parseInt(u32, raw, 10) catch return false;
    return test_commit_failures.fetchAdd(1, .seq_cst) < limit;
}

/// `hand_back_alloc`, set when the running turn ends, owns its queued
/// steering, which is handed back first.
fn persistAcpHistoryTurn(
    alloc: Allocator,
    session: *server.ActiveSessionState,
    turn: HistoryTurn,
    current_prompt_input: ?*ParsedPromptInput,
    hand_back_alloc: ?Allocator,
) !void {
    // The repository as the turn left it, captured before the write lock.
    // An earlier turn committed as the next prompt starts still holds its
    // own token: the next turn's starts later (D98).
    if (comptime turn_capture.supported) {
        if (workspaceCaptureContext(session)) |context| _ = session.turn_capture.end(context, &session.session_write_mutex);
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    var prepared = try session.session_rt.prepareHistoryEntry(alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(alloc, prepared);
    // The running turn's own end hands back its unplaced libfx steers;
    // ending an earlier turn for a new prompt does not.
    if (session.sink.keeps(.input_placement)) {
        if (hand_back_alloc) |backing| try handBackUnplacedSteersLocked(alloc, backing, session);
    }
    var capture_token: ?session_adapter.Session.CaptureTurn = null;
    if (session.sink.keeps(.turns)) {
        if (testCommitFails()) return error.NoSpaceLeft;
        try session.sink.prepareTurn(&prepared);
        capture_token = session.turn_capture.token();
        const committed = if (capture_token) |token|
            session.sink.commitTurnWithCaptures(prepared, session.session_rt.languageSnapshot(), token)
        else
            session.sink.commitTurn(prepared, session.session_rt.languageSnapshot());
        committed catch |err| {
            // A failed write may still have reached the store: keep its images.
            if (session.sink.writeMayHaveLanded(err)) if (current_prompt_input) |input| input.retainImageSnapshots();
            return err;
        };
    }
    session.turn_capture.committed(capture_token);
    session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
    prepared_owned = false;
    if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
    // A turn that only memory, a journal, or a snapshot store keeps stays
    // within its image window.
    try keepImageWindow(alloc, session);
    // A wasm host's snapshot store saves the whole session again, with the turn.
    if (session.sink.keeps(.whole_session)) try sessions.commitWasmSessionLocked(session);
}

/// Keeps a libfx session within its image window once a turn enters its
/// history (owned by `alloc`): its images are the newest, and older ones past
/// the window give up their bytes. A turn that fails before it is recorded
/// drops nothing, so a reopen keeps the same images.
fn keepImageWindow(alloc: Allocator, session: *server.ActiveSessionState) Allocator.Error!void {
    try session.sink.historyWindowMoved(alloc, session.session_rt.agent.history.items);
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return error.SessionPersistenceUnavailable;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, session.session_rt.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(session.session_rt.agent.history.items) });
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurnSlice(ctx.alloc, prepared);
    // The session log keeps the summary and the cut, and a journal the
    // history the compaction leaves.
    if (session.sink.keeps(.turns)) {
        session.sink.commitCompaction(summary, active_prefix != null, retained_from, prepared) catch |err| {
            if (session.sink.writeMayHaveLanded(err) and active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
            return err;
        };
        if (active_prefix != null) {
            if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        }
    }
    // A wasm host's snapshot store saves the whole session again, with the
    // history the compaction leaves.
    if (session.sink.keeps(.whole_session)) {
        try session.sink.wholeSessionCompacted(&session.session_rt, prepared, sessions.liveSession(session));
        if (active_prefix != null) {
            if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        }
    }
    session.session_rt.commitCompactedHistory(ctx.alloc, prepared);
    prepared_owned = false;
}

/// Whether the host asked the running turn to stop at its next safe point: a
/// web host through its import, since the web core reads no ACP message while a
/// prompt runs, and a native host through `libfx/yield`.
fn hostAskedToYield(session: *const server.ActiveSessionState) bool {
    if (comptime host_target.is_wasm) return js_host_steering.yieldRequested();
    return session.yield_requested.load(.seq_cst);
}

/// Stores grants on the active ACP session without persisting them.
fn retainAcpGrant(raw_ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.state.subagent_authority_mutex.unlock(io_mod.getIo());
    const session = if (ctx.state.active_session) |*active| active else return;
    try session.retainGrant(ctx.alloc, tool_name, target_path, shell_epoch);
}

/// A compaction running in an ACP turn or `/compact`
/// (`tests/tla/acp/AcpCompaction.tla`).
const LiveCompaction = struct {
    operation: compaction_activity.OperationId,
    /// The 1-based compaction number for `compaction-<N>-<nonce>` during this
    /// session open; paired with `nonce`, live ids stay unique across
    /// `session/resume`, reconnects, and failed attempts.
    number: usize,
    nonce: acp_types.CompactionNonceBuffer,
    /// When the compaction began, in milliseconds: start of the done line's time.
    began_ms: i64,
    /// `.summary` or `.publication` started (so `in_progress` went out to
    /// `session.compaction` clients).
    started: bool = false,
};

const compaction_done_line_bytes: usize = 64;

/// The done line a completed compaction leaves for clients that do not
/// advertise `session.compaction`: the terminal's words for the elapsed time.
fn compactionDoneLine(buf: []u8, began_ms: i64, ended_ms: i64) ?[]const u8 {
    const seconds = @divTrunc(@max(ended_ms - began_ms, 0), std.time.ms_per_s);
    return activity_status.compactionDoneText(buf, seconds);
}

fn noteCompactionIdUsed(ctx: *AcpContext, number: usize) void {
    const session = promptSession(ctx) orelse return;
    session.next_compaction_id = @max(session.next_compaction_id, number + 1);
}

fn compactionBegin(raw_ctx: *anyopaque, _: compaction_activity.Origin, _: ?u64) compaction_activity.OperationId {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const operation: compaction_activity.OperationId = @fromBackingInt(ctx.next_compaction_operation);
    ctx.next_compaction_operation += 1;
    // Without an active session matching `ctx.session_id`, leave
    // `ctx.compaction` null rather than inventing an untracked id.
    const session = promptSession(ctx) orelse {
        ctx.compaction = null;
        return operation;
    };
    ctx.compaction = .{
        .operation = operation,
        .number = session.next_compaction_id,
        .nonce = session.compactionNonce().*,
        .began_ms = io_mod.milliTimestamp(),
    };
    return operation;
}

/// The compaction's summary or saving started: `in_progress`, once, for a
/// client that advertised `session.compaction`.
fn compactionRunning(raw_ctx: *anyopaque, operation: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const live = if (ctx.compaction) |*value| value else return;
    if (live.operation != operation or live.started or stage == .preparation) return;
    live.started = true;
    if (!ctx.state.client_compaction) return;
    noteCompactionIdUsed(ctx, live.number);
    ctx.sendCompactionUpdate(live.number, &live.nonce, .in_progress, null) catch |err|
        debug_trace.logf("acp", "compaction update failed status=in_progress err={s}", .{@errorName(err)});
}

/// The compaction's one terminal notification. A `session.compaction` client
/// gets `completed`, `failed` (with error text), or `cancelled`, and nothing
/// when a compaction settles before starting unless it failed. Any other
/// non-libfx client gets one short done line (`Context compacted (Xs)`) on
/// completion, as an ACP v1 Session Notice when `session.notices` is advertised
/// or as operational agent text otherwise (`tests/tla/acp/AcpCompaction.tla`).
fn compactionSettle(raw_ctx: *anyopaque, operation: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const live = ctx.compaction orelse return;
    if (live.operation != operation) return;
    ctx.compaction = null;
    const status: acp_types.CompactionStatus = switch (feedback.outcome) {
        .succeeded => .completed,
        .failed => .failed,
        .cancelled, .no_op, .busy => .cancelled,
    };
    if (!live.started and status != .failed) return;
    if (ctx.state.client_compaction) {
        noteCompactionIdUsed(ctx, live.number);
        var normalized = feedback;
        if (normalized.stage == .publication) {
            if (normalized.err) |err| if (session_adapter.writeMayHaveLanded(err)) {
                normalized.publication = .uncertain;
            };
        }
        const error_text: ?[]const u8 = if (status == .failed) activity_status.compactionFailureText(normalized) else null;
        ctx.sendCompactionUpdate(live.number, &live.nonce, status, error_text) catch |err|
            debug_trace.logf("acp", "compaction update failed status={s} err={s}", .{ @tagName(status), @errorName(err) });
        return;
    }
    if (status != .completed or ctx.state.cfg.minimalKernel()) return;
    var line_buf: [compaction_done_line_bytes]u8 = undefined;
    const done_line = compactionDoneLine(&line_buf, live.began_ms, io_mod.milliTimestamp()) orelse return;
    // Rotate to the operational message id before sending, so assistant text
    // before and after the notice lands in distinct messages.
    const message_id = ctx.operationalMessageId();
    const sent = if (ctx.state.client_notices)
        ctx.sendNotice(.info, done_line)
    else
        ctx.sendNoticeAsText(message_id, done_line);
    sent catch |err|
        debug_trace.logf("acp", "dropped compaction done notice bytes={d} err={s}", .{ done_line.len, @errorName(err) });
}

fn pushEvent(raw_ctx: *anyopaque, event: worker_runtime.WorkerEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // push_event takes the event, so it frees it on every return.
    defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    switch (event) {
        .clear_route_recovery_status => try ctx.clearModelRecoveryStatus(),
        // A libfx steer cuts a streaming reply short, as in the fx CLI, but
        // waits once the model streams a tool call's arguments.
        .turn_phase_update => |update| if (ctx.state.cfg.minimalKernel()) switch (update.phase) {
            // Working comes before the model does anything, or once no tool
            // call of the step runs here, whatever the step.
            .working => server.noteSteeringToolsPhaseEnded(ctx.state, update.step_id),
            .thinking, .generating => server.noteSteeringPhase(ctx.state, update.step_id, .reply),
            .running => server.noteSteeringPhase(ctx.state, update.step_id, if (update.blocks_steering) .tools else .reply),
        },
        else => {},
    }
}

fn pushRouteRecoveryStatus(
    raw_ctx: *anyopaque,
    status: types.RouteRecoveryStatus,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (status.kind == .content_filter) {
        ctx.content_filter_diagnostic = if (status.has_refusal_explanation) status.diagnostic orelse .{} else .{};
    }
    try ctx.sendModelRecoveryStatus(status);
}

fn pushText(raw_ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const source, const message_id = switch (emission) {
        .assistant_started => {
            ctx.message_kind = null;
            ctx.reply_text.end(ctx.alloc, "a reply");
            return;
        },
        .assistant_source => |text| .{ text, ctx.assistantMessageId() },
        // Every reply ends with an answer break. A client reads each reply
        // as its own message, which `.assistant_started` begins, so the break
        // adds nothing here. After a tool with no row in the middle of a
        // reply, the text after it brings its own paragraph break.
        .assistant_rendered, .answer_break => return,
        // A notice still takes the operational message, so the reply after
        // it starts a new one (`tests/tla/acp/AcpNotices.tla` AssistantSplit).
        .assistant_restarted, .operational, .turn_failure, .saved_reply => |text| .{ text, ctx.operationalMessageId() },
    };
    // A reply comes in deltas, which can cut an escape or a link in two, so
    // it loses its escapes across them; fx's own text comes whole.
    const reply_plain: ?[]u8 = if (emission == .assistant_source) ctx.reply_text.strip(ctx.alloc, source) catch |err| {
        debug_trace.logf("acp", "dropped {s} text for ACP: bytes={d}: {t}", .{ @tagName(emission), source.len, err });
        return;
    } else null;
    defer if (reply_plain) |plain| ctx.alloc.free(plain);
    const text = reply_plain orelse source;
    if (text.len == 0) return;
    // fx's own text about the turn is a notice for a client that shows them,
    // and a paragraph of its own for one that does not. Why a turn failed and
    // the reply fx saves stay in the conversation: ACP v1 says an agent must
    // not rely on a notice to report a fatal error, and session/load replays
    // what fx saved (`tests/tla/acp/AcpNotices.tla` OperationalAsNotice,
    // FailureReportIsMessage, ConversationStaysMessages).
    // Display only: a failed send (a closed client or no memory) drops this text, but must not end the turn, which still answers session/prompt with its stop reason.
    const notice = switch (emission) {
        .assistant_restarted, .operational => true,
        else => false,
    };
    if (notice and ctx.state.client_notices) return ctx.sendNotice(.info, text) catch |err| {
        debug_trace.logf("acp", "dropped {s} notice for ACP: bytes={d}: {t}", .{ @tagName(emission), text.len, err });
    };
    const sent = if (notice)
        ctx.sendNoticeAsText(message_id, text)
    else switch (emission) {
        .saved_reply, .turn_failure => ctx.sendOwnText(message_id, text),
        else => ctx.sendAgentText(message_id, text),
    };
    sent catch |err| {
        debug_trace.logf("acp", "dropped {s} text for ACP: bytes={d}: {t}", .{ @tagName(emission), text.len, err });
    };
}

fn pushReasoningDelta(raw_ctx: *anyopaque, delta: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const text = acp_types.ChunkText.of(delta) orelse return;
    var update: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer mem_utils.deinit_writer_allocating(&update);
    try acp_types.writeAgentThoughtChunk(&update.writer, text);
    try ctx.sendUpdate(update.written());
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    switch (event) {
        .provisional => |provisional| {
            // A tool call the model announced is no reply a steer cuts short.
            if (ctx.state.cfg.minimalKernel() and provisional.blocks_steering) server.noteSteeringToolsPhase(ctx.state);
            const tool_name = provisional.tool_name orelse return;
            if (!tool_presentation.isProviderSearchAlias(tool_name)) return;
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer mem_utils.deinit_arena_ref(&arena_state);
            _ = try ctx.sendToolCallPending(arena_state.allocator(), .{
                .id = provisional.id.call_id,
                .name = tool_name,
                .arguments_json = "{}",
                .provenance = .provider_executed,
            });
        },
        .authoritative_started => |started| {
            // Startless streamed provider-search results open their row here; do not latch `.tools` for them.
            if (ctx.state.cfg.minimalKernel() and !tool_presentation.isProviderSearchAlias(started.tool_name)) server.noteSteeringTool(ctx.state, started.id.call_id, true);
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer mem_utils.deinit_arena_ref(&arena_state);
            _ = try ctx.sendToolCallPending(arena_state.allocator(), .{
                .id = started.id.call_id,
                .name = started.tool_name,
                .arguments_json = started.arguments_json orelse "{}",
                .argument_integrity = started.argument_integrity,
                .resolved_display_target = started.resolved_display_target,
                .toolbox_entry = started.toolbox_entry,
                .mcp_server_hint = started.mcp_server_hint,
            });
        },
        .terminal => |terminal| {
            if (ctx.state.cfg.minimalKernel()) server.noteSteeringTool(ctx.state, terminal.id.call_id, false);
            try ctx.sendProviderTerminal(terminal.id.call_id, terminal.outcome, terminal.result);
        },
        // ACP sends a command's status from its own sink (`onCommandStatus`).
        .progress, .command_status, .turn_finished => {},
    }
}

fn pushSystemNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const message_id = ctx.operationalMessageId();
    // No system notice says why a turn ended. The text of a turn that ends on
    // an error goes through pushTurnFailureNotice, and the one system notice
    // that comes with a turn's end, the provider length limit warning, sits
    // beside the reply and the max_output_tokens stop reason, so a client
    // that ignores it loses nothing (`tests/tla/acp/AcpNotices.tla`
    // NoTurnEndingNotice).
    // Display only: a failed send (a closed client or no memory) drops this text, but must not end the turn, which still answers session/prompt with its stop reason.
    if (ctx.state.client_notices) return ctx.sendNotice(.warning, text) catch |err| {
        debug_trace.logf("acp", "dropped system notice for ACP: bytes={d}: {t}", .{ text.len, err });
    };
    ctx.sendNoticeAsText(message_id, text) catch |err| {
        debug_trace.logf("acp", "dropped system notice for ACP: bytes={d}: {t}", .{ text.len, err });
    };
}

/// The text that ends a turn on an error, such as a provider's error event or
/// a reply in the wrong language. The prompt then answers with a JSON-RPC
/// error, so this text is the only reason the turn ended, and ACP v1 says an
/// agent must not rely on a notice for that. It stays an agent message for
/// every client (`tests/tla/acp/AcpNotices.tla` NoTurnEndingNotice).
fn pushTurnFailureNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // A failed send (a closed client or no memory) must not end the turn early: the prompt still answers with its error.
    ctx.sendOwnText(ctx.operationalMessageId(), text) catch |err| {
        debug_trace.logf("acp", "dropped turn failure text for ACP: bytes={d}: {t}", .{ text.len, err });
    };
}

/// The ACP v1 severity a hook's notice shows with: a warning for a failed or dropped hook answer, `info` otherwise.
fn hookNoticeSeverity(tone: agent_runtime.HookNoticeTone) []const u8 {
    return switch (tone) {
        .neutral => "info",
        .warning => "warning",
    };
}

/// A hook's notice. A client that set `session.notices` gets an ACP v1 Session Notice with the tone as its
/// severity; any other client gets the notice as agent text, as before.
fn pushHookNotice(raw_ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
    if (comptime host_target.is_wasm) return;
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.state.client_notices) return pushSystemNotice(raw_ctx, text);
    ctx.sendHookNotice(tone, text) catch |err| {
        debug_trace.logf("hooks", "dropped hook notice for ACP: bytes={d}: {t}", .{ text.len, err });
    };
}

/// Shows a settings or model change's hook notices on `session_id`. Such a change has no prompt
/// turn. A client that did not set `session.notices` gets nothing: agent text outside a turn would
/// show as a stray assistant message.
pub fn sendSettingsHookNotices(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    notices: []const agent_runtime.HookNotice,
) void {
    if (comptime host_target.is_wasm) return;
    if (notices.len == 0) return;
    if (!state.client_notices) {
        if (debug_trace.isScopeEnabled("hooks")) {
            for (notices) |notice| {
                debug_trace.logf("hooks", "kept hook notice off ACP: client has no notices: bytes={d}", .{notice.text.len});
            }
        }
        return;
    }
    var ctx: AcpContext = .{ .alloc = alloc, .state = state, .session_id = session_id };
    for (notices) |notice| {
        pushHookNotice(&ctx, notice.tone, notice.text) catch |err| {
            debug_trace.logf("hooks", "dropped settings hook notice for ACP: bytes={d}: {t}", .{ notice.text.len, err });
        };
    }
}

/// Shows the startup notes once per process, on the first session that starts, each as a warning or an info notice.
/// A client without `session.notices` gets none: agent text outside a turn would show as a stray message.
pub fn sendStartupNotes(state: *server.ServerState, session_id: []const u8) void {
    if (comptime host_target.is_wasm) return;
    const notes = state.startup_notes.items;
    if (notes.len == 0) return;
    defer state.clearStartupNotes();
    if (!state.client_notices) {
        for (notes) |note| if (note.warning) {
            // Best-effort stderr fallback when the client lacks session.notices, keeping stdout JSON-RPC framed (RULES S6).
            std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), note.text) catch {};
            std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), "\n") catch {};
        };
        debug_trace.logf("acp", "kept startup notes off ACP: client has no notices: count={d}", .{notes.len});
        return;
    }
    var ctx: AcpContext = .{ .alloc = state.alloc, .state = state, .session_id = session_id };
    for (notes) |note| {
        ctx.sendNotice(if (note.warning) .warning else .info, note.text) catch |err| {
            debug_trace.logf("acp", "dropped startup note for ACP: bytes={d}: {t}", .{ note.text.len, err });
        };
    }
}

/// Sends a notice of the session store's, such as that converting a v1
/// session is slow or that the subagent host left out a subagent it can't
/// read. It can hold text from the session's files, so it is made
/// terminal-safe. A client that shows notices gets an ACP v1 Session Notice,
/// and another gets agent text only while an open replays the session's
/// history: as with the startup notes, agent text outside a turn would show
/// as a stray message. The model never reads it.
pub fn sendStoreNotice(state: *server.ServerState, session_id: []const u8, text: []const u8, replays_history: bool) void {
    if (!state.client_notices and !replays_history) {
        debug_trace.logf("acp", "kept a store notice off ACP: client has no notices and the open replays no history: bytes={d}", .{text.len});
        return;
    }
    const safe = text_utils.dupeTerminalSafeText(state.alloc, text) catch {
        debug_trace.logf("acp", "dropped a store notice for ACP: bytes={d}: OutOfMemory", .{text.len});
        return;
    };
    defer mem_utils.free(state.alloc, safe);
    var ctx: AcpContext = .{ .alloc = state.alloc, .state = state, .session_id = session_id };
    const sent = if (state.client_notices) ctx.sendNotice(.info, safe) else sent: {
        var message_id: acp_types.MessageIdBuffer = undefined;
        break :sent ctx.sendNoticeAsText(acp_types.generateMessageId(&message_id), safe);
    };
    sent catch |err| debug_trace.logf("acp", "dropped a store notice for ACP: bytes={d}: {t}", .{ text.len, err });
}

/// Sends the store notices that the subagent host held while the session
/// opened (`sendStoreNotice`), then frees them.
pub fn sendHeldStoreNotices(state: *server.ServerState, session_id: []const u8, replays_history: bool) void {
    defer state.clearStoreNotices();
    for (state.store_notices.items) |text| sendStoreNotice(state, session_id, text, replays_history);
}

/// ACP sends a notice as plain text, so the topic is not shown. A session
/// notice, such as the served-model notice, reaches libfx too
/// (`tests/tla/acp/AcpNotices.tla` LibfxOtherwisePlain).
fn pushSessionNotice(raw_ctx: *anyopaque, _: []const u8, text: []const u8) !void {
    return pushInfoNotice(raw_ctx, text);
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    // Skill discovery already traces each skipped entry. Keep it out of chat.
    if (skill_runtime.isDiagnosticSummary(text)) return;
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // libfx never shows what fx put in the model's context, so its kernel
    // sends none: its text stays the model's text and the notices it shows,
    // with no line break for a notice it would hide
    // (`tests/tla/acp/AcpNotices.tla` LibfxShowsNoContext).
    if (ctx.state.cfg.minimalKernel()) {
        debug_trace.logf("acp", "kept context notice off libfx: bytes={d}", .{text.len});
        return;
    }
    return pushInfoNotice(raw_ctx, text);
}

/// A context or session notice, once each per live session.
fn pushInfoNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return;
    if (!try session.session_rt.claimContextNotice(ctx.alloc, text)) return;
    // ACP v1 Session Notices where the client shows them;
    // otherwise a message, as ACP allows.
    if (ctx.state.client_notices) return ctx.sendNotice(.info, text) catch |err| {
        debug_trace.logf("acp", "dropped info notice for ACP: bytes={d}: {t}", .{ text.len, err });
    };
    try pushSystemNotice(raw_ctx, text);
}

fn pushDiffBlock(raw_ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
    defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    // A diff is conversation content for every client, never a notice.
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const message_id = ctx.operationalMessageId();
    if (payload.preview.len == 0) return;
    // Display only: a failed send (a closed client or no memory) drops this text, but must not end the turn, which still answers session/prompt with its stop reason.
    ctx.sendOwnText(message_id, payload.preview) catch |err| {
        debug_trace.logf("acp", "dropped diff preview for ACP: bytes={d}: {t}", .{ payload.preview.len, err });
    };
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const id = lifecycle_id orelse return;
    try ctx.finishCommandOutput(id.call_id);
}

fn pushHttpError(raw_ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    // The CLI, the TUI, and subagents format the error the same way, which
    // masks every key the provider quotes (RULES A1, RULES S3).
    const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
    // An older fx changed the shared fx login, and fx could not check the
    // account: the turn ends asking the person to confirm it, not on the
    // gateway's refusal of the token it had.
    const msg = if (std.mem.eql(u8, detail, credentials.older_fx_changed_login_message))
        try ctx.alloc.dupe(u8, credentials.older_fx_changed_login_cli_message)
    else if (auth_failure) |failure|
        try failure.renderText(ctx.alloc)
    else
        try gateway_error_format.formatHttpErrorMessage(ctx.alloc, status, detail);
    defer mem_utils.free(ctx.alloc, msg);
    // The failure that ends the turn stays an agent message even for a
    // client that shows notices: a failed turn returns only its stop reason,
    // and ACP v1 says an agent must not rely on a notice to report a fatal
    // error (`tests/tla/acp/AcpNotices.tla` FailureReportIsMessage).
    ctx.sendOwnText(ctx.operationalMessageId(), msg) catch |err| {
        debug_trace.logf("acp", "dropped HTTP error text for ACP: bytes={d}: {t}", .{ msg.len, err });
    };
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const id = lifecycle_id orelse return;
    try ctx.sendCommandOutput(id.call_id, stream, chunk);
}

/// A command's status line (`fx session status`), from a bridge task, on its
/// shell call's card. The bridge cleaned the text.
fn onCommandStatus(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendCommandStatus(lifecycle_id.call_id, text) catch |err| {
        debug_trace.logf("acp", "command status not sent err={t} dropped=status bytes={d}", .{ err, text.len });
    };
}

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendToolCallProgressText(lifecycle_id.call_id, text) catch |err| {
        debug_trace.logf("mcp", "failed to publish ACP MCP progress err={t}", .{err});
    };
}

const AcpInputResponse = struct {
    key: []const u8,
    json: []u8,

    fn deinit(self: *AcpInputResponse, alloc: Allocator) void {
        mem_utils.free(alloc, self.json);
        self.* = undefined;
    }
};

/// A question fx declined, said by the two paths `pushInfoNotice` chooses between: an ACP v1 notice for a client that
/// advertised them, else an operational message. A repeat is not dropped, so each refused call is told.
fn tellAcpMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    const ctx = responder.acp;
    if (ctx.state.client_notices) return ctx.sendNotice(.info, text) catch |err| debug_trace.logf("mcp", "MCP declined-question notice not sent err={t}", .{err});
    pushSystemNotice(@ptrCast(ctx), text) catch |err| debug_trace.logf("mcp", "MCP declined-question notice not sent err={t}", .{err});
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
        .{ .refuse_secret_fields = refusesSecretFields(origin) },
    );
    defer {
        for (requests) |*request| request.deinit(alloc);
        mem_utils.free(alloc, requests);
    }
    if (requests.len == 0) return error.McpInputRequired;

    const responses = try alloc.alloc(AcpInputResponse, requests.len);
    var response_count: usize = 0;
    errdefer {
        for (responses[0..response_count]) |*response| response.deinit(alloc);
        mem_utils.free(alloc, responses);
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
            if (!responder.acp.state.client_elicitation.supports(input_request.mode)) {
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
    defer mem_utils.deinit_writer_allocating(&out);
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
    mem_utils.free(alloc, responses);
    return result;
}

fn requestAcpElicitation(
    responder: *AcpElicitationResponderContext,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    input_request: mcp_elicitation.Request,
) ![]u8 {
    const state = responder.acp.state;
    const outbound_id = (try server.beginOutboundRequest(state, .elicitation)) orelse
        return error.McpInputRequired;
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .elicitation)) |owned| {
            var response = owned;
            response.deinit(state.alloc);
        }
    };

    var id_buffer: [48]u8 = undefined;
    const url_id = if (input_request.mode == .url)
        try std.mem.print(&id_buffer, "fx-{d}", .{outbound_id})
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
    const form_rules: mcp_elicitation.Limits = .{ .refuse_secret_fields = refusesSecretFields(origin) };
    const display_message = try formatAcpElicitationMessage(alloc, origin, input_request);
    defer mem_utils.free(alloc, display_message);
    const params = try mcp_elicitation.projectToAcpCreateParams(
        alloc,
        input_request,
        .{ .session = .{
            .session_id = responder.acp.session_id,
            .tool_call_id = responder.tool_call_id,
        } },
        url_id,
        display_message,
        form_rules,
    );
    defer mem_utils.free(alloc, params);
    const wait = if (responder.acp.observer) |observer| observer.beginWait(.{
        .kind = if (input_request.mode == .url) .mcp_url else .mcp_form,
        .call_id = responder.tool_call_id,
        .external_id = outbound_id,
        .prompt = display_message,
        .schema_json = input_request.requested_schema_json,
        .server_name = waitServerName(origin),
    }) else null;
    var wait_finished = false;
    var wait_outcome: observation.WaitOutcome = .failed;
    var wait_error: ?[]const u8 = null;
    defer if (!wait_finished) if (wait) |value| value.end(if (responder.operation_cancel_flag != null and responder.operation_cancel_flag.?.load(.seq_cst)) .cancelled else wait_outcome, &.{}, wait_error);
    try state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id) },
        "elicitation/create",
        params,
    );

    const maybe_response = awaitAcpElicitationResponse(
        state,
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
    if (response.error_json != null) return error.McpInputRequired;
    const response_json = response.result_json orelse return error.McpInputRequired;

    var projected_request = try mcp_elicitation.parseRequest(alloc, .acp, params, form_rules);
    defer projected_request.deinit(alloc);
    const canonical_response = try mcp_elicitation.canonicalResponse(
        alloc,
        projected_request,
        response_json,
        form_rules,
    );
    errdefer mem_utils.free(alloc, canonical_response);
    const action = try mcp_elicitation.validateResponse(
        alloc,
        projected_request,
        canonical_response,
        form_rules,
    );
    var transition_state: mcp_elicitation.RequestState = .pending;
    // The MCP engine ties an answer to the call that asked, and drops it once that
    // call has ended, so its server counts as live here.
    const server_live = serverLive(origin, responder.acp.mcpHost() != null);
    const transition = mcp_elicitation.decideTransition(
        transition_state,
        bindingForAcpInput(responder, origin, outbound_id),
        answerBindingForAcpInput(responder, origin, null, outbound_id),
        acpAwakeMillis(),
        server_live,
    );
    switch (transition) {
        .consume => transition_state = .consumed,
        .reject => |rejection| return refusedAnswerError(rejection),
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
                errdefer mem_utils.free(state.alloc, retained_acp_id);
                try responder.accepted_legacy_urls.append(state.alloc, .{
                    .acp_id = retained_acp_id,
                });
                legacy_url_retained = true;
            }
        } else {
            const retained_id = try state.alloc.dupe(u8, url_id.?);
            errdefer mem_utils.free(state.alloc, retained_id);
            try responder.accepted_url_ids.append(state.alloc, retained_id);
        }
    }
    if (wait) |value| value.end(if (action == .accept) .accepted else if (action == .cancel) .cancelled else .denied, if (input_request.mode == .form) &.{canonical_response} else &.{}, null);
    wait_finished = true;
    return canonical_response;
}

/// Whether a form from `origin` is refused for a field that names a secret.
/// fx's own forms, such as ask_user_question's, hold fx's words and fixed
/// choices, not an MCP server's request for a secret.
fn refusesSecretFields(origin: tool_mcp_runtime.InputOrigin) bool {
    return origin.kind == .mcp_server;
}

/// The error for a client's answer that `decideTransition` refused. An
/// answer past the deadline is a timeout, as no answer is.
fn refusedAnswerError(rejection: mcp_elicitation.Rejection) error{ McpInputRequired, McpInputTimedOut } {
    return if (rejection == .late) error.McpInputTimedOut else error.McpInputRequired;
}

test "an ACP answer that came after its deadline reads as a timeout, and any other refused answer as unusable" {
    try std.testing.expectEqual(error.McpInputTimedOut, refusedAnswerError(.late));
    for ([_]mcp_elicitation.Rejection{ .removed_server, .wrong_scope }) |rejection| {
        try std.testing.expectEqual(error.McpInputRequired, refusedAnswerError(rejection));
    }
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
    state: *server.ServerState,
    id: u64,
    origin: tool_mcp_runtime.InputOrigin,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
) !?server.OutboundResponse {
    var watch: AcpElicitationWatch = .{};
    var select_buffer: [2]AcpElicitationWait = undefined;
    var select: std.Io.Select(AcpElicitationWait) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.response, server.awaitOutboundResponse, .{ state, id, server.OutboundKind.elicitation });
    select.concurrent(.watch, AcpElicitationWatch.run, .{ &watch, select.io, AcpElicitationCondition{
        .deadline_ms = origin.deadline_ms,
        .lifecycle_cancel_flag = origin.lifecycle_cancel_flag,
        .operation_cancel_flag = operation_cancel_flag,
    } }) catch |err| {
        server.cancelOutboundRequest(state, id);
        server.takeCancelledResponse(state, &select);
        return err;
    };
    const event = select.await() catch |err| {
        watch.stop(select.io);
        server.cancelOutboundRequest(state, id);
        while (select.cancel()) |item| switch (item) {
            .response => |maybe_response| if (maybe_response) |owned| {
                var response = owned;
                response.deinit(state.alloc);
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
            server.cancelOutboundRequest(state, id);
            server.takeCancelledResponse(state, &select);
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
        defer mem_utils.free(responder.acp.state.alloc, id);
        if (outcome == .completed) {
            var params: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinit_writer_allocating(&params);
            params.writer.writeAll("{\"elicitationId\":") catch continue;
            text_utils.writeJsonCompact(id, &params.writer) catch continue;
            params.writer.writeByte('}') catch continue;
            // Best-effort completion notification; cleanup continues on write failure.
            responder.acp.state.writer.writeNotification(
                alloc,
                "elicitation/complete",
                params.writer.buffered(),
            ) catch {};
        }
    }
    responder.accepted_url_ids.clearRetainingCapacity();
    for (responder.accepted_legacy_urls.items) |*accepted| {
        if (outcome != .completed) {
            server.removeLegacyUrl(responder.acp.state, accepted.acp_id);
        }
        accepted.deinit(responder.acp.state.alloc);
    }
    responder.accepted_legacy_urls.clearRetainingCapacity();
}

const mapToolKind = tool_call_presentation.mapToolKind;

const acpToolName = tool_call_presentation.acpToolName;

fn providerTerminalStatus(outcome: types.ToolOutcomeKind) ?acp_types.ToolCallStatus {
    return switch (outcome) {
        .completed => .completed,
        .denied, .cancelled, .failed => .failed,
        .deferred => null,
    };
}

test "ACP subagent titles and terminal descriptions share request projection" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "review", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\"}}" };
    const title = try tool_call_presentation.describeToolTitle(builtin_tools.registry, alloc, call);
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
    const title = try tool_call_presentation.describeToolTitle(builtin_tools.registry, alloc, .{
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

test "a native resume keeps a saved record that sends at once and drops one that would wait for the user" {
    // A request a crash cut off, then the resume of it that crashed too. Both
    // send at once: the host counts crashes, and the guard stops the turn.
    var first: recovery_rules.State = .{};
    const sending = recovery_rules.step(&first, .{ .start = .{} }, 1_000).save.?;
    var second: recovery_rules.State = .{};
    const resumed_once = recovery_rules.step(&second, .{ .start = .{ .resume_from = sending } }, 2_000).save.?;
    // A request that waited for its user to fix the account.
    var third: recovery_rules.State = .{};
    _ = recovery_rules.step(&third, .{ .start = .{} }, 1_000);
    const waiting = recovery_rules.step(&third, .{ .failed = .{ .kind = .quota } }, 1_500).save.?;

    try std.testing.expectEqual(sending, resumeRecord(sending, false).?);
    try std.testing.expectEqual(sending, resumeRecord(sending, true).?);
    try std.testing.expectEqual(resumed_once, resumeRecord(resumed_once, false).?);
    try std.testing.expect(resumeRecord(waiting, false) == null);
    try std.testing.expect(resumeRecord(null, false) == null);
}

/// Keeps a test's frames off stdout, which the test runner reads as its protocol.
fn discardFrameForTest(_: ?*anyopaque, _: []const u8) anyerror!void {}

test "a libfx steer cuts short a step that is Working, Thinking, or Generating, and waits for one that runs tools" {
    const cases = [_]struct { types.TurnPhase, bool }{
        .{ .working, true },
        .{ .thinking, true },
        .{ .generating, true },
        .{ .running, false },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed phase: {s}\n", .{@tagName(case[0])});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const alloc = arena_state.allocator();
        var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
        state.cfg.minimal_kernel = true;
        const session = &state.active_session.?;
        session.steering.open(alloc);
        try session.steering.enqueue(alloc, "use tabs");
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = case[0] } });
        try std.testing.expectEqual(case[1], session.cancel_flag.load(.seq_cst));
    }
}

test "a libfx steer waits for a step's tool call and cuts the step short once Working ends that phase in the same step" {
    const cases = [_]struct { types.TurnPhase, bool }{
        .{ .working, true },
        .{ .thinking, false },
        .{ .generating, false },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed phase: {s}\n", .{@tagName(case[0])});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const alloc = arena_state.allocator();
        var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
        state.cfg.minimal_kernel = true;
        const session = &state.active_session.?;
        session.steering.open(alloc);
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .running } });
        try session.steering.enqueue(alloc, "use tabs");
        try std.testing.expect(!session.steering.claimInterrupt(&session.cancel_flag));
        try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = case[0] } });
        try std.testing.expectEqual(case[1], session.cancel_flag.load(.seq_cst));
    }
}

test "a libfx boundary that hands the turn off spends the cancel the tools phase's end asked for" {
    for ([_]worker_runtime.SteeringBoundaryKind{ .model, .finalizing }) |kind| {
        errdefer std.debug.print("boundary: {s}\n", .{@tagName(kind)});
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const alloc = arena_state.allocator();
        var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
        state.cfg.minimal_kernel = true;
        const session = &state.active_session.?;
        session.steering.open(alloc);
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .running } });
        try std.testing.expect(!session.steering.requestHandoff(&session.cancel_flag));
        try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .working } });
        try std.testing.expect(session.cancel_flag.load(.seq_cst));

        try std.testing.expectEqual(worker_runtime.SteeringBoundaryResult.handoff, try takeSteeringBoundary(@ptrCast(&ctx), alloc, 1, kind));
        try std.testing.expect(!session.cancel_flag.load(.seq_cst));
        try std.testing.expect(session.steering.handoffPending());
    }
}

// The person's cancel still ends the turn: a handoff boundary leaves it.
test "a libfx boundary that hands the turn off keeps the person's cancel" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    state.cfg.minimal_kernel = true;
    const session = &state.active_session.?;
    session.steering.open(alloc);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .running } });
    _ = session.steering.requestHandoff(&session.cancel_flag);
    try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .working } });
    session.steering.cancelForUser(&session.cancel_flag);

    _ = try takeSteeringBoundary(@ptrCast(&ctx), alloc, 1, .model);
    try std.testing.expect(session.cancel_flag.load(.seq_cst));
}

test "libfx steering restores reply phase after boundary reset and skips non-blocking provisional and startless search rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    state.cfg.minimal_kernel = true;
    const session = &state.active_session.?;
    session.steering.open(alloc);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();

    // Simulate WASM boundary clearing `step` to null, then non-blocking `.running` restoring `.reply`.
    session.steering.noteBoundary();
    try std.testing.expectEqual(@as(?u64, null), session.steering.step);
    try pushEvent(@ptrCast(&ctx), .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 3, .phase = .running, .blocks_steering = false } });
    try std.testing.expectEqual(@as(?u64, 3), session.steering.step);
    try std.testing.expect(session.steering.claimHostInterrupt(1, &session.cancel_flag));
    _ = session.steering.takeInterrupt(&session.cancel_flag);
    session.cancel_flag.store(false, .seq_cst);

    // Non-blocking provisional web_search and startless authoritative_started exa_search leave `.reply`.
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "ws_1" },
        .tool_name = "web_search",
        .activity_kind = .read,
        .provider_executed = true,
        .blocks_steering = false,
    } });
    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "ex_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "exa_search",
        .activity_kind = .read,
    } });
    try std.testing.expect(session.steering.claimHostInterrupt(1, &session.cancel_flag));
    _ = session.steering.takeInterrupt(&session.cancel_flag);
    session.cancel_flag.store(false, .seq_cst);

    // Blocking provisional local web_search latches `.tools`.
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "ws_local" },
        .tool_name = "web_search",
        .activity_kind = .read,
        .provider_executed = true,
        .blocks_steering = true,
    } });
    try std.testing.expect(!session.steering.claimHostInterrupt(1, &session.cancel_flag));
}

test "an MCP identity lookup that runs out of memory fails the pending tool card" {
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
    try std.testing.expect((try mcp_state.catalog.hasTool("mcp_fake_echo", .unrestricted, null)) == .available);
    {
        var check = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer check.deinit();
        try std.testing.expect((try mcp_state.catalog.toolIdentity(check.allocator(), "mcp_fake_echo")) != null);
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    const call: ToolCall = .{ .id = "call_1", .name = "mcp_fake_echo", .arguments_json = "{}" };

    // Each allocation in turn fails, once. An out-of-memory error that the card
    // swallows shows up as a success after the induced failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        var ctx = AcpContext{
            .alloc = alloc,
            .state = &state,
            .session_id = "session_1",
            .captured_mcp_host = .{ .host = &mcp_state },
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

test "pendingToolCallId reports call_unknown when the card write fails" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, failEveryFrame);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectEqualStrings("call_unknown", try pendingToolCallId(&ctx, alloc, call));
}

test "ResumeRerun passes OutOfMemory up when its card cannot be announced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    // A host tool lets the rerun reach its card. The flag is already set, so
    // the host call stops before it allocates or waits for the client.
    var host_tool = builtin_tools.registry.lookup("read_file").?.*;
    state.host_tools.tools = (&host_tool)[0..1];
    defer state.host_tools.tools = &.{};
    var cancelled = std.atomic.Value(bool).init(true);
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };

    // Each allocation in turn fails, once. A card that swallows out of memory
    // shows up as a rerun that returns without error after the induced failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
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

test "ResumeRerun rejects invalid arguments, non-local provenance, and allocation failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var host_tool = builtin_tools.registry.lookup("read_file").?.*;
    host_tool.name = "lookup";
    host_tool.executor_kind = .host;
    host_tool.provider_executed = false;
    var provider_tool = host_tool;
    provider_tool.name = "provider_lookup";
    provider_tool.provider_executed = true;
    var builtin_tool = host_tool;
    builtin_tool.name = "local_builtin";
    builtin_tool.executor_kind = .read_file;
    var tools = [_]tool_dispatch.Tool{ host_tool, provider_tool, builtin_tool };
    state.host_tools.tools = &tools;
    defer state.host_tools.tools = &.{};

    var cancelled = std.atomic.Value(bool).init(false);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();
    const guard: ResumeRerun = .{
        .ctx = &ctx,
        .cancel_flag = &cancelled,
        .max_result_bytes = 1024,
        .call_ids = &.{"c1"},
    };

    try std.testing.expect(guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{\"q\":\"hi\"}" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{}", .argument_integrity = .malformed_json }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "[1]", .argument_integrity = .non_object_json }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{bad" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "[1]" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "\"text\"" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "null" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{\"a\":1}{\"b\":2}" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{\"a\":1,\"a\":2}" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{}", .provider_result = "{}" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{}", .provenance = .provider_executed }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{}", .provenance_known = false }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "provider_lookup", .arguments_json = "{}" }));
    try std.testing.expect(!guard.rerun(.{ .id = "c1", .name = "local_builtin", .arguments_json = "{}" }));
    try std.testing.expect(!guard.rerun(.{ .id = "other", .name = "lookup", .arguments_json = "{}" }));

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var oom_ctx = AcpContext{ .alloc = failing.allocator(), .state = &state, .session_id = "session_1" };
    defer oom_ctx.deinitPublishedToolCalls();
    const oom_guard: ResumeRerun = .{
        .ctx = &oom_ctx,
        .cancel_flag = &cancelled,
        .max_result_bytes = 1024,
        .call_ids = &.{"c1"},
    };
    try std.testing.expect(!oom_guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = "{\"q\":\"hi\"}" }));

    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const random = prng.random();
    const atoms = [_][]const u8{ "{", "}", "[", "]", ":", ",", "\"", "a", "1", "true", "null", " " };
    var buf: std.ArrayList(u8) = .empty;
    for (0..64) |_| {
        buf.clearRetainingCapacity();
        const len = random.intRangeAtMost(usize, 0, 12);
        for (0..len) |_| try buf.appendSlice(alloc, atoms[random.uintLessThan(usize, atoms.len)]);
        const raw = buf.items;
        const expected = (try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, raw)) == .valid;
        try std.testing.expectEqual(expected, guard.rerun(.{ .id = "c1", .name = "lookup", .arguments_json = raw }));
    }
}

test "recordToolCallRejected and recordToolCallFailed keep failure tool results in the journal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const Capture = struct {
        frames: std.ArrayList(u8) = .empty,
        fn append(raw: *anyopaque, a: Allocator, params_json: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.frames.appendSlice(a, params_json);
            try self.frames.append(a, '\n');
        }
        fn flush(_: *anyopaque, _: Allocator, _: []const u8) anyerror!void {}
    };
    var capture: Capture = .{};
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    const session = &state.active_session.?;
    try session.sink.openJournalForTest(alloc, session.session_id, .{ .context = &capture, .append_fn = Capture.append, .flush_fn = Capture.flush }, false);
    defer {
        session.sink.close();
        session.sink = .none;
    }
    session.sink.openProgressForTest();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = session.session_id };
    defer ctx.deinitPublishedToolCalls();

    try recordToolCallRejected(&ctx, alloc, .{ .id = "rej-1", .name = "lookup", .arguments_json = "{}" }, "bad args", null, null, .{});
    try recordToolCallFailed(&ctx, alloc, .{ .id = "fail-1", .name = "lookup", .arguments_json = "{}" }, "preflight err", null, null, .{});
    try recordToolCallRejected(&ctx, alloc, .{ .id = "", .name = "lookup", .arguments_json = "{}" }, "empty id", null, null, .{});

    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"id\":\"rej-1\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"output\":\"bad args\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"id\":\"fail-1\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"output\":\"preflight err\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items, "\"output\":\"empty id\"") == null);
}

test "recordToolCallFailed passes OutOfMemory up when its card cannot be announced" {
    var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer backing.deinit();
    var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, recordToolCallFailed(&ctx, failing.allocator(), call, "failed", null, null, .{}));
}

test "recordToolCallRejected passes OutOfMemory up when its card cannot be announced" {
    var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer backing.deinit();
    var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();
    const call: ToolCall = .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    try std.testing.expectError(error.OutOfMemory, recordToolCallRejected(&ctx, failing.allocator(), call, "refused", null, null, .{}));
}

test "executeToolCall passes OutOfMemory up when its card cannot be announced" {
    var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer backing.deinit();
    var failing = std.testing.FailingAllocator.init(backing.allocator(), .{ .fail_index = 0 });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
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
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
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

test "ACP ends a turn stopped at the crash-loop guard with the notice and its code" {
    const outcome = try promptExecutionFailure(std.testing.allocator, error.CrashLoop, .gateway);
    switch (outcome) {
        .rpc_error => |rpc_error| {
            try std.testing.expectEqual(ErrorCode.crash_loop, rpc_error.code);
            try std.testing.expectEqualStrings(recovery_rules.crash_loop_notice, rpc_error.message);
            try std.testing.expectEqualStrings("crash_loop", rpc_error.data.?.code);
            try std.testing.expect(rpc_error.data.?.model == null);
            try std.testing.expect(rpc_error.data.?.capability == null);
        },
        .stop_reason => return error.UnexpectedStopReason,
    }
}

test "ACP ends a turn whose compaction could not confirm its save by telling the client to reopen the session" {
    const outcome = try promptExecutionFailure(std.testing.allocator, error.SessionPersistenceUncertain, .gateway);
    switch (outcome) {
        .rpc_error => |rpc_error| {
            try std.testing.expectEqual(ErrorCode.internal_error, rpc_error.code);
            try std.testing.expectEqualStrings("Compaction could not confirm saved context. Reopen the session before retrying.", rpc_error.message);
        },
        .stop_reason => return error.UnexpectedStopReason,
    }
}

test "ACP maps selected-model image capability failures to one stable error" {
    const failures = [_]anyerror{
        error.ModelImageCapabilityUnavailable,
        error.SubscriptionNativeImageUnavailable,
    };
    for (failures) |failure| {
        const outcome = try promptExecutionFailure(std.testing.allocator, failure, .gateway);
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
    try std.testing.expectError(error.OutOfMemory, promptExecutionFailure(std.testing.allocator, error.OutOfMemory, .gateway));
}

test "provider terminal status maps only terminal outcomes" {
    try std.testing.expectEqual(acp_types.ToolCallStatus.completed, providerTerminalStatus(.completed).?);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, providerTerminalStatus(.failed).?);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, providerTerminalStatus(.denied).?);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, providerTerminalStatus(.cancelled).?);
    try std.testing.expect(providerTerminalStatus(.deferred) == null);
}

test "parsePromptInput extracts text blocks" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Hello world\"}]}";
    var result = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("Hello world", result.text);
}

test "parsePromptInput handles multiple text blocks" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Hello\"},{\"type\":\"text\",\"text\":\"World\"}]}";
    var result = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("Hello\nWorld", result.text);
}

test "parsePromptInput returns empty for missing prompt" {
    const alloc = std.testing.allocator;
    var result = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s1\"}", 1, null);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
}

test "parsePromptInput handles empty prompt array" {
    const alloc = std.testing.allocator;
    var result = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s1\",\"prompt\":[]}", 1, null);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
}

test "parsePromptInput accepts explicit recovery continuation metadata" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true}}}";
    var result = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
    try std.testing.expect(result.continue_recovery);
    try std.testing.expect(!result.fresh_output);
    try std.testing.expectEqual(@as(usize, 0), result.rerun_call_ids.len);
}

test "parsePromptInput reads whether a resume's host holds the turn's earlier output" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true,\"freshOutput\":true}}}";
    var result = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
    defer result.deinit(alloc);
    try std.testing.expect(result.continue_recovery);
    try std.testing.expect(result.fresh_output);
}

test "parsePromptInput reads whether the host stopped a resumed turn itself, as a close" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true,\"hostStopped\":true}}}";
    var stopped = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
    defer stopped.deinit(alloc);
    try std.testing.expect(stopped.continue_recovery);
    try std.testing.expect(stopped.host_stopped);
    var plain = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true}}}", 1, null);
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.host_stopped);
}

test "parsePromptInput reads a resume that ends its turn as cancelled, only on a resume" {
    const alloc = std.testing.allocator;
    var cancelled = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true,\"cancelled\":true}}}", 1, null);
    defer cancelled.deinit(alloc);
    try std.testing.expect(cancelled.continue_recovery);
    try std.testing.expect(cancelled.resume_cancelled);
    var plain = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true}}}", 1, null);
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.resume_cancelled);
    // A new prompt is never a cancelled resume.
    var fresh = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}],\"_meta\":{\"fx\":{\"cancelled\":true}}}", 1, null);
    defer fresh.deinit(alloc);
    try std.testing.expect(!fresh.continue_recovery);
    try std.testing.expect(!fresh.resume_cancelled);
}

test "parsePromptInput keeps the call ids a resume runs again and drops the rest" {
    const alloc = std.testing.allocator;
    const params =
        "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true,\"rerun\":[\"call-1\",7,\"\",\"call-2\"]}}}";
    var result = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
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
    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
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
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, params, 1, null));
}

test "parsePromptInput rejects empty image data" {
    const alloc = std.testing.allocator;
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"data\":\"\",\"mimeType\":\"image/png\"}]}";
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, params, 1, null));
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
        "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"_meta\":{\"fx\":{\"attachment\":3}}}]}",
        "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:raw\",\"_meta\":{\"fx\":{\"attachment\":3}}}]}",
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
    const reference = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\",\"_meta\":{\"fx\":{\"attachment\":3}}}]}";

    // Standard ACP hosts have no attachment store.
    try std.testing.expectError(error.UnsupportedPromptImage, parsePromptInputWithFirstImageId(alloc, reference, 1, null));

    var missing = TestAttachmentStore{ .id = 4, .bytes = "x" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, reference, 1, missing.store()));

    var empty = TestAttachmentStore{ .id = 3, .bytes = "" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, reference, 1, empty.store()));

    var oversized = TestAttachmentStore{ .id = 3, .bytes = "x", .too_large = true };
    try std.testing.expectError(error.ImageTooLarge, parsePromptInputWithFirstImageId(alloc, reference, 1, oversized.store()));

    const zero_id = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"_meta\":{\"fx\":{\"attachment\":0}}}]}";
    var unused = TestAttachmentStore{ .id = 0, .bytes = "x" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, zero_id, 1, unused.store()));
    try std.testing.expectEqual(@as(usize, 0), unused.taken);

    const ambiguous = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"host:original\",\"data\":\"aGVsbG8=\",\"_meta\":{\"fx\":{\"attachment\":3}}}]}";
    var stored = TestAttachmentStore{ .id = 3, .bytes = "x" };
    try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, ambiguous, 1, stored.store()));
    try std.testing.expectEqual(@as(usize, 0), stored.taken);

    const invalid_ref = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"sourceRef\":\"bad\\nref\",\"_meta\":{\"fx\":{\"attachment\":3}}}]}";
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

    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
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

        var parsed = try parsePromptInputWithFirstImageId(alloc, params, 1, null);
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

    var parsed = try parsePromptInputWithFirstImageId(alloc, params.written(), 1, null);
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
    var parsed = try parsePromptInputWithFirstImageId(probe.allocator(), params, 1, null);
    parsed.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (parsePromptInputWithFirstImageId(failing.allocator(), params, 1, null)) |input| {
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

test "ACP permission arguments return OutOfMemory when the parse runs out of memory, and bad JSON stays invalid" {
    var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = 0 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(
        error.OutOfMemory,
        writeValidatedToolArguments(once.allocator(), &out.writer, "{\"path\":\"README.md\"}"),
    );
    try std.testing.expect(once.induced);
    try std.testing.expectError(
        error.InvalidToolArgumentsJson,
        writeValidatedToolArguments(std.testing.allocator, &out.writer, "{\"path\":}"),
    );
}

test "acp exposes web_search progress updates" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeWebSearchProgressUpdate(alloc, &out.writer, "call_search", .{ .results_received = .{
        .query = "current news",
        .result_count = 4,
    } });

    try std.testing.expect(std.mem.find(u8, out.written(), "\"toolCallId\":\"call_search\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"status\":\"in_progress\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Found 4 results for current news") != null);
    try std.testing.expectEqual(acp_types.ToolCallKind.search, mapToolKind("web_search"));
}

test "ACP tool notifications preserve UTF-8 for clipped and unsafe output" {
    const alloc = std.testing.allocator;
    var model_output: [202]u8 = undefined;
    @memset(model_output[0..199], 'x');
    model_output[199] = 0xc3;
    model_output[200] = 0xa9;
    model_output[201] = 'z';

    const preview = try tool_call_presentation.toolUpdateContentText(alloc, true, model_output[0..]);
    defer alloc.free(preview);
    try std.testing.expectEqual(@as(usize, 199), preview.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview));

    const unsafe_preview = try tool_call_presentation.toolUpdateContentText(alloc, false, "command output: \xff");
    defer alloc.free(unsafe_preview);
    try std.testing.expectEqualStrings(
        "binary or non-utf8 tool output omitted",
        unsafe_preview,
    );
    try std.testing.expect(std.unicode.utf8ValidateSlice(unsafe_preview));

    for ([_][]const u8{ preview, unsafe_preview }, 0..) |content, index| {
        var update: std.Io.Writer.Allocating = .init(alloc);
        defer update.deinit();
        try acp_types.writeToolCallUpdate(
            &update.writer,
            if (index == 0) "call_clipped" else "call_unsafe",
            if (index == 0) .failed else .completed,
            content,
        );

        var params: std.Io.Writer.Allocating = .init(alloc);
        defer params.deinit();
        try acp_types.writeSessionUpdate(
            &params.writer,
            "session_1",
            update.written(),
        );

        var notification: std.Io.Writer.Allocating = .init(alloc);
        defer notification.deinit();
        try notification.writer.writeAll(
            "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":",
        );
        try notification.writer.writeAll(params.written());
        try notification.writer.writeByte('}');

        try std.testing.expect(std.unicode.utf8ValidateSlice(notification.written()));
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            notification.written(),
            .{},
        );
        defer parsed.deinit();
    }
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
            // completed: it stays in the text. An explicit status is a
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
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: ProgressCapture = .{ .alloc = alloc };
    defer capture.out.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, ProgressCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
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
    try std.testing.expectEqual(@as(usize, 1), ctx.command_output_tails.items.len);
    try pushCommandOutputComplete(&ctx, first);
    try ctx.sendToolCallError(first.call_id, "failed");
    try onCommandOutputChunk(&ctx, second, .stdout, "\xf0\x90");
    try ctx.sendToolCallCompletedWithCommandResult(second.call_id, "completed", null);
    try std.testing.expectEqual(@as(usize, 0), ctx.command_output_tails.items.len);

    const first_text = try capture.progressText(first.call_id);
    defer alloc.free(first_text);
    try std.testing.expectEqualStrings("a\xd0\xafb\xf0\x90\x90\x80\\xff\\xd0", first_text);
    const second_text = try capture.progressText(second.call_id);
    defer alloc.free(second_text);
    try std.testing.expectEqualStrings("go \xe2\x82\xac\\xf0\\x90", second_text);
}

/// The text of a parsed `tool_call_update`'s first content, or null when it
/// has none. Borrows from `update`.
fn contentText(update: std.json.Value) ?[]const u8 {
    const content = update.object.get("content") orelse return null;
    return content.array.items[0].object.get("content").?.object.get("text").?.string;
}

// A web search's query and a fetch's address are the model's words. Their
// progress updates lose their escapes before the label clips them, so fx's
// "..." is never read into a link that the clip left open.
test "ACP web progress updates show the query and the address without escapes, with fx's ellipsis outside any link" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const Case = struct { progress: union(enum) { search: types.WebSearchProgress, fetch: types.WebFetchProgress }, shown: []const u8 };
    for ([_]Case{
        .{ .progress = .{ .search = .{ .query_started = "\x1b[31mred\x1b[0m query" } }, .shown = "Searching red query" },
        .{ .progress = .{ .search = .{ .results_received = .{ .query = link ++ "docs\x1b]8;;\x1b\\", .result_count = 2 } } }, .shown = "Found 2 results for [docs](https://a.example)" },
        .{ .progress = .{ .search = .{ .query_started = link ++ text_utils.repeat("q", 130) } }, .shown = "Searching [" ++ text_utils.repeat("q", 117) ++ "](https://a.example)..." },
        .{ .progress = .{ .fetch = .{ .fetching = "https://a.example/\x1b[31mpage" } }, .shown = "Fetching https://a.example/page" },
        .{ .progress = .{ .fetch = .{ .converting = "https://a.example/\x1b[1mpage\x1b[0m" } }, .shown = "Converting https://a.example/page" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.shown});
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        switch (case.progress) {
            .search => |progress| try writeWebSearchProgressUpdate(alloc, &out.writer, "call_web", progress),
            .fetch => |progress| try writeWebFetchProgressUpdate(alloc, &out.writer, "call_web", progress),
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.shown, contentText(parsed.value).?);
    }
}

test "ACP web progress labels count only the text a link shows and close a link the clip cuts" {
    const alloc = std.testing.allocator;
    const link = "\x1b]8;;https://a.example\x1b\\";
    const close = "\x1b]8;;\x1b\\";
    const target = "](https://a.example)";
    const Case = struct { name: []const u8, progress: union(enum) { search: types.WebSearchProgress, fetch: types.WebFetchProgress }, shown: []const u8 };
    for ([_]Case{
        .{
            .name = "a link at the start that the clip cuts",
            .progress = .{ .search = .{ .query_started = link ++ text_utils.repeat("q", 130) ++ close } },
            .shown = "Searching [" ++ text_utils.repeat("q", 117) ++ target ++ "...",
        },
        .{
            .name = "a link in the middle, whose Markdown takes no columns",
            .progress = .{ .search = .{ .query_started = "see " ++ link ++ "docs" ++ close ++ " " ++ text_utils.repeat("w", 111) } },
            .shown = "Searching see [docs" ++ target ++ " " ++ text_utils.repeat("w", 111),
        },
        .{
            .name = "a link that ends at the clip",
            .progress = .{ .search = .{ .results_received = .{ .query = text_utils.repeat("q", 113) ++ link ++ "docs" ++ close ++ " and more", .result_count = 1 } } },
            .shown = "Found 1 result for " ++ text_utils.repeat("q", 113) ++ "[docs" ++ target ++ "...",
        },
        .{
            .name = "a link that would open just after the clip",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("q", 117) ++ link ++ "docs" ++ close } },
            .shown = "Searching " ++ text_utils.repeat("q", 117) ++ "...",
        },
        .{
            .name = "wide characters, cut by columns between two of them",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("\u{754c}", 61) } },
            .shown = "Searching " ++ text_utils.repeat("\u{754c}", 58) ++ "...",
        },
        .{
            .name = "an address with a link that the clip cuts",
            .progress = .{ .fetch = .{ .fetching = link ++ text_utils.repeat("p", 100) ++ close } },
            .shown = "Fetching [" ++ text_utils.repeat("p", 93) ++ target ++ "...",
        },
        .{
            .name = "an address being converted, with a link that the clip cuts",
            .progress = .{ .fetch = .{ .converting = link ++ text_utils.repeat("p", 100) ++ close } },
            .shown = "Converting [" ++ text_utils.repeat("p", 93) ++ target ++ "...",
        },
        // A zero-width mark right after the escapes at the clip takes no
        // columns, but the cut never keeps it and the escapes before it,
        // which would open a link for text the clip drops.
        .{
            .name = "a link that would open just after the clip, before a zero-width space",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("q", 117) ++ link ++ "\u{200b}docs" ++ close } },
            .shown = "Searching " ++ text_utils.repeat("q", 117) ++ "...",
        },
        .{
            .name = "a link that would open just after the clip, before a combining accent",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("q", 117) ++ link ++ "\u{0301}docs" ++ close } },
            .shown = "Searching " ++ text_utils.repeat("q", 117) ++ "...",
        },
        .{
            .name = "a link that would open just after the clip, before a newline",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("q", 117) ++ link ++ "\ndocs" ++ close } },
            .shown = "Searching " ++ text_utils.repeat("q", 117) ++ "...",
        },
        .{
            .name = "a link that would open one column before the clip, on a zero-width space and a wide character",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("q", 116) ++ link ++ "\u{200b}\u{754c}docs" ++ close } },
            .shown = "Searching " ++ text_utils.repeat("q", 116) ++ "...",
        },
        .{
            .name = "a style that would open just after the clip, before a combining accent",
            .progress = .{ .search = .{ .query_started = text_utils.repeat("q", 117) ++ "\x1b[1m\u{0301}bold\x1b[0m" } },
            .shown = "Searching " ++ text_utils.repeat("q", 117) ++ "...",
        },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        switch (case.progress) {
            .search => |progress| try writeWebSearchProgressUpdate(alloc, &out.writer, "call_web", progress),
            .fetch => |progress| try writeWebFetchProgressUpdate(alloc, &out.writer, "call_web", progress),
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.shown, contentText(parsed.value).?);
    }
}

test "ACP final tool updates lose their escapes when they fail, hold only escapes, or hold no text" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: ProgressCapture = .{ .alloc = alloc };
    defer capture.out.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, ProgressCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();

    try ctx.sendToolCallErrorWithCommandResult("call_failed", "\x1b[31mfailed\x1b[0m \x1b]8;;https://a.example/\x01x\x07docs\x1b]8;;\x07", null);
    try ctx.sendToolCallCompletedWithCommandResult("call_escapes", "\x1b[31m\x1b[0m", null);
    try ctx.sendToolCallCompletedWithCommandResult("call_none", null, null);

    const Want = struct { id: []const u8, status: []const u8, text: ?[]const u8 };
    const wants = [_]Want{
        .{ .id = "call_failed", .status = "failed", .text = "failed docs" },
        .{ .id = "call_escapes", .status = "completed", .text = "" },
        .{ .id = "call_none", .status = "completed", .text = null },
    };
    var frames = std.mem.splitScalar(u8, capture.out.items, '\n');
    var seen: usize = 0;
    while (frames.next()) |frame| {
        if (frame.len == 0) continue;
        try std.testing.expect(std.mem.find(u8, frame, "\\u001b") == null);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?;
        const want = wants[seen];
        try std.testing.expectEqualStrings(want.id, update.object.get("toolCallId").?.string);
        try std.testing.expectEqualStrings(want.status, update.object.get("status").?.string);
        if (want.text) |expected| try std.testing.expectEqualStrings(expected, contentText(update).?) else try std.testing.expect(contentText(update) == null);
        seen += 1;
    }
    try std.testing.expectEqual(wants.len, seen);
}

test "ACP command output from a worker thread keeps its own lock beside the turn's cards" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: ProgressCapture = .{ .alloc = alloc };
    defer capture.out.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, ProgressCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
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
        try ctx.sendToolCallCompletedWithCommandResult(call_id, "done", null);
        try ctx.published_tool_calls.ensureUnusedCapacity(alloc, 1);
        ctx.published_tool_calls.putAssumeCapacity(try alloc.dupe(u8, call_id), .{ .card = .finished, .state = .published });
    }
    worker.join();
    try ctx.sendToolCallCompletedWithCommandResult("call_worker", "done", null);
    try std.testing.expectEqual(@as(usize, 0), ctx.command_output_tails.items.len);

    const worker_text = try capture.progressText("call_worker");
    defer alloc.free(worker_text);
    try std.testing.expectEqualStrings(text_utils.repeat("\xd0\xaf\n\xf0\x9f\x98\x80", rounds), worker_text);
    const main_text = try capture.progressText("call_main_7");
    defer alloc.free(main_text);
    try std.testing.expectEqualStrings("\\xe2\\x82", main_text);
}

test "ACP command progress holds an escape split per stream and keeps a split link a link" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: ProgressCapture = .{ .alloc = alloc };
    defer capture.out.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, ProgressCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();

    const call: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_colors" };
    try onCommandOutputChunk(&ctx, call, .stdout, "a\x1b[3");
    try onCommandOutputChunk(&ctx, call, .stderr, "\x1b]8;;https://b.example\x07x");
    try onCommandOutputChunk(&ctx, call, .stdout, "1mred\x1b]8;;https://a.example\x1b");
    try onCommandOutputChunk(&ctx, call, .stderr, "y\x1b]8;;\x07");
    try onCommandOutputChunk(&ctx, call, .stdout, "\\li");
    try onCommandOutputChunk(&ctx, call, .stdout, "nk\x1b]8;;\x1b\\ end");
    // Nothing is held once each escape and link ended.
    try std.testing.expectEqual(@as(usize, 0), ctx.command_output_tails.items.len);
    // An escape that the output ends inside shows nothing.
    try onCommandOutputChunk(&ctx, call, .stdout, ".\x1b[3");
    try std.testing.expectEqual(@as(usize, 1), ctx.command_output_tails.items.len);
    try pushCommandOutputComplete(&ctx, call);
    try ctx.sendToolCallCompletedWithCommandResult(call.call_id, "completed", null);
    try std.testing.expectEqual(@as(usize, 0), ctx.command_output_tails.items.len);

    const text = try capture.progressText(call.call_id);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("a[x](https://b.example)red[y](https://b.example)[li](https://a.example)[nk](https://a.example) end.", text);
}

test "an ACP reply holds an escape split across deltas until the next reply starts" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    defer ctx.deinitPublishedToolCalls();

    try pushText(@ptrCast(&ctx), .assistant_started);
    for ([_][]const u8{ "the \x1b[3", "1mred\x1b[0m \x1b]8;;https://a.example\x07li", "nk\x1b]8;;\x07 done" }) |delta| {
        try pushText(@ptrCast(&ctx), .{ .assistant_source = delta });
    }
    try std.testing.expectEqualStrings("the red [li](https://a.example)[nk](https://a.example) done", capture.text.items);

    // A new reply starts with no escape or link of the last one.
    capture.text.clearRetainingCapacity();
    try pushText(@ptrCast(&ctx), .{ .assistant_source = " \x1b]8;;https://a.example\x07a\x1b]8;;http" });
    try pushText(@ptrCast(&ctx), .assistant_started);
    try pushText(@ptrCast(&ctx), .{ .assistant_source = "s://b.example\x07b" });
    try std.testing.expectEqualStrings(" [a](https://a.example)s://b.example\x07b", capture.text.items);
    try std.testing.expectEqual(@as(usize, 0), capture.empty_chunks);
}

/// Records the frames the JSON-RPC writer sends, for the hook notice test.
const HookNoticeCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *HookNoticeCapture = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, frame);
    }
};

test "a store notice is a Session Notice where the client shows them, agent text only while an open replays history, and shows control bytes as text" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, HookNoticeCapture.write);
    // A subagent id from the session's log, with escape bytes in it.
    const text = "fx left out subagent reviewer (x\x1b[2J\x1b]0;pwned\x07y).";
    // Each control byte shown as text, its backslash escaped in the JSON.
    const shown = "fx left out subagent reviewer (x\\\\x1b[2J\\\\x1b]0;pwned\\\\x07y).";
    for ([_]bool{ true, false }, [_][]const u8{ "\"sessionUpdate\":\"notice\"", "\"sessionUpdate\":\"agent_message_chunk\"" }) |notices, kind| {
        state.client_notices = notices;
        capture.bytes.clearRetainingCapacity();
        sendStoreNotice(&state, "session_1", text, true);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture.bytes.items, "session/update"));
        try std.testing.expect(std.mem.find(u8, capture.bytes.items, kind) != null);
        try std.testing.expect(std.mem.find(u8, capture.bytes.items, shown) != null);
        try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\\u001b") == null);
        try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\\u0007") == null);
    }
    // With no history replayed, a client that shows notices still gets one,
    // and any other gets none.
    state.client_notices = true;
    capture.bytes.clearRetainingCapacity();
    sendStoreNotice(&state, "session_1", text, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\""));
    state.client_notices = false;
    capture.bytes.clearRetainingCapacity();
    sendStoreNotice(&state, "session_1", text, false);
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);
    // Held notices are sent once, then freed.
    try state.store_notices.append(alloc, try alloc.dupe(u8, text));
    sendHeldStoreNotices(&state, "session_1", true);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture.bytes.items, "session/update"));
    try std.testing.expectEqual(@as(usize, 0), state.store_notices.items.len);
}

test "every held store notice is sent once, in order, each as its own message, then freed" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, HookNoticeCapture.write);
    state.client_notices = false;
    const texts = [_][]const u8{ "fx left out subagent reviewer.", "fx left out subagent tester." };
    for (texts) |text| try state.store_notices.append(alloc, try alloc.dupe(u8, text));
    sendHeldStoreNotices(&state, "session_1", true);
    const frames = capture.bytes.items;
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, frames, "session/update"));
    const first = std.mem.find(u8, frames, texts[0]) orelse return error.TestUnexpectedResult;
    const second = std.mem.find(u8, frames, texts[1]) orelse return error.TestUnexpectedResult;
    try std.testing.expect(first < second);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frames, texts[0]));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frames, texts[1]));
    // Each notice is a message of its own, not a second part of the first.
    const key = "\"messageId\":\"";
    const first_id_at = (std.mem.find(u8, frames, key) orelse return error.TestUnexpectedResult) + key.len;
    const second_id_at = (std.mem.findPos(u8, frames, first_id_at, key) orelse return error.TestUnexpectedResult) + key.len;
    const first_id = frames[first_id_at..][0 .. std.mem.findScalar(u8, frames[first_id_at..], '"') orelse return error.TestUnexpectedResult];
    const second_id = frames[second_id_at..][0 .. std.mem.findScalar(u8, frames[second_id_at..], '"') orelse return error.TestUnexpectedResult];
    try std.testing.expect(!std.mem.eql(u8, first_id, second_id));
    try std.testing.expectEqual(@as(usize, 0), state.store_notices.items.len);
}

test "a hook notice is an ACP notice when the client set notices, and agent text when not" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, HookNoticeCapture.write);
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    const text = "Hook fail-open failed: exited with code 1: oops";

    state.client_notices = true;
    try pushHookNotice(@ptrCast(&ctx), .warning, text);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\",\"severity\":\"warning\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "agent_message_chunk") == null);

    capture.bytes.clearRetainingCapacity();
    state.client_notices = false;
    try pushHookNotice(@ptrCast(&ctx), .warning, text);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"agent_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\"") == null);
}

test "no sender sends an empty agent chunk: live text, a notice, or reasoning" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, HookNoticeCapture.write);
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    try ctx.sendAgentText(ctx.assistantMessageId(), "");
    try ctx.sendNoticeAsText(ctx.operationalMessageId(), "");
    try pushReasoningDelta(@ptrCast(&ctx), "");
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);

    try pushReasoningDelta(@ptrCast(&ctx), "thinking");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, capture.bytes.items, "\"sessionUpdate\":\"agent_thought_chunk\""));
}

test "a settings hook notice reaches an ACP client only when it set notices" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, HookNoticeCapture.write);
    const notices = [_]agent_runtime.HookNotice{
        .{ .tone = .warning, .text = "Hook guard failed: exited with code 1: oops" },
        .{ .tone = .neutral, .text = "Hook lint: checked 3 files" },
    };

    state.client_notices = false;
    sendSettingsHookNotices(&state, alloc, "session_1", &notices);
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);

    state.client_notices = true;
    sendSettingsHookNotices(&state, alloc, "session_1", &notices);
    // Each notice once, in order, with its own severity.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\""));
    try expectInOrder(capture.bytes.items, &.{
        "\"severity\":\"warning\",\"title\":\"Hook guard failed: exited with code 1: oops\"",
        "\"severity\":\"info\",\"title\":\"Hook lint: checked 3 files\"",
    });
    try std.testing.expect(std.mem.find(u8, capture.bytes.items, "agent_message_chunk") == null);
}

/// Fails unless each of `parts` appears in `frames` once, in this order.
fn expectInOrder(frames: []const u8, parts: []const []const u8) !void {
    var from: usize = 0;
    for (parts) |part| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frames, part));
        const at = std.mem.findPos(u8, frames, from, part) orelse return error.TestUnexpectedResult;
        from = at + part.len;
    }
}

test "every startup note is sent once, in order, with its severity, then cleared" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: HookNoticeCapture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, HookNoticeCapture.write);
    const notes = [_]server.StartupNote{
        .{ .text = @constCast("Profile settings.json has an unknown key"), .warning = true },
        .{ .text = @constCast("Loaded 2 skills"), .warning = false },
    };

    // A client with no notices gets none, and the notes are cleared.
    state.client_notices = false;
    for (notes) |note| try state.startup_notes.append(state.alloc, .{ .text = try state.alloc.dupe(u8, note.text), .warning = note.warning });
    sendStartupNotes(&state, "session_1");
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.startup_notes.items.len);

    state.client_notices = true;
    for (notes) |note| try state.startup_notes.append(state.alloc, .{ .text = try state.alloc.dupe(u8, note.text), .warning = note.warning });
    sendStartupNotes(&state, "session_1");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, capture.bytes.items, "\"sessionUpdate\":\"notice\""));
    try expectInOrder(capture.bytes.items, &.{
        "\"severity\":\"warning\",\"title\":\"Profile settings.json has an unknown key\"",
        "\"severity\":\"info\",\"title\":\"Loaded 2 skills\"",
    });
    try std.testing.expectEqual(@as(usize, 0), state.startup_notes.items.len);
}

test "a hook's tone is the ACP notice severity" {
    try std.testing.expectEqualStrings("info", hookNoticeSeverity(.neutral));
    try std.testing.expectEqualStrings("warning", hookNoticeSeverity(.warning));
}

/// Joins the agent text an ACP client gets, as a client that ignores message
/// ids does, and counts the notices and the empty chunks, for the notice
/// paragraph test.
const AgentTextCapture = struct {
    text: std.ArrayList(u8) = .empty,
    notices: usize = 0,
    empty_chunks: usize = 0,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *AgentTextCapture = @ptrCast(@alignCast(raw.?));
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        const kind = update.get("sessionUpdate").?.string;
        if (std.mem.eql(u8, kind, "notice")) self.notices += 1;
        if (!std.mem.eql(u8, kind, "agent_message_chunk")) return;
        const text = update.get("content").?.object.get("text").?.string;
        if (text.len == 0) self.empty_chunks += 1;
        try self.text.appendSlice(std.testing.allocator, text);
    }
};

test "fx's notice that a client without notices reads as text is its own paragraph" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    const notice = recovery_rules.crash_loop_notice;
    const Case = struct { before: []const u8, after: []const u8, joined: []const u8 };
    const cases = [_]Case{
        // The text a resumed turn's earlier run wrote, then the crash-loop
        // guard's notice (`sdk/tests/test-journal.mjs`).
        .{ .before = "answer to remember plums", .after = "", .joined = "answer to remember plums\n\n" ++ notice },
        .{ .before = "a line\n", .after = "", .joined = "a line\n\n" ++ notice },
        .{ .before = "a paragraph\n\n", .after = "", .joined = "a paragraph\n\n" ++ notice },
        .{ .before = "a paragraph\r\n\r\n", .after = "", .joined = "a paragraph\r\n\r\n" ++ notice },
        .{ .before = "a line\r\n", .after = "", .joined = "a line\r\n\n" ++ notice },
        .{ .before = "", .after = "", .joined = notice },
        .{ .before = "", .after = "the reply", .joined = notice ++ "\n\nthe reply" },
    };
    state.client_notices = false;
    for (cases) |case| {
        capture.text.clearRetainingCapacity();
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        if (case.before.len > 0) try pushText(@ptrCast(&ctx), .{ .assistant_source = case.before });
        try pushSystemNotice(@ptrCast(&ctx), notice);
        if (case.after.len > 0) try pushText(@ptrCast(&ctx), .{ .assistant_source = case.after });
        try std.testing.expectEqualStrings(case.joined, capture.text.items);
    }
    try std.testing.expectEqual(@as(usize, 0), capture.notices);

    // A reply streams in chunks, and fx's operational text brings its own
    // line breaks: the agent loop sends a "\n" after a notice line, and one
    // before the notice that follows a cut reply. Either way a notice sits
    // one blank line from the text around it.
    const restarted = "\n\n↻ Restarted the answer\n\n";
    const ultrafast = "Ultrafast was requested, but Gateway did not confirm it was served; this response may have used a standard or lower tier.\n";
    const Step = union(enum) { reply: []const u8, system: []const u8, operational: []const u8, restarted: []const u8, saved: []const u8 };
    const Run = struct { steps: []const Step, joined: []const u8 };
    const runs = [_]Run{
        .{ .steps = &.{ .{ .reply = "a line\n" }, .{ .reply = "\n" }, .{ .system = notice } }, .joined = "a line\n\n" ++ notice },
        .{ .steps = &.{ .{ .reply = "a line\r\n" }, .{ .reply = "\r\n" }, .{ .system = notice } }, .joined = "a line\r\n\r\n" ++ notice },
        .{ .steps = &.{ .{ .reply = "a line\n" }, .{ .reply = "\r" }, .{ .system = notice } }, .joined = "a line\n\r\n" ++ notice },
        .{ .steps = &.{ .{ .system = notice }, .{ .reply = "\r\nthe reply" } }, .joined = notice ++ "\n\r\nthe reply" },
        .{ .steps = &.{ .{ .system = notice }, .{ .system = notice } }, .joined = notice ++ "\n\n" ++ notice },
        .{ .steps = &.{ .{ .reply = "a line\n" }, .{ .reply = "\x1b[0m" }, .{ .system = notice }, .{ .reply = "\x1b[1m" }, .{ .reply = "the reply" } }, .joined = "a line\n\n" ++ notice ++ "\n\nthe reply" },
        .{ .steps = &.{ .{ .system = notice }, .{ .reply = "\nthe reply" } }, .joined = notice ++ "\n\nthe reply" },
        .{ .steps = &.{ .{ .reply = "ok" }, .{ .operational = ultrafast } }, .joined = "ok\n\n" ++ ultrafast },
        .{ .steps = &.{ .{ .reply = "cut reply" }, .{ .operational = "\n" }, .{ .operational = "Asking the model to continue." }, .{ .operational = "\n" }, .{ .reply = "continued reply" } }, .joined = "cut reply\n\nAsking the model to continue.\n\ncontinued reply" },
        .{ .steps = &.{ .{ .reply = "a line\n" }, .{ .reply = "\n" }, .{ .operational = "\n" }, .{ .operational = "Asking the model to continue." }, .{ .operational = "\n" }, .{ .reply = "continued reply" } }, .joined = "a line\n\nAsking the model to continue.\n\ncontinued reply" },
        .{ .steps = &.{ .{ .operational = "Asking it to continue." }, .{ .operational = "\n" }, .{ .reply = "the reply" } }, .joined = "Asking it to continue.\n\nthe reply" },
        .{ .steps = &.{ .{ .operational = "\n" }, .{ .operational = "Asking it to continue." } }, .joined = "Asking it to continue." },
        .{ .steps = &.{ .{ .system = "a notice\n\n\n" }, .{ .reply = "the reply" } }, .joined = "a notice\n\nthe reply" },
        .{ .steps = &.{ .{ .reply = "partial reply" }, .{ .restarted = restarted }, .{ .reply = "restarted reply" } }, .joined = "partial reply\n\n↻ Restarted the answer\n\nrestarted reply" },
        .{ .steps = &.{ .{ .reply = "a line\n" }, .{ .restarted = restarted } }, .joined = "a line\n\n↻ Restarted the answer\n\n" },
    };
    for (runs) |run| {
        capture.text.clearRetainingCapacity();
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        for (run.steps) |step| switch (step) {
            .reply => |text| try pushText(@ptrCast(&ctx), .{ .assistant_source = text }),
            .system => |text| try pushSystemNotice(@ptrCast(&ctx), text),
            .operational => |text| try pushText(@ptrCast(&ctx), .{ .operational = text }),
            .restarted => |text| try pushText(@ptrCast(&ctx), .{ .assistant_restarted = text }),
            .saved => unreachable,
        };
        try std.testing.expectEqualStrings(run.joined, capture.text.items);
    }
    try std.testing.expectEqual(@as(usize, 0), capture.notices);
    // A part that adds nothing, such as the "\n" before any text or an
    // escape sequence alone, sends no chunk at all.
    try std.testing.expectEqual(@as(usize, 0), capture.empty_chunks);

    // A client that shows notices gets the notice apart and the text as sent.
    state.client_notices = true;
    capture.text.clearRetainingCapacity();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    try pushText(@ptrCast(&ctx), .{ .assistant_source = "the answer" });
    try pushSystemNotice(@ptrCast(&ctx), notice);
    try pushText(@ptrCast(&ctx), .{ .assistant_source = " goes on" });
    try std.testing.expectEqualStrings("the answer goes on", capture.text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.notices);

    // Why the turn stopped stays in the conversation, on a line of its own,
    // also when the line break before it went out with a notice.
    const stopped = "The reply reached the output limit before it was complete, so fx stopped the turn.";
    const own_runs = [_]Run{
        .{ .steps = &.{ .{ .reply = "The first half" }, .{ .operational = "\n" }, .{ .operational = ultrafast }, .{ .saved = stopped } }, .joined = "The first half\n" ++ stopped },
        .{ .steps = &.{ .{ .reply = "The first half" }, .{ .saved = "\n" }, .{ .saved = stopped } }, .joined = "The first half\n" ++ stopped },
        .{ .steps = &.{ .{ .reply = "a line\n" }, .{ .saved = stopped } }, .joined = "a line\n" ++ stopped },
        .{ .steps = &.{.{ .saved = stopped }}, .joined = stopped },
    };
    for (own_runs) |run| {
        capture.text.clearRetainingCapacity();
        var run_ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        for (run.steps) |step| switch (step) {
            .reply => |text| try pushText(@ptrCast(&run_ctx), .{ .assistant_source = text }),
            .operational => |text| try pushText(@ptrCast(&run_ctx), .{ .operational = text }),
            .saved => |text| try pushText(@ptrCast(&run_ctx), .{ .saved_reply = text }),
            .system, .restarted => unreachable,
        };
        try std.testing.expectEqualStrings(run.joined, capture.text.items);
    }
}

test "fx's failure text starts a line of its own after open agent text" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    const Failure = enum { turn_failure_notice, http_error, content_filter };
    const Case = struct { failure: Failure, before: []const u8, failure_text: []const u8 };
    const cases = [_]Case{
        .{ .failure = .turn_failure_notice, .before = "The first half", .failure_text = "The model stopped." },
        .{ .failure = .http_error, .before = "The first half", .failure_text = "HTTP 500: boom" },
        .{ .failure = .content_filter, .before = "The first half", .failure_text = content_filter_refusal_text },
        .{ .failure = .turn_failure_notice, .before = "a line\n", .failure_text = "The model stopped." },
        .{ .failure = .http_error, .before = "", .failure_text = "HTTP 500: boom" },
    };
    for ([_]bool{ true, false }) |notices| {
        state.client_notices = notices;
        for (cases) |case| {
            errdefer std.debug.print("failed case: {s} after \"{s}\", notices: {}\n", .{ @tagName(case.failure), case.before, notices });
            capture.text.clearRetainingCapacity();
            var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
            if (case.before.len > 0) try pushText(@ptrCast(&ctx), .{ .assistant_source = case.before });
            switch (case.failure) {
                .turn_failure_notice => try pushTurnFailureNotice(@ptrCast(&ctx), case.failure_text),
                .http_error => try pushHttpError(@ptrCast(&ctx), .internal_server_error, "boom", null),
                .content_filter => ctx.refuseAfterContentFilter(),
            }
            const line_end = if (case.before.len > 0 and case.before[case.before.len - 1] != '\n') "\n" else "";
            const joined = try std.mem.concat(alloc, u8, &.{ case.before, line_end, case.failure_text });
            defer alloc.free(joined);
            try std.testing.expectEqualStrings(joined, capture.text.items);
        }
    }
}

test "an HTTP error that ends an ACP turn masks the keys it quotes, as the CLI and the TUI do" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const detail =
        \\{"error":{"message":"Rejected vck_AcpWhole1234567890ab, cut AIzaSyAcpCut1..., and xai-AcpCut1234…","type":"invalid_request_error"}}
    ;
    try pushHttpError(@ptrCast(&ctx), .forbidden, detail, null);

    const shared = try gateway_error_format.formatHttpErrorMessage(alloc, .forbidden, detail);
    defer alloc.free(shared);
    try std.testing.expectEqualStrings(shared, capture.text.items);
    for ([_][]const u8{ "vck_AcpWhole", "AIzaSyAcpCut", "xai-AcpCut" }) |fragment| {
        try std.testing.expect(std.mem.find(u8, capture.text.items, fragment) == null);
    }
}

test "fx's own text after open agent text adds no second break, sends nothing when empty, and keeps a notice's paragraph" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    const Step = union(enum) { reply: []const u8, notice: []const u8, failure: []const u8, http_error, diff: []const u8 };
    const Run = struct { name: []const u8, notices: bool, steps: []const Step, joined: []const u8 };
    const runs = [_]Run{
        .{ .name = "failure text that starts its own line", .notices = true, .steps = &.{ .{ .reply = "The first half" }, .{ .failure = "\nThe model stopped." } }, .joined = "The first half\nThe model stopped." },
        .{ .name = "empty failure text", .notices = true, .steps = &.{ .{ .reply = "The first half" }, .{ .failure = "" } }, .joined = "The first half" },
        .{ .name = "failure text after a notice shown as text", .notices = false, .steps = &.{ .{ .reply = "The first half" }, .{ .notice = "a notice" }, .http_error }, .joined = "The first half\n\na notice\n\nHTTP 500: boom" },
        .{ .name = "a diff after open text", .notices = true, .steps = &.{ .{ .reply = "The first half" }, .{ .diff = "  │ + added line" } }, .joined = "The first half\n  │ + added line" },
        .{ .name = "a diff after text that ended its line", .notices = true, .steps = &.{ .{ .reply = "a line\n" }, .{ .diff = "  │ + added line" } }, .joined = "a line\n  │ + added line" },
    };
    for (runs) |run| {
        errdefer std.debug.print("failed case: {s}\n", .{run.name});
        state.client_notices = run.notices;
        capture.text.clearRetainingCapacity();
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        for (run.steps) |step| switch (step) {
            .reply => |text| try pushText(@ptrCast(&ctx), .{ .assistant_source = text }),
            .notice => |text| try pushSystemNotice(@ptrCast(&ctx), text),
            .failure => |text| try pushTurnFailureNotice(@ptrCast(&ctx), text),
            .http_error => try pushHttpError(@ptrCast(&ctx), .internal_server_error, "boom", null),
            // pushDiffBlock owns the payload and frees it with c_allocator.
            .diff => |text| try pushDiffBlock(@ptrCast(&ctx), .{ .preview = try std.heap.c_allocator.dupe(u8, text) }),
        };
        try std.testing.expectEqualStrings(run.joined, capture.text.items);
    }
}

test "a text part that fails to send leaves how the text ends as it was" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    const Closed = struct {
        fn write(_: ?*anyopaque, _: []const u8) anyerror!void {
            return error.BrokenPipe;
        }
    };
    state.client_notices = false;
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    try pushText(@ptrCast(&ctx), .{ .assistant_source = "a line" });
    state.writer = jsonrpc.Writer.initCallback(null, Closed.write);
    try std.testing.expectError(error.BrokenPipe, ctx.sendNoticeAsText(ctx.operationalMessageId(), "a notice"));
    try std.testing.expectEqual(AgentTextEnd.open_line, ctx.text_end);
    try std.testing.expect(!ctx.after_notice);
    // The next part reads the text as the client has it.
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    try ctx.sendNoticeAsText(ctx.operationalMessageId(), "a notice");
    try pushText(@ptrCast(&ctx), .{ .assistant_source = "the reply" });
    try std.testing.expectEqualStrings("a line\n\na notice\n\nthe reply", capture.text.items);
}

test "libfx gets no context notice, and its text has no line break for one, but it gets a session notice" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: AgentTextCapture = .{};
    defer capture.text.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, AgentTextCapture.write);
    state.client_notices = false;
    const notice = "[context] MCP description for \"x\" was shortened";
    for ([_]bool{ true, false }) |libfx| {
        state.cfg.minimal_kernel = libfx;
        capture.text.clearRetainingCapacity();
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        try pushText(@ptrCast(&ctx), .{ .assistant_source = "a line" });
        try pushContextNotice(@ptrCast(&ctx), notice);
        try pushText(@ptrCast(&ctx), .{ .assistant_source = " goes on" });
        // An ACP client without notices still reads the notice as text.
        try std.testing.expectEqualStrings(if (libfx) "a line goes on" else "a line\n\n" ++ notice ++ "\n\n goes on", capture.text.items);
    }
    try std.testing.expectEqual(@as(usize, 0), capture.notices);

    // A session notice is no context notice: libfx shows it as text, as
    // before (`noteServedModel` in the agent loop).
    state.cfg.minimal_kernel = true;
    capture.text.clearRetainingCapacity();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    const served = "requested model \"local-model\", but the server answered with \"llama3\"";
    try pushText(@ptrCast(&ctx), .{ .assistant_source = "hello there" });
    try pushSessionNotice(@ptrCast(&ctx), "model", served);
    try std.testing.expectEqualStrings("hello there\n\n" ++ served, capture.text.items);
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

    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = jsonrpc.Writer.initCallback(null, failEveryFrame);
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };

    // Every push still returns: a dropped display write must not end the turn.
    state.client_notices = false;
    try pushText(@ptrCast(&ctx), .{ .assistant_source = "reply" });
    try pushText(@ptrCast(&ctx), .{ .saved_reply = "Done." });
    try pushSystemNotice(@ptrCast(&ctx), "plain warning");
    state.client_notices = true;
    try pushText(@ptrCast(&ctx), .{ .operational = "Asking it to continue." });
    try pushSystemNotice(@ptrCast(&ctx), "warning");
    // pushDiffBlock owns the payload and frees it with c_allocator.
    try pushDiffBlock(@ptrCast(&ctx), .{ .preview = try std.heap.c_allocator.dupe(u8, "+ added line") });
    try pushHttpError(@ptrCast(&ctx), .internal_server_error, "boom", null);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    // Each line without its timestamp. The trace says the kind and size of
    // what was dropped, never the text (RULES.md D9).
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, trace, '\n');
    while (it.next()) |line| {
        const scope_at = std.mem.find(u8, line, "[") orelse continue;
        try lines.appendSlice(alloc, line[scope_at..]);
        try lines.append(alloc, '\n');
    }
    try std.testing.expectEqualStrings(
        "[acp] dropped assistant_source text for ACP: bytes=5: BrokenPipe\n" ++
            "[acp] dropped saved_reply text for ACP: bytes=5: BrokenPipe\n" ++
            "[acp] dropped system notice for ACP: bytes=13: BrokenPipe\n" ++
            "[acp] dropped operational notice for ACP: bytes=22: BrokenPipe\n" ++
            "[acp] dropped system notice for ACP: bytes=7: BrokenPipe\n" ++
            "[acp] dropped diff preview for ACP: bytes=12: BrokenPipe\n" ++
            "[acp] dropped HTTP error text for ACP: bytes=14: BrokenPipe\n",
        lines.items,
    );
}

test "ACP message IDs rotate when the logical message kind resumes" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };

    var first: acp_types.MessageIdBuffer = undefined;
    @memcpy(&first, ctx.operationalMessageId());
    var second: acp_types.MessageIdBuffer = undefined;
    @memcpy(&second, ctx.assistantMessageId());
    var third: acp_types.MessageIdBuffer = undefined;
    @memcpy(&third, ctx.operationalMessageId());

    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    try std.testing.expect(!std.mem.eql(u8, &second, &third));
    try std.testing.expect(!std.mem.eql(u8, &first, &third));
}

test "ACP stream adapter forwards raw Markdown and suppresses rendered duplicates and writer failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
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
        // fx's operational text and the restart line are each a paragraph of
        // their own for a client without notices, and so is the reply after them.
        "\nstatus\n[docs](https://example.com)\n",
        "\nResponse interrupted. Restarting.\n",
        "\nReplacement response.",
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
        var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        state.writer = .{ .stdout = capture };
        var ctx = AcpContext{
            .alloc = alloc,
            .state = &state,
            .session_id = "session_1",
        };
        const deps = agentRuntimeDeps(&ctx);

        for (source_spans, rendered_spans) |source, rendered| {
            try deps.push_text(deps.ctx, .{ .assistant_source = source });
            try deps.push_text(deps.ctx, .{ .assistant_rendered = rendered });
        }
        try deps.push_text(deps.ctx, .{ .assistant_source = "" });
        try deps.push_text(deps.ctx, .{ .operational = operational_span });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = "Response interrupted. Restarting.\n" });
        const interrupted_message_id = ctx.message_id;
        try deps.push_text(deps.ctx, .assistant_started);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Replacement response." });
        try std.testing.expect(!std.mem.eql(u8, &interrupted_message_id, &ctx.message_id));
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
    var failed_state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer failed_state.deinit();
    failed_state.writer = .{ .stdout = failed_output };
    var failed_ctx = AcpContext{
        .alloc = alloc,
        .state = &failed_state,
        .session_id = "session_1",
    };

    var writer_failed = false;
    failed_ctx.sendAgentText(failed_ctx.assistantMessageId(), "writer failure probe") catch {
        writer_failed = true;
    };
    try std.testing.expect(writer_failed);

    const failed_deps = agentRuntimeDeps(&failed_ctx);
    try failed_deps.push_text(failed_deps.ctx, .{ .assistant_source = "writer failure remains suppressed" });
}

test "ACP auth failure emits a valid detail-free JSON-RPC notification" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-auth-failure.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    state.active_session.?.credential_source = .vercel_oidc_token;
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();
    try std.testing.expectEqual(
        types.CredentialSource.vercel_oidc_token,
        (try ctx.toolContext(arena)).credential_source.?,
    );

    const deps = agentRuntimeDeps(&ctx);
    try deps.push_http_error(
        deps.ctx,
        .unauthorized,
        "provider rejected access-token-secret",
        state.active_session.?.credential_source,
    );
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

test "ACP HTTP error shows every known token shape its detail quotes masked" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-http-error.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    const tokens = [_][]const u8{
        "sk-fxsentinel0d7acp0001",
        "ghp_" ++ text_utils.repeat("Fk0", 12),
        "vck_fxsentinel0d7acphttp000003",
        "ya29.a0fxsentinel0d7acp0004googleaccess",
    };
    const detail = "rejected " ++ tokens[0] ++ " " ++ tokens[1] ++ " " ++ tokens[2] ++ " " ++ tokens[3];

    const deps = agentRuntimeDeps(&ctx);
    try deps.push_http_error(deps.ctx, .forbidden, detail, null);
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-http-error.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 16 * 1024);
    defer alloc.free(captured);
    for (tokens) |token| try std.testing.expect(std.mem.find(u8, captured, token) == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, captured, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("params").?.object.get("update").?.object.get("content").?.object;
    try std.testing.expectEqualStrings(
        "HTTP 403: rejected [redacted] [redacted] [redacted] [redacted]",
        content.get("text").?.string,
    );
}

test "ACP tool updates preserve typed permission failures without truncation" {
    const alloc = std.testing.allocator;
    const payload = try tool_result_errors.toolPermissionDeniedJson(alloc, "run_command", .permission_required);
    defer alloc.free(payload);

    const output_text = try tool_call_presentation.toolUpdateContentText(alloc, true, toolUpdateOutput(.{
        .status = .failure,
        .model_output = payload,
    }));
    defer alloc.free(output_text);

    try std.testing.expectEqualStrings(payload, output_text);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output_text, .{});
    defer parsed.deinit();
    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_permission_denied", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings("run_command", error_obj.get("tool_name").?.string);
    try std.testing.expectEqualStrings("permission_required", error_obj.get("reason").?.string);
    try std.testing.expect(error_obj.get("denied").?.bool);
}

test "ACP plan mode validates registered tools against mode policy" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/fx-acp-plan-mode", .ask);
    defer state.deinit();
    state.active_session.?.mode = "plan";
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = state.active_session.?.session_id,
    };

    var validation_arena = std.heap.ArenaAllocator.init(alloc);
    defer validation_arena.deinit();
    const arena = validation_arena.allocator();

    const allowed = try validateToolCallTexts(&ctx, arena, .{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    });
    switch (allowed.result) {
        .valid => {},
        else => return error.TestExpectedEqual,
    }

    const denied = try validateToolCallTexts(&ctx, arena, .{
        .id = "call_write",
        .name = "write_file",
        .arguments_json = "{}",
    });
    switch (denied.result) {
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

pub fn testServerConfig() server.Config {
    return .{
        .default_model = "test-model",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 0,
        .gateway_chat_url = "http://127.0.0.1",
        .gateway_models_path = "/models",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
        .secret_store = host.unavailable_secret_store,
        .prompt_policy = .{
            .system_prompt = "test",
            .model_prompt_overlay_fn = testModelPromptOverlay,
        },
        .ignored_list_entries = &.{},
        .max_list_entries = 32,
        .max_read_file_lines = 1000,
        .max_read_file_line_len = 4096,
        .max_command_output_bytes = 1024 * 1024,
        .max_tool_result_bytes = 1024 * 1024,
        .max_history_turns = 8,
        .context_registry = test_acp_context_registry,
        .mode_registry = test_acp_mode_registry,
    };
}

test "a subagent's tool context borrows the sign-in its run already owns" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    // What `runSubagentChild` passes: the slices of its own `ModelRoute`.
    const sign_in = ToolSignIn{
        .api_key = "route-key",
        .credential_source = .ai_gateway_api_key,
        .account_id = "route-account",
        .gateway_team = "route-team",
    };
    // Nothing is allocated here, so `std.testing.allocator` would report a
    // leak if this path copied the sign-in into memory nobody frees.
    const tool_ctx = ctx.toolContextWithSignIn(sign_in, &.{});
    try std.testing.expectEqualStrings("route-key", tool_ctx.api_key);
    try std.testing.expect(tool_ctx.api_key.ptr == sign_in.api_key.ptr);
}

test "a gateway turn's request and tool context carry the session's provider routing, and every tool context its review model" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    const slugs = [_][]const u8{ "azure", "anthropic" };
    var settings = state.turn_settings;
    settings.provider_order = &slugs;
    settings.provider_strict = true;
    settings.review_model = "openai/test-review-model";
    state.turn_settings.deinit(alloc);
    state.turn_settings = try settings.clone(alloc);
    // A session starts from the server's settings.
    state.active_session.?.turn_settings = state.turn_settings;
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    const sign_in = ToolSignIn{ .api_key = "route-key", .credential_source = .ai_gateway_api_key, .account_id = null, .gateway_team = null };
    const session = &state.active_session.?;

    // A turn's requests take the routing from the job's settings, which are
    // the session's (`AgentTurnSettings.gatewayRouting`).
    const gateway_routing = session.turn_settings.gatewayRouting(session.provider);
    try std.testing.expectEqualDeep(@as([]const []const u8, &slugs), gateway_routing.order);
    try std.testing.expect(gateway_routing.strict);
    const gateway_tools = ctx.toolContextWithSignIn(sign_in, &.{});
    try std.testing.expectEqualDeep(@as([]const []const u8, &slugs), gateway_tools.gatewayRouting().order);
    try std.testing.expect(gateway_tools.gatewayRouting().strict);
    try std.testing.expectEqualStrings("openai/test-review-model", gateway_tools.agent_settings.review_model);

    // Another provider's requests send no gateway routing, as in the
    // terminal and `fx ask`.
    session.provider = .codex;
    const codex_routing = session.turn_settings.gatewayRouting(session.provider);
    try std.testing.expectEqual(@as(usize, 0), codex_routing.order.len);
    try std.testing.expect(!codex_routing.strict);
    const codex_tools = ctx.toolContextWithSignIn(sign_in, &.{});
    try std.testing.expectEqual(@as(usize, 0), codex_tools.gatewayRouting().order.len);
    try std.testing.expect(!codex_tools.gatewayRouting().strict);
    try std.testing.expectEqualStrings("openai/test-review-model", codex_tools.agent_settings.review_model);
    // The context keeps the session's settings, so a subagent on AI Gateway
    // that this turn messages still sends them.
    try std.testing.expectEqualDeep(@as([]const []const u8, &slugs), codex_tools.agent_settings.provider_order);
    try std.testing.expect(codex_tools.agent_settings.provider_strict);
}

test "a refresh and a tool call share the server's sign-in" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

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
        fn run(server_state: *server.ServerState, a: Allocator, adopted: *std.atomic.Value(usize), failures: *std.atomic.Value(usize)) void {
            for (0..rounds) |_| {
                var credential: credentials.Credential = .{
                    .token = a.dupe(u8, "rotating-token") catch {
                        _ = failures.fetchAdd(1, .monotonic);
                        continue;
                    },
                    .source = .ai_gateway_api_key,
                };
                server_state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
                defer server_state.subagent_authority_mutex.unlock(io_mod.getIo());
                server.adoptServerCredential(server_state, &credential);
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
        const adopter = try std.Thread.spawn(.{}, Adopter.run, .{ &state, alloc, &adopted, &failures });
        defer adopter.join();
    }
    // Both threads ran every round without a failure, so neither stopped early.
    try std.testing.expectEqual(Caller.rounds, calls.load(.monotonic));
    try std.testing.expectEqual(Adopter.rounds, adopted.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), failures.load(.monotonic));
}

test "a tool call keeps the sign-in a refresh replaces" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const tool_ctx = try ctx.toolContext(sign_in_arena.allocator());

    var refreshed: credentials.Credential = .{
        .token = try alloc.dupe(u8, "refreshed-token"),
        .source = .ai_gateway_api_key,
    };
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    server.adoptServerCredential(&state, &refreshed);
    state.subagent_authority_mutex.unlock(io_mod.getIo());

    // The call still sends the sign-in it started with, and the server holds
    // the new one. Its own copy is the arena's, so the test's allocator would
    // report a leak if nobody freed it.
    try std.testing.expectEqualStrings("test-api-key", tool_ctx.api_key);
    try std.testing.expectEqualStrings("refreshed-token", state.api_key);
}

fn initTestAcpState(alloc: Allocator, workspace_root: []const u8, mode: PermissionMode) !server.ServerState {
    const owned_workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(owned_workspace);
    const session_id = try alloc.dupe(u8, "session_1");
    errdefer alloc.free(session_id);
    const model = try alloc.dupe(u8, "test-model");
    errdefer alloc.free(model);
    const api_key = try alloc.dupe(u8, "test-api-key");
    errdefer alloc.free(api_key);

    const cfg = testServerConfig();
    return .{
        .alloc = alloc,
        .cfg = cfg,
        .writer = jsonrpc.Writer.init(),
        .workspace_root = owned_workspace,
        .api_key = api_key,
        .credential_source = .ai_gateway_api_key,
        .web_search_runtime = @import("../core/tooling/web_search_runtime.zig").Runtime.init(.{
            .provider = cfg.provider_set.gateway.fx_search.?,
        }),
        .active_session = .{
            .session_id = session_id,
            .model = model,
            .mode = "normal",
            .workspace_root = owned_workspace,
            .api_key = api_key,
            .credential_source = .ai_gateway_api_key,
            .agent_step_limit = 4,
            .turn_settings = .{ .max_tool_result_bytes = 1024 * 1024 },
            .permission_mode = mode,
            .permission_rules = .{},
            .session_rt = .{ .max_history_turns = 8 },
            .cancel_flag = std.atomic.Value(bool).init(false),
        },
    };
}

test "stripAnsiAlloc returns the original slice for clean text and strips escapes" {
    const alloc = std.testing.allocator;
    const clean = "plain **markdown** text\n";
    const untouched = try stripAnsiAlloc(alloc, clean);
    try std.testing.expect(untouched.ptr == clean.ptr);

    const stripped = try stripAnsiAlloc(alloc, "\x1b[31mred\x1b[0m and \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\");
    defer alloc.free(stripped);
    try std.testing.expectEqualStrings("red and [link](https://example.com)", stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "\x1b") == null);
}

test "stripAnsiAlloc drops an escape with intermediate bytes whole" {
    const alloc = std.testing.allocator;
    // Command output that resets its style as `tput sgr0` does.
    const stripped = try stripAnsiAlloc(alloc, "Build failed\x1b(B\x1b[m\n");
    defer alloc.free(stripped);
    try std.testing.expectEqualStrings("Build failed\n", stripped);
}

test "stripAnsiAlloc converts OSC-8 hyperlinks with params and BEL terminators" {
    const alloc = std.testing.allocator;
    const with_params = try stripAnsiAlloc(alloc, "\x1b]8;id=fx-1;https://ziglang.org/download/\x1b\\Zig downloads\x1b]8;;\x1b\\ ready");
    defer alloc.free(with_params);
    try std.testing.expectEqualStrings("[Zig downloads](https://ziglang.org/download/) ready", with_params);

    const bel_terminated = try stripAnsiAlloc(alloc, "\x1b]8;;https://example.com\x07docs\x1b]8;;\x07");
    defer alloc.free(bel_terminated);
    try std.testing.expectEqualStrings("[docs](https://example.com)", bel_terminated);

    const unterminated = try stripAnsiAlloc(alloc, "\x1b]8;;https://example.com\x1b\\split chunk");
    defer alloc.free(unterminated);
    try std.testing.expectEqualStrings("[split chunk](https://example.com)", unterminated);
}

test "stripAnsiPrefixAlloc cuts the text it shows, not its escapes, between two characters" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, max: usize, shown: []const u8, cut: bool };
    for ([_]Case{
        // Escapes count for nothing.
        .{ .text = "\x1b[31mab\x1b[0mcd", .max = 3, .shown = "abc", .cut = true },
        // A character that would pass the limit stays out whole.
        .{ .text = "a\x1b[1m\u{e9}", .max = 2, .shown = "a", .cut = true },
        // Escapes alone after the limit leave no text out.
        .{ .text = "ab\x1b[0m", .max = 2, .shown = "ab", .cut = false },
        // A link the cut leaves open closes with its target, and its
        // Markdown counts toward the limit.
        .{ .text = "\x1b]8;;https://a.example\x07link text\x1b]8;;\x07", .max = 25, .shown = "[link](https://a.example)", .cut = true },
        .{ .text = "ab\x1b]8;;https://a.example\x07link text\x1b]8;;\x07", .max = 25, .shown = "ab[li](https://a.example)", .cut = true },
        .{ .text = "\x1b]8;;https://a.example\x07ab\x1b]8;;\x07cd", .max = 24, .shown = "[ab](https://a.example)c", .cut = true },
        // With no escape, a prefix of the text, cut between two characters.
        .{ .text = "a\u{e9}", .max = 2, .shown = "a", .cut = true },
        .{ .text = "abc", .max = 3, .shown = "abc", .cut = false },
    }) |case| {
        errdefer std.debug.print("{f} max={d}\n", .{ std.zig.fmtString(case.text), case.max });
        const result = try stripAnsiPrefixAlloc(alloc, case.text, case.max);
        defer if (result.text.ptr != case.text.ptr) alloc.free(result.text);
        try std.testing.expectEqualStrings(case.shown, result.text);
        try std.testing.expectEqual(case.cut, result.cut);
        try std.testing.expect(result.text.len <= case.max);
    }
}

test "stripAnsiPrefixAlloc shows a link only when its text and address fit" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, max: usize, shown: []const u8, cut: bool };
    for ([_]Case{
        // A link that opens at the cut shows nothing.
        .{ .text = "abcd\x1b]8;;https://a.example\x07link\x1b]8;;\x07", .max = 4, .shown = "abcd", .cut = true },
        // A link with no text shows nothing.
        .{ .text = "a\x1b]8;;https://a.example\x07\x1b]8;;\x07b", .max = 10, .shown = "ab", .cut = false },
        // A link whose Markdown would pass the limit shows only its text.
        .{ .text = "ab\x1b]8;;https://a.example\x07link text\x1b]8;;\x07", .max = 23, .shown = "ablink text", .cut = false },
        .{ .text = "\x1b]8;;https://a.example/" ++ text_utils.repeat("x", 300) ++ "\x07docs\x1b]8;;\x07 ready", .max = 200, .shown = "docs ready", .cut = false },
        // The link after it can still show as a link.
        .{
            .text = "\x1b]8;;https://a.example/" ++ text_utils.repeat("x", 300) ++ "\x07docs\x1b]8;;\x07 \x1b]8;;https://b.example\x07more\x1b]8;;\x07",
            .max = 200,
            .shown = "docs [more](https://b.example)",
            .cut = false,
        },
    }) |case| {
        errdefer std.debug.print("{f} max={d}\n", .{ std.zig.fmtString(case.text), case.max });
        const result = try stripAnsiPrefixAlloc(alloc, case.text, case.max);
        defer alloc.free(result.text);
        try std.testing.expectEqualStrings(case.shown, result.text);
        try std.testing.expectEqual(case.cut, result.cut);
        try std.testing.expect(result.text.len <= case.max);
    }
}

test "stripAnsiAlloc makes no link of an OSC 8 with no terminator" {
    const alloc = std.testing.allocator;
    const cut = try stripAnsiAlloc(alloc, "see \x1b]8;;https://example.com");
    defer alloc.free(cut);
    try std.testing.expectEqualStrings("see ", cut);

    const no_separator = try stripAnsiAlloc(alloc, "\x1b]8;https://example.com\x1b\\docs");
    defer alloc.free(no_separator);
    try std.testing.expectEqualStrings("docs", no_separator);
}

test "stripAnsiAlloc keeps only the text of a link whose address could hide part of it" {
    // A client shows the Markdown as text, so an address with a control
    // byte or a character that turns text around makes no link, as fx's own
    // Markdown makes none (`text_utils.isLinkAddressText`).
    const alloc = std.testing.allocator;
    const escape = try stripAnsiAlloc(alloc, "\x1b]8;;a\x1bb\x07c");
    defer alloc.free(escape);
    try std.testing.expectEqualStrings("c", escape);

    const control = try stripAnsiAlloc(alloc, "\x1b]8;;https://a.example/\x01x\x07docs\x1b]8;;\x07 ready");
    defer alloc.free(control);
    try std.testing.expectEqualStrings("docs ready", control);

    const turned = try stripAnsiAlloc(alloc, "\x1b]8;;https://a.example/\u{202e}gpj.exe\x1b\\docs\x1b]8;;\x1b\\");
    defer alloc.free(turned);
    try std.testing.expectEqualStrings("docs", turned);

    // An opener that makes no link leaves the link already open as it was.
    const inside = try stripAnsiAlloc(alloc, "\x1b]8;;https://a.example\x07a\x1b]8;;b\x01\x07b\x1b]8;;\x07");
    defer alloc.free(inside);
    try std.testing.expectEqualStrings("[ab](https://a.example)", inside);
}

/// A piece of a sample text for the `ChunkStripper` tests: an escape, or
/// text, inside the link with the address `link` when it has one.
const StripPiece = struct { bytes: []const u8, escape: bool = false, link: ?[]const u8 = null };

/// What `ChunkStripper` shows for the chunk at `from..to` of the text that
/// `pieces` make: the chunk's text, with each run of it in one link as that
/// link's Markdown. Caller owns the result.
fn expectedChunkText(alloc: Allocator, pieces: []const StripPiece, from: usize, to: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var open: ?[]const u8 = null;
    var offset: usize = 0;
    for (pieces) |piece| {
        defer offset += piece.bytes.len;
        const start = @max(offset, from);
        const stop = @min(offset + piece.bytes.len, to);
        if (piece.escape or start >= stop) continue;
        const same = if (open) |uri| piece.link != null and std.mem.eql(u8, uri, piece.link.?) else piece.link == null;
        if (!same) {
            if (open) |uri| try appendMarkdownLinkClose(alloc, &out, uri);
            if (piece.link != null) try out.append(alloc, '[');
            open = piece.link;
        }
        try out.appendSlice(alloc, piece.bytes[start - offset .. stop - offset]);
    }
    if (open) |uri| try appendMarkdownLinkClose(alloc, &out, uri);
    return out.toOwnedSlice(alloc);
}

test "ChunkStripper shows text cut at any two bytes as the whole text shows each part" {
    const alloc = std.testing.allocator;
    const a = "https://a.example";
    const b = "https://b.example";
    const samples = [_][]const StripPiece{
        &.{ .{ .bytes = "a" }, .{ .bytes = "\x1b[31m", .escape = true }, .{ .bytes = "red" }, .{ .bytes = "\x1b[0m", .escape = true }, .{ .bytes = " b" } },
        &.{
            .{ .bytes = "x " },
            .{ .bytes = "\x1b]8;id=1;" ++ a ++ "\x1b\\", .escape = true },
            .{ .bytes = "li", .link = a },
            .{ .bytes = "\x1b[1m", .escape = true },
            .{ .bytes = "nk", .link = a },
            .{ .bytes = "\x1b]8;;\x1b\\", .escape = true },
            .{ .bytes = " y" },
        },
        &.{
            .{ .bytes = "\x1b]8;;" ++ b ++ "\x07", .escape = true },
            .{ .bytes = "docs", .link = b },
            .{ .bytes = "\x1b]8;;\x07", .escape = true },
            .{ .bytes = "\x1b(B", .escape = true },
            .{ .bytes = "end" },
            // An escape is only its ESC before a character's first byte.
            .{ .bytes = "\x1b", .escape = true },
            .{ .bytes = "\u{e9}" },
        },
    };
    for (samples) |pieces| {
        var whole: std.ArrayList(u8) = .empty;
        defer whole.deinit(alloc);
        for (pieces) |piece| try whole.appendSlice(alloc, piece.bytes);
        const text = whole.items;
        for (0..text.len + 1) |first| for (first..text.len + 1) |second| {
            errdefer std.debug.print("{f} cut at {d} and {d}\n", .{ std.zig.fmtString(text), first, second });
            var stripper: ChunkStripper = .{};
            defer stripper.end(alloc, "a test");
            for ([_][2]usize{ .{ 0, first }, .{ first, second }, .{ second, text.len } }) |range| {
                const shown = try stripper.strip(alloc, text[range[0]..range[1]]);
                defer alloc.free(shown);
                const expected = try expectedChunkText(alloc, pieces, range[0], range[1]);
                defer alloc.free(expected);
                try std.testing.expectEqualStrings(expected, shown);
            }
            try std.testing.expect(!stripper.holds());
        };
    }
}

test "ChunkStripper drops an unfinished escape longer than it holds" {
    const alloc = std.testing.allocator;
    var stripper: ChunkStripper = .{};
    defer stripper.end(alloc, "a test");
    const long = try alloc.alloc(u8, ChunkStripper.max_held_bytes + 1);
    defer alloc.free(long);
    @memcpy(long[0..4], "\x1b]0;");
    @memset(long[4..], 'x');

    // An escape of the most bytes it holds waits for its end.
    const held = try stripper.strip(alloc, long[0..ChunkStripper.max_held_bytes]);
    defer alloc.free(held);
    try std.testing.expectEqualStrings("", held);
    try std.testing.expect(stripper.holds());
    const ended = try stripper.strip(alloc, "\x07after");
    defer alloc.free(ended);
    try std.testing.expectEqualStrings("after", ended);

    // One byte more, and it is dropped: the bytes after it show as text.
    const dropped = try stripper.strip(alloc, long);
    defer alloc.free(dropped);
    try std.testing.expectEqualStrings("", dropped);
    try std.testing.expect(!stripper.holds());
    const after = try stripper.strip(alloc, "title\x07after");
    defer alloc.free(after);
    try std.testing.expectEqualStrings("title\x07after", after);
}

test "ChunkStripper forgets a held escape and an open link when its stream ends" {
    const alloc = std.testing.allocator;
    var stripper: ChunkStripper = .{};
    defer stripper.end(alloc, "a test");
    const first = try stripper.strip(alloc, "\x1b]8;;https://a.example\x07a\x1b[3");
    defer alloc.free(first);
    try std.testing.expectEqualStrings("[a](https://a.example)", first);
    try std.testing.expect(stripper.holds());
    stripper.end(alloc, "a test");
    try std.testing.expect(!stripper.holds());
    const next = try stripper.strip(alloc, "1mb");
    defer alloc.free(next);
    try std.testing.expectEqualStrings("1mb", next);
}

fn stripChunksUntilAllocationFails(alloc: Allocator) !void {
    var stripper: ChunkStripper = .{};
    defer stripper.end(alloc, "a test");
    for ([_][]const u8{ "a\x1b]8;;https://a.example\x1b", "\\li", "nk\x1b]8;;\x07 \x1b[3", "1m\x1b]8;;https://b.example\x07z" }) |chunk| {
        const shown = try stripper.strip(alloc, chunk);
        alloc.free(shown);
    }
}

test "ChunkStripper frees what it took when an allocation fails" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, stripChunksUntilAllocationFails, .{});
}

/// The most bytes of an input that `fuzzStripAnsi` reads. A saved input past
/// it reads as empty.
const acp_strip_ansi_buffer_bytes = 1024;

/// Checks `stripAnsiAlloc` on fuzzed text, and `link_rows.linkAddress` on
/// each escape sequence in it. The text must be every byte that
/// is no escape, in order, and each link's Markdown: a `[` where a link
/// whose address fx's Markdown would link opens, and `](address)` where it
/// closes or the text ends. No escape byte reaches the client. Cut to a limit
/// by `stripAnsiPrefixAlloc`, the text stays within it, the Markdown of its
/// links included.
fn fuzzStripAnsi(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buffer: [acp_strip_ansi_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    var open_address: ?[]const u8 = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] != 0x1b) {
            try expected.append(alloc, text[index]);
            index += 1;
            continue;
        }
        const end = display_width.ansiSequenceEnd(text, index);
        try std.testing.expect(end > index and end <= text.len);
        const sequence = text[index..end];
        index = end;
        const address = link_rows.linkAddress(sequence) orelse {
            // Null only for no OSC 8, or one with no terminator, or with no
            // `;` before its terminator.
            if (std.mem.startsWith(u8, sequence, link_rows.osc8_prefix)) {
                const terminator_len: usize = if (std.mem.endsWith(u8, sequence, "\x07"))
                    1
                else if (std.mem.endsWith(u8, sequence, "\x1b\\"))
                    2
                else
                    0;
                if (terminator_len > 0 and sequence.len >= link_rows.osc8_prefix.len + terminator_len) {
                    const payload = sequence[link_rows.osc8_prefix.len .. sequence.len - terminator_len];
                    try std.testing.expect(std.mem.findScalar(u8, payload, ';') == null);
                }
            }
            continue;
        };
        const terminator: []const u8 = if (std.mem.endsWith(u8, sequence, "\x07")) "\x07" else "\x1b\\";
        const params_end = @intFromPtr(address.ptr) - @intFromPtr(sequence.ptr) - 1;
        try std.testing.expect(params_end >= link_rows.osc8_prefix.len);
        const params = sequence[link_rows.osc8_prefix.len..params_end];
        try std.testing.expect(std.mem.findScalar(u8, params, ';') == null);
        const rebuilt = try std.mem.concat(alloc, u8, &.{ link_rows.osc8_prefix, params, ";", address, terminator });
        defer alloc.free(rebuilt);
        try std.testing.expectEqualStrings(sequence, rebuilt);
        if (address.len > 0) {
            if (open_address == null and text_utils.isLinkAddressText(address)) {
                try expected.append(alloc, '[');
                open_address = address;
            }
        } else if (open_address) |open| {
            try expected.appendSlice(alloc, "](");
            try expected.appendSlice(alloc, open);
            try expected.append(alloc, ')');
            open_address = null;
        }
    }
    if (open_address) |open| {
        try expected.appendSlice(alloc, "](");
        try expected.appendSlice(alloc, open);
        try expected.append(alloc, ')');
    }

    for ([_]usize{ 0, 1, 4, 24, 200 }) |max| {
        const prefix = try stripAnsiPrefixAlloc(alloc, text, max);
        defer if (prefix.text.ptr != text.ptr) alloc.free(prefix.text);
        try std.testing.expect(prefix.text.len <= max);
        try std.testing.expect(std.mem.findScalar(u8, prefix.text, 0x1b) == null);
    }

    const stripped = try stripAnsiAlloc(alloc, text);
    defer if (stripped.ptr != text.ptr) alloc.free(stripped);
    if (std.mem.findScalar(u8, text, 0x1b) == null) {
        try std.testing.expect(stripped.ptr == text.ptr and stripped.len == text.len);
        return;
    }
    try std.testing.expectEqualStrings(expected.items, stripped);
    try std.testing.expect(std.mem.findScalar(u8, stripped, 0x1b) == null);
}

test "stripAnsiAlloc keeps the text and links of fuzzed escapes as the terminal reads them" {
    try std.testing.fuzz({}, fuzzStripAnsi, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain **markdown** [text](here)",
            "\x1b[31mred\x1b[0m and \x1b]8;;https://a.example\x1b\\link\x1b]8;;\x1b\\",
            "\x1b]8;id=1;https://a.example/b;c\x07docs\x1b]8;;\x07 ready",
            "\x1b]8;id=1\x07no link",
            "see \x1b]8;;https://a.example",
            "\x1b]8;;https://a.example\x1b\\open at the end",
            "\x1b]8;;https://a.example\x07a\x1b]8;;https://b.example\x07b\x1b]8;;\x07",
            "\x1b]8;;\x07lone close",
            "Build failed\x1b(B\x1b[m\n",
            "\x1b",
            "\x1b[",
            "\x1b]8;;a\x1bb\x07c",
            "\x1b]8;;https://a.example\x07a\x1b]8;;b\x01\x07b\x1b]8;;\x07",
            "\x1b]8;;https://a.example/\u{202e}gpj.exe\x1b\\docs\x1b]8;;\x1b\\",
        }) ++ @import("fuzz_corpus").acp_strip_ansi.*),
    });
}

test "every saved input of the acp_strip_ansi fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").acp_strip_ansi, acp_strip_ansi_buffer_bytes);
}

test "ACP pending tool_call updates keep provider ids stable and dedupe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-tool-call.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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
    // The runtime's start event carries `{}` in place of arguments that did
    // not read, which parses; it still shows none.
    _ = try ctx.sendToolCallPending(alloc, .{
        .id = "malformed_placeholder_call",
        .name = "read_file",
        .arguments_json = "{}",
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
        } else if (std.mem.eql(u8, call_id, "malformed_call") or std.mem.eql(u8, call_id, "malformed_placeholder_call")) {
            try std.testing.expect(update.get("rawInput") == null);
            malformed_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), pending_count);
    try std.testing.expectEqual(@as(usize, 2), malformed_count);
}

test "sendToolCallPending allocation sweep returns OutOfMemory and never WriteFailed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-oom.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());

    const Sweep = struct {
        fn run(arena_alloc: Allocator, file: std.Io.File) !void {
            var state = try initTestAcpState(std.testing.allocator, "/tmp/workspace", .ask);
            defer state.deinit();
            state.writer = .{ .stdout = file };
            var ctx = AcpContext{
                .alloc = std.testing.allocator,
                .state = &state,
                .session_id = "session_1",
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-provider-search.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-rejected-search.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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
    }, "Unsupported tool: exa_search", null, null, .{});
    try recordToolCallRejected(&ctx, alloc, .{
        .id = "final_search",
        .provisional_id = "streamed_search",
        .name = "exa_search",
        .arguments_json = "{}",
    }, "Unsupported tool: exa_search", null, null, .{});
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-cancelled-cards.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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
    _ = try ctx.sendToolCallPending(alloc, .{ .id = "list", .name = "toolbox", .arguments_json = "{\"search\":\"\",\"server\":\"slack\"}" });
    try ctx.sendToolCallCompletedWithCommandResult("ran", "read", null);
    ctx.finishOpenToolCalls("Cancelled");
    ctx.finishOpenToolCalls("Cancelled");
    try capture.sync(io_mod.getIo());

    var captured_file = try tmp.dir.openFile(io_mod.getIo(), "acp-cancelled-cards.jsonl", .{});
    defer captured_file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &captured_file, 64 * 1024);
    var lines = std.mem.splitScalar(u8, captured, '\n');
    var finals: [3]usize = .{ 0, 0, 0 };
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        if (!std.mem.eql(u8, update.get("sessionUpdate").?.string, "tool_call_update")) continue;
        const status = update.get("status").?.string;
        if (std.mem.eql(u8, update.get("toolCallId").?.string, "ran")) {
            try std.testing.expectEqualStrings("completed", status);
            finals[0] += 1;
        } else if (std.mem.eql(u8, update.get("toolCallId").?.string, "list")) {
            try std.testing.expectEqualStrings("failed", status);
            try std.testing.expectEqualStrings("Cancelled listing Slack tools", (update.get("title") orelse return error.MissingTitle).string);
            finals[2] += 1;
        } else {
            try std.testing.expectEqualStrings("failed", status);
            try std.testing.expectEqualStrings(
                "Cancelled",
                update.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string,
            );
            finals[1] += 1;
        }
    }
    try std.testing.expectEqual([3]usize{ 1, 1, 1 }, finals);
}

test "ACP propagateGrant stores deduped runtime session grants" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };

    try retainAcpGrant(&ctx, "run_command", "git status*", 0);
    try retainAcpGrant(&ctx, "run_command", "git status*", 0);
    try retainAcpGrant(&ctx, "write_file", "/tmp/workspace/**", 0);

    const session = &state.active_session.?;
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
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const session = &state.active_session.?;
    const first_key = "first-key";
    const first_account = "first-account";
    session.provider = .codex;
    session.credential_source = .chatgpt_subscription;
    session.api_key = first_key;
    session.account_id = first_account;
    session.turn_settings.fast_mode = true;
    session.turn_settings.effort = .auto;

    var route = try ModelRoute.take(alloc, &state, session);
    defer route.deinit(alloc);
    // The copy is in memory of its own, so a switch that frees the session's strings leaves it whole.
    try std.testing.expect(route.api_key.ptr != first_key.ptr);
    try std.testing.expect(route.model.ptr != session.model.ptr);
    try std.testing.expect(route.account_id.?.ptr != first_account.ptr);

    // A switch of the provider, as `session/set_config_option` makes it.
    session.provider = .gateway;
    session.credential_source = .ai_gateway_api_key;
    session.api_key = "second-key";
    session.account_id = null;
    session.turn_settings.fast_mode = false;

    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();

    var child = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1", .route = &route };
    const kept = child.routeView(session);
    try std.testing.expectEqual(model_provider.ProviderId.codex, kept.provider);
    const kept_sign_in = try child.toolSignIn(arena);
    try std.testing.expectEqual(@as(?types.CredentialSource, .chatgpt_subscription), kept_sign_in.credential_source);
    try std.testing.expectEqualStrings(first_key, kept_sign_in.api_key);
    try std.testing.expectEqualStrings(first_account, kept_sign_in.account_id.?);
    try std.testing.expect(kept.turn_settings.fast_mode);
    try std.testing.expect(kept.turn_settings.effort == .auto);
    try std.testing.expect(child.capabilityResolver() == &route.resolver);

    // A context without a copy, a prompt's own, reads the session as it is.
    var own = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    const live = own.routeView(session);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, live.provider);
    try std.testing.expectEqualStrings("second-key", (try own.toolSignIn(arena)).api_key);
    try std.testing.expect(own.capabilityResolver() == &state.capability_resolver);
}

/// What a subagent's one model request carried, and how often its run read
/// fx's own sign-in through the OAuth transport or the secret store.
const AcpRoutedChildForTest = struct {
    const oauth_transport = @import("../core/auth/oauth_transport.zig");
    const authority = @import("../core/subagent/authority.zig");

    source: ?types.CredentialSource = null,
    secret_buf: [64]u8 = undefined,
    secret_len: usize = 0,
    requests: usize = 0,
    transport_calls: usize = 0,
    store_calls: usize = 0,

    fn secret(self: *const AcpRoutedChildForTest) []const u8 {
        return self.secret_buf[0..self.secret_len];
    }

    fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        const self: *AcpRoutedChildForTest = @ptrCast(@alignCast(raw.?));
        try request.admission.admit();
        self.requests += 1;
        self.source = request.credential.credentialSource();
        const bytes = request.credential.secret() orelse "";
        self.secret_len = @min(bytes.len, self.secret_buf.len);
        @memcpy(self.secret_buf[0..self.secret_len], bytes[0..self.secret_len]);
        return .{ .completed = .{ .completion = .{ .content = "done", .finish_reason = .stop } } };
    }

    fn execute(raw: ?*anyopaque, _: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *AcpRoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.transport_calls += 1;
        return error.TestUnexpectedResult;
    }

    fn storePresence(raw: ?*anyopaque) host.SecretStorePresence {
        const self: *AcpRoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        return .missing;
    }

    fn storeLoad(raw: ?*anyopaque, _: Allocator) host.SecretStoreLoadError!?[]u8 {
        const self: *AcpRoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        return null;
    }

    fn storeWrite(raw: ?*anyopaque, _: Allocator, _: []const u8) host.SecretStoreWriteError!void {
        const self: *AcpRoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
    }

    fn storeInteractive(raw: ?*anyopaque) host.SecretStoreWriteError!bool {
        const self: *AcpRoutedChildForTest = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        return false;
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }
};

const AcpRoutedChildCase = struct {
    parent_provider: model_provider.ProviderId = .gateway,
    child_provider: model_provider.ProviderId,
    child_model: []const u8,
    /// A libfx host that manages every provider route but Gateway and hands
    /// fx its Gateway key; otherwise plain `fx acp`.
    libfx_host: bool = true,
    /// The live session holds a ready Grok login of its own.
    live_grok_login: bool = false,
    /// When that login is due for a refresh; null when never.
    live_refresh_after_ms: ?i64 = null,
    /// Runs the adapter with ACP's route rule on this copy of the parent's
    /// sign-in, the copy `runSubagentChild` holds when the client switched
    /// the session after it was taken.
    stale_copy: ?ToolSignIn = null,
};

/// Runs one subagent turn as `case` says: through `runSubagentChild`, or the
/// adapter with ACP's route rule on a stale copy. HOME holds a stored Grok
/// and Codex login.
fn runAcpRoutedChildForTest(case: AcpRoutedChildCase) !AcpRoutedChildForTest {
    const parent_provider = case.parent_provider;
    const alloc = std.testing.allocator;
    const profile_paths = @import("../core/shared/profile_paths.zig");
    const stored_login_testing = @import("../core/auth/stored_login_testing.zig");
    const child_state = @import("../core/subagent/child_state.zig");
    const tool_host = @import("../core/subagent/tool_host.zig");

    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    const login = "{\"version\":1,\"access_token\":\"stored-access\",\"refresh_token\":\"saved-refresh\",\"expires_at_ms\":4102444800000,\"account_id\":\"acct_fixture\"}";
    for ([_][]const u8{ profile_paths.grok_auth_file_name, profile_paths.chatgpt_auth_file_name }) |file_name| {
        var path_buf: [128]u8 = undefined;
        try home.tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = try std.mem.print(&path_buf, ".fx/{s}", .{file_name}),
            .data = login,
            .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
        });
    }

    var observed: AcpRoutedChildForTest = .{};
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.cfg.auth_mode = .local;
    if (case.libfx_host) {
        // What a libfx host's ACP config sets (`napi_core_main.zig`, `wasm_core_main.zig`).
        state.cfg.provider_auth_mode = .host_managed;
        state.cfg.credential_override = "host-gateway-key";
    }
    state.cfg.gateway_provider.oauth_transport = .{ .context = &observed, .execute_fn = AcpRoutedChildForTest.execute };
    state.cfg.secret_store = .{
        .context = &observed,
        .backend_label = "counting store",
        .presence_fn = AcpRoutedChildForTest.storePresence,
        .load_fn = AcpRoutedChildForTest.storeLoad,
        .store_fn = AcpRoutedChildForTest.storeWrite,
        .store_interactive_fn = AcpRoutedChildForTest.storeInteractive,
    };
    const fake_stream: provider_set.Bundle = .{
        .agent_stream = .{ .context = &observed, .stream_fn = AcpRoutedChildForTest.stream },
    };
    state.cfg.provider_set = .{ .gateway = fake_stream, .codex = fake_stream, .grok = fake_stream, .google = fake_stream };
    var capture_dir = std.testing.tmpDir(.{});
    defer capture_dir.cleanup();
    var capture = try capture_dir.dir.createFile(io_mod.getIo(), "acp-out.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    state.writer = .{ .stdout = capture };

    const active = &state.active_session.?;
    active.provider = parent_provider;
    if (case.live_grok_login) {
        // The client switched the session to Grok, which signed in.
        secret.zeroAndFree(alloc, state.api_key);
        state.api_key = try alloc.dupe(u8, "live-grok-token");
        if (state.account_id) |prev| alloc.free(prev);
        state.account_id = try alloc.dupe(u8, "acct_fixture");
        state.credential_source = .grok_subscription;
        state.credential_refresh_after_ms = case.live_refresh_after_ms;
        active.api_key = state.api_key;
        active.account_id = state.account_id;
        active.credential_source = .grok_subscription;
        active.credential_refresh_after_ms = case.live_refresh_after_ms;
    } else if (parent_provider != .gateway) {
        // The parent's turn on a route the host manages left the host marker.
        secret.zeroAndFree(alloc, state.api_key);
        state.api_key = &.{};
        state.credential_source = .host_managed;
        active.api_key = &.{};
        active.credential_source = .host_managed;
    }

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const subagent_host = try tool_host.Runtime.create(alloc, &parent.children, .{ .resolve_fn = AcpRoutedChildForTest.resolve }, .{});
    state.subagent_host = subagent_host;
    // The host ends here, before the store it reads, and not in `state.deinit`.
    defer {
        state.subagent_host = null;
        subagent_host.deinit();
    }
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), "routed-child", parent.home, parent.seed(""));
    defer child.close();
    var turn = try subagent_execution.TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    turn.active_work_id = "routed-work";
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "routed-work"),
        .message = try alloc.dupe(u8, "hello"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "routed-child", "worker", "", work);
    try parent.stateStore().save(alloc, child_registry);
    var resolver = AcpRoutedChildForTest.authority.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = AcpRoutedChildForTest.resolve },
    };
    turn.live_authority = &resolver;
    turn.child_id = "routed-child";
    var admission = try subagent_domain.captureAdmission(alloc, .{
        .parent_id = parent.parent.id(),
        .source_id = parent.parent.id(),
        .model = case.child_model,
        .effort = .auto,
        .permission_mode = .yolo,
        .provider = case.child_provider,
    });
    defer admission.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    const message: subagent_domain.QueuedMessage = .{
        .id = @constCast("routed-message"),
        .source_id = @constCast("parent"),
        .content = @constCast("hello"),
        .created_at_ms = 0,
    };
    const outcome = if (case.stale_copy) |copy| outcome: {
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        break :outcome try subagent_agent_adapter.run(.{
            .host = subagent_host,
            .tool_context = ctx.toolContextWithSignIn(copy, &.{}),
            .provider_set = state.cfg.provider_set,
            .system_prompt = "",
            .context_registry = state.cfg.context_registry,
            .context_enabled = false,
            .route_credential = .{ .context = &state, .prepare_fn = childRouteCredential },
            .recovery_retry_budget_ms = null,
        }, &turn, message, admission, &cancel);
    } else try runSubagentChild(&state, &turn, message, admission, &cancel);
    try std.testing.expectEqual(subagent_execution.RunOutcome.completed, outcome);
    return observed;
}

test "a libfx subagent sends the host marker on the routes its host manages and the host's key on Gateway" {
    // A Grok child under a Gateway parent reads no login of fx's own.
    const grok = try runAcpRoutedChildForTest(.{ .child_provider = .grok, .child_model = "grok-4.5" });
    try std.testing.expectEqual(@as(usize, 1), grok.requests);
    try std.testing.expectEqual(types.CredentialSource.host_managed, grok.source.?);
    try std.testing.expectEqualStrings("", grok.secret());
    try std.testing.expectEqual(@as(usize, 0), grok.transport_calls);
    try std.testing.expectEqual(@as(usize, 0), grok.store_calls);

    // A Gateway child under a Grok parent, which holds the host marker, sends the host's Gateway key.
    const gateway = try runAcpRoutedChildForTest(.{ .parent_provider = .grok, .child_provider = .gateway, .child_model = "test-model" });
    try std.testing.expectEqual(@as(usize, 1), gateway.requests);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, gateway.source.?);
    try std.testing.expectEqualStrings("host-gateway-key", gateway.secret());
    try std.testing.expectEqual(@as(usize, 0), gateway.transport_calls);
    try std.testing.expectEqual(@as(usize, 0), gateway.store_calls);
}

test "a subagent never sends its copy of the Gateway key on a Grok route that the live session signed in to" {
    // The child took its copy while the session was on Gateway; the client
    // then switched the session to Grok. Only the copy decides what it keeps.
    const grok = try runAcpRoutedChildForTest(.{
        .parent_provider = .grok,
        .child_provider = .grok,
        .child_model = "grok-4.5",
        .libfx_host = false,
        .live_grok_login = true,
        .stale_copy = .{ .api_key = "gateway-key", .credential_source = .ai_gateway_api_key, .account_id = null, .gateway_team = null },
    });
    try std.testing.expectEqual(@as(usize, 1), grok.requests);
    try std.testing.expectEqual(types.CredentialSource.grok_subscription, grok.source.?);
    try std.testing.expect(!std.mem.eql(u8, grok.secret(), "gateway-key"));
    try std.testing.expectEqualStrings("stored-access", grok.secret());
}

test "a subagent signs in again when its copy of the Grok login is due for a refresh, and revalidates before then" {
    // A refresh time long past: the copy is due, so the child reads the stored login.
    const refreshed = try runAcpRoutedChildForTest(.{
        .parent_provider = .grok,
        .child_provider = .grok,
        .child_model = "grok-4.5",
        .libfx_host = false,
        .live_grok_login = true,
        .live_refresh_after_ms = 1,
    });
    try std.testing.expectEqual(@as(usize, 1), refreshed.requests);
    try std.testing.expectEqual(types.CredentialSource.grok_subscription, refreshed.source.?);
    try std.testing.expectEqualStrings("stored-access", refreshed.secret());

    // A refresh time in 2100: file-only Grok still revalidates against the store without calling the issuer.
    const kept = try runAcpRoutedChildForTest(.{
        .parent_provider = .grok,
        .child_provider = .grok,
        .child_model = "grok-4.5",
        .libfx_host = false,
        .live_grok_login = true,
        .live_refresh_after_ms = 4102444800000,
    });
    try std.testing.expectEqual(@as(usize, 1), kept.requests);
    try std.testing.expectEqual(types.CredentialSource.grok_subscription, kept.source.?);
    try std.testing.expectEqualStrings("stored-access", kept.secret());
    try std.testing.expectEqual(@as(usize, 0), kept.transport_calls);
    try std.testing.expectEqual(@as(usize, 0), kept.store_calls);
}

test "ACP refreshes typed registry context and propagates enabled gathering errors" {
    const alloc = std.testing.allocator;
    AcpContextRegistryFixture.reset();

    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();

    try refreshProjectContext(&state, alloc, null);
    try std.testing.expectEqual(@as(usize, 1), AcpContextRegistryFixture.gather_calls);
    var contribution = state.context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("test.acp_context", contribution.provider_id);
    try std.testing.expectEqualStrings("ACP registry context 1", contribution.content);

    try refreshProjectContext(&state, alloc, null);
    try std.testing.expectEqual(@as(usize, 2), AcpContextRegistryFixture.gather_calls);
    contribution = state.context_snapshot.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("ACP registry context 2", contribution.content);

    state.context_enabled = false;
    try refreshProjectContext(&state, alloc, null);
    try std.testing.expectEqual(@as(usize, 2), AcpContextRegistryFixture.gather_calls);
    try std.testing.expect(state.context_snapshot.contribution == null);

    state.context_enabled = true;
    AcpContextRegistryFixture.gather_error = error.WriteFailed;
    try std.testing.expectError(
        error.WriteFailed,
        refreshProjectContext(&state, alloc, null),
    );
    try std.testing.expectEqual(@as(usize, 3), AcpContextRegistryFixture.gather_calls);
    try std.testing.expect(state.context_snapshot.contribution == null);
}

test "a copy of the project context keeps its bytes when the next prompt gathers it again" {
    const alloc = std.testing.allocator;
    AcpContextRegistryFixture.reset();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    try refreshProjectContext(&state, alloc, null);

    // What a subagent's turn takes when it starts.
    var copy = try state.context_snapshot.dupe(alloc);
    defer copy.deinit(alloc);
    try std.testing.expectEqualStrings("ACP registry context 1", copy.modelVisibleBytes());

    // The next prompt gathers the context again and frees the snapshot the copy was made from.
    try refreshProjectContext(&state, alloc, null);
    try std.testing.expectEqualStrings("ACP registry context 2", state.context_snapshot.modelVisibleBytes());
    try std.testing.expectEqualStrings("ACP registry context 1", copy.modelVisibleBytes());
}

test "ACP prompt propagates context provider errors before pending prompt state" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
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
            handlePromptWithInputId(&state, alloc, &msg, "code", .ask, &usage, null, null, null),
        );
        try std.testing.expectEqual(@as(usize, 1), AcpContextRegistryFixture.gather_calls);
        try std.testing.expect(state.context_snapshot.contribution == null);
    }
}

test "ACP registry callbacks preserve snapshot bytes before transient context" {
    const alloc = std.testing.allocator;
    AcpContextRegistryFixture.reset();

    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    try refreshProjectContext(&state, alloc, null);

    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = state.active_session.?.session_id,
        .captured_permission_mode = .auto,
    };
    state.active_session.?.permission_mode = .ask;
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
        PermissionMode.auto,
        AcpContextRegistryFixture.transient_permission_mode orelse return error.TestExpectedEqual,
    );

    const tool_context = try ctx.toolContext(arena);
    try std.testing.expectEqual(PermissionMode.auto, tool_context.permission_mode);

    state.context_enabled = false;
    try std.testing.expectEqualStrings("", ctx.modelVisibleProjectContext());
    try std.testing.expect(!agentRuntimeDeps(&ctx).context_enabled);
    try std.testing.expect(!agentRuntimeDeps(&ctx).early_tool_request_notices);
    try std.testing.expect(!agentRuntimeDeps(&ctx).pending_tool_headers);
}

test "ACP binds compaction activity for non-libfx clients so compactions notify the client" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    state.cfg.minimal_kernel = false;
    state.client_compaction = false;
    try std.testing.expect(agentRuntimeDeps(&ctx).compaction_activity != null);
    state.cfg.minimal_kernel = true;
    try std.testing.expect(agentRuntimeDeps(&ctx).compaction_activity == null);
    state.client_compaction = true;
    try std.testing.expect(agentRuntimeDeps(&ctx).compaction_activity != null);
}

test "ACP compaction done line uses the terminal wording for elapsed seconds" {
    var buf: [compaction_done_line_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("Context compacted (2m10s)", compactionDoneLine(&buf, 1_000, 131_000).?);
    try std.testing.expectEqualStrings("Context compacted (0s)", compactionDoneLine(&buf, 5_000, 4_000).?);
}

test "ACP compaction callbacks gate compaction_update, notices, text fallback, and live ids by capabilities" {
    const alloc = std.testing.allocator;
    const FrameCapture = struct {
        alloc: Allocator,
        frames: std.ArrayList([]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.frames.items) |frame| self.alloc.free(frame);
            self.frames.deinit(self.alloc);
        }

        fn clear(self: *@This()) void {
            for (self.frames.items) |frame| self.alloc.free(frame);
            self.frames.clearRetainingCapacity();
        }

        fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const copy = try self.alloc.dupe(u8, frame);
            errdefer self.alloc.free(copy);
            try self.frames.append(self.alloc, copy);
        }

        fn joined(self: *const @This(), a: Allocator) ![]u8 {
            return std.mem.join(a, "\n", self.frames.items);
        }
    };

    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: FrameCapture = .{ .alloc = alloc };
    defer capture.deinit();
    state.writer = jsonrpc.Writer.initCallback(&capture, FrameCapture.write);
    state.cfg.minimal_kernel = false;

    // 1. session.compaction + session.notices: gets compaction_update only,
    //    never duplicate notices or text; deduplicates in_progress across
    //    summary -> publication; unique live ids after failure; silent no-op;
    //    normalizes writeMayHaveLanded publication errors; sends nothing when
    //    no active session matches.
    state.client_compaction = true;
    state.client_notices = true;
    state.active_session.?.compaction_nonce = "0123456789abcdef".*;
    {
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        // Pre-start no-op sends nothing and does not consume compaction-1.
        const noop = compactionBegin(@ptrCast(&ctx), .automatic, 1);
        compactionRunning(@ptrCast(&ctx), noop, .preparation);
        compactionSettle(@ptrCast(&ctx), noop, .{ .outcome = .no_op });
        try std.testing.expectEqual(@as(usize, 0), capture.frames.items.len);

        // Pre-start failure sends single failed update with compaction-1-<nonce>
        // and consumes 1 so the next attempt uses 2.
        const pre_fail = compactionBegin(@ptrCast(&ctx), .automatic, 1);
        compactionRunning(@ptrCast(&ctx), pre_fail, .preparation);
        compactionSettle(@ptrCast(&ctx), pre_fail, compaction_activity.failure(error.ContextCompactionUnavailable, .preparation, false));
        try std.testing.expectEqual(@as(usize, 1), capture.frames.items.len);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "\"compactionId\":\"compaction-1-0123456789abcdef\",\"status\":\"failed\",\"error\":\"Compaction was not started. Check authentication.\"") != null);

        // Next compaction gets compaction-2-<nonce>, sends in_progress once
        // across summary and publication, then completed, with no notice/text.
        capture.clear();
        const ok_op = compactionBegin(@ptrCast(&ctx), .automatic, 2);
        compactionRunning(@ptrCast(&ctx), ok_op, .preparation);
        compactionRunning(@ptrCast(&ctx), ok_op, .summary);
        compactionRunning(@ptrCast(&ctx), ok_op, .publication);
        compactionSettle(@ptrCast(&ctx), ok_op, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed });
        try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "\"compactionId\":\"compaction-2-0123456789abcdef\",\"status\":\"in_progress\"") != null);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[1], "\"compactionId\":\"compaction-2-0123456789abcdef\",\"status\":\"completed\"") != null);
        const all = try capture.joined(alloc);
        defer alloc.free(all);
        try std.testing.expect(std.mem.find(u8, all, "\"sessionUpdate\":\"notice\"") == null);
        try std.testing.expect(std.mem.find(u8, all, "Context compacted") == null);

        // Started then cancelled gets compaction-3-<nonce> in_progress -> cancelled.
        capture.clear();
        const cancel_op = compactionBegin(@ptrCast(&ctx), .manual, 3);
        compactionRunning(@ptrCast(&ctx), cancel_op, .summary);
        compactionSettle(@ptrCast(&ctx), cancel_op, compaction_activity.failure(error.Cancelled, .summary, true));
        try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "\"compactionId\":\"compaction-3-0123456789abcdef\",\"status\":\"in_progress\"") != null);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[1], "\"compactionId\":\"compaction-3-0123456789abcdef\",\"status\":\"cancelled\"") != null);

        // Publication I/O fault that writeMayHaveLanded accepts is normalized
        // to uncertain publication wording even when feedback.publication was not_published.
        capture.clear();
        const pub_fail = compactionBegin(@ptrCast(&ctx), .automatic, 4);
        compactionRunning(@ptrCast(&ctx), pub_fail, .publication);
        compactionSettle(@ptrCast(&ctx), pub_fail, compaction_activity.failure(error.NoSpaceLeft, .publication, false));
        try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[1], "\"compactionId\":\"compaction-4-0123456789abcdef\",\"status\":\"failed\",\"error\":\"Compaction could not confirm saved context. Reopen the session before retrying.\"") != null);

        // Unmatched session_id invents no id and emits nothing.
        capture.clear();
        var missing_ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "other_session" };
        const orphan = compactionBegin(@ptrCast(&missing_ctx), .automatic, 5);
        compactionRunning(@ptrCast(&missing_ctx), orphan, .summary);
        compactionSettle(@ptrCast(&missing_ctx), orphan, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed });
        try std.testing.expectEqual(@as(usize, 0), capture.frames.items.len);
    }

    // 2. session.notices only: gets one info notice on completion, nothing on
    //    failure/cancel, and splits assistant message ids around the notice.
    capture.clear();
    state.client_compaction = false;
    state.client_notices = true;
    {
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        try pushText(@ptrCast(&ctx), .{ .assistant_source = "before" });
        const before_id = try alloc.dupe(u8, &ctx.message_id);
        defer alloc.free(before_id);

        const fail_op = compactionBegin(@ptrCast(&ctx), .automatic, 1);
        compactionRunning(@ptrCast(&ctx), fail_op, .summary);
        compactionSettle(@ptrCast(&ctx), fail_op, compaction_activity.failure(error.Timeout, .summary, false));
        try std.testing.expectEqual(@as(usize, 1), capture.frames.items.len);

        const ok_op = compactionBegin(@ptrCast(&ctx), .automatic, 2);
        compactionRunning(@ptrCast(&ctx), ok_op, .summary);
        compactionSettle(@ptrCast(&ctx), ok_op, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed });
        try pushText(@ptrCast(&ctx), .{ .assistant_source = "after" });

        try std.testing.expectEqual(@as(usize, 3), capture.frames.items.len);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[1], "\"sessionUpdate\":\"notice\",\"severity\":\"info\",\"title\":\"Context compacted (") != null);
        try std.testing.expect(!std.mem.eql(u8, before_id, &ctx.message_id));
        const all = try capture.joined(alloc);
        defer alloc.free(all);
        try std.testing.expect(std.mem.find(u8, all, "\"compaction_update\"") == null);
    }

    // 3. Plain ACP client (neither capability, non-libfx): gets one agent text
    //    line on completion, no notice and no compaction_update.
    capture.clear();
    state.client_compaction = false;
    state.client_notices = false;
    {
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        const ok_op = compactionBegin(@ptrCast(&ctx), .automatic, 1);
        compactionRunning(@ptrCast(&ctx), ok_op, .summary);
        compactionSettle(@ptrCast(&ctx), ok_op, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed });
        try std.testing.expectEqual(@as(usize, 1), capture.frames.items.len);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "\"sessionUpdate\":\"agent_message_chunk\"") != null);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "Context compacted (") != null);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "\"compaction_update\"") == null);
        try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "\"sessionUpdate\":\"notice\"") == null);
    }
}

fn turnBytesOfToolCallbacks(ctx: *AcpContext, call: ToolCall, instructions: []const u8) !usize {
    var turn = testing_allocator.TurnArena.init();
    defer turn.deinit();
    const arena = turn.allocator();
    _ = try validateToolCallTexts(ctx, arena, call);
    _ = try checkToolAvailability(ctx, arena, call);
    _ = try mcpPermissionForCall(ctx, arena, call, &.{});
    _ = try permissionTargetForCall(ctx, arena, call, &.{});
    const review = TestReviewTurn.init("run", call);
    _ = try requestToolPermissionOutcomeWithRequest(ctx, arena, call, review.context(), .yolo, &.{}, null, null, &.{}, null);
    _ = try instructionReadAllowed(ctx, arena, instructions, .yolo, &.{}, null);
    return turn.requested_bytes;
}

test "ACP tool callbacks keep results but not permission snapshots in the turn arena" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = "rules" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const instructions = try std.Io.Dir.path.join(alloc, &.{ workspace, "AGENTS.md" });
    defer alloc.free(instructions);
    var state = try initTestAcpState(alloc, workspace, .yolo);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = state.active_session.?.session_id };
    const call: ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" };
    const plain = try turnBytesOfToolCallbacks(&ctx, call, instructions);
    for (0..8) |index| {
        var target: [32]u8 = undefined;
        try state.active_session.?.retainGrant(alloc, "bash", try std.mem.print(&target, "unrelated command {d}", .{index}), 0);
    }
    try std.testing.expectEqual(plain, try turnBytesOfToolCallbacks(&ctx, call, instructions));
}

test "a prompt's own context follows the session's permission mode, and a captured mode wins" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .yolo);
    defer state.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var prompt_ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = state.active_session.?.session_id };
    const deps = agentRuntimeDeps(&prompt_ctx);
    const snapshot = deps.snapshot_root_permission_mode orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(PermissionMode.yolo, snapshot(deps.ctx));

    // The client lowers the mode while the turn runs.
    state.active_session.?.permission_mode = .ask;
    try std.testing.expectEqual(PermissionMode.ask, snapshot(deps.ctx));
    try std.testing.expectEqual(PermissionMode.ask, (try prompt_ctx.toolContext(arena)).permission_mode);

    var child_ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = state.active_session.?.session_id, .captured_permission_mode = .auto };
    try std.testing.expectEqual(PermissionMode.auto, child_ctx.permissionMode());

    var gone_ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "closed_session" };
    state.active_session.?.permission_mode = .yolo;
    try std.testing.expectEqual(PermissionMode.ask, gone_ctx.permissionMode());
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
    dir.symLink(std.testing.io, target_path, link_path, .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) {
            return error.SkipZigTest;
        }
        return err;
    };
}

test "ACP deps validate malformed registered calls" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const deps = agentRuntimeDeps(&ctx);
    try deps.finalize_turn(deps.ctx, .{ .turn_id = 8, .outcome = .completed, .disposition = null });
    const validate = deps.validate_tool_call_texts orelse return error.TestExpectedEqual;
    const result = (try validate(deps.ctx, arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    })).result;
    try std.testing.expectEqualStrings("web_fetch field \"url\" must be a string", result.failure);
}

test "a content filter block after a kept failed turn keeps end_turn" {
    const alloc = std.testing.allocator;
    var kept_state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer kept_state.deinit();
    var kept = AcpContext{ .alloc = alloc, .state = &kept_state, .session_id = "session_1" };
    const kept_deps = agentRuntimeDeps(&kept);
    try kept_deps.finalize_turn(kept_deps.ctx, .{ .turn_id = 8, .outcome = .failed, .disposition = .kept_failure });
    kept.applyRefusalStopReason();
    try std.testing.expectEqual(acp_types.StopReason.end_turn, kept.stop_reason);

    var dropped_state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer dropped_state.deinit();
    var dropped = AcpContext{ .alloc = alloc, .state = &dropped_state, .session_id = "session_2" };
    const dropped_deps = agentRuntimeDeps(&dropped);
    try dropped_deps.finalize_turn(dropped_deps.ctx, .{ .turn_id = 9, .outcome = .failed, .disposition = null });
    dropped.applyRefusalStopReason();
    try std.testing.expectEqual(acp_types.StopReason.refused, dropped.stop_reason);
}

test "ACP prompt answers end_turn when a turn after a refused one completes" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    const deps = agentRuntimeDeps(&ctx);

    try deps.finalize_turn(deps.ctx, .{ .turn_id = 8, .outcome = .failed, .disposition = null });
    try std.testing.expectEqual(acp_types.StopReason.refused, ctx.stop_reason);
    // The report turn that follows in the same prompt holds the turn, so the answer is its own.
    try deps.finalize_turn(deps.ctx, .{ .turn_id = 9, .outcome = .completed, .disposition = null });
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
        var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        const deps = agentRuntimeDeps(&ctx);

        try deps.finalize_turn(deps.ctx, .{ .turn_id = 8, .outcome = case.outcome, .disposition = case.disposition });

        try std.testing.expectEqual(case.expected, ctx.stop_reason);
        for ([_]acp_types.PromptProtocol{ .acp, .libfx }) |protocol| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try acp_types.writePromptResponseWithUsage(&out.writer, ctx.stop_reason, .{}, protocol);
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
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const deps = agentRuntimeDeps(&ctx);
    const validate = deps.validate_tool_call_texts orelse return error.TestExpectedEqual;
    const result = (try validate(deps.ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    })).result;
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", result.failure);
}

const web_search_runtime_mod = @import("../core/tooling/web_search_runtime.zig");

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
    const web_search_contract = @import("../core/tooling/web_search_contract.zig");
    const web_search_runtime = @import("../core/tooling/web_search_runtime.zig");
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
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{ .alloc = arena, .state = &state, .session_id = "session_1" };
    var provider_state = ProviderState{};
    var provider = state.web_search_runtime.provider orelse return error.TestExpectedEqual;
    provider.context = @ptrCast(&provider_state);
    provider.execute_fn = FailingWebSearchProvider.execute;
    state.web_search_runtime = web_search_runtime.Runtime.init(.{
        .provider = provider,
    });

    state.web_search_runtime.configure(.{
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
    try deps.append_runtime_context(deps.ctx, arena, state.active_session.?.model, &messages);

    {
        var live = try state.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("stale-key", live.api_key);
    }

    const validate = deps.validate_tool_call_texts orelse return error.TestExpectedEqual;
    const validation = (try validate(deps.ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    })).result;
    const session = if (state.active_session) |*active| active else return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", validation.failure);
    try expectWebSearchInputs(alloc, &state.web_search_runtime, .{
        .api_key = session.api_key,
        .worker_model = session.model,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .gateway_chat_url = state.cfg.gateway_chat_url,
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
        .agent_settings = .{ .max_tool_result_bytes = session.turn_settings.max_tool_result_bytes },
    });
    try expectWebSearchInputs(alloc, &state.web_search_runtime, .{
        .api_key = session.api_key,
        .worker_model = session.model,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .gateway_chat_url = state.cfg.gateway_chat_url,
    });
    try std.testing.expectEqual(.failure, execution.status);
    try std.testing.expectEqual(@as(usize, 0), provider_state.calls);
}

test "ACP ChatGPT route removes Gateway-backed auxiliary capabilities" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    state.active_session.?.credential_source = .chatgpt_subscription;
    state.active_session.?.provider = .codex;
    state.active_session.?.api_key = "chatgpt-secret";
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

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
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const direct_call: ToolCall = .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    };
    const direct_review = TestReviewTurn.init("run", direct_call);
    const direct = try requestToolPermissionOutcomeWithRequest(&ctx, arena, direct_call, direct_review.context(), .ask, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, direct.decision);
    try std.testing.expect(direct.execution_authority == null);

    const blocked_call: ToolCall = .{
        .id = "blocked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch blocked.txt\"}",
    };
    const blocked_review = TestReviewTurn.init("run", blocked_call);
    const blocked = try requestToolPermissionOutcomeWithRequest(&ctx, arena, blocked_call, blocked_review.context(), .ask, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, blocked.decision);
    try std.testing.expect(blocked.execution_authority == null);

    state.active_session.?.permission_rules = try testPermissionRuleSet(alloc, "bash", "touch *", .allow);
    const configured_call: ToolCall = .{
        .id = "configured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const configured_review = TestReviewTurn.init("run", configured_call);
    const configured = try requestToolPermissionOutcomeWithRequest(&ctx, arena, configured_call, configured_review.context(), .ask, &.{}, null, null, &.{}, null);
    switch ((configured.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.configured_rule, authority.source),
    }

    state.active_session.?.permission_rules.deinit(alloc);
    state.active_session.?.permission_rules = .{};
    state.cfg.provider_set.gateway.permission_reviewer = null;
    const automatic_call: ToolCall = .{
        .id = "automatic",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt\"}",
    };
    const automatic_review = TestReviewTurn.init("run", automatic_call);
    const automatic = try requestToolPermissionOutcomeWithRequest(&ctx, arena, automatic_call, automatic_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, automatic.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, automatic.denial_reason.?);
    try std.testing.expect(automatic.execution_authority == null);
}

test "ACP auto mode uses automatic review clear and caution without prompting" {
    const FakeClassifier = struct {
        calls: usize = 0,
        decision: permission_auto_classifier.Decision = .clear,
        root_text: []const u8 = "",

        fn classify(
            raw_ctx: ?*anyopaque,
            alloc: Allocator,
            _: permission_auto_classifier.ProviderInput,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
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
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var fake = FakeClassifier{ .decision = .clear };
    state.cfg.provider_set.gateway.permission_reviewer = .{
        .context = &fake,
        .review_fn = FakeClassifier.classify,
    };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, blocked.decision);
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
            raw_ctx: ?*anyopaque,
            alloc: Allocator,
            _: permission_auto_classifier.ProviderInput,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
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
    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    var fake = FakeClassifier{ .decision = .clear };
    state.cfg.provider_set.gateway.permission_reviewer = .{
        .context = &fake,
        .review_fn = FakeClassifier.classify,
    };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(fake.saw_file_mutation_context);
    try std.testing.expectEqualStrings("Create desktop-test.txt with hello.", fake.root_text);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, accepted.decision);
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
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, blocked.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, blocked.denial_reason.?);
    try std.testing.expect(blocked.execution_authority == null);
    const blocked_classifier = blocked.auto_review_result orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(permission_auto_classifier.Decision.caution, blocked_classifier.decision);
    try std.testing.expectEqualStrings("test reviewer rationale", blocked_classifier.rationale);
}

test "ACP admits default-safe web fetch without a rule" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const call: ToolCall = .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    };
    const review = TestReviewTurn.init("run", call);
    const default_outcome = try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, default_outcome.decision);
    try std.testing.expect(default_outcome.execution_authority != null);

    state.active_session.?.permission_rules = try testPermissionRuleSet(alloc, "web_fetch", "domain:example.com", .ask);
    const asked_outcome = try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, asked_outcome.decision);

    state.active_session.?.permission_rules.deinit(alloc);
    state.active_session.?.permission_rules = try testPermissionRuleSet(alloc, "web_fetch", "domain:example.com", .deny);
    const denied_outcome = try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, denied_outcome.decision);
    state.active_session.?.permission_rules.deinit(alloc);
    state.active_session.?.permission_rules = .{};
}

test "ACP admits default-safe web_search before execution" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const call: ToolCall = .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    };
    const review = TestReviewTurn.init("run", call);
    const decision = (try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review.context(), .auto, &.{}, null, null, &.{}, null)).decision;

    try std.testing.expectEqual(types.ToolPermissionDecision.once, decision);
}

test "ACP admits default-safe web_fetch before execution" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const call: ToolCall = .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    };
    const review = TestReviewTurn.init("run", call);
    const decision = (try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review.context(), .auto, &.{}, null, null, &.{}, null)).decision;

    try std.testing.expectEqual(types.ToolPermissionDecision.once, decision);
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    state.gateway_team = try alloc.dupe(u8, "team_before");

    var first = try TurnSignIn.capture(alloc, &state, &state.active_session.?);
    defer first.deinit(alloc);
    var job: worker_runtime.QueuedPrompt = .{
        .author = .user,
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
    server.adoptServerCredential(&state, &refreshed);
    refreshed.deinit(alloc);
    try std.testing.expectEqualStrings("test-api-key", job.api_key);
    try std.testing.expectEqualStrings("team_before", job.gateway_team.?);
    try std.testing.expectEqual(@as(u64, 0), job.warming_epoch);

    // The report turn after it sends the published one.
    var next = try TurnSignIn.capture(alloc, &state, &state.active_session.?);
    defer next.deinit(alloc);
    var report_job = job;
    next.apply(&report_job);
    try std.testing.expectEqualStrings("refreshed-api-key", report_job.api_key);
    try std.testing.expectEqualStrings("team_after", report_job.gateway_team.?);
    try std.testing.expectEqual(types.CredentialSource.ai_gateway_api_key, report_job.credential_source.?);
    try std.testing.expectEqual(@as(u64, 1), report_job.warming_epoch);
}

/// A turn's sign-in copied beside a refresh that publishes a new credential:
/// the publisher replaces and frees the key, account and team under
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
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        server.adoptServerCredential(state, &credential);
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
    /// stops because the publisher finished (RULES.md V6: a signal, no sleep).
    fn runCapturer(self: *SignInRace) void {
        const alloc = std.testing.allocator;
        while (self.published.load(.acquire) == 0 and
            !self.publisher_done.load(.acquire)) std.atomic.spinLoopHint();
        for (0..self.rounds) |_| {
            var sign_in = TurnSignIn.capture(alloc, self.state, &self.state.active_session.?) catch {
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var state = try initTestAcpState(alloc, workspace, .auto);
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    state.gateway_team = try alloc.dupe(u8, "team_123");
    state.context_limits.project_instruction_file_bytes = .{
        .value = .{ .bytes = 17 },
        .source = .command_line,
    };
    // The tool context takes them from the session's turn settings.
    state.active_session.?.turn_settings.fast_mode = true;
    state.active_session.?.turn_settings.ultrafast_mode = true;
    state.active_session.?.turn_settings.effort = types.ReasoningEffort.literal("high");

    const session = &state.active_session.?;
    const config = buildAgentConfig(&state, session, .{
        .advertised_tool_names = &.{"read_file"},
        .advertised_functions = &.{builtin_tools.read_file.model_schema},
        .custom_tool_guidance = "acp custom tool guidance",
    });

    try std.testing.expectEqual(@as(usize, 17), config.context_limits.project_instruction_file_bytes.effectiveBytes());
    try std.testing.expectEqual(config_runtime.context_limits.Source.command_line, config.context_limits.project_instruction_file_bytes.source);
    try std.testing.expect(tool_projection_mod.containsName(config.advertised_tool_names, "read_file"));
    try std.testing.expectEqualStrings("acp custom tool guidance", config.custom_tool_guidance);
    try std.testing.expectEqualStrings("ACP test model overlay", config.model_prompt_overlay.?);
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    var sign_in_arena = std.heap.ArenaAllocator.init(alloc);
    defer sign_in_arena.deinit();
    const arena = sign_in_arena.allocator();
    const tool_ctx = try ctx.toolContext(arena);
    try std.testing.expect(!tool_ctx.web_search_runtime_ready);
    try std.testing.expect(tool_ctx.web_search_backend != null);
    try std.testing.expect(state.web_search_runtime.provider.?.execute_fn == state.cfg.provider_set.gateway.fx_search.?.execute_fn);
    try std.testing.expect(state.web_search_runtime.provider.?.preferred_backends_fn == state.cfg.provider_set.gateway.fx_search.?.preferred_backends_fn);
    try std.testing.expect(tool_ctx.web_fetch_runtime.? == &state.web_fetch_runtime);
    try std.testing.expectEqualStrings("team_123", tool_ctx.gateway_team.?);
    {
        var live = try state.web_search_runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqualStrings("team_123", live.gateway_team.?);
        try std.testing.expectEqualStrings(session.model, live.worker_model);
        try std.testing.expectEqual(state.cfg.gateway_retry_count, live.gateway_retry_count);
        try std.testing.expectEqualStrings(state.cfg.gateway_chat_url, live.gateway_chat_url);
    }
    try std.testing.expect(tool_ctx.agent_settings.ultrafast_mode);
}

test "ACP returns a tool-call write the session refuses to the runtime" {
    // As `cli_ask.zig` "fx ask returns a tool-call write the session refuses
    // to the runtime": ACP used to trace the error and return.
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
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    state.active_session.?.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    }) };
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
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

test "a report turn that yields stops as yielded and leaves its turn open" {
    // A report turn needs a subagent host, which keeps its children in the
    // session log (D22), so no journaled session runs one; the stand-in below
    // yields as a journal's progress does.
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
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    // Test runs use stdout as their protocol channel, so no notice may reach it.
    const Silent = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    state.writer = jsonrpc.Writer.initCallback(null, Silent.write);
    state.active_session.?.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    }) };

    server.enableSubagentHostResuming(&state, .now);
    try std.testing.expect(state.subagent_host != null);
    const subagents = state.subagent_host.?;
    try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
    try std.testing.expectEqual(@as(usize, 1), state.worker.queuedPromptCount());

    // Stands in for setJournalProgress yielding at the report turn's first request save.
    const StandIn = struct {
        var saw_report_text = false;
        var cleared = false;

        fn set(_: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) anyerror!void {
            if (std.mem.find(u8, checkpoint.user.text, "done") != null) saw_report_text = true;
            return error.TurnYielded;
        }
        fn clear(_: *anyopaque) anyerror!void {
            cleared = true;
        }
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{ .context_window = 1_000_000, .image_input_support = .non_native };
        }
        fn resolveCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) anyerror!model_capabilities.Capabilities {
            return capabilities(raw_ctx, model);
        }
    };
    StandIn.saw_report_text = false;
    StandIn.cleared = false;
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    var deps = agentRuntimeDeps(&ctx);
    deps.recovery_checkpoint = .{ .set = StandIn.set, .clear = StandIn.clear };
    deps.available_model_capabilities = StandIn.capabilities;
    deps.resolve_model_capabilities = StandIn.resolveCapabilities;

    const agent_config = buildAgentConfig(&state, &state.active_session.?, .{ .custom_tool_guidance = "" });
    const base: worker_runtime.QueuedPrompt = .{
        .author = .user,
        .prompt = &.{},
        .images = &.{},
        .model = @constCast("test-model"),
        .api_key = &.{},
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    var usage_total: types.Usage = .{};
    const stop = try runReportTurns(&state, &state.active_session.?, alloc, &ctx, &deps, agent_config, base, &usage_total);
    try std.testing.expectEqual(@as(?TerminalOutcome, .{ .stop_reason = .yielded }), stop);
    try std.testing.expectEqual(@as(usize, 0), state.worker.queuedPromptCount());
    // A yielded turn carries the report, so a resume continues it with nothing lost.
    try std.testing.expect(StandIn.saw_report_text);
    // The yielded turn stays open for the host to resume.
    try std.testing.expect(!StandIn.cleared);
}

test "runReportTurns preserves trailing queued reports on pre-step-0 cancel and error" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const Case = enum { cancel, err };
    for ([_]Case{ .cancel, .err }) |case| {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);

        var store = try session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        var state = try initTestAcpState(alloc, workspace, .auto);
        defer state.deinit();
        const Sent = struct {
            fn write(raw: ?*anyopaque, bytes: []const u8) !void {
                const out: *std.ArrayList(u8) = @ptrCast(@alignCast(raw.?));
                try out.appendSlice(std.testing.allocator, bytes);
            }
        };
        var sent: std.ArrayList(u8) = .empty;
        defer sent.deinit(alloc);
        state.writer = jsonrpc.Writer.initCallback(&sent, Sent.write);
        const session = &state.active_session.?;
        session.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
            .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        }) };

        server.enableSubagentHostResuming(&state, .now);
        try std.testing.expect(state.subagent_host != null);
        const subagents = state.subagent_host.?;
        const call_ids = [_][]const u8{ "call-1", "call-2", "call-3" };
        for (call_ids) |cid| {
            try subagents.report_sink.?.post(subagents, .{ .report = .{
                .agent = "reviewer",
                .child_id = "child-1",
                .work_id = cid,
                .call_id = cid,
                .outcome = .completed,
                .output = cid,
            } });
        }
        try std.testing.expectEqual(@as(usize, 3), state.worker.queuedPromptCount());

        const StandIn = struct {
            var cancel_flag: ?*std.atomic.Value(bool) = null;

            fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
                if (cancel_flag) |flag| flag.store(true, .seq_cst);
                return .{ .context_window = 1_000_000, .image_input_support = .non_native };
            }
            fn resolveCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) anyerror!model_capabilities.Capabilities {
                return capabilities(raw_ctx, model);
            }
            fn failRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(ChatMessage)) anyerror!void {
                return error.OutOfMemory;
            }
        };
        StandIn.cancel_flag = if (case == .cancel) &session.cancel_flag else null;
        defer StandIn.cancel_flag = null;
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        var deps = agentRuntimeDeps(&ctx);
        deps.available_model_capabilities = StandIn.capabilities;
        deps.resolve_model_capabilities = StandIn.resolveCapabilities;
        if (case == .err) deps.append_runtime_context = StandIn.failRuntimeContext;

        const agent_config = buildAgentConfig(&state, session, .{ .custom_tool_guidance = "" });
        const base: worker_runtime.QueuedPrompt = .{
            .author = .user,
            .prompt = &.{},
            .images = &.{},
            .model = @constCast("test-model"),
            .api_key = &.{},
            .permission_mode = .auto,
            .history = &.{},
            .grants = &.{},
        };
        var usage_total: types.Usage = .{};
        const result = runReportTurns(&state, session, alloc, &ctx, &deps, agent_config, base, &usage_total);
        switch (case) {
            .cancel => try std.testing.expectEqual(@as(?TerminalOutcome, null), try result),
            .err => try std.testing.expectError(error.OutOfMemory, result),
        }
        try std.testing.expect(ctx.pending_report_batch_author == null);
        try std.testing.expectEqual(@as(usize, 2), state.worker.queuedPromptCount());
        try std.testing.expectEqual(@as(usize, 2), state.report_calls.items.len);
        try std.testing.expect(std.mem.find(u8, sent.items, "call-1") != null);
        try std.testing.expect(std.mem.find(u8, sent.items, "call-2") == null);
        try std.testing.expect(std.mem.find(u8, sent.items, "call-3") == null);

        var second = server.takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
        defer second.deinit(std.heap.c_allocator);
        try std.testing.expectEqualStrings("call-2", second.call.?.call_id);
        var third = server.takeQueuedReport(&state) orelse return error.TestExpectedQueuedReport;
        defer third.deinit(std.heap.c_allocator);
        try std.testing.expectEqualStrings("call-3", third.call.?.call_id);
        try std.testing.expect(server.takeQueuedReport(&state) == null);
    }
}

test "a continued turn that fx leaves out gives its stopped turn back before a report turn or the session info reads the history" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const Case = enum { report_turn, session_info };
    for ([_]Case{ .report_turn, .session_info }) |case| {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);

        // Declared before the state, so the state closes its session before the store ends.
        var store = try session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        var state = try initTestAcpState(alloc, workspace, .auto);
        defer state.deinit();
        // What fx sends the client, which test runs keep off stdout.
        const Sent = struct {
            fn write(raw: ?*anyopaque, bytes: []const u8) !void {
                const out: *std.ArrayList(u8) = @ptrCast(@alignCast(raw.?));
                try out.appendSlice(std.testing.allocator, bytes);
            }
        };
        var sent: std.ArrayList(u8) = .empty;
        defer sent.deinit(alloc);
        state.writer = jsonrpc.Writer.initCallback(&sent, Sent.write);
        const session = &state.active_session.?;
        session.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, home, .acp, .{
            .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        }) };

        // A native resume took the stopped turn out of the history to continue it.
        try session.session_rt.appendHistoryEntry(state.alloc, .{ .assistant = .{ .user = .{ .text = @constCast("Stopped prompt") }, .assistant = @constCast("partial") } });
        var native_taken: ?session_runtime.SessionRuntime.TakenTurn = session.session_rt.takeNewestTurn().?;
        defer if (native_taken) |taken| types.freeHistoryTurn(state.alloc, taken.turn);

        if (case == .report_turn) {
            server.enableSubagentHostResuming(&state, .now);
            const subagents = state.subagent_host.?;
            try subagents.report_sink.?.post(subagents, .{ .report = .{ .agent = "reviewer", .child_id = "child-1", .work_id = "work-1", .call_id = "call-1", .outcome = .completed, .output = "done" } });
        }
        // Stands in for the report turn's first request save: it reads the
        // history the report turn starts from, then yields before any send.
        const StandIn = struct {
            var report_saw_stopped = false;

            fn set(raw_ctx: *anyopaque, _: session_codec.RecoveryCheckpoint) anyerror!void {
                const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
                for (ctx.state.active_session.?.session_rt.agent.history.items) |turn| {
                    if (turn == .assistant and std.mem.eql(u8, turn.assistant.user.text, "Stopped prompt")) report_saw_stopped = true;
                }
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
        StandIn.report_saw_stopped = false;
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        var deps = agentRuntimeDeps(&ctx);
        deps.recovery_checkpoint = .{ .set = StandIn.set, .clear = StandIn.clear };
        deps.available_model_capabilities = StandIn.capabilities;
        deps.resolve_model_capabilities = StandIn.resolveCapabilities;
        // The continued turn ended failed with nothing saved, as a turn fx
        // leaves out ends: no error, no commit, and a refusal for the client.
        try deps.finalize_turn(deps.ctx, .{ .turn_id = 8, .outcome = .failed, .disposition = null });

        const agent_config = buildAgentConfig(&state, session, .{ .custom_tool_guidance = "" });
        const job: worker_runtime.QueuedPrompt = .{
            .author = .user,
            .prompt = &.{},
            .images = &.{},
            .model = @constCast("test-model"),
            .api_key = &.{},
            .permission_mode = .auto,
            .history = &.{},
            .grants = &.{},
        };
        var prompt_input: ParsedPromptInput = .{ .text = @constCast("") };
        var usage_total: types.Usage = .{};
        const outcome = try endPrompt(&state, session, alloc, &ctx, &deps, agent_config, job, &usage_total, &prompt_input, &native_taken, {});
        try std.testing.expect(native_taken == null);
        switch (case) {
            .report_turn => {
                try std.testing.expectEqual(TerminalOutcome{ .stop_reason = .yielded }, outcome);
                try std.testing.expect(StandIn.report_saw_stopped);
            },
            .session_info => {
                try std.testing.expectEqual(TerminalOutcome{ .stop_reason = .refused }, outcome);
                // The title comes from the history's first prompt, the stopped turn's.
                try std.testing.expect(std.mem.find(u8, sent.items, "\"sessionUpdate\":\"session_info_update\",\"title\":\"Stopped prompt\"") != null);
            },
        }
    }
}

// The snapshot's cancel never escapes the prompt as a JSON-RPC internal
// error: the turn ends cancelled.
test "a prompt cancelled before its always-loaded MCP tools load goes on with the host's tools and starts no server" {
    const alloc = std.testing.allocator;
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_]bool{ true, false }) |always_loaded| {
        var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
        defer state.deinit();
        const configs = [_]mcp_contract.McpServerConfig{
            .{ .name = "fake", .command = fixture.server, .always_loaded = always_loaded },
            .{ .name = "other", .command = fixture.server },
        };
        const session = &state.active_session.?;
        session.mcp_host = try mcp_host.Host.create(alloc, io_mod.getIo(), &configs, &fixture.inherited, fixture.options(), builtin_tools.registry);
        session.cancel_flag.store(true, .seq_cst);

        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        defer ctx.deinitPublishedToolCalls();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const tools = try initialDynamicTools(&ctx, arena);
        try std.testing.expectEqual(state.host_tools.dynamic_tools.len, tools.len);

        // The owner takes its requests in turn, so once a later one is
        // answered, a start asked for before it shows in the statuses.
        const runtime = &session.mcp_host.?.runtime;
        _ = try runtime.tools(arena, "other", null);
        var seen: usize = 0;
        for (try runtime.statusesNow(arena)) |status| {
            if (!std.mem.eql(u8, status.name, "fake")) continue;
            seen += 1;
            try std.testing.expectEqual(mcp_runtime.State.idle, status.state);
        }
        try std.testing.expectEqual(@as(usize, 1), seen);
    }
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
            var state = try initTestAcpState(test_alloc, ws, .ask);
            defer state.deinit();
            state.initialized = true;
            var responder: Responder = .{ .state = &state };
            state.writer = jsonrpc.Writer.initCallback(&responder, Responder.write);
            if (case.add_web_fetch_ask_rule) {
                state.active_session.?.permission_rules = try testPermissionRuleSet(test_alloc, "web_fetch", "domain:example.com", .ask);
            }
            defer if (case.add_web_fetch_ask_rule) {
                state.active_session.?.permission_rules.deinit(test_alloc);
                state.active_session.?.permission_rules = .{};
            };
            if (case.use_mcp_tool) {
                const configs = [_]@import("../core/mcp/mcp_contract.zig").McpServerConfig{.{
                    .name = "fake",
                    .command = fixture.server,
                    .always_loaded = true,
                }};
                state.active_session.?.mcp_host = try mcp_host.Host.create(
                    test_alloc,
                    io_mod.getIo(),
                    &configs,
                    &fixture.inherited,
                    fixture.options(),
                    builtin_tools.registry,
                );
            }

            var ctx = AcpContext{ .alloc = test_alloc, .state = &state, .session_id = "session_1" };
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
                    const verdict = try AcpUnansweredApprovalCheck.check(&check_ctx, arena, "worker", case.call);
                    try std.testing.expect(verdict == .allow);
                },
                .approve => {
                    var tool_ctx = try ctx.toolContext(arena);
                    tool_ctx.advertised_dynamic_tool_names = dynamic_names;
                    tool_ctx.root_user_intent_context = "run the action";
                    const verdict = try tool_runtime.checkSubagentApprovalCall(tool_ctx, arena, "worker", case.call);
                    try std.testing.expect(verdict == .allow);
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
                    var config = buildAgentConfig(&state, &state.active_session.?, .{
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
                        .author = .user,
                        .prompt = @constCast("run the action"),
                        .images = &.{},
                        .model = state.active_session.?.model,
                        .api_key = &.{},
                        .permission_mode = .ask,
                        .history = &.{},
                        .grants = &.{},
                    };
                    _ = try agent_runtime.processAgentPrompt(&state.active_session.?.session_rt.agent, &deps, null, .{
                        .view = state.lifecycle_view,
                        .scope = .{ .kind = .acp, .workspace_root = ws, .session_id = "session_1" },
                        .outcome_allocator = test_alloc,
                    }, config, job);
                },
            }

            try std.testing.expectEqual(@as(usize, 1), responder.prompts_seen);
            return types.dupePermissionGrantSlice(test_alloc, state.active_session.?.session_grants);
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

    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    defer ctx.deinitPublishedToolCalls();

    try retainAcpGrant(&ctx, "run_command", "git status*", 0);
    const session = &state.active_session.?;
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
                context.markCardFinished(published);
                if (!context.finalUpdateSent(published)) _ = failures.fetchAdd(1, .monotonic);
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
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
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
    state.writer = jsonrpc.Writer.initCallback(&shared, Shared.onWrite);
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
        .on_pending_wait = Shared.onWait,
        .on_pending_wait_ctx = &shared,
    };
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
    // turn-end cleanup.
    try std.testing.expect(!ctx.hasPublishedToolCall(call.id));
    ctx.markCardFinished(call.id);
    try std.testing.expectEqual(ToolCallCard.open, ctx.published_tool_calls.get(call.id).?.card);
    try std.testing.expect(!ctx.finalUpdateSent(call.id));

    const CountingWriter = struct {
        writes: usize = 0,

        fn write(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
        }
    };
    var counter = CountingWriter{};
    state.writer = jsonrpc.Writer.initCallback(&counter, CountingWriter.write);

    ctx.finishOpenToolCalls("Tool failed");
    try std.testing.expectEqual(@as(usize, 0), counter.writes);

    // Even if a failed entry were ever marked finished, `finalUpdateSent` still
    // rejects it because `entry.state != .published`.
    ctx.published_tool_calls.getPtr(call.id).?.card = .finished;
    try std.testing.expect(!ctx.finalUpdateSent(call.id));

    state.writer = jsonrpc.Writer.initCallback(&shared, Shared.onWrite);
    const provider_call: ToolCall = .{
        .id = "call_uaf_provider_1",
        .name = "exa_search",
        .arguments_json = "{\"query\":\"fx\"}",
    };
    var provider_arena = std.heap.ArenaAllocator.init(alloc);
    defer provider_arena.deinit();
    try std.testing.expectError(error.BrokenPipe, ctx.sendToolCallPending(provider_arena.allocator(), provider_call));

    counter.writes = 0;
    state.writer = jsonrpc.Writer.initCallback(&counter, CountingWriter.write);
    try std.testing.expect(!ctx.hasPublishedToolCall(provider_call.id));
    try ctx.sendProviderTerminal(provider_call.id, .{ .kind = .completed, .summary = "ok" }, "Search ok");
    try std.testing.expectEqual(@as(usize, 0), counter.writes);
}

test "B2118 T2: concurrent sendToolCallPending with same call.id sends pending tool_call before sibling tool_call_update" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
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
    state.writer = jsonrpc.Writer.initCallback(&frame_log, FrameLog.write);

    var hook = HookAllocator{ .backing = alloc, .target_len = call.id.len };
    var ctx = AcpContext{
        .alloc = hook.allocator(),
        .state = &state,
        .session_id = "session_1",
        .on_pending_wait = HookAllocator.onWait,
        .on_pending_wait_ctx = &hook,
    };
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
            c.sendToolCallProgressText(id2, "running") catch |err| {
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

    var state = try initTestAcpState(alloc, workspace, .ask);
    defer state.deinit();
    state.initialized = true;
    var responder = RejectResponder{ .state = &state };
    state.writer = jsonrpc.Writer.initCallback(&responder, RejectResponder.write);

    const ask_rules = try testPermissionRuleSet(alloc, "web_fetch", "domain:example.com", .ask);
    state.active_session.?.permission_rules = ask_rules;
    defer {
        state.active_session.?.permission_rules.deinit(alloc);
        state.active_session.?.permission_rules = .{};
    }

    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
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
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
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
        .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
    }));
    try std.testing.expectEqual(@as(usize, 2), responder.prompts_seen);
}

test "ACP /compact failure text is the terminal app's for the same failure" {
    const cases = [_]struct { err: anyerror, text: []const u8 }{
        .{ .err = error.ContextCompactionUnavailable, .text = "Compaction was not started. Check authentication and try /compact again." },
        .{ .err = error.Timeout, .text = "Compaction failed. Try /compact again." },
        .{ .err = error.ContextCapacityExceeded, .text = "Context is too large to compact. Choose a model with a larger context window." },
        .{ .err = error.SummaryUnreachable, .text = "Compaction failed: fx couldn't reach the provider. Check your connection and try /compact again." },
        .{ .err = error.NothingToCompact, .text = "No context to compact." },
        .{ .err = error.SessionPersistenceUncertain, .text = "Compaction could not confirm saved context. Reopen the session before retrying." },
        // A session write that failed with an I/O fault may still have landed.
        .{ .err = error.NoSpaceLeft, .text = "Compaction could not confirm saved context. Reopen the session before retrying." },
        // Stopped without a cancel from the client.
        .{ .err = error.Cancelled, .text = "Compaction cancelled. Try /compact again when ready." },
        .{ .err = error.Aborted, .text = "Compaction failed. Try /compact again." },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.text, manualCompactFailureMessage(case.err));
}

test "only a prompt that sends a model request asks for one" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var state: server.ServerState = .{
        .alloc = alloc,
        .cfg = .{
            .default_model = "m",
            .default_agent_step_limit = 1,
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .gateway_models_path = "",
            .gateway_provider = test_builtin_gateway.provider,
            .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
            .secret_store = host.unavailable_secret_store,
            .prompt_policy = .{ .system_prompt = "" },
            .ignored_list_entries = &.{},
            .max_list_entries = 0,
            .max_read_file_lines = 0,
            .max_read_file_line_len = 0,
            .max_command_output_bytes = 0,
            .max_tool_result_bytes = 1024,
            .max_history_turns = 10,
            .context_registry = undefined,
            .mode_registry = undefined,
        },
        .writer = undefined,
    };
    var session: server.ActiveSessionState = .{
        .session_id = @constCast("s1"),
        .model = @constCast("test/model"),
        .api_key = @constCast(""),
        .mode = "ask",
        .workspace_root = @constCast("/Users/example/work"),
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = .init(false),
    };
    try std.testing.expect(promptAsksModel(&state, &session, null, null));
    try std.testing.expect(promptAsksModel(&state, &session, .compact, null));
    try std.testing.expect(!promptAsksModel(&state, &session, .rename, null));
    // A bare `/rename` in a chat with nothing to name sends nothing.
    try std.testing.expect(!promptAsksModel(&state, &session, .rename_from_messages, null));
    try session.session_rt.appendHistoryEntry(std.testing.allocator, .{ .assistant = .{
        .user = .{ .text = @constCast("fix the resize test") },
        .assistant = @constCast("done"),
    } });
    defer session.session_rt.deinit(std.testing.allocator);
    // Nor with no sign-in, or with no title model.
    try std.testing.expect(!promptAsksModel(&state, &session, .rename_from_messages, error.StartupCredentialMissing));
    state.cfg.provider_set.gateway.title_model = null;
    try std.testing.expect(!promptAsksModel(&state, &session, .rename_from_messages, null));
    state.cfg.provider_set.gateway.title_model = "test/title";
    state.cfg.provider_set.gateway.agent_stream = .{ .stream_fn = undefined };
    try std.testing.expect(promptAsksModel(&state, &session, .rename_from_messages, null));
}

test "ACP promptCommand matches only bare text /compact on native non-journaled sessions" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var state: server.ServerState = .{
        .alloc = alloc,
        .cfg = .{
            .default_model = "m",
            .default_agent_step_limit = 1,
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .gateway_models_path = "",
            .gateway_provider = test_builtin_gateway.provider,
            .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
            .secret_store = host.unavailable_secret_store,
            .prompt_policy = .{ .system_prompt = "" },
            .ignored_list_entries = &.{},
            .max_list_entries = 0,
            .max_read_file_lines = 0,
            .max_read_file_line_len = 0,
            .max_command_output_bytes = 0,
            .max_tool_result_bytes = 1024,
            .max_history_turns = 10,
            .context_registry = undefined,
            .mode_registry = undefined,
        },
        .writer = undefined,
    };
    var session: server.ActiveSessionState = .{
        .session_id = @constCast("s1"),
        .model = @constCast("test/model"),
        .api_key = @constCast(""),
        .mode = "ask",
        .workspace_root = @constCast("/Users/example/work"),
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = .init(false),
    };
    const bare = "{\"prompt\":[{\"type\":\"text\",\"text\":\"  /compact \\n\"}]}";
    try std.testing.expect(try promptCommand(&state, &session, alloc, bare) == .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact keep plan\"}]}") != .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"}],\"_meta\":{\"fx\":{\"continueRecovery\":true}}}") != .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"}],\"_meta\":{\"fx\":{\"freshOutput\":true}}}") != .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"}],\"_meta\":{\"fx\":{\"rerun\":true}}}") != .compact);
    // On the wire `rerun` is a list of call ids (`parsePromptInputWithFirstImageId`).
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"}],\"_meta\":{\"fx\":{\"rerun\":[\"call-1\"]}}}") != .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"}],\"_meta\":{\"fx\":{\"rerun\":null}}}") == .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"}],\"_meta\":{\"fx\":{\"rerun\":false}}}") == .compact);
    // JSON escapes decode to the same text, so the raw bytes need not hold `compact`.
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/\\u0063ompact\"}]}") == .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/\\u0063ompact keep plan\"}]}") != .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"},{\"type\":\"resource_link\",\"uri\":\"file:///Users/example/work/a.txt\",\"name\":\"a.txt\"}]}") != .compact);
    try std.testing.expect(try promptCommand(&state, &session, alloc, "{\"prompt\":[{\"type\":\"text\",\"text\":\"/compact\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AA==\"}]}") != .compact);

    state.cfg.minimal_kernel = true;
    try std.testing.expect(try promptCommand(&state, &session, alloc, bare) != .compact);
}

test "a turn ends cancelled on a cancelled sign-in read, and fails on a missing one" {
    const cancelled = try turnSignInFailure(std.testing.allocator, error.Cancelled, .gateway);
    try std.testing.expectEqual(acp_types.StopReason.cancelled, cancelled.stop_reason);
    const missing = try turnSignInFailure(std.testing.allocator, error.StartupCredentialMissing, .gateway);
    try std.testing.expect(missing == .rpc_error);
    try std.testing.expectError(error.OutOfMemory, turnSignInFailure(std.testing.allocator, error.OutOfMemory, .gateway));
}

test "a bare /rename ends cancelled on a cancelled sign-in read, and keeps the title on any other failure" {
    try std.testing.expectEqual(RecentTitle.cancelled, try titleWithoutSignIn(error.Cancelled));
    try std.testing.expectError(error.OutOfMemory, titleWithoutSignIn(error.OutOfMemory));
    const missing = try titleWithoutSignIn(error.StartupCredentialMissing);
    try std.testing.expectEqualStrings(session_title_generation.needs_sign_in_text, missing.kept.why);
    try std.testing.expectEqualStrings("", missing.kept.detail);
    const unreadable = try titleWithoutSignIn(error.CredentialStorageUnavailable);
    try std.testing.expectEqualStrings("CredentialStorageUnavailable", unreadable.kept.detail);
}

test "acpTitleCall requests none reasoning only on AI Gateway when the title model lists none" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const Caps = struct {
        fn forModel(model: []const u8) model_capabilities.Capabilities {
            const e = types.ReasoningEffort.literal;
            if (std.mem.eql(u8, model, "test/title-none") or std.mem.eql(u8, model, "test/main-none")) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("high"), e("low"), e("none") }) };
            }
            if (std.mem.eql(u8, model, "test/title-low")) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("low"), e("high") }) };
            }
            return .{};
        }
    };
    var state: server.ServerState = .{
        .alloc = std.testing.allocator,
        .cfg = .{
            .default_model = "m",
            .default_agent_step_limit = 1,
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .gateway_models_path = "",
            .gateway_provider = test_builtin_gateway.provider,
            .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
            .secret_store = host.unavailable_secret_store,
            .prompt_policy = .{ .system_prompt = "" },
            .ignored_list_entries = &.{},
            .max_list_entries = 0,
            .max_read_file_lines = 0,
            .max_read_file_line_len = 0,
            .max_command_output_bytes = 0,
            .max_tool_result_bytes = 1024,
            .max_history_turns = 10,
            .context_registry = undefined,
            .mode_registry = undefined,
        },
        .writer = undefined,
    };
    state.cfg.provider_set.gateway.title_model = "test/title-none";
    state.cfg.provider_set.gateway.agent_stream = .{ .stream_fn = undefined };
    state.cfg.provider_set.gateway.fallback_model_capabilities_fn = Caps.forModel;
    state.cfg.provider_set.codex.title_model = "test/title-none";
    state.cfg.provider_set.codex.agent_stream = .{ .stream_fn = undefined };
    state.cfg.provider_set.codex.fallback_model_capabilities_fn = Caps.forModel;

    var session: server.ActiveSessionState = .{
        .session_id = @constCast("s1"),
        .provider = .gateway,
        .model = @constCast("test/main-high"),
        .api_key = @constCast("test-key"),
        .credential_source = .ai_gateway_api_key,
        .mode = "ask",
        .workspace_root = @constCast("/Users/example/work"),
        .agent_step_limit = 1,
        .turn_settings = .{ .max_tool_result_bytes = 1024 },
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = session_runtime.SessionRuntime.init(10),
        .cancel_flag = .init(false),
    };

    var sign_in = try TurnSignIn.capture(std.testing.allocator, &state, &session);
    defer sign_in.deinit(std.testing.allocator);

    const gw_none = acpTitleCall(&state, &session, sign_in);
    try std.testing.expect(gw_none == .ready);
    try std.testing.expect(gw_none.ready.reasoning.?.eql(.literal("none")));

    // Reads the title model's capabilities, not the session's main model.
    state.cfg.provider_set.gateway.title_model = "test/title-low";
    session.model = @constCast("test/main-none");
    const gw_low = acpTitleCall(&state, &session, sign_in);
    try std.testing.expect(gw_low == .ready);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), gw_low.ready.reasoning);

    session.provider = .codex;
    const codex_none = acpTitleCall(&state, &session, sign_in);
    try std.testing.expect(codex_none == .ready);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), codex_none.ready.reasoning);
}

test "ACP title paths keep the captured TurnSignIn when live state switches account or logs out" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const stored_login_testing = @import("../core/auth/stored_login_testing.zig");
    const oauth_session = @import("../core/auth/oauth_session.zig");
    const alloc = std.testing.allocator;

    const acct_b_json =
        "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"tok-acct-b\",\"refresh_token\":\"refresh\"," ++
        "\"expires_at_ms\":4102444800000,\"scope\":\"openid offline_access\"," ++
        "\"token_type\":\"Bearer\",\"team_id\":\"team-shared\",\"account_id\":\"acct-b\"}";

    const Helpers = struct {
        fn adopt(
            s: *server.ServerState,
            a: Allocator,
            token: []const u8,
            account_id: ?[]const u8,
            team_id: ?[]const u8,
            source: types.CredentialSource,
            refresh_after_ms: ?i64,
        ) !void {
            const owned_token = try a.dupe(u8, token);
            errdefer secret.zeroAndFree(a, owned_token);
            const owned_account = if (account_id) |v| try a.dupe(u8, v) else null;
            errdefer if (owned_account) |v| a.free(v);
            const owned_team = if (team_id) |v| try a.dupe(u8, v) else null;
            var cred: credentials.Credential = .{
                .token = owned_token,
                .source = source,
                .account_id = owned_account,
                .team_id = owned_team,
                .refresh_after_ms = refresh_after_ms,
            };
            defer cred.deinit(a);
            s.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer s.subagent_authority_mutex.unlock(io_mod.getIo());
            server.adoptServerCredential(s, &cred);
        }

        fn copySlot(buf: []u8, value: ?[]const u8) usize {
            const bytes = value orelse return 0;
            const n = @min(buf.len, bytes.len);
            @memcpy(buf[0..n], bytes[0..n]);
            return n;
        }
    };

    const Hook = struct {
        state: *server.ServerState,
        alloc: Allocator,
        calls: usize = 0,
        token_buf: [32]u8 = @splat(0),
        token_len: usize = 0,
        account_buf: [32]u8 = @splat(0),
        account_len: usize = 0,
        team_buf: [32]u8 = @splat(0),
        team_len: usize = 0,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.token_len = Helpers.copySlot(&self.token_buf, request.credential.secret());
            self.account_len = Helpers.copySlot(&self.account_buf, request.credential.accountId());
            self.team_len = Helpers.copySlot(&self.team_buf, request.credential.tenant());
            try request.admission.admit();
            // Switch live server/session state (zeroing and freeing Account A's
            // live credential) and place Account B on the same team in the store.
            try Helpers.adopt(self.state, self.alloc, "tok-acct-b", "acct-b", "team-shared", .fx_login, stored_login_testing.far_future_ms);
            try oauth_session.seedLoginForTest(self.alloc, null, acct_b_json);
            return .{ .failed = .{ .kind = .unauthorized } };
        }
    };

    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "workspace");
    defer alloc.free(workspace);

    var store = try session_adapter.Store.open(alloc, home.home);
    defer store.deinit(alloc);
    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    state.cfg.auth_mode = .local;
    state.cfg.provider_set.gateway.title_model = "test/title";

    const session = &state.active_session.?;
    session.provider = .gateway;
    try session.session_rt.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("fix title auth isolation") },
        .assistant = @constCast("done"),
    } });
    const acct_a_json =
        "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"tok-acct-a\",\"refresh_token\":\"refresh\"," ++
        "\"expires_at_ms\":4102444800000,\"scope\":\"openid offline_access\"," ++
        "\"token_type\":\"Bearer\",\"team_id\":\"team-shared\",\"account_id\":\"acct-a\"}";
    try oauth_session.seedLoginForTest(alloc, null, acct_a_json);
    try Helpers.adopt(&state, alloc, "tok-acct-a", "acct-a", "team-shared", .fx_login, stored_login_testing.far_future_ms);

    var hook: Hook = .{ .state = &state, .alloc = alloc };
    state.cfg.provider_set.gateway.agent_stream = .{ .context = &hook, .stream_fn = Hook.stream };
    const outcome = try titleFromRecentMessages(&state, alloc, session, null);
    switch (outcome) {
        .kept => |kept| {
            try std.testing.expectEqualStrings(session_title_generation.failureText(.provider_failure), kept.why);
            try std.testing.expectEqualStrings("unauthorized", kept.detail);
        },
        .title => |title| {
            alloc.free(title);
            return error.TestUnexpectedResult;
        },
        .cancelled => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqualStrings("tok-acct-a", hook.token_buf[0..hook.token_len]);
    try std.testing.expectEqualStrings("acct-a", hook.account_buf[0..hook.account_len]);
    try std.testing.expectEqualStrings("team-shared", hook.team_buf[0..hook.team_len]);

    // `createAcpTitleTask` and `acpTitleCall` read the captured `TurnSignIn`,
    // not live `session`/`state` after a switch to Account B or logout.
    session.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, workspace, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    }) };
    try Helpers.adopt(&state, alloc, "tok-acct-a", "acct-a", "team-shared", .fx_login, stored_login_testing.far_future_ms);
    var sign_in_a = try TurnSignIn.capture(alloc, &state, session);
    defer sign_in_a.deinit(alloc);

    try Helpers.adopt(&state, alloc, "tok-acct-b", "acct-b", "team-b", .fx_login, stored_login_testing.far_future_ms);
    try std.testing.expect(acpTitleCall(&state, session, sign_in_a) == .ready);
    const task_after_switch = createAcpTitleTask(&state, session, sign_in_a, "fix title auth isolation", null) orelse return error.TestUnexpectedResult;
    defer task_after_switch.destroy();
    try std.testing.expectEqualStrings("tok-acct-a", task_after_switch.api_key.?);
    try std.testing.expectEqualStrings("acct-a", task_after_switch.account_id.?);
    try std.testing.expectEqualStrings("team-shared", task_after_switch.gateway_team.?);

    const logged_out: TurnSignIn = .{
        .api_key = &.{},
        .credential_source = .fx_login,
        .account_id = null,
        .gateway_team = null,
    };
    const unavailable = acpTitleCall(&state, session, logged_out);
    try std.testing.expect(unavailable == .unavailable);
    try std.testing.expectEqualStrings(session_title_generation.needs_sign_in_text, unavailable.unavailable);
    try std.testing.expect(createAcpTitleTask(&state, session, logged_out, "fix title auth isolation", null) == null);

    try Helpers.adopt(&state, alloc, "", null, null, .fx_login, null);
    const task_after_logout = createAcpTitleTask(&state, session, sign_in_a, "fix title auth isolation", null) orelse return error.TestUnexpectedResult;
    defer task_after_logout.destroy();
    try std.testing.expectEqualStrings("tok-acct-a", task_after_logout.api_key.?);
    try std.testing.expectEqualStrings("acct-a", task_after_logout.account_id.?);
    try std.testing.expectEqualStrings("team-shared", task_after_logout.gateway_team.?);
}

test "grantsForAdmission matches inline session-grant merge for null and non-null live_authority" {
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

test "ACP manual /compact records attributed usage once in usage_total and session ledger and skips failed retries" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const compact_usage: types.Usage = .{
        .input_tokens = 4_500,
        .output_tokens = 240,
        .cache_read_tokens = 3_100,
    };
    const Gateway = struct {
        request_count: usize = 0,
        usage: types.Usage,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.request_count += 1;
            if (self.request_count == 1) {
                return .{ .failed = .{
                    .kind = .unauthorized,
                    .http_status = .unauthorized,
                    .renews_credential_on_replay = true,
                    .ownership = .borrowed,
                } };
            }
            const response = "Summarized ACP manual compaction notes.";
            request.events.emit(.{ .content_delta = response });
            return .{ .completed = .{ .completion = .{
                .content = response,
                .finish_reason = .stop,
                .generation_id = "gen_acp_compact",
                .usage = self.usage,
            }, .ownership = .borrowed } };
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var state = try initTestAcpState(alloc, workspace, .auto);
    defer state.deinit();
    const Silent = struct {
        fn write(_: ?*anyopaque, _: []const u8) !void {}
    };
    state.writer = jsonrpc.Writer.initCallback(null, Silent.write);

    var gateway: Gateway = .{ .usage = compact_usage };
    state.cfg.provider_set.gateway.agent_stream = .{
        .context = &gateway,
        .stream_fn = Gateway.stream,
        .trace_name = "test-gateway",
    };

    const session = &state.active_session.?;
    session.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, workspace, .acp, .{
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    }) };

    const calls = [_]types.ToolCall{.{ .id = "read-1", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("read-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("notes"),
        .output_handle = @constCast("tool-results/read-1.txt"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
    const turns = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("exact user request") },
            .assistant = @constCast("exact completed response\n" ++ text_utils.repeat("evidence ", 1_000)),
            .execution = .{ .tool_steps = @constCast(&steps) },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("second user request") },
            .assistant = @constCast("second response"),
        } },
    };
    for (turns) |turn| {
        try session.session_rt.appendHistoryEntry(alloc, turn);
        try session.sink.v2.commitTurn(turn, types.ConversationLanguage.default());
    }

    const prompt_input: ParsedPromptInput = .{ .text = @constCast("/compact") };
    var usage_total: types.Usage = .{};
    const outcome = try handleManualCompact(&state, alloc, session, "normal", .auto, &prompt_input, &usage_total);
    try std.testing.expect(outcome == .stop_reason);
    try std.testing.expectEqual(acp_types.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_count);
    try std.testing.expectEqual(compact_usage, usage_total);

    const v2 = session.sink.v2;
    try std.testing.expectEqual(compact_usage, v2.usage orelse return error.TestExpectedUsage);
    const raw = (try v2.handle.state(arena)).usage orelse return error.TestExpectedUsage;
    const saved = try session_usage.decode(arena, raw);
    try std.testing.expect(saved == .ledger);
    const ledger = &saved.ledger;
    try std.testing.expectEqual(@as(usize, 1), ledger.rows().len);
    try std.testing.expectEqualStrings("gateway", ledger.rows()[0].provider());
    try std.testing.expectEqual(@as(?session_usage.Billing, .metered), ledger.rows()[0].billing);
    try std.testing.expectEqual(@as(u32, 1), ledger.total(0).requests);
    try std.testing.expectEqual(compact_usage, ledger.total(0).usage);
    try std.testing.expectEqual(@as(usize, 1), ledger.openRequests().len);
    try std.testing.expectEqualStrings("gen_acp_compact", ledger.openRequests()[0].requestId());
}

test "ACP manual /compact records a stopped confirmed price only with provider_usage on" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const experiments = @import("../core/config/experiments.zig");
    const debit = try session_usage.parseDecimal("0.012");
    const compact_usage: types.Usage = .{
        .input_tokens = 4_500,
        .output_tokens = 240,
        .cache_read_tokens = 3_100,
    };
    const stopped_receipt = session_usage.Receipt.init(
        compact_usage,
        .{ .reported = .{ .unit = .usd, .value = debit } },
        "gen_acp_compact_stop",
    );
    const Gateway = struct {
        request_count: usize = 0,
        stopped_receipt: session_usage.Receipt,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.request_count += 1;
            request.cancel_flag.store(true, .seq_cst);
            request.attempt_evidence.stopped_receipt = self.stopped_receipt;
            return error.Cancelled;
        }
    };

    const alloc = std.testing.allocator;
    defer experiments.forceForTest(.provider_usage, true);

    for ([_]bool{ true, false }) |provider_usage_on| {
        experiments.forceForTest(.provider_usage, provider_usage_on);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(home);

        var store = try session_adapter.Store.open(alloc, home);
        defer store.deinit(alloc);
        var state = try initTestAcpState(alloc, workspace, .auto);
        defer state.deinit();
        const Silent = struct {
            fn write(_: ?*anyopaque, _: []const u8) !void {}
        };
        state.writer = jsonrpc.Writer.initCallback(null, Silent.write);

        var gateway: Gateway = .{ .stopped_receipt = stopped_receipt };
        state.cfg.provider_set.gateway.agent_stream = .{
            .context = &gateway,
            .stream_fn = Gateway.stream,
            .trace_name = "test-gateway",
        };

        const session = &state.active_session.?;
        session.sink = .{ .v2 = try session_adapter.Session.create(alloc, &store, workspace, .acp, .{
            .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        }) };

        const calls = [_]types.ToolCall{.{ .id = "read-1", .name = "read_file", .arguments_json = "{\"path\":\"notes.md\"}" }};
        const results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("read-1"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("notes"),
            .output_handle = @constCast("tool-results/read-1.txt"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        }};
        const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
        const turns = [_]types.HistoryTurn{
            .{ .assistant = .{
                .user = .{ .text = @constCast("exact user request") },
                .assistant = @constCast("exact completed response\n" ++ text_utils.repeat("evidence ", 1_000)),
                .execution = .{ .tool_steps = @constCast(&steps) },
            } },
            .{ .assistant = .{
                .user = .{ .text = @constCast("second user request") },
                .assistant = @constCast("second response"),
            } },
        };
        for (turns) |turn| {
            try session.session_rt.appendHistoryEntry(alloc, turn);
            try session.sink.v2.commitTurn(turn, types.ConversationLanguage.default());
        }

        const prompt_input: ParsedPromptInput = .{ .text = @constCast("/compact") };
        var usage_total: types.Usage = .{};
        const outcome = try handleManualCompact(&state, alloc, session, "normal", .auto, &prompt_input, &usage_total);
        try std.testing.expect(outcome == .stop_reason);
        try std.testing.expectEqual(acp_types.StopReason.cancelled, outcome.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_count);
        // Stopped receipts must never alter ACP prompt usage_total.
        try std.testing.expectEqual(types.Usage{}, usage_total);

        const v2 = session.sink.v2;
        const raw = (try v2.handle.state(arena)).usage;
        if (provider_usage_on) {
            const saved = try session_usage.decode(arena, raw orelse return error.TestExpectedUsage);
            try std.testing.expect(saved == .ledger);
            const ledger = &saved.ledger;
            try std.testing.expectEqual(@as(usize, 1), ledger.rows().len);
            try std.testing.expectEqualStrings("gateway", ledger.rows()[0].provider());
            try std.testing.expectEqual(@as(?session_usage.Billing, .metered), ledger.rows()[0].billing);
            try std.testing.expectEqual(@as(u32, 1), ledger.total(0).requests);
            try std.testing.expectEqual(debit, ledger.total(0).usd.?);
            try std.testing.expectEqual(@as(usize, 1), ledger.openRequests().len);
            try std.testing.expectEqualStrings("gen_acp_compact_stop", ledger.openRequests()[0].requestId());
        } else {
            try std.testing.expect(raw == null);
            try std.testing.expect(v2.usage == null);
        }
    }
}

fn formatFakeMcpParams(
    alloc: Allocator,
    session_id: ?[]const u8,
    server_path: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    if (session_id) |sid| {
        try out.writer.writeAll("\"sessionId\":");
        try jsonrpc.writeJsonStr(sid, &out.writer);
        try out.writer.writeByte(',');
    }
    try out.writer.writeAll("\"mcpServers\":[");
    if (server_path) |path| {
        try out.writer.writeAll("{\"name\":\"fake\",\"command\":");
        try jsonrpc.writeJsonStr(path, &out.writer);
        try out.writer.writeAll(",\"args\":[],\"env\":[],\"_meta\":{\"fx\":{\"shared\":false}}}");
    }
    try out.writer.writeAll("]}");
    return try alloc.dupe(u8, out.written());
}

test "ACP same-session reload keeps an opened bridge MCP capability usable" {
    if (comptime host_target.is_wasm or !mcp_call_bridge.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("FX_AUTO_UPGRADE", "0");
    try env.put("FX_SOUND", "0");
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-bridge-reload.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try sessions.initAcpSessionTestState(alloc, workspace_path, capture);
    defer state.deinit();
    state.initialized = true;
    state.cfg.allow_acp_mcp = true;
    state.cfg.allow_native_tools = true;
    state.sessions_v2 = try session_adapter.Store.open(alloc, home_path);

    const new_params = try formatFakeMcpParams(alloc, null, fixture.server);
    defer alloc.free(new_params);
    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = new_params,
    };
    try sessions.handleNewSession(&state, alloc, &new_msg);
    const session_id = try alloc.dupe(u8, state.active_session.?.session_id);
    defer alloc.free(session_id);
    try std.testing.expect(state.active_session.?.mcp_host != null);
    try std.testing.expect(state.subagent_host == null or state.subagent_host.?.quiet());

    const reloads = [_]struct {
        method: []const u8,
        handler: *const fn (*server.ServerState, Allocator, *jsonrpc.Message) anyerror!void,
    }{
        .{ .method = "session/load", .handler = sessions.handleLoadSession },
        .{ .method = "session/resume", .handler = sessions.handleResumeSession },
    };
    for (reloads, 0..) |reload, idx| {
        state.active_session.?.permission_mode = .yolo;
        const agent = mcpCallAgent(&state);
        var req_arena = std.heap.ArenaAllocator.init(alloc);
        defer req_arena.deinit();
        const cap = try openMcpCall(@ptrCast(&state), req_arena.allocator(), .{ .agent_id = agent.id });

        const reload_params = try formatFakeMcpParams(alloc, session_id, fixture.server);
        defer alloc.free(reload_params);
        var reload_msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(idx + 2) },
            .method = reload.method,
            .params_raw = reload_params,
        };
        try reload.handler(&state, alloc, &reload_msg);
        try std.testing.expect(mcp_host.retiredGoneWithin(30_000));

        var cancel = std.atomic.Value(bool).init(false);
        const listed = try cap.lookup(req_arena.allocator(), .{ .list = "fake" }, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, listed.status);
        try std.testing.expect(std.mem.find(u8, listed.bytes, "echo") != null);
        const auth = try cap.authorize(req_arena.allocator(), "req-reload", "mcp_fake_echo", "{}");
        try std.testing.expect(auth == .allow);
        const called = try cap.call(req_arena.allocator(), "req-reload", "mcp_fake_echo", "{}", auth.allow, &cancel);
        try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, called.status);
    }
}

test "ACP randomized bridge capability and same-session reload sequence stays usable" {
    if (comptime host_target.is_wasm or !mcp_call_bridge.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fixture: fake_server.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home_path);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("FX_AUTO_UPGRADE", "0");
    try env.put("FX_SOUND", "0");
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-bridge-reload-seq.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try sessions.initAcpSessionTestState(alloc, workspace_path, capture);
    defer state.deinit();
    state.initialized = true;
    state.cfg.allow_acp_mcp = true;
    state.cfg.allow_native_tools = true;
    state.sessions_v2 = try session_adapter.Store.open(alloc, home_path);

    const new_params = try formatFakeMcpParams(alloc, null, fixture.server);
    defer alloc.free(new_params);
    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = new_params,
    };
    try sessions.handleNewSession(&state, alloc, &new_msg);
    const session_id = try alloc.dupe(u8, state.active_session.?.session_id);
    defer alloc.free(session_id);

    const Slot = struct {
        arena: std.heap.ArenaAllocator,
        cap: mcp_call_capability.Capability,
    };
    var slots: [4]?Slot = .{ null, null, null, null };
    defer for (&slots) |*slot| {
        if (slot.*) |*owned| {
            owned.arena.deinit();
            slot.* = null;
        }
    };

    var prng = std.Random.DefaultPrng.init(0x2026_9b4d_17e3_8a51);
    const rng = prng.random();
    var next_id: i64 = 2;

    for (0..24) |_| {
        const op = rng.uintLessThan(u8, 5);
        switch (op) {
            0, 1 => {
                // Open a bridge capability into a chosen slot while the server is configured.
                const idx = rng.uintLessThan(usize, slots.len);
                if (slots[idx]) |*owned| {
                    owned.arena.deinit();
                    slots[idx] = null;
                }
                state.active_session.?.permission_mode = .yolo;
                const agent = mcpCallAgent(&state);
                var req_arena = std.heap.ArenaAllocator.init(alloc);
                errdefer req_arena.deinit();
                const cap = try openMcpCall(@ptrCast(&state), req_arena.allocator(), .{ .agent_id = agent.id });
                slots[idx] = .{ .arena = req_arena, .cap = cap };
            },
            2 => {
                // Same-session load or resume with the same server configuration.
                const use_resume = rng.boolean();
                const params = try formatFakeMcpParams(alloc, session_id, fixture.server);
                defer alloc.free(params);
                var msg = jsonrpc.Message{
                    .id = .{ .integer = next_id },
                    .method = if (use_resume) "session/resume" else "session/load",
                    .params_raw = params,
                };
                next_id += 1;
                if (use_resume) {
                    try sessions.handleResumeSession(&state, alloc, &msg);
                } else {
                    try sessions.handleLoadSession(&state, alloc, &msg);
                }
                try std.testing.expect(mcp_host.retiredGoneWithin(30_000));
            },
            3 => {
                // Exercise a live opened capability with a read-only lookup.
                const idx = rng.uintLessThan(usize, slots.len);
                if (slots[idx]) |*owned| {
                    var cancel = std.atomic.Value(bool).init(false);
                    const lookup: mcp_call_capability.Lookup = switch (rng.uintLessThan(u8, 3)) {
                        0 => .{ .list = "fake" },
                        1 => .{ .search = "echo" },
                        else => .{ .help = "mcp_fake_echo" },
                    };
                    const outcome = try owned.cap.lookup(owned.arena.allocator(), lookup, &cancel);
                    try std.testing.expectEqual(mcp_call_capability.CallStatus.ok, outcome.status);
                    try std.testing.expect(std.mem.find(u8, outcome.bytes, "echo") != null);
                }
            },
            else => {
                // Release a capability slot.
                const idx = rng.uintLessThan(usize, slots.len);
                if (slots[idx]) |*owned| {
                    owned.arena.deinit();
                    slots[idx] = null;
                }
            },
        }
    }
}

test "leftTurn journal drops hold session_write_mutex across endCancelledResume, resume, and abandon" {
    const alloc = std.testing.allocator;
    const LockProbe = struct {
        child: Allocator,
        mutex: *std.Io.Mutex,
        armed: std.atomic.Value(bool) = .init(false),
        frees_checked: std.atomic.Value(usize) = .init(0),
        unlocked_frees: std.atomic.Value(usize) = .init(0),

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable: Allocator.VTable = .{
            .alloc = allocFn,
            .resize = resizeFn,
            .remap = remapFn,
            .free = freeFn,
        };

        fn allocFn(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.armed.load(.acquire)) {
                _ = self.frees_checked.fetchAdd(1, .acq_rel);
                if (self.mutex.tryLock()) {
                    self.mutex.unlock(io_mod.getIo());
                    _ = self.unlocked_frees.fetchAdd(1, .acq_rel);
                }
            }
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };
    const CancellingWire = struct {
        session: *server.ActiveSessionState,

        fn append(_: *anyopaque, _: Allocator, _: []const u8) anyerror!void {}
        fn flush(raw: *anyopaque, _: Allocator, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.session.cancel_flag.store(true, .seq_cst);
            self.session.turn_cancel.store(true, .seq_cst);
            return error.Cancelled;
        }
    };
    const makeCheckpoint = struct {
        fn build(a: Allocator) !session_codec.RecoveryCheckpoint {
            return .{
                .turn_id = 1,
                .user = .{ .text = try a.dupe(u8, "left prompt") },
                .assistant_source = try a.dupe(u8, "partial reply"),
                .cause = .network_interrupted,
                .action = .retrying_request,
                .authority = .{ .provider = .gateway, .model = try a.dupe(u8, "fake/model") },
                .requested_fast_mode = false,
                .fast_mode = false,
                .max_provider_attempts = 3,
                .consumed_provider_attempts = 0,
                .outstanding_reservation = true,
            };
        }
    }.build;

    AcpContextRegistryFixture.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var state = try initTestAcpState(alloc, workspace, .ask);
    defer state.deinit();
    state.cfg.minimal_kernel = true;
    state.cfg.allow_acp_mcp = false;
    state.cfg.allow_native_tools = false;
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.provider_set.gateway.model_catalog = null;
    state.cfg.home_override = workspace;
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    const session = &state.active_session.?;
    session.steering.open(alloc);
    var wire_ctx = CancellingWire{ .session = session };
    var probe = LockProbe{ .child = alloc, .mutex = &session.session_write_mutex };
    try session.sink.openJournalForTest(probe.allocator(), session.session_id, .{
        .context = &wire_ctx,
        .append_fn = CancellingWire.append,
        .flush_fn = CancellingWire.flush,
    }, false);
    defer {
        probe.armed.store(false, .release);
        session.sink.close();
        session.sink = .none;
    }

    // 1. endCancelledResume drops pending_resume while holding session_write_mutex.
    var cp1 = try makeCheckpoint(alloc);
    defer cp1.deinit(alloc);
    session.sink.openProgressForTest();
    try session.sink.turnYielded(cp1);
    probe.armed.store(true, .release);
    try endCancelledResume(alloc, alloc, session);
    probe.armed.store(false, .release);
    try std.testing.expect(probe.frees_checked.load(.acquire) > 0);
    try std.testing.expectEqual(@as(usize, 0), probe.unlocked_frees.load(.acquire));

    // 2. handlePromptWithInputId (cancelled resume path) drops pending_resume under lock.
    probe.frees_checked.store(0, .release);
    probe.unlocked_frees.store(0, .release);
    var cp2 = try makeCheckpoint(alloc);
    defer cp2.deinit(alloc);
    session.sink.openProgressForTest();
    try session.sink.turnYielded(cp2);
    server.markCancelling(session);
    var usage: types.Usage = .{};
    var msg_resume = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/prompt",
        .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true}}}",
    };
    probe.armed.store(true, .release);
    const resume_outcome = try handlePromptWithInputId(&state, alloc, &msg_resume, "code", .ask, &usage, null, .turn, null);
    probe.armed.store(false, .release);
    try std.testing.expectEqual(TerminalOutcome{ .stop_reason = .cancelled }, resume_outcome);
    try std.testing.expect(probe.frees_checked.load(.acquire) > 0);
    try std.testing.expectEqual(@as(usize, 0), probe.unlocked_frees.load(.acquire));

    // 3. handlePromptWithInputId (resumed path whose flush returns Cancelled) drops pending_resume under lock.
    probe.frees_checked.store(0, .release);
    probe.unlocked_frees.store(0, .release);
    session.cancel_flag.store(false, .seq_cst);
    session.turn_cancel.store(false, .seq_cst);
    var cp3 = try makeCheckpoint(alloc);
    defer cp3.deinit(alloc);
    session.sink.openProgressForTest();
    try session.sink.turnYielded(cp3);
    probe.armed.store(true, .release);
    const flush_cancelled_outcome = try handlePromptWithInputId(&state, alloc, &msg_resume, "code", .ask, &usage, null, .turn, null);
    probe.armed.store(false, .release);
    try std.testing.expectEqual(TerminalOutcome{ .stop_reason = .cancelled }, flush_cancelled_outcome);
    try std.testing.expect(probe.frees_checked.load(.acquire) > 0);
    try std.testing.expectEqual(@as(usize, 0), probe.unlocked_frees.load(.acquire));

    // 4. handlePromptWithInputId (new prompt abandoning leftTurn) drops pending_resume under lock.
    probe.frees_checked.store(0, .release);
    probe.unlocked_frees.store(0, .release);
    session.cancel_flag.store(true, .seq_cst);
    session.turn_cancel.store(true, .seq_cst);
    var cp4 = try makeCheckpoint(alloc);
    defer cp4.deinit(alloc);
    session.sink.openProgressForTest();
    try session.sink.turnYielded(cp4);
    var msg_abandon = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/prompt",
        .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"new prompt\"}]}",
    };
    probe.armed.store(true, .release);
    const abandon_outcome = try handlePromptWithInputId(&state, alloc, &msg_abandon, "code", .ask, &usage, null, .turn, null);
    probe.armed.store(false, .release);
    try std.testing.expectEqual(TerminalOutcome{ .stop_reason = .cancelled }, abandon_outcome);
    try std.testing.expect(probe.frees_checked.load(.acquire) > 0);
    try std.testing.expectEqual(@as(usize, 0), probe.unlocked_frees.load(.acquire));
}

test "leftTurnEnded and dropLeftTurn wait on session_write_mutex and never deadlock with concurrent cancel or snapshot" {
    const alloc = std.testing.allocator;
    const Wire = struct {
        session: *server.ActiveSessionState,
        fn append(_: *anyopaque, _: Allocator, _: []const u8) anyerror!void {}
        fn flush(raw: *anyopaque, _: Allocator, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.session.cancel_flag.store(true, .seq_cst);
            self.session.turn_cancel.store(true, .seq_cst);
            return error.Cancelled;
        }
    };
    const makeCheckpoint = struct {
        fn build(a: Allocator) !session_codec.RecoveryCheckpoint {
            return .{
                .turn_id = 1,
                .user = .{ .text = try a.dupe(u8, "left prompt") },
                .assistant_source = try a.dupe(u8, "partial reply"),
                .cause = .network_interrupted,
                .action = .retrying_request,
                .authority = .{ .provider = .gateway, .model = try a.dupe(u8, "fake/model") },
                .requested_fast_mode = false,
                .fast_mode = false,
                .max_provider_attempts = 3,
                .consumed_provider_attempts = 0,
                .outstanding_reservation = true,
            };
        }
    }.build;

    AcpContextRegistryFixture.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var state = try initTestAcpState(alloc, workspace, .ask);
    defer state.deinit();
    state.cfg.minimal_kernel = true;
    state.cfg.allow_acp_mcp = false;
    state.cfg.allow_native_tools = false;
    state.cfg.auth_mode = .host_managed;
    state.credential_source = .host_managed;
    state.cfg.provider_set.gateway.model_catalog = null;
    state.cfg.home_override = workspace;
    state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
    const session = &state.active_session.?;
    session.steering.open(alloc);
    var wire = Wire{ .session = session };
    try session.sink.openJournalForTest(alloc, session.session_id, .{
        .context = &wire,
        .append_fn = Wire.append,
        .flush_fn = Wire.flush,
    }, false);
    defer {
        session.sink.close();
        session.sink = .none;
    }

    // Holding session_write_mutex blocks leftTurnEnded until released, so it
    // observes cancel_marked written while the lock was held.
    var cp = try makeCheckpoint(alloc);
    defer cp.deinit(alloc);
    session.sink.openProgressForTest();
    try session.sink.turnYielded(cp);

    const Reader = struct {
        session: *server.ActiveSessionState,
        entered: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        saw_cancelled: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.entered.store(true, .release);
            const found = leftTurnEnded(self.session);
            self.saw_cancelled.store(found != null and found.?.interrupted.terminal_reason == .cancelled, .release);
            self.done.store(true, .release);
        }
    };
    const io = io_mod.getIo();
    session.session_write_mutex.lockUncancelable(io);
    var reader = Reader{ .session = session };
    const reader_thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    while (!reader.entered.load(.acquire)) std.atomic.spinLoopHint();
    for (0..256) |_| {
        std.atomic.spinLoopHint();
        try std.testing.expect(!reader.done.load(.acquire));
    }
    try session.sink.turnCancelling();
    session.session_write_mutex.unlock(io);
    reader_thread.join();
    try std.testing.expect(reader.saw_cancelled.load(.acquire));

    // Holding session_write_mutex also blocks dropLeftTurn until released.
    const Dropper = struct {
        session: *server.ActiveSessionState,
        entered: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.entered.store(true, .release);
            dropLeftTurn(self.session);
            self.done.store(true, .release);
        }
    };
    session.session_write_mutex.lockUncancelable(io);
    var dropper = Dropper{ .session = session };
    const dropper_thread = try std.Thread.spawn(.{}, Dropper.run, .{&dropper});
    while (!dropper.entered.load(.acquire)) std.atomic.spinLoopHint();
    for (0..256) |_| {
        std.atomic.spinLoopHint();
        try std.testing.expect(!dropper.done.load(.acquire));
        try std.testing.expect(session.sink.leftTurn() != null);
    }
    session.session_write_mutex.unlock(io);
    dropper_thread.join();
    try std.testing.expect(session.sink.leftTurn() == null);

    // Concurrent markCancelling + locked snapshot racing with handlePromptWithInputId
    // across 64 seeded iterations (both resume and abandon) finishes without deadlock.
    var prng = std.Random.DefaultPrng.init(0x5eed_1e47);
    const rng = prng.random();
    const Racer = struct {
        session: *server.ActiveSessionState,
        alloc: Allocator,
        go: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            var scratch = std.heap.ArenaAllocator.init(self.alloc);
            defer scratch.deinit();
            while (!self.stop.load(.acquire)) {
                server.markCancelling(self.session);
                self.session.session_write_mutex.lockUncancelable(io_mod.getIo());
                _ = self.session.sink.snapshot(scratch.allocator(), &self.session.session_rt, .{}) catch {
                    self.failed.store(true, .release);
                };
                self.session.session_write_mutex.unlock(io_mod.getIo());
                _ = scratch.reset(.retain_capacity);
                std.atomic.spinLoopHint();
            }
        }
    };
    for (0..64) |iter| {
        var iter_state = try initTestAcpState(alloc, workspace, .ask);
        defer iter_state.deinit();
        iter_state.cfg.minimal_kernel = true;
        iter_state.cfg.allow_acp_mcp = false;
        iter_state.cfg.allow_native_tools = false;
        iter_state.cfg.auth_mode = .host_managed;
        iter_state.credential_source = .host_managed;
        iter_state.cfg.provider_set.gateway.model_catalog = null;
        iter_state.cfg.home_override = workspace;
        iter_state.writer = jsonrpc.Writer.initCallback(null, discardFrameForTest);
        const iter_session = &iter_state.active_session.?;
        iter_session.steering.open(alloc);
        var iter_wire = Wire{ .session = iter_session };
        try iter_session.sink.openJournalForTest(alloc, iter_session.session_id, .{
            .context = &iter_wire,
            .append_fn = Wire.append,
            .flush_fn = Wire.flush,
        }, false);
        defer {
            iter_session.sink.close();
            iter_session.sink = .none;
        }
        var iter_cp = try makeCheckpoint(alloc);
        defer iter_cp.deinit(alloc);
        iter_session.sink.openProgressForTest();
        try iter_session.sink.turnYielded(iter_cp);
        const is_resume = rng.boolean();
        if (rng.boolean()) {
            iter_session.cancel_flag.store(true, .seq_cst);
            iter_session.turn_cancel.store(true, .seq_cst);
        } else if (!is_resume) {
            iter_session.cancel_flag.store(true, .seq_cst);
            iter_session.turn_cancel.store(true, .seq_cst);
        }
        var racer = Racer{ .session = iter_session, .alloc = alloc };
        const thread = try std.Thread.spawn(.{}, Racer.run, .{&racer});
        racer.go.store(true, .release);
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(iter + 1) },
            .method = "session/prompt",
            .params_raw = if (is_resume)
                "{\"sessionId\":\"session_1\",\"prompt\":[],\"_meta\":{\"fx\":{\"continueRecovery\":true}}}"
            else
                "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"abandon\"}]}",
        };
        var usage: types.Usage = .{};
        const outcome = try handlePromptWithInputId(&iter_state, alloc, &msg, "code", .ask, &usage, null, .turn, null);
        racer.stop.store(true, .release);
        thread.join();
        try std.testing.expect(!racer.failed.load(.acquire));
        try std.testing.expectEqual(TerminalOutcome{ .stop_reason = .cancelled }, outcome);
    }
}
