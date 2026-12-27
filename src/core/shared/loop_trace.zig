//! Times each pass of the terminal's main loop for the debug trace scope
//! `loop`. A pass that works longer than 50 ms logs the time of each phase
//! and what the pass handled, so a slow key can be traced to the work that
//! held it. Only the loop's thread uses it, and with the scope off each call
//! reads one flag.

const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

pub const Phase = enum {
    /// The wait for input, which the pass's work time leaves out.
    wait,
    collect,
    /// Each agent's events and paced text, inside `collect`.
    drain,
    /// The Ctrl+O page's warm-up and load, inside `collect`.
    page,
    input,
    settle,
    commit,
    /// The transcript's preparation for a frame, inside `commit`.
    prepare,
    /// The check of a frame's surface and plan, inside `commit`.
    validate,
    /// The frame's bytes to the terminal, inside `commit`.
    write,
};

const phase_count = @typeInfo(Phase).@"enum".field_names.len;
const slow_pass_ns: i128 = 50 * std.time.ns_per_ms;
const max_event_kinds = 6;

const Pass = struct {
    on: bool = false,
    start_ns: i128 = 0,
    phase_ns: [phase_count]i128 = @splat(0),
    keys: u32 = 0,
    frames: u32 = 0,
    event_kinds: [max_event_kinds][]const u8 = undefined,
    event_counts: [max_event_kinds]u32 = @splat(0),
    event_kind_count: usize = 0,
    other_events: u32 = 0,
};

threadlocal var pass: Pass = .{};
threadlocal var pass_number: u64 = 0;

pub fn beginPass() void {
    pass = .{ .on = debug_trace.isScopeEnabled("loop") };
    if (pass.on) pass.start_ns = io_mod.nanoTimestamp();
}

pub fn endPass() void {
    endPassOver(slow_pass_ns);
}

pub const Span = struct {
    phase: Phase,
    start_ns: ?i128,

    pub fn end(self: Span) void {
        const start_ns = self.start_ns orelse return;
        pass.phase_ns[@backingInt(self.phase)] += io_mod.nanoTimestamp() - start_ns;
    }
};

pub fn span(phase: Phase) Span {
    return .{ .phase = phase, .start_ns = if (pass.on) io_mod.nanoTimestamp() else null };
}

pub fn noteKey() void {
    if (pass.on) pass.keys +|= 1;
}

pub fn noteKeys(count: usize) void {
    if (pass.on) pass.keys +|= @intCast(@min(count, std.math.maxInt(@TypeOf(pass.keys))));
}

pub fn noteFrame() void {
    if (pass.on) pass.frames +|= 1;
}

/// Counts one worker event of `kind`, a tag name that lives as long as the
/// program.
pub fn noteEvent(kind: []const u8) void {
    if (!pass.on) return;
    for (pass.event_kinds[0..pass.event_kind_count], 0..) |known, index| {
        if (std.mem.eql(u8, known, kind)) {
            pass.event_counts[index] +|= 1;
            return;
        }
    }
    if (pass.event_kind_count == max_event_kinds) {
        pass.other_events +|= 1;
        return;
    }
    pass.event_kinds[pass.event_kind_count] = kind;
    pass.event_counts[pass.event_kind_count] = 1;
    pass.event_kind_count += 1;
}

fn endPassOver(threshold_ns: i128) void {
    pass_number +%= 1;
    if (!pass.on) return;
    pass.on = false;
    const work_ns = io_mod.nanoTimestamp() - pass.start_ns - phaseNs(.wait);
    if (work_ns < threshold_ns) return;

    var events_buf: [256]u8 = undefined;
    debug_trace.logf(
        "loop",
        "slow_pass pass={d} work_us={d} wait_us={d} collect_us={d} drain_us={d} page_us={d} input_us={d} settle_us={d} commit_us={d} prepare_us={d} validate_us={d} write_us={d} keys={d} frames={d} events={s}",
        .{
            pass_number,
            micros(work_ns),
            micros(phaseNs(.wait)),
            micros(phaseNs(.collect)),
            micros(phaseNs(.drain)),
            micros(phaseNs(.page)),
            micros(phaseNs(.input)),
            micros(phaseNs(.settle)),
            micros(phaseNs(.commit)),
            micros(phaseNs(.prepare)),
            micros(phaseNs(.validate)),
            micros(phaseNs(.write)),
            pass.keys,
            pass.frames,
            eventSummary(&events_buf),
        },
    );
}

fn phaseNs(phase: Phase) i128 {
    return pass.phase_ns[@backingInt(phase)];
}

fn micros(ns: i128) u64 {
    return @intCast(@max(0, @divTrunc(ns, std.time.ns_per_us)));
}

/// The pass's event kinds with their counts, such as
/// `command_output:41,tool_end:1`, or `none`.
fn eventSummary(buf: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeEventSummary(&writer) catch |err| switch (err) {
        // A full buffer keeps the kinds that fit.
        error.WriteFailed => {},
    };
    const written = writer.buffered();
    return if (written.len == 0) "none" else written;
}

fn writeEventSummary(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (pass.event_kinds[0..pass.event_kind_count], pass.event_counts[0..pass.event_kind_count], 0..) |kind, count, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{s}:{d}", .{ kind, count });
    }
    if (pass.other_events > 0) try writer.print(",other:{d}", .{pass.other_events});
}

/// A test's own trace file for the `loop` scope. `read` stops the trace and
/// returns what it wrote, owned by the caller.
const TestTraceFile = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator) !TestTraceFile {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "loop");
        return .{ .tmp = tmp, .path = path };
    }

    fn read(self: *const TestTraceFile, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = std.Io.Dir.openFileAbsolute(std.testing.io, self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return alloc.dupe(u8, ""),
            else => return err,
        };
        defer file.close(std.testing.io);
        return io_mod.readFileToEnd(alloc, &file, 4096);
    }

    fn deinit(self: *TestTraceFile, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

test "a slow pass logs its phases and what it handled" {
    const alloc = std.testing.allocator;
    var trace = try TestTraceFile.start(alloc);
    defer trace.deinit(alloc);

    beginPass();
    const collect = span(.collect);
    noteEvent("command_output");
    noteEvent("command_output");
    noteEvent("tool_end");
    collect.end();
    noteKey();
    noteFrame();
    endPassOver(0);

    const log = try trace.read(alloc);
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "slow_pass pass=") != null);
    try std.testing.expect(std.mem.find(u8, log, "keys=1 frames=1 events=command_output:2,tool_end:1") != null);
}

test "a pass under the threshold logs nothing" {
    const alloc = std.testing.allocator;
    var trace = try TestTraceFile.start(alloc);
    defer trace.deinit(alloc);

    beginPass();
    noteKey();
    endPassOver(std.math.maxInt(i64));

    const log = try trace.read(alloc);
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "slow_pass") == null);
}

test "with the scope off a pass records nothing" {
    debug_trace.resetForTest();
    beginPass();
    const collect = span(.collect);
    noteEvent("command_output");
    collect.end();
    try std.testing.expect(collect.start_ns == null);
    try std.testing.expectEqual(@as(usize, 0), pass.event_kind_count);
    endPassOver(0);
}

test "event kinds past the limit count as other" {
    pass = .{ .on = true };
    defer pass = .{};
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" }) |kind| noteEvent(kind);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("a:1,b:1,c:1,d:1,e:1,f:1,other:2", eventSummary(&buf));
}

test "a full summary buffer keeps the kinds that fit" {
    pass = .{ .on = true };
    defer pass = .{};
    for ([_][]const u8{ "command_output", "tool_lifecycle", "model_call" }) |kind| noteEvent(kind);
    var full_buf: [256]u8 = undefined;
    const full = eventSummary(&full_buf);
    var small_buf: [20]u8 = undefined;
    const small = eventSummary(&small_buf);
    try std.testing.expect(small.len <= small_buf.len);
    try std.testing.expect(std.mem.startsWith(u8, full, small));
}
