//! Fuzz target `recovery_retry_budget` (`tests/fuzz/targets.json`).
//! `src/core/recovery/recovery.zig` imports only `std` (`scripts/check-recovery-boundary.sh`),
//! so the target lives beside its runtime host and reaches it through the front door,
//! following the same layout as `src/core/hooks_host/decoder_tests.zig`.

const std = @import("std");
const recovery = @import("../../recovery/recovery.zig");
const testing = std.testing;

/// The most bytes of a `retryBudgetFromValue` string that `fuzzRetryBudget` reads.
/// A saved input whose first slice length exceeds this reads as empty.
const recovery_retry_budget_buffer_bytes: usize = 64;
const max_script_bytes: usize = 256;
const max_steps: usize = 48;

const default_retry_budget_ms = recovery.retryBudgetFromValue(null);

const transient_kinds = [_]recovery.Failure.Kind{
    .offline,
    .dropped,
    .unreadable,
    .server,
    .rate_limited,
    .refused,
};

const all_kinds = [_]recovery.Failure.Kind{
    .offline,
    .dropped,
    .server,
    .rate_limited,
    .too_long,
    .rejected,
    .sign_in,
    .quota,
    .daily_limit,
    .content_filter,
    .unreadable,
    .refused,
    .not_sent,
};

const send_stages = [_]recovery.SendStage{
    .none,
    .connecting,
    .sending,
    .waiting_for_reply,
};

const sample_schedules = [_][]const u32{
    &.{},
    &.{0},
    &.{ 10, 50 },
    &.{ 100, 1_000, 300_000 },
};

const long_cause_text: [recovery.max_cause_text_bytes + 40]u8 = @splat('x');

test "recovery_retry_budget: retryBudgetFromValue and budgeted step keep their invariants on fuzzed input" {
    const fuzz_seed = @import("fuzz_seed");
    const tails: []const []const fuzz_seed.Read = &.{
        &.{},
        // Budget 0, start at 0, immediate transient failures.
        &.{.{ .bytes = "\x00\x00\x00\x00\x00\x01\x00\x00\x02\x00" }},
        // Budget 1000, start near maxInt(u64), mixed transient failures and ticks.
        &.{.{ .bytes = "\x02\x03\x01\x00\x00\x03\x01\x01\x04\x05\x00\x02\x03\x01" }},
        // Budget null, start at 1000, repeated transient failures never exhaust.
        &.{.{ .bytes = "\x06\x01\x02\x00\x00\x00\x01\x04\x00\x02\x03\x00\x03\x05" }},
    };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "0",
        "99",
        "100",
        "1500",
        "300000",
        "300001",
        "18446744073709551615",
        "18446744073709551616",
        "-1",
        "+100",
        "1_000",
        " 100",
        "100 ",
        "0x64",
        "fast",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzRetryBudget, &seeds);
    try testing.fuzz({}, fuzzRetryBudget, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").recovery_retry_budget.*),
    });
}

test "every saved input of the recovery_retry_budget fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").recovery_retry_budget,
        recovery_retry_budget_buffer_bytes,
    );
}

fn fuzzRetryBudget(_: void, smith: *testing.Smith) anyerror!void {
    var value_buf: [recovery_retry_budget_buffer_bytes]u8 = undefined;
    const value_bytes = value_buf[0..smith.slice(&value_buf)];
    var script_buf: [max_script_bytes]u8 = undefined;
    const script = script_buf[0..smith.slice(&script_buf)];

    const parsed_budget = try checkRetryBudgetValue(value_bytes);

    var cursor: Cursor = .{ .bytes = script };
    const budget_tag = cursor.nextByte();
    const start_tag = cursor.nextByte();
    const flags_byte = cursor.nextByte();
    const budget = pickBudget(&cursor, budget_tag, parsed_budget);
    const start_ms = pickStartMs(&cursor, start_tag);
    const fast = (flags_byte & 1) != 0;
    const salt = cursor.nextU64();
    const rest = cursor.remaining();

    try checkTransientWalk(budget, start_ms, fast, salt, rest);
    try checkTransientWalk(null, start_ms, fast, salt, rest);
    try checkMixedWalk(budget, start_ms, fast, salt, rest);
}

fn checkRetryBudgetValue(bytes: []const u8) !u64 {
    try testing.expectEqual(default_retry_budget_ms, recovery.retryBudgetFromValue(null));

    const got = recovery.retryBudgetFromValue(bytes);
    try testing.expect(got >= recovery.min_test_retry_budget_ms);
    try testing.expect(got <= default_retry_budget_ms);

    if (bytes.len == 0) {
        try testing.expectEqual(default_retry_budget_ms, got);
        return got;
    }

    if (allAsciiDigits(bytes)) {
        const expected = parseStrictDecimalInRange(bytes) orelse default_retry_budget_ms;
        try testing.expectEqual(expected, got);
        return got;
    }

    // `retryBudgetFromValue` delegates to `std.fmt.parseInt(u64, text, 10)`,
    // which accepts an optional leading `+` and interior `_` separators.
    if (hasDisallowedBudgetByte(bytes)) {
        try testing.expectEqual(default_retry_budget_ms, got);
    }
    const expected = if (std.fmt.parseInt(u64, bytes, 10)) |parsed|
        if (parsed >= recovery.min_test_retry_budget_ms and parsed <= default_retry_budget_ms)
            parsed
        else
            default_retry_budget_ms
    else |_|
        default_retry_budget_ms;
    try testing.expectEqual(expected, got);
    return got;
}

fn allAsciiDigits(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |b| {
        if (b < '0' or b > '9') return false;
    }
    return true;
}

fn hasDisallowedBudgetByte(bytes: []const u8) bool {
    for (bytes) |b| {
        if ((b >= '0' and b <= '9') or b == '+' or b == '_') continue;
        return true;
    }
    return false;
}

fn parseStrictDecimalInRange(digits: []const u8) ?u64 {
    var acc: u64 = 0;
    for (digits) |b| {
        acc = std.math.mul(u64, acc, 10) catch return null;
        acc = std.math.add(u64, acc, b - '0') catch return null;
    }
    if (acc < recovery.min_test_retry_budget_ms or acc > default_retry_budget_ms) return null;
    return acc;
}

fn checkTransientWalk(
    budget: ?u64,
    start_ms: u64,
    fast: bool,
    salt: u64,
    script: []const u8,
) !void {
    var state: recovery.State = .{};
    var now_ms = start_ms;
    const start_plan = recovery.step(&state, .{ .start = .{
        .fast = fast,
        .retry_budget_ms = budget,
        .seed_salt = salt,
    } }, now_ms);
    try checkStatusBounds(start_plan.status);
    try testing.expect(start_plan.send != null);
    try testing.expect(start_plan.finish == null);

    var cursor: Cursor = .{ .bytes = script };
    var step_index: usize = 0;
    while (step_index < max_steps and cursor.remaining().len > 0) : (step_index += 1) {
        const op = cursor.nextByte();
        const delta_tag = op >> 4;
        const kind_tag = op & 0x0f;

        if ((delta_tag & 0x08) != 0 and state.phase == .waiting and state.wait_until_ms >= now_ms) {
            now_ms = state.wait_until_ms;
        } else {
            now_ms +|= pickDeltaMs(&cursor, delta_tag & 0x07);
        }

        const was_sending = state.phase == .sending;
        const first_failure_before = state.first_failure_ms;
        const wait_before = state.wait_until_ms;

        switch (kind_tag % 5) {
            0, 1 => {
                const f_byte = cursor.nextByte();
                const failure: recovery.Failure = .{
                    .kind = transient_kinds[f_byte % transient_kinds.len],
                    .retry_after_ms = pickRetryAfterMs(&cursor, f_byte >> 3),
                    .network_changed = (f_byte & 0x80) != 0,
                };
                const plan = recovery.step(&state, .{ .failed = failure }, now_ms);
                try checkStatusBounds(plan.status);
                if (budget) |b| {
                    if (was_sending) {
                        const t0 = first_failure_before orelse now_ms;
                        const elapsed = now_ms -| t0;
                        if (b < std.math.maxInt(u64) and elapsed >= b) {
                            try testing.expectEqual(@as(?recovery.Finish, .failed), plan.finish);
                            if (plan.status) |s| try testing.expect(s.kind != .waiting);
                        }
                        if (plan.finish == null) {
                            try testing.expect(state.phase == .waiting);
                            try testing.expectEqual(@as(?u64, t0), state.first_failure_ms);
                            try testing.expect(state.wait_until_ms >= now_ms);
                            try testing.expect(state.wait_until_ms -| t0 <= b);
                            if (failure.kind != .offline) {
                                if (failure.retry_after_ms) |hint| {
                                    if (hint > 0) try testing.expect(elapsed +| hint <= b);
                                }
                            }
                        } else {
                            try testing.expectEqual(@as(?recovery.Finish, .failed), plan.finish);
                            try testing.expect(state.phase == .idle);
                            return;
                        }
                    } else {
                        try testing.expectEqual(recovery.Plan{}, plan);
                    }
                } else {
                    try testing.expect(plan.finish == null);
                }
            },
            2 => {
                const plan = recovery.step(&state, .tick, now_ms);
                try checkStatusBounds(plan.status);
                try testing.expect(plan.finish == null);
                if (budget) |b| {
                    if (state.phase == .waiting) {
                        if (state.first_failure_ms) |t0| {
                            try testing.expect(state.wait_until_ms -| t0 <= b);
                        }
                    }
                }
            },
            3 => {
                const was_waiting = state.phase == .waiting;
                const plan = recovery.step(&state, .network_up, now_ms);
                try checkStatusBounds(plan.status);
                try testing.expect(plan.finish == null);
                if (was_waiting and state.phase == .waiting) {
                    try testing.expect(state.wait_until_ms <= wait_before);
                    if (budget) |b| {
                        if (state.first_failure_ms) |t0| {
                            try testing.expect(state.wait_until_ms -| t0 <= b);
                        }
                    }
                }
            },
            else => {
                const ev: recovery.Event = if ((op & 1) == 0)
                    .responding
                else
                    .{ .stage_changed = send_stages[cursor.nextByte() % send_stages.len] };
                const plan = recovery.step(&state, ev, now_ms);
                try checkStatusBounds(plan.status);
                try testing.expect(plan.finish == null);
            },
        }
    }

    // Confirm that a finite budget strictly below maxInt(u64) terminates once elapsed >= budget
    // and the next transient failure arrives (when the u64 clock can still advance by `budget`).
    if (budget) |b| {
        if (b < std.math.maxInt(u64) and state.phase != .idle) {
            if (state.first_failure_ms == null and state.phase == .sending) {
                const first_plan = recovery.step(&state, .{ .failed = .{ .kind = .server } }, now_ms);
                try checkStatusBounds(first_plan.status);
                if (first_plan.finish != null) {
                    try testing.expectEqual(@as(?recovery.Finish, .failed), first_plan.finish);
                    try testing.expect(state.phase == .idle);
                    return;
                }
            }
            if (state.phase == .waiting) {
                now_ms = @max(now_ms, state.wait_until_ms);
                const tick_plan = recovery.step(&state, .tick, now_ms);
                try checkStatusBounds(tick_plan.status);
                try testing.expect(state.phase == .sending);
            }
            if (state.first_failure_ms) |t0| {
                now_ms = @max(now_ms, t0 +| b);
                const end_plan = recovery.step(&state, .{ .failed = .{ .kind = .server } }, now_ms);
                try checkStatusBounds(end_plan.status);
                if (now_ms -| t0 >= b) {
                    try testing.expectEqual(@as(?recovery.Finish, .failed), end_plan.finish);
                    try testing.expect(state.phase == .idle);
                    if (end_plan.status) |s| try testing.expect(s.kind != .waiting);
                }
            }
        }
    }
}

fn checkMixedWalk(
    budget: ?u64,
    start_ms: u64,
    fast: bool,
    salt: u64,
    script: []const u8,
) !void {
    var state: recovery.State = .{};
    var now_ms = start_ms;
    var saved_record: ?recovery.Record = null;
    const init_plan = recovery.step(&state, .{ .start = .{
        .fast = fast,
        .retry_budget_ms = budget,
        .seed_salt = salt,
    } }, now_ms);
    try checkStatusBounds(init_plan.status);
    saved_record = init_plan.save;

    var cursor: Cursor = .{ .bytes = script };
    var step_index: usize = 0;
    while (step_index < max_steps and cursor.remaining().len > 0) : (step_index += 1) {
        const op = cursor.nextByte();
        now_ms +|= pickDeltaMs(&cursor, op >> 5);
        const ev_tag = op & 0x1f;
        const was_sending = state.phase == .sending;
        const budget_before = state.retry_budget_ms;

        var used_schedule = false;
        const plan = switch (ev_tag % 11) {
            0, 1, 2 => blk: {
                const f_byte = cursor.nextByte();
                const kind = all_kinds[f_byte % all_kinds.len];
                const schedule: ?[]const u32 = if ((f_byte & 0x10) != 0)
                    sample_schedules[(f_byte >> 5) % sample_schedules.len]
                else
                    null;
                used_schedule = schedule != null;
                const cause_text: ?[]const u8 = switch ((f_byte >> 6) & 3) {
                    0 => null,
                    1 => "",
                    2 => "custom transient cause",
                    else => &long_cause_text,
                };
                break :blk recovery.step(&state, .{ .failed = .{
                    .kind = kind,
                    .retry_after_ms = pickRetryAfterMs(&cursor, cursor.nextByte()),
                    .resend_waits_ms = schedule,
                    .updates_refused = (f_byte & 0x08) != 0,
                    .cause_text = cause_text,
                    .network_changed = (f_byte & 0x04) != 0,
                } }, now_ms);
            },
            3 => recovery.step(&state, .tick, now_ms),
            4 => recovery.step(&state, .network_up, now_ms),
            5 => recovery.step(&state, .responding, now_ms),
            6 => recovery.step(&state, .{ .stage_changed = send_stages[cursor.nextByte() % send_stages.len] }, now_ms),
            7 => recovery.step(&state, .user_continue, now_ms),
            8 => recovery.step(&state, .model_picked, now_ms),
            9 => recovery.step(&state, .sign_in_closed, now_ms),
            else => blk: {
                const s_byte = cursor.nextByte();
                if ((s_byte & 3) == 0) {
                    break :blk recovery.step(&state, .closing, now_ms);
                } else if ((s_byte & 3) == 1) {
                    break :blk recovery.step(&state, .user_cancel, now_ms);
                } else if ((s_byte & 3) == 2) {
                    break :blk recovery.step(&state, .succeeded, now_ms);
                } else {
                    var bogus: recovery.Record = @splat(0);
                    cursor.fill(&bogus);
                    const resume_from: ?recovery.Record = switch ((s_byte >> 2) & 3) {
                        0 => null,
                        1 => saved_record,
                        else => bogus,
                    };
                    break :blk recovery.step(&state, .{ .start = .{
                        .resume_from = resume_from,
                        .fast = (s_byte & 0x10) != 0,
                        .crashes = (s_byte >> 5) & 0x07,
                        .continues = (s_byte & 0x80) != 0,
                        .retry_budget_ms = pickBudget(&cursor, cursor.nextByte(), budget orelse default_retry_budget_ms),
                        .seed_salt = salt ^ @as(u64, step_index),
                    } }, now_ms);
                }
            },
        };

        try checkStatusBounds(plan.status);
        if (plan.save) |rec| saved_record = rec;
        if (plan.finish != null) {
            try testing.expect(state.phase == .idle);
            if (plan.finish == .failed and !used_schedule) {
                try testing.expect(was_sending);
                try testing.expect(budget_before != null);
            }
        }
        if (state.phase == .waiting) {
            if (state.retry_budget_ms) |b| {
                if (state.first_failure_ms) |t0| {
                    try testing.expect(state.wait_until_ms -| t0 <= b);
                }
            }
        }
    }
}

fn checkStatusBounds(status: ?recovery.Status) !void {
    const s = status orelse return;
    try testing.expect(s.text.len <= recovery.Text.capacity);
    try testing.expect(s.short.len <= recovery.Text.capacity);
}

fn pickBudget(cursor: *Cursor, tag: u8, parsed_budget: u64) ?u64 {
    return switch (tag & 0x07) {
        0 => 0,
        1 => recovery.min_test_retry_budget_ms,
        2 => 1_000,
        3 => default_retry_budget_ms,
        4 => std.math.maxInt(u64),
        5 => parsed_budget,
        6 => null,
        else => cursor.nextU64(),
    };
}

fn pickStartMs(cursor: *Cursor, tag: u8) u64 {
    return switch (tag & 0x07) {
        0 => 0,
        1 => 1_000,
        2 => 1_000_000,
        3 => std.math.maxInt(u64) - 5_000,
        4 => std.math.maxInt(u64) - 1,
        5 => std.math.maxInt(u64),
        else => cursor.nextU64(),
    };
}

fn pickDeltaMs(cursor: *Cursor, tag: u8) u64 {
    return switch (tag & 0x07) {
        0 => 0,
        1 => 1,
        2 => 100,
        3 => 1_000,
        4 => 5_000,
        5 => 60_000,
        6 => 300_000,
        else => cursor.nextU64(),
    };
}

fn pickRetryAfterMs(cursor: *Cursor, tag: u8) ?u32 {
    return switch (tag & 0x07) {
        0 => null,
        1 => 0,
        2 => 1,
        3 => 100,
        4 => 1_000,
        5 => 30_000,
        6 => std.math.maxInt(u32),
        else => @truncate(cursor.nextU64()),
    };
}

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn remaining(self: *const Cursor) []const u8 {
        return self.bytes[self.pos..];
    }

    fn nextByte(self: *Cursor) u8 {
        if (self.pos >= self.bytes.len) return 0;
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    fn nextU64(self: *Cursor) u64 {
        var out: u64 = 0;
        var shift: u6 = 0;
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            out |= @as(u64, self.nextByte()) << shift;
            if (i < 7) shift += 8;
        }
        return out;
    }

    fn fill(self: *Cursor, out: []u8) void {
        for (out) |*slot| slot.* = self.nextByte();
    }
};
