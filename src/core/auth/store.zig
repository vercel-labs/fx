//! The profile-file backend of fx's credential store: one way to read, check,
//! replace, and delete a file under `~/.fx`, with the same rules for every
//! file it serves. A file fx reads is a plain file with one link, owned by the
//! user fx runs as, and closed to other users; fx replaces it by an atomic
//! rename, under a lock. `refusal` decides on a file from its stat alone.
const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");

const Allocator = std.mem.Allocator;

/// How long a writer of a saved key waits for another fx to finish its write.
pub const lock_wait_ms: u64 = 2_000;

/// What a file must be closed to.
pub const Rule = enum {
    /// A secret: no other user may read or write it.
    secret,
    /// A record that holds no secret, such as Token Pass answers: no other
    /// user may write it. An older fx wrote some of them readable by others.
    record,
};

/// Why fx does not read a file.
pub const Refusal = enum {
    not_a_plain_file,
    other_links,
    open_to_others,
    other_owner,
};

/// What `refusal` decides on, from the file's stat.
pub const FileFacts = struct {
    kind: std.Io.File.Kind,
    links: u64,
    permission_bits: u32,
    /// Null where the platform gives fx no owner.
    owner: ?u32,
};

const group_and_other_bits: u32 = 0o077;
const group_and_other_write_bits: u32 = 0o022;

/// Why fx refuses a file with `facts` under `rule`, or null when it reads it.
/// `user` is the user fx runs as, or null where the platform has none.
pub fn refusal(facts: FileFacts, rule: Rule, user: ?u32) ?Refusal {
    if (facts.kind != .file) return .not_a_plain_file;
    if (facts.links != 1) return .other_links;
    const closed_bits = switch (rule) {
        .secret => group_and_other_bits,
        .record => group_and_other_write_bits,
    };
    if (facts.permission_bits & closed_bits != 0) return .open_to_others;
    if (facts.owner) |owner| if (user) |me| if (owner != me) return .other_owner;
    return null;
}

/// The words that tell the person why fx does not read the file at `place`,
/// such as `~/.fx/api-key`, and what to do. They never hold the file's bytes.
pub fn fixText(buffer: []u8, place: []const u8, why: Refusal) []const u8 {
    const text = switch (why) {
        .not_a_plain_file => std.mem.print(buffer, "{s} is not a plain file, so fx does not read it. Remove it, then save the credential again.", .{place}),
        .other_links => std.mem.print(buffer, "{s} has another hard link, so fx does not read it. Remove the other link, or remove this file and save the credential again.", .{place}),
        .open_to_others => std.mem.print(buffer, "{s} is open to other users, so fx does not read it. Run `chmod 600 {s}`, then try again.", .{ place, place }),
        .other_owner => std.mem.print(buffer, "{s} belongs to another user, so fx does not read it. Remove it, then save the credential again.", .{place}),
    };
    return text catch "a saved credential file is not safe to read, so fx does not read it";
}

/// An open file that passed `refusal`. The caller closes `file`.
pub const Checked = struct {
    file: std.Io.File,
    stat: std.Io.File.Stat,
};

/// Opens `name` in `dir` when its stat passes `refusal`, or null when there
/// is no file. A refused file fails with `error.CredentialFileRefused` after
/// the trace says why and what to do.
pub fn open(dir: std.Io.Dir, name: []const u8, rule: Rule) !?Checked {
    var current = (try session_presence.openCurrent(dir, name)) orelse return null;
    errdefer current.file.close(io_mod.getIo());
    if (refusal(factsOf(current.file, current.stat), rule, currentUser())) |why| {
        var buffer: [320]u8 = undefined;
        debug_trace.logf("store", "{s}", .{fixText(&buffer, name, why)});
        return error.CredentialFileRefused;
    }
    return .{ .file = current.file, .stat = current.stat };
}

/// Why fx would refuse `name` in `dir` now, or null when it would read it or
/// there is none. Reads only the stat, for a message that names the fix.
pub fn refusalNow(dir: std.Io.Dir, name: []const u8, rule: Rule) ?Refusal {
    var current = (session_presence.openCurrent(dir, name) catch return null) orelse return null;
    defer current.file.close(io_mod.getIo());
    return refusal(factsOf(current.file, current.stat), rule, currentUser());
}

/// The bytes of `name` in `dir`, at most `max_bytes` of them, or null when
/// there is no file. The caller owns them and frees them with
/// `secret.zeroAndFree`.
pub fn read(alloc: Allocator, dir: std.Io.Dir, name: []const u8, rule: Rule, max_bytes: usize) !?[]u8 {
    var checked = (try open(dir, name, rule)) orelse return null;
    defer checked.file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &checked.file, max_bytes);
}

/// Whether `dir` holds a secret file `name` fx would read, at most
/// `max_bytes` long and not empty, without reading it.
pub fn presence(dir: std.Io.Dir, name: []const u8, max_bytes: usize) host.SecretStorePresence {
    var checked = (open(dir, name, .secret) catch return .unavailable) orelse return .missing;
    defer checked.file.close(io_mod.getIo());
    if (checked.stat.size > max_bytes) return .unavailable;
    return if (checked.stat.size == 0) .missing else .present;
}

/// The lock on one file: reads, saves, and deletes of it under the lock are
/// one change that no other fx can interleave. The lock file is `lock_name`
/// beside it.
pub const Locked = struct {
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    lock: io_mod.TimedAdvisoryLock,

    pub fn read(self: *Locked, alloc: Allocator, rule: Rule, max_bytes: usize) !?[]u8 {
        return store_read(alloc, self.dir.dir, self.name, rule, max_bytes);
    }

    /// Replaces the file with `bytes` by an atomic rename, private to the user.
    pub fn save(self: *Locked, alloc: Allocator, bytes: []const u8) !void {
        try io_mod.durableReplaceVerified(alloc, self.dir, self.name, bytes);
    }

    /// Deletes the file. False when there was none.
    pub fn delete(self: *Locked) !bool {
        self.dir.dir.deleteFile(io_mod.getIo(), self.name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        const durable: io_mod.DurableOps = .{};
        durable.sync_dir(durable.ctx, self.dir.dir) catch |err| {
            debug_trace.logf("store", "delete not synced name={s} err={s}", .{ self.name, @errorName(err) });
        };
        return true;
    }

    pub fn release(self: *Locked) void {
        self.lock.release();
        self.* = undefined;
    }
};

const store_read = read;

/// Takes the lock on `name` in `dir`, waiting up to `wait_ms` for another
/// fx, then failing with `error.LockBusy`. `dir` and `name` must outlive the
/// returned lock.
pub fn lock(dir: *io_mod.VerifiedDir, name: []const u8, lock_name: []const u8, wait_ms: u64) !Locked {
    return .{
        .dir = dir,
        .name = name,
        .lock = try io_mod.acquireTimedAdvisoryLock(dir, lock_name, wait_ms),
    };
}

fn factsOf(file: std.Io.File, stat: std.Io.File.Stat) FileFacts {
    return .{
        .kind = stat.kind,
        .links = stat.nlink,
        .permission_bits = @intCast(stat.permissions.toMode() & 0o777),
        .owner = ownerOf(file),
    };
}

/// The user that owns `file`, or null where the platform does not say.
fn ownerOf(file: std.Io.File) ?u32 {
    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var buf = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &buf);
        if (linux.errno(rc) != .SUCCESS) return null;
        return buf.uid;
    }
    if (comptime builtin.target.os.tag.isDarwin()) {
        var buf = std.mem.zeroes(std.c.Stat);
        if (std.c.fstat(file.handle, &buf) != 0) return null;
        return buf.uid;
    }
    return null;
}

fn currentUser() ?u32 {
    if (comptime builtin.target.os.tag == .linux) return std.os.linux.geteuid();
    if (comptime builtin.target.os.tag.isDarwin()) return std.c.geteuid();
    return null;
}

const plain: FileFacts = .{ .kind = .file, .links = 1, .permission_bits = 0o600, .owner = 501 };

fn with(comptime field: []const u8, value: anytype) FileFacts {
    var facts = plain;
    @field(facts, field) = value;
    return facts;
}

test "a plain private file with one link that the user owns is read under either rule" {
    for ([_]Rule{ .secret, .record }) |rule| {
        try std.testing.expectEqual(@as(?Refusal, null), refusal(plain, rule, 501));
        try std.testing.expectEqual(@as(?Refusal, null), refusal(with("permission_bits", 0o400), rule, 501));
        // A platform that names no owner or no user decides on the rest.
        try std.testing.expectEqual(@as(?Refusal, null), refusal(with("owner", null), rule, 501));
        try std.testing.expectEqual(@as(?Refusal, null), refusal(plain, rule, null));
    }
}

test "a file with another hard link, or none, is refused" {
    for ([_]u64{ 0, 2, 3, 1 << 40 }) |links| {
        for ([_]Rule{ .secret, .record }) |rule| {
            try std.testing.expectEqual(@as(?Refusal, .other_links), refusal(with("links", links), rule, 501));
        }
    }
}

test "a secret open to other users is refused, and a record only when others can write it" {
    for ([_]u32{ 0o640, 0o604, 0o644, 0o660, 0o606, 0o666, 0o700 | 0o007, 0o610 }) |bits| {
        try std.testing.expectEqual(@as(?Refusal, .open_to_others), refusal(with("permission_bits", bits), .secret, 501));
    }
    for ([_]u32{ 0o644, 0o640, 0o604 }) |bits| {
        try std.testing.expectEqual(@as(?Refusal, null), refusal(with("permission_bits", bits), .record, 501));
    }
    for ([_]u32{ 0o620, 0o602, 0o666 }) |bits| {
        try std.testing.expectEqual(@as(?Refusal, .open_to_others), refusal(with("permission_bits", bits), .record, 501));
    }
}

test "a file another user owns is refused" {
    try std.testing.expectEqual(@as(?Refusal, .other_owner), refusal(with("owner", 0), .secret, 501));
    try std.testing.expectEqual(@as(?Refusal, .other_owner), refusal(plain, .record, 0));
}

test "a directory, a fifo, or a symlink is refused before anything else" {
    for ([_]std.Io.File.Kind{ .directory, .named_pipe, .sym_link, .character_device, .unix_domain_socket }) |kind| {
        var facts = with("kind", kind);
        facts.links = 2;
        facts.permission_bits = 0o666;
        try std.testing.expectEqual(@as(?Refusal, .not_a_plain_file), refusal(facts, .secret, 501));
    }
}

test "each refusal names the file and a fix, and never more than its place" {
    var buffer: [320]u8 = undefined;
    for (std.enums.values(Refusal)) |why| {
        const text = fixText(&buffer, "~/.fx/api-key", why);
        try std.testing.expect(std.mem.find(u8, text, "~/.fx/api-key") != null);
        try std.testing.expect(std.mem.find(u8, text, "so fx does not read it") != null);
    }
    try std.testing.expect(std.mem.find(u8, fixText(&buffer, "~/.fx/api-key", .open_to_others), "chmod 600 ~/.fx/api-key") != null);
    // A place too long for the buffer still gives words, never a cut-off path.
    const long_place: [400]u8 = @splat('x');
    try std.testing.expect(std.mem.find(u8, fixText(&buffer, &long_place, .other_links), "xxxx") == null);
}

/// A private ~/.fx for the tests below, removed by `tmp.cleanup`.
fn testDir(tmp: *std.testing.TmpDir) !io_mod.VerifiedDir {
    return io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, ".fx");
}

test "read gives a private file's bytes, and null when there is none" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try testDir(&tmp);
    defer dir.close();
    const alloc = std.testing.allocator;
    try std.testing.expect((try read(alloc, dir.dir, "api-key", .secret, 64)) == null);
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "api-key", .data = "fxsentinel-d4-store-1", .flags = .{ .permissions = .fromMode(0o600) } });
    const bytes = (try read(alloc, dir.dir, "api-key", .secret, 64)).?;
    defer secret.zeroAndFree(alloc, bytes);
    try std.testing.expectEqualStrings("fxsentinel-d4-store-1", bytes);
    try std.testing.expectEqual(host.SecretStorePresence.present, presence(dir.dir, "api-key", 64));
}

test "read and presence refuse a file with another hard link or open to others" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try testDir(&tmp);
    defer dir.close();
    const alloc = std.testing.allocator;
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "api-key", .data = "fxsentinel-d4-store-2", .flags = .{ .permissions = .fromMode(0o600) } });
    try dir.dir.symLink(io_mod.getIo(), "api-key", "link-to-key", .{});
    try std.Io.Dir.hardLink(dir.dir, "api-key", tmp.dir, "second-link", io_mod.getIo(), .{});
    try std.testing.expectError(error.CredentialFileRefused, read(alloc, dir.dir, "api-key", .secret, 64));
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presence(dir.dir, "api-key", 64));
    try std.testing.expectEqual(@as(?Refusal, .other_links), refusalNow(dir.dir, "api-key", .secret));
    try tmp.dir.deleteFile(io_mod.getIo(), "second-link");

    var file = try dir.dir.openFile(io_mod.getIo(), "api-key", .{});
    try file.setPermissions(io_mod.getIo(), .fromMode(0o644));
    file.close(io_mod.getIo());
    try std.testing.expectError(error.CredentialFileRefused, read(alloc, dir.dir, "api-key", .secret, 64));
    try std.testing.expectEqual(@as(?Refusal, .open_to_others), refusalNow(dir.dir, "api-key", .secret));
    // A record that holds no secret is still read: others may only read it.
    const record = (try read(alloc, dir.dir, "api-key", .record, 64)).?;
    secret.zeroAndFree(alloc, record);
    // A symlink in place of the file is never followed.
    try std.testing.expectError(error.DurablePathUnsafe, read(alloc, dir.dir, "link-to-key", .secret, 64));
}

test "a save under the lock replaces the file private to the user, and delete removes it" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try testDir(&tmp);
    defer dir.close();
    const alloc = std.testing.allocator;
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "token-pass.json", .data = "old", .flags = .{ .permissions = .fromMode(0o644) } });
    var held = try lock(&dir, "token-pass.json", "token-pass.lock", lock_wait_ms);
    try held.save(alloc, "new");
    const stat = try dir.dir.statFile(io_mod.getIo(), "token-pass.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    const bytes = (try held.read(alloc, .secret, 64)).?;
    defer secret.zeroAndFree(alloc, bytes);
    try std.testing.expectEqualStrings("new", bytes);
    try std.testing.expect(try held.delete());
    try std.testing.expect(!try held.delete());
    held.release();
}
