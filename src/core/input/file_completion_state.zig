const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const file_index = @import("../workspace/file_index.zig");
const file_picker_path = @import("file_picker_path.zig");
const list_window = @import("../shared/list_window.zig");

pub const capacity = 32;
pub const Status = enum { loading, ready, empty, unavailable, stale };

/// All paths and spans have independent owned storage. Moving Rows does not
/// invalidate its slices; no result borrows an index generation or producer stack.
pub const Rows = struct {
    results: []file_index.SearchResult,
    paths: []u8,
    spans: []file_index.MatchSpan,

    pub fn copy(alloc: std.mem.Allocator, source: []const file_index.SearchResult) !Rows {
        if (source.len > capacity) return error.NoSpaceLeft;
        var path_bytes: usize = 0;
        var span_count: usize = 0;
        for (source) |item| {
            if (item.path.len > file_index.max_path_len or item.matched_spans.len > file_index.max_path_len) return error.NoSpaceLeft;
            path_bytes += item.path.len;
            span_count += item.matched_spans.len;
        }
        const results = try alloc.alloc(file_index.SearchResult, source.len);
        errdefer alloc.free(results);
        const paths = try alloc.alloc(u8, path_bytes);
        errdefer alloc.free(paths);
        const spans = try alloc.alloc(file_index.MatchSpan, span_count);
        errdefer alloc.free(spans);
        var path_offset: usize = 0;
        var span_offset: usize = 0;
        for (source, results) |item, *result| {
            const path = paths[path_offset..][0..item.path.len];
            const matches = spans[span_offset..][0..item.matched_spans.len];
            @memcpy(path, item.path);
            @memcpy(matches, item.matched_spans);
            result.* = .{ .path = path, .kind = item.kind, .matched_spans = matches };
            path_offset += path.len;
            span_offset += matches.len;
        }
        return .{ .results = results, .paths = paths, .spans = spans };
    }

    pub fn deinit(self: *Rows, alloc: std.mem.Allocator) void {
        alloc.free(self.results);
        alloc.free(self.paths);
        alloc.free(self.spans);
        self.* = undefined;
    }
};

const Snapshot = struct {
    id: u64,
    episode: u64,
    status: Status,
    rows: ?Rows = null,

    fn items(self: *const Snapshot) []const file_index.SearchResult {
        return if (self.rows) |rows| rows.results else &.{};
    }

    fn deinit(self: *Snapshot, alloc: std.mem.Allocator) void {
        if (self.rows) |*rows| rows.deinit(alloc);
        self.* = undefined;
    }
};

pub const Receipt = struct {
    episode: u64,
    revision: u64,
    selected: ?usize,
    window_start: usize,
    /// File rows the frame painted. The render runtime sets it from the
    /// committed frame.
    visible_rows: u16 = list_window.default_max_picker_rows,
};

pub const View = struct {
    items: []const file_index.SearchResult = &.{},
    status: Status = .loading,
    receipt: ?Receipt = null,
};

/// The row the highlight is on, kept as a value while a frame shows no rows.
const HeldRow = struct {
    path: [file_index.max_path_len]u8,
    len: usize,
    kind: file_index.CandidateKind,

    /// `Rows.copy` holds every row's path to `file_index.max_path_len`.
    fn of(row: file_index.SearchResult) HeldRow {
        var held: HeldRow = .{ .path = undefined, .len = row.path.len, .kind = row.kind };
        @memcpy(held.path[0..row.path.len], row.path);
        return held;
    }
};

pub const State = struct {
    active: bool = false,
    indexed: bool = true,
    scope_epoch: u64 = 0,
    episode: u64 = 1,
    next_revision: u64 = 1,
    raw_query: [2 * file_index.max_path_len + 2]u8 = undefined,
    raw_len: usize = 0,
    lookup_query: [file_index.max_path_len]u8 = undefined,
    lookup_len: ?usize = null,
    at_offset: usize = 0,
    token_start: usize = 0,
    replace_end: usize = 0,
    quoted: bool = false,
    source: ?file_index.ReadableRevision = null,
    lookup_dirty: bool = true,
    directory_request: ?u64 = null,
    /// The folder lookup found no folder for this exact lookup, so the file
    /// index answers it. Any other lookup or scope starts without it.
    folder_missing: bool = false,
    refresh_requested: bool = false,
    trusted: bool = false,
    selection_missing: bool = false,
    /// File rows the last acknowledged frame painted; navigation scrolls the
    /// window the user sees.
    visible_rows: u16 = list_window.default_max_picker_rows,
    prepared: ?Snapshot = null,
    presented: ?Snapshot = null,
    /// The highlighted row of the last rows a frame showed, while the frames
    /// since show none, such as a folder that lists again, so the highlight
    /// finds the same path among the rows that come next. It belongs to the
    /// episode it was kept in.
    held: ?HeldRow = null,

    pub fn initInto(self: *State) void {
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "raw_query") or
                std.mem.eql(u8, field_name, "lookup_query")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        if (self.prepared) |*value| value.deinit(alloc);
        if (self.presented) |*value| value.deinit(alloc);
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }

    pub fn invalidate(self: *State) void {
        self.episode +%= 1;
        self.held = null;
        self.active = false;
        self.trusted = false;
        self.source = null;
        self.lookup_dirty = true;
        self.directory_request = null;
        self.folder_missing = false;
        self.refresh_requested = false;
        self.selection_missing = false;
    }

    /// The draft this binding belongs to leaves the composer
    /// (`picker_state.State.takeDraft`). Its folder request ends with it, so
    /// the binding lists again when the draft comes back, and it keeps its
    /// rows, so its highlight finds the same path among the new ones, also
    /// after a frame showed the folder still listing (`held`). No row is
    /// accepted until a frame shows the new rows.
    pub fn park(self: *State) void {
        self.directory_request = null;
        self.lookup_dirty = true;
        self.trusted = false;
    }

    pub fn searchesIndex(self: *const State) bool {
        return self.indexed or self.folder_missing;
    }

    /// What the picker says when its lookup is unavailable: the file index
    /// answers an index search, including one for a missing folder.
    pub fn unavailableNotice(self: *const State) []const u8 {
        return if (self.searchesIndex())
            "Files unavailable. enter to retry; esc to dismiss."
        else
            "Directory unavailable. enter to retry; esc to dismiss.";
    }

    /// The pending folder lookup ended with no folder: search the index instead.
    pub fn markFolderMissing(self: *State) void {
        self.directory_request = null;
        self.folder_missing = true;
        self.lookup_dirty = true;
    }

    pub fn distrust(self: *State) void {
        self.trusted = false;
    }

    /// Reconciles owned binding state without I/O. Oversized queries cannot acquire
    /// results; their bounded prefix is retained only to avoid repeated failures.
    pub fn reconcile(self: *State, query: ?file_picker_path.Query, scope_epoch: u64, indexed: bool) bool {
        const q = query orelse {
            if (!self.active) return false;
            self.invalidate();
            return true;
        };
        const kept = @min(q.query.len, self.raw_query.len);
        if (self.active and self.scope_epoch == scope_epoch and self.indexed == indexed and
            self.at_offset == q.at_offset and self.token_start == q.token_start and
            self.replace_end == q.replace_end and self.quoted == q.quoted and
            self.raw_len == q.query.len and std.mem.eql(u8, self.raw_query[0..kept], q.query[0..kept])) return false;
        var decoded_storage: [file_index.max_path_len]u8 = undefined;
        const decoded = q.decoded_query(&decoded_storage) catch null;
        const lookup = if (decoded) |bytes| if (bytes.len <= self.lookup_query.len) bytes else null else null;
        const same_lookup = self.active and self.directory_request == null and self.scope_epoch == scope_epoch and self.indexed == indexed and
            self.lookup_len != null and lookup != null and std.mem.eql(u8, self.lookup_query[0..self.lookup_len.?], lookup.?);
        self.directory_request = null;
        self.refresh_requested = self.refresh_requested or !self.active or self.indexed != indexed or self.scope_epoch != scope_epoch;
        self.episode +%= 1;
        self.held = null;
        self.active = true;
        self.indexed = indexed;
        self.scope_epoch = scope_epoch;
        @memcpy(self.raw_query[0..kept], q.query[0..kept]);
        self.raw_len = q.query.len;
        self.at_offset = q.at_offset;
        self.token_start = q.token_start;
        self.replace_end = q.replace_end;
        self.quoted = q.quoted;
        self.trusted = false;
        self.selection_missing = false;
        self.lookup_len = if (lookup) |bytes| bytes.len else null;
        if (lookup) |bytes| @memcpy(self.lookup_query[0..bytes.len], bytes);
        if (same_lookup and !self.lookup_dirty) {
            // Reuse bytes for another occurrence, never its old presentation
            // authority. Ownership moves into the unacknowledged slot.
            if (self.prepared == null) {
                self.prepared = self.presented;
                self.presented = null;
            }
            if (self.prepared) |*value| {
                value.episode = self.episode;
                value.id = self.next_revision;
                self.next_revision +%= 1;
            }
        } else {
            self.lookup_dirty = true;
            self.folder_missing = false;
            self.source = null;
        }
        return true;
    }

    pub fn needsLookup(self: *const State, source: file_index.ReadableRevision) bool {
        return self.active and (self.lookup_dirty or self.source == null or !std.meta.eql(self.source.?, source));
    }

    /// Takes ownership of rows. A producer may stage data but cannot acknowledge
    /// presentation. Replacing prepared output never changes acceptance authority.
    pub fn stage(self: *State, alloc: std.mem.Allocator, source: file_index.ReadableRevision, status: Status, rows: ?Rows) void {
        if (self.prepared) |*old| old.deinit(alloc);
        self.prepared = .{ .id = self.next_revision, .episode = self.episode, .status = status, .rows = rows };
        self.next_revision +%= 1;
        self.source = source;
        self.lookup_dirty = false;
    }

    fn current(self: *const State) ?*const Snapshot {
        if (!self.active) return null;
        if (self.presented) |*value| if (value.episode == self.episode) return value;
        return null;
    }

    pub fn selected(self: *const State, index: usize) ?file_index.SearchResult {
        if (!self.trusted or self.selection_missing) return null;
        const value = self.current() orelse return null;
        if (value.status != .ready or index >= value.items().len) return null;
        return value.items()[index];
    }

    pub fn acceptedEmpty(self: *const State) bool {
        const value = self.current() orelse return false;
        return self.trusted and !self.selection_missing and value.status == .empty;
    }

    pub fn retry(self: *State) void {
        self.lookup_dirty = true;
        self.refresh_requested = true;
    }

    pub fn rejectSelection(self: *State) void {
        self.selection_missing = true;
    }

    pub fn navigate(self: *State, index: *usize, window: *usize, delta: i32) void {
        if (!self.trusted) return;
        const value = self.current() orelse return;
        const count = value.items().len;
        if (count == 0) return;
        if (self.selection_missing) {
            index.* = if (delta < 0) count - 1 else 0;
            window.* = 0;
            self.selection_missing = false;
        } else list_window.advanceSelectionWithin(index, window, count, delta, self.visible_rows);
    }

    pub fn view(self: *const State, index: usize, window: usize) View {
        if (!self.active) return .{};
        const current_rows = self.current();
        const value = if (self.prepared) |*ready|
            if (ready.episode == self.episode) ready else current_rows orelse return .{}
        else
            current_rows orelse return .{};
        var selected_index: ?usize = if (!self.selection_missing and value.items().len > 0) 0 else null;
        const shown: []const file_index.SearchResult = if (current_rows) |old| old.items() else &.{};
        if (shown.len > 0) {
            selected_index = null;
            if (!self.selection_missing and index < shown.len) {
                const choice = shown[index];
                selected_index = rowIndex(value.items(), choice.path, choice.kind);
            }
        } else if (self.held) |*held| {
            selected_index = if (self.selection_missing) null else rowIndex(value.items(), held.path[0..held.len], held.kind);
        }
        return .{
            .items = value.items(),
            .status = if ((value.status == .ready and selected_index == null) or
                (value.status == .empty and self.selection_missing)) .stale else value.status,
            .receipt = .{ .episode = self.episode, .revision = value.id, .selected = selected_index, .window_start = window },
        };
    }

    /// No-fail acknowledgement of the exact captured, visibly committed rowset.
    pub fn acknowledge(self: *State, alloc: std.mem.Allocator, receipt: Receipt, index: *usize, window: *usize) void {
        if (!self.active or receipt.episode != self.episode) return;
        if (self.prepared) |ready| {
            if (ready.id == receipt.revision and ready.episode == receipt.episode) {
                if (self.presented) |*old| {
                    if (ready.items().len == 0) self.holdHighlight(old, index.*);
                    old.deinit(alloc);
                }
                self.presented = ready;
                self.prepared = null;
            }
        }
        const value = self.current() orelse return;
        if (value.id != receipt.revision) return;
        if (value.items().len > 0) self.held = null;
        self.selection_missing = self.selection_missing or (receipt.selected == null and value.items().len > 0);
        index.* = receipt.selected orelse 0;
        window.* = receipt.window_start;
        self.visible_rows = receipt.visible_rows;
        self.trusted = true;
    }

    /// A frame is about to show no rows in place of `shown`: keeps the row
    /// the highlight is on in `shown`, when the highlight is on one of this
    /// episode's rows. Rows shown since then would have replaced it.
    fn holdHighlight(self: *State, shown: *const Snapshot, index: usize) void {
        if (shown.episode != self.episode or shown.items().len == 0) return;
        self.held = if (!self.selection_missing and index < shown.items().len) HeldRow.of(shown.items()[index]) else null;
    }
};

fn rowIndex(rows: []const file_index.SearchResult, path: []const u8, kind: file_index.CandidateKind) ?usize {
    for (rows, 0..) |row, i| {
        if (row.kind == kind and std.mem.eql(u8, row.path, path)) return i;
    }
    return null;
}

test "file completion deinit restores every defined field for reuse" {
    var state: State = .{};
    state.active = true;
    state.indexed = false;
    state.episode = 47;
    state.next_revision = 81;
    state.lookup_len = 3;
    state.raw_len = 5;
    state.trusted = true;
    state.refresh_requested = true;
    state.selection_missing = true;
    state.deinit(std.testing.allocator);
    const state_info = @typeInfo(State).@"struct";
    inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
        if (comptime std.mem.eql(u8, field_name, "raw_query") or std.mem.eql(u8, field_name, "lookup_query")) continue;
        try std.testing.expectEqualDeep(field_attrs.defaultValue(field_type).?, @field(state, field_name));
    }
    state.deinit(std.testing.allocator);
}

test "an unavailable missing-folder search says the files are unavailable" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    _ = state.reconcile(file_picker_path.query_at("@core/x", "@core/x".len).?, 1, false);
    try std.testing.expectEqualStrings("Directory unavailable. enter to retry; esc to dismiss.", state.unavailableNotice());
    state.markFolderMissing();
    try std.testing.expectEqualStrings("Files unavailable. enter to retry; esc to dismiss.", state.unavailableNotice());
}

test "file completion searches the index for a missing folder only within that lookup" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const missing = file_picker_path.query_at("@core/x", "@core/x".len).?;
    _ = state.reconcile(missing, 1, false);
    try std.testing.expect(!state.searchesIndex());
    state.directory_request = 4;
    state.markFolderMissing();
    try std.testing.expect(state.searchesIndex());
    try std.testing.expectEqual(@as(?u64, null), state.directory_request);
    try std.testing.expect(state.lookup_dirty);
    try std.testing.expect(!state.reconcile(missing, 1, false));
    try std.testing.expect(state.searchesIndex());

    _ = state.reconcile(file_picker_path.query_at("@src/", "@src/".len).?, 1, false);
    try std.testing.expect(!state.searchesIndex());

    _ = state.reconcile(missing, 1, false);
    state.markFolderMissing();
    _ = state.reconcile(missing, 2, false);
    try std.testing.expect(!state.searchesIndex());

    state.markFolderMissing();
    state.invalidate();
    try std.testing.expect(!state.searchesIndex());
}

test "file picker navigation scrolls within the rows the last frame painted" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const q = file_picker_path.query_at("@./", 3).?;
    _ = state.reconcile(q, 1, false);
    var items: [30]file_index.SearchResult = undefined;
    var names: [30][16]u8 = undefined;
    for (&items, &names, 0..) |*item, *name, i| {
        item.* = .{ .path = try std.mem.print(name, "./{d:0>2}.txt", .{i}), .kind = .file, .matched_spans = &.{} };
    }
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &items));
    var index: usize = 0;
    var window: usize = 0;
    var receipt = state.view(index, window).receipt.?;
    receipt.visible_rows = 6;
    state.acknowledge(alloc, receipt, &index, &window);
    for (0..7) |_| state.navigate(&index, &window, 1);
    try std.testing.expectEqual(@as(usize, 2), window);
    // Moving back up keeps the window until the selection reaches its top.
    for (0..5) |_| state.navigate(&index, &window, -1);
    try std.testing.expectEqual(@as(usize, 2), window);
    state.navigate(&index, &window, -1);
    try std.testing.expectEqual(@as(usize, 1), window);

    receipt = state.view(index, window).receipt.?;
    receipt.visible_rows = 10;
    state.acknowledge(alloc, receipt, &index, &window);
    for (0..8) |_| state.navigate(&index, &window, 1);
    try std.testing.expectEqual(@as(usize, 9), index);
    try std.testing.expectEqual(@as(usize, 1), window);
}

test "file picker prepared rows cannot replace presented identity before acknowledgement" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const q = file_picker_path.query_at("@./", 3).?;
    _ = state.reconcile(q, 1, false);
    const first = [_]file_index.SearchResult{
        .{ .path = "./b.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./c.txt", .kind = .file, .matched_spans = &.{} },
    };
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &first));
    var index: usize = 0;
    var window: usize = 0;
    try std.testing.expect(state.selected(index) == null);
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.navigate(&index, &window, 1);
    const next = [_]file_index.SearchResult{.{ .path = "./a.txt", .kind = .file, .matched_spans = &.{} }} ++ first;
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &next));
    try std.testing.expectEqualStrings("./c.txt", state.selected(index).?.path);
    const receipt = state.view(index, window).receipt.?;
    try std.testing.expectEqual(@as(?usize, 2), receipt.selected);
    state.distrust();
    try std.testing.expect(state.selected(index) == null);
    state.acknowledge(alloc, receipt, &index, &window);
    try std.testing.expectEqualStrings("./c.txt", state.selected(index).?.path);
    state.invalidate();
    _ = state.reconcile(q, 1, false);
    state.acknowledge(alloc, receipt, &index, &window);
    try std.testing.expect(state.selected(index) == null);
}

fn checkRowsAllocationFailures(alloc: std.mem.Allocator) !void {
    const spans = [_]file_index.MatchSpan{.{ .byte_start = 0, .byte_end = 1 }};
    var rows = try Rows.copy(alloc, &.{.{ .path = "entry", .kind = .file, .matched_spans = &spans }});
    defer rows.deinit(alloc);
}

test "file picker owned rows clean partial allocations" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkRowsAllocationFailures, .{});
}

test "file picker missing selection requires navigation and retry never acknowledges" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    _ = state.reconcile(file_picker_path.query_at("@.", 2), 0, false);
    const a = [_]file_index.SearchResult{.{ .path = "./a", .kind = .file, .matched_spans = &.{} }};
    const b = [_]file_index.SearchResult{.{ .path = "./b", .kind = .file, .matched_spans = &.{} }};
    var index: usize = 0;
    var window: usize = 0;
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &a));
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &b));
    const view = state.view(index, window);
    try std.testing.expectEqual(Status.stale, view.status);
    try std.testing.expectEqualStrings("./a", state.selected(index).?.path);
    state.acknowledge(alloc, view.receipt.?, &index, &window);
    try std.testing.expect(state.selected(index) == null);
    state.navigate(&index, &window, 1);
    try std.testing.expectEqualStrings("./b", state.selected(index).?.path);
    state.stage(alloc, .{}, .unavailable, null);
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.retry();
    try std.testing.expect(!state.acceptedEmpty());
    try std.testing.expect(state.selected(index) == null);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &b));
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    try std.testing.expectEqualStrings("./b", state.selected(index).?.path);
    state.stage(alloc, .{}, .empty, null);
    try std.testing.expect(!state.acceptedEmpty());
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    try std.testing.expect(state.acceptedEmpty());
}

test "file picker rejected selection stays unselected through loading and retry" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    _ = state.reconcile(file_picker_path.query_at("@./", 3), 0, false);
    const before = [_]file_index.SearchResult{
        .{ .path = "./b.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./c.txt", .kind = .file, .matched_spans = &.{} },
    };
    var index: usize = 0;
    var window: usize = 0;
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &before));
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.navigate(&index, &window, 1);
    try std.testing.expectEqualStrings("./c.txt", state.selected(index).?.path);
    state.rejectSelection();
    state.retry();
    for ([_]Status{ .loading, .unavailable, .empty, .loading }) |status| {
        state.stage(alloc, .{}, status, null);
        state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
        try std.testing.expect(state.selected(index) == null);
        try std.testing.expect(!state.acceptedEmpty());
    }
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, before[0..1]));
    const retry_view = state.view(index, window);
    try std.testing.expectEqual(Status.stale, retry_view.status);
    try std.testing.expect(retry_view.receipt.?.selected == null);
    state.acknowledge(alloc, retry_view.receipt.?, &index, &window);
    try std.testing.expect(state.selected(index) == null);
    state.navigate(&index, &window, 1);
    try std.testing.expectEqualStrings("./b.txt", state.selected(index).?.path);
}

test "file picker keeps its highlighted path through frames without rows, only within its query" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const rows = [_]file_index.SearchResult{
        .{ .path = "./a.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./b.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./c.txt", .kind = .file, .matched_spans = &.{} },
    };
    var index: usize = 0;
    var window: usize = 0;
    _ = state.reconcile(file_picker_path.query_at("@./", 3), 0, false);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &rows));
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.navigate(&index, &window, 2);
    for ([_]Status{ .loading, .unavailable, .loading }) |status| {
        state.stage(alloc, .{}, status, null);
        state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
        try std.testing.expect(state.selected(index) == null);
    }
    // The folder lists again in another order.
    const reordered = [_]file_index.SearchResult{ rows[1], rows[2], rows[0] };
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &reordered));
    const view = state.view(index, window);
    try std.testing.expectEqual(Status.ready, view.status);
    try std.testing.expectEqual(@as(?usize, 1), view.receipt.?.selected);
    state.acknowledge(alloc, view.receipt.?, &index, &window);
    try std.testing.expectEqualStrings("./c.txt", state.selected(index).?.path);

    // Another query starts on its first row.
    state.stage(alloc, .{}, .loading, null);
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    _ = state.reconcile(file_picker_path.query_at("@./x", 4), 0, false);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &rows));
    try std.testing.expectEqual(@as(?usize, 0), state.view(index, window).receipt.?.selected);
    _ = state.reconcile(file_picker_path.query_at("@./", 3), 0, false);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &rows));
    try std.testing.expectEqual(@as(?usize, 0), state.view(index, window).receipt.?.selected);
}

test "file picker keeps its highlighted path through an empty folder" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const rows = [_]file_index.SearchResult{
        .{ .path = "./a.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./b.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./c.txt", .kind = .file, .matched_spans = &.{} },
    };
    var index: usize = 0;
    var window: usize = 0;
    _ = state.reconcile(file_picker_path.query_at("@./", 3), 0, false);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &rows));
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.navigate(&index, &window, 2);
    state.stage(alloc, .{}, .empty, null);
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    try std.testing.expectEqual(Status.empty, state.view(index, window).status);
    const held = state.held orelse return error.TestExpectedHeldRow;
    try std.testing.expectEqualStrings("./c.txt", held.path[0..held.len]);
    // The folder has its files again.
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &rows));
    const view = state.view(index, window);
    try std.testing.expectEqual(Status.ready, view.status);
    try std.testing.expectEqual(@as(?usize, 2), view.receipt.?.selected);
    state.acknowledge(alloc, view.receipt.?, &index, &window);
    try std.testing.expectEqualStrings("./c.txt", state.selected(index).?.path);
}

test "file picker shows rows without its highlighted path as stale until an arrow moves the highlight" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const rows = [_]file_index.SearchResult{
        .{ .path = "./a.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./b.txt", .kind = .file, .matched_spans = &.{} },
        .{ .path = "./c.txt", .kind = .file, .matched_spans = &.{} },
    };
    var index: usize = 0;
    var window: usize = 0;
    _ = state.reconcile(file_picker_path.query_at("@./", 3), 0, false);
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, &rows));
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    state.navigate(&index, &window, 2);
    state.stage(alloc, .{}, .loading, null);
    state.acknowledge(alloc, state.view(index, window).receipt.?, &index, &window);
    // The folder lists again without ./c.txt.
    state.stage(alloc, .{}, .ready, try Rows.copy(alloc, rows[0..2]));
    const view = state.view(index, window);
    try std.testing.expectEqual(Status.stale, view.status);
    try std.testing.expect(view.receipt.?.selected == null);
    state.acknowledge(alloc, view.receipt.?, &index, &window);
    try std.testing.expect(state.selected(index) == null);
    try std.testing.expectEqual(Status.stale, state.view(index, window).status);
    state.navigate(&index, &window, 1);
    try std.testing.expectEqualStrings("./a.txt", state.selected(index).?.path);
    try std.testing.expectEqual(Status.ready, state.view(index, window).status);
}

test "file picker occurrence scope and cursor changes invalidate identical query authority" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const input = "@foo @foo";
    _ = state.reconcile(file_picker_path.query_at(input, 4), 1, true);
    state.stage(alloc, .{ .scope_epoch = 1 }, .empty, null);
    var index: usize = 0;
    var window: usize = 0;
    const receipt = state.view(index, window).receipt.?;
    state.acknowledge(alloc, receipt, &index, &window);
    try std.testing.expect(state.acceptedEmpty());
    try std.testing.expect(!state.reconcile(file_picker_path.query_at(input, 4), 1, true));
    try std.testing.expect(!state.needsLookup(.{ .scope_epoch = 1 }));
    state.distrust();
    try std.testing.expect(!state.needsLookup(.{ .scope_epoch = 1 }));
    try std.testing.expect(state.reconcile(file_picker_path.query_at(input, input.len), 1, true));
    try std.testing.expect(!state.needsLookup(.{ .scope_epoch = 1 }));
    state.acknowledge(alloc, receipt, &index, &window);
    try std.testing.expect(!state.acceptedEmpty());
    try std.testing.expect(state.reconcile(file_picker_path.query_at(input, input.len), 2, true));
    try std.testing.expect(state.needsLookup(.{ .scope_epoch = 2 }));
}
