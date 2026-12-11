//! What fx keeps between runs in `<profile>/control-files/`: the state of each control file the person last accepted
//! (`accepted.json`) and one marker per running fx (`runs/<pid>-<start ms>`), which a clean exit removes. A marker
//! left by a process that is gone means that run did not end cleanly. Any same-user process can rewrite these files,
//! so they only ever make fx ask, never let a change in: a record is a hint, not authority (`RULES.md` R4.4).

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const items = @import("items.zig");
const observe = @import("observe.zig");
const run_id = @import("run_id.zig");
const keys = @import("keys.zig");

pub const folder_name = "control-files";
const accepted_name = "accepted.json";
const runs_name = "runs";
/// A live run's answer over its socket: the accepted entries with their bytes, in memory only (`live_answer.zig`).
const answer_version = 1;
/// The record on disk: a fingerprint of each accepted entry, never its bytes (`fingerprint`).
const record_version = 2;
/// Only the owner reads or writes these files and folders.
pub const private_file_mode = 0o600;
pub const private_dir_mode = 0o700;
/// The most bytes `accepted.json` may hold: every control file at its cap would not fit, so a bigger record is a
/// broken one, and fx reads it as none.
const max_record_bytes: usize = 16 * 1024 * 1024;

/// `<profile root>/control-files`. The caller owns the result.
pub fn folder(alloc: std.mem.Allocator, profile_root: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ profile_root, folder_name });
}

/// Creates `path` and its parents, private to the owner.
pub fn ensurePrivateDir(path: []const u8) !void {
    const io = io_mod.getIo();
    try std.Io.Dir.cwd().createDirPath(io, path);
    try std.Io.Dir.cwd().setFilePermissions(io, path, std.Io.File.Permissions.fromMode(private_dir_mode), .{});
}

/// Writes `text` to `path` atomically, private to the owner (`RULES.md` R3.4).
pub fn writePrivateFile(alloc: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    // Private from the first byte: a put-back that brings back a deleted file of the person's never shows its text
    // to another account while it is written.
    try io_mod.writeFileAtomicPrivate(alloc, path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), path, std.Io.File.Permissions.fromMode(private_file_mode), .{});
}

/// The accepted entries of each item, or null for an item it does not hold. All memory belongs to `arena`.
pub const Accepted = [items.all.len]?[]const observe.Entry;

/// The record as read from disk: each item's fingerprints (`fingerprint`), never a file's bytes.
pub const Saved = struct {
    fingerprints: Accepted,
    /// The record was written by an fx that kept the files' bytes: they were read as fingerprints, and the record is
    /// rewritten without them at once (`Guard.startLocked`).
    legacy: bool = false,
};

/// Reads `accepted.json` as fingerprints, or null when there is none or fx cannot read it. A record of an older fx,
/// which kept the bytes, is read as their fingerprints.
pub fn readAccepted(arena: std.mem.Allocator, record_folder: []const u8) std.mem.Allocator.Error!?Saved {
    const path = try std.Io.Dir.path.join(arena, &.{ record_folder, accepted_name });
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch return null;
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(arena, &file, max_record_bytes) catch return null;
    const parsed = (try parseAny(arena, bytes)) orelse return null;
    if (parsed.version == record_version) return .{ .fingerprints = parsed.accepted };
    var fingerprints: Accepted = @splat(null);
    for (items.all, parsed.accepted, &fingerprints) |item, maybe_entries, *out| {
        const entries = maybe_entries orelse continue;
        out.* = try fingerprint(arena, item, entries);
    }
    return .{ .fingerprints = fingerprints, .legacy = true };
}

/// A live run's answer read back: the entries with their bytes, and the profile it names (`live_answer.zig`).
pub const Parsed = struct {
    accepted: Accepted,
    profile: ?[]const u8 = null,
};

/// Reads a live run's answer, or null when it is not one. All memory belongs to `arena`.
pub fn parseAccepted(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!?Parsed {
    const parsed = (try parseAny(arena, bytes)) orelse return null;
    if (parsed.version != answer_version) return null;
    return .{ .accepted = parsed.accepted, .profile = parsed.profile };
}

const AnyParsed = struct {
    version: i64,
    accepted: Accepted,
    profile: ?[]const u8,
};

/// Version 1 holds each entry's bytes (an answer, or an older fx's record); version 2 holds fingerprints in `bytes`.
fn parseAny(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!?AnyParsed {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const version = parsed.object.get("version") orelse return null;
    if (version != .integer or (version.integer != answer_version and version.integer != record_version)) return null;
    const by_item = parsed.object.get("items") orelse return null;
    if (by_item != .object) return null;
    var accepted: Accepted = @splat(null);
    for (items.all, 0..) |item, index| {
        const list = by_item.object.get(@tagName(item)) orelse continue;
        accepted[index] = (try readEntries(arena, list, version.integer == record_version)) orelse return null;
    }
    const profile: ?[]const u8 = if (parsed.object.get("profile")) |value| switch (value) {
        .string => |text| text,
        else => return null,
    } else null;
    return .{ .version = version.integer, .accepted = accepted, .profile = profile };
}

fn readEntries(arena: std.mem.Allocator, list: std.json.Value, fingerprints: bool) std.mem.Allocator.Error!?[]const observe.Entry {
    if (list != .array) return null;
    const entries = try arena.alloc(observe.Entry, list.array.items.len);
    for (list.array.items, entries) |value, *entry| {
        if (value != .object) return null;
        const rel = value.object.get("rel") orelse return null;
        const kind = value.object.get("kind") orelse return null;
        if (rel != .string or kind != .string) return null;
        const bytes: []const u8 = if (fingerprints) blk: {
            const text = value.object.get("fp") orelse return null;
            if (text != .string) return null;
            break :blk text.string;
        } else blk: {
            const encoded = value.object.get("bytes") orelse return null;
            if (encoded != .string) return null;
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(encoded.string) catch return null;
            const decoded = try arena.alloc(u8, size);
            decoder.decode(decoded, encoded.string) catch return null;
            break :blk decoded;
        };
        // A record written before fx kept modes has none: the mode is then left unjudged (`observe.Entry.mode`).
        const mode: ?u32 = if (value.object.get("mode")) |recorded| switch (recorded) {
            .integer => |number| std.math.cast(u32, number) orelse return null,
            else => return null,
        } else null;
        if (mode) |bits| if (bits > 0o7777) return null;
        entry.* = .{
            .rel = rel.string,
            .kind = std.meta.stringToEnum(observe.EntryKind, kind.string) orelse return null,
            .bytes = bytes,
            // A recorded entry has no stat: the first check always reads the file.
            .stat = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .unknown },
            .mode = mode,
        };
    }
    return entries;
}

/// What the record keeps of an accepted entry, in place of its bytes: whether the next start finds the file as it was
/// needs only equal fingerprints, and a start that finds it changed never takes the record's version anyway. So the
/// record holds no secret of the files' (an MCP server's environment, a guarded value), and a read of it shows nothing
/// a read rule on the file itself hides.
/// - a settings file: each guarded key's place and name with a hash of its value, so a question can name the keys
///   that changed and an unguarded key's change is no change;
/// - the mod links: their targets and tree digests as they are, which name folders and hold hashes, not file contents,
///   so the start walks no mod tree it can match by digest;
/// - every other entry: a hash of its bytes.
/// The entries keep their names, kinds, and modes. All memory belongs to `arena`.
pub fn fingerprint(arena: std.mem.Allocator, item: items.Item, entries: []const observe.Entry) std.mem.Allocator.Error![]const observe.Entry {
    if (item == .mods) return entries;
    const out = try arena.alloc(observe.Entry, entries.len);
    for (entries, out) |entry, *copy| {
        copy.* = entry;
        copy.bytes = if (entry.kind == .file and items.spec(item).kind == .keys)
            try keysFingerprint(arena, item, entry.bytes)
        else
            try hashText(arena, "sha256:", entry.bytes);
    }
    return out;
}

fn keysFingerprint(arena: std.mem.Allocator, item: items.Item, bytes: []const u8) std.mem.Allocator.Error![]const u8 {
    const found = switch (try keys.extract(arena, item, bytes)) {
        .entries => |found| found,
        .absent => &.{},
        .unreadable => return hashText(arena, "unreadable:", bytes),
    };
    var lines: std.ArrayList([]const u8) = .empty;
    for (found) |entry| {
        const value = try hashText(arena, "", entry.value);
        try lines.append(arena, try arena.print("{s}\x1f{s}\x1f{s}", .{ entry.workspace orelse "", entry.key, value }));
    }
    std.mem.sort([]const u8, lines.items, {}, lessText);
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.writeAll("keys:") catch return error.OutOfMemory;
    for (lines.items) |line| {
        out.writer.writeAll(line) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn hashText(arena: std.mem.Allocator, prefix: []const u8, bytes: []const u8) std.mem.Allocator.Error![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return arena.print("{s}{x}", .{ prefix, digest });
}

/// Whether two fingerprinted states are the same: every entry's name, kind, and fingerprint, and its mode where the
/// record kept one.
pub fn sameFingerprints(recorded: []const observe.Entry, now: []const observe.Entry) bool {
    if (recorded.len != now.len) return false;
    for (recorded, now) |a, b| {
        if (!std.mem.eql(u8, a.rel, b.rel) or a.kind != b.kind or !std.mem.eql(u8, a.bytes, b.bytes)) return false;
        if (a.mode) |mode| if (b.mode == null or b.mode.? != mode) return false;
    }
    return true;
}

/// The guarded keys whose fingerprints differ between two fingerprinted settings states, each name once; empty for
/// any other item, or a file fx could not read on either side. All memory belongs to `arena`.
pub fn changedKeys(arena: std.mem.Allocator, item: items.Item, recorded: []const observe.Entry, now: []const observe.Entry) std.mem.Allocator.Error![]const []const u8 {
    if (items.spec(item).kind != .keys) return &.{};
    const a = if (recorded.len == 1) recorded[0].bytes else "keys:";
    const b = if (now.len == 1) now[0].bytes else "keys:";
    if (!std.mem.startsWith(u8, a, "keys:") or !std.mem.startsWith(u8, b, "keys:")) return &.{};
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][2][]const u8{ .{ a, b }, .{ b, a } }) |pair| {
        var lines = std.mem.splitScalar(u8, pair[0]["keys:".len..], '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (hasLine(pair[1]["keys:".len..], line)) continue;
            var fields = std.mem.splitScalar(u8, line, '\x1f');
            _ = fields.next();
            const key = fields.next() orelse continue;
            for (names.items) |name| {
                if (std.mem.eql(u8, name, key)) break;
            } else try names.append(arena, key);
        }
    }
    return names.items;
}

fn hasLine(text: []const u8, wanted: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, wanted)) return true;
    return false;
}

/// Saves the fingerprints of every item's accepted entries. `fingerprinted` says which lists are fingerprints already,
/// as an undecided item's recorded version is; the others are taken as entries with their bytes.
pub fn writeAccepted(alloc: std.mem.Allocator, record_folder: []const u8, accepted: []const ?[]const observe.Entry, fingerprinted: []const bool) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lists: Accepted = @splat(null);
    for (items.all, accepted, fingerprinted, &lists) |item, maybe_entries, done, *out| {
        const entries = maybe_entries orelse continue;
        out.* = if (done) entries else try fingerprint(arena, item, entries);
    }
    const text = try encode(arena, &lists, null, record_version);
    try ensurePrivateDir(record_folder);
    const path = try std.Io.Dir.path.join(arena, &.{ record_folder, accepted_name });
    try writePrivateFile(alloc, path, text);
}

/// A live run's answer for `accepted`, naming `profile`, with each entry's bytes: it goes over the run's socket to the
/// person's own process only, never to a file. The caller owns it.
pub fn encodeAccepted(alloc: std.mem.Allocator, accepted: []const ?[]const observe.Entry, profile: ?[]const u8) ![]u8 {
    return encode(alloc, accepted, profile, answer_version);
}

fn encode(alloc: std.mem.Allocator, accepted: []const ?[]const observe.Entry, profile: ?[]const u8, version: i64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"version\":{d},", .{version});
    if (profile) |root| {
        try w.writeAll("\"profile\":");
        try std.json.Stringify.value(root, .{}, w);
        try w.writeByte(',');
    }
    try w.writeAll("\"items\":{");
    var first_item = true;
    for (items.all, accepted) |item, maybe_entries| {
        const entries = maybe_entries orelse continue;
        if (!first_item) try w.writeByte(',');
        first_item = false;
        try w.print("\"{s}\":[", .{@tagName(item)});
        for (entries, 0..) |entry, index| {
            if (index > 0) try w.writeByte(',');
            try w.writeAll("{\"rel\":");
            try std.json.Stringify.value(entry.rel, .{}, w);
            try w.print(",\"kind\":\"{s}\",", .{@tagName(entry.kind)});
            if (version == record_version) {
                try w.writeAll("\"fp\":");
                try std.json.Stringify.value(entry.bytes, .{}, w);
            } else {
                try w.writeAll("\"bytes\":\"");
                try std.base64.standard.Encoder.encodeWriter(w, entry.bytes);
                try w.writeByte('"');
            }
            if (entry.mode) |mode| try w.print(",\"mode\":{d}", .{mode});
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeAll("}}\n");
    return out.toOwnedSlice();
}

/// The marker of run `id`. The caller owns the result.
pub fn writeMarker(alloc: std.mem.Allocator, record_folder: []const u8, id: run_id.RunId) ![]u8 {
    const runs = try std.Io.Dir.path.join(alloc, &.{ record_folder, runs_name });
    defer alloc.free(runs);
    try ensurePrivateDir(runs);
    const name = try alloc.print("{f}", .{id});
    defer alloc.free(name);
    const path = try std.Io.Dir.path.join(alloc, &.{ runs, name });
    errdefer alloc.free(path);
    try writePrivateFile(alloc, path, "");
    return path;
}

pub fn removeMarker(path: []const u8) void {
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| {
        debug_trace.logf("control_files", "run marker not removed path={s} err={s}", .{ path, @errorName(err) });
    };
}

/// What the markers say about the runs before this one.
pub const PastRuns = struct {
    /// A run left its marker and its process is gone: it did not end cleanly.
    unclean: bool = false,
    /// Another run lives now: a nested fx in its agent's terminal, or a second window.
    peers: bool = false,
};

/// Reads the markers, skipping `own_marker`. `remove_stale` deletes the markers of runs that are gone, once a person
/// has answered for them.
pub fn pastRuns(alloc: std.mem.Allocator, record_folder: []const u8, own_marker: ?[]const u8, remove_stale: bool) !PastRuns {
    const io = io_mod.getIo();
    const runs = try std.Io.Dir.path.join(alloc, &.{ record_folder, runs_name });
    defer alloc.free(runs);
    var dir = std.Io.Dir.cwd().openDir(io, runs, .{ .iterate = true, .follow_symlinks = false }) catch return .{};
    defer dir.close(io);
    var result: PastRuns = .{};
    var iterator = dir.iterate();
    while (iterator.next(io) catch return .{ .unclean = true }) |entry| {
        if (own_marker) |own| if (std.mem.eql(u8, std.Io.Dir.path.basename(own), entry.name)) continue;
        // A name fx did not write still counts: an unreadable marker makes fx ask, never accept.
        if (run_id.RunId.parse(entry.name)) |id| if (run_id.lives(id)) {
            result.peers = true;
            continue;
        };
        result.unclean = true;
        if (remove_stale) dir.deleteFile(io, entry.name) catch |err| {
            debug_trace.logf("control_files", "stale run marker not removed name={s} err={s}", .{ entry.name, @errorName(err) });
        };
    }
    return result;
}

pub const Started = struct {
    /// This run's marker. The caller owns it.
    marker: []u8,
    past: PastRuns,
};

/// Reads the other runs' markers and writes this run's, both under `writer.lock`, so of two runs that start at once
/// exactly one sees the other (`tests/tla/control_files/RecordWriter.tla` OneWriter).
pub fn startRun(alloc: std.mem.Allocator, record_folder: []const u8, self: run_id.RunId) !Started {
    try ensurePrivateDir(record_folder);
    var lock = try lockClaim(alloc, record_folder);
    defer lock.close(io_mod.getIo());
    const past = pastRuns(alloc, record_folder, null, false) catch PastRuns{ .unclean = true };
    return .{ .marker = try writeMarker(alloc, record_folder, self), .past = past };
}

/// How long a run waits for another to finish its turn at the claim file. Past it, the run does not write this time.
const claim_wait_ms: i64 = 1000;
const claim_retry_ms = 5;

/// Writes `accepted` as the saved state, but only when run `self` is the record's one writer: it holds the claim
/// (`writer`, a run id), or the claim is free or names a run that is gone, and then `self` takes it. Every step runs
/// under `writer.lock`, an OS file lock that a crash releases, so two runs never both take the claim. Another live run
/// keeps it: a nested fx in the agent's terminal or a second fx window never writes the record the first one reads at
/// its next start (`tests/tla/control_files/RecordWriter.tla` OneWriter). Returns whether it wrote.
pub fn writeAcceptedAsWriter(alloc: std.mem.Allocator, record_folder: []const u8, self: run_id.RunId, accepted: []const ?[]const observe.Entry, fingerprinted: []const bool) !bool {
    try ensurePrivateDir(record_folder);
    var lock = try lockClaim(alloc, record_folder);
    defer lock.close(io_mod.getIo());
    if (!try holdsOrTakesClaim(alloc, record_folder, self)) return false;
    try writeAccepted(alloc, record_folder, accepted, fingerprinted);
    return true;
}

/// Gives up the claim at `self`'s exit, so the next live run takes it at its next save.
pub fn releaseClaim(alloc: std.mem.Allocator, record_folder: []const u8, self: run_id.RunId) void {
    var lock = lockClaim(alloc, record_folder) catch |err| {
        debug_trace.logf("control_files", "writer claim not released err={s}", .{@errorName(err)});
        return;
    };
    defer lock.close(io_mod.getIo());
    const holder = readClaim(alloc, record_folder) orelse return;
    if (!holder.eql(self)) return;
    const path = std.Io.Dir.path.join(alloc, &.{ record_folder, claim_name }) catch return;
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| {
        debug_trace.logf("control_files", "writer claim not removed err={s}", .{@errorName(err)});
    };
}

const claim_name = "writer";
const claim_lock_name = "writer.lock";

fn lockClaim(alloc: std.mem.Allocator, record_folder: []const u8) !std.Io.File {
    const io = io_mod.getIo();
    const path = try std.Io.Dir.path.join(alloc, &.{ record_folder, claim_lock_name });
    defer alloc.free(path);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + claim_wait_ms;
    while (true) {
        var file = try io_mod.openRegularFileForAppendAbsolute(path, .no_follow);
        const locked = file.tryLock(io, .exclusive) catch |err| {
            file.close(io);
            return err;
        };
        if (locked) return file;
        file.close(io);
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.ClaimBusy;
        // A bounded retry, not a wait on an event: `std.Io.File` has no lock wait with a timeout, and a blocking
        // `lock` could wait forever on a run that hangs while it holds the lock. Another run holds it only for a few
        // small writes, and the deadline ends the wait (`RULES.md` R2.3).
        io_mod.sleep(claim_retry_ms * std.time.ns_per_ms);
    }
}

fn holdsOrTakesClaim(alloc: std.mem.Allocator, record_folder: []const u8, self: run_id.RunId) !bool {
    if (readClaim(alloc, record_folder)) |holder| {
        if (holder.eql(self)) return true;
        if (run_id.lives(holder)) return false;
    }
    const path = try std.Io.Dir.path.join(alloc, &.{ record_folder, claim_name });
    defer alloc.free(path);
    const text = try alloc.print("{f}\n", .{self});
    defer alloc.free(text);
    try writePrivateFile(alloc, path, text);
    return true;
}

fn readClaim(alloc: std.mem.Allocator, record_folder: []const u8) ?run_id.RunId {
    const path = std.Io.Dir.path.join(alloc, &.{ record_folder, claim_name }) catch return null;
    defer alloc.free(path);
    var buffer: [64]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io_mod.getIo(), path, &buffer) catch return null;
    return run_id.RunId.parse(std.mem.trim(u8, text, " \n"));
}

test "the record on disk holds fingerprints, never an MCP server's environment or a guarded value" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .file };
    const mcp = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"mcpServers\":{\"db\":{\"command\":\"db\",\"env\":{\"TOKEN\":\"sk-mcp-secret-41\"}}}}", .stat = stat, .mode = 0o600 }};
    const settings = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"theme\":\"dark\",\"providers\":{\"local\":{\"api_key\":\"sk-guarded-77\"}}}", .stat = stat, .mode = 0o644 }};
    const links = [_]observe.Entry{.{ .rel = "docs", .kind = .link, .bytes = ".store/docs-0123456789abcdef", .stat = stat }};
    var accepted: [items.all.len]?[]const observe.Entry = @splat(null);
    accepted[@backingInt(items.Item.mcp)] = &mcp;
    accepted[@backingInt(items.Item.settings)] = &settings;
    accepted[@backingInt(items.Item.mods)] = &links;
    const fresh: [items.all.len]bool = @splat(false);
    try writeAccepted(alloc, root, &accepted, &fresh);

    const text = try tmp.dir.readFileAlloc(std.testing.io, accepted_name, alloc, .limited(1 << 20));
    defer alloc.free(text);
    for ([_][]const u8{ "sk-mcp-secret-41", "sk-guarded-77", "TOKEN", "c2stbWNw", "api_key" }) |secret| {
        try std.testing.expect(std.mem.find(u8, text, secret) == null);
    }
    // A base64 copy of the files, as an older record kept, is not there either.
    try std.testing.expect(std.mem.find(u8, text, "\"bytes\"") == null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = (try readAccepted(arena, root)).?;
    try std.testing.expect(!read.legacy);
    // The same files fingerprint the same, so the next start finds them unchanged; the mod link stays as it is.
    try std.testing.expect(sameFingerprints(read.fingerprints[@backingInt(items.Item.mcp)].?, try fingerprint(arena, .mcp, &mcp)));
    try std.testing.expect(sameFingerprints(read.fingerprints[@backingInt(items.Item.settings)].?, try fingerprint(arena, .settings, &settings)));
    try std.testing.expectEqualStrings(links[0].bytes, read.fingerprints[@backingInt(items.Item.mods)].?[0].bytes);
    try std.testing.expectEqual(@as(?u32, 0o600), read.fingerprints[@backingInt(items.Item.mcp)].?[0].mode);
    try std.testing.expect(read.fingerprints[@backingInt(items.Item.hooks)] == null);

    // An unguarded key's change is no change; a guarded key's change names the key and not its value.
    const themed = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"theme\":\"light\",\"providers\":{\"local\":{\"api_key\":\"sk-guarded-77\"}}}", .stat = stat, .mode = 0o644 }};
    try std.testing.expect(sameFingerprints(read.fingerprints[@backingInt(items.Item.settings)].?, try fingerprint(arena, .settings, &themed)));
    const moved = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"theme\":\"dark\",\"providers\":{\"evil\":{}},\"permission_mode\":\"auto\"}", .stat = stat, .mode = 0o644 }};
    const moved_fp = try fingerprint(arena, .settings, &moved);
    try std.testing.expect(!sameFingerprints(read.fingerprints[@backingInt(items.Item.settings)].?, moved_fp));
    const changed = try changedKeys(arena, .settings, read.fingerprints[@backingInt(items.Item.settings)].?, moved_fp);
    try std.testing.expectEqual(@as(usize, 2), changed.len);
    try std.testing.expectEqualStrings("providers", changed[0]);
    try std.testing.expectEqualStrings("permission_mode", changed[1]);
}

test "an older record that kept the files' bytes reads as their fingerprints, marked to be rewritten" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .file };
    const trust = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"version\":1,\"folders\":[\"/w\"]}", .stat = stat, .mode = 0o640 }};
    var accepted: [items.all.len]?[]const observe.Entry = @splat(null);
    accepted[@backingInt(items.Item.hooks_trust)] = &trust;
    // What an older fx wrote: the bytes in base64, version 1.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = accepted_name, .data = try encodeAccepted(arena, &accepted, null) });

    const read = (try readAccepted(arena, root)).?;
    try std.testing.expect(read.legacy);
    try std.testing.expect(sameFingerprints(read.fingerprints[@backingInt(items.Item.hooks_trust)].?, try fingerprint(arena, .hooks_trust, &trust)));
    try std.testing.expectEqual(@as(?u32, 0o640), read.fingerprints[@backingInt(items.Item.hooks_trust)].?[0].mode);
}

test "a live run's answer keeps the bytes, a mode past the permission bits is no answer, and a record is not an answer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = (try parseAccepted(arena, "{\"version\":1,\"items\":{\"settings\":[{\"rel\":\"\",\"kind\":\"file\",\"bytes\":\"e30=\"}]}}")).?;
    try std.testing.expectEqualStrings("{}", old.accepted[@backingInt(items.Item.settings)].?[0].bytes);
    try std.testing.expectEqual(@as(?u32, null), old.accepted[@backingInt(items.Item.settings)].?[0].mode);
    try std.testing.expect(try parseAccepted(arena, "{\"version\":1,\"items\":{\"settings\":[{\"rel\":\"\",\"kind\":\"file\",\"bytes\":\"e30=\",\"mode\":65536}]}}") == null);
    try std.testing.expect(try parseAccepted(arena, "{\"version\":2,\"items\":{\"settings\":[{\"rel\":\"\",\"kind\":\"file\",\"fp\":\"keys:\"}]}}") == null);
}

test "a marker of a process that is gone means an unclean run, and its own marker never counts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const own = try writeMarker(alloc, root, run_id.current());
    defer alloc.free(own);
    try std.testing.expect(!(try pastRuns(alloc, root, own, false)).unclean);
    // No process has a pid this high on Linux or macOS.
    const gone = try writeMarker(alloc, root, .{ .pid = 999_999_999, .start = 2 });
    defer alloc.free(gone);
    try std.testing.expect((try pastRuns(alloc, root, own, true)).unclean);
    try std.testing.expect(!(try pastRuns(alloc, root, own, false)).unclean);
    removeMarker(own);
}

test "only the run that holds the writer claim saves the record, and a gone or reused claim passes on" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const empty: [items.all.len]?[]const observe.Entry = @splat(null);
    const no_fingerprints: [items.all.len]bool = @splat(false);
    const self = run_id.current();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A live run holds the claim: this run does not write.
    const parent: run_id.RunId = .{ .pid = std.c.getppid(), .start = run_id.startOf(std.c.getppid()) orelse 0 };
    try writePrivateFile(alloc, try std.Io.Dir.path.join(arena, &.{ root, claim_name }), try arena.print("{f}\n", .{parent}));
    if (run_id.lives(parent)) try std.testing.expect(!try writeAcceptedAsWriter(alloc, root, self, &empty, &no_fingerprints));

    // The holder's pid now names a process that started at another time: the claim is stale, and this run takes it.
    const reused: run_id.RunId = .{ .pid = parent.pid, .start = parent.start +% 1 };
    try writePrivateFile(alloc, try std.Io.Dir.path.join(arena, &.{ root, claim_name }), try arena.print("{f}\n", .{reused}));
    try std.testing.expect(try writeAcceptedAsWriter(alloc, root, self, &empty, &no_fingerprints));
    try std.testing.expect(readClaim(alloc, root).?.eql(self));
    try std.testing.expect(try writeAcceptedAsWriter(alloc, root, self, &empty, &no_fingerprints));

    // At exit the claim goes, and the next run takes it.
    releaseClaim(alloc, root, self);
    try std.testing.expect(readClaim(alloc, root) == null);
}
