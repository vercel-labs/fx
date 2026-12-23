//! How fx-compactor asks a model for the summary: the conversation's own
//! model, with the least reasoning it accepts. If that call fails, refuses,
//! or returns nothing, the gateway tries once more with another model family,
//! with three exceptions: a request refused as too long goes to the same
//! model again smaller first, a request that never reached the provider ends
//! the summary, and a `private/` model's conversation never goes to another
//! model. A request right after the conversation instead keeps the agent's own
//! settings, reasoning too: the provider reuses its cache only for the same
//! settings. The caller of fx-compactor hands in the `ModelCaller` that
//! reaches them.

const std = @import("std");
const summarize = @import("summarize.zig");
const progress = @import("progress.zig");
const trace = @import("trace.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// A summary larger than this is not a summary; it only bounds memory.
const max_summary_bytes = 8 * 1024 * 1024;

/// Reaches the conversation's model, and other models through the same
/// provider and credential.
pub const ModelCaller = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// The conversation's model.
    model: []const u8,
    provider: model_provider.ProviderId,
    credential_source: ?types.CredentialSource,
    /// The caller can send a request right after the conversation, exactly
    /// as the agent was about to send it, so the provider can reuse what it
    /// cached of it.
    sends_after_conversation: bool = false,
    /// The model to retry the summary with when the conversation's model
    /// cannot write it, chosen by the caller, such as a model the same plan
    /// pays for. Null lets the compactor choose another model family.
    fallback_model: ?[]const u8 = null,
    /// The conversation's model writes its own compaction block over the
    /// conversation, and `compact_with_provider` asks for it. Null when it
    /// cannot (`vercel_model_policy.providerCompaction`).
    provider_compaction: ?model_capabilities.ProviderCompaction = null,
    /// Turns stay unchanged after the provider's block. False when the model
    /// drops the reasoning of what follows its block, so the block takes
    /// everything (`vercel_model_policy.keepsTurnsAfterBlock`).
    keeps_turns_after_block: bool = true,

    pub const VTable = struct {
        /// What `model` accepts.
        capabilities: *const fn (context: *anyopaque, model: []const u8) model_capabilities.Capabilities,
        /// Sends one request and waits for the whole reply.
        send: *const fn (context: *anyopaque, alloc: Allocator, call: Call) CallError!Reply,
        /// Sends the conversation, as the agent sent it, to its own model
        /// with the provider's compaction option, and waits for the block.
        compact_with_provider: ?*const fn (context: *anyopaque, alloc: Allocator, call: ProviderCall) CallError!ProviderReply = null,
        /// Whether a reply `model` wrote keeps its reasoning only after the
        /// exact messages it was written after, for any model whose replies
        /// the conversation holds. Null when the caller's provider has no
        /// such policy, so no reply's reasoning counts as bound.
        binds_reasoning: ?*const fn (context: *anyopaque, model: []const u8) bool = null,
    };

    /// The model's replies keep their reasoning only after the exact prefix
    /// they were written after, and its provider writes compaction blocks.
    /// fx's own summary keeps such a model's turns without their reasoning.
    pub fn bindsReasoning(self: ModelCaller) bool {
        return self.provider_compaction != null;
    }

    /// A reply `model` wrote keeps its reasoning only after the exact prefix
    /// it was written after, as `bindsReasoning` says for the conversation's
    /// own model.
    pub fn modelBindsReasoning(self: ModelCaller, reply_model: []const u8) bool {
        const binds = self.vtable.binds_reasoning orelse return false;
        return binds(self.context, reply_model);
    }

    /// The provider can write this conversation's compaction block.
    pub fn compactsWithProvider(self: ModelCaller) bool {
        return self.provider_compaction != null and self.sends_after_conversation and self.vtable.compact_with_provider != null;
    }
};

/// A request for the provider's own compaction block.
pub const ProviderCall = struct {
    /// The compacted part as the session projects it, which must be where
    /// the request the agent was about to send starts; the provider gets
    /// exactly that start. Null sends that whole request: the turn in
    /// progress is compacted too.
    older: ?[]const types.ChatMessage,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
};

pub const ProviderReply = union(enum) {
    /// The block, allocated with the `alloc` given to `compact_with_provider`.
    block: struct {
        /// The provider authority, as `model_provider.ProviderId` names it.
        provider: []const u8,
        text: []u8,
        parts_json: []u8,
    },
    /// No block. `detail` names the cause in `key=value` form for the
    /// trace; allocated with the `alloc` given to `compact_with_provider`.
    failed: struct { reason: FailureReason, detail: []u8 },
};

/// One request: a system message and one user message, no tools. Or, with
/// `after_conversation`, the conversation as the agent sends it, with the
/// agent's own settings, then `user` as one more user message; `system` and
/// `reasoning` are not used.
pub const Call = struct {
    model: []const u8,
    reasoning: ?types.ReasoningEffort,
    system: []const u8,
    user: []const u8,
    after_conversation: bool = false,
    /// Longest reply kept; a longer one counts as truncated.
    max_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    /// Receives the reply's text as it arrives, so the notes can be
    /// counted while the model writes them.
    on_text: ?progress.TextSink = null,
};

pub const CallError = error{ Cancelled, OutOfMemory };

/// `overflow`: the provider refused the request as longer than the model's
/// context window. `unauthorized`: the provider rejected authentication.
pub const FailureReason = enum { transport, provider, unauthorized, overflow, tool_call, incomplete, truncated };

pub const Reply = union(enum) {
    /// Allocated with the `alloc` given to `send`.
    text: []u8,
    /// No usable text. `detail` names the cause in `key=value` form for the
    /// trace; allocated with the `alloc` given to `send`. `offline` when the
    /// network path was down and nothing reached the provider, such as a
    /// name that does not resolve or a refused connection.
    failed: struct { reason: FailureReason, detail: []u8, offline: bool = false },
};

/// The model to try when the conversation's own model cannot write the
/// summary. Another provider family, because a provider that refused once
/// will likely refuse the same conversation again.
fn fallbackModel(primary: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, primary, "anthropic/")) "openai/gpt-6-sol" else "anthropic/claude-sonnet-5";
}

/// A `private/` model's conversation stays with that model: no other model,
/// public or paid by the request, reads it.
fn keepsSummaryOnModel(primary: []const u8) bool {
    return std.mem.startsWith(u8, primary, "private/");
}

/// The least reasoning a model accepts: `none` when it can turn reasoning
/// off, otherwise its lowest level (levels are listed lowest first). Null
/// when the model offers no levels to choose from.
fn lowestReasoningEffort(capabilities: model_capabilities.Capabilities) ?types.ReasoningEffort {
    const options = capabilities.reasoning_efforts.slice();
    for (options) |option| {
        if (option.eql(types.ReasoningEffort.literal("none"))) return option;
    }
    return if (options.len > 0) options[0] else null;
}

/// The model the summary step calls, remembering how many summaries it
/// wrote and whether it fell back.
pub const Summarizer = struct {
    caller: ModelCaller,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    summaries: usize = 0,
    fallback_used: ?[]const u8 = null,
    /// Receives each reply as it streams in.
    on_text: ?progress.TextSink = null,

    pub fn model(self: *Summarizer) summarize.Model {
        return .{ .context = self, .summarize_fn = summarizeWith };
    }

    fn summarizeWith(context: *anyopaque, alloc: Allocator, prompt: summarize.Prompt) summarize.ModelError![]u8 {
        const self: *Summarizer = @ptrCast(@alignCast(context));
        self.summaries += 1;
        // Only the conversation's own model has it cached; when it fails,
        // the summary step writes the turns out instead.
        if (prompt.after_conversation) return self.ask(alloc, prompt, prompt.model);
        var primary_error: ?summarize.ModelError = null;
        if (self.ask(alloc, prompt, prompt.model)) |text| {
            if (std.mem.trim(u8, text, " \t\r\n").len > 0) return text;
            alloc.free(text);
        } else |err| {
            if (err == error.Cancelled or err == error.OutOfMemory) return err;
            // The summary step writes the turns out smaller for this model
            // next (`summarize.zig` askFirstNotes); another model is asked
            // only for the last of those requests.
            if (err == error.SummaryTooLong and prompt.smaller_follows) {
                trace.log(false, "summary refused as too long; a smaller request to model={s} follows before any other model", .{prompt.model});
                return err;
            }
            // Nothing reached the provider; another model goes the same way.
            if (err == error.SummaryUnreachable) return err;
            primary_error = err;
        }
        // Only the gateway can route to another model family with this
        // credential. Elsewhere an empty reply becomes the summary step's
        // EmptySummary error.
        if (self.caller.provider != .gateway or keepsSummaryOnModel(prompt.model)) {
            if (self.caller.provider == .gateway) trace.log(false, "no other model for the summary of model={s}: it is private", .{prompt.model});
            if (primary_error) |err| return err;
            return alloc.dupe(u8, "");
        }
        const fallback = self.caller.fallback_model orelse fallbackModel(prompt.model);
        trace.info(self.trace_ctx, .log, "fallback model={s} after={s}", .{
            fallback,
            if (primary_error) |err| @errorName(err) else "empty_summary",
        });
        self.fallback_used = fallback;
        return self.ask(alloc, prompt, fallback) catch |err| switch (err) {
            error.Cancelled, error.OutOfMemory => err,
            // A smaller request can still fit the conversation's own model.
            else => if (primary_error != null and primary_error.? == error.SummaryTooLong) error.SummaryTooLong else err,
        };
    }

    /// One summary request to `model_name`, at its lowest reasoning.
    fn ask(self: *Summarizer, alloc: Allocator, prompt: summarize.Prompt, model_name: []const u8) summarize.ModelError![]u8 {
        const caller = self.caller;
        // Each reply starts on a line of its own, whatever the one before
        // it left, and the row counts each request's wait from here.
        if (self.on_text) |sink| {
            sink.write("\n");
            sink.asked();
        }
        const reply = try caller.vtable.send(caller.context, alloc, .{
            .model = model_name,
            .reasoning = if (prompt.after_conversation) null else lowestReasoningEffort(caller.vtable.capabilities(caller.context, model_name)),
            .system = prompt.system,
            .user = prompt.user,
            .after_conversation = prompt.after_conversation,
            .max_bytes = max_summary_bytes,
            .cancel_flag = self.cancel_flag,
            .trace_ctx = self.trace_ctx,
            .on_text = self.on_text,
        });
        const failure = switch (reply) {
            .text => |text| return text,
            .failed => |failure| failure,
        };
        defer alloc.free(failure.detail);
        switch (failure.reason) {
            .transport, .provider => {
                trace.failure(self.trace_ctx, .summary_transport_failed, "model={s} offline={} {s}", .{ model_name, failure.offline, failure.detail });
                if (failure.offline) return error.SummaryUnreachable;
            },
            .unauthorized => {
                trace.failure(self.trace_ctx, .summary_transport_failed, "model={s} unauthorized=true {s}", .{ model_name, failure.detail });
                return error.SummaryUnreachable;
            },
            .overflow => {
                trace.failure(self.trace_ctx, .summary_too_long, "model={s} {s}", .{ model_name, failure.detail });
                return error.SummaryTooLong;
            },
            .tool_call => trace.failure(self.trace_ctx, .summary_tool_call_rejected, "model={s}", .{model_name}),
            .incomplete => {
                trace.failure(self.trace_ctx, .summary_incomplete, "model={s} {s}", .{ model_name, failure.detail });
                return error.SummaryIncomplete;
            },
            .truncated => trace.failure(self.trace_ctx, .summary_truncated, "model={s} {s}", .{ model_name, failure.detail }),
        }
        return error.ModelFailed;
    }
};

test "lowest reasoning effort turns reasoning off when the model allows it" {
    const none = types.ReasoningEffort.literal("none");
    const low = types.ReasoningEffort.literal("low");
    const Options = model_capabilities.ReasoningEffortOptions;
    const with_off = [_]types.ReasoningEffort{ none, types.ReasoningEffort.literal("minimal"), low, types.ReasoningEffort.literal("xhigh") };
    const without_off = [_]types.ReasoningEffort{ low, types.ReasoningEffort.literal("medium"), types.ReasoningEffort.literal("xhigh"), types.ReasoningEffort.literal("max") };
    try std.testing.expect(lowestReasoningEffort(.{ .reasoning_efforts = Options.fromSlice(&with_off) }).?.eql(none));
    try std.testing.expect(lowestReasoningEffort(.{ .reasoning_efforts = Options.fromSlice(&without_off) }).?.eql(low));
    try std.testing.expect(lowestReasoningEffort(.{}) == null);
}

test "the fallback is another model family" {
    try std.testing.expectEqualStrings("openai/gpt-6-sol", fallbackModel("anthropic/claude-opus-5.5"));
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-5", fallbackModel("openai/gpt-6-sol"));
}

/// Answers from a script, recording what it was asked.
const ScriptedCaller = struct {
    replies: []const ?[]const u8,
    /// Which failed calls the provider refused as too long.
    overflow: []const bool = &.{},
    calls: std.ArrayList(Call) = .empty,

    fn caller(self: *ScriptedCaller, provider: model_provider.ProviderId) ModelCaller {
        return .{
            .context = self,
            .vtable = &.{ .capabilities = capabilities, .send = send },
            .model = "anthropic/claude-opus-5.5",
            .provider = provider,
            .credential_source = null,
        };
    }

    fn capabilities(_: *anyopaque, model_name: []const u8) model_capabilities.Capabilities {
        const levels = [_]types.ReasoningEffort{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("xhigh") };
        const off = [_]types.ReasoningEffort{ types.ReasoningEffort.literal("none"), types.ReasoningEffort.literal("high") };
        return .{ .reasoning_efforts = .fromSlice(if (std.mem.startsWith(u8, model_name, "openai/")) &off else &levels) };
    }

    fn send(context: *anyopaque, alloc: Allocator, call: Call) CallError!Reply {
        const self: *ScriptedCaller = @ptrCast(@alignCast(context));
        try self.calls.append(std.testing.allocator, call);
        const index = self.calls.items.len - 1;
        const too_long = index < self.overflow.len and self.overflow[index];
        const text = self.replies[index] orelse
            return .{ .failed = .{ .reason = if (too_long) .overflow else .provider, .detail = try alloc.dupe(u8, "kind=bad_request detail=refused") } };
        return .{ .text = try alloc.dupe(u8, text) };
    }
};

test "a failed or empty summary falls back to another family at its lowest reasoning" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    for ([_]?[]const u8{ null, " \n" }) |first| {
        var scripted: ScriptedCaller = .{ .replies = &.{ first, "summary" } };
        defer scripted.calls.deinit(std.testing.allocator);
        var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
        const summary_model = summarizer.model();
        const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings("summary", text);
        try std.testing.expectEqualStrings("openai/gpt-6-sol", summarizer.fallback_used.?);
        try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
        try std.testing.expect(scripted.calls.items[0].reasoning.?.eql(types.ReasoningEffort.literal("low")));
        try std.testing.expectEqualStrings("openai/gpt-6-sol", scripted.calls.items[1].model);
        try std.testing.expect(scripted.calls.items[1].reasoning.?.eql(types.ReasoningEffort.literal("none")));
    }
    // Only the gateway can reach another family.
    var direct: ScriptedCaller = .{ .replies = &.{null} };
    defer direct.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = direct.caller(.codex), .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    try std.testing.expectError(error.ModelFailed, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
    try std.testing.expectEqual(@as(usize, 1), direct.calls.items.len);
}

test "every summary request is announced before it is sent, the fallback's too" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    const Told = struct {
        asked: usize = 0,

        fn written(_: *anyopaque, _: u8) void {}

        fn requestSent(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked += 1;
        }
    };
    var told: Told = .{};
    var counter: progress.Counter = .{ .sink = .{ .context = &told, .written_fn = Told.written, .asked_fn = Told.requestSent } };
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" } };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{}, .on_text = counter.textSink() };
    const summary_model = summarizer.model();
    const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
    // The first model's request and the fallback's.
    try std.testing.expectEqual(@as(usize, 2), told.asked);
}

test "a refusal as too long outlasts the fallback's own failure" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    const cases = [_]struct { overflow: []const bool, replies: []const ?[]const u8, expected: ?summarize.ModelError }{
        .{ .overflow = &.{ true, false }, .replies = &.{ null, null }, .expected = error.SummaryTooLong },
        .{ .overflow = &.{ true, true }, .replies = &.{ null, null }, .expected = error.SummaryTooLong },
        .{ .overflow = &.{ false, true }, .replies = &.{ null, null }, .expected = error.SummaryTooLong },
        .{ .overflow = &.{ false, false }, .replies = &.{ null, null }, .expected = error.ModelFailed },
        .{ .overflow = &.{true}, .replies = &.{ null, "summary" }, .expected = null },
    };
    for (cases) |case| {
        var scripted: ScriptedCaller = .{ .replies = case.replies, .overflow = case.overflow };
        defer scripted.calls.deinit(std.testing.allocator);
        var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
        const summary_model = summarizer.model();
        if (case.expected) |expected| {
            try std.testing.expectError(expected, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
        } else {
            const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
            defer std.testing.allocator.free(text);
            try std.testing.expectEqualStrings("summary", text);
        }
        try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
    }
    // While a smaller request to the same model follows a too-long refusal,
    // the refusal goes back to the summary step at once, and no other model
    // is asked (the cases above are the last request, with none after it).
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" }, .overflow = &.{true} };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    var smaller_next = prompt;
    smaller_next.smaller_follows = true;
    try std.testing.expectError(error.SummaryTooLong, summary_model.summarize_fn(summary_model.context, std.testing.allocator, smaller_next));
    try std.testing.expectEqual(@as(usize, 1), scripted.calls.items.len);
    try std.testing.expectEqual(@as(?[]const u8, null), summarizer.fallback_used);
}

test "a summary request that never reached the provider ends the summary without another model" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "openai/gpt-6.1-sol", .system = "s", .user = "u" };
    const Offline = struct {
        calls: usize = 0,
        offline: bool,
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
        fn send(context: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (self.calls > 1) return .{ .text = try alloc.dupe(u8, "summary") };
            return .{ .failed = .{ .reason = .transport, .detail = try alloc.dupe(u8, "err=UnknownHostName"), .offline = self.offline } };
        }
    };
    for ([_]bool{ true, false }) |offline| {
        var fake: Offline = .{ .offline = offline };
        var summarizer: Summarizer = .{ .caller = .{
            .context = &fake,
            .vtable = &.{ .capabilities = Offline.capabilities, .send = Offline.send },
            .model = prompt.model,
            .provider = .gateway,
            .credential_source = null,
        }, .cancel_flag = &cancel, .trace_ctx = .{} };
        const summary_model = summarizer.model();
        if (offline) {
            try std.testing.expectError(error.SummaryUnreachable, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
            try std.testing.expectEqual(@as(usize, 1), fake.calls);
        } else {
            // A request that broke after it went out may be the model's own
            // trouble, so another model is still asked, as before.
            const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
            defer std.testing.allocator.free(text);
            try std.testing.expectEqual(@as(usize, 2), fake.calls);
        }
    }
}

test "an unauthorized summary request ends the summary without another model" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "openai/gpt-6.1-sol", .system = "s", .user = "u" };
    const Unauthorized = struct {
        calls: usize = 0,
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
        fn send(context: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (self.calls > 1) return .{ .text = try alloc.dupe(u8, "summary") };
            return .{ .failed = .{ .reason = .unauthorized, .detail = try alloc.dupe(u8, "kind=unauthorized") } };
        }
    };
    var fake: Unauthorized = .{};
    var summarizer: Summarizer = .{ .caller = .{
        .context = &fake,
        .vtable = &.{ .capabilities = Unauthorized.capabilities, .send = Unauthorized.send },
        .model = prompt.model,
        .provider = .gateway,
        .credential_source = null,
    }, .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    try std.testing.expectError(error.SummaryUnreachable, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(?[]const u8, null), summarizer.fallback_used);
}

/// Turns large enough that a smaller request still holds part of them.
fn longTurns() [2]summarize.Turn {
    const detail = @import("../shared/text_utils.zig").repeat("The build log shows each step of the test run and where it stopped. ", 120);
    return .{
        .{ .user = "Run the tests.", .items = &.{ .{ .assistant = detail }, .{ .assistant = "The tests pass." } } },
        .{ .user = "Check the release notes.", .items = &.{ .{ .assistant = detail }, .{ .assistant = "The notes are complete." } } },
    };
}

const notes_reply = "Turn 1\nIn between: none\n\nTurn 2\nIn between: none";

test "a summary refused as too long is written out smaller for the same model before any other model" {
    var cancel = std.atomic.Value(bool).init(false);
    const turns = longTurns();
    var scripted: ScriptedCaller = .{ .replies = &.{ null, notes_reply }, .overflow = &.{true} };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
    var result = try summarize.compact(std.testing.allocator, .{ .model = "openai/gpt-6.1-sol", .turns = &turns, .max_prompt_tokens = 100_000 }, summarizer.model(), null);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), scripted.calls.items.len);
    for (scripted.calls.items) |call| try std.testing.expectEqualStrings("openai/gpt-6.1-sol", call.model);
    try std.testing.expect(scripted.calls.items[1].user.len < scripted.calls.items[0].user.len);
    try std.testing.expectEqual(@as(?[]const u8, null), summarizer.fallback_used);
}

test "another model writes the summary only after every smaller request was refused as too long" {
    var cancel = std.atomic.Value(bool).init(false);
    const turns = longTurns();
    // The first request and its three smaller ones, then the other model.
    var scripted: ScriptedCaller = .{ .replies = &.{ null, null, null, null, notes_reply }, .overflow = &.{ true, true, true, true } };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
    var result = try summarize.compact(std.testing.allocator, .{ .model = "openai/gpt-6.1-sol", .turns = &turns, .max_prompt_tokens = 100_000 }, summarizer.model(), null);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 5), scripted.calls.items.len);
    for (scripted.calls.items[0..4]) |call| try std.testing.expectEqualStrings("openai/gpt-6.1-sol", call.model);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-5", scripted.calls.items[4].model);
    // The other model gets the smallest request, the one refused last.
    try std.testing.expectEqualStrings(scripted.calls.items[3].user, scripted.calls.items[4].user);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-5", summarizer.fallback_used.?);
}

test "a private model's summary never goes to another model" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "private/deepseek-v4.1-flash-1214", .system = "s", .user = "u" };
    for ([_]bool{ false, true }) |too_long| {
        var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" }, .overflow = &.{too_long} };
        defer scripted.calls.deinit(std.testing.allocator);
        var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
        const summary_model = summarizer.model();
        try std.testing.expectError(if (too_long) error.SummaryTooLong else error.ModelFailed, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
        try std.testing.expectEqual(@as(usize, 1), scripted.calls.items.len);
        try std.testing.expectEqual(@as(?[]const u8, null), summarizer.fallback_used);
    }
    // An empty reply ends as the summary step's EmptySummary, as on a
    // provider with no other model.
    var empty: ScriptedCaller = .{ .replies = &.{ " \n", "summary" } };
    defer empty.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = empty.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("", text);
    try std.testing.expectEqual(@as(usize, 1), empty.calls.items.len);
}

test "a fallback the caller names replaces the compactor's choice" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "s", .user = "u" };
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" } };
    defer scripted.calls.deinit(std.testing.allocator);
    var caller = scripted.caller(.gateway);
    caller.fallback_model = "zai/glm-5.3";
    var summarizer: Summarizer = .{ .caller = caller, .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    const text = try summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("summary", text);
    try std.testing.expectEqualStrings("zai/glm-5.3", summarizer.fallback_used.?);
    try std.testing.expectEqualStrings("zai/glm-5.3", scripted.calls.items[1].model);
}

test "a request after the conversation goes to its own model only, with the agent's settings" {
    var cancel = std.atomic.Value(bool).init(false);
    const prompt: summarize.Prompt = .{ .model = "anthropic/claude-opus-5.5", .system = "", .user = "u", .after_conversation = true };
    var scripted: ScriptedCaller = .{ .replies = &.{ null, "summary" } };
    defer scripted.calls.deinit(std.testing.allocator);
    var summarizer: Summarizer = .{ .caller = scripted.caller(.gateway), .cancel_flag = &cancel, .trace_ctx = .{} };
    const summary_model = summarizer.model();
    try std.testing.expectError(error.ModelFailed, summary_model.summarize_fn(summary_model.context, std.testing.allocator, prompt));
    try std.testing.expectEqual(@as(usize, 1), scripted.calls.items.len);
    try std.testing.expect(scripted.calls.items[0].after_conversation);
    try std.testing.expect(scripted.calls.items[0].reasoning == null);
    try std.testing.expect(summarizer.fallback_used == null);
}
