//! The index of v1's sessions folder, written by every listing and read by the
//! next one, so the v1 sessions not converted yet are listed without opening
//! each one.
//!
//! Rows are bound to stat fingerprints of each session's classification
//! inputs. A matching fingerprint reuses the row without opening the session;
//! a mismatch reclassifies that one directory through canonical discovery.
//! A missing, corrupt, or older-version index is ignored, and every session
//! is classified from its directory, which remains the only authority.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const child_state = @import("../subagent/child_state.zig");
const session = @import("session.zig");
const session_codec = @import("session_codec.zig");
const session_discovery = @import("session_discovery.zig");
const session_layout = @import("session_layout.zig");
const session_store = @import("session_store.zig");
const session_store_types = @import("session_store_types.zig");
const summary_codec = @import("session_summary_codec.zig");
const text_utils = @import("../shared/text_utils.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const magic = "fx-resume-catalog-v6\n";
const file_name = ".resume-catalog";
const max_bytes = 64 * 1024 * 1024;
const max_records = 100_000;

var test_after_candidate_read: if (builtin.is_test) ?*const fn (std.Io.Dir) void else void =
    if (builtin.is_test) null else {};
/// A store with at most this many sessions is listed on the calling thread:
/// below it, the helper threads cost more to start than they save, since each
/// new thread zeroes its thread-local signal stack.
const sessions_before_helper_threads = 16;
const Fingerprint = [Sha256.digest_length]u8;

const Entry = struct {
    value: union(enum) { visible: session_store.SessionSummary, excluded: []u8 },
    /// The folder state these facts were read at, or null when it could not be
    /// taken or changed while they were read. Only an entry that carries one
    /// is written back, so every row in the file describes the bytes it came
    /// from.
    fingerprint: ?Fingerprint = null,

    pub fn id(self: Entry) []const u8 {
        return switch (self.value) {
            .visible => |summary| summary.id,
            .excluded => |excluded_id| excluded_id,
        };
    }

    pub fn deinit(self: *Entry, alloc: Allocator) void {
        switch (self.value) {
            .visible => |*summary| summary.deinit(alloc),
            .excluded => |name| alloc.free(name),
        }
        self.* = undefined;
    }
};

const Summary = struct {
    workspace_root: ?[]const u8,
    origin_workspace_root: ?[]const u8,
    title: ?[]const u8,
    preview: ?[]const u8,
    display_metadata_present: bool,
    created_at_ms: i64,
    updated_at_ms: i64,
    history_len: u64,
    language: []const u8,
    has_checkpoint: bool,
    has_managed_children: bool,

    /// The row contract `decodeRows` enforces: one row outside it rejects
    /// the whole file.
    fn persistable(self: Summary) bool {
        if (self.created_at_ms < 0 or self.updated_at_ms < self.created_at_ms) return false;
        if (!std.unicode.utf8ValidateSlice(self.language)) return false;
        _ = session.ConversationLanguage.fromSlice(self.language) catch return false;
        if (std.math.cast(usize, self.history_len) == null) return false;
        for ([_]?[]const u8{ self.workspace_root, self.origin_workspace_root, self.title, self.preview }) |optional| {
            if (optional) |value| if (!std.unicode.utf8ValidateSlice(value)) return false;
        }
        if (self.title) |title| {
            if (title.len > session_codec.max_session_title_bytes) return false;
        }
        for ([_]?[]const u8{ self.workspace_root, self.origin_workspace_root }) |root| {
            const path = root orelse continue;
            if (!std.Io.Dir.path.isAbsolute(path) or path.len > std.Io.Dir.max_path_bytes) return false;
        }
        return true;
    }

    /// The row a store summary encodes to, so the writer and the reader check
    /// the same contract.
    fn from(source: *const session_store.SessionSummary) Summary {
        return .{
            .workspace_root = source.workspace_root,
            .origin_workspace_root = source.origin_workspace_root,
            .title = source.title,
            .preview = source.preview,
            .display_metadata_present = source.display_metadata_present,
            .created_at_ms = source.created_at_ms,
            .updated_at_ms = source.updated_at_ms,
            .history_len = @intCast(source.history_len),
            .language = source.conversation_language.view(),
            .has_checkpoint = source.has_checkpoint,
            .has_managed_children = source.has_managed_children,
        };
    }

    fn clone(self: Summary, alloc: Allocator, id: []const u8) !session_store.SessionSummary {
        return summary_codec.cloneSessionSummary(alloc, .{
            .id = @constCast(id),
            .workspace_root = if (self.workspace_root) |value| @constCast(value) else null,
            .origin_workspace_root = if (self.origin_workspace_root) |value| @constCast(value) else null,
            .title = if (self.title) |value| @constCast(value) else null,
            .preview = if (self.preview) |value| @constCast(value) else null,
            .display_metadata_present = self.display_metadata_present,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = self.updated_at_ms,
            .history_len = std.math.cast(usize, self.history_len) orelse return error.InvalidCatalogCache,
            .conversation_language = try session.ConversationLanguage.fromSlice(self.language),
            .has_checkpoint = self.has_checkpoint,
            .has_managed_children = self.has_managed_children,
        });
    }
};

const Row = struct {
    id: []const u8,
    fingerprint: Fingerprint,
    value: union(enum) {
        visible: Summary,
        excluded: void,
    },
};

/// Owns parsed cache bytes. Reused entries are separately owned by the caller.
const Loaded = struct {
    bytes: ?[]u8 = null,
    parsed: ?[]Row = null,
    index: collections.StringArrayMap(usize) = .empty,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        self.index.deinit(alloc);
        if (self.parsed) |rows| alloc.free(rows);
        if (self.bytes) |bytes| alloc.free(bytes);
        self.* = .{};
    }

    pub fn load(alloc: Allocator, dir: ?io_mod.VerifiedDir) !Loaded {
        const root = dir orelse return .{};
        return loadChecked(alloc, root.dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.FileNotFound => .{},
            else => blk: {
                debug_trace.logf("core", "session catalog cache ignored err={s}", .{@errorName(err)});
                break :blk .{};
            },
        };
    }

    fn loadChecked(alloc: Allocator, dir: std.Io.Dir) !Loaded {
        // Opening a FIFO or device for reading can block, so the helper checks
        // the entry and opens it without blocking before any read.
        var file = try io_mod.openExistingRegularFile(dir, file_name, .read_only);
        defer file.close(io_mod.getIo());
        const stat = try file.stat(io_mod.getIo());
        if (stat.kind != .file or stat.nlink > 1 or (stat.permissions.toMode() & 0o077) != 0 or stat.size > max_bytes) return error.InvalidCatalogCache;
        const bytes = try alloc.alloc(u8, @intCast(stat.size));
        errdefer alloc.free(bytes);
        var offset: usize = 0;
        while (offset < bytes.len) {
            const end = @min(bytes.len, offset + 64 * 1024);
            const read = try file.readPositionalAll(io_mod.getIo(), bytes[offset..end], offset);
            if (read != end - offset) return error.InvalidCatalogCache;
            offset = end;
        }
        if (bytes.len < magic.len + Sha256.digest_length + @sizeOf(u32) or !std.mem.startsWith(u8, bytes, magic)) return error.InvalidCatalogCache;
        const payload = bytes[magic.len + Sha256.digest_length ..];
        var digest: Fingerprint = undefined;
        Sha256.hash(payload, &digest, .{});
        if (!std.mem.eql(u8, &digest, bytes[magic.len..][0..Sha256.digest_length])) return error.InvalidCatalogCache;
        const rows = try decodeRows(alloc, payload);
        errdefer alloc.free(rows);
        var index: collections.StringArrayMap(usize) = .empty;
        errdefer index.deinit(alloc);
        try index.ensureTotalCapacity(alloc, @intCast(rows.len));
        for (rows, 0..) |row, i| {
            const entry = index.getOrPutAssumeCapacity(row.id);
            if (entry.found_existing) return error.InvalidCatalogCache;
            entry.value_ptr.* = i;
        }
        return .{ .bytes = bytes, .parsed = rows, .index = index };
    }

    fn reuse(self: *const Loaded, alloc: Allocator, id: []const u8, fingerprint_value: Fingerprint) !?Entry {
        const position = self.index.get(id) orelse return null;
        const row = self.parsed.?[position];
        if (!matches(row, fingerprint_value)) return null;
        return try cloneRow(alloc, row, fingerprint_value);
    }

    fn matches(row: Row, value: Fingerprint) bool {
        return std.mem.eql(u8, &row.fingerprint, &value);
    }

    fn cloneRow(alloc: Allocator, row: Row, value: Fingerprint) !Entry {
        return .{
            .value = switch (row.value) {
                .visible => |summary| .{ .visible = try summary.clone(alloc, row.id) },
                .excluded => .{ .excluded = try alloc.dupe(u8, row.id) },
            },
            .fingerprint = value,
        };
    }
};

/// Encodes what this pass verified, as the file `decodeRows` reads: every row
/// carries the fingerprint its facts were read at, so the next listing reuses
/// it only while the folder still matches. Rows in id order, so an unchanged
/// catalog encodes to the same bytes and is not written again.
fn encode(alloc: Allocator, entries: []const Entry) ![]u8 {
    var rows = rowsOf(alloc, entries) orelse return error.OutOfMemory;
    defer rows.deinit(alloc);
    return encodeRows(alloc, rows.items);
}

/// The row an entry carries, or null when its facts were not stamped or the
/// reader would refuse them.
fn entryRow(entry: *const Entry) ?Row {
    const fingerprint_value = entry.fingerprint orelse return null;
    const value: @FieldType(Row, "value") = switch (entry.value) {
        .excluded => .excluded,
        .visible => |*summary| visible: {
            const persisted = Summary.from(summary);
            if (!persisted.persistable()) return null;
            break :visible .{ .visible = persisted };
        },
    };
    return .{ .id = entry.id(), .fingerprint = fingerprint_value, .value = value };
}

fn encodeRows(alloc: Allocator, rows_in: []const Row) ![]u8 {
    const rows = try alloc.dupe(Row, rows_in);
    defer alloc.free(rows);
    if (rows.len > max_records) return error.InvalidCatalogCache;
    sort_utils.sort(Row, rows, {}, struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.lessThan);

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    var count_bytes: [@sizeOf(u32)]u8 = undefined;
    std.mem.writeInt(u32, &count_bytes, @intCast(rows.len), .little);
    try payload.appendSlice(alloc, &count_bytes);
    for (rows) |row| {
        try putString(alloc, &payload, row.id);
        try payload.appendSlice(alloc, &row.fingerprint);
        switch (row.value) {
            .excluded => try payload.append(alloc, 0),
            .visible => |summary| {
                try payload.append(alloc, 1);
                const flags: u8 = (if (summary.display_metadata_present) @as(u8, 1 << 0) else 0) |
                    (if (summary.has_checkpoint) @as(u8, 1 << 1) else 0) |
                    (if (summary.has_managed_children) @as(u8, 1 << 2) else 0);
                try payload.append(alloc, flags);
                try putInt(alloc, &payload, i64, summary.created_at_ms);
                try putInt(alloc, &payload, i64, summary.updated_at_ms);
                try putInt(alloc, &payload, u64, summary.history_len);
                try putOptionalString(alloc, &payload, summary.workspace_root);
                try putOptionalString(alloc, &payload, summary.origin_workspace_root);
                try putOptionalString(alloc, &payload, summary.title);
                try putOptionalString(alloc, &payload, summary.preview);
                try putString(alloc, &payload, summary.language);
            },
        }
    }
    if (!fileFits(payload.items.len)) return error.InvalidCatalogCache;
    const out = try alloc.alloc(u8, magic.len + Sha256.digest_length + payload.items.len);
    @memcpy(out[0..magic.len], magic);
    Sha256.hash(payload.items, out[magic.len..][0..Sha256.digest_length], .{});
    @memcpy(out[magic.len + Sha256.digest_length ..], payload.items);
    return out;
}

/// A listing never fails because its rows could not be written; it says why.
fn logNotWritten(err: anyerror) void {
    debug_trace.logf("core", "session catalog cache not written err={s}", .{@errorName(err)});
}

fn putInt(alloc: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(alloc, &bytes);
}

fn putString(alloc: Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    if (value.len > std.math.maxInt(u32)) return error.InvalidCatalogCache;
    try putInt(alloc, out, u32, @intCast(value.len));
    try out.appendSlice(alloc, value);
}

fn putOptionalString(alloc: Allocator, out: *std.ArrayList(u8), value: ?[]const u8) !void {
    const present = value orelse {
        try putInt(alloc, out, u32, std.math.maxInt(u32));
        return;
    };
    try putString(alloc, out, present);
}

/// Writes the rows this pass verified. Best effort: the folders stay the only
/// authority, so a listing that cannot write simply reads them again next
/// time, while a failed write never fails the listing. `previous` is the file
/// as it was read, and an unchanged catalog is not written again.
fn save(alloc: Allocator, dir: ?io_mod.VerifiedDir, entries: []const Entry, previous: ?[]const u8) void {
    var rows = rowsOf(alloc, entries) orelse return logNotWritten(error.OutOfMemory);
    defer rows.deinit(alloc);
    saveRows(alloc, dir, rows.items, previous);
}

/// The reader's ceiling is the file's size, header and digest included, so the
/// writer counts them too.
fn fileFits(payload_len: usize) bool {
    const overhead = magic.len + Sha256.digest_length;
    return payload_len <= max_bytes - overhead;
}

/// Whether facts read this way may be written back.
///
/// A fenced read comes from `session.legacy.json`, a stable snapshot the
/// fingerprint does not describe, so it may already be behind the session. A
/// projection the log has moved past was not replayed, so its facts come from
/// a manifest the fingerprint does not describe either. A role that could not
/// be checked may be a child's, and a child is not a session a person resumes,
/// so its row would be wrong and could stay wrong: the failure may leave the
/// files' stamps untouched, and then nothing would ever correct it.
fn cacheable(projection: session_store_types.ProjectionState, fenced: bool, managed: ?bool) bool {
    if (fenced or managed == null) return false;
    return switch (projection) {
        .current, .replayed, .missing, .invalid => true,
        .stale => false,
    };
}

/// The rows the entries carry, in the order they were read.
fn rowsOf(alloc: Allocator, entries: []const Entry) ?collections.List(Row) {
    var rows: collections.List(Row) = .empty;
    errdefer rows.deinit(alloc);
    rows.ensureTotalCapacity(alloc, entries.len) catch return null;
    for (entries) |*entry| {
        const row = entryRow(entry) orelse continue;
        rows.appendAssumeCapacity(row);
    }
    return rows;
}

/// Keeps what a cancelled pass verified, beside the rows it never reached.
fn saveCancelled(
    alloc: Allocator,
    dir: ?io_mod.VerifiedDir,
    cached: *const Loaded,
    workers: []const CatalogWorker,
) void {
    var rows: collections.List(Row) = .empty;
    defer rows.deinit(alloc);
    var visited: collections.StringArrayMap(void) = .empty;
    defer visited.deinit(alloc);
    for (workers) |worker| {
        for (worker.entries.items) |*entry| {
            // Every session this pass read is visited, whether or not it left a
            // row: one it could not verify must not keep the row it had.
            visited.put(alloc, entry.id(), {}) catch return logNotWritten(error.OutOfMemory);
            const row = entryRow(entry) orelse continue;
            rows.append(alloc, row) catch return logNotWritten(error.OutOfMemory);
        }
        for (worker.invalid.items) |id| visited.put(alloc, id, {}) catch return logNotWritten(error.OutOfMemory);
    }
    if (cached.parsed) |previous| {
        for (previous) |row| {
            if (visited.contains(row.id)) continue;
            rows.append(alloc, row) catch return logNotWritten(error.OutOfMemory);
        }
    }
    saveRows(alloc, dir, rows.items, cached.bytes);
}

/// Writes `rows`, each already verified against its folder. A pass that was
/// cancelled adds the rows it did not visit, so the work it did keeps its
/// value: a reader re-verifies every row before using it, so a row written
/// earlier is always checked again.
fn saveRows(alloc: Allocator, dir: ?io_mod.VerifiedDir, rows: []const Row, previous: ?[]const u8) void {
    const root = dir orelse return;
    // A listing that a test holds to writing nothing must not write this file.
    if (io_mod.getenv("FX_TEST_FAIL_ON_DURABLE_MUTATION")) |value| {
        if (std.mem.eql(u8, value, "1")) return;
    }
    // A profile with no v1 sessions gets no file: there is nothing to say,
    // and a listing on a profile it does not own must leave it alone.
    if (rows.len == 0 and previous == null) return;
    const bytes = encodeRows(alloc, rows) catch |err| return logNotWritten(err);
    defer alloc.free(bytes);
    if (previous) |old| if (std.mem.eql(u8, old, bytes)) return;
    var verified = root;
    io_mod.durableReplaceVerified(alloc, &verified, file_name, bytes) catch |err| logNotWritten(err);
}

fn decodeRows(alloc: Allocator, payload: []const u8) ![]Row {
    var cursor = ByteCursor{ .bytes = payload };
    const count = try cursor.readInt(u32);
    if (count > max_records) return error.InvalidCatalogCache;
    const rows = try alloc.alloc(Row, count);
    errdefer alloc.free(rows);
    for (rows) |*row| {
        const id = try cursor.readString();
        session_layout.validateSessionId(id) catch return error.InvalidCatalogCache;
        const raw_fingerprint = try cursor.take(@sizeOf(Fingerprint));
        const fingerprint_value: Fingerprint = raw_fingerprint[0..@sizeOf(Fingerprint)].*;
        const value: @FieldType(Row, "value") = switch (try cursor.readByte()) {
            0 => .excluded,
            1 => visible: {
                const flags = try cursor.readByte();
                if (flags & ~@as(u8, 0b111) != 0) return error.InvalidCatalogCache;
                const summary = Summary{
                    .display_metadata_present = flags & (1 << 0) != 0,
                    .has_checkpoint = flags & (1 << 1) != 0,
                    .has_managed_children = flags & (1 << 2) != 0,
                    .created_at_ms = try cursor.readInt(i64),
                    .updated_at_ms = try cursor.readInt(i64),
                    .history_len = try cursor.readInt(u64),
                    .workspace_root = try cursor.readOptionalString(),
                    .origin_workspace_root = try cursor.readOptionalString(),
                    .title = try cursor.readOptionalString(),
                    .preview = try cursor.readOptionalString(),
                    .language = try cursor.readString(),
                };
                if (!summary.persistable()) return error.InvalidCatalogCache;
                break :visible .{ .visible = summary };
            },
            else => return error.InvalidCatalogCache,
        };
        row.* = .{ .id = id, .fingerprint = fingerprint_value, .value = value };
    }
    if (!cursor.done()) return error.InvalidCatalogCache;
    return rows;
}

const ByteCursor = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn take(self: *ByteCursor, len: usize) ![]const u8 {
        const end = std.math.add(usize, self.offset, len) catch
            return error.InvalidCatalogCache;
        if (end > self.bytes.len) return error.InvalidCatalogCache;
        const result = self.bytes[self.offset..end];
        self.offset = end;
        return result;
    }

    fn readByte(self: *ByteCursor) !u8 {
        return (try self.take(1))[0];
    }

    fn readInt(self: *ByteCursor, comptime T: type) !T {
        const raw = try self.take(@sizeOf(T));
        return std.mem.readInt(T, raw[0..@sizeOf(T)], .little);
    }

    fn readString(self: *ByteCursor) ![]const u8 {
        return self.take(try self.readInt(u32));
    }

    fn readOptionalString(self: *ByteCursor) !?[]const u8 {
        const len = try self.readInt(u32);
        if (len == std.math.maxInt(u32)) return null;
        return @as(?[]const u8, try self.take(len));
    }

    fn done(self: ByteCursor) bool {
        return self.offset == self.bytes.len;
    }
};

/// Stats are freshness evidence only. Cache misses still use canonical discovery and admission.
fn fingerprint(dir: std.Io.Dir, id: []const u8) !?Fingerprint {
    try session_layout.validateSessionId(id);
    const before = (try statOptional(dir, id)) orelse return null;
    if (before.kind != .directory) return null;
    var digest = Sha256.init(.{});
    addStat(&digest, before);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Classification observes each of these files, and its result depends on
    // whether each is present: a legacy session carries no event log, and a
    // schema_v3 session whose manifest is lost is listed from its log. Their
    // presence, absence, or replacement must invalidate a cached row, so bind
    // them into the digest.
    for ([_][]const u8{ "session.json", "events.jsonl", "authority.json", "authority.pending.json", "display.json" }) |name| {
        const path = try fmt_rt.bufPrint(&path_buffer, "{s}/{s}", .{ id, name });
        if (try statOptional(dir, path)) |stat| {
            if (stat.kind != .file or stat.nlink != 1) return null;
            digest.update(&.{1});
            addStat(&digest, stat);
        } else digest.update(&.{0});
    }
    const child_path = try fmt_rt.bufPrint(&path_buffer, "{s}/subagent", .{id});
    const child = try statOptional(dir, child_path);
    if (child) |stat| {
        if (stat.kind != .directory) return null;
        digest.update(&.{1});
        addStat(&digest, stat);
        for ([_][]const u8{ "owner.json", "control.json" }) |name| {
            const path = try fmt_rt.bufPrint(&path_buffer, "{s}/subagent/{s}", .{ id, name });
            if (try statOptional(dir, path)) |marker| {
                if (marker.kind != .file or marker.nlink != 1) return null;
                digest.update(&.{1});
                addStat(&digest, marker);
            } else digest.update(&.{0});
        }
    } else digest.update(&.{0});
    const after = (try statOptional(dir, id)) orelse return null;
    if (!sameStat(before, after)) return null;
    var value: Fingerprint = undefined;
    digest.final(&value);
    return value;
}

const DirFingerprint = struct {
    stamp: ?Fingerprint,
    dir_stat: ?std.Io.File.Stat = null,
    events_stat: ?std.Io.File.Stat = null,
    subagent_stat: ?std.Io.File.Stat = null,
    subagent_owner_stat: ?std.Io.File.Stat = null,
    subagent_control_stat: ?std.Io.File.Stat = null,
    /// False only when `subagent` was observed missing in this snapshot.
    may_have_subagent_dir: bool = true,
};

const SubagentBefore = union(enum) {
    absent,
    present: struct {
        dir: std.Io.File.Stat,
        owner: ?std.Io.File.Stat,
        control: ?std.Io.File.Stat,
    },
    unknown,
};

fn observeSubagentBefore(session_dir: std.Io.Dir) SubagentBefore {
    const child = (statOptional(session_dir, "subagent") catch return .unknown) orelse return .absent;
    if (child.kind != .directory) return .unknown;
    const owner = statOptional(session_dir, "subagent/owner.json") catch return .unknown;
    const control = statOptional(session_dir, "subagent/control.json") catch return .unknown;
    return .{ .present = .{
        .dir = child,
        .owner = owner,
        .control = control,
    } };
}

/// Same digest as `fingerprint`, taken relative to an already-open verified
/// session directory handle to avoid repeated `"<id>/<name>"` path traversal
/// and record whether `subagent/` is present.
fn fingerprintInDir(session_dir: std.Io.Dir) !DirFingerprint {
    const before = try session_dir.stat(io_mod.getIo());
    if (before.kind != .directory) return .{ .stamp = null };
    var digest = Sha256.init(.{});
    addStat(&digest, before);
    var events_stat: ?std.Io.File.Stat = null;
    for ([_][]const u8{ "session.json", "events.jsonl", "authority.json", "authority.pending.json", "display.json" }) |name| {
        if (try statOptional(session_dir, name)) |stat| {
            if (stat.kind != .file or stat.nlink != 1) return .{ .stamp = null };
            if (std.mem.eql(u8, name, "events.jsonl")) events_stat = stat;
            digest.update(&.{1});
            addStat(&digest, stat);
        } else digest.update(&.{0});
    }
    const child = try statOptional(session_dir, "subagent");
    var may_have_subagent_dir = false;
    var subagent_stat: ?std.Io.File.Stat = null;
    var subagent_owner_stat: ?std.Io.File.Stat = null;
    var subagent_control_stat: ?std.Io.File.Stat = null;
    if (child) |stat| {
        may_have_subagent_dir = true;
        if (stat.kind != .directory) return .{ .stamp = null, .may_have_subagent_dir = true };
        subagent_stat = stat;
        digest.update(&.{1});
        addStat(&digest, stat);
        for ([_][]const u8{ "subagent/owner.json", "subagent/control.json" }) |path| {
            if (try statOptional(session_dir, path)) |marker| {
                if (marker.kind != .file or marker.nlink != 1) return .{ .stamp = null, .may_have_subagent_dir = true };
                if (std.mem.eql(u8, path, "subagent/owner.json")) subagent_owner_stat = marker else subagent_control_stat = marker;
                digest.update(&.{1});
                addStat(&digest, marker);
            } else digest.update(&.{0});
        }
    } else digest.update(&.{0});
    const after = try session_dir.stat(io_mod.getIo());
    if (!sameStat(before, after)) return .{ .stamp = null, .may_have_subagent_dir = may_have_subagent_dir };
    var value: Fingerprint = undefined;
    digest.final(&value);
    return .{
        .stamp = value,
        .dir_stat = after,
        .events_stat = events_stat,
        .subagent_stat = subagent_stat,
        .subagent_owner_stat = subagent_owner_stat,
        .subagent_control_stat = subagent_control_stat,
        .may_have_subagent_dir = may_have_subagent_dir,
    };
}

fn statOptional(dir: std.Io.Dir, path: []const u8) !?std.Io.File.Stat {
    return dir.statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => err,
    };
}

fn sameStat(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
    return a.inode == b.inode and a.nlink == b.nlink and a.kind == b.kind and a.size == b.size and
        a.permissions.toMode() == b.permissions.toMode() and a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

fn sameOptionalStat(a: ?std.Io.File.Stat, b: ?std.Io.File.Stat) bool {
    if (a) |sa| {
        const sb = b orelse return false;
        return sameStat(sa, sb);
    }
    return b == null;
}

fn addStat(hash: *Sha256, stat: std.Io.File.Stat) void {
    const values = [_]u128{ stat.inode, stat.nlink, stat.size, @backingInt(stat.kind), stat.permissions.toMode(), @bitCast(@as(i128, stat.mtime.nanoseconds)), @bitCast(@as(i128, stat.ctime.nanoseconds)) };
    var bytes: [16]u8 = undefined;
    for (values) |value| {
        std.mem.writeInt(u128, &bytes, value, .little);
        hash.update(&bytes);
    }
}

/// Every listable session in newest-first order, plus the number of session
/// directories that could not be classified during this refresh.
pub const ActionableSessionCatalog = struct {
    summaries: std.ArrayList(session_store.SessionSummary) = .empty,
    /// Rows this listing answered from the index instead of reading the
    /// sessions, and the sessions it read. Diagnostics only: both are facts
    /// about the same catalog.
    reused: usize = 0,
    read: usize = 0,
    skipped_invalid: usize = 0,
    /// Owned ids of the sessions counted in `skipped_invalid`, which v2's
    /// listing still shows until they are converted or refused (D59).
    invalid_ids: collections.List([]u8) = .empty,

    pub fn deinit(self: *ActionableSessionCatalog, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.deinit(alloc);
        for (self.invalid_ids.items) |id| alloc.free(id);
        self.invalid_ids.deinit(alloc);
        self.* = undefined;
    }
};

const CatalogRead = struct {
    store: session_store.Store,
    /// Candidate ids already read during the initial single-pass folder scan.
    prefetched: []const []u8 = &.{},
    prefetched_index: usize = 0,
    /// Remaining iterator when the folder held more than `sessions_before_helper_threads` entries.
    candidates: ?session_store.CandidateIterator = null,
    iterator_mutex: std.Io.Mutex = .init,
    active_id: ?[]const u8,
    cancelled: *std.atomic.Value(bool),
    /// The caller's own stop flag, so a menu that closes ends the scan too.
    external: ?*const std.atomic.Value(bool) = null,
    cache: *const Loaded,
    reused: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    skipped_invalid: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    /// The flag a read is given, which it polls for as long as it runs. When
    /// the caller has one, that is the flag itself: the caller sets it while
    /// the read is inside a large file, and no copy made before the read could
    /// see that. Without one, the pass's own flag answers.
    fn readCancel(self: *CatalogRead) *const std.atomic.Value(bool) {
        if (self.external) |external| return external;
        return self.cancelled;
    }

    /// Whether the pass should stop now, from either flag.
    fn syncCancel(self: *CatalogRead) bool {
        if (self.cancelled.load(.acquire)) return true;
        const external = self.external orelse return false;
        if (!external.load(.acquire)) return false;
        self.cancelled.store(true, .release);
        return true;
    }

    /// Next candidate id; returns `.borrowed` for prefetched ids owned by the
    /// caller of `listActionableCatalog`, or `.owned` for iterator ids.
    const NextId = union(enum) {
        borrowed: []const u8,
        owned: []u8,

        fn slice(self: NextId) []const u8 {
            return switch (self) {
                .borrowed => |id| id,
                .owned => |id| id,
            };
        }

        fn deinit(self: NextId, alloc: Allocator) void {
            switch (self) {
                .borrowed => {},
                .owned => |id| alloc.free(id),
            }
        }
    };

    fn nextId(self: *CatalogRead, alloc: Allocator) !?NextId {
        self.iterator_mutex.lockUncancelable(io_mod.getIo());
        defer self.iterator_mutex.unlock(io_mod.getIo());
        if (self.syncCancel()) return error.Cancelled;
        if (self.prefetched_index < self.prefetched.len) {
            const id = self.prefetched[self.prefetched_index];
            self.prefetched_index += 1;
            return .{ .borrowed = id };
        }
        if (self.candidates) |*candidates| {
            const id = (try candidates.nextId(alloc, self.readCancel())) orelse return null;
            return .{ .owned = id };
        }
        return null;
    }
};

const CatalogWorker = struct {
    read: *CatalogRead,
    alloc: Allocator,
    entries: collections.List(Entry) = .empty,
    /// Owned ids this worker counted in `skipped_invalid`.
    invalid: collections.List([]u8) = .empty,
    failure: ?anyerror = null,

    fn run(self: *CatalogWorker) void {
        self.readAll() catch |err| {
            self.failure = err;
            self.read.cancelled.store(true, .release);
        };
    }

    fn readAll(self: *CatalogWorker) !void {
        const dir = self.read.store.canonical_root.sessions orelse return;
        while (try self.read.nextId(self.alloc)) |next| {
            defer next.deinit(self.alloc);
            const id = next.slice();
            if (self.read.syncCancel()) return error.Cancelled;

            // Only stat through `sessions_dir` first when this id has a row in
            // `.resume-catalog` that could be reused without opening the folder.
            var before: ?Fingerprint = null;
            if (self.read.cache.index.contains(id)) {
                before = fingerprint(dir.dir, id) catch null;
                if (before) |stamp| {
                    if (try self.read.cache.reuse(self.alloc, id, stamp)) |value| {
                        var entry = value;
                        errdefer entry.deinit(self.alloc);
                        try self.entries.append(self.alloc, entry);
                        _ = self.read.reused.fetchAdd(1, .monotonic);
                        continue;
                    }
                }
            }

            // Open the session directory once and reuse its handle across the
            // classification, child-identity, and cache-stamp checks.
            var opened_dir = self.read.store.openReadOnlySessionDirWithStat(id) catch |err| {
                session_discovery.logDiscoveryError(.read_only_list, id, null, null, err);
                _ = self.read.skipped_invalid.fetchAdd(1, .monotonic);
                try self.invalid.ensureUnusedCapacity(self.alloc, 1);
                self.invalid.appendAssumeCapacity(try self.alloc.dupe(u8, id));
                continue;
            };
            defer opened_dir.dir.close();
            var session_dir = opened_dir.dir;
            const dir_before = opened_dir.stat;

            // A fenced session is listed from its stable snapshot, which its
            // own name says may be behind; it is never written back.
            var fenced = false;
            var candidate = session_store.Store.readOnlyCandidateInDir(self.alloc, &session_dir, id, self.read.readCancel()) catch |err| switch (err) {
                error.OutOfMemory, error.Cancelled => return err,
                else => fallback: {
                    // A legacy upgrade interrupted mid-rename stays listed from
                    // its stable snapshot; opening it refuses it and keeps it
                    // for `fx session recover` (D70).
                    if (session_store.Store.readOnlyFencedLegacyCandidateInDir(self.alloc, &session_dir, id, self.read.readCancel())) |value| {
                        fenced = true;
                        break :fallback value;
                    } else |fallback_err| switch (fallback_err) {
                        error.OutOfMemory, error.Cancelled => return fallback_err,
                        else => {},
                    }
                    session_discovery.logDiscoveryError(.read_only_list, id, null, null, err);
                    _ = self.read.skipped_invalid.fetchAdd(1, .monotonic);
                    try self.invalid.ensureUnusedCapacity(self.alloc, 1);
                    self.invalid.appendAssumeCapacity(try self.alloc.dupe(u8, id));
                    continue;
                },
            };
            var owned = true;
            defer if (owned) candidate.deinit(self.alloc);
            const is_active = if (self.read.active_id) |active| std.mem.eql(u8, id, active) else false;
            if (is_active and !candidate.summary.hasResumableContent()) continue;
            if (self.read.syncCancel()) return error.Cancelled;
            // Empty sessions stay listed; the picker alone hides rows without
            // resumable content. Snapshot `subagent/` before checking managed
            // child markers so mutations inside an existing `subagent/` dir are
            // detected even when `session_dir`'s own stat does not change.
            const subagent_before: SubagentBefore = if (before == null)
                observeSubagentBefore(session_dir.dir)
            else
                .unknown;
            const managed: ?bool = child_state.isDiscoveredManagedChildSessionInDir(
                self.read.store,
                self.alloc,
                &session_dir,
                candidate.summary.id,
                candidate.subagent_child,
                subagent_before != .absent,
            ) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // An unverifiable marker or first event stays listed, as
                // `fx sessions` always did; exact resume still refuses a real
                // child. What cannot be verified is not written back.
                else => null,
            };
            // Facts worth keeping: read from the session's own current files,
            // not from a fence's older snapshot, a projection that could not
            // be replayed, or a child check that could not answer. When `before`
            // was already taken (cache miss on an existing row), require both
            // fingerprints to match; otherwise require the directory stat,
            // observed event-log stat, and subagent directory/marker stats to
            // match `after` so concurrent atomic replacements, log appends, or
            // child-marker additions are never stamped under stale facts.
            const authoritative = cacheable(candidate.projection_state, fenced, managed);
            if (comptime builtin.is_test) {
                if (test_after_candidate_read) |hook| hook(session_dir.dir);
            }
            const verified: ?Fingerprint = blk: {
                if (!authoritative) break :blk null;
                const after_probe = fingerprintInDir(session_dir.dir) catch DirFingerprint{ .stamp = null };
                const after = after_probe.stamp orelse break :blk null;
                if (before) |b| {
                    break :blk if (std.mem.eql(u8, &b, &after)) after else null;
                }
                const after_dir = after_probe.dir_stat orelse break :blk null;
                if (!sameStat(dir_before, after_dir)) break :blk null;
                if (candidate.observed_event_log_stat) |observed_events| {
                    const after_events = after_probe.events_stat orelse break :blk null;
                    if (!sameStat(observed_events, after_events)) break :blk null;
                } else if (after_probe.events_stat != null) {
                    break :blk null;
                }
                switch (subagent_before) {
                    .absent => {
                        if (after_probe.may_have_subagent_dir or after_probe.subagent_stat != null) break :blk null;
                    },
                    .present => |pre| {
                        const after_subagent = after_probe.subagent_stat orelse break :blk null;
                        if (!sameStat(pre.dir, after_subagent)) break :blk null;
                        if (!sameOptionalStat(pre.owner, after_probe.subagent_owner_stat)) break :blk null;
                        if (!sameOptionalStat(pre.control, after_probe.subagent_control_stat)) break :blk null;
                    },
                    .unknown => break :blk null,
                }
                break :blk after;
            };
            const excluded = managed orelse false;
            var entry = Entry{
                .value = if (excluded) .{ .excluded = try self.alloc.dupe(u8, id) } else .{ .visible = candidate.summary },
                .fingerprint = verified,
            };
            if (!excluded) owned = false;
            errdefer entry.deinit(self.alloc);
            try self.entries.append(self.alloc, entry);
        }
    }
};

/// Whether the store holds more than `session_limit` sessions, from their
/// folder names alone (used by unit tests).
fn holdsMoreSessionsThan(
    store: session_store.Store,
    alloc: Allocator,
    session_limit: usize,
    cancel: ?*const std.atomic.Value(bool),
) !bool {
    var candidates = store.readOnlyCandidates();
    var prefetched: collections.List([]u8) = .empty;
    defer {
        for (prefetched.items) |id| alloc.free(id);
        prefetched.deinit(alloc);
    }
    return prefetchCandidateIds(&candidates, alloc, session_limit, cancel, &prefetched);
}

/// Reads up to `session_limit + 1` candidate ids in one pass so small stores
/// avoid scanning the sessions folder twice.
fn prefetchCandidateIds(
    candidates: *session_store.CandidateIterator,
    alloc: Allocator,
    session_limit: usize,
    cancel: ?*const std.atomic.Value(bool),
    out: *collections.List([]u8),
) !bool {
    while (try candidates.nextId(alloc, cancel)) |id| {
        errdefer alloc.free(id);
        try out.append(alloc, id);
        if (out.items.len > session_limit) return true;
    }
    return false;
}

/// Every listable v1 session, newest first, `active_id` left out. Rows whose
/// fingerprints still match the index are reused without opening their
/// sessions; the rest are classified by canonical discovery. The rows this
/// pass verified are written back, so the next listing needs only a stat per
/// session. Caller owns the returned catalog.
pub fn listActionableCatalog(
    store: session_store.Store,
    alloc: Allocator,
    active_id: ?[]const u8,
    external_cancel: ?*const std.atomic.Value(bool),
) !ActionableSessionCatalog {
    // A worker that fails stops the others.
    var stop = std.atomic.Value(bool).init(false);
    if (external_cancel) |cancel| if (cancel.load(.acquire)) {
        debug_trace.logf("core", "session catalog cache cancelled read=0", .{});
        return error.Cancelled;
    };
    const stop_requested = &stop;
    var cached = try Loaded.load(std.heap.c_allocator, store.canonical_root.sessions);
    defer cached.deinit(std.heap.c_allocator);
    // Worker storage is independent of the caller's allocator and ends after the merge.
    const worker_alloc = std.heap.c_allocator;
    var candidates = store.readOnlyCandidates();
    var prefetched: collections.List([]u8) = .empty;
    defer {
        for (prefetched.items) |id| worker_alloc.free(id);
        prefetched.deinit(worker_alloc);
    }
    const start_helpers = prefetchCandidateIds(
        &candidates,
        worker_alloc,
        sessions_before_helper_threads,
        external_cancel,
        &prefetched,
    ) catch |err| switch (err) {
        error.Cancelled => {
            debug_trace.logf("core", "session catalog cache cancelled read=0", .{});
            return error.Cancelled;
        },
        else => return err,
    };
    var read = CatalogRead{
        .store = store,
        .prefetched = prefetched.items,
        .candidates = if (start_helpers) candidates else null,
        .active_id = active_id,
        .cancelled = stop_requested,
        .external = external_cancel,
        .cache = &cached,
    };
    var workers: [4]CatalogWorker = undefined;
    for (&workers) |*worker| worker.* = .{ .read = &read, .alloc = worker_alloc };
    defer for (&workers) |*worker| {
        for (worker.entries.items) |*entry| entry.deinit(worker_alloc);
        worker.entries.deinit(worker_alloc);
        for (worker.invalid.items) |id| worker_alloc.free(id);
        worker.invalid.deinit(worker_alloc);
    };
    var threads: [workers.len - 1]?std.Thread = @splat(null);
    errdefer {
        stop_requested.store(true, .release);
        for (&threads) |*handle| {
            if (handle.*) |thread| thread.join();
            handle.* = null;
        }
    }
    if (start_helpers) {
        for (&threads, workers[1..]) |*handle, *worker| {
            handle.* = try std.Thread.spawn(.{}, CatalogWorker.run, .{worker});
        }
    }
    workers[0].run();
    for (&threads) |*handle| {
        if (handle.*) |thread| thread.join();
        handle.* = null;
    }
    for (workers) |worker| {
        if (worker.failure) |err| {
            if (err != error.Cancelled) return err;
        }
    }
    if (stop_requested.load(.acquire)) {
        // The caller stopped waiting, but the work done so far is real: the
        // menu that closes early still leaves the next listing a shorter
        // scan, so keep what was verified and the rows not yet visited.
        var examined: usize = 0;
        for (&workers) |*worker| examined += worker.entries.items.len + worker.invalid.items.len;
        saveCancelled(worker_alloc, store.canonical_root.sessions, &cached, &workers);
        debug_trace.logf("core", "session catalog cache cancelled read={d}", .{examined});
        return error.Cancelled;
    }
    var entries: collections.List(Entry) = .empty;
    defer {
        for (entries.items) |*entry| entry.deinit(worker_alloc);
        entries.deinit(worker_alloc);
    }
    for (&workers) |*worker| {
        try entries.appendSlice(worker_alloc, worker.entries.items);
        worker.entries.items.len = 0;
    }
    var catalog: ActionableSessionCatalog = .{ .skipped_invalid = read.skipped_invalid.load(.monotonic) };
    errdefer catalog.deinit(alloc);
    for (workers) |worker| for (worker.invalid.items) |id| {
        if (active_id) |active| if (std.mem.eql(u8, active, id)) continue;
        try catalog.invalid_ids.ensureUnusedCapacity(alloc, 1);
        catalog.invalid_ids.appendAssumeCapacity(try alloc.dupe(u8, id));
    };
    for (entries.items) |entry| {
        switch (entry.value) {
            .visible => |summary| {
                if (active_id) |active| if (std.mem.eql(u8, active, summary.id)) continue;
                var copy = try summary_codec.cloneSessionSummary(alloc, summary);
                errdefer copy.deinit(alloc);
                try catalog.summaries.append(alloc, copy);
            },
            .excluded => {},
        }
    }
    catalog.reused = read.reused.load(.monotonic);
    catalog.read = entries.items.len -| catalog.reused;
    debug_trace.logf("core", "session catalog cache reused={d} read={d} skipped_invalid={d}", .{ catalog.reused, catalog.read, catalog.skipped_invalid });
    // The rows this pass verified, so the next listing needs only a stat per
    // session. Written after the facts are complete, atomically, and never at
    // the cost of the listing. When every session was answered from the file
    // and the file holds that many rows, it already says exactly this, so
    // nothing is even encoded.
    const unchanged = catalog.read == 0 and
        (cached.parsed == null or cached.parsed.?.len == entries.items.len);
    if (!unchanged) save(worker_alloc, store.canonical_root.sessions, entries.items, cached.bytes);
    summary_codec.sortSummariesNewestFirst(catalog.summaries.items);
    return catalog;
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "catalog cache ignores a FIFO without blocking" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ root, file_name }, 0);
    if (mkfifo(path, 0o600) != 0) return error.SkipZigTest;
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    // Reading a FIFO waits for a writer that never comes; the index is ignored.
    var loaded = try Loaded.load(alloc, dir);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.parsed == null);
}

test "catalog rows reject a v5 JSON payload relabelled v6" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    const payload = "[{\"id\":\"legacy\",\"fingerprint\":\"" ++ text_utils.repeat("1", 64) ++ "\",\"value\":{\"legacy_ranking\":{\"workspace_root\":\"/workspace\",\"updated_at_ms\":20}}}]";
    var digest: Fingerprint = undefined;
    Sha256.hash(payload, &digest, .{});
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try bytes.writer.writeAll(magic);
    try bytes.writer.writeAll(&digest);
    try bytes.writer.writeAll(payload);
    try io_mod.durableReplaceVerified(alloc, &dir, file_name, bytes.written());
    var loaded = try Loaded.load(alloc, dir);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.parsed == null);
}

test "catalog fingerprint binds authority fence display sidecar and missing event log" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "session");
    {
        var file = try tmp.dir.createFile(std.testing.io, "session/session.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    // Legacy sessions carry no event log; the fingerprint must still exist.
    const legacy = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expectEqual(legacy, (try fingerprint(tmp.dir, "session")).?);
    // A later appearance of events.jsonl invalidates the legacy observation.
    {
        var file = try tmp.dir.createFile(std.testing.io, "session/events.jsonl", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    const with_events = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expect(!std.mem.eql(u8, &legacy, &with_events));
    // Adding or removing the authority marker, fence, or display sidecar must
    // invalidate the observation even when session.json and events.jsonl are
    // untouched.
    for ([_][]const u8{ "authority.json", "authority.pending.json", "display.json" }) |name| {
        const path = try std.testing.allocator.print("session/{s}", .{name});
        defer std.testing.allocator.free(path);
        const absent = (try fingerprint(tmp.dir, "session")).?;
        var file = try tmp.dir.createFile(std.testing.io, path, .{});
        try file.writeStreamingAll(std.testing.io, "{}\n");
        file.close(std.testing.io);
        const present = (try fingerprint(tmp.dir, "session")).?;
        try std.testing.expect(!std.mem.eql(u8, &absent, &present));
        try tmp.dir.deleteFile(std.testing.io, path);
    }
}

test "fingerprintInDir matches fingerprint byte-for-byte with and without subagent markers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "session");
    {
        var file = try tmp.dir.createFile(std.testing.io, "session/session.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    {
        var session_dir = try tmp.dir.openDir(std.testing.io, "session", .{ .iterate = true, .follow_symlinks = false });
        defer session_dir.close(std.testing.io);
        const via_parent = (try fingerprint(tmp.dir, "session")).?;
        const via_dir = try fingerprintInDir(session_dir);
        try std.testing.expectEqualSlices(u8, &via_parent, &via_dir.stamp.?);
        try std.testing.expect(!via_dir.may_have_subagent_dir);
    }
    try tmp.dir.createDirPath(std.testing.io, "session/subagent");
    {
        var marker = try tmp.dir.createFile(std.testing.io, "session/subagent/owner.json", .{});
        defer marker.close(std.testing.io);
        try marker.writeStreamingAll(std.testing.io, "{}\n");
    }
    {
        var session_dir = try tmp.dir.openDir(std.testing.io, "session", .{ .iterate = true, .follow_symlinks = false });
        defer session_dir.close(std.testing.io);
        const via_parent = (try fingerprint(tmp.dir, "session")).?;
        const via_dir = try fingerprintInDir(session_dir);
        try std.testing.expectEqualSlices(u8, &via_parent, &via_dir.stamp.?);
        try std.testing.expect(via_dir.may_have_subagent_dir);
    }
}

test "catalog fingerprint detects event appends and child directory permissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "session/subagent");
    for ([_][]const u8{ "session/session.json", "session/events.jsonl" }) |path| {
        var file = try tmp.dir.createFile(std.testing.io, path, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    const first = (try fingerprint(tmp.dir, "session")).?;
    var events = try tmp.dir.openFile(std.testing.io, "session/events.jsonl", .{ .mode = .read_write });
    defer events.close(std.testing.io);
    try events.writePositionalAll(std.testing.io, "more\n", 3);
    const appended = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expect(!std.mem.eql(u8, &first, &appended));
    var child = try tmp.dir.openDir(std.testing.io, "session/subagent", .{ .iterate = true });
    defer child.close(std.testing.io);
    try child.setPermissions(std.testing.io, .fromMode(0o700));
    const private = (try fingerprint(tmp.dir, "session")).?;
    try child.setPermissions(std.testing.io, .fromMode(0o755));
    const changed = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expect(!std.mem.eql(u8, &private, &changed));
}

test "counting the sessions asks the caller's stop" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/one");
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/two");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    // A pass that is not stopped counts as usual.
    try std.testing.expect(try holdsMoreSessionsThan(store, alloc, 1, &cancel));
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, holdsMoreSessionsThan(store, alloc, 1, &cancel));
}

test "a store holds more sessions than the limit only past it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/session-0");
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/session-1");
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/session-2");
    {
        var file = try tmp.dir.createFile(std.testing.io, ".fx/sessions/session-3", .{});
        file.close(std.testing.io);
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);
    try std.testing.expect(!try holdsMoreSessionsThan(store, alloc, 3, null));
    try std.testing.expect(try holdsMoreSessionsThan(store, alloc, 2, null));
    try std.testing.expect(!try holdsMoreSessionsThan(store, alloc, 4, null));
}

test "catalog rows encode exactly what the reader decodes, and bind their fingerprint" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();

    var entries: [2]Entry = undefined;
    entries[0] = .{
        .value = .{ .visible = .{
            .id = try alloc.dupe(u8, "1786460757753-listed"),
            .workspace_root = try alloc.dupe(u8, "/w"),
            .origin_workspace_root = null,
            .title = try alloc.dupe(u8, "\"a title\""),
            .preview = try alloc.dupe(u8, "a preview"),
            .display_metadata_present = true,
            .created_at_ms = 1000,
            .updated_at_ms = 3000,
            .conversation_language = session.ConversationLanguage.literal("en"),
            .history_len = 7,
            .has_checkpoint = true,
            .has_managed_children = false,
        } },
        .fingerprint = @as(Fingerprint, @splat(7)),
    };
    defer entries[0].deinit(alloc);
    entries[1] = .{
        .value = .{ .excluded = try alloc.dupe(u8, "1786460757753-child") },
        .fingerprint = @as(Fingerprint, @splat(9)),
    };
    defer entries[1].deinit(alloc);

    const bytes = try encode(alloc, &entries);
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, &dir, file_name, bytes);

    var loaded = try Loaded.load(alloc, dir);
    defer loaded.deinit(alloc);
    const rows = loaded.parsed.?;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    // In id order, so an unchanged catalog encodes to the same bytes.
    try std.testing.expectEqualStrings("1786460757753-child", rows[0].id);
    try std.testing.expectEqualStrings("1786460757753-listed", rows[1].id);
    const summary = rows[1].value.visible;
    try std.testing.expectEqualStrings("/w", summary.workspace_root.?);
    try std.testing.expectEqual(@as(i64, 1000), summary.created_at_ms);
    try std.testing.expectEqual(@as(i64, 3000), summary.updated_at_ms);
    try std.testing.expectEqual(@as(u64, 7), summary.history_len);
    try std.testing.expectEqualStrings("en", summary.language);
    try std.testing.expect(summary.display_metadata_present);
    try std.testing.expect(summary.has_checkpoint);

    // A row answers only for the folder state it was read at.
    var reused = (try loaded.reuse(alloc, "1786460757753-listed", @as(Fingerprint, @splat(7)))).?;
    defer reused.deinit(alloc);
    try std.testing.expectEqualStrings("1786460757753-listed", reused.id());
    try std.testing.expect(try loaded.reuse(alloc, "1786460757753-listed", @as(Fingerprint, @splat(8))) == null);
}

test "catalog save leaves a file that already says the same thing alone" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var entry = Entry{
        .value = .{ .excluded = try alloc.dupe(u8, "1786460757753-child") },
        .fingerprint = @as(Fingerprint, @splat(3)),
    };
    defer entry.deinit(alloc);
    const previous = try encode(alloc, &.{entry});
    defer alloc.free(previous);

    save(alloc, dir, &.{entry}, previous);
    // Nothing to say that the file does not already say: no write at all.
    try std.testing.expectError(error.FileNotFound, dir.dir.statFile(std.testing.io, file_name, .{}));
}

test "catalog save never fails the listing, even when the rows cannot be written" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A folder where the file belongs: the replace cannot land.
    try tmp.dir.createDirPath(std.testing.io, file_name);
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var entry = Entry{
        .value = .{ .excluded = try alloc.dupe(u8, "1786460757753-child") },
        .fingerprint = @as(Fingerprint, @splat(4)),
    };
    defer entry.deinit(alloc);
    save(alloc, dir, &.{entry}, null);
    // The reader ignores what is there, so the next listing reads the folder.
    var loaded = try Loaded.load(alloc, dir);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.parsed == null);
}

test "only a session read from its own current files is written back" {
    // A projection the log agrees with, or one replayed from the log itself,
    // is a fact. A fence's snapshot, a projection the log has moved past, and
    // a child whose role could not be checked are not.
    try std.testing.expect(cacheable(.current, false, true));
    try std.testing.expect(cacheable(.current, false, false));
    try std.testing.expect(cacheable(.replayed, false, true));
    // No projection at all still means the facts came from the session's own
    // files, which the fingerprint names.
    try std.testing.expect(cacheable(.missing, false, true));
    try std.testing.expect(cacheable(.invalid, false, true));
    // A projection the log has moved past was read from a manifest that is not
    // in the fingerprint.
    try std.testing.expect(!cacheable(.stale, false, true));
    // A fenced read lists from its stable snapshot, which may be behind.
    try std.testing.expect(!cacheable(.current, true, true));
    try std.testing.expect(!cacheable(.replayed, true, true));
    // A role that could not be checked is listed, and never written back.
    try std.testing.expect(!cacheable(.current, false, null));
    try std.testing.expect(!cacheable(.replayed, false, null));
}

test "the writer's ceiling is the file the reader accepts, header included" {
    const overhead = magic.len + Sha256.digest_length;
    try std.testing.expect(fileFits(max_bytes - overhead));
    try std.testing.expect(!fileFits(max_bytes - overhead + 1));
    // The payload alone may not fill the budget the file has, and a length too
    // large to add to cannot overflow.
    try std.testing.expect(!fileFits(max_bytes));
    try std.testing.expect(!fileFits(std.math.maxInt(usize)));
}

test "a cancelled pass drops the row of a session it visited but could not verify" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();

    // Two rows on disk: one this pass will visit and cannot verify, and one it
    // never reaches.
    var kept_entries: [2]Entry = undefined;
    kept_entries[0] = .{ .value = .{ .excluded = try alloc.dupe(u8, "benchmark-visited") }, .fingerprint = @as(Fingerprint, @splat(5)) };
    defer kept_entries[0].deinit(alloc);
    kept_entries[1] = .{ .value = .{ .excluded = try alloc.dupe(u8, "benchmark-unvisited") }, .fingerprint = @as(Fingerprint, @splat(6)) };
    defer kept_entries[1].deinit(alloc);
    const bytes = try encode(alloc, &kept_entries);
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, &dir, file_name, bytes);
    var cached = try Loaded.load(alloc, dir);
    defer cached.deinit(alloc);

    // The pass read the first session and could not stamp it, and stopped
    // before the second.
    var workers: [1]CatalogWorker = .{.{ .read = undefined, .alloc = alloc }};
    defer {
        for (workers[0].entries.items) |*entry| entry.deinit(alloc);
        workers[0].entries.deinit(alloc);
    }
    try workers[0].entries.append(alloc, .{ .value = .{ .excluded = try alloc.dupe(u8, "benchmark-visited") } });

    saveCancelled(alloc, dir, &cached, &workers);

    var after = try Loaded.load(alloc, dir);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), after.parsed.?.len);
    try std.testing.expectEqualStrings("benchmark-unvisited", after.parsed.?[0].id);
}

test "a read polls the caller's own flag, so a stop inside a file is seen" {
    var internal = std.atomic.Value(bool).init(false);
    var external = std.atomic.Value(bool).init(false);
    var read = CatalogRead{
        .store = undefined,
        .candidates = undefined,
        .active_id = null,
        .cancelled = &internal,
        .external = &external,
        .cache = undefined,
    };
    // The pointer the read holds for its whole run is the caller's, not a copy
    // taken before it, so a stop that arrives mid-file is seen.
    try std.testing.expect(read.readCancel() == &external);
    external.store(true, .release);
    try std.testing.expect(read.readCancel().load(.acquire));
    // Without a caller's flag the pass's own answers.
    read.external = null;
    try std.testing.expect(read.readCancel() == &internal);
}

test "a cancelled pass drops the only row it could not verify" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();

    var kept: Entry = .{ .value = .{ .excluded = try alloc.dupe(u8, "benchmark-only") }, .fingerprint = @as(Fingerprint, @splat(2)) };
    defer kept.deinit(alloc);
    const bytes = try encode(alloc, &.{kept});
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, &dir, file_name, bytes);
    var cached = try Loaded.load(alloc, dir);
    defer cached.deinit(alloc);

    var workers: [1]CatalogWorker = .{.{ .read = undefined, .alloc = alloc }};
    defer {
        for (workers[0].entries.items) |*entry| entry.deinit(alloc);
        workers[0].entries.deinit(alloc);
    }
    try workers[0].entries.append(alloc, .{ .value = .{ .excluded = try alloc.dupe(u8, "benchmark-only") } });

    saveCancelled(alloc, dir, &cached, &workers);

    // The session was read and could not be verified, so nothing is left.
    var after = try Loaded.load(alloc, dir);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), after.parsed.?.len);
}

test "the caller's stop reaches the reads this pass makes" {
    const alloc = std.testing.allocator;
    var internal = std.atomic.Value(bool).init(false);
    var external = std.atomic.Value(bool).init(false);
    var read = CatalogRead{
        .store = undefined,
        .candidates = undefined,
        .active_id = null,
        .cancelled = &internal,
        .external = &external,
        .cache = undefined,
    };
    try std.testing.expect(!read.syncCancel());
    external.store(true, .release);
    // The pass still notices it between sessions.
    try std.testing.expect(read.syncCancel());
    try std.testing.expect(internal.load(.acquire));
    _ = alloc;
}

test "a cancelled pass keeps the rows it verified and drops the rest" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();

    var workers: [1]CatalogWorker = .{.{ .read = undefined, .alloc = alloc }};
    defer {
        for (workers[0].entries.items) |*entry| entry.deinit(alloc);
        workers[0].entries.deinit(alloc);
    }
    // One session read and verified before the stop, and one read and refused.
    try workers[0].entries.append(alloc, .{
        .value = .{ .excluded = try alloc.dupe(u8, "benchmark-verified") },
        .fingerprint = @as(Fingerprint, @splat(4)),
    });
    try workers[0].entries.append(alloc, .{ .value = .{ .excluded = try alloc.dupe(u8, "benchmark-refused") } });

    var empty: Loaded = .{};
    saveCancelled(alloc, dir, &empty, &workers);

    var after = try Loaded.load(alloc, dir);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), after.parsed.?.len);
    try std.testing.expectEqualStrings("benchmark-verified", after.parsed.?[0].id);
}

test "a listing whose caller already stopped reads nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/sessions/one");
    {
        var file = try tmp.dir.createFile(std.testing.io, ".fx/sessions/one/session.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{\"schema_version\":2,\"id\":\"one\",\"created_at_ms\":1,\"updated_at_ms\":2,\"workspace_root\":null,\"conversation_language\":\"en\",\"history_len\":1,\"history\":[{\"user\":\"u\",\"assistant\":\"a\"}]}");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/");
    defer store.deinit(alloc);

    // Uncancelled, this session is a row this listing would keep.
    var uncancelled = try listActionableCatalog(store, alloc, null, null);
    defer uncancelled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), uncancelled.summaries.items.len);
    const sessions = store.canonical_root.sessions.?.dir;
    var written = try Loaded.load(alloc, store.canonical_root.sessions);
    defer written.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), written.parsed.?.len);

    // With the row file gone, a stopped pass that wrote anything at all would
    // put it back; an unchanged comparison could not tell that apart.
    try sessions.deleteFile(std.testing.io, file_name);
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, listActionableCatalog(store, alloc, null, &cancel));
    try std.testing.expectError(error.FileNotFound, sessions.statFile(std.testing.io, file_name, .{}));
}

test "catalog listing does not cache stale conversation summary across concurrent event log append" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "11111111111111111111111111111111";
    const private = std.Io.File.Permissions.fromMode(0o600);
    try tmp.dir.createDirPath(io, ".fx/sessions/" ++ id);
    try tmp.dir.writeFile(io, .{
        .sub_path = ".fx/sessions/" ++ id ++ "/session.json",
        .flags = .{ .permissions = private },
        .data = "{\"schema_version\":4,\"id\":\"" ++ id ++ "\",\"created_at_ms\":1,\"updated_at_ms\":5000," ++
            "\"origin_workspace_root\":\"/tmp\",\"workspace_root\":\"/tmp\",\"conversation_language\":\"en\"," ++
            "\"provider\":\"gateway\",\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false," ++
            "\"title\":null,\"subagent_child\":false}",
    });
    const initial_events =
        "{\"schema_version\":1,\"seq\":1,\"timestamp_ms\":1,\"event\":{\"user\":{\"text\":\"one\"}}}\n" ++
        "{\"schema_version\":1,\"seq\":2,\"timestamp_ms\":1,\"event\":{\"assistant\":{\"text\":\"reply\"}}}\n" ++
        "{\"schema_version\":1,\"seq\":3,\"timestamp_ms\":1,\"event\":{\"turn_completed\":{}}}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = ".fx/sessions/" ++ id ++ "/events.jsonl",
        .flags = .{ .permissions = private },
        .data = initial_events,
    });

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/tmp");
    defer store.deinit(alloc);

    const Hook = struct {
        var fired: bool = false;
        fn appendTurn(session_dir: std.Io.Dir) void {
            if (fired) return;
            fired = true;
            var file = session_dir.openFile(io_mod.getIo(), "events.jsonl", .{ .mode = .read_write }) catch unreachable;
            defer file.close(io_mod.getIo());
            const stat = file.stat(io_mod.getIo()) catch unreachable;
            const appended =
                "{\"schema_version\":1,\"seq\":4,\"timestamp_ms\":2,\"event\":{\"user\":{\"text\":\"two\"}}}\n" ++
                "{\"schema_version\":1,\"seq\":5,\"timestamp_ms\":2,\"event\":{\"assistant\":{\"text\":\"reply2\"}}}\n" ++
                "{\"schema_version\":1,\"seq\":6,\"timestamp_ms\":2,\"event\":{\"turn_completed\":{}}}\n";
            file.writePositionalAll(io_mod.getIo(), appended, stat.size) catch unreachable;
        }
    };
    Hook.fired = false;
    test_after_candidate_read = Hook.appendTurn;
    defer test_after_candidate_read = null;

    var first = try listActionableCatalog(store, alloc, null, null);
    defer first.deinit(alloc);
    try std.testing.expect(Hook.fired);

    test_after_candidate_read = null;
    var second = try listActionableCatalog(store, alloc, null, null);
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), second.summaries.items.len);
    try std.testing.expectEqual(@as(usize, 2), second.summaries.items[0].history_len);
}

test "catalog listing does not cache visible session when subagent owner marker is added inside existing subagent dir" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "22222222222222222222222222222222";
    try tmp.dir.createDirPath(io, ".fx/sessions/" ++ id ++ "/subagent");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".fx/sessions/" ++ id ++ "/session.json",
        .data = "{\"schema_version\":2,\"id\":\"" ++ id ++ "\",\"created_at_ms\":1,\"updated_at_ms\":2,\"workspace_root\":\"/tmp\",\"conversation_language\":\"en\",\"history_len\":1,\"history\":[{\"user\":\"u\",\"assistant\":\"a\"}]}",
    });

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_store.Store.initReadOnlyFromHome(alloc, home, "/tmp");
    defer store.deinit(alloc);

    const Hook = struct {
        var fired: bool = false;
        fn addOwnerMarker(session_dir: std.Io.Dir) void {
            if (fired) return;
            fired = true;
            var file = session_dir.createFile(io_mod.getIo(), "subagent/owner.json", .{
                .truncate = true,
                .permissions = std.Io.File.Permissions.fromMode(0o600),
            }) catch unreachable;
            defer file.close(io_mod.getIo());
            file.writeStreamingAll(io_mod.getIo(), "{}\n") catch unreachable;
        }
    };
    Hook.fired = false;
    test_after_candidate_read = Hook.addOwnerMarker;
    defer test_after_candidate_read = null;

    var first = try listActionableCatalog(store, alloc, null, null);
    defer first.deinit(alloc);
    try std.testing.expect(Hook.fired);

    test_after_candidate_read = null;
    var second = try listActionableCatalog(store, alloc, null, null);
    defer second.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), second.summaries.items.len);
}
