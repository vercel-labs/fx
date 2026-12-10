const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const Owner = enum {
    composer,
    question_freeform,
    approval_amendment,
};

pub const Scalar = struct {
    owner: Owner,
    bytes: [4]u8,
    len: usize,

    pub fn slice(self: *const Scalar) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const DropReason = enum {
    invalid_utf8,
    owner_changed,
    /// A typed C1 control, which a field would draw for the terminal to act
    /// on, as a pasted one is removed (`text_utils.removeC1ControlsInPlace`).
    c1_control,
};

pub const Drop = struct {
    reason: DropReason,
    owner: Owner,
    bytes: usize,
};

pub const Step = struct {
    scalar: ?Scalar = null,
    dropped: ?Drop = null,
};

pub const State = struct {
    owner: ?Owner = null,
    bytes: [4]u8 = .{ 0, 0, 0, 0 },
    len: usize = 0,
    expected_len: usize = 0,
};

pub const Transition = struct {
    next: State,
    step: Step,
};

pub const Pending = struct {
    owner: Owner,
    bytes: usize,
};

pub const ResetTransition = struct {
    next: State = .{},
    dropped: ?Pending = null,
};

pub fn hasPending(state: State) bool {
    return state.len > 0;
}

pub fn reset(state: State) ResetTransition {
    return .{
        .dropped = if (state.owner) |owner| .{
            .owner = owner,
            .bytes = state.len,
        } else null,
    };
}

pub fn advance(state: State, owner: Owner, byte: u8) Transition {
    if (state.owner != null and state.owner.? != owner) {
        const restarted = advance(.{}, owner, byte);
        var step = restarted.step;
        const restarted_drop_bytes = if (step.dropped) |drop| drop.bytes else 0;
        step.dropped = .{
            .reason = .owner_changed,
            .owner = state.owner.?,
            .bytes = state.len + restarted_drop_bytes,
        };
        return .{ .next = restarted.next, .step = step };
    }

    if (state.len == 0) {
        const expected_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            return .{
                .next = .{},
                .step = .{ .dropped = .{
                    .reason = .invalid_utf8,
                    .owner = owner,
                    .bytes = 1,
                } },
            };
        };
        var bytes: [4]u8 = .{ 0, 0, 0, 0 };
        bytes[0] = byte;
        if (expected_len == 1) {
            return .{
                .next = .{},
                .step = .{ .scalar = .{ .owner = owner, .bytes = bytes, .len = 1 } },
            };
        }
        return .{
            .next = .{
                .owner = owner,
                .bytes = bytes,
                .len = 1,
                .expected_len = expected_len,
            },
            .step = .{},
        };
    }

    if (byte & 0xC0 != 0x80) {
        const restarted = advance(.{}, owner, byte);
        var step = restarted.step;
        const restarted_drop_bytes = if (step.dropped) |drop| drop.bytes else 0;
        step.dropped = .{
            .reason = .invalid_utf8,
            .owner = owner,
            .bytes = state.len + restarted_drop_bytes,
        };
        return .{ .next = restarted.next, .step = step };
    }

    var next = state;
    next.bytes[next.len] = byte;
    next.len += 1;
    if (next.len < next.expected_len) return .{ .next = next, .step = .{} };

    const codepoint = display_width.decodeUtf8Sequence(next.bytes[0..next.len]) catch {
        return .{
            .next = .{},
            .step = .{ .dropped = .{
                .reason = .invalid_utf8,
                .owner = owner,
                .bytes = next.len,
            } },
        };
    };
    if (text_utils.isC1Control(codepoint)) {
        return .{
            .next = .{},
            .step = .{ .dropped = .{
                .reason = .c1_control,
                .owner = owner,
                .bytes = next.len,
            } },
        };
    }
    return .{
        .next = .{},
        .step = .{ .scalar = .{ .owner = owner, .bytes = next.bytes, .len = next.len } },
    };
}

test "text scalar admission completes utf8 atomically" {
    var state = State{};
    var transition = advance(state, .composer, 0xE2);
    try std.testing.expect(transition.step.scalar == null);
    try std.testing.expect(transition.step.dropped == null);
    state = transition.next;

    transition = advance(state, .composer, 0x82);
    try std.testing.expect(transition.step.scalar == null);
    state = transition.next;

    transition = advance(state, .composer, 0xAC);
    try std.testing.expectEqualStrings("€", transition.step.scalar.?.slice());
    try std.testing.expectEqual(Owner.composer, transition.step.scalar.?.owner);
    try std.testing.expect(!hasPending(transition.next));
}

test "text scalar admission rejects invalid utf8 without retaining bytes" {
    var transition = advance(.{}, .composer, 0xE2);
    transition = advance(transition.next, .composer, 0x28);
    try std.testing.expectEqualStrings("(", transition.step.scalar.?.slice());
    try std.testing.expectEqual(DropReason.invalid_utf8, transition.step.dropped.?.reason);
    try std.testing.expectEqual(@as(usize, 1), transition.step.dropped.?.bytes);
    try std.testing.expect(!hasPending(transition.next));
}

/// Feeds the bytes of one character and returns the step of its last byte.
/// The bytes before the last one only wait for the rest.
fn admitWhole(owner: Owner, bytes: []const u8) !Step {
    var state = State{};
    for (bytes[0 .. bytes.len - 1]) |byte| {
        const transition = advance(state, owner, byte);
        try std.testing.expect(transition.step.scalar == null and transition.step.dropped == null);
        state = transition.next;
    }
    const last = advance(state, owner, bytes[bytes.len - 1]);
    try std.testing.expect(!hasPending(last.next));
    return last.step;
}

test "text scalar admission drops a typed C1 control and keeps every other character" {
    for ([_]Owner{ .composer, .question_freeform, .approval_amendment }) |owner| {
        var codepoint: u21 = 0x80;
        while (codepoint <= 0xff) : (codepoint += 1) {
            var buf: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(codepoint, &buf);
            const step = try admitWhole(owner, buf[0..len]);
            if (codepoint <= 0x9f) {
                try std.testing.expect(step.scalar == null);
                try std.testing.expectEqual(DropReason.c1_control, step.dropped.?.reason);
                try std.testing.expectEqual(owner, step.dropped.?.owner);
                try std.testing.expectEqual(@as(usize, 2), step.dropped.?.bytes);
            } else {
                try std.testing.expect(step.dropped == null);
                try std.testing.expectEqualSlices(u8, buf[0..len], step.scalar.?.slice());
            }
        }
        // A joiner, a CJK character, a combining mark, U+07FF, and a
        // character whose continuation bytes are in 0x80 to 0x9F all stay.
        for ([_][]const u8{ "\u{200D}", "\u{6F22}", "\u{0301}", "\u{07FF}", "\u{10080}", "\u{1F469}" }) |bytes| {
            const step = try admitWhole(owner, bytes);
            try std.testing.expect(step.dropped == null);
            try std.testing.expectEqualStrings(bytes, step.scalar.?.slice());
        }
    }
}

test "text scalar admission drops an incomplete scalar when its owner changes" {
    var transition = advance(.{}, .composer, 0xE2);
    transition = advance(transition.next, .question_freeform, 0xC3);
    try std.testing.expectEqual(DropReason.owner_changed, transition.step.dropped.?.reason);
    try std.testing.expectEqual(Owner.composer, transition.step.dropped.?.owner);
    try std.testing.expectEqual(@as(usize, 1), transition.step.dropped.?.bytes);
    try std.testing.expectEqual(Owner.question_freeform, transition.next.owner.?);
    try std.testing.expectEqual(@as(usize, 1), transition.next.len);
}

test "text scalar reset reports pending ownership without mutating input" {
    const pending = advance(.{}, .approval_amendment, 0xE2).next;
    const transition = reset(pending);
    try std.testing.expectEqual(Owner.approval_amendment, transition.dropped.?.owner);
    try std.testing.expectEqual(@as(usize, 1), transition.dropped.?.bytes);
    try std.testing.expect(!hasPending(transition.next));
}
