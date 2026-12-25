const std = @import("std");
const testing_allocator = @import("testing_allocator.zig");
const text_utils = @import("text_utils.zig");
const durable_model = @import("durable_model.zig");
const provider_order = @import("provider_order.zig");
const agent_steps = @import("../config/agent_steps.zig");
const auto_compact_percent = @import("../config/auto_compact_percent.zig");
const recovery = @import("../recovery/recovery.zig");
const quiet_notice = @import("../execution/quiet_notice.zig");
const session_usage = @import("../session_usage/session_usage.zig");
const json_decode = @import("json_decode.zig");
const json_depth = @import("json_depth.zig");
const tls_roots = @import("tls_roots.zig");

pub const Layout = struct {
    rows: u16,
    cols: u16,
    content_bottom: u16,
    divider_top_row: u16,
    input_row: u16,
    divider_bottom_row: u16,
    hint_row: u16,
};

pub const Metrics = struct {
    ansi_bytes: usize = 0,
    full_redraws: usize = 0,
    debounced_resizes: usize = 0,
    /// Footer rows the screen wrote: every footer row of a full repaint, and each one a frame changed.
    footer_line_updates: usize = 0,
    /// Pieces of replies the screen got in this process: text, tables, code blocks, and rules.
    stream_chunks: usize = 0,
};

pub const NoticeTone = enum {
    information,
    success,
    warning,
    @"error",
    cancelled,
    // Renders in the neutral body color so the line reads like a normal response.
    neutral,
};

pub const NoticeVisibility = enum {
    compact_and_full,
    full_only,
};

pub const SemanticNotice = struct {
    topic: []const u8,
    tone: NoticeTone,
    body: []const u8,
    visibility: NoticeVisibility = .compact_and_full,
    /// An optional dim line under the body, indented like a wrapped body row
    /// and without its own glyph.
    detail: []const u8 = "",
    /// Where the detail row shows; `.full_only` keeps it to the full transcript.
    detail_visibility: NoticeVisibility = .compact_and_full,
    /// When what the notice reports happened, in Unix milliseconds, for a
    /// notice that shows after it, such as a model call's line, which waits
    /// until fx knows what came of the call. Null for now.
    at_ms: ?i64 = null,
    /// Whether the notice tells of the turn the person stopped with Esc,
    /// after fx wrote that turn's `Cancelled` line, as the line of a call
    /// that settled as the turn stopped does. A notice that shows only in
    /// the full transcript goes just above that line, where a resume shows
    /// it; any other one, such as a later command's, goes after it.
    of_stopped_turn: bool = false,
    /// Whether AI Gateway refused the request with a 403 whose JSON error
    /// message says the team has no active Token Pass. Only the code that
    /// reads AI Gateway's reply sets it; the Token Pass check reads this and
    /// never the body, which can quote any text, such as a profile's.
    gateway_no_active_token_pass: bool = false,
};

/// Status glyph leading every semantic notice, keyed by tone. Tool activity owns "●",
/// so notices use other marks. A neutral notice leads with "»", a quiet mark
/// that no other part of the screen uses, and a warning with "!". The renderer
/// draws every glyph bold.
pub fn noticeGlyph(tone: NoticeTone) []const u8 {
    return switch (tone) {
        .information => "i",
        .success => "✓",
        .warning => "!",
        .@"error" => "✗",
        .cancelled => "⊘",
        .neutral => "»",
    };
}

/// Returns a duplicate with owned topic, body, and detail bytes. The caller frees it
/// with `freeSemanticNotice` using the same allocator.
pub fn dupeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) std.mem.Allocator.Error!SemanticNotice {
    const topic = try alloc.dupe(u8, notice.topic);
    errdefer alloc.free(topic);
    const body = try alloc.dupe(u8, notice.body);
    errdefer alloc.free(body);
    return .{
        .topic = topic,
        .tone = notice.tone,
        .body = body,
        .visibility = notice.visibility,
        .detail = try alloc.dupe(u8, notice.detail),
        .detail_visibility = notice.detail_visibility,
        .at_ms = notice.at_ms,
        .of_stopped_turn = notice.of_stopped_turn,
        .gateway_no_active_token_pass = notice.gateway_no_active_token_pass,
    };
}

pub fn freeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) void {
    alloc.free(notice.topic);
    alloc.free(notice.body);
    alloc.free(notice.detail);
}

/// Converts legacy context-notice text into a semantic notice body while
/// preserving line structure. The caller owns the returned bytes.
pub fn renderContextNoticeBody(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();

    var lines = std.mem.splitScalar(u8, text, '\n');
    var needs_separator = false;
    while (lines.next()) |line| {
        if (needs_separator) try body.writer.writeByte('\n');
        needs_separator = true;
        if (std.mem.eql(u8, line, "[context]")) continue;
        const legacy_prefix = "[context] ";
        try body.writer.writeAll(if (std.mem.startsWith(u8, line, legacy_prefix)) line[legacy_prefix.len..] else line);
    }
    return body.toOwnedSlice();
}

test "context notice body drops legacy markers from every line" {
    const body = try renderContextNoticeBody(
        std.testing.allocator,
        "[context] first\n[context] second\nalready semantic\n[context]\n",
    );
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("first\nsecond\nalready semantic\n\n", body);
}

pub const CredentialSource = enum {
    vercel_oidc_token,
    ai_gateway_api_key,
    fx_login,
    stored_key,
    chatgpt_subscription,
    grok_subscription,
    gemini_api_key,
    google_subscription,
    host_managed,
    configured,
};

/// The billing mode a request's credential implies, or null when fx cannot
/// tell, as for a custom connection or a host's own credential.
pub fn billingOf(source: ?CredentialSource) ?session_usage.Billing {
    const known = source orelse return null;
    return switch (known) {
        .chatgpt_subscription, .grok_subscription, .google_subscription => .subscription,
        .vercel_oidc_token, .ai_gateway_api_key, .fx_login, .stored_key, .gemini_api_key => .metered,
        .host_managed, .configured => null,
    };
}

test "a credential names its billing mode only when fx can tell" {
    try std.testing.expectEqual(@as(?session_usage.Billing, .subscription), billingOf(.chatgpt_subscription));
    try std.testing.expectEqual(@as(?session_usage.Billing, .subscription), billingOf(.google_subscription));
    try std.testing.expectEqual(@as(?session_usage.Billing, .metered), billingOf(.gemini_api_key));
    try std.testing.expectEqual(@as(?session_usage.Billing, .metered), billingOf(.fx_login));
    try std.testing.expectEqual(@as(?session_usage.Billing, null), billingOf(.configured));
    try std.testing.expectEqual(@as(?session_usage.Billing, null), billingOf(.host_managed));
    try std.testing.expectEqual(@as(?session_usage.Billing, null), billingOf(null));
}

test "the session usage record's limits follow the providers and the call record" {
    const model_provider = @import("../config/model_provider.zig");
    const configured_provider = @import("../config/configured_provider.zig");
    const built_in = @typeInfo(model_provider.ProviderId).@"union".field_names.len - 1;
    const billing_modes = @typeInfo(session_usage.Billing).@"enum".field_names.len;
    try std.testing.expectEqual(built_in * (billing_modes + 1) + configured_provider.max_providers, session_usage.max_rows);
    try std.testing.expectEqual(configured_provider.max_id_bytes, session_usage.max_provider_bytes);
    try std.testing.expectEqual(model_call_text_max_bytes, session_usage.max_request_id_bytes);
}

const DirectCredentialLease = struct {
    secret_bytes: []const u8 = "",
    source: ?CredentialSource = null,
    account_id: ?[]const u8 = null,
    tenant_context: ?[]const u8 = null,
};

/// Borrowed authorization for one provider request. Host-managed requests
/// cannot carry credential or account bytes into the embedded runtime.
pub const CredentialLease = union(enum) {
    direct: DirectCredentialLease,
    host_managed,

    pub fn secret(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| if (direct.secret_bytes.len > 0) direct.secret_bytes else null,
            .host_managed => null,
        };
    }

    pub fn credentialSource(self: CredentialLease) ?CredentialSource {
        return switch (self) {
            .direct => |direct| direct.source,
            .host_managed => .host_managed,
        };
    }

    pub fn accountId(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| direct.account_id,
            .host_managed => null,
        };
    }

    pub fn tenant(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| direct.tenant_context,
            .host_managed => null,
        };
    }
};

test "host-managed credential lease carries no local authority bytes" {
    const lease: CredentialLease = .host_managed;
    try std.testing.expect(lease.secret() == null);
    try std.testing.expect(lease.accountId() == null);
    try std.testing.expect(lease.tenant() == null);
    try std.testing.expectEqual(CredentialSource.host_managed, lease.credentialSource().?);
}

test "empty direct credential lease preserves absent authority" {
    const lease = CredentialLease{ .direct = .{} };
    try std.testing.expect(lease.secret() == null);
    try std.testing.expect(lease.credentialSource() == null);
}

pub fn parseCredentialSource(text: []const u8) ?CredentialSource {
    const source = parseRuntimeCredentialSource(text) orelse return null;
    return if (source == .host_managed or source == .configured) null else source;
}

pub fn parseRuntimeCredentialSource(text: []const u8) ?CredentialSource {
    return std.meta.stringToEnum(CredentialSource, text);
}

test "credential source round trips through its persisted name" {
    for (std.meta.tags(CredentialSource)) |source| {
        if (source == .host_managed or source == .configured) continue;
        try std.testing.expectEqual(source, parseCredentialSource(@tagName(source)).?);
    }
    try std.testing.expect(parseCredentialSource("keychain") == null);
}

test "host-managed authority is runtime-only and cannot be persisted" {
    try std.testing.expect(parseCredentialSource("host_managed") == null);
    try std.testing.expectEqual(
        CredentialSource.host_managed,
        parseRuntimeCredentialSource("host_managed").?,
    );
}

pub const TurnPresentationOutcome = enum {
    completed,
    interrupted,
    failed,
    paused,
};

pub const TurnFinished = struct {
    turn_id: u64,
    outcome: TurnPresentationOutcome,
    /// How the turn's last model reply ended, when one did. A subagent's
    /// parent reads it to say why a failed turn failed.
    disposition: ?ProviderCompletionDisposition = null,
    /// The provider's own words for the error that ended a failed turn, such
    /// as `cyber_policy: This content was flagged...`, masked and cut as a
    /// status line shows them. Null when no provider error ended it.
    failure: ?ModelFailureDiagnostic = null,
    /// True when a completed turn recovered from at least one automatic retry.
    recovered_from_retry: bool = false,
};

/// Why a turn failed when its reply was cut off at the output limit, in the
/// failure a subagent's parent sees in place of `agent_turn_failed`.
const output_limit_failure = "output_limit: the reply was cut off at its output-token limit";

/// The failure a turn that ended this way reports, when its own reason says
/// more than that it failed: the provider's error first, then a reply cut
/// off at the output limit.
pub fn turnFailureFor(finished: TurnFinished) ?ModelFailureDiagnostic {
    if (finished.outcome != .failed) return null;
    if (finished.failure) |failure| return failure;
    const disposition = finished.disposition orelse return null;
    return switch (disposition) {
        .length_limited => ModelFailureDiagnostic.init(output_limit_failure),
        else => null,
    };
}

test "a turn that a cut reply failed reports the output limit" {
    try std.testing.expectEqualStrings(
        "output_limit: the reply was cut off at its output-token limit",
        turnFailureFor(.{ .turn_id = 1, .outcome = .failed, .disposition = .length_limited }).?.view(),
    );
    try std.testing.expect(turnFailureFor(.{ .turn_id = 1, .outcome = .completed, .disposition = .length_limited }) == null);
    try std.testing.expect(turnFailureFor(.{ .turn_id = 1, .outcome = .failed }) == null);
    try std.testing.expect(turnFailureFor(.{ .turn_id = 1, .outcome = .failed, .disposition = .completed }) == null);
}

test "a turn a provider error ended reports the provider's words before any other reason" {
    const refusal = ModelFailureDiagnostic.init("cyber_policy: This content was flagged for possible cybersecurity risk.");
    try std.testing.expectEqualStrings(
        refusal.view(),
        turnFailureFor(.{ .turn_id = 1, .outcome = .failed, .disposition = .length_limited, .failure = refusal }).?.view(),
    );
    // Only a failed turn reports one.
    try std.testing.expect(turnFailureFor(.{ .turn_id = 1, .outcome = .interrupted, .failure = refusal }) == null);
}

pub const ToolLifecycleId = struct {
    turn_id: u64,
    /// Model step within the turn (0 when unset or replayed from a saved
    /// session). Keeps a same-turn repeated tool call separate from an earlier
    /// step's completed row while preserving the canonical `call_id`.
    /// In-memory only; saved sessions never write it (R3.5).
    step_id: u64 = 0,
    call_id: []const u8,

    pub fn eql(self: ToolLifecycleId, other: ToolLifecycleId) bool {
        return self.turn_id == other.turn_id and
            self.step_id == other.step_id and
            std.mem.eql(u8, self.call_id, other.call_id);
    }

    pub fn hash(self: ToolLifecycleId) u64 {
        var hasher = std.hash.Wyhash.init(self.turn_id);
        hasher.update(std.mem.asBytes(&self.step_id));
        hasher.update(self.call_id);
        return hasher.final();
    }
};

pub const ToolPresentationGroupId = struct {
    turn_id: u64,
    anchor_step_id: u64,
};

pub const ToolOutcomeKind = enum {
    completed,
    denied,
    cancelled,
    failed,
    deferred,
};

pub const ToolOutcome = struct {
    kind: ToolOutcomeKind,
    summary: []const u8,
};

/// The MCP server a call's tool is on, by its configured name, and the tool's
/// own name on it, before fx gives it an alias such as `mcp_slack_read`.
pub const McpToolName = struct {
    server: []const u8,
    tool: []const u8,
};

/// The two names an MCP tool's rules and hooks match, and its exact
/// identity, which its session grants match
/// (`src/core/permissions/permissions.zig` `mcpRuleDecision`). A rule or a
/// hook that denies or asks applies when it matches either name. One that
/// allows applies when it matches the alias, which names only this tool, or
/// the permission name when `unique` says no other tool could have it.
pub const McpPermission = struct {
    /// `mcp_<server>_<tool>` from the tool's identity
    /// (`src/core/mcp/tool_names.zig` `permissionNameOf`), never cut or hashed.
    name: []const u8,
    /// The name the model calls the tool by; empty when the host has no
    /// catalog, and then `name` is the call's own name.
    alias: []const u8 = "",
    /// `{server byte length}:{server}{tool}`; empty when the host does not
    /// know the server and tool.
    identity: []const u8 = "",
};

/// Where an admitted shell command runs: on this machine (`local`), in the
/// kept remote sandbox (`remote`), or in a fresh isolated sandbox (`isolated`).
/// Live lifecycle events and in-memory transcript records carry it; saved
/// sessions never write it (R3.5).
pub const CommandPlacement = enum {
    local,
    remote,
    isolated,

    /// The runner phrase placed after the row verb (`"on remote"`, `"on isolated"`),
    /// or null for a local run whose text does not change.
    pub fn runnerPhrase(self: CommandPlacement) ?[]const u8 {
        return switch (self) {
            .local => null,
            .remote => "on remote",
            .isolated => "on isolated",
        };
    }
};

/// Position of a tool call within one model step so provisional rows for later
/// known calls keep exact model order when an earlier unknown call creates its
/// transcript entry only at authoritative start. In-memory only (R3.5).
pub const ToolStepOrder = struct {
    step_id: u64,
    ordinal: u32,
};

pub const ToolLifecycleEvent = union(enum) {
    provisional: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        tool_name: ?[]const u8,
        activity_kind: ToolActivityKind,
        /// The call's arguments once the provider has sent all of them, while
        /// the call waits to start; null while they still stream in.
        /// Borrowed for this push only.
        arguments_json: ?[]const u8 = null,
        /// The MCP tool the call runs, from the session's MCP catalog or its
        /// record of the tools it called (src/core/mcp/tool_call_identities.zig);
        /// null for any other call, or one neither knows. Borrowed for this
        /// push only. Only the transcript's compact rows read it.
        mcp_tool: ?McpToolName = null,
        /// What the call's arguments name so far, as its row names it: a
        /// path, a skill or tool, an agent, a URL, or a pattern; null until
        /// they name one. The transcript places the call's row by this and
        /// `toolbox_entry`, never by the words of its label, so a frame that
        /// paints before the label changes still has the call on its row
        /// (`tests/tla/tool_rows/ToolRows.tla` LinesNeverShrink). Borrowed for
        /// this push only.
        target: ?[]const u8 = null,
        /// What a toolbox open names, a skill, a tool, or an MCP server, once
        /// its target is whole and the catalog can tell; null for any other
        /// call.
        toolbox_entry: ?ToolboxEntryKind = null,
        /// True when the provider runs this call itself as it streams (e.g.
        /// provider web search), never when fx executes the tool locally.
        /// Only the transcript's compact rows read it.
        provider_executed: bool = false,
        /// Whether this provisional start keeps steering waiting until a tool boundary.
        blocks_steering: bool = true,
        /// Reserved step ordinal so later known provisional rows keep exact
        /// model order beside earlier non-provisional calls.
        step_order: ?ToolStepOrder = null,
        /// As `authoritative_started.cancelled_summary`, for a call that a
        /// cancel stops before it starts (`finishTrackedCancelled`).
        cancelled_summary: ?[]const u8 = null,
    },
    authoritative_started: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        reconciles_provisional_call_id: ?[]const u8,
        tool_name: []const u8,
        activity_kind: ToolActivityKind,
        /// The call's arguments with secrets masked
        /// (`execution_memory.redactToolArgumentsJson`): what a host sends
        /// or shows.
        arguments_json: ?[]const u8 = null,
        /// Whether the call's own arguments read as a JSON object. When they
        /// do not, `arguments_json` holds the `{}` the runtime stood in for
        /// them, which no host shows as the call's arguments.
        argument_integrity: ToolArgumentIntegrity = .valid,
        /// The call's own arguments when the masked copy differs from them,
        /// else null. Only the terminal's transcript reads it, and keeps it
        /// as the call's arguments, as its provisional row and a resumed
        /// session do, so its rows name the command core's status line
        /// names. Hosts never send it out of fx.
        own_arguments_json: ?[]const u8 = null,
        place_after_current_transcript: bool = false,
        /// The call's `ToolCall.resolved_display_target`, for hosts that
        /// title a call when it starts. Borrowed for this push only; copies
        /// omit it.
        resolved_display_target: ?[]const u8 = null,
        toolbox_entry: ?ToolboxEntryKind = null,
        mcp_server_hint: []const u8 = "",
        /// As `provisional.mcp_tool`.
        mcp_tool: ?McpToolName = null,
        /// Where an admitted shell command runs, when admission placed it.
        /// Live memory only; saved sessions never write it (R3.5).
        command_placement: ?CommandPlacement = null,
        /// As `provisional.step_order`.
        step_order: ?ToolStepOrder = null,
        /// The words the call's row reads if a cancel stops it, such as
        /// `Cancelled ./hold.sh`: the summary its cancelled end carries
        /// (`finishCancelledToolStatus`). The cancel key shows them at
        /// once, and nothing writes the row again. Borrowed for this push
        /// only.
        cancelled_summary: ?[]const u8 = null,
    },
    progress: struct {
        id: ToolLifecycleId,
        text: []const u8,
    },
    /// The status line of the command a shell call runs or follows (`fx
    /// session status`): the row shows `text` after its own line until the
    /// next one or the call's end, and empty clears it. The bridge cleaned
    /// the text. Transient: nothing saves it, and the model never reads it.
    command_status: struct {
        id: ToolLifecycleId,
        text: []const u8,
    },
    terminal: struct {
        id: ToolLifecycleId,
        outcome: ToolOutcome,
        result: ?[]const u8 = null,
        result_memory: ?ToolResultMemory = null,
        command_artifact_handle: ?[]const u8 = null,
        /// Whether the call, a shell check, found its session's command
        /// ended, which its status does not say when the command passed
        /// (`checkFoundCommandEnded` in
        /// src/core/agent/runtime/tool_presentation.zig). Only the
        /// transcript's compact rows read it.
        check_found_command_ended: bool = false,
        /// The file a read, edit, or write read or changed, as core resolved
        /// it with symlinks followed, the same for every way the call named
        /// the file: an edit's or write's absolute path
        /// (`finishCommittedFileStatus`), or the path a read's result names,
        /// relative to the workspace for a file in it
        /// (`finishExecutedToolStatus`, both in
        /// src/core/agent/runtime/tool_presentation.zig). Only the
        /// transcript's compact rows read it.
        resolved_path: ?[]const u8 = null,
    },
    turn_finished: TurnFinished,
};

pub const TurnPhase = enum {
    /// The turn runs, and its model has not reasoned, written, or called a
    /// tool in the current request yet, or no tool call it made runs here,
    /// as after a failed attempt or a provider-run tool. It ends the step's
    /// tools phase, so a steer cuts the turn short again.
    working,
    thinking,
    generating,
    running,
    waiting_for_subagent,
};

pub const TurnPhaseUpdate = struct {
    turn_id: u64,
    step_id: u64,
    phase: TurnPhase,
    /// Whether a `.running` phase holds steering until the step's tool boundary.
    blocks_steering: bool = true,
};

pub const HeldBlockProgress = struct {
    kind: Kind,
    lines: usize = 0,

    pub const Kind = enum {
        code,
        table,
    };

    pub fn eql(self: HeldBlockProgress, other: HeldBlockProgress) bool {
        return self.kind == other.kind and self.lines == other.lines;
    }
};

/// Incremental update published while a code block or table is held off screen.
/// `progress` drives the transient footer status; `language`, `committed_delta`,
/// and `open_line` keep a non-rendered cancel buffer in O(new bytes) so
/// `Ctrl+C` / `Esc Esc` freezes the received block once before `Cancelled`.
pub const HeldBlockUpdate = struct {
    progress: ?HeldBlockProgress = null,
    reset: bool = false,
    language: []const u8 = "",
    committed_delta: []const u8 = "",
    open_line: []const u8 = "",
};

pub const StreamState = struct {
    active: bool = false,
    phase: TurnPhase = .working,
    phase_step_id: u64 = 0,
    held_block: ?HeldBlockProgress = null,
    /// The pieces this reply streamed to the screen: text, tables, code blocks, rules, and tool activities.
    chunks: usize = 0,
    read_count: usize = 0,
    list_count: usize = 0,
    write_count: usize = 0,
    edit_count: usize = 0,
    open_count: usize = 0,
    command_count: usize = 0,
    subagent_count: usize = 0,
    mcp_count: usize = 0,
    token_progress: TurnTokenProgress = .{},
    last_activity_kind: ?ToolActivityKind = null,
    /// When the turn started; 0 hides the elapsed counter and activity blink.
    /// Monotonic for the whole turn: phase and tool boundaries never reset it.
    turn_started_ms: i64 = 0,
    /// When the turn started waiting, on user input (approval or question)
    /// or on a compaction; 0 means not waiting. While set, the turn clock
    /// freezes at this instant; on resume the wait is excluded by shifting
    /// turn_started_ms forward.
    waiting_since_ms: i64 = 0,
};

pub const RouteRecoveryUnsafeReason = enum {
    assistant_output,
    tool_start,
};

pub const RouteRecoveryStatusTone = enum {
    /// The thinking row's own bullet and color, held still: a request that is
    /// on the wire again. Animating it belongs to the status line.
    live,
    warning,
    success,
    danger,
};

/// Whether a 5xx is a server failure a resend can outlive: every one, 529
/// (overloaded) and 520-524 (Cloudflare) included, except 501 Not
/// Implemented and 505 HTTP Version Not Supported, which say this request
/// can never work there.
pub fn isRetryableServerStatus(code: u16) bool {
    return code >= 500 and code <= 599 and code != 501 and code != 505;
}

pub const ModelRecoveryCause = enum {
    network_interrupted,
    /// The network path is provably down, so nothing was sent.
    connectivity_lost,
    response_interrupted,
    provider_stream_timeout,
    provider_unavailable,
    rate_limited,
    authentication,
    request_limit_reached,
    compaction_prepared,
};

pub const ModelRecoveryAction = enum {
    retrying_request,
    continuing_response,
    regenerating_tool,
    continuing_after_tool,
    reconciling_tool,
    // Checkpoints saved by older versions may name the next three; fx no
    // longer writes them, but they still parse.
    waiting_for_connectivity,
    checking_liveness,
    paused,
    /// The final reply finished before its turn was saved as done; recovery
    /// delivers that saved reply without another model request.
    delivering_response,
};

/// The most of a provider's own failure text fx keeps, cut by
/// `text_utils.cutOutsideLinks`. It holds a whole provider message, such as
/// OpenAI's `cyber_policy` refusal with its link, so the person reads all of it.
pub const provider_failure_detail_max_bytes: usize = 600;

pub const ModelFailureDiagnostic = struct {
    pub const max_bytes: usize = 256;

    bytes: [max_bytes]u8 = @splat(0),
    len: u16 = 0,

    pub fn defaultTextForCause(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "NetworkInterrupted",
            .connectivity_lost => "ConnectionUnavailable",
            .response_interrupted => "StreamInterrupted",
            .provider_stream_timeout => "gateway_stream_timeout",
            .provider_unavailable => "provider_error",
            .rate_limited => "HTTP 429",
            .authentication => "AuthenticationExpired",
            .request_limit_reached => "ProviderRequestLimitReached",
            .compaction_prepared => "CompactionPrepared",
        };
    }

    pub fn init(text: []const u8) ModelFailureDiagnostic {
        var diagnostic: ModelFailureDiagnostic = .{};
        var masked_buf: [max_bytes * 2]u8 = undefined;
        const masked = text_utils.maskSecretsCutShortInto(masked_buf.len, &masked_buf, text);
        const kept = text_utils.cutOutsideLinks(&diagnostic.bytes, masked);
        if (kept.ptr != @as([*]const u8, &diagnostic.bytes)) @memcpy(diagnostic.bytes[0..kept.len], kept);
        diagnostic.len = @intCast(kept.len);
        return diagnostic;
    }

    pub fn view(self: *const ModelFailureDiagnostic) []const u8 {
        return self.bytes[0..self.len];
    }

    /// The diagnostic in plain words (`plainErrorText`). `buf` holds an error
    /// name split into words.
    pub fn humanText(self: *const ModelFailureDiagnostic, buf: []u8) []const u8 {
        return plainErrorText(self.view(), buf);
    }
};

/// The words `parseEnvBool` reads, as fx lists them.
const env_bool_words = "1, true, on, yes, 0, false, off, or no";

/// The env-var booleans: `1`, `true`, `on`, or `yes`, and `0`, `false`, `off`,
/// or `no`, in any case. The caller trims the text.
pub fn parseEnvBool(raw: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(raw, "1") or std.ascii.eqlIgnoreCase(raw, "true") or
        std.ascii.eqlIgnoreCase(raw, "on") or std.ascii.eqlIgnoreCase(raw, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "0") or std.ascii.eqlIgnoreCase(raw, "false") or
        std.ascii.eqlIgnoreCase(raw, "off") or std.ascii.eqlIgnoreCase(raw, "no")) return false;
    return null;
}

test "parseEnvBool reads every word env_bool_words lists, in any case, and nothing else" {
    var words = std.mem.splitSequence(u8, env_bool_words, ", ");
    var count: usize = 0;
    while (words.next()) |listed| : (count += 1) {
        const word = if (std.mem.startsWith(u8, listed, "or ")) listed["or ".len..] else listed;
        // The list names the four true words first, then the four false ones.
        try std.testing.expectEqual(@as(?bool, count < 4), parseEnvBool(word));
    }
    try std.testing.expectEqual(@as(usize, 8), count);
    try std.testing.expectEqual(true, parseEnvBool("TRUE"));
    try std.testing.expectEqual(false, parseEnvBool("Off"));
    for ([_][]const u8{ "", "maybe", " 1", "2" }) |raw| try std.testing.expect(parseEnvBool(raw) == null);
}

/// The `FX_*` variables whose value startup refuses when fx cannot use it, so
/// that such a value never falls back to a saved setting or a default without
/// the person knowing: a routing list must not turn into no restriction, and
/// a mistyped permission mode must not turn into a saved full access, and a
/// step limit or compaction percent fx cannot read must not turn into the
/// saved one. The settings loader records each refusal as a configuration diagnostic
/// (`config_runtime.ConfigDiagnostic.refusedEnvOverride`), and fx shows its
/// rule for the startup error, in `fx doctor`, and in `fx status`.
pub const RefusedEnvOverride = enum {
    provider_order,
    provider_strict,
    review_model,
    ultrafast_mode,
    permission_mode,
    max_agent_steps,
    auto_compact_percent,

    pub const Error = error{
        InvalidProviderOrderOverride,
        InvalidProviderStrictOverride,
        InvalidReviewModelOverride,
        InvalidUltrafastOverride,
        InvalidPermissionModeOverride,
        InvalidMaxAgentStepsOverride,
        InvalidAutoCompactPercentOverride,
    };

    pub fn variable(self: RefusedEnvOverride) []const u8 {
        return switch (self) {
            .provider_order => "FX_PROVIDER_ORDER",
            .provider_strict => "FX_PROVIDER_STRICT",
            .review_model => "FX_REVIEW_MODEL",
            .ultrafast_mode => "FX_ULTRAFAST",
            .permission_mode => "FX_PERMISSION_MODE",
            .max_agent_steps => "FX_MAX_AGENT_STEPS",
            .auto_compact_percent => "FX_AUTO_COMPACT_PERCENT",
        };
    }

    /// What the variable accepts, such as "FX_PERMISSION_MODE accepts ask,
    /// auto, or full-access".
    pub fn rule(self: RefusedEnvOverride) []const u8 {
        return switch (self) {
            inline else => |override| comptime override.variable() ++ " accepts " ++ override.accepts(),
        };
    }

    /// The values the variable takes, such as "ask, auto, or full-access".
    pub fn accepts(self: RefusedEnvOverride) []const u8 {
        return switch (self) {
            .provider_order => provider_order.text_rule,
            .provider_strict, .ultrafast_mode => env_bool_words,
            .review_model => std.fmt.comptimePrint("a model id: UTF-8 text of at most {d} bytes with no control characters", .{durable_model.max_bytes}),
            .permission_mode => PermissionMode.names,
            .max_agent_steps => agent_steps.rule,
            .auto_compact_percent => auto_compact_percent.rule,
        };
    }

    /// The error startup refuses the value with.
    pub fn startupError(self: RefusedEnvOverride) Error {
        return switch (self) {
            .provider_order => error.InvalidProviderOrderOverride,
            .provider_strict => error.InvalidProviderStrictOverride,
            .review_model => error.InvalidReviewModelOverride,
            .ultrafast_mode => error.InvalidUltrafastOverride,
            .permission_mode => error.InvalidPermissionModeOverride,
            .max_agent_steps => error.InvalidMaxAgentStepsOverride,
            .auto_compact_percent => error.InvalidAutoCompactPercentOverride,
        };
    }

    /// The override a startup error name refuses, or null for another name.
    pub fn fromErrorName(name: []const u8) ?RefusedEnvOverride {
        inline for (comptime std.enums.values(RefusedEnvOverride)) |override| {
            if (std.mem.eql(u8, name, @errorName(override.startupError()))) return override;
        }
        return null;
    }
};

test "each refused FX_ override's startup error reads as its rule, which names its variable" {
    var buf: [64]u8 = undefined;
    for (std.enums.values(RefusedEnvOverride)) |override| {
        const name = @errorName(override.startupError());
        try std.testing.expectEqualStrings(override.rule(), plainErrorText(name, &buf));
        try std.testing.expectEqual(override, RefusedEnvOverride.fromErrorName(name).?);
        try std.testing.expect(std.mem.startsWith(u8, override.rule(), override.variable()));
    }
    try std.testing.expectEqualStrings(
        "FX_PROVIDER_ORDER accepts comma-separated provider slugs (letters, digits, '-'), at most 8, with no repeats",
        RefusedEnvOverride.provider_order.rule(),
    );
    try std.testing.expectEqualStrings("FX_PERMISSION_MODE accepts ask, auto, or full-access", RefusedEnvOverride.permission_mode.rule());
    try std.testing.expectEqualStrings("FX_ULTRAFAST accepts 1, true, on, yes, 0, false, off, or no", RefusedEnvOverride.ultrafast_mode.rule());
    try std.testing.expectEqualStrings("FX_MAX_AGENT_STEPS accepts a whole number, or 0 for no limit", RefusedEnvOverride.max_agent_steps.rule());
    try std.testing.expectEqualStrings("FX_AUTO_COMPACT_PERCENT accepts a whole number from 10 to 80", RefusedEnvOverride.auto_compact_percent.rule());
    try std.testing.expect(RefusedEnvOverride.fromErrorName("InvalidProfileConfiguration") == null);
}

/// Plain words for an error name fx shows people: the phrase for a name it
/// knows, else the name split into lowercase words, so `InvalidModelReply`
/// reads "invalid model reply". Text that is not an error name, such as a
/// provider's own message, passes through unchanged. Raw names stay in trace
/// logs. `buf` holds a split name; one too long for it is cut short.
pub fn plainErrorText(raw: []const u8, buf: []u8) []const u8 {
    if (knownErrorText(raw)) |text| return text;
    if (!isErrorName(raw)) return raw;
    var len: usize = 0;
    for (raw, 0..) |c, i| {
        const starts_word = i > 0 and std.ascii.isUpper(c) and
            (std.ascii.isLower(raw[i - 1]) or (i + 1 < raw.len and std.ascii.isLower(raw[i + 1])));
        if (starts_word) {
            if (len >= buf.len) break;
            buf[len] = ' ';
            len += 1;
        }
        if (len >= buf.len) break;
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    return buf[0..len];
}

/// The phrase fx has for an error name, such as "DNS lookup failed" for
/// `NameServerFailure`, or null when it has none. Unlike `plainErrorText`, it
/// never makes words from the name itself, so a caller can add it to a fixed
/// message only when fx knows what the error means.
pub fn knownErrorText(raw: []const u8) ?[]const u8 {
    const pairs = .{
        .{ "ReadFailed", "connection dropped" },
        .{ "WriteFailed", "connection dropped" },
        .{ "EndOfStream", "connection closed" },
        .{ "HttpConnectionClosing", "connection closed" },
        .{ "SocketUnconnected", "connection closed" },
        .{ "ConnectionResetByPeer", "connection reset" },
        .{ "ConnectionRefused", "connection refused" },
        .{ "ConnectionTimedOut", "connection timed out" },
        .{ "ConnectionSetupTimedOut", "connection took too long to open" },
        .{ "OpenJobLimitReached", "too many pending connections" },
        .{ "LocalAddressGone", "network changed" },
        .{ "TlsInitializationFailed", "couldn't make a secure connection" },
        .{ "TlsConnectionTruncated", "secure connection ended early" },
        .{ "TlsAlert", "secure connection closed with an alert" },
        .{ "TlsBadRecordMac", "corrupted secure reply" },
        .{ "TlsBadLength", "secure connection error" },
        .{ "TlsDecodeError", "secure connection error" },
        .{ "TlsRecordOverflow", "secure connection error" },
        .{ "TlsUnexpectedMessage", "secure connection error" },
        .{ "TlsIllegalParameter", "secure connection error" },
        .{ "TlsSequenceOverflow", "secure connection error" },
        .{ "CertificateBundleLoadFailure", tls_roots.load_failed_text },
        .{ "SslCertFileUnusable", tls_roots.unusable_file_text },
        .{ "ProxyAuthenticationRequired", "the proxy rejected its credentials (407); check the user and password in HTTPS_PROXY" },
        .{ "ProxyConnectFailed", "the proxy refused the connection" },
        .{ "Timeout", "timed out" },
        .{ "StreamStalled", "stream stalled" },
        .{ "UnknownHostName", "cannot resolve host (check network)" },
        .{ "NameServerFailure", "DNS lookup failed" },
        .{ "NoAddressReturned", "DNS returned no address" },
        .{ "NetworkUnreachable", "network unreachable" },
        .{ "NetworkDown", "network is down" },
        .{ "HostUnreachable", "host unreachable" },
        .{ "SummaryUnreachable", "couldn't reach the provider to compact the conversation" },
        .{ "NetworkInterrupted", "network interrupted" },
        .{ "StreamInterrupted", "stream interrupted" },
        .{ "HttpChunkTruncated", "response ended early" },
        .{ "HttpChunkInvalid", "unreadable reply" },
        .{ "InvalidGatewaySseEvent", "unreadable reply" },
        .{ "InvalidOpenAICodexSseEvent", "unreadable reply" },
        .{ "InvalidXaiGrokSseEvent", "unreadable reply" },
        .{ "MalformedGatewaySseEvent", "unreadable reply" },
        .{ "MalformedOpenAICodexSseEvent", "unreadable reply" },
        .{ "MalformedXaiGrokSseEvent", "unreadable reply" },
        .{ "MalformedChatCompletionsChunk", "unreadable reply" },
        .{ "InvalidResponsesEvent", "unreadable reply" },
        .{ "MalformedResponsesEvent", "unreadable reply" },
        .{ "MalformedMessagesEvent", "unreadable reply" },
        .{ "ResponsesEventTooLarge", "reply too large to read" },
        .{ "InvalidProviderFinishReason", "unreadable reply" },
        .{ "GatewaySseEventTooLarge", "reply too large to read" },
        .{ "GatewayStreamTooLarge", "reply too large to read" },
        .{ "GatewayStreamRepetition", "repeated output" },
        .{ "OpenAICodexSseEventTooLarge", "reply too large to read" },
        .{ "XaiGrokSseEventTooLarge", "reply too large to read" },
        // Storage faults read as fx says them on startup and in ACP.
        .{ "AccessDenied", "permission denied" },
        .{ "ReadOnlyFileSystem", "the disk is read-only" },
        .{ "NoSpaceLeft", "the disk is full" },
        .{ "FileTooBig", "a file-size limit was reached" },
        .{ "InputOutput", "a disk read or write failed" },
        // A compaction's save that may have reached the log
        // (`session_adapter.Session.commitCompaction`), as `/compact` says it.
        .{ "SessionPersistenceUncertain", "compaction could not confirm saved context; reopen the session before retrying" },
        // A write to fx's own stdout or stderr, which a command reports in
        // place of `WriteFailed` (`cli_surface.runIfRequested`).
        .{ "OutputWriteFailed", "couldn't write the output" },
        // A turn that needed a new summary a PreCompact hook stopped, whether it denied or had changed since trust.
        .{ "CompactionBlockedByHook", "a PreCompact hook stopped the summary this session needs" },
    };
    inline for (pairs) |pair| {
        if (std.mem.eql(u8, raw, pair[0])) return pair[1];
    }
    // Startup refuses an `FX_*` value fx cannot use.
    if (RefusedEnvOverride.fromErrorName(raw)) |override| return override.rule();
    return null;
}

test "knownErrorText gives fx's phrase for an error name and null for a name it has none for" {
    try std.testing.expectEqualStrings("DNS lookup failed", knownErrorText("NameServerFailure").?);
    try std.testing.expectEqualStrings("cannot resolve host (check network)", knownErrorText("UnknownHostName").?);
    try std.testing.expectEqualStrings("too many pending connections", knownErrorText("OpenJobLimitReached").?);
    try std.testing.expectEqualStrings("DNS returned no address", knownErrorText("NoAddressReturned").?);
    try std.testing.expectEqualStrings("connection closed", knownErrorText("SocketUnconnected").?);
    try std.testing.expectEqualStrings("network changed", knownErrorText("LocalAddressGone").?);
    try std.testing.expectEqualStrings("response ended early", knownErrorText("HttpChunkTruncated").?);
    try std.testing.expectEqualStrings("unreadable reply", knownErrorText("HttpChunkInvalid").?);
    try std.testing.expectEqualStrings("secure connection ended early", knownErrorText("TlsConnectionTruncated").?);
    try std.testing.expectEqualStrings("secure connection closed with an alert", knownErrorText("TlsAlert").?);
    try std.testing.expectEqualStrings("corrupted secure reply", knownErrorText("TlsBadRecordMac").?);
    try std.testing.expectEqualStrings("secure connection error", knownErrorText("TlsDecodeError").?);
    try std.testing.expectEqualStrings(tls_roots.unusable_file_text, knownErrorText("SslCertFileUnusable").?);
    try std.testing.expect(knownErrorText("OAuthRequestFailed") == null);
    try std.testing.expect(knownErrorText("a provider's own message") == null);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("o auth request failed", plainErrorText("OAuthRequestFailed", &buf));
}

/// A Zig error name, as `@errorName` gives it: one ASCII word that starts
/// with a capital and has a lowercase letter.
fn isErrorName(raw: []const u8) bool {
    if (raw.len == 0 or !std.ascii.isUpper(raw[0])) return false;
    var lower = false;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
        lower = lower or std.ascii.isLower(c);
    }
    return lower;
}

/// Secret-masked, terminal-safe, single-line recovery cause text (`RULES.md` R4.6).
pub const SafeCause = struct {
    pub const max_bytes = recovery.max_cause_text_bytes;
    bytes: [max_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(raw: []const u8) SafeCause {
        var scratch: [2048]u8 = undefined;
        return initWithScratch(raw, &scratch);
    }

    fn initWithScratch(raw: []const u8, scratch: []u8) SafeCause {
        var out: SafeCause = .{};
        initInto(&out, raw, scratch);
        return out;
    }

    fn initInto(out: *SafeCause, raw: []const u8, scratch: []u8) void {
        if (raw.len == 0) return;
        var fixed = std.heap.FixedBufferAllocator.init(scratch);
        const alloc = fixed.allocator();
        const masked = text_utils.maskSecretsCutShort(alloc, raw) catch return;
        const encoded = text_utils.encodeTerminalSafeInline(alloc, masked, max_bytes) catch return;
        const n: u8 = @intCast(@min(encoded.bytes.len, max_bytes));
        out.len = n;
        @memcpy(out.bytes[0..n], encoded.bytes[0..n]);
    }

    pub fn slice(self: *const SafeCause) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Live model-request recovery state (`need_user` carries zero text).
pub const LiveRecovery = union(enum) {
    retrying: SafeCause,
    need_user,

    pub noinline fn fromStatus(status: *const RouteRecoveryStatus) ?LiveRecovery {
        if (status.safety_review) return null;
        return switch (status.kind) {
            .waiting, .retrying => {
                const text = status.text.slice();
                const raw: []const u8 = if (status.cause_len > 0 and status.cause_len <= text.len)
                    text[0..status.cause_len]
                else if (status.cause_len > text.len or text.len == 0 or std.mem.eql(u8, text, "Recovering"))
                    (if (status.failure) |kind| recovery.failureLabel(kind) orelse "" else "")
                else
                    "";
                var out: LiveRecovery = .{ .retrying = .{} };
                var scratch: [2048]u8 = undefined;
                SafeCause.initInto(&out.retrying, raw, &scratch);
                return out;
            },
            .need_user => .need_user,
            .recovered, .failed, .terminal_provider_error, .unsafe_assistant_output, .unsafe_tool_start, .content_filter => null,
        };
    }
};

pub const RouteRecoveryStatus = struct {
    pub const label_max_bytes: usize = 512;

    pub const Kind = enum {
        // The recovery module's status kinds (`src/core/recovery/recovery.zig`
        // `Status.Kind`). Its `clear` reaches hosts as the
        // `clear_route_recovery_status` event instead of a status.
        waiting,
        retrying,
        need_user,
        /// The request succeeded after the module showed a status. It
        /// carries the attempt that succeeded and the last failure fx
        /// retried. Hosts that report a result show it; the TUI clears its
        /// status line.
        recovered,
        /// The request ended on an error after the module showed a status,
        /// with no terminal status of fx's own. It carries the last attempt
        /// and the last failure fx retried; the error reaches the host its
        /// usual way. Hosts that report a result show it; the TUI clears its
        /// status line.
        failed,
        // Terminal outcomes fx reports itself.
        terminal_provider_error,
        unsafe_assistant_output,
        unsafe_tool_start,
        content_filter,
    };

    kind: Kind,
    /// Set with `need_user`: the prompt the module asks fx to show.
    need: ?recovery.Status.Need = null,
    /// The module's wording, shared by every host. Empty for `recovered` and
    /// for terminal outcomes.
    text: recovery.Text = .{},
    /// A form of `text` that fits 46 columns; empty when `text` already does.
    short: recovery.Text = .{},
    /// Byte length of the leading cause name in `text`, or 0 when none.
    cause_len: u8 = 0,
    /// Sends of the request so far, including the first.
    attempt: usize = 0,
    /// The kind of the last failure the recovery module handled for this
    /// request: why it waits, resends, or needs the user. `recovered` and
    /// `failed` keep it; the error that ends a failed request reaches the
    /// host its usual way. Null when no send failed. Reported as `cause`;
    /// not the same as `cause` below, the checkpoint's `ModelRecoveryCause`.
    failure: ?recovery.Failure.Kind = null,
    cause: ?ModelRecoveryCause = null,
    diagnostic: ?ModelFailureDiagnostic = null,
    /// Set with `retrying` for a send the module made on its own after a
    /// failure (`recovery.nextAutomaticTry`). Not reported.
    own_resend: bool = false,
    /// The status is a safety review's wait to try again
    /// (`tool_admission.zig` `ReviewWaitLine`), not the model request's.
    /// Not reported.
    safety_review: bool = false,

    /// Whether a cancel while this status shows stops a model request that
    /// failed: fx waits to send it again or for the user, or sends it again
    /// on its own and no answer came yet. A resend after a relaunch or after
    /// the user's answer is fx's own work, and so is a safety review. The
    /// one rule for `CancelQuestion`.
    pub fn stopsFailedRequest(self: RouteRecoveryStatus) bool {
        if (self.safety_review) return false;
        return switch (self.kind) {
            .waiting, .need_user => true,
            .retrying => self.own_resend,
            .recovered, .failed, .terminal_provider_error, .unsafe_assistant_output, .unsafe_tool_start, .content_filter => false,
        };
    }

    /// Null for `clear`, which hosts receive as the clear event.
    pub fn fromRecovery(status: recovery.Status, attempt: usize) ?RouteRecoveryStatus {
        const kind: Kind = switch (status.kind) {
            .clear => return null,
            .waiting => .waiting,
            .retrying => .retrying,
            .need_user => .need_user,
        };
        return .{
            .kind = kind,
            .need = status.need,
            .text = status.text,
            .short = status.short,
            .cause_len = status.cause_len,
            .attempt = attempt,
        };
    }

    /// A status the recovery module produced, as opposed to one fx composed.
    pub fn fromModule(self: RouteRecoveryStatus) bool {
        return switch (self.kind) {
            .waiting, .retrying, .need_user => true,
            .recovered,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => false,
        };
    }

    /// What `fx ask --json` reports as `recovery` and ACP as
    /// `_meta.fx.modelResponseRecovery`. Every key is one word, so both
    /// spell them the same way, and `need` keeps the module's snake_case
    /// tags.
    pub const Report = struct {
        state: ReportedState,
        attempt: usize,
        /// The status's `failure`, by its tag name.
        cause: ?recovery.Failure.Kind = null,
        need: ?recovery.Status.Need = null,
        /// Omitted when the status has no wording: `recovered` and
        /// `failed` report only the attempt and the cause.
        message: ?[]const u8 = null,

        pub fn writeJson(self: Report, writer: *std.Io.Writer) !void {
            try writer.writeAll("{\"state\":");
            try text_utils.writeJsonCompact(@tagName(self.state), writer);
            try writer.print(",\"attempt\":{d}", .{self.attempt});
            if (self.cause) |cause| {
                try writer.writeAll(",\"cause\":");
                try text_utils.writeJsonCompact(@tagName(cause), writer);
            }
            if (self.need) |need| {
                try writer.writeAll(",\"need\":");
                try text_utils.writeJsonCompact(@tagName(need), writer);
            }
            if (self.message) |message| {
                try writer.writeAll(",\"message\":");
                try text_utils.writeJsonCompact(message, writer);
            }
            try writer.writeByte('}');
        }
    };

    /// This status as hosts report it. The message lives in `buf`.
    pub fn report(self: RouteRecoveryStatus, buf: []u8) Report {
        const message = self.label(buf);
        return .{
            .state = self.reportedState(),
            .attempt = self.attempt,
            .cause = self.failure,
            .need = self.need,
            .message = if (message.len == 0) null else message,
        };
    }

    /// The `state` that `fx ask --json` and ACP report, written as its tag.
    pub const ReportedState = enum {
        waiting,
        retrying,
        need_user,
        recovered,
        /// fx's terminal outcomes.
        failed,
        /// A request an earlier fx process was running when it stopped, as
        /// its saved recovery checkpoint reports it. No live status maps
        /// here: ACP reports it on session load.
        interrupted,
    };

    fn reportedState(self: RouteRecoveryStatus) ReportedState {
        return switch (self.kind) {
            .waiting => .waiting,
            .retrying => .retrying,
            .need_user => .need_user,
            .recovered => .recovered,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .failed,
        };
    }

    /// Waiting and "needs you" rows warn; a resend shows the thinking row's
    /// live style, so a request back on the wire never reads as an alarm.
    pub fn tone(self: RouteRecoveryStatus) RouteRecoveryStatusTone {
        return switch (self.kind) {
            .retrying => .live,
            .waiting, .need_user => .warning,
            .recovered => .success,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .danger,
        };
    }

    /// The module's `text` when set; otherwise fx's own wording for a
    /// terminal outcome. The result lives in `buf`.
    pub fn label(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        if (self.text.len > 0) {
            const len = @min(self.text.len, buf.len);
            @memcpy(buf[0..len], self.text.bytes[0..len]);
            return buf[0..len];
        }
        return switch (self.kind) {
            .waiting, .retrying, .need_user, .recovered, .failed => "",
            .terminal_provider_error => self.terminalLabel(buf),
            .unsafe_assistant_output => self.fixedFailureLabel(
                buf,
                "Response interrupted",
                "partial output preserved",
            ),
            .unsafe_tool_start => self.fixedFailureLabel(
                buf,
                "Tool state needs review",
                "context preserved",
            ),
            .content_filter => self.fixedFailureLabel(buf, "blocked", "content filter"),
        };
    }

    fn fixedFailureLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        cause: []const u8,
        action: []const u8,
    ) []const u8 {
        if (self.diagnostic) |diagnostic| {
            var words: [ModelFailureDiagnostic.max_bytes]u8 = undefined;
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · {s}",
                .{ cause, diagnostic.humanText(&words), action },
            ) catch "⚠ Model response failed";
        }
        return std.mem.print(buf, "⚠ {s} · {s}", .{ cause, action }) catch "⚠ Model response failed";
    }

    pub fn causeDisplayName(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "Network interrupted",
            .connectivity_lost => "Connection lost",
            .response_interrupted => "Response ended early",
            .provider_stream_timeout => "Gateway stream timed out",
            .provider_unavailable => "Provider unavailable",
            .rate_limited => "Rate limited",
            .authentication => "Authentication expired",
            .request_limit_reached => "Provider request limit reached",
            .compaction_prepared => "Saved compaction",
        };
    }

    fn terminalLabel(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        const name = if (self.cause) |cause| causeDisplayName(cause) else "Provider unavailable";
        const plural: []const u8 = if (self.attempt == 1) "" else "s";
        if (self.diagnostic) |diagnostic| {
            var words: [ModelFailureDiagnostic.max_bytes]u8 = undefined;
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · stopped after {d} attempt{s}",
                .{ name, diagnostic.humanText(&words), self.attempt, plural },
            ) catch "⚠ Model response recovery ended";
        }
        return std.mem.print(
            buf,
            "⚠ {s} · stopped after {d} attempt{s}",
            .{ name, self.attempt, plural },
        ) catch "⚠ Model response recovery ended";
    }
};

test "only a model request that failed makes a cancel ask nothing" {
    const cases = [_]struct { status: RouteRecoveryStatus, stops: bool }{
        .{ .status = .{ .kind = .waiting }, .stops = true },
        .{ .status = .{ .kind = .need_user, .need = .sign_in }, .stops = true },
        .{ .status = .{ .kind = .retrying, .own_resend = true }, .stops = true },
        // A resend after a relaunch or after the user's answer.
        .{ .status = .{ .kind = .retrying }, .stops = false },
        // A safety review's wait and its resend are fx's own work.
        .{ .status = .{ .kind = .waiting, .safety_review = true }, .stops = false },
        .{ .status = .{ .kind = .retrying, .own_resend = true, .safety_review = true }, .stops = false },
        .{ .status = .{ .kind = .recovered }, .stops = false },
        .{ .status = .{ .kind = .failed }, .stops = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.stops, case.status.stopsFailedRequest());
}

/// Tests build module status text with this. A string longer than
/// `recovery.Text` holds fails to compile.
pub fn testRecoveryText(comptime value: []const u8) recovery.Text {
    if (value.len > recovery.Text.capacity) {
        @compileError("recovery text is longer than recovery.Text.capacity: " ++ value);
    }
    var text: recovery.Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

test "route recovery status carries the module's status and labels with its text" {
    const module: recovery.Status = .{
        .kind = .need_user,
        .need = .content_filter,
        .text = testRecoveryText("Blocked by the content filter · press Esc and rephrase"),
        .short = testRecoveryText("Blocked by content filter · Esc, then rephrase"),
    };
    const status = RouteRecoveryStatus.fromRecovery(module, 3).?;
    try std.testing.expectEqual(RouteRecoveryStatus.Kind.need_user, status.kind);
    try std.testing.expectEqual(recovery.Status.Need.content_filter, status.need.?);
    try std.testing.expectEqual(@as(usize, 3), status.attempt);
    try std.testing.expect(status.fromModule());
    try std.testing.expectEqualStrings("Blocked by content filter · Esc, then rephrase", status.short.slice());

    // The label is copied into the caller's buffer, so it outlives the
    // by-value status it came from.
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    const label = status.label(&label_buf);
    try std.testing.expectEqualStrings("Blocked by the content filter · press Esc and rephrase", label);
    try std.testing.expectEqual(@intFromPtr(&label_buf), @intFromPtr(label.ptr));

    try std.testing.expect(RouteRecoveryStatus.fromRecovery(.{ .kind = .clear }, 3) == null);
}

test "live retrying: SafeCause masks secrets and escapes controls with empty fallback, LiveRecovery.fromStatus covers all kinds" {
    const masked = SafeCause.init("err OPENAI_API_KEY=qrelayfixturevalue\x1b[31m\nline");
    try std.testing.expect(std.mem.find(u8, masked.slice(), "qrelayfixturevalue") == null);
    try std.testing.expect(std.mem.find(u8, masked.slice(), "[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, masked.slice(), "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, masked.slice(), "\n") == null);

    // Exhausted scratch falls back to empty, never a placeholder like "tool call".
    const empty = SafeCause.initWithScratch("Gateway error", &.{});
    try std.testing.expectEqualStrings("", empty.slice());

    // safety_review is always ignored.
    try std.testing.expect(LiveRecovery.fromStatus(&.{ .kind = .waiting, .safety_review = true, .failure = .server }) == null);
    try std.testing.expect(LiveRecovery.fromStatus(&.{ .kind = .retrying, .safety_review = true, .failure = .server }) == null);

    // need_user carries zero text.
    try std.testing.expectEqual(LiveRecovery.need_user, LiveRecovery.fromStatus(&.{
        .kind = .need_user,
        .need = .rejected,
        .text = testRecoveryText("secret detail"),
    }).?);

    // cause_len slicing, empty/Recovering/truncated fallback, and non-failure empty.
    const with_len: RouteRecoveryStatus = .{
        .kind = .waiting,
        .text = testRecoveryText("Gateway error · retrying in 5s (try 2)"),
        .cause_len = "Gateway error".len,
        .failure = .server,
    };
    const r1 = LiveRecovery.fromStatus(&with_len).?;
    try std.testing.expectEqualStrings("Gateway error", r1.retrying.slice());

    const recovering: RouteRecoveryStatus = .{ .kind = .waiting, .text = testRecoveryText("Recovering"), .failure = .rate_limited };
    try std.testing.expectEqualStrings("Rate limited", LiveRecovery.fromStatus(&recovering).?.retrying.slice());

    const empty_text: RouteRecoveryStatus = .{ .kind = .retrying, .failure = .dropped };
    try std.testing.expectEqualStrings("Connection lost", LiveRecovery.fromStatus(&empty_text).?.retrying.slice());

    const bad_len: RouteRecoveryStatus = .{ .kind = .waiting, .text = testRecoveryText("hi"), .cause_len = 50, .failure = .offline };
    try std.testing.expectEqualStrings("Offline", LiveRecovery.fromStatus(&bad_len).?.retrying.slice());

    const non_failure: RouteRecoveryStatus = .{ .kind = .retrying, .text = testRecoveryText("Signed in · retrying (try 2)"), .failure = .server };
    try std.testing.expectEqualStrings("", LiveRecovery.fromStatus(&non_failure).?.retrying.slice());

    for ([_]RouteRecoveryStatus.Kind{ .recovered, .failed, .terminal_provider_error, .unsafe_assistant_output, .unsafe_tool_start, .content_filter }) |kind| {
        try std.testing.expect(LiveRecovery.fromStatus(&.{ .kind = kind, .failure = .server }) == null);
    }
}

test "route recovery terminal label names the cause, diagnostic, and attempts" {
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "⚠ Provider unavailable · HTTP 503 · no_available_providers: No providers are currently available · stopped after 4 attempts",
        (RouteRecoveryStatus{
            .kind = .terminal_provider_error,
            .attempt = 4,
            .cause = .provider_unavailable,
            .diagnostic = ModelFailureDiagnostic.init(
                "HTTP 503 · no_available_providers: No providers are currently available",
            ),
        }).label(&label_buf),
    );
    try std.testing.expectEqualStrings(
        "⚠ Response ended early · stream interrupted · stopped after 1 attempt",
        (RouteRecoveryStatus{
            .kind = .terminal_provider_error,
            .attempt = 1,
            .cause = .response_interrupted,
            .diagnostic = ModelFailureDiagnostic.init("StreamInterrupted"),
        }).label(&label_buf),
    );
    try std.testing.expectEqualStrings(
        "⚠ Tool state needs review · context preserved",
        (RouteRecoveryStatus{ .kind = .unsafe_tool_start }).label(&label_buf),
    );
}

test "recovery reports write the shape fx ask and ACP share" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var label_buf: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;

    const cases = [_]struct { status: RouteRecoveryStatus, json: []const u8 }{
        .{
            .status = .{ .kind = .waiting, .text = testRecoveryText("Gateway error · retrying in 2s (try 2) · 0s"), .attempt = 1 },
            .json = "{\"state\":\"waiting\",\"attempt\":1,\"message\":\"Gateway error · retrying in 2s (try 2) · 0s\"}",
        },
        .{
            .status = .{ .kind = .need_user, .need = .content_filter, .text = testRecoveryText("Blocked by the content filter · press Esc and rephrase"), .attempt = 2 },
            .json = "{\"state\":\"need_user\",\"attempt\":2,\"need\":\"content_filter\",\"message\":\"Blocked by the content filter · press Esc and rephrase\"}",
        },
        .{ .status = .{ .kind = .recovered, .attempt = 3 }, .json = "{\"state\":\"recovered\",\"attempt\":3}" },
        .{
            .status = .{ .kind = .recovered, .attempt = 3, .failure = .rate_limited },
            .json = "{\"state\":\"recovered\",\"attempt\":3,\"cause\":\"rate_limited\"}",
        },
        .{ .status = .{ .kind = .failed, .attempt = 2 }, .json = "{\"state\":\"failed\",\"attempt\":2}" },
        .{
            .status = .{ .kind = .unsafe_tool_start, .attempt = 1 },
            .json = "{\"state\":\"failed\",\"attempt\":1,\"message\":\"⚠ Tool state needs review · context preserved\"}",
        },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        try case.status.report(&label_buf).writeJson(&out.writer);
        try std.testing.expectEqualStrings(case.json, out.written());
    }

    out.clearRetainingCapacity();
    try (RouteRecoveryStatus.Report{ .state = .interrupted, .attempt = 4, .message = "Interrupted turn" }).writeJson(&out.writer);
    try std.testing.expectEqualStrings("{\"state\":\"interrupted\",\"attempt\":4,\"message\":\"Interrupted turn\"}", out.written());
}

test "model failure diagnostics read as plain words" {
    var buf: [ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const cases = [_]struct { raw: []const u8, plain: []const u8 }{
        // A name fx knows has its own phrase.
        .{ .raw = "ReadFailed", .plain = "connection dropped" },
        .{ .raw = "TlsInitializationFailed", .plain = "couldn't make a secure connection" },
        .{ .raw = "NoSpaceLeft", .plain = "the disk is full" },
        .{ .raw = "SessionPersistenceUncertain", .plain = "compaction could not confirm saved context; reopen the session before retrying" },
        // A failed write reads as a dropped connection unless fx knows the
        // write was to its own output.
        .{ .raw = "WriteFailed", .plain = "connection dropped" },
        .{ .raw = "OutputWriteFailed", .plain = "couldn't write the output" },
        // Every provider's unreadable stream event reads the same way.
        .{ .raw = "InvalidGatewaySseEvent", .plain = "unreadable reply" },
        .{ .raw = "InvalidOpenAICodexSseEvent", .plain = "unreadable reply" },
        .{ .raw = "InvalidXaiGrokSseEvent", .plain = "unreadable reply" },
        .{ .raw = "OpenAICodexSseEventTooLarge", .plain = "reply too large to read" },
        // Any other error name is split into words.
        .{ .raw = "InvalidProviderCompletion", .plain = "invalid provider completion" },
        .{ .raw = "HTTPRequestFailed", .plain = "http request failed" },
        // A provider's own text is not an error name and passes through.
        .{ .raw = "HTTP 503 · no_available_providers: No providers are currently available", .plain = "HTTP 503 · no_available_providers: No providers are currently available" },
        .{ .raw = "provider_error", .plain = "provider_error" },
        .{ .raw = "HTTP", .plain = "HTTP" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.plain, ModelFailureDiagnostic.init(case.raw).humanText(&buf));
    }
}

test "plain error text cuts a split name short instead of overrunning" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("invalid ", plainErrorText("InvalidProviderCompletion", &buf));
}

test "model failure diagnostic truncation is bounded and utf8 safe" {
    const long = "provider_error: " ++ text_utils.repeat("é", 200);
    const diagnostic = ModelFailureDiagnostic.init(long);

    try std.testing.expect(diagnostic.view().len <= ModelFailureDiagnostic.max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(diagnostic.view()));
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.view(), "..."));
}

test "model failure diagnostic masks secrets while keeping normal text byte-for-byte identical" {
    const normal_cases = [_][]const u8{
        "no profile named 'reviewer'",
        "HTTP 401 Unauthorized",
        "/Users/example/src/main.zig:12:3",
        "step_limit",
        "Tool state needs review: UnexpectedToolCallDuringReconciliation",
        "Provider returned invalid JSON",
    };
    for (normal_cases) |case| {
        try std.testing.expectEqualStrings(case, ModelFailureDiagnostic.init(case).view());
    }
    const sk = ModelFailureDiagnostic.init("HTTP 401 Bearer sk-proj-SyntheticFixtureSecret9876543210abcdef");
    try std.testing.expect(std.mem.find(u8, sk.view(), "SyntheticFixture") == null);
    try std.testing.expect(std.mem.find(u8, sk.view(), "HTTP 401") != null);
    const bearer = ModelFailureDiagnostic.init("HTTP 401 Authorization: Bearer my-synthetic-bearer-token-1234567890");
    try std.testing.expect(std.mem.find(u8, bearer.view(), "my-synthetic-bearer-token") == null);
    const with_link = text_utils.repeat("a", 240) ++ " https://example.com/docs/path/that/crosses/the/limit";
    const cut = ModelFailureDiagnostic.init(with_link);
    try std.testing.expect(cut.view().len <= ModelFailureDiagnostic.max_bytes);
    try std.testing.expect(std.mem.endsWith(u8, cut.view(), "..."));
}

pub const ChatRole = enum {
    system,
    user,
    assistant,
    tool,
};

pub const FinalToolIdentity = enum {
    valid,
    absent,
    empty,
    wrong_type,
};

pub const ToolExecutionProvenance = enum {
    fx_local,
    provider_executed,
};

pub const ProviderResultIdentityFailure = enum {
    absent,
    empty,
    wrong_type,
    unmatched,
    ambiguous,
    missing_result,
    incomplete_streamed_input,
    invalid_tool_input,
    conflicting_tool_name,
    malformed_provider_executed,
    provenance_contradiction,
    malformed_preliminary,
    duplicate_result,
};

pub const ToolArgumentIntegrity = enum {
    valid,
    malformed_json,
    non_object_json,

    pub fn classifySerialized(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        // Deeper arguments cannot be stringified into a session or an ACP frame, so they fail as invalid JSON, before the parse.
        if (json_depth.exceedsDepth(serialized, json_depth.stringify_max_depth)) return .malformed_json;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, serialized, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .malformed_json,
        };
        defer parsed.deinit();
        return .valid;
    }

    pub fn classifyFunctionInput(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        const integrity = try classifySerialized(alloc, serialized);
        if (integrity != .valid) return integrity;
        // A complete JSON root is nonempty; only an object can start with '{'.
        return if (std.mem.trimStart(u8, serialized, " \t\r\n")[0] == '{') .valid else .non_object_json;
    }
};

const SavedArguments = struct {
    arguments_json: []const u8,
    argument_integrity: ToolArgumentIntegrity,
};

/// Arguments a saved call hands back, with the depth limit applied. A saved call was valid JSON when fx wrote it, so only the depth limit can refuse it now. Scanning depth alone keeps the load cheap, and the result matches parseToolCall in session_codec.zig.
pub fn savedArguments(arguments_json: []const u8, argument_integrity: ToolArgumentIntegrity) SavedArguments {
    if (argument_integrity == .valid and json_depth.exceedsDepth(arguments_json, json_depth.stringify_max_depth)) {
        return .{ .arguments_json = "{}", .argument_integrity = .malformed_json };
    }
    return .{ .arguments_json = arguments_json, .argument_integrity = argument_integrity };
}

/// Explains why raw function arguments were `malformed_json`, captured before
/// fx replaces them with `{}`. It carries positions only: rejected argument
/// bytes never leave the parse step.
pub const ToolArgumentDiagnostic = struct {
    pub const Failure = enum {
        /// The input ended before the JSON value was complete.
        truncated,
        /// The scanner rejected the input at `error_offset`.
        syntax_error,
        /// The syntax was complete, but the parsed value was refused, such as
        /// an object that repeats a key.
        rejected_value,
    };

    failure: Failure,
    input_bytes: usize,
    /// Byte offset where scanning stopped; null when no single byte is at fault.
    error_offset: ?usize,

    /// Diagnoses raw input that failed `ToolArgumentIntegrity` classification.
    /// `scratch` backs only the scanner's nesting stack, released before return.
    pub fn diagnose(scratch: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!ToolArgumentDiagnostic {
        var scanner = std.json.Scanner.initCompleteInput(scratch, raw);
        defer scanner.deinit();
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);
        while (true) {
            const token = scanner.next() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                // Complete input cannot underrun; treat it as the same missing tail.
                error.UnexpectedEndOfInput, error.BufferUnderrun => .{
                    .failure = .truncated,
                    .input_bytes = raw.len,
                    .error_offset = raw.len,
                },
                error.SyntaxError => .{
                    .failure = .syntax_error,
                    .input_bytes = raw.len,
                    .error_offset = @min(raw.len, std.math.cast(usize, position.getByteOffset()) orelse raw.len),
                },
            };
            if (token == .end_of_document) return .{
                .failure = .rejected_value,
                .input_bytes = raw.len,
                .error_offset = null,
            };
        }
    }
};

/// Identifies the server and catalog offered to one model step.
pub const McpToolBinding = struct {
    runtime_generation: u64,
    connection_generation: u64,
    catalog_generation: u64,
    auth_generation: u64,
    authority_id: u64 = 0,
    definition_digest: [32]u8 = @splat(0),

    /// Transport renewal may change epochs without changing the advertised action.
    pub fn sameDefinition(self: McpToolBinding, other: McpToolBinding) bool {
        return self.runtime_generation == other.runtime_generation and
            self.authority_id == other.authority_id and
            std.mem.eql(u8, &self.definition_digest, &other.definition_digest);
    }
};

/// A `toolbox` open or search as the tool it replaced: `skill` with the
/// skill's name, `mcp_select_tool` with the MCP tool or server, or
/// `capability_search` with `*`.
pub const ToolboxLookup = struct {
    permission: []const u8,
    target: []const u8,
};

pub const ToolboxEntryKind = enum { skill, mcp_server, tool };

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
    argument_integrity: ToolArgumentIntegrity = .valid,
    /// Set when fx rejected the raw arguments as `malformed_json`. Copies keep
    /// it; durable and provider encodings omit it.
    argument_diagnostic: ?ToolArgumentDiagnostic = null,
    provisional_id: ?[]const u8 = null,
    provider_result: ?[]const u8 = null,
    final_identity: FinalToolIdentity = .valid,
    provenance: ToolExecutionProvenance = .fx_local,
    /// What this action works on, resolved from earlier results, such as the
    /// command whose saved output a `read_tool_result` call reads. Borrowed
    /// only for this action. Copies and durable/provider encodings omit it.
    resolved_display_target: ?[]const u8 = null,
    /// The tool the model called when this is the call a `toolbox {run}`
    /// carries: fx prepares, admits, and runs this call, and its result goes
    /// back under that name. Borrowed only for this action. Copies and
    /// durable/provider encodings omit it.
    carried_by: ?[]const u8 = null,
    /// What this call stands for when it is a `toolbox` open or search, set
    /// before admission so the permission rules and a subagent's profile
    /// decide it as the tool it replaced. Borrowed only for this action.
    /// Copies and durable/provider encodings omit it.
    toolbox_lookup: ?ToolboxLookup = null,
    /// Display only. A replay infers this from the result, not the current menu.
    toolbox_entry: ?ToolboxEntryKind = null,
    /// Borrowed display hint only, never a tool identity or an authority.
    mcp_server_hint: []const u8 = "",
    /// Where an admitted shell command runs, when admission placed it.
    /// Action-scoped only; copies and durable/provider encodings omit it (R3.5).
    command_placement: ?CommandPlacement = null,
    /// Model call position within its step, for live transcript ordering.
    /// Action-scoped only; copies and durable/provider encodings omit it (R3.5).
    step_order: ?ToolStepOrder = null,
    /// The server and tool's own name of the MCP tool this call runs or a
    /// toolbox open opens, when a host knows them, so its lines name it in
    /// words (`src/core/mcp/tool_words.zig`). Borrowed only for this action.
    /// Copies and durable/provider encodings omit it.
    mcp_tool: ?McpToolName = null,
    /// The permission name of the MCP tool this call runs or a toolbox open
    /// opens, set by admission from the catalog's identity of the tool
    /// (`src/core/tooling/tool_admission.zig` `withMcpPermission`).
    /// Borrowed only for this action. Copies and durable/provider encodings
    /// omit it.
    mcp_permission: ?McpPermission = null,

    /// The name the model called, which this call's result goes back under.
    pub fn calledName(self: ToolCall) []const u8 {
        return self.carried_by orelse self.name;
    }

    /// Effective execution provenance for trust decisions. Older session
    /// formats omit `provenance` and keep only `provider_result`, so a call
    /// carrying a `provider_result` also counts as provider-executed.
    pub fn executionProvenance(self: ToolCall) ToolExecutionProvenance {
        return if (self.provenance != .fx_local or self.provider_result != null) .provider_executed else .fx_local;
    }
};

/// The prefix of every MCP tool name fx gives the model, which
/// `src/core/mcp/tool_names.zig` builds.
pub const mcp_tool_prefix = "mcp_";

/// Whether `name` has the shape of an MCP tool name fx gives the model.
pub fn isMcpToolName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, mcp_tool_prefix);
}

pub const WebSearchProgress = union(enum) {
    query_started: []const u8,
    results_received: struct {
        query: []const u8,
        result_count: usize,
    },
};

pub const WebSearchCompletion = struct {
    searches: u32,
    duration_ms: u64,
};

pub const WebFetchProgress = union(enum) {
    fetching: []const u8,
    converting: []const u8,
};

pub const WebFetchArtifactState = enum {
    none,
    stored,
    unavailable,
};

pub const WebFetchCompletion = struct {
    pub const max_url_len: usize = 192;

    url_buf: [max_url_len]u8 = @splat(0),
    url_len: u8 = 0,
    bytes: u64 = 0,
    status: u16 = 0,
    duration_ms: u64 = 0,
    cache_hit: bool = false,
    artifact_state: WebFetchArtifactState = .none,

    pub fn setUrl(self: *WebFetchCompletion, url_value: []const u8) void {
        const n = @min(url_value.len, max_url_len);
        if (n > 0) @memcpy(self.url_buf[0..n], url_value[0..n]);
        self.url_len = @intCast(n);
    }

    pub fn url(self: *const WebFetchCompletion) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

pub const SubagentStatus = struct {
    session_title: ?[]const u8 = null,
    model: []const u8,
    effort: ReasoningEffort,
    input_tokens: u64,
    context_window: ?u32,
};

pub const SubagentStatusRenderer = struct {
    ctx: *anyopaque,
    render_fn: *const fn (*anyopaque, buf: []u8, SubagentStatus) []const u8,

    pub fn render(self: SubagentStatusRenderer, buf: []u8, status: SubagentStatus) []const u8 {
        return self.render_fn(self.ctx, buf, status);
    }
};

pub const PersistedToolStatus = enum {
    success,
    failure,
};

pub const FileEvidenceAction = enum {
    read,
    write,
    edit,
    delete,
    rename,
    copy,
    search,
    list,
    unknown,
};

pub const CommittedFilePresentationKind = enum {
    added,
    edited,
};

pub const CommittedFilePresentationLineKind = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub const CommittedFilePresentationLine = struct {
    kind: CommittedFilePresentationLineKind,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const CommittedFilePresentation = struct {
    path: []const u8,
    kind: CommittedFilePresentationKind,
    lines: []const CommittedFilePresentationLine,
    additions: usize,
    deletions: usize,
    truncated: bool,
    previous_content: ?[]const u8 = null,
    after_content: ?[]const u8 = null,
    lifecycle_id: ?ToolLifecycleId = null,
    /// Content-addressed artifact handle holding the previous/after content
    /// pack in the session result store. When present, the durable record
    /// omits the inline contents and readers load them through the handle.
    /// In-memory live-turn presentations keep contents inline and leave this
    /// null; only the persistence projection sets it.
    content_handle: ?[]const u8 = null,
    /// The rows of the full diff, captured when the edit commits: changed
    /// lines, their bounded context, and elision rows whose text is already
    /// rendered. A presentation with rows carries no file snapshots, so it
    /// costs the size of the change rather than the size of the file. Records
    /// saved before rows existed carry snapshots or a handle instead.
    review_lines: ?[]const CommittedFilePresentationLine = null,

    /// Writes every field as `std.json` would, except `review_lines` when it
    /// is null, so a presentation without rows encodes as it did before they
    /// existed and older fx versions, which reject unknown fields, still read it.
    pub fn jsonStringify(self: CommittedFilePresentation, writer: anytype) !void {
        try writer.beginObject();
        inline for (@typeInfo(CommittedFilePresentation).@"struct".field_names) |field_name| {
            const optional = comptime std.mem.eql(u8, field_name, "review_lines");
            if (!optional or self.review_lines != null) {
                try writer.objectField(field_name);
                try writer.write(@field(self, field_name));
            }
        }
        try writer.endObject();
    }
};

/// Rejects competing or wrongly typed durable content authorities. A
/// preview-only presentation may have no review rows, inline snapshots, or
/// handle; otherwise exactly one of them supplies the full diff.
pub fn committedFilePresentationContentSourceValid(
    presentation: CommittedFilePresentation,
) bool {
    if (presentation.review_lines != null) {
        return presentation.previous_content == null and
            presentation.after_content == null and
            presentation.content_handle == null;
    }
    const handle = presentation.content_handle orelse return true;
    return presentation.previous_content == null and
        presentation.after_content == null and
        std.mem.startsWith(u8, handle, "diff-") and
        std.mem.endsWith(u8, handle, ".json");
}

pub const PersistedToolResult = struct {
    tool_images: []ToolImage = &.{},
    tool_image_handle: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    status: PersistedToolStatus,
    output: []u8,
    output_handle: ?[]u8 = null,
    preview: ?[]u8 = null,
    output_bytes: usize,
    stored_output_bytes: usize,
    truncated: bool = false,
    provider_native: bool = false,
    review_feedback: bool = false,
    created_at_ms: i64 = 0,
    permission_feedback: [][]u8 = &.{},
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
    /// A `subagent` message that made a new subagent, which a v2 session
    /// saves as an item of its own beside the result (D101).
    subagent_started: bool = false,
    /// What the saved call a `read_tool_result` call reopened did, which a v2
    /// session saves as an item of its own beside the result (D105). Owned.
    opened_record: ?OpenedRecord = null,
    /// Plain human-facing output when it differs from the scalar-encoded
    /// model `output`, saved as a separate v2 `tool_display_output` item. Owned.
    display_output: ?[]u8 = null,
    /// Inline view cap the store used when it cut this result above the 4 KiB
    /// saved preview, saved as a separate v2 `tool_result_view_cap` item.
    view_cap_bytes: ?usize = null,
};

/// What the saved tool call a `read_tool_result` call reopened by its record
/// ID did, read from the record's head when the call ran, so its row can say
/// it the same way live and after a resume (D105). The model never sees it.
pub const OpenedRecord = struct {
    kind: Kind,
    /// The one argument that names the saved call, such as the path it read
    /// or the command it ran, as the call sent it.
    target: []const u8,

    pub const Kind = enum { read, search, run, fetch, edit, write, mcp };

    /// The most bytes of a target fx saves; a call named by more gets no
    /// record name.
    pub const max_target_bytes = 1024;

    /// Whether fx saves `target`, and reads it back on resume.
    pub fn validTarget(target: []const u8) bool {
        return target.len > 0 and target.len <= max_target_bytes and std.unicode.utf8ValidateSlice(target);
    }
};

/// The caller owns the copy; free it with `freeOpenedRecord`.
pub fn dupeOpenedRecord(alloc: std.mem.Allocator, record: ?OpenedRecord) !?OpenedRecord {
    const value = record orelse return null;
    return .{ .kind = value.kind, .target = try alloc.dupe(u8, value.target) };
}

pub fn freeOpenedRecord(alloc: std.mem.Allocator, record: ?OpenedRecord) void {
    if (record) |value| alloc.free(value.target);
}

pub const CommandOutputReplayDescriptor = struct {
    handle: []const u8,
    framed_bytes: usize,
};

pub const CommandOutputReplay = union(enum) {
    available: CommandOutputReplayDescriptor,
    unavailable,
};

pub const CancelledCommandPresentation = struct {
    output_replay: ?CommandOutputReplay = null,
    command_artifact_handle: ?[]const u8 = null,
};

/// A `subagent` wait the turn cancelled while it waited, so a resume shows
/// its row again (D102).
pub const CancelledWaitPresentation = struct {
    /// The subagents its row named, such as "lander, scout", or null when
    /// its host named none.
    waited_for: ?[]const u8 = null,
};

pub const CommandProcessPresentation = union(enum) {
    exit_code: i64,
    signal: u32,
    timed_out,
    output_capture_failed,
};

pub const TerminalReturnPresentation = union(enum) {
    started,
    condition_met,
    safety_ceiling,
    cancelled,
    exited: i32,
    signal: u32,
};

pub const TerminalFailurePresentation = enum {
    invalid_request,
    path_outside_workspace,
    unsupported_host,
    shell_unavailable,
    pty_unavailable,
    startup_failed,
    process_identity_unavailable,
    session_lost,
    session_not_found,
    invalid_lifecycle,
    authority_denied,
    authority_retired,
    lease_conflict,
    cursor_gap,
    screen_unavailable,
    protocol_incompatible,
    capacity_exceeded,
    cancelled,

    pub fn detail(self: TerminalFailurePresentation) []const u8 {
        return switch (self) {
            .invalid_request => "invalid request",
            .path_outside_workspace => "path is outside the workspace",
            .unsupported_host => "terminal host is unavailable",
            .shell_unavailable => "terminal shell is unavailable",
            .pty_unavailable => "terminal PTY is unavailable",
            .startup_failed => "terminal startup failed",
            .process_identity_unavailable => "terminal process identity is unavailable",
            .session_lost => "terminal session was lost",
            .session_not_found => "terminal session not found",
            .invalid_lifecycle => "terminal session is in an invalid lifecycle state",
            .authority_denied => "terminal authority denied",
            .authority_retired => "saved terminal authority is from an older fx version; start a new terminal",
            .lease_conflict => "terminal control lease conflict",
            .cursor_gap => "terminal output cursor gap",
            .screen_unavailable => "terminal screen is unavailable",
            .protocol_incompatible => "terminal protocol is incompatible",
            .capacity_exceeded => "terminal capacity exceeded",
            .cancelled => "terminal action was cancelled",
        };
    }
};

pub const TerminalActionPresentation = union(enum) {
    returned: TerminalReturnPresentation,
    failed: TerminalFailurePresentation,

    pub fn outcomeKind(self: TerminalActionPresentation) ToolOutcomeKind {
        return switch (self) {
            .returned => |returned| switch (returned) {
                .started, .condition_met, .safety_ceiling => .completed,
                .cancelled => .cancelled,
                .exited => |code| if (code == 0) .completed else .failed,
                .signal => .failed,
            },
            .failed => |failed| if (failed == .cancelled)
                .cancelled
            else
                .failed,
        };
    }
};

pub const deferred_tool_result_output = "Not executed";
pub const context_deferred_tool_result_output = "Scoped project instructions were added before execution. Review them and reissue this tool call if it is still appropriate.";
pub const context_deferred_tool_status_label = "Reading project instructions before continuing:";
pub const scoped_instructions_pending_tool_result_output = "Not executed: new scoped project instructions apply to this path. Reissue this tool call so fx can load them before execution.";
pub const target_changed_tool_result_output = "Not executed: the target of this call changed after this step was prepared. Reissue the call to run it on the current target.";
pub const target_unavailable_tool_result_output = "Not executed: the target of this call was deleted or can no longer be resolved after this step was prepared. Reissue the call if you still want to run it.";
pub const file_mutation_target_changed_tool_result_output = "Not executed: the file target of this mutation changed after this step was prepared. Reissue the call to prepare and run it on the current target.";
pub const non_file_mutation_tool_result_output = "Not executed: this tool does not use built-in file-mutation target verification.";

pub fn isContextDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        std.mem.eql(u8, result.output, context_deferred_tool_result_output);
}

pub fn isDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        (std.mem.eql(u8, result.output, deferred_tool_result_output) or
            std.mem.eql(u8, result.output, context_deferred_tool_result_output) or
            std.mem.eql(u8, result.output, scoped_instructions_pending_tool_result_output) or
            std.mem.eql(u8, result.output, target_changed_tool_result_output) or
            std.mem.eql(u8, result.output, target_unavailable_tool_result_output) or
            std.mem.eql(u8, result.output, file_mutation_target_changed_tool_result_output) or
            std.mem.eql(u8, result.output, non_file_mutation_tool_result_output));
}

test "persisted deferred tool result classifier is exact" {
    var result = PersistedToolResult{
        .tool_call_id = @constCast("call_deferred"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast(deferred_tool_result_output),
        .output_bytes = deferred_tool_result_output.len,
        .stored_output_bytes = deferred_tool_result_output.len,
    };

    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.status = .success;
    try std.testing.expect(!isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.status = .failure;
    result.output = @constCast("Not executed\n");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast("not executed");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast("tool failed");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast(context_deferred_tool_result_output);
    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(isContextDeferredToolResult(result));

    result.output = @constCast(scoped_instructions_pending_tool_result_output);
    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.output = @constCast(scoped_instructions_pending_tool_result_output ++ "\n");
    try std.testing.expect(!isDeferredToolResult(result));

    result.status = .success;
    result.output = @constCast(scoped_instructions_pending_tool_result_output);
    try std.testing.expect(!isDeferredToolResult(result));

    result.status = .failure;
    for ([_][]const u8{
        target_changed_tool_result_output,
        target_unavailable_tool_result_output,
        file_mutation_target_changed_tool_result_output,
        non_file_mutation_tool_result_output,
    }) |output| {
        result.output = @constCast(output);
        try std.testing.expect(isDeferredToolResult(result));
        try std.testing.expect(!isContextDeferredToolResult(result));
    }

    result.status = .success;
    result.output = @constCast(target_changed_tool_result_output);
    try std.testing.expect(!isDeferredToolResult(result));
}

test "mid-step target freshness reasons stay true for both internal and external changes" {
    try std.testing.expectEqualStrings(
        "Not executed: the target of this call changed after this step was prepared. Reissue the call to run it on the current target.",
        target_changed_tool_result_output,
    );
    try std.testing.expectEqualStrings(
        "Not executed: the target of this call was deleted or can no longer be resolved after this step was prepared. Reissue the call if you still want to run it.",
        target_unavailable_tool_result_output,
    );
    try std.testing.expectEqualStrings(
        "Not executed: the file target of this mutation changed after this step was prepared. Reissue the call to prepare and run it on the current target.",
        file_mutation_target_changed_tool_result_output,
    );
    for ([_][]const u8{
        target_changed_tool_result_output,
        target_unavailable_tool_result_output,
        file_mutation_target_changed_tool_result_output,
    }) |output| {
        try std.testing.expect(std.mem.startsWith(u8, output, "Not executed: "));
        try std.testing.expect(std.mem.find(u8, output, "an earlier call in this step") == null);
    }
}

/// A tool image as a file the person's terminal reads to draw it
/// (`src/core/images/tool_image_display.zig`).
pub const ToolImageView = struct {
    /// The file's absolute path.
    path: []const u8,
    width_px: u32,
    height_px: u32,
};

pub fn freeToolImageViews(alloc: std.mem.Allocator, views: []const ToolImageView) void {
    for (views) |view| alloc.free(view.path);
    alloc.free(views);
}

/// A copy of `views` and each path. The caller frees it with `freeToolImageViews`.
pub fn dupeToolImageViews(alloc: std.mem.Allocator, views: []const ToolImageView) ![]const ToolImageView {
    if (views.len == 0) return &.{};
    const copies = try alloc.alloc(ToolImageView, views.len);
    var copied: usize = 0;
    errdefer {
        for (copies[0..copied]) |view| alloc.free(view.path);
        alloc.free(copies);
    }
    for (views) |view| {
        copies[copied] = .{ .path = try alloc.dupe(u8, view.path), .width_px = view.width_px, .height_px = view.height_px };
        copied += 1;
    }
    return copies;
}

pub const ToolResultMemory = struct {
    /// Host review feedback is retained for the agent, not security evidence.
    review_feedback: bool = false,
    tool_images: []const ToolImage = &.{},
    tool_image_handle: ?[]const u8 = null,
    /// The call's images for a host whose terminal draws them, else empty.
    /// Live memory only; saved sessions never write it (R3.5).
    tool_image_views: []const ToolImageView = &.{},
    output_handle: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    /// The notice lines of a shell run's result, joined by newlines, without the shell snapshot
    /// warning (`shell_result_notice.visibleNotice`). The person sees them; the model sees the result.
    notice: ?[]const u8 = null,
    output_bytes: usize = 0,
    stored_output_bytes: usize = 0,
    truncated: bool = false,
    /// Inline view cap used when the store cut this result above the 4 KiB
    /// saved preview. Null when the saved preview already matches the live view.
    view_cap_bytes: ?usize = null,
    model_view_covers_full_file: ?bool = null,
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
    /// Set on a running shell result whose wait ended past the quiet limit
    /// after seeing the command under it (`src/core/execution/quiet_notice.zig`),
    /// for the note fx relays to a subagent's parent. Only the tool's end event
    /// reads it; the session never saves it.
    quiet_crossing: ?QuietCrossing = null,
    /// A `subagent` message that made a new subagent, so its row reads
    /// "Started" rather than "Messaged". The model never sees it.
    subagent_started: bool = false,
    /// What the saved call a `read_tool_result` call reopened did (D105).
    opened_record: ?OpenedRecord = null,
    /// Where an admitted shell command ran, when admission placed it.
    /// Live memory only; saved sessions never write it (R3.5).
    command_placement: ?CommandPlacement = null,
    /// Plain human-facing output when it differs from the scalar-encoded model text.
    display_output: ?[]const u8 = null,
    /// Uncut sanitized JSON of an answered `ask_user_question` call; live memory
    /// only so the safety reviewer applies its own size rule independent of model truncation.
    user_answer_text: ?[]const u8 = null,
};

/// A shell command that crossed the quiet limit during a wait: its command
/// line and how long it had printed nothing. Each quiet spell crosses once
/// (`tests/tla/subagent/QuietRelay.tla`).
pub const QuietCrossing = struct {
    command: []const u8,
    quiet_ms: u64,
    activity: quiet_notice.Activity = .{},
};

pub const ToolExecutionStep = struct {
    assistant: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    tool_results: []PersistedToolResult = &.{},
    provider_replay: ?ProviderReplay = null,
};

pub const PersistedSteering = struct {
    text: []u8,
    assistant_prefix: ?[]u8 = null,
    after_tool_step_count: usize,
    /// In-memory only: links to `input_accepted` so `Session.writePieces`
    /// appends `input_delivered` in the same batch; never written into item JSON.
    input_id: ?u64 = null,
};

/// An instruction file a context note delivered: its absolute path and a
/// stamp of the file's metadata when fx delivered it. A stamp is never 0; 0
/// means fx could not read it, so the stamp matches no file (D93).
pub const ContextNoteSource = struct {
    path: []const u8,
    stamp: u64,
};

/// A system note fx added to the turn after its latest message, saved at the
/// tool step boundary where the turn took it (D93). Owns `text`, `sources`,
/// and each source path, so a later turn can count an unchanged file as
/// delivered without reading the text.
pub const PersistedContextNote = struct {
    text: []u8,
    after_tool_step_count: usize,
    sources: []ContextNoteSource = &.{},
};

/// What a model call was for: the turn's own request, or a compaction the
/// turn ran. A record with a purpose this fx doesn't know is left out when
/// read, as one written by a newer fx can be.
pub const ModelCallPurpose = enum { turn, compaction };

/// How a model call ended.
pub const ModelCallOutcome = enum { completed, failed, cancelled };

/// A request's images in the order it sent them: how many, and one digest of
/// their digests in that order (`prompt_context.RequestTokenCalibration.applies`).
pub const ImageOrderDigest = struct {
    count: u64,
    digest: u64,
};

/// What fx estimated for one request before the provider answered: its
/// serialized size, its uncalibrated text tokens, its estimated input tokens,
/// and the identity of its images (null when it has none).
pub const RequestEstimate = struct {
    serialized_bytes: u64,
    text_tokens: u64,
    estimated_input_tokens: u64,
    image_identity: ?[32]u8 = null,
    /// How many compactions the request's conversation had been through. A
    /// later compaction replaced what it measured. Null when an fx from
    /// before this count saved the estimate; the call's place in the history
    /// then decides (`Agent.restoreRequestTokenCalibration`).
    compaction_count: ?u64 = null,
    /// The request's images in order, so a resumed calibration anchors a
    /// later request that only adds images. Null when an fx from before it
    /// saved the estimate, or the request had too many images to order.
    image_order: ?ImageOrderDigest = null,

    /// An image identity is a hash, which is seldom UTF-8, so `std.json`
    /// writes it as an array of numbers, which the session log's text-only
    /// reader refuses. The estimate holds no text, so it reads with
    /// `std.json` itself, in both forms.
    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !RequestEstimate {
        const Wire = struct {
            serialized_bytes: u64,
            text_tokens: u64,
            estimated_input_tokens: u64,
            image_identity: ?[32]u8 = null,
            compaction_count: ?u64 = null,
            image_order: ?ImageOrderDigest = null,
        };
        const wire = try std.json.innerParse(Wire, alloc, source, options);
        var estimate: RequestEstimate = undefined;
        inline for (@typeInfo(RequestEstimate).@"struct".field_names) |name| @field(estimate, name) = @field(wire, name);
        return estimate;
    }
};

/// One settled model call, shown in Ctrl+O where it happened and never sent
/// to the model. A turn's records sit at a tool step boundary, as context
/// notes do: the calls made for step `after_tool_step_count`, which a
/// replay places with that step: failed attempts before its text, the call
/// that wrote it after (`tests/tla/full_detail/FullDetailOrder.tla`
/// ReplayMatchesSaved). Provider strings are checked before they are saved
/// or shown (`validModelCallText`); the requested model is checked with
/// `validModelCallModel`.
pub const ModelCallRecord = struct {
    /// When the call settled, in Unix milliseconds.
    at_ms: i64,
    elapsed_ms: u64 = 0,
    purpose: ModelCallPurpose = .turn,
    outcome: ModelCallOutcome = .completed,
    provider: []const u8,
    /// The model the request asked for: a model ID of up to
    /// `durable_model.max_bytes` (`validModelCallModel`).
    model: []const u8,
    served_by: ?[]const u8 = null,
    /// The model that answered in place of the requested one, when a custom
    /// connection's reply named a different model. Null otherwise.
    served_model: ?[]const u8 = null,
    routed_model: ?[]const u8 = null,
    /// The gateway's generation id, or the provider's response id.
    generation_id: ?[]const u8 = null,
    /// The finish reason's name for a completed call.
    finish: ?[]const u8 = null,
    /// The failure kind's name for a failed call.
    failure: ?[]const u8 = null,
    /// Beside `failure`: what the provider said, masked and cut to one line
    /// of `validModelCallText`, such as `cyber_policy: This content was
    /// flagged...`. Null when the provider said nothing, and in records an
    /// older fx saved.
    failure_detail: ?[]const u8 = null,
    retry_after_s: ?u32 = null,
    /// For a failed call shown live: the try fx sends the request again as,
    /// on its own. Null when fx does not send it again by itself, so the
    /// failure is final or waits for the user. fx learns it after the record
    /// is saved, and the session log never rewrites a record, so a saved one
    /// leaves it null; a resume sets it from the write before that send
    /// (`own_resend` items) or reads it from the call after
    /// (`full_transcript_metadata.savedNextTry`).
    next_try: ?u32 = null,
    /// Beside `next_try`: the status line's name for what failed, such as
    /// `Gateway error`, which Ctrl+O shows in place of `failure` on the
    /// call's first line. Null when the status line names none; set only
    /// where `next_try` is.
    retry_cause: ?[]const u8 = null,
    /// For a call that answered on a later try than its request's first: the
    /// try that worked, counted as the status line counts it.
    recovered_on_try: ?u32 = null,
    /// On the first record of a send fx made on its own after a failure: the
    /// try that send was. Null for a first send, a send the user asked for, a
    /// resume, and a resend fx makes inside that try, such as after a
    /// compaction. A replay reads from it that the failed call before it was
    /// retried (`full_transcript_metadata.savedNextTry`).
    resent_as_try: ?u32 = null,
    /// Beside `resent_as_try`: the status line's name for the failure that
    /// send went after, which a replay gives the failed call before it as
    /// its `retry_cause` (`full_transcript_metadata.savedRetryCause`). Null
    /// in records an older fx saved.
    resent_cause: ?[]const u8 = null,
    /// The call's reply showed text before the call settled. Ctrl+O shows
    /// its line under that text, live and in a replay, which places the
    /// step's text above the last call that showed some
    /// (`full_transcript_metadata.stepModelCalls`). False in records an
    /// older fx saved.
    showed_text: bool = false,
    /// Whether this call ran or started a provider-executed tool, whose
    /// `input_tokens` can sum across internal provider steps rather than
    /// measure the single request fx sent. Null in records an older fx saved;
    /// a resume then inspects the tool step at `after_tool_step_count`.
    provider_executed_tools: ?bool = null,
    /// First-request prompt token count when a reply spanned automatic
    /// continuation hops (such as Gemini 4 long decode), where `input_tokens`
    /// sums across hops for billing. Stored only when `1 <= initial < input_tokens`
    /// (`continuedInitialInputTokens`) and used for context-window calibration
    /// instead of `input_tokens`. Null when absent, equal to `input_tokens`, or
    /// in records an older fx saved.
    initial_input_tokens: ?u64 = null,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    after_tool_step_count: usize = 0,
    /// How many of the turn's steering messages came before the call at
    /// its boundary, so a message delivered after it, at the same boundary,
    /// is saved after it.
    after_steering_count: usize = 0,
    /// The estimate of the turn request this call measured, saved beside its
    /// usage so a resumed process calibrates its first request the way the
    /// process that made the call did. Absent in records an older fx wrote.
    request_estimate: ?RequestEstimate = null,

    pub fn calibrationInputTokens(self: ModelCallRecord) ?u64 {
        return continuedInitialInputTokens(self.initial_input_tokens, self.input_tokens) orelse self.input_tokens;
    }
};

pub const model_call_text_max_bytes = 256;

/// Whether `text` may be saved and shown as a call record's provider text:
/// at most `model_call_text_max_bytes`, valid UTF-8, and free of control
/// characters, so provider text cannot move the cursor or forge a line.
pub fn validModelCallText(text: []const u8) bool {
    return validCallRecordText(text, model_call_text_max_bytes);
}

/// `record` without a `failure_detail`, `retry_cause`, or `resent_cause`
/// that is not `validModelCallText`. Those words only describe a failure, so
/// unsafe ones are left out and `failure` names it instead; the record and
/// its tries are kept. Borrows `record`'s strings and frees nothing.
pub fn withShowableFailureWords(record: ModelCallRecord) ModelCallRecord {
    var kept = record;
    if (kept.failure_detail) |text| if (!validModelCallText(text)) {
        kept.failure_detail = null;
    };
    if (kept.retry_cause) |text| if (!validModelCallText(text)) {
        kept.retry_cause = null;
    };
    if (kept.resent_cause) |text| if (!validModelCallText(text)) {
        kept.resent_cause = null;
    };
    return kept;
}

/// Whether `text` may be saved as a call record's requested model: a model ID
/// up to `durable_model.max_bytes`, under the same rule as provider text. Edge
/// spaces stay readable, because sessions saved before this rule hold them.
pub fn validModelCallModel(text: []const u8) bool {
    return validCallRecordText(text, durable_model.max_bytes);
}

fn validCallRecordText(text: []const u8, max_bytes: usize) bool {
    if (text.len == 0 or text.len > max_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

/// Caller owns the copy; free it with `freeModelCallRecords`.
fn dupeModelCallRecords(alloc: std.mem.Allocator, records: []const ModelCallRecord) ![]ModelCallRecord {
    const copies = try alloc.alloc(ModelCallRecord, records.len);
    var done: usize = 0;
    errdefer {
        for (copies[0..done]) |copy| freeModelCallRecordStrings(alloc, copy);
        alloc.free(copies);
    }
    for (records, copies) |record, *copy| {
        copy.* = try dupeModelCallRecord(alloc, record);
        done += 1;
    }
    return copies;
}

/// Caller owns the copy's strings; free them with `freeModelCallRecordStrings`.
pub fn dupeModelCallRecord(alloc: std.mem.Allocator, record: ModelCallRecord) !ModelCallRecord {
    var copy = record;
    copy.provider = try alloc.dupe(u8, record.provider);
    errdefer alloc.free(copy.provider);
    copy.model = try alloc.dupe(u8, record.model);
    errdefer alloc.free(copy.model);
    copy.served_by = try dupeOptionalText(alloc, record.served_by);
    errdefer if (copy.served_by) |text| alloc.free(text);
    copy.served_model = try dupeOptionalText(alloc, record.served_model);
    errdefer if (copy.served_model) |text| alloc.free(text);
    copy.routed_model = try dupeOptionalText(alloc, record.routed_model);
    errdefer if (copy.routed_model) |text| alloc.free(text);
    copy.generation_id = try dupeOptionalText(alloc, record.generation_id);
    errdefer if (copy.generation_id) |text| alloc.free(text);
    copy.finish = try dupeOptionalText(alloc, record.finish);
    errdefer if (copy.finish) |text| alloc.free(text);
    copy.failure = try dupeOptionalText(alloc, record.failure);
    errdefer if (copy.failure) |text| alloc.free(text);
    copy.failure_detail = try dupeOptionalText(alloc, record.failure_detail);
    errdefer if (copy.failure_detail) |text| alloc.free(text);
    copy.retry_cause = try dupeOptionalText(alloc, record.retry_cause);
    errdefer if (copy.retry_cause) |text| alloc.free(text);
    copy.resent_cause = try dupeOptionalText(alloc, record.resent_cause);
    return copy;
}

fn dupeOptionalText(alloc: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |value| try alloc.dupe(u8, value) else null;
}

pub fn freeModelCallRecordStrings(alloc: std.mem.Allocator, record: ModelCallRecord) void {
    alloc.free(record.provider);
    alloc.free(record.model);
    inline for (.{ record.served_by, record.served_model, record.routed_model, record.generation_id, record.finish, record.failure, record.failure_detail, record.retry_cause, record.resent_cause }) |text| {
        if (text) |value| alloc.free(value);
    }
}

pub fn freeModelCallRecords(alloc: std.mem.Allocator, records: []const ModelCallRecord) void {
    for (records) |record| freeModelCallRecordStrings(alloc, record);
    alloc.free(records);
}

/// How a call a command made through `fx mcp call` ended.
pub const BridgeCallOutcome = enum {
    completed,
    failed,
    cancelled,

    pub fn toolOutcome(self: BridgeCallOutcome) ToolOutcomeKind {
        return switch (self) {
            .completed => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
        };
    }
};

/// A call a command made through `fx mcp call`, which the TUI showed as a
/// row in its shell call's group. The session keeps it so a resume shows
/// that row again: the tool's name and how the call ended, never its
/// arguments or its result. Display data, never sent to the model.
pub const BridgeCallRecord = struct {
    /// The shell call whose command made the call.
    call_id: []const u8,
    /// The bridge's id for the call.
    request_id: []const u8,
    tool: []const u8,
    outcome: BridgeCallOutcome,
};

/// Whether a record may be saved and shown: each string short, valid UTF-8
/// and free of control characters, as a model call record's are
/// (`validModelCallText`).
pub fn validBridgeCallRecord(record: BridgeCallRecord) bool {
    inline for (.{ record.call_id, record.request_id, record.tool }) |text| {
        if (!validModelCallText(text)) return false;
    }
    return true;
}

/// Caller owns the copy's strings; free them with `freeBridgeCallRecordStrings`.
pub fn dupeBridgeCallRecord(alloc: std.mem.Allocator, record: BridgeCallRecord) !BridgeCallRecord {
    const call_id = try alloc.dupe(u8, record.call_id);
    errdefer alloc.free(call_id);
    const request_id = try alloc.dupe(u8, record.request_id);
    errdefer alloc.free(request_id);
    return .{ .call_id = call_id, .request_id = request_id, .tool = try alloc.dupe(u8, record.tool), .outcome = record.outcome };
}

pub fn freeBridgeCallRecordStrings(alloc: std.mem.Allocator, record: BridgeCallRecord) void {
    alloc.free(record.call_id);
    alloc.free(record.request_id);
    alloc.free(record.tool);
}

/// Caller owns the copy; free it with `freeBridgeCallRecords`.
fn dupeBridgeCallRecords(alloc: std.mem.Allocator, records: []const BridgeCallRecord) ![]BridgeCallRecord {
    const copies = try alloc.alloc(BridgeCallRecord, records.len);
    var done: usize = 0;
    errdefer {
        for (copies[0..done]) |copy| freeBridgeCallRecordStrings(alloc, copy);
        alloc.free(copies);
    }
    for (records, copies) |record, *copy| {
        copy.* = try dupeBridgeCallRecord(alloc, record);
        done += 1;
    }
    return copies;
}

fn freeBridgeCallRecords(alloc: std.mem.Allocator, records: []const BridgeCallRecord) void {
    for (records) |record| freeBridgeCallRecordStrings(alloc, record);
    alloc.free(records);
}

pub const SteeringDelivery = enum(u8) { queued, applied, not_applied };

pub const FileEvidence = struct {
    path: []u8,
    new_path: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    action: FileEvidenceAction = .unknown,
    status: PersistedToolStatus = .success,
    model_view_covers_full_file: bool = false,
    stale: bool = false,
};

/// The toolbox menu a conversation sends on every request (D103).
pub const SavedToolboxMenu = struct {
    /// The lead and the menu, as the requests send them.
    text: []u8,
    /// `toolbox.entriesHash` of what the menu lists.
    entries_hash: u64,
};

/// One rule file as the model holds it (`src/core/agent/runtime/sent_rules.zig`).
pub const SavedRuleCopy = struct {
    path: []u8,
    stamp: u64,
    /// Null when fx knew only the file's stamp.
    text: ?[]u8 = null,
    /// The copy came from the gather that the instructions hold, and no turn
    /// has checked it yet.
    seeded: bool = false,
};

/// The project rules a conversation's instructions hold and the copy of each
/// rule file the model holds, as a turn left them. A resumed conversation in
/// the same workspace sends these instructions again and notes what changed
/// since (D93, `tests/tla/prompt_context/PromptCache.tla` closed_edit).
pub const SavedSentRules = struct {
    workspace_root: []u8,
    /// The project-rules text of the instructions, empty when they held none.
    instructions: []u8,
    copies: []SavedRuleCopy = &.{},
    /// The conversation's compactions before the turn gathered them: a
    /// compaction gathers the rules again (D93), so only rules saved since
    /// the newest one are restored.
    compaction_count: usize = 0,
};

/// A copy of the rules with these parts. Caller owns the result; free it with
/// `freeSavedSentRules`.
pub fn dupeSavedSentRules(
    alloc: std.mem.Allocator,
    workspace_root_source: []const u8,
    instructions_source: []const u8,
    copies_source: []const SavedRuleCopy,
    compaction_count: usize,
) std.mem.Allocator.Error!SavedSentRules {
    const workspace_root = try alloc.dupe(u8, workspace_root_source);
    errdefer alloc.free(workspace_root);
    const instructions = try alloc.dupe(u8, instructions_source);
    errdefer alloc.free(instructions);
    const copies = try alloc.alloc(SavedRuleCopy, copies_source.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |copy| freeSavedRuleCopy(alloc, copy);
        alloc.free(copies);
    }
    for (copies_source, copies) |source, *copy| {
        const path = try alloc.dupe(u8, source.path);
        errdefer alloc.free(path);
        const text: ?[]u8 = if (source.text) |value| try alloc.dupe(u8, value) else null;
        copy.* = .{ .path = path, .stamp = source.stamp, .text = text, .seeded = source.seeded };
        initialized += 1;
    }
    return .{ .workspace_root = workspace_root, .instructions = instructions, .copies = copies, .compaction_count = compaction_count };
}

pub fn freeSavedSentRules(alloc: std.mem.Allocator, saved: SavedSentRules) void {
    for (saved.copies) |copy| freeSavedRuleCopy(alloc, copy);
    alloc.free(saved.copies);
    alloc.free(saved.instructions);
    alloc.free(saved.workspace_root);
}

fn freeSavedRuleCopy(alloc: std.mem.Allocator, copy: SavedRuleCopy) void {
    alloc.free(copy.path);
    if (copy.text) |text| alloc.free(text);
}

/// What a toolbox change note told the conversation the toolbox holds (D103).
pub const ToolboxNoted = struct {
    /// `toolbox.entriesHash` of what the toolbox held.
    entries_hash: u64,
    /// How many compactions the conversation had when the note was added. A
    /// later compaction's summary replaces the note.
    compaction_count: usize,
};

pub const ExecutionMemory = struct {
    tool_steps: []ToolExecutionStep = &.{},
    files: []FileEvidence = &.{},
    /// User guidance consumed between model steps, with its chronological tool boundary.
    steering: []PersistedSteering = &.{},
    /// Context notes the turn took, in order. At one boundary they come
    /// before that boundary's steering.
    context_notes: []PersistedContextNote = &.{},
    /// The runtime context, one system message text each, that this turn
    /// captured for the session and sent ahead of the history. Only the turn
    /// that captured it saves it; later turns send the newest saved copy
    /// unchanged (D94).
    runtime_context: ?[][]u8 = null,
    /// The toolbox menu this turn sent first for the conversation. Later
    /// turns, resumed ones included, send these bytes unchanged (D103).
    toolbox_menu: ?SavedToolboxMenu = null,
    /// What this turn's toolbox change note told the conversation (D103).
    toolbox_noted: ?ToolboxNoted = null,
    /// The reasoning effort this turn asked for, saved only for a model that
    /// takes effort changes as messages (`vercel_model_policy.effortUpdates`).
    /// Every save of the turn carries it. Every request names the session's
    /// first saved effort as its own (D106).
    turn_effort: ?ReasoningEffort = null,
    /// The update this turn sent right before its message, decided once from
    /// saved data, or null for none. Every later request sends it the same
    /// way, so the turn's bytes never change (D106). Set only with
    /// `turn_effort`.
    effort_update: ?ReasoningEffort = null,
    /// The project rules this turn gathered for the conversation's
    /// instructions and the copy of each rule file the model held then.
    /// Every save of that turn carries them, and a resumed conversation
    /// sends the newest ones saved since the last compaction (D93).
    sent_rules: ?SavedSentRules = null,
    turn_summary: ?TurnSummary = null,
    /// The turn's settled model calls, in order, for Ctrl+O. Display data:
    /// never part of what the model is sent.
    model_calls: []ModelCallRecord = &.{},
    /// The calls the turn's commands made through `fx mcp call`, in the
    /// order they ended, each naming its shell call. Only a resumed turn
    /// holds them, for the rows its replay shows; display data, never part
    /// of what the model is sent.
    bridge_calls: []BridgeCallRecord = &.{},

    pub fn isEmpty(self: ExecutionMemory) bool {
        return self.tool_steps.len == 0 and self.files.len == 0 and self.steering.len == 0 and self.context_notes.len == 0;
    }
};

/// Image bytes returned by a tool; never a grant to read a user file.
pub const ToolImage = struct {
    /// Owned encoded bytes; empty only when a valid source_ref is present, or
    /// when the session dropped the image (`droppedFromSession`).
    data: []u8,
    mime_type: []u8,
    /// Owned opaque host reference, never filesystem or network authority.
    source_ref: ?[]u8 = null,
    /// The image's name in a libfx host's store, the lowercase hex SHA-256
    /// of its decoded bytes, when the host stored them before it sent the
    /// result. Writers that name stored images write this instead of `data`.
    name: ?[64]u8 = null,

    /// Whether the session no longer holds this image: a libfx session with
    /// an image store keeps only its newest images, and an older one keeps
    /// its name, without its bytes.
    pub fn droppedFromSession(self: ToolImage) bool {
        return self.data.len == 0 and self.name != null;
    }
};

pub fn freeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) void {
    for (images) |image| {
        alloc.free(image.data);
        alloc.free(image.mime_type);
        if (image.source_ref) |source_ref| alloc.free(source_ref);
    }
    alloc.free(images);
}

pub fn dupeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) ![]ToolImage {
    const copies = try alloc.alloc(ToolImage, images.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |image| {
            alloc.free(image.data);
            alloc.free(image.mime_type);
            if (image.source_ref) |source_ref| alloc.free(source_ref);
        }
        alloc.free(copies);
    }
    for (images, 0..) |image, index| {
        const data = try alloc.dupe(u8, image.data);
        errdefer alloc.free(data);
        const mime_type = try alloc.dupe(u8, image.mime_type);
        errdefer alloc.free(mime_type);
        copies[index] = .{
            .data = data,
            .mime_type = mime_type,
            .source_ref = if (image.source_ref) |source_ref| try alloc.dupe(u8, source_ref) else null,
            .name = image.name,
        };
        initialized += 1;
    }
    return copies;
}

/// Deep-copies every slice-bearing field of a ToolResultMemory so the caller's
/// copy is independent of the source's backing allocations. Use when the
/// source memory is owned by a shorter-lived scope (for example a parallel
/// tool attempt whose run result is deinitialized after assembly).
pub fn dupeToolResultMemory(alloc: std.mem.Allocator, memory: ToolResultMemory) !ToolResultMemory {
    const tool_images = try dupeToolImages(alloc, memory.tool_images);
    errdefer freeToolImages(alloc, tool_images);
    const tool_image_handle = if (memory.tool_image_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (tool_image_handle) |handle| alloc.free(handle);
    const tool_image_views = try dupeToolImageViews(alloc, memory.tool_image_views);
    errdefer freeToolImageViews(alloc, tool_image_views);
    const output_handle = if (memory.output_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (memory.preview) |value| try alloc.dupe(u8, value) else null;
    errdefer if (preview) |value| alloc.free(value);
    const committed_file_presentation = if (memory.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (memory.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const quiet_crossing: ?QuietCrossing = if (memory.quiet_crossing) |crossing|
        .{ .command = try alloc.dupe(u8, crossing.command), .quiet_ms = crossing.quiet_ms, .activity = crossing.activity }
    else
        null;
    errdefer if (quiet_crossing) |crossing| alloc.free(crossing.command);
    const opened_record = try dupeOpenedRecord(alloc, memory.opened_record);
    errdefer freeOpenedRecord(alloc, opened_record);
    const display_output = if (memory.display_output) |value| try alloc.dupe(u8, value) else null;
    errdefer if (display_output) |value| alloc.free(value);
    const user_answer_text = if (memory.user_answer_text) |value| try alloc.dupe(u8, value) else null;
    errdefer if (user_answer_text) |value| alloc.free(value);
    return .{
        .review_feedback = memory.review_feedback,
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_image_views = tool_image_views,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = memory.output_bytes,
        .stored_output_bytes = memory.stored_output_bytes,
        .truncated = memory.truncated,
        .view_cap_bytes = memory.view_cap_bytes,
        .model_view_covers_full_file = memory.model_view_covers_full_file,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = memory.command_process_presentation,
        .terminal_action_presentation = memory.terminal_action_presentation,
        .quiet_crossing = quiet_crossing,
        .subagent_started = memory.subagent_started,
        .opened_record = opened_record,
        .command_placement = memory.command_placement,
        .display_output = display_output,
        .user_answer_text = user_answer_text,
    };
}

/// Frees the slice-bearing fields of a ToolResultMemory owned by the caller,
/// as produced by dupeToolResultMemory.
pub fn freeToolResultMemory(alloc: std.mem.Allocator, memory: ToolResultMemory) void {
    freeToolImages(alloc, memory.tool_images);
    if (memory.tool_image_handle) |handle| alloc.free(handle);
    freeToolImageViews(alloc, memory.tool_image_views);
    if (memory.output_handle) |handle| alloc.free(handle);
    if (memory.preview) |value| alloc.free(value);
    if (memory.committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    if (memory.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (memory.quiet_crossing) |crossing| alloc.free(crossing.command);
    freeOpenedRecord(alloc, memory.opened_record);
    if (memory.display_output) |value| alloc.free(value);
    if (memory.user_answer_text) |value| alloc.free(value);
}

test "dupeToolResultMemory copies survive teardown of every source allocation" {
    const alloc = std.testing.allocator;
    const source_images = try alloc.alloc(ToolImage, 1);
    source_images[0] = .{
        .data = try alloc.dupe(u8, "aW1hZ2UtZGF0YQ=="),
        .mime_type = try alloc.dupe(u8, "image/png"),
        .source_ref = try alloc.dupe(u8, "host:original"),
    };
    const source: ToolResultMemory = .{
        .review_feedback = true,
        .tool_images = source_images,
        .tool_image_handle = try alloc.dupe(u8, "image-result-1"),
        .tool_image_views = try dupeToolImageViews(alloc, &.{.{ .path = "/tmp/fx-images-test/a.png", .width_px = 30, .height_px = 20 }}),
        .output_handle = try alloc.dupe(u8, "result-1"),
        .preview = try alloc.dupe(u8, "preview text"),
        .output_bytes = 128,
        .stored_output_bytes = 64,
        .truncated = true,
        .view_cap_bytes = 8192,
        .model_view_covers_full_file = false,
        .command_output_replay = .{ .available = .{ .handle = try alloc.dupe(u8, "cmd-replay-1"), .framed_bytes = 42 } },
        .command_process_presentation = .{ .exit_code = 3 },
        .command_placement = .remote,
    };
    const copy = try dupeToolResultMemory(alloc, source);
    // Tear down every source allocation; the testing allocator scribbles
    // freed memory, so an aliased copy reads garbage below.
    freeToolImages(alloc, source_images);
    alloc.free(source.tool_image_handle.?);
    freeToolImageViews(alloc, source.tool_image_views);
    alloc.free(source.output_handle.?);
    alloc.free(source.preview.?);
    freeCommandOutputReplay(alloc, source.command_output_replay.?);

    try std.testing.expect(copy.review_feedback);
    try std.testing.expectEqual(@as(usize, 1), copy.tool_image_views.len);
    try std.testing.expectEqualStrings("/tmp/fx-images-test/a.png", copy.tool_image_views[0].path);
    try std.testing.expectEqual(@as(u32, 20), copy.tool_image_views[0].height_px);
    try std.testing.expectEqual(@as(usize, 1), copy.tool_images.len);
    try std.testing.expectEqualStrings("aW1hZ2UtZGF0YQ==", copy.tool_images[0].data);
    try std.testing.expectEqualStrings("image/png", copy.tool_images[0].mime_type);
    try std.testing.expectEqualStrings("host:original", copy.tool_images[0].source_ref.?);
    try std.testing.expectEqualStrings("image-result-1", copy.tool_image_handle.?);
    try std.testing.expectEqualStrings("result-1", copy.output_handle.?);
    try std.testing.expectEqualStrings("preview text", copy.preview.?);
    try std.testing.expectEqual(@as(usize, 128), copy.output_bytes);
    try std.testing.expectEqual(@as(usize, 64), copy.stored_output_bytes);
    try std.testing.expect(copy.truncated);
    try std.testing.expectEqual(@as(?usize, 8192), copy.view_cap_bytes);
    try std.testing.expectEqual(@as(?bool, false), copy.model_view_covers_full_file);
    switch (copy.command_output_replay.?) {
        .available => |descriptor| {
            try std.testing.expectEqualStrings("cmd-replay-1", descriptor.handle);
            try std.testing.expectEqual(@as(usize, 42), descriptor.framed_bytes);
        },
        .unavailable => return error.TestUnexpectedResult,
    }
    try std.testing.expect(copy.command_process_presentation.? == .exit_code);
    try std.testing.expectEqual(?CommandPlacement, @TypeOf(copy.command_placement));
    try std.testing.expectEqual(@as(?CommandPlacement, .remote), copy.command_placement);

    freeToolResultMemory(alloc, copy);
}

test "dupeToolResultMemory frees only its own copies on allocation failure" {
    const source: ToolResultMemory = .{
        .tool_images = &.{
            .{ .data = @constCast("aW1hZ2U="), .mime_type = @constCast("image/png"), .source_ref = @constCast("host:original") },
            .{ .data = @constCast(""), .mime_type = @constCast("image/jpeg"), .source_ref = @constCast("host:large") },
        },
        .tool_image_handle = "image-result-1",
        .output_handle = "result-1",
        .preview = "preview",
        .command_output_replay = .{ .available = .{ .handle = "cmd-replay-1", .framed_bytes = 7 } },
    };
    // Every allocation failure point must leave the source's slices untouched
    // and release exactly what the partial copy allocated.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(alloc: std.mem.Allocator) !void {
            const copy = try dupeToolResultMemory(alloc, source);
            freeToolResultMemory(alloc, copy);
        }
    }.check, .{});
}

/// A cut in the active context, not a second persisted history.
pub const ContextHistoryCut = struct {
    turns: usize = 0,
    tool_steps: usize = 0,
    steering: usize = 0,
};

pub const ImageAttachment = struct {
    id: usize = 0,
    path: []u8,
    media_type: []u8,
    snapshot_path: ?[]u8 = null,
    snapshot_sha256: ?[]u8 = null,
    /// Owned decoded image bytes for sessions without a filesystem snapshot
    /// backend (libfx kernel sessions on native and wasm). When set, the
    /// attachment loads from memory instead of `snapshot_path`, and durable
    /// serializers embed the bytes so checkpoint/restore round-trips them.
    inline_data: ?[]u8 = null,
    /// Owned opaque host reference, never filesystem or network authority.
    source_ref: ?[]u8 = null,
    /// Owned path of the v2 session's blob that holds these bytes (D89),
    /// which the model's note names so its tools can open the image. An
    /// image saved as a blob keeps only this handle: readers load its bytes
    /// from the blob when they need them, checked against its digest. The
    /// session store owns the file: fx never writes or deletes through this
    /// path.
    blob_path: ?[]u8 = null,
    /// Set by the capture that stored a smaller copy because the original
    /// was larger than a model takes, so the notice can say what fx did.
    /// Never saved or copied.
    fitted: ?ImageFit = null,

    /// Whether the session no longer holds this image: a libfx session with
    /// an image store keeps only its newest images, and an older one keeps
    /// its digest, which names it in the host's store, without its bytes.
    pub fn droppedFromSession(self: ImageAttachment) bool {
        return self.inline_data == null and self.snapshot_path == null and self.blob_path == null and self.snapshot_sha256 != null;
    }

    /// The file the model may open for this image, or null: a session's
    /// blob (D89), otherwise the snapshot of an image not held inline.
    /// Inline bytes without a blob own the image, and a snapshot beside them
    /// lasts only as long as the process.
    pub fn savedPath(self: ImageAttachment) ?[]const u8 {
        if (self.blob_path) |path| return path;
        if (self.inline_data != null) return null;
        return self.snapshot_path;
    }
};

/// An image capture replaced with a smaller JPEG copy.
pub const ImageFit = struct {
    original_bytes: u64,
    original_width: u32,
    original_height: u32,
    copy_bytes: u64,
    copy_width: u32,
    copy_height: u32,
};

/// Who wrote a message an agent receives. A model frames each message by its
/// author, and only the user's words carry the user's authority.
pub const MessageAuthor = enum {
    /// The person at fx: typed on the agent's screen, or sent by an ACP client.
    user,
    /// The agent that started this one, as its subagent.
    parent,
    /// One of this agent's own subagents, reporting or messaging it. The
    /// sender frames the text, as `subagent/reports.zig` does.
    child,
};

pub const UserTurn = struct {
    text: []u8,
    images: []ImageAttachment = &.{},
    /// Durable join key for manager-owned child work. This is metadata only;
    /// model projections continue to use `text` and `images` exclusively.
    work_id: ?[]u8 = null,
    /// Who wrote the message that opened the turn. Only the user's counts as
    /// a request of the user's, for the reviewer and every later turn.
    author: MessageAuthor = .user,
    /// When the message was sent, in Unix milliseconds, as a saved session's
    /// line holding it says; 0 when unknown. For display only: nothing saves
    /// it, and the model never sees it.
    sent_at_ms: i64 = 0,
    /// In-memory only: links to `input_accepted` so `Session.writePieces`
    /// appends `input_delivered` in the same batch; never written into item JSON.
    input_id: ?u64 = null,
};

/// Borrows both strings; use dupeProviderReplay/freeProviderReplay for ownership.
pub const ProviderReplay = struct {
    pub const max_bytes: usize = 4 * 1024 * 1024;
    /// The longest model ID a replay keeps. A replay keeps the model fx sent,
    /// which settings and custom connections allow up to
    /// `durable_model.max_bytes`. The rule stays `ConversationIdentity`'s,
    /// because a subagent override may hold control bytes and older sessions
    /// must still load.
    pub const max_source_model_bytes: usize = durable_model.max_bytes;
    /// Joins distinct provider messages in assistant content. Replayed text
    /// spans exclude it, so each message returns to its provider unchanged.
    pub const message_separator = "\n\n";
    /// The `custom` part kind of OpenAI's compaction item, which later
    /// requests send back whole.
    pub const openai_compaction_kind = "openai.compaction";
    source: @import("../config/model_provider.zig").ProviderSelection,
    parts_json: []const u8,

    pub fn matches(self: ProviderReplay, source: @import("../config/model_provider.zig").ProviderSelection) bool {
        return self.source.provider.same_authority(source.provider) and std.mem.eql(u8, self.source.model, source.model);
    }
};

pub fn dupeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) !ProviderReplay {
    const model = try alloc.dupe(u8, value.source.model);
    errdefer alloc.free(model);
    const parts = try alloc.dupe(u8, value.parts_json);
    return .{ .source = .{ .provider = value.source.provider, .model = model }, .parts_json = parts };
}

pub fn freeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) void {
    alloc.free(value.source.model);
    alloc.free(value.parts_json);
}

pub const ChatMessage = struct {
    role: ChatRole,
    content: ?[]const u8 = null,
    images: []const ImageAttachment = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    provider_replay: ?ProviderReplay = null,
    tool_result_status: ?PersistedToolStatus = null,
    tool_result_memory: ?ToolResultMemory = null,
    /// When a tool result was made: when the turn took it, or the time its
    /// saved result recorded. Every rebuild of the turn's execution keeps it
    /// (`execution_memory.buildNormalChatExecutionMemory`), so a rebuilt turn
    /// encodes the same bytes each time. Null stamps the result when it is
    /// rebuilt (`tests/tla/session/TurnStream.tla` StampIsBirth).
    tool_result_created_at_ms: ?i64 = null,
    permission_feedback: bool = false,
    /// A person's opening prompt, not a report or a resume note. Only for
    /// request presentation, never permission authority or saved data.
    human_prompt: bool = false,
    /// Who wrote the message that opened a turn (`context_origin =
    /// .user_turn`). Another agent's report or message is not the user's
    /// words: a compaction summarizes it instead of keeping it word for
    /// word. In-memory only; never sent to a provider or saved.
    author: MessageAuthor = .user,
    /// Checkpoint steering text has already had its envelope removed.
    restored_steering: bool = false,
    /// A message fx sent the model on its own, as plain user text: a prompt
    /// to a turn that stopped without a final answer, a tool's notice, or a
    /// Stop hook's message to continue. A save of the turn keeps it in the
    /// steering list inside a marker (`recovery_prompt.saved`), and a
    /// restored one comes back with this flag and the bare text.
    recovery_prompt: bool = false,
    /// A `.system` message fx added after the conversation started, which
    /// only the messages lane carries (D93). Plain text content only.
    context_note: bool = false,
    /// The instruction files a context note delivers. Borrowed; never sent
    /// to a provider.
    context_note_sources: []const ContextNoteSource = &.{},
    // Source provenance for compaction, never permission authority.
    context_origin: enum { ordinary, user_turn, handoff } = .ordinary,
    standalone_response: bool = false,
    /// Ends a stable run of system instructions that a provider may cache on
    /// its own. Set only by `appendStablePromptContext` in
    /// `src/core/agent/runtime/orchestrator.zig`. The Gateway request writer
    /// turns it into an explicit cache marker when the request asks for
    /// prompt caching and the model honors such markers, and ignores it
    /// otherwise.
    cache_breakpoint: bool = false,
    /// In-memory only: links steering to `input_accepted` until persisted into
    /// `PersistedSteering.input_id`. Never sent to providers or written to JSON.
    input_id: ?u64 = null,
    /// In-memory only: this message's index in the request before the
    /// request's own projection merged, dropped, or rewrote any message, so a
    /// provider compaction finds where the sent request's compacted turns
    /// end. Never sent to providers or written to JSON.
    request_source: ?u32 = null,
    /// What a request to any model but the replay's own sends in place of
    /// this message, as a user message: fx's exact text of the turns a
    /// provider's compaction block stands for, which only the model that
    /// wrote it can read (`tests/tla/compaction/ProviderCompaction.tla` Wire).
    replay_fallback: ?[]const u8 = null,
    /// On a turn's first user message, for a model that takes effort changes
    /// as messages: the update the turn sent, which the Gateway request
    /// writer prints right before this message (D106).
    effort_update: ?ReasoningEffort = null,
    /// The user's own answer to a question fx asked, which the security
    /// review and compaction take as the user's words. Set from the call
    /// that ran and its result (`isUserAnswer`), where the result is made and
    /// where a saved turn is rebuilt, so a question asked through toolbox
    /// counts too and fx's note for a cancelled question never does. Never
    /// saved or sent to a provider.
    user_answer: bool = false,
    /// Authoritative source of an answered `ask_user_question` result for the
    /// security reviewer (`userAnswerSource`). Never saved or sent to a provider.
    user_answer_source: ?UserAnswerSource = null,
};

/// Where the security reviewer reads an `ask_user_question` result's full
/// bytes, independent of what the model saw (`tests/tla/auto_classifier/ResultViewsTrust.tla`).
pub const UserAnswerSource = union(enum) {
    /// Complete uncut canonical JSON in memory (live saved, live `--no-save`, or restored whole).
    text: []const u8,
    /// Resumed behind a preview: full copy lives in the session's result store under `handle`.
    stored: struct { handle: []const u8, bytes: usize },
};

/// The tool that asks the user questions.
pub const user_question_tool_name = "ask_user_question";

/// The answered questions in a question tool's result, in its order. Null for
/// any other text, such as fx's note that the user cancelled the question or
/// that no one could answer it. Only the answers must be there; a missing
/// question reads as empty. fx writes each question and answer as a JSON
/// string (`question_answer.encodeJson`), so a list with one as an array of
/// numbers is no answer list. The strings borrow `output` or `arena`.
pub fn answeredQuestions(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!?[]const QuestionAnswer {
    return json_decode.text_only.parseFromSliceLeaky([]const QuestionAnswer, arena, output, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// The user's answers in a question tool's result (`answeredQuestions`). The
/// answers borrow `output` or `arena`.
pub fn questionAnswers(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!?[]const []const u8 {
    const pairs = try answeredQuestions(arena, output) orelse return null;
    const answers = try arena.alloc([]const u8, pairs.len);
    for (answers, pairs) |*answer, pair| answer.* = pair.answer;
    return answers;
}

/// Whether a result with `provenance`, `status`, and `output` is the user's own
/// answer to a question fx asked: one that lists the user's answers
/// (`questionAnswers`) from a local execution (`provenance == .fx_local`).
/// `ran_tool` is the tool that ran: for a toolbox run, the one it carries,
/// not `toolbox`, the name its result goes back under.
pub fn isUserAnswer(
    alloc: std.mem.Allocator,
    ran_tool: []const u8,
    provenance: ToolExecutionProvenance,
    status: ?PersistedToolStatus,
    output: []const u8,
) std.mem.Allocator.Error!bool {
    if (provenance != .fx_local or !std.mem.eql(u8, ran_tool, user_question_tool_name) or status == .failure) return false;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    return try answeredQuestions(scratch.allocator(), output) != null;
}

/// Resolves the reviewer's authoritative source for an `ask_user_question`
/// result executed locally by fx without coupling trust to model-view
/// truncation. Borrows `content` or `memory`.
pub fn userAnswerSource(
    alloc: std.mem.Allocator,
    ran_tool: []const u8,
    provenance: ToolExecutionProvenance,
    status: ?PersistedToolStatus,
    content: []const u8,
    memory: ?ToolResultMemory,
) std.mem.Allocator.Error!?UserAnswerSource {
    if (provenance != .fx_local or !std.mem.eql(u8, ran_tool, user_question_tool_name) or status == .failure) return null;
    if (memory) |info| {
        if (info.user_answer_text) |raw| return .{ .text = raw };
    }
    if (try isUserAnswer(alloc, ran_tool, provenance, status, content)) return .{ .text = content };
    if (memory) |info| {
        if (info.truncated) {
            if (info.output_handle) |handle| {
                return .{ .stored = .{ .handle = handle, .bytes = info.stored_output_bytes } };
            }
        }
    }
    return null;
}

test "only a question's listed answers are the user's answer" {
    const alloc = std.testing.allocator;
    const answered = "[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"}]";
    try std.testing.expect(try isUserAnswer(alloc, "ask_user_question", .fx_local, .success, answered));
    try std.testing.expect(try isUserAnswer(alloc, "ask_user_question", .fx_local, null, answered));
    try std.testing.expect(!try isUserAnswer(alloc, "ask_user_question", .provider_executed, .success, answered));
    try std.testing.expect(!try isUserAnswer(alloc, "ask_user_question", .provider_executed, null, answered));
    try std.testing.expect(!try isUserAnswer(alloc, "ask_user_question", .fx_local, .failure, answered));
    try std.testing.expect(!try isUserAnswer(alloc, "toolbox", .fx_local, .success, answered));
    try std.testing.expect(!try isUserAnswer(alloc, "shell", .fx_local, .success, answered));
    const stored_memory: ToolResultMemory = .{ .output_handle = "answers-1", .stored_output_bytes = answered.len, .truncated = true, .user_answer_text = answered };
    try std.testing.expect(try userAnswerSource(alloc, "ask_user_question", .provider_executed, .success, answered, stored_memory) == null);
    try std.testing.expectEqual(ToolExecutionProvenance.fx_local, (ToolCall{ .id = "1", .name = "ask_user_question", .arguments_json = "{}" }).executionProvenance());
    try std.testing.expectEqual(ToolExecutionProvenance.provider_executed, (ToolCall{ .id = "2", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed }).executionProvenance());
    try std.testing.expectEqual(ToolExecutionProvenance.provider_executed, (ToolCall{ .id = "3", .name = "ask_user_question", .arguments_json = "{}", .provider_result = answered }).executionProvenance());
    // fx's own notes, which the question tool returns as a success.
    for ([_][]const u8{
        "(user cancelled the question)",
        "(ask_user_question is only available in the interactive shell; ask the user freeform instead)",
        "(ask_user_question: invalid arguments; provide {questions})",
        "[{\"question\":\"Choose next step?\"}]",
    }) |note| try std.testing.expect(!try isUserAnswer(alloc, "ask_user_question", .fx_local, .success, note));
}

test "seeded fuzz: provider-executed provenance never yields a user answer or source" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5f201225);
    const rand = prng.random();
    const names = [_][]const u8{ user_question_tool_name, "toolbox", "exa_search", "" };
    const statuses = [_]?PersistedToolStatus{ .success, .failure, null };
    const samples = [_][]const u8{
        "[{\"question\":\"Q?\",\"answer\":\"A\"}]",
        "[{\"answer\":\"A\"}]",
        "[]",
        "not json",
        "[{\"question\":\"Q?\",\"answer\":\"",
    };
    for (0..500) |_| {
        var buf: [256]u8 = undefined;
        const output = if (rand.boolean()) samples[rand.uintLessThan(usize, samples.len)] else blk: {
            const len = rand.intRangeAtMost(usize, 0, buf.len);
            rand.bytes(buf[0..len]);
            break :blk buf[0..len];
        };
        const name = names[rand.uintLessThan(usize, names.len)];
        const status = statuses[rand.uintLessThan(usize, statuses.len)];
        const memory: ?ToolResultMemory = if (rand.boolean()) .{
            .output_handle = if (rand.boolean()) "h-1" else null,
            .stored_output_bytes = output.len,
            .truncated = rand.boolean(),
            .user_answer_text = if (rand.boolean()) output else null,
        } else null;
        try std.testing.expect(!try isUserAnswer(alloc, name, .provider_executed, status, output));
        try std.testing.expect(try userAnswerSource(alloc, name, .provider_executed, status, output, memory) == null);
    }
}

/// The most bytes of an input that `fuzzAnsweredQuestions` reads. A saved input past it
/// reads as empty.
const question_answers_saved_buffer_bytes = 2048;

fn fuzzAnsweredQuestions(_: void, smith: *std.testing.Smith) !void {
    var buffer: [question_answers_saved_buffer_bytes]u8 = undefined;
    const output = buffer[0..@intCast(smith.slice(&buffer))];
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const pairs = try answeredQuestions(arena_state.allocator(), output);
    // A local result is the user's answer exactly when it lists answers.
    try std.testing.expectEqual(pairs != null, try isUserAnswer(std.testing.allocator, user_question_tool_name, .fx_local, .success, output));
    // A provider-executed result never counts as the user's answer or source.
    try std.testing.expect(!try isUserAnswer(std.testing.allocator, user_question_tool_name, .provider_executed, .success, output));
    try std.testing.expect(!try isUserAnswer(std.testing.allocator, user_question_tool_name, .provider_executed, null, output));
    try std.testing.expect(try userAnswerSource(std.testing.allocator, user_question_tool_name, .provider_executed, .success, output, .{
        .output_handle = "answers-1",
        .stored_output_bytes = output.len,
        .truncated = true,
        .user_answer_text = output,
    }) == null);
    // What lists answers holds text, as fx writes it.
    for (pairs orelse &.{}) |pair| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(pair.question));
        try std.testing.expect(std.unicode.utf8ValidateSlice(pair.answer));
    }
}

test "a question's saved result lists answers that are text, or none, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzAnsweredQuestions, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"}]",
            "[{\"answer\":\"Run tests\"}]",
            "[]",
            "(user cancelled the question)",
            // Text as an array of numbers, which fx never writes, and an
            // escape of half a surrogate pair.
            "[{\"question\":\"Ship?\",\"answer\":[121,101,115]}]",
            "[{\"answer\":[255]}]",
            "[{\"answer\":\"\\ud800\"}]",
        }) ++ @import("fuzz_corpus").question_answers_saved.*),
    });
}

test "every saved input of the question_answers_saved fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").question_answers_saved, question_answers_saved_buffer_bytes);
}

test "a question's result gives each question with its answer, in order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pairs = (try answeredQuestions(arena, "[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"},{\"question\":\"When may I push?\",\"answer\":\"only after CI is green\"}]")).?;
    try std.testing.expectEqual(@as(usize, 2), pairs.len);
    try std.testing.expectEqualStrings("Choose next step?", pairs[0].question);
    try std.testing.expectEqualStrings("Run tests", pairs[0].answer);
    try std.testing.expectEqualStrings("When may I push?", pairs[1].question);
    try std.testing.expectEqualStrings("only after CI is green", pairs[1].answer);
    const unasked = (try answeredQuestions(arena, "[{\"answer\":\"Run tests\"}]")).?;
    try std.testing.expectEqualStrings("", unasked[0].question);
    try std.testing.expect(try answeredQuestions(arena, "(user cancelled the question)") == null);
    // A question that is not a string makes the text no answer list.
    try std.testing.expect(try answeredQuestions(arena, "[{\"question\":5,\"answer\":\"Run tests\"}]") == null);
    // So does a question or an answer as an array of numbers, which fx never
    // writes: "yes", a byte that is not UTF-8, and "Ship?".
    for ([_][]const u8{
        "[{\"question\":\"Ship?\",\"answer\":[121,101,115]}]",
        "[{\"answer\":[255]}]",
        "[{\"question\":[83,104,105,112,63],\"answer\":\"yes\"}]",
    }) |text| {
        try std.testing.expect(try answeredQuestions(arena, text) == null);
        try std.testing.expect(try questionAnswers(arena, text) == null);
        try std.testing.expect(!try isUserAnswer(std.testing.allocator, "ask_user_question", .fx_local, .success, text));
    }
    // An empty list is a list of no answers.
    try std.testing.expectEqual(@as(usize, 0), (try answeredQuestions(arena, "[]")).?.len);
    // A full batch of 20 reads whole, in order.
    var full: std.Io.Writer.Allocating = .init(arena);
    try full.writer.writeByte('[');
    for (0..20) |n| try full.writer.print("{s}{{\"question\":\"Q{d}?\",\"answer\":\"A{d}\"}}", .{ if (n == 0) "" else ",", n, n });
    try full.writer.writeByte(']');
    const batch = (try answeredQuestions(arena, full.written())).?;
    try std.testing.expectEqual(@as(usize, 20), batch.len);
    try std.testing.expectEqualStrings("Q19?", batch[19].question);
    try std.testing.expectEqualStrings("A19", batch[19].answer);
}

/// Returns a caller-owned shallow projection only when incompatible replay exists.
pub fn projectProviderReplay(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    source: @import("../config/model_provider.zig").ProviderSelection,
) !?[]ChatMessage {
    var projected: ?[]ChatMessage = null;
    errdefer if (projected) |owned| alloc.free(owned);
    for (messages, 0..) |message, index| {
        const replay = message.provider_replay orelse continue;
        if (replay.matches(source)) continue;
        if (projected == null) projected = try alloc.dupe(ChatMessage, messages);
        projected.?[index].provider_replay = null;
        if (message.replay_fallback) |text| projected.?[index] = .{ .role = .user, .content = text, .context_origin = message.context_origin };
    }
    return projected;
}

test "a compaction block another model cannot read goes as fx's text of the same turns" {
    const alloc = std.testing.allocator;
    const writer = @import("../config/model_provider.zig").ProviderSelection{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "block summary", .provider_replay = .{ .source = writer, .parts_json = "[]" }, .replay_fallback = "fx's exact text", .context_origin = .handoff },
        .{ .role = .user, .content = "next" },
    };
    try std.testing.expect(try projectProviderReplay(alloc, &messages, writer) == null);
    const projected = (try projectProviderReplay(alloc, &messages, .{ .provider = .gateway, .model = "openai/gpt-6.1-sol" })).?;
    defer alloc.free(projected);
    try std.testing.expectEqual(ChatRole.user, projected[0].role);
    try std.testing.expectEqualStrings("fx's exact text", projected[0].content.?);
    try std.testing.expect(projected[0].provider_replay == null);
    try std.testing.expectEqualStrings("next", projected[1].content.?);
}

test "provider replay projection preserves matching origin and excludes other routes" {
    const alloc = std.testing.allocator;
    const source = @import("../config/model_provider.zig").ProviderSelection{ .provider = .gateway, .model = "model" };
    const messages = [_]ChatMessage{.{ .role = .assistant, .content = "answer", .provider_replay = .{ .source = source, .parts_json = "[]" } }};
    try std.testing.expect(try projectProviderReplay(alloc, &messages, source) == null);
    for ([_]@import("../config/model_provider.zig").ProviderSelection{
        .{ .provider = .codex, .model = "model" },
        .{ .provider = .grok, .model = "model" },
        .{ .provider = .gateway, .model = "different" },
    }) |other| {
        const projected = (try projectProviderReplay(alloc, &messages, other)).?;
        defer alloc.free(projected);
        try std.testing.expect(projected[0].provider_replay == null);
        try std.testing.expectEqualStrings("answer", projected[0].content.?);
        try std.testing.expect(messages[0].provider_replay != null);
        try std.testing.expect(try projectProviderReplay(alloc, projected, other) == null);
    }
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(a: std.mem.Allocator) !void {
            const input = [_]ChatMessage{.{ .role = .assistant, .provider_replay = .{ .source = .{ .provider = .gateway, .model = "model" }, .parts_json = "[]" } }};
            const projected = (try projectProviderReplay(a, &input, .{ .provider = .codex, .model = "model" })).?;
            defer a.free(projected);
            const copy = try dupeProviderReplay(a, input[0].provider_replay.?);
            defer freeProviderReplay(a, copy);
        }
    }.check, .{});
}

/// A reply's provider token counts, owned by the session's usage record.
pub const Usage = session_usage.Usage;

/// Absolute per-turn token totals. Input covers only user-submitted prompt text
/// and stays estimated; output may become exact from provider usage.
pub const TurnTokenProgress = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    input_exact: bool = true,
    output_exact: bool = true,
};

pub const ToolUsage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    web_search_requests: u32 = 0,
};

pub const TurnSummary = struct {
    started_at_ms: i64 = 0,
    completed_at_ms: i64 = 0,
    thinking_duration_ms: u64 = 0,
    turn_duration_ms: u64 = 0,
    token_progress: TurnTokenProgress = .{},
};

pub const ProviderFinishReason = enum {
    stop,
    length,
    content_filter,
    tool_calls,
    provider_error,
    other,

    pub fn parse_unified(raw: []const u8) ?ProviderFinishReason {
        if (std.mem.eql(u8, raw, "stop")) return .stop;
        if (std.mem.eql(u8, raw, "length")) return .length;
        if (std.mem.eql(u8, raw, "content-filter")) return .content_filter;
        if (std.mem.eql(u8, raw, "tool-calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "error")) return .provider_error;
        if (std.mem.eql(u8, raw, "other")) return .other;
        return null;
    }

    pub fn parse_legacy(raw: []const u8) ?ProviderFinishReason {
        if (std.mem.eql(u8, raw, "tool_calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "content_filter")) return .content_filter;
        return parse_unified(raw);
    }

    pub fn label(self: ProviderFinishReason) []const u8 {
        return switch (self) {
            .stop => "stop",
            .length => "length",
            .content_filter => "content-filter",
            .tool_calls => "tool-calls",
            .provider_error => "error",
            .other => "other",
        };
    }
};

/// The provider's own finish reason behind the unified one, such as Gemini's
/// `UNEXPECTED_TOOL_CALL` behind `other`. Kept inline so a completion owns no
/// more memory: a byte outside printable ASCII becomes `?`, and the copy stops
/// at `capacity` bytes. Empty when the provider sent none.
pub const ProviderFinishRaw = struct {
    pub const capacity = 48;

    bytes: [capacity]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(raw: []const u8) ProviderFinishRaw {
        var result: ProviderFinishRaw = .{};
        const kept = raw[0..@min(raw.len, capacity)];
        for (kept, result.bytes[0..kept.len]) |byte, *out| {
            out.* = if (byte >= 0x21 and byte <= 0x7e) byte else '?';
        }
        result.len = @intCast(kept.len);
        return result;
    }

    pub fn slice(self: *const ProviderFinishRaw) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Gemini's stop reason for a function call it could not write, which the AI
/// SDK reports as the finish `error`.
pub const malformed_function_call_reason = "MALFORMED_FUNCTION_CALL";

/// Whether a reply ended because the provider could not read the model's tool
/// call. The reply's calls never ran, and the same request can fail the same
/// way, so fx gives the model feedback instead of a plain resend.
pub fn isMalformedToolCallFinish(
    finish_reason: ?ProviderFinishReason,
    finish_reason_raw: ProviderFinishRaw,
) bool {
    const reason = finish_reason orelse return false;
    return reason == .provider_error and
        std.mem.eql(u8, finish_reason_raw.slice(), malformed_function_call_reason);
}

test "only a provider error named MALFORMED_FUNCTION_CALL is a malformed tool call" {
    const malformed = ProviderFinishRaw.init("MALFORMED_FUNCTION_CALL");
    try std.testing.expect(isMalformedToolCallFinish(.provider_error, malformed));
    try std.testing.expect(!isMalformedToolCallFinish(.other, malformed));
    try std.testing.expect(!isMalformedToolCallFinish(.stop, malformed));
    try std.testing.expect(!isMalformedToolCallFinish(null, malformed));
    try std.testing.expect(!isMalformedToolCallFinish(.provider_error, ProviderFinishRaw.init("provider_error")));
    try std.testing.expect(!isMalformedToolCallFinish(.provider_error, ProviderFinishRaw.init("malformed_function_call")));
    try std.testing.expect(!isMalformedToolCallFinish(.provider_error, ProviderFinishRaw.init("MALFORMED_FUNCTION_CALL_X")));
    try std.testing.expect(!isMalformedToolCallFinish(.provider_error, ProviderFinishRaw.init("")));
}

test "provider finish raw keeps a bounded printable copy" {
    try std.testing.expectEqualStrings("UNEXPECTED_TOOL_CALL", ProviderFinishRaw.init("UNEXPECTED_TOOL_CALL").slice());
    try std.testing.expectEqualStrings("", ProviderFinishRaw.init("").slice());
    try std.testing.expectEqualStrings("A?B?C??", ProviderFinishRaw.init("A\x07B C\xc3\xa9").slice());
    const long = ProviderFinishRaw.init(text_utils.repeat("X", 100));
    try std.testing.expectEqualStrings(text_utils.repeat("X", ProviderFinishRaw.capacity), long.slice());
}

/// The most bytes of an input that `fuzzProviderFinishRaw` reads. A saved input past it
/// reads as empty.
const provider_finish_raw_buffer_bytes = 256;

fn fuzzProviderFinishRaw(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buffer: [provider_finish_raw_buffer_bytes]u8 = undefined;
    const input_len: usize = @intCast(smith.slice(&input_buffer));
    const input = input_buffer[0..input_len];
    const raw = ProviderFinishRaw.init(input);
    const kept = raw.slice();
    try std.testing.expectEqual(@min(input.len, ProviderFinishRaw.capacity), kept.len);
    for (kept, input[0..kept.len]) |byte, source| {
        try std.testing.expect(byte >= 0x21 and byte <= 0x7e);
        try std.testing.expectEqual(if (source >= 0x21 and source <= 0x7e) source else '?', byte);
    }
    // Only the exact reason marks a malformed tool call: a longer one cut to
    // the capacity, or one whose unprintable bytes became '?', does not.
    try std.testing.expectEqual(
        std.mem.eql(u8, input, malformed_function_call_reason),
        isMalformedToolCallFinish(.provider_error, raw),
    );
    try std.testing.expect(!isMalformedToolCallFinish(.other, raw));
}

test "fuzz provider finish raw" {
    try std.testing.fuzz({}, fuzzProviderFinishRaw, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "UNEXPECTED_TOOL_CALL",
            "MALFORMED_FUNCTION_CALL",
            "",
            "BAD\x07REASON",
            "\xc3\xa9 \x00\xff",
        }) ++ @import("fuzz_corpus").provider_finish_raw.*),
    });
}

test "every saved input of the provider_finish_raw fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").provider_finish_raw, provider_finish_raw_buffer_bytes);
}

pub const ProviderFailureCause = enum {
    gateway_stream_timeout,
    non_retryable,
    rate_limited,
    /// A provider error whose error event gave neither a code nor a usable
    /// HTTP status, so fx cannot tell whether a resend can succeed.
    uncoded_error,
    /// A stream that finished with an error that no error event explained.
    unexplained_error_finish,
    /// The provider removed the request's compaction block, which it cannot
    /// send, and said so only in a warning when the stream started
    /// (vercel/ai#26605). fx stopped reading before any output.
    removed_compaction_block,
};

pub const ProviderServiceTier = enum {
    standard,
    flex,
    priority,
    ultrafast,

    pub fn parse(raw: []const u8) ?ProviderServiceTier {
        if (std.mem.eql(u8, raw, "default") or std.mem.eql(u8, raw, "standard")) return .standard;
        if (std.mem.eql(u8, raw, "priority") or std.mem.eql(u8, raw, "fast")) return .priority;
        if (std.mem.eql(u8, raw, "flex")) return .flex;
        if (std.mem.eql(u8, raw, "ultrafast")) return .ultrafast;
        return null;
    }
};

test "Provider service tier parser recognizes Gateway tiers" {
    const cases = [_]struct {
        raw: []const u8,
        expected: ?ProviderServiceTier,
    }{
        .{ .raw = "default", .expected = .standard },
        .{ .raw = "standard", .expected = .standard },
        .{ .raw = "priority", .expected = .priority },
        .{ .raw = "fast", .expected = .priority },
        .{ .raw = "flex", .expected = .flex },
        .{ .raw = "ultrafast", .expected = .ultrafast },
        .{ .raw = "unknown", .expected = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, ProviderServiceTier.parse(case.raw));
    }
}

pub const ModelCompletion = struct {
    content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    generation_id: ?[]const u8 = null,
    /// Owned gateway provider slug that actually served the request (the
    /// gateway's routing finalProvider/resolvedProvider). Null when the
    /// provider did not report routing metadata.
    resolved_provider: ?[]const u8 = null,
    /// Owned name of the model the reply said answered, from a custom
    /// connection's reply (`config/served_model.zig` `fromReply`). Null when
    /// the reply named none or the requested model.
    served_model: ?[]const u8 = null,
    routed_model: ?[]const u8 = null,
    /// AI Gateway skipped Token Pass for this request because the team's
    /// Token Pass is used up for now, so AI Gateway credit paid for the reply
    /// (`token_pass.skippedAsUsedUp`).
    token_pass_used_up: bool = false,
    /// Gateway-applied service tier. Null when the provider did not confirm it.
    service_tier: ?ProviderServiceTier = null,
    /// Gateway generation or resolved-model metadata was malformed or conflicting.
    generation_metadata_invalid: bool = false,
    /// An earlier delivery may have billed outside this generation identity.
    delivery_ambiguous: bool = false,
    provider_result_identity_failure: ?ProviderResultIdentityFailure = null,
    provider_failure_cause: ?ProviderFailureCause = null,
    /// The provider's own words for the failure, at most
    /// `provider_failure_detail_max_bytes`.
    provider_failure_detail: ?[]const u8 = null,
    /// Provider-owned opaque response items for the next stateless request in this turn.
    provider_state_json: ?[]const u8 = null,
    finish_reason: ?ProviderFinishReason = null,
    /// The provider's own reason for `finish_reason`, for notices and traces.
    finish_reason_raw: ProviderFinishRaw = .{},
    usage: Usage = .{},
    /// Prompt token count of the first request when the provider automatically
    /// continued one reply across multiple hops (for example Gemini 4 long
    /// decode via `initialPromptTokenCount`). Kept separate from
    /// `usage.input_tokens`, which stays the summed billed total.
    initial_input_tokens: ?u64 = null,
    /// What the reply says the request cost. Only AI Gateway's stream
    /// decoder sets it (`src/gateway/gateway_charge.zig`).
    price: session_usage.Price = .unavailable,

    /// Prompt token count for context-window sizing and calibration: prefers
    /// `initial_input_tokens` when `continuedInitialInputTokens` accepts it
    /// (`1 <= initial < usage.input_tokens`), else falls back to
    /// `usage.input_tokens`.
    pub fn calibrationInputTokens(self: *const ModelCompletion) ?u64 {
        return continuedInitialInputTokens(self.initial_input_tokens, self.usage.input_tokens) orelse self.usage.input_tokens;
    }

    /// Usage projected for the context meter (`deps.report_usage`): replaces
    /// the summed billed `input_tokens` with `calibrationInputTokens()` so a
    /// continued reply does not inflate displayed context occupancy, and clears
    /// `cache_read_tokens` and `cache_write_tokens` when `input_tokens` changes
    /// so `Usage` keeps its cached-within-input invariant.
    pub fn contextUsage(self: *const ModelCompletion) Usage {
        var projected = self.usage;
        projected.input_tokens = self.calibrationInputTokens();
        if (projected.input_tokens != self.usage.input_tokens) {
            projected.cache_read_tokens = null;
            projected.cache_write_tokens = null;
        }
        return projected;
    }

    /// The request as fx records it. A reply whose generation metadata
    /// conflicts is recorded without an id: its first frame can name an
    /// earlier request's generation, whose record it would replace
    /// (`tests/tla/gateway_charge/GatewayCharge.tla` TrustedId).
    pub fn receipt(self: *const ModelCompletion) session_usage.Receipt {
        const id = if (self.generation_metadata_invalid) null else self.generation_id;
        return .init(self.usage, self.price, id);
    }
};

/// Returns `initial` only when both `initial` and `total` are reported and
/// `1 <= initial < total`. When `initial == total`, the single-hop total
/// already carries the exact prompt token count.
pub fn continuedInitialInputTokens(initial: ?u64, total: ?u64) ?u64 {
    const first = initial orelse return null;
    const summed = total orelse return null;
    if (first == 0 or first >= summed) return null;
    return first;
}

test "a reply with conflicting generation metadata is recorded without its id" {
    var completion: ModelCompletion = .{ .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", .usage = .{ .input_tokens = 3 } };
    const trusted = completion.receipt().reply("gateway", .metered);
    try std.testing.expectEqualStrings("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV", trusted.source.?.request_id.?);

    completion.generation_metadata_invalid = true;
    const conflicting = completion.receipt().reply("gateway", .metered);
    try std.testing.expect(conflicting.source.?.request_id == null);
    try std.testing.expectEqual(@as(?u64, 3), conflicting.usage.input_tokens);
}

test "continued completion calibrates and projects context usage from initial_input_tokens while keeping receipt billed total" {
    const completion: ModelCompletion = .{
        .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .usage = .{
            .input_tokens = 91_394,
            .output_tokens = 67_110,
            .cache_read_tokens = 70_000,
            .cache_write_tokens = 5_000,
            .reasoning_tokens = 66_991,
        },
        .initial_input_tokens = 13_600,
    };
    try std.testing.expectEqual(@as(?u64, 13_600), completion.calibrationInputTokens());
    const context = completion.contextUsage();
    try std.testing.expectEqual(@as(?u64, 13_600), context.input_tokens);
    try std.testing.expectEqual(@as(?u64, 67_110), context.output_tokens);
    try std.testing.expectEqual(@as(?u64, null), context.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, null), context.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 66_991), context.reasoning_tokens);
    // Billed receipt preserves summed input_tokens and cache counts.
    const billed = completion.receipt().reply("gateway", .metered).usage;
    try std.testing.expectEqual(@as(?u64, 91_394), billed.input_tokens);
    try std.testing.expectEqual(@as(?u64, 70_000), billed.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 5_000), billed.cache_write_tokens);

    // Unchanged input_tokens (single hop or equal initial) preserves cache counts.
    const unchanged: ModelCompletion = .{
        .usage = .{ .input_tokens = 13_600, .cache_read_tokens = 10_000, .cache_write_tokens = 500 },
        .initial_input_tokens = 13_600,
    };
    try std.testing.expectEqual(@as(?u64, null), continuedInitialInputTokens(13_600, 13_600));
    try std.testing.expectEqual(@as(?u64, 13_600), unchanged.calibrationInputTokens());
    try std.testing.expectEqual(@as(?u64, 10_000), unchanged.contextUsage().cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 500), unchanged.contextUsage().cache_write_tokens);

    // Invalid, equal, or unbounded (total == null / total == 0) initial counts fall back to total.
    try std.testing.expectEqual(@as(?u64, 91_394), (ModelCompletion{ .usage = .{ .input_tokens = 91_394 }, .initial_input_tokens = 0 }).calibrationInputTokens());
    try std.testing.expectEqual(@as(?u64, 91_394), (ModelCompletion{ .usage = .{ .input_tokens = 91_394 }, .initial_input_tokens = 91_395 }).calibrationInputTokens());
    try std.testing.expectEqual(@as(?u64, 0), (ModelCompletion{ .usage = .{ .input_tokens = 0 }, .initial_input_tokens = 13_600 }).calibrationInputTokens());
    try std.testing.expectEqual(@as(?u64, null), (ModelCompletion{ .usage = .{}, .initial_input_tokens = 13_600 }).calibrationInputTokens());
    try std.testing.expectEqual(@as(?u64, null), (ModelCompletion{ .usage = .{}, .initial_input_tokens = 0 }).calibrationInputTokens());
}

pub fn validGatewayGenerationId(id: []const u8) bool {
    if (id.len != 30 or !std.mem.startsWith(u8, id, "gen_")) return false;
    for (id[4..]) |char| switch (char) {
        '0'...'9', 'A'...'H', 'J'...'K', 'M'...'N', 'P'...'T', 'V'...'Z' => {},
        else => return false,
    };
    return true;
}

pub const validGatewayTeam = @import("gateway_team.zig").valid;

/// The name fx shows for a Vercel team: the slug when it is a valid team
/// name, else the id when it is, else none. A saved login's slug is not
/// checked when it loads, so the refused-login notice, the status view's team
/// (`displayTeam` in `auth_runtime.zig`), and the usage label name a team
/// through here.
pub fn displayGatewayTeam(slug: ?[]const u8, id: ?[]const u8) ?[]const u8 {
    if (slug) |value| if (validGatewayTeam(value)) return value;
    if (id) |value| if (validGatewayTeam(value)) return value;
    return null;
}

test "displayGatewayTeam shows only a valid team name" {
    try std.testing.expectEqualStrings("vercel-labs", displayGatewayTeam("vercel-labs", "team_123").?);
    try std.testing.expectEqualStrings("team_123", displayGatewayTeam("\x1b]2;title\x07\x1b[2J", "team_123").?);
    try std.testing.expectEqualStrings("team_123", displayGatewayTeam("", "team_123").?);
    try std.testing.expectEqualStrings("team_123", displayGatewayTeam(null, "team_123").?);
    try std.testing.expectEqualStrings("team_123", displayGatewayTeam("\xe2\x80\xaeslug", "team_123").?);
    try std.testing.expect(displayGatewayTeam("bad slug", "team a") == null);
    try std.testing.expect(displayGatewayTeam(null, null) == null);
    const longest = text_utils.repeat("a", 128);
    try std.testing.expectEqualStrings(longest, displayGatewayTeam(longest, "team_123").?);
    try std.testing.expectEqualStrings("team_123", displayGatewayTeam(text_utils.repeat("a", 129), "team_123").?);
}

/// The most bytes of an input that `fuzzDisplayGatewayTeam` reads. A saved input past it
/// reads as empty.
const gateway_team_display_buffer_bytes = 192;

fn fuzzDisplayGatewayTeam(_: void, smith: *std.testing.Smith) anyerror!void {
    var slug_buffer: [gateway_team_display_buffer_bytes]u8 = undefined;
    const slug_len: usize = @intCast(smith.slice(&slug_buffer));
    var id_buffer: [192]u8 = undefined;
    const id_len: usize = @intCast(smith.slice(&id_buffer));
    const slug = slug_buffer[0..slug_len];
    const id = id_buffer[0..id_len];
    const shown = displayGatewayTeam(slug, id) orelse {
        try std.testing.expect(!validGatewayTeam(slug) and !validGatewayTeam(id));
        return;
    };
    try std.testing.expect(validGatewayTeam(shown));
    try std.testing.expect(shown.ptr == slug.ptr or shown.ptr == id.ptr);
    for (shown) |byte| try std.testing.expect(byte >= 0x21 and byte <= 0x7e);
}

test "fuzzed team slugs and ids show only a valid team name" {
    const fuzz_seed = @import("fuzz_seed");
    // Each slug with no id, a valid id, and an id with escape bytes.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{.{ .bytes = "team_123" }}, &.{.{ .bytes = "\x1b[2Jteam" }} };
    const seeds = fuzz_seed.slicesThen(.{
        "vercel-labs",
        "",
        "\x1b]2;title\x07\x1b[2J",
        "\xe2\x80\xaeslug",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzDisplayGatewayTeam, &seeds);
    try std.testing.fuzz({}, fuzzDisplayGatewayTeam, .{ .corpus = &(seeds ++ @import("fuzz_corpus").gateway_team_display.*) });
}

test "every saved input of the gateway_team_display fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_team_display, gateway_team_display_buffer_bytes);
}

pub fn validCredentialAccountId(account_id: []const u8) bool {
    if (account_id.len == 0 or account_id.len > 1024) return false;
    for (account_id) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

pub const ProviderCompletionDisposition = enum {
    completed,
    length_limited,
    interrupted,
    provider_failure,
    invalid_completion,
    /// The turn stopped at the agent step limit. No model request has this
    /// disposition: only the step-limit finish passes it, so a host can tell
    /// the stop from every other failed turn.
    step_limited,
    /// The turn ended as failed and fx saved it, so the history holds its
    /// prompt, its tool calls, and the notice. No model request has this
    /// disposition: `TurnFinalizationGuard.finish` sets it for a failed finish
    /// that carries a finished prompt and no disposition of its own, so a host
    /// can tell the turn from one fx left out of the history.
    kept_failure,
};

pub fn hasProviderExecutedCall(tool_calls: []const ToolCall) bool {
    for (tool_calls) |call| {
        if (call.provenance == .provider_executed) return true;
    }
    return false;
}

pub fn allToolCallsProviderExecuted(tool_calls: []const ToolCall) bool {
    if (tool_calls.len == 0) return false;
    for (tool_calls) |call| {
        if (call.provenance != .provider_executed) return false;
    }
    return true;
}

pub fn classifyProviderCompletion(completion: ModelCompletion) ProviderCompletionDisposition {
    const finish_reason = completion.finish_reason orelse return .interrupted;
    return switch (finish_reason) {
        .provider_error, .content_filter => .provider_failure,
        .length => .length_limited,
        .tool_calls => if (completion.tool_calls.len > 0) .completed else .invalid_completion,
        .stop => if (completion.tool_calls.len == 0 or allToolCallsProviderExecuted(completion.tool_calls)) .completed else .invalid_completion,
        .other => if (completion.tool_calls.len == 0) .completed else .invalid_completion,
    };
}

test "provider completion disposition classifies finish reason and tool presence" {
    const call = ToolCall{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
    };
    const cases = [_]struct {
        finish_reason: ?ProviderFinishReason,
        has_tool_calls: bool,
        expected: ProviderCompletionDisposition,
    }{
        .{ .finish_reason = null, .has_tool_calls = false, .expected = .interrupted },
        .{ .finish_reason = null, .has_tool_calls = true, .expected = .interrupted },
        .{ .finish_reason = .provider_error, .has_tool_calls = false, .expected = .provider_failure },
        .{ .finish_reason = .provider_error, .has_tool_calls = true, .expected = .provider_failure },
        .{ .finish_reason = .content_filter, .has_tool_calls = false, .expected = .provider_failure },
        .{ .finish_reason = .content_filter, .has_tool_calls = true, .expected = .provider_failure },
        .{ .finish_reason = .length, .has_tool_calls = false, .expected = .length_limited },
        .{ .finish_reason = .length, .has_tool_calls = true, .expected = .length_limited },
        .{ .finish_reason = .tool_calls, .has_tool_calls = true, .expected = .completed },
        .{ .finish_reason = .tool_calls, .has_tool_calls = false, .expected = .invalid_completion },
        .{ .finish_reason = .stop, .has_tool_calls = true, .expected = .invalid_completion },
        .{ .finish_reason = .other, .has_tool_calls = true, .expected = .invalid_completion },
        .{ .finish_reason = .stop, .has_tool_calls = false, .expected = .completed },
        .{ .finish_reason = .other, .has_tool_calls = false, .expected = .completed },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            classifyProviderCompletion(.{
                .finish_reason = case.finish_reason,
                .tool_calls = if (case.has_tool_calls) &.{call} else &.{},
            }),
        );
    }
}

test "provider completion disposition allows terminal provider-executed tool calls" {
    const provider_call = ToolCall{
        .id = "provider_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "{\"results\":[]}",
        .provenance = .provider_executed,
    };
    const local_call = ToolCall{
        .id = "local_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };
    const mixed_calls = [_]ToolCall{ provider_call, local_call };

    try std.testing.expectEqual(
        ProviderCompletionDisposition.completed,
        classifyProviderCompletion(.{
            .finish_reason = .stop,
            .tool_calls = &.{provider_call},
        }),
    );
    try std.testing.expectEqual(
        ProviderCompletionDisposition.invalid_completion,
        classifyProviderCompletion(.{
            .finish_reason = .stop,
            .tool_calls = &.{local_call},
        }),
    );
    try std.testing.expectEqual(
        ProviderCompletionDisposition.invalid_completion,
        classifyProviderCompletion(.{
            .finish_reason = .stop,
            .tool_calls = &mixed_calls,
        }),
    );
    try std.testing.expectEqual(
        ProviderCompletionDisposition.invalid_completion,
        classifyProviderCompletion(.{
            .finish_reason = .other,
            .tool_calls = &.{provider_call},
        }),
    );
}

test "ProviderFinishReason accepts only the canonical provider domain" {
    const cases = [_]struct {
        raw: []const u8,
        reason: ProviderFinishReason,
    }{
        .{ .raw = "stop", .reason = .stop },
        .{ .raw = "length", .reason = .length },
        .{ .raw = "content-filter", .reason = .content_filter },
        .{ .raw = "tool-calls", .reason = .tool_calls },
        .{ .raw = "error", .reason = .provider_error },
        .{ .raw = "other", .reason = .other },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.reason, ProviderFinishReason.parse_unified(case.raw).?);
        try std.testing.expectEqualStrings(case.raw, case.reason.label());
    }
    try std.testing.expect(ProviderFinishReason.parse_unified("") == null);
    try std.testing.expect(ProviderFinishReason.parse_unified("future-reason") == null);
    try std.testing.expectEqual(ProviderFinishReason.tool_calls, ProviderFinishReason.parse_legacy("tool_calls").?);
    try std.testing.expectEqual(ProviderFinishReason.content_filter, ProviderFinishReason.parse_legacy("content_filter").?);
}

pub const ConversationIdentity = struct {
    pub const max_bytes: usize = 256;
    pub const Failure = enum { empty, too_long, invalid_utf8 };

    pub fn invalidReason(value: []const u8) ?Failure {
        return invalidReasonWithin(value, max_bytes);
    }

    /// `invalidReason` with the caller's byte bound. Only the length changes
    /// with `max`: the empty and UTF-8 checks stay the same.
    pub fn invalidReasonWithin(value: []const u8, max: usize) ?Failure {
        if (value.len == 0) return .empty;
        if (value.len > max) return .too_long;
        if (!std.unicode.utf8ValidateSlice(value)) return .invalid_utf8;
        return null;
    }

    /// A call id of only spaces, tabs, and line ends names no call.
    pub fn isBlank(value: []const u8) bool {
        return std.mem.trim(u8, value, " \t\r\n").len == 0;
    }
};

test "ConversationIdentity's bounded form keeps its three checks at every bound" {
    const oversized: [257]u8 = @splat('m');
    for ([_][]const u8{ "", "\xff", "a", "a\nb", "\x00", " leading" }) |value| {
        try std.testing.expectEqual(ConversationIdentity.invalidReason(value), ConversationIdentity.invalidReasonWithin(value, ConversationIdentity.max_bytes));
    }
    try std.testing.expectEqual(@as(?ConversationIdentity.Failure, .too_long), ConversationIdentity.invalidReasonWithin(&oversized, ConversationIdentity.max_bytes));
    try std.testing.expectEqual(@as(?ConversationIdentity.Failure, null), ConversationIdentity.invalidReasonWithin(&oversized, 1024));
    try std.testing.expectEqual(@as(?ConversationIdentity.Failure, .empty), ConversationIdentity.invalidReasonWithin("", 1024));
    try std.testing.expectEqual(@as(?ConversationIdentity.Failure, .invalid_utf8), ConversationIdentity.invalidReasonWithin("\xff", 1024));
}

pub const AuthoritativeToolAdmission = union(enum) {
    admitted,
    reject_malformed_identity: FinalToolIdentity,
    reject_unstorable_identity: struct {
        field: enum { id, name, provisional_id },
        reason: ConversationIdentity.Failure,
    },
    reject_malformed_provider_result: ProviderResultIdentityFailure,
    reject_malformed_provider_arguments,
    reject_duplicate_identity,
};

pub fn authoritativeToolAdmission(completion: ModelCompletion) AuthoritativeToolAdmission {
    const before_results = admissionBeforeProviderResults(completion);
    if (before_results != .admitted) return before_results;

    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and call.provider_result == null) {
            return .{ .reject_malformed_provider_result = .missing_result };
        }
    }

    return .admitted;
}

/// Every rule of `authoritativeToolAdmission` but that each provider-run
/// call has its result, so a stream can ask it of the calls it read so far
/// while results of later calls may still come.
pub fn admissionBeforeProviderResults(completion: ModelCompletion) AuthoritativeToolAdmission {
    if (completion.provider_result_identity_failure) |failure| {
        return .{ .reject_malformed_provider_result = failure };
    }

    for (completion.tool_calls) |call| {
        const final_identity = if (call.final_identity == .valid and ConversationIdentity.isBlank(call.id))
            FinalToolIdentity.empty
        else
            call.final_identity;
        if (final_identity != .valid) {
            return if (call.provenance == .provider_executed)
                .{ .reject_malformed_provider_result = switch (final_identity) {
                    .absent => .absent,
                    .empty => .empty,
                    .wrong_type => .wrong_type,
                    .valid => unreachable,
                } }
            else
                .{ .reject_malformed_identity = final_identity };
        }
    }

    for (completion.tool_calls, 0..) |call, i| {
        for (completion.tool_calls[0..i]) |prior| {
            if (std.mem.eql(u8, prior.id, call.id)) return .reject_duplicate_identity;
        }
    }

    for (completion.tool_calls) |call| {
        if (ConversationIdentity.invalidReason(call.id)) |reason| {
            return .{ .reject_unstorable_identity = .{ .field = .id, .reason = reason } };
        }
        if (ConversationIdentity.invalidReason(call.name)) |reason| {
            return .{ .reject_unstorable_identity = .{ .field = .name, .reason = reason } };
        }
        if (call.provisional_id) |id| {
            if (ConversationIdentity.invalidReason(id)) |reason| {
                return .{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = reason } };
            }
        }
    }

    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and
            call.argument_integrity == .malformed_json)
        {
            return .reject_malformed_provider_arguments;
        }
    }

    return .admitted;
}

test "authoritative tool admission rejects blank current call ids" {
    for ([_][]const u8{ "", " ", "\t\r\n" }) |id| {
        const calls = [_]ToolCall{.{ .id = id, .name = "read_file", .arguments_json = "{}" }};
        try std.testing.expectEqualDeep(
            AuthoritativeToolAdmission{ .reject_malformed_identity = .empty },
            authoritativeToolAdmission(.{ .tool_calls = &calls }),
        );
    }
}

test "authoritative tool admission rejects unstorable names" {
    const oversized: [257]u8 = @splat('n');
    const cases = [_]struct { value: []const u8, reason: ConversationIdentity.Failure }{
        .{ .value = "", .reason = .empty },
        .{ .value = &oversized, .reason = .too_long },
        .{ .value = "\xff", .reason = .invalid_utf8 },
    };
    for ([_]ToolExecutionProvenance{ .fx_local, .provider_executed }) |provenance| {
        for (cases) |case| {
            const calls = [_]ToolCall{.{ .id = "call", .name = case.value, .arguments_json = "{}", .provenance = provenance, .provider_result = "result" }};
            try std.testing.expectEqualDeep(
                AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .name, .reason = case.reason } },
                authoritativeToolAdmission(.{ .tool_calls = &calls }),
            );
        }
    }
}

test "authoritative tool admission rejects unstorable correlation identities" {
    const oversized: [257]u8 = @splat('i');
    const cases = [_]struct { value: []const u8, reason: ConversationIdentity.Failure }{
        .{ .value = &oversized, .reason = .too_long },
        .{ .value = "\xff", .reason = .invalid_utf8 },
    };
    for (cases) |case| {
        const calls = [_]ToolCall{.{ .id = case.value, .name = "read_file", .arguments_json = "{}" }};
        try std.testing.expectEqualDeep(
            AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .id, .reason = case.reason } },
            authoritativeToolAdmission(.{ .tool_calls = &calls }),
        );
        const provisional = [_]ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = "{}", .provisional_id = case.value }};
        try std.testing.expectEqualDeep(
            AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = case.reason } },
            authoritativeToolAdmission(.{ .tool_calls = &provisional }),
        );
    }
    const empty_provisional = [_]ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = "{}", .provisional_id = "" }};
    try std.testing.expectEqualDeep(
        AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = .empty } },
        authoritativeToolAdmission(.{ .tool_calls = &empty_provisional }),
    );
}

test "authoritative tool admission preserves bounded canonical identity formats" {
    const boundary: [256]u8 = @splat('i');
    const unicode_boundary = text_utils.repeat("é", 128);
    for ([_][]const u8{ &boundary, unicode_boundary, "functions.read_file:0", "unknown/tool" }) |identity| {
        for ([_]ToolExecutionProvenance{ .fx_local, .provider_executed }) |provenance| {
            const calls = [_]ToolCall{.{ .id = identity, .name = identity, .provisional_id = identity, .arguments_json = "{}", .provenance = provenance, .provider_result = "result" }};
            try std.testing.expectEqual(AuthoritativeToolAdmission.admitted, authoritativeToolAdmission(.{ .tool_calls = &calls }));
            try std.testing.expectEqualStrings(identity, calls[0].id);
            try std.testing.expectEqualStrings(identity, calls[0].name);
        }
    }
}

test "authoritative tool admission rejects duplicate final ids across provenance" {
    const local_calls = [_]ToolCall{
        .{ .id = "duplicate_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
        .{ .id = "duplicate_1", .name = "read_file", .arguments_json = "{\"path\":\"b\"}" },
    };
    const provider_calls = [_]ToolCall{
        .{
            .id = "duplicate_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
        .{
            .id = "duplicate_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
    };
    const mixed_calls = [_]ToolCall{
        .{
            .id = "duplicate_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
        .{ .id = "duplicate_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
    };
    const cases = [_][]const ToolCall{
        &local_calls,
        &provider_calls,
        &mixed_calls,
    };

    for (cases) |calls| {
        switch (authoritativeToolAdmission(.{ .tool_calls = calls })) {
            .reject_duplicate_identity => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "authoritative tool admission rejects malformed provider arguments but admits local recovery" {
    const local_call = ToolCall{
        .id = "local_1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    try std.testing.expectEqual(
        AuthoritativeToolAdmission.admitted,
        authoritativeToolAdmission(.{ .tool_calls = &.{local_call} }),
    );

    const provider_call = ToolCall{
        .id = "provider_1",
        .name = "parallel_search",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
        .provider_result = "{\"results\":[]}",
        .provenance = .provider_executed,
    };
    try std.testing.expectEqual(
        AuthoritativeToolAdmission.reject_malformed_provider_arguments,
        authoritativeToolAdmission(.{ .tool_calls = &.{provider_call} }),
    );
}

pub const ConversationLanguage = struct {
    pub const max_len: usize = 24;

    bytes: [max_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn default() ConversationLanguage {
        return literal("und");
    }

    pub fn literal(comptime tag: []const u8) ConversationLanguage {
        if (tag.len == 0 or tag.len > max_len) @compileError("invalid conversation language literal");

        var value: ConversationLanguage = .{};
        value.len = @intCast(tag.len);
        @memcpy(value.bytes[0..tag.len], tag);
        return value;
    }

    pub fn fromSlice(tag: []const u8) !ConversationLanguage {
        const trimmed = std.mem.trim(u8, tag, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > max_len) return error.InvalidConversationLanguage;

        var value: ConversationLanguage = .{};
        value.len = @intCast(trimmed.len);
        @memcpy(value.bytes[0..trimmed.len], trimmed);
        return value;
    }

    pub fn view(self: *const ConversationLanguage) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const AssistantHistoryTurn = struct {
    user: UserTurn,
    assistant: []u8,
    execution: ExecutionMemory = .{},
    provider_replay: ?ProviderReplay = null,
    /// The whole turn, when a compaction inside it cut steps out of
    /// `execution`: the session log saves it, and resume leaves the cut steps
    /// out again (D87). fx's history never keeps it (`dropSavedExecution`).
    saved_execution: ?ExecutionMemory = null,
};

/// A model request a previous fx process left unfinished, which a turn
/// resumes: the record its turn saved last, if any, and the turn's abrupt
/// deaths that the host counted.
pub const RecoveryResume = struct {
    record: ?[32]u8 = null,
    /// The turn's abrupt deaths that the host counted (`recovery.zig`
    /// `Start.crashes`).
    crashes: u8 = 0,
    /// The request continues a turn that stopped between steps for the
    /// host's restart (`recovery.zig` `Start.continues`).
    continues: bool = false,
};

/// What a turn write does with the recovery module's record for the model
/// request in flight (`src/core/recovery/recovery.zig` `Record`): leave it,
/// save it, or clear it because the request's response is complete.
pub const RecoveryRecordWrite = union(enum) {
    keep,
    save: SavedRecoveryRecord,
    clear,
};

const SavedRecoveryRecord = struct {
    record: [32]u8,
    /// When the write goes before a send the recovery module made on its own
    /// after a failure: that send's try and cause. The session keeps them
    /// beside the record, so a resume after fx died with the send on the
    /// wire names the failed call before it `<cause> · retrying (try N)`, as
    /// Ctrl+O did live (`tests/tla/full_detail/RetryRows.tla` CrashKeepsLive).
    own_resend: ?OwnResend = null,
};

/// A send the recovery module made on its own after a failure
/// (`recovery.nextAutomaticTry`): its try, and the status line's name for
/// what failed (`recovery.automaticRetryCause`), empty when it names none.
pub const OwnResend = struct {
    try_number: u16,
    cause: recovery.Text = .{},

    /// The resend of `state`'s latest failure, or null when the module
    /// makes none on its own.
    pub fn of(state: *const recovery.State) ?OwnResend {
        var resend: OwnResend = .{ .try_number = recovery.nextAutomaticTry(state) orelse return null };
        const words = recovery.automaticRetryCause(state) orelse return resend;
        const len = @min(words.len, recovery.Text.capacity);
        @memcpy(resend.cause.bytes[0..len], words[0..len]);
        resend.cause.len = @intCast(len);
        return resend;
    }

    /// The cause as a call record may keep it (`validModelCallText`), or
    /// null when there is none or it is not such text. Borrows `self`.
    pub fn recordCause(self: *const OwnResend) ?[]const u8 {
        const words = self.cause.slice();
        return if (validModelCallText(words)) words else null;
    }
};

pub const InterruptedTerminalReason = enum {
    cancelled,
    failed,
};

pub const CancellationOrigin = enum {
    turn,
    compaction,
};

/// Whether a turn's "Cancelled" line asks what fx can do differently. The
/// TUI decides once, when the person cancels: it asks unless the cancel
/// stopped a request that failed (`RouteRecoveryStatus.stopsFailedRequest`).
/// The turn saves that decision, so a resume shows the same line.
pub const CancelQuestion = enum { ask, none };

pub const InterruptedHistoryTurn = struct {
    user: UserTurn,
    assistant: ?[]u8 = null,
    tool_call: ?ToolCall = null,
    completed_tool_names: [][]u8 = &.{},
    execution: ExecutionMemory = .{},
    cancelled_command: ?CancelledCommandPresentation = null,
    /// Set only when `tool_call` is that wait.
    cancelled_wait: ?CancelledWaitPresentation = null,
    /// Remaining calls of the cancelled step that never ran because the user
    /// cancelled the turn. Presentation-only: replay shows their cancelled rows
    /// beside `tool_call` so resume matches live; model history never sends them.
    cancelled_pending_calls: []ToolCall = &.{},
    terminal_reason: InterruptedTerminalReason = .cancelled,
    cancellation_origin: CancellationOrigin = .turn,
    /// Steering stopped the request, not the task. An in-flight compaction
    /// can still have been cancelled, so this is independent of its origin.
    steering_handoff: bool = false,
    /// What the turn's "Cancelled" line asked, live and in a replay. A v2
    /// session saves `none` as a `cancel_question` item right before the
    /// turn's interruption piece; a turn without one asks.
    cancel_question: CancelQuestion = .ask,
    /// fx stopped before the turn ended, by a crash or a closed window,
    /// rather than the turn failing or being cancelled. Only a session's
    /// replay sets it, and nothing saves it.
    stopped_by_exit: bool = false,
    /// fx stopped the turn between steps for an upgrade's restart
    /// (`turn_yielded`), and a later turn goes on from it. Only a session's
    /// replay sets it, and nothing saves it.
    yielded: bool = false,
    /// As `AssistantHistoryTurn.saved_execution`.
    saved_execution: ?ExecutionMemory = null,
};

pub const CompactedSummaryHistoryTurn = struct {
    summary: []u8,
    removed_turn_count: usize,
    compaction_count: usize,
    /// Legacy compacted root text retained for storage compatibility. It is
    /// model context only and never permission authority.
    root_user_messages: [][]u8 = &.{},
    /// Legacy completeness marker retained for storage compatibility.
    root_user_messages_complete: bool = true,
    /// Legacy compacted feedback retained for storage compatibility. It is not
    /// permission authority.
    permission_feedback: [][]u8 = &.{},
    /// Legacy completeness marker retained for storage compatibility.
    permission_feedback_complete: bool = true,
    /// The raw turns right after this summary that its compaction kept: the
    /// log held them before it. The compaction sets it in the session that
    /// ran it, and a restore from the log counts it again; it is never saved.
    kept_turns: usize = 0,
    /// The kept turns go without their reasoning, as another model's turns
    /// do: fx's own summary replaced a provider's block or kept a turn whose
    /// reasoning a provider binds, and that reasoning would follow a summary
    /// its model never read (`compactor.withoutReasoning`). Set in the
    /// session that ran the compaction and never saved: a restore gets the
    /// turns with their reasoning, and fx summarizes them again
    /// (`compactor.keptReasoningToRefold`).
    kept_without_reasoning: bool = false,
};

pub const HistoryTurn = union(enum) {
    compacted_summary: CompactedSummaryHistoryTurn,
    assistant: AssistantHistoryTurn,
    interrupted: InterruptedHistoryTurn,
};

pub fn setHistoryTurnSummary(turn: *HistoryTurn, summary: TurnSummary) void {
    switch (turn.*) {
        .assistant => |*entry| {
            entry.execution.turn_summary = summary;
            if (entry.saved_execution) |*whole| whole.turn_summary = summary;
        },
        .interrupted => |*entry| {
            entry.execution.turn_summary = summary;
            if (entry.saved_execution) |*whole| whole.turn_summary = summary;
        },
        .compacted_summary => {},
    }
}

pub fn historyTurnSummary(turn: HistoryTurn) ?TurnSummary {
    return switch (turn) {
        .assistant => |entry| entry.execution.turn_summary,
        .interrupted => |entry| entry.execution.turn_summary,
        .compacted_summary => null,
    };
}

pub const FinishedPromptProjection = enum {
    history_default,
    assistant_text,
};

/// Whether a finished prompt carries the runtime's synthetic empty-reply
/// placeholder (`"Done."`) instead of model-written text. In-memory only.
pub const SyntheticEmpty = enum {
    none,
    history_only,
    all,
};

pub const SnapshotFileOwnership = struct {
    /// Shared lifetime for snapshot files after worker completion. Copies must
    /// retain/release; accepted history transfers deletion responsibility.
    ctx: *anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,
    transfer_fn: *const fn (*anyopaque) void,

    pub fn retain(self: SnapshotFileOwnership) void {
        self.retain_fn(self.ctx);
    }

    pub fn release(self: SnapshotFileOwnership) void {
        self.release_fn(self.ctx);
    }

    pub fn transfer(self: SnapshotFileOwnership) void {
        self.transfer_fn(self.ctx);
    }
};

pub const FinishedPrompt = struct {
    turn: HistoryTurn,
    /// Owned display-only text; never serialized as conversation history.
    presentation_text: ?[]const u8 = null,
    summary: ?TurnSummary = null,
    terminal_projection: FinishedPromptProjection = .history_default,
    terminal_outcome: ?TurnPresentationOutcome = null,
    snapshot_file_ownership: ?SnapshotFileOwnership = null,
    /// The workspace capture token of this turn (D98), set by the app as
    /// the turn's end capture is taken, so the commit writes only this
    /// turn's captures however late it runs; 0 when it has none.
    capture_turn: u64 = 0,
    /// Whether this finish used the synthetic empty-reply placeholder instead
    /// of model-written text. In-memory only; never persisted.
    synthetic_empty: SyntheticEmpty = .none,
    /// The worker's id of the turn this finishes, so the host knows which
    /// turn's end it saved; 0 when unknown.
    turn_id: u64 = 0,
};

pub const PermissionMode = enum {
    ask,
    auto,
    yolo,

    /// The modes `parse` reads, as fx lists them. It also reads "full access"
    /// and the older "yolo".
    pub const names = "ask, auto, or full-access";

    pub fn parse(raw: []const u8) ?PermissionMode {
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "full-access") or
            std.ascii.eqlIgnoreCase(raw, "full access") or
            std.ascii.eqlIgnoreCase(raw, "yolo")) return .yolo;
        return null;
    }

    /// The name fx saves and prints: `ask`, `auto`, or `full-access`.
    /// `parse` still reads the older `yolo`.
    pub fn label(self: PermissionMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .yolo => "full-access",
        };
    }
};

pub const RuleDecision = enum {
    none,
    allow,
    ask,
    deny,
};

pub const ContentHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const ToolChoice = enum {
    auto,
    none,
    required,

    pub fn label(self: ToolChoice) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?ToolChoice {
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "none")) return .none;
        return null;
    }
};

pub const ReasoningEffort = union(enum) {
    auto,
    named: Name,

    pub const max_name_bytes = 64;
    pub const max_options = 16;

    pub const Name = struct {
        bytes: [max_name_bytes]u8,
        len: u8,

        fn parse(raw: []const u8) ?Name {
            if (raw.len == 0 or raw.len > max_name_bytes) return null;
            for (raw) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return null;
            }

            var name = Name{
                .bytes = @as([max_name_bytes]u8, @splat(0)),
                .len = @intCast(raw.len),
            };
            @memcpy(name.bytes[0..raw.len], raw);
            return name;
        }

        fn literal(comptime raw: []const u8) Name {
            const parsed = comptime Name.parse(raw);
            if (parsed) |name| return name;
            @compileError("invalid reasoning effort literal: " ++ raw);
        }

        fn view(self: *const Name) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn literal(comptime raw: []const u8) ReasoningEffort {
        return .{ .named = Name.literal(raw) };
    }

    pub fn label(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "auto",
            .named => |*name| name.view(),
        };
    }

    pub fn displayLabel(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "default",
            .named => self.label(),
        };
    }

    pub fn gatewayValue(self: *const ReasoningEffort) ?[]const u8 {
        return switch (self.*) {
            .auto => null,
            .named => self.label(),
        };
    }

    pub fn parse(raw: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(raw, "auto") or
            std.ascii.eqlIgnoreCase(raw, "adaptive") or
            std.ascii.eqlIgnoreCase(raw, "default")) return .auto;
        return .{ .named = Name.parse(raw) orelse return null };
    }

    pub fn parseDisplayLabel(raw: []const u8) ?ReasoningEffort {
        return parse(raw);
    }

    pub fn eql(a: ReasoningEffort, b: ReasoningEffort) bool {
        return switch (a) {
            .auto => b == .auto,
            .named => |a_name| switch (b) {
                .auto => false,
                .named => |b_name| std.mem.eql(u8, a_name.view(), b_name.view()),
            },
        };
    }

    pub fn isDefault(self: ReasoningEffort) bool {
        return self == .auto;
    }
};

pub const ToolPermissionDenialReason = enum {
    user_denied,
    parent_denied,
    parent_unanswered,
    auto_denied,
    review_caution,
    review_evidence_incomplete,
    review_unavailable,
    policy_denied,
    permission_required,
};

pub const ToolPermissionDecision = enum {
    once,
    always,
    deny,
    policy_denied,
    permission_required,

    pub fn isDenied(self: ToolPermissionDecision) bool {
        return switch (self) {
            .deny, .policy_denied, .permission_required => true,
            .once, .always => false,
        };
    }

    pub fn denialReason(self: ToolPermissionDecision) ?ToolPermissionDenialReason {
        return switch (self) {
            .deny => .user_denied,
            .policy_denied => .policy_denied,
            .permission_required => .permission_required,
            .once, .always => null,
        };
    }
};

pub const PermissionGrant = struct {
    tool_name: []u8,
    target_path: []u8,
    /// The shell approval epoch a bash grant was made under. It matches only
    /// while the shell owner is still in that epoch; other grants ignore it.
    shell_epoch: u64,
};

pub const PermissionAction = enum {
    allow,
    ask,
    deny,
};

pub const PermissionRule = struct {
    permission: []u8,
    pattern: []u8,
    action: PermissionAction,
};

pub const PermissionRuleSet = struct {
    rules: []PermissionRule = &.{},

    pub fn deinit(self: *PermissionRuleSet, alloc: std.mem.Allocator) void {
        freePermissionRuleSlice(alloc, self.rules);
        self.* = .{};
    }

    pub fn eql(self: PermissionRuleSet, other: PermissionRuleSet) bool {
        if (self.rules.len != other.rules.len) return false;
        for (self.rules, other.rules) |a, b| {
            if (a.action != b.action) return false;
            if (!std.mem.eql(u8, a.permission, b.permission)) return false;
            if (!std.mem.eql(u8, a.pattern, b.pattern)) return false;
        }
        return true;
    }
};

pub const ToolActivityKind = enum {
    read,
    list,
    write,
    edit,
    open,
    command,
    subagent,
    ask,
    /// A call to an MCP server's tool.
    mcp,
};

pub const QuestionOption = struct {
    label: []const u8,
    description: ?[]const u8 = null,
};

pub const QuestionBatchEntry = struct {
    question: []const u8,
    /// The question and the option descriptions are Markdown and may have
    /// several lines, as `ask_user_question` sends them. Other prompts show
    /// their text as written.
    markdown: bool = false,
    options: []const QuestionOption,
    /// Submission prompts return JSON {"value": string} or {"option": index},
    /// keeping typed text distinct from action labels such as Decline.
    submission: enum { none, input, choice } = .none,
};

/// One persisted answer from an interactive question batch. The strings are
/// borrowed from the short-lived arena that decodes the completed tool result.
pub const QuestionAnswer = struct {
    /// Empty when a saved answer list leaves the question out
    /// (`answeredQuestions`).
    question: []const u8 = "",
    answer: []const u8,
};

pub const ResolveMode = enum {
    existing,
    create,
};

pub fn freeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) void {
    switch (turn) {
        .compacted_summary => |entry| {
            alloc.free(entry.summary);
            freeCompletedToolNames(alloc, entry.root_user_messages);
            freePermissionFeedback(alloc, entry.permission_feedback);
        },
        .assistant => |entry| {
            freeUserTurn(alloc, entry.user);
            alloc.free(entry.assistant);
            if (entry.provider_replay) |replay| freeProviderReplay(alloc, replay);
            freeExecutionMemory(alloc, entry.execution);
            if (entry.saved_execution) |saved| freeExecutionMemory(alloc, saved);
        },
        .interrupted => |entry| {
            freeUserTurn(alloc, entry.user);
            if (entry.assistant) |assistant| alloc.free(assistant);
            if (entry.tool_call) |tool_call| freeToolCall(alloc, tool_call);
            freeCompletedToolNames(alloc, entry.completed_tool_names);
            freeExecutionMemory(alloc, entry.execution);
            if (entry.saved_execution) |saved| freeExecutionMemory(alloc, saved);
            if (entry.cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            }
            if (entry.cancelled_wait) |presentation| freeCancelledWaitPresentation(alloc, presentation);
            freeToolCallSlice(alloc, entry.cancelled_pending_calls);
        },
    }
}

/// `turn` as the session log saves it: its whole execution in place of the
/// part fx's history keeps, when a compaction inside it cut steps (D87).
/// Borrows `turn`.
pub fn savedHistoryTurn(turn: HistoryTurn) HistoryTurn {
    var saved = turn;
    switch (saved) {
        .assistant => |*entry| if (entry.saved_execution) |whole| {
            entry.execution = whole;
            entry.saved_execution = null;
        },
        .interrupted => |*entry| if (entry.saved_execution) |whole| {
            entry.execution = whole;
            entry.saved_execution = null;
        },
        .compacted_summary => {},
    }
    return saved;
}

/// Frees `turn`'s whole execution, which only the session log saves, so fx's
/// history keeps what the model is sent and nothing more.
pub fn dropSavedExecution(alloc: std.mem.Allocator, turn: *HistoryTurn) void {
    const saved = switch (turn.*) {
        .assistant => |*entry| &entry.saved_execution,
        .interrupted => |*entry| &entry.saved_execution,
        .compacted_summary => return,
    };
    if (saved.*) |whole| freeExecutionMemory(alloc, whole);
    saved.* = null;
}

pub fn freeHistoryTurnSlice(alloc: std.mem.Allocator, turns: []HistoryTurn) void {
    for (turns) |turn| {
        freeHistoryTurn(alloc, turn);
    }
    alloc.free(turns);
}

pub fn freeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) void {
    freeHistoryTurn(alloc, finished.turn);
    if (finished.presentation_text) |text| alloc.free(text);
    if (finished.snapshot_file_ownership) |ownership| ownership.release();
}

pub fn dupeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) !HistoryTurn {
    return switch (turn) {
        .compacted_summary => |entry| blk: {
            const summary = try alloc.dupe(u8, entry.summary);
            errdefer alloc.free(summary);
            const root_user_messages = try dupeCompletedToolNames(
                alloc,
                entry.root_user_messages,
            );
            errdefer freeCompletedToolNames(alloc, root_user_messages);
            const permission_feedback = try dupePermissionFeedback(
                alloc,
                entry.permission_feedback,
            );
            break :blk .{ .compacted_summary = .{
                .summary = summary,
                .removed_turn_count = entry.removed_turn_count,
                .compaction_count = entry.compaction_count,
                .root_user_messages = root_user_messages,
                .root_user_messages_complete = entry.root_user_messages_complete,
                .permission_feedback = permission_feedback,
                .permission_feedback_complete = entry.permission_feedback_complete,
                .kept_turns = entry.kept_turns,
                .kept_without_reasoning = entry.kept_without_reasoning,
            } };
        },
        .assistant => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = try alloc.dupe(u8, entry.assistant);
            errdefer alloc.free(assistant);

            const execution = try dupeExecutionMemory(alloc, entry.execution);
            errdefer freeExecutionMemory(alloc, execution);
            const saved_execution = if (entry.saved_execution) |saved| try dupeExecutionMemory(alloc, saved) else null;
            errdefer if (saved_execution) |saved| freeExecutionMemory(alloc, saved);
            const replay = if (entry.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;
            break :blk .{ .assistant = .{
                .user = user,
                .assistant = assistant,
                .execution = execution,
                .provider_replay = replay,
                .saved_execution = saved_execution,
            } };
        },
        .interrupted => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = if (entry.assistant) |text| try alloc.dupe(u8, text) else null;
            errdefer if (assistant) |text| alloc.free(text);

            const tool_call = if (entry.tool_call) |call| try dupeToolCall(alloc, call) else null;
            errdefer if (tool_call) |call| freeToolCall(alloc, call);

            const completed_tool_names = try dupeCompletedToolNames(alloc, entry.completed_tool_names);
            errdefer freeCompletedToolNames(alloc, completed_tool_names);

            const cancelled_command = if (entry.cancelled_command) |presentation|
                try dupeCancelledCommandPresentation(alloc, presentation)
            else
                null;
            errdefer if (cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            };

            const cancelled_wait = if (entry.cancelled_wait) |presentation|
                try dupeCancelledWaitPresentation(alloc, presentation)
            else
                null;
            errdefer if (cancelled_wait) |presentation| freeCancelledWaitPresentation(alloc, presentation);

            const cancelled_pending_calls = try dupeToolCallSlice(alloc, entry.cancelled_pending_calls);
            errdefer freeToolCallSlice(alloc, cancelled_pending_calls);

            const execution = try dupeExecutionMemory(alloc, entry.execution);
            errdefer freeExecutionMemory(alloc, execution);
            const saved_execution = if (entry.saved_execution) |saved| try dupeExecutionMemory(alloc, saved) else null;

            break :blk .{ .interrupted = .{
                .user = user,
                .assistant = assistant,
                .tool_call = tool_call,
                .completed_tool_names = completed_tool_names,
                .execution = execution,
                .cancelled_command = cancelled_command,
                .cancelled_wait = cancelled_wait,
                .cancelled_pending_calls = cancelled_pending_calls,
                .terminal_reason = entry.terminal_reason,
                .cancellation_origin = entry.cancellation_origin,
                .steering_handoff = entry.steering_handoff,
                .cancel_question = entry.cancel_question,
                .stopped_by_exit = entry.stopped_by_exit,
                .yielded = entry.yielded,
                .saved_execution = saved_execution,
            } };
        },
    };
}

fn dupeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) !CancelledCommandPresentation {
    const output_replay = if (presentation.output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    return .{
        .output_replay = output_replay,
        .command_artifact_handle = if (presentation.command_artifact_handle) |handle|
            try alloc.dupe(u8, handle)
        else
            null,
    };
}

pub fn freeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) void {
    if (presentation.output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (presentation.command_artifact_handle) |handle| alloc.free(@constCast(handle));
}

fn dupeCancelledWaitPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledWaitPresentation,
) !CancelledWaitPresentation {
    return .{ .waited_for = if (presentation.waited_for) |names| try alloc.dupe(u8, names) else null };
}

pub fn freeCancelledWaitPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledWaitPresentation,
) void {
    if (presentation.waited_for) |names| alloc.free(@constCast(names));
}

pub fn dupeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) !FinishedPrompt {
    const turn = try dupeHistoryTurn(alloc, finished.turn);
    errdefer freeHistoryTurn(alloc, turn);
    const presentation_text = if (finished.presentation_text) |text| try alloc.dupe(u8, text) else null;
    if (finished.snapshot_file_ownership) |ownership| ownership.retain();
    return .{
        .turn = turn,
        .presentation_text = presentation_text,
        .summary = finished.summary,
        .terminal_projection = finished.terminal_projection,
        .terminal_outcome = finished.terminal_outcome,
        .snapshot_file_ownership = finished.snapshot_file_ownership,
        .capture_turn = finished.capture_turn,
        .synthetic_empty = finished.synthetic_empty,
        .turn_id = finished.turn_id,
    };
}

fn dupeCompletedToolNames(alloc: std.mem.Allocator, items: []const []u8) ![][]u8 {
    if (items.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, items.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            alloc.free(copy[i]);
        }
    }

    for (items, 0..) |item, i| {
        copy[i] = try alloc.dupe(u8, item);
        copied += 1;
    }
    return copy;
}

pub fn freeCompletedToolNames(alloc: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| alloc.free(item);
    if (items.len > 0) alloc.free(items);
}

pub fn dupeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) !ExecutionMemory {
    const tool_steps = try dupeToolExecutionSteps(alloc, memory.tool_steps);
    errdefer freeToolExecutionSteps(alloc, tool_steps);
    const files = try dupeFileEvidenceSlice(alloc, memory.files);
    errdefer freeFileEvidenceSlice(alloc, files);
    const steering = try dupePersistedSteering(alloc, memory.steering);
    errdefer freePersistedSteering(alloc, steering);
    const context_notes = try dupePersistedContextNotes(alloc, memory.context_notes);
    errdefer freePersistedContextNotes(alloc, context_notes);
    const runtime_context = if (memory.runtime_context) |texts| try dupeRuntimeContext(alloc, texts) else null;
    errdefer if (runtime_context) |texts| freeRuntimeContext(alloc, texts);
    const toolbox_menu: ?SavedToolboxMenu = if (memory.toolbox_menu) |menu|
        .{ .text = try alloc.dupe(u8, menu.text), .entries_hash = menu.entries_hash }
    else
        null;
    errdefer if (toolbox_menu) |menu| alloc.free(menu.text);
    const sent_rules = if (memory.sent_rules) |saved| try dupeSavedSentRules(alloc, saved.workspace_root, saved.instructions, saved.copies, saved.compaction_count) else null;
    errdefer if (sent_rules) |saved| freeSavedSentRules(alloc, saved);
    const model_calls = try dupeModelCallRecords(alloc, memory.model_calls);
    errdefer freeModelCallRecords(alloc, model_calls);
    const bridge_calls = try dupeBridgeCallRecords(alloc, memory.bridge_calls);
    return .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .context_notes = context_notes,
        .runtime_context = runtime_context,
        .toolbox_menu = toolbox_menu,
        .toolbox_noted = memory.toolbox_noted,
        .turn_effort = memory.turn_effort,
        .effort_update = memory.effort_update,
        .sent_rules = sent_rules,
        .turn_summary = memory.turn_summary,
        .model_calls = model_calls,
        .bridge_calls = bridge_calls,
    };
}

pub fn freeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) void {
    freeBridgeCallRecords(alloc, memory.bridge_calls);
    freeModelCallRecords(alloc, memory.model_calls);
    freeToolExecutionSteps(alloc, memory.tool_steps);
    freeFileEvidenceSlice(alloc, memory.files);
    freePersistedSteering(alloc, memory.steering);
    freePersistedContextNotes(alloc, memory.context_notes);
    if (memory.runtime_context) |texts| freeRuntimeContext(alloc, texts);
    if (memory.toolbox_menu) |menu| alloc.free(menu.text);
    if (memory.sent_rules) |saved| freeSavedSentRules(alloc, saved);
}

/// Caller owns the result; free it with `freeRuntimeContext`.
pub fn dupeRuntimeContext(alloc: std.mem.Allocator, texts: []const []const u8) ![][]u8 {
    const copies = try alloc.alloc([]u8, texts.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |text| alloc.free(text);
        alloc.free(copies);
    }
    for (texts, copies) |text, *copy| {
        copy.* = try alloc.dupe(u8, text);
        initialized += 1;
    }
    return copies;
}

pub fn freeRuntimeContext(alloc: std.mem.Allocator, texts: []const []u8) void {
    for (texts) |text| alloc.free(text);
    alloc.free(texts);
}

/// Caller owns the result; free it with `freePersistedContextNotes`.
fn dupePersistedContextNotes(
    alloc: std.mem.Allocator,
    notes: []const PersistedContextNote,
) ![]PersistedContextNote {
    if (notes.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedContextNote, notes.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |item| freePersistedContextNote(alloc, item);
    for (notes, copy) |item, *dest| {
        const text = try alloc.dupe(u8, item.text);
        errdefer alloc.free(text);
        dest.* = .{
            .text = text,
            .after_tool_step_count = item.after_tool_step_count,
            .sources = try dupeNoteSources(alloc, item.sources),
        };
        copied += 1;
    }
    return copy;
}

/// Caller owns the result; free it with `freeNoteSources`.
pub fn dupeNoteSources(alloc: std.mem.Allocator, sources: []const ContextNoteSource) ![]ContextNoteSource {
    if (sources.len == 0) return &.{};
    const copy = try alloc.alloc(ContextNoteSource, sources.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |source| alloc.free(source.path);
    for (sources, copy) |source, *dest| {
        dest.* = .{ .path = try alloc.dupe(u8, source.path), .stamp = source.stamp };
        copied += 1;
    }
    return copy;
}

pub fn freeNoteSources(alloc: std.mem.Allocator, sources: []const ContextNoteSource) void {
    for (sources) |source| alloc.free(source.path);
    if (sources.len > 0) alloc.free(sources);
}

pub fn freePersistedContextNotes(alloc: std.mem.Allocator, notes: []PersistedContextNote) void {
    for (notes) |item| freePersistedContextNote(alloc, item);
    if (notes.len > 0) alloc.free(notes);
}

pub fn freePersistedContextNote(alloc: std.mem.Allocator, note: PersistedContextNote) void {
    alloc.free(note.text);
    freeNoteSources(alloc, note.sources);
}

fn dupePersistedSteering(
    alloc: std.mem.Allocator,
    steering: []const PersistedSteering,
) ![]PersistedSteering {
    if (steering.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedSteering, steering.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    };
    for (steering, copy) |item, *dest| {
        const text = try alloc.dupe(u8, item.text);
        errdefer alloc.free(text);
        const assistant_prefix = if (item.assistant_prefix) |prefix|
            try alloc.dupe(u8, prefix)
        else
            null;
        errdefer if (assistant_prefix) |prefix| alloc.free(prefix);
        dest.* = .{
            .text = text,
            .assistant_prefix = assistant_prefix,
            .after_tool_step_count = item.after_tool_step_count,
            .input_id = item.input_id,
        };
        copied += 1;
    }
    return copy;
}

pub fn freePersistedSteering(alloc: std.mem.Allocator, steering: []PersistedSteering) void {
    for (steering) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    }
    if (steering.len > 0) alloc.free(steering);
}

pub fn dupeToolExecutionSteps(alloc: std.mem.Allocator, steps: []const ToolExecutionStep) ![]ToolExecutionStep {
    if (steps.len == 0) return &.{};

    const copy = try alloc.alloc(ToolExecutionStep, steps.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolExecutionStep(alloc, copy[i]);
    }

    for (steps, 0..) |step, i| {
        copy[i] = try dupeToolExecutionStep(alloc, step);
        copied += 1;
    }
    return copy;
}

pub fn freeToolExecutionSteps(alloc: std.mem.Allocator, steps: []ToolExecutionStep) void {
    for (steps) |step| freeToolExecutionStep(alloc, step);
    if (steps.len > 0) alloc.free(steps);
}

fn dupeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) !ToolExecutionStep {
    const assistant = if (step.assistant) |text| try alloc.dupe(u8, text) else null;
    errdefer if (assistant) |text| alloc.free(text);
    const tool_calls = try dupeToolCallSlice(alloc, step.tool_calls);
    errdefer freeToolCallSlice(alloc, tool_calls);
    const tool_results = try dupePersistedToolResults(alloc, step.tool_results);
    errdefer freePersistedToolResults(alloc, tool_results);
    const replay = if (step.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;

    return .{
        .assistant = assistant,
        .provider_replay = replay,
        .tool_calls = tool_calls,
        .tool_results = tool_results,
    };
}

fn freeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) void {
    if (step.assistant) |assistant| alloc.free(assistant);
    if (step.provider_replay) |replay| freeProviderReplay(alloc, replay);
    freeToolCallSlice(alloc, step.tool_calls);
    freePersistedToolResults(alloc, step.tool_results);
}

pub fn dupeToolCallSlice(alloc: std.mem.Allocator, calls: []const ToolCall) ![]ToolCall {
    if (calls.len == 0) return &.{};

    const copy = try alloc.alloc(ToolCall, calls.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolCall(alloc, copy[i]);
    }

    for (calls, 0..) |call, i| {
        copy[i] = try dupeToolCall(alloc, call);
        copied += 1;
    }
    return copy;
}

pub fn freeToolCallSlice(alloc: std.mem.Allocator, calls: []ToolCall) void {
    for (calls) |call| freeToolCall(alloc, call);
    if (calls.len > 0) alloc.free(calls);
}

pub fn dupePersistedToolResults(alloc: std.mem.Allocator, results: []const PersistedToolResult) ![]PersistedToolResult {
    if (results.len == 0) return &.{};

    const copy = try alloc.alloc(PersistedToolResult, results.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freePersistedToolResult(alloc, copy[i]);
    }

    for (results, 0..) |result, i| {
        copy[i] = try dupePersistedToolResult(alloc, result);
        copied += 1;
    }
    return copy;
}

pub fn freePersistedToolResults(alloc: std.mem.Allocator, results: []PersistedToolResult) void {
    for (results) |result| freePersistedToolResult(alloc, result);
    if (results.len > 0) alloc.free(results);
}

/// Copies `lines` and every line's text. Caller owns the result; release it
/// with `freeCommittedFilePresentationLines`.
pub fn dupeCommittedFilePresentationLines(
    alloc: std.mem.Allocator,
    lines: []const CommittedFilePresentationLine,
) ![]CommittedFilePresentationLine {
    const copy = try alloc.alloc(CommittedFilePresentationLine, lines.len);
    errdefer alloc.free(copy);
    var copied_lines: usize = 0;
    errdefer {
        for (copy[0..copied_lines]) |line| alloc.free(@constCast(line.text));
    }
    for (lines, 0..) |line, index| {
        copy[index] = .{
            .kind = line.kind,
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try alloc.dupe(u8, line.text),
        };
        copied_lines += 1;
    }
    return copy;
}

pub fn freeCommittedFilePresentationLines(
    alloc: std.mem.Allocator,
    lines: []const CommittedFilePresentationLine,
) void {
    for (lines) |line| alloc.free(@constCast(line.text));
    if (lines.len > 0) alloc.free(@constCast(lines));
}

pub fn dupeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) !CommittedFilePresentation {
    const path = try alloc.dupe(u8, presentation.path);
    errdefer alloc.free(path);
    const lines = try dupeCommittedFilePresentationLines(alloc, presentation.lines);
    errdefer freeCommittedFilePresentationLines(alloc, lines);
    const previous_content = if (presentation.previous_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (previous_content) |content| alloc.free(content);
    const after_content = if (presentation.after_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (after_content) |content| alloc.free(content);
    const lifecycle_id: ?ToolLifecycleId = if (presentation.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .step_id = id.step_id,
        .call_id = try alloc.dupe(u8, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    const content_handle = if (presentation.content_handle) |handle|
        try alloc.dupe(u8, handle)
    else
        null;
    errdefer if (content_handle) |handle| alloc.free(handle);
    const review_lines = if (presentation.review_lines) |rows|
        try dupeCommittedFilePresentationLines(alloc, rows)
    else
        null;
    return .{
        .path = path,
        .kind = presentation.kind,
        .lines = lines,
        .additions = presentation.additions,
        .deletions = presentation.deletions,
        .truncated = presentation.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
        .review_lines = review_lines,
    };
}

pub fn freeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) void {
    alloc.free(@constCast(presentation.path));
    freeCommittedFilePresentationLines(alloc, presentation.lines);
    if (presentation.previous_content) |content| alloc.free(@constCast(content));
    if (presentation.after_content) |content| alloc.free(@constCast(content));
    if (presentation.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    if (presentation.content_handle) |handle| alloc.free(@constCast(handle));
    if (presentation.review_lines) |rows| freeCommittedFilePresentationLines(alloc, rows);
}

fn dupePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) !PersistedToolResult {
    const tool_call_id = try alloc.dupe(u8, result.tool_call_id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, result.tool_name);
    errdefer alloc.free(tool_name);
    const output = try alloc.dupe(u8, result.output);
    errdefer alloc.free(output);
    const output_handle = if (result.output_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (result.preview) |text| try alloc.dupe(u8, text) else null;
    errdefer if (preview) |text| alloc.free(text);
    const permission_feedback = try dupePermissionFeedback(alloc, result.permission_feedback);
    errdefer freePermissionFeedback(alloc, permission_feedback);
    const committed_file_presentation = if (result.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (result.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const tool_image_handle = if (result.tool_image_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (tool_image_handle) |handle| alloc.free(handle);
    const opened_record = try dupeOpenedRecord(alloc, result.opened_record);
    errdefer freeOpenedRecord(alloc, opened_record);
    const display_output = if (result.display_output) |value| try alloc.dupe(u8, value) else null;
    errdefer if (display_output) |value| alloc.free(value);
    const tool_images = try dupeToolImages(alloc, result.tool_images);
    return .{
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .status = result.status,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = result.output_bytes,
        .stored_output_bytes = result.stored_output_bytes,
        .truncated = result.truncated,
        .provider_native = result.provider_native,
        .review_feedback = result.review_feedback,
        .created_at_ms = result.created_at_ms,
        .permission_feedback = permission_feedback,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = result.command_process_presentation,
        .terminal_action_presentation = result.terminal_action_presentation,
        .subagent_started = result.subagent_started,
        .opened_record = opened_record,
        .display_output = display_output,
        .view_cap_bytes = result.view_cap_bytes,
    };
}

pub fn freePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) void {
    alloc.free(result.tool_call_id);
    alloc.free(result.tool_name);
    alloc.free(result.output);
    freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| alloc.free(handle);
    if (result.output_handle) |handle| alloc.free(handle);
    if (result.preview) |preview| alloc.free(preview);
    freePermissionFeedback(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    freeOpenedRecord(alloc, result.opened_record);
    if (result.display_output) |value| alloc.free(value);
}

test "dupePersistedToolResult preserves view_cap_bytes" {
    const alloc = std.testing.allocator;
    const source: PersistedToolResult = .{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("preview"),
        .output_handle = @constCast("result-1"),
        .preview = @constCast("preview"),
        .output_bytes = 24_000,
        .stored_output_bytes = 24_000,
        .truncated = true,
        .view_cap_bytes = 8192,
    };
    const copy = try dupePersistedToolResult(alloc, source);
    defer freePersistedToolResult(alloc, copy);
    try std.testing.expectEqual(@as(?usize, 8192), copy.view_cap_bytes);
}

pub fn dupeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) !CommandOutputReplay {
    return switch (replay) {
        .available => |descriptor| .{ .available = .{
            .handle = try alloc.dupe(u8, descriptor.handle),
            .framed_bytes = descriptor.framed_bytes,
        } },
        .unavailable => .unavailable,
    };
}

pub fn freeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) void {
    switch (replay) {
        .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
        .unavailable => {},
    }
}

fn dupePermissionFeedback(
    alloc: std.mem.Allocator,
    feedback: []const []const u8,
) ![][]u8 {
    if (feedback.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, feedback.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |text| alloc.free(text);
    }
    for (feedback, 0..) |text, i| {
        copy[i] = try alloc.dupe(u8, text);
        copied += 1;
    }
    return copy;
}

pub fn freePermissionFeedback(alloc: std.mem.Allocator, feedback: [][]u8) void {
    for (feedback) |text| alloc.free(text);
    if (feedback.len > 0) alloc.free(feedback);
}

pub fn dupeFileEvidenceSlice(alloc: std.mem.Allocator, files: []const FileEvidence) ![]FileEvidence {
    if (files.len == 0) return &.{};

    const copy = try alloc.alloc(FileEvidence, files.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeFileEvidence(alloc, copy[i]);
    }

    for (files, 0..) |file, i| {
        copy[i] = try dupeFileEvidence(alloc, file);
        copied += 1;
    }
    return copy;
}

pub fn freeFileEvidenceSlice(alloc: std.mem.Allocator, files: []FileEvidence) void {
    for (files) |file| freeFileEvidence(alloc, file);
    if (files.len > 0) alloc.free(files);
}

fn dupeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) !FileEvidence {
    const path = try alloc.dupe(u8, file.path);
    errdefer alloc.free(path);
    const new_path = if (file.new_path) |value| try alloc.dupe(u8, value) else null;
    errdefer if (new_path) |value| alloc.free(value);
    const tool_call_id = try alloc.dupe(u8, file.tool_call_id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, file.tool_name);
    return .{
        .path = path,
        .new_path = new_path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = file.action,
        .status = file.status,
        .model_view_covers_full_file = file.model_view_covers_full_file,
        .stale = file.stale,
    };
}

/// Frees one entry's owned strings, not its containing slice.
pub fn freeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) void {
    alloc.free(file.path);
    if (file.new_path) |new_path| alloc.free(new_path);
    alloc.free(file.tool_call_id);
    alloc.free(file.tool_name);
}

pub fn dupeToolCall(alloc: std.mem.Allocator, call: ToolCall) !ToolCall {
    const id = try alloc.dupe(u8, call.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(name);
    const arguments_json = try alloc.dupe(u8, call.arguments_json);
    errdefer alloc.free(arguments_json);
    const provisional_id = if (call.provisional_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (provisional_id) |value| alloc.free(value);
    const provider_result = if (call.provider_result) |result| try alloc.dupe(u8, result) else null;
    errdefer if (provider_result) |result| alloc.free(result);
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = call.argument_integrity,
        .argument_diagnostic = call.argument_diagnostic,
        .provisional_id = provisional_id,
        .provider_result = provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

pub fn freeToolCall(alloc: std.mem.Allocator, call: ToolCall) void {
    alloc.free(call.id);
    alloc.free(call.name);
    alloc.free(call.arguments_json);
    if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
    if (call.provider_result) |provider_result| alloc.free(provider_result);
}

test "dupeHistoryTurn keeps a turn fx stopped as stopped" {
    const alloc = std.testing.allocator;
    const source: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("go") },
        .terminal_reason = .failed,
        .stopped_by_exit = true,
        .yielded = true,
    } };
    const copy = try dupeHistoryTurn(alloc, source);
    defer freeHistoryTurn(alloc, copy);
    try std.testing.expect(copy.interrupted.stopped_by_exit);
    try std.testing.expect(copy.interrupted.yielded);
    try std.testing.expectEqual(InterruptedTerminalReason.failed, copy.interrupted.terminal_reason);
}

test "dupeToolCall preserves argument integrity" {
    const source = ToolCall{
        .id = "call_1",
        .name = "ask_user_question",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };

    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);

    try std.testing.expectEqual(ToolArgumentIntegrity.malformed_json, copy.argument_integrity);
}

test "dupeToolCall drops action scoped bindings" {
    const source: ToolCall = .{
        .id = "open",
        .name = "toolbox",
        .arguments_json = "{\"open\":\"/skills/workflow\"}",
        .toolbox_lookup = .{ .permission = "skill", .target = "workflow" },
        .resolved_display_target = "more output from zig build test",
        .command_placement = .remote,
        .step_order = .{ .step_id = 3, .ordinal = 1 },
        .mcp_tool = .{ .server = "fixture", .tool = "echo" },
    };
    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);
    try std.testing.expect(copy.toolbox_lookup == null);
    try std.testing.expect(copy.resolved_display_target == null);
    try std.testing.expect(copy.command_placement == null);
    try std.testing.expect(copy.step_order == null);
    try std.testing.expect(copy.mcp_tool == null);
    try std.testing.expectEqualStrings(source.arguments_json, copy.arguments_json);
}

test "function input classification distinguishes syntax from object shape" {
    const cases = [_]struct { input: []const u8, expected: ToolArgumentIntegrity }{
        .{ .input = "{}", .expected = .valid },
        .{ .input = " \n{\"nested\":[1,null,{}]}\t", .expected = .valid },
        .{ .input = "[]", .expected = .non_object_json },
        .{ .input = "42", .expected = .non_object_json },
        .{ .input = "null", .expected = .non_object_json },
        .{ .input = "true", .expected = .non_object_json },
        .{ .input = "\"text\"", .expected = .non_object_json },
        .{ .input = "", .expected = .malformed_json },
        .{ .input = "{} trailing", .expected = .malformed_json },
        .{ .input = "{\"a\":1,\"a\":2}", .expected = .malformed_json },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, case.input));
        try std.testing.expectEqual(case.expected, try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, case.input));
        if (case.expected == .non_object_json) {
            try std.testing.expectEqual(ToolArgumentIntegrity.valid, try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, case.input));
        }
    }
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentIntegrity.classifyFunctionInput(failing.allocator(), "{\"path\":\"file\"}"));
}

test "ToolArgumentIntegrity accepts complete serialized JSON roots" {
    const cases = [_][]const u8{
        "  {\"first\":1,\"second\":1e+02} \n",
        "[1,{\"nested\":true}]",
        "null",
        "true",
        "42",
        "\"text\"",
    };

    for (cases) |serialized| {
        try std.testing.expectEqual(
            ToolArgumentIntegrity.valid,
            try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, serialized),
        );
    }
}

test "ToolArgumentIntegrity rejects malformed trailing and duplicate-key JSON" {
    const cases = [_][]const u8{
        "{]",
        "{} trailing",
        "{\"depth\":1,\"depth\":2}",
    };

    for (cases) |serialized| {
        try std.testing.expectEqual(
            ToolArgumentIntegrity.malformed_json,
            try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, serialized),
        );
    }
}

test "ToolArgumentIntegrity preserves parser allocation failure" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        ToolArgumentIntegrity.classifySerialized(failing.allocator(), "{\"path\":\"src/main.zig\"}"),
    );
}

test "tool argument diagnostic locates truncated, syntax, and rejected input" {
    const alloc = std.testing.allocator;
    const cut = "{\"request\":{\"action\":\"run\",\"task\":\"Investigate the \\\"slow exit\\\" path and report";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .truncated, .input_bytes = cut.len, .error_offset = cut.len },
        try ToolArgumentDiagnostic.diagnose(alloc, cut),
    );

    const unescaped = "{\"task\":\"say \"hi\" now\"}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .syntax_error, .input_bytes = unescaped.len, .error_offset = std.mem.find(u8, unescaped, "hi").? },
        try ToolArgumentDiagnostic.diagnose(alloc, unescaped),
    );

    const trailing = "{\"path\":\"a\",}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .syntax_error, .input_bytes = trailing.len, .error_offset = trailing.len - 1 },
        try ToolArgumentDiagnostic.diagnose(alloc, trailing),
    );

    const repeated = "{\"path\":\"a\",\"path\":\"b\"}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .rejected_value, .input_bytes = repeated.len, .error_offset = null },
        try ToolArgumentDiagnostic.diagnose(alloc, repeated),
    );

    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .truncated, .input_bytes = 0, .error_offset = 0 },
        try ToolArgumentDiagnostic.diagnose(alloc, ""),
    );

    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentDiagnostic.diagnose(failing.allocator(), text_utils.repeat("[", 4096)));
}

test "dupeToolCall keeps the argument diagnostic" {
    const diagnostic = try ToolArgumentDiagnostic.diagnose(std.testing.allocator, "{\"path\":");
    const source: ToolCall = .{
        .id = "bad",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
        .argument_diagnostic = diagnostic,
    };
    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);
    try std.testing.expectEqual(diagnostic, copy.argument_diagnostic.?);
}

test "classifySerialized refuses arguments nested past the stringify limit, as invalid JSON" {
    const at_limit = "{\"a\":" ++ text_utils.repeat("[", 255) ++ text_utils.repeat("]", 255) ++ "}";
    const past_limit = "{\"a\":" ++ text_utils.repeat("[", 256) ++ text_utils.repeat("]", 256) ++ "}";
    try std.testing.expectEqual(ToolArgumentIntegrity.valid, try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, at_limit));
    try std.testing.expectEqual(ToolArgumentIntegrity.malformed_json, try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, past_limit));
    try std.testing.expectEqual(ToolArgumentIntegrity.malformed_json, try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, past_limit));
}

test "savedArguments keeps depth 256 and stores depth 257 as malformed JSON" {
    const at_limit = "{\"a\":" ++ text_utils.repeat("[", 255) ++ text_utils.repeat("]", 255) ++ "}";
    const past_limit = "{\"a\":" ++ text_utils.repeat("[", 256) ++ text_utils.repeat("]", 256) ++ "}";
    const kept = savedArguments(at_limit, .valid);
    try std.testing.expectEqualStrings(at_limit, kept.arguments_json);
    try std.testing.expectEqual(ToolArgumentIntegrity.valid, kept.argument_integrity);
    const stored = savedArguments(past_limit, .valid);
    try std.testing.expectEqualStrings("{}", stored.arguments_json);
    try std.testing.expectEqual(ToolArgumentIntegrity.malformed_json, stored.argument_integrity);
    const already_malformed = savedArguments(past_limit, .malformed_json);
    try std.testing.expectEqualStrings(past_limit, already_malformed.arguments_json);
    try std.testing.expectEqual(ToolArgumentIntegrity.malformed_json, already_malformed.argument_integrity);
}

/// The most bytes of an input that `fuzzToolArgumentDiagnostic` reads. A saved input past it
/// reads as empty.
const tool_argument_diagnostic_buffer_bytes = 1024;

fn fuzzToolArgumentDiagnostic(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buffer: [tool_argument_diagnostic_buffer_bytes]u8 = undefined;
    const input_len: usize = @intCast(smith.slice(&input_buffer));
    const input = input_buffer[0..input_len];
    if (try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, input) != .malformed_json) return;
    const diagnostic = try ToolArgumentDiagnostic.diagnose(std.testing.allocator, input);
    try std.testing.expectEqual(input.len, diagnostic.input_bytes);
    if (diagnostic.error_offset) |offset| try std.testing.expect(offset <= input.len);
    try std.testing.expectEqual(diagnostic.failure == .rejected_value, diagnostic.error_offset == null);
}

test "fuzz tool argument diagnostic" {
    try std.testing.fuzz({}, fuzzToolArgumentDiagnostic, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"request\":{\"task\":\"cut",
            "{\"a\":1,}",
            "{\"a\":1,\"a\":2}",
            "{\"t\":\"\xc3\xa9\xe2\x82",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").tool_argument_diagnostic.*),
    });
}

test "every saved input of the tool_argument_diagnostic fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tool_argument_diagnostic, tool_argument_diagnostic_buffer_bytes);
}

pub fn freeUserTurn(alloc: std.mem.Allocator, user: UserTurn) void {
    alloc.free(user.text);
    freeImageAttachmentSlice(alloc, user.images);
    if (user.work_id) |work_id| alloc.free(work_id);
}

pub fn dupeUserTurn(alloc: std.mem.Allocator, user: UserTurn) !UserTurn {
    const text = try alloc.dupe(u8, user.text);
    errdefer alloc.free(text);

    const images = try dupeImageAttachmentSlice(alloc, user.images);
    errdefer freeImageAttachmentSlice(alloc, images);

    const work_id = if (user.work_id) |value| try alloc.dupe(u8, value) else null;

    return .{
        .text = text,
        .images = images,
        .work_id = work_id,
        .author = user.author,
        .sent_at_ms = user.sent_at_ms,
        .input_id = user.input_id,
    };
}

pub fn dupeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []const ImageAttachment) ![]ImageAttachment {
    if (attachments.len == 0) return &.{};

    const copy = try alloc.alloc(ImageAttachment, attachments.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            freeImageAttachment(alloc, copy[i]);
        }
    }

    for (attachments, 0..) |attachment, i| {
        copy[i] = try dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    return copy;
}

/// A copy of `attachment` that owns every field it has; free it with
/// `freeImageAttachment`.
pub fn dupeImageAttachment(alloc: std.mem.Allocator, attachment: ImageAttachment) !ImageAttachment {
    const path = try alloc.dupe(u8, attachment.path);
    errdefer alloc.free(path);

    const media_type = try alloc.dupe(u8, attachment.media_type);
    errdefer alloc.free(media_type);

    const snapshot_path = if (attachment.snapshot_path) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (snapshot_path) |value| alloc.free(value);

    const snapshot_sha256 = if (attachment.snapshot_sha256) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (snapshot_sha256) |value| alloc.free(value);

    const inline_data = if (attachment.inline_data) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (inline_data) |value| alloc.free(value);
    const source_ref = if (attachment.source_ref) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (source_ref) |value| alloc.free(value);
    const blob_path = if (attachment.blob_path) |value|
        try alloc.dupe(u8, value)
    else
        null;
    return .{
        .id = attachment.id,
        .path = path,
        .media_type = media_type,
        .snapshot_path = snapshot_path,
        .snapshot_sha256 = snapshot_sha256,
        .inline_data = inline_data,
        .source_ref = source_ref,
        .blob_path = blob_path,
    };
}

/// Frees the owned fields in one attachment; caller owns any containing storage.
pub fn freeImageAttachment(alloc: std.mem.Allocator, attachment: ImageAttachment) void {
    alloc.free(attachment.path);
    alloc.free(attachment.media_type);
    if (attachment.snapshot_path) |path| alloc.free(path);
    if (attachment.snapshot_sha256) |sha256| alloc.free(sha256);
    if (attachment.inline_data) |data| alloc.free(data);
    if (attachment.source_ref) |source_ref| alloc.free(source_ref);
    if (attachment.blob_path) |path| alloc.free(path);
}

pub fn freeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []ImageAttachment) void {
    if (attachments.len == 0) return;
    for (attachments) |attachment| freeImageAttachment(alloc, attachment);
    alloc.free(attachments);
}

/// A copy of `grant`. The caller owns both strings.
pub fn dupePermissionGrant(alloc: std.mem.Allocator, grant: PermissionGrant) std.mem.Allocator.Error!PermissionGrant {
    const tool_name = try alloc.dupe(u8, grant.tool_name);
    errdefer alloc.free(tool_name);
    return .{
        .tool_name = tool_name,
        .target_path = try alloc.dupe(u8, grant.target_path),
        .shell_epoch = grant.shell_epoch,
    };
}

test "a grant's copy frees what it copied when an allocation fails" {
    // The one copy of a grant that every grant copy uses, with its own sweep.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const grant: PermissionGrant = .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/a"), .shell_epoch = 3 };
            const copy = try dupePermissionGrant(alloc, grant);
            defer {
                freePermissionGrant(alloc, copy);
            }
            try std.testing.expectEqualStrings("read_file", copy.tool_name);
            try std.testing.expectEqualStrings("/tmp/a", copy.target_path);
            try std.testing.expectEqual(@as(u64, 3), copy.shell_epoch);
        }
    }.run, .{});
}

/// Frees the two strings of a grant that `dupePermissionGrant` copied.
pub fn freePermissionGrant(alloc: std.mem.Allocator, grant: PermissionGrant) void {
    alloc.free(grant.tool_name);
    alloc.free(grant.target_path);
}

/// Appends a copy of `grant` to `grants`. When an allocation fails, nothing
/// is appended and the copy is freed.
pub fn appendPermissionGrantCopy(alloc: std.mem.Allocator, grants: *std.ArrayList(PermissionGrant), grant: PermissionGrant) std.mem.Allocator.Error!void {
    const copy = try dupePermissionGrant(alloc, grant);
    errdefer freePermissionGrant(alloc, copy);
    try grants.append(alloc, copy);
}

test "a grant appended to a list frees its copy when an allocation fails" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var grants: std.ArrayList(PermissionGrant) = .empty;
            defer {
                for (grants.items) |grant| freePermissionGrant(alloc, grant);
                grants.deinit(alloc);
            }
            try appendPermissionGrantCopy(alloc, &grants, .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/a"), .shell_epoch = 3 });
            try appendPermissionGrantCopy(alloc, &grants, .{ .tool_name = @constCast("shell"), .target_path = @constCast("git status"), .shell_epoch = 4 });
            try std.testing.expectEqual(@as(usize, 2), grants.items.len);
            try std.testing.expectEqualStrings("shell", grants.items[1].tool_name);
            try std.testing.expectEqualStrings("git status", grants.items[1].target_path);
            try std.testing.expectEqual(@as(u64, 4), grants.items[1].shell_epoch);
        }
    }.run, .{});
}

pub fn dupePermissionGrantSlice(alloc: std.mem.Allocator, grants: []const PermissionGrant) ![]PermissionGrant {
    const copy = try alloc.alloc(PermissionGrant, grants.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            freePermissionGrant(alloc, copy[i]);
        }
    }

    for (grants, 0..) |grant, i| {
        copy[i] = try dupePermissionGrant(alloc, grant);
        copied += 1;
    }

    return copy;
}

pub fn freePermissionGrantSlice(alloc: std.mem.Allocator, grants: []PermissionGrant) void {
    for (grants) |grant| {
        freePermissionGrant(alloc, grant);
    }
    alloc.free(grants);
}

fn dupePermissionRuleSlice(alloc: std.mem.Allocator, rules: []const PermissionRule) ![]PermissionRule {
    if (rules.len == 0) return &.{};

    const copy = try alloc.alloc(PermissionRule, rules.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            alloc.free(copy[i].permission);
            alloc.free(copy[i].pattern);
        }
    }

    for (rules, 0..) |rule, i| {
        const permission = try alloc.dupe(u8, rule.permission);
        errdefer alloc.free(permission);

        const pattern = try alloc.dupe(u8, rule.pattern);
        copy[i] = .{
            .permission = permission,
            .pattern = pattern,
            .action = rule.action,
        };
        copied += 1;
    }

    return copy;
}

fn freePermissionRuleSlice(alloc: std.mem.Allocator, rules: []PermissionRule) void {
    if (rules.len == 0) return;
    for (rules) |rule| {
        alloc.free(rule.permission);
        alloc.free(rule.pattern);
    }
    alloc.free(rules);
}

pub fn dupePermissionRuleSet(alloc: std.mem.Allocator, rules: PermissionRuleSet) !PermissionRuleSet {
    return .{
        .rules = try dupePermissionRuleSlice(alloc, rules.rules),
    };
}

test "ConversationLanguage preserves core constructors" {
    const default_lang = ConversationLanguage.default();
    try std.testing.expectEqualStrings("und", default_lang.view());

    const literal = ConversationLanguage.literal("en");
    try std.testing.expectEqual(@as(u8, 2), literal.len);
    try std.testing.expectEqualStrings("en", literal.view());

    const parsed = try ConversationLanguage.fromSlice("  ja  ");
    try std.testing.expectEqualStrings("ja", parsed.view());

    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice(""));
    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice(" \t\r\n "));
    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice("this-is-way-too-long-for-a-language-tag"));
}

test "ReasoningEffort preserves default aliases and opaque names" {
    const default_aliases = [_][]const u8{ "auto", "AUTO", "adaptive", "default" };
    for (default_aliases) |alias| {
        const parsed = ReasoningEffort.parseDisplayLabel(alias) orelse return error.ExpectedReasoningEffort;
        try std.testing.expectEqual(ReasoningEffort.auto, parsed);
        try std.testing.expectEqualStrings("auto", parsed.label());
        try std.testing.expectEqualStrings("default", parsed.displayLabel());
        try std.testing.expect(parsed.gatewayValue() == null);
    }

    const named_values = [_][]const u8{ "none", "low", "xhigh", "future-tier" };
    for (named_values) |raw| {
        const parsed = ReasoningEffort.parse(raw) orelse return error.ExpectedReasoningEffort;
        try std.testing.expectEqualStrings(raw, parsed.label());
        try std.testing.expectEqualStrings(raw, parsed.displayLabel());
        try std.testing.expectEqualStrings(raw, parsed.gatewayValue().?);
    }

    try std.testing.expect(ReasoningEffort.parse("") == null);
    try std.testing.expect(ReasoningEffort.parse("contains space") == null);
    try std.testing.expect(ReasoningEffort.parse("this-effort-name-is-deliberately-longer-than-the-supported-wire-boundary-of-sixty-four-bytes") == null);
}

test "HistoryTurn helpers duplicate and free owned turns" {
    const alloc = std.testing.allocator;

    const assistant_original: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = try alloc.dupe(u8, "hello") },
        .assistant = try alloc.dupe(u8, "response"),
    } };
    const assistant_copy = try dupeHistoryTurn(alloc, assistant_original);
    try std.testing.expectEqualStrings("hello", assistant_copy.assistant.user.text);
    try std.testing.expectEqualStrings("response", assistant_copy.assistant.assistant);
    try std.testing.expect(assistant_copy.assistant.user.text.ptr != assistant_original.assistant.user.text.ptr);
    freeHistoryTurn(alloc, assistant_copy);
    freeHistoryTurn(alloc, assistant_original);

    var summary_root_messages = try alloc.alloc([]u8, 1);
    summary_root_messages[0] = try alloc.dupe(u8, "exact root request");
    var summary_feedback = try alloc.alloc([]u8, 1);
    summary_feedback[0] = try alloc.dupe(u8, "deny writes outside the workspace");
    const summary_original: HistoryTurn = .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "summary"),
        .removed_turn_count = 3,
        .compaction_count = 2,
        .root_user_messages = summary_root_messages,
        .root_user_messages_complete = false,
        .permission_feedback = summary_feedback,
        .permission_feedback_complete = false,
    } };
    const summary_copy = try dupeHistoryTurn(alloc, summary_original);
    try std.testing.expectEqualStrings("summary", summary_copy.compacted_summary.summary);
    try std.testing.expectEqual(@as(usize, 3), summary_copy.compacted_summary.removed_turn_count);
    try std.testing.expect(!summary_copy.compacted_summary.root_user_messages_complete);
    try std.testing.expect(!summary_copy.compacted_summary.permission_feedback_complete);
    try std.testing.expectEqualStrings(
        "deny writes outside the workspace",
        summary_copy.compacted_summary.permission_feedback[0],
    );
    try std.testing.expect(
        summary_copy.compacted_summary.permission_feedback[0].ptr !=
            summary_original.compacted_summary.permission_feedback[0].ptr,
    );
    try std.testing.expect(summary_copy.compacted_summary.summary.ptr != summary_original.compacted_summary.summary.ptr);
    freeHistoryTurn(alloc, summary_copy);
    freeHistoryTurn(alloc, summary_original);

    const interrupted_original: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = try alloc.dupe(u8, "stop") },
        .execution = .{ .files = blk: {
            const files = try alloc.alloc(FileEvidence, 1);
            files[0] = .{
                .path = try alloc.dupe(u8, "README.md"),
                .tool_call_id = try alloc.dupe(u8, "call_2"),
                .tool_name = try alloc.dupe(u8, "read_file"),
                .action = .read,
                .status = .failure,
            };
            break :blk files;
        } },
        .cancelled_command = .{
            .output_replay = .{ .available = .{
                .handle = try alloc.dupe(u8, "fx-command-replay.bin"),
                .framed_bytes = 42,
            } },
            .command_artifact_handle = try alloc.dupe(u8, "fx-command.log"),
        },
        .terminal_reason = .failed,
    } };
    const interrupted_copy = try dupeHistoryTurn(alloc, interrupted_original);
    try std.testing.expectEqualStrings("README.md", interrupted_copy.interrupted.execution.files[0].path);
    try std.testing.expect(interrupted_copy.interrupted.execution.files[0].path.ptr != interrupted_original.interrupted.execution.files[0].path.ptr);
    const copied_presentation = interrupted_copy.interrupted.cancelled_command.?;
    const original_presentation = interrupted_original.interrupted.cancelled_command.?;
    try std.testing.expectEqualStrings(
        "fx-command-replay.bin",
        copied_presentation.output_replay.?.available.handle,
    );
    try std.testing.expect(
        copied_presentation.output_replay.?.available.handle.ptr !=
            original_presentation.output_replay.?.available.handle.ptr,
    );
    try std.testing.expect(
        copied_presentation.command_artifact_handle.?.ptr !=
            original_presentation.command_artifact_handle.?.ptr,
    );
    try std.testing.expectEqual(
        InterruptedTerminalReason.failed,
        interrupted_copy.interrupted.terminal_reason,
    );
    freeHistoryTurn(alloc, interrupted_copy);
    freeHistoryTurn(alloc, interrupted_original);

    const wait_original: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = try alloc.dupe(u8, "wait") },
        .cancelled_wait = .{ .waited_for = try alloc.dupe(u8, "lander, scout") },
    } };
    const wait_copy = try dupeHistoryTurn(alloc, wait_original);
    const copied_names = wait_copy.interrupted.cancelled_wait.?.waited_for.?;
    try std.testing.expectEqualStrings("lander, scout", copied_names);
    try std.testing.expect(copied_names.ptr != wait_original.interrupted.cancelled_wait.?.waited_for.?.ptr);
    freeHistoryTurn(alloc, wait_copy);
    freeHistoryTurn(alloc, wait_original);

    const finished_original = FinishedPrompt{
        .turn = .{ .interrupted = .{
            .user = .{ .text = try alloc.dupe(u8, "cancel") },
            .assistant = try alloc.dupe(u8, "I stopped here."),
        } },
        .terminal_projection = .assistant_text,
        .terminal_outcome = .completed,
        .synthetic_empty = .history_only,
        .presentation_text = try alloc.dupe(u8, "Earlier reply.\nI stopped here."),
    };
    const finished_copy = try dupeFinishedPrompt(alloc, finished_original);
    try std.testing.expectEqual(FinishedPromptProjection.assistant_text, finished_copy.terminal_projection);
    try std.testing.expectEqual(@as(?TurnPresentationOutcome, .completed), finished_copy.terminal_outcome);
    try std.testing.expectEqual(SyntheticEmpty.history_only, finished_copy.synthetic_empty);
    try std.testing.expectEqualStrings(finished_original.presentation_text.?, finished_copy.presentation_text.?);
    try std.testing.expect(finished_original.presentation_text.?.ptr != finished_copy.presentation_text.?.ptr);
    freeFinishedPrompt(alloc, finished_copy);
    freeFinishedPrompt(alloc, finished_original);
}

test "finished prompt presentation allocation failures preserve ownership" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const original: FinishedPrompt = .{
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("request") },
                    .assistant = @constCast("current"),
                } },
                .presentation_text = "earlier\ncurrent",
            };
            const copy = try dupeFinishedPrompt(alloc, original);
            defer freeFinishedPrompt(alloc, copy);
            try std.testing.expectEqualStrings("current", copy.turn.assistant.assistant);
            try std.testing.expectEqualStrings("earlier\ncurrent", copy.presentation_text.?);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{});
}

test "TurnSummary carries shared turn token progress" {
    const progress: TurnTokenProgress = .{
        .input_tokens = 50_000,
        .output_tokens = 240,
        .input_exact = true,
        .output_exact = false,
    };
    const summary: TurnSummary = .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = progress,
    };
    try std.testing.expectEqual(progress, summary.token_progress);
}

test "ImageAttachment helpers duplicate empty and populated slices" {
    const alloc = std.testing.allocator;

    const empty = try dupeImageAttachmentSlice(alloc, &.{});
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    freeImageAttachmentSlice(alloc, empty);

    var originals = try alloc.alloc(ImageAttachment, 1);
    originals[0] = .{
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    };

    const copy = try dupeImageAttachmentSlice(alloc, originals);
    try std.testing.expectEqualStrings("/tmp/image.png", copy[0].path);
    try std.testing.expectEqualStrings("image/png", copy[0].media_type);
    try std.testing.expect(copy[0].path.ptr != originals[0].path.ptr);

    freeImageAttachmentSlice(alloc, copy);
    freeImageAttachmentSlice(alloc, originals);
}

test "dupeImageAttachment frees path when media_type allocation fails" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, dupeImageAttachment(failing.allocator(), .{
        .path = @constCast("/tmp/a.png"),
        .media_type = @constCast("image/png"),
    }));
}

test "dupeImageAttachment preserves stable image id" {
    const alloc = std.testing.allocator;
    const copy = try dupeImageAttachment(alloc, .{
        .id = 41,
        .path = @constCast("/tmp/a.png"),
        .media_type = @constCast("image/png"),
    });
    defer {
        alloc.free(copy.path);
        alloc.free(copy.media_type);
    }

    try std.testing.expectEqual(@as(usize, 41), copy.id);
}

test "ImageAttachment source references clone independently and clean up allocation failures" {
    const originals = [_]ImageAttachment{
        .{
            .id = 1,
            .path = @constCast("inline://image-1"),
            .media_type = @constCast("image/png"),
            .inline_data = @constCast("pixels"),
            .snapshot_sha256 = @constCast("digest"),
            .source_ref = @constCast("host:original"),
        },
        .{
            .id = 2,
            .path = @constCast("inline://image-2"),
            .media_type = @constCast("image/jpeg"),
            .source_ref = @constCast("host:large"),
        },
    };
    const alloc = std.testing.allocator;
    const source = try dupeImageAttachmentSlice(alloc, &originals);
    defer freeImageAttachmentSlice(alloc, source);
    const copy = try dupeImageAttachmentSlice(alloc, source);
    defer freeImageAttachmentSlice(alloc, copy);
    for (copy, source) |cloned, original| {
        try std.testing.expect(cloned.source_ref.?.ptr != original.source_ref.?.ptr);
        original.source_ref.?[0] = 'X';
    }
    source[0].inline_data.?[0] = 'X';
    try std.testing.expectEqualStrings("host:original", copy[0].source_ref.?);
    try std.testing.expectEqualStrings("host:large", copy[1].source_ref.?);
    try std.testing.expectEqualStrings("pixels", copy[0].inline_data.?);
    try std.testing.expect(copy[1].inline_data == null);
    try std.testing.expect(copy[1].snapshot_path == null);
    try std.testing.expect(copy[1].snapshot_sha256 == null);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(a: std.mem.Allocator, images: []const ImageAttachment) !void {
            const cloned = try dupeImageAttachmentSlice(a, images);
            defer freeImageAttachmentSlice(a, cloned);
        }
    }.check, .{&originals});
}

test "Permission helpers duplicate and free grants rules and rule sets" {
    const alloc = std.testing.allocator;

    const grants = [_]PermissionGrant{.{
        .shell_epoch = 0,
        .tool_name = @constCast("run_command"),
        .target_path = @constCast("/tmp/workspace"),
    }};
    const grant_copy = try dupePermissionGrantSlice(alloc, &grants);
    try std.testing.expectEqualStrings("run_command", grant_copy[0].tool_name);
    try std.testing.expectEqualStrings("/tmp/workspace", grant_copy[0].target_path);
    try std.testing.expect(grant_copy[0].tool_name.ptr != grants[0].tool_name.ptr);
    freePermissionGrantSlice(alloc, grant_copy);

    const expected_empty_grants = try alloc.alloc(PermissionGrant, 0);
    const empty_grant_copy = try dupePermissionGrantSlice(alloc, &.{});
    try std.testing.expectEqual(expected_empty_grants.ptr, empty_grant_copy.ptr);
    alloc.free(expected_empty_grants);
    freePermissionGrantSlice(alloc, empty_grant_copy);

    var rules = [_]PermissionRule{.{
        .permission = @constCast("write_file"),
        .pattern = @constCast("src/**"),
        .action = .allow,
    }};
    const rule_copy = try dupePermissionRuleSlice(alloc, &rules);
    try std.testing.expectEqualStrings("write_file", rule_copy[0].permission);
    try std.testing.expectEqualStrings("src/**", rule_copy[0].pattern);
    try std.testing.expectEqual(PermissionAction.allow, rule_copy[0].action);
    try std.testing.expect(rule_copy[0].permission.ptr != rules[0].permission.ptr);
    freePermissionRuleSlice(alloc, rule_copy);

    var ruleset = try dupePermissionRuleSet(alloc, .{ .rules = &rules });
    try std.testing.expectEqual(@as(usize, 1), ruleset.rules.len);
    ruleset.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), ruleset.rules.len);

    var empty_ruleset = PermissionRuleSet{};
    empty_ruleset.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), empty_ruleset.rules.len);
}

test "PermissionRuleSet.eql compares rules in order" {
    const r_edit_deny = PermissionRule{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny };
    const r_bash_allow = PermissionRule{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .allow };
    const r_bash_ask = PermissionRule{ .permission = @constCast("bash"), .pattern = @constCast("echo ok"), .action = .ask };
    const r_bash_other = PermissionRule{ .permission = @constCast("bash"), .pattern = @constCast("echo no"), .action = .allow };
    const r_read_allow = PermissionRule{ .permission = @constCast("read"), .pattern = @constCast("echo ok"), .action = .allow };

    var a_items = [_]PermissionRule{ r_edit_deny, r_bash_allow };
    var b_items = [_]PermissionRule{ r_edit_deny, r_bash_allow };
    var reordered = [_]PermissionRule{ r_bash_allow, r_edit_deny };
    var shorter = [_]PermissionRule{r_edit_deny};
    var diff_action = [_]PermissionRule{ r_edit_deny, r_bash_ask };
    var diff_pattern = [_]PermissionRule{ r_edit_deny, r_bash_other };
    var diff_perm = [_]PermissionRule{ r_edit_deny, r_read_allow };

    try std.testing.expect((PermissionRuleSet{}).eql(.{}));
    try std.testing.expect((PermissionRuleSet{ .rules = &a_items }).eql(.{ .rules = &b_items }));
    try std.testing.expect(!(PermissionRuleSet{ .rules = &a_items }).eql(.{ .rules = &reordered }));
    try std.testing.expect(!(PermissionRuleSet{ .rules = &a_items }).eql(.{ .rules = &shorter }));
    try std.testing.expect(!(PermissionRuleSet{ .rules = &a_items }).eql(.{ .rules = &diff_action }));
    try std.testing.expect(!(PermissionRuleSet{ .rules = &a_items }).eql(.{ .rules = &diff_pattern }));
    try std.testing.expect(!(PermissionRuleSet{ .rules = &a_items }).eql(.{ .rules = &diff_perm }));
}

test "public types remain constructible" {
    const layout: Layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    };
    try std.testing.expectEqual(@as(u16, 80), layout.cols);

    const metrics = Metrics{ .ansi_bytes = 1, .stream_chunks = 2 };
    try std.testing.expectEqual(@as(usize, 2), metrics.stream_chunks);

    const stream = StreamState{ .active = true, .last_activity_kind = .ask };
    try std.testing.expect(stream.active);
    try std.testing.expectEqual(ToolActivityKind.ask, stream.last_activity_kind.?);

    const tool_call = ToolCall{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
        .provider_result = "ok",
    };
    const image = ImageAttachment{
        .path = @constCast("/tmp/image.png"),
        .media_type = @constCast("image/png"),
    };
    const chat = ChatMessage{
        .role = .assistant,
        .content = "content",
        .images = &.{image},
        .tool_calls = &.{tool_call},
    };
    try std.testing.expectEqual(ChatRole.assistant, chat.role);
    try std.testing.expectEqualStrings("ok", chat.tool_calls[0].provider_result.?);

    const completion = ModelCompletion{
        .content = "done",
        .tool_calls = &.{tool_call},
        .finish_reason = .stop,
    };
    try std.testing.expectEqual(ProviderFinishReason.stop, completion.finish_reason.?);

    const option = QuestionOption{ .label = "Yes", .description = "Proceed" };
    const batch = QuestionBatchEntry{ .question = "Continue?", .options = &.{option} };
    try std.testing.expectEqualStrings("Continue?", batch.question);

    const mode = PermissionMode.ask;
    const decision = ToolPermissionDecision.always;
    const action = PermissionAction.deny;
    const resolve_mode = ResolveMode.create;
    _ = mode;
    _ = decision;
    _ = action;
    _ = resolve_mode;
}

fn dupeThenFreeContextNotes(alloc: std.mem.Allocator, notes: []const PersistedContextNote) !void {
    freePersistedContextNotes(alloc, try dupePersistedContextNotes(alloc, notes));
}

test "dupePersistedContextNotes leaves nothing behind when a later note fails to copy" {
    var first_sources = [_]ContextNoteSource{.{ .path = "AGENTS.md", .stamp = 1 }};
    var second_sources = [_]ContextNoteSource{.{ .path = "src/AGENTS.md", .stamp = 2 }};
    var first_text = "first".*;
    var second_text = "second".*;
    const notes = [_]PersistedContextNote{
        .{ .text = &first_text, .after_tool_step_count = 1, .sources = &first_sources },
        .{ .text = &second_text, .after_tool_step_count = 2, .sources = &second_sources },
    };
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        dupeThenFreeContextNotes,
        .{@as([]const PersistedContextNote, &notes)},
    );
}

test "copying permission grants keeps each shell epoch" {
    const alloc = std.testing.allocator;
    var grants = [_]PermissionGrant{.{ .tool_name = @constCast("bash"), .target_path = @constCast("echo x"), .shell_epoch = 3 }};
    const copy = try dupePermissionGrantSlice(alloc, &grants);
    defer freePermissionGrantSlice(alloc, copy);
    try std.testing.expectEqual(@as(u64, 3), copy[0].shell_epoch);
}
