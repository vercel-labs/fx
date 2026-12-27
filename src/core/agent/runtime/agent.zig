const std = @import("std");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const model_provider = @import("../../config/model_provider.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const agent_frame = @import("../../shared/agent_frame.zig");
const types = @import("../../shared/types.zig");
const checkpoint_codec = @import("checkpoint.zig");
const session_codec = @import("../../session/session_codec.zig");
const runtime_prompt_context = @import("prompt_context.zig");
const request_image_budget = @import("request_image_budget.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const text_utils = @import("../../shared/text_utils.zig");
const toolbox = @import("../../tooling/toolbox.zig");
const compactor = @import("../../compactor/compactor.zig");
const io_mod = @import("../../shared/io.zig");
const sent_rules = @import("sent_rules.zig");

const Allocator = std.mem.Allocator;

/// A rendered toolbox menu, heap-allocated on first use so `Agent`,
/// `SessionRuntime`, `ChildAgent`, and `App` do not embed 33 KiB inline.
/// Owned by `ToolboxMenu` and freed with the agent's allocator (`clear` / `Agent.deinit`).
pub const ToolboxMenu = struct {
    bytes: ?[]u8 = null,
    /// `toolbox.entriesHash` of what the menu lists, and of what the
    /// conversation was last told the toolbox holds.
    entries_hash: u64 = 0,
    noted_hash: u64 = 0,

    pub fn clear(self: *ToolboxMenu, alloc: Allocator) void {
        if (self.bytes) |buf| alloc.free(buf);
        self.* = .{};
    }

    pub fn get(self: *const ToolboxMenu) ?[]const u8 {
        return self.bytes;
    }

    /// Keeps `lead` and then `menu`, which `toolbox.renderBounded` keeps
    /// within the buffer, rendered from entries whose hash is `entries_hash`.
    /// A lead past `toolbox.max_lead_bytes` is left out.
    pub fn keep(self: *ToolboxMenu, alloc: Allocator, lead: []const u8, menu: []const u8, entries_hash: u64) Allocator.Error!void {
        std.debug.assert(menu.len <= toolbox.max_menu_bytes);
        const kept_lead = if (lead.len <= toolbox.max_lead_bytes) lead else "";
        const buf = try alloc.alloc(u8, kept_lead.len + menu.len);
        @memcpy(buf[0..kept_lead.len], kept_lead);
        @memcpy(buf[kept_lead.len..][0..menu.len], menu);
        if (self.bytes) |old| alloc.free(old);
        self.bytes = buf;
        self.entries_hash = entries_hash;
        self.noted_hash = entries_hash;
    }

    /// Keeps `text`, a lead and a menu as `get` returned them, listing
    /// entries whose hash is `entries_hash`. Text larger than any menu fx
    /// renders, which only a damaged session holds, is left out and the menu
    /// stays unset.
    fn keepSaved(self: *ToolboxMenu, alloc: Allocator, text: []const u8, entries_hash: u64) Allocator.Error!void {
        if (text.len > toolbox.max_lead_bytes + toolbox.max_menu_bytes) {
            debug_trace.logf("toolbox", "saved menu dropped bytes={d}: larger than any menu; the next request renders one", .{text.len});
            self.clear(alloc);
            return;
        }
        const buf = try alloc.dupe(u8, text);
        if (self.bytes) |old| alloc.free(old);
        self.bytes = buf;
        self.entries_hash = entries_hash;
        self.noted_hash = entries_hash;
    }

    /// Applies what one saved turn recorded, with `compactions` compactions
    /// in the history before it (D103).
    fn restoreTurn(self: *ToolboxMenu, alloc: Allocator, execution: types.ExecutionMemory, compactions: usize) Allocator.Error!void {
        if (self.bytes == null) if (execution.toolbox_menu) |menu| try self.keepSaved(alloc, menu.text, menu.entries_hash);
        const noted = execution.toolbox_noted orelse return;
        // A note added before the newest compaction went with its summary.
        if (self.bytes != null and noted.compaction_count >= compactions) self.noted_hash = noted.entries_hash;
    }
};

/// The compaction count of the newest summary in `history` that stands for
/// the turns before it, or 0 when there is none. A toolbox change note
/// records it, so a resume knows a later summary replaced the note (D103).
pub fn compactionCount(history: []const types.HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| switch (turn) {
        .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
            count = entry.compaction_count;
        },
        .assistant, .interrupted => {},
    };
    return count;
}

/// The provider-neutral state for one conversation. Product session metadata,
/// persistence, permissions, credentials, and host effects live outside it.
pub const Agent = struct {
    history: std.ArrayList(types.HistoryTurn) = .empty,
    turn_usage: types.Usage = .{},
    fresh: bool = true,
    /// Last exact provider input-token usage paired with the measured request
    /// it came from. Carried across turns so the first request of a new turn
    /// calibrates from real usage instead of the raw serialization estimate.
    /// Plain value state: no allocation, no deinit work.
    request_token_calibration: ?RequestTokenCalibrationState = null,
    /// Estimated tokens of the last request's instructions and tool
    /// definitions, which compaction cannot shrink, and the provider and
    /// model it went to, since each measures them its own way. Manual
    /// compaction sizes its result with it. Plain value state.
    request_fixed_tokens: ?RequestFixedTokensState = null,
    /// A request size limit learned from a provider rejection, kept for later
    /// requests to the same provider and model (`model_provider.routeKey`)
    /// in this conversation. Plain value state.
    request_byte_limit: ?RequestByteLimitState = null,
    /// The context window learned for a model the catalog gives none for: the
    /// estimated tokens of a request its provider refused, once the
    /// conversation fit again after compaction (`model_provider.routeKey`).
    /// It describes the model, not the turns, so compaction and a replaced
    /// history keep it. Plain value state.
    learned_context_window: ?LearnedContextWindowState = null,
    /// The images this conversation's model took and the ones a provider
    /// refused, which later requests leave out. Kept through a compaction,
    /// since a refused image can stay in the turns it keeps. Owned by the agent
    /// and freed with its allocator in `clearHistory`, `restoreHistory`, and
    /// `deinit`.
    image_refusals: request_image_budget.ImageRefusals = .{},
    /// The toolbox menu this conversation sent first. Later requests send the
    /// same bytes until the conversation is cleared, compactions included,
    /// whatever the skills and MCP servers do meanwhile
    /// (`tests/tla/toolbox/Toolbox.tla` MenuFixed). Owned by the agent, freed
    /// with its allocator in `clearHistory`, `restoreHistory`, and `deinit`,
    /// and kept across `dropHistory`.
    toolbox_menu: ToolboxMenu = .{},
    /// The project rules this conversation sent in this process, which later
    /// requests keep and each turn checks for changes. Owned by the agent and
    /// freed with its allocator in `dropHistory` and `deinit`.
    sent_rules: sent_rules.SentRules = .{},
    /// Monotonic latch set when this conversation sees a live peer session,
    /// receives an inbound `.peer` frame, or resumes with a peer frame.
    /// Reset only in `clearHistory` (preserved across compaction's `dropHistory`).
    peer_seen: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Agent, alloc: Allocator) void {
        self.clearHistory(alloc);
        self.sent_rules.clear(alloc);
        self.history.deinit(alloc);
        self.* = undefined;
    }

    pub fn startTurn(self: *Agent) void {
        self.fresh = false;
        self.turn_usage = .{};
    }

    /// The history and usage as checkpoint bytes, recording `meta` about the
    /// agent that saves them. Caller owns the bytes.
    pub fn checkpoint(self: *const Agent, alloc: Allocator, meta: checkpoint_codec.Meta) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encode(alloc, self.history.items, self.turn_usage, meta);
    }

    /// Like `checkpoint`, but names the images a libfx host's store holds
    /// instead of holding their bytes.
    pub fn checkpointNamingImages(
        self: *const Agent,
        alloc: Allocator,
        meta: checkpoint_codec.Meta,
        stored: *const session_codec.StoredImages,
    ) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encodeNamingImages(alloc, self.history.items, self.turn_usage, meta, stored);
    }

    /// Restores `bytes` into this fresh agent. Returns what the checkpoint
    /// recorded about the agent that saved it, owned by `alloc`
    /// (`Meta.free`).
    pub fn restoreCheckpoint(
        self: *Agent,
        alloc: Allocator,
        bytes: []const u8,
    ) (checkpoint_codec.Error || error{AgentNotFresh})!checkpoint_codec.Meta {
        if (!self.fresh or self.history.items.len != 0) {
            return error.AgentNotFresh;
        }
        var decoded = try checkpoint_codec.decode(alloc, bytes);
        defer decoded.deinit(alloc);
        var previous = self.history;
        self.history = .fromOwnedSlice(decoded.history);
        decoded.history = &.{};
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        self.turn_usage = decoded.usage;
        self.fresh = false;
        self.notePeerSeenInHistory(self.history.items);
        const meta = decoded.meta;
        decoded.meta = .{};
        return meta;
    }

    pub fn observeUsage(self: *Agent, usage: types.Usage) void {
        self.turn_usage.add(usage);
    }

    pub fn appendHistoryEntry(
        self: *Agent,
        alloc: Allocator,
        turn: types.HistoryTurn,
    ) Allocator.Error!void {
        const copy = try types.dupeHistoryTurn(alloc, turn);
        errdefer types.freeHistoryTurn(alloc, copy);
        try self.history.append(alloc, copy);
        self.fresh = false;
        self.notePeerSeenForTurn(copy);
    }

    pub fn clearHistory(self: *Agent, alloc: Allocator) void {
        self.dropHistory(alloc);
        // A new conversation lists what the toolbox holds now.
        self.toolbox_menu.clear(alloc);
        // The new conversation's instructions and tools can differ, so its
        // first request measures its own fixed part.
        self.request_fixed_tokens = null;
        self.image_refusals.clear(alloc);
        self.peer_seen.store(false, .release);
    }

    pub fn notePeerSeenForTurn(self: *Agent, turn: types.HistoryTurn) void {
        if (self.peer_seen.load(.acquire)) return;
        if (turnHasPeerFrame(turn)) self.peer_seen.store(true, .release);
    }

    pub fn notePeerSeenInHistory(self: *Agent, history: []const types.HistoryTurn) void {
        if (self.peer_seen.load(.acquire)) return;
        for (history) |turn| {
            if (turnHasPeerFrame(turn)) {
                self.peer_seen.store(true, .release);
                return;
            }
        }
    }

    /// Frees every saved turn so a compaction can put its checkpoint in their
    /// place. The conversation goes on, so it keeps its toolbox menu: later
    /// requests send the bytes the first one did, and the request a turn
    /// built before compacting still points at them
    /// (`tests/tla/toolbox/Toolbox.tla` MenuFixed).
    pub fn dropHistory(self: *Agent, alloc: Allocator) void {
        for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
        self.history.clearRetainingCapacity();
        // Cleared history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        // The notes that carried rule changes may have gone with the turns,
        // so the next turn takes the rules as they are now, not as a kept
        // turn saved them (D93).
        self.sent_rules.clear(alloc);
        // The notes that told the conversation of toolbox changes may have
        // gone with the turns, so the next request notes any difference
        // from the menu again (`Toolbox.tla` Informed).
        self.toolbox_menu.noted_hash = self.toolbox_menu.entries_hash;
    }

    /// Restores the rules `history` saved when this conversation holds none,
    /// as after a resume: from the newest turn that saved them since the
    /// newest compaction, its instructions and copies, then each later saved
    /// note's files at the note's stamp, as the model holds them (D93,
    /// `tests/tla/prompt_context/PromptCache.tla` closed_edit). Rules saved
    /// before that compaction, or for another workspace, are not restored,
    /// and the request gathers them again, as after a compaction in this
    /// process. `attempt` is this turn's own earlier attempt, when it is
    /// being recovered.
    pub fn restoreSentRules(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
        attempt: ?types.ExecutionMemory,
        workspace_root: []const u8,
    ) Allocator.Error!void {
        if (self.sent_rules.instructions != null) return;
        const compactions = compactionCount(history);
        var newest: ?types.SavedSentRules = null;
        var newest_at: usize = 0;
        for (history, 0..) |turn, at| {
            const execution = switch (turn) {
                .compacted_summary => continue,
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
            };
            const saved = execution.sent_rules orelse continue;
            if (saved.compaction_count != compactions) continue;
            newest = saved;
            newest_at = at;
        }
        if (attempt) |execution| if (execution.sent_rules) |saved| if (saved.compaction_count == compactions) {
            newest = saved;
            newest_at = history.len;
        };
        const saved = newest orelse return;
        if (!std.mem.eql(u8, saved.workspace_root, workspace_root)) {
            debug_trace.logf("context", "saved rules not restored: they were saved for another workspace", .{});
            return;
        }
        try self.sent_rules.restore(alloc, saved);
        for (history[newest_at..]) |turn| switch (turn) {
            .compacted_summary => {},
            .assistant => |entry| try self.sent_rules.notedAll(alloc, entry.execution.context_notes),
            .interrupted => |entry| try self.sent_rules.notedAll(alloc, entry.execution.context_notes),
        };
        if (attempt) |execution| try self.sent_rules.notedAll(alloc, execution.context_notes);
        debug_trace.logf("context", "saved rules restored bytes={d} files={d}", .{ saved.instructions.len, self.sent_rules.copies.items.len });
    }

    /// Restores the toolbox menu `history` saved when this conversation has
    /// none in memory, as after a resume: oldest to newest, a checkpoint sets
    /// the menu it kept, or none, and the notes before it went with its
    /// summary, as `dropHistory` has it; a turn that kept a menu sets it when
    /// none is set; and a turn's change note sets what the conversation was
    /// told, unless a compaction came after it (D103,
    /// `tests/tla/toolbox/Toolbox.tla` Resume). `attempt` is this turn's own
    /// earlier attempt, when it is being recovered. Checkpoints parse in
    /// `arena`.
    pub fn restoreToolboxMenu(
        self: *Agent,
        alloc: Allocator,
        arena: Allocator,
        history: []const types.HistoryTurn,
        attempt: ?types.ExecutionMemory,
    ) Allocator.Error!void {
        if (self.toolbox_menu.bytes != null) return;
        var compactions: usize = 0;
        for (history) |turn| switch (turn) {
            .compacted_summary => |entry| {
                // An older summary that leaves the turns before it in place
                // changes nothing.
                if (!compactor.replacesPriorContext(entry.summary)) continue;
                self.toolbox_menu.clear(alloc);
                compactions = entry.compaction_count;
                const kept = (try compactor.toolboxMenu(arena, entry.summary)) orelse {
                    debug_trace.logf("toolbox", "checkpoint without a saved menu compaction={d}: the next request renders one unless a later turn saved one", .{entry.compaction_count});
                    continue;
                };
                try self.toolbox_menu.keepSaved(alloc, kept.text, kept.entries_hash);
            },
            .assistant => |entry| try self.toolbox_menu.restoreTurn(alloc, entry.execution, compactions),
            .interrupted => |entry| try self.toolbox_menu.restoreTurn(alloc, entry.execution, compactions),
        };
        if (attempt) |execution| try self.toolbox_menu.restoreTurn(alloc, execution, compactions);
        if (self.toolbox_menu.bytes) |buf| debug_trace.logf("toolbox", "menu restored bytes={d} noted_changed={}", .{ buf.len, self.toolbox_menu.noted_hash != self.toolbox_menu.entries_hash });
    }

    /// The menu a compaction of `history` keeps with its summary (D103): this
    /// conversation's, restored first when this process has sent none. None
    /// in a build without the toolbox tool. Borrows the agent's bytes.
    pub fn compactionToolboxMenu(self: *Agent, alloc: Allocator, arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?compactor.ToolboxMenu {
        if (comptime !toolbox.built) return null;
        try self.restoreToolboxMenu(alloc, arena, history, null);
        const text = self.toolbox_menu.get() orelse return null;
        return .{ .text = text, .entries_hash = self.toolbox_menu.entries_hash };
    }

    /// Returns the learned request size limit for `route`
    /// (`model_provider.routeKey`), if any.
    pub fn requestByteLimit(self: *const Agent, route: []const u8) ?usize {
        const state = self.request_byte_limit orelse return null;
        if (!std.mem.eql(u8, state.routeSlice(), route)) return null;
        return state.bytes;
    }

    /// Lowers the learned limit for `route` to `bytes`. A limit learned for
    /// another route is replaced, and an unmatchable route is ignored.
    pub fn lowerRequestByteLimit(self: *Agent, route: []const u8, bytes: usize) void {
        if (route.len == 0 or route.len > model_provider.max_route_key_bytes) {
            debug_trace.logf("agent", "request size limit not learned: unmatchable route len={d}", .{route.len});
            return;
        }
        const limit = if (self.requestByteLimit(route)) |current| @min(current, bytes) else bytes;
        var state = RequestByteLimitState{ .route_len = route.len, .bytes = limit };
        @memcpy(state.route[0..route.len], route);
        self.request_byte_limit = state;
    }

    /// The size of the last request the provider labeled `provider_label`
    /// took for its `model`, from its calibration, if known.
    pub fn lastTakenRequestBytes(self: *const Agent, provider_label: []const u8, model: []const u8) ?usize {
        const calibration = self.request_token_calibration orelse return null;
        if (!model_provider.routeKeyMatches(calibration.routeSlice(), provider_label, model)) return null;
        return calibration.cost.request.serialized_bytes;
    }

    /// The context window learned for the provider labeled `provider_label`
    /// and its `model`, if any.
    pub fn learnedContextWindow(self: *const Agent, provider_label: []const u8, model: []const u8) ?usize {
        const state = self.learned_context_window orelse return null;
        if (!model_provider.routeKeyMatches(state.routeSlice(), provider_label, model)) return null;
        return state.tokens;
    }

    /// Learns that `route` refused a request of `tokens`. A smaller window
    /// learned for it stays, one learned for another route is replaced, and
    /// an unmatchable route is ignored.
    pub fn learnContextWindow(self: *Agent, route: []const u8, tokens: usize) void {
        if (route.len == 0 or route.len > model_provider.max_route_key_bytes) {
            debug_trace.logf("agent", "context window not learned: unmatchable route len={d}", .{route.len});
            return;
        }
        var state = LearnedContextWindowState{ .route_len = route.len, .tokens = tokens };
        @memcpy(state.route[0..route.len], route);
        if (self.learned_context_window) |current| {
            if (std.mem.eql(u8, current.routeSlice(), route)) state.tokens = @min(current.tokens, tokens);
        }
        self.learned_context_window = state;
    }

    /// `route` took a request of `tokens`, so its window is larger: a window
    /// learned for it that is no larger was wrong, and goes.
    pub fn noteTakenRequest(self: *Agent, route: []const u8, tokens: usize) void {
        const current = self.learned_context_window orelse return;
        if (!std.mem.eql(u8, current.routeSlice(), route) or current.tokens > tokens) return;
        debug_trace.logf("agent", "learned context window dropped tokens={d}: the model took a request of tokens={d}", .{ current.tokens, tokens });
        self.learned_context_window = null;
    }

    /// Learns the window of `route` from a request of `refused_tokens` its
    /// provider refused, once a request of `taken_tokens` after compaction
    /// was taken. Only a smaller request taken shows the length was the cause.
    pub fn learnFromRefusal(self: *Agent, route: []const u8, refused_tokens: usize, taken_tokens: usize) void {
        if (taken_tokens < refused_tokens) self.learnContextWindow(route, refused_tokens);
        self.noteTakenRequest(route, taken_tokens);
    }

    /// Restores the context window the conversation learned for `route`
    /// when this process holds none for it, as after a resume. The saved
    /// calls, oldest to newest, show what the live path learned from: a turn
    /// request to `route` refused as a size can be, a compaction that
    /// completed, then a turn request to `route` that completed.
    pub fn restoreLearnedContextWindow(self: *Agent, history: []const types.HistoryTurn, route: []const u8) void {
        if (self.learned_context_window) |current| {
            if (std.mem.eql(u8, current.routeSlice(), route)) return;
        }
        var walk: LearnedWindowWalk = .{};
        for (history) |turn| switch (turn) {
            .compacted_summary => {},
            .assistant => |entry| walk.read(self, entry.execution.model_calls, route),
            .interrupted => |entry| walk.read(self, entry.execution.model_calls, route),
        };
    }

    /// Records the fixed part of the last request to `route`
    /// (`model_provider.routeKey`), or forgets it when the request measured
    /// none. An empty or oversized route forgets it too.
    pub fn storeRequestFixedTokens(self: *Agent, route: []const u8, tokens: ?usize) void {
        const value = tokens orelse {
            self.request_fixed_tokens = null;
            return;
        };
        if (route.len == 0 or route.len > model_provider.max_route_key_bytes) {
            self.request_fixed_tokens = null;
            return;
        }
        var state = RequestFixedTokensState{ .route_len = route.len, .tokens = value };
        @memcpy(state.route[0..route.len], route);
        self.request_fixed_tokens = state;
    }

    /// The fixed part the last request measured, when it went to the
    /// provider labeled `provider_label` and its `model`.
    pub fn requestFixedTokens(self: *const Agent, provider_label: []const u8, model: []const u8) ?usize {
        const state = self.request_fixed_tokens orelse return null;
        if (!model_provider.routeKeyMatches(state.route[0..state.route_len], provider_label, model)) return null;
        return state.tokens;
    }

    /// Records the calibration of `route` (`model_provider.routeKey`) for
    /// later turns: providers that name the same model count tokens their own
    /// way. An empty or oversized route clears instead of storing a value
    /// that could never be matched.
    pub fn storeRequestTokenCalibration(
        self: *Agent,
        route: []const u8,
        cost: runtime_prompt_context.RequestTokenCalibration,
    ) void {
        if (route.len == 0 or route.len > model_provider.max_route_key_bytes) {
            if (self.request_token_calibration != null)
                debug_trace.logf("agent", "dropping request token calibration: unmatchable route len={d}", .{route.len});
            self.request_token_calibration = null;
            return;
        }
        var state = RequestTokenCalibrationState{ .route_len = route.len, .cost = cost };
        @memcpy(state.route[0..route.len], route);
        self.request_token_calibration = state;
    }

    /// Restores the calibration the conversation saved for `route`, when
    /// this process has none in memory for it: on a resume, and when the
    /// conversation comes back to a provider and model it left. One for
    /// another route says nothing about this one, so it goes. Walks `history`
    /// oldest to newest: a turn request to `route` that reported its input
    /// tokens sets it, and a compaction clears it, as the request loop does
    /// when it installs one. A request made before that compaction sets
    /// nothing, even in a turn the compaction kept or in the turn it ran in.
    pub fn restoreRequestTokenCalibration(
        self: *Agent,
        history: []const types.HistoryTurn,
        route: []const u8,
    ) void {
        if (self.request_token_calibration) |*calibration| {
            if (std.mem.eql(u8, calibration.routeSlice(), route)) return;
        }
        self.request_token_calibration = null;
        var compactions: usize = 0;
        // Turns the newest summary kept from before it, still to pass.
        var kept_left: usize = 0;
        for (history) |turn| switch (turn) {
            .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
                self.request_token_calibration = null;
                compactions = entry.compaction_count;
                kept_left = entry.kept_turns;
            },
            .assistant => |entry| self.restoreCalibrationFromCalls(entry.execution, route, nextCallPlace(compactions, &kept_left)),
            .interrupted => |entry| self.restoreCalibrationFromCalls(entry.execution, route, nextCallPlace(compactions, &kept_left)),
        };
    }

    /// Where a saved turn's calls stand against the newest compaction.
    const CallPlace = struct {
        compactions: usize,
        /// The newest summary kept the turn, so its calls measured the
        /// conversation the summary replaced.
        kept: bool,
    };

    fn nextCallPlace(compactions: usize, kept_left: *usize) CallPlace {
        const kept = kept_left.* > 0;
        if (kept) kept_left.* -= 1;
        return .{ .compactions = compactions, .kept = kept };
    }

    /// Whether a saved estimate measured the conversation after the newest
    /// compaction. Its count says so exactly. One an older fx saved has no
    /// count, so its turn decides: a turn the summary kept was measured
    /// before it, and a compaction earlier in the same turn clears what came
    /// before it (`restoreCalibrationFromCalls`).
    fn measuredAfterNewestCompaction(estimate: types.RequestEstimate, place: CallPlace) bool {
        if (estimate.compaction_count) |count| return count == place.compactions;
        return !place.kept;
    }

    fn restoreCalibrationFromCalls(self: *Agent, execution: types.ExecutionMemory, route: []const u8, place: CallPlace) void {
        for (execution.model_calls) |call| {
            if (call.purpose == .compaction) {
                if (call.outcome == .completed) self.request_token_calibration = null;
                continue;
            }
            if (!liveStoresCalibration(call, execution.tool_steps, route)) continue;
            const exact_input_tokens = call.calibrationInputTokens() orelse continue;
            const estimate = call.request_estimate orelse continue;
            if (!measuredAfterNewestCompaction(estimate, place)) continue;
            const request = runtime_prompt_context.costOfEstimate(estimate) orelse continue;
            self.storeRequestTokenCalibration(route, .{
                .request = request,
                .exact_input_tokens = std.math.cast(usize, exact_input_tokens) orelse continue,
            });
        }
    }

    fn callRanProviderTools(call: types.ModelCallRecord, tool_steps: []const types.ToolExecutionStep) bool {
        if (call.provider_executed_tools) |ran| return ran;
        if (call.after_tool_step_count >= tool_steps.len) return false;
        return types.hasProviderExecutedCall(tool_steps[call.after_tool_step_count].tool_calls);
    }

    /// Whether the live path stores a calibration after this call settled: a
    /// turn request to `route` that completed with usage and ran no
    /// provider-executed tool. The finish reason gives the rest. No reason
    /// means the reply was interrupted, and a provider error or content filter
    /// fails the request; the live path stores neither. A reply with only local
    /// tool calls is stored live as well.
    fn liveStoresCalibration(call: types.ModelCallRecord, tool_steps: []const types.ToolExecutionStep, route: []const u8) bool {
        if (call.purpose != .turn or call.outcome != .completed) return false;
        if (callRanProviderTools(call, tool_steps)) return false;
        if (!model_provider.routeKeyMatches(route, call.provider, call.model)) return false;
        if (call.calibrationInputTokens() == null or call.request_estimate == null) return false;
        const reason = std.meta.stringToEnum(types.ProviderFinishReason, call.finish orelse return false) orelse return false;
        return switch (reason) {
            .stop, .tool_calls, .other, .length => true,
            .content_filter, .provider_error => false,
        };
    }

    pub fn snapshotHistory(
        self: *const Agent,
        alloc: Allocator,
    ) Allocator.Error![]types.HistoryTurn {
        const copy = try alloc.alloc(types.HistoryTurn, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |turn| types.freeHistoryTurn(alloc, turn);
            alloc.free(copy);
        }
        for (self.history.items, 0..) |turn, index| {
            copy[index] = try types.dupeHistoryTurn(alloc, turn);
            copied += 1;
        }
        return copy;
    }

    pub fn restoreHistory(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
    ) Allocator.Error!void {
        var replacement: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
            replacement.deinit(alloc);
        }
        try replacement.ensureTotalCapacity(alloc, history.len);
        for (history) |turn| {
            replacement.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
        }

        var previous = self.history;
        self.history = replacement;
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        // Replaced history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        self.image_refusals.clear(alloc);
        // The rules belonged to the history replaced here; the next request
        // restores the ones `history` saved, or gathers them (D93).
        self.sent_rules.clear(alloc);
        // The replaced conversation's last request measured this; the next
        // request of `history` measures its own.
        self.request_fixed_tokens = null;
        // The menu belonged to the history replaced here; the next request
        // restores the one `history` saved, or renders one
        // (`tests/tla/toolbox/Toolbox.tla` Resume).
        self.toolbox_menu.clear(alloc);
        self.notePeerSeenInHistory(self.history.items);
        self.fresh = false;
    }
};

const RequestFixedTokensState = struct {
    route: [model_provider.max_route_key_bytes]u8 = undefined,
    route_len: usize = 0,
    tokens: usize = 0,
};

const RequestByteLimitState = struct {
    route: [model_provider.max_route_key_bytes]u8 = undefined,
    route_len: usize = 0,
    bytes: usize = 0,

    fn routeSlice(self: *const RequestByteLimitState) []const u8 {
        return self.route[0..self.route_len];
    }
};

const LearnedContextWindowState = struct {
    route: [model_provider.max_route_key_bytes]u8 = undefined,
    route_len: usize = 0,
    tokens: usize = 0,

    fn routeSlice(self: *const LearnedContextWindowState) []const u8 {
        return self.route[0..self.route_len];
    }
};

/// Where `Agent.restoreLearnedContextWindow` stands in the saved calls.
const LearnedWindowWalk = struct {
    /// The estimate of the last turn request to the route refused as a size
    /// can be, since the last one that completed.
    refused_tokens: ?usize = null,
    /// A compaction completed after that refusal.
    compacted: bool = false,

    fn read(self: *LearnedWindowWalk, agent: *Agent, calls: []const types.ModelCallRecord, route: []const u8) void {
        for (calls) |call| switch (call.purpose) {
            .compaction => if (call.outcome == .completed and self.refused_tokens != null) {
                self.compacted = true;
            },
            .turn => {
                if (!model_provider.routeKeyMatches(route, call.provider, call.model)) continue;
                switch (call.outcome) {
                    .failed => if (refusedAsSizeCanBe(call)) |tokens| {
                        self.* = .{ .refused_tokens = tokens };
                    },
                    .completed => {
                        if (call.request_estimate) |estimate| if (std.math.cast(usize, estimate.estimated_input_tokens)) |taken| {
                            if (self.compacted) {
                                agent.learnFromRefusal(route, self.refused_tokens.?, taken);
                            } else {
                                agent.noteTakenRequest(route, taken);
                            }
                        };
                        self.* = .{};
                    },
                    .cancelled => {},
                }
            },
        };
    }

    /// The estimate of a refused turn request whose failure a size can
    /// explain, as the live path takes one.
    fn refusedAsSizeCanBe(call: types.ModelCallRecord) ?usize {
        const failure = call.failure orelse return null;
        const kind = std.meta.stringToEnum(agent_stream_provider.FailureKind, failure) orelse return null;
        if (kind != .invalid_request and kind != .request_too_large) return null;
        const estimate = call.request_estimate orelse return null;
        return std.math.cast(usize, estimate.estimated_input_tokens);
    }
};

test "a resumed Agent learns the context window its saved calls show a compaction fixed" {
    const alloc = std.testing.allocator;
    const route = "gateway\x00private/model";
    const refused = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 600_000, .text_tokens = 150_000, .estimated_input_tokens = 150_000 });
    const smaller = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 520_000, .text_tokens = 130_000, .estimated_input_tokens = 130_000 });
    const compacted = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 160_000, .text_tokens = 40_000, .estimated_input_tokens = 40_000 });
    const larger = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 640_000, .text_tokens = 160_000, .estimated_input_tokens = 160_000 });
    const fixed = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "private/model", .outcome = .failed, .failure = "invalid_request", .request_estimate = refused },
        .{ .at_ms = 2, .provider = "gateway", .model = "private/model", .purpose = .compaction },
        .{ .at_ms = 3, .provider = "gateway", .model = "private/model", .finish = "stop", .input_tokens = 40_000, .request_estimate = compacted },
    };
    const larger_taken: types.ModelCallRecord = .{ .at_ms = 5, .provider = "gateway", .model = "private/model", .finish = "stop", .input_tokens = 160_000, .request_estimate = larger };
    const Case = struct { name: []const u8, calls: []const types.ModelCallRecord, learned: ?usize };
    const cases = [_]Case{
        .{ .name = "refused, compacted, then taken", .calls = &fixed, .learned = 150_000 },
        .{ .name = "refused, then taken with no compaction", .calls = &.{ fixed[0], fixed[2] }, .learned = null },
        .{ .name = "refused, compacted, not taken yet", .calls = fixed[0..2], .learned = null },
        .{ .name = "a cause a size cannot explain", .calls = &.{
            .{ .at_ms = 1, .provider = "gateway", .model = "private/model", .outcome = .failed, .failure = "rate_limited", .request_estimate = refused },
            fixed[1],
            fixed[2],
        }, .learned = null },
        .{ .name = "another model's refusal", .calls = &.{
            .{ .at_ms = 1, .provider = "gateway", .model = "other/model", .outcome = .failed, .failure = "invalid_request", .request_estimate = refused },
            fixed[1],
            fixed[2],
        }, .learned = null },
        .{ .name = "two refusals keep the smaller", .calls = &.{
            fixed[0],                                                                                                                                          fixed[1], fixed[2],
            .{ .at_ms = 4, .provider = "gateway", .model = "private/model", .outcome = .failed, .failure = "request_too_large", .request_estimate = smaller }, fixed[1], fixed[2],
        }, .learned = 130_000 },
        .{ .name = "the request taken after compaction was no smaller", .calls = &.{ fixed[0], fixed[1], larger_taken }, .learned = null },
        .{ .name = "a larger request taken later shows the window was wrong", .calls = &.{ fixed[0], fixed[1], fixed[2], larger_taken }, .learned = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const history = [_]types.HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("answer"),
            .execution = .{ .model_calls = @constCast(case.calls) },
        } }};
        var agent: Agent = .{};
        defer agent.deinit(alloc);
        agent.restoreLearnedContextWindow(&history, route);
        try std.testing.expectEqual(case.learned, agent.learnedContextWindow("gateway", "private/model"));
    }

    // A window this process learned stays.
    var live: Agent = .{};
    defer live.deinit(alloc);
    live.learnContextWindow(route, 90_000);
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = .{ .model_calls = @constCast(&fixed) },
    } }};
    live.restoreLearnedContextWindow(&history, route);
    try std.testing.expectEqual(@as(?usize, 90_000), live.learnedContextWindow("gateway", "private/model"));
}

test "a learned context window keeps the smallest refusal for its model and outlives the turns" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    const route = try model_provider.routeKey(alloc, .gateway, "private/model");
    defer alloc.free(route);
    try std.testing.expectEqual(@as(?usize, null), agent.learnedContextWindow("gateway", "private/model"));

    agent.learnContextWindow(route, 131_000);
    agent.learnContextWindow(route, 140_000);
    try std.testing.expectEqual(@as(?usize, 131_000), agent.learnedContextWindow("gateway", "private/model"));
    try std.testing.expectEqual(@as(?usize, null), agent.learnedContextWindow("gateway", "other/model"));

    // Compaction and a replaced history change the turns, not the model.
    agent.dropHistory(alloc);
    try agent.restoreHistory(alloc, &.{});
    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?usize, 131_000), agent.learnedContextWindow("gateway", "private/model"));

    // A request no larger than the refusal, taken after compaction, keeps it;
    // one as large as the window shows the window was wrong.
    agent.learnFromRefusal(route, 150_000, 40_000);
    try std.testing.expectEqual(@as(?usize, 131_000), agent.learnedContextWindow("gateway", "private/model"));
    agent.noteTakenRequest(route, 130_999);
    try std.testing.expectEqual(@as(?usize, 131_000), agent.learnedContextWindow("gateway", "private/model"));
    agent.noteTakenRequest(route, 131_000);
    try std.testing.expectEqual(@as(?usize, null), agent.learnedContextWindow("gateway", "private/model"));
    agent.learnFromRefusal(route, 120_000, 125_000);
    try std.testing.expectEqual(@as(?usize, null), agent.learnedContextWindow("gateway", "private/model"));
    agent.learnContextWindow(route, 131_000);

    // Another model's refusal replaces it, and an unmatchable route changes nothing.
    const other = try model_provider.routeKey(alloc, .gateway, "other/model");
    defer alloc.free(other);
    agent.learnContextWindow(other, 200_000);
    agent.learnContextWindow("", 1);
    try std.testing.expectEqual(@as(?usize, null), agent.learnedContextWindow("gateway", "private/model"));
    try std.testing.expectEqual(@as(?usize, 200_000), agent.learnedContextWindow("gateway", "other/model"));
}

const RequestTokenCalibrationState = struct {
    route: [model_provider.max_route_key_bytes]u8 = undefined,
    route_len: usize = 0,
    cost: runtime_prompt_context.RequestTokenCalibration = .{
        .request = .{ .serialized_bytes = 0, .text_tokens = 0, .estimated_input_tokens = 0 },
        .exact_input_tokens = 0,
    },

    pub fn routeSlice(self: *const RequestTokenCalibrationState) []const u8 {
        return self.route[0..self.route_len];
    }
};

test "request calibration and size limit keep a route of 300 and 1024 bytes and refuse one past the longest route" {
    const cost = runtime_prompt_context.RequestTokenCalibration{
        .request = .{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 },
        .exact_input_tokens = 90,
    };
    inline for (.{ 300, 1024 }) |len| {
        var agent: Agent = .{};
        defer agent.deinit(std.testing.allocator);
        const model = text_utils.repeat("m", len);
        agent.storeRequestTokenCalibration(model, cost);
        try std.testing.expect(agent.request_token_calibration != null);
        try std.testing.expectEqual(@as(usize, len), agent.request_token_calibration.?.routeSlice().len);
        agent.lowerRequestByteLimit(model, 4000);
        try std.testing.expectEqual(@as(?usize, 4000), agent.requestByteLimit(model));
    }

    var agent: Agent = .{};
    defer agent.deinit(std.testing.allocator);
    const too_long_route = text_utils.repeat("m", model_provider.max_route_key_bytes + 1);
    agent.storeRequestTokenCalibration(too_long_route, cost);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);
    agent.lowerRequestByteLimit(too_long_route, 4000);
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit(too_long_route));
}

test "the fixed request size keeps a route of the longest length and an empty or longer route forgets it" {
    var agent: Agent = .{};
    defer agent.deinit(std.testing.allocator);
    const longest_model = text_utils.repeat("m", model_provider.max_route_key_bytes - "gateway\x00".len);
    const longest_route = "gateway\x00" ++ longest_model;
    agent.storeRequestFixedTokens(longest_route, 1200);
    try std.testing.expectEqual(@as(?usize, 1200), agent.requestFixedTokens("gateway", longest_model));

    // An empty route, and one past the longest, forget what was kept.
    agent.storeRequestFixedTokens("", 900);
    try std.testing.expectEqual(@as(?RequestFixedTokensState, null), agent.request_fixed_tokens);
    agent.storeRequestFixedTokens(longest_route, 1200);
    agent.storeRequestFixedTokens(longest_route ++ "m", 900);
    try std.testing.expectEqual(@as(?RequestFixedTokensState, null), agent.request_fixed_tokens);
}

test "Agent request token calibration survives startTurn and dies with cleared history" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    const cost = runtime_prompt_context.RequestTokenCalibration{
        .request = .{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 },
        .exact_input_tokens = 90,
    };
    agent.storeRequestTokenCalibration(fixture_route, cost);
    try std.testing.expect(agent.request_token_calibration != null);
    try std.testing.expectEqualStrings(fixture_route, agent.request_token_calibration.?.routeSlice());
    try std.testing.expectEqual(@as(usize, 90), agent.request_token_calibration.?.cost.exact_input_tokens);

    // startTurn must not reset the calibration: the next turn's first request
    // is exactly what it exists for.
    agent.startTurn();
    try std.testing.expect(agent.request_token_calibration != null);

    // An unmatchable route clears rather than stores.
    agent.storeRequestTokenCalibration(text_utils.repeat("x", model_provider.max_route_key_bytes + 1), cost);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);

    agent.storeRequestTokenCalibration(fixture_route, cost);
    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);

    // A replaced history invalidates the calibration too.
    agent.storeRequestTokenCalibration(fixture_route, cost);
    try agent.restoreHistory(alloc, &.{});
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);
}

/// The route key of the `gateway` provider's `fixture/model`, which the
/// saved calls in these tests name.
const fixture_route = "gateway\x00fixture/model";

fn calibratedHistory(calls: []types.ModelCallRecord) [1]types.HistoryTurn {
    return .{.{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = .{ .model_calls = calls },
    } }};
}

test "a resumed Agent takes its calibration from the last saved turn request for its model" {
    const alloc = std.testing.allocator;
    const measured = runtime_prompt_context.RequestCost{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 };
    const other = runtime_prompt_context.RequestCost{ .serialized_bytes = 800, .text_tokens = 300, .estimated_input_tokens = 300 };
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = runtime_prompt_context.estimateOf(measured) },
        .{ .at_ms = 2, .provider = "gateway", .model = "other/model", .input_tokens = 700, .request_estimate = runtime_prompt_context.estimateOf(other) },
        // A record an older fx wrote has no estimate, so it sets nothing.
        .{ .at_ms = 3, .provider = "gateway", .model = "fixture/model", .input_tokens = 45 },
    };
    var history = calibratedHistory(&calls);
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    const restored = agent.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqualStrings(fixture_route, restored.routeSlice());
    try std.testing.expectEqual(@as(usize, 90), restored.cost.exact_input_tokens);
    try std.testing.expectEqual(@as(usize, 400), restored.cost.request.serialized_bytes);
    try std.testing.expectEqual(@as(usize, 100), restored.cost.request.text_tokens);

    var unmatched: Agent = .{};
    defer unmatched.deinit(alloc);
    unmatched.restoreRequestTokenCalibration(&history, "gateway\x00third/model");
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), unmatched.request_token_calibration);

    // Another provider that names the same model counts its own tokens.
    var elsewhere: Agent = .{};
    defer elsewhere.deinit(alloc);
    elsewhere.restoreRequestTokenCalibration(&history, "codex\x00fixture/model");
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), elsewhere.request_token_calibration);

    // Back on the first provider after another one measured its own, the
    // conversation takes the first's calibration from its history again.
    elsewhere.storeRequestTokenCalibration("codex\x00fixture/model", .{ .request = other, .exact_input_tokens = 7 });
    elsewhere.restoreRequestTokenCalibration(&history, fixture_route);
    const back = elsewhere.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqualStrings(fixture_route, back.routeSlice());
    try std.testing.expectEqual(@as(usize, 90), back.cost.exact_input_tokens);
    // And a route with no saved call of its own has none.
    elsewhere.restoreRequestTokenCalibration(&history, "gateway\x00third/model");
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), elsewhere.request_token_calibration);
}

test "a resumed Agent anchors a request that only adds an image to its saved call" {
    const alloc = std.testing.allocator;
    const image = "{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"AAAA\"}}";
    const second = "{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"BBBB\"}}";
    const request: agent_stream_provider.RequestData = .{
        .model = "fixture/model",
        .messages = &.{.{ .role = .user, .images = &.{.{ .path = @constCast("a.png"), .media_type = @constCast("image/png") }} }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    const saved = try runtime_prompt_context.measureProviderRequest(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[" ++ image ++ "]}]}", request);
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 2_000, .request_estimate = runtime_prompt_context.estimateOf(saved) },
    };
    var history = calibratedHistory(&calls);
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    const restored = agent.request_token_calibration orelse return error.TestExpectedCalibration;

    const added = try runtime_prompt_context.measureProviderRequest(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[" ++ image ++ "]},{\"role\":\"user\",\"content\":[" ++ second ++ "]}]}", request);
    const calibrated = runtime_prompt_context.calibrateProviderRequest(added, restored.cost);
    try std.testing.expectEqual(2_000 + (added.text_tokens - saved.text_tokens), calibrated.estimated_input_tokens);
}

test "a resumed Agent accepts a lower same-turn calibration count and scales from it" {
    const alloc = std.testing.allocator;
    const first = runtime_prompt_context.RequestCost{ .serialized_bytes = 400_000, .text_tokens = 100_000, .estimated_input_tokens = 100_000 };
    const second = runtime_prompt_context.RequestCost{ .serialized_bytes = 500_000, .text_tokens = 125_000, .estimated_input_tokens = 125_000 };
    const next = runtime_prompt_context.RequestCost{ .serialized_bytes = 600_000, .text_tokens = 150_000, .estimated_input_tokens = 150_000 };

    // Text-only turn whose later request reports a smaller positive count.
    var text_calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 140_000, .request_estimate = runtime_prompt_context.estimateOf(first) },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 60_000, .request_estimate = runtime_prompt_context.estimateOf(second) },
    };
    var text_history = calibratedHistory(&text_calls);
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&text_history, fixture_route);
    const restored = agent.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqual(@as(usize, 60_000), restored.cost.exact_input_tokens);
    try std.testing.expectEqual(@as(usize, 500_000), restored.cost.request.serialized_bytes);
    try std.testing.expectEqual(@as(usize, 72_000), runtime_prompt_context.calibrateProviderRequest(next, restored.cost).estimated_input_tokens);

    // Same-turn drop when calibration comes from validated initial_input_tokens.
    var initial_calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .initial_input_tokens = 140_000, .input_tokens = 200_000, .request_estimate = runtime_prompt_context.estimateOf(first) },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "stop", .initial_input_tokens = 60_000, .input_tokens = 220_000, .request_estimate = runtime_prompt_context.estimateOf(second) },
    };
    var initial_history = calibratedHistory(&initial_calls);
    var initial_agent: Agent = .{};
    defer initial_agent.deinit(alloc);
    initial_agent.restoreRequestTokenCalibration(&initial_history, fixture_route);
    const initial_restored = initial_agent.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqual(@as(usize, 60_000), initial_restored.cost.exact_input_tokens);

    // Mid-turn image addition whose later count is smaller anchors from 60,000.
    const image_a = "{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"AAAA\"}}";
    const image_b = "{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"BBBB\"}}";
    const text_request: agent_stream_provider.RequestData = .{
        .model = "fixture/model",
        .messages = &.{.{ .role = .user, .content = "hello" }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    const image_request: agent_stream_provider.RequestData = .{
        .model = "fixture/model",
        .messages = &.{.{ .role = .user, .images = &.{.{ .path = @constCast("a.png"), .media_type = @constCast("image/png") }} }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    const img_first = try runtime_prompt_context.measureProviderRequest(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}]}", text_request);
    const img_second = try runtime_prompt_context.measureProviderRequest(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hello\"}," ++ image_a ++ "]}]}", image_request);
    const img_third = try runtime_prompt_context.measureProviderRequest(alloc, "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hello\"}," ++ image_a ++ "]},{\"role\":\"user\",\"content\":[" ++ image_b ++ "]}]}", image_request);
    try std.testing.expect(img_first.image_identity == null);
    try std.testing.expect(img_second.image_identity != null);
    var image_calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 140_000, .request_estimate = runtime_prompt_context.estimateOf(img_first) },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 60_000, .request_estimate = runtime_prompt_context.estimateOf(img_second) },
    };
    var image_history = calibratedHistory(&image_calls);
    var image_agent: Agent = .{};
    defer image_agent.deinit(alloc);
    image_agent.restoreRequestTokenCalibration(&image_history, fixture_route);
    const image_restored = image_agent.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqual(@as(usize, 60_000), image_restored.cost.exact_input_tokens);
    try std.testing.expectEqual(img_second.serialized_bytes, image_restored.cost.request.serialized_bytes);
    const img_calibrated = runtime_prompt_context.calibrateProviderRequest(img_third, image_restored.cost);
    try std.testing.expectEqual(60_000 + (img_third.text_tokens - img_second.text_tokens), img_calibrated.estimated_input_tokens);
}

test "a compaction after a saved estimate leaves no calibration, and a calibrated Agent keeps its own" {
    const alloc = std.testing.allocator;
    const measured = runtime_prompt_context.RequestCost{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 };
    const estimate = runtime_prompt_context.estimateOf(measured);

    var compacted_after = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .purpose = .compaction, .input_tokens = 50 },
    };
    var compacted_history = calibratedHistory(&compacted_after);
    var compacted: Agent = .{};
    defer compacted.deinit(alloc);
    compacted.restoreRequestTokenCalibration(&compacted_history, fixture_route);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), compacted.request_token_calibration);

    // A compaction the provider failed installed nothing, so the estimate before it still counts.
    var failed_compaction = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .purpose = .compaction, .outcome = .failed, .failure = "Timeout" },
    };
    var failed_history = calibratedHistory(&failed_compaction);
    var failed: Agent = .{};
    defer failed.deinit(alloc);
    failed.restoreRequestTokenCalibration(&failed_history, fixture_route);
    try std.testing.expectEqual(@as(usize, 90), failed.request_token_calibration.?.cost.exact_input_tokens);

    // A summary that replaces the turns before it clears the calibration too.
    const before = calibratedHistory(&failed_compaction);
    var summarized = [_]types.HistoryTurn{ before[0], checkpointTurn("<context_handoff>summary</context_handoff>", 1) };
    var summary_agent: Agent = .{};
    defer summary_agent.deinit(alloc);
    summary_agent.restoreRequestTokenCalibration(&summarized, fixture_route);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), summary_agent.request_token_calibration);

    var live = [_]types.ModelCallRecord{.{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate }};
    var live_history = calibratedHistory(&live);
    var calibrated: Agent = .{};
    defer calibrated.deinit(alloc);
    calibrated.storeRequestTokenCalibration(fixture_route, .{ .request = measured, .exact_input_tokens = 7 });
    calibrated.restoreRequestTokenCalibration(&live_history, fixture_route);
    try std.testing.expectEqual(@as(usize, 7), calibrated.request_token_calibration.?.cost.exact_input_tokens);
}

test "a resumed Agent skips a saved call the live path would not store" {
    const alloc = std.testing.allocator;
    const estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    // Stored by the live path: a stop, and a length cut. The rest are not:
    // a content filter and a provider error fail the request, a reply with
    // no finish reason was interrupted, and a cancelled reply is not stored.
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "content_filter", .input_tokens = 500, .request_estimate = estimate },
        .{ .at_ms = 3, .provider = "gateway", .model = "fixture/model", .input_tokens = 700, .request_estimate = estimate },
        .{ .at_ms = 4, .provider = "gateway", .model = "fixture/model", .outcome = .cancelled, .finish = "stop", .input_tokens = 800, .request_estimate = estimate },
        .{ .at_ms = 5, .provider = "gateway", .model = "fixture/model", .finish = "provider_error", .input_tokens = 600, .request_estimate = estimate },
    };
    var history = calibratedHistory(&calls);
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    try std.testing.expectEqual(@as(usize, 90), agent.request_token_calibration.?.cost.exact_input_tokens);

    var length_calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "length", .input_tokens = 120, .request_estimate = estimate },
    };
    var length_history = calibratedHistory(&length_calls);
    var length_agent: Agent = .{};
    defer length_agent.deinit(alloc);
    length_agent.restoreRequestTokenCalibration(&length_history, fixture_route);
    try std.testing.expectEqual(@as(usize, 120), length_agent.request_token_calibration.?.cost.exact_input_tokens);

    var only_skipped = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "content_filter", .input_tokens = 500, .request_estimate = estimate },
    };
    var skipped_history = calibratedHistory(&only_skipped);
    var skipped: Agent = .{};
    defer skipped.deinit(alloc);
    skipped.restoreRequestTokenCalibration(&skipped_history, fixture_route);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), skipped.request_token_calibration);
}

test "a resumed Agent takes no calibration from a turn the compaction kept" {
    const alloc = std.testing.allocator;
    const estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    // The kept turn's request went out before the compaction, and the
    // request after it failed, so the live path holds no calibration.
    var kept_calls = [_]types.ModelCallRecord{.{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate }};
    var failed_calls = [_]types.ModelCallRecord{.{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .outcome = .failed, .failure = "BadRequest" }};
    var summary = checkpointTurn("<context_handoff>summary</context_handoff>", 1);
    summary.compacted_summary.kept_turns = 1;
    var history = [_]types.HistoryTurn{ summary, calibratedHistory(&kept_calls)[0], calibratedHistory(&failed_calls)[0] };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);
}

test "a resumed Agent takes no calibration from a request its turn sent before compacting" {
    const alloc = std.testing.allocator;
    // fx saves the compaction count with every estimate.
    var estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    estimate.compaction_count = 0;
    // The turn compacted before its second request without asking a model,
    // so no compaction call follows the first one, and the second failed.
    // A process that goes on after the compaction holds this shape: its
    // summary counts only the turns before this one as kept.
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 90, .request_estimate = estimate },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .outcome = .failed, .failure = "BadRequest", .after_tool_step_count = 1 },
    };
    var history = [_]types.HistoryTurn{ checkpointTurn("<context_handoff>summary</context_handoff>", 1), calibratedHistory(&calls)[0] };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);
}

test "a request its turn sent after compacting calibrates a resumed Agent" {
    const alloc = std.testing.allocator;
    var before = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    before.compaction_count = 0;
    var after = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 200, .text_tokens = 50, .estimated_input_tokens = 50 });
    after.compaction_count = 1;
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 90, .request_estimate = before },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 45, .request_estimate = after, .after_tool_step_count = 1 },
    };
    var history = [_]types.HistoryTurn{ checkpointTurn("<context_handoff>summary</context_handoff>", 1), calibratedHistory(&calls)[0] };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    const restored = agent.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqual(@as(usize, 45), restored.cost.exact_input_tokens);
    try std.testing.expectEqual(@as(usize, 200), restored.cost.request.serialized_bytes);
}

test "a resumed Agent calibrates from a call an older fx saved after the newest compaction" {
    const alloc = std.testing.allocator;
    // An fx from before the compaction count saved none: the session
    // compacted, then went on with that fx.
    const estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    var calls = [_]types.ModelCallRecord{.{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate }};
    var history = [_]types.HistoryTurn{ checkpointTurn("<context_handoff>summary</context_handoff>", 6), calibratedHistory(&calls)[0] };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&history, fixture_route);
    const restored = agent.request_token_calibration orelse return error.TestExpectedCalibration;
    try std.testing.expectEqual(@as(usize, 90), restored.cost.exact_input_tokens);
}

test "a resumed Agent skips provider-executed tool calls saved by an older fx and keeps prior clean calibration" {
    const alloc = std.testing.allocator;
    const estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    for ([_][]const u8{ "tool_calls", "stop" }) |finish| {
        var clean_calls = [_]types.ModelCallRecord{
            .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 90, .request_estimate = estimate },
        };
        var provider_tool_calls = [_]types.ToolCall{.{
            .id = "call_provider_1",
            .name = "exa_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        }};
        var provider_steps = [_]types.ToolExecutionStep{.{ .tool_calls = &provider_tool_calls }};
        var provider_calls = [_]types.ModelCallRecord{
            .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = finish, .input_tokens = 800_000, .request_estimate = estimate, .after_tool_step_count = 0 },
        };
        var history = [_]types.HistoryTurn{
            calibratedHistory(&clean_calls)[0],
            .{ .assistant = .{
                .user = .{ .text = @constCast("search") },
                .assistant = @constCast("found"),
                .execution = .{ .tool_steps = &provider_steps, .model_calls = &provider_calls },
            } },
        };
        var agent: Agent = .{};
        defer agent.deinit(alloc);
        agent.restoreRequestTokenCalibration(&history, fixture_route);
        const restored = agent.request_token_calibration orelse return error.TestExpectedCalibration;
        try std.testing.expectEqual(@as(usize, 90), restored.cost.exact_input_tokens);
    }

    // A local-only tool step still calibrates, and a later clean call supersedes it.
    var local_tool_calls = [_]types.ToolCall{.{ .id = "call_local_1", .name = "read_file", .arguments_json = "{}" }};
    var provider_tool_calls = [_]types.ToolCall{.{ .id = "call_provider_2", .name = "exa_search", .arguments_json = "{}", .provenance = .provider_executed }};
    var steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = &local_tool_calls },
        .{ .tool_calls = &provider_tool_calls },
    };
    var calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 110, .request_estimate = estimate, .after_tool_step_count = 0 },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 800_000, .request_estimate = estimate, .after_tool_step_count = 1 },
        .{ .at_ms = 3, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 140, .request_estimate = estimate, .after_tool_step_count = 2 },
    };
    var mixed_history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps, .model_calls = &calls },
    } }};
    var before_clean = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps, .model_calls = calls[0..2] },
    } }};
    var before_agent: Agent = .{};
    defer before_agent.deinit(alloc);
    before_agent.restoreRequestTokenCalibration(&before_clean, fixture_route);
    try std.testing.expectEqual(@as(usize, 110), before_agent.request_token_calibration.?.cost.exact_input_tokens);

    var after_agent: Agent = .{};
    defer after_agent.deinit(alloc);
    after_agent.restoreRequestTokenCalibration(&mixed_history, fixture_route);
    try std.testing.expectEqual(@as(usize, 140), after_agent.request_token_calibration.?.cost.exact_input_tokens);
}

test "a resumed Agent trusts saved provider_executed_tools over step lookup" {
    const alloc = std.testing.allocator;
    const estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    var provider_tool_calls = [_]types.ToolCall{.{ .id = "call_p", .name = "exa_search", .arguments_json = "{}", .provenance = .provider_executed }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &provider_tool_calls }};

    // An earlier clean call sharing after_tool_step_count = 0 stays usable when
    // explicitly marked false, while the later call marked true is skipped even
    // when its after_tool_step_count is past tool_steps.
    var shared_step_calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "length", .input_tokens = 95, .provider_executed_tools = false, .request_estimate = estimate, .after_tool_step_count = 0 },
        .{ .at_ms = 2, .provider = "gateway", .model = "fixture/model", .finish = "stop", .input_tokens = 800_000, .provider_executed_tools = true, .request_estimate = estimate, .after_tool_step_count = 1 },
    };
    var shared_history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = .{ .tool_steps = &steps, .model_calls = &shared_step_calls },
    } }};
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.restoreRequestTokenCalibration(&shared_history, fixture_route);
    try std.testing.expectEqual(@as(usize, 95), agent.request_token_calibration.?.cost.exact_input_tokens);

    // An interrupted turn whose only completed call ran provider tools leaves no calibration.
    var interrupted_calls = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "fixture/model", .finish = "tool_calls", .input_tokens = 800_000, .provider_executed_tools = true, .request_estimate = estimate },
    };
    var interrupted_history = [_]types.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("question") },
        .execution = .{ .model_calls = &interrupted_calls },
    } }};
    var interrupted_agent: Agent = .{};
    defer interrupted_agent.deinit(alloc);
    interrupted_agent.restoreRequestTokenCalibration(&interrupted_history, fixture_route);
    try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), interrupted_agent.request_token_calibration);
}

test "a resumed Agent calibrates from initial_input_tokens on continued replies" {
    const alloc = std.testing.allocator;
    const estimate = runtime_prompt_context.estimateOf(.{ .serialized_bytes = 400, .text_tokens = 100, .estimated_input_tokens = 100 });
    const Case = struct {
        initial: ?u64,
        total: ?u64,
        expected: ?usize,
    };
    const cases = [_]Case{
        .{ .initial = 13_600, .total = 91_394, .expected = 13_600 },
        .{ .initial = 13_600, .total = 13_600, .expected = 13_600 },
        // Corrupt initial count above summed total falls back to total.
        .{ .initial = 200_000, .total = 91_394, .expected = 91_394 },
        // Zero initial count falls back to total.
        .{ .initial = 0, .total = 91_394, .expected = 91_394 },
        // Initial count without a reported total cannot be bounded, so it is ignored.
        .{ .initial = 13_600, .total = null, .expected = null },
        .{ .initial = null, .total = 91_394, .expected = 91_394 },
        .{ .initial = null, .total = null, .expected = null },
    };
    for (cases) |case| {
        var calls = [_]types.ModelCallRecord{.{
            .at_ms = 1,
            .provider = "gateway",
            .model = "fixture/model",
            .finish = "stop",
            .initial_input_tokens = case.initial,
            .input_tokens = case.total,
            .request_estimate = estimate,
        }};
        var history = [_]types.HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("answer"),
            .execution = .{ .model_calls = &calls },
        } }};
        var agent: Agent = .{};
        defer agent.deinit(alloc);
        agent.restoreRequestTokenCalibration(&history, fixture_route);
        if (case.expected) |want| {
            try std.testing.expectEqual(want, agent.request_token_calibration.?.cost.exact_input_tokens);
        } else {
            try std.testing.expectEqual(@as(?RequestTokenCalibrationState, null), agent.request_token_calibration);
        }
    }
}

test "Agent keeps its toolbox menu when compaction drops the history and loses it when the history is cleared" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.toolbox_menu.keep(alloc, "", "- review", 7);
    const menu = agent.toolbox_menu.get().?;

    agent.toolbox_menu.noted_hash = 11;
    agent.dropHistory(alloc);
    try std.testing.expectEqualStrings("- review", agent.toolbox_menu.get().?);
    // The slice a request took before the compaction still reads the menu.
    try std.testing.expectEqualStrings("- review", menu);
    // What the dropped turns noted is forgotten: only the menu is known.
    try std.testing.expectEqual(@as(u64, 7), agent.toolbox_menu.noted_hash);

    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?[]const u8, null), agent.toolbox_menu.get());
}

fn menuTurn(execution: types.ExecutionMemory) types.HistoryTurn {
    return .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer"), .execution = execution } };
}

fn checkpointTurn(summary: []const u8, compaction_count: usize) types.HistoryTurn {
    return .{ .compacted_summary = .{ .summary = @constCast(summary), .removed_turn_count = 1, .compaction_count = compaction_count } };
}

test "an Agent that kept one history's menu sends the menu of the history restored into it, never the old one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.toolbox_menu.keep(alloc, "", "- menu of A", 7);
    agent.toolbox_menu.noted_hash = 11;

    const saved_b = [_]types.HistoryTurn{menuTurn(.{ .toolbox_menu = .{ .text = @constCast("- menu of B"), .entries_hash = 9 } })};
    try agent.restoreHistory(alloc, &saved_b);
    try agent.restoreToolboxMenu(alloc, arena, agent.history.items, null);
    try std.testing.expectEqualStrings("- menu of B", agent.toolbox_menu.get().?);
    try std.testing.expectEqual(@as(u64, 9), agent.toolbox_menu.entries_hash);
    try std.testing.expectEqual(@as(u64, 9), agent.toolbox_menu.noted_hash);

    // A history that saved no menu leaves the next request to render one.
    try agent.toolbox_menu.keep(alloc, "", "- menu of A", 7);
    const unsaved = [_]types.HistoryTurn{menuTurn(.{})};
    try agent.restoreHistory(alloc, &unsaved);
    try agent.restoreToolboxMenu(alloc, arena, agent.history.items, null);
    try std.testing.expectEqual(@as(?[]const u8, null), agent.toolbox_menu.get());
}

test "a resumed Agent sends the rules its newest turn saved since the newest compaction, with later notes' files at their stamps" {
    const alloc = std.testing.allocator;
    var seed = [_]types.SavedRuleCopy{.{ .path = @constCast("/w/AGENTS.md"), .stamp = 7, .seeded = true }};
    const first: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules of turn 1"), .copies = &seed, .compaction_count = 0 };
    var sources = [_]types.ContextNoteSource{.{ .path = "/w/AGENTS.md", .stamp = 9 }};
    var notes = [_]types.PersistedContextNote{.{ .text = @constCast("edit"), .after_tool_step_count = 0, .sources = &sources }};
    const history = [_]types.HistoryTurn{ menuTurn(.{ .sent_rules = first }), menuTurn(.{ .context_notes = &notes }) };

    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreSentRules(alloc, &history, null, "/w");
    try std.testing.expectEqualStrings("rules of turn 1", agent.sent_rules.instructions.?);
    try std.testing.expect(!agent.sent_rules.unsaved);
    // The note's stamp stands for the file, and the seed is checked.
    try std.testing.expectEqual(@as(usize, 1), agent.sent_rules.copies.items.len);
    try std.testing.expectEqual(@as(u64, 9), agent.sent_rules.copies.items[0].stamp);
    try std.testing.expect(!agent.sent_rules.isSeed("/w/AGENTS.md"));

    // Rules the conversation already holds stay.
    const later: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules of the attempt"), .copies = &.{}, .compaction_count = 0 };
    try agent.restoreSentRules(alloc, &history, .{ .sent_rules = later }, "/w");
    try std.testing.expectEqualStrings("rules of turn 1", agent.sent_rules.instructions.?);

    // A recovered attempt's own rules are newer than its history's.
    agent.sent_rules.clear(alloc);
    try agent.restoreSentRules(alloc, &history, .{ .sent_rules = later }, "/w");
    try std.testing.expectEqualStrings("rules of the attempt", agent.sent_rules.instructions.?);
    try std.testing.expectEqual(@as(usize, 0), agent.sent_rules.copies.items.len);

    // `/resume` into another session sends that session's rules, never the
    // ones this conversation held.
    const other: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules of the other session"), .copies = &.{}, .compaction_count = 0 };
    const other_history = [_]types.HistoryTurn{menuTurn(.{ .sent_rules = other })};
    try agent.restoreHistory(alloc, &other_history);
    try agent.restoreSentRules(alloc, agent.history.items, null, "/w");
    try std.testing.expectEqualStrings("rules of the other session", agent.sent_rules.instructions.?);
}

test "a resumed Agent gathers the rules again after a compaction or in another workspace" {
    const alloc = std.testing.allocator;
    const saved: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules before"), .copies = &.{}, .compaction_count = 0 };
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    // A checkpoint after the saving turn replaced the prefix those rules began.
    const compacted = [_]types.HistoryTurn{ menuTurn(.{ .sent_rules = saved }), checkpointTurn("<context_handoff>summary</context_handoff>", 1), menuTurn(.{}) };
    try agent.restoreSentRules(alloc, &compacted, null, "/w");
    try std.testing.expectEqual(@as(?[]u8, null), agent.sent_rules.instructions);

    // A session opened in another folder takes that folder's rules.
    const moved = [_]types.HistoryTurn{menuTurn(.{ .sent_rules = saved })};
    try agent.restoreSentRules(alloc, &moved, null, "/elsewhere");
    try std.testing.expectEqual(@as(?[]u8, null), agent.sent_rules.instructions);

    // Rules a turn saved after the checkpoint come back.
    var after = saved;
    after.instructions = @constCast("rules after");
    after.compaction_count = 1;
    const resumed = [_]types.HistoryTurn{ menuTurn(.{ .sent_rules = saved }), checkpointTurn("<context_handoff>summary</context_handoff>", 1), menuTurn(.{ .sent_rules = after }) };
    try agent.restoreSentRules(alloc, &resumed, null, "/w");
    try std.testing.expectEqualStrings("rules after", agent.sent_rules.instructions.?);
}

test "a restored history measures its own fixed request part" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.storeRequestFixedTokens(fixture_route, 1200);
    const saved = [_]types.HistoryTurn{menuTurn(.{})};
    try agent.restoreHistory(alloc, &saved);
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("gateway", "fixture/model"));
    agent.storeRequestFixedTokens(fixture_route, 1200);
    try agent.restoreHistory(alloc, &.{});
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("gateway", "fixture/model"));
}

test "a cleared conversation measures its own fixed request part, and a compaction keeps it" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    agent.storeRequestFixedTokens(fixture_route, 1200);

    // A compaction goes on with the same instructions and tools.
    agent.dropHistory(alloc);
    try std.testing.expectEqual(@as(?usize, 1200), agent.requestFixedTokens("gateway", "fixture/model"));

    // Another provider that names the same model measures its own.
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("codex", "fixture/model"));
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("gateway", "other/model"));
    agent.storeRequestFixedTokens(fixture_route, null);
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("gateway", "fixture/model"));
    agent.storeRequestFixedTokens(fixture_route, 1200);

    // `/clear`, `/new`, and loading another session start a conversation
    // whose instructions and tools can differ.
    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("gateway", "fixture/model"));
}

test "a resumed conversation sends the menu its history saved, and the newest change note counts as told (D103)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]types.HistoryTurn{
        menuTurn(.{ .toolbox_menu = .{ .text = @constCast("lead\n- review"), .entries_hash = 7 } }),
        menuTurn(.{ .toolbox_noted = .{ .entries_hash = 11, .compaction_count = 0 } }),
        menuTurn(.{ .toolbox_noted = .{ .entries_hash = 13, .compaction_count = 0 } }),
        menuTurn(.{}),
    };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreToolboxMenu(alloc, arena, &history, null);
    try std.testing.expectEqualStrings("lead\n- review", agent.toolbox_menu.get().?);
    try std.testing.expectEqual(@as(u64, 7), agent.toolbox_menu.entries_hash);
    try std.testing.expectEqual(@as(u64, 13), agent.toolbox_menu.noted_hash);

    // Without a note the menu itself is what the conversation was told.
    var unnoted: Agent = .{};
    defer unnoted.deinit(alloc);
    try unnoted.restoreToolboxMenu(alloc, arena, history[0..1], null);
    try std.testing.expectEqual(@as(u64, 7), unnoted.toolbox_menu.noted_hash);
}

test "after a compaction the menu it saved is sent, and only the notes added after it count as told (D103)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const saved = "fx-compactor-v1\n{\"toolbox_menu\":{\"text\":\"- review\\n- fixture\",\"entries_hash\":7}}";
    // The turn the compaction kept noted 11 before the compaction, whose
    // summary took that note; the turn after it noted 13.
    const history = [_]types.HistoryTurn{
        checkpointTurn(saved, 1),
        menuTurn(.{ .toolbox_noted = .{ .entries_hash = 11, .compaction_count = 0 } }),
        menuTurn(.{ .toolbox_noted = .{ .entries_hash = 13, .compaction_count = 1 } }),
    };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreToolboxMenu(alloc, arena, &history, null);
    try std.testing.expectEqualStrings("- review\n- fixture", agent.toolbox_menu.get().?);
    try std.testing.expectEqual(@as(u64, 13), agent.toolbox_menu.noted_hash);

    // As one process does after compacting (`dropHistory`): the menu's own
    // entries are all the conversation is known to have been told.
    var kept_only: Agent = .{};
    defer kept_only.deinit(alloc);
    try kept_only.restoreToolboxMenu(alloc, arena, history[0..2], null);
    try std.testing.expectEqual(@as(u64, 7), kept_only.toolbox_menu.noted_hash);
}

test "a checkpoint that saved no menu leaves the next request to render one (D103)" {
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
    try debug_trace.configureForTest(alloc, trace_path);
    const before = menuTurn(.{ .toolbox_menu = .{ .text = @constCast("- review"), .entries_hash = 7 } });
    // An fx from before D103 wrote these: a payload without the field, and
    // the plain summary of an older compactor.
    for ([_][]const u8{ "fx-compactor-v1\n{\"earlier\":\"e\"}", "<context_handoff>summary</context_handoff>" }) |summary| {
        const history = [_]types.HistoryTurn{ before, checkpointTurn(summary, 1), menuTurn(.{}) };
        var agent: Agent = .{};
        defer agent.deinit(alloc);
        try agent.restoreToolboxMenu(alloc, arena, &history, null);
        try std.testing.expectEqual(@as(?[]const u8, null), agent.toolbox_menu.get());
    }
    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", arena, .limited(1 << 16));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "[toolbox] checkpoint without a saved menu compaction=1: the next request renders one unless a later turn saved one"));
}

test "a recovered turn's first attempt is the newest saved turn, and a kept menu is never replaced (D103)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]types.HistoryTurn{menuTurn(.{ .toolbox_menu = .{ .text = @constCast("- review"), .entries_hash = 7 } })};

    var recovered: Agent = .{};
    defer recovered.deinit(alloc);
    try recovered.restoreToolboxMenu(alloc, arena, &history, .{ .toolbox_noted = .{ .entries_hash = 5, .compaction_count = 0 } });
    try std.testing.expectEqual(@as(u64, 5), recovered.toolbox_menu.noted_hash);
    var first: Agent = .{};
    defer first.deinit(alloc);
    try first.restoreToolboxMenu(alloc, arena, &.{}, .{ .toolbox_menu = .{ .text = @constCast("- attempt"), .entries_hash = 3 } });
    try std.testing.expectEqualStrings("- attempt", first.toolbox_menu.get().?);

    var live: Agent = .{};
    defer live.deinit(alloc);
    try live.toolbox_menu.keep(alloc, "", "- live", 9);
    live.toolbox_menu.noted_hash = 10;
    try live.restoreToolboxMenu(alloc, arena, &history, null);
    try std.testing.expectEqualStrings("- live", live.toolbox_menu.get().?);
    try std.testing.expectEqual(@as(u64, 10), live.toolbox_menu.noted_hash);
}

test "a saved menu larger than any menu fx renders is left out (D103)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const oversized = try arena.alloc(u8, toolbox.max_lead_bytes + toolbox.max_menu_bytes + 1);
    @memset(oversized, 'x');
    const history = [_]types.HistoryTurn{menuTurn(.{ .toolbox_menu = .{ .text = oversized, .entries_hash = 7 } })};
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreToolboxMenu(alloc, arena, &history, null);
    try std.testing.expectEqual(@as(?[]const u8, null), agent.toolbox_menu.get());
}

test "Agent request size limit only lowers, follows the model, and dies with cleared history" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("fixture/model"));
    agent.lowerRequestByteLimit("fixture/model", 4000);
    agent.lowerRequestByteLimit("fixture/model", 9000);
    try std.testing.expectEqual(@as(?usize, 4000), agent.requestByteLimit("fixture/model"));
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("other/model"));
    agent.startTurn();
    try std.testing.expectEqual(@as(?usize, 4000), agent.requestByteLimit("fixture/model"));

    agent.lowerRequestByteLimit("other/model", 7000);
    try std.testing.expectEqual(@as(?usize, 7000), agent.requestByteLimit("other/model"));
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("fixture/model"));

    agent.lowerRequestByteLimit(text_utils.repeat("x", model_provider.max_route_key_bytes + 1), 10);
    try std.testing.expectEqual(@as(?usize, 7000), agent.requestByteLimit("other/model"));

    agent.clearHistory(alloc);
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("other/model"));
    agent.lowerRequestByteLimit("other/model", 7000);
    try agent.restoreHistory(alloc, &.{});
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit("other/model"));

    // Two providers that name the same model learn their own limits.
    const gateway_route = try model_provider.routeKey(alloc, .gateway, "same/model");
    defer alloc.free(gateway_route);
    const codex_route = try model_provider.routeKey(alloc, .codex, "same/model");
    defer alloc.free(codex_route);
    agent.lowerRequestByteLimit(gateway_route, 5000);
    try std.testing.expectEqual(@as(?usize, 5000), agent.requestByteLimit(gateway_route));
    try std.testing.expectEqual(@as(?usize, null), agent.requestByteLimit(codex_route));
}

test "Agent startTurn consumes freshness and resets usage" {
    var agent: Agent = .{};
    agent.turn_usage = .{ .input_tokens = 4 };
    agent.startTurn();
    try std.testing.expect(!agent.fresh);
    try std.testing.expectEqual(@as(?u64, null), agent.turn_usage.input_tokens);
}

test "Agent accumulates per-turn usage with saturation" {
    var agent: Agent = .{};
    agent.startTurn();
    agent.observeUsage(.{ .input_tokens = 4, .output_tokens = 2 });
    agent.observeUsage(.{ .input_tokens = 3, .reasoning_tokens = 1 });
    try std.testing.expectEqual(@as(?u64, 7), agent.turn_usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), agent.turn_usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 1), agent.turn_usage.reasoning_tokens);

    agent.observeUsage(.{ .input_tokens = std.math.maxInt(u64) });
    try std.testing.expectEqual(
        @as(?u64, std.math.maxInt(u64)),
        agent.turn_usage.input_tokens,
    );
}

test "Agent history restore is transactional" {
    const alloc = testing_allocator.no_resize;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    try agent.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("old") },
        .assistant = @constCast("answer"),
    } });
    const replacement = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("new") },
        .assistant = @constCast("response"),
    } }};
    agent.storeRequestFixedTokens(fixture_route, 1200);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        agent.restoreHistory(failing.allocator(), &replacement),
    );
    try std.testing.expectEqual(@as(usize, 1), agent.history.items.len);
    try std.testing.expectEqualStrings("old", agent.history.items[0].assistant.user.text);
    // The old conversation goes on, so its measured fixed part stays.
    try std.testing.expectEqual(@as(?usize, 1200), agent.requestFixedTokens("gateway", "fixture/model"));

    try agent.restoreHistory(alloc, &replacement);
    try std.testing.expectEqualStrings("new", agent.history.items[0].assistant.user.text);
    try std.testing.expectEqual(@as(?usize, null), agent.requestFixedTokens("gateway", "fixture/model"));
}

test "Agent checkpoint restores only into a fresh owner" {
    const alloc = std.testing.allocator;
    var source: Agent = .{};
    defer source.deinit(alloc);
    try source.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("before") },
        .assistant = @constCast("after"),
    } });
    const bytes = try source.checkpoint(alloc, .{});
    defer alloc.free(bytes);

    var restored: Agent = .{};
    defer restored.deinit(alloc);
    (try restored.restoreCheckpoint(alloc, bytes)).free(alloc);
    try std.testing.expectEqualStrings("before", restored.history.items[0].assistant.user.text);
    try std.testing.expectError(error.AgentNotFresh, restored.restoreCheckpoint(alloc, bytes));
}

fn turnHasPeerFrame(turn: types.HistoryTurn) bool {
    return switch (turn) {
        .compacted_summary => false,
        .assistant => |entry| entry.user.author == .peer or
            agent_frame.isPeerFrameNoAlloc(entry.user.text) or
            executionHasPeerFrame(entry.execution) or
            (if (entry.saved_execution) |saved| executionHasPeerFrame(saved) else false),
        .interrupted => |entry| entry.user.author == .peer or
            agent_frame.isPeerFrameNoAlloc(entry.user.text) or
            executionHasPeerFrame(entry.execution) or
            (if (entry.saved_execution) |saved| executionHasPeerFrame(saved) else false),
    };
}

fn executionHasPeerFrame(execution: types.ExecutionMemory) bool {
    if (execution.peer_tainted_prefix) return true;
    for (execution.steering) |item| {
        if (item.peer_tainted or agent_frame.isPeerFrameNoAlloc(item.text)) return true;
    }
    return false;
}

test "Agent peer_seen latches on peer frame and resets only in clearHistory" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try std.testing.expect(!agent.peer_seen.load(.acquire));

    const frame = try agent_frame.peerMessage(alloc, .{
        .name = "alpha",
        .peer_id = "peer-1",
        .message_id = "m1",
        .text = "hello",
    });
    defer alloc.free(frame);

    try agent.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = frame, .author = .peer },
        .assistant = @constCast("ack"),
    } });
    try std.testing.expect(agent.peer_seen.load(.acquire));

    // Compaction's dropHistory keeps peer_seen latched.
    agent.dropHistory(alloc);
    try std.testing.expect(agent.peer_seen.load(.acquire));

    // restoreHistory does not clear peer_seen.
    const plain = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("hi") },
        .assistant = @constCast("ok"),
    } }};
    try agent.restoreHistory(alloc, &plain);
    try std.testing.expect(agent.peer_seen.load(.acquire));

    // Only clearHistory resets peer_seen.
    agent.clearHistory(alloc);
    try std.testing.expect(!agent.peer_seen.load(.acquire));

    // Restoring a history with a peer frame latches peer_seen again.
    const with_peer = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = frame },
        .assistant = @constCast("done"),
    } }};
    try agent.restoreHistory(alloc, &with_peer);
    try std.testing.expect(agent.peer_seen.load(.acquire));

    // notePeerSeenForTurn also inspects saved_execution before callers drop it.
    agent.clearHistory(alloc);
    var steering = [_]types.PersistedSteering{.{ .text = frame, .after_tool_step_count = 0 }};
    agent.notePeerSeenForTurn(.{ .assistant = .{
        .user = .{ .text = @constCast("plain") },
        .assistant = @constCast("done"),
        .saved_execution = .{ .steering = &steering },
    } });
    try std.testing.expect(agent.peer_seen.load(.acquire));

    // notePeerSeenInHistory latches on a history slice directly.
    agent.clearHistory(alloc);
    agent.notePeerSeenInHistory(&with_peer);
    try std.testing.expect(agent.peer_seen.load(.acquire));
}

test "Agent checkpoint restore consumes freshness for empty history" {
    const alloc = std.testing.allocator;
    var source: Agent = .{};
    defer source.deinit(alloc);
    const bytes = try source.checkpoint(alloc, .{});
    defer alloc.free(bytes);

    var restored: Agent = .{};
    defer restored.deinit(alloc);
    (try restored.restoreCheckpoint(alloc, bytes)).free(alloc);
    try std.testing.expectError(error.AgentNotFresh, restored.restoreCheckpoint(alloc, bytes));
}
