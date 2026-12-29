//! fx-compactor: the one way fx compacts a conversation. Manual `/compact`,
//! automatic compaction and recovery from a provider overflow all call
//! `compact`.
//!
//! In: the raw conversation, how large it is, and the model it uses.
//! Out: the checkpoint that replaces the older turns, and the text the model
//! reads in their place.
//!
//! Inside:
//! - window.zig chooses what to compact; the newest turns stay unchanged.
//! - summarize.zig keeps user messages and final replies exact, adds the
//!   model's notes for the new turns, and gives every turn (M1, M2, ...) and
//!   tool call (T1, T2, ...) a handle.
//! - ledger.zig asks for the notes and reads what the model wrote.
//! - lint.zig checks every note and entry against the saved turns and tool
//!   calls, and marks what it cannot confirm.
//! - model.zig asks the conversation's model, at its lowest reasoning, with a
//!   fallback model.
//! - records.zig saves the M, T and L records and searches them.
//! - checkpoint.zig is the saved format; settings.zig is the threshold setting.
//!
//! Saving the checkpoint into the session and showing progress stay with the
//! caller.

const std = @import("std");
const window = @import("window.zig");
const summarize = @import("summarize.zig");
const ledger = @import("ledger.zig");
const model = @import("model.zig");
const progress = @import("progress.zig");
const checkpoint = @import("checkpoint.zig");
const records = @import("records.zig");
const settings = @import("../config/auto_compact_percent.zig");
const trace = @import("trace.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const agent_frame = @import("../shared/agent_frame.zig");

const Allocator = std.mem.Allocator;

pub const Size = window.Size;
/// What a turn's automatic compactions achieved, and what to do at the next request.
pub const Headway = window.Headway;

// Reaching the model; the caller hands in a `ModelCaller`.
pub const ModelCaller = model.ModelCaller;
pub const Call = model.Call;
pub const TextSink = progress.TextSink;
pub const CallError = model.CallError;
pub const Reply = model.Reply;
pub const FailureReason = model.FailureReason;
pub const ProviderCall = model.ProviderCall;
pub const ProviderReply = model.ProviderReply;

// Compaction notes: the `context_compaction` trace scope and the bounded
// events `/trace` shows.
pub const traceEvent = trace.info;
pub const traceFailure = trace.failure;
pub const traceEventIf = trace.infoIf;
pub const traceLog = trace.log;
pub const traceOptUsize = trace.optUsize;
pub const traceOptU64 = trace.optU64;
pub const TraceEvent = trace.Event;
pub const trace_ring_capacity = trace.ring_capacity;
pub const snapshotTrace = trace.snapshot;
pub const trace_failure_capacity = trace.failure_ring_capacity;
pub const snapshotTraceFailures = trace.snapshotFailures;
pub const traceFailureCount = trace.failureCount;
pub const resetTraceForTest = trace.resetForTest;
pub const openTraceChat = trace.openChat;
pub const closeTraceChat = trace.closeChat;
pub const traceChatFailureCount = trace.chatFailureCount;
pub const setDebugOnlyTrace = trace.setDebugOnly;
pub const traceFailureKind = trace.failureAt;
pub const TraceKind = trace.Kind;

// The `auto_compact_percent` setting.
pub const default_percent = settings.default_percent;
pub const isValidPercent = settings.isValidPercent;

// Saved checkpoints, read back when a session is loaded or shown.
pub const modelText = checkpoint.modelText;
pub const replacesPriorContext = checkpoint.replacesPriorContext;
pub const contextStart = checkpoint.contextStart;
pub const providerBlock = checkpoint.providerBlock;
pub const savedRuntimeContext = checkpoint.savedRuntimeContext;
pub const ToolboxMenu = checkpoint.ToolboxMenu;
pub const toolboxMenu = checkpoint.toolboxMenu;

// Saved turns (M1, M2, ...), tool calls (T1, T2, ...) and earlier
// compactions (L1, L2, ...).
pub const Store = records.Store;
pub const max_search_phrases = records.max_search_phrases;
pub const RecordFileBuffer = [records.max_file_name_bytes]u8;

/// The saved file of a record ID the agent typed ("T12", "M12", "L2"), or null
/// when `text` is not one.
pub fn recordFile(buffer: *RecordFileBuffer, text: []const u8) ?[]const u8 {
    return records.fileName(buffer, records.parseId(text) orelse return null);
}

/// The tool call a saved `T<n>` record holds, from the first bytes of its
/// file, or null for any other record or a head cut short.
pub const recordedToolCall = summarize.recordedToolCall;

/// Searches every saved turn, tool call and earlier compaction, and older
/// conversation archives, for the first `max_search_phrases` of `phrases`;
/// the text names any others. Caller owns the text.
pub fn search(alloc: Allocator, store: Store, phrases: []const []const u8) ![]u8 {
    return records.search(alloc, store, phrases, records.search_result_limit);
}

/// Steps reported to the caller while a compaction runs.
pub const Step = enum {
    /// The part to compact is chosen; nothing has been sent yet.
    chosen,
    /// The summary request is about to be sent.
    summarizing,
};

pub const Progress = struct {
    context: *anyopaque,
    /// An error stops the compaction.
    report_fn: *const fn (context: *anyopaque, step: Step) anyerror!void,
    /// How much of the summary the model has written, from 1 to 100, each
    /// time it goes up while the summary streams in.
    written_fn: ?*const fn (context: *anyopaque, percent: u8) void = null,
    /// A summary request is about to be sent; called before each one.
    asked_fn: ?*const fn (context: *anyopaque) void = null,
    /// The model's provider writes compaction blocks, but this compaction
    /// gets none, so fx writes its own summary, which takes longer; called
    /// once, before that summary.
    own_summary_fn: ?*const fn (context: *anyopaque, reason: OwnSummaryReason) void = null,

    fn report(self: ?Progress, step: Step) !void {
        if (self) |reported| try reported.report_fn(reported.context, step);
    }

    fn ownSummary(self: ?Progress, reason: OwnSummaryReason) void {
        const reported = self orelse return;
        if (reported.own_summary_fn) |tell| tell(reported.context, reason);
    }
};

/// Why a compaction on a model whose provider writes compaction blocks gets
/// fx's own summary instead.
pub const OwnSummaryReason = union(enum) {
    /// The provider was asked for its block and wrote none.
    block_failed: FailureReason,
    /// The provider refused the agent's request as too long, so no request
    /// it could compact fits.
    overflow_recovery,
    /// The compaction runs outside a request, so the provider has none to
    /// compact.
    no_request,
};

/// Appends the chat messages the model saw for `history`. The session owns
/// that projection, so the caller hands it in.
const AppendMessages = *const fn (
    alloc: Allocator,
    messages: *std.ArrayList(types.ChatMessage),
    history: []const types.HistoryTurn,
) AppendMessagesError!void;

/// The errors the session's projection declares.
const AppendMessagesError = Allocator.Error || error{InvalidReplayHandle};

/// Measures the uncalibrated token count of the rebuilt request for a
/// candidate checkpoint, or returns null when no request can be built.
/// Callbacks must allocate only from `arena` and leave session state unchanged.
pub const RebuiltMeasure = struct {
    context: *anyopaque,
    measure_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        summary: []const u8,
        kept_history: []const types.HistoryTurn,
        cut: types.ContextHistoryCut,
        drop_kept_reasoning: bool,
    ) anyerror!?usize,
};

pub const Request = struct {
    /// The saved conversation, oldest first, including earlier checkpoints.
    history: []const types.HistoryTurn,
    /// The session's projection of saved turns into the messages the model
    /// saw.
    append_messages: AppendMessages,
    /// The turn still running when compaction happens in the middle of it.
    active: ?types.AssistantHistoryTurn = null,
    size: Size,
    /// Measures the uncalibrated token count of the rebuilt request for a
    /// candidate checkpoint, or null when no enclosing request exists.
    measure_rebuilt: ?RebuiltMeasure = null,
    /// Reaches the conversation's model, which writes the summary.
    caller: ModelCaller,
    /// Where M, T and L records are saved. Without one (a session that is
    /// not saved), everything goes into the summary and earlier compactions
    /// are never folded away.
    records: ?Store,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    progress: ?Progress = null,
    /// Extra instructions for the summary, such as the user's PreCompact hooks gave; null for none.
    instructions: ?[]const u8 = null,
    /// The runtime context the conversation was sent with, one system
    /// message text each. A provider block keeps it, so the turns after the
    /// block go on after the same instructions.
    runtime_context: []const []const u8 = &.{},
    /// The runtime context the requests after fx's own summary send, when
    /// the summary starts a new copy: the summary saves it, so later turns
    /// and resumes send it unchanged (D94). Empty when the copy stays where
    /// it is. A provider block keeps `runtime_context` instead.
    summary_runtime_context: []const []const u8 = &.{},
    /// The toolbox menu the conversation sends. The checkpoint keeps it, so
    /// a resume after the compaction sends it too (D103).
    toolbox_menu: ?ToolboxMenu = null,
    /// The name a call has when it is fx's toolbox tool, whose calls open and
    /// run skills and MCP tools (`toolbox.call_name`), or null in a build
    /// without it, where a host's own tool may have the name: its calls are
    /// that tool's, and open or run nothing.
    toolbox_name: ?[]const u8,
    /// What an open of that tool opened, read from its result, such as an
    /// MCP server rather than a skill (`toolbox.resultKind`), or null where
    /// it can't tell: the list of skills and MCP tools used then counts an
    /// open as a skill unless the call named its kind.
    toolbox_opened: ?*const fn (result: []const u8) ?types.ToolboxEntryKind,
    /// The effort the conversation's requests named, for a model that takes
    /// effort changes as messages. A provider block keeps it (D106).
    reasoning_anchor: ?[]const u8 = null,
    /// Compacts every turn into fx's own summary, whatever the size, and asks
    /// for no provider block: the repair of a session saved with raw turns
    /// after fx's summary whose reasoning a provider binds
    /// (`keptReasoningToRefold`, `tests/tla/compaction/ProviderCompaction.tla`
    /// Refold). The caller sends no conversation, since the conversation
    /// still holds that reasoning.
    fold_every_turn: bool = false,
    /// The provider refused a request for the block its model wrote, such as
    /// an AI Gateway fallback without on-demand compaction: the checkpoint
    /// goes on as fx's exact text, which it keeps beside the block, and every
    /// turn after it stays without its reasoning. Asks no model.
    drop_block: bool = false,
    background: if (debug_trace.async_compaction_enabled) bool else void =
        if (debug_trace.async_compaction_enabled) false else {},
    expected_cut: if (debug_trace.async_compaction_enabled) ?types.ContextHistoryCut else void =
        if (debug_trace.async_compaction_enabled) null else {},
};

/// Owns everything it points to except the turns it shares with
/// `Request.history`. Call `deinit` when done.
pub const Result = struct {
    arena: *std.heap.ArenaAllocator,
    /// Save this in place of the compacted turns.
    checkpoint: types.CompactedSummaryHistoryTurn,
    /// What the model reads in place of the compacted turns.
    model_text: []const u8,
    /// The raw turns that stay after the checkpoint.
    retained_history: []types.HistoryTurn,
    /// Where the compacted part ends.
    cut: types.ContextHistoryCut,
    tool_count: usize,

    pub fn deinit(self: *Result) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// Whether `compact` finds turns to compact in `history` with these
/// arguments, as its first step decides, before it reports anything or
/// sends a request. A typed `/compact` that asks the person first checks
/// this, so it never asks when there is nothing to compact.
pub fn findsTurns(alloc: Allocator, history: []const types.HistoryTurn, size: Size, route: model_provider.ProviderSelection, fold_every_turn: bool, trace_ctx: debug_trace.TraceContext) !bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chosen = if (fold_every_turn)
        try window.chooseEverything(arena, history, null, size, route)
    else
        try window.choose(arena, history, null, size, route, trace_ctx);
    return chosen != null;
}

const BackgroundPlan = struct {
    cut: types.ContextHistoryCut,
    older_messages: ?[]const types.ChatMessage = null,
    after_user: ?[]u8 = null,
};

fn olderMessages(out: Allocator, history: []const types.HistoryTurn, older: []const types.HistoryTurn, append_messages: AppendMessages) ![]const types.ChatMessage {
    var sent_turns: std.ArrayList(types.HistoryTurn) = .empty;
    if (checkpoint.contextStart(history)) |start| for (history[start..]) |t| if (t == .compacted_summary) try sent_turns.append(out, t);
    try sent_turns.appendSlice(out, older);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try append_messages(out, &messages, sent_turns.items);
    return messages.items;
}

pub noinline fn planBackground(arena: Allocator, request: *const Request, route: *const model_provider.ProviderSelection, with_provider: bool) !?BackgroundPlan {
    var chosen = (try window.choose(arena, request.history, null, request.size, route.*, request.trace_ctx)) orelse return null;
    if (chosen.splitsLastTurn()) return null;
    if (chosen.earlier) |saved| if (checkpoint.legacyStateRef(saved) != null) return null;
    const earlier = try earlierFrom(arena, request.records, chosen.earlier);
    if (earlier) |e| if (e.open) |o| if (o.last_part > 0) return null;
    if (with_provider) {
        chosen = try window.atTurnStart(arena, request.history, null, chosen);
        if (chosen.splitsLastTurn()) return null;
        return .{ .cut = chosen.cut, .older_messages = try olderMessages(arena, request.history, chosen.older, request.append_messages) };
    }
    const turns = try turnsFrom(arena, chosen.older, request.append_messages);
    if (turns.len == 0) return null;
    const sz = request.size;
    const after_user = try summarize.planAfterConversation(arena, &.{ .model = route.model, .earlier = earlier, .turns = turns, .kept = try turnsFrom(arena, chosen.kept, request.append_messages), .max_prompt_tokens = sz.summaryRequestTokens(), .conversation_room = sz.roomAfterConversation(), .max_text_tokens = sz.compactedTokens(), .toolbox_name = request.toolbox_name, .toolbox_opened = request.toolbox_opened }, request.records != null);
    return .{ .cut = chosen.cut, .after_user = after_user };
}

pub fn withKeptTurns(alloc: Allocator, summary: []const u8, kept_turns: usize) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var payload = (try checkpoint.parse(arena_state.allocator(), summary)) orelse return error.InvalidCheckpoint;
    if (payload.provider) |*pb| pb.kept_turns = kept_turns;
    return try checkpoint.encode(alloc, payload);
}

pub fn hasBoundReasoning(binds: anytype, turns: []const types.HistoryTurn, suffix: []const types.ChatMessage) bool {
    if (boundReasoningModel(binds, turns) != null) return true;
    for (suffix) |m| if (m.provider_replay) |r| if (binds.modelBindsReasoning(r.source.model)) return true;
    return false;
}

/// Compacts the conversation. Null when nothing needs compacting. Blocks while
/// the model writes the summary. `alloc` owns the result, which the caller
/// frees with `Result.deinit`, or by freeing `alloc` when it is an arena.
/// `work` must give back what is freed with it, so not an arena: the
/// summary's working memory comes from it, can be many times what the result
/// keeps, and is all freed before `compact` returns.
pub fn compact(alloc: Allocator, work: Allocator, request: Request) !?Result {
    const caller = request.caller;
    const trace_ctx = request.trace_ctx;
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = .init(alloc);
    errdefer arena.deinit();
    const out = arena.allocator();

    const route: model_provider.ProviderSelection = .{ .provider = caller.provider, .model = caller.model };
    const chosen = (if (request.drop_block)
        try window.fromContextStart(out, request.history, request.active)
    else if (request.fold_every_turn)
        try window.chooseEverything(out, request.history, request.active, request.size, route)
    else
        try window.choose(out, request.history, request.active, request.size, route, trace_ctx)) orelse {
        arena.deinit();
        alloc.destroy(arena);
        return null;
    };
    const is_bg = (comptime debug_trace.async_compaction_enabled) and request.background;
    if (comptime debug_trace.async_compaction_enabled) if (is_bg and (chosen.splitsLastTurn() or if (request.expected_cut) |exp| !std.meta.eql(chosen.cut, exp) else false)) {
        arena.deinit();
        alloc.destroy(arena);
        return null;
    };
    // Cancellation is checked only after `.chosen`, so a caller showing
    // progress always sees the compaction it cancelled.
    try Progress.report(request.progress, .chosen);
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (request.drop_block) {
        if (try droppedBlock(arena, request, chosen)) |result| return result;
        arena.deinit();
        alloc.destroy(arena);
        return null;
    }
    if (!model_provider.authorizesCredential(caller.provider, caller.credential_source)) {
        trace.failure(
            trace_ctx,
            .credential_unauthorized,
            "provider={s} credential_source={s}",
            .{ @tagName(caller.provider), if (caller.credential_source) |source| @tagName(source) else "none" },
        );
        return error.ContextCompactionUnavailable;
    }
    try Progress.report(request.progress, .summarizing);
    const correction: [2]?usize = if (request.size.correction) |value| .{ value.estimated, value.measured } else .{ null, null };
    {
        var fixed_buf: [20]u8 = undefined;
        var estimated_buf: [20]u8 = undefined;
        var measured_buf: [20]u8 = undefined;
        trace.log(false, "room after compaction after_tokens={d} fixed_tokens={s} estimated_tokens={s} measured_tokens={s} kept_tokens={d} kept_used={d} compacted_tokens={d}", .{
            request.size.afterTokens(),
            trace.optUsize(&fixed_buf, request.size.fixed_tokens),
            trace.optUsize(&estimated_buf, correction[0]),
            trace.optUsize(&measured_buf, correction[1]),
            chosen.kept_tokens,
            chosen.kept_used,
            request.size.compactedTokens(),
        });
    }

    const earlier = try earlierFrom(out, request.records, chosen.earlier);
    const turns = try turnsFrom(out, chosen.older, request.append_messages);
    if (turns.len == 0) return error.NothingToCompact;
    if (caller.bindsReasoning() and !request.fold_every_turn) {
        // A model that drops the reasoning of what follows its block gets a
        // block of everything, and no turn stays after it.
        const provider_window = if (!caller.compactsWithProvider())
            null
        else if (caller.keeps_turns_after_block)
            try window.atTurnStart(out, request.history, request.active, chosen)
        else
            try window.chooseEverything(out, request.history, request.active, request.size, route) orelse return error.NothingToCompact;
        // After the provider refused the request for its size, it reads only
        // the part before the kept turns, which earlier requests carried; the
        // whole request no longer fits, so fx's own summary follows instead.
        if (provider_window != null and !(request.size.overflow and provider_window.?.splitsLastTurn())) {
            const provider_turns = try turnsFrom(out, provider_window.?.older, request.append_messages);
            if (try compactWithProvider(work, request, arena, provider_window.?, earlier, provider_turns)) |result| return result;
            if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
            if (is_bg) return error.ContextCompactionUnavailable;
        } else {
            // A compaction outside a turn has no request the provider could
            // compact, and after an overflow the turn in progress alone is
            // too long for it.
            trace.failure(trace_ctx, .provider_block_failed, "model={s} reason=no_request overflow={s}; fx writes its own summary and keeps the latest turns without their reasoning", .{ caller.model, if (request.size.overflow) "true" else "false" });
            Progress.ownSummary(request.progress, if (request.size.overflow) .overflow_recovery else .no_request);
            if (is_bg) return error.ContextCompactionUnavailable;
        }
    }
    // fx's own summary keeps the same turns, but a kept reply whose reasoning
    // a provider binds goes without it, as another model's reply does: the
    // reasoning would follow a summary its model never read
    // (`tests/tla/compaction/ProviderCompaction.tla` AsText). The
    // conversation's own model may bind, or a kept turn may hold another
    // model's reasoning, which that model reads again after a switch back. A
    // fold already chose every turn, so it keeps none to check.
    const bound_kept: ?[]const u8 = if (request.fold_every_turn) null else if (caller.bindsReasoning()) caller.model else boundReasoningModel(caller, chosen.kept);
    if (bound_kept) |bound_model| {
        var safe_buf: [528]u8 = undefined;
        trace.log(false, "model={s} binds kept reasoning; fx's summary keeps the latest turns without their reasoning", .{text_utils.writeTerminalSafePrefix(&safe_buf, bound_model)});
    }
    const chosen_fx = chosen;
    var counter: progress.Counter = .{};
    if (request.progress) |reported| if (reported.written_fn) |written| {
        counter.sink = .{ .context = reported.context, .written_fn = written, .asked_fn = reported.asked_fn };
    };
    const counts = counter.sink != null;
    var summarizer: model.Summarizer = .{
        .caller = caller,
        .cancel_flag = request.cancel_flag,
        .trace_ctx = trace_ctx,
        .on_text = if (counts) counter.textSink() else null,
    };
    trace.info(trace_ctx, .provider_start, "model={s} turns={d} earlier={s} store={s}", .{ caller.model, turns.len, if (chosen_fx.earlier != null) "true" else "false", if (request.records != null) "true" else "false" });
    // `work`, so the summary gives its working memory back as it goes
    // instead of keeping it in this result.
    var summary = summarize.compact(work, .{
        .model = caller.model,
        .earlier = earlier,
        .turns = turns,
        .last_turn_open = chosen_fx.splitsLastTurn(),
        .kept = try turnsFrom(out, chosen_fx.kept, request.append_messages),
        .max_prompt_tokens = request.size.summaryRequestTokens(),
        .conversation_room = if (caller.sends_after_conversation) request.size.roomAfterConversation() else null,
        .max_text_tokens = request.size.compactedTokens(),
        .counter = if (counts) &counter else null,
        .toolbox_name = request.toolbox_name,
        .toolbox_opened = request.toolbox_opened,
        .instructions = request.instructions,
        .background = if (comptime debug_trace.async_compaction_enabled) is_bg else {},
    }, summarizer.model(), request.records) catch |err| {
        if (err == error.Cancelled) trace.log(false, "compaction cancelled; dropping its summary work requests_sent={d}", .{summarizer.summaries});
        return err;
    };
    defer summary.deinit();
    trace.info(trace_ctx, .provider_completed, "model={s} summaries={d} shown_turns={d} turns={d} tools={d} entries={d} used={d} text_bytes={d} fallback={s}", .{ caller.model, summarizer.summaries, summary.compacted.turns.len, summary.compacted.turn_count, summary.compacted.tool_count, summary.compacted.entries.len, summary.compacted.used.len, summary.text.len, summarizer.fallback_used orelse "none" });
    var payload = summary.compacted;
    payload.toolbox_menu = request.toolbox_menu;
    payload.runtime_context = request.summary_runtime_context;
    return try finished(arena, request.history, chosen_fx, payload, summary.text, bound_kept != null);
}

/// The result of a compaction that replaces the part of `history` before
/// `chosen`'s cut with `payload`; `model_text` is what other models read in
/// its place. Every compaction builds its result here, so its checkpoint
/// counts the turns it keeps as a resume of the session counts them: a
/// session that stays open reads the same turns as kept, both to repair
/// their reasoning after a switch (`keptReasoningToRefold`) and to calibrate
/// its requests (`Agent.restoreRequestTokenCalibration`).
fn finished(
    arena: *std.heap.ArenaAllocator,
    history: []const types.HistoryTurn,
    chosen: window.Window,
    payload: checkpoint.Payload,
    model_text: []const u8,
    kept_without_reasoning: bool,
) !Result {
    const out = arena.allocator();
    var saved = payload;
    // The log says so too, so a resume sends the kept turns the same way.
    if (kept_without_reasoning) saved.kept_reasoning = checkpoint.kept_reasoning_dropped;
    const summary = try checkpoint.encode(out, saved);
    const text = try out.dupe(u8, model_text);
    const retained = if (kept_without_reasoning) try withoutReasoning(out, chosen.retained_history) else chosen.retained_history;
    return .{
        .arena = arena,
        .checkpoint = .{
            .summary = summary,
            .removed_turn_count = chosen.cut.turns,
            .compaction_count = latestCompactionCount(history) + 1,
            .kept_turns = chosen.retained_history.len,
            .kept_without_reasoning = kept_without_reasoning,
        },
        .model_text = text,
        .retained_history = retained,
        .cut = chosen.cut,
        .tool_count = payload.tool_count,
    };
}

/// The checkpoint `chosen` starts after, without the provider's block its
/// model's request was refused for: fx's exact text that the checkpoint keeps
/// beside the block takes its place, and every turn after it stays without
/// its reasoning, which would follow a summary its model never read
/// (`tests/tla/compaction/ProviderCompaction.tla` DropBlock). Null when that
/// checkpoint holds no block.
fn droppedBlock(arena: *std.heap.ArenaAllocator, request: Request, chosen: window.Window) !?Result {
    const out = arena.allocator();
    var payload = (try checkpoint.parse(out, chosen.earlier orelse return null)) orelse return null;
    if (payload.provider == null) return null;
    payload.provider = null;
    payload.runtime_context = request.summary_runtime_context;
    const text = try checkpoint.render(out, payload, request.toolbox_name);
    trace.log(true, "provider block dropped model={s}; fx goes on from its exact text and keeps turns={d} without their reasoning", .{ request.caller.model, chosen.retained_history.len });
    return try finished(arena, request.history, chosen, payload, text, true);
}

/// `turns` as a request to another model sends them: every reply's text and
/// tool calls, without its reasoning. Copies in `arena`; `turns` is not
/// changed. The turns fx's own summary keeps go this way when their
/// reasoning is bound (`CompactedSummaryHistoryTurn.kept_without_reasoning`).
pub fn withoutReasoning(arena: Allocator, turns: []const types.HistoryTurn) ![]types.HistoryTurn {
    const copies = try arena.dupe(types.HistoryTurn, turns);
    for (copies) |*turn| switch (turn.*) {
        .assistant => |*entry| {
            entry.provider_replay = null;
            entry.execution.tool_steps = try stepsWithoutReasoning(arena, entry.execution.tool_steps);
        },
        .interrupted => |*entry| entry.execution.tool_steps = try stepsWithoutReasoning(arena, entry.execution.tool_steps),
        .compacted_summary => {},
    };
    return copies;
}

fn stepsWithoutReasoning(arena: Allocator, steps: []types.ToolExecutionStep) ![]types.ToolExecutionStep {
    const copies = try arena.dupe(types.ToolExecutionStep, steps);
    for (copies) |*step| step.provider_replay = null;
    return copies;
}

/// After a restore from the log, which reads every turn with its reasoning:
/// when the newest checkpoint that replaces the context before it says its
/// kept turns go without their reasoning (`checkpoint.Payload.kept_reasoning`,
/// D125), marks it so and drops the reasoning of the raw turns it kept, the
/// turn running then among them, as `withoutReasoning` does. `alloc` owns
/// `history` and frees each dropped replay.
pub fn dropKeptReasoning(alloc: Allocator, history: []types.HistoryTurn) Allocator.Error!void {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const entry = switch (history[index]) {
            .compacted_summary => |*entry| entry,
            .assistant, .interrupted => continue,
        };
        if (!checkpoint.replacesPriorContext(entry.summary)) continue;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const payload = try checkpoint.parse(arena_state.allocator(), entry.summary) orelse return;
        const kept = payload.kept_reasoning orelse return;
        if (!std.mem.eql(u8, kept, checkpoint.kept_reasoning_dropped)) return;
        entry.kept_without_reasoning = true;
        var raw: usize = 0;
        for (history[index + 1 ..]) |*turn| {
            if (raw >= entry.kept_turns) break;
            const execution = switch (turn.*) {
                .assistant => |*kept_turn| blk: {
                    if (kept_turn.provider_replay) |replay| types.freeProviderReplay(alloc, replay);
                    kept_turn.provider_replay = null;
                    break :blk &kept_turn.execution;
                },
                .interrupted => |*kept_turn| &kept_turn.execution,
                .compacted_summary => continue,
            };
            for (execution.tool_steps) |*step| {
                if (step.provider_replay) |replay| types.freeProviderReplay(alloc, replay);
                step.provider_replay = null;
            }
            raw += 1;
        }
        return;
    }
}

/// The model whose reasoning a raw turn kept right after fx's own summary
/// still binds, or null. A session fx saved before its summary kept no such
/// turn holds them; the request after the summary sends that reasoning after
/// a summary the model never read, and the provider refuses it. Turns written
/// after the summary are not kept ones (`CompactedSummaryHistoryTurn.kept_turns`).
/// `binds` answers `modelBindsReasoning(model)` for the route.
pub fn keptReasoningToRefold(arena: Allocator, history: []const types.HistoryTurn, binds: anytype) !?[]const u8 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const entry = switch (history[index]) {
            .compacted_summary => |entry| entry,
            .assistant, .interrupted => continue,
        };
        if (!checkpoint.replacesPriorContext(entry.summary)) continue;
        // A block whose provider fx cannot name goes as fx's text and keeps
        // nothing, so the turns after it are fx's kept ones.
        if (try checkpoint.providerBlock(arena, entry.summary)) |block| {
            if (model_provider.parse(block.provider) != null) return null;
        }
        // The kept turns are the raw ones after it; a note beside the
        // summary, as an open that cut a cycle adds, is not one.
        const after = history[index + 1 ..];
        var end: usize = 0;
        var raw: usize = 0;
        while (end < after.len and raw < entry.kept_turns) : (end += 1) {
            if (after[end] != .compacted_summary) raw += 1;
        }
        return boundReasoningModel(binds, after[0..end]);
    }
    return null;
}

/// The first model among `turns`' replies whose provider binds their
/// reasoning, or null when no reply's reasoning is bound. `binds` answers
/// `modelBindsReasoning(model)`.
fn boundReasoningModel(binds: anytype, turns: []const types.HistoryTurn) ?[]const u8 {
    for (turns) |turn| {
        const execution = switch (turn) {
            .assistant => |entry| blk: {
                if (entry.provider_replay) |replay| {
                    if (binds.modelBindsReasoning(replay.source.model)) return replay.source.model;
                }
                break :blk entry.execution;
            },
            .interrupted => |entry| entry.execution,
            .compacted_summary => continue,
        };
        for (execution.tool_steps) |step| {
            const replay = step.provider_replay orelse continue;
            if (binds.modelBindsReasoning(replay.source.model)) return replay.source.model;
        }
    }
    return null;
}

/// Asks the conversation's own model for its compaction block over the older
/// part, sent exactly as before, or over everything the agent was about to
/// send when the turn in progress is compacted too. The block replaces the
/// older part and the kept turns follow it unchanged
/// (`tests/tla/compaction/ProviderCompaction.tla` KeepCompaction and
/// WholeCompaction). The checkpoint also holds fx's exact text of the same
/// turns, written without asking any model, which every other model reads.
/// Null when the provider writes no block; nothing is saved but the turn and
/// tool call records.
fn compactWithProvider(
    work: Allocator,
    request: Request,
    arena: *std.heap.ArenaAllocator,
    chosen: window.Window,
    earlier: ?summarize.Compacted,
    turns: []const summarize.Turn,
) !?Result {
    const out = arena.allocator();
    const caller = request.caller;
    const trace_ctx = request.trace_ctx;
    var summarizer: model.Summarizer = .{ .caller = caller, .cancel_flag = request.cancel_flag, .trace_ctx = trace_ctx };
    var exact = try summarize.compact(work, .{
        .model = caller.model,
        .earlier = earlier,
        .turns = turns,
        .last_turn_open = chosen.splitsLastTurn(),
        .kept = try turnsFrom(out, chosen.kept, request.append_messages),
        .max_text_tokens = request.size.compactedTokens(),
        .notes = false,
        .toolbox_name = request.toolbox_name,
        .toolbox_opened = request.toolbox_opened,
    }, summarizer.model(), request.records);
    defer exact.deinit();
    const is_bg = (comptime debug_trace.async_compaction_enabled) and request.background;
    const older: ?[]const types.ChatMessage = if (is_bg or chosen.splitsLastTurn()) null else try olderMessages(out, request.history, chosen.older, request.append_messages);
    {
        var older_buf: [20]u8 = undefined;
        trace.info(trace_ctx, .provider_start, "model={s} path=provider_block whole={s} older_messages={s}", .{
            caller.model,
            if (older == null) "true" else "false",
            trace.optUsize(&older_buf, if (older) |messages| messages.len else null),
        });
    }
    // The row moves while the provider writes its block, as it does while a
    // summary request waits (`src/core/output/compaction_progress.zig`).
    if (request.progress) |reported| if (reported.asked_fn) |asked| asked(reported.context);
    const reply = try caller.vtable.compact_with_provider.?(caller.context, out, .{ .older = older, .cancel_flag = request.cancel_flag, .trace_ctx = trace_ctx });
    const block = switch (reply) {
        .block => |block| block,
        .failed => |failure| {
            trace.failure(trace_ctx, .provider_block_failed, "model={s} reason={s} {s}; fx writes its own summary and keeps the latest turns without their reasoning", .{ caller.model, @tagName(failure.reason), failure.detail });
            Progress.ownSummary(request.progress, .{ .block_failed = failure.reason });
            return null;
        },
    };
    var payload = exact.compacted;
    payload.provider = .{
        .provider = block.provider,
        .model = caller.model,
        .text = block.text,
        .parts_json = block.parts_json,
        .kept_turns = chosen.retained_history.len,
        .runtime_context = request.runtime_context,
        .reasoning_anchor = request.reasoning_anchor,
    };
    payload.toolbox_menu = request.toolbox_menu;
    if (request.size.usable_tokens) |usable| if (request.measure_rebuilt) |measurer| {
        if (!try providerBlockFits(work, request, chosen, payload, exact.compacted, usable, measurer)) return null;
    };
    trace.info(trace_ctx, .provider_completed, "model={s} path=provider_block text_bytes={d} parts_bytes={d} turns={d} tools={d}", .{ caller.model, block.text.len, block.parts_json.len, exact.compacted.turn_count, exact.compacted.tool_count });
    return try finished(arena, request.history, chosen, payload, exact.text, false);
}

/// Returns whether `payload`'s provider block fits within `usable` on the
/// caller's rebuilt request, or is no larger than `exact`'s local fallback.
fn providerBlockFits(
    work: Allocator,
    request: Request,
    chosen: window.Window,
    payload: checkpoint.Payload,
    exact: checkpoint.Payload,
    usable: usize,
    measurer: RebuiltMeasure,
) !bool {
    var scratch_state: std.heap.ArenaAllocator = .init(work);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const candidate = try checkpoint.encode(scratch, payload);
    const rebuilt_tokens = (try measurer.measure_fn(
        measurer.context,
        scratch,
        candidate,
        chosen.retained_history,
        chosen.cut,
        false,
    )) orelse return true;
    if (rebuilt_tokens <= usable) return true;

    _ = scratch_state.reset(.retain_capacity);
    const drop_kept_reasoning = request.caller.bindsReasoning();
    var fallback = exact;
    fallback.provider = null;
    fallback.toolbox_menu = request.toolbox_menu;
    fallback.runtime_context = request.summary_runtime_context;
    if (drop_kept_reasoning) fallback.kept_reasoning = checkpoint.kept_reasoning_dropped;
    const fallback_summary = try checkpoint.encode(scratch, fallback);
    const fallback_kept = if (drop_kept_reasoning) try withoutReasoning(scratch, chosen.retained_history) else chosen.retained_history;
    const fallback_tokens = (try measurer.measure_fn(
        measurer.context,
        scratch,
        fallback_summary,
        fallback_kept,
        chosen.cut,
        drop_kept_reasoning,
    )) orelse return true;
    if (rebuilt_tokens <= fallback_tokens) return true;

    trace.failure(
        request.trace_ctx,
        .provider_block_failed,
        "model={s} reason=too_large rebuilt_tokens={d} fallback_tokens={d} usable_tokens={d}; fx writes its own summary and keeps the latest turns without their reasoning",
        .{ request.caller.model, rebuilt_tokens, fallback_tokens, usable },
    );
    Progress.ownSummary(request.progress, .{ .block_failed = .overflow });
    return false;
}

fn latestCompactionCount(history: []const types.HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| {
        if (turn == .compacted_summary) count = @max(count, turn.compacted_summary.compaction_count);
    }
    return count;
}

/// The previous compaction. A checkpoint from before this format becomes an
/// earlier summary, with its exact user messages when its state file is
/// readable.
fn earlierFrom(arena: Allocator, store: ?Store, earlier: ?[]const u8) !?summarize.Compacted {
    const saved = earlier orelse return null;
    if (try checkpoint.parse(arena, saved)) |payload| return payload;
    if (try legacyEarlier(arena, store, saved)) |legacy| return legacy;
    // An unreadable checkpoint may have saved turns, tool calls and ledgers
    // already; numbering after them keeps the new ones from replacing them.
    const highest: records.Highest = if (store) |kept| try records.highestSaved(arena, kept) else .{};
    if (highest.turns > 0 or highest.tools > 0 or highest.ledgers > 0) trace.log(false, "earlier checkpoint unreadable; new records are numbered after the saved ones turns={d} tools={d} ledgers={d}", .{ highest.turns, highest.tools, highest.ledgers });
    return .{ .earlier = saved, .turn_count = highest.turns, .tool_count = highest.tools, .ledger_count = highest.ledgers };
}

/// The first user message starts each turn, with who wrote it; later ones
/// are messages the user added while it ran. Notes that fx itself added stay
/// notes, so they never count as user messages.
fn turnsFrom(arena: Allocator, history: []const types.HistoryTurn, append_messages: AppendMessages) ![]const summarize.Turn {
    var turns: std.ArrayList(summarize.Turn) = .empty;
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    for (history, 0..) |turn, index| {
        if (turn == .compacted_summary) continue;
        messages.clearRetainingCapacity();
        try append_messages(arena, &messages, history[index .. index + 1]);
        var projected = messages.items;
        var user: []const u8 = "";
        var author: types.MessageAuthor = .user;
        var user_images: std.ArrayList(checkpoint.ImageRef) = .empty;
        var images: std.ArrayList(checkpoint.ImageRef) = .empty;
        if (projected.len > 0 and projected[0].role == .user and projected[0].context_origin == .user_turn and !projected[0].restored_steering) {
            user = try userText(arena, projected[0]);
            author = projected[0].author;
            try appendImageRefs(arena, &user_images, projected[0]);
            projected = projected[1..];
        }
        var items: std.ArrayList(summarize.Item) = .empty;
        for (projected) |message| {
            try appendItems(arena, &items, message);
            if (message.role == .user and message.context_origin == .user_turn) try appendImageRefs(arena, &images, message);
        }
        try turns.append(arena, .{ .user = user, .author = author, .items = items.items, .user_images = user_images.items, .images = images.items });
    }
    return turns.items;
}

/// A checkpoint from the previous compactor keeps its user messages word for
/// word in a state file; those carry over exactly instead of being
/// summarized again. Null when the state file is missing or does not match.
fn legacyEarlier(arena: Allocator, store: ?Store, summary: []const u8) !?summarize.Compacted {
    const ref = checkpoint.legacyStateRef(summary) orelse return null;
    const bytes = try records.readExact(arena, store orelse return null, ref.handle, ref.bytes) orelse return null;
    return checkpoint.parseLegacyState(arena, ref, bytes);
}

/// Adds the saved file of each image `message` carried, in order.
fn appendImageRefs(arena: Allocator, images: *std.ArrayList(checkpoint.ImageRef), message: types.ChatMessage) Allocator.Error!void {
    for (message.images) |image| try images.append(arena, .{ .id = image.id, .path = image.savedPath() });
}

fn appendItems(arena: Allocator, items: *std.ArrayList(summarize.Item), message: types.ChatMessage) !void {
    const content = message.content orelse "";
    switch (message.role) {
        // A saved turn's context notes come back as system messages, which
        // are fx's context, not the conversation, and never reach the
        // summarizer's messages (D93).
        .system => {},
        .user => if (message.context_origin == .user_turn) {
            try items.append(arena, .{ .user = try userText(arena, message) });
        } else if (content.len > 0) {
            try items.append(arena, .{ .note = if (message.permission_feedback)
                try arena.print("Permission feedback: {s}", .{content})
            else
                content });
        },
        .assistant => {
            if (content.len > 0) try items.append(arena, .{ .assistant = content });
            for (message.tool_calls) |call| {
                try items.append(arena, .{ .tool_call = .{ .id = call.id, .name = call.name, .arguments = call.arguments_json } });
            }
        },
        .tool => try items.append(arena, .{ .tool_result = .{
            .call_id = message.tool_call_id orelse "",
            .name = message.tool_name orelse "",
            .output = content,
            .saved_output = savedOutputHandle(message.tool_result_memory, content),
            .failed = message.tool_result_status == .failure,
            .answers = if (message.user_answer) try questionAnswers(arena, content) else &.{},
        } }),
    }
}

/// A user message as the compaction keeps it: its text, with a note for
/// each image it carried. The images leave the conversation with the turn,
/// so the note tells the model one was there and where the session saved
/// it. Another agent's message keeps its frame first, so it is never shown
/// as the user's (`checkpoint.agentOpener`).
fn userText(arena: Allocator, message: types.ChatMessage) Allocator.Error![]const u8 {
    const content = message.content orelse "";
    if (message.images.len == 0) return content;
    var notes: std.Io.Writer.Allocating = .init(arena);
    for (message.images) |image| checkpoint.writeImageNote(&notes.writer, image.id, image.savedPath()) catch return error.OutOfMemory;
    const written = notes.written();
    if (agent_frame.isFrame(content)) return std.mem.concat(arena, u8, &.{ content, "\n", written[0 .. written.len - 1] });
    return std.mem.concat(arena, u8, &.{ written, content });
}

/// The user's answers in a question tool's result. None when the result does
/// not list answers, as when the question was not answered.
fn questionAnswers(arena: Allocator, output: []const u8) Allocator.Error![]const []const u8 {
    return try types.questionAnswers(arena, output) orelse &.{};
}

/// A caller whose provider binds the reasoning of Anthropic models only. It
/// sends nothing.
const AnthropicBinds = struct {
    fn bindsReasoning(_: *anyopaque, reply_model: []const u8) bool {
        return std.mem.startsWith(u8, reply_model, "anthropic/");
    }
    const vtable: ModelCaller.VTable = .{ .capabilities = undefined, .send = undefined, .binds_reasoning = bindsReasoning };
    const no_policy: ModelCaller.VTable = .{ .capabilities = undefined, .send = undefined };
};

test "findsTurns says what compact's first step decides: one turn stays, two leave the older one, and a fold takes every turn" {
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    const size: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 };
    const route: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" };
    try std.testing.expect(!try findsTurns(std.testing.allocator, history[0..1], size, route, false, .{}));
    try std.testing.expect(try findsTurns(std.testing.allocator, history[0..2], size, route, false, .{}));
    try std.testing.expect(try findsTurns(std.testing.allocator, &history, size, route, false, .{}));
    try std.testing.expect(try findsTurns(std.testing.allocator, history[0..1], size, route, true, .{}));
    try std.testing.expect(!try findsTurns(std.testing.allocator, history[0..0], size, route, true, .{}));
}

test "a kept turn's reasoning counts as bound only when its model's provider binds it" {
    var unused: u8 = 0;
    const caller: ModelCaller = .{
        .context = &unused,
        .vtable = &AnthropicBinds.vtable,
        .model = "google/gemini-3-flash",
        .provider = .gateway,
        .credential_source = null,
    };
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    var claude_steps = [_]types.ToolExecutionStep{.{ .provider_replay = claude }};
    var gemini_steps = [_]types.ToolExecutionStep{.{ .provider_replay = gemini }};
    const plain: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a") } };
    const unbound: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini, .execution = .{ .tool_steps = &gemini_steps } } };
    const bound_answer: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = claude } };
    const bound_step: types.HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("q") }, .execution = .{ .tool_steps = &claude_steps } } };

    // A turn with no replay, or one whose model does not bind, stays kept.
    try std.testing.expect(boundReasoningModel(caller, &.{ plain, unbound }) == null);
    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", boundReasoningModel(caller, &.{ plain, bound_answer }).?);
    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", boundReasoningModel(caller, &.{ unbound, bound_step }).?);
    // A caller with no policy counts no other model's reasoning as bound.
    var no_policy = caller;
    no_policy.vtable = &AnthropicBinds.no_policy;
    try std.testing.expect(boundReasoningModel(no_policy, &.{bound_answer}) == null);
}

test "a finished turn counts as bound when only one of its tool steps holds bound reasoning" {
    var unused: u8 = 0;
    const caller: ModelCaller = .{
        .context = &unused,
        .vtable = &AnthropicBinds.vtable,
        .model = "google/gemini-3-flash",
        .provider = .gateway,
        .credential_source = null,
    };
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    var steps = [_]types.ToolExecutionStep{ .{ .provider_replay = gemini }, .{ .provider_replay = claude } };
    // The answer's own replay does not bind, so only the second tool step
    // makes the turn bound.
    const bound_step: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini, .execution = .{ .tool_steps = &steps } } };

    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", boundReasoningModel(caller, &.{bound_step}) orelse "none");
}

test "turns fx's own summary kept with reasoning a provider binds are found, and turns written after it are not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const AnthropicOnly = struct {
        pub fn modelBindsReasoning(_: @This(), reply_model: []const u8) bool {
            return std.mem.startsWith(u8, reply_model, "anthropic/");
        }
    };
    const binds: AnthropicOnly = .{};
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-4.6" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    const signed: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = claude } };
    const unbound: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini } };
    const fx_summary = "fx-compactor-v1\n{\"earlier\":\"e\"}";
    const block = "fx-compactor-v1\n{\"entries\":[],\"used\":[],\"earlier\":\"\",\"turns\":[],\"provider\":{\"provider\":\"gateway\",\"model\":\"anthropic/claude-sonnet-4.6\",\"text\":\"sum\",\"parts_json\":\"[]\",\"kept_turns\":2}}";
    const summary = struct {
        fn turn(text: []const u8, kept: usize) types.HistoryTurn {
            return .{ .compacted_summary = .{ .summary = @constCast(text), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = kept } };
        }
    }.turn;

    // Two kept turns Claude signed: found.
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", (try keptReasoningToRefold(arena, &.{ summary(fx_summary, 2), unbound, signed, signed }, binds)).?);
    // Turns written after the summary are not kept ones, even when signed.
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(fx_summary, 1), unbound, signed }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(fx_summary, 0), signed }, binds) == null);
    // Kept turns no provider binds, a provider's block, and no summary at
    // all need nothing.
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(fx_summary, 2), unbound, unbound }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ summary(block, 2), signed, signed }, binds) == null);
    try std.testing.expect(try keptReasoningToRefold(arena, &.{ signed, signed }, binds) == null);
    // A block whose provider fx cannot name goes as fx's text, so its kept
    // turns are fx's kept ones.
    const unnamed_block = "fx-compactor-v1\n{\"entries\":[],\"used\":[],\"earlier\":\"\",\"turns\":[],\"provider\":{\"provider\":\"no such\\u001bprovider\",\"model\":\"anthropic/claude-sonnet-4.6\",\"text\":\"sum\",\"parts_json\":\"[]\",\"kept_turns\":2}}";
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", (try keptReasoningToRefold(arena, &.{ summary(unnamed_block, 2), signed, signed }, binds)).?);
    // A count past the history's end reads what is there.
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", (try keptReasoningToRefold(arena, &.{ summary(fx_summary, 9), signed }, binds)).?);
}

/// What an open that cut a cycle reads the model after the summary
/// (`open_cut_model_note` in `src/core/session/session_adapter.zig`).
const test_open_cut_note = "Older turns of this conversation were not loaded because they are too large. Ask the person if you need them.";

test "the turns fx's own summary kept follow a note beside it, as an open that cut a cycle adds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const AnthropicOnly = struct {
        pub fn modelBindsReasoning(_: @This(), reply_model: []const u8) bool {
            return std.mem.startsWith(u8, reply_model, "anthropic/");
        }
    };
    const claude: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-4.6" }, .parts_json = "[]" };
    const gemini: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "google/gemini-3-flash" }, .parts_json = "[]" };
    const signed: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = claude } };
    const unbound: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a"), .provider_replay = gemini } };
    const fx_summary: types.HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\"}"), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 2 } };
    const note: types.HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast(test_open_cut_note), .removed_turn_count = 0, .compaction_count = 0 } };

    // The second kept turn, which Claude signed, counts though the note
    // stands between the summary and the kept turns.
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.6", (try keptReasoningToRefold(arena_state.allocator(), &.{ fx_summary, note, unbound, signed }, AnthropicOnly{})) orelse "none");
}

test "a compaction after an open that cut a cycle builds on the earlier checkpoint, not the note beside it" {
    const Fake = struct {
        older_has_checkpoint: bool = false,
        older_has_note: bool = false,

        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        // Every summary request fails, so fx's own summary is the exact text
        // of the compacted turns.
        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn writeBlock(context: *anyopaque, alloc: Allocator, call: ProviderCall) CallError!ProviderReply {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (call.older orelse &.{}) |message| {
                const content = message.content orelse continue;
                if (std.mem.find(u8, content, "\"turn_count\":7") != null) self.older_has_checkpoint = true;
                if (std.mem.eql(u8, content, test_open_cut_note)) self.older_has_note = true;
            }
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.dupe(u8, "provider summary"), .parts_json = try alloc.dupe(u8, "[]") } };
        }

        // Each summary goes as its text, so the block's request shows which
        // ones it was sent.
        fn appendSummaries(alloc: Allocator, messages: *std.ArrayList(types.ChatMessage), turns: []const types.HistoryTurn) AppendMessagesError!void {
            for (turns) |turn| if (turn == .compacted_summary) try messages.append(alloc, .{ .role = .user, .content = turn.compacted_summary.summary });
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    // As an open restores it: the earlier compaction's checkpoint, which
    // numbered 7 turns, the note for the turns the open left out, and the
    // turns it loaded.
    var history: [8]types.HistoryTurn = undefined;
    history[0] = .{ .compacted_summary = .{ .summary = @constCast("fx-compactor-v1\n{\"turn_count\":7,\"tool_count\":3}"), .removed_turn_count = 7, .compaction_count = 1 } };
    history[1] = .{ .compacted_summary = .{ .summary = @constCast(test_open_cut_note), .removed_turn_count = 0, .compaction_count = 0 } };
    for (history[2..]) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };

    // fx's own summary numbers the turns it compacts after the earlier ones.
    var fake: Fake = .{};
    var own = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Fake.appendSummaries,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &fake,
            .vtable = &.{ .capabilities = Fake.capabilities, .send = Fake.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer own.deinit();
    const payload = (try checkpoint.parse(arena_state.allocator(), own.checkpoint.summary)).?;
    try std.testing.expectEqual(@as(usize, 7 + 6 - own.retained_history.len), payload.turn_count);
    try std.testing.expectEqual(@as(usize, 3), payload.tool_count);

    // The provider reads where the agent's request starts: the checkpoint,
    // then the note beside it.
    var block = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Fake.appendSummaries,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &fake,
            .vtable = &.{ .capabilities = Fake.capabilities, .send = Fake.send, .compact_with_provider = Fake.writeBlock },
            .model = "openai/gpt-6.1-sol",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .sends_after_conversation = true,
            .provider_compaction = .openai,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer block.deinit();
    try std.testing.expect(fake.older_has_checkpoint);
    try std.testing.expect(fake.older_has_note);
}

test "fx's own summary counts the raw turns it keeps, as a resumed session counts them" {
    const Refusing = struct {
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        // Every summary request fails, so the summary is the exact text of
        // the compacted turns.
        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    var result = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Refusing.appendNothing,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Refusing.capabilities, .send = Refusing.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer result.deinit();
    try std.testing.expect(result.retained_history.len > 0);
    try std.testing.expectEqual(result.retained_history.len, result.checkpoint.kept_turns);

    // Everything compacted keeps none.
    var everything = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Refusing.appendNothing,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Refusing.capabilities, .send = Refusing.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
        .fold_every_turn = true,
    })).?;
    defer everything.deinit();
    try std.testing.expectEqual(@as(usize, 0), everything.retained_history.len);
    try std.testing.expectEqual(@as(usize, 0), everything.checkpoint.kept_turns);
}

test "fx's own summary on a model that binds its reasoning keeps the 4 latest turns, without their reasoning" {
    const Refused = struct {
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        // Every summary request fails too, so the summary is the exact text
        // of the compacted turns.
        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn refuseBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn binds(_: *anyopaque, _: []const u8) bool {
            return true;
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    const writer = "anthropic/claude-sonnet-5";
    const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = writer }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"signed thinking\"}]" };
    var steps: [6][1]types.ToolExecutionStep = undefined;
    var history: [6]types.HistoryTurn = undefined;
    for (&history, &steps) |*turn, *step| {
        step.* = .{.{ .assistant = @constCast("reading"), .provider_replay = replay }};
        turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer"), .provider_replay = replay, .execution = .{ .tool_steps = step } } };
    }
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var result = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Refused.appendNothing,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Refused.capabilities, .send = Refused.send, .compact_with_provider = Refused.refuseBlock, .binds_reasoning = Refused.binds },
            .model = writer,
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .sends_after_conversation = true,
            .provider_compaction = .anthropic,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer result.deinit();
    // The provider refused its block: the 4 latest turns stay, as after a
    // block, and the oldest two are summarized.
    try std.testing.expectEqual(@as(usize, 4), result.retained_history.len);
    try std.testing.expectEqual(@as(usize, 4), result.checkpoint.kept_turns);
    // Their reasoning would follow a summary the model never read, so they
    // go as another model's turns do: their text and calls, no reasoning
    // (`tests/tla/compaction/ProviderCompaction.tla` AsText).
    for (result.retained_history) |turn| {
        try std.testing.expect(turn.assistant.provider_replay == null);
        try std.testing.expectEqualStrings("answer", turn.assistant.assistant);
        try std.testing.expect(turn.assistant.execution.tool_steps[0].provider_replay == null);
        try std.testing.expectEqualStrings("reading", turn.assistant.execution.tool_steps[0].assistant.?);
    }
    // The caller's history is not changed, and the session's own copy drops
    // the same reasoning (`session.prepareCompactedHistory`).
    try std.testing.expect(history[5].assistant.provider_replay != null);
    try std.testing.expect(result.checkpoint.kept_without_reasoning);

    // A model whose reasoning nothing binds keeps the same turns with it.
    var unbound = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Refused.appendNothing,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Refused.capabilities, .send = Refused.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer unbound.deinit();
    try std.testing.expectEqual(@as(usize, 4), unbound.retained_history.len);
    try std.testing.expect(!unbound.checkpoint.kept_without_reasoning);
    for (unbound.retained_history) |turn| try std.testing.expect(turn.assistant.provider_replay != null);
}

test "a restore drops the kept turns' reasoning only when the checkpoint says they go without it" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |dropped| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var payload: checkpoint.Payload = .{ .turn_count = 1 };
        if (dropped) payload.kept_reasoning = checkpoint.kept_reasoning_dropped;
        const summary = try checkpoint.encode(arena_state.allocator(), payload);
        // The saved marker reads back; an older payload has none.
        try std.testing.expectEqual(dropped, (try checkpoint.parse(arena_state.allocator(), summary)).?.kept_reasoning != null);
        const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-5" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"signed\"}]" };
        const steps = try alloc.alloc(types.ToolExecutionStep, 1);
        defer alloc.free(steps);
        steps[0] = .{ .provider_replay = try types.dupeProviderReplay(alloc, replay) };
        var history = [_]types.HistoryTurn{
            .{ .compacted_summary = .{ .summary = summary, .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 1 } },
            .{ .assistant = .{ .user = .{ .text = @constCast("kept") }, .assistant = @constCast("kept answer"), .provider_replay = try types.dupeProviderReplay(alloc, replay), .execution = .{ .tool_steps = steps } } },
        };
        try dropKeptReasoning(alloc, &history);
        try std.testing.expectEqual(dropped, history[0].compacted_summary.kept_without_reasoning);
        try std.testing.expectEqual(dropped, history[1].assistant.provider_replay == null);
        try std.testing.expectEqual(dropped, steps[0].provider_replay == null);
        try std.testing.expectEqualStrings("kept answer", history[1].assistant.assistant);
        if (history[1].assistant.provider_replay) |left| types.freeProviderReplay(alloc, left);
        if (steps[0].provider_replay) |left| types.freeProviderReplay(alloc, left);
    }
}

test "a provider's block counts the raw turns it keeps, as fx's own summary does" {
    const Provider = struct {
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        // fx's text of the compacted turns asks no model, so nothing is sent.
        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn writeBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.dupe(u8, "provider summary"), .parts_json = try alloc.dupe(u8, "[]") } };
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    var result = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = Provider.appendNothing,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Provider.capabilities, .send = Provider.send, .compact_with_provider = Provider.writeBlock },
            .model = "openai/gpt-6.1-sol",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .sends_after_conversation = true,
            .provider_compaction = .openai,
        },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer result.deinit();
    try std.testing.expect((try checkpoint.providerBlock(arena_state.allocator(), result.checkpoint.summary)) != null);
    try std.testing.expect(result.retained_history.len > 0);
    // A session that stays open after the compaction reads the same kept
    // turns as a resume of it (`Agent.restoreRequestTokenCalibration`).
    try std.testing.expectEqual(result.retained_history.len, result.checkpoint.kept_turns);
}

test "a provider's block over a text past its room folds fx's text into its ledger, keeps the block and kept turns, and sends no summary request" {
    const Provider = struct {
        var sends: usize = 0;
        var blocks: usize = 0;

        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            sends += 1;
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn writeBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            blocks += 1;
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.print("provider summary {d}", .{blocks}), .parts_json = try alloc.dupe(u8, "[]") } };
        }

        // Each turn as the model saw it: its user message, then its reply.
        fn appendTurns(alloc: Allocator, messages: *std.ArrayList(types.ChatMessage), turns: []const types.HistoryTurn) AppendMessagesError!void {
            for (turns) |turn| switch (turn) {
                .assistant => |entry| {
                    try messages.append(alloc, .{ .role = .user, .content = entry.user.text, .context_origin = .user_turn });
                    try messages.append(alloc, .{ .role = .assistant, .content = entry.assistant });
                },
                else => {},
            };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = records.MemoryStore{ .alloc = std.testing.allocator };
    defer store.deinit();
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    const caller: ModelCaller = .{
        .context = &unused,
        .vtable = &.{ .capabilities = Provider.capabilities, .send = Provider.send, .compact_with_provider = Provider.writeBlock },
        .model = "openai/gpt-6.1-sol",
        .provider = .gateway,
        .credential_source = .ai_gateway_api_key,
        .sends_after_conversation = true,
        .provider_compaction = .openai,
    };
    const token_estimate = @import("../shared/token_estimate.zig");
    // Turns of about 600 tokens: the newest two stay after the block, and
    // fx's text has room for about five.
    const size: Size = .{ .compact_at_tokens = 12_000, .usable_tokens = 120_000 };
    const turn_text = text_utils.repeat("words ", 200);
    var history: std.ArrayList(types.HistoryTurn) = .empty;
    for (0..8) |n| try history.append(arena, .{ .assistant = .{ .user = .{ .text = try arena.print("ASK_{d} {s}", .{ n, turn_text }) }, .assistant = try arena.print("REPLY_{d} {s}", .{ n, turn_text }) } });
    var first = (try compact(std.testing.allocator, std.testing.allocator, .{ .history = history.items, .append_messages = Provider.appendTurns, .toolbox_name = null, .toolbox_opened = null, .size = size, .caller = caller, .records = store.store(), .cancel_flag = &cancel, .trace_ctx = .{} })).?;
    defer first.deinit();
    const first_payload = (try checkpoint.parse(arena, first.checkpoint.summary)).?;
    try std.testing.expectEqual(@as(usize, 0), first_payload.ledger_count);

    // The next turns go after the first checkpoint and the turns it kept.
    var next_history: std.ArrayList(types.HistoryTurn) = .empty;
    try next_history.append(arena, .{ .compacted_summary = first.checkpoint });
    try next_history.appendSlice(arena, first.retained_history);
    for (8..16) |n| try next_history.append(arena, .{ .assistant = .{ .user = .{ .text = try arena.print("ASK_{d} {s}", .{ n, turn_text }) }, .assistant = try arena.print("REPLY_{d} {s}", .{ n, turn_text }) } });
    var second = (try compact(std.testing.allocator, std.testing.allocator, .{ .history = next_history.items, .append_messages = Provider.appendTurns, .toolbox_name = null, .toolbox_opened = null, .size = size, .caller = caller, .records = store.store(), .cancel_flag = &cancel, .trace_ctx = .{} })).?;
    defer second.deinit();

    const payload = (try checkpoint.parse(arena, second.checkpoint.summary)).?;
    // The block and the turns it keeps are the provider's, as before.
    const block = (try checkpoint.providerBlock(arena, second.checkpoint.summary)).?;
    try std.testing.expectEqualStrings("provider summary 2", block.text);
    try std.testing.expect(second.retained_history.len > 0);
    try std.testing.expectEqual(second.retained_history.len, second.checkpoint.kept_turns);
    // fx's text of the turns stays within its room: the first compaction's
    // turns left it, saved whole as L1, which the text names.
    try std.testing.expectEqual(@as(usize, 1), payload.ledger_count);
    const ledger_text = (try store.store().read(arena, "compacted-L1.txt", 1 << 20));
    try std.testing.expect(std.mem.find(u8, ledger_text, "ASK_0 ") != null);
    try std.testing.expect(std.mem.find(u8, second.model_text, "ASK_0 ") == null);
    try std.testing.expect(std.mem.find(u8, second.model_text, "Earlier compactions are saved whole as L1") != null);
    for (payload.turns) |turn| try std.testing.expect(turn.number > first_payload.turn_count);
    try std.testing.expect(token_estimate.textTokens(second.model_text) <= size.compactedTokens());
    // No model wrote any of it.
    try std.testing.expectEqual(@as(usize, 0), Provider.sends);
    try std.testing.expectEqual(@as(usize, 2), Provider.blocks);
}

test "after the provider refused its block, fx's exact text takes its place and every later turn stays without its reasoning, with no model call" {
    const Provider = struct {
        var sends: usize = 0;
        var blocks: usize = 0;

        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            sends += 1;
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn writeBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            blocks += 1;
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.dupe(u8, "provider summary"), .parts_json = try alloc.dupe(u8, "[]") } };
        }

        fn binds(_: *anyopaque, _: []const u8) bool {
            return true;
        }

        fn appendTurns(alloc: Allocator, messages: *std.ArrayList(types.ChatMessage), turns: []const types.HistoryTurn) AppendMessagesError!void {
            for (turns) |turn| switch (turn) {
                .assistant => |entry| {
                    try messages.append(alloc, .{ .role = .user, .content = entry.user.text, .context_origin = .user_turn });
                    try messages.append(alloc, .{ .role = .assistant, .content = entry.assistant });
                },
                else => {},
            };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = records.MemoryStore{ .alloc = std.testing.allocator };
    defer store.deinit();
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    const writer = "anthropic/claude-fable-5.2";
    const caller: ModelCaller = .{
        .context = &unused,
        .vtable = &.{ .capabilities = Provider.capabilities, .send = Provider.send, .compact_with_provider = Provider.writeBlock, .binds_reasoning = Provider.binds },
        .model = writer,
        .provider = .gateway,
        .credential_source = .ai_gateway_api_key,
        .sends_after_conversation = true,
        .provider_compaction = .anthropic,
    };
    const size: Size = .{ .compact_at_tokens = 12_000, .usable_tokens = 120_000 };
    const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = writer }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"signed thinking\"}]" };
    const turn_text = text_utils.repeat("words ", 200);
    var history: std.ArrayList(types.HistoryTurn) = .empty;
    for (0..8) |n| try history.append(arena, .{ .assistant = .{ .user = .{ .text = try arena.print("ASK_{d} {s}", .{ n, turn_text }) }, .assistant = try arena.print("REPLY_{d} {s}", .{ n, turn_text }), .provider_replay = replay } });
    var with_block = (try compact(std.testing.allocator, std.testing.allocator, .{ .history = history.items, .append_messages = Provider.appendTurns, .toolbox_name = null, .toolbox_opened = null, .size = size, .caller = caller, .records = store.store(), .cancel_flag = &cancel, .trace_ctx = .{} })).?;
    defer with_block.deinit();
    try std.testing.expect((try checkpoint.providerBlock(arena, with_block.checkpoint.summary)) != null);
    try std.testing.expect(with_block.retained_history.len > 0);
    try std.testing.expect(with_block.retained_history[0].assistant.provider_replay != null);
    const exact_text = (try checkpoint.modelText(arena, with_block.checkpoint.summary, null)).?;

    // The provider refuses the next request for that block.
    var refused: std.ArrayList(types.HistoryTurn) = .empty;
    try refused.append(arena, .{ .compacted_summary = with_block.checkpoint });
    try refused.appendSlice(arena, with_block.retained_history);
    try refused.append(arena, .{ .assistant = .{ .user = .{ .text = @constCast("ASK_8 newest") }, .assistant = @constCast("REPLY_8 newest"), .provider_replay = replay } });
    const drop: Request = .{ .history = refused.items, .append_messages = Provider.appendTurns, .toolbox_name = null, .toolbox_opened = null, .size = size, .caller = caller, .records = store.store(), .cancel_flag = &cancel, .trace_ctx = .{}, .drop_block = true };
    var dropped = (try compact(std.testing.allocator, std.testing.allocator, drop)).?;
    defer dropped.deinit();
    // The block is gone, and the text fx kept beside it takes its place.
    try std.testing.expect((try checkpoint.providerBlock(arena, dropped.checkpoint.summary)) == null);
    try std.testing.expectEqualStrings(exact_text, dropped.model_text);
    // The turns the block kept and the newest one all stay, as text and calls
    // without their reasoning (`ProviderCompaction.tla` DropBlock).
    try std.testing.expectEqual(with_block.retained_history.len + 1, dropped.retained_history.len);
    try std.testing.expectEqual(dropped.retained_history.len, dropped.checkpoint.kept_turns);
    try std.testing.expect(dropped.checkpoint.kept_without_reasoning);
    // The saved checkpoint says so, so a resume sends them the same way (D125).
    try std.testing.expectEqualStrings(checkpoint.kept_reasoning_dropped, (try checkpoint.parse(arena, dropped.checkpoint.summary)).?.kept_reasoning.?);
    for (dropped.retained_history) |turn| try std.testing.expect(turn.assistant.provider_replay == null);
    try std.testing.expectEqualStrings("ASK_8 newest", dropped.retained_history[dropped.retained_history.len - 1].assistant.user.text);
    // No model wrote any of it, and no second block was asked for.
    try std.testing.expectEqual(@as(usize, 0), Provider.sends);
    try std.testing.expectEqual(@as(usize, 1), Provider.blocks);

    // A checkpoint without a block has nothing to drop.
    const without_block = try arena.dupe(types.HistoryTurn, refused.items);
    without_block[0] = .{ .compacted_summary = dropped.checkpoint };
    var again = drop;
    again.history = without_block;
    try std.testing.expect((try compact(std.testing.allocator, std.testing.allocator, again)) == null);
}

test "a compaction that gets no provider block says why before fx writes its own summary" {
    const Provider = struct {
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn refuseBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            return .{ .failed = .{ .reason = .overflow, .detail = try alloc.dupe(u8, "kind=request_too_large") } };
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    const Told = struct {
        reasons: [2]?OwnSummaryReason = @splat(null),
        count: usize = 0,

        fn report(_: *anyopaque, _: Step) anyerror!void {}

        fn ownSummary(context: *anyopaque, reason: OwnSummaryReason) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reasons[self.count] = reason;
            self.count += 1;
        }
    };
    const Case = struct { sends_after_conversation: bool, overflow: bool, expected: OwnSummaryReason };
    const cases = [_]Case{
        // A compaction outside a turn, such as an ACP /compact.
        .{ .sends_after_conversation = false, .overflow = false, .expected = .no_request },
        // Overflow recovery: the agent's request was refused as too long.
        .{ .sends_after_conversation = false, .overflow = true, .expected = .overflow_recovery },
        // The provider was asked and refused the compaction as too long.
        .{ .sends_after_conversation = true, .overflow = false, .expected = .{ .block_failed = .overflow } },
        // After an overflow the provider is asked first, for the finished
        // turns an earlier request carried, and refuses them too.
        .{ .sends_after_conversation = true, .overflow = true, .expected = .{ .block_failed = .overflow } },
    };
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    for (cases) |case| {
        var told: Told = .{};
        const outcome = compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = Provider.appendNothing,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000, .overflow = case.overflow, .request_tokens = if (case.overflow) 130_000 else null },
            .caller = .{
                .context = &unused,
                .vtable = &.{ .capabilities = Provider.capabilities, .send = Provider.send, .compact_with_provider = Provider.refuseBlock },
                .model = "openai/gpt-6.3-astra",
                .provider = .gateway,
                .credential_source = .ai_gateway_api_key,
                .sends_after_conversation = case.sends_after_conversation,
                .provider_compaction = .openai,
            },
            .progress = .{ .context = &told, .report_fn = Told.report, .own_summary_fn = Told.ownSummary },
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        });
        // fx's own summary then fails here, since `send` refuses it; only the
        // notice before it matters.
        if (outcome) |maybe| {
            if (maybe) |result| {
                var kept = result;
                kept.deinit();
            }
        } else |_| {}
        try std.testing.expectEqual(@as(usize, 1), told.count);
        try std.testing.expectEqualDeep(@as(?OwnSummaryReason, case.expected), told.reasons[0]);
    }
}

test "after an overflow the turn in progress alone goes to fx's own summary, and the provider never gets the request it refused" {
    const Provider = struct {
        var asked: usize = 0;

        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }

        fn send(_: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
            return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=bad_request") } };
        }

        fn writeBlock(_: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
            asked += 1;
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.dupe(u8, "provider summary"), .parts_json = try alloc.dupe(u8, "[]") } };
        }

        fn appendNothing(_: Allocator, _: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {}
    };
    const Told = struct {
        reason: ?OwnSummaryReason = null,

        fn report(_: *anyopaque, _: Step) anyerror!void {}

        fn ownSummary(context: *anyopaque, reason: OwnSummaryReason) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reason = reason;
        }
    };
    var unused: u8 = 0;
    var cancel = std.atomic.Value(bool).init(false);
    const output = text_utils.repeat("result ", 2_000);
    var calls: [3][1]types.ToolCall = undefined;
    var results: [3][1]types.PersistedToolResult = undefined;
    var steps: [3]types.ToolExecutionStep = undefined;
    for (0..3) |index| {
        calls[index] = .{.{ .id = "call", .name = "read_file", .arguments_json = "{}" }};
        results[index] = .{.{ .tool_call_id = @constCast("call"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast(output), .output_bytes = output.len, .stored_output_bytes = output.len }};
        steps[index] = .{ .tool_calls = &calls[index], .tool_results = &results[index] };
    }
    var told: Told = .{};
    const outcome = compact(std.testing.allocator, std.testing.allocator, .{
        .history = &.{},
        .append_messages = Provider.appendNothing,
        .active = .{ .user = .{ .text = @constCast("the only turn") }, .assistant = @constCast(""), .execution = .{ .tool_steps = &steps } },
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000, .overflow = true, .request_tokens = 130_000 },
        .caller = .{
            .context = &unused,
            .vtable = &.{ .capabilities = Provider.capabilities, .send = Provider.send, .compact_with_provider = Provider.writeBlock },
            .model = "anthropic/claude-fable-5.2",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .sends_after_conversation = true,
            .provider_compaction = .anthropic,
        },
        .progress = .{ .context = &told, .report_fn = Told.report, .own_summary_fn = Told.ownSummary },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    });
    // fx's own summary then fails here, since `send` refuses it; only the
    // path matters.
    if (outcome) |maybe| {
        if (maybe) |result| {
            var kept = result;
            kept.deinit();
        }
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), Provider.asked);
    try std.testing.expectEqualDeep(@as(?OwnSummaryReason, .overflow_recovery), told.reason);
}

const FitCheckProvider = struct {
    block_text: []const u8,
    block_parts_json: []const u8 = "[]",
    blocks: usize = 0,
    sends: usize = 0,

    fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
        return .{};
    }

    fn send(context: *anyopaque, alloc: Allocator, _: Call) CallError!Reply {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.sends += 1;
        return .{ .text = try alloc.dupe(u8, "Turn 1\nIn between: none\n") };
    }

    fn writeBlock(context: *anyopaque, alloc: Allocator, _: ProviderCall) CallError!ProviderReply {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.blocks += 1;
        const provider = try alloc.dupe(u8, "gateway");
        errdefer alloc.free(provider);
        const text = try alloc.dupe(u8, self.block_text);
        errdefer alloc.free(text);
        const parts_json = try alloc.dupe(u8, self.block_parts_json);
        return .{ .block = .{ .provider = provider, .text = text, .parts_json = parts_json } };
    }

    fn appendTurns(alloc: Allocator, messages: *std.ArrayList(types.ChatMessage), turns: []const types.HistoryTurn) AppendMessagesError!void {
        for (turns) |turn| switch (turn) {
            .assistant => |entry| {
                try messages.append(alloc, .{ .role = .user, .content = entry.user.text, .context_origin = .user_turn });
                try messages.append(alloc, .{ .role = .assistant, .content = entry.assistant });
            },
            else => {},
        };
    }

    fn caller(self: *@This(), model_name: []const u8, kind: @import("../config/model_capabilities.zig").ProviderCompaction, keeps_turns_after_block: bool) ModelCaller {
        return .{
            .context = self,
            .vtable = &.{ .capabilities = capabilities, .send = send, .compact_with_provider = writeBlock },
            .model = model_name,
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
            .sends_after_conversation = true,
            .provider_compaction = kind,
            .keeps_turns_after_block = keeps_turns_after_block,
        };
    }
};

const FitCheckProgress = struct {
    reason: ?OwnSummaryReason = null,
    count: usize = 0,

    fn report(_: *anyopaque, _: Step) anyerror!void {}

    fn ownSummary(context: *anyopaque, reason: OwnSummaryReason) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.reason = reason;
        self.count += 1;
    }

    fn interface(self: *@This()) Progress {
        return .{ .context = self, .report_fn = report, .own_summary_fn = ownSummary };
    }
};

const FitCheckMeasurer = struct {
    results: []const ?usize = &.{},
    fail: ?anyerror = null,
    calls: usize = 0,
    had_block: [2]bool = .{ false, false },
    dropped_reasoning: [2]bool = .{ false, false },
    fallback_kept_has_replay: bool = false,
    fallback_runtime_context_len: usize = 0,
    candidate_runtime_context_len: usize = 0,

    fn measure(
        context: *anyopaque,
        arena: Allocator,
        summary: []const u8,
        kept_history: []const types.HistoryTurn,
        _: types.ContextHistoryCut,
        drop_kept_reasoning: bool,
    ) anyerror!?usize {
        const self: *@This() = @ptrCast(@alignCast(context));
        const index = self.calls;
        self.calls += 1;
        if (self.fail) |err| return err;
        if (index < 2) {
            const payload = (try checkpoint.parse(arena, summary)).?;
            self.had_block[index] = payload.provider != null;
            self.dropped_reasoning[index] = drop_kept_reasoning;
            if (payload.provider) |block| {
                self.candidate_runtime_context_len = block.runtime_context.len;
            } else {
                self.fallback_runtime_context_len = payload.runtime_context.len;
                for (kept_history) |turn| switch (turn) {
                    .assistant => |entry| if (entry.provider_replay != null) {
                        self.fallback_kept_has_replay = true;
                    },
                    else => {},
                };
            }
        }
        return if (index < self.results.len) self.results[index] else null;
    }

    fn interface(self: *@This()) RebuiltMeasure {
        return .{ .context = self, .measure_fn = measure };
    }
};

fn shortFitCheckHistory() [6]types.HistoryTurn {
    var history: [6]types.HistoryTurn = undefined;
    for (&history) |*turn| {
        turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    }
    return history;
}

test "provider compaction block fit check: discards oversized Anthropic text and OpenAI parts blocks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var history = shortFitCheckHistory();
    history[5].assistant.provider_replay = .{
        .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" },
        .parts_json = "[{\"type\":\"reasoning\"}]",
    };
    const runtime_ctx = [_][]const u8{"kept_rt"};
    const summary_ctx = [_][]const u8{ "fresh_rt_1", "fresh_rt_2" };
    const Case = struct {
        model: []const u8,
        kind: @import("../config/model_capabilities.zig").ProviderCompaction,
        keeps_turns_after_block: bool,
        text: []const u8,
        parts_json: []const u8,
    };
    const cases = [_]Case{
        .{
            .model = "anthropic/claude-fable-5.2",
            .kind = .anthropic,
            .keeps_turns_after_block = true,
            .text = "OVERSIZED_SENTINEL",
            .parts_json = "[]",
        },
        .{
            .model = "openai/gpt-6.3-astra",
            .kind = .openai,
            .keeps_turns_after_block = false,
            .text = "",
            .parts_json = "[{\"type\":\"compaction\",\"encryptedContent\":\"OVERSIZED_SENTINEL\"}]",
        },
    };
    for (cases) |case| {
        var provider: FitCheckProvider = .{ .block_text = case.text, .block_parts_json = case.parts_json };
        var told: FitCheckProgress = .{};
        var measurer: FitCheckMeasurer = .{ .results = &.{ 4_500, 2_000 } };
        var cancel = std.atomic.Value(bool).init(false);
        var result = (try compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = FitCheckProvider.appendTurns,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = .{ .compact_at_tokens = 2_000, .usable_tokens = 4_000 },
            .measure_rebuilt = measurer.interface(),
            .runtime_context = &runtime_ctx,
            .summary_runtime_context = &summary_ctx,
            .caller = provider.caller(case.model, case.kind, case.keeps_turns_after_block),
            .progress = told.interface(),
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        })).?;
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 2), measurer.calls);
        try std.testing.expectEqual([2]bool{ true, false }, measurer.had_block);
        try std.testing.expectEqual([2]bool{ false, true }, measurer.dropped_reasoning);
        try std.testing.expect(!measurer.fallback_kept_has_replay);
        try std.testing.expectEqual(@as(usize, 1), measurer.candidate_runtime_context_len);
        try std.testing.expectEqual(@as(usize, 2), measurer.fallback_runtime_context_len);
        try std.testing.expect((try checkpoint.providerBlock(arena, result.checkpoint.summary)) == null);
        try std.testing.expect(result.checkpoint.kept_without_reasoning);
        try std.testing.expect(std.mem.find(u8, result.model_text, "OVERSIZED_SENTINEL") == null);
        try std.testing.expect(std.mem.find(u8, result.model_text, "question") != null);
        try std.testing.expectEqual(@as(usize, 1), provider.blocks);
        try std.testing.expectEqual(@as(usize, 1), told.count);
        try std.testing.expectEqualDeep(@as(?OwnSummaryReason, .{ .block_failed = .overflow }), told.reason);
    }
}

test "provider compaction block fit check: accepts fitting block without measuring fallback" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = shortFitCheckHistory();
    const parts_json = "[{\"type\":\"compaction\",\"encryptedContent\":\"" ++ text_utils.repeat("a", 3_955) ++ "\"}]";
    for ([_]usize{ 4_000, 10_000 }) |rebuilt| {
        var provider: FitCheckProvider = .{ .block_text = "", .block_parts_json = parts_json };
        var told: FitCheckProgress = .{};
        var measurer: FitCheckMeasurer = .{ .results = &.{ rebuilt, 1 } };
        var cancel = std.atomic.Value(bool).init(false);
        var result = (try compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = FitCheckProvider.appendTurns,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = .{ .compact_at_tokens = 2_000, .usable_tokens = 10_000 },
            .measure_rebuilt = measurer.interface(),
            .caller = provider.caller("openai/gpt-6.1-sol", .openai, true),
            .progress = told.interface(),
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        })).?;
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), measurer.calls);
        try std.testing.expect(measurer.had_block[0]);
        try std.testing.expect(!measurer.dropped_reasoning[0]);
        try std.testing.expect((try checkpoint.providerBlock(arena, result.checkpoint.summary)) != null);
        try std.testing.expectEqual(@as(usize, 0), told.count);
        try std.testing.expectEqual(@as(usize, 0), provider.sends);
    }
}

test "provider compaction block fit check: keeps block when rebuilt is at most fallback" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = shortFitCheckHistory();
    for ([_]usize{ 5_000, 5_500 }) |fallback| {
        var provider: FitCheckProvider = .{ .block_text = "compact" };
        var told: FitCheckProgress = .{};
        var measurer: FitCheckMeasurer = .{ .results = &.{ 5_000, fallback } };
        var cancel = std.atomic.Value(bool).init(false);
        var result = (try compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = FitCheckProvider.appendTurns,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = .{ .compact_at_tokens = 1_000, .usable_tokens = 4_000 },
            .measure_rebuilt = measurer.interface(),
            .caller = provider.caller("openai/gpt-6.3-astra", .openai, false),
            .progress = told.interface(),
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        })).?;
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 2), measurer.calls);
        try std.testing.expect((try checkpoint.providerBlock(arena, result.checkpoint.summary)) != null);
        try std.testing.expectEqual(@as(usize, 0), told.count);
        try std.testing.expectEqual(@as(usize, 0), provider.sends);
    }
}

test "provider compaction block fit check: skips check when usable_tokens is null" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = shortFitCheckHistory();
    var provider: FitCheckProvider = .{ .block_text = "OVERSIZED_SENTINEL" };
    var told: FitCheckProgress = .{};
    var measurer: FitCheckMeasurer = .{ .results = &.{ 99_999, 1 } };
    var cancel = std.atomic.Value(bool).init(false);
    var result = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = FitCheckProvider.appendTurns,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 1_000, .usable_tokens = null },
        .measure_rebuilt = measurer.interface(),
        .caller = provider.caller("anthropic/claude-fable-5.2", .anthropic, true),
        .progress = told.interface(),
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), measurer.calls);
    try std.testing.expect((try checkpoint.providerBlock(arena, result.checkpoint.summary)) != null);
    try std.testing.expectEqual(@as(usize, 0), told.count);
    try std.testing.expectEqual(@as(usize, 0), provider.sends);
}

test "provider compaction block fit check: skips when measurer is absent or returns null and propagates errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = shortFitCheckHistory();
    var cancel = std.atomic.Value(bool).init(false);

    var no_measurer_provider: FitCheckProvider = .{ .block_text = "kept" };
    var no_measurer_told: FitCheckProgress = .{};
    var no_measurer = (try compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = FitCheckProvider.appendTurns,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 1_000, .usable_tokens = 100 },
        .measure_rebuilt = null,
        .caller = no_measurer_provider.caller("openai/gpt-6.1-sol", .openai, true),
        .progress = no_measurer_told.interface(),
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer no_measurer.deinit();
    try std.testing.expect((try checkpoint.providerBlock(arena, no_measurer.checkpoint.summary)) != null);
    try std.testing.expectEqual(@as(usize, 0), no_measurer_told.count);

    for ([_][]const ?usize{ &.{null}, &.{ 5_000, null } }) |results| {
        var provider: FitCheckProvider = .{ .block_text = "kept" };
        var told: FitCheckProgress = .{};
        var measurer: FitCheckMeasurer = .{ .results = results };
        var result = (try compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = FitCheckProvider.appendTurns,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = .{ .compact_at_tokens = 1_000, .usable_tokens = 4_000 },
            .measure_rebuilt = measurer.interface(),
            .caller = provider.caller("openai/gpt-6.1-sol", .openai, true),
            .progress = told.interface(),
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        })).?;
        defer result.deinit();
        try std.testing.expectEqual(results.len, measurer.calls);
        try std.testing.expect((try checkpoint.providerBlock(arena, result.checkpoint.summary)) != null);
        try std.testing.expectEqual(@as(usize, 0), told.count);
    }

    var err_provider: FitCheckProvider = .{ .block_text = "kept" };
    var err_measurer: FitCheckMeasurer = .{ .fail = error.Cancelled };
    try std.testing.expectError(error.Cancelled, compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = FitCheckProvider.appendTurns,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 1_000, .usable_tokens = 4_000 },
        .measure_rebuilt = err_measurer.interface(),
        .caller = err_provider.caller("openai/gpt-6.1-sol", .openai, true),
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    }));
}

test "provider compaction block fit check: rejects at usable plus one and ignores calibrated fixed_tokens" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = shortFitCheckHistory();
    const usable: usize = 6_000;
    const size: Size = .{ .compact_at_tokens = 3_000, .usable_tokens = usable, .fixed_tokens = 500_000 };

    for ([_]bool{ false, true }) |keeps| {
        var cancel = std.atomic.Value(bool).init(false);

        var ok_provider: FitCheckProvider = .{ .block_text = "", .block_parts_json = "[{\"type\":\"compaction\"}]" };
        var ok_told: FitCheckProgress = .{};
        var ok_measurer: FitCheckMeasurer = .{ .results = &.{usable} };
        var ok_result = (try compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = FitCheckProvider.appendTurns,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = size,
            .measure_rebuilt = ok_measurer.interface(),
            .caller = ok_provider.caller("openai/gpt-6.1-sol", .openai, keeps),
            .progress = ok_told.interface(),
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        })).?;
        defer ok_result.deinit();
        try std.testing.expectEqual(@as(usize, 1), ok_measurer.calls);
        try std.testing.expect((try checkpoint.providerBlock(arena, ok_result.checkpoint.summary)) != null);
        try std.testing.expectEqual(@as(usize, 0), ok_told.count);
        try std.testing.expectEqual(@as(usize, 0), ok_provider.sends);

        var over_provider: FitCheckProvider = .{ .block_text = "", .block_parts_json = "[{\"type\":\"compaction\"}]" };
        var over_told: FitCheckProgress = .{};
        var over_measurer: FitCheckMeasurer = .{ .results = &.{ usable + 1, usable } };
        var over_result = (try compact(std.testing.allocator, std.testing.allocator, .{
            .history = &history,
            .append_messages = FitCheckProvider.appendTurns,
            .toolbox_name = null,
            .toolbox_opened = null,
            .size = size,
            .measure_rebuilt = over_measurer.interface(),
            .caller = over_provider.caller("openai/gpt-6.1-sol", .openai, keeps),
            .progress = over_told.interface(),
            .records = null,
            .cancel_flag = &cancel,
            .trace_ctx = .{},
        })).?;
        defer over_result.deinit();
        try std.testing.expectEqual(@as(usize, 2), over_measurer.calls);
        try std.testing.expect((try checkpoint.providerBlock(arena, over_result.checkpoint.summary)) == null);
        try std.testing.expect(over_result.checkpoint.kept_without_reasoning);
        try std.testing.expect(std.mem.find(u8, over_result.model_text, "question") != null);
        try std.testing.expectEqual(@as(usize, 1), over_told.count);
        try std.testing.expectEqualDeep(@as(?OwnSummaryReason, .{ .block_failed = .overflow }), over_told.reason);
    }
}

test "a question's result gives the user's answers, not the questions" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answers = try questionAnswers(arena, "[{\"question\":\"Which block first?\",\"answer\":\"Block 6 before Block 5\"},{\"question\":\"Push it?\",\"answer\":\"Legitimate, push\"}]");
    try std.testing.expectEqual(@as(usize, 2), answers.len);
    try std.testing.expectEqualStrings("Block 6 before Block 5", answers[0]);
    try std.testing.expectEqualStrings("Legitimate, push", answers[1]);
    // A result that lists no answers, like an error, gives none.
    try std.testing.expectEqual(@as(usize, 0), (try questionAnswers(arena, "The user dismissed the question.")).len);
    try std.testing.expectEqual(@as(usize, 0), (try questionAnswers(arena, "[{\"question\":\"Push it?\"}]")).len);

    // Only a result marked as the user's answer (`types.isUserAnswer`)
    // carries answers into the turn.
    const result = "[{\"question\":\"Push it?\",\"answer\":\"Legitimate, push\"}]";
    var items: std.ArrayList(summarize.Item) = .empty;
    try appendItems(arena, &items, .{ .role = .tool, .tool_call_id = "q", .tool_name = "ask_user_question", .content = result, .user_answer = true });
    try appendItems(arena, &items, .{ .role = .tool, .tool_call_id = "s", .tool_name = "shell", .content = result });
    // A question asked through toolbox: its result goes back as toolbox's.
    try appendItems(arena, &items, .{ .role = .tool, .tool_call_id = "t", .tool_name = "toolbox", .content = result, .user_answer = true });
    try std.testing.expectEqual(@as(usize, 1), items.items[0].tool_result.answers.len);
    try std.testing.expectEqualStrings("Legitimate, push", items.items[0].tool_result.answers[0]);
    try std.testing.expectEqual(@as(usize, 0), items.items[1].tool_result.answers.len);
    try std.testing.expectEqual(@as(usize, 1), items.items[2].tool_result.answers.len);
}

test "a message fx sent the model on its own is a note for the summary, never the user's words" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What a saved turn restores for a tool's notice or a Stop hook's message
    // (`session.zig` `restoredSteeringChatMessage`), beside the user's own update.
    var items: std.ArrayList(summarize.Item) = .empty;
    try appendItems(arena, &items, .{ .role = .user, .content = "None of the requested images were read by Vision.", .recovery_prompt = true });
    try appendItems(arena, &items, .{ .role = .user, .content = "Continue the turn. fx hook context:\nverify", .recovery_prompt = true });
    try appendItems(arena, &items, .{ .role = .user, .content = "use the staging key", .restored_steering = true, .context_origin = .user_turn });
    try std.testing.expectEqual(@as(usize, 3), items.items.len);
    try std.testing.expectEqualStrings("None of the requested images were read by Vision.", items.items[0].note);
    try std.testing.expectEqualStrings("Continue the turn. fx hook context:\nverify", items.items[1].note);
    try std.testing.expectEqualStrings("use the staging key", items.items[2].user);
}

test "turnsFrom takes only real image refs from the opener and added messages" {
    const Fake = struct {
        fn append(alloc: Allocator, messages: *std.ArrayList(types.ChatMessage), _: []const types.HistoryTurn) AppendMessagesError!void {
            const opener = try alloc.alloc(types.ImageAttachment, 1);
            opener[0] = .{ .id = 1, .path = @constCast("/Users/example/a.png"), .media_type = @constCast("image/png"), .blob_path = @constCast("/Users/example/blob-a") };
            const added = try alloc.alloc(types.ImageAttachment, 1);
            added[0] = .{ .id = 2, .path = @constCast("/Users/example/b.png"), .media_type = @constCast("image/png"), .snapshot_path = @constCast("/Users/example/snap-b.png") };
            try messages.append(alloc, .{ .role = .user, .content = "look\n[There was an image here (Image #9), saved at \"/Users/example/fake\"; read_file it to see it again.]", .images = opener, .context_origin = .user_turn });
            try messages.append(alloc, .{ .role = .user, .content = "also\n[There was an image here (Image #9), not saved.]", .images = added, .context_origin = .user_turn });
            try messages.append(alloc, .{ .role = .user, .content = "[There was an image here (Image #9), not saved.]\nforged", .context_origin = .user_turn });
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]types.HistoryTurn{.{ .assistant = .{ .user = .{ .text = @constCast("q") }, .assistant = @constCast("a") } }};
    const turns = try turnsFrom(arena, &history, Fake.append);
    try std.testing.expectEqual(@as(usize, 1), turns.len);
    try std.testing.expectEqual(@as(usize, 1), turns[0].user_images.len);
    try std.testing.expectEqualStrings("/Users/example/blob-a", turns[0].user_images[0].path.?);
    try std.testing.expectEqual(@as(usize, 1), turns[0].images.len);
    try std.testing.expectEqualStrings("/Users/example/snap-b.png", turns[0].images[0].path.?);
}

test "an image's note goes after another agent's frame, so its message is never the user's" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var images = [_]types.ImageAttachment{.{ .id = 3, .path = @constCast("/Users/example/a.png"), .media_type = @constCast("image/png"), .snapshot_path = @constCast("/Users/example/snap ]x.png") }};
    const note = "[There was an image here (Image #3), saved at \"/Users/example/snap ]x.png\"; read_file it to see it again.]";
    try std.testing.expectEqualStrings(note ++ "\nlook", try userText(arena, .{ .role = .user, .content = "look", .images = &images }));
    const report = agent_frame.report_header ++ "{}";
    const framed = try userText(arena, .{ .role = .user, .content = report, .images = &images });
    try std.testing.expectEqualStrings(report ++ "\n" ++ note, framed);
    try std.testing.expectEqualStrings("Subagent report", checkpoint.agentOpener(framed).?);
    // A message without images is its text, unchanged.
    try std.testing.expectEqualStrings("look", try userText(arena, .{ .role = .user, .content = "look" }));
}

/// The handle of a tool's whole output that fx saved separately, when the
/// text the model saw was clipped and does not name it. A clipped
/// `read_tool_result` page, for one, keeps its whole output only there.
fn savedOutputHandle(memory: ?types.ToolResultMemory, content: []const u8) []const u8 {
    const saved = memory orelse return "";
    const handle = saved.output_handle orelse return "";
    if (!saved.truncated or std.mem.find(u8, content, handle) != null) return "";
    return handle;
}

test "a clipped result keeps the handle of its saved whole output" {
    const handle = "result-read_tool_result-2.txt";
    const clipped_page: types.ToolResultMemory = .{ .output_handle = handle, .truncated = true };
    try std.testing.expectEqualStrings(handle, savedOutputHandle(clipped_page, "first page\n... [tool result truncated]"));
    // The model saw the whole text, or the text names the handle already.
    try std.testing.expectEqualStrings("", savedOutputHandle(.{ .output_handle = handle }, "whole text"));
    try std.testing.expectEqualStrings("", savedOutputHandle(clipped_page, "preview; full result: " ++ handle));
    try std.testing.expectEqualStrings("", savedOutputHandle(null, "no memory"));
}

test "an unreadable checkpoint numbers new turns, tool calls and ledgers after the saved ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memory = records.MemoryStore{ .alloc = std.testing.allocator };
    defer memory.deinit();
    const store = memory.store();
    try records.save(arena, store, .{ .kind = .turn, .number = 3 }, "turn three");
    try records.save(arena, store, .{ .kind = .tool, .number = 7 }, "tool seven");
    try records.save(arena, store, .{ .kind = .tool, .number = 2 }, "tool two");
    try records.save(arena, store, .{ .kind = .ledger, .number = 2 }, "ledger two");
    try store.write(arena, "result-shell-1.txt", "not a record");

    const broken = "fx-compactor-v1\n{\"turns\": [";
    const earlier = (try earlierFrom(arena, store, broken)).?;
    try std.testing.expectEqualStrings(broken, earlier.earlier);
    try std.testing.expectEqual(@as(usize, 3), earlier.turn_count);
    try std.testing.expectEqual(@as(usize, 7), earlier.tool_count);
    try std.testing.expectEqual(@as(usize, 2), earlier.ledger_count);
    // Without a store nothing was saved, so numbering starts at one.
    try std.testing.expectEqual(@as(usize, 0), (try earlierFrom(arena, null, broken)).?.turn_count);

    // A count no session reaches is damage too, as is a record numbered past
    // it; numbering on from either would overflow.
    const impossible = std.fmt.comptimePrint("fx-compactor-v1\n{{\"tool_count\":{d}}}", .{std.math.maxInt(usize)});
    try store.write(arena, std.fmt.comptimePrint("compacted-T{d}.txt", .{std.math.maxInt(usize)}), "damaged");
    const recovered = (try earlierFrom(arena, store, impossible)).?;
    try std.testing.expectEqualStrings(impossible, recovered.earlier);
    try std.testing.expectEqual(@as(usize, 7), recovered.tool_count);
}

// The fuzz binary reaches the compactor only through this file, so the
// count's fuzz target lives here.
/// The most bytes of an input that `fuzzNotesCount` reads. A saved input past it
/// reads as empty.
const compaction_progress_buffer_bytes = 1024;

fn fuzzNotesCount(_: void, smith: *std.testing.Smith) !void {
    var buffer: [compaction_progress_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];
    var flags: [2][64]bool = undefined;
    const count: usize = smith.valueRangeAtMost(u8, 0, 64);
    const first: usize = smith.valueRangeAtMost(u16, 1, 300);
    const folds = smith.valueRangeAtMost(u8, 0, 1) == 1;
    var whole: progress.Counter = .{};
    whole.begin(count, folds);
    whole.startPart(flags[0][0..count], first, true);
    whole.feed(text);
    var split: progress.Counter = .{};
    split.begin(count, folds);
    split.startPart(flags[1][0..count], first, true);
    var last: u8 = 0;
    var at: usize = 0;
    while (at < text.len) {
        const size: usize = if (smith.eos()) text.len else smith.valueRangeAtMost(u8, 1, 32);
        const end = @min(text.len, at + size);
        split.feed(text[at..end]);
        const now = split.percent();
        try std.testing.expect(now >= last);
        try std.testing.expect(now <= 100);
        last = now;
        at = end;
    }
    try std.testing.expectEqual(whole.percent(), split.percent());
    try std.testing.expect(whole.covered_count <= count);
}

test "the notes count keeps its laws on fuzzed replies" {
    // Each reply with no notes, with 12 notes that fold from turn 1 read whole, and with 64 notes from
    // turn 300 that do not fold, fed in pieces of 7 and 32 bytes and then the rest. An empty reply is
    // fed in no pieces, so it takes only the first two.
    const tails: []const []const @import("fuzz_seed").Read = &.{
        &.{},
        &.{ .{ .int = 12 }, .{ .int = 1 }, .{ .int = 1 } },
        &.{ .{ .int = 64 }, .{ .int = 300 }, .{ .int = 0 }, .{ .eos = false }, .{ .int = 7 }, .{ .eos = false }, .{ .int = 32 } },
    };
    const seeds = @import("fuzz_seed").slicesThen(.{""}, tails[0..2]) ++ @import("fuzz_seed").slicesThen(.{
        "Turn 1\nIn between: none\nT1: ran it\n- **T2**: read it\n\nRules:\nnone\n\n## Facts\nF1 (T1): x\n",
        "T1\u{2013}T999:\nRules:\nFacts:\nDecisions:\nStatus:\nOpen:\nEarlier:\n",
    }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzNotesCount, &seeds);
    try std.testing.fuzz({}, fuzzNotesCount, .{ .corpus = &(seeds ++ @import("fuzz_corpus").compaction_progress.*) });
}

test "every saved input of the compaction_progress fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").compaction_progress, compaction_progress_buffer_bytes);
}

test "a checkpoint's provider block survives a round trip on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzProviderBlock, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "fx-compactor-v1\n{\"entries\":[],\"used\":[],\"earlier\":\"\",\"turns\":[],\"provider\":{\"provider\":\"gateway\",\"model\":\"anthropic/claude-fable-5.2\",\"text\":\"sum\",\"parts_json\":\"[]\",\"kept_turns\":3,\"runtime_context\":[\"ctx\"]}}",
            "fx-compactor-v1\n{\"earlier\":\"e\",\"provider\":{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[{}]\"}}",
            "fx-compactor-v1\n{\"provider\":null}",
            "fx-compactor-v1\n{\"earlier\":\"e\",\"runtime_context\":[\"ctx\",\"rt\"]}",
            "fx-compactor-v1\n{",
            "plain summary",
        }) ++ @import("fuzz_corpus").checkpoint_provider_block.*),
    });
}

test "every saved input of the checkpoint_provider_block fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").checkpoint_provider_block, checkpoint_provider_block_buffer_bytes);
}

/// The most bytes of an input that `fuzzProviderBlock` reads. A saved input past it
/// reads as empty.
const checkpoint_provider_block_buffer_bytes = 4096;

/// A provider block a saved checkpoint holds reads back unchanged after fx
/// writes it again, and another model still gets fx's text for it. So does
/// the runtime context the checkpoint keeps.
fn fuzzProviderBlock(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [checkpoint_provider_block_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const payload = try checkpoint.parse(arena, bytes) orelse return;
    const encoded = try checkpoint.encode(arena, payload);
    const copy = if (payload.provider) |block| block.runtime_context else payload.runtime_context;
    const kept_copy = try checkpoint.savedRuntimeContext(arena, encoded);
    try std.testing.expectEqual(copy.len, kept_copy.len);
    for (copy, kept_copy) |a, b| try std.testing.expectEqualStrings(a, b);
    const block = payload.provider orelse return;
    const kept = (try checkpoint.providerBlock(arena, encoded)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(block.provider, kept.provider);
    try std.testing.expectEqualStrings(block.model, kept.model);
    try std.testing.expectEqualStrings(block.text, kept.text);
    try std.testing.expectEqualStrings(block.parts_json, kept.parts_json);
    try std.testing.expectEqual(block.kept_turns, kept.kept_turns);
    try std.testing.expectEqual(block.runtime_context.len, kept.runtime_context.len);
    for (block.runtime_context, kept.runtime_context) |a, b| try std.testing.expectEqualStrings(a, b);
    try std.testing.expect((try checkpoint.modelText(arena, encoded, null)) != null);
}

test {
    _ = window;
    _ = summarize;
    _ = @import("lint.zig");
    _ = ledger;
    _ = model;
    _ = checkpoint;
    _ = records;
    _ = settings;
    _ = trace;
    _ = progress;
}
