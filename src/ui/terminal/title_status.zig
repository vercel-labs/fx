//! Running-status prefix and spinner animation for the terminal title (OSC 0).
//!
//! Keeps the base title (the session title once cached, or `fx v<ver> | <dir>`
//! before the first prompt) separate from the live activity status so base
//! title changes mid-turn preserve the active status indicator, and status or
//! spinner ticks keep the latest base title.

const std = @import("std");
const text_utils = @import("../../core/shared/text_utils.zig");

/// Quarter-turn braille spinner frames in U+2800..U+28FF so both human eyes in
/// a tab strip and agent-tab watchers can tell at a glance that fx is actively
/// working while keeping host title-bar relayouts at 1 Hz.
const working_frames = [_][]const u8{
    "⠋ ",
    "⠸ ",
    "⠴ ",
    "⠇ ",
};

const blocked_prefix = "? ";
const error_prefix = "✗ ";

/// Advance the title spinner at 1 Hz while working to avoid unnecessary
/// WindowServer/Electron/tmux title relayouts; idle, blocked, and error states
/// never tick.
pub const spinner_interval_ms: i64 = 1_000;

/// Matches `terminal_title_max_content_bytes` in `src/ui/render.zig`; any
/// longer base title would be clipped there anyway.
const max_base_bytes: usize = 128;
const max_prefix_bytes: usize = 4; // 3-byte UTF-8 glyph + ASCII space
const max_formatted_bytes: usize = max_prefix_bytes + max_base_bytes;

pub const Status = enum {
    idle,
    working,
    blocked,
    @"error",
};

/// Owned by the UI thread. Allocates nothing and deduplicates unchanged titles.
pub const Tracker = struct {
    base: [max_base_bytes]u8 = undefined,
    base_len: usize = 0,
    status: Status = .idle,
    frame_index: usize = 0,
    last_frame_ms: i64 = 0,
    formatted: [max_formatted_bytes]u8 = undefined,
    formatted_len: usize = 0,
    has_written: bool = false,

    /// Updates the base title label and returns the formatted title to write
    /// when it differs from the last written title. The returned slice borrows
    /// `self` until the next mutating call.
    pub fn setBase(self: *Tracker, label: []const u8) ?[]const u8 {
        const clipped_len = if (label.len <= max_base_bytes)
            label.len
        else
            text_utils.utf8BackwardBoundary(label, max_base_bytes);
        @memcpy(self.base[0..clipped_len], label[0..clipped_len]);
        self.base_len = clipped_len;
        return self.formatIfChanged();
    }

    /// Updates the live activity status and advances the working spinner on
    /// `spinner_interval_ms`. Returns the formatted title to write when it
    /// changes, or null when nothing needs to be written.
    pub fn updateStatus(self: *Tracker, next: Status, now_ms: i64) ?[]const u8 {
        if (next != self.status) {
            self.status = next;
            if (next == .working) {
                self.frame_index = 0;
                self.last_frame_ms = now_ms;
            }
            if (self.base_len == 0) return null;
            return self.formatIfChanged();
        }
        if (next == .working and self.base_len > 0 and now_ms - self.last_frame_ms >= spinner_interval_ms) {
            self.frame_index = (self.frame_index + 1) % working_frames.len;
            self.last_frame_ms = now_ms;
            return self.formatIfChanged();
        }
        return null;
    }

    /// Forces the next title update to write even if it matches the last one,
    /// for example after returning from job-control suspend.
    pub fn invalidate(self: *Tracker) void {
        self.has_written = false;
        self.formatted_len = 0;
    }

    fn prefix(self: *const Tracker) []const u8 {
        return switch (self.status) {
            .idle => "",
            .working => working_frames[self.frame_index],
            .blocked => blocked_prefix,
            .@"error" => error_prefix,
        };
    }

    fn formatIfChanged(self: *Tracker) ?[]const u8 {
        var next_buf: [max_formatted_bytes]u8 = undefined;
        const pfx = self.prefix();
        @memcpy(next_buf[0..pfx.len], pfx);
        @memcpy(next_buf[pfx.len .. pfx.len + self.base_len], self.base[0..self.base_len]);
        const next_len = pfx.len + self.base_len;
        if (self.has_written and std.mem.eql(u8, self.formatted[0..self.formatted_len], next_buf[0..next_len])) {
            return null;
        }
        @memcpy(self.formatted[0..next_len], next_buf[0..next_len]);
        self.formatted_len = next_len;
        self.has_written = true;
        return self.formatted[0..self.formatted_len];
    }
};

test "Tracker prefixes base title with status and advances working spinner on cadence" {
    var tracker: Tracker = .{};

    // Status updates before any base title is known emit nothing.
    try std.testing.expect(tracker.updateStatus(.working, 1_000) == null);

    // Base title arriving while working keeps the active spinner prefix.
    try std.testing.expectEqualStrings("⠋ fix login bug", tracker.setBase("fix login bug").?);
    try std.testing.expect(tracker.setBase("fix login bug") == null);

    // Spinner stays steady until `spinner_interval_ms` elapses.
    try std.testing.expect(tracker.updateStatus(.working, 1_000 + spinner_interval_ms - 1) == null);
    try std.testing.expectEqualStrings("⠸ fix login bug", tracker.updateStatus(.working, 1_000 + spinner_interval_ms).?);
    try std.testing.expectEqualStrings("⠴ fix login bug", tracker.updateStatus(.working, 1_000 + 2 * spinner_interval_ms).?);

    // Updating the base title mid-turn preserves the current spinner frame.
    try std.testing.expectEqualStrings("⠴ refactor auth", tracker.setBase("refactor auth").?);

    // Blocked stops spinning and marks attention.
    try std.testing.expectEqualStrings("? refactor auth", tracker.updateStatus(.blocked, 3_000).?);
    try std.testing.expect(tracker.updateStatus(.blocked, 10_000) == null);

    // Error marks failure and stays static while idle.
    try std.testing.expectEqualStrings("✗ refactor auth", tracker.updateStatus(.@"error", 11_000).?);
    try std.testing.expect(tracker.updateStatus(.@"error", 20_000) == null);

    // Idle returns to the clean base title.
    try std.testing.expectEqualStrings("refactor auth", tracker.updateStatus(.idle, 21_000).?);
    try std.testing.expect(tracker.updateStatus(.idle, 30_000) == null);

    // Invalidate forces the next base sync to emit again.
    tracker.invalidate();
    try std.testing.expectEqualStrings("refactor auth", tracker.setBase("refactor auth").?);
}

test "Tracker wraps cleanly around all braille spinner frames and clips long UTF-8 bases safely" {
    var tracker: Tracker = .{};
    _ = tracker.setBase("task");
    try std.testing.expectEqualStrings("⠋ task", tracker.updateStatus(.working, 0).?);
    var t: i64 = spinner_interval_ms;
    for (working_frames[1..]) |frame| {
        var expected_buf: [16]u8 = undefined;
        const expected = try std.mem.print(&expected_buf, "{s}task", .{frame});
        try std.testing.expectEqualStrings(expected, tracker.updateStatus(.working, t).?);
        t += spinner_interval_ms;
    }
    try std.testing.expectEqualStrings("⠋ task", tracker.updateStatus(.working, t).?);

    const long_utf8 = text_utils.repeat("é", 80); // 160 bytes
    const clipped = tracker.setBase(long_utf8).?;
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try std.testing.expect(std.mem.startsWith(u8, clipped, "⠋ "));
    try std.testing.expect(clipped.len <= max_formatted_bytes);
}
