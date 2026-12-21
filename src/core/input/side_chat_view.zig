//! Draw-only side chat data. The side question runtime owns every slice.
const std = @import("std");

pub const usage = "Usage: /btw <your question>";

pub const Exchange = struct {
    id: u64 = 0,
    parent: ?u64 = null,
    followups: u16 = 0,
    question: []const u8,
    answer: ?[]const u8 = null,
    failed: bool = false,

    pub fn deinit(self: Exchange, allocator: std.mem.Allocator) void {
        allocator.free(self.question);
        if (self.answer) |answer| allocator.free(answer);
    }
};

pub const Pane = struct {
    history: []const Exchange,
    selected: ?usize,
    editing: bool,
    scroll_back: usize,
    notice: []const u8,
    double_space_to_close: bool = false,

    pub fn current(self: Pane) ?Exchange {
        const index = self.selected orelse return null;
        return self.history[index];
    }
};
