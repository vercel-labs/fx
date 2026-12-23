const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

/// The most bytes of a call's label that status keeps.
pub const max_label_bytes = 160;
const max_call_id_bytes = 128;
/// The most bytes of a raw label read before encoding it; a longer one is cut
/// there and shown with an ellipsis.
const max_raw_label_bytes = 512;
/// The most bytes of a raw label searched for secrets before the cut, so a
/// cut never shows the start of a secret too short to be found: the raw cut
/// and room past it for a secret that crosses it.
const max_masked_label_bytes = 2 * max_raw_label_bytes;
const ellipsis = "\u{2026}";

/// What a subagent's running turn reports to its parent while it runs: its
/// token count, and its latest tool call that has not ended, for `status`.
/// The child's turn writes it, on its slot thread or, in the interactive
/// app, on the main thread; the parent reads it from any thread.
pub const LiveMetrics = struct {
    input_tokens: std.atomic.Value(u64) = .init(0),
    call_mutex: std.Io.Mutex = .init,
    call: Call = .{},
    activity: Activity = .{},

    pub fn snapshot(self: *const LiveMetrics) Snapshot {
        return .{ .input_tokens = self.input_tokens.load(.monotonic) };
    }

    /// Clears the counts and the call for the slot's next work.
    pub fn reset(self: *LiveMetrics) void {
        self.input_tokens.store(0, .monotonic);
        self.clearActivity();
    }

    /// Clears the current call and turn activity without touching `input_tokens`.
    pub fn clearActivity(self: *LiveMetrics) void {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        self.call = .{};
        self.activity = .{};
    }

    /// Records call `call_id` as the subagent's current call, with its
    /// label, such as "Waiting for npm test", from `now_ms`.
    pub fn callStarted(self: *LiveMetrics, call_id: []const u8, label: []const u8, now_ms: i64) void {
        var next: Call = .{ .active = true, .started_ms = now_ms };
        const id = text_utils.utf8PrefixByBytes(call_id, max_call_id_bytes);
        @memcpy(next.id_buf[0..id.len], id);
        next.id_len = @intCast(id.len);
        next.label_len = @intCast(storeLabel(&next.label_buf, label));
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        self.call = next;
        self.activity.tool_count +|= 1;
    }

    /// Records the turn's latest phase and step start time under `call_mutex`.
    pub fn notePhase(self: *LiveMetrics, step_id: u64, phase: types.TurnPhase, now_ms: i64) void {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        if (step_id != 0 and step_id < self.activity.last_step_id) return;
        const step_changed = step_id != 0 and step_id != self.activity.last_step_id;
        if (step_changed) {
            self.activity.last_step_id = step_id;
            self.activity.step_count +|= 1;
            self.activity.step_started_ms = now_ms;
        }
        if (step_changed or self.activity.phase != phase) {
            self.activity.phase = phase;
            self.activity.phase_started_ms = now_ms;
        }
    }

    /// Ends call `call_id` if it is the current one. A call that started
    /// later stays current.
    pub fn callEnded(self: *LiveMetrics, call_id: []const u8) void {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        const id = text_utils.utf8PrefixByBytes(call_id, max_call_id_bytes);
        if (self.call.active and std.mem.eql(u8, self.call.id(), id)) self.call = .{};
    }

    /// The current call, if one runs.
    pub fn currentCall(self: *LiveMetrics) ?Call {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        return if (self.call.active) self.call else null;
    }

    /// The current call and turn activity read together under `call_mutex`.
    pub fn currentStatus(self: *LiveMetrics) ?Status {
        self.call_mutex.lockUncancelable(io_mod.getIo());
        defer self.call_mutex.unlock(io_mod.getIo());
        const call: ?Call = if (self.call.active) self.call else null;
        const activity: ?Activity = if (self.activity.any()) self.activity else null;
        if (call == null and activity == null) return null;
        return .{ .call = call, .activity = activity };
    }
};

pub const Status = struct {
    call: ?Call = null,
    activity: ?Activity = null,
};

pub const Activity = struct {
    last_step_id: u64 = 0,
    step_count: u32 = 0,
    tool_count: u32 = 0,
    phase: ?types.TurnPhase = null,
    phase_started_ms: i64 = 0,
    step_started_ms: i64 = 0,

    pub fn phaseMs(self: Activity, now_ms: i64) u64 {
        return if (now_ms > self.phase_started_ms) @intCast(now_ms - self.phase_started_ms) else 0;
    }

    pub fn stepMs(self: Activity, now_ms: i64) u64 {
        return if (now_ms > self.step_started_ms) @intCast(now_ms - self.step_started_ms) else 0;
    }

    pub fn any(self: Activity) bool {
        return self.step_count > 0 or self.tool_count > 0 or self.phase != null;
    }
};

pub const Snapshot = struct {
    input_tokens: u64 = 0,
};

/// A subagent's current tool call, copied by value.
pub const Call = struct {
    active: bool = false,
    started_ms: i64 = 0,
    id_buf: [max_call_id_bytes]u8 = undefined,
    id_len: u8 = 0,
    label_buf: [max_label_bytes]u8 = undefined,
    label_len: u8 = 0,

    pub fn id(self: *const Call) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn label(self: *const Call) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    /// How long the call has run at `now_ms`; 0 for a clock that moved back.
    pub fn runningMs(self: *const Call, now_ms: i64) u64 {
        return io_mod.elapsedMs(self.started_ms, now_ms);
    }
};

/// Writes `raw` into `out` as one terminal-safe line of at most
/// `max_label_bytes`: secrets are masked, also a key the label already cut
/// short (`text_utils.maskSecretsCutShort`), whitespace runs become one space, control
/// bytes and invalid UTF-8 get visible escapes, and a cut label ends in an
/// ellipsis. The label reaches another agent's model through status and the
/// quiet note. Returns the length written.
pub fn storeLabel(out: *[max_label_bytes]u8, raw: []const u8) usize {
    var scratch: [6 * max_masked_label_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const alloc = fixed.allocator();
    const searched = text_utils.utf8PrefixByBytes(raw, max_masked_label_bytes);
    const masked = text_utils.maskSecretsCutShort(alloc, searched) catch return storeFallback(out);
    const head = text_utils.utf8PrefixByBytes(masked, max_raw_label_bytes);
    const encoded = text_utils.encodeTerminalSafeInline(alloc, head, max_label_bytes - ellipsis.len) catch return storeFallback(out);
    var len = encoded.bytes.len;
    @memcpy(out[0..len], encoded.bytes);
    if (encoded.truncated or head.len < masked.len or searched.len < raw.len) {
        @memcpy(out[len..][0..ellipsis.len], ellipsis);
        len += ellipsis.len;
    }
    return len;
}

fn storeFallback(out: *[max_label_bytes]u8) usize {
    const fallback = "tool call";
    @memcpy(out[0..fallback.len], fallback);
    return fallback.len;
}

test "a call's label masks secrets, also ones a cut would split" {
    var out: [max_label_bytes]u8 = undefined;
    const label = out[0..storeLabel(&out, "Running OPENAI_API_KEY=qrelayfixturevalue npm test")];
    try std.testing.expect(std.mem.find(u8, label, "qrelayfixturevalue") == null);
    try std.testing.expect(std.mem.find(u8, label, "[redacted]") != null);
    // A token across the label's cut is masked whole before the cut. Cut
    // first, the 15 bytes of it that would show, "Bearer qrelayfi", are too
    // short to be found as a token.
    const pad: [133]u8 = @splat('x');
    const late = out[0..storeLabel(&out, "Running " ++ pad ++ " Bearer qrelayfixturetoken")];
    try std.testing.expect(std.mem.find(u8, late, "qrelay") == null);
    try std.testing.expect(std.mem.endsWith(u8, late, "[redacted]"));
}

test "a call's label masks a key the label cut short" {
    var out: [max_label_bytes]u8 = undefined;
    const label = out[0..storeLabel(&out, "Running curl -H 'Authorization: token ghp_SplitSecret123456...' api")];
    try std.testing.expect(std.mem.find(u8, label, "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, label, "[redacted]...") != null);
}

test "a call's label stays one line, terminal-safe, and bounded" {
    var out: [max_label_bytes]u8 = undefined;
    const plain = out[0..storeLabel(&out, "Waiting for npm test")];
    try std.testing.expectEqualStrings("Waiting for npm test", plain);

    const lines = out[0..storeLabel(&out, "Running printf a\n\n\tb")];
    try std.testing.expectEqualStrings("Running printf a b", lines);

    const escape = out[0..storeLabel(&out, "Running \x1b[2Jclear")];
    try std.testing.expect(std.mem.findScalar(u8, escape, 0x1b) == null);

    const xs: [4000]u8 = @splat('x');
    const long = "Running " ++ xs;
    const cut = out[0..storeLabel(&out, long)];
    try std.testing.expect(cut.len <= max_label_bytes);
    try std.testing.expect(std.mem.endsWith(u8, cut, ellipsis));
}

test "a call's running time is exact for clocks at the ends of i64" {
    const call: Call = .{ .active = true, .started_ms = std.math.minInt(i64) };
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), call.runningMs(std.math.maxInt(i64)));
}

test "a call ends only itself, and a later call stays current" {
    var metrics: LiveMetrics = .{};
    metrics.callStarted("call-1", "Running a", 1_000);
    metrics.callStarted("call-2", "Running b", 2_000);
    metrics.callEnded("call-1");
    const current = metrics.currentCall().?;
    try std.testing.expectEqualStrings("Running b", current.label());
    try std.testing.expectEqual(@as(u64, 3_000), current.runningMs(5_000));
    try std.testing.expectEqual(@as(u64, 0), current.runningMs(1_000));
    metrics.callEnded("call-2");
    try std.testing.expect(metrics.currentCall() == null);
    metrics.callStarted("call-3", "Running c", 3_000);
    metrics.reset();
    try std.testing.expect(metrics.currentCall() == null);
}

test "activity tracks steps, phases, tool counts, and clears on reset" {
    var metrics: LiveMetrics = .{};
    try std.testing.expect(metrics.currentStatus() == null);

    metrics.notePhase(0, .working, 1_000);
    const step0 = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u32, 0), step0.step_count);
    try std.testing.expectEqual(@as(?types.TurnPhase, .working), step0.phase);
    try std.testing.expect(step0.any());

    metrics.notePhase(1, .working, 2_000);
    metrics.notePhase(1, .thinking, 5_000);
    metrics.notePhase(1, .thinking, 8_000);
    const step1 = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u32, 1), step1.step_count);
    try std.testing.expectEqual(@as(u64, 8_000), step1.stepMs(10_000));
    try std.testing.expectEqual(@as(u64, 5_000), step1.phaseMs(10_000));
    try std.testing.expectEqual(@as(u64, 0), step1.phaseMs(1_000));
    try std.testing.expectEqual(@as(u64, 0), step1.stepMs(1_000));

    metrics.notePhase(2, .thinking, 10_000);
    const step2 = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u32, 2), step2.step_count);
    try std.testing.expectEqual(@as(u64, 0), step2.stepMs(10_000));
    try std.testing.expectEqual(@as(u64, 0), step2.phaseMs(10_000));

    metrics.callStarted("call-1", "read_file", 11_000);
    metrics.callEnded("call-1");
    const after_call = metrics.currentStatus().?;
    try std.testing.expect(after_call.call == null);
    try std.testing.expectEqual(@as(u32, 1), after_call.activity.?.tool_count);

    metrics.activity.step_count = std.math.maxInt(u32);
    metrics.activity.tool_count = std.math.maxInt(u32);
    metrics.notePhase(3, .generating, 12_000);
    metrics.callStarted("call-2", "grep_files", 12_000);
    const saturated = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(std.math.maxInt(u32), saturated.step_count);
    try std.testing.expectEqual(std.math.maxInt(u32), saturated.tool_count);

    metrics.reset();
    try std.testing.expect(metrics.currentStatus() == null);
}

test "clearActivity clears call and activity while keeping input_tokens" {
    var metrics: LiveMetrics = .{};
    metrics.input_tokens.store(42, .monotonic);
    metrics.notePhase(2, .thinking, 1_000);
    metrics.callStarted("call-1", "read_file", 2_000);
    try std.testing.expect(metrics.currentStatus() != null);

    metrics.clearActivity();
    try std.testing.expect(metrics.currentCall() == null);
    try std.testing.expect(metrics.currentStatus() == null);
    try std.testing.expectEqual(@as(u64, 42), metrics.snapshot().input_tokens);

    metrics.notePhase(1, .working, 3_000);
    const next = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u64, 1), next.last_step_id);
    try std.testing.expectEqual(@as(u32, 1), next.step_count);
}

test "notePhase ignores a regressed nonzero step_id" {
    var metrics: LiveMetrics = .{};
    metrics.notePhase(3, .generating, 5_000);
    metrics.notePhase(2, .thinking, 9_000);
    const act = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u64, 3), act.last_step_id);
    try std.testing.expectEqual(@as(u32, 1), act.step_count);
    try std.testing.expectEqual(@as(?types.TurnPhase, .generating), act.phase);
    try std.testing.expectEqual(@as(i64, 5_000), act.step_started_ms);
    try std.testing.expectEqual(@as(i64, 5_000), act.phase_started_ms);

    metrics.notePhase(0, .thinking, 10_000);
    const updated = metrics.currentStatus().?.activity.?;
    try std.testing.expectEqual(@as(u64, 3), updated.last_step_id);
    try std.testing.expectEqual(@as(u32, 1), updated.step_count);
    try std.testing.expectEqual(@as(?types.TurnPhase, .thinking), updated.phase);
    try std.testing.expectEqual(@as(i64, 10_000), updated.phase_started_ms);
}

test "a subagent's call label stays bounded, one line, and terminal-safe on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzCallLabel, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "Waiting for npm test",
            "Running sh -c 'printf a; exec sleep 600'\n\n\tnext",
            "Running \x1b[2J\x1b]0;owned\x07\u{9b}31m\xff\xfe\x00\x7f",
            "Waiting for " ++ long_label_seed,
            "a\xed\xa0\x80\r\rb\xc3(",
        }) ++ @import("fuzz_corpus").subagent_call_label.*),
    });
}

test "every saved input of the subagent_call_label fuzz target starts with the length of bytes that fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_call_label, fuzz_call_label_bytes);
}

/// 200 four-byte characters, past the raw limit, so the cut lands inside one.
const long_label_seed: [800]u8 = blk: {
    var bytes: [800]u8 = undefined;
    for (0..200) |index| @memcpy(bytes[index * 4 ..][0..4], "\u{1F600}");
    break :blk bytes;
};

/// The longest input `fuzzCallLabel` reads: past the longest label it masks.
const fuzz_call_label_bytes = max_masked_label_bytes + 256;

/// Whatever the bytes, the stored label fits its buffer and is valid UTF-8
/// with no control bytes. The input runs past the secret search, so that
/// limit is fuzzed too.
fn fuzzCallLabel(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_call_label_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];
    var out: [max_label_bytes]u8 = undefined;
    const label = out[0..storeLabel(&out, input)];
    try std.testing.expect(label.len <= max_label_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(label));
    for (label) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
}
