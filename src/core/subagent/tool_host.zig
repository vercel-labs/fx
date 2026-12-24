const std = @import("std");
const builtin = @import("builtin");
const execution_observation = @import("../agent/runtime/observation.zig");
const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const approval_registry = @import("approval_registry.zig");
const reports = @import("reports.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const managed_owner = @import("managed_owner.zig");
const session_adapter = @import("../session/session_adapter.zig");
const session_codec = @import("../session/session_codec.zig");
const ChildChoice = session_adapter.ChildChoice;
const agent_frame = @import("../shared/agent_frame.zig");
const live_metrics = @import("live_metrics.zig");
const activity_status = @import("../output/activity_status.zig");
const quiet_notice = @import("../execution/quiet_notice.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const model_contract = @import("model_contract.zig");
const refusal = @import("refusal.zig");
const start_test_controls = @import("start_test_controls.zig");
const end_test_controls = @import("end_test_controls.zig");
const close_test_controls = @import("close_test_controls.zig");
const publish_test_controls = @import("publish_test_controls.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const testing_event = @import("../shared/testing_event.zig");
const profiles = @import("../profiles/profiles.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const model_provider = @import("../config/model_provider.zig");
const permissions = @import("../permissions/permissions.zig");
const permission_request = @import("../permissions/permission_request.zig");
const session = @import("../session/session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_store = @import("../session/session_store.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const toolbox_core = @import("../tooling/toolbox.zig");
const types = @import("../shared/types.zig");
const usage_ledger = @import("usage_ledger.zig");

const Allocator = std.mem.Allocator;

var test_after_existing_lookup: if (builtin.is_test) ?*const fn (*Runtime, []const u8) void else void = if (builtin.is_test) null else {};
var test_after_steer: if (builtin.is_test) ?*const fn (*Runtime, []const u8) void else void = if (builtin.is_test) null else {};
/// Who wrote the mail that ended a `wait`.
const MailSenders = std.EnumSet(types.MessageAuthor);

/// When the model reads the mail that ended a `wait`: right after the result,
/// when it joined the running turn, or in the next turn.
const MailRead = enum { this_turn, next_turn };

const sender_sentences = std.EnumArray(types.MessageAuthor, []const u8).init(.{
    .user = "The user sent a message.",
    .parent = "The agent that started you sent a message.",
    .child = "A report or message arrived.",
});
const reads_now_one = "It follows this result.";
const reads_now_several = "They follow this result.";
const reads_next_one = "It starts your next turn once this one ends, so end your turn to read it.";
const reads_next_several = "They start your next turn once this one ends, so end your turn to read them.";
const answer_user_first = "Answer the user in text first, then call wait again if you still need a report.";
/// What `wait` says when no report or message can still reach its caller.
const nothing_can_arrive = "No subagent is working and no message is waiting, so no report or message will arrive. If shell returned running, call shell with action interact and the session_id from that result. Otherwise continue, or end your turn.";
const approvals_waiting = "Every working subagent is waiting for your approval, so nothing can arrive while you wait. Call status, then approve, deny, or stop each waiting subagent, or call ask_user_question if you need the user to decide.";
const answer_owed = "You have not answered the user's message yet, so wait returned at once. " ++ answer_user_first;
/// How the result of a `wait` held back for the user's answer starts, as
/// `encodeManaged` writes it.
const held_wait_prefix = "{\"ok\":true,\"result\":\"" ++ answer_owed ++ "\"";

/// What `wait` says about the mail that ended it: who sent it, when the
/// model reads it, that a user's message needs an answer before the next
/// wait, and when no subagent sent any. The user's words must not read as a
/// subagent's report, or the model looks for a report that never came instead
/// of answering the user. The caller owns the result.
fn mailArrivedText(alloc: Allocator, senders: MailSenders, read: MailRead) ![]u8 {
    // The queue can empty between the wake and this read, when a stop drops
    // what waited; then say what `wait` said before it named senders.
    const named: MailSenders = if (senders.count() == 0) .initOne(.child) else senders;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var authors = named.iterator();
    while (authors.next()) |author| {
        try text.appendSlice(alloc, sender_sentences.get(author));
        try text.append(alloc, ' ');
    }
    const several = named.count() > 1;
    try text.appendSlice(alloc, switch (read) {
        .this_turn => if (several) reads_now_several else reads_now_one,
        .next_turn => if (several) reads_next_several else reads_next_one,
    });
    if (read == .this_turn and named.contains(.user)) {
        try text.append(alloc, ' ');
        try text.appendSlice(alloc, answer_user_first);
    }
    if (!named.contains(.child)) try text.appendSlice(alloc, " No subagent report arrived.");
    return text.toOwnedSlice(alloc);
}

/// Whether the user's latest steering in `turn_messages` has no answer yet:
/// no reply with visible text came after it, and no model step has followed
/// the result of a `wait` fx held back for it. fx knows that result by its
/// own record, `held_wait_id`, since a tool result's words alone are data
/// (R4.4). So every `wait` is held back until the model writes visible text
/// or a model step follows a held result, whether a step's calls run one by
/// one or together. After fx resumes an interrupted session it has no
/// record, so it can hold back once more.
fn userAnswerOwed(turn_messages: []const types.ChatMessage, held_wait_id: ?[]const u8) bool {
    var replied_since = false;
    var index = turn_messages.len;
    while (index > 0) {
        index -= 1;
        const message = turn_messages[index];
        switch (message.role) {
            .assistant => {
                if (std.mem.trim(u8, message.content orelse "", " \t\r\n").len > 0) return false;
                replied_since = true;
            },
            .tool => if (replied_since and isHeldWait(message, held_wait_id)) return false,
            .user => if (runtime_execution_memory.isUserSteering(message)) return true,
            else => {},
        }
    }
    return false;
}

/// Whether a tool result is the `wait` fx held back: the call fx recorded,
/// `subagent`'s own or one toolbox carried, which keeps the call's id, and
/// the held result itself, since a provider can reuse an id in a later step.
fn isHeldWait(message: types.ChatMessage, held_wait_id: ?[]const u8) bool {
    const held = held_wait_id orelse return false;
    const id = message.tool_call_id orelse return false;
    if (!std.mem.eql(u8, id, held)) return false;
    return std.mem.startsWith(u8, message.content orelse "", held_wait_prefix);
}

test "wait holds back only while the user's latest message has no answer" {
    const alloc = std.testing.allocator;
    const steer = try runtime_execution_memory.steeringMessage(alloc, "whats going on ?");
    defer alloc.free(steer);
    const later = try runtime_execution_memory.steeringMessage(alloc, "and now?");
    defer alloc.free(later);
    const parent = try runtime_execution_memory.parentSteeringMessage(alloc, "check again");
    defer alloc.free(parent);
    const wait_call = [_]types.ToolCall{.{ .id = "w", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }};
    const toolbox_wait_call = [_]types.ToolCall{.{ .id = "t", .name = "toolbox", .arguments_json = "{\"run\":\"subagent\",\"arguments\":{\"action\":\"wait\"}}" }};
    const read_call = [_]types.ToolCall{.{ .id = "r", .name = "read_file", .arguments_json = "{\"path\":\"src/core/subagent/tool_host.zig\"}" }};
    const owed_result = "{\"ok\":true,\"result\":\"" ++ answer_owed ++ "\",\"error_code\":null}";
    const second_wait_call = [_]types.ToolCall{.{ .id = "x", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }};
    const two_waits = [_]types.ToolCall{ wait_call[0], second_wait_call[0] };
    const batch_calls = [_]types.ToolCall{ wait_call[0], read_call[0], second_wait_call[0] };
    const Case = struct { name: []const u8, messages: []const types.ChatMessage, held: ?[]const u8 = null, owed: bool };
    const cases = [_]Case{
        .{ .name = "no steer", .messages = &.{.{ .role = .assistant, .tool_calls = &wait_call }}, .owed = false },
        .{ .name = "steer, then a wait with no text", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .owed = true },
        .{ .name = "steer, then a wait with only spaces", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .content = " \n", .tool_calls = &wait_call },
        }, .owed = true },
        .{ .name = "steer, then a wait with an answer", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .content = "sleeper is still running.", .tool_calls = &wait_call },
        }, .owed = false },
        .{ .name = "steer, an answer in an earlier step, then a wait", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .content = "Checking.", .tool_calls = &wait_call },
            .{ .role = .tool, .content = "{\"ok\":true}", .tool_call_id = "w", .tool_name = "subagent" },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .owed = false },
        .{ .name = "steer, already held back once", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &wait_call },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "w", .tool_name = "subagent" },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .held = "w", .owed = false },
        .{ .name = "steer, held back once through toolbox", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &toolbox_wait_call },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "t", .tool_name = "toolbox" },
            .{ .role = .assistant, .tool_calls = &toolbox_wait_call },
        }, .held = "t", .owed = false },
        .{ .name = "steer, then a result in the hold's words that fx did not hold", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &read_call },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "r", .tool_name = "read_file" },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .held = "w", .owed = true },
        .{ .name = "steer, then a reused id on another tool's result", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &wait_call },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "w", .tool_name = "subagent" },
            .{ .role = .assistant, .content = "Still running.", .tool_calls = &second_wait_call },
            .{ .role = .tool, .content = "{\"ok\":true}", .tool_call_id = "x", .tool_name = "subagent" },
            .{ .role = .user, .content = later },
            .{ .role = .assistant, .tool_calls = &.{.{ .id = "w", .name = "read_file", .arguments_json = "{}" }} },
            .{ .role = .tool, .content = "file text", .tool_call_id = "w", .tool_name = "read_file" },
            .{ .role = .assistant, .tool_calls = &second_wait_call },
        }, .held = "w", .owed = true },
        .{ .name = "steer, then wait, read, wait run one by one, the first wait held", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &batch_calls },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "w", .tool_name = "subagent" },
            .{ .role = .tool, .content = "file text", .tool_call_id = "r", .tool_name = "read_file" },
        }, .held = "w", .owed = true },
        .{ .name = "steer, then two waits in one step, the first held", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &two_waits },
        }, .held = "w", .owed = true },
        .{ .name = "steer, held back before a resume, so fx has no record", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .tool_calls = &wait_call },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "w", .tool_name = "subagent" },
            .{ .role = .assistant, .tool_calls = &second_wait_call },
        }, .owed = true },
        .{ .name = "an answered steer, then a new one", .messages = &.{
            .{ .role = .user, .content = steer },
            .{ .role = .assistant, .content = "Still running.", .tool_calls = &wait_call },
            .{ .role = .tool, .content = owed_result, .tool_call_id = "w", .tool_name = "subagent" },
            .{ .role = .user, .content = later },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .held = "w", .owed = true },
        .{ .name = "a steer restored from a saved turn, then a wait with no text", .messages = &.{
            .{ .role = .user, .content = "whats going on ?", .restored_steering = true },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .owed = true },
        .{ .name = "a parent's steering", .messages = &.{
            .{ .role = .user, .content = parent },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .owed = false },
        .{ .name = "a subagent's report", .messages = &.{
            .{ .role = .user, .content = agent_frame.report_header ++ "{}" },
            .{ .role = .assistant, .tool_calls = &wait_call },
        }, .owed = false },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.owed, userAnswerOwed(case.messages, case.held)) catch |err| {
            std.debug.print("case: {s}\n", .{case.name});
            return err;
        };
    }
}

test "wait names who sent the mail that ended it" {
    const alloc = std.testing.allocator;
    const Case = struct { senders: []const types.MessageAuthor, read: MailRead, text: []const u8 };
    const cases = [_]Case{
        .{ .senders = &.{.child}, .read = .this_turn, .text = "A report or message arrived. It follows this result." },
        .{ .senders = &.{.child}, .read = .next_turn, .text = "A report or message arrived. It starts your next turn once this one ends, so end your turn to read it." },
        .{ .senders = &.{.user}, .read = .this_turn, .text = "The user sent a message. It follows this result. Answer the user in text first, then call wait again if you still need a report. No subagent report arrived." },
        // Read in the next turn, the message starts that turn, which answers it.
        .{ .senders = &.{.user}, .read = .next_turn, .text = "The user sent a message. It starts your next turn once this one ends, so end your turn to read it. No subagent report arrived." },
        .{ .senders = &.{.parent}, .read = .this_turn, .text = "The agent that started you sent a message. It follows this result. No subagent report arrived." },
        .{ .senders = &.{ .child, .user }, .read = .this_turn, .text = "The user sent a message. A report or message arrived. They follow this result. Answer the user in text first, then call wait again if you still need a report." },
        .{ .senders = &.{ .user, .parent }, .read = .next_turn, .text = "The user sent a message. The agent that started you sent a message. They start your next turn once this one ends, so end your turn to read them. No subagent report arrived." },
        // Nothing left in the queue to name.
        .{ .senders = &.{}, .read = .this_turn, .text = "A report or message arrived. It follows this result." },
    };
    for (cases) |case| {
        const text = try mailArrivedText(alloc, .initMany(case.senders), case.read);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.text, text);
    }
}

/// Bounds how long a parent wait takes to observe cancellation or steering,
/// and how long the polling loops take to see a child change. The terminal
/// result wait also wakes on child state changes. Status publishing is rate
/// limited separately, so a short pulse only adds cheap wakeups.
pub const Defaults = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    conversation_language: session.ConversationLanguage,
};

const ChildRunner = struct {
    context: ?*anyopaque = null,
    /// Where the host runs each child turn on a child agent of its own:
    /// binds the run's turn to that agent's worker before it starts.
    bind_fn: ?*const fn (
        ?*anyopaque,
        *execution.TurnContext,
        *std.atomic.Value(bool),
    ) execution.ServiceError!void = null,
    run_fn: *const fn (
        ?*anyopaque,
        *execution.TurnContext,
        domain.QueuedMessage,
        domain.AdmissionSnapshot,
        *std.atomic.Value(bool),
    ) execution.ServiceError!execution.RunOutcome = unavailableChildRun,
    /// Whether fx waits to restart for an upgrade, so no subagent takes a
    /// message. Read on the parent's thread.
    restart_waits_fn: ?*const fn (?*anyopaque) bool = null,
};

fn unavailableChildRun(
    _: ?*anyopaque,
    _: *execution.TurnContext,
    _: domain.QueuedMessage,
    _: domain.AdmissionSnapshot,
    _: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    return error.ProviderFailed;
}

/// fx's note from a subagent whose command crossed the quiet limit, as its
/// parent reads it. `command` is already one terminal-safe line.
fn quietNoteText(
    writer: *std.Io.Writer,
    command: []const u8,
    quiet_ms: u64,
    activity: quiet_notice.Activity,
) std.Io.Writer.Error!void {
    try writer.print("fx: my command `{s}` has had no output for ", .{command});
    try activity_status.writeElapsed(writer, @intCast(quiet_ms / std.time.ms_per_s));
    if (quiet_notice.activityDetail(activity)) |detail| {
        try writer.print(", {s}. Message me to check on it, or stop me.", .{detail});
    } else {
        try writer.writeAll(". It may still be working, or it may be hung. Message me to check on it, or stop me.");
    }
}

test "the quiet note names the command and how long it has been quiet" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try quietNoteText(&writer, "node verify.mjs --mock", 125_000, .{});
    try std.testing.expectEqualStrings(
        "fx: my command `node verify.mjs --mock` has had no output for 2m5s. It may still be working, or it may be hung. Message me to check on it, or stop me.",
        writer.buffered(),
    );
}

test "quietNoteText reports active CPU, writes, or both, and leaves inactive text unchanged" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try quietNoteText(&writer, "cc main.c", 125_000, .{ .cpu = true });
    try std.testing.expectEqualStrings(
        "fx: my command `cc main.c` has had no output for 2m5s, still active (using CPU). Message me to check on it, or stop me.",
        writer.buffered(),
    );

    writer = std.Io.Writer.fixed(&buffer);
    try quietNoteText(&writer, "tar -cf out.tar .", 125_000, .{ .writes = true });
    try std.testing.expectEqualStrings(
        "fx: my command `tar -cf out.tar .` has had no output for 2m5s, still active (writing files). Message me to check on it, or stop me.",
        writer.buffered(),
    );

    writer = std.Io.Writer.fixed(&buffer);
    try quietNoteText(&writer, "ld -o app", 125_000, .{ .cpu = true, .writes = true });
    try std.testing.expectEqualStrings(
        "fx: my command `ld -o app` has had no output for 2m5s, still active (using CPU and writing files). Message me to check on it, or stop me.",
        writer.buffered(),
    );
}

test "managed execution receipts retain the pending contract" {
    var runtime: Runtime = undefined;
    for ([_]bool{ false, true }) |pending| {
        const result = try runtime.encodeManaged(std.testing.allocator, .{ .ok = true, .pending = pending });
        defer std.testing.allocator.free(result.body);
        try std.testing.expectEqual(pending, result.pending);
    }
}

/// Delivers a child's report to the agent that owns this host. Each runtime
/// supplies its own, since only it can build that agent's next turn: the
/// report joins a running turn, or wakes the idle agent with the user's last
/// request as root context. It never interrupts the model.
const ReportSink = struct {
    context: ?*anyopaque = null,
    /// Called with the host the delivery comes from. It never blocks: the
    /// runtime copies what it keeps and delivers it later.
    post_fn: *const fn (?*anyopaque, *Runtime, Delivery) PostReportError!void,
    /// Whether mail this runtime took is still on its way to the worker of
    /// the agent that owns the host, called on that agent's thread. Null
    /// when `post_fn` queues mail on the worker before it returns.
    mail_waiting_fn: ?*const fn (?*anyopaque, *Runtime) bool = null,

    pub fn post(self: ReportSink, host: *Runtime, delivery: Delivery) PostReportError!void {
        return self.post_fn(self.context, host, delivery);
    }

    pub fn mailWaiting(self: ReportSink, host: *Runtime) bool {
        const waiting = self.mail_waiting_fn orelse return false;
        return waiting(self.context, host);
    }
};

/// What a host hands its runtime to deliver, borrowed for the call.
pub const Delivery = union(enum) {
    /// A child's report, for the agent that owns the host.
    report: reports.Report,
    /// A subagent's message to its parent.
    message: reports.Message,
};

/// `QueueFull`: the receiving agent's queue already holds
/// `agent_frame.queue_cap` messages from other agents. Only a message is
/// refused this way, never a report.
/// `ReceiverRestarting`: the receiving agent stops its turn for fx's restart
/// and takes no message before fx exits; the sender puts it in its report.
pub const PostReportError = error{ OutOfMemory, AgentGone, QueueFull, ReceiverRestarting };

pub const ProgressSink = struct {
    context: *anyopaque,
    publish_fn: *const fn (*anyopaque, types.SubagentStatus) void,

    pub fn publish(self: ProgressSink, status: types.SubagentStatus) void {
        self.publish_fn(self.context, status);
    }
};

/// Resolves a creation-time model override against the host's model catalog.
/// Returned slices are allocated from the passed allocator and must remain
/// valid for the duration of the `executeManaged` call.
pub const ModelOverrideResolver = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (
        ?*anyopaque,
        Allocator,
        []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch,

    pub fn resolve(
        self: ModelOverrideResolver,
        alloc: Allocator,
        raw_model: []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch {
        return self.resolve_fn(self.context, alloc, raw_model);
    }
};

/// What a parent's check of a subagent's waiting call decided. An allow
/// carries the note the person typed with their answer on the parent's
/// prompt, if any, and only that: it reaches the subagent as the person's own
/// permission feedback, as a note on a root prompt does. A refusal carries why.
/// Text in either is owned by the check's arena.
pub const ApprovalVerdict = union(enum) {
    allow: ?[]const u8,
    deny: []const u8,
};

/// Checks a subagent's waiting call as if the parent made it, under the
/// parent's own permission mode, rules, grants, reviewer and prompter.
const ApprovalCheck = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, Allocator, types.ToolCall) anyerror!ApprovalVerdict,
};

/// Checks an unanswered subagent approval request against the host's
/// permission path (`agent` is the child's name or id for the card).
const UnansweredApprovalCheck = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, Allocator, []const u8, types.ToolCall) anyerror!ApprovalVerdict,
};

/// What a child reads when an ACP prompt is cancelled while asking the
/// person about an approval main's turn left unanswered.
const unanswered_cancelled_approval_feedback = "The prompt was cancelled before this request was answered.";

/// What a child reads when main's own check could not be made (R4.2).
const unchecked_approval_feedback = "fx could not check this request against your parent's permissions, so it was refused.";

/// What a subagent reads when its parent stopped it before answering.
const stopped_approval_feedback = "Your parent stopped you before answering this request. Do not retry it.";

/// What a subagent reads when its parent closed it before answering.
const parent_closed_approval_feedback = "Your parent closed you before answering this request. Do not retry it.";

/// What a subagent reads when the person closed it before its request was answered.
const user_closed_approval_feedback = "The person closed you before this request was answered. Do not retry it.";

/// What a child reads when fx ask refuses a request main left unanswered.
const unanswered_approval_feedback = "Your parent ended its turn without answering, so this request was refused.";

pub const ExecuteOptions = struct {
    observer: ?*execution_observation.Observer = null,
    caller_id: []const u8,
    invocation_id: []const u8,
    parent_permission_mode: types.PermissionMode = .yolo,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    defaults: Defaults,
    max_result_bytes: usize,
    timestamp_ms: i64,
    identity_epoch: u64 = 0,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// The caller's own worker, which `wait` blocks on.
    caller_worker: ?*worker_runtime.WorkerRuntime = null,
    /// The caller's turn so far, oldest first, ending with the reply that
    /// made this call. `wait` reads it for a user message with no answer.
    turn_messages: []const types.ChatMessage = &.{},
    /// Checks a subagent's waiting call as the caller's own, for `approve`.
    approval_check: ?ApprovalCheck = null,
    progress: ?ProgressSink = null,
    model_capability_resolver: ?model_capabilities.Resolver = null,
    model_override_resolver: ?ModelOverrideResolver = null,
};

const ManagedExecutionResult = struct {
    pending: bool = false,
    success: bool,
    body: []u8,
    /// The final status model is owned by the result allocator.
    final_status: ?types.SubagentStatus = null,
    /// The message made a new subagent, for its row (D101). The model's
    /// `body` does not change with it.
    started: bool = false,
};

pub const Runtime = struct {
    alloc: Allocator,
    /// The parent's children, borrowed until deinit (D22).
    children: *child_state.V2Children,
    root_id: []u8,
    host_authority: authority.HostResolver,
    child_runner: ChildRunner,
    /// Where this host's children report, set by its runtime.
    report_sink: ?ReportSink = null,
    approvals: approval_registry.Registry,
    authority_resolver: authority.Resolver,
    /// The profile each child started in, for its authority and prompt.
    profile_cache: ?authority.ProfileCache = null,
    managed: managed_owner.Owner,
    /// Guards admission, `pending`, and `busy`. Taken before the registry's
    /// lock and before the managed owner's.
    admission_mutex: std.Io.Mutex = .init,
    /// Messages for busy children, in the order they were sent.
    pending: std.ArrayList(Pending) = .empty,
    /// The children whose slot is running their work, between works too.
    busy: std.ArrayList([]u8) = .empty,
    /// Broadcast under `admission_mutex` when `busy` and `pending` become
    /// empty (`wakeIfQuietLocked`), which wakes `waitQuiet`.
    quiet_changed: std.Io.Condition = .init,
    /// A pipe this host writes one byte to each time it goes quiet, after
    /// `quiet` holds, so an owner that waits for its input too wakes for it,
    /// as ACP's reader does for a catalog update that waited for the
    /// subagents (`catalog_update.waitPlan`). The owner keeps it open until
    /// `deinit` has joined every child.
    quiet_wake: ?std.posix.fd_t = null,
    /// Signaled under `admission_mutex` when `closing` marks a child settling
    /// or drops it, the two states a close's wait looks for.
    closing_changed: std.Io.Condition = .init,
    /// The tool call that sent each work still running or waiting, so its
    /// report can point back at it. Guarded by `admission_mutex`.
    work_calls: std.ArrayList(WorkCall) = .empty,
    /// Children the user stopped on their own screen, with how many of the
    /// parent's messages waiting for them the stop dropped, until the
    /// stopped work's report or notice says so (`userStopped`).
    user_dropped: std.ArrayList(UserDrop) = .empty,
    /// The names of subagents the user closed, until main's message starts
    /// a new one under the name: main's status lists them, and that message
    /// says so, since the new one has none of the old one's history. Under
    /// `admission_mutex`.
    user_closed: std.ArrayList([]u8) = .empty,
    /// Children working on a turn their parent didn't start, as a work in
    /// the parent's log (`beginTurnWork`): the user's, typed on the child's
    /// screen, or one its own child's report woke.
    turn_works: std.ArrayList(TurnWork) = .empty,
    /// Children being closed for good (`closeChild`), until their close is
    /// written (`settleClose`) or its write fails: the list, the trace, and
    /// message admission all treat each as closing for that whole time
    /// (`tests/tla/subagent/StopMessage.tla` ClosingHoldsNothing). Guarded by
    /// `admission_mutex`.
    closing: std.ArrayList(Closing) = .empty,
    /// Children closed or closing whose agents the app has not yet dropped
    /// (`takeClosed`). Guarded by `admission_mutex`.
    closed_unseen: std.ArrayList([]u8) = .empty,
    /// Whether `closed_unseen` holds a child, read without the lock.
    closed_waiting: std.atomic.Value(bool) = .init(false),
    test_batch_roster_error: if (@import("builtin").is_test) ?anyerror else void = if (@import("builtin").is_test) null else {},
    /// Continuations `continueStoppedWorks` saved whose slots have not
    /// started yet, until `startHeldContinues`. Guarded by `admission_mutex`.
    held_continues: std.ArrayList(HeldContinue) = .empty,
    /// Whether `held_continues` holds one, read without the lock.
    continues_held: std.atomic.Value(bool) = .init(false),
    /// Messages waiting for a starting work's turn to begin. A close of
    /// their child marks them, so the message is refused instead of
    /// outliving the close. Guarded by `admission_mutex`.
    start_waits: std.ArrayList(*StartWait) = .empty,
    waiter_mutex: std.Io.Mutex = .init,
    /// The owner's worker while it waits in `wait`.
    waiter: ?*worker_runtime.WorkerRuntime = null,
    /// The id of the last `wait` call held back for the user's answer
    /// (`holdForUserAnswer`). Owned; guarded by `waiter_mutex`.
    held_wait_id: ?[]u8 = null,
    /// Whether this host's owner is itself a subagent, so a message to its
    /// parent has somewhere to go. Set by its runtime.
    owner_has_parent: bool = false,
    /// `teamNote`'s copy for the owner's turn `team_turn`, null when it
    /// had no subagents. Under `team_mutex`. Owned.
    team_note: ?[]u8 = null,
    team_turn: u64 = 0,
    team_mutex: std.Io.Mutex = .init,
    /// What each child that worked used since `trackUsage`, for a run that
    /// reports it (`fx ask --json`). Off for every other host. Guards itself.
    usage_ledger: usage_ledger.Ledger = .{},
    /// Set by ACP `reloadActiveSession` while cancelling the active prompt so
    /// `askUnansweredApprovals` and `answerApproval` leave waiting approvals
    /// unresolved for `interruptApprovalWaits` instead of waking children with
    /// a cancel denial (`tests/tla/subagent/ParentApproval.tla` `ReloadCancel`).
    interrupting_approval_waits: std.atomic.Value(bool) = .init(false),

    /// A host over a parent whose children live in its log (D22), returned
    /// only after abandoned child work has been recovered. Borrows
    /// `children` and the callback contexts until deinit; the parent stays
    /// open until then (`tests/tla/session_manager/Wiring.tla`
    /// ParentOutlivesChildren).
    pub fn create(
        alloc: Allocator,
        children: *child_state.V2Children,
        host_authority: authority.HostResolver,
        child_runner: ChildRunner,
    ) !*Runtime {
        const root_id = children.parent.id();
        try domain.validateId(root_id);
        const runtime = try alloc.create(Runtime);
        errdefer alloc.destroy(runtime);
        const owned_root = try alloc.dupe(u8, root_id);
        errdefer alloc.free(owned_root);
        runtime.* = .{
            .alloc = alloc,
            .children = children,
            .root_id = owned_root,
            .host_authority = host_authority,
            .child_runner = child_runner,
            .approvals = undefined,
            .authority_resolver = undefined,
            .managed = undefined,
        };
        runtime.approvals = .{
            .alloc = alloc,
        };
        // The session's own workspace, not the process's: an ACP session can be bound to another.
        runtime.profile_cache = .{ .alloc = alloc, .roots = .{ .home = io_mod.homeDir(), .workspace_root = children.workspace } };
        runtime.authority_resolver = .{
            .children = children,
            .root_id = runtime.root_id,
            .host = host_authority,
            .profiles = &runtime.profile_cache.?,
        };
        runtime.managed = runtime.managedOwnerValue();
        runtime.managed.on_end = .{ .context = runtime, .end_fn = workEnded };
        errdefer runtime.approvals.deinit();
        errdefer runtime.managed.deinit();
        try runtime.managed.recoverInterrupted();
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        self.managed.deinit();
        if (self.team_note) |note| self.alloc.free(note);
        for (self.pending.items) |*item| {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=host_closed", .{ item.child_id, item.work.id });
            item.deinit(self.alloc);
        }
        self.pending.deinit(self.alloc);
        for (self.busy.items) |id| self.alloc.free(id);
        self.busy.deinit(self.alloc);
        for (self.work_calls.items) |*call| call.deinit(self.alloc);
        self.work_calls.deinit(self.alloc);
        for (self.user_dropped.items) |drop| self.alloc.free(drop.child_id);
        self.user_dropped.deinit(self.alloc);
        for (self.user_closed.items) |name| self.alloc.free(name);
        self.user_closed.deinit(self.alloc);
        for (self.turn_works.items) |*work| work.deinit(self.alloc);
        self.turn_works.deinit(self.alloc);
        for (self.closing.items) |entry| {
            debug_trace.eventf("mailbox", "close_dropped", .{}, "child={s} reason=host_closed", .{entry.id});
            self.alloc.free(entry.id);
        }
        self.closing.deinit(self.alloc);
        for (self.closed_unseen.items) |id| self.alloc.free(id);
        self.closed_unseen.deinit(self.alloc);
        // Its work stays open in the log: the next open ends it interrupted
        // (D1) and continues the yielded turn again.
        for (self.held_continues.items) |*held| {
            debug_trace.eventf("mailbox", "continue_dropped", .{}, "child={s} work_id={s} reason=host_closed", .{ held.child_id, held.work_id });
            held.deinit(self.alloc);
        }
        self.held_continues.deinit(self.alloc);
        self.start_waits.deinit(self.alloc);
        if (self.held_wait_id) |id| self.alloc.free(id);
        self.usage_ledger.deinit(self.alloc);
        self.approvals.deinit();
        if (self.profile_cache) |*cache| cache.deinit();
        self.alloc.free(self.root_id);
        const alloc = self.alloc;
        self.* = undefined;
        alloc.destroy(self);
    }

    /// Points the host's callbacks, its child runner and its report sink,
    /// at a host context that moved; the children stay as they are. A sink
    /// left on the old context would post into memory no longer in use.
    /// `/close` is closing the tree this host belongs to: its subagents'
    /// works that end from now on owe no report. Call before their turns
    /// are cancelled.
    pub fn closeTree(self: *Runtime) void {
        self.managed.closeTree();
        debug_trace.eventf("mailbox", "tree_closed", .{}, "owner={s}", .{self.ownerName()});
    }

    /// Starts keeping what each child that works uses (`usage_ledger.zig`).
    /// Call before any child runs, from the command that reports it.
    pub fn trackUsage(self: *Runtime) void {
        self.usage_ledger.enable();
    }

    /// Child `child_id` opened a turn, so it did work in this run. Called from
    /// the thread that runs it.
    pub fn noteChildTurnStarted(self: *Runtime, child_id: []const u8, name: ?[]const u8) Allocator.Error!void {
        try self.usage_ledger.begin(self.alloc, child_id, name);
    }

    /// One reply of child `child_id` used `usage`. Called from the thread that
    /// runs it, so the count is right whether the turn ends well or is stopped.
    pub fn noteChildUsage(self: *Runtime, child_id: []const u8, usage: types.Usage) void {
        self.usage_ledger.add(child_id, usage);
    }

    /// What each child that worked used since `trackUsage`, in the order each
    /// first ran: a copy that the caller frees with `usage_ledger.freeEntries`.
    /// It is safe at any time; a child still at work adds to the ledger, not
    /// to the copy.
    pub fn usageSnapshot(self: *Runtime, alloc: Allocator) Allocator.Error![]usage_ledger.Entry {
        return self.usage_ledger.snapshot(alloc);
    }

    /// Marks the start of a reload interrupt sequence before cancelling the
    /// active prompt, so cancelled client permission checks leave waiting
    /// subagents unresolved for `interruptApprovalWaits` instead of waking
    /// them with a denial (`tests/tla/subagent/ParentApproval.tla` `ReloadCancel`).
    pub fn beginInterruptingApprovalWaits(self: *Runtime) void {
        self.interrupting_approval_waits.store(true, .seq_cst);
    }

    /// Clears the flag set by `beginInterruptingApprovalWaits` once reload
    /// interruption finishes.
    pub fn endInterruptingApprovalWaits(self: *Runtime) void {
        self.interrupting_approval_waits.store(false, .seq_cst);
    }

    /// Ends the turns of the children that wait on an approval, as a quit
    /// ends them: each work ends interrupted and owes its report, which the
    /// sink posts. The other children go on. Returns how many turns it ended.
    /// For a host whose approvals reach no one, so none waits for ever.
    pub fn interruptApprovalWaits(self: *Runtime) usize {
        const count = self.managed.interruptApprovalWaits();
        debug_trace.eventf("mailbox", "approval_waits_interrupted", .{}, "owner={s} count={d}", .{ self.ownerName(), count });
        return count;
    }

    pub fn rebindHost(
        self: *Runtime,
        host_context: ?*anyopaque,
        host_authority: authority.HostResolver,
    ) void {
        self.host_authority = host_authority;
        self.child_runner.context = host_context;
        if (self.report_sink) |*sink| sink.context = host_context;
        self.authority_resolver.children = self.children;
        self.authority_resolver.root_id = self.root_id;
        self.authority_resolver.host = host_authority;
        self.managed.children = self.children;
        self.managed.state_store.children = self.children;
        self.managed.services.context = self;
        self.managed.on_end = .{ .context = self, .end_fn = workEnded };
        self.managed.authority_resolver = &self.authority_resolver;
        self.managed.approvals = &self.approvals;
        self.managed.approval_note = .{ .context = self, .note_fn = noteApprovalHook };
    }

    /// Opens child `child_id`'s session for its own agent to hold, as main
    /// holds its own. The caller owns it.
    pub fn openChildSession(self: *Runtime, child_id: []const u8) !*session_adapter.Session {
        return managed_owner.openChildForAgent(&self.managed, child_id);
    }

    pub fn forgetJoinedSettings(self: *Runtime, child_id: []const u8) void {
        if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(child_id);
    }
    pub const ChildListing = struct {
        id: []u8,
        /// The name its parent gave it, or empty for a one-off.
        name: []u8,
        /// The profile it runs in. One started before subagents had a
        /// profile of their own runs as main.
        profile: []u8,
        /// What it is for (`Child.purpose`), or empty when it has none.
        purpose: []u8,
        /// How its last finished work ended, or null before it has finished
        /// one. Saved with the child, so a restart keeps it.
        last_outcome: ?child_state.Outcome = null,
    };

    /// The root's subagents in the order they started, after a restart too.
    /// Free with `freeChildListing`.
    pub fn listChildren(self: *Runtime, alloc: Allocator) ![]ChildListing {
        // Admission before the registry, as everywhere in this host.
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        // One closing is gone for the list already.
        var count: usize = 0;
        for (registry.children) |child| {
            if (self.closingIndexLocked(child.id) == null) count += 1;
        }
        const listing = try alloc.alloc(ChildListing, count);
        var filled: usize = 0;
        errdefer {
            for (listing[0..filled]) |entry| freeListed(alloc, entry);
            alloc.free(listing);
        }
        for (registry.children) |child| {
            if (self.closingIndexLocked(child.id) != null) continue;
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            const name = try alloc.dupe(u8, child.agentName() orelse "");
            errdefer alloc.free(name);
            const profile = try alloc.dupe(u8, child.profile orelse profiles.main_name);
            errdefer alloc.free(profile);
            listing[filled] = .{
                .id = id,
                .name = name,
                .profile = profile,
                .purpose = try alloc.dupe(u8, child.purpose orelse ""),
                .last_outcome = child.last_outcome,
            };
            filled += 1;
        }
        return listing;
    }

    pub fn freeChildListing(alloc: Allocator, listing: []ChildListing) void {
        for (listing) |entry| freeListed(alloc, entry);
        alloc.free(listing);
    }

    fn freeListed(alloc: Allocator, entry: ChildListing) void {
        alloc.free(entry.id);
        alloc.free(entry.name);
        alloc.free(entry.profile);
        alloc.free(entry.purpose);
    }

    /// What `/trace` says of one subagent from the registry.
    pub const TraceChild = struct {
        id: []u8,
        phase: child_state.Phase,
        /// How its last piece of work ended, or null before its first ends.
        last_outcome: ?child_state.Outcome,
        /// Why that work failed, or empty.
        last_failure: []u8,
        /// Whether `/close` is closing it.
        closing: bool,
    };

    /// Every subagent of the root, with its work phase and last outcome,
    /// one that is closing too, for `/trace` on the terminal's thread, which
    /// must not wait: null while another thread holds this host's admission
    /// lock or the registry. It reads the registry without its change lock,
    /// which the registry allows, so it gets the last save. `alloc` owns the
    /// listing: `/trace` passes an arena, and this file's tests free it with
    /// `freeTraceChildren`.
    pub fn tryTraceChildren(self: *Runtime, alloc: Allocator) !?[]TraceChild {
        // Admission before the registry, as everywhere in this host.
        if (!self.admission_mutex.tryLock()) return null;
        defer self.admission_mutex.unlock(io_mod.getIo());
        var registry = (try self.managed.state_store.tryLoad(alloc)) orelse return null;
        defer registry.deinit(alloc);
        const listing = try alloc.alloc(TraceChild, registry.children.len);
        var filled: usize = 0;
        errdefer {
            for (listing[0..filled]) |entry| freeTraced(alloc, entry);
            alloc.free(listing);
        }
        for (registry.children) |child| {
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            const failure = if (child.last_failure) |*diagnostic| diagnostic.view() else "";
            listing[filled] = .{
                .id = id,
                .phase = child.phase,
                .last_outcome = child.last_outcome,
                .last_failure = try alloc.dupe(u8, failure),
                .closing = self.closingIndexLocked(child.id) != null,
            };
            filled += 1;
        }
        return listing;
    }

    fn freeTraceChildren(alloc: Allocator, listing: []TraceChild) void {
        for (listing) |entry| freeTraced(alloc, entry);
        alloc.free(listing);
    }

    fn freeTraced(alloc: Allocator, entry: TraceChild) void {
        alloc.free(entry.id);
        alloc.free(entry.last_failure);
    }

    /// A child's saved conversation, read without opening it. The caller
    /// owns the turns (`types.freeHistoryTurnSlice`).
    pub fn childHistory(self: *Runtime, alloc: Allocator, child_id: []const u8) ![]types.HistoryTurn {
        return self.children.parent.store.childHistory(alloc, child_id);
    }

    /// A child's saved title, read without opening it; null when it has
    /// none. Caller owns it.
    pub fn childTitle(self: *Runtime, alloc: Allocator, child_id: []const u8) !?[]u8 {
        return self.children.parent.store.childTitle(alloc, child_id);
    }

    /// What a turn the user starts on a subagent's own screen runs under.
    pub const UserTurnAdmission = struct {
        admission: domain.AdmissionSnapshot,
        /// The child's instructions, for its system prompt. Owned.
        instructions: []u8,

        pub fn deinit(self: *UserTurnAdmission, alloc: Allocator) void {
            self.admission.deinit(alloc);
            alloc.free(self.instructions);
            self.* = undefined;
        }
    };

    /// Admits a turn the user starts on child `child_id`'s own screen,
    /// captured as a run's admission is, from the child's saved preferences,
    /// so its profile and main's live permissions limit it the same way.
    /// The registry is not changed: no work of main's is started, and
    /// a run main sends meanwhile waits for the turn to end. A one-off ran a
    /// single task for main and takes no turns of the user's. The caller owns
    /// the result.
    pub fn admitUserTurn(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        permission_mode: types.PermissionMode,
    ) !UserTurnAdmission {
        const instructions = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(alloc);
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildUnavailable;
            if (child.agentName() == null) return error.OneOffChild;
            break :blk try alloc.dupe(u8, child.instructions());
        };
        errdefer alloc.free(instructions);
        var preferences = try managed_owner.readChildPreferences(&self.managed, child_id);
        defer preferences.deinit(self.managed.alloc);
        var joined: ?child_state.ChildSettings = null;
        defer if (joined) |*settings| settings.deinit(self.managed.alloc);
        if (comptime !host_target.is_wasm) {
            joined = try self.managed.peekJoinedSettings(self.managed.alloc, child_id);
            if (joined) |settings| {
                const choices = self.children.parent.store.childChoices(child_id) catch |err| return err;
                _ = try settings.apply(self.managed.alloc, &preferences, choices);
            }
        }
        var snapshot = try self.authority_resolver.resolveForUser(alloc, child_id, permission_mode);
        defer snapshot.deinit(alloc);
        const admission = try admissionFrom(alloc, .{
            .child_id = child_id,
            .parent_id = self.managed.state_store.parent_id,
            .source_id = self.managed.state_store.parent_id,
            .preferences = managed_owner.turnPreferencesForDurable(preferences),
        }, &snapshot);
        if (comptime !host_target.is_wasm) if (joined != null) self.managed.forgetJoinedSettings(child_id);
        return .{ .admission = admission, .instructions = instructions };
    }

    /// The resolver that decides a child's tools and permissions, for a
    /// turn's live authority.
    pub fn authorityResolver(self: *Runtime) *authority.Resolver {
        return &self.authority_resolver;
    }

    pub fn issueOperationIdentity(
        self: *Runtime,
        invocation_id: []const u8,
    ) u64 {
        _ = self;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("model");
        hash.update(&.{0});
        hash.update(invocation_id);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return std.mem.readInt(u64, digest[0..8], .little) | 1;
    }

    pub fn executeManaged(
        self: *Runtime,
        alloc: Allocator,
        request: *model_contract.Request,
        options: ExecuteOptions,
    ) !ManagedExecutionResult {
        const identity_epoch = if (options.identity_epoch != 0)
            options.identity_epoch
        else
            self.issueOperationIdentity(options.invocation_id);
        const operation_id = try operationIdAlloc(
            alloc,
            options.invocation_id,
            identity_epoch,
        );
        defer alloc.free(operation_id);
        const from_root = std.mem.eql(u8, options.caller_id, self.root_id);

        switch (request.*) {
            .wait => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.waitForMail(alloc, options);
            },
            .status => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.statusOf(alloc, request.status.agent);
            },
            .stop => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.stopChild(alloc, request.stop.agent);
            },
            .close => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return switch (request.close) {
                    .one => |agent| self.closeNamed(alloc, agent),
                    .many => |agents_list| self.closeMany(alloc, agents_list),
                };
            },
            .approve => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.answerApproval(alloc, request.approve.agent, .once, null, options.approval_check);
            },
            .deny => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.answerApproval(alloc, request.deny.agent, .deny, request.deny.message, null);
            },
            .message => {},
        }
        if (request.toParent()) return self.messageParent(alloc, request.message.message, options, from_root);
        if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });

        var profile_arena = std.heap.ArenaAllocator.init(alloc);
        defer profile_arena.deinit();
        var prepared = try self.prepareMessage(profile_arena.allocator(), request.*, options);
        if (prepared.rejection) |failure| return self.encodeManaged(alloc, failure);
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        const fingerprint = model_contract.requestFingerprint(request.*);
        if (self.managed.feedbackReplay(operation_id, fingerprint)) |replay| {
            return switch (replay) {
                .receipt => |delivery| self.encodeManaged(alloc, model_contract.feedbackResult(delivery, self.reportRuleOf(request.message.agent))),
                else => self.refuse(alloc, .operation_conflict),
            };
        }
        // Remembered before admission, which can start the work and see it
        // end before returning. Only a started or waiting work keeps it.
        try self.rememberCall(operation_id, options.invocation_id);
        var keep_call = false;
        defer if (!keep_call) self.forgetCall(operation_id);
        var admission_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer admission_arena.deinit();
        const admission_alloc = admission_arena.allocator();
        const agent = request.message.agent;
        var retry_lookup = false;
        var retry_feedback = false;
        admit: while (true) {
            var admitted = try self.admitAndStartManagedWork(admission_alloc, request.*, operation_id, prepared.options, prepared.resolved_model, prepared.started_with, prepared.existing);
            defer admitted.deinit(admission_alloc);
            switch (admitted) {
                .lookup_again => {
                    if (retry_lookup) return self.refuse(alloc, .state_unavailable);
                    retry_lookup = true;
                    prepared = try self.prepareMessage(profile_arena.allocator(), request.*, options);
                    if (prepared.rejection) |failure| return self.encodeManaged(alloc, failure);
                    continue :admit;
                },
                .feedback => |target| {
                    var accepted_plan: ?SettingsPlan = null;
                    const delivery = steer: {
                        self.admission_mutex.lockUncancelable(io_mod.getIo());
                        defer self.admission_mutex.unlock(io_mod.getIo());
                        // Older messages for this child wait their turn; a new one
                        // never joins the running turn past them. A turn the user
                        // started has no slot to join, so they wait for it too.
                        // A child being closed takes no next turn, and what
                        // waits for it goes with the close, so it refuses the
                        // message as admission does
                        // (`tests/tla/subagent/StopMessage.tla`
                        // RefusedOnlyWhenClosing).
                        if (self.closingIndexLocked(target.child_id) != null) return self.refuse(alloc, .child_closing);
                        // A Ctrl+G since admission refuses the message where
                        // it lands: the running turn's worker refuses steering
                        // (`managed_owner.steer` answers `.restarting`), and
                        // `queuePendingLocked` refuses to queue it
                        // (`tests/tla/recovery/RestartWait.tla` NoMailLostAtExit).
                        var turned_away = false;
                        if (!self.hasPendingLocked(target.child_id) and !self.inTurnWorkLocked(target.child_id)) {
                            // Read before `steer`, so a change of the start
                            // after it ends the wait below.
                            var seen = self.managed.startChanges();
                            if (comptime !host_target.is_wasm) accepted_plan = try self.planMessageSettings(admission_alloc, prepared, request, target.child_id);
                            var result = try self.managed.steer(target.child_id, target.work_id, operation_id, fingerprint, request.message.message, request.message.report, if (accepted_plan) |p| p.work else null);
                            // The work main started has not begun its turn: wait
                            // for it with the lock released, so other calls and
                            // ends go on, then send the message into that turn
                            // (`tests/tla/subagent/StopMessage.tla`
                            // JoinsStartingWork). Only a stuck start reaches the
                            // limit, which leaves the message for the next turn.
                            if (result == .starting) {
                                var start_wait: StartWait = .{ .child_id = target.child_id };
                                try self.start_waits.append(self.alloc, &start_wait);
                                defer self.removeStartWaitLocked(&start_wait);
                                debug_trace.eventf("mailbox", "message_waits_start", .{}, "child={s} work_id={s}", .{ target.child_id, target.work_id });
                                start_test_controls.startWaitBegins(target.child_id);
                                const limit_ms = start_test_controls.waitLimitMs();
                                const deadline = io_mod.awakeMilliTimestamp() +| @as(i64, @intCast(@min(limit_ms, std.math.maxInt(i64))));
                                // Main's cancel and fx's wait to restart send no
                                // signal, so while either can come the wait looks
                                // at them again every `start_wait_recheck_ms`.
                                // Every other change ends it at once
                                // (`managed_owner.Owner.start_changes`).
                                const rechecks = options.cancel_flag != null or self.child_runner.restart_waits_fn != null;
                                while (result == .starting) {
                                    const now = io_mod.awakeMilliTimestamp();
                                    if (now >= deadline) {
                                        debug_trace.eventf("mailbox", "message_start_wait_expired", .{}, "child={s} work_id={s} limit_ms={d}", .{ target.child_id, target.work_id, limit_ms });
                                        result = .waiting;
                                        break;
                                    }
                                    const wait_ms = if (rechecks) @min(deadline - now, start_wait_recheck_ms) else deadline - now;
                                    self.admission_mutex.unlock(io_mod.getIo());
                                    self.managed.awaitStartChange(seen, .{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } });
                                    self.admission_mutex.lockUncancelable(io_mod.getIo());
                                    seen = self.managed.startChanges();
                                    // Main's turn was cancelled, or fx is quitting.
                                    if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
                                    // The child may have been closed, or a message may
                                    // have queued for it, while the lock was free.
                                    if (start_wait.closed or self.closingIndexLocked(target.child_id) != null) return self.refuse(alloc, .child_closing);
                                    // Once fx waits to restart, the start is not
                                    // waited for: main's turn goes on to its stop.
                                    if (self.restartWaits()) return self.refuse(alloc, .child_restarting);
                                    if (self.hasPendingLocked(target.child_id) or self.inTurnWorkLocked(target.child_id)) {
                                        result = .waiting;
                                        break;
                                    }
                                    if (comptime !host_target.is_wasm) accepted_plan = try self.planMessageSettings(admission_alloc, prepared, request, target.child_id);
                                    result = try self.managed.steer(target.child_id, target.work_id, operation_id, fingerprint, request.message.message, request.message.report, if (accepted_plan) |p| p.work else null);
                                }
                            }
                            switch (result) {
                                .receipt => |delivery| break :steer delivery,
                                // An ended work, or one a stop is ending, takes the
                                // message as its next turn: the stop told the
                                // parent the turn ended. A start past the limit
                                // does the same.
                                .waiting, .stopping, .starting => turned_away = true,
                                .capacity => {
                                    var buf: [sent_result_bytes]u8 = undefined;
                                    return self.encodeManaged(alloc, .{ .ok = false, .error_code = "feedback_capacity", .result = capacityResult(&buf, agent) });
                                },
                                .restarting => return self.refuse(alloc, .child_restarting),
                                .unavailable => return self.refuse(alloc, .state_unavailable),
                                .cancelled => return self.refuse(alloc, .child_cancelled),
                                .conflict => return self.refuse(alloc, .operation_conflict),
                            }
                        }
                        // The work ended while this message waited for the lock,
                        // and nothing keeps the child busy any more: admit the
                        // message again, so it starts a work rather than waiting
                        // for a turn no end will start. When the second pass
                        // finds the same, the registry shows a work that nothing
                        // runs, so no end will start what waits for this child:
                        // the message is refused, not queued.
                        if (turned_away and !self.isBusyLocked(target.child_id) and !self.inTurnWorkLocked(target.child_id)) {
                            if (!retry_feedback) {
                                retry_feedback = true;
                                continue :admit;
                            }
                            debug_trace.eventf("mailbox", "message_refused_unstartable", .{}, "child={s} work_id={s}", .{ target.child_id, target.work_id });
                            return self.refuse(alloc, .state_unavailable);
                        }
                        // It waits, and starts the child's next turn.
                        if (comptime !host_target.is_wasm) accepted_plan = try self.planMessageSettings(admission_alloc, prepared, request, target.child_id);
                        self.queuePendingLocked(target.child_id, agent, operation_id, fingerprint, request.*, request.message.report, prepared.options, prepared.resolved_model, if (accepted_plan) |p| p.work else null) catch |err| switch (err) {
                            error.QueueFull => return self.refuse(alloc, .{ .queue_full = .subagent }),
                            error.ReceiverRestarting => return self.refuse(alloc, .child_restarting),
                            else => |other| return other,
                        };
                        keep_call = true;
                        if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = target.child_id, .work_id = operation_id, .phase = .dispatched } });
                        var buf: [sent_result_bytes]u8 = undefined;
                        const rule = self.waitingRuleLocked(target.child_id) orelse self.reportRuleOf(agent);
                        const queued = queuedResult(&buf, agent, rule);
                        const result = try replyWithSettings(alloc, queued, if (accepted_plan) |p| p.reply else null, false);
                        return self.encodeManaged(alloc, .{ .ok = true, .result = result });
                    };
                    if (comptime builtin.is_test) if (test_after_steer) |hook| hook(self, target.child_id);
                    debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=joined receipt={s} operation={s}", .{ target.child_id, target.work_id, @tagName(delivery), operation_id });
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{
                        .call_id = options.invocation_id,
                        .child_id = target.child_id,
                        .work_id = target.work_id,
                        .operation_id = operation_id,
                        .phase = switch (delivery) {
                            .queued => .feedback_queued,
                            .applied => .feedback_applied,
                            .not_applied => .feedback_not_applied,
                        },
                    } });
                    var feedback = model_contract.feedbackResult(delivery, self.reportRuleOf(agent));
                    if (delivery != .not_applied) if (accepted_plan) |p| if (p.reply != null) {
                        if (feedback.result) |base| feedback.result = try replyWithSettings(alloc, base, p.reply, false);
                    };
                    return self.encodeManaged(alloc, feedback);
                },
                .rejected => |failure| return self.refuse(alloc, failure.refusal),
                .ready => |ready| {
                    keep_call = true;
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = ready.child_id, .work_id = operation_id, .phase = .dispatched } });
                    var buf: [sent_result_bytes]u8 = undefined;
                    const sent = sentResult(&buf, agent, self.owner_has_parent, self.reportRuleOf(agent));
                    if (!ready.created) {
                        const result = try replyWithSettings(alloc, sent, ready.reply, true);
                        return self.encodeManaged(alloc, .{ .ok = true, .result = result });
                    }
                    var scratch = std.heap.ArenaAllocator.init(alloc);
                    defer scratch.deinit();
                    // The list is extra: without it the answer still goes.
                    const idle = self.idleOthers(scratch.allocator(), ready.child_id) catch |err| unread: {
                        debug_trace.eventf("mailbox", "idle_list_unavailable", .{}, "child={s} err={s}", .{ ready.child_id, @errorName(err) });
                        break :unread &.{};
                    };
                    var answer = try self.encodeManaged(alloc, .{ .ok = true, .result = try startedResult(scratch.allocator(), sent, agent, ready.user_closed, idle) });
                    answer.started = true;
                    return answer;
                },
                .start_failed => |failed| {
                    var buf: [start_failed_result_bytes]u8 = undefined;
                    const result = if (failed.ended) startFailedResult(&buf, agent, failed.cause) else startFailedStuckResult(&buf, agent, failed.cause);
                    return self.encodeManaged(alloc, .{ .ok = false, .error_code = "start_failed", .result = result });
                },
                .completed => |completed| {
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = completed.child_id, .work_id = operation_id, .phase = .replayed } });
                    return self.encodeManaged(alloc, .{ .ok = true, .result = "This message was sent earlier, and the subagent's work on it has ended. Its report went to you then." });
                },
            }
        }
        unreachable;
    }

    const WorkCall = struct {
        work_id: []u8,
        call_id: []u8,

        fn deinit(self: *WorkCall, alloc: Allocator) void {
            alloc.free(self.work_id);
            alloc.free(self.call_id);
        }
    };

    fn rememberCall(self: *Runtime, work_id: []const u8, call_id: []const u8) !void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.work_calls.items) |call| if (std.mem.eql(u8, call.work_id, work_id)) return;
        const owned_work = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(owned_work);
        const owned_call = try self.alloc.dupe(u8, call_id);
        errdefer self.alloc.free(owned_call);
        try self.work_calls.append(self.alloc, .{ .work_id = owned_work, .call_id = owned_call });
    }

    fn forgetCall(self: *Runtime, work_id: []const u8) void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        self.forgetCallLocked(work_id);
    }

    fn forgetCallLocked(self: *Runtime, work_id: []const u8) void {
        for (self.work_calls.items, 0..) |*call, i| {
            if (!std.mem.eql(u8, call.work_id, work_id)) continue;
            call.deinit(self.alloc);
            _ = self.work_calls.swapRemove(i);
            return;
        }
    }

    /// The call that sent `work_id`, copied into `a`, or empty.
    fn callOf(self: *Runtime, a: Allocator, work_id: []const u8) []const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.work_calls.items) |call| {
            if (std.mem.eql(u8, call.work_id, work_id)) return a.dupe(u8, call.call_id) catch "";
        }
        return "";
    }

    /// A message for a busy child, waiting to start its next turn.
    const Pending = struct {
        child_id: []u8,
        agent: []u8,
        work: child_state.ActiveWork,
        /// The report rule the message names, which the work it starts
        /// takes (`saveNextWorkLocked`). Null when it names none.
        rule: ?reports.Rule = null,

        fn deinit(self: *Pending, alloc: Allocator) void {
            alloc.free(self.child_id);
            alloc.free(self.agent);
            self.work.deinit(alloc);
        }
    };

    /// How many messages may wait for one busy child: the one cap on an
    /// agent's queue of other agents' messages.
    const max_pending_per_child: usize = agent_frame.queue_cap;

    fn hasPendingLocked(self: *const Runtime, child_id: []const u8) bool {
        for (self.pending.items) |item| if (std.mem.eql(u8, item.child_id, child_id)) return true;
        return false;
    }

    /// The newest report rule a message waiting for `child_id` names, which
    /// the work they start takes, or null when none names one.
    fn waitingRuleLocked(self: *const Runtime, child_id: []const u8) ?reports.Rule {
        var newest: ?reports.Rule = null;
        for (self.pending.items) |item| {
            if (!std.mem.eql(u8, item.child_id, child_id)) continue;
            if (item.rule) |rule| newest = rule;
        }
        return newest;
    }

    /// Queues a message behind the child's running turn, under the report
    /// `rule` it names, if any. A call replayed with the same operation is
    /// queued once, and changes no rule. Once fx waits to restart, it
    /// refuses: fx would exit without the message. Ctrl+G reads the waiting
    /// messages again under this lock after it asks the turns to stop
    /// (`app_upgrade_runtime` `applyReadyUpgradeWithDeps`), so each one is
    /// either seen there or refused here
    /// (`tests/tla/recovery/RestartWait.tla` NoMailLostAtExit).
    fn queuePendingLocked(
        self: *Runtime,
        child_id: []const u8,
        agent: []const u8,
        operation_id: []const u8,
        fingerprint: [32]u8,
        request: model_contract.Request,
        rule: ?reports.Rule,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        work_settings: ?child_state.ChildSettings,
    ) !void {
        if (self.restartWaits()) return error.ReceiverRestarting;
        var waiting: usize = 0;
        for (self.pending.items) |item| {
            if (std.mem.eql(u8, item.work.id, operation_id)) return;
            if (std.mem.eql(u8, item.child_id, child_id)) waiting += 1;
        }
        if (waiting >= max_pending_per_child) return error.QueueFull;
        try self.ensureManagedChildSeed(child_id, effectiveDefaults(options.defaults, request.override(), resolved_model), true);
        var work = try makeManagedWork(self.alloc, operation_id, fingerprint, request, options);
        errdefer work.deinit(self.alloc);
        if (comptime !host_target.is_wasm) try setActiveWorkSettings(self.alloc, &work, work_settings);
        const owned_child = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child);
        const owned_agent = try self.alloc.dupe(u8, agent);
        errdefer self.alloc.free(owned_agent);
        try self.pending.append(self.alloc, .{ .child_id = owned_child, .agent = owned_agent, .work = work, .rule = rule });
        // The rule holds from now on. The running work's end writes it. With
        // no work running, as after an end the host has not settled, no line
        // would, so only the work this message starts takes it, and a message
        // dropped before then changes no rule
        // (`tests/tla/subagent/SteerQueue.tla` IdleRuleLogged). No message
        // joins the running turn past a waiting one, so the newest waiting
        // rule is the newest rule.
        if (rule) |value| _ = self.managed.setRunningReportRule(child_id, value);
        // A message waiting for this child's start now waits behind it.
        self.managed.noteStartChange();
        debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=queued waiting={d}", .{ child_id, operation_id, waiting + 1 });
    }

    /// Drops every message waiting for `child_id`, returning how many.
    fn dropPendingLocked(self: *Runtime, child_id: []const u8, reason: []const u8) usize {
        var dropped: usize = 0;
        var index: usize = 0;
        while (index < self.pending.items.len) {
            if (!std.mem.eql(u8, self.pending.items[index].child_id, child_id)) {
                index += 1;
                continue;
            }
            var item = self.takePendingLocked(index);
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ child_id, item.work.id, reason });
            self.forgetCallLocked(item.work.id);
            item.deinit(self.alloc);
            dropped += 1;
        }
        return dropped;
    }

    fn isBusyLocked(self: *const Runtime, child_id: []const u8) bool {
        for (self.busy.items) |id| if (std.mem.eql(u8, id, child_id)) return true;
        return false;
    }

    fn markBusyLocked(self: *Runtime, child_id: []const u8) !void {
        if (self.isBusyLocked(child_id)) return;
        const owned = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned);
        try self.busy.append(self.alloc, owned);
    }

    fn clearBusyLocked(self: *Runtime, child_id: []const u8) void {
        for (self.busy.items, 0..) |id, index| if (std.mem.eql(u8, id, child_id)) {
            self.alloc.free(self.busy.swapRemove(index));
            self.wakeIfQuietLocked();
            return;
        };
    }

    /// Removes the message at `index` from `pending`; the caller owns it.
    fn takePendingLocked(self: *Runtime, index: usize) Pending {
        const item = self.pending.orderedRemove(index);
        self.wakeIfQuietLocked();
        return item;
    }

    fn quietLocked(self: *const Runtime) bool {
        return self.busy.items.len == 0 and self.pending.items.len == 0;
    }

    fn wakeIfQuietLocked(self: *Runtime) void {
        if (!self.quietLocked()) return;
        self.quiet_changed.broadcast(io_mod.getIo());
        if (comptime host_target.is_wasm) return;
        // A write that fails finds the pipe full, which already holds a wake.
        if (self.quiet_wake) |fd| _ = std.c.write(fd, &[1]u8{0}, 1);
    }

    /// Whether any child is working, or a message waits for one.
    fn anyWorking(self: *Runtime) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return !self.quietLocked();
    }

    /// Whether nothing in this host's tree can still post to its owner:
    /// no child works and no message waits for one. `fx ask` and ACP finish
    /// only then.
    pub fn quiet(self: *Runtime) bool {
        return !self.anyWorking();
    }

    /// Blocks until `quiet` holds, or until `timeout` passes. The host wakes
    /// it when its last child stops working and no message waits.
    pub fn waitQuiet(self: *Runtime, timeout: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        const io = io_mod.getIo();
        const deadline = timeout.toDeadline(io);
        self.admission_mutex.lockUncancelable(io);
        defer self.admission_mutex.unlock(io);
        while (!self.quietLocked()) try self.quiet_changed.waitTimeout(io, &self.admission_mutex, deadline);
    }

    /// Whether a work this host started has not begun its turn on its
    /// subagent's worker and its end is not saved yet
    /// (`managed_owner.Owner.startInFlight`). An upgrade's restart waits
    /// for it.
    pub fn startInFlight(self: *Runtime) bool {
        return self.managed.startInFlight();
    }

    /// Whether a message from the parent waits for `child_id` to start its
    /// next work.
    pub fn hasWaitingMessage(self: *Runtime, child_id: []const u8) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return self.hasPendingLocked(child_id);
    }

    /// The name of a subagent that a message waits for in this host, copied
    /// into `buf`, whether or not the app lists the subagent yet; null when
    /// none waits. A name longer than `buf` is cut.
    pub fn waitingMessageAgent(self: *Runtime, buf: []u8) ?[]const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.pending.items.len == 0) return null;
        const name = self.pending.items[0].agent;
        const len = @min(name.len, buf.len);
        @memcpy(buf[0..len], name[0..len]);
        return buf[0..len];
    }

    /// Whether mail for this host's owner is still in its runtime's hands,
    /// not yet on the owner's worker (`ReportSink.mail_waiting_fn`).
    fn mailOnTheWay(self: *Runtime) bool {
        const sink = self.report_sink orelse return false;
        return sink.mailWaiting(self);
    }

    /// Whether no mail can still reach `worker`, the owner's: no child works,
    /// no mail is on its way, and none waits in the queue, read in that
    /// order. A child posts its report before it stops counting as working,
    /// and its runtime keeps the report until the worker has it, so each read
    /// still sees what the read before it missed.
    fn nothingCanArrive(self: *Runtime, worker: *worker_runtime.WorkerRuntime) bool {
        if (self.anyWorking()) return false;
        if (self.mailOnTheWay()) return false;
        return worker.queuedPromptCount() == 0;
    }

    /// Whether no mail is queued or on its way and every working child is
    /// already blocked on a noted approval that this owner must answer.
    fn onlyNotedApprovalsRemain(self: *Runtime, worker: *worker_runtime.WorkerRuntime) bool {
        if (self.mailOnTheWay() or worker.queuedPromptCount() > 0) return false;
        return self.approvals.allPendingNoted(self.root_id) and self.onlyApprovalWaits();
    }

    const WaitOutcome = union(enum) {
        quiet,
        approvals_waiting,
        wake: worker_runtime.WorkerRuntime.PostWake,
    };

    /// How long a `wait` blocks before it looks again at mail on its way,
    /// which can be dropped without a post or nudge to wake the wait.
    const handoff_recheck_ms = 50;

    /// Blocks `wait` until a post, a nudge, a stop, nothing left to arrive, or
    /// only noted approvals left for this owner to answer. While mail is on its
    /// way, or a child's approval is registered but not yet marked noted, it
    /// looks again every `handoff_recheck_ms`.
    /// A set `cancel` returns `.stopped`, polled every `cancel_poll` if external.
    fn awaitPost(
        self: *Runtime,
        worker: *worker_runtime.WorkerRuntime,
        cancel: ?*const std.atomic.Value(bool),
    ) WaitOutcome {
        const recheck: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(handoff_recheck_ms), .clock = .awake } };
        const external_cancel = cancel != null and cancel != &worker.worker_cancel_requested;
        while (self.mailOnTheWay() or (self.onlyApprovalWaits() and !self.approvals.allPendingNoted(self.root_id))) {
            if (cancel) |flag| if (flag.load(.seq_cst)) return .{ .wake = .stopped };
            if (worker.waitForPostOrNudgeTimeout(recheck)) |wake| return .{ .wake = wake };
        }
        if (cancel) |flag| if (flag.load(.seq_cst)) return .{ .wake = .stopped };
        if (self.nothingCanArrive(worker)) return .quiet;
        if (self.onlyNotedApprovalsRemain(worker)) return .approvals_waiting;
        end_test_controls.noteWaitBlocking();
        if (!external_cancel) return .{ .wake = worker.waitForPostOrNudge() };
        while (true) {
            if (cancel.?.load(.seq_cst)) return .{ .wake = .stopped };
            if (worker.waitForPostOrNudgeTimeout(cancel_poll)) |wake| return .{ .wake = wake };
        }
    }

    pub const TreeWake = enum { mail, quiet, stopped, approvals_unanswered };
    pub const cancel_poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

    /// For a runtime that finishes only once its tree is quiet, as `fx ask`
    /// and `fx acp` do: blocks until mail is queued for `worker`, nothing in
    /// this host can still post, `worker` is stopped, or the only work left is
    /// noted approval requests (`fx ask` refuses them as `Fallback`, and ACP
    /// asks the client as `AskClient` in `tests/tla/subagent/ParentApproval.tla`).
    /// A child posts its report before it stops counting as working, so `quiet`
    /// never leaves one behind. A set `cancel` stops it too. It is rechecked
    /// every `cancel_poll`, so a signal handler may set it without waking
    /// anything.
    pub fn awaitMailOrQuiet(
        self: *Runtime,
        worker: *worker_runtime.WorkerRuntime,
        cancel: ?*const std.atomic.Value(bool),
    ) TreeWake {
        self.setWaiter(worker);
        defer self.setWaiter(null);
        while (true) {
            if (cancel) |flag| if (flag.load(.seq_cst)) return .stopped;
            if (worker.queuedPromptCount() > 0) return .mail;
            if (!self.anyWorking()) return .quiet;
            // The registry check is cheap and the phase read loads the state
            // store, so the cheap one decides first.
            if (self.approvals.allPendingNoted(self.root_id) and self.onlyApprovalWaits()) return .approvals_unanswered;
            // The timed wait is the wake: the mark after `PostNote` wakes
            // nobody, and each re-check finds it (`ParentApproval.tla` `Wake`).
            const wake = worker.waitForPostOrNudgeTimeout(cancel_poll) orelse continue;
            switch (wake) {
                .posted => return .mail,
                .nudged, .nudged_for_restart => continue,
                .stopped => return .stopped,
            }
        }
    }

    /// Whether every child that still works waits on an approval the registry
    /// holds: its turn does not run, and no message waits for it. Refusing
    /// those requests then leaves nothing here running.
    fn onlyApprovalWaits(self: *Runtime) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.pending.items.len > 0 or self.busy.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "approval wait check failed err={s}", .{@errorName(err)});
            return false;
        };
        for (self.busy.items) |id| {
            const child = registry.findById(id) orelse return false;
            if (child.phase != .awaiting_approval) return false;
        }
        return true;
    }

    /// fx ask's fallback: refuses every approval request main's turn left
    /// unanswered, with the reason the subagents read, and returns how many.
    /// Logged so none is dropped silently (RULES.md R3.8).
    pub fn refuseUnansweredApprovals(self: *Runtime) usize {
        const counts = self.approvals.refuseNoted(self.root_id, unanswered_approval_feedback);
        debug_trace.eventf("mailbox", "approvals_refused_unanswered", .{}, "owner={s} refused={d} gone={d}", .{ self.ownerName(), counts.accepted, counts.gone });
        return counts.accepted + counts.gone;
    }

    fn agentNameForChild(self: *Runtime, alloc: Allocator, child_id: []const u8) ![]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        const child = registry.findById(child_id) orelse return try alloc.dupe(u8, child_id);
        return try alloc.dupe(u8, child.agentName() orelse child_id);
    }

    /// ACP's unanswered handler: asks the host's permission path for each noted
    /// approval request main's turn left unanswered (the same set `refuseNoted`
    /// acts on), without holding `admission_mutex` or the state-store lock
    /// while waiting for the person, and resolves each request with the answer
    /// (`tests/tla/subagent/ParentApproval.tla` `AskClient`). Logged so none is
    /// dropped silently (RULES.md R3.8).
    pub fn askUnansweredApprovals(
        self: *Runtime,
        cancel: ?*const std.atomic.Value(bool),
        check: UnansweredApprovalCheck,
    ) usize {
        var snapshot_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer snapshot_arena.deinit();
        const request_ids = self.approvals.notedRequestIds(snapshot_arena.allocator(), self.root_id) catch |err| {
            debug_trace.logf("subagent", "unanswered approval snapshot failed owner={s} err={s}", .{ self.ownerName(), @errorName(err) });
            return 0;
        };

        var answered: usize = 0;
        var gone: usize = 0;
        var cancelled = if (cancel) |flag| flag.load(.seq_cst) else false;
        for (request_ids) |request_id| {
            if (cancel) |flag| if (flag.load(.seq_cst)) {
                cancelled = true;
            };
            if (cancelled and self.interrupting_approval_waits.load(.seq_cst)) {
                debug_trace.eventf("mailbox", "approvals_left_for_interrupt", .{}, "owner={s} reason=reload_interrupt", .{self.ownerName()});
                break;
            }
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            var pending = (self.approvals.pendingNotedById(a, self.root_id, request_id) catch |err| {
                debug_trace.logf("subagent", "unanswered approval fetch failed owner={s} request_id={s} err={s}", .{ self.ownerName(), request_id, @errorName(err) });
                break;
            }) orelse continue;
            defer pending.deinit(a);

            const agent = self.agentNameForChild(a, pending.child_id) catch |err| blk: {
                debug_trace.logf("subagent", "unanswered approval agent lookup failed child={s} err={s}", .{ pending.child_id, @errorName(err) });
                break :blk pending.child_id;
            };

            const outcome = decideUnansweredApproval(cancel, &cancelled, check, a, agent, pending.call);
            if (cancelled and self.interrupting_approval_waits.load(.seq_cst)) {
                debug_trace.eventf("mailbox", "approvals_left_for_interrupt", .{}, "owner={s} agent={s} reason=reload_interrupt", .{ self.ownerName(), agent });
                break;
            }

            const resolution = self.approvals.resolve(
                pending.request_id,
                pending.child_id,
                outcome.decision,
                outcome.feedback,
                io_mod.milliTimestamp(),
            ) catch |err| switch (err) {
                error.RequestNotFound => {
                    gone += 1;
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                    continue;
                },
                else => |other| {
                    debug_trace.logf("subagent", "unanswered approval resolve failed request_id={s} agent={s} err={s}", .{ pending.request_id, agent, @errorName(other) });
                    break;
                },
            };
            switch (resolution) {
                .accepted => {
                    answered += 1;
                    debug_trace.eventf("mailbox", "approvals_asked_unanswered", .{}, "owner={s} agent={s} decision={s} reason={s}", .{ self.ownerName(), agent, @tagName(outcome.decision), outcome.reason_tag });
                },
                .rejected => {
                    gone += 1;
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
                },
            }
        }
        return answered + gone;
    }

    const UnansweredDecision = struct {
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        reason_tag: []const u8,
    };

    fn decideUnansweredApproval(
        cancel: ?*const std.atomic.Value(bool),
        cancelled: *bool,
        check: UnansweredApprovalCheck,
        arena: Allocator,
        agent: []const u8,
        call: types.ToolCall,
    ) UnansweredDecision {
        if (cancel) |flag| if (flag.load(.seq_cst)) {
            cancelled.* = true;
        };
        if (cancelled.*) {
            return .{ .decision = .deny, .feedback = unanswered_cancelled_approval_feedback, .reason_tag = "cancelled" };
        }
        var reason_tag: []const u8 = "allow";
        const verdict = check.check_fn(check.context, arena, agent, call) catch |err| blk: {
            if (err == error.Cancelled or (if (cancel) |flag| flag.load(.seq_cst) else false)) {
                cancelled.* = true;
                reason_tag = "cancelled";
                break :blk ApprovalVerdict{ .deny = unanswered_cancelled_approval_feedback };
            }
            debug_trace.logf("subagent", "unanswered approval check failed agent={s} err={s}", .{ agent, @errorName(err) });
            reason_tag = "check_error";
            break :blk ApprovalVerdict{ .deny = unchecked_approval_feedback };
        };
        if (cancel) |flag| if (flag.load(.seq_cst)) {
            cancelled.* = true;
        };
        if (cancelled.*) {
            return .{ .decision = .deny, .feedback = unanswered_cancelled_approval_feedback, .reason_tag = "cancelled" };
        }
        return switch (verdict) {
            .deny => |why| .{ .decision = .deny, .feedback = why, .reason_tag = if (std.mem.eql(u8, reason_tag, "allow")) "deny" else reason_tag },
            // The person's note on the allow goes to the subagent with it.
            .allow => |note| .{ .decision = .once, .feedback = note, .reason_tag = reason_tag },
        };
    }

    /// How trace lines name this host's owner: `main` for a root host, as the
    /// mailbox trace contract reads it, or the owner's own id.
    fn ownerName(self: *const Runtime) []const u8 {
        return if (self.owner_has_parent) self.root_id else "main";
    }

    /// Whether this `wait` must return at once for the user's answer
    /// (`userAnswerOwed`). Records its call when it does, so the next `wait`
    /// finds the hold by its id.
    fn holdForUserAnswer(self: *Runtime, options: ExecuteOptions) Allocator.Error!bool {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        if (!userAnswerOwed(options.turn_messages, self.held_wait_id)) return false;
        const id = try self.alloc.dupe(u8, options.invocation_id);
        if (self.held_wait_id) |old| self.alloc.free(old);
        self.held_wait_id = id;
        return true;
    }

    fn setWaiter(self: *Runtime, worker: ?*worker_runtime.WorkerRuntime) void {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        self.waiter = worker;
    }

    /// Ends the owner's `wait` when a child's work ended with nothing to
    /// post, so it can look again. Call it only after the end has changed
    /// what `anyWorking` reads, the child's busy flag cleared: `wait`
    /// registers and then reads `anyWorking`, so a nudge sent before the
    /// clear finds no waiter to wake, and a `wait` that reads the old state
    /// afterwards blocks with nothing left to wake it
    /// (`tests/tla/subagent/WaitNudge.tla`: `wait` always returns).
    fn nudgeWaiter(self: *Runtime) void {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        if (self.waiter) |worker| worker.nudgeWaiter();
    }

    /// The owner's hook for a child's work ending (`managed_owner.EndHook`),
    /// on the child's slot thread: the report goes to the owner, the child is
    /// settled, and the owner's wait is nudged when nothing was posted, once
    /// the child's busy flag is clear. The next waiting message, if any,
    /// becomes the child's next work. Returns whether it did.
    fn workEnded(raw: *anyopaque, end: managed_owner.WorkEnd) bool {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        var posted = self.deliverEnd(end);
        if (end_test_controls.settleArmed()) end_test_controls.holdBeforeSettle(end.child_id);
        const next = self.settleEnd(end, &posted);
        if (!posted) self.nudgeWaiter();
        return next;
    }

    /// `workEnded` after the owner was told of `end`: settles the child and
    /// returns whether its slot has a next work. `posted` is set when a turn
    /// work finished here posts to the owner too. A waiting message that could
    /// not be saved as a work, and a leftover of `end` that could not be queued
    /// again, are reported here too, and the child is settled again. A turn
    /// that ended before its work opened is finished here too, with the lock
    /// released, and the child is settled again by the next pass.
    fn settleEnd(self: *Runtime, first: managed_owner.WorkEnd, posted: *bool) bool {
        var end = first;
        while (true) {
            var drops: LeftoverDrops = .{};
            const dropped = switch (self.settleEndOnce(end, posted, &drops)) {
                .idle => return false,
                .next => return true,
                .leftovers_dropped => {
                    if (self.reportDroppedLeftovers(end, drops)) posted.* = true;
                    end.leftovers = &.{};
                    continue;
                },
                .again => {
                    // The first pass queued the leftovers; the turn was finished with
                    // the lock released, so the child is settled again by the one hold,
                    // which sees a close or a turn that came meanwhile.
                    end.leftovers = &.{};
                    continue;
                },
                .dropped => |failed| failed,
            };
            // The owner was told this message waits, so it hears that it
            // could not start. The report goes with the lock released, and
            // the child is settled again: a close, a turn, or another message
            // may have come meanwhile.
            defer dropped.deinit(self.alloc);
            if (self.reportFailedStart(end.child_id, dropped)) posted.* = true;
            // The first pass queued the leftovers.
            end.leftovers = &.{};
        }
    }

    /// One pass of `settleEnd`: settles the child once for `end`. A leftover of
    /// `end` that could not be queued again is noted in `drops`, and the pass
    /// returns before it settles the child, so the caller reports it first. A
    /// closing child takes no next work; its close is written here once its
    /// work is settled. A turn that ended before its work opened is finished
    /// with the lock released, and the pass returns `.again`, so `settleEnd`
    /// settles the child again under one hold of the lock.
    fn settleEndOnce(self: *Runtime, end: managed_owner.WorkEnd, posted: *bool, drops: *LeftoverDrops) SlotNext {
        var ended = (blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            // The closing check and the settle are one hold of the lock. A close
            // that finds the child busy leaves its write to this end, so it has
            // to land before this hold or after it, never between the check and
            // the busy clear.
            if (self.endClosingWorkLocked(end)) break :blk null;
            self.forgetCallLocked(end.work_id);
            self.queueLeftoversLocked(end, drops);
            if (drops.any()) return .leftovers_dropped;
            switch (self.openWaitingTurnWorkLocked(end.child_id)) {
                .none => return self.nextOrIdleLocked(end.child_id),
                // The turn that began meanwhile keeps the child busy; the
                // parent's next message waits for it.
                .opened => {
                    self.managed.markEnding(end.child_id);
                    return .idle;
                },
                .ended => |work| break :blk work,
            }
        }) orelse return self.settleClosing(end.child_id, posted);
        // Its turn ended before the work could open: finish it now, with the
        // lock released. The next pass settles the child again, and then the
        // slot takes the parent's next message.
        defer ended.deinit(self.alloc);
        const reply = ended.ended.?.reply;
        if (self.finishTurnWork(ended, ended.ended.?.outcome, reply)) posted.* = true;
        if (end_test_controls.inSettleArmed()) end_test_controls.holdInSettle(end.child_id);
        return .again;
    }

    /// A closing child's work has ended (`endClosingWorkLocked`): what a user's
    /// close noted goes to the owner, then the close is written. Call with no
    /// lock held.
    fn settleClosing(self: *Runtime, child_id: []const u8, posted: *bool) SlotNext {
        if (self.deliverClosingDrop(child_id)) posted.* = true;
        _ = self.settleClose(child_id);
        return .idle;
    }

    /// What one pass of `settleEnd` did for a child whose work ended.
    const SlotNext = union(enum) {
        /// Nothing waits: the child is idle and its slot ends.
        idle,
        /// The slot has a next work.
        next,
        /// The next waiting message could not be saved as a work. The child
        /// stays busy: the caller reports it with the lock released, then
        /// settles the child again.
        dropped: FailedStart,
        /// Some leftovers of the ended work could not be queued again, as
        /// `LeftoverDrops` records. The child stays busy: the caller reports
        /// them with the lock released, then settles the child again.
        leftovers_dropped,
        /// A turn that ended before its work opened was finished with the lock
        /// released. The caller settles the child again.
        again,
    };

    /// The leftovers of an ended work that could not be queued again, by
    /// their index in `WorkEnd.leftovers`. Filled under the lock with no
    /// allocation: records the error of the first drop the mask holds
    /// (defaulting to out-of-memory), since only those drops are reported.
    const LeftoverDrops = struct {
        mask: u64 = 0,
        /// Drops at an index the mask cannot hold. They are logged, not reported.
        beyond: usize = 0,
        /// Messages lost for memory before the slot kept them: a count only, as
        /// they have no index.
        lost: usize = 0,
        err: anyerror = error.OutOfMemory,

        const mask_bits = @bitSizeOf(u64);
        comptime {
            if (managed_owner.max_unread_feedback > mask_bits) @compileError("the leftover mask cannot hold every unread message the owner allows");
        }

        fn note(self: *LeftoverDrops, index: usize, err: anyerror) void {
            if (index >= mask_bits) {
                self.beyond += 1;
                return;
            }
            if (self.mask == 0) self.err = err;
            self.mask |= @as(u64, 1) << @intCast(index);
        }
        fn any(self: LeftoverDrops) bool {
            return self.mask != 0 or self.beyond != 0 or self.lost != 0;
        }
        fn has(self: LeftoverDrops, index: usize) bool {
            return index < mask_bits and (self.mask >> @intCast(index)) & 1 == 1;
        }
    };

    /// Makes the parent's next message waiting for `child_id` the slot's
    /// next work, or else marks the child idle. A message that could not be
    /// saved as a work is returned for the caller to report.
    fn nextOrIdleLocked(self: *Runtime, child_id: []const u8) SlotNext {
        switch (self.startNextPendingLocked(child_id)) {
            .saved => |messages| {
                self.managed.markNext(child_id, messages);
                return .next;
            },
            .dropped => |dropped| return .{ .dropped = dropped },
            .none => {
                self.clearBusyLocked(child_id);
                self.managed.markEnding(child_id);
                return .idle;
            },
        }
    }

    /// Queues the parent's messages the ended turn never took ahead of the
    /// others waiting, so the child's next work takes them. It also takes the
    /// count of messages lost before the slot kept them, into `drops`.
    fn queueLeftoversLocked(self: *Runtime, end: managed_owner.WorkEnd, drops: *LeftoverDrops) void {
        drops.lost = self.managed.takeLostLeftovers(end.child_id);
        if (end.leftovers.len == 0) return;
        // A stop or close that came after the slot kept them counted them as
        // dropped, so none may start a work.
        if (!self.managed.handOverLeftovers(end.child_id)) {
            for (end.leftovers) |work| {
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=stopped", .{ end.child_id, work.id });
            }
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const name = self.childName(scratch.allocator(), end.child_id) catch |err| {
            var dropped: usize = 0;
            for (end.leftovers, 0..) |work, index| {
                const queued = for (self.pending.items) |item| {
                    if (std.mem.eql(u8, item.work.id, work.id)) break true;
                } else false;
                if (queued) continue;
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ end.child_id, work.id, @errorName(err) });
                drops.note(index, err);
                dropped += 1;
            }
            if (dropped > 0) debug_trace.logf("mailbox", "leftovers dropped child={s} count={d} err={s}", .{ end.child_id, dropped, @errorName(err) });
            return;
        };
        var at: usize = self.pending.items.len;
        for (self.pending.items, 0..) |item, index| if (std.mem.eql(u8, item.child_id, end.child_id)) {
            at = index;
            break;
        };
        for (end.leftovers, 0..) |work, index| {
            const queued = for (self.pending.items) |item| {
                if (std.mem.eql(u8, item.work.id, work.id)) break true;
            } else false;
            if (queued) continue;
            const inserted: anyerror!void = if (start_test_controls.leftoverInsertFails(index)) error.OutOfMemory else self.insertPendingLocked(at, end.child_id, name, work);
            inserted catch |err| {
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ end.child_id, work.id, @errorName(err) });
                drops.note(index, err);
                continue;
            };
            at += 1;
            debug_trace.eventf("mailbox", "handed_back", .{}, "child={s} work_id={s}", .{ end.child_id, work.id });
        }
    }

    fn insertPendingLocked(self: *Runtime, at: usize, child_id: []const u8, agent: []const u8, work: child_state.ActiveWork) !void {
        var copy = try work.clone(self.alloc);
        errdefer copy.deinit(self.alloc);
        const owned_child = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child);
        const owned_agent = try self.alloc.dupe(u8, agent);
        errdefer self.alloc.free(owned_agent);
        try self.pending.insert(self.alloc, at, .{ .child_id = owned_child, .agent = owned_agent, .work = copy });
        self.managed.noteStartChange();
    }

    /// Messages the user's stop or close of `child_id` dropped, for its
    /// parent's next report or notice.
    const UserDrop = struct { child_id: []u8, count: usize, closed: bool = false };

    /// fx is quitting: the works its quit cancels say so in their reports.
    /// Call before the quit stops any of this host's children.
    pub fn noteQuitting(self: *Runtime) void {
        self.managed.noteQuitting();
    }

    /// Esc on a subagent's own screen while it works for its parent, the
    /// user's own stop: the turn ends as
    /// the Esc ends it, and the parent's messages waiting for the subagent
    /// are dropped now, so none of them starts after it: those waiting here,
    /// and `from_queue` the subagent's own queue already dropped. The parent
    /// learns of the drop from the stopped work's report, or else a notice.
    pub fn userStopped(self: *Runtime, child_id: []const u8, from_queue: usize) void {
        self.managed.noteUserStop(child_id);
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.findTurnWorkLocked(child_id)) |index| self.turn_works.items[index].stopped_by = .user;
        const dropped = self.dropPendingLocked(child_id, "stopped_by_user") + from_queue;
        debug_trace.eventf("mailbox", "stop", .{}, "target={s} by=user running={} dropped={d}", .{ child_id, self.isBusyLocked(child_id), dropped });
        self.noteUserDropLocked(child_id, dropped, false);
    }

    /// Keeps `dropped`, the messages the user's stop or close of `child_id`
    /// dropped, for the report or notice its parent gets next. Hold the
    /// admission mutex.
    fn noteUserDropLocked(self: *Runtime, child_id: []const u8, dropped: usize, closed: bool) void {
        if (dropped == 0) return;
        for (self.user_dropped.items) |*drop| {
            if (!std.mem.eql(u8, drop.child_id, child_id)) continue;
            drop.count += dropped;
            drop.closed = drop.closed or closed;
            return;
        }
        const owned = self.alloc.dupe(u8, child_id) catch return self.logLostDrop(child_id, dropped);
        self.user_dropped.append(self.alloc, .{ .child_id = owned, .count = dropped, .closed = closed }) catch {
            self.alloc.free(owned);
            return self.logLostDrop(child_id, dropped);
        };
    }

    /// Keeps `name`, a subagent the user closed, for main's status and the
    /// message that starts a new one under it. Hold the admission mutex.
    fn noteUserClosedLocked(self: *Runtime, name: []const u8) void {
        for (self.user_closed.items) |known| if (std.mem.eql(u8, known, name)) return;
        noted: {
            self.user_closed.ensureUnusedCapacity(self.alloc, 1) catch break :noted;
            self.user_closed.appendAssumeCapacity(self.alloc.dupe(u8, name) catch break :noted);
            return;
        }
        debug_trace.logf("mailbox", "user close not noted agent={s} reason=out_of_memory", .{name});
    }

    /// Forgets `name`, which a new subagent now has. True when the user had
    /// closed one under it. Hold the admission mutex.
    fn forgetUserClosedLocked(self: *Runtime, name: []const u8) bool {
        for (self.user_closed.items, 0..) |known, index| {
            if (!std.mem.eql(u8, known, name)) continue;
            self.alloc.free(self.user_closed.swapRemove(index));
            return true;
        }
        return false;
    }

    fn logLostDrop(_: *Runtime, child_id: []const u8, dropped: usize) void {
        debug_trace.logf("mailbox", "stop notice lost child={s} dropped={d} reason=out_of_memory", .{ child_id, dropped });
    }

    /// What the user's stop or close of `child_id` dropped, forgotten once
    /// read.
    fn takeUserDropped(self: *Runtime, child_id: []const u8) Dropped {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.user_dropped.items, 0..) |drop, index| {
            if (!std.mem.eql(u8, drop.child_id, child_id)) continue;
            _ = self.user_dropped.swapRemove(index);
            self.alloc.free(drop.child_id);
            return .{ .count = drop.count, .closed = drop.closed };
        }
        return .{};
    }

    const Dropped = struct { count: usize = 0, closed: bool = false };

    /// Tells the owner of `end`: its report, or the notice that a stop or
    /// close dropped messages. True when the sink took one. When it did not,
    /// the caller nudges the owner's `wait` once the child's busy flag is
    /// clear (`nudgeWaiter`).
    fn deliverEnd(self: *Runtime, end: managed_owner.WorkEnd) bool {
        debug_trace.eventf("mailbox", "child_end", .{}, "child={s} work_id={s} outcome={s} report={}", .{ end.child_id, end.work_id, @tagName(end.outcome), end.report_owed });
        var dropped = self.takeUserDropped(end.child_id);
        // The slot's end counted the messages a user's stop or close dropped
        // from the turn, which no stop or close had counted.
        dropped.count += end.dropped_by_user;
        if (end.dropped_by_user > 0 and end.closed_by_user) dropped.closed = true;
        if (end.report_owed) return self.postReportWith(end, dropped);
        // Nothing owed, but the parent's messages were dropped: say so.
        if (dropped.count > 0) return self.postDropNotice(end.child_id, dropped);
        return false;
    }

    /// Posts the notice that the user's stop or close of `child_id` dropped
    /// `dropped` messages. True when the sink took it. A notice nothing took is
    /// gone, since no log entry posts it again, so a log line says so.
    fn postDropNotice(self: *Runtime, child_id: []const u8, dropped: Dropped) bool {
        const posted = self.postReportWith(.{ .child_id = child_id, .work_id = "", .outcome = .cancelled, .report_owed = false }, dropped);
        if (!posted) debug_trace.logf("mailbox", "drop notice not delivered child={s} dropped={d} closed={}: nothing took it", .{ child_id, dropped.count, dropped.closed });
        return posted;
    }

    /// A closing child takes no next work, so no later end delivers what a
    /// user's close noted after the child's last end was told to the owner:
    /// the note goes now, as the notice. Call with no lock held, before the
    /// close is written. True when the sink took it.
    fn deliverClosingDrop(self: *Runtime, child_id: []const u8) bool {
        {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.closingIndexLocked(child_id) == null) return false;
        }
        const dropped = self.takeUserDropped(child_id);
        if (dropped.count == 0) return false;
        return self.postDropNotice(child_id, dropped);
    }

    /// Continues each open persistent child whose last work ended `cancelled`
    /// or `interrupted` while fx itself stopped its turn, by an upgrade's
    /// restart or a close such as a closed window, saving a continuation work
    /// that replaces the stopped one (`Store.childTurnStoppedByFx`). A crash
    /// is no stop of fx's, so its work stays interrupted and owes its report.
    /// Its slot waits for `startHeldContinues`. Call right after
    /// `Runtime.create` and before `resumeReports`.
    pub fn continueStoppedWorks(self: *Runtime) void {
        if (comptime host_target.is_wasm) return;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());

        var initial = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            break :blk self.managed.state_store.load(a) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "reason=state_load err={s}", .{@errorName(err)});
                return;
            };
        };
        defer initial.deinit(a);

        for (initial.children) |child| {
            const candidate = yieldedContinuationCandidate(child, self.closingIndexLocked(child.id) != null);
            if (candidate == .skip) continue;
            const stopped = self.children.parent.store.childTurnStoppedByFx(child.id) catch |err| {
                traceContinueSkipped(child.id, child.last_work_id.?, "log_read", err);
                continue;
            };
            if (!stopped) continue;
            if (candidate == .no_saved_admission) {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=no_saved_admission", .{ child.id, child.last_work_id.? });
                continue;
            }
            self.continueOneYieldedChildLocked(a, child);
        }
    }

    fn continueOneYieldedChildLocked(self: *Runtime, a: Allocator, child: child_state.Child) void {
        const old_work_id = child.last_work_id orelse return;
        const admission = child.last_admission orelse return;
        const agent = child.agentName() orelse return;

        const seed = session_store.generateSessionId(a) catch |err| {
            traceContinueSkipped(child.id, old_work_id, "work_id", err);
            return;
        };
        const new_work_id = operationIdAlloc(a, seed, self.issueOperationIdentity(seed)) catch |err| {
            traceContinueSkipped(child.id, old_work_id, "work_id", err);
            return;
        };
        var active: child_state.ActiveWork = .{
            .id = new_work_id,
            .request_fingerprint = child.last_request_fingerprint orelse @splat(0),
            .message = @constCast(""),
            .root_user_intent_context = admission.root_user_intent_context,
            .root_user_messages = admission.root_user_messages,
            .root_user_evidence_complete = admission.root_user_evidence_complete,
            .permission_mode = admission.permission_mode,
            .created_at_ms = io_mod.milliTimestamp(),
            .started_by = admission.started_by,
            .replaces = old_work_id,
        };
        defer child_state.ActiveWork.freeChildSettingsPair(&active.settings, &active.carried, self.alloc);

        {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = self.managed.state_store.load(self.alloc) catch |err| {
                traceContinueSkipped(child.id, old_work_id, "state_load", err);
                return;
            };
            defer registry.deinit(self.alloc);
            const current = registry.findById(child.id) orelse return;
            if (yieldedContinuationCandidate(current.*, self.closingIndexLocked(child.id) != null) != .ready) return;
            if (comptime !host_target.is_wasm) adoptJoinedSettings(self, self.alloc, child.id, &active) catch |err| {
                traceContinueSkipped(child.id, old_work_id, "settings", err);
                return;
            };
            _ = registry.startPersistentWork(self.alloc, agent, null, active) catch |err| {
                traceContinueSkipped(child.id, old_work_id, "start_work", err);
                return;
            };
            self.managed.state_store.save(self.alloc, registry) catch |err| {
                traceContinueSkipped(child.id, old_work_id, "state_save", err);
                return;
            };
            if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(child.id);
        }

        self.holdContinueLocked(child.id, old_work_id, new_work_id) catch |err| {
            // The open's `resumeReports`, which runs next, posts its owed report.
            if (self.endUnstartedContinue(child.id, new_work_id, err)) |end| end.deinit(self.alloc);
            return;
        };
        debug_trace.eventf("mailbox", "continue_held", .{}, "child={s} old_work_id={s} work_id={s}", .{ child.id, old_work_id, new_work_id });
    }

    /// Keeps a saved continuation for `startHeldContinues`. Its child is busy
    /// from now on, so a message sent before the slot starts waits for it.
    fn holdContinueLocked(self: *Runtime, child_id: []const u8, old_work_id: []const u8, work_id: []const u8) !void {
        const child_copy = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(child_copy);
        const old_copy = try self.alloc.dupe(u8, old_work_id);
        errdefer self.alloc.free(old_copy);
        const work_copy = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(work_copy);
        try self.held_continues.ensureUnusedCapacity(self.alloc, 1);
        self.markBusyLocked(child_id) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=busy", .{ child_id, work_id, @errorName(err) });
            return err;
        };
        self.held_continues.appendAssumeCapacity(.{ .child_id = child_copy, .old_work_id = old_copy, .work_id = work_copy });
        self.continues_held.store(true, .release);
    }

    /// Starts the slots of the continuations `continueStoppedWorks` saved, in
    /// continue mode. The app calls it from its main loop, because a slot
    /// reaches the app through `child_runner.context`: `App.init` opens the
    /// host on a local that it then copies (`rebindHost`), and a slot started
    /// before the copy would hand its turn to the local, which no loop reads.
    pub fn startHeldContinues(self: *Runtime) void {
        if (!self.continues_held.load(.acquire)) return;
        var failed: std.ArrayList(FailedContinue) = .empty;
        defer failed.deinit(self.alloc);
        self.startHeldContinuesLocked(&failed);
        // The open's `resumeReports` already ran, so only a post now tells the
        // owner that a continuation failed. It goes with the lock released, as
        // every failed start's report does.
        for (failed.items) |*item| {
            defer item.deinit(self.alloc);
            _ = self.reportFailedStart(item.held.child_id, item.start);
        }
    }

    /// Starts each held continuation's slot under `admission_mutex`, and moves
    /// each one whose slot did not start, with its end, into `failed`.
    fn startHeldContinuesLocked(self: *Runtime, failed: *std.ArrayList(FailedContinue)) void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        failed.ensureTotalCapacity(self.alloc, self.held_continues.items.len) catch |err| {
            debug_trace.eventf("mailbox", "continue_reports_deferred", .{}, "count={d} err={s} reason=no_room", .{ self.held_continues.items.len, @errorName(err) });
        };
        for (self.held_continues.items) |*held| {
            _ = self.managed.startContinue(held.child_id) catch |err| {
                debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=spawn", .{ held.child_id, held.work_id, @errorName(err) });
                self.clearBusyLocked(held.child_id);
                const end = self.endUnstartedContinue(held.child_id, held.work_id, err) orelse {
                    held.deinit(self.alloc);
                    continue;
                };
                if (failed.items.len == failed.capacity) {
                    // Its report stays owed in the log, and the next open posts it.
                    debug_trace.eventf("mailbox", "continue_report_deferred", .{}, "child={s} work_id={s} reason=no_room", .{ held.child_id, held.work_id });
                    end.deinit(self.alloc);
                    held.deinit(self.alloc);
                    continue;
                }
                failed.appendAssumeCapacity(.{ .held = held.*, .start = .{
                    .work_id = end.work_id,
                    .report_owed = end.report_owed,
                    .end = end.end,
                    .err = err,
                    .messages = 0,
                    .saved = true,
                } });
                continue;
            };
            debug_trace.eventf("mailbox", "continue_yielded", .{}, "child={s} old_work_id={s} work_id={s} reason=continue_yielded", .{ held.child_id, held.old_work_id, held.work_id });
            held.deinit(self.alloc);
        }
        self.held_continues.clearRetainingCapacity();
        self.continues_held.store(false, .release);
    }

    /// A held continuation whose slot did not start, and its end, until its
    /// report goes (`startHeldContinues`). Owns both.
    const FailedContinue = struct {
        held: HeldContinue,
        start: FailedStart,

        fn deinit(self: *FailedContinue, alloc: Allocator) void {
            self.start.deinit(alloc);
            self.held.deinit(alloc);
        }
    };

    /// Ends a continuation whose slot did not start, as any unstarted work
    /// ends: it owes its report. Null when the end could not be recorded. The
    /// caller owns the end.
    fn endUnstartedContinue(self: *Runtime, child_id: []const u8, work_id: []const u8, err: anyerror) ?managed_owner.Owner.UnstartedEnd {
        // A continuation carries none of the parent's messages.
        const end = self.managed.endUnstarted(child_id, work_id, err, true, 0);
        debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} work_id={s} error={s} ended={}", .{ child_id, work_id, @errorName(err), end != null });
        return end;
    }

    /// Posts the reports `session`'s log still owes its owner, oldest first,
    /// as each would have been posted when its work ended: a restart, or an
    /// exit, left them untaken. First it tells the user of each child the
    /// log lists that this fx can't read (`tellUnread`). Once per open of
    /// the session. Call it after the report sink is in place.
    /// `resumeReports` for the session whose children `children` keeps,
    /// with the store's notices going to `notice` meanwhile, unless the
    /// store already has its own. An ACP host holds them until its open
    /// sends them after the history it replays.
    pub fn resumeReportsWithNotice(self: *Runtime, children: *child_state.V2Children, notice: session_adapter.Store.Notice) void {
        const parent = children.parent;
        const kept = parent.store.notice;
        if (kept == null) parent.store.notice = notice;
        defer parent.store.notice = kept;
        self.resumeReports(parent);
    }

    pub fn resumeReports(self: *Runtime, parent: *session_adapter.Session) void {
        self.tellUnread(parent);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const log = (parent.pendingReportLines(a) catch |err| {
            debug_trace.eventf("mailbox", "resume_reports_failed", .{}, "session={s} err={s}", .{ parent.id(), @errorName(err) });
            // The reports stay owed in the log; the user hears that none came.
            if (err == error.InvalidSessionFormat) tellReportsUnread(parent);
            return;
        }) orelse return;
        const pending = reports.pendingReports(a, log.lines) catch |err| {
            debug_trace.eventf("mailbox", "resume_reports_failed", .{}, "session={s} err={s}", .{ parent.id(), @errorName(err) });
            return;
        };
        keepReportsQuiet(parent, a, log);
        for (pending) |item| {
            debug_trace.eventf("mailbox", "report_resumed", .{}, "session={s} child={s} work_id={s} outcome={s}", .{ parent.id(), item.child_id, item.work_id, @tagName(item.outcome) });
            self.postReport(.{ .child_id = item.child_id, .work_id = item.work_id, .outcome = item.outcome, .failure = item.failure, .report_owed = true, .end = item.end });
        }
    }

    /// Tells the user, through the session store's notice, that a damaged
    /// line in the session's log hides its subagents' report lines, so this
    /// open delivered none of them. A host with no notice only traces it.
    fn tellReportsUnread(parent: *session_adapter.Session) void {
        const notice = parent.store.notice orelse {
            debug_trace.logf("subagent", "reports unread notice not shown session={s}: the host shows no session notices", .{parent.id()});
            return;
        };
        notice.emit(notice.context, reports_unread_notice);
    }

    /// Keeps the last place in the report lines where no work this fx
    /// started is open and no report is owed, so the next open reads them
    /// from there (D115). A cache: a failure only costs the next open a
    /// longer read.
    fn keepReportsQuiet(parent: *session_adapter.Session, a: Allocator, log: session_adapter.ReportLog) void {
        const point = (reports.lastQuietPoint(a, log.lines) catch return) orelse return;
        const from = switch (point) {
            .before => |index| log.at[index],
            .after_last => log.after[log.lines.len - 1] orelse return,
        };
        parent.keepReportsFrom(from) catch |err| {
            debug_trace.logf("mailbox", "event=reports_from_not_kept session={s} err={s}", .{ parent.id(), @errorName(err) });
        };
    }

    /// Tells the user of the children the registry's first load left out
    /// because this fx can't read their saved lines (`child_state.Unread`),
    /// each by name in at most `max_unread_notices` lines (`namedUnreadCount`),
    /// through the session store's notice, as an open tells what a v1
    /// conversion left out (D61): the terminal shows it as a session notice
    /// and `fx ask` writes it to stderr. A host with no notice only traces
    /// it. No model hears it, so an open starts no turn, and the parent's
    /// next turn goes on with every other child.
    fn tellUnread(self: *Runtime, parent: *session_adapter.Session) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const unread = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            break :blk self.managed.state_store.takeUnread(a) catch |err| {
                debug_trace.logf("subagent", "unread notice skipped reason=state_load err={s}", .{@errorName(err)});
                return;
            };
        };
        if (unread.len == 0) return;
        const notice = parent.store.notice orelse {
            debug_trace.logf("subagent", "unread notice not shown children={d}: the host shows no session notices", .{unread.len});
            return;
        };
        const named = namedUnreadCount(unread.len);
        for (unread[0..named]) |child| {
            const text = unreadNotice(a, child) catch {
                debug_trace.logf("subagent", "unread notice not shown child={s} reason=out_of_memory", .{child.id});
                continue;
            };
            notice.emit(notice.context, text);
            debug_trace.logf("subagent", "unread notice shown child={s}", .{child.id});
        }
        const rest = unread.len - named;
        if (rest == 0) return;
        const text = unreadRestNotice(a, rest) catch {
            debug_trace.logf("subagent", "unread notice not shown children={d} reason=out_of_memory", .{rest});
            return;
        };
        notice.emit(notice.context, text);
        // The registry's load traced each of them by id.
        debug_trace.logf("subagent", "unread notice counted children={d}", .{rest});
    }

    /// No work ends here, so no child's busy flag clears and no `wait` waits
    /// on this post.
    fn postReport(self: *Runtime, end: managed_owner.WorkEnd) void {
        _ = self.postReportWith(end, .{});
    }

    /// Posts `end`'s report. With no `work_id` and no start failure it is the
    /// notice that the user's stop or close dropped `dropped` messages. With a
    /// start failure and no `work_id` it is the report of messages fx lost and
    /// cannot name. True when the sink took it.
    fn postReportWith(self: *Runtime, end: managed_owner.WorkEnd, dropped: Dropped) bool {
        const sink = self.report_sink orelse {
            // Nothing here can take it; it stays owed in the log.
            debug_trace.eventf("mailbox", "report_held", .{}, "child={s} work_id={s} reason=no_sink", .{ end.child_id, end.work_id });
            return false;
        };
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const notice = end.work_id.len == 0 and end.startFailure() == null;
        // A report reads the child's facts once, before its text. A work whose
        // start failed says to call status while the registry still holds a
        // work for the child: the same read that decides `idle`.
        const facts: IdleFacts = if (notice) .{} else self.idleFactsAfterEnd(a, end);
        var reported = end;
        reported.start_held = end.start_held or facts.holds_work;
        const output = if (notice)
            (a.print("The user {s} it, and {d} of your messages waiting for it were dropped.", .{
                if (dropped.closed) "closed" else "stopped",
                dropped.count,
            }) catch "")
        else
            self.reportOutput(a, reported) catch (if (end.startFailure() != null) start_failed_report_fallback else "");
        const agent = self.childName(a, end.child_id) catch |err| blk: {
            debug_trace.logf("mailbox", "child name unavailable child={s} err={s}", .{ end.child_id, @errorName(err) });
            break :blk end.child_id;
        };
        const idle = !notice and facts.idle();
        sink.post(self, .{ .report = .{
            .agent = agent,
            .child_id = end.child_id,
            .work_id = end.work_id,
            .call_id = if (notice) "" else self.callOf(a, end.work_id),
            .outcome = end.outcome,
            .output = output,
            .dropped = dropped.count,
            .end = end.end,
            .idle = idle,
        } }) catch |err| {
            // A report stays owed in the log; a notice is lost.
            debug_trace.eventf("mailbox", "report_held", .{}, "child={s} work_id={s} reason={s} notice={}", .{ end.child_id, end.work_id, @errorName(err), notice });
            return false;
        };
        if (notice) {
            debug_trace.eventf("mailbox", "notice_queued", .{}, "to={s} from={s} dropped={d}", .{ self.ownerName(), end.child_id, dropped.count });
        } else {
            debug_trace.eventf("mailbox", "report_queued", .{}, "to={s} from={s} work={s} dropped={d} started_by={s} cause={s} idle={}", .{
                self.ownerName(),
                end.child_id,
                end.work_id,
                dropped.count,
                @tagName(end.end.started_by),
                if (end.end.cause) |cause| @tagName(cause) else "none",
                idle,
            });
        }
        return true;
    }

    /// The facts that decide whether the child is idle once `end`'s report
    /// goes, read in one pass before the report's text, so the text and the
    /// idle flag come from one read. The read comes before the slot starts the
    /// next message waiting for the child (`workEnded`), so a waiting message
    /// counts (`tests/tla/subagent/StopMessage.tla` IdleNoteHonest).
    fn idleFactsAfterEnd(self: *Runtime, a: Allocator, end: managed_owner.WorkEnd) IdleFacts {
        const facts: IdleFacts = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            var facts: IdleFacts = .{
                .leftovers = end.leftovers.len > 0,
                .user_closed = if (end.end.cause) |cause| cause == .user_close else false,
                .closing = self.closingIndexLocked(end.child_id) != null,
                .waiting = self.hasPendingLocked(end.child_id),
                .turn_waiting = self.inTurnWorkLocked(end.child_id),
                .unusable = if (end.failure) |*failure| std.mem.startsWith(u8, failure.view(), managed_owner.profile_unavailable_code) else false,
            };
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            facts.open = if (self.managed.state_store.load(a)) |loaded| open: {
                var registry = loaded;
                const child = registry.findById(end.child_id) orelse break :open false;
                facts.holds_work = end.startFailure() != null and child.active != null;
                break :open true;
            } else |err| unread: {
                debug_trace.eventf("mailbox", "idle_unknown", .{}, "child={s} work_id={s} err={s}", .{ end.child_id, end.work_id, @errorName(err) });
                break :unread false;
            };
            break :blk facts;
        };
        return facts;
    }

    /// What a report says about the work: the child's reply, or how it
    /// ended, with any text it had written.
    fn reportOutput(self: *Runtime, a: Allocator, end: managed_owner.WorkEnd) ![]const u8 {
        // A work that never began has no reply, and nothing it changed.
        if (end.startFailure()) |cause| return startFailedReport(a, startCauseText(cause), end.startMessages(), end.start_held);
        const saved = if (end.reply) |reply|
            reply
        else
            self.managedResultText(a, end.child_id, end.work_id) catch null;
        // An empty reply says nothing, so the report reads as if it had none.
        const text = if (saved) |value| (if (value.len > 0) value else null) else null;
        const output = switch (end.outcome) {
            .completed => return text orelse "The subagent ended its turn without a reply.",
            .lost => return lost_result,
            .failed => try formatFailedResult(a, if (end.failure) |*failure| failure.view() else null, text),
            .cancelled => try withPartial(a, cancelledSentence(end.end.cause), text),
            .interrupted => try withPartial(a, "fx stopped before it finished.", text),
        };
        // Work that ended early says what it already changed, so its parent
        // neither redoes it nor misses it. The list is extra: without it the
        // report still goes.
        const changed = (self.changedFiles(a, end.child_id, end.work_id) catch |err| unread: {
            debug_trace.eventf("mailbox", "report_files_unavailable", .{}, "child={s} work_id={s} err={s}", .{ end.child_id, end.work_id, @errorName(err) });
            break :unread null;
        }) orelse return output;
        return a.print("{s}\n\nFiles it changed before it ended: {s}", .{ output, changed });
    }

    /// The files work `work_id` changed, from its saved turn
    /// (`listChangedFiles`).
    fn changedFiles(self: *Runtime, a: Allocator, child_id: []const u8, work_id: []const u8) !?[]const u8 {
        const history = try self.children.parent.store.childHistory(a, child_id);
        return listChangedFiles(a, switch (turnForWork(history, work_id) orelse return null) {
            .assistant => |value| value.execution.files,
            .interrupted => |value| value.execution.files,
            .compacted_summary => return null,
        });
    }

    fn childName(self: *Runtime, a: Allocator, child_id: []const u8) ![]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(a);
        if (registry.findById(child_id)) |child| return a.dupe(u8, child.agentName() orelse child_id);
        // A closed child is gone from the registry, but its close keeps its
        // name in the log, for a report owed from before it.
        return (try self.managed.state_store.closedName(a, child_id)) orelse child_id;
    }

    /// What became of the next message waiting for a child.
    const NextStart = union(enum) {
        /// Nothing waits for the child.
        none,
        /// It is saved as the child's next work, which carries this many of
        /// the parent's messages.
        saved: usize,
        /// It could not be saved as a work, so it never ran. The caller
        /// reports it to the owner as a failed start, with the lock released.
        dropped: FailedStart,
    };

    /// Makes the next message waiting for `child_id` its next work, which
    /// the child's slot runs at once. Returns `.saved` with how many of the
    /// parent's messages the work carries, `.none` when none waits, or
    /// `.dropped` when it could not be saved as a work (`dropStart`).
    fn startNextPendingLocked(self: *Runtime, child_id: []const u8) NextStart {
        const index = for (self.pending.items, 0..) |item, i| {
            if (std.mem.eql(u8, item.child_id, child_id)) break i;
        } else return .none;
        var item = self.takePendingLocked(index);
        defer item.deinit(self.alloc);
        const messages = 1 + self.absorbPendingLocked(&item, index);
        if (start_test_controls.nextWorkFails()) return self.dropStart(&item, error.OutOfMemory, messages);
        self.saveNextWorkLocked(&item) catch |err| return self.dropStart(&item, err, messages);
        debug_trace.eventf("mailbox", "next_turn", .{}, "child={s} work_id={s}", .{ child_id, item.work.id });
        return .{ .saved = messages };
    }

    /// Saves `item` as its child's next work. The registry lock is taken and
    /// released here, so the caller handles a failure with that lock free:
    /// `dropStart` asks the owner whether its tree is closed, and the owner's
    /// lock comes before the registry's (`managed_owner.zig`, the slot's end).
    fn saveNextWorkLocked(self: *Runtime, item: *Pending) !void {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        // The work's spawn line writes the newest rule its messages name.
        if (item.rule) |rule| try registry.setReportRule(item.child_id, rule);
        if (comptime !host_target.is_wasm) try adoptJoinedSettings(self, self.alloc, item.child_id, &item.work);
        _ = try registry.startPersistentWork(self.alloc, item.agent, null, item.work);
        try self.managed.state_store.save(self.alloc, registry);
        if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(item.child_id);
    }

    /// The messages waiting for `head`'s child behind it join the turn it
    /// starts, in order: one turn and one report.
    /// They arrive as one message, each in its own paragraph, with the
    /// newest root request for the reviewer. `from` is where the next of
    /// the child's waiting messages can be. Returns how many it joined.
    fn absorbPendingLocked(self: *Runtime, head: *Pending, from: usize) usize {
        var index = from;
        var joined_count: usize = 0;
        while (index < self.pending.items.len) {
            const next = &self.pending.items[index];
            if (!std.mem.eql(u8, next.child_id, head.child_id)) {
                index += 1;
                continue;
            }
            const joined = std.mem.concat(self.alloc, u8, &.{ head.work.message, "\n\n", next.work.message }) catch {
                debug_trace.logf("mailbox", "absorb skipped child={s} work_id={s} reason=out_of_memory", .{ head.child_id, next.work.id });
                return joined_count;
            };
            self.alloc.free(head.work.message);
            head.work.message = joined;
            std.mem.swap([]u8, &head.work.root_user_intent_context, &next.work.root_user_intent_context);
            std.mem.swap([][]u8, &head.work.root_user_messages, &next.work.root_user_messages);
            std.mem.swap(bool, &head.work.root_user_evidence_complete, &next.work.root_user_evidence_complete);
            if (comptime !host_target.is_wasm) mergePendingWorkSettings(self.alloc, &head.work, &next.work);
            if (next.rule) |rule| head.rule = rule;
            debug_trace.eventf("mailbox", "absorbed", .{}, "child={s} work_id={s} into={s}", .{ head.child_id, next.work.id, head.work.id });
            var absorbed = self.takePendingLocked(index);
            self.forgetCallLocked(absorbed.work.id);
            absorbed.deinit(self.alloc);
            joined_count += 1;
        }
        return joined_count;
    }

    fn inTurnWorkLocked(self: *const Runtime, child_id: []const u8) bool {
        return self.findTurnWorkLocked(child_id) != null;
    }

    fn findTurnWorkLocked(self: *const Runtime, child_id: []const u8) ?usize {
        for (self.turn_works.items, 0..) |work, index| if (std.mem.eql(u8, work.child_id, child_id)) return index;
        return null;
    }

    /// A turn of a child's that its parent didn't start, as a work in the
    /// parent's log.
    const TurnWork = struct {
        child_id: []u8,
        work_id: []u8,
        started_by: reports.StartedBy,
        /// The child's own worker, which runs the turn, so the parent's
        /// stop can end it. Borrowed; null when the caller has none.
        worker: ?*worker_runtime.WorkerRuntime,
        /// The turn of the prompt the work's opener queued, which the
        /// parent's stop stops, and no other turn of the child's: running,
        /// or from its take (`WorkerRuntime.stopTurn`). Null only for a work
        /// whose caller could not name its turn, which a stop then cannot
        /// reach.
        prompt_turn_id: ?u64,
        /// False while the parent's work the child was finishing still
        /// holds it: this one opens in the log when that one ends.
        opened: bool,
        stopped_by: enum { none, parent, user } = .none,
        /// Set when the turn ended before its work could open, so it
        /// finishes as it opens. Owned reply.
        ended: ?struct { outcome: child_state.Outcome, reply: []u8 } = null,

        /// Frees the work; a stop of its turn that no take read stops no
        /// later turn.
        fn deinit(self: *TurnWork, alloc: Allocator) void {
            if (self.worker) |worker| if (self.prompt_turn_id) |turn_id| worker.forgetTurnStop(turn_id);
            alloc.free(self.child_id);
            alloc.free(self.work_id);
            if (self.ended) |ended| alloc.free(ended.reply);
        }
    };

    /// Opens a work in the parent's log for a turn the user starts on
    /// `child_id`'s own screen, as every child turn is one. Null while a work of the parent's is going, which
    /// the user's message then joins, or when the child can't take one. Its
    /// end owes the parent a report only under `every_turn`, or when it
    /// fails or is interrupted (`reports.reportable`). `worker` runs the
    /// turn, the user's prompt's, or a hand-off's, which was queued as turn
    /// `prompt_turn_id` (null when the caller cannot name it). The caller
    /// owns the id, and ends the work with `endUserWork`.
    pub fn beginUserWork(self: *Runtime, alloc: Allocator, child_id: []const u8, worker: ?*worker_runtime.WorkerRuntime, prompt_turn_id: ?u64) ?[]u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.isBusyLocked(child_id) or self.closingIndexLocked(child_id) != null) return null;
        return self.openTurnWorkLocked(alloc, child_id, .user, worker, prompt_turn_id, true) catch |err| {
            debug_trace.eventf("mailbox", "user_work_failed", .{}, "child={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
    }

    /// Opens a work in the parent's log for a turn `worker` began on
    /// `child_id` with no work going for it: the user's prompt it took after
    /// a hand-off, or a report from the child's own child. While the parent's last work for the child is still
    /// ending, the work opens as that one ends, and the parent's next message
    /// waits for it. Null when one is open already, or the child can't take
    /// one. `turn_id` is the turn that began, which the parent's stop then
    /// stops (null when the caller cannot name it). The caller owns the id,
    /// and ends the work with `endUserWork`.
    pub fn beginTurnWork(self: *Runtime, alloc: Allocator, child_id: []const u8, started_by: reports.StartedBy, worker: ?*worker_runtime.WorkerRuntime, turn_id: ?u64) ?[]u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.inTurnWorkLocked(child_id) or self.closingIndexLocked(child_id) != null) return null;
        return self.openTurnWorkLocked(alloc, child_id, started_by, worker, turn_id, !self.isBusyLocked(child_id)) catch |err| {
            debug_trace.eventf("mailbox", "turn_work_failed", .{}, "child={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
    }

    /// Who started `child_id`'s turn going now, when its parent didn't: the
    /// user on its screen, or its own child's report. Null when no such
    /// turn is going, as while it does work its parent sent.
    pub fn turnStartedBy(self: *Runtime, child_id: []const u8) ?reports.StartedBy {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const index = self.findTurnWorkLocked(child_id) orelse return null;
        return self.turn_works.items[index].started_by;
    }

    fn openTurnWorkLocked(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        started_by: reports.StartedBy,
        worker: ?*worker_runtime.WorkerRuntime,
        prompt_turn_id: ?u64,
        open_now: bool,
    ) ![]u8 {
        const suffix = try session_store.generateSessionId(self.alloc);
        defer self.alloc.free(suffix);
        const work_id = try alloc.print("{s}:{s}", .{ if (started_by == .user) "fxuser" else "fxwake", suffix });
        errdefer alloc.free(work_id);
        var work: TurnWork = .{
            .child_id = try self.alloc.dupe(u8, child_id),
            .work_id = undefined,
            .started_by = started_by,
            .worker = worker,
            .prompt_turn_id = prompt_turn_id,
            .opened = open_now,
        };
        errdefer self.alloc.free(work.child_id);
        work.work_id = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(work.work_id);
        try self.turn_works.append(self.alloc, work);
        self.managed.noteStartChange();
        errdefer _ = self.turn_works.pop();
        const was_busy = self.isBusyLocked(child_id);
        try self.markBusyLocked(child_id);
        errdefer if (!was_busy) self.clearBusyLocked(child_id);
        // The save is the last step that can fail, so a failure leaves no
        // active work in the log with nothing behind it.
        if (open_now) try self.startTurnWorkInLog(child_id, work_id, started_by);
        debug_trace.eventfDynamic("mailbox", if (started_by == .user) "user_work" else "turn_work", .{}, "child={s} work_id={s} started_by={s} opened={}", .{ child_id, work_id, @tagName(started_by), open_now });
        return work_id;
    }

    /// Starts `work_id` as the child's work in the parent's log, saying who
    /// started it.
    fn startTurnWorkInLog(self: *Runtime, child_id: []const u8, work_id: []const u8, started_by: reports.StartedBy) !void {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        const agent = child.agentName() orelse return error.OneOffChild;
        var active: child_state.ActiveWork = .{
            .id = @constCast(work_id),
            .message = @constCast(""),
            .created_at_ms = io_mod.milliTimestamp(),
            .started_by = started_by,
        };
        defer child_state.ActiveWork.freeChildSettingsPair(&active.settings, &active.carried, self.alloc);
        if (comptime !host_target.is_wasm) try adoptJoinedSettings(self, self.alloc, child_id, &active);
        _ = try registry.startPersistentWork(self.alloc, agent, null, active);
        try self.managed.state_store.save(self.alloc, registry);
        if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(child_id);
    }

    /// Opens the turn work that waited for `child_id`'s ending work, as
    /// that work ends. `.ended` hands back one whose turn ended meanwhile,
    /// removed from the list, for the caller to finish.
    fn openWaitingTurnWorkLocked(self: *Runtime, child_id: []const u8) union(enum) { none, opened, ended: TurnWork } {
        const index = self.findTurnWorkLocked(child_id) orelse return .none;
        const work = &self.turn_works.items[index];
        if (work.opened) return .none;
        self.startTurnWorkInLog(child_id, work.work_id, work.started_by) catch |err| {
            debug_trace.eventf("mailbox", "turn_work_failed", .{}, "child={s} work_id={s} err={s}", .{ child_id, work.work_id, @errorName(err) });
            var dropped = self.turn_works.swapRemove(index);
            dropped.deinit(self.alloc);
            return .none;
        };
        work.opened = true;
        debug_trace.eventf("mailbox", "turn_work_opened", .{}, "child={s} work_id={s}", .{ child_id, work.work_id });
        if (work.ended == null) return .opened;
        return .{ .ended = self.turn_works.swapRemove(index) };
    }

    /// Ends the work `beginUserWork` or `beginTurnWork` opened, with the
    /// turn's `reply`, and starts the parent's next message waiting for the
    /// child. A work still waiting to open finishes as it opens.
    pub fn endUserWork(self: *Runtime, child_id: []const u8, work_id: []const u8, outcome: child_state.Outcome, reply: []const u8) void {
        var work = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const index = self.findTurnWorkLocked(child_id) orelse return;
            const item = &self.turn_works.items[index];
            if (!std.mem.eql(u8, item.work_id, work_id)) return;
            if (!item.opened) {
                const owned = self.alloc.dupe(u8, reply) catch "";
                item.ended = .{ .outcome = outcome, .reply = @constCast(owned) };
                debug_trace.eventf("mailbox", "turn_work_ended_early", .{}, "child={s} work_id={s} outcome={s}", .{ child_id, work_id, @tagName(outcome) });
                return;
            }
            break :blk self.turn_works.swapRemove(index);
        };
        defer work.deinit(self.alloc);
        var posted = self.finishTurnWork(work, outcome, reply);
        if (end_test_controls.settleArmed()) end_test_controls.holdBeforeSettle(child_id);
        // Runs after the lock below is released: a closing child's close is
        // written, then the owner's `wait` is nudged, so the child's busy
        // flag is clear and its close is written by then (`nudgeWaiter`).
        defer self.settleCloseThenNudge(child_id, !posted);
        // A message the slot could not start is ended and reported with the
        // lock released, and the next one waiting is tried.
        while (self.startPendingAfterTurn(child_id)) |failed| {
            defer failed.deinit(self.alloc);
            start_test_controls.failedStartEnded(child_id);
            _ = self.reportFailedStart(child_id, failed);
        }
        // A user's close after this turn's report left a note that nothing else delivers.
        if (self.deliverClosingDrop(child_id)) posted = true;
    }

    /// The last step of a user's turn's end: writes the child's close when
    /// it is closing, then nudges the owner's `wait` when `nudge` is set.
    /// When another thread is writing that close, the nudge is left to it,
    /// and it sends it once its write returns (`settleCloseFor`), so the
    /// wait is never nudged ahead of the write.
    fn settleCloseThenNudge(self: *Runtime, child_id: []const u8, nudge: bool) void {
        end_test_controls.holdBeforeCloseSettle(child_id);
        if (self.settleCloseFor(child_id, nudge) == .left) return;
        if (nudge) self.nudgeWaiter();
    }

    /// A waiting message for the child that never ran: a work that was saved
    /// and ended as failed, a message that could not be saved as a work at
    /// all, or messages lost before the slot kept them, with no work. `work_id`
    /// is owned by the caller.
    const FailedStart = struct {
        work_id: []u8,
        report_owed: bool,
        end: child_state.EndFacts,
        err: anyerror,
        /// How many of the parent's messages the work carried: the count the
        /// slot was started with, or the count lost before the slot kept them.
        messages: usize,
        /// Whether the work was saved in the registry, and so in the log: a
        /// message that could not be saved has no log entry to post it again.
        saved: bool,

        fn deinit(self: FailedStart, alloc: Allocator) void {
            alloc.free(self.work_id);
        }
    };

    /// Tells the owner of `failed` as a failed work whose messages never ran,
    /// and forgets the call that sent it. Call with no lock held. True when
    /// the sink took the report.
    fn reportFailedStart(self: *Runtime, child_id: []const u8, failed: FailedStart) bool {
        const posted = self.deliverEnd(.{
            .child_id = child_id,
            .work_id = failed.work_id,
            .outcome = .failed,
            .failure = execution.failureDiagnosticValue(managed_owner.start_failed_code, @errorName(failed.err)),
            .report_owed = failed.report_owed,
            .end = endWithUnrun(failed.end, failed.messages),
            .start_held = failed.err == error.ChildBusy,
        });
        // No report of it went out: nothing took one, or none was owed. A
        // work that was saved keeps an owed report in the log; a message that
        // was never saved is gone with this line.
        if (!posted or !failed.report_owed) debug_trace.logf("mailbox", "failed start not reported child={s} work_id={s} messages={d} error={s} owed={} saved={}: its messages never ran", .{ child_id, failed.work_id, failed.messages, @errorName(failed.err), failed.report_owed, failed.saved });
        self.forgetCall(failed.work_id);
        return posted;
    }

    /// Tells the owner of each leftover of `end` that could not be queued
    /// again, as a failed start: the owner was told the message joined the
    /// turn, and it never ran. Also tells it, as one failed start with no
    /// work, how many messages were lost before the slot kept them. Call with
    /// no lock held. True when the sink took a report.
    fn reportDroppedLeftovers(self: *Runtime, end: managed_owner.WorkEnd, drops: LeftoverDrops) bool {
        var posted = false;
        const owed = !self.managed.treeClosed();
        for (end.leftovers, 0..) |work, index| {
            if (!drops.has(index)) continue;
            // The id is the slot's, borrowed for the hook: nothing is freed here.
            if (self.reportFailedStart(end.child_id, .{
                .work_id = work.id,
                .report_owed = owed,
                .end = .{ .started_by = .parent },
                .err = drops.err,
                .messages = 1,
                .saved = false,
            })) posted = true;
        }
        if (drops.lost > 0 and self.reportFailedStart(end.child_id, .{
            .work_id = &.{},
            .report_owed = owed,
            .end = .{ .started_by = .parent },
            .err = error.OutOfMemory,
            .messages = drops.lost,
            .saved = false,
        })) posted = true;
        if (drops.beyond > 0) debug_trace.logf("mailbox", "leftovers dropped unreported child={s} count={d}: they could not be queued again and never ran", .{ end.child_id, drops.beyond });
        return posted;
    }

    /// Starts the next message waiting for `child_id` as a slot's work, after
    /// the turn the user or a child's report started has ended. Null when
    /// that is done, or nothing waits, which leaves the child idle. One that
    /// could not start is ended as failed, and one that could not be saved as
    /// a work is returned as failed without a work. The caller reports either:
    /// the parent was told it was queued, so it must not vanish.
    fn startPendingAfterTurn(self: *Runtime, child_id: []const u8) ?FailedStart {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.closingIndexLocked(child_id) != null) {
            // A closing child takes no next work, as when a slot's work ends
            // (`endClosingWorkLocked`): what waits for it is dropped and it stops
            // counting as working. The close is written below, once nothing
            // of it runs, and the owner's `wait` is nudged after that.
            _ = self.dropPendingLocked(child_id, "closed");
            self.clearBusyLocked(child_id);
            return null;
        }
        const messages = switch (self.startNextPendingLocked(child_id)) {
            .none => {
                self.clearBusyLocked(child_id);
                return null;
            },
            // It was never saved, so there is no work to end. Busy stays set:
            // the next waiting message, if any, starts now.
            .dropped => |dropped| return dropped,
            .saved => |count| count,
        };
        _ = self.managed.start(child_id, messages) catch |err| {
            debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} error={s} messages={d}", .{ child_id, @errorName(err), messages });
            const ended = self.managed.endUnstarted(child_id, null, err, true, messages) orelse {
                // The registry keeps the work running, and nothing can
                // report it.
                debug_trace.logf("mailbox", "waiting message lost child={s} messages={d} error={s}: its start failed and the failure could not be recorded", .{ child_id, messages, @errorName(err) });
                self.clearBusyLocked(child_id);
                return null;
            };
            // Busy stays set: the next waiting message, if any, starts now.
            return .{ .work_id = ended.work_id, .report_owed = ended.report_owed, .end = ended.end, .err = err, .messages = messages, .saved = true };
        };
        return null;
    }

    /// Finishes `work` in the log and posts its report, if it owes one. True
    /// when the sink took a post (`deliverEnd`).
    fn finishTurnWork(self: *Runtime, work: TurnWork, outcome: child_state.Outcome, reply: []const u8) bool {
        const finished = self.managed.finishTurnWork(work.child_id, work.work_id, outcome, work.started_by, switch (work.stopped_by) {
            .none => .none,
            .parent => .parent,
            .user => .user,
        });
        return self.deliverEnd(.{
            .child_id = work.child_id,
            .work_id = work.work_id,
            .outcome = outcome,
            .report_owed = finished.report_owed,
            .reply = reply,
            .end = finished.end,
        });
    }

    /// A waiting message that could not be made a work. It is not dropped in
    /// silence: its facts go to the caller, which reports it as a failed
    /// start. The call that sent it stays remembered until then, so the
    /// report names it.
    fn dropStart(self: *Runtime, item: *Pending, err: anyerror, messages: usize) NextStart {
        debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s} messages={d}", .{ item.child_id, item.work.id, @errorName(err), messages });
        // The id moves to the caller, so nothing is allocated here.
        const work_id = item.work.id;
        item.work.id = &.{};
        return .{ .dropped = .{
            .work_id = work_id,
            .report_owed = !self.managed.treeClosed(),
            .end = .{ .started_by = item.work.started_by },
            .err = err,
            .messages = messages,
            .saved = false,
        } };
    }

    /// `wait`: blocks on the caller's own worker until a report or message
    /// is queued for it, a child's work ends with nothing to post, or the
    /// caller is stopped. Returns at once when nothing can still arrive.
    fn waitForMail(self: *Runtime, alloc: Allocator, options: ExecuteOptions) !ManagedExecutionResult {
        const worker = options.caller_worker orelse return self.refuse(alloc, .wait_unavailable);
        if (options.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        if (try self.holdForUserAnswer(options)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=user_answer_owed", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = answer_owed });
        }
        // Registered first, so a child that ends before the wait starts
        // still ends it.
        self.setWaiter(worker);
        defer self.setWaiter(null);
        if (self.nothingCanArrive(worker)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=quiet", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = nothing_can_arrive });
        }
        if (self.onlyNotedApprovalsRemain(worker)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=approvals_waiting", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = approvals_waiting });
        }
        // The ones it waits for, named in its result for its row.
        var roster_arena = std.heap.ArenaAllocator.init(alloc);
        defer roster_arena.deinit();
        const waited_for = try self.roster(roster_arena.allocator(), true);
        debug_trace.eventf("mailbox", "wait_begin", .{}, "agent={s}", .{self.ownerName()});
        var wake = switch (self.awaitPost(worker, options.cancel_flag)) {
            .quiet => {
                debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason=quiet", .{self.ownerName()});
                return self.encodeManaged(alloc, .{ .ok = true, .result = nothing_can_arrive, .subagents = waited_for });
            },
            .approvals_waiting => {
                debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason=approvals_waiting", .{self.ownerName()});
                return self.encodeManaged(alloc, .{ .ok = true, .result = approvals_waiting, .subagents = waited_for });
            },
            .wake => |value| value,
        };
        if (options.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) wake = .stopped;
        }
        // Mail joins the owner's running turn only where the host marks its
        // turns; elsewhere, as in ACP, it starts the next one, and the owner
        // must end this turn to read it (`tests/tla/subagent/MainMail.tla`
        // WaitHonest).
        const read: MailRead = if (wake == .posted and worker.queuedMailJoinsTurn()) .this_turn else .next_turn;
        const senders: MailSenders = if (wake == .posted) worker.queuedAuthors() else .empty;
        debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason={s} said={s} user={} parent={} child={}", .{
            self.ownerName(),
            @tagName(wake),
            if (read == .this_turn) "follows" else "next",
            senders.contains(.user),
            senders.contains(.parent),
            senders.contains(.child),
        });
        return switch (wake) {
            .posted => self.encodeManaged(alloc, .{
                .ok = true,
                .result = try mailArrivedText(roster_arena.allocator(), senders, read),
                .subagents = waited_for,
            }),
            // The wake names the restart's nudge, read with it under the
            // worker's lock: a cancel that lands after it still leaves this
            // wait ended by the restart.
            .nudged => self.encodeManaged(alloc, .{ .ok = true, .result = nudgedWaitResult(false), .subagents = waited_for }),
            .nudged_for_restart => self.encodeManaged(alloc, .{ .ok = true, .result = nudgedWaitResult(true), .subagents = waited_for }),
            .stopped => error.Cancelled,
        };
    }

    /// The names of this host's open subagents, or of those working when
    /// `working_only`, joined with ", " in the order `status` lists them, for
    /// the row of a call that concerns them all. Null when there are none.
    /// Reads what `status` reads, under the same locks, so any thread may
    /// call it. The caller owns the result.
    pub fn rosterNames(self: *Runtime, alloc: Allocator, working_only: bool) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const names = try self.roster(arena.allocator(), working_only);
        if (names.len == 0) return null;
        return try std.mem.join(alloc, ", ", names);
    }

    /// The names `rosterNames` joins, allocated in `alloc`.
    fn roster(self: *Runtime, alloc: Allocator, working_only: bool) ![]const []const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        return self.rosterOf(alloc, registry, working_only);
    }

    /// `roster` for a caller that holds the admission mutex and has loaded
    /// `registry` under the registry lock.
    fn rosterOf(self: *Runtime, alloc: Allocator, registry: child_state.Registry, working_only: bool) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            if (working_only and !self.isBusyLocked(child.id)) continue;
            try names.append(alloc, name);
        }
        return names.items;
    }

    /// How long a team note is good for. A `kept` note is built for one turn of
    /// the owner and returned for the rest of it; a `fresh` one is built for
    /// each request.
    const NoteKind = enum { kept, fresh };

    /// The refusal for `stop`, `close`, or `status` naming `agent`, which no
    /// open subagent bears: it names the open ones. Takes the locks itself, so
    /// the caller holds neither.
    fn refuseNotOpen(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const open = try self.roster(scratch.allocator(), false);
        return self.refuse(alloc, .{ .child_unavailable = .{ .not_open = .{ .agent = agent, .open = open } } });
    }

    /// What a subagent is doing, as `status` says it.
    const ChildState = enum {
        awaiting_approval,
        awaiting_answer,
        working,
        interrupted,
        finished,
        idle,
        /// The registry holds a work for the child that nothing runs, because
        /// an end could not be recorded. Messages to it are refused until a
        /// restart clears it.
        refusing,

        fn label(self: ChildState) []const u8 {
            return switch (self) {
                .awaiting_approval => "waiting for an approval",
                .awaiting_answer => "waiting for the user's answer",
                .working => "working",
                .interrupted => "interrupted",
                .finished => "finished",
                .idle => "idle",
                .refusing => "refuses messages until fx restarts",
            };
        }

        /// The state as a row of the team note says it. Neither the start nor
        /// the end of an approval or question wait reaches the owner during
        /// its turn, so a kept note shows each row as it was when the turn
        /// started. Only a waiting row says so: it is the row the owner could
        /// act on wrongly, by asking the user to answer a prompt already
        /// answered. A row that reads working after a wait began is as on
        /// main, and `status` shows the wait.
        fn noteLabel(self: ChildState, kind: NoteKind) []const u8 {
            return switch (kind) {
                .fresh => self.label(),
                .kept => switch (self) {
                    inline .awaiting_approval, .awaiting_answer => |state| comptime state.label() ++ " when this turn started",
                    .working, .interrupted, .finished, .idle, .refusing => self.label(),
                },
            };
        }
    };

    /// The children whose running turns wait for the user to answer a
    /// permission request or a question now, which `childStateLocked`
    /// reports as waiting, not working. In the app a child's request waits on
    /// its own agent's worker and the registry says nothing of it, so this
    /// reads the workers: the owner's, for the parent's works, and those of
    /// the turns the user started on a child's screen. (ACP and `fx ask` keep
    /// the approval in the registry as `.awaiting_approval`.) Call it under
    /// `admission_mutex` and before taking the state-store lock
    /// (`managed_owner.Owner.userWaits`). The result is in `alloc`, which
    /// should be an arena.
    fn userWaitsLocked(self: *Runtime, alloc: Allocator) ![]const managed_owner.Owner.UserWaiting {
        var waits: std.ArrayList(managed_owner.Owner.UserWaiting) = .empty;
        for (self.turn_works.items) |work| {
            const worker = work.worker orelse continue;
            const waiting_for = worker.userWait() orelse continue;
            try waits.append(alloc, .{ .child_id = work.child_id, .wait = waiting_for });
        }
        try waits.appendSlice(alloc, try self.managed.userWaits(alloc));
        return waits.items;
    }

    /// Under `admission_mutex`. `waits` is what `userWaitsLocked` returned
    /// while the lock was held.
    fn childStateLocked(self: *const Runtime, child: child_state.Child, waits: []const managed_owner.Owner.UserWaiting) ChildState {
        // The registry holds a work that nothing runs: an end could not be
        // recorded. Nothing starts or ends it, and its messages are refused,
        // until a restart clears it.
        const open = child.phase == .running or child.phase == .awaiting_approval;
        if (open and !self.isBusyLocked(child.id) and !self.inTurnWorkLocked(child.id)) return .refusing;
        if (child.phase == .awaiting_approval) return .awaiting_approval;
        if (self.isBusyLocked(child.id)) {
            // A wait counts only while the child works, so one a turn's end
            // left behind could not outlast it.
            for (waits) |entry| if (std.mem.eql(u8, entry.child_id, child.id)) return switch (entry.wait) {
                .approval => .awaiting_approval,
                .question => .awaiting_answer,
            };
            return .working;
        }
        return switch (child.phase) {
            .interrupted => .interrupted,
            .finished => .finished,
            else => .idle,
        };
    }

    /// How many idle subagents a new subagent's start names; it counts the
    /// rest.
    const max_named_idle: usize = 8;

    /// The names of this host's subagents other than `except_child_id` that
    /// `status` would list as idle with no message waiting, in its order:
    /// those a new subagent's start names
    /// (`tests/tla/subagent/StopMessage.tla` NamesTheIdle). Allocated in
    /// `alloc`, which should be an arena: the registry it reads stays there.
    fn idleOthers(self: *Runtime, alloc: Allocator, except_child_id: []const u8) ![]const IdleEntry {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        var entries: std.ArrayList(IdleEntry) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (std.mem.eql(u8, child.id, except_child_id)) continue;
            if (self.closingIndexLocked(child.id) != null or self.hasPendingLocked(child.id)) continue;
            // A child that waits for the user is busy, so it is not idle
            // whichever way it waits.
            if (self.childStateLocked(child, &.{}) != .idle) continue;
            try entries.append(alloc, .{ .name = name, .purpose = child.purpose });
        }
        return entries.items;
    }

    /// How many subagents the owner's list names; it counts the rest.
    const max_team_listed: usize = 20;

    /// The owner's subagents as one runtime note: each one's name, what it
    /// is doing, how its last work ended, and what it is for, with how to
    /// manage them. Null when it has none. The note for the owner's turn
    /// `turn_id` is built once and kept for the rest of that turn, so a
    /// request's runtime context changes only when a turn starts
    /// (`src/core/agent/runtime/runtime_context.zig`); a report or a new
    /// start tells the owner of a change within the turn. A row of the kept
    /// note that waits for the user says so "when this turn started", since
    /// neither the start nor the end of a wait tells the owner
    /// (`ChildState.noteLabel`). A `turn_id` of 0, as in ACP, whose turns
    /// have no id here, builds it afresh each time, and its rows say no more
    /// than `status` does. The note is in `alloc`.
    pub fn teamNote(self: *Runtime, alloc: Allocator, turn_id: u64) Allocator.Error!?[]u8 {
        if (turn_id != 0) {
            self.team_mutex.lockUncancelable(io_mod.getIo());
            defer self.team_mutex.unlock(io_mod.getIo());
            if (self.team_turn == turn_id) return if (self.team_note) |note| try alloc.dupe(u8, note) else null;
        }
        const started = io_mod.nanoTimestamp();
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const kind: NoteKind = if (turn_id == 0) .fresh else .kept;
        const built = self.buildTeamNote(scratch.allocator(), kind) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // The note is extra: a turn goes without it.
                debug_trace.eventf("subagent", "team_note_unavailable", .{}, "agent={s} turn={d} err={s}", .{ self.ownerName(), turn_id, @errorName(err) });
                return null;
            },
        };
        debug_trace.eventf("subagent", "team_note", .{}, "agent={s} turn={d} listed={d} more={d} bytes={d} build_us={d}", .{
            self.ownerName(),                 turn_id,                                           built.listed, built.more,
            if (built.note) |n| n.len else 0, @divTrunc(io_mod.nanoTimestamp() - started, 1000),
        });
        if (turn_id != 0) {
            const kept = if (built.note) |note| try self.alloc.dupe(u8, note) else null;
            self.team_mutex.lockUncancelable(io_mod.getIo());
            defer self.team_mutex.unlock(io_mod.getIo());
            if (self.team_note) |old| self.alloc.free(old);
            self.team_note = kept;
            self.team_turn = turn_id;
        }
        return if (built.note) |note| try alloc.dupe(u8, note) else null;
    }

    const BuiltTeam = struct { note: ?[]const u8, listed: usize, more: usize };

    /// Reads the registry under the same locks as `status`.
    fn buildTeamNote(self: *Runtime, alloc: Allocator, kind: NoteKind) !BuiltTeam {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const waits = try self.userWaitsLocked(alloc);
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        var rows: std.ArrayList(TeamRow) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            try rows.append(alloc, .{
                .name = name,
                .state = self.childStateLocked(child, waits).noteLabel(kind),
                .outcome = if (child.last_outcome) |outcome| @tagName(outcome) else null,
                .purpose = child.purpose,
            });
        }
        if (rows.items.len == 0) return .{ .note = null, .listed = 0, .more = 0 };
        const listed = @min(rows.items.len, max_team_listed);
        return .{ .note = try teamNoteText(alloc, rows.items, max_team_listed), .listed = listed, .more = rows.items.len - listed };
    }

    /// `status`: each subagent, or the one named, with what it is doing.
    fn statusOf(self: *Runtime, alloc: Allocator, agent: ?[]const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        var listed: usize = 0;
        // The open subagents a status that names none reports on, named in
        // its result for its row.
        var open: std.ArrayList([]const u8) = .empty;
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        // Read before the state-store lock below: the owner takes the
        // registry's lock under its own mutex.
        const calls = try self.managed.currentCalls(a);
        const now_ms = io_mod.awakeMilliTimestamp();
        const waits = try self.userWaitsLocked(a);
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(a);
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            if (agent) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            if (agent == null) try open.append(a, name);
            var waiting: usize = 0;
            for (self.pending.items) |item| {
                if (std.mem.eql(u8, item.child_id, child.id)) waiting += 1;
            }
            if (listed > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
            const state = self.childStateLocked(child, waits);
            out.writer.print("{s}: {s}", .{ name, state.label() }) catch return error.OutOfMemory;
            var showed_call = false;
            if (self.isBusyLocked(child.id)) for (calls) |entry| {
                if (!std.mem.eql(u8, entry.child_id, child.id)) continue;
                const active_call = entry.call orelse break;
                out.writer.print(", in {s} for ", .{active_call.label()}) catch return error.OutOfMemory;
                activity_status.writeElapsed(&out.writer, @intCast(active_call.runningMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
                showed_call = true;
                break;
            };
            if (state == .working) try writeChildActivity(&out.writer, calls, child.id, showed_call, now_ms);
            if (waiting > 0) out.writer.print(", {d} waiting message{s}", .{ waiting, if (waiting == 1) "" else "s" }) catch return error.OutOfMemory;
            if (child.last_outcome) |outcome| out.writer.print(", last work {s}", .{@tagName(outcome)}) catch return error.OutOfMemory;
            out.writer.print(", reports {s}", .{@tagName(child.report_rule)}) catch return error.OutOfMemory;
            if (child.purpose) |purpose| out.writer.print(". For: {s}", .{purpose}) catch return error.OutOfMemory;
            listed += 1;
        }
        for (self.user_closed.items) |name| {
            if (agent) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            // A close that couldn't be saved left the child in place.
            if (registry.findPersistent(name) != null) continue;
            if (listed > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
            out.writer.print("{s}: closed by the user; a message to it starts a new one with no history", .{name}) catch return error.OutOfMemory;
            listed += 1;
        }
        if (agent) |wanted| if (listed == 0) {
            const open_now = try self.rosterOf(a, registry, false);
            return self.refuse(alloc, .{ .child_unavailable = .{ .not_open = .{ .agent = wanted, .open = open_now } } });
        };
        if (listed == 0) out.writer.writeAll("No subagents yet.") catch return error.OutOfMemory;
        return self.encodeManaged(alloc, .{ .ok = true, .result = out.written(), .subagents = if (agent == null) open.items else null });
    }

    /// `stop`: ends the named child's running turn, which then owes no
    /// report, and drops the messages waiting for it.
    fn stopChild(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        const dropped, const stopped = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const waiting = self.dropPendingLocked(child_id, "stopped");
            // The stopped turn's unread messages go with it, so they count
            // too, and so do the messages its slot keeps or carries into the
            // next work, all in the owner's one step (`Owner.stop`,
            // `tests/tla/subagent/StopMessage.tla` NoSilentLoss). A work that
            // already ended is the other case: the slot keeps what the turn
            // never took until the end hook, and `takeDropped` counts it.
            const unread = self.managed.stop(child_id);
            end_test_controls.holdInStop(child_id);
            if (unread) |count| break :blk .{ waiting + count, true };
            break :blk .{ waiting + self.managed.takeDropped(child_id), self.stopTurnWorkLocked(child_id) };
        };
        self.refuseAfterCancel(child_id, stopped_approval_feedback);
        debug_trace.eventf("mailbox", "stop", .{}, "target={s} by=parent running={} dropped={d}", .{ child_id, stopped, dropped });
        const dropped_text = switch (dropped) {
            0 => "",
            1 => "the message waiting for it was dropped",
            else => try a.print("the {d} messages waiting for it were dropped", .{dropped}),
        };
        const text = if (stopped)
            try a.print("Stopped {s}: its turn ended{s}{s}.", .{ agent, if (dropped > 0) ", and " else "", dropped_text })
        else
            try a.print("{s} was not working{s}{s}.", .{ agent, if (dropped > 0) "; " else "", dropped_text });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    /// `approve` and `deny`: answers the one approval request `agent` waits
    /// on. `approve` carries the parent's own authority (RULES.md R4.1,
    /// R4.3): the subagent's exact call is checked as if the parent made it,
    /// and a check that refuses, fails, or cannot be made refuses the request
    /// (R4.2). `deny` only refuses, so it needs no check. The request is
    /// allowed once, or refused with the reason the child reads.
    fn answerApproval(
        self: *Runtime,
        alloc: Allocator,
        agent: []const u8,
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        approval_check: ?ApprovalCheck,
    ) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        var pending = (try self.approvals.firstPendingForChild(a, child_id)) orelse
            return self.encodeManaged(alloc, .{
                .ok = true,
                .result = try a.print("{s} has no approval request waiting.", .{agent}),
            });
        defer pending.deinit(a);
        const label = pending.request.view().label;
        // No lock is held here: the check can wait for the user or the
        // reviewer. The request can end meanwhile, which `resolve` reports.
        var unchecked = approval_check == null;
        var denial: ?[]const u8 = null;
        // The note the person typed with their allow on main's check, which
        // goes to the subagent with the allow.
        var allow_note: ?[]const u8 = null;
        if (decision != .deny) {
            if (approval_check) |check| {
                const verdict = check.check_fn(check.context, a, pending.call) catch |err| blk: {
                    debug_trace.logf("subagent", "approval check failed agent={s} err={s}", .{ agent, @errorName(err) });
                    unchecked = true;
                    // Not an allow: `unchecked` refuses the request below, with no note.
                    break :blk ApprovalVerdict{ .allow = null };
                };
                switch (verdict) {
                    .allow => |note| allow_note = note,
                    .deny => |why| denial = why,
                }
            }
        }
        if (decision != .deny and (unchecked or denial != null)) {
            if (self.interrupting_approval_waits.load(.seq_cst)) {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=reload_interrupt", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            }
            const reason = denial orelse unchecked_approval_feedback;
            const resolution = self.approvals.resolve(
                pending.request_id,
                pending.child_id,
                .deny,
                reason,
                io_mod.milliTimestamp(),
            ) catch |err| switch (err) {
                // The request ended while the check ran: its worker is gone, so
                // the answer has nowhere to go, and the parent must not read
                // otherwise.
                error.RequestNotFound => {
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                    return self.encodeManaged(alloc, .{
                        .ok = true,
                        .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                    });
                },
                else => |other| {
                    debug_trace.logf("subagent", "approval answer failed agent={s} err={s}", .{ agent, @errorName(other) });
                    return self.encodeManaged(alloc, .{
                        .ok = false,
                        .error_code = "approval_not_answered",
                        .result = try a.print("fx could not answer {s}'s approval request: {s}. Call status, then try again.", .{ agent, @errorName(other) }),
                    });
                },
            };
            if (resolution == .rejected) {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            }
            const text = if (denial) |why|
                try a.print("Refused {s}'s request: {s}. Your permissions did not allow it: {s}", .{ agent, label, why })
            else
                try a.print("Refused {s}'s request: {s}. fx cannot check it against your permissions here.", .{ agent, label });
            return self.encodeManaged(alloc, .{ .ok = true, .result = text });
        }
        const resolution = self.approvals.resolveWithReason(
            pending.request_id,
            pending.child_id,
            decision,
            if (decision == .deny) feedback else allow_note,
            if (decision == .deny) .parent_denied else null,
            io_mod.milliTimestamp(),
        ) catch |err| switch (err) {
            // The request ended before this answer: the child already stopped
            // waiting, and the parent must not read otherwise.
            error.RequestNotFound => {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            },
            else => |other| {
                debug_trace.logf("subagent", "approval answer failed agent={s} err={s}", .{ agent, @errorName(other) });
                return self.encodeManaged(alloc, .{
                    .ok = false,
                    .error_code = "approval_not_answered",
                    .result = try a.print("fx could not answer {s}'s approval request: {s}. Call status, then try again.", .{ agent, @errorName(other) }),
                });
            },
        };
        if (resolution == .rejected) {
            debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
            return self.encodeManaged(alloc, .{
                .ok = true,
                .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
            });
        }
        const text = if (decision == .deny)
            try a.print("Refused {s}'s request: {s}.", .{ agent, label })
        else
            try a.print("Allowed {s}'s request: {s}.", .{ agent, label });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    /// Refuses the request `child_id` waits on, with the reason it reads, once a
    /// stop or close has cancelled its turn. The cancel must come first: the
    /// refusal wakes the child, and a child that woke before its turn's cancel
    /// would save the call as refused, not cancelled
    /// (`tests/tla/subagent/ParentApproval.tla` StopSavesCancelled). A turn on
    /// the child's own agent is already declined by its cancel, so this only
    /// drops its request then. Call with no lock held: `refuseChild` takes only
    /// the registry's mutex and releases it before it answers the worker, so
    /// it cannot cycle with a stop (admission, then owner, then worker).
    fn refuseAfterCancel(self: *Runtime, child_id: []const u8, feedback: []const u8) void {
        _ = self.approvals.refuseChild(child_id, feedback);
    }

    /// Ends the turn of a work the parent didn't start, as its `stop`
    /// ends one it did: the work owes no report.
    fn stopTurnWorkLocked(self: *Runtime, child_id: []const u8) bool {
        const index = self.findTurnWorkLocked(child_id) orelse return false;
        const work = &self.turn_works.items[index];
        work.stopped_by = .parent;
        const worker = work.worker orelse return true;
        // The work's own turn, and no other, in one step under the worker's
        // lock: a turn that has not begun begins stopped. The child's own
        // log keeps the stop's cancel either way (D108,
        // `tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn).
        const turn_id = work.prompt_turn_id orelse {
            debug_trace.eventf("mailbox", "turn_work_stop_unnamed", .{}, "child={s} work_id={s}: the stop reaches no turn", .{ child_id, work.work_id });
            return true;
        };
        _ = worker.stopTurn(turn_id, .kept_in_log);
        return true;
    }

    /// Who closes a child: its parent's `close`, or the user from the
    /// agent list.
    pub const CloseBy = enum { parent, user };

    /// What a close found: whether the child's work was running, and how
    /// many of the parent's messages waiting for it were dropped.
    pub const Closed = struct { stopped: bool, dropped: usize };

    /// Closes child `child_id` for good: the parent's messages waiting for
    /// it are dropped, its running work or turn is stopped, and once nothing
    /// of it runs the close is written to the parent's log and it leaves
    /// this host's children (`child_state.Store.close`). The parent's close
    /// owes no report; the user's close of work the parent started reports
    /// that the user closed it. The app drops the child's agent once it
    /// takes the child from `takeClosed`. False when there is no such child.
    pub fn closeChild(self: *Runtime, child_id: []const u8, by: CloseBy) !?Closed {
        var name_buf: [domain.max_agent_name_bytes]u8 = undefined;
        const name: ?[]const u8 = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(self.alloc);
            defer registry.deinit(self.alloc);
            const child = registry.findById(child_id) orelse return null;
            const value = child.agentName() orelse break :blk null;
            @memcpy(name_buf[0..value.len], value);
            break :blk name_buf[0..value.len];
        };
        const result: Closed, const settle_now = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.closingIndexLocked(child_id) != null) break :blk .{ .{ .stopped = false, .dropped = 0 }, false };
            const owned = try self.alloc.dupe(u8, child_id);
            errdefer self.alloc.free(owned);
            const unseen = try self.alloc.dupe(u8, child_id);
            errdefer self.alloc.free(unseen);
            try self.closing.ensureUnusedCapacity(self.alloc, 1);
            try self.closed_unseen.ensureUnusedCapacity(self.alloc, 1);
            const dropped = self.dropPendingLocked(child_id, "closed");
            // A message waiting for the closed child's start is refused by
            // its own call, so the close does not count it.
            for (self.start_waits.items) |wait| {
                if (std.mem.eql(u8, wait.child_id, child_id)) wait.closed = true;
            }
            // The parent's close drops the closed turn's unread messages and
            // the ones its slot keeps or carries into the next work, and counts
            // them in the owner's one step, as its stop does. A user's close that
            // ends a running work counts none of them here: the slot's end counts
            // them for the work's report (`WorkEnd.dropped_by_user`). A close that
            // finds the work ended counts what the slot keeps (`takeDropped`).
            var unread: usize = 0;
            var ended_turn = false;
            const stopped = switch (by) {
                .parent => if (self.managed.stop(child_id)) |count| ended: {
                    unread = count;
                    ended_turn = true;
                    break :ended true;
                } else false,
                .user => user: {
                    ended_turn = self.managed.closeByUser(child_id);
                    break :user ended_turn;
                },
            } or self.stopTurnWorkLocked(child_id);
            if (by == .parent) end_test_controls.holdInStop(child_id);
            if (!ended_turn) unread += self.managed.takeDropped(child_id);
            // A user's close tells the parent what it dropped, as a stop does,
            // and keeps the name for main's status and its next message to it.
            if (by == .user) {
                self.noteUserDropLocked(child_id, dropped + unread, true);
                if (name) |value| self.noteUserClosedLocked(value);
            }
            self.closing.appendAssumeCapacity(.{ .id = owned });
            if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(child_id);
            // A message waiting for the closed child's start is refused now.
            self.managed.noteStartChange();
            self.closed_unseen.appendAssumeCapacity(unseen);
            self.closed_waiting.store(true, .release);
            debug_trace.eventf("mailbox", "close", .{}, "target={s} by={s} running={} dropped={d}", .{ child_id, @tagName(by), stopped, dropped + unread });
            break :blk .{ .{ .stopped = stopped, .dropped = dropped + unread }, !self.isBusyLocked(child_id) and !self.inTurnWorkLocked(child_id) };
        };
        self.refuseAfterCancel(child_id, if (by == .user) user_closed_approval_feedback else parent_closed_approval_feedback);
        if (settle_now and !self.settleClose(child_id)) return error.CloseNotSaved;
        return result;
    }

    /// `close`: closes the named child for good (`closeChild`).
    fn closeNamed(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        const closed = (self.closeChild(child_id, .parent) catch |err| switch (err) {
            error.CloseNotSaved => return self.encodeManaged(alloc, .{
                .ok = false,
                .error_code = "close_not_saved",
                .result = try a.print("The close of {s} couldn't be saved, so it is still open.", .{agent}),
            }),
            else => return err,
        }) orelse return self.refuseNotOpen(alloc, agent);
        const dropped_text = switch (closed.dropped) {
            0 => "",
            1 => " The message waiting for it was dropped.",
            else => try a.print(" The {d} messages waiting for it were dropped.", .{closed.dropped}),
        };
        const text = try a.print("Closed {s}{s}.{s} A later message to {s} starts a new one.", .{
            agent,
            if (closed.stopped) ", ending its turn" else "",
            dropped_text,
            agent,
        });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    const CloseChildFn = *const fn (*Runtime, []const u8, CloseBy) anyerror!?Closed;

    const BatchCloseState = struct {
        closed_count: usize = 0,
        lines_written: usize = 0,
        any_not_open: bool = false,
        any_not_saved: bool = false,
        first_err: ?anyerror = null,
    };

    fn callCloseChild(self: *Runtime, child_id: []const u8, by: CloseBy) anyerror!?Closed {
        return self.closeChild(child_id, by);
    }

    fn recordBatchCloseError(
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        agent: []const u8,
        child_id: ?[]const u8,
        err: anyerror,
    ) Allocator.Error!void {
        if (state.first_err == null) state.first_err = err;
        debug_trace.logf(
            "mailbox",
            "close failed child={s} agent={s} err={s}",
            .{ child_id orelse "unknown", agent, @errorName(err) },
        );
        // An allocating writer fails only when it cannot grow.
        writer.print("The close of {s} failed, so it is still open.\n", .{agent}) catch return error.OutOfMemory;
        state.lines_written += 1;
    }

    fn recordBatchNotOpen(
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        agent: []const u8,
    ) !void {
        writer.print("No open subagent is named \"{s}\".\n", .{agent}) catch return error.OutOfMemory;
        state.lines_written += 1;
        state.any_not_open = true;
    }

    fn closeManyAgent(
        self: *Runtime,
        a: Allocator,
        agent: []const u8,
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        close_fn: CloseChildFn,
    ) !void {
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        };
        const id = child_id orelse {
            try recordBatchNotOpen(writer, state, agent);
            return;
        };
        const closed_opt = close_fn(self, id, .parent) catch |err| switch (err) {
            error.CloseNotSaved => {
                writer.print("The close of {s} couldn't be saved, so it is still open.\n", .{agent}) catch return error.OutOfMemory;
                state.lines_written += 1;
                state.any_not_saved = true;
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => return recordBatchCloseError(writer, state, agent, id, err),
        };
        const closed = closed_opt orelse {
            try recordBatchNotOpen(writer, state, agent);
            return;
        };
        const dropped_text = switch (closed.dropped) {
            0 => "",
            1 => " The message waiting for it was dropped.",
            // Child already closed; keep the closed line without the count suffix on OOM.
            else => a.print(" The {d} messages waiting for it were dropped.", .{closed.dropped}) catch "",
        };
        state.closed_count += 1;
        writer.print("Closed {s}{s}.{s}\n", .{
            agent,
            if (closed.stopped) ", ending its turn" else "",
            dropped_text,
        }) catch return error.OutOfMemory;
        state.lines_written += 1;
    }

    /// `close` with `agents`: closes each unique name in order, reporting one
    /// line per name and ending with the reopen note.
    fn closeMany(self: *Runtime, alloc: Allocator, agents_list: []const []const u8) !ManagedExecutionResult {
        return self.closeManyWith(alloc, agents_list, callCloseChild);
    }

    fn batchRoster(self: *Runtime, alloc: Allocator) ![]const []const u8 {
        if (comptime @import("builtin").is_test) {
            if (self.test_batch_roster_error) |err| return err;
        }
        return self.roster(alloc, false);
    }

    fn closeManyWith(
        self: *Runtime,
        alloc: Allocator,
        agents_list: []const []const u8,
        close_fn: CloseChildFn,
    ) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();

        var out: std.Io.Writer.Allocating = .init(a);
        var state: BatchCloseState = .{};

        for (agents_list) |agent| {
            const closed_before = state.closed_count;
            self.closeManyAgent(a, agent, &out.writer, &state, close_fn) catch |err| {
                // Once close_fn closed the child, never report it as failed/open.
                if (state.closed_count > closed_before) return error.OutOfMemory;
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try recordBatchCloseError(&out.writer, &state, agent, null, err);
            };
        }

        if (state.lines_written == 0) {
            return state.first_err orelse error.Unexpected;
        }

        if (state.any_not_open) {
            if (self.batchRoster(a)) |open| {
                refusal.writeOpenRoster(&out.writer, open) catch return error.OutOfMemory;
                out.writer.writeByte('\n') catch return error.OutOfMemory;
            } else |err| {
                if (state.closed_count == 0) return err;
                debug_trace.logf("mailbox", "batch close roster skipped err={s}", .{@errorName(err)});
            }
        }
        out.writer.writeAll("A later message to a closed name starts a new one.") catch return error.OutOfMemory;

        if (state.closed_count > 0) {
            return self.encodeManaged(alloc, .{ .ok = true, .result = out.written() });
        }
        const err_code: []const u8 = if (state.any_not_saved)
            "close_not_saved"
        else if (!state.any_not_open and state.first_err != null)
            @tagName(std.meta.Tag(refusal.Refusal).host_failure)
        else
            @tagName(std.meta.Tag(refusal.Refusal).child_unavailable);
        return self.encodeManaged(alloc, .{
            .ok = false,
            .error_code = err_code,
            .result = out.written(),
        });
    }

    /// Whether a child was closed since the last `takeClosed`.
    pub fn hasClosed(self: *const Runtime) bool {
        return self.closed_waiting.load(.acquire);
    }

    /// The children closed or closing since the last call, for the app to
    /// drop their agents. The caller owns the ids. Cheap when none is.
    pub fn takeClosed(self: *Runtime, alloc: Allocator) ![][]u8 {
        if (!self.closed_waiting.load(.acquire)) return &.{};
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const ids = try alloc.alloc([]u8, self.closed_unseen.items.len);
        var moved: usize = 0;
        errdefer {
            for (ids[0..moved]) |id| alloc.free(id);
            alloc.free(ids);
        }
        for (self.closed_unseen.items) |id| {
            ids[moved] = try alloc.dupe(u8, id);
            moved += 1;
        }
        for (self.closed_unseen.items) |id| self.alloc.free(id);
        self.closed_unseen.clearRetainingCapacity();
        self.closed_waiting.store(false, .release);
        return ids;
    }

    fn removeStartWaitLocked(self: *Runtime, wait: *StartWait) void {
        for (self.start_waits.items, 0..) |item, index| {
            if (item != wait) continue;
            _ = self.start_waits.swapRemove(index);
            return;
        }
    }

    fn closingIndexLocked(self: *const Runtime, child_id: []const u8) ?usize {
        for (self.closing.items, 0..) |entry, index| if (std.mem.eql(u8, entry.id, child_id)) return index;
        return null;
    }

    /// A closing child's work ended: it takes no next work, and what waits
    /// for it is dropped. False for a child that isn't closing. Hold the
    /// admission mutex.
    fn endClosingWorkLocked(self: *Runtime, end: managed_owner.WorkEnd) bool {
        if (self.closingIndexLocked(end.child_id) == null) return false;
        self.forgetCallLocked(end.work_id);
        _ = self.dropPendingLocked(end.child_id, "closed");
        // A turn that began before the close, waiting for this work to end
        // so its own could open, never reached the log: it goes with it.
        if (self.findTurnWorkLocked(end.child_id)) |index| if (!self.turn_works.items[index].opened) {
            var waiting = self.turn_works.swapRemove(index);
            debug_trace.eventf("mailbox", "turn_work_dropped", .{}, "child={s} work_id={s} reason=closed", .{ end.child_id, waiting.work_id });
            waiting.deinit(self.alloc);
        };
        self.clearBusyLocked(end.child_id);
        self.managed.markEnding(end.child_id);
        return true;
    }

    /// Writes the close of `child_id` once nothing of it runs, when it is
    /// closing. The child stays closing until the write returns: the write
    /// runs outside `admission_mutex`, which the main loop takes, so the mark
    /// is what keeps the child out of the list, marked in the trace, and
    /// closed to messages meanwhile. One thread writes a close; another that
    /// reaches it meanwhile leaves it to that one. False only when the write
    /// failed, which leaves the child listed again, as before its close, and
    /// is traced.
    fn settleClose(self: *Runtime, child_id: []const u8) bool {
        return self.settleCloseFor(child_id, false) != .failed;
    }

    /// How `settleCloseFor` left a child's close.
    const Settled = enum {
        /// Nothing was left to write, or this thread wrote the close.
        settled,
        /// This thread's write failed.
        failed,
        /// Another thread is writing it.
        left,
    };

    /// `settleClose`, for a caller that owes the owner's `wait` a nudge
    /// (`nudge_owed`): when another thread is writing the close, that
    /// thread is told to send the nudge after its write returns
    /// (`Closing.nudge_after`), under the same lock that reads the mark.
    fn settleCloseFor(self: *Runtime, child_id: []const u8, nudge_owed: bool) Settled {
        const work_id = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const index = self.closingIndexLocked(child_id) orelse return .settled;
            const entry = &self.closing.items[index];
            if (entry.settling) {
                if (nudge_owed) entry.nudge_after = true;
                return .left;
            }
            if (self.isBusyLocked(child_id) or self.inTurnWorkLocked(child_id)) return .settled;
            const id = self.alloc.print(close_work_prefix ++ "{s}", .{entry.id}) catch |err| {
                _ = self.finishCloseLocked(child_id, err);
                return .failed;
            };
            entry.settling = true;
            self.closing_changed.broadcast(io_mod.getIo());
            break :blk id;
        };
        defer self.alloc.free(work_id);
        const owned = work_id[close_work_prefix.len..];
        close_test_controls.holdWrite(owned);
        // The registry's lock is released before admission's is taken.
        const failure: ?anyerror = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            if (close_test_controls.failedWrite()) |err| break :blk err;
            self.managed.state_store.close(owned, work_id) catch |err| break :blk err;
            break :blk null;
        };
        self.finishClose(owned, failure);
        if (failure != null) return .failed;
        debug_trace.eventf("mailbox", "closed", .{}, "child={s}", .{owned});
        self.managed.forgetFeedback(owned);
        if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(owned);
        return .settled;
    }

    /// The end of a close, written or not: the child stops being closing. A
    /// close that couldn't be written leaves the child, so the app, if it
    /// hasn't yet, keeps its agent too.
    fn finishClose(self: *Runtime, child_id: []const u8, failure: ?anyerror) void {
        const nudge_after = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            break :blk self.finishCloseLocked(child_id, failure);
        };
        // A user's turn that ended meanwhile left its nudge to this write.
        if (nudge_after) self.nudgeWaiter();
    }

    /// Returns whether a turn's end left its nudge to this write.
    fn finishCloseLocked(self: *Runtime, child_id: []const u8, failure: ?anyerror) bool {
        if (failure) |err| debug_trace.logf("mailbox", "close not written child={s} err={s}", .{ child_id, @errorName(err) });
        var nudge_after = false;
        if (self.closingIndexLocked(child_id)) |index| {
            const removed = self.closing.swapRemove(index);
            self.closing_changed.broadcast(io_mod.getIo());
            nudge_after = removed.nudge_after;
            self.alloc.free(removed.id);
        }
        if (failure == null) return nudge_after;
        for (self.closed_unseen.items, 0..) |id, index| {
            if (!std.mem.eql(u8, id, child_id)) continue;
            self.alloc.free(self.closed_unseen.orderedRemove(index));
            break;
        }
        if (self.closed_unseen.items.len == 0) self.closed_waiting.store(false, .release);
        return nudge_after;
    }

    /// `message{agent: "parent"}`: a child of this host writes to the
    /// host's owner, and the owner, when it is a subagent, writes to its
    /// own parent. The message arrives framed as the subagent's.
    fn messageParent(self: *Runtime, alloc: Allocator, text: []const u8, options: ExecuteOptions, from_root: bool) !ManagedExecutionResult {
        if (from_root and !self.owner_has_parent) return self.refuse(alloc, .{ .no_parent = .none });
        const sink = self.report_sink orelse return self.refuse(alloc, .{ .no_parent = .unreachable_now });
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const agent = if (from_root) "" else self.childName(arena.allocator(), options.caller_id) catch |err| blk: {
            debug_trace.logf("mailbox", "child name unavailable child={s} err={s}", .{ options.caller_id, @errorName(err) });
            break :blk options.caller_id;
        };
        // What the user typed in the turn that sends it, from that turn's
        // own worker, so the parent sees the user's own words.
        const typed: []const []const u8 = if (options.caller_worker) |worker|
            worker.typedThisTurn(arena.allocator()) catch |err| blk: {
                debug_trace.logf("mailbox", "typed lines unavailable from={s} err={s}", .{ options.caller_id, @errorName(err) });
                break :blk &.{};
            }
        else
            &.{};
        sink.post(self, .{ .message = .{
            .to = if (from_root) .owners_parent else .owner,
            .agent = agent,
            .child_id = options.caller_id,
            .text = text,
            .user_typed = typed,
        } }) catch |err| return self.refuse(alloc, switch (err) {
            error.QueueFull => .{ .queue_full = .parent },
            error.ReceiverRestarting => .{ .no_parent = .restarting },
            else => .{ .no_parent = .unreachable_now },
        });
        debug_trace.eventf("mailbox", "post", .{}, "from={s} to={s} typed={d}", .{ options.caller_id, if (from_root) "owners_parent" else self.ownerName(), typed.len });
        return self.encodeManaged(alloc, .{ .ok = true, .result = "Sent to your parent. It arrives as your message, never as the user's." });
    }

    /// Tells the owner, as child `child_id`'s own message, that its request
    /// failed and waits: for a follow-up a message back gives it, when
    /// `resend`, and otherwise for the user. `reason` is the recovery's
    /// wording, such as "Sign-in expired".
    pub fn noteChildWaiting(self: *Runtime, child_id: []const u8, name: []const u8, reason: []const u8, resend: bool) void {
        const sink = self.report_sink orelse return debug_trace.logf("mailbox", "waiting note dropped child={s} reason=no_parent", .{child_id});
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const text = waitingNoteText(arena.allocator(), reason, resend) catch |err|
            return debug_trace.logf("mailbox", "waiting note lost child={s} err={s}", .{ child_id, @errorName(err) });
        postNote(self, sink, child_id, name, text, "waiting");
    }

    /// Tells the owner that child `child_id` needs the person for `reason`,
    /// such as an MCP server asking for input. `reason` is a fixed sentence
    /// for the kind, never an item's text, a field value or a URL (R4.8).
    pub fn noteChildNeedsUser(self: *Runtime, child_id: []const u8, name: []const u8, reason: []const u8) void {
        const sink = self.report_sink orelse return debug_trace.logf("mailbox", "needs_user note dropped child={s} reason=no_parent", .{child_id});
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const text = needsUserNoteText(arena.allocator(), reason) catch |err|
            return debug_trace.logf("mailbox", "needs_user note lost child={s} err={s}", .{ child_id, @errorName(err) });
        postNote(self, sink, child_id, name, text, "needs_user");
    }

    /// The person answered `child_id`'s request on its own screen, so its
    /// registry binding goes with it: main's later answer finds nothing and
    /// reads that the request is no longer waiting
    /// (`tests/tla/subagent/TuiParentApproval.tla` AnswerOnce).
    pub fn withdrawAnsweredApproval(self: *Runtime, child_id: []const u8, request_id: u64) usize {
        return self.approvals.withdrawChild(child_id, request_id);
    }

    /// Whether `child_id`'s worker request `request_id` waits on this host's
    /// owner, who was told of it and has not answered it.
    pub fn approvalWaitsNoted(self: *Runtime, child_id: []const u8, request_id: u64) bool {
        return self.approvals.waitsNoted(child_id, request_id);
    }

    /// Tells the owner, as child `child_id`'s own message, that it waits on
    /// the owner's approval for `label`, so a parent that would otherwise
    /// wait hears of it. A note for a child that is closing or gone, or one
    /// the parent's queue refuses, is dropped with a trace line.
    /// Returns whether the note was posted: false means the parent was not
    /// told, and the request is refused at once by its observer.
    pub fn noteChildApproval(self: *Runtime, child_id: []const u8, name: []const u8, label: []const u8) bool {
        if (!self.childListed(child_id)) {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=closed", .{child_id});
            return false;
        }
        const sink = self.report_sink orelse {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=no_parent", .{child_id});
            return false;
        };
        var stored: [live_metrics.max_label_bytes]u8 = undefined;
        const action = stored[0..live_metrics.storeLabel(&stored, label)];
        var buffer: [live_metrics.max_label_bytes + 384]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("fx: I wait for your approval to run: {s}. Answer with the subagent tool, action \"approve\" or \"deny\" and agent \"{s}\"; deny's message tells me why. Ask the user first only when the action is risky or you cannot judge it.", .{ action, name }) catch {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=too_long", .{child_id});
            return false;
        };
        sink.post(self, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = writer.buffered() } }) catch |err| {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason={s}", .{ child_id, @errorName(err) });
            return false;
        };
        debug_trace.eventf("mailbox", "approval_note_posted", .{}, "child={s}", .{child_id});
        return true;
    }

    /// Tells the owner, as child `child_id`'s own message, that a shell
    /// command of its running turn crossed the quiet limit, once for each
    /// quiet spell, so a parent that waits on it hears of a command that may
    /// be hung (`tests/tla/subagent/QuietRelay.tla`). A note for a child that
    /// is closing or gone, or one the parent's queue refuses, is dropped with
    /// a trace line. The check and the post are separate steps, since the
    /// sink takes its own locks: a close between them lets that one note
    /// through, as it does a child's own message.
    pub fn noteChildQuiet(self: *Runtime, child_id: []const u8, name: []const u8, crossing: types.QuietCrossing) void {
        if (!self.childOpen(child_id)) return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=closed quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        const sink = self.report_sink orelse return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=no_parent quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        var label: [live_metrics.max_label_bytes]u8 = undefined;
        const command = label[0..live_metrics.storeLabel(&label, crossing.command)];
        var buffer: [live_metrics.max_label_bytes + 256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        quietNoteText(&writer, command, crossing.quiet_ms, crossing.activity) catch
            return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=too_long quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        sink.post(self, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = writer.buffered() } }) catch |err|
            return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason={s} quiet_ms={d}", .{ child_id, @errorName(err), crossing.quiet_ms });
        debug_trace.eventf("mailbox", "quiet_note_posted", .{}, "child={s} quiet_ms={d}", .{ child_id, crossing.quiet_ms });
    }

    /// Whether `child_id` is still one of this host's children, read from the
    /// state store alone. A child that is closing but still listed lets its
    /// one note through, as a child's own message does; the slot's end
    /// settles it.
    fn childListed(self: *Runtime, child_id: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "approval note check failed child={s} err={s}", .{ child_id, @errorName(err) });
            return false;
        };
        for (registry.children) |child| if (std.mem.eql(u8, child.id, child_id)) return true;
        return false;
    }

    /// Whether `child_id` is one of this host's children and not closing.
    fn childOpen(self: *Runtime, child_id: []const u8) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.closingIndexLocked(child_id) != null) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "quiet note check failed child={s} err={s}", .{ child_id, @errorName(err) });
            return false;
        };
        for (registry.children) |child| if (std.mem.eql(u8, child.id, child_id)) return true;
        return false;
    }

    /// Records the start, or with a null `label` the end, of call `call_id`
    /// in child `child_id`'s running turn, for status:
    /// the interactive app calls it for its hosted children, whose events
    /// reach the app instead of the turn.
    pub fn noteChildCall(self: *Runtime, child_id: []const u8, call_id: []const u8, label: ?[]const u8) void {
        self.managed.noteCall(child_id, call_id, label, io_mod.awakeMilliTimestamp());
    }

    /// Records the latest turn phase in child `child_id`'s running turn, for
    /// status, for hosted children whose events reach the interactive app.
    pub fn noteChildPhase(self: *Runtime, child_id: []const u8, step_id: u64, phase: types.TurnPhase) void {
        self.managed.notePhase(child_id, step_id, phase, io_mod.awakeMilliTimestamp());
    }

    const ChildProfile = union(enum) {
        loaded: profiles.Profile,
        rejected: model_contract.Result,
    };

    /// Loads the profile a new child asks for, from the fx home and the
    /// session's workspace root (`cache_roots`, the profile cache's), as
    /// `fx --profile` does in the directory it runs in. The result and any
    /// message belong to `arena`.
    fn loadChildProfile(arena: Allocator, cache_roots: authority.ProfileCache.LoadRoots, name: []const u8) !ChildProfile {
        const roots = try profiles.Roots.init(arena, cache_roots.home, cache_roots.workspace_root);
        var failure: ?[]const u8 = null;
        const profile = profiles.load(arena, roots, name, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .rejected = .{ .ok = false, .error_code = "profile_unavailable", .result = failure } },
        };
        debug_trace.eventf("profile", "profile_admitted", .{}, "name={s} source={s} mode={s}", .{
            profile.name,
            @tagName(profile.source),
            if (profile.permission_mode) |mode| @tagName(mode) else "inherit",
        });
        return .{ .loaded = profile };
    }

    const PreparedMessage = struct {
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
        existing: bool,
        rejection: ?model_contract.Result = null,
    };
    fn existingChildForLookup(self: *Runtime, alloc: Allocator, agent: []const u8) !?[]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        const child = registry.findPersistent(agent) orelse return null;
        return try alloc.dupe(u8, child.id);
    }
    noinline fn prepareMessage(self: *Runtime, alloc: Allocator, request: model_contract.Request, options: ExecuteOptions) !PreparedMessage {
        var result: PreparedMessage = .{ .options = options, .resolved_model = null, .started_with = null, .existing = false };
        var model_override = request.override();
        const existing_child = try self.existingChildForLookup(alloc, request.message.agent);
        result.existing = existing_child != null;
        if (existing_child) |id| {
            if (comptime builtin.is_test) if (test_after_existing_lookup) |hook| hook(self, id);
        }
        if (model_override.profile) |name| {
            const profile = switch (try loadChildProfile(alloc, self.profile_cache.?.roots, name)) {
                .rejected => |failure| {
                    result.rejection = failure;
                    return result;
                },
                .loaded => |value| value,
            };
            if (existing_child == null) {
                if (!std.mem.eql(u8, profile.name, profiles.main_name)) result.started_with = started_with_mod.of(&profile);
                if (model_override.model == null) model_override.model = profile.model;
                if (model_override.effort == null) {
                    if (profile.effort) |effort| result.options.defaults.effort = effort;
                }
            }
        }
        const wants_settings = request.override().model != null or request.override().effort != null;
        var same_catalog = true;
        if (existing_child) |id| if (wants_settings) {
            var current = try managed_owner.readChildPreferences(&self.managed, id);
            defer current.deinit(self.managed.alloc);
            same_catalog = std.meta.eql(current.provider, result.options.defaults.provider);
        };
        result.resolved_model = switch (try resolveOverrideModel(alloc, model_override, result.options, same_catalog, result.existing)) {
            .rejected => |failure| {
                result.rejection = failure;
                return result;
            },
            .accepted => |model| model,
        };
        if (request.override().model == null) {
            if (model_override.model) |raw| result.options.defaults = withChosenModel(result.options.defaults, result.resolved_model orelse raw);
        }
        return result;
    }
    noinline fn planMessageSettings(
        self: *Runtime,
        alloc: Allocator,
        prepared: PreparedMessage,
        request: *const model_contract.Request,
        child_id: []const u8,
    ) !?SettingsPlan {
        if (request.override().model == null and request.override().effort == null) return null;
        var copied: child_state.ActiveWork.WorkSettings = .{};
        defer copied.deinit(self.managed.alloc);
        load: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(self.managed.alloc);
            defer registry.deinit(self.managed.alloc);
            const child = registry.findById(child_id) orelse break :load;
            const work = child.active orelse break :load;
            copied = try work.cloneWorkSettings(self.managed.alloc);
        }
        const plan = try self.planExistingSettingsLocked(alloc, child_id, prepared.options, request.override(), prepared.resolved_model, copied.carried, copied.settings);
        return plan;
    }
    noinline fn planExistingSettingsLocked(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        options: ExecuteOptions,
        override: model_contract.Override,
        resolved_model: ?[]const u8,
        carried_settings: ?*const child_state.ChildSettings,
        active_settings: ?*const child_state.ChildSettings,
    ) !SettingsPlan {
        var joined = try self.managed.peekJoinedSettings(self.managed.alloc, child_id);
        defer if (joined) |*value| value.deinit(self.managed.alloc);
        var final_prefs = try managed_owner.readChildPreferences(&self.managed, child_id);
        defer final_prefs.deinit(self.managed.alloc);
        const choices = try self.children.parent.store.childChoices(child_id);
        const same_catalog = std.meta.eql(final_prefs.provider, options.defaults.provider);
        for ([_]?*const child_state.ChildSettings{ carried_settings, active_settings, if (joined) |*value| value else null }) |source| {
            if (source) |value| _ = try value.apply(self.managed.alloc, &final_prefs, choices);
        }
        for (self.pending.items) |item| {
            if (!std.mem.eql(u8, item.child_id, child_id)) continue;
            if (item.work.settings) |value| _ = try value.apply(self.managed.alloc, &final_prefs, choices);
        }
        var planned = child_state.ChildSettings{};
        if (override.model != null and !choices.model_by_person) planned.model = try alloc.dupe(u8, resolved_model orelse override.model.?);
        if (override.effort != null and !choices.effort_by_person) planned.effort = override.effort;
        if (!planned.isEmpty()) _ = try planned.apply(self.managed.alloc, &final_prefs, choices);
        return .{
            .work = if (planned.isEmpty()) null else planned,
            .reply = .{
                .model = try alloc.dupe(u8, final_prefs.model),
                .effort = clampMessageEffort(alloc, options, same_catalog, final_prefs.model, final_prefs.effort),
                .kept_model = override.model != null and choices.model_by_person,
                .kept_effort = override.effort != null and choices.effort_by_person,
            },
        };
    }

    const OverrideModelResolution = union(enum) {
        /// Resolved canonical catalog ID, or null to keep the raw override.
        accepted: ?[]const u8,
        rejected: model_contract.Result,
    };

    /// Resolves a creation-time model override against the model catalog before
    /// any child session exists, so an unknown or ambiguous name fails fast
    /// with actionable guidance instead of failing in the child after a model
    /// request. The surface's resolver answers `no_catalog` when the active
    /// provider's catalog is not authoritative (`Bundle.Capabilities`) or not
    /// ready; the raw override then passes through and the provider decides.
    fn resolveOverrideModel(
        alloc: Allocator,
        override: model_contract.Override,
        options: ExecuteOptions,
        check_catalog: bool,
        existing_child: bool,
    ) !OverrideModelResolution {
        const raw_model = override.model orelse return .{ .accepted = null };
        if (!check_catalog) {
            debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=other_provider", .{raw_model});
            return .{ .accepted = raw_model };
        }
        const resolver = options.model_override_resolver orelse {
            debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=no_resolver", .{raw_model});
            return .{ .accepted = null };
        };
        switch (try resolver.resolve(alloc, raw_model)) {
            .no_catalog => {
                debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=no_catalog", .{raw_model});
                return .{ .accepted = null };
            },
            .matched => |id| {
                if (!std.mem.eql(u8, id, raw_model)) {
                    debug_trace.logf(
                        "subagent",
                        "model override resolved raw={s} resolved={s}",
                        .{ raw_model, id },
                    );
                }
                return .{ .accepted = id };
            },
            .ambiguous => |candidates| {
                debug_trace.logf(
                    "subagent",
                    "model override rejected raw={s} code=ambiguous_model candidates={d}",
                    .{ raw_model, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "ambiguous_model",
                    .result = try modelOverrideFailureMessage(alloc, .ambiguous, raw_model, candidates, existing_child),
                } };
            },
            .unknown => |candidates| {
                debug_trace.logf(
                    "subagent",
                    "model override rejected raw={s} code=unknown_model candidates={d}",
                    .{ raw_model, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "unknown_model",
                    .result = try modelOverrideFailureMessage(alloc, .unknown, raw_model, candidates, existing_child),
                } };
            },
        }
    }

    fn managedOwnerValue(self: *Runtime) managed_owner.Owner {
        return .{
            .alloc = self.alloc,
            .children = self.children,
            .state_store = self.childStateStore(),
            .services = .{
                .context = self,
                .bind_fn = if (self.child_runner.bind_fn != null) bindChild else null,
                .capture_fn = captureAdmission,
                .run_fn = runChild,
            },
            .authority_resolver = &self.authority_resolver,
            .approvals = &self.approvals,
            .approval_note = .{ .context = self, .note_fn = noteApprovalHook },
        };
    }

    fn childStateStore(self: *Runtime) child_state.Store {
        return .{ .children = self.children, .parent_id = self.root_id };
    }

    const ManagedAdmission = union(enum) {
        /// `created` when this admission made the child, and `user_closed`
        /// when it took the name of one the user closed.
        ready: struct { child_id: []u8, created: bool = false, user_closed: bool = false, reply: ?SettingsReply = null },
        feedback: struct { child_id: []u8, work_id: []u8 },
        completed: struct {
            child_id: []u8,
            observation: managed_owner.Observation,
        },
        rejected: struct {
            child_id: ?[]u8 = null,
            refusal: refusal.Refusal,
        },
        lookup_again,
        /// The work was saved and its slot could not start. `ended` is
        /// whether the registry now records the work as failed, which leaves
        /// the child idle.
        start_failed: struct { child_id: []u8, cause: []const u8, ended: bool },

        fn deinit(self: *ManagedAdmission, alloc: Allocator) void {
            switch (self.*) {
                .lookup_again => {},
                .ready => |ready| alloc.free(ready.child_id),
                .start_failed => |failed| alloc.free(failed.child_id),
                .feedback => |value| {
                    alloc.free(value.child_id);
                    alloc.free(value.work_id);
                },
                .completed => |completed| alloc.free(completed.child_id),
                .rejected => |failure| if (failure.child_id) |child_id| {
                    alloc.free(child_id);
                },
            }
            self.* = undefined;
        }
    };

    /// Marks `child_id` busy and starts the slot for the work the registry
    /// holds. Null when it started, else why not, with nothing left marked
    /// busy.
    fn startSavedWorkLocked(self: *Runtime, child_id: []const u8, work_id: []const u8) ?anyerror {
        self.markBusyLocked(child_id) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=busy", .{ child_id, work_id, @errorName(err) });
            return err;
        };
        // Where the app hosts the turn, the work carries the call's one message
        // until that turn begins. Elsewhere the turn takes its own message when
        // it starts, as `tests/tla/subagent/StopMessage.tla` models the first send.
        _ = self.managed.start(child_id, if (self.managed.hostsTurns()) 1 else 0) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=spawn", .{ child_id, work_id, @errorName(err) });
            self.clearBusyLocked(child_id);
            return err;
        };
        return null;
    }

    fn admitAndStartManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
        lookup_had_existing: bool,
    ) !ManagedAdmission {
        // A running registry entry must not be exposed before its Slot exists.
        // Release the registry lock before taking the managed-owner lock.
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        var admitted = try self.admitManagedWork(alloc, request, operation_id, options, resolved_model, started_with, lookup_had_existing);
        errdefer admitted.deinit(alloc);
        if (admitted == .ready) {
            const child_id = admitted.ready.child_id;
            if (self.startSavedWorkLocked(child_id, operation_id)) |err| {
                // The registry holds the work and no slot runs it. End it,
                // so the child is idle and takes the next message, and let
                // the call say so. The call carries the failure, so no
                // report is owed on top of it.
                const ended = if (self.managed.endUnstarted(child_id, operation_id, err, false, 1)) |end| done: {
                    end.deinit(self.alloc);
                    break :done true;
                } else false;
                debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} work_id={s} error={s} ended={}", .{ child_id, operation_id, @errorName(err), ended });
                admitted = .{ .start_failed = .{ .child_id = child_id, .cause = startCauseText(@errorName(err)), .ended = ended } };
                return admitted;
            }
            if (admitted.ready.created) {
                debug_trace.eventf("mailbox", "launch", .{}, "child={s} work_id={s}", .{ child_id, operation_id });
                if (request.agentName()) |name| admitted.ready.user_closed = self.forgetUserClosedLocked(name);
            } else debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=next_turn", .{ child_id, operation_id });
        }
        return admitted;
    }

    /// The report rule of the subagent named `agent`, which a message's answer
    /// names, so it never promises a report the rule does not send. The
    /// default when the registry can't be read or no such subagent is open.
    fn reportRuleOf(self: *Runtime, agent: []const u8) reports.Rule {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        var registry = self.managed.state_store.load(scratch.allocator()) catch return .final;
        const child = registry.findPersistent(agent) orelse return .final;
        return child.report_rule;
    }

    /// Whether fx waits to restart for an upgrade. A wasm host never restarts
    /// itself.
    fn restartWaits(self: *const Runtime) bool {
        const ask = self.child_runner.restart_waits_fn orelse return false;
        return ask(self.child_runner.context);
    }

    fn admitManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
        lookup_had_existing: bool,
    ) !ManagedAdmission {
        const fingerprint = model_contract.requestFingerprint(request);
        const defaults = effectiveDefaults(options.defaults, request.override(), resolved_model);
        debug_trace.logf(
            "subagent",
            "admission requested operation={s} action={s} agent={s} override={s}",
            .{
                operation_id,
                @tagName(request.action()),
                request.agentName() orelse "none",
                if (request.override().present()) "yes" else "no",
            },
        );
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        if (registry.findByOperation(operation_id)) |existing| {
            const observed = child_state.Registry.operationFingerprint(
                existing.*,
                operation_id,
            ) orelse return managedAdmissionRejected(
                alloc,
                existing.id,
                .operation_conflict,
            );
            if (!std.mem.eql(u8, &observed, &fingerprint)) {
                debug_trace.logf(
                    "subagent",
                    "admission rejected operation={s} child_id={s} code=operation_conflict",
                    .{ operation_id, existing.id },
                );
                return managedAdmissionRejected(
                    alloc,
                    existing.id,
                    .operation_conflict,
                );
            }
            try self.ensureManagedChildSeed(existing.id, defaults, true);
            if (existing.last_work_id) |work_id| {
                if (std.mem.eql(u8, work_id, operation_id)) return .{ .completed = .{
                    .child_id = try alloc.dupe(u8, existing.id),
                    .observation = .{
                        .phase = existing.phase,
                        .outcome = existing.last_outcome,
                        .failure = existing.last_failure,
                    },
                } };
            }
            return managedAdmissionReady(alloc, existing.id, false, null);
        }

        var active = try makeManagedWork(
            alloc,
            operation_id,
            fingerprint,
            request,
            options,
        );
        defer active.deinit(alloc);
        switch (request) {
            .wait, .status, .stop, .close, .approve, .deny => unreachable,
            .message => |message| {
                // While fx waits to restart, no subagent takes a message: a
                // new or unopened one would open a worker no one asked to
                // stop, and a waiting message or a new work would not start
                // before fx exits, with nothing to carry it across.
                if (self.restartWaits()) {
                    const existing = if (registry.findPersistent(message.agent)) |child| child.id else null;
                    debug_trace.logf(
                        "subagent",
                        "admission rejected operation={s} child_id={s} agent={s} code=child_restarting reason=upgrade_restart",
                        .{ operation_id, existing orelse "", message.agent },
                    );
                    return managedAdmissionRejected(alloc, existing, .child_restarting);
                }
                if (registry.findPersistent(message.agent)) |child| {
                    // Closing, it takes nothing; once gone, the name starts a new one.
                    if (self.closingIndexLocked(child.id) != null) return managedAdmissionRejected(alloc, child.id, .child_closing);
                    const override = request.override();
                    if (!self.overrideProfileMatchesChild(child.*, override)) {
                        debug_trace.logf(
                            "subagent",
                            "admission rejected operation={s} child_id={s} agent={s} code=override_after_create",
                            .{ operation_id, child.id, message.agent },
                        );
                        return managedAdmissionRejected(
                            alloc,
                            child.id,
                            .override_after_create,
                        );
                    }
                    // A child whose slot still runs works between turns too:
                    // the message joins or waits, never starts a second run.
                    const phase: child_state.Phase = if (self.isBusyLocked(child.id)) .running else child.phase;
                    const plan = model_contract.plan(request, .{ .kind = .persistent, .phase = phase });
                    switch (plan) {
                        // The rule the message names changes only once the
                        // child takes the message (`Owner.steer`, and the
                        // waiting queue in `executeManaged`), so a refused
                        // one changes nothing
                        // (`tests/tla/subagent/SteerQueue.tla`
                        // RefusalChangesNothing).
                        .steer_persistent => {
                            const id = try alloc.dupe(u8, child.id);
                            errdefer alloc.free(id);
                            // Between works there is no turn to join, so the
                            // message waits for the next one.
                            const work_id = if (child.active) |active_work| active_work.id else "";
                            return .{ .feedback = .{ .child_id = id, .work_id = try alloc.dupe(u8, work_id) } };
                        },
                        .reject => |code| return managedAdmissionRejected(alloc, child.id, refusal.fromReject(code)),
                        .continue_persistent => {},
                        .create_persistent => unreachable,
                    }
                    var reply: ?SettingsReply = null;
                    if (comptime !host_target.is_wasm) {
                        if (request.override().model != null or request.override().effort != null) {
                            const carried: ?*const child_state.ChildSettings = if (child.active) |work| work.carried else null;
                            const active_settings: ?*const child_state.ChildSettings = if (child.active) |work| work.settings else null;
                            const settings_plan = try self.planExistingSettingsLocked(alloc, child.id, options, request.override(), resolved_model, carried, active_settings);
                            if (settings_plan.work) |settings| try setActiveWorkSettings(alloc, &active, settings);
                            reply = settings_plan.reply;
                        }
                        try adoptJoinedSettings(self, alloc, child.id, &active);
                    }
                    // The new work's spawn line writes the rule.
                    if (message.report) |rule| try registry.setReportRule(child.id, rule);
                    const started = try registry.startPersistentWork(
                        alloc,
                        message.agent,
                        message.instructions,
                        active,
                    );
                    // Nothing after the save may fail: a saved work with no
                    // slot is a child marked running that takes no message.
                    // A child lost before its first turn has no log to
                    // resume, so its next work starts it fresh (D33).
                    try self.ensureManagedChildSeed(started.id, defaults, true);
                    var ready = try managedAdmissionReady(alloc, started.id, false, reply);
                    errdefer ready.deinit(alloc);
                    try self.managed.state_store.save(alloc, registry);
                    if (comptime !host_target.is_wasm) self.managed.forgetJoinedSettings(child.id);
                    return ready;
                }
                if (lookup_had_existing) return .lookup_again;
                const child_id = try session_store.generateSessionId(alloc);
                defer alloc.free(child_id);
                registry.appendPersistent(
                    alloc,
                    child_id,
                    message.agent,
                    message.instructions orelse "",
                    active,
                ) catch |err| switch (err) {
                    error.CapacityExceeded => {
                        debug_trace.logf("subagent", "create refused agent={s}: open subagents at the limit", .{message.agent});
                        return managedAdmissionRejected(alloc, null, .{ .host_failure = .subagent_limit });
                    },
                    else => return err,
                };
                // Without one named it runs in fx's own main, which sets
                // nothing, so it has what its parent has.
                try registry.setProfile(alloc, child_id, request.override().profile orelse profiles.main_name);
                if (started_with) |started| if (request.override().profile) |name| try recordStartedWith(alloc, &registry, child_id, name, started);
                // What it is for, in its parent's list of subagents.
                if (try child_state.purposeOf(alloc, message.instructions, message.message)) |purpose| {
                    defer alloc.free(purpose);
                    try registry.setPurpose(alloc, child_id, purpose);
                }
                if (message.report) |rule| try registry.setReportRule(child_id, rule);
                // The save is the last step that can fail (see above).
                try self.ensureManagedChildSeed(child_id, defaults, false);
                debug_trace.logf(
                    "subagent",
                    "child session reserved child_id={s} work_id={s} provider={s} model={s} effort={s} fast_mode={} ultrafast_mode={}",
                    .{ child_id, active.id, @tagName(defaults.provider), defaults.model, defaults.effort.label(), defaults.fast_mode, defaults.ultrafast_mode },
                );
                var ready = try managedAdmissionReady(
                    alloc,
                    registry.children[registry.children.len - 1].id,
                    true,
                    null,
                );
                errdefer ready.deinit(alloc);
                try self.managed.state_store.save(alloc, registry);
                return ready;
            },
        }
    }

    /// Saves what the profile a new child started in set with the child, unless
    /// it would not fit in a spawn line's data. Then the child saves none, reads
    /// its profile by name as a child from before this did, and a trace line
    /// names the child, the profile, and the size.
    fn recordStartedWith(alloc: Allocator, registry: *child_state.Registry, child_id: []const u8, profile_name: []const u8, started: started_with_mod.StartedWith) !void {
        const encoded = try started_with_mod.encode(alloc, started);
        defer alloc.free(encoded);
        if (!started_with_mod.fits(encoded)) {
            debug_trace.logf("subagent", "saved profile skipped child={s} profile={s} bytes={d} limit={d}; its profile is read by name", .{ child_id, profile_name, encoded.len, started_with_mod.max_bytes });
            return;
        }
        try registry.setStartedWith(alloc, child_id, started);
    }

    fn ensureManagedChildSeed(
        self: *Runtime,
        child_id: []const u8,
        defaults: Defaults,
        keep_existing: bool,
    ) !void {
        // A child reaches the disk with its first turn, under the id its
        // spawn line names (D34); until then only its settings wait here.
        try self.children.setSeed(child_id, .{
            .preferences = .{
                .provider = defaults.provider,
                .model = @constCast(defaults.model),
                .effort = defaults.effort,
                .fast_mode = defaults.fast_mode,
                .ultrafast_mode = defaults.ultrafast_mode,
            },
            .language = defaults.conversation_language,
        }, keep_existing);
    }

    fn managedResultText(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
    ) !?[]u8 {
        const history = self.children.parent.store.childHistory(alloc, child_id) catch return null;
        defer types.freeHistoryTurnSlice(alloc, history);
        const text = assistantTextForWork(history, work_id) orelse return null;
        return @as(?[]u8, try alloc.dupe(u8, text));
    }

    fn overrideProfileMatchesChild(
        self: *Runtime,
        child: child_state.Child,
        override: model_contract.Override,
    ) bool {
        _ = self;
        if (override.profile) |requested_profile| {
            const current_profile = child.profile orelse profiles.main_name;
            if (!std.mem.eql(u8, requested_profile, current_profile)) return false;
        }
        return true;
    }

    fn encodeManaged(
        self: *Runtime,
        alloc: Allocator,
        result: model_contract.Result,
    ) !ManagedExecutionResult {
        _ = self;
        return .{
            .success = result.ok,
            .pending = result.pending,
            .body = try model_contract.encodeResultAlloc(alloc, result),
        };
    }

    /// A refusal as the result the model reads: its code and what to try
    /// next (`refusal.zig`).
    fn refuse(self: *Runtime, alloc: Allocator, why: refusal.Refusal) !ManagedExecutionResult {
        _ = self;
        return .{ .success = false, .body = try why.body(alloc) };
    }
};

fn writeChildActivity(writer: *std.Io.Writer, entries: anytype, child_id: []const u8, showed_call: bool, now_ms: i64) Allocator.Error!void {
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.child_id, child_id)) continue;
        const act = entry.activity orelse return;
        var printed_step = false;
        if (!showed_call) if (act.phase) |phase| switch (phase) {
            .thinking => {
                writer.writeAll(", thinking for ") catch return error.OutOfMemory;
                activity_status.writeElapsed(writer, @intCast(act.phaseMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
            },
            .generating => {
                writer.writeAll(", responding for ") catch return error.OutOfMemory;
                activity_status.writeElapsed(writer, @intCast(act.phaseMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
            },
            .waiting_for_subagent => {
                writer.writeAll(", waiting for subagent for ") catch return error.OutOfMemory;
                activity_status.writeElapsed(writer, @intCast(act.phaseMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
            },
            .working, .running => if (act.step_count > 0) {
                writer.print(", step {d} for ", .{act.step_count}) catch return error.OutOfMemory;
                activity_status.writeElapsed(writer, @intCast(act.stepMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
                printed_step = true;
            },
        };
        if (act.step_count > 0 and !printed_step) writer.print(", step {d}", .{act.step_count}) catch return error.OutOfMemory;
        if (act.tool_count > 0) writer.print(", {d} tool call{s}", .{ act.tool_count, if (act.tool_count == 1) "" else "s" }) catch return error.OutOfMemory;
        return;
    }
}

fn operationIdAlloc(
    alloc: Allocator,
    invocation_id: []const u8,
    epoch: u64,
) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(invocation_id, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return alloc.print("fxop:2:m:{d}:{s}", .{ epoch, &hex });
}

test "internal operation identity is deterministic and invocation-bound" {
    const alloc = std.testing.allocator;
    const first = try operationIdAlloc(alloc, "call-1", 41);
    defer alloc.free(first);
    const replay = try operationIdAlloc(alloc, "call-1", 41);
    defer alloc.free(replay);
    const changed = try operationIdAlloc(alloc, "call-2", 41);
    defer alloc.free(changed);
    try std.testing.expectEqualStrings(first, replay);
    try std.testing.expect(!std.mem.eql(u8, first, changed));
    try std.testing.expect(std.mem.startsWith(u8, first, "fxop:2:m:41:"));
}

test "creation defaults keep parent values unless the request overrides them" {
    const parent = Defaults{
        .provider = .gateway,
        .model = "parent-model",
        .effort = .auto,
        .conversation_language = session.ConversationLanguage.default(),
    };
    const inherited = effectiveDefaults(parent, .{}, null);
    try std.testing.expectEqualStrings("parent-model", inherited.model);
    try std.testing.expect(inherited.effort.isDefault());
    const overridden = effectiveDefaults(parent, .{
        .model = "gpt-5.6-sol-fast",
        .effort = types.ReasoningEffort.parse("medium"),
    }, null);
    try std.testing.expectEqualStrings("gpt-5.6-sol-fast", overridden.model);
    try std.testing.expectEqualStrings("medium", overridden.effort.label());
    try std.testing.expectEqual(parent.provider, overridden.provider);
    // Model-only and effort-only overrides leave the other value inherited.
    const model_only = effectiveDefaults(parent, .{ .model = "other-model" }, null);
    try std.testing.expectEqualStrings("other-model", model_only.model);
    try std.testing.expect(model_only.effort.isDefault());
    // A catalog-resolved model wins over the raw override text.
    const resolved = effectiveDefaults(parent, .{ .model = "terra-fast" }, "openai/gpt-5.6-terra-fast");
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", resolved.model);
    // Without an override there is nothing to resolve.
    const no_override = effectiveDefaults(parent, .{}, "openai/gpt-5.6-terra-fast");
    try std.testing.expectEqualStrings("parent-model", no_override.model);
}

test "model override to a different model drops inherited fast and ultrafast speeds" {
    const parent_ultra = Defaults{
        .provider = .gateway,
        .model = "openai/gpt-6.2-sol",
        .effort = .auto,
        .ultrafast_mode = true,
        .conversation_language = session.ConversationLanguage.default(),
    };
    const inherited = effectiveDefaults(parent_ultra, .{}, null);
    try std.testing.expect(inherited.ultrafast_mode);

    const same_resolved = effectiveDefaults(parent_ultra, .{ .model = "gpt-6.2-sol" }, "openai/gpt-6.2-sol");
    try std.testing.expectEqualStrings("openai/gpt-6.2-sol", same_resolved.model);
    try std.testing.expect(same_resolved.ultrafast_mode);

    const different_off_route = effectiveDefaults(parent_ultra, .{ .model = "deepseek/deepseek-v4.1-flash" }, null);
    try std.testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", different_off_route.model);
    try std.testing.expect(!different_off_route.ultrafast_mode);
    try std.testing.expect(!different_off_route.fast_mode);

    const different_openai = effectiveDefaults(parent_ultra, .{ .model = "mini" }, "openai/gpt-5-mini");
    try std.testing.expectEqualStrings("openai/gpt-5-mini", different_openai.model);
    try std.testing.expect(!different_openai.ultrafast_mode);
    try std.testing.expect(!different_openai.fast_mode);

    const parent_fast = Defaults{
        .provider = .gateway,
        .model = "openai/gpt-6.2-sol",
        .effort = .auto,
        .fast_mode = true,
        .conversation_language = session.ConversationLanguage.default(),
    };
    try std.testing.expect(effectiveDefaults(parent_fast, .{}, null).fast_mode);
    try std.testing.expect(effectiveDefaults(parent_fast, .{ .model = "gpt-6.2-sol" }, "openai/gpt-6.2-sol").fast_mode);
    try std.testing.expect(!effectiveDefaults(parent_fast, .{ .model = "openai/gpt-5-mini" }, null).fast_mode);
}

/// Why a held fixture run ended without its release or its cancel.
const HoldError = error{
    OutOfMemory,
    /// Neither the release nor the cancel came within `test_hold_limit`.
    Timeout,
    /// The release was set, and the wait still ran out: `FixtureRelease.set`
    /// did not wake the run.
    ReleaseDidNotWake,
    /// An earlier held run's release did not wake it, so this one fails at once.
    ReleaseBroken,
};

/// A held fixture run that saw neither its release nor its cancel fails its
/// turn, and says which state it was in.
fn heldRunFailed(err: HoldError) error{ProviderFailed} {
    const state = switch (err) {
        error.OutOfMemory => "out of memory",
        error.Timeout => "neither the release nor the cancel came in time",
        error.ReleaseDidNotWake => "the release was set but did not wake the run, so the fixture's release is broken; every later held run fails at once",
        error.ReleaseBroken => "it failed at once, because an earlier held run's release did not wake it (see the first failure)",
    };
    std.debug.print("MailboxFixture: a held run ended without its release or its cancel: {s}\n", .{state});
    return error.ProviderFailed;
}

/// Set once a held run's release was set and did not wake it. That is a bug
/// in the fixture, not in one test, so it holds for every test in this
/// binary: each later hold fails at once, and a broken release costs the run
/// one wait, not one per held run.
var release_wake_missed: std.atomic.Value(bool) = .init(false);

/// Says that a release did not wake `held` held runs.
fn reportReleaseBroken(held: usize) void {
    std.debug.print("MailboxFixture: the release did not wake {d} held run(s), so the fixture's release is broken; every later held run fails at once\n", .{held});
}

/// Holds a slot thread at a test control until the test sets `go`, for at
/// most `test_hold_limit`, and names `hold` when the test did not.
/// Once a release is known broken it does not hold: each held run fails at
/// once, so the slot can reach the control before the test sends what it
/// meant to send into the gap, and the test would wait on the slot while the
/// slot waits on the test.
fn holdForTest(go: *std.Io.Event, hold: []const u8) void {
    if (release_wake_missed.load(.seq_cst)) return;
    go.waitTimeout(io_mod.getIo(), test_hold_limit) catch {
        std.debug.print("{s}: the test did not let the held slot go in time\n", .{hold});
    };
}

/// `MailboxFixture.release`: an event with `std.Io.Event`'s calls, which a
/// held run waits on together with its cancel. The host's cancel reaches a
/// run through its worker (`stopTurn`, then `WorkerRuntime.requestCancel`
/// broadcasts `worker_cond`), so `set` wakes the workers of the runs that
/// hold as well.
const FixtureRelease = struct {
    event: std.Io.Event = .unset,
    mutex: std.Io.Mutex = .init,
    /// The workers of the runs waiting in `awaitOrCancel`.
    holding: std.ArrayList(*worker_runtime.WorkerRuntime) = .empty,
    /// Signaled as each run leaves `holding`.
    left: std.Io.Condition = .init,

    fn deinit(self: *FixtureRelease) void {
        self.holding.deinit(std.testing.allocator);
    }

    fn set(self: *FixtureRelease, io: std.Io) void {
        self.event.set(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Under the worker's lock, so a run between its check and its wait
        // still gets the wake.
        for (self.holding.items) |worker| {
            worker.worker_mutex.lockUncancelable(io);
            defer worker.worker_mutex.unlock(io);
            worker.worker_cond.broadcast(io);
        }
        // Each woken run leaves at once, so one that stays did not get the
        // wake: the release is broken, and the test's next wait would only
        // say that its host did not go quiet.
        const deadline = test_wait_limit.toDeadline(io);
        while (self.holding.items.len > 0) {
            self.left.waitTimeout(io, &self.mutex, deadline) catch {
                if (!release_wake_missed.swap(true, .seq_cst)) reportReleaseBroken(self.holding.items.len);
                return;
            };
        }
    }

    fn reset(self: *FixtureRelease) void {
        self.event.reset();
    }

    fn waitTimeout(self: *FixtureRelease, io: std.Io, timeout: std.Io.Timeout) !void {
        return self.event.waitTimeout(io, timeout);
    }

    /// Blocks a run on `worker` until `set` or until `cancel` is set, for at
    /// most `test_hold_limit`.
    fn awaitOrCancel(self: *FixtureRelease, worker: *worker_runtime.WorkerRuntime, cancel: *const std.atomic.Value(bool)) HoldError!void {
        if (release_wake_missed.load(.seq_cst)) return error.ReleaseBroken;
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.holding.append(std.testing.allocator, worker);
        }
        defer {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (self.holding.items, 0..) |held, index| if (held == worker) {
                _ = self.holding.swapRemove(index);
                break;
            };
            self.left.broadcast(io);
        }
        const deadline = test_hold_limit.toDeadline(io);
        worker.worker_mutex.lockUncancelable(io);
        defer worker.worker_mutex.unlock(io);
        while (!self.event.isSet() and !cancel.load(.seq_cst)) {
            worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {
                if (!self.event.isSet()) return error.Timeout;
                release_wake_missed.store(true, .seq_cst);
                return error.ReleaseDidNotWake;
            };
        }
    }
};

/// A host whose children run until released, and whose reports and
/// messages are recorded, for the mailbox tests below.
const MailboxFixture = struct {
    /// While set, a run waits for `release` or its cancel.
    hold: bool = false,
    /// While set, a run's turn takes steering, as a model turn's does, so
    /// a message can join it.
    steerable: bool = false,
    /// With `steerable`, a released run reads the messages that joined its
    /// turn before it ends, as a model turn's next step does, so none of
    /// them waits for a next work.
    reads_steering: bool = false,
    /// While set, the first run fails once released.
    fail_first: bool = false,
    /// While set, a hosted run's turn begins and the child's worker then
    /// refuses its message, as the app's does once fx waits to restart for
    /// an upgrade (`startPost`, `src/core/app/app_agents_runtime.zig`).
    refuses_for_restart: bool = false,
    /// With `refuses_for_restart`, the refusal reaches the slot only once the
    /// quit's teardown has set its cancel and cancelled the turn on the
    /// child's worker, as when fx's quit begins after the main loop refused
    /// the run and before its slot thread saw it. `refusing` is set when a
    /// run starts to wait so, and `refused_after_cancel` once the refusal
    /// went back with the cancel set.
    refuses_once_cancelled: bool = false,
    refusing: std.Io.Event = .unset,
    refused_after_cancel: std.atomic.Value(bool) = .init(false),
    /// While set, a hosted run's start fails after its turn took the work's
    /// messages, for a cause other than fx's restart, as the app's does when
    /// the child's session does not attach (`startPost`,
    /// `src/core/app/app_agents_runtime.zig`). `start_failing` is set once a
    /// run fails so. The failure reaches the slot only when the test nudges
    /// the child's worker, or when the quit's teardown cancels the turn on it.
    start_fails: bool = false,
    start_failing: std.Io.Event = .unset,
    /// While set, a cancelled run stays in its turn until `release`, so a
    /// stop meets a turn that is still winding down. It waits at most 10 s: a
    /// run that was never released fails and sets `linger_timed_out`, which the
    /// tests that use `linger` check.
    linger: bool = false,
    linger_timed_out: std.atomic.Value(bool) = .init(false),
    /// While set, each run saves an empty reply.
    empty_reply: bool = false,
    /// While set, the sink takes no report, as when its owner is gone.
    refuse_reports: bool = false,
    /// What each run waits on the user for, through its worker, before it
    /// goes on: a permission request or a question, as a child's tool call
    /// does in the app, or a request to its parent through the turn's own
    /// prompter, as a child's tool call does in fx ask and ACP.
    asks: enum { nothing, permission, question, parent_approval } = .nothing,
    /// Set once a `parent_approval` request is answered.
    approval_answered: std.Io.Event = .unset,
    /// Whether the run's cancel was set when its `parent_approval` request was
    /// answered: the agent loop saves a call answered after its turn's cancel
    /// as cancelled (`src/core/agent/runtime/orchestrator.zig`).
    approval_answered_cancelled: std.atomic.Value(bool) = .init(false),
    /// The worker of the child agent that runs each turn, as the app's does:
    /// set, the runs are hosted (`bind`), and a hosted run saves nothing.
    hosted: ?*worker_runtime.WorkerRuntime = null,
    /// The app's restart phase, which `restartWaits` reads as the app's
    /// does: its ask keeps messages out. A test points the hosted child's
    /// worker at it too, as the app points every agent's.
    restart_phase: ?*worker_runtime.RestartPhase = null,
    /// While set, the next `restartWaits` answers from `restart_phase` and
    /// then asks it, as a Ctrl+G that lands just after the host's admission
    /// check does, and wakes the hosted child's worker to read it, as the
    /// app wakes every agent's (`requestYields`).
    yield_after_next_ask: std.atomic.Value(bool) = .init(false),
    /// While set, a hosted run fails to bind to its agent (`bind`), so its work
    /// ends before its worker attaches.
    bind_fails: std.atomic.Value(bool) = .init(false),
    /// While set, a hosted run's bind returns `error.Cancelled` when its cancel
    /// is already set, as the app's does, before it looks at `bind_fails`.
    bind_honors_cancel: bool = false,
    release: FixtureRelease = .{},
    /// How many runs started; `waitForRuns` waits on `runs_changed`.
    runs: std.atomic.Value(usize) = .init(0),
    runs_mutex: std.Io.Mutex = .init,
    runs_changed: std.Io.Condition = .init,
    /// How many runs began with their cancel flag already set: a work that
    /// was stopped before it started.
    cancelled_at_start: std.atomic.Value(usize) = .init(0),
    /// How many runs' turns began. A run a stop ended before its turn began
    /// is counted in `runs` and not here.
    begun: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    /// The text each run's turn began on, in order. Owned.
    began_contents: std.ArrayList([]u8) = .empty,
    /// Whether each run's turn began in continue mode (`continues_yielded`).
    began_continues_yielded: std.ArrayList(bool) = .empty,
    /// "agent work_id outcome output" per report, in arrival order. Owned.
    reports: std.ArrayList([]u8) = .empty,
    /// Each report's facts, in the same order.
    ends: std.ArrayList(child_state.EndFacts) = .empty,
    /// Whether each report said its subagent is idle, in the same order.
    idles: std.ArrayList(bool) = .empty,
    /// When set, each report is also posted to this worker, as `fx ask`'s sink does.
    worker: ?*worker_runtime.WorkerRuntime = null,
    /// The admission each run received, in order. Owned.
    admissions: std.ArrayList(AdmissionSeen) = .empty,

    const AdmissionSeen = struct {
        model: []u8,
        provider: model_provider.ProviderId,
        effort: types.ReasoningEffort,
        fast_mode: bool,
        ultrafast_mode: bool,
    };

    fn noteAdmission(self: *MailboxFixture, admission: domain.AdmissionSnapshot) !void {
        const model = try std.testing.allocator.dupe(u8, admission.model);
        errdefer std.testing.allocator.free(model);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.admissions.append(std.testing.allocator, .{
            .model = model,
            .provider = admission.provider,
            .effort = admission.effort,
            .fast_mode = admission.fast_mode,
            .ultrafast_mode = admission.ultrafast_mode,
        });
    }

    fn deinit(self: *MailboxFixture) void {
        for (self.began_contents.items) |content| std.testing.allocator.free(content);
        self.began_contents.deinit(std.testing.allocator);
        self.began_continues_yielded.deinit(std.testing.allocator);
        for (self.reports.items) |line| std.testing.allocator.free(line);
        self.reports.deinit(std.testing.allocator);
        self.ends.deinit(std.testing.allocator);
        self.idles.deinit(std.testing.allocator);
        for (self.admissions.items) |item| std.testing.allocator.free(item.model);
        self.admissions.deinit(std.testing.allocator);
        self.release.deinit();
    }

    /// Counts a started run and wakes `waitForRuns`; returns its number.
    fn noteRun(self: *MailboxFixture) usize {
        const io = io_mod.getIo();
        self.runs_mutex.lockUncancelable(io);
        defer self.runs_mutex.unlock(io);
        const number = self.runs.fetchAdd(1, .seq_cst) + 1;
        self.runs_changed.broadcast(io);
        return number;
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn restartWaits(raw: ?*anyopaque) bool {
        const self: *MailboxFixture = @ptrCast(@alignCast(raw.?));
        const phase = self.restart_phase orelse return false;
        const waits = phase.waits();
        if (self.yield_after_next_ask.swap(false, .seq_cst)) {
            phase.ask();
            if (self.hosted) |hosted| hosted.noteRestartAsked();
        }
        return waits;
    }

    fn bind(raw: ?*anyopaque, turn: *execution.TurnContext, cancel: *std.atomic.Value(bool)) execution.ServiceError!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (self.bind_honors_cancel and cancel.load(.seq_cst)) return error.Cancelled;
        if (self.bind_fails.load(.seq_cst)) return error.ProviderFailed;
        turn.hosted_worker = self.hosted orelse return error.ProviderFailed;
    }

    /// Blocks on the user as `asks` says, until the answer, or until the
    /// turn is cancelled or the worker stops.
    fn ask(self: *MailboxFixture, turn: *execution.TurnContext, content: []const u8, cancel: *std.atomic.Value(bool)) void {
        const alloc = std.testing.allocator;
        const worker = turn.workerRuntime();
        // Only a message that starts with "ask" does.
        if (!std.mem.startsWith(u8, content, "ask")) return;
        switch (self.asks) {
            .nothing => {},
            .parent_approval => {
                var response = turn.permissionPrompter().request(alloc, .{ .label = "Run it?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, null, null) catch return;
                response.deinit();
                self.approval_answered_cancelled.store(cancel.load(.seq_cst), .seq_cst);
                self.approval_answered.set(io_mod.getIo());
            },
            .permission => {
                var response = worker.requestPermissionBlocking(alloc, .{ .label = "Run it?" }) catch return;
                response.deinit();
            },
            .question => {
                const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
                const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};
                const answers = worker.requestQuestionBatchAnswerBlocking(alloc, &entries) catch return;
                for (answers orelse return) |answer| alloc.free(answer);
                alloc.free(answers.?);
            },
        }
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, admission: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.noteAdmission(admission) catch return error.ProviderFailed;
        if (fixture_run_hook) |hook| hook();
        if (cancel.load(.seq_cst)) _ = self.cancelled_at_start.fetchAdd(1, .seq_cst);
        // The app's main loop asks `hostedTurnBegins` as it starts a hosted run
        // (`startPost`, `src/core/app/app_agents_runtime.zig`): a cancel that is
        // already set answers no, so no turn begins.
        if (turn.isHosted() and !turn.hostedTurnBegins()) return error.Cancelled;
        if (self.refuses_for_restart) {
            if (self.refuses_once_cancelled) {
                self.refusing.set(io_mod.getIo());
                // The teardown sets the cancel and then cancels the turn on
                // the child's worker (`Owner.deinit`), which ends this wait.
                _ = turn.workerRuntime().waitForPostOrNudgeTimeout(test_hold_limit);
                self.refused_after_cancel.store(cancel.load(.seq_cst), .seq_cst);
            }
            return error.ReceiverRestarting;
        }
        if (self.start_fails) {
            self.start_failing.set(io_mod.getIo());
            _ = turn.workerRuntime().waitForPostOrNudgeTimeout(test_hold_limit);
            return error.ProviderFailed;
        }
        const worker = turn.workerRuntime();
        // Counted once its turn has begun, so a test that waits for the run
        // can message it. A run that takes no steering is a turn past its
        // last step, as a model turn's final answer is: it processes with
        // steering closed, so a message waits for the next turn.
        const turn_id = self.runs.load(.seq_cst) + 1;
        // The turn is named and taken, as `startPost` tells the slot.
        if (turn.isHosted()) {
            turn.hostedPromptNamed(turn_id);
            turn.hostedTurnTaken();
        }
        const processing = worker.beginDirectProcessing(turn_id);
        defer if (processing) worker.finishProcessing();
        if (processing) {
            _ = self.begun.fetchAdd(1, .seq_cst);
            self.noteBegan(message.content, message.continues_yielded);
        }
        if (processing and !self.steerable) {
            var boundary = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer boundary.deinit();
            _ = worker.takeSteeringBoundaryInto(std.testing.allocator, boundary.allocator(), turn_id, .finalizing) catch return error.ProviderFailed;
        }
        const run_number = self.noteRun();
        self.ask(turn, message.content, cancel);
        if (self.hold) self.release.awaitOrCancel(worker, cancel) catch |err| return heldRunFailed(err);
        if (processing and self.reads_steering and !cancel.load(.seq_cst)) {
            var boundary = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer boundary.deinit();
            _ = worker.takeSteeringBoundaryInto(std.testing.allocator, boundary.allocator(), turn_id, .model) catch return error.ProviderFailed;
        }
        if (self.linger and cancel.load(.seq_cst)) {
            self.release.waitTimeout(io_mod.getIo(), test_hold_limit) catch {
                self.linger_timed_out.store(true, .seq_cst);
                return error.ProviderFailed;
            };
        }
        if (cancel.load(.seq_cst)) return error.Cancelled;
        if (self.fail_first and run_number == 1) return error.ProviderFailed;
        if (turn.isHosted()) return .completed;
        const reply = if (self.empty_reply)
            std.testing.allocator.dupe(u8, "") catch return error.ProviderFailed
        else
            std.testing.allocator.print("DONE {s}", .{message.content}) catch return error.ProviderFailed;
        defer std.testing.allocator.free(reply);
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = if (message.continues_yielded) @constCast("work") else message.content },
            .assistant = reply,
        } }) catch return error.ProviderFailed;
        return .completed;
    }

    fn noteBegan(self: *MailboxFixture, content: []const u8, continues_yielded: bool) void {
        const copy = std.testing.allocator.dupe(u8, content) catch return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.began_contents.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
            return;
        };
        // The two lists must stay the same length for the test's checks.
        self.began_continues_yielded.append(std.testing.allocator, continues_yielded) catch @panic("test fixture out of memory");
    }

    fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        // A `parent_approval` request's note to the parent is not a report.
        const report = switch (delivery) {
            .report => |value| value,
            .message => return,
        };
        if (self.refuse_reports) return error.AgentGone;
        const line = if (report.dropped > 0)
            try std.testing.allocator.print("{s} {s} {s} {s} {s} dropped={d}", .{ report.agent, report.call_id, report.work_id, @tagName(report.outcome), report.output, report.dropped })
        else
            try std.testing.allocator.print("{s} {s} {s} {s} {s}", .{ report.agent, report.call_id, report.work_id, @tagName(report.outcome), report.output });
        errdefer std.testing.allocator.free(line);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.ends.ensureUnusedCapacity(std.testing.allocator, 1);
        try self.idles.ensureUnusedCapacity(std.testing.allocator, 1);
        try self.reports.append(std.testing.allocator, line);
        self.ends.appendAssumeCapacity(report.end);
        self.idles.appendAssumeCapacity(report.idle);
        if (self.worker) |worker| {
            worker.postMail(std.testing.allocator, .{
                .prompt = try std.testing.allocator.dupe(u8, line),
                .images = &.{},
                .model = &.{},
                .api_key = &.{},
                .permission_mode = .ask,
                .history = &.{},
                .grants = &.{},
                .author = .child,
            }) catch return error.AgentGone;
        }
    }

    fn reportCount(self: *MailboxFixture) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.reports.items.len;
    }
};

/// A host whose children run on an agent of their own, as the app's do.
fn hostedMailboxRuntime(alloc: Allocator, fixture: *MailboxFixture, parent: *child_state.TestParent) !*Runtime {
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = fixture, .bind_fn = MailboxFixture.bind, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    runtime.report_sink = .{ .context = fixture, .post_fn = MailboxFixture.post };
    return runtime;
}

fn mailboxRuntime(alloc: Allocator, fixture: *MailboxFixture, parent: *child_state.TestParent) !*Runtime {
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = fixture, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    runtime.report_sink = .{ .context = fixture, .post_fn = MailboxFixture.post };
    return runtime;
}

/// One call of the subagent tool from the root, as its model would make it.
fn callTool(runtime: *Runtime, arena: Allocator, input: model_contract.RequestInput, invocation_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) ![]const u8 {
    return (try callToolResult(runtime, arena, input, invocation_id, worker)).body;
}

fn callToolResult(runtime: *Runtime, arena: Allocator, input: model_contract.RequestInput, invocation_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(std.testing.allocator, input);
    defer request.deinit(std.testing.allocator);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = runtime.root_id,
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .caller_worker = worker,
    });
}

/// What a `wait` that a nudge ended returns: a subagent's turn ended without
/// a report, or fx asked the caller's turn to stop for an upgrade's restart,
/// which the subagents pause for too (`WorkerRuntime.requestYield`). A prompt
/// sent before fx exits puts that restart off and the turn goes on with this
/// result, so it never says the restart is under way (`tests/e2e/tui-resume.test.ts`
/// "upgrade ctrl-g put off by a prompt does not tell the waiting model that fx is restarting").
fn nudgedWaitResult(restarting: bool) []const u8 {
    return if (restarting)
        "An upgrade restart ended this wait early. If fx restarts now, subagents pause and resume after it; if the restart is put off, they keep working. Their reports still arrive either way; wait again to read them."
    else
        "A subagent's turn ended without a report. Call status to see where things stand, or wait again.";
}

test "a wait that the upgrade's restart ends says the reports still arrive" {
    try std.testing.expectEqualStrings(
        "An upgrade restart ended this wait early. If fx restarts now, subagents pause and resume after it; if the restart is put off, they keep working. Their reports still arrive either way; wait again to read them.",
        nudgedWaitResult(true),
    );
    try std.testing.expectEqualStrings(
        "A subagent's turn ended without a report. Call status to see where things stand, or wait again.",
        nudgedWaitResult(false),
    );
}

/// Release test builds turn error tracing off (`build.zig`), so without these
/// prints a failed test says only "failed without output".
fn waitForRuns(fixture: *MailboxFixture, count: usize) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    fixture.runs_mutex.lockUncancelable(io);
    defer fixture.runs_mutex.unlock(io);
    while (fixture.runs.load(.seq_cst) < count) {
        fixture.runs_changed.waitTimeout(io, &fixture.runs_mutex, deadline) catch {
            std.debug.print("waitForRuns: {d} runs did not start in time\n", .{count});
            return error.Timeout;
        };
    }
}

/// How long a test waits for the host or a fixture to reach a state: the
/// limit of such waits here and in `src/main.zig`. The 30 s that
/// `waitForSlotEnd` gives the owner's own wait, and `testing_event.setInTime`'s
/// own 5 s are apart.
pub const test_wait_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

/// How long a fixture thread that a test holds waits to be let go before it
/// fails. Longer than `test_wait_limit`, so a test whose own wait ran out
/// lets its holds go before they run out too.
pub const test_hold_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

/// A thread that a test starts, joined on every way out of the test (R3.9):
/// `defer thread.end()` goes right after `start`. On a way out before the
/// test joined it, such as a failed check, `end` lets the thread go with
/// `release` and joins it, so it never waits for a hold that the check left
/// set, nor outlives what it points to. `join` joins without letting go, as
/// a test that needs the thread's end does; `end` then does nothing.
const TestThread = struct {
    thread: ?std.Thread,
    release: Release,

    /// What lets a held thread go: `run(context)`.
    const Release = struct {
        context: *anyopaque = undefined,
        run: *const fn (*anyopaque) void = noRelease,

        /// For a thread that waits on no hold.
        const none: Release = .{};

        fn noRelease(_: *anyopaque) void {}

        /// Calls `release`, such as a static hold's own.
        fn call(comptime release: fn () void) Release {
            return .{ .run = struct {
                fn run(_: *anyopaque) void {
                    release();
                }
            }.run };
        }

        /// Calls `release(context)`.
        fn with(context: anytype, comptime release: fn (@TypeOf(context)) void) Release {
            return .{ .context = @ptrCast(@constCast(context)), .run = struct {
                fn run(raw: *anyopaque) void {
                    release(@ptrCast(@alignCast(raw)));
                }
            }.run };
        }

        /// Sets `go`, the event a held thread waits on.
        fn event(go: *std.Io.Event) Release {
            return with(go, setEvent);
        }

        fn setEvent(go: *std.Io.Event) void {
            go.set(io_mod.getIo());
        }
    };

    fn start(release: Release, comptime function: anytype, args: anytype) std.Thread.SpawnError!TestThread {
        return .{ .thread = try std.Thread.spawn(.{}, function, args), .release = release };
    }

    fn join(self: *TestThread) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn end(self: *TestThread) void {
        if (self.thread == null) return;
        self.release.run(self.release.context);
        self.join();
    }
};

/// Tests only: a host whose subagent's work waits until the test ends it,
/// for tests outside this file, such as ACP's wake when the tree goes quiet.
/// It holds one work at a time, and waits only through the worker's own
/// waits, so it needs none of the fixtures of this file's tests.
pub const HeldWorksForTest = struct {
    parent: child_state.TestParent,
    arena: std.heap.ArenaAllocator,
    runtime: *Runtime,
    /// With `fail`, a work fails once the test ends it.
    fail: bool,
    mutex: std.Io.Mutex = .init,
    /// Broadcast under `mutex` when a work starts to hold or stops.
    changed: std.Io.Condition = .init,
    /// The worker of the work that holds now, which `release` wakes.
    holding: ?*worker_runtime.WorkerRuntime = null,
    released: bool = false,

    pub fn init(self: *HeldWorksForTest, fail: bool) !void {
        comptime std.debug.assert(@import("builtin").is_test);
        const alloc = std.testing.allocator;
        self.* = .{ .parent = undefined, .arena = .init(alloc), .runtime = undefined, .fail = fail };
        errdefer self.arena.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.runtime = try Runtime.create(alloc, &self.parent.children, .{ .resolve_fn = resolveNothing }, .{ .context = self, .run_fn = run });
        self.runtime.report_sink = .{ .context = self, .post_fn = dropReport };
    }

    pub fn deinit(self: *HeldWorksForTest) void {
        // A held work ends before the host joins it.
        self.release();
        self.runtime.deinit();
        self.arena.deinit();
        self.parent.deinit();
    }

    /// Sends `agent` a work, and waits until it holds.
    pub fn startWork(self: *HeldWorksForTest, agent: []const u8) !void {
        _ = try callTool(self.runtime, self.arena.allocator(), .{ .message = .{ .agent = agent, .message = "work" } }, "call-held", null);
        const io = io_mod.getIo();
        const deadline = test_wait_limit.toDeadline(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.holding == null) try self.changed.waitTimeout(io, &self.mutex, deadline);
    }

    /// Lets the held work end: completed, or failed with `fail`.
    pub fn release(self: *HeldWorksForTest) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.released = true;
        // A nudge sent before the work's wait starts still ends it.
        if (self.holding) |worker| worker.nudgeWaiter();
    }

    fn isReleased(self: *HeldWorksForTest) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.released;
    }

    fn resolveNothing(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn dropReport(_: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {}

    /// Holds until `release` or the work's cancel, which a stop sets and
    /// wakes the worker for, for at most `test_hold_limit`.
    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *HeldWorksForTest = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        const worker = turn.workerRuntime();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.holding = worker;
            self.changed.broadcast(io);
        }
        defer {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.holding = null;
            self.changed.broadcast(io);
        }
        while (!self.isReleased() and !cancel.load(.seq_cst)) {
            _ = worker.waitForPostOrNudgeTimeout(test_hold_limit) orelse return error.ProviderFailed;
        }
        if (cancel.load(.seq_cst)) return error.Cancelled;
        if (self.fail) return error.ProviderFailed;
        turn.commit(turn.active_work_id.?, .{ .assistant = .{ .user = .{ .text = message.content }, .assistant = @constCast("DONE") } }) catch return error.ProviderFailed;
        return .completed;
    }

    /// Stops `agent`'s work, as its parent's stop does.
    pub fn stop(self: *HeldWorksForTest, agent: []const u8) !void {
        _ = try callTool(self.runtime, self.arena.allocator(), .{ .stop = .{ .agent = agent } }, "call-stop", null);
    }
};

test "the host writes one byte to its quiet wake when its last work completes, fails, or is stopped" {
    const End = enum { completes, fails, stopped };
    for ([_]End{ .completes, .fails, .stopped }) |end| {
        // Opened first, so it closes only after `held.deinit` joined every
        // work that could write it, also when a check below fails.
        const wake = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
        defer _ = std.c.close(wake[0]);
        defer _ = std.c.close(wake[1]);
        var held: HeldWorksForTest = undefined;
        try held.init(end == .fails);
        defer held.deinit();
        held.runtime.quiet_wake = wake[1];
        try held.startWork("reviewer");
        // What the start wrote, before the work ran, is not the end's wake.
        var drained: [16]u8 = undefined;
        while (std.c.read(wake[0], &drained, drained.len) > 0) {}
        try std.testing.expect(!held.runtime.quiet());

        switch (end) {
            .completes, .fails => held.release(),
            .stopped => try held.stop("reviewer"),
        }
        try waitUntilQuiet(held.runtime);
        var fds = [_]std.posix.pollfd{.{ .fd = wake[0], .events = std.posix.POLL.IN, .revents = 0 }};
        std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0)) catch |err| {
            std.debug.print("no quiet wake when the work {t}\n", .{end});
            return err;
        };
    }
}

test "waitQuiet waits while a child works and returns once its work ends" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const short: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } };
    try std.testing.expectError(error.Timeout, runtime.waitQuiet(short));
    // Another thread ends the work while this one waits; the end wakes it.
    var releaser = try TestThread.start(.none, FixtureRelease.set, .{ &fixture.release, io_mod.getIo() });
    defer releaser.end();
    try waitUntilQuiet(runtime);
    try std.testing.expect(runtime.quiet());
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
}

test "a message returns at once, and the subagent's report reaches its parent on its own" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const body = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "check" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, body, "Sent to reviewer") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    const line = fixture.reports.items[0];
    // It points back at the call that sent the work.
    try std.testing.expect(std.mem.startsWith(u8, line, "reviewer call-1 "));
    try std.testing.expect(std.mem.find(u8, line, " completed DONE check") != null);
    // The finish line records that the report was owed.
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findPersistent("reviewer").?.last_report_owed);

    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, status, "reviewer: idle, last work completed, reports final") != null);
}

test "only a message that makes its subagent marks the start, and the model's answer stays the same" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const first = try callToolResult(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "check" } }, "call-1", null);
    try std.testing.expect(first.started);
    try waitUntilQuiet(runtime);
    const second = try callToolResult(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "check" } }, "call-2", null);
    try std.testing.expect(!second.started);
    try std.testing.expectEqualStrings(first.body, second.body);
    try waitUntilQuiet(runtime);
    const closed = try callToolResult(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(!closed.started);
    // Once closed, the name starts a new one.
    const again = try callToolResult(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "check" } }, "call-4", null);
    try std.testing.expect(again.started);
    try waitUntilQuiet(runtime);
}

test "a work that saves an empty reply reports that it ended without one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .empty_reply = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "check" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[0], " completed The subagent ended its turn without a reply."));
}

test "a message to a busy subagent waits and runs as its next work, in order" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, status, "reviewer: working, 1 waiting message") != null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[0], "DONE first"));
    try std.testing.expect(std.mem.startsWith(u8, fixture.reports.items[0], "reviewer call-1 "));
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], "DONE second"));
    try std.testing.expect(std.mem.startsWith(u8, fixture.reports.items[1], "reviewer call-2 "));
    // Nothing is left remembered once both works ended.
    try std.testing.expectEqual(@as(usize, 0), runtime.work_calls.items.len);
}

// Main was told that its message waits for the subagent's work. When the
// message cannot become the subagent's next work, main must hear that it
// failed: it never ran, and the subagent is idle.
test "a message that waited for a subagent's work and could not be saved as its next work is reported as failed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    start_test_controls.test_fail_next_work = true;
    defer start_test_controls.test_fail_next_work = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    start_test_controls.test_fail_next_work = false;
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[0], "DONE first"));
    try std.testing.expect(std.mem.startsWith(u8, fixture.reports.items[1], "reviewer call-2 "));
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], "failed") != null);
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], "could not start the work your message made: fx ran out of memory. It never ran.") != null);
    try std.testing.expect(fixture.idles.items[1]);
    try std.testing.expectEqual(@as(usize, 0), runtime.work_calls.items.len);
    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, status, "reviewer: idle") != null);
    const third = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "third" } }, "call-4", null);
    try expectBodyHas(third, "Sent to reviewer");
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
}

// A closed tree has nobody to take a report of a message that never ran, so
// the dropped message is left to a log line.
test "a message that could not be saved as a closed tree's next work is not reported, and a log line says so" {
    var trace: GapTrace = undefined;
    try trace.init(std.testing.allocator);
    defer trace.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    runtime.closeTree();
    start_test_controls.test_fail_next_work = true;
    defer start_test_controls.test_fail_next_work = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    start_test_controls.test_fail_next_work = false;
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    for (fixture.reports.items) |line| {
        try std.testing.expect(std.mem.find(u8, line, "could not start the work") == null);
    }
    try std.testing.expect(trace.has("failed start not reported"));
    try std.testing.expect(trace.has("owed=false"));
    try std.testing.expect(trace.has("saved=false"));
    try std.testing.expectEqual(@as(usize, 0), runtime.work_calls.items.len);
}

const UserDropHook = struct {
    var runtime: ?*Runtime = null;
    var calls: usize = 0;

    // The user's stop lands where the failed start is ended, before its report is built.
    fn hook(child_id: []const u8) void {
        calls += 1;
        runtime.?.userStopped(child_id, 1);
    }
};

// A user's stop left a drop for the closed tree's child, so the notice is the only
// report that goes out, and no report names the failed start: the log line says so.
test "a message that could not be saved is logged when only the notice of a user's drop goes out" {
    var trace: GapTrace = undefined;
    try trace.init(std.testing.allocator);
    defer trace.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try expectBodyHas(queued, "is busy");
    const before = fixture.reportCount();
    runtime.closeTree();
    UserDropHook.runtime = runtime;
    defer UserDropHook.runtime = null;
    UserDropHook.calls = 0;
    start_test_controls.test_failed_start_ended = UserDropHook.hook;
    defer start_test_controls.test_failed_start_ended = null;
    start_test_controls.test_fail_next_work = true;
    defer start_test_controls.test_fail_next_work = false;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_next_work = false;
    try waitUntilQuiet(runtime);

    try std.testing.expectEqual(@as(usize, 1), UserDropHook.calls);
    var notice = false;
    for (fixture.reports.items[before..]) |line| {
        try std.testing.expect(std.mem.find(u8, line, "could not start the work") == null);
        if (std.mem.find(u8, line, "dropped=") != null) notice = true;
    }
    try std.testing.expect(notice);
    try std.testing.expect(trace.has("failed start not reported"));
    try std.testing.expect(trace.has("owed=false"));
}

test "the roster names the open subagents, and the working ones while they work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    try std.testing.expect(try runtime.rosterNames(alloc, false) == null);
    try std.testing.expect(try runtime.rosterNames(alloc, true) == null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "builder", .message = "first" } }, "call-2", null);
    try waitForRuns(&fixture, 2);
    {
        const working = (try runtime.rosterNames(alloc, true)).?;
        defer alloc.free(working);
        try std.testing.expectEqualStrings("reviewer, builder", working);
    }
    // A status that names no agent lists the ones it reports on; one about
    // a single subagent lists none.
    const status_all = try callTool(runtime, arena, .{ .status = .{} }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, status_all, "\"subagents\":[\"reviewer\",\"builder\"]") != null);
    const status_one = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, status_one, "\"subagents\"") == null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expect(try runtime.rosterNames(alloc, true) == null);
    const open = (try runtime.rosterNames(alloc, false)).?;
    defer alloc.free(open);
    try std.testing.expectEqualStrings("reviewer, builder", open);
}

test "a message waiting for a busy subagent is reported until the subagent starts it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    runtime.admission_mutex.lockUncancelable(io_mod.getIo());
    const child_id = try alloc.dupe(u8, runtime.busy.items[0]);
    runtime.admission_mutex.unlock(io_mod.getIo());
    defer alloc.free(child_id);
    try std.testing.expect(!runtime.hasWaitingMessage(child_id));

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-1", null);
    try std.testing.expect(runtime.hasWaitingMessage(child_id));
    // The name of the subagent the message waits for, cut to the buffer.
    var wide: [64]u8 = undefined;
    try std.testing.expectEqualStrings("reviewer", runtime.waitingMessageAgent(&wide).?);
    var short: [4]u8 = undefined;
    try std.testing.expectEqualStrings("revi", runtime.waitingMessageAgent(&short).?);
    var none: [0]u8 = .{};
    try std.testing.expectEqualStrings("", runtime.waitingMessageAgent(&none).?);

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expect(!runtime.hasWaitingMessage(child_id));
    try std.testing.expect(runtime.waitingMessageAgent(&wide) == null);
}

test "a message to a child whose restart was asked is refused with its text and queues nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var phase: worker_runtime.RestartPhase = .{};
    var fixture = MailboxFixture{ .hold = true, .restart_phase = &phase };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    runtime.admission_mutex.lockUncancelable(io_mod.getIo());
    const child_id = try alloc.dupe(u8, runtime.busy.items[0]);
    runtime.admission_mutex.unlock(io_mod.getIo());
    defer alloc.free(child_id);

    phase.ask();
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    try std.testing.expect(std.mem.find(u8, refused, "fx asked its agents to stop for an upgrade restart, so the message was not sent. Send it again later.") != null);
    try std.testing.expect(!runtime.hasWaitingMessage(child_id));
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));

    // Once the restart is cancelled, the same message is admitted and waits.
    _ = phase.takeBack();
    const admitted = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, admitted, "child_restarting") == null);
    try std.testing.expect(runtime.hasWaitingMessage(child_id));

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

test "a message to a busy child that Ctrl+G overtakes after admission is refused and queues nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var phase: worker_runtime.RestartPhase = .{};
    var fixture = MailboxFixture{ .hold = true, .restart_phase = &phase };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    // Bounds the start wait the message can meet before it would queue.
    start_test_controls.test_wait_limit_ms = 50;
    defer start_test_controls.test_wait_limit_ms = null;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);

    // Admission reads no restart; Ctrl+G asks the turns to stop right after.
    // The turn takes no steering, so the message reaches the check that
    // would queue it (`queuePendingLocked`), which refuses it.
    fixture.yield_after_next_ask.store(true, .seq_cst);
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-1", null);
    try std.testing.expect(phase.waits());
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    try std.testing.expect(!runtime.hasWaitingMessage(child_id));
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));

    _ = phase.takeBack();
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

test "a message that would wait behind another for a busy child is refused once Ctrl+G asks after admission, and queues nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var phase: worker_runtime.RestartPhase = .{};
    var fixture = MailboxFixture{ .hold = true, .restart_phase = &phase };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    // Bounds the start wait the second message meets before it queues.
    start_test_controls.test_wait_limit_ms = 50;
    defer start_test_controls.test_wait_limit_ms = null;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    const waits = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, waits, "\"ok\":true") != null);
    try std.testing.expect(runtime.hasWaitingMessage(child_id));

    // A message already waits, so the next one goes straight to the queue,
    // and Ctrl+G asks the turns to stop right after admission read the
    // restart: the check that queues it (`queuePendingLocked`) refuses it.
    fixture.yield_after_next_ask.store(true, .seq_cst);
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "third" } }, "call-2", null);
    try std.testing.expect(phase.waits());
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    const waiting = blk: {
        runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.admission_mutex.unlock(io_mod.getIo());
        break :blk runtime.pending.items.len;
    };
    try std.testing.expectEqual(@as(usize, 1), waiting);

    _ = phase.takeBack();
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

test "a message that Ctrl+G overtakes on its way into a running subagent's turn is refused there and joins nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var phase: worker_runtime.RestartPhase = .{};
    var hosted_worker = worker_runtime.WorkerRuntime{ .restart_phase = &phase };
    defer hosted_worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .hosted = &hosted_worker, .restart_phase = &phase };
    defer fixture.deinit();
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);

    // Admission reads no restart, and Ctrl+G asks every turn to stop right
    // after: the running turn's worker refuses the steering under its lock.
    fixture.yield_after_next_ask.store(true, .seq_cst);
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    try std.testing.expectEqual(@as(usize, 0), hosted_worker.queuedPromptCount());
    try std.testing.expect(!runtime.hasWaitingMessage(child_id));

    _ = phase.takeBack();
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

/// What ends a message's wait for its child's start in
/// `expectStartWaitEndsAtOnce`.
const StartWaitAct = enum {
    /// The parent closes the child.
    close,
    /// The parent stops the child.
    stop,
    /// The user stops the child on its screen.
    user_stop,
    /// The start goes on, and its run ends before its turn begins.
    start_ends,
};

/// What `expectStartWaitEndsAtOnce` saw, for its test to name when it fails.
const StartWaitSeen = struct {
    waited_ms: i64 = 0,
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn answer(self: *const StartWaitSeen) []const u8 {
        return self.buf[0..self.len];
    }
};

/// A message to a child whose work is held before its worker attaches waits
/// for that start (`message_waits_start`). Once it waits, `act` happens, and
/// the message must answer at once: the call passes no cancel and the host
/// asks no restart, so the wait looks at nothing on a clock, and only the
/// signal of what `act` changed ends it before its limit
/// (`managed_owner.Owner.start_changes`). The answer must hold `expected`.
/// `seen` gets how long the wait went on after `act` and the answer.
fn expectStartWaitEndsAtOnce(act: StartWaitAct, expected: []const u8, seen: *StartWaitSeen) !void {
    defer HeldStart.clear();
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    // A run that refuses ends its work before its turn begins.
    var fixture = MailboxFixture{ .hold = true, .refuses_for_restart = act == .start_ends };
    defer fixture.deinit();
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture, .run_fn = MailboxFixture.run });
    runtime.report_sink = .{ .context = &fixture, .post_fn = MailboxFixture.post };
    defer runtime.deinit();
    // A wait whose signal is missed lasts this long.
    const limit_ms = 5_000;
    start_test_controls.test_wait_limit_ms = limit_ms;
    defer start_test_controls.test_wait_limit_ms = null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    HeldStart.arm();
    defer HeldStart.release();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try HeldStart.waitHeld();
    const child_id = try reviewerId(runtime, arena);

    const Waits = struct {
        var began: std.Io.Event = .unset;
        fn at(_: []const u8) void {
            began.set(io_mod.getIo());
        }
    };
    Waits.began.reset();
    start_test_controls.test_start_wait_begins = Waits.at;
    defer start_test_controls.test_start_wait_begins = null;
    const Call = struct {
        answer: []const u8 = "",
        answered_ms: i64 = 0,
        arena: std.heap.ArenaAllocator,

        fn run(self: *@This(), on: *Runtime, input: model_contract.RequestInput, id: []const u8) void {
            self.answer = callTool(on, self.arena.allocator(), input, id, null) catch |err| @errorName(err);
            self.answered_ms = io_mod.awakeMilliTimestamp();
        }

        /// A close or a stop can wait for the held start to end, so it
        /// runs on its own thread.
        fn perform(self: *@This(), on: *Runtime, how: StartWaitAct, child: []const u8) void {
            switch (how) {
                .close => self.run(on, .{ .close = .{ .agent = "reviewer" } }, "call-2"),
                .stop => self.run(on, .{ .stop = .{ .agent = "reviewer" } }, "call-2"),
                .user_stop => on.userStopped(child, 0),
                .start_ends => {},
            }
        }
    };
    // A way out before the joins below lets the start and the run go, so
    // each thread ends before what it points to does.
    const LetGo = struct {
        fn run(held: *MailboxFixture) void {
            HeldStart.release();
            held.release.set(io_mod.getIo());
        }
    };
    var message: Call = .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    defer message.arena.deinit();
    var action: Call = .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    defer action.arena.deinit();
    var message_thread = try TestThread.start(.with(&fixture, LetGo.run), Call.run, .{ &message, runtime, model_contract.RequestInput{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-1" });
    defer message_thread.end();
    try Waits.began.waitTimeout(io, test_wait_limit);
    const acted_ms = io_mod.awakeMilliTimestamp();
    if (act == .start_ends) HeldStart.release();
    var action_thread = try TestThread.start(.with(&fixture, LetGo.run), Call.perform, .{ &action, runtime, act, child_id });
    defer action_thread.end();
    message_thread.join();
    HeldStart.release();
    action_thread.join();
    seen.waited_ms = message.answered_ms - acted_ms;
    seen.len = @min(message.answer.len, seen.buf.len);
    @memcpy(seen.buf[0..seen.len], message.answer[0..seen.len]);
    fixture.release.set(io);
    try waitUntilQuiet(runtime);
    if (seen.waited_ms >= limit_ms / 2) return error.StartWaitNotSignalled;
    if (std.mem.find(u8, message.answer, expected) == null) return error.UnexpectedAnswer;
}

test "a close of a starting child refuses the message that waits for its start at once" {
    var seen: StartWaitSeen = .{};
    expectStartWaitEndsAtOnce(.close, "\"error_code\":\"child_closing\"", &seen) catch |err| {
        std.debug.print("{s}: the start wait ended {d} ms after the close, and the message answered {s}\n", .{ @errorName(err), seen.waited_ms, seen.answer() });
        return err;
    };
}

test "a stop of a starting child sends the message that waits for its start to the next turn at once" {
    var seen: StartWaitSeen = .{};
    expectStartWaitEndsAtOnce(.stop, "\"ok\":true", &seen) catch |err| {
        std.debug.print("{s}: the start wait ended {d} ms after the stop, and the message answered {s}\n", .{ @errorName(err), seen.waited_ms, seen.answer() });
        return err;
    };
}

test "the user's stop of a starting child sends the message that waits for its start to the next turn at once" {
    var seen: StartWaitSeen = .{};
    expectStartWaitEndsAtOnce(.user_stop, "\"ok\":true", &seen) catch |err| {
        std.debug.print("{s}: the start wait ended {d} ms after the user_stop, and the message answered {s}\n", .{ @errorName(err), seen.waited_ms, seen.answer() });
        return err;
    };
}

test "a start that ends before its turn begins lets the message that waits for it go on at once" {
    var seen: StartWaitSeen = .{};
    expectStartWaitEndsAtOnce(.start_ends, "\"ok\":true", &seen) catch |err| {
        std.debug.print("{s}: the start wait ended {d} ms after the start_ends, and the message answered {s}\n", .{ @errorName(err), seen.waited_ms, seen.answer() });
        return err;
    };
}

test "a message waiting for a starting child's turn is refused once Ctrl+G asks the turns to stop" {
    defer HeldStart.clear();
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var phase: worker_runtime.RestartPhase = .{};
    var fixture = MailboxFixture{ .restart_phase = &phase };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    // Without the check in the start wait, the message waits this long
    // before the check that queues it refuses it, and main's turn waits too.
    start_test_controls.test_wait_limit_ms = 20_000;
    defer start_test_controls.test_wait_limit_ms = null;

    // The work main started is held before its worker attaches, so a
    // message to it waits for its turn to begin (`message_waits_start`).
    HeldStart.arm();
    defer HeldStart.release();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try HeldStart.waitHeld();
    const child_id = try reviewerId(runtime, arena);

    // Ctrl+G asks the turns to stop just after admission read the restart,
    // so the next read is the start wait's (`message_waits_start`), which
    // refuses at once.
    fixture.yield_after_next_ask.store(true, .seq_cst);
    const asked_ms = io_mod.awakeMilliTimestamp();
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - asked_ms < 10_000);
    try std.testing.expect(!runtime.hasWaitingMessage(child_id));

    _ = phase.takeBack();
    HeldStart.release();
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    try waitUntilQuiet(runtime);
}

test "a message to a new subagent while fx waits to restart is refused and starts nothing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var phase: worker_runtime.RestartPhase = .{};
    var fixture = MailboxFixture{ .restart_phase = &phase };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // A new subagent would open a worker that no one asked to stop, so it
    // would run its whole turn into the restart.
    phase.ask();
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "fresh", .message = "start" } }, "call-0", null);
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"child_restarting\"") != null);
    try std.testing.expect(std.mem.find(u8, refused, "fx asked its agents to stop for an upgrade restart, so the message was not sent. Send it again later.") != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.runs.load(.seq_cst));
    {
        var reg = try runtime.managed.state_store.load(arena);
        try std.testing.expect(reg.findPersistent("fresh") == null);
    }

    // Once the restart is cancelled, the same message starts it.
    _ = phase.takeBack();
    const admitted = try callTool(runtime, arena, .{ .message = .{ .agent = "fresh", .message = "start" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, admitted, "child_restarting") == null);
    try waitForRuns(&fixture, 1);
    try waitUntilQuiet(runtime);
}

/// How fx stopped the child's working turn in `stoppedReviewer`.
const ChildTurnStop = enum { yield, close };

/// Leaves the child's working turn open in its log as `stop` does: the
/// yield marker of an upgrade's restart, or the mark a close writes as the
/// session closes.
fn markChildTurnStopped(alloc: Allocator, parent: *child_state.TestParent, child_id: []const u8, stop: ChildTurnStop) !void {
    const child = try session_adapter.Session.openChild(alloc, &parent.store, parent.parent.id(), child_id, parent.home, parent.seed(""));
    defer child.close();
    try child.appendProgress(.{ .text = @constCast("work") }, .{}, .{});
    if (stop == .yield) try std.testing.expectEqual(true, try child.markYielded());
}

/// A reviewer whose working turn yielded and whose work a quit then
/// cancelled, with its admission saved: what a Ctrl+G restart leaves for the
/// next open. Returns the child's id and the cancelled work's id, in `arena`.
fn yieldedReviewer(alloc: Allocator, arena: Allocator, parent: *child_state.TestParent) !struct { []const u8, []const u8 } {
    return stoppedReviewer(alloc, arena, parent, .yield);
}

/// `yieldedReviewer`, with the child's turn stopped as `stop` says.
fn stoppedReviewer(alloc: Allocator, arena: Allocator, parent: *child_state.TestParent, stop: ChildTurnStop) !struct { []const u8, []const u8 } {
    const child_id, const work_id = blk: {
        var fixture = MailboxFixture{ .hold = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, parent);
        defer runtime.deinit();

        var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "working" } });
        defer request.deinit(alloc);
        const root_messages = [_][]const u8{"fix the bug"};
        _ = try runtime.executeManaged(arena, &request, .{
            .caller_id = runtime.root_id,
            .invocation_id = "call-0",
            .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
            .max_result_bytes = 4096,
            .timestamp_ms = 1,
            .parent_permission_mode = .ask,
            .root_user_intent_context = "ship it",
            .root_user_messages = &root_messages,
            .root_user_evidence_complete = true,
        });
        try waitForRuns(&fixture, 1);
        const cid = try reviewerId(runtime, arena);
        var reg = try runtime.managed.state_store.load(arena);
        const wid = try arena.dupe(u8, reg.findById(cid).?.active.?.id);
        runtime.noteQuitting();
        try runtime.managed.cancel(cid);
        try waitUntilQuiet(runtime);
        break :blk .{ cid, wid };
    };
    try markChildTurnStopped(alloc, parent, child_id, stop);
    return .{ child_id, work_id };
}

test "continueStoppedWorks continues a child whose turn fx's close stopped, as it does a yielded one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child_id, const old_work_id = try stoppedReviewer(alloc, arena, &parent, .close);

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{ .hold = true };
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };

    runtime2.continueStoppedWorks();
    runtime2.startHeldContinues();
    try waitForRuns(&fixture2, 1);
    {
        var reg = try runtime2.managed.state_store.load(arena);
        try std.testing.expectEqualStrings(old_work_id, reg.findById(child_id).?.active.?.replaces.?);
    }
    // The stopped work's owed report is skipped: its continuation reports.
    runtime2.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 0), fixture2.reportCount());

    fixture2.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime2);
    try std.testing.expectEqual(@as(usize, 1), fixture2.runs.load(.seq_cst));
    try std.testing.expectEqual(true, fixture2.began_continues_yielded.items[0]);
    try std.testing.expectEqual(@as(usize, 1), fixture2.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture2.reports.items[0], " completed ") != null);
}

test "continueStoppedWorks continues a cancelled child with yielded turn and saved admission, and suppresses old report" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child_id, const old_work_id = try yieldedReviewer(alloc, arena, &parent);

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{ .hold = true };
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };

    runtime2.continueStoppedWorks();
    runtime2.startHeldContinues();
    try waitForRuns(&fixture2, 1);

    // A second call while the continuation runs saves nothing more.
    runtime2.continueStoppedWorks();

    {
        var reg = try runtime2.managed.state_store.load(alloc);
        defer reg.deinit(alloc);
        const child = reg.findById(child_id).?;
        const active = child.active.?;
        try std.testing.expectEqualStrings(old_work_id, active.replaces.?);
        try std.testing.expectEqualStrings("", active.message);
        try std.testing.expectEqual(types.PermissionMode.ask, active.permission_mode);
        try std.testing.expectEqualStrings("ship it", active.root_user_intent_context);
        try std.testing.expectEqual(@as(usize, 1), active.root_user_messages.len);
        try std.testing.expectEqualStrings("fix the bug", active.root_user_messages[0]);
        try std.testing.expect(active.root_user_evidence_complete);
    }

    // The fold skips the replaced work's owed report, so resumeReports posts nothing.
    const lines = try parent.parent.reportLines(arena);
    try std.testing.expectEqual(@as(usize, 0), (try reports.pendingReports(arena, lines)).len);
    runtime2.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 0), fixture2.reportCount());

    fixture2.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime2);
    // Calling continueStoppedWorks again after completion saves nothing more.
    runtime2.continueStoppedWorks();

    try std.testing.expectEqual(@as(usize, 1), fixture2.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture2.begun.load(.seq_cst));
    try std.testing.expectEqualStrings("", fixture2.began_contents.items[0]);
    try std.testing.expectEqual(true, fixture2.began_continues_yielded.items[0]);
    try std.testing.expectEqual(@as(usize, 1), fixture2.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture2.reports.items[0], " completed ") != null);
}

test "a continuation's slot starts only from startHeldContinues, so it runs through the host's moved context" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child_id, const old_work_id = try yieldedReviewer(alloc, arena, &parent);

    // As `App.init` does: the host opens on a context that then moves.
    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var before = MailboxFixture{ .hold = true };
    defer before.deinit();
    var after = MailboxFixture{ .hold = true };
    defer after.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &before, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &before, .post_fn = MailboxFixture.post };

    runtime2.continueStoppedWorks();
    // The open saved the continuation and started no slot, which would run
    // through the context that is about to move.
    try std.testing.expect(!runtime2.managed.hasRunningChild(child_id));
    {
        var reg = try runtime2.managed.state_store.load(arena);
        try std.testing.expectEqualStrings(old_work_id, reg.findById(child_id).?.active.?.replaces.?);
    }

    runtime2.rebindHost(&after, .{ .resolve_fn = MailboxFixture.resolve });
    runtime2.startHeldContinues();
    try std.testing.expect(runtime2.managed.hasRunningChild(child_id));
    // A second call has nothing left to start.
    runtime2.startHeldContinues();
    try waitForRuns(&after, 1);

    after.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime2);
    try std.testing.expectEqual(@as(usize, 0), before.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), after.runs.load(.seq_cst));
    try std.testing.expectEqual(true, after.began_continues_yielded.items[0]);
    try std.testing.expectEqual(@as(usize, 0), before.reportCount());
    try std.testing.expectEqual(@as(usize, 1), after.reportCount());
}

test "a host closed before it starts its held continuations runs none and leaves the work open for the next open" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child_id, _ = try yieldedReviewer(alloc, arena, &parent);

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{ .hold = true };
    defer fixture2.deinit();
    const continuation_id = blk: {
        const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
        defer runtime2.deinit();
        runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };
        runtime2.continueStoppedWorks();
        var reg = try runtime2.managed.state_store.load(arena);
        break :blk try arena.dupe(u8, reg.findById(child_id).?.active.?.id);
    };
    try std.testing.expectEqual(@as(usize, 0), fixture2.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture2.reportCount());

    // The saved continuation is still the child's open work.
    const store: child_state.Store = .{ .children = &children2, .parent_id = parent.parent.id() };
    var reg = try store.load(arena);
    try std.testing.expectEqualStrings(continuation_id, reg.findById(child_id).?.active.?.id);
}

test "a held continuation whose slot cannot start reports to its parent at once, with the cause and the next step" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child_id, _ = try yieldedReviewer(alloc, arena, &parent);

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{ .hold = true };
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };

    // The open already resumed the owed reports, and skipped the stopped
    // work's: only a post now tells the parent this one failed.
    runtime2.continueStoppedWorks();
    start_test_controls.test_fail_spawn = true;
    defer start_test_controls.test_fail_spawn = false;
    runtime2.startHeldContinues();

    try std.testing.expectEqual(@as(usize, 0), fixture2.runs.load(.seq_cst));
    try std.testing.expect(!runtime2.managed.hasRunningChild(child_id));
    try std.testing.expectEqual(@as(usize, 1), fixture2.reportCount());
    const report = fixture2.reports.items[0];
    try std.testing.expect(std.mem.find(u8, report, " failed ") != null);
    try std.testing.expect(std.mem.find(u8, report, "could not continue the turn that fx stopped when it restarted or closed: fx could not start a thread for it.") != null);
    try std.testing.expect(std.mem.find(u8, report, "Send it a message to go on.") != null);
}

test "continueStoppedWorks skips a cancelled child whose log does not end in a yielded turn" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    const child_id, const old_work_id = blk: {
        var fixture = MailboxFixture{ .hold = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();

        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
        try waitForRuns(&fixture, 1);
        const cid = try reviewerId(runtime, arena);
        var reg = try runtime.managed.state_store.load(arena);
        const wid = try arena.dupe(u8, reg.findById(cid).?.active.?.id);
        runtime.noteQuitting();
        try runtime.managed.cancel(cid);
        try waitUntilQuiet(runtime);
        break :blk .{ cid, wid };
    };

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{};
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };

    runtime2.continueStoppedWorks();
    try waitUntilQuiet(runtime2);
    try std.testing.expectEqual(@as(usize, 0), fixture2.runs.load(.seq_cst));
    var reg = try runtime2.managed.state_store.load(alloc);
    defer reg.deinit(alloc);
    try std.testing.expect(reg.findById(child_id).?.active == null);
    const lines = try parent.parent.reportLines(arena);
    const pending = try reports.pendingReports(arena, lines);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings(old_work_id, pending[0].work_id);
}

test "continueStoppedWorks skips a yielded child with no saved admission and leaves report pending" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    const child_id = try session_store.generateSessionId(arena);
    const old_work_id = "work-no-admission";
    const fp: [64]u8 = @splat('a');
    const spawn_data = try arena.print("{{\"agent\":\"reviewer\",\"fingerprint\":\"{s}\",\"profile\":\"main\",\"report\":\"final\"}}", .{fp});
    try parent.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = child_id, .work_id = old_work_id, .data = spawn_data } },
        .{ .finished = .{ .child = child_id, .work_id = old_work_id, .outcome = .cancelled, .data = "{\"report\":true,\"cause\":\"fx_quit\"}" } },
    });
    try markChildTurnStopped(alloc, &parent, child_id, .yield);

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{};
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };

    runtime2.continueStoppedWorks();
    try waitUntilQuiet(runtime2);
    try std.testing.expectEqual(@as(usize, 0), fixture2.runs.load(.seq_cst));
    var reg = try runtime2.managed.state_store.load(alloc);
    defer reg.deinit(alloc);
    try std.testing.expect(reg.findById(child_id).?.active == null);
    const lines = try parent.parent.reportLines(arena);
    const pending = try reports.pendingReports(arena, lines);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings(old_work_id, pending[0].work_id);
}

test "continueStoppedWorks skips a closed child" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    const child_id = blk: {
        var fixture = MailboxFixture{ .hold = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();

        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
        try waitForRuns(&fixture, 1);
        const cid = try reviewerId(runtime, arena);
        runtime.noteQuitting();
        try runtime.managed.cancel(cid);
        try waitUntilQuiet(runtime);
        break :blk cid;
    };
    try markChildTurnStopped(alloc, &parent, child_id, .yield);
    try parent.stateStore().close(child_id, "close-1");

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{};
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };

    runtime2.continueStoppedWorks();
    try waitUntilQuiet(runtime2);
    try std.testing.expectEqual(@as(usize, 0), fixture2.runs.load(.seq_cst));
    var reg = try runtime2.managed.state_store.load(alloc);
    defer reg.deinit(alloc);
    try std.testing.expect(reg.findById(child_id) == null);
}

test "a message past a busy subagent's full queue is refused to its sender" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    for (0..Runtime.max_pending_per_child) |index| {
        const call_id = try arena.print("call-{d}", .{index + 1});
        const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, call_id, null);
        try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    }
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one too many" } }, "call-full", null);
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"queue_full\"") != null);
    // The refused message was never remembered as work.
    for (runtime.work_calls.items) |entry| try std.testing.expect(!std.mem.eql(u8, entry.call_id, "call-full"));

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

fn reviewerId(runtime: *Runtime, arena: Allocator) ![]const u8 {
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(arena);
    return try arena.dupe(u8, registry.findPersistent("reviewer").?.id);
}

/// The `error_code` in a subagent tool answer, or null for none.
fn answerErrorCode(answer: []const u8) ?[]const u8 {
    const key = "\"error_code\":\"";
    const start = (std.mem.find(u8, answer, key) orelse return null) + key.len;
    const end = std.mem.findScalarPos(u8, answer, start, '"') orelse return null;
    return answer[start..end];
}

/// The code the message past a full queue of a working `reviewer` returns:
/// the unread messages in its running turn when `steerable`, else the ones
/// that wait for its next turn.
fn fullQueueCode(arena: Allocator, steerable: bool) ![]const u8 {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = steerable };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const cap = if (steerable) managed_owner.max_unread_feedback else Runtime.max_pending_per_child;
    for (0..cap) |index| _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, try arena.print("fill-{d}", .{index}), null);
    const over = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one too many" } }, "call-over", null);
    const code = try arena.dupe(u8, answerErrorCode(over) orelse return error.TestUnexpectedResult);

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    return code;
}

test "the subagent tool's description names the code each full queue of a working subagent returns" {
    const description = @import("../../builtins/tools.zig").subagent.description;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |steerable| {
        try expectBodyHas(description, try fullQueueCode(arena, steerable));
    }
}

/// `reviewer`'s report rule as this process holds it.
fn reviewerRule(runtime: *Runtime, arena: Allocator) !reports.Rule {
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(arena);
    return registry.findPersistent("reviewer").?.report_rule;
}

/// `reviewer`'s report rule as the next fx reads it from the parent's log.
fn reviewerRuleAfterRestart(parent: *child_state.TestParent, arena: Allocator) !reports.Rule {
    var children = child_state.V2Children.init(std.testing.allocator, parent.parent, parent.home);
    defer children.deinit();
    const store: child_state.Store = .{ .children = &children, .parent_id = parent.parent.id() };
    var lock = store.acquireLock();
    defer lock.release();
    var registry = try store.load(arena);
    return registry.findPersistent("reviewer").?.report_rule;
}

/// Starts `reviewer` under `start` (null leaves the default) and holds its
/// turn with `max_unread_feedback` of the parent's messages unread, then
/// sends one more under `refused`. That one is refused, so `reviewer` keeps
/// `kept`. The turn then reads the others, and its work's end posts
/// `reports_after` reports.
fn checkUnreadLimitKeepsRule(start: ?[]const u8, refused: []const u8, kept: reports.Rule, reports_after: usize) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .report = start } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    for (0..managed_owner.max_unread_feedback) |index| {
        const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, try arena.print("fill-{d}", .{index}), null);
        try expectBodyHas(joined, "Sent into the subagent's running turn");
    }
    const over = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one too many", .report = refused } }, "call-over", null);
    try expectBodyHas(over, "\"error_code\":\"feedback_capacity\"");
    try std.testing.expectEqual(kept, try reviewerRule(runtime, arena));

    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(reports_after, fixture.reportCount());
    try std.testing.expectEqual(kept, try reviewerRule(runtime, arena));
}

test "a message past a working subagent's unread limit leaves its report rule as it was" {
    // A refused never does not silence the work the subagent already took.
    try checkUnreadLimitKeepsRule(null, "never", .final, 1);
    // A refused final does not make a silent subagent report.
    try checkUnreadLimitKeepsRule("never", "final", .never, 0);
}

test "a message the full waiting queue refuses leaves the report rule as it was" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .report = "never" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    for (0..Runtime.max_pending_per_child) |index| {
        const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, try arena.print("fill-{d}", .{index}), null);
        try expectBodyHas(queued, "is busy, so the message waits");
    }
    const over = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one too many", .report = "final" } }, "call-over", null);
    try expectBodyHas(over, "\"error_code\":\"queue_full\"");
    try std.testing.expectEqual(reports.Rule.never, try reviewerRule(runtime, arena));

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(reports.Rule.never, try reviewerRule(runtime, arena));
}

/// Starts `reviewer` under `start` (null leaves the default), sends its
/// running turn a message under `joined`, which the turn reads, and lets
/// the work end. The work's end posts `reports_after` reports, and the next
/// fx reads `rule`.
fn checkJoinedRuleSurvivesRestart(start: ?[]const u8, joined: []const u8, rule: reports.Rule, reports_after: usize) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .report = start } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const sent = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this", .report = joined } }, "call-1", null);
    try expectBodyHas(sent, "Sent into the subagent's running turn");
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    // The turn read the message, so no second work started under the rule.
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(reports_after, fixture.reportCount());
    try std.testing.expectEqual(rule, try reviewerRule(runtime, arena));
    try std.testing.expectEqual(rule, try reviewerRuleAfterRestart(&parent, arena));
}

test "a report rule that a working subagent's message changed is still its rule after a restart" {
    try checkJoinedRuleSurvivesRestart(null, "never", .never, 0);
    try checkJoinedRuleSurvivesRestart("never", "final", .final, 1);
}

/// Checks that `answer`, main's answer to a message to a subagent whose
/// report rule is never, says only a failure reports back and promises no
/// report on success.
fn expectNoReportPromised(answer: []const u8) !void {
    for ([_][]const u8{ "Its report starts your next turn", "Its report arrives on its own" }) |promise| {
        if (std.mem.find(u8, answer, promise) != null) {
            return std.testing.expectEqualStrings("an answer that promises no report under never", answer);
        }
    }
    try expectBodyHas(answer, "only a failure reports back");
}

test "under report never, main's answers promise no report that a success will not send" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // A new subagent, and a message into its running turn that names no rule.
    try expectNoReportPromised(try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .report = "never" } }, "call-1", null));
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try expectBodyHas(joined, "Sent into the subagent's running turn");
    try expectNoReportPromised(joined);
    // The same call again gets the same answer.
    try expectNoReportPromised(try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null));

    // A subagent that reports gets a message that turns its reports off.
    try expectBodyHas(try callTool(runtime, arena, .{ .message = .{ .agent = "tester", .message = "first" } }, "call-3", null), "Its report starts your next turn");
    try waitForRuns(&fixture, 2);
    try expectNoReportPromised(try callTool(runtime, arena, .{ .message = .{ .agent = "tester", .message = "stay quiet", .report = "never" } }, "call-4", null));

    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

test "under report never, a message that waits for the next turn promises no report" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .report = "never" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "next" } }, "call-2", null);
    try expectBodyHas(queued, "is busy, so the message waits and starts its next turn");
    try expectNoReportPromised(queued);

    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

test "a waiting message's call sent again leaves the rule a newer waiting message set" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const quiet: model_contract.RequestInput = .{ .message = .{ .agent = "reviewer", .message = "stay quiet", .report = "never" } };
    try expectBodyHas(try callTool(runtime, arena, quiet, "op-1", null), "is busy, so the message waits");
    try expectBodyHas(try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "report again", .report = "final" } }, "op-2", null), "is busy, so the message waits");
    try std.testing.expectEqual(reports.Rule.final, try reviewerRule(runtime, arena));
    // A retry of the first call finds its message still waiting, so it
    // changes nothing.
    _ = try callTool(runtime, arena, quiet, "op-1", null);
    try std.testing.expectEqual(reports.Rule.final, try reviewerRule(runtime, arena));

    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    // Both waiting messages run as one work. It and the work before it end
    // under the newest rule, so each reports.
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expectEqual(reports.Rule.final, try reviewerRule(runtime, arena));
    try std.testing.expectEqual(reports.Rule.final, try reviewerRuleAfterRestart(&parent, arena));
}

/// Sends `reviewer` a message under report never while its first work has
/// ended and the host has not yet settled it, so the message waits. With
/// `drop`, main's stop drops the message before it runs. The rule this
/// process holds afterwards is the one the next fx reads from the log.
fn checkRuleWaitingBetweenWorks(drop: bool) !void {
    start_test_controls.test_wait_limit_ms = 50;
    defer start_test_controls.test_wait_limit_ms = null;
    var gap: GapFixture = undefined;
    try gap.init(.{});
    defer gap.deinit();

    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "go" } }, "call-1");
    // The first work's finish is written, and the child still counts as
    // working, so a message waits for its next turn.
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;
    const queued = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "stay quiet", .report = "never" } }, "call-2");
    try expectBodyHas(queued, "is busy, so the message waits");
    try expectNoReportPromised(queued);
    if (drop) try expectBodyHas(try gap.call(.{ .stop = .{ .agent = "reviewer" } }, "call-3"), "the message waiting for it was dropped");
    SettleGap.go.set(io_mod.getIo());
    try waitUntilQuiet(gap.runtime);

    // A dropped message never ran, so it changed no rule; one that ran set
    // the rule its work's spawn line writes.
    const rule: reports.Rule = if (drop) .final else .never;
    try std.testing.expectEqual(@as(usize, if (drop) 1 else 2), gap.fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(rule, try reviewerRule(gap.runtime, gap.arena()));
    try std.testing.expectEqual(rule, try reviewerRuleAfterRestart(&gap.parent, gap.arena()));
}

test "a report rule that a message waiting between two works names is the rule a restart reads" {
    try checkRuleWaitingBetweenWorks(true);
    try checkRuleWaitingBetweenWorks(false);
}

test "a user's stop drops the parent's messages waiting for a subagent, and its report says how many" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "next" } }, "call-2", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after that" } }, "call-3", null);
    const child_id = try reviewerId(runtime, arena);
    // Esc on its screen: the waiting messages go first, then the turn.
    runtime.userStopped(child_id, 0);
    try runtime.managed.cancel(child_id);
    try waitUntilQuiet(runtime);

    // Neither waiting message ran, and the cancelled work's report counts them.
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    const line = fixture.reports.items[0];
    try std.testing.expect(std.mem.startsWith(u8, line, "reviewer call-1 "));
    try std.testing.expect(std.mem.find(u8, line, " cancelled ") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, " dropped=2"));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
    // It says who stopped it, so the parent needn't guess.
    try std.testing.expectEqual(child_state.EndFacts{ .cause = .user_stop }, fixture.ends.items[0]);
    try std.testing.expect(std.mem.find(u8, line, "The user stopped its turn before it finished.") != null);
}

test "a work fx's quit cancels says so in its report" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    runtime.noteQuitting();
    try runtime.managed.cancel(child_id);
    try waitUntilQuiet(runtime);

    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expectEqual(child_state.EndFacts{ .cause = .fx_quit }, fixture.ends.items[0]);
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], " cancelled fx quit before it finished.") != null);
    // The log keeps the cause for a report posted after a restart.
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(arena);
    try std.testing.expectEqual(child_state.EndFacts{ .cause = .fx_quit }, registry.findPersistent("reviewer").?.last_end);
}

test "a user's stop of a work that owes no report tells the parent of its dropped messages" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working", .report = "never" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "next" } }, "call-2", null);
    const child_id = try reviewerId(runtime, arena);
    runtime.userStopped(child_id, 0);
    try runtime.managed.cancel(child_id);
    try waitUntilQuiet(runtime);

    // A notice: no work to take, so no call and no work id.
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expectEqualStrings(
        "reviewer   cancelled The user stopped it, and 1 of your messages waiting for it were dropped. dropped=1",
        fixture.reports.items[0],
    );
}

test "a user's close of a turn that had returned tells the parent it was closed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    RunHeld.arm();
    defer end_test_controls.test_hold_run = null;
    defer RunHeld.release();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .report = "never" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    fixture.release.set(io_mod.getIo());
    try RunHeld.first.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expect(closed.stopped);
    RunHeld.release();
    try waitUntilQuiet(runtime);
    try waitForSlotEnd(runtime, child_id);

    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[0], "The user closed it, and 1 of your messages waiting for it were dropped.");
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], "The user stopped it") == null);
}

test "a user's close of a turn that had returned names the close in the report it owes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    RunHeld.arm();
    defer end_test_controls.test_hold_run = null;
    defer RunHeld.release();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    fixture.release.set(io_mod.getIo());
    try RunHeld.first.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expect(closed.stopped);
    RunHeld.release();
    try waitUntilQuiet(runtime);
    try waitForSlotEnd(runtime, child_id);

    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[0], " completed ");
    try expectBodyHas(fixture.reports.items[0], "dropped=1");
    try std.testing.expectEqual(@as(usize, 1), fixture.ends.items.len);
    try std.testing.expectEqual(@as(?child_state.Cause, .user_close), fixture.ends.items[0].cause);
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], "The user stopped it") == null);
}

test "a turn the user starts on an idle subagent is a work, and reports its reply under every_turn" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working", .report = "every_turn" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    const child_id = try reviewerId(runtime, arena);

    try std.testing.expectEqual(@as(?reports.StartedBy, null), runtime.turnStartedBy(child_id));
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    // A message the child sends now comes from the user's turn.
    try std.testing.expectEqual(@as(?reports.StartedBy, .user), runtime.turnStartedBy(child_id));
    {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try runtime.managed.state_store.load(arena);
        const child = registry.findPersistent("reviewer").?;
        try std.testing.expectEqual(child_state.Phase.running, child.phase);
        try std.testing.expectEqualStrings(work_id, child.active.?.id);
    }
    // A second turn can't open while this one is open.
    try std.testing.expect(runtime.beginUserWork(alloc, child_id, null, null) == null);
    runtime.endUserWork(child_id, work_id, .completed, "USER_TURN_REPLY");
    try std.testing.expectEqual(@as(?reports.StartedBy, null), runtime.turnStartedBy(child_id));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    const line = fixture.reports.items[1];
    try std.testing.expect(std.mem.find(u8, line, work_id) != null);
    try std.testing.expect(std.mem.endsWith(u8, line, " completed USER_TURN_REPLY"));
    try std.testing.expect(!runtime.anyWorking());
    // The parent learns the user started it, not the parent.
    try std.testing.expectEqual(reports.StartedBy.parent, fixture.ends.items[0].started_by);
    try std.testing.expectEqual(child_state.EndFacts{ .started_by = .user }, fixture.ends.items[1]);
}

test "a parent's message that joined a turn that failed runs as the child's next work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .fail_first = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);

    // The failed work reports, and the message it never took runs after it.
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], " failed ") != null);
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], " completed DONE also this"));
}

// Main was told the message joined the turn. When the host cannot queue it
// again, main must hear that it never ran, as a failed start does.
test "a message that joined a turn and could not be queued again is reported as failed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .fail_first = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    start_test_controls.test_fail_leftover_at = 0;
    defer start_test_controls.test_fail_leftover_at = null;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);

    // The turn failed without reading the message, and the message could not
    // be queued again: it never ran, and the report says so.
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    var failed_report = false;
    for (fixture.reports.items) |line| {
        if (std.mem.find(u8, line, "could not start the work your message made: fx ran out of memory. It never ran. Send the message again if it is still needed.") != null and std.mem.find(u8, line, " failed ") != null) failed_report = true;
    }
    try std.testing.expect(failed_report);
    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try expectBodyHas(status, "reviewer: idle");
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-4", null);
    try expectBodyHas(again, "Sent to reviewer");
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
}

// The worker lost a message that joined the turn before the host got it. Main was
// told it joined, so it hears that it never ran, as a failed start does; the
// message that did reach the host still runs.
test "a message that joined a turn and was lost before the host got it is reported as failed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted_worker = worker_runtime.WorkerRuntime{};
    defer hosted_worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .fail_first = true, .hosted = &hosted_worker };
    defer fixture.deinit();
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    // A second message that the worker lost before the host got it.
    hosted_worker.lost_parent_steering = 1;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);

    var lost_report = false;
    for (fixture.reports.items) |line| {
        if (std.mem.find(u8, line, "could not start the work your message made: fx ran out of memory. It never ran. Send the message again if it is still needed.") != null) lost_report = true;
    }
    try std.testing.expect(lost_report);
    // Three reports: the first run's failed end, the lost message's failed start,
    // and the second run's completion, which runs the message that did reach the host.
    try std.testing.expectEqual(@as(usize, 3), fixture.reportCount());
}

test "a work whose turn the child's worker refuses for fx's restart tells its parent that cause and that the message never ran, after the restart too" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const refused = "failed The subagent could not start the work your message made: fx is restarting for an upgrade. It never ran. Send the message again if it is still needed.";
    {
        var hosted_worker = worker_runtime.WorkerRuntime{};
        defer hosted_worker.deinit(alloc);
        var fixture = MailboxFixture{ .refuses_for_restart = true, .hosted = &hosted_worker };
        defer fixture.deinit();
        const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();

        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "start" } }, "call-1", null);
        try waitUntilQuiet(runtime);
        try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
        try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], refused) != null);
        try std.testing.expectEqual(@as(usize, 0), fixture.begun.load(.seq_cst));
    }

    // fx restarts before main reads the report, as it does once every turn
    // has stopped. The next host posts it again from the log, with the same
    // cause, and not as a failure whose reason is lost.
    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{};
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };
    runtime2.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 1), fixture2.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture2.reports.items[0], refused) != null);
}

test "an open tells the user once of a child whose saved lines fx can't read, wakes no model, and keeps the others" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const digest = "abababababababababababababababababababababababababababababababab";
    try parent.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = "1786460757753-writer", .work_id = "w1", .data = "{\"agent\":\"writer\",\"fingerprint\":\"" ++ digest ++ "\"}" } },
        .{ .finished = .{ .child = "1786460757753-writer", .work_id = "w1", .outcome = .ok, .data = null } },
        .{ .spawned = .{ .child = "1786460757753-reviewer", .work_id = "w2", .data = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ digest ++ "\",\"permission_mode\":5}" } },
        .{ .finished = .{ .child = "1786460757753-reviewer", .work_id = "w2", .outcome = .ok, .data = null } },
    });
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-unread.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    var children = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try Runtime.create(alloc, &children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime.deinit();
    runtime.report_sink = .{ .context = &fixture, .post_fn = MailboxFixture.post };
    const Told = struct {
        texts: std.ArrayList([]u8) = .empty,
        fn emit(context: ?*anyopaque, text: []const u8) void {
            const told: *@This() = @ptrCast(@alignCast(context.?));
            const copy = std.testing.allocator.dupe(u8, text) catch return;
            told.texts.append(std.testing.allocator, copy) catch std.testing.allocator.free(copy);
        }
    };
    var told: Told = .{};
    defer {
        for (told.texts.items) |text| alloc.free(text);
        told.texts.deinit(alloc);
    }
    parent.store.notice = .{ .context = &told, .emit = Told.emit };
    runtime.resumeReports(parent.parent);
    // The user hears it as a session notice that names the child. No report
    // goes to the parent's mailbox, so no turn starts.
    try std.testing.expectEqual(@as(usize, 1), told.texts.items.len);
    try std.testing.expectEqualStrings("fx can't read what this session's log saved for its subagent reviewer (1786460757753-reviewer), so it left that subagent out. That subagent's own log is still saved.", told.texts.items[0]);
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    // The trace names what was left out and why.
    const trace = try readTraceFile(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "child left out child=1786460757753-reviewer agent=reviewer work_id=w2 err=InvalidState") != null);
    try std.testing.expect(std.mem.find(u8, trace, "child left out child=1786460757753-writer") == null);
    try std.testing.expect(std.mem.find(u8, trace, "unread notice shown child=1786460757753-reviewer") != null);
    // Once per open.
    runtime.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 1), told.texts.items.len);
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    // The writer is still the parent's.
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("writer", registry.children[0].agentName().?);
}

test "an open whose report lines a damaged line hides posts no report and tells the user once" {
    const alloc = std.testing.allocator;
    const digest = "abababababababababababababababababababababababababababababababab";
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try parent.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = "1786460757753-reviewer", .work_id = "w1", .data = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ digest ++ "\",\"report\":\"final\"}" } },
        .{ .finished = .{ .child = "1786460757753-reviewer", .work_id = "w1", .outcome = .ok, .data = "{\"report\":true}" } },
    });
    // The compaction's snapshot lets the next open skip the damaged line
    // behind it (D37).
    try parent.parent.commitCompaction(.{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 }, false, null);
    const id = try alloc.dupe(u8, parent.parent.id());
    defer alloc.free(id);
    parent.parent.close();
    {
        const io = io_mod.getIo();
        const path = try alloc.print(".fx/sessions/v2/{s}/log.jsonl", .{id});
        defer alloc.free(path);
        const bytes = try parent.tmp.dir.readFileAlloc(io, path, alloc, .limited(1 << 24));
        defer alloc.free(bytes);
        // The first turn's prompt, behind the snapshot.
        const at = std.mem.find(u8, bytes, "\"text\":\"delegate\"") orelse return error.TestUnexpectedResult;
        bytes[at + 9] ^= 0x01;
        try parent.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }
    parent.parent = try session_adapter.Session.resumeSession(alloc, &parent.store, .{ .id = id }, parent.home, .ask);

    var children = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try Runtime.create(alloc, &children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime.deinit();
    runtime.report_sink = .{ .context = &fixture, .post_fn = MailboxFixture.post };
    const Told = struct {
        texts: std.ArrayList([]u8) = .empty,
        fn emit(context: ?*anyopaque, text: []const u8) void {
            const told: *@This() = @ptrCast(@alignCast(context.?));
            const copy = std.testing.allocator.dupe(u8, text) catch return;
            told.texts.append(std.testing.allocator, copy) catch std.testing.allocator.free(copy);
        }
    };
    var told: Told = .{};
    defer {
        for (told.texts.items) |text| alloc.free(text);
        told.texts.deinit(alloc);
    }
    parent.store.notice = .{ .context = &told, .emit = Told.emit };
    runtime.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    try std.testing.expectEqual(@as(usize, 1), told.texts.items.len);
    try std.testing.expectEqualStrings(reports_unread_notice, told.texts.items[0]);
    // Once per open.
    runtime.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 1), told.texts.items.len);
}

test "an open that leaves out more children than its notice lines names the first ones and counts the rest in one line" {
    const alloc = std.testing.allocator;
    const digest = "abababababababababababababababababababababababababababababababab";
    // How many children fx can't read, beside a writer it can: as many as
    // the lines hold, one more, the first count that needs the count line,
    // and two more.
    for ([_]usize{ max_unread_notices, max_unread_notices + 1, max_unread_notices + 2 }) |count| {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var lines: std.ArrayList(session_adapter.ChildLine) = .empty;
        try lines.append(arena, .{ .spawned = .{ .child = "1786460757753-writer", .work_id = "w0", .data = "{\"agent\":\"writer\",\"fingerprint\":\"" ++ digest ++ "\"}" } });
        try lines.append(arena, .{ .finished = .{ .child = "1786460757753-writer", .work_id = "w0", .outcome = .ok } });
        for (0..count) |i| {
            const child = try arena.print("1786460757753-reviewer{d}", .{i});
            const work_id = try arena.print("w{d}", .{i + 1});
            const data = try arena.print("{{\"agent\":\"reviewer{d}\",\"fingerprint\":\"{s}\",\"permission_mode\":5}}", .{ i, digest });
            try lines.append(arena, .{ .spawned = .{ .child = child, .work_id = work_id, .data = data } });
            try lines.append(arena, .{ .finished = .{ .child = child, .work_id = work_id, .outcome = .ok } });
        }
        try parent.parent.appendChildLines(lines.items);
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-unread.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, trace_path);
        var children = child_state.V2Children.init(alloc, parent.parent, parent.home);
        defer children.deinit();
        var fixture = MailboxFixture{};
        defer fixture.deinit();
        const runtime = try Runtime.create(alloc, &children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
        defer runtime.deinit();
        runtime.report_sink = .{ .context = &fixture, .post_fn = MailboxFixture.post };
        const Told = struct {
            texts: std.ArrayList([]u8) = .empty,
            fn emit(context: ?*anyopaque, text: []const u8) void {
                const told: *@This() = @ptrCast(@alignCast(context.?));
                const copy = std.testing.allocator.dupe(u8, text) catch return;
                told.texts.append(std.testing.allocator, copy) catch std.testing.allocator.free(copy);
            }
        };
        var told: Told = .{};
        defer {
            for (told.texts.items) |text| alloc.free(text);
            told.texts.deinit(alloc);
        }
        parent.store.notice = .{ .context = &told, .emit = Told.emit };
        runtime.resumeReports(parent.parent);

        // The user hears of every child left out in at most this many lines:
        // the first ones by name, then one that counts the rest.
        try std.testing.expectEqual(@as(usize, max_unread_notices), told.texts.items.len);
        const named = if (count == max_unread_notices) count else max_unread_notices - 1;
        for (told.texts.items[0..named], 0..) |text, i| {
            const expected = try arena.print("fx can't read what this session's log saved for its subagent reviewer{d} (1786460757753-reviewer{d}), so it left that subagent out. That subagent's own log is still saved.", .{ i, i });
            try std.testing.expectEqualStrings(expected, text);
        }
        const trace = try readTraceFile(alloc, trace_path);
        defer alloc.free(trace);
        if (named < count) {
            const rest = count - named;
            const counted = try arena.print("fx can't read what this session's log saved for {d} more of its subagents, so it left them out too. Their own logs are still saved.", .{rest});
            try std.testing.expectEqualStrings(counted, told.texts.items[named]);
            const traced = try arena.print("unread notice counted children={d}", .{rest});
            try std.testing.expect(std.mem.find(u8, trace, traced) != null);
        } else try std.testing.expect(std.mem.find(u8, trace, "unread notice counted") == null);
        // The trace still names each child the load left out.
        for (0..count) |i| {
            const left_out = try arena.print("child left out child=1786460757753-reviewer{d} ", .{i});
            try std.testing.expect(std.mem.find(u8, trace, left_out) != null);
        }
        try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
        // The writer is still the parent's.
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try runtime.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), registry.children.len);
        try std.testing.expectEqualStrings("writer", registry.children[0].agentName().?);
    }
}

test "the notice of a child left out names it, or gives its id when it has no name" {
    const alloc = std.testing.allocator;
    const unnamed = try unreadNotice(alloc, .{ .id = @constCast("c1"), .agent = null });
    defer alloc.free(unnamed);
    try std.testing.expectEqualStrings("fx can't read what this session's log saved for one of its subagents (c1), so it left that subagent out. That subagent's own log is still saved.", unnamed);
}

// The restart's exit can come between the main loop's refusal of the run and
// the slot thread's end of the work: the quit's teardown then sets the cancel
// before the slot sees the refusal. The work still ends as the refusal, and
// main hears the restart's cause after the relaunch, not the quit's.
test "a start the child's worker refused for fx's restart keeps that cause when fx's quit begins before its end is saved" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const refused = "failed The subagent could not start the work your message made: fx is restarting for an upgrade. It never ran. Send the message again if it is still needed.";
    {
        var hosted_worker = worker_runtime.WorkerRuntime{};
        defer hosted_worker.deinit(alloc);
        var fixture = MailboxFixture{ .refuses_for_restart = true, .refuses_once_cancelled = true, .hosted = &hosted_worker };
        defer fixture.deinit();
        const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "start" } }, "call-1", null);
        try fixture.refusing.waitTimeout(io_mod.getIo(), test_wait_limit);
        runtime.noteQuitting();
        runtime.deinit();
        try std.testing.expect(fixture.refused_after_cancel.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), fixture.begun.load(.seq_cst));
    }

    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{};
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };
    runtime2.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 1), fixture2.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture2.reports.items[0], refused) != null);
}

// A start can fail after its turn took the work's messages, for a cause other
// than fx's restart, such as a session that does not attach. Until the slot
// saves that end the start is still in flight, and fx's restart, which exits
// only once no start is (`src/core/app/app_agents_runtime.zig` anyTurnBusy),
// cannot quit first and save the work as interrupted
// (`tests/tla/recovery/RestartWait.tla` NoStartLostAtExit).
test "a hosted start that fails for another cause stays in flight until its end is saved, so fx's restart cannot save it as interrupted" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var in_flight_after_failure = false;
    {
        var hosted_worker = worker_runtime.WorkerRuntime{};
        defer hosted_worker.deinit(alloc);
        var fixture = MailboxFixture{ .start_fails = true, .hosted = &hosted_worker };
        defer fixture.deinit();
        const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "start" } }, "call-1", null);
        try fixture.start_failing.waitTimeout(io_mod.getIo(), test_wait_limit);
        // The restart's main loop reads this each tick and exits once it is
        // false, as this test does.
        in_flight_after_failure = runtime.startInFlight();
        if (in_flight_after_failure) {
            hosted_worker.nudgeWaiter();
            try waitUntilQuiet(runtime);
        }
        runtime.noteQuitting();
        runtime.deinit();
        try std.testing.expectEqual(@as(usize, 0), fixture.begun.load(.seq_cst));
    }

    // The next launch reads the work's saved end.
    var children2 = child_state.V2Children.init(alloc, parent.parent, parent.home);
    defer children2.deinit();
    var fixture2 = MailboxFixture{};
    defer fixture2.deinit();
    const runtime2 = try Runtime.create(alloc, &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    defer runtime2.deinit();
    runtime2.report_sink = .{ .context = &fixture2, .post_fn = MailboxFixture.post };
    runtime2.resumeReports(parent.parent);
    try std.testing.expectEqual(@as(usize, 1), fixture2.reportCount());
    // "agent call_id work_id outcome output"; a resumed report has no call id.
    var fields = std.mem.splitScalar(u8, fixture2.reports.items[0], ' ');
    for (0..3) |_| _ = fields.next();
    try std.testing.expectEqualStrings("failed", fields.next() orelse "");
    try std.testing.expect(in_flight_after_failure);
}

// Two messages joined the turn and only the second cannot be queued again: the
// first runs as the next work, and only the second is reported as failed.
test "only the leftover that could not be queued again is reported as failed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .fail_first = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const first = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first steer" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, first, "Sent into the subagent's running turn") != null);
    const second = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second steer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, second, "Sent into the subagent's running turn") != null);
    start_test_controls.test_fail_leftover_at = 1;
    defer start_test_controls.test_fail_leftover_at = null;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);

    var failed_reports: usize = 0;
    var ran_first = false;
    for (fixture.reports.items) |line| {
        if (std.mem.find(u8, line, "could not start the work") != null) failed_reports += 1;
        if (std.mem.endsWith(u8, line, " completed DONE first steer")) ran_first = true;
    }
    try std.testing.expectEqual(@as(usize, 1), failed_reports);
    try std.testing.expect(ran_first);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
}

test "the parent's stop drops a message that joined the turn it stops" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
}

test "the parent's stop ends a turn the user started on the child's screen, which owes no report" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working", .report = "every_turn" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    const child_id = try reviewerId(runtime, arena);
    // The user's turn runs on the child's own worker.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(5));
    const work_id = runtime.beginUserWork(alloc, child_id, &worker, 5).?;
    defer alloc.free(work_id);

    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended") != null);
    try std.testing.expect(worker.isCancelRequested());
    runtime.endUserWork(child_id, work_id, .cancelled, "");
    // Under every_turn the user's turn would report, but the parent's own stop answers it.
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expect(!runtime.anyWorking());
}

test "the parent's stop of a running turn the user typed, while another prompt waits behind it, stops the running turn and not the waiting one (R2.4, D108)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try worker.admitInteractivePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "typed on the child's screen"),
        .images = &.{},
        .model = try alloc.dupe(u8, "model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
        .turn_id = 21,
    });
    // `tests/tla/subagent/TurnStop.tla` StopOnlyItsTurn: the child's worker
    // took the person's prompt, and the child's own child's report waits
    // behind it.
    const taken = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, taken);
    try worker.postMail(alloc, .{
        .author = .child,
        .prompt = try alloc.dupe(u8, "a report"),
        .images = &.{},
        .model = try alloc.dupe(u8, "model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
        .turn_id = 22,
    });
    const work_id = runtime.beginUserWork(alloc, child_id, &worker, 21).?;
    defer alloc.free(work_id);

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null);
    // The running turn is the one stopped.
    try std.testing.expect(worker.isCancelRequested());
    try std.testing.expect(worker.turn_marks.requested(21) and !worker.turn_marks.requested(22));
    worker.finishProcessing();
    runtime.endUserWork(child_id, work_id, .cancelled, "");
    // The report's turn is not the stopped work's.
    const report = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, report);
    try std.testing.expect(!worker.isCancelRequested());
    worker.finishProcessing();
}

test "the parent's stop of a turn the user typed on the child's screen, before the child's worker takes it, stops that turn from its start (R2.4, D108)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    // The user's text is queued on the child's own worker, and its work
    // opens; the worker has not taken it yet.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try worker.admitInteractivePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "typed on the child's screen"),
        .images = &.{},
        .model = try alloc.dupe(u8, "model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
        .turn_id = 31,
    });
    const work_id = runtime.beginUserWork(alloc, child_id, &worker, 31).?;
    defer alloc.free(work_id);

    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer") != null);
    const taken = (try worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
    defer worker_runtime.freeWorkItem(alloc, taken);
    // Cancelled from its first step, and its log keeps the stop.
    try std.testing.expect(worker.isCancelRequested());
    try std.testing.expect(worker.turn_marks.requested(31));
    worker.finishProcessing();
    runtime.endUserWork(child_id, work_id, .cancelled, "");
}

test "a turn the child's own child woke while the parent's work ended opens as that work ends, and reports" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    // The parent's work still holds the child, so the woken turn's work waits.
    const work_id = runtime.beginTurnWork(alloc, child_id, .child, null, null).?;
    defer alloc.free(work_id);
    try std.testing.expect(runtime.beginTurnWork(alloc, child_id, .child, null, null) == null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after" } }, "call-2", null);
    fixture.release.set(io_mod.getIo());
    try waitForActiveWork(runtime, arena, child_id, work_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));

    runtime.endUserWork(child_id, work_id, .completed, "WOKEN_REPLY");
    try waitUntilQuiet(runtime);
    // The parent's work, the woken turn, then the message that waited for it.
    try std.testing.expectEqual(@as(usize, 3), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], " completed WOKEN_REPLY"));
    try std.testing.expectEqual(child_state.EndFacts{ .started_by = .child }, fixture.ends.items[1]);
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[2], " completed DONE after"));
}

test "a woken turn that ends before its work could open still finishes and reports" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginTurnWork(alloc, child_id, .user, null, null).?;
    defer alloc.free(work_id);
    // The user's turn fails before the parent's work lets go of the child.
    runtime.endUserWork(child_id, work_id, .failed, "");
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], work_id) != null);
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], " failed ") != null);
}

test "a user's turn under the final rule reports only when it fails" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const done = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(done);
    runtime.endUserWork(child_id, done, .completed, "fine");
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    const failed = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(failed);
    runtime.endUserWork(child_id, failed, .failed, "");
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], " failed ") != null);
}

test "a parent's message while the user's turn runs waits for it, then starts" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));

    runtime.endUserWork(child_id, work_id, .completed, "");
    try waitForRuns(&fixture, 2);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], "DONE after the user") != null);
}

test "messages waiting for a busy subagent are taken into its next turn as one work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "third" } }, "call-3", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);

    // Two works, not three: the second took in the third.
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], "DONE second\n\nthird") != null);
    try std.testing.expectEqual(@as(usize, 0), runtime.work_calls.items.len);
}

test "a work that ends after its tree closed owes no report and posts none" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    runtime.closeTree();
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expect(!registry.children[0].last_report_owed);
}

test "a closed tree's teardown ends a running work cancelled, so a reopen has no report to post" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    runtime.closeTree();
    runtime.deinit();
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    // The finish owes nothing, so it is saved without data. Only a cancelled
    // one reads that way on reopen: an interrupted one reads as crash repair,
    // which owes a report.
    const lines = try parent.parent.reportLines(arena);
    var finishes: usize = 0;
    for (lines) |line| switch (line) {
        .finished => |finished| {
            finishes += 1;
            try std.testing.expectEqual(session_adapter.ChildOutcome.cancelled, finished.outcome);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), finishes);
    try std.testing.expectEqual(@as(usize, 0), (try reports.pendingReports(arena, lines)).len);
}

test "a quit's teardown ends a running work interrupted, and a reopen posts its report" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], " interrupted fx stopped before it finished.") != null);
    const lines = try parent.parent.reportLines(arena);
    const pending = try reports.pendingReports(arena, lines);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqual(child_state.Outcome.interrupted, pending[0].outcome);
}

test "stop ends a subagent's turn without a report and drops what waits for it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended, and the message waiting for it was dropped.") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    const child = registry.findPersistent("reviewer").?;
    try std.testing.expectEqual(child_state.Outcome.cancelled, child.last_outcome.?);
    try std.testing.expect(!child.last_report_owed);
    // The app reads it from the list, to say the subagent was stopped.
    const listing = try runtime.listChildren(alloc);
    defer Runtime.freeChildListing(alloc, listing);
    try std.testing.expectEqual(@as(usize, 1), listing.len);
    try std.testing.expectEqual(@as(?child_state.Outcome, .cancelled), listing[0].last_outcome);
    const again = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, again, "reviewer was not working.") != null);
    const missing = try callTool(runtime, arena, .{ .stop = .{ .agent = "nobody" } }, "call-5", null);
    try std.testing.expect(std.mem.find(u8, missing, "child_unavailable") != null);
}

test "trace children show each subagent's work phase, last outcome, and closing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    {
        const traced = (try runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 0), traced.len);
    }
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    {
        const traced = (try runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 1), traced.len);
        try std.testing.expectEqualStrings(child_id, traced[0].id);
        try std.testing.expectEqual(child_state.Phase.running, traced[0].phase);
        try std.testing.expect(traced[0].last_outcome == null);
        try std.testing.expectEqualStrings("", traced[0].last_failure);
        try std.testing.expect(!traced[0].closing);
    }
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null);
    try waitUntilQuiet(runtime);
    {
        const traced = (try runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 1), traced.len);
        try std.testing.expectEqual(child_state.Phase.idle, traced[0].phase);
        try std.testing.expectEqual(child_state.Outcome.cancelled, traced[0].last_outcome.?);
        try std.testing.expect(!traced[0].closing);
    }
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-3", null);
    try waitForRuns(&fixture, 2);
    _ = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-4", null);
    {
        // The list drops a closing subagent at once; the trace keeps it,
        // marked, until it is gone from the registry.
        const traced = (try runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expect(traced.len <= 1);
        if (traced.len == 1) try std.testing.expect(traced[0].closing);
    }
    try waitUntilQuiet(runtime);
    try waitUntilClosed(runtime, child_id);
    const taken = try runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    {
        const traced = (try runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 0), traced.len);
    }
}

/// Holds the thread that settles a close just before it writes the close,
/// until a test lets it go, so the test can look at the host while the close
/// is not written yet (`close_test_controls`).
const CloseHold = struct {
    var settles = std.atomic.Value(u32).init(0);
    var reached: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm(write_error: ?anyerror) void {
        settles.store(0, .seq_cst);
        reached = .unset;
        go = .unset;
        close_test_controls.test_write_error = write_error;
        close_test_controls.test_hold = hold;
    }

    /// Lets a held thread go, and stops holding.
    fn disarm() void {
        close_test_controls.test_hold = null;
        close_test_controls.test_write_error = null;
        go.set(io_mod.getIo());
    }

    /// Holds the first close's write; a later close's goes straight on.
    fn hold(_: []const u8) void {
        if (settles.fetchAdd(1, .seq_cst) != 0) return;
        reached.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }
};

/// A working subagent `reviewer` that its parent has closed, with its close
/// held just before the write: the child is closing and the registry still
/// holds it. Initialized in place, since the host points into it.
const ClosingSubagent = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    fixture: MailboxFixture,
    runtime: *Runtime,
    child_id: []const u8,
    /// Set by a test that leaves a thread of the host blocked for good: the
    /// host is not torn down, since that would wait for the thread.
    abandoned: bool = false,

    fn init(self: *ClosingSubagent, alloc: Allocator, write_error: ?anyerror) !void {
        self.* = .{ .arena_state = .init(alloc), .parent = undefined, .fixture = .{ .hold = true }, .runtime = undefined, .child_id = undefined };
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        const arena = self.arena_state.allocator();
        _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        try waitForRuns(&self.fixture, 1);
        self.child_id = try reviewerId(self.runtime, arena);
        CloseHold.arm(write_error);
        errdefer CloseHold.disarm();
        _ = try callTool(self.runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-2", null);
        if (!testing_event.setInTime(&CloseHold.reached)) return error.Timeout;
    }

    fn deinit(self: *ClosingSubagent) void {
        CloseHold.disarm();
        if (!self.abandoned) {
            self.runtime.deinit();
            self.fixture.deinit();
            self.parent.deinit();
        }
        self.arena_state.deinit();
    }

    /// Lets the held close go on, and waits until the registry has dropped
    /// the child.
    fn letCloseGo(self: *ClosingSubagent) !void {
        CloseHold.go.set(io_mod.getIo());
        try waitUntilClosed(self.runtime, self.child_id);
    }
};

/// One message to `reviewer` made on a thread of its own, so a call that
/// blocks fails its test instead of hanging it.
const MessageToClosing = struct {
    runtime: *Runtime,
    answer: ?[]u8 = null,
    returned: std.Io.Event = .unset,

    fn run(self: *MessageToClosing) void {
        defer self.returned.set(io_mod.getIo());
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const body = callTool(self.runtime, arena_state.allocator(), .{ .message = .{ .agent = "reviewer", .message = "after the close" } }, "call-3", null) catch |err| {
            self.answer = std.testing.allocator.print("error {s}", .{@errorName(err)}) catch null;
            return;
        };
        self.answer = std.testing.allocator.dupe(u8, body) catch null;
    }
};

test "a test build holds and fails a close's write only through its hooks" {
    // Without a hook a hold returns at once and no write fails.
    close_test_controls.holdWrite("child");
    try std.testing.expect(close_test_controls.failedWrite() == null);
}

test "a subagent whose close is not written yet stays out of the list and marked in the trace" {
    const alloc = std.testing.allocator;
    var closing: ClosingSubagent = undefined;
    try closing.init(alloc, null);
    defer closing.deinit();

    // The work has ended and the registry still holds the child; the list
    // and the trace say it is closing, as they did while its work ended.
    // The app has taken the child to drop its agent, and its next sync of the
    // agent list adds an agent for every child this lists
    // (`syncChildList` in `src/core/app/app_agents_runtime.zig`): a child
    // listed now would come back as an agent that no close drops again.
    const taken = try closing.runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    {
        const listing = try closing.runtime.listChildren(alloc);
        defer Runtime.freeChildListing(alloc, listing);
        try std.testing.expectEqual(@as(usize, 0), listing.len);
    }
    {
        const traced = (try closing.runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 1), traced.len);
        try std.testing.expectEqualStrings(closing.child_id, traced[0].id);
        try std.testing.expect(traced[0].closing);
    }
    try closing.letCloseGo();
    {
        const traced = (try closing.runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 0), traced.len);
    }
}

test "a message to a subagent whose close is not written yet is refused with child_closing and does not block" {
    const alloc = std.testing.allocator;
    var closing: ClosingSubagent = undefined;
    try closing.init(alloc, null);
    defer closing.deinit();

    var message = MessageToClosing{ .runtime = closing.runtime };
    const thread = try std.Thread.spawn(.{}, MessageToClosing.run, .{&message});
    if (!testing_event.setInTime(&message.returned)) {
        // The call holds the host's admission lock and waits for the slot,
        // which waits for that lock: neither goes on, so the host is left.
        closing.abandoned = true;
        thread.detach();
        return error.MessageBlocked;
    }
    thread.join();
    defer if (message.answer) |text| alloc.free(text);
    try std.testing.expect(message.answer != null);
    try std.testing.expect(std.mem.find(u8, message.answer.?, "child_closing") != null);
    // No turn started for the closed subagent.
    try std.testing.expectEqual(@as(usize, 1), closing.fixture.runs.load(.seq_cst));
    try closing.letCloseGo();
}

test "a second close while the first is not written yet answers that it is closing, and the close is written once" {
    const alloc = std.testing.allocator;
    var closing: ClosingSubagent = undefined;
    try closing.init(alloc, null);
    defer closing.deinit();

    const second = (try closing.runtime.closeChild(closing.child_id, .parent)).?;
    // It ended nothing and dropped nothing: the first close did.
    try std.testing.expect(!second.stopped);
    try std.testing.expectEqual(@as(usize, 0), second.dropped);
    try closing.letCloseGo();
    try std.testing.expectEqual(@as(u32, 1), CloseHold.settles.load(.seq_cst));
    // The app drops the agent once.
    const taken = try closing.runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqualStrings(closing.child_id, taken[0]);
}

test "a settle of a close that is being written leaves the write to the thread that has it" {
    const alloc = std.testing.allocator;
    var closing: ClosingSubagent = undefined;
    try closing.init(alloc, null);
    defer closing.deinit();

    // Asked again while the first writes, it answers and writes nothing.
    try std.testing.expect(closing.runtime.settleClose(closing.child_id));
    try std.testing.expectEqual(@as(u32, 1), CloseHold.settles.load(.seq_cst));
    {
        var lock = closing.runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try closing.runtime.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expect(registry.findById(closing.child_id) != null);
    }
    try closing.letCloseGo();
}

test "a close whose write fails keeps the subagent closing until then, and lists it again" {
    const alloc = std.testing.allocator;
    var closing: ClosingSubagent = undefined;
    try closing.init(alloc, error.ChildBusy);
    defer closing.deinit();

    {
        const listing = try closing.runtime.listChildren(alloc);
        defer Runtime.freeChildListing(alloc, listing);
        try std.testing.expectEqual(@as(usize, 0), listing.len);
    }
    CloseHold.go.set(io_mod.getIo());
    // The write failed: the child is no longer closing, and the registry
    // still holds it.
    try waitForClose(closing.runtime, closing.child_id, .ended);
    {
        const listing = try closing.runtime.listChildren(alloc);
        defer Runtime.freeChildListing(alloc, listing);
        try std.testing.expectEqual(@as(usize, 1), listing.len);
    }
    {
        const traced = (try closing.runtime.tryTraceChildren(alloc)).?;
        defer Runtime.freeTraceChildren(alloc, traced);
        try std.testing.expectEqual(@as(usize, 1), traced.len);
        try std.testing.expect(!traced[0].closing);
    }
    // The app keeps the agent: nothing of this child is left to drop.
    try std.testing.expect(!closing.runtime.hasClosed());
    try std.testing.expectEqual(@as(usize, 0), (try closing.runtime.takeClosed(alloc)).len);
    // A later close goes through.
    close_test_controls.test_write_error = null;
    try std.testing.expect((try closing.runtime.closeChild(closing.child_id, .parent)) != null);
    try waitUntilClosed(closing.runtime, closing.child_id);
}

test "the parent's close ends a working subagent's turn without a report and removes it for good" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    const child_id = try reviewerId(runtime, arena);
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, closed, "Closed reviewer, ending its turn. The message waiting for it was dropped. A later message to reviewer starts a new one.") != null);
    // Closing, it is gone from the list already.
    const listing = try runtime.listChildren(alloc);
    defer Runtime.freeChildListing(alloc, listing);
    try std.testing.expectEqual(@as(usize, 0), listing.len);
    try waitUntilQuiet(runtime);
    try waitUntilClosed(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    {
        var registry = try runtime.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expect(registry.findById(child_id) == null);
    }
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, status, "No subagents yet.") != null);
    // The app takes the child once, to drop its agent.
    const taken = try runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqualStrings(child_id, taken[0]);
    try std.testing.expectEqual(@as(usize, 0), (try runtime.takeClosed(alloc)).len);
    const missing = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-5", null);
    try std.testing.expect(std.mem.find(u8, missing, "child_unavailable") != null);
}

test "the user's close of a working subagent reports that the user closed it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expect(closed.stopped);
    try waitUntilQuiet(runtime);
    try waitUntilClosed(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expectEqual(child_state.EndFacts{ .cause = .user_close }, fixture.ends.items[0]);
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[0], "The user closed it before it finished.") != null);
    try std.testing.expect(std.mem.startsWith(u8, fixture.reports.items[0], "reviewer "));
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findById(child_id) == null);
    // Gone from the registry, it keeps its name for a report owed from
    // before its close, as one posted after a restart is.
    try std.testing.expectEqualStrings("reviewer", try runtime.childName(arena, child_id));
    const taken = try runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
}

test "the user's close of a working subagent counts a message its worker lost" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted_worker = worker_runtime.WorkerRuntime{};
    defer hosted_worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .hosted = &hosted_worker };
    defer fixture.deinit();
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    hosted_worker.lost_parent_steering = 1;
    const child_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expect(closed.stopped);
    try waitUntilQuiet(runtime);
    try waitForSlotEnd(runtime, child_id);
    var counted = false;
    for (fixture.reports.items) |line| {
        if (std.mem.find(u8, line, "The user closed it before it finished.") != null and std.mem.find(u8, line, "dropped=1") != null) counted = true;
    }
    try std.testing.expect(counted);
}

test "the user's close tells main how many of its messages waiting for the subagent it dropped" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "waiting" } }, "call-2", null);
    const child_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expectEqual(@as(usize, 1), closed.dropped);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    const report = fixture.reports.items[0];
    try std.testing.expect(std.mem.find(u8, report, "The user closed it before it finished.") != null);
    try std.testing.expect(std.mem.endsWith(u8, report, " dropped=1"));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

/// Whether a report the fixture took says `needle`.
fn reportSays(fixture: *MailboxFixture, needle: []const u8) bool {
    for (fixture.reports.items) |line| {
        if (std.mem.find(u8, line, needle) != null) return true;
    }
    return false;
}

test "a user's close that lands after a subagent's report still tells main what it dropped" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .hold = true, .armed = false });
    defer gap.deinit();

    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1");
    try waitForRuns(&gap.fixture, 1);
    const queued = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2");
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    const child_id = try reviewerId(gap.runtime, gap.arena());

    // The hold sits after the work's report is posted and before the child
    // settles, so the user's close lands in that window.
    gap.arm();
    gap.fixture.release.set(io_mod.getIo());
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;
    try std.testing.expectEqual(@as(usize, 1), gap.fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, gap.fixture.reports.items[0], "DONE first") != null);

    const closed = (try gap.runtime.closeChild(child_id, .user)).?;
    try std.testing.expectEqual(@as(usize, 1), closed.dropped);
    SettleGap.go.set(io_mod.getIo());
    try waitUntilQuiet(gap.runtime);
    try waitForSlotEnd(gap.runtime, child_id);

    try std.testing.expectEqual(@as(usize, 1), gap.fixture.runs.load(.seq_cst));
    try std.testing.expect(reportSays(&gap.fixture, "The user closed it, and 1 of your messages waiting for it were dropped."));
    try std.testing.expectEqual(@as(usize, 0), gap.runtime.user_dropped.items.len);
}

// The hold sits after the host finishes a turn that ended before its work
// opened, with the lock released, and before it settles the child again. A
// close that lands there sees the child busy. The next pass checks for a
// closing child under the same hold that clears the flag, and writes the close
// then, so the close must still be written once the work has settled.
test "a close that lands while a subagent's ended work is settled is still written" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .hold = true, .armed = false });
    defer gap.deinit();
    SettleGap.armInSettle();
    defer SettleGap.disarmInSettle();

    // A user's turn the child took while its work runs. It waits for that work
    // and ends before the work opens, so the host finishes it at the hold.
    const began = try gap.beginTurnWhileFirstWorkRuns();
    const child_id = began.child_id;
    defer std.testing.allocator.free(began.turn);
    gap.runtime.endUserWork(child_id, began.turn, .failed, "");
    gap.fixture.release.set(io_mod.getIo());
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;
    // Two reports are out at the hold: the message's own, and the failed turn's,
    // which the host posted when it finished the turn.
    try std.testing.expectEqual(@as(usize, 2), gap.fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, gap.fixture.reports.items[1], " failed ") != null);

    _ = (try gap.runtime.closeChild(child_id, .parent)).?;
    SettleGap.go.set(io_mod.getIo());
    try waitUntilQuiet(gap.runtime);
    try waitForSlotEnd(gap.runtime, child_id);

    {
        gap.runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer gap.runtime.admission_mutex.unlock(io_mod.getIo());
        try std.testing.expect(gap.runtime.closingIndexLocked(child_id) == null);
    }
    try std.testing.expect(!registryLists(gap.runtime, child_id));

    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-2");
    try waitUntilQuiet(gap.runtime);
    const new_id = try reviewerId(gap.runtime, gap.arena());
    try std.testing.expect(!std.mem.eql(u8, child_id, new_id));
}

// The same window for a user's close. The parent's message that waits for the
// child is dropped by the close, which leaves a note the host must still
// deliver as the notice that main hears.
test "a close that lands while a subagent's ended work is settled is still written for the user's close too" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .hold = true, .armed = false });
    defer gap.deinit();
    SettleGap.armInSettle();
    defer SettleGap.disarmInSettle();

    const began = try gap.beginTurnWhileFirstWorkRuns();
    const child_id = began.child_id;
    defer std.testing.allocator.free(began.turn);
    const queued = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2");
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    gap.runtime.endUserWork(child_id, began.turn, .failed, "");
    gap.fixture.release.set(io_mod.getIo());
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;
    try std.testing.expectEqual(@as(usize, 2), gap.fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, gap.fixture.reports.items[1], " failed ") != null);

    const closed = (try gap.runtime.closeChild(child_id, .user)).?;
    try std.testing.expectEqual(@as(usize, 1), closed.dropped);
    SettleGap.go.set(io_mod.getIo());
    try waitUntilQuiet(gap.runtime);
    try waitForSlotEnd(gap.runtime, child_id);

    {
        gap.runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer gap.runtime.admission_mutex.unlock(io_mod.getIo());
        try std.testing.expect(gap.runtime.closingIndexLocked(child_id) == null);
    }
    try std.testing.expect(!registryLists(gap.runtime, child_id));
    try std.testing.expect(reportSays(&gap.fixture, "The user closed it, and 1 of your messages waiting for it were dropped."));
    try std.testing.expectEqual(@as(usize, 0), gap.runtime.user_dropped.items.len);

    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-3");
    try waitUntilQuiet(gap.runtime);
    const new_id = try reviewerId(gap.runtime, gap.arena());
    try std.testing.expect(!std.mem.eql(u8, child_id, new_id));
}

// The hold sits after the host finishes a turn that ended before its work
// opened. A second user's turn that begins there waits, as the child is busy,
// and the host must open it before it lets the child go idle.
test "a user's turn that begins while the host finishes an earlier one is opened" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .hold = true, .armed = false });
    defer gap.deinit();
    SettleGap.armInSettle();
    defer SettleGap.disarmInSettle();

    const began = try gap.beginTurnWhileFirstWorkRuns();
    const child_id = began.child_id;
    defer std.testing.allocator.free(began.turn);
    gap.runtime.endUserWork(child_id, began.turn, .failed, "");
    gap.fixture.release.set(io_mod.getIo());
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;

    // The child is busy while the host settles, so this turn waits, unopened.
    const second = gap.runtime.beginTurnWork(std.testing.allocator, child_id, .user, null, null).?;
    defer std.testing.allocator.free(second);
    SettleGap.go.set(io_mod.getIo());
    try waitForSlotEnd(gap.runtime, child_id);
    {
        gap.runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer gap.runtime.admission_mutex.unlock(io_mod.getIo());
        const index = gap.runtime.findTurnWorkLocked(child_id) orelse return error.SecondTurnGone;
        try std.testing.expect(gap.runtime.turn_works.items[index].opened);
    }

    // Its end posts its own report, after the two the first pass made.
    gap.runtime.endUserWork(child_id, second, .failed, "");
    try waitUntilQuiet(gap.runtime);
    try std.testing.expectEqual(@as(usize, 3), gap.fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, gap.fixture.reports.items[2], " failed ") != null);
    {
        gap.runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer gap.runtime.admission_mutex.unlock(io_mod.getIo());
        try std.testing.expect(gap.runtime.findTurnWorkLocked(child_id) == null);
    }
}

test "a user's close that lands after a user's turn's report still tells main what it dropped" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .armed = false });
    defer gap.deinit();

    const child_id = try gap.finishFirstWork();
    // The user's turn ends failed, which owes a report, so the report is out
    // before the hold.
    const work_id = gap.runtime.beginUserWork(std.testing.allocator, child_id, null, null).?;
    defer std.testing.allocator.free(work_id);
    const queued = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2");
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);

    gap.arm();
    var ender = try TestThread.start(.event(&SettleGap.go), endUserWorkOnThread, .{ gap.runtime, child_id, work_id, child_state.Outcome.failed });
    defer ender.end();
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;
    try std.testing.expectEqual(@as(usize, 2), gap.fixture.reportCount());
    try std.testing.expect(std.mem.find(u8, gap.fixture.reports.items[1], "failed") != null);

    const closed = (try gap.runtime.closeChild(child_id, .user)).?;
    try std.testing.expectEqual(@as(usize, 1), closed.dropped);
    SettleGap.go.set(io_mod.getIo());
    ender.join();
    try waitUntilQuiet(gap.runtime);

    try std.testing.expectEqual(@as(usize, 1), gap.fixture.runs.load(.seq_cst));
    try std.testing.expect(reportSays(&gap.fixture, "The user closed it, and 1 of your messages waiting for it were dropped."));
    try std.testing.expectEqual(@as(usize, 0), gap.runtime.user_dropped.items.len);
}

/// `body` must hold `needle`; a miss shows the needle beside the body, since a
/// test that fails on a model-facing answer should show it.
fn expectBodyHas(body: []const u8, needle: []const u8) !void {
    const at = std.mem.find(u8, body, needle) orelse return std.testing.expectEqualStrings(needle, body);
    try std.testing.expectEqualStrings(needle, body[at..][0..needle.len]);
}

/// `actual` must equal `expected`; a miss names `where`, which for the sweep
/// below is the allocation that failed.
fn expectAt(where: []const u8, expected: []const u8, actual: []const u8) !void {
    const alloc = std.testing.allocator;
    const want = try alloc.print("{s}: {s}", .{ where, expected });
    defer alloc.free(want);
    const got = try alloc.print("{s}: {s}", .{ where, actual });
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
}

/// An allocator for the thread that makes it, which fails one allocation:
/// the `fail_at`-th it counts, from 0. It counts every allocation of that
/// thread, or only those of `len` bytes when `len` is set, and it passes the
/// other threads' through, so a slot thread's own allocations never move the
/// count. It refuses in-place growth, so the sequence is the same every run
/// (`src/core/shared/testing_allocator.zig`).
const FaultAllocator = struct {
    backing: Allocator,
    thread: std.Thread.Id,
    len: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    count: usize = 0,
    fired: bool = false,

    fn allocator(self: *FaultAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FaultAllocator = @ptrCast(@alignCast(raw));
        if (std.Thread.getCurrentId() == self.thread and (self.len == 0 or len == self.len)) {
            const index = self.count;
            self.count += 1;
            if (index == self.fail_at) {
                self.fired = true;
                return null;
            }
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FaultAllocator = @ptrCast(@alignCast(raw));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

/// A host whose allocations, and its owner's, fail at one index of the
/// calling thread's. `install` puts the fault allocator in place once, before
/// any slot thread of the host runs and with no allocation set to fail, so no
/// field the slot threads read is written again: `arm` and `disarm` only set
/// `fail_at`, `count` and `fired`, which `FaultAllocator.alloc` reads only on
/// the thread that made it. `deinit` frees the host, and may be called earlier
/// to end it before a restart.
const FaultedHost = struct {
    runtime: ?*Runtime,
    fault: FaultAllocator,

    fn install(self: *FaultedHost, runtime: *Runtime) void {
        self.* = .{
            .runtime = runtime,
            .fault = .{ .backing = std.testing.allocator, .thread = std.Thread.getCurrentId() },
        };
        runtime.alloc = self.fault.allocator();
        runtime.managed.alloc = self.fault.allocator();
    }

    /// The same, in the allocator of the child registry, where the seed of a
    /// child is kept, which `install` leaves alone.
    fn installChildren(self: *FaultedHost, runtime: *Runtime) void {
        self.* = .{
            .runtime = runtime,
            .fault = .{ .backing = std.testing.allocator, .thread = std.Thread.getCurrentId() },
        };
        runtime.children.alloc = self.fault.allocator();
    }

    fn arm(self: *FaultedHost, fail_at: usize) void {
        self.fault.count = 0;
        self.fault.fired = false;
        self.fault.fail_at = fail_at;
    }

    fn disarm(self: *FaultedHost) void {
        self.fault.fail_at = std.math.maxInt(usize);
    }

    fn deinit(self: *FaultedHost) void {
        if (self.runtime) |runtime| runtime.deinit();
        self.runtime = null;
    }
};

/// `reviewer`'s phase in the registry, and whether the host counts it as
/// busy. A child that is running in the registry and not busy has no slot.
/// Read under the host's admission lock, as `status` reads them, so a slot
/// that ends meanwhile cannot show a finished child as running and not busy.
fn reviewerPhase(runtime: *Runtime, arena: Allocator) !struct { phase: child_state.Phase, busy: bool, outcome: ?child_state.Outcome, report_owed: bool, has_work: bool } {
    runtime.admission_mutex.lockUncancelable(io_mod.getIo());
    defer runtime.admission_mutex.unlock(io_mod.getIo());
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(arena);
    const child = registry.findPersistent("reviewer") orelse return error.ChildNotFound;
    return .{
        .phase = child.phase,
        .busy = runtime.isBusyLocked(child.id),
        .outcome = child.last_outcome,
        .report_owed = child.last_report_owed,
        .has_work = child.active != null,
    };
}

// A user's turn that ends cancelled owes no report, so the notice that the
// user's close leaves at the end of the turn is the only post. The post reaches
// main's worker, which wakes main's wait, so the host must not nudge it too.
test "a notice at the end of a user's turn wakes main's wait without a nudge" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .armed = false });
    defer gap.deinit();

    const child_id = try gap.finishFirstWork();
    const work_id = gap.runtime.beginUserWork(std.testing.allocator, child_id, null, null).?;
    defer std.testing.allocator.free(work_id);
    const queued = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2");
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    // Main's wait is registered, as `waitForMail` registers it first.
    gap.runtime.setWaiter(&gap.worker);
    defer gap.runtime.setWaiter(null);

    gap.arm();
    var ender = try TestThread.start(.event(&SettleGap.go), endUserWorkOnThread, .{ gap.runtime, child_id, work_id, child_state.Outcome.cancelled });
    defer ender.end();
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.HostNeverReachedTheGap;
    try std.testing.expectEqual(@as(usize, 1), gap.fixture.reportCount());

    const closed = (try gap.runtime.closeChild(child_id, .user)).?;
    try std.testing.expectEqual(@as(usize, 1), closed.dropped);
    SettleGap.go.set(io_mod.getIo());
    ender.join();
    try waitUntilQuiet(gap.runtime);

    try std.testing.expect(reportSays(&gap.fixture, "The user closed it, and 1 of your messages waiting for it were dropped."));
    try std.testing.expectEqual(@as(usize, 1), gap.worker.queuedPromptCount());
    try std.testing.expect(!nudgeSet(&gap.worker));
    try std.testing.expect(!registryLists(gap.runtime, child_id));
}

test "a start that fails after its work is saved answers that it failed, and ends the work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    start_test_controls.test_fail_spawn = true;
    defer start_test_controls.test_fail_spawn = false;
    // The failure comes back as the call's answer, not as an error.
    const body = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try expectBodyHas(body, "\"ok\":false");
    try expectBodyHas(body, "\"error_code\":\"start_failed\"");
    try expectBodyHas(body, "reviewer did not start: fx could not start a thread for it. Your message did not run. reviewer is idle");
    try waitUntilQuiet(runtime);
    // The call carried the failure, so no report is owed on top of it.
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    const state = try reviewerPhase(runtime, arena);
    try std.testing.expectEqual(child_state.Phase.idle, state.phase);
    try std.testing.expect(!state.has_work);
    try std.testing.expectEqual(@as(?child_state.Outcome, .failed), state.outcome);
    try std.testing.expect(!state.report_owed);
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-2", null);
    try expectBodyHas(status, "reviewer: idle, last work failed");
}

test "a subagent whose start failed is idle and takes the next message" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // However the failure comes back, the child must be left usable.
    start_test_controls.test_fail_spawn = true;
    _ = callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null) catch {};
    start_test_controls.test_fail_spawn = false;
    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-2", null);
    try expectBodyHas(status, "reviewer: idle");
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-3", null);
    try expectBodyHas(again, "Sent to reviewer");
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[0], " completed DONE again");
}

test "a subagent whose busy mark failed is idle and takes the next message" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    // The copy of the child's id that the busy list keeps is the one
    // allocation of that size the host makes before it starts the slot.
    var fault: FaultAllocator = .{ .backing = alloc, .thread = std.Thread.getCurrentId(), .len = child_id.len, .fail_at = 0 };
    const original = runtime.alloc;
    runtime.alloc = fault.allocator();
    defer runtime.alloc = original;
    _ = callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null) catch {};
    runtime.alloc = original;
    try std.testing.expect(fault.fired);

    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try expectBodyHas(status, "reviewer: idle");
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-4", null);
    try expectBodyHas(again, "Sent to reviewer");
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[1], " completed DONE again");
}

test "a message that waited for the user's turn and could not start is reported as failed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try expectBodyHas(queued, "is busy");

    // The user's turn ends and the queued message cannot start.
    start_test_controls.test_fail_spawn = true;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_spawn = false;
    try waitUntilQuiet(runtime);
    // The parent was told the message was queued, so it hears that it failed.
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    const line = fixture.reports.items[1];
    try expectBodyHas(line, "reviewer call-2 ");
    try expectBodyHas(line, " failed " ++ start_failed_report_text);
    try std.testing.expect(fixture.ends.items[1].started_by == .parent);
    // The report was the call's last use: no call stays tied to a work that
    // never began.
    try std.testing.expectEqual(@as(usize, 0), runtime.work_calls.items.len);
    const state = try reviewerPhase(runtime, arena);
    try std.testing.expectEqual(child_state.Phase.idle, state.phase);
    try std.testing.expectEqual(@as(?child_state.Outcome, .failed), state.outcome);
}

/// `count` messages wait for the user's turn and start as one work when it ends,
/// which fails to start: its one report says how many messages it carried.
fn expectJoinedMessagesReportedTogether(count: usize) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const texts = [_][]const u8{ "first waiting", "second waiting", "third waiting" };
    const calls = [_][]const u8{ "call-2", "call-3", "call-4" };
    for (texts[0..count], calls[0..count]) |text, call| {
        const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = text } }, call, null);
        try expectBodyHas(queued, "is busy");
    }
    start_test_controls.test_fail_spawn = true;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_spawn = false;
    try waitUntilQuiet(runtime);
    // One report for the one work, which carried all of them.
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    const want = try alloc.print("The subagent could not start the work your {d} messages made: fx could not start a thread for it. They never ran. Send them again if they are still needed.", .{count});
    defer alloc.free(want);
    try expectBodyHas(fixture.reports.items[1], "reviewer call-2 ");
    try expectBodyHas(fixture.reports.items[1], " failed ");
    try expectBodyHas(fixture.reports.items[1], want);
}

test "two waiting messages joined into a work that could not start are reported as two" {
    try expectJoinedMessagesReportedTogether(2);
}

test "three waiting messages joined into a work that could not start are reported as three" {
    try expectJoinedMessagesReportedTogether(3);
}

test "a stop or close after a failed start of a work of joined messages counts none of them" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    for ([_][]const u8{ "first waiting", "second waiting" }, [_][]const u8{ "call-2", "call-3" }) |text, call| {
        const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = text } }, call, null);
        try expectBodyHas(queued, "is busy");
    }
    start_test_controls.test_fail_spawn = true;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_spawn = false;
    try waitUntilQuiet(runtime);
    // The failed start left no slot, so nothing is counted again: not by the
    // parent's stop, not by the user's close, and the next message starts a
    // work that is its own.
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-4", null);
    try expectBodyHas(stopped, "reviewer was not working.");
    try std.testing.expect(std.mem.find(u8, stopped, "dropped") == null);
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-5", null);
    try expectBodyHas(again, "Sent to reviewer");
    try waitUntilQuiet(runtime);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expect(!closed.stopped);
    try std.testing.expectEqual(@as(usize, 0), closed.dropped);
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
    try std.testing.expectEqual(@as(usize, 3), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[2], " completed DONE again");
}

/// Where the close tests below land a close: after a waiting message's failed
/// start is ended, before its report is built.
const WindowClose = struct {
    var runtime: ?*Runtime = null;
    var by: Runtime.CloseBy = .parent;
    var closed: ?Runtime.Closed = null;
    var calls: usize = 0;

    fn hook(child_id: []const u8) void {
        calls += 1;
        if (calls != 1) return;
        closed = (runtime.?.closeChild(child_id, by) catch return) orelse return;
    }
};

const start_failed_report_text = "The subagent could not start the work your message made: fx could not start a thread for it. It never ran. Send the message again if it is still needed.";

test "each report of a waiting message that could not start says its subagent is idle only when it is" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    // Two messages wait for the user's turn. They would start as one work, so
    // the allocation that joins them fails, which leaves the second waiting
    // as the first starts, and no start succeeds.
    const messages = [_][]const u8{ "first waiting", "second waiting" };
    for (messages, 0..) |text, index| {
        const call = if (index == 0) "call-2" else "call-3";
        const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = text } }, call, null);
        try expectBodyHas(queued, "is busy");
    }
    var fault: FaultAllocator = .{ .backing = alloc, .thread = std.Thread.getCurrentId(), .len = messages[0].len + 2 + messages[1].len, .fail_at = 0 };
    const original = runtime.alloc;
    runtime.alloc = fault.allocator();
    defer runtime.alloc = original;
    start_test_controls.test_fail_spawn = true;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_spawn = false;
    runtime.alloc = original;
    try std.testing.expect(fault.fired);
    try waitUntilQuiet(runtime);

    try std.testing.expectEqual(@as(usize, 3), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[1], "reviewer call-2 ");
    try expectBodyHas(fixture.reports.items[2], "reviewer call-3 ");
    // The first is built while the second still waits, so that subagent is
    // not idle then; the second leaves nothing waiting.
    try std.testing.expect(!fixture.idles.items[1]);
    try std.testing.expect(fixture.idles.items[2]);
    for (fixture.reports.items[1..], fixture.idles.items[1..]) |line, idle| {
        // The words of a report claim idleness only when its flag does.
        try expectAt(if (idle) "a report whose idle flag is set" else "a report whose idle flag is clear", "does not say the subagent is idle", if (idle or std.mem.find(u8, line, "is idle") == null) "does not say the subagent is idle" else line);
        try expectBodyHas(line, start_failed_report_text);
    }
}

/// Where the test below sends a message: after a waiting message's failed
/// start is ended, before its report is built.
const WindowSend = struct {
    var runtime: ?*Runtime = null;
    var arena: ?Allocator = null;
    var answer: []const u8 = "";
    var calls: usize = 0;

    fn hook(_: []const u8) void {
        calls += 1;
        if (calls != 1) return;
        // The next waiting message may start now.
        start_test_controls.test_fail_spawn = false;
        answer = callTool(runtime.?, arena.?, .{ .message = .{ .agent = "reviewer", .message = "in the window" } }, "call-3", null) catch "";
    }
};

test "a message sent after a waiting message's failed start was ended waits for the next start" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try expectBodyHas(queued, "is busy");

    WindowSend.runtime = runtime;
    WindowSend.arena = arena;
    WindowSend.answer = "";
    WindowSend.calls = 0;
    start_test_controls.test_failed_start_ended = WindowSend.hook;
    defer start_test_controls.test_failed_start_ended = null;
    start_test_controls.test_fail_spawn = true;
    defer start_test_controls.test_fail_spawn = false;
    runtime.endUserWork(child_id, work_id, .completed, "");
    try waitUntilQuiet(runtime);

    // The child is still marked busy where the failed start's report is built,
    // so the message waits behind it and then starts as the next work.
    try expectBodyHas(WindowSend.answer, "is busy");
    try std.testing.expectEqual(@as(usize, 3), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[1], "reviewer call-2 ");
    try expectBodyHas(fixture.reports.items[1], " failed " ++ start_failed_report_text);
    try expectBodyHas(fixture.reports.items[2], "reviewer call-3 ");
    try expectBodyHas(fixture.reports.items[2], " completed DONE in the window");
}

test "a failed start is ended only for the work it was told of" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    // The child runs a work the caller did not name, so nothing is ended.
    try std.testing.expect(runtime.managed.endUnstarted(child_id, "a-work-it-does-not-run", error.ThreadSpawnFailed, false, 1) == null);
    const during = try reviewerPhase(runtime, arena);
    try std.testing.expect(during.has_work);
    try std.testing.expectEqual(child_state.Phase.running, during.phase);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[0], " completed DONE first");
}

fn expectCloseInReportWindow(by: Runtime.CloseBy) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try expectBodyHas(queued, "is busy");

    WindowClose.runtime = runtime;
    WindowClose.by = by;
    WindowClose.closed = null;
    WindowClose.calls = 0;
    start_test_controls.test_failed_start_ended = WindowClose.hook;
    defer start_test_controls.test_failed_start_ended = null;
    start_test_controls.test_fail_spawn = true;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_spawn = false;
    try waitUntilQuiet(runtime);

    // The close landed after the start's failure was ended: nothing waited
    // for it any more, and the close is written once the turn is settled.
    try std.testing.expect(WindowClose.closed != null);
    try std.testing.expectEqual(@as(usize, 0), WindowClose.closed.?.dropped);
    {
        var registry = try runtime.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expect(registry.findById(child_id) == null);
    }
    // The report of the failed start is the one the parent hears, and it does
    // not call the subagent idle: a close of it was under way.
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try expectBodyHas(fixture.reports.items[1], "reviewer call-2 ");
    try std.testing.expect(!fixture.idles.items[1]);
    try expectAt("a report built while a close is under way", "does not say the subagent is idle", if (std.mem.find(u8, fixture.reports.items[1], "is idle") == null) "does not say the subagent is idle" else fixture.reports.items[1]);
    try expectBodyHas(fixture.reports.items[1], start_failed_report_text);
    // What main reads when it sends the message again: the name starts a new
    // subagent. The user's close is named in the answer; the parent's own
    // close needs no note.
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-3", null);
    switch (by) {
        .user => try expectBodyHas(again, "The user closed the earlier reviewer, so this one starts with no history."),
        .parent => {
            try expectBodyHas(again, "Sent to reviewer, which works on it now.");
            try std.testing.expect(std.mem.find(u8, again, "closed") == null);
        },
    }
    try waitUntilQuiet(runtime);
}

test "the parent's close that lands after a failed start is ended leaves a report that does not call the subagent idle" {
    try expectCloseInReportWindow(.parent);
}

test "the user's close that lands after a failed start is ended leaves a report that does not call the subagent idle" {
    try expectCloseInReportWindow(.user);
}

test "a message whose start failed says its subagent is idle only while nothing waits for it, runs it or closes it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    start_test_controls.test_fail_spawn = true;
    defer start_test_controls.test_fail_spawn = false;
    // The first message makes the child, the second goes to the child it
    // left idle: the answer is the same, and so are the facts behind it.
    for ([_][]const u8{ "call-1", "call-2" }) |call| {
        const body = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = call } }, call, null);
        try expectBodyHas(body, "reviewer did not start: fx could not start a thread for it. Your message did not run. reviewer is idle");
        const child_id = try reviewerId(runtime, arena);
        {
            runtime.admission_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.admission_mutex.unlock(io_mod.getIo());
            try std.testing.expect(!runtime.isBusyLocked(child_id));
            try std.testing.expect(!runtime.hasPendingLocked(child_id));
            try std.testing.expect(!runtime.inTurnWorkLocked(child_id));
            try std.testing.expect(runtime.closingIndexLocked(child_id) == null);
        }
        try std.testing.expect(!runtime.anyWorking());
        // The host's own test for an idle child, as a report applies it.
        try std.testing.expect(runtime.idleFactsAfterEnd(arena, .{ .child_id = child_id, .work_id = call, .outcome = .failed, .report_owed = false }).idle());
    }
}

test "a subagent whose waiting message could not start after the user's turn takes the next message" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    start_test_controls.test_fail_spawn = true;
    runtime.endUserWork(child_id, work_id, .completed, "");
    start_test_controls.test_fail_spawn = false;

    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try expectBodyHas(status, "reviewer: idle");
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-4", null);
    try expectBodyHas(again, "Sent to reviewer");
    try waitUntilQuiet(runtime);
    const last = fixture.reports.items[fixture.reports.items.len - 1];
    try expectBodyHas(last, " completed DONE again");
}

/// One try of the sweep below: `mode` is a message that makes the child or one
/// to a child that already exists, and the `fail_at`-th allocation the
/// call's thread makes fails. Returns whether it failed.
fn sweepStart(create: bool, seed: bool, fail_at: usize) !bool {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    var faulted: FaultedHost = undefined;
    if (seed) faulted.installChildren(runtime) else faulted.install(runtime);
    defer faulted.deinit();
    var reports_before: usize = 0;
    if (!create) {
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
        try waitUntilQuiet(runtime);
        reports_before = fixture.reportCount();
    }

    faulted.arm(fail_at);
    var call_arena = std.heap.ArenaAllocator.init(if (seed) alloc else faulted.fault.allocator());
    const call_result = callTool(runtime, call_arena.allocator(), .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-1", null);
    faulted.disarm();
    const copy = if (call_result) |body| try arena.dupe(u8, body) else |_| "";
    call_arena.deinit();
    const failed = faulted.fault.fired;
    // Whatever the call answered, the child is working or idle, never marked
    // running with no slot behind it.
    if (create and !failed) return false;
    const found = reviewerPhase(runtime, arena) catch |err| {
        if (err != error.ChildNotFound) return err;
        // The child was never made: nothing is stuck, and the name is free.
        const fresh = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-2", null);
        try expectBodyHas(fresh, "Sent to reviewer");
        try waitUntilQuiet(runtime);
        return failed;
    };
    const where = try alloc.print("allocation {d} of a {s} message", .{ fail_at, if (create) "creating" else "following" });
    defer alloc.free(where);
    if ((found.phase == .running or found.phase == .awaiting_approval) and !found.busy) {
        const stuck = try alloc.print("reviewer is running with no slot, and the call answered {s}", .{copy});
        defer alloc.free(stuck);
        try expectAt(where, "reviewer is idle or working", stuck);
    }
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-2", null);
    // The faulted call may have started the work. While that turn still runs
    // the next message joins it, and the turn's own report is then the last.
    const joined = std.mem.find(u8, again, "Sent into the subagent's running turn") != null;
    const taken = joined or std.mem.find(u8, again, "Sent to reviewer") != null or std.mem.find(u8, again, "is busy") != null;
    try expectAt(where, "the next message is taken", if (taken) "the next message is taken" else again);
    try waitUntilQuiet(runtime);
    try std.testing.expect(fixture.reportCount() > reports_before);
    try expectBodyHas(fixture.reports.items[fixture.reports.items.len - 1], if (joined) " completed DONE second" else " completed DONE again");
    // A message that joined the turn never runs as a work of its own.
    if (joined) try std.testing.expect(!reportSays(&fixture, " completed DONE again"));
    return failed;
}

test "a message whose start fails at any allocation leaves its subagent idle or working, then takes the next" {
    inline for (.{ true, false }) |create| {
        var at: usize = 0;
        while (try sweepStart(create, false, at)) : (at += 1) {}
        // The call allocates in more places than the few that matter; a
        // sweep that ended at once would prove nothing.
        try std.testing.expect(at > 8);
    }
}

test "a message whose child's seed cannot be kept leaves its subagent idle or working, then takes the next" {
    inline for (.{ true, false }) |create| {
        var at: usize = 0;
        while (try sweepStart(create, true, at)) : (at += 1) {}
        try std.testing.expect(at > 0);
    }
}

/// One try of the sweep below: a message makes a new subagent, its start fails
/// where its thread would spawn, and the `fail_at`-th allocation the call's
/// thread makes fails too. Counts in `stuck` the tries where the end of the
/// failed start was not recorded, and checks what the answer says of them.
/// Returns whether the allocation failed.
fn sweepUnrecorded(fail_at: usize, stuck: *usize) !bool {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    var faulted: FaultedHost = undefined;
    faulted.install(runtime);
    defer faulted.deinit();

    start_test_controls.test_fail_spawn = true;
    defer start_test_controls.test_fail_spawn = false;
    faulted.arm(fail_at);
    var call_arena = std.heap.ArenaAllocator.init(faulted.fault.allocator());
    const call_result = callTool(runtime, call_arena.allocator(), .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    faulted.disarm();
    start_test_controls.test_fail_spawn = false;
    const answer = if (call_result) |body| try arena.dupe(u8, body) else |_| "";
    call_arena.deinit();
    if (!faulted.fault.fired) return false;
    if (std.mem.find(u8, answer, "fx could not reset reviewer") == null) return true;

    stuck.* += 1;
    try expectBodyHas(answer, "\"error_code\":\"start_failed\"");
    try expectBodyHas(answer, "reviewer did not start: ");
    try expectBodyHas(answer, "Your message did not run, and fx could not reset reviewer: it refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that reviewer needs an fx restart.");
    // What the answer says holds: the registry keeps the work, no message is
    // taken, and the close is not saved.
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-2", null);
    try expectBodyHas(again, "\"error_code\":\"state_unavailable\"");
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    try expectBodyHas(closed, "\"error_code\":\"close_not_saved\"");
    // The failed close write leaves nothing of the close behind: the child is
    // not on the closing list (main keeps a closing child there until its close
    // is written, and takes it off when the write fails), the app has nothing
    // to drop, and the trace does not call it closing. Another close fails the
    // same way, and a message is refused for the unavailable state, not for a
    // close under way.
    const child_id = try reviewerId(runtime, arena);
    runtime.admission_mutex.lockUncancelable(io_mod.getIo());
    const listed = runtime.closingIndexLocked(child_id) != null;
    runtime.admission_mutex.unlock(io_mod.getIo());
    try std.testing.expect(!listed);
    try std.testing.expect(!runtime.hasClosed());
    const traced = (try runtime.tryTraceChildren(arena)).?;
    try std.testing.expectEqual(@as(usize, 1), traced.len);
    try std.testing.expect(!traced[0].closing);
    const closed_again = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3b", null);
    try expectBodyHas(closed_again, "\"error_code\":\"close_not_saved\"");
    const after_close = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the close" } }, "call-3c", null);
    try expectBodyHas(after_close, "\"error_code\":\"state_unavailable\"");
    const where = try alloc.print("allocation {d} of a start whose end was not recorded", .{fail_at});
    defer alloc.free(where);
    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3f", null);
    try expectAt(where, "reviewer: refuses messages until fx restarts", if (std.mem.find(u8, status, "reviewer: refuses messages until fx restarts") != null) "reviewer: refuses messages until fx restarts" else status);
    const note = (try runtime.teamNote(alloc, 0)).?;
    defer alloc.free(note);
    try expectAt(where, "\n- reviewer: refuses messages until fx restarts", if (std.mem.find(u8, note, "\n- reviewer: refuses messages until fx restarts") != null) "\n- reviewer: refuses messages until fx restarts" else note);
    // The answer tells main to send the work to a subagent with another name.
    // That works with the stuck child present: the new subagent starts, runs
    // and reports, and status lists both. The status row of `reviewer` is
    // checked above, while it is still stuck.
    const other = try callTool(runtime, arena, .{ .message = .{ .agent = "helper", .message = "do it instead" } }, "call-3d", null);
    try expectBodyHas(other, "Sent to helper");
    try expectAt(where, "the started answer does not list reviewer as idle", if (std.mem.find(u8, other, "\n- reviewer") == null) "the started answer does not list reviewer as idle" else other);
    try waitUntilQuiet(runtime);
    var helper_reports: usize = 0;
    for (fixture.reports.items) |line| {
        if (std.mem.startsWith(u8, line, "helper ") and std.mem.find(u8, line, " completed ") != null) helper_reports += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), helper_reports);
    const roster = try callTool(runtime, arena, .{ .status = .{} }, "call-3e", null);
    try expectBodyHas(roster, "\"subagents\":[\"reviewer\",\"helper\"]");
    try expectBodyHas(roster, "helper: idle, last work completed");
    // A restart clears it: the new host recovers the work as interrupted.
    faulted.deinit();
    const restarted = try mailboxRuntime(alloc, &fixture, &parent);
    defer restarted.deinit();
    const after = try callTool(restarted, arena, .{ .message = .{ .agent = "reviewer", .message = "after the restart" } }, "call-4", null);
    try expectBodyHas(after, "Sent to reviewer");
    try waitUntilQuiet(restarted);
    const closed_after = try callTool(restarted, arena, .{ .close = .{ .agent = "reviewer" } }, "call-5", null);
    try expectBodyHas(closed_after, "\"ok\":true");
    return true;
}

test "a message whose start failed and whose end was not recorded says the subagent refuses messages until fx restarts" {
    var at: usize = 0;
    var stuck: usize = 0;
    while (try sweepUnrecorded(at, &stuck)) : (at += 1) {}
    // The call allocates in more places than the few that matter, and some of
    // them leave the end unrecorded: a sweep that found none proves nothing.
    try std.testing.expect(at > 8);
    try std.testing.expect(stuck > 0);
}

test "the answer for a start whose end was not recorded fits the longest name and cause, and its fallback is still true" {
    var buf: [start_failed_result_bytes]u8 = undefined;
    const name_bytes: [domain.max_agent_name_bytes]u8 = @splat('a');
    const name: []const u8 = &name_bytes;
    // The longest cause startCauseText gives for an error `Owner.start` can
    // return (`managed_owner.StartError`): one of its three phrases, or the
    // name of the fourth.
    var longest: []const u8 = "";
    for ([_]anyerror{ error.OutOfMemory, error.OwnerClosed, error.ChildUnavailable, error.ThreadSpawnFailed }) |err| {
        const cause = startCauseText(@errorName(err));
        if (cause.len > longest.len) longest = cause;
    }
    const wanted_end = " needs an fx restart.";
    const result = startFailedStuckResult(&buf, name, longest);
    try std.testing.expect(std.mem.startsWith(u8, result, name));
    try std.testing.expect(std.mem.endsWith(u8, result, wanted_end));
    try std.testing.expect(std.mem.endsWith(u8, result[0 .. result.len - wanted_end.len], name));
    try std.testing.expect(!std.mem.eql(u8, result, start_failed_stuck_fallback));
    // Room is left over: a cause of 100 characters, more than any of them, fits too.
    const cause_bytes: [100]u8 = @splat('c');
    const roomy = startFailedStuckResult(&buf, name, &cause_bytes);
    try std.testing.expect(std.mem.endsWith(u8, roomy, wanted_end));
    try std.testing.expect(!std.mem.eql(u8, roomy, start_failed_stuck_fallback));
    // A buffer too small for the names gives the fallback, which says the same
    // things without them.
    var small: [32]u8 = undefined;
    const fallback = startFailedStuckResult(&small, "reviewer", "fx ran out of memory");
    try std.testing.expectEqualStrings(start_failed_stuck_fallback, fallback);
    try std.testing.expect(std.mem.find(u8, fallback, "refuses messages until fx restarts") != null);
    try std.testing.expect(std.mem.find(u8, fallback, "a close of it cannot be saved either") != null);
    try std.testing.expect(std.mem.find(u8, fallback, "Send the work to a subagent with another name, and tell the user that the subagent needs an fx restart.") != null);
}

/// One try of the sweep below: the user's turn begins on an idle child, and the
/// `fail_at`-th allocation the call's thread makes fails. Returns whether it
/// failed.
fn sweepTurnWork(fail_at: usize) !bool {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    var faulted: FaultedHost = undefined;
    faulted.install(runtime);
    defer faulted.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(5));

    faulted.arm(fail_at);
    const begun = runtime.beginTurnWork(arena, child_id, .user, &worker, 5);
    faulted.disarm();
    const failed = faulted.fault.fired;
    if (begun) |work_id| runtime.endUserWork(child_id, work_id, .completed, "");
    // Whether or not the work opened, the child is working or idle, never
    // marked running with no work of the host's behind it.
    const found = try reviewerPhase(runtime, arena);
    const where = try alloc.print("allocation {d} of a user's turn work", .{fail_at});
    defer alloc.free(where);
    if ((found.phase == .running or found.phase == .awaiting_approval) and !found.busy) {
        try expectAt(where, "reviewer is idle or working", "reviewer is running with no work behind it");
    }
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-2", null);
    const taken = std.mem.find(u8, again, "Sent to reviewer") != null or std.mem.find(u8, again, "is busy") != null;
    try expectAt(where, "the next message is taken", if (taken) "the next message is taken" else again);
    try waitUntilQuiet(runtime);
    try expectBodyHas(fixture.reports.items[fixture.reports.items.len - 1], " completed DONE again");
    return failed;
}

test "a user's turn whose work fails to open at any allocation leaves its subagent idle or working, then takes the next message" {
    var at: usize = 0;
    while (try sweepTurnWork(at)) : (at += 1) {}
    // The call allocates in more places than the few that matter; a sweep that
    // ended at once would prove nothing.
    try std.testing.expect(at > 3);
}

/// One try of the sweep below: a user's turn is open on `reviewer`, one message
/// of main waits for it, and that message's start fails (with `fail_save`, its
/// save to the registry fails instead). The `fail_at`-th
/// allocation of the turn's end fails. Once the turn has ended, the waiting
/// message's account must be there: main was told it could not start, or its
/// work is still recorded as the subagent's active work. Where main was told,
/// a subagent that still holds a work is not reported idle. Main then sends
/// one more message, which must run or be refused, and never be answered as
/// waiting. Returns whether the allocation failed; counts in `sent` and
/// `refused` the tries of each kind, in `reported` the tries where main was
/// told the waiting message could not start, and in `plain` the tries where
/// that report had the fallback text. Where the subagent still holds a work,
/// that report says to call `status`; where it holds none, it does not.
fn sweepUserTurnEnd(fail_at: usize, fail_save: bool, sent: *usize, refused: *usize, reported: *usize, plain: *usize) !bool {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    var faulted: FaultedHost = undefined;
    faulted.install(runtime);
    defer faulted.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "waiting" } }, "call-1", null);
    try expectBodyHas(queued, "is busy");

    start_test_controls.test_fail_spawn = true;
    start_test_controls.test_fail_next_work = fail_save;
    faulted.arm(fail_at);
    runtime.endUserWork(child_id, work_id, .completed, "");
    faulted.disarm();
    start_test_controls.test_fail_spawn = false;
    start_test_controls.test_fail_next_work = false;
    try waitUntilQuiet(runtime);
    if (!faulted.fault.fired) return false;

    const where = try alloc.print("allocation {d} of the end of a user's turn", .{fail_at});
    defer alloc.free(where);
    // The waiting message's account, now that the turn has ended: main was
    // told it could not start, or its work is still recorded as the
    // subagent's active work. A message's work id starts `fxop:` and a user's
    // turn's `fxuser:`, so a user's turn recorded in its place is no account.
    var told_failed = false;
    var told_index: usize = 0;
    for (fixture.reports.items, 0..) |line, index| {
        if (std.mem.find(u8, line, "could not start the work") != null) {
            told_failed = true;
            told_index = index;
            if (std.mem.find(u8, line, "could not start the work you sent it") != null) plain.* += 1;
        }
    }
    if (told_failed) reported.* += 1;
    const active_prefix: []const u8 = blk: {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try runtime.managed.state_store.load(arena);
        const child = registry.findPersistent("reviewer") orelse break :blk "gone";
        const active = child.active orelse break :blk "none";
        if (std.mem.startsWith(u8, active.id, "fxop:")) break :blk "fxop:";
        if (std.mem.startsWith(u8, active.id, "fxuser:")) break :blk "fxuser:";
        break :blk "other";
    };
    if (!told_failed) try expectAt(where, "the waiting message is reported, or its work is still recorded", if (std.mem.eql(u8, active_prefix, "fxop:")) "the waiting message is reported, or its work is still recorded" else active_prefix);
    if (told_failed and !std.mem.eql(u8, active_prefix, "none")) {
        const idle = fixture.idles.items[told_index];
        try expectAt(where, "the report does not call a subagent that still holds a work idle", if (idle) "the report calls it idle" else "the report does not call a subagent that still holds a work idle");
        const line = fixture.reports.items[told_index];
        if (std.mem.find(u8, line, "could not start the work you sent it") == null) {
            const says_status = std.mem.find(u8, line, "Call status before you send the message again.") != null;
            try expectAt(where, "the report says to call status before the message is sent again", if (says_status) "the report says to call status before the message is sent again" else line);
        }
    }
    if (told_failed and std.mem.eql(u8, active_prefix, "none")) {
        const line = fixture.reports.items[told_index];
        if (std.mem.find(u8, line, "could not start the work you sent it") == null) {
            const says_status = std.mem.find(u8, line, "Call status before you send") != null;
            try expectAt(where, "the report does not say to call status", if (says_status) line else "the report does not say to call status");
        }
    }
    const runs_before = fixture.runs.load(.seq_cst);
    const next = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "next" } }, "call-2", null);
    try expectAt(where, "not answered as waiting", if (std.mem.find(u8, next, "is busy") == null) "not answered as waiting" else next);
    if (std.mem.find(u8, next, "Sent to reviewer") != null) {
        sent.* += 1;
        try waitUntilQuiet(runtime);
        const ran = fixture.runs.load(.seq_cst) - runs_before;
        try expectAt(where, "the message ran once", if (ran == 1) "the message ran once" else "the message did not run");
    } else {
        refused.* += 1;
        try expectAt(where, "refused as state_unavailable", if (std.mem.find(u8, next, "\"error_code\":\"state_unavailable\"") != null) "refused as state_unavailable" else next);
        const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
        try expectAt(where, "reviewer: refuses messages until fx restarts", if (std.mem.find(u8, status, "reviewer: refuses messages until fx restarts") != null) "reviewer: refuses messages until fx restarts" else status);
    }
    return true;
}

test "a message sent after the user's turn could not be ended runs or is refused, at any allocation" {
    var trace: GapTrace = undefined;
    try trace.init(std.testing.allocator);
    defer trace.deinit(std.testing.allocator);
    var at: usize = 0;
    var sent: usize = 0;
    var refused: usize = 0;
    var reported: usize = 0;
    var plain: usize = 0;
    while (try sweepUserTurnEnd(at, false, &sent, &refused, &reported, &plain)) : (at += 1) {}
    // The end allocates in more places than the few that matter, and each
    // kind of answer must occur, so the sweep is not vacuous.
    try std.testing.expect(at > 0);
    try std.testing.expect(refused > 0);
    try std.testing.expect(sent > 0);
    try std.testing.expect(reported > 0);
    // The fallback text is what main reads where the report's text cannot be
    // built, so the sweep reaches it: an allocation of that report fails.
    try std.testing.expect(plain > 0);
    // The refusal of a message that nothing can start writes its trace line.
    // The older unavailable answer writes none, so one line over the sweep
    // shows the new refusal ran.
    try std.testing.expect(trace.has("event=message_refused_unstartable"));
}

test "a failed start's report points to status whenever the subagent's record still holds a work" {
    var at: usize = 0;
    var sent: usize = 0;
    var refused: usize = 0;
    var reported: usize = 0;
    var plain: usize = 0;
    while (try sweepUserTurnEnd(at, true, &sent, &refused, &reported, &plain)) : (at += 1) {}
    // The sweep must reach an allocation that holds a work, and a report that
    // main reads, or its checks are vacuous.
    try std.testing.expect(at > 0);
    try std.testing.expect(reported > 0);
}

test "an early-ended work names each file it changed once, without reads or failed changes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const file = struct {
        fn make(path: []const u8, action: types.FileEvidenceAction, status: types.PersistedToolStatus) types.FileEvidence {
            return .{ .path = @constCast(path), .tool_call_id = @constCast("call"), .tool_name = @constCast("edit_file"), .action = action, .status = status };
        }
    }.make;
    try std.testing.expect((try listChangedFiles(a, &.{file("a.zig", .read, .success)})) == null);
    const listed = (try listChangedFiles(a, &.{
        file("a.zig", .read, .success),
        file("b.zig", .edit, .success),
        file("c.zig", .write, .failure),
        file("b.zig", .write, .success),
        file("d.zig", .write, .success),
    })).?;
    try std.testing.expectEqualStrings("b.zig, d.zig", listed);
}

test "after the user closes a subagent, main's status and the message that starts a new one under its name say so, once" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "tester", .message = "first" } }, "call-2", null);
    try waitUntilQuiet(runtime);
    _ = (try runtime.closeChild(try reviewerId(runtime, arena), .user)).?;
    // Main's own close is no news to main.
    {
        var registry = try runtime.managed.state_store.load(arena);
        _ = (try runtime.closeChild(registry.findPersistent("tester").?.id, .parent)).?;
    }
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, status, "reviewer: closed by the user") != null);
    try std.testing.expect(std.mem.find(u8, status, "tester") == null);
    const sent = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, sent, "The user closed the earlier reviewer, so this one starts with no history.") != null);
    try waitUntilQuiet(runtime);
    const later = try callTool(runtime, arena, .{ .status = .{} }, "call-5", null);
    try std.testing.expect(std.mem.find(u8, later, "closed by the user") == null);
    const taken = try runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
}

/// Holds a subagent's slot after its work ended and the host's end hook
/// returned, until a test lets it go, so the test can send a stop or a close
/// into the gap before the slot goes on (`publish_test_controls`).
const PublishHold = struct {
    var holds = std.atomic.Value(u32).init(0);
    var reached: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm() void {
        holds.store(0, .seq_cst);
        reached = .unset;
        go = .unset;
        publish_test_controls.test_hold = hold;
    }

    /// Lets a held slot go.
    fn release() void {
        go.set(io_mod.getIo());
    }

    /// Stops holding. Call it once no slot thread runs any more, since a
    /// slot reads the hook when each of its works ends.
    fn clear() void {
        publish_test_controls.test_hold = null;
    }

    /// Holds the first end, for at most `test_hold_limit`; a later
    /// one goes straight on.
    fn hold(_: []const u8) void {
        if (holds.fetchAdd(1, .seq_cst) != 0) return;
        reached.set(io_mod.getIo());
        holdForTest(&go, "PublishHold");
    }
};

/// A subagent `reviewer` whose first work has ended, with its slot held
/// before it goes on. With `next_waits`, a second message waited for it, so
/// the host chose that message's turn as the slot's next work; otherwise the
/// child is idle. With `hosted`, the turns run on a child agent's own worker,
/// as the app's do. Initialized in place, since the host points into it.
const EndedSubagent = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted_worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    child_id: []const u8,

    fn init(self: *EndedSubagent, alloc: Allocator, next_waits: bool, hosted: bool) !void {
        self.* = .{
            .alloc = alloc,
            .arena_state = .init(alloc),
            .parent = undefined,
            .hosted_worker = .{},
            .fixture = .{ .hold = next_waits, .hosted = if (hosted) &self.hosted_worker else null },
            .runtime = undefined,
            .child_id = undefined,
        };
        errdefer self.arena_state.deinit();
        errdefer self.hosted_worker.deinit(alloc);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        PublishHold.arm();
        // Undone in reverse: the slot is let go, its threads end with the
        // runtime, and only then is the hook cleared.
        errdefer PublishHold.clear();
        self.runtime = if (hosted)
            try hostedMailboxRuntime(alloc, &self.fixture, &self.parent)
        else
            try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        errdefer PublishHold.release();
        const arena = self.arena_state.allocator();
        _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        if (next_waits) {
            try waitForRuns(&self.fixture, 1);
            _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
            self.fixture.release.set(io_mod.getIo());
        }
        if (!testing_event.setInTime(&PublishHold.reached)) return error.Timeout;
        self.child_id = try reviewerId(self.runtime, arena);
        if (!next_waits) try waitUntilQuiet(self.runtime);
    }

    fn deinit(self: *EndedSubagent) void {
        PublishHold.release();
        self.runtime.deinit();
        PublishHold.clear();
        self.fixture.deinit();
        self.hosted_worker.deinit(self.alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn registryHolds(self: *EndedSubagent) !bool {
        var registry = try self.runtime.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        return registry.findById(self.child_id) != null;
    }
};

test "a stop right after a subagent's work ended finds it not working" {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, false, false);
    defer ended.deinit();

    const answer = try callTool(ended.runtime, ended.arena_state.allocator(), .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, answer, "reviewer was not working.") != null);
    try std.testing.expect(std.mem.find(u8, answer, "Stopped") == null);
    // Nothing else changed: its report was posted once, and it is still open.
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.reportCount());
    try std.testing.expect(try ended.registryHolds());
}

test "a close right after a subagent's work ended closes it as an idle one" {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, false, false);
    defer ended.deinit();

    const answer = try callTool(ended.runtime, ended.arena_state.allocator(), .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, answer, "Closed reviewer. A later message to reviewer starts a new one.") != null);
    try std.testing.expect(std.mem.find(u8, answer, "ending its turn") == null);
    try std.testing.expect(!try ended.registryHolds());
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.reportCount());
    const taken = try ended.runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
}

test "the user's close right after a subagent's work ended ends no turn" {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, false, false);
    defer ended.deinit();

    const closed = (try ended.runtime.closeChild(ended.child_id, .user)).?;
    try std.testing.expect(!closed.stopped);
    try std.testing.expectEqual(@as(usize, 0), closed.dropped);
    try std.testing.expect(!try ended.registryHolds());
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.reportCount());
}

test "a stop right after a subagent's work ended stops the turn the user began on its screen" {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, false, false);
    defer ended.deinit();

    // The user's turn runs on the child's own worker.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(5));
    const work_id = ended.runtime.beginUserWork(alloc, ended.child_id, &worker, 5).?;
    defer alloc.free(work_id);

    const answer = try callTool(ended.runtime, ended.arena_state.allocator(), .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, answer, "Stopped reviewer: its turn ended") != null);
    try std.testing.expect(worker.isCancelRequested());
    ended.runtime.endUserWork(ended.child_id, work_id, .cancelled, "");
    // The parent's own stop answers that turn, so it owes no report.
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.reportCount());
}

fn expectStopStopsNextWork(hosted: bool) !void {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, true, hosted);
    defer ended.deinit();

    const answer = try callTool(ended.runtime, ended.arena_state.allocator(), .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    // The stop drops the message the next work carries, and says so.
    try std.testing.expect(std.mem.find(u8, answer, "Stopped reviewer: its turn ended, and the message waiting for it was dropped.") != null);
    PublishHold.release();
    try waitUntilQuiet(ended.runtime);
    // The second turn began stopped: its run saw the cancel at its start. It
    // owes no report, and the log says it was cancelled.
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.cancelled_at_start.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.reportCount());
    var registry = try ended.runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(child_state.Outcome.cancelled, registry.findById(ended.child_id).?.last_outcome.?);
}

fn expectCloseEndsNextWork(hosted: bool) !void {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, true, hosted);
    defer ended.deinit();

    const answer = try callTool(ended.runtime, ended.arena_state.allocator(), .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    // Its next turn was already chosen, so the close ends that turn.
    try std.testing.expect(std.mem.find(u8, answer, "Closed reviewer, ending its turn.") != null);
    PublishHold.release();
    try waitUntilQuiet(ended.runtime);
    try waitUntilClosed(ended.runtime, ended.child_id);
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.cancelled_at_start.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.reportCount());
    const taken = try ended.runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
}

test "a stop right after a subagent's work ended stops the turn its waiting message starts" {
    try expectStopStopsNextWork(false);
}

test "a stop right after a subagent's work ended stops the turn its waiting message starts, on a hosted subagent" {
    try expectStopStopsNextWork(true);
}

test "a close right after a subagent's work ended runs no turn for its waiting message and owes no report" {
    try expectCloseEndsNextWork(false);
}

test "a close right after a subagent's work ended runs no turn for its waiting message, on a hosted subagent" {
    try expectCloseEndsNextWork(true);
}

test "the user's close right after a subagent's work ended ends the turn its waiting message starts, and says so" {
    const alloc = std.testing.allocator;
    var ended: EndedSubagent = undefined;
    try ended.init(alloc, true, false);
    defer ended.deinit();

    const closed = (try ended.runtime.closeChild(ended.child_id, .user)).?;
    try std.testing.expect(closed.stopped);
    PublishHold.release();
    try waitUntilQuiet(ended.runtime);
    try waitUntilClosed(ended.runtime, ended.child_id);
    try std.testing.expectEqual(@as(usize, 1), ended.fixture.cancelled_at_start.load(.seq_cst));
    // What a user's close of a working subagent reports, and nothing of the
    // turn's own work.
    try std.testing.expectEqual(@as(usize, 2), ended.fixture.reportCount());
    try std.testing.expectEqual(child_state.EndFacts{ .cause = .user_close }, ended.fixture.ends.items[1]);
    try std.testing.expect(std.mem.find(u8, ended.fixture.reports.items[1], "The user closed it before it finished.") != null);
    try std.testing.expect(std.mem.find(u8, ended.fixture.reports.items[1], "DONE second") == null);
}

test "an idle subagent closes at once, and its name then starts a new one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const old_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(old_id, .parent)).?;
    try std.testing.expect(!closed.stopped);
    try std.testing.expectEqual(@as(usize, 0), closed.dropped);
    {
        var registry = try runtime.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expect(registry.findById(old_id) == null);
    }
    try std.testing.expect((try runtime.closeChild(old_id, .parent)) == null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-2", null);
    try waitUntilQuiet(runtime);
    const new_id = try reviewerId(runtime, arena);
    try std.testing.expect(!std.mem.eql(u8, old_id, new_id));
    const taken = try runtime.takeClosed(alloc);
    defer {
        for (taken) |id| alloc.free(id);
        alloc.free(taken);
    }
    try std.testing.expectEqual(@as(usize, 1), taken.len);
}

test "a new subagent starts in the main profile unless its message names one, and the list says which" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "look" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "copier", .message = "copy", .profile = "agent" } }, "call-2", null);
    try waitUntilQuiet(runtime);
    // A later message names no profile and changes none.
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "copier", .message = "again" } }, "call-3", null);
    try waitUntilQuiet(runtime);

    const listing = try runtime.listChildren(alloc);
    defer Runtime.freeChildListing(alloc, listing);
    try std.testing.expectEqual(@as(usize, 2), listing.len);
    try std.testing.expectEqualStrings("reviewer", listing[0].name);
    try std.testing.expectEqualStrings("main", listing[0].profile);
    try std.testing.expectEqualStrings("copier", listing[1].name);
    try std.testing.expectEqualStrings("agent", listing[1].profile);

    // A child that started in no profile has nothing of one to keep, and one in
    // a profile keeps what it set, which for fx's own `agent` is nothing but
    // where it came from.
    var registry = try parent.stateStore().load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findPersistent("reviewer").?.started_with == null);
    try std.testing.expectEqual(profiles.Source.builtin, registry.findPersistent("copier").?.started_with.?.source);
}

test "a subagent's profile loads from its session's workspace, not the directory the process runs in" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    // The session's workspace is the test parent's folder, and the profile is
    // only there: the process runs in the repository checkout, which has none.
    const io = io_mod.getIo();
    try parent.tmp.dir.createDirPath(io, ".fx/agents/session-reviewer");
    var settings = try parent.tmp.dir.createFile(io, ".fx/agents/session-reviewer/profile.json", .{});
    defer settings.close(io);
    try settings.writeStreamingAll(io, "{\"description\": \"Reads the session workspace\", \"tools\": [\"read_file\"]}");
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const sent = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "look", .profile = "session-reviewer" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, sent, "profile_unavailable") == null);
    try waitUntilQuiet(runtime);
    var registry = try parent.stateStore().load(alloc);
    defer registry.deinit(alloc);
    const started = registry.findPersistent("reviewer").?.started_with.?;
    try std.testing.expectEqual(profiles.Source.project, started.source);
    try std.testing.expectEqual(@as(usize, 1), started.tools.?.len);
    try std.testing.expectEqualStrings("read_file", started.tools.?[0]);

    // A child saved with only its profile's name loads it from the same place.
    const reloaded = try runtime.profile_cache.?.get("name-only-child", "session-reviewer", null);
    try std.testing.expectEqualStrings("read_file", reloaded.tools.?[0]);
}

test "a new subagent saves what its profile set, unless that would not fit in a spawn line" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var first = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "look"), .permission_mode = .ask, .created_at_ms = 1 };
    defer first.deinit(alloc);
    try registry.appendPersistent(alloc, "kid-fits", "fits", "", first);
    try registry.setProfile(alloc, "kid-fits", "reviewer");
    try Runtime.recordStartedWith(alloc, &registry, "kid-fits", "reviewer", .{ .source = .home, .permission_mode = .auto, .tools = &.{ "read_file", "!shell" }, .mcp_servers = &.{"github"} });
    const kept = registry.findById("kid-fits").?.started_with.?;
    try std.testing.expectEqual(types.PermissionMode.auto, kept.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 2), kept.tools.?.len);

    // Forty names of 90 bytes do not fit. The child saves none and reads its
    // profile by name, as a child from before this did, and a profile that
    // works today still starts a subagent.
    var second = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-2"), .message = try alloc.dupe(u8, "look"), .permission_mode = .ask, .created_at_ms = 1 };
    defer second.deinit(alloc);
    try registry.appendPersistent(alloc, "kid-big", "big", "", second);
    try registry.setProfile(alloc, "kid-big", "wide");
    const text_utils = @import("../shared/text_utils.zig");
    var names: [40][]const u8 = undefined;
    for (&names, 0..) |*slot, index| slot.* = try alloc.print("{s}{d}", .{ text_utils.repeat("t", 90), index });
    defer for (names) |name| alloc.free(name);
    try Runtime.recordStartedWith(alloc, &registry, "kid-big", "wide", .{ .source = .home, .tools = &names });
    try std.testing.expect(registry.findById("kid-big").?.started_with == null);
    try std.testing.expectEqualStrings("wide", registry.findById("kid-big").?.profile.?);
}

test "wait returns at once when nothing works, and when a report arrives" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .worker = &worker };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const quiet = try callTool(runtime, arena, .wait, "call-1", &worker);
    try std.testing.expect(std.mem.find(u8, quiet, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, quiet, "no report or message will arrive") != null);
    try std.testing.expect(std.mem.find(u8, quiet, "\"subagents\"") == null);
    // A model often waits here for a shell command that returned running,
    // so the reply points it at that command's own session_id.
    try std.testing.expect(std.mem.find(u8, quiet, "call shell with action interact and the session_id from that result") != null);
    try std.testing.expect(std.mem.find(u8, quiet, "shell-") == null);

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-2", &worker);
    try waitForRuns(&fixture, 1);
    // The work ends once the wait is about to block, so the wait began
    // while the subagent worked.
    const Releaser = struct {
        target: *MailboxFixture,
        blocked_in_time: bool = false,

        fn run(self: *@This()) void {
            // A wait that never blocks runs this to its limit; the test
            // fails on `blocked_in_time`, and the work still ends.
            WaitBlocking.blocked.waitTimeout(io_mod.getIo(), test_wait_limit) catch {};
            self.blocked_in_time = WaitBlocking.blocked.isSet();
            self.target.release.set(io_mod.getIo());
        }
    };
    WaitBlocking.arm();
    defer WaitBlocking.disarm();
    var releaser_state: Releaser = .{ .target = &fixture };
    var releaser = try TestThread.start(.event(&WaitBlocking.blocked), Releaser.run, .{&releaser_state});
    defer releaser.end();
    const woken = try callTool(runtime, arena, .wait, "call-3", &worker);
    releaser.join();
    if (!releaser_state.blocked_in_time) return waitRanOut(error.WaitNeverBlocked, "the wait was about to block");
    try std.testing.expect(std.mem.find(u8, woken, "A report or message arrived") != null);
    // The worker runs no turn the mail could join, so it starts the next.
    try std.testing.expect(std.mem.find(u8, woken, "It starts your next turn once this one ends, so end your turn to read it.") != null);
    // It names the subagent that was working when it began.
    try std.testing.expect(std.mem.find(u8, woken, "\"subagents\":[\"reviewer\"]") != null);
    try std.testing.expect(std.mem.find(u8, woken, "shell") == null);
    try std.testing.expectEqual(@as(usize, 1), worker.queuedPromptCount());
    const queued = worker.takeQueuedPrompt(alloc).?;
    defer worker_runtime.freeQueuedPrompt(alloc, queued);
    try std.testing.expectEqual(types.MessageAuthor.child, queued.author);
}

test "a wait that the restart's nudge ended says so even when the restart is put off before it answers" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .worker = &worker };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", &worker);
    try waitForRuns(&fixture, 1);
    // The restart's nudge is waiting for the wait to take it, and a prompt
    // has already put the restart off: the moment between the wait taking
    // the nudge and reading the restart flag.
    {
        worker.worker_mutex.lockUncancelable(io_mod.getIo());
        defer worker.worker_mutex.unlock(io_mod.getIo());
        worker.mail_nudged = true;
        worker.yield_nudged = true;
    }
    try std.testing.expect(!worker.stopsForRestart());
    const ended = try callTool(runtime, arena, .wait, "call-2", &worker);
    try std.testing.expect(std.mem.find(u8, ended, "An upgrade restart ended this wait early") != null);
    try std.testing.expect(std.mem.find(u8, ended, "ended without a report") == null);

    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}

fn runWaitWithCancel(
    runtime: *Runtime,
    arena: Allocator,
    invocation_id: []const u8,
    worker: *worker_runtime.WorkerRuntime,
    cancel: *std.atomic.Value(bool),
) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(std.testing.allocator, .wait);
    defer request.deinit(std.testing.allocator);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = runtime.root_id,
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .cancel_flag = cancel,
        .caller_worker = worker,
    });
}

fn expectBlockedWaitCancelledByExternalFlag(nudge: bool) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .worker = &worker };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", &worker);
    try waitForRuns(&fixture, 1);
    defer {
        fixture.release.set(io_mod.getIo());
        // Cleanup-only in defer; defer cannot propagate errors.
        waitUntilQuiet(runtime) catch {};
    }

    const CancelWait = struct {
        runtime: *Runtime,
        worker: *worker_runtime.WorkerRuntime,
        cancel: *std.atomic.Value(bool),
        err: ?anyerror = null,
        body: ?[]u8 = null,
        done: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            defer self.done.set(io_mod.getIo());
            var wait_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer wait_arena.deinit();
            if (runWaitWithCancel(self.runtime, wait_arena.allocator(), "call-2", self.worker, self.cancel)) |result| {
                self.body = std.testing.allocator.dupe(u8, result.body) catch null;
            } else |e| {
                self.err = e;
            }
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    var waiting = CancelWait{
        .runtime = runtime,
        .worker = &worker,
        .cancel = &cancel,
    };
    defer if (waiting.body) |b| alloc.free(b);
    WaitBlocking.arm();
    defer WaitBlocking.disarm();
    var thread = try TestThread.start(.with(&worker, worker_runtime.WorkerRuntime.requestCancel), CancelWait.run, .{&waiting});
    defer thread.end();
    WaitBlocking.blocked.waitTimeout(io_mod.getIo(), test_wait_limit) catch return waitRanOut(error.WaitNeverBlocked, "the wait was about to block");
    cancel.store(true, .seq_cst);
    if (nudge) worker.nudgeWaiter();
    waiting.done.waitTimeout(io_mod.getIo(), test_wait_limit) catch return waitRanOut(error.WaitIgnoredCancel, "wait to return after external cancel_flag was set");
    thread.join();
    if (waiting.body) |b| try std.testing.expectEqualStrings("", b);
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), waiting.err);
    try std.testing.expect(!worker.worker_cancel_requested.load(.seq_cst));
    try std.testing.expectError(error.Cancelled, runWaitWithCancel(runtime, arena, "call-3", &worker, &cancel));
}

test "wait returns error.Cancelled when an external cancel_flag is set without waking worker" {
    try expectBlockedWaitCancelledByExternalFlag(false);
}

test "wait returns error.Cancelled when nudgeWaiter follows an external cancel_flag" {
    try expectBlockedWaitCancelledByExternalFlag(true);
}

/// A report sink that keeps each report in a hand-off until the test gives
/// it to the caller's worker, as the app's does until its main loop runs
/// (`deliverReports` in src/core/app/app_agents_runtime.zig).
const HandOffSink = struct {
    worker: *worker_runtime.WorkerRuntime,
    held: std.atomic.Value(bool) = .init(false),
    /// Set once a report is held, for the test to wait on.
    posted: std.Io.Event = .unset,
    /// Set once `wait` observes the held report, so `handOver` delivers after it.
    checked: std.Io.Event = .unset,

    fn post(raw: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
        const self: *HandOffSink = @ptrCast(@alignCast(raw.?));
        self.held.store(true, .seq_cst);
        self.posted.set(io_mod.getIo());
    }

    fn waiting(raw: ?*anyopaque, _: *Runtime) bool {
        const self: *HandOffSink = @ptrCast(@alignCast(raw.?));
        const held = self.held.load(.seq_cst);
        if (held) self.checked.set(io_mod.getIo());
        return held;
    }

    /// Once `wait` has observed the held report, gives it to the worker, or
    /// with `drop` lets it go without posting it, as the app does for an agent
    /// that is gone. The mail leaves the hand-off only once the worker has it.
    fn handOver(self: *HandOffSink, drop: bool) void {
        _ = testing_event.setInTime(&self.checked);
        defer self.held.store(false, .seq_cst);
        if (drop) return;
        const text = std.testing.allocator.dupe(u8, "reviewer report") catch return;
        self.worker.postMail(std.testing.allocator, .{
            .prompt = text,
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .auto,
            .history = &.{},
            .grants = &.{},
            .author = .child,
            .mail = .report,
        }) catch std.testing.allocator.free(text);
    }
};

test "wait waits for a report its runtime still holds after the subagent went idle" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    var hand_off = HandOffSink{ .worker = &worker };
    runtime.report_sink = .{ .context = &hand_off, .post_fn = HandOffSink.post, .mail_waiting_fn = HandOffSink.waiting };

    for ([_]bool{ false, true }) |drop| {
        const call = if (drop) "call-dropped" else "call-delivered";
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = call } }, call, &worker);
        try waitForRuns(&fixture, if (drop) 2 else 1);
        fixture.release.set(io_mod.getIo());
        // The subagent is idle and its report is in the hand-off, not yet
        // on the worker: the window a slow main loop leaves open.
        try waitUntilQuiet(runtime);
        hand_off.posted.waitTimeout(io_mod.getIo(), test_wait_limit) catch |err| {
            std.debug.print("the hand-off was not posted in time\n", .{});
            return err;
        };
        try std.testing.expect(hand_off.held.load(.seq_cst));
        hand_off.posted.reset();
        hand_off.checked.reset();
        fixture.release.reset();
        var hand_over = try TestThread.start(.event(&hand_off.checked), HandOffSink.handOver, .{ &hand_off, drop });
        defer hand_over.end();
        const result = try callTool(runtime, arena, .wait, if (drop) "wait-dropped" else "wait-delivered", &worker);
        hand_over.join();
        errdefer std.debug.print("{s}: {s}\n", .{ call, result });
        if (drop) {
            // Mail the hand-off lets go without a post never comes, so the
            // wait does not block on it.
            try std.testing.expect(std.mem.find(u8, result, "no report or message will arrive") != null);
            try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
        } else {
            try std.testing.expect(std.mem.find(u8, result, "A report or message arrived") != null);
            try std.testing.expectEqual(@as(usize, 1), worker.queuedPromptCount());
            const queued = worker.takeQueuedPrompt(alloc).?;
            worker_runtime.freeQueuedPrompt(alloc, queued);
        }
    }
}

test "wait asks the model to answer the user's message first, once, before it waits" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .worker = &worker };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const steer = try runtime_execution_memory.steeringMessage(arena, "whats going on ?");
    const first_wait = [_]types.ToolCall{.{ .id = "w1", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }};
    const second_wait = [_]types.ToolCall{.{ .id = "w2", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }};
    const unanswered = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &first_wait },
    };
    const held = try waitWithTurn(runtime, arena, "w1", &worker, &unanswered);
    try std.testing.expect(std.mem.startsWith(u8, held, held_wait_prefix));

    // Told once, the next wait waits as usual: here nothing works, so it returns.
    const told = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &first_wait },
        .{ .role = .tool, .content = held, .tool_call_id = "w1", .tool_name = "subagent" },
        .{ .role = .assistant, .tool_calls = &second_wait },
    };
    const next = try waitWithTurn(runtime, arena, "w2", &worker, &told);
    try std.testing.expect(std.mem.find(u8, next, answer_owed) == null);
    try std.testing.expect(std.mem.find(u8, next, "no report or message will arrive") != null);

    // A wait toolbox ran keeps its call's id, under toolbox's name.
    const told_through_toolbox = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &first_wait },
        .{ .role = .tool, .content = held, .tool_call_id = "w1", .tool_name = "toolbox" },
        .{ .role = .assistant, .tool_calls = &second_wait },
    };
    const after_toolbox = try waitWithTurn(runtime, arena, "w2", &worker, &told_through_toolbox);
    try std.testing.expect(std.mem.find(u8, after_toolbox, answer_owed) == null);

    // Another result in the hold's very words is not fx's record of a hold.
    const read_call = [_]types.ToolCall{.{ .id = "r1", .name = "read_file", .arguments_json = "{}" }};
    const third_wait = [_]types.ToolCall{.{ .id = "w3", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }};
    const look_alike = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &read_call },
        .{ .role = .tool, .content = held, .tool_call_id = "r1", .tool_name = "read_file" },
        .{ .role = .assistant, .tool_calls = &third_wait },
    };
    const after_look_alike = try waitWithTurn(runtime, arena, "w3", &worker, &look_alike);
    try std.testing.expect(std.mem.find(u8, after_look_alike, answer_owed) != null);

    // Each wait in the step right after the steer is held back.
    const pair = [_]types.ToolCall{
        .{ .id = "w4", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" },
        .{ .id = "w5", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" },
    };
    const one_step = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &pair },
    };
    const first_of_pair = try waitWithTurn(runtime, arena, "w4", &worker, &one_step);
    try std.testing.expect(std.mem.find(u8, first_of_pair, answer_owed) != null);
    const second_of_pair = try waitWithTurn(runtime, arena, "w5", &worker, &one_step);
    try std.testing.expect(std.mem.find(u8, second_of_pair, answer_owed) != null);

    // Run one by one, wait, read, wait: the first held result is in the turn
    // before the second wait runs, which is still held back.
    const batch = [_]types.ToolCall{
        .{ .id = "w6", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" },
        .{ .id = "r2", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "w7", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" },
    };
    const batch_start = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &batch },
    };
    const held_first = try waitWithTurn(runtime, arena, "w6", &worker, &batch_start);
    try std.testing.expect(std.mem.find(u8, held_first, answer_owed) != null);
    const batch_middle = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &batch },
        .{ .role = .tool, .content = held_first, .tool_call_id = "w6", .tool_name = "subagent" },
        .{ .role = .tool, .content = "file text", .tool_call_id = "r2", .tool_name = "read_file" },
    };
    const held_second = try waitWithTurn(runtime, arena, "w7", &worker, &batch_middle);
    try std.testing.expect(std.mem.find(u8, held_second, answer_owed) != null);
    // Once the model replies after the held results, its next wait waits.
    const after_batch_wait = [_]types.ToolCall{.{ .id = "w8", .name = "subagent", .arguments_json = "{\"action\":\"wait\"}" }};
    const after_batch = [_]types.ChatMessage{
        .{ .role = .user, .content = steer },
        .{ .role = .assistant, .tool_calls = &batch },
        .{ .role = .tool, .content = held_first, .tool_call_id = "w6", .tool_name = "subagent" },
        .{ .role = .tool, .content = "file text", .tool_call_id = "r2", .tool_name = "read_file" },
        .{ .role = .tool, .content = held_second, .tool_call_id = "w7", .tool_name = "subagent" },
        .{ .role = .assistant, .tool_calls = &after_batch_wait },
    };
    const after_batch_result = try waitWithTurn(runtime, arena, "w8", &worker, &after_batch);
    try std.testing.expect(std.mem.find(u8, after_batch_result, answer_owed) == null);
}

fn waitWithTurn(runtime: *Runtime, arena: Allocator, invocation_id: []const u8, worker: *worker_runtime.WorkerRuntime, turn: []const types.ChatMessage) ![]const u8 {
    var request = try model_contract.validateRequest(std.testing.allocator, .wait);
    defer request.deinit(std.testing.allocator);
    const result = try runtime.executeManaged(arena, &request, .{
        .caller_id = runtime.root_id,
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .caller_worker = worker,
        .turn_messages = turn,
    });
    return result.body;
}

test "a user's message that ends a wait reads as the user's, not as a subagent's report" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .worker = &worker };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", &worker);
    try waitForRuns(&fixture, 1);
    try worker.enqueuePrompt(alloc, .{
        .author = .user,
        .prompt = try alloc.dupe(u8, "whats going on ?"),
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    });
    const steered = try callTool(runtime, arena, .wait, "call-2", &worker);
    try std.testing.expect(std.mem.find(u8, steered, "The user sent a message.") != null);
    try std.testing.expect(std.mem.find(u8, steered, "No subagent report arrived.") != null);
    // No turn runs here, so the message waits for the next turn, which answers it.
    try std.testing.expect(std.mem.find(u8, steered, "Answer the user") == null);
    try std.testing.expect(std.mem.find(u8, steered, "A report or message arrived") == null);
    const typed = worker.takeQueuedPrompt(alloc).?;
    defer worker_runtime.freeQueuedPrompt(alloc, typed);
    try std.testing.expectEqual(types.MessageAuthor.user, typed.author);

    // The reviewer's report, once it comes, still reads as a report.
    fixture.release.set(io_mod.getIo());
    const reported = try callTool(runtime, arena, .wait, "call-3", &worker);
    try std.testing.expect(std.mem.find(u8, reported, "A report or message arrived.") != null);
    try std.testing.expect(std.mem.find(u8, reported, "The user sent a message") == null);
    const report = worker.takeQueuedPrompt(alloc).?;
    defer worker_runtime.freeQueuedPrompt(alloc, report);
    try std.testing.expectEqual(types.MessageAuthor.child, report.author);
}

test "a wait while a root's session switch holds the caller says the report starts the next turn" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var fixture = MailboxFixture{ .worker = &worker };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // A turn runs, and a report waits to join it.
    worker.worker_processing = true;
    worker.active_turn_id = 9;
    try worker.postMail(alloc, .{
        .author = .child,
        .prompt = try alloc.dupe(u8, "report"),
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    });

    // The hold keeps the report out of this turn, so wait does not say it follows.
    _ = worker.holdForParentSwitch();
    const held = try callTool(runtime, arena, .wait, "call-1", &worker);
    try std.testing.expect(std.mem.find(u8, held, reads_next_one) != null);
    try std.testing.expect(std.mem.find(u8, held, reads_now_one) == null);

    _ = worker.releaseParentSwitchHold();
    const released = try callTool(runtime, arena, .wait, "call-2", &worker);
    try std.testing.expect(std.mem.find(u8, released, reads_now_one) != null);
    worker.worker_processing = false;
    const report = worker.takeQueuedPrompt(alloc).?;
    worker_runtime.freeQueuedPrompt(alloc, report);
}

test "a subagent that reports never stays quiet when its work completes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "quiet", .message = "go", .report = "never" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, status, "quiet: idle, last work completed, reports never") != null);
}

/// Holds the host in the gap where it has told the owner a work ended and
/// has not yet cleared the child's busy flag (`end_test_controls.zig`).
const SettleGap = struct {
    var entered: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm() void {
        entered = .unset;
        go = .unset;
        end_test_controls.test_settle_hold = hold;
    }

    fn disarm() void {
        end_test_controls.test_settle_hold = null;
    }

    /// The hold after the host finishes a turn that ended before its work
    /// opened, with the lock released and before it settles the child again,
    /// with the same two events as `arm`.
    fn armInSettle() void {
        entered = .unset;
        go = .unset;
        end_test_controls.test_in_settle_hold = hold;
    }

    fn disarmInSettle() void {
        end_test_controls.test_in_settle_hold = null;
    }

    fn hold(_: []const u8) void {
        entered.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }
};

/// A trace file for the `mailbox` scope, which the host's trace lines go to in
/// these tests.
const GapTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(self: *GapTrace, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        defer alloc.free(root);
        self.path = try std.Io.Dir.path.join(alloc, &.{ root, "gap.log" });
        errdefer alloc.free(self.path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, self.path, "mailbox");
    }

    fn deinit(self: *GapTrace, alloc: Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    /// Reads the first 64 KiB, which holds every line a test of this scope
    /// writes. The host appends to the file while a test polls it, so this
    /// reads from offset 0 into a fixed buffer.
    fn has(self: *const GapTrace, needle: []const u8) bool {
        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{}) catch return false;
        defer file.close(io_mod.getIo());
        var buf: [64 * 1024]u8 = undefined;
        const n = file.readPositionalAll(io_mod.getIo(), &buf, 0) catch return false;
        return std.mem.find(u8, buf[0..n], needle) != null;
    }
};

/// What every gap test builds: a parent log, main's worker, a fixture that
/// runs the children, and the host. Its parts point at each other, so it stays
/// where `init` built it.
const GapFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    armed: bool,

    const Options = struct {
        /// The first run of a child waits for its release.
        hold: bool = false,
        /// The report sink takes nothing, as when the owner is gone.
        refuse_reports: bool = false,
        /// Hold the host in the gap at every end. A test that needs an end
        /// first arms the hold itself, with `arm`.
        armed: bool = true,
    };

    fn init(self: *GapFixture, options: Options) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.worker = .{};
        errdefer self.worker.deinit(alloc);
        self.fixture = .{ .hold = options.hold, .worker = &self.worker, .refuse_reports = options.refuse_reports };
        errdefer self.fixture.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        self.armed = false;
        if (options.armed) self.arm();
    }

    /// Releases a held host first, so the runtime can join it.
    fn deinit(self: *GapFixture) void {
        const alloc = std.testing.allocator;
        SettleGap.go.set(io_mod.getIo());
        if (self.armed) SettleGap.disarm();
        self.runtime.deinit();
        self.fixture.deinit();
        self.worker.deinit(alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arm(self: *GapFixture) void {
        SettleGap.arm();
        self.armed = true;
    }

    fn arena(self: *GapFixture) Allocator {
        return self.arena_state.allocator();
    }

    /// Calls the subagent tool as main's model would.
    fn call(self: *GapFixture, input: model_contract.RequestInput, invocation_id: []const u8) ![]const u8 {
        return callTool(self.runtime, self.arena(), input, invocation_id, null);
    }

    /// Starts `reviewer`'s first work, which owes main a report, and waits for
    /// it to end. Drops the report, so what follows has nothing queued, and
    /// returns the child's id.
    fn finishFirstWork(self: *GapFixture) ![]const u8 {
        _ = try self.call(.{ .message = .{ .agent = "reviewer", .message = "go" } }, "call-1");
        try waitUntilQuiet(self.runtime);
        const first = self.worker.takeQueuedPrompt(std.testing.allocator).?;
        worker_runtime.freeQueuedPrompt(std.testing.allocator, first);
        return reviewerId(self.runtime, self.arena());
    }

    const BeganTurn = struct { child_id: []const u8, turn: []u8 };

    /// Sends "first" as "call-1", waits for its run, and begins a user's turn
    /// on the child while that work runs. The caller frees `turn`.
    fn beginTurnWhileFirstWorkRuns(self: *GapFixture) !BeganTurn {
        _ = try self.call(.{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1");
        try waitForRuns(&self.fixture, 1);
        const child_id = try reviewerId(self.runtime, self.arena());
        const turn = self.runtime.beginTurnWork(std.testing.allocator, child_id, .user, null, null).?;
        return .{ .child_id = child_id, .turn = turn };
    }
};

/// Set once a `wait` has found that something can still arrive and is about
/// to block (`end_test_controls.noteWaitBlocking`).
const WaitBlocking = struct {
    var blocked: std.Io.Event = .unset;

    fn arm() void {
        blocked = .unset;
        end_test_controls.test_wait_blocking = note;
    }

    fn disarm() void {
        end_test_controls.test_wait_blocking = null;
    }

    fn note() void {
        blocked.set(io_mod.getIo());
    }
};

/// One `wait` call on its own thread, as main's worker makes it.
const GapWait = struct {
    runtime: *Runtime,
    worker: *worker_runtime.WorkerRuntime,
    /// A child the registry must no longer list when the wait returns. The
    /// wait's own thread reads the registry as it returns, in `listed_at_return`.
    child_id: ?[]const u8 = null,
    listed_at_return: bool = false,
    body: ?[]u8 = null,
    done: std.Io.Event = .unset,
    thread: std.Thread = undefined,

    fn run(self: *GapWait) void {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        if (callTool(self.runtime, arena_state.allocator(), .wait, "gap-wait", self.worker)) |text| {
            self.body = std.testing.allocator.dupe(u8, text) catch null;
        } else |_| {}
        if (self.child_id) |id| self.listed_at_return = registryLists(self.runtime, id);
        self.done.set(io_mod.getIo());
    }

    fn start(self: *GapWait) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Starts the wait, and returns once it is about to block: the host has
    /// found that something can still arrive and sends `noteWaitBlocking`
    /// right before it blocks. On failure the wait's thread is joined first,
    /// then the hook is disarmed, because that thread may still read the hook
    /// until it has returned.
    fn startBlocked(self: *GapWait) !void {
        WaitBlocking.arm();
        errdefer WaitBlocking.disarm();
        try self.start();
        WaitBlocking.blocked.waitTimeout(io_mod.getIo(), test_wait_limit) catch {
            self.worker.requestCancel();
            self.thread.join();
            WaitBlocking.disarm();
            std.debug.print("wait never blocked\n", .{});
            return error.WaitNeverBlocked;
        };
        WaitBlocking.disarm();
    }

    /// Joins the wait's thread and returns what it said, which the caller
    /// frees. Fails with `error.WaitBlockedWhileNothingWorks` when it has not
    /// returned within `test_wait_limit`; it is then cancelled so the test can
    /// finish.
    fn finish(self: *GapWait) ![]u8 {
        self.done.waitTimeout(io_mod.getIo(), test_wait_limit) catch {
            self.worker.requestCancel();
            self.thread.join();
            std.debug.print("wait stayed blocked after the end settled\n", .{});
            return error.WaitBlockedWhileNothingWorks;
        };
        self.thread.join();
        return self.body orelse error.WaitFailed;
    }
};

/// Whether the registry lists `child_id`. An unreadable registry counts as
/// listing it.
fn registryLists(runtime: *Runtime, child_id: []const u8) bool {
    var registry = runtime.managed.state_store.load(std.testing.allocator) catch return true;
    defer registry.deinit(std.testing.allocator);
    return registry.findById(child_id) != null;
}

/// Starts a `wait` once the host is held in the gap, lets the end go, and
/// returns what `wait` said, which the caller frees. By then `wait` has seen
/// the child working and is about to block, so only the end can wake it
/// (`tests/tla/subagent/WaitNudge.tla`: `wait` always returns).
fn waitInSettleGap(gap: *GapFixture) ![]u8 {
    defer SettleGap.go.set(io_mod.getIo());
    SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit) catch {
        std.debug.print("host never reached the gap\n", .{});
        return error.HostNeverReachedTheGap;
    };
    var waiting = GapWait{ .runtime = gap.runtime, .worker = &gap.worker };
    try waiting.startBlocked();
    SettleGap.go.set(io_mod.getIo());
    return waiting.finish();
}

/// Checks that `wait` said the end left no report, and prints what it said
/// when it did not.
fn expectEndedWithoutReport(said: []const u8) !void {
    if (std.mem.find(u8, said, "ended without a report") != null) return;
    std.debug.print("wait said: {s}\n", .{said});
    return error.TestUnexpectedResult;
}

/// One `wait` call with nothing held, returning what it said, which the
/// caller frees.
fn boundedWait(gap: *GapFixture) ![]u8 {
    var waiting = GapWait{ .runtime = gap.runtime, .worker = &gap.worker };
    try waiting.start();
    return waiting.finish();
}

test "a wait that starts as a subagent's work ends with nothing to report still returns" {
    var gap: GapFixture = undefined;
    try gap.init(.{});
    defer gap.deinit();

    // Its rule is never, so a completed work owes no report.
    _ = try gap.call(.{ .message = .{ .agent = "quiet", .message = "go", .report = "never" } }, "call-1");
    const said = try waitInSettleGap(&gap);
    defer std.testing.allocator.free(said);
    try expectEndedWithoutReport(said);
    try waitUntilQuiet(gap.runtime);
    try std.testing.expectEqual(@as(usize, 0), gap.fixture.reportCount());
}

test "a wait that starts as the parent's stop ends a subagent's turn still returns" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .hold = true });
    defer gap.deinit();

    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1");
    try waitForRuns(&gap.fixture, 1);
    // The stop answers for the turn it ends, so that end owes no report.
    _ = try gap.call(.{ .stop = .{ .agent = "reviewer" } }, "call-2");
    const said = try waitInSettleGap(&gap);
    defer std.testing.allocator.free(said);
    try expectEndedWithoutReport(said);
    try waitUntilQuiet(gap.runtime);
    try std.testing.expectEqual(@as(usize, 0), gap.fixture.reportCount());
}

test "a wait that starts as a report its owner's sink refuses is held still returns" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .refuse_reports = true });
    defer gap.deinit();

    // The work owes a report, which the sink refuses, so none is posted.
    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "go" } }, "call-1");
    const said = try waitInSettleGap(&gap);
    defer std.testing.allocator.free(said);
    try expectEndedWithoutReport(said);
    try waitUntilQuiet(gap.runtime);
    try std.testing.expectEqual(@as(usize, 0), gap.fixture.reportCount());
    try std.testing.expectEqual(@as(usize, 0), gap.worker.queuedPromptCount());
}

test "a wait that starts as the parent's close ends a subagent's turn still returns" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .hold = true });
    defer gap.deinit();

    _ = try gap.call(.{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1");
    try waitForRuns(&gap.fixture, 1);
    _ = try gap.call(.{ .close = .{ .agent = "reviewer" } }, "call-2");
    const said = try waitInSettleGap(&gap);
    defer std.testing.allocator.free(said);
    try expectEndedWithoutReport(said);
    try waitUntilQuiet(gap.runtime);
    try std.testing.expectEqual(@as(usize, 0), gap.fixture.reportCount());
}

test "a wait that starts as the user's turn on a subagent ends with nothing to report still returns" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .armed = false });
    defer gap.deinit();

    const child_id = try gap.finishFirstWork();
    // The final rule reports only a user's turn that fails.
    const work_id = gap.runtime.beginUserWork(std.testing.allocator, child_id, null, null).?;
    defer std.testing.allocator.free(work_id);
    gap.arm();
    var ender = try TestThread.start(.event(&SettleGap.go), endUserWorkOnThread, .{ gap.runtime, child_id, work_id, child_state.Outcome.completed });
    defer ender.end();
    const said = waitInSettleGap(&gap);
    SettleGap.go.set(io_mod.getIo());
    ender.join();
    const text = try said;
    defer std.testing.allocator.free(text);
    try expectEndedWithoutReport(text);
    try waitUntilQuiet(gap.runtime);
    try std.testing.expectEqual(@as(usize, 1), gap.fixture.reportCount());
}

fn endUserWorkOnThread(host: *Runtime, child: []const u8, work: []const u8, outcome: child_state.Outcome) void {
    host.endUserWork(child, work, outcome, "");
}

test "a wait that starts before and after the user's turn on a closing subagent ends still returns" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .armed = false });
    defer gap.deinit();

    const child_id = try gap.finishFirstWork();
    const work_id = gap.runtime.beginUserWork(std.testing.allocator, child_id, null, null).?;
    defer std.testing.allocator.free(work_id);
    // The user's turn keeps the subagent working, so this wait blocks.
    var waiting = GapWait{ .runtime = gap.runtime, .worker = &gap.worker, .child_id = child_id };
    try waiting.startBlocked();
    // The parent closes the subagent meanwhile, and the turn then ends.
    const closed = (try gap.runtime.closeChild(child_id, .parent)).?;
    try std.testing.expect(closed.stopped);
    gap.runtime.endUserWork(child_id, work_id, .cancelled, "");

    const during = try waiting.finish();
    defer std.testing.allocator.free(during);
    try std.testing.expect(std.mem.find(u8, during, "ended without a report") != null);
    // Once it returns, the subagent is gone from the registry.
    try std.testing.expect(!waiting.listed_at_return);

    const said = try boundedWait(&gap);
    defer std.testing.allocator.free(said);
    try std.testing.expect(std.mem.find(u8, said, "no report or message will arrive") != null);
    try std.testing.expect(!registryLists(gap.runtime, child_id));
}

/// Whether the worker's sticky nudge flag is set.
fn nudgeSet(worker: *worker_runtime.WorkerRuntime) bool {
    worker.worker_mutex.lockUncancelable(io_mod.getIo());
    defer worker.worker_mutex.unlock(io_mod.getIo());
    return worker.mail_nudged;
}

test "a user's turn on a closing subagent writes the close before it nudges main's wait" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .armed = false });
    defer gap.deinit();

    const child_id = try gap.finishFirstWork();
    const work_id = gap.runtime.beginUserWork(std.testing.allocator, child_id, null, null).?;
    defer std.testing.allocator.free(work_id);
    _ = (try gap.runtime.closeChild(child_id, .parent)).?;
    // Main's wait is registered, as `waitForMail` registers it first, so a
    // nudge sets the worker's flag and stays set.
    gap.runtime.setWaiter(&gap.worker);
    defer gap.runtime.setWaiter(null);
    gap.arm();
    var ender = try TestThread.start(.event(&SettleGap.go), endUserWorkOnThread, .{ gap.runtime, child_id, work_id, child_state.Outcome.cancelled });
    defer ender.end();
    // The end has finished the work in the log and is held before it settles.
    try SettleGap.entered.waitTimeout(io_mod.getIo(), test_wait_limit);
    // Hold the registry: the close write cannot finish. settleClose marks the
    // child settling, and keeps it on the closing list, before it waits for
    // the registry.
    var registry_lock = gap.runtime.managed.state_store.acquireLock();
    var registry_released = false;
    defer if (!registry_released) registry_lock.release();
    SettleGap.go.set(io_mod.getIo());
    try waitForClose(gap.runtime, child_id, .settling);
    // The close is next, and the nudge must not have come yet.
    const nudged_before_close = nudgeSet(&gap.worker);
    registry_lock.release();
    registry_released = true;
    ender.join();
    try std.testing.expect(!nudged_before_close);
    try std.testing.expect(nudgeSet(&gap.worker));
    try std.testing.expect(!registryLists(gap.runtime, child_id));
}

/// A hold at `end_test_controls.test_hold_close_settle`: the end of a user's
/// turn, once it has cleared the child's busy flag, waits here before it
/// settles the close.
const HeldCloseSettle = HeldAt(end_test_controls, "test_hold_close_settle");

/// A hold at the write of a close, after the close marks the child as being
/// written (`close_test_controls.test_hold`).
const HeldCloseWrite = HeldAt(close_test_controls, "test_hold");

/// Closes `child_id` as its parent on the calling thread, for a test that lands
/// a close from another thread. A thread cannot return an error, so a failed
/// close leaves `closed` false, and the test asserts it.
fn closeChildOnThread(runtime: *Runtime, child_id: []const u8, closed: *bool) void {
    closed.* = (runtime.closeChild(child_id, .parent) catch return) != null;
}

test "a close that lands as a user's turn ends is written before main's wait is nudged" {
    var gap: GapFixture = undefined;
    try gap.init(.{ .armed = false });
    defer gap.deinit();

    const child_id = try gap.finishFirstWork();
    const work_id = gap.runtime.beginUserWork(std.testing.allocator, child_id, null, null).?;
    defer std.testing.allocator.free(work_id);
    // Main's wait is registered, as `waitForMail` registers it first, so a
    // nudge sets the worker's flag and stays set.
    gap.runtime.setWaiter(&gap.worker);
    defer gap.runtime.setWaiter(null);
    HeldCloseSettle.arm();
    defer HeldCloseSettle.clear();
    HeldCloseWrite.arm();
    defer HeldCloseWrite.clear();

    var ender = try TestThread.start(.call(HeldCloseSettle.release), endUserWorkOnThread, .{ gap.runtime, child_id, work_id, child_state.Outcome.cancelled });
    defer ender.end();
    // The end has cleared the child's busy flag and is held before it settles.
    try HeldCloseSettle.waitHeld();

    // A close that lands now finds the child idle, so it settles the close
    // itself, and that thread is held in the write.
    var closed = false;
    var closer = try TestThread.start(.call(HeldCloseWrite.release), closeChildOnThread, .{ gap.runtime, child_id, &closed });
    defer closer.end();
    try HeldCloseWrite.waitHeld();

    // The end goes on while the close is still held in its write.
    HeldCloseSettle.release();
    ender.join();
    const nudged_while_write_held = nudgeSet(&gap.worker);
    try std.testing.expect(!nudged_while_write_held);
    try std.testing.expect(registryLists(gap.runtime, child_id));

    // The write goes on: the close is written, and then main's wait is nudged.
    HeldCloseWrite.release();
    closer.join();
    try std.testing.expect(closed);
    try std.testing.expect(!registryLists(gap.runtime, child_id));
    try std.testing.expect(nudgeSet(&gap.worker));
}

test "rebinding a moved host context moves its report sink too" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var before = MailboxFixture{};
    defer before.deinit();
    var after = MailboxFixture{};
    defer after.deinit();
    const runtime = try mailboxRuntime(alloc, &before, &parent);
    defer runtime.deinit();
    runtime.rebindHost(&after, .{ .resolve_fn = MailboxFixture.resolve });
    try std.testing.expectEqual(@as(?*anyopaque, &after), runtime.report_sink.?.context);
    try std.testing.expectEqual(@as(?*anyopaque, &after), runtime.child_runner.context);
}

test "the root has no parent to message" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const body = try callTool(runtime, arena, .{ .message = .{ .agent = "parent", .message = "done" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, body, "no_parent") != null);
}

/// One call of the subagent tool as `caller_id`, as its model would make it.
fn callToolAs(runtime: *Runtime, arena: Allocator, caller_id: []const u8, input: model_contract.RequestInput, invocation_id: []const u8) ![]const u8 {
    var request = try model_contract.validateRequest(std.testing.allocator, input);
    defer request.deinit(std.testing.allocator);
    const result = try runtime.executeManaged(arena, &request, .{
        .caller_id = caller_id,
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    return result.body;
}

/// Adds a line to `problems` unless `body` refuses with `code` and its
/// `result` is one short sentence for the model.
fn checkRefusalSentence(problems: *std.ArrayList(u8), scenario: []const u8, code: []const u8, body: []const u8) !void {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    const sentence: ?[]const u8 = if (object.get("result")) |value| (if (value == .string) value.string else null) else null;
    const ok = object.get("ok").?.bool;
    const got_code = if (object.get("error_code").? == .string) object.get("error_code").?.string else "";
    const fits = if (sentence) |text|
        text.len > 0 and text.len <= 400 and text[text.len - 1] == '.' and std.mem.findScalar(u8, text, '\n') == null
    else
        false;
    if (!ok and std.mem.eql(u8, got_code, code) and fits) return;
    try problems.print(alloc, "{s}: expected a {s} refusal with a one-line sentence, got {s}\n", .{ scenario, code, body });
}

/// A sink whose agent is gone, for a message to a parent that cannot take it.
fn postGone(_: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
    return error.AgentGone;
}

/// A sink whose queue is full.
fn postFull(_: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
    return error.QueueFull;
}

/// A sink whose receiver stops its turn for fx's restart.
fn postRestarting(_: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
    return error.ReceiverRestarting;
}

/// A sink that posts into a real worker queue, as the app's, `fx ask`'s and
/// ACP's do, so the cap on messages is that queue's own.
fn postToWorker(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
    const worker: *worker_runtime.WorkerRuntime = @ptrCast(@alignCast(raw.?));
    const alloc = std.testing.allocator;
    const text = try alloc.dupe(u8, delivery.message.text);
    worker.postMail(alloc, .{
        .prompt = text,
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
        .author = .child,
        .mail = .message,
    }) catch |err| {
        alloc.free(text);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.QueueFull => error.QueueFull,
            else => error.AgentGone,
        };
    };
}

test "every refusal the host returns tells the model what happened and what to do next" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    try parent.tmp.dir.createDirPath(io_mod.getIo(), ".fx/agents/other");
    var other_profile = try parent.tmp.dir.createFile(io_mod.getIo(), ".fx/agents/other/profile.json", .{});
    defer other_profile.close(io_mod.getIo());
    try other_profile.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Other\", \"tools\": [\"read_file\"]}");
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    var problems: std.ArrayList(u8) = .empty;
    defer problems.deinit(alloc);

    // A subagent that is working until the test releases it.
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);

    try checkRefusalSentence(&problems, "instructions for a working subagent", "child_busy", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again", .instructions = "New rules." } }, "call-1", null));
    try checkRefusalSentence(&problems, "profile for an existing subagent", "override_after_create", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again", .profile = "other" } }, "call-2", null));
    try checkRefusalSentence(&problems, "a call id reused with another message", "operation_conflict", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "another" } }, "call-0", null));
    try checkRefusalSentence(&problems, "stop of an unknown name", "child_unavailable", try callTool(runtime, arena, .{ .stop = .{ .agent = "ghost" } }, "call-3", null));
    try checkRefusalSentence(&problems, "close of an unknown name", "child_unavailable", try callTool(runtime, arena, .{ .close = .{ .agent = "ghost" } }, "call-4", null));
    try checkRefusalSentence(&problems, "status of an unknown name", "child_unavailable", try callTool(runtime, arena, .{ .status = .{ .agent = "ghost" } }, "call-5", null));
    try checkRefusalSentence(&problems, "a subagent that manages subagents", "caller_unavailable", try callToolAs(runtime, arena, "some-child", .{ .status = .{} }, "call-6"));
    try checkRefusalSentence(&problems, "wait without a worker", "wait_unavailable", try callTool(runtime, arena, .wait, "call-7", null));

    // The root has no parent, and a parent that cannot take a message.
    try checkRefusalSentence(&problems, "the root messages its parent", "no_parent", try callTool(runtime, arena, .{ .message = .{ .agent = "parent", .message = "done" } }, "call-8", null));
    const sink = runtime.report_sink;
    defer runtime.report_sink = sink;
    runtime.report_sink = null;
    try checkRefusalSentence(&problems, "no sink for the message", "no_parent", try callTool(runtime, arena, .{ .message = .{ .agent = "parent", .message = "done" } }, "call-9", null));
    runtime.owner_has_parent = true;
    defer runtime.owner_has_parent = false;
    runtime.report_sink = .{ .context = null, .post_fn = postGone };
    try checkRefusalSentence(&problems, "the parent is gone", "no_parent", try callTool(runtime, arena, .{ .message = .{ .agent = "parent", .message = "done" } }, "call-10", null));
    runtime.report_sink = .{ .context = null, .post_fn = postFull };
    try checkRefusalSentence(&problems, "the parent's queue is full", "queue_full", try callTool(runtime, arena, .{ .message = .{ .agent = "parent", .message = "done" } }, "call-11", null));
    runtime.report_sink = .{ .context = null, .post_fn = postRestarting };
    const restarting = try callTool(runtime, arena, .{ .message = .{ .agent = "parent", .message = "done" } }, "call-11r", null);
    try checkRefusalSentence(&problems, "the parent restarts for an upgrade", "no_parent", restarting);
    if (std.mem.find(u8, restarting, "stop for an upgrade restart") == null) try problems.print(alloc, "the parent restarts for an upgrade: the refusal does not name the restart: {s}\n", .{restarting});
    runtime.report_sink = sink;

    // A subagent that is being closed.
    try runtime.closing.append(alloc, .{ .id = try alloc.dupe(u8, child_id) });
    try checkRefusalSentence(&problems, "message to a closing subagent", "child_closing", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-12", null));
    alloc.free(runtime.closing.pop().?.id);

    // A working subagent whose turn the message cannot reach.
    runtime.managed.closed = true;
    try checkRefusalSentence(&problems, "the owner is closed", "state_unavailable", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-13", null));
    runtime.managed.closed = false;
    runtime.managed.slots.items[0].shutdown.store(true, .seq_cst);
    try checkRefusalSentence(&problems, "the turn is shutting down", "child_cancelled", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-14", null));
    runtime.managed.slots.items[0].shutdown.store(false, .seq_cst);

    // A working subagent that already holds as many waiting messages as it takes.
    for (0..Runtime.max_pending_per_child) |index| {
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "more" } }, try arena.print("fill-{d}", .{index}), null);
    }
    try checkRefusalSentence(&problems, "the subagent's queue is full", "queue_full", try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one too many" } }, "call-15", null));

    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqualStrings("", problems.items);
}

test "a refusal reaches the model as its code with the sentence that says what to do next" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    try parent.tmp.dir.createDirPath(io_mod.getIo(), ".fx/agents/other");
    var other_profile = try parent.tmp.dir.createFile(io_mod.getIo(), ".fx/agents/other/profile.json", .{});
    defer other_profile.close(io_mod.getIo());
    try other_profile.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Other\", \"tools\": [\"read_file\"]}");
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-0", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "fixer", .message = "second" } }, "call-1", null);
    try waitForRuns(&fixture, 2);

    // The working subagent keeps its instructions and its conversation.
    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"result\":\"The subagent is busy, and instructions can only be set while it is idle. Send the message again without instructions, or wait for its report and then send it with them.\",\"error_code\":\"child_busy\"}",
        try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again", .instructions = "New rules." } }, "call-2", null),
    );
    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"result\":\"This subagent keeps the profile it started in: a message cannot change its profile. Send the message again without profile, or close the subagent and start a new one with that profile, which loses its conversation.\",\"error_code\":\"override_after_create\"}",
        try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again", .profile = "other" } }, "call-3", null),
    );
    // A name no subagent bears gets the names that are open.
    const ghost = "{\"ok\":false,\"result\":\"No open subagent is named \\\"ghost\\\". Open subagents: reviewer, fixer.\",\"error_code\":\"child_unavailable\"}";
    try std.testing.expectEqualStrings(ghost, try callTool(runtime, arena, .{ .stop = .{ .agent = "ghost" } }, "call-4", null));
    try std.testing.expectEqualStrings(ghost, try callTool(runtime, arena, .{ .close = .{ .agent = "ghost" } }, "call-5", null));
    try std.testing.expectEqualStrings(ghost, try callTool(runtime, arena, .{ .status = .{ .agent = "ghost" } }, "call-6", null));
    // The refusals changed nothing: both subagents still work.
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));

    // The two are closed so no thread outlives the test. Which of them the
    // list still names depends on when each turn ends, so nothing reads it.
    _ = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-7", null);
    _ = try callTool(runtime, arena, .{ .close = .{ .agent = "fixer" } }, "call-8", null);
    try waitUntilQuiet(runtime);
}

test "a parent queue that one subagent filled refuses another that sent nothing, and the sentence says whose messages it counts" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    // The parent's turn runs, so what its subagents send waits in its queue.
    var parent_worker = worker_runtime.WorkerRuntime{};
    defer parent_worker.deinit(alloc);
    parent_worker.worker_processing = true;
    parent_worker.active_turn_id = 9;
    runtime.report_sink = .{ .context = &parent_worker, .post_fn = postToWorker };

    // alpha sends as many messages as the queue takes.
    for (0..agent_frame.queue_cap) |index| {
        const sent = try callToolAs(runtime, arena, "alpha-1", .{ .message = .{ .agent = "parent", .message = "a note" } }, try arena.print("alpha-{d}", .{index}));
        try std.testing.expectStringStartsWith(sent, "{\"ok\":true");
    }
    const full =
        "{\"ok\":false,\"result\":\"Your parent already has 64 messages from its subagents waiting, the most it holds. Put the rest in your final reply.\",\"error_code\":\"queue_full\"}";
    // beta has sent none, and the queue is full for it all the same.
    try std.testing.expectEqualStrings(full, try callToolAs(runtime, arena, "beta-1", .{ .message = .{ .agent = "parent", .message = "a note" } }, "beta-0"));
    try std.testing.expectEqualStrings(full, try callToolAs(runtime, arena, "alpha-1", .{ .message = .{ .agent = "parent", .message = "a note" } }, "alpha-more"));
}

test "a name no subagent bears, with no subagent ever started, says there are none open" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const none_open = "{\"ok\":false,\"result\":\"No open subagent is named \\\"ghost\\\". You have no open subagents.\",\"error_code\":\"child_unavailable\"}";
    try std.testing.expectEqualStrings(none_open, try callTool(runtime, arena, .{ .stop = .{ .agent = "ghost" } }, "call-1", null));
    try std.testing.expectEqualStrings(none_open, try callTool(runtime, arena, .{ .close = .{ .agent = "ghost" } }, "call-2", null));
    try std.testing.expectEqualStrings(none_open, try callTool(runtime, arena, .{ .status = .{ .agent = "ghost" } }, "call-3", null));
}

test "a message that would start a subagent past the session's limit says what to close, and closing one lifts it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // One subagent that really ran, and so can be messaged.
    const first = try callTool(runtime, arena, .{ .message = .{ .agent = "keeper", .message = "go" } }, "call-keeper", null);
    try std.testing.expectStringStartsWith(first, "{\"ok\":true");
    try waitUntilQuiet(runtime);
    // The rest of the limit is taken by subagents that only the registry knows.
    {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try runtime.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        while (registry.children.len < child_state.max_children) {
            const id = try session_store.generateSessionId(alloc);
            defer alloc.free(id);
            try registry.appendPersistent(alloc, id, try arena.print("worker-{d}", .{registry.children.len}), "", .{
                .id = @constCast("fill-work"),
                .message = @constCast("go"),
                .created_at_ms = 1,
            });
        }
        try runtime.managed.state_store.save(alloc, registry);
    }

    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"result\":\"This session already has 256 open subagents, the most it holds. Close one you are done with, or send a message to one that exists.\",\"error_code\":\"host_failure\"}",
        try callTool(runtime, arena, .{ .message = .{ .agent = "overflow", .message = "one too many" } }, "call-over", null),
    );
    // A message to one that exists still goes through.
    const existing = try callTool(runtime, arena, .{ .message = .{ .agent = "keeper", .message = "again" } }, "call-existing", null);
    try std.testing.expectStringStartsWith(existing, "{\"ok\":true");
    try waitUntilQuiet(runtime);

    // Closing one frees its place at once.
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "keeper" } }, "call-close", null);
    try std.testing.expectStringStartsWith(closed, "{\"ok\":true");
    const started = try callTool(runtime, arena, .{ .message = .{ .agent = "overflow", .message = "now it fits" } }, "call-fits", null);
    try std.testing.expectStringStartsWith(started, "{\"ok\":true");
    try waitUntilQuiet(runtime);
}

test "a quiet note for a child this host does not have posts nothing" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const Count = struct {
        posts: usize = 0,
        fn post(raw: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.posts += 1;
        }
    };
    var count: Count = .{};
    runtime.report_sink = .{ .context = &count, .post_fn = Count.post };
    // A closed child is gone from the registry, as this one never was in it.
    runtime.noteChildQuiet("no-such-child", "ghost", .{ .command = "sleep 600", .quiet_ms = 120_000 });
    try std.testing.expectEqual(@as(usize, 0), count.posts);
}

test "a subagent's message to its parent carries what the user typed in the turn that sends it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const Capture = struct {
        posts: usize = 0,
        lines: std.ArrayList([]u8) = .empty,
        fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.posts += 1;
            for (self.lines.items) |line| std.testing.allocator.free(line);
            self.lines.clearRetainingCapacity();
            for (delivery.message.user_typed) |line| {
                const owned = try std.testing.allocator.dupe(u8, line);
                self.lines.append(std.testing.allocator, owned) catch |err| {
                    std.testing.allocator.free(owned);
                    return err;
                };
            }
        }
    };
    var capture: Capture = .{};
    defer {
        for (capture.lines.items) |line| alloc.free(line);
        capture.lines.deinit(alloc);
    }
    runtime.report_sink = .{ .context = &capture, .post_fn = Capture.post };

    // The sending turn's own worker, as helper's is when helper messages
    // lead: its lines, never another agent's.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.worker_processing = true;
    worker.active_turn_id = 3;
    worker.typed_turn_id = 3;
    try worker.typed_this_turn.append(alloc, try alloc.dupe(u8, "tell lead the schema changed"));
    for ([_]?*worker_runtime.WorkerRuntime{ &worker, null }) |caller_worker| {
        var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "parent", .message = "the user says the schema changed" } });
        defer request.deinit(alloc);
        const result = try runtime.executeManaged(arena, &request, .{
            .caller_id = "helper-1",
            .invocation_id = "call-1",
            .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
            .max_result_bytes = 4096,
            .timestamp_ms = 1,
            .caller_worker = caller_worker,
        });
        try std.testing.expect(std.mem.find(u8, result.body, "Sent to your parent") != null);
        if (caller_worker != null) {
            try std.testing.expectEqual(@as(usize, 1), capture.lines.items.len);
            try std.testing.expectEqualStrings("tell lead the schema changed", capture.lines.items[0]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), capture.lines.items.len);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), capture.posts);
}

test "a subagent's message its parent can't take says so, and keeps nothing of what the user typed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const Full = struct {
        fn post(_: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
            if (delivery.message.user_typed.len == 0) return error.AgentGone;
            return error.QueueFull;
        }
    };
    runtime.report_sink = .{ .context = null, .post_fn = Full.post };
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.worker_processing = true;
    worker.active_turn_id = 1;
    worker.typed_turn_id = 1;
    try worker.typed_this_turn.append(alloc, try alloc.dupe(u8, "tell main hi"));
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "parent", .message = "hi from the user" } });
    defer request.deinit(alloc);
    const result = try runtime.executeManaged(arena, &request, .{
        .caller_id = "helper-1",
        .invocation_id = "call-1",
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .caller_worker = &worker,
    });
    try std.testing.expect(std.mem.find(u8, result.body, "queue_full") != null);
    // The worker still has the turn's lines for a later message.
    try std.testing.expectEqual(@as(usize, 1), worker.typed_this_turn.items.len);
}

/// `err`, for a test wait whose signal never came within `test_wait_limit`,
/// after it says which state the wait looked for.
fn waitRanOut(comptime err: anytype, state: []const u8) @TypeOf(err) {
    std.debug.print("{s}: no signal said that {s} within test_wait_limit\n", .{ @errorName(err), state });
    return err;
}

/// Waits until `child_id`'s work in the parent's log is `work_id`, on the
/// registry's own signal, at most `test_wait_limit`.
fn waitForActiveWork(runtime: *Runtime, arena: Allocator, child_id: []const u8, work_id: []const u8) !void {
    const store = runtime.managed.state_store;
    const deadline = test_wait_limit.toDeadline(io_mod.getIo());
    var lock = store.acquireLock();
    defer lock.release();
    while (true) {
        var registry = try store.load(arena);
        if (registry.findById(child_id)) |child| if (child.active) |active| if (std.mem.eql(u8, active.id, work_id)) return;
        store.waitForChange(deadline) catch return waitRanOut(error.RegistryNeverHeldTheWork, "the registry held the work");
    }
}

/// Waits, in a test, until no child of `runtime` works and no message waits
/// for one, at most `test_wait_limit`, and says so when it ran out. Every
/// test that waits for a host to go quiet uses it, here and in `src/main.zig`.
/// A close of a working child is not written by then: its slot writes the
/// close once the work has ended and stopped counting as working, so a test
/// that reads the registry after such a close waits with `waitUntilClosed`
/// too.
pub fn waitUntilQuiet(runtime: *Runtime) !void {
    runtime.waitQuiet(test_wait_limit) catch |err| {
        std.debug.print("the subagent host did not go quiet in time\n", .{});
        return err;
    };
}

/// Waits, in a test, until the registry no longer holds `child_id`, which is
/// when the close of a working child has been written, on the registry's own
/// signal, at most `test_wait_limit`.
fn waitUntilClosed(runtime: *Runtime, child_id: []const u8) !void {
    const store = runtime.managed.state_store;
    const deadline = test_wait_limit.toDeadline(io_mod.getIo());
    var lock = store.acquireLock();
    defer lock.release();
    while (true) {
        var registry = try store.load(std.testing.allocator);
        const held = registry.findById(child_id) != null;
        registry.deinit(std.testing.allocator);
        if (!held) return;
        store.waitForChange(deadline) catch return waitRanOut(error.RegistryNeverDroppedTheChild, "the registry dropped the child");
    }
}

/// Waits until `worker` blocks on the user, a permission request or a
/// question, on the worker's own signal, at most `test_wait_limit`. A
/// request signals as it gets in line, and holds the worker's lock until it
/// waits for its answer, so this wait reads the state only once it does.
fn waitForBlockedOnUser(worker: *worker_runtime.WorkerRuntime) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    worker.worker_mutex.lockUncancelable(io);
    defer worker.worker_mutex.unlock(io);
    while (!worker.pending_permission_waiting and worker.pending_question_shared == null) {
        worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch return waitRanOut(error.WorkerNeverBlockedOnTheUser, "the worker blocked on the user");
    }
}

/// Where a close of `child_id` stands on its host's closing list.
const CloseState = enum {
    /// A thread is writing the close: the child is on the list with its
    /// `settling` mark.
    settling,
    /// The close ended, written or not: the child is off the list.
    ended,
};

/// Waits until the close of `child_id` stands at `state`, on the host's own
/// signal (`Runtime.closing_changed`), at most `test_wait_limit`.
fn waitForClose(runtime: *Runtime, child_id: []const u8, state: CloseState) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    runtime.admission_mutex.lockUncancelable(io);
    defer runtime.admission_mutex.unlock(io);
    while (true) {
        const index = runtime.closingIndexLocked(child_id);
        const reached = switch (state) {
            .settling => if (index) |at| runtime.closing.items[at].settling else false,
            .ended => index == null,
        };
        if (reached) return;
        runtime.closing_changed.waitTimeout(io, &runtime.admission_mutex, deadline) catch return switch (state) {
            .settling => waitRanOut(error.CloseNeverSettling, "the close was being written"),
            .ended => waitRanOut(error.CloseNeverEnded, "the close ended"),
        };
    }
}

/// The user's decision on the permission request `worker` waits on.
fn decideWaitingPermission(worker: *worker_runtime.WorkerRuntime, decision: types.ToolPermissionDecision) !void {
    worker.worker_mutex.lockUncancelable(io_mod.getIo());
    const request_id = worker.pending_permission_request_shared.?.id;
    worker.worker_mutex.unlock(io_mod.getIo());
    const response = permission_request.OwnedPermissionResponse.init(std.testing.allocator, decision, null);
    try std.testing.expectEqual(worker_runtime.PermissionSubmissionResult.accepted, worker.submitPermissionResponse(request_id, response));
}

/// A host over one hosted subagent, as the app runs them, for a test where the
/// subagent waits for the user. `deinit` releases a wait that is still open, so
/// a test that fails does not hang the join in `Runtime.deinit`.
const HostedAskHost = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,

    /// In place, since the host points at the fields.
    fn init(self: *HostedAskHost, asks: @FieldType(MailboxFixture, "asks")) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.hosted = .{};
        errdefer self.hosted.deinit(alloc);
        self.fixture = .{ .asks = asks, .hosted = &self.hosted };
        errdefer self.fixture.deinit();
        self.runtime = try hostedMailboxRuntime(alloc, &self.fixture, &self.parent);
    }

    fn arena(self: *HostedAskHost) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *HostedAskHost) void {
        self.hosted.requestStop();
        self.runtime.deinit();
        self.fixture.deinit();
        self.hosted.deinit(std.testing.allocator);
        self.parent.deinit();
        self.arena_state.deinit();
    }
};

const AskKind = enum { permission, question };

/// How a wait for the user, or the work around it, can end.
const AskEnd = union(enum) {
    answered,
    /// The user declines a permission request.
    declined,
    /// Esc on the child's own screen.
    escaped,
    quit,
    /// The host ends the child's turn.
    host: TurnEnd,
};

/// Fails, showing `needle` against `haystack`, when `haystack` lacks it.
fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    try std.testing.expectEqualStrings(needle, haystack);
}

/// Fails, showing the text from where it says a subagent waits, when `text`
/// does.
fn expectNotWaiting(text: []const u8) !void {
    const at = std.mem.find(u8, text, "waiting for") orelse return;
    try std.testing.expectEqualStrings("", text[at..]);
}

fn expectNoWaitingLabel(runtime: *Runtime, arena: Allocator) !void {
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-status", null);
    try expectNotWaiting(status);
    const note = try runtime.teamNote(std.testing.allocator, 0);
    defer if (note) |text| std.testing.allocator.free(text);
    if (note) |text| try expectNotWaiting(text);
}

/// A hosted subagent blocks on the user as `kind` says, and `end` ends it.
/// While it waits, `status` and the team note say so, not "working"; once it
/// has ended, they do not.
fn expectAskEnds(kind: AskKind, end: AskEnd) !void {
    const alloc = std.testing.allocator;
    var host: HostedAskHost = undefined;
    try host.init(if (kind == .permission) .permission else .question);
    defer host.deinit();
    const runtime = host.runtime;
    const arena = host.arena();
    const hosted = &host.hosted;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "ask" } }, "call-1", null);
    try waitForBlockedOnUser(hosted);
    const child_id = try reviewerId(runtime, arena);
    const label = switch (kind) {
        .permission => "reviewer: waiting for an approval, reports final",
        .question => "reviewer: waiting for the user's answer, reports final",
    };
    const waiting = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-2", null);
    try expectHas(waiting, label);
    const note = (try runtime.teamNote(alloc, 0)).?;
    defer alloc.free(note);
    try expectHas(note, label[0 .. label.len - ", reports final".len]);

    switch (end) {
        .answered => switch (kind) {
            .permission => try decideWaitingPermission(hosted, .once),
            .question => try hosted.submitQuestionBatchAnswer(alloc, &.{"Yes"}, null),
        },
        .declined => try decideWaitingPermission(hosted, .deny),
        .escaped => switch (kind) {
            .permission => hosted.cancelApprovalTurn(),
            .question => try hosted.submitQuestionBatchAnswer(alloc, null, null),
        },
        .host => |turn_end| switch (turn_end) {
            .parent_stop => _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null),
            .parent_close => _ = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null),
            .user_close => _ = (try runtime.closeChild(child_id, .user)).?,
        },
        .quit => {
            runtime.managed.noteQuitting();
            hosted.requestCancel();
            hosted.requestShutdown();
        },
    }
    try waitUntilQuiet(runtime);
    try expectNoWaitingLabel(runtime, arena);
}

test "status says a subagent waits for an approval, and not once the user allows it" {
    try expectAskEnds(.permission, .answered);
}

test "status says a subagent waits for an approval, and not once the user declines it" {
    try expectAskEnds(.permission, .declined);
}

test "status says a subagent waits for an approval, and not once the user presses Esc on its screen" {
    try expectAskEnds(.permission, .escaped);
}

test "status says a subagent waits for an approval, and not once main stops it" {
    try expectAskEnds(.permission, .{ .host = .parent_stop });
}

test "status says a subagent waits for an approval, and not once main closes it" {
    try expectAskEnds(.permission, .{ .host = .parent_close });
}

test "status says a subagent waits for an approval, and not once the user closes it" {
    try expectAskEnds(.permission, .{ .host = .user_close });
}

test "status says a subagent waits for an approval, and not once fx quits" {
    try expectAskEnds(.permission, .quit);
}

test "status says a subagent waits for the user's answer, and not once the user answers" {
    try expectAskEnds(.question, .answered);
}

test "status says a subagent waits for the user's answer, and not once the user presses Esc on its screen" {
    try expectAskEnds(.question, .escaped);
}

test "status says a subagent waits for the user's answer, and not once main stops it" {
    try expectAskEnds(.question, .{ .host = .parent_stop });
}

test "status says a subagent waits for the user's answer, and not once main closes it" {
    try expectAskEnds(.question, .{ .host = .parent_close });
}

test "status says a subagent waits for the user's answer, and not once the user closes it" {
    try expectAskEnds(.question, .{ .host = .user_close });
}

test "status says a subagent waits for the user's answer, and not once fx quits" {
    try expectAskEnds(.question, .quit);
}

test "only the subagent that waits for the user says so" {
    var host: HostedAskHost = undefined;
    try host.init(.permission);
    defer host.deinit();
    const runtime = host.runtime;
    const arena = host.arena();
    const hosted = &host.hosted;

    // builder finishes its work and is idle; reviewer then waits.
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "builder", .message = "work" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "ask" } }, "call-2", null);
    try waitForBlockedOnUser(hosted);
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-3", null);
    try expectHas(status, "builder: idle");
    try expectHas(status, "reviewer: waiting for an approval");
    try decideWaitingPermission(hosted, .once);
    try waitUntilQuiet(runtime);
}

fn askThread(worker: *worker_runtime.WorkerRuntime, returned: *std.Io.Event) void {
    defer returned.set(io_mod.getIo());
    var response = worker.requestPermissionBlocking(std.testing.allocator, .{ .label = "Run it?" }) catch return;
    response.deinit();
}

test "a turn the user typed on a hosted subagent's screen shows its wait too" {
    const alloc = std.testing.allocator;
    var host: HostedAskHost = undefined;
    try host.init(.nothing);
    defer host.deinit();
    const runtime = host.runtime;
    const arena = host.arena();
    const hosted = &host.hosted;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);

    // The user types on the child's screen, and its tool call asks.
    try std.testing.expect(hosted.beginDirectProcessing(9));
    const work_id = runtime.beginUserWork(alloc, child_id, hosted, null).?;
    defer alloc.free(work_id);
    var returned: std.Io.Event = .unset;
    // A wait that does not end is stopped, so the test fails instead of hanging.
    var thread = try TestThread.start(.with(hosted, worker_runtime.WorkerRuntime.requestStop), askThread, .{ hosted, &returned });
    defer thread.end();
    try waitForBlockedOnUser(hosted);
    const waiting = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-2", null);
    try expectHas(waiting, "reviewer: waiting for an approval");
    try decideWaitingPermission(hosted, .once);
    const asked = testing_event.setInTime(&returned);
    if (asked) thread.join() else thread.end();
    try std.testing.expect(asked);
    const answered = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try expectHas(answered, "reviewer: working");
    runtime.endUserWork(child_id, work_id, .completed, "done");
    hosted.finishProcessing();
    try waitUntilQuiet(runtime);
    const ended = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-4", null);
    try expectHas(ended, "reviewer: idle");
}

/// The team note for rows in every state `Runtime.ChildState` has but `refusing`, as a note
/// of `kind` says them: a waiting row with no last outcome, one with an
/// outcome, then rows that do not wait, with the fourth past the limit.
fn teamNoteForEveryState(alloc: Allocator, kind: Runtime.NoteKind) ![]u8 {
    const State = Runtime.ChildState;
    return teamNoteText(alloc, &.{
        .{ .name = "writer", .state = State.awaiting_approval.noteLabel(kind), .purpose = "You write src/out.txt." },
        .{ .name = "asker", .state = State.awaiting_answer.noteLabel(kind), .outcome = "completed", .purpose = "You ask the user." },
        .{ .name = "runner", .state = State.working.noteLabel(kind) },
        .{ .name = "idler", .state = State.idle.noteLabel(kind), .outcome = "cancelled" },
    }, 3);
}

test "a row of a kept team note that waits says when the wait was true, and one of a fresh note does not" {
    const alloc = std.testing.allocator;
    const kept = try teamNoteForEveryState(alloc, .kept);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings(team_head ++
        "\n- writer: waiting for an approval when this turn started. For: You write src/out.txt." ++
        "\n- asker: waiting for the user's answer when this turn started, last work completed. For: You ask the user." ++
        "\n- runner: working." ++
        "\n- and 1 more; status lists every one.\n" ++ team_guidance, kept);

    const fresh = try teamNoteForEveryState(alloc, .fresh);
    defer alloc.free(fresh);
    try std.testing.expectEqualStrings(team_head ++
        "\n- writer: waiting for an approval. For: You write src/out.txt." ++
        "\n- asker: waiting for the user's answer, last work completed. For: You ask the user." ++
        "\n- runner: working." ++
        "\n- and 1 more; status lists every one.\n" ++ team_guidance, fresh);

    // `status` names the state the same way for both kinds of note.
    try std.testing.expectEqualStrings("waiting for an approval", Runtime.ChildState.awaiting_approval.label());
    try std.testing.expectEqualStrings("waiting for the user's answer", Runtime.ChildState.awaiting_answer.label());
}

test "a kept team note says a subagent waited when the turn started after the wait ends, and the next turn's note does not" {
    const alloc = std.testing.allocator;
    var host: HostedAskHost = undefined;
    try host.init(.nothing);
    defer host.deinit();
    const runtime = host.runtime;
    const arena = host.arena();
    const hosted = &host.hosted;

    // A first work ends, so the row has a last outcome, and the second waits.
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    host.fixture.asks = .permission;
    // Only a message that starts with "ask" makes a run wait on the user.
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "ask again" } }, "call-2", null);
    try waitForBlockedOnUser(hosted);

    const turn = (try runtime.teamNote(alloc, 7)).?;
    defer alloc.free(turn);
    try expectHas(turn, "\n- reviewer: waiting for an approval when this turn started, last work completed.");
    const fresh = (try runtime.teamNote(alloc, 0)).?;
    defer alloc.free(fresh);
    try expectHas(fresh, "\n- reviewer: waiting for an approval, last work completed.");

    try decideWaitingPermission(hosted, .once);
    try waitUntilQuiet(runtime);
    // The wait is over, and `status` and a note built afresh say so. The note of
    // the turn that began with it still says what was true then, and says when.
    const status = try callTool(runtime, arena, .{ .status = .{ .agent = "reviewer" } }, "call-3", null);
    try expectNotWaiting(status);
    try expectHas(status, "reviewer: idle");
    const later = (try runtime.teamNote(alloc, 7)).?;
    defer alloc.free(later);
    try std.testing.expectEqualStrings(turn, later);
    const next = (try runtime.teamNote(alloc, 8)).?;
    defer alloc.free(next);
    try expectNotWaiting(next);
    try expectHas(next, "\n- reviewer: idle, last work completed.");
}

/// How the host ends a hosted subagent's running turn: the parent's `stop`
/// or `close`, or the user's close from the agent list.
const TurnEnd = enum { parent_stop, parent_close, user_close };

/// A hosted subagent's turn blocks on the user as `kind` says, and the host
/// ends the turn as `end` says. The turn must end with the host going quiet.
fn expectTurnEnds(kind: AskKind, end: TurnEnd) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted = worker_runtime.WorkerRuntime{};
    defer hosted.deinit(alloc);
    var fixture = MailboxFixture{ .asks = if (kind == .permission) .permission else .question, .hosted = &hosted };
    defer fixture.deinit();
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    // A wait still open when a test fails is released, so `deinit` can join.
    defer hosted.requestStop();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "ask" } }, "call-1", null);
    try waitForBlockedOnUser(&hosted);
    const child_id = try reviewerId(runtime, arena);
    switch (end) {
        .parent_stop => _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null),
        .parent_close => _ = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-2", null),
        .user_close => _ = (try runtime.closeChild(child_id, .user)).?,
    }
    try waitUntilQuiet(runtime);
}

test "the parent's stop ends a hosted subagent's turn that waits for a permission answer" {
    try expectTurnEnds(.permission, .parent_stop);
}

test "the parent's stop ends a hosted subagent's turn that waits for a question's answer" {
    try expectTurnEnds(.question, .parent_stop);
}

test "the parent's close ends a hosted subagent's turn that waits for a permission answer" {
    try expectTurnEnds(.permission, .parent_close);
}

test "the parent's close ends a hosted subagent's turn that waits for a question's answer" {
    try expectTurnEnds(.question, .parent_close);
}

test "the user's close ends a hosted subagent's turn that waits for a permission answer" {
    try expectTurnEnds(.permission, .user_close);
}

test "the user's close ends a hosted subagent's turn that waits for a question's answer" {
    try expectTurnEnds(.question, .user_close);
}

fn askQuestionThread(worker: *worker_runtime.WorkerRuntime, returned: *std.Io.Event) void {
    defer returned.set(io_mod.getIo());
    const alloc = std.testing.allocator;
    const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};
    if (worker.requestQuestionBatchAnswerBlocking(alloc, &entries) catch null) |answers| {
        for (answers) |answer| alloc.free(answer);
        alloc.free(answers);
    }
}

test "the parent's stop ends a question that waits in a turn the user typed on a hosted subagent's screen" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted = worker_runtime.WorkerRuntime{};
    defer hosted.deinit(alloc);
    var fixture = MailboxFixture{ .hosted = &hosted };
    defer fixture.deinit();
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    defer hosted.requestStop();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);

    // The user types on the child's screen, and its tool call asks.
    try std.testing.expect(hosted.beginDirectProcessing(9));
    const work_id = runtime.beginUserWork(alloc, child_id, &hosted, 9).?;
    defer alloc.free(work_id);
    var returned: std.Io.Event = .unset;
    // A wait that stays open is stopped, so the test fails instead of hanging.
    var thread = try TestThread.start(.with(&hosted, worker_runtime.WorkerRuntime.requestStop), askQuestionThread, .{ &hosted, &returned });
    defer thread.end();
    try waitForBlockedOnUser(&hosted);
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null);
    const ended = testing_event.setInTime(&returned);
    if (ended) thread.join() else thread.end();
    try std.testing.expect(ended);
    runtime.endUserWork(child_id, work_id, .cancelled, "");
    hosted.finishProcessing();
    try waitUntilQuiet(runtime);
}

const OverrideResolverFixture = struct {
    runs: usize = 0,
    observed_model: ?[]u8 = null,
    catalog: []const []const u8 = &.{ "openai/gpt-5.6-terra", "openai/gpt-5.6-terra-fast", "openai/gpt-6-astra" },
    /// False answers as a surface does when its active provider has no authoritative catalog.
    catalog_authoritative: bool = true,

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.runs += 1;
        var preferences = turn.child.?.currentPreferences(std.testing.allocator) catch return error.ProviderFailed;
        defer preferences.deinit(std.testing.allocator);
        if (self.observed_model) |prev| std.testing.allocator.free(prev);
        self.observed_model = std.testing.allocator.dupe(u8, preferences.model) catch return error.ProviderFailed;
        if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = @constCast("CHILD_OK"),
        } }) catch return error.ProviderFailed;
        return .completed;
    }

    fn resolveModel(raw: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!model_contract.ModelCatalogMatch {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (!self.catalog_authoritative) return .no_catalog;
        return model_contract.matchCatalogModel(alloc, self.catalog, raw_model);
    }
};

fn overrideResolverFixtureRuntime(
    alloc: Allocator,
    fixture: *OverrideResolverFixture,
    parent: *child_state.TestParent,
) !*Runtime {
    return Runtime.create(alloc, &parent.children, .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = fixture, .run_fn = OverrideResolverFixture.run });
}

test "model override resolves against the catalog before child creation" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "probe", .model = "terra-fast" } });
    defer request.deinit(alloc);
    const result = try runtime.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "override-resolve",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = &fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    });

    // The message returns at once; the child runs on its own.
    try std.testing.expect(result.success);
    try std.testing.expect(std.mem.find(u8, result.body, "Sent to probe") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", fixture.observed_model.?);
}

test "unknown and ambiguous model overrides reject before any child session" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const options = ExecuteOptions{
        .caller_id = parent.parent.id(),
        .invocation_id = "override-reject",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = &fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    };

    var unknown = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "probe", .model = "skldjf" } });
    defer unknown.deinit(alloc);
    const unknown_result = try runtime.executeManaged(arena, &unknown, options);
    try std.testing.expect(!unknown_result.success);
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "\"error_code\":\"unknown_model\"") != null);
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "skldjf") != null);
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "omit model to inherit") != null);
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "fx models ls --json") != null);

    var ambiguous = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "probe", .model = "terra" } });
    defer ambiguous.deinit(alloc);
    const ambiguous_result = try runtime.executeManaged(arena, &ambiguous, options);
    try std.testing.expect(!ambiguous_result.success);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "\"error_code\":\"ambiguous_model\"") != null);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "openai/gpt-5.6-terra") != null);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "openai/gpt-5.6-terra-fast") != null);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "fx models ls --json") != null);

    // Rejections never created or ran a child.
    try std.testing.expectEqual(@as(usize, 0), fixture.runs);
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), registry.children.len);
}

/// The catalog a Codex account lists, as the Codex provider serves it.
const codex_catalog = [_][]const u8{ "gpt-5.6-luna", "gpt-5.4-mini" };

/// Sends one message that names `model` (or none) as `provider`, through `fixture`'s resolver.
fn executeOverrideMessage(
    arena: Allocator,
    alloc: Allocator,
    runtime: *Runtime,
    parent: *child_state.TestParent,
    fixture: *OverrideResolverFixture,
    provider: model_provider.ProviderId,
    model: ?[]const u8,
    invocation_id: []const u8,
) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "probe", .model = model } });
    defer request.deinit(alloc);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = invocation_id,
        .defaults = .{ .provider = provider, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    });
}

test "a Codex model override is checked against the catalog before child creation" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{ .catalog = &codex_catalog };
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const result = try executeOverrideMessage(arena_state.allocator(), alloc, runtime, &parent, &fixture, .codex, "test-unlisted-codex-model", "codex-unlisted");
    try std.testing.expect(!result.success);
    try std.testing.expect(std.mem.find(u8, result.body, "\"error_code\":\"unknown_model\"") != null);
    try std.testing.expect(std.mem.find(u8, result.body, "test-unlisted-codex-model") != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.runs);
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), registry.children.len);
}

test "a Codex model override resolves to the catalog's model ID" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{ .catalog = &codex_catalog };
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const result = try executeOverrideMessage(arena_state.allocator(), alloc, runtime, &parent, &fixture, .codex, "GPT-5.4-MINI", "codex-listed");
    try std.testing.expect(result.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("gpt-5.4-mini", fixture.observed_model.?);
}

test "a Codex model override passes through when the catalog is unavailable" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{ .catalog = &.{} };
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const result = try executeOverrideMessage(arena_state.allocator(), alloc, runtime, &parent, &fixture, .codex, "any-codex-model", "codex-unavailable");
    try std.testing.expect(result.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("any-codex-model", fixture.observed_model.?);
}

test "a Codex subagent without a model override keeps the parent's model" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{ .catalog = &codex_catalog };
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const result = try executeOverrideMessage(arena_state.allocator(), alloc, runtime, &parent, &fixture, .codex, null, "codex-inherit");
    try std.testing.expect(result.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("parent-model", fixture.observed_model.?);
}

test "a configured provider's model override passes through without a catalog check" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{ .catalog = &codex_catalog, .catalog_authoritative = false };
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // A configured connection accepts arbitrary model IDs, so the raw override reaches the child.
    var provider = model_provider.parse("fixture-provider").?;
    provider.configured.binding = @splat(0);
    const result = try executeOverrideMessage(arena_state.allocator(), alloc, runtime, &parent, &fixture, provider, "unknown-model", "configured-passthrough");
    try std.testing.expect(result.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("unknown-model", fixture.observed_model.?);
}

test "a subagent message that repeats or changes its model and effort is accepted" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const first = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first", .model = "openai/gpt-5", .effort = "low" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, first, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);

    const repeated = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second", .model = "openai/gpt-5", .effort = "low" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, repeated, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));

    const different_effort = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "third", .model = "openai/gpt-5", .effort = "high" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, different_effort, "\"ok\":true") != null);

    // An effort equal to the child's default (.auto) is also accepted.
    const auto_first = try callTool(runtime, arena, .{ .message = .{ .agent = "default-kid", .message = "first", .model = "openai/gpt-5" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, auto_first, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    const auto_repeated = try callTool(runtime, arena, .{ .message = .{ .agent = "default-kid", .message = "second", .model = "openai/gpt-5", .effort = "default" } }, "call-5", null);
    try std.testing.expect(std.mem.find(u8, auto_repeated, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
}

test "a subagent message that repeats its profile is accepted, while a different profile is refused" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try parent.tmp.dir.createDirPath(io, ".fx/agents/session-reviewer");
    var settings = try parent.tmp.dir.createFile(io, ".fx/agents/session-reviewer/profile.json", .{});
    defer settings.close(io);
    try settings.writeStreamingAll(io, "{\"description\": \"Reads the session workspace\", \"tools\": [\"read_file\"]}");
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const first = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "look", .profile = "session-reviewer" } }, "call-1", null);
    try std.testing.expect(std.mem.find(u8, first, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);

    const repeated = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again", .profile = "session-reviewer" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, repeated, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));

    const different = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "switch", .profile = "main" } }, "call-3", null);
    try std.testing.expectEqualStrings(
        "{\"ok\":false,\"result\":\"This subagent keeps the profile it started in: a message cannot change its profile. Send the message again without profile, or close the subagent and start a new one with that profile, which loses its conversation.\",\"error_code\":\"override_after_create\"}",
        different,
    );
}

test "a subagent message whose model query resolves to the child's model is accepted" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const options = ExecuteOptions{
        .caller_id = parent.parent.id(),
        .invocation_id = "override-repeat-1",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = &fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    };

    var first_req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "first", .model = "openai/gpt-5.6-terra-fast" } });
    defer first_req.deinit(alloc);
    const first = try runtime.executeManaged(arena, &first_req, options);
    try std.testing.expect(first.success);
    try waitUntilQuiet(runtime);

    var second_req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "second", .model = "terra-fast" } });
    defer second_req.deinit(alloc);
    var second_opts = options;
    second_opts.invocation_id = "override-repeat-2";
    const second = try runtime.executeManaged(arena, &second_req, second_opts);
    try std.testing.expect(second.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs);

    var third_req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "probe", .message = "third", .model = "astra" } });
    defer third_req.deinit(alloc);
    var third_opts = options;
    third_opts.invocation_id = "override-repeat-3";
    const third = try runtime.executeManaged(arena, &third_req, third_opts);
    try std.testing.expect(third.success);
}

test "profile with a different model drops inherited speeds and resumed off-route ultrafast is cleared" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    try parent.tmp.dir.createDirPath(io, ".fx/agents/worker");
    var worker_profile = try parent.tmp.dir.createFile(io, ".fx/agents/worker/profile.json", .{});
    defer worker_profile.close(io);
    try worker_profile.writeStreamingAll(io, "{\"description\": \"Worker\", \"model\": \"deepseek/deepseek-v4.1-flash\"}");

    const CaptureFixture = struct {
        runs: usize = 0,
        last_model: ?[]u8 = null,
        last_fast: bool = true,
        last_ultrafast: bool = true,
        last_saved_fast: bool = true,
        last_saved_ultrafast: bool = true,

        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(a, &.{}, &.{}, .{}, &.{});
        }

        fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, admission: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.runs += 1;
            var preferences = turn.child.?.currentPreferences(std.testing.allocator) catch return error.ProviderFailed;
            defer preferences.deinit(std.testing.allocator);
            if (self.last_model) |prev| std.testing.allocator.free(prev);
            self.last_model = std.testing.allocator.dupe(u8, admission.model) catch return error.ProviderFailed;
            self.last_fast = admission.fast_mode;
            self.last_ultrafast = admission.ultrafast_mode;
            self.last_saved_fast = preferences.fast_mode;
            self.last_saved_ultrafast = preferences.ultrafast_mode;
            if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
            turn.commit(turn.active_work_id.?, .{ .assistant = .{
                .user = .{ .text = message.content },
                .assistant = @constCast("CHILD_OK"),
            } }) catch return error.ProviderFailed;
            return .completed;
        }
    };

    var fixture = CaptureFixture{};
    defer if (fixture.last_model) |m| alloc.free(m);
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = CaptureFixture.resolve }, .{ .context = &fixture, .run_fn = CaptureFixture.run });
    defer runtime.deinit();

    var worker_req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "worker-a", .message = "check", .profile = "worker" } });
    defer worker_req.deinit(alloc);
    const worker_res = try runtime.executeManaged(arena, &worker_req, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "worker-ultra",
        .defaults = .{
            .provider = .gateway,
            .model = "openai/gpt-6.2-sol",
            .effort = .auto,
            .fast_mode = true,
            .ultrafast_mode = true,
            .conversation_language = session.ConversationLanguage.literal("en"),
        },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    try std.testing.expect(worker_res.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", fixture.last_model.?);
    try std.testing.expect(!fixture.last_fast);
    try std.testing.expect(!fixture.last_ultrafast);
    try std.testing.expect(!fixture.last_saved_ultrafast);
    try std.testing.expect(!fixture.last_saved_fast);

    // Pre-fix saved child on an off-route model with ultrafast_mode=true:
    // admission clears ultrafast so resuming it succeeds.
    var same_req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "legacy", .message = "first" } });
    defer same_req.deinit(alloc);
    const same_res = try runtime.executeManaged(arena, &same_req, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "legacy-create",
        .defaults = .{
            .provider = .gateway,
            .model = "openai/gpt-6.2-sol",
            .effort = .auto,
            .ultrafast_mode = true,
            .conversation_language = session.ConversationLanguage.literal("en"),
        },
        .max_result_bytes = 4096,
        .timestamp_ms = 2,
    });
    try std.testing.expect(same_res.success);
    try waitUntilQuiet(runtime);
    try std.testing.expect(fixture.last_ultrafast);

    const legacy_id = blk: {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var reg = try runtime.managed.state_store.load(alloc);
        defer reg.deinit(alloc);
        break :blk try alloc.dupe(u8, reg.findPersistent("legacy").?.id);
    };
    defer alloc.free(legacy_id);
    {
        const legacy_session = try runtime.openChildSession(legacy_id);
        defer legacy_session.close();
        var off_route_model = "deepseek/deepseek-v4.1-flash".*;
        try legacy_session.setPreferences(.{
            .provider = .gateway,
            .model = &off_route_model,
            .effort = .auto,
            .fast_mode = false,
            .ultrafast_mode = true,
        });
    }

    var resume_req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "legacy", .message = "second" } });
    defer resume_req.deinit(alloc);
    const resume_res = try runtime.executeManaged(arena, &resume_req, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "legacy-resume",
        .defaults = .{
            .provider = .gateway,
            .model = "openai/gpt-6.2-sol",
            .effort = .auto,
            .ultrafast_mode = true,
            .conversation_language = session.ConversationLanguage.literal("en"),
        },
        .max_result_bytes = 4096,
        .timestamp_ms = 3,
    });
    try std.testing.expect(resume_res.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", fixture.last_model.?);
    try std.testing.expect(!fixture.last_ultrafast);
}

test "queuing a message after the parent changes model keeps the child's startup seed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    var req1 = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "first", .model = "model-a" } });
    defer req1.deinit(alloc);
    const first = try runtime.executeManaged(arena, &req1, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "seed-keep-1",
        .defaults = .{ .provider = .gateway, .model = "model-a", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    try std.testing.expect(first.success);
    const child_id = try reviewerId(runtime, arena);
    try waitForRuns(&fixture, 1);

    // Change the parent's model to model-b before queuing a follow-up while the
    // child still has no log on disk.
    var model_b = "model-b".*;
    try parent.parent.setPreferences(.{ .provider = .gateway, .model = &model_b, .effort = .auto, .fast_mode = false });
    const parent_b_options = ExecuteOptions{
        .caller_id = parent.parent.id(),
        .invocation_id = "seed-keep-2",
        .defaults = .{ .provider = .gateway, .model = "model-b", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 2,
    };
    var req2 = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "second" } });
    defer req2.deinit(alloc);
    const queued = try runtime.executeManaged(arena, &req2, parent_b_options);
    try std.testing.expect(queued.success);
    try std.testing.expect(std.mem.find(u8, queued.body, "is busy") != null);

    var seed = (try runtime.children.seedFor(alloc, child_id)).?;
    defer seed.preferences.deinit(alloc);
    try std.testing.expectEqualStrings("model-a", seed.preferences.model);

    var prefs = try managed_owner.readChildPreferences(&runtime.managed, child_id);
    defer prefs.deinit(runtime.managed.alloc);
    try std.testing.expectEqualStrings("model-a", prefs.model);

    var req3 = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "third", .model = "model-a" } });
    defer req3.deinit(alloc);
    var repeat_opts = parent_b_options;
    repeat_opts.invocation_id = "seed-keep-3";
    const repeat = try runtime.executeManaged(arena, &req3, repeat_opts);
    try std.testing.expect(repeat.success);
    try std.testing.expect(std.mem.find(u8, repeat.body, "is busy") != null);

    var req4 = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "fourth", .model = "model-b" } });
    defer req4.deinit(alloc);
    var changed_opts = parent_b_options;
    changed_opts.invocation_id = "seed-keep-4";
    const changed = try runtime.executeManaged(arena, &req4, changed_opts);
    try std.testing.expect(changed.success);
    try std.testing.expect(std.mem.find(u8, changed.body, "is busy") != null);

    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, fixture.began_contents.items[1], "second") != null);
    try std.testing.expect(std.mem.find(u8, fixture.began_contents.items[1], "third") != null);
}

fn formatFailedResult(alloc: Allocator, failure: ?[]const u8, partial: ?[]const u8) ![]u8 {
    const reason = failure orelse "failure reason unavailable";
    const text = partial orelse "";
    return alloc.print("Subagent failed: {s}. Earlier tool calls may have completed; their effects are not rolled back.{s}{s}", .{
        reason,
        if (text.len > 0) "\n\nPartial result:\n" else "",
        text,
    });
}

test "subagent failure result distinguishes runtime cause from retained partial text" {
    const alloc = std.testing.allocator;
    const text = try formatFailedResult(alloc, "agent_turn_failed: SessionCommitFailed", "one edit completed");
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "SessionCommitFailed") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "Partial result:\none edit completed"));
    const legacy = try formatFailedResult(alloc, null, "");
    defer alloc.free(legacy);
    try std.testing.expect(std.mem.find(u8, legacy, "failure reason unavailable") != null);
    try std.testing.expect(std.mem.find(u8, legacy, "Partial result:") == null);
}

fn terminalResult(
    observation: managed_owner.Observation,
    result: ?[]const u8,
) model_contract.Result {
    return switch (observation.outcome orelse return .{
        .ok = false,
        .result = result,
        .error_code = "child_result_unavailable",
    }) {
        .completed => if (result != null) .{
            .ok = true,
            .result = result,
        } else .{
            .ok = false,
            .error_code = "child_result_unavailable",
        },
        .failed => .{
            .ok = false,
            .result = result,
            .error_code = "child_failed",
        },
        .cancelled => .{
            .ok = false,
            .result = result,
            .error_code = "child_cancelled",
        },
        .interrupted => .{
            .ok = false,
            .result = result,
            .error_code = "child_interrupted",
        },
        .lost => .{
            .ok = false,
            .result = result orelse lost_result,
            .error_code = "child_lost",
        },
    };
}

/// How often a message that waits for a starting work's turn asks again.
/// How often a message waiting for its child's start looks again at main's
/// cancel and at fx's wait to restart, which send no signal.
const start_wait_recheck_ms = 50;

/// A continuation work saved at the open whose slot has not started
/// (`Runtime.held_continues`). Owns its ids.
const HeldContinue = struct {
    child_id: []u8,
    old_work_id: []u8,
    work_id: []u8,

    fn deinit(self: *HeldContinue, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.old_work_id);
        alloc.free(self.work_id);
    }
};

/// One message waiting for its child's starting turn (`Runtime.start_waits`).
/// A child being closed for good (`Runtime.closing`).
const Closing = struct {
    id: []u8,
    /// Whether a thread is writing its close, so no other writes it too.
    settling: bool = false,
    /// Whether the thread writing the close nudges the owner's `wait`
    /// once its write returns: a user's turn that ended meanwhile found
    /// the close being written and left its own nudge to that thread.
    nudge_after: bool = false,
};

/// What names a close's work in the log; the child's id follows.
const close_work_prefix = "fxclose:";

const StartWait = struct {
    child_id: []const u8,
    closed: bool = false,
};
const sent_result_bytes = 256 + domain.max_agent_name_bytes;
const SettingsReply = struct {
    model: []const u8,
    effort: types.ReasoningEffort,
    kept_model: bool = false,
    kept_effort: bool = false,
};
const SettingsPlan = struct {
    work: ?child_state.ChildSettings = null,
    reply: ?SettingsReply = null,
};
noinline fn replyWithSettings(alloc: Allocator, base: []const u8, reply: ?SettingsReply, starting_now: bool) Allocator.Error![]const u8 {
    const settings = reply orelse return base;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll(base) catch return error.OutOfMemory;
    out.writer.writeByte(' ') catch return error.OutOfMemory;
    if (starting_now) {
        out.writer.print("It now uses {s} with effort {s}, starting now.", .{ settings.model, settings.effort.label() }) catch return error.OutOfMemory;
    } else {
        out.writer.print("On its next turn it uses {s} with effort {s}. This turn keeps its current settings.", .{ settings.model, settings.effort.label() }) catch return error.OutOfMemory;
    }
    if (settings.kept_model and settings.kept_effort) {
        out.writer.writeAll(" The person chose the model and effort, so they stay.") catch return error.OutOfMemory;
    } else if (settings.kept_model) {
        out.writer.writeAll(" The person chose the model, so it stays.") catch return error.OutOfMemory;
    } else if (settings.kept_effort) {
        out.writer.writeAll(" The person chose the effort, so it stays.") catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// `message`'s answer when the child takes it now. Main is told not to wait,
/// since each report starts its next turn and a wait keeps the user out. A
/// subagent's turn end sends its own report, so it may still wait for its
/// children. Under the report rule `never`, only a failure reports back, so
/// the answer promises no report.
fn sentResult(buf: []u8, agent: []const u8, owner_has_parent: bool, rule: reports.Rule) []const u8 {
    if (rule == .never) {
        if (owner_has_parent) return std.mem.print(buf, "Sent to {s}, which works on it now. " ++ never_reports ++ "; keep working or end your turn.", .{agent}) catch "Sent.";
        return std.mem.print(buf, "Sent to {s}, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. " ++ never_reports ++ "; call status when you need to know where it stands.", .{agent}) catch "Sent.";
    }
    if (owner_has_parent) return std.mem.print(buf, "Sent to {s}, which works on it now. Its report arrives on its own when the work ends; keep working or end your turn.", .{agent}) catch "Sent.";
    return std.mem.print(buf, "Sent to {s}, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.", .{agent}) catch "Sent.";
}

/// What a message's answer says of a subagent whose report rule is never
/// (`reports.reportable`).
const never_reports = model_contract.never_reports;

test "a message's answer tells main not to wait and leaves a subagent free to" {
    var buf: [sent_result_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Sent to tester, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.",
        sentResult(&buf, "tester", false, .final),
    );
    try std.testing.expectEqualStrings(
        "Sent to tester, which works on it now. Its report arrives on its own when the work ends; keep working or end your turn.",
        sentResult(&buf, "tester", true, .final),
    );
    const longest: [domain.max_agent_name_bytes]u8 = @splat('a');
    try std.testing.expect(std.mem.endsWith(u8, sentResult(&buf, &longest, false, .final), "when the work ends."));
    // every_turn still reports each work's end.
    try std.testing.expectEqualStrings(sentResult(&buf, "tester", false, .final), sentResult(&buf, "tester", false, .every_turn));
}

test "a message's answer under report never says only a failure reports back, for the longest name too" {
    var buf: [sent_result_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Sent to tester, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report rule is never, so only a failure reports back; call status when you need to know where it stands.",
        sentResult(&buf, "tester", false, .never),
    );
    try std.testing.expectEqualStrings(
        "Sent to tester, which works on it now. Its report rule is never, so only a failure reports back; keep working or end your turn.",
        sentResult(&buf, "tester", true, .never),
    );
    const longest: [domain.max_agent_name_bytes]u8 = @splat('a');
    try std.testing.expect(std.mem.endsWith(u8, sentResult(&buf, &longest, false, .never), "where it stands."));
    try std.testing.expect(std.mem.endsWith(u8, queuedResult(&buf, &longest, .never), "only a failure reports back."));
}

const start_failed_result_bytes = 512 + domain.max_agent_name_bytes;

/// Why a start failed, in words for the model, from the name of its error,
/// which the finish saves with the work, so a report posted after a restart
/// says the same (`managed_owner.WorkEnd.startFailure`). An error with no
/// words here is named as it is.
fn startCauseText(name: []const u8) []const u8 {
    const causes = [_]struct { []const u8, []const u8 }{
        .{ @errorName(error.ThreadSpawnFailed), "fx could not start a thread for it" },
        .{ @errorName(error.OutOfMemory), "fx ran out of memory" },
        .{ @errorName(error.OwnerClosed), "fx is closing" },
        .{ @errorName(error.ChildBusy), "its record still holds an earlier work" },
        .{ @errorName(error.ReceiverRestarting), "fx is restarting for an upgrade" },
    };
    for (causes) |cause| if (std.mem.eql(u8, name, cause[0])) return cause[1];
    return name;
}

/// `end` with the count of the parent's messages its work carried when its
/// turn never began.
fn endWithUnrun(end: child_state.EndFacts, messages: usize) child_state.EndFacts {
    var with = end;
    with.unrun_messages = messages;
    return with;
}

/// `message`'s answer when the subagent's slot could not start the work and
/// the work was ended, so the subagent is idle (`Owner.endUnstarted`).
fn startFailedResult(buf: []u8, agent: []const u8, cause: []const u8) []const u8 {
    return std.mem.print(buf, "{s} did not start: {s}. Your message did not run. {s} is idle, so send the message again if it is still needed.", .{ agent, cause, agent }) catch "The subagent did not start, and your message did not run. It is idle, so send the message again if it is still needed.";
}

/// What `startFailedStuckResult` says when its buffer is too small for the
/// names in it.
const start_failed_stuck_fallback = "The subagent did not start, and your message did not run. It refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that the subagent needs an fx restart.";

/// `message`'s answer when the slot could not start the work and its end
/// could not be recorded: the registry keeps the work running with no slot, so
/// the subagent refuses messages until fx restarts, and a close of it cannot
/// be saved either. It names what main can do: the work goes to a subagent
/// with another name, and only the user can restart fx.
fn startFailedStuckResult(buf: []u8, agent: []const u8, cause: []const u8) []const u8 {
    return std.mem.print(buf, "{s} did not start: {s}. Your message did not run, and fx could not reset {s}: it refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that {s} needs an fx restart.", .{ agent, cause, agent, agent }) catch start_failed_stuck_fallback;
}

/// A report's text for a work whose slot could not start: its messages never
/// ran, one or the `messages` that joined it. It does not say whether the
/// subagent is idle, which the host reads after it builds this text, and the
/// report's `next` says when it is. When `held`, the last sentence says to call
/// `status` before the message is sent again, because the subagent's record
/// still holds an earlier work. Allocated in `a`.
fn startFailedReport(a: Allocator, cause: []const u8, messages: usize, held: bool) ![]const u8 {
    // A continuation carries no message: fx's restart or close stopped the
    // turn partway, and nothing resumes it until the owner writes again.
    if (messages == 0) {
        if (held) return a.print("The subagent could not continue the turn that fx stopped when it restarted or closed: {s}. Call status before you send it a message to go on.", .{cause});
        return a.print("The subagent could not continue the turn that fx stopped when it restarted or closed: {s}. Send it a message to go on.", .{cause});
    }
    if (messages > 1) {
        if (held) return a.print("The subagent could not start the work your {d} messages made: {s}. They never ran. Call status before you send them again.", .{ messages, cause });
        return a.print("The subagent could not start the work your {d} messages made: {s}. They never ran. Send them again if they are still needed.", .{ messages, cause });
    }
    if (held) return a.print("The subagent could not start the work your message made: {s}. It never ran. Call status before you send the message again.", .{cause});
    return a.print("The subagent could not start the work your message made: {s}. It never ran. Send the message again if it is still needed.", .{cause});
}

/// A failed start's report when fx cannot build `startFailedReport`'s text: it
/// names no cause and no count, and is true for any of them.
const start_failed_report_fallback = "The subagent could not start the work you sent it. It never ran. Call status before you send it again.";

/// What the user hears when a damaged line in the session's log hides its
/// subagents' report lines (`Runtime.tellReportsUnread`).
const reports_unread_notice = "fx can't read this session's subagent reports because a line of its log is damaged, so it delivered none of them. Run 'fx doctor sessions' to check the session.";

/// The most lines an open tells the user of the children it left out
/// (`Runtime.tellUnread`), so that a log with many of them does not fill the
/// screen on each open.
const max_unread_notices = 5;

/// Pure: how many of `count` left-out children an open names, one line each.
/// When they do not all fit in `max_unread_notices` lines, the last line
/// counts the others (`unreadRestNotice`).
fn namedUnreadCount(count: usize) usize {
    return if (count <= max_unread_notices) count else max_unread_notices - 1;
}

/// Pure: what the user is told of the `count` children an open left out past
/// the ones it names (`namedUnreadCount`). `alloc` owns the result.
fn unreadRestNotice(alloc: Allocator, count: usize) Allocator.Error![]u8 {
    return alloc.print("fx can't read what this session's log saved for {d} more of its subagents, so it left them out too. Their own logs are still saved.", .{count});
}

/// Pure: what the user is told of `child`, which the registry left out
/// (`Runtime.tellUnread`). It names the child, so a later child of the same
/// name is not the one it speaks of. `alloc` owns the result.
fn unreadNotice(alloc: Allocator, child: child_state.Unread) Allocator.Error![]u8 {
    if (child.agent) |name| return alloc.print("fx can't read what this session's log saved for its subagent {s} ({s}), so it left that subagent out. That subagent's own log is still saved.", .{ name, child.id });
    return alloc.print("fx can't read what this session's log saved for one of its subagents ({s}), so it left that subagent out. That subagent's own log is still saved.", .{child.id});
}

test "a continuation that cannot start while the subagent's record holds an earlier work says to call status first" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try startFailedReport(arena_state.allocator(), "fx could not start a thread for it", 0, true);
    try std.testing.expectEqualStrings("The subagent could not continue the turn that fx stopped when it restarted or closed: fx could not start a thread for it. Call status before you send it a message to go on.", text);
}

/// What decides whether a child is idle once its work's report goes
/// (`Runtime.idleFactsAfterEnd`).
const IdleFacts = struct {
    /// The parent's messages the ended turn never took, which become its
    /// next work.
    leftovers: bool = false,
    /// The user closed the child, which ended the work.
    user_closed: bool = false,
    /// A close of the child is under way.
    closing: bool = false,
    /// A message from the parent waits to start the child's next turn.
    waiting: bool = false,
    /// A turn the parent didn't start waits to open.
    turn_waiting: bool = false,
    /// The child is still in the registry.
    open: bool = false,
    /// Every later message to the child fails the same way, as when its
    /// profile cannot be loaded, so there is nothing to keep it for.
    unusable: bool = false,
    /// The report says a message could not start, and the registry still
    /// holds an earlier work for the child, so messages to it are refused.
    holds_work: bool = false,

    fn idle(self: IdleFacts) bool {
        return self.open and !self.leftovers and !self.user_closed and !self.closing and !self.waiting and !self.turn_waiting and !self.unusable and !self.holds_work;
    }
};

test "a child is idle after its report only when nothing starts its next turn or ends it" {
    try std.testing.expect((IdleFacts{ .open = true }).idle());
    try std.testing.expect(!(IdleFacts{}).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .leftovers = true }).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .user_closed = true }).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .closing = true }).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .waiting = true }).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .turn_waiting = true }).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .unusable = true }).idle());
    try std.testing.expect(!(IdleFacts{ .open = true, .holds_work = true }).idle());
}

/// An idle subagent a new subagent's start names, with what it is for.
const IdleEntry = struct {
    name: []const u8,
    purpose: ?[]const u8 = null,
};

/// What the owner is told, after naming the idle subagents or listing all
/// of them: judgment, not a rule. A subagent's context is worth keeping
/// while related work may come; the owner closes one whose work is done,
/// and asks the user when only the user knows.
const manage_guidance =
    "Give related work to the one whose context fits instead of a new name. Keep or close each as its work requires, and ask the user when you cannot tell.";

/// `message`'s answer when it starts a new child: `sent`, then, when the
/// user closed the child that had its name or other subagents are idle,
/// that it starts with no history, and up to `Runtime.max_named_idle` of
/// the idle ones, each with what it is for, and a count of the rest. A
/// parent tends to start a new subagent for each task and leave the
/// finished ones idle; this keeps them in view at the moment it chooses.
/// Caller owns the result.
fn startedResult(alloc: Allocator, sent: []const u8, agent: []const u8, user_closed: bool, idle: []const IdleEntry) ![]const u8 {
    if (!user_closed and idle.len == 0) return alloc.dupe(u8, sent);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // An allocating writer fails only when it cannot grow.
    writeStarted(&out.writer, sent, agent, user_closed, idle) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeStarted(writer: *std.Io.Writer, sent: []const u8, agent: []const u8, user_closed: bool, idle: []const IdleEntry) std.Io.Writer.Error!void {
    if (user_closed) {
        try writer.print("{s} The user closed the earlier {s}, so this one starts with no history.", .{ sent, agent });
    } else {
        try writer.print("{s} {s} is new and starts with no history.", .{ sent, agent });
    }
    if (idle.len == 0) return;
    try writer.writeAll(" Idle subagents, each with its own context:");
    const named = @min(idle.len, Runtime.max_named_idle);
    for (idle[0..named]) |entry| {
        try writer.print("\n- {s}", .{entry.name});
        if (entry.purpose) |purpose| try writer.print(": {s}", .{purpose});
    }
    if (idle.len > named) try writer.print("\n- and {d} more", .{idle.len - named});
    try writer.print("\n{s}", .{manage_guidance});
}

test "a new subagent's answer names the idle ones with what each is for, up to a limit" {
    const alloc = std.testing.allocator;
    const sent = "Sent to tester, which works on it now. Its report arrives on its own when the work ends; keep working or end your turn.";
    const plain = try startedResult(alloc, sent, "tester", false, &.{});
    defer alloc.free(plain);
    try std.testing.expectEqualStrings(sent, plain);

    const closed = try startedResult(alloc, sent, "tester", true, &.{});
    defer alloc.free(closed);
    try std.testing.expectEqualStrings(sent ++ " The user closed the earlier tester, so this one starts with no history.", closed);

    const one = try startedResult(alloc, sent, "tester", false, &.{.{ .name = "reviewer", .purpose = "Review src/stats.js." }});
    defer alloc.free(one);
    try std.testing.expectEqualStrings(sent ++ " tester is new and starts with no history. Idle subagents, each with its own context:\n- reviewer: Review src/stats.js.\n" ++ manage_guidance, one);

    const both = try startedResult(alloc, sent, "tester", true, &.{ .{ .name = "reviewer" }, .{ .name = "fixer", .purpose = "Fix it." } });
    defer alloc.free(both);
    try std.testing.expect(std.mem.find(u8, both, "The user closed the earlier tester, so this one starts with no history. Idle subagents, each with its own context:\n- reviewer\n- fixer: Fix it.\n") != null);

    var entries: [10]IdleEntry = undefined;
    const names = [_][]const u8{ "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10" };
    for (names, &entries) |name, *entry| entry.* = .{ .name = name };
    const many = try startedResult(alloc, sent, "tester", false, &entries);
    defer alloc.free(many);
    try std.testing.expect(std.mem.find(u8, many, "\n- a8\n- and 2 more\n") != null);
    try std.testing.expect(std.mem.find(u8, many, "- a9") == null);
    const eight = try startedResult(alloc, sent, "tester", false, entries[0..8]);
    defer alloc.free(eight);
    try std.testing.expect(std.mem.find(u8, eight, "\n- a8\n" ++ manage_guidance) != null);
    try std.testing.expect(std.mem.find(u8, eight, "more") == null);
}

/// One subagent in its owner's list (`Runtime.teamNote`).
const TeamRow = struct {
    name: []const u8,
    state: []const u8,
    outcome: ?[]const u8 = null,
    purpose: ?[]const u8 = null,
};

const team_head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
const team_guidance =
    "Manage them with judgment, as a lead manages a team: give related work to an idle one that already has the context, keep one while related work is likely to follow, and close one whose work is done when nothing ahead needs its context. When you cannot tell which ones the user still needs, ask the user at a natural point, such as when your list grows or the task ends, with your suggestion for each. Do not close one only to shorten this list.";

/// Pure: the owner's list of `rows`, up to `max_listed` of them with a
/// count of the rest, and how to manage them. Caller owns the result.
fn teamNoteText(alloc: Allocator, rows: []const TeamRow, max_listed: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeTeam(&out.writer, rows, max_listed) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeTeam(writer: *std.Io.Writer, rows: []const TeamRow, max_listed: usize) std.Io.Writer.Error!void {
    try writer.writeAll(team_head);
    const listed = @min(rows.len, max_listed);
    for (rows[0..listed]) |row| {
        try writer.print("\n- {s}: {s}", .{ row.name, row.state });
        if (row.outcome) |outcome| try writer.print(", last work {s}", .{outcome});
        try writer.writeByte('.');
        if (row.purpose) |purpose| try writer.print(" For: {s}", .{purpose});
    }
    if (rows.len > listed) try writer.print("\n- and {d} more; status lists every one.", .{rows.len - listed});
    try writer.print("\n{s}", .{team_guidance});
}

test "the owner's list says what each subagent does and is for, up to a limit" {
    const alloc = std.testing.allocator;
    const two = try teamNoteText(alloc, &.{
        .{ .name = "builder", .state = "working", .purpose = "You build the parser fix." },
        .{ .name = "reviewer", .state = "idle", .outcome = "completed" },
    }, 20);
    defer alloc.free(two);
    try std.testing.expectEqualStrings(team_head ++ "\n- builder: working. For: You build the parser fix.\n- reviewer: idle, last work completed.\n" ++ team_guidance, two);

    var rows: [5]TeamRow = undefined;
    for (&rows, 0..) |*row, index| row.* = .{ .name = ([_][]const u8{ "a", "b", "c", "d", "e" })[index], .state = "idle" };
    const capped = try teamNoteText(alloc, &rows, 3);
    defer alloc.free(capped);
    try std.testing.expect(std.mem.find(u8, capped, "\n- c: idle.\n- and 2 more; status lists every one.\n") != null);
    try std.testing.expect(std.mem.find(u8, capped, "- d:") == null);
}

/// `message`'s refusal when the child's running turn already holds as many
/// unread messages as it takes.
fn capacityResult(buf: []u8, agent: []const u8) []const u8 {
    return std.mem.print(buf, "{s} already has {d} unread messages from you. Its next step reads them; send this one again after that, or wait for its report.", .{ agent, managed_owner.max_unread_feedback }) catch "The subagent already has too many unread messages from you.";
}

/// `message`'s answer when the child is busy and the message waits, under
/// the child's report `rule`.
fn queuedResult(buf: []u8, agent: []const u8, rule: reports.Rule) []const u8 {
    if (rule == .never) return std.mem.print(buf, "{s} is busy, so the message waits and starts its next turn. " ++ never_reports ++ ".", .{agent}) catch "Queued.";
    return std.mem.print(buf, "{s} is busy, so the message waits and starts its next turn. Its report arrives on its own.", .{agent}) catch "Queued.";
}

/// What a cancelled work's report says about its end.
fn cancelledSentence(cause: ?child_state.Cause) []const u8 {
    const known = cause orelse return "Its turn was cancelled before it finished.";
    return switch (known) {
        .user_stop => "The user stopped its turn before it finished.",
        .fx_quit => "fx quit before it finished.",
        .user_close => "The user closed it before it finished. A later message to its name starts a new one.",
    };
}

/// `note`, then the text the subagent had written, when it wrote any.
fn withPartial(a: Allocator, note: []const u8, partial: ?[]const u8) ![]const u8 {
    const text = partial orelse return note;
    return a.print("{s}\n\nWhat it had written:\n{s}", .{ note, text });
}

/// A crash lost the work before the child started it (D33).
const lost_result = "fx stopped before this message reached the subagent, so it never ran. Send it again if it is still needed.";

test "terminal result projects every managed outcome without a lifecycle phase" {
    const completed = terminalResult(.{
        .phase = .finished,
        .outcome = .completed,
    }, "done");
    try std.testing.expect(completed.ok);
    try std.testing.expectEqualStrings("done", completed.result.?);
    try std.testing.expect(completed.error_code == null);

    const cases = [_]struct {
        outcome: child_state.Outcome,
        error_code: []const u8,
    }{
        .{ .outcome = .failed, .error_code = "child_failed" },
        .{ .outcome = .cancelled, .error_code = "child_cancelled" },
        .{ .outcome = .interrupted, .error_code = "child_interrupted" },
        .{ .outcome = .lost, .error_code = "child_lost" },
    };
    for (cases) |case| {
        const projected = terminalResult(.{
            .phase = .interrupted,
            .outcome = case.outcome,
        }, "partial");
        try std.testing.expect(!projected.ok);
        try std.testing.expectEqualStrings("partial", projected.result.?);
        try std.testing.expectEqualStrings(case.error_code, projected.error_code.?);
    }

    // Work lost before the child started it says so, so the parent can
    // send it again (D33).
    const lost = terminalResult(.{ .phase = .interrupted, .outcome = .lost }, null);
    try std.testing.expect(!lost.ok);
    try std.testing.expectEqualStrings(lost_result, lost.result.?);

    const missing = terminalResult(.{
        .phase = .finished,
        .outcome = .completed,
    }, null);
    try std.testing.expect(!missing.ok);
    try std.testing.expectEqualStrings("child_result_unavailable", missing.error_code.?);
}

fn managedAdmissionReady(
    alloc: Allocator,
    child_id: []const u8,
    created: bool,
    reply: ?SettingsReply,
) !Runtime.ManagedAdmission {
    return .{ .ready = .{ .child_id = try alloc.dupe(u8, child_id), .created = created, .reply = reply } };
}

fn managedAdmissionRejected(
    alloc: Allocator,
    child_id: ?[]const u8,
    why: refusal.Refusal,
) !Runtime.ManagedAdmission {
    return .{ .rejected = .{
        .child_id = if (child_id) |value| try alloc.dupe(u8, value) else null,
        .refusal = why,
    } };
}
noinline fn setActiveWorkSettings(
    alloc: Allocator,
    work: *child_state.ActiveWork,
    settings: ?child_state.ChildSettings,
) !void {
    const value = settings orelse return;
    if (value.isEmpty()) return;
    work.settings = try value.cloneOwned(alloc);
}

noinline fn traceContinueSkipped(child_id: []const u8, work_id: []const u8, reason: []const u8, err: anyerror) void {
    debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason={s} err={s}", .{ child_id, work_id, reason, @errorName(err) });
}
noinline fn adoptJoinedSettings(self: *Runtime, alloc: Allocator, child_id: []const u8, work: *child_state.ActiveWork) !void {
    var joined = try self.managed.peekJoinedSettings(alloc, child_id);
    defer if (joined) |*value| value.deinit(alloc);
    if (joined) |*value| work.carried = try value.cloneOwned(alloc);
}

noinline fn mergePendingWorkSettings(alloc: Allocator, head: *child_state.ActiveWork, next: *child_state.ActiveWork) void {
    const incoming = next.settings orelse return;
    if (incoming.isEmpty()) return;
    if (head.settings) |current| {
        current.mergeOwned(alloc, incoming);
    } else {
        head.settings = incoming;
        next.settings = null;
    }
}

fn makeManagedWork(
    alloc: Allocator,
    operation_id: []const u8,
    request_fingerprint: [32]u8,
    request: model_contract.Request,
    options: ExecuteOptions,
) !child_state.ActiveWork {
    const message = request.message.message;
    const id = try alloc.dupe(u8, operation_id);
    errdefer alloc.free(id);
    const owned_message = try alloc.dupe(u8, message);
    errdefer alloc.free(owned_message);
    const root_context = if (options.root_user_intent_context.len == 0)
        &.{}
    else
        try alloc.dupe(u8, options.root_user_intent_context);
    errdefer if (root_context.len > 0) alloc.free(root_context);
    return .{
        .id = id,
        .request_fingerprint = request_fingerprint,
        .message = owned_message,
        .root_user_intent_context = @constCast(root_context),
        .root_user_messages = try cloneStrings(alloc, options.root_user_messages),
        .root_user_evidence_complete = options.root_user_evidence_complete,
        .permission_mode = options.parent_permission_mode,
        .created_at_ms = options.timestamp_ms,
    };
}

fn assistantTextForWork(
    history: []const types.HistoryTurn,
    work_id: []const u8,
) ?[]const u8 {
    return switch (turnForWork(history, work_id) orelse return null) {
        .assistant => |value| value.assistant,
        .interrupted => |value| value.assistant orelse "",
        .compacted_summary => null,
    };
}

/// The newest saved turn of work `work_id`.
fn turnForWork(history: []const types.HistoryTurn, work_id: []const u8) ?types.HistoryTurn {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const candidate_work_id = session.historyTurnWorkId(history[index]) orelse continue;
        if (std.mem.eql(u8, candidate_work_id, work_id)) return history[index];
    }
    return null;
}

/// The files `files` changed, each path once, as one list; null when none.
/// Only the file tools record changes, so a shell command's are not in it.
fn listChangedFiles(a: Allocator, files: []const types.FileEvidence) !?[]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        if (file.status != .success or !execution_memory.isMutationFileAction(file.action)) continue;
        for (paths.items) |known| {
            if (std.mem.eql(u8, known, file.path)) break;
        } else try paths.append(a, file.path);
    }
    if (paths.items.len == 0) return null;
    return try std.mem.join(a, ", ", paths.items);
}

/// Builds the parent-facing guidance for a rejected model override.
fn modelOverrideFailureMessage(
    alloc: Allocator,
    comptime kind: enum { ambiguous, unknown },
    raw_model: []const u8,
    candidates: []const []const u8,
    existing_child: bool,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // An allocating writer fails only when it cannot grow.
    writeModelOverrideFailureMessage(&out.writer, kind, raw_model, candidates, existing_child) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeModelOverrideFailureMessage(
    writer: *std.Io.Writer,
    comptime kind: anytype,
    raw_model: []const u8,
    candidates: []const []const u8,
    existing_child: bool,
) std.Io.Writer.Error!void {
    switch (kind) {
        .ambiguous => {
            try writer.print("model override '{s}' matches multiple catalog models: ", .{raw_model});
            try writeCatalogCandidates(writer, candidates);
            try writer.writeAll(if (existing_child) ". Send the message again with an exact catalog model ID from `fx models ls --json`." else ". Retry with an exact catalog model ID from `fx models ls --json`.");
        },
        .unknown => {
            try writer.print("unknown model override '{s}'", .{raw_model});
            if (candidates.len > 0) {
                try writer.writeAll(". Closest catalog matches: ");
                try writeCatalogCandidates(writer, candidates);
                try writer.writeByte('.');
            } else try writer.writeAll("; no catalog model names match it.");
            try writer.writeAll(if (existing_child) " Run `fx models ls --json` to list the exact IDs, and send the message again with one of them." else " Run `fx models ls --json` to list the exact IDs, or omit model to inherit the parent's model.");
        },
    }
}

fn writeCatalogCandidates(writer: *std.Io.Writer, candidates: []const []const u8) std.Io.Writer.Error!void {
    for (candidates, 0..) |candidate, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.writeAll(candidate);
    }
}

/// Applies a child model choice to `defaults`. Inherited speed modes belong to
/// the parent's model, so choosing a different model clears them; keeping the
/// parent's model keeps them.
fn withChosenModel(defaults: Defaults, chosen: []const u8) Defaults {
    var resolved = defaults;
    if (!std.mem.eql(u8, resolved.model, chosen)) {
        resolved.fast_mode = false;
        resolved.ultrafast_mode = false;
    }
    resolved.model = chosen;
    return resolved;
}

/// Resolves the defaults used to seed a new child session. When the override
/// passed catalog resolution, `resolved_model` is the canonical catalog ID and
/// wins over the raw override text. The returned value borrows the override or
/// resolved model; the request, the resolved model, and the original defaults
/// must outlive the result.
fn effectiveDefaults(
    defaults: Defaults,
    override: model_contract.Override,
    resolved_model: ?[]const u8,
) Defaults {
    var resolved = defaults;
    if (override.model) |model| resolved = withChosenModel(resolved, resolved_model orelse model);
    if (override.effort) |effort| resolved.effort = effort;
    return resolved;
}

noinline fn clampMessageEffort(
    arena: Allocator,
    options: ExecuteOptions,
    same_catalog: bool,
    model: []const u8,
    wanted: types.ReasoningEffort,
) types.ReasoningEffort {
    if (!same_catalog) return wanted;
    const resolver = options.model_capability_resolver orelse return wanted;
    const capabilities = resolver.resolve(arena, model) catch return wanted;
    if (!capabilities.catalog_listed or capabilities.reasoning_efforts.len == 0) return wanted;
    return model_capabilities.effectiveEffort(capabilities, wanted);
}

fn captureAdmission(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: execution.CaptureRequest,
) execution.ServiceError!domain.AdmissionSnapshot {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    var snapshot = self.authority_resolver.resolve(alloc, request.child_id) catch
        return error.AdmissionFailed;
    defer snapshot.deinit(alloc);
    return admissionFrom(alloc, request, &snapshot);
}

/// A child's admission from its resolved authority and `request`'s saved
/// preferences.
fn admissionFrom(
    alloc: Allocator,
    request: execution.CaptureRequest,
    snapshot: *const authority.Snapshot,
) execution.ServiceError!domain.AdmissionSnapshot {
    const ultrafast_mode = request.preferences.ultrafast_mode and
        model_capabilities.ultrafastRoute(request.preferences.provider, request.preferences.model);
    if (request.preferences.ultrafast_mode and !ultrafast_mode) {
        debug_trace.logf(
            "subagent",
            "child ultrafast cleared child_id={s} provider={s} model={s} reason=off_ultrafast_route",
            .{ request.child_id, @tagName(request.preferences.provider), request.preferences.model },
        );
    }
    return domain.captureAdmission(alloc, .{
        .parent_id = request.parent_id,
        .source_id = request.source_id,
        .model = request.preferences.model,
        .provider = request.preferences.provider,
        .effort = request.preferences.effort,
        .fast_mode = request.preferences.fast_mode,
        .ultrafast_mode = ultrafast_mode,
        .permission_mode = snapshot.permission_mode,
        .tool_names = snapshot.tools,
        .rules = snapshot.rules,
        .grants = snapshot.grants,
        .permission_state = snapshot.permission_state,
        .integration_names = snapshot.integrations,
        .mcp_view = snapshot.mcp_view,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.AdmissionFailed,
    };
}

/// Relays a child's approval request to its parent, for the owner's hook.
fn noteApprovalHook(raw: *anyopaque, child_id: []const u8, name: []const u8, label: []const u8) bool {
    const self: *Runtime = @ptrCast(@alignCast(raw));
    return self.noteChildApproval(child_id, name, label);
}

fn bindChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!void {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    const bind_fn = self.child_runner.bind_fn orelse return;
    return bind_fn(self.child_runner.context, turn, cancel);
}

fn runChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return self.child_runner.run_fn(
        self.child_runner.context,
        turn,
        message,
        admission,
        cancel,
    );
}

const YieldedCandidate = enum {
    skip,
    no_saved_admission,
    ready,
};

fn yieldedContinuationCandidate(child: child_state.Child, closing: bool) YieldedCandidate {
    if (closing) return .skip;
    if (child.kind != .persistent) return .skip;
    switch (child.phase) {
        .idle, .interrupted => {},
        .running, .awaiting_approval, .finished => return .skip,
    }
    if (child.active != null) return .skip;
    const outcome = child.last_outcome orelse return .skip;
    if (outcome != .cancelled and outcome != .interrupted) return .skip;
    if (child.last_work_id == null) return .skip;
    if (child.last_admission == null) return .no_saved_admission;
    return .ready;
}

test "yieldedContinuationCandidate accepts open persistent cancelled or interrupted child with saved admission" {
    const admission: child_state.Admission = .{ .permission_mode = .ask };
    var persistent_idle: child_state.Child = .{
        .id = @constCast("child-1"),
        .kind = .{ .persistent = .{ .agent = @constCast("reviewer"), .instructions = &.{} } },
        .phase = .idle,
        .last_work_id = @constCast("work-1"),
        .last_outcome = .cancelled,
        .last_admission = admission,
    };
    try std.testing.expectEqual(YieldedCandidate.ready, yieldedContinuationCandidate(persistent_idle, false));

    persistent_idle.phase = .interrupted;
    persistent_idle.last_outcome = .interrupted;
    try std.testing.expectEqual(YieldedCandidate.ready, yieldedContinuationCandidate(persistent_idle, false));

    var no_admission = persistent_idle;
    no_admission.last_admission = null;
    try std.testing.expectEqual(YieldedCandidate.no_saved_admission, yieldedContinuationCandidate(no_admission, false));

    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(persistent_idle, true));

    var finished = persistent_idle;
    finished.phase = .finished;
    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(finished, false));

    var running = persistent_idle;
    running.phase = .running;
    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(running, false));

    var with_active = persistent_idle;
    with_active.active = .{ .id = @constCast("work-2"), .message = @constCast(""), .created_at_ms = 1 };
    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(with_active, false));

    var completed = persistent_idle;
    completed.last_outcome = .completed;
    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(completed, false));

    var no_work = persistent_idle;
    no_work.last_work_id = null;
    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(no_work, false));

    var one_off = persistent_idle;
    one_off.kind = .one_off;
    try std.testing.expectEqual(YieldedCandidate.skip, yieldedContinuationCandidate(one_off, false));
}

fn cloneStrings(
    alloc: Allocator,
    source: []const []const u8,
) ![][]u8 {
    const result = try alloc.alloc([]u8, source.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |value| alloc.free(value);
        alloc.free(result);
    }
    for (source) |value| {
        result[built] = try alloc.dupe(u8, value);
        built += 1;
    }
    return result;
}

const ModePolicy = union(enum) {
    full,
    active: struct {
        registry: mode_registry.Registry,
        id: []const u8,
    },

    fn allows(
        self: ModePolicy,
        tool_set: tool_set_contract.ToolSet,
        tool_name: []const u8,
    ) bool {
        return switch (self) {
            .full => true,
            .active => |active| active.registry.toolAllowed(
                tool_set,
                active.id,
                tool_name,
            ),
        };
    }
};

const CapabilityPolicy = struct {
    tool_set: tool_set_contract.ToolSet,
    mode: ModePolicy,
};

pub fn captureHostAuthorityWithMcpView(
    alloc: Allocator,
    policy: CapabilityPolicy,
    integration_names: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) !authority.HostAuthority {
    var tool_names: std.ArrayList([]const u8) = .empty;
    defer tool_names.deinit(alloc);
    for (policy.tool_set.registry.tools) |registered_tool| {
        if (!policy.mode.allows(policy.tool_set, registered_tool.name)) continue;
        if (permissions.rulesDenyAllTargetsForTool(rules, registered_tool.name)) continue;
        try tool_names.append(alloc, registered_tool.name);
    }
    // toolbox's open and search are decided under the names of the tools
    // they replaced, so a child's profile can keep or drop each one.
    if (toolbox_core.isAdvertised(tool_names.items)) for (toolbox_core.replaced) |name| {
        if (permissions.rulesDenyAllTargetsForTool(rules, name)) continue;
        try tool_names.append(alloc, name);
    };
    return authority.HostAuthority.captureWithPermissionStateAndMcpView(
        alloc,
        tool_names.items,
        integration_names,
        rules,
        grants,
        permission_state,
        mcp_view,
    );
}

test "the root's authority names toolbox's open and search, less the ones a rule denies" {
    const alloc = std.testing.allocator;
    const builtin_tools = @import("../../builtins/tools.zig");
    const tools = [_]@import("../tooling/tool_dispatch.zig").Tool{ builtin_tools.read_file, builtin_tools.toolbox };
    const with_toolbox = tool_set_contract.ToolSet{ .registry = .{ .tools = &tools }, .order = &.{ "read_file", "toolbox" }, .read_only_tool_names = &.{} };
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("skill"), .pattern = @constCast("*"), .action = .deny }};
    var root = try captureHostAuthorityWithMcpView(alloc, .{ .tool_set = with_toolbox, .mode = .full }, &.{}, .{ .rules = &rules }, &.{}, .{}, null);
    defer root.deinit(alloc);
    const contains = struct {
        fn in(names: []const []const u8, name: []const u8) bool {
            for (names) |entry| if (std.mem.eql(u8, entry, name)) return true;
            return false;
        }
    }.in;
    for ([_][]const u8{ "read_file", "toolbox", "capability_search", "mcp_select_tool" }) |name| {
        try std.testing.expect(contains(root.tools, name));
    }
    try std.testing.expect(!contains(root.tools, "skill"));

    // Without toolbox there is nothing to open or search through.
    const without = tool_set_contract.ToolSet{ .registry = .{ .tools = tools[0..1] }, .order = &.{"read_file"}, .read_only_tool_names = &.{} };
    var plain = try captureHostAuthorityWithMcpView(alloc, .{ .tool_set = without, .mode = .full }, &.{}, .{}, &.{}, .{}, null);
    defer plain.deinit(alloc);
    for (toolbox_core.replaced) |name| try std.testing.expect(!contains(plain.tools, name));
}

/// What each stop, close and quit test builds: a parent log, a fixture that
/// runs the children, and the host. Its parts point at each other, so it stays
/// where `init` built it. A test whose host a quit already tore down sets
/// `torn_down`, and `deinit` leaves the host alone.
const StopFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    fixture: MailboxFixture,
    runtime: *Runtime,
    torn_down: bool = false,

    fn init(self: *StopFixture, options: MailboxFixture) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.fixture = options;
        errdefer self.fixture.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        self.torn_down = false;
    }

    fn deinit(self: *StopFixture) void {
        if (!self.torn_down) self.runtime.deinit();
        self.fixture.deinit();
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *StopFixture) Allocator {
        return self.arena_state.allocator();
    }
};

/// One hold of a slot at a point an inline test chose: the first slot that
/// reaches it waits until `release`, and the test learns it is there with
/// `waitHeld`. The controls' hooks in `end_test_controls.zig` and
/// `start_test_controls.zig` call `once`.
const TestHold = struct {
    held: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    fn reset(self: *TestHold) void {
        self.held = .unset;
        self.go = .unset;
        self.calls.store(0, .seq_cst);
    }

    fn once(self: *TestHold) void {
        if (self.calls.fetchAdd(1, .seq_cst) != 0) return;
        self.held.set(io_mod.getIo());
        holdForTest(&self.go, "TestHold");
    }

    fn release(self: *TestHold) void {
        self.go.set(io_mod.getIo());
    }

    fn waitHeld(self: *TestHold) !void {
        self.held.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
    }
};

/// A hold at the control `field` of `Controls`, whose hook takes the child's
/// id.
fn HeldAt(comptime Controls: type, comptime field: []const u8) type {
    return struct {
        var hold = TestHold{};

        fn at(_: []const u8) void {
            hold.once();
        }

        fn arm() void {
            hold.reset();
            @field(Controls, field) = at;
        }

        /// Stops holding. Call it once no slot thread runs any more, since a
        /// slot reads the hook when each of its works ends.
        fn clear() void {
            @field(Controls, field) = null;
        }

        fn release() void {
            hold.release();
        }

        fn waitHeld() !void {
            try hold.waitHeld();
        }
    };
}

/// The start of a work, before its worker attaches.
const HeldStart = HeldAt(start_test_controls, "test_hold");

/// A hold at `end_test_controls.test_hold_run`, which `recorded` picks: after a
/// work's turn ended, before the slot records its end (false), or after it
/// recorded the end, before the host's end hook runs (true).
fn HeldRun(comptime recorded: bool) type {
    return struct {
        var hold = TestHold{};

        fn at(_: []const u8, now_recorded: bool) void {
            if (now_recorded == recorded) hold.once();
        }

        fn arm() void {
            hold.reset();
            end_test_controls.test_hold_run = at;
        }

        /// Stops holding. Call it once no slot thread runs any more, since a
        /// slot reads the hook when each of its works ends.
        fn clear() void {
            end_test_controls.test_hold_run = null;
        }

        fn release() void {
            hold.release();
        }

        fn waitHeld() !void {
            try hold.waitHeld();
        }
    };
}

/// A work whose turn ended with the parent's messages unread, before the
/// slot records its end.
const HeldAfterRun = HeldRun(false);

/// A work whose end is recorded, before the host's end hook runs.
const HeldRecorded = HeldRun(true);

/// Waits for the slot of `child_id` to end its last work, which is the slot's
/// `done` event: the slot sets it after its end hook returned, so every write
/// that end makes is in by then, the close of a closing child included.
/// `waitUntilQuiet` is not enough for a test that reads that state: the host
/// stops counting a closing child as working (`endClosingWorkLocked`) before it
/// writes the close (`settleClose`).
fn waitForSlotEnd(runtime: *Runtime, child_id: []const u8) !void {
    _ = runtime.managed.wait(child_id, .{ .clock = .awake, .raw = .fromSeconds(30) }) catch |err| {
        // A closed child is gone from the registry once its slot ends.
        if (err != error.ChildUnavailable) return err;
    };
    try std.testing.expect(!runtime.managed.hasRunningChild(child_id));
}

/// Waits until the slot reaches `PublishHold`: its work ended and the host chose
/// what follows.
fn waitPublishHeld() !void {
    if (!testing_event.setInTime(&PublishHold.reached)) return error.Timeout;
}

const EndHooks = struct {
    /// The first work of "reviewer" ends with a message waiting, which its
    /// end hook installs as the next work; the slot stops in `PublishHold`
    /// until the test lets it go. Returns once it is there.
    fn endFirstWorkHoldingNext(runtime: *Runtime, fixture: *MailboxFixture, arena: Allocator) !void {
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        try waitForRuns(fixture, 1);
        const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
        try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
        fixture.release.set(io_mod.getIo());
        try waitPublishHeld();
    }
};

const Leftovers = struct {
    /// The first work of "reviewer" takes no steering, and a second message
    /// joins its turn: the turn ends with that message unread, which the slot
    /// keeps for the host to queue. The slot ends the work once the test lets
    /// the hold go, so the caller arms a hold first.
    fn endFirstWorkUnread(runtime: *Runtime, fixture: *MailboxFixture, arena: Allocator) !void {
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        try waitForRuns(fixture, 1);
        const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
        try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
        fixture.release.set(io_mod.getIo());
    }

    const start_wait_limit_ms: u64 = 200;
    const dropped_stop = "Stopped reviewer: its turn ended, and the message waiting for it was dropped.";
    /// A stop after the end is recorded finds no turn to stop.
    const dropped_not_working = "reviewer was not working; the message waiting for it was dropped.";
};

test "a stop that lands as the next work is installed drops it, and it never begins" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try EndHooks.endFirstWorkHoldingNext(runtime, fixture, arena);
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    PublishHold.release();
    try waitForSlotEnd(runtime, child_id);
    // Only the first work's turn began, and the stop's answer says what it
    // dropped.
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended, and the message waiting for it was dropped.") != null);
    // The first work's own report is the only one: the stop owes none.
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[0], "DONE first"));
    // The work that never began is finished, not left active.
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    const child = registry.findPersistent("reviewer").?;
    try std.testing.expect(child.active == null);
    try std.testing.expectEqual(child_state.Outcome.cancelled, child.last_outcome.?);
    try std.testing.expect(!child.last_report_owed);
}

test "a stop that lands as two waiting messages are installed as one work counts both" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "third" } }, "call-3", null);
    fixture.release.set(io_mod.getIo());
    try waitPublishHeld();
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-4", null);
    PublishHold.release();
    try waitForSlotEnd(runtime, try reviewerId(runtime, arena));
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended, and the 2 messages waiting for it were dropped.") != null);
}

test "a stop that lands as the message a turn never took is installed counts it, and it never begins" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try waitPublishHeld();
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    PublishHold.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_stop) != null);
    // Only the first work's turn began.
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
}

test "a stop that lands as the user's turn ends and the waiting message starts drops it" {
    defer HeldStart.clear();
    var t: StopFixture = undefined;
    try t.init(.{});
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    HeldStart.arm();
    defer HeldStart.release();

    // The user's turn ends, and the message that waited for it becomes the
    // work of a new slot, held before its worker attaches.
    runtime.endUserWork(child_id, work_id, .completed, "");
    try HeldStart.waitHeld();
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    HeldStart.release();
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended, and the message waiting for it was dropped.") != null);
}

test "a stop that lands between a turn's end and the slot finishing its work counts the message the turn never took" {
    HeldAfterRun.arm();
    defer HeldAfterRun.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldAfterRun.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldAfterRun.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    HeldAfterRun.release();
    try waitForSlotEnd(runtime, child_id);
    // The message the turn never took does not run, and the stop said so.
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_stop) != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findPersistent("reviewer").?.active == null);
}

/// What a stop hook did. A hook counts itself as entered only once the wait it
/// makes for the slot has succeeded. A wait that ran out is counted apart and
/// says what it waited for, so a test or cell that checks both fails when the
/// slot never went on, and does not read on as if it had.
const InStopCount = struct {
    entered: std.atomic.Value(u32) = .init(0),
    timed_out: std.atomic.Value(u32) = .init(0),

    fn reset(self: *InStopCount) void {
        self.entered.store(0, .seq_cst);
        self.timed_out.store(0, .seq_cst);
    }

    /// Notes how a hook's wait for `what` ended.
    fn countHookWait(self: *InStopCount, waited: anyerror!void, what: []const u8) void {
        waited catch {
            _ = self.timed_out.fetchAdd(1, .seq_cst);
            std.debug.print("a stop's hook waited 10 s and {s}\n", .{what});
            return;
        };
        _ = self.entered.fetchAdd(1, .seq_cst);
    }

    /// Fails unless no wait ran out and the hook was entered `expected` times.
    fn expectEntered(self: *InStopCount, expected: u32) !void {
        try std.testing.expectEqual(@as(u32, 0), self.timed_out.load(.seq_cst));
        try std.testing.expectEqual(expected, self.entered.load(.seq_cst));
    }
};

/// The slot's end and the host's hold in a parent's stop or close
/// (`end_test_controls.test_hold_stop`): the slot waits after its turn ended and
/// before it records the end, and again once it has. From its hook the stop or
/// close lets the slot go and waits until the end is recorded, so the end runs
/// right after the owner stopped the turn.
const EndInStop = struct {
    var before = TestHold{};
    var after = TestHold{};
    var count = InStopCount{};

    fn heldAt(_: []const u8, recorded: bool) void {
        if (recorded) after.once() else before.once();
    }

    fn inStop(_: []const u8) void {
        before.release();
        count.countHookWait(after.waitHeld(), "the slot's end was not recorded");
    }

    fn arm() void {
        before.reset();
        after.reset();
        count.reset();
        end_test_controls.test_hold_run = heldAt;
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        before.release();
        after.release();
    }
};

/// The same for a work the slot starts or the host chose, held before its
/// worker attaches: the hook lets the worker attach and waits until it has, so
/// the attach runs right after the owner stopped the work.
const AttachInStop = struct {
    var count = InStopCount{};

    fn inStop(_: []const u8) void {
        HeldStart.release();
        count.countHookWait(AttachedHold.first.waitHeld(), "the work's worker did not attach");
    }

    fn arm() void {
        count.reset();
        HeldStart.arm();
        AttachedHold.arm(0);
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        HeldStart.clear();
        fixture_run_hook = null;
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        HeldStart.release();
        AttachedHold.release();
    }
};

/// The same for a work the host chose that ends before its worker attaches: the
/// hook lets the slot go on and waits until the work's end is recorded.
const EndedInStop = struct {
    var count = InStopCount{};

    fn inStop(_: []const u8) void {
        PublishHeldTwice.first.release();
        count.countHookWait(HeldRecorded.waitHeld(), "the work's end was not recorded");
    }

    fn arm() void {
        count.reset();
        HeldRecorded.arm();
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
        end_test_controls.test_hold_stop = null;
    }
};

/// Fails with the answer in the output when it lacks `expected`.
fn expectAnswerHas(answer: []const u8, expected: []const u8) !void {
    if (std.mem.find(u8, answer, expected) != null) return;
    std.debug.print("expected the answer to hold: {s}\nthe answer: {s}\n", .{ expected, answer });
    return error.TestExpectedEqual;
}

const stopped_and_dropped = "Stopped reviewer: its turn ended, and the message waiting for it was dropped.";
const closed_and_dropped = "Closed reviewer, ending its turn. The message waiting for it was dropped. A later message to reviewer starts a new one.";

test "a stop whose turn's slot ends right after the owner stopped it counts the message the turn never took" {
    EndInStop.arm();
    defer EndInStop.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer EndInStop.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try EndInStop.before.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    // A second stop of the same end counts nothing more.
    const again = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-4", null);
    EndInStop.release();
    try waitForSlotEnd(runtime, child_id);
    try expectAnswerHas(stopped, stopped_and_dropped);
    try std.testing.expect(std.mem.find(u8, again, "dropped") == null);
    // Each stop let the slot go inside it, and the slot's end was recorded
    // there, in time.
    try EndInStop.count.expectEntered(2);
    // The message never ran, and a stop owes no report.
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.reportCount());
}

test "the parent's close whose turn's slot ends right after the owner stopped it counts the message the turn never took" {
    EndInStop.arm();
    defer EndInStop.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer EndInStop.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try EndInStop.before.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    EndInStop.release();
    try waitForSlotEnd(runtime, child_id);
    try expectAnswerHas(closed, closed_and_dropped);
    try EndInStop.count.expectEntered(1);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findById(child_id) == null);
}

/// A work the host chose from the message that waited for the user's turn is
/// held before its worker attaches; the hook in the stop or close lets it
/// attach.
fn heldChosenWork(t: *StopFixture, child_id: *[]const u8, work_id: *[]u8) !void {
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    child_id.* = try reviewerId(runtime, arena);
    work_id.* = runtime.beginUserWork(alloc, child_id.*, null, null).?;
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    AttachInStop.arm();
    runtime.endUserWork(child_id.*, work_id.*, .completed, "");
    try HeldStart.waitHeld();
}

test "a stop whose chosen work attaches right after the owner stopped it counts the message that waited for it" {
    defer AttachInStop.clear();
    var t: StopFixture = undefined;
    try t.init(.{});
    defer t.deinit();
    const alloc = std.testing.allocator;
    const runtime = t.runtime;
    const fixture = &t.fixture;
    var child_id: []const u8 = undefined;
    var work_id: []u8 = undefined;
    try heldChosenWork(&t, &child_id, &work_id);
    defer alloc.free(work_id);
    defer AttachInStop.release();

    const stopped = try callTool(runtime, t.arena(), .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    AttachInStop.release();
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try expectAnswerHas(stopped, stopped_and_dropped);
    try AttachInStop.count.expectEntered(1);
}

test "the parent's close whose chosen work attaches right after the owner stopped it counts the message that waited for it" {
    defer AttachInStop.clear();
    var t: StopFixture = undefined;
    try t.init(.{});
    defer t.deinit();
    const alloc = std.testing.allocator;
    const runtime = t.runtime;
    const fixture = &t.fixture;
    var child_id: []const u8 = undefined;
    var work_id: []u8 = undefined;
    try heldChosenWork(&t, &child_id, &work_id);
    defer alloc.free(work_id);
    defer AttachInStop.release();

    const closed = try callTool(runtime, t.arena(), .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    AttachInStop.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try expectAnswerHas(closed, closed_and_dropped);
    try AttachInStop.count.expectEntered(1);
}

/// A parent's stop or close of a work the host chose, whose bind to its agent
/// then ends it before its worker attaches, the end recorded right after the
/// owner stopped the work.
fn expectCountedWhenChosenWorkEnds(actor: Actor, expected: []const u8) !void {
    defer EndedInStop.clear();
    var cell: AccountCell = undefined;
    try cell.init(.next_one_failed, true, false);
    defer cell.deinit();
    try cell.reach();
    EndedInStop.arm();
    defer HeldRecorded.release();
    try cell.act(actor, 1);
    HeldRecorded.release();
    try cell.finish();
    try expectAnswerHas(cell.answers.items[0], expected);
    try EndedInStop.count.expectEntered(1);
    // Only the first work's turn began.
    try std.testing.expectEqual(@as(usize, 1), cell.fixture.begun.load(.seq_cst));
}

test "a stop whose chosen work ends before it attaches right after the owner stopped it counts the message that waited for it" {
    try expectCountedWhenChosenWorkEnds(.parent_stop, stopped_and_dropped);
}

test "the parent's close whose chosen work ends before it attaches right after the owner stopped it counts the message that waited for it" {
    try expectCountedWhenChosenWorkEnds(.parent_close, closed_and_dropped);
}

test "the parent's close that lands as the next work is installed drops it, and it never begins" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try EndHooks.endFirstWorkHoldingNext(runtime, fixture, arena);
    const child_id = try reviewerId(runtime, arena);
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    PublishHold.release();
    // The close is written as the slot ends, after the host stops counting
    // the child as working.
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, closed, "Closed reviewer, ending its turn. The message waiting for it was dropped.") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findById(child_id) == null);
}

test "the parent's close that lands before the end hook runs counts the message the turn never took" {
    HeldRecorded.arm();
    defer HeldRecorded.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecorded.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldRecorded.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
    HeldRecorded.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expect(std.mem.find(u8, closed, "Closed reviewer. The message waiting for it was dropped. A later message to reviewer starts a new one.") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findById(child_id) == null);
}

test "the user's close that lands as the next work is installed ends it, and its report says the user closed it" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try EndHooks.endFirstWorkHoldingNext(runtime, fixture, arena);
    const child_id = try reviewerId(runtime, arena);
    const closed = (try runtime.closeChild(child_id, .user)).?;
    PublishHold.release();
    try waitForSlotEnd(runtime, child_id);
    // The close ends the chosen work, so its message never runs. It counts
    // nothing of it, as before: the work's own report says the user closed it.
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try std.testing.expect(closed.stopped);
    try std.testing.expectEqual(@as(usize, 0), closed.dropped);
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[0], "DONE first"));
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], "The user closed it before it finished.") != null);
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], " dropped=") == null);
    try std.testing.expectEqual(child_state.EndFacts{ .cause = .user_close }, fixture.ends.items[1]);
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

test "a message sent after a stop that landed before the end hook runs starts the next work once, and the dropped one does not" {
    start_test_controls.test_wait_limit_ms = Leftovers.start_wait_limit_ms;
    defer start_test_controls.test_wait_limit_ms = null;
    HeldRecorded.arm();
    defer HeldRecorded.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecorded.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldRecorded.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    // The stopped work reads no more messages: this one waits for the next.
    const later = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "later" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, later, "waits") != null);
    HeldRecorded.release();
    try waitUntilQuiet(runtime);
    try waitForSlotEnd(runtime, child_id);
    // The first work, then "later" once: "also this" never ran.
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], " completed DONE later"));
    // The answer says the turn had ended, and the message was dropped.
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_not_working) != null);
}

test "a stop that lands after the slot finished its work and before its end hook runs counts the message the turn never took" {
    HeldRecorded.arm();
    defer HeldRecorded.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecorded.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldRecorded.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    // A second stop of the same end counts nothing more.
    const again = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-4", null);
    HeldRecorded.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    // The work ended before the stop, so its own report is the only one.
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[0], "DONE first"));
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expect(registry.findPersistent("reviewer").?.active == null);
    // The answer says the turn had ended and the message was dropped; a second
    // stop of the same end counts nothing more.
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_not_working) != null);
    try std.testing.expect(std.mem.find(u8, again, "dropped") == null);
}

test "the user's stop that lands after the slot finished its work and before its end hook runs leaves the message the turn never took to start the next work" {
    HeldRecorded.arm();
    defer HeldRecorded.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecorded.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldRecorded.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    // The user's stop ends no work and counts nothing of the kept message, as
    // before: the hook queues it, and it starts the next work.
    runtime.userStopped(child_id, 0);
    runtime.userStopped(child_id, 0);
    HeldRecorded.release();
    try waitUntilQuiet(runtime);
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], " completed DONE also this"));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

test "a stop after the run of a turn the user stopped returned counts the message that turn never took" {
    HeldAfterRun.arm();
    defer HeldAfterRun.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldAfterRun.release();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    const child_id = try reviewerId(runtime, arena);
    // The user's stop of the running turn counts nothing, as on `main`: it
    // ends no work and sets no cancel. The turn ends with the message unread,
    // and the parent's stop that follows counts it, since nothing has.
    runtime.userStopped(child_id, 0);
    fixture.release.set(io_mod.getIo());
    try HeldAfterRun.waitHeld();
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    HeldAfterRun.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_stop) != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

test "a message counted by the parent's stop is not counted again by the user's close of the same turn" {
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true, .linger = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    // A lingering turn leaves only when released, as the test ends or fails.
    defer fixture.release.set(io_mod.getIo());

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_stop) != null);
    // The cancelled turn is still winding down, with that message queued: the
    // stop counted it, and the close counts nothing more.
    const closed = (try runtime.closeChild(child_id, .user)).?;
    try std.testing.expectEqual(@as(usize, 0), closed.dropped);
    fixture.release.set(io_mod.getIo());
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    if (fixture.linger_timed_out.load(.seq_cst)) {
        std.debug.print("the lingering turn was not released within 10 s\n", .{});
        return error.LingerNotReleasedWithin10s;
    }
}

/// A hold after each of the first two works recorded its end, before the host's
/// end hook runs: the slot's second end starts from what its first left.
const HeldRecordedTwice = struct {
    var first = TestHold{};
    var second = TestHold{};
    var ends = std.atomic.Value(u32).init(0);

    fn at(_: []const u8, recorded: bool) void {
        if (!recorded) return;
        switch (ends.fetchAdd(1, .seq_cst)) {
            0 => first.once(),
            1 => second.once(),
            else => {},
        }
    }

    fn arm() void {
        first.reset();
        second.reset();
        ends.store(0, .seq_cst);
        end_test_controls.test_hold_run = at;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
    }

    fn releaseAll() void {
        first.release();
        second.release();
    }
};

/// The first work ends with a message unread, which a stop drops before the
/// end hook runs; the message that follows it starts a second work, which a
/// message joins and which ends with that one unread. Returns once the second
/// work's end is recorded.
fn endSecondWorkUnread(runtime: *Runtime, fixture: *MailboxFixture, arena: Allocator) !void {
    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldRecordedTwice.first.waitHeld();
    const first = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, first, Leftovers.dropped_not_working) != null);
    const later = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "later" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, later, "waits") != null);
    // The second work waits for its release, as the first did.
    fixture.release.reset();
    HeldRecordedTwice.first.release();
    try waitForRuns(fixture, 2);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "again" } }, "call-5", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    fixture.release.set(io_mod.getIo());
    try HeldRecordedTwice.second.waitHeld();
}

test "a stop of a work's end counts what that work left unread after an earlier stop counted what its work left" {
    start_test_controls.test_wait_limit_ms = Leftovers.start_wait_limit_ms;
    defer start_test_controls.test_wait_limit_ms = null;
    HeldRecordedTwice.arm();
    defer HeldRecordedTwice.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecordedTwice.releaseAll();

    try endSecondWorkUnread(runtime, fixture, arena);
    const second = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-6", null);
    try std.testing.expect(std.mem.find(u8, second, Leftovers.dropped_not_working) != null);
    HeldRecordedTwice.releaseAll();
    try waitForSlotEnd(runtime, try reviewerId(runtime, arena));
    try std.testing.expectEqual(@as(usize, 2), fixture.runs.load(.seq_cst));
}

test "the message a work left unread runs as the next work after an earlier stop dropped what its work left" {
    start_test_controls.test_wait_limit_ms = Leftovers.start_wait_limit_ms;
    defer start_test_controls.test_wait_limit_ms = null;
    HeldRecordedTwice.arm();
    defer HeldRecordedTwice.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecordedTwice.releaseAll();

    try endSecondWorkUnread(runtime, fixture, arena);
    HeldRecordedTwice.releaseAll();
    try waitUntilQuiet(runtime);
    try waitForSlotEnd(runtime, try reviewerId(runtime, arena));
    // The first work, "later", then "again", which the second work left unread.
    try std.testing.expectEqual(@as(usize, 3), fixture.runs.load(.seq_cst));
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[fixture.reportCount() - 1], " completed DONE again"));
}

test "a second stop of a turn that ended counts nothing the first stop counted" {
    HeldAfterRun.arm();
    defer HeldAfterRun.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldAfterRun.release();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
    const first = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, first, Leftovers.dropped_stop) != null);
    // The cancelled turn ends with that message unread, which its slot keeps;
    // a second stop meets it there and counts it no more.
    try HeldAfterRun.waitHeld();
    const second = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-4", null);
    try std.testing.expect(std.mem.find(u8, second, "dropped") == null);
    HeldAfterRun.release();
    try waitForSlotEnd(runtime, try reviewerId(runtime, arena));
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
}

test "a close after a stop in the gap before the end hook counts nothing the stop counted" {
    HeldRecorded.arm();
    defer HeldRecorded.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true, .steerable = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer HeldRecorded.release();

    try Leftovers.endFirstWorkUnread(runtime, fixture, arena);
    try HeldRecorded.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-4", null);
    HeldRecorded.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs.load(.seq_cst));
    try std.testing.expect(std.mem.find(u8, stopped, Leftovers.dropped_not_working) != null);
    try std.testing.expect(std.mem.find(u8, closed, "Closed reviewer. A later message to reviewer starts a new one.") != null);
    try std.testing.expect(std.mem.find(u8, closed, "dropped") == null);
}

test "the user's stop that lands as the next work is installed counts nothing, and its work runs" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try EndHooks.endFirstWorkHoldingNext(runtime, fixture, arena);
    const child_id = try reviewerId(runtime, arena);
    // The user's stop ends no work and cancels none (`Owner.noteUserStop`), so
    // the work the host chose runs, and it must not report its message as
    // dropped.
    runtime.userStopped(child_id, 0);
    PublishHold.release();
    try waitForSlotEnd(runtime, child_id);
    try std.testing.expectEqual(@as(usize, 2), fixture.begun.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], "DONE second"));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

test "the user's stop that lands as the user's turn ends and the waiting message starts counts nothing, and its work runs" {
    defer HeldStart.clear();
    var t: StopFixture = undefined;
    try t.init(.{});
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    HeldStart.arm();
    defer HeldStart.release();

    runtime.endUserWork(child_id, work_id, .completed, "");
    try HeldStart.waitHeld();
    // The new slot has no worker yet; the user's stop cancels nothing there.
    runtime.userStopped(child_id, 0);
    HeldStart.release();
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.begun.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
    try std.testing.expect(std.mem.endsWith(u8, fixture.reports.items[1], "DONE after the user"));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

test "a stop of the next work after the user's stop counted nothing counts its message once" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try EndHooks.endFirstWorkHoldingNext(runtime, fixture, arena);
    const child_id = try reviewerId(runtime, arena);
    runtime.userStopped(child_id, 0);
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    PublishHold.release();
    try waitForSlotEnd(runtime, child_id);
    // The parent's stop ends the work and counts its message, once, and the
    // user's stop before it left nothing for the report to repeat.
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended, and the message waiting for it was dropped.") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
}

/// A close of `child_id` that lands as the user's turn ends and the waiting
/// message starts a new slot, held before its worker attaches.
fn expectCloseWhereWaitingMessageStarts(by: Runtime.CloseBy) !void {
    defer HeldStart.clear();
    var t: StopFixture = undefined;
    try t.init(.{});
    defer t.deinit();
    const alloc = std.testing.allocator;
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const work_id = runtime.beginUserWork(alloc, child_id, null, null).?;
    defer alloc.free(work_id);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "after the user" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    HeldStart.arm();
    defer HeldStart.release();

    runtime.endUserWork(child_id, work_id, .completed, "");
    try HeldStart.waitHeld();
    const closed = (try runtime.closeChild(child_id, by)).?;
    HeldStart.release();
    try waitUntilQuiet(runtime);
    // The close ends that work, so its message never runs. The parent's close
    // counts it; the user's counts nothing, and the work's report says so.
    try std.testing.expect(closed.stopped);
    try std.testing.expectEqual(@as(usize, if (by == .parent) 1 else 0), closed.dropped);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun.load(.seq_cst));
}

test "the parent's close that lands as the waiting message starts drops it, and it never runs" {
    try expectCloseWhereWaitingMessageStarts(.parent);
}

test "the user's close that lands as the waiting message starts ends it, and it never runs" {
    try expectCloseWhereWaitingMessageStarts(.user);
}

const AfterFailedBind = enum { parent_stop, parent_close, user_close };

/// The slot's first work ends and the host chooses the message that waited as
/// its second, which then fails to bind to its agent before its worker
/// attaches. A stop or close lands where that failed work's end is recorded
/// and the host's end hook has not run: its message is accounted for by its
/// failed report, so the stop or close counts none of it.
fn expectNothingCountedAfterFailedBind(action: AfterFailedBind) !void {
    const alloc = std.testing.allocator;
    HeldRecordedTwice.arm();
    defer HeldRecordedTwice.clear();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted_worker = worker_runtime.WorkerRuntime{};
    defer hosted_worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .hosted = &hosted_worker };
    defer fixture.deinit();
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    defer HeldRecordedTwice.releaseAll();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "is busy") != null);
    fixture.bind_fails.store(true, .seq_cst);
    fixture.release.set(io_mod.getIo());
    // The first work's end is recorded; the hook installs the waiting message
    // as the next work, which fails to bind and ends at once.
    try HeldRecordedTwice.first.waitHeld();
    HeldRecordedTwice.first.release();
    try HeldRecordedTwice.second.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    switch (action) {
        .parent_stop => {
            const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
            try std.testing.expect(std.mem.find(u8, stopped, "reviewer was not working.") != null);
            try std.testing.expect(std.mem.find(u8, stopped, "dropped") == null);
        },
        .parent_close => {
            const closed = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-3", null);
            try std.testing.expect(std.mem.find(u8, closed, "Closed reviewer.") != null);
            try std.testing.expect(std.mem.find(u8, closed, "dropped") == null);
        },
        .user_close => {
            const closed = (try runtime.closeChild(child_id, .user)).?;
            try std.testing.expect(!closed.stopped);
            try std.testing.expectEqual(@as(usize, 0), closed.dropped);
        },
    }
    HeldRecordedTwice.releaseAll();
    try waitForSlotEnd(runtime, child_id);
    // The failed work's report is what main reads of its message, with no count.
    try std.testing.expectEqual(@as(usize, 0), runtime.user_dropped.items.len);
    if (action == .parent_stop) {
        try std.testing.expectEqual(@as(usize, 2), fixture.reportCount());
        try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], " failed ") != null);
        try std.testing.expect(std.mem.find(u8, fixture.reports.items[1], " dropped=") == null);
    }
}

test "a stop after a work that failed to bind ended counts none of its messages" {
    try expectNothingCountedAfterFailedBind(.parent_stop);
}

test "a close by the parent after a work that failed to bind ended counts none of its messages" {
    try expectNothingCountedAfterFailedBind(.parent_close);
}

test "a close by the user after a work that failed to bind ended counts none of its messages" {
    try expectNothingCountedAfterFailedBind(.user_close);
}

test "a stop after the next work began does not count its message" {
    PublishHold.arm();
    defer PublishHold.clear();
    var t: StopFixture = undefined;
    try t.init(.{ .hold = true });
    defer t.deinit();
    const arena = t.arena();
    const runtime = t.runtime;
    const fixture = &t.fixture;
    defer PublishHold.release();

    try EndHooks.endFirstWorkHoldingNext(runtime, fixture, arena);
    // The next work's run waits for a release of its own.
    fixture.release.reset();
    PublishHold.release();
    try waitForRuns(fixture, 2);
    try std.testing.expectEqual(@as(usize, 2), fixture.begun.load(.seq_cst));
    const stopped = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-3", null);
    try std.testing.expect(std.mem.find(u8, stopped, "Stopped reviewer: its turn ended.") != null);
    try std.testing.expect(std.mem.find(u8, stopped, "dropped") == null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 1), fixture.reportCount());
}

// ---------------------------------------------------------------------------
// The accounting table.
//
// The rule, for each message `m` that main sent to a subagent
// (`tests/tla/subagent/StopMessage.tla` NoSilentLoss and CountedNeverRead).
// An account of `m` is one of: (i) `m`'s turn began; (ii) a count includes `m`,
// the N of a stop's or close's answer or of a user's note the host delivered;
// (iii) the report of `m`'s own work says the work failed or was cancelled.
//
//   R1, never false: if (ii) or (iii) holds for `m`, its turn never begins.
//   R2, never silent: if `m`'s turn never begins, (ii) or (iii) holds.
//   R3, once: `m` has exactly one account. A count beside the report of a work
//   that failed for another cause is two; so are two counts.
//
// Every cell below puts one subagent in one window of its slot, has one actor
// or two in a row act there, lets everything finish, and checks the three
// rules from what main reads and what ran. The cells that no key press or
// production caller reaches stay in the table as the host's contracts: the
// user's stop in any slot window (`Runtime.userStopped` is called only while
// the child's run is in flight or the user's own turn runs, and both have
// ended before the slot goes on), and a work cancelled before it attaches on
// its own (`Owner.cancel` has no production caller).

const Actor = enum { parent_stop, parent_close, user_close, user_stop };

/// One action, or two in a row, at one window.
const Plan = struct {
    first: Actor,
    second: ?Actor = null,

    /// Whether a parent's stop or close is one of the actions.
    fn hasParent(self: Plan) bool {
        return self.first == .parent_stop or self.first == .parent_close or
            self.second == Actor.parent_stop or self.second == Actor.parent_close;
    }

    /// Whether a parent's stop or close meets a child that is still open, and
    /// so runs the hook inside the stop. Every plan with one does, but the
    /// user's close and then the parent's: the second close finds the child
    /// already closing and returns before the hook.
    fn reachesStopHook(self: Plan) bool {
        if (self.first == .user_close and self.second == Actor.parent_close) return false;
        return self.hasParent();
    }
};

/// The pairs that end in a user's stop: the two that follow a parent's stop or
/// close of the same turn are run, since a cancelled turn is still in flight
/// until it is saved and the user's stop can reach it. The fixture's user stop
/// calls the worker's drop directly, as the app does once its Esc check has
/// passed. The two that follow a user's stop or close are not run: the app's Esc
/// and approval paths skip a turn whose cancel is already requested.
const table_plans = [_]Plan{
    .{ .first = .parent_stop },
    .{ .first = .parent_close },
    .{ .first = .user_close },
    .{ .first = .user_stop },
    .{ .first = .parent_stop, .second = .user_close },
    .{ .first = .user_close, .second = .parent_stop },
    .{ .first = .parent_stop, .second = .parent_close },
    .{ .first = .parent_close, .second = .parent_stop },
    .{ .first = .parent_stop, .second = .parent_stop },
    .{ .first = .user_stop, .second = .parent_stop },
    .{ .first = .user_close, .second = .parent_close },
    .{ .first = .parent_close, .second = .user_close },
    .{ .first = .user_stop, .second = .parent_close },
    .{ .first = .parent_close, .second = .parent_close },
    .{ .first = .user_close, .second = .user_close },
    .{ .first = .user_stop, .second = .user_close },
    .{ .first = .parent_stop, .second = .user_stop },
    .{ .first = .parent_close, .second = .user_stop },
};

const Scenario = enum {
    /// A turn is running and one message of the parent's joined it unread.
    running_unread,
    /// The first work's turn returned and its end is not recorded yet: nothing
    /// else waits (`_clean`), or a message joined its turn and is kept.
    returned_clean,
    returned_kept,
    /// The second work, chosen from a waiting message, ended before its worker
    /// attached, and its end is not recorded yet: its bind failed, or it was
    /// cancelled before it attached.
    returned_failed,
    returned_cancelled,
    /// The same, with the end recorded and the host's end hook not run yet; a
    /// message waits, which the hook installs as the next work.
    recorded_clean,
    recorded_kept,
    recorded_waiting,
    recorded_failed,
    recorded_cancelled,
    /// The hook returned and the slot has not gone on: nothing is next.
    gap_idle,
    gap_after_failed,
    gap_after_cancelled,
    /// The hook chose a next work of one message, or of two joined, which has
    /// no worker yet. It would run, its bind would fail, or it was cancelled.
    next_one,
    next_two,
    next_one_failed,
    next_two_failed,
    next_one_cancelled,
    next_two_cancelled,
    /// The user's turn ended and the waiting message, or two, started a new
    /// slot that has bound and not attached its worker.
    starting_one,
    starting_two,
    /// Two works in a row, each ending with a message unread, the first one's
    /// dropped by a stop before the second began.
    two_works_unread,
    /// The first work fails with a message kept: its end is recorded and the
    /// host's hook has not run.
    recorded_kept_failed_first,
    /// The first work fails with a message waiting, and the hook has chosen it.
    gap_next_failed_first,
    /// The first work's worker attached, and its turn has not begun.
    attached_not_begun,
    /// The same for the work the host chose from a waiting message.
    next_attached_not_begun,

    /// A hosted run binds to the child agent's own worker, as the app's do;
    /// the cells that make a work fail or cancel before it attaches need it.
    fn hosted(self: Scenario) bool {
        return switch (self) {
            .running_unread,
            .returned_failed,
            .returned_cancelled,
            .recorded_failed,
            .recorded_cancelled,
            .gap_after_failed,
            .gap_after_cancelled,
            .next_one_failed,
            .next_two_failed,
            .next_one_cancelled,
            .next_two_cancelled,
            => true,
            else => false,
        };
    }

    /// The windows that also run with the slot let go inside a parent's stop or
    /// close, right after the owner stopped the work: its end runs, its worker
    /// attaches, or the work ends before it attaches, as the window is.
    fn holdsInStop(self: Scenario) bool {
        return switch (self) {
            .returned_kept, .starting_one, .next_one_failed => true,
            else => false,
        };
    }

    /// The paths of those cells. A cancelled hosted work ends at its bind and
    /// never attaches, so the window where the worker attaches runs on the plain
    /// path only, and the one where the work ends before it attaches on the
    /// hosted path only.
    fn inStopPaths(self: Scenario) []const bool {
        return switch (self) {
            .starting_one => &.{false},
            .next_one_failed => &.{true},
            else => &.{ false, true },
        };
    }

    /// Whether the first work's run waits for a release.
    fn holdsFirstWork(self: Scenario) bool {
        return switch (self) {
            .returned_clean, .recorded_clean, .gap_idle, .starting_one, .starting_two, .attached_not_begun => false,
            else => true,
        };
    }

    fn steerable(self: Scenario) bool {
        return switch (self) {
            .running_unread, .returned_kept, .recorded_kept, .two_works_unread, .recorded_kept_failed_first => true,
            else => false,
        };
    }

    /// The groups of messages that share one fate, and the call of the first.
    fn units(self: Scenario) []const AccountUnit {
        return switch (self) {
            .returned_clean, .recorded_clean, .gap_idle, .attached_not_begun => &.{unit_first},
            .running_unread, .returned_kept, .recorded_kept, .recorded_kept_failed_first => &.{ unit_first, unit_unread },
            .next_two, .next_two_failed, .next_two_cancelled, .starting_two => &.{ unit_first, unit_joined },
            .two_works_unread => &.{ unit_first, unit_unread, unit_later, unit_again },
            else => &.{ unit_first, unit_second },
        };
    }
};

/// Messages that share one fate: they ran in one turn, or one work carried them.
const AccountUnit = struct { tokens: []const []const u8, call: []const u8 };
const unit_first = AccountUnit{ .tokens = &.{"first"}, .call = "call-1" };
const unit_second = AccountUnit{ .tokens = &.{"second"}, .call = "call-2" };
const unit_joined = AccountUnit{ .tokens = &.{ "second", "third" }, .call = "call-2" };
const unit_unread = AccountUnit{ .tokens = &.{"also this"}, .call = "call-2" };
const unit_later = AccountUnit{ .tokens = &.{"later"}, .call = "call-4" };
const unit_again = AccountUnit{ .tokens = &.{"again"}, .call = "call-5" };

/// The first and the second hold of each kind a cell uses: after a work's turn
/// returned (`recorded` false) or after its end is recorded (true), and after
/// the host's end hook returned.
fn HeldRunTwice(comptime recorded: bool) type {
    return struct {
        var first = TestHold{};
        var second = TestHold{};
        var calls = std.atomic.Value(u32).init(0);

        fn at(_: []const u8, now_recorded: bool) void {
            if (now_recorded != recorded) return;
            switch (calls.fetchAdd(1, .seq_cst)) {
                0 => first.once(),
                1 => second.once(),
                else => {},
            }
        }

        fn arm() void {
            first.reset();
            second.reset();
            calls.store(0, .seq_cst);
            end_test_controls.test_hold_run = at;
        }

        fn release() void {
            first.release();
            second.release();
        }
    };
}

const RunHeld = HeldRunTwice(false);
const RecordedHeld = HeldRunTwice(true);

/// The hold at the top of the fixture's `run`: a work's worker has attached
/// and its turn has not begun. It holds the run with the index `armed_for`:
/// 0 is the first work, 1 the one the host chooses next.
const AttachedHold = struct {
    var first = TestHold{};
    var calls = std.atomic.Value(u32).init(0);
    var armed_for: u32 = 0;

    fn at() void {
        if (calls.fetchAdd(1, .seq_cst) == armed_for) first.once();
    }

    fn arm(run_index: u32) void {
        first.reset();
        calls.store(0, .seq_cst);
        armed_for = run_index;
        fixture_run_hook = at;
    }

    fn release() void {
        first.release();
    }
};

/// Test builds run it at the top of `MailboxFixture.run`, before the run looks at
/// its cancel; null unless a cell holds the attached work.
var fixture_run_hook: ?*const fn () void = null;

const PublishHeldTwice = struct {
    var first = TestHold{};
    var second = TestHold{};
    var calls = std.atomic.Value(u32).init(0);

    fn at(_: []const u8) void {
        switch (calls.fetchAdd(1, .seq_cst)) {
            0 => first.once(),
            1 => second.once(),
            else => {},
        }
    }

    fn arm() void {
        first.reset();
        second.reset();
        calls.store(0, .seq_cst);
        publish_test_controls.test_hold = at;
    }

    fn release() void {
        first.release();
        second.release();
    }
};

/// One cell's subagent: a parent log, a fixture that runs its children, and
/// the host, which point at each other, so it stays where `init` built it.
const AccountCell = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted_worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    scenario: Scenario,
    /// Whether a parent's stop or close lets the slot go inside it, right after
    /// the owner stopped the work (`end_test_controls.test_hold_stop`).
    in_stop: bool,
    child_id: []const u8 = "",
    user_work: ?[]u8 = null,
    /// What each stop's and close's answer said, in order.
    answers: std.ArrayList([]const u8) = .empty,

    fn init(self: *AccountCell, scenario: Scenario, hosted_path: bool, in_stop: bool) !void {
        const alloc = std.testing.allocator;
        const hosted = scenario.hosted() or hosted_path;
        self.* = .{
            .alloc = alloc,
            .arena_state = .init(alloc),
            .parent = undefined,
            .hosted_worker = .{},
            .fixture = .{
                .hold = scenario.holdsFirstWork(),
                .steerable = scenario.steerable(),
                // A cancelled turn of `running_unread` stays in its run until the
                // cell lets it go, so a second action meets a turn that is still
                // ending, with its worker attached and the message unread. Left to
                // return at once, it ended within a millisecond of the first
                // action, and whether the second one met the turn, a detached
                // worker or an ended work depended on the timing. Those orders
                // have cells of their own: `returned_kept`, `recorded_kept`, and
                // the same windows with the slot let go inside the stop.
                .linger = scenario == .running_unread,
                .hosted = if (hosted) &self.hosted_worker else null,
                .bind_honors_cancel = hosted,
                .fail_first = scenario == .recorded_kept_failed_first or scenario == .gap_next_failed_first,
            },
            .runtime = undefined,
            .scenario = scenario,
            .in_stop = in_stop,
        };
        errdefer self.arena_state.deinit();
        errdefer self.hosted_worker.deinit(alloc);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        errdefer self.fixture.deinit();
        self.armHolds();
        errdefer clearAccountHooks();
        // A message to a work that has not taken steering yet waits for its
        // turn, 5 ms at a time, for up to 10 s (`message_waits_start`), which
        // is about half a second a cell. The cells only need it to wait for
        // the next turn, so they shorten the limit.
        start_test_controls.test_wait_limit_ms = 2;
        self.runtime = if (hosted)
            try hostedMailboxRuntime(alloc, &self.fixture, &self.parent)
        else
            try mailboxRuntime(alloc, &self.fixture, &self.parent);
    }

    /// Undone in reverse: every hold is let go, the slot's thread ends with the
    /// runtime, and only then are the hooks cleared.
    fn deinit(self: *AccountCell) void {
        self.releaseHolds();
        self.runtime.deinit();
        clearAccountHooks();
        if (self.user_work) |id| self.alloc.free(id);
        self.answers.deinit(self.alloc);
        self.fixture.deinit();
        self.hosted_worker.deinit(self.alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn armHolds(self: *AccountCell) void {
        switch (self.scenario) {
            .running_unread => {},
            .returned_kept => if (self.in_stop) EndInStop.arm() else RunHeld.arm(),
            .returned_clean, .returned_failed => RunHeld.arm(),
            .returned_cancelled => {
                RunHeld.arm();
                PublishHeldTwice.arm();
            },
            .recorded_clean, .recorded_kept, .recorded_waiting, .recorded_failed, .two_works_unread => RecordedHeld.arm(),
            .recorded_cancelled => {
                RecordedHeld.arm();
                PublishHeldTwice.arm();
            },
            .gap_idle, .gap_after_failed, .gap_after_cancelled, .next_one, .next_two, .next_one_failed, .next_two_failed, .next_one_cancelled, .next_two_cancelled => PublishHeldTwice.arm(),
            // Armed once the first work has ended, so the hold meets the slot
            // the waiting message starts and not the first one.
            .starting_one, .starting_two => if (self.in_stop) {
                AttachedHold.arm(1);
                AttachInStop.count.reset();
                end_test_controls.test_hold_stop = AttachInStop.inStop;
            },
            .recorded_kept_failed_first => RecordedHeld.arm(),
            .gap_next_failed_first => PublishHeldTwice.arm(),
            .attached_not_begun => AttachedHold.arm(0),
            .next_attached_not_begun => AttachedHold.arm(1),
        }
        if (self.in_stop and self.scenario == .next_one_failed) {
            EndedInStop.count.reset();
            end_test_controls.test_hold_stop = EndedInStop.inStop;
        }
    }

    /// What the hook inside the stop did in this cell's window.
    fn stopCount(self: *AccountCell) *InStopCount {
        return switch (self.scenario) {
            .returned_kept => &EndInStop.count,
            .starting_one, .starting_two => &AttachInStop.count,
            .next_one_failed => &EndedInStop.count,
            else => unreachable,
        };
    }

    /// Whether the slot went on inside the stop, in time: no wait of the hook
    /// ran out, and the hook was entered exactly when a stop or close of the
    /// plan meets the open child.
    fn stopHeld(self: *AccountCell, plan: Plan) bool {
        const count = self.stopCount();
        if (count.timed_out.load(.seq_cst) != 0) return false;
        const entered = count.entered.load(.seq_cst);
        return if (plan.reachesStopHook()) entered > 0 else entered == 0;
    }

    fn releaseHolds(self: *AccountCell) void {
        // A lingering turn leaves only when released.
        self.fixture.release.set(io_mod.getIo());
        EndInStop.release();
        HeldRecorded.release();
        RunHeld.release();
        RecordedHeld.release();
        PublishHeldTwice.release();
        HeldStart.release();
        AttachedHold.release();
    }

    fn arena(self: *AccountCell) Allocator {
        return self.arena_state.allocator();
    }

    fn say(self: *AccountCell, text: []const u8, call: []const u8) ![]const u8 {
        return callTool(self.runtime, self.arena(), .{ .message = .{ .agent = "reviewer", .message = text } }, call, null);
    }

    /// A message the subagent has to hold: it is busy.
    fn sayWaiting(self: *AccountCell, text: []const u8, call: []const u8) !void {
        const answer = try self.say(text, call);
        try std.testing.expect(std.mem.find(u8, answer, "is busy") != null);
    }

    fn childId(self: *AccountCell) ![]const u8 {
        if (self.child_id.len == 0) self.child_id = try reviewerId(self.runtime, self.arena());
        return self.child_id;
    }

    /// The first work runs, and one message, or two, wait for it.
    fn firstWorkWithWaiting(self: *AccountCell, joined: bool) !void {
        _ = try self.say("first", "call-1");
        try waitForRuns(&self.fixture, 1);
        try self.sayWaiting("second", "call-2");
        if (joined) try self.sayWaiting("third", "call-3");
    }

    /// Brings the slot to its window.
    fn reach(self: *AccountCell) !void {
        const fixture = &self.fixture;
        switch (self.scenario) {
            .running_unread => {
                _ = try self.say("first", "call-1");
                try waitForRuns(fixture, 1);
                const joined = try self.say("also this", "call-2");
                try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
            },
            .returned_clean => {
                _ = try self.say("first", "call-1");
                try RunHeld.first.waitHeld();
            },
            .returned_kept => {
                try Leftovers.endFirstWorkUnread(self.runtime, fixture, self.arena());
                if (self.in_stop) try EndInStop.before.waitHeld() else try RunHeld.first.waitHeld();
            },
            .returned_failed => {
                try self.firstWorkWithWaiting(false);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try RunHeld.first.waitHeld();
                RunHeld.first.release();
                try RunHeld.second.waitHeld();
            },
            .returned_cancelled => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try RunHeld.first.waitHeld();
                RunHeld.first.release();
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
                PublishHeldTwice.first.release();
                try RunHeld.second.waitHeld();
            },
            .recorded_clean => {
                _ = try self.say("first", "call-1");
                try RecordedHeld.first.waitHeld();
            },
            .recorded_kept => {
                try Leftovers.endFirstWorkUnread(self.runtime, fixture, self.arena());
                try RecordedHeld.first.waitHeld();
            },
            .recorded_waiting => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
            },
            .recorded_failed => {
                try self.firstWorkWithWaiting(false);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
                RecordedHeld.first.release();
                try RecordedHeld.second.waitHeld();
            },
            .recorded_cancelled => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
                RecordedHeld.first.release();
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
                PublishHeldTwice.first.release();
                try RecordedHeld.second.waitHeld();
            },
            .gap_idle => {
                _ = try self.say("first", "call-1");
                try PublishHeldTwice.first.waitHeld();
            },
            .gap_after_failed => {
                try self.firstWorkWithWaiting(false);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                PublishHeldTwice.first.release();
                try PublishHeldTwice.second.waitHeld();
            },
            .gap_after_cancelled => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
                PublishHeldTwice.first.release();
                try PublishHeldTwice.second.waitHeld();
            },
            .next_one, .next_two => {
                try self.firstWorkWithWaiting(self.scenario == .next_two);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
            },
            .next_one_failed, .next_two_failed => {
                try self.firstWorkWithWaiting(self.scenario == .next_two_failed);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                // Armed now, so it holds the end of the work the host chose and
                // not the first one's.
                if (self.in_stop) HeldRecorded.arm();
            },
            .next_one_cancelled, .next_two_cancelled => {
                try self.firstWorkWithWaiting(self.scenario == .next_two_cancelled);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
            },
            .starting_one, .starting_two => {
                _ = try self.say("first", "call-1");
                try waitUntilQuiet(self.runtime);
                const child_id = try self.childId();
                const work_id = self.runtime.beginUserWork(self.alloc, child_id, null, null).?;
                self.user_work = work_id;
                try self.sayWaiting("second", "call-2");
                if (self.scenario == .starting_two) try self.sayWaiting("third", "call-3");
                HeldStart.arm();
                self.runtime.endUserWork(child_id, work_id, .completed, "");
                try HeldStart.waitHeld();
            },
            .two_works_unread => {
                _ = try self.say("first", "call-1");
                try waitForRuns(fixture, 1);
                const joined = try self.say("also this", "call-2");
                try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
                // The first work's end is recorded with a message kept: a stop
                // drops it before the hook runs, and the next message starts
                // the second work, which a message joins and which ends with
                // that one unread.
                try self.answers.append(self.alloc, try callTool(self.runtime, self.arena(), .{ .stop = .{ .agent = "reviewer" } }, "call-3", null));
                try self.sayWaiting("later", "call-4");
                fixture.release.reset();
                RecordedHeld.first.release();
                try waitForRuns(fixture, 2);
                const again = try self.say("again", "call-5");
                try std.testing.expect(std.mem.find(u8, again, "Sent into the subagent's running turn") != null);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.second.waitHeld();
            },
            .recorded_kept_failed_first => {
                try Leftovers.endFirstWorkUnread(self.runtime, fixture, self.arena());
                try RecordedHeld.first.waitHeld();
            },
            .gap_next_failed_first => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
            },
            .attached_not_begun => {
                _ = try self.say("first", "call-1");
                try AttachedHold.first.waitHeld();
            },
            .next_attached_not_begun => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try AttachedHold.first.waitHeld();
            },
        }
    }

    fn act(self: *AccountCell, actor: Actor, step: usize) !void {
        const child_id = try self.childId();
        const call = try self.arena().print("call-act-{d}", .{step});
        switch (actor) {
            .parent_stop => try self.answers.append(self.alloc, try callTool(self.runtime, self.arena(), .{ .stop = .{ .agent = "reviewer" } }, call, null)),
            .parent_close => try self.answers.append(self.alloc, try callTool(self.runtime, self.arena(), .{ .close = .{ .agent = "reviewer" } }, call, null)),
            .user_close => {
                _ = try self.runtime.closeChild(child_id, .user);
            },
            .user_stop => {
                // The app's Esc drops the turn's queued messages and passes how
                // many were the parent's, then ends the turn on the child's own
                // worker (`AppAgentsRuntime.noteUserStop`).
                if (self.scenario == .running_unread) {
                    const drop = self.hosted_worker.dropAgentMessages(self.alloc);
                    self.runtime.userStopped(child_id, drop.from_parent);
                    try self.runtime.managed.cancel(child_id);
                } else {
                    self.runtime.userStopped(child_id, 0);
                }
            },
        }
    }

    /// Lets everything go and waits until the slot has ended its last work.
    fn finish(self: *AccountCell) !void {
        self.releaseHolds();
        try waitForSlotEnd(self.runtime, try self.childId());
        try waitUntilQuiet(self.runtime);
    }

    /// What each message of the cell came to, from what ran and what main read.
    fn tally(self: *AccountCell) AccountLedger {
        var ledger = AccountLedger{};
        const fixture = &self.fixture;
        fixture.mutex.lockUncancelable(io_mod.getIo());
        defer fixture.mutex.unlock(io_mod.getIo());
        for (self.scenario.units()) |unit| {
            const began = for (fixture.began_contents.items) |content| {
                const hit = for (unit.tokens) |token| {
                    if (std.mem.find(u8, content, token) != null) break true;
                } else false;
                if (hit) break true;
            } else false;
            if (began) {
                ledger.ran += unit.tokens.len;
                continue;
            }
            ledger.never_began += unit.tokens.len;
            for (fixture.reports.items) |line| {
                const fields = accountReportFields(line);
                if (!std.mem.eql(u8, fields.call, unit.call)) continue;
                const dropped = accountReportDropped(line);
                if (std.mem.eql(u8, fields.outcome, "failed")) {
                    ledger.by_report += unit.tokens.len;
                    if (dropped > 0) ledger.count_beside_failed_report = true;
                    break;
                }
                // A cancelled work's report says so; with a count of its own it
                // is the count that accounts for the messages, once.
                if (std.mem.eql(u8, fields.outcome, "cancelled") and dropped == 0) {
                    ledger.by_report += unit.tokens.len;
                    break;
                }
            }
        }
        for (self.answers.items) |answer| ledger.counted += accountAnswerDropped(answer);
        for (fixture.reports.items) |line| ledger.counted += accountReportDropped(line);
        // A note the host still holds at the cell's end never reached the owner,
        // so it accounts for nothing; the printout names it.
        return ledger;
    }

    fn print(self: *AccountCell, name: []const u8, ledger: AccountLedger, verdict: AccountVerdict) void {
        std.debug.print("\nTABLE {s}: {s}. Messages whose turn never began {d}; accounted by their own work's failed or cancelled report {d}; counted dropped {d}.\n", .{ name, @tagName(verdict), ledger.never_began, ledger.by_report, ledger.counted });
        for (self.answers.items, 0..) |answer, i| std.debug.print("TABLE   answer[{d}]: {s}\n", .{ i, answer });
        self.fixture.mutex.lockUncancelable(io_mod.getIo());
        defer self.fixture.mutex.unlock(io_mod.getIo());
        for (self.fixture.reports.items, 0..) |line, i| std.debug.print("TABLE   report[{d}]: {s}\n", .{ i, line });
        for (self.fixture.began_contents.items) |content| std.debug.print("TABLE   turn began on: {s}\n", .{content});
        for (self.runtime.user_dropped.items) |drop| std.debug.print("TABLE   user note still held: count={d}\n", .{drop.count});
    }
};

fn clearAccountHooks() void {
    fixture_run_hook = null;
    start_test_controls.test_wait_limit_ms = null;
    end_test_controls.test_hold_run = null;
    end_test_controls.test_hold_stop = null;
    publish_test_controls.test_hold = null;
    start_test_controls.test_hold = null;
}

const AccountLedger = struct {
    ran: usize = 0,
    never_began: usize = 0,
    by_report: usize = 0,
    counted: usize = 0,
    count_beside_failed_report: bool = false,
};

const AccountVerdict = enum {
    ok,
    /// R2: a message whose turn never began has no account.
    silent,
    /// R1 or R3: more accounts than messages that never ran.
    over_counted,
    /// R3: a count beside the report of a work that failed.
    count_beside_failed_report,
};

fn accountVerdict(ledger: AccountLedger) AccountVerdict {
    if (ledger.count_beside_failed_report) return .count_beside_failed_report;
    const accounted = ledger.by_report + ledger.counted;
    if (accounted > ledger.never_began) return .over_counted;
    if (accounted < ledger.never_began) return .silent;
    return .ok;
}

const AccountReportFields = struct { call: []const u8, outcome: []const u8 };

/// A fixture report is "agent call_id work_id outcome output[ dropped=N]".
fn accountReportFields(line: []const u8) AccountReportFields {
    var parts = std.mem.splitScalar(u8, line, ' ');
    _ = parts.next();
    const call = parts.next() orelse "";
    _ = parts.next();
    const outcome = parts.next() orelse "";
    return .{ .call = call, .outcome = outcome };
}

fn accountReportDropped(line: []const u8) usize {
    const marker = " dropped=";
    const at = std.mem.findLast(u8, line, marker) orelse return 0;
    return std.fmt.parseInt(usize, line[at + marker.len ..], 10) catch 0;
}

/// How many messages a stop's or close's answer says it dropped.
fn accountAnswerDropped(answer: []const u8) usize {
    if (std.mem.find(u8, answer, "message waiting for it was dropped") != null) return 1;
    const tail = " messages waiting for it were dropped";
    const at = std.mem.find(u8, answer, tail) orelse return 0;
    var start = at;
    while (start > 0 and std.ascii.isDigit(answer[start - 1])) start -= 1;
    return std.fmt.parseInt(usize, answer[start..at], 10) catch 0;
}

fn accountCellName(buf: []u8, scenario: Scenario, hosted_path: bool, in_stop: bool, plan: Plan) []const u8 {
    return std.mem.print(buf, "{s}{s}{s} / {s}{s}{s}", .{
        @tagName(scenario),
        if (hosted_path and !scenario.hosted()) " (hosted)" else "",
        if (in_stop) " (the slot let go inside the stop)" else "",
        @tagName(plan.first),
        if (plan.second != null) " then " else "",
        if (plan.second) |second| @tagName(second) else "",
    }) catch "?";
}

/// Runs one cell. False when it breaks a rule, after printing what main reads.
fn runAccountCell(scenario: Scenario, hosted_path: bool, in_stop: bool, plan: Plan) !bool {
    var cell: AccountCell = undefined;
    try cell.init(scenario, hosted_path, in_stop);
    defer cell.deinit();
    try cell.reach();
    try cell.act(plan.first, 1);
    if (plan.second) |second| try cell.act(second, 2);
    try cell.finish();
    // A lingering turn that was never released waited out its 10 s and failed.
    // Every other cell of the window would wait as long, so the table stops
    // there, as it does for a cell it cannot drive.
    if (cell.fixture.linger_timed_out.load(.seq_cst)) return error.LingerNotReleasedWithin10s;
    const ledger = cell.tally();
    const verdict = accountVerdict(ledger);
    var buf: [160]u8 = undefined;
    const name = accountCellName(&buf, scenario, hosted_path, in_stop, plan);
    // A stop that read on before the slot went on proves nothing about the
    // order the cell is there for, whatever the verdict says.
    const slot_went_on = !in_stop or cell.stopHeld(plan);
    if (!slot_went_on) {
        const count = cell.stopCount();
        std.debug.print("\nTABLE {s}: the slot did not go on inside the stop: the hook went on {d} times and {d} of its waits ran out\n", .{ name, count.entered.load(.seq_cst), count.timed_out.load(.seq_cst) });
    }
    if (verdict != .ok) cell.print(name, ledger, verdict);
    return verdict == .ok and slot_went_on;
}

test "every message main sends has one account in every window of a subagent's slot, for each stop and close" {
    var broken: usize = 0;
    var cells: usize = 0;
    for (std.enums.values(Scenario)) |scenario| {
        // A window runs on the plain path, where the fixture's run saves a
        // reply, and on the hosted path, where the child's agent runs the turn
        // as the app's children do; a window that needs the hosted path only
        // runs there.
        // Some windows run again with the slot let go inside the parent's stop or
        // close, right after the owner stopped the work, for the plans that have
        // one: the owner's count and the flag it sets are one step, so the slot's
        // end or begin runs before it or after it, and never between.
        for ([_]bool{ false, true }) |in_stop| {
            if (in_stop and !scenario.holdsInStop()) continue;
            const paths: []const bool = if (in_stop) scenario.inStopPaths() else if (scenario.hosted()) &.{true} else &.{ false, true };
            for (paths) |hosted_path| {
                for (table_plans) |plan| {
                    if (in_stop and !plan.hasParent()) continue;
                    cells += 1;
                    const held = runAccountCell(scenario, hosted_path, in_stop, plan) catch |err| {
                        var buf: [160]u8 = undefined;
                        std.debug.print("\nTABLE {s}: the cell could not be driven ({s}); the rest of its window is skipped\n", .{ accountCellName(&buf, scenario, hosted_path, in_stop, plan), @errorName(err) });
                        broken += 1;
                        break;
                    };
                    if (!held) broken += 1;
                }
            }
        }
    }
    if (broken > 0) std.debug.print("\nTABLE {d} of {d} cells break the rule or could not be driven\n", .{ broken, cells });
    try std.testing.expectEqual(@as(usize, 0), broken);
}

/// The worker route of a subagent waiting on an approval. It records the
/// answer it accepts, as the child's worker would deliver it.
const ApprovalWorker = struct {
    decision: ?types.ToolPermissionDecision = null,
    feedback_buf: [256]u8 = undefined,
    feedback_len: usize = 0,
    released: usize = 0,

    fn route(self: *ApprovalWorker) approval_registry.WorkerRoute {
        return .{
            .context = self,
            .submit_fn = submit,
            .cancel_fn = cancel,
            .pin_fn = pin,
            .release_fn = release,
        };
    }

    fn submit(
        raw: *anyopaque,
        _: u64,
        response: permission_request.OwnedPermissionResponse,
        _: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        const self: *ApprovalWorker = @ptrCast(@alignCast(raw));
        var owned = response;
        defer owned.deinit();
        self.decision = owned.decision;
        self.feedback_len = 0;
        if (owned.feedback) |feedback| {
            const length = @min(feedback.len, self.feedback_buf.len);
            @memcpy(self.feedback_buf[0..length], feedback[0..length]);
            self.feedback_len = length;
        }
        return .accepted;
    }

    fn cancel(_: *anyopaque) void {}

    fn pin(_: *anyopaque) bool {
        return true;
    }

    fn release(raw: *anyopaque) void {
        const self: *ApprovalWorker = @ptrCast(@alignCast(raw));
        self.released += 1;
    }

    fn feedbackText(self: *const ApprovalWorker) []const u8 {
        return self.feedback_buf[0..self.feedback_len];
    }
};

/// A host whose store holds an open, idle subagent named reviewer, so an
/// approval can be registered against it as its turn would.
const ApprovalFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    mailbox: MailboxFixture,
    worker: ApprovalWorker,
    runtime: *Runtime,

    fn init(self: *ApprovalFixture) !void {
        const alloc = std.testing.allocator;
        self.mailbox = .{};
        self.worker = .{};
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        var registry = try child_state.Registry.init(alloc, self.parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child-1", "reviewer", "", .{ .id = @constCast("work-1"), .message = @constCast("old task"), .created_at_ms = 1 });
        try registry.finish(alloc, "child-1", "work-1", .completed, null);
        try self.parent.stateStore().save(alloc, registry);
        self.runtime = try mailboxRuntime(alloc, &self.mailbox, &self.parent);
    }

    fn deinit(self: *ApprovalFixture) void {
        self.runtime.deinit();
        self.mailbox.deinit();
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *ApprovalFixture) Allocator {
        return self.arena_state.allocator();
    }

    /// Registers the request reviewer waits on, as its turn does when a tool
    /// call needs approval.
    fn register(self: *ApprovalFixture, label: []const u8) !void {
        try self.runtime.approvals.registerTool(
            "approval-1",
            "child-1",
            self.runtime.root_id,
            "work-1",
            .{ .id = 7, .label = label },
            .{ .id = "call-1", .name = "write_file", .arguments_json = "{\"path\":\"parent-approved.txt\"}" },
            &.{},
            self.worker.route(),
            7,
        );
    }
};

test "approve allows the request a subagent waits on, once" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    var check = FakeApprovalCheck{ .expected_name = "write_file", .expected_arguments = "{\"path\":\"parent-approved.txt\"}" };

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try expectAnswerHas(result.body, "Allowed reviewer's request: run touch marker.");
    try std.testing.expect(check.saw_call);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .once), t.worker.decision);
    try std.testing.expectEqualStrings("", t.worker.feedbackText());
    try std.testing.expectEqual(@as(usize, 1), t.worker.released);

    // The answer was the one request it had; a second call finds none.
    const again = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try expectAnswerHas(again.body, "reviewer has no approval request waiting.");
}

test "deny refuses the request a subagent waits on and passes its reason" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .deny, "not now", null);
    try expectAnswerHas(result.body, "Refused reviewer's request: run touch marker.");
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try std.testing.expectEqualStrings("not now", t.worker.feedbackText());
    try std.testing.expectEqual(@as(usize, 1), t.worker.released);
}

test "a subagent with nothing waiting is told so, and an unknown one is refused" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, null);
    try expectAnswerHas(result.body, "reviewer has no approval request waiting.");
    try std.testing.expect(t.worker.decision == null);

    const unknown = try t.runtime.answerApproval(t.arena(), "ghost", .once, null, null);
    try std.testing.expect(!unknown.success);
    try std.testing.expect(std.mem.find(u8, unknown.body, "child_unavailable") != null);
}

test "approve runs the parent's own check, and its allow lets the request run" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    var check = FakeApprovalCheck{ .expected_name = "write_file", .expected_arguments = "{\"path\":\"parent-approved.txt\"}" };

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try expectAnswerHas(result.body, "Allowed reviewer's request: run touch marker.");
    // The check saw the exact call the subagent registered, not the label.
    try std.testing.expect(check.saw_call);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .once), t.worker.decision);
    try std.testing.expectEqualStrings("", t.worker.feedbackText());
}

test "approve passes the person's note on the parent's check to the subagent with the allow" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    var check = FakeApprovalCheck{
        .expected_name = "write_file",
        .expected_arguments = "{\"path\":\"parent-approved.txt\"}",
        .note = "write it under the scratch folder",
    };

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try expectAnswerHas(result.body, "Allowed reviewer's request: run touch marker.");
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .once), t.worker.decision);
    try std.testing.expectEqualStrings("write it under the scratch folder", t.worker.feedbackText());
}

test "approve refuses the request when the parent's own check refuses it" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    var check = FakeApprovalCheck{
        .expected_name = "write_file",
        .expected_arguments = "{\"path\":\"parent-approved.txt\"}",
        .verdict = "the safety review held it",
    };

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try std.testing.expect(check.saw_call);
    try expectAnswerHas(result.body, "Your permissions did not allow it");
    try expectAnswerHas(result.body, "the safety review held it");
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try std.testing.expectEqualStrings("the safety review held it", t.worker.feedbackText());
}

test "approve with no way to check refuses the request" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, null);
    try expectAnswerHas(result.body, "fx cannot check it against your permissions here");
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try expectAnswerHas(t.worker.feedbackText(), "could not check this request against your parent's permissions");
}

test "a failing check refuses the request" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    var check = FakeApprovalCheck{
        .expected_name = "write_file",
        .expected_arguments = "{\"path\":\"parent-approved.txt\"}",
        .fail = true,
    };

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try std.testing.expect(check.saw_call);
    try expectAnswerHas(result.body, "fx cannot check it against your permissions here");
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try expectAnswerHas(t.worker.feedbackText(), "could not check this request against your parent's permissions");
}

/// A stand-in for main's own permission check: it records whether it was
/// given the registered call, then allows, refuses with a reason, or fails.
const FakeApprovalCheck = struct {
    expected_name: []const u8,
    expected_arguments: []const u8,
    verdict: ?[]const u8 = null,
    /// The person's note on an allow.
    note: ?[]const u8 = null,
    fail: bool = false,
    saw_call: bool = false,

    fn check(raw: *anyopaque, _: Allocator, call: types.ToolCall) anyerror!ApprovalVerdict {
        const self: *FakeApprovalCheck = @ptrCast(@alignCast(raw));
        self.saw_call = std.mem.eql(u8, call.name, self.expected_name) and
            std.mem.eql(u8, call.arguments_json, self.expected_arguments);
        if (self.fail) return error.ReviewUnavailable;
        if (self.verdict) |why| return .{ .deny = why };
        return .{ .allow = self.note };
    }

    fn hook(self: *FakeApprovalCheck) ApprovalCheck {
        return .{ .context = self, .check_fn = check };
    }
};

test "a note tells the parent that a subagent waits on its approval" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    const Capture = struct {
        posts: usize = 0,
        text: ?[]u8 = null,

        fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (delivery) {
                .report => return,
                .message => |message| {
                    self.posts += 1;
                    if (self.text) |old| std.testing.allocator.free(old);
                    self.text = try std.testing.allocator.dupe(u8, message.text);
                },
            }
        }

        fn deinit(self: *@This()) void {
            if (self.text) |text| std.testing.allocator.free(text);
        }
    };
    var capture: Capture = .{};
    defer capture.deinit();
    t.runtime.report_sink = .{ .context = &capture, .post_fn = Capture.post };

    // A child this host does not have posts nothing.
    try std.testing.expect(!t.runtime.noteChildApproval("no-such-child", "ghost", "run touch marker"));
    try std.testing.expectEqual(@as(usize, 0), capture.posts);

    try std.testing.expect(t.runtime.noteChildApproval("child-1", "reviewer", "run touch marker"));
    try std.testing.expectEqual(@as(usize, 1), capture.posts);
    try expectAnswerHas(capture.text.?, "I wait for your approval to run: run touch marker");
    try expectAnswerHas(capture.text.?, "agent \"reviewer\"");
}

test "a note with no parent to post to reports false" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    t.runtime.report_sink = null;

    // The observer refuses the request at once on false, so this must not be
    // mistaken for a note nobody had to receive.
    try std.testing.expect(!t.runtime.noteChildApproval("child-1", "reviewer", "run touch marker"));
}

test "subagent wait returns at once when every working child waits on the parent's noted approval" {
    const alloc = std.testing.allocator;
    const Runner = struct {
        fn run(rt: *Runtime, arena: Allocator, w: *worker_runtime.WorkerRuntime, out: *?[]const u8, done: *std.Io.Event) void {
            out.* = callTool(rt, arena, .wait, "call-wait", w) catch null;
            done.set(io_mod.getIo());
        }
    };

    // Case 1: noted approval already present -> wait returns immediately instead of hanging.
    {
        var t: ApprovalFixture = undefined;
        try t.init();
        defer t.deinit();
        try t.register("run touch marker");
        t.runtime.approvals.markNoted("approval-1");
        try t.runtime.busy.append(alloc, try alloc.dupe(u8, "child-1"));
        var children = try t.runtime.managed.state_store.load(t.arena());
        children.findById("child-1").?.phase = .awaiting_approval;
        try t.runtime.managed.state_store.save(t.arena(), children);

        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        var out: ?[]const u8 = null;
        var done: std.Io.Event = .unset;
        var thread = try TestThread.start(.with(&worker, worker_runtime.WorkerRuntime.requestStop), Runner.run, .{ t.runtime, t.arena(), &worker, &out, &done });
        defer thread.end();
        done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(500) } }) catch return error.WaitHungOnApproval;
        try expectHas(out orelse return error.TestUnexpectedResult, "Every working subagent is waiting for your approval");
    }

    // Case 2: registered but not yet noted -> returns once markNoted runs.
    {
        var t: ApprovalFixture = undefined;
        try t.init();
        defer t.deinit();
        try t.register("run touch marker");
        try t.runtime.busy.append(alloc, try alloc.dupe(u8, "child-1"));
        var children = try t.runtime.managed.state_store.load(t.arena());
        children.findById("child-1").?.phase = .awaiting_approval;
        try t.runtime.managed.state_store.save(t.arena(), children);

        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        var out: ?[]const u8 = null;
        var done: std.Io.Event = .unset;
        var thread = try TestThread.start(.with(&worker, worker_runtime.WorkerRuntime.requestStop), Runner.run, .{ t.runtime, t.arena(), &worker, &out, &done });
        defer thread.end();
        t.runtime.approvals.markNoted("approval-1");
        done.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.WaitHungOnApproval;
        try expectHas(out orelse return error.TestUnexpectedResult, "Every working subagent is waiting for your approval");
    }

    // Case 3: a second busy child is still running -> wait stays blocked until nudged.
    {
        var t: ApprovalFixture = undefined;
        try t.init();
        defer t.deinit();
        try t.register("run touch marker");
        t.runtime.approvals.markNoted("approval-1");
        try t.runtime.busy.append(alloc, try alloc.dupe(u8, "child-1"));
        try t.runtime.busy.append(alloc, try alloc.dupe(u8, "child-2"));
        var children = try t.runtime.managed.state_store.load(t.arena());
        children.findById("child-1").?.phase = .awaiting_approval;
        try t.runtime.managed.state_store.save(t.arena(), children);

        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        var out: ?[]const u8 = null;
        var done: std.Io.Event = .unset;
        var thread = try TestThread.start(.with(&worker, worker_runtime.WorkerRuntime.requestStop), Runner.run, .{ t.runtime, t.arena(), &worker, &out, &done });
        defer thread.end();
        try std.testing.expectError(error.Timeout, done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(40) } }));
        t.runtime.nudgeWaiter();
        done.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
        try std.testing.expect(std.mem.find(u8, out orelse "", "Every working subagent is waiting for your approval") == null);
    }

    // Case 4: mail is still on the way -> wait does not report approvals_waiting prematurely.
    {
        var t: ApprovalFixture = undefined;
        try t.init();
        defer t.deinit();
        const Waiting = struct {
            pending: std.atomic.Value(bool) = .init(true),
            fn post(_: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {}
            fn mailWaiting(raw: ?*anyopaque, _: *Runtime) bool {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                return self.pending.load(.seq_cst);
            }
        };
        var waiting: Waiting = .{};
        t.runtime.report_sink = .{ .context = &waiting, .post_fn = Waiting.post, .mail_waiting_fn = Waiting.mailWaiting };
        try t.register("run touch marker");
        t.runtime.approvals.markNoted("approval-1");
        try t.runtime.busy.append(alloc, try alloc.dupe(u8, "child-1"));
        var children = try t.runtime.managed.state_store.load(t.arena());
        children.findById("child-1").?.phase = .awaiting_approval;
        try t.runtime.managed.state_store.save(t.arena(), children);

        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        var out: ?[]const u8 = null;
        var done: std.Io.Event = .unset;
        var thread = try TestThread.start(.with(&worker, worker_runtime.WorkerRuntime.requestStop), Runner.run, .{ t.runtime, t.arena(), &worker, &out, &done });
        defer thread.end();
        try std.testing.expectError(error.Timeout, done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(40) } }));
        waiting.pending.store(false, .seq_cst);
        done.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
        try expectHas(out orelse return error.TestUnexpectedResult, "Every working subagent is waiting for your approval");
    }
}

test "the waiting loop answers the fallback after a request is marked noted" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    const alloc = std.testing.allocator;
    try t.register("run touch marker");
    // The child waits on the approval, and the host sees it working.
    try t.runtime.busy.append(alloc, try alloc.dupe(u8, "child-1"));
    var children = try t.runtime.managed.state_store.load(t.arena());
    const child = children.findById("child-1") orelse return error.TestUnexpectedResult;
    child.phase = .awaiting_approval;
    try t.runtime.managed.state_store.save(t.arena(), children);
    // A registered request whose note has not gone out is not the fallback's.
    try std.testing.expect(!t.runtime.approvals.allPendingNoted(t.runtime.root_id));

    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var result: ?Runtime.TreeWake = null;
    var done: std.Io.Event = .unset;
    const Runner = struct {
        fn run(rt: *Runtime, w: *worker_runtime.WorkerRuntime, c: *std.atomic.Value(bool), out: *?Runtime.TreeWake, event: *std.Io.Event) void {
            out.* = rt.awaitMailOrQuiet(w, c);
            event.set(io_mod.getIo());
        }

        fn stop(c: *std.atomic.Value(bool)) void {
            c.store(true, .seq_cst);
        }
    };
    var thread = try TestThread.start(.with(&cancel, Runner.stop), Runner.run, .{ t.runtime, &worker, &cancel, &result, &done });
    defer thread.end();
    // The note is marked while the loop waits. Its `cancel_poll` re-check is
    // the wake (`awaitMailOrQuiet`), so no nudge is needed.
    t.runtime.approvals.markNoted("approval-1");
    done.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
    try std.testing.expectEqual(@as(?Runtime.TreeWake, .approvals_unanswered), result);
}

/// Holds a parent's stop inside its admission section, so a test can prove the
/// approval note never waits for that mutex.
const AdmissionHold = struct {
    var held: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn inStop(_: []const u8) void {
        held.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }

    fn arm() void {
        held = .unset;
        go = .unset;
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        go.set(io_mod.getIo());
    }

    fn waitHeld() !void {
        held.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
    }
};

test "an approval note posts while a stop holds admission, and never waits for it" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    const Notes = struct {
        posts: usize = 0,

        fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (delivery) {
                .report => return,
                .message => self.posts += 1,
            }
        }
    };
    var notes: Notes = .{};
    t.runtime.report_sink = .{ .context = &notes, .post_fn = Notes.post };

    AdmissionHold.arm();
    defer AdmissionHold.clear();
    // The stop takes `admission_mutex` and keeps it until `release`.
    const Stop = struct {
        fn run(rt: *Runtime, arena: Allocator, done: *std.Io.Event) void {
            // The stop's own answer is not what this test reads: it holds
            // admission while the note is posted.
            _ = rt.stopChild(arena, "reviewer") catch {};
            done.set(io_mod.getIo());
        }
    };
    var stop_done: std.Io.Event = .unset;
    var stop_thread = try TestThread.start(.call(AdmissionHold.release), Stop.run, .{ t.runtime, t.arena(), &stop_done });
    defer stop_thread.end();
    AdmissionHold.waitHeld() catch return error.TestUnexpectedResult;

    // The note runs on its own thread, as it does inside a child's observation,
    // which holds that child's worker mutex.
    const Note = struct {
        fn run(rt: *Runtime, out: *?bool, done: *std.Io.Event) void {
            out.* = rt.noteChildApproval("child-1", "reviewer", "run touch marker");
            done.set(io_mod.getIo());
        }
    };
    var noted: ?bool = null;
    var note_done: std.Io.Event = .unset;
    var note_thread = try TestThread.start(.call(AdmissionHold.release), Note.run, .{ t.runtime, &noted, &note_done });
    defer note_thread.end();
    // A note that waits for the stop's admission mutex fails here: the stop
    // would then wait for the worker the note runs under.
    note_done.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.TestUnexpectedResult;
    AdmissionHold.release();
    stop_thread.join();
    note_thread.join();
    try std.testing.expectEqual(true, noted.?);
    try std.testing.expectEqual(@as(usize, 1), notes.posts);
}

test "an answer whose request ends during the check says it is no longer waiting" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    // The request ends while main's check runs, as a stop of that child ends it.
    const Check = struct {
        approvals: *approval_registry.Registry,

        fn check(raw: *anyopaque, _: Allocator, _: types.ToolCall) anyerror!ApprovalVerdict {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.approvals.withdraw("approval-1");
            return .{ .allow = null };
        }

        fn hook(self: *@This()) ApprovalCheck {
            return .{ .context = self, .check_fn = check };
        }
    };
    var check = Check{ .approvals = &t.runtime.approvals };

    const result = try t.runtime.answerApproval(t.arena(), "reviewer", .once, null, check.hook());
    try expectAnswerHas(result.body, "reviewer's request: run touch marker is no longer waiting.");
    // Nothing reached the worker: the request had already ended.
    try std.testing.expect(t.worker.decision == null);
}

test "a stop refuses the child's waiting request once, with the reason" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");

    const stopped = try t.runtime.stopChild(t.arena(), "reviewer");
    // The fixture's work already ended, so the stop answers that it was not
    // working; the refusal is what this test reads.
    try expectAnswerHas(stopped.body, "reviewer");
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try expectAnswerHas(t.worker.feedbackText(), "Your parent stopped you before answering this request");
    try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-1")) == null);

    // A second stop finds nothing to refuse.
    t.worker = .{};
    _ = try t.runtime.stopChild(t.arena(), "reviewer");
    try std.testing.expect(t.worker.decision == null);
    try std.testing.expectEqualStrings("", t.worker.feedbackText());
}

test "a close refuses the child's waiting request with the reason of who closed it" {
    for ([_]Runtime.CloseBy{ .parent, .user }) |by| {
        var t: ApprovalFixture = undefined;
        try t.init();
        defer t.deinit();
        try t.register("run touch marker");

        // The close's own result is not what this test reads: the refusal comes first.
        _ = t.runtime.closeChild("child-1", by) catch |err| switch (err) {
            error.CloseNotSaved => null,
            else => return err,
        };
        try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
        if (by == .user) {
            try expectAnswerHas(t.worker.feedbackText(), "The person closed you before this request was answered");
        } else {
            try expectAnswerHas(t.worker.feedbackText(), "Your parent closed you before answering this request");
        }
        try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-1")) == null);
    }
}

test "a stop or close with nothing waiting refuses nothing" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();

    _ = try t.runtime.stopChild(t.arena(), "reviewer");
    try std.testing.expect(t.worker.decision == null);
    // The close's own result is not what this test reads.
    _ = try t.runtime.closeChild("child-1", .parent);
    try std.testing.expect(t.worker.decision == null);
}

/// Reads, inside a parent's stop or close once the owner cancelled the child's
/// turn, whether the child's approval request still waits there.
const CancelFirstProbe = struct {
    var runtime: ?*Runtime = null;
    var waiting_in_stop: ?bool = null;

    fn inStop(child_id: []const u8) void {
        const rt = runtime orelse return;
        // A registry that cannot be read leaves `waiting_in_stop` null, which
        // fails the test.
        var pending = rt.approvals.firstPendingForChild(std.testing.allocator, child_id) catch return;
        waiting_in_stop = pending != null;
        if (pending) |*value| value.deinit(std.testing.allocator);
    }

    fn arm(rt: *Runtime) void {
        runtime = rt;
        waiting_in_stop = null;
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_stop = null;
        runtime = null;
    }
};

/// A plain child, as fx ask and ACP run one, waits on its parent's approval,
/// and the parent's `end` ends it. The request must still wait once the turn
/// is cancelled, and be answered only after, so the child wakes to a cancelled
/// turn and its call is saved as cancelled, never as refused
/// (`tests/tla/subagent/ParentApproval.tla` StopSavesCancelled).
fn expectCancelBeforeRefusal(end: enum { stop, close }) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .asks = .parent_approval };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "ask" } }, "call-1", null);
    const child_id = try reviewerId(runtime, arena);
    const deadline = test_wait_limit.toDeadline(io_mod.getIo());
    while (true) {
        const seen = runtime.approvals.pendingRevision();
        if (try runtime.approvals.firstPendingForChild(arena, child_id) != null) break;
        runtime.approvals.waitForPendingChange(seen, deadline) catch
            return waitRanOut(error.ApprovalNeverPending, "the child asked its parent to approve its call");
    }

    CancelFirstProbe.arm(runtime);
    defer CancelFirstProbe.clear();
    switch (end) {
        .stop => try expectHas(try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "call-2", null), "Stopped reviewer: its turn ended"),
        .close => try expectHas(try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-2", null), "Closed reviewer"),
    }
    try std.testing.expectEqual(@as(?bool, true), CancelFirstProbe.waiting_in_stop);
    try std.testing.expect(testing_event.setInTime(&fixture.approval_answered));
    try std.testing.expect(fixture.approval_answered_cancelled.load(.seq_cst));
    try std.testing.expect((try runtime.approvals.firstPendingForChild(arena, child_id)) == null);
    try waitUntilQuiet(runtime);
}

test "a stop cancels the child's turn before it refuses the request the child waits on" {
    try expectCancelBeforeRefusal(.stop);
}

test "a close cancels the child's turn before it refuses the request the child waits on" {
    try expectCancelBeforeRefusal(.close);
}

test "an unanswered approval the person allows with a note while the prompt is cancelled carries the cancel, not the note" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();
    try t.register("run touch marker");
    t.runtime.approvals.markNoted("approval-1");

    // The person allows it with a note, and the prompt is cancelled as the answer comes back.
    const Check = struct {
        cancel: *std.atomic.Value(bool),

        fn ask(raw: *anyopaque, _: Allocator, _: []const u8, _: types.ToolCall) anyerror!ApprovalVerdict {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.cancel.store(true, .seq_cst);
            return .{ .allow = "only touch the marker file" };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var check = Check{ .cancel = &cancel };
    const resolved = t.runtime.askUnansweredApprovals(&cancel, .{ .context = &check, .check_fn = Check.ask });
    try std.testing.expectEqual(@as(usize, 1), resolved);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try std.testing.expectEqualStrings(unanswered_cancelled_approval_feedback, t.worker.feedbackText());
}

test "askUnansweredApprovals resolves each noted approval through the check and logs it" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();

    // Add a second open child ("planner") and an unnoted request on a third ("ghost")
    // so we verify only noted requests are asked, and in order.
    var registry = try t.runtime.managed.state_store.load(t.arena());
    try registry.appendPersistent(t.arena(), "child-2", "planner", "", .{ .id = @constCast("work-2"), .message = @constCast("plan"), .created_at_ms = 2 });
    try registry.finish(t.arena(), "child-2", "work-2", .completed, null);
    try registry.appendPersistent(t.arena(), "child-3", "ghost", "", .{ .id = @constCast("work-3"), .message = @constCast("hide"), .created_at_ms = 3 });
    try registry.finish(t.arena(), "child-3", "work-3", .completed, null);
    try t.parent.stateStore().save(t.arena(), registry);

    try t.register("run touch one");
    t.runtime.approvals.markNoted("approval-1");

    var worker2 = ApprovalWorker{};
    try t.runtime.approvals.registerTool(
        "approval-2",
        "child-2",
        t.runtime.root_id,
        "work-2",
        .{ .id = 8, .label = "write two" },
        .{ .id = "call-2", .name = "write_file", .arguments_json = "{\"path\":\"two.txt\"}" },
        &.{},
        worker2.route(),
        2,
    );
    t.runtime.approvals.markNoted("approval-2");

    var worker3 = ApprovalWorker{};
    try t.runtime.approvals.registerTool(
        "approval-3",
        "child-3",
        t.runtime.root_id,
        "work-3",
        .{ .id = 9, .label = "write unnoted" },
        .{ .id = "call-3", .name = "write_file", .arguments_json = "{\"path\":\"three.txt\"}" },
        &.{},
        worker3.route(),
        3,
    );

    const Check = struct {
        calls: usize = 0,
        saw_reviewer: bool = false,
        saw_planner: bool = false,

        fn ask(raw: *anyopaque, arena: Allocator, agent: []const u8, call: types.ToolCall) anyerror!ApprovalVerdict {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (std.mem.eql(u8, agent, "reviewer") and std.mem.eql(u8, call.id, "call-1")) {
                self.saw_reviewer = true;
                // The person allowed it with a note on the card.
                return .{ .allow = "only touch the marker file" };
            }
            if (std.mem.eql(u8, agent, "planner") and std.mem.eql(u8, call.id, "call-2")) {
                self.saw_planner = true;
                return .{ .deny = try arena.dupe(u8, "Permission denied by user") };
            }
            return error.TestUnexpectedResult;
        }
    };
    var check = Check{};
    var cancel = std.atomic.Value(bool).init(false);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try io_mod.dirRealpathAlloc(t.arena(), tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(t.arena(), &.{ tmp_root, "trace.log" });
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_path, "mailbox");
    defer debug_trace.resetForTest();

    const resolved = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 2), resolved);
    try std.testing.expectEqual(@as(usize, 2), check.calls);
    try std.testing.expect(check.saw_reviewer);
    try std.testing.expect(check.saw_planner);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .once), t.worker.decision);
    try std.testing.expectEqualStrings("only touch the marker file", t.worker.feedbackText());
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), worker2.decision);
    try std.testing.expectEqualStrings("Permission denied by user", worker2.feedbackText());
    // The unnoted request stays pending and untouched.
    try std.testing.expect(worker3.decision == null);
    try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-3")) != null);

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(t.arena(), &trace_file, 16 * 1024);
    try std.testing.expect(std.mem.find(u8, trace, "event=approvals_asked_unanswered owner=main agent=reviewer decision=once reason=allow") != null);
    try std.testing.expect(std.mem.find(u8, trace, "event=approvals_asked_unanswered owner=main agent=planner decision=deny reason=deny") != null);

    // Cancel refuses remaining noted requests without calling the check.
    t.runtime.approvals.markNoted("approval-3");
    cancel.store(true, .seq_cst);
    const cancelled_count = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 1), cancelled_count);
    try std.testing.expectEqual(@as(usize, 2), check.calls);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), worker3.decision);
    try expectAnswerHas(worker3.feedbackText(), "The prompt was cancelled before this request was answered.");
}

test "askUnansweredApprovals leaves waiting requests unresolved when reload interrupts approvals" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();

    try t.register("run touch one");
    t.runtime.approvals.markNoted("approval-1");

    const Check = struct {
        cancel: *std.atomic.Value(bool),
        runtime: *Runtime,
        calls: usize = 0,

        fn ask(raw: *anyopaque, _: Allocator, _: []const u8, _: types.ToolCall) anyerror!ApprovalVerdict {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            // Simulate ACP `reloadActiveSession` setting the reload flag and
            // cancelling the outbound `session/request_permission` while the
            // check is blocked waiting on the client.
            self.runtime.beginInterruptingApprovalWaits();
            self.cancel.store(true, .seq_cst);
            return .{ .deny = "User denied permission." };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var check = Check{ .cancel = &cancel, .runtime = t.runtime };

    // Cancelled during client check under reload: request stays pending for
    // `interruptApprovalWaits` instead of waking the child with `.deny`.
    const resolved_mid = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 0), resolved_mid);
    try std.testing.expectEqual(@as(usize, 1), check.calls);
    try std.testing.expect(t.worker.decision == null);
    try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-1")) != null);

    // Pre-cancelled under reload: still leaves the request pending without
    // calling the check again.
    const resolved_pre = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 0), resolved_pre);
    try std.testing.expectEqual(@as(usize, 1), check.calls);
    try std.testing.expect(t.worker.decision == null);
    try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-1")) != null);

    // Once reload ends, a normal `session/cancel` still denies the pending request.
    t.runtime.endInterruptingApprovalWaits();
    const resolved_cancel = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 1), resolved_cancel);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), t.worker.decision);
    try expectAnswerHas(t.worker.feedbackText(), "The prompt was cancelled before this request was answered.");
}

test "askUnansweredApprovals stops on non-RequestNotFound resolve error without looping" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();

    try t.register("run touch one");
    t.runtime.approvals.markNoted("approval-1");

    const orig_alloc = t.runtime.approvals.alloc;
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    t.runtime.approvals.alloc = failing.allocator();
    defer t.runtime.approvals.alloc = orig_alloc;

    const Check = struct {
        approvals: *approval_registry.Registry,
        calls: usize = 0,

        fn ask(raw: *anyopaque, _: Allocator, _: []const u8, _: types.ToolCall) anyerror!ApprovalVerdict {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls >= 3) {
                self.approvals.withdraw("approval-1");
                return .{ .allow = null };
            }
            return error.OutOfMemory;
        }
    };
    var check = Check{ .approvals = &t.runtime.approvals };
    var cancel = std.atomic.Value(bool).init(false);

    const resolved = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 0), resolved);
    try std.testing.expectEqual(@as(usize, 1), check.calls);
    try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-1")) != null);
}

test "askUnansweredApprovals only asks approvals noted on entry and leaves new ones for main" {
    var t: ApprovalFixture = undefined;
    try t.init();
    defer t.deinit();

    var registry = try t.runtime.managed.state_store.load(t.arena());
    try registry.appendPersistent(t.arena(), "child-2", "planner", "", .{ .id = @constCast("work-2"), .message = @constCast("plan"), .created_at_ms = 2 });
    try registry.finish(t.arena(), "child-2", "work-2", .completed, null);
    try t.parent.stateStore().save(t.arena(), registry);

    const Notes = struct {
        posts: usize = 0,
        fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (delivery) {
                .report => return,
                .message => self.posts += 1,
            }
        }
    };
    var notes: Notes = .{};
    t.runtime.report_sink = .{ .context = &notes, .post_fn = Notes.post };

    try t.register("run touch one");
    t.runtime.approvals.markNoted("approval-1");

    var worker2 = ApprovalWorker{};

    const Check = struct {
        runtime: *Runtime,
        worker2: *ApprovalWorker,
        calls: usize = 0,

        fn ask(raw: *anyopaque, _: Allocator, agent: []const u8, _: types.ToolCall) anyerror!ApprovalVerdict {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (std.mem.eql(u8, agent, "reviewer")) {
                try self.runtime.approvals.registerTool(
                    "approval-2",
                    "child-2",
                    self.runtime.root_id,
                    "work-2",
                    .{ .id = 8, .label = "write two" },
                    .{ .id = "call-2", .name = "write_file", .arguments_json = "{\"path\":\"two.txt\"}" },
                    &.{},
                    self.worker2.route(),
                    2,
                );
                _ = self.runtime.noteChildApproval("child-2", "planner", "write two");
                self.runtime.approvals.markNoted("approval-2");
                return .{ .allow = null };
            }
            return error.TestUnexpectedResult;
        }
    };
    var check = Check{ .runtime = t.runtime, .worker2 = &worker2 };
    var cancel = std.atomic.Value(bool).init(false);

    const resolved = t.runtime.askUnansweredApprovals(&cancel, .{
        .context = &check,
        .check_fn = Check.ask,
    });
    try std.testing.expectEqual(@as(usize, 1), resolved);
    try std.testing.expectEqual(@as(usize, 1), check.calls);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .once), t.worker.decision);
    try std.testing.expect(worker2.decision == null);
    try std.testing.expectEqual(@as(usize, 1), notes.posts);
    try std.testing.expect((try t.runtime.approvals.firstPendingForChild(t.arena(), "child-2")) != null);
}

/// Posts a note to the owner as child `child_id`'s own message, and traces one
/// the sink lost, naming the kind of note and the error (`R3.8`).
fn postNote(runtime: *Runtime, sink: ReportSink, child_id: []const u8, name: []const u8, text: []const u8, kind: []const u8) void {
    sink.post(runtime, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = text } }) catch |err|
        debug_trace.logf("mailbox", "note lost child={s} kind={s} err={s}", .{ child_id, kind, @errorName(err) });
}

/// The sentence both notes to the owner end with: the person's view is where
/// the item is continued, so the parent tells them rather than answering.
const needs_user_tail = "Only the user can continue it from their view, so tell them.";

/// The note that tells a parent its subagent waits for the person, for the
/// fixed `reason` of the kind. It carries no question, field value or URL.
fn waitingNoteText(alloc: Allocator, reason: []const u8, resend: bool) ![]u8 {
    if (resend) {
        return alloc.print("fx: my last request failed and waits for a follow-up ({s}). A message from you sends it again.", .{reason});
    }
    return alloc.print("fx: my last request failed and waits for the user ({s}). {s}", .{ reason, needs_user_tail });
}

/// The note for an item that needs the person without a failed request, such
/// as an MCP server's question. `reason` names the kind only.
fn needsUserNoteText(alloc: Allocator, reason: []const u8) ![]u8 {
    return alloc.print("fx: I wait for you ({s}). {s}", .{ reason, needs_user_tail });
}

test "wait card: the note to main names the reason and nothing else" {
    const alloc = std.testing.allocator;
    const notes = [_][]const u8{ "Out of credits", "an MCP server asks for input", "an MCP server asks to sign in" };
    for (notes) |reason| {
        const user = try waitingNoteText(alloc, reason, false);
        defer alloc.free(user);
        const expected = try alloc.print("fx: my last request failed and waits for the user ({s}). Only the user can continue it from their view, so tell them.", .{reason});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, user);
        // The view wording replaced "on my screen": the person may be anywhere.
        try std.testing.expect(std.mem.find(u8, user, "on my screen") == null);
        const needs = try needsUserNoteText(alloc, reason);
        defer alloc.free(needs);
        const expected_needs = try alloc.print("fx: I wait for you ({s}). Only the user can continue it from their view, so tell them.", .{reason});
        defer alloc.free(expected_needs);
        try std.testing.expectEqualStrings(expected_needs, needs);
        // A fixed reason carries no URL, no field name and no value.
        for ([_][]const u8{ user, needs }) |note| {
            for ([_][]const u8{ "http", "://", "=", "{\"", "API key" }) |carried| {
                try std.testing.expect(std.mem.find(u8, note, carried) == null);
            }
        }
    }
    const resend = try waitingNoteText(alloc, "Out of credits", true);
    defer alloc.free(resend);
    try std.testing.expectEqualStrings("fx: my last request failed and waits for a follow-up (Out of credits). A message from you sends it again.", resend);
}

test "batch close closes two idle subagents in order and preserves single close on agent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "beta", .message = "two" } }, "call-2", null);
    try waitUntilQuiet(runtime);

    const closed = try callToolResult(runtime, arena, .{ .close = .{ .agents = &.{ "alpha", "beta" } } }, "call-3", null);
    try std.testing.expect(!closed.started);
    try expectBodyHas(closed.body, "\"ok\":true");
    try expectBodyHas(closed.body, "Closed alpha.");
    try expectBodyHas(closed.body, "Closed beta.");
    try expectBodyHas(closed.body, "A later message to a closed name starts a new one.");

    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-4", null);
    try expectBodyHas(status, "No subagents yet.");
}

test "batch close stops a working child, drops its waiting messages, and closes an idle child" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "work" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "queued" } }, "call-2", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "beta", .message = "idle-work" } }, "call-3", null);
    try waitForRuns(&fixture, 2);

    const closed = try callTool(runtime, arena, .{ .close = .{ .agents = &.{ "alpha", "beta" } } }, "call-4", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);

    try expectBodyHas(closed, "\"ok\":true");
    try expectBodyHas(closed, "Closed alpha, ending its turn. The message waiting for it was dropped.");
    try expectBodyHas(closed, "Closed beta, ending its turn.");
    try expectBodyHas(closed, "A later message to a closed name starts a new one.");
}

test "batch close reports unknown names alongside closed names, and fails with child_unavailable when none closed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "gamma", .message = "two" } }, "call-2", null);
    try waitUntilQuiet(runtime);

    const mixed = try callTool(runtime, arena, .{ .close = .{ .agents = &.{ "ghost", "alpha", "phantom" } } }, "call-3", null);
    try expectBodyHas(mixed, "\"ok\":true");
    try expectBodyHas(mixed, "No open subagent is named \\\"ghost\\\".");
    try expectBodyHas(mixed, "Closed alpha.");
    try expectBodyHas(mixed, "No open subagent is named \\\"phantom\\\".");
    try expectBodyHas(mixed, "Open subagents: gamma.");
    try expectBodyHas(mixed, "A later message to a closed name starts a new one.");

    const none_closed = try callTool(runtime, arena, .{ .close = .{ .agents = &.{ "alpha", "missing" } } }, "call-4", null);
    try expectBodyHas(none_closed, "\"ok\":false");
    try expectBodyHas(none_closed, "\"error_code\":\"child_unavailable\"");
    try expectBodyHas(none_closed, "Open subagents: gamma.");
}

test "batch close reports close_not_saved for one name while closing the other" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "beta", .message = "two" } }, "call-2", null);
    try waitUntilQuiet(runtime);

    const beta_id = blk: {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try runtime.managed.state_store.load(arena);
        break :blk try arena.dupe(u8, registry.findPersistent("beta").?.id);
    };
    const FailBeta = struct {
        var target_id: []const u8 = "";
        fn hold(child_id: []const u8) void {
            close_test_controls.test_write_error = if (std.mem.eql(u8, child_id, target_id)) error.DiskFull else null;
        }
    };
    FailBeta.target_id = beta_id;
    close_test_controls.test_hold = FailBeta.hold;
    defer {
        close_test_controls.test_hold = null;
        close_test_controls.test_write_error = null;
    }

    const partial = try callTool(runtime, arena, .{ .close = .{ .agents = &.{ "alpha", "beta" } } }, "call-3", null);
    try expectBodyHas(partial, "\"ok\":true");
    try expectBodyHas(partial, "Closed alpha.");
    try expectBodyHas(partial, "beta");
    try expectBodyHas(partial, "couldn't be saved");

    const all_failed = try callTool(runtime, arena, .{ .close = .{ .agents = &.{"beta"} } }, "call-4", null);
    try expectBodyHas(all_failed, "\"ok\":false");
    try expectBodyHas(all_failed, "\"error_code\":\"close_not_saved\"");

    close_test_controls.test_hold = null;
    close_test_controls.test_write_error = null;
    _ = try callTool(runtime, arena, .{ .close = .{ .agent = "beta" } }, "call-5", null);
}

test "batch close reports per-name failure and closes remaining names when closeChild returns another error" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "beta", .message = "two" } }, "call-2", null);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "gamma", .message = "three" } }, "call-3", null);
    try waitUntilQuiet(runtime);

    const beta_id = blk: {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try runtime.managed.state_store.load(arena);
        break :blk try arena.dupe(u8, registry.findPersistent("beta").?.id);
    };
    const FakeClose = struct {
        var fail_id: []const u8 = "";
        fn close(rt: *Runtime, child_id: []const u8, by: Runtime.CloseBy) anyerror!?Runtime.Closed {
            if (std.mem.eql(u8, child_id, fail_id)) return error.Unexpected;
            return rt.closeChild(child_id, by);
        }
    };
    FakeClose.fail_id = beta_id;

    const result = try runtime.closeManyWith(arena, &.{ "alpha", "beta", "gamma" }, FakeClose.close);
    try expectBodyHas(result.body, "\"ok\":true");
    try expectBodyHas(result.body, "Closed alpha.");
    try expectBodyHas(result.body, "The close of beta failed, so it is still open.");
    try expectBodyHas(result.body, "Closed gamma.");

    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-4", null);
    try expectBodyHas(status, "beta");
    try std.testing.expect(std.mem.find(u8, status, "alpha") == null);
    try std.testing.expect(std.mem.find(u8, status, "gamma") == null);

    // When every name fails but writes a line, return ok=false with that line;
    // when no name can produce a line (OOM), propagate the error.
    const only_failed = try runtime.closeManyWith(arena, &.{"beta"}, FakeClose.close);
    try expectBodyHas(only_failed.body, "\"ok\":false");
    try expectBodyHas(only_failed.body, "\"error_code\":\"host_failure\"");
    try expectBodyHas(only_failed.body, "The close of beta failed, so it is still open.");

    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.closeManyWith(failing.allocator(), &.{"beta"}, FakeClose.close),
    );
}

test "batch close still reports a closed agent when dropped-count formatting fails with OOM" {
    const alloc = testing_allocator.no_resize;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    const StubClose = struct {
        var calls: usize = 0;
        fn close(rt: *Runtime, child_id: []const u8, by: Runtime.CloseBy) anyerror!?Runtime.Closed {
            _ = rt;
            _ = child_id;
            _ = by;
            calls += 1;
            return .{ .stopped = false, .dropped = 2 };
        }
    };

    var saw_close_with_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        StubClose.calls = 0;
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        var failing = std.testing.FailingAllocator.init(scratch.allocator(), .{ .fail_index = fail_index });
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var state: Runtime.BatchCloseState = .{};
        runtime.closeManyAgent(failing.allocator(), "alpha", &out.writer, &state, StubClose.close) catch |err| switch (err) {
            error.OutOfMemory => {
                // If close_fn already closed the child, returning OOM here means
                // closeManyWith would report it as failed/still open!
                if (StubClose.calls > 0) return error.TestUnexpectedResult;
                continue;
            },
            else => return err,
        };
        if (StubClose.calls == 1) {
            saw_close_with_oom = true;
            try std.testing.expectEqual(@as(usize, 1), state.closed_count);
            try expectBodyHas(out.written(), "Closed alpha.");
            break;
        }
    }
    try std.testing.expect(saw_close_with_oom);
}

test "batch close never reports an already-closed agent as open when writer.print hits OOM" {
    const alloc = testing_allocator.no_resize;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    const StubClose = struct {
        var calls: usize = 0;
        fn close(rt: *Runtime, child_id: []const u8, by: Runtime.CloseBy) anyerror!?Runtime.Closed {
            _ = rt;
            _ = child_id;
            _ = by;
            calls += 1;
            return .{ .stopped = false, .dropped = 2 };
        }
    };

    var small_buf: [8]u8 = undefined;
    var small_writer: std.Io.Writer = .fixed(&small_buf);
    var direct_state: Runtime.BatchCloseState = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.closeManyAgent(arena, "alpha", &small_writer, &direct_state, StubClose.close),
    );
    try std.testing.expectEqual(@as(usize, 1), direct_state.closed_count);

    const repeated: [100][]const u8 = @splat("alpha");
    var saw_post_close_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        StubClose.calls = 0;
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = runtime.closeManyWith(failing.allocator(), &repeated, StubClose.close) catch |err| switch (err) {
            error.OutOfMemory => {
                if (StubClose.calls > 0) saw_post_close_oom = true;
                continue;
            },
            else => return err,
        };
        defer alloc.free(result.body);
        if (StubClose.calls == repeated.len) break;
    }
    try std.testing.expect(saw_post_close_oom);
}

test "batch close keeps closed lines when roster lookup fails after closing an agent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    runtime.test_batch_roster_error = error.Unexpected;
    defer runtime.test_batch_roster_error = null;

    const result = try runtime.closeManyWith(arena, &.{ "alpha", "missing" }, Runtime.callCloseChild);
    try expectBodyHas(result.body, "\"ok\":true");
    try expectBodyHas(result.body, "Closed alpha.");
    try expectBodyHas(result.body, "No open subagent is named \\\"missing\\\".");
    try std.testing.expect(std.mem.find(u8, result.body, "Open subagents:") == null);
}

test "batch close propagates OutOfMemory when recordBatchNotOpen hits writer OOM" {
    const alloc = testing_allocator.no_resize;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    var small_buf: [8]u8 = undefined;
    var small_writer: std.Io.Writer = .fixed(&small_buf);
    var direct_state: Runtime.BatchCloseState = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        Runtime.recordBatchNotOpen(&small_writer, &direct_state, "missing"),
    );

    const repeated: [100][]const u8 = @splat("missing");
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = runtime.closeManyWith(failing.allocator(), &repeated, Runtime.callCloseChild) catch |err| switch (err) {
            error.OutOfMemory => {
                saw_oom = true;
                continue;
            },
            else => return err,
        };
        defer alloc.free(result.body);
        try std.testing.expect(std.mem.find(u8, result.body, "The close of missing failed, so it is still open.") == null);
        break;
    }
    try std.testing.expect(saw_oom);
}

test "batch close propagates OutOfMemory when CloseNotSaved formatting hits writer OOM" {
    const alloc = testing_allocator.no_resize;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "beta", .message = "two" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    const StubNotSaved = struct {
        fn close(rt: *Runtime, child_id: []const u8, by: Runtime.CloseBy) anyerror!?Runtime.Closed {
            _ = rt;
            _ = child_id;
            _ = by;
            return error.CloseNotSaved;
        }
    };

    var small_buf: [8]u8 = undefined;
    var small_writer: std.Io.Writer = .fixed(&small_buf);
    var direct_state: Runtime.BatchCloseState = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.closeManyAgent(arena, "beta", &small_writer, &direct_state, StubNotSaved.close),
    );

    const repeated: [100][]const u8 = @splat("beta");
    var saw_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = runtime.closeManyWith(failing.allocator(), &repeated, StubNotSaved.close) catch |err| switch (err) {
            error.OutOfMemory => {
                saw_oom = true;
                continue;
            },
            else => return err,
        };
        defer alloc.free(result.body);
        try std.testing.expect(std.mem.find(u8, result.body, "The close of beta failed, so it is still open.") == null);
        break;
    }
    try std.testing.expect(saw_oom);
}

test "statusOf propagates OutOfMemory instead of WriteFailed on writer OOM" {
    const alloc = testing_allocator.no_resize;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "worker_00", .message = "work" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    defer {
        fixture.release.set(io_mod.getIo());
        // Cleanup-only wait in defer; test failures before this point already returned.
        waitUntilQuiet(runtime) catch {};
    }

    const alpha_id = blk: {
        var lock = runtime.managed.state_store.acquireLock();
        defer lock.release();
        var reg = try runtime.managed.state_store.load(arena);
        break :blk try arena.dupe(u8, reg.findPersistent("worker_00").?.id);
    };
    runtime.managed.noteCall(alpha_id, "tc-1", "read_file", io_mod.awakeMilliTimestamp() - 5 * std.time.ms_per_s);

    // Append enough user-closed names (~9 KiB output) so statusOf's out.writer
    // must grow past the arena's initial chunk on the backing allocator.
    const pad: [64]u8 = @splat('c');
    for (0..64) |idx| {
        const closed_name = try alloc.print("closed_{d:0>2}_{s}", .{ idx, &pad });
        try runtime.user_closed.append(alloc, closed_name);
    }

    var saw_oom = false;
    var succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        const result = runtime.statusOf(failing.allocator(), null) catch |err| switch (err) {
            error.OutOfMemory => {
                saw_oom = true;
                continue;
            },
            else => return err,
        };
        defer alloc.free(result.body);
        try expectBodyHas(result.body, ", in read_file for ");
        succeeded = true;
        break;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(succeeded);
}

test "batch close propagates OutOfMemory when closeManyAgent hits OOM before any close succeeds" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    const long_purpose: [160]u8 = @splat('p');
    for (0..25) |idx| {
        const name = try arena.print("agent_{d:0>2}", .{idx});
        _ = try callTool(runtime, arena, .{
            .message = .{
                .agent = name,
                .message = "work",
                .instructions = &long_purpose,
            },
        }, name, null);
    }
    try waitUntilQuiet(runtime);

    // Earlier "missing" entries grow out.writer's buffer (>256 B), while each
    // state_store.load allocates a large registry chunk. When FBA has enough room
    // left for recordBatchCloseError + encodeManaged but not for the next
    // state_store.load, removing closeManyWith's OutOfMemory check writes
    // "The close of m failed, so it is still open." instead of returning OOM.
    var backing: [131072]u8 = undefined;
    const names = [_][]const u8{ "m1", "m2", "m3", "m4", "m5", "m" };
    var saw_oom = false;
    var cap: usize = 4096;
    while (cap <= backing.len) : (cap += 256) {
        var fba = std.heap.FixedBufferAllocator.init(backing[0..cap]);
        const result = runtime.closeManyWith(fba.allocator(), &names, Runtime.callCloseChild) catch |err| switch (err) {
            error.OutOfMemory => {
                saw_oom = true;
                continue;
            },
            else => return err,
        };
        defer fba.allocator().free(result.body);
        try std.testing.expect(std.mem.find(u8, result.body, "failed, so it is still open.") == null);
        break;
    }
    try std.testing.expect(saw_oom);
}

test "batch close propagates roster error when closed_count is zero" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    runtime.test_batch_roster_error = error.Unexpected;
    defer runtime.test_batch_roster_error = null;

    try std.testing.expectError(
        error.Unexpected,
        runtime.closeManyWith(arena, &.{"missing"}, Runtime.callCloseChild),
    );
    const status = try callTool(runtime, arena, .{ .status = .{} }, "call-2", null);
    try expectBodyHas(status, "alpha");
    try std.testing.expect(std.mem.find(u8, status, "Closed") == null);
}

test "recordBatchCloseError propagates OutOfMemory on writer failure instead of dropping line" {
    const alloc = testing_allocator.no_resize;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "beta", .message = "two" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    const StubFailClose = struct {
        fn close(rt: *Runtime, child_id: []const u8, by: Runtime.CloseBy) anyerror!?Runtime.Closed {
            _ = rt;
            _ = child_id;
            _ = by;
            return error.Unexpected;
        }
    };

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var out: std.Io.Writer.Allocating = .init(failing.allocator());
    defer out.deinit();
    var direct_state: Runtime.BatchCloseState = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.closeManyAgent(arena, "beta", &out.writer, &direct_state, StubFailClose.close),
    );
    try std.testing.expectEqual(@as(usize, 0), direct_state.lines_written);
}

test "closeManyAgent and closeManyWith propagate close_fn OutOfMemory" {
    const alloc = testing_allocator.no_resize;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "alpha", .message = "one" } }, "call-1", null);
    try waitUntilQuiet(runtime);

    const StubOomClose = struct {
        fn close(rt: *Runtime, child_id: []const u8, by: Runtime.CloseBy) anyerror!?Runtime.Closed {
            _ = rt;
            _ = child_id;
            _ = by;
            var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
            _ = try failing.allocator().alloc(u8, 32);
            unreachable;
        }
    };

    var direct_out: std.Io.Writer.Allocating = .init(arena);
    var direct_state: Runtime.BatchCloseState = .{};
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.closeManyAgent(arena, "alpha", &direct_out.writer, &direct_state, StubOomClose.close),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.closeManyWith(arena, &.{"alpha"}, StubOomClose.close),
    );
}

test "modelOverrideFailureMessage returns OutOfMemory instead of WriteFailed on writer OOM" {
    const alloc = testing_allocator.no_resize;
    var saw_ambiguous_oom = false;
    var saw_unknown_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        if (modelOverrideFailureMessage(failing.allocator(), .ambiguous, "model", &.{ "m1", "m2" }, false)) |msg| {
            alloc.free(msg);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_ambiguous_oom = true;
        }
    }
    fail_index = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        if (modelOverrideFailureMessage(failing.allocator(), .unknown, "model", &.{ "m1", "m2" }, false)) |msg| {
            alloc.free(msg);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_unknown_oom = true;
        }
    }
    try std.testing.expect(saw_ambiguous_oom);
    try std.testing.expect(saw_unknown_oom);
}

const SingleShotFailAllocator = struct {
    backing: Allocator,
    fail_from: ?usize = null,
    fail_count: usize = 0,
    calls: usize = 0,

    fn allocator(self: *SingleShotFailAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn armRange(self: *SingleShotFailAllocator, from: usize, count: usize) void {
        self.calls = 0;
        self.fail_from = from;
        self.fail_count = count;
    }

    fn disarm(self: *SingleShotFailAllocator) void {
        self.fail_from = null;
        self.fail_count = 0;
    }

    fn shouldFail(self: *SingleShotFailAllocator) bool {
        const index = self.calls;
        self.calls += 1;
        const from = self.fail_from orelse return false;
        return index >= from and index < from + self.fail_count;
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "queueLeftoversLocked drops leftovers with OOM and trace instead of falling back to child_id" {
    const alloc = testing_allocator.no_resize;
    var shot = SingleShotFailAllocator{ .backing = alloc };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-t1.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(shot.allocator(), &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "seed" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    try std.testing.expect(!std.mem.eql(u8, child_id, "reviewer"));

    const leftover = child_state.ActiveWork{
        .id = try arena.dupe(u8, "work-leftover"),
        .message = try arena.dupe(u8, "follow up"),
        .created_at_ms = 2,
    };
    const leftovers = [_]child_state.ActiveWork{leftover};

    var drops: Runtime.LeftoverDrops = .{};
    // Fail only the childName arena chunk allocation so insertPendingLocked would
    // still succeed on main if queueLeftoversLocked fell back to child_id.
    shot.armRange(0, 1);
    {
        runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.admission_mutex.unlock(io_mod.getIo());
        runtime.queueLeftoversLocked(.{
            .child_id = child_id,
            .work_id = "call-1",
            .outcome = .completed,
            .report_owed = false,
            .leftovers = &leftovers,
        }, &drops);
    }
    shot.disarm();

    try std.testing.expect(drops.has(0));
    {
        runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.admission_mutex.unlock(io_mod.getIo());
        try std.testing.expectEqual(@as(usize, 0), runtime.pending.items.len);
    }
    try std.testing.expect(runtime.reportDroppedLeftovers(.{
        .child_id = child_id,
        .work_id = "call-1",
        .outcome = .completed,
        .report_owed = false,
        .leftovers = &leftovers,
    }, drops));
    try std.testing.expect(std.mem.find(u8, fixture.reports.items[fixture.reports.items.len - 1], "fx ran out of memory") != null);

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{ .mode = .read_only });
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "leftovers dropped child=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=OutOfMemory") != null);
}

test "postReportWith falls back to child_id on childName OOM and logs debug_trace" {
    const alloc = testing_allocator.no_resize;
    var shot = SingleShotFailAllocator{ .backing = alloc };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-t2.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(shot.allocator(), &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "seed" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);

    // A drop notice skips idleFactsAfterEnd; fail both the notice print and
    // childName's arena chunk so childName hits OutOfMemory while MailboxFixture
    // still receives the report with agent == child_id.
    shot.armRange(0, 2);
    const posted = runtime.deliverEnd(.{
        .child_id = child_id,
        .work_id = "",
        .outcome = .cancelled,
        .report_owed = false,
        .dropped_by_user = 1,
    });
    shot.disarm();

    try std.testing.expect(posted);
    try std.testing.expect(std.mem.startsWith(u8, fixture.reports.items[fixture.reports.items.len - 1], child_id));

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{ .mode = .read_only });
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "child name unavailable child=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=OutOfMemory") != null);
}

test "messageParent falls back to caller_id on childName OOM and logs debug_trace" {
    const alloc = testing_allocator.no_resize;
    var shot = SingleShotFailAllocator{ .backing = alloc };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-t3.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    const Capture = struct {
        agent: ?[]u8 = null,
        child_id: ?[]u8 = null,

        fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (delivery) {
                .message => |msg| {
                    if (self.agent) |old| std.testing.allocator.free(old);
                    if (self.child_id) |old| std.testing.allocator.free(old);
                    self.agent = try std.testing.allocator.dupe(u8, msg.agent);
                    self.child_id = try std.testing.allocator.dupe(u8, msg.child_id);
                },
                .report => {},
            }
        }

        fn deinit(self: *@This()) void {
            if (self.agent) |v| std.testing.allocator.free(v);
            if (self.child_id) |v| std.testing.allocator.free(v);
        }
    };

    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "seed" } }, "call-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);

    var capture: Capture = .{};
    defer capture.deinit();
    runtime.report_sink = .{ .context = &capture, .post_fn = Capture.post };

    var req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "parent", .message = "hello parent" } });
    defer req.deinit(alloc);

    // Sweep fail index until childName's arena chunk fails inside executeManaged
    // -> messageParent while encodeManaged still succeeds.
    var hit_fallback = false;
    var fail_idx: usize = 0;
    while (fail_idx < 12) : (fail_idx += 1) {
        capture.deinit();
        capture = .{};
        shot.armRange(fail_idx, 1);
        const maybe_res = runtime.executeManaged(shot.allocator(), &req, .{
            .caller_id = child_id,
            .invocation_id = "child-call-1",
            .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
            .max_result_bytes = 4096,
            .timestamp_ms = 2,
        });
        shot.disarm();
        const res = maybe_res catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer shot.allocator().free(res.body);
        try std.testing.expect(std.mem.find(u8, res.body, "\"ok\":true") != null);
        if (std.mem.eql(u8, capture.agent.?, child_id)) {
            hit_fallback = true;
            try std.testing.expectEqualStrings(child_id, capture.child_id.?);
            break;
        }
    }
    try std.testing.expect(hit_fallback);

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{ .mode = .read_only });
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "child name unavailable child=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=OutOfMemory") != null);
}

test "Store.load OOM callers keep safe fallbacks and emit trace diagnostics" {
    const alloc = testing_allocator.no_resize;
    var shot = SingleShotFailAllocator{ .backing = alloc };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. onlyApprovalWaits + idleFactsAfterEnd
    {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();

        const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-t4a.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, trace_path);

        var fixture = MailboxFixture{};
        defer fixture.deinit();
        const runtime = try mailboxRuntime(shot.allocator(), &fixture, &parent);
        defer runtime.deinit();

        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "seed" } }, "call-1", null);
        try waitUntilQuiet(runtime);
        const child_id = try reviewerId(runtime, arena);

        {
            runtime.admission_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.admission_mutex.unlock(io_mod.getIo());
            const busy_copy = try runtime.alloc.dupe(u8, child_id);
            try runtime.busy.append(runtime.alloc, busy_copy);
        }
        defer {
            runtime.admission_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.admission_mutex.unlock(io_mod.getIo());
            while (runtime.busy.items.len > 0) runtime.alloc.free(runtime.busy.pop().?);
        }

        shot.armRange(0, 1);
        try std.testing.expect(!runtime.onlyApprovalWaits());
        shot.disarm();

        var idle_arena_state = std.heap.ArenaAllocator.init(shot.allocator());
        defer idle_arena_state.deinit();
        shot.armRange(0, 1);
        const facts = runtime.idleFactsAfterEnd(idle_arena_state.allocator(), .{
            .child_id = child_id,
            .work_id = "call-1",
            .outcome = .completed,
            .report_owed = false,
        });
        shot.disarm();
        try std.testing.expect(!facts.open);

        var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{ .mode = .read_only });
        defer trace_file.close(io_mod.getIo());
        const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
        defer alloc.free(trace);
        try std.testing.expect(std.mem.find(u8, trace, "approval wait check failed err=OutOfMemory") != null);
        try std.testing.expect(std.mem.find(u8, trace, "event=idle_unknown child=") != null);
    }

    // 2. continueStoppedWorks and continueOneYieldedChildLocked
    {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        _ = try yieldedReviewer(alloc, arena, &parent);

        const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-t4b.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, trace_path);

        var children2 = child_state.V2Children.init(shot.allocator(), parent.parent, parent.home);
        defer children2.deinit();
        var fixture2 = MailboxFixture{ .hold = true };
        defer fixture2.deinit();
        const runtime2 = try Runtime.create(shot.allocator(), &children2, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture2, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
        defer runtime2.deinit();

        // Fail the initial load in continueStoppedWorks.
        shot.armRange(0, 1);
        runtime2.continueStoppedWorks();
        shot.disarm();
        {
            var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{ .mode = .read_only });
            defer trace_file.close(io_mod.getIo());
            const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
            defer alloc.free(trace);
            try std.testing.expect(std.mem.find(u8, trace, "event=continue_yielded_skipped reason=state_load err=OutOfMemory") != null);
        }

        // Fail the inner load in continueOneYieldedChildLocked: use a separate trace file and match child= and reason=state_load on the same line.
        const inner_trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-t4b-inner.log" });
        defer alloc.free(inner_trace_path);
        debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, inner_trace_path);

        var saw_inner_state_load = false;
        var fail_idx: usize = 1;
        while (fail_idx < 64) : (fail_idx += 1) {
            shot.armRange(fail_idx, 1);
            runtime2.continueStoppedWorks();
            shot.disarm();
            var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), inner_trace_path, .{ .mode = .read_only });
            defer trace_file.close(io_mod.getIo());
            const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
            defer alloc.free(trace);
            var lines = std.mem.splitScalar(u8, trace, '\n');
            while (lines.next()) |line| {
                if (std.mem.find(u8, line, "event=continue_yielded_skipped") != null and
                    std.mem.find(u8, line, "child=") != null and
                    std.mem.find(u8, line, "reason=state_load err=OutOfMemory") != null)
                {
                    saw_inner_state_load = true;
                    break;
                }
            }
            if (saw_inner_state_load) break;
        }
        try std.testing.expect(saw_inner_state_load);
    }
}

test "reportDroppedLeftovers reports non-OOM childName error instead of OutOfMemory" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // After Runtime.create succeeds, append an open child spawn with no outcome
    // and clear the cached registry so childName's state_store.load fails with error.InvalidState.
    try parent.parent.appendChildLines(&.{.{ .spawned = .{ .child = "bad-child", .work_id = "w-bad", .data = "{\"kind\":\"persistent\"}" } }});
    if (parent.children.registry) |*reg| {
        reg.deinit(alloc);
        parent.children.registry = null;
    }

    const leftover = child_state.ActiveWork{
        .id = try arena.dupe(u8, "work-leftover"),
        .message = try arena.dupe(u8, "follow up"),
        .created_at_ms = 2,
    };
    const leftovers = [_]child_state.ActiveWork{leftover};

    var drops: Runtime.LeftoverDrops = .{};
    {
        runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.admission_mutex.unlock(io_mod.getIo());
        runtime.queueLeftoversLocked(.{
            .child_id = "bad-child",
            .work_id = "w-bad",
            .outcome = .completed,
            .report_owed = false,
            .leftovers = &leftovers,
        }, &drops);
    }
    try std.testing.expect(drops.has(0));
    try std.testing.expect(runtime.reportDroppedLeftovers(.{
        .child_id = "bad-child",
        .work_id = "w-bad",
        .outcome = .completed,
        .report_owed = false,
        .leftovers = &leftovers,
    }, drops));
    const report = fixture.reports.items[fixture.reports.items.len - 1];
    try std.testing.expect(std.mem.find(u8, report, "InvalidState") != null);
    try std.testing.expect(std.mem.find(u8, report, "fx ran out of memory") == null);
}

test "a drop past the mask does not name the error of the reported drops" {
    var past_first: Runtime.LeftoverDrops = .{};
    past_first.note(Runtime.LeftoverDrops.mask_bits, error.InvalidState);
    past_first.note(0, error.OutOfMemory);
    try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), past_first.err);
    try std.testing.expectEqual(@as(usize, 1), past_first.beyond);
    try std.testing.expect(past_first.has(0));

    var in_mask: Runtime.LeftoverDrops = .{};
    in_mask.note(0, error.InvalidState);
    in_mask.note(1, error.OutOfMemory);
    try std.testing.expectEqual(@as(anyerror, error.InvalidState), in_mask.err);
}

fn readTraceFile(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{ .mode = .read_only });
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 64 * 1024);
}

test "leftovers dropped trace counts only the leftovers dropped, and is silent when all are queued" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();

    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    // A child whose name cannot load, so queueLeftoversLocked takes its childName error branch.
    try parent.parent.appendChildLines(&.{.{ .spawned = .{ .child = "bad-child", .work_id = "w-bad", .data = "{\"kind\":\"persistent\"}" } }});
    if (parent.children.registry) |*reg| {
        reg.deinit(alloc);
        parent.children.registry = null;
    }
    {
        runtime.admission_mutex.lockUncancelable(io_mod.getIo());
        defer runtime.admission_mutex.unlock(io_mod.getIo());
        try std.testing.expectError(error.InvalidState, runtime.childName(arena, "bad-child"));
    }

    const work_a = child_state.ActiveWork{
        .id = try arena.dupe(u8, "work-a"),
        .message = try arena.dupe(u8, "first"),
        .created_at_ms = 2,
    };
    const work_b = child_state.ActiveWork{
        .id = try arena.dupe(u8, "work-b"),
        .message = try arena.dupe(u8, "second"),
        .created_at_ms = 3,
    };
    const leftovers = [_]child_state.ActiveWork{ work_a, work_b };
    const end: managed_owner.WorkEnd = .{
        .child_id = "bad-child",
        .work_id = "w-bad",
        .outcome = .completed,
        .report_owed = false,
        .leftovers = &leftovers,
    };

    // work_a is already queued, so only work_b is dropped and the trace counts 1.
    {
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-2422-partial.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, trace_path);

        var drops: Runtime.LeftoverDrops = .{};
        {
            runtime.admission_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.admission_mutex.unlock(io_mod.getIo());
            try runtime.insertPendingLocked(0, "bad-child", "reviewer", work_a);
            runtime.queueLeftoversLocked(end, &drops);
            try std.testing.expectEqual(@as(usize, 1), runtime.pending.items.len);
        }
        try std.testing.expect(!drops.has(0));
        try std.testing.expect(drops.has(1));

        const trace = try readTraceFile(alloc, trace_path);
        defer alloc.free(trace);
        try std.testing.expect(std.mem.find(u8, trace, "leftovers dropped child=bad-child count=1 err=InvalidState") != null);
        try std.testing.expect(std.mem.find(u8, trace, "work_id=work-a") == null);
    }

    // Both leftovers are queued already, so nothing is dropped and no drop line is written.
    {
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ parent.home, "trace-2422-all.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTest(alloc, trace_path);

        var drops: Runtime.LeftoverDrops = .{};
        {
            runtime.admission_mutex.lockUncancelable(io_mod.getIo());
            defer runtime.admission_mutex.unlock(io_mod.getIo());
            try runtime.insertPendingLocked(1, "bad-child", "reviewer", work_b);
            runtime.queueLeftoversLocked(end, &drops);
            try std.testing.expectEqual(@as(usize, 2), runtime.pending.items.len);
        }
        try std.testing.expect(!drops.any());

        const trace = try readTraceFile(alloc, trace_path);
        defer alloc.free(trace);
        try std.testing.expect(std.mem.find(u8, trace, "leftovers dropped") == null);
    }
}

test "subagent start wait and status elapsed time ignore wall clock jumps" {
    const JumpClock = struct {
        previous: ?std.Io,
        var vtable: std.Io.VTable = undefined;
        var base: std.Io = undefined;
        var real_ms: std.atomic.Value(i64) = .init(0);
        var awake_ms: std.atomic.Value(i64) = .init(0);
        var watched: std.atomic.Value(usize) = .init(0);
        var polls: std.atomic.Value(usize) = .init(0);
        var jump_delta_ms: std.atomic.Value(i64) = .init(0);
        var virtual_now: std.atomic.Value(bool) = .init(false);

        fn install() @This() {
            base = io_mod.getIo();
            vtable = base.vtable.*;
            vtable.now = now;
            vtable.futexWait = futexWait;
            real_ms.store(1_700_000_000_000, .seq_cst);
            awake_ms.store(0, .seq_cst);
            watched.store(0, .seq_cst);
            polls.store(0, .seq_cst);
            jump_delta_ms.store(0, .seq_cst);
            virtual_now.store(false, .seq_cst);
            return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
        }

        fn deinit(self: *@This()) void {
            io_mod.restoreIoForTest(self.previous);
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (!virtual_now.load(.seq_cst)) return base.vtable.now(userdata, clock);
            return switch (clock) {
                .awake => .fromNanoseconds(@as(i96, awake_ms.load(.seq_cst)) * std.time.ns_per_ms),
                .real => .fromNanoseconds(@as(i96, real_ms.load(.seq_cst)) * std.time.ns_per_ms),
                else => base.vtable.now(userdata, clock),
            };
        }

        fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            if (@intFromPtr(ptr) == watched.load(.seq_cst) and timeout == .duration and timeout.duration.clock == .awake) {
                if (@atomicLoad(u32, ptr, .acquire) != expected) return;
                const step = polls.fetchAdd(1, .seq_cst) + 1;
                if (step == 1) _ = real_ms.fetchAdd(jump_delta_ms.load(.seq_cst), .seq_cst);
                const advance: i64 = @intCast(@divTrunc(timeout.duration.raw.nanoseconds, std.time.ns_per_ms));
                _ = awake_ms.fetchAdd(advance, .seq_cst);
                return;
            }
            return base.vtable.futexWait(userdata, ptr, expected, timeout);
        }
    };

    defer HeldStart.clear();
    const alloc = std.testing.allocator;
    var clock = JumpClock.install();
    defer clock.deinit();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = &fixture, .run_fn = MailboxFixture.run });
    runtime.report_sink = .{ .context = &fixture, .post_fn = MailboxFixture.post };
    defer runtime.deinit();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    HeldStart.arm();
    defer {
        JumpClock.watched.store(0, .seq_cst);
        JumpClock.virtual_now.store(false, .seq_cst);
        HeldStart.release();
        fixture.release.set(io_mod.getIo());
        // Cleanup-only wait in defer; assertions above already failed on early return.
        waitUntilQuiet(runtime) catch {};
    }
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "working" } }, "call-0", null);
    try HeldStart.waitHeld();

    // 1. start_wait ignores a +1_000_000 ms wall-clock jump (3 recheck slices of 50 ms).
    start_test_controls.test_wait_limit_ms = 150;
    defer start_test_controls.test_wait_limit_ms = null;
    JumpClock.virtual_now.store(true, .seq_cst);
    JumpClock.watched.store(@intFromPtr(&runtime.managed.start_changes.raw), .seq_cst);
    JumpClock.jump_delta_ms.store(1_000_000, .seq_cst);
    var cancel = std.atomic.Value(bool).init(false);
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "queued" } });
    defer request.deinit(alloc);
    _ = try runtime.executeManaged(arena, &request, .{
        .caller_id = runtime.root_id,
        .invocation_id = "call-1",
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .cancel_flag = &cancel,
    });
    JumpClock.watched.store(0, .seq_cst);
    try std.testing.expectEqual(@as(usize, 3), JumpClock.polls.load(.seq_cst));
    try std.testing.expectEqual(@as(i64, 150), JumpClock.awake_ms.load(.seq_cst));

    // 2. statusOf elapsed time uses awake clock (5s, not 1m0s after a +60s wall-clock jump).
    const child_id = try reviewerId(runtime, arena);
    JumpClock.real_ms.store(1_700_000_000_000, .seq_cst);
    JumpClock.awake_ms.store(0, .seq_cst);
    runtime.noteChildCall(child_id, "tc-1", "read_file");
    JumpClock.real_ms.store(1_700_000_060_000, .seq_cst);
    JumpClock.awake_ms.store(5_000, .seq_cst);
    const status = try runtime.statusOf(alloc, null);
    defer alloc.free(status.body);
    try expectBodyHas(status.body, ", in read_file for 5s");
}

test "statusOf includes tool call counts while working and after a call ends" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();

    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "work" } }, "call-1", null);
    try waitForRuns(&fixture, 1);
    defer {
        fixture.release.set(io_mod.getIo());
        // Cleanup-only wait in defer; assertions above already failed on early return.
        waitUntilQuiet(runtime) catch {};
    }
    const child_id = try reviewerId(runtime, arena);

    const initial = try runtime.statusOf(alloc, "reviewer");
    defer alloc.free(initial.body);
    try expectBodyHas(initial.body, "reviewer: working, reports final");

    const now_ms = io_mod.awakeMilliTimestamp();
    runtime.managed.noteCall(child_id, "tc-1", "read_file", now_ms - 5 * std.time.ms_per_s);
    const during = try runtime.statusOf(alloc, "reviewer");
    defer alloc.free(during.body);
    try expectBodyHas(during.body, ", in read_file for ");
    try expectBodyHas(during.body, ", 1 tool call, reports final");

    runtime.managed.noteCall(child_id, "tc-1", null, now_ms);
    const after_one = try runtime.statusOf(alloc, "reviewer");
    defer alloc.free(after_one.body);
    try expectBodyHas(after_one.body, "reviewer: working, 1 tool call, reports final");

    runtime.managed.noteCall(child_id, "tc-2", "grep_files", now_ms);
    const during_two = try runtime.statusOf(alloc, "reviewer");
    defer alloc.free(during_two.body);
    try expectBodyHas(during_two.body, ", in grep_files for ");
    try expectBodyHas(during_two.body, ", 2 tool calls, reports final");
}

test "statusOf reports live turn phase, step elapsed, and hides activity while awaiting approval" {
    const NowClock = struct {
        previous: ?std.Io,
        var vtable: std.Io.VTable = undefined;
        var base: std.Io = undefined;
        var real_ms: std.atomic.Value(i64) = .init(0);
        var awake_ms: std.atomic.Value(i64) = .init(0);
        var virtual_now: std.atomic.Value(bool) = .init(false);

        fn install() @This() {
            base = io_mod.getIo();
            vtable = base.vtable.*;
            vtable.now = now;
            real_ms.store(1_700_000_000_000, .seq_cst);
            awake_ms.store(0, .seq_cst);
            virtual_now.store(false, .seq_cst);
            return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
        }

        fn deinit(self: *@This()) void {
            io_mod.restoreIoForTest(self.previous);
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (!virtual_now.load(.seq_cst)) return base.vtable.now(userdata, clock);
            return switch (clock) {
                .awake => .fromNanoseconds(@as(i96, awake_ms.load(.seq_cst)) * std.time.ns_per_ms),
                .real => .fromNanoseconds(@as(i96, real_ms.load(.seq_cst)) * std.time.ns_per_ms),
                else => base.vtable.now(userdata, clock),
            };
        }
    };

    const alloc = std.testing.allocator;
    {
        var clock = NowClock.install();
        defer clock.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();

        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "work" } }, "call-1", null);
        try waitForRuns(&fixture, 1);
        defer {
            NowClock.virtual_now.store(false, .seq_cst);
            fixture.release.set(io_mod.getIo());
            // Cleanup-only wait in defer; assertions above already failed on early return.
            waitUntilQuiet(runtime) catch {};
        }
        const child_id = try reviewerId(runtime, arena);
        NowClock.virtual_now.store(true, .seq_cst);

        runtime.noteChildPhase(child_id, 1, .working);
        NowClock.real_ms.store(1_700_000_090_000, .seq_cst);
        NowClock.awake_ms.store(12_000, .seq_cst);
        const working = try runtime.statusOf(alloc, "reviewer");
        defer alloc.free(working.body);
        try expectBodyHas(working.body, "reviewer: working, step 1 for 12s, reports final");

        runtime.noteChildPhase(child_id, 1, .thinking);
        NowClock.awake_ms.store(19_000, .seq_cst);
        const thinking = try runtime.statusOf(alloc, "reviewer");
        defer alloc.free(thinking.body);
        try expectBodyHas(thinking.body, "reviewer: working, thinking for 7s, step 1, reports final");

        runtime.noteChildPhase(child_id, 1, .generating);
        NowClock.awake_ms.store(23_000, .seq_cst);
        const generating = try runtime.statusOf(alloc, "reviewer");
        defer alloc.free(generating.body);
        try expectBodyHas(generating.body, "reviewer: working, responding for 4s, step 1, reports final");

        runtime.noteChildPhase(child_id, 1, .waiting_for_subagent);
        NowClock.awake_ms.store(25_000, .seq_cst);
        const waiting = try runtime.statusOf(alloc, "reviewer");
        defer alloc.free(waiting.body);
        try expectBodyHas(waiting.body, "reviewer: working, waiting for subagent for 2s, step 1, reports final");

        runtime.noteChildPhase(child_id, 2, .running);
        NowClock.awake_ms.store(28_000, .seq_cst);
        const running = try runtime.statusOf(alloc, "reviewer");
        defer alloc.free(running.body);
        try expectBodyHas(running.body, "reviewer: working, step 2 for 3s, reports final");

        runtime.noteChildCall(child_id, "tc-1", "read_file");
        NowClock.awake_ms.store(33_000, .seq_cst);
        const in_call = try runtime.statusOf(alloc, "reviewer");
        defer alloc.free(in_call.body);
        try expectBodyHas(in_call.body, "reviewer: working, in read_file for 5s, step 2, 1 tool call, reports final");
    }

    var host: HostedAskHost = undefined;
    try host.init(.permission);
    defer host.deinit();
    _ = try callTool(host.runtime, host.arena(), .{ .message = .{ .agent = "reviewer", .message = "ask" } }, "call-1", null);
    try waitForBlockedOnUser(&host.hosted);
    const child_id = try reviewerId(host.runtime, host.arena());
    host.runtime.noteChildPhase(child_id, 1, .thinking);
    const approval = try host.runtime.statusOf(alloc, "reviewer");
    defer alloc.free(approval.body);
    try expectBodyHas(approval.body, "reviewer: waiting for an approval, reports final");
}

fn childPrefsForTest(parent: *child_state.TestParent, child_id: []const u8) !session_codec.DurableSessionPreferences {
    return parent.store.childPreferences(std.testing.allocator, child_id);
}
fn saveChoiceForTest(
    parent: *child_state.TestParent,
    child_id: []const u8,
    preferences: session_codec.DurableSessionPreferences,
    choice: ChildChoice,
) !void {
    const child = try session_adapter.Session.openChild(std.testing.allocator, &parent.store, parent.parent.id(), child_id, parent.home, parent.seed(""));
    defer child.close();
    try child.setPreferencesWithChildChoice(preferences, choice);
}
fn readChoiceForTest(parent: *child_state.TestParent, child_id: []const u8) !ChildChoice {
    return parent.store.childChoices(child_id);
}
test "an idle subagent's message starts its work with the new model and effort, and a later plain message keeps them" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const first = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "idle-1", null);
    try std.testing.expect(std.mem.find(u8, first, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    var prefs = try childPrefsForTest(&parent, child_id);
    defer prefs.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-a", prefs.model);
    try std.testing.expect(prefs.effort.eql(.literal("low")));
    try std.testing.expectEqual(@as(usize, 1), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[0].model);
    try std.testing.expect(fixture.admissions.items[0].effort.eql(.literal("low")));
    const second = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "idle-2", null);
    try std.testing.expect(std.mem.find(u8, second, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    var prefs2 = try childPrefsForTest(&parent, child_id);
    defer prefs2.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-a", prefs2.model);
    try std.testing.expect(prefs2.effort.eql(.literal("high")));
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
    const third = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three", .model = "openai/model-b" } }, "idle-3", null);
    try std.testing.expect(std.mem.find(u8, third, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    var prefs3 = try childPrefsForTest(&parent, child_id);
    defer prefs3.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-b", prefs3.model);
    try std.testing.expect(prefs3.effort.eql(.literal("high")));
    try std.testing.expectEqualStrings("openai/model-b", fixture.admissions.items[2].model);
    try std.testing.expect(fixture.admissions.items[2].effort.eql(.literal("high")));
}
test "a message whose start fails leaves the subagent's old settings" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "fail-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    start_test_controls.test_fail_spawn = true;
    defer start_test_controls.test_fail_spawn = false;
    const failed = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b" } }, "fail-2", null);
    start_test_controls.test_fail_spawn = false;
    try std.testing.expect(std.mem.find(u8, failed, "\"ok\":false") != null);
    try std.testing.expect(std.mem.find(u8, failed, "\"error_code\":\"start_failed\"") != null);
    var prefs = try childPrefsForTest(&parent, child_id);
    defer prefs.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-a", prefs.model);
    try std.testing.expect(prefs.effort.eql(.literal("low")));
    const again = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three" } }, "fail-3", null);
    try std.testing.expect(std.mem.find(u8, again, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("low")));
}
test "two waiting messages merge their settings for each field and the running work keeps the old ones" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "merge-1", null);
    try waitForRuns(&fixture, 1);
    const queued_model = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b" } }, "merge-2", null);
    try std.testing.expect(std.mem.find(u8, queued_model, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, queued_model, "OpenAI") == null);
    const queued_effort = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three", .effort = "high" } }, "merge-3", null);
    try std.testing.expect(std.mem.find(u8, queued_effort, "\"ok\":true") != null);
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[0].model);
    try std.testing.expect(fixture.admissions.items[0].effort.eql(.literal("low")));
    try std.testing.expectEqualStrings("openai/model-b", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
}
test "a message to a starting child keeps the settings the start has not written yet" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        first_model: ?[]const u8,
        first_effort: ?[]const u8,
        second_model: ?[]const u8,
        second_effort: ?[]const u8,
        first_want_model: []const u8,
        second_want_model: []const u8,
        want: []const u8,
        want_effort: types.ReasoningEffort,
    }{
        .{ .first_model = "openai/model-a", .first_effort = "low", .second_model = null, .second_effort = "high", .first_want_model = "openai/model-a", .second_want_model = "openai/model-a", .want = "openai/model-a with effort high", .want_effort = .literal("high") },
        .{ .first_model = null, .first_effort = "high", .second_model = "openai/model-b", .second_effort = null, .first_want_model = "test", .second_want_model = "openai/model-b", .want = "openai/model-b with effort high", .want_effort = .literal("high") },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{};
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "seed" } }, "seed", null);
        try waitUntilQuiet(runtime);
        HeldStart.arm();
        defer HeldStart.clear();
        defer HeldStart.release();
        _ = try callTool(runtime, arena, .{ .message = .{
            .agent = "reviewer",
            .message = "one",
            .model = case.first_model,
            .effort = case.first_effort,
        } }, "start-1", null);
        try HeldStart.waitHeld();
        start_test_controls.test_wait_limit_ms = 50;
        defer start_test_controls.test_wait_limit_ms = null;
        const second = callTool(runtime, arena, .{ .message = .{
            .agent = "reviewer",
            .message = "two",
            .model = case.second_model,
            .effort = case.second_effort,
        } }, "start-2", null) catch |err| {
            std.debug.print("second message failed: {s}\n", .{@errorName(err)});
            return err;
        };
        if (std.mem.find(u8, second, case.want) == null) {
            std.debug.print("wanted \"{s}\" in reply: {s}\n", .{ case.want, second });
            return error.ReplyKeptOldSettings;
        }
        HeldStart.release();
        try waitUntilQuiet(runtime);
        try std.testing.expectEqual(@as(usize, 3), fixture.admissions.items.len);
        try std.testing.expectEqualStrings(case.first_want_model, fixture.admissions.items[1].model);
        try std.testing.expectEqualStrings(case.second_want_model, fixture.admissions.items[2].model);
        try std.testing.expect(fixture.admissions.items[2].effort.eql(case.want_effort));
    }
}
test "a message to a starting child lets a newer joined setting win over the work's" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "seed" } }, "seed", null);
    try waitUntilQuiet(runtime);
    HeldStart.arm();
    defer HeldStart.clear();
    defer HeldStart.release();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-b" } }, "start-1", null);
    try HeldStart.waitHeld();
    const child_id = try reviewerId(runtime, arena);
    runtime.managed.restoreJoinedSettings(child_id, .{ .model = try alloc.dupe(u8, "openai/model-stale"), .effort = .literal("high") });
    start_test_controls.test_wait_limit_ms = 50;
    defer start_test_controls.test_wait_limit_ms = null;
    const second = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "low" } }, "start-2", null);
    if (std.mem.find(u8, second, "openai/model-stale with effort low") == null) {
        std.debug.print("wanted the joined model in reply: {s}\n", .{second});
        return error.ReplyKeptOldSettings;
    }
    runtime.managed.forgetJoinedSettings(child_id);
    HeldStart.release();
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 3), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-b", fixture.admissions.items[1].model);
    try std.testing.expectEqualStrings("openai/model-b", fixture.admissions.items[2].model);
    try std.testing.expect(fixture.admissions.items[2].effort.eql(.literal("low")));
}
test "a message that joins a running turn keeps the current settings and gives them to the next work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "join-1", null);
    try waitForRuns(&fixture, 1);
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "join-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, joined, "On its next turn it uses openai/model-a with effort high") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[0].model);
    try std.testing.expect(fixture.admissions.items[0].effort.eql(.literal("low")));
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    const later = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three" } }, "join-3", null);
    try std.testing.expect(std.mem.find(u8, later, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
}
test "a dropped waiting message takes its settings with it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "drop-1", null);
    try waitForRuns(&fixture, 1);
    const queued = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b", .effort = "high" } }, "drop-2", null);
    try std.testing.expect(std.mem.find(u8, queued, "\"ok\":true") != null);
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "drop-stop", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    fixture.hold = false;
    const later = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three" } }, "drop-3", null);
    try std.testing.expect(std.mem.find(u8, later, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("low")));
}
test "a stopped turn keeps a joined message's settings and a closed child forgets them" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "stop-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "stop-2", null);
    _ = try callTool(runtime, arena, .{ .stop = .{ .agent = "reviewer" } }, "stop-call", null);
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    var kept = (try runtime.managed.peekJoinedSettings(alloc, child_id)).?;
    defer kept.deinit(alloc);
    try std.testing.expect(kept.effort.?.eql(.literal("high")));
    _ = try callTool(runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "close-call", null);
    try waitUntilClosed(runtime, child_id);
    try std.testing.expect((try runtime.managed.peekJoinedSettings(alloc, child_id)) == null);
}
test "a refused message changes no settings" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "refuse-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    try parent.tmp.dir.createDirPath(io_mod.getIo(), ".fx/agents/other");
    var profile_file = try parent.tmp.dir.createFile(io_mod.getIo(), ".fx/agents/other/profile.json", .{});
    defer profile_file.close(io_mod.getIo());
    try profile_file.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Other\", \"tools\": [\"read_file\"]}");
    const refused = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b", .effort = "high", .profile = "other" } }, "refuse-2", null);
    try std.testing.expect(std.mem.find(u8, refused, "\"ok\":false") != null);
    try std.testing.expect(std.mem.find(u8, refused, "\"error_code\":\"override_after_create\"") != null);
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    const later = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three" } }, "refuse-3", null);
    try std.testing.expect(std.mem.find(u8, later, "\"ok\":true") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("low")));
    var prefs = try childPrefsForTest(&parent, child_id);
    defer prefs.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-a", prefs.model);
    try std.testing.expect(prefs.effort.eql(.literal("low")));
}
test "a person's saved model or effort choice wins for its field after the session opens again" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "choice-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    try saveChoiceForTest(&parent, child_id, .{
        .provider = .gateway,
        .model = @constCast("openai/person-model"),
        .effort = .literal("low"),
        .fast_mode = false,
        .ultrafast_mode = false,
    }, .{ .model_by_person = true, .effort_by_person = false });
    const saved_model = try readChoiceForTest(&parent, child_id);
    try std.testing.expect(saved_model.model_by_person and !saved_model.effort_by_person);
    const model_kept = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/msg-model", .effort = "high" } }, "choice-2", null);
    try std.testing.expect(std.mem.find(u8, model_kept, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, model_kept, "The person chose the model, so it stays.") != null);
    try waitUntilQuiet(runtime);
    var prefs = try childPrefsForTest(&parent, child_id);
    defer prefs.deinit(alloc);
    try std.testing.expectEqualStrings("openai/person-model", prefs.model);
    try std.testing.expect(prefs.effort.eql(.literal("high")));
    try std.testing.expectEqualStrings("openai/person-model", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
    try saveChoiceForTest(&parent, child_id, .{
        .provider = .gateway,
        .model = @constCast("openai/person-model"),
        .effort = .literal("high"),
        .fast_mode = false,
        .ultrafast_mode = false,
    }, .{ .model_by_person = false, .effort_by_person = true });
    const saved_effort = try readChoiceForTest(&parent, child_id);
    try std.testing.expect(!saved_effort.model_by_person and saved_effort.effort_by_person);
    const effort_kept = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three", .model = "openai/msg-model-2", .effort = "low" } }, "choice-3", null);
    try std.testing.expect(std.mem.find(u8, effort_kept, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, effort_kept, "The person chose the effort, so it stays.") != null);
    try waitUntilQuiet(runtime);
    var prefs2 = try childPrefsForTest(&parent, child_id);
    defer prefs2.deinit(alloc);
    try std.testing.expectEqualStrings("openai/msg-model-2", prefs2.model);
    try std.testing.expect(prefs2.effort.eql(.literal("high")));
    try std.testing.expectEqualStrings("openai/msg-model-2", fixture.admissions.items[2].model);
    try std.testing.expect(fixture.admissions.items[2].effort.eql(.literal("high")));
}
test "a new model clears fast and ultrafast" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const options = ExecuteOptions{
        .caller_id = parent.parent.id(),
        .invocation_id = "speed-1",
        .defaults = .{
            .provider = .gateway,
            .model = "openai/model-a",
            .effort = .auto,
            .fast_mode = true,
            .ultrafast_mode = true,
            .conversation_language = session.ConversationLanguage.literal("en"),
        },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    };
    var first = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } });
    defer first.deinit(alloc);
    const first_result = try runtime.executeManaged(arena, &first, options);
    try std.testing.expect(first_result.success);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    var before = try childPrefsForTest(&parent, child_id);
    defer before.deinit(alloc);
    try std.testing.expect(before.fast_mode);
    try std.testing.expect(before.ultrafast_mode);
    var second = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b" } });
    defer second.deinit(alloc);
    var second_options = options;
    second_options.invocation_id = "speed-2";
    const second_result = try runtime.executeManaged(arena, &second, second_options);
    try std.testing.expect(second_result.success);
    try waitUntilQuiet(runtime);
    var after = try childPrefsForTest(&parent, child_id);
    defer after.deinit(alloc);
    try std.testing.expect(!after.fast_mode);
    try std.testing.expect(!after.ultrafast_mode);
    try std.testing.expect(!fixture.admissions.items[1].fast_mode);
    try std.testing.expect(!fixture.admissions.items[1].ultrafast_mode);
}
test "an effort the model does not list gives the nearest one, and the reply names it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const Capabilities = struct {
        fn resolve(_: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            if (!std.mem.eql(u8, model, "openai/model-b")) return .{};
            return .{
                .catalog_listed = true,
                .supports_reasoning = true,
                .reasoning_efforts = .fromSlice(&.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") }),
            };
        }
    };
    var cap_ctx: u8 = 0;
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "nearest-1", null);
    try waitUntilQuiet(runtime);
    var req = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b", .effort = "xhigh" } });
    defer req.deinit(alloc);
    const result = try runtime.executeManaged(arena, &req, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "nearest-2",
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_capability_resolver = .{ .ctx = &cap_ctx, .resolve_fn = Capabilities.resolve },
    });
    try std.testing.expect(result.success);
    try std.testing.expect(std.mem.find(u8, result.body, "It now uses openai/model-b with effort high, starting now.") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqualStrings("openai/model-b", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("xhigh")));
}
test "a child on another provider does not check a message model against the caller's catalog" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{ .catalog = &codex_catalog };
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const first = try executeOverrideMessage(arena, alloc, runtime, &parent, &fixture, .codex, "gpt-5.4-mini", "cross-1");
    try std.testing.expect(first.success);
    try waitUntilQuiet(runtime);
    const gateway_catalog = [_][]const u8{"openai/other"};
    fixture.catalog = &gateway_catalog;
    const second = try executeOverrideMessage(arena, alloc, runtime, &parent, &fixture, .gateway, "codex-only-model", "cross-2");
    try std.testing.expect(second.success);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs);
    try std.testing.expectEqualStrings("codex-only-model", fixture.observed_model.?);
}
test "an unknown or ambiguous model on an existing child gives advice without the parent's model" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const first = try executeOverrideMessage(arena, alloc, runtime, &parent, &fixture, .gateway, "openai/gpt-5.6-terra-fast", "advice-1");
    try std.testing.expect(first.success);
    try waitUntilQuiet(runtime);
    const unknown = try executeOverrideMessage(arena, alloc, runtime, &parent, &fixture, .gateway, "skldjf", "advice-2");
    try std.testing.expect(!unknown.success);
    try std.testing.expect(std.mem.find(u8, unknown.body, "\"error_code\":\"unknown_model\"") != null);
    try std.testing.expect(std.mem.find(u8, unknown.body, "send the message again with one of them") != null);
    try std.testing.expect(std.mem.find(u8, unknown.body, "inherit") == null);
    const ambiguous = try executeOverrideMessage(arena, alloc, runtime, &parent, &fixture, .gateway, "terra", "advice-3");
    try std.testing.expect(!ambiguous.success);
    try std.testing.expect(std.mem.find(u8, ambiguous.body, "\"error_code\":\"ambiguous_model\"") != null);
    try std.testing.expect(std.mem.find(u8, ambiguous.body, "Send the message again with an exact catalog model ID") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
}
const EffortCatalog = struct {
    fn resolve(_: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
        if (!std.mem.eql(u8, model, "openai/model-b")) return .{};
        return .{
            .catalog_listed = true,
            .supports_reasoning = true,
            .reasoning_efforts = .fromSlice(&.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") }),
        };
    }
};
var effort_catalog_ctx: u8 = 0;
fn executeWithEffort(
    alloc: Allocator,
    arena: Allocator,
    runtime: *Runtime,
    parent: *child_state.TestParent,
    agent: []const u8,
    message: []const u8,
    model: ?[]const u8,
    effort: ?[]const u8,
    invocation_id: []const u8,
) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = agent, .message = message, .model = model, .effort = effort } });
    defer request.deinit(alloc);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_capability_resolver = .{ .ctx = &effort_catalog_ctx, .resolve_fn = EffortCatalog.resolve },
    });
}
fn damageLastPrefs(parent: *child_state.TestParent, child_id: []const u8) !void {
    const io = io_mod.getIo();
    const path = try std.testing.allocator.print(".fx/sessions/v2/{s}/log.jsonl", .{child_id});
    defer std.testing.allocator.free(path);
    const bytes = try parent.tmp.dir.readFileAlloc(io, path, std.testing.allocator, .limited(1 << 24));
    defer std.testing.allocator.free(bytes);
    const marker = "\"key\":\"prefs\"";
    const at = std.mem.findLast(u8, bytes, marker) orelse return error.TestUnexpectedResult;
    const line_start = (std.mem.findScalarLast(u8, bytes[0..at], '\n') orelse 0) + @as(usize, if (at > 0 and bytes[0] == '{') 0 else 0);
    const start = if (std.mem.findScalarLast(u8, bytes[0..at], '\n')) |nl| nl + 1 else 0;
    _ = line_start;
    bytes[start + 2] ^= 0x01;
    try parent.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}
const CloseAfterLookup = struct {
    fn run(runtime: *Runtime, child_id: []const u8) void {
        _ = runtime.closeChild(child_id, .parent) catch null;
    }
};
test "settings are added after every old reply" {
    const alloc = std.testing.allocator;
    // Started (existing idle) with the never rule keeps its exact old reply.
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{};
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p1-ready-1", null);
        try waitUntilQuiet(runtime);
        const reply = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high", .report = "never" } }, "p1-ready-2", null);
        const old = "Sent to reviewer, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report rule is never, so only a failure reports back; call status when you need to know where it stands.";
        const settings = "It now uses openai/model-a with effort high, starting now.";
        const old_at = std.mem.find(u8, reply, old) orelse return error.TestUnexpectedResult;
        const settings_at = std.mem.find(u8, reply, settings) orelse return error.TestUnexpectedResult;
        try std.testing.expect(settings_at > old_at + old.len);
        try waitUntilQuiet(runtime);
    }
    // Joined the running turn keeps the old feedback reply.
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p1-join-1", null);
        try waitForRuns(&fixture, 1);
        const reply = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "p1-join-2", null);
        try std.testing.expect(std.mem.find(u8, reply, "\"ok\":true") != null);
        const joined_queued = "Sent into the subagent's running turn. Its report arrives on its own when its work ends. On its next turn it uses openai/model-a with effort high. This turn keeps its current settings.";
        const joined_applied = "The subagent took the message into its running turn. This is not its report. On its next turn it uses openai/model-a with effort high. This turn keeps its current settings.";
        try std.testing.expect(std.mem.find(u8, reply, joined_queued) != null or std.mem.find(u8, reply, joined_applied) != null);
        fixture.hold = false;
        fixture.release.set(io_mod.getIo());
        try waitUntilQuiet(runtime);
    }
    // Waiting behind a busy turn keeps the old queued reply.
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p1-wait-1", null);
        try waitForRuns(&fixture, 1);
        const reply = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "p1-wait-2", null);
        const waiting = "reviewer is busy, so the message waits and starts its next turn. Its report arrives on its own. On its next turn it uses openai/model-a with effort high. This turn keeps its current settings.";
        try std.testing.expect(std.mem.find(u8, reply, waiting) != null);
        fixture.hold = false;
        fixture.release.set(io_mod.getIo());
        try waitUntilQuiet(runtime);
    }
}
test "a new subagent keeps main's reply and has no settings on its work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const reply = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p2-1", null);
    const expected = "Sent to reviewer, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.";
    try std.testing.expect(std.mem.find(u8, reply, expected) != null);
    try std.testing.expect(std.mem.find(u8, reply, "It now uses") == null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    var reg = try runtime.managed.state_store.load(alloc);
    defer reg.deinit(alloc);
    const child = reg.findById(child_id).?;
    try std.testing.expect(child.active.?.settings == null);
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}
test "reply settings merge saved, joined, waiting and clamp for the final model" {
    const alloc = std.testing.allocator;
    // Waiting messages: model from an earlier waiting message, effort from this one, clamped for the new model.
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p3a-1", null);
        try waitForRuns(&fixture, 1);
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b" } }, "p3a-2", null);
        const result = try executeWithEffort(alloc, arena, runtime, &parent, "reviewer", "three", null, "xhigh", "p3a-3");
        try std.testing.expect(result.success);
        try std.testing.expect(std.mem.find(u8, result.body, "On its next turn it uses openai/model-b with effort high.") != null);
        fixture.hold = false;
        fixture.release.set(io_mod.getIo());
        try waitUntilQuiet(runtime);
    }
    // A message that changes only the model names the old effort clamped for the new model.
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{};
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "xhigh" } }, "p3b-1", null);
        try waitUntilQuiet(runtime);
        const result = try executeWithEffort(alloc, arena, runtime, &parent, "reviewer", "two", "openai/model-b", null, "p3b-2");
        try std.testing.expect(result.success);
        try std.testing.expect(std.mem.find(u8, result.body, "It now uses openai/model-b with effort high, starting now.") != null);
        try waitUntilQuiet(runtime);
    }
}
test "a child log read error is returned, not guessed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p4-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    try damageLastPrefs(&parent, child_id);
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b" } });
    defer request.deinit(alloc);
    try std.testing.expectError(error.InvalidSessionFormat, runtime.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "p4-2",
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    }));
}
test "a child choice log read error is returned, not guessed" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p4b-1", null);
    try waitUntilQuiet(runtime);
    session_adapter.Store.test_choice_error = error.Io;
    defer session_adapter.Store.test_choice_error = null;
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } });
    defer request.deinit(alloc);
    try std.testing.expectError(error.Io, runtime.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = "p4b-2",
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    }));
}
test "a message without settings does not read the choice log" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p5-1", null);
    try waitUntilQuiet(runtime);
    const before = session_adapter.Store.test_choice_reads;
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two" } }, "p5-2", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(before, session_adapter.Store.test_choice_reads);
    const before_settings = session_adapter.Store.test_choice_reads;
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three", .effort = "high" } }, "p5-3", null);
    try waitUntilQuiet(runtime);
    try std.testing.expect(session_adapter.Store.test_choice_reads > before_settings);
}
test "closing by parent or person removes joined settings" {
    const alloc = std.testing.allocator;
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        defer fixture.release.set(io_mod.getIo());
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p6a-1", null);
        try waitForRuns(&fixture, 1);
        const child_id = try reviewerId(runtime, arena);
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "p6a-2", null);
        const closed = (try runtime.closeChild(child_id, .parent)).?;
        try std.testing.expect(closed.stopped);
        try std.testing.expect((try runtime.managed.peekJoinedSettings(alloc, child_id)) == null);
        fixture.hold = false;
        fixture.release.set(io_mod.getIo());
        try waitUntilQuiet(runtime);
    }
    {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
        defer fixture.deinit();
        defer fixture.release.set(io_mod.getIo());
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        defer runtime.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "p6b-1", null);
        try waitForRuns(&fixture, 1);
        const child_id = try reviewerId(runtime, arena);
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "p6b-2", null);
        try std.testing.expect((try runtime.managed.peekJoinedSettings(alloc, child_id)) != null);
        _ = (try runtime.closeChild(child_id, .user)).?;
        try std.testing.expect((try runtime.managed.peekJoinedSettings(alloc, child_id)) == null);
        fixture.hold = false;
        fixture.release.set(io_mod.getIo());
        try waitUntilQuiet(runtime);
    }
}
test "a child closed between lookup and admission starts anew with its profile" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const io = io_mod.getIo();
    try parent.tmp.dir.createDirPath(io, ".fx/agents/worker");
    var profile_file = try parent.tmp.dir.createFile(io, ".fx/agents/worker/profile.json", .{});
    defer profile_file.close(io);
    try profile_file.writeStreamingAll(io, "{\"description\": \"Worker\", \"model\": \"openai/profile-model\", \"effort\": \"high\", \"permission_mode\": \"ask\", \"tools\": [\"read_file\"]}");
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "old" } }, "p7-1", null);
    try waitUntilQuiet(runtime);
    const old_id = try alloc.dupe(u8, try reviewerId(runtime, arena));
    defer alloc.free(old_id);
    test_after_existing_lookup = CloseAfterLookup.run;
    defer test_after_existing_lookup = null;
    const reply = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "new", .profile = "worker" } }, "p7-2", null);
    try std.testing.expect(std.mem.find(u8, reply, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, reply, "Sent to reviewer, which works on it now.") != null);
    try std.testing.expect(std.mem.find(u8, reply, "It now uses") == null);
    try waitUntilQuiet(runtime);
    const new_id = try reviewerId(runtime, arena);
    try std.testing.expect(!std.mem.eql(u8, old_id, new_id));
    var reg = try runtime.managed.state_store.load(alloc);
    defer reg.deinit(alloc);
    const child = reg.findById(new_id).?;
    try std.testing.expectEqualStrings("worker", child.profile.?);
    try std.testing.expect(child.started_with != null);
    var prefs = try childPrefsForTest(&parent, new_id);
    defer prefs.deinit(alloc);
    try std.testing.expectEqualStrings("openai/profile-model", prefs.model);
    try std.testing.expect(prefs.effort.eql(.literal("high")));
}
const WishCatalog = struct {
    fn resolve(_: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
        if (!std.mem.eql(u8, model, "openai/model-b")) return .{};
        return .{
            .catalog_listed = true,
            .supports_reasoning = true,
            .reasoning_efforts = .fromSlice(&.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") }),
        };
    }
};
var wish_catalog_ctx: u8 = 0;
fn executeWithWishCatalog(
    alloc: Allocator,
    arena: Allocator,
    runtime: *Runtime,
    parent: *child_state.TestParent,
    message: []const u8,
    model: ?[]const u8,
    effort: ?[]const u8,
    invocation_id: []const u8,
) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = message, .model = model, .effort = effort } });
    defer request.deinit(alloc);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = parent.parent.id(),
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_capability_resolver = .{ .ctx = &wish_catalog_ctx, .resolve_fn = WishCatalog.resolve },
    });
}
test "a saved effort wish stays across a model that lacks it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "a1-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    const to_b = try executeWithWishCatalog(alloc, arena, runtime, &parent, "two", "openai/model-b", "max", "a1-2");
    try std.testing.expect(to_b.success);
    try std.testing.expect(std.mem.find(u8, to_b.body, "It now uses openai/model-b with effort high, starting now.") != null);
    try waitUntilQuiet(runtime);
    var prefs_b = try childPrefsForTest(&parent, child_id);
    defer prefs_b.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-b", prefs_b.model);
    try std.testing.expect(prefs_b.effort.eql(.literal("max")));
    const to_a = try executeWithWishCatalog(alloc, arena, runtime, &parent, "three", "openai/model-a", null, "a1-3");
    try std.testing.expect(to_a.success);
    try std.testing.expect(std.mem.find(u8, to_a.body, "It now uses openai/model-a with effort max, starting now.") != null);
    try waitUntilQuiet(runtime);
    var prefs_a = try childPrefsForTest(&parent, child_id);
    defer prefs_a.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-a", prefs_a.model);
    try std.testing.expect(prefs_a.effort.eql(.literal("max")));
}
test "a person's max effort is lowered in the reply for a model without it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "a2-1", null);
    try waitUntilQuiet(runtime);
    const child_id = try reviewerId(runtime, arena);
    try saveChoiceForTest(&parent, child_id, .{
        .provider = .gateway,
        .model = @constCast("openai/model-a"),
        .effort = .literal("max"),
        .fast_mode = false,
        .ultrafast_mode = false,
    }, .{ .model_by_person = false, .effort_by_person = true });
    const reply = try executeWithWishCatalog(alloc, arena, runtime, &parent, "two", "openai/model-b", null, "a2-2");
    try std.testing.expect(reply.success);
    try std.testing.expect(std.mem.find(u8, reply.body, "It now uses openai/model-b with effort high, starting now.") != null);
    try waitUntilQuiet(runtime);
    var prefs = try childPrefsForTest(&parent, child_id);
    defer prefs.deinit(alloc);
    try std.testing.expectEqualStrings("openai/model-b", prefs.model);
    try std.testing.expect(prefs.effort.eql(.literal("max")));
}
const AfterSteer = struct {
    var fixture: ?*MailboxFixture = null;
    fn run(_: *Runtime, _: []const u8) void {
        const f = fixture.?;
        f.hold = false;
        f.release.set(io_mod.getIo());
        waitForRuns(f, 2) catch {};
    }
};
test "a turn that ends right after a join keeps the new settings for the next work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = false };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "b1-1", null);
    try waitForRuns(&fixture, 1);
    AfterSteer.fixture = &fixture;
    defer AfterSteer.fixture = null;
    test_after_steer = AfterSteer.run;
    defer test_after_steer = null;
    const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "b1-2", null);
    try std.testing.expect(std.mem.find(u8, joined, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, joined, "effort high") != null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
}
test "every allocation failure of a joining message sends it or keeps it whole" {
    const alloc = std.testing.allocator;
    var fail_at: usize = 0;
    var saw_success = false;
    var saw_failure = false;
    while (true) : (fail_at += 1) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
        defer fixture.deinit();
        const runtime = try mailboxRuntime(alloc, &fixture, &parent);
        var faulted: FaultedHost = undefined;
        faulted.install(runtime);
        defer faulted.deinit();
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "b2-1", null);
        try waitForRuns(&fixture, 1);
        const child_id = try alloc.dupe(u8, try reviewerId(runtime, arena));
        defer alloc.free(child_id);
        faulted.arm(fail_at);
        var call_arena_state = std.heap.ArenaAllocator.init(faulted.fault.allocator());
        const call_result = callTool(runtime, call_arena_state.allocator(), .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "b2-2", null);
        faulted.disarm();
        var body: ?[]const u8 = null;
        if (call_result) |text| {
            body = try arena.dupe(u8, text);
        } else |_| {}
        call_arena_state.deinit();
        const fired = faulted.fault.fired;
        fixture.hold = false;
        fixture.release.set(io_mod.getIo());
        waitUntilQuiet(runtime) catch {};
        if (!fired) break;
        if (body) |text| {
            if (std.mem.find(u8, text, "\"ok\":true") != null) {
                saw_success = true;
                var joined = (try runtime.managed.peekJoinedSettings(alloc, child_id)) orelse return error.TestUnexpectedResult;
                defer joined.deinit(alloc);
                try std.testing.expect(joined.effort.?.eql(.literal("high")));
            }
        } else saw_failure = true;
    }
    try std.testing.expect(saw_success);
    try std.testing.expect(saw_failure);
}
test "a work that fails before its first request keeps joined settings for the next work" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true };
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "c1-1", null);
    try waitForRuns(&fixture, 1);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "c1-2", null);
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    session_adapter.Store.test_choice_error = error.Io;
    defer session_adapter.Store.test_choice_error = null;
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three" } }, "c1-3", null);
    try waitUntilQuiet(runtime);
    session_adapter.Store.test_choice_error = null;
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "four" } }, "c1-4", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-a", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
}
const StartWaitHook = struct {
    var event: std.Io.Event = .unset;
    var calls: std.atomic.Value(u32) = .init(0);
    fn at(_: []const u8) void {
        if (calls.fetchAdd(1, .seq_cst) == 0) event.set(io_mod.getIo());
    }
    fn reset() void {
        event = .unset;
        calls.store(0, .seq_cst);
    }
};
const JoinCall = struct {
    runtime: *Runtime,
    arena: Allocator,
    body: ?[]const u8 = null,
    err: ?anyerror = null,
    fn run(self: *JoinCall) void {
        self.body = callTool(self.runtime, self.arena, .{ .message = .{ .agent = "reviewer", .message = "two", .model = "openai/model-b" } }, "c2-2", null) catch |err| {
            self.err = err;
            return;
        };
    }
};
test "two messages waiting for a starting child keep order and true replies" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    HeldStart.arm();
    defer HeldStart.clear();
    defer HeldStart.release();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "c2-1", null);
    try HeldStart.waitHeld();
    start_test_controls.test_wait_limit_ms = 200;
    defer start_test_controls.test_wait_limit_ms = null;
    start_test_controls.test_start_wait_begins = StartWaitHook.at;
    defer start_test_controls.test_start_wait_begins = null;
    StartWaitHook.reset();
    var thread_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer thread_arena_state.deinit();
    var join_call = JoinCall{ .runtime = runtime, .arena = thread_arena_state.allocator() };
    var thread = try TestThread.start(.none, JoinCall.run, .{&join_call});
    defer thread.end();
    StartWaitHook.event.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
    const third = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three", .effort = "high" } }, "c2-3", null);
    thread.join();
    try std.testing.expect(join_call.err == null);
    const second = join_call.body orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, second, "openai/model-b with effort low") != null);
    try std.testing.expect(std.mem.find(u8, third, "openai/model-b with effort high") != null);
    HeldStart.release();
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expectEqualStrings("openai/model-b", fixture.admissions.items[1].model);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
}
test "the profile race checks the profile model against the catalog" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const io = io_mod.getIo();
    try parent.tmp.dir.createDirPath(io, ".fx/agents/worker");
    var profile_file = try parent.tmp.dir.createFile(io, ".fx/agents/worker/profile.json", .{});
    defer profile_file.close(io);
    try profile_file.writeStreamingAll(io, "{\"description\": \"Worker\", \"model\": \"openai/missing-worker-model\", \"effort\": \"high\", \"permission_mode\": \"ask\", \"tools\": [\"read_file\"]}");
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    const options = ExecuteOptions{
        .caller_id = parent.parent.id(),
        .invocation_id = "d-1",
        .defaults = .{ .provider = .gateway, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = &fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    };
    var first = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "old" } });
    defer first.deinit(alloc);
    const first_result = try runtime.executeManaged(arena, &first, options);
    try std.testing.expect(first_result.success);
    try waitUntilQuiet(runtime);
    test_after_existing_lookup = CloseAfterLookup.run;
    defer test_after_existing_lookup = null;
    var second = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "new", .profile = "worker" } });
    defer second.deinit(alloc);
    var retry_options = options;
    retry_options.invocation_id = "d-2";
    const result = try runtime.executeManaged(arena, &second, retry_options);
    try std.testing.expect(!result.success);
    try std.testing.expect(std.mem.find(u8, result.body, "\"error_code\":\"unknown_model\"") != null);
}
test "a hosted run's admission uses joined settings and leaves them for the UI write" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted_worker = worker_runtime.WorkerRuntime{};
    defer hosted_worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true, .hosted = &hosted_worker };
    defer fixture.deinit();
    defer fixture.release.set(io_mod.getIo());
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "step4-join-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "step4-join-2", null);
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "three" } }, "step4-join-3", null);
    try waitUntilQuiet(runtime);
    try std.testing.expectEqual(@as(usize, 2), fixture.admissions.items.len);
    try std.testing.expect(fixture.admissions.items[1].effort.eql(.literal("high")));
    try std.testing.expect((try runtime.managed.peekJoinedSettings(alloc, child_id)) == null);
}
test "a typed turn's admission uses joined settings" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var hosted_worker = worker_runtime.WorkerRuntime{};
    defer hosted_worker.deinit(alloc);
    var fixture = MailboxFixture{ .hold = true, .steerable = true, .reads_steering = true, .hosted = &hosted_worker };
    defer fixture.deinit();
    defer fixture.release.set(io_mod.getIo());
    const runtime = try hostedMailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "one", .model = "openai/model-a", .effort = "low" } }, "step4-turn-1", null);
    try waitForRuns(&fixture, 1);
    const child_id = try reviewerId(runtime, arena);
    _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "two", .effort = "high" } }, "step4-turn-2", null);
    var admitted = try runtime.admitUserTurn(alloc, child_id, .ask);
    defer admitted.deinit(alloc);
    try std.testing.expect(admitted.admission.effort.eql(.literal("high")));
    fixture.hold = false;
    fixture.release.set(io_mod.getIo());
    try waitUntilQuiet(runtime);
}
test "non-root caller calling subagent wait is refused as not_owner without overwriting root waiter" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var fixture = MailboxFixture{};
    defer fixture.deinit();
    const runtime = try mailboxRuntime(alloc, &fixture, &parent);
    defer runtime.deinit();
    var root_worker: worker_runtime.WorkerRuntime = .{};
    defer root_worker.deinit(alloc);
    var child_worker: worker_runtime.WorkerRuntime = .{};
    defer child_worker.deinit(alloc);
    runtime.setWaiter(&root_worker);
    defer runtime.setWaiter(null);
    var request = try model_contract.validateRequest(alloc, .wait);
    defer request.deinit(alloc);
    const result = try runtime.executeManaged(arena, &request, .{
        .caller_id = "some-child",
        .invocation_id = "call-child-wait",
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .caller_worker = &child_worker,
    });
    try expectBodyHas(result.body, "\"caller_unavailable\"");
    try expectBodyHas(result.body, "Only the agent that started the subagents");
    try std.testing.expectEqual(@as(?*worker_runtime.WorkerRuntime, &root_worker), runtime.waiter);
}
