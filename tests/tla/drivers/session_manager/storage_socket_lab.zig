//! The storage socket driver's lab. It runs the real session manager over
//! fx's file system host, or over that host with one of the planted defects
//! of `tests/tla/session_manager/StorageSocket.tla`, and checks the model's
//! five rules on the real files while the session manager works:
//!
//! - AckedSurvive: after a machine crash, each open log still holds every
//!   byte it held when a sync of it returned;
//! - RenameWhole: a file's new name shows the old file or the new one whole,
//!   checked when a rename returns and, for a rename that copies, halfway;
//! - LockHeldAcrossWrite: while a session's log is written or synced, no
//!   other open of its lock file can take the lock;
//! - OpenIsClean: after a writable open of a log with a torn tail, the log
//!   ends with a whole line, and every write to a log goes at its end, so
//!   the file ends where its writer writes;
//! - NoLossWithoutCrash: at a process crash, each open file still holds every
//!   write to it that returned.
//!
//! Usage: storage-socket-lab <none|sync_acks_early|rename_not_atomic|
//! unlock_before_sync|cut_is_noop|write_buffered> <empty folder> [runs]
//!
//! It prints one JSON line: the host, each rule's checks and whether one
//! failed. `tests/tla/drivers/session_manager/storage-socket.test.ts` runs it
//! for each host. Linux only: the lock check opens `/proc/self/fd/<n>` to get
//! a second open of a lock file.

const std = @import("std");
const builtin = @import("builtin");
const sm = @import("session_manager");
const disk = @import("session_storage");

const Io = std.Io;
const Storage = sm.Storage;
const socket = sm.storage_socket;
const Fd = std.posix.fd_t;

const Bug = enum { none, sync_acks_early, rename_not_atomic, unlock_before_sync, cut_is_noop, write_buffered };
const Rule = enum { AckedSurvive, RenameWhole, LockHeldAcrossWrite, OpenIsClean, NoLossWithoutCrash };
const Kind = enum { log, session_lock, other };

const Write = struct { offset: u64, bytes: []u8 };

const runs_default: u64 = 8;
const piece: sm.Event = .{ .item = .{ .type = "assistant", .data = "{\"text\":\"hi\"}" } };
/// Small enough that the second session's index line replaces the index
/// with a rename (catalog.zig `writeFresh`).
const index_compact_bytes: u64 = 64;

/// The lab's state. The lab is single-threaded, and the socket's operations
/// reach it through this one value.
const Lab = struct {
    gpa: std.mem.Allocator,
    io: Io,
    bug: Bug,
    fault: *disk.Fault,
    kinds: std.AutoHashMapUnmanaged(Fd, Kind) = .empty,
    held: std.AutoHashMapUnmanaged(Fd, void) = .empty,
    /// Writes that returned, per open file, since it was opened.
    written: std.AutoHashMapUnmanaged(Fd, std.ArrayList(Write)) = .empty,
    /// Each open log's bytes when its last sync returned.
    synced: std.AutoHashMapUnmanaged(Fd, []u8) = .empty,
    /// write_buffered: writes kept in the process, per open file.
    buffered: std.AutoHashMapUnmanaged(Fd, std.ArrayList(Write)) = .empty,
    failed: std.EnumSet(Rule) = .empty,
    checks: std.EnumArray(Rule, u64) = .initFill(0),

    fn note(lab_: *Lab, rule: Rule, holds: bool) void {
        lab_.checks.getPtr(rule).* += 1;
        if (!holds) lab_.failed.insert(rule);
    }

    fn forget(lab_: *Lab, fd: Fd) void {
        _ = lab_.kinds.remove(fd);
        _ = lab_.held.remove(fd);
        if (lab_.written.fetchRemove(fd)) |entry| freeWrites(lab_.gpa, entry.value);
        if (lab_.synced.fetchRemove(fd)) |entry| lab_.gpa.free(entry.value);
        if (lab_.buffered.fetchRemove(fd)) |entry| freeWrites(lab_.gpa, entry.value);
    }

    fn resetRun(lab_: *Lab) void {
        var fds: std.ArrayList(Fd) = .empty;
        defer fds.deinit(lab_.gpa);
        var it = lab_.kinds.keyIterator();
        while (it.next()) |fd| fds.append(lab_.gpa, fd.*) catch {};
        for (fds.items) |fd| lab_.forget(fd);
    }
};

var lab: Lab = undefined;

fn freeWrites(gpa: std.mem.Allocator, list: std.ArrayList(Write)) void {
    var owned = list;
    for (owned.items) |item| gpa.free(item.bytes);
    owned.deinit(gpa);
}

fn kindOf(name: []const u8) Kind {
    if (std.mem.eql(u8, name, "log.jsonl")) return .log;
    if (std.mem.eql(u8, name, "lock")) return .session_lock;
    return .other;
}

fn fdOf(file: socket.File) Fd {
    return file.handle.handle;
}

fn kindOfFile(file: socket.File) Kind {
    return lab.kinds.get(fdOf(file)) orelse .other;
}

/// Every byte of an open file, read through its own descriptor.
fn contents(file: Io.File) ![]u8 {
    const len: usize = @intCast(try file.length(lab.io));
    const bytes = try lab.gpa.alloc(u8, len);
    errdefer lab.gpa.free(bytes);
    const got = try file.readPositional(lab.io, &.{bytes}, 0);
    if (got != len) return error.ShortRead;
    return bytes;
}

// ---------------------------------------------------------------------------
// The checks

/// LockHeldAcrossWrite: no second open of a held session lock can take it.
fn checkLocksHeld() void {
    var it = lab.held.keyIterator();
    while (it.next()) |fd| {
        if ((lab.kinds.get(fd.*) orelse .other) != .session_lock) continue;
        var path_buffer: [64]u8 = undefined;
        const path = std.mem.print(&path_buffer, "/proc/self/fd/{d}", .{fd.*}) catch continue;
        const second = Io.Dir.cwd().openFile(lab.io, path, .{ .mode = .read_only }) catch continue;
        defer second.close(lab.io);
        const taken = second.tryLock(lab.io, .exclusive) catch false;
        if (taken) second.unlock(lab.io);
        lab.note(.LockHeldAcrossWrite, !taken);
    }
}

/// NoLossWithoutCrash: every write that returned is in its open file.
fn checkNoLoss() void {
    var it = lab.written.iterator();
    while (it.next()) |entry| {
        const file: Io.File = .{ .handle = entry.key_ptr.*, .flags = .{ .nonblocking = false } };
        for (entry.value_ptr.items) |item| {
            const got = lab.gpa.alloc(u8, item.bytes.len) catch continue;
            defer lab.gpa.free(got);
            const n = file.readPositional(lab.io, &.{got}, item.offset) catch 0;
            lab.note(.NoLossWithoutCrash, n == item.bytes.len and std.mem.eql(u8, got, item.bytes));
        }
    }
}

/// AckedSurvive: each open log still starts with what it held at its last
/// sync.
fn checkAckedSurvive() void {
    var it = lab.synced.iterator();
    while (it.next()) |entry| {
        const file: Io.File = .{ .handle = entry.key_ptr.*, .flags = .{ .nonblocking = false } };
        const now = contents(file) catch {
            lab.note(.AckedSurvive, false);
            continue;
        };
        defer lab.gpa.free(now);
        lab.note(.AckedSurvive, std.mem.startsWith(u8, now, entry.value_ptr.*));
    }
}

/// OpenIsClean: the log at `path` ends with a whole line.
fn checkOpenIsClean(path: []const u8) void {
    const bytes = Io.Dir.cwd().readFileAlloc(lab.io, path, lab.gpa, .limited(1 << 20)) catch {
        lab.note(.OpenIsClean, false);
        return;
    };
    defer lab.gpa.free(bytes);
    lab.note(.OpenIsClean, bytes.len == 0 or bytes[bytes.len - 1] == '\n');
}

/// OpenIsClean: a write to a log goes at the end of what the file holds,
/// counting the writes write_buffered keeps.
fn checkWritesAtEnd(file: socket.File, offset: u64) void {
    var end = file.handle.length(lab.io) catch return;
    if (lab.buffered.get(fdOf(file))) |kept| {
        for (kept.items) |item| end = @max(end, item.offset + item.bytes.len);
    }
    lab.note(.OpenIsClean, offset == end);
}

/// RenameWhole: `name` in `dir` reads as `old` (null: missing) or `new`.
fn checkRenamed(dir: socket.Dir, name: []const u8, old: ?[]const u8, new: []const u8) void {
    const now = dir.handle.readFileAlloc(lab.io, name, lab.gpa, .limited(16 << 20)) catch |err| {
        lab.note(.RenameWhole, err == error.FileNotFound and old == null);
        return;
    };
    defer lab.gpa.free(now);
    const whole = std.mem.eql(u8, now, new) or (old != null and std.mem.eql(u8, now, old.?));
    lab.note(.RenameWhole, whole);
}

// ---------------------------------------------------------------------------
// The socket: the file system's operations, watched, with one planted defect

const lab_ops: Storage.Ops = blk: {
    var ops = disk.ops;
    ops.createFile = createFile;
    ops.createReadOnlyFile = createReadOnlyFile;
    ops.openFile = openFile;
    ops.closeFile = closeFile;
    ops.closeDerived = closeDerived;
    ops.writeAt = writeAt;
    ops.sync = sync;
    ops.setLength = setLength;
    ops.tryLock = tryLock;
    ops.lock = lock;
    ops.unlock = unlock;
    ops.rename = rename;
    break :blk ops;
};

fn track(file: socket.File, name: []const u8) void {
    lab.forget(fdOf(file));
    lab.kinds.put(lab.gpa, fdOf(file), kindOf(name)) catch {};
}

fn createFile(s: Storage, dir: socket.Dir, name: []const u8) socket.Error!socket.File {
    const file = try disk.ops.createFile(s, dir, name);
    track(file, name);
    return file;
}

fn createReadOnlyFile(s: Storage, dir: socket.Dir, name: []const u8) socket.Error!socket.File {
    const file = try disk.ops.createReadOnlyFile(s, dir, name);
    track(file, name);
    return file;
}

fn openFile(s: Storage, dir: socket.Dir, name: []const u8, access: socket.Access) socket.Error!socket.File {
    const file = try disk.ops.openFile(s, dir, name, access);
    track(file, name);
    return file;
}

/// write_buffered: the kept writes reach the file, unless the process died.
fn flush(s: Storage, file: socket.File) socket.Error!void {
    const entry = lab.buffered.fetchRemove(fdOf(file)) orelse return;
    defer freeWrites(lab.gpa, entry.value);
    if (lab.fault.dead) return;
    for (entry.value.items) |item| try disk.ops.writeAt(s, file, item.bytes, item.offset);
}

fn closeFile(s: Storage, file: socket.File) void {
    flush(s, file) catch {};
    lab.forget(fdOf(file));
    disk.ops.closeFile(s, file);
}

fn closeDerived(s: Storage, file: socket.File) void {
    flush(s, file) catch {};
    lab.forget(fdOf(file));
    disk.ops.closeDerived(s, file);
}

fn keep(map: *std.AutoHashMapUnmanaged(Fd, std.ArrayList(Write)), file: socket.File, bytes: []const u8, offset: u64) void {
    const copy = lab.gpa.dupe(u8, bytes) catch return;
    const slot = map.getOrPut(lab.gpa, fdOf(file)) catch {
        lab.gpa.free(copy);
        return;
    };
    if (!slot.found_existing) slot.value_ptr.* = .empty;
    slot.value_ptr.append(lab.gpa, .{ .offset = offset, .bytes = copy }) catch lab.gpa.free(copy);
}

fn writeAt(s: Storage, file: socket.File, bytes: []const u8, offset: u64) socket.Error!void {
    // A dead process writes nothing: its calls fail, and nothing is checked.
    if (lab.fault.dead) return disk.ops.writeAt(s, file, bytes, offset);
    if (kindOfFile(file) == .log) {
        checkLocksHeld();
        checkWritesAtEnd(file, offset);
    }
    if (lab.bug == .write_buffered) {
        keep(&lab.buffered, file, bytes, offset);
    } else {
        try disk.ops.writeAt(s, file, bytes, offset);
    }
    keep(&lab.written, file, bytes, offset);
}

fn sync(s: Storage, file: socket.File) socket.Error!void {
    if (lab.fault.dead) return disk.ops.sync(s, file);
    const is_log = kindOfFile(file) == .log;
    if (lab.bug == .unlock_before_sync and is_log) {
        var it = lab.held.keyIterator();
        while (it.next()) |fd| {
            if ((lab.kinds.get(fd.*) orelse .other) != .session_lock) continue;
            const held: Io.File = .{ .handle = fd.*, .flags = .{ .nonblocking = false } };
            held.unlock(lab.io);
        }
    }
    if (is_log) checkLocksHeld();
    try flush(s, file);
    if (lab.bug == .sync_acks_early and is_log) {
        // The bytes are written, and the sync returns without making them durable.
    } else {
        try disk.ops.sync(s, file);
    }
    if (!is_log) return;
    const now = contents(file.handle) catch return;
    const slot = lab.synced.getOrPut(lab.gpa, fdOf(file)) catch {
        lab.gpa.free(now);
        return;
    };
    if (slot.found_existing) lab.gpa.free(slot.value_ptr.*);
    slot.value_ptr.* = now;
}

fn setLength(s: Storage, file: socket.File, new_length: u64) socket.Error!void {
    // cut_is_noop: the cut reports success and leaves the file as it was.
    if (lab.bug == .cut_is_noop) return if (lab.fault.dead) error.Io else {};
    try disk.ops.setLength(s, file, new_length);
}

fn tryLock(s: Storage, file: socket.File) socket.Error!bool {
    const taken = try disk.ops.tryLock(s, file);
    if (taken) lab.held.put(lab.gpa, fdOf(file), {}) catch {};
    return taken;
}

fn lock(s: Storage, file: socket.File, wait: socket.LockWait) socket.Error!bool {
    const taken = try disk.ops.lock(s, file, wait);
    if (taken) lab.held.put(lab.gpa, fdOf(file), {}) catch {};
    return taken;
}

fn unlock(s: Storage, file: socket.File) void {
    _ = lab.held.remove(fdOf(file));
    disk.ops.unlock(s, file);
}

fn rename(s: Storage, old_dir: socket.Dir, old_name: []const u8, new_dir: socket.Dir, new_name: []const u8) socket.Error!void {
    const kind = (disk.ops.stat(s, old_dir, old_name) catch return disk.ops.rename(s, old_dir, old_name, new_dir, new_name)).kind;
    if (kind != .file) return disk.ops.rename(s, old_dir, old_name, new_dir, new_name);
    const new = old_dir.handle.readFileAlloc(lab.io, old_name, lab.gpa, .limited(16 << 20)) catch return error.Io;
    defer lab.gpa.free(new);
    const old: ?[]u8 = new_dir.handle.readFileAlloc(lab.io, new_name, lab.gpa, .limited(16 << 20)) catch null;
    defer if (old) |bytes| lab.gpa.free(bytes);
    if (lab.bug == .rename_not_atomic) {
        try alive();
        // A copy: the new name holds half of the file for a while.
        var target = new_dir.handle.createFile(lab.io, new_name, .{ .truncate = true, .permissions = .fromMode(socket.file_mode) }) catch return error.Io;
        defer target.close(lab.io);
        const half = new.len / 2;
        target.writePositionalAll(lab.io, new[0..half], 0) catch return error.Io;
        checkRenamed(new_dir, new_name, old, new);
        target.writePositionalAll(lab.io, new[half..], half) catch return error.Io;
        old_dir.handle.deleteFile(lab.io, old_name) catch return error.Io;
    } else {
        try disk.ops.rename(s, old_dir, old_name, new_dir, new_name);
    }
    checkRenamed(new_dir, new_name, old, new);
}

fn alive() socket.Error!void {
    if (lab.fault.dead) return error.Io;
}

// ---------------------------------------------------------------------------
// The work: two sessions, a process crash, an open after a torn tail, and a
// machine crash

fn logPath(root: []const u8, id: []const u8, buffer: []u8) ![]const u8 {
    return std.mem.print(buffer, "{s}/{s}/log.jsonl", .{ root, id });
}

fn run(base: []const u8, seed: u64) !void {
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.mem.print(&root_buffer, "{s}/run-{d}/sessions/v2", .{ base, seed });
    var fault: disk.Fault = .init(lab.gpa, lab.io, seed);
    defer fault.deinit();
    lab.fault = &fault;
    defer lab.resetRun();
    const s: Storage = .{ .io = lab.io, .host = &fault, .ops = &lab_ops };
    const options: sm.InitOptions = .{ .root = root, .lock_wait_ms = 0, .index_compact_bytes = index_compact_bytes };

    // Two sessions: each turn is synced, and the second one's index line
    // replaces the index with a rename.
    const first = try sm.Manager.init(lab.gpa, s, options);
    const a = try first.openNew(.{ .workspace = "/w", .host = .app });
    var id_buffer: [64]u8 = undefined;
    const id = id_buffer[0..a.id().len];
    @memcpy(id, a.id());
    _ = try a.append(&.{ .turn_started, piece, .turn_committed });
    const b = try first.openNew(.{ .workspace = "/w", .host = .app });
    _ = try b.append(&.{ .turn_started, piece, .turn_committed });
    _ = try a.append(&.{ .turn_started, piece });
    _ = try a.append(&.{piece});

    // fx dies with a turn open and its last line written but not synced.
    checkNoLoss();
    fault.kill();
    a.release();
    b.release();
    first.deinit();
    fault.restart();

    // A write that died halfway leaves a torn line at the end of the log.
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const log_path = try logPath(root, id, &path_buffer);
    {
        var log = try Io.Dir.cwd().openFile(lab.io, log_path, .{ .mode = .read_write });
        defer log.close(lab.io);
        try log.writePositionalAll(lab.io, "{\"v\":1,\"seq", try log.length(lab.io));
    }

    const second = try sm.Manager.init(lab.gpa, s, options);
    const resumed = try second.openResume(.{ .target = .{ .id = id }, .workspace = "/w", .host = .app });
    checkOpenIsClean(log_path);
    _ = resumed.append(&.{ .turn_started, piece, .turn_committed }) catch {};

    // The machine goes down.
    _ = fault.powerLoss();
    checkAckedSurvive();
    resumed.release();
    second.deinit();
    fault.reboot();
}

fn writeReport(io: Io, gpa: std.mem.Allocator, runs: u64) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"host\":\"{t}\",\"runs\":{d},\"rules\":{{", .{ lab.bug, runs });
    for (std.enums.values(Rule), 0..) |rule, i| {
        if (i > 0) try w.writeAll(",");
        const holds = if (lab.failed.contains(rule)) "false" else "true";
        try w.print("\"{t}\":{{\"checks\":{d},\"holds\":{s}}}", .{ rule, lab.checks.get(rule), holds });
    }
    try w.writeAll("}}\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // A run a defect stops leaves its sessions open; the process ends soon.
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (builtin.target.os.tag != .linux) {
        try std.Io.File.stderr().writeStreamingAll(io, "storage-socket-lab: Linux only (it opens /proc/self/fd)\n");
        std.process.exit(2);
    }
    if (args.len < 3 or args.len > 4) {
        try std.Io.File.stderr().writeStreamingAll(io, "usage: storage-socket-lab <host> <empty folder> [runs]\n");
        std.process.exit(2);
    }
    const bug = std.meta.stringToEnum(Bug, args[1]) orelse {
        try std.Io.File.stderr().writeStreamingAll(io, "storage-socket-lab: unknown host\n");
        std.process.exit(2);
    };
    const runs = if (args.len == 4) try std.fmt.parseInt(u64, args[3], 10) else runs_default;
    lab = .{ .gpa = gpa, .io = io, .bug = bug, .fault = undefined };
    var seed: u64 = 1;
    while (seed <= runs) : (seed += 1) {
        run(args[2], seed) catch |err| {
            // A defect can make the session manager fail; the checks it
            // reached still count.
            var buffer: [128]u8 = undefined;
            const line = std.mem.print(&buffer, "run {d}: {t}\n", .{ seed, err }) catch "run failed\n";
            try std.Io.File.stderr().writeStreamingAll(io, line);
        };
    }
    try writeReport(io, gpa, runs);
}
