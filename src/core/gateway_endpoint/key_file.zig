//! The gateway endpoint key file on disk, read from one descriptor. fx never
//! writes or deletes one: a person or a setup tool does. Only the front door,
//! `gateway_endpoint.zig`, uses this file.
//!
//! fx's shared opener reports every refusal with one error and looks the path
//! up twice (`io.openExistingRegularFileWithPolicy`), so the key has its own:
//! one `openat` with no-follow and non-blocking, then every check on that one
//! descriptor, in a fixed order, the first failure deciding.

const std = @import("std");
const builtin = @import("builtin");
const gateway_endpoint = @import("gateway_endpoint.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;
const LoadError = gateway_endpoint.LoadError;
const max_key_bytes = gateway_endpoint.max_key_bytes;

/// Native macOS and Linux. A WebAssembly build's transports are the JS host's
/// and are not routed, so it has no gateway endpoint at all.
pub const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

/// fx's folder, opened without following a link at its end. The
/// descriptor's owner closes it.
pub const Folder = struct {
    fd: std.c.fd_t,

    pub fn open(alloc: Allocator) !Folder {
        const home = io_mod.homeDir() orelse "";
        const parent = try alloc.dupeSentinel(u8, profile_paths.rootParent(home), 0);
        defer alloc.free(parent);
        const name = try alloc.dupeSentinel(u8, profile_paths.rootName(), 0);
        defer alloc.free(name);
        const parent_fd = std.c.open(parent, .{ .DIRECTORY = true, .CLOEXEC = true });
        if (parent_fd < 0) return error.FolderUnavailable;
        defer _ = std.c.close(parent_fd);
        return openAt(parent_fd, name);
    }

    pub fn openAt(parent_fd: std.c.fd_t, name: [*:0]const u8) !Folder {
        const fd = std.c.openat(parent_fd, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0));
        if (fd < 0) return error.FolderUnavailable;
        return .{ .fd = fd };
    }

    pub fn close(self: *Folder) void {
        _ = std.c.close(self.fd);
        self.* = undefined;
    }
};

/// What the access control list call said about a descriptor.
pub const Acl = enum { none, present, unreadable };

/// The facts the checks read about a descriptor. Tests supply the two an
/// ordinary user cannot arrange, the owner and the ACL call's result,
/// through `Probe`.
pub const Probe = struct {
    effective_uid: *const fn () u32 = realEffectiveUid,
    acl: *const fn (fd: std.c.fd_t) Acl = realAcl,
};

fn realEffectiveUid() u32 {
    return @intCast(std.c.geteuid());
}

const acl_type_extended: c_int = 0x00000100;
extern "c" fn acl_get_fd_np(fd: c_int, acl_type: c_int) ?*anyopaque;
extern "c" fn acl_free(obj: *anyopaque) c_int;

/// macOS keeps ACLs beside the mode bits: a 0600 file can still let everyone
/// read it. On Linux a POSIX ACL's grants are capped by the group bits, which
/// the mode check already holds at zero, so no call is made.
fn realAcl(fd: std.c.fd_t) Acl {
    if (comptime builtin.target.os.tag != .macos) return .none;
    if (acl_get_fd_np(fd, acl_type_extended)) |acl| {
        _ = acl_free(acl);
        return .present;
    }
    return if (std.c.errno(@as(c_int, -1)) == .NOENT) .none else .unreadable;
}

const Kind = enum { regular, directory, other };

/// One descriptor's facts, in the order the checks read them.
pub const Facts = struct {
    kind: Kind,
    nlink: u64,
    uid: u32,
    mode: u32,
    size: u64,
};

fn stat(fd: std.c.fd_t) ?Facts {
    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var native = std.mem.zeroes(linux.Statx);
        while (true) {
            switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &native))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return null,
            }
        }
        return factsOf(native.mode, native.nlink, native.uid, native.size);
    }
    var native = std.mem.zeroes(std.c.Stat);
    while (true) {
        switch (std.c.errno(std.c.fstat(fd, &native))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return null,
        }
    }
    return factsOf(native.mode, native.nlink, native.uid, native.size);
}

fn factsOf(mode: anytype, nlink: anytype, uid: anytype, size: anytype) Facts {
    const bits: u32 = @intCast(mode);
    return .{
        .kind = if (std.c.S.ISREG(bits)) .regular else if (std.c.S.ISDIR(bits)) .directory else .other,
        .nlink = @intCast(nlink),
        .uid = @intCast(uid),
        .mode = bits,
        .size = @intCast(size),
    };
}

/// The checks of one descriptor after `openat` succeeded. Pure.
pub fn check(facts: Facts, effective_uid: u32, acl: Acl) LoadError!void {
    if (facts.kind != .regular) return error.GatewayEndpointKeyFileNotRegular;
    if (facts.nlink != 1) return error.GatewayEndpointKeyFileLinked;
    if (facts.uid != effective_uid) return error.GatewayEndpointKeyFileNotOwned;
    if (facts.mode & 0o077 != 0) return error.GatewayEndpointKeyFileInsecure;
    switch (acl) {
        .none => {},
        .present => return error.GatewayEndpointKeyFileInsecure,
        .unreadable => return error.GatewayEndpointKeyFileUnreadable,
    }
    if (facts.size > max_key_bytes) return error.GatewayEndpointKeyFileTooLarge;
}

fn checkDescriptor(fd: std.c.fd_t, probe: Probe) LoadError!void {
    const observed = stat(fd) orelse return error.GatewayEndpointKeyFileUnreadable;
    const uid = probe.effective_uid();
    // The checks before the ACL first, so the ACL call runs only for a file
    // that passed the mode check; then the ACL, then the size.
    var before_acl = observed;
    before_acl.size = 0;
    try check(before_acl, uid, .none);
    return check(observed, uid, probe.acl(fd));
}

/// Reads the key `name` names in `folder`. The caller owns the key and
/// frees it with `secret.zeroAndFree`.
/// Opens `name` in `folder` the way the loader does and makes every check
/// that needs no read. The caller closes the descriptor.
fn openChecked(folder: Folder, name: []const u8, probe: Probe) LoadError!std.c.fd_t {
    var name_buf: [gateway_endpoint.max_key_file_name_bytes + 1]u8 = undefined;
    if (name.len >= name_buf.len) return error.GatewayEndpointKeyFileNameInvalid;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;
    const fd = std.c.openat(folder.fd, name_buf[0..name.len :0], .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return switch (std.c.errno(fd)) {
        .NOENT => error.GatewayEndpointKeyFileMissing,
        // A link in the last part, or a socket or device that this open refuses.
        .LOOP, .NXIO, .OPNOTSUPP, .ISDIR => error.GatewayEndpointKeyFileNotRegular,
        else => error.GatewayEndpointKeyFileUnreadable,
    };
    checkDescriptor(fd, probe) catch |err| {
        _ = std.c.close(fd);
        return err;
    };
    return fd;
}

/// The checks `load` makes before it reads: the file is there and passes
/// them. Reads no key byte, so a broken file costs no more than a stat.
pub fn checkPresent(folder: Folder, name: []const u8, probe: Probe) LoadError!void {
    const fd = try openChecked(folder, name, probe);
    _ = std.c.close(fd);
}

pub fn load(alloc: Allocator, folder: Folder, name: []const u8, probe: Probe) (Allocator.Error || LoadError)![]u8 {
    const fd = try openChecked(folder, name, probe);
    defer _ = std.c.close(fd);
    if (!clearNonblocking(fd)) return error.GatewayEndpointKeyFileUnreadable;

    var buf: [max_key_bytes + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var len: usize = 0;
    while (len < buf.len) {
        const n = std.c.read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0) switch (std.c.errno(n)) {
            .INTR => continue,
            else => return error.GatewayEndpointKeyFileUnreadable,
        };
        if (n == 0) break;
        len += @intCast(n);
    }
    if (len > max_key_bytes) return error.GatewayEndpointKeyFileTooLarge;
    const key = try gateway_endpoint.validateKey(buf[0..len]);
    return alloc.dupe(u8, key);
}

fn clearNonblocking(fd: std.c.fd_t) bool {
    const current = while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return false,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, current & ~nonblock);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return true,
            .INTR => continue,
            else => return false,
        }
    }
}

// ---------------------------------------------------------------------------
// Tests, against a temporary folder.

const testing = std.testing;
const secret = @import("../auth/secret.zig");

const TestFolder = struct {
    tmp: testing.TmpDir,
    folder: Folder,

    fn init() !TestFolder {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.setPermissions(testing.io, .fromMode(0o700));
        const fd = std.c.dup(tmp.dir.handle);
        if (fd < 0) return error.TestFolderUnavailable;
        return .{ .tmp = tmp, .folder = .{ .fd = fd } };
    }

    fn deinit(self: *TestFolder) void {
        self.folder.close();
        self.tmp.cleanup();
    }

    fn write(self: *TestFolder, name: []const u8, bytes: []const u8, mode: std.c.mode_t) !void {
        var file = try self.tmp.dir.createFile(testing.io, name, .{ .permissions = .fromMode(mode) });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, bytes);
        try file.setPermissions(testing.io, .fromMode(mode));
    }

    fn load(self: *TestFolder, name: []const u8, probe: Probe) (Allocator.Error || LoadError)![]u8 {
        return key_file_load(testing.allocator, self.folder, name, probe);
    }
};

const key_file_load = load;

fn noAcl(_: std.c.fd_t) Acl {
    return .none;
}
fn aclPresent(_: std.c.fd_t) Acl {
    return .present;
}
fn aclUnreadable(_: std.c.fd_t) Acl {
    return .unreadable;
}
fn otherUser() u32 {
    return realEffectiveUid() +% 1;
}

const plain: Probe = .{ .acl = noAcl };

test "a private key file loads, trimmed" {
    var folder = try TestFolder.init();
    defer folder.deinit();
    try folder.write("a.key", "vck_test\r\n", 0o600);
    const key = try folder.load("a.key", plain);
    defer secret.zeroAndFree(testing.allocator, key);
    try testing.expectEqualStrings("vck_test", key);
}

test "a key file others can read, link to or replace is refused with its own error" {
    var folder = try TestFolder.init();
    defer folder.deinit();
    for ([_]std.c.mode_t{ 0o640, 0o604, 0o644 }) |mode| {
        try folder.write("open.key", "vck_test", mode);
        try testing.expectError(error.GatewayEndpointKeyFileInsecure, folder.load("open.key", plain));
        try folder.tmp.dir.deleteFile(testing.io, "open.key");
    }
    try testing.expectError(error.GatewayEndpointKeyFileMissing, folder.load("missing.key", plain));

    try folder.write("target.key", "vck_test", 0o600);
    try folder.tmp.dir.symLink(testing.io, "target.key", "link.key", .{});
    try testing.expectError(error.GatewayEndpointKeyFileNotRegular, folder.load("link.key", plain));

    try folder.tmp.dir.createDir(testing.io, "folder.key", .fromMode(0o700));
    try testing.expectError(error.GatewayEndpointKeyFileNotRegular, folder.load("folder.key", plain));

    try folder.tmp.dir.hardLink("target.key", folder.tmp.dir, "hard.key", testing.io, .{});
    try testing.expectError(error.GatewayEndpointKeyFileLinked, folder.load("hard.key", plain));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a FIFO named as the key file is refused at once" {
    var folder = try TestFolder.init();
    defer folder.deinit();
    const dir = try folder.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.mem.concatWithSentinel(testing.allocator, u8, &.{ dir, "/pipe.key" }, 0);
    defer testing.allocator.free(path);
    if (mkfifo(path, 0o600) != 0) return error.SkipZigTest;
    try testing.expectError(error.GatewayEndpointKeyFileNotRegular, folder.load("pipe.key", plain));
}

test "a key file holds at most 8192 bytes and one key" {
    var folder = try TestFolder.init();
    defer folder.deinit();
    var exact: [max_key_bytes]u8 = @splat('k');
    try folder.write("exact.key", &exact, 0o600);
    const key = try folder.load("exact.key", plain);
    defer secret.zeroAndFree(testing.allocator, key);
    try testing.expectEqual(@as(usize, max_key_bytes), key.len);

    var over: [max_key_bytes + 1]u8 = @splat('k');
    try folder.write("over.key", &over, 0o600);
    try testing.expectError(error.GatewayEndpointKeyFileTooLarge, folder.load("over.key", plain));
    try folder.write("empty.key", "", 0o600);
    try testing.expectError(error.GatewayEndpointKeyFileEmpty, folder.load("empty.key", plain));
    try folder.write("two.key", "vck_a\nvck_b", 0o600);
    try testing.expectError(error.GatewayEndpointKeyFileMalformed, folder.load("two.key", plain));
}

test "the owner and the ACL call decide through the probe" {
    var folder = try TestFolder.init();
    defer folder.deinit();
    try folder.write("a.key", "vck_test", 0o600);
    try testing.expectError(error.GatewayEndpointKeyFileNotOwned, folder.load("a.key", .{ .effective_uid = otherUser, .acl = noAcl }));
    try testing.expectError(error.GatewayEndpointKeyFileInsecure, folder.load("a.key", .{ .acl = aclPresent }));
    try testing.expectError(error.GatewayEndpointKeyFileUnreadable, folder.load("a.key", .{ .acl = aclUnreadable }));
}

test "the checks run in order and the first failure decides" {
    const base: Facts = .{ .kind = .regular, .nlink = 1, .uid = 7, .mode = 0o100600, .size = 10 };
    try check(base, 7, .none);
    var facts = base;
    facts.kind = .other;
    facts.nlink = 2;
    try testing.expectError(error.GatewayEndpointKeyFileNotRegular, check(facts, 7, .present));
    facts = base;
    facts.nlink = 2;
    facts.mode = 0o100644;
    try testing.expectError(error.GatewayEndpointKeyFileLinked, check(facts, 7, .none));
    facts = base;
    facts.mode = 0o100644;
    try testing.expectError(error.GatewayEndpointKeyFileNotOwned, check(facts, 8, .none));
    try testing.expectError(error.GatewayEndpointKeyFileInsecure, check(facts, 7, .unreadable));
    facts = base;
    facts.size = max_key_bytes + 1;
    try testing.expectError(error.GatewayEndpointKeyFileUnreadable, check(facts, 7, .unreadable));
    try testing.expectError(error.GatewayEndpointKeyFileTooLarge, check(facts, 7, .none));
}

/// Gives everyone read access to `path` through an ACL entry, as `chmod +a`
/// does on macOS.
fn addReadAcl(path: []const u8) !bool {
    const result = std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "/bin/chmod", "+a", "everyone allow read", path } }) catch return false;
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

test "the real ACL call accepts a plain key file and refuses one others can read through an ACL" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    var folder = try TestFolder.init();
    defer folder.deinit();
    try folder.write("a.key", "vck_test", 0o600);
    const key = try folder.load("a.key", .{});
    secret.zeroAndFree(testing.allocator, key);

    const dir = try folder.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.mem.concat(testing.allocator, u8, &.{ dir, "/a.key" });
    defer testing.allocator.free(path);
    try testing.expect(try addReadAcl(path));
    try testing.expectError(error.GatewayEndpointKeyFileInsecure, folder.load("a.key", .{}));
}

test "an ACL on a key file decides before its size" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    var folder = try TestFolder.init();
    defer folder.deinit();
    var over: [max_key_bytes + 1]u8 = @splat('k');
    try folder.write("big.key", &over, 0o600);
    try testing.expectError(error.GatewayEndpointKeyFileInsecure, folder.load("big.key", .{ .acl = aclPresent }));
    try testing.expectError(error.GatewayEndpointKeyFileTooLarge, folder.load("big.key", plain));
}

test "checkPresent makes the loader's checks without reading the key" {
    var folder = try TestFolder.init();
    defer folder.deinit();
    try folder.write("a.key", "vck_test", 0o600);
    try checkPresent(folder.folder, "a.key", plain);
    try testing.expectError(error.GatewayEndpointKeyFileMissing, checkPresent(folder.folder, "b.key", plain));
    try folder.write("open.key", "vck_test", 0o644);
    try testing.expectError(error.GatewayEndpointKeyFileInsecure, checkPresent(folder.folder, "open.key", plain));
    // An empty file passes: emptiness is found by the read, when the source is chosen.
    try folder.write("empty.key", "", 0o600);
    try checkPresent(folder.folder, "empty.key", plain);
}
