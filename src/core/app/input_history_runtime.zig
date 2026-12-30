const std = @import("std");
const collections = @import("../shared/collections.zig");
const prompt_history_store = @import("../session/prompt_history_store.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const max_loaded_entries: usize = 100;

/// Combines a resumed session's saved user turns with its session-scoped
/// durable history entries into chronological composer recall order (at most
/// `limit` entries, without consecutive duplicates).
///
/// Pre-`durable` user turns fill in history for sessions created before
/// `session_id` tracking, newly forked sessions, and turns aged out by
/// compaction. Only the person's own non-empty text-only prompts join recall
/// (`RULES S2`).
///
/// Caller frees the returned slice with `alloc.free`; each string borrows from
/// `history` or `durable`.
noinline fn mergeResumedTexts(
    alloc: Allocator,
    history: []const types.HistoryTurn,
    durable: []const prompt_history_store.LoadedPromptHistoryEntry,
    limit: usize,
) ![]const []const u8 {
    if (limit == 0) return alloc.alloc([]const u8, 0);

    var pre_turns: collections.List([]const u8) = .empty;
    defer pre_turns.deinit(alloc);
    const first_durable_ts: ?i64 = if (durable.len > 0) durable[0].timestamp_ms else null;

    for (history) |turn| {
        const user = switch (turn) {
            .assistant => |entry| entry.user,
            .interrupted => |entry| entry.user,
            .compacted_summary => continue,
        };
        if (user.author != .user) continue;
        if (user.images.len > 0) continue;
        if (std.mem.trim(u8, user.text, " \t\r\n").len == 0) continue;
        if (first_durable_ts) |ts| {
            if (user.sent_at_ms > 0 and user.sent_at_ms > ts) continue;
        }
        if (pre_turns.items.len > 0 and std.mem.eql(u8, pre_turns.items[pre_turns.items.len - 1], user.text)) {
            continue;
        }
        try pre_turns.append(alloc, user.text);
    }

    // Smallest `prefix_len` such that `pre_turns[prefix_len..]` is a
    // subsequence of `durable`, so turns already present in `durable` are not
    // repeated before it.
    var prefix_len = pre_turns.items.len;
    var di = durable.len;
    while (prefix_len > 0 and di > 0) {
        di -= 1;
        if (std.mem.eql(u8, pre_turns.items[prefix_len - 1], durable[di].text)) {
            prefix_len -= 1;
        }
    }

    var combined: collections.List([]const u8) = .empty;
    defer combined.deinit(alloc);
    try combined.ensureTotalCapacity(alloc, prefix_len + durable.len);
    for (pre_turns.items[0..prefix_len]) |text| {
        if (combined.items.len > 0 and std.mem.eql(u8, combined.items[combined.items.len - 1], text)) continue;
        combined.appendAssumeCapacity(text);
    }
    for (durable) |entry| {
        if (combined.items.len > 0 and std.mem.eql(u8, combined.items[combined.items.len - 1], entry.text)) continue;
        combined.appendAssumeCapacity(entry.text);
    }

    const start = combined.items.len -| limit;
    return alloc.dupe([]const u8, combined.items[start..]);
}

pub fn HistoryRuntime(comptime App: type) type {
    return struct {
        pub fn installPromptHistory(
            app: *App,
            entries: []const prompt_history_store.LoadedPromptHistoryEntry,
        ) !void {
            var texts: collections.List([]const u8) = .empty;
            defer texts.deinit(app.alloc);
            try texts.ensureTotalCapacity(app.alloc, entries.len);
            for (entries) |entry| texts.appendAssumeCapacity(entry.text);
            try app.input_runtime.composer_history.installTextEntries(
                app.alloc,
                texts.items,
            );
        }

        pub fn loadAndInstallPromptHistory(app: *App) !void {
            const entries = try app.prompt_history.loadRecent(
                app.alloc,
                app.workspace_root,
                max_loaded_entries,
            );
            defer prompt_history_store.freeLoadedEntries(app.alloc, entries);
            try installPromptHistory(app, entries);
        }

        /// Loads and installs prompt history scoped to `session_id`, backfilling
        /// earlier saved user turns from `history` when needed. When the resumed
        /// session has no text prompts or commands of its own (for example, an
        /// image-only session), falls back to the workspace's recent history.
        pub fn loadAndInstallSessionPromptHistory(
            app: *App,
            session_id: []const u8,
            history: []const types.HistoryTurn,
        ) !void {
            if (!app.prompt_history.enabled) {
                app.input_runtime.composer_history.clear(app.alloc);
                return;
            }
            const entries = try app.prompt_history.loadRecentForSession(
                app.alloc,
                session_id,
                max_loaded_entries,
            );
            defer prompt_history_store.freeLoadedEntries(app.alloc, entries);
            const texts = try mergeResumedTexts(app.alloc, history, entries, max_loaded_entries);
            defer app.alloc.free(texts);
            if (texts.len == 0) {
                try loadAndInstallPromptHistory(app);
                return;
            }
            try app.input_runtime.composer_history.installTextEntries(app.alloc, texts);
        }

        /// Fallback installer when the durable store cannot be read: installs
        /// only the resumed session's own saved user turns.
        pub fn installSessionTurnsFallback(
            app: *App,
            history: []const types.HistoryTurn,
        ) !void {
            if (!app.prompt_history.enabled) {
                app.input_runtime.composer_history.clear(app.alloc);
                return;
            }
            const texts = try mergeResumedTexts(app.alloc, history, &.{}, max_loaded_entries);
            defer app.alloc.free(texts);
            try app.input_runtime.composer_history.installTextEntries(app.alloc, texts);
        }
    };
}

fn testUserTurn(text: []const u8, author: types.MessageAuthor, sent_at_ms: i64) types.HistoryTurn {
    return .{
        .assistant = .{
            .user = .{
                .text = @constCast(text),
                .author = author,
                .sent_at_ms = sent_at_ms,
            },
            .assistant = @constCast("ok"),
        },
    };
}

test "mergeResumedTexts keeps only user text prompts when durable session history is empty" {
    const alloc = std.testing.allocator;
    const img = [_]types.ImageAttachment{.{ .id = 1, .path = @constCast("/tmp/a.png"), .media_type = @constCast("image/png") }};
    const history = [_]types.HistoryTurn{
        .{ .compacted_summary = .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 } },
        testUserTurn("first prompt", .user, 10),
        testUserTurn("parent task", .parent, 20),
        testUserTurn("child report", .child, 30),
        testUserTurn("   \n\t ", .user, 40),
        .{ .assistant = .{
            .user = .{ .text = @constCast("describe [Image #1]"), .images = @constCast(&img), .sent_at_ms = 50 },
            .assistant = @constCast("ok"),
        } },
        testUserTurn("first prompt", .user, 60),
        .{ .interrupted = .{
            .user = .{ .text = @constCast("interrupted prompt"), .author = .user, .sent_at_ms = 70 },
            .terminal_reason = .cancelled,
        } },
    };

    const merged = try mergeResumedTexts(alloc, &history, &.{}, 100);
    defer alloc.free(merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("first prompt", merged[0]);
    try std.testing.expectEqualStrings("interrupted prompt", merged[1]);
}

test "mergeResumedTexts backfills pre-upgrade turns without duplicating durable entries or headless turns" {
    const alloc = std.testing.allocator;
    const history = [_]types.HistoryTurn{
        testUserTurn("old-1", .user, 50),
        testUserTurn("old-2", .user, 80),
        testUserTurn("new-1", .user, 200),
        testUserTurn("headless-ask", .user, 300),
    };
    const durable = [_]prompt_history_store.LoadedPromptHistoryEntry{
        .{ .text = @constCast("new-1"), .timestamp_ms = 199 },
        .{ .text = @constCast("/help"), .timestamp_ms = 250 },
        .{ .text = @constCast("new-2"), .timestamp_ms = 400 },
    };

    const merged = try mergeResumedTexts(alloc, &history, &durable, 100);
    defer alloc.free(merged);
    try std.testing.expectEqual(@as(usize, 5), merged.len);
    try std.testing.expectEqualStrings("old-1", merged[0]);
    try std.testing.expectEqualStrings("old-2", merged[1]);
    try std.testing.expectEqualStrings("new-1", merged[2]);
    try std.testing.expectEqualStrings("/help", merged[3]);
    try std.testing.expectEqualStrings("new-2", merged[4]);

    // Same-millisecond timestamp match and zero-timestamp fixtures deduplicate cleanly.
    const no_ts_history = [_]types.HistoryTurn{
        testUserTurn("old-1", .user, 0),
        testUserTurn("new-1", .user, 0),
    };
    const no_ts_merged = try mergeResumedTexts(alloc, &no_ts_history, &durable, 100);
    defer alloc.free(no_ts_merged);
    try std.testing.expectEqual(@as(usize, 4), no_ts_merged.len);
    try std.testing.expectEqualStrings("old-1", no_ts_merged[0]);
    try std.testing.expectEqualStrings("new-1", no_ts_merged[1]);
    try std.testing.expectEqualStrings("/help", no_ts_merged[2]);
    try std.testing.expectEqualStrings("new-2", no_ts_merged[3]);
}

test "mergeResumedTexts laws hold across random turn and durable histories" {
    const alloc = std.testing.allocator;
    const vocab = [_][]const u8{ "a", "b", "c", "/help", "/model", "yes" };
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rand = prng.random();

    for (0..200) |_| {
        const h_len = rand.uintLessThan(usize, 12);
        const d_len = rand.uintLessThan(usize, 12);
        const limit = rand.uintLessThan(usize, 10);

        var history: std.ArrayList(types.HistoryTurn) = .empty;
        defer history.deinit(alloc);
        var ts: i64 = 10;
        for (0..h_len) |_| {
            ts += @intCast(rand.uintLessThan(u8, 20));
            const author: types.MessageAuthor = switch (rand.uintLessThan(u8, 4)) {
                0 => .parent,
                1 => .child,
                else => .user,
            };
            const text = if (rand.uintLessThan(u8, 6) == 0) "  " else vocab[rand.uintLessThan(usize, vocab.len)];
            try history.append(alloc, testUserTurn(text, author, if (rand.boolean()) ts else 0));
        }

        var durable: std.ArrayList(prompt_history_store.LoadedPromptHistoryEntry) = .empty;
        defer durable.deinit(alloc);
        var d_ts: i64 = @intCast(10 + rand.uintLessThan(u8, 100));
        for (0..d_len) |_| {
            d_ts += @intCast(1 + rand.uintLessThan(u8, 20));
            const text = vocab[rand.uintLessThan(usize, vocab.len)];
            if (durable.items.len > 0 and std.mem.eql(u8, durable.items[durable.items.len - 1].text, text)) continue;
            try durable.append(alloc, .{ .text = @constCast(text), .timestamp_ms = d_ts });
        }

        const merged = try mergeResumedTexts(alloc, history.items, durable.items, limit);
        defer alloc.free(merged);

        // Law 1: bounded by `limit`.
        try std.testing.expect(merged.len <= limit);
        // Law 2: never emits consecutive identical entries.
        if (merged.len > 1) {
            for (1..merged.len) |i| {
                try std.testing.expect(!std.mem.eql(u8, merged[i - 1], merged[i]));
            }
        }
        // Law 3: when all durable entries fit in `limit`, durable entries appear as the exact suffix.
        if (durable.items.len <= limit) {
            try std.testing.expect(merged.len >= durable.items.len);
            const offset = merged.len - durable.items.len;
            for (durable.items, 0..) |entry, i| {
                try std.testing.expectEqualStrings(entry.text, merged[offset + i]);
            }
        }
    }
}

test "HistoryRuntime.loadAndInstallSessionPromptHistory isolates sessions and respects disabled setting" {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    const composer_history = @import("../input/composer_history.zig");
    const prompt_history_runtime = @import("prompt_history_runtime.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const FakeApp = struct {
        alloc: Allocator,
        workspace_root: []const u8 = "/tmp/ws",
        prompt_history: prompt_history_runtime.PromptHistoryRuntime = .{},
        input_runtime: struct {
            composer_history: composer_history.State = .{},
        } = .{},

        fn deinit(self: *@This()) void {
            self.prompt_history.deinit(self.alloc);
            self.input_runtime.composer_history.deinit(self.alloc);
        }
    };

    var app: FakeApp = .{ .alloc = alloc };
    defer app.deinit();
    _ = try app.prompt_history.initialize(alloc, home, true, true);
    _ = app.prompt_history.recordAccepted(alloc, 100, "/tmp/ws", "sess-a", "prompt A");
    _ = app.prompt_history.recordAccepted(alloc, 110, "/tmp/ws", "sess-a", "/help");
    _ = app.prompt_history.recordAccepted(alloc, 120, "/tmp/ws", "sess-b", "prompt B");

    const History = HistoryRuntime(FakeApp);
    // Start with workspace history installed (contains prompt B last), then resume sess-a.
    try History.loadAndInstallPromptHistory(&app);
    try std.testing.expectEqualStrings("prompt B", app.input_runtime.composer_history.entryText(app.input_runtime.composer_history.count() - 1).?);

    const turns_a = [_]types.HistoryTurn{testUserTurn("prompt A", .user, 101)};
    try History.loadAndInstallSessionPromptHistory(&app, "sess-a", &turns_a);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings("prompt A", app.input_runtime.composer_history.entryText(0).?);
    try std.testing.expectEqualStrings("/help", app.input_runtime.composer_history.entryText(1).?);

    // A resumed session with no text prompts of its own (for example, an
    // image-only turn) falls back to the workspace's recent history.
    const image_only_turns = [_]types.HistoryTurn{testUserTurn("   ", .user, 130)};
    try History.loadAndInstallSessionPromptHistory(&app, "sess-image-only", &image_only_turns);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings("prompt B", app.input_runtime.composer_history.entryText(2).?);

    // Fallback installs only the session's own saved user turns.
    const turns_legacy = [_]types.HistoryTurn{
        testUserTurn("legacy turn", .user, 10),
        testUserTurn("subagent msg", .child, 20),
    };
    try History.installSessionTurnsFallback(&app, &turns_legacy);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.composer_history.count());
    try std.testing.expectEqualStrings("legacy turn", app.input_runtime.composer_history.entryText(0).?);

    // Disabled history clears composer recall instead of leaking the previous session.
    app.prompt_history.disable();
    try History.loadAndInstallSessionPromptHistory(&app, "sess-b", &turns_a);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.composer_history.count());
}
