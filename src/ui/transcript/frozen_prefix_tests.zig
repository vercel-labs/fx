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

test "a different live_rows is not reused when any tool detail is pending" {
    const alloc = std.testing.allocator;
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};

    try shellAddFinishedTurns(alloc, &runtime, &metrics, 6, true);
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
    const entries_before = runtime.notebook.entries.items.len;

    // The pending request is not the last tool detail, and the footer change
    // still changes live_rows.
    runtime.tail_preview_max_rows = 8;
    const footer_builds = Builds.start();
    try prepare(alloc, &runtime);
    try shellExpectAtLeast(footer_builds.entriesRead(), entries_before, "pending footer change entriesRead");

    // A shadow has no live_rows; with a pending request it must not reuse the
    // screen's live_rows projection.
    const shadow_builds = Builds.start();
    _ = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Running next\n");
    try shellExpectAtLeast(shadow_builds.entriesRead(), entries_before, "pending shadow entriesRead");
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

fn shellEntryExists(runtime: *const TranscriptRuntime, id: u32) bool {
    for (runtime.notebook.entries.items) |entry| {
        if (entry.id() == id) return true;
    }
    return false;
}

fn shellPickToolEntry(runtime: *const TranscriptRuntime) ?u32 {
    var index = runtime.notebook.entries.items.len;
    while (index > 0) {
        index -= 1;
        const entry = runtime.notebook.entries.items[index];
        if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status) return entry.raw_bytes.id;
    }
    return null;
}

fn shellPrepareOmitting(alloc: Allocator, runtime: *TranscriptRuntime) !void {
    const id = shellPickToolEntry(runtime) orelse return;
    var source = try source_preparation.prepareTranscriptSourceOmittingToolGroupEntry(runtime, alloc, id);
    source.deinit(alloc);
}

fn shellHasToolRowBefore(runtime: *const TranscriptRuntime, end: usize) bool {
    for (runtime.notebook.entries.items[0..@min(end, runtime.notebook.entries.items.len)]) |entry| {
        if (entry == .raw_bytes and entry.raw_bytes.class == .tool_status) return true;
    }
    return false;
}

/// Prepares `runtime` and reports whether the one projection it built started
/// after at least one tool row, so the preparation reused a finished turn.
fn shellPrepareReusingFinished(alloc: Allocator, runtime: *TranscriptRuntime) !bool {
    const total = runtime.notebook.entries.items.len;
    const builds = Builds.start();
    try prepare(alloc, runtime);
    if (builds.count() == 0) return shellHasToolRowBefore(runtime, total);
    if (builds.count() != 1) return false;
    const read = builds.entriesRead();
    if (read >= total) return false;
    return shellHasToolRowBefore(runtime, total - read);
}

fn shellDriveRandom(alloc: Allocator, random: std.Random) !void {
    var runtime = testRuntime();
    defer runtime.deinit(alloc);
    var metrics: types.Metrics = .{};
    var raw_ids: [64]u32 = undefined;
    var raw_count: usize = 0;
    var pinned_ids: [64]u32 = undefined;
    var pinned_count: usize = 0;

    try shellAddFinishedTurns(alloc, &runtime, &metrics, 16, true);
    try shellWritePrompt(alloc, &runtime, &metrics, "Before clear");
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Resumed before clear\n", .tool_status);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Answer before clear.\n");
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 900 });
    try shellWritePrompt(alloc, &runtime, &metrics, "Steer before clear");

    // Ctrl+L hides everything except pinned rows.
    try runtime.resetVisualEpoch(alloc, "● Welcome after clear\n");
    try shellWritePrompt(alloc, &runtime, &metrics, "After clear");
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "● Resumed after clear\n", .tool_status);
    _ = try runtime.appendAssistantTurnEntry(alloc);
    _ = try runtime.streamAssistantChunk(alloc, &metrics, "Recap after clear.\n");
    _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = 800 });

    const visible_start = runtime.notebook.entries.items.len;
    try shellWritePrompt(alloc, &runtime, &metrics, "Steer after clear");
    const pending = types.ToolLifecycleId{ .turn_id = 500, .call_id = "pending" };
    _ = try runtime.applyToolLifecycle(alloc, .{ .provisional = .{
        .id = pending,
        .presentation_group_id = .{ .turn_id = 500, .anchor_step_id = 1 },
        .tool_name = "run_command",
        .activity_kind = .command,
        .arguments_json = "{\"command\":\"sleep 1\"}",
    } });
    const pending_entry = runtime.toolActivityRecord(pending).?.entry_id;
    runtime.tail_preview_max_rows = 20;
    try prepare(alloc, &runtime);
    try std.testing.expect(source_preparation.liveToolRows(&runtime) != null);
    runtime.tail_preview_max_rows = 6;
    try prepare(alloc, &runtime);
    var pending_omitted = try source_preparation.prepareTranscriptSourceOmittingToolGroupEntry(&runtime, alloc, pending_entry);
    pending_omitted.deinit(alloc);
    _ = try expectSameAsFull(alloc, &runtime);
    _ = try runtime.applyToolLifecycle(alloc, .{ .terminal = .{
        .id = pending,
        .outcome = .{ .kind = .completed, .summary = "Ran sleep 1" },
    } });
    try prepare(alloc, &runtime);
    _ = try expectSameAsFull(alloc, &runtime);

    var commits: usize = 0;
    var reused_finished: usize = 0;
    const steps = 1 + random.uintLessThan(usize, 6);
    for (0..steps) |step| {
        var buffer: [96]u8 = undefined;
        switch (random.uintLessThan(usize, 12)) {
            0 => {
                const id = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, try std.mem.print(&buffer, "● Pinned step {d}\n", .{step}));
                if (pinned_count < pinned_ids.len) {
                    pinned_ids[pinned_count] = id;
                    pinned_count += 1;
                }
            },
            1 => {
                const id = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buffer, "● Resumed step {d}\n", .{step}), .tool_status);
                if (raw_count < raw_ids.len) {
                    raw_ids[raw_count] = id;
                    raw_count += 1;
                }
            },
            2 => {
                const id = try runtime.appendRawTranscriptEntryClassified(alloc, try std.mem.print(&buffer, "notice step {d}\n", .{step}), .unknown_raw);
                if (raw_count < raw_ids.len) {
                    raw_ids[raw_count] = id;
                    raw_count += 1;
                }
            },
            3 => if (raw_count > 0) {
                const id = raw_ids[random.uintLessThan(usize, raw_count)];
                if (shellEntryExists(&runtime, id)) {
                    _ = try runtime.updateRawBytesEntry(alloc, id, try std.mem.print(&buffer, "● Updated step {d}\n", .{step}));
                }
            } else {},
            4 => if (pinned_count > 0) {
                const id = pinned_ids[random.uintLessThan(usize, pinned_count)];
                if (shellEntryExists(&runtime, id)) {
                    _ = try transcript_store.replacePinnedToolStatusAtomic(&runtime, alloc, id, try std.mem.print(&buffer, "● Replaced step {d}\n", .{step}));
                }
            } else {},
            5 => if (pinned_count > 0) {
                const id = pinned_ids[random.uintLessThan(usize, pinned_count)];
                if (shellEntryExists(&runtime, id)) {
                    _ = try transcript_store.replacePinnedToolStatusAtEndAtomic(&runtime, alloc, id, try std.mem.print(&buffer, "● Moved step {d}\n", .{step}));
                }
            } else {},
            6 => if (raw_count > 0) {
                const id = raw_ids[random.uintLessThan(usize, raw_count)];
                if (shellEntryExists(&runtime, id)) {
                    _ = try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{id});
                }
            } else {},
            7 => {
                _ = try runtime.appendSemanticNotice(alloc, .{ .topic = "version", .tone = .neutral, .body = "0.0.16" });
            },
            8 => {
                _ = try runtime.appendTurnSummaryEntry(alloc, .{ .turn_duration_ms = step * 100 });
            },
            9 => {
                try shellWritePrompt(alloc, &runtime, &metrics, "Steering message");
            },
            10 => if (raw_count > 0) {
                const id = raw_ids[random.uintLessThan(usize, raw_count)];
                _ = runtime.hideEntryInline(id);
            } else {},
            else => runtime.tail_preview_max_rows = @intCast(4 + random.uintLessThan(usize, 16)),
        }
        commits += 1;
        if (try shellPrepareReusingFinished(alloc, &runtime)) reused_finished += 1;
        _ = try expectSameAsFull(alloc, &runtime);
        try shellPrepareOmitting(alloc, &runtime);
    }

    // Change a middle entry while the last entry id stays the same, so the
    // unchanged-end fast path relies on the write's note and still matches a
    // full projection.
    if (runtime.notebook.entries.items.len > visible_start + 4) {
        var anchor: ?u32 = null;
        var to_drop: ?u32 = null;
        const before_last = runtime.notebook.entries.items[visible_start .. runtime.notebook.entries.items.len - 1];
        for (before_last) |entry| {
            if (entry != .raw_bytes or entry.raw_bytes.lifecycle_pinned) continue;
            if (entry.raw_bytes.class != .tool_status) continue;
            if (anchor == null) {
                anchor = entry.raw_bytes.id;
            } else if (to_drop == null) {
                to_drop = entry.raw_bytes.id;
                break;
            }
        }
        if (anchor != null and to_drop != null) {
            const last_before = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id();
            _ = (try runtime.insertRawBytesEntryClassifiedAfter(alloc, anchor.?, "middle change\n", .unknown_raw)).?;
            _ = try transcript_store.dropEntriesAtomic(&runtime, alloc, &.{to_drop.?});
            const last_after = runtime.notebook.entries.items[runtime.notebook.entries.items.len - 1].id();
            try std.testing.expectEqual(last_before, last_after);
            commits += 1;
            if (try shellPrepareReusingFinished(alloc, &runtime)) reused_finished += 1;
            _ = try expectSameAsFull(alloc, &runtime);
            try shellPrepareOmitting(alloc, &runtime);
        }
    }

    // A late reorder in the visible turn after clear must not rebuild the
    // hidden history or finished turns.
    const late_pin = try transcript_store.appendPinnedToolStatusAtomic(&runtime, alloc, "● Late running\n");
    _ = try runtime.appendRawTranscriptEntryClassified(alloc, "late marker\n", .unknown_raw);
    try prepare(alloc, &runtime);
    const builds = Builds.start();
    _ = try transcript_store.replacePinnedToolStatusAtEndAtomic(&runtime, alloc, late_pin, "● Late replaced\n");
    commits += 1;
    if (try shellPrepareReusingFinished(alloc, &runtime)) reused_finished += 1;
    const total = runtime.notebook.entries.items.len;
    const allowance = 2 * (total -| visible_start) + 8;
    try shellExpectAtMost(builds.entriesRead(), allowance, "random late commit entriesRead");
    try shellExpectAtLeast(total, allowance + 1, "random transcript long enough");
    try shellExpectAtLeast(commits, 1, "random commits");
    std.debug.print("random store commits: {d} of {d} reuse finished turns\n", .{ reused_finished, commits });
    try shellExpectAtLeast(reused_finished * 2, commits, "random reused finished turns x2 vs commits");
    _ = try expectSameAsFull(alloc, &runtime);
    try shellPrepareOmitting(alloc, &runtime);
}

test "random store commits match full projections with hidden, steering, ungrouped and recap entries" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(20261223);
    for (0..4) |_| try shellDriveRandom(alloc, prng.random());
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
    try memo.replaceFrom(alloc, key, 0, 0, &entries, &projection, &overrides, null);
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
