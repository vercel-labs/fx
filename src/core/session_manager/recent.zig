//! L3: the recent file, `.index-recent` (D124).
//!
//! The index lists sessions in no order, so a listing that reads it to show
//! its first page reads every line. This file keeps, for each workspace and
//! for every workspace together, the newest root sessions as the folded
//! index held them at one length of `index.jsonl`, newest first. A first
//! page reads one block of it and folds only the index lines appended since.
//!
//! The file is derived and never needed: a missing, damaged, or older file,
//! or an index that a rename replaced, makes a reader answer "unknown", and
//! the caller lists from the index. Each row is an index `put` line, framed
//! and checksummed as the index writes it.
//!
//! Pure core: `buildScopes`, `encode`, `decodeHeader`, `decodeRows`,
//! `foldDelta` and `refresh`. The shell, `read`, `since`, `refreshFile` and
//! `write`, does the I/O.

const std = @import("std");
const catalog = @import("catalog.zig");
const log_mod = @import("log.zig");
const session_mod = @import("session.zig");
const storage = @import("storage.zig");
const diag = @import("diag.zig");
const testing_corpus = @import("testing_corpus.zig");

const Summary = catalog.Summary;
const Filter = catalog.Filter;

pub const file_name = ".index-recent";
const magic = "fx-index-recent-v1\n";
const tmp_folder = ".tmp";

/// Rows each scope keeps: more than the tallest terminal's first page, with
/// room for the open session and rows a delete or a move takes out.
pub const rows_per_scope: usize = 256;
/// Past this many workspaces, the file keeps the most recently used ones
/// and says that it left some out.
const max_scopes: usize = 4096;
const max_file_bytes: u64 = 16 * 1024 * 1024;
/// Bytes a reader reads first; a header longer than this takes one more read.
const head_read_bytes: usize = 64 * 1024;
/// A reader folds at most this many index bytes appended since the file was
/// written, so a first page stays within its 5 ms (S4.10).
pub const max_delta_bytes: u64 = 128 * 1024;
/// An index append refreshes the file once the lines appended since pass
/// this, so many writers never push a reader past `max_delta_bytes`.
pub const refresh_after_bytes: u64 = 32 * 1024;

/// Where a session sorts in a listing: newest update first, then the
/// smaller id, as `catalog.Catalog.list` sorts.
pub const Key = struct {
    updated_ms: u64,
    id: []const u8,

    pub fn of(summary: *const Summary) Key {
        return .{ .updated_ms = summary.updated_ms, .id = summary.id };
    }

    pub fn before(a: Key, b: Key) bool {
        if (a.updated_ms != b.updated_ms) return a.updated_ms > b.updated_ms;
        return std.mem.lessThan(u8, a.id, b.id);
    }
};

/// The `index.jsonl` a file was made from: the file itself, and how much of
/// it, up to the end of a whole line, the rows fold.
pub const Stamp = struct {
    inode: u64,
    covered: u64,
    /// The last folded line, newline included, so a reader can tell the file
    /// it reads from one that a rewrite left at the same length and inode.
    last_line_len: u32,
    last_line_crc: u32,

    /// The stamp of `bytes`, all of `index.jsonl` as it was read from the
    /// file `inode`: a torn last line is not folded, so not covered.
    pub fn ofIndex(inode: u64, bytes: []const u8) Stamp {
        const covered = if (std.mem.findScalarLast(u8, bytes, '\n')) |nl| nl + 1 else 0;
        return atLine(inode, 0, "").after(bytes[0..covered]);
    }

    /// The stamp of the same index once it also folds `lines`, whole lines
    /// that follow what `stamp` covers.
    pub fn after(stamp: Stamp, lines: []const u8) Stamp {
        if (lines.len == 0) return stamp;
        const line_start = if (std.mem.findScalarLast(u8, lines[0 .. lines.len - 1], '\n')) |nl| nl + 1 else 0;
        return atLine(stamp.inode, stamp.covered + lines.len, lines[line_start..]);
    }

    /// The stamp of an index whose first `covered` bytes end with `last_line`.
    pub fn atLine(inode: u64, covered: u64, last_line: []const u8) Stamp {
        return .{
            .inode = inode,
            .covered = covered,
            .last_line_len = std.math.cast(u32, last_line.len) orelse 0,
            .last_line_crc = log_mod.crc32c(last_line),
        };
    }

    pub fn same(a: Stamp, b: Stamp) bool {
        return a.inode == b.inode and a.covered == b.covered and
            a.last_line_len == b.last_line_len and a.last_line_crc == b.last_line_crc;
    }
};

pub const Scope = struct {
    /// Null for the scope of every workspace.
    workspace: ?[]const u8,
    /// Where the rows stop being known: rows that sort after this key may
    /// be missing. Null when the rows are every root session of the scope.
    boundary: ?Key,
    /// Newest first.
    rows: []const Summary,

    fn matches(scope: Scope, filter: Filter) bool {
        return switch (filter) {
            .all => scope.workspace == null,
            .workspace => |w| if (scope.workspace) |own| std.mem.eql(u8, own, w) else false,
        };
    }

    /// Whether a row with `key` may stand in this scope: an older row past
    /// the boundary has an unknown place among rows the file never held.
    pub fn places(scope: Scope, key: Key) bool {
        const boundary = scope.boundary orelse return true;
        return !Key.before(boundary, key);
    }
};

pub fn scopeHolds(workspace: ?[]const u8, summary: *const Summary) bool {
    if (summary.role != .root) return false;
    const own = workspace orelse return true;
    return std.mem.eql(u8, own, summary.workspace);
}

/// Puts `row` into `rows`, which are newest first, where it sorts.
pub fn insertNewestFirst(arena: std.mem.Allocator, rows: *std.ArrayList(Summary), from: usize, row: Summary) error{OutOfMemory}!void {
    var at = from;
    while (at < rows.items.len and Key.before(Key.of(&rows.items[at]), Key.of(&row))) at += 1;
    try rows.insert(arena, at, row);
}

pub const Built = struct {
    scopes: []const Scope,
    /// Every workspace that has a root session has a scope, so a workspace
    /// without one has no session.
    every_workspace: bool,
};

/// A scope being filled with rows newest first, which keeps its first
/// `limit` and notes whether more followed.
const Filling = struct {
    workspace: ?[]const u8,
    rows: std.ArrayList(Summary) = .empty,
    more: bool = false,

    fn take(filling: *Filling, arena: std.mem.Allocator, row: Summary, limit: usize) error{OutOfMemory}!void {
        if (filling.rows.items.len == limit) {
            filling.more = true;
            return;
        }
        try filling.rows.append(arena, row);
    }

    fn scope(filling: Filling) Scope {
        const rows = filling.rows.items;
        return .{ .workspace = filling.workspace, .boundary = if (filling.more) Key.of(&rows[rows.len - 1]) else null, .rows = rows };
    }
};

/// Pure: the scopes of `roots`, every live root session of the folded
/// index in any order. Borrows the summaries; allocates in `arena`.
pub fn buildScopes(arena: std.mem.Allocator, roots: []const Summary, limit: usize) error{OutOfMemory}!Built {
    var order: std.ArrayList(*const Summary) = .empty;
    for (roots) |*root| if (root.role == .root) try order.append(arena, root);
    catalog.sortNewestFirst(order.items);
    // Walked newest first, each workspace's rows come in order, and the
    // workspaces in the order of their newest session.
    var all: Filling = .{ .workspace = null };
    var fillings: std.ArrayList(Filling) = .empty;
    var place: std.array_hash_map.String(usize) = .empty;
    for (order.items) |root| {
        try all.take(arena, root.*, limit);
        const slot = try place.getOrPut(arena, root.workspace);
        if (!slot.found_existing) {
            slot.value_ptr.* = fillings.items.len;
            try fillings.append(arena, .{ .workspace = root.workspace });
        }
        try fillings.items[slot.value_ptr.*].take(arena, root.*, limit);
    }
    // Past the cap, the most recently used workspaces stay.
    const kept = @min(fillings.items.len, max_scopes);
    const scopes = try arena.alloc(Scope, kept + 1);
    scopes[0] = all.scope();
    for (fillings.items[0..kept], scopes[1..]) |filling, *scope| scope.* = filling.scope();
    return .{ .scopes = scopes, .every_workspace = kept == fillings.items.len };
}

// ---------------------------------------------------------------------------
// File format, all integers little-endian:
//
//   magic
//   u32 header_len, u32 crc32c of the header
//   header: u64 inode, u64 covered, u32 last_line_len, u32 last_line_crc,
//           u8 every_workspace, u32 scope_count, then for each scope:
//           u8 kind (0 every workspace, 1 one workspace), [u32 len, bytes],
//           u8 bounded, [u64 updated, u32 id len, id], u64 rows_offset,
//           u32 rows_len
//   rows: each scope's rows as index `put` lines, newest first

pub const Header = struct {
    stamp: Stamp,
    every_workspace: bool,
    /// Borrowed from the bytes the header was decoded from.
    entries: []const Entry,
    /// Where the rows start: every entry's rows lie past it.
    rows_start: u64,

    pub const Entry = struct {
        workspace: ?[]const u8,
        boundary: ?Key,
        rows_offset: u64,
        rows_len: u32,
    };

    pub const Lookup = union(enum) {
        found: Entry,
        /// The file holds every workspace's scope and none for this one, so
        /// the scope has no session.
        none,
        /// The file cannot say.
        unknown,
    };

    pub fn lookup(header: Header, filter: Filter) Lookup {
        for (header.entries) |entry| {
            const scope: Scope = .{ .workspace = entry.workspace, .boundary = null, .rows = &.{} };
            if (scope.matches(filter)) return .{ .found = entry };
        }
        return if (header.every_workspace) .none else .unknown;
    }
};

pub const DecodeError = error{ BadRecentFile, OutOfMemory };

/// Pure: the file's bytes for `scopes`, made from the index `stamp` names.
/// The caller owns the result.
pub fn encode(gpa: std.mem.Allocator, stamp: Stamp, built: Built) error{ OutOfMemory, TooLarge }![]u8 {
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(gpa);
    const Span = struct { offset: u64, len: u32 };
    const spans = try gpa.alloc(Span, built.scopes.len);
    defer gpa.free(spans);
    for (built.scopes, spans) |scope, *span| {
        const start = rows.items.len;
        for (scope.rows) |row| {
            catalog.encodeRecord(gpa, &rows, .{ .put = row }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.TooLarge,
            };
        }
        span.* = .{ .offset = start, .len = std.math.cast(u32, rows.items.len - start) orelse return error.TooLarge };
    }

    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(gpa);
    try putInt(gpa, &header, u64, stamp.inode);
    try putInt(gpa, &header, u64, stamp.covered);
    try putInt(gpa, &header, u32, stamp.last_line_len);
    try putInt(gpa, &header, u32, stamp.last_line_crc);
    try header.append(gpa, @intFromBool(built.every_workspace));
    try putInt(gpa, &header, u32, std.math.cast(u32, built.scopes.len) orelse return error.TooLarge);
    for (built.scopes) |scope| {
        if (scope.workspace) |workspace| {
            try header.append(gpa, 1);
            try putString(gpa, &header, workspace);
        } else try header.append(gpa, 0);
        if (scope.boundary) |boundary| {
            try header.append(gpa, 1);
            try putInt(gpa, &header, u64, boundary.updated_ms);
            try putString(gpa, &header, boundary.id);
        } else try header.append(gpa, 0);
        // Offsets are patched below, once the header's length is known.
        try putInt(gpa, &header, u64, 0);
        try putInt(gpa, &header, u32, 0);
    }
    const rows_start = magic.len + 2 * @sizeOf(u32) + header.items.len;
    try patchOffsets(header.items, built.scopes, spans, rows_start);

    const total = rows_start + rows.items.len;
    if (total > max_file_bytes) return error.TooLarge;
    var out = try gpa.alloc(u8, total);
    @memcpy(out[0..magic.len], magic);
    std.mem.writeInt(u32, out[magic.len..][0..4], @intCast(header.items.len), .little);
    std.mem.writeInt(u32, out[magic.len + 4 ..][0..4], log_mod.crc32c(header.items), .little);
    @memcpy(out[magic.len + 8 ..][0..header.items.len], header.items);
    @memcpy(out[rows_start..], rows.items);
    return out;
}

/// Writes each scope's absolute rows offset and length into the header the
/// caller just laid out, walking it as `decodeHeader` does.
fn patchOffsets(header: []u8, scopes: []const Scope, spans: anytype, rows_start: usize) error{TooLarge}!void {
    var at: usize = 8 + 8 + 4 + 4 + 1 + 4;
    for (scopes, spans) |scope, span| {
        at += 1;
        if (scope.workspace) |workspace| at += 4 + workspace.len;
        at += 1;
        if (scope.boundary) |boundary| at += 8 + 4 + boundary.id.len;
        std.mem.writeInt(u64, header[at..][0..8], rows_start + span.offset, .little);
        std.mem.writeInt(u32, header[at + 8 ..][0..4], span.len, .little);
        at += 12;
    }
    if (at != header.len) return error.TooLarge;
}

fn putInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) error{OutOfMemory}!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(gpa, &bytes);
}

fn putString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) error{ OutOfMemory, TooLarge }!void {
    try putInt(gpa, out, u32, std.math.cast(u32, value.len) orelse return error.TooLarge);
    try out.appendSlice(gpa, value);
}

/// The bytes before the header itself: the magic and the header's length
/// and checksum.
pub const prefix_len = magic.len + 2 * @sizeOf(u32);

/// Pure: the header's length from the file's first bytes, so a reader knows
/// how much more to read. Null when the bytes are too few to say.
pub fn headerLen(head: []const u8) DecodeError!?u32 {
    if (head.len < prefix_len) return if (std.mem.startsWith(u8, magic, head)) null else error.BadRecentFile;
    if (!std.mem.startsWith(u8, head, magic)) return error.BadRecentFile;
    return std.mem.readInt(u32, head[magic.len..][0..4], .little);
}

/// Pure: the header from the file's first bytes, which must hold all of it.
/// `file_len` is the whole file's length, which every scope must lie within.
/// The result borrows `head`; its entries live in `arena`.
pub fn decodeHeader(arena: std.mem.Allocator, head: []const u8, file_len: u64) DecodeError!Header {
    const len = (try headerLen(head)) orelse return error.BadRecentFile;
    if (head.len < prefix_len + len) return error.BadRecentFile;
    const bytes = head[prefix_len..][0..len];
    if (log_mod.crc32c(bytes) != std.mem.readInt(u32, head[magic.len + 4 ..][0..4], .little)) return error.BadRecentFile;
    var cursor: Cursor = .{ .bytes = bytes };
    const stamp: Stamp = .{
        .inode = try cursor.int(u64),
        .covered = try cursor.int(u64),
        .last_line_len = try cursor.int(u32),
        .last_line_crc = try cursor.int(u32),
    };
    const every_workspace = switch (try cursor.byte()) {
        0 => false,
        1 => true,
        else => return error.BadRecentFile,
    };
    const count = try cursor.int(u32);
    if (count > max_scopes + 1) return error.BadRecentFile;
    const entries = try arena.alloc(Header.Entry, count);
    const rows_start: u64 = prefix_len + len;
    for (entries) |*entry| {
        const workspace: ?[]const u8 = switch (try cursor.byte()) {
            0 => null,
            1 => try cursor.string(),
            else => return error.BadRecentFile,
        };
        const boundary: ?Key = switch (try cursor.byte()) {
            0 => null,
            1 => .{ .updated_ms = try cursor.int(u64), .id = try cursor.string() },
            else => return error.BadRecentFile,
        };
        const rows_offset = try cursor.int(u64);
        const rows_len = try cursor.int(u32);
        const end = std.math.add(u64, rows_offset, rows_len) catch return error.BadRecentFile;
        if (rows_offset < rows_start or end > file_len) return error.BadRecentFile;
        entry.* = .{ .workspace = workspace, .boundary = boundary, .rows_offset = rows_offset, .rows_len = rows_len };
    }
    if (!cursor.done()) return error.BadRecentFile;
    return .{ .stamp = stamp, .every_workspace = every_workspace, .entries = entries, .rows_start = rows_start };
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(c: *Cursor, len: usize) DecodeError![]const u8 {
        const end = std.math.add(usize, c.at, len) catch return error.BadRecentFile;
        if (end > c.bytes.len) return error.BadRecentFile;
        defer c.at = end;
        return c.bytes[c.at..end];
    }

    fn byte(c: *Cursor) DecodeError!u8 {
        return (try c.take(1))[0];
    }

    fn int(c: *Cursor, comptime T: type) DecodeError!T {
        return std.mem.readInt(T, (try c.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn string(c: *Cursor) DecodeError![]const u8 {
        return c.take(try c.int(u32));
    }

    fn done(c: Cursor) bool {
        return c.at == c.bytes.len;
    }
};

/// Pure: one scope's rows from its bytes. Every line must be a root `put`
/// the scope holds, newest first, or the whole file is refused: a writer
/// only writes such rows. The rows borrow `bytes` and live in `arena`.
pub fn decodeRows(arena: std.mem.Allocator, bytes: []const u8, entry: Header.Entry) DecodeError![]const Summary {
    return (try decodeFirstRows(arena, bytes, entry, rows_per_scope + 1)).rows;
}

pub const FirstRows = struct {
    rows: []const Summary,
    /// Rows past `max_rows` were left undecoded.
    more: bool,
};

/// Pure: as `decodeRows`, but decodes no more than `max_rows` rows, so a
/// first page parses what it can show and not the whole scope.
pub fn decodeFirstRows(arena: std.mem.Allocator, bytes: []const u8, entry: Header.Entry, max_rows: usize) DecodeError!FirstRows {
    var rows: std.ArrayList(Summary) = .empty;
    var at: usize = 0;
    while (at < bytes.len) {
        if (rows.items.len == max_rows) return .{ .rows = rows.items, .more = true };
        const nl = std.mem.findScalarPos(u8, bytes, at, '\n') orelse return error.BadRecentFile;
        const record = (try catalog.decodeRecord(arena, bytes[at .. nl + 1])) orelse return error.BadRecentFile;
        at = nl + 1;
        const row = switch (record) {
            .put => |put| put,
            else => return error.BadRecentFile,
        };
        if (!scopeHolds(entry.workspace, &row)) return error.BadRecentFile;
        if (rows.items.len > 0 and !Key.before(Key.of(&rows.items[rows.items.len - 1]), Key.of(&row))) return error.BadRecentFile;
        try rows.append(arena, row);
    }
    if (rows.items.len > rows_per_scope) return error.BadRecentFile;
    return .{ .rows = rows.items, .more = false };
}

/// Pure: `scope` after the index lines in `delta`, which follow what its rows
/// fold, as `catalog.Index.fold` would change them: the newest put of an id
/// replaces its row, a tombstone takes it out for good, and a damaged line
/// is skipped. A torn last line is not passed in. Rows that sort past the
/// boundary are dropped: the file never knew what lies there. Allocates in
/// `arena`; the result borrows `delta`.
pub fn foldDelta(arena: std.mem.Allocator, scope: Scope, delta: []const u8) error{OutOfMemory}!Scope {
    const changes = try Changes.of(arena, delta);
    return changes.applied(arena, scope, changes.puts);
}

/// What index lines change in the rows they follow, decoded once for every
/// scope: the fold keeps only each id's last record, and a tombstone is
/// final, so that record alone says where the id ends up.
const Changes = struct {
    /// Each id the lines name, with where its last put is among the puts
    /// decoded, or `deleted`.
    last: std.array_hash_map.String(usize),
    /// The root sessions put last and not deleted, in the order their ids
    /// first appear.
    puts: []const Summary,

    const deleted = std.math.maxInt(usize);

    /// Pure: the changes of `delta`, whose damaged lines are skipped.
    /// Allocates in `arena`; the result borrows `delta`.
    fn of(arena: std.mem.Allocator, delta: []const u8) error{OutOfMemory}!Changes {
        var last: std.array_hash_map.String(usize) = .empty;
        var put_lines: std.ArrayList(Summary) = .empty;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, delta, at, '\n')) |nl| : (at = nl + 1) {
            const record = (try catalog.decodeRecord(arena, delta[at .. nl + 1])) orelse continue;
            switch (record) {
                .put => |put| {
                    const slot = try last.getOrPut(arena, put.id);
                    if (!slot.found_existing) {
                        slot.value_ptr.* = put_lines.items.len;
                        try put_lines.append(arena, put);
                    } else if (slot.value_ptr.* != deleted) {
                        put_lines.items[slot.value_ptr.*] = put;
                    }
                    // Otherwise the id was deleted, and a tombstone is final,
                    // as in the index's fold.
                },
                .del => |del| (try last.getOrPut(arena, del.id)).value_ptr.* = deleted,
                // Open times are not part of a row a listing shows.
                .opened => {},
            }
        }
        var puts: std.ArrayList(Summary) = .empty;
        for (put_lines.items, 0..) |put, i| {
            const known = last.getIndex(put.id) orelse continue;
            if (put.role == .root and last.values()[known] == i) try puts.append(arena, put);
        }
        return .{ .last = last, .puts = puts.items };
    }

    /// Pure: `scope` with every changed id taken out and each of `puts`, the
    /// changes' puts that may fall in it, put back where it holds and places
    /// it. Allocates in `arena`.
    fn applied(changes: Changes, arena: std.mem.Allocator, scope: Scope, puts: []const Summary) error{OutOfMemory}!Scope {
        var rows: std.ArrayList(Summary) = .empty;
        try rows.ensureTotalCapacity(arena, scope.rows.len + puts.len);
        for (scope.rows) |row| {
            if (changes.last.getIndex(row.id) == null) rows.appendAssumeCapacity(row);
        }
        for (puts) |put| {
            if (scopeHolds(scope.workspace, &put) and scope.places(Key.of(&put))) try insertNewestFirst(arena, &rows, 0, put);
        }
        return .{ .workspace = scope.workspace, .boundary = scope.boundary, .rows = rows.items };
    }
};

/// Pure: every scope of a file after `delta`, so an index append can write
/// the file again without folding the whole index. A workspace that the
/// delta names for the first time gets a scope when the file holds every
/// workspace's. Each scope keeps its newest `limit` rows, and past the cap
/// on scopes the most recently used workspaces stay, as in `buildScopes`.
/// Decodes `delta` once. Allocates in `arena`; the result borrows `built`
/// and `delta`.
pub fn refresh(arena: std.mem.Allocator, built: Built, delta: []const u8, limit: usize) error{OutOfMemory}!Built {
    const changes = try Changes.of(arena, delta);
    // The workspaces the puts name: only their scopes look at the puts.
    var put_workspaces: std.array_hash_map.String(usize) = .empty;
    for (changes.puts) |put| _ = try put_workspaces.getOrPut(arena, put.workspace);
    const has_scope = try arena.alloc(bool, put_workspaces.count());
    @memset(has_scope, false);

    var every: std.ArrayList(Scope) = .empty;
    var workspaces: std.ArrayList(Scope) = .empty;
    for (built.scopes) |scope| {
        const workspace = scope.workspace orelse {
            try every.append(arena, trimmed(try changes.applied(arena, scope, changes.puts), limit));
            continue;
        };
        const named = put_workspaces.getIndex(workspace);
        if (named) |at| has_scope[at] = true;
        const puts = if (named != null) changes.puts else &.{};
        try keepWorkspace(arena, &workspaces, try changes.applied(arena, scope, puts), limit);
    }
    if (built.every_workspace) {
        for (put_workspaces.keys(), has_scope) |workspace, known| {
            if (known) continue;
            const fresh: Scope = .{ .workspace = workspace, .boundary = null, .rows = &.{} };
            try keepWorkspace(arena, &workspaces, try changes.applied(arena, fresh, changes.puts), limit);
        }
    }

    // A reader takes at most `max_scopes + 1` scopes (`decodeHeader`). Few
    // are past it, as only workspaces this delta names first are new.
    const room = (max_scopes + 1) -| every.items.len;
    const every_workspace = built.every_workspace and workspaces.items.len <= room;
    while (workspaces.items.len > room) _ = workspaces.orderedRemove(usedFirst(workspaces.items));
    try every.appendSlice(arena, workspaces.items);
    return .{ .scopes = every.items, .every_workspace = every_workspace };
}

/// Keeps a workspace's scope after a refresh, unless every row left it and
/// no row the file never knew may remain past its boundary: then the
/// workspace has no session.
fn keepWorkspace(arena: std.mem.Allocator, kept: *std.ArrayList(Scope), scope: Scope, limit: usize) error{OutOfMemory}!void {
    if (scope.rows.len == 0 and scope.boundary == null) return;
    try kept.append(arena, trimmed(scope, limit));
}

/// Where in `scopes`, workspace scopes, is the one used longest ago: by its
/// newest row, or where every row left, by its boundary.
fn usedFirst(scopes: []const Scope) usize {
    var oldest: usize = 0;
    for (scopes, 0..) |scope, at| {
        if (Key.before(newestKey(scopes[oldest]), newestKey(scope))) oldest = at;
    }
    return oldest;
}

fn newestKey(scope: Scope) Key {
    if (scope.rows.len > 0) return Key.of(&scope.rows[0]);
    // `keepWorkspace` keeps a scope with no row only with a boundary; one
    // with neither would sort last.
    return scope.boundary orelse .{ .updated_ms = 0, .id = "" };
}

fn trimmed(scope: Scope, limit: usize) Scope {
    if (scope.rows.len <= limit) return scope;
    return .{ .workspace = scope.workspace, .boundary = Key.of(&scope.rows[limit - 1]), .rows = scope.rows[0..limit] };
}

// ---------------------------------------------------------------------------
// Effectful shell. Every read failure is "the file cannot say", never an
// error a listing reports: the index stays the authority (D124).

/// Bytes `[offset, offset + len)` of `file`, or null when the file is
/// shorter. Allocates in `arena`.
fn readExact(s: storage.Storage, arena: std.mem.Allocator, file: storage.File, offset: u64, len: u64) error{OutOfMemory}!?[]u8 {
    const buffer = try arena.alloc(u8, std.math.cast(usize, len) orelse return null);
    const got = s.readAt(file, buffer, offset) catch return null;
    return if (got == buffer.len) buffer else null;
}

/// Why a reader did not use the file, which `recent_file_unused` names.
pub const Unused = enum {
    missing,
    damaged,
    /// A rename replaced `index.jsonl`, as a rewrite does.
    index_replaced,
    index_shorter,
    /// The index holds other bytes where the file's last folded line was.
    last_line_differs,
    /// More than the reader's bound of lines were appended since.
    too_far_behind,
    /// The file left this workspace out.
    scope_unknown,
    /// Rows the file never knew would fill the page.
    page_past_boundary,
};

pub fn reportUnused(env: *const session_mod.Env, why: Unused) void {
    diag.report(env.diagnostics, .{ .kind = .recent_file_unused, .session_id = "", .err = @tagName(why) });
}

fn reportNotWritten(env: *const session_mod.Env, err: anyerror) void {
    diag.report(env.diagnostics, .{ .kind = .recent_file_not_written, .session_id = "", .err = @errorName(err) });
}

/// The header of the file and the file's length, or null when there is no
/// usable file. The header borrows bytes in `arena`.
fn readHeader(s: storage.Storage, arena: std.mem.Allocator, file: storage.File) error{OutOfMemory}!?Header {
    const file_len = s.length(file) catch return null;
    if (file_len > max_file_bytes) return null;
    var head = (try readExact(s, arena, file, 0, @min(file_len, head_read_bytes))) orelse return null;
    const header_len = (headerLen(head) catch return null) orelse return null;
    const needed: u64 = prefix_len + @as(u64, header_len);
    if (needed > file_len) return null;
    if (needed > head.len) head = (try readExact(s, arena, file, 0, needed)) orelse return null;
    return decodeHeader(arena, head, file_len) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadRecentFile => null,
    };
}

const Delta = union(enum) {
    /// Whole lines only: a writer may be in the middle of the next one.
    lines: []const u8,
    unused: Unused,
};

/// The index lines appended since `stamp`, unless the index is not the file
/// `stamp` names any more (a rename replaced it, it is shorter, or its last
/// folded line differs) or more than `max_delta` bytes were appended.
/// Allocates in `arena`.
fn readDelta(s: storage.Storage, arena: std.mem.Allocator, index: storage.File, stamp: Stamp, max_delta: u64) error{OutOfMemory}!Delta {
    const st = s.statFile(index) catch return .{ .unused = .missing };
    if (st.inode != stamp.inode) return .{ .unused = .index_replaced };
    if (st.size < stamp.covered) return .{ .unused = .index_shorter };
    if (st.size - stamp.covered > max_delta) return .{ .unused = .too_far_behind };
    if (stamp.last_line_len > stamp.covered) return .{ .unused = .damaged };
    const last = (try readExact(s, arena, index, stamp.covered - stamp.last_line_len, stamp.last_line_len)) orelse return .{ .unused = .index_shorter };
    if (log_mod.crc32c(last) != stamp.last_line_crc) return .{ .unused = .last_line_differs };
    const appended = (try readExact(s, arena, index, stamp.covered, st.size - stamp.covered)) orelse return .{ .unused = .index_shorter };
    const whole = if (std.mem.findScalarLast(u8, appended, '\n')) |nl| nl + 1 else 0;
    return .{ .lines = appended[0..whole] };
}

pub const Read = struct {
    scope: Scope,
    /// The scope's rows were cut at `max_rows`: its boundary is the last row
    /// decoded, and a read of every row may say more.
    cut: bool,
};

/// The scope `filter` names as of the index's end now, newest first, or null
/// when the file cannot say. Reads the file's header, one scope's rows, of
/// which it decodes at most `max_rows`, and the index lines appended since
/// the file was written. Everything lives in `arena`.
pub fn read(env: *const session_mod.Env, arena: std.mem.Allocator, filter: Filter, max_rows: usize) error{OutOfMemory}!?Read {
    const result = try readScope(env, arena, filter, max_rows);
    return switch (result) {
        .read => |found| found,
        .unused => |why| {
            reportUnused(env, why);
            return null;
        },
    };
}

fn readScope(env: *const session_mod.Env, arena: std.mem.Allocator, filter: Filter, max_rows: usize) error{OutOfMemory}!union(enum) { read: Read, unused: Unused } {
    const s = env.s;
    const file = s.openFile(env.root, file_name, .read_only) catch return .{ .unused = .missing };
    defer s.closeFile(file);
    const header = (try readHeader(s, arena, file)) orelse return .{ .unused = .damaged };
    const index = s.openFile(env.root, catalog.index_name, .read_only) catch return .{ .unused = .missing };
    defer s.closeFile(index);
    const delta = switch (try readDelta(s, arena, index, header.stamp, max_delta_bytes)) {
        .lines => |lines| lines,
        .unused => |why| return .{ .unused = why },
    };
    var cut = false;
    const scope: Scope = switch (header.lookup(filter)) {
        .unknown => return .{ .unused = .scope_unknown },
        .none => .{ .workspace = switch (filter) {
            .all => null,
            .workspace => |w| w,
        }, .boundary = null, .rows = &.{} },
        .found => |entry| found: {
            const bytes = (try readExact(s, arena, file, entry.rows_offset, entry.rows_len)) orelse return .{ .unused = .damaged };
            const first = decodeFirstRows(arena, bytes, entry, max_rows) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadRecentFile => return .{ .unused = .damaged },
            };
            cut = first.more;
            // Rows left undecoded are rows the reader does not know, as rows
            // past a boundary are.
            const boundary = if (first.more) Key.of(&first.rows[first.rows.len - 1]) else entry.boundary;
            break :found .{ .workspace = entry.workspace, .boundary = boundary, .rows = first.rows };
        },
    };
    return .{ .read = .{ .scope = try foldDelta(arena, scope, delta), .cut = cut } };
}

/// Whether there is a file by that name, usable or not.
pub fn exists(env: *const session_mod.Env) bool {
    _ = env.s.stat(env.root, file_name) catch return false;
    return true;
}

/// The stamp of the file as it is now, or null when there is no usable file.
pub fn currentStamp(env: *const session_mod.Env, arena: std.mem.Allocator) error{OutOfMemory}!?Stamp {
    const s = env.s;
    const file = s.openFile(env.root, file_name, .read_only) catch return null;
    defer s.closeFile(file);
    const header = (try readHeader(s, arena, file)) orelse return null;
    return header.stamp;
}

pub const Since = struct {
    /// Whole lines, which follow what the stamp asked about covers.
    lines: []const u8,
    /// The stamp of the index once it also folds `lines`.
    stamp: Stamp,
};

/// The whole lines appended to `index.jsonl` since `stamp`, read without
/// `index.lock`: the index only grows or is replaced whole by a rename. Null
/// when there is no index, it is not the file `stamp` names, or more than
/// `max_delta` bytes were appended. A stamp that covers no byte holds for
/// any index file. Allocates in `arena`.
pub fn since(env: *const session_mod.Env, arena: std.mem.Allocator, stamp: Stamp, max_delta: u64) error{OutOfMemory}!?Since {
    const s = env.s;
    const index = s.openFile(env.root, catalog.index_name, .read_only) catch return null;
    defer s.closeFile(index);
    var from = stamp;
    if (from.covered == 0) from.inode = (s.statFile(index) catch return null).inode;
    const lines = switch (try readDelta(s, arena, index, from, max_delta)) {
        .lines => |lines| lines,
        .unused => return null,
    };
    return .{ .lines = lines, .stamp = from.after(lines) };
}

/// Writes the file again from its own rows and the index lines appended
/// since it was written, so a writer brings it up to date without folding
/// the whole index. Best effort, as `write` is: does nothing when the file
/// cannot say or no line was appended. Takes no lock (D124).
pub fn refreshFile(env: *const session_mod.Env, max_delta: u64) void {
    var arena_state = std.heap.ArenaAllocator.init(env.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = env.s;
    const file = s.openFile(env.root, file_name, .read_only) catch return;
    defer s.closeFile(file);
    const header = (readHeader(s, arena, file) catch return) orelse return;
    const appended = (since(env, arena, header.stamp, max_delta) catch return) orelse return;
    if (appended.lines.len == 0) return;
    const scopes = arena.alloc(Scope, header.entries.len) catch return;
    for (header.entries, scopes) |entry, *scope| {
        const bytes = (readExact(s, arena, file, entry.rows_offset, entry.rows_len) catch return) orelse return;
        const rows = decodeRows(arena, bytes, entry) catch return;
        scope.* = .{ .workspace = entry.workspace, .boundary = entry.boundary, .rows = rows };
    }
    const built = refresh(arena, .{ .scopes = scopes, .every_workspace = header.every_workspace }, appended.lines, rows_per_scope) catch return;
    write(env, appended.stamp, built);
}

/// Replaces the file with `built`, made from the index `stamp` names. Best
/// effort: the file only saves time, so a write that fails leaves the old
/// file or none, and the next listing reads the index. The new file is
/// written under a fresh name in `.tmp` and renamed over the old one, so a
/// reader or a kill never sees half a file, and two writers never share a
/// temporary file. It is not synced: after a power cut a damaged file fails
/// its checksums and is ignored.
pub fn write(env: *const session_mod.Env, stamp: Stamp, built: Built) void {
    writeFile(env, stamp, built) catch |err| reportNotWritten(env, err);
}

fn writeFile(env: *const session_mod.Env, stamp: Stamp, built: Built) !void {
    const s = env.s;
    const bytes = try encode(env.gpa, stamp, built);
    defer env.gpa.free(bytes);
    const tmp = try s.ensureDir(env.root, tmp_folder);
    defer s.closeDir(tmp);
    var random: [8]u8 = undefined;
    s.io.random(&random);
    var name_buffer: [32]u8 = undefined;
    const name = try std.mem.print(&name_buffer, "recent-{s}", .{&std.fmt.bytesToHex(random, .lower)});
    const file = try s.createFile(tmp, name);
    // Left behind by a failure below, the rebuild's sweep removes it once
    // it is an hour old; the delete is that sweep's work done early.
    errdefer s.deleteFile(tmp, name) catch {};
    {
        defer s.closeDerived(file);
        try s.writeAt(file, bytes, 0);
    }
    try s.rename(tmp, name, env.root, file_name);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testRow(id: []const u8, workspace: []const u8, updated_ms: u64) Summary {
    return .{ .id = id, .role = .root, .host = .app, .workspace = workspace, .created_ms = 1, .updated_ms = updated_ms, .turns = 1, .log = .{ .len = 10, .mtime_ms = updated_ms } };
}

fn appendLine(arena: std.mem.Allocator, out: *std.ArrayList(u8), record: catalog.Record) !void {
    try catalog.encodeRecord(arena, out, record);
}

/// Each row's id and turn count, so a stale count fails as a wrong id does.
fn rowFacts(arena: std.mem.Allocator, rows: []const Summary) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows, 0..) |row, i| {
        if (i > 0) try out.append(arena, ' ');
        try out.print(arena, "{s}/{d}", .{ row.id, row.turns });
    }
    return out.items;
}

fn rowIds(arena: std.mem.Allocator, rows: []const Summary) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows, 0..) |row, i| {
        if (i > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, row.id);
    }
    return out.items;
}

test "a file keeps its stamp, every scope, and each scope's rows newest first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = [_]Summary{ testRow("a", "/w1", 10), testRow("b", "/w2", 30), testRow("c", "/w1", 20), testRow("d", "/w1", 5) };
    const built = try buildScopes(a, &roots, 2);
    const stamp: Stamp = .{ .inode = 77, .covered = 900, .last_line_len = 40, .last_line_crc = 0xabcd };
    const bytes = try encode(testing.allocator, stamp, built);
    defer testing.allocator.free(bytes);

    const header = try decodeHeader(a, bytes, bytes.len);
    try testing.expect(header.stamp.same(stamp));
    try testing.expect(header.every_workspace);
    const expected = [_]struct { filter: Filter, ids: []const u8, bounded: bool }{
        .{ .filter = .all, .ids = "b c", .bounded = true },
        .{ .filter = .{ .workspace = "/w1" }, .ids = "c a", .bounded = true },
        .{ .filter = .{ .workspace = "/w2" }, .ids = "b", .bounded = false },
    };
    for (expected) |case| {
        const entry = header.lookup(case.filter).found;
        const rows = try decodeRows(a, bytes[entry.rows_offset..][0..entry.rows_len], entry);
        try testing.expectEqualStrings(case.ids, try rowIds(a, rows));
        try testing.expectEqual(case.bounded, entry.boundary != null);
    }
    try testing.expectEqual(@as(u64, 10), header.lookup(.{ .workspace = "/w1" }).found.boundary.?.updated_ms);
    try testing.expect(header.lookup(.{ .workspace = "/w3" }) == .none);
}

test "a damaged, cut, or older file is refused whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = [_]Summary{ testRow("a", "/w1", 10), testRow("b", "/w1", 20) };
    const bytes = try encode(a, .{ .inode = 1, .covered = 2, .last_line_len = 0, .last_line_crc = 0 }, try buildScopes(a, &roots, 8));
    const header = try decodeHeader(a, bytes, bytes.len);

    // A flipped byte in the header fails its checksum.
    const flipped = try a.dupe(u8, bytes);
    flipped[prefix_len + 3] ^= 1;
    try testing.expectError(error.BadRecentFile, decodeHeader(a, flipped, flipped.len));
    // An older or another file's magic.
    const older = try a.dupe(u8, bytes);
    older[magic.len - 2] = '0';
    try testing.expectError(error.BadRecentFile, decodeHeader(a, older, older.len));
    // A file cut inside its header or its rows.
    try testing.expectError(error.BadRecentFile, decodeHeader(a, bytes[0 .. prefix_len + 4], prefix_len + 4));
    try testing.expectError(error.BadRecentFile, decodeHeader(a, bytes, bytes.len - 1));
    try testing.expect((try headerLen(bytes[0..3])) == null);
    // A row whose bytes changed fails its own checksum.
    const entry = header.lookup(.{ .workspace = "/w1" }).found;
    const row_bytes = try a.dupe(u8, bytes[entry.rows_offset..][0..entry.rows_len]);
    row_bytes[12] ^= 1;
    try testing.expectError(error.BadRecentFile, decodeRows(a, row_bytes, entry));
    // Rows out of order, or of another scope, are not a file fx wrote.
    var swapped: std.ArrayList(u8) = .empty;
    try appendLine(a, &swapped, .{ .put = testRow("a", "/w1", 10) });
    try appendLine(a, &swapped, .{ .put = testRow("b", "/w1", 20) });
    try testing.expectError(error.BadRecentFile, decodeRows(a, swapped.items, entry));
    var other: std.ArrayList(u8) = .empty;
    try appendLine(a, &other, .{ .put = testRow("z", "/w9", 30) });
    try testing.expectError(error.BadRecentFile, decodeRows(a, other.items, entry));
}

test "the delta's newest put replaces a row, a move or a tombstone takes it out, and a tombstone is final" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const scope: Scope = .{ .workspace = "/w1", .boundary = null, .rows = &.{ testRow("b", "/w1", 20), testRow("a", "/w1", 10) } };
    var delta: std.ArrayList(u8) = .empty;
    try appendLine(a, &delta, .{ .put = testRow("a", "/w1", 40) });
    try appendLine(a, &delta, .{ .put = testRow("c", "/w1", 30) });
    try appendLine(a, &delta, .{ .put = testRow("b", "/w2", 50) });
    try appendLine(a, &delta, .{ .del = .{ .id = "c", .ts_ms = 60 } });
    try appendLine(a, &delta, .{ .put = testRow("c", "/w1", 70) });
    try appendLine(a, &delta, .{ .opened = .{ .id = "a", .host = .app, .ts_ms = 80 } });
    try delta.appendSlice(a, "{\"op\":\"put\",\"damaged\n");
    const folded = try foldDelta(a, scope, delta.items);
    try testing.expectEqualStrings("a", try rowIds(a, folded.rows));
    try testing.expectEqual(@as(u64, 40), folded.rows[0].updated_ms);
}

test "past its boundary a scope places no row: an older one has an unknown place" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const scope: Scope = .{ .workspace = null, .boundary = .{ .updated_ms = 20, .id = "b" }, .rows = &.{ testRow("c", "/w1", 30), testRow("b", "/w1", 20) } };
    var delta: std.ArrayList(u8) = .empty;
    // Newer than the boundary: placed. Older: its place is unknown, so out,
    // also when it was a row before.
    try appendLine(a, &delta, .{ .put = testRow("d", "/w2", 25) });
    try appendLine(a, &delta, .{ .put = testRow("e", "/w2", 5) });
    try appendLine(a, &delta, .{ .put = testRow("c", "/w1", 15) });
    // The boundary row put again at the same time still stands.
    try appendLine(a, &delta, .{ .put = testRow("b", "/w1", 20) });
    const folded = try foldDelta(a, scope, delta.items);
    try testing.expectEqualStrings("d b", try rowIds(a, folded.rows));
}

test "a refresh folds every scope, adds a new workspace's scope, and keeps each scope's newest rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = [_]Summary{ testRow("a", "/w1", 10), testRow("b", "/w1", 20) };
    const built = try buildScopes(a, &roots, 2);
    var delta: std.ArrayList(u8) = .empty;
    try appendLine(a, &delta, .{ .put = testRow("c", "/w1", 30) });
    try appendLine(a, &delta, .{ .put = testRow("d", "/w2", 40) });
    const refreshed = try refresh(a, built, delta.items, 2);
    const bytes = try encode(a, .{ .inode = 1, .covered = 1, .last_line_len = 0, .last_line_crc = 0 }, refreshed);
    const header = try decodeHeader(a, bytes, bytes.len);
    const w1 = header.lookup(.{ .workspace = "/w1" }).found;
    try testing.expectEqualStrings("c b", try rowIds(a, try decodeRows(a, bytes[w1.rows_offset..][0..w1.rows_len], w1)));
    try testing.expectEqual(@as(u64, 20), w1.boundary.?.updated_ms);
    const w2 = header.lookup(.{ .workspace = "/w2" }).found;
    try testing.expectEqualStrings("d", try rowIds(a, try decodeRows(a, bytes[w2.rows_offset..][0..w2.rows_len], w2)));
    const all = header.lookup(.all).found;
    try testing.expectEqualStrings("d c", try rowIds(a, try decodeRows(a, bytes[all.rows_offset..][0..all.rows_len], all)));
}

test "a refresh that names one workspace past max_scopes keeps the most recently used ones and says it left one out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = try a.alloc(Summary, max_scopes);
    for (roots, 0..) |*root, i| root.* = testRow(try a.print("s{d}", .{i}), try a.print("/w{d}", .{i}), 1_000 + i);
    const built = try buildScopes(a, roots, rows_per_scope);
    try testing.expectEqual(max_scopes + 1, built.scopes.len);
    try testing.expect(built.every_workspace);
    var delta: std.ArrayList(u8) = .empty;
    try appendLine(a, &delta, .{ .put = testRow("new", "/new", 1_000_000) });
    const refreshed = try refresh(a, built, delta.items, rows_per_scope);
    try testing.expectEqual(max_scopes + 1, refreshed.scopes.len);
    try testing.expect(!refreshed.every_workspace);
    const bytes = try encode(a, .{ .inode = 1, .covered = 1, .last_line_len = 0, .last_line_crc = 0 }, refreshed);
    const header = try decodeHeader(a, bytes, bytes.len);
    try testing.expect(header.lookup(.{ .workspace = "/new" }) == .found);
    try testing.expect(header.lookup(.{ .workspace = "/w1" }) == .found);
    // The workspace used longest ago is left out, and the file cannot say
    // whether a workspace it does not hold has a session.
    try testing.expect(header.lookup(.{ .workspace = "/w0" }) == .unknown);
    try testing.expect(header.lookup(.{ .workspace = "/none" }) == .unknown);
}

/// The allocations a refresh makes for a file of `scopes` workspaces, one row
/// each, after `lines` appended puts to the first workspace. Every resize
/// fails, so a growth counts the same however the arena lies.
fn refreshAllocations(scopes: usize, lines: usize) !usize {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = try a.alloc(Summary, scopes);
    for (roots, 0..) |*root, i| root.* = testRow(try a.print("s{d}", .{i}), try a.print("/w{d}", .{i}), 1_000 + i);
    const built = try buildScopes(a, roots, rows_per_scope);
    var delta: std.ArrayList(u8) = .empty;
    for (0..lines) |i| try appendLine(a, &delta, .{ .put = testRow(try a.print("d{d}", .{i}), "/w0", 1_000_000 + i) });
    var counting = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    _ = try refresh(counting.allocator(), built, delta.items, rows_per_scope);
    return counting.allocations;
}

test "a refresh decodes each appended line once, however many scopes the file holds" {
    const lines = 64;
    const one_scope = try refreshAllocations(1, lines) - try refreshAllocations(1, 1);
    const many_scopes = try refreshAllocations(200, lines) - try refreshAllocations(200, 1);
    // The lines cost the same with 200 scopes as with one, give or take less
    // than one allocation for each scope added.
    try testing.expect(many_scopes < one_scope + 199);
}

test "a stamp covers whole lines only and names the last one" {
    const bytes = "{\"a\":1}\n{\"b\":22}\n{\"torn";
    const stamp = Stamp.ofIndex(5, bytes);
    try testing.expectEqual(@as(u64, 17), stamp.covered);
    try testing.expectEqual(@as(u32, 9), stamp.last_line_len);
    try testing.expectEqual(log_mod.crc32c("{\"b\":22}\n"), stamp.last_line_crc);
    try testing.expectEqual(@as(u64, 0), Stamp.ofIndex(5, "").covered);
}

/// The most bytes of a recent file `fuzzRecentFile` reads. A longer one reads as empty.
const recent_file_buffer_bytes = 4096;

fn fuzzRecentFile(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [recent_file_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const raw = buffer[0..len];
    try checkFile(a, raw);
    // A mutation of a file almost always breaks the header's checksum, and a
    // row is a framed index line, so frame each line too, or the row and
    // delta decoders never see a mutated payload (R3.2).
    var framed: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const payload = std.mem.trimEnd(u8, line, " \t\r}");
        if (payload.len == 0 or payload[0] != '{') continue;
        log_mod.appendFramed(a, &framed, payload) catch |err| switch (err) {
            error.TooLarge => continue,
            error.OutOfMemory => return err,
        };
    }
    try checkRows(a, framed.items);
}

/// Whatever header and rows `raw` decodes to must hold only rows each scope
/// keeps, newest first, and must encode back to the same rows.
fn checkFile(a: std.mem.Allocator, raw: []const u8) !void {
    const header = decodeHeader(a, raw, raw.len) catch |err| switch (err) {
        error.BadRecentFile => return,
        error.OutOfMemory => return err,
    };
    var scopes: std.ArrayList(Scope) = .empty;
    for (header.entries) |entry| {
        const rows = decodeRows(a, raw[entry.rows_offset..][0..entry.rows_len], entry) catch |err| switch (err) {
            error.BadRecentFile => return,
            error.OutOfMemory => return err,
        };
        try expectScopeRows(entry.workspace, rows);
        try scopes.append(a, .{ .workspace = entry.workspace, .boundary = entry.boundary, .rows = rows });
    }
    const again = encode(a, header.stamp, .{ .scopes = scopes.items, .every_workspace = header.every_workspace }) catch |err| switch (err) {
        // A fuzzed id or workspace the index encoder refuses.
        error.TooLarge => return,
        error.OutOfMemory => return err,
    };
    const reread = try decodeHeader(a, again, again.len);
    try testing.expect(reread.stamp.same(header.stamp));
    try testing.expectEqual(header.entries.len, reread.entries.len);
    for (reread.entries, scopes.items) |entry, scope| {
        const rows = try decodeRows(a, again[entry.rows_offset..][0..entry.rows_len], entry);
        try testing.expectEqualStrings(try rowIds(a, scope.rows), try rowIds(a, rows));
    }
}

/// `framed` as one scope's rows and as the index lines after them: a first
/// page is the start of the whole scope, and a fold keeps a scope's rows.
fn checkRows(a: std.mem.Allocator, framed: []const u8) !void {
    for ([_]?[]const u8{ null, "/w" }) |workspace| {
        const entry: Header.Entry = .{ .workspace = workspace, .boundary = null, .rows_offset = 0, .rows_len = 0 };
        if (decodeRows(a, framed, entry)) |rows| {
            try expectScopeRows(workspace, rows);
            const first = try decodeFirstRows(a, framed, entry, 2);
            try testing.expectEqual(rows.len > 2, first.more);
            try testing.expectEqualStrings(try rowIds(a, rows[0..first.rows.len]), try rowIds(a, first.rows));
        } else |err| switch (err) {
            error.BadRecentFile => {},
            error.OutOfMemory => return err,
        }
        const start: Scope = .{ .workspace = workspace, .boundary = .{ .updated_ms = 5, .id = "m" }, .rows = &.{testRow("m", "/w", 5)} };
        const folded = try foldDelta(a, start, framed);
        try expectScopeRows(workspace, folded.rows);
        for (folded.rows) |row| try testing.expect(start.places(Key.of(&row)));
    }
}

fn expectScopeRows(workspace: ?[]const u8, rows: []const Summary) !void {
    try testing.expect(rows.len <= rows_per_scope);
    for (rows, 0..) |*row, i| {
        try testing.expect(scopeHolds(workspace, row));
        if (i > 0) try testing.expect(Key.before(Key.of(&rows[i - 1]), Key.of(row)));
    }
}

test "a recent file decodes or is refused on fuzzed bytes" {
    try testing.fuzz({}, fuzzRecentFile, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_recent_file.*) });
}

test "every saved input of the recent_file fuzz target starts with the length of the bytes it holds, within its buffer" {
    try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_recent_file, recent_file_buffer_bytes);
}

test {
    _ = store_tests;
}

/// A real store, written and read through the manager's front door.
const store_tests = struct {
    const api = @import("api.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    const message_types = [_][]const u8{ "user", "assistant" };
    const message: api.Event = .{ .item = .{ .type = "user", .data = "{\"text\":\"hi\"}" } };

    const Store = struct {
        tmp: testing.TmpDir,
        root_path: []u8,
        manager: *api.Manager,

        fn init(store: *Store) !void {
            try store.initCompactingAt(null);
        }

        /// A store whose index an append rewrites once it passes
        /// `index_compact_bytes`, when given, and half its lines are stale.
        fn initCompactingAt(store: *Store, index_compact_bytes: ?u64) !void {
            store.tmp = testing.tmpDir(.{ .iterate = true });
            errdefer store.tmp.cleanup();
            const base = try store.tmp.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(base);
            store.root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
            errdefer gpa.free(store.root_path);
            try store.tmp.dir.createDirPath(io, "sessions/v2");
            var options: @typeInfo(@TypeOf(api.Manager.init)).@"fn".param_types[2].? = .{ .root = store.root_path, .lock_wait_ms = 50, .message_types = &message_types };
            if (index_compact_bytes) |bytes| options.index_compact_bytes = bytes;
            store.manager = try api.Manager.init(gpa, io, options);
        }

        fn deinit(store: *Store) void {
            store.manager.deinit();
            gpa.free(store.root_path);
            store.tmp.cleanup();
        }

        /// A saved session whose newest message is at `updated_ms`.
        fn save(store: *Store, id: []const u8, workspace: []const u8, updated_ms: u64) !void {
            const s = try store.manager.openImport(.{ .id = id, .workspace = workspace, .host = .app, .created_ms = updated_ms - 1 });
            defer s.release();
            _ = try s.appendAt(&.{ .turn_started, message, .turn_committed }, updated_ms);
            try s.publishImport();
        }

        /// One more turn in session `id`, which makes it the newest.
        fn work(store: *Store, id: []const u8, workspace: []const u8) !void {
            const s = try store.manager.openResume(.{ .target = .{ .id = id }, .workspace = workspace, .host = .app });
            defer s.release();
            _ = try s.append(&.{ .turn_started, message, .turn_committed });
        }

        fn indexBytes(store: *Store) ![]u8 {
            return store.tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(64 << 20));
        }

        fn writeIndex(store: *Store, bytes: []const u8) !void {
            try store.tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = bytes });
        }

        fn recentBytes(store: *Store) ![]u8 {
            return store.tmp.dir.readFileAlloc(io, "sessions/v2/" ++ file_name, gpa, .limited(64 << 20));
        }

        fn writeRecent(store: *Store, bytes: []const u8) !void {
            try store.tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/" ++ file_name, .data = bytes });
        }

        /// The rows `list` shows first, as `rowFacts` gives them, `skip_id`
        /// left out.
        fn listed(store: *Store, arena: std.mem.Allocator, filter: Filter, limit: usize, skip_id: ?[]const u8) ![]const u8 {
            var page = try store.manager.list(gpa, filter, null, limit + 1);
            defer page.deinit();
            var kept: std.ArrayList(Summary) = .empty;
            for (page.items) |item| {
                if (skip_id) |skip| if (std.mem.eql(u8, skip, item.id)) continue;
                if (kept.items.len == limit) break;
                try kept.append(arena, .{ .id = try arena.dupe(u8, item.id), .role = item.role, .host = item.host, .workspace = "", .created_ms = 0, .updated_ms = item.updated_ms, .turns = item.turns });
            }
            return rowFacts(arena, kept.items);
        }

        /// The rows of the recent file's first page, as `rowFacts` gives
        /// them, or null when it cannot say.
        fn firstPage(store: *Store, arena: std.mem.Allocator, filter: Filter, limit: usize, skip_id: ?[]const u8) !?[]const u8 {
            var page = (try store.manager.recentPage(gpa, filter, limit, skip_id)) orelse return null;
            defer page.deinit();
            var kept: std.ArrayList(Summary) = .empty;
            for (page.items) |item| try kept.append(arena, .{ .id = try arena.dupe(u8, item.id), .role = item.role, .host = item.host, .workspace = "", .created_ms = 0, .updated_ms = item.updated_ms, .turns = item.turns });
            return try rowFacts(arena, kept.items);
        }

        /// The recent file's stamp, and `index.jsonl` as it is now.
        fn stampAndIndex(store: *Store) !struct { stamp: Stamp, index: std.Io.File.Stat } {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const stamp = (try currentStamp(&store.manager.env, arena_state.allocator())) orelse return error.NoRecentFile;
            return .{ .stamp = stamp, .index = try store.tmp.dir.statFile(io, "sessions/v2/index.jsonl", .{}) };
        }

        /// The recent file names `index.jsonl` as it is now.
        fn expectFileNamesIndex(store: *Store) !void {
            const now = try store.stampAndIndex();
            try testing.expectEqual(@as(u64, now.index.inode), now.stamp.inode);
            try testing.expect(now.stamp.covered <= now.index.size);
        }

        /// The recent file names all of `index.jsonl` as it is now, so a
        /// first page folds no line.
        fn expectFileCoversIndex(store: *Store) !void {
            const now = try store.stampAndIndex();
            try testing.expectEqual(@as(u64, now.index.inode), now.stamp.inode);
            try testing.expectEqual(now.index.size, now.stamp.covered);
        }

        /// Appends to the index a put for every session it holds whose log
        /// stamp names no log, as a lost write leaves it, so the next
        /// listing repairs each from its log.
        fn appendStaleEntries(store: *Store) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const index = try store.indexBytes();
            defer gpa.free(index);
            var grown: std.ArrayList(u8) = .empty;
            try grown.appendSlice(a, index);
            var lines = std.mem.splitScalar(u8, index, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const record = (try catalog.decodeRecord(a, try a.dupe(u8, index[line.ptr - index.ptr ..][0 .. line.len + 1]))) orelse continue;
                var put = switch (record) {
                    .put => |put| put,
                    else => continue,
                };
                put.log = .{ .len = 1, .mtime_ms = 1 };
                try catalog.encodeRecord(a, &grown, .{ .put = put });
            }
            try store.writeIndex(grown.items);
        }

        /// Every first page matches the listing's, for each scope and size.
        fn expectFirstPagesMatch(store: *Store, skip_id: ?[]const u8) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            const filters = [_]Filter{ .all, .{ .workspace = "/w1" }, .{ .workspace = "/w2" }, .{ .workspace = "/none" } };
            for (filters) |filter| {
                for ([_]usize{ 1, 3, 40 }) |limit| {
                    const first = (try store.firstPage(a, filter, limit, skip_id)) orelse return error.NoFirstPage;
                    try testing.expectEqualStrings(try store.listed(a, filter, limit, skip_id), first);
                }
            }
        }
    };

    fn idOf(buffer: []u8, i: usize) []const u8 {
        return std.mem.print(buffer, "s{d:0>11}", .{i}) catch unreachable;
    }

    /// `count` sessions alternating between `/w1` and `/w2`, one second apart.
    fn saveMany(store: *Store, count: usize) !void {
        for (0..count) |i| {
            var buffer: [16]u8 = undefined;
            try store.save(idOf(&buffer, i), if (i % 2 == 0) "/w1" else "/w2", 1_000_000 + i * 1000);
        }
    }

    test "a listing writes the recent file, and its first page is the listing's" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 9);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        try testing.expect((try store.firstPage(arena_state.allocator(), .all, 3, null)) == null);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        try store.expectFirstPagesMatch(null);
        try store.expectFirstPagesMatch("s00000000008");
    }

    test "a first page of the most rows a caller can ask for is the whole listing" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 5);
        var listed = try store.manager.list(gpa, .all, null, std.math.maxInt(usize));
        defer listed.deinit();
        var first = (try store.manager.recentPage(gpa, .all, std.math.maxInt(usize), null)).?;
        defer first.deinit();
        try testing.expectEqual(@as(usize, 5), first.items.len);
        for (listed.items, first.items) |want, got| try testing.expectEqualStrings(want.id, got.id);
    }

    test "a listing whose repairs write a lost index names that index in the recent file" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 9);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        try store.tmp.dir.deleteFile(io, "sessions/v2/index.jsonl");
        // The listing finds every session from its folder and writes each
        // one's entry into a new index.
        var repaired = try store.manager.list(gpa, .all, null, 3);
        repaired.deinit();
        try store.expectFileCoversIndex();
        try store.expectFirstPagesMatch(null);
    }

    test "a listing whose repairs make the index be rewritten names the new index in the recent file" {
        var store: Store = undefined;
        try store.initCompactingAt(1);
        defer store.deinit();
        try saveMany(&store, 6);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        const index = try store.indexBytes();
        defer gpa.free(index);
        for (0..6) |i| {
            var buffer: [16]u8 = undefined;
            try store.work(idOf(&buffer, i), if (i % 2 == 0) "/w1" else "/w2");
        }
        // Every entry behind its log and in the index twice, so the first
        // repair the listing appends makes it rewrite the index.
        const doubled = try std.mem.concat(gpa, u8, &.{ index, index });
        defer gpa.free(doubled);
        try store.writeIndex(doubled);
        const before = try store.tmp.dir.statFile(io, "sessions/v2/index.jsonl", .{});
        var repaired = try store.manager.list(gpa, .all, null, 3);
        repaired.deinit();
        const after = try store.tmp.dir.statFile(io, "sessions/v2/index.jsonl", .{});
        try testing.expect(before.inode != after.inode);
        try store.expectFileNamesIndex();
        try store.expectFirstPagesMatch(null);
    }

    test "a listing whose repairs refresh the recent file leaves it no older than the index those repairs left" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 100);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        try store.appendStaleEntries();
        var repaired = try store.manager.list(gpa, .all, null, 3);
        repaired.deinit();
        try store.expectFileCoversIndex();
        try store.expectFirstPagesMatch(null);
    }

    test "two processes that save at once while their appends refresh the recent file leave first pages that match the listing" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 4);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const before = (try currentStamp(&store.manager.env, arena_state.allocator())).?;
        // A second manager on the same store holds its own `index.lock`
        // handle, so the two exclude each other as two processes do.
        const other = try api.Manager.init(gpa, io, .{ .root = store.root_path, .lock_wait_ms = 2000, .message_types = &message_types });
        defer other.deinit();
        const Saver = struct {
            manager: *api.Manager,
            workspace: []const u8,
            first_ms: u64,
            err: ?anyerror = null,

            fn run(saver: *@This()) void {
                saver.saveAll() catch |err| {
                    saver.err = err;
                };
            }

            fn saveAll(saver: *@This()) !void {
                for (0..80) |i| {
                    var buffer: [24]u8 = undefined;
                    const id = try std.mem.print(&buffer, "{s}{d:0>10}", .{ saver.workspace[1..], i });
                    const updated_ms = saver.first_ms + i * 1000;
                    const s = try saver.manager.openImport(.{ .id = id, .workspace = saver.workspace, .host = .app, .created_ms = updated_ms - 1 });
                    defer s.release();
                    _ = try s.appendAt(&.{ .turn_started, message, .turn_committed }, updated_ms);
                    try s.publishImport();
                }
            }
        };
        var savers = [_]Saver{
            .{ .manager = store.manager, .workspace = "/w1", .first_ms = 2_000_000 },
            .{ .manager = other, .workspace = "/w2", .first_ms = 2_000_500 },
        };
        {
            var group: std.Io.Group = .init;
            // Waits for every saver that started, also when a later one
            // cannot start.
            defer group.cancel(io);
            for (&savers) |*saver| try group.concurrent(io, Saver.run, .{saver});
            try group.await(io);
        }
        for (savers) |saver| if (saver.err) |err| return err;
        const after = (try currentStamp(&store.manager.env, arena_state.allocator())).?;
        try testing.expect(after.covered > before.covered);
        try store.expectFirstPagesMatch(null);
    }

    test "a listing leaves a store with no session as it was" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try store.tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = "" });
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        var root = try store.tmp.dir.openDir(io, "sessions/v2", .{ .iterate = true });
        defer root.close(io);
        var names = root.iterate();
        while (try names.next(io)) |entry| try testing.expectEqualStrings("index.jsonl", entry.name);
    }

    test "a first page keeps every row that shares its last row's time, so a caller can break ties its own way" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        for ([_][]const u8{ "t1", "t2", "t3" }) |id| try store.save(id, "/w1", 5_000_000);
        try store.save("older", "/w1", 4_000_000);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try testing.expectEqualStrings("t1/1 t2/1 t3/1", (try store.firstPage(a, .{ .workspace = "/w1" }, 1, null)).?);
        try testing.expectEqualStrings("t1/1 t2/1 t3/1", (try store.firstPage(a, .{ .workspace = "/w1" }, 3, null)).?);
        try testing.expectEqualStrings("t1/1 t2/1 t3/1 older/1", (try store.firstPage(a, .{ .workspace = "/w1" }, 4, null)).?);
    }

    test "a first page whose last row's time runs past the file's boundary is not given" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        // More sessions at one time than a scope keeps: the ones past its
        // boundary tie with every row the file holds.
        for (0..rows_per_scope + 2) |i| {
            var buffer: [16]u8 = undefined;
            try store.save(idOf(&buffer, i), "/w1", 5_000_000);
        }
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        try testing.expect((try store.firstPage(arena_state.allocator(), .{ .workspace = "/w1" }, 3, null)) == null);
        // A newer session ends the tie inside the page.
        try store.save("newest", "/w1", 6_000_000);
        try testing.expectEqualStrings("newest/1", (try store.firstPage(arena_state.allocator(), .{ .workspace = "/w1" }, 1, null)).?);
    }

    test "a first page folds what was saved, worked on, and deleted after the file" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 6);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        const before = try store.recentBytes();
        defer gpa.free(before);

        try store.save("fresh", "/w2", 9_000_000);
        try store.work("s00000000000", "/w1");
        try store.manager.delete("s00000000005");
        // No listing ran since, so the file is the one written before.
        const after = try store.recentBytes();
        defer gpa.free(after);
        try testing.expectEqualSlices(u8, before, after);
        try store.expectFirstPagesMatch(null);
    }

    test "a first page leaves out a folder that is gone and reads a log that moved past its entry again" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 6);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        const index = try store.indexBytes();
        defer gpa.free(index);
        // A turn whose index line is lost, as a crash before the put leaves
        // it: the log is ahead of its entry, and the index is as before.
        try store.work("s00000000005", "/w2");
        try store.writeIndex(index);
        // A folder removed behind fx's back, with no tombstone.
        try store.tmp.dir.deleteTree(io, "sessions/v2/s00000000004");

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        try testing.expectEqualStrings("s00000000005/2 s00000000003/1 s00000000001/1", (try store.firstPage(a, .{ .workspace = "/w2" }, 3, null)).?);
        try testing.expectEqualStrings("s00000000002/1 s00000000000/1", (try store.firstPage(a, .{ .workspace = "/w1" }, 3, null)).?);
        try store.expectFirstPagesMatch(null);
    }

    test "a log a crash left ahead of its entry, past the rows a first page checks, takes its place at the next listing (D124)" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 6);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        const index = try store.indexBytes();
        defer gpa.free(index);
        try store.work("s00000000001", "/w2");
        try store.writeIndex(index);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        // Only a stat of every session would find it, which a first page
        // never does; its entry stands where the index has it.
        try testing.expectEqualStrings("s00000000005/1", (try store.firstPage(a, .all, 1, null)).?);
        try testing.expectEqualStrings("s00000000001/2", try store.listed(a, .all, 1, null));
        try testing.expectEqualStrings("s00000000001/2", (try store.firstPage(a, .all, 1, null)).?);
    }

    test "a damaged, cut, empty, or older recent file gives no first page, and the next listing writes it again" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 4);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        const good = try store.recentBytes();
        defer gpa.free(good);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const flipped_header = try a.dupe(u8, good);
        flipped_header[prefix_len + 2] ^= 0x10;
        const older = try a.dupe(u8, good);
        older[magic.len - 2] = '0';
        for ([_][]const u8{ flipped_header, older, good[0 .. good.len / 2], good[0..5], "" }) |bad| {
            try store.writeRecent(bad);
            for ([_]Filter{ .all, .{ .workspace = "/w1" }, .{ .workspace = "/w2" } }) |filter| {
                try testing.expect((try store.firstPage(a, filter, 3, null)) == null);
            }
            var relisted = try store.manager.list(gpa, .all, null, 3);
            relisted.deinit();
            try store.expectFirstPagesMatch(null);
        }
        // A damaged row is found by the reader of its own scope, which then
        // cannot say; a scope that reads other rows still answers right.
        const flipped_row = try a.dupe(u8, good);
        flipped_row[flipped_row.len - 20] ^= 0x10;
        try store.writeRecent(flipped_row);
        var refused: usize = 0;
        for ([_]Filter{ .all, .{ .workspace = "/w1" }, .{ .workspace = "/w2" } }) |filter| {
            const first = (try store.firstPage(a, filter, 3, null)) orelse {
                refused += 1;
                continue;
            };
            try testing.expectEqualStrings(try store.listed(a, filter, 3, null), first);
            try store.writeRecent(flipped_row);
        }
        try testing.expectEqual(@as(usize, 1), refused);
    }

    test "an index that a rename replaced gives no first page, and a rebuild writes the file for its new index" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 4);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        // The same bytes under a new file, as another fx's rewrite leaves them.
        const index = try store.indexBytes();
        defer gpa.free(index);
        try store.tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.copy", .data = index });
        try store.tmp.dir.rename("sessions/v2/index.copy", store.tmp.dir, "sessions/v2/index.jsonl", io);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        try testing.expect((try store.firstPage(arena_state.allocator(), .all, 3, null)) == null);
        _ = try store.manager.rebuild();
        try store.expectFirstPagesMatch(null);
    }

    /// A put line for a session with no folder, as another fx would append it.
    fn foreignPut(arena: std.mem.Allocator, out: *std.ArrayList(u8), i: usize) !void {
        var buffer: [16]u8 = undefined;
        const id = try arena.dupe(u8, std.mem.print(&buffer, "x{d:0>11}", .{i}) catch unreachable);
        try catalog.encodeRecord(arena, out, .{ .put = testRow(id, "/w1", 5_000 + i) });
    }

    test "a first page folds at most max_delta_bytes of lines appended after the file" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 4);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const index = try store.indexBytes();
        defer gpa.free(index);
        var grown: std.ArrayList(u8) = .empty;
        try grown.appendSlice(a, index);
        var i: usize = 0;
        while (grown.items.len - index.len <= max_delta_bytes / 2) : (i += 1) try foreignPut(a, &grown, i);
        try store.writeIndex(grown.items);
        // The appended sessions have no folder, so the page skips them. No
        // listing runs here: one would write the file for the grown index.
        try testing.expectEqualStrings("s00000000003/1 s00000000002/1 s00000000001/1", (try store.firstPage(a, .all, 3, null)).?);
        while (grown.items.len - index.len <= max_delta_bytes) : (i += 1) try foreignPut(a, &grown, i);
        try store.writeIndex(grown.items);
        try testing.expect((try store.firstPage(a, .all, 3, null)) == null);
    }

    test "index appends write the recent file again once the lines since pass refresh_after_bytes" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 4);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const env = &store.manager.env;
        const first = (try currentStamp(env, a)).?;
        var turns: usize = 0;
        while (true) : (turns += 1) {
            try store.work("s00000000001", "/w2");
            const now = (try currentStamp(env, a)).?;
            if (now.covered != first.covered) break;
            try testing.expect(turns < 1000);
        }
        const index = try store.indexBytes();
        defer gpa.free(index);
        // The turn that refreshed it may append one more line after.
        const refreshed = (try currentStamp(env, a)).?;
        try testing.expect(refreshed.covered <= index.len and index.len - refreshed.covered < refresh_after_bytes);
        try testing.expect(refreshed.covered - first.covered > refresh_after_bytes);
        try store.expectFirstPagesMatch(null);
    }

    test "a temporary file a kill left mid-write changes no first page, and a rebuild sweeps it once old" {
        var store: Store = undefined;
        try store.init();
        defer store.deinit();
        try saveMany(&store, 4);
        var page = try store.manager.list(gpa, .all, null, 3);
        page.deinit();
        const good = try store.recentBytes();
        defer gpa.free(good);
        try store.tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/.tmp/recent-0011223344556677", .data = good[0 .. good.len / 3] });
        try store.expectFirstPagesMatch(null);
        const long_ago: std.Io.Timestamp = .{ .nanoseconds = 1_000 * std.time.ns_per_s };
        try store.tmp.dir.setTimestamps(io, "sessions/v2/.tmp/recent-0011223344556677", .{ .follow_symlinks = false, .access_timestamp = .{ .new = long_ago }, .modify_timestamp = .{ .new = long_ago } });
        _ = try store.manager.rebuild();
        try testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "sessions/v2/.tmp/recent-0011223344556677", .{}));
        try store.expectFirstPagesMatch(null);
    }
};
