const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const bounded_process = @import("../shared/bounded_process.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("host.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const select_watch = @import("../shared/select_watch.zig");
const secret = @import("../auth/secret.zig");
const storage_namespace = @import("../auth/storage_namespace.zig");
const text_utils = @import("../shared/text_utils.zig");

/// Every Keychain child starts through a `KeychainChild`, which holds the
/// listed wait for a Keychain child on the input loop
/// (`input_loop_guard.KnownWait.keychain_child`, N964) from `begin` to
/// `end`: the start, which reports itself, and on the store path the
/// cancel of the write and wait it gives up on (`group_cancel`). A start
/// takes a begun `KeychainChild`, and the test "every Keychain child starts
/// through KeychainChild" refuses a process door call anywhere else in this
/// file, so no Keychain child starts outside the listed wait.
const KeychainChild = struct {
    scope: input_loop_guard.KnownWaitScope,

    fn begin() KeychainChild {
        return .{ .scope = input_loop_guard.beginKnownWait(.keychain_child, &.{ .process_run, .process_run_child, .process_spawn, .group_cancel }) };
    }

    fn end(self: KeychainChild) void {
        self.scope.end();
    }

    fn spawn(_: *const KeychainChild, options: std.process.SpawnOptions) process_group.SpawnError!process_group.Spawned {
        var started = options;
        started.argv = childArgv(options.argv);
        return process_group.spawn(io_mod.getIo(), started, .{});
    }

    fn runChild(_: *const KeychainChild, alloc: std.mem.Allocator, options: std.process.RunOptions) (std.process.RunError || error{TooManyChildren})!std.process.RunResult {
        var started = options;
        started.argv = childArgv(options.argv);
        return process_group.runChild(alloc, io_mod.getIo(), started);
    }

    fn boundedRun(_: *const KeychainChild, alloc: std.mem.Allocator, options: bounded_process.Options) bounded_process.Outcome {
        var started = options;
        started.argv = childArgv(options.argv);
        return bounded_process.run(alloc, io_mod.getIo(), started);
    }
};

/// Tests only: the child every Keychain call starts in place of `security`
/// or `osascript`. While it is set, the platform check passes, so a test on
/// any platform runs the store, read, and delete paths without the real
/// Keychain.
var test_child_argv: if (builtin.is_test) ?[]const []const u8 else void = if (builtin.is_test) null else {};

fn childArgv(argv: []const []const u8) []const []const u8 {
    if (comptime builtin.is_test) {
        if (test_child_argv) |fake| return fake;
    }
    return argv;
}

const err_sec_success: i32 = 0;
const err_sec_user_canceled: i32 = -128;
const err_sec_auth_failed: i32 = -25293;
const err_sec_no_such_keychain: i32 = -25294;
const err_sec_item_not_found: i32 = -25300;
const err_sec_interaction_not_allowed: i32 = -25308;
const err_sec_decode: i32 = -26275;
/// Distinct exit code emitted by `mcp_keychain_script` on `errSecItemNotFound`
/// so a missing item stays distinct from a present 0-byte item.
const mcp_item_not_found_exit_code: u8 = 44;
const security_framework_path = "/System/Library/Frameworks/Security.framework/Security";

const FindGenericPasswordFn = *const fn (
    keychain_or_array: ?*const anyopaque,
    service_name_length: u32,
    service_name: [*]const u8,
    account_name_length: u32,
    account_name: [*]const u8,
    password_length: ?*u32,
    password_data: ?*?*anyopaque,
    item_ref: ?*?*anyopaque,
) callconv(.c) i32;

const service_name = "FX_AI_GATEWAY_API_KEY";
const gemini_api_key_service_name = "FX_GEMINI_API_KEY";
/// The sign-in credentials the MCP engine hands fx to keep, a different format.
/// Not `FX_MCP_OAUTH_CREDENTIALS_V2`: fx builds that still run read and
/// rewrite that item (`mcp_host/credentials.zig` says why).
pub const mcp_host_credentials_service_name = "FX_MCP_OAUTH_CREDENTIALS_V3";
const oauth_session_service_name = "FX_OAUTH_SESSION_V1";
const google_session_service_name = "FX_GOOGLE_SESSION_V1";
/// The fx login's sign-outs that its issuer did not confirm, kept to revoke
/// later (`auth/pending_revocation.zig`).
const oauth_pending_revocations_service_name = "FX_OAUTH_PENDING_REVOCATIONS_V1";
/// Google logins' sign-outs that Google did not confirm, kept the same way.
const google_pending_revocations_service_name = "FX_GOOGLE_PENDING_REVOCATIONS_V1";
/// MCP logins' sign-outs that their server did not confirm, kept the same way.
const mcp_pending_revocations_service_name = "FX_MCP_PENDING_REVOCATIONS_V1";

/// Backing store for a resolved account name. Must outlive any argv built from it.
const AccountBuffer = [256]u8;

const passwd_scratch_bytes = 2048;
const max_mcp_credentials_bytes: usize = 1024 * 1024;
const max_oauth_session_bytes: usize = 64 * 1024;
const max_google_session_bytes: usize = 256 * 1024;
/// `pending_revocation.max_record_bytes`.
const max_oauth_pending_revocations_bytes: usize = 256 * 1024;
/// How long one Keychain call may take, in milliseconds; leased locks held
/// across Keychain calls allow each call this much (`shared/leased_lock.zig`).
pub const keychain_call_ms: i64 = 10_000;
const delete_timeout_ms: u64 = @intCast(keychain_call_ms);
const store_timeout_ms: i64 = 15_000;
const keychain_process_timeout: std.Io.Timeout = .{
    .duration = .{
        .raw = .{ .nanoseconds = keychain_call_ms * std.time.ns_per_ms },
        .clock = .awake,
    },
};
const store_process_timeout: std.Io.Timeout = .{
    .duration = .{
        .raw = .{ .nanoseconds = store_timeout_ms * std.time.ns_per_ms },
        .clock = .awake,
    },
};

/// Largest value `security add-generic-password -w` accepts via its prompt.
/// Apple `SecurityTool/macOS/keychain_add.c` calls `getpass(3)`, and Apple
/// `Libc/gen/FreeBSD/readpassphrase.c` allocates `_PASSWORD_LEN + 1` bytes
/// (`128 + 1` in macOS `<pwd.h>`), keeping at most 128 bytes before NUL and
/// stopping at CR or LF.
pub const max_prompt_value_bytes: usize = 128;
/// Largest stored API key read back from a Keychain item, matching the 8 KiB
/// profile-file cap in `native_secret_store` and `gemini_api_key`.
pub const max_stored_key_bytes: usize = 8 * 1024;
/// Largest stdout accepted from `security find-generic-password -w`: the
/// largest stored value plus its trailing newline.
const max_key_reply_bytes: usize = max_stored_key_bytes + 2;
const max_key_stderr_bytes: usize = 4 * 1024;

pub const Error = error{
    Cancelled,
    UnsupportedPlatform,
    KeychainDisabled,
    KeychainValueUnsupported,
    KeychainReadTimedOut,
    KeychainReplyTooLarge,
    UserNotSet,
    KeychainItemNotFound,
    KeychainReadFailed,
    KeychainWriteFailed,
    KeychainDeleteFailed,
};

const test_keychain_path_env = "FX_TEST_KEYCHAIN_PATH";

fn containsControlByte(value: []const u8) bool {
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

/// Pure check for the `security add-generic-password -w` prompt transport:
/// empty values fail the write, while values longer than `max_prompt_value_bytes`
/// or containing ASCII control bytes (`< 0x20` or `0x7f`) are refused before
/// any process starts.
fn validatePromptValue(value: []const u8) Error!void {
    if (value.len == 0) return error.KeychainWriteFailed;
    if (value.len > max_prompt_value_bytes) return error.KeychainValueUnsupported;
    if (containsControlByte(value)) return error.KeychainValueUnsupported;
}

/// Pure check for `FX_TEST_KEYCHAIN_PATH`: trims surrounding ASCII whitespace,
/// returns `null` when absent or empty, requires an absolute path (so it
/// cannot begin with `-` and be parsed as a `/usr/bin/security` flag), rejects
/// `..` traversal segments, and rejects any ASCII control byte (`< 0x20` or
/// `0x7f`).
fn parseTestKeychainPath(raw: ?[]const u8) Error!?[]const u8 {
    const value = raw orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed[0] != '/') return error.KeychainValueUnsupported;
    if (containsControlByte(trimmed)) return error.KeychainValueUnsupported;
    var it = std.mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return error.KeychainValueUnsupported;
    }
    return trimmed;
}

fn testKeychainPath() Error!?[]const u8 {
    return parseTestKeychainPath(io_mod.getenv(test_keychain_path_env));
}

fn Argv(comptime cap: usize) type {
    return struct {
        items: [cap][]const u8 = undefined,
        len: usize = 0,

        fn init(base: []const []const u8, extra: ?[]const u8) @This() {
            var argv: @This() = .{};
            std.debug.assert(base.len + @intFromBool(extra != null) <= cap);
            @memcpy(argv.items[0..base.len], base);
            argv.len = base.len;
            if (extra) |arg| {
                argv.items[argv.len] = arg;
                argv.len += 1;
            }
            return argv;
        }

        fn initWithOperand(base: []const []const u8, operand: ?[]const u8) @This() {
            var argv: @This() = .{};
            std.debug.assert(base.len + (if (operand != null) @as(usize, 2) else 0) <= cap);
            @memcpy(argv.items[0..base.len], base);
            argv.len = base.len;
            if (operand) |arg| {
                argv.items[argv.len] = "--";
                argv.items[argv.len + 1] = arg;
                argv.len += 2;
            }
            return argv;
        }

        fn slice(self: *const @This()) []const []const u8 {
            return self.items[0..self.len];
        }
    };
}

/// Pure decision: whether a raw `FX_DISABLE_KEYCHAIN` value turns off Keychain use.
fn switchDisablesKeychain(env_value: ?[]const u8) bool {
    return storage_namespace.switchDisablesKeychain(env_value);
}

/// Pure decision: whether the macOS Keychain may be used for `os_tag`,
/// `FX_DISABLE_KEYCHAIN` value `disable_switch`, and `custom_fx_home`.
pub fn mayUseKeychainForNamespace(
    os_tag: std.Target.Os.Tag,
    disable_switch: ?[]const u8,
    custom_fx_home: bool,
) bool {
    return storage_namespace.secretBackendFor(os_tag, disable_switch, custom_fx_home) == .macos_keychain;
}

/// Pure decision: whether the macOS Keychain may be used for `os_tag` and
/// `FX_DISABLE_KEYCHAIN` value `disable_switch` on the default profile.
pub fn mayUseKeychainFor(os_tag: std.Target.Os.Tag, disable_switch: ?[]const u8) bool {
    return mayUseKeychainForNamespace(os_tag, disable_switch, false);
}

/// Whether this process may use the macOS Keychain.
pub fn mayUseKeychain() bool {
    return storage_namespace.secretBackend() == .macos_keychain;
}

fn requireKeychainAllowed() Error!void {
    if (comptime builtin.is_test) {
        if (test_child_argv != null) return;
    }
    if (mayUseKeychain()) return;
    if (switchDisablesKeychain(io_mod.getenv("FX_DISABLE_KEYCHAIN")) or storage_namespace.isCustomFxHomeStack()) {
        return error.KeychainDisabled;
    }
    return error.UnsupportedPlatform;
}

fn effectiveServiceName(comptime prod_name: []const u8) []const u8 {
    if (comptime !builtin.is_test) return prod_name;
    if (comptime std.mem.eql(u8, prod_name, service_name) or std.mem.eql(u8, prod_name, gemini_api_key_service_name)) {
        return test_service_name;
    }
    return test_mcp_service;
}

pub fn userDefaultKeychainAvailable(alloc: std.mem.Allocator) Error!bool {
    return userDefaultKeychainAvailableControlled(alloc, null);
}

fn userDefaultKeychainAvailableCancellable(
    alloc: std.mem.Allocator,
    cancel_flag: *const std.atomic.Value(bool),
) Error!bool {
    return userDefaultKeychainAvailableControlled(alloc, cancel_flag);
}

fn userDefaultKeychainAvailableControlled(
    alloc: std.mem.Allocator,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!bool {
    try requireKeychainAllowed();
    return userDefaultKeychainAvailableForCommand(
        alloc,
        &.{ "/usr/bin/security", "default-keychain", "-d", "user" },
        cancel_flag,
    );
}

fn userDefaultKeychainAvailableForCommand(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!bool {
    const result = runMcpKeychainProcess(
        alloc,
        argv,
        cancel_flag,
        .limited(4096),
    ) catch |err| {
        const mapped = mapMcpReadError(err);
        debug_trace.logf("keychain", "availability failed step=spawn err={s}", .{@errorName(mapped)});
        return mapped;
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    switch (result.term) {
        .exited => |code| {
            if (code == 0) return true;
            debug_trace.logf("keychain", "availability unavailable exit_code={d}", .{code});
            return false;
        },
        else => {},
    }
    debug_trace.logf("keychain", "availability failed step=default term={t}", .{result.term});
    return error.KeychainReadFailed;
}

/// Returns a slice borrowing `buf`. `USER` stays authoritative when set, because it
/// is the only way to target a non-login account. ACP clients launched by GUI editors
/// inherit a thinner environment than a shell, so the operating system supplies the
/// account when `USER` is absent instead of failing the read.
fn accountName(buf: *AccountBuffer) Error![]const u8 {
    if (io_mod.getenv("USER")) |user| {
        if (user.len > 0 and user.len <= buf.len) {
            @memcpy(buf[0..user.len], user);
            return buf[0..user.len];
        }
    }
    if (osAccountName(buf)) |name| {
        debug_trace.logf("keychain", "account resolved from os; step=env unavailable", .{});
        return name;
    }
    debug_trace.logf("keychain", "account failed step=resolve err=UserNotSet", .{});
    return error.UserNotSet;
}

fn osAccountName(buf: *AccountBuffer) ?[]const u8 {
    if (comptime builtin.target.os.tag == .macos) return posixAccountName(buf);
    return null;
}

fn posixAccountName(buf: *AccountBuffer) ?[]const u8 {
    var entry: std.c.passwd = undefined;
    var scratch: [passwd_scratch_bytes]u8 = undefined;
    var found: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(std.c.getuid(), &entry, &scratch, scratch.len, &found) != 0) return null;

    const record = found orelse return null;
    const name_ptr = record.name orelse return null;
    const name = std.mem.span(name_ptr);
    if (name.len == 0 or name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

pub fn load(alloc: std.mem.Allocator) !?[]u8 {
    return loadFromService(alloc, effectiveServiceName(service_name));
}

/// Caller owns the returned slice and must zero and free it via `secret.zeroAndFree`.
pub fn loadGeminiApiKey(alloc: std.mem.Allocator) !?[]u8 {
    return loadFromService(alloc, effectiveServiceName(gemini_api_key_service_name));
}

/// Checks Keychain metadata only. It never asks Security.framework for the
/// secret value and never spawns the `security` command-line tool.
pub fn contains() Error!host.SecretStorePresence {
    return containsService(effectiveServiceName(service_name));
}

pub fn geminiApiKeyPresence() Error!host.SecretStorePresence {
    return containsService(effectiveServiceName(gemini_api_key_service_name));
}

pub fn oauthSessionPresence() Error!host.SecretStorePresence {
    return containsService(effectiveServiceName(oauth_session_service_name));
}

pub fn googleSessionPresence() Error!host.SecretStorePresence {
    return containsService(effectiveServiceName(google_session_service_name));
}

fn securityStatusReason(status: i32) []const u8 {
    return switch (status) {
        err_sec_success => "ok",
        err_sec_item_not_found => "item_not_found",
        err_sec_user_canceled => "user_canceled",
        err_sec_auth_failed => "auth_failed",
        err_sec_no_such_keychain => "no_such_keychain",
        err_sec_interaction_not_allowed => "interaction_not_allowed",
        err_sec_decode => "decode_failed",
        else => "unknown",
    };
}

fn mapSecurityStatus(status: i32) Error {
    return switch (status) {
        err_sec_item_not_found => error.KeychainItemNotFound,
        err_sec_user_canceled => error.Cancelled,
        err_sec_auth_failed,
        err_sec_no_such_keychain,
        err_sec_interaction_not_allowed,
        err_sec_decode,
        => error.KeychainReadFailed,
        else => error.KeychainReadFailed,
    };
}

fn mapPresenceStatus(status: i32) Error!host.SecretStorePresence {
    if (status == err_sec_success) return .present;
    if (status == err_sec_item_not_found) return .missing;
    debug_trace.logf("keychain", "presence failed status={d} reason={s}", .{ status, securityStatusReason(status) });
    return mapSecurityStatus(status);
}

fn mapMcpReadError(err: anyerror) Error {
    return switch (err) {
        error.Cancelled => error.Cancelled,
        error.Timeout => error.KeychainReadTimedOut,
        error.StreamTooLong => error.KeychainReplyTooLarge,
        else => error.KeychainReadFailed,
    };
}

fn parseScriptStatus(stderr: []const u8) ?i32 {
    const marker = "keychain status=";
    const start = (std.mem.find(u8, stderr, marker) orelse return null) + marker.len;
    if (start >= stderr.len) return null;
    var end = start;
    if (stderr[end] == '-') end += 1;
    const digits_start = end;
    while (end < stderr.len and std.ascii.isDigit(stderr[end])) : (end += 1) {}
    if (end == digits_start) return null;
    return std.fmt.parseInt(i32, stderr[start..end], 10) catch null;
}

fn containsService(service: []const u8) Error!host.SecretStorePresence {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag != .macos) return error.UnsupportedPlatform;
    if (service.len == 0 or service.len > max_login_entry_service_bytes) {
        return error.KeychainReadFailed;
    }
    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const service_len = std.math.cast(u32, service.len) orelse
        return error.KeychainReadFailed;
    const account_len = std.math.cast(u32, account.len) orelse
        return error.KeychainReadFailed;
    var security = std.DynLib.open(security_framework_path) catch |err| {
        debug_trace.logf("keychain", "presence failed step=open err={s}", .{@errorName(err)});
        return error.KeychainReadFailed;
    };
    defer security.close();
    const find_generic_password = security.lookup(
        FindGenericPasswordFn,
        "SecKeychainFindGenericPassword",
    ) orelse {
        debug_trace.logf("keychain", "presence failed step=lookup", .{});
        return error.KeychainReadFailed;
    };
    // Single synchronous metadata-only lookup (no detached thread, no retries,
    // and null output pointers so Security.framework allocates no secret data).
    const status = find_generic_password(
        null,
        service_len,
        service.ptr,
        account_len,
        account.ptr,
        null,
        null,
        null,
    );
    return mapPresenceStatus(status);
}

pub fn loadOAuthSession(alloc: std.mem.Allocator) !?[]u8 {
    return loadMcpValueMacControlled(alloc, effectiveServiceName(oauth_session_service_name), null);
}

pub fn loadGoogleSession(alloc: std.mem.Allocator) Error!?[]u8 {
    return loadMcpValueMacControlled(alloc, effectiveServiceName(google_session_service_name), null);
}

fn loadServiceArgv(account: []const u8, service: []const u8, keychain_path: ?[]const u8) Argv(9) {
    return Argv(9).initWithOperand(&.{ "/usr/bin/security", "find-generic-password", "-a", account, "-s", service, "-w" }, keychain_path);
}

fn loadFromService(alloc: std.mem.Allocator, service: []const u8) !?[]u8 {
    try requireKeychainAllowed();

    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = loadServiceArgv(account, service, try testKeychainPath());
    return loadFromChild(alloc, argv.slice());
}

/// Runs `argv`, a Keychain read that prints the secret, and returns its
/// output without the trailing newline. Enforces `keychain_call_ms` and
/// `max_key_reply_bytes` via `bounded_process.run`. The caller owns the result
/// and frees it with `secret.zeroAndFree` and `alloc`. Public for
/// `native_keychain_reply_tests.zig`, which runs a fake child in its place.
pub fn loadFromChild(alloc: std.mem.Allocator, argv: []const []const u8) !?[]u8 {
    return loadFromChildWithTimeout(alloc, argv, @intCast(keychain_call_ms));
}

/// Same as `loadFromChild` with an explicit timeout in milliseconds so tests
/// can exercise the deadline without waiting the full `keychain_call_ms`.
pub fn loadFromChildWithTimeout(alloc: std.mem.Allocator, argv: []const []const u8, timeout_ms: u64) !?[]u8 {
    // The reply buffer grows by realloc as the child prints, and on timeout or
    // output-cap refusal it is freed unread, so every block goes through an
    // allocator that wipes what it releases. Its blocks come straight from `alloc`.
    var wiping: secret.Wiping = .init(alloc);
    const keychain = KeychainChild.begin();
    const outcome = keychain.boundedRun(wiping.allocator(), .{
        .argv = argv,
        .stdout_limit = max_key_reply_bytes,
        .stderr_limit = max_key_stderr_bytes,
        .timeout_ms = timeout_ms,
        .scrub_abandoned_stdout = true,
    });
    keychain.end();
    const result = switch (outcome) {
        .finished => |finished| finished catch |err| switch (err) {
            error.Timeout => {
                debug_trace.logf("keychain", "load failed step=read err=KeychainReadTimedOut", .{});
                return error.KeychainReadTimedOut;
            },
            error.StreamTooLong => {
                debug_trace.logf("keychain", "load failed step=read err=KeychainReplyTooLarge", .{});
                return error.KeychainReplyTooLarge;
            },
            else => {
                debug_trace.logf("keychain", "load failed step=spawn err={s}", .{@errorName(err)});
                return error.KeychainReadFailed;
            },
        },
        .cancelled => return error.Cancelled,
        .unavailable => |err| {
            debug_trace.logf("keychain", "load failed step=spawn err={s}", .{@errorName(err)});
            return error.KeychainReadFailed;
        },
    };
    defer secret.zeroAndFree(alloc, result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        secret.zeroAndFree(alloc, result.stdout);
        if (std.mem.find(u8, result.stderr, "could not be found") != null) {
            debug_trace.logf("keychain", "load failed step=lookup err=KeychainItemNotFound", .{});
            return error.KeychainItemNotFound;
        }
        debug_trace.logf("keychain", "load failed step=lookup err=KeychainReadFailed", .{});
        return error.KeychainReadFailed;
    }

    const trimmed = std.mem.trim(u8, result.stdout, "\r\n");
    if (trimmed.len == 0) {
        secret.zeroAndFree(alloc, result.stdout);
        return null;
    }
    if (trimmed.len > max_stored_key_bytes) {
        secret.zeroAndFree(alloc, result.stdout);
        debug_trace.logf("keychain", "load failed step=read err=KeychainReplyTooLarge", .{});
        return error.KeychainReplyTooLarge;
    }
    if (trimmed.len == result.stdout.len) return result.stdout;

    defer secret.zeroAndFree(alloc, result.stdout);
    return try alloc.dupe(u8, trimmed);
}

fn storeArgv(account: []const u8) [8][]const u8 {
    return .{ "/usr/bin/security", "add-generic-password", "-a", account, "-s", effectiveServiceName(service_name), "-U", "-w" };
}

const store_value_script =
    \\log_user 0
    \\set timeout 10
    \\fconfigure stdin -translation binary -encoding binary
    \\set account_length [gets stdin]
    \\set service_length [gets stdin]
    \\set secret_length [gets stdin]
    \\set account [read stdin $account_length]
    \\set service [read stdin $service_length]
    \\set secret [read stdin $secret_length]
    \\spawn -noecho /usr/bin/security add-generic-password -a $account -s $service -U -w
    \\expect {
    \\    -exact "password data for new item:" {}
    \\    timeout { exit 124 }
    \\    eof { exit 1 }
    \\}
    \\send -- "$secret\r"
    \\expect {
    \\    -exact "retype password for new item:" {}
    \\    timeout { exit 124 }
    \\    eof { exit 1 }
    \\}
    \\send -- "$secret\r"
    \\expect {
    \\    eof {}
    \\    timeout { exit 124 }
    \\}
    \\set result [wait]
    \\if {![string is integer -strict [lindex $result 3]]} { exit 1 }
    \\exit [lindex $result 3]
;

// `security add-generic-password -w` uses a 128-byte interactive buffer. MCP's
// aggregate credential store is larger, so use the native Security API through
// the stable system osascript host. Account and service are non-secret argv;
// credential bytes travel only through stdin/stdout.
const mcp_keychain_script =
    \\ObjC.import("Security");
    \\ObjC.import("Foundation");
    \\const object = (value) => ObjC.castRefToObject(value);
    \\function openKeychain(path) {
    \\    const ref = Ref();
    \\    const status = $.SecKeychainOpen(path, ref);
    \\    if (status !== 0) failed(status);
    \\    return object(ref[0]);
    \\}
    \\function query(account, service, keychain) {
    \\    const value = $.NSMutableDictionary.alloc.init;
    \\    value.setObjectForKey(object($.kSecClassGenericPassword), object($.kSecClass));
    \\    value.setObjectForKey($(account), object($.kSecAttrAccount));
    \\    value.setObjectForKey($(service), object($.kSecAttrService));
    \\    if (keychain) {
    \\        value.setObjectForKey($.NSArray.arrayWithObject(keychain), object($.kSecMatchSearchList));
    \\    }
    \\    return value;
    \\}
    \\function failed(status) {
    \\    throw new Error("keychain status=" + status);
    \\}
    \\function run(argv) {
    \\    const operation = argv[0];
    \\    const keychainPath = argv.length > 3 ? argv[3] : "";
    \\    const keychain = keychainPath.length > 0 ? openKeychain(keychainPath) : null;
    \\    const value = query(argv[1], argv[2], keychain);
    \\    if (operation === "load") {
    \\        value.setObjectForKey($.NSNumber.numberWithBool(true), object($.kSecReturnData));
    \\        value.setObjectForKey(object($.kSecMatchLimitOne), object($.kSecMatchLimit));
    \\        const result = Ref();
    \\        const status = $.SecItemCopyMatching(value, result);
    \\        if (status === -25300) {
    \\            ObjC.import("stdlib");
    \\            $.exit(44);
    \\        }
    \\        if (status !== 0) failed(status);
    \\        const data = ObjC.castRefToObject(result[0]);
    \\        if (data && data.length > 0) {
    \\            $.NSFileHandle.fileHandleWithStandardOutput.writeData(data);
    \\        }
    \\        return;
    \\    }
    \\    if (operation === "store") {
    \\        const secret = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
    \\        if (secret.length === 0) failed(-50);
    \\        const update = $.NSMutableDictionary.alloc.init;
    \\        update.setObjectForKey(secret, object($.kSecValueData));
    \\        const updateStatus = $.SecItemUpdate(value, update);
    \\        if (updateStatus === 0) return;
    \\        if (updateStatus !== -25300) failed(updateStatus);
    \\        if (keychain) {
    \\            value.removeObjectForKey(object($.kSecMatchSearchList));
    \\            value.setObjectForKey(keychain, object($.kSecUseKeychain));
    \\        }
    \\        value.setObjectForKey(secret, object($.kSecValueData));
    \\        const addStatus = $.SecItemAdd(value, null);
    \\        if (addStatus !== 0) failed(addStatus);
    \\        return;
    \\    }
    \\    if (operation === "delete") {
    \\        const status = $.SecItemDelete(value);
    \\        if (status === 0) return "1";
    \\        if (status === -25300) return "0";
    \\        failed(status);
    \\    }
    \\    failed(-50);
    \\}
;

fn storeValueArgv() [3][]const u8 {
    return .{ "/usr/bin/expect", "-c", store_value_script };
}

/// The returned argv borrows `account_buf`, which must outlive it.
/// macOS `security add-generic-password` uses `getopt` option `w:`, so any
/// argument after `-w` is treated as the password rather than a keychain path
/// and would write to the default keychain; refuse interactive prompts while
/// `FX_TEST_KEYCHAIN_PATH` is set.
fn storeInteractiveArgv(account_buf: *AccountBuffer) Error![8][]const u8 {
    try requireKeychainAllowed();
    if ((try testKeychainPath()) != null) return error.KeychainValueUnsupported;
    return storeArgv(try accountName(account_buf));
}

pub fn storeInteractive() Error!void {
    try requireKeychainAllowed();

    // Let macOS prompt for the secret; do not put it in argv.
    var account_buf: AccountBuffer = undefined;
    return runInteractiveStore(try storeInteractiveArgv(&account_buf));
}

/// The Gemini API key item, prompted the same way as `storeInteractive`.
pub fn storeGeminiApiKeyInteractive() Error!void {
    try requireKeychainAllowed();
    if ((try testKeychainPath()) != null) return error.KeychainValueUnsupported;

    var account_buf: AccountBuffer = undefined;
    return runInteractiveStore(geminiStoreArgv(try accountName(&account_buf)));
}

fn geminiStoreArgv(account: []const u8) [8][]const u8 {
    return .{ "/usr/bin/security", "add-generic-password", "-a", account, "-s", effectiveServiceName(gemini_api_key_service_name), "-U", "-w" };
}

fn runInteractiveStore(argv: [8][]const u8) Error!void {
    const keychain = KeychainChild.begin();
    defer keychain.end();
    const spawned = keychain.spawn(.{
        .argv = &argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| return writeFailed("interactive_spawn", err);
    var child = spawned.child;
    defer process_group.release(spawned.slot);
    const term = child.wait(io_mod.getIo()) catch |err| return writeFailed("interactive_wait", err);
    if (term != .exited or term.exited != 0) return writeFailedTerm("interactive_exit", term);
}

pub fn storeValue(value: []const u8) Error!void {
    try requireKeychainAllowed();
    try validatePromptValue(value);

    if (comptime builtin.target.os.tag == .macos) return storeValueMac(effectiveServiceName(service_name), value);
    return error.UnsupportedPlatform;
}

pub fn storeGeminiApiKey(value: []const u8) Error!void {
    try requireKeychainAllowed();
    try validatePromptValue(value);

    if (comptime builtin.target.os.tag == .macos) return storeValueMac(effectiveServiceName(gemini_api_key_service_name), value);
    return error.UnsupportedPlatform;
}

pub fn deleteGeminiApiKey(alloc: std.mem.Allocator) Error!bool {
    return deleteServiceItem(alloc, effectiveServiceName(gemini_api_key_service_name));
}

pub fn storeOAuthSession(value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_oauth_session_bytes) {
        return error.KeychainWriteFailed;
    }
    return storeMcpValueMac(effectiveServiceName(oauth_session_service_name), value);
}

pub fn deleteOAuthSession(alloc: std.mem.Allocator) Error!bool {
    return deleteMcpValueMac(alloc, effectiveServiceName(oauth_session_service_name));
}

/// One fx login per login key, each its own item: this prefix, then the key
/// (`src/core/auth/login_store.zig` `validKey`). Old fx reads only
/// `oauth_session_service_name`, so it never sees or overwrites these.
const login_entry_service_prefix = "FX_OAUTH_LOGIN_V2.";
const test_login_entry_service_prefix = "FX_TEST_OAUTH_LOGIN_V2.";
/// The prefix and the longest key (`login_store.max_key_bytes`).
const max_login_entry_service_bytes = 32 + 2 * 128 + 1;

const LoginEntryService = struct {
    bytes: [max_login_entry_service_bytes]u8 = undefined,
    len: usize = 0,

    fn of(key: []const u8) ?LoginEntryService {
        const prefix = if (builtin.is_test) test_login_entry_service_prefix else login_entry_service_prefix;
        var service: LoginEntryService = .{};
        if (key.len == 0 or prefix.len + key.len > service.bytes.len) return null;
        @memcpy(service.bytes[0..prefix.len], prefix);
        @memcpy(service.bytes[prefix.len..][0..key.len], key);
        service.len = prefix.len + key.len;
        return service;
    }

    fn slice(self: *const LoginEntryService) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub fn loadLoginEntry(alloc: std.mem.Allocator, key: []const u8) Error!?[]u8 {
    const service = LoginEntryService.of(key) orelse return error.KeychainReadFailed;
    return loadMcpValueMacControlled(alloc, service.slice(), null);
}

pub fn storeLoginEntry(key: []const u8, value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_oauth_session_bytes) return error.KeychainWriteFailed;
    const service = LoginEntryService.of(key) orelse return error.KeychainWriteFailed;
    return storeMcpValueMac(service.slice(), value);
}

pub fn deleteLoginEntry(alloc: std.mem.Allocator, key: []const u8) Error!bool {
    const service = LoginEntryService.of(key) orelse return error.KeychainDeleteFailed;
    return deleteMcpValueMac(alloc, service.slice());
}

pub fn loginEntryPresence(key: []const u8) Error!host.SecretStorePresence {
    const service = LoginEntryService.of(key) orelse return error.KeychainReadFailed;
    return containsService(service.slice());
}

pub fn storeGoogleSession(value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_google_session_bytes) {
        return error.KeychainWriteFailed;
    }
    return storeMcpValueMac(effectiveServiceName(google_session_service_name), value);
}

pub fn deleteGoogleSession(alloc: std.mem.Allocator) Error!bool {
    return deleteMcpValueMac(alloc, effectiveServiceName(google_session_service_name));
}

/// Returns error.KeychainItemNotFound when no sign-out is kept.
pub fn loadOAuthPendingRevocations(alloc: std.mem.Allocator) Error!?[]u8 {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag == .macos) return loadMcpValueMacControlled(alloc, effectiveServiceName(oauth_pending_revocations_service_name), null);
    return error.UnsupportedPlatform;
}

pub fn storeOAuthPendingRevocations(value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_oauth_pending_revocations_bytes) {
        return error.KeychainWriteFailed;
    }
    if (comptime builtin.target.os.tag == .macos) return storeMcpValueMac(effectiveServiceName(oauth_pending_revocations_service_name), value);
    return error.UnsupportedPlatform;
}

pub fn deleteOAuthPendingRevocations(alloc: std.mem.Allocator) Error!bool {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag == .macos) return deleteMcpValueMac(alloc, effectiveServiceName(oauth_pending_revocations_service_name));
    return error.UnsupportedPlatform;
}

/// Returns error.KeychainItemNotFound when no Google sign-out is kept.
pub fn loadGooglePendingRevocations(alloc: std.mem.Allocator) Error!?[]u8 {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag == .macos) return loadMcpValueMacControlled(alloc, effectiveServiceName(google_pending_revocations_service_name), null);
    return error.UnsupportedPlatform;
}

pub fn storeGooglePendingRevocations(value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_oauth_pending_revocations_bytes) {
        return error.KeychainWriteFailed;
    }
    if (comptime builtin.target.os.tag == .macos) return storeMcpValueMac(effectiveServiceName(google_pending_revocations_service_name), value);
    return error.UnsupportedPlatform;
}

pub fn deleteGooglePendingRevocations(alloc: std.mem.Allocator) Error!bool {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag == .macos) return deleteMcpValueMac(alloc, effectiveServiceName(google_pending_revocations_service_name));
    return error.UnsupportedPlatform;
}

/// Returns error.KeychainItemNotFound when no MCP sign-out is kept.
pub fn loadMcpPendingRevocations(alloc: std.mem.Allocator) Error!?[]u8 {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag == .macos) return loadMcpValueMacControlled(alloc, effectiveServiceName(mcp_pending_revocations_service_name), null);
    return error.UnsupportedPlatform;
}

pub fn storeMcpPendingRevocations(value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_oauth_pending_revocations_bytes) {
        return error.KeychainWriteFailed;
    }
    if (comptime builtin.target.os.tag == .macos) return storeMcpValueMac(effectiveServiceName(mcp_pending_revocations_service_name), value);
    return error.UnsupportedPlatform;
}

pub fn deleteMcpPendingRevocations(alloc: std.mem.Allocator) Error!bool {
    try requireKeychainAllowed();
    if (comptime builtin.target.os.tag == .macos) return deleteMcpValueMac(alloc, effectiveServiceName(mcp_pending_revocations_service_name));
    return error.UnsupportedPlatform;
}

/// Returns error.KeychainItemNotFound when nothing was stored yet.
pub fn loadMcpHostCredentials(alloc: std.mem.Allocator) Error!?[]u8 {
    return loadMcpValueMacControlled(alloc, effectiveServiceName(mcp_host_credentials_service_name), null);
}

pub fn storeMcpHostCredentials(value: []const u8) Error!void {
    try requireKeychainAllowed();
    if (value.len == 0 or value.len > max_mcp_credentials_bytes) return error.KeychainWriteFailed;
    if (comptime builtin.target.os.tag == .macos) return storeMcpValueMac(effectiveServiceName(mcp_host_credentials_service_name), value);
    return error.UnsupportedPlatform;
}

fn deleteMcpHostCredentials(alloc: std.mem.Allocator) Error!bool {
    return deleteMcpValueMac(alloc, effectiveServiceName(mcp_host_credentials_service_name));
}

fn writeFailed(step: []const u8, err: anyerror) Error {
    debug_trace.logf("keychain", "store failed step={s} err={s}", .{ step, @errorName(err) });
    return error.KeychainWriteFailed;
}

fn writeFailedTerm(step: []const u8, term: std.process.Child.Term) Error {
    debug_trace.logf("keychain", "store failed step={s} term={t}", .{ step, term });
    return error.KeychainWriteFailed;
}

fn storeValueMac(service: []const u8, value: []const u8) Error!void {
    try requireKeychainAllowed();
    try validatePromptValue(value);
    // macOS `security add-generic-password` uses `getopt` option `w:`, so a
    // trailing keychain path after `-w` would be stored as the password in the
    // default keychain. Route custom test keychains through the JXA Security
    // path (`kSecUseKeychain` / `kSecMatchSearchList`) over stdin instead.
    if ((try testKeychainPath()) != null) return storeMcpValueMac(service, value);
    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = storeValueArgv();
    // One deadline covering both writing the payload and waiting for `expect`.
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), store_process_timeout.duration);
    const keychain = KeychainChild.begin();
    defer keychain.end();
    const spawned = keychain.spawn(.{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| return writeFailed("spawn", err);
    var child = spawned.child;
    defer process_group.killAndReap(&child, spawned.slot, "keychain store");

    var input = child.stdin orelse return writeFailed("stdin", error.BrokenPipe);
    child.stdin = null;
    var input_open = true;
    defer if (input_open) input.close(io_mod.getIo());

    var header_buffer: [96]u8 = undefined;
    const header = fmt_rt.bufPrint(
        &header_buffer,
        "{d}\n{d}\n{d}\n",
        .{ account.len, service.len, value.len },
    ) catch |err| return writeFailed("header", err);
    try writeMcpStoreInput(&child, input, header, null, deadline);
    try writeMcpStoreInput(&child, input, account, null, deadline);
    try writeMcpStoreInput(&child, input, service, null, deadline);
    try writeMcpStoreInput(&child, input, value, null, deadline);
    input.close(io_mod.getIo());
    input_open = false;

    const term = try waitForMcpStore(&child, null, deadline);
    if (term != .exited or term.exited != 0) return writeFailedTerm("exit", term);
}

fn mcpScriptArgv(
    operation: []const u8,
    account: []const u8,
    service: []const u8,
    keychain_path: ?[]const u8,
) Argv(9) {
    return Argv(9).init(&.{
        "/usr/bin/osascript",
        "-l",
        "JavaScript",
        "-e",
        mcp_keychain_script,
        operation,
        account,
        service,
    }, keychain_path);
}

fn loadMcpValueMac(
    alloc: std.mem.Allocator,
    service: []const u8,
) Error!?[]u8 {
    return loadMcpValueMacControlled(alloc, service, null);
}

fn loadMcpValueMacControlled(
    alloc: std.mem.Allocator,
    service: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!?[]u8 {
    try requireKeychainAllowed();

    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = mcpScriptArgv("load", account, service, try testKeychainPath());
    const result = runMcpKeychainProcess(
        alloc,
        argv.slice(),
        cancel_flag,
        .limited(max_mcp_credentials_bytes + 1),
    ) catch |err| {
        const mapped = mapMcpReadError(err);
        debug_trace.logf("keychain", "load failed step=native err={s}", .{@errorName(mapped)});
        return mapped;
    };
    defer alloc.free(result.stderr);
    if (result.term == .exited and result.term.exited == mcp_item_not_found_exit_code) {
        secret.zeroAndFree(alloc, result.stdout);
        return error.KeychainItemNotFound;
    }
    if (result.term != .exited or result.term.exited != 0) {
        secret.zeroAndFree(alloc, result.stdout);
        if (parseScriptStatus(result.stderr)) |status| {
            debug_trace.logf("keychain", "load failed step=native status={d} reason={s}", .{ status, securityStatusReason(status) });
            return mapSecurityStatus(status);
        }
        debug_trace.logf("keychain", "load failed step=native term={t}", .{result.term});
        return error.KeychainReadFailed;
    }
    if (result.stdout.len > max_mcp_credentials_bytes) {
        secret.zeroAndFree(alloc, result.stdout);
        debug_trace.logf("keychain", "load failed step=native err=KeychainReplyTooLarge", .{});
        return error.KeychainReplyTooLarge;
    }
    // Exit 0 with 0 bytes is a present empty item (distinct from `mcp_item_not_found_exit_code`).
    // Callers such as `oauth_session.dropEmptyOldRecord` check `value.len == 0` to tidy it up.
    return result.stdout;
}

const McpKeychainRunContext = struct {
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    stdout_limit: std.Io.Limit,
};

const McpKeychainRunEvent = union(enum) {
    process: anyerror!std.process.RunResult,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

fn runMcpKeychainChild(
    context: *const McpKeychainRunContext,
) anyerror!std.process.RunResult {
    // The reply can hold a saved session or MCP credentials, so its buffer grows
    // through an allocator that wipes the blocks it gives back (see
    // `loadFromChild`). The result's blocks come straight from `context.alloc`.
    var wiping: secret.Wiping = .init(context.alloc);
    const keychain = KeychainChild.begin();
    defer keychain.end();
    return keychain.runChild(wiping.allocator(), .{
        .argv = context.argv,
        .stdout_limit = context.stdout_limit,
        .stderr_limit = .limited(4096),
        .timeout = keychain_process_timeout,
    });
}

/// Ends a keychain call's watch when its cancel flag is set or, with a deadline,
/// when that passes. See `select_watch` for why the caller stops the watch
/// instead of cancelling it.
const KeychainCondition = struct {
    cancel_flag: ?*const std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp = null,

    pub fn cancelled(condition: KeychainCondition) bool {
        const flag = condition.cancel_flag orelse return false;
        return flag.load(.acquire);
    }

    pub fn expired(condition: KeychainCondition, io: std.Io) bool {
        const limit = condition.deadline orelse return false;
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        return !std.Io.Clock.Timestamp.compare(now, .lt, limit);
    }
};

const KeychainWatch = select_watch.Watch(KeychainCondition);

/// Cancels a keychain read that is still running. A result that arrives anyway
/// can hold credentials, so its output is zeroed before it is freed.
fn abandonMcpKeychainRun(
    alloc: std.mem.Allocator,
    select: *std.Io.Select(McpKeychainRunEvent),
    watch: *KeychainWatch,
) void {
    watch.stop(select.io);
    while (select.cancel()) |item| switch (item) {
        .process => |result| if (result) |late| {
            secret.zeroAndFree(alloc, late.stdout);
            alloc.free(late.stderr);
        } else |_| {},
        .watch => {},
    };
}

/// Public for `native_keychain_reply_tests.zig`, which runs a fake child.
pub fn runMcpKeychainProcess(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    stdout_limit: std.Io.Limit,
) anyerror!std.process.RunResult {
    const flag = cancel_flag orelse return runMcpKeychainChild(&.{
        .alloc = alloc,
        .argv = argv,
        .stdout_limit = stdout_limit,
    });
    var context = McpKeychainRunContext{
        .alloc = alloc,
        .argv = argv,
        .stdout_limit = stdout_limit,
    };
    var watch: KeychainWatch = .{};
    var select_buffer: [2]McpKeychainRunEvent = undefined;
    var select: std.Io.Select(McpKeychainRunEvent) = .init(
        io_mod.getIo(),
        &select_buffer,
    );
    select.concurrent(.watch, KeychainWatch.run, .{
        &watch,
        select.io,
        KeychainCondition{ .cancel_flag = flag },
    }) catch |err| return err;
    select.concurrent(.process, runMcpKeychainChild, .{&context}) catch |err| {
        watch.finish(&select);
        return err;
    };
    const event = select.await() catch |err| {
        abandonMcpKeychainRun(alloc, &select, &watch);
        return err;
    };
    return switch (event) {
        .process => |result| blk: {
            watch.finish(&select);
            break :blk result catch |err| return err;
        },
        .watch => |result| {
            abandonMcpKeychainRun(alloc, &select, &watch);
            _ = try result;
            return error.Cancelled;
        },
    };
}

const McpStoreEvent = union(enum) {
    wait: anyerror!std.process.Child.Term,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

const McpStoreInputEvent = union(enum) {
    write: anyerror!void,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

fn writeMcpStoreInputAll(input: std.Io.File, value: []const u8) anyerror!void {
    return input.writeStreamingAll(io_mod.getIo(), value);
}

/// Writes `value` to the store child's stdin by `deadline`. A child that
/// stops reading is killed then, which ends the write; nothing has waited on
/// it yet, so its pid is still its own. The caller's
/// `process_group.killAndReap` reaps it.
fn writeMcpStoreInput(
    child: *std.process.Child,
    input: std.Io.File,
    value: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) Error!void {
    const pid = child.id orelse return writeFailed("native_write_start", error.ProcessNotFound);
    const io = io_mod.getIo();
    var watch: KeychainWatch = .{};
    var select_buffer: [2]McpStoreInputEvent = undefined;
    var select: std.Io.Select(McpStoreInputEvent) = .init(io, &select_buffer);
    select.concurrent(.watch, KeychainWatch.run, .{
        &watch,
        select.io,
        KeychainCondition{ .cancel_flag = cancel_flag, .deadline = deadline },
    }) catch |err| return writeFailed("native_timeout_start", err);
    select.concurrent(.write, writeMcpStoreInputAll, .{ input, value }) catch |err| {
        watch.finish(&select);
        return writeFailed("native_write_start", err);
    };
    const event = select.await() catch |err| {
        stopMcpStoreInput(&select, &watch, pid);
        return writeFailed("native_write", err);
    };
    switch (event) {
        .write => |result| {
            watch.finish(&select);
            return result catch |err| writeFailed("native_write", err);
        },
        .watch => |result| {
            stopMcpStoreInput(&select, &watch, pid);
            const outcome = result catch |err| return writeFailed("native_timeout", err);
            if (outcome == .deadline) return writeFailed("native_write", error.Timeout);
            return error.Cancelled;
        },
    }
}

/// Kills the store child, which ends a write it stopped reading, then takes
/// the write's result.
fn stopMcpStoreInput(
    select: *std.Io.Select(McpStoreInputEvent),
    watch: *KeychainWatch,
    pid: std.posix.pid_t,
) void {
    watch.stop(select.io);
    std.posix.kill(pid, .KILL) catch |err| {
        debug_trace.logf("keychain", "store write kill failed err={s}", .{@errorName(err)});
    };
    while (select.cancel()) |_| {}
}

fn waitForMcpStoreChild(child: *std.process.Child) anyerror!std.process.Child.Term {
    return child.wait(io_mod.getIo());
}

/// Cancels the store's wait, then kills and reaps the child unless that wait
/// already reaped it. A cancelled `child.wait` clears `child.id` without
/// reaping, so the caller's deferred `killAndReap` would leave it running. The
/// pid cannot have been reused, because nothing has reaped it.
fn abandonMcpStore(
    select: *std.Io.Select(McpStoreEvent),
    watch: *KeychainWatch,
    pid: std.posix.pid_t,
) void {
    watch.stop(select.io);
    var reaped = false;
    while (select.cancel()) |item| switch (item) {
        .wait => |result| reaped = if (result) |_| true else |_| false,
        .watch => {},
    };
    if (reaped) return;
    std.posix.kill(pid, .KILL) catch |err| {
        debug_trace.logf("keychain", "store abandon kill failed err={s}", .{@errorName(err)});
    };
    while (std.c.waitpid(pid, null, 0) == -1) {
        if (std.posix.errno(-1) != .INTR) break;
    }
}

fn waitForMcpStore(
    child: *std.process.Child,
    cancel_flag: ?*const std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) Error!std.process.Child.Term {
    const pid = child.id orelse return writeFailed("native_wait_start", error.ProcessNotFound);
    const io = io_mod.getIo();
    var watch: KeychainWatch = .{};
    var select_buffer: [2]McpStoreEvent = undefined;
    var select: std.Io.Select(McpStoreEvent) = .init(io, &select_buffer);
    select.concurrent(.watch, KeychainWatch.run, .{
        &watch,
        select.io,
        KeychainCondition{ .cancel_flag = cancel_flag, .deadline = deadline },
    }) catch |err| return writeFailed("native_timeout_start", err);
    select.concurrent(.wait, waitForMcpStoreChild, .{child}) catch |err| {
        watch.finish(&select);
        return writeFailed("native_wait_start", err);
    };
    const event = select.await() catch |err| {
        abandonMcpStore(&select, &watch, pid);
        return writeFailed("native_wait", err);
    };
    switch (event) {
        .wait => |result| {
            watch.finish(&select);
            return result catch |err| writeFailed("native_wait", err);
        },
        .watch => |result| {
            abandonMcpStore(&select, &watch, pid);
            const outcome = result catch |err| return writeFailed("native_timeout", err);
            if (outcome == .deadline) return writeFailed("native_wait", error.Timeout);
            return error.Cancelled;
        },
    }
}

fn storeMcpValueMac(service: []const u8, value: []const u8) Error!void {
    return storeMcpValueMacControlled(service, value, null);
}

fn storeMcpValueMacControlled(
    service: []const u8,
    value: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!void {
    try requireKeychainAllowed();
    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = mcpScriptArgv("store", account, service, try testKeychainPath());
    // One deadline for the call: writing the value and waiting for the child.
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), keychain_process_timeout.duration);
    // Through the write and the wait, whose give-up cancels them.
    const keychain = KeychainChild.begin();
    defer keychain.end();
    const spawned = keychain.spawn(.{
        .argv = argv.slice(),
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| return writeFailed("native_spawn", err);
    var child = spawned.child;
    defer process_group.killAndReap(&child, spawned.slot, "keychain mcp store");

    var input = child.stdin orelse return writeFailed("native_stdin", error.BrokenPipe);
    child.stdin = null;
    var input_open = true;
    defer if (input_open) input.close(io_mod.getIo());
    try writeMcpStoreInput(&child, input, value, cancel_flag, deadline);
    input.close(io_mod.getIo());
    input_open = false;

    const term = try waitForMcpStore(&child, cancel_flag, deadline);
    if (term != .exited or term.exited != 0) {
        return writeFailedTerm("native_exit", term);
    }
}

fn deleteMcpValueMac(
    alloc: std.mem.Allocator,
    service: []const u8,
) Error!bool {
    try requireKeychainAllowed();

    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = mcpScriptArgv("delete", account, service, try testKeychainPath());
    const keychain = KeychainChild.begin();
    const started = keychain.runChild(alloc, .{
        .argv = argv.slice(),
        .stdout_limit = .limited(16),
        .stderr_limit = .limited(4096),
        .timeout = keychain_process_timeout,
    });
    keychain.end();
    const result = started catch |err| {
        debug_trace.logf("keychain", "delete failed step=native err={s}", .{@errorName(err)});
        return error.KeychainDeleteFailed;
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        debug_trace.logf("keychain", "delete failed step=native term={t}", .{result.term});
        return error.KeychainDeleteFailed;
    }
    const marker = std.mem.trim(u8, result.stdout, "\r\n");
    if (std.mem.eql(u8, marker, "1")) return true;
    if (std.mem.eql(u8, marker, "0")) return false;
    return error.KeychainDeleteFailed;
}

fn deleteServiceArgv(account: []const u8, service: []const u8, keychain_path: ?[]const u8) Argv(8) {
    return Argv(8).initWithOperand(&.{
        "/usr/bin/security",
        "delete-generic-password",
        "-a",
        account,
        "-s",
        service,
    }, keychain_path);
}

fn deleteServiceItem(
    alloc: std.mem.Allocator,
    service: []const u8,
) Error!bool {
    try requireKeychainAllowed();

    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = deleteServiceArgv(account, service, try testKeychainPath());
    const keychain = KeychainChild.begin();
    const outcome = keychain.boundedRun(alloc, .{
        .argv = argv.slice(),
        .stdout_limit = max_key_stderr_bytes,
        .stderr_limit = max_key_stderr_bytes,
        .timeout_ms = delete_timeout_ms,
    });
    keychain.end();
    const result = switch (outcome) {
        .finished => |finished| finished catch |err| {
            debug_trace.logf("keychain", "delete failed step=spawn err={s}", .{@errorName(err)});
            return error.KeychainDeleteFailed;
        },
        .cancelled => return error.Cancelled,
        .unavailable => |err| {
            debug_trace.logf("keychain", "delete failed step=spawn err={s}", .{@errorName(err)});
            return error.KeychainDeleteFailed;
        },
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return true;
    if (std.mem.find(u8, result.stderr, "could not be found") != null) return false;
    debug_trace.logf("keychain", "delete failed step=remove term={t}", .{result.term});
    return error.KeychainDeleteFailed;
}

const test_service_name = "FX_TEST_AI_GATEWAY_API_KEY";
const test_mcp_service = "FX_TEST_MCP_OAUTH_CREDENTIALS_V1";

fn deleteTestServiceItem(alloc: std.mem.Allocator) void {
    _ = deleteServiceItem(alloc, test_service_name) catch {};
}

fn expectEveryKeychainOperationRefuses(alloc: std.mem.Allocator, expected: Error) !void {
    var cancel = std.atomic.Value(bool).init(false);
    var account_buf: AccountBuffer = undefined;

    try std.testing.expectError(expected, userDefaultKeychainAvailable(alloc));
    try std.testing.expectError(expected, userDefaultKeychainAvailableCancellable(alloc, &cancel));
    try std.testing.expectError(expected, load(alloc));
    try std.testing.expectError(expected, loadGeminiApiKey(alloc));
    try std.testing.expectError(expected, contains());
    try std.testing.expectError(expected, geminiApiKeyPresence());
    try std.testing.expectError(expected, oauthSessionPresence());
    try std.testing.expectError(expected, googleSessionPresence());
    try std.testing.expectError(expected, loadOAuthSession(alloc));
    try std.testing.expectError(expected, loadGoogleSession(alloc));
    try std.testing.expectError(expected, loadOAuthPendingRevocations(alloc));
    try std.testing.expectError(expected, loadGooglePendingRevocations(alloc));
    try std.testing.expectError(expected, loadMcpPendingRevocations(alloc));
    try std.testing.expectError(expected, loadMcpHostCredentials(alloc));
    try std.testing.expectError(expected, storeInteractiveArgv(&account_buf));
    try std.testing.expectError(expected, storeInteractive());
    try std.testing.expectError(expected, storeGeminiApiKeyInteractive());
    try std.testing.expectError(expected, storeValue("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, storeGeminiApiKey("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteGeminiApiKey(alloc));
    try std.testing.expectError(expected, storeOAuthSession("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteOAuthSession(alloc));
    try std.testing.expectError(expected, storeGoogleSession("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteGoogleSession(alloc));
    try std.testing.expectError(expected, storeOAuthPendingRevocations("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteOAuthPendingRevocations(alloc));
    try std.testing.expectError(expected, storeGooglePendingRevocations("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteGooglePendingRevocations(alloc));
    try std.testing.expectError(expected, storeMcpPendingRevocations("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteMcpPendingRevocations(alloc));
    try std.testing.expectError(expected, storeMcpHostCredentials("fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteMcpHostCredentials(alloc));

    try std.testing.expectError(expected, containsService(test_service_name));
    try std.testing.expectError(expected, loadFromService(alloc, test_service_name));
    try std.testing.expectError(expected, storeValueMac(test_service_name, "fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteServiceItem(alloc, test_service_name));
    try std.testing.expectError(expected, loadMcpValueMac(alloc, test_mcp_service));
    try std.testing.expectError(expected, storeMcpValueMac(test_mcp_service, "fxsentinel-k1-refuse"));
    try std.testing.expectError(expected, deleteMcpValueMac(alloc, test_mcp_service));
}

test "mayUseKeychainFor allows only macOS with FX_DISABLE_KEYCHAIN off" {
    const off_values = [_]?[]const u8{ null, "", "0", "false", "FALSE", "no" };
    const on_values = [_]?[]const u8{ "1", "true", "TRUE", "True" };

    for (off_values) |val| {
        try std.testing.expect(!switchDisablesKeychain(val));
        try std.testing.expect(mayUseKeychainFor(.macos, val));
        try std.testing.expect(!mayUseKeychainFor(.linux, val));
        try std.testing.expect(!mayUseKeychainFor(.windows, val));
        try std.testing.expect(!mayUseKeychainFor(.wasi, val));
    }
    for (on_values) |val| {
        try std.testing.expect(switchDisablesKeychain(val));
        try std.testing.expect(!mayUseKeychainFor(.macos, val));
        try std.testing.expect(!mayUseKeychainFor(.linux, val));
        try std.testing.expect(!mayUseKeychainFor(.windows, val));
        try std.testing.expect(!mayUseKeychainFor(.wasi, val));
    }
}

test "all Keychain public operations refuse with KeychainDisabled when FX_DISABLE_KEYCHAIN is on" {
    const alloc = std.testing.allocator;
    // Test builds map every Keychain operation onto test service names, never production items.
    try std.testing.expectEqualStrings(test_service_name, effectiveServiceName(service_name));
    try std.testing.expectEqualStrings(test_service_name, effectiveServiceName(gemini_api_key_service_name));
    try std.testing.expectEqualStrings(test_mcp_service, effectiveServiceName(oauth_session_service_name));
    try std.testing.expectEqualStrings(test_mcp_service, effectiveServiceName(google_session_service_name));
    try std.testing.expectEqualStrings(test_mcp_service, effectiveServiceName(oauth_pending_revocations_service_name));
    try std.testing.expectEqualStrings(test_mcp_service, effectiveServiceName(google_pending_revocations_service_name));
    try std.testing.expectEqualStrings(test_mcp_service, effectiveServiceName(mcp_pending_revocations_service_name));
    try std.testing.expectEqualStrings(test_mcp_service, effectiveServiceName(mcp_host_credentials_service_name));

    for ([_][]const u8{ "1", "true", "TRUE" }) |switch_value| {
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("FX_DISABLE_KEYCHAIN", switch_value);
        io_mod.setEnvironMap(&env);
        defer io_mod.resetEnvironForTest();

        try std.testing.expect(!mayUseKeychain());
        try expectEveryKeychainOperationRefuses(alloc, error.KeychainDisabled);
    }
}

test "macOS Keychain public operations refuse with FX_DISABLE_KEYCHAIN on without touching real items" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "1", "true" }) |switch_value| {
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("FX_DISABLE_KEYCHAIN", switch_value);
        io_mod.setEnvironMap(&env);
        defer io_mod.resetEnvironForTest();

        try std.testing.expect(!mayUseKeychain());
        try expectEveryKeychainOperationRefuses(alloc, error.KeychainDisabled);
    }
}

test "account name resolves from the operating system when USER is unset" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expect(io_mod.getenv("USER") == null);

    var buf: AccountBuffer = undefined;
    const account = try accountName(&buf);
    try std.testing.expect(account.len > 0);
    try std.testing.expectEqual(@intFromPtr(&buf), @intFromPtr(account.ptr));
}

test "validatePromptValue enforces the security -w prompt limit and rejects control breaks" {
    try std.testing.expectEqual(@as(usize, 128), max_prompt_value_bytes);
    try std.testing.expectError(error.KeychainWriteFailed, validatePromptValue(""));

    const at_limit: [max_prompt_value_bytes]u8 = @splat('a');
    try validatePromptValue(&at_limit);

    const past_limit: [max_prompt_value_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue(&past_limit));

    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("abc\rdef"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("abc\ndef"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("abc\x00def"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("\r"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("\n"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("\x00"));
}

test "macOS Keychain value store round-trips at max_prompt_value_bytes and refuses one byte more" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (!mayUseKeychain()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const too_long: [max_prompt_value_bytes + 1]u8 = @splat('k');
    // Refused before any account lookup or subprocess spawn.
    try std.testing.expectError(error.KeychainValueUnsupported, storeValue(&too_long));
    try std.testing.expectError(error.KeychainValueUnsupported, storeGeminiApiKey(&too_long));
    try std.testing.expectError(error.KeychainValueUnsupported, storeValueMac(test_service_name, &too_long));
    try std.testing.expectError(error.KeychainValueUnsupported, storeValueMac(test_service_name, "line1\nline2"));
    try std.testing.expectError(error.KeychainValueUnsupported, storeValueMac(test_service_name, "line1\rline2"));
    try std.testing.expectError(error.KeychainValueUnsupported, storeValueMac(test_service_name, "nul\x00byte"));

    const at_limit: [max_prompt_value_bytes]u8 = @splat('k');
    storeValueMac(test_service_name, &at_limit) catch return error.SkipZigTest;
    defer deleteTestServiceItem(alloc);

    const read_back = (try loadFromService(alloc, test_service_name)) orelse
        return error.KeychainItemNotFound;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings(&at_limit, read_back);
}

test "stored key round-trips byte-identically with USER unset" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (!mayUseKeychain()) return error.SkipZigTest;
    try std.testing.expect(io_mod.getenv("USER") == null);

    const alloc = std.testing.allocator;
    const written = "vt1-round-trip-value";

    storeValueMac(test_service_name, written) catch return error.SkipZigTest;
    defer deleteTestServiceItem(alloc);

    const read_back = (try loadFromService(alloc, test_service_name)) orelse
        return error.KeychainItemNotFound;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings(written, read_back);
    try std.testing.expect(try deleteServiceItem(alloc, test_service_name));
    try std.testing.expectError(
        error.KeychainItemNotFound,
        loadFromService(alloc, test_service_name),
    );
}

test "MCP Keychain storage round-trips values beyond the security prompt limit" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (!mayUseKeychain()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const written = text_utils.repeat("mcp-credential-section-", 32);

    storeMcpValueMac(test_mcp_service, written) catch return error.SkipZigTest;
    defer _ = deleteMcpValueMac(alloc, test_mcp_service) catch false;

    const read_back = (try loadMcpValueMac(alloc, test_mcp_service)) orelse
        return error.KeychainItemNotFound;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings(written, read_back);
    try std.testing.expect(try deleteMcpValueMac(alloc, test_mcp_service));
    try std.testing.expectError(
        error.KeychainItemNotFound,
        loadMcpValueMac(alloc, test_mcp_service),
    );
}

test "macOS Google pending revocations round-trip through the Keychain on the test service name" {
    if (comptime builtin.target.os.tag != .macos) return error.SkipZigTest;
    if (!mayUseKeychain()) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const written = "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refresh_token\":\"1//fxsentinel-k8-macos-roundtrip\"}]}\n";

    storeGooglePendingRevocations(written) catch return error.SkipZigTest;
    defer _ = deleteGooglePendingRevocations(alloc) catch false;

    const read_back = (try loadGooglePendingRevocations(alloc)) orelse
        return error.KeychainItemNotFound;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings(written, read_back);
    try std.testing.expect(try deleteGooglePendingRevocations(alloc));
    try std.testing.expectError(
        error.KeychainItemNotFound,
        loadGooglePendingRevocations(alloc),
    );
}

test "Keychain store command has no secret argument" {
    const argv = storeArgv("user");
    try std.testing.expectEqualStrings("-w", argv[argv.len - 1]);
    for (argv) |arg| {
        try std.testing.expect(!std.mem.eql(u8, arg, "vca_secret_value"));
    }
}

test "cancellable MCP Keychain runner interrupts and reaps a stalled child" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const Canceller = struct {
        flag: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            io_mod.sleep(25 * std.time.ns_per_ms);
            self.flag.store(true, .release);
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    var canceller = Canceller{ .flag = &cancel };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(
        error.Cancelled,
        runMcpKeychainProcess(
            std.testing.allocator,
            &.{ "/bin/sh", "-c", "exec sleep 60" },
            &cancel,
            .limited(16),
        ),
    );
    thread.join();
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
}

test "default Keychain availability probe is cancellable" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const Canceller = struct {
        flag: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            io_mod.sleep(25 * std.time.ns_per_ms);
            self.flag.store(true, .release);
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    var canceller = Canceller{ .flag = &cancel };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(
        error.Cancelled,
        userDefaultKeychainAvailableForCommand(
            std.testing.allocator,
            &.{ "/bin/sh", "-c", "exec sleep 60" },
            &cancel,
        ),
    );
    thread.join();
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
}

test "cancellable MCP Keychain store wait interrupts a stalled child" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const Canceller = struct {
        flag: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            io_mod.sleep(25 * std.time.ns_per_ms);
            self.flag.store(true, .release);
        }
    };

    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 60" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(std.testing.io);
    const pid = child.id orelse return error.TestUnexpectedResult;
    var cancel = std.atomic.Value(bool).init(false);
    var canceller = Canceller{ .flag = &cancel };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectError(
        error.Cancelled,
        waitForMcpStore(&child, &cancel, std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), keychain_process_timeout.duration)),
    );
    thread.join();
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
    // The cancelled wait clears child.id, so the deferred kill does nothing.
    // The store must have killed and reaped the child itself.
    try std.testing.expectEqual(@as(std.c.pid_t, -1), std.c.waitpid(pid, null, std.c.W.NOHANG));
}

test "a store value written to a child that doesn't read it ends at the deadline" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 60" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(std.testing.io);
    const pid = child.id orelse return error.TestUnexpectedResult;
    const input = child.stdin orelse return error.TestUnexpectedResult;
    child.stdin = null;
    defer input.close(std.testing.io);
    // Larger than any pipe's buffer, so the write blocks on a reader that never reads.
    const value = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(value);
    @memset(value, 'x');
    const started_ms = io_mod.milliTimestamp();
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .raw = .fromMilliseconds(100), .clock = .awake });
    try std.testing.expectError(error.KeychainWriteFailed, writeMcpStoreInput(&child, input, value, null, deadline));
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 2_000);
    // Killed, not yet reaped: the store's deferred kill reaps it.
    try std.testing.expectEqual(pid, child.id.?);
}

test "Keychain value store uses a bounded PTY bridge without a secret argument" {
    const argv = storeValueArgv();
    try std.testing.expectEqualStrings("/usr/bin/expect", argv[0]);
    try std.testing.expect(std.mem.find(u8, argv[2], "set timeout 10") != null);
    for (argv) |arg| {
        try std.testing.expect(!std.mem.eql(u8, arg, "vca_secret_value"));
    }
}

test "the keychain helpers hold at the process door once a close saved" {
    // Each runs a plain shell, never the real keychain.
    const Load = struct {
        fn run() void {
            // Only whether the start held counts.
            const key = loadFromChild(std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }) catch return;
            if (key) |bytes| std.testing.allocator.free(bytes);
        }
    };
    const McpRun = struct {
        fn run() void {
            // Only whether the start held counts.
            const result = runMcpKeychainProcess(std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }, null, .limited(64)) catch return;
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
        }
    };
    const InteractiveStore = struct {
        fn run() void {
            // Only whether the start held counts.
            runInteractiveStore(.{ "/bin/sh", "-c", "exit 0", "sh", "", "", "", "" }) catch return;
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Load.run, .{}));
    try std.testing.expect(try testing_close_hold.heldAfterSave(McpRun.run, .{}));
    try std.testing.expect(try testing_close_hold.heldAfterSave(InteractiveStore.run, .{}));
}

test "every Keychain child starts through KeychainChild" {
    const source = @embedFile("native_keychain.zig");
    // Split, so these words are not themselves calls in this file.
    const doors = [_]struct { call: []const u8, sites: usize }{
        .{ .call = "process_group" ++ ".spawn(", .sites = 1 },
        .{ .call = "process_group" ++ ".runChild(", .sites = 1 },
        .{ .call = "bounded_process" ++ ".run(", .sites = 1 },
        .{ .call = "process_group" ++ ".run(", .sites = 0 },
        .{ .call = "process_group" ++ ".spawnOutliving(", .sites = 0 },
    };
    const helper_start = std.mem.find(u8, source, "const KeychainChild = struct {").?;
    const helper_end = helper_start + std.mem.find(u8, source[helper_start..], "\n};\n").?;
    for (doors) |door| {
        try std.testing.expectEqual(door.sites, std.mem.count(u8, source, door.call));
        if (door.sites == 0) continue;
        const at = std.mem.find(u8, source, door.call).?;
        try std.testing.expect(at > helper_start and at < helper_end);
    }
}

test "a Keychain store kills a child it left running while the child is still listed" {
    const source = @embedFile("native_keychain.zig");
    // Split, so these words are not themselves calls in this file. A
    // deferred `child.kill` runs after a deferred `release` written below
    // it, so a close's pass that came between them would miss the child.
    for ([_][]const u8{ "fn storeValueMac(", "fn storeMcpValueMacControlled(" }) |name| {
        const start = std.mem.find(u8, source, name).?;
        const end = start + std.mem.find(u8, source[start..], "\n}\n").?;
        try std.testing.expect(std.mem.find(u8, source[start..end], "defer child" ++ ".kill(") == null);
        try std.testing.expect(std.mem.find(u8, source[start..end], "defer process_group" ++ ".killAndReap(&child, spawned.slot, ") != null);
    }
}

test "Keychain store, read, and delete on the input loop stay inside the listed wait for a Keychain child" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("USER", "fx-keychain-test");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    // Takes any input, then prints a value, as each of these calls expects.
    test_child_argv = &.{ "/bin/sh", "-c", "cat >/dev/null; printf 1" };
    defer test_child_argv = null;

    input_loop_guard.enter();
    defer input_loop_guard.leave();
    const reports = input_loop_guard.reportCountForTest();
    const stale = input_loop_guard.staleReportCountForTest();

    // `/logout` and `/logout google` keep and delete sessions this way.
    try storeOAuthSession("fx-session");
    const session = (try loadOAuthSession(alloc)).?;
    secret.zeroAndFree(alloc, session);
    try std.testing.expect(try deleteOAuthSession(alloc));
    try storeGoogleSession("fx-google-session");
    try std.testing.expect(try deleteGoogleSession(alloc));
    // The API key item.
    try storeValueMac(test_service_name, "fxsentinel-n964");
    const key = (try loadFromService(alloc, test_service_name)).?;
    secret.zeroAndFree(alloc, key);
    try std.testing.expect(try deleteServiceItem(alloc, test_service_name));

    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(stale, input_loop_guard.staleReportCountForTest());
}

test "validatePromptValue rejects all ASCII control bytes including 0x01, 0x09, 0x1b, and 0x7f" {
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("a\x01b"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("a\x09b"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("a\x1bb"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("a\x1fb"));
    try std.testing.expectError(error.KeychainValueUnsupported, validatePromptValue("a\x7fb"));
    try validatePromptValue(" ~printable-09AZaz!");
}

test "mayUseKeychainForNamespace disables Keychain for custom FX_HOME" {
    try std.testing.expect(mayUseKeychainForNamespace(.macos, null, false));
    try std.testing.expect(!mayUseKeychainForNamespace(.macos, null, true));
    try std.testing.expect(!mayUseKeychainForNamespace(.macos, "1", false));
    try std.testing.expect(!mayUseKeychainForNamespace(.linux, null, false));
    try std.testing.expect(!mayUseKeychainForNamespace(.wasi, null, false));
}

test "OSStatus and MCP read error mapping preserves distinct failure causes" {
    try std.testing.expectEqual(host.SecretStorePresence.present, try mapPresenceStatus(err_sec_success));
    try std.testing.expectEqual(host.SecretStorePresence.missing, try mapPresenceStatus(err_sec_item_not_found));
    try std.testing.expectError(error.Cancelled, mapPresenceStatus(err_sec_user_canceled));
    try std.testing.expectError(error.KeychainReadFailed, mapPresenceStatus(err_sec_auth_failed));
    try std.testing.expectError(error.KeychainReadFailed, mapPresenceStatus(err_sec_interaction_not_allowed));
    try std.testing.expectError(error.KeychainReadFailed, mapPresenceStatus(err_sec_no_such_keychain));
    try std.testing.expectError(error.KeychainReadFailed, mapPresenceStatus(err_sec_decode));
    try std.testing.expectEqualStrings("user_canceled", securityStatusReason(err_sec_user_canceled));
    try std.testing.expectEqualStrings("auth_failed", securityStatusReason(err_sec_auth_failed));
    try std.testing.expectEqualStrings("interaction_not_allowed", securityStatusReason(err_sec_interaction_not_allowed));
    try std.testing.expectEqualStrings("no_such_keychain", securityStatusReason(err_sec_no_such_keychain));
    try std.testing.expectEqualStrings("decode_failed", securityStatusReason(err_sec_decode));
    try std.testing.expectEqual(@as(?i32, -128), parseScriptStatus("Error: keychain status=-128\n"));
    try std.testing.expectEqual(@as(?i32, null), parseScriptStatus("unrelated stderr"));

    try std.testing.expectEqual(error.KeychainReplyTooLarge, mapMcpReadError(error.StreamTooLong));
    try std.testing.expectEqual(error.KeychainReadTimedOut, mapMcpReadError(error.Timeout));
    try std.testing.expectEqual(error.Cancelled, mapMcpReadError(error.Cancelled));
    try std.testing.expectEqual(error.KeychainReadFailed, mapMcpReadError(error.BrokenPipe));
}

test "loadMcpValueMacControlled distinguishes a present 0-byte item from missing" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("USER", "fx-keychain-test");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    test_child_argv = &.{ "/bin/sh", "-c", "exit 0" };
    defer test_child_argv = null;
    const empty = (try loadMcpValueMacControlled(alloc, test_mcp_service, null)) orelse
        return error.TestUnexpectedResult;
    defer secret.zeroAndFree(alloc, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    test_child_argv = &.{ "/bin/sh", "-c", "exit 44" };
    try std.testing.expectError(error.KeychainItemNotFound, loadMcpValueMacControlled(alloc, test_mcp_service, null));
}

test "FX_TEST_KEYCHAIN_PATH trims whitespace, ignores empty, rejects control bytes, and threads into argv" {
    try std.testing.expectEqual(@as(?[]const u8, null), try parseTestKeychainPath(null));
    try std.testing.expectEqual(@as(?[]const u8, null), try parseTestKeychainPath(""));
    try std.testing.expectEqual(@as(?[]const u8, null), try parseTestKeychainPath("  \t\r\n "));
    try std.testing.expectEqualStrings(
        "/Users/example/tmp/my [test].keychain-db",
        (try parseTestKeychainPath("  /Users/example/tmp/my [test].keychain-db \n")).?,
    );
    const long_path = "/" ++ text_utils.repeat("k", max_prompt_value_bytes + 32) ++ ".keychain-db";
    try std.testing.expectEqualStrings(long_path, (try parseTestKeychainPath(long_path)).?);

    for ([_][]const u8{
        "/tmp/a\x00b.keychain-db",
        "/tmp/a\x01b.keychain-db",
        "/tmp/a\x1bb.keychain-db",
        "/tmp/a\x1fb.keychain-db",
        "/tmp/a\x7fb.keychain-db",
        "/tmp/a\nb.keychain-db",
        "/tmp/a\rb.keychain-db",
        "relative.keychain-db",
        "-a",
        "-sfoo",
        "/tmp/../etc/passwd",
        "/tmp/..",
    }) |bad| {
        try std.testing.expectError(error.KeychainValueUnsupported, parseTestKeychainPath(bad));
    }

    const custom = "/Users/example/tmp/fx-isolated.keychain-db";
    const load_default = loadServiceArgv("acct", "svc", null);
    try std.testing.expectEqual(@as(usize, 7), load_default.slice().len);
    const load_custom = loadServiceArgv("acct", "svc", custom);
    try std.testing.expectEqual(@as(usize, 9), load_custom.slice().len);
    try std.testing.expectEqualStrings("--", load_custom.slice()[7]);
    try std.testing.expectEqualStrings(custom, load_custom.slice()[8]);

    const del_default = deleteServiceArgv("acct", "svc", null);
    try std.testing.expectEqual(@as(usize, 6), del_default.slice().len);
    const del_custom = deleteServiceArgv("acct", "svc", custom);
    try std.testing.expectEqual(@as(usize, 8), del_custom.slice().len);
    try std.testing.expectEqualStrings("--", del_custom.slice()[6]);
    try std.testing.expectEqualStrings(custom, del_custom.slice()[7]);

    const mcp_default = mcpScriptArgv("load", "acct", "svc", null);
    try std.testing.expectEqual(@as(usize, 8), mcp_default.slice().len);
    const mcp_custom = mcpScriptArgv("store", "acct", "svc", custom);
    try std.testing.expectEqual(@as(usize, 9), mcp_custom.slice().len);
    try std.testing.expectEqualStrings(custom, mcp_custom.slice()[8]);
    // Keychain path stays in argv and is never interpolated into the JXA script.
    try std.testing.expect(std.mem.find(u8, mcp_custom.slice()[4], custom) == null);
    try std.testing.expect(std.mem.find(u8, mcp_keychain_script, "SecKeychainOpen") != null);
    try std.testing.expect(std.mem.find(u8, mcp_keychain_script, "kSecMatchSearchList") != null);
    try std.testing.expect(std.mem.find(u8, mcp_keychain_script, "kSecUseKeychain") != null);

    // Interactive add-generic-password refuses FX_TEST_KEYCHAIN_PATH (without calling `security`),
    // and storeValueMac rejects control bytes and routes valid paths through the JXA helper.
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("USER", "fx-keychain-test");
    try env.put(test_keychain_path_env, custom);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    test_child_argv = &.{ "/bin/sh", "-c", "cat >/dev/null" };
    defer test_child_argv = null;
    var account_buf: AccountBuffer = undefined;
    try std.testing.expectError(error.KeychainValueUnsupported, storeInteractiveArgv(&account_buf));
    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try storeValueMac(test_service_name, "fxsentinel-j10-value");
    }
    try env.put(test_keychain_path_env, "/tmp/bad\x07.keychain-db");
    try std.testing.expectError(error.KeychainValueUnsupported, storeValueMac(test_service_name, "fxsentinel-j10-value"));
}

test {
    _ = storage_namespace;
}
