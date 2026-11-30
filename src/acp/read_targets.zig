//! The saved-output target of each `read_tool_result` row in a saved session,
//! for the history pages. The restore reads the log once and hands each tool
//! call and result to `ReadTargets` (`session_adapter.ToolSink`). A read row
//! gets the target a whole load shows: the label of the latest save of the
//! handle it reads, as of the row's own place in the log. Older pages look the
//! target up here, and the newest page's titles go out after the restore.
//!
//! The index keeps only what a label needs: a call's label until its result
//! arrives, each saved handle's latest label, and each read row's target and
//! title. It keeps no call arguments. A later save of a handle replaces its
//! label, so a read after a later save gets that save's label, as a whole load
//! does. Live turns written after the restore are not in the index.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/shared/types.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const session_event = @import("../core/session/session_event.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tooling_presentation = @import("../core/tooling/tool_presentation.zig");
const read_result_presentation = @import("../core/tooling/read_tool_result_presentation.zig");
const runtime_tool_presentation = @import("../core/agent/runtime/tool_presentation.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");

/// Bytes the index may hold, the cap of R3.7. A save or a read row past it is
/// dropped, with a trace line that names what was dropped.
pub const default_max_bytes: usize = 8 << 20;

pub const ReadTargets = struct {
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []u8,
    max_bytes: usize = default_max_bytes,
    /// Bytes the index holds.
    used: usize = 0,
    /// Each call that saves output and waits for its result, by call id, with
    /// the label its output gets. A result takes its entry out.
    pending: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Each saved output handle's label, from its latest save so far.
    labels: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Each read row, by call id.
    rows: std.StringHashMapUnmanaged(Row) = .empty,

    const Row = struct {
        offset: u64,
        /// What the row reads: null when no earlier output is named.
        target: ?[]u8,
        /// The row's title for `target`, as the history sends it.
        title: []u8,
    };

    /// A read row and its title, for the title updates.
    pub const Title = struct {
        id: []const u8,
        title: []const u8,
    };

    /// Owns its copies. Free with `deinit`.
    pub fn init(alloc: Allocator, registry: tool_dispatch.Registry, workspace_root: []const u8) !ReadTargets {
        return .{
            .alloc = alloc,
            .registry = registry,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    pub fn deinit(self: *ReadTargets) void {
        freeStrings(self.alloc, &self.pending);
        freeStrings(self.alloc, &self.labels);
        var rows = self.rows.iterator();
        while (rows.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            if (entry.value_ptr.target) |target| self.alloc.free(target);
            self.alloc.free(entry.value_ptr.title);
        }
        self.rows.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
    }

    /// How many read rows and labels the index holds, for the trace line.
    pub fn counts(self: *const ReadTargets) struct { rows: usize, labels: usize } {
        return .{ .rows = self.rows.count(), .labels = self.labels.count() };
    }

    /// The sink the restore hands its tool pieces to. The index must not move
    /// while the sink is in use.
    pub fn toolSink(self: *ReadTargets) session_adapter.ToolSink {
        return .{ .context = self, .piece_fn = piece };
    }

    fn piece(context: *anyopaque, offset: u64, value: session_adapter.ToolPiece) anyerror!void {
        const self: *ReadTargets = @ptrCast(@alignCast(context));
        switch (value) {
            .call => |call| try self.onCall(offset, call),
            .result => |result| try self.onResult(result),
        }
    }

    /// `ReplayedSavedOutputSources.find`, so `readToolResultDisplayTarget`
    /// resolves a handle the way a whole load does.
    pub fn find(self: *const ReadTargets, _: Allocator, handle: []const u8) error{}!?[]const u8 {
        return self.labels.get(handle);
    }

    /// The target of the read row `call_id`: `some(null)` for a row that names
    /// no earlier output, null when the index has no such row.
    pub fn targetOf(self: *const ReadTargets, call_id: []const u8) ?(?[]const u8) {
        const row = self.rows.get(call_id) orelse return null;
        const target: ?[]const u8 = row.target;
        return target;
    }

    /// Every read row at or after `offset` and, when `until` is set, before it,
    /// with its title. The caller frees the slice; the strings are borrowed from
    /// the index.
    pub fn titlesFrom(self: *const ReadTargets, alloc: Allocator, offset: u64, until: ?u64) ![]Title {
        var out: std.ArrayList(Title) = .empty;
        errdefer out.deinit(alloc);
        var rows = self.rows.iterator();
        while (rows.next()) |entry| {
            if (entry.value_ptr.offset < offset) continue;
            if (until) |end| if (entry.value_ptr.offset >= end) continue;
            try out.append(alloc, .{ .id = entry.key_ptr.*, .title = entry.value_ptr.title });
        }
        return out.toOwnedSlice(alloc);
    }

    fn onCall(self: *ReadTargets, offset: u64, call: session_event.ConversationToolCall) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var read: types.ToolCall = .{ .id = call.call_id, .name = call.tool_name, .arguments_json = call.arguments_json };
        if (try tooling_presentation.savedOutputSourceLabel(arena, self.registry, self.workspace_root, read)) |label| {
            try self.putPending(call.call_id, label);
        }
        const spec = self.registry.lookup(call.tool_name) orelse return;
        if (spec.executor_kind != .read_tool_result) return;
        const target = try runtime_tool_presentation.readToolResultDisplayTarget(arena, self.registry, read, self);
        read.resolved_display_target = target;
        const title = tool_call_presentation.describeToolCall(self.registry, arena, read, null).title;
        try self.putRow(call.call_id, offset, target, title);
    }

    fn onResult(self: *ReadTargets, result: session_event.ConversationToolResult) !void {
        const entry = self.pending.fetchRemove(result.call_id) orelse return;
        self.used -= entry.key.len + entry.value.len;
        self.alloc.free(entry.key);
        defer self.alloc.free(entry.value);
        // The handles `ReplayedSavedOutputSources.record` keeps for a result.
        const handles = [_]?[]const u8{ result.artifact_ref, result.tool_image_handle, result.command_replay_ref };
        for (handles) |maybe_handle| {
            const handle = maybe_handle orelse continue;
            try self.putLabel(handle, entry.value);
        }
    }

    /// Accounts `bytes` against the cap, or traces the drop and returns false.
    fn reserve(self: *ReadTargets, bytes: usize, kind: []const u8) bool {
        if (self.used + bytes <= self.max_bytes) {
            self.used += bytes;
            return true;
        }
        debug_trace.logf("acp", "event=history_read_targets_dropped kind={s} bytes={d} used={d} cap={d} reason=index_cap", .{ kind, bytes, self.used, self.max_bytes });
        return false;
    }

    fn putPending(self: *ReadTargets, id: []const u8, label: []const u8) !void {
        if (self.pending.getPtr(id)) |existing| {
            const owned = try self.alloc.dupe(u8, label);
            self.used = self.used - existing.len + owned.len;
            self.alloc.free(existing.*);
            existing.* = owned;
            return;
        }
        if (!self.reserve(id.len + label.len, "call label")) return;
        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        try self.pending.put(self.alloc, owned_id, owned_label);
    }

    fn putLabel(self: *ReadTargets, handle: []const u8, label: []const u8) !void {
        if (self.labels.getPtr(handle)) |existing| {
            const owned = try self.alloc.dupe(u8, label);
            self.used = self.used - existing.len + owned.len;
            self.alloc.free(existing.*);
            existing.* = owned;
            return;
        }
        if (!self.reserve(handle.len + label.len, "saved output label")) return;
        const owned_handle = try self.alloc.dupe(u8, handle);
        errdefer self.alloc.free(owned_handle);
        const owned_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(owned_label);
        try self.labels.put(self.alloc, owned_handle, owned_label);
    }

    fn putRow(self: *ReadTargets, id: []const u8, offset: u64, target: ?[]const u8, title: []const u8) !void {
        const bytes = targetLen(target) + title.len;
        if (self.rows.getPtr(id)) |existing| {
            const owned_target: ?[]u8 = if (target) |text| try self.alloc.dupe(u8, text) else null;
            errdefer if (owned_target) |text| self.alloc.free(text);
            const owned_title = try self.alloc.dupe(u8, title);
            errdefer self.alloc.free(owned_title);
            self.used = self.used - (targetLen(existing.target) + existing.title.len) + bytes;
            if (existing.target) |old| self.alloc.free(old);
            self.alloc.free(existing.title);
            existing.* = .{ .offset = offset, .target = owned_target, .title = owned_title };
            return;
        }
        // Reserve before copying, so a row the cap drops allocates nothing to free.
        if (!self.reserve(id.len + bytes, "read row")) return;
        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        const owned_target: ?[]u8 = if (target) |text| try self.alloc.dupe(u8, text) else null;
        errdefer if (owned_target) |text| self.alloc.free(text);
        const owned_title = try self.alloc.dupe(u8, title);
        errdefer self.alloc.free(owned_title);
        try self.rows.put(self.alloc, owned_id, .{ .offset = offset, .target = owned_target, .title = owned_title });
    }
};

/// The bytes a row's target takes, zero for none.
fn targetLen(target: ?[]const u8) usize {
    const text = target orelse return 0;
    return text.len;
}

/// Frees every key and value of a map of owned strings.
fn freeStrings(alloc: Allocator, map: *std.StringHashMapUnmanaged([]u8)) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        alloc.free(entry.key_ptr.*);
        alloc.free(entry.value_ptr.*);
    }
    map.deinit(alloc);
}

const testing = std.testing;
const builtin_tools = @import("../builtins/tools.zig");

fn testResult(call_id: []const u8, handle: []const u8) session_event.ConversationToolResult {
    return .{
        .call_id = call_id,
        .tool_name = "",
        .status = .success,
        .artifact_ref = handle,
        .stored_bytes = 0,
        .completeness = .complete,
    };
}

fn testCall(call_id: []const u8, tool_name: []const u8, arguments_json: []const u8) session_event.ConversationToolCall {
    return .{ .call_id = call_id, .tool_name = tool_name, .arguments_json = arguments_json };
}

test "a read row names the latest save of its handle before it, as a whole load does" {
    var targets = try ReadTargets.init(testing.allocator, builtin_tools.advertisement_set.registry, "/workspace");
    defer targets.deinit();
    const sink = targets.toolSink();
    const registry = builtin_tools.advertisement_set.registry;

    // A read saves H, a read names H, a second read saves the same H again, and a read names H again.
    try sink.piece(10, .{ .call = testCall("save-a", "read_file", "{\"path\":\"a.zig\"}") });
    try sink.piece(11, .{ .result = testResult("save-a", "result-same.txt") });
    try sink.piece(20, .{ .call = testCall("read-1", "read_tool_result", "{\"handle\":\"result-same.txt\"}") });
    try sink.piece(30, .{ .call = testCall("save-b", "read_file", "{\"path\":\"b.zig\"}") });
    try sink.piece(31, .{ .result = testResult("save-b", "result-same.txt") });
    try sink.piece(40, .{ .call = testCall("read-2", "read_tool_result", "{\"handle\":\"result-same.txt\"}") });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const save_a_label = (try tooling_presentation.savedOutputSourceLabel(arena, registry, "/workspace", .{
        .id = "save-a",
        .name = "read_file",
        .arguments_json = "{\"path\":\"a.zig\"}",
    })).?;
    const save_b_label = (try tooling_presentation.savedOutputSourceLabel(arena, registry, "/workspace", .{
        .id = "save-b",
        .name = "read_file",
        .arguments_json = "{\"path\":\"b.zig\"}",
    })).?;
    const expected_a = (try read_result_presentation.displayTarget(arena, "{\"handle\":\"result-same.txt\"}", save_a_label)).?;
    const expected_b = (try read_result_presentation.displayTarget(arena, "{\"handle\":\"result-same.txt\"}", save_b_label)).?;
    const first = (targets.targetOf("read-1") orelse return error.TestMissingRow).?;
    const second = (targets.targetOf("read-2") orelse return error.TestMissingRow).?;
    try testing.expectEqualStrings(expected_a, first);
    try testing.expectEqualStrings(expected_b, second);
}

test "a read row with no earlier save names no target, and a result with no call is ignored" {
    var targets = try ReadTargets.init(testing.allocator, builtin_tools.advertisement_set.registry, "/workspace");
    defer targets.deinit();
    const sink = targets.toolSink();
    try sink.piece(5, .{ .result = testResult("orphan", "result-orphan.txt") });
    try sink.piece(10, .{ .call = testCall("read-0", "read_tool_result", "{\"handle\":\"result-unknown.txt\"}") });
    const found = targets.targetOf("read-0") orelse return error.TestMissingRow;
    try testing.expect(found == null);
    try testing.expect(targets.targetOf("orphan") == null);
}

test "titles from an offset cover the read rows at or after it, with the title a whole load shows" {
    var targets = try ReadTargets.init(testing.allocator, builtin_tools.advertisement_set.registry, "/workspace");
    defer targets.deinit();
    const sink = targets.toolSink();
    try sink.piece(10, .{ .call = testCall("save-a", "read_file", "{\"path\":\"a.zig\"}") });
    try sink.piece(11, .{ .result = testResult("save-a", "result-same.txt") });
    try sink.piece(20, .{ .call = testCall("read-1", "read_tool_result", "{\"handle\":\"result-same.txt\"}") });
    try sink.piece(40, .{ .call = testCall("read-2", "read_tool_result", "{\"handle\":\"result-same.txt\"}") });

    const titles = try targets.titlesFrom(testing.allocator, 30, null);
    defer testing.allocator.free(titles);
    try testing.expectEqual(@as(usize, 1), titles.len);
    try testing.expectEqualStrings("read-2", titles[0].id);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = builtin_tools.advertisement_set.registry;
    var call: types.ToolCall = .{ .id = "read-2", .name = "read_tool_result", .arguments_json = "{\"handle\":\"result-same.txt\"}" };
    call.resolved_display_target = targets.targetOf("read-2").?;
    const expected = tool_call_presentation.describeToolCall(registry, arena, call, null).title;
    try testing.expectEqualStrings(expected, titles[0].title);
}

test "the index holds no more than its cap: with no room, a save and a read row are dropped" {
    var targets = try ReadTargets.init(testing.allocator, builtin_tools.advertisement_set.registry, "/workspace");
    defer targets.deinit();
    targets.max_bytes = 0;
    const sink = targets.toolSink();
    try sink.piece(10, .{ .call = testCall("save-a", "read_file", "{\"path\":\"a.zig\"}") });
    try sink.piece(11, .{ .result = testResult("save-a", "result-first.txt") });
    try sink.piece(20, .{ .call = testCall("read-1", "read_tool_result", "{\"handle\":\"result-first.txt\"}") });
    try testing.expectEqual(@as(usize, 0), targets.used);
    try testing.expect(targets.targetOf("read-1") == null);
}
