//! Pure streaming parser for `fx sandbox run` nonce markers and Vercel CLI
//! stderr errors, plus the exit-code decision table (`ProviderRun.tla` ExitTruth).
//!
//! No I/O, no clock (R1.5). Every byte decoder has a fuzz target (R3.2).
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Maximum buffered bytes for one partial stderr line before flushing directly.
pub const max_line_bytes: usize = 64 * 1024;
const max_cli_error_bytes: usize = 256;

pub const CliErrorKind = enum {
    none,
    not_found_or_stopped,
    unauthorized,
    helper_missing,
    already_exists,
    other,
};

pub const NotRunReason = enum {
    cli_failed,
    stale,
};

pub const UnknownReason = enum {
    stream_lost,
    kill_failed,
};

pub const Outcome = union(enum) {
    exited: u8,
    not_run: NotRunReason,
    stopped,
    unknown: UnknownReason,

    pub fn exitCode(self: Outcome) u8 {
        return switch (self) {
            .exited => |code| code,
            .not_run => 125,
            .stopped => 143,
            .unknown => 255,
        };
    }
};

pub const Observation = struct {
    exec_sent: bool,
    stop_requested: bool,
    kill_succeeded: bool,
    saw_start: bool,
    saw_exit: bool,
    exit_code: u8,
    saw_cancelled: bool,
    saw_stale: bool,
};

/// Pure exit-code truth table (`tests/tla/sandbox/ProviderRun.tla` ExitTruth).
/// Never trusts the Vercel CLI's own exit code 1 as the command's exit code.
pub fn resolveOutcome(obs: Observation) Outcome {
    if (obs.stop_requested) {
        if (!obs.exec_sent) return .stopped;
        if (obs.saw_cancelled or obs.kill_succeeded) return .stopped;
        return .{ .unknown = .kill_failed };
    }
    if (obs.saw_start) {
        if (obs.saw_exit) return .{ .exited = obs.exit_code };
        return .{ .unknown = .stream_lost };
    }
    if (obs.saw_cancelled) return .stopped;
    if (obs.saw_stale) return .{ .not_run = .stale };
    return .{ .not_run = .cli_failed };
}

/// Classifies a Vercel CLI stderr line (or full error output) into a structured
/// recovery kind. Pure function, safe on arbitrary bytes.
pub fn classifyCliError(text: []const u8) CliErrorKind {
    if (text.len == 0) return .none;
    if (containsAsciiIgnoreCase(text, "already exists")) return .already_exists;
    if (containsAsciiIgnoreCase(text, "not found for this project") or
        containsAsciiIgnoreCase(text, "404 Not Found") or
        containsAsciiIgnoreCase(text, "Cannot resume sandbox"))
    {
        return .not_found_or_stopped;
    }
    if (containsAsciiIgnoreCase(text, "401 Unauthorized") or
        containsAsciiIgnoreCase(text, "403 Forbidden") or
        containsAsciiIgnoreCase(text, "Not authorized"))
    {
        return .unauthorized;
    }
    if (std.mem.find(u8, text, "/tmp/fx-sandbox/helper-") != null and
        (containsAsciiIgnoreCase(text, "No such file") or containsAsciiIgnoreCase(text, "cannot open")))
    {
        return .helper_missing;
    }
    if (std.mem.startsWith(u8, text, "Error:") or std.mem.startsWith(u8, text, "error:")) {
        return .other;
    }
    return .none;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

/// Streaming stderr filter for one `vercel sandbox exec` run.
///
/// Drops the Vercel CLI's own first `$ <argv>` echo line, extracts
/// nonce-authenticated `fxstart:`, `fxexit:`, `fxcancelled:`, and `fxstale:`
/// markers, classifies pre-start CLI errors, and forwards all other bytes live.
pub const StreamFilter = struct {
    nonce: []const u8,
    dropped_cli_echo: bool = false,
    saw_start: bool = false,
    remote_pgid: ?u32 = null,
    saw_exit: bool = false,
    exit_code: u8 = 0,
    saw_cancelled: bool = false,
    saw_stale: bool = false,
    cli_error_kind: CliErrorKind = .none,
    first_cli_error: [max_cli_error_bytes]u8 = @splat(0),
    first_cli_error_len: usize = 0,
    line_buf: std.ArrayList(u8) = .empty,
    /// Set when the current line exceeded `max_line_bytes` and was flushed raw.
    overflowing_line: bool = false,

    pub fn init(nonce: []const u8) StreamFilter {
        return .{ .nonce = nonce };
    }

    pub fn deinit(self: *StreamFilter, alloc: Allocator) void {
        self.line_buf.deinit(alloc);
        self.* = undefined;
    }

    pub fn firstCliError(self: *const StreamFilter) []const u8 {
        return self.first_cli_error[0..self.first_cli_error_len];
    }

    pub fn feed(self: *StreamFilter, alloc: Allocator, chunk: []const u8, forward: anytype) !void {
        var pos: usize = 0;
        while (pos < chunk.len) {
            if (self.overflowing_line) {
                if (std.mem.findScalarPos(u8, chunk, pos, '\n')) |nl| {
                    try forward.writeAll(chunk[pos .. nl + 1]);
                    self.overflowing_line = false;
                    pos = nl + 1;
                } else {
                    try forward.writeAll(chunk[pos..]);
                    return;
                }
                continue;
            }

            if (std.mem.findScalarPos(u8, chunk, pos, '\n')) |nl| {
                const seg = chunk[pos..nl];
                if (self.line_buf.items.len == 0) {
                    try self.handleLine(seg, true, forward);
                } else {
                    if (self.line_buf.items.len + seg.len > max_line_bytes) {
                        try forward.writeAll(self.line_buf.items);
                        self.line_buf.clearRetainingCapacity();
                        try forward.writeAll(chunk[pos .. nl + 1]);
                    } else {
                        try self.line_buf.appendSlice(alloc, seg);
                        try self.handleLine(self.line_buf.items, true, forward);
                        self.line_buf.clearRetainingCapacity();
                    }
                }
                pos = nl + 1;
            } else {
                const rem = chunk[pos..];
                if (self.line_buf.items.len + rem.len > max_line_bytes) {
                    if (self.line_buf.items.len > 0) {
                        try forward.writeAll(self.line_buf.items);
                        self.line_buf.clearRetainingCapacity();
                    }
                    try forward.writeAll(rem);
                    self.overflowing_line = true;
                } else {
                    try self.line_buf.appendSlice(alloc, rem);
                }
                return;
            }
        }
    }

    pub fn finish(self: *StreamFilter, forward: anytype) !void {
        if (self.line_buf.items.len > 0) {
            try self.handleLine(self.line_buf.items, false, forward);
            self.line_buf.clearRetainingCapacity();
        }
        self.overflowing_line = false;
    }

    fn handleLine(self: *StreamFilter, raw_line: []const u8, has_newline: bool, forward: anytype) !void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        // Drop the Vercel CLI's own first `$ <argv>` echo line before start.
        if (!self.saw_start and !self.dropped_cli_echo and std.mem.startsWith(u8, line, "$ ")) {
            self.dropped_cli_echo = true;
            return;
        }

        if (self.matchStartMarker(line)) |pgid| {
            self.saw_start = true;
            self.remote_pgid = pgid;
            return;
        }
        if (self.matchExitMarker(line)) |code| {
            self.saw_exit = true;
            self.exit_code = code;
            return;
        }
        if (self.matchExactMarker("fxcancelled:", line)) {
            self.saw_cancelled = true;
            return;
        }
        if (self.matchExactMarker("fxstale:", line)) {
            self.saw_stale = true;
            return;
        }

        if (!self.saw_start) {
            const kind = classifyCliError(line);
            if (kind != .none) {
                if (self.cli_error_kind == .none or self.cli_error_kind == .other) {
                    self.cli_error_kind = kind;
                }
                if (self.first_cli_error_len == 0) {
                    const n = @min(line.len, max_cli_error_bytes);
                    @memcpy(self.first_cli_error[0..n], line[0..n]);
                    self.first_cli_error_len = n;
                }
                return;
            }
        }

        try forward.writeAll(raw_line);
        if (has_newline) try forward.writeByte('\n');
    }

    fn matchStartMarker(self: *const StreamFilter, line: []const u8) ?u32 {
        const prefix = "fxstart:";
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        const after_prefix = line[prefix.len..];
        if (!std.mem.startsWith(u8, after_prefix, self.nonce)) return null;
        const after_nonce = after_prefix[self.nonce.len..];
        if (after_nonce.len < 2 or after_nonce[0] != ':') return null;
        const rest = after_nonce[1..];
        const end_pgid = std.mem.findScalar(u8, rest, ':') orelse rest.len;
        const pgid_text = rest[0..end_pgid];
        return std.fmt.parseInt(u32, pgid_text, 10) catch null;
    }

    fn matchExitMarker(self: *const StreamFilter, line: []const u8) ?u8 {
        const prefix = "fxexit:";
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        const after_prefix = line[prefix.len..];
        if (!std.mem.startsWith(u8, after_prefix, self.nonce)) return null;
        const after_nonce = after_prefix[self.nonce.len..];
        if (after_nonce.len < 2 or after_nonce[0] != ':') return null;
        return std.fmt.parseInt(u8, after_nonce[1..], 10) catch null;
    }

    fn matchExactMarker(self: *const StreamFilter, prefix: []const u8, line: []const u8) bool {
        if (!std.mem.startsWith(u8, line, prefix)) return false;
        return std.mem.eql(u8, line[prefix.len..], self.nonce);
    }
};

test "StreamFilter strips CLI echo and parses nonce markers across arbitrary chunk splits" {
    const alloc = std.testing.allocator;
    const input =
        "$ setsid sh /tmp/fx-sandbox/helper-abc.sh run deadbeef01 /w echo hi\n" ++
        "fxstart:deadbeef01:903:12.3:boot-uuid\n" ++
        "real stderr line 1\n" ++
        "fxexit:wrongnonce:99\n" ++
        "real stderr line 2\n" ++
        "fxexit:deadbeef01:7\n";

    var filter = StreamFilter.init("deadbeef01");
    defer filter.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    // Feed 3 bytes at a time to exercise partial-line buffering.
    var i: usize = 0;
    while (i < input.len) : (i += 3) {
        const end = @min(i + 3, input.len);
        try filter.feed(alloc, input[i..end], &out.writer);
    }
    try filter.finish(&out.writer);

    try std.testing.expect(filter.dropped_cli_echo);
    try std.testing.expect(filter.saw_start);
    try std.testing.expectEqual(@as(?u32, 903), filter.remote_pgid);
    try std.testing.expect(filter.saw_exit);
    try std.testing.expectEqual(@as(u8, 7), filter.exit_code);
    try std.testing.expectEqualStrings(
        "real stderr line 1\nfxexit:wrongnonce:99\nreal stderr line 2\n",
        out.written(),
    );
}

test "StreamFilter captures CLI error before start without setting saw_start" {
    const alloc = std.testing.allocator;
    var filter = StreamFilter.init("nonce1234");
    defer filter.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try filter.feed(
        alloc,
        "Error: Named sandbox 'fxs-1234' not found for this project.\nstatus code: 404 Not Found\n",
        &out.writer,
    );
    try filter.finish(&out.writer);

    try std.testing.expect(!filter.saw_start);
    try std.testing.expectEqual(CliErrorKind.not_found_or_stopped, filter.cli_error_kind);
    try std.testing.expect(std.mem.find(u8, filter.firstCliError(), "not found") != null);
}

test "resolveOutcome enforces ExitTruth for every outcome" {
    try std.testing.expectEqual(Outcome{ .exited = 1 }, resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = false,
        .kill_succeeded = false,
        .saw_start = true,
        .saw_exit = true,
        .exit_code = 1,
        .saw_cancelled = false,
        .saw_stale = false,
    }));
    // CLI error with no start marker -> 125, never 1.
    try std.testing.expectEqual(@as(u8, 125), resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = false,
        .kill_succeeded = false,
        .saw_start = false,
        .saw_exit = false,
        .exit_code = 0,
        .saw_cancelled = false,
        .saw_stale = false,
    }).exitCode());
    // Stream dropped after start without exit -> 255, never 125.
    try std.testing.expectEqual(@as(u8, 255), resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = false,
        .kill_succeeded = false,
        .saw_start = true,
        .saw_exit = false,
        .exit_code = 0,
        .saw_cancelled = false,
        .saw_stale = false,
    }).exitCode());
    // Stop with kill landing -> 143; kill failing -> 255.
    try std.testing.expectEqual(@as(u8, 143), resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = true,
        .kill_succeeded = true,
        .saw_start = true,
        .saw_exit = false,
        .exit_code = 0,
        .saw_cancelled = false,
        .saw_stale = false,
    }).exitCode());
    try std.testing.expectEqual(@as(u8, 255), resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = true,
        .kill_succeeded = false,
        .saw_start = true,
        .saw_exit = false,
        .exit_code = 0,
        .saw_cancelled = false,
        .saw_stale = false,
    }).exitCode());
}

fn fuzzSandboxRunMarkers(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buf: [2048]u8 = undefined;
    const len = smith.slice(&buf);
    const data = buf[0..len];

    var filter = StreamFilter.init("abc");
    defer filter.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try filter.feed(alloc, data, &out.writer);
    try filter.finish(&out.writer);
    _ = classifyCliError(data);
    const outcome = resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = false,
        .kill_succeeded = false,
        .saw_start = filter.saw_start,
        .saw_exit = filter.saw_exit,
        .exit_code = filter.exit_code,
        .saw_cancelled = filter.saw_cancelled,
        .saw_stale = filter.saw_stale,
    });
    _ = outcome.exitCode();
    try std.testing.expect(filter.firstCliError().len <= max_cli_error_bytes);
}

test "sandbox_run_markers parses markers and classifies CLI stderr safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxRunMarkers, .{ .corpus = &@import("fuzz_corpus").sandbox_run_markers.* });
}
