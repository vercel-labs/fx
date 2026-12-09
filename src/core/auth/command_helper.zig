//! Runs a custom connection's sign-in helper and decodes the token it prints.
//! The helper runs without a shell, under a deadline, with capped output and
//! a cancel flag. Its output holds a secret, so every copy is zeroed once it
//! is no longer needed.

const std = @import("std");
const configured_provider = @import("../config/configured_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const bounded_process = @import("../shared/bounded_process.zig");
const child_env = @import("../child_env/child_env.zig");
const env_secrets = @import("../config/env_secrets.zig");
const secret = @import("secret.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_pid = @import("../shared/testing_pid.zig");

pub const max_output_bytes: usize = 16 * 1024;
pub const max_stderr_bytes: usize = 4 * 1024;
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
pub fn decode(alloc: std.mem.Allocator, bytes: []const u8) DecodeError!Output {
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

/// Runs `argv` without a shell and returns the decoded token, or why none came.
/// The caller owns the result and calls `deinit`. A null `cwd` inherits fx's
/// directory, and a null `cancel_flag` means the run cannot be cancelled.
pub fn run(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    timeout_ms: u32,
) std.mem.Allocator.Error!Result {
    // The read buffers hold the helper's output as they grow, and on a time
    // limit or an output cap they are freed unread, so every block they give
    // back is wiped. They come straight from `alloc`, so `finishRun` frees
    // the output through it.
    // With the person's rule on, the helper starts without the secrets that
    // rule removes; off, it gets fx's own environment as before.
    const secrets = env_secrets.current();
    var environment: ?std.process.Environ.Map = if (secrets.remove) io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failedWith(alloc, .spawn_failed, "fx could not read its environment", .{}),
    } else null;
    defer if (environment) |*map| map.deinit();
    var removed_any = false;
    if (environment) |*map| {
        const counts = child_env.removeSecrets(map, secrets);
        env_secrets.traceRemoved("command_helper", counts);
        removed_any = counts.removed > 0;
    }
    var wiping: secret.Wiping = .init(alloc);
    const outcome = bounded_process.run(wiping.allocator(), io_mod.getIo(), .{
        .argv = argv,
        .cwd = cwd,
        .environ_map = if (environment) |*map| map else null,
        .stdout_limit = max_output_bytes,
        .stderr_limit = max_stderr_bytes,
        .timeout_ms = timeout_ms,
        .cancel = cancel_flag,
        .scrub_abandoned_stdout = true,
    });
    return switch (outcome) {
        .finished => |result| finishRun(alloc, timeout_ms, result, removed_any),
        .cancelled => failedWith(alloc, .cancelled, "the helper was cancelled", .{}),
        .unavailable => |err| failedWith(alloc, .spawn_failed, "the helper could not be run: {s}", .{@errorName(err)}),
    };
}

fn finishRun(
    alloc: std.mem.Allocator,
    timeout_ms: u32,
    result: std.process.RunError!std.process.RunResult,
    /// Whether `env_secrets.remove` took variables from the helper, which a
    /// failure then names.
    removed_secrets: bool,
) std.mem.Allocator.Error!Result {
    const process = result catch |err| return runError(alloc, timeout_ms, err);
    // A helper can echo its token in a diagnostic, so stderr is wiped too.
    defer secret.zeroAndFree(alloc, process.stderr);
    defer secret.zeroAndFree(alloc, process.stdout);
    return switch (process.term) {
        .exited => |status| if (status == 0)
            decodeStdout(alloc, process.stdout)
        else
            exitFailure(alloc, status, process.stderr, removed_secrets),
        .signal, .stopped => |signal| failedWith(alloc, .exited, "the helper was stopped by signal {d}", .{@backingInt(signal)}),
        .unknown => failedWith(alloc, .exited, "the helper ended abnormally", .{}),
    };
}

fn decodeStdout(alloc: std.mem.Allocator, stdout: []const u8) std.mem.Allocator.Error!Result {
    const output = decode(alloc, stdout) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failedWith(alloc, .unreadable_output, "the helper did not print a valid token: {s}", .{@errorName(err)}),
    };
    return .{ .ok = output };
}

fn exitFailure(alloc: std.mem.Allocator, status: u8, stderr: []const u8, removed_secrets: bool) std.mem.Allocator.Error!Result {
    debug_trace.logf("command_helper", "helper exited status={d}", .{status});
    const line = firstLine(stderr);
    const hint: []const u8 = if (removed_secrets) "; " ++ env_secrets.helper_hint else "";
    if (line.len == 0) return failedWith(alloc, .exited, "the helper exited with status {d}{s}", .{ status, hint });
    return failedWith(alloc, .exited, "the helper exited with status {d}: {f}{s}", .{ status, text_utils.terminalSafe(line), hint });
}

fn firstLine(stderr: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, stderr, '\n') orelse stderr.len;
    return std.mem.trim(u8, stderr[0..end], " \t\r");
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

test "run reports a non-zero exit with the helper's first stderr line" {
    var result = try run(std.testing.allocator, &.{ "/bin/sh", "-c", "printf 'no session\\n' >&2; exit 3" }, null, null, test_timeout_ms);
    defer result.deinit(std.testing.allocator);
    const message = try expectFailure(&result, .exited);
    try std.testing.expect(std.mem.find(u8, message, "status 3: no session") != null);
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
        // The failure message keeps only the first line of stderr.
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
/// child that was killed but that no parent has reaped yet counts as gone.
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
        if (stat.len == 0 or stat[0] == 'Z') return;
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
