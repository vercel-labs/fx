//! The wait card drawn by the question panel component. The card keeps its
//! own state, keys, and actions; this module only turns it into the panel's
//! plain drawing input (`question_ui.Panel`) and asks `question_ui` to draw
//! the rows.

const std = @import("std");
const wait_card = @import("../../core/agent/wait_card.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const question_ui = @import("question_ui.zig");

const Allocator = std.mem.Allocator;

const max_choices = wait_card.max_choices;
const heading_max_bytes = 1200;
const label_max_bytes = 384;
/// The longest terminal-safe form of the card's `detail` text: every byte
/// can expand to four visible bytes (`\xNN`).
const description_max_bytes = wait_card.detail_max_bytes * 4;
const reason_max_bytes = 320;
const title_max_bytes = 352;

const title_suffix = ". What should fx do?";

/// The card as the question panel's input, with every string terminal-safe.
/// The buffers live in the caller, and `panel` points into them.
pub const View = struct {
    heading_buf: [heading_max_bytes]u8 = undefined,
    heading_len: usize = 0,
    labels: [max_choices][label_max_bytes]u8 = undefined,
    label_lens: [max_choices]usize = @splat(0),
    options: [max_choices]question_ui.PanelOption = undefined,
    description_buf: [description_max_bytes]u8 = undefined,
    description_len: usize = 0,
    asker_buf: [label_max_bytes]u8 = undefined,
    asker_len: usize = 0,
    panel: question_ui.Panel = .{ .heading = "" },
};

/// Fills `out` from `card`. Every string is made terminal-safe here, because
/// `question_ui` draws its input as given. A kind with more choices than
/// `max_choices` is a compile error in `wait_card.choices` and returns
/// `error.TooManyChoices` rather than drawing a silent cut.
pub fn viewFor(card: *const wait_card.WaitCardPrompt, out: *View) !void {
    var reason_buf: [reason_max_bytes]u8 = undefined;
    var raw_heading_buf: [title_max_bytes]u8 = undefined;
    const raw_heading = composeTitle(&raw_heading_buf, card.titleReason(&reason_buf));
    out.heading_len = text_utils.writeTerminalSafePrefix(&out.heading_buf, raw_heading).len;

    const detail = card.detailText();
    if (detail.len > 0) {
        out.description_len = text_utils.writeTerminalSafePrefix(&out.description_buf, detail).len;
    } else {
        out.description_len = 0;
    }

    const choices = card.choices();
    if (choices.len > max_choices) return error.TooManyChoices;
    const count = choices.len;
    var label_buf: [200]u8 = undefined;
    for (choices[0..count], 0..) |choice, index| {
        const label = card.labelFor(choice, &label_buf);
        out.label_lens[index] = text_utils.writeTerminalSafePrefix(&out.labels[index], label).len;
        out.options[index] = .{
            .label = out.labels[index][0..out.label_lens[index]],
            // The sign-in countdown describes what Retry will do.
            .description = if (choice == .retry and out.description_len > 0)
                out.description_buf[0..out.description_len]
            else
                null,
            .is_freeform_slot = false,
        };
    }
    out.asker_len = text_utils.writeTerminalSafePrefix(&out.asker_buf, card.nameText()).len;
    out.panel = .{
        .heading = out.heading_buf[0..out.heading_len],
        .options = out.options[0..count],
        .choice_index = if (count == 0) 0 else @min(card.selected, count - 1),
        .asker = out.asker_buf[0..out.asker_len],
    };
}

/// The panel rows for `card`, as newline-terminated rows. The caller owns the
/// returned slice.
pub fn composePanelText(
    alloc: Allocator,
    card: *const wait_card.WaitCardPrompt,
    cols: u16,
    max_rows: u16,
) ![]u8 {
    var view: View = undefined;
    try viewFor(card, &view);
    return question_ui.composePanelText(alloc, view.panel, cols, max_rows);
}

/// The rows the panel needs for `card`, never more than `max_rows`.
pub fn rowsForLayout(
    alloc: Allocator,
    card: *const wait_card.WaitCardPrompt,
    cols: u16,
    max_rows: u16,
) !u16 {
    var view: View = undefined;
    try viewFor(card, &view);
    return question_ui.panelRowsForLayout(alloc, view.panel, cols, max_rows);
}

/// `<reason>. What should fx do?`, with one period between the two, whatever
/// the reason ends with. `buf` is used when the reason fits; a reason that
/// does not fit in `buf` shows the question alone.
fn composeTitle(buf: []u8, reason: []const u8) []const u8 {
    var end = reason.len;
    while (end > 0) : (end -= 1) {
        switch (reason[end - 1]) {
            '.', ' ', '\t', '\r', '\n' => {},
            else => break,
        }
    }
    if (end == 0) return "What should fx do?";
    return std.mem.print(buf, "{s}{s}", .{ reason[0..end], title_suffix }) catch "What should fx do?";
}

test "wait card: the question panel draws the heading, the choices and the asker" {
    const alloc = std.testing.allocator;
    var card: wait_card.WaitCardPrompt = .{};
    card.kind = .rejected;
    card.name_len = 6;
    @memcpy(card.name[0..6], "signer");
    const reason = "The provider rejected this request";
    card.reason_len = reason.len;
    @memcpy(card.reason[0..reason.len], reason);
    const text = try composePanelText(alloc, &card, 80, 20);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "The provider rejected this request. What should fx do?") != null);
    try std.testing.expect(std.mem.find(u8, text, "1) Retry") != null);
    try std.testing.expect(std.mem.find(u8, text, "4) Open signer's screen") != null);

    // A name with a control byte shows as visible text, never as an escape the
    // terminal acts on.
    var hostile: wait_card.WaitCardPrompt = .{};
    hostile.kind = .rejected;
    const name = "evil\x1b[2Jname";
    hostile.name_len = name.len;
    @memcpy(hostile.name[0..name.len], name);
    const hostile_reason = "refused";
    hostile.reason_len = hostile_reason.len;
    @memcpy(hostile.reason[0..hostile_reason.len], hostile_reason);
    const safe = try composePanelText(alloc, &hostile, 80, 20);
    defer alloc.free(safe);
    try std.testing.expect(std.mem.find(u8, safe, "evil") != null);
    try std.testing.expect(std.mem.find(u8, safe, "\\x1b[2J") != null);
}

fn composeAndFreePanel(alloc: Allocator, card: *const wait_card.WaitCardPrompt) !void {
    const text = try composePanelText(alloc, card, 80, 20);
    alloc.free(text);
}

test "wait card panel rows that run out of memory while they grow are freed" {
    const testing_allocator = @import("../../core/shared/testing_allocator.zig");
    var card: wait_card.WaitCardPrompt = .{};
    card.kind = .sign_in;
    card.name_len = 6;
    @memcpy(card.name[0..6], "signer");
    card.reason_len = 15;
    @memcpy(card.reason[0..15], "Sign-in expired");
    card.detail_len = 10;
    @memcpy(card.detail[0..10], "waiting 1s");
    // The panel's text writer reports a failed allocation as WriteFailed,
    // which `checkAllAllocationFailures` does not take, so each allocation
    // fails in turn here, and the leak check after the test finds a row that
    // is not freed.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        composeAndFreePanel(failing.allocator(), &card) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => {},
            else => return err,
        };
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(fail_index > 0);
}

test "wait card title: one period between the reason and the question" {
    var buf: [title_max_bytes]u8 = undefined;
    const cases = [_]struct { reason: []const u8, want: []const u8 }{
        .{ .reason = "The provider rejected this request", .want = "The provider rejected this request. What should fx do?" },
        .{ .reason = "The provider rejected this request.", .want = "The provider rejected this request. What should fx do?" },
        .{ .reason = "The provider rejected this request...", .want = "The provider rejected this request. What should fx do?" },
        .{ .reason = "Not sent: failed.", .want = "Not sent: failed. What should fx do?" },
        .{ .reason = "Sign-in expired", .want = "Sign-in expired. What should fx do?" },
        .{ .reason = "  ", .want = "What should fx do?" },
        .{ .reason = "", .want = "What should fx do?" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.want, composeTitle(&buf, case.reason));
    }
}

test "wait card panel: a sign-in description keeps the longest terminal-safe detail" {
    const alloc = std.testing.allocator;
    var card: wait_card.WaitCardPrompt = .{};
    // A hostile sign-in detail whose visible form is longer than the old
    // 384-byte buffer, with the countdown at its end.
    var status = testCardStatus(.sign_in, "Sign-in \u{b7} ", "");
    const tail = "waiting 9s \u{b7} next try in 3m 00s";
    const controls = status.text.bytes.len - status.text.len - tail.len;
    @memset(status.text.bytes[status.text.len..][0..controls], '\x01');
    status.text.len += @intCast(controls);
    @memcpy(status.text.bytes[status.text.len..][0..tail.len], tail);
    status.text.len += @intCast(tail.len);
    try std.testing.expect(card.sync(1, status, "signer"));
    try std.testing.expect(card.detailText().len > 90);
    try std.testing.expect(card.detailText().len < wait_card.detail_max_bytes);

    var view: View = undefined;
    try viewFor(&card, &view);
    var expected_buf: [description_max_bytes]u8 = undefined;
    const expected = text_utils.writeTerminalSafePrefix(&expected_buf, card.detailText());
    try std.testing.expectEqual(expected.len, view.description_len);
    try std.testing.expectEqualStrings(expected, view.description_buf[0..view.description_len]);
    try std.testing.expect(std.mem.find(u8, view.description_buf[0..view.description_len], tail) != null);

    // The panel draws the countdown rather than cutting it off.
    const text = try composePanelText(alloc, &card, 153, 34);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, tail) != null);

    // The buffer holds the longest possible detail: every detail byte is a
    // control that expands to four visible bytes.
    var worst: wait_card.WaitCardPrompt = .{ .kind = .sign_in };
    worst.detail_len = wait_card.detail_max_bytes;
    @memset(worst.detail[0..worst.detail_len], '\x1b');
    try viewFor(&worst, &view);
    try std.testing.expectEqual(description_max_bytes, view.description_len);
    try std.testing.expectEqual(@as(usize, wait_card.detail_max_bytes * 4), view.description_len);
}

const test_types = @import("../../core/shared/types.zig");

fn testCardStatus(
    need: @FieldType(test_types.RouteRecoveryStatus, "need"),
    text: []const u8,
    model_missing: []const u8,
) test_types.RouteRecoveryStatus {
    var status: test_types.RouteRecoveryStatus = .{ .kind = .need_user, .need = need };
    const len = @min(text.len, status.text.bytes.len);
    @memcpy(status.text.bytes[0..len], text[0..len]);
    status.text.len = @intCast(len);
    const missing_len = @min(model_missing.len, status.model_missing.bytes.len);
    @memcpy(status.model_missing.bytes[0..missing_len], model_missing[0..missing_len]);
    status.model_missing.len = @intCast(missing_len);
    return status;
}

const CardFixture = struct {
    name: []const u8,
    status: test_types.RouteRecoveryStatus,
};

/// One card of each kind: the text the status line shows and, for a missing
/// model, the requested model ID.
fn testCardFixtures() [8]CardFixture {
    return .{
        .{ .name = "watch-build-queue", .status = testCardStatus(.rejected, "The provider rejected this request \u{b7} press Esc", "") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.rejected, "The provider rejected this request \u{b7} press Esc", "google/gemini-4-neon-unknown") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.sign_in, "Sign-in expired \u{b7} waiting 0s \u{b7} next try in 3m 00s", "") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.quota, "Out of credits", "") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.daily_limit, "Usage limit reached \u{b7} resets in 1 h 30 min", "") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.too_long, "Still too long after compacting \u{b7} press Esc and shorten your message", "") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.content_filter, "Blocked by the content filter \u{b7} press Esc and rephrase", "") },
        .{ .name = "watch-build-queue", .status = testCardStatus(.rejected, "Not sent: network down \u{b7} Enter to send again, \u{2191} to edit, Esc to stop", "") },
    };
}

/// Asserts the panel rows of `card` obey the drawing laws at `cols` and
/// `max_rows`, and returns the joined plain grid text for the row's text
/// checks. The caller frees it.
fn checkPanelLaws(
    alloc: std.mem.Allocator,
    card: *const wait_card.WaitCardPrompt,
    cols: u16,
    max_rows: u16,
    title_required: bool,
) ![]u8 {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const display_width = @import("../../core/shared/display_width.zig");
    const rows = try rowsForLayout(alloc, card, cols, max_rows);
    try std.testing.expect(rows >= 1 and rows <= @max(max_rows, 1));
    const text = try composePanelText(alloc, card, cols, rows);
    defer alloc.free(text);

    var joined: std.ArrayList(u8) = .empty;
    errdefer joined.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (count > 0 and count == rows) break;
        count += 1;
        errdefer std.debug.print("cols={d} rows={d} line {d}: {f}\n", .{ cols, rows, count, std.zig.fmtString(line) });
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        var grid = try vt_emulator.Grid.init(alloc, cols, 1);
        defer grid.deinit();
        try grid.feed(line);
        var drawn: std.ArrayList(u8) = .empty;
        defer drawn.deinit(alloc);
        try grid.rowTextTrimmed(1, &drawn);
        try std.testing.expect(std.unicode.utf8ValidateSlice(drawn.items));
        var col: u16 = 1;
        while (col <= cols) : (col += 1) {
            const code = grid.cellAt(1, col).?.codepoint;
            try std.testing.expect(code >= 0x20 or code == 0);
        }
        if (joined.items.len > 0) try joined.append(alloc, '\n');
        try joined.appendSlice(alloc, drawn.items);
    }
    try std.testing.expectEqual(rows, @as(u16, @intCast(count)));
    try std.testing.expect(std.mem.count(u8, joined.items, ".. What should fx do?") == 0);
    // The title wraps at narrow widths, so count the question across the row
    // breaks: every kind draws exactly one.
    const flat = try alloc.alloc(u8, joined.items.len);
    defer alloc.free(flat);
    var flat_len: usize = 0;
    var last_space = false;
    for (joined.items) |byte| {
        const space = byte == '\n' or byte == ' ';
        if (space) {
            if (!last_space) {
                flat[flat_len] = ' ';
                flat_len += 1;
            }
        } else {
            flat[flat_len] = byte;
            flat_len += 1;
        }
        last_space = space;
    }
    const question_count = std.mem.count(u8, flat[0..flat_len], "What should fx do?");
    if (title_required) {
        try std.testing.expectEqual(@as(usize, 1), question_count);
    } else {
        try std.testing.expect(question_count <= 1);
    }
    return joined.toOwnedSlice(alloc);
}

test "wait card panel: every kind at several terminal sizes stays inside the terminal and keeps safe text" {
    const alloc = std.testing.allocator;
    const sizes = [_]struct { cols: u16, max_rows: u16 }{
        .{ .cols = 153, .max_rows = 34 },
        .{ .cols = 80, .max_rows = 34 },
        .{ .cols = 40, .max_rows = 34 },
        .{ .cols = 60, .max_rows = 7 },
    };
    for (testCardFixtures(), 0..) |fixture, index| {
        var card: wait_card.WaitCardPrompt = .{};
        try std.testing.expect(card.sync(1, fixture.status, fixture.name));
        for (sizes) |size| {
            const narrow = size.cols == 40 or size.max_rows == 7;
            if (narrow and index != 0 and index != 1) continue;
            const text = try checkPanelLaws(alloc, &card, size.cols, size.max_rows, true);
            defer alloc.free(text);
            try std.testing.expect(std.mem.find(u8, text, fixture.name) != null);
        }
    }
}

test "wait card panel: long, multi-byte, and hostile names and model IDs stay safe" {
    const alloc = std.testing.allocator;
    var long_name: [64]u8 = @splat('n');
    var long_model: [85 * 3]u8 = undefined;
    for (0..85) |index| @memcpy(long_model[index * 3 ..][0..3], "日");
    var multi_name: [30 * 3]u8 = undefined;
    for (0..30) |index| @memcpy(multi_name[index * 3 ..][0..3], "日");
    const escapes = [_]struct { name: []const u8, model: []const u8 }{
        .{ .name = "evil\x1b[2Jname\nEND", .model = "plain-model" },
        .{ .name = "plain-model", .model = "evil\x1b[31mModel\nX" },
        .{ .name = "模型名前-é", .model = "模型名前-é" },
        .{ .name = long_name[0..], .model = long_model[0..] },
        .{ .name = multi_name[0..], .model = "provider/model." },
        .{ .name = "evil'name.", .model = "provider/model." },
    };
    for (escapes) |case| {
        var card: wait_card.WaitCardPrompt = .{};
        const status = testCardStatus(.rejected, "The provider rejected this request \u{b7} press Esc", case.model);
        try std.testing.expect(card.sync(1, status, case.name));
        for ([_]struct { cols: u16, max_rows: u16 }{ .{ .cols = 153, .max_rows = 34 }, .{ .cols = 80, .max_rows = 34 }, .{ .cols = 40, .max_rows = 34 }, .{ .cols = 60, .max_rows = 7 } }) |size| {
            const text = try checkPanelLaws(alloc, &card, size.cols, size.max_rows, false);
            defer alloc.free(text);
            // A valid multi-byte character is drawn whole, never as a byte escape.
            if (std.mem.find(u8, case.model, "日") != null) {
                try std.testing.expect(std.mem.find(u8, text, "日") != null);
                try std.testing.expect(std.mem.find(u8, text, "\\xe6") == null);
                try std.testing.expect(std.mem.find(u8, text, "\\xe5") == null);
            }
            if (std.mem.find(u8, case.name, "日") != null) {
                try std.testing.expect(std.mem.find(u8, text, "日") != null);
                try std.testing.expect(std.mem.find(u8, text, "\\xe5") == null);
                try std.testing.expect(std.mem.find(u8, text, "\\x97") == null);
            }
            if (std.mem.find(u8, case.name, "é") != null) {
                try std.testing.expect(std.mem.find(u8, text, "é") != null);
                try std.testing.expect(std.mem.find(u8, text, "\\xc3") == null);
            }
            if (std.mem.find(u8, case.name, "\x1b") != null or std.mem.find(u8, case.model, "\x1b") != null) {
                try std.testing.expect(std.mem.find(u8, text, "\\x1b") != null);
            }
        }
    }
    // A reason that already ends in a period keeps exactly one in the title.
    var dotted: wait_card.WaitCardPrompt = .{};
    try std.testing.expect(dotted.sync(1, testCardStatus(.rejected, "The provider rejected this request. \u{b7} press Esc", ""), "worker"));
    const text = try composePanelText(alloc, &dotted, 80, 20);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "The provider rejected this request. What should fx do?") != null);
    try std.testing.expect(std.mem.find(u8, text, "..") == null);
}

test "wait card panel fuzz: random names, IDs, kinds, and sizes obey the drawing laws" {
    const alloc = std.testing.allocator;
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const display_width = @import("../../core/shared/display_width.zig");
    var prng = std.Random.DefaultPrng.init(20261228);
    const random = prng.random();
    const chunks = [_][]const u8{
        "a",      "Z",        " ",         "q",        "'",    ".",   "\"", "\\", "0",  "9",
        "\u{e9}", "\u{65e5}", "\u{1f600}", "\u{0301}", "\x1b", "[2J", "\n", "\r", "\t", "\xff",
        "\xc3",
    };
    var chunk_buf: [300]u8 = undefined;
    const needs = [_]@FieldType(test_types.RouteRecoveryStatus, "need"){ .sign_in, .quota, .daily_limit, .rejected, .too_long, .content_filter };
    const reasons = [_][]const u8{
        "The provider rejected this request",
        "Sign-in expired",
        "Out of credits",
        "Usage limit reached",
        "Still too long after compacting",
        "Blocked by the content filter",
        "Not sent: network down",
    };
    for (0..120) |iteration| {
        var len: usize = 0;
        const want_len = random.intRangeAtMost(usize, 0, 160);
        while (len < want_len) {
            const chunk = chunks[random.uintLessThan(usize, chunks.len)];
            if (len + chunk.len > chunk_buf.len) break;
            @memcpy(chunk_buf[len..][0..chunk.len], chunk);
            len += chunk.len;
        }
        const raw = chunk_buf[0..len];
        const name_len = random.intRangeAtMost(usize, 0, len);
        const name = raw[0..name_len];
        const id_len = random.intRangeAtMost(usize, 0, len);
        const model_id = raw[0..id_len];
        const need = needs[random.uintLessThan(usize, needs.len)];
        const need_name = if (need) |value| @tagName(value) else "null";
        const reason = reasons[random.uintLessThan(usize, reasons.len)];
        const missing = need == .rejected and random.boolean();
        var reason_buf: [320]u8 = undefined;
        const reason_text = try std.mem.print(&reason_buf, "{s}{s}", .{ reason, switch (random.intRangeAtMost(usize, 0, 3)) {
            1 => ".",
            2 => "..",
            3 => "...",
            else => "",
        } });
        const status = testCardStatus(
            need,
            if (need == .sign_in) "Sign-in expired \u{b7} waiting 3s \u{b7} next try in 2m 57s" else reason_text,
            if (missing) model_id else "",
        );
        var card: wait_card.WaitCardPrompt = .{};
        _ = card.sync(iteration + 1, status, name);
        const cols: u16 = @intCast(random.intRangeAtMost(usize, 20, 180));
        const terminal_rows: u16 = @intCast(random.intRangeAtMost(usize, 6, 60));
        const budget = question_ui.questionPanelRowBudget(terminal_rows, 0);
        const rows = try rowsForLayout(alloc, &card, cols, budget);
        try std.testing.expect(rows >= 1 and rows <= budget);
        errdefer std.debug.print("iter {d}: need={s} cols={d} terminal_rows={d} budget={d} name={f} id={f}\n", .{
            iteration, need_name, cols, terminal_rows, budget, std.zig.fmtString(name), std.zig.fmtString(model_id),
        });
        const text = try composePanelText(alloc, &card, cols, rows);
        defer alloc.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            if (count >= rows) break;
            count += 1;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expect(std.unicode.utf8ValidateSlice(line));
            var grid = try vt_emulator.Grid.init(alloc, cols, 1);
            defer grid.deinit();
            try grid.feed(line);
            var drawn: std.ArrayList(u8) = .empty;
            defer drawn.deinit(alloc);
            try grid.rowTextTrimmed(1, &drawn);
            try std.testing.expect(std.unicode.utf8ValidateSlice(drawn.items));
            var col: u16 = 1;
            while (col <= cols) : (col += 1) {
                const code = grid.cellAt(1, col).?.codepoint;
                try std.testing.expect(code >= 0x20 or code == 0);
            }
        }
        try std.testing.expectEqual(rows, @as(u16, @intCast(count)));
        var title_reason_buf: [reason_max_bytes]u8 = undefined;
        var title_buf: [title_max_bytes]u8 = undefined;
        const title = composeTitle(&title_buf, card.titleReason(&title_reason_buf));
        try std.testing.expect(std.mem.endsWith(u8, title, ". What should fx do?") or std.mem.eql(u8, title, "What should fx do?"));
        try std.testing.expect(std.mem.find(u8, title, ".. What should fx do?") == null);
    }
}
