//! The project rules a conversation sent: the project-rules text of its
//! instructions, which later requests send unchanged, and the copy of each
//! rule file the model holds, which each turn checks for changes
//! (`src/core/rule_updates/rule_updates.zig`). The turn that gathers them
//! saves them, so a new process that resumes the conversation sends the same
//! instructions (D93, `tests/tla/prompt_context/PromptCache.tla` closed_edit).

const std = @import("std");
const context_contract = @import("../../workspace/context_contract.zig");
const types = @import("../../shared/types.zig");

const Allocator = std.mem.Allocator;

/// The copy of one rule file. Owns `path` and `text`.
const Copy = struct {
    path: []u8,
    stamp: u64,
    /// Null when fx knows only the file's stamp.
    text: ?[]u8,
    /// The copy came from the gather that the instructions hold, and no turn
    /// has checked it yet.
    seeded: bool = false,

    fn deinit(self: Copy, alloc: Allocator) void {
        alloc.free(self.path);
        if (self.text) |text| alloc.free(text);
    }
};

pub const SentRules = struct {
    /// The project-rules text of the instructions, empty when they held none.
    /// Null before the conversation's first request in this process and after
    /// a compaction, which starts a new prefix.
    instructions: ?[]u8 = null,
    copies: std.ArrayList(Copy) = .empty,
    /// `take` gathered these rules and no turn has saved them yet.
    unsaved: bool = false,

    pub fn clear(self: *SentRules, alloc: Allocator) void {
        if (self.instructions) |text| alloc.free(text);
        for (self.copies.items) |copy| copy.deinit(alloc);
        self.copies.deinit(alloc);
        self.* = .{};
    }

    /// Keeps `text` as the instructions' project rules, and starts the
    /// copies from what the gather recorded: each file's stamp, or for a host
    /// file the text it sent. Copies `text` and the entries.
    pub fn take(self: *SentRules, alloc: Allocator, text: []const u8, stamps: []const context_contract.RuleStamp) Allocator.Error!void {
        self.clear(alloc);
        errdefer self.clear(alloc);
        self.instructions = try alloc.dupe(u8, text);
        for (stamps) |entry| {
            try self.put(alloc, entry.path, entry.stamp, entry.text);
            self.copies.items[self.index(entry.path).?].seeded = true;
        }
        self.unsaved = true;
    }

    /// Starts from rules a turn saved: the same instructions and copies. A
    /// copy of a file that is not a rule file is left out, so no turn reads
    /// it. Copies its input.
    pub fn restore(self: *SentRules, alloc: Allocator, from: types.SavedSentRules) Allocator.Error!void {
        self.clear(alloc);
        errdefer self.clear(alloc);
        self.instructions = try alloc.dupe(u8, from.instructions);
        for (from.copies) |copy| {
            if (!types.isRuleFilePath(copy.path)) continue;
            try self.put(alloc, copy.path, copy.stamp, copy.text);
            self.copies.items[self.index(copy.path).?].seeded = copy.seeded;
        }
    }

    /// The model got each rule file a saved note names, at the note's stamp,
    /// after these rules were saved; fx keeps no text for it. A stamp of 0
    /// says the file is gone.
    pub fn notedAll(self: *SentRules, alloc: Allocator, notes: []const types.PersistedContextNote) Allocator.Error!void {
        for (notes) |note| for (note.sources) |source| {
            if (types.isRuleFilePath(source.path)) try self.put(alloc, source.path, source.stamp, null);
        };
    }

    /// These rules as a turn saves them, with `workspace_root` and the
    /// conversation's `compaction_count`. Allocated in `arena`.
    pub fn saved(self: *const SentRules, arena: Allocator, workspace_root: []const u8, compaction_count: usize) Allocator.Error!types.SavedSentRules {
        const copies = try arena.alloc(types.SavedRuleCopy, self.copies.items.len);
        for (self.copies.items, copies) |copy, *entry| {
            entry.* = .{
                .path = try arena.dupe(u8, copy.path),
                .stamp = copy.stamp,
                .text = if (copy.text) |text| try arena.dupe(u8, text) else null,
                .seeded = copy.seeded,
            };
        }
        return .{
            .workspace_root = try arena.dupe(u8, workspace_root),
            .instructions = try arena.dupe(u8, self.instructions orelse ""),
            .copies = copies,
            .compaction_count = compaction_count,
        };
    }

    pub fn holds(self: *const SentRules, path: []const u8) bool {
        return self.index(path) != null;
    }

    pub fn isSeed(self: *const SentRules, path: []const u8) bool {
        const at = self.index(path) orelse return false;
        return self.copies.items[at].seeded;
    }

    /// Sets the copy of `path`, replacing any earlier one. Copies its inputs.
    pub fn put(self: *SentRules, alloc: Allocator, path: []const u8, stamp: u64, text: ?[]const u8) Allocator.Error!void {
        const owned_text: ?[]u8 = if (text) |value| try alloc.dupe(u8, value) else null;
        errdefer if (owned_text) |value| alloc.free(value);
        if (self.index(path)) |at| {
            const copy = &self.copies.items[at];
            if (copy.text) |old| alloc.free(old);
            copy.stamp = stamp;
            copy.text = owned_text;
            copy.seeded = false;
            return;
        }
        const owned_path = try alloc.dupe(u8, path);
        errdefer alloc.free(owned_path);
        try self.copies.append(alloc, .{ .path = owned_path, .stamp = stamp, .text = owned_text });
    }

    pub fn remove(self: *SentRules, alloc: Allocator, path: []const u8) void {
        const at = self.index(path) orelse return;
        self.copies.orderedRemove(at).deinit(alloc);
    }

    /// The copies as the provider takes them, borrowed from this state, in
    /// `arena`.
    pub fn held(self: *const SentRules, arena: Allocator) Allocator.Error![]context_contract.HeldRule {
        const result = try arena.alloc(context_contract.HeldRule, self.copies.items.len);
        for (self.copies.items, result) |copy, *entry| {
            entry.* = .{ .path = copy.path, .stamp = copy.stamp, .text = copy.text };
        }
        return result;
    }

    fn index(self: *const SentRules, path: []const u8) ?usize {
        for (self.copies.items, 0..) |copy, at| {
            if (std.mem.eql(u8, copy.path, path)) return at;
        }
        return null;
    }
};

test "take starts copies from stamps, put replaces a copy, and remove drops it" {
    const alloc = std.testing.allocator;
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    var path = "/w/AGENTS.md".*;
    try rules.take(alloc, "<project-rules>", &.{.{ .path = &path, .stamp = 7 }});
    try std.testing.expectEqualStrings("<project-rules>", rules.instructions.?);
    try std.testing.expect(rules.holds("/w/AGENTS.md"));
    try std.testing.expectEqual(@as(?[]u8, null), rules.copies.items[0].text);

    try std.testing.expect(rules.isSeed("/w/AGENTS.md"));
    try rules.put(alloc, "/w/AGENTS.md", 9, "new text");
    try std.testing.expect(!rules.isSeed("/w/AGENTS.md"));
    try std.testing.expectEqual(@as(usize, 1), rules.copies.items.len);
    try std.testing.expectEqual(@as(u64, 9), rules.copies.items[0].stamp);
    try std.testing.expectEqualStrings("new text", rules.copies.items[0].text.?);

    rules.remove(alloc, "/w/AGENTS.md");
    try std.testing.expect(!rules.holds("/w/AGENTS.md"));
}

test "saved rules restore the same instructions and copies, and a restore is not saved again" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    var path = "/w/AGENTS.md".*;
    try rules.take(alloc, "<project-rules>", &.{.{ .path = &path, .stamp = 7 }});
    try std.testing.expect(rules.unsaved);
    try rules.put(alloc, "/w/sub/AGENTS.md", 9, "sub rules");
    const kept = try rules.saved(arena, "/w", 2);
    try std.testing.expectEqual(@as(usize, 2), kept.compaction_count);
    try std.testing.expectEqualStrings("/w", kept.workspace_root);
    try std.testing.expectEqual(@as(usize, 2), kept.copies.len);

    var restored: SentRules = .{};
    defer restored.clear(alloc);
    try restored.restore(alloc, kept);
    try std.testing.expectEqualStrings("<project-rules>", restored.instructions.?);
    try std.testing.expect(restored.isSeed("/w/AGENTS.md"));
    try std.testing.expect(!restored.isSeed("/w/sub/AGENTS.md"));
    try std.testing.expectEqualStrings("sub rules", restored.copies.items[1].text.?);
    try std.testing.expectEqual(@as(u64, 9), restored.copies.items[1].stamp);
    try std.testing.expect(!restored.unsaved);
}

test "a restore and a note keep copies only of rule files, so no turn checks any other file" {
    const alloc = std.testing.allocator;
    var copies = [_]types.SavedRuleCopy{
        .{ .path = @constCast("/home/example/.env"), .stamp = 1 },
        .{ .path = @constCast("/w/AGENTS.md"), .stamp = 7, .seeded = true },
        .{ .path = @constCast("/w/.env"), .stamp = 0, .text = @constCast("x") },
    };
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    try rules.restore(alloc, .{ .workspace_root = @constCast("/w"), .instructions = @constCast("rules"), .copies = &copies });
    try std.testing.expectEqual(@as(usize, 1), rules.copies.items.len);
    try std.testing.expect(rules.isSeed("/w/AGENTS.md"));

    var sources = [_]types.ContextNoteSource{ .{ .path = "/w/secret.txt", .stamp = 3 }, .{ .path = "/w/sub/AGENTS.md", .stamp = 4 } };
    const notes = [_]types.PersistedContextNote{.{ .text = @constCast("note"), .after_tool_step_count = 0, .sources = &sources }};
    try rules.notedAll(alloc, &notes);
    try std.testing.expect(!rules.holds("/w/secret.txt"));
    try std.testing.expect(rules.holds("/w/sub/AGENTS.md"));
}

test "take frees what it held on every allocation failure" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var path = "/w/AGENTS.md".*;
    const stamps = [_]context_contract.RuleStamp{.{ .path = &path, .stamp = 3 }};
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: Allocator, entries: []const context_contract.RuleStamp) !void {
            var rules: SentRules = .{};
            defer rules.clear(alloc);
            try rules.put(alloc, "/w/sub/AGENTS.md", 1, "sub");
            try rules.take(alloc, "rules", entries);
        }
    }.run, .{&stamps});
}
