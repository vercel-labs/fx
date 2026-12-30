//! Drives the activity row's clocks from Enter (`PromptClock`, `turnStartMs`,
//! and `sync` in `src/core/output/turn_clock.zig`) for `turn_row.ts` in this
//! folder. It reads one JSON operation per line from the file named by its
//! first argument and writes one JSON result per operation to the file named
//! by its second.
//!
//! The lab plays the app's part and knows nothing about the model: Enter
//! starts the waiting prompt's clock, each tick syncs it with whether the
//! person signs in, the begin of the prompt's turn takes its start from
//! `turnStartMs`, an approval holds the turn clock, and a switch with no
//! prompt shows its own clock. It reports the marks and the row's seconds
//! after every operation.
const std = @import("std");
const turn_clock = @import("turn_clock");

const Op = struct {
    op: []const u8,
    now: i64 = 0,
};

const Result = struct {
    prompt_started_ms: i64,
    prompt_waiting_since_ms: i64,
    stream_started_ms: i64,
    stream_waiting_since_ms: i64,
    /// The seconds the row shows, or null with no row.
    row_seconds: ?i64,
    @"error": ?[]const u8 = null,
};

const Lab = struct {
    now: i64 = 0,
    turn_id: u64 = 0,
    prompt: ?turn_clock.PromptClock = null,
    signing_in: bool = false,
    hook_check: bool = false,
    refresh_retry: bool = false,
    turn: bool = false,
    approval: bool = false,
    stream: turn_clock.Marks = .{},
    switch_started_ms: ?i64 = null,
};

fn run(lab: *Lab, op: Op, result: *Result) void {
    const is = struct {
        fn is(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.is;
    if (op.now != 0) lab.now = op.now;
    if (is(op.op, "walk")) {
        lab.* = .{ .now = lab.now };
    } else if (is(op.op, "enter")) {
        lab.turn_id += 1;
        lab.prompt = .start(lab.turn_id, lab.now);
    } else if (is(op.op, "sign_in")) {
        lab.signing_in = true;
        lab.refresh_retry = false;
    } else if (is(op.op, "signed_in")) {
        lab.signing_in = false;
    } else if (is(op.op, "hook_start")) {
        lab.hook_check = true;
    } else if (is(op.op, "hook_done")) {
        lab.hook_check = false;
    } else if (is(op.op, "retry_start")) {
        lab.refresh_retry = true;
    } else if (is(op.op, "retry_done")) {
        lab.refresh_retry = false;
    } else if (is(op.op, "begin")) {
        // begin_presented_prompt: the turn takes its start, and the waiting prompt leaves.
        lab.turn = true;
        lab.stream = .{ .started_ms = turn_clock.turnStartMs(lab.prompt, lab.turn_id, lab.now) };
        lab.prompt = null;
    } else if (is(op.op, "approval_open")) {
        lab.approval = true;
    } else if (is(op.op, "approval_close")) {
        lab.approval = false;
    } else if (is(op.op, "end")) {
        lab.turn = false;
        lab.approval = false;
        lab.signing_in = false;
        lab.hook_check = false;
        lab.refresh_retry = false;
        lab.stream = .{};
        lab.prompt = null;
    } else if (is(op.op, "switch_start")) {
        lab.switch_started_ms = lab.now;
    } else if (is(op.op, "switch_end")) {
        lab.switch_started_ms = null;
    } else if (!is(op.op, "read")) {
        result.@"error" = "unknown op";
        return;
    }
    // Every tick syncs both clocks, as collectWaitingPrompt and syncState do.
    if (lab.prompt) |clock| lab.prompt = clock.synced(lab.signing_in, lab.now);
    lab.stream = turn_clock.sync(lab.stream, lab.turn, lab.approval, lab.now);
}

fn report(lab: *const Lab, result: *Result) void {
    const prompt_marks: turn_clock.Marks = if (lab.prompt) |clock| clock.marks else .{};
    result.prompt_started_ms = prompt_marks.started_ms;
    result.prompt_waiting_since_ms = prompt_marks.waiting_since_ms;
    result.stream_started_ms = lab.stream.started_ms;
    result.stream_waiting_since_ms = lab.stream.waiting_since_ms;
    // A sign-in, a hook check, and an approval show in the row's place.
    result.row_seconds = if (lab.turn)
        (if (lab.approval) null else turn_clock.seconds(lab.stream, lab.now))
    else if (lab.prompt) |clock|
        (if (lab.signing_in or lab.hook_check or lab.refresh_retry) null else turn_clock.seconds(clock.marks, lab.now))
    else if (lab.switch_started_ms) |started|
        turn_clock.seconds(.{ .started_ms = started }, lab.now)
    else
        null;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    // turn_row.ts always passes the operations file and the results file.
    if (args.len != 3) return error.ExpectedOpsAndResultsPaths;
    const input = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 31));
    var file = try std.Io.Dir.cwd().createFile(io, args[2], .{});
    defer file.close(io);
    var buffer: [1 << 16]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const out = &file_writer.interface;

    var lab: Lab = .{};
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const op = try std.json.parseFromSliceLeaky(Op, scratch.allocator(), line, .{ .ignore_unknown_fields = true });
        var result: Result = .{ .prompt_started_ms = 0, .prompt_waiting_since_ms = 0, .stream_started_ms = 0, .stream_waiting_since_ms = 0, .row_seconds = null };
        run(&lab, op, &result);
        report(&lab, &result);
        try std.json.Stringify.value(result, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}
