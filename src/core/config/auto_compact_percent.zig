//! The `auto_compact_percent` setting: how full the conversation gets before
//! fx-compactor runs on its own.

const std = @import("std");

/// Automatic compaction starts once the conversation fills this share of the
/// model's usable input window that the instructions and tools leave
/// (`window.Size.due`).
pub const default_percent: u8 = 80;
pub const min_percent: u8 = 10;
pub const max_percent: u8 = 80;

/// What `FX_AUTO_COMPACT_PERCENT` accepts, from the bounds above.
pub const rule = std.fmt.comptimePrint("a whole number from {d} to {d}", .{ min_percent, max_percent });

pub fn isValidPercent(value: u64) bool {
    return value >= min_percent and value <= max_percent;
}

/// A process override of the setting.
pub const Override = union(enum) {
    /// Absent or blank.
    unset,
    value: u8,
    /// Text that `rule` refuses, which startup refuses.
    invalid,
};

/// The override `text` names, where `text` is the variable's trimmed text,
/// or null when it is unset or blank.
pub fn parseOverride(text: ?[]const u8) Override {
    const trimmed = std.mem.trim(u8, text orelse return .unset, " \t\r\n");
    if (trimmed.len == 0) return .unset;
    const value = std.fmt.parseUnsigned(u8, trimmed, 10) catch return .invalid;
    return if (isValidPercent(value)) .{ .value = value } else .invalid;
}

test "auto compaction percent accepts only the supported range" {
    try std.testing.expect(!isValidPercent(9));
    try std.testing.expect(isValidPercent(10));
    try std.testing.expect(isValidPercent(80));
    try std.testing.expect(!isValidPercent(81));
    try std.testing.expectEqualStrings("a whole number from 10 to 80", rule);
}

test "an auto compaction override is unset when blank, and invalid outside the rule" {
    try std.testing.expectEqual(Override{ .value = 50 }, parseOverride(" 50\n"));
    try std.testing.expectEqual(Override{ .value = 10 }, parseOverride("10"));
    try std.testing.expectEqual(Override{ .value = 80 }, parseOverride("80"));
    for ([_]?[]const u8{ null, "", " \t\n" }) |text| try std.testing.expectEqual(Override.unset, parseOverride(text));
    for ([_][]const u8{ "5", "9", "81", "90", "half", "-20", "50%", "5 0", "256" }) |text| {
        try std.testing.expectEqual(Override.invalid, parseOverride(text));
    }
}
