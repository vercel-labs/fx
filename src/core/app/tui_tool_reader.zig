//! The TUI's main agent's tool cards, drawn from its own turn's protocol
//! messages (S14c-2): each `tool_call` and `tool_call_update` the turn sends
//! becomes the lifecycle event, command output or output end the TUI's
//! drawing takes, with its row worded by core's own functions
//! (`agent_tool_presentation` `provisionalRow`, `startRow`, `streamedEndRow`,
//! `outcomeRow`, `subagentPreviewRow`) from the card's facts.
//!
//! What it reads that no message carries is the in-memory note the TUI sets
//! around each hook (`Note`): which drawing event the message stands for, the
//! TUI's own id for the call, and the facts only the leader TUI's own screen
//! shows, with their secrets (`local_target` and the others), which no
//! encoder writes (`tests/tla/acp/AcpTuiClient.tla` LocalStaysLocal).
const std = @import("std");
const types = @import("../../libfx/lib.zig").types;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const text_utils = @import("../../libfx/lib.zig").text_utils;
const tool_dispatch = @import("../../libfx/lib.zig").tool_dispatch;
const command_output_content = @import("../../libfx/lib.zig").command_output_content;
const agent_tool_presentation = @import("../../libfx/lib.zig").agent_tool_presentation;
const diff = @import("shared").diff;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// The tool a provider's search is worded from. Core words every provider's search tool's rows
/// alike (`isProviderSearchAlias`), and the card names none of them.
const provider_search_tool = "exa_search";

/// What the TUI knows about the message it is about to send: the drawing
/// event it stands for, the TUI's own id for the call, and the facts only
/// the leader's own screen shows. Lent for the one hook.
pub const Note = struct {
    kind: Kind,
    id: types.ToolLifecycleId,
    local_target: ?[]const u8 = null,
    local_arguments_json: ?[]const u8 = null,
    local_label_value: ?[]const u8 = null,
    local_display_target: ?[]const u8 = null,
    /// The target of the saved call a `read_tool_result` call reopened, as
    /// the call has it, which the message masks.
    opened_target: ?[]const u8 = null,

    pub const Kind = enum { provisional, started, terminal, preview, output, output_complete, mcp_progress, web_progress, diff };
};

/// An edit's file change as its message says it: the rows of its preview and
/// of its review, which the TUI formats as its diff block and its Ctrl+O view.
/// Lent for the call.
pub const FileChangeView = struct {
    path: []const u8,
    display_path: ?[]const u8,
    /// The file did not exist before the change.
    created: bool = false,
    additions: usize,
    deletions: usize,
    truncated: bool,
    preview: []const diff.PreviewLine,
    review: []const diff.ReviewLine,
};

/// The preview of `change` that the TUI's diff block shows, as the host's own
/// preview has it. Its strings are `change`'s or live in `arena`.
pub fn fileChangePreview(arena: Allocator, change: FileChangeView) !diff.FileChangePreview {
    const shown = change.display_path orelse change.path;
    // A change with no added or removed line shows one notice row, as the host's preview does:
    // a new file with no line is empty.
    const lines = if (change.additions == 0 and change.deletions == 0) blk: {
        const notice = try arena.alloc(diff.PreviewLine, 1);
        notice[0] = .{ .op = .notice, .text = if (change.created) "empty file" else "no content changes" };
        break :blk notice;
    } else change.preview;
    // The host refuses a change whose path it cannot encode, so only a message from another
    // fx can name one; it keeps the path as sent.
    const path = text_utils.encodeTerminalSafePathTail(arena, shown, diff.max_encoded_path_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathBasenameTooLong => blk: {
            debug_trace.logf("tui_cards", "event=diff_path_unencoded bytes={d}", .{shown.len});
            break :blk text_utils.EncodedPathTail{ .bytes = @constCast(shown), .basename_start = if (std.mem.findScalarLast(u8, shown, '/')) |slash| slash + 1 else 0, .source_truncated = false };
        },
    };
    return .{
        .path = path.bytes,
        .path_basename_start = path.basename_start,
        .path_source_truncated = path.source_truncated,
        .lines = lines,
        .additions = change.additions,
        .deletions = change.deletions,
        .truncated = change.truncated,
    };
}

/// Where the reader draws, and what words its rows.
pub const Draw = struct {
    ctx: *anyopaque,
    lifecycle: *const fn (ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void,
    command_output: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId, stream: command_output_content.Stream, bytes: []const u8) anyerror!void,
    command_output_complete: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId) anyerror!void,
    /// A running MCP tool's progress text, which the TUI words as its row.
    mcp_progress: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId, text: []const u8) anyerror!void,
    /// A web fetch's or search's progress, which the TUI words as its row.
    web_fetch_progress: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId, progress: types.WebFetchProgress) anyerror!void,
    web_search_progress: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId, progress: types.WebSearchProgress) anyerror!void,
    /// An edit's file change, which the TUI shows as its diff block.
    diff_block: *const fn (ctx: *anyopaque, id: types.ToolLifecycleId, change: FileChangeView) anyerror!void,
    words: agent_tool_presentation.RowWords,
    registry: tool_dispatch.Registry,
};

/// What the reader keeps of one call, from its card and its later updates,
/// until the call ends or the turn does. Every string is owned.
const Card = struct {
    tool_name: []u8,
    activity: types.ToolActivityKind,
    started: bool = false,
    /// The call's whole arguments, from its start, or from its streamed card once they all came.
    local_arguments_json: ?[]u8 = null,
    local_display_target: ?[]u8 = null,
    /// The tool the model invoked for a streamed card, such as `toolbox` for a toolbox run.
    invoked_tool: ?[]u8 = null,
    /// What fx resolved the call's target to (the card's `path`), which core words some rows from.
    resolved_display_target: ?[]u8 = null,
    /// The label the call's last streamed row named, which its next one keeps.
    previous_label: ?[]u8 = null,
    mcp_tool_available: bool = false,
    integrity: types.ToolArgumentIntegrity = .valid,
    placement: ?types.CommandPlacement = null,
    diff_stats: ?agent_tool_presentation.DiffStats = null,
    /// An outcome whose result text goes on in later updates, and the text so far.
    pending_outcome: ?[]u8 = null,
    result_text: std.ArrayList(u8) = .empty,
    /// A file change whose review rows go on in later updates.
    change: ?Change = null,

    fn deinit(self: *Card, alloc: Allocator) void {
        alloc.free(self.tool_name);
        inline for (.{ "local_arguments_json", "local_display_target", "invoked_tool", "resolved_display_target", "previous_label", "pending_outcome" }) |field| {
            if (@field(self, field)) |value| alloc.free(value);
        }
        self.result_text.deinit(alloc);
        self.dropChange(alloc);
    }

    fn dropChange(self: *Card, alloc: Allocator) void {
        if (self.change) |*change| {
            change.review.deinit(alloc);
            change.arena.deinit();
        }
        self.change = null;
    }
};

/// A file change's first part's facts and every part's review rows so far, with their strings
/// in `arena`. Each part's rows are kept as lines when the part comes, not as its JSON.
const Change = struct {
    arena: std.heap.ArenaAllocator,
    view: ?FileChangeView = null,
    omitted: usize = 0,
    review: std.ArrayList(diff.ReviewLine) = .empty,
};

fn replaceOwned(alloc: Allocator, slot: *?[]u8, value: ?[]const u8) !void {
    const owned = if (value) |text| try alloc.dupe(u8, text) else null;
    if (slot.*) |old| alloc.free(old);
    slot.* = owned;
}

pub const Reader = struct {
    /// Each call's card, by its `toolCallId`.
    cards: std.StringHashMapUnmanaged(Card) = .empty,
    /// How many messages that stood for a drawing event the reader could not read.
    dropped: usize = 0,

    pub fn deinit(self: *Reader, alloc: Allocator) void {
        self.turnEnds(alloc);
        self.cards.deinit(alloc);
    }

    /// One message of the turn, as `method` and its JSON `params`, with the
    /// note of the hook that sends it, or null when no hook set one: a
    /// message no hook stands for draws nothing.
    pub fn message(self: *Reader, alloc: Allocator, draw: Draw, note: ?Note, method: []const u8, params: []const u8) void {
        const value = note orelse return;
        if (!std.mem.eql(u8, method, "session/update")) return;
        self.read(alloc, draw, value, params) catch |err| {
            self.dropped += 1;
            debug_trace.logf("tui_cards", "event=card_message_dropped call_id={s} hook={s} bytes={d} err={s}", .{ value.id.call_id, @tagName(value.kind), params.len, @errorName(err) });
        };
    }

    /// The turn ended: every card's state goes.
    pub fn turnEnds(self: *Reader, alloc: Allocator) void {
        var iterator = self.cards.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.deinit(alloc);
            alloc.free(entry.key_ptr.*);
        }
        self.cards.clearRetainingCapacity();
    }

    /// How many calls the reader keeps state for.
    pub fn openCards(self: *const Reader) usize {
        return self.cards.count();
    }

    fn read(self: *Reader, alloc: Allocator, draw: Draw, note: Note, params: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const root = objectOf(try std.json.parseFromSliceLeaky(Value, arena, params, .{})) orelse return error.InvalidMessage;
        const update = objectOf(root.get("update")) orelse return error.InvalidMessage;
        const kind = stringOf(update.get("sessionUpdate")) orelse return error.InvalidMessage;
        const call_id = stringOf(update.get("toolCallId")) orelse return error.InvalidMessage;
        const meta = if (objectOf(update.get("_meta"))) |value| objectOf(value.get("sh.fx/toolCall")) else null;
        const is_card = std.mem.eql(u8, kind, "tool_call");
        switch (note.kind) {
            .provisional => if (meta) |facts| {
                if (is_card) return self.provisionalCard(alloc, arena, draw, note, call_id, update, facts);
                if (facts.get("outcome") == null) return self.provisionalFacts(alloc, arena, draw, note, call_id, facts);
            },
            .started => if (is_card and !(if (meta) |facts| boolOf(facts.get("provisional")) else false)) return self.startedCard(alloc, arena, draw, note, call_id, update, meta),
            .terminal => if (meta) |facts| {
                if (facts.get("outcome")) |value| return self.outcome(alloc, arena, draw, note, call_id, objectOf(value) orelse return error.InvalidMessage, facts);
                if (facts.get("resultTextPart")) |part| return self.outcomePart(alloc, arena, draw, note, call_id, stringOf(part) orelse return error.InvalidMessage, facts);
            },
            .diff => if (meta) |facts| {
                if (facts.get("diff")) |value| return self.fileChange(alloc, draw, note, call_id, value, facts);
                if (facts.get("reviewRows")) |rows| return self.fileChange(alloc, draw, note, call_id, rows, facts);
            },
            .output => if (meta) |facts| if (objectOf(facts.get("output"))) |output| if (stringOf(output.get("stream"))) |stream_name| {
                const stream = std.meta.stringToEnum(command_output_content.Stream, stream_name) orelse return error.InvalidMessage;
                const bytes = if (stringOf(output.get("rawBase64"))) |encoded| try decodeBase64(arena, encoded) else try contentText(update);
                return draw.command_output(draw.ctx, note.id, stream, bytes);
            },
            .output_complete => if (meta) |facts| if (objectOf(facts.get("output"))) |output| if (boolOf(output.get("complete"))) {
                return draw.command_output_complete(draw.ctx, note.id);
            },
            .preview => if (meta) |facts| if (objectOf(facts.get("preview"))) |preview| {
                return self.subagentPreview(arena, draw, note, call_id, preview);
            },
            // The MCP tool's progress is the update's text, as the tool sent it.
            .mcp_progress => if (meta == null) return draw.mcp_progress(draw.ctx, note.id, try contentText(update)),
            // A web call's progress is drawn from its facts; the text update beside them is for other clients.
            .web_progress => if (meta) |facts| if (objectOf(facts.get("progress"))) |progress| return webProgress(draw, note, progress),
        }
    }

    fn cardFor(self: *Reader, alloc: Allocator, call_id: []const u8, tool_name: []const u8, activity: types.ToolActivityKind) !*Card {
        const entry = try self.cards.getOrPut(alloc, call_id);
        if (!entry.found_existing) {
            entry.key_ptr.* = alloc.dupe(u8, call_id) catch |err| {
                self.cards.removeByPtr(entry.key_ptr);
                return err;
            };
            const name = alloc.dupe(u8, tool_name) catch |err| {
                alloc.free(entry.key_ptr.*);
                self.cards.removeByPtr(entry.key_ptr);
                return err;
            };
            entry.value_ptr.* = .{ .tool_name = name, .activity = activity };
            return entry.value_ptr;
        }
        const card = entry.value_ptr;
        if (!std.mem.eql(u8, card.tool_name, tool_name)) {
            const name = try alloc.dupe(u8, tool_name);
            alloc.free(card.tool_name);
            card.tool_name = name;
        }
        card.activity = activity;
        return card;
    }

    fn dropCard(self: *Reader, alloc: Allocator, call_id: []const u8) void {
        const entry = self.cards.fetchRemove(call_id) orelse return;
        var card = entry.value;
        card.deinit(alloc);
        alloc.free(entry.key);
    }

    /// A streamed card: the row core words for it from the tool the model
    /// invoked, the provider's label, the arguments so far and the label
    /// its last row named. A card of a streamed event that is not provisional
    /// is a provider's search, which has no start of its own
    /// (`turn_messages.announceProviderSearch`): its card names it as a web
    /// search, and its rows are worded from a provider's search tool.
    fn provisionalCard(self: *Reader, alloc: Allocator, arena: Allocator, draw: Draw, note: Note, call_id: []const u8, update: ObjectMap, facts: ObjectMap) !void {
        const name = if (boolOf(facts.get("provisional"))) stringOf(update.get("name")) orelse return error.InvalidMessage else provider_search_tool;
        const activity = try activityOf(facts) orelse return error.InvalidMessage;
        const card = try self.cardFor(alloc, call_id, name, activity);
        return self.streamedRow(alloc, arena, draw, note, card, name, facts);
    }

    /// New facts of a streamed card, such as the target its arguments now name.
    fn provisionalFacts(self: *Reader, alloc: Allocator, arena: Allocator, draw: Draw, note: Note, call_id: []const u8, facts: ObjectMap) !void {
        const card = self.cards.getPtr(call_id) orelse return error.UnknownCard;
        if (try activityOf(facts)) |activity| card.activity = activity;
        return self.streamedRow(alloc, arena, draw, note, card, card.tool_name, facts);
    }

    fn streamedRow(_: *Reader, alloc: Allocator, arena: Allocator, draw: Draw, note: Note, card: *Card, name: []const u8, facts: ObjectMap) !void {
        const invoked = stringOf(facts.get("invokedTool"));
        const metadata = switch (agent_tool_presentation.ProvisionalToolStatuses.preflight(draw.registry, invoked orelse name) orelse return error.UnknownTool) {
            .eligible => |value| value,
            .ineligible => return error.UnknownTool,
        };
        var buf: [512]u8 = undefined;
        const row = try agent_tool_presentation.provisionalRow(arena, draw.registry, .{
            .tool_name = invoked orelse name,
            .activity_kind = metadata.activity_kind,
            .action_label = metadata.action_label,
            .label_value = note.local_label_value,
            .arguments_json = note.local_arguments_json,
            .previous_label = card.previous_label,
        }, &buf);
        try draw.lifecycle(draw.ctx, .{ .provisional = .{
            .id = note.id,
            .presentation_group_id = try groupOf(facts),
            .tool_name = name,
            .activity_kind = card.activity,
            .arguments_json = try agent_tool_presentation.wholeArguments(arena, note.local_arguments_json),
            .mcp_tool = mcpOf(facts),
            .target = stringOf(facts.get("target")),
            .local_target = note.local_target,
            .local_arguments_json = note.local_arguments_json,
            .invoked_tool = invoked,
            .label_value = stringOf(facts.get("providerLabel")),
            .local_label_value = note.local_label_value,
        } });
        if (row.text) |text| try draw.lifecycle(draw.ctx, .{ .progress = .{ .id = note.id, .text = text, .words = row.words } });
        try replaceOwned(alloc, &card.previous_label, note.local_target);
        // A streamed call that runs without a start of its own, such as a web fetch, ends with
        // the row core words from the call the model made (`finishExecutedToolStatus`).
        if (invoked) |tool| try replaceOwned(alloc, &card.invoked_tool, tool);
        if (try agent_tool_presentation.wholeArguments(arena, note.local_arguments_json)) |whole| try replaceOwned(alloc, &card.local_arguments_json, whole);
    }

    /// A call that starts: its card, and the start row core words for it,
    /// unless its arguments were not valid.
    fn startedCard(self: *Reader, alloc: Allocator, arena: Allocator, draw: Draw, note: Note, call_id: []const u8, update: ObjectMap, meta: ?ObjectMap) !void {
        const name = stringOf(update.get("name")) orelse return error.InvalidMessage;
        const facts: ObjectMap = meta orelse .empty;
        const activity = try activityOf(facts) orelse return error.InvalidMessage;
        const card = try self.cardFor(alloc, call_id, name, activity);
        card.started = true;
        card.mcp_tool_available = boolOf(facts.get("mcpToolAvailable"));
        card.integrity = try integrityOf(facts);
        card.placement = if (stringOf(facts.get("placement"))) |placement| std.meta.stringToEnum(types.CommandPlacement, placement) orelse return error.InvalidMessage else null;
        try replaceOwned(alloc, &card.local_arguments_json, note.local_arguments_json);
        try replaceOwned(alloc, &card.local_display_target, note.local_display_target);
        try replaceOwned(alloc, &card.resolved_display_target, try systemTextOf(arena, facts, "path"));
        const arguments = if (note.local_arguments_json) |value| try text_utils.maskSecrets(arena, value) else try rawInputOf(arena, update);
        try draw.lifecycle(draw.ctx, .{ .authoritative_started = .{
            .id = note.id,
            .presentation_group_id = try groupOf(facts),
            .reconciles_provisional_call_id = stringOf(facts.get("replaces")),
            .tool_name = name,
            .activity_kind = activity,
            .arguments_json = arguments,
            .resolved_display_target = stringOf(facts.get("path")),
            .mcp_tool = mcpOf(facts),
            .command_placement = card.placement,
            .target = stringOf(facts.get("target")),
            .local_arguments_json = note.local_arguments_json,
            .mcp_tool_available = card.mcp_tool_available,
            .display_target = stringOf(facts.get("displayTarget")),
            .local_display_target = note.local_display_target,
            .argument_integrity = card.integrity,
        } });
        // Core words the start row from the call fx resolved: its target's resolution and its placement.
        const call: types.ToolCall = .{
            .id = note.id.call_id,
            .name = name,
            .arguments_json = note.local_arguments_json orelse arguments,
            .argument_integrity = card.integrity,
            .resolved_display_target = card.resolved_display_target,
            .command_placement = card.placement,
        };
        if (try agent_tool_presentation.startRow(draw.words, arena, call, note.local_display_target, card.mcp_tool_available)) |text| {
            try draw.lifecycle(draw.ctx, .{ .progress = .{ .id = note.id, .text = text } });
        }
    }

    /// A finished subagent call's preview: the row core words for it before
    /// it settles the call's end. A failed result's label comes from its error
    /// code, which the preview carries as the result would.
    fn subagentPreview(self: *Reader, arena: Allocator, draw: Draw, note: Note, call_id: []const u8, preview: ObjectMap) !void {
        const card = self.cards.getPtr(call_id) orelse return error.UnknownCard;
        const kind = std.meta.stringToEnum(types.ToolOutcomeKind, stringOf(preview.get("kind")) orelse return error.InvalidMessage) orelse return error.InvalidMessage;
        const subagent = if (objectOf(preview.get("subagent"))) |value| try subagentOf(arena, value) else null;
        var result: std.Io.Writer.Allocating = .init(arena);
        if (stringOf(preview.get("errorCode"))) |code| try std.json.Stringify.value(.{ .ok = false, .error_code = code }, .{}, &result.writer);
        const row = try agent_tool_presentation.subagentPreviewRow(draw.words, arena, .{
            .call = .{ .id = note.id.call_id, .name = card.tool_name, .arguments_json = card.local_arguments_json orelse "{}", .argument_integrity = card.integrity },
            .activity_kind = card.activity,
            .kind = kind,
            .facts = .{ .subagent = subagent, .mcp_tool_available = card.mcp_tool_available },
            .result_text = result.written(),
        });
        try draw.lifecycle(draw.ctx, .{ .progress = .{ .id = note.id, .text = row } });
    }

    /// One part of an edit's file change: the first part's `diff`, or a later
    /// part's `reviewRows`. With its last part, the change is drawn as the
    /// edit's diff block, and its counts are kept for the edit's row.
    fn fileChange(self: *Reader, alloc: Allocator, draw: Draw, note: Note, call_id: []const u8, part: Value, facts: ObjectMap) !void {
        const card = self.cards.getPtr(call_id) orelse return error.UnknownCard;
        errdefer card.dropChange(alloc);
        if (card.change == null) card.change = .{ .arena = .init(alloc) };
        const change = &card.change.?;
        const kept = change.arena.allocator();
        if (change.view == null) {
            const first = objectOf(part) orelse return error.InvalidMessage;
            change.view = try changeView(kept, first);
            change.omitted = std.math.cast(usize, intOf(first.get("reviewOmittedRows")) orelse 0) orelse return error.InvalidMessage;
            try appendReview(alloc, kept, &change.review, first.get("review") orelse return error.InvalidMessage);
        } else try appendReview(alloc, kept, &change.review, part);
        if (boolOf(facts.get("reviewContinues"))) return;
        defer card.dropChange(alloc);
        var view = change.view.?;
        // The host's review notices, which a file change sends only as counts
        // (`diff.captureReviewLines`): no line added or removed, and rows left out at its limit.
        if (view.additions == 0 and view.deletions == 0 and change.review.items.len == 0) try change.review.append(alloc, .{ .op = .notice, .text = "No content changes" });
        if (change.omitted > 0) try change.review.append(alloc, .{ .op = .notice, .text = try kept.print("{d} more rows not saved ⋯", .{change.omitted}) });
        card.diff_stats = .{ .additions = view.additions, .deletions = view.deletions };
        view.review = change.review.items;
        try draw.diff_block(draw.ctx, note.id, view);
    }

    /// The first part of a call's outcome; when its result text goes on, the
    /// call ends with its last part.
    fn outcome(self: *Reader, alloc: Allocator, arena: Allocator, draw: Draw, note: Note, call_id: []const u8, value: ObjectMap, facts: ObjectMap) !void {
        const card = self.cards.getPtr(call_id) orelse return error.UnknownCard;
        if (boolOf(facts.get("resultTextContinues"))) {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try std.json.Stringify.value(Value{ .object = facts }, .{}, &out.writer);
            card.result_text.clearRetainingCapacity();
            try card.result_text.appendSlice(alloc, stringOf(value.get("resultText")) orelse "");
            try replaceOwned(alloc, &card.pending_outcome, out.written());
            return;
        }
        try self.end(arena, draw, note, card, value, facts, stringOf(value.get("resultText")));
        self.dropCard(alloc, call_id);
    }

    fn outcomePart(self: *Reader, alloc: Allocator, arena: Allocator, draw: Draw, note: Note, call_id: []const u8, part: []const u8, facts: ObjectMap) !void {
        const card = self.cards.getPtr(call_id) orelse return error.UnknownCard;
        const pending = card.pending_outcome orelse return error.NoOutcome;
        try card.result_text.appendSlice(alloc, part);
        if (boolOf(facts.get("resultTextContinues"))) return;
        const first = objectOf(try std.json.parseFromSliceLeaky(Value, arena, pending, .{})) orelse return error.InvalidMessage;
        const value = objectOf(first.get("outcome")) orelse return error.InvalidMessage;
        try self.end(arena, draw, note, card, value, first, try arena.dupe(u8, card.result_text.items));
        self.dropCard(alloc, call_id);
    }

    /// A call's end: the row core words from its kind and facts, and what
    /// Ctrl+O and the compact rows read. A streamed call that never started
    /// ends with its own row when it ended before it ran (`streamedEndRow`), and
    /// else, as one that ran without a start of its own, such as a web fetch,
    /// with the row core words from the call the model made.
    fn end(_: *Reader, arena: Allocator, draw: Draw, note: Note, card: *Card, value: ObjectMap, facts: ObjectMap, result_text: ?[]const u8) !void {
        const kind = std.meta.stringToEnum(types.ToolOutcomeKind, stringOf(value.get("kind")) orelse return error.InvalidMessage) orelse return error.InvalidMessage;
        const outcome_facts = try factsOf(arena, value);
        const ended: agent_tool_presentation.EndedCall = .{
            .call = .{
                .id = note.id.call_id,
                .name = if (card.started) card.tool_name else card.invoked_tool orelse card.tool_name,
                .arguments_json = card.local_arguments_json orelse "{}",
                .argument_integrity = card.integrity,
                .resolved_display_target = card.resolved_display_target,
                .command_placement = card.placement,
            },
            .display_target = card.local_display_target,
            .activity_kind = card.activity,
            .kind = kind,
            .facts = outcome_facts,
            .noop_text = result_text orelse "",
            .result_text = result_text orelse "",
            .diff_stats = card.diff_stats,
        };
        const streamed_row = if (card.started) null else try agent_tool_presentation.streamedEndRow(arena, draw.registry, card.tool_name, card.previous_label, kind, outcome_facts.reason);
        const row = streamed_row orelse try agent_tool_presentation.outcomeRow(draw.words, arena, ended);
        var memory: types.ToolResultMemory = .{
            .notice = stringOf(value.get("notice")),
            .output_handle = stringOf(value.get("resultFile")),
            .command_placement = card.placement,
            .subagent_started = if (objectOf(value.get("subagent"))) |subagent| boolOf(subagent.get("started")) else false,
        };
        if (stringOf(value.get("outputFile"))) |handle| {
            memory.command_output_replay = .{ .available = .{ .handle = handle, .framed_bytes = std.math.cast(usize, intOf(value.get("outputFramedBytes")) orelse 0) orelse return error.InvalidMessage } };
        } else if (boolOf(value.get("outputUnavailable"))) memory.command_output_replay = .unavailable;
        if (card.activity == .command) memory.command_process_presentation = processOf(outcome_facts);
        if (objectOf(value.get("openedRecord"))) |record| memory.opened_record = .{
            .kind = std.meta.stringToEnum(types.OpenedRecord.Kind, stringOf(record.get("kind")) orelse return error.InvalidMessage) orelse return error.InvalidMessage,
            .target = note.opened_target orelse stringOf(record.get("target")) orelse return error.InvalidMessage,
        };
        try draw.lifecycle(draw.ctx, .{ .terminal = .{
            .id = note.id,
            .outcome = .{ .kind = kind, .summary = row },
            .result = result_text,
            .result_memory = memory,
            .command_artifact_handle = stringOf(value.get("artifactFile")),
            .check_found_command_ended = boolOf(value.get("commandEnded")),
            .resolved_path = try systemTextOf(arena, facts, "path"),
            .facts = outcome_facts,
        } });
    }
};

/// A path as fx resolved it: the bytes of `<name>Base64` when the message has them, because
/// the bytes are not UTF-8, else the text of `name` (R-S14c2-draw X180).
/// A file change's facts from its first part, its rows aside, with its strings copied to `kept`.
fn changeView(kept: Allocator, first: ObjectMap) !FileChangeView {
    var preview: std.ArrayList(diff.PreviewLine) = .empty;
    for (try arrayOf(first.get("preview") orelse return error.InvalidMessage)) |row| {
        const fields = objectOf(row) orelse return error.InvalidMessage;
        try preview.append(kept, .{
            .op = try rowOp(fields),
            .old_line = try lineOf(fields.get("oldLine")),
            .new_line = try lineOf(fields.get("newLine")),
            .text = try kept.dupe(u8, stringOf(fields.get("text")) orelse return error.InvalidMessage),
        });
    }
    const display_path = try systemTextOf(kept, first, "displayPath");
    return .{
        .path = try kept.dupe(u8, try systemTextOf(kept, first, "path") orelse return error.InvalidMessage),
        .display_path = if (display_path) |value| try kept.dupe(u8, value) else null,
        .created = boolOf(first.get("created")),
        .additions = std.math.cast(usize, intOf(first.get("additions")) orelse return error.InvalidMessage) orelse return error.InvalidMessage,
        .deletions = std.math.cast(usize, intOf(first.get("deletions")) orelse return error.InvalidMessage) orelse return error.InvalidMessage,
        .truncated = boolOf(first.get("truncated")),
        .preview = preview.items,
        .review = &.{},
    };
}

/// Adds a part's review rows to `review`, with their text copied to `kept`.
fn appendReview(alloc: Allocator, kept: Allocator, review: *std.ArrayList(diff.ReviewLine), rows: Value) !void {
    const items = try arrayOf(rows);
    try review.ensureUnusedCapacity(alloc, items.len);
    for (items) |row| {
        const fields = objectOf(row) orelse return error.InvalidMessage;
        review.appendAssumeCapacity(.{
            .op = try rowOp(fields),
            .old_line = try lineOf(fields.get("oldLine")),
            .new_line = try lineOf(fields.get("newLine")),
            .text = try kept.dupe(u8, stringOf(fields.get("text")) orelse return error.InvalidMessage),
            .elision_count = std.math.cast(usize, intOf(fields.get("count")) orelse 0) orelse return error.InvalidMessage,
        });
    }
}

fn systemTextOf(arena: Allocator, object: ObjectMap, comptime name: []const u8) !?[]const u8 {
    const encoded = stringOf(object.get(name ++ "Base64")) orelse return stringOf(object.get(name));
    const decoder = std.base64.standard.Decoder;
    const bytes = try arena.alloc(u8, decoder.calcSizeForSlice(encoded) catch return error.InvalidMessage);
    decoder.decode(bytes, encoded) catch return error.InvalidMessage;
    return bytes;
}

/// A web fetch's or search's progress, from its facts.
fn webProgress(draw: Draw, note: Note, progress: ObjectMap) !void {
    const phase = stringOf(progress.get("phase")) orelse return error.InvalidMessage;
    if (std.mem.eql(u8, phase, "fetching")) return draw.web_fetch_progress(draw.ctx, note.id, .{ .fetching = stringOf(progress.get("url")) orelse return error.InvalidMessage });
    if (std.mem.eql(u8, phase, "converting")) return draw.web_fetch_progress(draw.ctx, note.id, .{ .converting = stringOf(progress.get("url")) orelse return error.InvalidMessage });
    const query = stringOf(progress.get("query")) orelse return error.InvalidMessage;
    if (std.mem.eql(u8, phase, "searching")) return draw.web_search_progress(draw.ctx, note.id, .{ .query_started = query });
    if (std.mem.eql(u8, phase, "resultsReceived")) return draw.web_search_progress(draw.ctx, note.id, .{ .results_received = .{
        .query = query,
        .result_count = std.math.cast(usize, intOf(progress.get("results")) orelse return error.InvalidMessage) orelse return error.InvalidMessage,
    } });
    return error.UnknownPhase;
}

/// The command's process result a command's outcome says, as core keeps it
/// for the compact rows: its exit code, its signal, or how it ended without one.
fn processOf(facts: types.ToolOutcomeFacts) ?types.CommandProcessPresentation {
    if (facts.exit_code) |code| return .{ .exit_code = code };
    if (facts.signal) |signal| return .{ .signal = signal };
    const reason = facts.reason orelse return null;
    return switch (reason) {
        .timed_out => .timed_out,
        .output_capture_failed => .output_capture_failed,
        else => null,
    };
}

/// The facts of an outcome, as core put them on the call's end.
fn factsOf(arena: Allocator, value: ObjectMap) !types.ToolOutcomeFacts {
    var facts: types.ToolOutcomeFacts = .{
        .exit_code = intOf(value.get("exitCode")),
        .signal = if (intOf(value.get("signal"))) |signal| std.math.cast(u32, signal) orelse return error.InvalidMessage else null,
        .message = stringOf(value.get("message")),
        .invalid_fields = if (intOf(value.get("invalidFields"))) |count| std.math.cast(usize, count) orelse return error.InvalidMessage else null,
        .mcp_tool_available = boolOf(value.get("mcpToolAvailable")),
    };
    if (stringOf(value.get("reason"))) |name| {
        if (try enumOfCamel(arena, types.ToolOutcomeReason, name)) |reason| {
            facts.reason = reason;
        } else if (try enumOfCamel(arena, types.TerminalFailurePresentation, name)) |failure| {
            facts.terminal_failure = failure;
        } else return error.UnknownReason;
    }
    if (stringOf(value.get("cause"))) |name| facts.not_executed_cause = try enumOfCamel(arena, types.NotExecutedCause, name) orelse return error.UnknownReason;
    if (objectOf(value.get("fetch"))) |fetch| {
        var completion: types.WebFetchCompletion = .{
            .bytes = std.math.cast(u64, intOf(fetch.get("bytes")) orelse 0) orelse return error.InvalidMessage,
            .status = std.math.cast(u16, intOf(fetch.get("httpStatus")) orelse 0) orelse return error.InvalidMessage,
            .duration_ms = std.math.cast(u64, intOf(fetch.get("durationMs")) orelse 0) orelse return error.InvalidMessage,
            .cache_hit = boolOf(fetch.get("cacheHit")),
            .artifact_state = if (stringOf(fetch.get("artifact"))) |artifact| std.meta.stringToEnum(types.WebFetchArtifactState, artifact) orelse return error.InvalidMessage else .none,
        };
        completion.setUrl(stringOf(fetch.get("url")) orelse "");
        facts.web_fetch = completion;
    }
    if (objectOf(value.get("search"))) |search| facts.web_search = .{
        .searches = std.math.cast(u32, intOf(search.get("searches")) orelse 0) orelse return error.InvalidMessage,
        .duration_ms = std.math.cast(u64, intOf(search.get("durationMs")) orelse 0) orelse return error.InvalidMessage,
    };
    if (objectOf(value.get("subagent"))) |subagent| facts.subagent = try subagentOf(arena, subagent);
    return facts;
}

/// What a subagent call's outcome says, as the facts core words its row from.
fn subagentOf(arena: Allocator, value: ObjectMap) !?types.SubagentOutcomeFacts {
    var facts: types.SubagentOutcomeFacts = .{
        .ok = if (value.get("ok")) |ok| switch (ok) {
            .bool => |flag| flag,
            else => return error.InvalidMessage,
        } else null,
        .pending = boolOf(value.get("pending")),
    };
    if (value.get("roster")) |roster| {
        const items = switch (roster) {
            .array => |array| array.items,
            else => return error.InvalidMessage,
        };
        const names = try arena.alloc([]const u8, items.len);
        for (items, names) |item, *name| name.* = stringOf(item) orelse return error.InvalidMessage;
        facts.roster = names;
    }
    if (stringOf(value.get("delivery"))) |name| facts.delivery = try enumOfCamel(arena, types.SteeringDelivery, name) orelse return error.InvalidMessage;
    if (objectOf(value.get("status"))) |status| facts.status = .{
        .session_title = stringOf(status.get("title")),
        .model = stringOf(status.get("model")) orelse return error.InvalidMessage,
        .effort = types.ReasoningEffort.parse(stringOf(status.get("effort")) orelse return error.InvalidMessage) orelse return error.InvalidMessage,
        .input_tokens = std.math.cast(u64, intOf(status.get("inputTokens")) orelse return error.InvalidMessage) orelse return error.InvalidMessage,
        .context_window = if (intOf(status.get("contextWindow"))) |window| std.math.cast(u32, window) orelse return error.InvalidMessage else null,
    };
    // A result that says only that the call started its subagent has no facts of its own.
    if (facts.ok == null and facts.roster == null and facts.delivery == null and !facts.pending and facts.status == null) return null;
    return facts;
}

/// The value of `E` whose name in camelCase is `name`, or null.
fn enumOfCamel(arena: Allocator, comptime E: type, name: []const u8) !?E {
    for (std.enums.values(E)) |value| {
        if (std.mem.eql(u8, try camelName(arena, @tagName(value)), name)) return value;
    }
    return null;
}

fn camelName(arena: Allocator, snake: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper = false;
    for (snake) |byte| {
        if (byte == '_') {
            upper = true;
            continue;
        }
        try out.append(arena, if (upper) std.ascii.toUpper(byte) else byte);
        upper = false;
    }
    return out.items;
}

fn activityOf(facts: ObjectMap) !?types.ToolActivityKind {
    const name = stringOf(facts.get("activity")) orelse return null;
    return std.meta.stringToEnum(types.ToolActivityKind, name) orelse error.InvalidMessage;
}

fn integrityOf(facts: ObjectMap) !types.ToolArgumentIntegrity {
    const name = stringOf(facts.get("argumentIntegrity")) orelse return .valid;
    if (std.mem.eql(u8, name, "nonObjectJson")) return .non_object_json;
    // Any other value says the arguments were not valid.
    return .malformed_json;
}

/// The group a card is in, from its `"{turn}-{anchor}"` name.
fn groupOf(facts: ObjectMap) !?types.ToolPresentationGroupId {
    const name = stringOf(facts.get("group")) orelse return null;
    const dash = std.mem.findScalar(u8, name, '-') orelse return error.InvalidMessage;
    return .{
        .turn_id = std.fmt.parseInt(u64, name[0..dash], 10) catch return error.InvalidMessage,
        .anchor_step_id = std.fmt.parseInt(u64, name[dash + 1 ..], 10) catch return error.InvalidMessage,
    };
}

fn mcpOf(facts: ObjectMap) ?types.McpToolName {
    const mcp = objectOf(facts.get("mcp")) orelse return null;
    return .{ .server = stringOf(mcp.get("server")) orelse return null, .tool = stringOf(mcp.get("tool")) orelse return null };
}

/// A follower's arguments: the card's `rawInput`, as the message encodes it.
fn rawInputOf(arena: Allocator, update: ObjectMap) ![]const u8 {
    const raw = update.get("rawInput") orelse return "{}";
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(raw, .{}, &out.writer);
    return out.written();
}

/// The text of an update's first content block.
fn contentText(update: ObjectMap) ![]const u8 {
    const content = switch (update.get("content") orelse return error.InvalidMessage) {
        .array => |array| array.items,
        else => return error.InvalidMessage,
    };
    if (content.len == 0) return error.InvalidMessage;
    const block = objectOf(content[0]) orelse return error.InvalidMessage;
    const inner = objectOf(block.get("content")) orelse return error.InvalidMessage;
    return stringOf(inner.get("text")) orelse error.InvalidMessage;
}

fn decodeBase64(arena: Allocator, encoded: []const u8) ![]const u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try arena.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(out, encoded);
    return out;
}

fn arrayOf(value: ?Value) ![]const Value {
    return switch (value orelse return error.InvalidMessage) {
        .array => |array| array.items,
        else => error.InvalidMessage,
    };
}

fn rowOp(fields: ObjectMap) !diff.PreviewOp {
    const name = stringOf(fields.get("op")) orelse return error.InvalidMessage;
    if (std.mem.eql(u8, name, "context")) return .context;
    if (std.mem.eql(u8, name, "add")) return .addition;
    if (std.mem.eql(u8, name, "remove")) return .deletion;
    if (std.mem.eql(u8, name, "elision")) return .elision;
    return error.InvalidMessage;
}

fn lineOf(value: ?Value) !?u32 {
    const number = intOf(value) orelse return null;
    return std.math.cast(u32, number) orelse error.InvalidMessage;
}

fn objectOf(value: ?Value) ?ObjectMap {
    return switch (value orelse return null) {
        .object => |object| object,
        else => null,
    };
}

fn stringOf(value: ?Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn boolOf(value: ?Value) bool {
    return switch (value orelse return false) {
        .bool => |flag| flag,
        else => false,
    };
}

fn intOf(value: ?Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |number| number,
        else => null,
    };
}

// Tests. Each message is the bytes the TUI's turn sends for one hook, and
// each event is written as one line, so a test reads what the TUI draws.

const test_builtin_tools = if (@import("builtin").is_test) @import("../../builtins/tools.zig") else struct {};
const test_tools = if (@import("builtin").is_test) [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.shell,
    test_builtin_tools.toolbox,
} else [_]tool_dispatch.Tool{};

const Recorder = struct {
    arena: Allocator,
    lines: std.ArrayList([]const u8) = .empty,
    created: ?bool = null,

    fn draw(self: *Recorder) Draw {
        return .{
            .ctx = self,
            .lifecycle = lifecycle,
            .command_output = commandOutput,
            .command_output_complete = outputComplete,
            .mcp_progress = mcpProgress,
            .web_fetch_progress = webFetchProgress,
            .web_search_progress = webSearchProgress,
            .diff_block = diffBlock,
            .words = .{ .ctx = self, .describe_active = describeActive, .describe_completed = describeCompleted, .describe_denied = describeDenied },
            .registry = .{ .tools = test_tools[0..] },
        };
    }

    fn of(ctx: *anyopaque) *Recorder {
        return @ptrCast(@alignCast(ctx));
    }

    fn add(self: *Recorder, comptime format: []const u8, args: anytype) !void {
        try self.lines.append(self.arena, try self.arena.print(format, args));
    }

    fn lifecycle(ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void {
        const self = of(ctx);
        switch (event) {
            .provisional => |value| try self.add("provisional {d}/{s} {s} {s} group={?d} target={?s} local_target={?s} args={?s} local_args={?s}", .{ value.id.turn_id, value.id.call_id, value.tool_name orelse "", @tagName(value.activity_kind), if (value.presentation_group_id) |group| group.anchor_step_id else null, value.target, value.local_target, value.arguments_json, value.local_arguments_json }),
            .authoritative_started => |value| try self.add("started {d}/{s} {s} {s} replaces={?s} args={?s} target={?s} display={?s} local_display={?s} integrity={s}", .{ value.id.turn_id, value.id.call_id, value.tool_name, @tagName(value.activity_kind), value.reconciles_provisional_call_id, value.arguments_json, value.target, value.display_target, value.local_display_target, @tagName(value.argument_integrity) }),
            .progress => |value| try self.add("progress {s} {s}", .{ value.id.call_id, value.text }),
            .terminal => |value| try self.add("terminal {s} {s} row={s} result={?s} notice={?s} path={?s}", .{ value.id.call_id, @tagName(value.outcome.kind), value.outcome.summary, value.result, if (value.result_memory) |memory| memory.notice else null, value.resolved_path }),
            .turn_finished => try self.add("turn_finished", .{}),
        }
    }

    fn commandOutput(ctx: *anyopaque, id: types.ToolLifecycleId, stream: command_output_content.Stream, bytes: []const u8) anyerror!void {
        try of(ctx).add("output {s} {s} {x}", .{ id.call_id, @tagName(stream), bytes });
    }

    fn outputComplete(ctx: *anyopaque, id: types.ToolLifecycleId) anyerror!void {
        try of(ctx).add("output_complete {s}", .{id.call_id});
    }

    fn diffBlock(ctx: *anyopaque, id: types.ToolLifecycleId, change: FileChangeView) anyerror!void {
        const self = of(ctx);
        self.created = change.created;
        try self.add("diff {s} {s} shown={?s} +{d}/-{d} preview={d} review={d}", .{ id.call_id, change.path, change.display_path, change.additions, change.deletions, change.preview.len, change.review.len });
        for (change.review) |line| try self.add("  {s} {?d} {?d} {s} {d}", .{ @tagName(line.op), line.old_line, line.new_line, line.text, line.elision_count });
    }

    fn mcpProgress(ctx: *anyopaque, id: types.ToolLifecycleId, text: []const u8) anyerror!void {
        try of(ctx).add("mcp_progress {s} {s}", .{ id.call_id, text });
    }

    fn webFetchProgress(ctx: *anyopaque, id: types.ToolLifecycleId, progress: types.WebFetchProgress) anyerror!void {
        switch (progress) {
            .fetching => |url| try of(ctx).add("fetch_progress {s} fetching {s}", .{ id.call_id, url }),
            .converting => |url| try of(ctx).add("fetch_progress {s} converting {s}", .{ id.call_id, url }),
        }
    }

    fn webSearchProgress(ctx: *anyopaque, id: types.ToolLifecycleId, progress: types.WebSearchProgress) anyerror!void {
        switch (progress) {
            .query_started => |query| try of(ctx).add("search_progress {s} searching {s}", .{ id.call_id, query }),
            .results_received => |received| try of(ctx).add("search_progress {s} results {s} {d}", .{ id.call_id, received.query, received.result_count }),
        }
    }

    fn describeActive(_: *anyopaque, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, _: bool) anyerror![]const u8 {
        return arena.print("Starting {s} {s} on {?s}{s}", .{ call.name, call.arguments_json, display_target, try resolved(arena, call) });
    }

    fn describeCompleted(_: *anyopaque, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, _: bool) anyerror![]const u8 {
        return arena.print("Done {s} on {?s}{s}", .{ call.name, display_target, try resolved(arena, call) });
    }

    /// The facts fx resolved for a call that core words rows from, when it has any.
    fn resolved(arena: Allocator, call: types.ToolCall) ![]const u8 {
        const placement = if (call.command_placement) |value| try arena.print(" placement={s}", .{@tagName(value)}) else "";
        const target = if (call.resolved_display_target) |value| try arena.print(" resolved={s}", .{value}) else "";
        return std.mem.concat(arena, u8, &.{ placement, target });
    }

    fn describeDenied(_: *anyopaque, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, label: []const u8, _: bool) anyerror![]const u8 {
        return arena.print("{s} {s} on {?s}", .{ label, call.name, display_target });
    }
};

const update_prefix = "{\"sessionId\":\"tui\",\"update\":";

fn updateParams(arena: Allocator, body: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ update_prefix, body, "}" });
}

test "a streamed card and its start draw the rows core draws, with the leader's own facts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "c1" };
    const args = "{\"path\":\"keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt\"}";
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .provisional, .id = id, .local_target = "keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt", .local_arguments_json = args }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"c1","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"provisional":true,"activity":"read","group":"7-1","target":"keys/[redacted].txt"}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = args, .local_display_target = null }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"c1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"keys/[redacted].txt"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","group":"7-1","replaces":"c1","target":"keys/[redacted].txt"}}}
    ));
    var buf: [512]u8 = undefined;
    const metadata = agent_tool_presentation.ProvisionalToolStatuses.preflight(recorder.draw().registry, "read_file").?.eligible;
    const streamed = try agent_tool_presentation.provisionalRow(arena, recorder.draw().registry, .{
        .tool_name = "read_file",
        .activity_kind = metadata.activity_kind,
        .action_label = metadata.action_label,
        .arguments_json = args,
    }, &buf);
    try std.testing.expectEqual(@as(usize, 4), recorder.lines.items.len);
    try std.testing.expectEqualStrings("provisional 7/c1 read_file read group=1 target=keys/[redacted].txt local_target=keys/sk-abcdefghijklmnopqrstuvwxyz123456.txt args=" ++ args ++ " local_args=" ++ args, recorder.lines.items[0]);
    try std.testing.expectEqualStrings(try arena.print("progress c1 {s}", .{streamed.text.?}), recorder.lines.items[1]);
    try std.testing.expectEqualStrings(try arena.print("started 7/c1 read_file read replaces=c1 args={s} target=keys/[redacted].txt display=null local_display=null integrity=valid", .{try text_utils.maskSecrets(arena, args)}), recorder.lines.items[2]);
    try std.testing.expectEqualStrings("progress c1 Starting read_file " ++ args ++ " on null", recorder.lines.items[3]);
}

test "a card whose arguments are not valid draws no start row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = .{ .turn_id = 7, .call_id = "bad" }, .local_arguments_json = "{}" }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"bad","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","argumentIntegrity":"malformedJson"}}}
    ));
    try std.testing.expectEqual(@as(usize, 1), recorder.lines.items.len);
    try std.testing.expectEqualStrings("started 7/bad read_file read replaces=null args={} target=null display=null local_display=null integrity=malformed_json", recorder.lines.items[0]);
}

test "a card's outcome draws its end with the row core words, and its state goes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "internal_1" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = "{\"path\":\"notes.md\"}", .local_display_target = "notes.md" }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"c1","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"notes.md"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","target":"notes.md","displayTarget":"notes.md"}}}
    ));
    try std.testing.expectEqual(@as(usize, 1), reader.openCards());
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .terminal, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c1","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","notice":"one notice","resultText":"hello"},"path":"/w/notes.md"}}}
    ));
    try std.testing.expectEqual(@as(usize, 3), recorder.lines.items.len);
    try std.testing.expectEqualStrings("terminal internal_1 completed row=Done read_file on notes.md result=hello notice=one notice path=/w/notes.md", recorder.lines.items[2]);
    try std.testing.expectEqual(@as(usize, 0), reader.openCards());
}

test "a call's rows are worded from its placement and its resolved target, as core's are" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const run: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "run" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = run, .local_arguments_json = "{\"action\":\"run\",\"command\":\"make\"}" }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"run","name":"shell","title":"Running","kind":"execute","status":"pending","rawInput":{"action":"run","command":"make"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"command","placement":"remote"}}}
    ));
    const read: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "read" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = read, .local_arguments_json = "{\"path\":\"notes.md\"}", .local_display_target = "notes.md" }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"read","name":"read_file","title":"Reading","kind":"read","status":"pending","rawInput":{"path":"notes.md"},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"read","target":"notes.md","path":"saved notes"}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .terminal, .id = read }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"read","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed","resultText":"hello"}}}}
    ));
    try std.testing.expectEqual(@as(usize, 5), recorder.lines.items.len);
    try std.testing.expectEqualStrings("progress run Starting shell {\"action\":\"run\",\"command\":\"make\"} on null placement=remote", recorder.lines.items[1]);
    try std.testing.expectEqualStrings("progress read Starting read_file {\"path\":\"notes.md\"} on notes.md resolved=saved notes", recorder.lines.items[3]);
    try std.testing.expectEqualStrings("terminal read completed row=Done read_file on notes.md resolved=saved notes result=hello notice=null path=null", recorder.lines.items[4]);
}

test "a command's output updates draw its bytes and its end" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "c2" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .output, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c2","content":[{"type":"content","content":{"type":"text","text":"caf"}}],"_meta":{"sh.fx/toolCall":{"output":{"stream":"stdout"}}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .output, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c2","content":[{"type":"content","content":{"type":"text","text":"\\xc3"}}],"_meta":{"sh.fx/toolCall":{"output":{"stream":"stderr","rawBase64":"ww=="}}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .output_complete, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"c2","_meta":{"sh.fx/toolCall":{"output":{"complete":true}}}}
    ));
    try std.testing.expectEqual(@as(usize, 3), recorder.lines.items.len);
    try std.testing.expectEqualStrings("output c2 stdout 636166", recorder.lines.items[0]);
    try std.testing.expectEqualStrings("output c2 stderr c3", recorder.lines.items[1]);
    try std.testing.expectEqualStrings("output_complete c2", recorder.lines.items[2]);
}

test "every card's state goes at the turn's end, however many calls the turn made" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    for (0..200) |index| {
        const call_id = try arena.print("c{d}", .{index});
        reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .provisional, .id = .{ .turn_id = 7, .call_id = call_id }, .local_target = "notes.md", .local_arguments_json = "{\"path\":\"notes.md\"}" }, "session/update", try updateParams(arena, try arena.print(
            \\{{"sessionUpdate":"tool_call","toolCallId":"{s}","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{{"sh.fx/toolCall":{{"internal":false,"provisional":true,"activity":"read","target":"notes.md"}}}}}}
        , .{call_id})));
    }
    try std.testing.expectEqual(@as(usize, 200), reader.openCards());
    reader.turnEnds(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), reader.openCards());
}

test "a message the reader cannot read is counted and draws nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .terminal, .id = .{ .turn_id = 7, .call_id = "c1" } }, "session/update", "{\"sessionId\":\"tui\",\"update\":{");
    try std.testing.expectEqual(@as(usize, 1), reader.dropped);
    try std.testing.expectEqual(@as(usize, 0), recorder.lines.items.len);
}

test "a subagent call's preview draws the row core words before the call's end" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "ghost" };
    const args = "{\"request\":{\"action\":\"stop\",\"agent\":\"ghost1\"}}";
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = args }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"ghost","name":"subagent","title":"Stopping","kind":"other","status":"pending","rawInput":{"request":{"action":"stop","agent":"ghost1"}},"_meta":{"sh.fx/toolCall":{"internal":false,"activity":"subagent"}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .preview, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"ghost","_meta":{"sh.fx/toolCall":{"preview":{"kind":"failed","errorCode":"child_busy","subagent":{"ok":false}}}}}
    ));
    const expected = try agent_tool_presentation.subagentPreviewRow(recorder.draw().words, arena, .{
        .call = .{ .id = "ghost", .name = "subagent", .arguments_json = args },
        .activity_kind = .subagent,
        .kind = .failed,
        .facts = .{ .subagent = .{ .ok = false } },
        .result_text = "{\"ok\":false,\"error_code\":\"child_busy\"}",
    });
    try std.testing.expectEqual(@as(usize, 3), recorder.lines.items.len);
    try std.testing.expectEqualStrings(try arena.print("progress ghost {s}", .{expected}), recorder.lines.items[2]);
    // The call is still open until its end.
    try std.testing.expectEqual(@as(usize, 1), reader.openCards());
}

test "an MCP tool's and a web call's progress draw through the TUI's own rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const mcp: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "mcp" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .mcp_progress, .id = mcp }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"mcp","status":"in_progress","content":[{"type":"content","content":{"type":"text","text":"halfway there"}}]}
    ));
    const fetch: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "fetch" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .web_progress, .id = fetch }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"fetch","status":"in_progress","content":[{"type":"content","content":{"type":"text","text":"Fetching https://example.com/docs"}}]}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .web_progress, .id = fetch }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"fetch","_meta":{"sh.fx/toolCall":{"progress":{"phase":"converting","url":"https://example.com/docs"}}}}
    ));
    const search: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "search" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .web_progress, .id = search }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"search","_meta":{"sh.fx/toolCall":{"progress":{"phase":"resultsReceived","query":"zig 0.17","results":4}}}}
    ));
    try std.testing.expectEqual(@as(usize, 3), recorder.lines.items.len);
    try std.testing.expectEqualStrings("mcp_progress mcp halfway there", recorder.lines.items[0]);
    try std.testing.expectEqualStrings("fetch_progress fetch converting https://example.com/docs", recorder.lines.items[1]);
    try std.testing.expectEqualStrings("search_progress search results zig 0.17 4", recorder.lines.items[2]);
}

test "an edit's file change, in parts, draws its diff block once its last part comes, and the edit's row gets its counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "edit" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = "{\"path\":\"main.ts\"}" }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"edit","name":"read_file","title":"Reading","kind":"read","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"activity":"edit"}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .diff, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"edit","_meta":{"sh.fx/toolCall":{"diff":{"path":"/w/main.ts","displayPath":"main.ts","additions":1,"deletions":1,"truncated":false,"preview":[{"op":"remove","oldLine":1,"text":"a"},{"op":"add","newLine":1,"text":"b"}],"review":[{"op":"elision","count":8,"text":""}]},"reviewContinues":true}}}
    ));
    // The card and its start row; the change waits for its last part.
    try std.testing.expectEqual(@as(usize, 2), recorder.lines.items.len);
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .diff, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"edit","_meta":{"sh.fx/toolCall":{"reviewRows":[{"op":"remove","oldLine":9,"text":"a"},{"op":"add","newLine":9,"text":"b"}]}}}
    ));
    try std.testing.expectEqual(@as(usize, 6), recorder.lines.items.len);
    try std.testing.expectEqualStrings("diff edit /w/main.ts shown=main.ts +1/-1 preview=2 review=3", recorder.lines.items[2]);
    try std.testing.expectEqualStrings("  elision null null  8", recorder.lines.items[3]);
    try std.testing.expectEqualStrings("  deletion 9 null a 0", recorder.lines.items[4]);
    try std.testing.expectEqualStrings("  addition null 9 b 0", recorder.lines.items[5]);
}

// The host words a change with no added or removed line as "empty file" for a
// new file and "no content changes" otherwise, and shows the path as
// `encodeTerminalSafePathTail` makes it (host/tools/file_mutation.zig
// `buildPreview`), so the reader's preview is the same (R-S14c2-draw D-a, D-b).
test "a file change's preview words a new empty file and encodes its path as the host does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty = try fileChangePreview(arena, .{ .path = "/w/new.txt", .display_path = "new.txt", .created = true, .additions = 0, .deletions = 0, .truncated = false, .preview = &.{}, .review = &.{} });
    try std.testing.expectEqual(@as(usize, 1), empty.lines.len);
    try std.testing.expectEqualStrings("empty file", empty.lines[0].text);
    const same = try fileChangePreview(arena, .{ .path = "/w/was.txt", .display_path = "was.txt", .additions = 0, .deletions = 0, .truncated = false, .preview = &.{}, .review = &.{} });
    try std.testing.expectEqualStrings("no content changes", same.lines[0].text);

    // A path with control bytes, one cut at its start, and one with no display path.
    const long = try std.mem.concat(arena, u8, &.{ "/w/", text_utils.repeat("d", 3000), text_utils.repeat("/\x01", 400), "/a.txt" });
    for ([_][]const u8{ "/w/d\x1b]2;x\x07/a.txt", long }) |shown| {
        const preview = try fileChangePreview(arena, .{ .path = "/w/real.txt", .display_path = shown, .additions = 1, .deletions = 0, .truncated = false, .preview = &.{}, .review = &.{} });
        var host = try text_utils.encodeTerminalSafePathTail(arena, shown, diff.max_encoded_path_bytes);
        defer host.deinit(arena);
        try std.testing.expectEqualStrings(host.bytes, preview.path);
        try std.testing.expectEqual(host.basename_start, preview.path_basename_start);
        try std.testing.expectEqual(host.source_truncated, preview.path_source_truncated);
    }
    try std.testing.expect((try text_utils.encodeTerminalSafePathTail(arena, long, diff.max_encoded_path_bytes)).source_truncated);
    const unnamed = try fileChangePreview(arena, .{ .path = "/w/real.txt", .display_path = null, .additions = 1, .deletions = 0, .truncated = false, .preview = &.{}, .review = &.{} });
    try std.testing.expectEqualStrings("/w/real.txt", unnamed.path);
}

// A path whose bytes are not UTF-8 comes as text with its bytes in base64; the
// reader takes the bytes, so the TUI opens and groups the file as before
// (R-S14c2-draw X180).
test "a file change and an outcome whose paths are not UTF-8 give the TUI the path's bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = "edit" };
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = "{\"path\":\"/o/away/x.txt\"}" }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call","toolCallId":"edit","name":"write_file","title":"Writing","kind":"edit","status":"pending","_meta":{"sh.fx/toolCall":{"internal":false,"activity":"write"}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .diff, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"edit","_meta":{"sh.fx/toolCall":{"diff":{"path":"/o/d\\xffr/x.txt","pathBase64":"L28vZP9yL3gudHh0","displayPath":"/o/d\\xffr/x.txt","displayPathBase64":"L28vZP9yL3gudHh0","created":true,"additions":0,"deletions":0,"truncated":false,"preview":[],"review":[]}}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .terminal, .id = id }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"edit","_meta":{"sh.fx/toolCall":{"outcome":{"kind":"completed"},"path":"/o/d\\xffr/x.txt","pathBase64":"L28vZP9yL3gudHh0"}}}
    ));
    try std.testing.expectEqualStrings("diff edit /o/d\xffr/x.txt shown=/o/d\xffr/x.txt +0/-0 preview=0 review=1", recorder.lines.items[2]);
    try std.testing.expectEqual(@as(?bool, true), recorder.created);
    try std.testing.expect(std.mem.endsWith(u8, recorder.lines.items[recorder.lines.items.len - 1], " path=/o/d\xffr/x.txt"));
}

// The host's review of a change has one notice row when no line was added or
// removed, and one after its last row when it left rows out at its limit
// (`diff.captureReviewLines`). A file change sends neither row, only the
// counts they come from, so the reader writes them (R-S14c2-draw D11).
test "a file change's review gets the host's notice rows for no change and for rows left out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var recorder = Recorder{ .arena = arena };
    var reader = Reader{};
    defer reader.deinit(std.testing.allocator);
    for ([_][]const u8{ "same", "cut" }) |call| {
        const id: types.ToolLifecycleId = .{ .turn_id = 7, .call_id = call };
        reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .started, .id = id, .local_arguments_json = "{\"path\":\"a.txt\"}" }, "session/update", try updateParams(arena, try arena.print(
            \\{{"sessionUpdate":"tool_call","toolCallId":"{s}","name":"write_file","title":"Writing","kind":"edit","status":"pending","_meta":{{"sh.fx/toolCall":{{"internal":false,"activity":"write"}}}}}}
        , .{call})));
    }
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .diff, .id = .{ .turn_id = 7, .call_id = "same" } }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"same","_meta":{"sh.fx/toolCall":{"diff":{"path":"/w/a.txt","displayPath":"a.txt","created":true,"additions":0,"deletions":0,"truncated":false,"preview":[],"review":[]}}}}
    ));
    reader.message(std.testing.allocator, recorder.draw(), .{ .kind = .diff, .id = .{ .turn_id = 7, .call_id = "cut" } }, "session/update", try updateParams(arena,
        \\{"sessionUpdate":"tool_call_update","toolCallId":"cut","_meta":{"sh.fx/toolCall":{"diff":{"path":"/w/a.txt","displayPath":"a.txt","additions":3,"deletions":0,"truncated":false,"preview":[],"review":[{"op":"add","newLine":1,"text":"one"}],"reviewTruncated":true,"reviewOmittedRows":2}}}}
    ));
    var rows: std.ArrayList([]const u8) = .empty;
    for (recorder.lines.items) |line| if (std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "  ")) try rows.append(arena, line);
    try std.testing.expectEqualStrings(
        \\diff same /w/a.txt shown=a.txt +0/-0 preview=0 review=1
        \\  notice null null No content changes 0
        \\diff cut /w/a.txt shown=a.txt +3/-0 preview=0 review=2
        \\  addition null 1 one 0
        \\  notice null null 2 more rows not saved ⋯ 0
    , try std.mem.join(arena, "\n", rows.items));
}
