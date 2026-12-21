//! The person's own unsent text in the composer, as one string: what the
//! draft file keeps (`src/core/session/draft_saver.zig`). The box can hold a
//! menu's query or a recalled prompt instead, with the person's text set
//! aside behind it, so this reads the parts that are the person's. Pure: no
//! I/O and no state of its own.

const std = @import("std");
const entity_spans = @import("../shared/entity_spans.zig");
const composer_history = @import("composer_history.zig");
const composer_stash = @import("composer_stash.zig");
const editor_state = @import("editor_state.zig");
const pasted_blocks = @import("pasted_blocks.zig");

const Allocator = std.mem.Allocator;

/// What goes between two drafts that become one, as when a kept draft comes
/// back after text typed meanwhile.
pub const separator = "\n\n";

/// A borrowed view of a draft's expanded text and the byte ranges in it that
/// came from collapsed pasted blocks.
const DraftView = struct {
    text: []const u8,
    pastes: []const entity_spans.ByteRange = &.{},
};

/// An owned draft: the expanded text and the sorted, non-overlapping byte
/// ranges in `text` that came from collapsed pasted blocks.
pub const Draft = struct {
    text: []u8,
    pastes: []entity_spans.ByteRange,

    pub fn view(self: Draft) DraftView {
        return .{ .text = self.text, .pastes = self.pastes };
    }

    pub fn deinit(self: Draft, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.pastes);
    }
};

/// One composer's parts: the box, or a draft a menu set aside.
pub const Composer = struct {
    edit: *const editor_state.State,
    pasted: []const pasted_blocks.PastedBlock,
    /// Set while history browsing shows an entry in this composer.
    browsing: ?Browsing = null,
};

const Browsing = struct {
    /// The draft browsing set aside behind the entry.
    set_aside: ?composer_history.EntryView,
    /// Whether the person changed the entry, which makes it a prompt being
    /// written (`composer_history.State.recallEdited`).
    recall_edited: bool,
};

/// Where the person's text is now.
pub const Holder = union(enum) {
    /// A menu uses the box as its query and set nothing aside, as the box
    /// was empty when it opened.
    empty,
    /// The box itself.
    box: Composer,
    /// The draft a menu set aside while it borrows the box; `menu` tells the
    /// menus that set drafts aside apart.
    set_aside: SetAside,

    pub const SetAside = struct {
        menu: u8,
        composer: Composer,
    };
};

/// `SetAside.menu` of the drafts the agents runtime keeps, past the input
/// runtime's own menus (`Runtime.ownDraft`): the one the agent list set
/// aside, and the one a screen keeps while another agent is on screen.
pub const agent_list_menu: u8 = 0xfe;
pub const hidden_screen_menu: u8 = 0xff;

/// The person's parts of a draft that a menu or a screen set aside.
pub fn stashed(draft: *const composer_stash.State) Composer {
    return .{
        .edit = &draft.edit,
        .pasted = draft.entities.pasted_blocks.items,
        .browsing = if (draft.history_nav.index != null) .{
            .set_aside = draft.history_nav.draftView(),
            .recall_edited = draft.history_nav.recallEdited(draft.edit.text_revision),
        } else null,
    };
}

/// Whether the box itself holds the person's text, so a kept draft can come
/// back into it.
pub fn boxIsOwn(holder: Holder) bool {
    return switch (holder) {
        .box => |box| box.browsing == null,
        .empty, .set_aside => false,
    };
}

/// The person's text, with pasted blocks in full and their byte ranges
/// recorded. A recalled prompt that the person edited follows the draft
/// browsing set aside, so neither is lost. Caller owns the result (`deinit`).
pub fn read(alloc: Allocator, holder: Holder) !Draft {
    return switch (holder) {
        .empty => .{ .text = try alloc.dupe(u8, ""), .pastes = &.{} },
        .box => |box| composerDraft(alloc, box),
        .set_aside => |set_aside| composerDraft(alloc, set_aside.composer),
    };
}

/// A number that changes whenever `read` can, so a caller expands the text
/// only after a change.
pub fn revision(holder: Holder) u64 {
    const Key = struct { tag: u8, menu: u8, text_revision: u64, pasted_len: usize, browsing: bool, recall_edited: bool, set_aside_pasted_len: usize };
    var key: Key = .{ .tag = @backingInt(holder), .menu = 0, .text_revision = 0, .pasted_len = 0, .browsing = false, .recall_edited = false, .set_aside_pasted_len = 0 };
    const composer: Composer = switch (holder) {
        .empty => return std.hash.Wyhash.hash(0, std.mem.asBytes(&key)),
        .box => |box| box,
        .set_aside => |set_aside| blk: {
            key.menu = set_aside.menu;
            break :blk set_aside.composer;
        },
    };
    key.text_revision = composer.edit.text_revision;
    key.pasted_len = composer.pasted.len;
    if (composer.browsing) |browsing| {
        key.browsing = true;
        key.recall_edited = browsing.recall_edited;
        if (browsing.set_aside) |view| key.set_aside_pasted_len = view.pasted_blocks.len;
    }
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
}

/// `first` then `second` as one draft, with `separator` between them when
/// both hold text, shifting `second`'s paste ranges past `first` and
/// `separator`. Caller owns the result (`deinit`).
pub fn join(alloc: Allocator, first: DraftView, second: DraftView) !Draft {
    if (first.text.len == 0) {
        const joined_text = try alloc.dupe(u8, second.text);
        errdefer alloc.free(joined_text);
        const joined_pastes: []entity_spans.ByteRange = if (second.text.len > 0)
            try alloc.dupe(entity_spans.ByteRange, second.pastes)
        else
            &.{};
        return .{ .text = joined_text, .pastes = joined_pastes };
    }
    if (second.text.len == 0) {
        const joined_text = try alloc.dupe(u8, first.text);
        errdefer alloc.free(joined_text);
        const joined_pastes = try alloc.dupe(entity_spans.ByteRange, first.pastes);
        return .{ .text = joined_text, .pastes = joined_pastes };
    }
    const joined_text = try std.mem.concat(alloc, u8, &.{ first.text, separator, second.text });
    errdefer alloc.free(joined_text);
    const total_pastes = try std.math.add(usize, first.pastes.len, second.pastes.len);
    const joined_pastes = try alloc.alloc(entity_spans.ByteRange, total_pastes);
    @memcpy(joined_pastes[0..first.pastes.len], first.pastes);
    const shift = first.text.len + separator.len;
    for (second.pastes, 0..) |range, index| {
        joined_pastes[first.pastes.len + index] = .{
            .start = range.start + shift,
            .end = range.end + shift,
        };
    }
    return .{ .text = joined_text, .pastes = joined_pastes };
}

fn composerDraft(alloc: Allocator, composer: Composer) !Draft {
    const browsing = composer.browsing orelse return expandedCopy(alloc, composer.edit.input.items, composer.pasted);
    const set_aside = if (browsing.set_aside) |view|
        try expandedCopy(alloc, view.text, view.pasted_blocks)
    else
        Draft{ .text = try alloc.dupe(u8, ""), .pastes = &.{} };
    if (!browsing.recall_edited) return set_aside;
    defer set_aside.deinit(alloc);
    const recalled = try expandedCopy(alloc, composer.edit.input.items, composer.pasted);
    defer recalled.deinit(alloc);
    return join(alloc, set_aside.view(), recalled.view());
}

fn expandedCopy(alloc: Allocator, raw: []const u8, blocks: []const pasted_blocks.PastedBlock) !Draft {
    const expanded = try pasted_blocks.expandWithRanges(alloc, raw, blocks);
    return .{ .text = expanded.text, .pastes = expanded.pastes };
}

const testing = std.testing;

fn editWith(text_value: []const u8) !editor_state.State {
    var edit: editor_state.State = .{};
    try edit.setText(testing.allocator, text_value);
    return edit;
}

fn expectDraft(expected: []const u8, expected_pastes: []const entity_spans.ByteRange, holder: Holder) !void {
    const got = try read(testing.allocator, holder);
    defer got.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, got.text);
    try testing.expectEqualSlices(entity_spans.ByteRange, expected_pastes, got.pastes);
}

fn expectText(expected: []const u8, holder: Holder) !void {
    try expectDraft(expected, &.{}, holder);
}

fn entryView(text_value: []const u8) composer_history.EntryView {
    return .{ .text = text_value, .pasted_blocks = &.{}, .images = &.{}, .image_tokens = &.{}, .skill_tokens = &.{} };
}

test "the box's text is the person's draft, and a menu's query never is" {
    var box = try editWith("my plan");
    defer box.deinit(testing.allocator);
    try expectText("my plan", .{ .box = .{ .edit = &box, .pasted = &.{} } });
    try testing.expect(boxIsOwn(.{ .box = .{ .edit = &box, .pasted = &.{} } }));

    // A menu over a draft: the draft it set aside counts, the query does not.
    var set_aside = try editWith("draft behind help");
    defer set_aside.deinit(testing.allocator);
    const behind_menu: Holder = .{ .set_aside = .{ .menu = 3, .composer = .{ .edit = &set_aside, .pasted = &.{} } } };
    try expectText("draft behind help", behind_menu);
    try testing.expect(!boxIsOwn(behind_menu));
    // A menu over an empty box: no draft, so a typed command such as `/help` is not kept.
    try expectText("", .empty);
    try testing.expect(!boxIsOwn(.empty));
}

test "a browsed history entry is not the draft until the person edits it, and then both are kept" {
    var box = try editWith("old prompt");
    defer box.deinit(testing.allocator);
    const recalled = box.text_revision;
    var holder: Holder = .{ .box = .{ .edit = &box, .pasted = &.{}, .browsing = .{ .set_aside = entryView("typed before Up"), .recall_edited = false } } };
    try expectText("typed before Up", holder);
    try testing.expect(!boxIsOwn(holder));
    const browsed_revision = revision(holder);

    try box.insertSlice(testing.allocator, " v2");
    try testing.expect(box.text_revision != recalled);
    holder.box.browsing.?.recall_edited = true;
    try expectText("typed before Up" ++ separator ++ "old prompt v2", holder);
    try testing.expect(revision(holder) != browsed_revision);

    // With nothing typed before Up, the edited entry alone is the draft.
    holder.box.browsing.?.set_aside = entryView("");
    try expectText("old prompt v2", holder);
}

test "a pasted block counts in full and records its range in the expanded text" {
    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try pasted_blocks.formatPlaceholder(&placeholder_buf, 1, 2);
    const raw = try std.mem.concat(testing.allocator, u8, &.{ "see ", placeholder, " now" });
    defer testing.allocator.free(raw);
    var box = try editWith(raw);
    defer box.deinit(testing.allocator);
    var block_text = "line one\nline two".*;
    const blocks = [_]pasted_blocks.PastedBlock{.{ .id = 1, .text = &block_text, .line_count = 2, .span = .{ .raw_start = 4, .raw_end = 4 + placeholder.len } }};
    try expectDraft("see line one\nline two now", &.{.{ .start = 4, .end = 4 + block_text.len }}, .{ .box = .{ .edit = &box, .pasted = &blocks } });
}

test "joining a set-aside draft and an edited recalled prompt shifts the recalled paste ranges" {
    const p1 = "[Pasted text #1, 1 line]";
    const p2 = "[Pasted text #2, 2 lines]";
    var set_aside_text = "first paste".*;
    const set_aside_blocks = [_]pasted_blocks.PastedBlock{.{
        .id = 1,
        .text = &set_aside_text,
        .line_count = 1,
        .span = .{ .raw_start = 2, .raw_end = 2 + p1.len },
    }};
    var recalled_text = "second\npaste".*;
    const recalled_blocks = [_]pasted_blocks.PastedBlock{.{
        .id = 2,
        .text = &recalled_text,
        .line_count = 2,
        .span = .{ .raw_start = 3, .raw_end = 3 + p2.len },
    }};
    var box = try editWith("re " ++ p2 ++ "!");
    defer box.deinit(testing.allocator);
    const holder: Holder = .{ .box = .{
        .edit = &box,
        .pasted = &recalled_blocks,
        .browsing = .{
            .set_aside = .{
                .text = "a " ++ p1,
                .pasted_blocks = &set_aside_blocks,
                .images = &.{},
                .image_tokens = &.{},
                .skill_tokens = &.{},
            },
            .recall_edited = true,
        },
    } };
    const expected = "a first paste\n\nre second\npaste!";
    const second_start = ("a first paste\n\nre ").len;
    try expectDraft(expected, &.{
        .{ .start = 2, .end = 2 + set_aside_text.len },
        .{ .start = second_start, .end = second_start + recalled_text.len },
    }, holder);
}

test "the revision changes with the text and with where the draft is, and only then" {
    var box = try editWith("abc");
    defer box.deinit(testing.allocator);
    const in_box: Holder = .{ .box = .{ .edit = &box, .pasted = &.{} } };
    const first = revision(in_box);
    try testing.expectEqual(first, revision(in_box));
    try box.insertSlice(testing.allocator, "d");
    try testing.expect(revision(in_box) != first);
    const set_aside: Holder = .{ .set_aside = .{ .menu = 1, .composer = .{ .edit = &box, .pasted = &.{} } } };
    const other_menu: Holder = .{ .set_aside = .{ .menu = 2, .composer = .{ .edit = &box, .pasted = &.{} } } };
    try testing.expect(revision(set_aside) != revision(in_box));
    try testing.expect(revision(set_aside) != revision(other_menu));
    try testing.expect(revision(.empty) != revision(in_box));
}

test "join keeps both drafts and shifts the second draft's paste ranges" {
    const both = try join(
        testing.allocator,
        .{ .text = "first", .pastes = &.{.{ .start = 1, .end = 5 }} },
        .{ .text = "second", .pastes = &.{.{ .start = 0, .end = 6 }} },
    );
    defer both.deinit(testing.allocator);
    try testing.expectEqualStrings("first\n\nsecond", both.text);
    try testing.expectEqualSlices(entity_spans.ByteRange, &.{
        .{ .start = 1, .end = 5 },
        .{ .start = 7, .end = 13 },
    }, both.pastes);

    const lone = try join(
        testing.allocator,
        .{ .text = "" },
        .{ .text = "second", .pastes = &.{.{ .start = 0, .end = 6 }} },
    );
    defer lone.deinit(testing.allocator);
    try testing.expectEqualStrings("second", lone.text);
    try testing.expectEqualSlices(entity_spans.ByteRange, &.{.{ .start = 0, .end = 6 }}, lone.pastes);
}
