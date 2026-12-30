//! Runs a custom connection's sign-in helper and decodes the token it prints.
//! The helper runs without a shell, under a deadline, with capped output and
//! a cancel flag. Its environment is cloned through `secret.Wiping` with
//! `child_env.own_credential_names` stripped unconditionally (preserving
//! `VERCEL_OIDC_TOKEN`, and failing closed with `.spawn_failed` on non-OOM
//! read errors), and every copy of its output is zeroed once it is no longer
//! needed.

const std = @import("std");
const child_env = @import("../child_env/child_env.zig");
const configured_provider = @import("../config/configured_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const bounded_process = @import("../shared/bounded_process.zig");
const secret = @import("secret.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const process_tree = @import("../execution/process_tree.zig");

pub const max_output_bytes: usize = 16 * 1024;
const max_stderr_bytes: usize = 4 * 1024;
pub const max_token_bytes: usize = 16 * 1024;
pub const max_headers: usize = 16;
pub const max_header_value_bytes: usize = 4 * 1024;
pub const run_timeout_ms: u32 = 30_000;

const expires_at_limit_s: i64 = 1 << 40;
const max_message_bytes: usize = 300;

pub const Header = struct { name: []const u8, value: []u8 };

pub const Output = struct {
    token: []u8,
    expires_at_s: ?i64,
    headers: []Header,

    pub fn deinit(self: *Output, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.token);
        freeHeaders(alloc, self.headers);
        alloc.free(self.headers);
    }
};

pub const DecodeError = error{ OutOfMemory, NotJson, NotAnObject, MissingToken, BadToken, BadExpiry, BadHeaders };

/// Decodes one helper output. The caller owns the result and calls `deinit`.
fn decode(alloc: std.mem.Allocator, bytes: []const u8) DecodeError!Output {
    // The parse's arena holds the token and headers, so every block it gives back is wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotAnObject;
    const fields = parsed.value.object;
    const token = try decodeToken(alloc, fields);
    errdefer secret.zeroAndFree(alloc, token);
    const expires_at_s = try decodeExpiry(fields);
    const headers = try decodeHeaders(alloc, fields);
    return .{ .token = token, .expires_at_s = expires_at_s, .headers = headers };
}

fn decodeToken(alloc: std.mem.Allocator, fields: std.json.ObjectMap) DecodeError![]u8 {
    const value = fields.get("token") orelse return error.MissingToken;
    if (value != .string) return error.MissingToken;
    if (!isTokenText(value.string)) return error.BadToken;
    return alloc.dupe(u8, value.string);
}

fn isTokenText(token: []const u8) bool {
    if (token.len == 0 or token.len > max_token_bytes) return false;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

fn decodeExpiry(fields: std.json.ObjectMap) DecodeError!?i64 {
    const value = fields.get("expires_at") orelse return null;
    if (value != .integer) return error.BadExpiry;
    if (value.integer <= 0 or value.integer >= expires_at_limit_s) return error.BadExpiry;
    return value.integer;
}

fn decodeHeaders(alloc: std.mem.Allocator, fields: std.json.ObjectMap) DecodeError![]Header {
    const value = fields.get("headers") orelse return alloc.alloc(Header, 0);
    if (value != .object) return error.BadHeaders;
    const object = value.object;
    if (object.count() > max_headers) return error.BadHeaders;
    const headers = try alloc.alloc(Header, object.count());
    var filled: usize = 0;
    errdefer {
        freeHeaders(alloc, headers[0..filled]);
        alloc.free(headers);
    }
    var entries = object.iterator();
    while (entries.next()) |entry| {
        headers[filled] = try decodeHeader(alloc, entry.key_ptr.*, entry.value_ptr.*, headers[0..filled]);
        filled += 1;
    }
    return headers;
}

fn decodeHeader(alloc: std.mem.Allocator, name: []const u8, value: std.json.Value, earlier: []const Header) DecodeError!Header {
    if (!isHeaderName(name) or hasHeaderNamed(earlier, name)) return error.BadHeaders;
    if (value != .string or !isHeaderValue(value.string)) return error.BadHeaders;
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const owned_value = try alloc.dupe(u8, value.string);
    return .{ .name = owned_name, .value = owned_value };
}

fn isHeaderName(name: []const u8) bool {
    if (name.len == 0 or name.len > configured_provider.max_header_name_bytes) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return !configured_provider.is_reserved_header(name);
}

fn hasHeaderNamed(headers: []const Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

fn isHeaderValue(value: []const u8) bool {
    if (value.len > max_header_value_bytes) return false;
    for (value) |byte| {
        if (byte < 0x20 or byte > 0x7e) return false;
    }
    return true;
}

fn freeHeaders(alloc: std.mem.Allocator, headers: []Header) void {
    for (headers) |header| {
        alloc.free(header.name);
        secret.zeroAndFree(alloc, header.value);
    }
}

pub const Failure = enum { spawn_failed, timed_out, cancelled, exited, output_too_large, unreadable_output };

pub const Result = union(enum) {
    ok: Output,
    failed: struct { failure: Failure, message: []u8 },

    pub fn deinit(self: *Result, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*output| output.deinit(alloc),
            .failed => |failed| alloc.free(failed.message),
        }
    }
};

const ReadEnvFn = fn (std.mem.Allocator) io_mod.CloneEnvironMapError!std.process.Environ.Map;
const RunChildFn = @FieldType(bounded_process.Options, "run_child");

/// Runs `argv` without a shell and returns the decoded token, or why none came.
/// The helper's environment is cloned through `secret.Wiping`,
/// `child_env.own_credential_names` are stripped unconditionally
/// (`VERCEL_OIDC_TOKEN` is intentionally preserved), and a non-OOM environment
/// read error fails closed with `.spawn_failed`. The caller owns the result and
/// calls `deinit`. A null `cwd` inherits fx's directory, and a null
/// `cancel_flag` cannot be cancelled.
pub fn run(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    timeout_ms: u32,
) std.mem.Allocator.Error!Result {
    return runWith(alloc, argv, cwd, cancel_flag, timeout_ms, io_mod.cloneEnvironMap, null);
}

fn runWith(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    timeout_ms: u32,
    comptime read_env: ReadEnvFn,
    comptime run_child: ?RunChildFn,
) std.mem.Allocator.Error!Result {
    // Both the cloned environment and the output read buffers may hold secrets,
    // and `environment` stores `wiping`'s pointer, so `wiping` must outlive it.
    // Read buffers come straight from `alloc`, so `finishRun` frees them there.
    var wiping: secret.Wiping = .init(alloc);
    var environment = read_env(wiping.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |read_err| {
            debug_trace.logf(
                "command_helper",
                "event=env_prepared v=1 source=cloned outcome=failed stripped=0 err={t}",
                .{read_err},
            );
            return failedWith(
                alloc,
                .spawn_failed,
                "the helper environment could not be read: {s}",
                .{@errorName(read_err)},
            );
        },
    };
    defer environment.deinit();
    const stripped = child_env.removeOwnCredentials(&environment);
    // v=1 trace contract for helper env preparation (OOM returns directly without it).
    debug_trace.logf("command_helper", "event=env_prepared v=1 source=cloned outcome=ok stripped={d}", .{stripped});
    var options: bounded_process.Options = .{
        .argv = argv,
        .cwd = cwd,
        .environ_map = &environment,
        .stdout_limit = max_output_bytes,
        .stderr_limit = max_stderr_bytes,
        .timeout_ms = timeout_ms,
        .cancel = cancel_flag,
    };
    if (comptime run_child) |override| options.run_child = override;
    const outcome = bounded_process.run(wiping.allocator(), io_mod.getIo(), options);
    return switch (outcome) {
        .finished => |result| finishRun(alloc, timeout_ms, result),
        .cancelled => failedWith(alloc, .cancelled, "the helper was cancelled", .{}),
        .unavailable => |err| failedWith(alloc, .spawn_failed, "the helper could not be run: {s}", .{@errorName(err)}),
    };
}

fn finishRun(
    alloc: std.mem.Allocator,
    timeout_ms: u32,
    result: std.process.RunError!std.process.RunResult,
) std.mem.Allocator.Error!Result {
    const process = result catch |err| return runError(alloc, timeout_ms, err);
    // A helper can echo its token in a diagnostic, so stderr is wiped too.
    defer secret.zeroAndFree(alloc, process.stderr);
    defer secret.zeroAndFree(alloc, process.stdout);
    return switch (process.term) {
        .exited => |status| if (status == 0)
            decodeStdout(alloc, process.stdout)
        else
            exitFailure(alloc, status, process.stderr),
        .signal, .stopped => |signal| failedWith(alloc, .exited, "the helper was stopped by signal {d}", .{@backingInt(signal)}),
        .unknown => failedWith(alloc, .exited, "the helper ended abnormally", .{}),
    };
}

fn decodeStdout(alloc: std.mem.Allocator, stdout: []const u8) std.mem.Allocator.Error!Result {
    const output = decode(alloc, stdout) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failedWith(alloc, .unreadable_output, "the helper did not print a valid token: {s}", .{@errorName(err)}),
    };
    debug_trace.logf("command_helper", "event=run_completed v=1 outcome=ok", .{});
    return .{ .ok = output };
}

/// The message names only the status: the helper's stderr can echo its token,
/// which has no shape a mask can know, so none of it is shown or traced.
fn exitFailure(alloc: std.mem.Allocator, status: u8, stderr: []const u8) std.mem.Allocator.Error!Result {
    debug_trace.logf("command_helper", "helper exited status={d} stderr_bytes={d}", .{ status, stderr.len });
    return failedWith(alloc, .exited, "the helper exited with status {d}", .{status});
}

/// `std.process.run` returns spawn and pipe-read errors in one set, and some
/// names appear in both, so any other error counts as the helper not running.
fn runError(alloc: std.mem.Allocator, timeout_ms: u32, err: std.process.RunError) std.mem.Allocator.Error!Result {
    return switch (err) {
        error.StreamTooLong => failedWith(alloc, .output_too_large, "the helper printed more output than fx reads", .{}),
        error.Timeout => failedWith(alloc, .timed_out, "the helper did not finish within {d} ms", .{timeout_ms}),
        error.OutOfMemory => error.OutOfMemory,
        else => failedWith(alloc, .spawn_failed, "the helper could not be run: {s}", .{@errorName(err)}),
    };
}

fn failedWith(alloc: std.mem.Allocator, failure: Failure, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!Result {
    debug_trace.logf("command_helper", "run failed kind={s}", .{@tagName(failure)});
    const full = try alloc.print(fmt, args);
    defer alloc.free(full);
    const message = try alloc.dupe(u8, text_utils.utf8PrefixByBytes(full, max_message_bytes));
    return .{ .failed = .{ .failure = failure, .message = message } };
}

fn expectWithinLimits(output: Output) !void {
    try std.testing.expect(output.token.len >= 1 and output.token.len <= max_token_bytes);
    for (output.token) |byte| try std.testing.expect(byte >= 0x21 and byte <= 0x7e);
    try std.testing.expect(output.headers.len <= max_headers);
    for (output.headers) |header| {
        try std.testing.expect(!configured_provider.is_reserved_header(header.name));
        try std.testing.expect(header.value.len <= max_header_value_bytes);
        for (header.value) |byte| try std.testing.expect(byte >= 0x20 and byte <= 0x7e);
    }
}

fn expectRefused(bytes: []const u8, expected: DecodeError) !void {
    var output = decode(std.testing.allocator, bytes) catch |err| {
        try std.testing.expectEqual(expected, err);
        return;
    };
    output.deinit(std.testing.allocator);
    return error.TestUnexpectedResult;
}

fn tokenJson(buffer: []u8, token_len: usize) []const u8 {
    const prefix = "{\"token\":\"";
    const suffix = "\"}";
    @memcpy(buffer[0..prefix.len], prefix);
    @memset(buffer[prefix.len..][0..token_len], 'a');
    @memcpy(buffer[prefix.len + token_len ..][0..suffix.len], suffix);
    return buffer[0 .. prefix.len + token_len + suffix.len];
}

fn headersJson(comptime count: usize) []const u8 {
    return comptime blk: {
        var text: []const u8 = "{\"token\":\"t\",\"headers\":{";
        for (0..count) |i| {
            if (i > 0) text = text ++ ",";
            text = text ++ std.fmt.comptimePrint("\"X-H{d}\":\"v\"", .{i});
        }
        break :blk text ++ "}}";
    };
}

fn expectFailure(result: *Result, expected: Failure) ![]const u8 {
    switch (result.*) {
        .ok => return error.TestUnexpectedResult,
        .failed => |failed| {
            try std.testing.expectEqual(expected, failed.failure);
            return failed.message;
        },
    }
}

const test_timeout_ms: u32 = 5_000;

test "decode reads a minimal helper output" {
    var output = try decode(std.testing.allocator, "{\"token\":\"t\"}");
    defer output.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("t", output.token);
    try std.testing.expectEqual(@as(?i64, null), output.expires_at_s);
    try std.testing.expectEqual(@as(usize, 0), output.headers.len);
}

test "decode reads expiry and headers" {
    var output = try decode(std.testing.allocator, "{\"token\":\"abc\",\"expires_at\":1700000000,\"headers\":{\"X-Team\":\"blue\"}}");
    defer output.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc", output.token);
    try std.testing.expectEqual(@as(?i64, 1700000000), output.expires_at_s);
    try std.testing.expectEqual(@as(usize, 1), output.headers.len);
    try std.testing.expectEqualStrings("X-Team", output.headers[0].name);
    try std.testing.expectEqualStrings("blue", output.headers[0].value);
    try expectWithinLimits(output);
}

test "decode ignores fields it does not use" {
    var output = try decode(std.testing.allocator, " {\"token\":\"t\",\"model\":\"m\",\"nested\":{\"a\":[1,2]}}\n");
    defer output.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("t", output.token);
}

test "decode accepts a token of exactly max_token_bytes" {
    var json: [max_token_bytes + 16]u8 = undefined;
    var output = try decode(std.testing.allocator, tokenJson(&json, max_token_bytes));
    defer output.deinit(std.testing.allocator);
    try std.testing.expectEqual(max_token_bytes, output.token.len);
}

test "decode accepts the most headers allowed" {
    var output = try decode(std.testing.allocator, headersJson(max_headers));
    defer output.deinit(std.testing.allocator);
    try std.testing.expectEqual(max_headers, output.headers.len);
}

test "decode refuses malformed helper output" {
    try expectRefused("", error.NotJson);
    try expectRefused("token", error.NotJson);
    try expectRefused("{\"token\":\"t\"} x", error.NotJson);
    try expectRefused("[\"t\"]", error.NotAnObject);
    try expectRefused("\"t\"", error.NotAnObject);
    try expectRefused("{}", error.MissingToken);
    try expectRefused("{\"token\":5}", error.MissingToken);
    try expectRefused("{\"token\":\"\"}", error.BadToken);
    try expectRefused("{\"token\":\"a b\"}", error.BadToken);
    try expectRefused("{\"token\":\"a\\u0001\"}", error.BadToken);
    try expectRefused("{\"token\":\"t\",\"headers\":[]}", error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"headers\":{\"Authorization\":\"x\"}}", error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"headers\":{\"content-TYPE\":\"x\"}}", error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"headers\":{\"X A\":\"x\"}}", error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"headers\":{\"X-A\":5}}", error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"headers\":{\"X-A\":\"a\\u0001\"}}", error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"headers\":{\"X-A\":\"1\",\"x-a\":\"2\"}}", error.BadHeaders);
    try expectRefused(headersJson(max_headers + 1), error.BadHeaders);
    try expectRefused("{\"token\":\"t\",\"expires_at\":-1}", error.BadExpiry);
    try expectRefused("{\"token\":\"t\",\"expires_at\":0}", error.BadExpiry);
    try expectRefused("{\"token\":\"t\",\"expires_at\":1099511627776}", error.BadExpiry);
    try expectRefused("{\"token\":\"t\",\"expires_at\":1.5}", error.BadExpiry);
    try expectRefused("{\"token\":\"t\",\"expires_at\":\"1700000000\"}", error.BadExpiry);
}

test "decode refuses a token over max_token_bytes" {
    var json: [max_token_bytes + 16]u8 = undefined;
    try expectRefused(tokenJson(&json, max_token_bytes + 1), error.BadToken);
}

test "decoding or refusing a helper's output gives back no block that still holds its token" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var output = try decode(alloc, "{\"token\":\"SECRET_MARK_token\",\"headers\":{\"X-Team\":\"SECRET_MARK_header\"}}");
        output.deinit(alloc);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expectError(error.BadExpiry, decode(scan.allocator(), "{\"token\":\"SECRET_MARK_token\",\"expires_at\":-1}"));
        try scan.expectWiped();
    }
}

test "run returns the token a helper prints" {
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "printf '%s' '{\"token\":\"tok-123\"}'" }, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .ok => |output| try std.testing.expectEqualStrings("tok-123", output.token),
        .failed => return error.TestUnexpectedResult,
    }
}

test "run reports a non-zero exit with the helper's status" {
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "printf 'no session\\n' >&2; exit 3" }, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    const message = try expectFailure(&result, .exited);
    try std.testing.expectEqualStrings("the helper exited with status 3", message);
}

test "run names only the exit status of a failed helper, never a token its stderr echoes" {
    // A custom connection's token has no shape a mask can know, so no byte of
    // the helper's stderr reaches the message.
    for ([_][]const u8{ "fxsentinel-d7-cmderr-001", "vck_fxsentinel0d7cmderr0002" }) |token| {
        const script = try std.testing.allocator.print("printf 'auth failed for Bearer {s}\\n' >&2; exit 1", .{token});
        defer std.testing.allocator.free(script);
        var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", script }, null, null, test_timeout_ms);
        defer result.deinit(std.testing.allocator);
        const message = try expectFailure(&result, .exited);
        try std.testing.expectEqualStrings("the helper exited with status 1", message);
    }
}

test "run keeps escape sequences out of a failure message" {
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "printf 'bad\\033[31mred\\n' >&2; exit 2" }, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    const message = try expectFailure(&result, .exited);
    try std.testing.expect(std.mem.findScalar(u8, message, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, message, "status 2") != null);
}

test "run stops a helper that prints more than max_output_bytes" {
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "head -c 20000 /dev/zero" }, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    _ = try expectFailure(&result, .output_too_large);
}

test "run stops a helper that outlives its timeout" {
    const started_ms = io_mod.milliTimestamp();
    var result = try run(std.testing.allocator, &.{ "sleep", "5" }, null, null, 200);
    defer result.deinit(std.testing.allocator);
    _ = try expectFailure(&result, .timed_out);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 2_000);
}

test "run reports a helper that cannot be started" {
    var result = try run(std.testing.allocator, &.{"fx-missing-sign-in-helper"}, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    _ = try expectFailure(&result, .spawn_failed);
}

test "run refuses a helper that prints no token" {
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "printf garbage" }, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    _ = try expectFailure(&result, .unreadable_output);
}

test "running a helper gives back no block that still holds its output" {
    // ReleaseScan moves every block that grows or shrinks, so the read
    // buffers show in every build mode. A buffer freed unread, on a time
    // limit or an allocation failure, shows only in ReleaseFast and
    // ReleaseSmall, since safe modes overwrite every freed block.
    const testing_allocator = @import("../shared/testing_allocator.zig");
    // A token over 1 KiB, so the read buffer grows while the helper prints it.
    const long_token = "printf '{\"token\":\"SECRET_MARK'; head -c 2048 /dev/zero | tr '\\0' a; printf '\"}'";
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        {
            var result = try run(alloc, &.{ "/bin/sh", "-c", long_token }, null, null, test_timeout_ms);
            defer result.deinit(alloc);
            switch (result) {
                .ok => |output| try std.testing.expectEqual("SECRET_MARK".len + 2048, output.token.len),
                .failed => return error.TestUnexpectedResult,
            }
        }
        try scan.expectWiped();
    }
    const Refusal = struct { script: []const u8, timeout_ms: u32, failure: Failure };
    for ([_]Refusal{
        .{ .script = "printf SECRET_MARK; head -c 20000 /dev/zero", .timeout_ms = test_timeout_ms, .failure = .output_too_large },
        .{ .script = "printf SECRET_MARK; exec sleep 5", .timeout_ms = 200, .failure = .timed_out },
        // The failure message leaves stderr out; its read buffer still goes back wiped.
        .{ .script = "printf 'no session\\nSECRET_MARK\\n' >&2; exit 3", .timeout_ms = test_timeout_ms, .failure = .exited },
    }) |refusal| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        {
            var result = try run(alloc, &.{ "/bin/sh", "-c", refusal.script }, null, null, refusal.timeout_ms);
            defer result.deinit(alloc);
            _ = try expectFailure(&result, refusal.failure);
        }
        try scan.expectWiped();
    }
    // Each allocation that can fail, failed in turn.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var failing: std.testing.FailingAllocator = .init(scan.allocator(), .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        if (run(alloc, &.{ "/bin/sh", "-c", long_token }, null, null, test_timeout_ms)) |finished| {
            var result = finished;
            result.deinit(alloc);
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(@as(usize, 0), scan.holding);
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(fail_index > 0);
}

test "cancel stops a running helper" {
    const Canceller = struct {
        flag: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            io_mod.sleep(100 * std.time.ns_per_ms);
            self.flag.store(true, .release);
        }
    };

    var cancel = std.atomic.Value(bool).init(false);
    var canceller = Canceller{ .flag = &cancel };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
    // The canceller reads `cancel` on this stack, so it is joined on every exit, also when `run` fails.
    defer thread.join();
    const started_ms = io_mod.milliTimestamp();
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "exec sleep 5" }, null, &cancel, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    _ = try expectFailure(&result, .cancelled);
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 2_000);
}

test "run stops what a helper started when the helper outlives its timeout" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try backgroundChildScript(alloc, &tmp);
    defer alloc.free(script);
    var result = try run(alloc, &.{ "/bin/sh", "-c", script }, null, null, 1_000);
    defer result.deinit(alloc);
    _ = try expectFailure(&result, .timed_out);
    try expectBackgroundChildGone(alloc, &tmp);
}

test "cancel stops what a running helper started" {
    const Canceller = struct {
        flag: *std.atomic.Value(bool),
        tmp: *std.testing.TmpDir,

        // Cancels once the helper has started its child, so the cancel
        // always finds that child running.
        fn run(self: *@This()) void {
            const deadline_ms = io_mod.milliTimestamp() + 5_000;
            while (io_mod.milliTimestamp() < deadline_ms) {
                if (self.tmp.dir.access(std.testing.io, "bg.pid", .{})) |_| break else |_| {}
                // The helper gives no signal but the file, so this polls for it.
                io_mod.sleep(10 * std.time.ns_per_ms);
            }
            self.flag.store(true, .release);
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script = try backgroundChildScript(alloc, &tmp);
    defer alloc.free(script);
    var cancel = std.atomic.Value(bool).init(false);
    var canceller = Canceller{ .flag = &cancel, .tmp = &tmp };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
    // The canceller reads `cancel` and `tmp` on this stack, so it is joined on every exit, also when `run` fails.
    defer thread.join();
    var result = try run(alloc, &.{ "/bin/sh", "-c", script }, null, &cancel, test_timeout_ms);
    defer result.deinit(alloc);
    _ = try expectFailure(&result, .cancelled);
    try expectBackgroundChildGone(alloc, &tmp);
}

/// A helper that starts `sleep 61` in the background, writes its pid to
/// `bg.pid` in `tmp`, and then waits. The caller frees the script.
fn backgroundChildScript(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    return alloc.print("sleep 61 & echo $! > '{s}/bg.pid'.$$.part && mv '{s}/bg.pid'.$$.part '{s}/bg.pid'; exec sleep 60", .{ dir, dir, dir });
}

/// Fails unless the helper's background child is gone within 2 seconds. A
/// child that was killed but that no parent has reaped yet, or that its
/// parent is reaping now, counts as gone (`process_tree.linuxStateHasExited`).
fn expectBackgroundChildGone(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !void {
    const io = std.testing.io;
    const text = try tmp.dir.readFileAlloc(io, "bg.pid", alloc, .limited(64));
    defer alloc.free(text);
    // A pid that does not name one process fails here: `ps -p 0` lists nothing, so the check would pass, and pid 1 never goes.
    const pid = try testing_pid.parse(text);
    // `ps` gets the number, not the file's text: procps cannot parse `0123` and lists nothing, as for a pid that is gone.
    var pid_buf: [16]u8 = undefined;
    const pid_text = try std.mem.print(&pid_buf, "{d}", .{pid});
    const deadline_ms = io_mod.milliTimestamp() + 2_000;
    while (true) {
        const ps = try std.process.run(alloc, io, .{ .argv = &.{ "ps", "-o", "stat=", "-p", pid_text } });
        defer alloc.free(ps.stdout);
        defer alloc.free(ps.stderr);
        const stat = std.mem.trim(u8, ps.stdout, " \n");
        if (stat.len == 0 or process_tree.linuxStateHasExited(stat[0])) return;
        if (io_mod.milliTimestamp() >= deadline_ms) return error.TestUnexpectedResult;
        // A killed process gives no signal to a process that is not its
        // parent, so this polls `ps` until it is gone.
        io_mod.sleep(20 * std.time.ns_per_ms);
    }
}

test "the background child check refuses a pid file that names no one process" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "1\n", "0\n", "-1\n", "\n" }) |text| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bg.pid", .data = text });
        try std.testing.expectError(error.NotOneProcess, expectBackgroundChildGone(std.testing.allocator, &tmp));
    }
}

test "the background child check asks ps about the pid it read, so leading zeros do not make a live process look gone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // This test's own process stays alive for the whole check.
    var buf: [32]u8 = undefined;
    const text = try std.mem.print(&buf, "000{d}\n", .{std.c.getpid()});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bg.pid", .data = text });
    try std.testing.expectError(error.TestUnexpectedResult, expectBackgroundChildGone(std.testing.allocator, &tmp));
}

test "command helper output decodes or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"token\":\"t\"}",
            "{\"token\":\"abc\",\"expires_at\":1700000000,\"headers\":{\"X-Team\":\"blue\"}}",
            "{\"token\":\"abc\",\"model\":\"m\",\"nested\":[1,{\"a\":null}]}",
            "{\"token\":\"a b\"}",
            "{\"token\":\"t\",\"headers\":{\"Authorization\":\"x\"}}",
            "{\"token\":\"t\",\"expires_at\":-1}",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").command_auth_output.*),
    });
}

test "every saved input of the command_auth_output fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").command_auth_output, command_auth_output_buffer_bytes);
}

/// The most bytes of an input that `fuzzDecode` reads. A saved input past it
/// reads as empty.
const command_auth_output_buffer_bytes = 4096;

fn fuzzDecode(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [command_auth_output_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var output = decode(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer output.deinit(alloc);
    try expectWithinLimits(output);
}

const EnvEntry = struct { [:0]const u8, ?[:0]const u8 };
const TraceMode = enum { ok, exited, env_failed };
const test_sentinel_len = 37;
const test_unset_mark = "__UNSET__";
const test_stderr_sentinel = "fxsentinel-stderr-secret";
const test_sentinel_gem_dup: [:0]const u8 = "fxsentinel-gem-gamma4-unique-pad-0004";
const test_own_creds = [_][:0]const u8{ "AI_GATEWAY_API_KEY", "GEMINI_API_KEY" };
const test_own_sentinels = [_][:0]const u8{
    "fxsentinel-gw-alpha01-unique-pad-0001",
    "fxsentinel-gem-gamma3-unique-pad-0003",
};
const test_oidc_name: [:0]const u8 = "VERCEL_OIDC_TOKEN";
const test_oidc_sentinel: [:0]const u8 = "fxsentinel-oidc-beta2-unique-pad-0002";
const test_bridge_entries = [_]EnvEntry{
    .{ "FX_SOCKET", "/tmp/fx-outer-bridge-sock" },
    .{ "FX_MCP_CALL_SOCKET", "/tmp/fx-outer-bridge-sock" },
    .{ "FX_TOKEN", "fxsentinel-bridge-tok" },
    .{ "FX_MCP_CALL_TOKEN", "fxsentinel-bridge-tok" },
};
const test_near_misses = [_][:0]const u8{
    "ai_gateway_api_key", "Ai_Gateway_Api_Key",   "AI_GATEWAY_API_KEY_EXTRA", "MY_AI_GATEWAY_API_KEY",
    "gemini_api_key",     "GEMINI_API_KEY_EXTRA", "vercel_oidc_token",        "VERCEL_OIDC_TOKEN_EXTRA",
};

comptime {
    std.debug.assert(test_stderr_sentinel.len == 24 and child_env.own_credential_names.len == 2);
    for (child_env.own_credential_names, test_own_creds) |a, b| std.debug.assert(std.mem.eql(u8, a, b));
    std.debug.assert(std.mem.eql(u8, child_env.vercel_oidc_token_name, test_oidc_name));
    for (test_own_sentinels ++ .{ test_oidc_sentinel, test_sentinel_gem_dup }) |s| std.debug.assert(s.len == test_sentinel_len);
    for (test_own_creds ++ .{test_oidc_name} ++ test_near_misses) |k| std.debug.assert(k.len != test_sentinel_len);
    for (test_bridge_entries) |e| std.debug.assert(e[0].len != test_sentinel_len and e[1].?.len != test_sentinel_len);
    for ([_][]const u8{ "CMD_HELPER_TEST_KEEP", "CMD_HELPER_TEST_KEEP_EMPTY", "keep-val", "near-keep" }) |s| {
        std.debug.assert(s.len != test_sentinel_len);
    }
}

const env_probe_script =
    \\#!/bin/sh
    \\d="$1"; tf="$2"; n="$3"; m="$4"; shift 4
    \\s=$(grep -c 'event=env_prepared' "$tf" 2>/dev/null || true)
    \\printf '%s' "${s:-0}" > "$d/seen"; : > "$d/probe"
    \\for k in "$@"; do eval "v=\${$k-__UNSET__}"; printf '%s=%s\n' "$k" "$v" >> "$d/probe"; done
    \\if [ "$m" = "fail" ]; then printf 'fxsentinel-stderr-secret' >&2; exit 3; fi
    \\printf '{"token":"tok-%s"}\n' "$n"
    \\
;

const ZeroCheckAllocator = struct {
    watch_len: usize,
    non_zero_frees: usize = 0,
    seen_len_zeroed: usize = 0,
    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = freeFn,
    };
    fn allocator(self: *ZeroCheckAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn allocFn(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }
    fn freeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ZeroCheckAllocator = @ptrCast(@alignCast(ctx));
        if (std.mem.findNone(u8, buf, &.{0}) != null) {
            self.non_zero_frees += 1;
        } else if (buf.len == self.watch_len) self.seen_len_zeroed += 1;
        std.testing.allocator.rawFree(buf, alignment, ret_addr);
    }
};

/// Updates both libc `environ` and `io_mod`'s map, restoring prior libc values on `restore`.
/// On Linux, `Threaded.processSpawn` reads startup `init.environ`, so direct leaked-credential
/// coverage for `environ_map = null` there comes from the E2E suite.
const EnvHarness = struct {
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const Detach = struct {
        var detached: bool = false;
    };
    const Saved = struct { name: [:0]u8, prev: ?[:0]u8 };
    alloc: std.mem.Allocator,
    view: std.process.Environ.Map,
    saved: std.ArrayList(Saved) = .empty,

    fn init(alloc: std.mem.Allocator) !EnvHarness {
        if (!Detach.detached) detach: {
            for (0..32) |i| {
                var buf: [32]u8 = undefined;
                const s = std.mem.print(&buf, "CMD_HELPER_TEST_DETACH_{d}", .{i}) catch unreachable;
                buf[s.len] = 0;
                const name: [:0]const u8 = buf[0..s.len :0];
                if (std.c.getenv(name.ptr) != null) continue;
                if (c.setenv(name.ptr, "1", 1) != 0) return error.SetenvFailed;
                _ = c.unsetenv(name.ptr);
                Detach.detached = true;
                break :detach;
            }
            @panic("all detach env slots set");
        }
        var view = std.process.Environ.Map.init(alloc);
        errdefer view.deinit();
        try view.put("PATH", if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "/usr/bin:/bin");
        return .{ .alloc = alloc, .view = view };
    }

    fn set(self: *EnvHarness, name: [:0]const u8, value: ?[:0]const u8) !void {
        const seen = for (self.saved.items) |it| {
            if (std.mem.eql(u8, it.name, name)) break true;
        } else false;
        if (!seen) {
            const nc = try self.alloc.dupeSentinel(u8, name, 0);
            errdefer self.alloc.free(nc);
            const prev = if (std.c.getenv(name.ptr)) |p|
                try self.alloc.dupeSentinel(u8, std.mem.sliceTo(p, 0), 0)
            else
                null;
            errdefer if (prev) |v| self.alloc.free(v);
            try self.saved.append(self.alloc, .{ .name = nc, .prev = prev });
        }
        if (value) |v| {
            try self.view.put(name, v);
            if (c.setenv(name.ptr, v.ptr, 1) != 0) return error.SetenvFailed;
        } else {
            _ = self.view.swapRemove(name);
            if (std.c.getenv(name.ptr) != null and c.unsetenv(name.ptr) != 0) return error.UnsetenvFailed;
        }
    }

    fn restore(self: *EnvHarness) void {
        io_mod.resetEnvironForTest();
        while (self.saved.pop()) |it| {
            if (it.prev) |v| {
                _ = c.setenv(it.name.ptr, v.ptr, 1);
                self.alloc.free(v);
            } else _ = c.unsetenv(it.name.ptr);
            self.alloc.free(it.name);
        }
        self.saved.deinit(self.alloc);
        self.view.deinit();
    }
};

fn isTestOwnCred(name: []const u8) bool {
    for (child_env.own_credential_names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn findOrFail(haystack: []const u8, needle: []const u8) !usize {
    return std.mem.find(u8, haystack, needle) orelse error.TestUnexpectedResult;
}

fn lookupProbe(probe: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, probe, '\n');
    while (lines.next()) |line| {
        if (line.len > key.len and std.mem.startsWith(u8, line, key) and line[key.len] == '=') {
            return line[key.len + 1 ..];
        }
    }
    return null;
}

fn expectHelperTrace(slice: []const u8, sentinels: []const []const u8, stripped: usize, mode: TraceMode) !void {
    errdefer std.debug.print("unexpected trace:\n{s}\n", .{slice});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, slice, "event=env_prepared"));
    for (sentinels) |s| if (s.len > 0) try std.testing.expect(std.mem.find(u8, slice, s) == null);
    var pbuf: [128]u8 = undefined;
    const want_prep = if (mode == .env_failed)
        "event=env_prepared v=1 source=cloned outcome=failed stripped=0 err=EnvironmentUnavailable\n"
    else
        try std.mem.print(&pbuf, "event=env_prepared v=1 source=cloned outcome=ok stripped={d}\n", .{stripped});
    const prep = try findOrFail(slice, want_prep);
    const comp = std.mem.find(u8, slice, "event=run_completed v=1 outcome=ok\n");
    if (mode == .ok) {
        try std.testing.expect(prep < (comp orelse return error.TestUnexpectedResult));
        return;
    }
    try std.testing.expect(comp == null);
    const rf_tag = if (mode == .exited) "run failed kind=exited\n" else "run failed kind=spawn_failed\n";
    const rf = try findOrFail(slice, rf_tag);
    if (mode == .exited) {
        const ex = try findOrFail(slice, "helper exited status=3 stderr_bytes=24\n");
        try std.testing.expect(prep < ex and ex < rf);
    } else try std.testing.expect(prep < rf);
}

const ProbeSpec = struct {
    label: []const u8,
    entries: []const EnvEntry = &.{},
    bridge: bool = false,
    near_misses: bool = false,
    expect_fail: bool = false,
};

const ProbeFixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    dir: []u8,
    script: []u8,
    trace: debug_trace.TestTraceFile,
    offset: usize = 0,
    prior_prepared: usize = 0,

    fn init(a: std.mem.Allocator, log_name: []const u8) !ProbeFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "probe.sh", .data = env_probe_script });
        const dir = try io_mod.dirRealpathAlloc(a, tmp.dir, ".");
        errdefer a.free(dir);
        const script = try std.Io.Dir.path.join(a, &.{ dir, "probe.sh" });
        errdefer a.free(script);
        return .{
            .alloc = a,
            .tmp = tmp,
            .dir = dir,
            .script = script,
            .trace = try debug_trace.TestTraceFile.start(a, log_name, "command_helper"),
        };
    }

    fn deinit(self: *ProbeFixture) void {
        self.trace.deinit(self.alloc);
        self.alloc.free(self.script);
        self.alloc.free(self.dir);
        self.tmp.cleanup();
    }

    fn runCase(self: *ProbeFixture, spec: ProbeSpec) !void {
        const a = self.alloc;
        var harness = try EnvHarness.init(a);
        defer harness.restore();
        for (test_own_creds ++ .{test_oidc_name}) |k| try harness.set(k, null);
        for (test_bridge_entries) |e| try harness.set(e[0], if (spec.bridge) e[1] else null);
        for (test_near_misses) |k| try harness.set(k, if (spec.near_misses) "near-keep" else null);
        for ([_][:0]const u8{ "CMD_HELPER_TEST_KEEP", "CMD_HELPER_TEST_KEEP_EMPTY" }) |k| try harness.set(k, null);
        var expects: std.ArrayList(EnvEntry) = .empty;
        defer expects.deinit(a);
        var sents: std.ArrayList([]const u8) = .empty;
        defer sents.deinit(a);
        var stripped: usize = 0;
        var min_zeroed: usize = 0;
        for (test_own_creds) |k| try expects.append(a, .{ k, null });
        var oidc_set = false;
        for (spec.entries) |e| {
            try harness.set(e[0], e[1]);
            if (isTestOwnCred(e[0])) {
                if (e[1]) |v| {
                    stripped += 1;
                    if (v.len > 0) try sents.append(a, v);
                    min_zeroed += @intFromBool(v.len == test_sentinel_len);
                }
            } else {
                if (std.mem.eql(u8, e[0], test_oidc_name)) {
                    oidc_set = true;
                    if (e[1]) |v| {
                        if (v.len > 0) try sents.append(a, v);
                        min_zeroed += @intFromBool(v.len == test_sentinel_len);
                    }
                }
                try expects.append(a, e);
            }
        }
        if (!oidc_set) try expects.append(a, .{ test_oidc_name, null });
        if (spec.bridge) for (test_bridge_entries) |e| try expects.append(a, .{ e[0], null });
        if (spec.near_misses) for (test_near_misses) |k| try expects.append(a, .{ k, "near-keep" });
        io_mod.setEnvironMap(&harness.view);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        const m_arg: []const u8 = if (spec.expect_fail) "fail" else "ok";
        try argv.appendSlice(a, &.{ "/bin/sh", self.script, self.dir, self.trace.path, spec.label, m_arg });
        for (expects.items) |e| try argv.append(a, e[0]);
        try argv.append(a, "PATH");
        for ([_][]const u8{ "probe", "seen" }) |f| {
            self.tmp.dir.deleteFile(std.testing.io, f) catch |err| if (err != error.FileNotFound) return err;
        }
        var zc: ZeroCheckAllocator = .{ .watch_len = test_sentinel_len };
        const ra = if (spec.expect_fail) a else zc.allocator();
        {
            var res = try run(ra, argv.items, null, null, test_timeout_ms);
            defer res.deinit(ra);
            var tbuf: [64]u8 = undefined;
            if (spec.expect_fail) {
                try std.testing.expectEqualStrings("the helper exited with status 3", try expectFailure(&res, .exited));
            } else switch (res) {
                .ok => |out| {
                    try std.testing.expectEqualStrings(try std.mem.print(&tbuf, "tok-{s}", .{spec.label}), out.token);
                },
                .failed => return error.TestUnexpectedResult,
            }
        }
        const probe = try self.tmp.dir.readFileAlloc(std.testing.io, "probe", a, .limited(64 * 1024));
        defer a.free(probe);
        const seen_raw = try self.tmp.dir.readFileAlloc(std.testing.io, "seen", a, .limited(64));
        defer a.free(seen_raw);
        const full = try self.trace.read(a, 256 * 1024);
        defer a.free(full);
        const slice = full[self.offset..];
        self.offset = full.len;
        const want_seen = self.prior_prepared + 1;
        self.prior_prepared += std.mem.count(u8, slice, "event=env_prepared");
        errdefer std.debug.print("[{s}] probe:\n{s}trace:\n{s}\n", .{ spec.label, probe, slice });
        if (spec.expect_fail) {
            try std.testing.expect(std.mem.find(u8, slice, test_stderr_sentinel) == null);
        } else try std.testing.expect(zc.non_zero_frees == 0 and zc.seen_len_zeroed >= min_zeroed);
        try std.testing.expectEqual(want_seen, try std.fmt.parseInt(usize, std.mem.trim(u8, seen_raw, " \r\n"), 10));
        for (expects.items) |e| {
            try std.testing.expectEqualStrings(e[1] orelse test_unset_mark, lookupProbe(probe, e[0]).?);
        }
        try std.testing.expectEqualStrings(harness.view.get("PATH").?, lookupProbe(probe, "PATH").?);
        try expectHelperTrace(slice, sents.items, stripped, if (spec.expect_fail) .exited else .ok);
    }
};

const FakeEnvChild = struct {
    var calls: usize = 0;
    var fail_read: bool = false;
    var env_ok: bool = false;
    var expected: ?*const std.process.Environ.Map = null;

    fn reset(fail: bool, exp: ?*const std.process.Environ.Map) void {
        calls = 0;
        fail_read = fail;
        env_ok = false;
        expected = exp;
    }

    fn readEnv(a: std.mem.Allocator) io_mod.CloneEnvironMapError!std.process.Environ.Map {
        return if (fail_read) error.EnvironmentUnavailable else io_mod.cloneEnvironMap(a);
    }

    fn runChild(
        a: std.mem.Allocator,
        _: std.Io,
        opts: *const bounded_process.Options,
    ) std.process.RunError!std.process.RunResult {
        calls += 1;
        const env = opts.environ_map orelse return error.Unexpected;
        const exp = expected orelse unreachable;
        env_ok = env.count() == exp.count();
        for (child_env.own_credential_names) |n| env_ok = env_ok and env.get(n) == null;
        var it = exp.iterator();
        while (it.next()) |e| {
            env_ok = env_ok and if (env.get(e.key_ptr.*)) |g| std.mem.eql(u8, g, e.value_ptr.*) else false;
        }
        const stdout = try a.dupe(u8, "{\"token\":\"tok-fake\"}");
        errdefer a.free(stdout);
        return .{ .term = .{ .exited = 0 }, .stdout = stdout, .stderr = try a.dupe(u8, "") };
    }
};

const FakeCase = struct {
    fail: bool = false,
    exp: *const std.process.Environ.Map,
    stripped: usize = 0,
    min_zeroed: usize = 0,
    sents: []const []const u8 = &.{},
};

fn runFakeCase(a: std.mem.Allocator, trace: *const debug_trace.TestTraceFile, off: *usize, fc: FakeCase) !void {
    FakeEnvChild.reset(fc.fail, fc.exp);
    defer FakeEnvChild.reset(false, null);
    var zc: ZeroCheckAllocator = .{ .watch_len = test_sentinel_len };
    // failedWith allocates its plain error string via raw alloc (not Wiping).
    const ra = if (fc.fail) a else zc.allocator();
    {
        var res = try runWith(ra, &.{"/bin/sh"}, null, null, 1_000, FakeEnvChild.readEnv, FakeEnvChild.runChild);
        defer res.deinit(ra);
        if (fc.fail) {
            try std.testing.expectEqualStrings(
                "the helper environment could not be read: EnvironmentUnavailable",
                try expectFailure(&res, .spawn_failed),
            );
            try std.testing.expectEqual(@as(usize, 0), FakeEnvChild.calls);
        } else {
            switch (res) {
                .ok => |out| try std.testing.expectEqualStrings("tok-fake", out.token),
                .failed => return error.TestUnexpectedResult,
            }
            try std.testing.expect(FakeEnvChild.calls == 1 and FakeEnvChild.env_ok);
        }
    }
    if (!fc.fail) try std.testing.expect(zc.non_zero_frees == 0 and zc.seen_len_zeroed >= fc.min_zeroed);
    const full = try trace.read(a, 256 * 1024);
    defer a.free(full);
    const slice = full[off.*..];
    off.* = full.len;
    try expectHelperTrace(slice, fc.sents, fc.stripped, if (fc.fail) .env_failed else .ok);
}

fn putEnvBoth(a: *std.process.Environ.Map, b: *std.process.Environ.Map, k: []const u8, v: []const u8) !void {
    try a.put(k, v);
    try b.put(k, v);
}

test "command helper strips built-in API keys and keeps VERCEL_OIDC_TOKEN" {
    var fx = try ProbeFixture.init(std.testing.allocator, "cmd-env.log");
    defer fx.deinit();
    const all_env = [_]EnvEntry{
        .{ test_own_creds[0], test_own_sentinels[0] },
        .{ test_own_creds[1], test_own_sentinels[1] },
        .{ test_oidc_name, test_oidc_sentinel },
    };
    const all_empty = [_]EnvEntry{
        .{ test_own_creds[0], "" },
        .{ test_own_creds[1], "" },
        .{ test_oidc_name, "" },
        .{ "CMD_HELPER_TEST_KEEP_EMPTY", "" },
    };
    const cases = [_]ProbeSpec{
        .{
            .label = "all-and-bridge",
            .entries = &(all_env ++ .{ .{ "CMD_HELPER_TEST_KEEP", "keep-val" }, .{ "CMD_HELPER_TEST_KEEP_EMPTY", "" } }),
            .bridge = true,
            .near_misses = true,
        },
        .{ .label = "keys-only", .entries = all_env[0..2] },
        .{ .label = "only-gw", .entries = all_env[0..1] },
        .{ .label = "only-gemini", .entries = all_env[1..2] },
        .{ .label = "only-oidc", .entries = all_env[2..3] },
        .{ .label = "only-oidc-empty", .entries = all_empty[2..3] },
        .{ .label = "all-empty", .entries = &all_empty },
        .{ .label = "none-set", .entries = &.{.{ "CMD_HELPER_TEST_KEEP", "keep-val" }} },
        .{ .label = "fail-stderr", .entries = &all_env, .expect_fail = true },
    };
    for (cases) |spec| fx.runCase(spec) catch |err| {
        std.debug.print("case {s} failed err={t}\n", .{ spec.label, err });
        return err;
    };
}

test "command helper real-spawn fuzz strips built-in credentials" {
    const seed: u64 = 0x5eed_c0de_1a2b_3c4d;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const a = std.testing.allocator;
    var fx = try ProbeFixture.init(a, "cmd-fuzz.log");
    defer fx.deinit();
    const users = [_][:0]const u8{ "CMD_HELPER_TEST_FUZZ_U0", "CMD_HELPER_TEST_FUZZ_U1", "CMD_HELPER_TEST_FUZZ_U2" };
    for (0..8) |trial| {
        var entries: std.ArrayList(EnvEntry) = .empty;
        defer entries.deinit(a);
        var owned: std.ArrayList([:0]u8) = .empty;
        defer {
            for (owned.items) |s| a.free(s);
            owned.deinit(a);
        }
        for (test_own_creds, test_own_sentinels) |k, s| {
            if (trial > 1 and !rng.boolean()) continue;
            const empty = if (trial == 0) true else if (trial == 1) false else rng.boolean();
            try entries.append(a, .{ k, if (empty) "" else s });
        }
        if (trial <= 1 or rng.boolean()) {
            const empty = if (trial == 0) true else if (trial == 1) false else rng.boolean();
            try entries.append(a, .{ test_oidc_name, if (empty) "" else test_oidc_sentinel });
        }
        const n = 1 + rng.uintLessThan(usize, users.len);
        for (users, 0..) |u, idx| {
            if (idx >= n) {
                try entries.append(a, .{ u, null });
                continue;
            }
            var vb: [32]u8 = undefined;
            const v = try a.dupeSentinel(u8, try std.mem.print(&vb, "val-{x}", .{rng.int(u32)}), 0);
            try owned.append(a, v);
            try entries.append(a, .{ u, v });
        }
        var lb: [32]u8 = undefined;
        const spec: ProbeSpec = .{
            .label = try std.mem.print(&lb, "fuzz-{d}", .{trial}),
            .entries = entries.items,
            .near_misses = rng.boolean(),
        };
        fx.runCase(spec) catch |err| {
            std.debug.print("real-spawn fuzz seed=0x{x} trial={d} err={t}\n", .{ seed, trial, err });
            return err;
        };
    }
}

test "command helper fails closed on non-OOM environment read error" {
    const a = std.testing.allocator;
    var trace = try debug_trace.TestTraceFile.start(a, "cmd-fail-closed.log", "command_helper");
    defer trace.deinit(a);
    var empty = std.process.Environ.Map.init(a);
    defer empty.deinit();
    var off: usize = 0;
    try runFakeCase(a, &trace, &off, .{ .fail = true, .exp = &empty });
}

test "command helper strips duplicate built-in credential entries from raw environ" {
    const a = std.testing.allocator;
    const raw = [_:null]?[*:0]const u8{
        child_env.gemini_api_key_name ++ "=" ++ test_own_sentinels[1],
        child_env.gemini_api_key_name ++ "=" ++ test_sentinel_gem_dup,
        child_env.vercel_oidc_token_name ++ "=" ++ test_oidc_sentinel,
        "CMD_HELPER_TEST_KEEP=ok",
    };
    io_mod.setRawEnviron(&raw);
    defer io_mod.resetEnvironForTest();
    var trace = try debug_trace.TestTraceFile.start(a, "cmd-dup-raw.log", "command_helper");
    defer trace.deinit(a);
    var exp = std.process.Environ.Map.init(a);
    defer exp.deinit();
    try exp.put(child_env.vercel_oidc_token_name, test_oidc_sentinel);
    try exp.put("CMD_HELPER_TEST_KEEP", "ok");
    var off: usize = 0;
    try runFakeCase(a, &trace, &off, .{
        .exp = &exp,
        .stripped = 1,
        .min_zeroed = 3,
        .sents = &.{ test_own_sentinels[1], test_sentinel_gem_dup, test_oidc_sentinel },
    });
}

test "command helper fuzz strips built-in credentials and traces outcomes" {
    const seed: u64 = 0x5eed_c0de_9b8a_7c6d;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const a = std.testing.allocator;
    const Map = std.process.Environ.Map;
    const users = [_][]const u8{
        "CMD_HELPER_TEST_RW_U0", "CMD_HELPER_TEST_RW_U1", "CMD_HELPER_TEST_RW_U2", "CMD_HELPER_TEST_RW_U3",
    };
    const sents = [_][]const u8{ test_own_sentinels[0], test_own_sentinels[1], test_oidc_sentinel };
    var trace = try debug_trace.TestTraceFile.start(a, "cmd-rw-fuzz.log", "command_helper");
    defer trace.deinit(a);
    var off: usize = 0;
    for (0..128) |trial| {
        var src = Map.init(a);
        defer src.deinit();
        var exp = Map.init(a);
        defer exp.deinit();
        var stripped: usize = 0;
        var min_zeroed: usize = 0;
        for (child_env.own_credential_names, test_own_sentinels) |k, s| if (rng.boolean()) {
            stripped += 1;
            const empty = rng.uintLessThan(u8, 4) == 0;
            try src.put(k, if (empty) "" else s);
            min_zeroed += @intFromBool(!empty);
        };
        if (rng.boolean()) {
            const empty = rng.uintLessThan(u8, 4) == 0;
            try putEnvBoth(&src, &exp, test_oidc_name, if (empty) "" else test_oidc_sentinel);
            min_zeroed += @intFromBool(!empty);
        }
        for (test_bridge_entries) |e| if (rng.boolean()) try putEnvBoth(&src, &exp, e[0], e[1].?);
        for (test_near_misses) |k| if (rng.uintLessThan(u8, 3) == 0) try putEnvBoth(&src, &exp, k, "near-keep");
        for (users) |u| if (rng.boolean()) {
            var vb: [32]u8 = undefined;
            const v = if (rng.uintLessThan(u8, 4) == 0) "" else try std.mem.print(&vb, "rw-{x}", .{rng.int(u32)});
            try putEnvBoth(&src, &exp, u, v);
        };
        io_mod.setEnvironMap(&src);
        defer io_mod.resetEnvironForTest();
        const fail_read = rng.uintLessThan(u8, 100) < 15;
        errdefer std.debug.print("runWith fuzz seed=0x{x} trial={d} fail={}\n", .{ seed, trial, fail_read });
        const fc: FakeCase = .{
            .fail = fail_read,
            .exp = &exp,
            .stripped = stripped,
            .min_zeroed = min_zeroed,
            .sents = &sents,
        };
        try runFakeCase(a, &trace, &off, fc);
    }
}

test "command helper OOM sweep leaves no unwiped frees" {
    const a = std.testing.allocator;
    var src = std.process.Environ.Map.init(a);
    defer src.deinit();
    var exp = std.process.Environ.Map.init(a);
    defer exp.deinit();
    for (test_own_creds, test_own_sentinels) |k, s| try src.put(k, s);
    try putEnvBoth(&src, &exp, test_oidc_name, test_oidc_sentinel);
    try putEnvBoth(&src, &exp, "CMD_HELPER_TEST_KEEP", "ok");
    io_mod.setEnvironMap(&src);
    defer io_mod.resetEnvironForTest();
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        FakeEnvChild.reset(false, &exp);
        defer FakeEnvChild.reset(false, null);
        var zc: ZeroCheckAllocator = .{ .watch_len = test_sentinel_len };
        var failing: std.testing.FailingAllocator = .init(zc.allocator(), .{ .fail_index = fail_index });
        const fa = failing.allocator();
        if (runWith(fa, &.{"/bin/sh"}, null, null, 1_000, io_mod.cloneEnvironMap, FakeEnvChild.runChild)) |r| {
            var res = r;
            res.deinit(fa);
            // 2 stripped API keys + 1 preserved VERCEL_OIDC_TOKEN, all wiped via secret.Wiping.
            try std.testing.expect(zc.non_zero_frees == 0 and zc.seen_len_zeroed >= 3);
            break;
        } else |err| try std.testing.expect(err == error.OutOfMemory and zc.non_zero_frees == 0);
    }
    try std.testing.expect(fail_index > 0);
}
