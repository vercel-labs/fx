//! L2 pure core: lines in, state out.
//!
//! No I/O, no clock, no hidden allocation: every function takes its inputs
//! and returns or updates a value it owns. `plan` decides what a batch may
//! write; `apply` folds a written line into the state; `encodeState` and
//! `decodeSnapshotState` turn the state into a snapshot and back. Resuming from the
//! newest snapshot must equal a full fold (`tests/tla/session_manager/ResumeSnapshot.tla`).

const std = @import("std");
const schema = @import("schema.zig");

const Interruption = struct { turn: u64, reason: schema.Reason };

/// One child spawned in this session (D22). Owns its slices.
pub const Child = struct {
    id: []u8,
    /// The child's newest work item.
    work_id: []u8,
    /// That work item is spawned and not finished.
    open: bool = true,
    /// How the newest finished work item ended; null before the first finish.
    outcome: ?schema.Outcome = null,
    /// fx's `data` from the newest `child_spawned` and `child_finished`.
    spawn_data: ?[]u8 = null,
    finish_data: ?[]u8 = null,
    /// Seq of the newest line about this child; fx uses it as a generation.
    seq: u64,

    fn deinit(child: Child, gpa: std.mem.Allocator) void {
        gpa.free(child.id);
        gpa.free(child.work_id);
        if (child.spawn_data) |data| gpa.free(data);
        if (child.finish_data) |data| gpa.free(data);
    }

    fn clone(child: Child, gpa: std.mem.Allocator) error{OutOfMemory}!Child {
        var copy = child;
        copy.id = try gpa.dupe(u8, child.id);
        errdefer gpa.free(copy.id);
        copy.work_id = try gpa.dupe(u8, child.work_id);
        errdefer gpa.free(copy.work_id);
        copy.spawn_data = try dupeOptional(gpa, child.spawn_data);
        errdefer if (copy.spawn_data) |data| gpa.free(data);
        copy.finish_data = try dupeOptional(gpa, child.finish_data);
        return copy;
    }

    fn eql(a: Child, b: Child) bool {
        return std.mem.eql(u8, a.id, b.id) and
            std.mem.eql(u8, a.work_id, b.work_id) and
            a.open == b.open and a.outcome == b.outcome and a.seq == b.seq and
            optionalEql(a.spawn_data, b.spawn_data) and
            optionalEql(a.finish_data, b.finish_data);
    }
};

/// An input the log accepted that it has neither delivered nor withdrawn:
/// its id and its `input_accepted` line.
const OpenInput = struct {
    id: u64,
    seq: u64,
    offset: u64,
};

/// The most open inputs the state keeps. Past it the state stops keeping
/// them, and readers scan the log for them, as before the state kept them.
const max_open_inputs = 256;

/// Everything the log implies about a session except its identity, which
/// is line 1. Owns every slice; free with `deinit`.
pub const State = struct {
    /// Number of the open turn, if one is open.
    open_turn: ?u64 = null,
    /// The open turn carries a `turn_cancelling` line: the person cancelled
    /// it, so a reopen or a close ends it as cancelled (D108).
    open_turn_cancelling: bool = false,
    /// Highest turn number started; the next turn is this plus one.
    last_turn: u64 = 0,
    committed: u64 = 0,
    interrupted: u64 = 0,
    /// Of the ended turns, those that continue an earlier one, as fx sends a
    /// turn a crash cut off again: their start holds an item of a type the
    /// host names as a continuation. The list counts the turn they continue,
    /// not them (D111).
    continued: u64 = 0,
    /// The open turn holds a continuation item (D111).
    open_turn_continues: bool = false,
    last_interrupted: ?Interruption = null,
    /// Newest `set` value per key, as raw JSON.
    prefs: ?[]u8 = null,
    title: ?[]u8 = null,
    permissions: ?[]u8 = null,
    usage: ?[]u8 = null,
    workspace: ?[]u8 = null,
    language: ?[]u8 = null,
    client_prompt: ?[]u8 = null,
    tool_identities: ?[]u8 = null,
    moved_files: ?[]u8 = null,
    compaction_records: ?[]u8 = null,
    v1_source: ?[]u8 = null,
    /// Every child spawned in this session, in first-spawn order (D22).
    children: std.ArrayList(Child) = .empty,
    last_compaction_seq: ?u64 = null,
    /// Byte offset of the newest `compacted` line. fx's `data` there may
    /// keep a tail of earlier lines, which the adapter reads back to.
    compaction_offset: ?u64 = null,
    /// The open inputs, oldest first, while `inputs_known`. A state resumed
    /// from a snapshot an older fx wrote doesn't know them, and so neither
    /// does any state folded or snapshotted from it.
    open_inputs: std.ArrayList(OpenInput) = .empty,
    inputs_known: bool = true,
    /// Where a read of the subagent report lines may start: a line before
    /// which no work this fx started is open and no report is owed, so
    /// folding the report lines from it gives what folding them from line 1
    /// gives (D115). The host sets it; no line does, and snapshots keep it.
    /// Null reads from line 1.
    reports_from: ?ReportsFrom = null,
    /// The newest id an `input_accepted` line gave, while `inputs_known`.
    /// Ids only grow, and a settle names an accepted one, which keeps the
    /// list equal to a scan of the whole log.
    last_input_id: u64 = 0,
    /// The last line is `closed`.
    clean_exit: bool = false,
    last_seq: u64 = 0,
    /// `ts` of line 1 and of the newest message, else the created time; 0
    /// before the publish (D20, D110). The session fills both in the copies it hands out, from the
    /// log it reads and writes; the fold and snapshots leave them alone.
    created_ms: u64 = 0,
    updated_ms: u64 = 0,

    pub fn deinit(state: *State, gpa: std.mem.Allocator) void {
        inline for (setting_fields) |name| {
            if (@field(state, name)) |value| gpa.free(value);
        }
        for (state.children.items) |child| child.deinit(gpa);
        state.children.deinit(gpa);
        state.open_inputs.deinit(gpa);
        state.* = undefined;
    }

    /// Keeps the open inputs `from` folded, which moves them out of it
    /// (D114).
    pub fn takeOpenInputs(state: *State, gpa: std.mem.Allocator, from: *State) void {
        state.open_inputs.deinit(gpa);
        state.open_inputs = from.open_inputs;
        from.open_inputs = .empty;
        state.inputs_known = from.inputs_known;
        state.last_input_id = from.last_input_id;
    }

    /// Stops keeping the open inputs: readers scan the log for them.
    pub fn forgetOpenInputs(state: *State, gpa: std.mem.Allocator) void {
        state.open_inputs.clearAndFree(gpa);
        state.inputs_known = false;
        state.last_input_id = 0;
    }

    fn acceptInput(state: *State, gpa: std.mem.Allocator, line: Line, id: u64) error{OutOfMemory}!void {
        if (!state.inputs_known) return;
        if (id <= state.last_input_id or state.open_inputs.items.len >= max_open_inputs) return state.forgetOpenInputs(gpa);
        try state.open_inputs.append(gpa, .{ .id = id, .seq = line.seq, .offset = line.offset });
        state.last_input_id = id;
    }

    fn settleInput(state: *State, gpa: std.mem.Allocator, id: u64) void {
        if (!state.inputs_known) return;
        for (state.open_inputs.items, 0..) |input, index| {
            if (input.id == id) {
                _ = state.open_inputs.orderedRemove(index);
                return;
            }
        }
        // A settle of an id no line accepted yet would hide a later accept.
        if (id > state.last_input_id) state.forgetOpenInputs(gpa);
    }

    /// Forgets every child: a fork owns none of its source's (D5).
    pub fn clearChildren(state: *State, gpa: std.mem.Allocator) void {
        for (state.children.items) |child| child.deinit(gpa);
        state.children.clearRetainingCapacity();
    }

    /// A deep copy owned through `gpa`.
    pub fn clone(state: *const State, gpa: std.mem.Allocator) error{OutOfMemory}!State {
        var copy: State = state.*;
        copy.children = .empty;
        copy.open_inputs = .empty;
        inline for (setting_fields) |name| @field(copy, name) = null;
        errdefer copy.deinit(gpa);
        inline for (setting_fields) |name| {
            if (@field(state, name)) |value| @field(copy, name) = try gpa.dupe(u8, value);
        }
        try copy.children.ensureTotalCapacity(gpa, state.children.items.len);
        for (state.children.items) |child| copy.children.appendAssumeCapacity(try child.clone(gpa));
        try copy.open_inputs.appendSlice(gpa, state.open_inputs.items);
        return copy;
    }

    fn settingPtr(state: *State, key: schema.SetKey) *?[]u8 {
        return switch (key) {
            inline else => |k| &@field(state, @tagName(k)),
        };
    }

    fn findChild(state: *const State, id: []const u8) ?usize {
        for (state.children.items, 0..) |child, i| {
            if (std.mem.eql(u8, child.id, id)) return i;
        }
        return null;
    }

    /// The child's newest work item, if it is unfinished.
    fn openWork(state: *const State, id: []const u8) ?[]const u8 {
        const child = state.children.items[state.findChild(id) orelse return null];
        return if (child.open) child.work_id else null;
    }

    fn spawnChild(state: *State, gpa: std.mem.Allocator, seq: u64, spawned: schema.Body.WorkItem) error{OutOfMemory}!void {
        const work_id = try gpa.dupe(u8, spawned.work_id);
        errdefer gpa.free(work_id);
        const data = try dupeOptional(gpa, spawned.data);
        errdefer if (data) |d| gpa.free(d);
        if (state.findChild(spawned.child)) |i| {
            const known = &state.children.items[i];
            gpa.free(known.work_id);
            if (known.spawn_data) |d| gpa.free(d);
            known.work_id = work_id;
            known.spawn_data = data;
            known.open = true;
            known.seq = seq;
            return;
        }
        const id = try gpa.dupe(u8, spawned.child);
        errdefer gpa.free(id);
        try state.children.append(gpa, .{ .id = id, .work_id = work_id, .spawn_data = data, .seq = seq });
    }

    /// Closes the child's open work item. A finish for any other work is
    /// not a line the manager writes, and changes nothing.
    fn finishChild(state: *State, gpa: std.mem.Allocator, seq: u64, finished: schema.Body.Finished) error{OutOfMemory}!void {
        const known = &state.children.items[state.findChild(finished.child) orelse return];
        if (!known.open or !std.mem.eql(u8, known.work_id, finished.work_id)) return;
        const data = try dupeOptional(gpa, finished.data);
        if (known.finish_data) |d| gpa.free(d);
        known.finish_data = data;
        known.open = false;
        known.outcome = finished.outcome;
        known.seq = seq;
    }

    /// The turns the list counts: each that ended, but a turn that
    /// continues an earlier one, which the earlier one already counts (D111).
    pub fn listedTurns(state: *const State) u64 {
        // Saturating: an older snapshot counted from lines that disagree
        // with it must not crash a listing (RULES S6).
        return (state.committed +| state.interrupted) -| state.continued;
    }

    /// Counts a turn's end in `committed` or `interrupted`, and in
    /// `continued` when the turn continued an earlier one. A snapshot is
    /// outside data and its counts may sit at the top of the range, so the
    /// end is counted only while the ended turns still sum below the largest
    /// `u64`: past it, the next snapshot would be one `decodeSnapshotState`
    /// refuses (RULES S6). `continued` moves with them, so it never passes them.
    fn endTurn(state: *State, comptime counter: enum { committed, interrupted }) void {
        defer state.open_turn_continues = false;
        if (state.committed +| state.interrupted == std.math.maxInt(u64)) return;
        @field(state, @tagName(counter)) += 1;
        if (state.open_turn_continues) state.continued +|= 1;
    }

    /// Field-by-field equality of the folded fields (not the two times),
    /// used by the fold-equivalence checks.
    pub fn eql(a: *const State, b: *const State) bool {
        if (a.inputs_known != b.inputs_known or a.last_input_id != b.last_input_id) return false;
        if (a.open_inputs.items.len != b.open_inputs.items.len) return false;
        for (a.open_inputs.items, b.open_inputs.items) |x, y| {
            if (!std.meta.eql(x, y)) return false;
        }
        return a.eqlBesideInputs(b);
    }

    /// `eql` but for the open inputs, for a state that doesn't know them.
    pub fn eqlBesideInputs(a: *const State, b: *const State) bool {
        if (a.open_turn != b.open_turn or a.last_turn != b.last_turn) return false;
        if (a.open_turn_cancelling != b.open_turn_cancelling) return false;
        if (a.committed != b.committed or a.interrupted != b.interrupted) return false;
        if (a.continued != b.continued or a.open_turn_continues != b.open_turn_continues) return false;
        if (!std.meta.eql(a.last_interrupted, b.last_interrupted)) return false;
        inline for (setting_fields) |name| {
            if (!optionalEql(@field(a, name), @field(b, name))) return false;
        }
        if (a.children.items.len != b.children.items.len) return false;
        for (a.children.items, b.children.items) |x, y| {
            if (!x.eql(y)) return false;
        }
        return a.last_compaction_seq == b.last_compaction_seq and
            a.compaction_offset == b.compaction_offset and
            a.clean_exit == b.clean_exit and
            a.last_seq == b.last_seq;
    }
};

/// A line of the log: its byte offset and seq (`session.Cursor`).
pub const ReportsFrom = struct { offset: u64, seq: u64 };

const setting_fields = .{ "prefs", "title", "permissions", "usage", "workspace", "language", "client_prompt", "tool_identities", "moved_files", "compaction_records", "v1_source" };

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn dupeOptional(gpa: std.mem.Allocator, value: ?[]const u8) error{OutOfMemory}!?[]u8 {
    return if (value) |v| try gpa.dupe(u8, v) else null;
}

// ---------------------------------------------------------------------------
// Folding written lines

const Line = struct {
    seq: u64,
    /// Byte offset of the line in the log.
    offset: u64,
    body: schema.Body,
    /// An item of a type the host names as a continuation: its turn
    /// continues an earlier one (D111). The caller knows the names; the
    /// fold only counts (D17).
    continues: bool = false,
};

/// Folds one written line into `state`. Snapshot lines change nothing but
/// `last_seq`: they are a cache. In a forked session, child lines at or
/// before `fork_seq` belong to the source and are skipped.
pub fn apply(gpa: std.mem.Allocator, state: *State, fork_seq: u64, line: Line) error{OutOfMemory}!void {
    switch (line.body) {
        .session_created, .snapshot, .closed => {},
        .item => if (line.continues and state.open_turn != null) {
            state.open_turn_continues = true;
        },
        .input_accepted => |accepted| try state.acceptInput(gpa, line, accepted.id),
        .input_delivered, .input_withdrawn => |settled| state.settleInput(gpa, settled.id),
        .turn_started => |t| {
            state.open_turn = t.turn;
            state.open_turn_cancelling = false;
            state.open_turn_continues = false;
            state.last_turn = @max(state.last_turn, t.turn);
        },
        .turn_cancelling => state.open_turn_cancelling = true,
        .compacted => {
            state.last_compaction_seq = line.seq;
            state.compaction_offset = line.offset;
        },
        .turn_committed => {
            state.open_turn = null;
            state.open_turn_cancelling = false;
            state.endTurn(.committed);
        },
        .turn_interrupted => |i| {
            state.open_turn = null;
            state.open_turn_cancelling = false;
            state.endTurn(.interrupted);
            state.last_interrupted = .{ .turn = i.turn, .reason = i.reason };
        },
        .set => |s| {
            const copy = try gpa.dupe(u8, s.value);
            const slot = state.settingPtr(s.key);
            if (slot.*) |old| gpa.free(old);
            slot.* = copy;
        },
        .child_spawned => |c| if (line.seq > fork_seq) try state.spawnChild(gpa, line.seq, c),
        .child_finished => |c| if (line.seq > fork_seq) try state.finishChild(gpa, line.seq, c),
        .child_choice => {},
    }
    state.last_seq = line.seq;
    state.clean_exit = line.body == .closed;
}

// ---------------------------------------------------------------------------
// Planning a batch: the turn and child rules

/// What a caller asks the manager to append. The manager stamps turn
/// numbers; hosts never choose them.
pub const Event = union(enum) {
    turn_started,
    item: Piece,
    compacted: []const u8,
    turn_committed,
    turn_interrupted: schema.Reason,
    /// The person's cancel of the open turn, once per turn (D108).
    turn_cancelling,
    set: schema.Body.Setting,
    child_spawned: schema.Body.WorkItem,
    child_finished: schema.Body.Finished,
    input_accepted: schema.Body.InputAccepted,
    input_delivered: schema.Body.InputRef,
    input_withdrawn: schema.Body.InputRef,
    child_choice: schema.Body.ChildChoice,
};

/// One completed piece of a turn: fx's data, and the blobs it refers to.
pub const Piece = struct {
    /// fx's name for the piece, such as `steering` or `tool_result` (D17).
    type: []const u8,
    data: []const u8,
    blobs: []const []const u8 = &.{},
};

const TransitionError = error{InvalidTransition};

/// Pure: checks every event of a batch in order, as if the earlier ones
/// were already written, and fills `out` with the bodies to write. Nothing
/// changes when any event is refused, so a refused batch writes nothing.
pub fn plan(state: *const State, events: []const Event, out: []schema.Body) TransitionError!void {
    std.debug.assert(out.len == events.len);
    var open_turn = state.open_turn;
    var cancelling = state.open_turn_cancelling;
    var last_turn = state.last_turn;
    for (events, 0..) |event, i| {
        out[i] = switch (event) {
            .turn_started => blk: {
                if (open_turn != null) return error.InvalidTransition;
                // No turn follows the largest number a reader accepts (RULES S6).
                if (last_turn >= schema.max_turn) return error.InvalidTransition;
                last_turn += 1;
                open_turn = last_turn;
                cancelling = false;
                break :blk .{ .turn_started = .{ .turn = last_turn } };
            },
            .turn_cancelling => blk: {
                const turn = open_turn orelse return error.InvalidTransition;
                if (cancelling) return error.InvalidTransition;
                cancelling = true;
                break :blk .{ .turn_cancelling = .{ .turn = turn } };
            },
            .item => |piece| .{ .item = .{
                .turn = open_turn orelse return error.InvalidTransition,
                .type = piece.type,
                .data = piece.data,
                .blobs = piece.blobs,
            } },
            .compacted => |data| .{ .compacted = .{ .turn = open_turn, .data = data } },
            .turn_committed => blk: {
                const turn = open_turn orelse return error.InvalidTransition;
                open_turn = null;
                cancelling = false;
                break :blk .{ .turn_committed = .{ .turn = turn } };
            },
            .turn_interrupted => |reason| blk: {
                const turn = open_turn orelse return error.InvalidTransition;
                open_turn = null;
                cancelling = false;
                break :blk .{ .turn_interrupted = .{ .turn = turn, .reason = reason } };
            },
            .set => |s| .{ .set = s },
            // One unfinished work item per child (`tests/tla/session_manager/Subagents.tla`
            // OneOpenWork); a finish names exactly that one.
            .child_spawned => |c| blk: {
                if (openWorkAt(state, events[0..i], c.child) != null) return error.InvalidTransition;
                break :blk .{ .child_spawned = c };
            },
            .child_finished => |c| blk: {
                const open = openWorkAt(state, events[0..i], c.child) orelse return error.InvalidTransition;
                if (!std.mem.eql(u8, open, c.work_id)) return error.InvalidTransition;
                break :blk .{ .child_finished = c };
            },
            .input_accepted => |a| .{ .input_accepted = a },
            .input_delivered => |r| .{ .input_delivered = r },
            .input_withdrawn => |r| .{ .input_withdrawn = r },
            .child_choice => |c| .{ .child_choice = c },
        };
    }
}

/// The child's unfinished work item after `earlier` events of the batch,
/// already checked in order, are applied to `state`.
fn openWorkAt(state: *const State, earlier: []const Event, child: []const u8) ?[]const u8 {
    var open = state.openWork(child);
    for (earlier) |event| switch (event) {
        .child_spawned => |c| if (std.mem.eql(u8, c.child, child)) {
            open = c.work_id;
        },
        .child_finished => |c| if (std.mem.eql(u8, c.child, child)) {
            open = null;
        },
        else => {},
    };
    return open;
}

// ---------------------------------------------------------------------------
// Snapshots

/// Appends the state as one JSON object (without `last_seq` and
/// `clean_exit`, which the snapshot line's own position gives).
pub fn encodeState(gpa: std.mem.Allocator, out: *std.ArrayList(u8), state: *const State) error{OutOfMemory}!void {
    try out.print(gpa, "{{\"open_turn\":", .{});
    try printOptional(gpa, out, state.open_turn);
    // Written only when set, so a snapshot an older fx wrote, without the
    // field, reads the same (D108).
    if (state.open_turn_cancelling) try out.appendSlice(gpa, ",\"open_turn_cancelling\":true");
    if (state.open_turn_continues) try out.appendSlice(gpa, ",\"open_turn_continues\":true");
    try out.print(gpa, ",\"last_turn\":{d},\"committed\":{d},\"interrupted\":{d},\"continued\":{d},\"last_interrupted\":", .{
        state.last_turn, state.committed, state.interrupted, state.continued,
    });
    if (state.last_interrupted) |i| {
        try out.print(gpa, "{{\"turn\":{d},\"reason\":\"{s}\"}}", .{ i.turn, @tagName(i.reason) });
    } else try out.appendSlice(gpa, "null");
    // Raw values are written only when present, so a value that is the
    // JSON `null` stays distinct from no value.
    inline for (setting_fields) |name| {
        if (@field(state, name)) |value| try appendRawField(gpa, out, name, value);
    }
    try out.appendSlice(gpa, ",\"children\":[");
    for (state.children.items, 0..) |child, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"id\":");
        try schema.appendJsonString(gpa, out, child.id);
        try out.appendSlice(gpa, ",\"work_id\":");
        try schema.appendJsonString(gpa, out, child.work_id);
        try out.print(gpa, ",\"open\":{s},\"seq\":{d}", .{ if (child.open) "true" else "false", child.seq });
        if (child.outcome) |outcome| try out.print(gpa, ",\"outcome\":\"{s}\"", .{@tagName(outcome)});
        if (child.spawn_data) |data| try appendRawField(gpa, out, "spawn_data", data);
        if (child.finish_data) |data| try appendRawField(gpa, out, "finish_data", data);
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "],\"last_compaction_seq\":");
    try printOptional(gpa, out, state.last_compaction_seq);
    try out.appendSlice(gpa, ",\"compaction_offset\":");
    try printOptional(gpa, out, state.compaction_offset);
    // Only a state that knows its open inputs writes them; a snapshot without
    // them tells the reader to scan. One whose fold gave up on them says so,
    // so an open does not count them again from the lines before it (D114).
    if (state.inputs_known) {
        try out.print(gpa, ",\"open_inputs\":{{\"last_id\":{d},\"open\":[", .{state.last_input_id});
        for (state.open_inputs.items, 0..) |input, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.print(gpa, "[{d},{d},{d}]", .{ input.id, input.seq, input.offset });
        }
        try out.appendSlice(gpa, "]}");
    } else try out.appendSlice(gpa, ",\"open_inputs_unknown\":true");
    // Written only when set; an older fx ignores it, and a snapshot without
    // it reads the report lines from line 1 (D115).
    if (state.reports_from) |from| try out.print(gpa, ",\"reports_from\":[{d},{d}]", .{ from.seq, from.offset });
    try out.append(gpa, '}');
}

fn appendRawField(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime name: []const u8, value: []const u8) error{OutOfMemory}!void {
    try out.appendSlice(gpa, ",\"" ++ name ++ "\":");
    try out.appendSlice(gpa, value);
}

fn printOptional(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: ?u64) error{OutOfMemory}!void {
    if (value) |v| try out.print(gpa, "{d}", .{v}) else try out.appendSlice(gpa, "null");
}

/// A snapshot's state, and whether the snapshot counted the turns that
/// continue earlier ones. One an older fx wrote did not, and its
/// `continued` reads 0 until the caller counts them (D111). Without open
/// inputs, `inputs_unknown` says the fold that wrote it gave up on them, so
/// counting them from the lines before it gives no more (D114).
const DecodedState = struct {
    state: State,
    counts_continued: bool,
    inputs_unknown: bool = false,
    /// The snapshot named a place for the report lines in a shape this fx
    /// can't read, so the state has none (D115).
    reports_from_unreadable: bool = false,
};

/// Rebuilds a State from a snapshot's `state` object, and says whether the
/// snapshot held `continued`. `arena` holds only parsing scratch; the result
/// is owned through `gpa`.
pub fn decodeSnapshotState(gpa: std.mem.Allocator, arena: std.mem.Allocator, raw: []const u8) schema.BodyError!DecodedState {
    const f = try schema.Fields.parseObject(arena, raw);
    const continued = try f.opt(u64, "continued");
    var state: State = .{
        .open_turn = try f.opt(u64, "open_turn"),
        .open_turn_cancelling = try f.opt(bool, "open_turn_cancelling") orelse false,
        .last_turn = try f.req(u64, "last_turn"),
        .committed = try f.req(u64, "committed"),
        .interrupted = try f.req(u64, "interrupted"),
        .continued = continued orelse 0,
        .open_turn_continues = try f.opt(bool, "open_turn_continues") orelse false,
        .last_interrupted = try f.opt(Interruption, "last_interrupted"),
        .last_compaction_seq = try f.opt(u64, "last_compaction_seq"),
        .compaction_offset = try f.opt(u64, "compaction_offset"),
    };
    errdefer state.deinit(gpa);
    inline for (setting_fields) |name| {
        if (f.raw(name)) |value| @field(state, name) = try gpa.dupe(u8, value);
    }
    if (f.raw("open_inputs")) |raw_inputs| {
        const inputs = try schema.Fields.parseObject(arena, raw_inputs);
        state.last_input_id = try inputs.req(u64, "last_id");
        for (try schema.rawElements(arena, try inputs.rawReq("open"))) |raw_input| {
            const numbers = try schema.rawElements(arena, raw_input);
            if (numbers.len != 3 or state.open_inputs.items.len >= max_open_inputs) return error.BadBody;
            var values: [3]u64 = undefined;
            for (numbers, &values) |text, *value| value.* = std.fmt.parseInt(u64, text, 10) catch return error.BadBody;
            try state.open_inputs.append(gpa, .{ .id = values[0], .seq = values[1], .offset = values[2] });
        }
    } else state.inputs_known = false;
    const inputs_unknown = !state.inputs_known and (try f.opt(bool, "open_inputs_unknown") orelse false);
    // Only a cache: a place in any other shape is dropped, and the open
    // reads the report lines from line 1 (D115). Every other
    // field keeps its strict rule.
    var reports_from_unreadable = false;
    if (f.raw("reports_from")) |raw_from| {
        state.reports_from = try decodeReportsFrom(arena, raw_from);
        reports_from_unreadable = state.reports_from == null;
    }
    for (try schema.rawElements(arena, try f.rawReq("children"))) |raw_child| {
        const c = try schema.Fields.parseObject(arena, raw_child);
        const id = try gpa.dupe(u8, try c.req([]const u8, "id"));
        errdefer gpa.free(id);
        const work_id = try gpa.dupe(u8, try c.req([]const u8, "work_id"));
        errdefer gpa.free(work_id);
        const spawn_data = try dupeOptional(gpa, c.raw("spawn_data"));
        errdefer if (spawn_data) |data| gpa.free(data);
        const finish_data = try dupeOptional(gpa, c.raw("finish_data"));
        errdefer if (finish_data) |data| gpa.free(data);
        try state.children.append(gpa, .{
            .id = id,
            .work_id = work_id,
            .open = try c.req(bool, "open"),
            .outcome = try c.opt(schema.Outcome, "outcome"),
            .spawn_data = spawn_data,
            .finish_data = finish_data,
            .seq = try c.req(u64, "seq"),
        });
    }
    // A turn continues another only once it ended, so more continued turns
    // than ended ones, or counts that overflow, are a damaged snapshot (RULES S6).
    const ended = std.math.add(u64, state.committed, state.interrupted) catch return error.BadBody;
    if (state.continued > ended) return error.BadBody;
    if (state.last_turn > schema.max_turn) return error.BadBody;
    return .{ .state = state, .counts_continued = continued != null, .inputs_unknown = inputs_unknown, .reports_from_unreadable = reports_from_unreadable };
}

/// A snapshot's `reports_from`, `[seq, offset]` with `seq` at least 2, or
/// null for any other shape.
fn decodeReportsFrom(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?ReportsFrom {
    const numbers = schema.rawElements(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (numbers.len != 2) return null;
    const seq = std.fmt.parseInt(u64, numbers[0], 10) catch return null;
    const offset = std.fmt.parseInt(u64, numbers[1], 10) catch return null;
    if (seq < 2) return null;
    return .{ .offset = offset, .seq = seq };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// An in-memory log: bodies with seqs, no bytes. Snapshots hold encoded state.
const MemLog = struct {
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(Line) = .empty,

    fn init() MemLog {
        return .{ .arena = .init(testing.allocator) };
    }

    fn deinit(m: *MemLog) void {
        m.arena.deinit();
    }

    fn add(m: *MemLog, body: schema.Body) !void {
        const seq = m.lines.items.len + 1;
        try m.lines.append(m.arena.allocator(), .{ .seq = seq, .offset = seq * 100, .body = body });
    }

    fn fullFold(m: *const MemLog, skip_snapshots: bool) !State {
        var state: State = .{};
        errdefer state.deinit(testing.allocator);
        for (m.lines.items) |line| {
            if (skip_snapshots and line.body == .snapshot) continue;
            try apply(testing.allocator, &state, 0, line);
        }
        return state;
    }

    /// What resume computes: the newest snapshot, then the tail.
    fn resumeFold(m: *MemLog) !State {
        var newest: ?usize = null;
        for (m.lines.items, 0..) |line, i| {
            if (line.body == .snapshot) newest = i;
        }
        const start = newest orelse return m.fullFold(false);
        const snap = m.lines.items[start];
        var state = (try decodeSnapshotState(testing.allocator, m.arena.allocator(), snap.body.snapshot.state)).state;
        errdefer state.deinit(testing.allocator);
        state.last_seq = snap.seq;
        for (m.lines.items[start + 1 ..]) |line| try apply(testing.allocator, &state, 0, line);
        return state;
    }
};

fn randomEvent(random: std.Random) Event {
    const children = [_][]const u8{ "c1", "c2" };
    const works = [_][]const u8{ "w1", "w2" };
    const values = [_][]const u8{ "\"v1\"", "{\"m\":\"v2\"}", "[1, 2]", "null" };
    const data = [_]?[]const u8{ null, "{\"name\":\"n\"}", "null" };
    const outcomes = [_]schema.Outcome{ .ok, .failed, .cancelled, .interrupted };
    return switch (random.uintLessThan(u8, 13)) {
        0 => .turn_started,
        1 => .{ .item = .{ .type = "assistant", .data = "{\"text\":\"piece\"}" } },
        2 => .{ .compacted = "{\"summary\":\"s\"}" },
        3 => .turn_committed,
        4 => .{ .turn_interrupted = if (random.boolean()) .cancel else .failed },
        5 => .{ .set = .{ .key = random.enumValue(schema.SetKey), .value = values[random.uintLessThan(usize, values.len)] } },
        6 => .{ .child_spawned = .{
            .child = children[random.uintLessThan(usize, 2)],
            .work_id = works[random.uintLessThan(usize, 2)],
            .data = data[random.uintLessThan(usize, data.len)],
        } },
        7 => .{ .child_finished = .{
            .child = children[random.uintLessThan(usize, 2)],
            .work_id = works[random.uintLessThan(usize, 2)],
            .outcome = outcomes[random.uintLessThan(usize, outcomes.len)],
            .data = data[random.uintLessThan(usize, data.len)],
        } },
        8 => .{ .input_accepted = .{ .id = 1, .text = "queued" } },
        9 => .{ .input_delivered = .{ .id = 1 } },
        10 => .{ .input_withdrawn = .{ .id = 1 } },
        11 => .turn_cancelling,
        else => .turn_started,
    };
}

/// `TurnLifecycle.tla` `Valid(l, k)` for one event, from the spec's view.
fn specValid(open: bool, cancelling: bool, event: Event) ?bool {
    return switch (event) {
        .turn_started => !open,
        .item, .turn_committed, .turn_interrupted => open,
        .turn_cancelling => open and !cancelling,
        .compacted, .set, .input_accepted, .input_delivered, .input_withdrawn, .child_choice => true,
        .child_spawned, .child_finished => null, // not in TurnLifecycle
    };
}

test "plan accepts exactly the transitions TurnLifecycle allows" {
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    for (0..200) |_| {
        var state: State = .{};
        defer state.deinit(testing.allocator);
        var kinds: std.ArrayList(schema.Kind) = .empty;
        defer kinds.deinit(testing.allocator);
        for (0..60) |step| {
            const event = randomEvent(random);
            var out: [1]schema.Body = undefined;
            const accepted = if (plan(&state, &.{event}, &out)) true else |_| false;
            if (specValid(state.open_turn != null, state.open_turn_cancelling, event)) |valid| try testing.expectEqual(valid, accepted);
            if (!accepted) continue;
            try apply(testing.allocator, &state, 0, .{ .seq = step + 1, .offset = 0, .body = out[0] });
            try kinds.append(testing.allocator, std.meta.activeTag(out[0]));
        }
        // AtMostOneOpenTurn, ItemsInsideTurns, EndsCloseATurn, and
        // OneMarkInsideATurn over the written kinds.
        var open = false;
        var marked = false;
        for (kinds.items) |kind| switch (kind) {
            .turn_started => {
                try testing.expect(!open);
                open = true;
                marked = false;
            },
            .item => try testing.expect(open),
            .turn_cancelling => {
                try testing.expect(open and !marked);
                marked = true;
            },
            .turn_committed, .turn_interrupted => {
                try testing.expect(open);
                open = false;
                marked = false;
            },
            else => {},
        };
        try testing.expectEqual(marked, state.open_turn_cancelling);
        try testing.expectEqual(open, state.open_turn != null);
    }
}

test "child_choice is a no-op outside and inside a turn and leaves the snapshot unchanged" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(alloc);
    try encodeState(alloc, &before, &state);
    var one: [2]schema.Body = undefined;
    try plan(&state, &.{.{ .child_choice = .{ .model_by_person = true, .effort_by_person = true } }}, one[0..1]);
    try apply(alloc, &state, 0, .{ .seq = 1, .offset = 0, .body = one[0] });
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);
    try encodeState(alloc, &after, &state);
    try testing.expectEqualStrings(before.items, after.items);
    try testing.expect(state.open_turn == null);
    try testing.expect(state.prefs == null);
    // Inside a turn, and as part of a batch with a setting.
    try plan(&state, &.{ .turn_started, .{ .child_choice = .{ .model_by_person = false, .effort_by_person = true } } }, &one);
    try apply(alloc, &state, 0, .{ .seq = 2, .offset = 0, .body = one[0] });
    try apply(alloc, &state, 0, .{ .seq = 3, .offset = 0, .body = one[1] });
    try testing.expectEqual(@as(?u64, 1), state.open_turn);
    try testing.expect(state.prefs == null);
}

test "a refused event refuses the whole batch" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var out: [3]schema.Body = undefined;
    try testing.expectError(error.InvalidTransition, plan(&state, &.{ .turn_started, .turn_committed, .{ .item = .{ .type = "assistant", .data = "{}" } } }, &out));
    try plan(&state, &.{ .turn_started, .{ .item = .{ .type = "assistant", .data = "{}" } }, .turn_committed }, &out);
    try testing.expectEqual(@as(u64, 1), out[1].item.turn);
    try testing.expectEqual(@as(u64, 1), out[2].turn_committed.turn);
}

test "child work is finished once, and only after its spawn" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    const spawn: Event = .{ .child_spawned = .{ .child = "c", .work_id = "w" } };
    const finish: Event = .{ .child_finished = .{ .child = "c", .work_id = "w", .outcome = .ok } };
    var one: [1]schema.Body = undefined;
    var two: [2]schema.Body = undefined;
    try testing.expectError(error.InvalidTransition, plan(&state, &.{finish}, &one));
    try testing.expectError(error.InvalidTransition, plan(&state, &.{ spawn, spawn }, &two));
    try plan(&state, &.{ spawn, finish }, &two);
    try plan(&state, &.{spawn}, &one);
    try apply(testing.allocator, &state, 0, .{ .seq = 1, .offset = 0, .body = one[0] });
    try testing.expectEqual(@as(usize, 1), state.children.items.len);
    try testing.expectError(error.InvalidTransition, plan(&state, &.{ finish, finish }, &two));
    try plan(&state, &.{finish}, &one);
    try apply(testing.allocator, &state, 0, .{ .seq = 2, .offset = 0, .body = one[0] });
    // The child stays listed with its outcome; its work is no longer open.
    try testing.expectEqual(@as(usize, 1), state.children.items.len);
    try testing.expect(!state.children.items[0].open);
    try testing.expectEqual(@as(?schema.Outcome, .ok), state.children.items[0].outcome);
}

test "a child has one unfinished work item, and keeps its newest work, outcome and data" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var one: [1]schema.Body = undefined;
    var seq: u64 = 0;
    const steps = [_]Event{
        .{ .child_spawned = .{ .child = "c", .work_id = "w1", .data = "{\"name\":\"reviewer\"}" } },
        .{ .child_finished = .{ .child = "c", .work_id = "w1", .outcome = .failed, .data = "{\"error\":\"e\"}" } },
        .{ .child_spawned = .{ .child = "c", .work_id = "w2" } },
    };
    for (steps) |event| {
        try plan(&state, &.{event}, &one);
        seq += 1;
        try apply(testing.allocator, &state, 0, .{ .seq = seq, .offset = 0, .body = one[0] });
    }
    // A second spawn, or a finish of other work, is refused while w2 is open.
    try testing.expectError(error.InvalidTransition, plan(&state, &.{.{ .child_spawned = .{ .child = "c", .work_id = "w3" } }}, &one));
    try testing.expectError(error.InvalidTransition, plan(&state, &.{.{ .child_finished = .{ .child = "c", .work_id = "w1", .outcome = .ok } }}, &one));
    const child = state.children.items[0];
    try testing.expectEqual(@as(usize, 1), state.children.items.len);
    try testing.expectEqualStrings("w2", child.work_id);
    try testing.expect(child.open);
    try testing.expectEqual(@as(?schema.Outcome, .failed), child.outcome);
    try testing.expectEqual(@as(?[]u8, null), child.spawn_data);
    try testing.expectEqualStrings("{\"error\":\"e\"}", child.finish_data.?);
    try testing.expectEqual(@as(u64, 3), child.seq);
    // The parent cancels it.
    try plan(&state, &.{.{ .child_finished = .{ .child = "c", .work_id = "w2", .outcome = .cancelled } }}, &one);
    try apply(testing.allocator, &state, 0, .{ .seq = 4, .offset = 0, .body = one[0] });
    try testing.expectEqual(@as(?schema.Outcome, .cancelled), state.children.items[0].outcome);
    try testing.expectEqual(@as(?[]u8, null), state.children.items[0].finish_data);
}

test "a fork does not own child lines from before its fork point" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    const spawned: schema.Body = .{ .child_spawned = .{ .child = "c", .work_id = "w" } };
    try apply(testing.allocator, &state, 5, .{ .seq = 4, .offset = 0, .body = spawned });
    try testing.expectEqual(@as(usize, 0), state.children.items.len);
    try apply(testing.allocator, &state, 5, .{ .seq = 6, .offset = 0, .body = spawned });
    try testing.expectEqual(@as(usize, 1), state.children.items.len);
}

test "resume from the newest snapshot equals a full fold, and snapshots are ignorable" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..300) |_| {
        var m = MemLog.init();
        defer m.deinit();
        var state: State = .{};
        defer state.deinit(testing.allocator);
        const length = random.uintLessThan(usize, 50);
        for (0..length) |_| {
            if (random.uintLessThan(u8, 6) == 0) {
                // The manager writes a snapshot of the state folded so far.
                var encoded: std.ArrayList(u8) = .empty;
                try encodeState(m.arena.allocator(), &encoded, &state);
                const body: schema.Body = .{ .snapshot = .{ .covers_seq = state.last_seq, .state = encoded.items, .compaction_offset = state.compaction_offset } };
                try m.add(body);
                try apply(testing.allocator, &state, 0, m.lines.items[m.lines.items.len - 1]);
                continue;
            }
            var out: [1]schema.Body = undefined;
            plan(&state, &.{randomEvent(random)}, &out) catch continue;
            try m.add(out[0]);
            try apply(testing.allocator, &state, 0, m.lines.items[m.lines.items.len - 1]);
        }
        var full = try m.fullFold(false);
        defer full.deinit(testing.allocator);
        var resumed = try m.resumeFold();
        defer resumed.deinit(testing.allocator);
        var stripped = try m.fullFold(true);
        defer stripped.deinit(testing.allocator);
        try testing.expect(full.eql(&state));
        try testing.expect(resumed.eql(&full)); // ResumeEqualsFullReplay
        stripped.last_seq = full.last_seq; // stripping renumbers nothing but removes lines
        stripped.clean_exit = full.clean_exit;
        try testing.expect(stripped.eql(&full)); // SnapshotsAreIgnorable
    }
}

test "snapshot state round trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state: State = .{ .open_turn = 3, .open_turn_cancelling = true, .last_turn = 3, .committed = 2, .last_interrupted = .{ .turn = 1, .reason = .crash } };
    defer state.deinit(testing.allocator);
    state.title = try testing.allocator.dupe(u8, "\"a \\\"title\\\"\"");
    state.language = try testing.allocator.dupe(u8, "\"und-Latn\"");
    // The JSON `null` as a value is kept apart from no value.
    state.usage = try testing.allocator.dupe(u8, "null");
    try state.children.append(testing.allocator, .{
        .id = try testing.allocator.dupe(u8, "c\"1"),
        .work_id = try testing.allocator.dupe(u8, "w"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = try testing.allocator.dupe(u8, "{\"name\": \"a, b\", \"n\": [1, 2]}"),
        .finish_data = try testing.allocator.dupe(u8, "null"),
        .seq = 9,
    });
    try state.children.append(testing.allocator, .{
        .id = try testing.allocator.dupe(u8, "c2"),
        .work_id = try testing.allocator.dupe(u8, "w"),
        .seq = 10,
    });
    var out: std.ArrayList(u8) = .empty;
    try encodeState(arena.allocator(), &out, &state);
    var decoded = (try decodeSnapshotState(testing.allocator, arena.allocator(), out.items)).state;
    defer decoded.deinit(testing.allocator);
    try testing.expect(decoded.eql(&state));
    try testing.expectEqualStrings("null", decoded.usage.?);
    try testing.expectEqual(@as(?[]u8, null), decoded.prefs);
}

test "a report place in a shape this fx can't read decodes as none, and every other field stays strict (D115)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state: State = .{ .last_turn = 1, .committed = 1, .reports_from = .{ .offset = 120, .seq = 7 } };
    defer state.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    try encodeState(a, &out, &state);
    const kept = "\"reports_from\":[7,120]";
    try testing.expect(std.mem.find(u8, out.items, kept) != null);
    {
        var decoded = try decodeSnapshotState(testing.allocator, a, out.items);
        defer decoded.state.deinit(testing.allocator);
        try testing.expectEqual(ReportsFrom{ .offset = 120, .seq = 7 }, decoded.state.reports_from.?);
        try testing.expect(!decoded.reports_from_unreadable);
    }
    for ([_][]const u8{ "[1,0]", "[2]", "[-1,0]", "[18446744073709551616,0]", "\"bad\"", "null", "{}", "[2,0,0]", "[2.5,0]", "[\"2\",0]", "[]" }) |shape| {
        const edited = try std.mem.replaceOwned(u8, a, out.items, kept, try a.print("\"reports_from\":{s}", .{shape}));
        var decoded = try decodeSnapshotState(testing.allocator, a, edited);
        defer decoded.state.deinit(testing.allocator);
        try testing.expectEqual(@as(?ReportsFrom, null), decoded.state.reports_from);
        try testing.expect(decoded.reports_from_unreadable);
        try testing.expectEqual(@as(u64, 1), decoded.state.committed);
    }
    // A bad shape in any other field still makes the snapshot damaged.
    for ([_][2][]const u8{
        .{ "\"committed\":1", "\"committed\":-1" },
        .{ "\"last_turn\":1", "\"last_turn\":\"one\"" },
        .{ "\"children\":[]", "\"children\":{}" },
    }) |edit| {
        try testing.expect(std.mem.find(u8, out.items, edit[0]) != null);
        const edited = try std.mem.replaceOwned(u8, a, out.items, edit[0], edit[1]);
        try testing.expectError(error.BadBody, decodeSnapshotState(testing.allocator, a, edited));
    }
}

test "a snapshot an older fx wrote, without open_turn_cancelling, reads as unmarked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var decoded = (try decodeSnapshotState(testing.allocator, arena.allocator(), "{\"open_turn\":2,\"last_turn\":2,\"committed\":1,\"interrupted\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}")).state;
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(@as(?u64, 2), decoded.open_turn);
    try testing.expect(!decoded.open_turn_cancelling);
}

test "turn_cancelling marks the open turn once, and the next turn starts unmarked (D108)" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var one: [1]schema.Body = undefined;
    var two: [2]schema.Body = undefined;
    // No turn is open: nothing to cancel.
    try testing.expectError(error.InvalidTransition, plan(&state, &.{.turn_cancelling}, &one));
    try plan(&state, &.{.turn_started}, &one);
    try apply(testing.allocator, &state, 0, .{ .seq = 1, .offset = 0, .body = one[0] });
    // One mark per turn, in one batch or across two.
    try testing.expectError(error.InvalidTransition, plan(&state, &.{ .turn_cancelling, .turn_cancelling }, &two));
    try plan(&state, &.{.turn_cancelling}, &one);
    try testing.expectEqual(@as(u64, 1), one[0].turn_cancelling.turn);
    try apply(testing.allocator, &state, 0, .{ .seq = 2, .offset = 0, .body = one[0] });
    try testing.expect(state.open_turn_cancelling);
    try testing.expectError(error.InvalidTransition, plan(&state, &.{.turn_cancelling}, &one));
    // The turn keeps taking its pieces until its own end.
    try plan(&state, &.{ .{ .item = .{ .type = "assistant", .data = "{}" } }, .{ .turn_interrupted = .cancel } }, &two);
    try apply(testing.allocator, &state, 0, .{ .seq = 3, .offset = 0, .body = two[0] });
    try apply(testing.allocator, &state, 0, .{ .seq = 4, .offset = 0, .body = two[1] });
    try testing.expect(!state.open_turn_cancelling);
    try plan(&state, &.{ .turn_started, .turn_cancelling }, &two);
    try testing.expectEqual(@as(u64, 2), two[1].turn_cancelling.turn);
}

test "older reader: a log with turn_cancelling folds to the same turn, still open (D108)" {
    const lines = [_][]const u8{
        "{\"v\":1,\"seq\":2,\"ts\":10,\"kind\":\"turn_started\",\"turn\":1",
        "{\"v\":1,\"seq\":3,\"ts\":11,\"kind\":\"turn_cancelling\",\"turn\":1",
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var current: State = .{};
    defer current.deinit(testing.allocator);
    var older: State = .{};
    defer older.deinit(testing.allocator);
    for (lines) |raw| {
        const h = try schema.parseHeader(raw);
        const kind = h.kind.?;
        const body = try schema.parseBody(arena.allocator(), kind, raw[h.len..]);
        try apply(testing.allocator, &current, 0, .{ .seq = h.seq, .offset = 0, .body = body });
        // An fx without the kind parses it with a null kind and skips it.
        if (kind == .turn_cancelling) continue;
        try apply(testing.allocator, &older, 0, .{ .seq = h.seq, .offset = 0, .body = body });
    }
    try testing.expectEqual(@as(?u64, 1), current.open_turn);
    try testing.expect(current.open_turn_cancelling);
    // The downgrade limit: an older fx sees an open turn with no mark.
    try testing.expectEqual(current.open_turn, older.open_turn);
    try testing.expect(!older.open_turn_cancelling);
}

test "item outside a turn is still refused" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var one: [1]schema.Body = undefined;
    try testing.expectError(error.InvalidTransition, plan(&state, &.{.{ .item = .{ .type = "assistant", .data = "{}" } }}, &one));
}

test "older reader: a log with input_accepted, input_delivered, and input_withdrawn folds to the same turn state" {
    const base_lines = [_][]const u8{
        "{\"v\":1,\"seq\":2,\"ts\":10,\"kind\":\"turn_started\",\"turn\":1",
        "{\"v\":1,\"seq\":3,\"ts\":11,\"kind\":\"item\",\"turn\":1,\"type\":\"user\",\"data\":{\"text\":\"hi\"}",
        "{\"v\":1,\"seq\":4,\"ts\":12,\"kind\":\"turn_committed\",\"turn\":1",
        "{\"v\":1,\"seq\":5,\"ts\":13,\"kind\":\"turn_started\",\"turn\":2",
        "{\"v\":1,\"seq\":6,\"ts\":14,\"kind\":\"item\",\"turn\":2,\"type\":\"user\",\"data\":{\"text\":\"next\"}",
        "{\"v\":1,\"seq\":7,\"ts\":15,\"kind\":\"turn_interrupted\",\"turn\":2,\"reason\":\"cancel\"",
    };
    const with_inputs = [_][]const u8{
        "{\"v\":1,\"seq\":2,\"ts\":10,\"kind\":\"input_accepted\",\"id\":1,\"text\":\"later\"",
        "{\"v\":1,\"seq\":3,\"ts\":11,\"kind\":\"turn_started\",\"turn\":1",
        "{\"v\":1,\"seq\":4,\"ts\":12,\"kind\":\"input_accepted\",\"id\":2,\"text\":\"steer\"",
        "{\"v\":1,\"seq\":5,\"ts\":13,\"kind\":\"item\",\"turn\":1,\"type\":\"user\",\"data\":{\"text\":\"hi\"}",
        "{\"v\":1,\"seq\":6,\"ts\":14,\"kind\":\"input_delivered\",\"id\":2",
        "{\"v\":1,\"seq\":7,\"ts\":15,\"kind\":\"turn_committed\",\"turn\":1",
        "{\"v\":1,\"seq\":8,\"ts\":16,\"kind\":\"input_withdrawn\",\"id\":1",
        "{\"v\":1,\"seq\":9,\"ts\":17,\"kind\":\"turn_started\",\"turn\":2",
        "{\"v\":1,\"seq\":10,\"ts\":18,\"kind\":\"item\",\"turn\":2,\"type\":\"user\",\"data\":{\"text\":\"next\"}",
        "{\"v\":1,\"seq\":11,\"ts\":19,\"kind\":\"turn_interrupted\",\"turn\":2,\"reason\":\"cancel\"",
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var base_state: State = .{};
    defer base_state.deinit(testing.allocator);
    for (base_lines) |raw| {
        const h = try schema.parseHeader(raw);
        if (h.kind) |k| {
            const body = try schema.parseBody(arena.allocator(), k, raw[h.len..]);
            try apply(testing.allocator, &base_state, 0, .{ .seq = h.seq, .offset = 0, .body = body });
        }
    }

    var with_state: State = .{};
    defer with_state.deinit(testing.allocator);
    var recognized_inputs: usize = 0;
    for (with_inputs) |raw| {
        const h = try schema.parseHeader(raw);
        if (h.kind) |k| {
            if (std.mem.startsWith(u8, h.kind_name, "input_")) recognized_inputs += 1;
            const body = try schema.parseBody(arena.allocator(), k, raw[h.len..]);
            try apply(testing.allocator, &with_state, 0, .{ .seq = h.seq, .offset = 0, .body = body });
        } else {
            with_state.last_seq = h.seq;
            with_state.clean_exit = false;
        }
    }

    try testing.expectEqual(base_state.open_turn, with_state.open_turn);
    try testing.expectEqual(base_state.last_turn, with_state.last_turn);
    try testing.expectEqual(base_state.committed, with_state.committed);
    try testing.expectEqual(base_state.interrupted, with_state.interrupted);
    try testing.expectEqual(base_state.last_interrupted, with_state.last_interrupted);
    try testing.expectEqual(base_state.last_compaction_seq, with_state.last_compaction_seq);
    try testing.expectEqual(base_state.compaction_offset, with_state.compaction_offset);
    try testing.expectEqual(@as(usize, 4), recognized_inputs);
}

test "input_accepted, input_delivered, and input_withdrawn plan and apply inside and outside turns without changing turn state" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var out: [3]schema.Body = undefined;

    try plan(&state, &.{
        .{ .input_accepted = .{ .id = 1, .text = "queued" } },
        .{ .input_delivered = .{ .id = 1 } },
        .{ .input_withdrawn = .{ .id = 2 } },
    }, &out);
    for (out, 1..) |body, seq| {
        try apply(testing.allocator, &state, 0, .{ .seq = seq, .offset = 0, .body = body });
    }
    try testing.expectEqual(@as(?u64, null), state.open_turn);
    try testing.expectEqual(@as(u64, 0), state.last_turn);
    try testing.expectEqual(@as(u64, 0), state.committed);
    try testing.expectEqual(@as(u64, 0), state.interrupted);
    try testing.expectEqual(@as(?Interruption, null), state.last_interrupted);
    try testing.expectEqual(@as(u64, 3), state.last_seq);

    try apply(testing.allocator, &state, 0, .{ .seq = 4, .offset = 0, .body = .{ .turn_started = .{ .turn = 1 } } });
    try testing.expectEqual(@as(?u64, 1), state.open_turn);

    try plan(&state, &.{
        .{ .input_accepted = .{ .id = 3, .text = "steer" } },
        .{ .input_delivered = .{ .id = 3 } },
        .{ .input_withdrawn = .{ .id = 4 } },
    }, &out);
    for (out, 5..) |body, seq| {
        try apply(testing.allocator, &state, 0, .{ .seq = seq, .offset = 0, .body = body });
    }
    try testing.expectEqual(@as(?u64, 1), state.open_turn);
    try testing.expectEqual(@as(u64, 1), state.last_turn);
    try testing.expectEqual(@as(u64, 0), state.committed);
    try testing.expectEqual(@as(u64, 0), state.interrupted);
    try testing.expectEqual(@as(?Interruption, null), state.last_interrupted);
    try testing.expectEqual(@as(u64, 7), state.last_seq);
}

/// The inputs a scan of every line finds open, oldest first: each
/// `input_accepted` id that no `input_delivered` or `input_withdrawn` names,
/// as the session's pending-input reader scans for them.
fn scannedOpenInputs(m: *const MemLog, out: *std.ArrayList(OpenInput)) !void {
    for (m.lines.items) |line| {
        if (line.body != .input_accepted) continue;
        const id = line.body.input_accepted.id;
        const settled = for (m.lines.items) |other| switch (other.body) {
            .input_delivered, .input_withdrawn => |ref| if (ref.id == id) break true,
            else => {},
        } else false;
        if (!settled) try out.append(testing.allocator, .{ .id = id, .seq = line.seq, .offset = line.offset });
    }
}

test "the open inputs a resumed state keeps are a scan of the whole log, or unknown after an older fx's snapshot" {
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    var known_resumes: usize = 0;
    for (0..400) |_| {
        var m = MemLog.init();
        defer m.deinit();
        var state: State = .{};
        defer state.deinit(testing.allocator);
        var next_id: u64 = 1;
        var accepted: std.ArrayList(u64) = .empty;
        defer accepted.deinit(testing.allocator);
        for (0..random.uintLessThan(usize, 40)) |_| {
            const event: ?Event = switch (random.uintLessThan(u8, 7)) {
                0, 1 => blk: {
                    // Ids only grow, and may skip, as `recordInputAccepted` gives them.
                    next_id += random.uintLessThan(u64, 3);
                    try accepted.append(testing.allocator, next_id);
                    defer next_id += 1;
                    break :blk .{ .input_accepted = .{ .id = next_id, .text = "queued" } };
                },
                2 => if (accepted.items.len == 0) null else .{ .input_delivered = .{ .id = accepted.items[random.uintLessThan(usize, accepted.items.len)] } },
                3 => if (accepted.items.len == 0) null else .{ .input_withdrawn = .{ .id = accepted.items[random.uintLessThan(usize, accepted.items.len)] } },
                4 => .turn_started,
                5 => .turn_committed,
                else => blk: {
                    // A snapshot of the state so far: this fx's, or an older fx's without the inputs.
                    var encoded: std.ArrayList(u8) = .empty;
                    var written = try state.clone(testing.allocator);
                    defer written.deinit(testing.allocator);
                    if (random.uintLessThan(u8, 3) == 0) written.forgetOpenInputs(testing.allocator);
                    try encodeState(m.arena.allocator(), &encoded, &written);
                    try m.add(.{ .snapshot = .{ .covers_seq = state.last_seq, .state = encoded.items, .compaction_offset = state.compaction_offset } });
                    try apply(testing.allocator, &state, 0, m.lines.items[m.lines.items.len - 1]);
                    break :blk null;
                },
            };
            const one = event orelse continue;
            var out: [1]schema.Body = undefined;
            plan(&state, &.{one}, &out) catch continue;
            try m.add(out[0]);
            try apply(testing.allocator, &state, 0, m.lines.items[m.lines.items.len - 1]);
        }
        var full = try m.fullFold(false);
        defer full.deinit(testing.allocator);
        var resumed = try m.resumeFold();
        defer resumed.deinit(testing.allocator);
        var scanned: std.ArrayList(OpenInput) = .empty;
        defer scanned.deinit(testing.allocator);
        try scannedOpenInputs(&m, &scanned);
        // A full fold always knows them, and they are the scan's.
        try testing.expect(full.inputs_known);
        try testing.expectEqual(scanned.items.len, full.open_inputs.items.len);
        for (scanned.items, full.open_inputs.items) |want, got| try testing.expect(std.meta.eql(want, got));
        // A resume knows them unless it starts at an older fx's snapshot, and then agrees on the rest.
        try testing.expect(resumed.eqlBesideInputs(&full));
        if (resumed.inputs_known) {
            known_resumes += 1;
            try testing.expect(resumed.eql(&full));
        }
    }
    try testing.expect(known_resumes > 100);
}

test "a snapshot whose fold gave up on its open inputs reads, to an fx that does not know that field, as one without them (D114)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var state: State = .{};
    defer state.deinit(testing.allocator);
    try apply(testing.allocator, &state, 0, .{ .seq = 2, .offset = 120, .body = .{ .input_accepted = .{ .id = 2, .text = "a" } } });
    try apply(testing.allocator, &state, 0, .{ .seq = 3, .offset = 190, .body = .{ .input_withdrawn = .{ .id = 9 } } });
    try testing.expect(!state.inputs_known);
    var out: std.ArrayList(u8) = .empty;
    try encodeState(arena.allocator(), &out, &state);
    const marked = try decodeSnapshotState(testing.allocator, arena.allocator(), out.items);
    var with_field = marked.state;
    defer with_field.deinit(testing.allocator);
    try testing.expect(marked.inputs_unknown);
    // What an fx before the field reads: the same object without it.
    const older_text = try std.mem.replaceOwned(u8, arena.allocator(), out.items, ",\"open_inputs_unknown\":true", "");
    try testing.expect(older_text.len < out.items.len);
    const older = try decodeSnapshotState(testing.allocator, arena.allocator(), older_text);
    var without_field = older.state;
    defer without_field.deinit(testing.allocator);
    try testing.expect(!older.inputs_unknown);
    try testing.expect(with_field.eql(&without_field));
}

test "a snapshot without open inputs, as an older fx wrote it, decodes to a state that doesn't know them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const old = "{\"open_turn\":null,\"last_turn\":1,\"committed\":1,\"interrupted\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}";
    const older = try decodeSnapshotState(testing.allocator, arena.allocator(), old);
    var decoded = older.state;
    defer decoded.deinit(testing.allocator);
    try testing.expect(!decoded.inputs_known);
    // Nothing in it says a fold gave up on them, so an open counts them (D114).
    try testing.expect(!older.inputs_unknown);
    // It stays unknown through new accepts, and a snapshot of it says so again,
    // as one this fx gave up on (D114).
    try apply(testing.allocator, &decoded, 0, .{ .seq = 9, .offset = 900, .body = .{ .input_accepted = .{ .id = 9, .text = "later" } } });
    try testing.expect(!decoded.inputs_known);
    var out: std.ArrayList(u8) = .empty;
    try encodeState(arena.allocator(), &out, &decoded);
    try testing.expect(std.mem.find(u8, out.items, "\"open_inputs\":") == null);
    try testing.expect(std.mem.find(u8, out.items, ",\"open_inputs_unknown\":true") != null);
    const again = try decodeSnapshotState(testing.allocator, arena.allocator(), out.items);
    var unknown = again.state;
    defer unknown.deinit(testing.allocator);
    try testing.expect(!unknown.inputs_known and again.inputs_unknown);

    var state: State = .{};
    defer state.deinit(testing.allocator);
    try apply(testing.allocator, &state, 0, .{ .seq = 2, .offset = 120, .body = .{ .input_accepted = .{ .id = 2, .text = "a" } } });
    try apply(testing.allocator, &state, 0, .{ .seq = 3, .offset = 190, .body = .{ .input_accepted = .{ .id = 5, .text = "b" } } });
    try apply(testing.allocator, &state, 0, .{ .seq = 4, .offset = 260, .body = .{ .input_delivered = .{ .id = 2 } } });
    out.clearRetainingCapacity();
    try encodeState(arena.allocator(), &out, &state);
    try testing.expect(std.mem.find(u8, out.items, ",\"open_inputs\":{\"last_id\":5,\"open\":[[5,3,190]]}") != null);
    var round = (try decodeSnapshotState(testing.allocator, arena.allocator(), out.items)).state;
    defer round.deinit(testing.allocator);
    round.last_seq = state.last_seq;
    try testing.expect(round.eql(&state));
    // A settle of an id no line accepted would hide a later accept: the state stops keeping them.
    try apply(testing.allocator, &state, 0, .{ .seq = 5, .offset = 330, .body = .{ .input_withdrawn = .{ .id = 8 } } });
    try testing.expect(!state.inputs_known);
}

test "a snapshot with more continued turns than ended ones, or counts that overflow, is damaged, and the listed count never underflows (D111, RULES S6)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tail = ",\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}";
    for ([_][]const u8{
        "{\"open_turn\":null,\"last_turn\":2,\"committed\":1,\"interrupted\":0,\"continued\":2",
        "{\"open_turn\":null,\"last_turn\":2,\"committed\":18446744073709551615,\"interrupted\":1,\"continued\":0",
    }) |head| {
        const raw = try std.mem.concat(arena.allocator(), u8, &.{ head, tail });
        try testing.expectError(error.BadBody, decodeSnapshotState(testing.allocator, arena.allocator(), raw));
    }
    var decoded = (try decodeSnapshotState(testing.allocator, arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ "{\"open_turn\":null,\"last_turn\":3,\"committed\":2,\"interrupted\":1,\"continued\":3", tail }))).state;
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), decoded.listedTurns());
    const mismatched: State = .{ .committed = 1, .interrupted = 0, .continued = 3 };
    try testing.expectEqual(@as(u64, 0), mismatched.listedTurns());
    const huge: State = .{ .committed = std.math.maxInt(u64), .interrupted = 1 };
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), huge.listedTurns());
}

test "folding past counts at the top of the range saturates instead of crashing (RULES S6)" {
    const max = std.math.maxInt(u64);
    var state: State = .{ .committed = max, .interrupted = max, .continued = max, .last_turn = 1 };
    defer state.deinit(testing.allocator);
    const lines = [_]schema.Body{
        .{ .turn_started = .{ .turn = 2 } },
        .{ .item = .{ .turn = 2, .type = "turn_continued", .data = "{}" } },
        .{ .turn_committed = .{ .turn = 2 } },
        .{ .turn_started = .{ .turn = 3 } },
        .{ .turn_interrupted = .{ .turn = 3, .reason = .crash } },
    };
    for (lines, 0..) |body, i| try apply(testing.allocator, &state, 0, .{ .seq = i + 2, .offset = 0, .body = body, .continues = body == .item });
    try testing.expectEqual(max, state.committed);
    try testing.expectEqual(max, state.interrupted);
    try testing.expectEqual(max, state.continued);
    // The ended turns saturate at the top, and so does the continued count.
    try testing.expectEqual(@as(u64, 0), state.listedTurns());
}

/// The most bytes of a snapshot state `fuzzSnapshotState` reads.
const snapshot_state_buffer_bytes = 1024;

fn fuzzSnapshotState(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [snapshot_state_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const read = decodeSnapshotState(testing.allocator, arena.allocator(), buffer[0..len]) catch |err| switch (err) {
        error.BadBody => return,
        error.OutOfMemory => return err,
    };
    var state = read.state;
    defer state.deinit(testing.allocator);
    // What decodes holds counts a listing can use without crashing (RULES S6).
    const ended = try std.math.add(u64, state.committed, state.interrupted);
    try testing.expect(state.continued <= ended);
    const turns = state.listedTurns();
    try testing.expectEqual(ended - state.continued, turns);
    // And what decodes writes back as a snapshot that decodes to the same counts.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeState(testing.allocator, &out, &state);
    const again = try decodeSnapshotState(testing.allocator, arena.allocator(), out.items);
    var reread = again.state;
    defer reread.deinit(testing.allocator);
    try testing.expect(again.counts_continued);
    try testing.expectEqual(turns, reread.listedTurns());
    // The whole state, not only its counts, survives the round trip.
    try testing.expect(state.eql(&reread));
    // And whatever turns end after it, what fx writes next still reads (RULES S6).
    reread.open_turn_continues = true;
    try apply(testing.allocator, &reread, 0, .{ .seq = 2, .offset = 0, .body = .{ .turn_committed = .{ .turn = 1 } } });
    try apply(testing.allocator, &reread, 0, .{ .seq = 3, .offset = 0, .body = .{ .turn_interrupted = .{ .turn = 2, .reason = .cancel } } });
    out.clearRetainingCapacity();
    try encodeState(testing.allocator, &out, &reread);
    var after = (try decodeSnapshotState(testing.allocator, arena.allocator(), out.items)).state;
    defer after.deinit(testing.allocator);
}

test "a snapshot state decodes or is refused on fuzzed bytes" {
    try testing.fuzz({}, fuzzSnapshotState, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_snapshot_state.*) });
}

test "every saved input of the snapshot_state fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("testing_corpus.zig").expectSavedSlicesWithin(@import("build_options").fuzz_corpus_snapshot_state, snapshot_state_buffer_bytes);
}

test "a snapshot whose last turn has no next number is damaged, and no turn starts past it (RULES S6)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tail = ",\"committed\":0,\"interrupted\":0,\"continued\":0,\"last_interrupted\":null,\"children\":[],\"last_compaction_seq\":null,\"compaction_offset\":null}";
    const raw = try std.mem.concat(arena.allocator(), u8, &.{ "{\"open_turn\":null,\"last_turn\":18446744073709551615", tail });
    try testing.expectError(error.BadBody, decodeSnapshotState(testing.allocator, arena.allocator(), raw));
    const top: State = .{ .last_turn = std.math.maxInt(u64) };
    var out: [1]schema.Body = undefined;
    try testing.expectError(error.InvalidTransition, plan(&top, &.{.turn_started}, &out));
}

test "plan starts a turn at the largest number a reader accepts, and none after it (RULES S6)" {
    var out: [1]schema.Body = undefined;
    const below: State = .{ .last_turn = schema.max_turn - 1 };
    try plan(&below, &.{.turn_started}, &out);
    try testing.expectEqual(schema.max_turn, out[0].turn_started.turn);
    const top: State = .{ .last_turn = schema.max_turn };
    try testing.expectError(error.InvalidTransition, plan(&top, &.{.turn_started}, &out));
}

test "a turn's end at the top of the ended count changes nothing, so the next snapshot still reads (RULES S6)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const max = std.math.maxInt(u64);
    for ([_]struct { committed: u64, want_committed: u64, want_continued: u64 }{
        // At the top: nothing moves.
        .{ .committed = max - 1, .want_committed = max - 1, .want_continued = 0 },
        // One below it: the end and its continuation count.
        .{ .committed = max - 2, .want_committed = max - 1, .want_continued = 1 },
    }) |case| {
        var state: State = .{ .open_turn = 2, .open_turn_continues = true, .last_turn = 2, .committed = case.committed, .interrupted = 1 };
        defer state.deinit(testing.allocator);
        try apply(testing.allocator, &state, 0, .{ .seq = 9, .offset = 0, .body = .{ .turn_committed = .{ .turn = 2 } } });
        try testing.expectEqual(case.want_committed, state.committed);
        try testing.expectEqual(case.want_continued, state.continued);
        try testing.expect(!state.open_turn_continues);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        try encodeState(testing.allocator, &out, &state);
        var reread = (try decodeSnapshotState(testing.allocator, arena.allocator(), out.items)).state;
        defer reread.deinit(testing.allocator);
        // The line's own position gives these, not the snapshot (`encodeState`).
        reread.last_seq = state.last_seq;
        reread.clean_exit = state.clean_exit;
        try testing.expect(state.eql(&reread));
    }
}
