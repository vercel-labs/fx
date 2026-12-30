//! Bounded, thread-safe store of per-team AI Gateway Token Pass knowledge,
//! keyed by `Key` (`token_pass.identity`'s 32-byte lowercase hex hash).
//!
//! All storage lives inline in `Store` with zero heap allocation and is
//! zero-initialized so a module-level default stays in `.bss`. When full,
//! writing a new team with non-default state evicts the least recently updated
//! entry.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const model_catalog = @import("model_catalog.zig");
const token_pass = @import("token_pass.zig");

/// Maximum distinct teams retained in one `Store`, matching the saved-answer
/// cap in `token_pass_memory.zig`.
pub const max_teams: usize = 16;

/// Opaque 32-byte team identity matching `token_pass.identity`.
pub const Key = [token_pass.identity_len]u8;

/// Key used by the single-team process facade in `token_pass_team.zig`.
/// All-zero bytes never collide with `token_pass.identity`, which is lowercase hex.
pub const default_key: Key = @splat(0);

const Entry = struct {
    occupied: bool = false,
    updated_seq: u64 = 0,
    key: Key = default_key,
    /// The team's answer: the one saved from an earlier run, then the ones AI
    /// Gateway gives in this run.
    answer: ?token_pass.Answer = null,
    /// Whether AI Gateway answered in this run: the credits check, `/credits`,
    /// a response Token Pass served, or a no-pass denial.
    heard_this_run: bool = false,
    /// Whether `models` came from a catalog fetched in this run, not from a
    /// copy an earlier run saved.
    marks_fetched_this_run: bool = false,
    /// The models the catalog marks as paid by the team's Token Pass.
    models: token_pass.TeamModels = .{},

    fn catalogAnswers(self: *const Entry) bool {
        return !self.heard_this_run and self.marks_fetched_this_run and self.models.count > 0;
    }

    fn hasPass(self: *const Entry) bool {
        return self.answer == .has_pass or self.catalogAnswers();
    }

    fn isDefault(self: *const Entry) bool {
        return self.answer == null and !self.heard_this_run and self.models.count == 0;
    }
};

pub const Store = struct {
    mutex: std.Io.Mutex = .init,
    // Starts at 0 so a static `Store` stays zero-initialized in `.bss`;
    // `nextSeqLocked` assigns strictly increasing values beginning at 1.
    next_seq: u64 = 0,
    entries: [max_teams]Entry = @splat(.{}),

    pub fn init() Store {
        return .{};
    }

    /// Takes `key`'s answer. `heard` is true for one AI Gateway gave in this
    /// run, and false for the answer saved from an earlier run.
    pub fn publishAnswerFor(self: *Store, key: Key, new_answer: ?token_pass.Answer, heard: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const existing = self.findLocked(key);
        if (existing == null and new_answer == null and !heard) return;
        const entry = existing orelse self.insertLocked(key);
        entry.answer = new_answer;
        if (heard) entry.heard_this_run = true;
        if (entry.isDefault()) {
            entry.* = .{};
        } else {
            entry.updated_seq = self.nextSeqLocked();
        }
    }

    /// Takes the Token Pass models an AI Gateway catalog fetched in this run
    /// marks for `key`. It does not set the answer; see `catalogAnswersFor`.
    pub fn publishCatalogFor(self: *Store, key: Key, entries: []const model_catalog.ModelCatalogEntry) void {
        self.publishMarksFor(key, entries, true);
    }

    /// Takes the Token Pass models a catalog copy an earlier run saved marks
    /// for `key`. They name the models, but answer for the team only once this
    /// run fetches a catalog, so the answer saved for the team stands until then.
    pub fn publishSavedCatalogFor(self: *Store, key: Key, entries: []const model_catalog.ModelCatalogEntry) void {
        self.publishMarksFor(key, entries, false);
    }

    fn publishMarksFor(self: *Store, key: Key, catalog_entries: []const model_catalog.ModelCatalogEntry, fetched_this_run: bool) void {
        var marked: token_pass.TeamModels = .{};
        for (catalog_entries) |item| {
            if (!item.token_pass) continue;
            if (!marked.add(item.id)) debug_trace.logf("token_pass", "catalog mark dropped id_len={d} reason=set_full_or_id_too_long", .{item.id.len});
        }
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const existing = self.findLocked(key);
        if (existing == null and marked.count == 0) return;
        const entry = existing orelse self.insertLocked(key);
        entry.models = marked;
        entry.marks_fetched_this_run = fetched_this_run;
        if (entry.isDefault()) {
            entry.* = .{};
        } else {
            entry.updated_seq = self.nextSeqLocked();
        }
    }

    /// Whether the catalog's marks answer for `key`.
    pub fn catalogAnswersFor(self: *Store, key: Key) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.findLocked(key) orelse return false;
        return entry.catalogAnswers();
    }

    /// Forgets `key`, leaving all other teams unchanged.
    pub fn clearFor(self: *Store, key: Key) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.findLocked(key)) |entry| entry.* = .{};
    }

    /// Forgets every team in the store.
    pub fn clearAll(self: *Store) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.entries) |*entry| {
            if (entry.occupied) entry.* = .{};
        }
        self.next_seq = 0;
    }

    /// A copy of what the store knows of `key`.
    pub fn snapshotFor(self: *Store, key: Key) token_pass.Team {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.findLocked(key) orelse return .{};
        return .{ .has_pass = entry.hasPass(), .models = entry.models };
    }

    /// Whether `key` has Token Pass, as `snapshotFor` says.
    pub fn hasPassFor(self: *Store, key: Key) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.findLocked(key) orelse return false;
        return entry.hasPass();
    }

    /// fx's Token Pass model for a side call, as `token_pass.modelForSideCall`
    /// chooses it for `key`.
    pub fn modelForSideCall(self: *Store, key: Key, call: token_pass.SideCall, session_model: []const u8, fallback_model: []const u8) []const u8 {
        const current = self.snapshotFor(key);
        return token_pass.modelForSideCall(call, session_model, fallback_model, &current);
    }

    /// The Token Pass model that retries a summary, as
    /// `token_pass.compactionFallback` chooses it for `key`.
    pub fn compactionFallback(self: *Store, key: Key, primary: []const u8) ?[]const u8 {
        const current = self.snapshotFor(key);
        return token_pass.compactionFallback(primary, &current);
    }

    /// Whether `key`'s Token Pass pays for `model`.
    pub fn paysFor(self: *Store, key: Key, model: []const u8) bool {
        const current = self.snapshotFor(key);
        return current.paysFor(model);
    }

    fn findLocked(self: *Store, key: Key) ?*Entry {
        for (&self.entries) |*entry| {
            if (entry.occupied and std.mem.eql(u8, &entry.key, &key)) return entry;
        }
        return null;
    }

    /// Caller must have already verified `key` is not present.
    fn insertLocked(self: *Store, key: Key) *Entry {
        var oldest: *Entry = &self.entries[0];
        for (&self.entries) |*entry| {
            if (!entry.occupied) {
                entry.* = .{ .occupied = true, .key = key };
                return entry;
            }
            if (entry.updated_seq < oldest.updated_seq) oldest = entry;
        }
        oldest.* = .{ .occupied = true, .key = key };
        return oldest;
    }

    fn nextSeqLocked(self: *Store) u64 {
        self.next_seq += 1;
        return self.next_seq;
    }
};

fn testTeamKey(account: []const u8, team: []const u8) Key {
    var buf: Key = undefined;
    _ = token_pass.identity(&buf, .login, account, team);
    return buf;
}

test "token pass store: isolates teams and keeps default_key distinct from real identities" {
    var store: Store = .init();
    const team_a = testTeamKey("acct-1", "team-a");
    const team_b = testTeamKey("acct-1", "team-b");

    try std.testing.expect(!std.mem.eql(u8, &default_key, &team_a));
    try std.testing.expect(!store.hasPassFor(team_a));
    try std.testing.expect(!store.hasPassFor(team_b));
    try std.testing.expect(!store.catalogAnswersFor(team_a));

    var entries_a = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("deepseek/deepseek-v4.1-flash"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("zai/glm-5.3-flash"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("openai/gpt-6-sol"), .model_type = @constCast("language") },
    };
    var entries_b = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("acme/team-b-model"), .model_type = @constCast("language"), .token_pass = true },
    };

    store.publishCatalogFor(team_a, &entries_a);
    store.publishAnswerFor(team_b, .no_pass, true);
    store.publishCatalogFor(team_b, &entries_b);

    try std.testing.expect(store.catalogAnswersFor(team_a));
    try std.testing.expect(store.hasPassFor(team_a));
    try std.testing.expect(store.paysFor(team_a, "zai/glm-5.3"));
    try std.testing.expect(!store.paysFor(team_a, "acme/team-b-model"));
    try std.testing.expect(!store.paysFor(team_a, "openai/gpt-6-sol"));

    try std.testing.expect(!store.catalogAnswersFor(team_b));
    try std.testing.expect(!store.hasPassFor(team_b));
    try std.testing.expect(!store.paysFor(team_b, "acme/team-b-model"));
    try std.testing.expectEqual(@as(u8, 1), store.snapshotFor(team_b).models.count);

    try std.testing.expect(!store.hasPassFor(default_key));
    try std.testing.expectEqual(@as(u8, 0), store.snapshotFor(default_key).models.count);
}

test "token pass store: publishSavedCatalogFor names models without answering over publishAnswerFor" {
    var store: Store = .init();
    const team_a = testTeamKey("acct-1", "team-a");
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };

    store.publishAnswerFor(team_a, .no_pass, false);
    store.publishSavedCatalogFor(team_a, &entries);
    try std.testing.expect(!store.catalogAnswersFor(team_a));
    try std.testing.expect(!store.hasPassFor(team_a));
    try std.testing.expectEqual(@as(u8, 1), store.snapshotFor(team_a).models.count);

    // A catalog fetched in this run overrides a saved answer until AI Gateway answers in this run.
    store.publishCatalogFor(team_a, &entries);
    try std.testing.expect(store.catalogAnswersFor(team_a));
    try std.testing.expect(store.paysFor(team_a, "zai/glm-5.3"));

    // A live answer in this run beats the catalog marks while retaining the model list.
    store.publishAnswerFor(team_a, .no_pass, true);
    try std.testing.expect(!store.catalogAnswersFor(team_a));
    try std.testing.expect(!store.hasPassFor(team_a));
    try std.testing.expectEqual(@as(u8, 1), store.snapshotFor(team_a).models.count);

    // A later saved (unheard) answer does not undo `heard_this_run`.
    store.publishAnswerFor(team_a, .no_pass, false);
    try std.testing.expect(!store.catalogAnswersFor(team_a));

    // A live empty catalog clears marks without dropping an explicit saved `has_pass`.
    store.clearFor(team_a);
    store.publishAnswerFor(team_a, .has_pass, false);
    entries[0].token_pass = false;
    store.publishCatalogFor(team_a, &entries);
    try std.testing.expect(!store.catalogAnswersFor(team_a));
    try std.testing.expect(store.hasPassFor(team_a));
    try std.testing.expect(!store.paysFor(team_a, "zai/glm-5.3"));
}

test "token pass store: modelForSideCall and compactionFallback stay scoped per team" {
    var store: Store = .init();
    const team_a = testTeamKey("acct-1", "team-a");
    const team_b = testTeamKey("acct-1", "team-b");

    var entries_a = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("deepseek/deepseek-v4.1-flash"), .model_type = @constCast("language"), .token_pass = true },
        .{ .id = @constCast("zai/glm-5.3-flash"), .model_type = @constCast("language"), .token_pass = true },
    };
    store.publishAnswerFor(team_a, .has_pass, true);
    store.publishCatalogFor(team_a, &entries_a);

    try std.testing.expectEqualStrings(
        "deepseek/deepseek-v4.1-flash",
        store.modelForSideCall(team_a, .review, "zai/glm-5.3", "fallback/model"),
    );
    try std.testing.expectEqualStrings(
        "zai/glm-5.3-flash",
        store.modelForSideCall(team_a, .title, "zai/glm-5.3", "fallback/model"),
    );
    try std.testing.expectEqualStrings(
        "zai/glm-5.3-flash",
        store.modelForSideCall(team_a, .vision, "zai/glm-5.3", "fallback/model"),
    );
    try std.testing.expectEqualStrings(
        "deepseek/deepseek-v4.1-flash",
        store.compactionFallback(team_a, "zai/glm-5.3").?,
    );
    try std.testing.expectEqualStrings(
        "zai/glm-5.3",
        store.compactionFallback(team_a, "deepseek/deepseek-v4.1-flash").?,
    );

    try std.testing.expectEqualStrings(
        "fallback/model",
        store.modelForSideCall(team_b, .review, "zai/glm-5.3", "fallback/model"),
    );
    try std.testing.expect(store.compactionFallback(team_b, "zai/glm-5.3") == null);
}

test "token pass store: clearFor isolates other teams and clearAll resets everything" {
    var store: Store = .init();
    const team_a = testTeamKey("acct-1", "team-a");
    const team_b = testTeamKey("acct-1", "team-b");
    const team_c = testTeamKey("acct-1", "team-c");

    store.publishAnswerFor(team_a, .has_pass, true);
    store.publishAnswerFor(team_b, .has_pass, true);

    store.clearFor(team_a);
    store.clearFor(team_c);
    try std.testing.expect(!store.hasPassFor(team_a));
    try std.testing.expect(store.hasPassFor(team_b));

    store.clearAll();
    try std.testing.expect(!store.hasPassFor(team_a));
    try std.testing.expect(!store.hasPassFor(team_b));
}

test "token pass store: 17th team evicts oldest updated and absent default writes do not evict" {
    var store: Store = .init();
    var keys: [max_teams + 2]Key = undefined;
    for (&keys, 0..) |*key, i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.mem.print(&name_buf, "team-{d}", .{i});
        key.* = testTeamKey("acct-1", name);
    }

    var marked = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    for (0..max_teams) |i| {
        store.publishAnswerFor(keys[i], .has_pass, true);
    }
    // Refresh keys[0] in place; keys[1] becomes the oldest updated.
    store.publishCatalogFor(keys[0], &marked);
    for (0..max_teams) |i| {
        try std.testing.expect(store.hasPassFor(keys[i]));
    }

    // Publishing default-only state for an absent team does not evict an active team.
    store.publishAnswerFor(keys[max_teams], null, false);
    store.publishSavedCatalogFor(keys[max_teams], &.{});
    try std.testing.expect(store.hasPassFor(keys[1]));

    // Inserting the 17th distinct team evicts keys[1], keeping keys[0] and keys[2..16].
    store.publishAnswerFor(keys[max_teams], .no_pass, true);
    try std.testing.expect(!store.hasPassFor(keys[1]));
    try std.testing.expect(store.hasPassFor(keys[0]));
    try std.testing.expect(store.paysFor(keys[0], "zai/glm-5.3"));
    for (2..max_teams) |i| {
        try std.testing.expect(store.hasPassFor(keys[i]));
    }

    // Inserting an 18th distinct team evicts keys[2], while keys[16]'s `heard_this_run` stays intact.
    store.publishCatalogFor(keys[max_teams], &marked);
    try std.testing.expect(!store.catalogAnswersFor(keys[max_teams]));
    store.publishAnswerFor(keys[max_teams + 1], .has_pass, false);
    try std.testing.expect(!store.hasPassFor(keys[2]));
    try std.testing.expect(store.hasPassFor(keys[max_teams + 1]));
}
