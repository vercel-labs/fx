//! Writes the `hook_step` trace line for each step of `sequences.md`.
//! Every line has `event`, then the agent's session ID, then the step's
//! fields in the order of the table in `sequences.md`.

const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const input_loop_guard = @import("../../core/shared/input_loop_guard.zig");
const hooks_lib = @import("libfx_hooks");

pub const LoadState = enum { ok, missing, invalid, untrusted };
pub const TrustState = enum { trusted, new, changed };
pub const AnswerValue = enum { none, allow, deny, @"continue", context, broken, changed };
pub const ResultValue = enum { none, allow, deny, @"continue", context, cancelled };
pub const Action = enum { block, allow, ask, send, add, @"continue", end, none };
pub const PermissionResult = enum { allowed, denied };
pub const PermissionBy = enum { hook, rule, mode, reviewer, person };

/// fx read one hook file.
pub fn load(agent: []const u8, source: hooks_lib.Source, state: LoadState) void {
    const loop = if (input_loop_guard.onInputLoop()) "yes" else "no";
    debug_trace.logf("hook_step", "event=load agent={s} file={t} state={t} loop={s}", .{ agent, source, state, loop });
}

/// One hook event fired. `call` is set for PreToolUse and PostToolUse only.
pub fn fire(agent: []const u8, run: u32, on: hooks_lib.Tag, call: ?[]const u8) void {
    const event = on.fileName();
    if (call) |call_id| {
        debug_trace.logf("hook_step", "event=fire agent={s} run={d} on={s} call={s}", .{ agent, run, event, call_id });
    } else {
        debug_trace.logf("hook_step", "event=fire agent={s} run={d} on={s}", .{ agent, run, event });
    }
}

/// The hooks that fit the event, in file order, joined with commas; `-` when
/// none fit.
pub fn match(agent: []const u8, run: u32, hooks: []const u8) void {
    debug_trace.logf("hook_step", "event=match agent={s} run={d} hooks={s}", .{ agent, run, hooks });
}

/// The trust check directly before a hook starts.
pub fn trust(agent: []const u8, run: u32, hook: []const u8, state: TrustState) void {
    const loop = if (input_loop_guard.onInputLoop()) "yes" else "no";
    debug_trace.logf("hook_step", "event=trust agent={s} run={d} hook={s} state={t} loop={s}", .{ agent, run, hook, state, loop });
}

/// fx starts one hook process. `input` is the first 8 lowercase hex digits of
/// the SHA-256 of the bytes written to its stdin.
pub fn start(agent: []const u8, run: u32, hook: []const u8, input: []const u8) void {
    debug_trace.logf("hook_step", "event=start agent={s} run={d} hook={s} input={s}", .{ agent, run, hook, input });
}

/// One hook process ended.
pub fn exit(agent: []const u8, run: u32, hook: []const u8, how: hooks_lib.Exit) void {
    switch (how) {
        .code => |code| debug_trace.logf("hook_step", "event=exit agent={s} run={d} hook={s} how=exit:{d}", .{ agent, run, hook, code }),
        .signal => |signal| debug_trace.logf("hook_step", "event=exit agent={s} run={d} hook={s} how=signal:{d}", .{ agent, run, hook, signal }),
        .timeout => debug_trace.logf("hook_step", "event=exit agent={s} run={d} hook={s} how=timeout", .{ agent, run, hook }),
        .stopped => debug_trace.logf("hook_step", "event=exit agent={s} run={d} hook={s} how=stopped", .{ agent, run, hook }),
        .not_started => debug_trace.logf("hook_step", "event=exit agent={s} run={d} hook={s} how=not_started", .{ agent, run, hook }),
    }
}

/// What one hook contributed to the run.
pub fn answer(agent: []const u8, run: u32, hook: []const u8, value: AnswerValue) void {
    debug_trace.logf("hook_step", "event=answer agent={s} run={d} hook={s} value={t}", .{ agent, run, hook, value });
}

/// What all hooks of the run said together.
pub fn result(agent: []const u8, run: u32, value: ResultValue) void {
    debug_trace.logf("hook_step", "event=result agent={s} run={d} value={t}", .{ agent, run, value });
}

/// What fx does next for the run.
pub fn act(agent: []const u8, run: u32, action: Action) void {
    debug_trace.logf("hook_step", "event=act agent={s} run={d} do={t}", .{ agent, run, action });
}

/// The permission check for a tool call.
pub fn permission(agent: []const u8, call: []const u8, outcome: PermissionResult, by: PermissionBy) void {
    debug_trace.logf("hook_step", "event=permission agent={s} call={s} result={t} by={t}", .{ agent, call, outcome, by });
}

/// A tool call started.
pub fn tool_start(agent: []const u8, call: []const u8) void {
    debug_trace.logf("hook_step", "event=tool_start agent={s} call={s}", .{ agent, call });
}

/// A tool call ended.
pub fn tool_end(agent: []const u8, call: []const u8) void {
    debug_trace.logf("hook_step", "event=tool_end agent={s} call={s}", .{ agent, call });
}

/// A request went to the model, numbered from 1 in each turn.
pub fn model_request(agent: []const u8, n: u32) void {
    debug_trace.logf("hook_step", "event=model_request agent={s} n={d}", .{ agent, n });
}

/// fx showed a question to the person.
pub fn question(agent: []const u8, kind: hooks_lib.NotificationKind) void {
    debug_trace.logf("hook_step", "event=question agent={s} kind={t}", .{ agent, kind });
}

/// The turn is over.
pub fn turn_end(agent: []const u8) void {
    debug_trace.logf("hook_step", "event=turn_end agent={s}", .{agent});
}

pub const Capture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    pub fn start(alloc: std.mem.Allocator) !Capture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "hook_step");
        return .{ .tmp = tmp, .path = path };
    }

    pub fn finish(self: *Capture, alloc: std.mem.Allocator) ![]const []const u8 {
        const text = try self.tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 20));
        defer alloc.free(text);
        var lines: std.ArrayList([]const u8) = .empty;
        errdefer lines.deinit(alloc);
        const marker = "[hook_step] ";
        var split = std.mem.splitScalar(u8, text, '\n');
        while (split.next()) |line| {
            if (line.len == 0) continue;
            const at = std.mem.find(u8, line, marker) orelse return error.TestUnexpectedResult;
            try lines.append(alloc, try alloc.dupe(u8, line[at + marker.len ..]));
        }
        return lines.toOwnedSlice(alloc);
    }

    pub fn stop(self: *Capture, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

test "each trace step has the fields of the table in order" {
    const alloc = std.testing.allocator;
    var capture = try Capture.start(alloc);
    defer capture.stop(alloc);

    load("main", .own, .ok);
    load("main", .project, .missing);
    model_request("main", 1);
    fire("main", 1, .pre_tool_use, "call_1");
    match("main", 1, "no-rm");
    trust("main", 1, "no-rm", .trusted);
    start("main", 1, "no-rm", "5f2c9a10");
    exit("main", 1, "no-rm", .{ .code = 0 });
    answer("main", 1, "no-rm", .none);
    result("main", 1, .none);
    act("main", 1, .ask);
    permission("main", "call_1", .allowed, .mode);
    tool_start("main", "call_1");
    tool_end("main", "call_1");
    fire("main", 2, .post_tool_use, "call_1");
    match("main", 2, "-");
    act("main", 2, .none);
    fire("main", 3, .notification, null);
    match("main", 3, "ding");
    trust("main", 3, "ding", .trusted);
    start("main", 3, "ding", "44444444");
    question("main", .question);
    exit("main", 3, "ding", .{ .code = 0 });
    answer("main", 3, "ding", .none);
    model_request("main", 2);
    turn_end("main");

    const lines = try capture.finish(alloc);
    defer {
        for (lines) |line| alloc.free(line);
        alloc.free(lines);
    }
    const expected = [_][]const u8{
        "event=load agent=main file=own state=ok loop=no",
        "event=load agent=main file=project state=missing loop=no",
        "event=model_request agent=main n=1",
        "event=fire agent=main run=1 on=PreToolUse call=call_1",
        "event=match agent=main run=1 hooks=no-rm",
        "event=trust agent=main run=1 hook=no-rm state=trusted loop=no",
        "event=start agent=main run=1 hook=no-rm input=5f2c9a10",
        "event=exit agent=main run=1 hook=no-rm how=exit:0",
        "event=answer agent=main run=1 hook=no-rm value=none",
        "event=result agent=main run=1 value=none",
        "event=act agent=main run=1 do=ask",
        "event=permission agent=main call=call_1 result=allowed by=mode",
        "event=tool_start agent=main call=call_1",
        "event=tool_end agent=main call=call_1",
        "event=fire agent=main run=2 on=PostToolUse call=call_1",
        "event=match agent=main run=2 hooks=-",
        "event=act agent=main run=2 do=none",
        "event=fire agent=main run=3 on=Notification",
        "event=match agent=main run=3 hooks=ding",
        "event=trust agent=main run=3 hook=ding state=trusted loop=no",
        "event=start agent=main run=3 hook=ding input=44444444",
        "event=question agent=main kind=question",
        "event=exit agent=main run=3 hook=ding how=exit:0",
        "event=answer agent=main run=3 hook=ding value=none",
        "event=model_request agent=main n=2",
        "event=turn_end agent=main",
    };
    try std.testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "exit hows, decisions, and the input loop marker match the trace values" {
    const alloc = std.testing.allocator;
    var capture = try Capture.start(alloc);
    defer capture.stop(alloc);

    input_loop_guard.enter();
    load("main", .own, .invalid);
    trust("main", 1, "guard", .changed);
    input_loop_guard.leave();
    exit("main", 1, "guard", .{ .signal = 9 });
    exit("main", 1, "guard", .{ .timeout = 1 });
    exit("main", 1, "guard", .stopped);
    exit("main", 1, "guard", .{ .not_started = .{ .missing_program = "/no/such" } });
    answer("main", 1, "guard", .@"continue");
    result("main", 1, .@"continue");
    act("main", 1, .@"continue");
    permission("main", "call_1", .denied, .rule);
    question("main", .permission_prompt);
    fire("main", 2, .stop, null);

    const lines = try capture.finish(alloc);
    defer {
        for (lines) |line| alloc.free(line);
        alloc.free(lines);
    }
    const expected = [_][]const u8{
        "event=load agent=main file=own state=invalid loop=yes",
        "event=trust agent=main run=1 hook=guard state=changed loop=yes",
        "event=exit agent=main run=1 hook=guard how=signal:9",
        "event=exit agent=main run=1 hook=guard how=timeout",
        "event=exit agent=main run=1 hook=guard how=stopped",
        "event=exit agent=main run=1 hook=guard how=not_started",
        "event=answer agent=main run=1 hook=guard value=continue",
        "event=result agent=main run=1 value=continue",
        "event=act agent=main run=1 do=continue",
        "event=permission agent=main call=call_1 result=denied by=rule",
        "event=question agent=main kind=permission_prompt",
        "event=fire agent=main run=2 on=Stop",
    };
    try std.testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, got| try std.testing.expectEqualStrings(want, got);
}
