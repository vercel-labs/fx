//! The selection on a server's screen in the `/mcp` menu: one of the server's
//! choices, one of the tools the typed filter keeps, or nothing.
//!
//! The selection keeps whether it is on a choice or a tool, and its place
//! there, so a change in how many choices the server offers never turns a
//! selected tool into a choice. While a tool filter is typed, only Up or Down
//! puts the selection on a choice: typing, tools that load late, and a change
//! of the tools or the choices never do, so Enter never runs, or asks to run,
//! a choice that only the search selected.
//!
//! Pure, and imports only the standard library. TLA+ model:
//! `tests/tla/mcp_host/MenuSelection.tla` (Design = "region"), which
//! `tests/tla/drivers/mcp_host/menu-selection.test.ts` walks this file along.

const std = @import("std");

/// What a server's screen has to select from.
pub const Counts = struct {
    choices: usize,
    /// The tools the filter keeps; none while they load.
    tools: usize,
    /// Whether a tool filter is typed.
    filtering: bool,
};

pub const Region = enum { choice, tool };

/// A place among the choices or among the kept tools. A place past the end
/// of its region selects nothing (`selected`), which is how a filter that
/// keeps no tool waits for one.
pub const Selection = struct {
    region: Region = .choice,
    index: usize = 0,
};

pub const Item = union(Region) {
    choice: usize,
    tool: usize,
};

/// A server's screen opens on its next step, its first choice.
pub fn opened(c: Counts) Selection {
    return fit(.{}, .{ .choices = c.choices, .tools = c.tools, .filtering = false });
}

/// After the filter changes: the first tool a typed filter keeps, or nothing
/// while it keeps none; with the filter cleared, the first choice again.
pub fn filtered(c: Counts) Selection {
    if (c.filtering) return .{ .region = .tool };
    return opened(c);
}

/// Keeps `s` inside what the screen has, after its choices or tools changed.
/// While a filter is typed, a selection among the tools stays there.
pub fn fit(s: Selection, c: Counts) Selection {
    switch (s.region) {
        .choice => {
            if (c.choices > 0) return .{ .region = .choice, .index = @min(s.index, c.choices - 1) };
            return .{ .region = .tool };
        },
        .tool => {
            if (c.tools > 0) return .{ .region = .tool, .index = @min(s.index, c.tools - 1) };
            if (c.filtering) return .{ .region = .tool };
            if (c.choices > 0) return .{ .region = .choice, .index = c.choices - 1 };
            return .{ .region = .tool };
        },
    }
}

pub fn up(s: Selection, c: Counts) Selection {
    return switch (s.region) {
        .choice => .{ .region = .choice, .index = s.index -| 1 },
        .tool => if (s.index > 0)
            .{ .region = .tool, .index = s.index - 1 }
        else if (c.choices > 0)
            .{ .region = .choice, .index = c.choices - 1 }
        else
            s,
    };
}

pub fn down(s: Selection, c: Counts) Selection {
    return switch (s.region) {
        .choice => if (s.index + 1 < c.choices)
            .{ .region = .choice, .index = s.index + 1 }
        else if (c.tools > 0)
            .{ .region = .tool }
        else
            s,
        .tool => if (s.index + 1 < c.tools) .{ .region = .tool, .index = s.index + 1 } else s,
    };
}

/// What the screen draws selected and Enter acts on; null when nothing is.
pub fn selected(s: Selection, c: Counts) ?Item {
    return switch (s.region) {
        .choice => if (s.index < c.choices) .{ .choice = s.index } else null,
        .tool => if (s.index < c.tools) .{ .tool = s.index } else null,
    };
}

/// The selection's place among everything the screen lists, the choices
/// first, then the tools: the first tool's place while nothing is selected.
pub fn position(s: Selection, c: Counts) usize {
    return switch (s.region) {
        .choice => s.index,
        .tool => c.choices + s.index,
    };
}

const testing = std.testing;

test "a server's screen opens on its first choice, or its first tool when it offers none" {
    try testing.expectEqual(@as(?Item, .{ .choice = 0 }), selected(opened(.{ .choices = 2, .tools = 3, .filtering = false }), .{ .choices = 2, .tools = 3, .filtering = false }));
    const no_choices: Counts = .{ .choices = 0, .tools = 3, .filtering = false };
    try testing.expectEqual(@as(?Item, .{ .tool = 0 }), selected(opened(no_choices), no_choices));
    const nothing: Counts = .{ .choices = 0, .tools = 0, .filtering = false };
    try testing.expectEqual(@as(?Item, null), selected(opened(nothing), nothing));
}

test "a filter that keeps no tool selects nothing, and the first tool once one comes" {
    const loading: Counts = .{ .choices = 1, .tools = 0, .filtering = true };
    const s = filtered(loading);
    try testing.expectEqual(@as(?Item, null), selected(s, loading));
    // A refresh keeps it off the choices.
    try testing.expectEqual(@as(?Item, null), selected(fit(s, loading), loading));
    // Down has nothing to move to; Up is the person choosing a choice.
    try testing.expectEqual(@as(?Item, null), selected(down(s, loading), loading));
    try testing.expectEqual(@as(?Item, .{ .choice = 0 }), selected(up(s, loading), loading));
    // The tools come in and the filter keeps two: the first is selected.
    const ready: Counts = .{ .choices = 1, .tools = 2, .filtering = true };
    try testing.expectEqual(@as(?Item, .{ .tool = 0 }), selected(fit(s, ready), ready));
}

test "a selected tool stays a tool when a login adds a choice" {
    const before: Counts = .{ .choices = 1, .tools = 2, .filtering = true };
    const s = down(filtered(before), before);
    try testing.expectEqual(@as(?Item, .{ .tool = 1 }), selected(s, before));
    const after: Counts = .{ .choices = 2, .tools = 2, .filtering = true };
    try testing.expectEqual(@as(?Item, .{ .tool = 1 }), selected(fit(s, after), after));
    try testing.expectEqual(@as(usize, 3), position(fit(s, after), after));
}

test "with no filter, tools that go away leave the last choice selected" {
    const s: Selection = .{ .region = .tool, .index = 2 };
    const gone: Counts = .{ .choices = 2, .tools = 0, .filtering = false };
    try testing.expectEqual(@as(?Item, .{ .choice = 1 }), selected(fit(s, gone), gone));
    // Clearing the filter goes back to the first choice.
    try testing.expectEqual(@as(?Item, .{ .choice = 0 }), selected(filtered(gone), gone));
}

test "up and down move through the choices, then the tools, and stop at each end" {
    const c: Counts = .{ .choices = 2, .tools = 2, .filtering = false };
    var s = opened(c);
    try testing.expectEqual(@as(?Item, .{ .choice = 0 }), selected(up(s, c), c));
    s = down(s, c);
    s = down(s, c);
    try testing.expectEqual(@as(?Item, .{ .tool = 0 }), selected(s, c));
    try testing.expectEqual(@as(usize, 2), position(s, c));
    s = down(down(s, c), c);
    try testing.expectEqual(@as(?Item, .{ .tool = 1 }), selected(s, c));
    s = up(up(s, c), c);
    try testing.expectEqual(@as(?Item, .{ .choice = 1 }), selected(s, c));
}
