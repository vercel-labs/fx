const std = @import("std");

pub const ctrl_c_exit_window_ms: i64 = 3000;
pub const escape_clear_window_ms: i64 = 500;
pub const escape_interrupt_window_ms: i64 = 1000;

pub const State = struct {
    ctrl_c_exit_armed_ms: ?i64 = null,
    escape_clear_armed_ms: ?i64 = null,
    escape_interrupt_armed_ms: ?i64 = null,

    pub fn ctrlCExitArmed(self: State) bool {
        return self.ctrl_c_exit_armed_ms != null;
    }

    pub fn escapeClearArmed(self: State) bool {
        return self.escape_clear_armed_ms != null;
    }

    pub fn escapeInterruptArmed(self: State) bool {
        return self.escape_interrupt_armed_ms != null;
    }

    pub fn escapeInterruptArmedAt(self: State) ?i64 {
        return self.escape_interrupt_armed_ms;
    }
};

const PressResult = enum {
    armed,
    activated,
};

const PressTransition = struct {
    next: State,
    result: PressResult,
};

const ClearTransition = struct {
    next: State,
    cleared: bool,
};

const ResetTransition = struct {
    next: State,
    cleared_ctrl_c_exit: bool,
    cleared_escape_clear: bool,
    cleared_escape_interrupt: bool,

    pub fn clearedAny(self: ResetTransition) bool {
        return self.cleared_ctrl_c_exit or
            self.cleared_escape_clear or
            self.cleared_escape_interrupt;
    }
};

pub fn pressCtrlCExit(current: State, now_ms: i64) PressTransition {
    if (current.ctrl_c_exit_armed_ms) |armed_ms| {
        if (now_ms - armed_ms < ctrl_c_exit_window_ms) {
            return .{ .next = current, .result = .activated };
        }
    }

    var next = current;
    next.ctrl_c_exit_armed_ms = now_ms;
    return .{ .next = next, .result = .armed };
}

pub fn pressEscapeClear(current: State, now_ms: i64) PressTransition {
    if (current.escape_clear_armed_ms) |armed_ms| {
        if (now_ms - armed_ms <= escape_clear_window_ms) {
            var next = current;
            next.escape_clear_armed_ms = null;
            return .{ .next = next, .result = .activated };
        }
    }

    var next = current;
    next.escape_clear_armed_ms = now_ms;
    return .{ .next = next, .result = .armed };
}

pub fn pressEscapeInterrupt(current: State, now_ms: i64) PressTransition {
    if (current.escape_interrupt_armed_ms) |armed_ms| {
        if (now_ms - armed_ms <= escape_interrupt_window_ms) {
            var next = current;
            next.escape_interrupt_armed_ms = null;
            return .{ .next = next, .result = .activated };
        }
    }

    var next = current;
    next.escape_interrupt_armed_ms = now_ms;
    return .{ .next = next, .result = .armed };
}

pub fn disarmCtrlCExit(current: State) ClearTransition {
    var next = current;
    next.ctrl_c_exit_armed_ms = null;
    return .{ .next = next, .cleared = current.ctrl_c_exit_armed_ms != null };
}

pub fn disarmEscapeClear(current: State) ClearTransition {
    var next = current;
    next.escape_clear_armed_ms = null;
    return .{ .next = next, .cleared = current.escape_clear_armed_ms != null };
}

pub fn disarmEscapeInterrupt(current: State) ClearTransition {
    var next = current;
    next.escape_interrupt_armed_ms = null;
    return .{ .next = next, .cleared = current.escape_interrupt_armed_ms != null };
}

pub fn expireCtrlCExit(current: State, now_ms: i64) ClearTransition {
    const armed_ms = current.ctrl_c_exit_armed_ms orelse return .{
        .next = current,
        .cleared = false,
    };
    if (now_ms - armed_ms < ctrl_c_exit_window_ms) {
        return .{ .next = current, .cleared = false };
    }
    return disarmCtrlCExit(current);
}

pub fn expireEscapeClear(current: State, now_ms: i64) ClearTransition {
    const armed_ms = current.escape_clear_armed_ms orelse return .{
        .next = current,
        .cleared = false,
    };
    if (now_ms - armed_ms <= escape_clear_window_ms) {
        return .{ .next = current, .cleared = false };
    }
    return disarmEscapeClear(current);
}

pub fn expireEscapeInterrupt(current: State, now_ms: i64) ClearTransition {
    const armed_ms = current.escape_interrupt_armed_ms orelse return .{
        .next = current,
        .cleared = false,
    };
    if (now_ms - armed_ms <= escape_interrupt_window_ms) {
        return .{ .next = current, .cleared = false };
    }
    return disarmEscapeInterrupt(current);
}

pub fn reset(current: State) ResetTransition {
    return .{
        .next = .{},
        .cleared_ctrl_c_exit = current.ctrl_c_exit_armed_ms != null,
        .cleared_escape_clear = current.escape_clear_armed_ms != null,
        .cleared_escape_interrupt = current.escape_interrupt_armed_ms != null,
    };
}

fn isEnter(byte: u8) bool {
    return byte == '\r' or byte == '\n';
}

/// Drops the Enter that follows a card's answer so it cannot submit the draft
/// the card hid. When a picker the card opened holds keys, Enter is dropped
/// through `picker_window_ms` (extending on held-key repeats); any other key
/// disarms the guard.
pub const EnterGuard = struct {
    armed: bool = false,
    armed_ms: i64 = 0,

    pub const picker_window_ms = escape_clear_window_ms;

    pub fn arm(self: *EnterGuard, now_ms: i64) void {
        self.armed = true;
        self.armed_ms = now_ms;
    }

    pub fn disarm(self: *EnterGuard) void {
        self.armed = false;
    }

    pub fn dropEnter(self: *EnterGuard, byte: u8) bool {
        const drop = self.armed and isEnter(byte);
        self.armed = false;
        return drop;
    }

    pub fn dropEnterInWindow(self: *EnterGuard, byte: u8, now_ms: i64) bool {
        if (!self.armed) return false;
        if (!isEnter(byte) or now_ms - self.armed_ms > picker_window_ms) {
            self.armed = false;
            return false;
        }
        if (now_ms > self.armed_ms) self.armed_ms = now_ms;
        return true;
    }
};

test "EnterGuard drops one Enter after an answer and repeats inside picker window" {
    var guard: EnterGuard = .{};
    try std.testing.expect(!guard.dropEnter('\r'));
    guard.arm(100);
    try std.testing.expect(guard.dropEnter('\r'));
    try std.testing.expect(!guard.dropEnter('\r'));
    guard.arm(200);
    try std.testing.expect(!guard.dropEnter('a'));
    try std.testing.expect(!guard.dropEnter('\r'));
    guard.arm(300);
    try std.testing.expect(guard.dropEnter('\n'));

    const window = EnterGuard.picker_window_ms;
    guard.arm(100);
    try std.testing.expect(guard.dropEnterInWindow('\r', 120));
    try std.testing.expect(guard.dropEnterInWindow('\r', 120 + window));
    try std.testing.expect(guard.dropEnterInWindow('\n', 120 + window + 30));
    try std.testing.expect(!guard.dropEnterInWindow('\r', 120 + window + 30 + window + 1));
    try std.testing.expect(!guard.armed);
    guard.arm(1_000);
    try std.testing.expect(!guard.dropEnterInWindow('a', 1_010));
    try std.testing.expect(!guard.dropEnterInWindow('\r', 1_020));
}

test "Ctrl-C exit activates only strictly inside its window" {
    const armed = pressCtrlCExit(.{}, 100);
    try std.testing.expectEqual(PressResult.armed, armed.result);
    try std.testing.expectEqual(@as(?i64, 100), armed.next.ctrl_c_exit_armed_ms);

    const activated = pressCtrlCExit(armed.next, 100 + ctrl_c_exit_window_ms - 1);
    try std.testing.expectEqual(PressResult.activated, activated.result);
    try std.testing.expectEqual(armed.next, activated.next);

    const rearmed = pressCtrlCExit(armed.next, 100 + ctrl_c_exit_window_ms);
    try std.testing.expectEqual(PressResult.armed, rearmed.result);
    try std.testing.expectEqual(
        @as(?i64, 100 + ctrl_c_exit_window_ms),
        rearmed.next.ctrl_c_exit_armed_ms,
    );
}

test "Escape clear activates through its inclusive window" {
    const armed = pressEscapeClear(.{}, 200);
    try std.testing.expectEqual(PressResult.armed, armed.result);
    try std.testing.expectEqual(@as(?i64, 200), armed.next.escape_clear_armed_ms);

    const activated = pressEscapeClear(armed.next, 200 + escape_clear_window_ms);
    try std.testing.expectEqual(PressResult.activated, activated.result);
    try std.testing.expect(!activated.next.escapeClearArmed());

    const rearmed = pressEscapeClear(armed.next, 201 + escape_clear_window_ms);
    try std.testing.expectEqual(PressResult.armed, rearmed.result);
    try std.testing.expectEqual(
        @as(?i64, 201 + escape_clear_window_ms),
        rearmed.next.escape_clear_armed_ms,
    );
}

test "Escape interrupt activates through its inclusive window" {
    const armed = pressEscapeInterrupt(.{}, 200);
    try std.testing.expectEqual(PressResult.armed, armed.result);
    try std.testing.expectEqual(@as(?i64, 200), armed.next.escapeInterruptArmedAt());

    const activated = pressEscapeInterrupt(armed.next, 200 + escape_interrupt_window_ms);
    try std.testing.expectEqual(PressResult.activated, activated.result);
    try std.testing.expect(!activated.next.escapeInterruptArmed());

    const rearmed = pressEscapeInterrupt(armed.next, 201 + escape_interrupt_window_ms);
    try std.testing.expectEqual(PressResult.armed, rearmed.result);
    try std.testing.expectEqual(
        @as(?i64, 201 + escape_interrupt_window_ms),
        rearmed.next.escapeInterruptArmedAt(),
    );
}

test "gesture expiry preserves boundary behavior" {
    const ctrl_c = pressCtrlCExit(.{}, 300).next;
    try std.testing.expect(!expireCtrlCExit(
        ctrl_c,
        300 + ctrl_c_exit_window_ms - 1,
    ).cleared);
    try std.testing.expect(expireCtrlCExit(
        ctrl_c,
        300 + ctrl_c_exit_window_ms,
    ).cleared);

    const escape = pressEscapeClear(.{}, 400).next;
    try std.testing.expect(!expireEscapeClear(
        escape,
        400 + escape_clear_window_ms,
    ).cleared);
    try std.testing.expect(expireEscapeClear(
        escape,
        401 + escape_clear_window_ms,
    ).cleared);

    const interrupt = pressEscapeInterrupt(.{}, 500).next;
    try std.testing.expect(!expireEscapeInterrupt(
        interrupt,
        500 + escape_interrupt_window_ms,
    ).cleared);
    try std.testing.expect(expireEscapeInterrupt(
        interrupt,
        501 + escape_interrupt_window_ms,
    ).cleared);
}

test "gesture disarm and reset report exactly what they clear" {
    const ctrl_c = pressCtrlCExit(.{}, 10).next;
    const both = pressEscapeClear(ctrl_c, 20).next;
    const all_three = pressEscapeInterrupt(both, 30).next;

    const escape_cleared = disarmEscapeClear(all_three);
    try std.testing.expect(escape_cleared.cleared);
    try std.testing.expect(escape_cleared.next.ctrlCExitArmed());
    try std.testing.expect(!escape_cleared.next.escapeClearArmed());
    try std.testing.expect(escape_cleared.next.escapeInterruptArmed());

    const interrupt_cleared = disarmEscapeInterrupt(all_three);
    try std.testing.expect(interrupt_cleared.cleared);
    try std.testing.expect(interrupt_cleared.next.ctrlCExitArmed());
    try std.testing.expect(interrupt_cleared.next.escapeClearArmed());
    try std.testing.expect(!interrupt_cleared.next.escapeInterruptArmed());

    const reset_transition = reset(all_three);
    try std.testing.expect(reset_transition.clearedAny());
    try std.testing.expect(reset_transition.cleared_ctrl_c_exit);
    try std.testing.expect(reset_transition.cleared_escape_clear);
    try std.testing.expect(reset_transition.cleared_escape_interrupt);
    try std.testing.expectEqual(State{}, reset_transition.next);

    try std.testing.expect(!reset(.{}).clearedAny());
}

const typing_gate_enter_guard_buffer_bytes = 512;

fn fuzzTypingGateEnterGuard(_: void, smith: *std.testing.Smith) !void {
    var buf: [typing_gate_enter_guard_buffer_bytes]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var guard: EnterGuard = .{};
    var state: State = .{};
    var now_ms: i64 = 10_000;
    var drops_since_arm: usize = 0;
    var pos: usize = 0;
    while (pos < input.len) {
        const op = input[pos];
        pos += 1;
        const delta: i64 = if (pos < input.len) blk: {
            const b = input[pos];
            pos += 1;
            break :blk @as(i64, @as(i8, @bitCast(b))) * 8;
        } else 0;
        now_ms = @max(@as(i64, 0), @min(@as(i64, 1_000_000_000), now_ms + delta));
        switch (op & 0x0f) {
            0 => {
                guard.arm(now_ms);
                drops_since_arm = 0;
                try std.testing.expect(guard.armed);
            },
            1 => {
                guard.disarm();
                try std.testing.expect(!guard.armed);
            },
            2, 3, 4 => {
                const byte: u8 = if (pos < input.len) blk: {
                    const b = input[pos];
                    pos += 1;
                    break :blk b;
                } else '\r';
                const was_armed = guard.armed;
                const dropped = guard.dropEnter(byte);
                try std.testing.expect(!guard.armed);
                if (dropped) {
                    try std.testing.expect(was_armed and (byte == '\r' or byte == '\n'));
                    drops_since_arm += 1;
                    try std.testing.expectEqual(@as(usize, 1), drops_since_arm);
                } else if (was_armed) {
                    try std.testing.expect(byte != '\r' and byte != '\n');
                }
            },
            5, 6, 7 => {
                const byte: u8 = if (pos < input.len) blk: {
                    const b = input[pos];
                    pos += 1;
                    break :blk b;
                } else '\n';
                const was_armed = guard.armed;
                const prev_ms = guard.armed_ms;
                const dropped = guard.dropEnterInWindow(byte, now_ms);
                if (dropped) {
                    try std.testing.expect(was_armed and guard.armed);
                    try std.testing.expect(byte == '\r' or byte == '\n');
                    try std.testing.expect(now_ms - prev_ms <= EnterGuard.picker_window_ms);
                    try std.testing.expect(guard.armed_ms >= prev_ms);
                } else {
                    try std.testing.expect(!guard.armed);
                }
            },
            8 => state = pressCtrlCExit(state, now_ms).next,
            9 => state = pressEscapeClear(state, now_ms).next,
            10 => state = pressEscapeInterrupt(state, now_ms).next,
            11 => state = expireCtrlCExit(state, now_ms).next,
            12 => state = expireEscapeClear(state, now_ms).next,
            13 => state = expireEscapeInterrupt(state, now_ms).next,
            14 => {
                state = disarmEscapeClear(state).next;
                try std.testing.expect(!state.escapeClearArmed());
            },
            15 => {
                state = reset(state).next;
                try std.testing.expectEqual(State{}, state);
            },
            else => unreachable,
        }
    }
}

test "typing_gate_enter_guard saved seeds fit buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").typing_gate_enter_guard, typing_gate_enter_guard_buffer_bytes);
}

test "typing_gate_enter_guard enforces single-Enter drop and gesture state invariants on fuzzed events" {
    try std.testing.fuzz({}, fuzzTypingGateEnterGuard, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00\x00\x02\x00\r\x02\x00\r",
            "\x00\x00\x05\x05\n\x05\x7f\r",
            "\x00\x00\x03\x01a\x02\x01\r\x09\x00\x0f\x00",
        }) ++ @import("fuzz_corpus").typing_gate_enter_guard.*),
    });
}
