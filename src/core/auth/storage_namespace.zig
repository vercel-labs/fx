//! Secret storage backend isolation and case-safe storage key encoding.
//!
//! When `FX_HOME` points outside the canonical `$HOME/.fx` profile directory
//! (or when `FX_HOME` is active without an explicit absolute `HOME`), secrets
//! stay in the isolated profile directory instead of sharing the host account's
//! macOS Keychain.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;

const fx_home_stack_scratch_bytes: usize = 8 * 1024;

const SecretBackend = enum {
    macos_keychain,
    profile_file,
};

/// Pure decision: whether a raw `FX_DISABLE_KEYCHAIN` value turns off Keychain use.
pub fn switchDisablesKeychain(env_value: ?[]const u8) bool {
    const value = env_value orelse return false;
    return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
}

/// Returns whether the active `FX_HOME` points to a custom profile location
/// distinct from canonical `$HOME/.fx`. Fails closed to `true` (forcing
/// `.profile_file`) when `HOME` is unset or relative, or when canonicalization
/// fails.
fn isCustomFxHome(alloc: Allocator) bool {
    const fx_home = profile_paths.fxHomeRaw() orelse return false;
    // Read `HOME` directly rather than `io_mod.homeDir()`, which falls back to
    // `FX_HOME`'s parent when `HOME` is unset and would otherwise misclassify
    // `FX_HOME=/tmp/foo/.fx` as the default profile. Never consult `pw_dir`.
    const env_home = io_mod.getenv("HOME") orelse return true;
    if (env_home.len == 0 or !std.Io.Dir.path.isAbsolute(env_home)) return true;
    const same = profile_paths.isSameAsDefaultFxHome(alloc, io_mod.getIo(), fx_home, env_home) catch
        // Fail closed to `.profile_file` so canonicalization errors never leak into Keychain.
        return true;
    return !same;
}

/// Stack-backed wrapper around `isCustomFxHome` with an inline fast path when
/// `FX_HOME` is not active. Only macOS Keychain isolation consults it, so WASM
/// and non-macOS `libfx` builds short-circuit without pulling in path resolution.
pub fn isCustomFxHomeStack() bool {
    if (comptime builtin.target.cpu.arch.isWasm() or build_options.libfx_kernel) return false;
    if (!profile_paths.fxHomeActive()) return false;
    var buf: [fx_home_stack_scratch_bytes]u8 = undefined;
    var fba: std.heap.BufferFirstAllocator = .init(&buf, std.heap.page_allocator);
    return isCustomFxHome(fba.allocator());
}

/// Pure backend selection for `os_tag`, `FX_DISABLE_KEYCHAIN`, and whether
/// `FX_HOME` targets a custom profile directory.
pub fn secretBackendFor(
    os_tag: std.Target.Os.Tag,
    disable_switch: ?[]const u8,
    custom_fx_home: bool,
) SecretBackend {
    if (os_tag == .macos and !switchDisablesKeychain(disable_switch) and !custom_fx_home) {
        return .macos_keychain;
    }
    return .profile_file;
}

/// Active secret backend for this process.
pub fn secretBackend() SecretBackend {
    if (comptime builtin.target.os.tag != .macos) return .profile_file;
    return secretBackendFor(
        builtin.target.os.tag,
        io_mod.getenv("FX_DISABLE_KEYCHAIN"),
        isCustomFxHomeStack(),
    );
}

/// Encodes storage keys so uppercase, oversized, or reserved-prefix keys cannot
/// collide on case-insensitive filesystems or exceed filename limits.
pub const StorageKey = struct {
    pub const max_plain_len: usize = 200;
    pub const encoded_prefix = "k2_";
    pub const encoded_len: usize = encoded_prefix.len + 64;

    pub fn hasEncodedPrefix(name: []const u8) bool {
        return std.mem.startsWith(u8, name, encoded_prefix);
    }

    pub fn needsEncoding(key: []const u8) bool {
        if (key.len == 0 or key.len > max_plain_len or hasEncodedPrefix(key)) return true;
        if (std.mem.eql(u8, key, ".") or std.mem.eql(u8, key, "..")) return true;
        for (key) |byte| {
            const allowed = (byte >= 'a' and byte <= 'z') or
                (byte >= '0' and byte <= '9') or
                byte == '.' or byte == '_' or byte == '-';
            if (!allowed) return true;
        }
        return false;
    }

    /// Writes `key` unchanged into `buf` when `!needsEncoding(key)`, otherwise
    /// writes `k2_<lowercase-sha256-hex>`. Returns the written slice of `buf`.
    pub fn encode(buf: []u8, key: []const u8) error{NoSpaceLeft}![]const u8 {
        if (!needsEncoding(key)) {
            if (buf.len < key.len) return error.NoSpaceLeft;
            @memcpy(buf[0..key.len], key);
            return buf[0..key.len];
        }
        if (buf.len < encoded_len) return error.NoSpaceLeft;
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        @memcpy(buf[0..encoded_prefix.len], encoded_prefix);
        @memcpy(buf[encoded_prefix.len..encoded_len], &hex);
        return buf[0..encoded_len];
    }
};

/// Returns whether two distinct strings differ only in ASCII letter case.
fn asciiCaseCollision(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b) and !std.mem.eql(u8, a, b);
}

test "secretBackendFor allows macOS Keychain only on default profile with switch off" {
    try std.testing.expectEqual(SecretBackend.macos_keychain, secretBackendFor(.macos, null, false));
    try std.testing.expectEqual(SecretBackend.macos_keychain, secretBackendFor(.macos, "0", false));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.macos, null, true));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.macos, "1", false));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.macos, "true", false));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.macos, "TRUE", false));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.linux, null, false));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.windows, null, false));
    try std.testing.expectEqual(SecretBackend.profile_file, secretBackendFor(.wasi, null, false));
}

test "StorageKey encodes uppercase, oversized, empty, and reserved-prefix keys without collision" {
    var buf_a: [StorageKey.max_plain_len]u8 = undefined;
    var buf_b: [StorageKey.max_plain_len]u8 = undefined;

    try std.testing.expect(!StorageKey.needsEncoding("user_ab-1.0"));
    try std.testing.expectEqualStrings("user_ab-1.0", try StorageKey.encode(&buf_a, "user_ab-1.0"));

    const at_limit: [StorageKey.max_plain_len]u8 = @splat('a');
    try std.testing.expect(!StorageKey.needsEncoding(&at_limit));
    try std.testing.expectEqualStrings(&at_limit, try StorageKey.encode(&buf_a, &at_limit));

    const over_limit: [StorageKey.max_plain_len + 1]u8 = @splat('a');
    try std.testing.expect(StorageKey.needsEncoding(&over_limit));
    const encoded_over = try StorageKey.encode(&buf_a, &over_limit);
    try std.testing.expectEqual(StorageKey.encoded_len, encoded_over.len);
    try std.testing.expect(StorageKey.hasEncodedPrefix(encoded_over));

    try std.testing.expect(StorageKey.needsEncoding("user_Ab"));
    const encoded_upper = try StorageKey.encode(&buf_a, "user_Ab");
    const encoded_lower = try StorageKey.encode(&buf_b, "user_ab");
    try std.testing.expect(StorageKey.hasEncodedPrefix(encoded_upper));
    try std.testing.expect(!std.ascii.eqlIgnoreCase(encoded_upper, encoded_lower));

    try std.testing.expect(StorageKey.needsEncoding("k2_foo"));
    const encoded_prefixed = try StorageKey.encode(&buf_a, "k2_foo");
    try std.testing.expectEqual(StorageKey.encoded_len, encoded_prefixed.len);
    try std.testing.expect(StorageKey.hasEncodedPrefix(encoded_prefixed));
    try std.testing.expect(!std.mem.eql(u8, "k2_foo", encoded_prefixed));

    try std.testing.expect(StorageKey.needsEncoding(""));
    const encoded_empty = try StorageKey.encode(&buf_a, "");
    try std.testing.expectEqual(StorageKey.encoded_len, encoded_empty.len);

    var tiny: [StorageKey.encoded_len - 1]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, StorageKey.encode(&tiny, "User_Ab"));
}

test "asciiCaseCollision matches only distinct strings equal modulo ASCII case" {
    try std.testing.expect(asciiCaseCollision("user_Ab", "user_ab"));
    try std.testing.expect(!asciiCaseCollision("user_ab", "user_ab"));
    try std.testing.expect(!asciiCaseCollision("user_a", "user_b"));
}

test "isCustomFxHome distinguishes default, symlinked default, custom, and unset HOME" {
    if (comptime builtin.target.os.tag == .wasi or builtin.target.os.tag == .windows) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    defer profile_paths.resetFxHomeForTest();
    profile_paths.resetFxHomeForTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    tmp.dir.symLink(io, "home/.fx", "link-fx", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const default_fx = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(default_fx);
    const link_fx = try std.Io.Dir.path.join(alloc, &.{ root, "link-fx" });
    defer alloc.free(link_fx);
    const custom_fx = try std.Io.Dir.path.join(alloc, &.{ root, "custom-profile" });
    defer alloc.free(custom_fx);

    try std.testing.expect(!isCustomFxHome(alloc));

    // With HOME unset, FX_HOME ending in `/.fx` still counts as custom.
    var empty_env = std.process.Environ.Map.init(alloc);
    defer empty_env.deinit();
    io_mod.setEnvironMap(&empty_env);
    defer io_mod.resetEnvironForTest();

    try profile_paths.useFxHome(default_fx, null);
    try std.testing.expect(isCustomFxHome(alloc));

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);

    try profile_paths.useFxHome(default_fx, home);
    try std.testing.expect(!isCustomFxHome(alloc));

    try profile_paths.useFxHome(link_fx, home);
    try std.testing.expect(!isCustomFxHome(alloc));

    try profile_paths.useFxHome(custom_fx, home);
    try std.testing.expect(isCustomFxHome(alloc));
}

fn fuzzStorageKeyInjective(_: void, smith: *std.testing.Smith) anyerror!void {
    var raw: [1024]u8 = undefined;
    const len: usize = @intCast(smith.slice(&raw));
    const data = raw[0..len];
    const split: usize = if (data.len <= 1) 0 else @as(usize, data[0]) % data.len;
    const payload = if (data.len == 0) data else data[1..];
    const cut = @min(split, payload.len);
    const key_a = payload[0..cut];
    const key_b = payload[cut..];

    var buf_a: [StorageKey.max_plain_len]u8 = undefined;
    var buf_a2: [StorageKey.max_plain_len]u8 = undefined;
    var buf_b: [StorageKey.max_plain_len]u8 = undefined;
    const enc_a = try StorageKey.encode(&buf_a, key_a);
    const enc_a2 = try StorageKey.encode(&buf_a2, key_a);
    const enc_b = try StorageKey.encode(&buf_b, key_b);

    try std.testing.expectEqualStrings(enc_a, enc_a2);
    for ([_][]const u8{ enc_a, enc_b }) |enc| {
        try std.testing.expect(enc.len > 0 and enc.len <= StorageKey.max_plain_len);
        try std.testing.expect(!std.mem.eql(u8, enc, ".") and !std.mem.eql(u8, enc, ".."));
        for (enc) |byte| {
            const ok = (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '.' or byte == '_' or byte == '-';
            try std.testing.expect(ok);
        }
    }
    if (!StorageKey.needsEncoding(key_a)) {
        try std.testing.expectEqualStrings(key_a, enc_a);
    } else {
        try std.testing.expectEqual(StorageKey.encoded_len, enc_a.len);
        try std.testing.expect(StorageKey.hasEncodedPrefix(enc_a));
    }
    if (!std.mem.eql(u8, key_a, key_b)) {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(enc_a, enc_b));
    }
}

test "storage_key_injective: StorageKey encoding is deterministic and collision-free on fuzzed keys" {
    try std.testing.fuzz({}, fuzzStorageKeyInjective, .{
        .corpus = &@import("fuzz_seed").slices(.{
            "",
            "\x07user_Abuser_ab",
            "\x06k2_fook2_bar",
            "\x01...",
            "\x04same_key",
        }),
    });
}
