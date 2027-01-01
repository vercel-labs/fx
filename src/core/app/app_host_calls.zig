//! The host calls the terminal app makes for the person that can wait on a
//! child process: opening the sign-in page or https://fx.sh/feedback in the
//! browser, and `/copy`. Each runs as a `loop_job.Job` off the input loop
//! (`RULES.md` H3), and the tick shows its result once it ends: the sign-in
//! page that did not open stays on screen to copy, and `/feedback` and
//! `/copy` say how they went. The App owns the jobs, and its shutdown leaves
//! and frees them (RULES D7). The clipboard text read for a paste runs in the
//! clipboard read's own task instead (`images/clipboard_read.zig`).

const std = @import("std");
const host = @import("../hosts/host.zig");
const loop_job = @import("../shared/loop_job.zig");

/// The allocator the calls own their copies in: the task frees nothing, but
/// the loop frees what the task wrote, so it must work from any thread.
pub const alloc = std.heap.c_allocator;

/// Opens `url` in the browser through `opener`.
pub const OpenUrl = struct {
    opener: host.UrlOpener,
    /// Owned in `alloc`.
    url: []u8,
    opened: bool = false,

    pub fn init(opener: host.UrlOpener, url: []const u8) !OpenUrl {
        return .{ .opener = opener, .url = try alloc.dupe(u8, url) };
    }

    pub fn run(self: *OpenUrl) void {
        self.opened = self.opener.open(alloc, self.url) catch false;
    }

    pub fn deinit(self: *OpenUrl) void {
        alloc.free(self.url);
        self.* = undefined;
    }
};

/// Puts `text` on the clipboard through `clipboard`.
pub const CopyText = struct {
    clipboard: host.Clipboard,
    /// Owned in `alloc`.
    text: []u8,
    copied: bool = false,

    pub fn init(clipboard: host.Clipboard, text: []const u8) !CopyText {
        return .{ .clipboard = clipboard, .text = try alloc.dupe(u8, text) };
    }

    pub fn run(self: *CopyText) void {
        self.copied = self.clipboard.copy(self.text) catch false;
    }

    pub fn deinit(self: *CopyText) void {
        alloc.free(self.text);
        self.* = undefined;
    }
};

pub const State = struct {
    sign_in_open: loop_job.Job(OpenUrl) = .{},
    feedback_open: loop_job.Job(OpenUrl) = .{},
    copy: loop_job.Job(CopyText) = .{},

    /// Whether a call runs or waits for the tick to show it, so the loop
    /// looks again soon.
    pub fn running(self: *const State) bool {
        return self.sign_in_open.running() or self.feedback_open.running() or self.copy.running();
    }

    /// The process's exit: each call that ends by `deadline_ms` is freed,
    /// and one that has not is left to the exit, which stops its child.
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        self.sign_in_open.leaveForExit(deadline_ms);
        self.feedback_open.leaveForExit(deadline_ms);
        self.copy.leaveForExit(deadline_ms);
    }

    pub fn deinit(self: *State) void {
        self.sign_in_open.deinit();
        self.feedback_open.deinit();
        self.copy.deinit();
    }
};

// --- tests ---

const testing = std.testing;

const CountingOpener = struct {
    opens: std.atomic.Value(u32) = .init(0),
    succeeds: bool,

    fn opener(self: *CountingOpener) host.UrlOpener {
        return .{ .context = self, .open_fn = open };
    }

    fn open(context: ?*anyopaque, _: std.mem.Allocator, url: []const u8) host.UrlOpenError!bool {
        const self: *CountingOpener = @ptrCast(@alignCast(context.?));
        _ = self.opens.fetchAdd(1, .acq_rel);
        std.debug.assert(std.mem.eql(u8, url, "https://fx.sh/feedback"));
        return self.succeeds;
    }
};

test "an open call keeps its own copy of the URL and says whether the browser opened" {
    for ([_]bool{ true, false }) |succeeds| {
        var opener: CountingOpener = .{ .succeeds = succeeds };
        var state: State = .{};
        defer state.deinit();
        var url = "https://fx.sh/feedback".*;
        try state.feedback_open.begin(testing.allocator, try OpenUrl.init(opener.opener(), &url));
        // The call reads its copy, not the caller's buffer.
        @memset(&url, 'x');
        while (!state.feedback_open.task.?.done.load(.acquire)) std.atomic.spinLoopHint();
        try testing.expect(state.running());
        var taken = state.feedback_open.take().?;
        defer taken.deinit();
        try testing.expectEqual(succeeds, taken.opened);
        try testing.expectEqual(@as(u32, 1), opener.opens.load(.acquire));
        try testing.expect(!state.running());
    }
}
