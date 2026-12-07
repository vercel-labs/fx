//! A turn's messages from each of its hook points: the loop's events
//! (`emit`), a tool call's card (`announceCall`) and its start (`startCall`),
//! a file edit's diff and its deferred completion (`keepCommittedDiff`,
//! `publishDeferredCompletion`), a compaction's start (`beginCompaction`),
//! and the turn's end (`endTurn`). The other hook points, a call's failure
//! and completion, command output, MCP and web progress, and a subagent's
//! report, are `TurnUpdates` calls of their own. Every front end that shows a turn as
//! protocol messages calls these, fx acp for its clients and the TUI for
//! itself, so both send the same messages in the same order
//! (`tests/tla/acp/AcpTuiClient.tla` SameMessages). What only the front end
//! knows comes through `Host`.
const std = @import("std");
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const types = @import("../../libfx/lib.zig").types;
const route_recovery_status = @import("../../libfx/lib.zig").route_recovery_status;
const agent_runtime = @import("../../libfx/lib.zig").agent_runtime;
const worker_runtime = @import("../../libfx/lib.zig").worker_runtime;
const tool_presentation = @import("../../libfx/lib.zig").tool_presentation;
const compaction_activity = @import("../../libfx/lib.zig").compaction_activity;
const execution_memory = @import("../../libfx/lib.zig").execution_memory;
const text_utils = @import("../../libfx/lib.zig").text_utils;
const acp_types = @import("../acp/types.zig");
const fx_messages = @import("fx_messages.zig");
const turn_updates = @import("turn_updates.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const libfx_steering = @import("libfx_steering.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const TurnUpdates = turn_updates.TurnUpdates;

/// What a turn's messages need from the front end that sends them. Each one
/// is a read or a note to the front end's own state; none writes what the
/// session saves.
pub const Host = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// Whether the session is a libfx kernel's, whose provider-executed
    /// calls end on their terminal lifecycle event.
    minimal_kernel: bool,

    pub const VTable = struct {
        /// The step's phase, for a steer that cuts the reply short.
        note_steering_phase: *const fn (context: *anyopaque, step: u64, phase: libfx_steering.Phase) void,
        /// A tool call the model announced.
        note_steering_tools_phase: *const fn (context: *anyopaque) void,
        /// A tool call that starts or ends.
        note_steering_tool: *const fn (context: *anyopaque, call_id: []const u8, started: bool) void,
        /// Whether `text` is shown for the first time in the session, which
        /// shows a source-limit notice once.
        claim_context_notice: *const fn (context: *anyopaque, alloc: Allocator, text: []const u8) anyerror!bool,
        /// The finished turn's times and counts, which the turn's response reports.
        keep_turn_summary: *const fn (context: *anyopaque, summary: ?types.TurnSummary) void,
        /// A content filter blocked the request.
        note_content_filter: *const fn (context: *anyopaque) void,
        /// A call's card title and metadata, from the front end's tool
        /// registry and MCP catalog. A read only.
        describe_call: *const fn (context: *anyopaque, arena: Allocator, shown: ToolCall) Allocator.Error!tool_call_presentation.ToolCallPresentation,
        /// The number the session's next saved compaction gets.
        next_compaction_number: *const fn (context: *anyopaque) usize,
    };
};

/// The messages for one of the loop's events, each lent for the call.
/// Every kind has its own arm, with no catch-all, so a new kind doesn't
/// compile until it is mapped (`tests/tla/acp/AcpTurnEvents.tla`,
/// `tests/tla/agent_runtime/TurnEvents.tla` InOrder).
pub fn emit(updates: *TurnUpdates, host: Host, event: agent_runtime.TurnEvent) !void {
    switch (event) {
        .worker => |worker| try pushWorkerEvent(updates, host, worker),
        .text => |emission| try turn_updates.pushText(updates, emission),
        .reasoning_delta => |delta| try turn_updates.pushReasoningDelta(updates, delta),
        // fx acp shows no semantic notices, so the client gets the plain
        // text, and nothing for a notice that has none.
        .notice => |notice| if (notice.plain) |text| try turn_updates.pushSystemNotice(updates, text),
        .turn_failure_notice => |notice| if (notice.plain) |text| try turn_updates.pushTurnFailureNotice(updates, text),
        .hook_notice => |notice| try turn_updates.pushHookNotice(updates, notice.tone, notice.text),
        .context_notice => |text| try pushContextNotice(updates, host, text, .{ .kind = .context_notice }),
        // The same path: once per session, as a notice where the client
        // shows them. Only a client that lists `sh.fx/fxText` gets its topic.
        .session_notice => |notice| try pushContextNotice(updates, host, notice.text, .{ .kind = .session_notice, .topic = notice.topic }),
        .http_error => |failure| try turn_updates.pushHttpError(updates, failure.status, failure.detail, failure.credential_source),
    }
}

fn pushWorkerEvent(updates: *TurnUpdates, host: Host, event: worker_runtime.WorkerEvent) !void {
    switch (event) {
        .tool_lifecycle => |lifecycle| try pushToolLifecycle(updates, host, lifecycle),
        .diff_block => |payload| try turn_updates.pushDiffBlock(updates, payload),
        .route_recovery_status => |status| try pushRouteRecoveryStatus(updates, host, status),
        .command_output_complete => |lifecycle_id| try pushCommandOutputComplete(updates, lifecycle_id),
        .clear_route_recovery_status => try updates.clearModelRecoveryStatus(),
        .turn_phase_update => |update| {
            // A steer cuts the model request short, as in the fx CLI, from
            // the `thinking` that provider admission sends before the first
            // byte, but waits once the model streams a tool call's arguments.
            host.vtable.note_steering_phase(host.context, update.step_id, switch (update.phase) {
                .thinking, .generating => .reply,
                .running, .waiting_for_subagent => .tools,
            });
            updates.progress.phase = update.phase;
            try updates.sendTurnProgress();
        },
        .turn_token_update => |tokens| {
            updates.progress.tokens = tokens;
            try updates.sendTurnProgress();
        },
        .provider_resolved => |provider| {
            const owned = try updates.alloc.dupe(u8, provider);
            if (updates.progress.provider) |old| updates.alloc.free(old);
            updates.progress.provider = owned;
            try updates.sendTurnProgress();
        },
        .model_call => |call| try updates.sendModelCall(call),
        // The response reports the turn's times and the tokens fx counted.
        .finish_prompt => |finished| host.vtable.keep_turn_summary(host.context, finished.summary),
        // A permission answer's feedback is the user's own words, which the
        // model reads next. ACP's permission answers carry none today.
        .append_user_feedback => |text| {
            var message_id: acp_types.MessageIdBuffer = undefined;
            _ = fx_messages.generateMessageId(&message_id);
            var out: std.Io.Writer.Allocating = .init(updates.alloc);
            defer out.deinit();
            try acp_types.writeUserMessageChunk(&out.writer, &message_id, text);
            try updates.sendUpdate(out.written());
        },
        // `propagate_grant` already kept the grant for this session
        // (`retainAcpGrant`), and the client chose it.
        .session_grant => {},
        // fx's terminal opens its model picker after a turn fails on its
        // model. The turn's error already reached the client, which offers
        // its own choice of model, and of a Google API key.
        .open_model_picker, .open_google_api_key_picker => {},
        // The terminal's worker makes these from its own sinks and its input.
        // The loop never sends them here; an ACP turn gets their content
        // through its own sinks.
        .begin_prompt,
        .begin_prompt_with_skill_bindings,
        .begin_presented_prompt,
        .begin_resumed_prompt,
        .begin_continued_prompt,
        .append_agent_message,
        .assistant_presentation,
        .notification,
        .question_requested,
        .semantic_notice,
        .api_status_text,
        .credential_refreshed,
        .command_output,
        .context_compaction,
        .error_text,
        .restore_failed_prompt,
        => debug_trace.logf("acp", "dropped worker event kind={s}: the loop never sends it to an ACP turn", .{@tagName(event)}),
    }
}

/// A compaction starts: its operation, numbered as the session's next saved
/// compaction.
pub fn beginCompaction(updates: *TurnUpdates, host: Host) compaction_activity.OperationId {
    return updates.beginCompaction(host.vtable.next_compaction_number(host.context));
}

fn pushRouteRecoveryStatus(updates: *TurnUpdates, host: Host, status: route_recovery_status.RouteRecoveryStatus) !void {
    if (status.kind == .content_filter) host.vtable.note_content_filter(host.context);
    try updates.sendModelRecoveryStatus(status);
}

/// The call a tool lifecycle event announces a card for, or null when it
/// announces none: a provider search the model announced, or a call that
/// starts. Its strings are the event's.
pub fn lifecycleCardCall(event: types.ToolLifecycleEvent) ?ToolCall {
    return switch (event) {
        .provisional => |provisional| {
            const tool_name = provisional.tool_name orelse return null;
            if (!tool_presentation.isProviderSearchAlias(tool_name)) return null;
            return .{
                .id = provisional.id.call_id,
                .name = tool_name,
                .arguments_json = "{}",
                .provenance = .provider_executed,
            };
        },
        .authoritative_started => |started| .{
            .id = started.id.call_id,
            .name = started.tool_name,
            .arguments_json = started.arguments_json orelse "{}",
            .resolved_display_target = started.resolved_display_target,
            .command_placement = started.command_placement,
        },
        .terminal, .progress, .turn_finished => null,
    };
}

/// Announces a tool lifecycle event's card. A card that reached no client, because each one
/// closed its output, is traced and dropped: the turn goes on, as for every display send.
fn announceLifecycleCard(updates: *TurnUpdates, host: Host, call: ToolCall, card: CardPresentation) !void {
    var arena_state = std.heap.ArenaAllocator.init(updates.alloc);
    defer arena_state.deinit();
    _ = announcePresentedCall(updates, host, arena_state.allocator(), call, card) catch |err| switch (err) {
        error.BrokenPipe => {
            debug_trace.logf("acp", "dropped tool call card for ACP: call_id={s}: {s}", .{ call.id, @errorName(err) });
            return;
        },
        else => return err,
    };
}

/// Announces the provisional card of a row whose call's arguments still stream, to the members
/// that list `sh.fx/toolPresentation` only. A card that reached no client is traced and dropped.
fn announceProvisionalCard(updates: *TurnUpdates, host: Host, provisional: @FieldType(types.ToolLifecycleEvent, "provisional")) !void {
    const tool_name = provisional.tool_name orelse return;
    if (!updates.anyTakesPresentation()) return;
    var arena_state = std.heap.ArenaAllocator.init(updates.alloc);
    defer arena_state.deinit();
    const call: ToolCall = .{ .id = provisional.id.call_id, .name = tool_name, .arguments_json = provisional.arguments_json orelse "{}" };
    _ = sendCard(updates, host, arena_state.allocator(), call, .{
        .provisional = true,
        .whole_arguments = provisional.arguments_json != null,
        .activity = provisional.activity_kind,
        .group = provisional.presentation_group_id,
        .target = provisional.target,
        .invoked_tool = provisional.invoked_tool,
        .label_value = provisional.label_value,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => debug_trace.logf("acp", "dropped provisional tool call card for ACP: call_id={s}: {s}", .{ call.id, @errorName(err) }),
    };
}

/// A provider's search, which no start of its own follows: its card goes to every member with
/// its first event, with the facts a streamed card has for the members that list
/// `sh.fx/toolPresentation`, and they get the new facts of each later event, such as its query.
fn announceProviderSearch(updates: *TurnUpdates, host: Host, call: ToolCall, provisional: @FieldType(types.ToolLifecycleEvent, "provisional")) !void {
    if (try updates.publishedCallId(call.id)) |published| {
        if (provisional.target == null and provisional.label_value == null) return;
        return updates.sendToolFacts(published, .{
            .activity = @tagName(provisional.activity_kind),
            .target = provisional.target,
            .provider_label = provisional.label_value,
        });
    }
    try announceLifecycleCard(updates, host, call, .{
        .activity = provisional.activity_kind,
        .group = provisional.presentation_group_id,
        .target = provisional.target,
        .label_value = provisional.label_value,
    });
}

fn pushToolLifecycle(updates: *TurnUpdates, host: Host, event: types.ToolLifecycleEvent) !void {
    switch (event) {
        .provisional => |provisional| {
            // A tool call the model announced is no reply a steer cuts short.
            host.vtable.note_steering_tools_phase(host.context);
            if (lifecycleCardCall(event)) |call| return announceProviderSearch(updates, host, call, provisional);
            try announceProvisionalCard(updates, host, provisional);
        },
        .authoritative_started => |started| {
            host.vtable.note_steering_tool(host.context, started.id.call_id, true);
            try announceLifecycleCard(updates, host, lifecycleCardCall(event).?, .{
                .activity = started.activity_kind,
                .group = started.presentation_group_id,
                .replaces = started.reconciles_provisional_call_id,
                .target = started.target,
                .mcp_tool_available = started.mcp_tool_available,
                .display_target = started.display_target,
                .argument_integrity = started.argument_integrity,
            });
        },
        .terminal => |terminal| {
            host.vtable.note_steering_tool(host.context, terminal.id.call_id, false);
            try updates.sendProviderTerminal(terminal.id.call_id, terminal.outcome, terminal.result, host.minimal_kernel);
            var arena_state = std.heap.ArenaAllocator.init(updates.alloc);
            defer arena_state.deinit();
            var outcome = try toolOutcome(arena_state.allocator(), terminal.outcome.kind, terminal.facts, terminal.check_found_command_ended);
            if (terminal.result_memory) |memory| if (memory.command_output_replay) |replay| switch (replay) {
                .available => |saved| {
                    outcome.output_file = saved.handle;
                    outcome.output_framed_bytes = saved.framed_bytes;
                },
                .unavailable => outcome.output_unavailable = true,
            };
            if (terminal.result_memory) |memory| {
                outcome.result_file = storeName(terminal.id.call_id, "resultFile", memory.output_handle);
                if (memory.opened_record) |record| outcome.opened_record = .{
                    .kind = @tagName(record.kind),
                    .target = try text_utils.maskSecrets(arena_state.allocator(), record.target),
                };
                if (memory.subagent_started) {
                    if (outcome.subagent) |*subagent| subagent.started = true else outcome.subagent = .{ .started = true };
                }
            }
            outcome.artifact_file = storeName(terminal.id.call_id, "artifactFile", terminal.command_artifact_handle);
            if (terminal.result) |text| if (text.len > 0) {
                outcome.result_text = text;
            };
            if (terminal.result_memory) |memory| outcome.notice = memory.notice;
            updates.sendToolOutcome(terminal.id.call_id, outcome, terminal.resolved_path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => debug_trace.logf("acp", "dropped tool call outcome for ACP: call_id={s}: {s}", .{ terminal.id.call_id, @errorName(err) }),
            };
        },
        .progress => |progress| {
            const preview = progress.subagent_preview orelse return;
            var arena_state = std.heap.ArenaAllocator.init(updates.alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            updates.sendToolPreview(progress.id.call_id, .{
                .kind = @tagName(preview.kind),
                .error_code = preview.error_code,
                .subagent = try toolSubagent(arena, preview.subagent),
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => debug_trace.logf("acp", "dropped a subagent call's preview for ACP: call_id={s}: {s}", .{ progress.id.call_id, @errorName(err) }),
            };
        },
        .turn_finished => {},
    }
}

/// A name in the session's store, which a client opens through the host that runs fx, or
/// null. A name never holds a path separator or a drive, so one that does is left out, and
/// traced.
fn storeName(call_id: []const u8, field: []const u8, name: ?[]const u8) ?[]const u8 {
    const value = name orelse return null;
    if (value.len > 0 and std.mem.findAny(u8, value, "/\\:") == null) return value;
    debug_trace.logf("acp", "dropped a store name that is no plain name from a tool call outcome for ACP: call_id={s} field={s}", .{ call_id, field });
    return null;
}

fn pushContextNotice(updates: *TurnUpdates, host: Host, text: []const u8, meta: acp_types.FxTextMeta) !void {
    if (!try host.vtable.claim_context_notice(host.context, updates.alloc, text)) return;
    turn_updates.deliverContextNotice(updates, text, meta);
}

/// A call's command output ended: what it held back goes out, and then the mark that it ended,
/// for a member that lists `sh.fx/toolPresentation`. The mark is display only, so a failed send
/// is traced and the turn goes on.
fn pushCommandOutputComplete(updates: *TurnUpdates, lifecycle_id: ?types.ToolLifecycleId) !void {
    const id = lifecycle_id orelse return;
    try updates.finishCommandOutput(id.call_id);
    updates.sendCommandOutputComplete(id.call_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => debug_trace.logf("acp", "dropped a command output's end for ACP: call_id={s}: {s}", .{ id.call_id, @errorName(err) }),
    };
}

/// The subagent whose call `call_id` is, for a check the parent answers
/// (`SubagentApprovalCheck` builds `subagent:<name>:<call>`), or null for
/// main's own call.
pub fn subagentCardAgent(call_id: []const u8) ?[]const u8 {
    const prefix = "subagent:";
    if (!std.mem.startsWith(u8, call_id, prefix)) return null;
    const rest = call_id[prefix.len..];
    const end = std.mem.findScalar(u8, rest, ':') orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

/// What a tool lifecycle event says about a card beyond its call, for a
/// client that lists `sh.fx/toolPresentation`.
pub const CardPresentation = struct {
    /// A row whose call's arguments still stream; its card goes only to the members that list
    /// `sh.fx/toolPresentation`, and the authoritative card replaces it.
    provisional: bool = false,
    /// Whether the call's arguments are all in, so the card shows them.
    whole_arguments: bool = true,
    activity: ?types.ToolActivityKind = null,
    group: ?types.ToolPresentationGroupId = null,
    /// The provisional call the card takes the place of, when the event
    /// names it; otherwise the call's own `provisional_id`.
    replaces: ?[]const u8 = null,
    /// What the call works on, as core names it.
    target: ?[]const u8 = null,
    /// The call's tool is a dynamic tool the step offered that the host's MCP host had.
    mcp_tool_available: bool = false,
    /// The display target the host resolved for the call, masked, as core names it.
    display_target: ?[]const u8 = null,
    /// A provisional card's tool as the model invoked it, when the card shows another.
    invoked_tool: ?[]const u8 = null,
    /// The label the model's provider gave a provisional card's call, masked.
    label_value: ?[]const u8 = null,
    /// Whether the call's arguments were JSON and an object.
    argument_integrity: types.ToolArgumentIntegrity = .valid,
};

/// How a call ended, as the facts `sh.fx/toolCall`'s `outcome` carries,
/// with each name in camelCase. Its strings live in `arena` or are `facts`'.
fn toolOutcome(arena: Allocator, kind: types.ToolOutcomeKind, facts: types.ToolOutcomeFacts, command_ended: bool) Allocator.Error!acp_types.ToolOutcome {
    const reason: ?[]const u8 = if (facts.terminal_failure) |failure|
        try camelName(arena, @tagName(failure))
    else if (facts.reason) |value|
        try camelName(arena, @tagName(value))
    else
        null;
    return .{
        .kind = @tagName(kind),
        .reason = reason,
        .cause = if (facts.not_executed_cause) |cause| try camelName(arena, @tagName(cause)) else null,
        .exit_code = facts.exit_code,
        .signal = facts.signal,
        .message = facts.message,
        .invalid_fields = facts.invalid_fields,
        .command_ended = command_ended,
        .fetch = if (facts.web_fetch) |*fetch| .{
            .url = try arena.dupe(u8, fetch.url()),
            .bytes = fetch.bytes,
            .http_status = fetch.status,
            .duration_ms = fetch.duration_ms,
            .cache_hit = fetch.cache_hit,
            .artifact = switch (fetch.artifact_state) {
                .none => null,
                .stored => "stored",
                .unavailable => "unavailable",
            },
        } else null,
        .search = if (facts.web_search) |search| .{ .searches = search.searches, .duration_ms = search.duration_ms } else null,
        .mcp_tool_available = facts.mcp_tool_available,
        .subagent = try toolSubagent(arena, facts.subagent),
    };
}

/// What a `subagent` call's result says, with each name in camelCase. Its
/// strings live in `arena` or are `facts`'.
fn toolSubagent(arena: Allocator, facts: ?types.SubagentOutcomeFacts) Allocator.Error!?acp_types.ToolSubagent {
    const subagent = facts orelse return null;
    return .{
        .ok = subagent.ok,
        .roster = subagent.roster,
        .delivery = if (subagent.delivery) |delivery| try camelName(arena, @tagName(delivery)) else null,
        .pending = subagent.pending,
        .status = if (subagent.status) |status| .{
            .title = status.session_title,
            .model = status.model,
            // The effort's name is held in the value itself, so it is copied out of this frame.
            .effort = try arena.dupe(u8, status.effort.label()),
            .input_tokens = status.input_tokens,
            .context_window = status.context_window,
        } else null,
    };
}

// A client words a card from these names, so the spec and its schema list
// each one a card's outcome can carry.
test "sh-fx.md and its schema name every kind, reason and cause of a tool card's outcome, every kind of record it reopened, and each integrity of its arguments" {
    const spec = @embedFile("../spec/sh-fx.md");
    const schema = @embedFile("../spec/sh-fx.schema.json");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ types.ToolOutcomeKind, types.ToolOutcomeReason, types.TerminalFailurePresentation, types.NotExecutedCause, types.OpenedRecord.Kind, types.ToolArgumentIntegrity }) |Enum| {
        for (std.enums.values(Enum)) |value| {
            // A card leaves out its arguments' integrity when they are valid.
            if (comptime Enum == types.ToolArgumentIntegrity) {
                if (value == .valid) continue;
            }
            // A cancelled shell action is the kind `cancelled`, with no reason.
            if (comptime Enum == types.TerminalFailurePresentation) {
                if (value == .cancelled) continue;
            }
            const name = try camelName(arena, @tagName(value));
            if (std.mem.find(u8, spec, try arena.print("`{s}`", .{name})) == null) return error.TestUnexpectedResult;
            if (std.mem.find(u8, schema, name) == null) return error.TestUnexpectedResult;
        }
    }
}

// A client words a subagent call's failed row from the result's error code,
// as fx's terminal does (`subagentFailureLabel`), so the spec and its schema
// name each code that changes the row.
test "sh-fx.md and its schema name each subagent error code that changes a row" {
    const spec = @embedFile("../spec/sh-fx.md");
    const schema = @embedFile("../spec/sh-fx.schema.json");
    for ([_][]const u8{ "child_busy", "feedback_capacity", "operation_conflict", "override_after_create", "child_cancelled", "child_interrupted", "child_lost" }) |code| {
        var quoted: [64]u8 = undefined;
        if (std.mem.find(u8, spec, try std.mem.print(&quoted, "`{s}`", .{code})) == null) return error.TestUnexpectedResult;
        if (std.mem.find(u8, schema, code) == null) return error.TestUnexpectedResult;
    }
}

/// `snake_name` in camelCase, as `sh.fx` names its values: `timed_out` is `timedOut`.
fn camelName(arena: Allocator, snake_name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper = false;
    for (snake_name) |byte| {
        if (byte == '_') {
            upper = true;
            continue;
        }
        try out.append(arena, if (upper) std.ascii.toUpper(byte) else byte);
        upper = false;
    }
    return out.items;
}

/// Announces `call`'s card once and returns the id it goes under, or the id
/// it went under before.
pub fn announceCall(updates: *TurnUpdates, host: Host, arena: Allocator, call: ToolCall) ![]const u8 {
    return announcePresentedCall(updates, host, arena, call, .{});
}

/// The card's presentation: what `card` says, and the path and placement fx
/// resolved for `call`, or null when fx knows none of them. Its strings live
/// in `arena` or are `call`'s.
fn toolPresentation(arena: Allocator, call: ToolCall, card: CardPresentation) Allocator.Error!?acp_types.ToolPresentation {
    const presentation: acp_types.ToolPresentation = .{
        .provisional = card.provisional,
        .activity = if (card.activity) |activity| @tagName(activity) else null,
        .group = if (card.group) |group| try arena.print("{d}-{d}", .{ group.turn_id, group.anchor_step_id }) else null,
        .replaces = card.replaces orelse call.provisional_id,
        .target = card.target,
        .path = call.resolved_display_target,
        .placement = if (call.command_placement) |placement| @tagName(placement) else null,
        .mcp_tool_available = card.mcp_tool_available,
        .display_target = card.display_target,
        .invoked_tool = card.invoked_tool,
        .provider_label = card.label_value,
        .argument_integrity = if (card.argument_integrity == .valid) null else try camelName(arena, @tagName(card.argument_integrity)),
    };
    const known = presentation.provisional or presentation.activity != null or presentation.group != null or presentation.replaces != null or
        presentation.target != null or presentation.path != null or presentation.placement != null or presentation.mcp_tool_available or
        presentation.display_target != null or presentation.invoked_tool != null or presentation.provider_label != null or
        presentation.argument_integrity != null;
    return if (known) presentation else null;
}

/// Announces `call`'s card as `announceCall` does, with `card`'s presentation
/// for a client that lists `sh.fx/toolPresentation`.
fn announcePresentedCall(updates: *TurnUpdates, host: Host, arena: Allocator, call: ToolCall, card: CardPresentation) ![]const u8 {
    if (try updates.publishedCallId(call.id)) |published| return published;
    return sendCard(updates, host, arena, call, card);
}

/// Builds `call`'s card and sends it: a provisional card to the members that list
/// `sh.fx/toolPresentation`, or the authoritative card to every member. Returns the id the
/// card goes under.
fn sendCard(updates: *TurnUpdates, host: Host, arena: Allocator, call: ToolCall, card: CardPresentation) ![]const u8 {
    // A toolbox run shows as the tool it runs.
    const shown = try tool_call_presentation.shownCall(arena, call);
    const presentation = try host.vtable.describe_call(host.context, arena, shown);
    const name = tool_call_presentation.acpToolName(shown.name);
    const kind = tool_call_presentation.mapToolKind(name);
    const masked_arguments = try execution_memory.redactToolArgumentsJson(
        arena,
        shown.name,
        shown.arguments_json,
    );
    defer arena.free(masked_arguments);
    var parsed_arguments: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
        std.json.Value,
        arena,
        masked_arguments,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (parsed_arguments) |*parsed| parsed.deinit();
    const raw_input = if (!card.whole_arguments) null else if (parsed_arguments) |*parsed| parsed.value else null;

    // A check for another agent's call says whose it is, so main's screen
    // never shows it as main's own.
    var titled: std.Io.Writer.Allocating = .init(arena);
    defer titled.deinit();
    const title = if (subagentCardAgent(call.id)) |agent| blk: {
        titled.writer.print("{s}: {s}", .{ agent, presentation.title }) catch return error.OutOfMemory;
        break :blk titled.writer.buffered();
    } else presentation.title;

    // A call whose provisional card went under its own id replaces that card.
    var shown_presentation = card;
    if (!card.provisional and card.replaces == null and call.provisional_id == null and updates.hasProvisionalCard(call.id)) {
        shown_presentation.replaces = call.id;
    }
    const shown_card: TurnUpdates.Card = .{
        .call_id = call.id,
        .provider_search = tool_presentation.isProviderSearchAlias(call.name),
        .name = name,
        .title = title,
        .kind = kind,
        .raw_input = raw_input,
        .meta = presentation.meta,
        .presentation = try toolPresentation(arena, call, shown_presentation),
    };
    if (card.provisional) {
        try updates.announceProvisionalCard(arena, shown_card);
        return call.id;
    }
    return updates.announceToolCall(arena, shown_card);
}

/// The id a client knows a call by, after its card. Out of memory reaches
/// the caller. Any other failure drops the card, so the call's updates go
/// under "call_unknown".
pub fn announcedCallId(updates: *TurnUpdates, host: Host, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    return announceCall(updates, host, arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "tool call card dropped, updates use call_unknown call={s} err={s}", .{ call.id, @errorName(err) });
            return "call_unknown";
        },
    };
}

/// Which of the loop's reports a call that never ran came from.
pub const UnrunCall = enum {
    /// The loop refused it, such as a denial (`record_tool_call_rejected`). A card that already
    /// has its final update, such as a provider search's, gets nothing more.
    rejected,
    /// The tool's own checks failed it before it ran (`record_tool_call_failed`).
    failed,
};

/// The failed update of a call that never ran, with the result the model got, under the id its
/// card went under (`announcedCallId`). Display only: a failed send is dropped.
pub fn finishUnrunCall(
    updates: *TurnUpdates,
    host: Host,
    arena: Allocator,
    how: UnrunCall,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
) Allocator.Error!void {
    if (how == .rejected) {
        if (updates.finalUpdateSent(call.id)) return;
        if (call.provisional_id) |provisional_id| {
            if (updates.finalUpdateSent(provisional_id)) return;
        }
    }
    const id = try announcedCallId(updates, host, arena, call);
    updates.sendToolCallErrorWithCommandResult(id, turn_updates.toolUpdateContentText(.{
        .status = .failure,
        .model_output = model_output,
        .display_output = display_output,
    }), command_result_json) catch |err| {
        debug_trace.logf("acp", "dropped a call's failed update: call_id={s}: {s}", .{ id, @errorName(err) });
    };
}

/// The id of a call that starts to run (`announcedCallId`), after an
/// `in_progress` update.
pub fn startCall(updates: *TurnUpdates, host: Host, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    const id = try announcedCallId(updates, host, arena, call);
    updates.sendToolCallProgressText(id, null) catch {};
    return id;
}

/// The stop reason the prompt's answer takes from a turn's end, given
/// `current`, the answer's reason so far in the same prompt: an interrupted
/// turn keeps it (`tests/tla/acp/AcpStopReasons.tla`).
pub fn turnStopReason(
    current: acp_types.StopReason,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
) acp_types.StopReason {
    if (disposition == .length_limited) return .max_output_tokens;
    // The turn keeps its prompt and tool calls for a follow-up, so it is
    // not a refusal, which ACP drops from the next prompt
    // (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut).
    if (disposition == .step_limited) return .max_model_turns;
    // fx saved this failed turn, so the next prompt holds it. ACP drops a
    // refused turn from the next prompt, so the turn ends with end_turn
    // (`tests/tla/acp/AcpStopReasons.tla` RefusalLeavesTurnOut).
    if (disposition == .kept_failure) return .end_turn;
    if (outcome == .failed or outcome == .paused) return .refused;
    // A refused turn earlier in the same prompt must not carry over: the
    // answer is the last turn's (`tests/tla/acp/AcpStopReasons.tla`).
    if (outcome == .completed) return .end_turn;
    return current;
}

/// The turn's end: the core reports no more tool events once a turn
/// finishes, so close what it left open, as the terminal transcript does at
/// the same point.
pub fn endTurn(updates: *TurnUpdates, outcome: types.TurnPresentationOutcome, cancel_requested: bool) void {
    updates.finishOpenToolCalls(unfinishedToolCallText(outcome, cancel_requested));
}

/// The text of the final update for a tool call a finished turn left open.
/// It matches the terminal transcript's wording for the same outcome. A
/// requested cancel reads as one even when the turn ends as failed.
pub fn unfinishedToolCallText(outcome: types.TurnPresentationOutcome, cancel_requested: bool) []const u8 {
    if (cancel_requested) return "Cancelled";
    return switch (outcome) {
        .completed => "Tool completion was not reported",
        .interrupted => "Cancelled",
        .failed => "Tool failed",
        .paused => "Tool state preserved for recovery",
    };
}

/// The diff ACP's `diff` content can carry for `path`, or null, with the
/// reason logged, when a side is too big or isn't UTF-8, or the diff as JSON
/// writes it passes `acp_types.max_tool_diff_wire_bytes`.
pub fn fittingDiff(call_id: []const u8, diff: acp_types.ToolDiff) ?acp_types.ToolDiff {
    if (acp_types.toolDiffFits(diff)) return diff;
    debug_trace.logf("acp", "tool call diff left out call_id={s} old_bytes={d} new_bytes={d} limit={d} wire_limit={d}: a side is too big or not UTF-8, or the diff passes the wire budget", .{
        call_id,
        if (diff.old_text) |text| text.len else 0,
        diff.new_text.len,
        acp_types.max_tool_diff_side_bytes,
        acp_types.max_tool_diff_wire_bytes,
    });
    return null;
}

/// A committed file's change, where fx's terminal draws it: a member that lists
/// `sh.fx/toolPresentation` gets the file change now, as facts, with
/// `display_path`, the path fx's terminal shows for the file, and the diff is
/// kept for the call's completed update, which the turn sends right after
/// (`publishDeferredCompletion`). Whether it kept a diff, which it does only
/// when ACP's own `diff` content can carry its texts. The file change is
/// display only, so a failed send is traced and the turn goes on.
pub fn keepCommittedDiff(updates: *TurnUpdates, call_id: []const u8, diff: acp_types.ToolDiff, display_path: ?[]const u8) bool {
    updates.sendFileChange(call_id, diff.path, display_path, diff.old_text, diff.new_text) catch |err| {
        debug_trace.logf("acp", "dropped a file change for ACP: call_id={s}: {s}", .{ call_id, @errorName(err) });
    };
    const fitting = fittingDiff(call_id, diff) orelse return false;
    updates.keepCommittedDiff(call_id, fitting) catch |err| {
        debug_trace.logf("acp", "tool call diff left out call_id={s} err={s}", .{ call_id, @errorName(err) });
        return false;
    };
    return true;
}

/// A file edit's completed update, with the diff `keepCommittedDiff` kept.
pub fn publishDeferredCompletion(updates: *TurnUpdates, completion: agent_runtime.DeferredToolCompletion) agent_runtime.TransportPublicationOutcome {
    const diff = updates.takeCommittedDiff(completion.transport_id);
    defer if (diff) |value| value.deinit(updates.alloc);
    updates.sendToolCallCompletedWithDiff(
        completion.transport_id,
        if (diff) |value| value.view() else null,
        completion.content_text,
        completion.command_result_json,
    ) catch |err| {
        debug_trace.logf(
            "acp",
            "deferred ACP completion publication failed call_id={s} err={s}",
            .{ completion.transport_id, @errorName(err) },
        );
        return .failed;
    };
    return .published;
}
