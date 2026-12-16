const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const secret = @import("secret.zig");
const store_file = @import("store.zig");

const Allocator = std.mem.Allocator;

pub const max_key_file_bytes: usize = 8 * 1024;
const key_lock_name = "gemini-api-key.lock";

fn usesKeychain() bool {
    if (comptime host_target.is_wasm) return false;
    if (comptime builtin.is_test) return false;
    return native_keychain.mayUseKeychain();
}

fn selectUsesKeychain(os_tag: std.Target.Os.Tag, disable_switch: ?[]const u8) bool {
    return native_keychain.mayUseKeychainFor(os_tag, disable_switch);
}

pub const keychain_label = "macOS Keychain";
const profile_label = "profile file";

/// Names the store that `save` writes to, for the success line.
pub fn backendLabel() []const u8 {
    return selectBackendLabel(usesKeychain());
}

fn selectBackendLabel(uses_keychain: bool) []const u8 {
    return if (uses_keychain) keychain_label else profile_label;
}

/// Lets the Keychain prompt for the key in its own process, so fx never holds
/// it. Returns false, without prompting, where `save` writes the profile file;
/// the caller then reads the key itself.
pub fn storeInteractive() host.SecretStoreWriteError!bool {
    if (comptime host_target.is_wasm) return false;
    if (!usesKeychain()) return false;
    native_keychain.storeGeminiApiKeyInteractive() catch |err| return writeFailed("keychain_interactive", err);
    return true;
}

pub fn presence() host.SecretStorePresence {
    if (comptime host_target.is_wasm) return .missing;
    if (usesKeychain()) {
        return native_keychain.geminiApiKeyPresence() catch .unavailable;
    }
    return presenceInProfile();
}

/// Caller owns the returned slice and must zero and free it with `secret.zeroAndFree`.
pub fn load(alloc: Allocator) host.SecretStoreLoadError!?[]u8 {
    if (comptime host_target.is_wasm) return null;
    if (usesKeychain()) {
        return native_keychain.loadGeminiApiKey(alloc) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.KeychainItemNotFound => null,
            else => error.StoredKeyUnreadable,
        };
    }
    return loadFromProfile(alloc);
}

pub fn save(alloc: Allocator, value: []const u8) host.SecretStoreWriteError!void {
    if (comptime host_target.is_wasm) return error.StoredKeyWriteFailed;
    // A pasted key often carries a newline or spaces; loads trim the same way,
    // so a key that is only whitespace would save but never load.
    const key = std.mem.trim(u8, value, " \t\r\n");
    if (key.len == 0 or key.len > max_key_file_bytes) return error.StoredKeyWriteFailed;
    if (usesKeychain()) {
        native_keychain.storeGeminiApiKey(key) catch |err| return switch (err) {
            error.KeychainValueUnsupported => writeUnsupported("keychain", err),
            else => writeFailed("keychain", err),
        };
        return;
    }
    return storeInProfile(alloc, key);
}

pub fn delete(alloc: Allocator) host.SecretStoreWriteError!bool {
    if (comptime host_target.is_wasm) return false;
    if (usesKeychain()) {
        return native_keychain.deleteGeminiApiKey(alloc) catch |err| return writeFailed("keychain_delete", err);
    }
    return deleteFromProfile();
}

fn presenceInProfile() host.SecretStorePresence {
    const home = io_mod.homeDir() orelse return .unavailable;
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch
        return .unavailable;
    defer home_dir.close(io_mod.getIo());
    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .follow_symlinks = false,
    }) catch |err| return if (err == error.FileNotFound) .missing else .unavailable;
    defer fx_dir.close(io_mod.getIo());
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var current = (store_file.open(fx_dir, profile_paths.gemini_api_key_file_name, keyPlace(&place_buffer), .secret) catch
        return .unavailable) orelse return .missing;
    defer current.file.close(io_mod.getIo());

    var read_buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &read_buf);
    var r = current.file.reader(io_mod.getIo(), &read_buf);
    var total_bytes: usize = 0;
    var has_non_whitespace = false;
    while (true) {
        var chunk: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &chunk);
        const n = r.interface.readSliceShort(&chunk) catch return .unavailable;
        total_bytes += n;
        if (total_bytes > max_key_file_bytes) return .unavailable;
        if (!has_non_whitespace and std.mem.trim(u8, chunk[0..n], " \t\r\n").len > 0) {
            has_non_whitespace = true;
        }
        if (n < chunk.len) break;
    }
    return if (has_non_whitespace) .present else .missing;
}

/// Where the profile file store keeps the key, as fx names it.
fn keyPlace(buffer: []u8) []const u8 {
    const home = io_mod.homeDir() orelse return profile_paths.gemini_api_key_file_name;
    return store_file.placeOf(buffer, home, &.{profile_paths.gemini_api_key_file_name});
}

/// Why fx does not read the Gemini key file in the profile, with its place
/// and the fix, or null when it reads it, there is none, or the key is not
/// kept in the profile. Written into `buffer`, at least
/// `store_file.fix_text_bytes`.
pub fn refusalText(buffer: []u8) ?[]const u8 {
    if (comptime host_target.is_wasm) return null;
    if (usesKeychain()) return null;
    const home = io_mod.homeDir() orelse return null;
    return store_file.refusalTextIn(buffer, home, profile_paths.gemini_api_key_file_name, .secret);
}

fn loadFromProfile(alloc: Allocator) host.SecretStoreLoadError!?[]u8 {
    const home = io_mod.homeDir() orelse {
        debug_trace.logf("gemini_api_key", "load failed step=home err=HomeNotSet", .{});
        return error.StoredKeyUnreadable;
    };
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
        debug_trace.logf("gemini_api_key", "load failed step=open_home err={t}", .{err});
        return error.StoredKeyUnreadable;
    };
    defer home_dir.close(io_mod.getIo());

    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            debug_trace.logf("gemini_api_key", "load failed step=open_profile err={t}", .{err});
            return error.StoredKeyUnreadable;
        },
    };
    defer fx_dir.close(io_mod.getIo());

    return loadFromDir(alloc, &fx_dir);
}

fn loadFromDir(alloc: Allocator, fx_dir: *std.Io.Dir) host.SecretStoreLoadError!?[]u8 {
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // The read buffer shrinks around the key, and is freed when the file is
    // too large. Its result comes straight from `alloc`.
    var wiping: secret.Wiping = .init(alloc);
    const bytes = (store_file.read(wiping.allocator(), fx_dir.*, profile_paths.gemini_api_key_file_name, keyPlace(&place_buffer), .secret, max_key_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CredentialFileRefused => {
            debug_trace.logf("gemini_api_key", "load failed step=permissions err=StoredKeyInsecure", .{});
            return error.StoredKeyInsecure;
        },
        else => {
            debug_trace.logf("gemini_api_key", "load failed step=read err={t}", .{err});
            return error.StoredKeyUnreadable;
        },
    }) orelse return null;
    var borrowed = false;
    defer if (!borrowed) secret.zeroAndFree(alloc, bytes);

    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len == bytes.len) {
        borrowed = true;
        return bytes;
    }
    return try alloc.dupe(u8, trimmed);
}

fn storeInProfile(alloc: Allocator, value: []const u8) host.SecretStoreWriteError!void {
    const home = io_mod.homeDir() orelse return writeFailed("home", error.HomeNotSet);
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
            return writeFailed("open_home", err);
        },
    };
    defer home_dir.close();

    var fx_dir = io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName()) catch |err| {
        return writeFailed("open_profile", err);
    };
    defer fx_dir.close();

    return storeInDir(alloc, &fx_dir, value);
}

fn storeInDir(alloc: Allocator, fx_dir: *io_mod.VerifiedDir, value: []const u8) host.SecretStoreWriteError!void {
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var held = store_file.lock(fx_dir, profile_paths.gemini_api_key_file_name, keyPlace(&place_buffer), .secret, key_lock_name, store_file.lock_wait_ms) catch |err| return writeFailed("lock", err);
    defer held.release();
    held.save(alloc, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return writeFailed("replace", err),
    };
}

fn deleteFromProfile() host.SecretStoreWriteError!bool {
    const home = io_mod.homeDir() orelse return writeFailed("home", error.HomeNotSet);
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return writeFailed("open_home", err),
        },
    };
    defer home_dir.close();

    var fx_dir = io_mod.VerifiedDir{
        .dir = home_dir.dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return writeFailed("open_profile", err),
        },
    };
    defer fx_dir.close();

    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var held = store_file.lock(&fx_dir, profile_paths.gemini_api_key_file_name, keyPlace(&place_buffer), .secret, key_lock_name, store_file.lock_wait_ms) catch |err| return writeFailed("lock", err);
    defer held.release();
    return held.delete() catch |err| writeFailed("delete", err);
}

fn writeFailed(step: []const u8, err: anyerror) host.SecretStoreWriteError {
    debug_trace.logf("gemini_api_key", "store failed step={s} err={s}", .{ step, @errorName(err) });
    return error.StoredKeyWriteFailed;
}

fn writeUnsupported(step: []const u8, err: anyerror) host.SecretStoreWriteError {
    debug_trace.logf("gemini_api_key", "store refused step={s} err={s}", .{ step, @errorName(err) });
    return error.StoredKeyUnsupportedForKeychain;
}

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestEnv {
        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();
        try self.map.put("FX_DISABLE_KEYCHAIN", "1");
        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

test "gemini key saves, loads, checks presence, and deletes with FX_DISABLE_KEYCHAIN=1" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    try std.testing.expectEqual(host.SecretStorePresence.missing, presence());
    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expect(!(try delete(alloc)));

    const written = "AIza-gemini-test-key";
    try save(alloc, written);

    try std.testing.expectEqual(host.SecretStorePresence.present, presence());
    const stat = try tmp.dir.statFile(std.testing.io, ".fx/" ++ profile_paths.gemini_api_key_file_name, .{});
    try std.testing.expect(stat.permissions.toMode() & 0o777 == 0o600);

    const read_back = (try load(alloc)) orelse return error.TestUnexpectedMissingGeminiKey;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings(written, read_back);

    try std.testing.expect(try delete(alloc));
    try std.testing.expectEqual(host.SecretStorePresence.missing, presence());
    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expect(!(try delete(alloc)));
}

test "gemini key file refusal stays distinguishable from absence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    try std.testing.expect((try load(alloc)) == null);

    try save(alloc, "AIza-gemini-secret-value");
    for ([_]std.posix.mode_t{ 0o640, 0o604, 0o644 }) |mode| {
        var file = try tmp.dir.openFile(std.testing.io, ".fx/" ++ profile_paths.gemini_api_key_file_name, .{ .mode = .read_write });
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(mode));
        file.close(std.testing.io);

        try std.testing.expectEqual(host.SecretStorePresence.unavailable, presence());
        try std.testing.expectError(error.StoredKeyInsecure, load(alloc));
    }

    // fx never deletes a file it refused: the person's fix decides.
    try std.testing.expectError(error.StoredKeyWriteFailed, delete(alloc));
    var file = try tmp.dir.openFile(std.testing.io, ".fx/" ++ profile_paths.gemini_api_key_file_name, .{ .mode = .read_write });
    try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o600));
    file.close(std.testing.io);
    try std.testing.expect(try delete(alloc));
    try std.testing.expect((try load(alloc)) == null);
}

test "gemini key save trims the key and refuses an empty or whitespace-only value" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    try save(alloc, "  hand-edited-gemini-key\n");
    const file_bytes = try tmp.dir.readFileAlloc(std.testing.io, ".fx/" ++ profile_paths.gemini_api_key_file_name, alloc, .limited(256));
    defer alloc.free(file_bytes);
    try std.testing.expectEqualStrings("hand-edited-gemini-key", file_bytes);

    try std.testing.expectError(error.StoredKeyWriteFailed, save(alloc, ""));
    try std.testing.expectError(error.StoredKeyWriteFailed, save(alloc, "   "));
    try std.testing.expectError(error.StoredKeyWriteFailed, save(alloc, "\n\n"));

    // A refused paste keeps the key that was already saved.
    const read_back = (try load(alloc)) orelse return error.TestUnexpectedMissingGeminiKey;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings("hand-edited-gemini-key", read_back);
}

test "gemini key backend selection uses keychain on macos only when enabled" {
    try std.testing.expect(selectUsesKeychain(.macos, null));
    try std.testing.expect(selectUsesKeychain(.macos, "0"));
    try std.testing.expect(!selectUsesKeychain(.macos, "1"));
    try std.testing.expect(!selectUsesKeychain(.macos, "true"));
    try std.testing.expect(!selectUsesKeychain(.linux, null));
    try std.testing.expect(!selectUsesKeychain(.linux, "1"));
}

test "gemini key backend label names the store that keeps the key" {
    try std.testing.expectEqualStrings("macOS Keychain", selectBackendLabel(true));
    try std.testing.expectEqualStrings("profile file", selectBackendLabel(false));
}

test "gemini key interactive store prompts only where save uses the Keychain" {
    // Test builds never use the Keychain, so this returns before any prompt.
    try std.testing.expect(!(try storeInteractive()));
}

test "gemini key presence treats whitespace-only and newline-only files as missing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    // `save` refuses these values, so write the file as a hand edit would.
    for ([_][]const u8{ "\n\n", "  \t \r\n " }) |blank| {
        try storeInProfile(alloc, blank);
        try std.testing.expectEqual(host.SecretStorePresence.missing, presence());
        try std.testing.expect((try load(alloc)) == null);
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "FXC-2597: gemini key presence reads each chunk edge exactly" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    const rel = try alloc.print(".fx/{s}", .{profile_paths.gemini_api_key_file_name});
    defer alloc.free(rel);
    const key = try alloc.alloc(u8, 257);
    defer alloc.free(key);
    @memset(key, 'k');

    const sizes = [_]usize{ 0, 255, 256, 257 };
    for (sizes) |size| {
        var file = try tmp.dir.createFile(std.testing.io, rel, .{
            .truncate = true,
            .permissions = std.Io.File.Permissions.fromMode(0o600),
        });
        try file.writeStreamingAll(std.testing.io, key[0..size]);
        file.close(std.testing.io);
        const expected: host.SecretStorePresence = if (size == 0) .missing else .present;
        try std.testing.expectEqual(expected, presence());
    }
}

test "gemini key presence and load refuse a fifo without blocking" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const fifo = try std.mem.printSentinel(&path_buf, "{s}/.fx/{s}", .{ home, profile_paths.gemini_api_key_file_name }, 0);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;

    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presence());
    // A FIFO is no plain file: refused, and named with its fix.
    try std.testing.expectError(error.StoredKeyInsecure, load(alloc));
}

test "gemini key accepts and loads an exact max_key_file_bytes 0600 key file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    const max_key = try alloc.alloc(u8, max_key_file_bytes);
    defer alloc.free(max_key);
    @memset(max_key, 'k');

    try save(alloc, max_key);
    try std.testing.expectEqual(host.SecretStorePresence.present, presence());

    const loaded = (try load(alloc)) orelse return error.TestUnexpectedMissingGeminiKey;
    defer secret.zeroAndFree(alloc, loaded);
    try std.testing.expectEqualStrings(max_key, loaded);

    const over_key = try alloc.alloc(u8, max_key_file_bytes + 1);
    defer alloc.free(over_key);
    @memset(over_key, 'x');
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ profile_paths.gemini_api_key_file_name,
        .data = over_key,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presence());
    try std.testing.expectError(error.StoredKeyUnreadable, load(alloc));
}

test "loading the Gemini key file gives back no block that held the key" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const needle = "AIzaSyfxsentinel0d7p2gemini0load0001";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = profile_paths.gemini_api_key_file_name,
        .data = needle ++ "\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var fx_dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer fx_dir.close(std.testing.io);

    var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    const loaded = (try loadFromDir(scan.allocator(), &fx_dir)) orelse return error.TestUnexpectedMissingGeminiKey;
    try std.testing.expectEqualStrings(needle, loaded);
    secret.zeroAndFree(scan.allocator(), loaded);
    try scan.expectWiped();
}

test "a gemini key file with another hard link is refused, and so is its presence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    try save(alloc, "fxsentinel-d4-4-linked-gemini");
    const key_path = ".fx/" ++ profile_paths.gemini_api_key_file_name;
    try std.Io.Dir.hardLink(tmp.dir, key_path, tmp.dir, "elsewhere", std.testing.io, .{});
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presence());
    try std.testing.expectError(error.StoredKeyInsecure, load(alloc));

    try tmp.dir.deleteFile(std.testing.io, "elsewhere");
    try std.testing.expectEqual(host.SecretStorePresence.present, presence());
    const loaded = (try load(alloc)) orelse return error.TestUnexpectedMissingGeminiKey;
    defer secret.zeroAndFree(alloc, loaded);
    try std.testing.expectEqualStrings("fxsentinel-d4-4-linked-gemini", loaded);
}

test "a gemini key an older fx saved, with no lock file yet, is deleted, and one with another hard link stays" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);
    const env = try TestEnv.install(alloc, home);
    defer env.deinit();

    const key_path = ".fx/" ++ profile_paths.gemini_api_key_file_name;
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = key_path, .data = "fxsentinel-d4-older-gemini\n", .flags = .{ .permissions = .fromMode(0o600) } });
    try std.Io.Dir.hardLink(tmp.dir, key_path, tmp.dir, "elsewhere", std.testing.io, .{});

    // fx never deletes a file it refused, and says why.
    try std.testing.expectError(error.StoredKeyWriteFailed, delete(alloc));
    var buffer: [store_file.fix_text_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("~/.fx/gemini-api-key has another hard link, so fx does not read it. Remove the other link, then try again.", refusalText(&buffer).?);
    _ = try tmp.dir.statFile(std.testing.io, key_path, .{});

    try tmp.dir.deleteFile(std.testing.io, "elsewhere");
    try std.testing.expect(try delete(alloc));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, key_path, .{}));
    try std.testing.expect(!(try delete(alloc)));
}

test "loading the Gemini key file gives back no block that still holds the key, also when the file is too large" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const key = "SECRET_MARK" ++ @as([max_key_file_bytes - 64]u8, @splat('k'));
    // A key as saved, and one with the spaces a hand edit leaves, which the
    // load trims into a copy.
    for ([_][]const u8{ key, "  " ++ key ++ "\n" }) |text| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = profile_paths.gemini_api_key_file_name, .data = text, .flags = .{ .permissions = .fromMode(0o600) } });
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        const loaded = (try loadFromDir(alloc, &tmp.dir)) orelse return error.TestUnexpectedMissingGeminiKey;
        try std.testing.expectEqualStrings(key, loaded);
        secret.zeroAndFree(alloc, loaded);
        try scan.expectWiped();
    }

    const over = key ++ @as([128]u8, @splat('k'));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = profile_paths.gemini_api_key_file_name, .data = over, .flags = .{ .permissions = .fromMode(0o600) } });
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    try std.testing.expectError(error.StoredKeyUnreadable, loadFromDir(scan.allocator(), &tmp.dir));
    try scan.expectWiped();
}
