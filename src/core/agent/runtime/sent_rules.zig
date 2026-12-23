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

/// The copy of one rule file. Owns `path`, `text`, and `reused_from`.
const Copy = struct {
    path: []u8,
    stamp: u64,
    /// Null when fx knows only the file's stamp or a reused-rule reference.
    text: ?[]u8,
    content_sha256: ?context_contract.ContentSha256 = null,
    root_ref: context_contract.RootReference = .none,
    /// Canonical path of the non-root scoped rule file this `same-as=` copy
    /// references. In-memory only; `SavedRuleCopy` stays unchanged (R3.5).
    reused_from: ?[]u8 = null,
    /// The copy came from the gather that the instructions hold, and no turn
    /// has checked it yet.
    seeded: bool = false,

    fn deinit(self: Copy, alloc: Allocator) void {
        alloc.free(self.path);
        if (self.text) |text| alloc.free(text);
        if (self.reused_from) |reused_from| alloc.free(reused_from);
    }
};

pub const SentRules = struct {
    /// The project-rules text of the instructions, empty when they held none.
    /// Null before the conversation's first request in this process and after
    /// a compaction, which starts a new prefix.
    instructions: ?[]u8 = null,
    copies: std.ArrayList(Copy) = .empty,
    active_root: ?context_contract.OwnedActiveRootRule = null,
    /// `take` gathered these rules and no turn has saved them yet.
    unsaved: bool = false,

    pub fn clear(self: *SentRules, alloc: Allocator) void {
        if (self.instructions) |text| alloc.free(text);
        for (self.copies.items) |copy| copy.deinit(alloc);
        self.copies.deinit(alloc);
        if (self.active_root) |*root| root.deinit(alloc);
        self.* = .{};
    }

    /// Keeps `text` as the instructions' project rules, and starts the
    /// copies from what the gather recorded: each file's stamp, or for a host
    /// file the text it sent. Copies `text`, `active_root`, and the entries.
    pub fn take(
        self: *SentRules,
        alloc: Allocator,
        text: []const u8,
        stamps: []const context_contract.RuleStamp,
        active_root: ?context_contract.ActiveRootRule,
    ) Allocator.Error!void {
        self.clear(alloc);
        errdefer self.clear(alloc);
        self.instructions = try alloc.dupe(u8, text);
        if (text.len > 0) {
            if (active_root) |root| {
                const root_path = try alloc.dupe(u8, root.path);
                self.active_root = .{
                    .path = root_path,
                    .content_sha256 = root.content_sha256,
                    .stamp = root.stamp,
                };
            }
        }
        for (stamps) |entry| {
            const root_digest = if (self.active_root) |root|
                (if (std.mem.eql(u8, entry.path, root.path)) root.content_sha256 else null)
            else
                null;
            try self.putFull(alloc, entry.path, entry.stamp, entry.text, root_digest, .none, null);
            self.copies.items[self.index(entry.path).?].seeded = true;
        }
        self.unsaved = true;
    }

    /// Starts from rules a turn saved: the same instructions and copies.
    /// Copies its input.
    pub fn restore(self: *SentRules, alloc: Allocator, from: types.SavedSentRules) Allocator.Error!void {
        self.clear(alloc);
        errdefer self.clear(alloc);
        self.instructions = try alloc.dupe(u8, from.instructions);
        for (from.copies) |copy| {
            try self.put(alloc, copy.path, copy.stamp, copy.text);
            self.copies.items[self.index(copy.path).?].seeded = copy.seeded;
        }
    }

    /// The model got each file a saved note names, at the note's stamp, after
    /// these rules were saved; fx keeps no text for it. A stamp of 0 says
    /// the file is gone.
    pub fn notedAll(self: *SentRules, alloc: Allocator, notes: []const types.PersistedContextNote) Allocator.Error!void {
        for (notes) |note| for (note.sources) |source| try self.put(alloc, source.path, source.stamp, null);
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

    /// Only reuse a fresh digest for the exact root version the session saved.
    pub fn matchRestoredRoot(self: *SentRules, alloc: Allocator, root: context_contract.ActiveRootRule) Allocator.Error!void {
        if (self.active_root != null or root.stamp == 0) return;
        const at = self.index(root.path) orelse return;
        const copy = &self.copies.items[at];
        if (!copy.seeded or copy.stamp != root.stamp) return;
        const path = try alloc.dupe(u8, root.path);
        self.active_root = .{ .path = path, .stamp = root.stamp, .content_sha256 = root.content_sha256 };
        copy.content_sha256 = root.content_sha256;
    }

    pub fn activeRoot(self: *const SentRules) ?context_contract.ActiveRootRule {
        const root = self.active_root orelse return null;
        return root.view();
    }

    pub fn holds(self: *const SentRules, path: []const u8) bool {
        return self.index(path) != null;
    }

    pub fn holdsActiveReference(self: *const SentRules, path: []const u8) bool {
        const at = self.index(path) orelse return false;
        return self.copies.items[at].root_ref != .none;
    }

    pub fn isSeed(self: *const SentRules, path: []const u8) bool {
        const at = self.index(path) orelse return false;
        return self.copies.items[at].seeded;
    }

    /// Sets the copy of `path`, replacing any earlier one. Copies its inputs.
    pub fn put(self: *SentRules, alloc: Allocator, path: []const u8, stamp: u64, text: ?[]const u8) Allocator.Error!void {
        try self.putFull(alloc, path, stamp, text, null, .none, null);
    }

    pub fn putCopy(self: *SentRules, alloc: Allocator, copy: context_contract.RuleCopy) Allocator.Error!void {
        try self.putFull(alloc, copy.path, copy.stamp, copy.text, copy.content_sha256, copy.root_ref, copy.reused_from);
        if (self.active_root) |*root| {
            if (std.mem.eql(u8, root.path, copy.path)) {
                if (copy.text) |text| {
                    if (text.len > 0) {
                        if (copy.content_sha256) |digest| {
                            root.content_sha256 = digest;
                            root.stamp = copy.stamp;
                            return;
                        }
                    }
                }
                root.deinit(alloc);
                self.active_root = null;
            }
        }
    }

    fn putFull(
        self: *SentRules,
        alloc: Allocator,
        path: []const u8,
        stamp: u64,
        text: ?[]const u8,
        content_sha256: ?context_contract.ContentSha256,
        root_ref: context_contract.RootReference,
        reused_from: ?[]const u8,
    ) Allocator.Error!void {
        const owned_text: ?[]u8 = if (text) |value| try alloc.dupe(u8, value) else null;
        errdefer if (owned_text) |value| alloc.free(value);
        const owned_reused_from: ?[]u8 = if (reused_from) |value| try alloc.dupe(u8, value) else null;
        errdefer if (owned_reused_from) |value| alloc.free(value);
        if (self.index(path)) |at| {
            const copy = &self.copies.items[at];
            if (copy.text) |old| alloc.free(old);
            if (copy.reused_from) |old| alloc.free(old);
            copy.stamp = stamp;
            copy.text = owned_text;
            copy.content_sha256 = content_sha256;
            copy.root_ref = root_ref;
            copy.reused_from = owned_reused_from;
            copy.seeded = false;
            return;
        }
        const owned_path = try alloc.dupe(u8, path);
        errdefer alloc.free(owned_path);
        try self.copies.append(alloc, .{
            .path = owned_path,
            .stamp = stamp,
            .text = owned_text,
            .content_sha256 = content_sha256,
            .root_ref = root_ref,
            .reused_from = owned_reused_from,
        });
    }

    pub fn remove(self: *SentRules, alloc: Allocator, path: []const u8) void {
        if (self.active_root) |*root| {
            if (std.mem.eql(u8, root.path, path)) {
                root.deinit(alloc);
                self.active_root = null;
            }
        }
        const at = self.index(path) orelse return;
        self.copies.orderedRemove(at).deinit(alloc);
    }

    /// The copies as the provider takes them, borrowed from this state, in
    /// `arena`.
    pub fn held(self: *const SentRules, arena: Allocator) Allocator.Error![]context_contract.HeldRule {
        const result = try arena.alloc(context_contract.HeldRule, self.copies.items.len);
        for (self.copies.items, result) |copy, *entry| {
            entry.* = .{
                .path = copy.path,
                .stamp = copy.stamp,
                .text = copy.text,
                .content_sha256 = copy.content_sha256,
                .root_ref = copy.root_ref,
                .reused_from = copy.reused_from,
            };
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
    const digest: context_contract.ContentSha256 = @splat(0xaa);
    try rules.take(alloc, "<project-rules>", &.{.{ .path = &path, .stamp = 7 }}, .{ .path = &path, .content_sha256 = digest, .stamp = 7 });
    try std.testing.expectEqualStrings("<project-rules>", rules.instructions.?);
    try std.testing.expect(rules.holds("/w/AGENTS.md"));
    try std.testing.expectEqual(@as(?[]u8, null), rules.copies.items[0].text);
    try std.testing.expectEqual(digest, rules.activeRoot().?.content_sha256);

    try std.testing.expect(rules.isSeed("/w/AGENTS.md"));
    try rules.put(alloc, "/w/AGENTS.md", 9, "new text");
    try std.testing.expect(!rules.isSeed("/w/AGENTS.md"));
    try std.testing.expectEqual(@as(usize, 1), rules.copies.items.len);
    try std.testing.expectEqual(@as(u64, 9), rules.copies.items[0].stamp);
    try std.testing.expectEqualStrings("new text", rules.copies.items[0].text.?);

    rules.remove(alloc, "/w/AGENTS.md");
    try std.testing.expect(!rules.holds("/w/AGENTS.md"));
    try std.testing.expect(rules.activeRoot() == null);
}

test "saved rules restore the same instructions and copies, and a restore is not saved again" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    var path = "/w/AGENTS.md".*;
    try rules.take(alloc, "<project-rules>", &.{.{ .path = &path, .stamp = 7 }}, null);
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

test "take frees what it held on every allocation failure" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var path = "/w/AGENTS.md".*;
    const digest: context_contract.ContentSha256 = @splat(0xbb);
    const stamps = [_]context_contract.RuleStamp{.{ .path = &path, .stamp = 3 }};
    const root = context_contract.ActiveRootRule{ .path = &path, .content_sha256 = digest, .stamp = 3 };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: Allocator, entries: []const context_contract.RuleStamp, active_root: context_contract.ActiveRootRule) !void {
            var rules: SentRules = .{};
            defer rules.clear(alloc);
            try rules.put(alloc, "/w/sub/AGENTS.md", 1, "sub");
            try rules.take(alloc, "rules", entries, active_root);
        }
    }.run, .{ &stamps, root });
}

test "scoped rules gate: putCopy preserves reused_from in memory without altering saved format" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var rules: SentRules = .{};
    defer rules.clear(alloc);
    const digest: context_contract.ContentSha256 = @splat(0x5a);
    var p = "/w/pkg2/AGENTS.md".*;
    var ref = "/w/pkg/AGENTS.md".*;
    try rules.putCopy(alloc, .{ .path = &p, .stamp = 7, .content_sha256 = digest, .root_ref = .{ .active = digest }, .reused_from = &ref });
    try std.testing.expect(rules.holdsActiveReference("/w/pkg2/AGENTS.md"));
    const held_items = try rules.held(arena_state.allocator());
    try std.testing.expectEqualStrings("/w/pkg/AGENTS.md", held_items[0].reused_from.?);
    const kept = try rules.saved(arena_state.allocator(), "/w", 0);
    var restored: SentRules = .{};
    defer restored.clear(alloc);
    try restored.restore(alloc, kept);
    try std.testing.expect(!restored.holdsActiveReference("/w/pkg2/AGENTS.md"));
    try std.testing.expectEqual(@as(?[]const u8, null), (try restored.held(arena_state.allocator()))[0].reused_from);
    try rules.put(alloc, "/w/pkg2/AGENTS.md", 8, "replaced");
    try std.testing.expect(!rules.holdsActiveReference("/w/pkg2/AGENTS.md"));
    try std.testing.expectEqual(@as(?[]const u8, null), (try rules.held(arena_state.allocator()))[0].reused_from);
}
