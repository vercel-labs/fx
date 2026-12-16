//! The person's own unsent text in the composer, as one string: what the
//! draft file keeps (`src/core/session/draft_saver.zig`). The box can hold a
//! menu's query or a recalled prompt instead, with the person's text set
//! aside behind it, so this reads the parts that are the person's. Pure: no
//! I/O and no state of its own.

const std = @import("std");
const composer_history = @import("composer_history.zig");
const editor_state = @import("editor_state.zig");
const pasted_blocks = @import("pasted_blocks.zig");
const registered_entities = @import("registered_entities.zig");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");

const Allocator = std.mem.Allocator;

/// What goes between two drafts that become one, as when a kept draft comes
/// back after text typed meanwhile.
pub const separator = "\n\n";

/// One composer's parts: the box, or a draft a menu set aside.
pub const Composer = struct {
    edit: *const editor_state.State,
    pasted: []const pasted_blocks.PastedBlock,
    /// The subagent mentions picked in this composer's text.
    agent_tokens: []const registered_entities.AgentTokenSpan = &.{},
    /// Set while history browsing shows an entry in this composer.
    browsing: ?Browsing = null,
};

pub const Browsing = struct {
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

/// Whether the box itself holds the person's text, so a kept draft can come
/// back into it.
pub fn boxIsOwn(holder: Holder) bool {
    return switch (holder) {
        .box => |box| box.browsing == null,
        .empty, .set_aside => false,
    };
}

/// The person's text, with pasted blocks in full. A recalled prompt that
/// the person edited follows the draft browsing set aside, so neither is
/// lost. Caller owns the result.
pub fn text(alloc: Allocator, holder: Holder) ![]u8 {
    return switch (holder) {
        .empty => alloc.dupe(u8, ""),
        .box => |box| composerText(alloc, box),
        .set_aside => |set_aside| composerText(alloc, set_aside.composer),
    };
}

/// The subagent mentions picked in conversation `origin` in the person's
/// text, each at its place in `own_text`, which `text` gave for `holder`:
/// the box's, or those of a draft a menu or history browsing set aside, so
/// a mention keeps the agent it names while the text waits behind a menu or
/// a recalled prompt. A mention whose text no longer reads `@name` there is
/// left out. Borrows the holder's strings.
pub fn mentions(
    holder: Holder,
    own_text: []const u8,
    origin: []const u8,
    out: *[agent_mentions.max_refs_per_prompt]agent_mentions.AgentRef,
) []const agent_mentions.AgentRef {
    var placed: Placed = .{ .out = out, .own_text = own_text, .origin = origin };
    switch (holder) {
        .empty => {},
        .box => |box| placed.composer(box),
        .set_aside => |set_aside| placed.composer(set_aside.composer),
    }
    return out[0..placed.count];
}

/// Collects mentions at their places in the own text, as `composerText`
/// joins its parts.
const Placed = struct {
    out: *[agent_mentions.max_refs_per_prompt]agent_mentions.AgentRef,
    own_text: []const u8,
    origin: []const u8,
    count: usize = 0,

    fn composer(self: *Placed, part: Composer) void {
        const browsing = part.browsing orelse return self.add(part.agent_tokens, part.edit.input.items, part.pasted, 0);
        var first_len: usize = 0;
        if (browsing.set_aside) |view| {
            self.add(view.agent_tokens, view.text, view.pasted_blocks, 0);
            first_len = expandedLen(view.text, view.pasted_blocks);
        }
        if (!browsing.recall_edited) return;
        const recalled_len = expandedLen(part.edit.input.items, part.pasted);
        // `join` puts the separator between the two only when both hold text.
        const base = if (first_len > 0 and recalled_len > 0) first_len + separator.len else first_len;
        self.add(part.agent_tokens, part.edit.input.items, part.pasted, base);
    }

    fn add(self: *Placed, tokens: []const registered_entities.AgentTokenSpan, raw: []const u8, blocks: []const pasted_blocks.PastedBlock, base: usize) void {
        var found_storage: [agent_mentions.max_refs_per_prompt]agent_mentions.AgentRef = undefined;
        for (registered_entities.agentRefsIn(tokens, raw, self.origin, &found_storage)) |found| {
            if (self.count == self.out.len) return;
            var moved = found;
            const expanded = pasted_blocks.projectOffsetThroughExpansion(raw, blocks, found.at) orelse continue;
            moved.at = std.math.add(usize, base, expanded) catch continue;
            if (!moved.readsIn(self.own_text)) continue;
            self.out[self.count] = moved;
            self.count += 1;
        }
    }
};

fn expandedLen(raw: []const u8, blocks: []const pasted_blocks.PastedBlock) usize {
    return pasted_blocks.projectOffsetThroughExpansion(raw, blocks, raw.len) orelse raw.len;
}

/// A number that changes whenever `text` can, so a caller expands the text
/// only after a change.
pub fn revision(holder: Holder) u64 {
    const Key = struct { tag: u8, menu: u8, text_revision: u64, browsing: bool, recall_edited: bool };
    var key: Key = .{ .tag = @backingInt(holder), .menu = 0, .text_revision = 0, .browsing = false, .recall_edited = false };
    const composer: Composer = switch (holder) {
        .empty => return std.hash.Wyhash.hash(0, std.mem.asBytes(&key)),
        .box => |box| box,
        .set_aside => |set_aside| blk: {
            key.menu = set_aside.menu;
            break :blk set_aside.composer;
        },
    };
    key.text_revision = composer.edit.text_revision;
    if (composer.browsing) |browsing| {
        key.browsing = true;
        key.recall_edited = browsing.recall_edited;
    }
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
}

/// `first` then `second` as one draft, with `separator` between them when
/// both hold text. Caller owns the result.
pub fn join(alloc: Allocator, first: []const u8, second: []const u8) ![]u8 {
    if (first.len == 0) return alloc.dupe(u8, second);
    if (second.len == 0) return alloc.dupe(u8, first);
    return std.mem.concat(alloc, u8, &.{ first, separator, second });
}

fn composerText(alloc: Allocator, composer: Composer) ![]u8 {
    const browsing = composer.browsing orelse return expandedCopy(alloc, composer.edit.input.items, composer.pasted);
    const set_aside = if (browsing.set_aside) |view|
        try expandedCopy(alloc, view.text, view.pasted_blocks)
    else
        try alloc.dupe(u8, "");
    if (!browsing.recall_edited) return set_aside;
    defer alloc.free(set_aside);
    const recalled = try expandedCopy(alloc, composer.edit.input.items, composer.pasted);
    defer alloc.free(recalled);
    return join(alloc, set_aside, recalled);
}

fn expandedCopy(alloc: Allocator, raw: []const u8, blocks: []const pasted_blocks.PastedBlock) ![]u8 {
    const expanded = try pasted_blocks.expand(alloc, raw, blocks);
    if (expanded.owned) return @constCast(expanded.text);
    return alloc.dupe(u8, expanded.text);
}

const testing = std.testing;

fn editWith(text_value: []const u8) !editor_state.State {
    var edit: editor_state.State = .{};
    try edit.setText(testing.allocator, text_value);
    return edit;
}

fn expectText(expected: []const u8, holder: Holder) !void {
    const got = try text(testing.allocator, holder);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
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

test "a pasted block counts in full" {
    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try pasted_blocks.formatPlaceholder(&placeholder_buf, 1, 2);
    const raw = try std.mem.concat(testing.allocator, u8, &.{ "see ", placeholder, " now" });
    defer testing.allocator.free(raw);
    var box = try editWith(raw);
    defer box.deinit(testing.allocator);
    var block_text = "line one\nline two".*;
    const blocks = [_]pasted_blocks.PastedBlock{.{ .id = 1, .text = &block_text, .line_count = 2, .span = .{ .raw_start = 4, .raw_end = 4 + placeholder.len } }};
    try expectText("see line one\nline two now", .{ .box = .{ .edit = &box, .pasted = &blocks } });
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

test "join keeps both drafts, and a lone one as it is" {
    const both = try join(testing.allocator, "first", "second");
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("first\n\nsecond", both);
    const lone = try join(testing.allocator, "", "second");
    defer testing.allocator.free(lone);
    try testing.expectEqualStrings("second", lone);
}

fn testToken(start: usize, name: []const u8, child_id: []const u8, origin: []const u8) registered_entities.AgentTokenSpan {
    return .{ .raw_start = start, .raw_end = start + 1 + name.len, .child_id = child_id, .name = name, .relation = .child, .origin = origin };
}

fn expectMentions(holder: Holder, expected: []const struct { child_id: []const u8, at: usize }) !void {
    const own = try text(testing.allocator, holder);
    defer testing.allocator.free(own);
    var storage: [agent_mentions.max_refs_per_prompt]agent_mentions.AgentRef = undefined;
    const found = mentions(holder, own, "session-1", &storage);
    try testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| {
        try testing.expectEqualStrings(want.child_id, got.child_id);
        try testing.expectEqual(want.at, got.at);
        try testing.expect(got.readsIn(own));
    }
}

test "subagent mention in a draft a menu set aside keeps its binding, only in its own conversation" {
    var set_aside = try editWith("ask @reviewer and @scout");
    defer set_aside.deinit(testing.allocator);
    const tokens = [_]registered_entities.AgentTokenSpan{
        testToken(4, "reviewer", "child-1", "session-1"),
        // Picked in another conversation: plain text here.
        testToken(18, "scout", "child-2", "session-other"),
    };
    const behind_menu: Holder = .{ .set_aside = .{ .menu = 3, .composer = .{ .edit = &set_aside, .pasted = &.{}, .agent_tokens = &tokens } } };
    try expectMentions(behind_menu, &.{.{ .child_id = "child-1", .at = 4 }});
    // The box's own draft reads the same way.
    try expectMentions(.{ .box = .{ .edit = &set_aside, .pasted = &.{}, .agent_tokens = &tokens } }, &.{.{ .child_id = "child-1", .at = 4 }});
    // A menu over an empty box keeps nothing.
    try expectMentions(.empty, &.{});
}

test "subagent mention in a draft history browsing set aside keeps its binding, and an edited recall's after it" {
    var box = try editWith("old @scout prompt");
    defer box.deinit(testing.allocator);
    const recalled_tokens = [_]registered_entities.AgentTokenSpan{testToken(4, "scout", "child-2", "session-1")};
    const set_aside_tokens = [_]registered_entities.AgentTokenSpan{testToken(6, "reviewer", "child-1", "session-1")};
    var view = entryView("typed @reviewer");
    view.agent_tokens = &set_aside_tokens;
    var holder: Holder = .{ .box = .{ .edit = &box, .pasted = &.{}, .agent_tokens = &recalled_tokens, .browsing = .{ .set_aside = view, .recall_edited = false } } };
    // Browsing: the set-aside draft is the person's, with its mention.
    try expectMentions(holder, &.{.{ .child_id = "child-1", .at = 6 }});
    // Edited: both, the recalled prompt's mention after the separator.
    holder.box.browsing.?.recall_edited = true;
    try expectMentions(holder, &.{
        .{ .child_id = "child-1", .at = 6 },
        .{ .child_id = "child-2", .at = "typed @reviewer".len + separator.len + 4 },
    });
    // With nothing typed before Up, the edited entry's mention starts at its place.
    holder.box.browsing.?.set_aside = entryView("");
    try expectMentions(holder, &.{.{ .child_id = "child-2", .at = 4 }});
}

test "subagent mention after a pasted block in a set-aside draft is placed in the expanded text" {
    var placeholder_buf: [64]u8 = undefined;
    const placeholder = try pasted_blocks.formatPlaceholder(&placeholder_buf, 1, 2);
    const raw = try std.mem.concat(testing.allocator, u8, &.{ placeholder, " @reviewer" });
    defer testing.allocator.free(raw);
    var set_aside = try editWith(raw);
    defer set_aside.deinit(testing.allocator);
    var block_text = "one\ntwo".*;
    const blocks = [_]pasted_blocks.PastedBlock{.{ .id = 1, .text = &block_text, .line_count = 2, .span = .{ .raw_start = 0, .raw_end = placeholder.len } }};
    const tokens = [_]registered_entities.AgentTokenSpan{testToken(placeholder.len + 1, "reviewer", "child-1", "session-1")};
    try expectMentions(.{ .set_aside = .{ .menu = 1, .composer = .{ .edit = &set_aside, .pasted = &blocks, .agent_tokens = &tokens } } }, &.{.{ .child_id = "child-1", .at = "one\ntwo ".len }});
}
