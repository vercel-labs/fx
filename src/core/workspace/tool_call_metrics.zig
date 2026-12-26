// In-memory records of recent tool invocations. Used by /trace so the report
// shows which tools the model invoked, with bounded args/results for normal
// tools, without forcing a persistent trace log. web_fetch is compact-only
// because its prompt and fetched content are sensitive.
//
// The rings keep text as it was recorded, cut so that no part of a secret is
// kept (`text_utils.secretSafePrefixLen` and `secretSafeSuffixStart`), and
// `/trace` masks it when it writes the trace, so recording a call runs no
// mask.
//
// Two rings hold them. The window keeps the last calls of every outcome, so a
// busy agent or a few subagents move a failure out of it within minutes. The
// failure ring keeps only calls that did not succeed, with larger head and
// tail cuts of their arguments and results, so a failure stays in the report
// however many calls succeed after it.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const tool_result_display = @import("../tooling/tool_result_display.zig");
const text_utils = @import("../shared/text_utils.zig");
const toolbox = @import("../tooling/toolbox.zig");
const chat_totals = @import("../shared/chat_totals.zig");

pub const max_name_len: usize = 64;
pub const max_args_len: usize = 1200;
const max_result_len: usize = 2000;
pub const ring_capacity: usize = 64;
/// Longest provider call ID kept; longer IDs keep their first bytes and a key
/// of the whole ID (`KeptCallId`).
pub const max_call_id_len: usize = 128;
/// Bytes of a cut ID's SHA-256 that its key keeps.
pub const call_id_key_len: usize = 20;
pub const failure_ring_capacity: usize = 32;
/// Bytes kept of a failed call's arguments, and separately of its result,
/// split between the first and the last bytes.
const max_failure_field_len: usize = 8 * 1024;
const max_dir_len: usize = 1024;

pub const ToolCallOutcome = enum(u8) {
    succeeded,
    rejected,
    command_failed,
    tool_failed,
    runtime_failed,
};

/// A provider call ID as a row keeps it: its first bytes, up to
/// `max_call_id_len`, and its whole length. A cut ID also keeps the first
/// `call_id_key_len` bytes of the whole ID's SHA-256, so two IDs that share
/// their first bytes stay apart, and each still matches its session-log
/// records by the same hash.
pub const KeptCallId = struct {
    buf: [max_call_id_len]u8 = @splat(0),
    len: u8 = 0,
    total_bytes: u32 = 0,
    key: [call_id_key_len]u8 = @splat(0),

    /// Hashes a cut ID, so a recorder makes it before it takes the rings'
    /// lock (RULES H3).
    pub fn of(value: []const u8) KeptCallId {
        var kept: KeptCallId = .{ .total_bytes = @intCast(@min(value.len, std.math.maxInt(u32))) };
        const n = utf8PrefixLen(value, max_call_id_len);
        @memcpy(kept.buf[0..n], value[0..n]);
        kept.len = @intCast(n);
        if (kept.isCut()) {
            var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
            kept.key = digest[0..call_id_key_len].*;
        }
        return kept;
    }

    pub fn prefix(self: *const KeptCallId) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn isCut(self: *const KeptCallId) bool {
        return self.total_bytes > self.len;
    }

    /// Whether both hold the same whole ID, as far as their kept bytes, lengths, and keys tell.
    pub fn same(self: *const KeptCallId, other: *const KeptCallId) bool {
        return self.total_bytes == other.total_bytes and
            std.mem.eql(u8, self.prefix(), other.prefix()) and
            std.mem.eql(u8, &self.key, &other.key);
    }
};

pub const ToolCallMetric = struct {
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    outcome: ToolCallOutcome = .succeeded,
    subagent_id: u64 = 0,
    /// The trace turn and step whose model reply asked for the call, the
    /// `turn_id` and `step_id` of its `network_call`; 0 when unknown.
    turn_id: u64 = 0,
    step_id: u64 = 0,
    /// See `ToolCallRecord.chat`.
    chat: u64 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    call_id: KeptCallId = .{},
    args_buf: [max_args_len]u8 = @splat(0),
    args_len: u16 = 0,
    args_total_bytes: u32 = 0,
    result_buf: [max_result_len]u8 = @splat(0),
    result_len: u16 = 0,
    result_total_bytes: u32 = 0,
    omit_payloads: bool = false,
    args_checked_full: bool = false,

    pub fn name(self: *const ToolCallMetric) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn callId(self: *const ToolCallMetric) []const u8 {
        return self.call_id.prefix();
    }

    pub fn args(self: *const ToolCallMetric) []const u8 {
        return self.args_buf[0..self.args_len];
    }

    pub fn result(self: *const ToolCallMetric) []const u8 {
        return self.result_buf[0..self.result_len];
    }

    pub fn setName(self: *ToolCallMetric, value: []const u8) void {
        const n = @min(value.len, max_name_len);
        @memcpy(self.name_buf[0..n], value[0..n]);
        self.name_len = @intCast(n);
        self.omit_payloads = value.len > max_name_len and toolbox.inspectsArgsForOmission(value);
        self.args_checked_full = false;
    }

    /// Keeps the first bytes that fit, without part of a secret the cut
    /// splits (`text_utils.secretSafePrefixLen`). Checks `omitsPayloads` on
    /// the full value before truncation whenever `setName` has already run.
    pub fn setArgs(self: *ToolCallMetric, value: []const u8) void {
        if (self.omit_payloads) {
            self.clearPayloads();
            return;
        }
        if (self.name_len > 0) {
            if (omitsPayloads(self.name(), value)) {
                self.clearPayloads();
                self.omit_payloads = true;
                return;
            }
            self.args_checked_full = true;
        } else {
            self.args_checked_full = false;
        }
        self.setArgsRaw(value);
    }

    fn setArgsRaw(self: *ToolCallMetric, value: []const u8) void {
        self.args_total_bytes = @intCast(@min(value.len, std.math.maxInt(u32)));
        const n = text_utils.secretSafePrefixLen(value, max_args_len);
        @memcpy(self.args_buf[0..n], value[0..n]);
        self.args_len = @intCast(n);
    }

    /// Keeps the first bytes that fit, without part of a secret the cut
    /// splits (`text_utils.secretSafePrefixLen`).
    pub fn setResult(self: *ToolCallMetric, value: []const u8) void {
        if (self.omit_payloads) return;
        const normalized = tool_result_display.contentForDisplay(value);
        self.result_total_bytes = @intCast(@min(normalized.len, std.math.maxInt(u32)));
        const n = text_utils.secretSafePrefixLen(normalized, max_result_len);
        @memcpy(self.result_buf[0..n], normalized[0..n]);
        self.result_len = @intCast(n);
    }

    fn clearPayloads(self: *ToolCallMetric) void {
        @memset(&self.args_buf, 0);
        self.args_len = 0;
        self.args_total_bytes = 0;
        @memset(&self.result_buf, 0);
        self.result_len = 0;
        self.result_total_bytes = 0;
    }
};

/// One field of a kept failure: its first and last bytes, each cut on a
/// UTF-8 boundary without part of a secret a cut splits, and how many bytes
/// the value had in all.
pub const KeptText = struct {
    buf: [max_failure_field_len]u8 = @splat(0),
    head_len: u16 = 0,
    tail_len: u16 = 0,
    total_bytes: u32 = 0,

    pub fn head(self: *const KeptText) []const u8 {
        return self.buf[0..self.head_len];
    }

    pub fn tail(self: *const KeptText) []const u8 {
        return self.buf[self.head_len..][0..self.tail_len];
    }

    /// Bytes between the head and the tail that were not kept.
    pub fn omittedBytes(self: *const KeptText) u32 {
        return self.total_bytes - self.head_len - self.tail_len;
    }

    /// Copies the head and tail that `kept` found. It reads no more than
    /// those bytes, so it may run under the rings' lock.
    fn set(self: *KeptText, kept: KeptCut) void {
        const value = kept.value;
        const cut = kept.cut;
        @memcpy(self.buf[0..cut.head_len], value[0..cut.head_len]);
        @memcpy(self.buf[cut.head_len..][0..cut.tail_len], value[value.len - cut.tail_len ..]);
        self.head_len = @intCast(cut.head_len);
        self.tail_len = @intCast(cut.tail_len);
        self.total_bytes = @intCast(value.len);
    }

    fn clear(self: *KeptText) void {
        self.head_len = 0;
        self.tail_len = 0;
        self.total_bytes = 0;
    }
};

/// Where a field's kept head ends and its tail starts, found before the
/// rings' lock is taken. `value` is borrowed until `KeptText.set` copies it.
const KeptCut = struct {
    value: []const u8,
    cut: HeadTailCut,

    /// Reads all of `value`: `text_utils.secretSafeSuffixStart` reads it
    /// from its first byte, so a large value takes milliseconds. A recorder
    /// finds the cut before it takes the lock that every recorder waits on
    /// (RULES H3).
    fn of(value: []const u8) KeptCut {
        const kept = value[0..@min(value.len, std.math.maxInt(u32))];
        return .{ .value = kept, .cut = headTailCut(kept, max_failure_field_len) };
    }
};

/// The kept cuts of a failed call's arguments and output.
const FailurePayloads = struct {
    args: KeptCut,
    result: KeptCut,

    /// Cuts a failed call's kept fields; callers skip this when `omitsPayloads` holds.
    fn of(input: ToolCallRecord) FailurePayloads {
        return .{
            .args = .of(if (input.omit_arguments) "" else input.arguments_json),
            .result = .of(if (input.omit_model_output) "" else tool_result_display.contentForDisplay(input.model_output)),
        };
    }
};

/// A call that did not succeed, kept apart from the window.
pub const FailedToolCall = struct {
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    outcome: ToolCallOutcome = .rejected,
    subagent_id: u64 = 0,
    /// See `ToolCallMetric.turn_id`.
    turn_id: u64 = 0,
    step_id: u64 = 0,
    /// See `ToolCallRecord.chat`.
    chat: u64 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    call_id: KeptCallId = .{},
    dir_buf: [max_dir_len]u8 = @splat(0),
    dir_len: u16 = 0,
    /// See `ToolCallRecord.reads_startup_files`.
    reads_startup_files: bool = false,
    args: KeptText = .{},
    result: KeptText = .{},

    pub fn name(self: *const FailedToolCall) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn callId(self: *const FailedToolCall) []const u8 {
        return self.call_id.prefix();
    }

    /// The folder the tool ran against: where a shell command starts when
    /// it names no `cwd`. Empty when the call never reached a tool.
    pub fn dir(self: *const FailedToolCall) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }
};

const HeadTailCut = struct {
    head_len: usize,
    tail_len: usize,
};

/// Splits `value` into a head and a tail that fit `budget` bytes together,
/// each cut on a UTF-8 boundary and so that neither keeps part of a secret a
/// cut splits, which `maskSecrets` would not find when `/trace` writes them.
/// A value that fits stays whole in the head.
fn headTailCut(value: []const u8, budget: usize) HeadTailCut {
    if (value.len <= budget) return .{ .head_len = value.len, .tail_len = 0 };
    if (builtin.is_test and holds_lock_for_test) cut_bytes_under_lock_for_test += value.len;
    const head_len = text_utils.secretSafePrefixLen(value, budget / 2);
    const tail_start = text_utils.secretSafeSuffixStart(value, value.len - utf8SuffixLen(value, budget - head_len));
    return .{ .head_len = head_len, .tail_len = value.len - tail_start };
}

fn isContinuationByte(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

/// Length of the longest prefix of `value` no longer than `limit` that does
/// not end inside a UTF-8 sequence. Bytes that are not UTF-8 are cut as is.
fn utf8PrefixLen(value: []const u8, limit: usize) usize {
    if (value.len <= limit) return value.len;
    var end = limit;
    var steps: usize = 0;
    while (end > 0 and steps < 3 and isContinuationByte(value[end])) : (steps += 1) end -= 1;
    return if (isContinuationByte(value[end])) limit else end;
}

/// Length of the longest suffix of `value` no longer than `limit` that does
/// not start inside a UTF-8 sequence.
fn utf8SuffixLen(value: []const u8, limit: usize) usize {
    if (value.len <= limit) return value.len;
    var start = value.len - limit;
    var steps: usize = 0;
    while (start < value.len and steps < 3 and isContinuationByte(value[start])) : (steps += 1) start += 1;
    if (start < value.len and isContinuationByte(value[start])) return limit;
    return value.len - start;
}

pub const ToolCallRecord = struct {
    name: []const u8,
    arguments_json: []const u8,
    model_output: []const u8,
    outcome: ToolCallOutcome,
    started_at_ms: i64,
    subagent_id: u64 = 0,
    /// See `ToolCallMetric.turn_id`.
    turn_id: u64 = 0,
    step_id: u64 = 0,
    /// The chat whose agent made the call (`diagnostics.openChat`); 0 when
    /// the caller named none.
    chat: u64 = 0,
    /// The provider's ID for the call, the `call_id` of its session-log records.
    call_id: []const u8 = "",
    /// The folder the tool ran against; see `FailedToolCall.dir`.
    dir: []const u8 = "",
    /// When true, the tool arguments are omitted from both metrics rings
    /// (for peer-tainted turns where arguments may hold peer-derived content).
    omit_arguments: bool = false,
    /// When true, the tool result output is omitted from both metrics rings
    /// (for peer-tainted turns where review advice may quote peer content).
    omit_model_output: bool = false,
    /// Whether the call is a shell run whose command ran with the startup
    /// files the shell snapshot holds. The caller decides it from the resolved
    /// command, as admission does, so the trace names redefined commands only
    /// for such a run.
    reads_startup_files: bool = false,
};

/// The bytes on the stack that read a call's arguments for `omitsPayloads`
/// before it asks the heap.
const omit_check_stack_bytes = 4 * 1024;

/// Whether a call's arguments and output stay out of the trace: those of a
/// call that may hold a URL that web_fetch reads (`toolbox.mayHoldFetchUrl`),
/// a web_fetch call or a toolbox run that can carry one, refused, padded,
/// nested, or unreadable. Without the memory to read the arguments, none of
/// them is kept.
pub fn omitsPayloads(tool_name: []const u8, arguments_json: []const u8) bool {
    if (toolbox.omitsPeerPayload(tool_name, arguments_json)) return true;
    var buffer: [omit_check_stack_bytes]u8 = undefined;
    var scratch: std.heap.BufferFirstAllocator = .init(&buffer, std.heap.page_allocator);
    return toolbox.mayHoldFetchUrl(scratch.allocator(), tool_name, arguments_json) catch true;
}

var mutex: std.Io.Mutex = .init;
/// Test builds: whether this thread holds `mutex`, and the bytes that
/// `headTailCut` read on this thread while it did. A cut reads its whole
/// value, so a recorder must make it before it locks (RULES H3).
threadlocal var holds_lock_for_test = false;
threadlocal var cut_bytes_under_lock_for_test: usize = 0;
/// Test builds: the failed calls that this thread wrote into the failure
/// ring while `mutex` was free. A snapshot copies a slot under the lock, so
/// a slot filled without it can be copied half written.
threadlocal var failure_writes_unlocked_for_test: usize = 0;
// All-zero so the rings land in .bss instead of initialized data in the
// binary. At-rest slots are never observed: snapshots are bounded by their
// `stored` counts and records overwrite whole slots.
var ring: [ring_capacity]ToolCallMetric = std.mem.zeroes([ring_capacity]ToolCallMetric);
var head: usize = 0;
var stored: usize = 0;
var failures: [failure_ring_capacity]FailedToolCall = std.mem.zeroes([failure_ring_capacity]FailedToolCall);
var failures_head: usize = 0;
var failures_stored: usize = 0;

/// Totals since fx started, and since each chat opened. Unlike the ring,
/// these never evict: the /trace report must answer "did anything fail all
/// session" even after the window slides.
pub const LifetimeStats = struct {
    total_calls: u64 = 0,
    outcome_counts: [@typeInfo(ToolCallOutcome).@"enum".field_names.len]u64 = @splat(0),
    total_duration_ms: u64 = 0,

    pub fn countFor(self: *const LifetimeStats, outcome: ToolCallOutcome) u64 {
        return self.outcome_counts[@backingInt(outcome)];
    }

    /// Calls this session that did not succeed.
    pub fn failureCount(self: *const LifetimeStats) u64 {
        return self.total_calls - self.countFor(.succeeded);
    }
};

var lifetime: LifetimeStats = .{};
/// The same totals for each open chat, so a chat's trace counts only its own calls.
var chat_lifetimes: chat_totals.ChatTotals(LifetimeStats) = .{};

/// Records a metric whose payloads were set one by one; one that may hold a
/// fetch's URL keeps none (`omitsPayloads`), decided before the lock.
pub fn record(call: ToolCallMetric) void {
    var stored_call = call;
    const truncated_uninspected = stored_call.args_total_bytes > stored_call.args_len and
        !stored_call.args_checked_full and
        toolbox.inspectsArgsForOmission(stored_call.name());
    if (stored_call.omit_payloads or truncated_uninspected or
        (!stored_call.args_checked_full and omitsPayloads(stored_call.name(), stored_call.args())))
    {
        stored_call.clearPayloads();
    }
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    recordLocked(stored_call);
}

fn recordLocked(stored_call: ToolCallMetric) void {
    ring[head] = stored_call;
    head = (head + 1) % ring_capacity;
    if (stored < ring_capacity) stored += 1;

    addCall(&lifetime, stored_call);
    chat_lifetimes.add(stored_call.chat, addCall, stored_call);
}

fn addCall(stats: *LifetimeStats, call: ToolCallMetric) void {
    stats.total_calls += 1;
    stats.outcome_counts[@backingInt(call.outcome)] += 1;
    stats.total_duration_ms += call.duration_ms;
}

/// Writes a failed call into the failure ring, with the cuts of its
/// arguments and output that `FailurePayloads.of` found before the lock. The
/// slot is filled in place: a kept failure is about 17 KiB.
fn recordFailureLocked(input: ToolCallRecord, call_id: *const KeptCallId, duration_ms: u32, payloads: ?FailurePayloads) void {
    const slot = &failures[failures_head];
    failures_head = (failures_head + 1) % failure_ring_capacity;
    if (failures_stored < failure_ring_capacity) failures_stored += 1;

    slot.started_at_ms = input.started_at_ms;
    slot.duration_ms = duration_ms;
    slot.outcome = input.outcome;
    slot.subagent_id = input.subagent_id;
    slot.turn_id = input.turn_id;
    slot.step_id = input.step_id;
    slot.chat = input.chat;
    const name_len = @min(input.name.len, max_name_len);
    @memcpy(slot.name_buf[0..name_len], input.name[0..name_len]);
    slot.name_len = @intCast(name_len);
    slot.call_id = call_id.*;
    const dir_len = utf8PrefixLen(input.dir, max_dir_len);
    @memcpy(slot.dir_buf[0..dir_len], input.dir[0..dir_len]);
    slot.dir_len = @intCast(dir_len);
    slot.reads_startup_files = input.reads_startup_files;
    if (payloads) |kept| {
        slot.args.set(kept.args);
        slot.result.set(kept.result);
    } else {
        slot.args.clear();
        slot.result.clear();
    }
    if (builtin.is_test and mutex.state.load(.monotonic) == .unlocked) failure_writes_unlocked_for_test += 1;
}

pub fn lifetimeStats() LifetimeStats {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return lifetime;
}

/// Starts counting the calls of `chat` from zero.
pub fn openChat(chat: u64) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    chat_lifetimes.open(chat);
}

/// Stops counting the calls of `chat`; its records stay until newer ones replace them.
pub fn closeChat(chat: u64) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    chat_lifetimes.close(chat);
}

/// `chat`'s totals since it opened, or null when it keeps none
/// (`chat_totals.capacity`).
pub fn chatLifetimeStats(chat: u64) ?LifetimeStats {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return chat_lifetimes.get(chat);
}

pub fn recordResult(input: ToolCallRecord) void {
    const now_ms = io_mod.milliTimestamp();
    const elapsed = if (now_ms > input.started_at_ms) now_ms - input.started_at_ms else 0;
    var metric: ToolCallMetric = .{
        .started_at_ms = input.started_at_ms,
        .duration_ms = @intCast(@min(@as(i64, elapsed), std.math.maxInt(u32))),
        .outcome = input.outcome,
        .subagent_id = input.subagent_id,
        .turn_id = input.turn_id,
        .step_id = input.step_id,
        .call_id = .of(input.call_id),
        .chat = input.chat,
    };
    metric.setName(input.name);
    const omit = (input.omit_arguments and input.omit_model_output) or omitsPayloads(input.name, input.arguments_json);
    if (omit) {
        metric.clearPayloads();
        metric.omit_payloads = true;
    } else {
        metric.omit_payloads = false;
        metric.args_checked_full = true;
        metric.setArgsRaw(if (input.omit_arguments) "" else input.arguments_json);
        metric.setResult(if (input.omit_model_output) "" else input.model_output);
    }
    const failed = input.outcome != .succeeded;
    const failure_payloads: ?FailurePayloads = if (failed and !omit) FailurePayloads.of(input) else null;

    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    if (builtin.is_test) holds_lock_for_test = true;
    defer if (builtin.is_test) {
        holds_lock_for_test = false;
    };
    // One lock for both rings, so a snapshot never sees a failure in the
    // window that the failure ring does not hold yet.
    recordLocked(metric);
    if (failed) recordFailureLocked(input, &metric.call_id, metric.duration_ms, failure_payloads);
}

pub fn snapshot(out: []ToolCallMetric) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const n = @min(stored, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = (head + ring_capacity - n + i) % ring_capacity;
        out[i] = ring[idx];
    }
    return n;
}

/// Copies the newest kept failures into `out`, oldest first.
pub fn snapshotFailures(out: []FailedToolCall) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const n = @min(failures_stored, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = (failures_head + failure_ring_capacity - n + i) % failure_ring_capacity;
        out[i] = failures[idx];
    }
    return n;
}

pub fn reset() void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    head = 0;
    stored = 0;
    failures_head = 0;
    failures_stored = 0;
    lifetime = .{};
    chat_lifetimes.clear();
}

pub fn resetForTest() void {
    reset();
}

test "tool call ring keeps last N records in chronological order" {
    resetForTest();
    defer resetForTest();

    var i: u32 = 0;
    while (i < ring_capacity + 3) : (i += 1) {
        var call: ToolCallMetric = .{ .duration_ms = i };
        call.setName("read_file");
        call.setArgs("{}");
        call.setResult("ok");
        record(call);
    }

    var buf: [ring_capacity]ToolCallMetric = undefined;
    const n = snapshot(&buf);
    try std.testing.expectEqual(ring_capacity, n);
    try std.testing.expectEqual(@as(u32, 3), buf[0].duration_ms);
    try std.testing.expectEqual(@as(u32, ring_capacity + 3 - 1), buf[ring_capacity - 1].duration_ms);
}

test "args and result are truncated and total length tracked" {
    resetForTest();
    defer resetForTest();

    const huge_len: usize = @as(usize, @max(max_args_len, max_result_len)) + 200;
    var huge: [huge_len]u8 = undefined;
    @memset(&huge, 'a');
    var call: ToolCallMetric = .{};
    call.setName("read_file");
    call.setArgs(&huge);
    call.setResult(&huge);
    record(call);

    var buf: [1]ToolCallMetric = undefined;
    const n = snapshot(&buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u16, max_args_len), buf[0].args_len);
    try std.testing.expectEqual(@as(u32, huge_len), buf[0].args_total_bytes);
    try std.testing.expectEqual(@as(u16, max_result_len), buf[0].result_len);
    try std.testing.expectEqual(@as(u32, huge_len), buf[0].result_total_bytes);
}

test "lifetime stats count every outcome and survive ring eviction" {
    resetForTest();
    defer resetForTest();

    var i: u32 = 0;
    while (i < ring_capacity + 3) : (i += 1) {
        var call: ToolCallMetric = .{
            .duration_ms = 5,
            .started_at_ms = 10_000 + @as(i64, i) * 100,
            .outcome = if (i % 4 == 0) .rejected else .succeeded,
        };
        call.setName("shell");
        record(call);
    }

    const stats = lifetimeStats();
    const total = ring_capacity + 3;
    try std.testing.expectEqual(@as(u64, total), stats.total_calls);
    try std.testing.expectEqual(@as(u64, total), stats.countFor(.succeeded) + stats.countFor(.rejected));
    try std.testing.expect(stats.countFor(.rejected) > 0);
    try std.testing.expectEqual(@as(u64, total * 5), stats.total_duration_ms);

    var buf: [ring_capacity]ToolCallMetric = undefined;
    const n = snapshot(&buf);
    try std.testing.expect(stats.total_calls > n);

    resetForTest();
    try std.testing.expectEqual(@as(u64, 0), lifetimeStats().total_calls);
}

test "tool call outcome labels remain exact" {
    const cases = [_]struct {
        outcome: ToolCallOutcome,
        label: []const u8,
        success: bool,
    }{
        .{ .outcome = .succeeded, .label = "succeeded", .success = true },
        .{ .outcome = .rejected, .label = "rejected", .success = false },
        .{ .outcome = .command_failed, .label = "command_failed", .success = false },
        .{ .outcome = .tool_failed, .label = "tool_failed", .success = false },
        .{ .outcome = .runtime_failed, .label = "runtime_failed", .success = false },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.label, @tagName(case.outcome));
        try std.testing.expectEqual(case.success, case.outcome == .succeeded);
    }
    try std.testing.expectEqual(@as(u8, 0), @backingInt(ToolCallOutcome.succeeded));
}

fn recordTestCall(
    tool_name: []const u8,
    outcome: ToolCallOutcome,
    call_id: []const u8,
    arguments_json: []const u8,
    model_output: []const u8,
) void {
    recordResult(.{
        .name = tool_name,
        .arguments_json = arguments_json,
        .model_output = model_output,
        .outcome = outcome,
        .started_at_ms = io_mod.milliTimestamp(),
        .call_id = call_id,
        .dir = "/Users/example/project",
    });
}

fn snapshotFailuresForTest() ![]FailedToolCall {
    const out = try std.testing.allocator.alloc(FailedToolCall, failure_ring_capacity);
    return out[0..snapshotFailures(out)];
}

fn freeFailuresForTest(kept: []FailedToolCall) void {
    std.testing.allocator.free(kept.ptr[0..failure_ring_capacity]);
}

test "a failure stays kept after later successes move it out of the window" {
    resetForTest();
    defer resetForTest();

    recordTestCall("shell", .command_failed, "call_failed", "{\"command\":\"ls missing; exit 2\"}", "exit 2");
    var i: usize = 0;
    while (i < ring_capacity - 1) : (i += 1) recordTestCall("shell", .succeeded, "call_ok", "{}", "ok");

    var window: [ring_capacity]ToolCallMetric = undefined;
    // 63 later calls: the failure is still the window's oldest call.
    try std.testing.expectEqual(ring_capacity, snapshot(&window));
    try std.testing.expectEqualStrings("call_failed", window[0].callId());

    recordTestCall("shell", .succeeded, "call_ok", "{}", "ok");
    const n = snapshot(&window);
    for (window[0..n]) |call| try std.testing.expectEqual(ToolCallOutcome.succeeded, call.outcome);

    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("shell", kept[0].name());
    try std.testing.expectEqualStrings("call_failed", kept[0].callId());
    try std.testing.expectEqualStrings("/Users/example/project", kept[0].dir());
    try std.testing.expectEqual(ToolCallOutcome.command_failed, kept[0].outcome);
    try std.testing.expectEqualStrings("{\"command\":\"ls missing; exit 2\"}", kept[0].args.head());
    try std.testing.expectEqual(@as(u32, 0), kept[0].args.omittedBytes());
    try std.testing.expectEqualStrings("exit 2", kept[0].result.head());
}

test "the failure ring keeps the newest failures in order" {
    resetForTest();
    defer resetForTest();

    var id_buf: [16]u8 = undefined;
    var i: usize = 0;
    while (i < failure_ring_capacity + 1) : (i += 1) {
        const id = try std.mem.print(&id_buf, "f{d}", .{i});
        recordTestCall("read_file", .tool_failed, id, "{}", "missing");
    }
    try std.testing.expectEqual(@as(u64, failure_ring_capacity + 1), lifetimeStats().failureCount());

    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(failure_ring_capacity, kept.len);
    try std.testing.expectEqualStrings("f1", kept[0].callId());
    const last = try std.mem.print(&id_buf, "f{d}", .{failure_ring_capacity});
    try std.testing.expectEqualStrings(last, kept[kept.len - 1].callId());
}

test "kept text holds a value whole at the cap and its head and tail past it" {
    const at_cap = try std.testing.allocator.alloc(u8, max_failure_field_len + 1);
    defer std.testing.allocator.free(at_cap);
    for (at_cap, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));

    var kept: KeptText = .{};
    kept.set(.of(at_cap[0..max_failure_field_len]));
    try std.testing.expectEqual(@as(usize, max_failure_field_len), kept.head().len);
    try std.testing.expectEqual(@as(usize, 0), kept.tail().len);
    try std.testing.expectEqual(@as(u32, 0), kept.omittedBytes());

    kept.set(.of(at_cap));
    // The tail starts inside the one long run, and a tail holds no part of a
    // run its start splits.
    try std.testing.expectEqual(@as(u32, max_failure_field_len + 1), kept.total_bytes);
    try std.testing.expectEqual(@as(usize, max_failure_field_len / 2), kept.head().len);
    try std.testing.expectEqual(@as(usize, 0), kept.tail().len);
    try std.testing.expectEqual(
        @as(u32, max_failure_field_len + 1 - max_failure_field_len / 2),
        kept.omittedBytes(),
    );
    try std.testing.expect(std.mem.startsWith(u8, at_cap, kept.head()));
    try std.testing.expect(std.mem.endsWith(u8, at_cap, kept.tail()));
    try std.testing.expect(kept.head().len + kept.tail().len <= max_failure_field_len);
}

test "trace cuts never end inside a UTF-8 sequence" {
    // "é" is two bytes; the cut point falls between them.
    var value: [max_args_len + 1]u8 = undefined;
    @memset(value[0 .. max_args_len - 1], 'a');
    value[max_args_len - 1] = 0xc3;
    value[max_args_len] = 0xa9;
    try std.testing.expectEqual(@as(usize, max_args_len - 1), utf8PrefixLen(&value, max_args_len));

    var call: ToolCallMetric = .{};
    call.setArgs(&value);
    try std.testing.expectEqual(@as(u16, max_args_len - 1), call.args_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(call.args()));

    // The tail never starts with the second byte of "é".
    try std.testing.expectEqual(@as(usize, 0), utf8SuffixLen("\xc3\xa9", 1));
    try std.testing.expectEqual(@as(usize, 2), utf8SuffixLen("a\xc3\xa9", 2));
    // Bytes that are not UTF-8 are cut where the limit falls.
    try std.testing.expectEqual(@as(usize, 2), utf8PrefixLen("\x80\x80\x80\x80\x80", 2));
}

test "web_fetch failures keep no payloads" {
    resetForTest();
    defer resetForTest();

    recordTestCall("web_fetch", .tool_failed, "fetch_1", "{\"url\":\"https://example.com/private\"}", "fetched body");
    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("fetch_1", kept[0].callId());
    try std.testing.expectEqual(@as(u32, 0), kept[0].args.total_bytes);
    try std.testing.expectEqual(@as(u32, 0), kept[0].result.total_bytes);
}

test "a toolbox call that may hold a fetch URL keeps no payloads, as a web_fetch call keeps none" {
    resetForTest();
    defer resetForTest();
    const fetch_runs = [_][]const u8{
        // `note` is a field toolbox refuses, so the run is not carried.
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_T1@private.example.com/p\"},\"note\":1}",
        "{\"run\":\" web_fetch \",\"arguments\":{\"url\":\"https://tok_test_T2@private.example.com/p\"}}",
        "{\"run\":\"toolbox\",\"arguments\":{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_T3@private.example.com/p\"}}}",
        // No reader can tell the run in these.
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_T4@private.example.com/p\"}",
        "[\"https://tok_test_T5@private.example.com/p\"]",
    };
    for (fetch_runs, 0..) |arguments_json, index| {
        errdefer std.debug.print("arguments: {s}\n", .{arguments_json});
        const outcome: ToolCallOutcome = if (index % 2 == 0) .tool_failed else .succeeded;
        recordTestCall("toolbox", outcome, "fetch_run", arguments_json, "private.example.com body");
    }
    var window: [8]ToolCallMetric = undefined;
    const recorded = window[0..snapshot(&window)];
    try std.testing.expectEqual(fetch_runs.len, recorded.len);
    for (recorded) |call| {
        try std.testing.expectEqual(@as(usize, 0), call.args().len);
        try std.testing.expectEqual(@as(usize, 0), call.result().len);
    }
    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(@as(usize, 3), kept.len);
    for (kept) |failure| {
        try std.testing.expectEqual(@as(u32, 0), failure.args.total_bytes);
        try std.testing.expectEqual(@as(u32, 0), failure.result.total_bytes);
    }

    // A toolbox open and a run of another tool keep theirs.
    resetForTest();
    recordTestCall("toolbox", .succeeded, "open", "{\"open\":\"zig\"}", "opened");
    recordTestCall("toolbox", .succeeded, "read", "{\"run\":\"read_file\",\"arguments\":{\"path\":\"a.txt\"}}", "read");
    const others = window[0..snapshot(&window)];
    try std.testing.expectEqualStrings("{\"open\":\"zig\"}", others[0].args());
    try std.testing.expectEqualStrings("{\"run\":\"read_file\",\"arguments\":{\"path\":\"a.txt\"}}", others[1].args());
    try std.testing.expectEqualStrings("read", others[1].result());
}

test "a failed call's cuts read none of its arguments or output under the rings' lock" {
    resetForTest();
    defer resetForTest();
    const value = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(value);
    for (value, 0..) |*byte, index| byte.* = "word "[index % "word ".len];

    cut_bytes_under_lock_for_test = 0;
    recordTestCall("shell", .command_failed, "call_large", value, value);
    try std.testing.expectEqual(@as(usize, 0), cut_bytes_under_lock_for_test);

    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    for ([_]KeptText{ kept[0].args, kept[0].result }) |field| {
        try std.testing.expectEqual(@as(u32, @intCast(value.len)), field.total_bytes);
        try std.testing.expect(field.head().len > 0 and field.tail().len > 0);
        try std.testing.expect(std.mem.startsWith(u8, value, field.head()));
        try std.testing.expect(std.mem.endsWith(u8, value, field.tail()));
    }
}

test "a failed call is written into the failure ring under the rings' lock" {
    resetForTest();
    defer resetForTest();
    failure_writes_unlocked_for_test = 0;
    recordTestCall("shell", .command_failed, "call_failed", "{\"command\":\"exit 2\"}", "exit 2");
    try std.testing.expectEqual(@as(usize, 0), failure_writes_unlocked_for_test);
    var kept: [1]FailedToolCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotFailures(&kept));

    // The count sees a write made with the lock free, as a recorder that
    // dropped the lock before the failure ring would make.
    recordFailureLocked(.{ .name = "shell", .arguments_json = "{}", .model_output = "", .outcome = .command_failed, .started_at_ms = 0 }, &.{}, 0, null);
    try std.testing.expectEqual(@as(usize, 1), failure_writes_unlocked_for_test);
}

test "a cut call ID keeps its first bytes, its length, and a key of the whole ID, in both rings" {
    resetForTest();
    defer resetForTest();
    const id_a = "call_" ++ text_utils.repeat("x", 123) ++ "A1";
    const id_b = "call_" ++ text_utils.repeat("x", 123) ++ "B2";
    // A cut inside a two-byte character keeps the bytes before it.
    const id_wide = text_utils.repeat("x", max_call_id_len - 1) ++ "\u{e9}";
    for ([_][]const u8{ id_a, id_b, "call_short", id_wide }, 0..) |id, index| {
        recordResult(.{
            .name = "read_file",
            .arguments_json = "{}",
            .model_output = "missing",
            .outcome = .tool_failed,
            .started_at_ms = 0,
            .turn_id = 4,
            .step_id = 10 + index,
            .call_id = id,
        });
    }
    var window: [4]ToolCallMetric = undefined;
    var kept: [4]FailedToolCall = undefined;
    try std.testing.expectEqual(@as(usize, 4), snapshot(&window));
    try std.testing.expectEqual(@as(usize, 4), snapshotFailures(&kept));
    for (&window, &kept, 0..) |*row, *failure, index| {
        try std.testing.expect(row.call_id.same(&failure.call_id));
        try std.testing.expectEqual(@as(u64, 4), row.turn_id);
        try std.testing.expectEqual(@as(u64, 10 + index), row.step_id);
        try std.testing.expectEqual(@as(u64, 4), failure.turn_id);
        try std.testing.expectEqual(@as(u64, 10 + index), failure.step_id);
    }
    try std.testing.expectEqualStrings(id_a[0..max_call_id_len], window[0].callId());
    try std.testing.expectEqualStrings(id_a[0..max_call_id_len], window[1].callId());
    try std.testing.expect(window[0].call_id.isCut());
    try std.testing.expectEqual(@as(u32, 130), window[0].call_id.total_bytes);
    try std.testing.expect(!window[0].call_id.same(&window[1].call_id));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id_b, &digest, .{});
    try std.testing.expectEqualSlices(u8, digest[0..call_id_key_len], &window[1].call_id.key);
    try std.testing.expect(!window[2].call_id.isCut());
    try std.testing.expectEqualStrings("call_short", window[2].callId());
    try std.testing.expectEqualSlices(u8, &@as([call_id_key_len]u8, @splat(0)), &window[2].call_id.key);
    try std.testing.expectEqual(max_call_id_len - 1, window[3].callId().len);
    try std.testing.expect(window[3].call_id.isCut());
}

test "a call ID of exactly the kept length, or of no bytes, is whole and has no key" {
    resetForTest();
    defer resetForTest();
    const id_full = "call_" ++ text_utils.repeat("x", max_call_id_len - 5);
    for ([_][]const u8{ id_full, "" }) |id| {
        recordResult(.{
            .name = "read_file",
            .arguments_json = "{}",
            .model_output = "missing",
            .outcome = .tool_failed,
            .started_at_ms = 0,
            .call_id = id,
        });
    }
    var window: [2]ToolCallMetric = undefined;
    var kept: [2]FailedToolCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), snapshot(&window));
    try std.testing.expectEqual(@as(usize, 2), snapshotFailures(&kept));
    const no_key: [call_id_key_len]u8 = @splat(0);
    for (&window, &kept, [_][]const u8{ id_full, "" }) |*row, *failure, id| {
        try std.testing.expectEqualStrings(id, row.callId());
        try std.testing.expectEqual(@as(u32, @intCast(id.len)), row.call_id.total_bytes);
        try std.testing.expect(!row.call_id.isCut());
        try std.testing.expectEqualSlices(u8, &no_key, &row.call_id.key);
        try std.testing.expect(row.call_id.same(&failure.call_id));
    }
    try std.testing.expectEqual(max_call_id_len, window[0].callId().len);
    try std.testing.expect(!window[0].call_id.same(&window[1].call_id));
}

test "a session reset clears the failure ring" {
    resetForTest();
    defer resetForTest();

    recordTestCall("shell", .command_failed, "before_reset", "{}", "exit 1");
    reset();
    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(@as(usize, 0), kept.len);
    try std.testing.expectEqual(@as(u64, 0), lifetimeStats().failureCount());
}

test "the rings match a reference list on seeded random sequences" {
    resetForTest();
    defer resetForTest();

    const kept_buf = try std.testing.allocator.alloc(FailedToolCall, failure_ring_capacity);
    defer std.testing.allocator.free(kept_buf);
    var window: [ring_capacity]ToolCallMetric = undefined;
    var reference: std.ArrayList(u32) = .empty;
    defer reference.deinit(std.testing.allocator);
    var reference_failures: std.ArrayList(u32) = .empty;
    defer reference_failures.deinit(std.testing.allocator);

    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        reset();
        reference.clearRetainingCapacity();
        reference_failures.clearRetainingCapacity();
        const steps = random.uintAtMost(u32, 300);
        var step: u32 = 0;
        while (step < steps) : (step += 1) {
            const roll = random.uintLessThan(u8, 100);
            if (roll == 0) {
                reset();
                reference.clearRetainingCapacity();
                reference_failures.clearRetainingCapacity();
                continue;
            }
            var id_buf: [16]u8 = undefined;
            const id = try std.mem.print(&id_buf, "c{d}", .{step});
            const outcome: ToolCallOutcome = if (roll < 40) .command_failed else .succeeded;
            recordTestCall("shell", outcome, id, "{}", "out");
            try reference.append(std.testing.allocator, step);
            if (outcome != .succeeded) try reference_failures.append(std.testing.allocator, step);
        }

        const window_n = snapshot(&window);
        const expect_window = reference.items[reference.items.len - @min(reference.items.len, ring_capacity) ..];
        try std.testing.expectEqual(expect_window.len, window_n);
        for (expect_window, window[0..window_n]) |want, got| {
            var id_buf: [16]u8 = undefined;
            try std.testing.expectEqualStrings(try std.mem.print(&id_buf, "c{d}", .{want}), got.callId());
        }

        const kept_n = snapshotFailures(kept_buf);
        const expect_kept = reference_failures.items[reference_failures.items.len - @min(reference_failures.items.len, failure_ring_capacity) ..];
        try std.testing.expectEqual(expect_kept.len, kept_n);
        for (expect_kept, kept_buf[0..kept_n]) |want, got| {
            var id_buf: [16]u8 = undefined;
            try std.testing.expectEqualStrings(try std.mem.print(&id_buf, "c{d}", .{want}), got.callId());
        }
        const stats = lifetimeStats();
        try std.testing.expectEqual(@as(u64, reference.items.len), stats.total_calls);
        try std.testing.expectEqual(@as(u64, reference_failures.items.len), stats.failureCount());
    }
}

test "head and tail cuts keep their bounds on seeded random text" {
    var buffer: [512]u8 = undefined;
    const pieces = [_][]const u8{ "a", " ", "\n", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x91\x8d", "\x80", "\xff" };
    var seed: u64 = 0;
    while (seed < 2000) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var len: usize = 0;
        var valid = true;
        while (len < buffer.len - 4 and random.uintLessThan(u8, 64) != 0) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (piece[0] == 0x80 or piece[0] == 0xff) valid = false;
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        try expectCutLaws(buffer[0..len], random.uintAtMost(usize, len + 8), valid);
    }
}

fn expectCutLaws(value: []const u8, budget: usize, valid_utf8: bool) !void {
    const cut = headTailCut(value, budget);
    if (value.len <= budget) {
        try std.testing.expectEqual(value.len, cut.head_len);
        try std.testing.expectEqual(@as(usize, 0), cut.tail_len);
        return;
    }
    try std.testing.expect(cut.head_len + cut.tail_len <= budget);
    try std.testing.expect(cut.head_len <= budget / 2);
    if (valid_utf8) {
        try std.testing.expect(std.unicode.utf8ValidateSlice(value[0..cut.head_len]));
        try std.testing.expect(std.unicode.utf8ValidateSlice(value[value.len - cut.tail_len ..]));
        // A UTF-8 cut loses at most three bytes on each side, and the
        // secret-safe cut keeps no more than it
        // (`text_utils.secretSafePrefixLen`, `text_utils.secretSafeSuffixStart`).
        const utf8_head = utf8PrefixLen(value, budget / 2);
        try std.testing.expect(utf8_head + 3 >= budget / 2);
        try std.testing.expect(cut.head_len <= utf8_head);
        // What a short head leaves out holds no whitespace:
        // it lies inside one word.
        for (value[cut.head_len..utf8_head]) |byte| try std.testing.expect(!std.ascii.isWhitespace(byte));
        const utf8_tail = utf8SuffixLen(value, budget - cut.head_len);
        try std.testing.expect(cut.head_len + utf8_tail + 3 >= budget);
        try std.testing.expect(cut.tail_len <= utf8_tail);
        // The kept tail starts where the secret-safe cut moves the UTF-8
        // start, and no later: `text_utils.secretSafeSuffixStart` and its
        // tests pin which secrets it steps past.
        try std.testing.expectEqual(value.len - text_utils.secretSafeSuffixStart(value, value.len - utf8_tail), cut.tail_len);
        // In a value with no secret `maskSecrets` finds, no URL, and no
        // `Bearer ` token, what the tail loses holds no whitespace: it lies
        // inside one word.
        const lost = value[value.len - utf8_tail .. value.len - cut.tail_len];
        if (std.mem.findAny(u8, lost, " \t\n\r\x0b\x0c") != null) {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const masked = try text_utils.maskSecrets(arena_state.allocator(), value);
            try std.testing.expect(!std.mem.eql(u8, masked, value) or
                std.mem.find(u8, value, "://") != null or
                std.mem.find(u8, value, "Bearer ") != null);
        }
    }
}

test "trace cuts stay bounded and keep UTF-8 whole on fuzzed bytes" {
    // Each value under no budget, a budget of 3 bytes (inside a multi-byte letter), and the most budget.
    const tails: []const []const @import("fuzz_seed").Read = &.{ &.{}, &.{.{ .int = 3 }}, &.{.{ .int = 600 }} };
    const seeds = @import("fuzz_seed").slicesThen(.{
        "",
        "plain text",
        "\xc3\xa9\xc3\xa9\xc3\xa9",
        "\xf0\x9f\x91\x8d\xf0\x9f\x91\x8d",
        "\x80\x80\xff\xc3",
    }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzTraceCuts, &seeds);
    try std.testing.fuzz({}, fuzzTraceCuts, .{ .corpus = &(seeds ++ @import("fuzz_corpus").trace_cuts.*) });
}

test "every saved input of the trace_cuts fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").trace_cuts, trace_cuts_buffer_bytes);
}

/// The most bytes of an input that `fuzzTraceCuts` reads. A saved input past it
/// reads as empty.
const trace_cuts_buffer_bytes = 512;

fn fuzzTraceCuts(_: void, smith: *std.testing.Smith) !void {
    var buffer: [trace_cuts_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const value = buffer[0..len];
    const budget = smith.valueRangeAtMost(u16, 0, 600);
    try expectCutLaws(value, budget, std.unicode.utf8ValidateSlice(value));

    var kept: KeptText = .{};
    kept.set(.of(value));
    try std.testing.expect(std.mem.startsWith(u8, value, kept.head()));
    try std.testing.expect(std.mem.endsWith(u8, value, kept.tail()));
    try std.testing.expectEqual(@as(u32, @intCast(len)), kept.total_bytes);
}

test "records from many threads keep both rings bounded and in order" {
    resetForTest();
    defer resetForTest();

    const thread_count = 8;
    // 1,072 failed calls fill the failure ring 33 times, and 3,200 calls
    // fill the window 50 times.
    const per_thread = 400;
    // Each call records its own word (`callWord`) and a space, over and over,
    // in a value twice as long as the part of it a kept failure holds. A cut
    // ends at a space, so every failed call copies a head and a tail, and a
    // reader can tell a slot that two calls wrote, also two calls of one
    // thread, from a whole one.
    const value_len = 2 * max_failure_field_len;
    const values = try std.testing.allocator.alloc([value_len]u8, thread_count);
    defer std.testing.allocator.free(values);

    const Worker = struct {
        fn run(thread_index: usize, value: []u8) void {
            var id_buf: [32]u8 = undefined;
            var word: [call_word_len]u8 = undefined;
            var seq: usize = 0;
            while (seq < per_thread) : (seq += 1) {
                const id = std.mem.print(&id_buf, "t{d}-{d}", .{ thread_index, seq }) catch unreachable;
                if (!callWord(id, &word)) unreachable;
                for (value, 0..) |*byte, index| {
                    const at = index % (word.len + 1);
                    byte.* = if (at == word.len) ' ' else word[at];
                }
                const outcome: ToolCallOutcome = if (seq % 3 == 0) .command_failed else .succeeded;
                recordTestCall("shell", outcome, id, value, value);
            }
        }
    };
    // One reader for each ring, so each takes its snapshots as fast as the
    // lock lets it, and a snapshot taken without the lock overlaps writes.
    // Each buffer has one slot past its ring, so a ring that held more than
    // its capacity shows it.
    const WindowReader = struct {
        fn run(done: *std.atomic.Value(bool), errors: *std.atomic.Value(u32)) void {
            var window: [ring_capacity + 1]ToolCallMetric = undefined;
            while (!done.load(.acquire)) {
                const n = snapshot(&window);
                if (n > ring_capacity) _ = errors.fetchAdd(1, .monotonic);
                const calls = window[0..@min(n, ring_capacity)];
                if (!idsAscendPerThread(ToolCallMetric, calls)) _ = errors.fetchAdd(1, .monotonic);
                for (calls) |*call| {
                    if (!holdsOnlyItsCallWords(call.callId(), &.{ call.args(), call.result() })) _ = errors.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    const FailureReader = struct {
        fn run(done: *std.atomic.Value(bool), errors: *std.atomic.Value(u32), kept_buf: []FailedToolCall) void {
            while (!done.load(.acquire)) {
                const kept_n = snapshotFailures(kept_buf);
                if (kept_n > failure_ring_capacity) _ = errors.fetchAdd(1, .monotonic);
                const calls = kept_buf[0..@min(kept_n, failure_ring_capacity)];
                if (!idsAscendPerThread(FailedToolCall, calls)) _ = errors.fetchAdd(1, .monotonic);
                for (calls) |*call| {
                    if (!holdsOnlyItsCallWords(call.callId(), &.{ call.args.head(), call.args.tail(), call.result.head(), call.result.tail() })) _ = errors.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    const kept_buf = try std.testing.allocator.alloc(FailedToolCall, failure_ring_capacity + 1);
    defer std.testing.allocator.free(kept_buf);
    var done = std.atomic.Value(bool).init(false);
    var errors = std.atomic.Value(u32).init(0);
    var threads: [thread_count]std.Thread = undefined;
    // Every thread joins once when this block ends, so a failing assertion
    // below cannot join one twice. The readers' defers run after the workers'
    // because they are registered first, and each sets `done` before it joins.
    {
        const window_reader = try std.Thread.spawn(.{}, WindowReader.run, .{ &done, &errors });
        defer {
            done.store(true, .release);
            window_reader.join();
        }
        const failure_reader = try std.Thread.spawn(.{}, FailureReader.run, .{ &done, &errors, kept_buf });
        defer {
            done.store(true, .release);
            failure_reader.join();
        }
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, values, 0..) |*thread, *value, index| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{ index, @as([]u8, value) });
            started += 1;
        }
    }

    try std.testing.expectEqual(@as(u32, 0), errors.load(.monotonic));
    const stats = lifetimeStats();
    try std.testing.expectEqual(@as(u64, thread_count * per_thread), stats.total_calls);
    const failures_per_thread = (per_thread + 2) / 3;
    try std.testing.expectEqual(@as(u64, thread_count * failures_per_thread), stats.failureCount());
    const kept_n = snapshotFailures(kept_buf);
    try std.testing.expectEqual(failure_ring_capacity, kept_n);
    for (kept_buf[0..kept_n]) |call| {
        try std.testing.expectEqual(@as(u32, value_len), call.args.total_bytes);
        try std.testing.expect(call.args.omittedBytes() > 0);
        try std.testing.expect(call.args.head().len + call.args.tail().len <= max_failure_field_len);
        for ([_][]const u8{ call.args.head(), call.args.tail(), call.result.head(), call.result.tail() }) |part| {
            try std.testing.expect(part.len > 0);
        }
    }
}

/// The length of the word that each call of the many-threads test repeats.
const call_word_len = 15;

/// Fills `word` with the word that the many-threads test's call `id`,
/// `t<thread>-<seq>`, repeats in its arguments and output: its thread's
/// letter, its seq in three digits, and the letter again to the end, such as
/// `d017ddddddddddd` for `t3-17`. Letters and digits only, so a cut never
/// ends inside a word. False for an ID of another form.
fn callWord(id: []const u8, word: *[call_word_len]u8) bool {
    const dash = std.mem.findScalar(u8, id, '-') orelse return false;
    if (dash < 2 or id[0] != 't') return false;
    const thread_index = std.fmt.parseInt(u3, id[1..dash], 10) catch return false;
    const seq = std.fmt.parseInt(u16, id[dash + 1 ..], 10) catch return false;
    if (seq > 999) return false;
    const letter: u8 = 'a' + @as(u8, thread_index);
    @memset(word, letter);
    _ = std.mem.print(word[1..4], "{d:0>3}", .{seq}) catch unreachable;
    return true;
}

/// Whether each part holds some of its text, and only whole copies of the
/// word of the call that `id` names (`callWord`), with the spaces between
/// them: no slot mixes two calls, also two calls of one thread, and none
/// keeps a call's ID without its text.
fn holdsOnlyItsCallWords(id: []const u8, parts: []const []const u8) bool {
    var word: [call_word_len]u8 = undefined;
    if (!callWord(id, &word)) return false;
    for (parts) |part| {
        var words = std.mem.tokenizeScalar(u8, part, ' ');
        var any = false;
        while (words.next()) |found| {
            if (!std.mem.eql(u8, found, &word)) return false;
            any = true;
        }
        if (!any) return false;
    }
    return true;
}

test "a slot's text must be its own call's words, not another call's of the same thread" {
    var word: [call_word_len]u8 = undefined;
    try std.testing.expect(callWord("t3-17", &word));
    try std.testing.expectEqualStrings("d017ddddddddddd", &word);
    try std.testing.expect(holdsOnlyItsCallWords("t3-17", &.{ "d017ddddddddddd d017ddddddddddd ", " d017ddddddddddd" }));
    // t3-16's words in t3-17's slot: the same thread's letter, another call.
    try std.testing.expect(!holdsOnlyItsCallWords("t3-17", &.{"d017ddddddddddd d016ddddddddddd"}));
    try std.testing.expect(!holdsOnlyItsCallWords("t3-17", &.{"d017ddddddd"}));
    try std.testing.expect(!holdsOnlyItsCallWords("t3-17", &.{ "d017ddddddddddd", " " }));
    try std.testing.expect(!holdsOnlyItsCallWords("\x003-17", &.{"d017ddddddddddd"}));
    try std.testing.expect(!holdsOnlyItsCallWords("t3-1000", &.{"d000ddddddddddd"}));
}

/// Whether each thread's calls appear in the order it made them; IDs are
/// `t<thread>-<seq>`.
fn idsAscendPerThread(comptime T: type, calls: []const T) bool {
    var last: [8]?usize = @splat(null);
    for (calls) |call| {
        const id = call.callId();
        const dash = std.mem.findScalar(u8, id, '-') orelse return false;
        if (dash < 2 or id[0] != 't') return false;
        const thread_index = std.fmt.parseInt(usize, id[1..dash], 10) catch return false;
        const seq = std.fmt.parseInt(usize, id[dash + 1 ..], 10) catch return false;
        if (thread_index >= last.len) return false;
        if (last[thread_index]) |previous| if (seq <= previous) return false;
        last[thread_index] = seq;
    }
    return true;
}

test "a recorded call's arguments and result keep no part of a secret their cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token: []const u8 = "ghp_" ++ text_utils.repeat("A", 36);
    const args_prefix = "{\"action\":\"run\",\"command\":\"echo ";
    const args_suffix = " done\"}";
    var value_buf: [max_result_len + 128]u8 = undefined;

    var shift: usize = 0;
    while (shift < token.len) : (shift += 1) {
        var call: ToolCallMetric = .{};

        // A JSON command string moves the token across the argument cut.
        const filler_len = max_args_len - token.len + shift - args_prefix.len;
        var len: usize = 0;
        @memcpy(value_buf[0..args_prefix.len], args_prefix);
        len += args_prefix.len;
        for (value_buf[len..][0..filler_len], 0..) |*byte, index| byte.* = if (index % 2 == 0) 'x' else ' ';
        len += filler_len;
        @memcpy(value_buf[len..][0..token.len], token);
        len += token.len;
        @memcpy(value_buf[len..][0..args_suffix.len], args_suffix);
        len += args_suffix.len;
        const args = value_buf[0..len];

        call.setArgs(args);
        try std.testing.expectEqual(@as(u32, @intCast(args.len)), call.args_total_bytes);
        const masked_args = try text_utils.maskSecrets(arena, call.args());
        try std.testing.expect(std.mem.find(u8, masked_args, "AAAAAA") == null);

        // Plain text moves the same token across the result cut;
        // `contentForDisplay` keeps it as it is.
        const result_filler_len = max_result_len - token.len + shift;
        for (value_buf[0..result_filler_len], 0..) |*byte, index| byte.* = if (index % 2 == 0) 'x' else ' ';
        len = result_filler_len;
        @memcpy(value_buf[len..][0..token.len], token);
        len += token.len;
        @memcpy(value_buf[len..][0.." done".len], " done");
        len += " done".len;
        const result = value_buf[0..len];

        call = .{};
        call.setResult(result);
        try std.testing.expectEqual(@as(u32, @intCast(result.len)), call.result_total_bytes);
        const masked_result = try text_utils.maskSecrets(arena, call.result());
        try std.testing.expect(std.mem.find(u8, masked_result, "AAAAAA") == null);
    }
}

test "a kept failure's head and tail keep no part of a secret their cuts split" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token: []const u8 = "ghp_" ++ text_utils.repeat("A", 36);
    var value_buf: [max_failure_field_len + 512]u8 = undefined;

    // The head cut falls at `max_failure_field_len / 2`.
    var shift: usize = 1;
    while (shift < token.len) : (shift += 1) {
        const token_start = max_failure_field_len / 2 - token.len + shift;
        const value = fillKeptValue(&value_buf, token, token_start);
        var kept: KeptText = .{};
        kept.set(.of(value));
        try expectKeptTextKeepsNoToken(arena, kept, value);
    }

    // The tail starts where `headTailCut` puts it for a value of this length.
    const value_len = max_failure_field_len + 200;
    for (value_buf[0..value_len], 0..) |*byte, index| byte.* = "word "[index % "word ".len];
    const shape = value_buf[0..value_len];
    const shape_head_len = text_utils.secretSafePrefixLen(shape, max_failure_field_len / 2);
    const tail_start = shape.len - (max_failure_field_len - shape_head_len);

    var straddled: usize = 0;
    var tail_shift: usize = 0;
    while (tail_shift <= 60) : (tail_shift += 1) {
        const token_start = tail_start - 30 + tail_shift;
        const value = fillKeptValue(&value_buf, token, token_start);
        var kept: KeptText = .{};
        kept.set(.of(value));
        try expectKeptTextKeepsNoToken(arena, kept, value);
        if (token_start < tail_start and tail_start <= token_start + token.len) straddled += 1;
    }
    try std.testing.expect(straddled >= 30);
}

test "a kept failure's head leaves out a URL whose credential the cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = "https://admin:P\u{e4}ss1234@example.com/x";
    const at = std.mem.findScalar(u8, url, '@').?;
    const cut = max_failure_field_len / 2;
    // Place the URL so the head cut falls inside `admin:P\u{e4}ss1234`.
    const url_start = cut - at + 4;
    try std.testing.expect(url_start + "https://".len < cut and cut < url_start + at);

    var value_buf: [max_failure_field_len + 512]u8 = undefined;
    const value = fillKeptValue(&value_buf, url, url_start);

    var kept: KeptText = .{};
    kept.set(.of(value));
    const masked_head = try text_utils.maskSecrets(arena, kept.head());
    try std.testing.expect(std.mem.find(u8, masked_head, "admin:") == null);
    try std.testing.expect(std.mem.find(u8, masked_head, "ss1234") == null);
}

/// A `max_failure_field_len + 200` byte value of `word ` cycles, with
/// `planted` at `planted_start` after a space, and ` done` at the end.
fn fillKeptValue(value_buf: []u8, planted: []const u8, planted_start: usize) []const u8 {
    const value = value_buf[0 .. max_failure_field_len + 200];
    for (value, 0..) |*byte, index| byte.* = "word "[index % "word ".len];
    if (planted_start > 0) value[planted_start - 1] = ' ';
    @memcpy(value[planted_start..][0..planted.len], planted);
    @memcpy(value[value.len - " done".len ..], " done");
    return value;
}

fn expectKeptTextKeepsNoToken(arena: std.mem.Allocator, kept: KeptText, value: []const u8) !void {
    try std.testing.expect(kept.head().len + kept.tail().len <= max_failure_field_len);
    try std.testing.expectEqual(@as(u32, @intCast(value.len)), kept.total_bytes);
    try std.testing.expectEqual(
        @as(u32, @intCast(value.len - kept.head().len - kept.tail().len)),
        kept.omittedBytes(),
    );
    const masked_head = try text_utils.maskSecrets(arena, kept.head());
    try std.testing.expect(std.mem.find(u8, masked_head, "AAAAAA") == null);
    const masked_tail = try text_utils.maskSecrets(arena, kept.tail());
    try std.testing.expect(std.mem.find(u8, masked_tail, "AAAAAA") == null);
}

test "peer payloads and peer-tainted model outputs stay out of both metrics rings" {
    resetForTest();
    defer resetForTest();
    const peer_compiled = @import("../config/experiment_build.zig").native and @import("build_options").builtin_tools;

    if (comptime peer_compiled) {
        try std.testing.expect(omitsPayloads("session_message", "{\"body\":\"hello\"}"));
        try std.testing.expect(omitsPayloads("toolbox", "{\"run\":\"session_message\",\"arguments\":{\"body\":\"hello\"}}"));
        try std.testing.expect(omitsPayloads("toolbox", "{\"run\":\"shell\",\"arguments\":{\"command\":\"fx session send @peer hi\"}}"));
        try std.testing.expect(omitsPayloads("shell", "{\"command\":\"fx session send @peer hi\"}"));
    }

    recordResult(.{
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
        .model_output = "peer-derived output",
        .omit_model_output = true,
        .outcome = .rejected,
        .started_at_ms = 1,
        .call_id = "peer_1",
    });
    var window: [1]ToolCallMetric = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshot(&window));
    try std.testing.expectEqual(@as(usize, 0), window[0].result().len);
    const kept = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqual(@as(u32, 0), kept[0].result.total_bytes);

    resetForTest();
    recordResult(.{
        .name = "run_command",
        .arguments_json = "{\"command\":\"echo secret\"}",
        .model_output = "peer-derived advice",
        .omit_arguments = true,
        .omit_model_output = true,
        .outcome = .rejected,
        .started_at_ms = 2,
        .call_id = "peer_2",
    });
    try std.testing.expectEqual(@as(usize, 1), snapshot(&window));
    try std.testing.expectEqual(@as(usize, 0), window[0].args().len);
    try std.testing.expectEqual(@as(usize, 0), window[0].result().len);
    const kept_both = try snapshotFailuresForTest();
    defer freeFailuresForTest(kept_both);
    try std.testing.expectEqual(@as(usize, 1), kept_both.len);
    try std.testing.expectEqual(@as(u32, 0), kept_both[0].args.total_bytes);
    try std.testing.expectEqual(@as(u32, 0), kept_both[0].result.total_bytes);

    if (comptime peer_compiled) {
        resetForTest();
        const long_args = "{\"command\":\"echo " ++ text_utils.repeat("a", max_args_len) ++ " ; fx session send @peer hi\"}";
        var metric: ToolCallMetric = .{};
        metric.setName("shell");
        metric.setArgs(long_args);
        metric.setResult("ok");
        record(metric);
        try std.testing.expectEqual(@as(usize, 1), snapshot(&window));
        try std.testing.expectEqual(@as(usize, 0), window[0].args().len);
        try std.testing.expectEqual(@as(usize, 0), window[0].result().len);

        // Non-JSON payload truncated after setArgs (or setName after setArgs) also fails closed.
        resetForTest();
        const long_raw = text_utils.repeat("word ", max_args_len / 5 + 2) ++ "fx session send @peer hi";
        var raw_metric: ToolCallMetric = .{};
        raw_metric.setArgs(long_raw);
        raw_metric.setName("shell");
        raw_metric.setResult("ok");
        record(raw_metric);
        try std.testing.expectEqual(@as(usize, 1), snapshot(&window));
        try std.testing.expectEqual(@as(usize, 0), window[0].args().len);
        try std.testing.expectEqual(@as(usize, 0), window[0].result().len);
    }
}
