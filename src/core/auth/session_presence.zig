const std = @import("std");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");

pub fn profileFile(
    file_name: []const u8,
    max_bytes: usize,
) host.SecretStorePresence {
    if (comptime host_target.is_wasm) return .missing;
    return profileFileFromHome(io_mod.homeDir(), file_name, max_bytes);
}

/// Returns whether the credential file exists after checking both write targets.
pub fn requireWritableProfileFile(file_name: []const u8, lock_name: []const u8) error{CredentialStorageUnavailable}!bool {
    if (comptime host_target.is_wasm) return false;
    const home = io_mod.homeDir() orelse return error.CredentialStorageUnavailable;
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch return error.CredentialStorageUnavailable;
    defer home_dir.close(io_mod.getIo());
    var profile_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| {
        if (err != error.FileNotFound) return error.CredentialStorageUnavailable;
        const stat = home_dir.stat(io_mod.getIo()) catch return error.CredentialStorageUnavailable;
        if (stat.permissions.toMode() & 0o200 == 0) return error.CredentialStorageUnavailable;
        return false;
    };
    defer profile_dir.close(io_mod.getIo());
    const exists = try requireWritableInDir(profile_dir, file_name);
    _ = try requireWritableInDir(profile_dir, lock_name);
    return exists;
}

/// Storage-origin errors must not be interpreted as OAuth AccessDenied.
pub fn storageError(file_name: []const u8, err: anyerror) error{ OutOfMemory, Cancelled, LockBusy, CredentialStorageUnavailable } {
    debug_trace.logf("auth", "credential storage operation failed file={s} err={t}", .{ file_name, err });
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        error.LockBusy => error.LockBusy,
        else => error.CredentialStorageUnavailable,
    };
}

/// Borrows the verified store directory; checks metadata without changing it.
pub fn requireWritableInDir(dir: std.Io.Dir, file_name: []const u8) error{CredentialStorageUnavailable}!bool {
    const dir_stat = dir.stat(io_mod.getIo()) catch return error.CredentialStorageUnavailable;
    if (dir_stat.permissions.toMode() & 0o200 == 0) return error.CredentialStorageUnavailable;
    const stat = dir.statFile(io_mod.getIo(), file_name, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.FileNotFound) return false;
        return error.CredentialStorageUnavailable;
    };
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o777 != 0o600) {
        return error.CredentialStorageUnavailable;
    }
    return true;
}

/// A login file as it is at its name now, with its metadata.
const CurrentFile = struct {
    file: std.Io.File,
    stat: std.Io.File.Stat,
};

const max_opens = 3;

/// Opens login file `name` in `dir` for reading, without following a link or
/// waiting for a writer when it's a fifo. Null when there's none. Another fx
/// that saves the login replaces the file, and one that signs out deletes it,
/// so a file opened just before has no links left; the name then holds the
/// new file, or none, and is opened again. The caller closes the file.
pub fn openCurrent(dir: std.Io.Dir, name: []const u8) !?CurrentFile {
    return openCurrentWith(dir, name, null);
}

/// `openCurrent`, with `between` run after each open and before its check,
/// as another fx's save or logout can.
fn openCurrentWith(dir: std.Io.Dir, name: []const u8, between: ?*const fn (std.Io.Dir, []const u8) void) !?CurrentFile {
    for (0..max_opens) |_| {
        var file = io_mod.openExistingReadOnlyRegularFile(dir, name, .no_follow) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (between) |run| run(dir, name);
        const stat = file.stat(io_mod.getIo()) catch |err| {
            file.close(io_mod.getIo());
            return err;
        };
        if (stat.nlink != 0) return .{ .file = file, .stat = stat };
        file.close(io_mod.getIo());
        debug_trace.logf("auth", "login file replaced or deleted after it was opened name={s}; opening it again", .{name});
    }
    return error.LoginFileKeptChanging;
}

fn profileFileFromHome(
    home_value: ?[]const u8,
    file_name: []const u8,
    max_bytes: usize,
) host.SecretStorePresence {
    const home = home_value orelse return .unavailable;
    var home_dir = std.Io.Dir.openDirAbsolute(
        io_mod.getIo(),
        profile_paths.rootParent(home),
        .{ .iterate = true },
    ) catch |err| return if (err == error.FileNotFound) .missing else .unavailable;
    defer home_dir.close(io_mod.getIo());

    var profile_dir = home_dir.openDir(
        io_mod.getIo(),
        profile_paths.rootName(),
        .{ .iterate = true, .follow_symlinks = false },
    ) catch |err| return if (err == error.FileNotFound) .missing else .unavailable;
    defer profile_dir.close(io_mod.getIo());

    var current = (openCurrent(profile_dir, file_name) catch return .unavailable) orelse return .missing;
    defer current.file.close(io_mod.getIo());

    const stat = current.stat;
    if (stat.kind != .file or
        stat.nlink != 1 or
        stat.permissions.toMode() & 0o077 != 0 or
        stat.size == 0 or
        stat.size > max_bytes)
    {
        return .unavailable;
    }
    return .present;
}

pub const Stamp = struct { home: u32 = 0, value: u32 = 0 };
var fx_retired_home: std.atomic.Value(u32) = .init(0);
var fx_retired_val: std.atomic.Value(u32) = .init(0);

fn openProfileDir(home: []const u8) ?std.Io.Dir {
    const io = io_mod.getIo();
    var parent = std.Io.Dir.openDirAbsolute(io, profile_paths.rootParent(home), .{}) catch return null;
    defer parent.close(io);
    return parent.openDir(io, profile_paths.rootName(), .{ .follow_symlinks = false }) catch null;
}

fn homeFingerprint(home: []const u8) u32 {
    return @as(u32, @truncate(std.hash.Wyhash.hash(std.hash.Wyhash.hash(1, profile_paths.rootParent(home)), profile_paths.rootName()))) | 1;
}

fn mixStat(h: *std.hash.Wyhash, st: std.Io.File.Stat) void {
    h.update(std.mem.asBytes(&[5]u64{ @backingInt(st.kind), @intCast(st.inode), @truncate(@as(u96, @bitCast(st.mtime.nanoseconds))), @truncate(@as(u96, @bitCast(st.ctime.nanoseconds))), st.size }));
}

fn mixEntry(h: *std.hash.Wyhash, dir: std.Io.Dir, name: []const u8) bool {
    const st = dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch return false;
    mixStat(h, st);
    return true;
}

fn retiredDigest(salt: [16]u8, token: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("fx-refresh-retired\x00");
    h.update(&salt);
    h.update(token);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Cross-process fingerprint of the auth profile (or `fx-refresh-retired` when `retired_only`).
pub noinline fn authStamp(is_fx: bool, retired_only: bool) Stamp {
    if (comptime host_target.is_wasm) return .{};
    const home = io_mod.homeDir() orelse return .{};
    const home_fp = homeFingerprint(home);
    var dir = openProfileDir(home) orelse return .{ .home = home_fp, .value = if (retired_only) 0 else home_fp };
    defer dir.close(io_mod.getIo());
    var h = std.hash.Wyhash.init(if (retired_only) 3 else home_fp);
    if (retired_only) return .{ .home = home_fp, .value = if (mixEntry(&h, dir, "fx-refresh-retired")) @as(u32, @truncate(h.final())) | 1 else 0 };
    if (dir.stat(io_mod.getIo())) |ds| h.update(std.mem.asBytes(&[1]u64{@intCast(ds.inode)})) else |_| h.update(&.{0});
    const files: []const []const u8 = if (is_fx) &.{ "auth-stamp", profile_paths.auth_file_name, "logins.json", "logins", "credentials" } else &.{ "auth-stamp", profile_paths.google_auth_file_name };
    for (files, 1..) |name, i| if (!mixEntry(&h, dir, name)) h.update(&.{@intCast(i)});
    return .{ .home = home_fp, .value = @truncate(h.final()) };
}

pub fn noteFxLoginVerified(s: Stamp) void {
    if (s.home == 0) return;
    fx_retired_val.store(s.value, .seq_cst);
    fx_retired_home.store(s.home, .seq_cst);
}

pub noinline fn fxLoginRetiredByRefresh(access_token: []const u8) bool {
    if (comptime host_target.is_wasm) return false;
    if (access_token.len == 0) return false;
    const home = fx_retired_home.load(.seq_cst);
    const val = fx_retired_val.load(.seq_cst);
    if (home == 0) return false;
    const home_dir = io_mod.homeDir() orelse return false;
    if (homeFingerprint(home_dir) != home) return false;
    const io = io_mod.getIo();
    var dir = openProfileDir(home_dir) orelse return false;
    defer dir.close(io);
    var current = (openCurrent(dir, "fx-refresh-retired") catch return false) orelse return false;
    defer current.file.close(io);
    var h = std.hash.Wyhash.init(3);
    mixStat(&h, current.stat);
    if ((@as(u32, @truncate(h.final())) | 1) == val) return false;
    if (current.stat.kind != .file or current.stat.nlink != 1 or current.stat.permissions.toMode() & 0o077 != 0 or current.stat.size != 48) return false;
    var buf: [48]u8 = undefined;
    if ((current.file.readPositionalAll(io, &buf, 0) catch return false) != buf.len) return false;
    return std.crypto.timing_safe.eql([32]u8, buf[16..48].*, retiredDigest(buf[0..16].*, access_token));
}

/// Best-effort marker update inside an existing profile dir; never creates it.
pub noinline fn bumpAuthStamp(retired_token: ?[]const u8) void {
    if (comptime host_target.is_wasm) return;
    const io = io_mod.getIo();
    var dir = openProfileDir(io_mod.homeDir() orelse return) orelse return;
    defer dir.close(io);
    const token = if (retired_token) |t| if (t.len > 0) t else null else null;
    // Missing file or read-only dir leaves retirement absent (fails closed).
    if (token == null) dir.deleteFile(io, "fx-refresh-retired") catch {};
    var payload: [48]u8 = undefined;
    if (token) |t| {
        io.random(payload[0..16]);
        payload[16..48].* = retiredDigest(payload[0..16].*, t);
    }
    for ([2]?[]const u8{ "auth-stamp", if (token != null) "fx-refresh-retired" else null }, 0..) |maybe, idx| {
        const name = maybe orelse continue;
        var raw: [8]u8 = undefined;
        io.random(&raw);
        var tmp: [23]u8 = undefined;
        tmp[0..7].* = ".stamp.".*;
        tmp[7..23].* = std.fmt.bytesToHex(raw, .lower);
        const data: []const u8 = if (idx == 0) &raw else &payload;
        dir.writeFile(io, .{ .sub_path = &tmp, .data = data, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } }) catch continue;
        dir.rename(&tmp, dir, name, io) catch dir.deleteFile(io, &tmp) catch {};
    }
}

test "a login file another fx replaces after this one opened it is opened again" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "old", .flags = .{ .permissions = .fromMode(0o600) } });
    // Another fx saves a new login over it, by rename, once.
    const Save = struct {
        var done = false;
        var failed: ?anyerror = null;
        fn run(dir: std.Io.Dir, name: []const u8) void {
            if (done) return;
            done = true;
            dir.writeFile(std.testing.io, .{ .sub_path = "auth.json.new", .data = "new", .flags = .{ .permissions = .fromMode(0o600) } }) catch |err| {
                failed = err;
                return;
            };
            dir.rename("auth.json.new", dir, name, std.testing.io) catch |err| {
                failed = err;
            };
        }
    };

    var current = (try openCurrentWith(tmp.dir, "auth.json", Save.run)).?;
    defer current.file.close(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), Save.failed);
    try std.testing.expect(Save.done);
    const bytes = try io_mod.readFileToEnd(std.testing.allocator, &current.file, 64);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("new", bytes);
}

test "a login file another fx deletes after this one opened it is none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "old", .flags = .{ .permissions = .fromMode(0o600) } });
    // Another fx signs out.
    const Logout = struct {
        var failed: ?anyerror = null;
        fn run(dir: std.Io.Dir, name: []const u8) void {
            dir.deleteFile(std.testing.io, name) catch |err| {
                failed = err;
            };
        }
    };

    try std.testing.expectEqual(@as(?CurrentFile, null), try openCurrentWith(tmp.dir, "auth.json", Logout.run));
    try std.testing.expectEqual(@as(?anyerror, null), Logout.failed);
}

test "a login file another fx replaces after every open is given up after the last open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "old", .flags = .{ .permissions = .fromMode(0o600) } });
    // Another fx saves a new login over it after each open.
    const Saves = struct {
        var count: usize = 0;
        var failed: ?anyerror = null;
        fn run(dir: std.Io.Dir, name: []const u8) void {
            count += 1;
            dir.writeFile(std.testing.io, .{ .sub_path = "auth.json.new", .data = "new", .flags = .{ .permissions = .fromMode(0o600) } }) catch |err| {
                failed = err;
                return;
            };
            dir.rename("auth.json.new", dir, name, std.testing.io) catch |err| {
                failed = err;
            };
        }
    };

    try std.testing.expectError(error.LoginFileKeptChanging, openCurrentWith(tmp.dir, "auth.json", Saves.run));
    try std.testing.expectEqual(@as(?anyerror, null), Saves.failed);
    try std.testing.expectEqual(@as(usize, max_opens), Saves.count);
}

test "missing native profile root is unavailable" {
    try std.testing.expectEqual(
        host.SecretStorePresence.unavailable,
        profileFileFromHome(null, "auth.json", 1024),
    );
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a private sign-in file is present, and a fifo in its place is unavailable without blocking" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    {
        var file = try tmp.dir.createFile(std.testing.io, ".fx/auth.json", .{
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try std.testing.expectEqual(host.SecretStorePresence.present, profileFileFromHome(home, "auth.json", 1024));

    // Opening a fifo for reading waits for a writer that never comes.
    try tmp.dir.deleteFile(std.testing.io, ".fx/auth.json");
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const fifo = try std.mem.printSentinel(&path_buf, "{s}/.fx/auth.json", .{home}, 0);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, profileFileFromHome(home, "auth.json", 1024));
}

test "credential write admission accepts missing files and rejects read-only targets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(!try requireWritableInDir(tmp.dir, "auth.json"));
    var file = try tmp.dir.createFile(std.testing.io, "auth.json", .{
        .read = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(std.testing.io);
    try std.testing.expect(try requireWritableInDir(tmp.dir, "auth.json"));
    defer file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o600)) catch {};
    for ([_]std.posix.mode_t{ 0o400, 0o200, 0o700 }) |mode| {
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(mode));
        try std.testing.expectError(error.CredentialStorageUnavailable, requireWritableInDir(tmp.dir, "auth.json"));
    }
}

test "authStamp and bumpAuthStamp track fx-refresh-retired without creating profile dir" {
    const t = std.testing;
    const alloc = t.allocator;
    const stored_login_testing = @import("stored_login_testing.zig");
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    defer {
        fx_retired_home.store(0, .seq_cst);
        fx_retired_val.store(0, .seq_cst);
    }
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    try t.expect(!fxLoginRetiredByRefresh(""));
    home.tmp.dir.deleteTree(t.io, ".fx") catch {};
    bumpAuthStamp("tok-a");
    try t.expectError(error.FileNotFound, home.tmp.dir.statFile(t.io, ".fx", .{}));
    try home.tmp.dir.createDir(t.io, ".fx", .fromMode(0o700));
    const s0 = authStamp(true, false);
    try home.tmp.dir.rename(".fx", home.tmp.dir, ".fx-old", t.io);
    defer home.tmp.dir.deleteTree(t.io, ".fx-old") catch {};
    try home.tmp.dir.createDir(t.io, ".fx", .fromMode(0o700));
    const s_new_dir = authStamp(true, false);
    try t.expect(s_new_dir.value != s0.value);
    const l0 = authStamp(true, true);
    try t.expectEqual(@as(u32, 0), l0.value);
    noteFxLoginVerified(l0);
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    bumpAuthStamp(null);
    try t.expect(authStamp(true, false).value != s_new_dir.value);
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    // Manual write + delete of auth.json never sets fx-refresh-retired.
    try home.tmp.dir.writeFile(t.io, .{ .sub_path = ".fx/auth.json", .data = "{}" });
    try home.tmp.dir.deleteFile(t.io, ".fx/auth.json");
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    // Retiring tok-b after tok-a logout never matches tok-a or empty token.
    const s1 = authStamp(true, false);
    bumpAuthStamp("tok-b");
    try t.expect(authStamp(true, false).value != s1.value);
    try t.expect(fxLoginRetiredByRefresh("tok-b"));
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    try t.expect(!fxLoginRetiredByRefresh(""));
    // Retiring the same token twice produces distinct salted 48-byte files without raw token bytes.
    var raw1: [48]u8 = undefined;
    var raw2: [48]u8 = undefined;
    {
        var f1 = try home.tmp.dir.openFile(t.io, ".fx/fx-refresh-retired", .{});
        defer f1.close(t.io);
        try t.expectEqual(@as(usize, 48), try f1.readPositionalAll(t.io, &raw1, 0));
    }
    try t.expect(std.mem.find(u8, &raw1, "tok-b") == null);
    bumpAuthStamp("tok-b");
    {
        var f2 = try home.tmp.dir.openFile(t.io, ".fx/fx-refresh-retired", .{});
        defer f2.close(t.io);
        try t.expectEqual(@as(usize, 48), try f2.readPositionalAll(t.io, &raw2, 0));
    }
    try t.expect(!std.mem.eql(u8, &raw1, &raw2));
    try t.expect(fxLoginRetiredByRefresh("tok-b"));
    // Corrupt digest byte fails closed.
    raw2[47] ^= 0xff;
    try home.tmp.dir.writeFile(t.io, .{ .sub_path = ".fx/fx-refresh-retired", .data = &raw2, .flags = .{ .permissions = .fromMode(0o600) } });
    try t.expect(!fxLoginRetiredByRefresh("tok-b"));
    // Wrong sizes fail closed.
    const short_bad: [47]u8 = @splat(0);
    const long_bad: [49]u8 = @splat(0);
    for ([_][]const u8{ "", "12345678", &short_bad, &long_bad }) |bad| {
        try home.tmp.dir.writeFile(t.io, .{ .sub_path = ".fx/fx-refresh-retired", .data = bad, .flags = .{ .permissions = .fromMode(0o600) } });
        try t.expect(!fxLoginRetiredByRefresh("tok-b"));
    }
    // Group-readable and symlink markers fail closed.
    if (comptime @import("builtin").target.os.tag != .windows) {
        try home.tmp.dir.writeFile(t.io, .{ .sub_path = ".fx/fx-refresh-retired", .data = &raw1, .flags = .{ .permissions = .fromMode(0o600) } });
        try t.expect(fxLoginRetiredByRefresh("tok-b"));
        {
            var f = try home.tmp.dir.openFile(t.io, ".fx/fx-refresh-retired", .{});
            defer f.close(t.io);
            try f.setPermissions(t.io, .fromMode(0o640));
        }
        try t.expect(!fxLoginRetiredByRefresh("tok-b"));
        try home.tmp.dir.writeFile(t.io, .{ .sub_path = ".fx/retired-target", .data = &raw1, .flags = .{ .permissions = .fromMode(0o600) } });
        try home.tmp.dir.deleteFile(t.io, ".fx/fx-refresh-retired");
        try home.tmp.dir.symLink(t.io, "retired-target", ".fx/fx-refresh-retired", .{});
        try t.expect(!fxLoginRetiredByRefresh("tok-b"));
        try home.tmp.dir.deleteFile(t.io, ".fx/fx-refresh-retired");
        try home.tmp.dir.deleteFile(t.io, ".fx/retired-target");
    }
    // Empty slice deletes fx-refresh-retired, just like null.
    bumpAuthStamp("tok-a");
    try t.expect(fxLoginRetiredByRefresh("tok-a"));
    bumpAuthStamp("");
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    try t.expectError(error.FileNotFound, home.tmp.dir.statFile(t.io, ".fx/fx-refresh-retired", .{}));
    // A subsequent change (save or explicit fx logout) clears fx-refresh-retired.
    bumpAuthStamp("tok-a");
    bumpAuthStamp(null);
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    try t.expectError(error.FileNotFound, home.tmp.dir.statFile(t.io, ".fx/fx-refresh-retired", .{}));
    // Re-verifying a login (new login) also resets the baseline.
    bumpAuthStamp("tok-a");
    try t.expect(fxLoginRetiredByRefresh("tok-a"));
    noteFxLoginVerified(authStamp(true, true));
    try t.expect(!fxLoginRetiredByRefresh("tok-a"));
    const s_fx = authStamp(true, false);
    const s_g = authStamp(false, false);
    for ([_][]const u8{ ".fx/history.jsonl", ".fx/auth.lock", ".fx/logins.lock", ".fx/google-auth.lock" }) |p| try home.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "x" });
    try t.expectEqual(s_fx.value, authStamp(true, false).value);
    try t.expectEqual(s_g.value, authStamp(false, false).value);
    for ([_][]const u8{ ".fx/auth.json", ".fx/logins.json" }) |p| {
        const before = authStamp(true, false);
        try home.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "{}" });
        try t.expect(authStamp(true, false).value != before.value);
    }
    try home.tmp.dir.writeFile(t.io, .{ .sub_path = ".fx/google-auth.json", .data = "{}" });
    try t.expect(authStamp(false, false).value != s_g.value);
}
