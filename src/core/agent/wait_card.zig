//! The card a view shows for a subagent's wait that only the person can
//! continue: a request out of credits, a provider's refusal or an expired
//! sign-in (kind E). The card owns a copy of what it draws, so the subagent's
//! status row stays the only source of truth and the view never borrows it
//! (`tests/tla/subagent/ViewWaits.tla` ShownWhenFree, NoStaleShown).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const gesture_state = @import("../input/gesture_state.zig");
const recovery = @import("../recovery/recovery.zig");
const types = @import("../shared/types.zig");

const Kind = enum {
    sign_in,
    quota,
    /// A provider's daily limit. Waiting for its reset is the only retry, so
    /// the card offers none.
    daily_limit,
    rejected,
    too_long,
    content_filter,

    pub fn of(need: ?recovery.Status.Need) Kind {
        return switch (need orelse return .rejected) {
            .sign_in => .sign_in,
            .quota => .quota,
            .daily_limit => .daily_limit,
            .rejected => .rejected,
            .too_long => .too_long,
            .content_filter => .content_filter,
        };
    }
};

/// What the person can press on the card. `cancel` is Esc: it ends the
/// subagent's turn, and it is not one of the numbered choices.
pub const Choice = enum { retry, sign_in, change_model, open_screen, stop, cancel };

/// The most choices any kind draws; the panel's option buffers hold this
/// many. A kind with more choices fails to compile (`checkedChoices`).
pub const max_choices = 5;

const retry_and_sign_in = [_]Choice{ .retry, .sign_in, .change_model, .open_screen, .stop };
const retry_and_model = [_]Choice{ .retry, .change_model, .open_screen, .stop };
const retry_only = [_]Choice{ .retry, .open_screen, .stop };
const model_only = [_]Choice{ .change_model, .open_screen, .stop };

const name_max_bytes = 64;
const reason_max_bytes = recovery.Text.capacity;
pub const detail_max_bytes = recovery.Text.capacity;
const model_missing_max_bytes = recovery.Text.capacity;

/// The status text is `reason · what follows`. The keys live after that
/// separator on most waits, so the card cuts there and draws them as choices.
const reason_separator = " \u{b7} ";

/// A kind's choice list, checked where it is compiled: a kind with more
/// choices than the panel's buffers hold must not compile.
fn checkedChoices(comptime list: []const Choice) []const Choice {
    if (comptime list.len > max_choices) @compileError("wait card has more choices than the panel draws");
    return list;
}

/// One subagent's wait, copied into the view that holds it. `asked` is the
/// wait's place in its tree's order (`ChildAgent.wait_asked`): the view
/// returns the copy when the subagent raises a newer wait, and keeps it while
/// the stamp holds (`tests/tla/subagent/ViewWaits.tla` OldestFirst).
pub const WaitCardPrompt = struct {
    active: bool = false,
    asked: u64 = 0,
    kind: Kind = .rejected,
    name: [name_max_bytes]u8 = undefined,
    name_len: usize = 0,
    /// The reason alone: the status row before its separator.
    reason: [reason_max_bytes]u8 = undefined,
    reason_len: usize = 0,
    /// What the wait says besides its reason, such as the sign-in countdown,
    /// which moves every second and must not freeze in the copy.
    detail: [detail_max_bytes]u8 = undefined,
    detail_len: usize = 0,
    /// With a rejected request whose model is missing: the ID of the model
    /// fx requested. Empty otherwise.
    model_missing: [model_missing_max_bytes]u8 = undefined,
    model_missing_len: usize = 0,
    selected: usize = 0,

    pub fn isActive(self: *const WaitCardPrompt) bool {
        return self.active;
    }

    pub fn nameText(self: *const WaitCardPrompt) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn reasonText(self: *const WaitCardPrompt) []const u8 {
        return self.reason[0..self.reason_len];
    }

    pub fn detailText(self: *const WaitCardPrompt) []const u8 {
        return self.detail[0..self.detail_len];
    }

    fn modelMissingText(self: *const WaitCardPrompt) []const u8 {
        return self.model_missing[0..self.model_missing_len];
    }

    /// Whether the rejected request named its model as missing, so the card
    /// says so and offers Change model first.
    fn isModelMissing(self: *const WaitCardPrompt) bool {
        return self.kind == .rejected and self.model_missing_len > 0;
    }

    /// The reason the card's title starts from: the missing model named by its
    /// ID, or the wait's own reason. `buf` holds the formatted
    /// `Model '<id>' not found` reason.
    pub fn titleReason(self: *const WaitCardPrompt, buf: []u8) []const u8 {
        if (!self.isModelMissing()) return self.reasonText();
        return fmt_rt.bufPrint(buf, "Model '{s}' not found", .{self.modelMissingText()}) catch "Model not found";
    }

    pub fn clear(self: *WaitCardPrompt) void {
        self.* = .{};
    }

    pub fn choices(self: *const WaitCardPrompt) []const Choice {
        return switch (self.kind) {
            .rejected => if (self.model_missing_len > 0) checkedChoices(&model_only) else checkedChoices(&retry_and_sign_in),
            .sign_in => checkedChoices(&retry_and_sign_in),
            .quota, .too_long => checkedChoices(&retry_and_model),
            .content_filter => checkedChoices(&retry_only),
            .daily_limit => checkedChoices(&model_only),
        };
    }

    pub fn choiceAt(self: *const WaitCardPrompt, index: usize) ?Choice {
        const list = self.choices();
        return if (index < list.len) list[index] else null;
    }

    pub fn highlighted(self: *const WaitCardPrompt) ?Choice {
        return self.choiceAt(self.selected);
    }

    pub fn moveChoice(self: *WaitCardPrompt, delta: i32) void {
        const count = self.choices().len;
        if (count == 0) return;
        const current: i32 = @intCast(@min(self.selected, count - 1));
        self.selected = @intCast(@mod(current + delta, @as(i32, @intCast(count))));
    }

    /// Copies the wait `status` describes, stamped `asked`, under `name`.
    /// Returns whether what the person reads changed, so a caller repaints
    /// the countdown as it ticks and nothing else.
    pub fn sync(self: *WaitCardPrompt, asked: u64, status: types.RouteRecoveryStatus, name: []const u8) bool {
        const text = status.text.slice();
        const cut = std.mem.find(u8, text, reason_separator) orelse text.len;
        const kind = Kind.of(status.need);
        const after_separator = @min(text.len, cut + reason_separator.len);
        const detail = if (kind == .sign_in and cut < text.len) text[after_separator..] else "";
        const model_missing = if (kind == .rejected) status.model_missing.slice() else "";
        const choices_changed = self.active and
            (self.kind != kind or self.isModelMissing() != (kind == .rejected and model_missing.len > 0));
        const changed = !self.active or self.asked != asked or
            !std.mem.eql(u8, self.reasonText(), text[0..cut]) or
            !std.mem.eql(u8, self.detailText(), detail) or
            !std.mem.eql(u8, self.modelMissingText(), model_missing) or
            !std.mem.eql(u8, self.nameText(), name) or
            choices_changed;
        self.active = true;
        self.asked = asked;
        self.kind = kind;
        self.name_len = copyInto(&self.name, name);
        self.reason_len = copyInto(&self.reason, text[0..cut]);
        self.detail_len = copyInto(&self.detail, detail);
        self.model_missing_len = copyInto(&self.model_missing, model_missing);
        // A different set of choices starts over at its first option, so a
        // row number that named one action never names another.
        if (choices_changed) self.selected = 0;
        if (self.selected >= self.choices().len) self.selected = 0;
        return changed;
    }

    /// One choice's label, with `buf` backing the name it carries.
    pub fn labelFor(self: *const WaitCardPrompt, choice: Choice, buf: []u8) []const u8 {
        return switch (choice) {
            .retry => "Retry",
            .sign_in => "Sign in",
            .change_model => "Change model",
            .open_screen => fmt_rt.bufPrint(buf, "Open {s}'s screen", .{self.nameText()}) catch "Open its screen",
            .stop => fmt_rt.bufPrint(buf, "Stop {s}", .{self.nameText()}) catch "Stop the subagent",
            .cancel => "Cancel this turn",
        };
    }
};

fn isEnter(byte: u8) bool {
    return byte == '\r' or byte == '\n';
}

/// The Enter that follows a card's answer: the card hid the view's draft,
/// and that Enter must not submit it. When a picker the card opened holds the
/// keys, Enter is dropped for the existing double-press window from the
/// answer, so a double tap or a held key cannot pick an unseen row, while a
/// deliberate Enter after the window still works. Any other key disarms the
/// guard, so a later Enter is the person's own.
pub const EnterGuard = struct {
    armed: bool = false,
    armed_ms: i64 = 0,

    pub const picker_window_ms = gesture_state.escape_clear_window_ms;

    pub fn arm(self: *EnterGuard, now_ms: i64) void {
        self.armed = true;
        self.armed_ms = now_ms;
    }

    pub fn disarm(self: *EnterGuard) void {
        self.armed = false;
    }

    /// True when `byte` is the Enter to drop: a carriage return, or the line
    /// feed some keys and pastes send for it. Spends the guard after any key.
    pub fn dropEnter(self: *EnterGuard, byte: u8) bool {
        const drop = self.armed and isEnter(byte);
        self.armed = false;
        return drop;
    }

    /// True when `byte` is an Enter to drop while a picker the card opened
    /// holds the keys. Repeated Enters inside the window keep it armed and
    /// move the window forward, so a held key stays dropped until it is
    /// released. Any other key, or an Enter after the window, spends the
    /// guard.
    pub fn dropEnterInWindow(self: *EnterGuard, byte: u8, now_ms: i64) bool {
        if (!self.armed) return false;
        if (!isEnter(byte)) {
            self.armed = false;
            return false;
        }
        if (now_ms - self.armed_ms > picker_window_ms) {
            self.armed = false;
            return false;
        }
        if (now_ms > self.armed_ms) self.armed_ms = now_ms;
        return true;
    }
};

fn copyInto(buf: []u8, text: []const u8) usize {
    var len = @min(text.len, buf.len);
    // Never end inside a character: a cut can fall in a multi-byte one.
    while (len > 0 and len < text.len and text[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(buf[0..len], text[0..len]);
    return len;
}

fn statusText(comptime value: []const u8) recovery.Text {
    var text: recovery.Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

fn waitStatus(need: recovery.Status.Need, comptime text: []const u8) types.RouteRecoveryStatus {
    return .{ .kind = .need_user, .need = need, .text = statusText(text) };
}

test "wait card: the reason stops at the separator, so the keys stay out of it" {
    var card: WaitCardPrompt = .{};
    const status = waitStatus(.rejected, "The provider rejected this request \u{b7} press Esc");
    try std.testing.expect(card.sync(7, status, "worker"));
    try std.testing.expectEqualStrings("The provider rejected this request", card.reasonText());
    try std.testing.expectEqualStrings("", card.detailText());
    try std.testing.expectEqual(@as(u64, 7), card.asked);
    try std.testing.expectEqual(Kind.rejected, card.kind);
    try std.testing.expectEqualStrings("worker", card.nameText());

    // A wait with no separator is its own reason.
    const no_keys = waitStatus(.too_long, "Still too long after compacting");
    try std.testing.expect(card.sync(8, no_keys, "worker"));
    try std.testing.expectEqualStrings("Still too long after compacting", card.reasonText());
    try std.testing.expectEqualStrings("", card.detailText());
    try std.testing.expectEqual(Kind.too_long, card.kind);
}

test "wait card: the sign-in countdown is kept beside the reason" {
    var card: WaitCardPrompt = .{};
    const status = waitStatus(.sign_in, "Sign-in expired \u{b7} waiting 12s \u{b7} next try in 8s");
    try std.testing.expect(card.sync(3, status, "signer"));
    try std.testing.expectEqualStrings("Sign-in expired", card.reasonText());
    try std.testing.expectEqualStrings("waiting 12s \u{b7} next try in 8s", card.detailText());
    try std.testing.expectEqual(Kind.sign_in, card.kind);

    // The same wait one second later is the same item, and the countdown moved.
    const later = waitStatus(.sign_in, "Sign-in expired \u{b7} waiting 13s \u{b7} next try in 7s");
    try std.testing.expect(card.sync(3, later, "signer"));
    try std.testing.expectEqualStrings("waiting 13s \u{b7} next try in 7s", card.detailText());
    try std.testing.expectEqual(@as(u64, 3), card.asked);
}

test "wait card: the choices follow the kind, and the number a digit picks is the one drawn" {
    var card: WaitCardPrompt = .{};
    const Cases = struct {
        kind: Kind,
        model_missing: []const u8 = "",
        choices: []const Choice,
    };
    const cases = [_]Cases{
        .{ .kind = .sign_in, .choices = &.{ .retry, .sign_in, .change_model, .open_screen, .stop } },
        .{ .kind = .rejected, .choices = &.{ .retry, .sign_in, .change_model, .open_screen, .stop } },
        .{ .kind = .rejected, .model_missing = "openai/gpt-5", .choices = &.{ .change_model, .open_screen, .stop } },
        .{ .kind = .quota, .choices = &.{ .retry, .change_model, .open_screen, .stop } },
        .{ .kind = .daily_limit, .choices = &.{ .change_model, .open_screen, .stop } },
        .{ .kind = .too_long, .choices = &.{ .retry, .change_model, .open_screen, .stop } },
        .{ .kind = .content_filter, .choices = &.{ .retry, .open_screen, .stop } },
    };
    var label_buf: [96]u8 = undefined;
    for (cases) |case| {
        card.kind = case.kind;
        card.model_missing_len = copyInto(&card.model_missing, case.model_missing);
        const drawn = card.choices();
        try std.testing.expectEqual(case.choices.len, drawn.len);
        for (case.choices, drawn, 0..) |expected, actual, index| {
            try std.testing.expectEqual(expected, actual);
            // The digit the person reads beside a choice is the one that
            // picks it.
            try std.testing.expectEqual(expected, card.choiceAt(index).?);
            try std.testing.expect(card.labelFor(actual, &label_buf).len > 0);
        }
        try std.testing.expect(card.choiceAt(case.choices.len) == null);
    }

    // The labels say what the subagent's own screen offers.
    card.kind = .rejected;
    card.model_missing_len = 0;
    card.name_len = copyInto(&card.name, "worker");
    try std.testing.expectEqualStrings("Retry", card.labelFor(.retry, &label_buf));
    try std.testing.expectEqualStrings("Sign in", card.labelFor(.sign_in, &label_buf));
    try std.testing.expectEqualStrings("Change model", card.labelFor(.change_model, &label_buf));
    try std.testing.expectEqualStrings("Open worker's screen", card.labelFor(.open_screen, &label_buf));
    try std.testing.expectEqualStrings("Stop worker", card.labelFor(.stop, &label_buf));
    try std.testing.expectEqualStrings("Cancel this turn", card.labelFor(.cancel, &label_buf));

    // Arrows wrap, and the highlight is always one of the drawn choices.
    card.kind = .content_filter;
    card.selected = 0;
    card.moveChoice(-1);
    try std.testing.expectEqual(@as(usize, 2), card.selected);
    try std.testing.expectEqual(Choice.stop, card.highlighted().?);
    card.moveChoice(1);
    try std.testing.expectEqual(@as(usize, 0), card.selected);
}

test "wait card: a missing model keeps its ID, and the title names it" {
    var card: WaitCardPrompt = .{};
    var status = waitStatus(.rejected, "The provider rejected this request \u{b7} press Esc");
    const missing = "google/gemini-4-neon-unknown";
    @memcpy(status.model_missing.bytes[0..missing.len], missing);
    status.model_missing.len = missing.len;
    try std.testing.expect(card.sync(4, status, "worker"));
    try std.testing.expectEqual(Kind.rejected, card.kind);
    try std.testing.expectEqualStrings(missing, card.modelMissingText());
    try std.testing.expect(card.isModelMissing());
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Model 'google/gemini-4-neon-unknown' not found", card.titleReason(&buf));
    // The status row keeps its own wording.
    try std.testing.expectEqualStrings("The provider rejected this request", card.reasonText());

    // A rejected request with no missing model, and every other kind, keep
    // their own reason.
    const plain = waitStatus(.rejected, "The provider rejected this request \u{b7} press Esc");
    try std.testing.expect(card.sync(5, plain, "worker"));
    try std.testing.expect(!card.isModelMissing());
    try std.testing.expectEqualStrings("The provider rejected this request", card.titleReason(&buf));
    const quota = waitStatus(.quota, "Out of credits");
    try std.testing.expect(card.sync(6, quota, "worker"));
    try std.testing.expect(!card.isModelMissing());
    try std.testing.expectEqualStrings("Out of credits", card.titleReason(&buf));
}

test "wait card: choices that change start over at the first option, and an unchanged update keeps the selection" {
    var card: WaitCardPrompt = .{};
    const sign_in = waitStatus(.sign_in, "Sign-in expired \u{b7} waiting 0s \u{b7} next try in 3m 00s");
    try std.testing.expect(card.sync(9, sign_in, "worker"));
    card.selected = 2; // Change model on the five-option card.
    // The same wait one second later changes nothing, so the selection stays.
    const later = waitStatus(.sign_in, "Sign-in expired \u{b7} waiting 1s \u{b7} next try in 2m 59s");
    try std.testing.expect(card.sync(9, later, "worker"));
    try std.testing.expectEqual(@as(usize, 2), card.selected);
    try std.testing.expectEqual(Choice.change_model, card.highlighted().?);
    // An identical status update keeps the selection too.
    try std.testing.expect(!card.sync(9, later, "worker"));
    try std.testing.expectEqual(@as(usize, 2), card.selected);

    // The sign-in wait's own resend gets a 404: the card's options change to
    // the three-option missing-model list, and the selection goes back to 0.
    var missing_status = waitStatus(.rejected, "The provider rejected this request \u{b7} press Esc");
    const id = "google/gemini-4-neon-unknown";
    @memcpy(missing_status.model_missing.bytes[0..id.len], id);
    missing_status.model_missing.len = id.len;
    try std.testing.expect(card.sync(9, missing_status, "worker"));
    try std.testing.expectEqual(@as(usize, 0), card.selected);
    try std.testing.expectEqual(Choice.change_model, card.highlighted().?);
    card.selected = 2;
    // A rejected request that is not a missing model has another option
    // list, so its selection starts over too.
    const rejected = waitStatus(.rejected, "The provider rejected this request \u{b7} press Esc");
    try std.testing.expect(card.sync(10, rejected, "worker"));
    try std.testing.expectEqual(@as(usize, 0), card.selected);
    try std.testing.expectEqual(Choice.retry, card.highlighted().?);
}

test "wait card: the Enter after an answer is dropped once, and any other key disarms it" {
    var guard: EnterGuard = .{};
    try std.testing.expect(!guard.dropEnter('\r'));

    guard.arm(100);
    try std.testing.expect(guard.dropEnter('\r'));
    // Only that one Enter: the next one is the person's own.
    try std.testing.expect(!guard.dropEnter('\r'));

    // Any other key is that keystroke's own, and disarms the guard.
    guard.arm(200);
    try std.testing.expect(!guard.dropEnter('a'));
    try std.testing.expect(!guard.dropEnter('\r'));

    // A line feed is the Enter some keys and pastes send, so it is dropped
    // too: the draft it would submit is the same one.
    guard.arm(300);
    try std.testing.expect(guard.dropEnter('\n'));
    try std.testing.expect(!guard.dropEnter('\n'));
}

test "wait card: a picker the card opened drops Enter through the double-press window, repeats included" {
    var guard: EnterGuard = .{};
    const window = EnterGuard.picker_window_ms;
    try std.testing.expect(!guard.dropEnterInWindow('\r', 100));

    guard.arm(100);
    // A held key repeats inside the window: every repeat is dropped, and
    // each one moves the window forward.
    try std.testing.expect(guard.dropEnterInWindow('\r', 120));
    try std.testing.expect(guard.dropEnterInWindow('\r', 120 + window));
    try std.testing.expect(guard.dropEnterInWindow('\n', 120 + window + 30));
    // Once the repeats stop, the first Enter after the window is the
    // person's own and works the first time.
    try std.testing.expect(!guard.dropEnterInWindow('\r', 120 + window + 30 + window + 1));
    try std.testing.expect(!guard.armed);

    // Any other key ends the guard, even inside the window.
    guard.arm(1_000);
    try std.testing.expect(!guard.dropEnterInWindow('a', 1_010));
    try std.testing.expect(!guard.dropEnterInWindow('\r', 1_020));
    try std.testing.expect(!guard.armed);

    // An Enter after the window is the person's own, and spends the guard.
    guard.arm(2_000);
    try std.testing.expect(!guard.dropEnterInWindow('\r', 2_000 + window + 1));
    try std.testing.expect(!guard.armed);
}

test "wait card: every kind's choices fit the panel buffer" {
    try std.testing.expect(max_choices > 0);
    for ([_][]const Choice{ &retry_and_sign_in, &retry_and_model, &retry_only, &model_only }) |list| {
        try std.testing.expect(list.len <= max_choices);
    }
}

test "wait card: a cut name and reason stay valid text" {
    var card: WaitCardPrompt = .{};
    // 63 ASCII bytes and a two-byte character: the 64-byte cut falls inside
    // the character.
    var name_buf: [name_max_bytes + 4]u8 = undefined;
    @memset(name_buf[0..63], 'n');
    @memcpy(name_buf[63..65], "\u{e9}");
    // A reason that fills its text and ends on a three-byte character.
    var reason_buf: [recovery.Text.capacity]u8 = undefined;
    @memset(reason_buf[0 .. reason_buf.len - 3], 'r');
    @memcpy(reason_buf[reason_buf.len - 3 ..], "\u{20ac}");
    var status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .rejected };
    @memcpy(status.text.bytes[0..reason_buf.len], &reason_buf);
    status.text.len = reason_buf.len;

    _ = card.sync(3, status, name_buf[0..65]);

    try std.testing.expect(std.unicode.utf8ValidateSlice(card.nameText()));
    try std.testing.expectEqual(@as(usize, 63), card.nameText().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(card.reasonText()));
    try std.testing.expectEqual(reason_buf.len, card.reasonText().len);
}
