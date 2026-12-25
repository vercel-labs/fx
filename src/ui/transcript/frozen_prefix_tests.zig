//! Differential tests for the frozen prefix (`frozen_prefix.zig`) and the
//! projection memo (`derived/derived.zig`): a runtime that reuses them must
//! prepare exactly what the same runtime prepares when it renders and projects
//! every entry, and a write must make it rebuild only from what it changed.

const std = @import("std");
const runtime_mod = @import("runtime.zig");
const transcript_store = @import("store.zig");
const source_preparation = @import("source_preparation.zig");
const frozen_prefix = @import("frozen_prefix.zig");
const derived = @import("derived/derived.zig");
const tool_group_projection = @import("tool_group_projection.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const resume_projection = @import("resume_projection.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const types = @import("../../core/shared/types.zig");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");

const TranscriptRuntime = runtime_mod.TranscriptRuntime;
const Allocator = std.mem.Allocator;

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

/// Prepares `runtime` with its frozen prefix, then again with an empty one,
/// which renders every entry, and expects both preparations and both plain
/// renders to match. Returns whether the first one resumed.
fn expectSameAsFull(alloc: Allocator, runtime: *TranscriptRuntime) !bool {
    const store = runtime.borrowedFrozenPrefix();
    const resumable = store.valid(
        .prepared,
        runtime.notebook.entries.items,
        &.{},
        runtime.layout.cols,
        runtime.command_output_render.styles,
        frozen_prefix.boundary(runtime.notebook.entries.items),
    ) != null or store.slots[@backingInt(frozen_prefix.Mode.prepared)] != null;
    var resumed = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    defer resumed.deinit(alloc);
    const plain = try transcript_store.renderPlainEntries(runtime, alloc, runtime.layout.cols);
    defer alloc.free(plain);
    // The compact render checks each resumed render against a full one itself.
    alloc.free(try source_preparation.renderCompactTranscriptBytes(runtime, alloc));

    var empty: frozen_prefix.FrozenPrefix = .{};
    defer empty.deinit();
    const previous = runtime.frozen_prefix_source;
    runtime.frozen_prefix_source = &empty;
    defer runtime.frozen_prefix_source = previous;
    // It projects every entry too: it reads an empty memo.
    var empty_derived: derived.Derived = .{};
    defer empty_derived.deinit();
    const previous_derived = runtime.derived_source;
    runtime.derived_source = &empty_derived;
    defer runtime.derived_source = previous_derived;
    var full = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    defer full.deinit(alloc);
    const plain_full = try transcript_blocks.renderEntriesToBytes(
        alloc,
        runtime.notebook.entries.items,
        runtime.layout.cols,
        runtime.command_output_render.styles,
    );
    defer alloc.free(plain_full);

    try std.testing.expectEqual(full.flow_prefix.len, resumed.flow_prefix.len);
    var expected = full;
    expected.flow_prefix = resumed.flow_prefix;
    try std.testing.expectEqualDeep(expected, resumed);
    try std.testing.expectEqualStrings(plain_full, plain);
    return resumable;
}

fn finishTurn(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, prompt: []const u8, answer: []const u8) !void {
    const text = try alloc.dupe(u8, prompt);
    defer alloc.free(text);
    _ = try runtime.writeUserPromptCard(alloc, metrics, .{ .text = text }, runtime.notebook.entries.items.len > 0, &.{});
    _ = try expectSameAsFull(alloc, runtime);
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read notes.txt\n", .tool_status);
    _ = try expectSameAsFull(alloc, runtime);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, metrics, answer);
    _ = try expectSameAsFull(alloc, runtime);
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 1200 });
    _ = try expectSameAsFull(alloc, runtime);
}

test "a runtime resuming after its frozen prefix prepares what a full render prepares" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "fx v0 · Run /help for commands\n", .welcome);
    try finishTurn(alloc, &runtime, &metrics, "Read the notes", "Here is **a** summary of the notes.");
    const first_tool = runtime.notebook.entries.items[2].id();
    try finishTurn(alloc, &runtime, &metrics, "Run a command", "TURN_TWO_DONE with a line long enough to wrap at sixty columns.");
    try finishTurn(alloc, &runtime, &metrics, "Say the final words", "TURN_THREE_DONE");

    // The prefix covers the finished turns, and the next preparation resumes.
    const slot = runtime.frozen_prefix.slots[@backingInt(frozen_prefix.Mode.prepared)] orelse return error.NoPrefix;
    try std.testing.expectEqual(frozen_prefix.boundary(runtime.notebook.entries.items), slot.state.entry_count);
    try std.testing.expect(runtime.frozen_prefix.slots[@backingInt(frozen_prefix.Mode.plain)] != null);
    try std.testing.expect(runtime.frozen_prefix.lines(.prepared) != null);
    const hits = runtime.frozen_prefix.hits;
    _ = try expectSameAsFull(alloc, &runtime);
    // Both the prepared and the plain render resumed.
    try std.testing.expect(runtime.frozen_prefix.hits >= hits + 2);

    // A live turn after the prefix.
    const text = try alloc.dupe(u8, "Keep going");
    defer alloc.free(text);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = text }, true, &.{});
    _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "context", .tone = .success, .body = "Compacted" });
    _ = try expectSameAsFull(alloc, &runtime);

    // An entry inside the prefix changes in place: the prefix no longer
    // matches, and the preparation renders everything again.
    _ = try runtime.updateRawBytesEntry(alloc, first_tool, "● Read notes.txt (2 lines)\n");
    _ = try expectSameAsFull(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);

    // A new width.
    runtime.layout.cols = 60;
    _ = try expectSameAsFull(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);
    runtime.layout.cols = 80;
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a long running turn freezes its finished steps, so a preparation renders only the newest step" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const text = try alloc.dupe(u8, "Run the long job");
    defer alloc.free(text);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = text }, false, &.{});
    const steps = 40;
    for (0..steps) |step| {
        var buffer: [96]u8 = undefined;
        _ = try runtime.appendAssistantTurnEntry(alloc);
        _ = try runtime.streamAssistantChunk(alloc, &metrics, try std.mem.print(&buffer, "Step {d} reads one more **file** and goes on.", .{step}));
        _ = try expectSameAsFull(alloc, &runtime);
        // Tool rows stay pinned until the turn ends, as the app keeps them.
        _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, try std.mem.print(&buffer, "● Read file{d}.txt\n", .{step}));
        _ = try expectSameAsFull(alloc, &runtime);
    }

    // No turn summary has come, but the steps before the newest one are
    // final: the prefix covers them, and the next preparation resumes.
    const slot = runtime.frozen_prefix.slots[@backingInt(frozen_prefix.Mode.prepared)] orelse return error.NoPrefix;
    try std.testing.expect(slot.state.entry_count + 2 >= runtime.notebook.entries.items.len);
    const hits = runtime.frozen_prefix.hits;
    _ = try expectSameAsFull(alloc, &runtime);
    try std.testing.expect(runtime.frozen_prefix.hits >= hits + 2);

    // A frame focuses the running tool's row, which comes after the prefix,
    // so it resumes too; the oracle checks it against a full render.
    const running = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running make\n");
    const before_frame = runtime.frozen_prefix.hits;
    var frame = try runtime.prepareTranscriptSourceForFrameInterruptible(alloc, running, null, null);
    defer frame.deinit(alloc);
    try std.testing.expect(runtime.frozen_prefix.hits > before_frame);
}

test "the compact render a command's output refreshes resumes after a long turn's finished steps" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const text = try alloc.dupe(u8, "Run the long job");
    defer alloc.free(text);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = text }, false, &.{});
    for (0..40) |step| {
        var buffer: [96]u8 = undefined;
        _ = try runtime.appendAssistantTurnEntry(alloc);
        _ = try runtime.streamAssistantChunk(alloc, &metrics, try std.mem.print(&buffer, "Step {d} runs one more command and goes on.", .{step}));
        _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, try std.mem.print(&buffer, "● Ran make step{d}\n", .{step}));
    }

    const first = try source_preparation.renderCompactTranscriptBytes(&runtime, alloc);
    defer alloc.free(first);
    const hits = runtime.frozen_prefix.hits;
    const second = try source_preparation.renderCompactTranscriptBytes(&runtime, alloc);
    defer alloc.free(second);
    try std.testing.expect(runtime.frozen_prefix.hits > hits);
    try std.testing.expectEqualStrings(first, second);
}

/// Drives `runtime` through up to 60 operations `draws` chooses and checks
/// every step against a full render.
fn driveRuntime(alloc: Allocator, draws: anytype) !void {
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    var raw_ids: [64]u32 = undefined;
    var raw_count: usize = 0;
    var assistant_open = false;
    const steps = 1 + draws.below(60);
    for (0..steps) |step| {
        var line_buffer: [96]u8 = undefined;
        switch (draws.below(10)) {
            0 => {
                const text = try std.mem.print(&line_buffer, "Prompt number {d}", .{step});
                const owned = try alloc.dupe(u8, text);
                defer alloc.free(owned);
                _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = owned }, runtime.notebook.entries.items.len > 0, &.{});
                assistant_open = false;
            },
            1, 2 => {
                const text = try std.mem.print(&line_buffer, "● Read file{d}.txt\n", .{step});
                const id = try runtime.appendRawTranscriptEntryClassified(alloc, text, .tool_status);
                if (raw_count < raw_ids.len) {
                    raw_ids[raw_count] = id;
                    raw_count += 1;
                }
                assistant_open = false;
            },
            3, 4 => {
                if (!assistant_open) {
                    _ = try runtime.appendAssistantTurnEntry(alloc);
                    assistant_open = true;
                }
                const text = try std.mem.print(&line_buffer, "word{d} and **bold** text that runs on for a while ", .{step});
                _ = try runtime.streamAssistantChunk(alloc, &metrics, text);
            },
            5 => {
                _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = step * 100 });
                assistant_open = false;
            },
            6 => if (raw_count > 0) {
                const text = try std.mem.print(&line_buffer, "● Edited file{d}.txt +{d}\n", .{ step, step });
                _ = try runtime.updateRawBytesEntry(alloc, raw_ids[draws.below(raw_count)], text);
            },
            7 => {
                _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "version", .tone = .neutral, .body = "0.0.16" });
                assistant_open = false;
            },
            8 => runtime.layout.cols = @intCast(30 + draws.below(90)),
            else => {
                _ = try runtime.appendRawTranscriptEntryClassified(alloc, "hello\nworld\n", .command_output);
                assistant_open = false;
            },
        }
        _ = try expectSameAsFull(alloc, &runtime);
    }
}

const SeededDraws = struct {
    random: std.Random,

    fn below(self: SeededDraws, n: usize) usize {
        return self.random.uintLessThan(usize, n);
    }
};

const FuzzDraws = struct {
    smith: *std.testing.Smith,

    fn below(self: FuzzDraws, n: usize) usize {
        return self.smith.indexWithHash(n, 0x66726f7a);
    }
};

fn fuzzRuntime(_: void, smith: *std.testing.Smith) !void {
    try driveRuntime(std.testing.allocator, FuzzDraws{ .smith = smith });
}

test "a runtime resuming after its frozen prefix matches a full render on arbitrary edits" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        // The draws `driveRuntime` reads, in order. Two finished turns, a tool line in the first edited
        // in place, a new width, then a third turn with command output and a notice.
        comptime fuzz_seed.sequence(.{ 16, 0, 1, 3, 3, 5, 0, 1, 6, 0, 5, 8, 40, 4, 5, 9, 1, 5, 7, 0 }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzRuntime, &seeds);
    try std.testing.fuzz({}, fuzzRuntime, .{ .corpus = &(seeds ++ @import("fuzz_corpus").frozen_prefix.*) });
}

test "a runtime resuming after its frozen prefix matches a full render on seeded random edits" {
    var prng: std.Random.DefaultPrng = .init(20261030);
    for (0..150) |_| try driveRuntime(std.testing.allocator, SeededDraws{ .random = prng.random() });
}

/// The tool-group projection builds since `start`, and the entries they read.
const Builds = struct {
    builds: usize,
    entries: usize,

    fn start() Builds {
        return .{
            .builds = source_preparation.projection_builds_for_test,
            .entries = source_preparation.projection_entries_built_for_test,
        };
    }

    fn count(self: Builds) usize {
        return source_preparation.projection_builds_for_test - self.builds;
    }

    fn entriesRead(self: Builds) usize {
        return source_preparation.projection_entries_built_for_test - self.entries;
    }
};

fn prepare(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    var source = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    source.deinit(alloc);
}

fn installStableFlowForTest(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    var source = try source_preparation.prepareRetentionSource(runtime, alloc);
    defer source.deinit(alloc);
    const flow = try alloc.dupe(u8, source.bytes);
    var flow_handed = false;
    errdefer if (!flow_handed) alloc.free(flow);
    var identity = try source_preparation.RetentionIdentity.capture(runtime, alloc, &source);
    var identity_handed = false;
    errdefer if (!identity_handed) identity.deinit(alloc);
    std.debug.assert(runtime.transcript_commit_state == .invalid);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = flow,
        .retention_identity = identity,
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = if (source.transcript_visual_row_offsets.len > 0)
            source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1]
        else
            0,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = runtime.layout.content_bottom, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 1,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    flow_handed = true;
    identity_handed = true;
}

/// The entries of the running turn's newest step.
fn runningStepLength(runtime: *const TranscriptRuntime) usize {
    const entries = runtime.notebook.entries.items;
    return entries.len - frozen_prefix.boundary(entries);
}

/// A prompt and `steps` steps, each a reply and a pinned tool row. Returns
/// the last row's entry id.
fn longTurn(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, steps: usize) !u32 {
    const text = try alloc.dupe(u8, "Run the long job");
    defer alloc.free(text);
    _ = try runtime.writeUserPromptCard(alloc, metrics, .{ .text = text }, false, &.{});
    var row: u32 = 0;
    for (0..steps) |step| row = try addStep(alloc, runtime, metrics, step);
    return row;
}

/// A step: a reply and a pinned tool row. Returns the row's entry id.
fn addStep(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, step: usize) !u32 {
    var buffer: [96]u8 = undefined;
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, metrics, try std.mem.print(&buffer, "Step {d} reads one more **file** and goes on.", .{step}));
    return transcript_store.appendPinnedToolStatusAtomic(runtime, alloc, try std.mem.print(&buffer, "● Read file{d}.txt\n", .{step}));
}

fn addSteps(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, count: usize) !void {
    for (0..count) |step| _ = try addStep(alloc, runtime, metrics, 100 + step);
}

/// `bytes` with its escape sequences taken out.
fn shownText(alloc: Allocator, bytes: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] == 0x1b and index + 1 < bytes.len and bytes[index + 1] == '[') {
            index += 2;
            while (index < bytes.len and (bytes[index] < 0x40 or bytes[index] > 0x7e)) index += 1;
            index += 1;
            continue;
        }
        try text.append(alloc, bytes[index]);
        index += 1;
    }
    return text.toOwnedSlice(alloc);
}

fn preparedText(alloc: Allocator, runtime: *TranscriptRuntime) ![]u8 {
    var source = try source_preparation.prepareTranscriptSource(runtime, alloc, null);
    defer source.deinit(alloc);
    return shownText(alloc, source.bytes);
}

fn stageWord(alloc: Allocator, runtime: *TranscriptRuntime, word: []const u8) !void {
    const events = try alloc.alloc(assistant_presentation.Event, 1);
    errdefer alloc.free(events);
    events[0] = .{ .text = try alloc.dupe(u8, word) };
    runtime.applyStagedAssistantTail(alloc, runtime.stageAssistantTail(alloc, events));
}

test "a streamed word does not rebuild the projection" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 30);
    try prepare(alloc, &runtime);

    const builds = Builds.start();
    for ([_][]const u8{ "The", "The next", "The next word" }) |tail| {
        try stageWord(alloc, &runtime, tail);
        try prepare(alloc, &runtime);
    }
    try std.testing.expectEqual(@as(usize, 0), builds.entriesRead());
}

test "a new tool row rebuilds only the running step" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 30);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "The last step reads one more file.");
    try prepare(alloc, &runtime);

    const builds = Builds.start();
    _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Read last.txt\n");
    try prepare(alloc, &runtime);
    // The store's commit prepares the new row once, and the frame once more.
    try std.testing.expect(builds.count() > 0);
    try std.testing.expect(builds.entriesRead() <= builds.count() * runningStepLength(&runtime));
}

test "a streamed tool group across assistant text splits into separate groups" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    for ([_][]const u8{ "before.txt", "after.txt" }, 0..) |path, i| {
        if (i == 1) {
            _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "model call", .tone = .neutral, .body = "model", .visibility = .full_only });
            _ = try runtime.streamAssistantChunk(alloc, &metrics, "Checking the next file.\n");
            try prepare(alloc, &runtime);
        }
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = path };
        const args = try alloc.print("{{\"path\":\"{s}\"}}", .{path});
        defer alloc.free(args);
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .presentation_group_id = group,
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
            .arguments_json = args,
        } });
        const label = try alloc.print("Read {s}", .{path});
        defer alloc.free(label);
        _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
            .id = id,
            .outcome = .{ .kind = .completed, .summary = label },
        } });
    }
    const text = try preparedText(alloc, &runtime);
    defer alloc.free(text);
    const before_pos = std.mem.find(u8, text, "Read before.txt") orelse return error.TestUnexpectedResult;
    const prose_pos = std.mem.find(u8, text, "Checking the next file.") orelse return error.TestUnexpectedResult;
    const after_pos = std.mem.find(u8, text, "Read after.txt") orelse return error.TestUnexpectedResult;
    try std.testing.expect(before_pos < prose_pos and prose_pos < after_pos);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a write that changes nothing does not move the floor" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const row = try longTurn(alloc, &runtime, &metrics, 20);
    try addSteps(alloc, &runtime, &metrics, 10);
    try prepare(alloc, &runtime);

    // The same status bytes, twice, on a row ten steps back, then a new step:
    // a floor the writes moved would project every step from that row on.
    _ = try runtime.updateRawBytesEntry(alloc, row, "● Read file19.txt\n");
    _ = try runtime.updateRawBytesEntry(alloc, row, "● Read file19.txt\n");
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "A new step.");
    const builds = Builds.start();
    try prepare(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 1), builds.count());
    try std.testing.expect(builds.entriesRead() <= runningStepLength(&runtime));
}

test "a focused frame and an unfocused commit share the memo" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 30);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "The last step runs make.");
    const running = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running make\n");
    try prepare(alloc, &runtime);

    const builds = Builds.start();
    for (0..2) |_| {
        var frame = try runtime.prepareTranscriptSourceForFrameInterruptible(alloc, running, null, null);
        frame.deinit(alloc);
        try prepare(alloc, &runtime);
    }
    try std.testing.expectEqual(@as(usize, 4), builds.count());
    try std.testing.expect(builds.entriesRead() <= builds.count() * runningStepLength(&runtime));
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a cancelled turn re-marks a waiting check row in an earlier step" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 10);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    const check = types.ToolLifecycleId{ .turn_id = 7, .call_id = "check" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = check,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-4\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = check,
        .outcome = .{ .kind = .completed, .summary = "Observed make" },
    } });
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "A later step goes on.");
    {
        const text = try preparedText(alloc, &runtime);
        defer alloc.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Waiting for make") != null);
    }

    try runtime.writeTurnCancellation(alloc, &metrics, true, .ask);
    {
        const text = try preparedText(alloc, &runtime);
        defer alloc.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Waited for make") != null);
        try std.testing.expect(std.mem.find(u8, text, "Waiting for make") == null);
    }
    _ = try expectSameAsFull(alloc, &runtime);
    // The turn's end rebuilt the turn once; the next frame reuses it.
    const builds = Builds.start();
    try prepare(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 0), builds.entriesRead());
}

test "a mutation that fails after its shadow prepared leaves the projection memo as it was" {
    // Each run refuses one allocation of the mutation, so it can fail after
    // its shadow prepared the new row; the next frame must not show that row.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
        const alloc = once.allocator();
        var runtime = testRuntime();
        defer runtime.deinit(alloc);
        var metrics: types.Metrics = .{};
        _ = try longTurn(alloc, &runtime, &metrics, 4);
        try prepare(alloc, &runtime);

        once.index = 0;
        once.fail_index = fail_index;
        const appended = transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Read late.txt\n");
        once.fail_index = std.math.maxInt(usize);
        _ = try expectSameAsFull(alloc, &runtime);
        // A refused allocation fails the mutation; its error does not matter here.
        if (appended) |_| {
            if (!once.induced) break;
        } else |_| {}
    }
}

/// Drives `runtime` through up to 60 operations on every input the projection
/// reads: rows and their details, command output, focus, width, collapse,
/// turn ends, and the other agent's transcript. Each step is checked against
/// a full render, and a second preparation with no write in between must
/// build nothing.
fn driveDerived(alloc: Allocator, random: std.Random) !void {
    var sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    var runtime = testRuntime();
    runtime.stdout_file = sink;
    defer runtime.deinit(alloc);
    var other: runtime_mod.TranscriptSlot = .{};
    defer TranscriptRuntime.deinitSlot(&other, alloc);
    var metrics: types.Metrics = .{};
    var rows: [64]u32 = undefined;
    var row_count: usize = 0;
    var turn: u64 = 1;
    var calls: usize = 0;
    var open_call: ?types.ToolLifecycleId = null;
    var call_names: [64][16]u8 = undefined;
    const styles: transcript_blocks.Styles = .{};
    const steps = 1 + random.uintLessThan(usize, 60);
    for (0..steps) |step| {
        var line_buffer: [96]u8 = undefined;
        var focus: ?u32 = null;
        switch (random.uintLessThan(usize, 16)) {
            0 => {
                const owned = try alloc.dupe(u8, try std.mem.print(&line_buffer, "Prompt number {d}", .{step}));
                defer alloc.free(owned);
                _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = owned }, runtime.notebook.entries.items.len > 0, &.{});
                turn += 1;
                open_call = null;
            },
            1 => {
                const id = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, try std.mem.print(&line_buffer, "● Read file{d}.txt\n", .{step}));
                if (row_count < rows.len) {
                    rows[row_count] = id;
                    row_count += 1;
                }
            },
            2 => {
                _ = try runtime.appendAssistantTurnEntry(alloc);
                _ = try runtime.streamAssistantChunk(alloc, &metrics, try std.mem.print(&line_buffer, "word{d} and **bold** text that runs on ", .{step}));
            },
            3 => _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = step * 100 }),
            4 => if (row_count > 0) {
                const id = rows[random.uintLessThan(usize, row_count)];
                // Half the writes change nothing.
                const text = if (random.boolean()) try std.mem.print(&line_buffer, "● Edited file{d}.txt +{d}\n", .{ step, step }) else for (runtime.notebook.entries.items) |entry| {
                    if (entry.id() == id) break entry.raw_bytes.bytes;
                } else continue;
                const copy = try alloc.dupe(u8, text);
                defer alloc.free(copy);
                _ = try runtime.updateRawBytesEntry(alloc, id, copy);
            },
            5 => _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "version", .tone = .neutral, .body = "0.0.16" }),
            6 => runtime.layout.cols = @intCast(30 + random.uintLessThan(usize, 90)),
            7 => if (open_call) |id| {
                try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, styles, id, .stdout, try std.mem.print(&line_buffer, "line {d}\n", .{step}), true);
            } else {
                const name = &call_names[calls % call_names.len];
                const call_id = try std.mem.print(name, "call-{d}", .{calls});
                calls += 1;
                const id = types.ToolLifecycleId{ .turn_id = turn, .call_id = call_id };
                _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                    .id = id,
                    .reconciles_provisional_call_id = null,
                    .tool_name = "shell",
                    .activity_kind = .command,
                    .arguments_json = if (random.boolean()) "{\"command\":\"make\"}" else "{\"action\":\"interact\",\"session_id\":\"shell-4\"}",
                } });
                open_call = id;
            },
            8 => if (open_call) |id| {
                _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
                    .id = id,
                    .outcome = .{ .kind = if (random.boolean()) .completed else .failed, .summary = "Observed make" },
                } });
                open_call = null;
            },
            9 => if (row_count > 0) {
                focus = rows[random.uintLessThan(usize, row_count)];
            },
            10 => runtime.collapse_tool_calls = !runtime.collapse_tool_calls,
            11 => {
                _ = try runtime.applyToolLifecycle(alloc, .{ .turn_finished = .{ .turn_id = turn, .outcome = .interrupted } });
                try runtime.writeTurnCancellation(alloc, &metrics, true, .ask);
                open_call = null;
            },
            12 => {
                runtime.swapSlot(&other);
                _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Other agent's row\n", .tool_status);
                try prepare(alloc, &runtime);
                runtime.swapSlot(&other);
            },
            13 => runtime.markOperationalText(),
            14 => if (row_count > 0) {
                _ = runtime.hideEntryInline(rows[random.uintLessThan(usize, row_count)]);
            },
            else => _ = try runtime.appendRawTranscriptEntryClassified(alloc, "hello\nworld\n", .command_output),
        }
        if (focus) |id| {
            var frame = try runtime.prepareTranscriptSourceForFrameInterruptible(alloc, id, null, null);
            frame.deinit(alloc);
        }
        _ = try expectSameAsFull(alloc, &runtime);
        const builds = Builds.start();
        try prepare(alloc, &runtime);
        try std.testing.expectEqual(@as(usize, 0), builds.entriesRead());
    }
}

test "a runtime reusing its projection memo matches a full render on seeded random edits" {
    var prng: std.Random.DefaultPrng = .init(20261209);
    for (0..150) |_| try driveDerived(std.testing.allocator, prng.random());
}

// Each test below keeps a projection memo, then makes one change whose
// writer must note its floor (`derived/derived.zig`). The test build checks
// every memo projection against a full one (`source_preparation.zig`
// `projection_oracle`), so a writer that does not note fails it.

/// A command tool's start, its output, and its end, through the lifecycle.
fn commandRun(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, call_id: []const u8, output: []const u8) !void {
    return toolRun(alloc, runtime, metrics, "shell", call_id, output);
}

fn toolRun(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, tool_name: []const u8, call_id: []const u8, output: []const u8) !void {
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = call_id };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = tool_name,
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, metrics, .{}, id, .stdout, output, true);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = id,
        .outcome = .{ .kind = .completed, .summary = "Ran make" },
    } });
}

test "output into the running command leaves the memo no override for its lines" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const prompt = try alloc.dupe(u8, "Run the jobs");
    defer alloc.free(prompt);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = prompt }, false, &.{});
    var name: [16]u8 = undefined;
    for (0..20) |index| try commandRun(alloc, &runtime, &metrics, try std.mem.print(&name, "call-{d}", .{index}), "one\ntwo\nthree\nfour\nfive\nsix\nseven\n");
    const running = types.ToolLifecycleId{ .turn_id = 1, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "one\ntwo\nthree\nfour\nfive\nsix\nseven\n", true);
    try prepare(alloc, &runtime);

    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "eight\n", true);
    try prepare(alloc, &runtime);
    // The compact projection hides every output line, so the memo keeps no
    // override for one: only the captured commands' status rows take one.
    for (runtime.notebook.derived.memo.overrides.items) |override| {
        try std.testing.expect(override.kind != .command_output);
    }
    _ = try expectSameAsFull(alloc, &runtime);
}

test "output into the running command keeps every action and refreshes only its rows" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const prompt = try alloc.dupe(u8, "Run the jobs");
    defer alloc.free(prompt);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = prompt }, false, &.{});
    var name: [16]u8 = undefined;
    for (0..20) |index| try commandRun(alloc, &runtime, &metrics, try std.mem.print(&name, "call-{d}", .{index}), "one\ntwo\nthree\nfour\nfive\nsix\nseven\n");
    const running = types.ToolLifecycleId{ .turn_id = 1, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "one\ntwo\nthree\n", true);
    try prepare(alloc, &runtime);

    // New lines, a line written in two chunks, and a line the next replaces.
    // `expectSameAsFull` projects in full itself, so only each frame counts.
    var built: usize = 0;
    var refreshed: usize = 0;
    const maps = command_output_runtime.entry_index_maps_for_test;
    var blocks_rendered: usize = 0;
    for ([_][]const u8{ "four\nfive\n", "si", "x\n", "seven\rSEVEN\n" }) |chunk| {
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, chunk, true);
        const builds = Builds.start();
        const refreshes = source_preparation.override_refreshes_for_test;
        const rendered = source_preparation.override_blocks_rendered_for_test;
        try prepare(alloc, &runtime);
        blocks_rendered += source_preparation.override_blocks_rendered_for_test - rendered;
        built += builds.count();
        refreshed += source_preparation.override_refreshes_for_test - refreshes;
        _ = try expectSameAsFull(alloc, &runtime);
    }
    try std.testing.expectEqual(@as(usize, 0), built);
    try std.testing.expectEqual(@as(usize, 4), refreshed);
    // The command's rows went in in order, so no frame mapped them.
    try std.testing.expectEqual(maps, command_output_runtime.entry_index_maps_for_test);
    // Every row the running command's block names is hidden, so no frame
    // rendered it for the memo.
    try std.testing.expectEqual(@as(usize, 0), blocks_rendered);

    // The command's end changes its row's status, so the step projects again.
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = running,
        .outcome = .{ .kind = .completed, .summary = "Ran make" },
    } });
    const builds = Builds.start();
    try prepare(alloc, &runtime);
    try std.testing.expect(builds.count() > 0);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "output into the running command renders its block when a row of another class keeps an override" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const running = types.ToolLifecycleId{ .turn_id = 1, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "one\ntwo\nthree\n", true);
    // The compact view shows a block row only when its entry has another
    // class, and only then does the memo keep an override for it.
    const shown = runtime.notebook.command_output_blocks.items[0].lines.items[1].entry_id.?;
    try std.testing.expect(transcript_store.setRawEntryClass(&runtime, shown, .tool_status));
    try prepare(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 1), keptBlockOverrides(&runtime, shown));

    // A new line changes no action, so the frame refreshes only the overrides,
    // and the kept override makes it render the block again.
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "four\n", true);
    const builds = Builds.start();
    const refreshes = source_preparation.override_refreshes_for_test;
    const rendered = source_preparation.override_blocks_rendered_for_test;
    try prepare(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 0), builds.count());
    try std.testing.expectEqual(refreshes + 1, source_preparation.override_refreshes_for_test);
    try std.testing.expectEqual(rendered + 1, source_preparation.override_blocks_rendered_for_test);
    try std.testing.expectEqual(@as(usize, 1), keptBlockOverrides(&runtime, shown));
    _ = try expectSameAsFull(alloc, &runtime);
}

/// The block overrides the memo keeps for the entry with id `entry_id`.
fn keptBlockOverrides(runtime: *const TranscriptRuntime, entry_id: u32) usize {
    var count: usize = 0;
    for (runtime.notebook.derived.memo.overrides.items) |override| {
        if (override.kind != .command_output) continue;
        if (runtime.notebook.entries.items[override.index].id() == entry_id) count += 1;
    }
    return count;
}

test "output into the running command finds its rows by their order, and by a map once an insert breaks it" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const running = types.ToolLifecycleId{ .turn_id = 1, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "one\ntwo\n", true);

    // Each chunk is decoded: the block holds no more lines than its compact
    // rows, or the chunk ends an open line.
    const maps = command_output_runtime.entry_index_maps_for_test;
    for ([_][]const u8{ "three\n", "fo", "ur\r4\n" }) |chunk| {
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, chunk, true);
        try expectRunningRowsSet(alloc, &runtime);
    }
    try std.testing.expectEqual(maps, command_output_runtime.entry_index_maps_for_test);

    // Image rows go in after the command's first output row, with a higher id.
    const first_row = for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .command_output) break entry.id();
    } else return error.NoOutputRow;
    _ = (try runtime.insertRawBytesEntryClassifiedAfter(alloc, first_row, try alloc.dupe(u8, "[image]\n"), .unknown_raw)).?;
    const chunks = [_][]const u8{ "fi", "ve\n", "six\n" };
    for (chunks) |chunk| {
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, chunk, true);
        try expectRunningRowsSet(alloc, &runtime);
    }
    try std.testing.expectEqual(maps + chunks.len, command_output_runtime.entry_index_maps_for_test);
}

/// Expects every entry the running command's block shows to hold its row.
fn expectRunningRowsSet(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    const block = runtime.notebook.command_output_blocks.items[runtime.notebook.command_output_display.open_command_block.?];
    var projection = try command_output_runtime.renderCompactCommandOutputWithProcessPresentation(
        alloc,
        block,
        runtime.command_output_render,
        runtime.layout.cols,
        command_output_runtime.processPresentationForBlock(runtime, block),
    );
    defer projection.deinit(alloc);
    try std.testing.expect(projection.entries.items.len > 0);
    for (projection.entries.items) |shown| {
        const entry = for (runtime.notebook.entries.items) |entry| {
            if (entry.id() == shown.entry_id) break entry;
        } else return error.NoShownEntry;
        try std.testing.expectEqualStrings(projection.bytes.items[shown.byte_start..shown.byte_end], entry.raw_bytes.bytes);
    }
}

test "an entry after a first turn's hidden command row keeps the row's kept override" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    // A captured command's row shows a status override.
    try toolRun(alloc, &runtime, &metrics, "run_command", "call-1", "line 1\nline 2\n");
    // A hidden row stays as it is in the projection, so it points at the
    // override the memo keeps.
    const row = for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status) break entry.id();
    } else return error.NoCommandRow;
    try std.testing.expect(runtime.hideEntryInline(row));
    try prepare(alloc, &runtime);
    // No turn has ended, so the build starts at the first entry, and the
    // overrides before the new entry still hold.
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read notes.txt\n", .tool_status);
    try prepare(alloc, &runtime);
    try std.testing.expect(runtime.notebook.derived.memo.overrides.items.len > 0);
    _ = try expectSameAsFull(alloc, &runtime);
}

fn editStarted(alloc: Allocator, runtime: *TranscriptRuntime, call_id: []const u8) !void {
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = call_id },
        .reconciles_provisional_call_id = null,
        .tool_name = "edit_file",
        .activity_kind = .edit,
        .arguments_json = "{\"path\":\"notes.txt\"}",
    } });
}

test "a notebook swapped in whole on resume does not reuse the kept memo" {
    const alloc = std.testing.allocator;
    var kept = testRuntime();
    defer kept.deinit(alloc);
    var built = testRuntime();
    defer built.deinit(alloc);
    var metrics: types.Metrics = .{};
    try commandRun(alloc, &kept, &metrics, "call-1", "line 1\n");
    try prepare(alloc, &kept);
    try editStarted(alloc, &built, "call-1");
    _ = try built.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "call-1" },
        .outcome = .{ .kind = .completed, .summary = "Edited" },
    } });
    transcript_store.swapNotebookLists(&kept, &built);
    try prepare(alloc, &kept);
    _ = try expectSameAsFull(alloc, &kept);
}

test "a resumed session with a kept memo projects the history it installs" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 5);
    try commandRun(alloc, &runtime, &metrics, "call-1", "line 1\n");
    try prepare(alloc, &runtime);
    try std.testing.expect(runtime.notebook.derived.memo.alloc != null);

    // A resume replays the saved session apart and installs it in place of
    // the transcript the memo was kept for.
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &runtime, 42, 1);
    defer projection.deinit();
    _ = try projection.appendUserTurn(.{ .text = @constCast("Fix the build") });
    _ = try projection.appendToolStatus(.completed, "Edited notes.txt");
    try projection.appendAssistantText("The build passes now.");
    try projection.finalize();
    projection.install(&runtime);

    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a resumed call's end that changes after a kept memo reaches its row" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 3);
    const row = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Called mcp tool\n");
    try runtime.attachHistoricalBridgeCall(alloc, row, "mcp__docs__search", .completed);
    try prepare(alloc, &runtime);
    // Only the terminal setter changes the detail here: its start and
    // origin stay as they were.
    try runtime.attachHistoricalBridgeCall(alloc, row, "mcp__docs__search", .failed);
    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a pruned command block dropped after a kept memo takes its anchors with it" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 3);
    _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Ran printf pruned\n");
    // The block's entries come last, so the prune leaves every kept entry
    // where the memo has it, and only the floor says it changed.
    try runtime.writeCommandOutputChunk(alloc, &metrics, .{}, .stdout, "pruned-0\npruned-1\n", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, .{}, true);
    try std.testing.expect(try command_output_runtime.trimRetainedCommandOutputLine(&runtime, alloc, 0, 0));
    try std.testing.expect(try command_output_runtime.trimRetainedCommandOutputLine(&runtime, alloc, 0, 0));
    _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
    const block = runtime.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 0), block.lines.items.len);
    try std.testing.expect(block.pruned_ranges.items.len > 0);
    try prepare(alloc, &runtime);
    // The block has no lines left and no detail, so the prune drops it and
    // its anchor entries.
    try std.testing.expect(try runtime.pruneOrphanedCommandStateAndReport(alloc));
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a running command reset after the window dropped its first output row clears its kept overrides" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const running = types.ToolLifecycleId{ .turn_id = 1, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, running, .stdout, "one\ntwo\nthree\nfour\n", true);
    // The block still names the dropped row, and it is the block's lowest id.
    const dropped = command_output_runtime.ShownEntryIds.lowest(&runtime.notebook.command_output_blocks.items[0]).?;
    try std.testing.expect(try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{dropped}));
    try std.testing.expectEqual(dropped, command_output_runtime.ShownEntryIds.lowest(&runtime.notebook.command_output_blocks.items[0]).?);
    // The compact view hides command output, so the memo keeps an override
    // only for a row of another class.
    const shown = runtime.notebook.command_output_blocks.items[0].lines.items[1].entry_id.?;
    try std.testing.expect(transcript_store.setRawEntryClass(&runtime, shown, .tool_status));
    try prepare(alloc, &runtime);
    try std.testing.expect(runtime.notebook.derived.memo.overrides.items.len > 0);

    command_output_runtime.resetCommandOutputDisplay(&runtime, alloc, "test");
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
    // The command's first row left is the entry after its tool row.
    try std.testing.expectEqual(@as(usize, 1), runtime.notebook.derived.floor());
    try prepare(alloc, &runtime);
    try std.testing.expectEqual(@as(usize, 0), runtime.notebook.derived.memo.overrides.items.len);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a trimmed output line whose entry had another class reaches its tool group" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    _ = try longTurn(alloc, &runtime, &metrics, 3);
    _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Ran printf trimmed\n");
    try runtime.writeCommandOutputChunk(alloc, &metrics, .{}, .stdout, "trimmed-0\ntrimmed-1\n", true);
    try runtime.flushCommandOutputSummary(alloc, &metrics, .{}, true);
    const anchor = runtime.notebook.command_output_blocks.items[0].lines.items[0].entry_id.?;
    try std.testing.expect(transcript_store.setRawEntryClass(&runtime, anchor, .tool_status));
    try prepare(alloc, &runtime);
    // The trim makes the entry command output again, which compact mode
    // hides, so the kept actions no longer hold.
    try std.testing.expect(try command_output_runtime.trimRetainedCommandOutputLine(&runtime, alloc, 0, 0));
    try std.testing.expectEqual(.command_output, transcript_store.rawEntryClass(&runtime, anchor).?);
    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "reply finish: incremental assistant turn wrap reuses completed prefix on stream append and turn summary" {
    const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    // Include a preceding user prompt card so the first preparation captures a
    // frozen prefix before the trailing assistant turn (`capture_at < entries.len`).
    const prompt = try alloc.dupe(u8, "explain the system");
    defer alloc.free(prompt);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = prompt }, false, &.{});

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..400) |i| {
        try reply.print(alloc, "Line {d}: the quick brown fox jumps over the lazy dog for padding.\n", .{i});
    }
    _ = try runtime.streamAssistantChunk(alloc, &metrics, reply.items);

    const first_before = assistant_wrap.test_wrap_steps;
    try prepare(alloc, &runtime);
    const first_steps = assistant_wrap.test_wrap_steps - first_before;
    try std.testing.expect(first_steps > 400);

    // Appending one more line during streaming wraps only the newly appended line.
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Final streamed line.\n");
    const stream_before = assistant_wrap.test_wrap_steps;
    try prepare(alloc, &runtime);
    const stream_steps = assistant_wrap.test_wrap_steps - stream_before;
    try std.testing.expect(stream_steps < first_steps / 10);

    // Appending the turn summary at turn end reuses the wrapped assistant turn without re-wrapping it.
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 500 });
    const summary_before = assistant_wrap.test_wrap_steps;
    try prepare(alloc, &runtime);
    const summary_steps = assistant_wrap.test_wrap_steps - summary_before;
    try std.testing.expectEqual(@as(usize, 0), summary_steps);
    _ = try expectSameAsFull(alloc, &runtime);
}

fn shellAddFinishedTurns(
    alloc: Allocator,
    runtime: *TranscriptRuntime,
    metrics: *types.Metrics,
    turns: usize,
    with_turn_ends: bool,
) !void {
    for (0..turns) |turn| {
        var buffer: [96]u8 = undefined;
        const text = try alloc.dupe(u8, try std.mem.print(&buffer, "Finished prompt {d}", .{turn}));
        defer alloc.free(text);
        _ = try runtime.writeUserPromptCard(
            alloc,
            metrics,
            .{ .text = text },
            runtime.notebook.entries.items.len > 0,
            &.{},
        );
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read finished.txt\n", .tool_status);
        _ = try runtime.appendAssistantTurnEntry(alloc);
        _ = try runtime.streamAssistantChunk(alloc, metrics, "Finished answer.\n");
        if (with_turn_ends) _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 1000 });
    }
}

fn shellWritePrompt(alloc: Allocator, runtime: *TranscriptRuntime, metrics: *types.Metrics, text: []const u8) !void {
    const owned = try alloc.dupe(u8, text);
    defer alloc.free(owned);
    _ = try runtime.writeUserPromptCard(
        alloc,
        metrics,
        .{ .text = owned },
        runtime.notebook.entries.items.len > 0,
        &.{},
    );
}

fn shellCurrentTurnAllowance(runtime: *const TranscriptRuntime, turn_start: usize) usize {
    return (runtime.notebook.entries.items.len -| turn_start) * 4 + 8;
}

fn shellExpectAtMost(actual: usize, limit: usize, what: []const u8) !void {
    if (actual > limit) {
        std.debug.print("{s}: actual={d}, limit={d}\n", .{ what, actual, limit });
        try std.testing.expectEqual(@as(usize, 0), @intFromBool(actual > limit));
    }
}

fn shellExpectAtLeast(actual: usize, minimum: usize, what: []const u8) !void {
    if (actual < minimum) {
        std.debug.print("{s}: actual={d}, minimum={d}\n", .{ what, actual, minimum });
        try std.testing.expectEqual(@as(usize, 1), @intFromBool(actual >= minimum));
    }
}

test "a shadow reuses a screen projection with live_rows and no pending request" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    try shellAddFinishedTurns(alloc, &runtime, &metrics, 8, true);
    try shellWritePrompt(alloc, &runtime, &metrics, "Run make");
    const group = types.ToolPresentationGroupId{ .turn_id = 100, .anchor_step_id = 1 };
    const running = types.ToolLifecycleId{ .turn_id = 100, .call_id = "running" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    runtime.tail_preview_max_rows = runtime.layout.content_bottom;
    try prepare(alloc, &runtime);
    try std.testing.expect(source_preparation.liveToolRows(&runtime) != null);

    const entries_before = runtime.notebook.entries.items.len;
    const builds = Builds.start();
    _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running make\n");
    const read = builds.entriesRead();
    try shellExpectAtLeast(read, 1, "shadow live_rows reuse built something");
    try shellExpectAtMost(read, 12, "shadow live_rows reuse entriesRead");
    try shellExpectAtLeast(entries_before, 13, "history entries before shadow");
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a queued call and a changed live_rows budget rebuild from its turn" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    try shellAddFinishedTurns(alloc, &runtime, &metrics, 6, true);
    const turn_start = runtime.notebook.entries.items.len;
    try shellWritePrompt(alloc, &runtime, &metrics, "Run two commands");
    const group = types.ToolPresentationGroupId{ .turn_id = 200, .anchor_step_id = 1 };
    const pending = types.ToolLifecycleId{ .turn_id = 200, .call_id = "pending" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = pending,
        .presentation_group_id = group,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 1\"}",
    } });
    const running = types.ToolLifecycleId{ .turn_id = 200, .call_id = "running" };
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
    try std.testing.expect(source_preparation.liveToolRows(&runtime) != null);
    // The pending request is not the last tool detail, and the footer change
    // still changes live_rows.
    runtime.tail_preview_max_rows = 8;
    const footer_total = runtime.notebook.entries.items.len;
    const footer_builds = Builds.start();
    try prepare(alloc, &runtime);
    try shellExpectAtLeast(footer_builds.entriesRead(), 1, "pending footer change built something");
    try shellExpectAtMost(footer_builds.entriesRead(), footer_total - turn_start + 4, "pending footer change entriesRead");
    _ = try expectSameAsFull(alloc, &runtime);
    runtime.tail_preview_max_rows = null;
    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);

    // A shadow has no live_rows; it rebuilds the queued row from its group.
    const shadow_builds = Builds.start();
    _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running next\n");
    const shadow_total = runtime.notebook.entries.items.len;
    try shellExpectAtLeast(shadow_builds.entriesRead(), 1, "pending shadow built something");
    try shellExpectAtMost(shadow_builds.entriesRead(), shadow_total - turn_start + 4, "pending shadow entriesRead");
    _ = try expectSameAsFull(alloc, &runtime);
}

test "queued calls in two groups and a call outside the last group rebuild from the turn" {
    // Assert the start entry: only the last open group reads the budget.
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    try shellAddFinishedTurns(alloc, &runtime, &metrics, 6, true);
    const turn_start = runtime.notebook.entries.items.len;
    try shellWritePrompt(alloc, &runtime, &metrics, "Queue calls");
    const first = types.ToolLifecycleId{ .turn_id = 500, .call_id = "first" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = first,
        .presentation_group_id = .{ .turn_id = 500, .anchor_step_id = 1 },
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    const first_id = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id();
    const third = types.ToolLifecycleId{ .turn_id = 502, .call_id = "third" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = third,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    const second = types.ToolLifecycleId{ .turn_id = 501, .call_id = "second" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = second,
        .presentation_group_id = .{ .turn_id = 501, .anchor_step_id = 1 },
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    runtime.tail_preview_max_rows = 20;
    try prepare(alloc, &runtime);
    var first_index: usize = 0;
    for (runtime.notebook.entries.items, 0..) |entry, index| {
        if (entry.id() == first_id) first_index = index;
    }
    const queued = runtime.notebook.derived.memo.queued orelse return error.MissingQueuedCalls;
    try std.testing.expectEqual(first_index, queued.first);
    runtime.tail_preview_max_rows = 8;
    const total = runtime.notebook.entries.items.len;
    const builds = Builds.start();
    try prepare(alloc, &runtime);
    const queued_again = runtime.notebook.derived.memo.queued orelse return error.MissingQueuedCalls;
    try std.testing.expectEqual(first_index, queued_again.first);
    try shellExpectAtLeast(builds.entriesRead(), 1, "two groups built something");
    try shellExpectAtMost(builds.entriesRead(), total - turn_start + 4, "two groups entriesRead");
    _ = try expectSameAsFull(alloc, &runtime);
    const fourth = types.ToolLifecycleId{ .turn_id = 503, .call_id = "fourth" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = fourth,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    runtime.tail_preview_max_rows = 8;
    try prepare(alloc, &runtime);
    if (runtime.notebook.derived.memo.queued != null) return error.ExpectedNoQueuedBudget;
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a queued row moved to the end keeps the lowest entry index" {
    // Assert the start entry: the moved row changes the lowest index, not the row text.
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    try shellAddFinishedTurns(alloc, &runtime, &metrics, 6, true);
    try shellWritePrompt(alloc, &runtime, &metrics, "Move a queued row");
    const first = types.ToolLifecycleId{ .turn_id = 600, .call_id = "first" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = first,
        .presentation_group_id = .{ .turn_id = 600, .anchor_step_id = 1 },
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    const first_id = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id();
    const second = types.ToolLifecycleId{ .turn_id = 601, .call_id = "second" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = second,
        .presentation_group_id = .{ .turn_id = 601, .anchor_step_id = 1 },
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    const second_id = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id();
    try std.testing.expect(try transcript_store.replacePinnedToolStatusAtEndAtomic(&runtime, alloc, first_id, "● Queued moved\n"));
    var first_index: usize = 0;
    var second_index: usize = 0;
    for (runtime.notebook.entries.items, 0..) |entry, index| {
        if (entry.id() == first_id) first_index = index;
        if (entry.id() == second_id) second_index = index;
    }
    try std.testing.expect(first_index > second_index);
    runtime.tail_preview_max_rows = 20;
    try prepare(alloc, &runtime);
    const queued = runtime.notebook.derived.memo.queued orelse return error.MissingQueuedCalls;
    try std.testing.expectEqual(second_index, queued.first);
    runtime.tail_preview_max_rows = 8;
    try prepare(alloc, &runtime);
    const queued_after = runtime.notebook.derived.memo.queued orelse return error.MissingQueuedCalls;
    try std.testing.expectEqual(second_index, queued_after.first);
    _ = try expectSameAsFull(alloc, &runtime);
}

test "replacing the pending last row rebuilds only the current turn" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    try shellAddFinishedTurns(alloc, &runtime, &metrics, 8, true);
    const turn_start = runtime.notebook.entries.items.len;
    try shellWritePrompt(alloc, &runtime, &metrics, "Run make");
    const group = types.ToolPresentationGroupId{ .turn_id = 300, .anchor_step_id = 1 };
    const id = types.ToolLifecycleId{ .turn_id = 300, .call_id = "pending" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = id,
        .presentation_group_id = group,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    try prepare(alloc, &runtime);

    _ = try runtime.appendSemanticNotice(alloc, .{
        .topic = "permissions",
        .tone = .success,
        .body = "Auto agent approved this request: Running command.",
        .visibility = .full_only,
    });
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
        .place_after_current_transcript = true,
    } });

    const builds = Builds.start();
    try prepare(alloc, &runtime);
    const total = runtime.notebook.entries.items.len;
    try shellExpectAtLeast(builds.entriesRead(), 1, "pending replacement built something");
    try shellExpectAtMost(builds.entriesRead(), total - turn_start + 4, "pending replacement entriesRead");
    try shellExpectAtMost(total - turn_start + 4, shellCurrentTurnAllowance(&runtime, turn_start), "pending replacement allowance");
    _ = try expectSameAsFull(alloc, &runtime);
}

const ShellCommitShape = enum { turn_ends, user_messages_only };
const ShellLateCommit = enum { drop, replace_at_end, insert_placed_at_end };

fn shellExpectLateCommit(alloc: Allocator, shape: ShellCommitShape, kind: ShellLateCommit) !void {
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    try shellAddFinishedTurns(alloc, &runtime, &metrics, 8, shape == .turn_ends);
    const turn_start = runtime.notebook.entries.items.len;
    try shellWritePrompt(alloc, &runtime, &metrics, "Run the long job");
    const group = types.ToolPresentationGroupId{ .turn_id = 400, .anchor_step_id = 1 };
    var marker: u32 = 0;
    var pinned: u32 = 0;
    const pending = types.ToolLifecycleId{ .turn_id = 400, .call_id = "pending" };
    if (kind == .insert_placed_at_end) {
        _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
            .id = pending,
            .presentation_group_id = group,
            .tool_name = "run_command",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"make\"}",
        } });
        _ = try runtime.appendSemanticNotice(alloc, .{
            .topic = "permissions",
            .tone = .success,
            .body = "Auto agent approved this request: Running command.",
            .visibility = .full_only,
        });
        try prepare(alloc, &runtime);
    } else {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Read current.txt\n", .tool_status);
        pinned = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running make\n");
        marker = try runtime.appendRawTranscriptEntryClassified(alloc, "marker\n", .unknown_raw);
        try prepare(alloc, &runtime);
    }

    const builds = Builds.start();
    const committed: bool = switch (kind) {
        .drop => try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{marker}),
        .replace_at_end => try transcript_store.replacePinnedToolStatusAtEndAtomic(&runtime, alloc, pinned, "● Replaced at end\n"),
        .insert_placed_at_end => blk: {
            _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
                .id = pending,
                .presentation_group_id = group,
                .reconciles_provisional_call_id = null,
                .tool_name = "run_command",
                .activity_kind = .command,
                .arguments_json = "{\"command\":\"make\"}",
                .place_after_current_transcript = true,
            } });
            break :blk true;
        },
    };
    try std.testing.expect(committed);
    try prepare(alloc, &runtime);
    const allowance = shellCurrentTurnAllowance(&runtime, turn_start);
    try shellExpectAtMost(builds.entriesRead(), allowance, "late commit entriesRead");
    _ = try expectSameAsFull(alloc, &runtime);
}

test "a late drop does not rebuild finished turns with or without turn ends" {
    for ([_]ShellCommitShape{ .turn_ends, .user_messages_only }) |shape| {
        try shellExpectLateCommit(std.testing.allocator, shape, .drop);
    }
}

test "a late replace does not rebuild finished turns with or without turn ends" {
    for ([_]ShellCommitShape{ .turn_ends, .user_messages_only }) |shape| {
        try shellExpectLateCommit(std.testing.allocator, shape, .replace_at_end);
    }
}

test "a late insert does not rebuild finished turns with or without turn ends" {
    for ([_]ShellCommitShape{ .turn_ends, .user_messages_only }) |shape| {
        try shellExpectLateCommit(std.testing.allocator, shape, .insert_placed_at_end);
    }
}

test "memo covered returns the longest common id prefix" {
    const alloc = std.testing.allocator;
    var memo: derived.Memo = .{};
    defer memo.deinit();
    const key: derived.Key = .{ .cols = 80 };
    const entries = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "", .class = .tool_status } },
    };
    var projection: tool_group_projection.Projection = .{};
    defer projection.deinit(alloc);
    try projection.entry_actions.appendNTimes(alloc, .keep, 4);
    var overrides: std.ArrayList(derived.Override) = .empty;
    defer derived.freeOverrides(alloc, &overrides);
    try memo.replaceFrom(alloc, key, 0, 0, &entries, &projection, &overrides, null, null);
    try std.testing.expectEqual(@as(usize, 4), memo.covered(alloc, key, &entries));
    const changed = [_]transcript_blocks.TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 9, .bytes = "", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "", .class = .tool_status } },
    };
    try std.testing.expectEqual(@as(usize, 2), memo.covered(alloc, key, &changed));
    try std.testing.expectEqual(@as(usize, 3), memo.covered(alloc, key, entries[0..3]));
}

test "reply finish: newline-only assistant entry after thematic rule wraps in linear work" {
    const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    const prompt = try alloc.dupe(u8, "draw rule then blank lines");
    defer alloc.free(prompt);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = prompt }, false, &.{});
    _ = try runtime.appendAssistantThematicRule(alloc);

    const newline_count: usize = 200_000;
    const newlines = try alloc.alloc(u8, newline_count);
    defer alloc.free(newlines);
    @memset(newlines, '\n');
    _ = try runtime.streamAssistantChunk(alloc, &metrics, newlines);

    const scan_before = assistant_wrap.test_checkpoint_scan_bytes;
    try prepare(alloc, &runtime);
    const scanned = assistant_wrap.test_checkpoint_scan_bytes - scan_before;
    try std.testing.expect(scanned <= newline_count);
    try std.testing.expectEqual(@as(usize, 0), runtime.borrowedFrozenPrefix().assistant_wrap_cache.checkpoint_source_end);
    _ = try expectSameAsFull(alloc, &runtime);

    // Once non-newline output arrives after the blank prefix, a reusable
    // checkpoint is recorded and later appends wrap only the delta.
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "first visible line\n");
    try prepare(alloc, &runtime);
    try std.testing.expect(runtime.borrowedFrozenPrefix().assistant_wrap_cache.checkpoint_source_end > newline_count);
    _ = try expectSameAsFull(alloc, &runtime);

    _ = try runtime.streamAssistantChunk(alloc, &metrics, "second visible line\n");
    const delta_before = assistant_wrap.test_wrap_steps;
    try prepare(alloc, &runtime);
    try std.testing.expect(assistant_wrap.test_wrap_steps - delta_before < 100);
    _ = try expectSameAsFull(alloc, &runtime);
}

fn swapAddRows(alloc: Allocator, runtime: *TranscriptRuntime, prefix: []const u8, count: usize) !void {
    var buf: [128]u8 = undefined;
    for (0..count) |i| {
        _ = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buf, "● {s} {d}\n", .{ prefix, i }), .tool_status);
    }
}

test "whole-history swaps with the same ids rebuild from entry zero" {
    const alloc = std.testing.allocator;
    var first = testRuntime();
    defer first.deinit(alloc);
    var second = testRuntime();
    defer second.deinit(alloc);
    try swapAddRows(alloc, &first, "first", 4);
    try swapAddRows(alloc, &second, "second", 4);
    try prepare(alloc, &first);
    try prepare(alloc, &second);
    transcript_store.swapNotebookLists(&first, &second);
    try prepare(alloc, &first);
    _ = try expectSameAsFull(alloc, &first);

    var painted = testRuntime();
    defer painted.deinit(alloc);
    try swapAddRows(alloc, &painted, "painted", 4);
    try prepare(alloc, &painted);
    var projection = try resume_projection.ResumeProjection.initEmpty(alloc, &painted, 42, 1);
    defer projection.deinit();
    _ = try projection.appendUserTurn(.{ .text = @constCast("other prompt") });
    _ = try projection.appendToolStatus(.completed, "Read a different row");
    try projection.appendAssistantText("A different answer.");
    try projection.finalize();
    projection.install(&painted);
    try prepare(alloc, &painted);
    _ = try expectSameAsFull(alloc, &painted);

    var epoch = testRuntime();
    defer epoch.deinit(alloc);
    try swapAddRows(alloc, &epoch, "before-clear", 4);
    try prepare(alloc, &epoch);
    try epoch.resetVisualEpoch(alloc, "● Welcome after clear\n");
    try prepare(alloc, &epoch);
    _ = try expectSameAsFull(alloc, &epoch);

    var cleared = testRuntime();
    defer cleared.deinit(alloc);
    try swapAddRows(alloc, &cleared, "before-new", 4);
    try prepare(alloc, &cleared);
    cleared.clearTranscript(alloc);
    try swapAddRows(alloc, &cleared, "after-new", 4);
    try prepare(alloc, &cleared);
    _ = try expectSameAsFull(alloc, &cleared);

    var source = testRuntime();
    defer source.deinit(alloc);
    try swapAddRows(alloc, &source, "split", 4);
    try prepare(alloc, &source);
    var taken = testRuntime();
    defer taken.deinit(alloc);
    try taken.takeTranscriptFrom(alloc, &source, .{ .entry_id = 2, .text_offset = 0 });
    try prepare(alloc, &taken);
    _ = try expectSameAsFull(alloc, &taken);

    var main = testRuntime();
    defer main.deinit(alloc);
    var child = testRuntime();
    defer child.deinit(alloc);
    try swapAddRows(alloc, &main, "main", 4);
    try swapAddRows(alloc, &child, "child", 4);
    try prepare(alloc, &main);
    try prepare(alloc, &child);
    var hidden: runtime_mod.TranscriptSlot = .{};
    defer TranscriptRuntime.deinitSlot(&hidden, alloc);
    child.swapSlot(&hidden);
    main.swapSlot(&hidden);
    try prepare(alloc, &main);
    _ = try expectSameAsFull(alloc, &main);
}

test "a recorded write over a long command-output session copies and re-renders only the changed part" {
    var counting = testing_allocator.Counting{};
    const alloc = counting.allocator();
    var runtime = testRuntime();
    runtime.detached_commit_alloc = alloc;
    runtime.committed_frame_layout = .{ .terminal_cols = runtime.layout.cols, .terminal_rows = runtime.layout.rows };
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    const prompt = try alloc.dupe(u8, "Run the long job");
    defer alloc.free(prompt);
    _ = try runtime.writeUserPromptCard(alloc, &metrics, .{ .text = prompt }, false, &.{});
    for (0..80) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, &runtime, block_index, 100);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Commands finished.\n");
    try prepare(alloc, &runtime);
    try installStableFlowForTest(alloc, &runtime);
    const retained = transcript_store.retainedStructuredBytes(&runtime);
    try std.testing.expect(retained > 1024 * 1024);

    const alloc_before = counting.requested_bytes;
    try runtime.writeTranscriptClassified(alloc, &metrics, "● probe tool row\n", true, .tool_status);
    const write_alloc = counting.requested_bytes - alloc_before;
    if (write_alloc * 2 > retained) {
        std.debug.print("recorded write allocated {d} bytes over {d} retained bytes\n", .{ write_alloc, retained });
        return error.RecordedWriteCopiesWholeTranscript;
    }

    const first_row = for (runtime.notebook.entries.items) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .command_output) break entry.id();
    } else return error.NoCommandOutputRow;
    _ = (try runtime.insertRawBytesEntryClassifiedAfter(alloc, first_row, try alloc.dupe(u8, "[image]\n"), .unknown_raw)).?;
    runtime.resetTranscriptAnchor("test_after_insert");
    try installStableFlowForTest(alloc, &runtime);

    const rendered_before = source_preparation.override_blocks_rendered_for_test;
    try runtime.writeTranscriptClassified(alloc, &metrics, "● probe row after insert\n", true, .tool_status);
    const rendered = source_preparation.override_blocks_rendered_for_test - rendered_before;
    if (rendered > 2) {
        std.debug.print("recorded write after insert rendered {d} command blocks\n", .{rendered});
        return error.RecordedWriteRendersAllCommandBlocks;
    }
}

test "a completed command-output block is found without walking every earlier command's entries" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    for (0..80) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, &runtime, block_index, 100);

    const final_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "final-command" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = final_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf final\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, final_id, .stdout, "final output\n", true);
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, final_id, true);
    const walked_before = command_output_runtime.shown_entry_ids_walked_for_test;
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = final_id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf final" },
        .command_artifact_handle = "fx-command-probe.log",
    } });
    const walked = command_output_runtime.shown_entry_ids_walked_for_test - walked_before;
    if (walked > 256) {
        std.debug.print("command completion walked {d} shown entry ids\n", .{walked});
        return error.CommandCompletionWalksEveryCommandOutputEntry;
    }
}

test "a command-output summary completion over a long session copies no retained blocks" {
    var counting = testing_allocator.Counting{};
    const alloc = counting.allocator();
    var runtime = testRuntime();
    runtime.detached_commit_alloc = alloc;
    runtime.committed_frame_layout = .{ .terminal_cols = runtime.layout.cols, .terminal_rows = runtime.layout.rows };
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    for (0..80) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, &runtime, block_index, 100);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Commands finished.\n");
    _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
    try prepare(alloc, &runtime);
    try installStableFlowForTest(alloc, &runtime);
    const retained = transcript_store.retainedStructuredBytes(&runtime);
    try std.testing.expect(retained > 1024 * 1024);

    const final_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "measure-command" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = final_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf final\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, final_id, .stdout, "final output\n", true);

    const flush_before = counting.requested_bytes;
    const clones_before = transcript_store.entries_cloned_for_test;
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, final_id, true);
    const flush_alloc = counting.requested_bytes - flush_before;
    const flush_clones = transcript_store.entries_cloned_for_test - clones_before;
    if (flush_alloc > 256 * 1024 or flush_clones != 0) {
        std.debug.print("flush allocated {d} bytes and cloned {d} entries over {d} retained bytes\n", .{ flush_alloc, flush_clones, retained });
        return error.FlushCopiesRetainedCommandBlocks;
    }
    switch (runtime.transcript_commit_state) {
        .stable => |anchor| try std.testing.expect(std.mem.startsWith(u8, runtime.notebook.transcript.items, anchor.flow)),
        else => return error.TestExpectedStableTranscript,
    }
    var reference_view = transcript_store.readOnlyPreparationView(&runtime, false);
    const reference_message = try source_preparation.renderCompactTranscriptBytes(&reference_view, std.testing.allocator);
    defer std.testing.allocator.free(reference_message);
    try std.testing.expectEqualStrings(reference_message, runtime.notebook.transcript.items);

    const terminal_before = counting.requested_bytes;
    const terminal_clones = transcript_store.entries_cloned_for_test;
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = final_id,
        .outcome = .{ .kind = .completed, .summary = "Ran printf final" },
        .command_artifact_handle = "fx-command-probe.log",
    } });
    const terminal_alloc = counting.requested_bytes - terminal_before;
    const cloned_terminal = transcript_store.entries_cloned_for_test - terminal_clones;
    if (terminal_alloc > 256 * 1024 or cloned_terminal != 0) {
        std.debug.print("terminal allocated {d} bytes and cloned {d} entries over {d} retained bytes\n", .{ terminal_alloc, cloned_terminal, retained });
        return error.TerminalCopiesRetainedCommandBlocks;
    }
}

const ControlledAllocator = struct {
    fail_at: ?usize = null,
    op_index: usize = 0,

    fn allocator(self: *ControlledAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn failNow(self: *ControlledAllocator) bool {
        if (self.fail_at) |limit| {
            if (self.op_index == limit) {
                self.op_index += 1;
                return true;
            }
        }
        self.op_index += 1;
        return false;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ControlledAllocator = @ptrCast(@alignCast(ctx));
        if (self.failNow()) return null;
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ControlledAllocator = @ptrCast(@alignCast(ctx));
        if (self.failNow()) return false;
        return std.testing.allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ControlledAllocator = @ptrCast(@alignCast(ctx));
        if (self.failNow()) return null;
        return std.testing.allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
};

fn prepareResumedRenderFixture(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    runtime.* = testRuntime();
    var metrics: types.Metrics = .{};
    for (0..4) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, runtime, block_index, 2);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Commands finished.\n");
    _ = try command_output_runtime.syncCommandOutputBlockEntries(runtime, alloc);
    try prepare(alloc, runtime);
}

fn addActiveCommandFlush(alloc: Allocator, runtime: *TranscriptRuntime, call_id: []const u8) !types.ToolLifecycleId {
    var metrics: types.Metrics = .{};
    const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = call_id };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf final\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, id, .stdout, "final output\n", true);
    _ = try command_output_runtime.syncCommandOutputBlockEntries(runtime, alloc);
    return id;
}

test "resumed compact render rejects stale memo and style changes" {
    const alloc = std.testing.allocator;
    var style_runtime = testRuntime();
    defer style_runtime.deinit(alloc);
    try prepareResumedRenderFixture(alloc, &style_runtime);
    style_runtime.command_output_render.styles.dim_style = "\x1b[2m";
    var style_view = transcript_store.readOnlyPreparationView(&style_runtime, false);
    try std.testing.expect((try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&style_view, alloc)) == null);
    const style_full = try source_preparation.renderCompactTranscriptBytes(&style_view, alloc);
    defer alloc.free(style_full);

    var memo_runtime = testRuntime();
    defer memo_runtime.deinit(alloc);
    try prepareResumedRenderFixture(alloc, &memo_runtime);
    const boundary = frozen_prefix.boundary(memo_runtime.notebook.entries.items);
    try std.testing.expect(boundary > 1);
    memo_runtime.notebook.derived.memo.projection.entry_actions.items.len = 1;
    var memo_view = transcript_store.readOnlyPreparationView(&memo_runtime, false);
    try std.testing.expect((try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&memo_view, alloc)) == null);
}

test "resumed compact render does not split a tool group at the assistant boundary" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const group = types.ToolPresentationGroupId{ .turn_id = 1, .anchor_step_id = 1 };
    const first_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "group-before.txt" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = first_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"before.txt\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = first_id,
        .outcome = .{ .kind = .completed, .summary = "Read before.txt" },
    } });
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Checking the next file.\n");
    try prepare(alloc, &runtime);

    const second_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "group-after.txt" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = second_id,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"after.txt\"}",
    } });
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = second_id,
        .outcome = .{ .kind = .completed, .summary = "Read after.txt" },
    } });
    var view = transcript_store.readOnlyPreparationView(&runtime, false);
    const resumed = try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&view, alloc);
    if (resumed) |bytes| {
        defer alloc.free(bytes);
        const full = try source_preparation.renderCompactTranscriptBytes(&view, alloc);
        defer alloc.free(full);
        try std.testing.expectEqualStrings(full, bytes);
    }
}

test "resumed compact render keeps an override for a block crossing the prefix boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var runtime = testRuntime();
    var metrics: types.Metrics = .{};
    const status_id = try runtime.appendRawBytesEntryClassified(alloc, "Running command\n", .unknown_raw);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Working.\n");
    try prepare(alloc, &runtime);
    const output_id = try runtime.appendRawBytesEntryClassified(alloc, "out\n", .command_output);
    var block: command_output_runtime.CommandOutputBlock = .{
        .entry_id = output_id,
        .override_relevance = .unknown,
        .entry_id_order = .ordered,
    };
    try block.lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "block status\n"), .entry_id = status_id, .terminated = true });
    try block.lines.append(alloc, .{ .stream = .stdout, .text = try alloc.dupe(u8, "out\n"), .entry_id = output_id, .terminated = true });
    try block.source_entry_ids.append(alloc, output_id);
    try runtime.notebook.command_output_blocks.append(alloc, block);
    const output_index = runtime.notebook.entries.items.len - 1;
    derived.noteRowsAt(&runtime.notebook, output_index);
    var view = transcript_store.readOnlyPreparationView(&runtime, false);
    const resumed_cross = try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&view, alloc);
    if (resumed_cross) |bytes| alloc.free(bytes);
    try std.testing.expect(resumed_cross == null);
    derived.noteRowsAt(&runtime.notebook, 0);
    const full = try source_preparation.renderCompactTranscriptBytes(&view, alloc);
    defer alloc.free(full);
    try std.testing.expect(std.mem.find(u8, full, "block status") != null);
}

test "resumed compact render allocation failures leave live state unchanged" {
    var controlled: ControlledAllocator = .{};
    const alloc = controlled.allocator();
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    try prepareResumedRenderFixture(alloc, &runtime);
    _ = try addActiveCommandFlush(alloc, &runtime, "resumed-alloc");
    const entries_before = runtime.notebook.entries.items.len;
    const blocks_before = runtime.notebook.command_output_blocks.items.len;
    const transcript_before = try alloc.dupe(u8, runtime.notebook.transcript.items);
    defer alloc.free(transcript_before);
    var view = transcript_store.readOnlyPreparationView(&runtime, false);
    var fail_index: usize = 0;
    while (fail_index < 4096) : (fail_index += 1) {
        controlled.fail_at = fail_index;
        controlled.op_index = 0;
        const attempt = source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&view, alloc) catch |err| switch (err) {
            error.OutOfMemory => {
                if (entries_before != runtime.notebook.entries.items.len or
                    blocks_before != runtime.notebook.command_output_blocks.items.len or
                    !std.mem.eql(u8, transcript_before, runtime.notebook.transcript.items))
                {
                    return error.ResumedRenderMutatedState;
                }
                continue;
            },
            else => return err,
        };
        const bytes = attempt orelse return error.TestExpectedResumedRender;
        controlled.fail_at = null;
        alloc.free(bytes);
        break;
    }
    try std.testing.expect(fail_index > 0);
}

fn addWaitingCall(alloc: Allocator, runtime: *TranscriptRuntime, turn_id: u64, call_id: []const u8) !types.ToolLifecycleId {
    const group = types.ToolPresentationGroupId{ .turn_id = turn_id, .anchor_step_id = 1 };
    const pending = types.ToolLifecycleId{ .turn_id = turn_id, .call_id = call_id };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = pending,
        .presentation_group_id = group,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 1\"}",
    } });
    const running = types.ToolLifecycleId{ .turn_id = turn_id, .call_id = "running-next" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = running,
        .presentation_group_id = group,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"make\"}",
    } });
    return pending;
}

test "resumed compact render rebuilds a pending request after a budget change and shorter id prefix" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    try prepareResumedRenderFixture(alloc, &runtime);
    try std.testing.expect(runtime.notebook.derived.memo.queued == null);
    _ = try addWaitingCall(alloc, &runtime, 700, "waiting-render");
    try prepare(alloc, &runtime);
    try std.testing.expect(runtime.notebook.derived.memo.queued == null);

    var view = transcript_store.readOnlyPreparationView(&runtime, false);
    view.tail_preview_max_rows = 8;
    const resumed = (try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&view, alloc)) orelse
        return error.TestExpectedResumedRender;
    defer alloc.free(resumed);
    const full = try source_preparation.renderCompactTranscriptBytes(&view, alloc);
    defer alloc.free(full);
    try std.testing.expectEqualStrings(full, resumed);

    const last = runtime.notebook.entries.items.len - 1;
    const old_id = runtime.notebook.entries.items[last].raw_bytes.id;
    runtime.notebook.entries.items[last].raw_bytes.id = runtime.notebook.next_entry_id;
    runtime.notebook.next_entry_id +%= 1;
    try std.testing.expect(runtime.notebook.entries.items[last].raw_bytes.id != old_id);
    const shorter_covered = runtime.notebook.derived.memo.covered(
        alloc,
        runtime.notebook.derived.memo.key,
        runtime.notebook.entries.items,
    );
    try std.testing.expectEqual(last, shorter_covered);
    var shorter_view = transcript_store.readOnlyPreparationView(&runtime, false);
    shorter_view.tail_preview_max_rows = 8;
    const resumed_shorter = (try source_preparation.renderCompactTranscriptBytesFromResumedPrefix(&shorter_view, alloc)) orelse
        return error.TestExpectedShorterResumedRender;
    defer alloc.free(resumed_shorter);
    const full_shorter = try source_preparation.renderCompactTranscriptBytes(&shorter_view, alloc);
    defer alloc.free(full_shorter);
    try std.testing.expectEqualStrings(full_shorter, resumed_shorter);
}

fn setupWaitingFlushFixture(alloc: Allocator, runtime: *TranscriptRuntime) !struct {
    active: types.ToolLifecycleId,
    pending_entry_id: u32,
} {
    runtime.* = testRuntime();
    var metrics: types.Metrics = .{};
    for (0..2) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, runtime, block_index, 2);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Commands finished.\n");
    _ = try command_output_runtime.syncCommandOutputBlockEntries(runtime, alloc);
    const pending = try addWaitingCall(alloc, runtime, 800, "waiting-flush");
    const active = types.ToolLifecycleId{ .turn_id = 801, .call_id = "active-flush" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = active,
        .presentation_group_id = .{ .turn_id = 801, .anchor_step_id = 1 },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"printf final\"}",
    } });
    try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, active, .stdout, "final output\n", true);
    _ = try command_output_runtime.syncCommandOutputBlockEntries(runtime, alloc);
    runtime.tail_preview_max_rows = 8;
    try prepare(alloc, runtime);
    return .{
        .active = active,
        .pending_entry_id = runtime.toolActivityRecord(pending).?.entry_id,
    };
}

test "in-place command flush with a pending request matches the shadow path" {
    const alloc = std.testing.allocator;
    var in_place = testRuntime();
    defer in_place.deinit(alloc);
    const fixture = try setupWaitingFlushFixture(alloc, &in_place);
    in_place.tail_preview_max_rows = 20;
    try std.testing.expect(in_place.notebook.command_output_state_clean);
    try std.testing.expect(command_output_runtime.commandOutputEntriesSynced(&in_place));

    var shadow = testRuntime();
    defer shadow.deinit(alloc);
    const shadow_fixture = try setupWaitingFlushFixture(alloc, &shadow);
    shadow.tail_preview_max_rows = 20;
    shadow.notebook.command_output_state_clean = false;

    var metrics: types.Metrics = .{};
    const clones_before = transcript_store.entries_cloned_for_test;
    try in_place.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, fixture.active, true);
    try std.testing.expectEqual(clones_before, transcript_store.entries_cloned_for_test);
    try std.testing.expect(in_place.notebook.derived.memo.queued != null);
    try shadow.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, shadow_fixture.active, true);
    try std.testing.expectEqualStrings(shadow.notebook.transcript.items, in_place.notebook.transcript.items);
    try std.testing.expectEqual(shadow.notebook.entries.items.len, in_place.notebook.entries.items.len);
    for (shadow.notebook.entries.items, in_place.notebook.entries.items) |a, b| try std.testing.expectEqual(a.id(), b.id());
}

test "in-place command flush restores the transcript and notes on allocation failure" {
    var controlled: ControlledAllocator = .{};
    const alloc = controlled.allocator();
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    const fixture = try setupWaitingFlushFixture(alloc, &runtime);
    runtime.tail_preview_max_rows = 20;
    var metrics: types.Metrics = .{};

    const expected_ids = try std.testing.allocator.dupe(u32, blk: {
        var ids: [256]u32 = undefined;
        for (runtime.notebook.entries.items, 0..) |entry, index| ids[index] = entry.id();
        break :blk ids[0..runtime.notebook.entries.items.len];
    });
    defer std.testing.allocator.free(expected_ids);
    const expected_rendered = try transcript_blocks.renderEntriesToBytes(
        std.testing.allocator,
        runtime.notebook.entries.items,
        runtime.layout.cols,
        runtime.command_output_render.styles,
    );
    defer std.testing.allocator.free(expected_rendered);
    const expected_transcript = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(expected_transcript);
    const expected_notes = runtime.notebook.derived.currentFloors();
    const expected_queued = runtime.notebook.derived.memo.queued;
    const expected_next = runtime.notebook.next_entry_id;

    var failures: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 4096) : (fail_index += 1) {
        controlled.fail_at = fail_index;
        controlled.op_index = 0;
        runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, fixture.active, true) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => {
                failures += 1;
                try std.testing.expectEqual(expected_ids.len, runtime.notebook.entries.items.len);
                for (expected_ids, runtime.notebook.entries.items) |id, entry| try std.testing.expectEqual(id, entry.id());
                const after = try transcript_blocks.renderEntriesToBytes(
                    std.testing.allocator,
                    runtime.notebook.entries.items,
                    runtime.layout.cols,
                    runtime.command_output_render.styles,
                );
                defer std.testing.allocator.free(after);
                try std.testing.expectEqualStrings(expected_rendered, after);
                try std.testing.expectEqualStrings(expected_transcript, runtime.notebook.transcript.items);
                try std.testing.expectEqualDeep(expected_notes, runtime.notebook.derived.currentFloors());
                try std.testing.expectEqual(expected_queued, runtime.notebook.derived.memo.queued);
                try std.testing.expectEqual(expected_next, runtime.notebook.next_entry_id);
                continue;
            },
            else => return err,
        };
        controlled.fail_at = null;
        break;
    }
    try std.testing.expect(fail_index > 0);
    try std.testing.expect(failures > 0);
    try std.testing.expectEqual(expected_ids.len, runtime.notebook.entries.items.len);
}

fn installStableFlowWithoutLiveRows(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    var view = transcript_store.readOnlyPreparationView(runtime, false);
    var source = try source_preparation.prepareRetentionSource(&view, alloc);
    defer source.deinit(alloc);
    const flow = try alloc.dupe(u8, source.bytes);
    var flow_handed = false;
    errdefer if (!flow_handed) alloc.free(flow);
    var identity = try source_preparation.RetentionIdentity.capture(runtime, alloc, &source);
    var identity_handed = false;
    errdefer if (!identity_handed) identity.deinit(alloc);
    std.debug.assert(runtime.transcript_commit_state == .invalid);
    runtime.transcript_commit_state = .{ .stable = .{
        .history_catchup_pending = false,
        .normal_buffer_recovery_pending = false,
        .flow = flow,
        .retention_identity = identity,
        .visual_offset = 0,
        .history_visual_offset = 0,
        .total_visual_rows = if (source.transcript_visual_row_offsets.len > 0)
            source.transcript_visual_row_offsets[source.transcript_visual_row_offsets.len - 1]
        else
            0,
        .selection = .{ .start_line = 0, .top_row = 1, .bottom_row = runtime.layout.content_bottom, .partial_skip_rows = 0, .line_count = 1 },
        .cursor_row = 1,
        .cursor_col = 1,
        .occupied_last_row = 1,
        .occupied_last_row_blank = false,
        .layout_id = 0,
    } };
    flow_handed = true;
    identity_handed = true;
}

fn setupWaitingAppendFixture(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    runtime.* = testRuntime();
    var metrics: types.Metrics = .{};
    for (0..2) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, runtime, block_index, 2);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Commands finished.\n");
    _ = try command_output_runtime.syncCommandOutputBlockEntries(runtime, alloc);
    _ = try addWaitingCall(alloc, runtime, 900, "waiting-append");
    runtime.tail_preview_max_rows = 8;
    try prepare(alloc, runtime);
    try installStableFlowWithoutLiveRows(alloc, runtime);
    runtime.tail_preview_max_rows = 20;
}

test "in-place append with a pending request matches the shadow path" {
    const alloc = std.testing.allocator;
    var in_place = testRuntime();
    defer in_place.deinit(alloc);
    try setupWaitingAppendFixture(alloc, &in_place);
    var shadow = testRuntime();
    defer shadow.deinit(alloc);
    try setupWaitingAppendFixture(alloc, &shadow);
    shadow.notebook.command_output_state_clean = false;

    var metrics: types.Metrics = .{};
    const clones_before = transcript_store.entries_cloned_for_test;
    _ = try transcript_store.writeRecordedTranscriptClassifiedAtomic(&in_place, alloc, &metrics, "● Pending notice\n", .tool_status);
    try std.testing.expectEqual(clones_before, transcript_store.entries_cloned_for_test);
    _ = try transcript_store.writeRecordedTranscriptClassifiedAtomic(&shadow, alloc, &metrics, "● Pending notice\n", .tool_status);
    try std.testing.expectEqualStrings(shadow.notebook.transcript.items, in_place.notebook.transcript.items);
    try std.testing.expectEqual(shadow.notebook.entries.items.len, in_place.notebook.entries.items.len);
}

test "in-place append restores staged entry and notes on allocation failure" {
    var controlled: ControlledAllocator = .{};
    const alloc = controlled.allocator();
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    try setupWaitingAppendFixture(alloc, &runtime);
    var metrics: types.Metrics = .{};

    const ids_before = try std.testing.allocator.dupe(u32, blk: {
        var ids: [256]u32 = undefined;
        for (runtime.notebook.entries.items, 0..) |entry, index| ids[index] = entry.id();
        break :blk ids[0..runtime.notebook.entries.items.len];
    });
    defer std.testing.allocator.free(ids_before);
    const transcript_before = try std.testing.allocator.dupe(u8, runtime.notebook.transcript.items);
    defer std.testing.allocator.free(transcript_before);
    const notes_before = runtime.notebook.derived.currentFloors();
    const queued_before = runtime.notebook.derived.memo.queued;
    const next_before = runtime.notebook.next_entry_id;

    var failures: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 4096) : (fail_index += 1) {
        controlled.fail_at = fail_index;
        controlled.op_index = 0;
        _ = transcript_store.writeRecordedTranscriptClassifiedAtomic(&runtime, alloc, &metrics, "● Pending notice\n", .tool_status) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => {
                failures += 1;
                try std.testing.expectEqual(ids_before.len, runtime.notebook.entries.items.len);
                for (ids_before, runtime.notebook.entries.items) |id, entry| try std.testing.expectEqual(id, entry.id());
                try std.testing.expectEqualStrings(transcript_before, runtime.notebook.transcript.items);
                try std.testing.expectEqualDeep(notes_before, runtime.notebook.derived.currentFloors());
                try std.testing.expectEqual(queued_before, runtime.notebook.derived.memo.queued);
                try std.testing.expectEqual(next_before, runtime.notebook.next_entry_id);
                continue;
            },
            else => return err,
        };
        controlled.fail_at = null;
        break;
    }
    try std.testing.expect(fail_index > 0);
    try std.testing.expect(failures > 0);
    try std.testing.expectEqual(ids_before.len + 1, runtime.notebook.entries.items.len);
}

fn setupPausedPreviewFlushFixture(alloc: Allocator, runtime: *TranscriptRuntime) !types.ToolLifecycleId {
    runtime.* = testRuntime();
    var metrics: types.Metrics = .{};
    for (0..2) |block_index| try command_output_runtime.appendFinishedCommandBlockForTest(alloc, runtime, block_index, 2);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Commands finished.\n");
    const code = try alloc.dupe(u8, "line-1\nline-2\nline-3\nline-4\nline-5\nline-6\n");
    defer alloc.free(code);
    var events = [_]assistant_presentation.Event{.{ .code_block = .{
        .language = @constCast("python"),
        .code = code,
    } }};
    transcript_store.setAssistantTail(runtime, alloc, try transcript_store.tailEntriesFromEvents(alloc, &events));
    runtime.tail_preview_max_rows = 20;
    try prepare(alloc, runtime);
    runtime.tail_preview_max_rows = 1;
    try prepare(alloc, runtime);
    return addActiveCommandFlush(alloc, runtime, "paused-preview");
}

fn previewCode(entry: ?transcript_blocks.TranscriptEntry) ?[]const u8 {
    const value = entry orelse return null;
    return switch (value) {
        .assistant_code_block => |block| block.block.code,
        else => null,
    };
}

test "in-place command flush ignores live paused previews and matches the shadow path" {
    const alloc = std.testing.allocator;
    var in_place = testRuntime();
    defer in_place.deinit(alloc);
    const id = try setupPausedPreviewFlushFixture(alloc, &in_place);
    const paused_before = in_place.tail_block_previews.pausedBlock();
    try std.testing.expect(paused_before != null);
    const slot_index = paused_before.?.index;
    const before_code = previewCode(in_place.tail_block_previews.slotAt(slot_index).?.preview_entry);
    const code_copy = try alloc.dupe(u8, before_code orelse return error.TestExpectedPreview);
    defer alloc.free(code_copy);
    const slots_before = in_place.tail_block_previews.slots.items.len;

    var shadow = testRuntime();
    defer shadow.deinit(alloc);
    const shadow_id = try setupPausedPreviewFlushFixture(alloc, &shadow);
    shadow.notebook.command_output_state_clean = false;
    const clone_before = transcript_store.entries_cloned_for_test;
    try std.testing.expect(in_place.notebook.command_output_state_clean);
    try std.testing.expect(command_output_runtime.commandOutputEntriesSynced(&in_place));

    var metrics: types.Metrics = .{};
    try in_place.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, id, true);
    try std.testing.expectEqual(clone_before, transcript_store.entries_cloned_for_test);
    try std.testing.expectEqual(slots_before, in_place.tail_block_previews.slots.items.len);
    const paused_after = in_place.tail_block_previews.pausedBlock();
    try std.testing.expect(paused_after != null);
    try std.testing.expectEqual(slot_index, paused_after.?.index);
    const after_code = previewCode(in_place.tail_block_previews.slotAt(slot_index).?.preview_entry);
    try std.testing.expectEqualStrings(code_copy, after_code orelse return error.TestExpectedPreview);

    try shadow.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, shadow_id, true);
    try std.testing.expectEqualStrings(shadow.notebook.transcript.items, in_place.notebook.transcript.items);
    try std.testing.expectEqual(shadow.notebook.command_output_blocks.items.len, in_place.notebook.command_output_blocks.items.len);
}

test "zero-column command-output flush matches the shadow path" {
    const alloc = std.testing.allocator;
    var transcripts: [2]?[]u8 = @splat(null);
    defer for (transcripts) |maybe| if (maybe) |bytes| alloc.free(bytes);
    for (0..2) |case| {
        var runtime = testRuntime();
        runtime.layout.cols = 0;
        runtime.detached_commit_alloc = alloc;
        defer runtime.deinit(alloc);
        var metrics: types.Metrics = .{};
        _ = try runtime.writeTranscript(alloc, &metrics, "existing transcript\n", true);
        try command_output_runtime.appendFinishedCommandBlockForTest(alloc, &runtime, 0, 2);
        _ = try runtime.appendAssistantTurnEntry(alloc);
        _ = try runtime.streamAssistantChunk(alloc, &metrics, "Done.\n");
        _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "zero-columns" };
        _ = try runtime.applyToolLifecycle(alloc, .{ .authoritative_started = .{
            .id = id,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
            .arguments_json = "{\"command\":\"printf zero\"}",
        } });
        try runtime.writeCommandOutputChunkForLifecycle(alloc, &metrics, .{}, id, .stdout, "final output\n", true);
        _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
        try installStableFlowForTest(alloc, &runtime);
        try std.testing.expect(runtime.transcript_commit_state == .stable);
        try std.testing.expect(runtime.notebook.transcript.items.len > 0);
        if (case == 1) runtime.notebook.command_output_state_clean = false;
        try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, id, true);
        try std.testing.expect(runtime.transcript_commit_state == .invalid);
        transcripts[case] = try alloc.dupe(u8, runtime.notebook.transcript.items);
        try std.testing.expect(runtime.notebook.command_output_blocks.items.len > 0);
        try std.testing.expect(runtime.notebook.command_output_blocks.items[runtime.notebook.command_output_blocks.items.len - 1].entry_id != null);
    }
    try std.testing.expectEqualStrings(transcripts[1].?, transcripts[0].?);
}

test "pruned-range-only block flush matches the shadow path" {
    const alloc = std.testing.allocator;
    var transcripts: [2]?[]u8 = @splat(null);
    defer for (transcripts) |maybe| if (maybe) |bytes| alloc.free(bytes);
    for (0..2) |case| {
        var runtime = testRuntime();
        defer runtime.deinit(alloc);
        var metrics: types.Metrics = .{};
        _ = try runtime.writeTranscript(alloc, &metrics, "existing\n", true);
        const anchor_id = try runtime.appendRawBytesEntryClassified(alloc, try alloc.dupe(u8, "anchor\n"), .command_output);
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "pruned-range-only" };
        const block: command_output_runtime.CommandOutputBlock = .{
            .entry_id = anchor_id,
            .lifecycle_id = .{ .turn_id = id.turn_id, .call_id = try alloc.dupe(u8, id.call_id) },
            .override_relevance = .none,
            .entry_id_order = .ordered,
            .pruned_ranges = .empty,
        };
        var owned = block;
        try owned.pruned_ranges.append(alloc, .{ .anchor_entry_id = anchor_id, .start_record = 0, .end_record = 1 });
        try runtime.notebook.command_output_blocks.append(alloc, owned);
        _ = try command_output_runtime.syncCommandOutputBlockEntries(&runtime, alloc);
        runtime.notebook.command_output_state_clean = case != 1;
        try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, id, true);
        try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
        for (runtime.notebook.entries.items) |entry| {
            try std.testing.expect(entry.id() != anchor_id);
        }
        transcripts[case] = try alloc.dupe(u8, runtime.notebook.transcript.items);
    }
    try std.testing.expectEqualStrings(transcripts[1].?, transcripts[0].?);
}

test "empty command-output block flush matches the shadow path" {
    const alloc = std.testing.allocator;
    var transcripts: [2][]u8 = undefined;
    defer for (transcripts) |bytes| alloc.free(bytes);
    for (0..2) |case| {
        var runtime = testRuntime();
        defer runtime.deinit(alloc);
        var metrics: types.Metrics = .{};
        _ = try runtime.writeTranscript(alloc, &metrics, "existing\n", true);
        const id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "empty-command" };
        const block: command_output_runtime.CommandOutputBlock = .{
            .lifecycle_id = .{ .turn_id = id.turn_id, .call_id = try alloc.dupe(u8, id.call_id) },
            .override_relevance = .none,
            .entry_id_order = .ordered,
        };
        try runtime.notebook.command_output_blocks.append(alloc, block);
        runtime.notebook.command_output_state_clean = case == 0;
        try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, id, true);
        try std.testing.expectEqual(@as(usize, 0), runtime.notebook.command_output_blocks.items.len);
        transcripts[case] = try alloc.dupe(u8, runtime.notebook.transcript.items);
    }
    try std.testing.expectEqualStrings(transcripts[1], transcripts[0]);
}

test "command-output flush allocation is not a transcript copy near the transcript cap" {
    var counting = testing_allocator.Counting{};
    const alloc = counting.allocator();
    var runtime = testRuntime();
    runtime.notebook.max_transcript_bytes = 64 * 1024;
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    const line = "row abcdefghijklmnopqrstuvwxyz 0123456789 abcdefghijklmnopqrstuvwxyz\n";
    for (0..900) |_| _ = try runtime.writeTranscriptClassified(alloc, &metrics, line, true, .unknown_raw);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Done.\n");
    try prepare(alloc, &runtime);
    const id = try addActiveCommandFlush(alloc, &runtime, "capped-flush");
    const live_len = runtime.notebook.transcript.items.len;
    try std.testing.expect(live_len > 48 * 1024);
    const clones_before = transcript_store.entries_cloned_for_test;
    const before = counting.requested_bytes;
    try runtime.flushCommandOutputSummaryForLifecycle(alloc, &metrics, .{}, id, true);
    const flush_alloc = counting.requested_bytes - before;
    try std.testing.expectEqual(clones_before, transcript_store.entries_cloned_for_test);
    if (flush_alloc > live_len * 9 / 2) {
        std.debug.print("flush allocated {d} bytes with a {d} byte transcript\n", .{ flush_alloc, live_len });
        return error.FlushCopiesTranscriptBuffer;
    }
}
