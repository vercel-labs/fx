//! Cmd+C and Cmd+X on the composer's selection, off the input loop
//! (`RULES.md` R2.1). The key starts one copy as a `loop_job.Job` task and
//! returns at once, so the composer keeps drawing and taking keys while
//! `pbcopy` or `xclip` runs; the tick takes the finished copy and applies it
//! (`app_input_runtime` `collectComposerClipboardFacts`). A cut deletes the
//! selection only when the copy worked and the composer still shows the same
//! agent, text, and selection as at the key (`cutLanding`). Otherwise the
//! text stays and the status line says why. One copy runs at a time. The
//! App owns the job, and its shutdown leaves or frees it (R3.9).

const std = @import("std");
const host = @import("../hosts/host.zig");
const loop_job = @import("../shared/loop_job.zig");

/// The allocator the copy owns its text in: the task reads it, and the loop
/// frees it, so it must work from any thread.
const text_alloc = std.heap.c_allocator;

pub const Kind = enum { copy, cut };

/// What the status line says when the copy fails, or when a cut keeps its
/// text.
pub const copy_failed_note = "Failed to copy to clipboard.";
pub const cut_failed_note = "Failed to copy to clipboard, so the selection was not cut.";
pub const changed_note = "The selection changed during the copy, so it was not cut. The clipboard has it.";

pub fn failedNote(kind: Kind) []const u8 {
    return switch (kind) {
        .copy => copy_failed_note,
        .cut => cut_failed_note,
    };
}

pub const Selection = struct {
    start: usize,
    end: usize,
};

/// What the key saw: the agent whose composer the person pressed in, the
/// text's revision (`editor_state.State.text_revision`), and the selection.
pub const Press = struct {
    kind: Kind,
    /// Compared by address only, never read.
    requester: *const anyopaque,
    text_revision: u64,
    selection: Selection,
};

/// What the composer shows when the copy lands.
pub const Now = struct {
    screen_agent: *const anyopaque,
    text_revision: u64,
    selection: ?Selection,
};

pub const CutLanding = enum {
    /// The copy worked and nothing changed: delete the selection.
    delete,
    /// The copy failed: the text stays.
    copy_failed,
    /// The copy worked, but the composer changed since the key: the text
    /// stays, and the clipboard has the copy.
    changed,
};

/// Whether a cut deletes the selection it copied. Deleting after the person
/// typed, moved the selection, or switched agents would remove text the
/// key did not select.
pub fn cutLanding(press: Press, now: Now, copied: bool) CutLanding {
    if (!copied) return .copy_failed;
    if (now.screen_agent != press.requester) return .changed;
    if (now.text_revision != press.text_revision) return .changed;
    const selection = now.selection orelse return .changed;
    if (selection.start != press.selection.start or selection.end != press.selection.end) return .changed;
    return .delete;
}

/// One copy of the selection's text, which the task makes.
pub const Copy = struct {
    clipboard: host.Clipboard,
    /// Owned in `text_alloc`.
    text: []u8,
    /// Only the loop reads it.
    press: Press,
    copied: bool = false,

    pub fn init(clipboard: host.Clipboard, text: []const u8, press: Press) !Copy {
        return .{ .clipboard = clipboard, .text = try text_alloc.dupe(u8, text), .press = press };
    }

    pub fn run(self: *Copy) void {
        self.copied = self.clipboard.copy(self.text) catch false;
    }

    pub fn deinit(self: *Copy) void {
        text_alloc.free(self.text);
        self.* = undefined;
    }
};

pub const State = struct {
    job: loop_job.Job(Copy) = .{},

    /// Whether a copy runs or waits for the tick, so the loop looks again
    /// soon.
    pub fn running(self: *const State) bool {
        return self.job.running();
    }

    /// The process's exit: a copy that ends by `deadline_ms` is freed, and
    /// one that has not is left to the exit, which stops its child.
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        self.job.leaveForExit(deadline_ms);
    }

    /// A copy stops at the host's own 2 second limit, so this wait is
    /// bounded (`native.zig` `clipboard_child_timeout_seconds`).
    pub fn deinit(self: *State) void {
        self.job.deinit();
    }
};

// --- tests ---

const testing = std.testing;

const agent_a: u8 = 'a';
const agent_b: u8 = 'b';

const pressed: Press = .{
    .kind = .cut,
    .requester = &agent_a,
    .text_revision = 7,
    .selection = .{ .start = 2, .end = 9 },
};

const unchanged: Now = .{ .screen_agent = &agent_a, .text_revision = 7, .selection = .{ .start = 2, .end = 9 } };

test "a cut deletes its selection only when the copy worked and the composer is as the key left it" {
    try testing.expectEqual(CutLanding.delete, cutLanding(pressed, unchanged, true));
    try testing.expectEqual(CutLanding.copy_failed, cutLanding(pressed, unchanged, false));

    const Case = struct { now: Now, why: []const u8 };
    const cases = [_]Case{
        .{ .now = .{ .screen_agent = &agent_b, .text_revision = 7, .selection = .{ .start = 2, .end = 9 } }, .why = "another agent shows" },
        .{ .now = .{ .screen_agent = &agent_a, .text_revision = 8, .selection = .{ .start = 2, .end = 9 } }, .why = "the text changed" },
        .{ .now = .{ .screen_agent = &agent_a, .text_revision = 7, .selection = null }, .why = "no selection" },
        .{ .now = .{ .screen_agent = &agent_a, .text_revision = 7, .selection = .{ .start = 2, .end = 8 } }, .why = "the selection moved" },
        .{ .now = .{ .screen_agent = &agent_a, .text_revision = 7, .selection = .{ .start = 0, .end = 9 } }, .why = "the selection grew" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.why});
        try testing.expectEqual(CutLanding.changed, cutLanding(pressed, case.now, true));
        // A failed copy says so first, whatever changed.
        try testing.expectEqual(CutLanding.copy_failed, cutLanding(pressed, case.now, false));
    }
}

/// A clipboard that waits until the test releases it, then answers
/// `succeeds`, and keeps what it was given.
const HeldClipboard = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    succeeds: bool = true,
    copied: [32]u8 = undefined,
    copied_len: usize = 0,

    fn clipboard(self: *HeldClipboard) host.Clipboard {
        return .{ .context = self, .copy_fn = copy };
    }

    fn copy(context: ?*anyopaque, text: []const u8) host.ClipboardError!bool {
        const self: *HeldClipboard = @ptrCast(@alignCast(context.?));
        const io = std.testing.io;
        self.entered.set(io);
        self.release.waitUncancelable(io);
        const len = @min(text.len, self.copied.len);
        @memcpy(self.copied[0..len], text[0..len]);
        self.copied_len = len;
        return self.succeeds;
    }
};

test "a copy runs off the calling thread with its own copy of the text, and one at a time" {
    const io = std.testing.io;
    for ([_]bool{ true, false }) |succeeds| {
        var held: HeldClipboard = .{ .succeeds = succeeds };
        var state: State = .{};
        defer state.deinit();
        var text = "selected".*;
        try state.job.begin(testing.allocator, try Copy.init(held.clipboard(), &text, pressed));
        // The task reads its copy, not the composer's buffer.
        @memset(&text, 'x');
        held.entered.waitUncancelable(io);
        try testing.expect(state.running());
        try testing.expect(state.job.take() == null);
        var second = try Copy.init(held.clipboard(), "second", pressed);
        try testing.expectError(error.JobBusy, state.job.begin(testing.allocator, second));
        second.deinit();

        held.release.set(io);
        while (state.job.poll() == null) std.atomic.spinLoopHint();
        var done = state.job.take().?;
        defer done.deinit();
        try testing.expectEqual(succeeds, done.copied);
        try testing.expectEqualStrings("selected", held.copied[0..held.copied_len]);
        try testing.expectEqual(pressed, done.press);
        try testing.expect(!state.running());
    }
}
