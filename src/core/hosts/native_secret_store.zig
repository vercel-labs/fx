const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("host.zig");
const io_mod = @import("../shared/io.zig");
const keychain = @import("native_keychain.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const secret = @import("../auth/secret.zig");
const store_file = @import("../auth/store.zig");

const Allocator = std.mem.Allocator;

const keychain_label = "macOS Keychain";
const profile_label = "profile file";

/// Default backend label for this platform when Keychain is not switched off.
const backend_label = if (builtin.target.os.tag == .macos) keychain_label else profile_label;

const max_key_file_bytes: usize = 8 * 1024;
const api_key_lock_name = "api-key.lock";

const LoadError = host.SecretStoreLoadError;
const StoreError = host.SecretStoreWriteError;

pub const Backend = enum {
    macos_keychain,
    profile_file,
};

pub fn selectBackend(os_tag: std.Target.Os.Tag, disable_switch: ?[]const u8) Backend {
    return if (keychain.mayUseKeychainFor(os_tag, disable_switch)) .macos_keychain else .profile_file;
}

fn activeBackend() Backend {
    return selectBackend(builtin.target.os.tag, io_mod.getenv("FX_DISABLE_KEYCHAIN"));
}

fn labelForBackend(backend: Backend) []const u8 {
    return switch (backend) {
        .macos_keychain => keychain_label,
        .profile_file => profile_label,
    };
}

pub const provider: host.SecretStore = .{
    .backend_label = backend_label,
    .backend_label_fn = backendLabelCallback,
    .presence_fn = presenceCallback,
    .load_fn = loadCallback,
    .store_fn = storeCallback,
    .store_interactive_fn = storeInteractiveCallback,
};

/// Returns the stored key, or null when no key is stored. An error means the store
/// could not be read, which callers must keep distinct from absence.
fn load(alloc: Allocator) LoadError!?[]u8 {
    if (activeBackend() == .macos_keychain) {
        if (comptime builtin.target.os.tag == .macos) return loadFromKeychain(alloc);
    }
    return loadFromProfile(alloc);
}

fn store(alloc: Allocator, value: []const u8) StoreError!void {
    if (value.len == 0) return error.StoredKeyWriteFailed;
    if (activeBackend() == .macos_keychain) {
        if (comptime builtin.target.os.tag == .macos) {
            keychain.storeValue(value) catch |err| return switch (err) {
                error.KeychainValueUnsupported => writeUnsupported("keychain", err),
                else => writeFailed("keychain", err),
            };
            return;
        }
    }
    return storeInProfile(alloc, value);
}

/// Let the platform credential store own terminal input when it supports a
/// secure prompt, keeping plaintext out of the fx process.
fn storeInteractive() StoreError!bool {
    if (activeBackend() == .macos_keychain) {
        if (comptime builtin.target.os.tag == .macos) {
            keychain.storeInteractive() catch |err| return writeFailed("keychain_interactive", err);
            return true;
        }
    }
    return false;
}

fn backendLabelCallback(_: ?*anyopaque) []const u8 {
    return labelForBackend(activeBackend());
}

fn presenceCallback(_: ?*anyopaque) host.SecretStorePresence {
    if (activeBackend() == .macos_keychain) {
        if (comptime builtin.target.os.tag == .macos) {
            return keychain.contains() catch .unavailable;
        }
    }
    return presenceInProfile();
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
    return presenceInDir(fx_dir);
}

fn presenceInDir(fx_dir: std.Io.Dir) host.SecretStorePresence {
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // The same limit `loadFromDir` reads to, so a key it refuses is not present.
    return store_file.presence(fx_dir, profile_paths.api_key_file_name, keyPlace(&place_buffer), max_key_file_bytes);
}

/// Where the profile file store keeps the key, as fx names it.
fn keyPlace(buffer: []u8) []const u8 {
    const home = io_mod.homeDir() orelse return profile_paths.api_key_file_name;
    return store_file.placeOf(buffer, home, &.{profile_paths.api_key_file_name});
}

fn loadCallback(_: ?*anyopaque, alloc: Allocator) LoadError!?[]u8 {
    return load(alloc);
}

fn storeCallback(
    _: ?*anyopaque,
    alloc: Allocator,
    value: []const u8,
) StoreError!void {
    return store(alloc, value);
}

fn storeInteractiveCallback(_: ?*anyopaque) StoreError!bool {
    return storeInteractive();
}

fn loadFromKeychain(alloc: Allocator) LoadError!?[]u8 {
    return keychain.load(alloc) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.KeychainItemNotFound => null,
        else => error.StoredKeyUnreadable,
    };
}

fn loadFromProfile(alloc: Allocator) LoadError!?[]u8 {
    const home = io_mod.homeDir() orelse {
        debug_trace.logf("stored_key", "load failed step=home err=HomeNotSet", .{});
        return error.StoredKeyUnreadable;
    };
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
        debug_trace.logf("stored_key", "load failed step=open_home err={t}", .{err});
        return error.StoredKeyUnreadable;
    };
    defer home_dir.close(io_mod.getIo());

    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            debug_trace.logf("stored_key", "load failed step=open_profile err={t}", .{err});
            return error.StoredKeyUnreadable;
        },
    };
    defer fx_dir.close(io_mod.getIo());

    return loadFromDir(alloc, &fx_dir);
}

fn loadFromDir(alloc: Allocator, fx_dir: *std.Io.Dir) LoadError!?[]u8 {
    // `readFileToEnd` refuses a file of exactly its limit, so the limit is one
    // past the longest key. Its buffer can grow and shrink, and each block it
    // gives back holds the key. Its result comes straight from `alloc`.
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var wiping: secret.Wiping = .init(alloc);
    const bytes = (store_file.read(wiping.allocator(), fx_dir.*, profile_paths.api_key_file_name, keyPlace(&place_buffer), .secret, max_key_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CredentialFileRefused => {
            debug_trace.logf("stored_key", "load failed step=permissions err=StoredKeyInsecure", .{});
            return error.StoredKeyInsecure;
        },
        else => {
            debug_trace.logf("stored_key", "load failed step=read err={t}", .{err});
            return error.StoredKeyUnreadable;
        },
    }) orelse return null;
    var borrowed = false;
    defer if (!borrowed) secret.zeroAndFree(alloc, bytes);

    const trimmed = std.mem.trim(u8, bytes, "\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len == bytes.len) {
        borrowed = true;
        return bytes;
    }
    return try alloc.dupe(u8, trimmed);
}

fn storeInProfile(alloc: Allocator, value: []const u8) StoreError!void {
    if (value.len > max_key_file_bytes) return error.StoredKeyWriteFailed;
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

fn storeInDir(alloc: Allocator, fx_dir: *io_mod.VerifiedDir, value: []const u8) StoreError!void {
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var held = store_file.lock(fx_dir, profile_paths.api_key_file_name, keyPlace(&place_buffer), .secret, api_key_lock_name, store_file.lock_wait_ms) catch |err| return writeFailed("lock", err);
    defer held.release();
    held.save(alloc, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return writeFailed("replace", err),
    };
}

fn writeFailed(step: []const u8, err: anyerror) StoreError {
    debug_trace.logf("stored_key", "store failed step={s} err={s}", .{ step, @errorName(err) });
    return error.StoredKeyWriteFailed;
}

fn writeUnsupported(step: []const u8, err: anyerror) StoreError {
    debug_trace.logf("stored_key", "store refused step={s} err={s}", .{ step, @errorName(err) });
    return error.StoredKeyUnsupportedForKeychain;
}

test "stored key backend selection picks profile file when FX_DISABLE_KEYCHAIN is on" {
    try std.testing.expectEqual(Backend.macos_keychain, selectBackend(.macos, null));
    try std.testing.expectEqual(Backend.macos_keychain, selectBackend(.macos, "0"));
    try std.testing.expectEqual(Backend.profile_file, selectBackend(.macos, "1"));
    try std.testing.expectEqual(Backend.profile_file, selectBackend(.macos, "true"));
    try std.testing.expectEqual(Backend.profile_file, selectBackend(.linux, null));
    try std.testing.expectEqual(Backend.profile_file, selectBackend(.linux, "1"));
    try std.testing.expectEqualStrings("macOS Keychain", labelForBackend(.macos_keychain));
    try std.testing.expectEqualStrings("profile file", labelForBackend(.profile_file));

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    try std.testing.expectEqualStrings("profile file", provider.backendLabel());
}

test "profile file backend keeps its 8 KiB limit beyond the Keychain prompt limit" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const long_key: [keychain.max_prompt_value_bytes + 72]u8 = @splat('v');
    try provider.store(alloc, &long_key);
    const loaded = (try provider.load(alloc)) orelse return error.TestUnexpectedResult;
    defer secret.zeroAndFree(alloc, loaded);
    try std.testing.expectEqualStrings(&long_key, loaded);

    const too_big: [max_key_file_bytes + 1]u8 = @splat('v');
    try std.testing.expectError(error.StoredKeyWriteFailed, provider.store(alloc, &too_big));
}

test "stored key backend label names the platform store" {
    if (comptime builtin.target.os.tag == .macos) {
        try std.testing.expectEqualStrings("macOS Keychain", backend_label);
    } else {
        try std.testing.expectEqualStrings("profile file", backend_label);
    }
    try std.testing.expectEqualStrings(backend_label, provider.backend_label);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "stored key file refuses a fifo at once instead of blocking on it" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(root);

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const fifo = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ root, profile_paths.api_key_file_name }, 0);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;

    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presenceInDir(fx_dir.dir));
    // A FIFO is no plain file: refused, and named with its fix.
    try std.testing.expectError(error.StoredKeyInsecure, loadFromDir(alloc, &fx_dir.dir));
}

test "stored key file of exactly max_key_file_bytes is present and loads, and one byte more is refused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();

    const max_key = try alloc.alloc(u8, max_key_file_bytes);
    defer alloc.free(max_key);
    @memset(max_key, 'k');
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = profile_paths.api_key_file_name,
        .data = max_key,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectEqual(host.SecretStorePresence.present, presenceInDir(fx_dir.dir));
    const loaded = (try loadFromDir(alloc, &fx_dir.dir)) orelse return error.TestUnexpectedMissingStoredKey;
    defer secret.zeroAndFree(alloc, loaded);
    try std.testing.expectEqualStrings(max_key, loaded);

    const over_key = try alloc.alloc(u8, max_key_file_bytes + 1);
    defer alloc.free(over_key);
    @memset(over_key, 'x');
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = profile_paths.api_key_file_name,
        .data = over_key,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presenceInDir(fx_dir.dir));
    try std.testing.expectError(error.StoredKeyUnreadable, loadFromDir(alloc, &fx_dir.dir));
}

test "stored key file round-trips byte-identically at mode 0600" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();

    const written = "vt1-file-round-trip-value";
    try storeInDir(std.testing.allocator, &fx_dir, written);

    const stat = try tmp.dir.statFile(std.testing.io, profile_paths.api_key_file_name, .{});
    try std.testing.expect(stat.permissions.toMode() & 0o777 == 0o600);

    const read_back = (try loadFromDir(std.testing.allocator, &fx_dir.dir)) orelse
        return error.TestUnexpectedMissingStoredKey;
    defer secret.zeroAndFree(std.testing.allocator, read_back);
    try std.testing.expectEqualStrings(written, read_back);
}

test "stored key file refusal stays distinguishable from absence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();

    try std.testing.expect((try loadFromDir(std.testing.allocator, &fx_dir.dir)) == null);

    try storeInDir(std.testing.allocator, &fx_dir, "vt2-secret-value");
    for ([_]std.posix.mode_t{ 0o640, 0o604, 0o644 }) |mode| {
        var file = try tmp.dir.openFile(std.testing.io, profile_paths.api_key_file_name, .{ .mode = .read_write });
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(mode));
        file.close(std.testing.io);

        try std.testing.expectError(
            error.StoredKeyInsecure,
            loadFromDir(std.testing.allocator, &fx_dir.dir),
        );
    }

    try tmp.dir.deleteFile(std.testing.io, profile_paths.api_key_file_name);
    try std.testing.expect((try loadFromDir(std.testing.allocator, &fx_dir.dir)) == null);
}

test "stored key file tolerates a trailing newline and rejects an empty value" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();

    try storeInDir(std.testing.allocator, &fx_dir, "hand-edited-value\n");
    const read_back = (try loadFromDir(std.testing.allocator, &fx_dir.dir)) orelse
        return error.TestUnexpectedMissingStoredKey;
    defer secret.zeroAndFree(std.testing.allocator, read_back);
    try std.testing.expectEqualStrings("hand-edited-value", read_back);

    try storeInDir(std.testing.allocator, &fx_dir, "\n\n");
    try std.testing.expect((try loadFromDir(std.testing.allocator, &fx_dir.dir)) == null);

    try std.testing.expectError(error.StoredKeyWriteFailed, store(std.testing.allocator, ""));
}

test "stored key round-trips through ~/.fx/api-key at 0600 when FX_DISABLE_KEYCHAIN=1" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(home);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("FX_DISABLE_KEYCHAIN", "1");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    try std.testing.expectEqual(host.SecretStorePresence.missing, provider.presence());
    try std.testing.expect((try provider.load(alloc)) == null);
    try std.testing.expect(!try provider.storeInteractive());

    const sentinel = "fxsentinel-k1-roundtrip";
    try provider.store(alloc, sentinel);

    const stat = try tmp.dir.statFile(std.testing.io, ".fx/" ++ profile_paths.api_key_file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    try std.testing.expectEqual(host.SecretStorePresence.present, provider.presence());

    const loaded = (try provider.load(alloc)) orelse return error.TestUnexpectedMissingStoredKey;
    defer secret.zeroAndFree(alloc, loaded);
    try std.testing.expectEqualStrings(sentinel, loaded);
}

test "loading the stored key file gives back no block that held the key" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const needle = "vck_fxsentinel0d7p2stored0load0001";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();
    try storeInDir(std.testing.allocator, &fx_dir, needle ++ "\n");

    var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    const loaded = (try loadFromDir(scan.allocator(), &fx_dir.dir)) orelse return error.TestUnexpectedMissingStoredKey;
    try std.testing.expectEqualStrings(needle, loaded);
    secret.zeroAndFree(scan.allocator(), loaded);
    try scan.expectWiped();
}

test "a stored key file with another hard link is refused, and so is its presence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();

    try storeInDir(alloc, &fx_dir, "fxsentinel-d4-2-linked-key");
    try std.Io.Dir.hardLink(tmp.dir, profile_paths.api_key_file_name, tmp.dir, "elsewhere", std.testing.io, .{});
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presenceInDir(fx_dir.dir));
    try std.testing.expectError(error.StoredKeyInsecure, loadFromDir(alloc, &fx_dir.dir));

    // With the other link gone the key reads again.
    try tmp.dir.deleteFile(std.testing.io, "elsewhere");
    try std.testing.expectEqual(host.SecretStorePresence.present, presenceInDir(fx_dir.dir));
    const loaded = (try loadFromDir(alloc, &fx_dir.dir)) orelse return error.TestUnexpectedMissingStoredKey;
    defer secret.zeroAndFree(alloc, loaded);
    try std.testing.expectEqualStrings("fxsentinel-d4-2-linked-key", loaded);
}

test "a stored key file open to others is not present either" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx_dir = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer fx_dir.close();
    try storeInDir(std.testing.allocator, &fx_dir, "fxsentinel-d4-2b-open-key");
    var file = try tmp.dir.openFile(std.testing.io, profile_paths.api_key_file_name, .{ .mode = .read_write });
    try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o644));
    file.close(std.testing.io);
    try std.testing.expectEqual(host.SecretStorePresence.unavailable, presenceInDir(fx_dir.dir));
}
