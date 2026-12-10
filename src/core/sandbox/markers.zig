//! Pure streaming parser for `fx sandbox` nonce markers and Vercel CLI
//! stderr errors, plus the exit-code decision table (`ProviderRun.tla` ExitTruth).
//!
//! No I/O, no clock (R1.5). Every byte decoder has a fuzz target (R3.2).
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Maximum buffered bytes for one partial stderr line before flushing directly.
pub const max_line_bytes: usize = 64 * 1024;
const max_cli_error_bytes: usize = 256;
pub const max_dirty_lines: usize = 20;
pub const max_pull_files: usize = 128;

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
    dirty,
    needs_copy,
    busy,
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
    saw_dirty: bool = false,
    saw_need_copy: bool = false,
    saw_busy: bool = false,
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
    if (obs.saw_dirty) return .{ .not_run = .dirty };
    if (obs.saw_busy) return .{ .not_run = .busy };
    if (obs.saw_need_copy) return .{ .not_run = .needs_copy };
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

pub const AppliedInfo = struct {
    generation: u64 = 0,
    tree: [64]u8 = @splat(0),
    tree_len: usize = 0,
    tree_match: bool = true,

    pub fn treeSlice(self: *const AppliedInfo) []const u8 {
        return self.tree[0..self.tree_len];
    }
};

/// Streaming stderr filter for one `vercel sandbox exec` invocation.
///
/// Drops the Vercel CLI's own first `$ <argv>` echo line, extracts
/// nonce-authenticated control markers (`fxstart:`, `fxexit:`, `fxcancelled:`,
/// `fxstale:`, `fxdirty:`, `fxdirtycount:`, `fxneedcopy:`, `fxapplied:`,
/// `fxchanged:`, `fxbusy:`, `fxprereq:`, `fxfiles:`, `fxpatchdone:`,
/// `fxtardone:`, `fxmarked:`, `fxerr:`), classifies pre-start CLI errors, and
/// forwards all other bytes live.
pub const StreamFilter = struct {
    nonce: []const u8,
    dropped_cli_echo: bool = false,
    saw_start: bool = false,
    remote_pgid: ?u32 = null,
    saw_exit: bool = false,
    exit_code: u8 = 0,
    saw_cancelled: bool = false,
    saw_stale: bool = false,
    saw_dirty: bool = false,
    dirty_total: usize = 0,
    dirty_lines: std.ArrayList([]u8) = .empty,
    saw_need_copy: bool = false,
    saw_need_full: bool = false,
    saw_busy: bool = false,
    saw_prereq: bool = false,
    saw_changed: bool = false,
    saw_applied: bool = false,
    applied: AppliedInfo = .{},
    saw_patch_done: bool = false,
    patch_tree: [64]u8 = @splat(0),
    patch_tree_len: usize = 0,
    pull_files: std.ArrayList([]u8) = .empty,
    saw_tar_done: bool = false,
    tar_remote_path: [256]u8 = @splat(0),
    tar_remote_path_len: usize = 0,
    saw_marked: bool = false,
    marked_ok: bool = false,
    helper_error: [max_cli_error_bytes]u8 = @splat(0),
    helper_error_len: usize = 0,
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
        for (self.dirty_lines.items) |line| alloc.free(line);
        self.dirty_lines.deinit(alloc);
        for (self.pull_files.items) |line| alloc.free(line);
        self.pull_files.deinit(alloc);
        self.* = undefined;
    }

    pub fn firstCliError(self: *const StreamFilter) []const u8 {
        if (self.helper_error_len > 0) return self.helper_error[0..self.helper_error_len];
        return self.first_cli_error[0..self.first_cli_error_len];
    }

    pub fn patchTree(self: *const StreamFilter) []const u8 {
        return self.patch_tree[0..self.patch_tree_len];
    }

    pub fn tarRemotePath(self: *const StreamFilter) []const u8 {
        return self.tar_remote_path[0..self.tar_remote_path_len];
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
                    try self.handleLine(alloc, seg, true, forward);
                } else {
                    if (self.line_buf.items.len + seg.len > max_line_bytes) {
                        try forward.writeAll(self.line_buf.items);
                        self.line_buf.clearRetainingCapacity();
                        try forward.writeAll(chunk[pos .. nl + 1]);
                    } else {
                        try self.line_buf.appendSlice(alloc, seg);
                        try self.handleLine(alloc, self.line_buf.items, true, forward);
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

    pub fn finish(self: *StreamFilter, alloc: Allocator, forward: anytype) !void {
        if (self.line_buf.items.len > 0) {
            try self.handleLine(alloc, self.line_buf.items, false, forward);
            self.line_buf.clearRetainingCapacity();
        }
        self.overflowing_line = false;
    }

    fn handleLine(self: *StreamFilter, alloc: Allocator, raw_line: []const u8, has_newline: bool, forward: anytype) !void {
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
        if (self.matchExactMarker("fxbusy:", line)) {
            self.saw_busy = true;
            return;
        }
        if (self.matchExactMarker("fxprereq:", line)) {
            self.saw_prereq = true;
            return;
        }
        if (self.matchExactMarker("fxchanged:", line)) {
            self.saw_changed = true;
            return;
        }
        if (self.matchExactMarker("fxneedfull:", line)) {
            self.saw_need_full = true;
            return;
        }
        if (self.matchPayloadMarker("fxneedcopy:", line) != null) {
            self.saw_need_copy = true;
            return;
        }
        if (self.matchPayloadMarker("fxdirty:", line)) |payload| {
            self.saw_dirty = true;
            if (self.dirty_lines.items.len < max_dirty_lines) {
                const cap = @min(payload.len, max_cli_error_bytes);
                try self.dirty_lines.append(alloc, try alloc.dupe(u8, payload[0..cap]));
            }
            if (self.dirty_total < self.dirty_lines.items.len) {
                self.dirty_total = self.dirty_lines.items.len;
            }
            return;
        }
        if (self.matchPayloadMarker("fxdirtycount:", line)) |payload| {
            self.saw_dirty = true;
            if (std.fmt.parseInt(usize, payload, 10)) |n| {
                self.dirty_total = n;
            } else |_| {}
            return;
        }
        if (self.matchPayloadMarker("fxapplied:", line)) |payload| {
            self.parseAppliedPayload(payload);
            return;
        }
        if (self.matchPayloadMarker("fxfiles:", line)) |payload| {
            if (self.pull_files.items.len < max_pull_files) {
                const cap = @min(payload.len, max_cli_error_bytes);
                try self.pull_files.append(alloc, try alloc.dupe(u8, payload[0..cap]));
            }
            return;
        }
        if (self.matchPayloadMarker("fxpatchdone:", line)) |payload| {
            self.saw_patch_done = true;
            const n = @min(payload.len, self.patch_tree.len);
            @memcpy(self.patch_tree[0..n], payload[0..n]);
            self.patch_tree_len = n;
            return;
        }
        if (self.matchPayloadMarker("fxtardone:", line)) |payload| {
            self.saw_tar_done = true;
            const n = @min(payload.len, self.tar_remote_path.len);
            @memcpy(self.tar_remote_path[0..n], payload[0..n]);
            self.tar_remote_path_len = n;
            return;
        }
        if (self.matchPayloadMarker("fxmarked:", line)) |payload| {
            self.saw_marked = true;
            self.marked_ok = std.mem.eql(u8, payload, "ok");
            return;
        }
        if (self.matchPayloadMarker("fxerr:", line)) |payload| {
            if (self.helper_error_len == 0) {
                const n = @min(payload.len, max_cli_error_bytes);
                @memcpy(self.helper_error[0..n], payload[0..n]);
                self.helper_error_len = n;
            }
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

    fn parseAppliedPayload(self: *StreamFilter, payload: []const u8) void {
        var it = std.mem.splitScalar(u8, payload, ':');
        const gen_s = it.next() orelse return;
        const tree_s = it.next() orelse return;
        const match_s = it.next() orelse "1";
        const gen = std.fmt.parseInt(u64, gen_s, 10) catch return;
        self.saw_applied = true;
        self.applied.generation = gen;
        const n = @min(tree_s.len, self.applied.tree.len);
        @memcpy(self.applied.tree[0..n], tree_s[0..n]);
        self.applied.tree_len = n;
        self.applied.tree_match = !std.mem.eql(u8, match_s, "0");
    }

    fn matchPayloadMarker(self: *const StreamFilter, prefix: []const u8, line: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        const after_prefix = line[prefix.len..];
        if (!std.mem.startsWith(u8, after_prefix, self.nonce)) return null;
        const after_nonce = after_prefix[self.nonce.len..];
        if (after_nonce.len == 0 or after_nonce[0] != ':') return null;
        return after_nonce[1..];
    }

    fn matchStartMarker(self: *const StreamFilter, line: []const u8) ?u32 {
        const rest = self.matchPayloadMarker("fxstart:", line) orelse return null;
        const end_pgid = std.mem.findScalar(u8, rest, ':') orelse rest.len;
        return std.fmt.parseInt(u32, rest[0..end_pgid], 10) catch null;
    }

    fn matchExitMarker(self: *const StreamFilter, line: []const u8) ?u8 {
        const rest = self.matchPayloadMarker("fxexit:", line) orelse return null;
        return std.fmt.parseInt(u8, rest, 10) catch null;
    }

    fn matchExactMarker(self: *const StreamFilter, prefix: []const u8, line: []const u8) bool {
        if (!std.mem.startsWith(u8, line, prefix)) return false;
        return std.mem.eql(u8, line[prefix.len..], self.nonce);
    }
};

test "StreamFilter strips CLI echo and parses nonce markers across arbitrary chunk splits" {
    const alloc = std.testing.allocator;
    const input =
        "$ setsid sh /tmp/fx-sandbox/helper-abc.sh run deadbeef01 1 /w /w sha tree 0 echo hi\n" ++
        "fxstart:deadbeef01:903:12.3:boot-uuid\n" ++
        "real stderr line 1\n" ++
        "fxexit:wrongnonce:99\n" ++
        "real stderr line 2\n" ++
        "fxchanged:deadbeef01\n" ++
        "fxexit:deadbeef01:7\n";

    var filter = StreamFilter.init("deadbeef01");
    defer filter.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var i: usize = 0;
    while (i < input.len) : (i += 3) {
        const end = @min(i + 3, input.len);
        try filter.feed(alloc, input[i..end], &out.writer);
    }
    try filter.finish(alloc, &out.writer);

    try std.testing.expect(filter.dropped_cli_echo);
    try std.testing.expect(filter.saw_start);
    try std.testing.expectEqual(@as(?u32, 903), filter.remote_pgid);
    try std.testing.expect(filter.saw_changed);
    try std.testing.expect(filter.saw_exit);
    try std.testing.expectEqual(@as(u8, 7), filter.exit_code);
    try std.testing.expectEqualStrings(
        "real stderr line 1\nfxexit:wrongnonce:99\nreal stderr line 2\n",
        out.written(),
    );
}

test "StreamFilter parses PR 4 dirty, applied, patch, tar, and mark markers" {
    const alloc = std.testing.allocator;
    const input =
        "fxdirty:n1:M\tsrc/a.zig\n" ++
        "fxdirty:n1:A\tsrc/b.zig\n" ++
        "fxdirtycount:n1:25\n" ++
        "fxapplied:n1:4:0123456789abcdef0123456789abcdef01234567:1\n" ++
        "fxfiles:n1:A\tout.txt\n" ++
        "fxpatchdone:n1:abcdef0123456789abcdef0123456789abcdef01\n" ++
        "fxtardone:n1:/tmp/fx-sandbox/out/n1.tgz\n" ++
        "fxmarked:n1:ok\n";

    var filter = StreamFilter.init("n1");
    defer filter.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try filter.feed(alloc, input, &out.writer);
    try filter.finish(alloc, &out.writer);

    try std.testing.expect(filter.saw_dirty);
    try std.testing.expectEqual(@as(usize, 2), filter.dirty_lines.items.len);
    try std.testing.expectEqual(@as(usize, 25), filter.dirty_total);
    try std.testing.expect(filter.saw_applied);
    try std.testing.expectEqual(@as(u64, 4), filter.applied.generation);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", filter.applied.treeSlice());
    try std.testing.expect(filter.saw_patch_done);
    try std.testing.expectEqual(@as(usize, 1), filter.pull_files.items.len);
    try std.testing.expect(filter.saw_tar_done);
    try std.testing.expectEqualStrings("/tmp/fx-sandbox/out/n1.tgz", filter.tarRemotePath());
    try std.testing.expect(filter.saw_marked and filter.marked_ok);
    try std.testing.expectEqualStrings("", out.written());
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
    try filter.finish(alloc, &out.writer);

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
    try std.testing.expectEqual(Outcome{ .not_run = .dirty }, resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = false,
        .kill_succeeded = false,
        .saw_start = false,
        .saw_exit = false,
        .exit_code = 0,
        .saw_cancelled = false,
        .saw_stale = false,
        .saw_dirty = true,
    }));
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

    var filter = StreamFilter.init("0123456789abcdef");
    defer filter.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const step: usize = if (data.len > 0) @max(@as(usize, 1), @as(usize, data[0] % 31) + 1) else 1;
    var i: usize = 0;
    while (i < data.len) {
        const end = @min(i + step, data.len);
        try filter.feed(alloc, data[i..end], &out.writer);
        i = end;
    }
    try filter.finish(alloc, &out.writer);
    try std.testing.expect(filter.firstCliError().len <= max_cli_error_bytes);
    _ = classifyCliError(data);
    _ = resolveOutcome(.{
        .exec_sent = true,
        .stop_requested = false,
        .kill_succeeded = false,
        .saw_start = filter.saw_start,
        .saw_exit = filter.saw_exit,
        .exit_code = filter.exit_code,
        .saw_cancelled = filter.saw_cancelled,
        .saw_stale = filter.saw_stale,
        .saw_dirty = filter.saw_dirty,
        .saw_need_copy = filter.saw_need_copy,
        .saw_busy = filter.saw_busy,
    });
}

test "sandbox_run_markers parses markers and classifies CLI stderr safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxRunMarkers, .{ .corpus = &@import("fuzz_corpus").sandbox_run_markers.* });
}
