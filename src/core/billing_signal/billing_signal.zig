//! Billing waits that heal together. A request that waits for credits or a
//! budget registers under its billing key: the provider, the credential's
//! kind, the account, and the team. A request that works on the same key
//! raises the key's signal, so every matching wait in every fx window sends
//! again, once for each signal, and waits on other keys stay as they are
//! (`tests/tla/billing_wait/BillingWait.tla` OnlyMatching, OncePerSignal).
//!
//! The decisions are pure (`keyOf`, `Seen.take`). `Store` keeps the signal
//! and the waits under `~/.fx/billing/<key>/`: a `generation` file the
//! signal raises, and one `wait-<pid>-<id>` file per waiting request, which a
//! count of the waits removes once its process has ended.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_tree = @import("../execution/process_tree.zig");

const Allocator = std.mem.Allocator;

/// What makes two requests pay from the same place.
pub const KeyFacts = struct {
    provider: []const u8,
    credential_source: []const u8,
    account: []const u8 = "",
    team: []const u8 = "",
};

/// A billing key: a hash of its facts, so no account or team id shows in a
/// file name.
pub const Key = struct {
    hex: [16]u8,

    pub fn slice(self: *const Key) []const u8 {
        return &self.hex;
    }
};

pub fn keyOf(facts: KeyFacts) Key {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ facts.provider, facts.credential_source, facts.account, facts.team }) |part| {
        hasher.update(part);
        // A separator, so "ab" + "c" and "a" + "bc" stay two keys.
        hasher.update(&.{0});
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    var key: Key = undefined;
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    @memcpy(&key.hex, &hex);
    return key;
}

/// A wait's memory of its key's signal.
pub const Seen = struct {
    generation: u64,

    /// Whether `current` is a signal this wait has not answered yet; it
    /// answers it now, so one signal sends a wait again at most once.
    pub fn take(self: *Seen, current: u64) bool {
        if (current <= self.generation) return false;
        self.generation = current;
        return true;
    }
};

/// A browser host has no home and no other processes: it keeps no store.
const keeps_store = !(builtin.target.os.tag == .wasi or builtin.target.os.tag == .freestanding);

/// The longest `generation` file read; a longer one reads as no signal.
const max_generation_bytes = 32;

/// A key's folder under `~/.fx/billing/`. A host with no home, or a browser
/// host, keeps none (`open` returns null), and its waits only poll.
pub const Store = struct {
    alloc: Allocator,
    /// `~/.fx/billing/<key>`, owned.
    dir_path: []u8,

    pub fn open(alloc: Allocator, key: Key) !?Store {
        if (comptime !keeps_store) return null;
        const home = io_mod.homeDir() orelse return null;
        const dir_path = try profile_paths.rootPath(alloc, home, &.{ "billing", key.slice() });
        return .{ .alloc = alloc, .dir_path = dir_path };
    }

    /// Opens the folder `dir_path` names, for tests. The store owns a copy.
    pub fn openAt(alloc: Allocator, dir_path: []const u8) !Store {
        return .{ .alloc = alloc, .dir_path = try alloc.dupe(u8, dir_path) };
    }

    pub fn deinit(self: *Store) void {
        self.alloc.free(self.dir_path);
        self.* = undefined;
    }

    /// The key's signal: how many times a request on it worked while
    /// requests waited. Zero when none ever did, or the file cannot be read.
    pub fn generation(self: *const Store) u64 {
        const path = std.Io.Dir.path.join(self.alloc, &.{ self.dir_path, "generation" }) catch return 0;
        defer self.alloc.free(path);
        return switch (io_mod.readRegularFile(self.alloc, path, max_generation_bytes)) {
            .bytes => |bytes| blk: {
                defer self.alloc.free(bytes);
                break :blk std.fmt.parseInt(u64, std.mem.trim(u8, bytes, " \r\n"), 10) catch 0;
            },
            .missing, .unreadable, .too_large => 0,
        };
    }

    /// Raises the key's signal. Two windows that raise it at once may write
    /// the same number; either way the signal changed, which is all a wait
    /// reads. A signal that cannot be written leaves the waits to their poll.
    pub fn raise(self: *const Store) void {
        self.raiseOrFail() catch |err| {
            debug_trace.logf("recovery", "billing signal not raised err={s}", .{@errorName(err)});
        };
    }

    fn raiseOrFail(self: *const Store) !void {
        try io_mod.makeDirRecursive(self.dir_path);
        const path = try std.Io.Dir.path.join(self.alloc, &.{ self.dir_path, "generation" });
        defer self.alloc.free(path);
        var buf: [24]u8 = undefined;
        const text = try std.mem.print(&buf, "{d}\n", .{self.generation() +| 1});
        try io_mod.writeFileAtomic(self.alloc, path, text);
    }

    /// Registers a waiting request of this process. The caller releases it
    /// when the wait ends; a crash leaves it for `waiting` to remove.
    pub fn register(self: *const Store, id: u64) !Registration {
        try io_mod.makeDirRecursive(self.dir_path);
        const name = try self.alloc.print("wait-{d}-{d}", .{ currentPid(), id });
        errdefer self.alloc.free(name);
        var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), self.dir_path, .{});
        defer dir.close(io_mod.getIo());
        var file = try dir.createFile(io_mod.getIo(), name, .{});
        file.close(io_mod.getIo());
        return .{ .name = name };
    }

    pub fn release(self: *const Store, registration: *Registration) void {
        defer self.alloc.free(registration.name);
        var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), self.dir_path, .{}) catch return;
        defer dir.close(io_mod.getIo());
        dir.deleteFile(io_mod.getIo(), registration.name) catch {
            // Gone already, or the folder went: nothing waits under it.
        };
    }

    /// How many requests wait on this key, in every fx window. A wait whose
    /// process ended is removed as it is found.
    pub fn waiting(self: *const Store) usize {
        var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), self.dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(io_mod.getIo());
        var count: usize = 0;
        var stale: [8][64]u8 = undefined;
        var stale_lens: [8]usize = undefined;
        var stale_count: usize = 0;
        var iter = dir.iterate();
        while (iter.next(io_mod.getIo()) catch null) |entry| {
            const pid = waitPid(entry.name) orelse continue;
            if (processAlive(self.alloc, pid)) {
                count += 1;
            } else if (stale_count < stale.len and entry.name.len <= stale[0].len) {
                @memcpy(stale[stale_count][0..entry.name.len], entry.name);
                stale_lens[stale_count] = entry.name.len;
                stale_count += 1;
            }
        }
        for (stale[0..stale_count], stale_lens[0..stale_count]) |*name, len| {
            dir.deleteFile(io_mod.getIo(), name[0..len]) catch {
                // Another window removed it first.
            };
        }
        return count;
    }
};

/// One waiting request's file under its key's folder; `Store.release` frees it.
pub const Registration = struct {
    name: []u8,
};

/// Numbers this process's wait files, so two waits never share one. 32 bits,
/// since a browser build has no 64-bit atomics.
var next_registration_id = std.atomic.Value(u32).init(1);

/// One waiting request's view of its key: registered while it waits, so
/// every fx window counts it, and fired once when a new signal comes. A
/// host with no store gets an empty watch that never fires.
pub const Watch = struct {
    store: ?Store = null,
    registration: ?Registration = null,
    seen: Seen = .{ .generation = 0 },
    fired: bool = false,

    pub fn begin(alloc: Allocator, facts: KeyFacts) Watch {
        const store = (Store.open(alloc, keyOf(facts)) catch return .{}) orelse return .{};
        return watching(store);
    }

    /// Registers a wait under `opened`, which the watch then owns.
    fn watching(opened: Store) Watch {
        var store = opened;
        const registration = store.register(next_registration_id.fetchAdd(1, .monotonic)) catch |err| {
            debug_trace.logf("recovery", "billing wait not registered err={s}", .{@errorName(err)});
            store.deinit();
            return .{};
        };
        const seen = store.generation();
        debug_trace.logf("recovery", "billing wait registered generation={d} waiting={d}", .{ seen, store.waiting() });
        return .{ .store = store, .registration = registration, .seen = .{ .generation = seen } };
    }

    /// How many requests wait on the key, this one included, in every fx
    /// window.
    pub fn waiting(self: *const Watch) usize {
        const store = if (self.store) |*held| held else return 0;
        return store.waiting();
    }

    /// Whether a new signal came since the wait began. True from then on.
    pub fn signalled(self: *Watch) bool {
        if (self.fired) return true;
        const store = if (self.store) |*held| held else return false;
        const seen = self.seen.generation;
        const current = store.generation();
        if (!self.seen.take(current)) return false;
        debug_trace.logf("recovery", "billing signal seen generation={d} before={d}", .{ current, seen });
        self.fired = true;
        return true;
    }

    /// Raises the key's signal for the other waits: "Retry all affected".
    /// This wait's own memory takes it, so it does not fire for it.
    pub fn raise(self: *Watch) void {
        const store = if (self.store) |*held| held else return;
        store.raise();
        _ = self.seen.take(store.generation());
    }

    /// The wait ended: no window counts it any more. The watch keeps its
    /// store, so "Retry all affected" can still raise the signal, and
    /// whether it fired. Ending twice does nothing.
    pub fn end(self: *Watch) void {
        const registration = if (self.registration) |*held| held else return;
        if (self.store) |*store| store.release(registration);
        self.registration = null;
    }

    pub fn deinit(self: *Watch) void {
        self.end();
        if (self.store) |*store| store.deinit();
        self.* = .{};
    }
};

/// A request on the key worked: raises its signal when requests wait on it,
/// so each sends again once. Nothing waits, nothing is written.
pub fn requestWorked(alloc: Allocator, facts: KeyFacts) void {
    var store = (Store.open(alloc, keyOf(facts)) catch return) orelse return;
    defer store.deinit();
    raiseWhileWaiting(&store);
}

fn raiseWhileWaiting(store: *const Store) void {
    if (store.waiting() == 0) return;
    store.raise();
}

/// The process id a wait file names, or null for any other file.
fn waitPid(name: []const u8) ?std.posix.pid_t {
    if (!std.mem.startsWith(u8, name, "wait-")) return null;
    const rest = name["wait-".len..];
    const end = std.mem.findScalar(u8, rest, '-') orelse return null;
    return std.fmt.parseInt(std.posix.pid_t, rest[0..end], 10) catch null;
}

fn currentPid() std.posix.pid_t {
    if (comptime !keeps_store) return 0;
    return std.c.getpid();
}

/// Whether a process with this id runs. A zombie counts as gone, and a
/// check that fails counts as running, so a live wait is never removed.
fn processAlive(alloc: Allocator, pid: std.posix.pid_t) bool {
    if (comptime !keeps_store) return true;
    if (pid <= 0) return false;
    return process_tree.processIsAlive(alloc, pid) catch true;
}

test "a billing key tells apart each fact and never names an account" {
    const one = keyOf(.{ .provider = "gateway", .credential_source = "fx_login", .account = "acct", .team = "team_123" });
    const same = keyOf(.{ .provider = "gateway", .credential_source = "fx_login", .account = "acct", .team = "team_123" });
    const other_team = keyOf(.{ .provider = "gateway", .credential_source = "fx_login", .account = "acct", .team = "team_456" });
    const shifted = keyOf(.{ .provider = "gateway", .credential_source = "fx_login", .account = "acctt", .team = "eam_123" });
    try std.testing.expectEqualStrings(one.slice(), same.slice());
    try std.testing.expect(!std.mem.eql(u8, one.slice(), other_team.slice()));
    try std.testing.expect(!std.mem.eql(u8, one.slice(), shifted.slice()));
    try std.testing.expect(std.mem.find(u8, one.slice(), "team") == null);
}

test "a wait answers each new signal once" {
    var seen: Seen = .{ .generation = 3 };
    try std.testing.expect(!seen.take(3));
    try std.testing.expect(seen.take(4));
    try std.testing.expect(!seen.take(4));
    try std.testing.expect(seen.take(9));
    try std.testing.expect(!seen.take(2));
}

test "a store raises its signal and counts the waits of live processes only" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dir_path = try std.Io.Dir.path.join(alloc, &.{ root, "billing", "key" });
    defer alloc.free(dir_path);
    var store = try Store.openAt(alloc, dir_path);
    defer store.deinit();

    try std.testing.expectEqual(@as(u64, 0), store.generation());
    try std.testing.expectEqual(@as(usize, 0), store.waiting());
    store.raise();
    store.raise();
    try std.testing.expectEqual(@as(u64, 2), store.generation());

    var first = try store.register(1);
    var second = try store.register(2);
    try std.testing.expectEqual(@as(usize, 2), store.waiting());
    // A wait left by a process that ended is removed as it is counted.
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, dir_path, .{});
    defer dir.close(std.testing.io);
    var stale = try dir.createFile(std.testing.io, "wait-2147483646-1", .{});
    stale.close(std.testing.io);
    try std.testing.expectEqual(@as(usize, 2), store.waiting());
    try std.testing.expectError(error.FileNotFound, dir.statFile(std.testing.io, "wait-2147483646-1", .{}));
    store.release(&first);
    try std.testing.expectEqual(@as(usize, 1), store.waiting());
    store.release(&second);
    try std.testing.expectEqual(@as(usize, 0), store.waiting());
}

/// A store under `std.testing.tmpDir`; the caller frees `dir_path`.
fn testStore(alloc: Allocator, tmp: *std.testing.TmpDir) !struct { store: Store, dir_path: []u8 } {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dir_path = try std.Io.Dir.path.join(alloc, &.{ root, "billing", "key" });
    errdefer alloc.free(dir_path);
    return .{ .store = try Store.openAt(alloc, dir_path), .dir_path = dir_path };
}

test "a signal fires every other wait of its key once, and never the wait that raised it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try testStore(alloc, &tmp);
    defer alloc.free(first.dir_path);
    var mine = Watch.watching(first.store);
    defer mine.deinit();
    var other = Watch.watching(try Store.openAt(alloc, first.dir_path));
    defer other.deinit();

    try std.testing.expectEqual(@as(usize, 2), mine.waiting());
    try std.testing.expect(!other.signalled());
    mine.raise();
    try std.testing.expect(!mine.signalled());
    try std.testing.expect(other.signalled());
    // The wait that ends leaves the count, and stays fired.
    other.end();
    other.end();
    try std.testing.expectEqual(@as(usize, 1), mine.waiting());
    try std.testing.expect(other.signalled());
    // A wait that ended can still raise the signal, as "Retry all affected"
    // does after the person's answer ended it.
    mine.end();
    other.raise();
    try std.testing.expectEqual(@as(u64, 2), generationOf(&other));
}

fn generationOf(watch: *const Watch) u64 {
    return if (watch.store) |*store| store.generation() else 0;
}

test "a request that works raises its key's signal only while a request waits on it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var opened = try testStore(alloc, &tmp);
    defer alloc.free(opened.dir_path);
    defer opened.store.deinit();

    raiseWhileWaiting(&opened.store);
    try std.testing.expectEqual(@as(u64, 0), opened.store.generation());
    var waiting = Watch.watching(try Store.openAt(alloc, opened.dir_path));
    defer waiting.deinit();
    raiseWhileWaiting(&opened.store);
    try std.testing.expectEqual(@as(u64, 1), opened.store.generation());
    try std.testing.expect(waiting.signalled());
}
