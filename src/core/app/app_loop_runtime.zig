//! `/loop` on the app thread: the command's notices, and the glue between an
//! agent's `loops.Loops` and the worker that runs each loop's prompt. Every
//! function runs on the main loop, the only thread that touches `Loops`.

const std = @import("std");
const loops = @import("../loops/loops.zig");
const agents = @import("../agents/agents.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const mod_registry = @import("../mods/registry.zig");
const text_utils = @import("../shared/text_utils.zig");
const session_adapter = @import("../session/session_adapter.zig");
const types = @import("../shared/types.zig");

/// Longest prompt excerpt a notice shows, after terminal-safe encoding.
const max_prompt_display_bytes: usize = 200;

comptime {
    // The scheduler and the session store have independent boundaries.
    if (loops.max_snapshot_bytes != session_adapter.max_loop_snapshot_bytes) @compileError("loop snapshot caps must match");
}

/// The wait between runs that tests set with `FX_TEST_LOOP_INTERVAL_MS`, so
/// an E2E test sees runs without waiting the 1m minimum. Bounded so a typo
/// cannot hot-loop; null outside that range or when unset.
fn testWaitMs() ?u64 {
    const text = io_mod.getenv("FX_TEST_LOOP_INTERVAL_MS") orelse return null;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return null;
    if (parsed < 100 or parsed > loops.min_interval_ms) return null;
    return parsed;
}

/// Longest prompt excerpt a `/loop` menu description shows.
const max_menu_prompt_bytes: usize = 80;

/// What `/loop <Tab>` offers, built when the composer starts `/loop` and
/// released when it leaves the command, as `/launch` does. Loops that change
/// while the composer stays on `/loop` show the next time it opens.
pub const LoopCompletion = struct {
    entries: []const mod_registry.ArgumentCompletion = &.{},
    arena: ?std.heap.ArenaAllocator = null,
    attempted: bool = false,

    pub fn deinit(self: *LoopCompletion) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// Returns whether the footer needs repainting after building or
    /// releasing the snapshot.
    pub fn refresh(self: *LoopCompletion, alloc: std.mem.Allocator, input: []const u8, set: *const loops.Loops, workspace: []const u8) bool {
        const command = std.mem.trimStart(u8, input, " \t");
        const active = std.mem.startsWith(u8, command, "/loop") and
            (command.len == "/loop".len or command["/loop".len] == ' ' or command["/loop".len] == '\t');
        if (!active) {
            const had_entries = self.entries.len > 0;
            self.deinit();
            return had_entries;
        }
        if (self.attempted) return false;
        self.attempted = true;
        var next: std.heap.ArenaAllocator = .init(alloc);
        const entries = buildCompletion(next.allocator(), set, workspace) catch |err| {
            next.deinit();
            debug_trace.logf("loop", "completion failed err={s}", .{@errorName(err)});
            return false;
        };
        self.arena = next;
        self.entries = entries;
        return true;
    }
};

/// The interval starters first, since arming is what a new user came for,
/// then `pause`, `resume`, and `remove` with the loops each one applies to.
/// Each verb shows only when a loop can take it: `pause` with a loop that
/// is not paused, `resume` with one that is, and `remove` with any loop, so
/// the menu never offers a command that can only fail. Allocates from
/// `arena`.
fn buildCompletion(arena: std.mem.Allocator, set: *const loops.Loops, workspace: []const u8) ![]const mod_registry.ArgumentCompletion {
    var out: std.ArrayList(mod_registry.ArgumentCompletion) = .empty;
    try out.appendSlice(arena, &.{
        .{ .full = "/loop 10m", .description = "run a prompt now, then every 10 minutes", .has_args = true },
        .{ .full = "/loop 1h", .description = "run a prompt now, then every hour", .has_args = true },
        .{ .full = "/loop 1d", .description = "run a prompt now, then every day", .has_args = true },
    });
    if (set.count() == 0) return out.items;
    var any_paused = false;
    var any_active = false;
    for (set.items.items) |loop| {
        if (loop.state == .paused or workspaceHeld(loop, workspace)) any_paused = true;
        if (loop.state != .paused) any_active = true;
    }
    if (any_active) try out.append(arena, .{ .full = "/loop pause", .description = "pause a loop, or all of them", .has_args = true });
    if (any_paused) try out.append(arena, .{ .full = "/loop resume", .description = "restart a paused loop, or all of them", .has_args = true });
    try out.append(arena, .{ .full = "/loop remove", .description = "delete a loop, or all of them", .has_args = true });
    if (any_active) {
        for (set.items.items) |loop| if (loop.state != .paused) try out.append(arena, .{
            .full = try arena.print("/loop pause {d}", .{loop.id}),
            .description = try menuDescription(arena, loop),
        });
        try out.append(arena, .{ .full = "/loop pause all", .description = "pause every loop" });
    }
    if (any_paused) {
        for (set.items.items) |loop| if (loop.state == .paused or workspaceHeld(loop, workspace)) try out.append(arena, .{
            .full = try arena.print("/loop resume {d}", .{loop.id}),
            .description = try menuDescription(arena, .{ .id = loop.id, .interval_ms = loop.interval_ms, .prompt = loop.prompt, .state = .waiting, .next_due_ms = 0 }),
        });
        try out.append(arena, .{ .full = "/loop resume all", .description = "restart every paused loop" });
    }
    for (set.items.items) |loop| try out.append(arena, .{
        .full = try arena.print("/loop remove {d}", .{loop.id}),
        .description = try menuDescription(arena, loop),
    });
    try out.append(arena, .{ .full = "/loop remove all", .description = "delete every loop" });
    return out.items;
}

/// "every 1h · say hi", with "paused · " before the prompt for a paused loop.
fn menuDescription(arena: std.mem.Allocator, loop: loops.Loop) ![]const u8 {
    var interval_buf: [32]u8 = undefined;
    const shown = try text_utils.encodeTerminalSafe(arena, loop.prompt, max_menu_prompt_bytes);
    return arena.print("every {s} · {s}{s}", .{
        formatInterval(&interval_buf, loop.interval_ms),
        if (loop.state == .paused) "paused · " else "",
        shown.bytes,
    });
}

fn workspaceHeld(loop: loops.Loop, workspace: []const u8) bool {
    return if (loop.workspace) |saved| !std.mem.eql(u8, saved, workspace) else false;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Runs `/loop <payload>` for `agent`, the agent on screen.
        pub fn handleCommand(app: *App, agent: anytype, payload: []const u8) !void {
            const command = loops.parseCommand(payload) catch |err| return writeParseError(app, err, payload);
            const persistence = &agent.session_persistence;
            const io = &persistence.loop_io;
            if (io.task) |task| {
                if (task.loading) {
                    if (command == .list) io.show_list = true;
                    return writeNotice(app, .neutral, "Loading saved loops.", .{});
                }
                if (command != .list) return writeNotice(app, .neutral, "Saving loops. Try again when it finishes.", .{});
            }
            if (command == .list) return writeList(app, agent);
            if (io.blocked) return writeNotice(app, .warning, "Loop changes are on hold. Reopen this session to check its saved loops.", .{});
            if (persistence.v2 == null) return applyCommand(app, agent, command);

            var previous = agent.loops;
            agent.loops = try previous.clone(app.alloc);
            io.staging = true;
            defer io.staging = false;
            applyCommand(app, agent, command) catch |err| {
                agent.loops.deinit(app.alloc);
                agent.loops = previous;
                io.discardCandidate(app.alloc);
                return err;
            };
            std.mem.swap(loops.Loops, &agent.loops, &previous);
            if (io.notice == null) return previous.deinit(app.alloc);
            io.candidate = previous;
            saveCandidate(agent, 0) catch |err| switch (err) {
                error.InvalidSnapshot, error.SnapshotTooLarge => {
                    io.discardCandidate(app.alloc);
                    return writeNotice(app, .warning, "Could not save that loop change. Check the prompt and reduce its size.", .{});
                },
                else => return saveFailed(app, agent, err),
            };
        }

        fn applyCommand(app: *App, agent: anytype, command: loops.Command) !void {
            switch (command) {
                .list => unreachable,
                .arm => |arm| try armLoop(app, agent, arm.interval_ms, arm.prompt),
                .pause => |target| try pauseLoops(app, agent, target),
                .resume_loop => |target| try resumeLoops(app, agent, target),
                .remove => |target| try removeLoops(app, agent, target),
            }
        }

        pub fn load(app: *App, agent: anytype, session: *session_adapter.Session) void {
            agent.session_persistence.loop_io.start(session, null, 0) catch |err| loadFailed(app, agent, err) catch |notice_err|
                debug_trace.logf("loop", "event=notice_failed err={s}", .{@errorName(notice_err)});
        }

        fn loadFailed(app: *App, agent: anytype, err: anyerror) !void {
            agent.session_persistence.loop_io.blocked = true;
            debug_trace.logf("loop", "event=load_failed err={s}", .{@errorName(err)});
            if (agents.screenAgentOf(app) == agent) try writeNotice(app, .warning, "Could not load saved loops. No loops from this session will run.", .{});
        }

        fn saveFailed(app: *App, agent: anytype, err: anyerror) !void {
            const io = &agent.session_persistence.loop_io;
            io.discardCandidate(app.alloc);
            io.blocked = true;
            debug_trace.logf("loop", "event=save_failed err={s}", .{@errorName(err)});
            if (agents.screenAgentOf(app) == agent) try writeNotice(app, .warning, "Could not save loops. Automatic runs are on hold until fx can confirm the saved state.", .{});
        }

        fn saveCandidate(agent: anytype, reservation: u64) !void {
            const persistence = &agent.session_persistence;
            const io = &persistence.loop_io;
            const alloc = std.heap.c_allocator;
            const bytes = try io.candidate.?.encodeSnapshot(alloc, io_mod.milliTimestamp(), app_permission_runtime.monotonicMillis());
            errdefer alloc.free(bytes);
            try io.start(persistence.v2.?, bytes, reservation);
        }

        fn completeIo(app: *App, agent: *agents.Agent) !void {
            const io = &agent.session_persistence.loop_io;
            const task = io.completed() orelse return;
            defer task.deinit();
            if (task.loading) {
                const show_list = io.show_list;
                io.show_list = false;
                if (task.failure) |err| return loadFailed(app, agent, err);
                if (task.bytes) |bytes| {
                    const loaded = loops.Loops.decodeSnapshot(app.alloc, bytes, io_mod.milliTimestamp(), app_permission_runtime.monotonicMillis(), testWaitMs()) catch |err|
                        return loadFailed(app, agent, err);
                    agent.loops.deinit(app.alloc);
                    agent.loops = loaded;
                    requestFooter(app);
                    if (agents.screenAgentOf(app) == agent) for (loaded.items.items) |loop| {
                        if (loop.recovered_slot_utc_ms != null) try writeNotice(app, .neutral, "Loop {d} may have started before fx exited. Its schedule continues at the next interval after recovery.", .{loop.id});
                    };
                }
                if (show_list and agents.screenAgentOf(app) == agent) try writeList(app, agent);
                return;
            }
            if (task.failure) |err| return saveFailed(app, agent, err);
            agent.loops.deinit(app.alloc);
            agent.loops = io.candidate.?;
            io.candidate = null;
            io.dispatch = if (task.reservation != 0) task.reservation else io.dispatch;
            defer io.discardCandidate(app.alloc);
            requestFooter(app);
            if (io.notice) |body| if (agents.screenAgentOf(app) == agent) {
                try app.writeDomainNotice(.{ .topic = "loop", .tone = .neutral, .body = body }, true);
            };
        }

        pub fn tick(app: *App) void {
            if (comptime !agents.hasAgentField(App, "loops")) return;
            if (app_agents_runtime.Runtime(App).firstOpen(app)) tickOne(app, &app.main_agent);
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) tickOne(app, &child.agent);
            }
        }

        fn tickOne(app: *App, agent: *agents.Agent) void {
            tickAgent(app, agent) catch |err| {
                if (agent.session_persistence.loop_io.task == null) {
                    saveFailed(app, agent, err) catch |notice_err| debug_trace.logf("loop", "event=notice_failed err={s}", .{@errorName(notice_err)});
                } else debug_trace.logf("loop", "event=notice_failed err={s}", .{@errorName(err)});
            };
        }

        fn tickAgent(app: *App, agent: *agents.Agent) !void {
            try completeIo(app, agent);
            const persistence = &agent.session_persistence;
            const io = &persistence.loop_io;
            if (io.task != null or io.blocked) return;
            if (io.finished) |finished| {
                io.finished = null;
                try noteTurnFinished(app, agent, finished);
                if (io.task != null) return;
            }
            if (agent.loops.count() == 0 or !agentIdle(agent)) return;
            const now_ms = app_permission_runtime.monotonicMillis();
            agent.loops.rebaseRecovered(io_mod.milliTimestamp(), now_ms);
            if (io.dispatch != 0) {
                const turn_id = io.dispatch;
                io.dispatch = 0;
                for (agent.loops.items.items) |*loop| {
                    if (loop.state == .running and loop.running_turn_id == turn_id) return dispatch(app, agent, loop, turn_id, now_ms, true);
                }
            }
            const loop = agent.loops.nextDueInWorkspace(now_ms, app.workspace_root) orelse return;
            const turn_id = debug_trace.nextTurnId();
            if (persistence.v2 == null) return dispatch(app, agent, loop, turn_id, now_ms, false);
            io.candidate = try agent.loops.clone(app.alloc);
            const candidate = &io.candidate.?;
            candidate.markStarted(candidate.nextDueInWorkspace(now_ms, app.workspace_root).?, turn_id);
            try saveCandidate(agent, turn_id);
        }

        fn dispatch(app: *App, agent: *agents.Agent, loop: *loops.Loop, turn_id: u64, now_ms: i64, reserved: bool) !void {
            const on_screen = agents.screenAgentOf(app) == agent;
            if (on_screen) writeRunMarker(app, loop.*) catch |err|
                debug_trace.logf("loop", "event=marker_failed id={d} err={s}", .{ loop.id, @errorName(err) });
            app.queueLoopRun(agent, loop.prompt, turn_id, reserved) catch |err| {
                var result: loops.Finished = undefined;
                if (reserved) {
                    const io = &agent.session_persistence.loop_io;
                    io.candidate = try agent.loops.clone(app.alloc);
                    for (io.candidate.?.items.items) |*item| {
                        if (item.running_turn_id == turn_id) {
                            item.runs -|= 1;
                            break;
                        }
                    }
                    result = io.candidate.?.noteTurnFinished(turn_id, .failed, now_ms).?;
                    try saveCandidate(agent, 0);
                } else result = agent.loops.noteAdmissionFailed(loop, now_ms);
                debug_trace.logf("loop", "event=admission_failed id={d} err={s} failures={d}", .{ loop.id, @errorName(err), result.failures });
                if (on_screen) {
                    try writeCouldNotStart(app, loop.*, err);
                    if (result.paused) try writeFailure(app, result);
                }
                return;
            };
            if (!reserved) agent.loops.markStarted(loop, turn_id);
            debug_trace.logf("loop", "event=run_started id={d} turn={d}", .{ loop.id, turn_id });
        }

        /// A finish can arrive while a command's replacement is in flight.
        /// Apply it to the result of that replacement, not its old snapshot.
        pub fn noteTurnFinished(app: *App, agent: anytype, finished: types.TurnFinished) !void {
            const io = &agent.session_persistence.loop_io;
            if (io.blocked) return;
            for (agent.loops.items.items) |loop| {
                if (loop.state == .running and loop.running_turn_id == finished.turn_id) break;
            } else return;
            if (io.task != null) {
                io.finished = finished;
                return;
            }
            const outcome: loops.Outcome = switch (finished.outcome) {
                .completed => .completed,
                .interrupted => .interrupted,
                .failed => .failed,
                .paused => .paused,
            };
            var target = &agent.loops;
            if (agent.session_persistence.v2 != null) {
                io.candidate = agent.loops.clone(app.alloc) catch |err| return saveFailed(app, agent, err);
                target = &io.candidate.?;
            }
            const result = target.noteTurnFinished(finished.turn_id, outcome, app_permission_runtime.monotonicMillis()).?;
            if (target != &agent.loops) saveCandidate(agent, 0) catch |err| return saveFailed(app, agent, err);
            debug_trace.logf("loop", "event=run_finished id={d} outcome={s} failures={d}", .{ result.id, @tagName(outcome), result.failures });
            if (result.failed and agents.screenAgentOf(app) == agent) try writeFailure(app, result);
        }

        /// The failure notice, or the pause notice once the loop paused.
        fn writeFailure(app: *App, result: loops.Finished) !void {
            if (result.paused) {
                debug_trace.logf("loop", "event=paused id={d}", .{result.id});
                return writeNotice(app, .warning, "Loop {d} paused after {d} failed runs. Fix the cause, then run /loop resume {d}.", .{ result.id, loops.pause_after_failures, result.id });
            }
            try writeNotice(app, .warning, "Loop {d} failed ({d} of {d} before it pauses).", .{ result.id, result.failures, loops.pause_after_failures });
        }

        /// The `/compact` busy check (`input_submit_runtime.zig`) negated: no
        /// prompt waiting to be sent, no turn running or queued, and no
        /// compaction, so a message the user just sent always goes first.
        fn agentIdle(agent: *agents.Agent) bool {
            return agent.session_persistence.pending_live_session_policy == null and
                agent.session_persistence.session_picker_open.openingId() == null and
                agent.session_persistence.pending_request_resume == null and
                !agent.session_persistence.pending_input_restore.isActive() and
                agent.submission.pending == null and !agent.worker.isProcessing() and
                agent.worker.queuedPromptCount() == 0 and agent.worker.contextCompactionStatus() == .idle;
        }

        fn writeRunMarker(app: *App, loop: loops.Loop) !void {
            var shown = try text_utils.encodeTerminalSafe(app.alloc, loop.prompt, max_prompt_display_bytes);
            defer shown.deinit(app.alloc);
            var interval_buf: [32]u8 = undefined;
            try writeNotice(app, .neutral, "loop {d} · every {s} · {s}", .{ loop.id, formatInterval(&interval_buf, loop.interval_ms), shown.bytes });
        }

        fn writeCouldNotStart(app: *App, loop: loops.Loop, err: anyerror) !void {
            var interval_buf: [32]u8 = undefined;
            try writeNotice(app, .warning, "Loop {d} could not start: {s}. Next try in {s} (failure {d} of {d}).", .{
                loop.id,
                @errorName(err),
                formatInterval(&interval_buf, loop.interval_ms),
                loop.consecutive_failures,
                loops.pause_after_failures,
            });
        }

        fn armLoop(app: *App, agent: anytype, interval_ms: u64, prompt: []const u8) !void {
            agent.loops.wait_override_ms = testWaitMs();
            const id = agent.loops.arm(app.alloc, interval_ms, prompt, app_permission_runtime.monotonicMillis()) catch |err| switch (err) {
                error.TooManyLoops => return writeNotice(app, .warning, "A conversation holds at most {d} loops. Remove one with /loop remove <id>.", .{loops.max_loops}),
                error.OutOfMemory => return err,
            };
            const durable = agent.session_persistence.v2 != null;
            if (durable) agent.loops.items.items[agent.loops.items.items.len - 1].workspace = try app.alloc.dupe(u8, app.workspace_root);
            requestFooter(app);
            var shown = try text_utils.encodeTerminalSafe(app.alloc, prompt, max_prompt_display_bytes);
            defer shown.deinit(app.alloc);
            var interval_buf: [32]u8 = undefined;
            try changeNotice(app, agent, "Loop {d} runs now, then every {s} until you remove it{s}: {s}", .{
                id, formatInterval(&interval_buf, interval_ms), if (durable) "" else " or fx exits", shown.bytes,
            });
        }

        fn writeList(app: *App, agent: anytype) !void {
            if (agent.loops.count() == 0) return writeNotice(app, .neutral, "No active loops. Start one with /loop <interval> <prompt>.", .{});
            const now_ms = app_permission_runtime.monotonicMillis();
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(app.alloc);
            for (agent.loops.items.items, 0..) |loop, index| {
                if (index > 0) try body.append(app.alloc, '\n');
                var interval_buf: [32]u8 = undefined;
                var when_buf: [96]u8 = undefined;
                const when = if (workspaceHeld(loop, app.workspace_root))
                    try std.mem.print(&when_buf, "on hold in this workspace · /loop resume {d}", .{loop.id})
                else switch (loop.state) {
                    .paused => try std.mem.print(&when_buf, "{s} · /loop resume {d}", .{ pauseText(loop.pause_reason), loop.id }),
                    .running => "running now",
                    .waiting => try std.mem.print(&when_buf, "next in {s}", .{formatRemaining(&interval_buf, loop.next_due_ms -| now_ms)}),
                };
                var every_buf: [32]u8 = undefined;
                var shown = try text_utils.encodeTerminalSafe(app.alloc, loop.prompt, max_prompt_display_bytes);
                defer shown.deinit(app.alloc);
                const row = try app.alloc.print("{d}  every {s}  {s}  runs {d}  failures {d}/{d}  {s}", .{
                    loop.id,
                    formatInterval(&every_buf, loop.interval_ms),
                    when,
                    loop.runs,
                    loop.consecutive_failures,
                    loops.pause_after_failures,
                    shown.bytes,
                });
                defer app.alloc.free(row);
                try body.appendSlice(app.alloc, row);
            }
            try app.writeDomainNotice(.{ .topic = "loop", .tone = .neutral, .body = body.items }, true);
        }

        fn removeLoops(app: *App, agent: anytype, target: loops.Target) !void {
            switch (target) {
                .id => |id| {
                    _ = agent.loops.remove(app.alloc, target) catch return writeUnknownLoop(app, id);
                    debug_trace.logf("loop", "event=removed id={d}", .{id});
                    requestFooter(app);
                    try changeNotice(app, agent, "Removed loop {d}.", .{id});
                },
                .all => {
                    if (agent.loops.count() == 0) return writeNotice(app, .neutral, "No active loops.", .{});
                    const ids = try idList(app, agent, null);
                    defer app.alloc.free(ids);
                    const removed = agent.loops.endAll(app.alloc);
                    debug_trace.logf("loop", "event=removed ids={s}", .{ids});
                    requestFooter(app);
                    try changeNotice(app, agent, "Removed {s} {s}.", .{ loopWord(removed), ids });
                },
            }
        }

        fn pauseLoops(app: *App, agent: anytype, target: loops.Target) !void {
            switch (target) {
                .id => |id| {
                    _ = agent.loops.pause(target) catch |err| switch (err) {
                        error.UnknownLoop => return writeUnknownLoop(app, id),
                        error.AlreadyPaused => return writeNotice(app, .neutral, "Loop {d} is already paused.", .{id}),
                    };
                    debug_trace.logf("loop", "event=paused_by_user id={d}", .{id});
                    try changeNotice(app, agent, "Paused loop {d}. /loop resume {d} restarts it.", .{ id, id });
                },
                .all => {
                    // The ids before pausing: the loops `all` is about to pause.
                    const ids = try idList(app, agent, .waiting_or_running);
                    defer app.alloc.free(ids);
                    const paused = agent.loops.pause(.all) catch unreachable;
                    if (paused == 0) return writeNotice(app, .neutral, "No loops to pause.", .{});
                    debug_trace.logf("loop", "event=paused_by_user ids={s}", .{ids});
                    try changeNotice(app, agent, "Paused {s} {s}. /loop resume all restarts them.", .{ loopWord(paused), ids });
                },
            }
        }

        fn resumeLoops(app: *App, agent: anytype, target: loops.Target) !void {
            for (agent.loops.items.items) |*loop| {
                if (target != .id or target.id != loop.id) continue;
                if (!workspaceHeld(loop.*, app.workspace_root)) continue;
                const workspace = try app.alloc.dupe(u8, app.workspace_root);
                app.alloc.free(loop.workspace.?);
                loop.workspace = workspace;
                if (loop.state != .paused) {
                    loop.state = .paused;
                    loop.pause_reason = .user;
                    loop.running_turn_id = 0;
                }
                loop.recovered_slot_utc_ms = null;
            }
            const now_ms = app_permission_runtime.monotonicMillis();
            switch (target) {
                .id => |id| {
                    _ = agent.loops.resumeLoop(target, now_ms) catch |err| switch (err) {
                        error.UnknownLoop => return writeUnknownLoop(app, id),
                        error.NotPaused => return writeNotice(app, .neutral, "Loop {d} is not paused.", .{id}),
                    };
                    debug_trace.logf("loop", "event=resumed id={d}", .{id});
                    const loop = for (agent.loops.items.items) |item| {
                        if (item.id == id) break item;
                    } else unreachable;
                    var interval_buf: [32]u8 = undefined;
                    try changeNotice(app, agent, "Resumed loop {d}. It runs now, then every {s}.", .{ id, formatInterval(&interval_buf, loop.interval_ms) });
                },
                .all => {
                    const ids = try idList(app, agent, .paused);
                    defer app.alloc.free(ids);
                    // With one paused loop, the notice names its interval, as
                    // resuming it by id does.
                    var first_interval_ms: u64 = 0;
                    for (agent.loops.items.items) |item| if (item.state == .paused and !workspaceHeld(item, app.workspace_root)) {
                        first_interval_ms = item.interval_ms;
                        break;
                    };
                    var resumed: usize = 0;
                    for (agent.loops.items.items) |item| {
                        if (item.state != .paused or workspaceHeld(item, app.workspace_root)) continue;
                        resumed += agent.loops.resumeLoop(.{ .id = item.id }, now_ms) catch unreachable;
                    }
                    if (resumed == 0) return writeNotice(app, .neutral, "No paused loops.", .{});
                    debug_trace.logf("loop", "event=resumed ids={s}", .{ids});
                    if (resumed == 1) {
                        var interval_buf: [32]u8 = undefined;
                        return changeNotice(app, agent, "Resumed loop {s}. It runs now, then every {s}.", .{ ids, formatInterval(&interval_buf, first_interval_ms) });
                    }
                    try changeNotice(app, agent, "Resumed loops {s}. Each runs now, then on its interval.", .{ids});
                },
            }
        }

        fn changeNotice(app: *App, agent: anytype, comptime fmt: []const u8, args: anytype) !void {
            const io = &agent.session_persistence.loop_io;
            if (!io.staging) return writeNotice(app, .neutral, fmt, args);
            io.notice = try app.alloc.print(fmt, args);
        }

        fn writeUnknownLoop(app: *App, id: u32) !void {
            try writeNotice(app, .warning, "No loop {d}. /loop lists active loops.", .{id});
        }

        fn writeParseError(app: *App, err: loops.ParseError, payload: []const u8) !void {
            const text = std.mem.trim(u8, payload, " \t");
            const token = text[0 .. std.mem.findAny(u8, text, " \t") orelse text.len];
            var shown = try text_utils.encodeTerminalSafe(app.alloc, token, 64);
            defer shown.deinit(app.alloc);
            switch (err) {
                error.IntervalTooShort => try writeNotice(app, .warning, "{s} is shorter than the 1m minimum.", .{shown.bytes}),
                error.IntervalTooLong => try writeNotice(app, .warning, "{s} is longer than the 365d maximum.", .{shown.bytes}),
                error.InvalidInterval => try writeNotice(app, .warning, "{s} is not an interval. Use one such as 5m, 2h, or 1d.", .{shown.bytes}),
                error.MissingPrompt => try writeNotice(app, .warning, "Usage: /loop <interval> <prompt>", .{}),
                error.PromptTooLong => try writeNotice(app, .warning, "A loop prompt holds at most {d} bytes.", .{loops.max_prompt_bytes}),
                error.InvalidId => try writeNotice(app, .warning, "Usage: /loop pause|resume|remove <id|all>", .{}),
            }
        }

        /// Redraws the footer, whose loop count a state change just moved.
        fn requestFooter(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        fn writeNotice(app: *App, tone: anytype, comptime fmt: []const u8, args: anytype) !void {
            const body = try app.alloc.print(fmt, args);
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "loop", .tone = tone, .body = body }, true);
        }

        /// The ids of `agent`'s loops as `1, 2, 3`, only those in `filter`
        /// when one is given. Caller frees.
        fn idList(app: *App, agent: anytype, filter: ?IdFilter) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(app.alloc);
            for (agent.loops.items.items) |loop| {
                if (filter) |f| {
                    if ((loop.state == .paused) != (f == .paused)) continue;
                    if (f == .paused and workspaceHeld(loop, app.workspace_root)) continue;
                }
                if (out.items.len > 0) try out.appendSlice(app.alloc, ", ");
                var buf: [16]u8 = undefined;
                try out.appendSlice(app.alloc, try std.mem.print(&buf, "{d}", .{loop.id}));
            }
            return out.toOwnedSlice(app.alloc);
        }
    };
}

const IdFilter = enum { paused, waiting_or_running };

fn pauseText(reason: loops.PauseReason) []const u8 {
    return switch (reason) {
        .user => "paused by you",
        .failures => std.fmt.comptimePrint("paused after {d} failed runs", .{loops.pause_after_failures}),
    };
}

fn loopWord(count: usize) []const u8 {
    return if (count == 1) "loop" else "loops";
}

/// `interval_ms` in the largest unit that divides it: `1h`, `90s`, `2d`.
fn formatInterval(buf: []u8, interval_ms: u64) []const u8 {
    const units = [_]struct { ms: u64, suffix: u8 }{
        .{ .ms = 24 * 60 * 60_000, .suffix = 'd' },
        .{ .ms = 60 * 60_000, .suffix = 'h' },
        .{ .ms = 60_000, .suffix = 'm' },
    };
    for (units) |unit| {
        if (interval_ms % unit.ms == 0) return std.mem.print(buf, "{d}{c}", .{ interval_ms / unit.ms, unit.suffix }) catch "?";
    }
    return std.mem.print(buf, "{d}s", .{interval_ms / 1_000}) catch "?";
}

/// Time left until a run, rounded down: `30s`, `42m`, `2h 5m`, `3d 4h`.
fn formatRemaining(buf: []u8, remaining_ms: i64) []const u8 {
    const secs: u64 = @intCast(@max(remaining_ms, 0) / 1_000);
    if (secs < 60) return std.mem.print(buf, "{d}s", .{secs}) catch "?";
    if (secs < 60 * 60) return std.mem.print(buf, "{d}m", .{secs / 60}) catch "?";
    if (secs < 24 * 60 * 60) return std.mem.print(buf, "{d}h {d}m", .{ secs / 3600, secs % 3600 / 60 }) catch "?";
    return std.mem.print(buf, "{d}d {d}h", .{ secs / 86_400, secs % 86_400 / 3600 }) catch "?";
}

test "formatInterval picks the largest exact unit" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1h", formatInterval(&buf, 60 * 60_000));
    try std.testing.expectEqualStrings("90m", formatInterval(&buf, 90 * 60_000));
    try std.testing.expectEqualStrings("2d", formatInterval(&buf, 2 * 24 * 60 * 60_000));
    try std.testing.expectEqualStrings("90s", formatInterval(&buf, 90_000));
}

test "formatRemaining rounds down to the largest units" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0s", formatRemaining(&buf, -5));
    try std.testing.expectEqualStrings("59m", formatRemaining(&buf, 60 * 60_000 - 1));
    try std.testing.expectEqualStrings("2h 5m", formatRemaining(&buf, (2 * 60 + 5) * 60_000));
    try std.testing.expectEqualStrings("3d 4h", formatRemaining(&buf, (3 * 24 + 4) * 60 * 60_000));
}

test "noteTurnFinished reports each failed run, then the pause" {
    const FakeAgent = struct {
        loops: loops.Loops = .{},
        session_persistence: @import("../session/session_persistence.zig").Persistence = .{},
    };
    const FakeApp = struct {
        alloc: std.mem.Allocator,
        workspace_root: []const u8 = "/workspace",
        main_agent: FakeAgent = .{},
        notices: std.ArrayList([]u8) = .empty,

        pub fn agent(self: *@This()) *FakeAgent {
            return &self.main_agent;
        }

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, record: bool) !void {
            _ = record;
            try self.notices.append(self.alloc, try self.alloc.dupe(u8, notice.body));
        }
    };
    var app: FakeApp = .{ .alloc = std.testing.allocator };
    defer {
        for (app.notices.items) |notice| app.alloc.free(notice);
        app.notices.deinit(app.alloc);
        app.main_agent.loops.deinit(app.alloc);
    }
    _ = try app.main_agent.loops.arm(app.alloc, 60_000, "p", 0);
    for (1..loops.pause_after_failures + 1) |turn| {
        app.main_agent.loops.markStarted(&app.main_agent.loops.items.items[0], turn);
        try Runtime(FakeApp).noteTurnFinished(&app, &app.main_agent, .{ .turn_id = turn, .outcome = .failed });
    }
    try std.testing.expectEqual(@as(usize, 3), app.notices.items.len);
    try std.testing.expectEqualStrings("Loop 1 failed (1 of 3 before it pauses).", app.notices.items[0]);
    try std.testing.expectEqualStrings("Loop 1 failed (2 of 3 before it pauses).", app.notices.items[1]);
    try std.testing.expectEqualStrings("Loop 1 paused after 3 failed runs. Fix the cause, then run /loop resume 1.", app.notices.items[2]);

    try Runtime(FakeApp).writeList(&app, &app.main_agent);
    try std.testing.expect(std.mem.find(u8, app.notices.items[3], "paused after 3 failed runs · /loop resume 1") != null);

    // Resuming runs the loop at once, so the fix shows up without waiting.
    try Runtime(FakeApp).resumeLoops(&app, &app.main_agent, .{ .id = 1 });
    try std.testing.expectEqualStrings("Resumed loop 1. It runs now, then every 1m.", app.notices.items[4]);
    try std.testing.expect(app.main_agent.loops.nextDue(app_permission_runtime.monotonicMillis()) != null);

    // A pause by the user says so in the list, and resume undoes it.
    try Runtime(FakeApp).pauseLoops(&app, &app.main_agent, .{ .id = 1 });
    try std.testing.expectEqualStrings("Paused loop 1. /loop resume 1 restarts it.", app.notices.items[5]);
    try Runtime(FakeApp).pauseLoops(&app, &app.main_agent, .{ .id = 1 });
    try std.testing.expectEqualStrings("Loop 1 is already paused.", app.notices.items[6]);
    try Runtime(FakeApp).writeList(&app, &app.main_agent);
    try std.testing.expect(std.mem.find(u8, app.notices.items[7], "paused by you · /loop resume 1") != null);
    try Runtime(FakeApp).resumeLoops(&app, &app.main_agent, .all);
    try std.testing.expectEqualStrings("Resumed loop 1. It runs now, then every 1m.", app.notices.items[8]);
    try Runtime(FakeApp).resumeLoops(&app, &app.main_agent, .all);
    try std.testing.expectEqualStrings("No paused loops.", app.notices.items[9]);
    try Runtime(FakeApp).removeLoops(&app, &app.main_agent, .{ .id = 1 });
    try std.testing.expectEqualStrings("Removed loop 1.", app.notices.items[10]);

    for (0..loops.max_loops) |_| _ = try app.main_agent.loops.arm(app.alloc, 60_000, "p", 0);
    try Runtime(FakeApp).armLoop(&app, &app.main_agent, 60_000, "over the limit");
    try std.testing.expectEqualStrings("A conversation holds at most 10 loops. Remove one with /loop remove <id>.", app.notices.items[11]);
    try Runtime(FakeApp).removeLoops(&app, &app.main_agent, (try loops.parseCommand("remove 2")).remove);
    try Runtime(FakeApp).armLoop(&app, &app.main_agent, 60_000, "capacity restored");
    try std.testing.expectEqual(loops.max_loops, app.main_agent.loops.count());
}

test "loop completion offers starters, then stop and resume for live loops" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var set: loops.Loops = .{};
    defer set.deinit(std.testing.allocator);

    const starters = try buildCompletion(arena.allocator(), &set, "/workspace");
    try std.testing.expectEqual(@as(usize, 3), starters.len);
    try std.testing.expectEqualStrings("/loop 10m", starters[0].full);
    try std.testing.expectEqualStrings("run a prompt now, then every 10 minutes", starters[0].description.?);
    try std.testing.expect(starters[0].has_args);

    _ = try set.arm(std.testing.allocator, 60 * 60_000, "say hi", 0);
    _ = try set.arm(std.testing.allocator, 60_000, "p\x1b[31m", 0);
    for (0..loops.pause_after_failures) |_| _ = set.noteAdmissionFailed(&set.items.items[1], 0);

    const entries = try buildCompletion(arena.allocator(), &set, "/workspace");
    // Loop 1 runs and loop 2 is paused: pause offers only loop 1, resume
    // only loop 2, and remove both.
    const expected = [_][]const u8{
        "/loop 10m",        "/loop 1h",        "/loop 1d",       "/loop pause",      "/loop resume",   "/loop remove",
        "/loop pause 1",    "/loop pause all", "/loop resume 2", "/loop resume all", "/loop remove 1", "/loop remove 2",
        "/loop remove all",
    };
    try std.testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |full, entry| try std.testing.expectEqualStrings(full, entry.full);
    for (entries[3..6]) |verb| try std.testing.expect(verb.has_args);
    try std.testing.expectEqualStrings("delete a loop, or all of them", entries[5].description.?);
    try std.testing.expect(!entries[6].has_args);
    try std.testing.expectEqualStrings("every 1h · say hi", entries[6].description.?);
    try std.testing.expectEqualStrings("pause every loop", entries[7].description.?);
    try std.testing.expect(std.mem.startsWith(u8, entries[8].description.?, "every 1m · p"));
    try std.testing.expectEqualStrings("restart every paused loop", entries[9].description.?);
    try std.testing.expect(std.mem.startsWith(u8, entries[11].description.?, "every 1m · paused · p"));
    // A prompt never reaches the menu with a raw escape byte.
    try std.testing.expect(std.mem.findScalar(u8, entries[11].description.?, 0x1b) == null);
    try std.testing.expectEqualStrings("delete every loop", entries[12].description.?);

    // With every loop paused, the menu stops offering pause.
    _ = try set.pause(.all);
    for (try buildCompletion(arena.allocator(), &set, "/workspace")) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.full, "/loop pause"));
}
