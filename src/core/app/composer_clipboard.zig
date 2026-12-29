//! Cmd+C and Cmd+X on the composer's selection, off the input loop
//! (`RULES.md` H3). The key starts one copy as a `loop_job.Job` task and
//! returns at once, so the composer keeps drawing and taking keys while
//! `pbcopy` or `xclip` runs; the tick takes the finished copy and applies it
//! (`app_input_runtime` `collectComposerClipboardFacts`). A cut closes the
//! menus a composer edit closes at the key, as the edit itself did before
//! the copy left the loop. It deletes the selection only when the copy
//! worked, the composer still shows the same agent, text, and selection as
//! at the key, and nothing opened over the composer or took it since
//! (`cutLanding`), so the landing closes and cancels nothing the person did
//! not see at the key. Otherwise the text stays and the status line says
//! why. One copy runs at a time, and one press that comes while it runs
//! waits for it, so a quick Cmd+C then Cmd+X lands both, in order, as when
//! the copy ran on the loop; a press past that one is refused with a note.
//! The App owns the job and the waiting press, and its shutdown leaves or
//! frees them (RULES D7).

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
    alternate_screens_opened: u32 = 0,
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
        if (self.alternate_screens_opened != before.alternate_screens_opened) return true;
        if (self.prompt_shows and !before.prompt_shows) return true;
        if (self.picker_row_asks and !before.picker_row_asks) return true;
        if (self.paste_arriving and !before.paste_arriving) return true;
        if (self.model_picker_holds_draft and !before.model_picker_holds_draft) return true;
        if (self.key_entry_holds and !before.key_entry_holds) return true;
        return self.key_entries_opened != before.key_entries_opened;
    }

    /// Latches every cover open in `seen` into `self`, so `openedSince(at_press)`
    /// still sees a cover that opened during a copy and closed before it landed.
    pub fn latch(self: *Covers, seen: Covers, at_press: Covers) void {
        self.surfaces.setUnion(seen.surfaces);
        if (seen.composer_hidden) self.composer_hidden = true;
        if (seen.alternate_screens_opened != at_press.alternate_screens_opened) {
            self.alternate_screens_opened = seen.alternate_screens_opened;
        }
        if (seen.prompt_shows) self.prompt_shows = true;
        if (seen.picker_row_asks) self.picker_row_asks = true;
        if (seen.paste_arriving) self.paste_arriving = true;
        if (seen.model_picker_holds_draft) self.model_picker_holds_draft = true;
        if (seen.key_entry_holds) self.key_entry_holds = true;
        if (seen.key_entries_opened != at_press.key_entries_opened) {
            self.key_entries_opened = seen.key_entries_opened;
        }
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
    /// A press that came while `job` ran. It starts once that copy lands
    /// (`startWaiting`), so it is set only while `job` runs.
    waiting: ?Copy = null,
    /// Latched covers observed while `job` or `waiting` was in flight. Owned
    /// exclusively by the input loop thread.
    running_press_covers: Covers = .{},
    running_covers: Covers = .{},
    waiting_covers: Covers = .{},

    pub const Landed = struct {
        copy: Copy,
        /// Covers at landing merged with every cover observed since the key.
        covers: Covers,

        pub fn deinit(self: *Landed) void {
            self.copy.deinit();
        }
    };

    /// Whether a copy runs or waits for the tick, so the loop looks again
    /// soon.
    pub fn running(self: *const State) bool {
        return self.job.running();
    }

    /// Whether a press already waits, so the next one is refused.
    pub fn full(self: *const State) bool {
        return self.waiting != null;
    }

    /// Latches any cover open in `covers` onto the running copy and any
    /// waiting press, so a cover that opens and closes before the copy lands
    /// still keeps the selection (`cutLanding`).
    pub fn observeCovers(self: *State, covers: Covers) void {
        if (self.job.running()) self.running_covers.latch(covers, self.running_press_covers);
        if (self.waiting) |waiting| self.waiting_covers.latch(covers, waiting.press.covers);
    }

    /// Takes the finished copy together with every cover seen since its key
    /// press (including `now_covers`). Returns null while the copy still runs
    /// or when none runs.
    pub fn take(self: *State, now_covers: Covers) ?Landed {
        self.observeCovers(now_covers);
        const copy = self.job.take() orelse return null;
        const covers = self.running_covers;
        self.running_press_covers = .{};
        self.running_covers = .{};
        return .{ .copy = copy, .covers = covers };
    }

    /// Starts `copy`, or keeps it until the running copy lands. On success
    /// the state owns `copy`; on error it stays the caller's.
    pub fn begin(self: *State, alloc: std.mem.Allocator, copy: Copy) !void {
        if (self.full()) return error.JobBusy;
        if (self.job.running()) {
            self.waiting = copy;
            self.waiting_covers = copy.press.covers;
            return;
        }
        const press_covers = copy.press.covers;
        try self.job.begin(alloc, copy);
        self.running_press_covers = press_covers;
        self.running_covers = press_covers;
    }

    const NotStarted = struct { kind: Kind, err: anyerror };

    /// Starts the press that waited, once the copy it waited for was taken.
    /// A press that cannot start is freed, and comes back so the caller
    /// says so.
    pub fn startWaiting(self: *State, alloc: std.mem.Allocator) ?NotStarted {
        var copy = self.waiting orelse return null;
        const press_covers = copy.press.covers;
        const covers = self.waiting_covers;
        self.waiting = null;
        self.waiting_covers = .{};
        self.job.begin(alloc, copy) catch |err| {
            const kind = copy.press.kind;
            copy.deinit();
            return .{ .kind = kind, .err = err };
        };
        self.running_press_covers = press_covers;
        self.running_covers = covers;
        return null;
    }

    /// The process's exit: a copy that ends by `deadline_ms` is freed, and
    /// one that has not is left to the exit, which stops its child. A press
    /// that waits never starts.
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        self.dropWaiting();
        self.job.leaveForExit(deadline_ms);
        self.running_press_covers = .{};
        self.running_covers = .{};
    }

    /// A copy stops at the host's own 2 second limit, so this wait is
    /// bounded (`native.zig` `clipboard_child_timeout_seconds`).
    pub fn deinit(self: *State) void {
        self.dropWaiting();
        self.job.deinit();
        self.running_press_covers = .{};
        self.running_covers = .{};
    }

    fn dropWaiting(self: *State) void {
        if (self.waiting) |*copy| copy.deinit();
        self.waiting = null;
        self.waiting_covers = .{};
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

test "a cut keeps its text when a cover opens and closes before its copy lands" {
    const io = std.testing.io;
    const Case = struct { opened: Covers, why: []const u8 };
    const cases = [_]Case{
        .{ .opened = .{ .surfaces = .initOne(.sign_in) }, .why = "sign-in picker" },
        .{ .opened = .{ .surfaces = .initOne(.skills) }, .why = "composer menu" },
        .{ .opened = .{ .composer_hidden = true }, .why = "full transcript or compact menu" },
        .{ .opened = .{ .alternate_screens_opened = 1 }, .why = "alternate screen counter" },
        .{ .opened = .{ .prompt_shows = true }, .why = "approval, question, or wait card" },
        .{ .opened = .{ .picker_row_asks = true }, .why = "session picker row question" },
        .{ .opened = .{ .paste_arriving = true }, .why = "bracketed paste" },
        .{ .opened = .{ .model_picker_holds_draft = true }, .why = "model picker holding draft" },
        .{ .opened = .{ .key_entry_holds = true, .key_entries_opened = 1 }, .why = "key entry" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.why});
        var held: HeldClipboard = .{};
        var state: State = .{};
        defer state.deinit();
        defer held.release.set(io);
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "selected", pressed));
        held.entered.waitUncancelable(io);

        state.observeCovers(case.opened);
        state.observeCovers(.{});
        held.release.set(io);
        while (!state.job.task.?.done.load(.acquire)) std.atomic.spinLoopHint();
        var landed = state.take(.{}).?;
        defer landed.deinit();
        var now = unchanged;
        now.covers = landed.covers;
        try testing.expectEqual(CutLanding.changed, cutLanding(landed.copy.press, now, landed.copy.copied));
    }

    // A cover that opens and closes while a Cmd+X waits behind an earlier
    // copy is still remembered when that waiting cut starts and lands.
    {
        var held: HeldClipboard = .{};
        var state: State = .{};
        defer state.deinit();
        defer held.release.set(io);
        var copy_press = pressed;
        copy_press.kind = .copy;
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "first", copy_press));
        held.entered.waitUncancelable(io);
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "second", pressed));

        state.observeCovers(.{ .composer_hidden = true });
        state.observeCovers(.{});
        held.release.set(io);
        while (!state.job.task.?.done.load(.acquire)) std.atomic.spinLoopHint();
        var first = state.take(.{}).?;
        defer first.deinit();
        try testing.expect(state.startWaiting(testing.allocator) == null);
        while (!state.job.task.?.done.load(.acquire)) std.atomic.spinLoopHint();
        var second = state.take(.{}).?;
        defer second.deinit();
        var now = unchanged;
        now.covers = second.covers;
        try testing.expectEqual(CutLanding.changed, cutLanding(second.copy.press, now, second.copy.copied));
    }

    // A cover already open at the key that closes before landing still cuts.
    {
        var held: HeldClipboard = .{};
        var state: State = .{};
        defer state.deinit();
        defer held.release.set(io);
        var open_at_key = pressed;
        open_at_key.covers = .{ .surfaces = .initOne(.fork_question) };
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "selected", open_at_key));
        held.entered.waitUncancelable(io);

        state.observeCovers(.{});
        held.release.set(io);
        while (!state.job.task.?.done.load(.acquire)) std.atomic.spinLoopHint();
        var landed = state.take(.{}).?;
        defer landed.deinit();
        var now = unchanged;
        now.covers = landed.covers;
        try testing.expectEqual(CutLanding.delete, cutLanding(landed.copy.press, now, landed.copy.copied));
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

fn takeLanded(state: *State) Copy {
    while (!state.job.task.?.done.load(.acquire)) std.atomic.spinLoopHint();
    return state.job.take().?;
}

test "a copy runs off the calling thread with its own copy of the text, and one at a time" {
    const io = std.testing.io;
    for ([_]bool{ true, false }) |succeeds| {
        var held: HeldClipboard = .{ .succeeds = succeeds };
        var state: State = .{};
        defer state.deinit();
        var text = "selected".*;
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), &text, pressed));
        // The task reads its copy, not the composer's buffer.
        @memset(&text, 'x');
        held.entered.waitUncancelable(io);
        try testing.expect(state.running());
        try testing.expect(state.job.take() == null);

        held.release.set(io);
        var done = takeLanded(&state);
        defer done.deinit();
        try testing.expectEqual(succeeds, done.copied);
        try testing.expectEqualStrings("selected", held.copied[0..held.copied_len]);
        try testing.expectEqual(pressed, done.press);
        try testing.expect(state.startWaiting(testing.allocator) == null);
        try testing.expect(!state.running());
    }
}

test "a press while a copy runs waits for it and then runs, and a press past it is refused" {
    const io = std.testing.io;
    var held: HeldClipboard = .{};
    var state: State = .{};
    defer state.deinit();
    // Released on every exit, so a failed check never leaves a task waiting
    // for state.deinit to cancel it.
    defer held.release.set(io);
    try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "first", pressed));
    held.entered.waitUncancelable(io);

    var cut = pressed;
    cut.kind = .cut;
    try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "second", cut));
    try testing.expect(state.full());
    var third = try Copy.init(testing.allocator, held.clipboard(), "third", pressed);
    try testing.expectError(error.JobBusy, state.begin(testing.allocator, third));
    third.deinit();

    held.release.set(io);
    var first = takeLanded(&state);
    defer first.deinit();
    try testing.expectEqualStrings("first", first.text);
    try testing.expect(state.startWaiting(testing.allocator) == null);
    try testing.expect(!state.full());
    var second = takeLanded(&state);
    defer second.deinit();
    try testing.expectEqualStrings("second", second.text);
    try testing.expectEqual(Kind.cut, second.press.kind);
    try testing.expectEqualStrings("second", held.copied[0..held.copied_len]);
    try testing.expect(!state.running());
}

test "a press that waits is freed at shutdown and at the exit, and never runs" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |at_exit| {
        var held: HeldClipboard = .{};
        var state: State = .{};
        defer state.deinit();
        // Released on every exit, so a failed check never leaves a task
        // waiting for state.deinit to cancel it.
        defer held.release.set(io);
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "first", pressed));
        held.entered.waitUncancelable(io);
        try state.begin(testing.allocator, try Copy.init(testing.allocator, held.clipboard(), "second", pressed));

        held.release.set(io);
        if (at_exit) state.leaveForExit(std.math.maxInt(i64)) else state.deinit();
        try testing.expect(!state.running());
        try testing.expect(!state.full());
        try testing.expectEqualStrings("first", held.copied[0..held.copied_len]);
    }
}
