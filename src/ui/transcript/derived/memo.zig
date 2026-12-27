//! The tool-group projection of a notebook's entries, with the command output
//! overrides applied, as the last preparation that kept it built it, and what
//! it was built for: the width, the collapse setting, the styles, the focus,
//! and the allocator.

const std = @import("std");
const transcript_blocks = @import("../../render_engine/transcript_blocks.zig");
const tool_group_projection = @import("../tool_group_projection.zig");
const floors_mod = @import("floors.zig");

const Allocator = std.mem.Allocator;
const TranscriptEntry = transcript_blocks.TranscriptEntry;
const EntryRenderAction = transcript_blocks.EntryRenderAction;
const Projection = tool_group_projection.Projection;

pub const Key = struct {
    cols: u16 = 0,
    collapse: bool = false,
    /// A hash of every style the projection and the overrides write.
    styles: u64 = 0,
};

/// A command output override: the bytes the entry at `index` shows.
pub const Override = struct {
    index: usize,
    kind: transcript_blocks.TranscriptBlockKind,
    bytes: []u8,
    /// Whether the entry's action shows it: an override goes only on a kept
    /// action, and the first one of an entry wins.
    applied: bool = false,
};

pub fn freeOverrides(alloc: Allocator, overrides: *std.ArrayList(Override)) void {
    for (overrides.items) |override| alloc.free(override.bytes);
    overrides.deinit(alloc);
}

pub const Memo = struct {
    /// The allocator of every list and byte slice below; null before the
    /// first projection is kept.
    alloc: ?Allocator = null,
    key: Key = .{},
    projection: Projection = .{},
    /// The bytes of the command output overrides the actions point at.
    overrides: std.ArrayList(Override) = .empty,
    /// The id of each entry the projection holds an action for.
    ids: std.ArrayList(u32) = .empty,
    focus: ?usize = null,
    /// The queued calls the projection was built with; null without any.
    queued: ?floors_mod.Queued = null,

    pub fn deinit(self: *Memo) void {
        if (self.alloc) |alloc| {
            self.projection.deinit(alloc);
            freeOverrides(alloc, &self.overrides);
            self.ids.deinit(alloc);
        }
        self.* = .{};
    }

    pub fn actions(self: *const Memo) []EntryRenderAction {
        return self.projection.entry_actions.items;
    }

    /// The leading entries of `entries` the memo holds actions for, kept
    /// with `alloc` for `key`; 0 when it was kept for anything else. An
    /// unchanged last id is the fast path: a note covers any middle change.
    /// Otherwise the result is the longest common id prefix.
    pub fn covered(self: *const Memo, alloc: Allocator, key: Key, entries: []const TranscriptEntry) usize {
        const own = self.alloc orelse return 0;
        if (own.ptr != alloc.ptr or own.vtable != alloc.vtable or !std.meta.eql(self.key, key)) return 0;
        const count = @min(self.ids.items.len, entries.len);
        if (count == 0) return 0;
        if (self.ids.items[count - 1] == entries[count - 1].id()) return count;
        var prefix: usize = 0;
        while (prefix < count and self.ids.items[prefix] == entries[prefix].id()) prefix += 1;
        return prefix;
    }

    /// Replaces the actions from entry `start` on with `suffix`, built for
    /// `entries[start..]` with `overrides` applied, and takes both. `start` is
    /// at most `overrides_start`, which is at most what `covered` returned for
    /// `alloc` and `key`. The memo keeps
    /// its own overrides before `overrides_start`, which `suffix` may point
    /// at, and `overrides` holds those from there on. On an error the memo is
    /// empty and the caller still owns `suffix` and `overrides`.
    pub fn replaceFrom(
        self: *Memo,
        alloc: Allocator,
        key: Key,
        start: usize,
        overrides_start: usize,
        entries: []const TranscriptEntry,
        suffix: *Projection,
        overrides: *std.ArrayList(Override),
        focus: ?usize,
        queued: ?floors_mod.Queued,
    ) !void {
        std.debug.assert(overrides_start >= start);
        // A kept override comes from a memo kept with `alloc` for `key`, so
        // only a build that keeps none starts the memo over.
        if (overrides_start == 0) {
            self.deinit();
            self.alloc = alloc;
            self.key = key;
        }
        std.debug.assert(overrides_start <= self.ids.items.len);
        errdefer self.deinit();
        try self.ids.ensureTotalCapacity(alloc, entries.len);
        var kept: usize = 0;
        for (self.overrides.items) |override| {
            if (override.index < overrides_start) kept += 1;
        }
        try self.overrides.ensureTotalCapacity(alloc, kept + overrides.items.len);
        // Nothing below fails: replaceSuffix reserves before it moves.
        try self.projection.replaceSuffix(alloc, start, suffix);

        var write: usize = 0;
        for (self.overrides.items) |override| {
            if (override.index < overrides_start) {
                self.overrides.items[write] = override;
                write += 1;
            } else alloc.free(override.bytes);
        }
        self.overrides.items.len = write;
        self.overrides.appendSliceAssumeCapacity(overrides.items);
        overrides.clearRetainingCapacity();

        self.ids.items.len = start;
        for (entries[start..]) |entry| self.ids.appendAssumeCapacity(entry.id());
        self.focus = focus;
        self.queued = queued;
    }

    /// Keeps every action and replaces the overrides from entry `start` on
    /// with `overrides`, which it takes: `entries` are the memo's own, but
    /// for the command output entries appended past them, which it hides,
    /// and no write since changed an action (`floors.zig`). Each action an
    /// old override from `start` showed is kept again before the new ones go
    /// on. On an error the memo is empty and the caller still owns
    /// `overrides`.
    pub fn refreshOverridesFrom(
        self: *Memo,
        alloc: Allocator,
        start: usize,
        entries: []const TranscriptEntry,
        overrides: *std.ArrayList(Override),
    ) !void {
        const kept_count = self.ids.items.len;
        std.debug.assert(self.alloc != null and start <= kept_count and kept_count <= entries.len);
        errdefer self.deinit();
        try self.ids.ensureTotalCapacity(alloc, entries.len);
        try self.projection.entry_actions.ensureTotalCapacity(alloc, entries.len);
        var kept: usize = 0;
        for (self.overrides.items) |override| {
            if (override.index < start) kept += 1;
        }
        try self.overrides.ensureTotalCapacity(alloc, kept + overrides.items.len);

        const actions_list = &self.projection.entry_actions;
        var write: usize = 0;
        for (self.overrides.items) |override| {
            if (override.index < start) {
                self.overrides.items[write] = override;
                write += 1;
                continue;
            }
            if (override.applied) actions_list.items[override.index] = .keep;
            alloc.free(override.bytes);
        }
        self.overrides.items.len = write;
        for (entries[kept_count..]) |entry| {
            actions_list.appendAssumeCapacity(.hide);
            self.ids.appendAssumeCapacity(entry.id());
        }
        for (overrides.items) |*override| {
            std.debug.assert(override.index >= start and override.index < entries.len);
            const action = &actions_list.items[override.index];
            override.applied = action.* == .keep;
            if (override.applied) action.* = .{ .override = .{ .kind = override.kind, .bytes = override.bytes } };
        }
        self.overrides.appendSliceAssumeCapacity(overrides.items);
        overrides.clearRetainingCapacity();
    }

    /// A projection of the memo's actions before `start`, then `suffix`'s,
    /// for a preparation that may not keep its own, such as a mutation
    /// shadow's. It takes `suffix`, and its first actions point at the memo's
    /// bytes, so it must not outlive the memo or its next replace.
    pub fn borrowBefore(self: *const Memo, alloc: Allocator, start: usize, suffix: *Projection) !Projection {
        var projection: Projection = .{};
        errdefer projection.deinit(alloc);
        try projection.entry_actions.ensureTotalCapacity(alloc, start + suffix.entry_actions.items.len);
        projection.entry_actions.appendSliceAssumeCapacity(self.actions()[0..start]);
        try projection.replaceSuffix(alloc, start, suffix);
        return projection;
    }
};

test "a memo keeps its actions before the start and takes the new ones after it" {
    const alloc = std.testing.allocator;
    var memo: Memo = .{};
    defer memo.deinit();
    const key: Key = .{ .cols = 80 };
    const entries = rawEntries(&.{ 1, 2, 3, 4 });

    var first = try keepProjection(alloc, 4);
    defer first.deinit(alloc);
    var first_overrides: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &first_overrides);
    try first_overrides.append(alloc, .{ .index = 1, .kind = .command_output, .bytes = try alloc.dupe(u8, "old") });
    try memo.replaceFrom(alloc, key, 0, 0, &entries, &first, &first_overrides, null, null);
    try std.testing.expectEqual(@as(usize, 4), memo.covered(alloc, key, &entries));
    try std.testing.expectEqual(@as(usize, 0), memo.covered(alloc, .{ .cols = 60 }, &entries));

    var second = try keepProjection(alloc, 2);
    defer second.deinit(alloc);
    second.entry_actions.items[0] = .hide;
    var second_overrides: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &second_overrides);
    try second_overrides.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = try alloc.dupe(u8, "new") });
    try memo.replaceFrom(alloc, key, 2, 2, &entries, &second, &second_overrides, 3, null);

    try std.testing.expectEqual(@as(usize, 4), memo.actions().len);
    try std.testing.expect(memo.actions()[2] == .hide);
    try std.testing.expectEqual(@as(usize, 2), memo.overrides.items.len);
    try std.testing.expectEqualStrings("new", memo.overrides.items[1].bytes);
    try std.testing.expectEqual(@as(?usize, 3), memo.focus);

    // A notebook whose entries differ at the end of what the memo holds:
    // the memo still covers the matching id prefix.
    const other = rawEntries(&.{ 1, 2, 3, 9 });
    try std.testing.expectEqual(@as(usize, 3), memo.covered(alloc, key, &other));
}

test "a memo refresh keeps the actions and swaps only the overrides from its start" {
    const alloc = std.testing.allocator;
    var memo: Memo = .{};
    defer memo.deinit();
    const key: Key = .{ .cols = 80 };
    const entries = rawEntries(&.{ 1, 2, 3, 4 });

    var first = try keepProjection(alloc, 4);
    defer first.deinit(alloc);
    first.entry_actions.items[2] = .hide;
    var first_overrides: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &first_overrides);
    try first_overrides.append(alloc, .{ .index = 1, .kind = .command_output, .bytes = try alloc.dupe(u8, "one"), .applied = true });
    try first_overrides.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = try alloc.dupe(u8, "three"), .applied = true });
    try first_overrides.append(alloc, .{ .index = 2, .kind = .command_output, .bytes = try alloc.dupe(u8, "hidden") });
    first.entry_actions.items[1] = .{ .override = .{ .kind = .command_output, .bytes = first_overrides.items[0].bytes } };
    first.entry_actions.items[3] = .{ .override = .{ .kind = .command_output, .bytes = first_overrides.items[1].bytes } };
    try memo.replaceFrom(alloc, key, 0, 0, &entries, &first, &first_overrides, null, null);

    // Output entries 5 and 6 come in and entry 3's override changes.
    const grown = rawEntries(&.{ 1, 2, 3, 4, 5, 6 });
    var fresh: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &fresh);
    try fresh.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = try alloc.dupe(u8, "three again") });
    try fresh.append(alloc, .{ .index = 5, .kind = .command_output, .bytes = try alloc.dupe(u8, "six") });
    try memo.refreshOverridesFrom(alloc, 2, &grown, &fresh);

    try std.testing.expectEqual(@as(usize, 6), memo.covered(alloc, key, &grown));
    try std.testing.expectEqualStrings("one", memo.actions()[1].override.bytes);
    try std.testing.expect(memo.actions()[2] == .hide);
    try std.testing.expectEqualStrings("three again", memo.actions()[3].override.bytes);
    try std.testing.expect(memo.actions()[4] == .hide);
    // An appended output entry is hidden, so its override does not show.
    try std.testing.expect(memo.actions()[5] == .hide);
    try std.testing.expectEqual(@as(usize, 3), memo.overrides.items.len);
    try std.testing.expect(!memo.overrides.items[2].applied);
}

test "a memo rebuilt from its first entry keeps the overrides before the overrides start" {
    const alloc = std.testing.allocator;
    var memo: Memo = .{};
    defer memo.deinit();
    const key: Key = .{ .cols = 80 };
    const entries = rawEntries(&.{ 1, 2, 3, 4 });
    try fillMemo(alloc, &memo, key, &entries);

    // The whole projection is built again, and its row 1 points at the
    // override the memo keeps.
    var suffix = try keepProjection(alloc, 4);
    defer suffix.deinit(alloc);
    suffix.entry_actions.items[1] = borrowOverride(&memo, 0);
    var overrides: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &overrides);
    try overrides.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = try alloc.dupe(u8, "new") });
    try memo.replaceFrom(alloc, key, 0, 2, &entries, &suffix, &overrides, null, null);

    try std.testing.expectEqual(@as(usize, 4), memo.covered(alloc, key, &entries));
    try std.testing.expectEqual(@as(usize, 2), memo.overrides.items.len);
    try std.testing.expectEqualStrings("kept", memo.overrides.items[0].bytes);
    try std.testing.expectEqualStrings("kept", memo.actions()[1].override.bytes);
    try std.testing.expectEqualStrings("new", memo.overrides.items[1].bytes);
}

test "a memo rebuilt from a later entry keeps the overrides up to the overrides start" {
    const alloc = std.testing.allocator;
    var memo: Memo = .{};
    defer memo.deinit();
    const key: Key = .{ .cols = 80 };
    const entries = rawEntries(&.{ 1, 2, 3, 4 });
    try fillMemo(alloc, &memo, key, &entries);

    var suffix = try keepProjection(alloc, 3);
    defer suffix.deinit(alloc);
    suffix.entry_actions.items[0] = borrowOverride(&memo, 0);
    var overrides: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &overrides);
    try overrides.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = try alloc.dupe(u8, "new") });
    try memo.replaceFrom(alloc, key, 1, 3, &entries, &suffix, &overrides, null, null);

    try std.testing.expectEqual(@as(usize, 2), memo.overrides.items.len);
    try std.testing.expectEqualStrings("kept", memo.actions()[1].override.bytes);
    try std.testing.expectEqualStrings("new", memo.overrides.items[1].bytes);
}

test "a memo whose partial replace runs out of memory is empty and leaves the caller its parts" {
    const Run = struct {
        fn run(alloc: Allocator, start: usize, overrides_start: usize) !void {
            var memo: Memo = .{};
            defer memo.deinit();
            const key: Key = .{ .cols = 80 };
            const entries = rawEntries(&.{ 1, 2, 3, 4 });
            try fillMemo(alloc, &memo, key, &entries);
            var suffix = try keepProjection(alloc, entries.len - start);
            defer suffix.deinit(alloc);
            suffix.entry_actions.items[1 - start] = borrowOverride(&memo, 0);
            var overrides: std.ArrayList(Override) = .empty;
            defer freeOverrides(alloc, &overrides);
            const bytes = try alloc.dupe(u8, "new");
            overrides.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = bytes }) catch |err| {
                alloc.free(bytes);
                return err;
            };
            memo.replaceFrom(alloc, key, start, overrides_start, &entries, &suffix, &overrides, null, null) catch |err| {
                try std.testing.expectEqual(@as(?Allocator, null), memo.alloc);
                return err;
            };
        }
    };
    const failing = @import("../../../core/shared/testing_allocator.zig").no_resize;
    try std.testing.checkAllAllocationFailures(failing, Run.run, .{ 0, 2 });
    try std.testing.checkAllAllocationFailures(failing, Run.run, .{ 1, 3 });
}

test "a memo whose refresh runs out of memory is empty and leaves the caller its overrides" {
    const Run = struct {
        fn run(alloc: Allocator) !void {
            var memo: Memo = .{};
            defer memo.deinit();
            const key: Key = .{ .cols = 80 };
            const entries = rawEntries(&.{ 1, 2, 3, 4 });
            try fillMemo(alloc, &memo, key, &entries);
            // Entry 3 shows the override the refresh replaces.
            memo.overrides.items[1].applied = true;
            memo.projection.entry_actions.items[3] = borrowOverride(&memo, 1);

            // Enough appended entries and overrides that every list of the
            // memo must grow, so each of its allocations can fail.
            const grown_ids = comptime ids: {
                var ids: [64]u32 = undefined;
                for (&ids, 1..) |*id, value| id.* = value;
                break :ids ids;
            };
            const grown = rawEntries(&grown_ids);
            const fresh_count = 32;
            var overrides: std.ArrayList(Override) = .empty;
            defer freeOverrides(alloc, &overrides);
            for (0..fresh_count) |offset| {
                const bytes = try alloc.dupe(u8, if (offset == 0) "new" else "appended");
                overrides.append(alloc, .{ .index = 3 + offset, .kind = .command_output, .bytes = bytes }) catch |err| {
                    alloc.free(bytes);
                    return err;
                };
            }
            memo.refreshOverridesFrom(alloc, 2, &grown, &overrides) catch |err| {
                try std.testing.expectEqual(@as(?Allocator, null), memo.alloc);
                try std.testing.expectEqual(@as(usize, fresh_count), overrides.items.len);
                return err;
            };
            try std.testing.expectEqualStrings("kept", memo.overrides.items[0].bytes);
            try std.testing.expectEqualStrings("new", memo.actions()[3].override.bytes);
            try std.testing.expect(memo.actions()[5] == .hide);
            try std.testing.expectEqual(@as(usize, 1 + fresh_count), memo.overrides.items.len);
            try std.testing.expectEqual(@as(usize, 0), overrides.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(@import("../../../core/shared/testing_allocator.zig").no_resize, Run.run, .{});
}

/// Keeps a projection of `entries` with the override "kept" at 1 and "old" at 3.
fn fillMemo(alloc: Allocator, memo: *Memo, key: Key, entries: []const TranscriptEntry) !void {
    var projection = try keepProjection(alloc, entries.len);
    defer projection.deinit(alloc);
    var overrides: std.ArrayList(Override) = .empty;
    defer freeOverrides(alloc, &overrides);
    for ([_]struct { usize, []const u8 }{ .{ 1, "kept" }, .{ 3, "old" } }) |item| {
        const bytes = try alloc.dupe(u8, item[1]);
        overrides.append(alloc, .{ .index = item[0], .kind = .command_output, .bytes = bytes }) catch |err| {
            alloc.free(bytes);
            return err;
        };
    }
    try memo.replaceFrom(alloc, key, 0, 0, entries, &projection, &overrides, null, null);
}

fn borrowOverride(memo: *const Memo, index: usize) EntryRenderAction {
    const override = memo.overrides.items[index];
    return .{ .override = .{ .kind = override.kind, .bytes = override.bytes } };
}

fn rawEntries(comptime ids: []const u32) [ids.len]TranscriptEntry {
    var entries: [ids.len]TranscriptEntry = undefined;
    for (ids, &entries) |id, *entry| entry.* = .{ .raw_bytes = .{ .id = id, .bytes = "", .class = .tool_status } };
    return entries;
}

fn keepProjection(alloc: Allocator, count: usize) !Projection {
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    try projection.entry_actions.appendNTimes(alloc, .keep, count);
    return projection;
}

test "a memo prefix shorter than the kept list frees overrides and survives allocation failures" {
    const alloc = std.testing.allocator;
    const key: Key = .{ .cols = 80 };

    {
        var memo: Memo = .{};
        defer memo.deinit();
        const kept = rawEntries(&.{ 1, 2, 3, 4, 5 });
        try fillMemo(alloc, &memo, key, &kept);
        const entries = rawEntries(&.{ 1, 2, 10, 11, 12, 13 });
        var suffix = try keepProjection(alloc, 4);
        defer suffix.deinit(alloc);
        var overrides: std.ArrayList(Override) = .empty;
        defer freeOverrides(alloc, &overrides);
        try overrides.append(alloc, .{ .index = 3, .kind = .command_output, .bytes = try alloc.dupe(u8, "new") });
        try memo.replaceFrom(alloc, key, 2, 2, &entries, &suffix, &overrides, null, null);
        try std.testing.expectEqual(@as(usize, 6), memo.ids.items.len);
        try std.testing.expectEqual(@as(usize, 2), memo.overrides.items.len);
        try std.testing.expectEqualStrings("kept", memo.overrides.items[0].bytes);
        try std.testing.expectEqualStrings("new", memo.overrides.items[1].bytes);
    }

    {
        var memo: Memo = .{};
        defer memo.deinit();
        const kept = rawEntries(&.{ 1, 2, 3, 4 });
        try fillMemo(alloc, &memo, key, &kept);
        memo.actions()[1] = borrowOverride(&memo, 0);
        var suffix = try keepProjection(alloc, 2);
        defer suffix.deinit(alloc);
        suffix.entry_actions.items[0] = .hide;
        suffix.entry_actions.items[1] = .hide;
        var borrowed = try memo.borrowBefore(alloc, 2, &suffix);
        defer borrowed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), borrowed.entry_actions.items.len);
        try std.testing.expect(borrowed.entry_actions.items[0] == .keep);
        try std.testing.expectEqualStrings("kept", borrowed.entry_actions.items[1].override.bytes);
        try std.testing.expect(borrowed.entry_actions.items[2] == .hide);
        try std.testing.expect(borrowed.entry_actions.items[3] == .hide);
    }

    const Failing = @import("../../../core/shared/testing_allocator.zig").no_resize;
    const Run = struct {
        fn replace(a: Allocator, start: usize, overrides_start: usize) !void {
            const k: Key = .{ .cols = 80 };
            const kept = rawEntries(&.{ 1, 2, 3, 4, 5 });
            var memo: Memo = .{};
            defer memo.deinit();
            try fillMemo(a, &memo, k, &kept);
            const entries = rawEntries(&.{ 1, 2, 10, 11 });
            var suffix = try keepProjection(a, entries.len - start);
            defer suffix.deinit(a);
            var overrides: std.ArrayList(Override) = .empty;
            defer freeOverrides(a, &overrides);
            const bytes = try a.dupe(u8, "new");
            overrides.append(a, .{ .index = 3, .kind = .command_output, .bytes = bytes }) catch |err| {
                a.free(bytes);
                return err;
            };
            memo.replaceFrom(a, k, start, overrides_start, &entries, &suffix, &overrides, null, null) catch |err| {
                try std.testing.expectEqual(@as(?Allocator, null), memo.alloc);
                return err;
            };
            try std.testing.expectEqual(@as(usize, entries.len), memo.ids.items.len);
        }
        fn refresh(a: Allocator) !void {
            const k: Key = .{ .cols = 80 };
            const kept = rawEntries(&.{ 1, 2, 3, 4 });
            var memo: Memo = .{};
            defer memo.deinit();
            try fillMemo(a, &memo, k, &kept);
            const grown = rawEntries(&.{ 1, 2, 3, 4, 5 });
            var overrides: std.ArrayList(Override) = .empty;
            defer freeOverrides(a, &overrides);
            const bytes = try a.dupe(u8, "five");
            overrides.append(a, .{ .index = 4, .kind = .command_output, .bytes = bytes }) catch |err| {
                a.free(bytes);
                return err;
            };
            memo.refreshOverridesFrom(a, 2, &grown, &overrides) catch |err| {
                try std.testing.expectEqual(@as(?Allocator, null), memo.alloc);
                return err;
            };
        }
        fn borrow(a: Allocator) !void {
            const k: Key = .{ .cols = 80 };
            const kept = rawEntries(&.{ 1, 2, 3, 4 });
            var memo: Memo = .{};
            defer memo.deinit();
            try fillMemo(a, &memo, k, &kept);
            var suffix = try keepProjection(a, 2);
            defer suffix.deinit(a);
            suffix.entry_actions.items[0] = .hide;
            suffix.entry_actions.items[1] = .hide;
            var out = try memo.borrowBefore(a, 2, &suffix);
            out.deinit(a);
        }
    };
    try std.testing.checkAllAllocationFailures(Failing, Run.replace, .{ 2, 2 });
    try std.testing.checkAllAllocationFailures(Failing, Run.replace, .{ 1, 1 });
    try std.testing.checkAllAllocationFailures(Failing, Run.refresh, .{});
    try std.testing.checkAllAllocationFailures(Failing, Run.borrow, .{});
}

test "a memo whose replace runs out of memory is empty and leaves the caller its parts" {
    const Run = struct {
        fn run(alloc: Allocator) !void {
            var memo: Memo = .{};
            defer memo.deinit();
            const entries = rawEntries(&.{ 1, 2, 3 });
            var projection = try keepProjection(alloc, 3);
            defer projection.deinit(alloc);
            var overrides: std.ArrayList(Override) = .empty;
            defer freeOverrides(alloc, &overrides);
            const bytes = try alloc.dupe(u8, "out");
            overrides.append(alloc, .{ .index = 0, .kind = .command_output, .bytes = bytes }) catch |err| {
                alloc.free(bytes);
                return err;
            };
            memo.replaceFrom(alloc, .{}, 0, 0, &entries, &projection, &overrides, null, null) catch |err| {
                try std.testing.expectEqual(@as(?Allocator, null), memo.alloc);
                return err;
            };
        }
    };
    try std.testing.checkAllAllocationFailures(@import("../../../core/shared/testing_allocator.zig").no_resize, Run.run, .{});
}
