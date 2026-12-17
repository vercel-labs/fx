//! L3: the catalog, `index.jsonl`.
//!
//! The index is derived and rebuildable. It holds one checksummed line per
//! change: `put` (a session's summary), `opened` (a host opened it) and
//! `del` (a tombstone), appended under `index.lock` and never fsynced.
//! Folding it keeps the newest record per id; a tombstone is final, so a
//! deleted id never comes back (`tests/tla/session_manager/Catalog.tla` `NoResurrection`).
//! `list` and `resolve` reconcile the index with the published folders;
//! `rebuild` re-derives it from the folders and sweeps `.tmp` and `.trash`.
//!
//! Pure core: `encodeRecord`, `decodeRecord` and `Index.fold`.

const std = @import("std");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const log_mod = @import("log.zig");
const session_mod = @import("session.zig");
const diag = @import("diag.zig");
const lock_wait = @import("lock_wait.zig");
const testing_corpus = @import("testing_corpus.zig");
const recent_file = @import("recent.zig");

pub const index_name = "index.jsonl";
const index_tmp_name = "index.jsonl.tmp";
const lock_name = "index.lock";
/// How long an index write sleeps between tries of a held `index.lock`.
const index_lock_retry_ms: u64 = 5;

/// How much of the index's end `Catalog.resolveRecent` reads: about 600
/// entries of a few hundred bytes. Its cost stays the same however many
/// sessions are saved, about 3 ms when every entry names the workspace.
const recent_tail_bytes: u64 = 256 << 10;

/// A `.tmp` entry younger than this may be a publish in progress.
const sweep_after_ms: i64 = 60 * 60 * 1000;

const host_count = @typeInfo(schema.Host).@"enum".field_names.len;

pub const Summary = struct {
    id: []const u8,
    role: schema.Role,
    /// The host that created the session.
    host: schema.Host,
    /// The workspace in effect.
    workspace: []const u8,
    /// The workspace line 1 names: where the session was made (D113). Null
    /// in an entry an older fx wrote, which the next list reads again.
    origin: ?[]const u8 = null,
    /// Raw JSON string, as set.
    title: ?[]const u8 = null,
    /// Raw JSON string, as set (D18).
    language: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    created_ms: u64,
    updated_ms: u64,
    /// Turns that ended, committed or interrupted, but a turn that continues
    /// an earlier one (D111).
    turns: u64,
    /// For each host, the session's message time when that host last
    /// worked in it (D104, D110); older indexes hold the open time. 0 means
    /// never.
    opened_ms: [host_count]u64 = @splat(0),
    /// The log these facts were read from. A reader re-reads the log only
    /// when its own stamp differs, so an entry that a crash, an older build,
    /// or a missing write left behind is repaired on the next list instead of
    /// staying wrong (D107). Zero means an entry no reader can trust.
    log: session_mod.LogStamp = .{},
};

pub const Record = union(enum) {
    put: Summary,
    /// Read from indexes that older builds wrote; a resume now writes a
    /// whole `put` (D42).
    opened: struct { id: []const u8, host: schema.Host, ts_ms: u64 },
    del: struct { id: []const u8, ts_ms: u64 },
};

// ---------------------------------------------------------------------------
// Pure core

/// Appends one framed index line.
pub fn encodeRecord(gpa: std.mem.Allocator, out: *std.ArrayList(u8), record: Record) log_mod.FrameError!void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    switch (record) {
        .put => |p| {
            try payload.appendSlice(gpa, "{\"op\":\"put\",\"id\":");
            try schema.appendJsonString(gpa, &payload, p.id);
            try payload.print(gpa, ",\"role\":\"{s}\",\"host\":\"{s}\",\"workspace\":", .{ @tagName(p.role), @tagName(p.host) });
            try schema.appendJsonString(gpa, &payload, p.workspace);
            if (p.origin) |origin| {
                try payload.appendSlice(gpa, ",\"origin\":");
                try schema.appendJsonString(gpa, &payload, origin);
            }
            if (p.title) |title| {
                try payload.appendSlice(gpa, ",\"title\":");
                try payload.appendSlice(gpa, title);
            }
            if (p.language) |language| {
                try payload.appendSlice(gpa, ",\"language\":");
                try payload.appendSlice(gpa, language);
            }
            if (p.parent) |parent| {
                try payload.appendSlice(gpa, ",\"parent\":");
                try schema.appendJsonString(gpa, &payload, parent);
            }
            try payload.print(gpa, ",\"created\":{d},\"updated\":{d},\"turns\":{d},\"opened\":[", .{ p.created_ms, p.updated_ms, p.turns });
            for (p.opened_ms, 0..) |ts, i| {
                if (i > 0) try payload.append(gpa, ',');
                try payload.print(gpa, "{d}", .{ts});
            }
            try payload.append(gpa, ']');
            // The log the entry was made from, and the rules its time and
            // turn count follow. An entry without them or without its
            // origin, such as one an older fx wrote, is repaired by the next
            // list (D107, D110, D111, D113).
            try payload.print(gpa, ",\"log\":{d},\"log_mtime\":{d},\"updated_key\":\"{s}\",\"turns_key\":\"{s}\"", .{ p.log.len, p.log.mtime_ms, updated_key, turns_key });
        },
        .opened => |o| {
            try payload.appendSlice(gpa, "{\"op\":\"opened\",\"id\":");
            try schema.appendJsonString(gpa, &payload, o.id);
            try payload.print(gpa, ",\"host\":\"{s}\",\"ts\":{d}", .{ @tagName(o.host), o.ts_ms });
        },
        .del => |d| {
            try payload.appendSlice(gpa, "{\"op\":\"del\",\"id\":");
            try schema.appendJsonString(gpa, &payload, d.id);
            try payload.print(gpa, ",\"ts\":{d}", .{d.ts_ms});
        },
    }
    try log_mod.appendFramed(gpa, out, payload.items);
}

/// The rule a `put`'s `updated` follows: the newest message (D110). An entry
/// that names no rule, or another one, is re-read from its log by the next
/// list.
const updated_key = "message";

/// The rule a `put`'s `turns` follows: each turn that ended, with a turn a
/// later turn continues counted once (D111). An entry that names no rule, or
/// another one, is re-read from its log by the next list.
const turns_key = "ended";

/// Parses one index line, newline included. Null for a line that fails
/// its checksum or does not parse.
pub fn decodeRecord(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?Record {
    const payload = log_mod.checkFrame(line) catch return null;
    const object = try std.mem.concat(arena, u8, &.{ payload, "}" });
    const f = schema.Fields.parseObject(arena, object) catch |err| return unreadable(err);
    const op = f.req([]const u8, "op") catch |err| return unreadable(err);
    const id = f.req([]const u8, "id") catch |err| return unreadable(err);
    // The index is outside data: a hand-edited or corrupted line must never
    // carry a name into the session folder, so an id that is not a session id
    // rejects the line like a bad checksum does (R3.1, R3.2).
    if (!schema.validId(id)) return null;
    if (std.mem.eql(u8, op, "put")) {
        var summary: Summary = .{
            .id = id,
            .role = f.req(schema.Role, "role") catch |err| return unreadable(err),
            .host = f.req(schema.Host, "host") catch |err| return unreadable(err),
            .workspace = f.req([]const u8, "workspace") catch |err| return unreadable(err),
            .origin = f.opt([]const u8, "origin") catch |err| return unreadable(err),
            .title = f.raw("title"),
            .language = f.raw("language"),
            .parent = f.opt([]const u8, "parent") catch |err| return unreadable(err),
            .created_ms = f.req(u64, "created") catch |err| return unreadable(err),
            .updated_ms = f.req(u64, "updated") catch |err| return unreadable(err),
            .turns = f.req(u64, "turns") catch |err| return unreadable(err),
        };
        // An older build wrote no stamp, so the entry cannot be trusted and
        // the next list repairs it from the log (D107). Half a stamp is a
        // damaged line, not an absent one, so it rejects the line.
        const log_len: ?u64 = f.opt(u64, "log") catch |err| return unreadable(err);
        const log_mtime: ?u64 = f.opt(u64, "log_mtime") catch |err| return unreadable(err);
        if ((log_len == null) != (log_mtime == null)) return null;
        // An entry an older fx wrote holds the time of its newest activity
        // line, not of its newest message, so its stamp proves nothing
        // about its time: the next list repairs it, once (D110).
        const key = f.opt([]const u8, "updated_key") catch |err| return unreadable(err);
        // An entry an older fx wrote may count a continued turn twice, so it
        // is re-read once too (D111).
        const turns_rule = f.opt([]const u8, "turns_key") catch |err| return unreadable(err);
        // An entry an older fx wrote cannot say where the session was made,
        // so it is re-read once too (D113).
        const current = (if (key) |name| std.mem.eql(u8, name, updated_key) else false) and
            (if (turns_rule) |name| std.mem.eql(u8, name, turns_key) else false) and
            summary.origin != null;
        if (log_len) |len| {
            if (current) summary.log = .{ .len = len, .mtime_ms = log_mtime.? };
        }
        const opened = f.raw("opened") orelse return null;
        summary.opened_ms = plainTimes(opened) orelse blk: {
            const times = f.req([]const u64, "opened") catch |err| return unreadable(err);
            if (times.len != host_count) return null;
            break :blk times[0..host_count].*;
        };
        return .{ .put = summary };
    }
    if (std.mem.eql(u8, op, "opened")) {
        return .{ .opened = .{
            .id = id,
            .host = f.req(schema.Host, "host") catch |err| return unreadable(err),
            .ts_ms = f.req(u64, "ts") catch |err| return unreadable(err),
        } };
    }
    if (std.mem.eql(u8, op, "del")) {
        return .{ .del = .{ .id = id, .ts_ms = f.req(u64, "ts") catch |err| return unreadable(err) } };
    }
    return null;
}

/// A field that does not parse makes its index line unreadable, but
/// running out of memory while reading it stays an error.
fn unreadable(err: schema.BodyError) error{OutOfMemory}!?Record {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadBody => null,
    };
}

/// Pure: `opened` as `encodeRecord` writes it, `[t,t,...]` with one plain
/// unsigned number per host, read without a second JSON parse. Null for
/// anything else, which that parse then decides, so results never differ.
fn plainTimes(raw: []const u8) ?[host_count]u64 {
    if (raw.len < 2 or raw[0] != '[' or raw[raw.len - 1] != ']') return null;
    var times: [host_count]u64 = undefined;
    var it = std.mem.splitScalar(u8, raw[1 .. raw.len - 1], ',');
    for (&times) |*time| {
        const digits = it.next() orelse return null;
        if (digits.len == 0 or digits.len > 19 or (digits.len > 1 and digits[0] == '0')) return null;
        for (digits) |c| if (c < '0' or c > '9') return null;
        time.* = std.fmt.parseInt(u64, digits, 10) catch return null;
    }
    return if (it.next() == null) times else null;
}

const Entry = struct {
    summary: Summary,
    deleted: bool,
};

/// The folded index: the newest summary per id, and every tombstone.
/// Owns everything through its arena.
const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.array_hash_map.String(Entry) = .empty,
    /// Lines that failed their checksum or did not parse.
    damaged_lines: u64 = 0,
    /// Lines folded.
    lines: u64 = 0,

    fn deinit(index: *Index) void {
        index.arena.deinit();
    }

    /// Pure: about how large the index is with one line per id, from the
    /// `folded_bytes` it was folded from and the share of its lines that
    /// are still the newest of their id.
    fn liveBytes(index: *const Index, folded_bytes: usize) usize {
        if (index.lines == 0) return 0;
        // At most `folded_bytes`, so the cast holds.
        return @intCast(@as(u128, folded_bytes) * @min(index.entries.count(), index.lines) / index.lines);
    }

    /// Pure: folds index bytes. A bad line is counted and skipped; a torn
    /// final line is ignored.
    fn fold(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Index {
        var index: Index = .{ .arena = .init(gpa) };
        errdefer index.deinit();
        const arena = index.arena.allocator();
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            const record = (try decodeRecord(arena, bytes[at .. nl + 1])) orelse {
                index.damaged_lines += 1;
                continue;
            };
            index.lines += 1;
            try index.apply(record);
        }
        return index;
    }

    fn apply(index: *Index, record: Record) error{OutOfMemory}!void {
        const arena = index.arena.allocator();
        switch (record) {
            .put => |summary| {
                const slot = try index.entries.getOrPut(arena, summary.id);
                if (slot.found_existing) {
                    // A tombstone is final.
                    if (slot.value_ptr.deleted) return;
                    var merged = summary;
                    for (&merged.opened_ms, slot.value_ptr.summary.opened_ms) |*ts, old| ts.* = @max(ts.*, old);
                    slot.value_ptr.summary = merged;
                } else {
                    slot.value_ptr.* = .{ .summary = summary, .deleted = false };
                }
            },
            .opened => |o| if (index.entries.getPtr(o.id)) |entry| {
                const i = @backingInt(o.host);
                entry.summary.opened_ms[i] = @max(entry.summary.opened_ms[i], o.ts_ms);
            },
            .del => |d| {
                const slot = try index.entries.getOrPut(arena, d.id);
                if (!slot.found_existing) {
                    slot.value_ptr.summary = .{ .id = d.id, .role = .root, .host = .app, .workspace = "", .created_ms = d.ts_ms, .updated_ms = d.ts_ms, .turns = 0 };
                }
                slot.value_ptr.deleted = true;
            },
        }
    }

    fn recoveredSummary(index: *const Index, arena: std.mem.Allocator, id: []const u8, log: *const session_mod.Summary) error{OutOfMemory}!?Summary {
        if (!std.mem.eql(u8, id, log.identity.id)) return null;
        var recovered = try summaryFrom(arena, log);
        if (index.entries.getPtr(id)) |known| {
            recovered.opened_ms = known.summary.opened_ms;
        } else if (recovered.role == .root and (log.state.v1_source == null or log.identity.forked_from != null)) {
            // A fork is host work even when it copies the source's conversion marker (D104).
            recovered.opened_ms[@backingInt(recovered.host)] = recovered.created_ms;
        }
        return recovered;
    }

    fn isDeleted(index: *const Index, id: []const u8) bool {
        const entry = index.entries.get(id) orelse return false;
        return entry.deleted;
    }

    /// Pure: the live root session `target` names in `workspace`, or null.
    fn best(index: *const Index, workspace: []const u8, target: Target) ?*const Summary {
        var found: ?*const Summary = null;
        var found_key: u64 = 0;
        for (index.entries.values()) |*entry| {
            if (entry.deleted or entry.summary.role != .root) continue;
            if (!std.mem.eql(u8, entry.summary.workspace, workspace)) continue;
            const key = switch (target) {
                .last => entry.summary.updated_ms,
                .last_opened => |host| entry.summary.opened_ms[@backingInt(host)],
            };
            if (key == 0 and target == .last_opened) continue;
            // A tie resolves as `list` sorts: the smaller id first (D11).
            const better = found == null or key > found_key or
                (key == found_key and std.mem.lessThan(u8, entry.summary.id, found.?.id));
            if (better) {
                found = &entry.summary;
                found_key = key;
            }
        }
        return found;
    }
};

const LineKey = struct { op: []const u8, id: []const u8 };

/// Pure: the op and id an index line names, read from the start
/// `encodeRecord` writes, or null for a line that starts another way.
fn lineKey(line: []const u8) ?LineKey {
    const op_start = "{\"op\":\"";
    const id_start = "\",\"id\":\"";
    if (!std.mem.startsWith(u8, line, op_start)) return null;
    const rest = line[op_start.len..];
    const op_end = std.mem.findScalar(u8, rest, '"') orelse return null;
    if (!std.mem.startsWith(u8, rest[op_end..], id_start)) return null;
    const id_rest = rest[op_end + id_start.len ..];
    const id_end = std.mem.findScalar(u8, id_rest, '"') orelse return null;
    return .{ .op = rest[0..op_end], .id = id_rest[0..id_end] };
}

/// Pure: the lines of index `bytes` that a fold needs to pick `workspace`'s
/// `-c` session as a fold of all of them does, while it decodes few of
/// them: every line of each id whose newest line names the workspace or is
/// not a `put`, and every line that does not start as `encodeRecord` writes
/// it. A title cannot hold the workspace field, whose quotes it would
/// escape. A newest line that passes its checksum but does not decode, which
/// no fx writes, leaves its id out. Caller owns the lines.
fn linesNaming(gpa: std.mem.Allocator, bytes: []const u8, workspace: []const u8) error{OutOfMemory}![]u8 {
    var needle: std.ArrayList(u8) = .empty;
    defer needle.deinit(gpa);
    try needle.appendSlice(gpa, "\"workspace\":");
    try schema.appendJsonString(gpa, &needle, workspace);
    try needle.append(gpa, ',');
    // Whether each id's newest line, of those the fold can read, keeps it.
    var keep_id: std.StringHashMapUnmanaged(bool) = .empty;
    defer keep_id.deinit(gpa);
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
        const line = bytes[at .. nl + 1];
        const key = lineKey(line) orelse continue;
        if (!schema.validId(key.id)) continue;
        _ = log_mod.checkFrame(line) catch continue;
        const keep = !std.mem.eql(u8, key.op, "put") or std.mem.find(u8, line, needle.items) != null;
        try keep_id.put(gpa, key.id, keep);
    }
    var lines: std.ArrayList(u8) = .empty;
    errdefer lines.deinit(gpa);
    at = 0;
    while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
        const line = bytes[at .. nl + 1];
        // An id with no line the fold reads stays, and the fold counts its
        // lines as damaged.
        const keep = if (lineKey(line)) |key| keep_id.get(key.id) orelse true else true;
        if (keep) try lines.appendSlice(gpa, line);
    }
    return lines.toOwnedSlice(gpa);
}

/// Pure: `bytes` from its first whole line on, for bytes read from the
/// middle of the index, whose first line may be cut.
fn fromFirstWholeLine(bytes: []const u8) []const u8 {
    const nl = std.mem.findScalar(u8, bytes, '\n') orelse return bytes[bytes.len..];
    return bytes[nl + 1 ..];
}

// ---------------------------------------------------------------------------
// Effectful shell

const Error = error{ Busy, OutOfMemory } || storage.IoFault;

pub const Filter = union(enum) { all, workspace: []const u8 };

/// Where the next page of `list` starts.
pub const Cursor = struct {
    updated_ms: u64,
    id_buffer: [255]u8 = undefined,
    id_len: usize = 0,

    fn id(c: *const Cursor) []const u8 {
        return c.id_buffer[0..c.id_len];
    }
};

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    items: []Summary,
    next: ?Cursor,

    pub fn deinit(page: *Page) void {
        page.arena.deinit();
    }
};

pub const Target = union(enum) {
    /// The newest updated root session in the workspace, from any host.
    last,
    /// The root session this host last worked in, in the workspace (`-c`, D104).
    last_opened: schema.Host,
};

pub const Rebuilt = struct { sessions: u64, swept: u64 };

/// `index.lock`, opened once and kept for the manager's life (it is never
/// renamed or removed). The flock excludes other processes; `mutex`
/// excludes this process's threads, which share one open file and so one
/// flock. A crash drops both, as before.
pub const IndexLock = struct {
    mutex: std.Io.Mutex = .init,
    file: ?storage.File = null,
    /// An append folds the index to see whether to rewrite it only once it
    /// is twice this: its size with one line per id as this manager last
    /// folded or rewrote it, or its whole size when that fold found it too
    /// live to rewrite; 0 until then. So each fold is paid for by as many
    /// appended bytes.
    baseline_bytes: std.atomic.Value(usize) = .init(0),

    pub fn close(lock: *IndexLock, s: storage.Storage) void {
        if (lock.file) |file| s.closeFile(file);
        lock.file = null;
    }
};

pub const Catalog = struct {
    env: *const session_mod.Env,
    lock: *IndexLock,

    pub fn put(cat: Catalog, summary: Summary) Error!void {
        try cat.append(.{ .put = summary });
        cat.env.observeCatalog(summary.id, .index_put);
    }

    pub fn del(cat: Catalog, id: []const u8, ts_ms: u64) Error!void {
        try cat.append(.{ .del = .{ .id = id, .ts_ms = ts_ms } });
        cat.env.observeCatalog(id, .index_del);
    }

    /// Reads and folds the index without its lock. The file only grows,
    /// or is replaced whole by a rename, so a reader always sees a prefix
    /// of whole lines plus at most one torn line, which the fold ignores.
    /// Damaged lines are dropped by rewriting the index, reported once, and
    /// a rewrite the store refuses clears `write_allowed` for the pass.
    fn load(cat: Catalog, gpa: std.mem.Allocator, write_allowed: *bool) Error!Index {
        var stamp: recent_file.Stamp = undefined;
        return cat.loadStamped(gpa, write_allowed, &stamp);
    }

    /// As `load`, and says which bytes of which `index.jsonl` the fold holds.
    fn loadStamped(cat: Catalog, gpa: std.mem.Allocator, write_allowed: *bool, stamp: *recent_file.Stamp) Error!Index {
        const read = try cat.readIndex(gpa);
        const bytes = read.bytes;
        defer gpa.free(bytes);
        stamp.* = recent_file.Stamp.ofIndex(read.inode, bytes);
        var index = try Index.fold(gpa, bytes);
        errdefer index.deinit();
        cat.lock.baseline_bytes.store(index.liveBytes(bytes.len), .monotonic);
        if (index.damaged_lines > 0) {
            stamp.* = cat.rewriteDamaged(&index) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The fold already dropped the damaged lines, so the listing
                // is right without the rewrite; a store that will not take it,
                // whether its lock is held or its folder read-only, is a stale
                // index, not a failed command (R3.1, D107). Either way the
                // refusal stands for the whole pass, so no later write in it
                // waits out the lock again (R2.3).
                else => blk: {
                    write_allowed.* = false;
                    diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = "" });
                    break :blk stamp.*;
                },
            };
        }
        return index;
    }

    /// Drops the folded index's damaged lines from the file, under its lock.
    /// Returns the stamp of the file it wrote.
    fn rewriteDamaged(cat: Catalog, index: *Index) Error!recent_file.Stamp {
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const stamp = try cat.writeFresh(index);
        diag.report(cat.env.diagnostics, .{ .kind = .index_healed, .session_id = "", .count = index.damaged_lines });
        index.damaged_lines = 0;
        return stamp;
    }

    /// Root sessions, newest updated first, `limit` per page. Entries whose
    /// folder is gone are tombstoned and skipped (self-heal), and entries
    /// whose log no longer matches them are re-read from that log first, so a
    /// listing never shows a time or a turn count the log does not hold
    /// (D107).
    pub fn list(cat: Catalog, gpa: std.mem.Allocator, filter: Filter, cursor: ?Cursor, limit: usize) Error!Page {
        // One refusal to write means the store will not take writes now, such
        // as when another fx holds the index lock or the profile is read-only.
        // Each attempt can wait out the lock's deadline, so this pass tries
        // once and keeps the rest of its repairs in memory (R2.3, D107).
        var write_allowed = true;
        var stamp: recent_file.Stamp = undefined;
        var index = try cat.loadStamped(gpa, &write_allowed, &stamp);
        defer index.deinit();
        var page: Page = .{ .arena = .init(gpa), .items = &.{}, .next = null };
        errdefer page.deinit();
        const arena = page.arena.allocator();
        try cat.refreshStale(arena, &index, &write_allowed);
        const candidates = try sorted(arena, &index, filter, cursor);
        var items: std.ArrayList(Summary) = .empty;
        var i: usize = 0;
        while (i < candidates.len and items.items.len < limit) : (i += 1) {
            if (!try cat.healIfGone(candidates[i].id, &write_allowed)) continue;
            try items.append(arena, try copySummary(arena, candidates[i].*));
        }
        if (i < candidates.len and items.items.len == limit) {
            const last = items.items[items.items.len - 1];
            var next: Cursor = .{ .updated_ms = last.updated_ms, .id_len = last.id.len };
            @memcpy(next.id_buffer[0..last.id.len], last.id);
            page.next = next;
        }
        page.items = items.items;
        // The file holds this pass's fold, its repairs included, brought up to
        // the index's end. A repair the index took is a line past `stamp`,
        // which folds again to the same row; one the store refused, as while
        // another fx holds `index.lock`, is what the session's log says, and
        // a reader checks each row it shows against its log anyway (D107,
        // D124). The file takes no lock, so a busy index does not keep it
        // behind.
        cat.keepRecent(&index, stamp);
        return page;
    }

    /// The first `limit` root sessions of `filter`, newest first, as `list`
    /// returns them, plus every later one with the same time as the last, so
    /// a caller that breaks ties another way still finds its own first page
    /// in it. Null when the recent file cannot say (D124). Reads one block of
    /// that file and the index lines appended since it, never the whole
    /// index, and checks only the rows it returns: one whose folder is gone
    /// is left out, and one whose log moved past its entry is read again
    /// from that log, as `list` does. `skip_id`, such as the open session,
    /// is left out without taking a place. Writes nothing.
    pub fn recentPage(cat: Catalog, gpa: std.mem.Allocator, filter: Filter, limit: usize, skip_id: ?[]const u8) Error!?Page {
        // Most pages need their own rows and a few more; a page that rows
        // past those would fill is read again from every row. A scope never
        // holds more than `rows_per_scope`, however many a caller asks for.
        const first_rows = @min(limit *| 2 +| recent_spare_rows, recent_file.rows_per_scope);
        const read = (try cat.recentPageFrom(gpa, filter, limit, skip_id, first_rows)) orelse return null;
        return switch (read) {
            .page => |page| page,
            .cut => cat.recentPageAll(gpa, filter, limit, skip_id),
        };
    }

    fn recentPageAll(cat: Catalog, gpa: std.mem.Allocator, filter: Filter, limit: usize, skip_id: ?[]const u8) Error!?Page {
        const read = (try cat.recentPageFrom(gpa, filter, limit, skip_id, recent_file.rows_per_scope)) orelse return null;
        return switch (read) {
            .page => |page| page,
            .cut => null,
        };
    }

    const RecentRead = union(enum) {
        page: Page,
        /// The rows decoded did not fill the page, and more were left.
        cut,
    };

    /// `recentPage` from the scope's first `max_rows` rows, or null when the
    /// file cannot say.
    fn recentPageFrom(cat: Catalog, gpa: std.mem.Allocator, filter: Filter, limit: usize, skip_id: ?[]const u8, max_rows: usize) Error!?RecentRead {
        var page: Page = .{ .arena = .init(gpa), .items = &.{}, .next = null };
        errdefer page.deinit();
        const arena = page.arena.allocator();
        const read = (try recent_file.read(cat.env, arena, filter, max_rows)) orelse {
            page.deinit();
            return null;
        };
        const scope = read.scope;
        var waiting: std.ArrayList(Summary) = .empty;
        try waiting.appendSlice(arena, scope.rows);
        var shown: std.ArrayList(Summary) = .empty;
        var dropped = false;
        var next: usize = 0;
        while (next < waiting.items.len and pageTakes(shown.items, limit, waiting.items[next])) : (next += 1) {
            const row = waiting.items[next];
            if (skip_id) |skip| if (std.mem.eql(u8, skip, row.id)) continue;
            if (!try cat.folderPresent(row.id)) continue;
            const checked = try cat.checkedRow(arena, row);
            if (checked.updated_ms == row.updated_ms and checked.role == row.role and std.mem.eql(u8, checked.workspace, row.workspace)) {
                try shown.append(arena, checked);
                continue;
            }
            // Read again from its log, the row may sort elsewhere or leave
            // the scope; it stays only where the file can place it.
            if (!recent_file.scopeHolds(scope.workspace, &checked) or !scope.places(Key.of(&checked))) continue;
            if (shown.items.len > 0 and Key.before(Key.of(&checked), Key.of(&shown.items[shown.items.len - 1]))) {
                try recent_file.insertNewestFirst(arena, &shown, 0, checked);
                dropped = trimPage(&shown, limit) or dropped;
            } else {
                try recent_file.insertNewestFirst(arena, &waiting, next + 1, checked);
            }
        }
        const exhausted = next >= waiting.items.len;
        if (exhausted) if (scope.boundary) |boundary| {
            // Rows past the boundary, which the reader does not know, would
            // fill the page or share its last row's time.
            if (shown.items.len < limit or boundary.updated_ms == shown.items[limit - 1].updated_ms) {
                page.deinit();
                if (read.cut) return .cut;
                recent_file.reportUnused(cat.env, .page_past_boundary);
                return null;
            }
        };
        page.items = shown.items;
        if ((dropped or !exhausted or scope.boundary != null) and shown.items.len > 0) {
            const last = shown.items[shown.items.len - 1];
            var cursor: Cursor = .{ .updated_ms = last.updated_ms, .id_len = last.id.len };
            @memcpy(cursor.id_buffer[0..last.id.len], last.id);
            page.next = cursor;
        }
        return .{ .page = page };
    }

    /// Whether `id`'s folder is there, as `healIfGone` sees it, without the
    /// tombstone it writes: a reader of the recent file writes nothing.
    fn folderPresent(cat: Catalog, id: []const u8) Error!bool {
        if (!schema.validId(id)) return false;
        const st = cat.env.s.stat(cat.env.root, id) catch |err| return switch (err) {
            error.NotFound => false,
            else => |io_err| storage.ioFault(io_err),
        };
        return st.kind == .directory;
    }

    /// `row`, or the entry its log gives when the log moved past it, as
    /// `refreshStale` reads it (D107). A log that cannot be read leaves the
    /// row as it stands, as there.
    fn checkedRow(cat: Catalog, arena: std.mem.Allocator, row: Summary) error{OutOfMemory}!Summary {
        const stamp = cat.logStamp(row.id) orelse return row;
        if (stamp.same(row.log)) return row;
        var summary = session_mod.readSummary(cat.env, row.id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return row,
        };
        defer summary.deinit(cat.env.gpa);
        if (!std.mem.eql(u8, row.id, summary.identity.id)) return row;
        var recovered = try summaryFrom(arena, &summary);
        recovered.opened_ms = row.opened_ms;
        return recovered;
    }

    /// Resolves `.last` or `.last_opened{host}` to an id the caller owns.
    pub fn resolve(cat: Catalog, gpa: std.mem.Allocator, workspace: []const u8, target: Target) Error!?[]u8 {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        try cat.refreshStale(arena_state.allocator(), &index, &write_allowed);
        while (true) {
            const found = index.best(workspace, target) orelse return null;
            if (try cat.healIfGone(found.id, &write_allowed)) return try gpa.dupe(u8, found.id);
            // Gone: its tombstone is in the file now; forget it here too.
            index.entries.getPtr(found.id).?.deleted = true;
        }
    }

    /// `resolve` for `.last_opened{host}`, from only the index's last
    /// `recent_tail_bytes`, for a check that runs at every start (R2.2).
    /// Every fx, an older one too, appends a session's entry at each turn's
    /// start and end (D104, D107), and a rewrite ends with the entries worked
    /// in last, so a session the host worked in or that stopped lately is
    /// there. Older work is not found, and an entry is taken as it is: no log
    /// is read and nothing is written. The id is the caller's.
    pub fn resolveRecent(cat: Catalog, gpa: std.mem.Allocator, workspace: []const u8, host: schema.Host) Error!?[]u8 {
        const bytes = try cat.readIndexTail(gpa, recent_tail_bytes);
        defer gpa.free(bytes);
        const lines = try linesNaming(gpa, bytes, workspace);
        defer gpa.free(lines);
        var index = try Index.fold(gpa, lines);
        defer index.deinit();
        while (true) {
            const found = index.best(workspace, .{ .last_opened = host }) orelse return null;
            if (try cat.folderExists(found.id)) return try gpa.dupe(u8, found.id);
            index.entries.getPtr(found.id).?.deleted = true;
        }
    }

    pub fn isDeleted(cat: Catalog, gpa: std.mem.Allocator, id: []const u8) Error!bool {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        return index.isDeleted(id);
    }

    /// Re-derives the index from the session folders under `index.lock`,
    /// keeping tombstones and each host's open times from the old index,
    /// then sweeps `.trash` and old `.tmp` entries.
    pub fn rebuild(cat: Catalog, gpa: std.mem.Allocator) Error!Rebuilt {
        const env = cat.env;
        const s = env.s;
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const old_bytes = (try cat.readIndex(gpa)).bytes;
        defer gpa.free(old_bytes);
        var old = try Index.fold(gpa, old_bytes);
        defer old.deinit();

        var fresh: Index = .{ .arena = .init(gpa) };
        defer fresh.deinit();
        const arena = fresh.arena.allocator();
        var sessions: u64 = 0;
        var listing = s.list(env.root);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (entry.kind != .directory or !schema.validId(entry.name)) continue;
            if (old.isDeleted(entry.name)) continue;
            const id = try arena.dupe(u8, entry.name);
            var summary = session_mod.readSummary(env, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Damaged or unreadable: listed by id so it can be recovered.
                else => {
                    try fresh.apply(.{ .put = .{ .id = id, .role = .root, .host = .app, .workspace = "", .created_ms = 0, .updated_ms = 0, .turns = 0 } });
                    sessions += 1;
                    continue;
                },
            };
            defer summary.deinit(gpa);
            const derived = try old.recoveredSummary(arena, id, &summary) orelse continue;
            try fresh.apply(.{ .put = derived });
            sessions += 1;
        }
        if (env.isPlanted(.rebuild_resurrects)) try cat.plantedResurrect(&fresh);
        var it = old.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.deleted) try fresh.apply(.{ .del = .{ .id = try arena.dupe(u8, kv.key_ptr.*), .ts_ms = kv.value_ptr.summary.updated_ms } });
        }
        _ = try cat.writeFresh(&fresh);
        const swept = try cat.sweep();
        if (swept > 0) diag.report(env.diagnostics, .{ .kind = .rebuild_swept, .session_id = "", .count = swept });
        env.observeCatalog("", .rebuilt);
        return .{ .sessions = sessions, .swept = swept };
    }

    /// Hooks only: the planted Catalog bug lists `.trash` entries as live.
    fn plantedResurrect(cat: Catalog, fresh: *Index) Error!void {
        const s = cat.env.s;
        const trash = s.openDir(cat.env.root, ".trash") catch return;
        defer s.closeDir(trash);
        var listing = s.list(trash);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (!schema.validId(entry.name)) continue;
            const id = try fresh.arena.allocator().dupe(u8, entry.name);
            try fresh.apply(.{ .put = .{ .id = id, .role = .root, .host = .app, .workspace = "/w", .created_ms = 0, .updated_ms = 0, .turns = 0 } });
        }
    }

    // -- internals -----------------------------------------------------------

    fn append(cat: Catalog, record: Record) Error!void {
        const gpa = cat.env.gpa;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        encodeRecord(gpa, &line, record) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.Io,
        };
        const size = try cat.appendLocked(line.items) orelse return;
        // The recent file takes no lock, so other writers of the index do
        // not wait while it is folded and written (D124).
        cat.refreshRecent(size);
    }

    /// Appends `line` to the index under `index.lock`, and rewrites the index
    /// once enough of it is stale. Returns the index's length after the
    /// line, or null when it rewrote the index, which writes the recent file
    /// for the new one.
    fn appendLocked(cat: Catalog, line: []const u8) Error!?u64 {
        const env = cat.env;
        const s = env.s;
        const gpa = env.gpa;
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const file = s.openFile(env.root, index_name, .read_write) catch |err| switch (err) {
            error.NotFound => s.createFile(env.root, index_name) catch |io_err| return storage.ioFault(io_err),
            else => |io_err| return storage.ioFault(io_err),
        };
        defer s.closeDerived(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        // A crash may have left half a line; never glue a record onto it.
        const end = log_mod.lastLineEnd(s, file, len) catch |io_err| return storage.ioFault(io_err);
        if (end != len) s.setLength(file, end) catch |io_err| return storage.ioFault(io_err);
        s.writeAt(file, line, end) catch |io_err| return storage.ioFault(io_err);
        const size = end + line.len;
        if (size <= env.options.index_compact_bytes or size <= 2 * cat.lock.baseline_bytes.load(.monotonic)) return size;
        const bytes = (try cat.readIndex(gpa)).bytes;
        defer gpa.free(bytes);
        var index = try Index.fold(gpa, bytes);
        defer index.deinit();
        // Rewritten once at least half its lines are stale; otherwise looked
        // at again only once it has doubled, so each fold is paid for by as
        // many appended bytes and a live index is not rewritten every time.
        if (bytes.len >= 2 * index.liveBytes(bytes.len)) {
            _ = try cat.writeFresh(&index);
            return null;
        }
        cat.lock.baseline_bytes.store(bytes.len, .monotonic);
        return size;
    }

    /// Writes the recent file again from its own rows and the lines appended
    /// since, once those pass `recent_file.refresh_after_bytes`, so a first page
    /// never folds more than `recent_file.max_delta_bytes` however many windows
    /// write (D124). `size` is the index's length after the caller's append.
    /// Best effort: the append already landed, and the file only saves time.
    fn refreshRecent(cat: Catalog, size: u64) void {
        var arena_state = std.heap.ArenaAllocator.init(cat.env.gpa);
        defer arena_state.deinit();
        const current = (recent_file.currentStamp(cat.env, arena_state.allocator()) catch return) orelse return;
        if (current.covered >= size or size - current.covered <= recent_file.refresh_after_bytes) return;
        recent_file.refreshFile(cat.env, recent_refresh_max_delta_bytes);
    }

    /// Replaces the index with one line per id, atomically: a temporary
    /// file, synced, renamed over the old one, and writes the recent file
    /// for it. Caller holds `index.lock`. Returns the new index's stamp.
    fn writeFresh(cat: Catalog, index: *const Index) Error!recent_file.Stamp {
        const env = cat.env;
        const s = env.s;
        const gpa = env.gpa;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        // Oldest message first, `list`'s order reversed with its own sort,
        // so the entries worked in last end the file, where `resolveRecent`
        // reads. A host's open time is its message time then (D110). The
        // fold itself does not depend on the order.
        const newest_first = try gpa.alloc(*const Summary, index.entries.count());
        defer gpa.free(newest_first);
        for (newest_first, index.entries.values()) |*slot, *entry| slot.* = &entry.summary;
        std.mem.sortUnstable(*const Summary, newest_first, {}, newerFirst);
        var remaining = newest_first.len;
        while (remaining > 0) {
            remaining -= 1;
            const entry: *const Entry = @fieldParentPtr("summary", newest_first[remaining]);
            const record: Record = if (entry.deleted)
                .{ .del = .{ .id = entry.summary.id, .ts_ms = entry.summary.updated_ms } }
            else
                .{ .put = entry.summary };
            encodeRecord(gpa, &bytes, record) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.Io,
            };
        }
        s.deleteFile(env.root, index_tmp_name) catch |err| switch (err) {
            error.NotFound => {},
            else => |io_err| return storage.ioFault(io_err),
        };
        const file = s.createFile(env.root, index_tmp_name) catch |io_err| return storage.ioFault(io_err);
        defer s.closeFile(file);
        if (bytes.items.len > 0) s.writeAt(file, bytes.items, 0) catch |io_err| return storage.ioFault(io_err);
        s.sync(file) catch |io_err| return storage.ioFault(io_err);
        const inode = (s.statFile(file) catch |io_err| return storage.ioFault(io_err)).inode;
        s.rename(env.root, index_tmp_name, env.root, index_name) catch |io_err| return storage.ioFault(io_err);
        cat.lock.baseline_bytes.store(bytes.items.len, .monotonic);
        s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
        const stamp = recent_file.Stamp.ofIndex(inode, bytes.items);
        cat.keepRecent(index, stamp);
        return stamp;
    }

    /// Writes the recent file of the folded `index`, which the index bytes
    /// `stamp` name, and of the lines appended to the index since, such as
    /// the listing's own repairs, unless the file already holds that (D124).
    /// An index that a rename replaced since gets no file here: its writer
    /// writes one, or the next listing does. A store with no session and no
    /// file gets none, so a listing leaves an empty store as it was. Best
    /// effort, as `recent_file.write` is: running out of memory here costs
    /// only the time the file saves.
    fn keepRecent(cat: Catalog, index: *const Index, stamp: recent_file.Stamp) void {
        var arena_state = std.heap.ArenaAllocator.init(cat.env.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const appended = (recent_file.since(cat.env, arena, stamp, recent_refresh_max_delta_bytes) catch return) orelse return;
        const current = recent_file.currentStamp(cat.env, arena) catch return;
        if (current) |held| if (held.same(appended.stamp)) return;
        var roots: std.ArrayList(Summary) = .empty;
        for (index.entries.values()) |entry| {
            if (entry.deleted or entry.summary.role != .root) continue;
            roots.append(arena, entry.summary) catch return;
        }
        if (roots.items.len == 0 and current == null and !recent_file.exists(cat.env)) return;
        const built = recent_file.buildScopes(arena, roots.items, recent_file.rows_per_scope) catch return;
        const caught_up = if (appended.lines.len == 0) built else recent_file.refresh(arena, built, appended.lines, recent_file.rows_per_scope) catch return;
        recent_file.write(cat.env, appended.stamp, caught_up);
    }

    /// The whole index file, empty when there is none, and the file it was
    /// read from (0 for none). Caller owns the bytes.
    fn readIndex(cat: Catalog, gpa: std.mem.Allocator) Error!struct { bytes: []u8, inode: u64 } {
        const s = cat.env.s;
        const file = s.openFile(cat.env.root, index_name, .read_only) catch |err| return switch (err) {
            error.NotFound => .{ .bytes = try gpa.alloc(u8, 0), .inode = 0 },
            else => |io_err| storage.ioFault(io_err),
        };
        defer s.closeFile(file);
        const st = s.statFile(file) catch |io_err| return storage.ioFault(io_err);
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(gpa);
        try bytes.resize(gpa, @intCast(st.size));
        const n = s.readAt(file, bytes.items, 0) catch |io_err| return storage.ioFault(io_err);
        // Shorter only if a writer cut a torn tail meanwhile.
        bytes.shrinkRetainingCapacity(n);
        return .{ .bytes = try bytes.toOwnedSlice(gpa), .inode = st.inode };
    }

    /// The index's whole lines that start in its last `max_bytes`; empty when
    /// there is none. Caller owns it.
    fn readIndexTail(cat: Catalog, gpa: std.mem.Allocator, max_bytes: u64) Error![]u8 {
        const s = cat.env.s;
        const file = s.openFile(cat.env.root, index_name, .read_only) catch |err| return switch (err) {
            error.NotFound => try gpa.alloc(u8, 0),
            else => |io_err| storage.ioFault(io_err),
        };
        defer s.closeFile(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        const start = len -| max_bytes;
        const bytes = try gpa.alloc(u8, @intCast(len - start));
        defer gpa.free(bytes);
        const n = s.readAt(file, bytes, start) catch |io_err| return storage.ioFault(io_err);
        const lines = if (start == 0) bytes[0..n] else fromFirstWholeLine(bytes[0..n]);
        return gpa.dupe(u8, lines);
    }

    /// Whether `id`'s folder is there, checked without a write, unlike
    /// `healIfGone`.
    fn folderExists(cat: Catalog, id: []const u8) Error!bool {
        const st = cat.env.s.stat(cat.env.root, id) catch |err| return switch (err) {
            error.NotFound => false,
            else => |io_err| storage.ioFault(io_err),
        };
        return st.kind == .directory;
    }

    fn acquireIndexLock(cat: Catalog) Error!storage.File {
        const env = cat.env;
        const s = env.s;
        cat.lock.mutex.lockUncancelable(s.io);
        errdefer cat.lock.mutex.unlock(s.io);
        const file = cat.lock.file orelse blk: {
            const opened_file = s.openFile(env.root, lock_name, .read_write) catch |err| switch (err) {
                error.NotFound => s.createFile(env.root, lock_name) catch |create_err| switch (create_err) {
                    // Another process created it first.
                    error.AlreadyExists => s.openFile(env.root, lock_name, .read_write) catch |io_err| return storage.ioFault(io_err),
                    else => |io_err| return storage.ioFault(io_err),
                },
                else => |io_err| return storage.ioFault(io_err),
            };
            cat.lock.file = opened_file;
            break :blk opened_file;
        };
        const wait: lock_wait.Wait = .{ .budget_ms = env.options.lock_wait_ms, .retry_ms = index_lock_retry_ms };
        const started = std.Io.Timestamp.now(s.io, .awake);
        var sleeps: u64 = 0;
        // flock has no timed wait, so the wait polls a non-blocking try between short sleeps.
        while (!(s.tryLock(file) catch |io_err| return storage.ioFault(io_err))) : (sleeps += 1) {
            const elapsed_ms = lock_wait.elapsedMs(started, std.Io.Timestamp.now(s.io, .awake));
            switch (lock_wait.afterFailedTry(wait, elapsed_ms, sleeps)) {
                .give_up => return error.Busy,
                .sleep_ms => |ms| s.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return error.Busy,
            }
        }
        return file;
    }

    fn releaseIndexLock(cat: Catalog, file: storage.File) void {
        cat.env.s.unlock(file);
        cat.lock.mutex.unlock(cat.env.s.io);
    }

    /// Publication precedes the first index write. A crash between them
    /// leaves no row to check (`tests/tla/session_manager/Catalog.tla` AllLiveListed).
    fn collectMissing(cat: Catalog, arena: std.mem.Allocator, index: *const Index, stale: *std.ArrayList([]const u8)) Error!void {
        const s = cat.env.s;
        const root = s.reopenDir(cat.env.root) catch |err| return storage.ioFault(err);
        defer s.closeDir(root);
        var listing = s.list(root);
        while (listing.next() catch |err| return storage.ioFault(err)) |entry| {
            if (entry.kind != .directory or !schema.validId(entry.name)) continue;
            if (index.entries.contains(entry.name)) continue;
            try stale.append(arena, try arena.dupe(u8, entry.name));
        }
    }

    /// Read only logs with a missing or stale entry (D107).
    fn refreshStale(cat: Catalog, arena: std.mem.Allocator, index: *Index, write_allowed: *bool) Error!void {
        var stale: std.ArrayList([]const u8) = .empty;
        try cat.collectMissing(arena, index, &stale);
        var it = index.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (entry.deleted or entry.summary.role != .root) continue;
            const stamp = cat.logStamp(entry.summary.id) orelse continue;
            if (stamp.same(entry.summary.log)) continue;
            try stale.append(arena, kv.key_ptr.*);
        }
        for (stale.items) |id| {
            var summary = session_mod.readSummary(cat.env, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Unreadable or damaged: the entry stands, and the doctor's
                // recover path is where it gets fixed (D70).
                else => continue,
            };
            defer summary.deinit(cat.env.gpa);
            const fixed = try index.recoveredSummary(arena, id, &summary) orelse continue;
            try index.apply(.{ .put = fixed });
            // The listing already holds the repaired entry, so a store that
            // will not take the write, such as one whose index lock another
            // fx holds or one that is read-only, records a stale index and
            // returns the right answer anyway (R2.1, D107).
            if (!write_allowed.*) {
                diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                continue;
            }
            cat.put(fixed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    write_allowed.* = false;
                    diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                },
            };
        }
    }

    /// The log's stamp for `id`, which a cached entry must match, or null
    /// when there is no log to match. A session whose folder or log cannot be
    /// read is no reason to fail the whole listing, so this probe answers
    /// null and says so in the trace; the entry then stands as it is, and the
    /// heal, the live listing, or the doctor report that session by its own
    /// rules (R3.1).
    fn logStamp(cat: Catalog, id: []const u8) ?session_mod.LogStamp {
        if (!schema.validId(id)) return null;
        const s = cat.env.s;
        const dir = s.openDir(cat.env.root, id) catch |err| switch (err) {
            error.NotFound => return null,
            else => {
                diag.report(cat.env.diagnostics, .{ .kind = .index_unreadable, .session_id = id });
                return null;
            },
        };
        defer s.closeDir(dir);
        const st = s.stat(dir, "log.jsonl") catch |err| switch (err) {
            error.NotFound => return null,
            else => {
                diag.report(cat.env.diagnostics, .{ .kind = .index_unreadable, .session_id = id });
                return null;
            },
        };
        if (st.kind != .file) return null;
        return .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 };
    }

    fn healIfGone(cat: Catalog, id: []const u8, write_allowed: *bool) Error!bool {
        const s = cat.env.s;
        const present = if (s.stat(cat.env.root, id)) |st| st.kind == .directory else |err| switch (err) {
            error.NotFound => false,
            else => |io_err| return storage.ioFault(io_err),
        };
        if (present) return true;
        if (!write_allowed.*) {
            diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
            return false;
        }
        cat.del(id, nowMs(cat.env)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Its folder is gone, so the listing leaves it out either way; a
            // store that will not take the tombstone is a stale index, not a
            // failed command (R3.1, D107).
            else => {
                write_allowed.* = false;
                diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                return false;
            },
        };
        diag.report(cat.env.diagnostics, .{ .kind = .index_healed, .session_id = id, .count = 1 });
        cat.env.observeCatalog(id, .healed);
        return false;
    }

    /// The live roots `filter` keeps that follow `cursor`, newest first,
    /// pointing into `index`.
    fn sorted(arena: std.mem.Allocator, index: *const Index, filter: Filter, cursor: ?Cursor) error{OutOfMemory}![]const *const Summary {
        var out: std.ArrayList(*const Summary) = .empty;
        for (index.entries.values()) |*entry| {
            if (entry.deleted or entry.summary.role != .root) continue;
            switch (filter) {
                .all => {},
                .workspace => |w| if (!std.mem.eql(u8, entry.summary.workspace, w)) continue,
            }
            if (cursor) |c| if (!isAfter(entry.summary, c)) continue;
            try out.append(arena, &entry.summary);
        }
        sortNewestFirst(out.items);
        return out.items;
    }

    /// Removes `.trash` entries, and `.tmp` entries old enough that no
    /// publish can still be writing them. Caller holds `index.lock`.
    fn sweep(cat: Catalog) Error!u64 {
        const env = cat.env;
        const s = env.s;
        var swept: u64 = 0;
        const now = std.math.cast(i64, nowMs(env)) orelse std.math.maxInt(i64);
        for ([_][]const u8{ ".trash", ".tmp" }) |folder| {
            const dir = s.openDir(env.root, folder) catch |err| switch (err) {
                error.NotFound => continue,
                else => |io_err| return storage.ioFault(io_err),
            };
            defer s.closeDir(dir);
            var names: std.ArrayList([]u8) = .empty;
            defer {
                for (names.items) |n| env.gpa.free(n);
                names.deinit(env.gpa);
            }
            var listing = s.list(dir);
            while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
                try names.append(env.gpa, try env.gpa.dupe(u8, entry.name));
            }
            for (names.items) |name| {
                if (!schema.validId(name)) continue;
                if (std.mem.eql(u8, folder, ".tmp")) {
                    const st = s.stat(dir, name) catch continue;
                    // A file system can report any time; a far one must not overflow (R3.1).
                    if (now -| st.mtime_ms < sweep_after_ms) continue;
                }
                s.deleteTree(dir, name) catch |io_err| return storage.ioFault(io_err);
                swept += 1;
            }
        }
        return swept;
    }
};

const Key = recent_file.Key;

/// Rows a first page decodes past twice its size, for the open session, rows
/// whose folder is gone, and rows that share the last one's time.
const recent_spare_rows: usize = 16;

/// The most appended index bytes a writer folds into the recent file: twice
/// the reader's bound. Past it the file is far behind, and the next full
/// listing writes it from the whole index instead.
const recent_refresh_max_delta_bytes: u64 = 2 * recent_file.max_delta_bytes;

/// Whether a first page of `limit` rows that holds `shown` still takes
/// `row`, the next one: until it is full, and then while rows share the
/// time of its last.
fn pageTakes(shown: []const Summary, limit: usize, row: Summary) bool {
    if (shown.len < limit) return true;
    return row.updated_ms == shown[limit - 1].updated_ms;
}

/// Cuts `shown` back to `limit` rows and the ones that share the last one's
/// time. Says whether it cut any.
fn trimPage(shown: *std.ArrayList(Summary), limit: usize) bool {
    if (shown.items.len <= limit) return false;
    var keep = limit;
    while (keep < shown.items.len and shown.items[keep].updated_ms == shown.items[limit - 1].updated_ms) keep += 1;
    if (keep == shown.items.len) return false;
    shown.shrinkRetainingCapacity(keep);
    return true;
}

fn nowMs(env: *const session_mod.Env) u64 {
    return std.math.cast(u64, std.Io.Timestamp.now(env.s.io, .real).toMilliseconds()) orelse 0;
}

/// Newest update first, then the smaller id, the order every listing shows.
/// Ids are unique, so the order is total: no stable sort is needed.
pub fn sortNewestFirst(items: []*const Summary) void {
    std.mem.sortUnstable(*const Summary, items, {}, newerFirst);
}

fn newerFirst(_: void, a: *const Summary, b: *const Summary) bool {
    if (a.updated_ms != b.updated_ms) return a.updated_ms > b.updated_ms;
    return std.mem.lessThan(u8, a.id, b.id);
}

/// Whether `s` sorts after the cursor's entry.
fn isAfter(s: Summary, c: Cursor) bool {
    if (s.updated_ms != c.updated_ms) return s.updated_ms < c.updated_ms;
    return std.mem.lessThan(u8, c.id(), s.id);
}

fn copySummary(arena: std.mem.Allocator, s: Summary) error{OutOfMemory}!Summary {
    var copy = s;
    copy.id = try arena.dupe(u8, s.id);
    copy.workspace = try arena.dupe(u8, s.workspace);
    if (s.origin) |o| copy.origin = try arena.dupe(u8, o);
    if (s.title) |t| copy.title = try arena.dupe(u8, t);
    if (s.language) |l| copy.language = try arena.dupe(u8, l);
    if (s.parent) |p| copy.parent = try arena.dupe(u8, p);
    return copy;
}

/// The index record for a session read from its folder.
fn summaryFrom(arena: std.mem.Allocator, summary: *const session_mod.Summary) error{OutOfMemory}!Summary {
    const identity = &summary.identity;
    const state = &summary.state;
    // A saved workspace that is not text leaves line 1's in effect.
    const workspace = if (state.workspace) |raw|
        (try schema.jsonText(arena, raw)) orelse identity.workspace
    else
        identity.workspace;
    return .{
        .id = try arena.dupe(u8, identity.id),
        .role = identity.role,
        .host = identity.host,
        .workspace = try arena.dupe(u8, workspace),
        .origin = try arena.dupe(u8, identity.workspace),
        .title = if (state.title) |t| try arena.dupe(u8, t) else null,
        .language = if (state.language) |l| try arena.dupe(u8, l) else null,
        .parent = if (identity.parent) |p| try arena.dupe(u8, p) else null,
        .created_ms = summary.created_ms,
        .updated_ms = summary.updated_ms,
        .turns = state.listedTurns(),
        .log = summary.log,
    };
}

// ---------------------------------------------------------------------------
// Tests (pure)

const testing = std.testing;
const testing_allocator = @import("testing_allocator.zig");

fn sample(id: []const u8, updated: u64) Summary {
    return .{ .id = id, .role = .root, .host = .app, .workspace = "/w", .origin = "/w", .created_ms = 1, .updated_ms = updated, .turns = 2 };
}

test "records round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var summary = sample("abc", 7);
    summary.title = "\"a \\\"title\\\"\"";
    summary.parent = "p";
    summary.opened_ms[@backingInt(schema.Host.ask)] = 9;
    try encodeRecord(arena.allocator(), &out, .{ .put = summary });
    try encodeRecord(arena.allocator(), &out, .{ .opened = .{ .id = "abc", .host = .acp, .ts_ms = 10 } });
    try encodeRecord(arena.allocator(), &out, .{ .del = .{ .id = "abc", .ts_ms = 11 } });
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    const put = (try decodeRecord(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ lines.next().?, "\n" }))).?.put;
    try testing.expectEqualStrings("\"a \\\"title\\\"\"", put.title.?);
    try testing.expectEqual(@as(u64, 9), put.opened_ms[@backingInt(schema.Host.ask)]);
    const opened = (try decodeRecord(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ lines.next().?, "\n" }))).?.opened;
    try testing.expectEqual(schema.Host.acp, opened.host);
    const del = (try decodeRecord(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ lines.next().?, "\n" }))).?.del;
    try testing.expectEqual(@as(u64, 11), del.ts_ms);
}

test "a put names the rule of its time, and one that names no rule or another is re-read (D110)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var summary = sample("abc", 7);
    summary.log = .{ .len = 40, .mtime_ms = 9 };
    var out: std.ArrayList(u8) = .empty;
    try encodeRecord(a, &out, .{ .put = summary });
    try testing.expect(std.mem.find(u8, out.items, "\"updated_key\":\"message\"") != null);
    const written = (try decodeRecord(a, out.items)).?.put;
    try testing.expectEqual(@as(u64, 40), written.log.len);
    try testing.expectEqual(@as(u64, 9), written.log.mtime_ms);

    // As an older fx wrote it: the same stamp, a time from its newest
    // activity line, and no rule. Its stamp may match its log, but its time
    // is not the newest message's, so the next list must read the log.
    const prefix = "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":7,\"turns\":2,\"opened\":[0,0,0,0,0],\"log\":40,\"log_mtime\":9";
    for ([_][]const u8{ "", ",\"updated_key\":\"activity\"" }) |rule| {
        var older: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(a, &older, try std.mem.concat(a, u8, &.{ prefix, rule }));
        const put = (try decodeRecord(a, older.items)).?.put;
        try testing.expectEqual(@as(u64, 7), put.updated_ms);
        try testing.expect(!put.log.same(.{ .len = 40, .mtime_ms = 9 }));
    }
}

test "a put names the rule of its turn count, and one that names none is re-read (D111)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var summary = sample("abc", 7);
    summary.log = .{ .len = 40, .mtime_ms = 9 };
    var out: std.ArrayList(u8) = .empty;
    try encodeRecord(a, &out, .{ .put = summary });
    try testing.expect(std.mem.find(u8, out.items, "\"turns_key\":\"ended\"") != null);
    try testing.expect((try decodeRecord(a, out.items)).?.put.log.same(summary.log));

    // As the first fx with the newest-message key wrote it: its turn count
    // may count a continued turn twice.
    var older: std.ArrayList(u8) = .empty;
    try log_mod.appendFramed(a, &older, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":7,\"turns\":3,\"opened\":[0,0,0,0,0],\"log\":40,\"log_mtime\":9,\"updated_key\":\"message\"");
    const put = (try decodeRecord(a, older.items)).?.put;
    try testing.expectEqual(@as(u64, 3), put.turns);
    try testing.expect(!put.log.same(summary.log));
}

/// A put as this fx writes it for a session made in /a that works in /b now,
/// with `origin` set to `origin_field`, or none when it is empty.
fn movedPut(a: std.mem.Allocator, origin_field: []const u8) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    try log_mod.appendFramed(a, &line, try std.mem.concat(a, u8, &.{
        "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/b\"",
        origin_field,
        ",\"created\":1,\"updated\":7,\"turns\":2,\"opened\":[0,0,0,0,0],\"log\":40,\"log_mtime\":9,\"updated_key\":\"message\",\"turns_key\":\"ended\"",
    }));
    return line.items;
}

test "a put keeps the folder its session was made in through a write and a read (D113)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const put = (try decodeRecord(a, try movedPut(a, ",\"origin\":\"/a\""))).?.put;
    try testing.expect(put.log.same(.{ .len = 40, .mtime_ms = 9 }));
    var out: std.ArrayList(u8) = .empty;
    try encodeRecord(a, &out, .{ .put = put });
    try testing.expect(std.mem.find(u8, out.items, "\"workspace\":\"/b\",\"origin\":\"/a\",") != null);
    const again = (try decodeRecord(a, out.items)).?.put;
    try testing.expectEqualStrings("/b", again.workspace);
    try testing.expectEqualStrings("/a", again.origin.?);
    try testing.expect(again.log.same(put.log));
}

test "a put that names no origin, as an older fx wrote it, is re-read by the next list (D113)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The stamp and both rules are current, but the entry cannot say where
    // the session was made, so its stamp proves nothing about that.
    const put = (try decodeRecord(a, try movedPut(a, ""))).?.put;
    try testing.expectEqualStrings("/b", put.workspace);
    try testing.expect(put.origin == null);
    try testing.expect(!put.log.same(.{ .len = 40, .mtime_ms = 9 }));
    // An origin that is not text is a damaged line, as a bad parent is.
    try testing.expect((try decodeRecord(a, try movedPut(a, ",\"origin\":7"))) == null);
}

test "the fold keeps the newest put, merges open times, and a tombstone is final" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    const a = arena.allocator();
    try encodeRecord(a, &out, .{ .put = sample("s1", 1) });
    try encodeRecord(a, &out, .{ .opened = .{ .id = "s1", .host = .app, .ts_ms = 5 } });
    var newer = sample("s1", 3);
    newer.turns = 4;
    try encodeRecord(a, &out, .{ .put = newer });
    try encodeRecord(a, &out, .{ .put = sample("s2", 2) });
    try encodeRecord(a, &out, .{ .del = .{ .id = "s2", .ts_ms = 4 } });
    try encodeRecord(a, &out, .{ .put = sample("s2", 9) }); // stale writer: ignored
    try out.appendSlice(a, "{\"op\":\"put\",\"id\":\"torn"); // torn tail
    var index = try Index.fold(testing.allocator, out.items);
    defer index.deinit();
    try testing.expectEqual(@as(u64, 0), index.damaged_lines);
    const s1 = index.entries.get("s1").?.summary;
    try testing.expectEqual(@as(u64, 4), s1.turns);
    try testing.expectEqual(@as(u64, 5), s1.opened_ms[@backingInt(schema.Host.app)]);
    try testing.expect(index.isDeleted("s2"));

    // A flipped byte in a middle line is counted, never folded.
    out.items[20] ^= 1;
    var damaged = try Index.fold(testing.allocator, out.items);
    defer damaged.deinit();
    try testing.expectEqual(@as(u64, 1), damaged.damaged_lines);
}

/// The newest root sessions of `filter` that the whole folded `index`
/// holds, sorted as `list` sorts them, kept only where `scope` can place
/// them. Allocates in `arena`.
fn expectedRows(arena: std.mem.Allocator, index: *const Index, filter: Filter, scope: recent_file.Scope) ![]const u8 {
    var rows: std.ArrayList(Summary) = .empty;
    for (index.entries.values()) |entry| {
        if (entry.deleted or entry.summary.role != .root) continue;
        switch (filter) {
            .all => {},
            .workspace => |w| if (!std.mem.eql(u8, w, entry.summary.workspace)) continue,
        }
        if (!scope.places(Key.of(&entry.summary))) continue;
        try rows.append(arena, entry.summary);
    }
    std.mem.sortUnstable(Summary, rows.items, {}, struct {
        fn lessThan(_: void, a: Summary, b: Summary) bool {
            return Key.before(Key.of(&a), Key.of(&b));
        }
    }.lessThan);
    return idList(arena, rows.items);
}

fn idList(arena: std.mem.Allocator, rows: []const Summary) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |row| try out.print(arena, "{s}@{d} ", .{ row.id, row.updated_ms });
    return out.items;
}

/// A random index history: puts that move sessions between workspaces and
/// times (with ties), tombstones, open times, children, and damaged lines.
/// No put follows a tombstone of its id, as no live folder can (Catalog.tla
/// NoResurrection). Returns the bytes and every line's end.
fn randomHistory(arena: std.mem.Allocator, random: std.Random) !struct { bytes: []const u8, ends: []const usize } {
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    const workspaces = [_][]const u8{ "/w1", "/w2", "/w3" };
    var deleted: [ids.len]bool = @splat(false);
    var bytes: std.ArrayList(u8) = .empty;
    var ends: std.ArrayList(usize) = .empty;
    const count = random.intRangeAtMost(usize, 1, 40);
    for (0..count) |_| {
        const which = random.uintLessThan(usize, ids.len);
        const id = ids[which];
        const roll = random.uintLessThan(u8, 100);
        if (roll < 65) {
            if (deleted[which]) continue;
            const role: schema.Role = if (roll < 60) .root else .child;
            try encodeRecord(arena, &bytes, .{ .put = .{
                .id = id,
                .role = role,
                .host = .app,
                .workspace = workspaces[random.uintLessThan(usize, workspaces.len)],
                .parent = if (role == .child) "a" else null,
                .created_ms = 1,
                .updated_ms = random.intRangeAtMost(u64, 1, 12),
                .turns = 1,
            } });
        } else if (roll < 78) {
            deleted[which] = true;
            try encodeRecord(arena, &bytes, .{ .del = .{ .id = id, .ts_ms = 1 } });
        } else if (roll < 92) {
            try encodeRecord(arena, &bytes, .{ .opened = .{ .id = id, .host = .app, .ts_ms = 5 } });
        } else {
            try bytes.appendSlice(arena, "{\"op\":\"put\",\"id\":\"damaged\"}\n");
        }
        try ends.append(arena, bytes.items.len);
    }
    return .{ .bytes = bytes.items, .ends = ends.items };
}

test "a recent scope after the lines appended since lists what the whole index lists, wherever it can place a row (D124)" {
    var prng = std.Random.DefaultPrng.init(0x5ece47);
    const random = prng.random();
    const filters = [_]Filter{ .all, .{ .workspace = "/w1" }, .{ .workspace = "/w2" }, .{ .workspace = "/w3" }, .{ .workspace = "/w4" } };
    for (0..2000) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const history = try randomHistory(a, random);
        const cut = if (history.ends.len == 0) 0 else history.ends[random.uintLessThan(usize, history.ends.len)] * random.uintLessThan(usize, 2);
        const limit = random.intRangeAtMost(usize, 1, 4);
        var before = try Index.fold(a, history.bytes[0..cut]);
        var whole = try Index.fold(a, history.bytes);
        var roots: std.ArrayList(Summary) = .empty;
        for (before.entries.values()) |entry| if (!entry.deleted) try roots.append(a, entry.summary);
        const built = try recent_file.buildScopes(a, roots.items, limit);
        const delta = history.bytes[cut..];

        // A reader: one scope, then the delta.
        for (filters) |filter| {
            var scope: recent_file.Scope = .{ .workspace = switch (filter) {
                .all => null,
                .workspace => |w| w,
            }, .boundary = null, .rows = &.{} };
            for (built.scopes) |candidate| {
                const same = switch (filter) {
                    .all => candidate.workspace == null,
                    .workspace => |w| if (candidate.workspace) |own| std.mem.eql(u8, own, w) else false,
                };
                if (same) scope = candidate;
            }
            const folded = try recent_file.foldDelta(a, scope, delta);
            try testing.expectEqualStrings(try expectedRows(a, &whole, filter, folded), try idList(a, folded.rows));
        }

        // A writer: every scope refreshed, each cut to its newest rows.
        const refreshed = try recent_file.refresh(a, built, delta, limit);
        var named: usize = 0;
        for (refreshed.scopes) |scope| {
            const filter: Filter = if (scope.workspace) |w| .{ .workspace = w } else .all;
            const expected = try expectedRows(a, &whole, filter, scope);
            try testing.expect(scope.rows.len <= limit);
            try testing.expect(std.mem.startsWith(u8, expected, try idList(a, scope.rows)));
            if (scope.boundary == null) try testing.expectEqualStrings(expected, try idList(a, scope.rows));
            if (scope.workspace != null) named += 1;
        }
        // Every workspace with a live root has a scope.
        var live: std.array_hash_map.String(void) = .empty;
        for (whole.entries.values()) |entry| {
            if (!entry.deleted and entry.summary.role == .root) try live.put(a, entry.summary.workspace, {});
        }
        try testing.expect(named >= live.count());
        before.deinit();
        whole.deinit();
    }
}

test "open times decode without a second parse as written, and any other spelling as JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual([host_count]u64{ 1791248460854, 0, 7, 0, 0 }, plainTimes("[1791248460854,0,7,0,0]").?);
    for ([_][]const u8{ "[1,0,0,0]", "[1,0,0,0,0,0]", "[01,0,0,0,0]", "[1, 0,0,0,0]", "[-1,0,0,0,0]", "[1,0,0,0,]", "[]", "1" }) |raw| {
        try testing.expect(plainTimes(raw) == null);
    }
    // A spelling this module never writes still decodes, through JSON.
    var out: std.ArrayList(u8) = .empty;
    try log_mod.appendFramed(a, &out, "{\"op\":\"put\",\"id\":\"s1\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[3, 0, 0, 0, 9]");
    const put = (try decodeRecord(a, out.items)).?.put;
    try testing.expectEqual([host_count]u64{ 3, 0, 0, 0, 9 }, put.opened_ms);
}

test "decodeRecord reports running out of memory, never an unreadable line" {
    // Escapes make each string field allocate as it is read, and the spaced
    // `opened` list is read as JSON, which allocates too.
    const payloads = [_][]const u8{
        "{\"op\":\"p\\u0075t\",\"id\":\"\\u0061bc\",\"role\":\"r\\u006fot\",\"host\":\"\\u0061pp\",\"workspace\":\"\\u002fw\",\"parent\":\"\\u0070\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[3, 0, 0, 0, 9]",
        "{\"op\":\"\\u006fpened\",\"id\":\"\\u0061bc\",\"host\":\"\\u0061cp\",\"ts\":10",
        "{\"op\":\"d\\u0065l\",\"id\":\"\\u0061bc\",\"ts\":11",
    };
    const Case = struct {
        fn run(arena: std.mem.Allocator, line: []const u8) !void {
            const record = (try decodeRecord(arena, line)) orelse return error.TestUnexpectedResult;
            switch (record) {
                .put => |put| {
                    try testing.expectEqualStrings("abc", put.id);
                    try testing.expectEqualStrings("/w", put.workspace);
                    try testing.expectEqualStrings("p", put.parent.?);
                },
                .opened => |opened| try testing.expectEqual(schema.Host.acp, opened.host),
                .del => |del| try testing.expectEqual(@as(u64, 11), del.ts_ms),
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer arena.deinit();
    for (payloads) |payload| {
        var line: std.ArrayList(u8) = .empty;
        try log_mod.appendFramed(arena.allocator(), &line, payload);
        try testing_allocator.expectOutOfMemoryNotLost(arena.allocator(), Case.run, .{line.items});
    }
}

test "summaryFrom reports running out of memory while it reads the set workspace" {
    var id = "abc".*;
    var created_in = "/w".*;
    // Escaped, so reading it allocates (std.json reads `\/` in place).
    var set_workspace = "\"\\u002fset\"".*;
    const summary: session_mod.Summary = .{
        .identity = .{ .id = &id, .workspace = &created_in, .role = .root, .host = .app },
        .state = .{ .workspace = &set_workspace },
        .created_ms = 1,
        .updated_ms = 2,
    };
    const Case = struct {
        fn run(arena: std.mem.Allocator, from: *const session_mod.Summary) !void {
            const got = try summaryFrom(arena, from);
            try testing.expectEqualStrings("/set", got.workspace);
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
    defer arena.deinit();
    try testing_allocator.expectOutOfMemoryNotLost(arena.allocator(), Case.run, .{&summary});
}

test "the live size is the share of folded lines still the newest of their id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (0..3) |_| try encodeRecord(a, &out, .{ .put = sample("s1", 1) });
    try encodeRecord(a, &out, .{ .put = sample("s2", 1) });
    var index = try Index.fold(testing.allocator, out.items);
    defer index.deinit();
    try testing.expectEqual(@as(u64, 4), index.lines);
    try testing.expectEqual(out.items.len / 2, index.liveBytes(out.items.len));
    var empty = try Index.fold(testing.allocator, "");
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.liveBytes(0));
}

test "the lines that name a workspace pick its -c session as all lines do" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = struct {
        fn put(alloc: std.mem.Allocator, out: *std.ArrayList(u8), id: []const u8, workspace: []const u8, opened: u64) !void {
            var summary = sample(id, 1);
            summary.workspace = workspace;
            summary.opened_ms[@backingInt(schema.Host.app)] = opened;
            try encodeRecord(alloc, out, .{ .put = summary });
        }
    };
    var out: std.ArrayList(u8) = .empty;
    try at.put(a, &out, "moved", "/w", 90);
    try at.put(a, &out, "kept", "/w", 10);
    try at.put(a, &out, "deleted", "/w", 80);
    try at.put(a, &out, "reopened", "/w", 5);
    try at.put(a, &out, "prefix", "/w2", 70);
    var titled = sample("titled", 1);
    titled.workspace = "/other";
    titled.title = "\"\\\"workspace\\\":\\\"/w\\\",\"";
    titled.opened_ms[@backingInt(schema.Host.app)] = 60;
    try encodeRecord(a, &out, .{ .put = titled });
    // The app worked in it elsewhere, then another host moved it here.
    try at.put(a, &out, "arrived", "/elsewhere", 95);
    try at.put(a, &out, "arrived", "/w", 0);
    // Moved to another folder since, deleted, and opened by an older fx.
    try at.put(a, &out, "moved", "/elsewhere", 1);
    try encodeRecord(a, &out, .{ .del = .{ .id = "deleted", .ts_ms = 3 } });
    try encodeRecord(a, &out, .{ .opened = .{ .id = "reopened", .host = .app, .ts_ms = 50 } });
    try out.appendSlice(a, "not a record\n");

    var all = try Index.fold(testing.allocator, out.items);
    defer all.deinit();
    const lines = try linesNaming(testing.allocator, out.items, "/w");
    defer testing.allocator.free(lines);
    var naming = try Index.fold(testing.allocator, lines);
    defer naming.deinit();
    const target: Target = .{ .last_opened = .app };
    try testing.expectEqualStrings("arrived", all.best("/w", target).?.id);
    try testing.expectEqualStrings("arrived", naming.best("/w", target).?.id);
    try testing.expectEqual(all.damaged_lines, naming.damaged_lines);
    for ([_][]const u8{ "prefix", "titled", "moved" }) |id| try testing.expect(!naming.entries.contains(id));
    // Without it, the app's open time an older fx wrote picks the next one.
    _ = all.entries.orderedRemove("arrived");
    _ = naming.entries.orderedRemove("arrived");
    try testing.expectEqualStrings("reopened", all.best("/w", target).?.id);
    try testing.expectEqualStrings("reopened", naming.best("/w", target).?.id);
}

/// A catalog over a fresh folder, for tests that read and write its index.
const TestCatalog = struct {
    tmp: testing.TmpDir,
    env: session_mod.Env,
    lock: IndexLock = .{},

    /// In place: `env` points into `t`, so `t` must not move afterwards.
    fn init(t: *TestCatalog) void {
        t.tmp = testing.tmpDir(.{ .iterate = true });
        t.env = .{ .gpa = testing.allocator, .s = .{ .io = testing.io }, .root = .{ .handle = t.tmp.dir } };
        t.lock = .{};
    }

    fn deinit(t: *TestCatalog) void {
        t.lock.close(t.env.s);
        t.tmp.cleanup();
    }

    fn catalog(t: *TestCatalog) Catalog {
        return .{ .env = &t.env, .lock = &t.lock };
    }

    fn writeIndex(t: *TestCatalog, bytes: []const u8) !void {
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = index_name, .data = bytes });
    }

    fn readIndex(t: *TestCatalog) ![]u8 {
        return t.tmp.dir.readFileAlloc(testing.io, index_name, testing.allocator, .limited(16 << 20));
    }

    /// `opened` is the app's open time; a session folder is made for it.
    fn session(t: *TestCatalog, out: *std.ArrayList(u8), a: std.mem.Allocator, id: []const u8, workspace: []const u8, opened: u64) !void {
        var summary = sample(id, 1);
        summary.workspace = workspace;
        summary.opened_ms[@backingInt(schema.Host.app)] = opened;
        try encodeRecord(a, out, .{ .put = summary });
        try t.tmp.dir.createDir(testing.io, id, .default_dir);
    }
};

test "the start's -c reads the index's newest entries as resolve does, and writes nothing" {
    var t: TestCatalog = undefined;
    t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try t.session(&out, a, "older", "/w", 5);
    try t.session(&out, a, "newer", "/w", 9);
    try t.session(&out, a, "tied", "/w", 9);
    try t.session(&out, a, "elsewhere", "/other", 20);
    try t.session(&out, a, "quoted", "/wörk \"q\"\\", 3);
    // A newer session only another host worked in.
    var acp = sample("acp", 30);
    acp.opened_ms[@backingInt(schema.Host.acp)] = 30;
    try encodeRecord(a, &out, .{ .put = acp });
    try t.writeIndex(out.items);
    const cat = t.catalog();

    for ([_]?[]const u8{ "newer", "quoted", null }, [_][]const u8{ "/w", "/wörk \"q\"\\", "/nowhere" }) |expected, workspace| {
        const recent = try cat.resolveRecent(testing.allocator, workspace, .app);
        defer if (recent) |id| testing.allocator.free(id);
        const full = try cat.resolve(testing.allocator, workspace, .{ .last_opened = .app });
        defer if (full) |id| testing.allocator.free(id);
        try testing.expectEqualDeep(expected, recent);
        try testing.expectEqualDeep(full, recent);
    }

    // A session whose folder is gone is passed over without its tombstone.
    try t.tmp.dir.deleteDir(testing.io, "newer");
    const before = try t.readIndex();
    defer testing.allocator.free(before);
    const next = (try cat.resolveRecent(testing.allocator, "/w", .app)).?;
    defer testing.allocator.free(next);
    try testing.expectEqualStrings("tied", next);
    const after = try t.readIndex();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

test "the start's -c reads only the index's last recent_tail_bytes" {
    var t: TestCatalog = undefined;
    t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try t.session(&out, a, "long-ago", "/w", 50);
    var i: usize = 0;
    while (out.items.len <= recent_tail_bytes) : (i += 1) {
        var other = sample(try a.print("other-{d}", .{i}), 1);
        other.workspace = "/other";
        try encodeRecord(a, &out, .{ .put = other });
    }
    try t.writeIndex(out.items);
    const cat = t.catalog();
    try testing.expectEqual(@as(?[]u8, null), try cat.resolveRecent(testing.allocator, "/w", .app));

    // Lately, the app worked in another session there, at an older time.
    try t.session(&out, a, "lately", "/w", 40);
    try t.writeIndex(out.items);
    const recent = (try cat.resolveRecent(testing.allocator, "/w", .app)).?;
    defer testing.allocator.free(recent);
    try testing.expectEqualStrings("lately", recent);
}

test "a rewritten index ends with the entries worked in last" {
    var t: TestCatalog = undefined;
    t.init();
    defer t.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    // Made first, worked in last: its newest put names its newest message.
    try encodeRecord(a, &out, .{ .put = sample("worked-last", 2) });
    try encodeRecord(a, &out, .{ .put = sample("middle", 50) });
    // A tombstone keeps the time of the entry it ends.
    try encodeRecord(a, &out, .{ .put = sample("deleted", 30) });
    try encodeRecord(a, &out, .{ .del = .{ .id = "deleted", .ts_ms = 80 } });
    try encodeRecord(a, &out, .{ .put = sample("oldest", 1) });
    try encodeRecord(a, &out, .{ .put = sample("worked-last", 90) });
    var index = try Index.fold(testing.allocator, out.items);
    defer index.deinit();
    const cat = t.catalog();
    {
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        _ = try cat.writeFresh(&index);
    }
    const bytes = try t.readIndex();
    defer testing.allocator.free(bytes);
    var ids: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
        try ids.append(a, switch ((try decodeRecord(a, bytes[at .. nl + 1])).?) {
            .put => |p| p.id,
            .del => |d| d.id,
            .opened => unreachable,
        });
    }
    const expected = [_][]const u8{ "oldest", "deleted", "middle", "worked-last" };
    try testing.expectEqualDeep(@as([]const []const u8, &expected), ids.items);
}

/// The most bytes of an index record `fuzzRecord` reads. A longer one reads as empty.
const index_record_buffer_bytes = 512;

fn fuzzRecord(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [index_record_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const raw = buffer[0..len];
    try checkRecord(a, raw);
    try checkLinesNaming(a, raw);
    // Every index line is framed, so the parser only ever sees a payload
    // behind a checksum: fuzz that shape too, or a mutation of the bytes never
    // reaches the parser at all (R3.2).
    // A seed or a mutation often carries its own closing brace and newline,
    // which the framing adds again; take them off so the payload is what a
    // real line holds.
    const payload = std.mem.trimEnd(u8, raw, schema.json_space);
    const body = if (payload.len > 0 and payload[payload.len - 1] == '}')
        payload[0 .. payload.len - 1]
    else
        payload;
    if (body.len > 0 and body[0] == '{') {
        var framed: std.ArrayList(u8) = .empty;
        defer framed.deinit(a);
        try log_mod.appendFramed(a, &framed, body);
        try checkRecord(a, framed.items);
        try checkLinesNaming(a, framed.items);
    }
}

/// The lines `linesNaming` keeps from any bytes are whole lines of them, in
/// order. And for the record the bytes decode to, written as `encodeRecord`
/// writes it, a fold of the kept line picks the `-c` session a fold of the
/// line picks. `linesNaming` matches the workspace by the bytes fx writes, so
/// a line that spells the same record another way, such as
/// `"workspace": "/w"`, may be left out.
fn checkLinesNaming(a: std.mem.Allocator, bytes: []const u8) !void {
    const lines = try linesNaming(a, bytes, "/w");
    var kept: usize = 0;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
        const line = bytes[at .. nl + 1];
        if (std.mem.startsWith(u8, lines[kept..], line)) kept += line.len;
    }
    try testing.expectEqual(lines.len, kept);
    const record = (try decodeRecord(a, bytes)) orelse return;
    var written: std.ArrayList(u8) = .empty;
    try encodeRecord(a, &written, record);
    var all = try Index.fold(a, written.items);
    defer all.deinit();
    const written_naming = try linesNaming(a, written.items, "/w");
    var naming = try Index.fold(a, written_naming);
    defer naming.deinit();
    const target: Target = .{ .last_opened = .app };
    const want: ?[]const u8 = if (all.best("/w", target)) |s| s.id else null;
    const got: ?[]const u8 = if (naming.best("/w", target)) |s| s.id else null;
    try testing.expectEqualDeep(want, got);
}

/// Whatever `decodeRecord` accepts from `bytes` must be safe to name a
/// session folder, and must write back as something that decodes the same.
fn checkRecord(a: std.mem.Allocator, bytes: []const u8) !void {
    const record = (try decodeRecord(a, bytes)) orelse return;
    // Whatever the index gives fx is a name fx will use, so a record it
    // accepts must carry a session id (R3.1, R3.2).
    const id = switch (record) {
        .put => |summary| summary.id,
        .opened => |opened| opened.id,
        .del => |deleted| deleted.id,
    };
    try testing.expect(schema.validId(id));
    // And what parses writes back as something that parses to the same id.
    var reencoded: std.ArrayList(u8) = .empty;
    defer reencoded.deinit(a);
    try encodeRecord(a, &reencoded, record);
    const again = (try decodeRecord(a, reencoded.items)).?;
    const again_id = switch (again) {
        .put => |summary| summary.id,
        .opened => |opened| opened.id,
        .del => |deleted| deleted.id,
    };
    try testing.expectEqualStrings(id, again_id);
}

test "an index line with a malformed stamp is dropped, not read as unstamped (D107)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{
        ",\"log\":\"x\",\"log_mtime\":1",
        ",\"log\":1,\"log_mtime\":\"y\"",
        ",\"log\":1,\"log_mtime\":\"\"",
        ",\"log\":1",
        ",\"log\":-1,\"log_mtime\":1",
        ",\"log_mtime\":1",
        ",\"log\":1,\"log_mtime\":1.5",
    }) |stamp| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        const payload = try std.mem.concat(a, u8, &.{
            "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]",
            stamp,
        });
        try log_mod.appendFramed(a, &out, payload);
        if ((try decodeRecord(a, out.items)) != null) {
            std.debug.print("accepted a malformed stamp: {s}\n", .{stamp});
            return error.TestUnexpectedResult;
        }
    }
    // A whole stamp still decodes, so the rule costs no valid entry.
    var good: std.ArrayList(u8) = .empty;
    defer good.deinit(a);
    try log_mod.appendFramed(a, &good, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"origin\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0],\"log\":7,\"log_mtime\":9,\"updated_key\":\"message\",\"turns_key\":\"ended\"");
    const parsed = (try decodeRecord(a, good.items)).?;
    try testing.expectEqual(@as(u64, 7), parsed.put.log.len);
    try testing.expectEqual(@as(u64, 9), parsed.put.log.mtime_ms);
}

test "an index record decodes or is refused on fuzzed bytes" {
    try testing.fuzz({}, fuzzRecord, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_index_record.*) });
}

test "every saved input of the index_record fuzz target starts with the length of the bytes it holds, within its buffer" {
    try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_index_record, index_record_buffer_bytes);
}

const catalog_model_tests = struct {
    //! L3 and L4 against `tests/tla/session_manager/Catalog.tla`: publish, delete, crashes between
    //! the folder change and the index write, self-heal and rebuild, driven
    //! through the public API. Every run writes a trace for TLC.

    const api = @import("api.zig");
    const catalog_mod = @import("catalog.zig");
    const trace = @import("trace.zig");
    const Fault = @import("storage_fault.zig").Fault;

    const gpa = testing.allocator;
    const io = testing.io;
    const Io = std.Io;

    const CatTracer = struct {
        trace: trace.Trace,
        root: Io.Dir,
        fault: *Fault,
        ids: [3]?[]u8 = .{ null, null, null },
        published: [3]bool = .{ false, false, false },
        pending: [3][]const u8 = .{ "none", "none", "none" },
        ever_deleted: [3]bool = .{ false, false, false },
        /// Kill the process right after this step for this session.
        kill_after: ?struct { what: enum { published, trashed }, id: []const u8 } = null,

        const labels = [3][]const u8{ "s1", "s2", "s3" };

        fn deinit(t: *CatTracer) void {
            for (t.ids) |maybe| if (maybe) |id| gpa.free(id);
        }

        fn slot(t: *CatTracer, id: []const u8) usize {
            for (t.ids, 0..) |maybe, i| {
                if (maybe) |known| if (std.mem.eql(u8, known, id)) return i;
            }
            for (&t.ids, 0..) |*maybe, i| if (maybe.* == null) {
                maybe.* = gpa.dupe(u8, id) catch @panic("oom");
                return i;
            };
            @panic("more than three traced sessions");
        }

        fn observer(t: *CatTracer) session_mod.Observer {
            return .{ .context = t, .notify = notify };
        }

        fn catalogObserver(t: *CatTracer) session_mod.CatalogObserver {
            return .{ .context = t, .notify = notifyCatalog };
        }

        fn notify(context: *anyopaque, session: *session_mod.Session, what: session_mod.Observed) void {
            const t: *CatTracer = @ptrCast(@alignCast(context));
            if (what != .published) return;
            const i = t.slot(session.id());
            t.published[i] = true;
            t.pending[i] = "put";
            t.emit("Publish", labels[i]);
            t.maybeKill(.published, session.id());
        }

        fn notifyCatalog(context: *anyopaque, id: []const u8, what: session_mod.CatalogStep) void {
            const t: *CatTracer = @ptrCast(@alignCast(context));
            if (what == .rebuilt) {
                t.pending = .{ "none", "none", "none" };
                t.emit("Rebuild", null);
                return;
            }
            const i = t.slot(id);
            switch (what) {
                // Updates of an indexed session are not spec actions.
                .index_put => if (std.mem.eql(u8, t.pending[i], "put")) {
                    t.pending[i] = "none";
                    t.emit("IndexPut", labels[i]);
                },
                // A heal's tombstone is reported by `.healed`.
                .index_del => if (std.mem.eql(u8, t.pending[i], "del")) {
                    t.pending[i] = "none";
                    t.emit("IndexDel", labels[i]);
                },
                .trashed => {
                    t.pending[i] = "del";
                    t.ever_deleted[i] = true;
                    t.emit("Trash", labels[i]);
                    t.maybeKill(.trashed, id);
                },
                .purged => t.emit("Purge", labels[i]),
                .healed => t.emit("Heal", labels[i]),
                .rebuilt => unreachable,
            }
        }

        fn maybeKill(t: *CatTracer, what: @TypeOf(t.kill_after.?.what), id: []const u8) void {
            const k = t.kill_after orelse return;
            if (k.what == what and std.mem.eql(u8, k.id, id)) t.fault.kill();
        }

        /// fx dies: owed index writes are forgotten.
        fn crash(t: *CatTracer) void {
            t.pending = .{ "none", "none", "none" };
            t.emit("Crash", null);
            t.kill_after = null;
            t.fault.restart();
        }

        fn dirOf(t: *CatTracer, i: usize) []const u8 {
            const id = t.ids[i] orelse return "none";
            var path: [300]u8 = undefined;
            if (exists(t.root, id)) return "live";
            if (exists(t.root, std.mem.print(&path, ".trash/{s}", .{id}) catch return "none")) return "trash";
            return if (t.published[i]) "gone" else "none";
        }

        const IndexLine = struct { id: []const u8, op: []const u8 };

        fn indexOf(t: *CatTracer, arena: std.mem.Allocator) ![]IndexLine {
            var out: std.ArrayList(IndexLine) = .empty;
            const bytes = t.root.readFileAlloc(io, "index.jsonl", gpa, .limited(8 << 20)) catch return out.items;
            defer gpa.free(bytes);
            var last_op: [3][]const u8 = .{ "none", "none", "none" };
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
                const record = (try catalog_mod.decodeRecord(arena, bytes[at .. nl + 1])) orelse continue;
                const id, const op = switch (record) {
                    .put => |p| .{ p.id, "put" },
                    .del => |d| .{ d.id, "del" },
                    .opened => continue,
                };
                const i = t.slot(id);
                if (std.mem.eql(u8, op, "put") and std.mem.eql(u8, last_op[i], "put")) continue;
                last_op[i] = op;
                try out.append(arena, .{ .id = labels[i], .op = op });
            }
            return out.items;
        }

        fn emit(t: *CatTracer, event: []const u8, s: ?[]const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const index = t.indexOf(arena) catch return;
            const Names = struct { s1: []const u8, s2: []const u8, s3: []const u8 };
            var deleted: std.ArrayList([]const u8) = .empty;
            for (t.ever_deleted, labels) |d, label| if (d) deleted.append(arena, label) catch return;
            const Set = struct { @"$set": []const []const u8 };
            const dir: Names = .{ .s1 = t.dirOf(0), .s2 = t.dirOf(1), .s3 = t.dirOf(2) };
            const pending: Names = .{ .s1 = t.pending[0], .s2 = t.pending[1], .s3 = t.pending[2] };
            const ever: Set = .{ .@"$set" = deleted.items };
            if (s) |label| {
                t.trace.write(.{ .event = event, .s = label, .dir = dir, .index = index, .pending = pending, .everDeleted = ever });
            } else {
                t.trace.write(.{ .event = event, .dir = dir, .index = index, .pending = pending, .everDeleted = ever });
            }
        }
    };

    fn exists(root: Io.Dir, path: []const u8) bool {
        _ = root.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn publish(m: *api.Manager) ![]u8 {
        const s = try m.openNew(.{ .workspace = "/w", .host = .app });
        _ = try s.append(&.{ .turn_started, .turn_committed });
        const id = try gpa.dupe(u8, s.id());
        s.release();
        return id;
    }

    fn listCount(m: *api.Manager) !usize {
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        return page.items.len;
    }

    /// The one entry the index holds for `id`, read through a listing, with
    /// its facts copied out so the page can go.
    fn listedFacts(m: *api.Manager, id: []const u8) !?struct { updated: u64, turns: u64 } {
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        for (page.items) |item| {
            if (std.mem.eql(u8, item.id, id)) return .{ .updated = item.updated_ms, .turns = item.turns };
        }
        return null;
    }

    fn indexLineCount(tmp: *testing.TmpDir) !usize {
        const bytes = try tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        return std.mem.count(u8, bytes, "\n");
    }

    test "an index line whose id is not a session id is dropped, and a listing survives it (D107)" {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        // The index is outside data: a name that could leave the sessions
        // folder rejects the line, as a bad checksum does.
        for ([_][]const u8{ "../outside", "a/b", "", ".", "with space" }) |bad| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            var payload: std.ArrayList(u8) = .empty;
            defer payload.deinit(a);
            try payload.appendSlice(a, "{\"op\":\"put\",\"id\":");
            try schema.appendJsonString(a, &payload, bad);
            try payload.appendSlice(a, ",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]}");
            try log_mod.appendFramed(a, &out, payload.items[0 .. payload.items.len - 1]);
            try testing.expect((try decodeRecord(a, out.items)) == null);
        }
        // A real id still decodes, so the rule costs no valid entry.
        var good: std.ArrayList(u8) = .empty;
        defer good.deinit(a);
        try log_mod.appendFramed(a, &good, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]");
        try testing.expect((try decodeRecord(a, good.items)) != null);
    }

    test "a listing heals an index line that names a folder outside the store (D107)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        const id = try publish(m);
        defer gpa.free(id);

        // A hand-edited line with a good checksum and a name that would leave
        // the store. It must not reach the file system (R3.1, R3.2).
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try log_mod.appendFramed(gpa, &out, "{\"op\":\"put\",\"id\":\"../../../etc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":9,\"opened\":[0,0,0,0,0]");
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = out.items });

        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(id, page.items[0].id);
    }

    test "a rebuild's sweep takes a .tmp entry's far time without overflow: one far past is old, one far future is young" {
        // tmpfs keeps any time; a disk file system clamps these, so the test needs it.
        var shm = std.Io.Dir.openDirAbsolute(io, "/dev/shm", .{}) catch return error.SkipZigTest;
        defer shm.close(io);
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const hex = std.fmt.bytesToHex(random_bytes, .lower);
        var name_buf: [48]u8 = undefined;
        const name = try std.mem.print(&name_buf, "fx-catalog-mtime-{s}", .{&hex});
        shm.createDir(io, name, .default_dir) catch return error.SkipZigTest;
        // A defer cannot return the error; a folder left here holds only an empty store.
        defer shm.deleteTree(io, name) catch {};
        var base = try shm.openDir(io, name, .{});
        defer base.close(io);
        try base.createDirPath(io, "sessions/v2/.tmp/farpast");
        try base.createDirPath(io, "sessions/v2/.tmp/farfuture");
        const far_ns: i96 = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s;
        for ([_]struct { path: []const u8, ns: i96 }{
            .{ .path = "sessions/v2/.tmp/farpast", .ns = -far_ns },
            .{ .path = "sessions/v2/.tmp/farfuture", .ns = far_ns },
        }) |case| {
            const at: std.Io.Timestamp = .{ .nanoseconds = case.ns };
            try base.setTimestamps(io, case.path, .{ .follow_symlinks = false, .access_timestamp = .{ .new = at }, .modify_timestamp = .{ .new = at } });
            if ((try base.statFile(io, case.path, .{ .follow_symlinks = false })).mtime.nanoseconds != case.ns) return error.SkipZigTest;
        }
        const root_path = try std.mem.concat(gpa, u8, &.{ "/dev/shm/", name, "/sessions/v2" });
        defer gpa.free(root_path);
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();

        const rebuilt = try m.rebuild();
        try testing.expectEqual(@as(u64, 1), rebuilt.swept);
        try testing.expectError(error.FileNotFound, base.access(io, "sessions/v2/.tmp/farpast", .{}));
        try base.access(io, "sessions/v2/.tmp/farfuture", .{});
    }

    test "a listing returns its answer when the index cannot be written (D107)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        // The fault outlives the manager, which reports every close to it.
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const id = try publish(m);
        defer gpa.free(id);
        const truth = (try listedFacts(m, id)).?;

        // An entry behind its log, as a lost write leaves it.
        var stale: std.ArrayList(u8) = .empty;
        defer stale.deinit(gpa);
        const line = try gpa.print(
            "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0],\"log\":1,\"log_mtime\":1",
            .{ id, truth.updated, truth.updated },
        );
        defer gpa.free(line);
        try log_mod.appendFramed(gpa, &stale, line);
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = stale.items });

        // The store will not take the write, as a held index lock or a
        // read-only profile makes it refuse.
        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        // The listing still answers from the log it read, for the session it
        // is about: a row count alone would let a wrong one pass.
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(id, page.items[0].id);
        try testing.expectEqual(truth.updated, page.items[0].updated_ms);
        try testing.expectEqual(truth.turns, page.items[0].turns);
        // The write failed, so the file still holds the stale line: the
        // listing repaired what it returned, not the file it could not write.
        const after = try tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(stale.items, after);
    }

    test "a listing whose index writes the store refuses still writes the recent file, whose first page shows the log's facts (D107, D124)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const id = try publish(m);
        defer gpa.free(id);
        const truth = (try listedFacts(m, id)).?;
        // An entry behind its log, as a lost write leaves it.
        var stale: std.ArrayList(u8) = .empty;
        defer stale.deinit(gpa);
        const line = try gpa.print(
            "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0],\"log\":1,\"log_mtime\":1",
            .{ id, truth.updated, truth.updated },
        );
        defer gpa.free(line);
        try log_mod.appendFramed(gpa, &stale, line);
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = stale.items });

        // The repair's index write is refused, as a held index lock refuses it.
        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        page.deinit();
        var first = (try m.recentPage(gpa, .all, 3, null)).?;
        defer first.deinit();
        try testing.expectEqual(@as(usize, 1), first.items.len);
        try testing.expectEqual(truth.turns, first.items[0].turns);
        try testing.expectEqual(truth.updated, first.items[0].updated_ms);
    }

    test "a kill while the recent file is written leaves the file it replaced, which still answers (D124)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const first_id = try publish(m);
        defer gpa.free(first_id);
        var page = try m.list(gpa, .all, null, 10);
        page.deinit();
        const before = try tmp.dir.readFileAlloc(io, "sessions/v2/" ++ recent_file.file_name, gpa, .limited(1 << 20));
        defer gpa.free(before);
        const second_id = try publish(m);
        defer gpa.free(second_id);

        // The listing needs no repair, so its first write is the recent file's,
        // and the process dies partway through it.
        fault.next_write = .{ .keep = 10, .then = .die };
        if (m.list(gpa, .all, null, 10)) |listed| {
            var owned = listed;
            owned.deinit();
        } else |_| {}
        fault.restart();
        const after = try tmp.dir.readFileAlloc(io, "sessions/v2/" ++ recent_file.file_name, gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualSlices(u8, before, after);
        // The old file and the line appended since give the page.
        var first = (try m.recentPage(gpa, .all, 3, null)).?;
        defer first.deinit();
        try testing.expectEqual(@as(usize, 2), first.items.len);
        // Both sessions, each once. A fast machine publishes both in one
        // millisecond, and the page breaks that tie by the random id, so the
        // order is the page's own, not the order of publishing.
        const second_first = std.mem.eql(u8, second_id, first.items[0].id);
        const newer = if (second_first) second_id else first_id;
        const older = if (second_first) first_id else second_id;
        try testing.expectEqualStrings(newer, first.items[0].id);
        try testing.expectEqualStrings(older, first.items[1].id);
        try testing.expect(Key.before(Key.of(&first.items[0]), Key.of(&first.items[1])));
    }

    test "a listing closes the recent file it writes as a derived file, unsynced on purpose (D124)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const id = try publish(m);
        defer gpa.free(id);
        var page = try m.list(gpa, .all, null, 10);
        page.deinit();
        try tmp.dir.access(io, "sessions/v2/" ++ recent_file.file_name, .{});
        try testing.expectEqual(@as(usize, 0), fault.closed_unsynced);
    }

    /// Notes, at each storage call the fault sees, whether a recent file is
    /// being written and whether `index.lock` is held then.
    const RecentWriteWatch = struct {
        fault: *Fault,
        lock: *IndexLock,
        tmp_dir: Io.Dir,
        writes_seen: usize = 0,
        writes_under_lock: usize = 0,

        fn arm(watch: *RecentWriteWatch) void {
            watch.fault.before_lock = .{ .context = watch, .run = run };
        }

        fn run(context: *anyopaque) void {
            const watch: *RecentWriteWatch = @ptrCast(@alignCast(context));
            watch.arm();
            if (!watch.writingRecent()) return;
            watch.writes_seen += 1;
            if (watch.lock.mutex.tryLock()) watch.lock.mutex.unlock(io) else watch.writes_under_lock += 1;
        }

        fn writingRecent(watch: *RecentWriteWatch) bool {
            var dir = watch.tmp_dir.openDir(io, "sessions/v2/.tmp", .{ .iterate = true }) catch return false;
            defer dir.close(io);
            var names = dir.iterate();
            while (names.next(io) catch return false) |entry| {
                if (std.mem.startsWith(u8, entry.name, "recent-")) return true;
            }
            return false;
        }
    };

    test "an append writes the recent file again after it lets index.lock go (D124)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const first_id = try publish(m);
        gpa.free(first_id);
        var page = try m.list(gpa, .all, null, 10);
        page.deinit();
        const written = try tmp.dir.statFile(io, "sessions/v2/" ++ recent_file.file_name, .{});

        var watch: RecentWriteWatch = .{ .fault = &fault, .lock = &m.index_lock, .tmp_dir = tmp.dir };
        watch.arm();
        defer fault.before_lock = null;
        // Sessions whose index lines pass `refresh_after_bytes`, so one
        // append writes the recent file again.
        var published: usize = 0;
        while ((try tmp.dir.statFile(io, "sessions/v2/" ++ recent_file.file_name, .{})).inode == written.inode) : (published += 1) {
            try testing.expect(published < 1000);
            const id = try publish(m);
            gpa.free(id);
        }
        try testing.expect(watch.writes_seen > 0);
        try testing.expectEqual(@as(usize, 0), watch.writes_under_lock);
    }

    /// Writes `ids` into the index as entries whose stamp names a log that no
    /// longer exists, so each sits behind its log, and answers the bytes.
    fn writeStaleEntries(tmp: *testing.TmpDir, ids: []const []const u8, updated: u64) !std.ArrayList(u8) {
        var out: std.ArrayList(u8) = .empty;
        for (ids) |id| {
            const line = try gpa.print(
                "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0],\"log\":1,\"log_mtime\":1",
                .{ id, updated, updated },
            );
            defer gpa.free(line);
            try log_mod.appendFramed(gpa, &out, line);
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = out.items });
        return out;
    }

    test "a listing that cannot write the index tries once, not once per entry (D107, R2.3)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);

        var ids: [3][]u8 = undefined;
        for (&ids) |*id| id.* = try publish(m);
        defer for (ids) |id| gpa.free(id);
        const truth = try listedFacts(m, ids[0]);
        const owned: []const []const u8 = &.{ ids[0], ids[1], ids[2] };
        var stale = try writeStaleEntries(&tmp, owned, truth.?.updated);
        defer stale.deinit(gpa);

        // The store refuses one write, as a held index lock or a read-only
        // profile makes it. Each attempt would wait out the lock's deadline,
        // so the pass must not pay that for every entry.
        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 3), page.items.len);
        // Each of the three appears exactly once, so a listing that answered
        // with a wrong session, or the same one twice, cannot pass on counts.
        for (ids) |id| {
            var seen: usize = 0;
            for (page.items) |item| if (std.mem.eql(u8, item.id, id)) {
                seen += 1;
                try testing.expectEqual(truth.?.turns, item.turns);
            };
            try testing.expectEqual(@as(usize, 1), seen);
        }
        // Not one line more: the first refusal stopped the rest of the pass.
        const after = try tmp.dir.readFileAlloc(io, "sessions/v2/index.jsonl", gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(stale.items, after);
    }

    test "a listing with several gone folders waits out the store once (D107, R2.3)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        var ids: [3][]u8 = undefined;
        for (&ids) |*id| id.* = try publish(m);
        defer for (ids) |id| gpa.free(id);
        const index_path = "sessions/v2/index.jsonl";
        const before = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(before);
        for (ids) |id| {
            const path = try std.Io.Dir.path.join(gpa, &.{ "sessions", "v2", id });
            defer gpa.free(path);
            try tmp.dir.deleteTree(io, path);
        }

        // Three missing folders, and a store that refuses one write: each
        // tombstone would wait out the lock's deadline, so the pass tries
        // once and leaves the rest to a later listing.
        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 0), page.items.len);
        const after = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(before, after);
    }

    test "a listing reads a damaged index it cannot rewrite (D107, R3.1)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const id = try publish(m);
        defer gpa.free(id);

        // A line whose checksum fails, which the fold drops and would rewrite.
        var damaged: std.ArrayList(u8) = .empty;
        defer damaged.deinit(gpa);
        try log_mod.appendFramed(gpa, &damaged, "{\"op\":\"put\",\"id\":\"abc\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":1,\"updated\":2,\"turns\":1,\"opened\":[0,0,0,0,0]");
        // One flipped byte in the checksum: the fold drops this line and the
        // index is rewritten to be rid of it.
        damaged.items[damaged.items.len - 4] ^= 1;
        const index_path = "sessions/v2/index.jsonl";
        const good = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(good);
        var mixed: std.ArrayList(u8) = .empty;
        defer mixed.deinit(gpa);
        try mixed.appendSlice(gpa, damaged.items);
        try mixed.appendSlice(gpa, good);
        try tmp.dir.writeFile(io, .{ .sub_path = index_path, .data = mixed.items });

        // The rewrite the fold would do cannot be written.
        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(id, page.items[0].id);
        // The damaged line is still there: the rewrite did not land.
        const after = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(after);
        try testing.expectEqualStrings(mixed.items, after);

        // With the store willing again, the same listing drops the line.
        var healed = try m.list(gpa, .all, null, 10);
        defer healed.deinit();
        try testing.expectEqual(@as(usize, 1), healed.items.len);
        try testing.expectEqualStrings(id, healed.items[0].id);
        const rewritten = try tmp.dir.readFileAlloc(io, index_path, gpa, .limited(1 << 20));
        defer gpa.free(rewritten);
        try testing.expect(std.mem.find(u8, rewritten, "\"id\":\"abc\"") == null);
    }

    test "a listing drops a session whose folder is gone without its tombstone (D107, R3.1)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        const kept = try publish(m);
        defer gpa.free(kept);
        const gone = try publish(m);
        defer gpa.free(gone);
        const path = try std.Io.Dir.path.join(gpa, &.{ "sessions", "v2", gone });
        defer gpa.free(path);
        try tmp.dir.deleteTree(io, path);

        // Its tombstone cannot be written, and the listing still answers.
        fault.next_write = .{ .keep = 0, .then = .fail };
        var page = try m.list(gpa, .all, null, 10);
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.items.len);
        try testing.expectEqualStrings(kept, page.items[0].id);
    }

    test "an entry that no longer matches its log is repaired by the next list, once (D107)" {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        try tmp.dir.createDirPath(io, "sessions/v2");
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        const id = try publish(m);
        defer gpa.free(id);

        // What the log holds, which every entry below has to end up agreeing
        // with.
        const truth = (try listedFacts(m, id)).?;
        try testing.expectEqual(@as(u64, 1), truth.turns);

        // Two shapes of a wrong entry, both real: one an older build wrote
        // with the open time and no stamp at all, and one whose stamp names a
        // log that has since moved on, as a crash between the log's append
        // and the index write leaves behind.
        const Shape = struct { stamp: []const u8, why: []const u8 };
        for ([_]Shape{
            .{ .stamp = "", .why = "an entry an older build wrote" },
            .{ .stamp = ",\"log\":1,\"log_mtime\":1", .why = "an entry a lost write left behind" },
        }) |shape| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            // A time too new and one turn too few: what rauchg's list showed.
            const line = try gpa.print(
                "{{\"op\":\"put\",\"id\":\"{s}\",\"role\":\"root\",\"host\":\"app\",\"workspace\":\"/w\",\"created\":{d},\"updated\":{d},\"turns\":0,\"opened\":[0,0,0,0,0]{s}",
                .{ id, truth.updated + 1000, truth.updated + 5000, shape.stamp },
            );
            defer gpa.free(line);
            try log_mod.appendFramed(gpa, &out, line);
            try tmp.dir.writeFile(io, .{ .sub_path = "sessions/v2/index.jsonl", .data = out.items });

            // One listing reads the log and writes the entry from it.
            const repaired = (try listedFacts(m, id)).?;
            try testing.expectEqual(truth.updated, repaired.updated);
            try testing.expectEqual(truth.turns, repaired.turns);

            // And a second list writes nothing: the repaired entry matches.
            const lines = try indexLineCount(&tmp);
            _ = try listedFacts(m, id);
            try testing.expectEqual(lines, try indexLineCount(&tmp));
        }
    }

    fn runCatalogTrace(case: []const u8, planted: trace.Planted) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const root_path = try std.Io.Dir.path.join(gpa, &.{ base, "sessions", "v2" });
        defer gpa.free(root_path);
        var fault = Fault.init(gpa, io, 1);
        defer fault.deinit();
        const m = try api.Manager.init(gpa, io, .{ .root = root_path, .lock_wait_ms = 50 });
        defer m.deinit();
        m.setFault(&fault);
        try tmp.dir.createDirPath(io, "sessions/v2");
        var root = try tmp.dir.openDir(io, "sessions/v2", .{});
        defer root.close(io);
        var tracer: CatTracer = .{ .trace = try trace.Trace.create(gpa, io, "Catalog", case), .root = root, .fault = &fault };
        defer tracer.deinit();
        m.env.observer = tracer.observer();
        m.env.catalog_observer = tracer.catalogObserver();
        m.env.planted = planted;

        const s1 = try publish(m);
        defer gpa.free(s1);
        const s2 = try publish(m);
        defer gpa.free(s2);

        // s3: the process dies between its publish and its index put.
        {
            const s = try m.openNew(.{ .workspace = "/w", .host = .app });
            tracer.kill_after = .{ .what = .published, .id = s.id() };
            _ = try s.append(&.{ .turn_started, .turn_committed });
            s.release();
            tracer.crash();
        }
        try testing.expectEqual(@as(usize, 3), try listCount(m));
        tracer.emit("Refresh", "s3");

        // A clean delete, then one that dies between trash and tombstone.
        try m.delete(s1);
        tracer.kill_after = .{ .what = .trashed, .id = s2 };
        try testing.expectError(error.Io, m.delete(s2));
        tracer.crash();
        // The list drops s2 but keeps s3. Rebuild purges .trash.
        // The planted run rebuilds straight away: a tombstone from the heal
        // would otherwise stop the planted bug (tombstones survive rebuild).
        if (planted == .none) try testing.expectEqual(@as(usize, 1), try listCount(m));
        _ = try m.rebuild();
        if (planted == .none) {
            try testing.expectEqual(@as(usize, 1), try listCount(m));
            try testing.expectError(error.NotFound, m.read(gpa, s2, .start, .forward, 1));
        }
        try tracer.trace.finish();
    }

    test "Catalog trace: publish, crash before the index, delete, crash after trash, heal, rebuild" {
        try runCatalogTrace("crashes-heal-rebuild", .none);
    }

    test "Catalog trace: planted bug, rebuild resurrects a trashed id" {
        try runCatalogTrace("planted-rebuild_resurrects", .rebuild_resurrects);
    }
};

test {
    if (@import("storage.zig").hooks) _ = catalog_model_tests;
}
