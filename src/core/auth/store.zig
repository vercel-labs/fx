//! The profile-file backend of fx's credential store: one way to read, check,
//! replace, and delete a file in fx's folder, with the same rules for every
//! file it serves. A file fx reads is a plain file with one link, closed to
//! other users, and owned by the user fx runs as or by root; fx running as
//! root reads a file of any owner. fx replaces a file by an atomic rename,
//! under a lock, and never replaces or deletes a file it refused or could not
//! read. `refusal` and `mayChange` decide from the file's stat alone.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");
const profile_paths = @import("../shared/profile_paths.zig");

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
    /// A symlink, a folder, a FIFO, or a device.
    not_a_plain_file,
    other_links,
    open_to_others,
    /// A user other than the one fx runs as, and other than root.
    other_owner,
    /// The user's own file, but its mode lets fx not open it.
    closed_to_owner,
};

const root_user: u32 = 0;

/// Whether fx, running as `user`, uses a file that `owner` owns: its own,
/// root's, and, when it runs as root, any. Null where the platform does not
/// say.
fn ownerTrusted(owner: ?u32, user: ?u32) bool {
    const file_owner = owner orelse return true;
    const me = user orelse return true;
    return file_owner == me or file_owner == root_user or me == root_user;
}

/// What `refusal` decides on, from the file's stat.
const FileFacts = struct {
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
    if (!ownerTrusted(facts.owner, user)) return .other_owner;
    return null;
}

/// Why fx could not open a file that `refusal` accepts: it belongs to
/// another user, such as root, or its mode closes it to its owner.
fn notOpened(facts: FileFacts, user: ?u32) Refusal {
    if (facts.owner) |owner| if (user) |me| if (owner != me) return .other_owner;
    return .closed_to_owner;
}

/// What a change finds in a file's place.
pub const Found = enum {
    missing,
    /// A file fx reads.
    read,
    refused,
    /// A file fx accepts by its stat but could not open.
    unreadable,
};

/// Whether a save or a delete may replace or remove what it found: fx never
/// changes a file it refused or could not read, so a fix the person makes, or
/// another user's file, stays as it is.
pub fn mayChange(in_place: Found) bool {
    return switch (in_place) {
        .missing, .read => true,
        .refused, .unreadable => false,
    };
}

/// `path` as fx names it: with `~` for `home` when the path is under it.
fn shortPlace(buffer: []u8, home: ?[]const u8, path: []const u8) []const u8 {
    const prefix = home orelse return path;
    const trimmed = std.mem.trimEnd(u8, prefix, "/");
    if (trimmed.len == 0 or !std.mem.startsWith(u8, path, trimmed)) return path;
    const rest = path[trimmed.len..];
    if (rest.len == 0 or rest[0] != '/') return path;
    return fmt_rt.bufPrint(buffer, "~{s}", .{rest}) catch path;
}

/// Where a file named `parts` inside fx's folder is, as fx names it, with
/// `home` the home folder. `FX_HOME` moves fx's folder.
pub fn placeOf(buffer: []u8, home: []const u8, parts: []const []const u8) []const u8 {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&path_buffer);
    fmt_rt.print(&writer, "{s}/{s}", .{ std.mem.trimEnd(u8, profile_paths.rootParent(home), "/"), profile_paths.rootName() }) catch return parts[parts.len - 1];
    for (parts) |part| fmt_rt.print(&writer, "/{s}", .{part}) catch return parts[parts.len - 1];
    const place = shortPlace(buffer, if (home.len == 0) null else home, writer.buffered());
    // A place left whole still lives in this frame's buffer: copy it out.
    if (place.ptr != buffer.ptr) return fmt_rt.bufPrint(buffer, "{s}", .{place}) catch parts[parts.len - 1];
    return place;
}

/// The words that tell the person why fx does not read the file at `place`,
/// such as `~/.fx/api-key`, and what to do. They never hold the file's bytes.
pub fn fixText(buffer: []u8, place: []const u8, why: Refusal) []const u8 {
    const text = switch (why) {
        .not_a_plain_file => fmt_rt.bufPrint(buffer, "{s} is not a plain file, so fx does not read it. Replace it with the real file, then try again.", .{place}),
        .other_links => fmt_rt.bufPrint(buffer, "{s} has another hard link, so fx does not read it. Remove the other link, then try again.", .{place}),
        .open_to_others => fmt_rt.bufPrint(buffer, "{s} is open to other users, so fx does not read it. Run `chmod 600 {s}`, then try again.", .{ place, place }),
        .other_owner => fmt_rt.bufPrint(buffer, "{s} belongs to another user, so fx does not read it. Run fx as that user, or remove the file if you do not need it.", .{place}),
        .closed_to_owner => fmt_rt.bufPrint(buffer, "fx cannot open {s}. Run `chmod 600 {s}`, then try again.", .{ place, place }),
    };
    return text catch "a saved credential file is not safe to read, so fx does not read it";
}

/// An open file that passed `refusal`. The caller closes `file`.
pub const Checked = struct {
    file: std.Io.File,
    stat: std.Io.File.Stat,
};

/// What `check` found in a file's place.
const Outcome = union(enum) {
    missing,
    accepted: Checked,
    refused: Refusal,
    /// Not opened, for `why`, with the open's error.
    unopened: struct { why: Refusal, err: anyerror },
};

/// Opens `name` in `dir` when its stat passes `refusal`. A file that does
/// not open, such as a symlink or a folder in its place, is judged by its own
/// stat, so fx can say why.
fn check(dir: std.Io.Dir, name: []const u8, rule: Rule) Outcome {
    const user = currentUser();
    var current = (session_presence.openCurrent(dir, name) catch |err| {
        const facts = factsAt(dir, name) orelse return .{ .unopened = .{ .why = .not_a_plain_file, .err = err } };
        if (refusal(facts, rule, user)) |why| return .{ .refused = why };
        return .{ .unopened = .{ .why = notOpened(facts, user), .err = err } };
    }) orelse return .missing;
    if (refusal(factsOf(current.file, current.stat), rule, user)) |why| {
        current.file.close(io_mod.getIo());
        return .{ .refused = why };
    }
    return .{ .accepted = .{ .file = current.file, .stat = current.stat } };
}

fn traceRefusal(place: []const u8, why: Refusal) void {
    var buffer: [fix_text_bytes]u8 = undefined;
    debug_trace.logf("store", "{s}", .{fixText(&buffer, place, why)});
}

/// Room for `fixText` with any place fx names.
pub const fix_text_bytes = std.Io.Dir.max_path_bytes * 2 + 256;

/// Opens `name` in `dir`, which fx names `place`, when its stat passes
/// `refusal`, or null when there is no file. A refused file fails with
/// `error.CredentialFileRefused`, and one that does not open with the open's
/// error, after the trace says why and what to do.
pub fn open(dir: std.Io.Dir, name: []const u8, place: []const u8, rule: Rule) !?Checked {
    return switch (check(dir, name, rule)) {
        .missing => null,
        .accepted => |checked| checked,
        .refused => |why| {
            traceRefusal(place, why);
            return error.CredentialFileRefused;
        },
        .unopened => |unopened| {
            traceRefusal(place, unopened.why);
            return unopened.err;
        },
    };
}

/// Why fx would not read `name` in `dir` now, or null when it would read it
/// or there is none. For a message that names the fix.
pub fn refusalNow(dir: std.Io.Dir, name: []const u8, rule: Rule) ?Refusal {
    return switch (check(dir, name, rule)) {
        .missing => null,
        .accepted => |checked| {
            checked.file.close(io_mod.getIo());
            return null;
        },
        .refused => |why| why,
        .unopened => |unopened| unopened.why,
    };
}

/// What is in the place of `name` in `dir` now, for `mayChange`.
pub fn found(dir: std.Io.Dir, name: []const u8, rule: Rule) Found {
    return switch (check(dir, name, rule)) {
        .missing => .missing,
        .accepted => |checked| {
            checked.file.close(io_mod.getIo());
            return .read;
        },
        .refused => .refused,
        .unopened => .unreadable,
    };
}

/// Why fx does not read `name` in fx's folder, with `home` the home folder:
/// the file's place and the fix, held in `buffer`, at least
/// `fix_text_bytes`. Null when fx would read it, there is none, or fx's
/// folder does not open.
pub fn refusalTextIn(buffer: []u8, home: []const u8, name: []const u8, rule: Rule) ?[]const u8 {
    var parent = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch return null;
    defer parent.close(io_mod.getIo());
    var fx_dir = parent.openDir(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch return null;
    defer fx_dir.close(io_mod.getIo());
    const why = refusalNow(fx_dir, name, rule) orelse return null;
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return fixText(buffer, placeOf(&place_buffer, home, &.{name}), why);
}

/// The bytes of `name` in `dir`, at most `max_bytes` of them, or null when
/// there is no file. The caller owns them and frees them with
/// `secret.zeroAndFree`.
pub fn read(alloc: Allocator, dir: std.Io.Dir, name: []const u8, place: []const u8, rule: Rule, max_bytes: usize) !?[]u8 {
    var checked = (try open(dir, name, place, rule)) orelse return null;
    defer checked.file.close(io_mod.getIo());
    return try io_mod.readFileToEnd(alloc, &checked.file, max_bytes);
}

/// Whether `dir` holds a secret file `name` fx would read, at most
/// `max_bytes` long and not empty, without reading it.
pub fn presence(dir: std.Io.Dir, name: []const u8, place: []const u8, max_bytes: usize) host.SecretStorePresence {
    var checked = (open(dir, name, place, .secret) catch return .unavailable) orelse return .missing;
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
    place: []const u8,
    rule: Rule,
    lock: io_mod.TimedAdvisoryLock,

    pub fn read(self: *Locked, alloc: Allocator, max_bytes: usize) !?[]u8 {
        return store_read(alloc, self.dir.dir, self.name, self.place, self.rule, max_bytes);
    }

    /// What is in the file's place now (`mayChange`).
    pub fn current(self: *Locked) Found {
        return found(self.dir.dir, self.name, self.rule);
    }

    /// Replaces the file with `bytes` by an atomic rename, private to the
    /// user. A file fx refused or could not read stays, and the save fails
    /// with `error.CredentialFileRefused`.
    pub fn save(self: *Locked, alloc: Allocator, bytes: []const u8) !void {
        try self.mayChangeNow("save");
        try io_mod.durableReplaceVerified(alloc, self.dir, self.name, bytes);
    }

    /// Deletes the file. False when there was none. A file fx refused or
    /// could not read stays, and the delete fails with
    /// `error.CredentialFileRefused`.
    pub fn delete(self: *Locked) !bool {
        try self.mayChangeNow("delete");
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

    fn mayChangeNow(self: *Locked, comptime change: []const u8) !void {
        switch (check(self.dir.dir, self.name, self.rule)) {
            .missing => {},
            .accepted => |checked| checked.file.close(io_mod.getIo()),
            .refused => |why| return self.refuse(change, why),
            .unopened => |unopened| return self.refuse(change, unopened.why),
        }
    }

    fn refuse(self: *Locked, comptime change: []const u8, why: Refusal) error{CredentialFileRefused} {
        traceRefusal(self.place, why);
        debug_trace.logf("store", change ++ " skipped: fx leaves {s} as it is", .{self.place});
        return error.CredentialFileRefused;
    }

    pub fn release(self: *Locked) void {
        self.lock.release();
        self.* = undefined;
    }
};

const store_read = read;

/// Takes the lock on `name` in `dir`, which fx names `place`, waiting up to
/// `wait_ms` for another fx, then failing with `error.LockBusy`. `dir`,
/// `name`, and `place` must outlive the returned lock.
pub fn lock(dir: *io_mod.VerifiedDir, name: []const u8, place: []const u8, rule: Rule, lock_name: []const u8, wait_ms: u64) !Locked {
    return .{
        .dir = dir,
        .name = name,
        .place = place,
        .rule = rule,
        .lock = try io_mod.acquireTimedAdvisoryLock(dir, lock_name, wait_ms),
    };
}

/// Like `lock`, but stops waiting early with `error.Cancelled` once
/// `cancel_flag` is set (such as at a process-exit handover deadline).
pub fn lockCancellable(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    place: []const u8,
    rule: Rule,
    lock_name: []const u8,
    wait_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
) !Locked {
    return .{
        .dir = dir,
        .name = name,
        .place = place,
        .rule = rule,
        .lock = try io_mod.acquireTimedAdvisoryLockCancellable(dir, lock_name, wait_ms, cancel_flag),
    };
}

/// The facts of `name` in `dir` from its own stat, without following a
/// symlink, or null when there is none.
fn factsAt(dir: std.Io.Dir, name: []const u8) ?FileFacts {
    const stat = dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch return null;
    return .{
        .kind = stat.kind,
        .links = stat.nlink,
        .permission_bits = @intCast(stat.permissions.toMode() & 0o777),
        .owner = ownerAt(dir, name),
    };
}

/// The user that owns `name` in `dir`, without following a symlink.
fn ownerAt(dir: std.Io.Dir, name: []const u8) ?u32 {
    var name_buffer: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    const name_z = std.mem.printSentinel(&name_buffer, "{s}", .{name}, 0) catch return null;
    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var buf = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(dir.handle, name_z, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &buf);
        if (linux.errno(rc) != .SUCCESS) return null;
        return buf.uid;
    }
    if (comptime builtin.target.os.tag.isDarwin()) {
        var buf = std.mem.zeroes(std.c.Stat);
        if (std.c.fstatat(dir.handle, name_z, &buf, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
        return buf.uid;
    }
    return null;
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

test "a file is read when the user owns it or root does, and any owner's when fx runs as root" {
    for ([_]Rule{ .secret, .record }) |rule| {
        // fx runs as 501: its own file and root's are read, another user's is not.
        try std.testing.expectEqual(@as(?Refusal, null), refusal(with("owner", 501), rule, 501));
        try std.testing.expectEqual(@as(?Refusal, null), refusal(with("owner", 0), rule, 501));
        try std.testing.expectEqual(@as(?Refusal, .other_owner), refusal(with("owner", 502), rule, 501));
        // fx runs as root: every owner's file is read.
        for ([_]u32{ 0, 501, 502, 65534 }) |owner| {
            try std.testing.expectEqual(@as(?Refusal, null), refusal(with("owner", owner), rule, 0));
        }
    }
    try std.testing.expect(ownerTrusted(null, 501));
    try std.testing.expect(ownerTrusted(502, null));
}

test "a file fx accepts but cannot open belongs to another user, or its mode closes it" {
    try std.testing.expectEqual(Refusal.other_owner, notOpened(with("owner", 0), 501));
    try std.testing.expectEqual(Refusal.closed_to_owner, notOpened(with("permission_bits", 0o000), 501));
    try std.testing.expectEqual(Refusal.closed_to_owner, notOpened(with("owner", null), 501));
}

test "a save or delete changes only a missing file or one fx reads" {
    try std.testing.expect(mayChange(.missing));
    try std.testing.expect(mayChange(.read));
    try std.testing.expect(!mayChange(.refused));
    try std.testing.expect(!mayChange(.unreadable));
}

test "a place under the home folder is named with ~, and any other place in full" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("~/.fx/api-key", shortPlace(&buffer, "/home/example", "/home/example/.fx/api-key"));
    try std.testing.expectEqualStrings("~/.fx/api-key", shortPlace(&buffer, "/home/example/", "/home/example/.fx/api-key"));
    try std.testing.expectEqualStrings("/home/example-other/.fx/api-key", shortPlace(&buffer, "/home/example", "/home/example-other/.fx/api-key"));
    try std.testing.expectEqualStrings("/srv/fx/api-key", shortPlace(&buffer, "/home/example", "/srv/fx/api-key"));
    try std.testing.expectEqualStrings("/home/example", shortPlace(&buffer, "/home/example", "/home/example"));
    try std.testing.expectEqualStrings("/srv/fx/api-key", shortPlace(&buffer, null, "/srv/fx/api-key"));
    try std.testing.expectEqualStrings("/srv/fx/api-key", shortPlace(&buffer, "/", "/srv/fx/api-key"));

    try std.testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json", placeOf(&buffer, "/home/example", &.{ "mcp-credentials", "credentials-v3.json" }));
    try profile_paths.useFxHome("/srv/fx-profile", "/home/example");
    defer profile_paths.resetFxHomeForTest();
    const moved = placeOf(&buffer, "/home/example", &.{"token-pass.json"});
    // The place lives in the caller's buffer, not in placeOf's frame.
    try std.testing.expect(moved.ptr == &buffer);
    var clobber: [std.Io.Dir.max_path_bytes]u8 = @splat(0xaa);
    std.mem.doNotOptimizeAway(&clobber);
    try std.testing.expectEqualStrings("/srv/fx-profile/token-pass.json", moved);
    try profile_paths.useFxHome("/home/example/fx-profile", "/home/example");
    try std.testing.expectEqualStrings("~/fx-profile/gemini-api-key", placeOf(&buffer, "/home/example", &.{"gemini-api-key"}));
}

test "a directory, a fifo, or a symlink is refused before anything else" {
    for ([_]std.Io.File.Kind{ .directory, .named_pipe, .sym_link, .character_device, .unix_domain_socket }) |kind| {
        var facts = with("kind", kind);
        facts.links = 2;
        facts.permission_bits = 0o666;
        try std.testing.expectEqual(@as(?Refusal, .not_a_plain_file), refusal(facts, .secret, 501));
    }
}

test "each refusal names the file and the fix for its own cause, and never more than its place" {
    var buffer: [fix_text_bytes]u8 = undefined;
    const Case = struct { why: Refusal, fix: []const u8 };
    for ([_]Case{
        .{ .why = .not_a_plain_file, .fix = "/srv/fx/api-key is not a plain file, so fx does not read it. Replace it with the real file, then try again." },
        .{ .why = .other_links, .fix = "/srv/fx/api-key has another hard link, so fx does not read it. Remove the other link, then try again." },
        .{ .why = .open_to_others, .fix = "/srv/fx/api-key is open to other users, so fx does not read it. Run `chmod 600 /srv/fx/api-key`, then try again." },
        .{ .why = .other_owner, .fix = "/srv/fx/api-key belongs to another user, so fx does not read it. Run fx as that user, or remove the file if you do not need it." },
        .{ .why = .closed_to_owner, .fix = "fx cannot open /srv/fx/api-key. Run `chmod 600 /srv/fx/api-key`, then try again." },
    }) |case| {
        try std.testing.expectEqualStrings(case.fix, fixText(&buffer, "/srv/fx/api-key", case.why));
    }
    // Only an open mode is fixed by chmod; no text tells the person to save
    // the credential again.
    for (std.enums.values(Refusal)) |why| {
        const text = fixText(&buffer, "/srv/fx/api-key", why);
        try std.testing.expect(std.mem.find(u8, text, "save the credential again") == null);
        try std.testing.expectEqual(why == .open_to_others or why == .closed_to_owner, std.mem.find(u8, text, "chmod") != null);
    }
    // A place too long for the buffer still gives words, never a cut-off path.
    var small: [320]u8 = undefined;
    const long_place: [400]u8 = @splat('x');
    try std.testing.expect(std.mem.find(u8, fixText(&small, &long_place, .other_links), "xxxx") == null);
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
    try std.testing.expect((try read(alloc, dir.dir, "api-key", "~/.fx/api-key", .secret, 64)) == null);
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "api-key", .data = "fxsentinel-d4-store-1", .flags = .{ .permissions = .fromMode(0o600) } });
    const bytes = (try read(alloc, dir.dir, "api-key", "~/.fx/api-key", .secret, 64)).?;
    defer secret.zeroAndFree(alloc, bytes);
    try std.testing.expectEqualStrings("fxsentinel-d4-store-1", bytes);
    try std.testing.expectEqual(host.SecretStorePresence.present, presence(dir.dir, "api-key", "~/.fx/api-key", 64));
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
    try std.testing.expectError(error.CredentialFileRefused, read(alloc, dir.dir, "api-key", "~/.fx/api-key", .secret, 64));
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presence(dir.dir, "api-key", "~/.fx/api-key", 64));
    try std.testing.expectEqual(@as(?Refusal, .other_links), refusalNow(dir.dir, "api-key", .secret));
    try tmp.dir.deleteFile(io_mod.getIo(), "second-link");

    var file = try dir.dir.openFile(io_mod.getIo(), "api-key", .{});
    try file.setPermissions(io_mod.getIo(), .fromMode(0o644));
    file.close(io_mod.getIo());
    try std.testing.expectError(error.CredentialFileRefused, read(alloc, dir.dir, "api-key", "~/.fx/api-key", .secret, 64));
    try std.testing.expectEqual(@as(?Refusal, .open_to_others), refusalNow(dir.dir, "api-key", .secret));
    // A record that holds no secret is still read: others may only read it.
    const record = (try read(alloc, dir.dir, "api-key", "~/.fx/api-key", .record, 64)).?;
    secret.zeroAndFree(alloc, record);
    // A symlink or a folder in place of the file is never followed, and is
    // named as not a plain file.
    try std.testing.expectError(error.CredentialFileRefused, read(alloc, dir.dir, "link-to-key", "~/.fx/link-to-key", .secret, 64));
    try std.testing.expectEqual(@as(?Refusal, .not_a_plain_file), refusalNow(dir.dir, "link-to-key", .secret));
    try dir.dir.createDir(io_mod.getIo(), "folder", .default_dir);
    try std.testing.expectError(error.CredentialFileRefused, read(alloc, dir.dir, "folder", "~/.fx/folder", .secret, 64));
    try std.testing.expectEqual(Found.refused, found(dir.dir, "folder", .secret));
}

test "a save under the lock replaces a file fx reads private to the user, and delete removes it" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try testDir(&tmp);
    defer dir.close();
    const alloc = std.testing.allocator;
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "token-pass.json", .data = "old", .flags = .{ .permissions = .fromMode(0o644) } });
    var held = try lock(&dir, "token-pass.json", "~/.fx/token-pass.json", .record, "token-pass.lock", lock_wait_ms);
    try std.testing.expectEqual(Found.read, held.current());
    try held.save(alloc, "new");
    const stat = try dir.dir.statFile(io_mod.getIo(), "token-pass.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    const bytes = (try held.read(alloc, 64)).?;
    defer secret.zeroAndFree(alloc, bytes);
    try std.testing.expectEqualStrings("new", bytes);
    try std.testing.expect(try held.delete());
    try std.testing.expect(!try held.delete());
    held.release();
}

test "a save or delete leaves a file fx refused as it is" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try testDir(&tmp);
    defer dir.close();
    const alloc = std.testing.allocator;
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = "api-key", .data = "fxsentinel-f5001-kept", .flags = .{ .permissions = .fromMode(0o644) } });
    var held = try lock(&dir, "api-key", "~/.fx/api-key", .secret, "api-key.lock", lock_wait_ms);
    defer held.release();
    try std.testing.expectEqual(Found.refused, held.current());
    try std.testing.expectError(error.CredentialFileRefused, held.save(alloc, "fxsentinel-f5001-new"));
    try std.testing.expectError(error.CredentialFileRefused, held.delete());
    const kept = try dir.dir.readFileAlloc(io_mod.getIo(), "api-key", alloc, .limited(64));
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("fxsentinel-f5001-kept", kept);
    const stat = try dir.dir.statFile(io_mod.getIo(), "api-key", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}
