//! Cmd+C and Cmd+X on the composer's selection, off the input loop
//! (`RULES.md` R2.1). The key starts one copy as a `loop_job.Job` task and
//! returns at once, so the composer keeps drawing and taking keys while
//! `pbcopy` or `xclip` runs; the tick takes the finished copy and applies it
//! (`app_input_runtime` `collectComposerClipboardFacts`). A cut closes the
//! menus a composer edit closes at the key, as the edit itself did before
//! the copy left the loop. It deletes the selection only when the copy
//! worked, the composer still shows the same agent, text, and selection as
//! at the key, and nothing opened over the composer or took it since
//! (`cutLanding`), so the landing closes and cancels nothing the person did
//! not see at the key. Otherwise the text stays and the status line says
//! why. One copy runs at a time. The App owns the job, and its shutdown
//! leaves or frees it (R3.9).

const std = @import("std");
const host = @import("../hosts/host.zig");
const loop_job = @import("../shared/loop_job.zig");
const composer_menu = @import("composer_menu.zig");

pub const Kind = enum { copy, cut };

/// What the status line says when the copy fails, or when a cut keeps its
/// text. `/copy` says `copy_failed_note` too.
pub const copy_failed_note = "Failed to copy to clipboard.";
pub const cut_failed_note = "Failed to copy to clipboard, so the selection was not cut.";
pub const changed_note = "The composer changed during the copy, so the selection was not cut. The clipboard has it.";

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

/// What shows over the composer or takes it from the person: the surfaces
/// open in the footer's menu block (`composer_menu.Surface`: `/fork`'s
/// question, the sign-in picker, and the menus, which borrow the composer's
/// text as their query), a screen or menu that hides the composer, a prompt
/// that takes the keys, a row under the session picker that waits for a
/// key, a bracketed paste still arriving, the model picker holding the
/// draft aside, and the secret entries that hold the composer's line, with
/// how many have opened so far (`provider_picker_runtime.keyEntriesOpened`).
pub const Covers = struct {
    surfaces: composer_menu.SurfaceSet = .empty,
    /// A screen that owns the terminal, such as the full transcript, or a
    /// compact command menu, which draws in the composer's place. A screen
    /// also hides the sign-in picker from `surfaces`.
    composer_hidden: bool = false,
    /// An approval, a question, a wait card, or `/fork`'s question.
    prompt_shows: bool = false,
    /// The session picker's folder question or busy row.
    picker_row_asks: bool = false,
    /// Its text lands in the composer when it ends.
    paste_arriving: bool = false,
    model_picker_holds_draft: bool = false,
    key_entry_holds: bool = false,
    key_entries_opened: u32 = 0,

    /// Whether something opened since `before`. One that closed since does
    /// not count: the person saw it at the key.
    fn openedSince(self: Covers, before: Covers) bool {
        if (!self.surfaces.subsetOf(before.surfaces)) return true;
        if (self.composer_hidden and !before.composer_hidden) return true;
        if (self.prompt_shows and !before.prompt_shows) return true;
        if (self.picker_row_asks and !before.picker_row_asks) return true;
        if (self.paste_arriving and !before.paste_arriving) return true;
        if (self.model_picker_holds_draft and !before.model_picker_holds_draft) return true;
        if (self.key_entry_holds and !before.key_entry_holds) return true;
        return self.key_entries_opened != before.key_entries_opened;
    }
};

/// What the key saw: the agent whose composer the person pressed in, the
/// text's revision (`editor_state.State.text_revision`), the selection, and
/// what covered the composer once the key closed what a cut closes.
pub const Press = struct {
    kind: Kind,
    /// Compared by address only, never read.
    requester: *const anyopaque,
    text_revision: u64,
    selection: Selection,
    covers: Covers = .{},
};

/// What the composer shows when the copy lands.
pub const Now = struct {
    screen_agent: *const anyopaque,
    text_revision: u64,
    selection: ?Selection,
    covers: Covers = .{},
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
/// key did not select. Deleting under a picker, a prompt, or a menu that
/// opened since, such as the sign-in picker a turn's failure opens, would
/// edit a composer the person no longer sees as theirs.
pub fn cutLanding(press: Press, now: Now, copied: bool) CutLanding {
    if (!copied) return .copy_failed;
    if (now.screen_agent != press.requester) return .changed;
    if (now.covers.openedSince(press.covers)) return .changed;
    if (now.text_revision != press.text_revision) return .changed;
    const selection = now.selection orelse return .changed;
    if (selection.start != press.selection.start or selection.end != press.selection.end) return .changed;
    return .delete;
}

/// One copy of the selection's text, which the task makes.
pub const Copy = struct {
    clipboard: host.Clipboard,
    /// The App's allocator. Only the loop allocates and frees `text`; the
    /// task only reads it.
    alloc: std.mem.Allocator,
    /// Owned in `alloc`.
    text: []u8,
    /// Only the loop reads it.
    press: Press,
    copied: bool = false,

    pub fn init(alloc: std.mem.Allocator, clipboard: host.Clipboard, text: []const u8, press: Press) !Copy {
        return .{ .clipboard = clipboard, .alloc = alloc, .text = try alloc.dupe(u8, text), .press = press };
    }

    pub fn run(self: *Copy) void {
        self.copied = self.clipboard.copy(self.text) catch false;
    }

    pub fn deinit(self: *Copy) void {
        self.alloc.free(self.text);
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

test "a cut keeps its text when a picker, a prompt, a menu, a screen, a paste, or a key entry took the composer since the key" {
    const fork_question_at_key: Covers = .{ .surfaces = .initOne(.fork_question) };
    var press = pressed;
    press.covers = fork_question_at_key;
    var now = unchanged;

    const Case = struct { covers: Covers, why: []const u8 };
    const opened = [_]Case{
        .{ .covers = .{ .surfaces = .initMany(&.{ .fork_question, .sign_in }) }, .why = "the sign-in picker opened" },
        .{ .covers = .{ .surfaces = .initMany(&.{ .fork_question, .skills }) }, .why = "a menu that borrows the composer opened" },
        .{ .covers = .{ .surfaces = .initOne(.agents) }, .why = "another surface took the question's place" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .composer_hidden = true }, .why = "the full transcript or a compact menu hid the composer" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .prompt_shows = true }, .why = "an approval, a question, or a wait card opened" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .picker_row_asks = true }, .why = "the session picker's folder question opened" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .paste_arriving = true }, .why = "a bracketed paste started arriving" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .model_picker_holds_draft = true }, .why = "the model picker set the draft aside" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .key_entry_holds = true, .key_entries_opened = 1 }, .why = "a key field holds the composer" },
        .{ .covers = .{ .surfaces = .initOne(.fork_question), .key_entries_opened = 1 }, .why = "a key field opened and closed" },
    };
    for (opened) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.why});
        now.covers = case.covers;
        try testing.expectEqual(CutLanding.changed, cutLanding(press, now, true));
    }

    // What the person saw at the key, still open or closed since, changes
    // nothing.
    for ([_]Covers{ fork_question_at_key, .{} }) |covers| {
        now.covers = covers;
        try testing.expectEqual(CutLanding.delete, cutLanding(press, now, true));
    }
    var all_at_key = press;
    all_at_key.covers = .{ .composer_hidden = true, .prompt_shows = true, .picker_row_asks = true, .paste_arriving = true };
    for ([_]Covers{ all_at_key.covers, .{} }) |covers| {
        now.covers = covers;
        try testing.expectEqual(CutLanding.delete, cutLanding(all_at_key, now, true));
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
        try state.job.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), &text, pressed));
        // The task reads its copy, not the composer's buffer.
        @memset(&text, 'x');
        held.entered.waitUncancelable(io);
        try testing.expect(state.running());
        try testing.expect(state.job.take() == null);
        var second = try Copy.init(testing.allocator, held.clipboard(), "second", pressed);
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
