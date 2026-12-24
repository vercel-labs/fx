//! Projection reuse tests: random store mutations, shadows, omissions, swaps, and footer changes.
const std = @import("std");
const runtime_mod = @import("runtime.zig");
const transcript_store = @import("store.zig");
const source_preparation = @import("source_preparation.zig");
const frozen_prefix = @import("frozen_prefix.zig");
const derived = @import("derived/derived.zig");
const resume_projection = @import("resume_projection.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const types = @import("../../core/shared/types.zig");

const TranscriptRuntime = runtime_mod.TranscriptRuntime;
const Allocator = std.mem.Allocator;
const TranscriptEntry = transcript_blocks.TranscriptEntry;

fn testRuntime() TranscriptRuntime {
    return .{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
}
fn prepare(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    var source = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    source.deinit(alloc);
}
fn expectSameAsFull(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    var resumed = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    defer resumed.deinit(alloc);
    alloc.free(try source_preparation.renderCompactTranscriptBytes(runtime, alloc));
    var empty: frozen_prefix.FrozenPrefix = .{};
    defer empty.deinit();
    const previous_prefix = runtime.frozen_prefix_source;
    runtime.frozen_prefix_source = &empty;
    defer runtime.frozen_prefix_source = previous_prefix;
    var empty_derived: derived.Derived = .{};
    defer empty_derived.deinit();
    const previous_derived = runtime.derived_source;
    runtime.derived_source = &empty_derived;
    defer runtime.derived_source = previous_derived;
    var full = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    defer full.deinit(alloc);
    try std.testing.expectEqual(full.flow_prefix.len, resumed.flow_prefix.len);
    var expected = full;
    expected.flow_prefix = resumed.flow_prefix;
    try std.testing.expectEqualDeep(expected, resumed);
}
const Builds = struct {
    builds: usize,
    entries: usize,
    fn start() Builds {
        return .{ .builds = source_preparation.projection_builds_for_test, .entries = source_preparation.projection_entries_built_for_test };
    }
    fn count(self: Builds) usize {
        return source_preparation.projection_builds_for_test - self.builds;
    }
    fn entriesRead(self: Builds) usize {
        return source_preparation.projection_entries_built_for_test - self.entries;
    }
};

fn writePrompt(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, text: []const u8) !void {
    const owned = try alloc.dupe(u8, text);
    defer alloc.free(owned);
    _ = try runtime.writeUserPromptCard(alloc, metrics, .{ .text = owned }, runtime.notebook.entries.items.len > 0, &.{});
}
fn addRows(alloc: Allocator, runtime: *TranscriptRuntime, prefix: []const u8, count: usize) !void {
    var buf: [128]u8 = undefined;
    for (0..count) |i| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "● {s} {d}\n", .{ prefix, i }), .tool_status);
    }
}
const Scenario = struct {
    target_ids: [96]u32 = undefined,
    target_count: usize = 0,
    pinned_ids: [32]u32 = undefined,
    pinned_count: usize = 0,
    prompt_count: usize = 0,

    fn recordTarget(self: *Scenario, id: u32) void {
        if (self.target_count < self.target_ids.len) {
            self.target_ids[self.target_count] = id;
            self.target_count += 1;
        }
    }
    fn recordPinned(self: *Scenario, id: u32) void {
        if (self.pinned_count < self.pinned_ids.len) {
            self.pinned_ids[self.pinned_count] = id;
            self.pinned_count += 1;
        }
    }
    fn removeTarget(self: *Scenario, id: u32) void {
        for (self.target_ids[0..self.target_count], 0..) |candidate, index| {
            if (candidate != id) continue;
            self.target_ids[index] = self.target_ids[self.target_count - 1];
            self.target_count -= 1;
            return;
        }
    }
};

fn generateScenario(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, rng: std.Random, min_entries: usize) !Scenario {
    var scenario: Scenario = .{};
    const visible_turns = if (min_entries == 0) 0 else 2 + rng.uintLessThan(usize, 2);
    try writePrompt(alloc, runtime, metrics, "Hidden prompt");
    scenario.prompt_count += 1;
    try runtime.resetVisualEpoch(alloc, "● Welcome after clear\n");
    var did_steer = false;
    for (0..visible_turns) |turn| {
        var buf: [96]u8 = undefined;
        try writePrompt(alloc, runtime, metrics, try std.mem.print(&buf, "Prompt {d}", .{turn}));
        scenario.prompt_count += 1;
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "● Resumed row {d}\n", .{turn}), .tool_status);
        if (!did_steer and scenario.prompt_count < 9) {
            try writePrompt(alloc, runtime, metrics, "Steering message");
            scenario.prompt_count += 1;
            did_steer = true;
        }
        _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 800 + turn });
    }
    const hidden_mark = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 100 });
    _ = runtime.hideEntryInline(hidden_mark);
    try writePrompt(alloc, runtime, metrics, "Final prompt");
    scenario.prompt_count += 1;
    const pending = types.ToolLifecycleId{ .turn_id = 900, .call_id = "pending" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = pending,
        .presentation_group_id = .{ .turn_id = 900, .anchor_step_id = 1 },
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 1\"}",
    } });
    const other = types.ToolLifecycleId{ .turn_id = 901, .call_id = "other" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = other,
        .presentation_group_id = .{ .turn_id = 901, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = other, .outcome = .{ .kind = .completed, .summary = "Ran make" } } });
    const pinned = try transcript_store.appendPinnedToolStatusAtomic(runtime, alloc, "● Pinned 0\n");
    scenario.recordPinned(pinned);
    for (0..2) |i| {
        var buf: [64]u8 = undefined;
        const raw = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "● Target {d}\n", .{i}), .tool_status);
        scenario.recordTarget(raw);
    }
    const fold = types.ToolLifecycleId{ .turn_id = 902, .call_id = "fold" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = fold,
        .presentation_group_id = .{ .turn_id = 902, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf lines\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, metrics, .{}, fold, .stdout, "out0\nout1\nout2\nout3\nout4\nout5\nout6\n", true);
    var filler: usize = 0;
    while (runtime.notebook.entries.items.len < min_entries) : (filler += 1) {
        var buf: [64]u8 = undefined;
        const raw = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "● Filler {d}\n", .{filler}), .tool_status);
        scenario.recordTarget(raw);
    }
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 1200 });
    return scenario;
}
fn hasVisibleToolRowBefore(entries: []const TranscriptEntry, end: usize) bool {
    for (entries[0..@min(end, entries.len)]) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status and transcript_blocks.isEntryVisibleInCompactPresentation(entry)) return true;
    }
    return false;
}
const Ids = struct {
    ids: [96]u32 = undefined,
    len: usize = 0,
};

fn snapshot(runtime: *const TranscriptRuntime) Ids {
    var result: Ids = .{ .len = runtime.notebook.entries.items.len };
    for (runtime.notebook.entries.items, 0..) |entry, index| result.ids[index] = entry.id();
    return result;
}

fn expectedTurnStart(entries: []const TranscriptEntry, index: usize) usize {
    if (entries.len == 0) return 0;
    const x = @min(index, entries.len - 1);
    const visible = transcript_blocks.isEntryVisibleInCompactPresentation;
    const starts_user = entries[x] == .user_turn and visible(entries[x]);
    var base: usize = if (starts_user) x else 0;
    if (!starts_user) {
        var i = x;
        while (i > 0) {
            i -= 1;
            const entry = entries[i];
            if (!visible(entry)) continue;
            if (entry == .user_turn) {
                base = i;
                break;
            }
            const raw = derived.rawClass(entry) orelse continue;
            if (raw == .turn_summary or raw == .turn_cancellation) {
                base = i + 1;
                break;
            }
        }
    }
    for (entries[@min(base, entries.len)..]) |entry| {
        if (derived.rawClass(entry) != .turn_summary or !visible(entry)) continue;
        var i = x;
        while (i > 0) {
            i -= 1;
            const raw = derived.rawClass(entries[i]);
            if (visible(entries[i]) and (raw == .turn_summary or raw == .turn_cancellation)) return i + 1;
        }
        return 0;
    }
    return base;
}

const Counts = struct {
    change2_reuse: usize = 0,
    queued_only: usize = 0,
    shadow_reuse: usize = 0,
    omitted: usize = 0,
};

fn preparedReuses(runtime: *const TranscriptRuntime, before_len: usize, builds: Builds) bool {
    if (builds.count() != 1) return false;
    const read = builds.entriesRead();
    if (read >= before_len) return false;
    const start = before_len - read;
    return start > 0 and hasVisibleToolRowBefore(runtime.notebook.entries.items, start);
}

fn oldRuleZero(alloc: Allocator, memo: *const derived.Memo, before: *const Ids, entries: []const TranscriptEntry) bool {
    if (before.len > entries.len) return true;
    for (before.ids[0..before.len], entries[0..before.len]) |id, entry| if (id != entry.id()) return true;
    const own = memo.alloc orelse return true;
    if (own.ptr != alloc.ptr or own.vtable != alloc.vtable) return true;
    const count = @min(memo.ids.items.len, entries.len);
    return count == 0 or memo.ids.items[count - 1] != entries[count - 1].id();
}

fn recordStep(alloc: Allocator, runtime: *TranscriptRuntime, before: *const Ids, counts: *Counts) !void {
    const entries = runtime.notebook.entries.items;
    try std.testing.expect(entries.len <= 120);
    const memo = &runtime.notebook.derived.memo;
    const old_zero = oldRuleZero(alloc, memo, before, entries) or runtime.notebook.derived.floors.actions == 0;
    const common = @min(before.len, entries.len);
    var divergence = common;
    for (0..common) |index| if (before.ids[index] != entries[index].id()) {
        divergence = index;
        break;
    };
    if ((divergence < common or before.len > entries.len) and entries.len > 0) {
        const x = if (divergence == 0) 0 else @min(divergence - 1, entries.len - 1);
        try std.testing.expectEqual(expectedTurnStart(entries, x), derived.turnStart(entries, x));
    }
    const total = entries.len;
    const builds = Builds.start();
    try prepare(alloc, runtime);
    if (preparedReuses(runtime, total, builds) and old_zero) counts.change2_reuse += 1;
}

fn pickTarget(scenario: *const Scenario, rng: std.Random) ?u32 {
    if (scenario.target_count == 0) return null;
    return scenario.target_ids[rng.uintLessThan(usize, scenario.target_count)];
}

fn prepareOmitting(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    var id: ?u32 = null;
    var index = runtime.notebook.entries.items.len;
    while (index > 0) {
        index -= 1;
        const entry = runtime.notebook.entries.items[index];
        if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status and transcript_blocks.isEntryVisibleInCompactPresentation(entry)) {
            id = entry.id();
            break;
        }
    }
    const omitted = id orelse return;
    var source = try source_preparation.prepareTranscriptSourceOmittingToolGroupEntry(runtime, alloc, omitted);
    source.deinit(alloc);
}

const CallState = enum { queued, running, done };
const Call = struct { id: types.ToolLifecycleId, group: types.ToolPresentationGroupId, state: CallState };
const Calls = struct {
    items: [24]Call = undefined,
    count: usize = 0,
    seq: u64 = 1000,

    fn add(self: *Calls, alloc: Allocator, runtime: *TranscriptRuntime) !bool {
        if (runtime.notebook.entries.items.len >= 40) return false;
        var chosen: ?*Call = null;
        for (self.items[0..self.count]) |*item| if (item.state == .done) {
            chosen = item;
            break;
        };
        if (chosen == null) {
            if (self.count >= self.items.len) return false;
            chosen = &self.items[self.count];
            self.count += 1;
        }
        self.seq += 1;
        const id = types.ToolLifecycleId{ .turn_id = self.seq, .call_id = "run" };
        const group = types.ToolPresentationGroupId{ .turn_id = self.seq, .anchor_step_id = 1 };
        _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = id,
            .presentation_group_id = group,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"make\"}",
        } });
        chosen.?.* = .{ .id = id, .group = group, .state = .queued };
        return true;
    }

    fn pick(self: *Calls, rng: std.Random, want: ?CallState) ?*Call {
        var pool: [24]usize = undefined;
        var n: usize = 0;
        for (self.items[0..self.count], 0..) |item, index| if (want == null or item.state == want.?) {
            pool[n] = index;
            n += 1;
        };
        if (n == 0) return null;
        return &self.items[pool[rng.uintLessThan(usize, n)]];
    }
};
const Op = enum { insert, drop, move_end, hide, update, queued_start, queued_run, running_done, cancel, budget, new_turn, summary, omitted, shadow_commit };
const op_weights = [_]usize{ 65, 65, 45, 1, 1, 2, 3, 1, 1, 92, 1, 1, 1, 3 };

fn pickOp(rng: std.Random) Op {
    var total: usize = 0;
    for (op_weights) |weight| total += weight;
    var pick = rng.uintLessThan(usize, total);
    const ops = std.enums.values(Op);
    for (ops, op_weights) |op, weight| {
        if (pick < weight) return op;
        pick -= weight;
    }
    return .insert;
}

fn runRuntime(alloc: Allocator, rng: std.Random, counts: *Counts) !void {
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    var scenario = try generateScenario(alloc, &runtime, &metrics, rng, 30);
    if (scenario.prompt_count < 4 or scenario.prompt_count > 10) return error.TurnCountOutOfRange;
    try prepare(alloc, &runtime);
    var calls: Calls = .{};
    calls.items[0] = .{
        .id = .{ .turn_id = 900, .call_id = "pending" },
        .group = .{ .turn_id = 900, .anchor_step_id = 1 },
        .state = .queued,
    };
    calls.count = 1;
    for (0..100) |step| {
        switch (pickOp(rng)) {
            .insert => {
                if (runtime.notebook.entries.items.len >= 40) continue;
                const anchor = pickTarget(&scenario, rng) orelse continue;
                const before = snapshot(&runtime);
                var buf: [64]u8 = undefined;
                const bytes = try alloc.dupe(u8, try std.mem.print(&buf, "● Inserted {d}\n", .{step}));
                const inserted = (try runtime.insertRawBytesEntryClassifiedAfter(alloc, anchor, bytes, .tool_status)) orelse {
                    alloc.free(bytes);
                    continue;
                };
                scenario.recordTarget(inserted);
                try recordStep(alloc, &runtime, &before, counts);
            },
            .drop => {
                if (runtime.notebook.entries.items.len <= 28) continue;
                const dropped = pickTarget(&scenario, rng) orelse continue;
                const before = snapshot(&runtime);
                const changed = if (rng.uintLessThan(u8, 2) == 0)
                    try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{dropped})
                else
                    try transcript_store.dropEntries(&runtime, alloc, &.{dropped});
                if (!changed) continue;
                scenario.removeTarget(dropped);
                try recordStep(alloc, &runtime, &before, counts);
            },
            .move_end => {
                if (scenario.pinned_count == 0) continue;
                const i = rng.uintLessThan(usize, scenario.pinned_count);
                const before = snapshot(&runtime);
                var buf: [64]u8 = undefined;
                const moved = try transcript_store.replacePinnedToolStatusAtEndAtomic(&runtime, alloc, scenario.pinned_ids[i], try std.mem.print(&buf, "● Moved {d}\n", .{step}));
                if (!moved) continue;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .hide => {
                const id = pickTarget(&scenario, rng) orelse continue;
                const before = snapshot(&runtime);
                if (!runtime.hideEntryInline(id)) continue;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .update => {
                const id = pickTarget(&scenario, rng) orelse continue;
                const before = snapshot(&runtime);
                var buf: [64]u8 = undefined;
                const changed = try transcript_store.updateRawBytesEntry(&runtime, alloc, id, try std.mem.print(&buf, "● Updated {d}\n", .{step}));
                if (!changed) continue;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .queued_start => {
                const before = snapshot(&runtime);
                if (!try calls.add(alloc, &runtime)) continue;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .queued_run => {
                const item = calls.pick(rng, .queued) orelse continue;
                const before = snapshot(&runtime);
                _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                    .id = item.id,
                    .presentation_group_id = item.group,
                    .reconciles_provisional_call_id = null,
                    .tool_name = "run_command",
                    .activity_kind = .command,
                    .arguments_json = "{\"command\":\"make\"}",
                    .place_after_current_transcript = rng.uintLessThan(u8, 2) == 1,
                } });
                item.state = .running;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .running_done => {
                const item = calls.pick(rng, .running) orelse continue;
                const before = snapshot(&runtime);
                _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = item.id, .outcome = .{ .kind = .completed, .summary = "Ran make" } } });
                item.state = .done;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .cancel => {
                const item = calls.pick(rng, null) orelse continue;
                const before = snapshot(&runtime);
                _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = item.id, .outcome = .{ .kind = .cancelled, .summary = "Cancelled" } } });
                item.state = .done;
                try recordStep(alloc, &runtime, &before, counts);
            },
            .budget => {
                if (calls.pick(rng, .queued) == null) {
                    const before = snapshot(&runtime);
                    if (!try calls.add(alloc, &runtime)) continue;
                    try recordStep(alloc, &runtime, &before, counts);
                }
                const memo = &runtime.notebook.derived.memo;
                const old_queued = memo.queued;
                const clean = runtime.notebook.derived.floors.lowest() == derived.clean;
                const before_len = runtime.notebook.entries.items.len;
                var footer: u16 = @intCast(5 + rng.uintLessThan(usize, 16));
                if (runtime.tail_preview_max_rows != null and footer == runtime.tail_preview_max_rows.?) footer = @intCast(5 + ((@as(usize, footer) - 4) % 16));
                runtime.tail_preview_max_rows = footer;
                const builds = Builds.start();
                try prepare(alloc, &runtime);
                const new_queued = runtime.notebook.derived.memo.queued;
                if (clean and !std.meta.eql(old_queued, new_queued) and preparedReuses(&runtime, before_len, builds)) counts.queued_only += 1;
            },
            .new_turn => {
                if (runtime.notebook.entries.items.len >= 40) continue;
                const before = snapshot(&runtime);
                var buf: [64]u8 = undefined;
                try writePrompt(alloc, &runtime, &metrics, try std.mem.print(&buf, "Turn {d}", .{step}));
                try recordStep(alloc, &runtime, &before, counts);
            },
            .summary => {
                if (runtime.notebook.entries.items.len >= 40) continue;
                const before = snapshot(&runtime);
                _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 200 + step });
                try recordStep(alloc, &runtime, &before, counts);
            },
            .omitted => {
                const total = runtime.notebook.entries.items.len;
                const builds = Builds.start();
                try prepareOmitting(alloc, &runtime);
                if (builds.entriesRead() < total) counts.omitted += 1;
            },
            .shadow_commit => {
                if (runtime.notebook.entries.items.len >= 40) continue;
                const before = snapshot(&runtime);
                var buf: [64]u8 = undefined;
                const shadow_builds = Builds.start();
                const id = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, try std.mem.print(&buf, "● Shadow {d}\n", .{step}));
                scenario.recordPinned(id);
                scenario.recordTarget(id);
                if (shadow_builds.count() > 0 and shadow_builds.entriesRead() < runtime.notebook.entries.items.len) counts.shadow_reuse += 1;
                try recordStep(alloc, &runtime, &before, counts);
            },
        }
    }

    // An open group with a running row and queued rows, followed by budget-only changes.
    {
        const group = types.ToolPresentationGroupId{ .turn_id = 100000, .anchor_step_id = 1 };
        const active = types.ToolLifecycleId{ .turn_id = 100000, .call_id = "run" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = active,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"make\"}",
        } });
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = active, .outcome = .{ .kind = .completed, .summary = "Ran make" } } });
        for ([_]types.ToolLifecycleId{
            .{ .turn_id = 100000, .call_id = "q1" },
            .{ .turn_id = 100000, .call_id = "q2" },
        }) |id| {
            _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
                .id = id,
                .presentation_group_id = group,
                .tool_name = "run_command",
                .activity_kind = .command,
                .arguments_json = "{\"command\":\"sleep 1\"}",
            } });
        }
        runtime.tail_preview_max_rows = 4;
        try prepare(alloc, &runtime);
        try expectSameAsFull(alloc, &runtime);
        for ([_]?u16{ 2, null }) |rows| {
            const old_queued = runtime.notebook.derived.memo.queued;
            const clean = runtime.notebook.derived.floors.lowest() == derived.clean;
            const before_len = runtime.notebook.entries.items.len;
            runtime.tail_preview_max_rows = rows;
            const builds = Builds.start();
            try prepare(alloc, &runtime);
            if (clean and !std.meta.eql(old_queued, runtime.notebook.derived.memo.queued) and preparedReuses(&runtime, before_len, builds)) counts.queued_only += 1;
            try expectSameAsFull(alloc, &runtime);
        }
        runtime.tail_preview_max_rows = 8;
        try prepare(alloc, &runtime);
    }
}

test "random store commits reuse finished tool rows" {
    const alloc = std.testing.allocator;
    try std.testing.expect(derived.plan(.{ .floors = .{}, .covered = 4, .count = 4, .kept = 5, .boundary = 4, .queued = null, .kept_queued = null }) != .reuse);
    try std.testing.expect(derived.plan(.{ .floors = .{ .rows = 4 }, .covered = 4, .count = 4, .kept = 5, .boundary = 4, .appended_output_only = true, .queued = null, .kept_queued = null }) != .overrides_from);
    const seeds = [_]u64{ 20261223, 20261224, 20261225, 20261226, 20261227 };
    var counts: Counts = .{};
    for (seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rng = prng.random();
        for (0..2) |_| {
            runRuntime(alloc, rng, &counts) catch |err| {
                std.debug.print("seed={d}\n", .{seed});
                return err;
            };
        }
    }
    var extra_prng: std.Random.DefaultPrng = .init(777);
    const extra_rng = extra_prng.random();
    for (0..10) |round| {
        var runtime = testRuntime();
        defer runtime.deinit(alloc);
        var extra_metrics: types.Metrics = .{};
        _ = try generateScenario(alloc, &runtime, &extra_metrics, extra_rng, 0);
        runtime.tail_preview_max_rows = 8;
        try prepare(alloc, &runtime);
        if (round == 0) for (0..100) |_| {
            const total = runtime.notebook.entries.items.len;
            const builds = Builds.start();
            try prepareOmitting(alloc, &runtime);
            if (builds.entriesRead() < total) counts.omitted += 1;
        };
        for (0..9) |i| {
            const before = snapshot(&runtime);
            var buf: [64]u8 = undefined;
            const shadow_builds = Builds.start();
            _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, try std.mem.print(&buf, "● Tail shadow {d}\n", .{i}));
            if (shadow_builds.count() > 0 and shadow_builds.entriesRead() < runtime.notebook.entries.items.len) counts.shadow_reuse += 1;
            try recordStep(alloc, &runtime, &before, &counts);
        }
    }
    try std.testing.expect(counts.change2_reuse >= 500);
    try std.testing.expect(counts.queued_only >= 300);
    try std.testing.expect(counts.shadow_reuse >= 100);
    try std.testing.expect(counts.omitted >= 100);
}
test "a pending request crossing a footer change rebuilds matching projections" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    try addRows(alloc, &runtime, "history", 8);
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 100 });
    const turn_start = runtime.notebook.entries.items.len;
    try writePrompt(alloc, &runtime, &metrics, "Run make");
    const group = types.ToolPresentationGroupId{ .turn_id = 800, .anchor_step_id = 1 };
    const running = types.ToolLifecycleId{ .turn_id = 800, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    runtime.tail_preview_max_rows = 20;
    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);
    const pending = types.ToolLifecycleId{ .turn_id = 800, .call_id = "pending" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = pending,
        .presentation_group_id = group,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 1\"}",
    } });
    runtime.tail_preview_max_rows = 8;
    const start_total = runtime.notebook.entries.items.len;
    const start_builds = Builds.start();
    try prepare(alloc, &runtime);
    try std.testing.expect(start_builds.entriesRead() >= 1);
    try std.testing.expect(start_builds.entriesRead() <= start_total - turn_start + 4);
    try expectSameAsFull(alloc, &runtime);
    runtime.tail_preview_max_rows = 6;
    const footer_total = runtime.notebook.entries.items.len;
    const footer_builds = Builds.start();
    try prepare(alloc, &runtime);
    try std.testing.expect(footer_builds.entriesRead() >= 1);
    try std.testing.expect(footer_builds.entriesRead() <= footer_total - turn_start + 4);
    try expectSameAsFull(alloc, &runtime);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{ .id = pending, .outcome = .{ .kind = .completed, .summary = "Ran sleep 1" } } });
    runtime.tail_preview_max_rows = 20;
    const end_total = runtime.notebook.entries.items.len;
    const end_builds = Builds.start();
    try prepare(alloc, &runtime);
    try std.testing.expect(end_builds.entriesRead() >= 1);
    try std.testing.expect(end_builds.entriesRead() <= end_total - turn_start + 4);
    try expectSameAsFull(alloc, &runtime);
}
