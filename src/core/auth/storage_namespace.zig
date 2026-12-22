//! Secret storage backend isolation.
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

/// Stack-backed wrapper around `isCustomFxHome` with a fast path when `FX_HOME`
/// is not active. Only macOS Keychain isolation consults it, so WASM and
/// `libfx_kernel` builds (`isWasm() or build_options.libfx_kernel`) short-circuit
/// without pulling in path resolution. Kept `noinline` so the 8 KiB scratch
/// buffer is not hoisted into callers.
pub noinline fn isCustomFxHomeStack() bool {
    if (comptime builtin.target.cpu.arch.isWasm() or build_options.libfx_kernel) return true;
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
    const disable_switch = io_mod.getenv("FX_DISABLE_KEYCHAIN");
    if (switchDisablesKeychain(disable_switch)) return .profile_file;
    return secretBackendFor(
        builtin.target.os.tag,
        disable_switch,
        isCustomFxHomeStack(),
    );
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
