const std = @import("std");

pub const default_max_agent_steps: usize = 0;

pub fn resolveMaxAgentSteps(configured: ?usize, default_value: usize) usize {
    return configured orelse default_value;
}

/// What `FX_MAX_AGENT_STEPS` accepts.
pub const rule = "a whole number, or 0 for no limit";

/// A process override of the step limit.
pub const Override = union(enum) {
    /// Absent or blank.
    unset,
    value: usize,
    /// Text that `rule` refuses, which startup refuses.
    invalid,
};

/// The override `text` names, where `text` is the variable's trimmed text,
/// or null when it is unset or blank.
pub fn parseOverride(text: ?[]const u8) Override {
    const trimmed = std.mem.trim(u8, text orelse return .unset, " \t\r\n");
    if (trimmed.len == 0) return .unset;
    const value = std.fmt.parseUnsigned(usize, trimmed, 10) catch return .invalid;
    return .{ .value = value };
}

pub fn allowsStep(limit: usize, completed_steps: usize) bool {
    return limit == 0 or completed_steps < limit;
}

test "resolve max agent steps preserves explicit unbounded zero" {
    try std.testing.expectEqual(@as(usize, 25), resolveMaxAgentSteps(null, 25));
    try std.testing.expectEqual(@as(usize, 0), resolveMaxAgentSteps(0, 25));
    try std.testing.expectEqual(@as(usize, 50), resolveMaxAgentSteps(50, 25));
}

test "a step limit override accepts zero, is unset when blank, and is invalid when not a whole number" {
    try std.testing.expectEqual(Override{ .value = 0 }, parseOverride("0"));
    try std.testing.expectEqual(Override{ .value = 24 }, parseOverride(" 24\n"));
    for ([_]?[]const u8{ null, "", "  \t\n" }) |text| try std.testing.expectEqual(Override.unset, parseOverride(text));
    for ([_][]const u8{ "abc", "many", "-1", "2.5", "1e3", "99999999999999999999999" }) |text| {
        try std.testing.expectEqual(Override.invalid, parseOverride(text));
    }
}

test "agent step policy treats zero as unbounded and positives as exact caps" {
    try std.testing.expect(allowsStep(0, 0));
    try std.testing.expect(allowsStep(0, 25));
    try std.testing.expect(allowsStep(2, 0));
    try std.testing.expect(allowsStep(2, 1));
    try std.testing.expect(!allowsStep(2, 2));
}
