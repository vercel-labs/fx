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

pub const folder_name = "control-files";
const accepted_name = "accepted.json";
const runs_name = "runs";
const record_version = 1;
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

/// The accepted entries of each item, read from the record, or null for an item it does not hold. All memory
/// belongs to `arena`.
pub const Accepted = [items.all.len]?[]const observe.Entry;

/// Reads `accepted.json`, or null when there is none or fx cannot read it.
pub fn readAccepted(arena: std.mem.Allocator, record_folder: []const u8) std.mem.Allocator.Error!?Accepted {
    const path = try std.Io.Dir.path.join(arena, &.{ record_folder, accepted_name });
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch return null;
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(arena, &file, max_record_bytes) catch return null;
    const parsed = (try parseAccepted(arena, bytes)) orelse return null;
    return parsed.accepted;
}

/// A record's text read back: the entries, and the profile a live run's answer names (`live_answer.zig`).
pub const Parsed = struct {
    accepted: Accepted,
    profile: ?[]const u8 = null,
};

/// Reads a record's text, or null when it is not one. All memory belongs to `arena`.
pub fn parseAccepted(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!?Parsed {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const version = parsed.object.get("version") orelse return null;
    if (version != .integer or version.integer != record_version) return null;
    const by_item = parsed.object.get("items") orelse return null;
    if (by_item != .object) return null;
    var accepted: Accepted = @splat(null);
    for (items.all, 0..) |item, index| {
        const list = by_item.object.get(@tagName(item)) orelse continue;
        accepted[index] = (try readEntries(arena, list)) orelse return null;
    }
    const profile: ?[]const u8 = if (parsed.object.get("profile")) |value| switch (value) {
        .string => |text| text,
        else => return null,
    } else null;
    return .{ .accepted = accepted, .profile = profile };
}

fn readEntries(arena: std.mem.Allocator, list: std.json.Value) std.mem.Allocator.Error!?[]const observe.Entry {
    if (list != .array) return null;
    const entries = try arena.alloc(observe.Entry, list.array.items.len);
    for (list.array.items, entries) |value, *entry| {
        if (value != .object) return null;
        const rel = value.object.get("rel") orelse return null;
        const kind = value.object.get("kind") orelse return null;
        const encoded = value.object.get("bytes") orelse return null;
        if (rel != .string or kind != .string or encoded != .string) return null;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(encoded.string) catch return null;
        const bytes = try arena.alloc(u8, size);
        decoder.decode(bytes, encoded.string) catch return null;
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

/// Saves the accepted entries of every item.
pub fn writeAccepted(alloc: std.mem.Allocator, record_folder: []const u8, accepted: []const ?[]const observe.Entry) !void {
    const text = try encodeAccepted(alloc, accepted, null);
    defer alloc.free(text);
    try ensurePrivateDir(record_folder);
    const path = try std.Io.Dir.path.join(alloc, &.{ record_folder, accepted_name });
    defer alloc.free(path);
    try writePrivateFile(alloc, path, text);
}

/// The record's text for `accepted`, naming `profile` when it is set, as a live run's answer does. The caller owns it.
pub fn encodeAccepted(alloc: std.mem.Allocator, accepted: []const ?[]const observe.Entry, profile: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"version\":{d},", .{record_version});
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
            try w.print(",\"kind\":\"{s}\",\"bytes\":\"", .{@tagName(entry.kind)});
            try std.base64.standard.Encoder.encodeWriter(w, entry.bytes);
            try w.writeByte('"');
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
pub fn writeAcceptedAsWriter(alloc: std.mem.Allocator, record_folder: []const u8, self: run_id.RunId, accepted: []const ?[]const observe.Entry) !bool {
    try ensurePrivateDir(record_folder);
    var lock = try lockClaim(alloc, record_folder);
    defer lock.close(io_mod.getIo());
    if (!try holdsOrTakesClaim(alloc, record_folder, self)) return false;
    try writeAccepted(alloc, record_folder, accepted);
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

test "accepted entries survive a write and a read, bytes and all" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .file };
    const trust = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"version\":1}\n\xff", .stat = stat, .mode = 0o640 }};
    const links = [_]observe.Entry{.{ .rel = "docs", .kind = .link, .bytes = ".store/docs-0123456789abcdef", .stat = stat }};
    var accepted: [items.all.len]?[]const observe.Entry = @splat(null);
    accepted[@backingInt(items.Item.hooks_trust)] = &trust;
    accepted[@backingInt(items.Item.mods)] = &links;
    try writeAccepted(alloc, root, &accepted);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const read = (try readAccepted(arena_state.allocator(), root)).?;
    try std.testing.expectEqualStrings(trust[0].bytes, read[@backingInt(items.Item.hooks_trust)].?[0].bytes);
    try std.testing.expectEqual(@as(?u32, 0o640), read[@backingInt(items.Item.hooks_trust)].?[0].mode);
    try std.testing.expectEqual(observe.EntryKind.link, read[@backingInt(items.Item.mods)].?[0].kind);
    try std.testing.expectEqual(@as(?u32, null), read[@backingInt(items.Item.mods)].?[0].mode);
    try std.testing.expect(read[@backingInt(items.Item.settings)] == null);
}

test "a record from before fx kept modes reads with no mode, and a mode past the permission bits is no record" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = (try parseAccepted(arena, "{\"version\":" ++ std.fmt.comptimePrint("{d}", .{record_version}) ++ ",\"items\":{\"settings\":[{\"rel\":\"\",\"kind\":\"file\",\"bytes\":\"e30=\"}]}}")).?;
    try std.testing.expectEqual(@as(?u32, null), old.accepted[@backingInt(items.Item.settings)].?[0].mode);
    try std.testing.expect(try parseAccepted(arena, "{\"version\":" ++ std.fmt.comptimePrint("{d}", .{record_version}) ++ ",\"items\":{\"settings\":[{\"rel\":\"\",\"kind\":\"file\",\"bytes\":\"e30=\",\"mode\":65536}]}}") == null);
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
    const self = run_id.current();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A live run holds the claim: this run does not write.
    const parent: run_id.RunId = .{ .pid = std.c.getppid(), .start = run_id.startOf(std.c.getppid()) orelse 0 };
    try writePrivateFile(alloc, try std.Io.Dir.path.join(arena, &.{ root, claim_name }), try arena.print("{f}\n", .{parent}));
    if (run_id.lives(parent)) try std.testing.expect(!try writeAcceptedAsWriter(alloc, root, self, &empty));

    // The holder's pid now names a process that started at another time: the claim is stale, and this run takes it.
    const reused: run_id.RunId = .{ .pid = parent.pid, .start = parent.start +% 1 };
    try writePrivateFile(alloc, try std.Io.Dir.path.join(arena, &.{ root, claim_name }), try arena.print("{f}\n", .{reused}));
    try std.testing.expect(try writeAcceptedAsWriter(alloc, root, self, &empty));
    try std.testing.expect(readClaim(alloc, root).?.eql(self));
    try std.testing.expect(try writeAcceptedAsWriter(alloc, root, self, &empty));

    // At exit the claim goes, and the next run takes it.
    releaseClaim(alloc, root, self);
    try std.testing.expect(readClaim(alloc, root) == null);
}
